// Jalur tunggal aksi pengubah: RBAC → izin → catatan → dry-run → hasil
// dry-run dilihat pengguna → permintaan nyata → hasil dicatat. Di setiap
// titik sebelum permintaan nyata, perubahan tingkat, mode global, atau server
// membuat tidak ada yang terkirim.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/kube/action_log.dart';
import 'package:nexus_term/src/kube/action_runner.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/protection.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart' show fakeSession;
import '../support/temp_dir.dart';

const _pods = FakeKubeApi.pods;
const _deployments = FakeKubeApi.deployments;
const _nodes = FakeKubeApi.nodes;

/// Konteks palsu: runner hanya meneruskannya ke [ActionUi].
class _Ctx extends Fake implements BuildContext {
  @override
  bool get mounted => true;
}

/// Satu panggilan ke UI, untuk memeriksa urutan dan isinya.
class _Asked {
  _Asked(this.decision, this.dryRun, this.cluster, this.production);
  final AccessDecision decision;
  final MutationResult? dryRun;
  final String cluster;
  final bool production;
}

/// Konteks yang sudah dilepas (tab ditutup): tidak ada dialog lagi.
class _GoneCtx extends Fake implements BuildContext {
  @override
  bool get mounted => false;
}

class _FakeUi implements ActionUi {
  /// Jawaban per panggilan `confirm`, berurutan; habis = [Clicked] atau
  /// nama yang diminta.
  final answers = <Future<Confirmation?> Function(AccessDecision d)>[];
  final asked = <_Asked>[];
  final shown = <ActionResult>[];

  /// Dipanggil saat `confirm` dipanggil, sebelum menjawab.
  void Function(_Asked a)? onAsk;

  @override
  Future<Confirmation?> confirm(
    BuildContext c,
    AccessDecision d,
    KubeActionSpec spec, {
    required String cluster,
    required bool production,
    MutationResult? dryRun,
  }) async {
    final a = _Asked(d, dryRun, cluster, production);
    asked.add(a);
    onAsk?.call(a);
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
  }) async => shown.add(result);
}

/// Catatan yang gagal saat `finish`.
class _BrokenFinishLog extends ActionLog {
  _BrokenFinishLog(super.path);

  @override
  Future<void> finish(
    String id,
    ActionOutcome o, {
    String? detail,
    ActionSent sent = ActionSent.applied,
  }) async {
    throw ActionLogUnavailable('catatan rusak: ${sent.name}');
  }
}

