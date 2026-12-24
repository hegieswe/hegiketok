// Node: taint, cordon, dan drain (spec 7.2, 7.3, 12).
//
// - Rencana drain murni: DaemonSet dan mirror dilewati, pod tanpa
//   pengendali memblokir kecuali dicentang, emptyDir butuh centang.
// - Satu persetujuan destruktif untuk node menjadi sewa bercakupan: hanya
//   cordon node itu dan eviction pod di rencana yang lolos; pod lain ditolak.
// - Jalan drain ke FakeKubeApi: cordon dulu, tiap eviction dry-run lalu
//   nyata dan tercatat sendiri-sendiri, 429 PDB ditunggu dan dicoba lagi
//   dengan nama PDB dari pesan server (bentuk Status persis dari lab k3s
//   v1.31.5), batas waktu, batal, tingkat turun di tengah jalan, dan hasil
//   tidak pasti yang tidak pernah diulang. Tidak pernah DELETE.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/kube/action_log.dart';
import 'package:nexus_term/src/kube/action_runner.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/drain.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/overview.dart' show nodeTaints;
import 'package:nexus_term/src/kube/protection.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart' show fakeSession;
import '../support/temp_dir.dart';

const _pods = FakeKubeApi.pods;
const _nodes = FakeKubeApi.nodes;
const _node = 'worker-1';

class _Ctx extends Fake implements BuildContext {
  @override
  bool get mounted => true;
}

class _FakeUi implements ActionUi {
  final asked = <(AccessDecision, KubeActionSpec, MutationResult?)>[];
  final answers = <Confirmation? Function(AccessDecision d)>[];
  void Function()? onDryRunShown;

  @override
  Future<Confirmation?> confirm(
    BuildContext c,
    AccessDecision d,
    KubeActionSpec spec, {
    required String cluster,
    required bool production,
    MutationResult? dryRun,
  }) async {
    asked.add((d, spec, dryRun));
    if (dryRun != null) onDryRunShown?.call();
    if (answers.isNotEmpty) return answers.removeAt(0)(d);
    return d is NeedsTypedName ? TypedName(d.expected) : const Clicked();
  }

  @override
  Future<void> show(
    BuildContext c,
    KubeActionSpec spec,
    ActionResult result, {
    required String cluster,
    required bool production,
  }) async {}
}

/// Catatan yang juga menyimpan setiap `begin` di memori.
class _RecLog extends ActionLog {
  _RecLog(super.path);
  final begun = <ActionRecord>[];

  @override
  Future<String> begin(ActionRecord r) {
    begun.add(r);
    return super.begin(r);
  }
}

Map<String, dynamic> _owner(String kind, String name) => {
  'apiVersion': kind == 'Job' ? 'batch/v1' : 'apps/v1',
  'kind': kind,
  'name': name,
  'uid': 'o-$name',
  'controller': true,
};

Map<String, dynamic> _pod(
  String name, {
  String ns = 'shop',
  String node = _node,
  Map<String, dynamic>? owner,
  bool mirror = false,
  bool emptyDir = false,
  String phase = 'Running',
}) => {
  'metadata': {
    'name': name,
    'namespace': ns,
    'uid': 'uid-$ns-$name',
    if (owner != null) 'ownerReferences': [owner],
    if (mirror) 'annotations': {'kubernetes.io/config.mirror': 'abc'},
  },
  'spec': {
    'nodeName': node,
    'containers': [
      {'name': 'app', 'image': 'nginx:1'},
    ],
    if (emptyDir)
      'volumes': [
        {'name': 'cache', 'emptyDir': <String, dynamic>{}},
      ],
  },
  'status': {'phase': phase},
};

/// Status 429 persis seperti lab k3s v1.31.5 (24 Des 2026), eviction yang
/// ditahan PDB `web-pdb`: tanpa header Retry-After.
({int code, String reason, String message, Map<String, dynamic>? details})
_pdb429([String pdb = 'web-pdb']) => (
  code: 429,
  reason: 'TooManyRequests',
  message: "Cannot evict pod as it would violate the pod's disruption budget.",
  details: {
    'causes': [
      {
        'reason': 'DisruptionBudget',
        'message':
            'The disruption budget $pdb needs 1 healthy pods and has 1 '
            'currently',
      },
    ],
  },
);

