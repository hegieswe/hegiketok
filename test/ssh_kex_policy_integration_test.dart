// Integrasi NYATA terhadap container `nexus-ssh-test` (OpenSSH modern dengan
// strict kex): chacha20-poly1305 benar-benar terpilih. Lewat bastion yang
// sama, target tanpa strict kex (server palsu di mesin ini) tidak pernah
// ditawari chacha20.
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/models/ssh_credentials.dart';
import 'package:nexus_term/src/ssh/kex_policy.dart';
import 'package:nexus_term/src/ssh/known_hosts.dart';
import 'package:nexus_term/src/ssh/ssh_connector.dart';

import 'support/fake_kex_server.dart';
import 'support/test_server.dart';

const _chacha = 'chacha20-poly1305@openssh.com';

Future<void> main() async {
  final skip = await integrationSkipReason();

  late Directory tmp;
  late KnownHostsStore store;

  setUpAll(() async {
    if (skip != null) return;
    tmp = await Directory.systemTemp.createTemp('hegi_kex_it_');
    store = KnownHostsStore(directory: tmp);
  });
  tearDownAll(() async {
    if (skip != null) return;
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  const server = SshCredentials(
      host: testHost, port: testPort, username: testUser, password: testPass);

  test('OpenSSH dengan strict kex: chacha20 terpilih di kedua arah', () async {
    final raw = await SSHSocket.connect(testHost, testPort);
    final prelude = await readKexPrelude(raw);
    expect(prelude.strictKex, isTrue);
    final debug = <String>[];
    final client = SSHClient(
      prelude.socket,
      username: testUser,
      ident: sshClientIdent,
      algorithms: sshAlgorithmsFor(strictKex: prelude.strictKex),
      onPasswordRequest: () => testPass,
      // Teks printDebug dartssh2 4.1.0 (tanpa API publik untuk cipher
      // terpilih): periksa teksnya dulu bila gagal sesudah dartssh2 diperbarui.
      printDebug: (m) {
        if (m != null) debug.add(m);
      },
    );
    addTearDown(client.close);
    await client.authenticated;
    final out = utf8.decode(await client.run('echo siap'));
    expect(out.trim(), 'siap');
    expect(debug, contains('SSHTransport._strictKex = true'));
    expect(debug,
        contains('SSHTransport._clientCipherType: SSHCipherType($_chacha)'));
    expect(debug,
        contains('SSHTransport._serverCipherType: SSHCipherType($_chacha)'));
  }, skip: skip);

  test('connectSsh langsung ke server uji tetap berfungsi', () async {
    final conn = await connectSsh(server,
        knownHosts: store, verifyHostKey: (_) async => true);
    addTearDown(conn.close);
    // Jalur connectSsh memakai daftar strict (chacha20 paling depan); cipher
    // yang benar-benar terpilih diuji di tes di atas dan di tes unit.
    expect(conn.strictKexPerHop, [true]);
    final out = utf8.decode(await conn.client.run('echo siap'));
    expect(out.trim(), 'siap');
  }, skip: skip);

  // host.docker.internal → loopback mesin ini: Docker Desktop menyediakannya,
  // runtime lain (mis. colima) belum tentu. Dicoba dulu lewat bastion; bila
  // tidak bisa, tesnya dilewati, bukan gagal.
  test('lewat bastion: target tanpa strict kex tidak ditawari chacha20',
      () async {
    final fake = await FakeKexServer.start(strictKex: false);
    addTearDown(fake.close);
    // Bastion harus mengizinkan TCP forwarding ke host.docker.internal.
    final probe = await connectSsh(server,
        knownHosts: store, verifyHostKey: (_) async => true);
    try {
      final ch = await probe.client
          .forwardLocal('host.docker.internal', fake.port)
          .timeout(const Duration(seconds: 5));
      ch.destroy();
    } catch (_) {
      probe.close();
      markTestSkipped('Server uji tidak bisa meneruskan TCP ke '
          'host.docker.internal (butuh Docker Desktop atau yang setara).');
      return;
    }
    probe.close();

    final target = SshCredentials(
      host: 'host.docker.internal',
      port: fake.port,
      username: 'u',
      password: 'p',
      jumpHosts: const [server],
    );
    await expectLater(
      connectSsh(target, knownHosts: store, verifyHostKey: (_) async => true),
      throwsA(anything),
    );
    final k = await fake.clientKexInit.timeout(const Duration(seconds: 5));
    expect(k.cipherC2S, isNot(contains(_chacha)));
    expect(k.cipherS2C, isNot(contains(_chacha)));
    expect(k.macC2S.where((m) => m.contains('-etm@')), isEmpty);
    expect(k.negotiatedCipher(), 'aes256-gcm@openssh.com');
    expect(k.bannerCount, 1);
  }, skip: skip);
}
