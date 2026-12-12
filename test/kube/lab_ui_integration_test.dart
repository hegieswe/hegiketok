// Tab cluster yang utuh (widget asli) di atas API server lab k3d lokal.
// Dilewati bila lab mati; pemilihan server dijaga ../support/kube_lab.dart.
//
// Batas waktu mencakup menunggu saat yang tenang (awaitCalmLab).
@Timeout(Duration(minutes: 5))
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';

import '../support/app_harness.dart';
import '../support/kube_lab.dart';
import '../support/kube_view_fixtures.dart';

Future<void> main() async {
  final skip = await kubeLabSkipReason();
  setUpAll(useRealHttpForFakeApi);

  final panel = find.byKey(const Key('kube.detail'));
  Finder inPanel(Finder f) => find.descendant(of: panel, matching: f);
  Finder textOf(Pattern p) => find.textContaining(p);

  Future<void> waitFor(WidgetTester tester, Finder f, String what) =>
      pumpUntil(tester, () => f.evaluate().isNotEmpty, reason: what);

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.ensureVisible(find.byKey(Key(key)));
    await tester.pump();
    await tester.tap(find.byKey(Key(key)));
    await pumpReal(tester, 12);
  }

  Future<ClusterSession> open(WidgetTester tester, String config) async {
    final session = labSession(config);
    await pumpWorkspace(
      tester,
      settle: false,
      width: 1440,
      height: 900,
      tabs: [InitialWorkspaceTab(ClusterTab(session))],
    );
    await pumpUntil(
      tester,
      () => session.connected || session.failure != null,
      reason: 'tersambung',
    );
    expect(session.failure?.full, isNull);
    return session;
  }

  group('lab', () {
    setUpAll(expectLabReady);

    testWidgets('tabel, detail crasher, event, relasi, Secret, Ringkasan', (
      tester,
    ) async {
      await tester.runAsync(() => awaitCalmLab({'crasher'}));
      await open(tester, labAdminConfig);
      await waitFor(
        tester,
        find.byKey(const Key('kube.filter')),
        'kotak saring',
      );
      await tester.enterText(find.byKey(const Key('kube.filter')), 'crasher');
      final row = textOf(RegExp(r'^crasher-'));
      await waitFor(tester, row, 'baris crasher');
      await tester.tap(row.first);
      await waitFor(
        tester,
        inPanel(textOf('CrashLoopBackOff')),
        'status crasher',
      );

      await tap(tester, 'kube.detail.tab.event');
      await waitFor(tester, inPanel(find.text('BackOff')), 'event BackOff');
      await tap(tester, 'kube.detail.tab.relasi');
      final owner = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith(
              'kube.rel.apps/replicasets/crasher-',
            ),
      );
      await waitFor(tester, owner, 'pemilik');
      await tester.tap(owner.first);
      await waitFor(tester, inPanel(textOf('ReplicaSet')), 'ReplicaSet');
      await tap(tester, 'kube.detail.close');

      await tester.enterText(find.byKey(const Key('kube.filter')), '');
      await tap(tester, 'kube.nav./secrets');
      final secret = find.text('db-credentials');
      await waitFor(tester, secret, 'Secret');
      await tester.tap(secret.first);
      await pumpReal(tester, 12);
      const password = 'lab-only-not-a-real-password';
      expect(inPanel(find.text('password')), findsOneWidget);
      expect(textOf(password), findsNothing);
      await tap(tester, 'kube.secret.show.password');
      expect(inPanel(textOf(password)), findsOneWidget);
      await tap(tester, 'kube.detail.tab.yaml');
      expect(textOf(password), findsNothing);
      await tap(tester, 'kube.detail.close');

      // Navigasi sudah tergulir ke Secrets; kembali ke atas.
      await tester.scrollUntilVisible(
        find.byKey(const Key('kube.nav.overview')),
        -200,
        scrollable: find.ancestor(
          of: find.byKey(const Key('kube.nav./secrets')),
          matching: find.byType(Scrollable),
        ),
      );
      await tap(tester, 'kube.nav.overview');
      await waitFor(tester, textOf(RegExp(r'^crasher-')), 'pod bermasalah');
      await pumpUntil(
        tester,
        () => find.text('Memuat…').evaluate().isEmpty,
        reason: 'semua kartu',
      );
      await unmountWorkspace(tester);
    });

    testWidgets('akun terbatas melihat team-a dan alasan per kartu', (
      tester,
    ) async {
      await open(tester, labLimitedConfig);
      await waitFor(tester, find.text('sample'), 'pod sample');
      await tap(tester, 'kube.nav.overview');
      await waitFor(tester, textOf('Tidak ada izin list nodes'), 'alasan node');
      expect(textOf('Access Denied'), findsNothing);
      await unmountWorkspace(tester);
    });
  }, skip: skip);
}
