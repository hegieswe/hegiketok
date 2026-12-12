// "Sambungkan ulang" di tab cluster dan workspace: pilihan pengguna bertahan,
// kubeconfig dibaca ulang, server yang berubah selalu ditanyakan dulu, dan
// perlindungan mengikuti server yang dipakai. Semua ke FakeKubeApi (loopback).
import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/hosts/hosts_home.dart';
import 'package:nexus_term/src/features/kube/cluster_view.dart';
import 'package:nexus_term/src/features/kube/kube_home.dart';
import 'package:nexus_term/src/features/kube/namespace_picker.dart';
import 'package:nexus_term/src/features/kube/protection_banner.dart';
import 'package:nexus_term/src/features/kube/server_text.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/ssh/ssh_attempt.dart';
import 'package:nexus_term/src/ssh/ssh_connector.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import '../support/app_harness.dart';
import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';
import '../support/silent_ssh.dart';

const widgetsV1 = KubeResourceType(
  group: 'contoh.io',
  version: 'v1',
  kind: 'Widget',
  plural: 'widgets',
  namespaced: true,
  verbs: ['get', 'list', 'watch'],
);

void main() {
  setUpAll(useRealHttpForFakeApi);

  late FakeKubeApi api;
  Future<FakeKubeApi> start(WidgetTester tester) async {
    late FakeKubeApi a;
    await tester.runAsync(() async => a = await FakeKubeApi.start());
    return a;
  }

  final reconnect = find.byKey(const Key('kube.reconnect'));
  Finder filter() => find.descendant(
    of: find.byKey(const Key('kube.filter')),
    matching: find.byType(EditableText),
  );
  String title(WidgetTester t) =>
      t.widget<Text>(find.byKey(const Key('kube.title'))).data!;
  String server(WidgetTester t) => t
      .widget<ServerText>(find.byKey(const Key('kube.header.server')))
      .text;
  bool shows(String text) => find.text(text).evaluate().isNotEmpty;

  group('ClusterView', () {
    Future<void> show(WidgetTester tester, Widget body) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(body: body),
        ),
      );
    }

    Future<void> finish(WidgetTester tester, ClusterSession s) async {
      await tester.pumpWidget(const SizedBox());
      s.dispose();
      await pumpUntil(tester, () => api.openConnections == 0, reason: 'tutup');
      await tester.runAsync(api.close);
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('tipe, namespace, dan saringan bertahan; yang tidak berlaku '
        'lagi kembali ke bawaan', (tester) async {
      api = await start(tester);
      seedLab(api);
      api.addObjects(widgetsV1, [
        {
          'metadata': {'name': 'w-satu', 'namespace': 'team-a'},
        },
        {
          'metadata': {'name': 'w-dua', 'namespace': 'team-a'},
        },
      ]);
      final s = fakeSession(api, namespace: 'default');
      NamespacePicker picker() => tester.widget(find.byType(NamespacePicker));
      unawaited(s.connect());
      await show(tester, ClusterView(session: s, settings: s.settings));
      await pumpUntil(tester, () => shows('worker-crash'), reason: 'pods');
      picker().onChanged({'team-a'});
      await pumpUntil(tester, () => shows('api-0'), reason: 'team-a');
      await tester.tap(find.byKey(const Key('kube.nav.contoh.io/widgets')));
      await pumpUntil(tester, () => shows('w-dua'), reason: 'widgets');
      await tester.enterText(filter(), 'satu');
      await tester.pump();
      expect(shows('w-dua'), isFalse);

      await tester.tap(reconnect);
      await pumpUntil(
        tester,
        () => api.requestCount('/version') == 2 && shows('w-satu'),
        reason: 'tersambung ulang',
      );
      expect(title(tester), contains('Widget'));
      expect(tester.widget<EditableText>(filter()).controller.text, 'satu');
      expect(shows('w-dua'), isFalse);
      expect(picker().selected, {'team-a'});
      await pumpUntil(tester, () => api.activeWatches == 1, reason: '1 watch');

      // team-a dihapus di cluster: pilihan kembali ke bawaan, bukan daftar
      // kosong untuk namespace yang tidak ada.
      api.emit(FakeKubeApi.namespaces, namespaceObj('team-a'), event: 'DELETED');
      await tester.tap(reconnect);
      await pumpUntil(
        tester,
        () => api.requestCount('/version') == 3 && s.connected,
        reason: 'ketiga',
      );
      await pumpUntil(tester, () => api.activeWatches == 1, reason: 'watch 3');
      expect(picker().selected, {'default'});
      await finish(tester, s);
    });

    testWidgets('pemeriksaan izin berhenti selama tab tersembunyi', (
      tester,
    ) async {
      api = await start(tester);
      seedLab(api);
      final s = fakeSession(api, namespace: 'default');
      unawaited(s.connect());
      Widget body(bool visible) => IndexedStack(
        index: visible ? 0 : 1,
        children: [
          ClusterView(session: s, settings: s.settings),
          const SizedBox(),
        ],
      );
      await show(tester, body(true));
      await pumpUntil(
        tester,
        () => api.accessReviews.length > 1,
        reason: 'izin mulai',
      );
      await show(tester, body(false));
      await pumpReal(tester, 20); // yang sedang berjalan boleh selesai
      final before = api.accessReviews.length;
      // Koneksi baru selagi tersembunyi: tidak memeriksa izin per tipe.
      unawaited(s.reconnect());
      await pumpUntil(
        tester,
        () => api.requestCount('/version') == 2 && s.connected,
        reason: 'ulang',
      );
      await pumpReal(tester, 30);
      expect(api.accessReviews.length - before, lessThanOrEqualTo(1));
      await show(tester, body(true));
      await pumpUntil(
        tester,
        () => api.accessReviews.length > before + 5,
        reason: 'lanjut saat tampil',
      );
      await finish(tester, s);
    });

    testWidgets('"Sambungkan ulang" tersedia selama percobaan otomatis '
        'berjalan, dan menggantikannya', (tester) async {
      api = await start(tester);
      seedLab(api);
      final ctx = fakeContext(api, namespace: 'default');
      final sockets = <SilentSocket>[];
      final attempts = <SshAttempt>[];
      final s = ClusterSession(
        ctx,
        ClusterSettings(contextKey: ctx.key, sshHostId: 'h1'),
        openSsh: (_, attempt) async {
          attempts.add(attempt);
          if (attempt.unattended) await Completer<void>().future; // macet
          sockets.add(SilentSocket());
          final client = SSHClient(sockets.last, username: 'tes');
          return SshConnection(client, [client]);
        },
        environment: () async => const {},
        tunnelDialer: (_) async => directDialer(),
        pingTunnel: (_) async {},
        reconnectDelays: const [Duration(milliseconds: 10)],
      );
      final now = find.byKey(const Key('kube.reconnectNow'));
      unawaited(s.connect());
      await show(tester, ClusterView(session: s, settings: s.settings));
      expect(now, findsNothing, reason: 'dimulai pengguna');
      await pumpUntil(tester, () => shows('worker-crash'), reason: 'pods');
      sockets.single.destroy();
      await pumpUntil(tester, () => attempts.length == 2, reason: 'otomatis');
      await tester.pump();
      expect(attempts.last.unattended, isTrue);
      await tester.tap(now);
      await pumpUntil(tester, () => shows('worker-crash'), reason: 'lagi');
      expect(attempts, hasLength(3));
      expect(attempts.last.unattended, isFalse);
      expect(now, findsNothing);
      await finish(tester, s);
    });

    testWidgets('gagal menyambung: "Coba lagi" membaca ulang konteks', (
      tester,
    ) async {
      api = await start(tester);
      seedLab(api);
      api.requiredToken = 'baru';
      final old = fakeContext(api, namespace: 'default');
      var reads = 0;
      final s = ClusterSession(
        old,
        ClusterSettings(contextKey: old.key),
        refreshContext: (c) async {
          reads++;
          return KubeContext(
            sourcePath: c.sourcePath,
            name: c.name,
            namespace: c.namespace,
            cluster: c.cluster,
            user: const KubeUser(name: 'u', token: 'baru'),
          );
        },
        openSsh: (_, _) => throw StateError('tanpa SSH'),
        environment: () async => const {},
        dialer: (_, _) => directDialer(),
      );
      unawaited(s.connect());
      await show(tester, ClusterView(session: s, settings: s.settings));
      await pumpUntil(
        tester,
        () => shows('Coba lagi'),
        reason: 'ditolak',
      );
      expect(find.textContaining('sambungkan ulang dari sini'), findsOneWidget);
      expect(reads, 0, reason: 'tidak dibaca ulang tanpa diminta');
      await tester.tap(find.text('Coba lagi'));
      await pumpUntil(tester, () => shows('worker-crash'), reason: 'masuk');
      expect(reads, 1);
      await finish(tester, s);
    });
  });

  group('workspace', () {
    late KubeconfigLoad load;
    late int reads;

    KubeContext variant(
      KubeContext c, {
      Uri? server,
      String token = 'tok-1',
      String? cluster,
    }) => KubeContext(
      sourcePath: c.sourcePath,
      name: c.name,
      namespace: c.namespace,
      cluster: KubeCluster(
        name: cluster ?? c.cluster.name,
        server: server ?? c.cluster.server,
      ),
      user: KubeUser(name: 'u', token: token),
    );

    Future<void Function(KubeContext)> pump(
      WidgetTester tester,
      KubeContext ctx, {
      Map<String, Object> prefs = const {},
    }) async {
      load = KubeconfigLoad(contexts: [ctx]);
      reads = 0;
      await pumpWorkspace(
        tester,
        initialPrefs: prefs,
        overrides: [
          kubeconfigLoaderProvider.overrideWithValue((_) async {
            reads++;
            return load;
          }),
          kubeconfigFilePickerProvider.overrideWithValue(() async => null),
          kubeEnvironmentProvider.overrideWithValue(() async => const {}),
        ],
      );
      return tester.widget<HostsHome>(find.byType(HostsHome)).onOpenCluster!;
    }

    Future<void> close(WidgetTester tester, [List<FakeKubeApi>? more]) async {
      await unmountWorkspace(tester);
      for (final a in [api, ...?more]) {
        await pumpUntil(tester, () => a.openConnections == 0, reason: 'tutup');
        await tester.runAsync(a.close);
      }
    }

    testWidgets('token habis → pita menjelaskan; login ulang di terminal lalu '
        '"Sambungkan ulang" memakai token baru, pilihan tetap', (tester) async {
      api = await start(tester);
      seedLab(api);
      final ctx = fakeContext(api, namespace: 'default');
      final open = await pump(tester, ctx);
      open(ctx);
      await pumpUntil(tester, () => shows('worker-crash'), reason: 'masuk');
      await pumpUntil(tester, () => api.activeWatches == 1, reason: 'watch');

      api.requiredToken = 'tok-2';
      await tester.runAsync(api.dropWatches);
      await tester.tap(find.byKey(const Key('kube.nav.apps/deployments')));
      final band = find.byKey(const Key('kube.trouble'));
      await pumpUntil(
        tester,
        () => band.evaluate().isNotEmpty,
        reason: 'pita kredensial',
      );
      final readsBefore = reads;
      await tester.pump(const Duration(minutes: 5));
      await pumpReal(tester);
      expect(reads, readsBefore, reason: 'kubeconfig tidak dibaca otomatis');

      load = KubeconfigLoad(contexts: [variant(ctx, token: 'tok-2')]);
      await tester.tap(
        find.descendant(of: band, matching: find.text('Sambungkan ulang')),
      );
      await pumpUntil(
        tester,
        () => shows('1 deployments') && band.evaluate().isEmpty,
        reason: 'deployment',
      );
      expect(title(tester), 'Deployments');
      expect(api.authorizations.last, 'Bearer tok-2');
      expect(find.byType(AlertDialog), findsNothing);
      await close(tester);
    });

    testWidgets('server berubah di kubeconfig: ditanyakan dulu; batal → tidak '
        'ada yang terkirim; setuju → perlindungan ikut server baru, '
        'hanya-baca global tetap', (tester) async {
      api = await start(tester);
      final b = await start(tester);
      seedLab(api);
      b.addObjects(FakeKubeApi.pods, [pod('pod-di-b')]);
      final ctx = fakeContext(api, namespace: 'default');
      final open = await pump(
        tester,
        ctx,
        prefs: {
          // Dilonggarkan pengguna, tetapi hanya untuk server A.
          'kube.cluster.${Uri.encodeComponent(ctx.key)}':
              '{"protection":"free","protectionConfirmed":true,'
              '"server":"${api.url}"}',
        },
      );
      open(ctx);
      await pumpUntil(tester, () => shows('worker-crash'), reason: 'A');
      expect(find.byType(ProtectionBanner), findsNothing);

      load = KubeconfigLoad(
        contexts: [variant(ctx, server: b.url, cluster: 'b-prod')],
      );
      await tester.tap(reconnect);
      await settleBriefly(tester);
      final dialog = find.byType(AlertDialog);
      expect(dialog, findsOneWidget);
      expect(
        tester
            .widget<KubeBadge>(
              find.descendant(of: dialog, matching: find.byType(KubeBadge)),
            )
            .text,
        contains('Produksi'),
      );
      await tester.tap(find.text('Batal'));
      await settleBriefly(tester);
      await pumpReal(tester);
      expect(b.requestUris, isEmpty);
      expect(server(tester), '127.0.0.1:${api.url.port}');
      expect(shows('worker-crash'), isTrue, reason: 'tab lama tetap hidup');

      await tester.tap(reconnect);
      await settleBriefly(tester);
      await tester.tap(find.widgetWithText(FilledButton, 'Sambungkan ulang'));
      await pumpUntil(tester, () => shows('pod-di-b'), reason: 'B');
      expect(server(tester), '127.0.0.1:${b.url.port}');
      final banner = tester.widget<ProtectionBanner>(
        find.byType(ProtectionBanner),
      );
      expect(banner.level, ProtectionLevel.production);
      await pumpUntil(tester, () => api.openConnections == 0, reason: 'A ttp');
      await close(tester, [b]);
    });

    testWidgets('konteks hilang dari kubeconfig: dikatakan, tab lama tetap; '
        'membukanya dari daftar lama tidak membuat tab', (tester) async {
      api = await start(tester);
      seedLab(api);
      final ctx = fakeContext(api, namespace: 'default');
      final gone = fakeContext(api, name: 'hilang');
      final open = await pump(tester, ctx);
      open(gone);
      await settleBriefly(tester);
      expect(find.byType(ClusterView), findsNothing);
      expect(
        find.textContaining('"hilang" tidak ada lagi di kubeconfig'),
        findsOneWidget,
      );

      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(seconds: 1)); // toast hilang
      }
      open(ctx);
      await pumpUntil(tester, () => shows('worker-crash'), reason: 'masuk');
      load = const KubeconfigLoad(contexts: []);
      await tester.tap(reconnect);
      await settleBriefly(tester);
      final notice = find.byKey(const Key('kube.notice'));
      expect(notice, findsOneWidget);
      expect(shows('worker-crash'), isTrue);
      expect(api.requestCount('/version'), 1);
      await tester.tap(find.text('Tutup').last);
      await tester.pump();
      expect(notice, findsNothing);
      await close(tester);
    });

    testWidgets('kartu lama, server sudah lain: tanya dulu; dua klik cepat '
        'tetap satu tab', (tester) async {
      api = await start(tester);
      final b = await start(tester);
      seedLab(b);
      final ctx = fakeContext(api, namespace: 'default');
      final open = await pump(tester, ctx);
      load = KubeconfigLoad(contexts: [variant(ctx, server: b.url)]);
      open(ctx);
      await settleBriefly(tester);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('Tampilkan tab lama'), findsNothing);
      await tester.tap(find.text('Batal'));
      await settleBriefly(tester);
      expect(find.byType(ClusterView), findsNothing);
      expect(api.requestUris, isEmpty);
      expect(b.requestUris, isEmpty);

      load = KubeconfigLoad(contexts: [variant(ctx, token: 'tok-9')]);
      open(ctx);
      open(ctx);
      await pumpUntil(
        tester,
        () => api.activeWatches == 1,
        reason: 'tersambung',
      );
      await pumpReal(tester);
      expect(find.byType(ClusterView, skipOffstage: false), findsOneWidget);
      expect(api.requestCount('/version'), 1);
      expect(api.authorizations, everyElement('Bearer tok-9'));
      expect(find.byType(AlertDialog), findsNothing);
      await close(tester, [b]);
    });
  });
}
