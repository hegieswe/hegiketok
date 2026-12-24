// Tab cluster: stepper saat menyambung, navigasi kiri, pemilih namespace,
// tabel langsung, izin, staleness, perlindungan, dan pembersihan koneksi.
// Semua lalu lintas ke FakeKubeApi di 127.0.0.1 — tidak ada ~/.kube, tidak
// ada shell login.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_dock.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/kube/cluster_view.dart';
import 'package:nexus_term/src/features/hosts/hosts_home.dart';
import 'package:nexus_term/src/features/kube/kubectl_terminal.dart';
import 'package:nexus_term/src/features/kube/namespace_picker.dart';
import 'package:nexus_term/src/features/kube/protection_banner.dart';
import 'package:nexus_term/src/features/kube/resource_table.dart';
import 'package:nexus_term/src/features/settings/settings_providers.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_client.dart' show KubeResourceType;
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
    KubectlLauncher? kubectl,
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
            kubectl: kubectl,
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
    await pumpUntil(
      tester,
      () => api.activeWatches == 1 && find.text('db-0').evaluate().isNotEmpty,
      reason: '1 watch, team-b tampil',
    );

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

  /// Workspace utuh dengan satu konteks fake; beranda Kubernetes terbuka.
  Future<void> pumpKubeWorkspace(
    WidgetTester tester,
    KubeContext ctx, {
    Map<String, Object> prefs = const {},
    List<KubeContext> others = const [],
  }) async {
    await pumpWorkspace(
      tester,
      initialPrefs: prefs,
      overrides: [
        kubeconfigLoaderProvider.overrideWithValue(
          (_) async => KubeconfigLoad(contexts: [ctx, ...others]),
        ),
        kubeconfigFilePickerProvider.overrideWithValue(() async => null),
        kubeEnvironmentProvider.overrideWithValue(() async => const {}),
      ],
    );
    await tester.tap(find.byKey(const Key('home.view.kube')));
    await pumpUntil(
      tester,
      () => find.byKey(Key('kube-card.${ctx.key}')).evaluate().isNotEmpty,
      reason: 'kartu konteks',
    );
  }

  Future<void> closeWorkspace(WidgetTester tester) async {
    await unmountWorkspace(tester);
    await pumpUntil(
      tester,
      () => api.openConnections == 0,
      reason: 'koneksi tertutup',
    );
    await tester.runAsync(api.close);
  }

  testWidgets('Esc dengan laci pengaturan terbuka tidak menutup panel detail', (
    tester,
  ) async {
    await startApi(tester);
    seedLab(api);
    final ctx = fakeContext(api, namespace: 'default');
    await pumpKubeWorkspace(tester, ctx);
    await tester.tap(find.byKey(Key('kube-card.${ctx.key}')));
    await pumpUntil(
      tester,
      () => find.text('worker-crash').evaluate().isNotEmpty,
      reason: 'tabel',
    );
    await tester.tap(find.text('worker-crash'));
    await tester.pump();
    final panel = find.byKey(const Key('kube.detail'));
    expect(panel, findsOneWidget);

    final scaffold = tester.state<ScaffoldState>(find.byType(Scaffold).first);
    scaffold.openEndDrawer();
    await popoverSettle(tester);
    expect(scaffold.isEndDrawerOpen, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await popoverSettle(tester);
    expect(scaffold.isEndDrawerOpen, isFalse);
    expect(panel, findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(panel, findsNothing);
    await closeWorkspace(tester);
  });

  testWidgets('gagal lewat bastion → ubah pengaturan → "Coba lagi" memakai '
      'rute baru', (tester) async {
    await startApi(tester);
    seedLab(api);
    final ctx = fakeContext(api, namespace: 'default');
    await pumpKubeWorkspace(
      tester,
      ctx,
      prefs: {
        'kube.cluster.${Uri.encodeComponent(ctx.key)}':
            '{"protection":"careful","sshHostId":"sudah-dihapus"}',
      },
    );
    await tester.tap(find.byKey(Key('kube-card.${ctx.key}')));
    await pumpUntil(
      tester,
      () => find.textContaining('sudah tidak ada').evaluate().isNotEmpty,
      reason: 'galat bastion terhapus',
    );
    expect(api.requestUris, isEmpty);

    // Pengguna memilih "Langsung" di pengaturan cluster, lalu coba lagi.
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ClusterView)),
    );
    await container
        .read(clusterSettingsProvider.notifier)
        .save(ClusterSettings(contextKey: ctx.key));
    await tester.pump();
    await tester.tap(find.text('Coba lagi'));
    await pumpUntil(
      tester,
      () => find.text('worker-crash').evaluate().isNotEmpty,
      reason: 'tersambung langsung',
    );
    await closeWorkspace(tester);
  });

  testWidgets('konteks yang sama dibuka dua kali → tab lama difokus', (
    tester,
  ) async {
    await startApi(tester);
    seedLab(api);
    final ctx = fakeContext(api, namespace: 'default');
    final other = fakeContext(api, name: 'lain', namespace: 'team-a');
    await pumpKubeWorkspace(tester, ctx, others: [other]);
    // Beranda hilang begitu ada tab, jadi pakai callback workspace yang
    // diberikan ke beranda (jalur yang sama dengan klik kartu).
    final open = tester
        .widget<HostsHome>(find.byType(HostsHome))
        .onOpenCluster!;
    open(ctx);
    await pumpUntil(
      tester,
      () => find.text('worker-crash').evaluate().isNotEmpty,
      reason: 'tab pertama',
    );
    open(other);
    await pumpUntil(
      tester,
      () => find.text('api-0').evaluate().isNotEmpty,
      reason: 'tab kedua',
    );
    expect(find.text('worker-crash'), findsNothing);
    expect(api.requestCount('/version'), 2);

    open(ctx);
    await pumpReal(tester);
    expect(find.text('worker-crash'), findsOneWidget); // tab pertama aktif
    expect(find.text('api-0'), findsNothing);
    expect(find.byType(ClusterView, skipOffstage: false), findsNWidgets(2));
    expect(api.requestCount('/version'), 2); // tidak ada sesi ketiga
    await closeWorkspace(tester);
  });

  testWidgets('tab tersembunyi lama → watch dijeda; tampil lagi → lanjut', (
    tester,
  ) async {
    expect(kHiddenPauseAfter, const Duration(minutes: 3));
    await startApi(tester);
    seedLab(api);
    final s = session(namespace: 'default');
    unawaited(s.connect());
    Future<void> show(bool visible) => tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: IndexedStack(
            index: visible ? 0 : 1,
            children: [
              ClusterView(
                session: s,
                settings: s.settings,
                hiddenPauseAfter: const Duration(seconds: 5),
              ),
              const SizedBox(),
            ],
          ),
        ),
      ),
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    await show(true);
    await pumpUntil(tester, () => api.activeWatches == 1, reason: 'watch');

    // Sebentar tersembunyi: watch tetap hidup.
    await show(false);
    await tester.pump(const Duration(seconds: 4));
    await pumpReal(tester);
    expect(api.activeWatches, 1);
    await show(true);
    await tester.pump(const Duration(seconds: 6));
    await pumpReal(tester);
    expect(api.activeWatches, 1); // penghitung dibatalkan saat tampil

    // Lama tersembunyi: dijeda, perubahan tidak dipantau.
    await show(false);
    await tester.pump(const Duration(seconds: 6));
    await pumpUntil(tester, () => api.activeWatches == 0, reason: 'dijeda');
    api.emit(FakeKubeApi.pods, pod('saat-jeda'));
    await pumpReal(tester);
    expect(api.activeWatches, 0);

    await show(true);
    await pumpUntil(
      tester,
      () => find.text('saat-jeda').evaluate().isNotEmpty,
      reason: 'LIST ulang setelah tampil',
    );
    await pumpUntil(tester, () => api.activeWatches == 1, reason: 'lanjut');
    await finish(tester);
  });

  testWidgets('"Terapkan" tanpa centang nonaktif bila tidak boleh semua', (
    tester,
  ) async {
    Future<void> pump(bool canAll) => tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: NamespacePicker(
              key: ValueKey(canAll),
              namespaces: const ['team-a', 'team-b'],
              selected: const {'team-a'},
              canListAll: canAll,
              onChanged: (_) {},
            ),
          ),
        ),
      ),
    );
    bool enabled() =>
        tester
            .widget<FilledButton>(find.byKey(const Key('kube.ns.apply')))
            .onPressed !=
        null;
    for (final canAll in [false, true]) {
      await pump(canAll);
      await tester.tap(find.byKey(const Key('kube.ns-picker')));
      await popoverSettle(tester);
      expect(enabled(), isTrue);
      await tester.tap(find.byKey(const Key('kube.ns.check.team-a')));
      await tester.pump();
      expect(enabled(), canAll, reason: 'canListAll=$canAll');
      await tester.tap(find.byKey(const Key('kube.ns.check.team-b')));
      await tester.pump();
      expect(enabled(), isTrue);
      await tester.tap(find.text('Batal'));
      await popoverSettle(tester);
    }
  });

  testWidgets('tabel 812 px: Umur terlihat; sempit: Status terlihat dan '
      'scrollbar vertikal tetap di layar', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final items = [
      for (var i = 0; i < 200; i++) pod('pod-${i.toString().padLeft(3, '0')}'),
    ];
    Future<void> pump(double width) async {
      tester.view.physicalSize = Size(width, 500);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: ResourceTable(type: FakeKubeApi.pods, items: items),
          ),
        ),
      );
      await tester.pump();
    }

    // 1280 - sidebar host (256) - navigasi (212).
    await pump(812);
    expect(tester.getRect(find.text('Umur')).right, lessThanOrEqualTo(812));
    // 800 - sidebar host (256) - navigasi sempit (152).
    await pump(392);
    expect(tester.getRect(find.text('Status')).right, lessThan(392));
    final bar = find.byKey(const Key('kube.table.vbar'));
    expect(tester.getRect(bar).right, lessThanOrEqualTo(392));
    // Scrollbar berada DI LUAR isi yang bergulir mendatar.
    expect(
      find.ancestor(of: bar, matching: find.byKey(const Key('kube.table.h'))),
      findsNothing,
    );
    expect(tester.widget<RawScrollbar>(bar).thumbVisibility, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('20.000 pod dengan urutan aktif: event watch langsung masuk ke '
      'posisi terurut', (tester) async {
    await startApi(tester);
    api.addObjects(FakeKubeApi.pods, [
      for (var i = 0; i < 20000; i++)
        pod('pod-${i.toString().padLeft(5, '0')}', restarts: i % 50),
    ]);
    final s = session(namespace: 'default');
    await pumpView(tester, s);
    await pumpUntil(
      tester,
      () => find.text('20000 pods').evaluate().isNotEmpty,
      timeout: const Duration(seconds: 60),
      reason: '20000 baris',
    );
    await pumpUntil(tester, () => api.activeWatches == 1, reason: 'watch');
    await tester.tap(find.text('Restart'));
    await tester.pump();
    await tester.tap(find.text('Restart'));
    await tester.pump();
    String first() =>
        (find.byKey(const ValueKey('kube.cell.name')).evaluate().first.widget
                as Text)
            .data!;
    expect(first(), 'pod-00049');
    for (var i = 0; i < 20; i++) {
      final name = 'pod-${(i * 7).toString().padLeft(5, '0')}';
      api.emit(FakeKubeApi.pods, pod(name, restarts: 100 + i));
      await pumpUntil(tester, () => first() == name, reason: 'urut $i');
    }
    expect(find.text('20000 pods'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await finish(tester);
  });

  /// Jenis berjamak panjang tanpa watch ("Tidak dipantau langsung"), 12
  /// objek, daftar sudah tampil. [detail]: panel detail dibuka.
  Future<ClusterSession> openHpa(
    WidgetTester tester, {
    bool detail = false,
    bool terminal = false,
  }) async {
    const hpa = KubeResourceType(
      group: 'autoscaling',
      version: 'v2',
      kind: 'HorizontalPodAutoscaler',
      plural: 'horizontalpodautoscalers',
      namespaced: true,
      verbs: ['get', 'list'], // tanpa watch: "Tidak dipantau langsung"
    );
    await startApi(tester);
    seedLab(api);
    api.addObjects(hpa, [
      for (var i = 0; i < 12; i++)
        {
          'metadata': {'name': 'hpa-$i', 'namespace': 'default'},
          'spec': <String, dynamic>{},
        },
    ]);
    final s = session();
    KubectlLauncher? kubectl;
    if (terminal) {
      final access = KubeAccess(
        level: () => ProtectionLevel.careful,
        globalReadOnly: () => false,
        routeIdentity: () => s.routeIdentity,
      );
      final dock = DockController();
      kubectl = KubectlLauncher(
        session: s,
        access: access,
        dock: dock,
        host: () => throw StateError('tes ini tidak membuka terminal'),
      );
      addTearDown(() {
        kubectl!.dispose();
        dock.dispose();
      });
    }
    await pumpView(tester, s, width: 1400, height: 800, kubectl: kubectl);
    await pumpUntil(
      tester,
      () => navItem('autoscaling', 'horizontalpodautoscalers')
          .evaluate()
          .isNotEmpty,
      reason: 'navigasi',
    );
    final nav = navItem('autoscaling', 'horizontalpodautoscalers');
    await tester.ensureVisible(nav);
    await tester.pump();
    await tester.tap(nav);
    await pumpUntil(
      tester,
      () => find.text('hpa-3').evaluate().isNotEmpty,
      reason: 'daftar HPA',
    );
    if (detail) {
      await tester.tap(find.text('hpa-3'));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    }
    await pumpReal(tester);
    if (terminal) {
      expect(find.byKey(const Key('kube.kubectl')), findsOneWidget);
    }
    return s;
  }

  /// Lebar-lebar yang dulu meluberkan judul (pemilih namespace + saringan di
  /// satu baris menyisakan ruang terlalu sempit untuk jumlah dan status).
  Future<void> sweepWidths(WidgetTester tester) async {
    for (var w = 700.0; w <= 1700; w += 40) {
      tester.view.physicalSize = Size(w, 800);
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'lebar $w');
    }
    expect(find.byKey(const Key('kube.title')), findsOneWidget);
  }

  testWidgets('judul toolbar tidak pernah luber: jenis berjamak panjang yang '
      'tidak dipantau langsung, dengan panel detail terbuka, di banyak lebar', (
    tester,
  ) async {
    await openHpa(tester, detail: true);
    await sweepWidths(tester);
    await finish(tester);
  });

  testWidgets('judul toolbar tidak pernah luber juga dengan tombol Terminal, '
      'dengan dan tanpa panel detail, juga dengan teks diperbesar', (
    tester,
  ) async {
    await openHpa(tester, terminal: true);
    await sweepWidths(tester);
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await sweepWidths(tester);
    tester.platformDispatcher.clearTextScaleFactorTestValue();
    tester.view.physicalSize = const Size(1400, 800);
    await tester.pump();
    await tester.tap(find.text('hpa-3'));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpReal(tester);
    await sweepWidths(tester);
    await finish(tester);
  });

  testWidgets('susunan toolbar tidak berganti saat daftar dimuat ulang: '
      '"Memuat…" yang lebih pendek tidak membuatnya jadi satu baris', (
    tester,
  ) async {
    await openHpa(tester);
    final filter = find.byKey(const Key('kube.filter'));
    final title = find.byKey(const Key('kube.title'));
    bool oneRow() =>
        (tester.getCenter(filter).dy - tester.getCenter(title).dy).abs() < 12;
    // Lebar satu baris tersempit saat diam; sedikit di bawahnya dua baris.
    // Dulu, selama LIST ulang, label "Memuat…" yang jauh lebih pendek
    // membuat lebar ini cukup untuk satu baris: toolbar dan tabel melompat.
    double? narrowest;
    for (var w = 1900.0; w >= 700; w -= 10) {
      tester.view.physicalSize = Size(w, 800);
      await tester.pump();
      if (!oneRow()) break;
      narrowest = w;
    }
    expect(narrowest, isNotNull, reason: 'ada lebar satu baris');
    final width = narrowest! - 20;
    tester.view.physicalSize = Size(width, 800);
    await tester.pump();
    expect(find.text('Tidak dipantau langsung'), findsOneWidget);
    expect(oneRow(), isFalse);
    final filterAt = tester.getTopLeft(filter);
    final row = find.text('hpa-0');
    final rowAt = tester.getTopLeft(row);

    api.latency = const Duration(milliseconds: 800);
    await tester.tap(find.byKey(const Key('kube.refresh')));
    // Awal LIST sendiri tidak memberi tahu tampilan; pembangunan ulang apa
    // pun selama LIST (di sini: mengetik di saringan) menampilkan "Memuat…".
    await tester.enterText(
      find.descendant(of: filter, matching: find.byType(EditableText)),
      'hpa',
    );
    await pumpUntil(
      tester,
      () => find.text('Memuat…').evaluate().isNotEmpty,
      reason: 'muat ulang mulai',
    );
    expect(oneRow(), isFalse, reason: 'selama memuat, lebar $width');
    expect(tester.getTopLeft(filter), filterAt);
    expect(tester.getTopLeft(row), rowAt, reason: 'tabel tidak bergeser');
    await pumpUntil(
      tester,
      () => find.text('Tidak dipantau langsung').evaluate().isNotEmpty,
      reason: 'muat ulang selesai',
    );
    api.latency = Duration.zero;
    expect(oneRow(), isFalse);
    expect(tester.getTopLeft(row), rowAt);
    expect(tester.takeException(), isNull);
    await finish(tester);
  });
}
