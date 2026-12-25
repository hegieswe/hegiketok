// Mitigasi Terrapin: chacha20-poly1305 (dan MAC *-etm untuk CTR) hanya
// ditawarkan bila server mengiklankan strict kex. Diuji terhadap server palsu
// yang mencatat KEXINIT klien.
import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/models/ssh_credentials.dart';
import 'package:nexus_term/src/ssh/kex_policy.dart';
import 'package:nexus_term/src/ssh/known_hosts.dart';
import 'package:nexus_term/src/ssh/ssh_connector.dart';

import 'support/fake_kex_server.dart';

const _chacha = 'chacha20-poly1305@openssh.com';

void main() {
  late Directory tmp;
  late KnownHostsStore store;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('hegi_kex_policy_');
    store = KnownHostsStore(directory: tmp);
  });
  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<ClientKexInit> offeredVia(FakeKexServer fake) async {
    final conn = connectSsh(
      SshCredentials(
          host: '127.0.0.1', port: fake.port, username: 'u', password: 'p'),
      knownHosts: store,
      verifyHostKey: (_) async => false,
    );
    // Server palsu memutus sesudah KEXINIT klien: koneksinya pasti gagal.
    await expectLater(conn, throwsA(anything));
    return fake.clientKexInit.timeout(const Duration(seconds: 5));
  }

  group('sshAlgorithmsFor', () {
    test('strict kex: chacha20 paling depan, MAC etm boleh', () {
      final a = sshAlgorithmsFor(strictKex: true);
      expect(a.cipher.first, SSHCipherType.chacha20poly1305);
      expect(a.mac.any((m) => m.isEtm), isTrue);
    });

    test('tanpa strict kex: tanpa chacha20, AES-GCM paling depan, tanpa etm',
        () {
      final a = sshAlgorithmsFor(strictKex: false);
      expect(a.cipher, isNot(contains(SSHCipherType.chacha20poly1305)));
      expect(a.cipher.first, SSHCipherType.aes256gcm);
      expect(a.mac.where((m) => m.isEtm), isEmpty);
      expect(a.cipher.where((c) => c.name.endsWith('-cbc')), isEmpty);
    });
  });

  test('server tanpa strict kex: chacha20 dan etm tidak pernah ditawarkan',
      () async {
    final fake = await FakeKexServer.start(strictKex: false);
    addTearDown(fake.close);
    final k = await offeredVia(fake);
    expect(k.cipherC2S, isNot(contains(_chacha)));
    expect(k.cipherS2C, isNot(contains(_chacha)));
    expect(k.macC2S.where((m) => m.contains('-etm@')), isEmpty);
    expect(k.macS2C.where((m) => m.contains('-etm@')), isEmpty);
    expect(k.negotiatedCipher(), 'aes256-gcm@openssh.com');
    expect(k.bannerCount, 1);
  });

  test('server dengan strict kex: chacha20 terpilih', () async {
    final fake = await FakeKexServer.start(strictKex: true);
    addTearDown(fake.close);
    final k = await offeredVia(fake);
    expect(k.cipherC2S.first, _chacha);
    expect(k.cipherS2C.first, _chacha);
    expect(k.negotiatedCipher(), _chacha);
    expect(k.kex, contains('kex-strict-c-v00@openssh.com'));
    expect(k.bannerCount, 1);
  });

  test('baris sebelum banner server tidak mengacaukan deteksi', () async {
    final fake = await FakeKexServer.start(
        strictKex: true, preBanner: ['Selamat datang', 'baris kedua']);
    addTearDown(fake.close);
    final k = await offeredVia(fake);
    expect(k.negotiatedCipher(), _chacha);
  });

  test('server yang menunggu KEXINIT klien: jatuh ke daftar aman', () async {
    final fake = await FakeKexServer.start(
        strictKex: true, mode: FakeKexMode.waitForClient);
    addTearDown(fake.close);
    final raw = await SSHSocket.connect('127.0.0.1', fake.port);
    final prelude =
        await readKexPrelude(raw, wait: const Duration(milliseconds: 300));
    expect(prelude.strictKex, isFalse);
    final client = SSHClient(
      prelude.socket,
      username: 'u',
      ident: sshClientIdent,
      algorithms: sshAlgorithmsFor(strictKex: prelude.strictKex),
      onVerifyHostKey: (_, _) => false,
    );
    addTearDown(client.close);
    final k = await fake.clientKexInit.timeout(const Duration(seconds: 5));
    expect(k.cipherC2S, isNot(contains(_chacha)));
    expect(k.bannerCount, 1);
    await expectLater(client.authenticated, throwsA(anything));
  });

  test('server memutus sebelum KEXINIT: koneksi gagal, tidak menggantung',
      () async {
    final fake = await FakeKexServer.start(
        strictKex: true, mode: FakeKexMode.closeAfterBanner);
    addTearDown(fake.close);
    await expectLater(
      connectSsh(
        SshCredentials(
            host: '127.0.0.1', port: fake.port, username: 'u', password: 'p'),
        knownHosts: store,
        verifyHostKey: (_) async => false,
      ).timeout(const Duration(seconds: 8)),
      throwsA(isNot(isA<TimeoutException>())),
    );
  });
}
