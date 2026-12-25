// Tombol restart/scale/rollback di panel detail dan dialog scale serta
// rollback, lewat ActionRunner sungguhan ke FakeKubeApi: alasan nonaktif,
// dry-run lalu permintaan nyata, catatan aksi, peringatan HPA, validasi
// masukan, daftar revisi dengan diff template, dan objek yang berubah di
// server sejak dialog dibuka (ditolak, lalu dimuat ulang).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/action_dialog.dart';
import 'package:nexus_term/src/features/kube/resource_detail.dart';
import 'package:nexus_term/src/features/kube/rollback_dialog.dart';
import 'package:nexus_term/src/features/kube/scale_dialog.dart';
import 'package:nexus_term/src/kube/action_log.dart';
import 'package:nexus_term/src/kube/action_runner.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/kube/workload_actions.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';
import '../support/temp_dir.dart';

const _deployments = FakeKubeApi.deployments;
const _replicaSets = FakeKubeApi.replicaSets;
const _pods = FakeKubeApi.pods;
const _configMaps = FakeKubeApi.configMaps;
const _hpas = KubeResourceType(
  group: 'autoscaling',
  version: 'v2',
  kind: 'HorizontalPodAutoscaler',
  plural: 'horizontalpodautoscalers',
  namespaced: true,
  verbs: ['get', 'list', 'watch'],
);

Map<String, dynamic> _template(
  String image, {
  String? hash,
  List<String>? command,
}) => {
  'metadata': {
    'labels': {'app': 'api', 'pod-template-hash': ?hash},
  },
  'spec': {
    'containers': [
      {'name': 'app', 'image': image, 'command': ?command},
    ],
  },
};

Map<String, dynamic> _deployment({bool paused = false}) => {
  'metadata': {
    'name': 'api',
    'namespace': 'shop',
    'uid': 'dep-uid',
    'labels': {'app': 'api'},
    'annotations': {kRevisionAnnotation: '3'},
  },
  'spec': {
    'replicas': 2,
    'paused': ?(paused ? true : null),
    'selector': {
      'matchLabels': {'app': 'api'},
    },
    'template': _template('nginx:1.27'),
  },
  'status': {'replicas': 2, 'readyReplicas': 2},
};

Map<String, dynamic> _rs(String hash, int revision, String image) => {
  'metadata': {
    'name': 'api-$hash',
    'namespace': 'shop',
    'uid': 'rs-$hash',
    'creationTimestamp': '2026-12-2${revision}T10:00:00Z',
    'labels': {'app': 'api', 'pod-template-hash': hash},
    'annotations': {kRevisionAnnotation: '$revision'},
    'ownerReferences': [
      {
        'apiVersion': 'apps/v1',
        'kind': 'Deployment',
        'name': 'api',
        'uid': 'dep-uid',
        'controller': true,
      },
    ],
  },
  'spec': {
    'replicas': revision == 3 ? 2 : 0,
    'selector': {
      'matchLabels': {'app': 'api', 'pod-template-hash': hash},
    },
    'template': _template(image, hash: hash),
  },
};

Map<String, dynamic> _hpa(String target) => {
  'metadata': {'name': '$target-hpa', 'namespace': 'shop'},
  'spec': {
    'scaleTargetRef': {
      'apiVersion': 'apps/v1',
      'kind': 'Deployment',
      'name': target,
    },
    'minReplicas': 2,
    'maxReplicas': 6,
  },
};

