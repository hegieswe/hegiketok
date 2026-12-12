// Tes integrasi klien Kubernetes terhadap API server SUNGGUHAN: lab k3d lokal
// `hegilab` (./testlab/lab.sh k8s-up). Dilewati bila lab mati. Hanya membaca,
// kecuali satu pod uji bernama unik yang selalu dihapus lagi.
//
// Pemilihan server dijaga oleh ../support/kube_lab.dart.
//
// Batas waktu di atas jumlah semua penantian di satu tes: _until (30 dtk)
// dan awaitCalmLab (3 menit).
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_yaml.dart';
import 'package:nexus_term/src/kube/overview.dart';
import 'package:nexus_term/src/kube/relations.dart';
import 'package:nexus_term/src/kube/resource_catalog.dart';
import 'package:nexus_term/src/kube/resource_columns.dart';
import 'package:nexus_term/src/kube/resource_store.dart';
import 'package:yaml/yaml.dart';

import '../support/kube_lab.dart';

/// Nilai contoh di seed/10-shop.yaml (bukan rahasia sungguhan).
const _secretValues = ['shop_app', 'lab-only-not-a-real-password'];

Future<void> _connect(ClusterSession s) async {
  await s.connect();
  expect(s.failure?.full, isNull);
  expect(s.connected, isTrue);
}

