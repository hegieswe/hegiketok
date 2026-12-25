import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/socket_bridge.dart';
import 'package:nexus_term/src/kube/x509_check.dart';

/// Sertifikat uji sekali pakai, dibuat dengan openssl ke folder sementara.
class _Pki {
  late Directory dir;
  late String caPem;
  late String serverCertPem;
  late String serverKeyPem;
  late String clientCertPem;
  late String clientKeyPem;

  String get caB64 => base64.encode(utf8.encode(caPem));
  String get caPath => '${dir.path}/ca.crt';
}

bool _opensslAvailable() {
  try {
    return Process.runSync('openssl', ['version']).exitCode == 0;
  } catch (_) {
    return false;
  }
}

void _openssl(String cwd, List<String> args) {
  final r = Process.runSync('openssl', args, workingDirectory: cwd);
  if (r.exitCode != 0) {
    throw StateError('openssl ${args.first} gagal: ${r.stderr}');
  }
}

Future<_Pki> _makePki() async {
  final pki = _Pki()..dir = await Directory.systemTemp.createTemp('kube_tls_');
  final d = pki.dir.path;
  const ec = ['-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1'];
  _openssl(d, [
    'req', '-x509', ...ec, '-nodes', '-days', '2', //
    '-subj', '/CN=HegiKetok Test CA',
    '-keyout', 'ca.key', '-out', 'ca.crt',
  ]);
  File('$d/server.ext').writeAsStringSync(
    'subjectAltName=DNS:api.lab.test\n'
    'extendedKeyUsage=serverAuth\n',
  );
  File('$d/client.ext').writeAsStringSync('extendedKeyUsage=clientAuth\n');
  for (final n in ['server', 'client']) {
    _openssl(d, [
      'req', '-new', ...ec, '-nodes', //
      '-subj', n == 'server' ? '/CN=api.lab.test' : '/CN=hegi-test/O=devs',
      '-keyout', '$n.key', '-out', '$n.csr',
    ]);
    _openssl(d, [
      'x509', '-req', '-in', '$n.csr', '-CA', 'ca.crt', '-CAkey', 'ca.key', //
      '-CAcreateserial', '-days', '2', '-extfile', '$n.ext', '-out', '$n.crt',
    ]);
  }
  pki
    ..caPem = File('$d/ca.crt').readAsStringSync()
    ..serverCertPem = File('$d/server.crt').readAsStringSync()
    ..serverKeyPem = File('$d/server.key').readAsStringSync()
    ..clientCertPem = File('$d/client.crt').readAsStringSync()
    ..clientKeyPem = File('$d/client.key').readAsStringSync();
  return pki;
}

/// Server HTTPS dengan sertifikat `api.lab.test` yang berlaku [days] hari.
Future<HttpServer> _longServer(_Pki pki, int days) async {
  final d = pki.dir.path;
  _openssl(d, [
    'x509', '-req', '-in', 'server.csr', '-CA', 'ca.crt', '-CAkey', 'ca.key', //
    '-CAcreateserial', '-days', '$days', '-extfile', 'server.ext',
    '-out', 'long.crt',
  ]);
  final server = await HttpServer.bindSecure(
    InternetAddress.loopbackIPv4,
    0,
    SecurityContext()
      ..useCertificateChain('$d/long.crt')
      ..usePrivateKey('$d/server.key'),
  );
  server.listen(
    (r) => r.response
      ..headers.contentType = ContentType.json
      ..write(jsonEncode({'path': r.uri.path}))
      ..close(),
    onError: (_) {},
  );
  return server;
}

/// Jumlah permintaan HTTP yang sampai di [_tlsServer].
var served = 0;

/// Server HTTPS lokal (127.0.0.1) bersertifikat `api.lab.test`; membalas JSON
/// berisi subject sertifikat klien (bila dikirim).
Future<HttpServer> _tlsServer(_Pki pki) async {
  final ctx = SecurityContext()
    ..useCertificateChainBytes(utf8.encode(pki.serverCertPem))
    ..usePrivateKeyBytes(utf8.encode(pki.serverKeyPem))
    ..setTrustedCertificatesBytes(utf8.encode(pki.caPem))
    ..setClientAuthoritiesBytes(utf8.encode(pki.caPem));
  final server = await HttpServer.bindSecure(
    InternetAddress.loopbackIPv4,
    0,
    ctx,
    requestClientCertificate: true,
  );
  server.listen((req) {
    served++;
    req.response
      ..headers.contentType = ContentType.json
      ..write(
        jsonEncode({'path': req.uri.path, 'client': req.certificate?.subject}),
      )
      ..close();
  });
  return server;
}

Future<Map<String, dynamic>> _get(KubeTransport t, String path) async {
  final req = await t.httpClient.getUrl(t.cluster.server.resolve(path));
  final res = await req.close();
  final body = await res.transform(utf8.decoder).join();
  expect(res.statusCode, 200);
  return jsonDecode(body) as Map<String, dynamic>;
}