void main() {
  late FakeKubeApi api;
  late ClusterSession session;
  late KubeAccess access;
  late ActionRunner runner;
  late Directory dir;
  late String logPath;
  var level = ProtectionLevel.careful;
  late BuildContext ctx;

  setUpAll(useRealHttpForFakeApi);

  Future<void> start(
    WidgetTester tester, {
    void Function(FakeKubeApi api)? seed,
  }) async {
    level = ProtectionLevel.careful;
    await tester.runAsync(() async {
      api = await FakeKubeApi.start();
      api.addObjects(_deployments, [_deployment()]);
      api.addObjects(_replicaSets, [
        _rs('h1', 1, 'nginx:1.23'),
        _rs('h2', 2, 'nginx:1.25'),
        _rs('h3', 3, 'nginx:1.27'),
      ]);
      api.addObjects(_hpas, []);
      seed?.call(api);
      session = fakeSession(api);
      await session.connect();
      dir = await Directory.systemTemp.createTemp('hegi-workload-');
    });
    logPath = '${dir.path}/kube-actions.jsonl';
    access = KubeAccess(
      level: () => level,
      globalReadOnly: () => false,
      routeIdentity: () => session.routeIdentity,
    );
    final log = ActionLog(logPath);
    runner = ActionRunner(
      session,
      access,
      () async => log,
      ui: const DialogActionUi(),
    );
  }

  Future<void> stop(WidgetTester tester) async {
    // Toast hasil sempat hilang dulu.
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpWidget(const SizedBox());
    runner.dispose();
    access.dispose();
    session.dispose();
    await tester.runAsync(() async {
      await api.close();
      deleteTemp(dir, quiet: true);
    });
  }

  Future<void> host(WidgetTester tester, {Widget? child}) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: Builder(
            builder: (c) {
              ctx = c;
              return child ?? const SizedBox();
            },
          ),
        ),
      ),
    );
  }

  Future<void> waitFor(WidgetTester tester, Key key, String reason) =>
      pumpUntil(
        tester,
        () => find.byKey(key).evaluate().isNotEmpty,
        reason: reason,
      );

  Future<void> waitGone(WidgetTester tester, Key key, String reason) =>
      pumpUntil(
        tester,
        () => find.byKey(key).evaluate().isEmpty,
        reason: reason,
      );

  List<FakeMutation> real() => api.mutations.where((m) => !m.dryRun).toList();
  List<FakeMutation> dry() => api.mutations.where((m) => m.dryRun).toList();

  List<Map<String, dynamic>> logLines() => [
    for (final l in File(logPath).readAsLinesSync())
      if (l.trim().isNotEmpty) jsonDecode(l) as Map<String, dynamic>,
  ];

  /// Langkah 1 → dry-run → langkah 2 → terapkan.
  Future<void> confirmBothSteps(WidgetTester tester) async {
    await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
    await tester.tap(find.byKey(const Key('kube.action.confirm')));
    await waitFor(tester, const Key('kube.action.dryRunOk'), 'hasil dry-run');
    await tester.tap(find.byKey(const Key('kube.action.confirm')));
    await waitGone(tester, const Key('kube.action.dialog'), 'diterapkan');
  }

  String tipOf(WidgetTester tester, Key key) => tester
      .widget<Tooltip>(
        find.descendant(of: find.byKey(key), matching: find.byType(Tooltip)),
      )
      .message!;

  Future<void> pumpDetail(
    WidgetTester tester,
    KubeResourceType type,
    Map<String, dynamic> object,
  ) async {
    await host(
      tester,
      child: ResourceDetail(
        session: session,
        type: type,
        object: object,
        onNavigate: (_) {},
        runner: runner,
      ),
    );
    await pumpReal(tester);
  }

  group('tombol di panel detail', () {
    testWidgets('Deployment: Restart, Scale, Rollback', (tester) async {
      await start(tester);
      await pumpDetail(
        tester,
        _deployments,
        api.object(_deployments, 'shop', 'api')!,
      );
      for (final k in ['restart', 'scale', 'rollback']) {
        expect(find.byKey(Key('kube.workload.$k')), findsOneWidget, reason: k);
      }
      expect(find.byIcon(Icons.lock_outline_rounded), findsNothing);
      await stop(tester);
    });

    testWidgets('Pod: Restart nonaktif dengan alasan; tanpa Scale/Rollback', (
      tester,
    ) async {
      await start(
        tester,
        seed: (a) => a.addObjects(_pods, [
          {
            'metadata': {'name': 'api-0', 'namespace': 'shop'},
            'spec': {'containers': <Object>[]},
          },
        ]),
      );
      await pumpDetail(tester, _pods, api.object(_pods, 'shop', 'api-0')!);
      expect(find.byKey(const Key('kube.workload.restart')), findsOneWidget);
      expect(
        tipOf(tester, const Key('kube.workload.restart')),
        contains('Hapus pod'),
      );
      expect(find.byKey(const Key('kube.workload.scale')), findsNothing);
      expect(find.byKey(const Key('kube.workload.rollback')), findsNothing);
      await stop(tester);
    });

    testWidgets('ReplicaSet: Restart nonaktif, Scale ada', (tester) async {
      await start(tester);
      await pumpDetail(
        tester,
        _replicaSets,
        api.object(_replicaSets, 'shop', 'api-h3')!,
      );
      expect(
        tipOf(tester, const Key('kube.workload.restart')),
        contains('Deployment'),
      );
      expect(find.byKey(const Key('kube.workload.scale')), findsOneWidget);
      expect(find.byKey(const Key('kube.workload.rollback')), findsNothing);
      await stop(tester);
    });

    testWidgets('ConfigMap: tidak ada tombol workload', (tester) async {
      await start(
        tester,
        seed: (a) => a.addObjects(_configMaps, [
          {
            'metadata': {'name': 'cfg', 'namespace': 'shop'},
          },
        ]),
      );
      await pumpDetail(
        tester,
        _configMaps,
        api.object(_configMaps, 'shop', 'cfg')!,
      );
      for (final k in ['restart', 'scale', 'rollback']) {
        expect(find.byKey(Key('kube.workload.$k')), findsNothing, reason: k);
      }
      await stop(tester);
    });

    testWidgets('Deployment di-pause: Restart nonaktif, sebut spec.paused', (
      tester,
    ) async {
      await start(tester);
      final o = api.object(_deployments, 'shop', 'api')!
        ..['spec']['paused'] = true;
      await pumpDetail(tester, _deployments, o);
      expect(
        tipOf(tester, const Key('kube.workload.restart')),
        contains('spec.paused'),
      );
      await stop(tester);
    });

    testWidgets('Hanya-baca: semua nonaktif dengan alasan, tetap terlihat', (
      tester,
    ) async {
      await start(tester);
      level = ProtectionLevel.readOnly;
      await pumpDetail(
        tester,
        _deployments,
        api.object(_deployments, 'shop', 'api')!,
      );
      for (final k in ['restart', 'scale', 'rollback']) {
        expect(
          tipOf(tester, Key('kube.workload.$k')),
          contains('Hanya-baca'),
          reason: k,
        );
      }
      await stop(tester);
    });

    testWidgets('RBAC menolak semuanya: tiap tombol aksi Deployment '
        'terlihat, nonaktif, dan menyebut izin yang kurang', (tester) async {
      await start(tester);
      api.accessPolicy = (_) => false;
      await pumpDetail(
        tester,
        _deployments,
        api.object(_deployments, 'shop', 'api')!,
      );
      const keys = [
        Key('kube.workload.restart'),
        Key('kube.workload.scale'),
        Key('kube.workload.rollback'),
        Key('kube.delete'),
      ];
      await pumpUntil(
        tester,
        () => keys.every((k) => tipOf(tester, k).contains('Butuh izin')),
        reason: 'alasan RBAC di semua tombol',
      );
      for (final k in keys) {
        expect(tipOf(tester, k), contains('namespace shop'), reason: '$k');
      }
      expect(api.mutations, isEmpty);
      await stop(tester);
    });

    testWidgets('tanpa izin patch deployments/scale: Scale menyebutnya', (
      tester,
    ) async {
      await start(tester);
      api.accessPolicy = (a) => a['subresource'] != 'scale';
      await pumpDetail(
        tester,
        _deployments,
        api.object(_deployments, 'shop', 'api')!,
      );
      await pumpUntil(
        tester,
        () => tipOf(
          tester,
          const Key('kube.workload.scale'),
        ).contains('deployments/scale'),
        reason: 'alasan RBAC',
      );
      await stop(tester);
    });

    testWidgets('Restart: dry-run lalu nyata, anotasi restartedAt + '
        'uid, tercatat', (tester) async {
      await start(tester);
      final o = api.object(_deployments, 'shop', 'api')!;
      final uid = o['metadata']['uid'];
      await pumpDetail(tester, _deployments, o);
      await tester.tap(find.byKey(const Key('kube.workload.restart')));
      await confirmBothSteps(tester);
      await pumpUntil(tester, () => !runner.busy, reason: 'aksi selesai');
      expect(dry(), hasLength(1));
      expect(real(), hasLength(1));
      final body = jsonDecode(real().single.body) as Map<String, dynamic>;
      expect(body['metadata'], {'uid': uid});
      final at =
          body['spec']['template']['metadata']['annotations'][kRestartedAt]
              as String;
      expect(at, matches(RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$')));
      expect(
        DateTime.parse(at).difference(DateTime.now().toUtc()).abs(),
        lessThan(const Duration(minutes: 1)),
      );
      expect(real().single.contentType, 'application/merge-patch+json');
      final stored = api.object(_deployments, 'shop', 'api')!;
      expect(
        stored['spec']['template']['metadata']['annotations'][kRestartedAt],
        at,
      );
      final log = logLines();
      expect(
        [
          for (final l in log)
            if (l['outcome'] == 'started') l['dryRun'],
        ],
        [true, false],
      );
      expect(log.where((l) => l['outcome'] == 'succeeded'), hasLength(2));
      expect(log.first['detail'], contains('Restart Deployment api'));
      await stop(tester);
    });

    testWidgets('Restart: objek yang hanya berubah resourceVersion-nya '
        '(mis. status rollout) tetap di-restart', (tester) async {
      await start(tester);
      final seen = api.object(_deployments, 'shop', 'api')!;
      final changed = api.object(_deployments, 'shop', 'api')!
        ..['status']['readyReplicas'] = 1;
      api.emit(_deployments, changed);
      await pumpDetail(tester, _deployments, seen);
      await tester.tap(find.byKey(const Key('kube.workload.restart')));
      await confirmBothSteps(tester);
      await pumpUntil(tester, () => !runner.busy, reason: 'aksi selesai');
      expect(real(), hasLength(1));
      expect(
        api.object(
          _deployments,
          'shop',
          'api',
        )!['spec']['template']['metadata']['annotations'],
        contains(kRestartedAt),
      );
      await stop(tester);
    });

    testWidgets('Restart: objek sudah diganti (uid lain, nama sama) → '
        'ditolak sebagai objek diganti, tidak ada yang diubah', (tester) async {
      await start(tester);
      final seen = api.object(_deployments, 'shop', 'api')!;
      api.emit(_deployments, seen, event: 'DELETED');
      api.emit(
        _deployments,
        _deployment()..['metadata']['uid'] = 'dep-uid-baru',
      );
      await pumpDetail(tester, _deployments, seen);
      await tester.tap(find.byKey(const Key('kube.workload.restart')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.action.result'), 'ditolak');
      expect(find.textContaining('sudah diganti'), findsWidgets);
      expect(dry().single.body, contains('"uid":"dep-uid"'));
      expect(real(), isEmpty);
      expect(
        api.object(
          _deployments,
          'shop',
          'api',
        )!['spec']['template']['metadata'],
        isNot(contains('annotations')),
      );
      await tester.tap(find.byKey(const Key('kube.action.resultClose')));
      await tester.pumpAndSettle();
      await stop(tester);
    });
  });

  group('dialog scale', () {
    Future<bool?> open(WidgetTester tester) async {
      await host(tester);
      bool? done;
      unawaited(
        openScaleDialog(
          ctx,
          runner: runner,
          session: session,
          type: _deployments,
          object: api.object(_deployments, 'shop', 'api')!,
        ).then((v) => done = v),
      );
      await waitFor(tester, const Key('kube.scale.dialog'), 'dialog scale');
      await pumpReal(tester);
      return done;
    }

    FilledButton submit(WidgetTester tester) =>
        tester.widget<FilledButton>(find.byKey(const Key('kube.scale.submit')));

    Future<void> enter(WidgetTester tester, String v) async {
      await tester.enterText(find.byKey(const Key('kube.scale.input')), v);
      await tester.pump();
    }

    testWidgets('tingkat dinaikkan ke Hanya-baca selagi dialog terbuka: '
        'Scale nonaktif dengan alasan, kembali aktif saat diturunkan', (
      tester,
    ) async {
      await start(tester);
      await open(tester);
      await enter(tester, '3');
      expect(submit(tester).onPressed, isNotNull);
      level = ProtectionLevel.readOnly;
      access.refresh();
      await tester.pump();
      expect(submit(tester).onPressed, isNull);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('kube.scale.submit.status')))
            .data,
        startsWith('Tidak bisa dijalankan: '),
      );
      level = ProtectionLevel.careful;
      access.refresh();
      await tester.pump();
      expect(submit(tester).onPressed, isNotNull);
      await tester.tap(find.byKey(const Key('kube.scale.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('isi awal jumlah sekarang; sama → tombol nonaktif; tidak sah '
        '→ ditolak dengan pesan', (tester) async {
      await start(tester);
      await open(tester);
      final field = tester.widget<TextField>(
        find.byKey(const Key('kube.scale.input')),
      );
      expect(field.controller!.text, '2');
      expect(submit(tester).onPressed, isNull);
      expect(
        find.textContaining('Sama dengan jumlah sekarang'),
        findsOneWidget,
      );
      for (final bad in ['-1', 'tiga', '1.5', '']) {
        await enter(tester, bad);
        expect(submit(tester).onPressed, isNull, reason: bad);
        expect(
          find.byKey(const Key('kube.scale.problem')),
          findsOneWidget,
          reason: bad,
        );
      }
      await enter(tester, '3');
      expect(submit(tester).onPressed, isNotNull);
      expect(find.byKey(const Key('kube.scale.problem')), findsNothing);
      // Tombol + dan −.
      await tester.tap(find.byKey(const Key('kube.scale.plus')));
      await tester.pump();
      expect(field.controller!.text, '4');
      await tester.tap(find.byKey(const Key('kube.scale.minus')));
      await tester.tap(find.byKey(const Key('kube.scale.minus')));
      await tester.pump();
      expect(field.controller!.text, '2');
      await tester.tap(find.byKey(const Key('kube.scale.cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kube.scale.dialog')), findsNothing);
      expect(api.mutations, isEmpty);
      await stop(tester);
    });

    testWidgets('scale ke 3: subresource scale, dry-run lalu nyata, JSON '
        'patch test uid + replika yang dilihat, tercatat; dialog tertutup', (
      tester,
    ) async {
      await start(tester);
      await open(tester);
      await enter(tester, '3');
      await tester.tap(find.byKey(const Key('kube.scale.submit')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      // Pengubah biasa: tanpa konfirmasi tegas.
      expect(find.textContaining('Scale Deployment api ke 3'), findsWidgets);
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.action.dryRunOk'), 'dry-run');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitGone(tester, const Key('kube.scale.dialog'), 'tertutup');
      expect(dry().single.uri.path, endsWith('/deployments/api/scale'));
      final m = real().single;
      expect(m.uri.path, endsWith('/deployments/api/scale'));
      expect(m.contentType, 'application/json-patch+json');
      expect(jsonDecode(m.body), [
        {'op': 'test', 'path': '/metadata/uid', 'value': 'dep-uid'},
        {'op': 'test', 'path': '/spec/replicas', 'value': 2},
        {'op': 'add', 'path': '/spec/replicas', 'value': 3},
      ]);
      expect(api.object(_deployments, 'shop', 'api')!['spec']['replicas'], 3);
      final log = logLines();
      expect(log.where((l) => l['outcome'] == 'succeeded'), hasLength(2));
      expect(log.first['detail'], contains('replika 2 → 3'));
      await stop(tester);
    });

    testWidgets('scale ke 0: peringatan, dan konfirmasinya tegas '
        '(destruktif)', (tester) async {
      await start(tester);
      await open(tester);
      await enter(tester, '0');
      expect(find.byKey(const Key('kube.scale.zero')), findsOneWidget);
      await tester.tap(find.byKey(const Key('kube.scale.submit')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      final msg = decideAccess(
        ProtectionLevel.careful,
        KubeAction.destructive,
        globalReadOnly: false,
      );
      expect(msg, isA<NeedsClick>());
      expect(find.text((msg as NeedsClick).message), findsOneWidget);
      await tester.tap(find.byKey(const Key('kube.action.cancel')));
      await tester.pumpAndSettle();
      expect(api.mutations, isEmpty);
      // Dialog scale tetap terbuka.
      expect(find.byKey(const Key('kube.scale.dialog')), findsOneWidget);
      await tester.tap(find.byKey(const Key('kube.scale.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('scale ke 0 di Produksi: ketik nama', (tester) async {
      await start(tester);
      level = ProtectionLevel.production;
      await open(tester);
      await enter(tester, '0');
      await tester.tap(find.byKey(const Key('kube.scale.submit')));
      await waitFor(tester, const Key('kube.action.typedName'), 'ketik nama');
      await tester.tap(find.byKey(const Key('kube.action.cancel')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('kube.scale.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('HPA menunjuk Deployment ini → peringatan', (tester) async {
      await start(
        tester,
        seed: (a) => a.addObjects(_hpas, [_hpa('api'), _hpa('web')]),
      );
      await open(tester);
      await waitFor(tester, const Key('kube.scale.hpa'), 'peringatan HPA');
      expect(find.textContaining('api-hpa'), findsWidgets);
      expect(find.textContaining('web-hpa'), findsNothing);
      // Ikut ke dialog konfirmasi.
      await enter(tester, '5');
      await tester.tap(find.byKey(const Key('kube.scale.submit')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      expect(
        find.descendant(
          of: find.byKey(const Key('kube.action.dialog')),
          matching: find.textContaining('api-hpa'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('kube.action.cancel')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('kube.scale.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('selama HPA diperiksa, tombol Scale nonaktif', (tester) async {
      await start(tester);
      api.override(
        '/apis/autoscaling/v2/namespaces/shop/horizontalpodautoscalers',
        const <String, dynamic>{},
        stall: true,
      );
      await open(tester);
      await enter(tester, '5');
      expect(find.text('Memeriksa HPA…'), findsOneWidget);
      expect(submit(tester).onPressed, isNull);
      await tester.tap(find.byKey(const Key('kube.scale.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('scale ke 0 dengan HPA: HPA berhenti, workload tetap mati', (
      tester,
    ) async {
      await start(tester, seed: (a) => a.addObjects(_hpas, [_hpa('api')]));
      await open(tester);
      await waitFor(tester, const Key('kube.scale.hpa'), 'peringatan HPA');
      await enter(tester, '0');
      expect(
        find.textContaining('berhenti bekerja selama replika 0'),
        findsOneWidget,
      );
      expect(find.textContaining('akan mengubahnya lagi'), findsNothing);
      await tester.tap(find.byKey(const Key('kube.scale.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('tanpa HPA: tidak ada peringatan', (tester) async {
      await start(tester, seed: (a) => a.addObjects(_hpas, [_hpa('web')]));
      await open(tester);
      await pumpReal(tester, 20);
      expect(find.byKey(const Key('kube.scale.hpa')), findsNothing);
      expect(find.byKey(const Key('kube.scale.hpaUnknown')), findsNothing);
      await tester.tap(find.byKey(const Key('kube.scale.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('daftar HPA ditolak RBAC → "tidak bisa memeriksa HPA"', (
      tester,
    ) async {
      await start(tester);
      api.forbiddenLists.add('horizontalpodautoscalers');
      await open(tester);
      await waitFor(tester, const Key('kube.scale.hpaUnknown'), 'HPA ditolak');
      expect(find.textContaining('Tidak bisa memeriksa HPA'), findsOneWidget);
      await tester.tap(find.byKey(const Key('kube.scale.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('Deployment diganti objek baru bernama sama → pitanya '
        'menyebut diganti, bukan berubah', (tester) async {
      await start(tester);
      await open(tester);
      final old = api.object(_deployments, 'shop', 'api')!;
      api.emit(_deployments, old, event: 'DELETED');
      api.emit(
        _deployments,
        old
          ..['metadata']['uid'] = 'uid-baru'
          ..['spec']['replicas'] = 5,
      );
      await enter(tester, '3');
      await tester.tap(find.byKey(const Key('kube.scale.submit')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.scale.conflict'), 'konflik');
      expect(
        find.textContaining('diganti objek baru bernama sama'),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('kube.scale.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('409 dengan jumlah replika yang tetap: pitanya tidak menuduh '
        'replika berubah', (tester) async {
      await start(tester);
      await open(tester);
      await enter(tester, '3');
      api.rejectNextMutation(409, 'Conflict', 'the object has been modified');
      await tester.tap(find.byKey(const Key('kube.scale.submit')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.scale.conflict'), 'konflik');
      expect(find.textContaining('berubah di server sejak dilihat'), findsOne);
      expect(find.textContaining('Jumlah replika Deployment'), findsNothing);
      await tester.tap(find.byKey(const Key('kube.scale.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('hasil scale tidak pasti: pita "Hasilnya tidak pasti", bukan '
        'konflik, dan tombolnya tidak mengajak mengulang', (tester) async {
      await start(tester);
      await open(tester);
      await enter(tester, '3');
      await tester.tap(find.byKey(const Key('kube.scale.submit')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.action.dryRunOk'), 'dry-run');
      api.dropNextMutationAfterBody = true;
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.action.result'), 'tidak pasti');
      await tester.tap(find.byKey(const Key('kube.action.resultClose')));
      await waitFor(tester, const Key('kube.scale.uncertain'), 'tidak pasti');
      expect(find.byKey(const Key('kube.scale.conflict')), findsNothing);
      expect(find.textContaining('Hasilnya tidak pasti'), findsOneWidget);
      expect(find.text('Scale lagi…'), findsNothing);
      await tester.tap(find.byKey(const Key('kube.scale.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('hanya status yang berubah sejak dialog dibuka '
        '(resourceVersion lain): scale tetap diterapkan', (tester) async {
      await start(tester);
      await open(tester);
      final rv = api.object(
        _deployments,
        'shop',
        'api',
      )!['metadata']['resourceVersion'];
      // Controller memperbarui status rollout selagi dialog terbuka.
      api.emit(
        _deployments,
        api.object(_deployments, 'shop', 'api')!
          ..['status'] = {'replicas': 2, 'readyReplicas': 1},
      );
      expect(
        api.object(_deployments, 'shop', 'api')!['metadata']['resourceVersion'],
        isNot(rv),
      );
      await enter(tester, '3');
      await tester.tap(find.byKey(const Key('kube.scale.submit')));
      await confirmBothSteps(tester);
      await waitGone(tester, const Key('kube.scale.dialog'), 'tertutup');
      expect(api.object(_deployments, 'shop', 'api')!['spec']['replicas'], 3);
      await stop(tester);
    });

    testWidgets('dari 0: Scale tanpa spec.replicas (seperti API server), '
        'scale ke 2 tetap diterapkan', (tester) async {
      await start(
        tester,
        seed: (a) => a.addObjects(_deployments, [
          _deployment()..['spec']['replicas'] = 0,
        ]),
      );
      await open(tester);
      await enter(tester, '2');
      await tester.tap(find.byKey(const Key('kube.scale.submit')));
      await confirmBothSteps(tester);
      await waitGone(tester, const Key('kube.scale.dialog'), 'tertutup');
      expect(jsonDecode(real().single.body)[1], {
        'op': 'test',
        'path': '/spec',
        'value': <String, dynamic>{},
      });
      expect(api.object(_deployments, 'shop', 'api')!['spec']['replicas'], 2);
      await stop(tester);
    });

    testWidgets('422 pesan umum tetapi replika tidak berubah → galat biasa, '
        'tanpa pita konflik', (tester) async {
      await start(tester);
      await open(tester);
      api.rejectNextMutation(
        422,
        'Invalid',
        'the server rejected our request due to an error in our request',
        details: const {},
      );
      await enter(tester, '3');
      await tester.tap(find.byKey(const Key('kube.scale.submit')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.action.result'), 'ditolak');
      await tester.tap(find.byKey(const Key('kube.action.resultClose')));
      await pumpReal(tester, 20);
      expect(find.byKey(const Key('kube.scale.conflict')), findsNothing);
      expect(find.byKey(const Key('kube.scale.dialog')), findsOneWidget);
      expect(real(), isEmpty);
      await tester.tap(find.byKey(const Key('kube.scale.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('replika berubah sejak dialog dibuka (mis. HPA) → 422 pesan '
        'umum, dipastikan lewat GET, jumlah sekarang dimuat ulang, scale bisa '
        'diulang', (tester) async {
      await start(tester);
      await open(tester);
      // Orang lain men-scale ke 4 selagi dialog terbuka.
      final other = api.object(_deployments, 'shop', 'api')!
        ..['spec']['replicas'] = 4;
      api.emit(_deployments, other);
      await enter(tester, '3');
      await tester.tap(find.byKey(const Key('kube.scale.submit')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      // Satu penjelasan saja: pita konflik, tanpa dialog hasil umum dulu.
      await waitFor(tester, const Key('kube.scale.conflict'), 'konflik');
      expect(find.byKey(const Key('kube.action.result')), findsNothing);
      expect(real(), isEmpty);
      expect(dry().single.contentType, 'application/json-patch+json');
      expect(find.byKey(const Key('kube.scale.dialog')), findsOneWidget);
      expect(find.textContaining('berubah sejak dilihat'), findsOneWidget);
      expect(find.textContaining('sekarang 4'), findsWidgets);
      expect(api.object(_deployments, 'shop', 'api')!['spec']['replicas'], 4);
      // Ulangi dengan versi terbaru: berhasil.
      await tester.tap(find.byKey(const Key('kube.scale.submit')));
      await confirmBothSteps(tester);
      await waitGone(tester, const Key('kube.scale.dialog'), 'tertutup');
      expect(api.object(_deployments, 'shop', 'api')!['spec']['replicas'], 3);
      await stop(tester);
    });
  });

  group('dialog rollback', () {
    Future<void> open(WidgetTester tester) async {
      await host(tester);
      unawaited(
        openRollbackDialog(
          ctx,
          runner: runner,
          session: session,
          type: _deployments,
          object: api.object(_deployments, 'shop', 'api')!,
        ),
      );
      await waitFor(tester, const Key('kube.rollback.dialog'), 'dialog');
      await waitFor(tester, const Key('kube.rollback.rev.1'), 'revisi');
    }

    FilledButton submit(WidgetTester tester) => tester.widget<FilledButton>(
      find.byKey(const Key('kube.rollback.submit')),
    );

    testWidgets('tingkat dinaikkan ke Hanya-baca selagi dialog terbuka: '
        'Rollback nonaktif dengan alasan', (tester) async {
      await start(tester);
      await open(tester);
      await tester.tap(find.byKey(const Key('kube.rollback.rev.1')));
      await tester.pump();
      expect(submit(tester).onPressed, isNotNull);
      level = ProtectionLevel.readOnly;
      access.refresh();
      await tester.pump();
      expect(submit(tester).onPressed, isNull);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('kube.rollback.submit.status')))
            .data,
        startsWith('Tidak bisa dijalankan: '),
      );
      await tester.tap(find.byKey(const Key('kube.rollback.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('revisi dari ReplicaSet milik Deployment, terbaru dulu, '
        'aktif ditandai dan tidak bisa dipilih', (tester) async {
      await start(
        tester,
        seed: (a) => a.addObjects(_replicaSets, [
          // Label sama, tetapi milik objek lain.
          {
            ..._rs('h9', 9, 'nginx:9'),
            'metadata': {
              ...(_rs('h9', 9, 'nginx:9')['metadata'] as Map),
              'ownerReferences': [
                {'kind': 'Deployment', 'name': 'api', 'uid': 'uid-lain'},
              ],
            },
          },
        ]),
      );
      await open(tester);
      expect(find.byKey(const Key('kube.rollback.rev.9')), findsNothing);
      final ys = [
        for (final n in [3, 2, 1])
          tester.getTopLeft(find.byKey(Key('kube.rollback.rev.$n'))).dy,
      ];
      expect(ys[0] < ys[1] && ys[1] < ys[2], isTrue, reason: '$ys');
      expect(
        find.descendant(
          of: find.byKey(const Key('kube.rollback.rev.3')),
          matching: find.byKey(const Key('kube.rollback.current')),
        ),
        findsOneWidget,
      );
      expect(submit(tester).onPressed, isNull);
      await tester.tap(find.byKey(const Key('kube.rollback.rev.3')));
      await tester.pump();
      expect(submit(tester).onPressed, isNull);
      expect(find.byKey(const Key('kube.rollback.diff')), findsNothing);
      await tester.tap(find.byKey(const Key('kube.rollback.cancel')));
      await tester.pumpAndSettle();
      expect(api.mutations, isEmpty);
      await stop(tester);
    });

    testWidgets('pilih revisi 2: diff template tampil; rollback lewat '
        'dry-run (tegas) lalu JSON patch test + replace', (tester) async {
      await start(tester);
      await open(tester);
      await tester.tap(find.byKey(const Key('kube.rollback.rev.2')));
      await tester.pump();
      expect(find.byKey(const Key('kube.rollback.diff')), findsOneWidget);
      final diffText = [
        for (final e
            in find
                .descendant(
                  of: find.byKey(const Key('kube.rollback.diff')),
                  matching: find.byType(RichText),
                )
                .evaluate())
          (e.widget as RichText).text.toPlainText(),
      ].join('\n');
      expect(diffText, contains('nginx:1.25'));
      expect(diffText, contains('nginx:1.27'));
      expect(diffText, isNot(contains('pod-template-hash')));
      await tester.tap(find.byKey(const Key('kube.rollback.submit')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      final strict = decideAccess(
        ProtectionLevel.careful,
        KubeAction.destructive,
        globalReadOnly: false,
      ) as NeedsClick;
      expect(find.text(strict.message), findsOneWidget);
      expect(find.byKey(const Key('kube.action.diff')), findsOneWidget);
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.action.dryRunOk'), 'dry-run');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitGone(tester, const Key('kube.rollback.dialog'), 'tertutup');
      final m = real().single;
      expect(m.contentType, 'application/json-patch+json');
      expect(m.uri.path, endsWith('/deployments/api'));
      final ops = jsonDecode(m.body) as List;
      expect(ops.take(3), [
        {'op': 'test', 'path': '/metadata/uid', 'value': 'dep-uid'},
        {
          'op': 'test',
          'path': '/metadata/annotations/deployment.kubernetes.io~1revision',
          'value': '3',
        },
        {
          'op': 'test',
          'path': '/spec/template',
          'value': _template('nginx:1.27'),
        },
      ]);
      expect(ops[3]['op'], 'replace');
      expect(ops[3]['path'], '/spec/template');
      expect(ops[3]['value'], _template('nginx:1.25'));
      expect(
        api.object(_deployments, 'shop', 'api')!['spec']['template'],
        _template('nginx:1.25'),
      );
      final log = logLines();
      expect(
        [
          for (final l in log)
            if (l['outcome'] == 'started') l['dryRun'],
        ],
        [true, false],
      );
      expect(log.first['detail'], contains('ke revisi 2'));
      await stop(tester);
    });

    testWidgets('template berisi & < > (API server menulisnya \\u0026 dst.): '
        'rollback tetap diterapkan', (tester) async {
      await start(tester);
      const command = ['sh', '-c', 'migrate && serve <in >out'];
      api.emit(
        _deployments,
        api.object(_deployments, 'shop', 'api')!
          ..['spec']['template'] = _template('nginx:1.27', command: command),
      );
      await open(tester);
      await tester.tap(find.byKey(const Key('kube.rollback.rev.2')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('kube.rollback.submit')));
      await confirmBothSteps(tester);
      await waitGone(tester, const Key('kube.rollback.dialog'), 'tertutup');
      expect(find.byKey(const Key('kube.action.result')), findsNothing);
      expect(
        api.object(_deployments, 'shop', 'api')!['spec']['template'],
        _template('nginx:1.25'),
      );
      await stop(tester);
    });

    testWidgets('template diubah orang lain tanpa revisi baru → ditolak, '
        'pita konflik, tidak ada yang diterapkan', (
      tester,
    ) async {
      await start(tester);
      await open(tester);
      api.emit(
        _deployments,
        api.object(_deployments, 'shop', 'api')!
          ..['spec']['template'] = _template('nginx:1.28'),
      );
      await tester.tap(find.byKey(const Key('kube.rollback.rev.2')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('kube.rollback.submit')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.rollback.conflict'), 'konflik');
      expect(find.byKey(const Key('kube.action.result')), findsNothing);
      expect(find.textContaining('template pod-nya lain'), findsOneWidget);
      expect(real(), isEmpty);
      expect(
        api.object(_deployments, 'shop', 'api')!['spec']['template'],
        _template('nginx:1.28'),
      );
      await tester.tap(find.byKey(const Key('kube.rollback.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('hanya jumlah replika yang berubah sejak dialog dibuka '
        '(mis. oleh HPA): rollback tetap diterapkan', (tester) async {
      await start(tester);
      await open(tester);
      api.emit(
        _deployments,
        api.object(_deployments, 'shop', 'api')!..['spec']['replicas'] = 5,
      );
      await tester.tap(find.byKey(const Key('kube.rollback.rev.2')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('kube.rollback.submit')));
      await confirmBothSteps(tester);
      await waitGone(tester, const Key('kube.rollback.dialog'), 'tertutup');
      expect(
        api.object(_deployments, 'shop', 'api')!['spec']['template'],
        _template('nginx:1.25'),
      );
      await stop(tester);
    });

    testWidgets('hanya status dan anotasi lain yang berubah sejak dialog '
        'dibuka: rollback tetap diterapkan', (tester) async {
      await start(tester);
      await open(tester);
      api.emit(
        _deployments,
        api.object(_deployments, 'shop', 'api')!
          ..['metadata']['annotations']['orang-lain'] = 'ubah'
          ..['status'] = {'replicas': 2, 'readyReplicas': 1},
      );
      await tester.tap(find.byKey(const Key('kube.rollback.rev.2')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('kube.rollback.submit')));
      await confirmBothSteps(tester);
      await waitGone(tester, const Key('kube.rollback.dialog'), 'tertutup');
      expect(
        api.object(_deployments, 'shop', 'api')!['spec']['template'],
        _template('nginx:1.25'),
      );
      await stop(tester);
    });

    testWidgets('Deployment diganti objek baru bernama sama (uid lain) → '
        'ditolak, pita konflik, tidak ada yang diterapkan', (tester) async {
      await start(tester);
      await open(tester);
      final old = api.object(_deployments, 'shop', 'api')!;
      api.emit(_deployments, old, event: 'DELETED');
      api.emit(_deployments, old..['metadata']['uid'] = 'uid-baru');
      await tester.tap(find.byKey(const Key('kube.rollback.rev.2')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('kube.rollback.submit')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.rollback.conflict'), 'konflik');
      expect(find.byKey(const Key('kube.action.result')), findsNothing);
      expect(find.textContaining('diganti objek baru'), findsOneWidget);
      expect(real(), isEmpty);
      expect(
        api.object(_deployments, 'shop', 'api')!['spec']['template'],
        _template('nginx:1.27'),
      );
      await tester.tap(find.byKey(const Key('kube.rollback.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('revisi berubah sejak dialog dibuka → 422 pesan umum '
        '(seperti API server), dipastikan lewat GET revisi dan template, '
        'daftar revisi dimuat ulang', (tester) async {
      await start(tester);
      await open(tester);
      // Rollout lain selagi dialog terbuka: revisi 4 jadi aktif.
      api.emit(_replicaSets, _rs('h4', 4, 'nginx:1.28'));
      final other = api.object(_deployments, 'shop', 'api')!
        ..['metadata']['annotations'][kRevisionAnnotation] = '4'
        ..['spec']['template'] = _template('nginx:1.28');
      api.emit(_deployments, other);
      await tester.tap(find.byKey(const Key('kube.rollback.rev.1')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('kube.rollback.submit')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.rollback.conflict'), 'konflik');
      expect(find.byKey(const Key('kube.action.result')), findsNothing);
      expect(find.textContaining('berubah sejak dilihat'), findsOneWidget);
      expect(dry().single.uri.path, endsWith('/deployments/api'));
      expect(real(), isEmpty);
      await waitFor(tester, const Key('kube.rollback.rev.4'), 'revisi baru');
      expect(
        find.descendant(
          of: find.byKey(const Key('kube.rollback.rev.4')),
          matching: find.byKey(const Key('kube.rollback.current')),
        ),
        findsOneWidget,
      );
      // Pilihan tetap revisi 1; diff kini dari template terbaru.
      final diffText = [
        for (final e
            in find
                .descendant(
                  of: find.byKey(const Key('kube.rollback.diff')),
                  matching: find.byType(RichText),
                )
                .evaluate())
          (e.widget as RichText).text.toPlainText(),
      ].join('\n');
      expect(diffText, contains('nginx:1.28'));
      expect(diffText, contains('nginx:1.23'));
      // Ulangi: berhasil terhadap versi terbaru.
      await tester.tap(find.byKey(const Key('kube.rollback.submit')));
      await confirmBothSteps(tester);
      await waitGone(tester, const Key('kube.rollback.dialog'), 'tertutup');
      expect(
        api.object(_deployments, 'shop', 'api')!['spec']['template'],
        _template('nginx:1.23'),
      );
      await stop(tester);
    });

    testWidgets('409 dari server juga dianggap objek berubah; pitanya tidak '
        'menuduh revisi bila GET ulang tidak menunjukkannya', (tester) async {
      await start(tester);
      await open(tester);
      await tester.tap(find.byKey(const Key('kube.rollback.rev.2')));
      await tester.pump();
      api.rejectNextMutation(409, 'Conflict', 'the object has been modified');
      await tester.tap(find.byKey(const Key('kube.rollback.submit')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.rollback.conflict'), 'konflik');
      expect(find.byKey(const Key('kube.action.result')), findsNothing);
      expect(find.textContaining('berubah di server sejak dilihat'), findsOne);
      expect(find.textContaining('template pod-nya lain'), findsNothing);
      await tester.tap(find.byKey(const Key('kube.rollback.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('422 pesan umum tetapi Deployment tidak berubah → galat '
        'biasa: tanpa pita konflik, daftar tidak dimuat ulang', (tester) async {
      await start(tester);
      await open(tester);
      await tester.tap(find.byKey(const Key('kube.rollback.rev.2')));
      await tester.pump();
      final lists = api.requestCount(
        '/apis/apps/v1/namespaces/shop/replicasets',
      );
      api.rejectNextMutation(
        422,
        'Invalid',
        'the server rejected our request due to an error in our request',
        details: const {},
      );
      await tester.tap(find.byKey(const Key('kube.rollback.submit')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.action.result'), 'ditolak');
      await tester.tap(find.byKey(const Key('kube.action.resultClose')));
      await pumpReal(tester, 20);
      expect(find.byKey(const Key('kube.rollback.conflict')), findsNothing);
      expect(find.byKey(const Key('kube.rollback.dialog')), findsOneWidget);
      expect(
        api.requestCount('/apis/apps/v1/namespaces/shop/replicasets'),
        lists,
      );
      // Pilihan tetap; bisa dicoba lagi.
      expect(find.byKey(const Key('kube.rollback.diff')), findsOneWidget);
      expect(real(), isEmpty);
      await tester.tap(find.byKey(const Key('kube.rollback.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('Deployment di-pause: tidak bisa di-rollback, alasannya '
        'tampil', (tester) async {
      await start(tester);
      final d = api.object(_deployments, 'shop', 'api')!
        ..['spec']['paused'] = true;
      api.emit(_deployments, d);
      await open(tester);
      await tester.tap(find.byKey(const Key('kube.rollback.rev.1')));
      await tester.pump();
      expect(find.byKey(const Key('kube.rollback.paused')), findsOneWidget);
      expect(submit(tester).onPressed, isNull);
      await tester.tap(find.byKey(const Key('kube.rollback.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });

    testWidgets('daftar ReplicaSet ditolak → pesan, tanpa tombol aktif', (
      tester,
    ) async {
      await start(tester);
      api.forbiddenLists.add('replicasets');
      await host(tester);
      unawaited(
        openRollbackDialog(
          ctx,
          runner: runner,
          session: session,
          type: _deployments,
          object: api.object(_deployments, 'shop', 'api')!,
        ),
      );
      await waitFor(tester, const Key('kube.rollback.problem'), 'masalah');
      expect(find.textContaining('ReplicaSet'), findsWidgets);
      expect(submit(tester).onPressed, isNull);
      await tester.tap(find.byKey(const Key('kube.rollback.cancel')));
      await tester.pumpAndSettle();
      await stop(tester);
    });
  });
}
