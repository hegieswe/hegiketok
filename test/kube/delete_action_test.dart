// Hapus objek (spec 4, 7.2, 7.3): spec murni (prasyarat uid dan
// resourceVersion, propagasi Background, selalu destruktif), keterangan
// akibat (pod yang dibuat ulang pemiliknya, isi namespace, data PV/PVC),
// tombol hanya untuk tipe yang mendukung `delete`, dan alur lewat
// ActionRunner sungguhan ke FakeKubeApi: dry-run di body, objek yang sudah
// diganti ditolak 409 dan tidak terhapus, finalizer → "sedang dihapus"
// tanpa tombol paksa, Ctrl+D hanya membuka dialog, dan Enter tidak pernah
// mengonfirmasi.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/action_dialog.dart';
import 'package:nexus_term/src/features/kube/cluster_view.dart';
import 'package:nexus_term/src/features/kube/resource_detail.dart';
import 'package:nexus_term/src/features/kube/resource_table.dart';
import 'package:nexus_term/src/kube/action_log.dart';
import 'package:nexus_term/src/kube/action_runner.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/delete_action.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';
import '../support/temp_dir.dart';

const _pods = FakeKubeApi.pods;
const _namespaces = FakeKubeApi.namespaces;
const _configMaps = FakeKubeApi.configMaps;
const _deployments = FakeKubeApi.deployments;
const _replicaSets = FakeKubeApi.replicaSets;

const _rw = ['create', 'delete', 'get', 'list', 'patch', 'update', 'watch'];

const _pvs = KubeResourceType(
  group: '',
  version: 'v1',
  kind: 'PersistentVolume',
  plural: 'persistentvolumes',
  namespaced: false,
  verbs: _rw,
);
const _pvcs = KubeResourceType(
  group: '',
  version: 'v1',
  kind: 'PersistentVolumeClaim',
  plural: 'persistentvolumeclaims',
  namespaced: true,
  verbs: _rw,
);

/// Tipe tanpa verb `delete` di discovery (mis. agregat metrik).
const _readOnlyType = KubeResourceType(
  group: 'metrics.k8s.io',
  version: 'v1beta1',
  kind: 'PodMetrics',
  plural: 'pods',
  namespaced: true,
  verbs: ['get', 'list'],
);

Map<String, dynamic> _owner(
  String kind,
  String name, {
  bool controller = true,
}) => {
  'apiVersion': kind == 'Job' ? 'batch/v1' : 'apps/v1',
  'kind': kind,
  'name': name,
  'uid': 'owner-$name',
  'controller': controller,
};

Map<String, dynamic> _pod(
  String name, {
  String ns = 'shop',
  List<Map<String, dynamic>> owners = const [],
  List<String>? finalizers,
  String uid = '',
  String rv = '7',
}) => {
  'metadata': {
    'name': name,
    'namespace': ns,
    if (uid.isNotEmpty) 'uid': uid,
    'resourceVersion': rv,
    if (owners.isNotEmpty) 'ownerReferences': owners,
    'finalizers': ?finalizers,
  },
  'spec': {
    'nodeName': 'node-1',
    'containers': [
      {'name': 'app', 'image': 'nginx:1.27'},
    ],
  },
  'status': {'phase': 'Running'},
};

Map<String, dynamic> _pv(String name, String policy, {String? claim}) => {
  'metadata': {'name': name, 'uid': 'pv-$name', 'resourceVersion': '3'},
  'spec': {
    'persistentVolumeReclaimPolicy': policy,
    if (claim != null) 'claimRef': {'namespace': 'shop', 'name': claim},
  },
  'status': {'phase': claim == null ? 'Available' : 'Bound'},
};

Map<String, dynamic> _pvc(String name, {String? volume}) => {
  'metadata': {
    'name': name,
    'namespace': 'shop',
    'uid': 'pvc-$name',
    'resourceVersion': '4',
  },
  'spec': {'volumeName': ?volume},
  'status': {'phase': volume == null ? 'Pending' : 'Bound'},
};