bool _isEviction(FakeMutation m, [String? pod]) =>
    m.method == 'POST' &&
    m.uri.path.endsWith(pod == null ? '/eviction' : '/$pod/eviction');

void main() {
  group('taint dan cordonSpec (murni)', () {
    test('taint seperti kubectl: key=value:effect, key:effect tanpa nilai', () {
      expect(
        nodeTaints({
          'spec': {
            'taints': [
              {'key': 'dedicated', 'value': 'gpu', 'effect': 'NoSchedule'},
              {
                'key': 'node.kubernetes.io/unschedulable',
                'effect': 'NoSchedule',
              },
              {'key': 'x', 'value': '', 'effect': 'NoExecute'},
            ],
          },
        }),
        [
          'dedicated=gpu:NoSchedule',
          'node.kubernetes.io/unschedulable:NoSchedule',
          'x:NoExecute',
        ],
      );
      expect(nodeTaints({'spec': <String, dynamic>{}}), isEmpty);
    });

    test('cordon: merge patch unschedulable true berkunci uid; uncordon: '
        'null', () {
      final node = {
        'metadata': {'name': _node, 'uid': 'n-1', 'resourceVersion': '9'},
      };
      final on = cordonSpec(node, on: true);
      expect(on.action, KubeAction.mutate);
      expect((on.verb, on.name, on.namespace), ('patch', _node, null));
      expect(on.title, 'Cordon node $_node');
      final r = on.build();
      expect((r.method, r.patch), ('PATCH', PatchKind.merge));
      expect(r.body, {
        'metadata': {'uid': 'n-1'},
        'spec': {'unschedulable': true},
      });
      final off = cordonSpec(node, on: false).build();
      expect(off.body, {
        'metadata': {'uid': 'n-1'},
        'spec': {'unschedulable': null},
      });
      expect(
        cordonSpec({
          'metadata': {'name': _node},
        }, on: true).build,
        throwsArgumentError,
      );
    });
  });

  group('planDrain (murni)', () {
    test('DaemonSet dan mirror dilewati, tanpa pengendali memblokir, '
        'emptyDir disebut, pod node lain diabaikan', () {
      final plan = planDrain(_node, [
        _pod('web-1', owner: _owner('ReplicaSet', 'web-7d')),
        _pod('agent-x', owner: _owner('DaemonSet', 'agent')),
        _pod('kube-proxy-$_node', ns: 'kube-system', mirror: true),
        _pod('lepas', emptyDir: true),
        _pod('cache-0', owner: _owner('StatefulSet', 'cache'), emptyDir: true),
        _pod('selesai', phase: 'Succeeded'),
        _pod('lain', node: 'worker-2', owner: _owner('ReplicaSet', 'x')),
      ]);
      String names(List<PodRef> l) => l.map((p) => p.name).join(',');
      expect(names(plan.evict), 'cache-0,selesai,web-1');
      expect(names(plan.skippedDaemonSet), 'agent-x');
      expect(names(plan.skippedMirror), 'kube-proxy-$_node');
      expect(names(plan.blockedUnmanaged), 'lepas');
      expect(names(plan.withEmptyDir), 'cache-0,lepas');
      expect(plan.evict.first.owner, 'StatefulSet cache');
      expect(plan.evict.first.uid, 'uid-shop-cache-0');

      expect(
        plan.refusal(includeUnmanaged: false, allowEmptyDir: true),
        contains('tanpa pengendali'),
      );
      expect(
        plan.refusal(includeUnmanaged: true, allowEmptyDir: false),
        contains('emptyDir'),
      );
      expect(plan.refusal(includeUnmanaged: true, allowEmptyDir: true), isNull);
      expect(
        names(plan.targets(includeUnmanaged: true)),
        'cache-0,selesai,web-1,lepas',
      );
      final lines = drainPlanLines(plan, includeUnmanaged: true).join('\n');
      expect(lines, contains('DaemonSet'));
      expect(lines, contains('static pod'));
      expect(lines, contains('emptyDir hilang (2)'));
    });
  });

  group('jalan drain', () {
    late FakeKubeApi api;
    late ClusterSession session;
    late KubeAccess access;
    late Directory dir;
    late _RecLog log;
    late _FakeUi ui;
    late ActionRunner runner;
    var level = ProtectionLevel.careful;
    var globalReadOnly = false;

    setUp(() async {
      api = await FakeKubeApi.start();
      api.addObjects(_nodes, [
        {
          'metadata': {'name': _node},
          'spec': <String, dynamic>{},
        },
      ]);
      api.addObjects(_pods, [
        _pod('web-1', owner: _owner('ReplicaSet', 'web-7d')),
        _pod('web-2', owner: _owner('ReplicaSet', 'web-7d')),
        _pod('api-0', owner: _owner('StatefulSet', 'api')),
        _pod('agent-x', owner: _owner('DaemonSet', 'agent')),
        _pod('lain', ns: 'team-a', owner: _owner('ReplicaSet', 'x')),
      ]);
      level = ProtectionLevel.careful;
      globalReadOnly = false;
      session = fakeSession(api, name: 'lab');
      await session.connect();
      access = KubeAccess(
        level: () => level,
        globalReadOnly: () => globalReadOnly,
        routeIdentity: () => session.routeIdentity,
      );
      dir = Directory.systemTemp.createTempSync('hegi-drain-');
      log = _RecLog('${dir.path}/kube-actions.jsonl');
      ui = _FakeUi();
      runner = ActionRunner(session, access, () async => log, ui: ui);
    });

    tearDown(() async {
      runner.dispose();
      access.dispose();
      session.dispose();
      await api.close();
      deleteTemp(dir, quiet: true);
    });

    Map<String, dynamic> node() => api.object(_nodes, null, _node)!;

    DrainPlan plan() => planDrain(_node, [
      for (final n in ['web-1', 'web-2', 'api-0', 'agent-x'])
        api.object(_pods, 'shop', n)!,
    ]);

    DrainRun drain({
      Duration retryDelay = const Duration(milliseconds: 30),
      Duration limit = const Duration(minutes: 10),
      Duration Function()? clock,
    }) => DrainRun(
      runner,
      plan(),
      node: node(),
      includeUnmanaged: false,
      allowEmptyDir: false,
      retryDelay: retryDelay,
      limit: limit,
      clock: clock,
    );

    List<FakeMutation> realEvictions([String? pod]) => [
      for (final m in api.mutations)
        if (!m.dryRun && _isEviction(m, pod)) m,
    ];

    test(
      'cordon dulu, lalu tiap pod dry-run → nyata; DaemonSet tidak '
      'disentuh; tiap langkah tercatat sendiri; tidak pernah DELETE',
      () async {
        final run = drain();
        await run.start(_Ctx());
        expect(run.phase, DrainPhase.done, reason: run.note);
        expect(run.cordoned, isTrue);
        expect(node()['spec']['unschedulable'], isTrue);

        // Urutan: semua dry-run dulu, lalu cordon nyata, lalu eviction nyata.
        final firstReal = api.mutations.indexWhere((m) => !m.dryRun);
        expect(api.mutations[firstReal].method, 'PATCH');
        expect(api.mutations.take(firstReal).every((m) => m.dryRun), isTrue);
        expect(api.mutations[firstReal].json, {
          'metadata': {'uid': node()['metadata']['uid']},
          'spec': {'unschedulable': true},
        });
        for (final p in ['web-1', 'web-2', 'api-0']) {
          expect(api.object(_pods, 'shop', p), isNull, reason: p);
          final dry = api.mutations.where((m) => m.dryRun && _isEviction(m, p));
          expect(dry, hasLength(1), reason: p);
          expect((dry.single.json as Map)['deleteOptions']['dryRun'], ['All']);
          expect(realEvictions(p), hasLength(1), reason: p);
          expect((realEvictions(p).single.json as Map)['deleteOptions'], {
            'preconditions': {'uid': 'uid-shop-$p'},
          });
        }
        expect(api.object(_pods, 'shop', 'agent-x'), isNotNull);
        expect(api.object(_pods, 'team-a', 'lain'), isNotNull);
        expect(api.mutations.where((m) => m.method == 'DELETE'), isEmpty);
        expect(run.states.values.map((s) => s.phase).toSet(), {
          PodDrainPhase.evicted,
        });

        // Dialog: persetujuan dengan rencana, lalu hasil dry-run.
        expect(ui.asked, hasLength(2));
        expect(ui.asked.first.$2.title, 'Drain node $_node');
        expect(ui.asked.first.$2.action, KubeAction.destructive);
        expect(ui.asked.first.$2.details.join(' '), contains('DaemonSet'));
        expect(ui.asked.last.$3, isNotNull);

        // Catatan: cordon dry+nyata, tiap pod dry+nyata.
        final evictions = log.begun.where((r) => r.kind == 'Pod').toList();
        expect(evictions, hasLength(6));
        expect(evictions.where((r) => r.dryRun), hasLength(3));
        expect(evictions.map((r) => r.name).toSet(), {
          'web-1',
          'web-2',
          'api-0',
        });
        expect(evictions.first.detail, contains('drain node $_node'));
        expect(log.begun.where((r) => r.kind == 'Node'), hasLength(2));
        expect(runner.busy, isFalse);
      },
    );

    test(
      'Produksi: nama node yang diketik berlaku untuk eviction tiap pod',
      () async {
        level = ProtectionLevel.production;
        final run = drain();
        await run.start(_Ctx());
        expect(run.phase, DrainPhase.done, reason: run.note);
        expect(ui.asked.first.$1, isA<NeedsTypedName>());
        expect((ui.asked.first.$1 as NeedsTypedName).expected, _node);
        expect(realEvictions(), hasLength(3));
      },
    );

    test('sewa bercakupan: pod di luar rencana ditolak, tidak ada yang '
        'terkirim untuknya', () async {
      final plan0 = plan();
      final cordon = cordonSpec(node(), on: true);
      final spec = DrainRun(
        runner,
        plan0,
        node: node(),
        includeUnmanaged: false,
        allowEmptyDir: false,
      ).approvalSpec();
      final (:approval, :refused) = await runner.approveScoped(_Ctx(), spec, [
        cordon,
        for (final p in plan0.evict) evictionSpec(p, node: _node),
      ]);
      expect(refused, isNull);
      expect(runner.busy, isTrue);
      // Drain punya item dock sendiri: tidak disebut dua kali saat tab
      // ditutup.
      expect(runner.scopedBusy, isTrue);
      final outside = PodRef(
        namespace: 'team-a',
        name: 'lain',
        uid: 'uid-team-a-lain',
      );
      final step = await approval!.dryRun(evictionSpec(outside, node: _node));
      expect(step.failure, isA<ActionDenied>());
      expect(
        (step.failure as ActionDenied).reason,
        contains('tidak termasuk yang disetujui'),
      );
      expect(api.mutations.where((m) => _isEviction(m, 'lain')), isEmpty);
      // DaemonSet: tidak di rencana, juga ditolak.
      final ds = plan0.skippedDaemonSet.single;
      expect(
        (await approval.dryRun(evictionSpec(ds, node: _node))).failure,
        isA<ActionDenied>(),
      );
      approval.close();
      expect(runner.busy, isFalse);
      expect(runner.scopedBusy, isFalse);
      // Setelah ditutup, pod di rencana pun ditolak.
      expect(
        (await approval.dryRun(evictionSpec(plan0.evict.first, node: _node)))
            .failure,
        isA<ActionDenied>(),
      );
      expect(api.mutations, isEmpty);
    });

    test('mode hanya-baca dinyalakan lalu dimatikan lagi di antara dua '
        'permintaan: persetujuannya tetap gugur', () async {
      final plan0 = plan();
      final spec = DrainRun(
        runner,
        plan0,
        node: node(),
        includeUnmanaged: false,
        allowEmptyDir: false,
      ).approvalSpec();
      final (:approval, :refused) = await runner.approveScoped(_Ctx(), spec, [
        for (final p in plan0.evict) evictionSpec(p, node: _node),
      ]);
      expect(refused, isNull);
      final first = await approval!.dryRun(
        evictionSpec(plan0.evict.first, node: _node),
      );
      expect(first.failure, isNull);
      globalReadOnly = true;
      access.refresh();
      globalReadOnly = false;
      access.refresh();
      expect(approval.deniedReason, isNotNull);
      final next = await approval.dryRun(
        evictionSpec(plan0.evict.last, node: _node),
      );
      expect(next.failure, isA<ActionDenied>());
      expect(
        api.mutations.where((m) => _isEviction(m, plan0.evict.last.name)),
        isEmpty,
      );
      approval.close();
    });

    test('approveScoped menolak langkah yang lebih ketat daripada '
        'persetujuannya', () async {
      final plan0 = plan();
      final cordon = cordonSpec(node(), on: true);
      final (:approval, :refused) = await runner.approveScoped(
        _Ctx(),
        cordon,
        [for (final p in plan0.evict) evictionSpec(p, node: _node)],
      );
      expect(approval, isNull);
      expect(refused, isA<ActionDenied>());
      expect(ui.asked, isEmpty);
      expect(runner.busy, isFalse);
    });

    test(
      'sewa bercakupan di tingkat akses: issueFor menolak target lain',
      () async {
        final nodeTarget = mutationTarget('patch', _nodes, name: _node);
        final podTarget = mutationTarget(
          'create',
          _pods,
          namespace: 'shop',
          name: 'web-1',
          subresource: 'eviction',
        );
        final grant = await access.request(
          KubeAction.destructive,
          target: nodeTarget,
          confirm: (_) async => const Clicked(),
        );
        final lease = grant!.scopedLease(KubeAction.destructive, [
          nodeTarget,
          podTarget,
        ]);
        expect(lease.issueFor(podTarget).target, podTarget);
        expect(
          () => lease.issueFor(podTarget.replaceAll('web-1', 'web-9')),
          throwsA(isA<AccessDenied>()),
        );
        level = ProtectionLevel.readOnly;
        expect(() => lease.issueFor(podTarget), throwsA(isA<AccessDenied>()));
      },
    );

    test('429 PDB: ditunggu dan dicoba lagi (dry-run baru), nama PDB dari '
        'pesan server; pod lain tidak ikut tertahan', () async {
      // Seperti lab: selama PDB menahan, dry-run pun dijawab 429. Dua
      // dry-run pertama ditolak, lalu eviction nyata pertama juga (PDB
      // berubah di antaranya), baru kemudian berhasil.
      var dryRefused = 2;
      var realRefused = 1;
      api.replyTo = (m) {
        if (!_isEviction(m, 'web-1')) return null;
        if (m.dryRun && dryRefused > 0) {
          dryRefused--;
          return _pdb429();
        }
        if (!m.dryRun && realRefused > 0) {
          realRefused--;
          return _pdb429();
        }
        return null;
      };
      final run = drain();
      final waits = <PodDrainState>[];
      run.addListener(() {
        final s = run.states.entries
            .firstWhere((e) => e.key.name == 'web-1')
            .value;
        if (s.phase == PodDrainPhase.waiting) waits.add(s);
      });
      await run.start(_Ctx());
      expect(run.phase, DrainPhase.done, reason: run.note);
      expect(waits, isNotEmpty);
      expect(waits.first.pdb, 'web-pdb');
      expect(waits.first.message, contains('PodDisruptionBudget web-pdb'));
      expect(waits.first.message, contains('detik'));
      // Nyata hanya setelah dry-run yang berhasil: yang ditolak 429, lalu
      // yang berhasil, masing-masing dengan dry-run barunya sendiri.
      expect(realEvictions('web-1'), hasLength(2));
      expect(
        api.mutations.where((m) => m.dryRun && _isEviction(m, 'web-1')),
        hasLength(4),
      );
      expect(api.object(_pods, 'shop', 'web-1'), isNull);
      // Pod lain sudah dievakuasi sebelum web-1 selesai menunggu.
      final idxWeb2 = api.mutations.lastIndexWhere(
        (m) => !m.dryRun && _isEviction(m, 'web-2'),
      );
      final idxWeb1 = api.mutations.lastIndexWhere(
        (m) => !m.dryRun && _isEviction(m, 'web-1'),
      );
      expect(idxWeb2, lessThan(idxWeb1));
      expect(api.mutations.where((m) => m.method == 'DELETE'), isEmpty);
    });

    test(
      'batas waktu: berhenti dengan daftar sisa, tanpa hapus paksa',
      () async {
        var now = Duration.zero;
        api.replyTo = (m) {
          if (_isEviction(m, 'web-1') && !m.dryRun) {
            now += const Duration(minutes: 4);
            return _pdb429();
          }
          return null;
        };
        final run = drain(clock: () => now);
        await run.start(_Ctx());
        expect(run.phase, DrainPhase.timedOut);
        expect(run.note, contains('10 menit'));
        expect(run.remaining.map((p) => p.name), ['web-1']);
        expect(
          run.states.entries
              .firstWhere((e) => e.key.name == 'web-1')
              .value
              .phase,
          PodDrainPhase.notSent,
        );
        expect(api.object(_pods, 'shop', 'web-1'), isNotNull);
        expect(api.mutations.where((m) => m.method == 'DELETE'), isEmpty);
        expect(node()['spec']['unschedulable'], isTrue);
      },
    );

    test('batal saat menunggu PDB: eviction berikutnya tidak dikirim, node '
        'tetap cordon dengan keterangan', () async {
      api.replyTo = (m) =>
          _isEviction(m, 'web-1') && !m.dryRun ? _pdb429() : null;
      final run = drain(retryDelay: const Duration(seconds: 30));
      run.addListener(() {
        final s = run.states.entries
            .firstWhere((e) => e.key.name == 'web-1')
            .value;
        if (s.phase == PodDrainPhase.waiting &&
            run.states.values.where((s) => s.settled).length == 2) {
          run.cancel();
        }
      });
      final sw = Stopwatch()..start();
      await run.start(_Ctx());
      expect(
        sw.elapsed,
        lessThan(const Duration(seconds: 10)),
        reason: 'batal memotong jeda tunggu',
      );
      expect(run.phase, DrainPhase.cancelled);
      expect(run.cordoned, isTrue);
      expect(run.note, contains('tetap di-cordon'));
      expect(run.note, contains('uncordon'));
      expect(realEvictions('web-1'), hasLength(1));
      expect(run.remaining.map((p) => p.name), ['web-1']);
      expect(node()['spec']['unschedulable'], isTrue);
    });

    test('batal di dialog hasil dry-run: tidak ada perubahan nyata', () async {
      ui.answers.addAll([(d) => const Clicked(), (d) => null]);
      final run = drain();
      await run.start(_Ctx());
      expect(run.phase, DrainPhase.cancelled);
      expect(api.mutations.where((m) => !m.dryRun), isEmpty);
      expect(node()['spec']['unschedulable'], isNot(true));
      expect(run.cordoned, isFalse);
    });

    for (final globalSwitch in [false, true]) {
      final what = globalSwitch ? 'mode hanya-baca global' : 'Hanya-baca';
      test('$what menyala di tengah drain: berhenti, sisa eviction tidak '
          'dikirim', () async {
        api.replyTo = (m) {
          // Setelah eviction nyata pertama diterima, tingkat turun.
          if (_isEviction(m) && !m.dryRun) {
            if (globalSwitch) {
              globalReadOnly = true;
            } else {
              level = ProtectionLevel.readOnly;
            }
          }
          return null;
        };
        final run = drain();
        await run.start(_Ctx());
        expect(run.phase, DrainPhase.denied);
        expect(run.note!.toLowerCase(), contains('hanya-baca'));
        expect(realEvictions(), hasLength(1));
        expect(run.remaining, hasLength(2));
        expect(
          run.states.values.where((s) => s.phase == PodDrainPhase.notSent),
          hasLength(2),
        );
        expect(runner.busy, isFalse);
      });
    }

    test('tingkat turun saat dialog hasil dry-run terbuka: cordon tidak '
        'dikirim', () async {
      ui.onDryRunShown = () => level = ProtectionLevel.readOnly;
      final run = drain();
      await run.start(_Ctx());
      expect(run.phase, DrainPhase.denied);
      expect(api.mutations.where((m) => !m.dryRun), isEmpty);
    });

    test(
      'eviction tidak pasti: tidak diulang, pod lain tetap dilanjutkan',
      () async {
        api.dropMutationWhen = (m) => !m.dryRun && _isEviction(m, 'web-1');
        final run = drain();
        await run.start(_Ctx());
        expect(run.phase, DrainPhase.done, reason: run.note);
        final s = run.states.entries
            .firstWhere((e) => e.key.name == 'web-1')
            .value;
        expect(s.phase, PodDrainPhase.uncertain);
        expect(s.message, contains('Tidak dikirim ulang'));
        expect(realEvictions('web-1'), hasLength(1));
        expect(realEvictions('web-2'), hasLength(1));
        expect(realEvictions('api-0'), hasLength(1));
        expect(run.remaining.map((p) => p.name), ['web-1']);
        expect(
          log.begun.where((r) => r.name == 'web-1' && !r.dryRun),
          hasLength(1),
        );
      },
    );

    test(
      'pod diganti (uid lain) sebelum eviction: 409, tidak dievakuasi',
      () async {
        final p = plan();
        api.emit(_pods, api.object(_pods, 'shop', 'web-2')!, event: 'DELETED');
        api.emit(
          _pods,
          _pod('web-2', owner: _owner('ReplicaSet', 'web-7d'))
            ..['metadata'].remove('uid'),
        );
        final run = DrainRun(
          runner,
          p,
          node: node(),
          includeUnmanaged: false,
          allowEmptyDir: false,
        );
        await run.start(_Ctx());
        final s = run.states.entries
            .firstWhere((e) => e.key.name == 'web-2')
            .value;
        // Penggantinya masih di node ini: bukan "sudah ditangani".
        expect(s.phase, PodDrainPhase.failed);
        expect(s.message, contains('masih di node ini'));
        expect(run.remaining.map((p) => p.name), contains('web-2'));
        expect(run.note, contains('tidak berhasil dievakuasi'));
        expect(run.note, isNot(contains('semua pod')));
        expect(realEvictions('web-2'), isEmpty);
        expect(api.object(_pods, 'shop', 'web-2'), isNotNull);
      },
    );

    test('pod diganti pod baru di node lain: 409, dibaca ulang, diganti '
        '(sudah ditangani)', () async {
      final p = plan();
      api.emit(_pods, api.object(_pods, 'shop', 'web-2')!, event: 'DELETED');
      api.emit(
        _pods,
        _pod('web-2', node: 'worker-2', owner: _owner('ReplicaSet', 'web-7d'))
          ..['metadata'].remove('uid'),
      );
      final run = DrainRun(
        runner,
        p,
        node: node(),
        includeUnmanaged: false,
        allowEmptyDir: false,
      );
      await run.start(_Ctx());
      final s = run.states.entries
          .firstWhere((e) => e.key.name == 'web-2')
          .value;
      expect(s.phase, PodDrainPhase.replaced);
      expect(run.remaining, isEmpty);
      expect(run.handled, 3);
    });

    test('409 tanpa teks UID untuk pod yang masih sama: dibaca ulang, '
        'ditunggu dan dicoba lagi, bukan dianggap diganti', () async {
      var conflicts = 1;
      api.replyTo = (m) {
        if (!m.dryRun && _isEviction(m, 'web-1') && conflicts > 0) {
          conflicts--;
          return (
            code: 409,
            reason: 'Conflict',
            message:
                'Operation cannot be fulfilled on poddisruptionbudgets.policy '
                '"web-pdb": the object has been modified; please apply your '
                'changes to the latest version and try again',
            details: null,
          );
        }
        return null;
      };
      final run = drain();
      await run.start(_Ctx());
      expect(run.phase, DrainPhase.done, reason: run.note);
      final s = run.states.entries
          .firstWhere((e) => e.key.name == 'web-1')
          .value;
      expect(s.phase, PodDrainPhase.evicted);
      expect(realEvictions('web-1'), hasLength(2));
      expect(run.remaining, isEmpty);
    });

    test('pod yang dijadwalkan ke node setelah rencana dibuat: dilaporkan, '
        'tidak dievakuasi', () async {
      final p = plan();
      // Muncul selagi dialog izin terbuka (sebelum cordon).
      ui.answers.add((d) {
        api.addObjects(_pods, [
          _pod('baru-1', owner: _owner('ReplicaSet', 'web-7d')),
        ]);
        return const Clicked();
      });
      final run = DrainRun(
        runner,
        p,
        node: node(),
        includeUnmanaged: false,
        allowEmptyDir: false,
        retryDelay: const Duration(milliseconds: 30),
      );
      await run.start(_Ctx());
      expect(run.phase, DrainPhase.done, reason: run.note);
      // team-a/lain sengaja tidak ada di rencana fixture ini, jadi ikut
      // terlapor; pod di rencana tidak.
      expect(run.newcomers.map((p) => p.name), containsAll(['baru-1']));
      expect(
        run.newcomers.map((p) => p.name),
        isNot(anyOf(contains('web-1'), contains('web-2'), contains('api-0'))),
      );
      expect(run.note, contains('pod baru muncul di node'));
      expect(run.note, contains('shop/baru-1'));
      expect(realEvictions('baru-1'), isEmpty);
      expect(api.object(_pods, 'shop', 'baru-1'), isNotNull);
    });

    test('peringatan server dari dry-run eviction tiap pod tampil di langkah '
        '2, dengan nama pod-nya', () async {
      api.warningsFor = (m) => m.dryRun && _isEviction(m, 'web-2')
          ? const ['299 - "kebijakan: replika terakhir payments"']
          : const [];
      final run = drain();
      await run.start(_Ctx());
      final step2 = ui.asked.firstWhere((a) => a.$3 != null).$3!;
      expect(
        step2.warnings,
        contains('shop/web-2: kebijakan: replika terakhir payments'),
      );
      expect(run.phase, DrainPhase.done, reason: run.note);
    });

    test('429 bukan PDB dengan Retry-After lebih lama: pod itu menunggu '
        'selama itu, pod lain tidak', () async {
      var t = Duration.zero;
      var refused = 1;
      api.replyTo = (m) {
        if (m.dryRun && _isEviction(m, 'web-1') && refused > 0) {
          refused--;
          return (
            code: 429,
            reason: 'TooManyRequests',
            message: 'too many requests',
            details: {'retryAfterSeconds': 1},
          );
        }
        return null;
      };
      final run = drain(
        retryDelay: const Duration(milliseconds: 30),
        clock: () => t,
      );
      final done = run.start(_Ctx());
      // Jam palsu maju sedikit tiap putaran; web-1 baru dicoba lagi setelah
      // 1 detik.
      while (!run.finished) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (run.states.entries
            .where((e) => e.key.name == 'web-1')
            .any((e) => e.value.phase == PodDrainPhase.waiting)) {
          expect(
            run.states.entries
                .firstWhere((e) => e.key.name == 'web-1')
                .value
                .message,
            contains('1 detik'),
          );
        }
        t += const Duration(milliseconds: 100);
      }
      await done;
      expect(run.phase, DrainPhase.done, reason: run.note);
      expect(t, greaterThanOrEqualTo(const Duration(seconds: 1)));
    });

    test('pod tanpa pengendali belum dicentang: tidak dimulai, tidak ada '
        'yang dikirim', () async {
      api.addObjects(_pods, [_pod('lepas')]);
      final p = planDrain(_node, [api.object(_pods, 'shop', 'lepas')!]);
      final run = DrainRun(
        runner,
        p,
        node: node(),
        includeUnmanaged: false,
        allowEmptyDir: false,
      );
      await run.start(_Ctx());
      expect(run.phase, DrainPhase.denied);
      expect(run.note, contains('tanpa pengendali'));
      expect(api.mutations, isEmpty);
      expect(ui.asked, isEmpty);
    });

    test('pdbNameOf: dari sebab DisruptionBudget saja', () {
      expect(
        pdbNameOf(
          KubeFailure(
            KubeFailureKind.server,
            'x',
            status: 429,
            causes: const [
              KubeCause(
                reason: 'DisruptionBudget',
                message:
                    'The disruption budget db-pdb needs 2 healthy pods and '
                    'has 2 currently',
              ),
            ],
          ),
        ),
        'db-pdb',
      );
      expect(
        pdbNameOf(KubeFailure(KubeFailureKind.server, 'x', status: 429)),
        isNull,
      );
    });
  });
}
