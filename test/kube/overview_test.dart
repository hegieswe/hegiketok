// Ringkasan cluster: perhitungan kesehatan, pembaruan berkala, dan tampilannya
// di ClusterView. Semua lalu lintas ke FakeKubeApi di 127.0.0.1.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_overview.dart';
import 'package:nexus_term/src/features/kube/cluster_view.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/overview.dart';
import 'package:nexus_term/src/kube/resource_columns.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';

const _podsPath = '/api/v1/pods';
const _metricsPath = '/apis/metrics.k8s.io/v1beta1/nodes';
const _unavailable = {
  'kind': 'Status',
  'status': 'Failure',
  'message': 'the server is currently unable to handle the request',
  'reason': 'ServiceUnavailable',
  'code': 503,
};

List<String> names(List<Map<String, dynamic>> items) => [
  for (final o in items) nameOf(o),
];

void main() {
  setUpAll(useRealHttpForFakeApi);

  group('parseQuantity', () {
    final cases = <Object?, double?>{
      '0': 0,
      '4': 4,
      '0.5': 0.5,
      '.5': 0.5,
      '250m': 0.25,
      '3400000000n': 3.4,
      '1500u': 0.0015,
      '128974848': 128974848,
      '129e6': 129e6,
      '1E3': 1000,
      '1E': 1e18,
      '2k': 2000,
      '129M': 129e6,
      '123Mi': 123 * 1048576,
      '7340032Ki': 7 * 1073741824,
      '1.5Gi': 1.5 * 1073741824,
      '1Ti': 1099511627776,
      3: 3,
      '': null,
      'abc': null,
      '1KB': null,
      '1 Gi': null,
      null: null,
    };
    for (final MapEntry(key: raw, value: want) in cases.entries) {
      test('$raw → $want', () {
        final got = parseQuantity(raw);
        want == null
            ? expect(got, isNull)
            : expect(got, closeTo(want, want.abs() * 1e-9 + 1e-12));
      });
    }
  });

  test('podProblemDetail: pesan menunggu, kode keluar, belum dijadwalkan', () {
    expect(podProblemDetail(pod('a', state: 'oom')), contains('137'));
    expect(podProblemDetail(pod('a', state: 'crash')), contains('kode 1'));
    expect(
      podProblemDetail({
        'status': {
          'phase': 'Pending',
          'conditions': [
            {
              'type': 'PodScheduled',
              'status': 'False',
              'message': '0/3 nodes are available',
            },
          ],
        },
      }),
      '0/3 nodes are available',
    );
    expect(podProblemDetail(const {}), '');
  });

  group('computeHealth', () {
    late FakeKubeApi api;
    late ClusterSession s;

    Future<void> connect(void Function() seed) async {
      api = await FakeKubeApi.start();
      addTearDown(() async {
        s.dispose();
        await api.close();
      });
      seed();
      s = fakeSession(api);
      await s.connect();
      expect(s.failure, isNull);
    }

    test('3 node (1 NotReady), pod bermasalah, event 1 jam, pemakaian', () async {
      await connect(() {
        seedLab(api);
        seedNodes(api);
        seedWarnings(api);
      });
      final h = await computeHealth(s);
      expect((h.nodesReady, h.nodesTotal), (2, 3));
      expect(names(h.nodes.problems), ['node-3']);
      expect(nodeProblemDetail(h.nodes.problems.single), contains('stopped'));
      expect(
        {
          for (final p in h.problemPods)
            nameOf(p): statusOf(FakeKubeApi.pods, p).text,
        },
        {
          'worker-crash': 'CrashLoopBackOff',
          'batch-pending': 'Pending',
          'cache-oom': 'OOMKilled',
        },
      );
      expect(names(h.warningEvents), ['w1', 'w2', 'w3', 'w4']);
      final u = h.nodeUsage!;
      expect(u['node-1']!.cpuMilli, closeTo(1000, 1e-6));
      expect(u['node-2']!.cpuMilli, closeTo(3400, 1e-6));
      expect(u['node-2']!.memBytes, 7 * 1073741824);
      expect(h.nodes.allocatable['node-1']!.cpuMilli, 4000);
      expect(api.activeWatches, 0);
    });

    test('event: jendela mengikuti jam; series & eventTime dipakai', () async {
      final now = DateTime.utc(2026, 1, 2, 12);
      String at(int minutes) =>
          now.subtract(Duration(minutes: minutes)).toIso8601String();
      Map<String, dynamic> ev(String name, Map<String, dynamic> time) => {
        'metadata': {
          'name': name,
          'namespace': 'default',
          'creationTimestamp': at(600),
        },
        'type': 'Warning',
        ...time,
      };
      await connect(
        () => api.addObjects(FakeKubeApi.events, [
          ev('batas', {'lastTimestamp': at(60)}),
          ev('lewat', {'lastTimestamp': at(61)}),
          ev('event-time', {'lastTimestamp': null, 'eventTime': at(5)}),
          ev('series', {
            'eventTime': at(300),
            'series': {'count': 9, 'lastObservedTime': at(3)},
          }),
          ev('hanya-dibuat', {}),
        ]),
      );
      final h = await computeHealth(s, clock: () => now);
      expect(names(h.warningEvents), ['series', 'event-time', 'batas']);
      expect(eventCount(h.warningEvents.first), 9);
    });

    test('namespace terpilih: hanya pod & event di sana; node tetap', () async {
      await connect(() {
        seedLab(api);
        seedNodes(api);
        seedWarnings(api);
        api.emit(
          FakeKubeApi.pods,
          pod('api-crash', namespace: 'team-a', state: 'crash'),
        );
        api.forbid('/api/v1/namespaces/team-b');
      });
      final before = api.requestCount(_podsPath);
      final h = await computeHealth(s, namespaces: {'team-a', 'team-b'});
      expect(names(h.problemPods), ['api-crash']);
      expect(names(h.warningEvents), ['w4']);
      expect(h.nodesTotal, 3);
      expect(api.requestCount(_podsPath), before);
      // Satu namespace ditolak: yang lain tetap tampil.
      expect(h.pods.failure, isNull);
      expect(h.pods.failures.keys, ['team-b']);
      expect(h.pods.failures['team-b']!.kind, KubeFailureKind.forbidden);
    });

    test('50 terbaru; pemindaian berhenti di batas dan ditandai', () async {
      final t0 = DateTime.utc(2026, 1, 1);
      await connect(
        () => api.addObjects(FakeKubeApi.pods, [
          for (var i = 0; i < kOverviewPodScan + 600; i++)
            pod(
              'p-$i',
              state: i.isEven ? 'crash' : 'running',
              created: t0.add(Duration(minutes: i)),
            ),
        ]),
      );
      final h = await computeHealth(s);
      expect(h.problemPods, hasLength(kOverviewKeep));
      expect(nameOf(h.problemPods.first), 'p-${kOverviewPodScan - 2}');
      expect(h.pods.count, kOverviewPodScan ~/ 2);
      expect(h.pods.scanned, kOverviewPodScan);
      expect(h.pods.truncated, isTrue);
      expect(api.requestCount(_podsPath), kOverviewPodScan ~/ 500);
    });

    test('tanpa izin list nodes → hanya bagian node yang gagal', () async {
      await connect(() {
        seedLab(api);
        seedNodes(api);
        api.forbid('/api/v1/nodes');
      });
      final h = await computeHealth(s);
      expect(h.nodes.failure!.kind, KubeFailureKind.forbidden);
      expect(h.problemPods, hasLength(3));
      expect(h.nodeUsage, hasLength(2));
    });

    test('metrics: tidak terpasang, 503, dan grup tanpa tipe', () async {
      await connect(() => seedNodes(api, metrics: false));
      var h = await computeHealth(s);
      expect(h.nodeUsage, isNull);
      expect(h.usage.installed, isFalse);
      expect(h.usage.failure, isNull);

      api.addObjects(nodeMetricsType, [nodeMetrics('node-1', '1', '1Gi')]);
      api.override(_metricsPath, _unavailable, status: 503);
      final s2 = fakeSession(api);
      addTearDown(s2.dispose);
      await s2.connect();
      h = await computeHealth(s2);
      expect(h.nodeUsage, isNull);
      expect(h.usage.installed, isTrue);
      expect(h.usage.failure!.status, 503);

      // Discovery lama: grupnya ada, daftar tipenya gagal dimuat.
      api.aggregatedDiscovery = false;
      api.override('/apis/metrics.k8s.io/v1beta1', _unavailable, status: 503);
      final s3 = fakeSession(api);
      addTearDown(s3.dispose);
      await s3.connect();
      expect(s3.discovery!.byPlural('metrics.k8s.io', 'nodes'), isNull);
      h = await computeHealth(s3);
      expect(h.usage.installed, isTrue);
      expect(h.usage.failure!.status, 503);
    });

    test('eventObjectRef: uid node & static pod diabaikan; tipe asing null',
        () async {
      await connect(() => seedNodes(api));
      final d = s.discovery!;
      const t = Duration.zero;
      final n = eventObjectRef(
        event('a', t, kind: 'Node', on: 'node-1', uid: 'node-1'),
        d,
      )!;
      expect((n.type.plural, n.namespace, n.uid), ('nodes', '', ''));
      final p = eventObjectRef(event('a', t, uid: 'u-1'), d)!;
      expect((p.type.plural, p.namespace, p.uid), ('pods', 'default', 'u-1'));
      expect(eventObjectRef(event('a', t, uid: 'ab' * 16), d)!.uid, '');
      expect(eventObjectRef(event('a', t, kind: 'Asing'), d), isNull);
    });
  });

  group('OverviewController', () {
    late FakeKubeApi api;
    late ClusterSession s;
    late OverviewController c;

    Future<void> start({
      Duration interval = const Duration(hours: 1),
      DateTime Function()? clock,
    }) async {
      api = await FakeKubeApi.start();
      seedLab(api);
      seedNodes(api);
      s = fakeSession(api);
      await s.connect();
      c = OverviewController(s, interval: interval, clock: clock);
      addTearDown(() async {
        c.dispose();
        s.dispose();
        await api.close();
      });
    }

    Future<void> until(bool Function() cond) async {
      final sw = Stopwatch()..start();
      while (!cond()) {
        if (sw.elapsed > const Duration(seconds: 10)) fail('waktu habis');
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    test('tidak bertumpuk; berkala hanya selama tampil', () async {
      await start(interval: const Duration(milliseconds: 150));
      api.latency = const Duration(milliseconds: 60);
      c.configure(namespaces: const {}, active: true);
      c.refresh();
      c.retry(c.pods);
      await until(() => !c.loading);
      expect(api.requestCount(_podsPath), 1);
      await until(() => api.requestCount(_podsPath) >= 3);
      c.configure(namespaces: const {}, active: false);
      expect(c.loading, isFalse);
      final n = api.requestCount(_podsPath);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(api.requestCount(_podsPath), n);
      c.refresh();
      expect(c.loading, isFalse);
    });

    test('tampil lagi: hanya diambil ulang bila sudah lewat selangnya', () async {
      var now = DateTime.now();
      await start(clock: () => now);
      c.configure(namespaces: const {}, active: true);
      await until(() => !c.loading);
      c.configure(namespaces: const {}, active: false);
      c.configure(namespaces: const {}, active: true);
      expect(c.loading, isFalse);
      c.configure(namespaces: const {}, active: false);
      now = now.add(const Duration(hours: 2));
      c.configure(namespaces: const {}, active: true);
      expect(c.loading, isTrue);
      await until(() => !c.loading);
      expect(api.requestCount(_podsPath), 2);
    });

    test('ganti namespace: jawaban lama dibuang, node tidak diulang', () async {
      await start();
      c.configure(namespaces: const {}, active: true);
      await until(() => !c.loading);
      expect(c.pods.value!.items, hasLength(3));
      api.latency = const Duration(milliseconds: 80);
      c.configure(namespaces: {'default'}, active: true);
      expect(c.pods.value, isNull);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      c.configure(namespaces: {'team-a'}, active: true);
      final seen = <int>[];
      c.addListener(() {
        if (c.pods.value case final v?) seen.add(v.items.length);
      });
      await until(() => !c.loading);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(seen.toSet(), {0});
      expect(api.requestCount('/api/v1/nodes'), 1);
    });

    test('gangguan sesaat: data terakhir tetap, ditandai; 403 menggantikan',
        () async {
      await start();
      c.configure(namespaces: const {}, active: true);
      await until(() => !c.loading);
      api.override(_podsPath, _unavailable, status: 503);
      c.refresh();
      await until(() => !c.loading);
      expect(c.pods.value!.items, hasLength(3));
      expect(c.pods.staleFailure!.status, 503);
      api.forbid('/api/v1/nodes');
      c.refresh();
      await until(() => !c.loading);
      expect(c.nodes.value!.failure!.kind, KubeFailureKind.forbidden);
      expect(c.nodes.staleFailure, isNull);
    });
  });

  group('tampilan', () {
    late FakeKubeApi api;
    late ClusterSession s;

    Future<void> start(WidgetTester tester) =>
        tester.runAsync(() async => api = await FakeKubeApi.start());

    Future<void> pump(
      WidgetTester tester,
      Widget child, {
      Size size = const Size(1280, 900),
    }) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(body: child),
        ),
      );
    }

    Future<void> finish(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      s.dispose();
      await pumpUntil(
        tester,
        () => api.openConnections == 0,
        reason: 'koneksi fake tertutup',
      );
      await tester.runAsync(api.close);
      await tester.pump(const Duration(seconds: 1));
    }

    Future<void> openOverview(
      WidgetTester tester, {
      String? namespace,
      Size size = const Size(1280, 900),
    }) async {
      s = fakeSession(api, namespace: namespace);
      unawaited(s.connect());
      await pump(
        tester,
        ClusterView(session: s, settings: s.settings),
        size: size,
      );
      await pumpUntil(
        tester,
        () => api.activeWatches == 1,
        reason: 'Pods terbuka dulu',
      );
      await tester.tap(find.byKey(const Key('kube.nav.overview')));
      await pumpUntil(
        tester,
        () =>
            find.byKey(const Key('kube.overview.pods')).evaluate().isNotEmpty &&
            find.text('Memuat…').evaluate().isEmpty,
        reason: 'ringkasan termuat',
      );
    }

    String title(WidgetTester tester) =>
        tester.widget<Text>(find.byKey(const Key('kube.title'))).data!;

    Finder podRow(String key) => find.byKey(Key('kube.overview.pod.$key'));

    testWidgets('entri pertama navigasi; Pods tetap terpilih di awal; '
        'kartu menampilkan alasan; tanpa watch', (tester) async {
      await start(tester);
      seedLab(api);
      seedNodes(api);
      seedWarnings(api);
      await openOverview(tester);
      expect(title(tester), 'Ringkasan');
      expect(
        tester.getTopLeft(find.byKey(const Key('kube.nav.overview'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const Key('kube.nav./pods'))).dy),
      );
      expect(find.text('2/3 siap'), findsOneWidget);
      expect(find.text('NotReady'), findsOneWidget);
      for (final t in ['CrashLoopBackOff', 'OOMKilled', 'Pending']) {
        expect(find.text(t), findsOneWidget, reason: t);
      }
      expect(find.textContaining('FailedScheduling'), findsOneWidget);
      expect(find.textContaining('SudahLama'), findsNothing);
      // 4,4 dari 8 core di dua node yang punya data.
      expect(find.text('55%'), findsOneWidget);
      expect(find.textContaining('1 node tanpa data'), findsOneWidget);
      await pumpUntil(tester, () => api.activeWatches == 0, reason: 'lepas');
      await finish(tester);
    });

    testWidgets('pod bermasalah → detail di tabel Pods; kembali ke Ringkasan '
        'dengan namespace semula; event → objeknya', (tester) async {
      await start(tester);
      seedLab(api);
      seedNodes(api);
      seedWarnings(api);
      await openOverview(tester);
      final lists = api.requestUris
          .where((u) => u.path == '/api/v1/nodes')
          .length;
      await tester.tap(podRow('default/worker-crash'));
      await pumpUntil(
        tester,
        () => find.byKey(const Key('kube.detail.tab.event')).evaluate().isNotEmpty,
        reason: 'panel detail',
      );
      expect(title(tester), 'Pods');
      expect(find.byTooltip('Kembali ke Ringkasan'), findsOneWidget);
      await tester.tap(find.byKey(const Key('kube.detail.back')));
      await pumpReal(tester);
      expect(title(tester), 'Ringkasan');
      expect(find.byKey(const Key('kube.detail')), findsNothing);
      // Data yang masih baru dipakai lagi, tanpa LIST ulang.
      expect(podRow('default/worker-crash'), findsOneWidget);
      expect(
        api.requestUris.where((u) => u.path == '/api/v1/nodes').length,
        lists,
      );

      final ev = find.byKey(const Key('kube.overview.event.default/w3'));
      await tester.ensureVisible(ev);
      await tester.tap(ev);
      await pumpUntil(
        tester,
        () => find.byKey(const Key('kube.detail.tab.event')).evaluate().isNotEmpty,
        reason: 'detail node',
      );
      expect(title(tester), 'Nodes');
      expect(find.textContaining('sudah diganti'), findsNothing);
      await tester.tap(find.byKey(const Key('kube.detail.back')));
      await pumpReal(tester);
      // Jenis objek yang tidak dikenal: tidak bisa diklik.
      final unknown = find.byKey(const Key('kube.overview.event.team-a/w4'));
      await tester.ensureVisible(unknown);
      await tester.tap(unknown);
      await pumpReal(tester);
      expect(title(tester), 'Ringkasan');
      // Entri tabel yang sama bisa dibuka lagi dari Ringkasan.
      await tester.tap(find.byKey(const Key('kube.nav./nodes')));
      await pumpUntil(
        tester,
        () => title(tester) == 'Nodes',
        reason: 'tabel node',
      );
      await finish(tester);
    });

    testWidgets('akses terbatas: node ditolak, metrics tidak terpasang, pod '
        'di namespace-nya tetap tampil', (tester) async {
      await start(tester);
      seedLab(api);
      seedNodes(api, metrics: false);
      api
        ..forbid('/api/v1/nodes')
        ..forbid('/api/v1/events')
        ..forbid('/api/v1/namespaces/default/events')
        ..accessPolicy = (a) =>
            a['namespace'] == 'default' && a['resource'] != 'nodes';
      await openOverview(tester, namespace: 'default');
      expect(
        find.textContaining('Tidak ada izin list nodes di tingkat cluster'),
        findsOneWidget,
      );
      expect(find.text('metrics-server tidak terpasang'), findsOneWidget);
      expect(
        find.textContaining('Tidak ada izin list events'),
        findsOneWidget,
      );
      expect(podRow('default/worker-crash'), findsOneWidget);
      await finish(tester);
    });

    testWidgets('metrics 503 → alasan, bukan "tidak terpasang"; pulih lewat '
        'Coba lagi', (tester) async {
      await start(tester);
      seedLab(api);
      seedNodes(api);
      final s503 = _unavailable;
      api.override(_metricsPath, s503, status: 503);
      await openOverview(tester);
      expect(find.text('metrics-server tidak terpasang'), findsNothing);
      expect(find.textContaining('HTTP 503'), findsOneWidget);
      api.override(_metricsPath, {
        'items': [nodeMetrics('node-1', '1', '2Gi')],
      });
      await tester.tap(find.text('Coba lagi'));
      await pumpUntil(
        tester,
        () => find.text('25%').evaluate().length >= 2,
        reason: 'pemakaian tampil',
      );
      await finish(tester);
    });

    testWidgets('berdiri sendiri; sempit tanpa luberan; daftar panjang '
        'diciutkan; batas pindai disebut', (tester) async {
      await start(tester);
      seedNodes(api);
      seedWarnings(api);
      api.addObjects(FakeKubeApi.pods, [
        for (var i = 0; i < kOverviewPodScan + 1; i++)
          pod('pod-dengan-nama-yang-sangat-panjang-$i', state: 'crash'),
      ]);
      s = fakeSession(api);
      await tester.runAsync(s.connect);
      await pump(
        tester,
        ClusterOverview(session: s),
        size: const Size(420, 700),
      );
      await pumpUntil(
        tester,
        () =>
            find.textContaining('5.000 pod pertama').evaluate().isNotEmpty &&
            find.text('Memuat…').evaluate().isEmpty,
        reason: 'batas pindai',
      );
      Finder rows() => find.byWidgetPredicate(
        (w) => w.key.toString().contains('kube.overview.pod.'),
      );
      final few = rows().evaluate().length;
      expect(few, lessThan(kOverviewKeep));
      final more = find.text('Tampilkan $kOverviewKeep terbaru');
      await tester.ensureVisible(more);
      await tester.tap(more);
      await tester.pump();
      expect(rows(), findsNWidgets(kOverviewKeep));
      expect(tester.takeException(), isNull);
      await finish(tester);
    });

    testWidgets('diperbarui tiap 60 dtk selama tampil; tab tersembunyi tidak',
        (tester) async {
      expect(kOverviewInterval, const Duration(seconds: 60));
      await start(tester);
      seedLab(api);
      seedNodes(api);
      s = fakeSession(api);
      await tester.runAsync(s.connect);
      Future<void> show(bool visible) => pump(
        tester,
        IndexedStack(
          index: visible ? 0 : 1,
          children: [
            ClusterOverview(session: s),
            const SizedBox(),
          ],
        ),
      );
      int lists() => api.requestCount(_podsPath);
      Future<void> settled(int n) => pumpUntil(
        tester,
        () => lists() == n && find.text('Memuat…').evaluate().isEmpty,
        reason: 'LIST ke-$n',
      );
      await show(true);
      await settled(1);
      await pumpReal(tester, 20);
      await tester.pump(const Duration(seconds: 61));
      await settled(2);
      await pumpReal(tester, 20);
      await show(false);
      // Selangkah demi selangkah: lompatan jauh menghabiskan batas waktu HTTP
      // (waktu palsu) sebelum permintaannya sampai ke server.
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(seconds: 61));
        await pumpReal(tester, 20);
      }
      expect(lists(), 2);
      await show(true);
      await pumpReal(tester, 20);
      await tester.tap(find.byKey(const Key('kube.overview.refresh')));
      await settled(3);
      await finish(tester);
    });
  });
}
