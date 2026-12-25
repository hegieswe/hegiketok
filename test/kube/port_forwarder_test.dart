// Mesin port-forward: pemeriksaan target, pendengar lokal, data dua arah
// dengan tekanan balik, batas koneksi, pemilihan pod, izin, dan penutupan
// tanpa sisa.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show FlutterError;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/port_forwarder.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/ssh/ssh_errors.dart';

import '../support/fake_kube_api.dart';

const _pods = FakeKubeApi.pods;
const _services = FakeKubeApi.services;
const _podPath = '/api/v1/namespaces/shop/pods/api-0';
const _forwardPath = '$_podPath/portforward';
const _secret = 'ISI-RAHASIA';

Future<void> _until(bool Function() cond, String what) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > const Duration(seconds: 20)) fail('Menunggu $what');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _settle([int ms = 150]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

/// Tunggu [bytes] berhenti naik, di bawah beberapa MB (penyangga soket).
Future<int> _plateau(int Function() bytes) async {
  final sw = Stopwatch()..start();
  var last = -1;
  while (bytes() != last || last == 0) {
    if (sw.elapsed > const Duration(seconds: 15)) fail('terus naik: $last');
    last = bytes();
    expect(last, lessThan(8 * 1024 * 1024));
    await _settle(400);
  }
  return last;
}

Map<String, dynamic> _pod(
  String name, {
  String? uid,
  bool ready = true,
  bool terminating = false,
  String phase = 'Running',
  Map<String, String> labels = const {'app': 'api'},
  String? owner,
  List<Map<String, Object>> ports = const [
    {'name': 'http', 'containerPort': 8080},
    {'name': 'dns', 'containerPort': 53, 'protocol': 'UDP'},
  ],
}) => {
  'metadata': {
    'name': name,
    'namespace': 'shop',
    'uid': uid ?? 'uid-$name',
    'labels': labels,
    if (terminating) 'deletionTimestamp': '2026-12-12T00:00:00Z',
    if (owner != null)
      'ownerReferences': [
        {'uid': owner, 'kind': 'X', 'name': 'x'},
      ],
  },
  'spec': {
    'containers': [
      {'name': 'app', 'ports': ports},
    ],
  },
  'status': {
    'phase': phase,
    'conditions': [
      {'type': 'Ready', 'status': ready ? 'True' : 'False'},
    ],
  },
};

Map<String, dynamic> _service({
  String uid = 'svc-1',
  Map<String, String>? selector = const {'app': 'api'},
  String? type,
  List<Map<String, Object>> ports = const [
    {'name': 'web', 'port': 18080, 'targetPort': 'http'},
    {'name': 'angka', 'port': 81, 'targetPort': 9000},
    {'name': 'polos', 'port': 82},
    {'name': 'dns', 'port': 53, 'protocol': 'UDP', 'targetPort': 53},
    {'name': 'dns-tcp', 'port': 53, 'protocol': 'TCP', 'targetPort': 5353},
    {'name': 'sctp', 'port': 99, 'protocol': 'SCTP'},
  ],
}) => {
  'metadata': {'name': 'api', 'namespace': 'shop', 'uid': uid},
  'spec': {'type': ?type, 'selector': ?selector, 'ports': ports},
};

Map<String, dynamic> _workload(String uid, {String? owner}) => {
  'metadata': {
    'name': 'api',
    'namespace': 'shop',
    'uid': uid,
    'labels': {'app': 'api'},
    if (owner != null)
      'ownerReferences': [
        {'uid': owner},
      ],
  },
  'spec': {
    'selector': {
      'matchLabels': {'app': 'api'},
    },
    'template': {'spec': _pod('x')['spec']},
  },
};

/// Pengatur waktu yang hanya berbunyi bila tes memanggil [fire].
class _ManualTimer implements Timer {
  _ManualTimer(this._ring);
  final void Function() _ring;

  @override
  bool isActive = true;

  @override
  int get tick => 0;

  @override
  void cancel() => isActive = false;

  void fire() {
    expect(isActive, isTrue);
    isActive = false;
    _ring();
  }
}

/// Jalankan [body] dengan setiap pengatur waktu selama [durations] dipegang
/// tes, sehingga hasilnya tidak bergantung pada kecepatan mesin.
Future<void> _holding(
  Set<Duration> durations,
  Future<void> Function(List<_ManualTimer> Function(Duration) active) body,
) {
  final timers = <(Duration, _ManualTimer)>[];
  return runZoned(
    () => body((d) => [
      for (final (of, t) in timers)
        if (of == d && t.isActive) t,
    ]),
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, d, f) {
        if (!durations.contains(d)) return parent.createTimer(zone, d, f);
        final t = _ManualTimer(() => zone.runGuarded(f));
        timers.add((d, t));
        return t;
      },
    ),
  );
}

/// Klien TCP lokal yang mencatat semua yang diterimanya.
class _Client {
  _Client(this.socket, {bool paused = false}) {
    socket.done.ignore();
    sub = socket.listen(
      (d) {
        bytes += d.length;
        data.add(d);
      },
      onDone: () => ended = true,
      onError: (_) => ended = true,
    );
    if (paused) sub.pause();
  }

  final Socket socket;
  late final StreamSubscription<Uint8List> sub;
  final data = BytesBuilder(copy: false);
  int bytes = 0;
  bool ended = false;

  String get text => utf8.decode(data.toBytes(), allowMalformed: true);
}

extension on FakeChannel {
  /// Pesan pembuka tiap kanal: nomor port.
  void ports([int port = 8080]) {
    send(0, [port & 0xff, port >> 8]);
    send(1, [port & 0xff, port >> 8]);
  }

  void text(String s) => send(0, utf8.encode(s));
  String get sent => utf8.decode([
    for (final (n, d) in received)
      if (n == 0) ...d,
  ]);
  String get pod => uri.pathSegments[5];
  String get port => uri.queryParameters['ports']!;
}

