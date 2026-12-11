// Tab cluster: stepper saat menyambung, navigasi kiri, pemilih namespace,
// tabel langsung, izin, staleness, perlindungan, dan pembersihan koneksi.
// Semua lalu lintas ke FakeKubeApi di 127.0.0.1 — tidak ada ~/.kube, tidak
// ada shell login.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/kube/cluster_view.dart';
import 'package:nexus_term/src/features/kube/protection_banner.dart';
import 'package:nexus_term/src/features/kube/resource_table.dart';
import 'package:nexus_term/src/features/settings/settings_providers.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/session/link_state.dart';
import 'package:nexus_term/src/ssh/handshake_stepper.dart';
import 'package:nexus_term/src/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/app_harness.dart';
import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';

void main() {
  late FakeKubeApi api;
  final sessions = <ClusterSession>[];

  setUpAll(useRealHttpForFakeApi);

  Future<FakeKubeApi> startApi(WidgetTester tester) async {
    late FakeKubeApi a;
    await tester.runAsync(() async => a = await FakeKubeApi.start());
    api = a;
    return a;
  }

  ClusterSession session({
    String? namespace,
    ClusterSettings? settings,
    Future<Map<String, String>> Function()? environment,
  }) {
    final s = fakeSession(
      api,
      namespace: namespace,
      settings: settings,
      environment: environment,
    );
    sessions.add(s);
    return s;
  }

  /// Lepas pohon, buang sesi, tunggu semua koneksi fake tertutup, matikan.
  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    for (final s in sessions) {
      s.dispose();
    }
    sessions.clear();
    await pumpUntil(
      tester,
      () => api.openConnections == 0,
      reason: 'koneksi fake tertutup',
    );
    await tester.runAsync(api.close);
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> pumpView(
    WidgetTester tester,
    ClusterSession s, {
    ClusterSettings? settings,
    bool globalReadOnly = false,
    double width = 1280,
    double height = 800,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, height);
    addTearDown(tester.view.reset);
    unawaited(s.connect());
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: ClusterView(
            session: s,
            settings: settings ?? s.settings,
            globalReadOnly: globalReadOnly,
          ),
        ),
      ),
    );
  }

  /// Animasi popover tanpa `pumpAndSettle` (yang bisa memajukan waktu palsu
  /// jauh dan memicu batas waktu permintaan HTTP yang sedang berjalan).
  Future<void> popoverSettle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Finder navItem(String group, String plural) =>
      find.byKey(Key('kube.nav.$group/$plural'));

  Color? colorOf(WidgetTester tester, String text) =>
      tester.widget<Text>(find.text(text).first).style?.color;

  testWidgets('menyambung → stepper; tersambung → navigasi, Pods terpilih, '
      'status berwarna', (tester) async {
    await startApi(tester);
    seedLab(api);
    final env = Completer<Map<String, String>>();
    final s = session(environment: () => env.future);
    await pumpView(tester, s);
    await pumpUntil(
      tester,
      () => find.text(kStepApiServer).evaluate().isNotEmpty,
      reason: 'langkah API server',
    );
    expect(find.byType(HandshakeStepper), findsOneWidget);
    expect(find.text(kStepCredentials), findsOneWidget);

    env.complete(const {});
    await pumpUntil(
      tester,
      () => find.text('worker-crash').evaluate().isNotEmpty,
      reason: 'baris pod',
    );
    expect(find.byType(HandshakeStepper), findsNothing);
    // Navigasi mengikuti buildNavigation.
    for (final t in ['Workloads', 'Jaringan', 'Konfigurasi', 'Cluster']) {
      expect(find.text(t.toUpperCase()), findsOneWidget, reason: t);
    }
    expect(navItem('', 'pods'), findsOneWidget);
    expect(navItem('apps', 'deployments'), findsOneWidget);
    expect(navItem('', 'nodes'), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const Key('kube.title'))).data,
      'Pods',
    );
    // Default: konteks tanpa namespace + boleh list cluster-wide → semua.
    expect(find.text('Semua namespace'), findsOneWidget);
    expect(find.text('coredns-5d78'), findsOneWidget);
    expect(find.text('db-0'), findsOneWidget);
    await pumpUntil(tester, () => api.activeWatches == 1, reason: 'watch');

    expect(colorOf(tester, 'CrashLoopBackOff'), AppTheme.danger);
    expect(colorOf(tester, 'Running'), AppTheme.success);
    expect(colorOf(tester, 'Pending'), AppTheme.warning);

    // Pilih Deployments → store diganti, watch tetap satu.
    await tester.tap(navItem('apps', 'deployments'));
    await pumpUntil(
      tester,
      () => find.text('web').evaluate().isNotEmpty,
      reason: 'deployment web',
    );
    expect(
      tester.widget<Text>(find.byKey(const Key('kube.title'))).data,
      'Deployments',
    );
    await pumpUntil(tester, () => api.activeWatches == 1, reason: '1 watch');
    await finish(tester);
  });

  testWidgets('event watch baru muncul tanpa interaksi; saring teks; '
      '"/" fokus ke saring; kepala kolom mengurutkan', (tester) async {
    await startApi(tester);
    seedLab(api);
    final s = session(namespace: 'default');
    await pumpView(tester, s);
    await pumpUntil(
      tester,
      () => find.text('web-7d9f-abcde').evaluate().isNotEmpty,
      reason: 'baris awal',
    );
    await pumpUntil(tester, () => api.activeWatches == 1, reason: 'watch');
    expect(find.text('coredns-5d78'), findsNothing); // ns konteks saja
    expect(find.text('default'), findsWidgets);

    api.emit(FakeKubeApi.pods, pod('zz-baru', state: 'crash'));
    await pumpUntil(
      tester,
      () => find.text('zz-baru').evaluate().isNotEmpty,
      reason: 'pod baru dari watch',
    );

    // "/" memindahkan fokus ke kolom saring.
    final filter = find.descendant(
      of: find.byKey(const Key('kube.filter')),
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(filter).focusNode.hasFocus, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.slash);
    await tester.pump();
    expect(tester.widget<EditableText>(filter).focusNode.hasFocus, isTrue);

    await tester.enterText(filter, 'worker');
    await tester.pump();
    expect(find.text('worker-crash'), findsOneWidget);
    expect(find.text('web-7d9f-abcde'), findsNothing);
    expect(find.text('zz-baru'), findsNothing);

    await tester.enterText(filter, '');
    await tester.pump();
    expect(find.text('web-7d9f-abcde'), findsOneWidget);

    // Urut menurut Restart (menurun setelah dua klik).
    List<String> names() => [
      for (final e in find.byKey(const ValueKey('kube.cell.name')).evaluate())
        (e.widget as Text).data!,
    ];
    expect(names().first, 'batch-pending'); // urutan store: nama
    await tester.tap(find.text('Restart'));
    await tester.pump();
    await tester.tap(find.text('Restart'));
    await tester.pump();
    expect(names().first, 'worker-crash'); // 14 restart
    await finish(tester);
  });

  testWidgets('pemilih namespace multi mengganti store; store lama dibuang', (
    tester,
  ) async {
    await startApi(tester);
    seedLab(api);
    final s = session(namespace: 'team-a');
    await pumpView(tester, s);
    await pumpUntil(
      tester,
      () => find.text('api-0').evaluate().isNotEmpty,
      reason: 'pod team-a',
    );
    await pumpUntil(tester, () => api.activeWatches == 1, reason: '1 watch');
    expect(find.text('db-0'), findsNothing);

    // Tambah team-b lewat kotak centang → 2 feed (2 watch).
    await tester.tap(find.byKey(const Key('kube.ns-picker')));
    await popoverSettle(tester);
    await tester.tap(find.byKey(const Key('kube.ns.check.team-b')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('kube.ns.apply')));
    await popoverSettle(tester);
    await pumpUntil(
      tester,
      () => find.text('db-0').evaluate().isNotEmpty,
      reason: 'pod team-b',
    );
    expect(find.text('api-0'), findsOneWidget);
    await pumpUntil(tester, () => api.activeWatches == 2, reason: '2 watch');
    expect(find.text('team-a +1'), findsOneWidget);

    // Klik nama namespace = pilih hanya itu → kembali 1 watch.
    await tester.tap(find.byKey(const Key('kube.ns-picker')));
    await popoverSettle(tester);
    await tester.tap(find.byKey(const Key('kube.ns.only.team-b')));
    await popoverSettle(tester);
    await pumpUntil(
      tester,
      () => find.text('api-0').evaluate().isEmpty,
      reason: 'team-a hilang',
    );
    await pumpUntil(tester, () => api.activeWatches == 1, reason: '1 watch');
    expect(find.text('db-0'), findsOneWidget);

    // "Semua namespace".
    await tester.tap(find.byKey(const Key('kube.ns-picker')));
    await popoverSettle(tester);
    await tester.tap(find.byKey(const Key('kube.ns.all')));
    await popoverSettle(tester);
    await pumpUntil(
      tester,
      () => find.text('coredns-5d78').evaluate().isNotEmpty,
      reason: 'semua namespace',
    );
    await pumpUntil(tester, () => api.activeWatches == 1, reason: '1 watch');
    await finish(tester);
  });

  testWidgets('tipe tanpa izin list tampil nonaktif dengan alasan', (
    tester,
  ) async {
    await startApi(tester);
    seedLab(api);
    api.accessPolicy = (a) =>
        !(a['resource'] == 'deployments' && a['namespace'] == 'team-a');
    final s = session(namespace: 'team-a');
    await pumpView(tester, s);
    const reason = 'Tidak ada izin list deployments di team-a';
    await pumpUntil(
      tester,
      () => find.byTooltip(reason).evaluate().isNotEmpty,
      reason: 'tooltip izin',
    );
    expect(
      find.descendant(
        of: navItem('apps', 'deployments'),
        matching: find.byTooltip(reason),
      ),
      findsOneWidget,
    );
    await tester.tap(navItem('apps', 'deployments'));
    await pumpReal(tester, 5);
    expect(
      tester.widget<Text>(find.byKey(const Key('kube.title'))).data,
      'Pods',
    );
    // Tipe lain tetap aktif.
    expect(
      find.descendant(
        of: navItem('', 'services'),
        matching: find.byType(Tooltip),
      ),
      findsNothing,
    );
    await finish(tester);
  });

  testWidgets('galat LIST → pesan + "Coba lagi" memulihkan', (tester) async {
    await startApi(tester);
    seedLab(api);
    api.forbid('/api/v1/namespaces/default/pods');
    final s = session(namespace: 'default');
    await pumpView(tester, s);
    await pumpUntil(
      tester,
      () =>
          find.textContaining('Tidak ada izin list pods').evaluate().isNotEmpty,
      reason: 'pesan galat',
    );
    expect(find.text('Coba lagi'), findsOneWidget);
    api.unforbid('/api/v1/namespaces/default/pods');
    await tester.tap(find.text('Coba lagi'));
    await pumpUntil(
      tester,
      () => find.text('worker-crash').evaluate().isNotEmpty,
      reason: 'pulih',
    );
    expect(find.textContaining('Tidak ada izin list pods'), findsNothing);
    await finish(tester);
  });

  testWidgets('sebagian namespace gagal: baris lain tetap, ns ditandai', (
    tester,
  ) async {
    await startApi(tester);
    seedLab(api);
    api.forbid('/api/v1/namespaces/team-b/pods');
    final s = session(namespace: 'team-a');
    await pumpView(tester, s);
    await pumpUntil(
      tester,
      () => find.text('api-0').evaluate().isNotEmpty,
      reason: 'team-a',
    );
    await tester.tap(find.byKey(const Key('kube.ns-picker')));
    await popoverSettle(tester);
    await tester.tap(find.byKey(const Key('kube.ns.check.team-b')));
    await tester.tap(find.byKey(const Key('kube.ns.apply')));
    await popoverSettle(tester);
    await pumpUntil(
      tester,
      () => find
          .textContaining('ns team-b: tidak bisa dipantau')
          .evaluate()
          .isNotEmpty,
      reason: 'baris galat per namespace',
    );
    expect(find.text('api-0'), findsOneWidget);
    await finish(tester);
  });

  testWidgets('watch putus → "data mungkin usang sejak", lalu pulih', (
    tester,
  ) async {
    await startApi(tester);
    seedLab(api);
    final s = session(namespace: 'default');
    await pumpView(tester, s);
    await pumpUntil(tester, () => api.activeWatches == 1, reason: 'watch');
    await pumpUntil(
      tester,
      () => find.text('Langsung').evaluate().isNotEmpty,
      reason: 'live',
    );
    await tester.runAsync(api.dropWatches);
    await pumpUntil(
      tester,
      () => find.textContaining('mungkin usang sejak').evaluate().isNotEmpty,
      reason: 'banner usang',
    );
    // Baris tidak disembunyikan.
    expect(find.text('worker-crash'), findsOneWidget);
    await pumpUntil(
      tester,
      () => find.textContaining('mungkin usang sejak').evaluate().isEmpty,
      reason: 'pulih',
    );
    await finish(tester);
  });

  testWidgets('20.000 pod: tanpa luberan, gulir ke baris terakhir < 1 dtk', (
    tester,
  ) async {
    await startApi(tester);
    api.addObjects(FakeKubeApi.pods, [
      for (var i = 0; i < 20000; i++)
        pod(
          'pod-${i.toString().padLeft(5, '0')}',
          state: i % 97 == 0 ? 'crash' : 'running',
        ),
    ]);
    final s = session(namespace: 'default');
    final load = Stopwatch()..start();
    await pumpView(tester, s);
    await pumpUntil(
      tester,
      () => find.text('20000 pods').evaluate().isNotEmpty,
      timeout: const Duration(seconds: 60),
      reason: '20000 baris',
    );
    load.stop();
    // ignore: avoid_print
    print('20.000 pod tampil dalam ${load.elapsedMilliseconds} md');
    expect(tester.takeException(), isNull);

    final scrollable = find.descendant(
      of: find.byKey(const Key('kube.table')),
      matching: find.byType(Scrollable),
    );
    await tester.pump();
    final pos = tester.state<ScrollableState>(scrollable).position;
    expect(pos.maxScrollExtent, greaterThan(19000 * kResourceRowHeight));
    final sw = Stopwatch()..start();
    pos.jumpTo(pos.maxScrollExtent);
    await tester.pump();
    sw.stop();
    expect(sw.elapsed, lessThan(const Duration(seconds: 1)));
    expect(find.text('pod-19999'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await finish(tester);
  });

  testWidgets('tingkat Produksi → ProtectionBanner merah + bingkai merah', (
    tester,
  ) async {
    await startApi(tester);
    seedLab(api);
    final ctx = fakeContext(api);
    final settings = ClusterSettings(
      contextKey: ctx.key,
      protection: ProtectionLevel.production,
    );
    final s = session(namespace: 'default', settings: settings);
    await pumpView(tester, s, settings: settings);
    await pumpUntil(
      tester,
      () => find.text('worker-crash').evaluate().isNotEmpty,
      reason: 'baris',
    );
    expect(find.byType(ProtectionBanner), findsOneWidget);
    expect(find.textContaining('PRODUKSI'), findsOneWidget);
    final banner = tester.widget<Container>(
      find.byKey(const Key('kube.banner')),
    );
    expect((banner.decoration as BoxDecoration).color, AppTheme.danger);
    final frame = tester.widget<Container>(find.byKey(const Key('kube.frame')));
    final border = (frame.foregroundDecoration as BoxDecoration).border!;
    expect(border.top.color, AppTheme.danger);
    await finish(tester);
  });

  testWidgets('Hati-hati: tanpa pita; hanya-baca global: pita hanya-baca', (
    tester,
  ) async {
    await startApi(tester);
    seedLab(api);
    final s = session(namespace: 'default');
    await pumpView(tester, s);
    await pumpUntil(
      tester,
      () => find.text('worker-crash').evaluate().isNotEmpty,
      reason: 'baris',
    );
    expect(find.byType(ProtectionBanner), findsNothing);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: ClusterView(
            session: s,
            settings: s.settings,
            globalReadOnly: true,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(ProtectionBanner), findsOneWidget);
    expect(find.textContaining('hanya-baca global'), findsOneWidget);
    await finish(tester);
  });

  testWidgets('ClusterTab: judul/ikon/link; menutup tab → koneksi fake 0', (
    tester,
  ) async {
    await startApi(tester);
    seedLab(api);
    SharedPreferences.setMockInitialValues({});
    late SharedPreferences prefs;
    await tester.runAsync(
      () async => prefs = await SharedPreferences.getInstance(),
    );
    final s = fakeSession(api, namespace: 'team-a');
    final tab = ClusterTab(s);
    expect(tab.title, 'lab');
    expect(tab.icon, Icons.hub_outlined);
    expect(tab.link.value, LinkState.connecting);
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
        child: MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(body: Builder(builder: tab.build)),
        ),
      ),
    );
    await pumpUntil(
      tester,
      () => find.text('api-0').evaluate().isNotEmpty,
      reason: 'baris',
    );
    await pumpUntil(tester, () => api.activeWatches == 1, reason: 'watch');
    expect(tab.link.value, LinkState.connected);
    expect(api.openConnections, greaterThan(0));

    await tester.pumpWidget(const SizedBox());
    tab.dispose();
    expect(s.disposed, isTrue);
    await pumpUntil(
      tester,
      () => api.openConnections == 0,
      reason: 'semua koneksi tertutup',
    );
    await tester.runAsync(api.close);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('beranda Kubernetes → kartu membuka ClusterTab; ⌘W menutup '
      'semua koneksi', (tester) async {
    await startApi(tester);
    seedLab(api);
    final ctx = fakeContext(api, namespace: 'default');
    var shells = 0;
    await pumpWorkspace(
      tester,
      overrides: [
        kubeconfigLoaderProvider.overrideWithValue(
          (_) async => KubeconfigLoad(contexts: [ctx]),
        ),
        kubeconfigFilePickerProvider.overrideWithValue(() async => null),
        kubeEnvironmentProvider.overrideWithValue(() async {
          shells++;
          return const {};
        }),
      ],
    );
    await tester.tap(find.byKey(const Key('home.view.kube')));
    await pumpUntil(
      tester,
      () => find.byKey(Key('kube-card.${ctx.key}')).evaluate().isNotEmpty,
      reason: 'kartu konteks',
    );
    expect(api.requestUris, isEmpty); // belum ada koneksi sebelum dibuka
    await tester.tap(find.byKey(Key('kube-card.${ctx.key}')));
    await pumpUntil(
      tester,
      () => find.text('worker-crash').evaluate().isNotEmpty,
      reason: 'tab cluster tersambung',
    );
    expect(find.text('lab'), findsWidgets); // judul tab
    expect(shells, greaterThan(0)); // environment lewat provider (fake)
    await pumpUntil(tester, () => api.activeWatches == 1, reason: 'watch');

    await pressChord(tester, LogicalKeyboardKey.keyW);
    await tester.pump();
    await pumpUntil(
      tester,
      () => api.openConnections == 0,
      reason: 'koneksi tertutup setelah tab ditutup',
    );
    await unmountWorkspace(tester);
    await tester.runAsync(api.close);
  });
}
