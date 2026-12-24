// Tampilan node: taint di ringkasan dan detail, tombol Cordon/Uncordon dan
// Drain di panel detail, dialog rencana drain (centang pod tanpa pengendali
// dan emptyDir), dan kemajuan/hasil drain di dock tab cluster, lewat
// ActionRunner dan dialog sungguhan ke FakeKubeApi.
//
// Render PNG kedua tema: `HEGI_SHOTS_DIR=<folder> flutter test
// test/kube/drain_view_test.dart --name render` (tanpa variabel itu grup
// render dilewati).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/action_dialog.dart';
import 'package:nexus_term/src/features/kube/cluster_dock.dart';
import 'package:nexus_term/src/features/kube/drain_view.dart';
import 'package:nexus_term/src/features/kube/resource_detail.dart';
import 'package:nexus_term/src/features/kube/resource_summary.dart';
import 'package:nexus_term/src/kube/action_log.dart';
import 'package:nexus_term/src/kube/action_runner.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/drain.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/overview.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';
import '../support/temp_dir.dart';
import '../support/visual.dart';

const _pods = FakeKubeApi.pods;
const _nodes = FakeKubeApi.nodes;
const _node = 'worker-1';

Map<String, dynamic> _owner(String kind, String name) => {
  'apiVersion': 'apps/v1',
  'kind': kind,
  'name': name,
  'uid': 'o-$name',
  'controller': true,
};

Map<String, dynamic> _pod(
  String name, {
  String ns = 'shop',
  Map<String, dynamic>? owner,
  bool emptyDir = false,
}) => {
  'metadata': {
    'name': name,
    'namespace': ns,
    'uid': 'uid-$ns-$name',
    if (owner != null) 'ownerReferences': [owner],
  },
  'spec': {
    'nodeName': _node,
    'containers': [
      {'name': 'app', 'image': 'nginx:1'},
    ],
    if (emptyDir)
      'volumes': [
        {'name': 'cache', 'emptyDir': <String, dynamic>{}},
      ],
  },
  'status': {'phase': 'Running'},
};

final _taints = [
  {'key': 'dedicated', 'value': 'gpu', 'effect': 'NoSchedule'},
  {'key': 'spot', 'effect': 'PreferNoSchedule'},
];

({int code, String reason, String message, Map<String, dynamic>? details})
_pdb429() => (
  code: 429,
  reason: 'TooManyRequests',
  message: "Cannot evict pod as it would violate the pod's disruption budget.",
  details: {
    'causes': [
      {
        'reason': 'DisruptionBudget',
        'message':
            'The disruption budget web-pdb needs 1 healthy pods and has 1 '
            'currently',
      },
    ],
  },
);