void main() {
  late FakeKubeApi api;
  late ClusterSession cluster;
  late KubeAccess access;
  late KubeForwardManager manager;
  final clients = <_Client>[];
  ProtectionLevel? level;
  var readOnly = false;
  var confirms = 0;
  KubeContext? next;

  KubeContext contextTo(Uri server) => KubeContext(
    sourcePath: '/tes/config',
    name: 'lab',
    cluster: KubeCluster(name: 'lab', server: server),
    user: const KubeUser(name: 'u', token: 'tok-1'),
  );

  KubeForwardManager create([ForwardTiming timing = const ForwardTiming()]) =>
      manager = KubeForwardManager(
        session: cluster,
        access: access,
        timing: timing,
      );

  setUp(() async {
    api = await FakeKubeApi.start();
    level = ProtectionLevel.careful;
    readOnly = false;
    confirms = 0;
    next = null;
    final ctx = contextTo(api.url);
    cluster = ClusterSession(
      ctx,
      ClusterSettings(contextKey: ctx.key),
      createCredentials: (u) => KubeCredentialProvider(u),
      refreshContext: (old) async => next ?? old,
      openSsh: (_, _) => throw SshFailure(SshFailureKind.other, 'tidak dipakai'),
      environment: () async => const {},
      dialer: (_, _) => directDialer(),
    );
    access = KubeAccess(
      level: () => level,
      globalReadOnly: () => readOnly,
      routeIdentity: () => cluster.routeIdentity,
    );
    cluster.addListener(access.refresh);
    await cluster.connect();
    expect(cluster.connected, isTrue);
    api.emit(_pods, _pod('api-0'));
    api.onChannel = (c) => c.ports();
    create();
  });

  tearDown(() async {
    manager.dispose();
    for (final c in clients) {
      c.socket.destroy();
    }
    clients.clear();
    await _until(() => api.channels.every((c) => c.closed), 'kanal bocor');
    await _until(() => api.activeWatches == 0, 'watch bocor');
    cluster.removeListener(access.refresh);
    access.dispose();
    cluster.dispose();
    await api.close();
  });

  Future<AccessGrant> grantFor(ForwardTarget t) async => (await access.request(
    KubeAction.portForward,
    target: t.grantTarget,
    confirm: (_) async {
      confirms++;
      return const Clicked();
    },
  ))!;

  Future<KubeForward> open({
    KubeResourceType type = _pods,
    Map<String, dynamic>? object,
    ForwardPort port = const ForwardPort(8080),
    int? localPort,
  }) async {
    final t = await manager.resolve(
      type,
      object ?? (type == _services ? _service() : _pod('api-0')),
      port,
    );
    return manager.open(t, localPort: localPort, grant: await grantFor(t));
  }

  Future<KubeForward> openService() {
    api.emit(_services, _service());
    return open(type: _services, port: const ForwardPort(18080));
  }

  Future<_Client> dial(KubeForward f, {bool paused = false}) async {
    final c = _Client(
      await Socket.connect('127.0.0.1', f.localPort),
      paused: paused,
    );
    clients.add(c);
    return c;
  }

  /// Koneksi yang datanya sudah mengalir dari pod ke klien.
  Future<(_Client, FakeChannel)> flowing(KubeForward f) async {
    final before = api.channels.length;
    final c = await dial(f);
    await _until(() => api.channels.length > before, 'kanal');
    final ch = api.channels.last..text('hai');
    await _until(() => c.text == 'hai', 'data');
    return (c, ch);
  }

  /// Port [port] menolak koneksi. `_halt` menandai berhenti seketika, tetapi
  /// `ServerSocket.close()` selesai belakangan: di bawah beban, koneksi
  /// pertama masih bisa diterima kernel dari antrean (tidak pernah dilayani),
  /// jadi dicoba lagi sampai ditolak.
  Future<void> refuses(int port) async {
    final sw = Stopwatch()..start();
    while (true) {
      try {
        final s = await Socket.connect('127.0.0.1', port);
        s.destroy();
      } on SocketException {
        return;
      }
      if (sw.elapsed > const Duration(seconds: 5)) {
        fail('port $port masih menerima koneksi');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  Matcher refused(Object message) =>
      throwsA(isA<ForwardRefused>().having((e) => e.reason, 'alasan', message));

  group('memeriksa target', () {
    test('pod: nomor, nama, dan port yang tidak dinyatakan', () async {
      final t = await manager.resolve(_pods, _pod('api-0'), const ForwardPort(8080));
      expect((t.pod, t.podPort, t.preferredLocalPort), ('api-0', 8080, 8080));
      expect(t.grantTarget, 'shop/pod/api-0');
      final named = await manager.resolve(
        _pods,
        _pod('api-0'),
        const ForwardPort.named('http'),
      );
      expect(named.podPort, 8080);
      final other = await manager.resolve(
        _pods,
        _pod('api-0'),
        const ForwardPort(6060),
      );
      expect(other.podPort, 6060);
      expect(api.requestCount(_forwardPath), 0);
      expect(manager.forwards, isEmpty);
      expect(confirms, 0);
    });

    test('pod: ditolak dengan alasan', () async {
      Future<ForwardTarget> r(ForwardPort p, [Map<String, dynamic>? o]) =>
          manager.resolve(_pods, o ?? _pod('api-0'), p);
      await expectLater(
        r(const ForwardPort.named('tidak-ada')),
        refused(contains('"tidak-ada"')),
      );
      await expectLater(
        r(const ForwardPort.named('dns')),
        refused(contains('UDP')),
      );
      await expectLater(r(const ForwardPort(53)), refused(contains('UDP')));
      await expectLater(r(const ForwardPort(0)), refused(contains('65535')));
      await expectLater(r(const ForwardPort(70000)), refused(contains('65535')));
      await expectLater(
        r(const ForwardPort(8080), _pod('api-0', uid: 'lama')),
        refused(contains('diganti')),
      );
      await expectLater(
        r(const ForwardPort(8080), _pod('hilang')),
        refused(contains('tidak ada')),
      );
      api.emit(_pods, _pod('api-0', phase: 'Succeeded'));
      await expectLater(
        r(const ForwardPort(8080)),
        refused(contains('tidak sedang berjalan')),
      );
    });

    test('Service: targetPort bernama, bernomor, kosong, dan TCP di nomor '
        'yang juga dipakai UDP', () async {
      api.emit(_services, _service());
      for (final (port, local, podPort) in [
        (const ForwardPort(18080), 18080, 8080),
        (const ForwardPort.named('web'), 18080, 8080),
        (const ForwardPort(81), 81, 9000),
        (const ForwardPort(82), 82, 82),
        (const ForwardPort(53), 53, 5353),
      ]) {
        final t = await manager.resolve(_services, _service(), port);
        expect((t.preferredLocalPort, t.podPort), (local, podPort));
        expect((t.pod, t.readyPods, t.warning), ('api-0', 1, null));
      }
      await _until(() => api.activeWatches == 0, 'pemantau dilepas');
    });

    test('Service: yang tidak bisa diteruskan ditolak dengan alasan', () async {
      Future<void> check(
        Map<String, dynamic> svc,
        ForwardPort port,
        String why,
      ) async {
        api.emit(_services, svc);
        await expectLater(
          manager.resolve(_services, svc, port),
          refused(contains(why)),
        );
      }

      await check(_service(), const ForwardPort(1234), '1234 tidak ada');
      await check(_service(), const ForwardPort(99), 'SCTP');
      await check(_service(), const ForwardPort.named('dns'), 'UDP');
      await check(_service(selector: null), const ForwardPort(81), 'selector');
      await check(
        _service(type: 'ExternalName', selector: null),
        const ForwardPort(81),
        'ExternalName',
      );
      await check(
        _service(
          ports: [
            {'port': 80, 'targetPort': 'salah'},
          ],
        ),
        const ForwardPort(80),
        '"salah"',
      );
    });

    test('belum ada pod siap: peringatan, bukan penolakan', () async {
      api.emit(_pods, _pod('api-0', ready: false));
      api.emit(_services, _service());
      final t = await manager.resolve(
        _services,
        _service(),
        const ForwardPort(18080),
      );
      expect((t.pod, t.readyPods), (null, 0));
      expect(t.warning, contains('Belum ada pod siap'));
    });

    test('tidak boleh mendaftar pod: ditolak, menyebut izinnya', () async {
      api.emit(_services, _service());
      api.forbiddenLists.add('pods');
      await expectLater(
        manager.resolve(_services, _service(), const ForwardPort(18080)),
        refused(contains('pods')),
      );
    });

    test('jenis lain ditolak; port yang dinyatakan bisa didaftar', () async {
      await expectLater(
        manager.resolve(FakeKubeApi.jobs, _pod('x'), const ForwardPort(80)),
        refused(contains('Job')),
      );
      expect(
        [
          for (final p in declaredPorts(_pods, _pod('x')))
            (p.name, p.number, p.forwardable),
        ],
        [('http', 8080, true), ('dns', 53, false)],
      );
      expect(declaredPorts(_services, _service()).first.number, 18080);
      expect(
        declaredPorts(FakeKubeApi.deployments, _workload('d')).first.number,
        8080,
      );
    });
  });

  group('pendengar lokal', () {
    test('hanya 127.0.0.1, port sama dengan tujuan', () async {
      final probe = await ServerSocket.bind('127.0.0.1', 0);
      final free = probe.port;
      await probe.close();
      final f = await open(port: ForwardPort(free));
      expect(f.localPort, free);
      expect(f.state, ForwardState.listening);
      final others = [
        for (final i in await NetworkInterface.list())
          for (final a in i.addresses)
            if (!a.isLoopback && a.type == InternetAddressType.IPv4) a,
      ];
      for (final a in others) {
        await expectLater(
          Socket.connect(a, free, timeout: const Duration(seconds: 2)),
          throwsA(isA<SocketException>()),
        );
      }
    });

    test('tujuan di bawah 1024, atau portnya terpakai: port acak', () async {
      final low = await open(port: const ForwardPort(80));
      expect(low.localPort, greaterThanOrEqualTo(1024));
      for (final address in [
        InternetAddress.loopbackIPv4,
        InternetAddress.anyIPv4,
        InternetAddress.loopbackIPv6,
      ]) {
        final busy = await ServerSocket.bind(address, 0);
        final f = await open(port: ForwardPort(busy.port));
        expect(f.localPort, isNot(busy.port), reason: '$address');
        await busy.close();
      }
    });

    test('port yang diminta tetapi terpakai: pesan jelas, izin tetap utuh, '
        'tidak diam-diam pindah', () async {
      final busy = await ServerSocket.bind('127.0.0.1', 0);
      addTearDown(busy.close);
      final t = await manager.resolve(
        _pods,
        _pod('api-0'),
        const ForwardPort(8080),
      );
      final grant = await grantFor(t);
      await expectLater(
        manager.open(t, localPort: busy.port, grant: grant),
        refused(allOf(contains('${busy.port}'), contains('sudah dipakai'))),
      );
      await expectLater(
        manager.open(t, localPort: 80, grant: grant),
        refused(contains('root')),
      );
      for (final bad in [0, -1, 65536]) {
        await expectLater(
          manager.open(t, localPort: bad, grant: grant),
          refused(contains('65535')),
        );
      }
      expect(manager.forwards, isEmpty);
      final f = await manager.open(t, grant: grant);
      await expectLater(
        open(localPort: f.localPort),
        refused(contains('port-forward lain')),
      );
    });

    test('memeriksa port tidak pernah menyambung ke program lain', () async {
      var touched = 0;
      for (final (address, v6Only) in [
        (InternetAddress.loopbackIPv4, false),
        (InternetAddress.loopbackIPv6, false),
        (InternetAddress.anyIPv4, false),
        (InternetAddress.anyIPv6, false),
        (InternetAddress.anyIPv6, true),
      ]) {
        final busy = await ServerSocket.bind(address, 0, v6Only: v6Only);
        busy.listen((s) {
          touched++;
          s.destroy();
        });
        final f = await open(port: ForwardPort(busy.port));
        expect(f.localPort, isNot(busy.port), reason: '$address');
        expect(
          await manager.localPortProblem(busy.port),
          contains('sudah dipakai'),
          reason: '$address',
        );
        await _settle(50);
        await busy.close();
        expect(await manager.localPortProblem(busy.port), isNull);
      }
      expect(touched, 0);
    });

    test('izin untuk tujuan lain atau yang sudah dipakai ditolak', () async {
      final t = await manager.resolve(
        _pods,
        _pod('api-0'),
        const ForwardPort(8080),
      );
      final wrong = await access.request(
        KubeAction.portForward,
        target: 'shop/pod/lain',
        confirm: (_) async => const Clicked(),
      );
      await expectLater(
        manager.open(t, grant: wrong!),
        throwsA(isA<AccessDenied>()),
      );
      final grant = await grantFor(t);
      await manager.open(t, grant: grant);
      await expectLater(
        manager.open(t, grant: grant),
        throwsA(isA<AccessDenied>()),
      );
      expect(manager.forwards, hasLength(1));
    });

    test('stop melepas port dan menghapusnya dari daftar', () async {
      final f = await open();
      final (c, ch) = await flowing(f);
      await manager.stop(f);
      expect(manager.forwards, isEmpty);
      expect((f.state, f.stopReason, f.active), (ForwardState.stopped, null, 0));
      await refuses(f.localPort);
      await _until(() => c.ended && ch.closed, 'koneksi putus');
    });
  });

  group('data', () {
    test('bingkai nomor port dibuang, juga bila terbelah atau menempel '
        'dengan data', () async {
      api.onChannel = (c) => c
        ..send(0, [0x90])
        ..send(1, [0x90, 0x1f])
        ..send(0, [0x1f, ...utf8.encode('satu')])
        ..send(0, utf8.encode('dua'));
      final f = await open();
      final c = await dial(f);
      await _until(() => c.text == 'satudua', 'data: ${c.text}');
      expect(f.lastError, isNull);
      expect(api.channels.single.port, '8080');
    });

    test('byte awal klien disimpan sampai podnya dipastikan', () async {
      api.latency = const Duration(milliseconds: 200);
      final f = await open();
      var checked = false;
      api.onChannel = (c) => c
        ..ports()
        ..onMessage = (_, _) {
          checked = api.requestUris.last.path == _podPath;
        };
      final c = await dial(f);
      c.socket.add(utf8.encode('awal'));
      await _until(
        () => api.channels.isNotEmpty && api.channels.single.sent == 'awal',
        'byte awal',
      );
      expect(checked, isTrue, reason: 'pod diperiksa sebelum data dikirim');
    });

    test('byte awal dibatasi selama kanal belum terbuka', () async {
      final f = await open();
      api.stallUpgrades = true;
      final c = await dial(f);
      var written = 0;
      unawaited(() async {
        try {
          for (var i = 0; i < 800; i++) {
            c.socket.add(Uint8List(64 * 1024));
            await c.socket.flush();
            written += 64 * 1024;
          }
        } catch (_) {}
      }());
      await _plateau(() => written);
    });

    test('20 MB dua arah sekaligus, utuh', () async {
      const size = 20 * 1024 * 1024;
      final r = Random(7);
      final down = Uint8List.fromList(
        List.generate(size, (_) => r.nextInt(256)),
      );
      final up = Uint8List.fromList(down.reversed.toList());
      final f = await open();
      final c = await dial(f);
      await _until(() => api.channels.isNotEmpty, 'kanal');
      final ch = api.channels.single;
      final sending = () async {
        for (var i = 0; i < size; i += 32 * 1024) {
          ch.send(0, Uint8List.sublistView(down, i, i + 32 * 1024));
          await ch.flush();
        }
      }();
      c.socket.add(up);
      await Future.wait([sending, c.socket.flush()]);
      await _until(
        () => c.bytes == size && ch.receivedBytes == size,
        'semua data (${c.bytes}, ${ch.receivedBytes})',
      );
      expect(c.data.toBytes(), down);
      final got = BytesBuilder(copy: false);
      for (final (_, d) in ch.received) {
        got.add(d);
      }
      expect(got.toBytes(), up);
      expect(
        ch.received.every((m) => m.$2.length <= 32 * 1024),
        isTrue,
        reason: 'per potongan',
      );
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('klien lambat membaca: pod ikut tertahan', () async {
      final f = await open();
      final c = await dial(f, paused: true);
      await _until(() => api.channels.isNotEmpty, 'kanal');
      final ch = api.channels.single;
      var sent = 0;
      const total = 800; // 50 MB
      unawaited(() async {
        for (var i = 0; i < total && !ch.closed; i++) {
          ch.send(0, Uint8List(64 * 1024));
          await ch.flush();
          sent += 64 * 1024;
        }
      }());
      await _plateau(() => sent);
      c.sub.resume();
      await _until(() => c.bytes == total * 64 * 1024, 'sisanya');
    });

    test('pod lambat membaca: klien ikut tertahan', () async {
      final f = await open();
      final (c, ch) = await flowing(f);
      ch.pauseReading();
      var written = 0;
      const total = 800;
      unawaited(() async {
        for (var i = 0; i < total; i++) {
          c.socket.add(Uint8List(64 * 1024));
          await c.socket.flush();
          written += 64 * 1024;
        }
      }());
      await _plateau(() => written);
      ch.resumeReading();
      await _until(() => ch.receivedBytes == total * 64 * 1024, 'sisanya');
    });
  });

  group('akhir koneksi', () {
    test('pod selesai: semua data sampai, lalu klien ditutup', () async {
      final f = await open();
      final c = await dial(f, paused: true);
      await _until(() => api.channels.isNotEmpty, 'kanal');
      final ch = api.channels.single;
      for (var i = 0; i < 64; i++) {
        ch.send(0, Uint8List(32 * 1024));
      }
      unawaited(ch.close());
      await _settle();
      c.sub.resume();
      await _until(() => c.ended, 'akhir');
      expect(c.bytes, 64 * 32 * 1024);
      c.socket.destroy();
      await _until(() => f.active == 0, 'koneksi dilepas');
      expect(f.lastError, isNull);
    });

    test('pod selesai selagi klien belum membaca: sisa kecil di belakang '
        'penyangga penuh tidak hilang', () async {
      final f = await open();
      // Ukurannya bertahap, supaya sebagian berakhir tepat saat penyangga
      // soketnya penuh dan sisanya belum diserahkan.
      for (var kb = 128; kb <= 1600; kb += 32) {
        final c = await dial(f, paused: true);
        final opened = (kb - 128) ~/ 32 + 1;
        await _until(() => api.channels.length == opened, 'kanal');
        final ch = api.channels.last;
        for (var sent = 0; sent < kb; sent += 32) {
          ch.send(0, Uint8List(32 * 1024));
        }
        unawaited(ch.close());
        await _settle(30);
        c.sub.resume();
        await _until(() => c.ended, 'akhir');
        expect(c.bytes, kb * 1024);
        c.socket.destroy();
        await _until(() => f.active == 0, 'dilepas');
      }
    });

    test('klien selesai mengirim lebih dulu: balasan tetap dibaca sampai '
        'habis', () async {
      final f = await open();
      final c = await dial(f);
      c.socket.add(utf8.encode('tanya'));
      await c.socket.close();
      await _until(
        () => api.channels.isNotEmpty && api.channels.single.sent == 'tanya',
        'pertanyaan',
      );
      final ch = api.channels.single;
      for (var i = 0; i < 3; i++) {
        await _settle(50);
        ch.text('$i');
      }
      await ch.close();
      await _until(() => c.ended, 'akhir');
      expect(c.text, '012');
      await _until(() => f.active == 0, 'koneksi dilepas');
    });

    test('klien selesai dan pod diam: ditutup setelah batas diam, dihitung '
        'dari data terakhir, dengan catatan', () async {
      const quiet = Duration(seconds: 77);
      manager.dispose();
      create(const ForwardTiming(quiet: quiet));
      await _holding({quiet}, (active) async {
        final f = await open();
        final (c, ch) = await flowing(f);
        expect(active(quiet), isEmpty, reason: 'klien belum selesai');
        await c.socket.close();
        await _until(() => active(quiet).isNotEmpty, 'mulai menghitung');
        for (var i = 1; i <= 3; i++) {
          final before = active(quiet).single;
          ch.text('.');
          await _until(() => c.text == 'hai${'.' * i}', 'data');
          expect(before.isActive, isFalse, reason: 'dihitung ulang');
          expect(active(quiet), hasLength(1));
        }
        expect((ch.closed, f.lastNote), (false, null));
        active(quiet).single.fire();
        await _until(() => ch.closed && c.ended, 'ditutup');
        expect(ch.closeCode, 1000);
        expect(c.text, 'hai...');
        expect(f.active, 0);
        expect(f.lastError, isNull, reason: 'biasanya tidak ada yang salah');
        expect(f.lastNote, contains('77 detik'));
      });
    });

    test('klien sudah pergi dan pod berhenti membaca: tempatnya dilepas bila '
        'kirimannya tidak maju', () async {
      const quiet = Duration(seconds: 77);
      const stuck = Duration(seconds: 78);
      manager.dispose();
      create(const ForwardTiming(quiet: quiet, stuck: stuck));
      await _holding({quiet, stuck}, (active) async {
        final f = await open();
        // Dicari ukuran yang sisanya masih di tangan mesin ini saat kliennya
        // pergi: lebih dari yang muat di penyangga soketnya, tetapi belum
        // sebanyak yang membuat kliennya dijeda (akhirnya lalu tak terbaca).
        var kb = 64;
        for (var attempt = 0; ; attempt++) {
          expect(attempt, lessThan(300), reason: 'tidak pernah tertahan');
          final before = api.channels.length;
          final c = await dial(f);
          await _until(() => api.channels.length > before, 'kanal');
          final ch = api.channels.last..pauseReading();
          c.socket.add(Uint8List(kb * 1024));
          c.socket.close().ignore();
          final sw = Stopwatch()..start();
          while (active(quiet).isEmpty && sw.elapsedMilliseconds < 300) {
            await _settle(5);
          }
          if (active(quiet).isNotEmpty || active(stuck).isEmpty) {
            kb += active(quiet).isNotEmpty ? 32 : -24;
            ch.resumeReading();
            await _until(() => active(quiet).isNotEmpty, 'semuanya terkirim');
            expect(active(stuck), isEmpty);
            active(quiet).single.fire();
            await _until(() => f.active == 0, 'dilepas');
            continue;
          }
          expect((f.active, f.lastError), (1, null));
          active(stuck).single.fire();
          expect(f.active, 0);
          expect(f.lastError, allOf(contains('78 detik'), contains('api-0')));
          ch.resumeReading();
          await _until(() => ch.closed && c.ended, 'ditutup');
          break;
        }
      });
    });

    test('tanpa setengah-tutup, koneksi diam tidak diputus', () async {
      manager.dispose();
      create(const ForwardTiming(quiet: Duration(milliseconds: 50)));
      final (c, ch) = await flowing(await open());
      await _settle(400);
      expect(c.ended || ch.closed, isFalse);
    });

    test('galat kanal 1: hanya koneksi itu, teksnya dibersihkan', () async {
      final f = await open();
      final (good, goodCh) = await flowing(f);
      final (bad, badCh) = await flowing(f);
      badCh
        ..send(1, utf8.encode('gagal \x1b[31mmerah\x1b[0m\n\u202ebaris dua'))
        ..close();
      await _until(() => bad.ended, 'yang gagal putus');
      expect(f.lastError, contains('gagal merah baris dua'));
      expect(f.lastError, isNot(contains('hai')));
      expect(f.state, ForwardState.listening);
      goodCh.text('!');
      await _until(() => good.text == 'hai!', 'yang lain tetap jalan');
      expect(f.lastError, isNotNull, reason: 'koneksi lama tidak menghapusnya');

      await flowing(f);
      expect(f.lastError, isNull, reason: 'koneksi baru berhasil');
    });

    test('port tertutup: pesannya menyebut port dan pod', () async {
      api.onChannel = (c) => c
        ..ports()
        // Seperti k3s: sebabnya di ujung teks yang panjang.
        ..send(
          1,
          utf8.encode(
            'error forwarding port 8080 to pod ${'a1' * 32}, uid : failed to '
            'execute portforward in network namespace "/var/run/netns/cni-'
            '${'b' * 36}": failed to connect to localhost:8080 inside '
            'namespace "${'a1' * 32}", IPv4: dial tcp4 127.0.0.1:8080: '
            'connect: connection refused',
          ),
        )
        ..close();
      final f = await open();
      final c = await dial(f);
      await _until(() => c.ended, 'ditutup');
      expect(
        f.lastError,
        allOf(contains('mendengarkan'), contains('8080'), contains('api-0')),
      );
    });

    test('server melaporkan galat tetapi tidak menutup: tetap berakhir', () async {
      manager.dispose();
      create(const ForwardTiming(errorGrace: Duration(milliseconds: 50)));
      final f = await open();
      final (c, ch) = await flowing(f);
      ch.send(1, List.filled(5000, 65));
      await _until(() => c.ended && ch.closed, 'berakhir');
      expect(f.lastError!.length, lessThan(400));
    });

    test('kanal putus atau klien RST: hanya koneksi itu', () async {
      final f = await open();
      final (c, ch) = await flowing(f);
      ch.destroy();
      await _until(() => c.ended, 'klien ditutup');
      expect(f.lastError, contains('terputus'));
      final (c2, ch2) = await flowing(f);
      c2.socket
        ..setRawOption(
          RawSocketOption(
            RawSocketOption.levelSocket,
            Platform.isMacOS ? 0x80 : 13, // SO_LINGER 0 → RST
            Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0]),
          ),
        )
        ..destroy();
      await _until(() => ch2.closed, 'kanal ditutup');
      await _until(() => f.active <= 1, 'dilepas');
      expect(f.state, ForwardState.listening);
    });

    test('isi koneksi tidak pernah masuk ke pesan', () async {
      final f = await open();
      final (c, ch) = await flowing(f);
      c.socket.add(utf8.encode(_secret));
      ch
        ..text(_secret)
        ..raw(List.filled(20, 0xff));
      await _until(() => c.ended, 'berakhir');
      expect(f.lastError, isNotNull);
      expect(f.lastError, isNot(contains(_secret)));
    });
  });

  group('batas', () {
    test('64 koneksi; yang ke-65 ditutup dengan alasan, lalu bisa lagi', () async {
      final f = await open();
      final all = [for (var i = 0; i < 64; i++) await dial(f)];
      await _until(() => api.channels.length == 64, '64 kanal');
      expect((f.active, f.total), (64, 64));
      final extra = await dial(f);
      await _until(() => extra.ended, 'ke-65 ditutup');
      expect(f.lastError, contains('64'));
      expect((f.active, f.total), (64, 64));
      expect(all.any((c) => c.ended), isFalse);

      all.first.socket.destroy();
      api.channels.first.destroy();
      await _until(() => f.active == 63, 'satu tempat kosong');
      await flowing(f);
      expect(f.active, 64);
    });

    /// Forward yang [count] kliennya sudah selesai, sudah dibalas, dan
    /// sudah mulai dihitung diamnya, berurutan.
    Future<(KubeForward, List<(_Client, FakeChannel)>)> finished(
      int count,
      List<_ManualTimer> Function() quiet,
    ) async {
      final f = await open();
      final all = <(_Client, FakeChannel)>[];
      for (var i = 0; i < count; i++) {
        all.add(await flowing(f));
        await all.last.$1.socket.close();
        await _until(() => quiet().length == i + 1, 'klien $i selesai');
      }
      return (f, all);
    }

    const quiet = Duration(seconds: 77);

    test('klien yang sudah pergi tidak menghabiskan tempat', () async {
      const leftover = Duration(milliseconds: 50);
      manager.dispose();
      create(const ForwardTiming(quiet: quiet, leftover: leftover));
      await _holding({quiet}, (active) async {
        final (f, _) = await finished(62, () => active(quiet));
        final waiting = await dial(f); // belum dibalas: tidak boleh diputus
        await _until(() => api.channels.length == 63, 'kanalnya');
        await waiting.socket.close();
        await _until(() => active(quiet).length == 63, 'selesai mengirim');
        await _settle(60);
        for (var i = 0; i < 40; i++) {
          await flowing(f);
        }
        expect(f.active, 64);
        expect(waiting.ended, isFalse);
        expect(f.lastError, contains('lebih awal'));
      });
    });

    test('yang diputus untuk memberi tempat: yang paling lama diam, dan '
        'dilaporkan', () async {
      const leftover = Duration(milliseconds: 50);
      manager.dispose();
      create(const ForwardTiming(quiet: quiet, leftover: leftover));
      await _holding({quiet}, (active) async {
        final (f, all) = await finished(64, () => active(quiet));
        // Yang tertua justru masih membaca balasannya.
        final (reader, ch) = all.first;
        ch.text('!');
        await _until(() => reader.text == 'hai!', 'masih dibalas');
        await _settle(60); // semuanya kini memenuhi syarat
        expect(f.lastError, isNull);
        await flowing(f);
        expect(f.lastError, contains('lebih awal'), reason: 'tetap terbaca');
        await _until(() => all[1].$1.ended, 'yang paling lama diam');
        expect([for (final (c, _) in all) c.ended].where((e) => e).length, 1);
        ch.text('?');
        await _until(() => reader.text == 'hai!?', 'balasannya utuh');
      });
    });

    test('penuh dan tidak ada yang cukup lama diam: yang ke-65 ditolak', () async {
      manager.dispose();
      create(const ForwardTiming(quiet: quiet, leftover: Duration(hours: 1)));
      await _holding({quiet}, (active) async {
        final (f, all) = await finished(64, () => active(quiet));
        final extra = await dial(f);
        await _until(() => extra.ended, 'ke-65 ditutup');
        expect(f.lastError, contains('serentak'));
        expect((f.active, f.total), (64, 64));
        expect(all.any((e) => e.$1.ended), isFalse);
      });
    });

    test('jarak diam bawaan sebelum boleh diputus: 2 detik', () {
      expect(const ForwardTiming().leftover, const Duration(seconds: 2));
    });

    test('pembukaan serentak dibatasi, sisanya mengantre', () async {
      final f = await open();
      final before = api.requestCount('');
      api.stallUpgrades = true;
      for (var i = 0; i < 20; i++) {
        await dial(f);
      }
      await _until(() => api.channels.length == 6, 'enam pembukaan');
      await _settle();
      expect(api.requestCount('') - before, 6);
      expect(f.active, 20);
      api.stallUpgrades = false;
      for (final c in api.channels.toList()) {
        c.destroy();
      }
      await _until(() => api.channels.length == 20, 'sisanya menyusul');
    });

    test('pembukaan yang macet berakhir, permintaannya diputus', () async {
      manager.dispose();
      create(const ForwardTiming(opening: Duration(milliseconds: 200)));
      final f = await open();
      api.stallUpgrades = true;
      final c = await dial(f);
      await _until(() => c.ended, 'ditutup');
      expect(f.lastError, contains('tidak terbuka'));
      await _until(() => api.channels.single.closed, 'permintaan diputus');
      expect(f.active, 0);
    });
  });

  group('pod yang disetujui', () {
    /// Tidak ada byte yang lewat ke mana pun.
    Future<void> nothingFlowed(_Client c) async {
      await _until(() => c.ended, 'klien ditutup');
      await _until(() => api.channels.single.closed, 'kanal ditutup');
      expect(c.bytes, 0);
      expect(api.channels.single.received, isEmpty);
    }

    test('diganti: koneksi ditutup dan port-forward berhenti', () async {
      final f = await open();
      api.onChannel = (c) {
        c
          ..ports()
          ..text(_secret);
        api.emit(_pods, _pod('api-0', uid: 'baru'));
      };
      final c = await dial(f);
      c.socket.add(utf8.encode('awal'));
      await nothingFlowed(c);
      expect(f.state, ForwardState.stopped);
      expect(f.stopReason, contains('diganti'));
      expect(manager.forwards, [f], reason: 'alasannya masih bisa dibaca');
      await refuses(f.localPort);
      await manager.stop(f);
      expect(manager.forwards, isEmpty);
    });

    test('hilang sesudah kanal terbuka, atau sudah hilang sebelumnya', () async {
      final f = await open();
      api.onChannel = (c) {
        c.text(_secret);
        api.emit(_pods, _pod('api-0'), event: 'DELETED');
      };
      await nothingFlowed(await dial(f));
      expect(f.stopReason, contains('tidak ada'));

      api.emit(_pods, _pod('api-0'));
      final f2 = await open();
      api.emit(_pods, _pod('api-0'), event: 'DELETED');
      api.override(_forwardPath, {
        'kind': 'Status',
        'message': 'pods "api-0" not found',
        'reason': 'NotFound',
      }, status: 404);
      final c = await dial(f2);
      await _until(() => c.ended, 'ditutup');
      expect(f2.stopReason, contains('tidak ada'));
    });

    test('tidak bisa dipastikan: ditolak, pendengar tetap ada', () async {
      manager.dispose();
      create(const ForwardTiming(identity: Duration(milliseconds: 200)));
      final f = await open();
      api.override(_podPath, {'metadata': <String, Object>{}});
      await nothingFlowed(await dial(f));
      expect(f.lastError, contains('tidak bisa dipastikan'));
      expect(f.state, ForwardState.listening);

      api.override(_podPath, '{', stall: true);
      final c = await dial(f);
      await _until(() => c.ended, 'batas waktu');
      expect(f.lastError, contains('tidak menjawab'));
      await _until(() => api.stalledConnectionsClosed == 1, 'GET diputus');
      expect(api.channels.every((c) => c.received.isEmpty), isTrue);
    });
  });

  group('Service dan workload', () {
    /// Pemantaunya sudah melihat tepat [names] sebagai pod siap.
    Future<void> ready(KubeForward f, List<String> names) => _until(
      () => f.readyPods.join(',') == names.join(','),
      'pod siap $names (kini ${f.readyPods})',
    );

    /// Koneksi baru ditolak tanpa kanal apa pun; alasannya.
    Future<String> refusedNow(KubeForward f) async {
      final before = api.channels.length;
      final c = await dial(f);
      await _until(() => c.ended, 'ditolak');
      expect(api.channels, hasLength(before));
      return f.lastError!;
    }

    for (final (status, message) in [(403, 'pods'), (500, '500')]) {
      test('daftar pod gagal dimuat ulang ($status) setelah 410: yang lama '
          'tidak dipakai, lalu pulih', () async {
        const listPath = '/api/v1/namespaces/shop/pods';
        final f = await openService();
        await flowing(f);
        void broken(bool on) {
          if (status == 403) {
            on
                ? api.forbiddenLists.add('pods')
                : api.forbiddenLists.remove('pods');
          } else {
            on
                ? api.override(listPath, 'mati', status: status)
                : api.restore(listPath);
          }
        }

        broken(true);
        final lists = api.requestCount(listPath);
        await api.sendWatchError(410);
        // Selagi tidak terpantau: api-0 keluar dari Service, api-1 siap.
        api.emit(_pods, _pod('api-0', labels: {'app': 'lain'}));
        api.emit(_pods, _pod('api-1'));
        await _until(() => api.requestCount(listPath) > lists, 'LIST ulang');
        for (var i = 0; i < 3; i++) {
          // Setelah jarak antar-percobaan, dimuat ulang lagi: tetap gagal.
          if (i == 2) await _settle(2100);
          expect(
            await refusedNow(f),
            allOf(contains('tidak bisa dibaca'), contains(message)),
          );
        }
        broken(false);
        await _settle(2100);
        await flowing(f);
        expect(api.channels.last.pod, 'api-1');
      });
    }

    for (final status in [403, 500, 405]) {
      test('pod boleh di-LIST tetapi tidak bisa di-WATCH ($status): daftar '
          'lama tidak dipakai', () async {
        api.failWatches['pods'] = status;
        final f = await openService();
        await flowing(f);
        expect(api.channels.last.pod, 'api-0');
        api.emit(_pods, _pod('api-0', labels: {'app': 'lain'}));
        api.emit(_pods, _pod('api-1'));
        await _settle(2100);
        const listPath = '/api/v1/namespaces/shop/pods';
        await flowing(f);
        expect(api.channels.last.pod, 'api-1');
        final lists = api.requestUris
            .where((u) => u.path == listPath && !u.query.contains('watch='))
            .length;
        // Beberapa koneksi berdekatan cukup satu daftar.
        final sw = Stopwatch()..start();
        await flowing(f);
        if (sw.elapsedMilliseconds < 1000) {
          expect(
            api.requestUris
                .where((u) => u.path == listPath && !u.query.contains('watch='))
                .length,
            lessThanOrEqualTo(lists + 1),
          );
        }
      });
    }

    test('Service hanya boleh di-GET: dibaca ulang tiap koneksi', () async {
      api.forbiddenLists.add('services');
      api.emit(_pods, _pod('hijau-0', labels: {'app': 'hijau'}));
      final f = await openService();
      await flowing(f);
      expect(api.channels.last.pod, 'api-0');
      api.emit(_services, _service(selector: {'app': 'hijau'}));
      await flowing(f);
      expect(api.channels.last.pod, 'hijau-0');
      const path = '/api/v1/namespaces/shop/services/api';
      api.override(path, 'mati', status: 500);
      expect(await refusedNow(f), contains('Service api tidak bisa dibaca'));
      api.restore(path);
      api.emit(_services, _service(uid: 'svc-2'));
      await refusedNow(f);
      await _until(() => f.state == ForwardState.stopped, 'berhenti');
      expect(f.stopReason, contains('diganti'));
    });

    test('izin LIST dicabut selagi terbuka, GET masih boleh: tetap dilayani, '
        'dengan isi terbaru', () async {
      api.emit(_pods, _pod('hijau-0', labels: {'app': 'hijau'}));
      final f = await openService();
      await flowing(f);
      expect(api.channels.last.pod, 'api-0');
      const listPath = '/api/v1/namespaces/shop/services';
      final lists = api.requestCount(listPath);
      api.forbiddenLists.add('services');
      await api.sendWatchError(410);
      await _until(() => api.requestCount(listPath) > lists, 'LIST ulang');
      await flowing(f);
      expect(api.channels.last.pod, 'api-0');
      // Versi dari LIST terakhir tidak menimpa yang baru dibaca.
      api.emit(_services, _service(selector: {'app': 'hijau'}));
      await flowing(f);
      expect(api.channels.last.pod, 'hijau-0');
      api.emit(_pods, _pod('hijau-1', labels: {'app': 'hijau'}));
      await ready(f, ['hijau-0', 'hijau-1']);
      await flowing(f);
      expect(api.channels.last.pod, 'hijau-0');
      api.emit(_services, _service(), event: 'DELETED');
      await refusedNow(f);
      await _until(() => f.state == ForwardState.stopped, 'berhenti');
      expect(f.stopReason, contains('dihapus'));
    });

    test('selector berubah tepat saat daftar pod memberi tahu: daftar lama '
        'tidak dibuang di tengah pemberitahuannya', () async {
      final errors = <Object>[];
      final before = FlutterError.onError;
      FlutterError.onError = (d) => errors.add(d.exception);
      addTearDown(() => FlutterError.onError = before);
      api.emit(_pods, _pod('hijau-0', labels: {'app': 'hijau'}));
      final f = await openService();
      await ready(f, ['api-0']);
      for (var i = 0; i < 6; i++) {
        final app = i.isEven ? 'hijau' : 'api';
        await _settle(80);
        // Pemberitahuan Service ditahan 50 ms oleh yang pertama, jadi pod
        // yang memberi tahu lebih dulu.
        api.emit(_services, _service(selector: {'app': i.isEven ? 'api' : 'hijau'}));
        await _settle(15);
        api.emit(_services, _service(selector: {'app': app}));
        for (final n in ['api', 'hijau']) {
          api.emit(_pods, _pod('$n-0', labels: {'app': n}));
        }
        await ready(f, ['$app-0']);
      }
      expect(errors, isEmpty);
    });

    test('workload dihapus atau dibuat ulang: berhenti dengan alasan', () async {
      for (final t in [
        FakeKubeApi.deployments,
        FakeKubeApi.statefulSets,
        FakeKubeApi.daemonSets,
        FakeKubeApi.replicaSets,
      ]) {
        for (final (deleted, hidden) in [
          (true, false),
          (false, false),
          (false, true),
        ]) {
          final uid = 'a-${t.plural}';
          api.emit(t, _workload(uid));
          hidden
              ? api.forbiddenLists.add(t.plural)
              : api.forbiddenLists.remove(t.plural);
          if (hidden && t.kind == 'Deployment') {
            api.emit(FakeKubeApi.replicaSets, _workload('rs', owner: uid));
          }
          final f = await open(type: t, object: _workload(uid));
          if (deleted) {
            api.emit(t, _workload(uid), event: 'DELETED');
          } else {
            api.emit(t, _workload('b-${t.plural}'));
          }
          // Tanpa pemantauan, ketahuan saat koneksi berikutnya datang.
          if (hidden) await refusedNow(f);
          await _until(() => f.state == ForwardState.stopped, 'berhenti');
          expect(f.stopReason, contains(deleted ? 'dihapus' : 'diganti'));
          expect(f.stopReason, contains('${t.kind} api'));
        }
      }
    });

    test('tanpa GET per koneksi; satu pod selama masih siap', () async {
      api.emit(_pods, _pod('api-1'));
      final f = await openService();
      await flowing(f);
      final gets = api.requestCount(_podPath);
      api.emit(_pods, _pod('api-00')); // terurut lebih dulu
      await ready(f, ['api-0', 'api-00', 'api-1']);
      await flowing(f);
      expect([for (final c in api.channels) c.pod], ['api-0', 'api-0']);
      expect(api.requestCount(_podPath) - gets, 1, reason: 'hanya kanalnya');
    });

    test('pod diganti: koneksi berikutnya ke pod siap lain', () async {
      final f = await openService();
      final (old, _) = await flowing(f);
      api.emit(_pods, _pod('api-1', ready: false));
      api.emit(_pods, _pod('api-2', terminating: true));
      api.emit(_pods, _pod('api-3', phase: 'Pending'));
      api.emit(_pods, _pod('api-4', labels: {'app': 'lain'}));
      api.emit(_pods, _pod('api-5'));
      api.emit(_pods, _pod('api-0'), event: 'DELETED');
      await ready(f, ['api-5']);
      await flowing(f);
      expect(api.channels.last.pod, 'api-5');
      expect(f.pod, 'api-5');
      expect(old.ended, isFalse);
    });

    test('tidak ada pod siap: ditolak, lalu berfungsi begitu ada', () async {
      final f = await openService();
      api.emit(_pods, _pod('api-0', ready: false));
      await ready(f, []);
      final c = await dial(f);
      await _until(() => c.ended, 'ditolak');
      expect(f.lastError, contains('Belum ada pod siap'));
      expect(f.state, ForwardState.listening);
      api.emit(_pods, _pod('api-0'));
      await ready(f, ['api-0']);
      await flowing(f);
      expect(f.lastError, isNull);
    });

    test('targetPort bernama diselesaikan per pod', () async {
      api.emit(_pods, _pod('api-0', ready: false));
      api.emit(
        _pods,
        _pod(
          'api-1',
          ports: [
            {'name': 'lain', 'containerPort': 1},
          ],
        ),
      );
      api.emit(
        _pods,
        _pod(
          'api-2',
          ports: [
            {'name': 'http', 'containerPort': 3000},
          ],
        ),
      );
      final f = await openService();
      await flowing(f);
      expect((api.channels.last.pod, api.channels.last.port), ('api-2', '3000'));
      api.emit(_pods, _pod('api-2', ready: false));
      api.emit(_pods, _pod('api-0'));
      await ready(f, ['api-0', 'api-1']);
      await flowing(f);
      expect((api.channels.last.pod, api.channels.last.port), ('api-0', '8080'));
    });

    test('pod yang gagal dibuka tidak dicoba terus bila ada yang lain', () async {
      api.emit(_pods, _pod('api-1'));
      final f = await openService();
      api.override(_forwardPath, 'mati', status: 500);
      final c = await dial(f);
      await _until(() => c.ended, 'gagal');
      expect(f.lastError, contains('500'));
      await flowing(f);
      expect(api.channels.last.pod, 'api-1');
    });

    test('selector Service berubah: pod yang baru', () async {
      api.emit(_pods, _pod('hijau-0', labels: {'app': 'hijau'}));
      final f = await openService();
      await flowing(f);
      api.emit(_services, _service(selector: {'app': 'hijau'}));
      await ready(f, ['hijau-0']);
      await flowing(f);
      expect(api.channels.last.pod, 'hijau-0');
    });

    test('Service dihapus atau diganti: berhenti dengan alasan', () async {
      final f = await openService();
      api.emit(_services, _service(), event: 'DELETED');
      await _until(() => f.state == ForwardState.stopped, 'berhenti');
      expect(f.stopReason, contains('dihapus'));
      final f2 = await openService();
      api.emit(_services, _service(uid: 'svc-2'));
      await _until(() => f2.state == ForwardState.stopped, 'berhenti');
      expect(f2.stopReason, contains('diganti'));
    });

    test('Service tidak boleh dipantau: pakai yang sudah dibaca', () async {
      api.forbiddenLists.add('services');
      await flowing(await openService());
      expect(api.channels.single.pod, 'api-0');
    });

    // Satu tes per jenis workload (dulu satu tes untuk keempatnya, yang di
    // bawah beban melewati batas 30 dtk): tiap forward membuka store
    // LIST+WATCH sendiri, jadi dihentikan sesudah diperiksa.
    test(
      'workload Deployment: hanya pod miliknya',
      () async {
        const dep = FakeKubeApi.deployments;
        api.emit(_pods, _pod('api-0', owner: 'rs-lain'));
        api.emit(_pods, _pod('api-1', owner: 'rs-1'));
        api.emit(FakeKubeApi.replicaSets, _workload('rs-1', owner: 'dep-1'));
        api.emit(dep, _workload('dep-1'));
        final f = await open(
          type: dep,
          object: _workload('dep-1'),
          port: const ForwardPort.named('http'),
        );
        expect(f.target.grantTarget, 'shop/deployment/api');
        await flowing(f);
        expect(api.channels.last.pod, 'api-1');
        await manager.stop(f);
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );

    for (final t in [
      FakeKubeApi.statefulSets,
      FakeKubeApi.daemonSets,
      FakeKubeApi.replicaSets,
    ]) {
      test(
        'workload ${t.kind}: hanya pod miliknya',
        () async {
          final uid = 'milik-${t.plural}';
          api.emit(_pods, _pod('api-1', owner: 'pemilik-lain'));
          api.emit(t, _workload(uid));
          api.emit(_pods, _pod('z-${t.plural}', owner: uid));
          final f = await open(type: t, object: _workload(uid));
          await flowing(f);
          expect(api.channels.last.pod, 'z-${t.plural}');
          await manager.stop(f);
        },
        timeout: const Timeout(Duration(seconds: 90)),
      );
    }
  });

  group('izin', () {
    test('Produksi: satu konfirmasi untuk semua koneksi', () async {
      level = ProtectionLevel.production;
      final f = await open();
      await flowing(f);
      await flowing(f);
      expect(confirms, 1);
    });

    test('hanya-baca boleh; ditolak = koneksi baru ditolak, lalu pulih', () async {
      readOnly = true;
      final f = await open();
      await flowing(f);
      level = null;
      readOnly = false;
      access.refresh();
      final before = api.requestCount('');
      final c = await dial(f);
      await _until(() => c.ended, 'ditolak');
      expect(f.lastError, contains('belum terbaca'));
      expect(api.requestCount(''), before);
      level = ProtectionLevel.readOnly;
      await flowing(f);
    });

    test('ditolak selagi pod diperiksa: tidak ada data yang lewat', () async {
      final f = await open();
      api.onChannel = (c) {
        c.text(_secret);
        level = null;
      };
      final c = await dial(f);
      await _until(() => c.ended, 'ditolak');
      expect(c.bytes, 0);
      await _until(() => api.channels.single.closed, 'kanal ditutup');
    });

    test('WebSocket tidak dilayani: ditandai di tingkat port-forward', () async {
      final f = await open();
      api.override(_forwardPath, '', status: 426);
      final c = await dial(f);
      await _until(() => c.ended, 'ditolak');
      expect(f.websocketUnsupported, isTrue);
      expect(f.state, ForwardState.listening);
      api.restore(_forwardPath);
      await flowing(f);
      expect(f.websocketUnsupported, isFalse, reason: 'ternyata berhasil');

      api.override(_forwardPath, '', status: 426);
      final again = await dial(f);
      await _until(() => again.ended, 'ditolak');
      expect(f.websocketUnsupported, isTrue);
      await cluster.reconnect();
      expect(f.websocketUnsupported, isFalse, reason: 'klien baru');

      api.override(_forwardPath, '', status: 403);
      final f2 = await open();
      final c2 = await dial(f2);
      await _until(() => c2.ended, 'ditolak');
      expect(f2.websocketUnsupported, isFalse);
    });
  });

  group('sesi cluster', () {
    test('tersambung ulang: pendengar bertahan, klien baru dipakai', () async {
      final f = await openService();
      final (c, _) = await flowing(f);
      final client = cluster.client;
      await cluster.reconnect();
      expect(cluster.client, isNot(same(client)));
      await _until(() => c.ended, 'koneksi lama berakhir');
      expect((f.state, f.active), (ForwardState.listening, 0));
      await flowing(f);
      expect(f.total, 2);
    });

    test('selama tidak tersambung: ditolak seketika', () async {
      final f = await open();
      final port = api.url.port;
      await api.close();
      await cluster.reconnect();
      expect(cluster.client, isNull);
      expect(f.state, ForwardState.offline);
      final c = await dial(f);
      await _until(() => c.ended, 'ditolak');
      expect(f.lastError, contains('tidak tersambung'));

      api = await FakeKubeApi.start(port: port);
      api
        ..emit(_pods, _pod('api-0'))
        ..onChannel = (c) => c.ports();
      await cluster.reconnect();
      expect(f.state, ForwardState.listening);
      await flowing(f);
    });

    test('pindah server: berhenti dengan alasan', () async {
      final f = await open();
      final (c, _) = await flowing(f);
      final t = await manager.resolve(
        _pods,
        _pod('api-0'),
        const ForwardPort(8080),
      );
      final other = await FakeKubeApi.start();
      addTearDown(other.close);
      next = contextTo(other.url);
      await cluster.reconnect();
      expect(f.state, ForwardState.stopped);
      expect(f.stopReason, contains('server atau jalur lain'));
      await _until(() => c.ended, 'koneksi putus');
      await refuses(f.localPort);
      await expectLater(
        manager.open(t, grant: await grantFor(t)),
        refused(contains('server atau jalur lain')),
      );
    });
  });

  group('dispose', () {
    Future<void> clean(KubeForward f) async {
      manager.dispose();
      expect(f.active, 0);
      await refuses(f.localPort);
      for (final c in clients) {
        await _until(() => c.ended, 'klien ditutup');
      }
      for (final c in api.channels) {
        c.resumeReading(); // supaya server palsunya melihat soketnya putus
      }
      await _until(() => api.channels.every((c) => c.closed), 'kanal');
      await _until(() => api.activeWatches == 0, 'watch');
    }

    test('selagi data deras dua arah', () async {
      final f = await open();
      final (c, ch) = await flowing(f);
      unawaited(() async {
        while (!ch.closed) {
          ch.send(0, Uint8List(64 * 1024));
          await ch.flush().catchError((_) {});
          await _settle(0);
        }
      }());
      c.socket.add(Uint8List(8 * 1024 * 1024));
      await _until(() => c.bytes > 1024 * 1024, 'mengalir');
      await clean(f);
    });

    test('selagi kanal dibuka: permintaannya ikut diputus', () async {
      final f = await open();
      api.stallUpgrades = true;
      for (var i = 0; i < 10; i++) {
        await dial(f);
      }
      await _until(() => api.channels.length == 6, 'sedang dibuka');
      await clean(f);
    });

    test('selagi pod diperiksa', () async {
      final f = await open();
      api.override(_podPath, '{', stall: true);
      await dial(f);
      await _until(() => api.channels.length == 1, 'kanal');
      await _settle();
      await clean(f);
      await _until(() => api.stalledConnectionsClosed == 1, 'GET diputus');
    });

    test('selagi target diperiksa atau pendengar dibuka', () async {
      final t = await manager.resolve(
        _pods,
        _pod('api-0'),
        const ForwardPort(8080),
      );
      final opening = manager.open(t, grant: await grantFor(t));
      api.emit(_services, _service());
      api.latency = const Duration(milliseconds: 100);
      final resolving = manager.resolve(
        _services,
        _service(),
        const ForwardPort(18080),
      );
      final failed = [
        expectLater(opening, refused(contains('ditutup'))),
        expectLater(resolving, refused(contains('ditutup'))),
      ];
      manager.dispose();
      await Future.wait(failed);
      expect(manager.forwards, isEmpty);
      await expectLater(
        manager.open(t, grant: await grantFor(t)),
        refused(contains('ditutup')),
      );
    });

    test('target yang sudah diperiksa tidak meninggalkan apa pun sampai '
        'dispose', () async {
      var counting = false;
      var callbacks = 0;
      await runZoned(
        () async {
          for (var i = 0; i < 30; i++) {
            await manager.resolve(_pods, _pod('api-0'), const ForwardPort(80));
          }
          await _settle(50);
          counting = true;
          manager.dispose();
          await _settle(50);
          counting = false;
        },
        zoneSpecification: ZoneSpecification(
          runUnary: <R, T>(self, parent, zone, f, arg) {
            if (counting) callbacks++;
            return parent.runUnary(zone, f, arg);
          },
        ),
      );
      expect(callbacks, lessThan(10));
    });

    /// Pengatur waktu yang dibuat mesin ini, kanalnya, atau pemantau pod-nya.
    Future<void> noTimers(
      Future<void> Function(KubeForward f) during, {
      ForwardTiming timing = const ForwardTiming(),
    }) async {
      final timers = <Timer>[];
      await runZoned(
        () async {
          manager.dispose();
          create(timing);
          final f = await openService();
          final pod = await open();
          await during(f);
          await during(pod);
          expect(timers, isNotEmpty);
          manager.dispose();
          await _settle(0);
          expect(timers.where((t) => t.isActive), isEmpty);
          await clean(f);
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, d, f) {
            final t = parent.createTimer(zone, d, f);
            final from = StackTrace.current.toString().split('\n').take(12);
            if (from.any(
              (l) =>
                  l.contains('kube/port_forwarder.dart') ||
                  l.contains('kube/forward_target.dart') ||
                  l.contains('kube/kube_channel.dart') ||
                  l.contains('kube/resource_store.dart'),
            )) {
              timers.add(t);
            }
            return t;
          },
        ),
      );
    }

    test('tidak ada pengatur waktu yang tersisa: dibuka, mengalir, diam, '
        'ditutup', () async {
      await noTimers((f) async {
        await flowing(f);
        final (half, _) = await flowing(f);
        await half.socket.close(); // menunggu diam
        final (_, ended) = await flowing(f);
        await ended.close(); // menunggu klien menutup
        final (gone, _) = await flowing(f);
        gone.socket.destroy();
        final (left, broken) = await flowing(f);
        // Kanal yang sedang ditutup tetapi servernya tidak membalas.
        broken
          ..pauseReading()
          ..send(1, [65]);
        await _until(() => left.ended, 'koneksi berakhir');
        left.socket.destroy();
        await _settle(50);
      }, timing: const ForwardTiming(errorGrace: Duration(milliseconds: 20)));
    });

    test('tidak ada pengatur waktu yang tersisa: selagi dibuka', () async {
      await noTimers((f) async {
        api.stallUpgrades = true;
        await dial(f);
        await _settle(100);
        api.stallUpgrades = false;
      });
    });

    test('pendengar manager diberi tahu, dan tidak lagi setelah dispose', () async {
      var told = 0;
      manager.addListener(() => told++);
      final f = await open();
      await flowing(f);
      expect(told, greaterThan(0));
      manager
        ..dispose()
        ..dispose();
      final before = told;
      await _settle();
      expect(told, before);
    });
  });
}
