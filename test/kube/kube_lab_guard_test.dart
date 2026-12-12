// Pengaman tes integrasi: hanya lab lokal yang boleh dihubungi, dan lab yang
// mati menjadi alasan "dilewati". Tidak membutuhkan lab menyala.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../support/kube_lab.dart';

void main() {
  late Directory dir;
  var dials = <String>[];

  setUp(() {
    dir = Directory.systemTemp.createTempSync('hegi-lab-guard');
    dials = [];
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<Socket> recording(String host, int port) {
    dials.add('$host:$port');
    throw const SocketException('tes: tidak boleh tersambung');
  }

  String config(
    String server, {
    String cluster = 'k3d-hegilab',
    String extra = '',
    String user = 'token: palsu',
    String more = '',
  }) =>
      (File('${dir.path}/config')..writeAsStringSync('''
apiVersion: v1
kind: Config
clusters:
- name: $cluster
  cluster:
    server: $server
$extra
users:
- name: u
  user:
    $user
contexts:
- name: c
  context: {cluster: $cluster, user: u}
$more
'''))
          .path;

  test('hanya localhost persis atau IP loopback yang dianggap loopback', () {
    for (final ok in [
      'https://127.0.0.1:6550',
      'https://127.0.0.2:6550',
      'https://localhost:6550',
      'https://LOCALHOST:6550',
      'https://[::1]:6550',
    ]) {
      expect(nonLoopbackReason(Uri.parse(ok)), isNull, reason: ok);
    }
    for (final bad in [
      'https://127.0.0.1.example.com:6550',
      'https://127.example.com',
      'https://127.0.0.1x:6550',
      'https://localhost.example.com:6550',
      'https://localhost-prod:6550',
      'https://localhost@api.example.com',
      'https://127.0.0.1:6550@api.example.com',
      'https://x@127.0.0.1:6550',
      'https://0.0.0.0:6550',
      'https://10.0.0.1:6443',
      'https://[2001:db8::1]:6443',
      'https://[::ffff:10.0.0.1]:6443',
      'https://k3d-hegilab-server-0:6443',
      'http://127.0.0.1:6550',
      '127.0.0.1:6550',
      '',
    ]) {
      final uri = Uri.tryParse(bad);
      if (uri == null) continue;
      expect(nonLoopbackReason(uri), isNotNull, reason: bad);
    }
  });

  test('server bukan loopback ditolak sebelum ada koneksi', () async {
    for (final server in [
      'https://api.example.com:6443',
      'https://127.0.0.1.example.com:6550',
      'https://localhost.example.com:6550',
      labBastionServer,
    ]) {
      final why = await kubeLabSkipReason(
        path: config(server),
        dial: recording,
      );
      expect(why, contains('bukan loopback'), reason: server);
      expect(() => labSession(config(server)), throwsStateError);
    }
    expect(dials, isEmpty);
  });

  test('cluster lain, proxy, plugin login, TLS mati, atau banyak konteks '
      'ditolak sebelum ada koneksi', () async {
    const lab = 'https://127.0.0.1:6550';
    for (final (name, path) in [
      ('cluster lain', () => config(lab, cluster: 'produksi')),
      (
        'proxy',
        () =>
            config(lab, extra: '    proxy-url: http://proxy.example.com:3128'),
      ),
      (
        'insecure',
        () => config(lab, extra: '    insecure-skip-tls-verify: true'),
      ),
      ('exec', () => config(lab, user: 'exec: {command: login}')),
      ('auth-provider', () => config(lab, user: 'auth-provider: {name: gcp}')),
      (
        'dua konteks',
        () => config(
          lab,
          more: '- name: lain\n  context: {cluster: k3d-hegilab, user: u}',
        ),
      ),
    ]) {
      final p = path();
      expect(
        await kubeLabSkipReason(path: p, dial: recording),
        isNotNull,
        reason: name,
      );
      expect(() => labSession(p), throwsStateError, reason: name);
    }
    expect(dials, isEmpty);
  });

  test(
    'lab mati atau belum dibuat → alasan, hanya loopback yang di-dial',
    () async {
      expect(
        await kubeLabSkipReason(path: '${dir.path}/hilang', dial: recording),
        contains('k8s-up'),
      );
      expect(dials, isEmpty);
      expect(
        await kubeLabSkipReason(
          path: config('https://127.0.0.1:6550'),
          dial: recording,
        ),
        contains('tidak menjawab'),
      );
      expect(dials, isNotEmpty);
      expect(dials.toSet(), {'127.0.0.1:6550'});

      // Port yang sungguh tertutup, dengan dialer asli.
      final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = s.port;
      await s.close();
      expect(
        await kubeLabSkipReason(path: config('https://127.0.0.1:$port')),
        contains('tidak menjawab'),
      );
    },
  );

  test('server yang diam dilewati setelah batas waktu', () async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(s.close);
    final held = <Socket>[];
    s.listen(held.add);
    final sw = Stopwatch()..start();
    final why = await kubeLabSkipReason(
      path: config('https://127.0.0.1:${s.port}'),
      timeout: const Duration(milliseconds: 300),
    );
    expect(why, contains('tidak menjawab'));
    expect(held, isNotEmpty);
    expect(sw.elapsed, lessThan(const Duration(seconds: 3)));
    for (final h in held) {
      h.destroy();
    }
  });

  test('alasan tidak memuat isi kubeconfig', () async {
    for (final path in [
      config('https://api.example.com', user: 'token: RAHASIA-PALSU'),
      config('https://127.0.0.1:6550', user: 'token: RAHASIA-PALSU'),
    ]) {
      final why = await kubeLabSkipReason(path: path, dial: recording);
      expect(why, isNot(contains('RAHASIA')));
    }
  });

  /// Gagal karena [why] (bukan karena sebab lain), tanpa isi kubeconfig.
  Matcher broken(String why) => throwsA(
    isA<LabClientBroken>().having(
      (e) => e.message,
      'pesan',
      allOf(contains(why), isNot(contains('RAHASIA'))),
    ),
  );

  test('kubeconfig ada tetapi tidak terbaca → gagal, bukan dilewati', () async {
    for (final user in ['token: RAHASIA-PALSU: x', 'token: {a: RAHASIA}']) {
      await expectLater(
        kubeLabSkipReason(
          path: config('https://127.0.0.1:6550', user: user),
          dial: recording,
        ),
        broken('tidak terbaca'),
        reason: user,
      );
    }
    expect(dials, isEmpty);
  });

  group('server loopback yang menjawab', () {
    late SecurityContext tls;
    late String ca;

    setUp(() {
      void openssl(List<String> args) {
        final r = Process.runSync('openssl', args, workingDirectory: dir.path);
        expect(r.exitCode, 0, reason: '${r.stderr}');
      }

      const key = [
        '-newkey',
        'ec',
        '-pkeyopt',
        'ec_paramgen_curve:prime256v1',
        '-nodes', //
      ];
      openssl([
        'req', '-x509', ...key, '-days', '2', '-subj', '/CN=CA tes', //
        '-keyout', 'ca.key', '-out', 'ca.crt',
      ]);
      openssl([
        'req', '-new', ...key, '-subj', '/CN=tes', //
        '-keyout', 'tls.key', '-out', 'tls.csr',
      ]);
      File('${dir.path}/ext').writeAsStringSync(
        'subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n',
      );
      openssl([
        'x509', '-req', '-in', 'tls.csr', '-CA', 'ca.crt', //
        '-CAkey', 'ca.key', '-CAcreateserial', '-days', '2',
        '-extfile', 'ext', '-out', 'tls.crt',
      ]);
      tls = SecurityContext()
        ..useCertificateChain('${dir.path}/tls.crt')
        ..usePrivateKey('${dir.path}/tls.key');
      ca =
          '    certificate-authority-data: '
          '${base64.encode(File('${dir.path}/ca.crt').readAsBytesSync())}';
    });

    Future<String> serve(void Function(HttpRequest) handle) async {
      final s = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        tls,
      );
      addTearDown(() => s.close(force: true));
      s.listen(handle);
      return 'https://127.0.0.1:${s.port}';
    }

    void Function(HttpRequest) reply(int status, String body) => (req) {
      req.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(body)
        ..close();
    };
    const version = '{"major":"1","minor":"31","gitVersion":"v1.31.5"}';
    const short = Duration(milliseconds: 500);

    Future<String?> check(String server, {String? extra}) => kubeLabSkipReason(
      path: config(server, extra: extra ?? ca, user: 'token: RAHASIA-PALSU'),
      timeout: short,
    );

    test('sehat → tes dijalankan', () async {
      expect(await check(await serve(reply(200, version))), isNull);
    });

    test('sertifikat, kredensial, atau balasan gagal diolah → gagal, bukan '
        'dilewati', () async {
      final ok = await serve(reply(200, version));
      await expectLater(
        check(ok, extra: ''),
        broken('Sertifikat TLS'),
        reason: 'sertifikat',
      );
      for (final (status, body, why) in [
        (401, '{"kind":"Status","code":401}', 'Kredensial ditolak'),
        (403, '{"kind":"Status","code":403}', 'Tidak ada izin'),
        (500, 'rusak', 'HTTP 500'),
        (200, 'bukan json', 'tidak bisa dibaca'),
        (200, '[]', 'Balasan'),
      ]) {
        await expectLater(
          check(await serve(reply(status, body))),
          broken(why),
          reason: '$status $body',
        );
      }
    });

    test('TLS dijawab tetapi klien macet → gagal, bukan dilewati', () async {
      await expectLater(check(await serve((_) {})), broken('batas waktu'));
    });

    test('kredensial tidak bisa dibaca sebelum koneksi → gagal', () async {
      await expectLater(
        kubeLabSkipReason(
          path: config(
            'https://127.0.0.1:6550',
            user: 'client-certificate-data: "%%"',
          ),
          dial: recording,
        ),
        broken('base64'),
      );
      expect(dials, isEmpty);
    });
  });

  group('kesiapan isi lab', () {
    Map<String, dynamic> pod(
      String ns,
      String name,
      String app, {
      bool ready = true,
      int restarts = 0,
      Map<String, dynamic> state = const {'running': <String, dynamic>{}},
      Map<String, dynamic> last = const {},
    }) => {
      'kind': 'Pod',
      'metadata': {
        'namespace': ns,
        'name': name,
        'labels': {'app': app},
      },
      'status': {
        'containerStatuses': [
          {
            'ready': ready,
            'restartCount': restarts,
            'state': state,
            'lastState': last,
          },
        ],
      },
    };
    List<Object?> full() => [
      for (final (ns, app, n) in [
        ('shop', 'api', 3),
        ('shop', 'web', 2),
        ('batch', 'db', 2),
        ('batch', 'node-agent', 3),
        ('team-a', 'sample', 1),
        ('load', 'pause', 500),
      ])
        for (var i = 0; i < n; i++) pod(ns, '$app-$i', app),
      pod('shop', 'crasher-x', 'crasher', ready: false, restarts: 2),
      pod(
        'shop',
        'hungry-x',
        'hungry',
        ready: false,
        last: {
          'terminated': {'reason': 'OOMKilled'},
        },
      ),
      pod(
        'shop',
        'worker-x',
        'worker',
        ready: false,
        state: {
          'waiting': {'reason': 'ImagePullBackOff'},
        },
      ),
      {
        'kind': 'Pod',
        'metadata': {
          'namespace': 'shop',
          'name': 'pending-x',
          'labels': {'app': 'pending'},
        },
        'status': {'phase': 'Pending'},
      },
      {
        'kind': 'Event',
        'reason': 'BackOff',
        'count': 4,
        'metadata': {'name': 'e', 'namespace': 'shop'},
        'involvedObject': {'name': 'crasher-x'},
      },
      {
        'kind': 'Job',
        'metadata': {'name': 'tick-1', 'namespace': 'batch'},
        'status': {
          'conditions': [
            {'type': 'Complete', 'status': 'True'},
          ],
        },
      },
    ];

    test('lengkap → siap', () {
      expect(labPending(full(), nodesWithMetrics: 3), isEmpty);
    });

    test('yang belum siap disebut satu per satu', () {
      final young = full()
        ..removeWhere((o) {
          final m = (o! as Map)['metadata'] as Map;
          return m['name'] == 'pause-7' ||
              m['name'] == 'tick-1' ||
              m['name'] == 'e';
        });
      expect(labPending(young, nodesWithMetrics: 0), [
        'pod load/pause siap 499/500',
        'crasher belum CrashLoopBackOff',
        'CronJob batch/tick belum selesai sekali',
        'metrik node 0/3',
      ]);
      expect(labPending(const [], nodesWithMetrics: 3), hasLength(11));
    });
  });

  test('kapan pod yang terus gagal dimulai ulang', () {
    final end = DateTime.utc(2026, 1, 1, 12);
    Map<String, dynamic> pod(String state, int restarts, [String? reason]) => {
      'status': {
        'containerStatuses': [
          {
            'restartCount': restarts,
            'ready': state == 'running',
            'state': {
              state: {'reason': ?reason},
            },
            'lastState': {
              'terminated': {'finishedAt': end.toIso8601String()},
            },
          },
        ],
      },
    };
    Duration? left(Map<String, dynamic> p) =>
        labRestartsIn(p, end.add(const Duration(seconds: 5)));
    const crash = 'CrashLoopBackOff';
    expect(left(pod('waiting', 1, crash)), const Duration(seconds: 5));
    expect(left(pod('waiting', 3, crash)), const Duration(seconds: 35));
    expect(left(pod('waiting', 6, crash)), const Duration(seconds: 295));
    expect(left(pod('waiting', 400, crash)), const Duration(seconds: 295));
    expect(left(pod('running', 400)), isNull);
    expect(left(pod('terminated', 400, 'Error')), isNull);
    expect(left({'status': <String, dynamic>{}}), isNull);
  });

  test('pod uji: hanya milik sendiri dan sisa lama yang boleh dihapus', () {
    final now = DateTime(2026, 1, 1, 12);
    final own = newLabProbeName(now);
    final old = newLabProbeName(now.subtract(const Duration(minutes: 11)));
    final other =
        'hegi-probe-1-'
        '${now.subtract(const Duration(minutes: 1)).millisecondsSinceEpoch}';
    expect(
      staleLabProbes(
        [own, old, other, 'sample', 'hegi-probe-penting', 'x-$old'],
        own: own,
        now: now,
      ),
      [own, old],
    );
  });

  group('via bastion', () {
    late String key;
    setUp(() {
      key = (File('${dir.path}/key')..writeAsStringSync('palsu')).path;
    });

    test('hanya nama server lab persis, dan hanya bastion loopback yang '
        'di-dial', () async {
      for (final server in [
        'https://127.0.0.1:6550',
        'https://api.example.com:6443',
        'https://k3d-hegilab-server-0.example.com:6443',
        'https://k3d-hegilab-server-0:443',
        'https://k3d-hegilab-server-01:6443',
        'https://x@k3d-hegilab-server-0:6443',
        'https://k3d-hegilab-server-0:6443/lain',
        'http://k3d-hegilab-server-0:6443',
      ]) {
        expect(
          await kubeLabBastionSkipReason(
            path: config(server),
            keyPath: key,
            dial: recording,
          ),
          contains('bukan $labBastionServer'),
          reason: server,
        );
        expect(
          () => labBastionContext(config(server)),
          throwsStateError,
          reason: server,
        );
      }
      expect(dials, isEmpty);

      expect(
        await kubeLabBastionSkipReason(
          path: config(labBastionServer),
          keyPath: key,
          dial: recording,
        ),
        contains('tidak menjawab'),
      );
      expect(dials, ['127.0.0.1:2201']);
    });

    test('proxy ditolak dan key yang hilang menjadi alasan', () async {
      expect(
        await kubeLabBastionSkipReason(
          path: config(
            labBastionServer,
            extra: '    proxy-url: socks5://proxy.example.com:1080',
          ),
          keyPath: key,
          dial: recording,
        ),
        contains('proxy-url'),
      );
      expect(
        await kubeLabBastionSkipReason(
          path: config(labBastionServer),
          keyPath: '${dir.path}/tanpa-key',
          dial: recording,
        ),
        contains('Key SSH'),
      );
      expect(dials, isEmpty);
    });
  });
}