void main() {
  group('taint', () {
    test('keterangan node di Ringkasan menyebut taint-nya', () {
      final n = {
        'metadata': {'name': _node},
        'spec': {'unschedulable': true, 'taints': _taints},
        'status': {
          'conditions': [
            {'type': 'Ready', 'status': 'True'},
          ],
        },
      };
      expect(
        nodeProblemDetail(n),
        'taint: dedicated=gpu:NoSchedule, spot:PreferNoSchedule',
      );
    });

    testWidgets('ringkasan detail node: taint sebagai chip; tanpa taint '
        'dikatakan', (tester) async {
      Future<void> pump(Map<String, dynamic> spec) => tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: ResourceSummary(
              type: _nodes,
              object: {
                'metadata': {'name': _node},
                'spec': spec,
              },
              secretData: null,
              version: 'v',
            ),
          ),
        ),
      );
      await pump({'taints': _taints});
      expect(find.byKey(const Key('kube.summary.taints')), findsOneWidget);
      expect(find.text('dedicated=gpu:NoSchedule'), findsOneWidget);
      expect(find.text('spot:PreferNoSchedule'), findsOneWidget);
      await pump(<String, dynamic>{});
      expect(find.text('Node ini tidak punya taint.'), findsOneWidget);
    });
  });

  late FakeKubeApi api;
  late ClusterSession session;
  late KubeAccess access;
  late ActionRunner runner;
  late DockController dock;
  late Directory dir;
  var level = ProtectionLevel.careful;

  setUpAll(useRealHttpForFakeApi);

  Future<void> start(WidgetTester tester, {bool unmanaged = false}) async {
    level = ProtectionLevel.careful;
    await tester.runAsync(() async {
      api = await FakeKubeApi.start();
      api.addObjects(_nodes, [
        {
          'metadata': {'name': _node},
          'spec': {'taints': _taints},
          'status': {
            'conditions': [
              {'type': 'Ready', 'status': 'True'},
            ],
          },
        },
      ]);
      api.addObjects(_pods, [
        _pod('web-1', owner: _owner('ReplicaSet', 'web-7d')),
        _pod('web-2', owner: _owner('ReplicaSet', 'web-7d')),
        _pod('cache-0', owner: _owner('StatefulSet', 'cache'), emptyDir: true),
        _pod('agent-x', ns: 'kube-system', owner: _owner('DaemonSet', 'agent')),
        if (unmanaged) _pod('lepas'),
      ]);
      session = fakeSession(api);
      await session.connect();
      dir = await Directory.systemTemp.createTemp('hegi-drainview-');
    });
    access = KubeAccess(
      level: () => level,
      globalReadOnly: () => false,
      routeIdentity: () => session.routeIdentity,
    );
    final log = ActionLog('${dir.path}/kube-actions.jsonl');
    runner = ActionRunner(
      session,
      access,
      () async => log,
      ui: const DialogActionUi(),
    );
    dock = DockController();
  }

  Future<void> stop(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    dock.dispose();
    runner.dispose();
    access.dispose();
    session.dispose();
    await tester.runAsync(() async {
      await api.close();
      deleteTemp(dir, quiet: true);
    });
  }

  Map<String, dynamic> node() => api.object(_nodes, null, _node)!;

  Future<void> pumpDetail(
    WidgetTester tester, {
    ThemeData? theme,
    Size size = const Size(1280, 900),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      RepaintBoundary(
        key: shotBoundaryKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: theme ?? AppTheme.dark,
          home: Scaffold(
            body: ClusterDock(
              controller: dock,
              child: ResourceDetail(
                session: session,
                type: _nodes,
                object: node(),
                onNavigate: (_) {},
                runner: runner,
                dock: dock,
              ),
            ),
          ),
        ),
      ),
    );
    await pumpReal(tester);
  }

  Future<void> waitFor(WidgetTester tester, Finder f, String reason) =>
      pumpUntil(tester, () => f.evaluate().isNotEmpty, reason: reason);

  const dialog = Key('kube.action.dialog');
  const confirm = Key('kube.action.confirm');
  const cordonKey = Key('kube.node.cordon');
  const drainKey = Key('kube.node.drain');

  String tipOf(WidgetTester tester, Key key) => tester
      .widget<Tooltip>(
        find.descendant(of: find.byKey(key), matching: find.byType(Tooltip)),
      )
      .message!;

  DrainDockItem? item() => dock.items.whereType<DrainDockItem>().firstOrNull;

  /// Dialog izin lalu dialog hasil dry-run, keduanya disetujui.
  Future<void> confirmBoth(WidgetTester tester, String what) async {
    await waitFor(tester, find.byKey(dialog), 'izin: $what');
    await tester.tap(find.byKey(confirm));
    await waitFor(tester, find.byKey(const Key('kube.action.dryRunOk')), what);
    await tester.tap(find.byKey(confirm));
  }

  /// Rencana → izin (konfirmasi tegas) → hasil dry-run → jalan.
  Future<void> approve(WidgetTester tester, {bool emptyDir = true}) async {
    await waitFor(tester, find.byKey(const Key('kube.drain.plan')), 'rencana');
    if (emptyDir) {
      await tester.tap(find.byKey(const Key('kube.drain.emptyDir')));
      await tester.pump();
    }
    await tester.tap(find.byKey(const Key('kube.drain.next')));
    await waitFor(tester, find.byKey(dialog), 'dialog izin');
    expect(find.text('Drain node $_node'), findsWidgets);
    await tester.tap(find.byKey(confirm));
    await waitFor(
      tester,
      find.byKey(const Key('kube.action.dryRunOk')),
      'hasil dry-run',
    );
    await tester.tap(find.byKey(confirm));
    await pumpUntil(
      tester,
      () => find.byKey(dialog).evaluate().isEmpty,
      reason: 'dialog tertutup',
    );
  }

  group('tombol node', () {
    testWidgets('Cordon lalu Uncordon lewat dialog; Hanya-baca: nonaktif '
        'dengan alasan', (tester) async {
      await start(tester);
      await pumpDetail(tester);
      expect(find.text('dedicated=gpu:NoSchedule'), findsOneWidget);
      await tester.tap(find.byKey(cordonKey));
      await confirmBoth(tester, 'dry-run cordon');
      await pumpUntil(
        tester,
        () => node()['spec']['unschedulable'] == true,
        reason: 'cordon',
      );
      final patch = api.mutations.lastWhere((m) => !m.dryRun);
      expect(patch.json, {
        'metadata': {'uid': node()['metadata']['uid']},
        'spec': {'unschedulable': true},
      });
      await pumpReal(tester);

      await pumpDetail(tester);
      expect(
        find.descendant(
          of: find.byKey(cordonKey),
          matching: find.text('Uncordon'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(cordonKey));
      await confirmBoth(tester, 'dry-run uncordon');
      await pumpUntil(
        tester,
        () => !(node()['spec'] as Map).containsKey('unschedulable'),
        reason: 'uncordon',
      );

      level = ProtectionLevel.readOnly;
      access.refresh();
      await pumpDetail(tester);
      await pumpReal(tester);
      expect(tipOf(tester, cordonKey), contains('Hanya-baca'));
      expect(tipOf(tester, drainKey), contains('Hanya-baca'));
      await stop(tester);
    });
  });

  testWidgets('RBAC menolak semuanya: Cordon dan Drain terlihat, nonaktif, '
      'dan menyebut izin yang kurang', (tester) async {
    await start(tester);
    api.accessPolicy = (_) => false;
    await pumpDetail(tester);
    await pumpUntil(
      tester,
      () =>
          tipOf(tester, cordonKey).contains('Butuh izin') &&
          tipOf(tester, drainKey).contains('Butuh izin'),
      reason: 'alasan RBAC',
    );
    expect(tipOf(tester, cordonKey), contains('nodes'));
    expect(api.mutations, isEmpty);
    await stop(tester);
  });

  group('drain', () {
    testWidgets('rencana: DaemonSet dilewati, pod tanpa pengendali dan '
        'emptyDir memblokir sampai dicentang', (tester) async {
      await start(tester, unmanaged: true);
      await pumpDetail(tester);
      await tester.tap(find.byKey(drainKey));
      await waitFor(
        tester,
        find.byKey(const Key('kube.drain.plan')),
        'rencana',
      );
      expect(
        find.byKey(const Key('kube.drain.group.daemonset')),
        findsOneWidget,
      );
      expect(find.textContaining('kube-system/agent-x'), findsOneWidget);
      expect(find.byKey(const Key('kube.drain.refusal')), findsOneWidget);
      FilledButton next() =>
          tester.widget<FilledButton>(find.byKey(const Key('kube.drain.next')));
      expect(next().onPressed, isNull);
      await tester.tap(find.byKey(const Key('kube.drain.unmanaged')));
      await tester.pump();
      expect(find.textContaining('emptyDir'), findsWidgets);
      expect(next().onPressed, isNull, reason: 'emptyDir belum dicentang');
      await tester.tap(find.byKey(const Key('kube.drain.emptyDir')));
      await tester.pump();
      expect(next().onPressed, isNotNull);
      await tester.tap(find.byKey(const Key('kube.drain.cancelPlan')));
      await pumpReal(tester);
      expect(api.mutations, isEmpty);
      expect(item(), isNull);
      await stop(tester);
    });

    testWidgets('klik ganda Drain selagi pod dibaca: satu dialog rencana', (
      tester,
    ) async {
      await start(tester);
      await pumpDetail(tester);
      await tester.tap(find.byKey(drainKey));
      await tester.tap(find.byKey(drainKey));
      await waitFor(
        tester,
        find.byKey(const Key('kube.drain.plan')),
        'rencana',
      );
      await pumpReal(tester);
      expect(find.byKey(const Key('kube.drain.plan')), findsOneWidget);
      await tester.tap(find.byKey(const Key('kube.drain.cancelPlan')));
      await pumpReal(tester);
      expect(find.byKey(const Key('kube.drain.plan')), findsNothing);
      expect(runner.preparing, isFalse);
      await stop(tester);
    });

    testWidgets('tingkat dinaikkan ke Hanya-baca selagi rencana terbuka: '
        'Lanjut nonaktif dengan alasan', (tester) async {
      await start(tester);
      await pumpDetail(tester);
      await tester.tap(find.byKey(drainKey));
      await waitFor(
        tester,
        find.byKey(const Key('kube.drain.plan')),
        'rencana',
      );
      FilledButton next() =>
          tester.widget<FilledButton>(find.byKey(const Key('kube.drain.next')));
      await tester.tap(find.byKey(const Key('kube.drain.emptyDir')));
      await tester.pump();
      expect(next().onPressed, isNotNull);
      level = ProtectionLevel.readOnly;
      access.refresh();
      await tester.pump();
      expect(next().onPressed, isNull);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('kube.drain.next.status')))
            .data,
        startsWith('Tidak bisa dijalankan: '),
      );
      await tester.tap(find.byKey(const Key('kube.drain.cancelPlan')));
      await pumpReal(tester);
      expect(api.mutations, isEmpty);
      await stop(tester);
    });

    testWidgets('jalan sampai selesai: kemajuan di dock, node tetap cordon '
        'dengan tombol Uncordon', (tester) async {
      await start(tester);
      await pumpDetail(tester);
      await tester.tap(find.byKey(drainKey));
      await approve(tester);
      await pumpUntil(
        tester,
        () => item()?.run.finished ?? false,
        reason: 'drain selesai',
      );
      expect(item()!.run.phase, DrainPhase.done, reason: item()!.run.note);
      await pumpReal(tester);
      expect(find.byKey(const Key('kube.drain.result')), findsOneWidget);
      expect(
        find.textContaining('Eviction diterima untuk semua pod'),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('kube.drain.pod.shop/web-1')),
        findsOneWidget,
      );
      expect(api.object(_pods, 'kube-system', 'agent-x'), isNotNull);
      expect(node()['spec']['unschedulable'], isTrue);

      await tester.tap(find.byKey(const Key('kube.drain.uncordon')));
      await confirmBoth(tester, 'dry-run uncordon');
      await pumpUntil(
        tester,
        () => !(node()['spec'] as Map).containsKey('unschedulable'),
        reason: 'uncordon',
      );
      await pumpReal(tester);
      expect(find.textContaining('sudah di-uncordon'), findsOneWidget);
      await stop(tester);
    });

    testWidgets('Batalkan dari dock saat ditahan PDB: sisa tidak dikirim, '
        'node tetap cordon dengan keterangan', (tester) async {
      await start(tester);
      api.replyTo = (m) => m.uri.path.endsWith('/web-1/eviction') && !m.dryRun
          ? _pdb429()
          : null;
      await pumpDetail(tester);
      await tester.tap(find.byKey(drainKey));
      await approve(tester);
      await pumpUntil(
        tester,
        () =>
            item()?.run.states.values.any(
              (s) => s.phase == PodDrainPhase.waiting,
            ) ??
            false,
        reason: 'ditahan PDB',
      );
      await pumpReal(tester);
      expect(
        find.textContaining('PodDisruptionBudget web-pdb'),
        findsOneWidget,
      );
      expect(item()!.needsCloseConfirm, isTrue);
      await tester.tap(find.byKey(const Key('kube.drain.cancel')));
      await pumpUntil(tester, () => item()!.run.finished, reason: 'batal');
      await pumpReal(tester);
      expect(item()!.run.phase, DrainPhase.cancelled);
      expect(find.textContaining('tetap di-cordon'), findsOneWidget);
      expect(find.byKey(const Key('kube.drain.uncordon')), findsOneWidget);
      expect(node()['spec']['unschedulable'], isTrue);
      expect(api.object(_pods, 'shop', 'web-1'), isNotNull);
      expect(api.mutations.where((m) => m.method == 'DELETE'), isEmpty);
      await stop(tester);
    });

    testWidgets('Produksi: nama node diketik sekali untuk seluruh drain', (
      tester,
    ) async {
      await start(tester);
      level = ProtectionLevel.production;
      await pumpDetail(tester);
      await tester.tap(find.byKey(drainKey));
      await waitFor(
        tester,
        find.byKey(const Key('kube.drain.plan')),
        'rencana',
      );
      await tester.tap(find.byKey(const Key('kube.drain.emptyDir')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('kube.drain.next')));
      await waitFor(tester, find.byKey(dialog), 'dialog izin');
      await tester.enterText(
        find.byKey(const Key('kube.action.typedName')),
        _node,
      );
      await tester.pump();
      await tester.tap(find.byKey(confirm));
      await waitFor(
        tester,
        find.byKey(const Key('kube.action.dryRunOk')),
        'hasil dry-run',
      );
      await tester.tap(find.byKey(confirm));
      await pumpUntil(
        tester,
        () => item()?.run.finished ?? false,
        reason: 'drain selesai',
      );
      expect(item()!.run.phase, DrainPhase.done, reason: item()!.run.note);
      expect(item()!.danger, isTrue);
      await stop(tester);
    });
  });

  group('render', () {
    Future<void> settleShot(WidgetTester tester, String name) async {
      await tester.pump(const Duration(milliseconds: 400));
      await shoot(tester, name);
    }

    final out = Platform.environment['HEGI_SHOTS_DIR'];
    final skip = out == null ? 'HEGI_SHOTS_DIR tidak diisi' : null;

    for (final (name, dark) in [('gelap', true), ('terang', false)]) {
      testWidgets(
        'rencana, kemajuan, dan hasil drain ($name)',
        skip: skip != null,
        (tester) async {
          await tester.runAsync(loadRealFonts);
          AppTheme.setPaletteFor(dark ? Brightness.dark : Brightness.light);
          addTearDown(() => AppTheme.setPaletteFor(Brightness.dark));
          final theme = dark ? AppTheme.dark : AppTheme.light;
          await start(tester, unmanaged: true);
          api.replyTo = (m) =>
              m.uri.path.endsWith('/web-1/eviction') && !m.dryRun
              ? _pdb429()
              : null;
          await pumpDetail(tester, theme: theme, size: const Size(1100, 760));
          await tester.tap(find.byKey(drainKey));
          await waitFor(
            tester,
            find.byKey(const Key('kube.drain.plan')),
            'rencana',
          );
          await tester.tap(find.byKey(const Key('kube.drain.unmanaged')));
          await tester.pump();
          await settleShot(tester, 'drain-rencana-$name');
          await tester.tap(find.byKey(const Key('kube.drain.emptyDir')));
          await tester.pump();
          await tester.tap(find.byKey(const Key('kube.drain.next')));
          await waitFor(tester, find.byKey(dialog), 'izin');
          await settleShot(tester, 'drain-izin-$name');
          await tester.tap(find.byKey(confirm));
          await waitFor(
            tester,
            find.byKey(const Key('kube.action.dryRunOk')),
            'dry-run',
          );
          await settleShot(tester, 'drain-dryrun-$name');
          await tester.tap(find.byKey(confirm));
          await pumpUntil(
            tester,
            () =>
                item()?.run.states.values.any(
                  (s) => s.phase == PodDrainPhase.waiting,
                ) ??
                false,
            reason: 'ditahan PDB',
          );
          await pumpReal(tester);
          await settleShot(tester, 'drain-kemajuan-$name');
          await tester.tap(find.byKey(const Key('kube.drain.cancel')));
          await pumpUntil(tester, () => item()!.run.finished, reason: 'batal');
          await pumpReal(tester);
          await settleShot(tester, 'drain-hasil-$name');
          await stop(tester);
        },
      );
    }
  });
}
