// Konteks kubectl untuk satu terminal (atau satu proses kubectl) milik tab
// cluster: KUBECONFIG yang membuat kubectl memakai konteks, pengguna, dan
// namespace yang sama dengan app, tanpa menyalin kredensial.
//
// KUBECONFIG berisi, berurutan (kubectl: per nama, berkas pertama menang):
// 1. berkas konteks app ([buildOverlay]), dihapus saat selesai;
// 2. berkas penutup app: hanya `current-context` yang tidak ada. Bila (1)
//    hilang, kubectl gagal; tanpa ini ia diam-diam memakai current-context
//    milik pengguna, yaitu cluster lain;
// 3. berkas asal konteksnya, di path aslinya, supaya path relatif di
//    dalamnya tetap benar;
// 4. berkas `KUBECONFIG` pengguna yang lain.
//
// kubectl membaca (3) dan (4) setiap kali dijalankan, sedangkan app baru
// mengikuti perubahannya saat disambungkan ulang. [KubectlContext.verify]
// membandingkan keduanya; shell memanggilnya di setiap prompt.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'cluster_session.dart';
import 'kube_access.dart';
import 'kubeconfig.dart';
import 'private_temp_dir.dart';
import 'protection.dart';
import 'shell_launch.dart';

/// Konteks kubectl tidak bisa dijamin; [reason] untuk pengguna.
class KubectlRefused implements Exception {
  const KubectlRefused(this.reason);
  final String reason;

  @override
  String toString() => reason;
}

/// Nama entri cluster di berkas konteks bila lewat bastion.
const kTunnelClusterName = 'hegiketok-tunnel';

const _closedName = 'kubectl-terminal-ditutup.yaml';
const _closedConfig = '''
apiVersion: v1
kind: Config
current-context: hegiketok-terminal-sudah-ditutup
''';

const _notWritten =
    'Berkas konteks untuk kubectl tidak bisa dibuat. Periksa ruang disk dan '
    'izin folder sementara, lalu coba lagi.';

/// Koneksi serentak paling banyak lewat terowongan satu terminal.
const _maxConnections = 64;

/// Teks YAML berkutip ganda, seluruhnya ASCII.
String _yaml(String s) {
  final b = StringBuffer('"');
  for (final r in s.runes) {
    if (r == 0x22 || r == 0x5c) {
      b.write('\\${String.fromCharCode(r)}');
    } else if (r >= 0x20 && r < 0x7f) {
      b.writeCharCode(r);
    } else {
      b.write('\\U${r.toRadixString(16).padLeft(8, '0')}');
    }
  }
  return (b..write('"')).toString();
}

String _namespaceOf(KubeContext ctx, String? namespace) =>
    [namespace, ctx.namespace].nonNulls.where((n) => n.isNotEmpty).firstOrNull ??
    'default';

/// Berkas konteks untuk [ctx]: nama-nama saja, ditambah entri cluster lewat
/// [tunnel] (alamat lokal terowongan, dengan path server aslinya) bila lewat
/// bastion. Tidak pernah memuat apa pun dari pengguna kubeconfig selain
/// namanya. Namespace selalu ditulis, supaya `default` milik app tidak
/// digantikan nilai lain.
String buildOverlay(KubeContext ctx, {String? namespace, Uri? tunnel}) {
  final c = ctx.cluster;
  final b = StringBuffer()
    ..writeln('# Dibuat HegiKetok untuk satu terminal; dihapus saat ditutup.')
    ..writeln('apiVersion: v1')
    ..writeln('kind: Config')
    ..writeln('current-context: ${_yaml(ctx.name)}')
    ..writeln('contexts:')
    ..writeln('- name: ${_yaml(ctx.name)}')
    ..writeln('  context:')
    ..writeln(
      '    cluster: ${_yaml(tunnel == null ? c.name : kTunnelClusterName)}',
    )
    ..writeln('    user: ${_yaml(ctx.user.name)}')
    ..writeln('    namespace: ${_yaml(_namespaceOf(ctx, namespace))}');
  if (tunnel == null) return b.toString();
  b
    ..writeln('clusters:')
    ..writeln('- name: ${_yaml(kTunnelClusterName)}')
    ..writeln('  cluster:')
    ..writeln('    server: ${_yaml('$tunnel')}');
  if (c.server.isScheme('https')) {
    b.writeln(
      '    tls-server-name: ${_yaml(c.tlsServerName ?? c.server.host)}',
    );
  }
  final caData = c.caData, caFile = c.caFile;
  if (caData != null) {
    b.writeln(
      '    certificate-authority-data: '
      '${_yaml(caData.replaceAll(RegExp(r'\s'), ''))}',
    );
  } else if (caFile != null) {
    b.writeln('    certificate-authority: ${_yaml(File(caFile).absolute.path)}');
  }
  if (c.insecureSkipTlsVerify) b.writeln('    insecure-skip-tls-verify: true');
  return b.toString();
}

