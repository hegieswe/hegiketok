import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../models/ssh_credentials.dart';
import 'connection_progress.dart';
import 'kex_policy.dart';
import 'known_hosts.dart';
import 'ssh_attempt.dart';
import 'ssh_errors.dart';

/// Hasil koneksi SSH: klien yang terautentikasi ke host target plus seluruh
/// rantai jump-host (bastion) di belakangnya agar bisa dibersihkan bersama.
class SshConnection {
  SshConnection(this.client, this._chain, {this.strictKexPerHop = const []});

  /// Klien ke host target (hop terakhir).
  final SSHClient client;

  /// Semua klien pada rantai, dari bastion terluar sampai target.
  final List<SSHClient> _chain;

  /// Per hop (urutan sama dengan rantai): apakah server mengiklankan strict
  /// kex, sehingga chacha20 boleh ditawarkan.
  final List<bool> strictKexPerHop;

  /// Selesai begitu salah satu hop terputus atau koneksi ini ditutup. Tidak
  /// pernah berisi galat.
  Future<void> get done => Future.any([
        for (final c in _chain) c.done.then((_) {}, onError: (_) {}),
      ]);

  /// Tutup target lebih dulu, lalu bastion dari dalam ke luar.
  void close() {
    for (final c in _chain.reversed) {
      c.close();
    }
  }
}

/// Buka koneksi SSH ke [credentials]. Bila [SshCredentials.jumpHosts] berisi
/// satu atau lebih bastion, koneksi di-tunnel berurutan:
///
///   lokal → jumpHosts[0] → jumpHosts[1] → … → target
///
/// Setiap tahap (TCP/tunnel + autentikasi tiap hop) dilaporkan ke [progress]
/// sehingga UI bisa menampilkan "handshake stepper".
///
/// [attempt] (opsional) membatasi waktu dan memungkinkan pembatalan; tanpanya
/// hanya TCP hop pertama yang dibatasi.
/// Server (`host:port`) yang KEXINIT-nya tidak datang dalam batas waktu
/// selama app berjalan: sambungan berikutnya ke sana tidak menunggu lagi dan
/// langsung memakai daftar aman. Aman, karena hanya memilih daftar aman.
final _lateKexServers = <String>{};

@visibleForTesting
void forgetLateKexServers() => _lateKexServers.clear();

