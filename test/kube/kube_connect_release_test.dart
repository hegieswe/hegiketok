// Soket yang dipegang server setelah upaya menyambung dibatalkan. Servernya
// menerima TCP lalu diam: tidak menjawab, dan tidak menutup walau klien sudah
// selesai mengirim.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';

class _Mute {
  _Mute._(this._server);

  final ServerSocket _server;
  int accepted = 0;
  final open = <Socket>{};
  int get port => _server.port;

  static Future<_Mute> start() async {
    final m = _Mute._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    m._server.listen((s) {
      m.accepted++;
      m.open.add(s);
      s.listen(
        (_) {},
        onDone: () {
          m.open.remove(s);
          s.destroy();
        },
        onError: (_) {
          m.open.remove(s);
        },
      );
    });
    return m;
  }

  Future<void> close() async {
    for (final s in open.toList()) {
      s.destroy();
    }
    await _server.close();
  }
}

class _Channel implements SSHSocket {
  _Channel(this._s);
  final Socket _s;
  final _never = Completer<void>();

  @override
  Stream<Uint8List> get stream => _s;
  @override
  StreamSink<List<int>> get sink => _s;
  @override
  Future<void> get done => _s.done;

  /// Seperti kanal SSH sungguhan: menunggu seberang ikut menutup.
  @override
  Future<void> close() => _never.future;
  @override
  void destroy() => _s.destroy();
  @override
  Future<void> flush() => _s.flush();
}

/// Proxy CONNECT atau SOCKS5 (tanpa auth) yang selalu menyambung ke [target].
Future<ServerSocket> _proxy(int target, {required bool socks}) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((c) async {
    final up = await Socket.connect(InternetAddress.loopbackIPv4, target);
    up.listen(c.add, onDone: c.destroy, onError: (_) => c.destroy());
    var stage = 0;
    final head = <int>[];
    c.listen(
      (d) {
        if (stage == 2) return up.add(d);
        head.addAll(d);
        if (socks && stage == 0 && head.length >= 3) {
          head.removeRange(0, 3);
          stage = 1;
          c.add([5, 0]);
        } else if (socks && stage == 1 && head.length >= 7 + head[4]) {
          stage = 2;
          c.add([5, 0, 0, 1, 127, 0, 0, 1, 0, 0]);
        } else if (!socks && latin1.decode(head).endsWith('\r\n\r\n')) {
          stage = 2;
          c.write('HTTP/1.1 200 OK\r\n\r\n');
        }
      },
      onDone: up.destroy,
      onError: (_) => up.destroy(),
    );
    unawaited(c.done.then((_) {}, onError: (_) {}));
    unawaited(up.done.then((_) {}, onError: (_) {}));
  });
  return server;
}

Future<void> _until(bool Function() ok, {String? reason}) async {
  final w = Stopwatch()..start();
  while (!ok() && w.elapsed < const Duration(seconds: 3)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(ok(), isTrue, reason: reason);
}

void main() {
  late _Mute mute;
  setUp(() async => mute = await _Mute.start());
  tearDown(() => mute.close());

  KubeClient client(
    RawDialer dial, {
    Duration request = const Duration(milliseconds: 150),
    Duration handshake = kDialTimeout,
  }) {
    final cluster = KubeCluster(
      name: 'c',
      server: Uri.parse('https://127.0.0.1:${mute.port}'),
      insecureSkipTlsVerify: true,
    );
    final context = KubeContext(
      sourcePath: '/x',
      name: 'x',
      cluster: cluster,
      user: const KubeUser(name: 'u', token: 't'),
    );
    final c = KubeClient(
      context: context,
      transport: KubeTransport(
        cluster: cluster,
        dial: dial,
        handshakeTimeout: handshake,
      ),
      credentials: KubeCredentialProvider(context.user),
      requestTimeout: request,
    );
    addTearDown(c.close);
    return c;
  }

  final routes = <String, Future<RawDialer> Function()>{
    'langsung': () async => directDialer(),
    'proxy HTTP': () async {
      final p = await _proxy(mute.port, socks: false);
      addTearDown(p.close);
      return httpConnectDialer(Uri.parse('http://127.0.0.1:${p.port}'));
    },
    'proxy SOCKS5': () async {
      final p = await _proxy(mute.port, socks: true);
      addTearDown(p.close);
      return socks5Dialer(Uri.parse('socks5://127.0.0.1:${p.port}'));
    },
    'bastion': () async => forwardDialer(
      (host, port) async => _Channel(await Socket.connect(host, port)),
    ),
    // Proxy-nya sendiri yang diam, di tiap tahap.
    'proxy HTTPS diam': () async =>
        httpConnectDialer(Uri.parse('https://127.0.0.1:${mute.port}')),
    'proxy HTTP diam': () async =>
        httpConnectDialer(Uri.parse('http://127.0.0.1:${mute.port}')),
    'proxy SOCKS5 diam': () async =>
        socks5Dialer(Uri.parse('socks5://127.0.0.1:${mute.port}')),
  };

  for (final MapEntry(key: name, value: route) in routes.entries) {
    group(name, () {
      test('batas waktu permintaan melepas soketnya', () async {
        final c = client(await route());
        for (var i = 0; i < 3; i++) {
          await expectLater(c.version(), throwsA(anything));
        }
        expect(mute.accepted, 3);
        await _until(() => mute.open.isEmpty, reason: '${mute.open.length}');
      });

      test('close() melepas soketnya', () async {
        final c = client(await route(), request: const Duration(minutes: 1));
        final results = [for (var i = 0; i < 3; i++) c.version()];
        final ended = Future.wait([
          for (final r in results) expectLater(r, throwsA(anything)),
        ]);
        await _until(() => mute.accepted == 3);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(mute.open, hasLength(3));
        c.close();
        await ended.timeout(const Duration(seconds: 2));
        await _until(() => mute.open.isEmpty, reason: '${mute.open.length}');
      });
    });
  }

  test('jabat tangan TLS punya batas waktu sendiri, dengan alasannya',
      () async {
    final c = client(
      directDialer(),
      request: const Duration(minutes: 1),
      handshake: const Duration(milliseconds: 200),
    );
    await expectLater(
      c.version().timeout(const Duration(seconds: 3)),
      throwsA(
        isA<KubeFailure>()
            .having((f) => f.kind, 'kind', KubeFailureKind.unreachable)
            .having((f) => f.message, 'message', contains('jabat tangan TLS')),
      ),
    );
    await _until(() => mute.open.isEmpty);
  });
}
