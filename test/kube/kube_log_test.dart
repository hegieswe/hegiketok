// `KubeClient.openLog`: query, galat, stream diam, penutupan, dan keepalive
// TCP yang akhirnya mengenali koneksi mati.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/socket_bridge.dart';

import '../support/fake_kube_api.dart';

const _path = '/api/v1/namespaces/shop/pods/api-0/log';
const _secret = 'ISI-RAHASIA';

Future<void> _until(bool Function() cond, String what) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > const Duration(seconds: 10)) fail('Menunggu $what');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Tunggu [bytes] berhenti naik, di bawah beberapa MB (penyangga soket).
Future<void> _plateau(int Function() bytes) async {
  const quiet = Duration(milliseconds: 400);
  final sw = Stopwatch()..start();
  var last = -1;
  while (bytes() != last) {
    if (sw.elapsed > const Duration(seconds: 10)) fail('terus naik: $last');
    last = bytes();
    expect(last, lessThan(8 * 1024 * 1024));
    await Future<void>.delayed(quiet);
  }
  expect(last, greaterThan(0));
}

Matcher _failure(KubeFailureKind kind, [Object message = anything]) =>
    isA<KubeFailure>()
        .having((f) => f.kind, 'kind', kind)
        .having((f) => f.full, 'pesan', message)
        .having((f) => f.full, 'pesan', isNot(contains(_secret)));