void main() {
  late FakeKubeApi api;
  late ClusterSession session;
  late KubeAccess access;
  late Directory dir;
  late String logPath;
  late ActionLog log;
  late _FakeUi ui;
  late ActionRunner runner;
  var level = ProtectionLevel.careful;
  var globalReadOnly = false;
  Object route = 'jalur-1';

  Map<String, dynamic> pod(String name, {String ns = 'shop'}) => {
    'metadata': {'name': name, 'namespace': ns},
    'spec': {
      'containers': [
        {'name': 'app', 'image': 'nginx:1'},
      ],
    },
    'status': {'phase': 'Running'},
  };

  setUp(() async {
    api = await FakeKubeApi.start();
    api.addObjects(_pods, [pod('api-0'), pod('api-1')]);
    api.addObjects(_deployments, [
      {
        'metadata': {'name': 'api', 'namespace': 'shop'},
        'spec': {'replicas': 2},
      },
    ]);
    api.addObjects(_nodes, [
      {
        'metadata': {'name': 'k3d-hegilab-agent-1'},
        'spec': <String, dynamic>{},
      },
    ]);
    level = ProtectionLevel.careful;
    globalReadOnly = false;
    route = 'jalur-1';
    session = fakeSession(api, name: 'lab');
    await session.connect();
    expect(session.connected, isTrue, reason: '${session.failure}');
    api.accessReviews.clear();
    access = KubeAccess(
      level: () => level,
      globalReadOnly: () => globalReadOnly,
      routeIdentity: () => route,
    );
    dir = Directory.systemTemp.createTempSync('hegi-runner-');
    logPath = '${dir.path}/kube-actions.jsonl';
    log = ActionLog(logPath);
    ui = _FakeUi();
    runner = ActionRunner(session, access, () async => log, ui: ui);
  });

  tearDown(() async {
    runner.dispose();
    access.dispose();
    session.dispose();
    await api.close();
    Process.runSync('/bin/chmod', ['-R', 'u+rwx', dir.path]);
    deleteTemp(dir, quiet: true);
  });

  List<Map<String, dynamic>> logLines() {
    final f = File(logPath);
    if (!f.existsSync()) return const [];
    return [
      for (final l in f.readAsLinesSync())
        if (l.isNotEmpty) jsonDecode(l) as Map<String, dynamic>,
    ];
  }

  List<FakeMutation> real() => api.mutations.where((m) => !m.dryRun).toList();

  KubeActionSpec deletePod(String name, {KubeAction? action}) {
    final uid = api.object(_pods, 'shop', name)!['metadata']['uid'] as String;
    return KubeActionSpec(
      action: action ?? KubeAction.destructive,
      verb: 'delete',
      type: _pods,
      namespace: 'shop',
      name: name,
      title: 'Hapus pod $name',
      summary: 'Pod $name dihapus; controller-nya membuat pod pengganti.',
      details: const ['Koneksi yang sedang berjalan ke pod ini terputus.'],
      build: () => MutationRequest.delete(
        _pods,
        namespace: 'shop',
        name: name,
        uid: uid,
      ),
    );
  }

  String metaOf(KubeResourceType t, String? ns, String name, String key) =>
      api.object(t, ns, name)!['metadata'][key] as String;

  KubeActionSpec scale(int replicas) => KubeActionSpec(
    action: KubeAction.mutate,
    verb: 'patch',
    type: _deployments,
    namespace: 'shop',
    name: 'api',
    title: 'Scale Deployment api ke $replicas',
    summary: 'Jumlah replika Deployment api menjadi $replicas.',
    build: () => MutationRequest.patch(
      _deployments,
      namespace: 'shop',
      name: 'api',
      subresource: 'scale',
      body: {
        'metadata': {
          'resourceVersion': metaOf(
            _deployments,
            'shop',
            'api',
            'resourceVersion',
          ),
        },
        'spec': {'replicas': replicas},
      },
    ),
  );

  KubeActionSpec cordon() => KubeActionSpec(
    action: KubeAction.mutate,
    verb: 'patch',
    type: _nodes,
    name: 'k3d-hegilab-agent-1',
    title: 'Cordon node k3d-hegilab-agent-1',
    summary: 'Pod baru tidak dijadwalkan ke node ini.',
    build: () => MutationRequest.patch(
      _nodes,
      name: 'k3d-hegilab-agent-1',
      body: {
        'metadata': {'uid': metaOf(_nodes, null, 'k3d-hegilab-agent-1', 'uid')},
        'spec': {'unschedulable': true},
      },
    ),
  );

  final c = _Ctx();

  group('urutan', () {
    test('RBAC → izin → catatan → dry-run → hasil dry-run dilihat → nyata → '
        'catatan hasil', () async {
      api.mutationWarnings.add('299 - "label lama sudah usang"');
      final snapshots = <String>[];
      ui.onAsk = (a) => snapshots.add(
        '${a.dryRun == null ? 'izin' : 'hasil'} '
        'rbac=${api.accessReviews.length} '
        'mutasi=${api.mutations.map((m) => m.dryRun ? 'dry' : 'nyata').join(',')} '
        'catatan=${logLines().map((l) => '${l['t']}:${l['dryRun'] ?? l['outcome']}').join(',')}',
      );
      final r = await runner.run(c, deletePod('api-0'));

      expect(r, isA<ActionDone>());
      expect(snapshots, [
        'izin rbac=1 mutasi= catatan=',
        'hasil rbac=1 mutasi=dry catatan=begin:true,finish:succeeded',
      ]);
      expect(ui.asked[1].dryRun!.warnings, ['label lama sudah usang']);
      expect(ui.asked[1].dryRun!.dryRun, isTrue);
      expect(api.mutations.map((m) => m.dryRun), [true, false]);
      expect(api.object(_pods, 'shop', 'api-0'), isNull);

      final lines = logLines();
      expect(lines.map((l) => '${l['t']}:${l['dryRun'] ?? l['outcome']}'), [
        'begin:true',
        'finish:succeeded',
        'begin:false',
        'finish:succeeded',
      ]);
      final begin = lines[2];
      expect(begin['contextName'], 'lab');
      expect(begin['contextFile'], '/tes/config');
      expect(begin['server'], startsWith('http://127.0.0.1:'));
      expect(begin['namespace'], 'shop');
      expect(begin['kind'], 'Pod');
      expect(begin['name'], 'api-0');
      expect(begin['verb'], 'delete');

      final review = api.accessReviews.single;
      expect(review['verb'], 'delete');
      expect(review['resource'], 'pods');
      expect(review['namespace'], 'shop');
      expect(review['name'], 'api-0');
      expect(ui.asked.first.cluster, 'lab');
      expect(ui.shown.single, isA<ActionDone>());
    });

    test('RBAC memakai verb dan subresource permintaan (scale)', () async {
      final r = await runner.run(c, scale(3));
      expect(r, isA<ActionDone>());
      final review = api.accessReviews.single;
      expect(review['verb'], 'patch');
      expect(review['resource'], 'deployments');
      expect(review['subresource'], 'scale');
      expect(review['group'], 'apps');
    });

    test('rbacVerb dan rbacSubresource menggantikan bawaannya', () async {
      final s = scale(3);
      final r = await runner.run(
        c,
        KubeActionSpec(
          action: s.action,
          verb: s.verb,
          type: s.type,
          namespace: s.namespace,
          name: s.name,
          title: s.title,
          summary: s.summary,
          build: s.build,
          rbacVerb: 'update',
          rbacSubresource: 'status',
        ),
      );
      expect(r, isA<ActionDone>());
      expect(api.accessReviews.single['verb'], 'update');
      expect(api.accessReviews.single['subresource'], 'status');
    });

    test(
      'Hati-hati: mutate satu klik biasa, destructive konfirmasi tegas',
      () async {
        await runner.run(c, scale(3));
        final first = ui.asked.first.decision;
        expect(
          first,
          isA<NeedsClick>().having((d) => d.strict, 'strict', false),
        );
        ui.asked.clear();
        await runner.run(c, deletePod('api-1'));
        final second = ui.asked.first.decision;
        expect(
          second,
          isA<NeedsClick>().having((d) => d.strict, 'strict', true),
        );
      },
    );

    test('Produksi: nama objek diketik; cluster ditandai Produksi', () async {
      level = ProtectionLevel.production;
      final r = await runner.run(c, cordon());
      expect(r, isA<ActionDone>());
      expect(
        ui.asked.first.decision,
        isA<NeedsTypedName>().having(
          (d) => d.expected,
          'expected',
          'k3d-hegilab-agent-1',
        ),
      );
      expect(ui.asked.first.production, isTrue);
      expect(real(), hasLength(1));
    });

    test(
      'Produksi: nama yang salah tidak memberi izin dan tidak mencatat',
      () async {
        level = ProtectionLevel.production;
        ui.answers.add((_) async => const TypedName('k3d-hegilab-agent-2'));
        final r = await runner.run(c, cordon());
        expect(r, isA<ActionDenied>());
        expect(api.mutations, isEmpty);
        expect(logLines(), isEmpty);
      },
    );
  });

  group('ditolak sebelum ditanya', () {
    test('RBAC menolak: deniedReason menyebut verb, resource, namespace; run '
        'tidak bertanya dan tidak mengirim', () async {
      api.accessPolicy = (a) => a['verb'] != 'delete';
      final reason = await runner.deniedReason(deletePod('api-0'));
      expect(reason, contains('delete'));
      expect(reason, contains('pods'));
      expect(reason, contains('shop'));
      final r = await runner.run(c, deletePod('api-0'));
      expect(r, isA<ActionDenied>().having((d) => d.reason, 'reason', reason));
      expect(ui.asked, isEmpty);
      expect(api.mutations, isEmpty);
      expect(logLines(), isEmpty);
    });

    test('RBAC menolak subresource: alasannya menyebut subresource', () async {
      api.accessPolicy = (a) => a['subresource'] != 'scale';
      final reason = await runner.deniedReason(scale(0));
      expect(reason, contains('patch'));
      expect(reason, contains('deployments/scale'));
      expect(reason, contains('shop'));
    });

    test(
      'RBAC menolak resource tingkat cluster: disebut tingkat cluster',
      () async {
        api.accessPolicy = (a) => a['resource'] != 'nodes';
        final reason = await runner.deniedReason(cordon());
        expect(reason, contains('patch nodes'));
        expect(reason, contains('tingkat cluster'));
      },
    );

    test('RBAC boleh: deniedReason null', () async {
      expect(await runner.deniedReason(deletePod('api-0')), isNull);
    });

    test('mode hanya-baca global dan tingkat Hanya-baca: alasannya dari '
        'perlindungan, tanpa bertanya ke server', () async {
      globalReadOnly = true;
      expect(
        await runner.deniedReason(deletePod('api-0')),
        contains('Mode hanya-baca global'),
      );
      globalReadOnly = false;
      level = ProtectionLevel.readOnly;
      expect(await runner.deniedReason(scale(1)), contains('Hanya-baca'));
      final r = await runner.run(c, scale(1));
      expect(r, isA<ActionDenied>());
      expect(api.accessReviews, isEmpty);
      expect(api.mutations, isEmpty);
    });

    test(
      'catatan tidak bisa dibuka: aksi tidak dijalankan, dengan alasan',
      () async {
        final broken = ActionRunner(
          session,
          access,
          () async => throw const ActionLogUnavailable(
            'Catatan aksi tidak bisa dibuka.',
          ),
          ui: ui,
        );
        addTearDown(broken.dispose);
        final r = await broken.run(c, scale(3));
        expect(
          r,
          isA<ActionDenied>().having(
            (d) => d.reason,
            'reason',
            contains('Catatan aksi tidak bisa dibuka'),
          ),
        );
        expect(ui.asked, isEmpty);
        expect(api.mutations, isEmpty);
      },
    );

    test(
      'catatan tidak bisa ditulis: tidak ada dry-run atau permintaan nyata',
      () async {
        File('${dir.path}/bukan-folder').writeAsStringSync('x');
        final broken = ActionRunner(
          session,
          access,
          () async => ActionLog('${dir.path}/bukan-folder/kube-actions.jsonl'),
          ui: ui,
        );
        addTearDown(broken.dispose);
        final r = await broken.run(c, scale(3));
        expect(
          r,
          isA<ActionDenied>().having(
            (d) => d.reason,
            'reason',
            contains('tidak dijalankan'),
          ),
        );
        expect(api.mutations, isEmpty);
        expect(ui.shown.single, isA<ActionDenied>());
      },
    );
  });

  group('dry-run ditolak', () {
    test('422: pesan utuh sampai ke UI, catatan failed dengan dryRun true '
        'tanpa pesan server, permintaan nyata tidak dikirim', () async {
      const secret = 'NILAI-RAHASIA-7c1e';
      api.mutationWarnings.add('299 - "data.password sebaiknya base64"');
      api.rejectNextMutation(
        422,
        'Invalid',
        'Secret "db" is invalid: data.password: Invalid value: "$secret"',
        details: {
          'causes': [
            {
              'field': 'data.password',
              'reason': 'FieldValueInvalid',
              'message': 'Invalid value: "$secret"',
            },
          ],
        },
      );
      final r = await runner.run(c, scale(3));
      expect(
        r,
        isA<ActionFailed>()
            .having((f) => f.dryRun, 'dryRun', isTrue)
            .having((f) => f.failure.status, 'status', 422)
            .having((f) => f.failure.message, 'message', contains(secret))
            .having((f) => f.failure.warnings, 'warnings', [
              'data.password sebaiknya base64',
            ]),
      );
      expect(ui.shown.single, same(r));
      expect(ui.asked, hasLength(1), reason: 'tidak ada dialog hasil dry-run');
      expect(api.mutations.map((m) => m.dryRun), [true]);

      final lines = logLines();
      expect(lines.map((l) => '${l['t']}:${l['dryRun'] ?? l['outcome']}'), [
        'begin:true',
        'finish:failed',
      ]);
      expect(lines[1]['detail'], contains('422'));
      expect(lines[1]['detail'], contains('data.password'));
      final raw = File(logPath).readAsStringSync();
      expect(raw, isNot(contains(secret)));
      expect(raw, isNot(contains('Invalid value')));
    });

    test('webhook menolak (403 admission): pesannya tampil, tidak ada '
        'permintaan nyata', () async {
      api.rejectNextMutation(
        403,
        'Forbidden',
        'admission webhook "policy.example.com" denied the request: '
            'replicas minimal 3',
      );
      final r = await runner.run(c, scale(1));
      expect(
        r,
        isA<ActionFailed>().having(
          (f) => f.failure.message,
          'message',
          contains('replicas minimal 3'),
        ),
      );
      expect(real(), isEmpty);
      final raw = File(logPath).readAsStringSync();
      expect(raw, isNot(contains('replicas minimal 3')));
    });
  });

  group(
    'keadaan berubah sebelum permintaan nyata: tidak ada yang terkirim',
    () {
      Future<void> changeAtResult(void Function() change) async {
        ui.onAsk = (a) {
          if (a.dryRun != null) change();
        };
        final r = await runner.run(c, scale(4));
        expect(r, isA<ActionDenied>(), reason: '$r');
        expect(api.mutations.map((m) => m.dryRun), [true]);
        expect(api.object(_deployments, 'shop', 'api')!['spec']['replicas'], 2);
        expect(
          logLines().where((l) => l['t'] == 'begin' && l['dryRun'] == false),
          isEmpty,
        );
        expect(ui.shown.single, isA<ActionDenied>());
      }

      test(
        'mode hanya-baca global menyala selagi dialog hasil terbuka',
        () => changeAtResult(() => globalReadOnly = true),
      );

      test(
        'tingkat naik ke Produksi selagi dialog hasil terbuka',
        () => changeAtResult(() => level = ProtectionLevel.production),
      );

      test(
        'tingkat menjadi Hanya-baca selagi dialog hasil terbuka',
        () => changeAtResult(() => level = ProtectionLevel.readOnly),
      );

      test(
        'server tab berganti selagi dialog hasil terbuka',
        () => changeAtResult(() => route = 'jalur-2'),
      );

      test('mode global menyala selagi dialog izin terbuka: tidak dicatat, '
          'tidak ada dry-run', () async {
        ui.onAsk = (_) => globalReadOnly = true;
        final r = await runner.run(c, scale(4));
        expect(r, isA<ActionDenied>());
        expect(api.mutations, isEmpty);
        expect(logLines(), isEmpty);
      });

      test('server berganti selagi dialog izin terbuka', () async {
        ui.onAsk = (_) => route = 'jalur-2';
        final r = await runner.run(c, scale(4));
        expect(r, isA<ActionDenied>());
        expect(api.mutations, isEmpty);
      });

      test('tingkat naik ke Produksi selagi dry-run berjalan: hasil dry-run '
          'tidak ditawarkan, karena izinnya toh tidak akan lolos', () async {
        ui.onAsk = (a) {
          if (a.dryRun != null) return;
          api.latency = const Duration(milliseconds: 300);
          unawaited(
            Future<void>.delayed(
              const Duration(milliseconds: 100),
              () => level = ProtectionLevel.production,
            ),
          );
        };
        final r = await runner.run(c, scale(4));
        expect(r, isA<ActionDenied>(), reason: '$r');
        expect((r as ActionDenied).reason, contains('diketik'));
        expect(
          ui.asked,
          hasLength(1),
          reason: 'hasil dry-run tidak ditawarkan',
        );
        expect(real(), isEmpty);
      });

      test('mode global menyala selagi dry-run berjalan', () async {
        ui.onAsk = (a) {
          if (a.dryRun != null) return;
          // Dry-run dikirim sesudah dialog izin; servernya lambat menjawab.
          api.latency = const Duration(milliseconds: 300);
          unawaited(
            Future<void>.delayed(
              const Duration(milliseconds: 100),
              () => globalReadOnly = true,
            ),
          );
        };
        final r = await runner.run(c, scale(4));
        expect(r, isA<ActionDenied>());
        expect(api.mutations.map((m) => m.dryRun), [true]);
        expect(
          ui.asked,
          hasLength(1),
          reason: 'hasil dry-run tidak ditawarkan',
        );
      });
    },
  );

  test(
    'batal di dialog izin: tidak dicatat dan tidak ada yang dikirim',
    () async {
      ui.answers.add((_) async => null);
      final r = await runner.run(c, scale(4));
      expect(r, isA<ActionCancelled>());
      expect(api.mutations, isEmpty);
      expect(logLines(), isEmpty);
      expect(ui.shown, isEmpty);
    },
  );

  test('batal di dialog hasil dry-run: tidak ada permintaan nyata', () async {
    ui.answers
      ..add((_) async => const Clicked())
      ..add((_) async => null);
    final r = await runner.run(c, scale(4));
    expect(r, isA<ActionCancelled>());
    expect(real(), isEmpty);
    expect(api.object(_deployments, 'shop', 'api')!['spec']['replicas'], 2);
  });

  test('klik ganda → satu permintaan', () async {
    final first = runner.run(c, scale(5));
    final second = runner.run(c, scale(5));
    expect(runner.busy, isTrue);
    final results = await Future.wait([first, second]);
    expect(results[0], isA<ActionDone>());
    // Klik kedua tidak menampilkan apa-apa: batal, bukan penolakan.
    expect(results[1], isA<ActionCancelled>());
    expect(ui.shown, hasLength(1));
    expect(real(), hasLength(1));
    expect(api.mutations, hasLength(2));
    expect(runner.busy, isFalse);
  });

  test('sambungan putus setelah permintaan nyata terkirim: tidak pasti, '
      'objek dibaca ulang, catatan uncertain', () async {
    ui.onAsk = (a) {
      if (a.dryRun != null) api.dropNextMutationAfterBody = true;
    };
    final r = await runner.run(c, scale(6));
    expect(r, isA<ActionUncertain>());
    final u = r as ActionUncertain;
    expect(u.current, isNotNull);
    expect(u.current!['metadata']['name'], 'api');
    expect(real(), hasLength(1), reason: 'tidak diulang');
    expect(ui.shown.single, same(r));
    final lines = logLines();
    expect(lines.last['t'], 'finish');
    expect(lines.last['outcome'], 'uncertain');
    expect(
      api.requestUris.where(
        (u) => u.path.endsWith('/deployments/api') && u.query.isEmpty,
      ),
      isNotEmpty,
      reason: 'GET objeknya',
    );
  });

  test('tidak pasti dan objeknya sudah tidak ada: dilaporkan', () async {
    final spec = deletePod('api-0');
    ui.onAsk = (a) {
      if (a.dryRun != null) {
        api.dropNextMutationAfterBody = true;
        api.emit(_pods, api.object(_pods, 'shop', 'api-0')!, event: 'DELETED');
      }
    };
    final r = await runner.run(c, spec);
    expect(
      r,
      isA<ActionUncertain>()
          .having((u) => u.current, 'current', isNull)
          .having((u) => u.gone, 'gone', isTrue),
    );
  });

  test(
    'server menolak permintaan nyata (409): gagal, catatan failed',
    () async {
      ui.onAsk = (a) {
        if (a.dryRun != null) {
          api.rejectNextMutation(
            409,
            'Conflict',
            'the object has been modified',
          );
        }
      };
      final r = await runner.run(c, scale(7));
      expect(
        r,
        isA<ActionFailed>()
            .having((f) => f.dryRun, 'dryRun', isFalse)
            .having((f) => f.failure.kind, 'kind', KubeFailureKind.conflict),
      );
      expect(logLines().last['outcome'], 'failed');
    },
  );

  test('hasil tidak bisa dicatat setelah dry-run gagal: pesannya tidak '
      'menyebut aksinya sudah dijalankan', () async {
    final broken = ActionRunner(
      session,
      access,
      () async => _BrokenFinishLog(logPath),
      ui: ui,
    );
    addTearDown(broken.dispose);
    api.rejectNextMutation(422, 'Invalid', 'tidak sah');
    final r = await broken.run(c, scale(3));
    expect(r, isA<ActionFailed>());
    expect(r.logProblem, 'catatan rusak: notSent');
  });

  Future<ActionRunner> brokenAfterDryRun() async {
    // Catatan rusak hanya untuk hasil permintaan nyata.
    var finishes = 0;
    final log2 = _CountingLog(
      logPath,
      onFinish: () {
        if (++finishes == 2) throw const ActionLogUnavailable('-');
      },
    );
    final broken = ActionRunner(
      session,
      access,
      () async => _SentLog(log2),
      ui: ui,
    );
    addTearDown(broken.dispose);
    return broken;
  }

  test('permintaan nyata ditolak server lalu hasilnya tidak bisa dicatat: '
      'pesannya bilang ditolak, bukan sudah dijalankan', () async {
    final broken = await brokenAfterDryRun();
    ui.onAsk = (a) {
      if (a.dryRun != null) {
        api.rejectNextMutation(409, 'Conflict', 'the object has been modified');
      }
    };
    final r = await broken.run(c, scale(3));
    expect(r, isA<ActionFailed>());
    expect(r.logProblem, 'rejected');
  });

  test('permintaan nyata tidak pasti lalu hasilnya tidak bisa dicatat: '
      'pesannya bilang tidak pasti', () async {
    final broken = await brokenAfterDryRun();
    ui.onAsk = (a) {
      if (a.dryRun != null) api.dropNextMutationAfterBody = true;
    };
    final r = await broken.run(c, scale(3));
    expect(r, isA<ActionUncertain>());
    expect(r.logProblem, 'uncertain');
  });

  test('galat lain saat mencatat keberhasilan tidak membuat perubahan yang '
      'sudah diterapkan dilaporkan gagal', () async {
    var finishes = 0;
    final log2 = _CountingLog(
      logPath,
      onFinish: () {
        if (++finishes == 2) throw StateError('disk penuh');
      },
    );
    final r2 = ActionRunner(session, access, () async => log2, ui: ui);
    addTearDown(r2.dispose);
    final r = await r2.run(c, scale(3));
    expect(r, isA<ActionDone>());
    expect(r.logProblem, contains('disk penuh'));
    expect(real(), hasLength(1));
    // Tidak ada baris "failed" kedua.
    expect(logLines().where((l) => l['outcome'] == 'failed'), isEmpty);
  });

  test('sambungan ditutup selagi dialog hasil terbuka: tidak dikirim, '
      'dicatat batal', () async {
    ui.onAsk = (a) {
      if (a.dryRun != null) session.client!.close();
    };
    final r = await runner.run(c, scale(3));
    expect(r, isA<ActionDenied>(), reason: '$r');
    expect((r as ActionDenied).reason, contains('tidak ada yang dikirim'));
    expect(real(), isEmpty);
    final last = logLines().last;
    expect(last['t'], 'finish');
    expect(last['outcome'], 'cancelled');
  });

  test(
    'hasil tidak bisa dicatat setelah dry-run berhasil: tidak dilanjutkan',
    () async {
      final broken = ActionRunner(
        session,
        access,
        () async => _BrokenFinishLog(logPath),
        ui: ui,
      );
      addTearDown(broken.dispose);
      final r = await broken.run(c, scale(3));
      expect(r, isA<ActionDenied>());
      expect(real(), isEmpty);
    },
  );

  test('hasil tidak bisa dicatat setelah permintaan nyata: selesai, dengan '
      'peringatan bahwa aksinya sudah dikirim', () async {
    var finishes = 0;
    final log2 = _CountingLog(
      logPath,
      onFinish: () {
        if (++finishes == 2) {
          throw const ActionLogUnavailable('catatan rusak: sudah dikirim');
        }
      },
    );
    final r2 = ActionRunner(session, access, () async => log2, ui: ui);
    addTearDown(r2.dispose);
    final r = await r2.run(c, scale(3));
    expect(r, isA<ActionDone>());
    expect(r.logProblem, 'catatan rusak: sudah dikirim');
  });

  test('belum tersambung: ditolak dengan alasan', () async {
    final s2 = fakeSession(api, name: 'lain');
    final r2 = ActionRunner(s2, access, () async => log, ui: ui);
    addTearDown(() {
      r2.dispose();
      s2.dispose();
    });
    expect(await r2.deniedReason(scale(1)), contains('tersambung'));
    expect(await r2.run(c, scale(1)), isA<ActionDenied>());
  });

  test('tab cluster punya satu runner; aksi yang berjalan membuat menutup '
      'tab bertanya dulu', () async {
    final tab = ClusterTab(fakeSession(api, name: 'tab'));
    addTearDown(tab.dispose);
    expect(identical(tab.actions, tab.actions), isTrue);
    expect(tab.closeNeedsConfirm, isFalse);
    final running = tab.actions.run(_GoneCtx(), scale(3));
    expect(tab.closeNeedsConfirm, isTrue);
    expect(tab.actions.runningTitle, 'Scale Deployment api ke 3');
    // Tab belum pernah digambar: tingkatnya belum terbaca, jadi ditolak.
    expect(tab.runningActions, [
      ('Scale Deployment api ke 3', ActionRunner.closeWarning),
    ]);
    expect(await running, isA<ActionDenied>());
    expect(tab.closeNeedsConfirm, isFalse);
    expect(tab.runningActions, isEmpty);
    expect(api.mutations, isEmpty);
  });

  test(
    'beginPrepare: satu alur bersiap per tab; melepas boleh berulang',
    () async {
      final ready = runner.beginPrepare();
      expect(ready, isNotNull);
      expect(runner.preparing, isTrue);
      expect(runner.beginPrepare(), isNull);
      ready!();
      expect(runner.preparing, isFalse);
      final again = runner.beginPrepare();
      expect(again, isNotNull);
      ready();
      expect(runner.preparing, isTrue, reason: 'pelepas lama tidak berlaku');
      again!();
      expect(runner.preparing, isFalse);
    },
  );

  test('build yang tidak cocok dengan spec ditolak sebelum apa pun', () async {
    final s = scale(3);
    final wrong = KubeActionSpec(
      action: s.action,
      verb: s.verb,
      type: s.type,
      namespace: s.namespace,
      name: 'lain',
      title: s.title,
      summary: s.summary,
      build: s.build,
    );
    final r = await runner.run(c, wrong);
    // Tidak ada yang dikirim: bukan "ditolak server".
    expect(r, isA<ActionDenied>());
    expect((r as ActionDenied).reason, contains('tidak bisa disiapkan'));
    expect(ui.asked, isEmpty);
    expect(api.mutations, isEmpty);
  });
}

/// Meneruskan ke [inner]; galat `finish` diganti nama [ActionSent]-nya.
class _SentLog implements ActionLog {
  _SentLog(this.inner);
  final ActionLog inner;

  @override
  Future<void> finish(
    String id,
    ActionOutcome o, {
    String? detail,
    ActionSent sent = ActionSent.applied,
  }) async {
    try {
      await inner.finish(id, o, detail: detail, sent: sent);
    } on ActionLogUnavailable {
      throw ActionLogUnavailable(sent.name);
    }
  }

  @override
  Future<String> begin(ActionRecord r) => inner.begin(r);

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _CountingLog extends ActionLog {
  _CountingLog(super.path, {required this.onFinish});
  final void Function() onFinish;

  @override
  Future<void> finish(
    String id,
    ActionOutcome o, {
    String? detail,
    ActionSent sent = ActionSent.applied,
  }) async {
    onFinish();
    await super.finish(id, o, detail: detail, sent: sent);
  }
}