class KubectlContext {
  KubectlContext._(this._session, this._context, this._route);

  final ClusterSession _session;
  final KubeContext _context;
  final Object _route;
  PrivateTempDir? _dir;
  _ApiTunnel? _tunnel;
  Future<void>? _disposing;

  /// Isi berkas konteks seperti ditulis app.
  late final String _text;

  /// Letak kubeconfig saat dibuat, untuk [verify].
  late final ({String home, String? kubeconfig}) _location;
  late final List<String> _files;
  List<Object?>? _stamp;
  Future<void>? _verifying;
  final _shells = <ShellLaunch>[];
  int _shellCount = 0;

  /// Nilai `KUBECONFIG`. Pakai lewat `kubectlShell` (terminal) atau
  /// `kubectlEnvironment` (kubectl yang dijalankan app).
  late final String kubeconfigEnv;

  /// Konteks dan namespace yang dipakai, untuk judul dan `--context`.
  String get contextName => _context.name;
  late final String namespace;

  /// Alasan konteks ini tidak lagi sama dengan yang dibuka di tab (server,
  /// jalur, atau konteksnya berganti, atau tabnya ditutup); null selama
  /// sama. Sekali terisi tidak pernah kembali null.
  ValueListenable<String?> get expired => _expired;
  final _expired = ValueNotifier<String?>(null);

  /// Siapkan konteks kubectl untuk konteks [s] yang sedang tersambung.
  ///
  /// [grant] dipakai untuk aksinya sendiri (terminal kubectl, shell, atau
  /// port-forward). Untuk terminal, target izinnya harus nama konteksnya.
  /// Melempar [AccessDenied], atau [KubectlRefused] bila kubectl tidak bisa
  /// dipastikan memakai cluster dan identitas yang sama dengan app.
  ///
  /// [dispose] sebelum sesinya dibuang, dan sesudah shell-nya berhenti.
  static Future<KubectlContext> create(
    ClusterSession s, {
    String? namespace,
    required AccessGrant grant,
    @visibleForTesting Directory? tempBase,
    @visibleForTesting Directory? stateDir,
  }) async {
    final ctx = s.context;
    if (!const {
          KubeAction.kubectlTerminal,
          KubeAction.shell,
          KubeAction.portForward,
        }.contains(grant.action) ||
        (grant.action == KubeAction.kubectlTerminal &&
            grant.target != ctx.name)) {
      throw const AccessDenied('Izin ini untuk aksi lain. Ulangi dari awal.');
    }
    grant.consume(grant.action);
    if (!s.connected) {
      throw const KubectlRefused(
        'Cluster ini belum tersambung. Sambungkan dulu, lalu coba lagi.',
      );
    }
    _checkLogin(ctx.user);
    final viaBastion = (s.settings.sshHostId ?? '').isNotEmpty;
    if (viaBastion) _checkTunnelled(ctx.cluster);

    final k = KubectlContext._(s, ctx, s.routeIdentity);
    s.addListener(k._sync);
    void check() {
      k._sync();
      final why = k._expired.value;
      if (why != null) throw KubectlRefused(why);
      grant.recheck();
    }

    try {
      k._location = kubeconfigLocation(await s.environment());
      check();
      final merged = k._merged;
      final extra = !merged.contains(ctx.sourcePath);
      final files = k._files = {
        for (final p in [ctx.sourcePath, if (!extra) ...merged])
          File(p).absolute.path,
      }.toList();
      await k.verify();
      check();
      Uri? tunnel;
      if (viaBastion) {
        final t = k._tunnel = await _ApiTunnel.start(k);
        check();
        tunnel = Uri(
          scheme: ctx.cluster.server.scheme,
          host: '127.0.0.1',
          port: t.port,
          path: ctx.cluster.server.path,
        );
      }
      final closed = await _closedFile(
        stateDir ?? await getApplicationSupportDirectory(),
      );
      check();
      final dir = k._dir = await PrivateTempDir.create(base: tempBase);
      check();
      final overlay = await dir.write(
        'konteks.yaml',
        k._text = buildOverlay(ctx, namespace: namespace, tunnel: tunnel),
      );
      final paths = [overlay, closed, ...files];
      for (final p in paths) {
        if (p.contains(':')) {
          throw KubectlRefused(
            'Path "$p" memuat tanda titik dua (:), yang di KUBECONFIG berarti '
            'pemisah berkas, jadi kubectl tidak bisa membacanya. Pindahkan '
            'atau ganti nama berkasnya.',
          );
        }
      }
      k.kubeconfigEnv = paths.join(':');
      k.namespace = _namespaceOf(ctx, namespace);
      check();
      return k;
    } catch (e) {
      await k.dispose();
      if (e is IOException) {
        // Teks galatnya hanya path dan alasan sistem, tetapi tidak berguna
        // bagi pengguna; sebutkan akibatnya.
        throw const KubectlRefused(_notWritten);
      }
      rethrow;
    }
  }