void main() {
  late FakeKubeApi api;
  final clients = <KubeClient>[];

  setUp(() async => api = await FakeKubeApi.start());
  tearDown(() async {
    for (final c in clients) {
      c.close();
    }
    clients.clear();
    await api.close();
  });

  KubeClient client({Duration timeout = const Duration(seconds: 30)}) {
    const user = KubeUser(name: 'u', token: 'tok-1');
    final ctx = KubeContext(
      sourcePath: '/tes/config',
      name: 'fake',
      cluster: KubeCluster(name: 'fake', server: api.url),
      user: user,
    );
    final c = KubeClient(
      context: ctx,
      transport: KubeTransport(cluster: ctx.cluster, dial: directDialer()),
      credentials: KubeCredentialProvider(user),
      requestTimeout: timeout,
      watchIdleTimeout: timeout,
    );
    clients.add(c);
    return c;
  }

  test('query lengkap, selalu timestamps', () async {
    api.onLog = (l) => l.end();
    final c = client();
    await c.openLog('shop', 'api-0', const LogQuery()).drain<void>();
    await c
        .openLog(
          'shop',
          'api-0',
          LogQuery(
            container: 'app',
            follow: true,
            tailLines: 0,
            sinceTime: DateTime.utc(2026, 12, 12, 1, 2, 3, 4, 5).toLocal(),
            previous: true,
          ),
        )
        .drain<void>();
    expect(api.logStreams.first.uri.path, _path);
    expect(api.logStreams.first.uri.queryParameters, {'timestamps': 'true'});
    expect(api.logStreams.last.uri.queryParameters, {
      'timestamps': 'true',
      'container': 'app',
      'follow': 'true',
      'tailLines': '0',
      'sinceTime': '2026-12-12T01:02:03.004005Z',
      'previous': 'true',
    });
  });

  test('byte diteruskan apa adanya, selesai saat container selesai', () async {
    // UTF-8 terpotong dan biner: tidak di-decode di sini.
    final data = [0xe2, 0x82, 0x00, 0xff, 0x0a];
    api.onLog = (l) {
      l.write(data);
      l.end();
    };
    final got = await client()
        .openLog('shop', 'api-0', const LogQuery(follow: true))
        .expand((b) => b)
        .toList();
    expect(got, data);
  });

  test('stream yang diam melewati semua batas waktu tetap hidup', () async {
    final c = client(timeout: const Duration(milliseconds: 80));
    final got = <int>[];
    Object? error;
    final sub = c
        .openLog('shop', 'api-0', const LogQuery(follow: true))
        .listen(got.addAll, onError: (Object e) => error = e);
    await _until(() => api.logStreams.isNotEmpty, 'log');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(error, isNull);
    api.logStreams.single.write([65]);
    await _until(() => got.isNotEmpty, 'data');
    await sub.cancel();
  });

  test('header yang tidak datang gagal saat batas waktu', () async {
    api.latency = const Duration(seconds: 2);
    final c = client(timeout: const Duration(milliseconds: 80));
    await expectLater(
      c.openLog('shop', 'api-0', const LogQuery()),
      emitsInOrder([
        emitsError(_failure(KubeFailureKind.unreachable)),
        emitsDone,
      ]),
    );
  });

  test('403 menyebut pods/log, 404, dan 400 dari server', () async {
    api.forbid(_path);
    final c = client();
    Stream<List<int>> log() => c.openLog('shop', 'api-0', const LogQuery());
    await expectLater(
      log(),
      emitsError(
        _failure(
          KubeFailureKind.forbidden,
          contains('Tidak ada izin get pods/log "api-0"'),
        ),
      ),
    );
    api
      ..unforbid(_path)
      ..override(_path, {
        'kind': 'Status',
        'message': 'container "app" in pod "api-0" is waiting to start',
      }, status: 400);
    await expectLater(
      log(),
      emitsError(_failure(KubeFailureKind.other, contains('waiting'))),
    );
  });

  test('koneksi putus di tengah: galat tanpa isi log', () async {
    final outcomes = <KubeFailure?>[];
    final c = client()..onOutcome = outcomes.add;
    api.onLog = (l) async {
      l.write(utf8.encode(_secret));
      await l.flush();
      l.destroy();
    };
    await expectLater(
      c.openLog('shop', 'api-0', const LogQuery(follow: true)),
      emitsInOrder([
        utf8.encode(_secret),
        emitsError(_failure(KubeFailureKind.unreachable)),
        emitsDone,
      ]),
    );
    // Satu log yang putus (mis. kubelet-nya mati) bukan kabar tentang API.
    expect(outcomes, [null]);
  });

  test('kubelet yang diam: galat menunjuk node, cluster tidak dilaporkan '
      'bermasalah', () async {
    api.latency = const Duration(seconds: 2);
    final outcomes = <KubeFailure?>[];
    final c = client(timeout: const Duration(milliseconds: 80))
      ..onOutcome = outcomes.add;
    await expectLater(
      c.openLog('shop', 'api-0', const LogQuery()),
      emitsError(
        _failure(KubeFailureKind.unreachable, contains('Node tempat pod')),
      ),
    );
    expect(outcomes, isEmpty);
    api
      ..latency = Duration.zero
      ..override(_path, 'dial tcp: i/o timeout', status: 500);
    await expectLater(
      c.openLog('shop', 'api-0', const LogQuery()),
      emitsError(_failure(KubeFailureKind.server)),
    );
    expect(outcomes, [null]);
  });

  test('API server tidak bisa dihubungi: tetap dilaporkan', () async {
    final outcomes = <KubeFailure?>[];
    final c = client()..onOutcome = outcomes.add;
    await api.close();
    await expectLater(
      c.openLog('shop', 'api-0', const LogQuery()),
      emitsError(
        _failure(
          KubeFailureKind.unreachable,
          isNot(contains('Node tempat pod')),
        ),
      ),
    );
    expect(outcomes.single!.kind, KubeFailureKind.unreachable);
  });

  test('membatalkan langganan menutup soket', () async {
    final sub = client()
        .openLog('shop', 'api-0', const LogQuery(follow: true))
        .listen((_) {});
    await _until(() => api.logStreams.isNotEmpty, 'log');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await sub.cancel();
    await _until(() => api.logStreams.single.closed, 'soket tertutup');
    await _until(() => api.openConnections == 0, 'tanpa sisa');
  });

  test('batal sebelum header datang', () async {
    api.latency = const Duration(milliseconds: 300);
    final sub = client()
        .openLog('shop', 'api-0', const LogQuery(follow: true))
        .listen((_) {}, onError: (Object e) => fail('$e'));
    await _until(() => api.requestCount('') == 1, 'permintaan');
    await sub.cancel();
    await _until(() => api.openConnections == 0, 'soket tertutup');
  });

  test(
    'klien ditutup: log berakhir dengan alasan, juga yang belum terbuka',
    () async {
      final c = client();
      final a = expectLater(
        c.openLog('shop', 'api-0', const LogQuery(follow: true)),
        emitsInOrder([emitsError(_failure(KubeFailureKind.other)), emitsDone]),
      );
      await _until(() => api.logStreams.isNotEmpty, 'log');
      api.latency = const Duration(seconds: 1);
      final b = expectLater(
        c.openLog('shop', 'api-0', const LogQuery(follow: true)),
        emitsInOrder([emitsError(_failure(KubeFailureKind.other)), emitsDone]),
      );
      await _until(() => api.requestCount('') == 2, 'permintaan kedua');
      c.close();
      await a;
      await b;
      await expectLater(
        c.openLog('shop', 'api-0', const LogQuery()),
        emitsError(_failure(KubeFailureKind.other, contains('ditutup'))),
      );
    },
  );

  test('langganan yang dijeda menahan server', () async {
    final sub = client()
        .openLog('shop', 'api-0', const LogQuery(follow: true))
        .listen(null);
    var got = 0;
    sub
      ..onData((b) => got += b.length)
      ..pause();
    await _until(() => api.logStreams.isNotEmpty, 'log');
    final l = api.logStreams.single;
    var sent = 0;
    final pump = () async {
      for (var i = 0; i < 800; i++) {
        l.write(Uint8List(64 * 1024));
        await l.flush();
        sent++;
      }
    }();
    await _plateau(() => sent * 64 * 1024);
    sub.resume();
    await pump;
    await _until(() => got == 800 * 64 * 1024, 'semua data');
    await sub.cancel();
  });

  group('keepalive TCP', () {
    final on = Platform.isMacOS ? 8 : 9; // SO_KEEPALIVE
    int read(Socket s, int level, int option) => s
        .getRawOption(RawSocketOption(level, option, Uint8List(4)))
        .buffer
        .asByteData()
        .getInt32(0, Endian.host);

    void expectOn(Socket s) {
      expect(read(s, RawSocketOption.levelSocket, on), isNot(0));
      if (Platform.isMacOS) {
        expect(read(s, RawSocketOption.levelTcp, 0x10), 30);
        expect(read(s, RawSocketOption.levelTcp, 0x101), 10);
        expect(read(s, RawSocketOption.levelTcp, 0x102), 6);
      }
    }

    test('aktif di koneksi langsung', () async {
      final s = await directDialer()('127.0.0.1', api.url.port);
      addTearDown(s.destroy);
      expectOn(s);
    });

    for (final scheme in ['http', 'socks5']) {
      test('proxy $scheme: aktif di soket ke proxy, bukan di jembatan '
          'loopback-nya', () async {
        final proxy = await ServerSocket.bind('127.0.0.1', 0);
        addTearDown(proxy.close);
        proxy.listen((s) {
          s.done.ignore();
          s.listen((data) {
            if (scheme == 'http') {
              s.write('HTTP/1.1 200 OK\r\n\r\n');
            } else if (data.length == 3) {
              s.add([5, 0]);
            } else {
              s.add([5, 0, 0, 1, 127, 0, 0, 1, 0, 0]);
            }
          }, onError: (_) {});
        });
        final uri = Uri.parse('$scheme://127.0.0.1:${proxy.port}');
        final outer = <Socket>[];
        await IOOverrides.runZoned(
          () async {
            final s = await (scheme == 'http'
                ? httpConnectDialer(uri)
                : socks5Dialer(uri))('api.test', 443);
            addTearDown(s.destroy);
            expectOn(outer.first);
          },
          socketConnect:
              (host, port, {sourceAddress, sourcePort = 0, timeout}) async {
                final s = await Zone.root.run(
                  () => Socket.connect(host, port, timeout: timeout),
                );
                outer.add(s);
                return s;
              },
        );
      });
    }

    test('platform yang menolak opsi tidak menggagalkan koneksi', () async {
      final s = await Socket.connect('127.0.0.1', api.url.port);
      s.destroy();
      enableKeepAlive(s); // soket sudah tertutup: opsinya ditolak
    });
  });
}
