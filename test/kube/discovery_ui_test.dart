// Yang terlihat di tab cluster saat discovery tidak lengkap, tipe tidak bisa
// dipantau, atau namespace yang dipilih sangat banyak.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_view.dart';
import 'package:nexus_term/src/features/kube/namespace_picker.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';

KubeResourceType _type(String group, String plural, String kind, List<String> verbs) =>
    KubeResourceType(
      group: group,
      version: 'v1',
      kind: kind,
      plural: plural,
      namespaced: true,
      verbs: verbs,
    );

void main() {
  setUpAll(useRealHttpForFakeApi);
  late FakeKubeApi api;

  Future<void> pump(WidgetTester tester, Widget body, {double width = 1280}) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 900);
    addTearDown(tester.view.reset);
    return tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(body: body),
      ),
    );
  }

  Future<ClusterSession> open(WidgetTester tester, {double width = 1280}) async {
    final s = fakeSession(api, namespace: 'default');
    unawaited(s.connect());
    await pump(
      tester,
      ClusterView(session: s, settings: s.settings),
      width: width,
    );
    await pumpUntil(
      tester,
      () => find.text('worker-crash').evaluate().isNotEmpty,
      reason: 'pods',
    );
    return s;
  }

  Future<void> finish(WidgetTester tester, ClusterSession s) async {
    await tester.pumpWidget(const SizedBox());
    s.dispose();
    await pumpUntil(tester, () => api.openConnections == 0, reason: 'tutup');
    await tester.runAsync(api.close);
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('API yang tidak tersedia disebut; tipe tanpa tempat ada di '
      '"Lainnya"', (tester) async {
    await tester.runAsync(() async => api = await FakeKubeApi.start());
    seedLab(api);
    api
      ..addObjects(_type('storage.k8s.io', 'csidrivers', 'CSIDriver', ['list']), [])
      ..addObjects(_type('metrics.lain.io', 'm', 'M', ['list']), [])
      ..staleVersions.add('metrics.lain.io/v1');
    final s = await open(tester);
    final nav = find.byType(Scrollable).first;
    await tester.scrollUntilVisible(
      find.byKey(const Key('kube.unavailable')),
      200,
      scrollable: nav,
    );
    expect(find.text('metrics.lain.io/v1'), findsOneWidget);
    expect(find.text('LAINNYA'), findsOneWidget);
    expect(find.text('CSIDriver'), findsOneWidget);
    await finish(tester, s);
  });

  for (final width in [1280.0, 620.0]) {
    testWidgets('tipe tanpa watch: "Tidak dipantau langsung" dan tombol '
        'segarkan ($width)', (tester) async {
      await tester.runAsync(() async => api = await FakeKubeApi.start());
      seedLab(api);
      final diam = _type('contoh.io', 'diam', 'Diam', ['get', 'list']);
      api.addObjects(diam, [
        {
          'metadata': {'name': 'satu', 'namespace': 'default'},
        },
      ]);
      final s = await open(tester, width: width);
      final item = find.byKey(const Key('kube.nav.contoh.io/diam'));
      await tester.scrollUntilVisible(
        item,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(item);
      await pumpUntil(
        tester,
        () => find.text('satu').evaluate().isNotEmpty,
        reason: 'daftar',
      );
      expect(find.text('Tidak dipantau langsung'), findsOneWidget);
      expect(find.textContaining('usang'), findsNothing);
      api.addObjects(diam, [
        {
          'metadata': {'name': 'dua', 'namespace': 'default'},
        },
      ]);
      await tester.tap(find.byKey(const Key('kube.refresh')));
      await pumpUntil(
        tester,
        () => find.text('dua').evaluate().isNotEmpty,
        reason: 'disegarkan',
      );
      expect(tester.takeException(), isNull);
      await finish(tester, s);
    });
  }

  testWidgets('koneksi tidak aman disebut di dalam tab', (tester) async {
    Future<Finder> strip(String server, {bool insecure = false}) async {
      final ctx = KubeContext(
        sourcePath: '/c',
        name: 'lab',
        cluster: KubeCluster(
          name: 'lab',
          server: Uri.parse(server),
          insecureSkipTlsVerify: insecure,
        ),
        user: const KubeUser(name: 'u'),
      );
      final s = ClusterSession(
        ctx,
        ClusterSettings(contextKey: ctx.key),
        openSsh: (_, _) => throw StateError('tanpa SSH'),
        environment: () async => const {},
      );
      addTearDown(s.dispose);
      await pump(tester, ClusterView(key: UniqueKey(), session: s, settings: s.settings));
      return find.byKey(const Key('kube.insecure'));
    }

    expect(await strip('https://api.contoh.id:6443'), findsNothing);
    expect(await strip('http://127.0.0.1:8001'), findsNothing);
    expect(await strip('https://api.contoh.id', insecure: true), findsOneWidget);
    expect(find.textContaining('tidak diverifikasi'), findsOneWidget);
    expect(await strip('http://api.contoh.id:8080'), findsOneWidget);
    expect(find.textContaining('tanpa enkripsi'), findsOneWidget);
  });

  testWidgets('mencentang sangat banyak namespace: diperingatkan', (
    tester,
  ) async {
    final names = [for (var i = 10; i < 40; i++) 'ns-$i'];
    Widget picker(Set<String> selected, bool all) => Align(
      alignment: Alignment.topLeft,
      child: NamespacePicker(
        namespaces: names,
        selected: selected,
        canListAll: all,
        onChanged: (_) {},
      ),
    );
    final many = find.byKey(const Key('kube.ns.many'));
    Future<void> openPicker() async {
      await tester.tap(find.byType(NamespacePicker));
      await tester.pumpAndSettle();
    }

    await pump(tester, picker(names.take(20).toSet(), true));
    await openPicker();
    expect(many, findsNothing);
    final extra = find.byKey(const Key('kube.ns.check.ns-30'));
    await tester.scrollUntilVisible(
      extra,
      100,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.ensureVisible(extra);
    await tester.pump();
    await tester.tap(extra);
    await tester.pump();
    expect(many, findsOneWidget);
    expect(find.textContaining('"Semua namespace" lebih ringan'), findsOneWidget);
    await tester.tap(find.text('Batal'));
    await tester.pumpAndSettle();

    await pump(tester, picker(names.take(25).toSet(), false));
    await openPicker();
    expect(many, findsOneWidget);
    expect(find.textContaining('lebih ringan'), findsNothing);
  });
}