  /// Hapus sisa berkas konteks dan pembungkus rc dari app yang sudah mati.
  /// Panggil saat app mulai.
  static Future<void> sweep() => PrivateTempDir.sweep();

  /// Tutup terowongan dan hapus berkas konteksnya. Boleh berulang.
  Future<void> dispose() => _disposing ??= () async {
    _session.removeListener(_sync);
    for (final l in _shells) {
      l.invalidate();
    }
    try {
      await _tunnel?.close();
    } finally {
      await _dir?.dispose();
    }
  }();

  /// Buka [shell] untuk konteks ini (lihat [kubectlShell]).
  /// [ShellLaunch.state] sudah mencakup segalanya: juga [expired] dan
  /// kubeconfig yang berubah di disk.
  Future<ShellLaunch> openShell({
    required String shell,
    required String home,
    Map<String, String>? environment,
    @visibleForTesting Directory? base,
  }) async {
    void check() {
      _sync();
      if (_disposing != null || _expired.value != null) {
        throw KubectlRefused(
          _expired.value ?? 'Konteks kubectl ini sudah ditutup.',
        );
      }
    }

    check();
    // Berkas konteks sendiri per shell: `use-context` di satu terminal, atau
    // pemulihannya, tidak boleh memindahkan terminal lain.
    final String own;
    try {
      own = await _dir!.write('konteks-${++_shellCount}.yaml', _text);
    } on IOException {
      throw const KubectlRefused(_notWritten);
    }
    check();
    final l = await kubectlShell(
      shell: shell,
      kubeconfigEnv: [own, ...kubeconfigEnv.split(':').skip(1)].join(':'),
      contextText: _text,
      home: home,
      environment: environment,
      base: base,
    );
    try {
      check();
    } catch (_) {
      await l.dispose();
      rethrow;
    }
    _shells.add(l);
    l.state.addListener(() {
      final s = l.state.value;
      if (s == ShellState.guaranteed || s == ShellState.unconfirmed) {
        unawaited(verify());
      }
    });
    return l;
  }

  List<String> get _merged => kubeconfigPaths(
    home: _location.home,
    kubeconfigEnv: _location.kubeconfig,
  );

  /// Bandingkan kubeconfig di disk dengan yang dipakai sesi, dan gugurkan
  /// konteks ini bila server atau loginnya berbeda. Murah selama berkasnya
  /// tidak berubah (satu `stat` per berkas). Perubahan entri lain tidak
  /// menggugurkan. Panggil sebelum menjalankan kubectl tanpa shell.
  Future<void> verify() => _verifying ??= _verify().whenComplete(
    () => _verifying = null,
  );