/// Dialer palsu: apa pun host-nya, dial ke 127.0.0.1:[port]; catat target.
RawDialer _redirect(int port, List<String> seen) => (host, p) {
  seen.add('$host:$p');
  return Socket.connect(InternetAddress.loopbackIPv4, port);
};

/// Baca dari [s] sampai akhir header HTTP; kembalikan (header, sisa byte).
Future<(String, List<int>)> _readHeader(StreamIterator<Uint8List> it) async {
  final buf = <int>[];
  while (await it.moveNext()) {
    buf.addAll(it.current);
    final s = latin1.decode(buf);
    final i = s.indexOf('\r\n\r\n');
    if (i >= 0) return (s.substring(0, i), buf.sublist(i + 4));
  }
  throw StateError('header tidak lengkap');
}

/// Proxy HTTP CONNECT uji. [resolve] memetakan "host:port" ke port lokal.
class _ConnectProxy {
  _ConnectProxy(this.resolve, {this.reply, this.banner});

  final int Function(String target) resolve;
  final String? reply;
  final String? banner;
  final requests = <String>[];
  late ServerSocket _server;
  int get port => _server.port;

  Future<void> start() async {
    _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> _handle(Socket c) async {
    final it = StreamIterator(c);
    final (header, rest) = await _readHeader(it);
    requests.add(header);
    if (reply != null) {
      c.write(reply);
      await c.flush();
      c.destroy();
      return;
    }
    final target = header.split('\r\n').first.split(' ')[1];
    final up = await Socket.connect(
      InternetAddress.loopbackIPv4,
      resolve(target),
    );
    // Balasan + byte tunnel pertama dalam satu tulisan: dialer tidak boleh
    // menelan byte setelah header.
    c.add([
      ...latin1.encode('HTTP/1.1 200 Connection established\r\n\r\n'),
      if (banner != null) ...utf8.encode(banner!),
    ]);
    if (rest.isNotEmpty) up.add(rest);
    up.listen(c.add, onDone: c.destroy, onError: (_) => c.destroy());
    while (await it.moveNext()) {
      up.add(it.current);
    }
    up.destroy();
  }

  Future<void> close() => _server.close();
}

/// Server SOCKS5 uji (RFC 1928/1929). Resolusi nama di sisi proxy: [hosts]
/// memetakan nama → port lokal.
class _Socks5Proxy {
  _Socks5Proxy(this.hosts, {this.user, this.pass});

  final Map<String, int> hosts;
  final String? user;
  final String? pass;
  final requests = <String>[];
  final atyps = <int>[];
  late ServerSocket _server;
  int get port => _server.port;

  Future<void> start() async {
    _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> _handle(Socket c) async {
    final it = StreamIterator(c);
    final buf = <int>[];
    Future<List<int>> take(int n) async {
      while (buf.length < n) {
        if (!await it.moveNext()) throw StateError('eof');
        buf.addAll(it.current);
      }
      final out = buf.sublist(0, n);
      buf.removeRange(0, n);
      return out;
    }

    final hello = await take(2);
    final methods = await take(hello[1]);
    final wantAuth = user != null;
    if (wantAuth && !methods.contains(2)) {
      c.add([5, 0xFF]);
      c.destroy();
      return;
    }
    c.add([5, wantAuth ? 2 : 0]);
    if (wantAuth) {
      final ver = await take(2);
      final u = utf8.decode(await take(ver[1]));
      final pl = (await take(1))[0];
      final p = utf8.decode(await take(pl));
      final ok = u == user && p == pass;
      c.add([1, ok ? 0 : 1]);
      if (!ok) {
        c.destroy();
        return;
      }
    }
    final head = await take(4);
    atyps.add(head[3]);
    String host;
    if (head[3] == 3) {
      final l = (await take(1))[0];
      host = utf8.decode(await take(l));
    } else if (head[3] == 1) {
      host = InternetAddress.fromRawAddress(Uint8List.fromList(await take(4)))
          .address;
    } else {
      host = InternetAddress.fromRawAddress(Uint8List.fromList(await take(16)))
          .address;
    }
    final pb = await take(2);
    final port = (pb[0] << 8) | pb[1];
    requests.add('$host:$port');
    final local = hosts[host];
    if (local == null) {
      c.add([5, 4, 0, 1, 0, 0, 0, 0, 0, 0]); // host unreachable
      c.destroy();
      return;
    }
    final up = await Socket.connect(InternetAddress.loopbackIPv4, local);
    c.add([5, 0, 0, 1, 127, 0, 0, 1, 0, 0]);
    if (buf.isNotEmpty) up.add(buf);
    up.listen(c.add, onDone: c.destroy, onError: (_) => c.destroy());
    while (await it.moveNext()) {
      up.add(it.current);
    }
    up.destroy();
  }

  Future<void> close() => _server.close();
}

/// [SSHSocket] palsu: kanal "direct-tcpip" yang sebenarnya socket ke server
/// lokal. Mencatat target dan apakah kanal ditutup.
class _FakeChannel implements SSHSocket {
  _FakeChannel(this._s);

  final Socket _s;
  bool closed = false;