/// Tunggu [cond] atas isi [store].
Future<void> _until(
  ResourceStore store,
  bool Function() cond,
  String what, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > timeout) {
      fail('Menunggu $what: habis waktu (${store.failure?.full})');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

KubeResourceType _type(ClusterSession s, String group, String plural) =>
    s.discovery!.byPlural(group, plural)!;

/// Objek seperti yang diterima panel detail (apiVersion/kind dilengkapi).
Map<String, dynamic> _shown(KubeResourceType t, Map<String, dynamic> o) =>
    displayObject(o, apiVersion: t.apiVersion, kind: t.kind);

Future<List<Map<String, dynamic>>> _list(
  ClusterSession s,
  KubeResourceType t, {
  String? namespace,
}) async => [
  await for (final p in s.client!.listPages(t, namespace: namespace))
    ...p.items,
];

Future<Map<String, dynamic>> _get(
  ClusterSession s,
  KubeResourceType t,
  String namespace,
  String name,
) async =>
    _shown(t, await s.client!.getJson(t.path(namespace: namespace, name: name)));

RelationGroup _group(List<RelationGroup> groups, String title) {
  final g = groups.singleWhere((g) => g.title == title);
  expect(g.failure?.full, isNull, reason: title);
  return g;
}

void _measured(String what, Stopwatch sw) {
  // ignore: avoid_print
  print('[lab] $what: ${sw.elapsedMilliseconds} ms');
}

Future<void> main() async {
  final skip = await kubeLabSkipReason();
  final bastionSkip = skip ?? await kubeLabBastionSkipReason();

  group('lab, admin', () {
    setUpAll(expectLabReady);

    test('connect: versi, discovery dengan CRD lab, namespace', () async {
      final s = labSession();
      final sw = Stopwatch()..start();
      await _connect(s);
      _measured('connect langsung', sw);
      expect(s.version!.major, 1);
      expect(s.version!.minor, greaterThan(20));
      expect(
        s.namespaces,
        containsAll(['shop', 'team-a', 'team-b', 'batch', 'load']),
      );
      expect(s.namespacesFromFallback, isFalse);
      expect(s.discovery!.unavailable, isEmpty);
      expect(s.discovery!.isOpenShift, isFalse);

      final crd = _type(s, 'lab.hegiketok.dev', 'backups');
      final custom = buildNavigation(
        s.discovery!,
      ).singleWhere((n) => n.title == 'Custom Resources');
      expect(custom.entries.map((e) => e.type), contains(crd));
      final backups = await _list(s, crd);
      expect(backups.map(nameOf), containsAll(['nightly-db', 'weekly-files']));
    });

    test('setiap tipe di navigasi bisa dibaca; kolom, status, dan YAML-nya '
        'utuh', () async {
      final s = labSession();
      await _connect(s);
      final types = {
        for (final section in buildNavigation(s.discovery!))
          for (final e in section.entries) e.type,
      };
      expect(types.length, greaterThan(25));
      for (final t in types) {
        for (final o in (await _list(s, t)).take(40)) {
          final columns = columnsFor(t);
          for (final c in columns) {
            c.cell(o);
          }
          expect(
            t.plural == 'events' || columns.first.cell(o) == nameOf(o),
            isTrue,
            reason: '$t',
          );
          statusOf(t, o);
          final shown = _shown(t, o);
          // Bukan expect(): pesan gagalnya akan mencetak isi objek.
          final back = jsonDecode(jsonEncode(loadYaml(toYaml(shown))));
          if (!_sameJson(back, jsonDecode(jsonEncode(shown)))) {
            fail('YAML $t ${nameOf(o)} tidak terbaca kembali sama.');
          }
        }
      }
    });

    test('Pods shop: status tiap masalah yang disengaja', () async {
      final s = labSession();
      await _connect(s);
      final pods = _type(s, '', 'pods');
      final store = s.store(pods, {'shop'});
      // Nama ReplicaSet tidak tetap; kenali dari label app.
      List<Map<String, dynamic>> of(String app) => [
        for (final o in store.items)
          if ((o['metadata'] as Map)['labels']?['app'] == app) o,
      ];
      Set<String> status(String app) => {
        for (final o in of(app)) statusOf(pods, o).text,
      };
      await _until(store, () => store.complete, 'LIST shop');
      expect(store.items.map(namespaceOf).toSet(), {'shop'});
      expect(of('api'), hasLength(greaterThanOrEqualTo(3)));
      expect(status('api'), {'Running'});
      expect(status('web'), {'Running'});
      // Sesaat setelah dicoba ulang, statusnya sempat Running/Error.
      await _until(
        store,
        () => setEquals(status('crasher'), {'CrashLoopBackOff'}),
        'crasher CrashLoopBackOff',
      );
      await _until(
        store,
        () => setEquals(status('hungry'), {'OOMKilled'}),
        'hungry OOMKilled',
      );
      await _until(
        store,
        () =>
            of('worker').isNotEmpty &&
            const {'ImagePullBackOff', 'ErrImagePull'}
                .containsAll(status('worker')),
        'worker gagal menarik image',
      );
      expect(status('pending'), {'Pending'});
      expect(restartsOf(of('crasher').single), greaterThan(0));
    });

    test('load: 500 pod lengkap dalam < 3 dtk', () async {
      final s = labSession();
      await _connect(s);
      final pods = _type(s, '', 'pods');
      final sw = Stopwatch()..start();
      final store = s.store(pods, {'load'});
      var first = 0;
      store.addListener(() {
        if (first == 0 && store.items.isNotEmpty) first = sw.elapsedMilliseconds;
      });
      await _until(store, () => store.complete, 'LIST load');
      sw.stop();
      _measured('500 pod load', sw);
      expect(store.items, hasLength(500));
      expect(sw.elapsed, lessThan(const Duration(seconds: 3)));
      expect({for (final o in store.items) statusOf(pods, o).text}, {
        'Running',
      });

      // Halaman kecil: token `continue` sungguhan, tanpa hilang/ganda.
      final names = <String>[];
      var pages = 0;
      await for (final p in s.client!.listPages(
        pods,
        namespace: 'load',
        limit: 120,
      )) {
        pages++;
        names.addAll(p.items.map(nameOf));
      }
      expect(pages, 5);
      expect(names.toSet(), hasLength(500));
      expect(names, hasLength(500));
    });

    test('watch menangkap pod baru, perubahan, dan penghapusannya', () async {
      if (await _kubectlMissing()) {
        markTestSkipped('kubectl tidak terpasang.');
        return;
      }
      final s = labSession();
      await _connect(s);
      final store = s.store(_type(s, '', 'pods'), {'team-a'});
      await _until(store, () => store.live, 'watch terbuka');

      final name = newLabProbeName();
      // Didaftarkan sebelum membuat: terhapus juga bila tes gagal.
      addTearDown(() => deleteLabProbes(name));
      await labKubectl([
        'run',
        name,
        '-n',
        labProbeNamespace,
        '--labels=$labProbeLabel',
        '--image=registry.k8s.io/pause:3.9',
        '--restart=Never',
      ]);
      final sw = Stopwatch()..start();
      await _until(store, () => store.find('team-a', name) != null, 'ADDED');
      _measured('pod terlihat setelah kubectl selesai', sw);
      await _until(
        store,
        () =>
            statusOf(store.type, store.find('team-a', name)!).text == 'Running',
        'MODIFIED → Running',
      );
      await deleteLabProbes(name);
      await _until(store, () => store.find('team-a', name) == null, 'DELETED');
      expect(store.live, isTrue, reason: 'semuanya lewat satu watch');
      expect(store.failure, isNull);
    });

    test('kesehatan: node, pod bermasalah, peringatan, pemakaian', () async {
      await awaitCalmLab({'crasher', 'hungry'});
      final s = labSession();
      await _connect(s);
      final h = await computeHealth(s);
      for (final part in <OverviewSection>[h.nodes, h.pods, h.events, h.usage]) {
        expect(part.failure?.full, isNull);
      }
      expect((h.nodesReady, h.nodesTotal), (3, 3));
      expect(h.nodes.problems, isEmpty);
      expect(h.nodes.allocatable.keys.toSet(), h.nodes.names);
      for (final app in ['crasher', 'hungry', 'worker', 'pending']) {
        final p = h.problemPods.where((o) => nameOf(o).startsWith('$app-'));
        expect(p, isNotEmpty, reason: app);
        expect(podProblemDetail(p.first), isNotEmpty, reason: app);
      }
      expect(
        h.problemPods.map(nameOf),
        everyElement(isNot(startsWith('api-'))),
      );
      expect(h.pods.scanned, greaterThan(500));
      expect(h.pods.partial, isFalse);
      expect(h.warningEvents.map((e) => e['reason']), contains('BackOff'));
      expect(
        eventObjectRef(h.warningEvents.first, s.discovery!),
        isNotNull,
      );

      expect(h.usage.installed, isTrue);
      expect(h.nodeUsage!.keys.toSet(), h.nodes.names);
      h.nodeUsage!.forEach((node, u) {
        final max = h.nodes.allocatable[node]!;
        expect(u.cpuMilli, greaterThan(0));
        expect(u.memBytes, inExclusiveRange(0, max.memBytes));
      });

      final teamA = await computeHealth(s, namespaces: {'team-a'});
      // Pod uji tes lab lain boleh sedang dibuat atau dihapus di sini.
      expect(
        teamA.problemPods
            .map(nameOf)
            .where((n) => !n.startsWith(labProbePrefix)),
        isEmpty,
      );
      expect(teamA.nodesTotal, 3);
    });

    test('relasi: Deployment → ReplicaSet → Pod dan kembali', () async {
      final s = labSession();
      await _connect(s);
      final d = s.discovery!;
      final c = s.client!;
      final web = await _get(s, _type(s, 'apps', 'deployments'), 'shop', 'web');
      final groups = await childGroups(c, d, web);
      final rs = _group(groups, 'ReplicaSet').refs;
      final pods = _group(groups, 'Pod').refs;
      expect(rs.map((r) => r.name), everyElement(startsWith('web-')));
      expect(pods, hasLength(2));
      expect(pods.map((p) => p.status!.text).toSet(), {'Running'});

      // Dari Pod ke atas lewat ownerReferences.
      final pod = await _get(s, pods.first.type, 'shop', pods.first.name);
      expect(unresolvedOwnersOf(pod, d), isEmpty);
      final up = ownersOf(pod, d).single;
      expect(rs.map((r) => (r.name, r.uid)), contains((up.name, up.uid)));
      final top = ownersOf(await _get(s, up.type, 'shop', up.name), d).single;
      expect((top.type.kind, top.name), ('Deployment', 'web'));
      expect(top.uid, (web['metadata'] as Map)['uid']);
      final own = await childGroups(c, d, await _get(s, up.type, 'shop', up.name));
      expect(_group(own, 'Pod').refs.toSet(), pods.toSet());
    });

    test('relasi: Service → Pod, Ingress → Service, CronJob → Job → Pod, '
        'StatefulSet & DaemonSet → Pod', () async {
      final s = labSession();
      await _connect(s);
      final d = s.discovery!;
      Future<List<RelationGroup>> of(String g, String p, String ns, String n) =>
          _get(s, _type(s, g, p), ns, n).then((o) => childGroups(s.client!, d, o));

      final svc = _group(await of('', 'services', 'shop', 'web'), 'Pod').refs;
      expect(svc, hasLength(2));
      expect(svc.map((r) => r.name), everyElement(startsWith('web-')));
      final ing = await of('networking.k8s.io', 'ingresses', 'shop', 'web');
      expect(_group(ing, 'Service').refs.single.name, 'web');

      final jobs = _group(await of('batch', 'cronjobs', 'batch', 'tick'), 'Job');
      expect(jobs.refs, isNotEmpty);
      expect(jobs.refs.map((r) => r.name), everyElement(startsWith('tick-')));
      // Yang terlama bisa dibersihkan selagi tes berjalan, dan yang baru
      // dibuat mungkin belum punya pod: pakai yang terakhir selesai.
      final newest = jobs.refs
          .where((r) => r.status!.text == 'Complete')
          .map((r) => r.name)
          .reduce((a, b) => a.compareTo(b) > 0 ? a : b);
      final job = _group(await of('batch', 'jobs', 'batch', newest), 'Pod');
      expect(job.refs, isNotEmpty);
      expect(job.refs.map((r) => r.name), everyElement(startsWith(newest)));

      final db = _group(await of('apps', 'statefulsets', 'batch', 'db'), 'Pod');
      expect(db.refs.map((r) => r.name), ['db-0', 'db-1']);
      final agents = await of('apps', 'daemonsets', 'batch', 'node-agent');
      expect(_group(agents, 'Pod').refs, hasLength(3));
    });

    test('event pod crasher lewat involvedObject.uid', () async {
      final s = labSession();
      await _connect(s);
      final pod = (await _list(s, _type(s, '', 'pods'), namespace: 'shop'))
          .singleWhere((o) => nameOf(o).startsWith('crasher-'));
      final uid = (pod['metadata'] as Map)['uid'];
      final store = ResourceStore(
        s.client!,
        _type(s, '', 'events'),
        namespaces: {'shop'},
        fieldSelector: 'involvedObject.uid=$uid',
      );
      addTearDown(store.dispose);
      await store.start();
      expect(store.failure?.full, isNull);
      expect(store.items, isNotEmpty);
      for (final e in store.items) {
        expect((e['involvedObject'] as Map)['uid'], uid);
        expect(eventLastTime(e), isNotNull);
      }
      final backOff = store.items.firstWhere((e) => e['reason'] == 'BackOff');
      expect(backOff['type'], 'Warning');
      expect(eventMessage(backOff), contains('crasher'));
      expect(eventCount(backOff), greaterThan(1));
      final ref = eventObjectRef(backOff, s.discovery!)!;
      expect((ref.type.kind, ref.name, ref.uid), ('Pod', nameOf(pod), uid));
      await _until(store, () => store.live, 'watch event terbuka');
    });

    test('Secret: nilainya tidak ada di tampilan maupun YAML', () async {
      final s = labSession();
      await _connect(s);
      final t = _type(s, '', 'secrets');
      final raw = await s.client!.getJson(
        t.path(namespace: 'shop', name: 'db-credentials'),
      );
      final encoded = [
        for (final v in _secretValues) base64.encode(utf8.encode(v)),
      ];
      // `kubectl apply` juga menaruhnya di anotasi last-applied.
      final source = jsonEncode(raw);
      expect(source.contains(encoded.first), isTrue);
      expect(source.contains(_secretValues.last), isTrue);

      final shown = _shown(t, raw);
      final yaml = toYaml(shown);
      for (final v in [..._secretValues, ...encoded]) {
        expect(yaml.contains(v), isFalse);
        expect(jsonEncode(shown).contains(v), isFalse);
        for (final c in columnsFor(t)) {
          expect(c.cell(raw).contains(v), isFalse);
        }
      }
      expect(shown['data'], {
        'username': kMaskedValue,
        'password': kMaskedValue,
      });
    });
  }, skip: skip);

  group('lab, akun terbatas di team-a', () {
    setUpAll(expectLabReady);

    test('namespace jatuh ke milik konteks; deployments team-b ditolak dengan '
        'alasan', () async {
      final s = labSession(labLimitedConfig);
      await _connect(s);
      expect(s.namespacesFromFallback, isTrue);
      expect(s.namespaces, ['team-a']);

      final pods = s.store(_type(s, '', 'pods'), {'team-a'});
      await _until(pods, () => pods.live, 'pod team-a');
      expect(pods.items.map(nameOf), contains('sample'));

      final deployments = _type(s, 'apps', 'deployments');
      final denied = s.store(deployments, {'team-b'});
      await _until(denied, () => denied.failure != null, 'penolakan');
      final f = denied.failure!;
      expect(f.kind, KubeFailureKind.forbidden);
      expect(
        f.message,
        allOf(contains('list'), contains('deployments'), contains('team-b')),
      );

      // Namespace lain tetap terpantau walau satu ditolak.
      final both = s.store(_type(s, '', 'pods'), {'team-a', 'team-b'});
      await _until(both, () => both.failures.isNotEmpty, 'galat per namespace');
      await _until(both, () => both.items.isNotEmpty, 'isi team-a');
      expect(both.failures.keys, ['team-b']);

      final c = s.client!;
      expect(await c.can('list', deployments, namespace: 'team-a'), isTrue);
      expect(await c.can('list', deployments, namespace: 'team-b'), isFalse);
      expect(await c.can('list', deployments), isFalse);
      expect(
        await c.can('list', _type(s, '', 'secrets'), namespace: 'team-a'),
        isFalse,
      );
    });

    test('kesehatan: tiap kartu yang ditolak membawa alasannya sendiri',
        () async {
      final s = labSession(labLimitedConfig);
      await _connect(s);
      final h = await computeHealth(s, namespaces: {'team-a'});
      expect(h.nodes.failure!.kind, KubeFailureKind.forbidden);
      expect(h.nodes.failure!.message, contains('nodes'));
      expect(h.usage.installed, isTrue);
      expect(h.usage.failure!.kind, KubeFailureKind.forbidden);
      // Bukan sekadar "nodes": itu izin lain (grup inti).
      expect(h.usage.failure!.message, contains('nodes.metrics.k8s.io'));
      expect(h.nodeUsage, isNull);
      expect(h.pods.failure?.full, isNull);
      expect(h.pods.scanned, greaterThan(0));
      expect(h.events.failure?.full, isNull);

      final both = await computeHealth(s, namespaces: {'team-a', 'team-b'});
      expect(both.pods.failure, isNull);
      expect(both.pods.partial, isTrue);
      expect(both.pods.failures.keys, ['team-b']);
      expect(both.pods.failures['team-b']!.message, contains('team-b'));
    });
  }, skip: skip);

  group('lab, lewat bastion SSH', () {
    setUpAll(expectLabReady);

    test('connect & list Pods; sertifikat dicocokkan dengan nama server',
        () async {
      final s = labBastionSession();
      final sw = Stopwatch()..start();
      await _connect(s);
      _measured('connect lewat bastion', sw);
      expect(s.progress.steps.first.label, contains('Terowongan SSH'));
      final pods = s.store(_type(s, '', 'pods'), {'shop'});
      await _until(pods, () => pods.live, 'pod shop lewat bastion');
      expect(
        pods.items.map(nameOf),
        contains(startsWith('crasher-')),
      );
      final sw2 = Stopwatch()..start();
      final load = s.store(_type(s, '', 'pods'), {'load'});
      await _until(load, () => load.complete, 'load lewat bastion');
      _measured('500 pod load lewat bastion', sw2);
      expect(load.items, hasLength(500));
    });

    test('nama yang tidak ada di sertifikat ditolak', () async {
      final s = labBastionSession(tlsServerName: 'bukan-lab.example.com');
      await s.connect();
      expect(s.connected, isFalse);
      expect(s.failure!.kind, KubeFailureKind.tls);
      expect(s.client, isNull);
    });
  }, skip: bastionSkip);
}

bool _sameJson(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.keys.every((k) => b.containsKey(k) && _sameJson(a[k], b[k]));
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_sameJson(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

Future<bool> _kubectlMissing() async {
  try {
    await labKubectl(['version', '--client']);
    return false;
  } on ProcessException {
    return true;
  }
}