  Future<void> _verify() async {
    if (_expired.value != null || _disposing != null) return;
    final stats = [for (final p in _files) await FileStat.stat(p)];
    final stamp = <Object?>[
      _session.context,
      for (final s in stats) (s.type, s.modified, s.changed, s.size),
    ];
    if (listEquals(stamp, _stamp)) return;
    final merged = _merged;
    final source = _context.sourcePath;
    // App mencari cluster dan pengguna di berkas konteksnya dulu, lalu di
    // berkas KUBECONFIG lain menurut urutannya; urutan yang sama di [_files]
    // membuat aturan "yang pertama menang" kubectl memberi hasil yang sama.
    final load = await loadKubeconfigs(
      home: _location.home,
      kubeconfigEnv: _location.kubeconfig,
      extraFiles: [if (!merged.contains(source)) source],
    );
    final now = load.contexts.where((c) => c.key == _context.key).firstOrNull;
    if (_disposing != null) return;
    if (now == null || !sameConnection(now, _session.context)) {
      _expire(
        'Kubeconfig untuk konteks "${_context.name}" sudah berubah sejak tab '
        'ini tersambung, jadi kubectl bisa memakai cluster atau login lain. '
        'Tekan "Sambungkan ulang", lalu coba lagi.',
      );
      return;
    }
    _stamp = stamp;
  }

  void _expire(String why) {
    if (_expired.value != null) return;
    for (final l in _shells) {
      l.invalidate();
    }
    _expired.value = why;
  }

  void _sync() {
    if (_expired.value != null || _disposing != null) return;
    final now = _session.context;
    if (_session.disposed) {
      _expire('Tab cluster ini sudah ditutup.');
    } else if (_session.certificateChanged != null) {
      _expire(kubectlPinLock);
    } else if (_session.routeIdentity != _route ||
        now.key != _context.key ||
        now.cluster.name != _context.cluster.name ||
        now.user.name != _context.user.name ||
        !sameEndpoint(now.cluster, _context.cluster)) {
      _expire(
        'Tab ini sudah pindah ke server, jalur, atau konteks lain, jadi '
        'konteks kubectl ini tidak berlaku lagi. Buka yang baru.',
      );
    }
    _tunnel?.sync();
  }

  /// Alasan konteks gugur karena sertifikat API server berbeda dari sematan.
  static const kubectlPinLock =
      'Sertifikat API server berbeda dari yang Anda percayai untuk cluster '
      'ini, jadi kubectl di tab ini dikunci: sematan hanya berlaku untuk '
      'sambungan HegiKetok sendiri, sedangkan kubectl memeriksa sertifikat '
      'hanya dengan CA di kubeconfig. Tanyakan admin cluster. Sesudah tab '
      'tersambung lagi, buka terminal kubectl yang baru.';

  /// Login yang dipilih app harus pasti sama dengan pilihan kubectl.
  static void _checkLogin(KubeUser u) {
    if (u.impersonates) {
      throw KubectlRefused(
        'Pengguna "${u.name}" di kubeconfig memakai impersonation (as), yang '
        'dipakai kubectl tetapi tidak oleh app. Keduanya akan bertindak '
        'sebagai identitas berbeda, jadi kubectl tidak dibuka.',
      );
    }
    final exec = u.exec != null;
    final ways = [
      exec,
      u.token != null || u.tokenFile != null,
      u.username != null || u.password != null,
      u.authProviderName != null,
      // Sertifikat bersama token dikirim keduanya, oleh app dan kubectl;
      // bersama plugin, app hanya memakai salah satunya.
      (exec || u.authProviderName != null) &&
          (u.clientCertData != null || u.clientCertFile != null),
    ].where((x) => x).length;
    if (ways > 1) {
      throw KubectlRefused(
        'Pengguna "${u.name}" di kubeconfig punya lebih dari satu cara login, '
        'jadi app dan kubectl bisa memilih yang berbeda. Sisakan satu, lalu '
        'sambungkan ulang.',
      );
    }
  }

  static void _checkTunnelled(KubeCluster c) {
    final u = c.server;
    if (u.userInfo.isNotEmpty || u.hasQuery || u.hasFragment) {
      throw KubectlRefused(
        'Alamat server cluster "${c.name}" memuat sandi atau parameter, yang '
        'tidak bisa dipakai lewat terowongan. Hapus dari kubeconfig.',
      );
    }
    final ca = c.caData;
    if (ca == null) return;
    String text;
    try {
      text = latin1.decode(base64.decode(ca.replaceAll(RegExp(r'\s'), '')));
    } on FormatException {
      text = '';
    }
    if (text.isEmpty || text.contains('PRIVATE KEY')) {
      throw KubectlRefused(
        'certificate-authority-data cluster "${c.name}" bukan sertifikat CA '
        'saja, jadi tidak disalin ke berkas konteks. Periksa kubeconfig.',
      );
    }
  }