void main() {
  group('deleteSpec (murni)', () {
    test('destruktif, verb delete, prasyarat uid dan resourceVersion, '
        'propagasi Background', () {
      final o = _pod('api-0', uid: 'u-1', rv: '41');
      final spec = deleteSpec(_pods, o);
      expect(spec.action, KubeAction.destructive);
      expect(spec.verb, 'delete');
      expect((spec.namespace, spec.name), ('shop', 'api-0'));
      expect(spec.title, 'Hapus Pod api-0');
      expect(spec.logNote, contains('Background'));
      final r = spec.build();
      expect(
        (r.method, r.verb, r.namespace, r.name),
        ('DELETE', 'delete', 'shop', 'api-0'),
      );
      expect(r.body, {
        'apiVersion': 'v1',
        'kind': 'DeleteOptions',
        'propagationPolicy': 'Background',
        'preconditions': {'uid': 'u-1', 'resourceVersion': '41'},
      });
    });

    test('keterangan akibat ikut di details; selalu menyebut penolakan '
        'objek yang sudah berganti', () {
      final spec = deleteSpec(
        _pods,
        _pod('api-0', uid: 'u', rv: '1'),
        consequences: const ['akibat satu'],
      );
      expect(spec.details.first, 'akibat satu');
      expect(spec.details.join(' '), contains('diganti atau berubah'));
    });

    test('tanpa uid atau resourceVersion: permintaan tidak bisa dibuat', () {
      final noUid = deleteSpec(_pods, _pod('api-0', rv: '1'));
      expect(noUid.build, throwsArgumentError);
      final noRv = deleteSpec(
        _pods,
        _pod('api-0', uid: 'u')..['metadata'].remove('resourceVersion'),
      );
      expect(noRv.build, throwsArgumentError);
    });

    test('Namespace: target tingkat cluster, nama = nama namespace', () {
      final spec = deleteSpec(_namespaces, {
        'metadata': {'name': 'shop', 'uid': 'ns-1', 'resourceVersion': '9'},
      });
      expect(spec.namespace, isNull);
      expect(spec.name, 'shop');
      final r = spec.build();
      expect(
        mutationTarget(r.verb, r.type, namespace: r.namespace, name: r.name),
        'delete /v1/namespaces/ /shop',
      );
      expect(spec.summary, contains('seluruh isinya'));
    });

    test('deleteOffered mengikuti verb discovery', () {
      expect(deleteOffered(_pods), isTrue);
      expect(deleteOffered(_namespaces), isTrue);
      expect(deleteOffered(_readOnlyType), isFalse);
      expect(
        deleteOffered(
          const KubeResourceType(
            group: '',
            version: 'v1',
            kind: 'Pod',
            plural: 'pods',
            namespaced: true,
          ),
        ),
        isFalse,
        reason: 'tanpa daftar verb = tidak diketahui, tidak ditawarkan',
      );
    });
  });

  group('deleteConsequences', () {
    test('pod milik ReplicaSet/StatefulSet/DaemonSet/Job → dibuat ulang', () {
      for (final (kind, name) in [
        ('ReplicaSet', 'api-7d9f'),
        ('StatefulSet', 'db'),
        ('DaemonSet', 'agent'),
        ('Job', 'migrate'),
      ]) {
        final c = deleteConsequences(
          _pods,
          _pod('x', owners: [_owner(kind, name)]),
        );
        expect(
          c.join(' '),
          contains('akan dibuat ulang oleh $kind $name'),
          reason: kind,
        );
      }
    });

    test('pod tanpa pemilik pengendali: tidak dibuat ulang', () {
      for (final o in [
        _pod('x'),
        _pod('x', owners: [_owner('ReplicaSet', 'r', controller: false)]),
      ]) {
        final c = deleteConsequences(_pods, o).join(' ');
        expect(c, isNot(contains('akan dibuat ulang')));
        expect(c, contains('tidak dibuat ulang'));
      }
    });

    test('ReplicaSet milik Deployment → dibuat ulang; workload: pod ikut '
        'dihapus', () {
      final rs = {
        'metadata': {
          'name': 'api-7d9f',
          'namespace': 'shop',
          'ownerReferences': [_owner('Deployment', 'api')],
        },
      };
      final c = deleteConsequences(_replicaSets, rs).join(' ');
      expect(c, contains('akan dibuat ulang oleh Deployment api'));
      final d = deleteConsequences(_deployments, {
        'metadata': {'name': 'api', 'namespace': 'shop'},
      }).join(' ');
      expect(d, contains('ikut dihapus'));
    });

    test('Namespace: semua isinya ikut terhapus', () {
      final c = deleteConsequences(_namespaces, {
        'metadata': {'name': 'shop'},
      }).join(' ');
      expect(c, contains('Semua isi namespace shop ikut terhapus'));
    });

    test('PV: menyebut reclaimPolicy', () {
      expect(
        deleteConsequences(_pvs, _pv('pv-1', 'Delete')).join(' '),
        contains('reclaimPolicy Delete'),
      );
      final retain = deleteConsequences(
        _pvs,
        _pv('pv-1', 'Retain', claim: 'data'),
      ).join(' ');
      expect(retain, contains('reclaimPolicy Retain'));
      expect(retain, contains('shop/data'));
    });

    test('PVC: reclaimPolicy PV terikat bila diketahui, umum bila tidak', () {
      final pvc = _pvc('data', volume: 'pv-1');
      expect(
        deleteConsequences(
          _pvcs,
          pvc,
          boundVolume: _pv('pv-1', 'Delete', claim: 'data'),
        ).join(' '),
        allOf(contains('pv-1'), contains('reclaimPolicy Delete')),
      );
      expect(
        deleteConsequences(
          _pvcs,
          pvc,
          boundVolume: _pv('pv-1', 'Retain', claim: 'data'),
        ).join(' '),
        contains('reclaimPolicy Retain'),
      );
      final unknown = deleteConsequences(_pvcs, pvc).join(' ');
      expect(unknown, contains('pv-1'));
      expect(unknown, contains('tergantung reclaimPolicy'));
      expect(
        deleteConsequences(_pvcs, _pvc('baru')).join(' '),
        contains('belum terikat'),
      );
    });
  });

  group('deletingOf', () {
    test('tanpa deletionTimestamp → null', () {
      expect(deletingOf(_pod('x')), isNull);
    });

    test('finalizer yang ditunggu, dan teksnya tanpa hapus paksa', () {
      final o = _pod('x', finalizers: ['hegi.test/tahan', 'b/c'])
        ..['metadata']['deletionTimestamp'] = '2026-12-24T10:00:00Z';
      final d = deletingOf(o)!;
      expect(d.finalizers, ['hegi.test/tahan', 'b/c']);
      final text = deletingText(_pods, d);
      expect(text, contains('sedang dihapus'));
      expect(text, contains('hegi.test/tahan'));
      expect(text.toLowerCase(), isNot(contains('paksa')));
      expect(deleteRefusal(o), isNotNull);
    });
  });

  // ------------------------------------------------------------------ UI

  late FakeKubeApi api;
  late ClusterSession session;
  late KubeAccess access;
  late ActionRunner runner;
  late Directory dir;
  var level = ProtectionLevel.careful;
  final refreshed = <Map<String, dynamic>?>[];

  setUpAll(useRealHttpForFakeApi);

  Future<void> start(
    WidgetTester tester, {
    void Function(FakeKubeApi api)? seed,
  }) async {
    level = ProtectionLevel.careful;
    refreshed.clear();
    await tester.runAsync(() async {
      api = await FakeKubeApi.start();
      api.addObjects(_pods, [
        _pod('api-0', owners: [_owner('ReplicaSet', 'api-7d9f')]),
      ]);
      seed?.call(api);
      session = fakeSession(api);
      await session.connect();
      dir = await Directory.systemTemp.createTemp('hegi-delete-');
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
  }

  Future<void> stop(WidgetTester tester) async {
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

  Future<void> pumpDetail(
    WidgetTester tester,
    KubeResourceType type,
    Map<String, dynamic> object, {
    bool deleted = false,
  }) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: ResourceDetail(
            session: session,
            type: type,
            object: object,
            onNavigate: (_) {},
            runner: runner,
            deleted: deleted,
            onRefreshed: refreshed.add,
          ),
        ),
      ),
    );
    await pumpReal(tester);
  }

  Future<void> waitFor(WidgetTester tester, Finder f, String reason) =>
      pumpUntil(tester, () => f.evaluate().isNotEmpty, reason: reason);

  List<FakeMutation> real() => api.mutations.where((m) => !m.dryRun).toList();
  List<FakeMutation> dry() => api.mutations.where((m) => m.dryRun).toList();

  String tipOf(WidgetTester tester, Key key) => tester
      .widget<Tooltip>(
        find.descendant(of: find.byKey(key), matching: find.byType(Tooltip)),
      )
      .message!;

  const deleteKey = Key('kube.delete');
  const dialog = Key('kube.action.dialog');
  const confirm = Key('kube.action.confirm');

  Future<void> confirmBoth(WidgetTester tester) async {
    await waitFor(tester, find.byKey(dialog), 'dialog izin');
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
      reason: 'diterapkan',
    );
  }

  group('tombol Hapus', () {
    testWidgets('tipe dengan verb delete punya tombol; tanpa → tidak ada', (
      tester,
    ) async {
      await start(tester);
      await pumpDetail(tester, _pods, api.object(_pods, 'shop', 'api-0')!);
      expect(find.byKey(deleteKey), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(deleteKey),
          matching: find.byIcon(Icons.lock_outline_rounded),
        ),
        findsNothing,
      );
      await pumpDetail(tester, _readOnlyType, {
        'metadata': {'name': 'api-0', 'namespace': 'shop'},
      });
      expect(find.byKey(deleteKey), findsNothing);
      await stop(tester);
    });

    testWidgets('Hanya-baca: terlihat, nonaktif dengan alasan', (tester) async {
      await start(tester);
      level = ProtectionLevel.readOnly;
      await pumpDetail(tester, _pods, api.object(_pods, 'shop', 'api-0')!);
      expect(tipOf(tester, deleteKey), contains('Hanya-baca'));
      await stop(tester);
    });

    testWidgets('objek yang sudah dihapus: band "sudah dihapus", tombol '
        'nonaktif', (tester) async {
      await start(tester);
      await pumpDetail(
        tester,
        _pods,
        api.object(_pods, 'shop', 'api-0')!,
        deleted: true,
      );
      expect(find.textContaining('sudah dihapus dari cluster'), findsWidgets);
      expect(tipOf(tester, deleteKey), contains('sudah dihapus'));
      await stop(tester);
    });
  });

  group('alur hapus', () {
    testWidgets('Hati-hati: akibat tampil, dry-run di body, lalu terhapus '
        'dengan prasyarat uid dan resourceVersion', (tester) async {
      await start(tester);
      final seen = api.object(_pods, 'shop', 'api-0')!;
      await pumpDetail(tester, _pods, seen);
      await tester.tap(find.byKey(deleteKey));
      await waitFor(tester, find.byKey(dialog), 'dialog');
      expect(
        find.textContaining('akan dibuat ulang oleh ReplicaSet api-7d9f'),
        findsOneWidget,
      );
      expect(find.text('Hapus Pod api-0'), findsOneWidget); // tombol merah
      await confirmBoth(tester);
      await pumpUntil(
        tester,
        () => api.object(_pods, 'shop', 'api-0') == null,
        reason: 'pod terhapus',
      );
      expect(dry(), hasLength(1));
      expect((dry().single.json as Map)['dryRun'], ['All']);
      expect(real().single.method, 'DELETE');
      expect(real().single.json, {
        'apiVersion': 'v1',
        'kind': 'DeleteOptions',
        'propagationPolicy': 'Background',
        'preconditions': {
          'uid': seen['metadata']['uid'],
          'resourceVersion': seen['metadata']['resourceVersion'],
        },
      });
      await waitFor(tester, find.textContaining('sudah dihapus'), 'toast');
      // Toast "selesai" runner tidak muncul lebih dulu.
      expect(find.textContaining(': selesai.'), findsNothing);
      expect(refreshed, [null]);
      await stop(tester);
    });

    testWidgets('Enter di dialog pertama tidak mengirim apa pun (Hati-hati '
        'dan Produksi)', (tester) async {
      await start(tester);
      await pumpDetail(tester, _pods, api.object(_pods, 'shop', 'api-0')!);
      await tester.tap(find.byKey(deleteKey));
      await waitFor(tester, find.byKey(dialog), 'dialog');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await pumpReal(tester);
      expect(api.mutations, isEmpty);
      // Enter = Batal (fokus awal di sana): dialog tertutup tanpa kiriman.
      expect(find.byKey(dialog), findsNothing);

      level = ProtectionLevel.production;
      await tester.tap(find.byKey(deleteKey));
      await waitFor(tester, find.byKey(dialog), 'dialog Produksi');
      await tester.enterText(
        find.byKey(const Key('kube.action.typedName')),
        'api-0',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await pumpReal(tester);
      expect(api.mutations, isEmpty);
      expect(find.byKey(dialog), findsOneWidget);
      await tester.tap(find.byKey(const Key('kube.action.cancel')));
      await pumpReal(tester);
      await stop(tester);
    });

    testWidgets('pod diganti objek baru bernama sama: 409, tidak terhapus, '
        'pesan "diganti", lalu dimuat ulang', (tester) async {
      await start(tester);
      final seen = api.object(_pods, 'shop', 'api-0')!;
      await pumpDetail(tester, _pods, seen);
      // Dihapus lalu dibuat ulang (uid baru) setelah panel dimuat.
      api.emit(_pods, seen, event: 'DELETED');
      api.emit(
        _pods,
        _pod('api-0', owners: [_owner('ReplicaSet', 'api-7d9f')])
          ..['metadata'].remove('resourceVersion'),
      );
      final fresh = api.object(_pods, 'shop', 'api-0')!;
      expect(fresh['metadata']['uid'], isNot(seen['metadata']['uid']));

      await tester.tap(find.byKey(deleteKey));
      await waitFor(tester, find.byKey(dialog), 'dialog');
      await tester.tap(find.byKey(confirm));
      // Satu pemberitahuan sesudah dibaca ulang, tanpa dialog hasil dulu.
      await waitFor(tester, find.textContaining('tidak dihapus'), 'toast');
      expect(find.byKey(const Key('kube.action.result')), findsNothing);
      expect(find.textContaining('diganti'), findsWidgets);
      expect(real(), isEmpty);
      expect(
        api.object(_pods, 'shop', 'api-0')!['metadata']['uid'],
        fresh['metadata']['uid'],
      );
      expect(refreshed.single!['metadata']['uid'], fresh['metadata']['uid']);
      await stop(tester);
    });

    testWidgets('finalizer: tetap ada sebagai "sedang dihapus" dengan '
        'finalizer yang ditunggu, tanpa tombol paksa', (tester) async {
      await start(
        tester,
        seed: (a) => a.addObjects(_configMaps, [
          {
            'metadata': {
              'name': 'cfg',
              'namespace': 'shop',
              'finalizers': ['hegi.test/tahan'],
            },
          },
        ]),
      );
      await pumpDetail(
        tester,
        _configMaps,
        api.object(_configMaps, 'shop', 'cfg')!,
      );
      await tester.tap(find.byKey(deleteKey));
      await confirmBoth(tester);
      await waitFor(tester, find.textContaining('sedang dihapus'), 'toast');
      final after = api.object(_configMaps, 'shop', 'cfg')!;
      expect(after['metadata']['deletionTimestamp'], isNotNull);
      expect(refreshed.single!['metadata']['deletionTimestamp'], isNotNull);

      await pumpDetail(tester, _configMaps, after);
      final band = find.byKey(const Key('kube.detail.deleting'));
      expect(band, findsOneWidget);
      expect(
        find.descendant(
          of: band,
          matching: find.textContaining('hegi.test/tahan'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('paksa'), findsNothing);
      expect(tipOf(tester, deleteKey), contains('sedang dihapus'));
      await stop(tester);
    });

    testWidgets('pod dengan masa tenggang: "sedang dihapus, menunggu '
        'container-nya berhenti", lalu hilang', (tester) async {
      await start(tester);
      api.gracefulPods = true;
      await pumpDetail(tester, _pods, api.object(_pods, 'shop', 'api-0')!);
      await tester.tap(find.byKey(deleteKey));
      await confirmBoth(tester);
      await waitFor(
        tester,
        find.textContaining('menunggu container-nya berhenti'),
        'toast',
      );
      final after = api.object(_pods, 'shop', 'api-0')!;
      expect(after['metadata']['deletionTimestamp'], isNotNull);
      expect(after['metadata']['deletionGracePeriodSeconds'], 30);
      // Dry-run tidak menandai apa-apa: hanya yang nyata.
      expect(dry(), hasLength(1));
      await pumpDetail(tester, _pods, after);
      expect(find.byKey(const Key('kube.detail.deleting')), findsOneWidget);
      expect(find.textContaining('masa tenggang 30 detik'), findsWidgets);
      expect(tipOf(tester, deleteKey), contains('sedang dihapus'));
      api.finishDeletion('shop', 'api-0');
      expect(api.object(_pods, 'shop', 'api-0'), isNull);
      await stop(tester);
    });

    testWidgets('Namespace di Produksi: isi ikut terhapus, yang diketik '
        'nama namespace', (tester) async {
      await start(
        tester,
        seed: (a) => a.addObjects(_namespaces, [namespaceObj('shop')]),
      );
      level = ProtectionLevel.production;
      await pumpDetail(
        tester,
        _namespaces,
        api.object(_namespaces, null, 'shop')!,
      );
      await tester.tap(find.byKey(deleteKey));
      await waitFor(tester, find.byKey(dialog), 'dialog');
      expect(
        find.textContaining('Semua isi namespace shop ikut terhapus'),
        findsOneWidget,
      );
      expect(find.textContaining('Ketik nama Namespace'), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('kube.action.typedName')),
        'shop',
      );
      await tester.pump();
      await tester.tap(find.byKey(confirm));
      await waitFor(
        tester,
        find.byKey(const Key('kube.action.dryRunOk')),
        'dry-run',
      );
      expect(dry().single.uri.path, '/api/v1/namespaces/shop');
      await tester.tap(find.byKey(const Key('kube.action.cancel')));
      await pumpReal(tester);
      expect(real(), isEmpty);
      expect(api.object(_namespaces, null, 'shop'), isNotNull);
      await stop(tester);
    });

    testWidgets('PVC: dialog menyebut reclaimPolicy PV yang terikat', (
      tester,
    ) async {
      await start(
        tester,
        seed: (a) {
          a.addObjects(_pvs, [_pv('pv-1', 'Delete', claim: 'data')]);
          a.addObjects(_pvcs, [_pvc('data', volume: 'pv-1')]);
        },
      );
      await pumpDetail(tester, _pvcs, api.object(_pvcs, 'shop', 'data')!);
      await tester.tap(find.byKey(deleteKey));
      await waitFor(tester, find.byKey(dialog), 'dialog');
      expect(find.textContaining('reclaimPolicy Delete'), findsOneWidget);
      await tester.tap(find.byKey(const Key('kube.action.cancel')));
      await pumpReal(tester);
      expect(api.mutations, isEmpty);
      await stop(tester);
    });
  });

  group('Ctrl+D di tabel', () {
    testWidgets('hanya baris terpilih; tidak saat kolom teks berfokus; '
        '"d" saja tidak', (tester) async {
      final deletes = <String>[];
      String? selected;
      final items = [
        {
          'metadata': {'name': 'api-0', 'namespace': 'shop'},
        },
        {
          'metadata': {'name': 'api-1', 'namespace': 'shop'},
        },
      ];
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => Column(
                children: [
                  const TextField(key: Key('lain')),
                  Expanded(
                    child: ResourceTable(
                      type: _pods,
                      items: items,
                      query: '',
                      selectedKey: selected,
                      onHighlight: (k) => setState(() => selected = k),
                      onSelect: (o) => setState(() => selected = objectKey(o)),
                      onDelete: (o) => deletes.add(objectKey(o)),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('api-1'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
      await tester.pump();
      expect(deletes, isEmpty);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(deletes, ['shop/api-1']);
      await tester.tap(find.byKey(const Key('lain')));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(deletes, ['shop/api-1']);
    });

    testWidgets('tab cluster: Ctrl+D membuka dialog untuk baris terpilih; '
        'setelah terhapus panel detail menampilkan "sudah dihapus"', (
      tester,
    ) async {
      await start(tester);
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: ClusterView(
              session: session,
              settings: session.settings,
              runner: runner,
            ),
          ),
        ),
      );
      await waitFor(tester, find.text('api-0'), 'baris pod');
      await tester.tap(find.text('api-0'));
      await tester.pump();
      // Tanpa panel: Ctrl+D pada baris terpilih hanya membuka dialog.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await waitFor(tester, find.byKey(dialog), 'dialog dari Ctrl+D');
      expect(find.text('Hapus Pod api-0'), findsOneWidget);
      expect(api.mutations, isEmpty);
      await tester.tap(find.byKey(const Key('kube.action.cancel')));
      await pumpReal(tester);
      expect(api.mutations, isEmpty);

      // Buka panel, hapus dari tombolnya: panel tetap, berband "sudah
      // dihapus".
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await waitFor(tester, find.byKey(deleteKey), 'panel detail');
      await tester.tap(find.byKey(deleteKey));
      await confirmBoth(tester);
      await waitFor(
        tester,
        find.textContaining('Objek ini sudah dihapus dari cluster'),
        'band sudah dihapus',
      );
      expect(api.object(_pods, 'shop', 'api-0'), isNull);
      await stop(tester);
    });
  });
}
