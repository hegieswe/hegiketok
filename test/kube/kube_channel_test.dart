// Kanal WebSocket exec dan port-forward: izin, jabat tangan, batas bingkai,
// tekanan balik dua arah, dan penutupan tanpa sisa.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_channel.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/protection.dart';

import '../support/fake_kube_api.dart';

const _execPath = '/api/v1/namespaces/shop/pods/api-0/exec';
const _forwardPath = '/api/v1/namespaces/shop/pods/api-0/portforward';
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

Matcher _rejected({
  KubeFailureKind? kind,
  bool unsupported = false,
  Object message = anything,
}) => throwsA(
  isA<ChannelRejected>()
      .having(
        (r) => r.websocketUnsupported,
        'websocketUnsupported',
        unsupported,
      )
      .having((r) => r.failure.kind, 'kind', kind ?? anything)
      .having((r) => r.failure.full, 'pesan', message)
      .having((r) => '$r', 'toString', isNot(contains(_secret))),
);

final _denied = throwsA(isA<AccessDenied>());

void main() {
  late FakeKubeApi api;
  final clients = <KubeClient>[];
  var level = ProtectionLevel.careful;
  var route = 'a';
  var now = Duration.zero;
  late KubeAccess access;

  setUp(() async {
    api = await FakeKubeApi.start();
    level = ProtectionLevel.careful;
    route = 'a';
    now = Duration.zero;
    access = KubeAccess(
      level: () => level,
      globalReadOnly: () => false,
      routeIdentity: () => route,
      clock: () => now,
    );
  });
  tearDown(() async {
    for (final c in clients) {
      c.close();
    }
    clients.clear();
    await api.close();
  });

  KubeClient client({
    KubeUser user = const KubeUser(name: 'u', token: 'tok-1'),
    KubeCredentialProvider? credentials,
    Uri? server,
    KubeCluster? cluster,
    RawDialer? dial,
    Duration requestTimeout = const Duration(seconds: 30),
    Duration pingInterval = const Duration(seconds: 30),
  }) {
    final ctx = KubeContext(
      sourcePath: '/tes/config',
      name: 'fake',
      cluster: cluster ?? KubeCluster(name: 'fake', server: server ?? api.url),
      user: user,
    );
    final c = KubeClient(
      context: ctx,
      transport: KubeTransport(
        cluster: ctx.cluster,
        dial: dial ?? directDialer(),
      ),
      credentials: credentials ?? KubeCredentialProvider(user),
      requestTimeout: requestTimeout,
      channelPingInterval: pingInterval,
    );
    clients.add(c);
    return c;
  }

  Future<AccessGrant> grant(
    KubeAction a, {
    String target = 'shop/api-0/app',
  }) async =>
      (await access.request(a, target: target, confirm: (_) async => const Clicked()))!;

  Future<KubeChannel> exec(
    KubeClient c, {
    AccessGrant? with_,
    String pod = 'api-0',
    List<String> command = const ['sh'],
    bool tty = true,
    bool stdin = true,
  }) async => c.openExec(
    namespace: 'shop',
    pod: pod,
    container: 'app',
    command: command,
    tty: tty,
    stdin: stdin,
    grant: with_ ?? await grant(KubeAction.shell),
  );

  Future<KubeChannel> forward(
    KubeClient c, {
    AccessGrant? with_,
    String namespace = 'shop',
    String pod = 'api-0',
    String kind = 'service',
    String name = 'api',
  }) async => c.openPortForward(
    namespace: namespace,
    pod: pod,
    port: 8080,
    targetKind: kind,
    targetName: name,
    grant:
        with_ ??
        await grant(KubeAction.portForward, target: 'shop/$kind/$name'),
  );

  /// Kanal exec yang terbuka, kedua sisinya.
  Future<(KubeChannel, FakeChannel)> open([KubeClient? c]) async {
    final ch = await exec(c ?? client());
    return (ch, api.channels.last);
  }

  group('jabat tangan', () {
    test(
      'exec: satu permintaan, query, v5 lalu v4, token hanya di header',
      () async {
        final ch = await exec(client(), command: ['sh', '-c', 'echo a&b c']);
        expect(ch.protocol, 'v5.channel.k8s.io');
        expect(api.requestCount(''), 1);
        final s = api.channels.single;
        expect(s.offered, ['v5.channel.k8s.io', 'v4.channel.k8s.io']);
        expect(s.uri.path, _execPath);
        expect(s.uri.queryParametersAll, {
          'container': ['app'],
          'command': ['sh', '-c', 'echo a&b c'],
          'stdin': ['true'],
          'stdout': ['true'],
          'stderr': ['false'],
          'tty': ['true'],
        });
        expect(api.authorizations, ['Bearer tok-1']);
        expect('${s.uri}${s.offered}', isNot(contains('tok-1')));
      },
    );

    test('exec tanpa tty dan stdin: stderr terpisah', () async {
      await exec(client(), tty: false, stdin: false);
      final q = api.channels.single.uri.queryParameters;
      expect(q['stdin'], isNull);
      expect(q['tty'], isNull);
      expect(q['stderr'], 'true');
    });

    test('port-forward: hanya v4, satu port', () async {
      final ch = await forward(client());
      expect(ch.protocol, 'v4.channel.k8s.io');
      final s = api.channels.single;
      expect(s.offered, ['v4.channel.k8s.io']);
      expect(s.uri.path, _forwardPath);
      expect(s.uri.queryParametersAll, {
        'ports': ['8080'],
      });
    });

    test('server memilih v4 untuk exec', () async {
      api.chooseProtocol = (_) => 'v4.channel.k8s.io';
      expect((await exec(client())).protocol, 'v4.channel.k8s.io');
    });

    for (final p in [
      'spdy/3.1',
      'v5.channel.k8s.io, v4.channel.k8s.io',
      null,
    ]) {
      test('subprotokol $p ditolak dan soketnya ditutup', () async {
        api.chooseProtocol = (_) => p;
        await expectLater(
          exec(client()),
          _rejected(kind: KubeFailureKind.other, message: contains('protokol')),
        );
        await _until(() => api.openConnections == 0, 'soket tertutup');
      });
    }

    test('Sec-WebSocket-Accept salah ditolak', () async {
      api.wrongAccept = true;
      await expectLater(exec(client()), _rejected(kind: KubeFailureKind.other));
      await _until(() => api.openConnections == 0, 'soket tertutup');
    });

    for (final h in ['Sec-WebSocket-Protocol', 'Sec-WebSocket-Accept']) {
      test(
        '$h ganda ditolak, soket ditutup, bukan gangguan jaringan',
        () async {
          api.repeatedHeader = h;
          final outcomes = <KubeFailure?>[];
          final c = client()..onOutcome = outcomes.add;
          await expectLater(
            exec(c),
            _rejected(
              kind: KubeFailureKind.other,
              message: contains('tidak sesuai protokol'),
            ),
          );
          await _until(() => api.openConnections == 0, 'soket tertutup');
          expect(outcomes, [null]);
        },
      );
    }

    test('bingkai yang datang bersama header 101 tidak hilang', () async {
      api.afterUpgrade = FakeChannel.frame(2, [1, 65, 66]);
      final (ch, _) = await open();
      final (n, data) = await ch.frames.first;
      expect(
        [n, data],
        [
          1,
          [65, 66],
        ],
      );
    });

    test('path server (Rancher) ikut dipakai', () async {
      api.basePath = '/k8s/clusters/c-abc';
      await exec(client());
      expect(api.channels.single.uri.path, _execPath);
    });

    test('TLS dengan CA sendiri lewat kanal bastion', () async {
      final dir = await Directory.systemTemp.createTemp('kube_ws_tls_');
      addTearDown(() => dir.delete(recursive: true));
      final r = Process.runSync('openssl', [
        'req', '-x509', '-newkey', 'ec', //
        '-pkeyopt', 'ec_paramgen_curve:prime256v1', '-nodes', '-days', '2',
        '-subj', '/CN=api.lab.test',
        '-addext', 'subjectAltName=DNS:api.lab.test',
        '-addext', 'extendedKeyUsage=serverAuth',
        '-keyout', 'k', '-out', 'c',
      ], workingDirectory: dir.path);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final tls = await SecureServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        SecurityContext()
          ..useCertificateChain('${dir.path}/c')
          ..usePrivateKey('${dir.path}/k'),
      );
      addTearDown(tls.close);
      tls.listen((s) async {
        final up = await Socket.connect('127.0.0.1', api.url.port);
        s.addStream(up).whenComplete(s.destroy).ignore();
        up.addStream(s).whenComplete(up.destroy).ignore();
      }, onError: (_) {});
      final dialed = <String>[];
      final c = client(
        cluster: KubeCluster(
          name: 'c',
          server: Uri.parse('https://10.1.2.3:6443'),
          tlsServerName: 'api.lab.test',
          caData: base64.encode(File('${dir.path}/c').readAsBytesSync()),
        ),
        dial: forwardDialer((h, p) async {
          dialed.add('$h:$p');
          return _SocketChannel(await Socket.connect('127.0.0.1', tls.port));
        }),
      );
      final (ch, s) = await open(c);
      expect(dialed, ['10.1.2.3:6443']);
      // Besar: melewati banyak rekaman TLS.
      final big = Uint8List.fromList(List.generate(300000, (i) => i * 7 & 255));
      ch.send(0, big);
      await _until(() => s.receivedBytes == big.length, 'data sampai');
      expect(s.received.single.$2, big);
      s.send(1, big);
      expect((await ch.frames.first).$2, big);
      await _until(() => s.closed, 'soket tertutup lewat bastion');
    });
  });

  group('izin', () {
    test('target dihitung sendiri dan tidak bisa bertabrakan', () {
      expect(execTarget('shop', 'api-0', 'app'), 'shop/api-0/app');
      expect(forwardTarget('shop', 'Service', 'api'), 'shop/service/api');
      expect(execTarget('a/b', 'c', 'd'), isNot(execTarget('a', 'b/c', 'd')));
      for (final bad in ['', '.', '..']) {
        expect(() => execTarget('a', bad, 'c'), throwsArgumentError);
        expect(() => forwardTarget(bad, 'pod', 'c'), throwsArgumentError);
      }
    });

    test(
      'izin untuk pod, container, atau aksi lain: tidak ada permintaan',
      () async {
        final c = client();
        await expectLater(exec(c, pod: 'api-1'), _denied);
        await expectLater(
          exec(
            c,
            with_: await grant(KubeAction.shell, target: 'shop/api-0/db'),
          ),
          _denied,
        );
        await expectLater(
          exec(c, with_: await grant(KubeAction.portForward)),
          _denied,
        );
        await expectLater(
          forward(
            c,
            with_: await grant(KubeAction.shell, target: 'shop/service/api'),
          ),
          _denied,
        );
        expect(api.openConnections, 0);
        expect(api.requestCount(''), 0);
      },
    );

    test('port-forward: target, namespace, dan pod harus cocok', () async {
      final c = client();
      await expectLater(
        forward(
          c,
          with_: await grant(
            KubeAction.portForward,
            target: 'shop/service/lain',
          ),
        ),
        _denied,
      );
      await expectLater(forward(c, namespace: 'lain'), _denied);
      await expectLater(forward(c, kind: 'pod', name: 'api-9'), _denied);
      // Ejaan lain dari pod tidak melewati pemeriksaan nama pod.
      await expectLater(
        forward(
          c,
          kind: 'Pod',
          name: 'api-9',
          with_: await grant(KubeAction.portForward, target: 'shop/pod/api-9'),
        ),
        _denied,
      );
      for (final kind in ['pods', 'po', 'job', 'pod ', '']) {
        await expectLater(
          forward(c, kind: kind, name: 'api-9'),
          throwsArgumentError,
        );
      }
      expect(api.requestCount(''), 0);
      await forward(c, kind: 'pod', name: 'api-0');
      for (final kind in [
        'deployment',
        'statefulset',
        'daemonset',
        'replicaset',
      ]) {
        await forward(c, kind: kind);
      }
      expect(api.channels, hasLength(5));
    });

    test('izin habis pakai, dan ditolak bila tingkat berubah', () async {
      final c = client();
      final g = await grant(KubeAction.shell);
      await exec(c, with_: g);
      await expectLater(exec(c, with_: g), _denied);
      final late_ = await grant(KubeAction.shell);
      level = ProtectionLevel.readOnly;
      await expectLater(exec(c, with_: late_), _denied);
      expect(api.requestCount(''), 1);
    });

    group('login yang lama', () {
      late Completer<void> gate;
      late AccessGrant g;
      late Future<KubeChannel> opening;

      setUp(() async {
        gate = Completer<void>();
        final creds = _rotating(before: () => gate.future);
        g = await grant(KubeAction.shell);
        opening = exec(
          client(user: _execUser, credentials: creds.provider),
          with_: g,
        )..ignore();
        await _until(() => creds.runs() == 1, 'plugin berjalan');
      });

      test('lebih dari 30 detik tetap membuka, izinnya habis pakai', () async {
        // Terpakai sejak awal: tidak bisa dipakai lagi selagi menunggu.
        expect(() => g.consume(KubeAction.shell), _denied);
        expect(() => g.lease(KubeAction.shell), _denied);
        now = const Duration(seconds: 100);
        gate.complete();
        expect((await opening).closed, isFalse);
        await expectLater(exec(clients.last, with_: g), _denied);
        expect(api.requestCount(''), 1);
      });

      for (final (name, change) in <(String, void Function())>[
        ('mode hanya-baca', () => level = ProtectionLevel.readOnly),
        ('ganti jalur', () => route = 'b'),
      ]) {
        test('$name selagi menunggu: tidak ada yang terkirim', () async {
          change();
          gate.complete();
          await expectLater(opening, _denied);
          expect(api.requestCount(''), 0);
          await _until(() => api.openConnections == 0, 'koneksi ditutup');
        });
      }
    });

    test('izin kedaluwarsa ditolak sebelum plugin login jalan', () async {
      final creds = _rotating();
      final g = await grant(KubeAction.shell);
      now = const Duration(seconds: 31);
      await expectLater(
        exec(
          client(user: _execUser, credentials: creds.provider),
          with_: g,
        ),
        _denied,
      );
      expect(creds.runs(), 0);
    });

    test('satu izin sewa membuka satu kanal', () async {
      final lease = (await grant(KubeAction.shell)).lease(KubeAction.shell);
      final c = client();
      await exec(c, with_: lease.issue());
      await exec(c, with_: lease.issue());
      expect(api.channels, hasLength(2));
    });
  });

  group('kegagalan membuka', () {
    test('401: login ulang sekali, izin yang sama', () async {
      api.requiredToken = 'tok-2';
      final creds = _rotating();
      final ch = await exec(
        client(user: _execUser, credentials: creds.provider),
      );
      expect(creds.runs(), 2);
      expect(api.requestCount(_execPath), 2);
      expect(ch.closed, isFalse);
    });

    test('401: akses yang ditolak selagi login ulang tidak diulang', () async {
      api.requiredToken = 'tok-2';
      late final ({KubeCredentialProvider provider, int Function() runs}) creds;
      creds = _rotating(
        before: () async {
          if (creds.runs() == 2) level = ProtectionLevel.readOnly;
        },
      );
      await expectLater(
        exec(client(user: _execUser, credentials: creds.provider)),
        _denied,
      );
      expect(api.requestCount(_execPath), 1);
    });

    test('kredensial tetap ditolak: plugin tidak dijalankan lagi', () async {
      api.requiredToken = 'tidak-pernah';
      final creds = _rotating();
      final c = client(user: _execUser, credentials: creds.provider);
      await expectLater(exec(c), _rejected(kind: KubeFailureKind.auth));
      await expectLater(exec(c), _rejected(kind: KubeFailureKind.auth));
      await expectLater(forward(c), _rejected(kind: KubeFailureKind.auth));
      expect(creds.runs(), 2);
    });

    test('403 menyebut izin yang kurang', () async {
      api
        ..forbid(_execPath)
        ..forbid(_forwardPath);
      final c = client();
      await expectLater(
        exec(c),
        _rejected(
          kind: KubeFailureKind.forbidden,
          message: contains('Tidak ada izin get pods/exec "api-0"'),
        ),
      );
      await expectLater(
        forward(c),
        _rejected(
          kind: KubeFailureKind.forbidden,
          message: contains('Tidak ada izin get pods/portforward "api-0"'),
        ),
      );
    });

    test(
      '403 dari server yang meminta verb lain: verb server yang disebut',
      () async {
        api.override(_execPath, {
          'kind': 'Status',
          'reason': 'Forbidden',
          'message':
              'pods "api-0" is forbidden: User "u" cannot create resource '
              '"pods/exec" in API group "" in the namespace "shop"',
          'details': {'name': 'api-0', 'kind': 'pods'},
        }, status: 403);
        await expectLater(
          exec(client()),
          _rejected(message: contains('Tidak ada izin create pods/exec')),
        );
      },
    );

    Map<String, Object> status(String message) => {
      'kind': 'Status',
      'reason': 'BadRequest',
      'message': message,
    };
    for (final (name, code, body, unsupported) in <(String, int, Object, bool)>[
      ('200 biasa', 200, '<html>$_secret</html>', true),
      ('400 bukan Status', 400, 'Bad Request $_secret', true),
      (
        '400 header upgrade hilang',
        400,
        status('Upgrade request required'),
        true,
      ),
      ('400 container salah', 400, status('container app is not valid'), false),
      ('405', 405, status('method'), true),
      ('426', 426, '', true),
      ('404', 404, status('pods "api-0" not found'), false),
      ('407', 407, '', false),
      ('429', 429, '', false),
      ('500', 500, status('unable to upgrade connection'), false),
      ('502 proxy', 502, '<html></html>', false),
      ('302 SSO', 302, '', false),
    ]) {
      test('$name → websocketUnsupported: $unsupported', () async {
        api.override(_execPath, body, status: code);
        await expectLater(exec(client()), _rejected(unsupported: unsupported));
        expect(api.requestCount(''), 1);
      });
    }

    test('balasan 200 tanpa akhir: langsung diputus', () async {
      api.override(_execPath, 'x', stall: true);
      await expectLater(exec(client()), _rejected(unsupported: true));
      await _until(() => api.stalledConnectionsClosed == 1, 'soket tertutup');
    });

    test('401 dan 403 bukan tanda WebSocket tidak didukung', () async {
      for (final code in [401, 403]) {
        api.override(_execPath, 'x', status: code);
        await expectLater(exec(client()), _rejected());
      }
    });

    test('jaringan mati → unreachable, bukan unsupported', () async {
      final c = client(
        dial: (_, _) async => throw const SocketException('refused'),
      );
      await expectLater(exec(c), _rejected(kind: KubeFailureKind.unreachable));
    });

    test(
      'kubelet yang diam atau 5xx: cluster tidak dilaporkan bermasalah',
      () async {
        api.stallUpgrades = true;
        final outcomes = <KubeFailure?>[];
        final c = client(requestTimeout: const Duration(milliseconds: 150))
          ..onOutcome = outcomes.add;
        for (final f in [() => exec(c), () => forward(c)]) {
          await expectLater(
            f(),
            _rejected(
              kind: KubeFailureKind.unreachable,
              message: allOf(contains('Node tempat pod'), contains('api-0')),
            ),
          );
        }
        expect(outcomes, isEmpty);
        api.override(_execPath, 'dial tcp: i/o timeout', status: 504);
        await expectLater(exec(c), _rejected(kind: KubeFailureKind.server));
        expect(outcomes, [null]);
      },
    );

    test('dial dan login yang gagal tetap dilaporkan', () async {
      final outcomes = <KubeFailure?>[];
      final c = client(
        dial: (_, _) async => throw const SocketException('refused'),
      )..onOutcome = outcomes.add;
      await expectLater(exec(c), _rejected(kind: KubeFailureKind.unreachable));
      api.requiredToken = 'lain';
      final d = client()..onOutcome = outcomes.add;
      await expectLater(exec(d), _rejected(kind: KubeFailureKind.auth));
      expect(outcomes.map((f) => f?.kind), [
        KubeFailureKind.unreachable,
        KubeFailureKind.auth,
      ]);
    });

    test('perintah yang dipantulkan server tidak tampil', () async {
      const url = 'https://n:10250/exec/shop/api-0/app';
      for (final echo in [
        'Post "$url?command=sh&command=$_secret": dial tcp: timeout',
        'bad /exec?container=app&amp;command=$_secret',
        'bad %3Fcommand%3Dsh%26command%3D$_secret',
        'bad command=sh -c $_secret',
      ]) {
        for (final code in [400, 418, 502]) {
          for (final body in [
            echo,
            {'kind': 'Status', 'message': echo},
          ]) {
            api.override(_execPath, body, status: code);
            await expectLater(
              exec(client()),
              _rejected(
                unsupported: code == 400 && body is String,
                message: isNot(contains(_secret)),
              ),
            );
          }
        }
      }
      // Pesan tanpa URL tetap utuh.
      api.override(_execPath, 'error dialing backend: timeout', status: 502);
      await expectLater(
        exec(client()),
        _rejected(message: contains('error dialing backend: timeout')),
      );
    });

    test('upgrade yang tidak dijawab gagal saat batas waktu', () async {
      api.stallUpgrades = true;
      final c = client(requestTimeout: const Duration(milliseconds: 150));
      await expectLater(exec(c), _rejected(kind: KubeFailureKind.unreachable));
      await _until(() => api.openConnections == 0, 'soket tertutup');
    });

    test('klien ditutup selagi membuka atau menunggu login', () async {
      api.stallUpgrades = true;
      final c = client();
      final a = expectLater(exec(c), _rejected(message: contains('ditutup')));
      await _until(() => api.requestCount('') == 1, 'permintaan');
      c.close();
      await a;
      await _until(() => api.openConnections == 0, 'soket tertutup');
      await expectLater(exec(c), _rejected(message: contains('ditutup')));

      final creds = _rotating(before: () => Completer<void>().future);
      final d = client(user: _execUser, credentials: creds.provider);
      final b = expectLater(exec(d), _rejected(message: contains('ditutup')));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      d.close();
      await b;
    });
  });

  group('bingkai masuk', () {
    test('kanal dan isi diteruskan, juga pesan yang terpecah', () async {
      final (ch, s) = await open();
      final got = <List<Object>>[];
      ch.frames.listen((f) => got.add([f.$1, f.$2]));
      s
        ..send(1, [1, 2])
        ..send(2, [])
        ..raw(FakeChannel.frame(2, [1, 7], fin: false))
        // Ping berisi di sela pecahan tidak boleh merusak pesannya.
        ..raw(FakeChannel.frame(9, [0, 0]))
        ..raw(FakeChannel.frame(0, [8, 9]));
      await _until(() => got.length == 3, 'tiga pesan');
      await _until(() => s.pongs.length == 1, 'pong');
      expect(s.pongs.single, [0, 0]);
      expect(got[0], [
        1,
        [1, 2],
      ]);
      expect(got[1], [2, <int>[]]);
      expect(got[2], [
        1,
        [7, 8, 9],
      ]);
    });

    test('header terbelah per byte tetap terbaca', () async {
      final (ch, s) = await open();
      final first = ch.frames.first;
      for (final b in FakeChannel.frame(2, [1, ...List.filled(300, 5)])) {
        s.raw([b]);
        await s.flush();
        await Future<void>.delayed(Duration.zero);
      }
      expect((await first).$2, List.filled(300, 5));
    });

    final huge = kMaxChannelMessage + 1;
    Uint8List lengthOnly(int len) => Uint8List(10)
      ..[0] = 0x82
      ..[1] = 127
      ..buffer.asByteData().setUint64(2, len);
    for (final (name, frames) in <(String, List<List<int>>)>[
      ('terlalu besar', [lengthOnly(huge)]),
      ('panjang negatif', [lengthOnly(-1)]),
      (
        'pecahan yang menumpuk',
        [
          FakeChannel.frame(2, [1], fin: false),
          for (var i = 0; i < 5; i++)
            FakeChannel.frame(
              0,
              Uint8List(kMaxChannelMessage ~/ 4),
              fin: false,
            ),
        ],
      ),
      ('teks', [FakeChannel.frame(1, utf8.encode(_secret))]),
      ('tanpa nomor kanal', [FakeChannel.frame(2, const [])]),
      ('opcode tak dikenal', [FakeChannel.frame(3, utf8.encode(_secret))]),
      (
        'lanjutan tanpa awal',
        [
          FakeChannel.frame(0, [1, 2]),
        ],
      ),
      (
        'ditutup di tengah pesan',
        [
          FakeChannel.frame(2, [1, 2], fin: false),
          FakeChannel.frame(8, [3, 232]),
        ],
      ),
      (
        'bertopeng',
        [
          [0x82, 0x81, 0, 0, 0, 0, 1],
        ],
      ),
    ]) {
      test('rusak ($name): kanal tertutup dengan alasan', () async {
        final (ch, s) = await open();
        final done = ch.frames.drain<void>();
        frames.forEach(s.raw);
        await done.timeout(const Duration(seconds: 5));
        await ch.done;
        expect(ch.closed, isTrue);
        expect(ch.failure!.kind, KubeFailureKind.other);
        expect(ch.failure!.full, contains('protokol'));
        expect(ch.failure!.full, isNot(contains(_secret)));
        await _until(() => s.closed, 'soket tertutup');
      });
    }

    test('penutupan rapi: isi terakhir sampai, tanpa kegagalan', () async {
      final (ch, s) = await open();
      s.send(3, utf8.encode('{}'));
      await s.close();
      expect(await ch.frames.length, 1);
      await ch.done;
      expect(ch.failure, isNull);
    });

    test('kode galat dan koneksi putus menjadi alasan', () async {
      final (a, sa) = await open();
      await sa.close(1011);
      await a.frames.drain<void>();
      await a.done;
      expect(a.failure!.full, contains('1011'));

      final (b, sb) = await open();
      sb.destroy();
      await b.frames.drain<void>();
      await b.done;
      expect(b.failure!.kind, KubeFailureKind.unreachable);
    });

    test('tidak dibatasi waktu setelah terbuka', () async {
      final c = client(requestTimeout: const Duration(milliseconds: 80));
      final (ch, s) = await open(c);
      final first = ch.frames.first;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      s.send(1, [9]);
      expect((await first).$2, [9]);
    });
  });

  group('tekanan balik', () {
    const chunk = 64 * 1024;
    const total = 800; // 50 MB

    test('frames dijeda: server ikut tertahan, lalu semua sampai', () async {
      final (ch, s) = await open();
      var got = 0;
      final sub = ch.frames.listen((f) => got += f.$2.length);
      sub.pause();
      var sent = 0;
      final pump = () async {
        for (var i = 0; i < total; i++) {
          s.send(1, Uint8List(chunk));
          await s.flush();
          sent++;
        }
      }();
      await _plateau(() => sent * chunk);
      expect(got, 0);
      sub.resume();
      await pump;
      await _until(() => got == total * chunk, 'semua data');
    });

    test(
      'server lambat: flush menunggu, antrean terbatas, data utuh',
      () async {
        final (ch, s) = await open();
        s.pauseReading();
        var sent = 0;
        var peak = 0;
        final pump = () async {
          for (var i = 0; i < total; i++) {
            ch.send(0, Uint8List(chunk)..fillRange(0, chunk, i & 255));
            if (ch.bufferedBytes > peak) peak = ch.bufferedBytes;
            await ch.flush();
            sent++;
          }
        }();
        await _plateau(() => sent * chunk);
        expect(peak, lessThanOrEqualTo(2 * (chunk + 1)));
        s.resumeReading();
        await pump;
        await _until(() => s.receivedBytes == total * chunk, 'semua data');
        expect(s.allMasked, isTrue);
        for (var i = 0; i < total; i++) {
          expect(s.received[i].$2.first, i & 255);
          expect(s.received[i].$2.last, i & 255);
        }
      },
    );

    test('flush selesai bila kanal putus selagi menunggu', () async {
      final (ch, s) = await open();
      ch.frames.listen((_) {});
      s.pauseReading();
      for (var i = 0; i < 400; i++) {
        ch.send(0, Uint8List(chunk));
      }
      final f = ch.flush();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(ch.bufferedBytes, greaterThan(0));
      s.destroy();
      await f.timeout(const Duration(seconds: 5));
      await ch.done.timeout(const Duration(seconds: 5));
      expect(ch.bufferedBytes, 0);
      expect(ch.failure, isNotNull);
    });
  });

  group('ping', () {
    // dart:io menutup soket bila pong tidak tiba dalam satu selang. Selang
    // pendek hanya untuk server yang memang tidak menjawab (tutup = hasil
    // yang diharapkan); tes "tetap hidup" memakai selang yang tahan beban,
    // karena pong dari server palsu di isolate yang sama bisa telat bila
    // event loop tersendat (4 proses tes, Docker, GC).
    const fast = Duration(milliseconds: 80);
    const steady = Duration(milliseconds: 400);

    test('kanal diam tetap hidup selama server menjawab ping', () async {
      final (ch, s) = await open(client(pingInterval: steady));
      ch.frames.listen((_) {});
      await _until(() => s.pings >= 3, 'ping');
      expect(ch.closed, isFalse);
    });

    test('server yang tidak menjawab ping: kanal berakhir', () async {
      final (ch, s) = await open(client(pingInterval: fast));
      s.answerPings = false;
      await ch.frames.drain<void>().timeout(const Duration(seconds: 5));
      await ch.done;
      expect(ch.failure!.kind, KubeFailureKind.unreachable);
      expect(ch.failure!.full, contains('tidak merespons'));
      await _until(() => s.closed, 'soket tertutup');
    });

    test('frames yang dijeda lama bukan tanda kanal mati', () async {
      final (ch, s) = await open(client(pingInterval: steady));
      final got = <int>[];
      final sub = ch.frames.listen((f) => got.add(f.$2.single));
      sub.pause();
      await Future<void>.delayed(steady * 4);
      expect(ch.closed, isFalse);
      s.send(1, [1]);
      sub.resume();
      await _until(() => got.isNotEmpty, 'data');
    });

    test('server yang lama tidak membaca bukan tanda kanal mati', () async {
      final (ch, s) = await open(client(pingInterval: steady));
      ch.frames.listen((_) {});
      s.pauseReading();
      for (var i = 0; i < 200; i++) {
        ch.send(0, Uint8List(64 * 1024));
      }
      await Future<void>.delayed(steady * 4);
      expect(ch.closed, isFalse);
      s.resumeReading();
      await ch.flush();
      await _until(() => s.received.length == 200, 'semua data');
    });
  });

  group('penutupan', () {
    test(
      'close(): data yang sudah dikirim sampai, lalu soket tertutup',
      () async {
        final (ch, s) = await open();
        ch.send(0, [1, 2, 3]);
        final frames = ch.frames.drain<void>();
        await ch.close();
        await frames;
        expect(s.received.single.$2, [1, 2, 3]);
        expect(s.closeCode, 1000);
        expect(ch.failure, isNull);
        await _until(() => api.openConnections == 0, 'soket tertutup');
        // Sesudahnya semuanya tidak berbuat apa-apa.
        ch.send(0, [4]);
        await ch.flush();
        await ch.close();
      },
    );

    test('close() tidak menunggu server yang macet', () async {
      final (ch, s) = await open();
      s.pauseReading();
      for (var i = 0; i < 400; i++) {
        ch.send(0, Uint8List(64 * 1024));
      }
      final f = ch.flush();
      await ch.close().timeout(const Duration(seconds: 3));
      await f;
      expect(ch.bufferedBytes, 0);
    });

    test('membatalkan langganan frames menutup kanal', () async {
      final (ch, s) = await open();
      await ch.frames.listen((_) {}).cancel();
      await ch.done;
      await _until(() => s.closed, 'soket tertutup');
    });

    test('klien ditutup: semua kanal berakhir dengan alasan', () async {
      final c = client();
      final (a, _) = await open(c);
      final b = await forward(c); // frames-nya tidak pernah didengarkan
      final frames = a.frames.drain<void>();
      c.close();
      await frames;
      await Future.wait([a.done, b.done]);
      expect(a.failure!.full, contains('ditutup'));
      expect(b.closed, isTrue);
      await _until(() => api.openConnections == 0, 'soket tertutup');
    });

    test('tidak ada timer atau galat async yang tersisa', () async {
      final timers = <Timer>[];
      final errors = <Object>[];
      await runZonedGuarded(
        () async {
          for (final end in <Future<void> Function(KubeChannel, FakeChannel)>[
            (ch, s) => ch.close(),
            (ch, s) async => clients.last.close(),
            (ch, s) async => s.destroy(),
            (ch, s) => s.close(),
            (ch, s) async => s.raw([0x83, 0]),
          ]) {
            final (ch, s) = await open(client());
            ch.frames.listen((_) {});
            ch.send(0, [1]);
            await end(ch, s);
            await ch.done;
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        },
        (e, _) => errors.add(e),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, d, f) {
            final t = parent.createTimer(zone, d, f);
            timers.add(t);
            return t;
          },
        ),
      );
      for (final c in clients) {
        c.close();
      }
      expect(errors, isEmpty);
      expect(timers, isNotEmpty);
      expect(timers.where((t) => t.isActive), isEmpty);
    });
  });

  test('can: subresource ikut diperiksa', () async {
    api.accessPolicy = (a) => a['subresource'] != 'exec';
    final c = client();
    expect(
      await c.can('get', FakeKubeApi.pods, subresource: 'exec', name: 'x'),
      isFalse,
    );
    expect(await c.can('get', FakeKubeApi.pods), isTrue);
    expect(api.accessReviews.first['subresource'], 'exec');
    expect(api.accessReviews.last.containsKey('subresource'), isFalse);
  });
}

const _execUser = KubeUser(
  name: 'u',
  exec: KubeExecConfig(command: 'fake-login'),
);

/// Plugin login palsu: tiap jalan menghasilkan `tok-<n>`.
({KubeCredentialProvider provider, int Function() runs}) _rotating({
  Future<void> Function()? before,
}) {
  var runs = 0;
  final p = KubeCredentialProvider(
    _execUser,
    env: () async => {},
    run: (exe, args, {environment}) async {
      final n = ++runs;
      await before?.call();
      return ProcessResult(
        1,
        0,
        jsonEncode({
          'kind': 'ExecCredential',
          'status': {'token': 'tok-$n'},
        }),
        '',
      );
    },
  );
  return (provider: p, runs: () => runs);
}

/// Kanal "direct-tcpip" palsu di atas socket lokal.
class _SocketChannel implements SSHSocket {
  _SocketChannel(this._s);
  final Socket _s;

  @override
  Stream<Uint8List> get stream => _s;
  @override
  StreamSink<List<int>> get sink => _s;
  @override
  Future<void> get done => _s.done;
  @override
  Future<void> close() async => _s.destroy();
  @override
  void destroy() => _s.destroy();
  @override
  Future<void> flush() => _s.flush();
}