  /// Berkas penutup (lihat kepala berkas ini). Satu untuk semua terminal,
  /// tidak dihapus: proses yang masih hidup setelah terminalnya ditutup juga
  /// membutuhkannya. Hanya-baca supaya `use-context` di sana pun gagal.
  static Future<String> _closedFile(Directory state) async {
    await state.create(recursive: true);
    final path = '${state.absolute.path}/$_closedName';
    if (await FileSystemEntity.type(path, followLinks: false) ==
            FileSystemEntityType.file &&
        (await File(path).stat()).mode & 0x1ff == 0x100 &&
        await File(path).readAsString() == _closedConfig) {
      return path;
    }
    final temp = await state.createTemp('.kubectl-');
    try {
      final f = File('${temp.path}/$_closedName');
      await f.writeAsString(_closedConfig, flush: true);
      await setMode(f.path, '400');
      await f.rename(path); // atomik; instans app lain bisa melakukannya juga
    } finally {
      await temp.delete(recursive: true);
    }
    return path;
  }
}

/// Pendengar di 127.0.0.1 yang meneruskan byte apa adanya ke API server lewat
/// SSH milik sesi. TLS-nya antara kubectl dan server; tidak ada yang dibaca
/// di sini. Pengguna lain di mesin ini bisa menyambung, tetapi tidak mendapat
/// kredensial apa pun.
///
/// Setelah konteksnya gugur, semua koneksi ditolak, tetapi portnya tetap
/// dipegang sampai [close]: bila dilepas, proses lain bisa mengambilnya dan
/// menerima kubectl yang masih memakai berkas konteks lama.
class _ApiTunnel {
  _ApiTunnel(this._owner, this._server) : _dial = _owner._session.tunnelDial {
    _server.listen(_accept, onError: (_) {});
  }

  static Future<_ApiTunnel> start(KubectlContext owner) async =>
      _ApiTunnel(owner, await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final KubectlContext _owner;
  final ServerSocket _server;
  int get port => _server.port;

  /// Pembuka koneksi yang dipakai koneksi di [_open].
  Object? _dial;
  final _open = <Socket>{};
  bool _closed = false;

  /// Keadaan sesi mungkin berubah: putuskan koneksi lewat SSH yang lama.
  void sync() {
    final dial = _owner._expired.value == null
        ? _owner._session.tunnelDial
        : null;
    if (identical(dial, _dial)) return;
    _dial = dial;
    _dropAll();
  }

  void _dropAll() {
    for (final s in _open.toList()) {
      s.destroy();
    }
    _open.clear();
  }

  Future<void> _accept(Socket client) async {
    client.done.ignore();
    if (!_closed) _owner._sync();
    final dial = _owner._expired.value == null
        ? _owner._session.tunnelDial
        : null;
    if (_closed || dial == null || _open.length >= _maxConnections * 2) {
      client.destroy();
      return;
    }
    _open.add(client);
    Socket? remote;
    try {
      final server = _owner._context.cluster.server;
      final r = remote = await dial(server.host, server.port);
      r.done.ignore();
      if (!_open.contains(client)) return; // diputus selagi menyambung
      _open.add(r);
      client.setOption(SocketOption.tcpNoDelay, true);
      final up = r
          .addStream(client)
          .then((_) => r.close())
          .then((_) {}, onError: (_) => r.destroy());
      await client.addStream(r);
      await client.close();
      // Beri klien waktu membaca sisanya sebelum soketnya dibuang.
      await up.timeout(const Duration(seconds: 5), onTimeout: () {});
    } catch (_) {
      // Server tak terjangkau atau sambungan putus: kubectl melihat koneksi
      // ditutup dan melaporkannya sendiri.
    } finally {
      client.destroy();
      remote?.destroy();
      _open
        ..remove(client)
        ..remove(remote);
    }
  }

  Future<void> close() async {
    _closed = true;
    _dropAll();
    await _server.close();
  }
}