Future<SshConnection> connectSsh(
  SshCredentials credentials, {
  ConnectionProgress? progress,
  KnownHostsStore? knownHosts,
  HostKeyVerifier? verifyHostKey,
  SshAttempt? attempt,
  @visibleForTesting Duration kexWait = kexPreludeWait,
}) async {
  final store = knownHosts ?? defaultKnownHosts;
  final unattended = attempt?.unattended ?? false;
  final verifier =
      unattended ? null : (verifyHostKey ?? globalHostKeyVerifier);
  final chain = <SSHClient>[];
  final strictKex = <bool>[];
  try {
    final hops = <SshCredentials>[...credentials.jumpHosts, credentials];

    SSHClient? previous;
    for (var i = 0; i < hops.length; i++) {
      final hop = hops[i];
      final isTarget = i == hops.length - 1;
      final target = '${hop.host}:${hop.port}';

      // 1) Transport: TCP langsung untuk hop pertama, atau tunnel lewat hop
      //    sebelumnya (channel direct-tcpip) untuk hop berikutnya.
      final transport = progress?.begin(
        previous == null
            ? 'Menghubungkan ke $target'
            : (isTarget
                ? 'Tunnel bastion → target $target'
                : 'Tunnel bastion → $target'),
      );
      final SSHSocket socket;
      try {
        final via = previous;
        Future<SSHSocket> open() => via == null
            ? SSHSocket.connect(
                hop.host,
                hop.port,
                timeout: const Duration(seconds: 10),
              )
            : via.forwardLocal(hop.host, hop.port);
        socket = attempt == null
            ? await open()
            : await attempt.guard(open, late: (s) => s.destroy());
      } catch (e) {
        if (transport != null) progress!.fail(transport, _short(e));
        rethrow;
      }
      if (transport != null) progress!.complete(transport);

      // 2) Autentikasi hop ini.
      final auth = progress?.begin('Autentikasi ${hop.username}@${hop.host}');
      // Penolakan host key dilaporkan pustaka SSH sebagai galat autentikasi
      // biasa; dicatat di sini agar pesannya tidak menyalahkan password.
      HostKeyStatus? rejectedHostKey;
      SSHClient? pending;
      try {
        final identities = hop.usesKey
            ? SSHKeyPair.fromPem(
                hop.privateKey!,
                // Passphrase kosong = tanpa passphrase.
                (hop.passphrase?.isEmpty ?? true) ? null : hop.passphrase,
              )
            : null;
        final hostPort = '${hop.host}:${hop.port}';
        // Baca KEXINIT server dulu: chacha20 hanya bila ada strict kex
        // (mitigasi Terrapin), di hop mana pun, termasuk lewat bastion.
        final wait =
            _lateKexServers.contains(hostPort) ? Duration.zero : kexWait;
        final prelude = attempt == null
            ? await readKexPrelude(socket, wait: wait)
            : await attempt.guard(() => readKexPrelude(socket, wait: wait),
                late: (p) => p.socket.destroy());
        if (prelude.timedOut) _lateKexServers.add(hostPort);
        final client = SSHClient(
          prelude.socket,
          username: hop.username,
          ident: sshClientIdent,
          algorithms: sshAlgorithmsFor(strictKex: prelude.strictKex),
          identities: identities,
          // Agent forwarding hanya ke host tujuan akhir, dan hanya bila
          // diminta: agen menjawab dengan key yang sama dengan yang dipakai
          // login (private key tidak pernah meninggalkan perangkat ini).
          agentHandler: (isTarget && hop.forwardAgent && identities != null)
              ? SSHKeyPairAgent(identities)
              : null,
          onPasswordRequest: hop.usesKey ? null : () => hop.password,
          // Verifikasi host key (Trust On First Use). Kunci yang sudah cocok
          // lolos diam-diam; host baru atau kunci yang berubah harus disetujui
          // pengguna lewat [verifier]. Tanpa verifier (headless/test) →
          // fail-closed: tolak demi keamanan.
          onVerifyHostKey: (type, fingerprintBytes) async {
            final fingerprint = utf8.decode(fingerprintBytes);
            final known = await store.lookup(hostPort);
            final status = classifyHostKey(known, fingerprint);
            if (status == HostKeyStatus.match) return true;
            if (verifier == null) {
              rejectedHostKey = status;
              return false;
            }
            Future<bool> ask() => verifier(HostKeyPrompt(
                  host: hop.host,
                  port: hop.port,
                  type: type,
                  fingerprint: fingerprint,
                  status: status,
                  previousFingerprint: known?.fingerprint,
                ));
            final accepted =
                attempt == null ? await ask() : await attempt.asking(ask);
            if (accepted) {
              await store.trust(KnownHost(
                hostPort: hostPort,
                type: type,
                fingerprint: fingerprint,
                firstSeen: known?.firstSeen ?? DateTime.now(),
              ));
            }
            if (!accepted) rejectedHostKey = status;
            return accepted;
          },
        );
        pending = client;
        attempt == null
            ? await client.authenticated
            : await attempt.guard(() => client.authenticated);
        chain.add(client);
        strictKex.add(prelude.strictKex);
        previous = client;
      } catch (e) {
        // Klien yang gagal login belum masuk rantai → tutup di sini.
        pending?.close();
        // `close()` hanya menutup sisi kirim; lawan yang diam tidak pernah
        // menutup sisinya.
        if (attempt != null) socket.destroy();
        final Object error = rejectedHostKey == null
            ? e
            : HostKeyRejectedException(
                '${hop.host}:${hop.port}',
                changed: rejectedHostKey == HostKeyStatus.changed,
                unattended: unattended,
              );
        if (auth != null) {
          progress!
              .fail(auth, describeSshError(error, credentials: hop).message);
        }
        if (identical(error, e)) rethrow;
        throw error;
      }
      if (auth != null) {
        progress!.complete(auth, detail: isTarget ? 'terhubung ✓' : 'bastion ✓');
      }
    }

    attempt?.check();
    progress?.finish();
    return SshConnection(chain.last, chain, strictKexPerHop: strictKex);
  } catch (e) {
    for (final c in chain.reversed) {
      c.close();
      if (attempt != null) c.socket.destroy();
    }
    rethrow;
  }
}

String _short(Object e) {
  final t = e.toString();
  return t.length > 80 ? '${t.substring(0, 80)}…' : t;
}