  @override
  Stream<Uint8List> get stream => _s;
  @override
  StreamSink<List<int>> get sink => _s;
  @override
  Future<void> get done => _s.done;
  @override
  Future<void> close() async {
    closed = true;
    _s.destroy();
  }

  @override
  void destroy() {
    closed = true;
    _s.destroy();
  }

  @override
  Future<void> flush() => _s.flush();
}

void main() {
  final haveOpenssl = _opensslAvailable();
  final skip = haveOpenssl
      ? false
      : 'openssl tidak ditemukan di PATH; tes TLS butuh openssl untuk membuat '
            'sertifikat uji sementara';

  test('certificateProblem: hanya penyebab yang pasti', () {
    final now = DateTime.utc(2026, 6, 1);
    String? why(DateTime a, DateTime b, {bool macOS = true}) =>
        certificateProblem(a, b, macOS: macOS, now: now)?.message;
    final start = DateTime.utc(2026, 1, 1);
    DateTime plus(int days) => start.add(Duration(days: days));
    expect(why(start, plus(825)), isNull);
    expect(why(start, plus(826)), contains('826 hari'));
    expect(why(start, plus(3650), macOS: false), isNull);
    expect(why(DateTime.utc(2019, 6, 30), DateTime.utc(2029)), isNull);
    expect(why(start, plus(30)), contains('kedaluwarsa'));
    expect(why(DateTime.utc(2026, 7), DateTime.utc(2027)), contains('mulai'));
  });

  group('KubeTransport', skip: skip, () {
    late _Pki pki;
    late HttpServer server;
    final transports = <KubeTransport>[];

    KubeTransport make(
      KubeCluster cluster,
      RawDialer dial, {
      KubeCredential? credential,
    }) {
      final t = KubeTransport(
        cluster: cluster,
        dial: dial,
        credential: credential,
      );
      transports.add(t);
      return t;
    }

    setUpAll(() async {
      pki = await _makePki();
      server = await _tlsServer(pki);
    });

    tearDown(() {
      for (final t in transports) {
        t.close();
      }
      transports.clear();
    });

    tearDownAll(() async {
      await server.close(force: true);
      await pki.dir.delete(recursive: true);
    });

    test('CA kustom + tlsServerName: sukses dial ke 127.0.0.1', () async {
      final seen = <String>[];
      final cluster = KubeCluster(
        name: 'lab',
        server: Uri.parse('https://127.0.0.1:${server.port}'),
        caData: pki.caB64,
        tlsServerName: 'api.lab.test',
      );
      final t = make(cluster, _redirect(server.port, seen));
      expect(t.verifyHost, 'api.lab.test');
      final body = await _get(t, '/version');
      expect(body['path'], '/version');
      expect(seen, ['127.0.0.1:${server.port}']);
    });

    test(
      'nama server asli dipakai untuk verifikasi (pola terowongan)',
      () async {
        final seen = <String>[];
        final cluster = KubeCluster(
          name: 'lab',
          server: Uri.parse('https://api.lab.test:6443'),
          caData: pki.caB64,
        );
        final t = make(cluster, _redirect(server.port, seen));
        expect(t.verifyHost, 'api.lab.test');
        await _get(t, '/api');
        expect(seen, ['api.lab.test:6443']);
      },
    );

    test('caFile dibaca dari path', () async {
      final cluster = KubeCluster(
        name: 'lab',
        server: Uri.parse('https://api.lab.test'),
        caFile: pki.caPath,
      );
      final t = make(cluster, _redirect(server.port, []));
      await _get(t, '/api');
    });

    test('tanpa tlsServerName (host 127.0.0.1) → HandshakeException', () async {
      final cluster = KubeCluster(
        name: 'lab',
        server: Uri.parse('https://127.0.0.1:${server.port}'),
        caData: pki.caB64,
      );
      final t = make(cluster, _redirect(server.port, []));
      expect(t.verifyHost, '127.0.0.1');
      await expectLater(_get(t, '/'), throwsA(isA<HandshakeException>()));
    });

    test(
      'tanpa CA kustom, CA uji tidak dipercaya → HandshakeException',
      () async {
        final cluster = KubeCluster(
          name: 'lab',
          server: Uri.parse('https://api.lab.test'),
        );
        final t = make(cluster, _redirect(server.port, []));
        await expectLater(_get(t, '/'), throwsA(isA<HandshakeException>()));
      },
    );

    // Aturan Security.framework di macOS, tidak bisa dimatikan dari app.
    test('sertifikat server berlaku > 825 hari → pesan menyebut batas itu', () async {
      final long = await _longServer(pki, 900);
      addTearDown(() => long.close(force: true));
      final cluster = KubeCluster(
        name: 'lab',
        server: Uri.parse('https://api.lab.test'),
        caData: pki.caB64,
      );
      final t = make(cluster, _redirect(long.port, []));
      Object? error;
      try {
        await _get(t, '/');
      } catch (e) {
        error = e;
      }
      final ctx = KubeContext(
        sourcePath: '/c',
        name: 'lab',
        cluster: cluster,
        user: const KubeUser(name: 'u'),
      );
      final f = describeKubeError(error!, context: ctx);
      expect(f.kind, KubeFailureKind.tls);
      expect(f.message, contains('900 hari'));
      expect(f.message, contains('825 hari'));
      expect(f.hint, contains('menerbitkan ulang'));
      expect(f.full, isNot(contains('insecure')));
      // Rantai ke CA kubeconfig dan nama sah: boleh disematkan.
      expect(f.certificate?.pinnable, isTrue);
      expect(f.certificate?.host, 'api.lab.test');
      expect(f.certificate?.subject, contains('api.lab.test'));
    }, skip: Platform.isMacOS ? false : 'hanya berlaku di macOS');

    group('sematan sidik jari (jabat tangan sungguhan)', skip: Platform.isMacOS
        ? false
        : 'hanya berlaku di macOS', () {
      late HttpServer long;
      late String pin;
      setUpAll(() async {
        long = await _longServer(pki, 900);
        pin = sha256Fingerprint(
          certificatesFrom(File('${pki.dir.path}/long.crt').readAsBytesSync())
              .single,
        );
      });
      tearDownAll(() => long.close(force: true));

      KubeTransport pinned(
        String? fp, {
        String server = 'https://api.lab.test',
        String? caData,
        String? tlsServerName,
      }) {
        final t = KubeTransport(
          cluster: KubeCluster(
            name: 'lab',
            server: Uri.parse(server),
            caData: caData ?? pki.caB64,
            tlsServerName: tlsServerName,
          ),
          dial: _redirect(long.port, []),
          pinnedCertificate: fp,
        );
        transports.add(t);
        return t;
      }

      Future<Object?> failure(KubeTransport t) async {
        try {
          await _get(t, '/');
        } catch (e) {
          return e;
        }
        return null;
      }

      test('sidik jari cocok → tersambung', () async {
        final body = await _get(pinned(pin), '/version');
        expect(body['path'], '/version');
      });

      test('sidik jari berbeda → ditolak, kedua sidik jari disebut', () async {
        const other =
            '00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:'
            '00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF';
        final e = await failure(pinned(other));
        expect(e, isA<KubeCertificateRefusal>());
        final r = e as KubeCertificateRefusal;
        expect(r.pinnable, isFalse);
        expect(r.message, allOf(contains(other), contains(pin)));
      });

      test('sematan cocok tetapi nama tidak cocok → tetap ditolak', () async {
        // Server 127.0.0.1 tanpa tls-server-name: sertifikat hanya untuk
        // api.lab.test.
        final e = await failure(
          pinned(pin, server: 'https://127.0.0.1:${long.port}'),
        );
        expect(e, isNotNull);
        expect(e, isNot(isA<KubeCertificateRefusal>()));
      });

      test('sematan cocok tetapi CA kubeconfig lain → tetap ditolak', () async {
        final d = await Directory.systemTemp.createTemp('kube_ca2_');
        addTearDown(() => d.delete(recursive: true));
        _openssl(d.path, [
          'req', '-x509', '-newkey', 'ec', '-pkeyopt', //
          'ec_paramgen_curve:prime256v1', '-nodes', '-days', '2',
          '-subj', '/CN=HegiKetok Test CA', // nama sama, kunci lain
          '-keyout', 'ca.key', '-out', 'ca.crt',
        ]);
        final otherCa = base64.encode(File('${d.path}/ca.crt').readAsBytesSync());
        final e = await failure(pinned(pin, caData: otherCa));
        expect(e, isNotNull);
        expect(e, isNot(isA<KubeCertificateRefusal>()));
      });

      // Sematan juga MEMBATASI: sertifikat lain ditolak walau sah menurut
      // platform (keputusan pemilik "ditolak lagi bila sertifikatnya
      // berganti").
      group('sertifikat sah lain saat ada sematan', () {
        late String shortPin;
        setUpAll(() {
          shortPin = sha256Fingerprint(
            certificatesFrom(utf8.encode(pki.serverCertPem)).single,
          );
        });

        KubeTransport toShort(String? fp) {
          final t = KubeTransport(
            cluster: KubeCluster(
              name: 'lab',
              server: Uri.parse('https://api.lab.test'),
              caData: pki.caB64,
            ),
            dial: _redirect(server.port, []),
            pinnedCertificate: fp,
          );
          transports.add(t);
          return t;
        }

        test('sertifikat baru ≤ 825 hari dari CA yang sama → ditolak, kedua '
            'sidik jari disebut, tanpa permintaan terkirim', () async {
          final before = served;
          final e = await failure(toShort(pin));
          expect(e, isA<KubeCertificateRefusal>());
          final r = e as KubeCertificateRefusal;
          expect(r.pinnable, isFalse);
          expect(r.pinned, pin);
          expect(r.fingerprint, shortPin);
          expect(r.message, allOf(contains(pin), contains(shortPin)));
          expect(r.server, kubeServerIdentity(Uri.parse('https://api.lab.test')));
          expect(served, before, reason: 'tidak ada permintaan HTTP');
        });

        test('sertifikat yang sama dengan sematan → diterima', () async {
          final body = await _get(toShort(shortPin), '/sama');
          expect(body['path'], '/sama');
        });

        test('tanpa sematan → diterima seperti biasa', () async {
          final body = await _get(toShort(null), '/biasa');
          expect(body['path'], '/biasa');
        });
      });

      test('tls-server-name dipakai untuk nama yang diperiksa', () async {
        final body = await _get(
          pinned(
            pin,
            server: 'https://127.0.0.1:${long.port}',
            tlsServerName: 'api.lab.test',
          ),
          '/x',
        );
        expect(body['path'], '/x');
      });
    });

    test('insecureSkipTlsVerify → sukses walau nama & CA tak cocok', () async {
      final cluster = KubeCluster(
        name: 'lab',
        server: Uri.parse('https://127.0.0.1:${server.port}'),
        insecureSkipTlsVerify: true,
      );
      final t = make(cluster, _redirect(server.port, []));
      await _get(t, '/');
    });

    test('sertifikat klien (mTLS) dikirim', () async {
      final cluster = KubeCluster(
        name: 'lab',
        server: Uri.parse('https://api.lab.test'),
        caData: pki.caB64,
      );
      final withCert = make(
        cluster,
        _redirect(server.port, []),
        credential: KubeCredential(
          clientCertPem: pki.clientCertPem,
          clientKeyPem: pki.clientKeyPem,
        ),
      );
      final body = await _get(withCert, '/');
      expect(body['client'], contains('CN=hegi-test'));

      final without = make(cluster, _redirect(server.port, []));
      expect((await _get(without, '/'))['client'], isNull);
    });

    test('useCredential: sertifikat klien berganti → koneksi baru memakai '
        'sertifikat baru; token saja berganti → HttpClient tetap', () async {
      final cluster = KubeCluster(
        name: 'lab',
        server: Uri.parse('https://api.lab.test'),
        caData: pki.caB64,
      );
      final t = make(cluster, _redirect(server.port, []));
      expect((await _get(t, '/'))['client'], isNull);
      final before = t.httpClient;

      // Token saja (tanpa sertifikat) → tidak perlu membangun ulang.
      t.useCredential(KubeCredential(token: 'x'));
      expect(identical(t.httpClient, before), isTrue);
      expect(t.credential?.token, 'x');

      final rotated = KubeCredential(
        clientCertPem: pki.clientCertPem,
        clientKeyPem: pki.clientKeyPem,
      );
      t.useCredential(rotated);
      expect(identical(t.httpClient, before), isFalse);
      expect(identical(t.credential, rotated), isTrue);
      expect((await _get(t, '/'))['client'], contains('CN=hegi-test'));

      // PEM sama (objek lain) → tetap.
      final same = t.httpClient;
      t.useCredential(
        KubeCredential(
          clientCertPem: pki.clientCertPem,
          clientKeyPem: pki.clientKeyPem,
        ),
      );
      expect(identical(t.httpClient, same), isTrue);

      // PEM rusak → galat config; transport lama tetap dipakai.
      expect(
        () => t.useCredential(
          KubeCredential(clientCertPem: 'rusak', clientKeyPem: 'rusak'),
        ),
        throwsA(isA<KubeTransportException>()),
      );
      expect(identical(t.httpClient, same), isTrue);
      expect((await _get(t, '/'))['client'], contains('CN=hegi-test'));
    });

    test('useCredential: kredensial lebih tua diabaikan; setelah close '
        'tidak membuat HttpClient baru', () {
      final cluster = KubeCluster(
        name: 'lab',
        server: Uri.parse('https://api.lab.test'),
        caData: pki.caB64,
      );
      final older = KubeCredential(token: 'lama');
      final newer = KubeCredential(
        clientCertPem: pki.clientCertPem,
        clientKeyPem: pki.clientKeyPem,
      );
      final t = make(cluster, _redirect(server.port, []), credential: newer);
      final before = t.httpClient;
      // Permintaan paralel yang masih membawa kredensial pra-rotasi.
      t.useCredential(older);
      expect(identical(t.httpClient, before), isTrue);
      expect(identical(t.credential, newer), isTrue);

      t.close();
      t.useCredential(KubeCredential(token: 'baru'));
      expect(identical(t.httpClient, before), isTrue);
      expect(identical(t.credential, newer), isTrue);
    });

    test('insecure + CA kustom → ditolak seperti kubectl', () {
      for (final cluster in [
        KubeCluster(
          name: 'lab',
          server: Uri.parse('https://api.lab.test'),
          caData: pki.caB64,
          insecureSkipTlsVerify: true,
        ),
        KubeCluster(
          name: 'lab',
          server: Uri.parse('https://api.lab.test'),
          caFile: pki.caPath,
          insecureSkipTlsVerify: true,
        ),
      ]) {
        expect(
          () => KubeTransport(cluster: cluster, dial: directDialer()),
          throwsA(
            isA<KubeTransportException>().having(
              (e) => e.toString(),
              'pesan',
              contains('insecure-skip-tls-verify'),
            ),
          ),
        );
      }
    });

    test('proxy https yang macet di jabat tangan TLS → batas waktu', () async {
      // Menerima TCP tapi tak pernah menjawab ClientHello.
      final mute = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(mute.close);
      final held = <Socket>[];
      mute.listen(held.add);
      addTearDown(() {
        for (final s in held) {
          s.destroy();
        }
      });
      final dial = httpConnectDialer(
        Uri.parse('https://127.0.0.1:${mute.port}'),
        timeout: const Duration(milliseconds: 300),
      );
      await expectLater(
        dial('api.lab.test', 443).timeout(const Duration(seconds: 5)),
        throwsA(isA<KubeTransportException>()),
      );
    });

    test('CA rusak → KubeTransportException tanpa isi sertifikat', () {
      final cluster = KubeCluster(
        name: 'lab',
        server: Uri.parse('https://api.lab.test'),
        caData: base64.encode(utf8.encode('bukan-pem-RAHASIA')),
      );
      expect(
        () => KubeTransport(cluster: cluster, dial: directDialer()),
        throwsA(
          isA<KubeTransportException>().having(
            (e) => e.toString(),
            'pesan',
            isNot(contains('RAHASIA')),
          ),
        ),
      );
    });

    group('HTTP CONNECT', () {
      test('proxy menerima CONNECT api.lab.test:443 lalu meneruskan', () async {
        final proxy = _ConnectProxy((_) => server.port);
        await proxy.start();
        addTearDown(proxy.close);
        final cluster = KubeCluster(
          name: 'lab',
          server: Uri.parse('https://api.lab.test'),
          caData: pki.caB64,
          proxyUrl: Uri.parse('http://127.0.0.1:${proxy.port}'),
        );
        final t = make(cluster, dialerFor(cluster, const {}));
        await _get(t, '/api');
        expect(proxy.requests, hasLength(1));
        final lines = proxy.requests.single.split('\r\n');
        expect(lines.first, 'CONNECT api.lab.test:443 HTTP/1.1');
        expect(lines, contains('Host: api.lab.test:443'));
        expect(
          lines.where((l) => l.startsWith('Proxy-Authorization')),
          isEmpty,
        );
      });

      test('kredensial di URL proxy → Proxy-Authorization Basic', () async {
        final proxy = _ConnectProxy((_) => server.port);
        await proxy.start();
        addTearDown(proxy.close);
        final dial = httpConnectDialer(
          Uri.parse('http://hegi:p%40ss@127.0.0.1:${proxy.port}'),
        );
        final s = await dial('api.lab.test', 443);
        s.destroy();
        expect(
          proxy.requests.single.split('\r\n'),
          contains(
            'Proxy-Authorization: Basic '
            '${base64.encode(utf8.encode('hegi:p@ss'))}',
          ),
        );
      });

      test('byte setelah header 200 tidak hilang', () async {
        final target = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(target.close);
        target.listen((s) => s.listen((_) {}));
        final proxy = _ConnectProxy((_) => target.port, banner: 'HALO-TUNNEL');
        await proxy.start();
        addTearDown(proxy.close);
        final s = await httpConnectDialer(
          Uri.parse('http://127.0.0.1:${proxy.port}'),
        )('target.internal', 80);
        final first = await s.first.timeout(const Duration(seconds: 5));
        expect(utf8.decode(first), startsWith('HALO-TUNNEL'));
        s.destroy();
      });

      for (final (code, word) in [(407, 'autentikasi'), (403, 'menolak')]) {
        test('status $code → KubeTransportException jelas', () async {
          final proxy = _ConnectProxy(
            (_) => 0,
            reply: 'HTTP/1.1 $code Nope\r\nContent-Length: 0\r\n\r\n',
          );
          await proxy.start();
          addTearDown(proxy.close);
          final dial = httpConnectDialer(
            Uri.parse('http://u:rahasia@127.0.0.1:${proxy.port}'),
          );
          await expectLater(
            dial('api.lab.test', 443),
            throwsA(
              isA<KubeTransportException>()
                  .having((e) => e.toString(), 'pesan', contains(word))
                  .having((e) => e.toString(), 'pesan', contains('$code'))
                  .having(
                    (e) => e.toString(),
                    'tanpa sandi',
                    isNot(contains('rahasia')),
                  ),
            ),
          );
        });
      }
    });

    group('SOCKS5', () {
      test('tanpa auth, nama diselesaikan proxy (ATYP domain)', () async {
        final proxy = _Socks5Proxy({'api.lab.test': server.port});
        await proxy.start();
        addTearDown(proxy.close);
        final cluster = KubeCluster(
          name: 'lab',
          server: Uri.parse('https://api.lab.test:6443'),
          caData: pki.caB64,
          proxyUrl: Uri.parse('socks5://127.0.0.1:${proxy.port}'),
        );
        final t = make(cluster, dialerFor(cluster, const {}));
        await _get(t, '/api');
        expect(proxy.requests, ['api.lab.test:6443']);
        expect(proxy.atyps, [3]);
      });

      test('user/pass (RFC 1929) dari URL proxy', () async {
        final proxy = _Socks5Proxy(
          {'api.lab.test': server.port},
          user: 'hegi',
          pass: 'p@ss',
        );
        await proxy.start();
        addTearDown(proxy.close);
        final cluster = KubeCluster(
          name: 'lab',
          server: Uri.parse('https://api.lab.test'),
          caData: pki.caB64,
          proxyUrl: Uri.parse('socks5://hegi:p%40ss@127.0.0.1:${proxy.port}'),
        );
        final t = make(cluster, dialerFor(cluster, const {}));
        await _get(t, '/api');
        expect(proxy.requests, ['api.lab.test:443']);
      });

      test('sandi salah → KubeTransportException', () async {
        final proxy = _Socks5Proxy({}, user: 'hegi', pass: 'benar');
        await proxy.start();
        addTearDown(proxy.close);
        final dial = socks5Dialer(
          Uri.parse('socks5://hegi:salah@127.0.0.1:${proxy.port}'),
        );
        await expectLater(
          dial('api.lab.test', 443),
          throwsA(isA<KubeTransportException>()),
        );
      });

      test('host tak terjangkau → KubeTransportException', () async {
        final proxy = _Socks5Proxy({});
        await proxy.start();
        addTearDown(proxy.close);
        await expectLater(
          socks5Dialer(Uri.parse('socks5://127.0.0.1:${proxy.port}'))(
            'tidak.ada.test',
            443,
          ),
          throwsA(isA<KubeTransportException>()),
        );
      });
    });

    group('terowongan SSH (forwardDialer)', () {
      test(
        'TLS diverifikasi terhadap nama API server, bukan 127.0.0.1',
        () async {
          final opened = <String>[];
          final channels = <_FakeChannel>[];
          final dial = forwardDialer((host, port) async {
            opened.add('$host:$port');
            final ch = _FakeChannel(
              await Socket.connect(InternetAddress.loopbackIPv4, server.port),
            );
            channels.add(ch);
            return ch;
          });
          final cluster = KubeCluster(
            name: 'lab',
            server: Uri.parse('https://api.lab.test:6443'),
            caData: pki.caB64,
          );
          final t = make(cluster, dial);
          await _get(t, '/api');
          expect(opened, ['api.lab.test:6443']);
          t.close();
          // Menutup sisi lokal menutup kanal SSH.
          await Future<void>.delayed(const Duration(milliseconds: 200));
          expect(channels.single.closed, isTrue);
        },
      );

      test('kanal gagal dibuka → error diteruskan', () async {
        final dial = forwardDialer(
          (host, port) async => throw const SocketException('ditolak'),
        );
        await expectLater(dial('api.lab.test', 443), throwsException);
      });
    });
  });

  group('loopbackBridge', () {
    test('klien dibuang: sisa datanya diteruskan, seberang yang macet '
        'diputus', () async {
      final input = StreamController<List<int>>();
      // Seberang yang masih membaca: semuanya sampai.
      final got = <int>[];
      final reading = StreamController<List<int>>()
        ..stream.listen(got.addAll);
      var closed = false;
      var client = await loopbackBridge(
        input: input.stream,
        output: reading.sink,
        closeRemote: () => closed = true,
      );
      client.add(List.filled(100000, 7));
      await client.flush();
      client.destroy();
      BridgeLink.of(client)!.clientGone();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(closed, isTrue);
      expect(got, hasLength(100000));

      // Seberang yang berhenti membaca.
      final stuckInput = StreamController<List<int>>();
      final stuck = StreamController<List<int>>();
      stuck.stream.listen((_) {}).pause();
      closed = false;
      client = await loopbackBridge(
        input: stuckInput.stream,
        output: stuck.sink,
        closeRemote: () => closed = true,
      );
      client.add(Uint8List(8 << 20));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      client.destroy();
      BridgeLink.of(client)!.clientGone();
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(closed, isTrue);
    });

    test('peer harus cocok alamat + port sumber (4-tuple penuh)', () {
      final lo = InternetAddress.loopbackIPv4;
      final other = InternetAddress('127.0.0.2');
      expect(
        isBridgePeer(
          peerAddress: lo,
          peerPort: 50000,
          clientAddress: lo,
          clientPort: 50000,
        ),
        isTrue,
      );
      // Port sama, alamat lain (Linux: seluruh 127/8 ada di lo) → tolak.
      expect(
        isBridgePeer(
          peerAddress: other,
          peerPort: 50000,
          clientAddress: lo,
          clientPort: 50000,
        ),
        isFalse,
      );
      expect(
        isBridgePeer(
          peerAddress: lo,
          peerPort: 50001,
          clientAddress: lo,
          clientPort: 50000,
        ),
        isFalse,
      );
    });

    test('koneksi asing yang datang lebih dulu ditolak; hanya milik kita '
        'yang disambung', () async {
      final input = StreamController<List<int>>();
      final output = StreamController<List<int>>();
      final received = <int>[];
      output.stream.listen(received.addAll);
      Socket? rogue;
      final client = await loopbackBridge(
        input: input.stream,
        output: output.sink,
        closeRemote: () {},
        beforeConnect: (port) async {
          rogue = await Socket.connect(InternetAddress.loopbackIPv4, port);
          rogue!.add(utf8.encode('PENYUSUP'));
          await rogue!.flush();
          // Beri waktu agar listener menerimanya lebih dulu.
          await Future<void>.delayed(const Duration(milliseconds: 50));
        },
      );
      // Socket asing ditutup oleh jembatan (EOF atau reset sama-sama berarti
      // ditolak).
      await rogue!
          .drain<void>()
          .then((_) {}, onError: (_) {})
          .timeout(const Duration(seconds: 5));

      final fromRemote = StreamIterator(client);
      client.add(utf8.encode('halo'));
      input.add(utf8.encode('balasan'));
      expect(await fromRemote.moveNext(), isTrue);
      expect(utf8.decode(fromRemote.current), 'balasan');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(utf8.decode(received), 'halo');
      client.destroy();
      await input.close();
    });
  });

  group('proxyFor / dialerFor', () {
    KubeCluster c(String server, {String? proxy}) => KubeCluster(
      name: 'x',
      server: Uri.parse(server),
      proxyUrl: proxy == null ? null : Uri.parse(proxy),
    );

    final cases = <(String, KubeCluster, Map<String, String>, String?)>[
      ('tanpa proxy → langsung', c('https://k.acme.io'), {}, null),
      (
        'proxy-url http',
        c('https://k.acme.io', proxy: 'http://p:3128'),
        {},
        'http://p:3128',
      ),
      (
        'proxy-url socks5 menang atas env',
        c('https://k.acme.io', proxy: 'socks5://p:1080'),
        {'HTTPS_PROXY': 'http://env:1'},
        'socks5://p:1080',
      ),
      (
        'HTTPS_PROXY',
        c('https://k.acme.io'),
        {'HTTPS_PROXY': 'http://env:8080'},
        'http://env:8080',
      ),
      (
        'https_proxy huruf kecil',
        c('https://k.acme.io'),
        {'https_proxy': 'http://low:8080'},
        'http://low:8080',
      ),
      (
        'env tanpa skema → http',
        c('https://k.acme.io'),
        {'HTTPS_PROXY': 'corp:3128'},
        'http://corp:3128',
      ),
      (
        'NO_PROXY=.lab.test → langsung',
        c('https://api.lab.test'),
        {'HTTPS_PROXY': 'http://env:1', 'NO_PROXY': '.lab.test'},
        null,
      ),
      (
        'no_proxy domain mencakup subdomain',
        c('https://api.lab.test'),
        {'HTTPS_PROXY': 'http://env:1', 'no_proxy': 'foo, lab.test'},
        null,
      ),
      (
        'NO_PROXY tak cocok → proxy',
        c('https://api.lab.test'),
        {'HTTPS_PROXY': 'http://env:1', 'NO_PROXY': 'other.test,notlab.test'},
        'http://env:1',
      ),
      (
        'NO_PROXY=*',
        c('https://k.acme.io'),
        {'HTTPS_PROXY': 'http://env:1', 'NO_PROXY': '*'},
        null,
      ),
      (
        'NO_PROXY CIDR',
        c('https://10.1.2.3:6443'),
        {'HTTPS_PROXY': 'http://env:1', 'NO_PROXY': '10.0.0.0/8'},
        null,
      ),
      (
        'loopback tak pernah lewat proxy env',
        c('https://127.0.0.1:6550'),
        {'HTTPS_PROXY': 'http://env:1'},
        null,
      ),
      (
        'server http memakai HTTP_PROXY, bukan HTTPS_PROXY',
        c('http://k.acme.io'),
        {'HTTPS_PROXY': 'http://env:1'},
        null,
      ),
    ];
    for (final (name, cluster, env, want) in cases) {
      test(name, () {
        expect(proxyFor(cluster, env)?.toString(), want);
      });
    }

    test('userinfo proxy tak bisa di-decode → pesan jelas tanpa isinya', () {
      expect(
        () => dialerFor(
          c('https://k', proxy: 'http://hegi:rahasia%ff@p:3128'),
          const {},
        ),
        throwsA(
          isA<KubeTransportException>().having(
            (e) => e.toString(),
            'pesan',
            allOf(isNot(contains('rahasia')), isNot(contains('hegi'))),
          ),
        ),
      );
    });

    test('skema proxy tak didukung → KubeTransportException', () {
      expect(
        () => dialerFor(c('https://k', proxy: 'ftp://p:21'), const {}),
        throwsA(isA<KubeTransportException>()),
      );
    });

    test('dialerFor memakai proxy env yang dipilih', () async {
      final target = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(target.close);
      target.listen((s) => s.listen((_) {}));
      final proxy = _ConnectProxy((_) => target.port);
      await proxy.start();
      addTearDown(proxy.close);
      final dial = dialerFor(c('https://k.acme.io'), {
        'HTTPS_PROXY': 'http://127.0.0.1:${proxy.port}',
      });
      final s = await dial('k.acme.io', 443);
      s.destroy();
      expect(proxy.requests.single, startsWith('CONNECT k.acme.io:443 '));
    });
  });
}
