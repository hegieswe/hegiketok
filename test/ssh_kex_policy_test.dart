// Mitigasi Terrapin: chacha20-poly1305 (dan MAC *-etm untuk CTR) hanya
// ditawarkan bila server mengiklankan strict kex. Diuji terhadap server palsu
// yang mencatat KEXINIT klien.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/models/ssh_credentials.dart';
import 'package:nexus_term/src/ssh/kex_policy.dart';
import 'package:nexus_term/src/ssh/known_hosts.dart';
import 'package:nexus_term/src/ssh/ssh_connector.dart';
import 'package:nexus_term/src/ssh/ssh_errors.dart';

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

  test('server yang menunggu KEXINIT klien: sambungan berikutnya tidak '
      'menunggu lagi', () async {
    forgetLateKexServers();
    addTearDown(forgetLateKexServers);
    final fake = await FakeKexServer.start(
        strictKex: true, mode: FakeKexMode.waitForClient);
    addTearDown(fake.close);
    Future<Duration> attempt() async {
      final sw = Stopwatch()..start();
      await expectLater(
        connectSsh(
          SshCredentials(
              host: '127.0.0.1', port: fake.port, username: 'u', password: 'p'),
          knownHosts: store,
          verifyHostKey: (_) async => false,
          kexWait: const Duration(milliseconds: 600),
        ),
        throwsA(anything),
      );
      return sw.elapsed;
    }

    expect(await attempt(), greaterThanOrEqualTo(const Duration(milliseconds: 600)));
    expect(await attempt(), lessThan(const Duration(milliseconds: 500)));
    final k = await fake.clientKexInit;
    expect(k.cipherC2S, isNot(contains(_chacha)));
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

  group('tanpa algoritma bersama yang aman', () {
    // Server tanpa strict kex yang hanya menawarkan chacha20, atau CTR dengan
    // MAC *-etm saja: tidak ada yang bisa disepakati. Pesannya menyebut itu,
    // bukan "diblokir sementara", dan chacha20/etm tetap tidak ditawarkan.
    Future<SshFailure> failureFrom(FakeKexServer fake) async {
      Object? error;
      try {
        await connectSsh(
          SshCredentials(
              host: '127.0.0.1', port: fake.port, username: 'u', password: 'p'),
          knownHosts: store,
          verifyHostKey: (_) async => false,
        ).timeout(const Duration(seconds: 8));
      } catch (e) {
        error = e;
      }
      expect(error, isNotNull);
      final k = await fake.clientKexInit.timeout(const Duration(seconds: 5));
      expect(k.cipherC2S, isNot(contains(_chacha)));
      expect(k.macC2S.where((m) => m.contains('-etm@')), isEmpty);
      return describeSshError(error!);
    }

    for (final (name, ciphers, macs) in [
      ('hanya chacha20', [_chacha], fakeServerMacs),
      (
        'CTR dengan MAC etm saja',
        ['aes256-ctr', 'aes128-ctr'],
        ['hmac-sha2-256-etm@openssh.com', 'hmac-sha2-512-etm@openssh.com'],
      ),
    ]) {
      test('$name: pesan algoritma, bukan "diblokir sementara"', () async {
        final fake = await FakeKexServer.start(
            strictKex: false, ciphers: ciphers, macs: macs);
        addTearDown(fake.close);
        final f = await failureFrom(fake);
        expect(f.kind, SshFailureKind.other);
        expect(f.message, contains('algoritma'));
        expect(f.full, contains('strict key exchange'));
        expect(f.full, contains('OpenSSH 9.6'));
        expect(f.full, contains('aes'));
        expect(f.full, isNot(contains('setengah menit')));
        expect(f.full, isNot(contains('memblokir')));
      });
    }
  });

  group('pertukaran kunci lengkap lewat soket putar-ulang', () {
    Future<(List<String>, bool)> handshake(FakeKexServer fake) async {
      final raw = await SSHSocket.connect('127.0.0.1', fake.port);
      final prelude = await readKexPrelude(raw);
      final debug = <String>[];
      var verified = false;
      final client = SSHClient(
        prelude.socket,
        username: 'u',
        ident: sshClientIdent,
        algorithms: sshAlgorithmsFor(strictKex: prelude.strictKex),
        onVerifyHostKey: (_, _) => verified = true,
        printDebug: (m) {
          if (m != null) debug.add(m);
        },
      );
      addTearDown(client.close);
      await fake.clientNewKeys.timeout(const Duration(seconds: 5));
      expect(prelude.strictKex, debug.contains('SSHTransport._strictKex = true'));
      return (debug, verified);
    }

    // Teks printDebug dartssh2 4.1.0 (pustakanya tidak punya API publik untuk
    // cipher terpilih): bila tes ini gagal sesudah dartssh2 diperbarui,
    // periksa dulu apakah teks debug-nya berubah.
    String cipherLine(String name) =>
        'SSHTransport._clientCipherType: SSHCipherType($name)';

    test('server dengan strict kex: host key sah, chacha20 terpilih', () async {
      final fake =
          await FakeKexServer.start(strictKex: true, mode: FakeKexMode.fullKex);
      addTearDown(fake.close);
      final (debug, verified) = await handshake(fake);
      expect(verified, isTrue);
      expect(debug, contains('SSHTransport._strictKex = true'));
      expect(debug, contains(cipherLine(_chacha)));
      expect((await fake.clientKexInit).negotiatedCipher(), _chacha);
    });

    test('server tanpa strict kex: host key sah, AES-GCM terpilih', () async {
      final fake = await FakeKexServer.start(
          strictKex: false, mode: FakeKexMode.fullKex);
      addTearDown(fake.close);
      final (debug, verified) = await handshake(fake);
      expect(verified, isTrue);
      expect(debug, contains('SSHTransport._strictKex = false'));
      expect(debug, contains(cipherLine('aes256-gcm@openssh.com')));
      expect((await fake.clientKexInit).cipherC2S, isNot(contains(_chacha)));
    });

    test('banner diakhiri \\n saja, cookie KEXINIT memuat \\r\\n', () async {
      final fake = await FakeKexServer.start(
          strictKex: true,
          mode: FakeKexMode.fullKex,
          bareLf: true,
          crlfCookie: true);
      addTearDown(fake.close);
      final (debug, verified) = await handshake(fake);
      expect(verified, isTrue);
      expect(debug, contains(cipherLine(_chacha)));
    });

    test('pra-banner 12 KB (200 baris) lewat jabat tangan sungguhan',
        () async {
      final fake = await FakeKexServer.start(
          strictKex: true,
          mode: FakeKexMode.fullKex,
          preBanner: [for (var i = 0; i < 200; i++) 'baris-$i-${'x' * 50}']);
      addTearDown(fake.close);
      final (debug, verified) = await handshake(fake);
      expect(verified, isTrue);
      expect(debug, contains(cipherLine(_chacha)));
    });

    test('pra-banner + banner + KEXINIT di atas 10240 byte tetap diterima',
        () async {
      final extra = [for (var i = 0; i < 500; i++) 'tidak-dikenal-$i@contoh'];
      final fake = await FakeKexServer.start(
          strictKex: true,
          mode: FakeKexMode.fullKex,
          preBanner: ['Selamat datang'],
          extraKexNames: extra);
      addTearDown(fake.close);
      expect(extra.join(',').length, greaterThan(10240));
      final (debug, verified) = await handshake(fake);
      expect(verified, isTrue);
      expect(debug, contains(cipherLine(_chacha)));
    });

    test('lewat connectSsh: dialog host key muncul sesudah tanda tangan sah',
        () async {
      final fake =
          await FakeKexServer.start(strictKex: true, mode: FakeKexMode.fullKex);
      addTearDown(fake.close);
      var prompted = 0;
      await expectLater(
        connectSsh(
          SshCredentials(
              host: '127.0.0.1', port: fake.port, username: 'u', password: 'p'),
          knownHosts: store,
          verifyHostKey: (_) async {
            prompted++;
            return true;
          },
        ),
        throwsA(anything),
      );
      await fake.clientNewKeys.timeout(const Duration(seconds: 5));
      expect(prompted, 1);
    });
  });

  group('pembingkaian prelude', () {
    late _ChunkSocket sock;
    setUp(() => sock = _ChunkSocket());

    final banner = latin1.encode('SSH-2.0-Uji_1.0\r\n');

    test('KEXINIT terpotong per byte: keputusan baru sesudah byte terakhir',
        () async {
      var done = false;
      final f = readKexPrelude(sock)..then((_) => done = true);
      sock.feed(banner);
      final pkt = _kexInitPacket(strict: true);
      for (var i = 0; i < pkt.length - 1; i++) {
        sock.feed([pkt[i]]);
      }
      await pumpEventQueue();
      expect(done, isFalse);
      sock.feed([pkt.last]);
      expect((await f).strictKex, isTrue);
    });

    test('byte sesudah KEXINIT ikut diputar ulang, banner sebagai event sendiri',
        () async {
      final pkt = _kexInitPacket(strict: true);
      final extra = [1, 2, 3, 4, 5];
      final f = readKexPrelude(sock);
      sock.feed([...banner, ...pkt, ...extra]);
      final p = await f;
      expect(p.strictKex, isTrue);
      final events = <List<int>>[];
      p.socket.stream.listen(events.add);
      await pumpEventQueue();
      expect(events, [
        banner,
        [...pkt, ...extra],
      ]);
      sock.feed([9, 9]);
      await pumpEventQueue();
      expect(events.last, [9, 9]);
    });

    test('baris pra-banner tidak diputar ulang (tidak masuk hash), banner '
        'sebagai event sendiri, strict terdeteksi', () async {
      final pre = latin1.encode('halo\r\nbaris dua\n');
      final pkt = _kexInitPacket(strict: true);
      final f = readKexPrelude(sock);
      sock
        ..feed(pre)
        ..feed([...banner, ...pkt]);
      final p = await f;
      expect(p.strictKex, isTrue);
      final events = <List<int>>[];
      p.socket.stream.listen(events.add);
      await pumpEventQueue();
      expect(events, [banner, pkt]);
    });

    test('pra-banner 12 KB dalam beberapa potong: tetap utuh sampai banner',
        () async {
      final line = latin1.encode('${'x' * 58}\r\n');
      final pkt = _kexInitPacket(strict: true);
      final f = readKexPrelude(sock);
      for (var i = 0; i < 200; i++) {
        sock.feed(line);
      }
      sock.feed([...banner, ...pkt]);
      final p = await f;
      expect(p.strictKex, isTrue);
      final events = <List<int>>[];
      p.socket.stream.listen(events.add);
      await pumpEventQueue();
      expect(events, [banner, pkt]);
    });

    test('lebih dari 1024 baris pra-banner: daftar aman', () async {
      final f = readKexPrelude(sock);
      sock.feed(latin1.encode('a\r\n' * 1025));
      expect((await f).strictKex, isFalse);
    });

    test('destroy menyelesaikan stream-nya, seperti soket mentah', () async {
      final f = readKexPrelude(sock);
      sock.feed([...banner, ..._kexInitPacket(strict: false)]);
      final p = await f;
      final done = Completer<void>();
      p.socket.stream.listen((_) {}, onDone: done.complete);
      p.socket.destroy();
      await done.future.timeout(const Duration(seconds: 2));
    });

    test('paket pertama bukan KEXINIT: daftar aman', () async {
      final f = readKexPrelude(sock);
      sock.feed([...banner, ..._packet([21])]);
      expect((await f).strictKex, isFalse);
    });

    test('panjang paket tidak masuk akal: daftar aman', () async {
      final f = readKexPrelude(sock);
      sock.feed([...banner, 0x7f, 0xff, 0xff, 0xff, 4]);
      expect((await f).strictKex, isFalse);
    });

    test('name-list kex melewati batas paket: daftar aman', () async {
      final payload = [20, ...List.filled(16, 0), 0, 0, 0x10, 0];
      final f = readKexPrelude(sock);
      sock.feed([...banner, ..._packet(payload)]);
      expect((await f).strictKex, isFalse);
    });

    test('pra-banner tanpa akhir: daftar aman', () async {
      final f = readKexPrelude(sock);
      sock.feed(List.filled(10300, 0x61));
      expect((await f).strictKex, isFalse);
    });

    test('batas waktu: daftar aman dan satu baris log tanpa data host',
        () async {
      final logs = <String>[];
      final f = readKexPrelude(sock,
          wait: const Duration(milliseconds: 50), debugLog: logs.add);
      sock.feed(banner);
      expect((await f).strictKex, isFalse);
      expect(logs, hasLength(1));
      expect(logs.single, contains('daftar cipher aman'));
      expect(logs.single, isNot(contains('Uji_1.0')));
    });

    test('banner klien terkirim sekali, tulisan berikutnya diteruskan',
        () async {
      final f = readKexPrelude(sock);
      sock.feed([...banner, ..._kexInitPacket(strict: false)]);
      final p = await f;
      p.socket.sink
        ..add(latin1.encode('SSH-2.0-$sshClientIdent\r\n'))
        ..add([1, 2, 3]);
      expect(sock.written, [
        latin1.encode('SSH-2.0-$sshClientIdent\r\n'),
        [1, 2, 3],
      ]);
    });
  });
}

class _ChunkSocket implements SSHSocket {
  final _in = StreamController<Uint8List>();
  final written = <List<int>>[];
  late final _out = _ListSink(written);

  void feed(List<int> bytes) => _in.add(Uint8List.fromList(bytes));

  @override
  Stream<Uint8List> get stream => _in.stream;

  @override
  StreamSink<List<int>> get sink => _out;

  @override
  Future<void> get done => Completer<void>().future;

  @override
  Future<void> close() async {}

  @override
  void destroy() {}

  @override
  Future<void> flush() async {}
}

class _ListSink implements StreamSink<List<int>> {
  _ListSink(this.out);
  final List<List<int>> out;

  @override
  void add(List<int> data) => out.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.forEach(add);

  @override
  Future<void> close() async {}

  @override
  Future<void> get done => Completer<void>().future;
}

List<int> _u32(int v) => (ByteData(4)..setUint32(0, v)).buffer.asUint8List();

List<int> _packet(List<int> payload) {
  var pad = 8 - (5 + payload.length) % 8;
  if (pad < 4) pad += 8;
  return [..._u32(1 + payload.length + pad), pad, ...payload, ...List.filled(pad, 0)];
}

List<int> _kexInitPacket({required bool strict}) {
  List<int> nameList(String s) => [..._u32(s.length), ...latin1.encode(s)];
  return _packet([
    20,
    ...List.filled(16, 0x0a),
    ...nameList(['curve25519-sha256', if (strict) strictKexServerIndicator]
        .join(',')),
    for (var i = 0; i < 9; i++) ...nameList(i < 5 ? 'x' : ''),
    0,
    ..._u32(0),
  ]);
}
