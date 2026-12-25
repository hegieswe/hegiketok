// Spec aksi workload (murni): restart rollout, scale, dan rollback
// Deployment. Bentuk permintaan, prasyarat (uid dan nilai yang dilihat),
// jenis aksi (pengubah/destruktif), alasan tidak tersedia, revisi dari
// ReplicaSet milik Deployment, dan template rollback tanpa label
// pod-template-hash.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/action_runner.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/line_diff.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/kube/workload_actions.dart';

const _apps = ['get', 'list', 'watch', 'patch', 'update'];

const _deployments = KubeResourceType(
  group: 'apps',
  version: 'v1',
  kind: 'Deployment',
  plural: 'deployments',
  namespaced: true,
  verbs: _apps,
);
const _statefulSets = KubeResourceType(
  group: 'apps',
  version: 'v1',
  kind: 'StatefulSet',
  plural: 'statefulsets',
  namespaced: true,
  verbs: _apps,
);
const _daemonSets = KubeResourceType(
  group: 'apps',
  version: 'v1',
  kind: 'DaemonSet',
  plural: 'daemonsets',
  namespaced: true,
  verbs: _apps,
);
const _replicaSets = KubeResourceType(
  group: 'apps',
  version: 'v1',
  kind: 'ReplicaSet',
  plural: 'replicasets',
  namespaced: true,
  verbs: _apps,
);
const _deploymentConfigs = KubeResourceType(
  group: 'apps.openshift.io',
  version: 'v1',
  kind: 'DeploymentConfig',
  plural: 'deploymentconfigs',
  namespaced: true,
  verbs: _apps,
);
const _pods = KubeResourceType(
  group: '',
  version: 'v1',
  kind: 'Pod',
  plural: 'pods',
  namespaced: true,
  verbs: _apps,
);
const _jobs = KubeResourceType(
  group: 'batch',
  version: 'v1',
  kind: 'Job',
  plural: 'jobs',
  namespaced: true,
  verbs: _apps,
);
const _configMaps = KubeResourceType(
  group: '',
  version: 'v1',
  kind: 'ConfigMap',
  plural: 'configmaps',
  namespaced: true,
  verbs: _apps,
);

Map<String, dynamic> _workload({
  String name = 'api',
  String rv = '41',
  int? replicas = 2,
  bool paused = false,
  String? revision = '3',
  Map<String, dynamic>? template,
  Map<String, dynamic>? strategy,
}) => {
  'metadata': {
    'name': name,
    'namespace': 'shop',
    'uid': 'dep-uid',
    'resourceVersion': rv,
    'annotations': {kRevisionAnnotation: ?revision},
  },
  'spec': {
    'replicas': ?replicas,
    'paused': ?(paused ? true : null),
    'strategy': ?strategy,
    'updateStrategy': ?strategy,
    'selector': {
      'matchLabels': {'app': name},
    },
    'template':
        template ??
        {
          'metadata': {
            'labels': {'app': name},
          },
          'spec': {
            'containers': [
              {'name': 'app', 'image': 'nginx:1.27'},
            ],
          },
        },
  },
};

Map<String, dynamic> _rs(
  String name,
  String? revision, {
  String image = 'nginx:1.25',
  String owner = 'dep-uid',
  String hash = 'abc123',
  String? cause,
  String created = '2026-12-20T10:00:00Z',
}) => {
  'metadata': {
    'name': name,
    'namespace': 'shop',
    'uid': 'uid-$name',
    'creationTimestamp': created,
    'annotations': {
      kRevisionAnnotation: ?revision,
      'kubernetes.io/change-cause': ?cause,
    },
    'ownerReferences': [
      {
        'apiVersion': 'apps/v1',
        'kind': 'Deployment',
        'name': 'api',
        'uid': owner,
        'controller': true,
      },
    ],
  },
  'spec': {
    'replicas': 0,
    'template': {
      'metadata': {
        'labels': {'app': 'api', 'pod-template-hash': hash},
        'annotations': {'prometheus.io/scrape': 'true'},
      },
      'spec': {
        'containers': [
          {'name': 'app', 'image': image},
        ],
      },
    },
  },
};

Map<String, dynamic> _body(KubeActionSpec s) {
  final r = s.build();
  return jsonDecode(r.bodyText!) as Map<String, dynamic>;
}

List<dynamic> _ops(KubeActionSpec s) =>
    jsonDecode(s.build().bodyText!) as List<dynamic>;

void main() {
  group('restart', () {
    final now = DateTime.utc(2026, 12, 24, 15, 4, 5, 123);

    test('Deployment, StatefulSet, DaemonSet: merge patch anotasi '
        'restartedAt (RFC3339 UTC) dan uid (bukan resourceVersion)', () {
      for (final t in [_deployments, _statefulSets, _daemonSets]) {
        expect(restartRefusal(t, _workload()), isNull, reason: t.kind);
        final s = restartSpec(t, _workload(), now);
        final r = s.build();
        expect(s.action, KubeAction.mutate);
        expect(s.verb, 'patch');
        expect(r.verb, 'patch');
        expect(r.method, 'PATCH');
        expect(r.patch, PatchKind.merge);
        expect(r.subresource, isNull);
        expect(r.type, t);
        expect(r.namespace, 'shop');
        expect(r.name, 'api');
        expect(_body(s), {
          'metadata': {'uid': 'dep-uid'},
          'spec': {
            'template': {
              'metadata': {
                'annotations': {kRestartedAt: '2026-12-24T15:04:05Z'},
              },
            },
          },
        });
        expect(s.title, 'Restart ${t.kind} api');
        expect(s.summary, isNotEmpty);
      }
    });

    test('waktu lokal ditulis sebagai UTC', () {
      final local = DateTime(2026, 12, 24, 22, 4, 5);
      expect(
        rfc3339Utc(local),
        '${local.toUtc().toIso8601String().substring(0, 19)}Z',
      );
      expect(
        rfc3339Utc(DateTime.utc(2026, 1, 2, 3, 4, 5)),
        '2026-01-02T03:04:05Z',
      );
    });

    test('Pod, ReplicaSet, Job: tidak tersedia, dengan alasan tertulis', () {
      for (final t in [_pods, _replicaSets, _jobs]) {
        expect(restartOffered(t), isTrue, reason: t.kind);
        final why = restartRefusal(t, _workload());
        expect(why, isNotNull, reason: t.kind);
        expect(why, contains(t.kind));
        // Permintaannya pun tidak bisa dibuat.
        expect(
          () => restartSpec(t, _workload(), now).build(),
          throwsArgumentError,
        );
      }
      expect(restartRefusal(_pods, _workload()), contains('Hapus pod'));
      expect(restartRefusal(_replicaSets, _workload()), contains('Deployment'));
      expect(restartRefusal(_jobs, _workload()), contains('Job baru'));
    });

    test('tipe lain tidak menawarkan restart sama sekali', () {
      expect(restartOffered(_configMaps), isFalse);
      expect(restartOffered(_deploymentConfigs), isFalse);
      expect(restartOffered(_deployments), isTrue);
    });

    test('Deployment yang di-pause: tidak tersedia, sebut spec.paused', () {
      final why = restartRefusal(_deployments, _workload(paused: true));
      expect(why, contains('pause'));
      expect(why, contains('spec.paused'));
      expect(
        () => restartSpec(_deployments, _workload(paused: true), now).build(),
        throwsArgumentError,
      );
    });

    test('tanpa uid: permintaan tidak bisa dibuat; tanpa resourceVersion '
        'tetap bisa (status rollout terus mengubahnya)', () {
      final o = _workload()..['metadata'].remove('uid');
      expect(
        () => restartSpec(_deployments, o, now).build(),
        throwsArgumentError,
      );
      final noRv = _workload()..['metadata'].remove('resourceVersion');
      expect(_body(restartSpec(_deployments, noRv, now))['metadata'], {
        'uid': 'dep-uid',
      });
    });

    test('strategi Recreate dan OnDelete disebut di akibatnya', () {
      final rec = restartSpec(
        _deployments,
        _workload(strategy: {'type': 'Recreate'}),
        now,
      );
      expect(rec.details.join(' '), contains('Recreate'));
      final od = restartSpec(
        _statefulSets,
        _workload(strategy: {'type': 'OnDelete'}),
        now,
      );
      expect(od.details.join(' '), contains('OnDelete'));
    });
  });

  group('scale', () {
    test('Deployment, StatefulSet, ReplicaSet, DeploymentConfig bisa di-scale; '
        'lainnya tidak', () {
      for (final t in [
        _deployments,
        _statefulSets,
        _replicaSets,
        _deploymentConfigs,
      ]) {
        expect(scalable(t), isTrue, reason: t.kind);
      }
      for (final t in [_daemonSets, _pods, _jobs, _configMaps]) {
        expect(scalable(t), isFalse, reason: t.kind);
      }
    });

    test('JSON patch ke subresource scale: test uid dan replika yang '
        'dilihat, lalu spec.replicas baru; tanpa resourceVersion', () {
      for (final t in [
        _deployments,
        _statefulSets,
        _replicaSets,
        _deploymentConfigs,
      ]) {
        final s = scaleSpec(t, _workload(), 5);
        final r = s.build();
        expect(s.action, KubeAction.mutate, reason: t.kind);
        expect(s.verb, 'patch');
        expect(r.method, 'PATCH');
        expect(r.patch, PatchKind.json);
        expect(r.subresource, 'scale');
        expect(r.type, t);
        expect(_ops(s), [
          {'op': 'test', 'path': '/metadata/uid', 'value': 'dep-uid'},
          {'op': 'test', 'path': '/spec/replicas', 'value': 2},
          {'op': 'add', 'path': '/spec/replicas', 'value': 5},
        ]);
        expect(r.bodyText, isNot(contains('resourceVersion')));
        expect(s.title, 'Scale ${t.kind} api ke 5');
        expect(s.summary, contains('2'));
        expect(s.summary, contains('5'));
      }
    });

    test('dari 0: Scale tidak menulis spec.replicas 0 (omitempty, dicek di '
        'lab), jadi yang diuji spec kosong', () {
      expect(_ops(scaleSpec(_deployments, _workload(replicas: 0), 2)), [
        {'op': 'test', 'path': '/metadata/uid', 'value': 'dep-uid'},
        {'op': 'test', 'path': '/spec', 'value': <String, dynamic>{}},
        {'op': 'add', 'path': '/spec/replicas', 'value': 2},
      ]);
    });

    test('scale ke 0 adalah aksi destruktif', () {
      final s = scaleSpec(_deployments, _workload(), 0);
      expect(s.action, KubeAction.destructive);
      expect(_ops(s).last, {'op': 'add', 'path': '/spec/replicas', 'value': 0});
      expect(s.summary, contains('dihentikan'));
    });

    test('nilai negatif atau tanpa uid: tidak bisa dibuat; tanpa '
        'resourceVersion tetap bisa', () {
      expect(
        () => scaleSpec(_deployments, _workload(), -1).build(),
        throwsArgumentError,
      );
      final o = _workload()..['metadata'].remove('uid');
      expect(() => scaleSpec(_deployments, o, 3).build(), throwsArgumentError);
      final noRv = _workload()..['metadata'].remove('resourceVersion');
      scaleSpec(_deployments, noRv, 3).build();
    });

    test('akibatnya menyebut replika yang berubah sejak dilihat', () {
      expect(
        scaleSpec(_deployments, _workload(), 3).details.last,
        contains('berubah sejak dilihat'),
      );
    });

    test('peringatan HPA ikut di akibatnya', () {
      final s = scaleSpec(
        _deployments,
        _workload(),
        4,
        hpaNote: hpaWarning(['api-hpa']),
      );
      expect(s.details.join(' '), contains('api-hpa'));
      expect(s.details.join(' '), contains('HPA'));
    });

    test('replika sekarang: dari spec.replicas, bawaan 1', () {
      expect(currentReplicas(_workload(replicas: 3)), 3);
      expect(currentReplicas(_workload(replicas: null)), 1);
    });

    test(
      'validasi masukan: bilangan bulat ≥ 0, sama dengan sekarang ditolak',
      () {
        expect(checkReplicas('3', 2), const ReplicasOk(3));
        expect(checkReplicas(' 0 ', 2), const ReplicasOk(0));
        for (final bad in ['', '-1', '1.5', 'dua', '1e3', '+', '3 4']) {
          expect(checkReplicas(bad, 2), isA<ReplicasInvalid>(), reason: bad);
        }
        expect(checkReplicas('2', 2), isA<ReplicasSame>());
        expect(
          checkReplicas('99999999999999999999', 2),
          isA<ReplicasInvalid>(),
        );
      },
    );

    test('HPA yang menunjuk workload: kind + nama yang sama', () {
      final hpas = [
        {
          'metadata': {'name': 'api-hpa', 'namespace': 'shop'},
          'spec': {
            'scaleTargetRef': {
              'apiVersion': 'apps/v1',
              'kind': 'Deployment',
              'name': 'api',
            },
          },
        },
        {
          'metadata': {'name': 'lain', 'namespace': 'shop'},
          'spec': {
            'scaleTargetRef': {'kind': 'StatefulSet', 'name': 'api'},
          },
        },
        {
          'metadata': {'name': 'web-hpa', 'namespace': 'shop'},
          'spec': {
            'scaleTargetRef': {'kind': 'Deployment', 'name': 'web'},
          },
        },
        {
          'metadata': {'name': 'rusak'},
        },
      ];
      expect(hpasTargeting(_deployments, 'api', hpas), ['api-hpa']);
      expect(hpasTargeting(_statefulSets, 'api', hpas), ['lain']);
      expect(hpasTargeting(_replicaSets, 'api', hpas), isEmpty);
      // Kind sama dari grup lain (CRD) tidak ikut.
      expect(
        hpasTargeting(_deployments, 'api', [
          {
            'metadata': {'name': 'crd-hpa'},
            'spec': {
              'scaleTargetRef': {
                'apiVersion': 'contoh.io/v1',
                'kind': 'Deployment',
                'name': 'api',
              },
            },
          },
        ]),
        isEmpty,
      );
    });

    test('peringatan HPA: ke 0 berarti HPA berhenti, bukan mengubah lagi', () {
      expect(hpaWarning(['a']), contains('akan mengubahnya lagi'));
      expect(hpaWarning(['a'], replicas: 3), contains('akan mengubahnya lagi'));
      final zero = hpaWarning(['a', 'b'], replicas: 0);
      expect(zero, contains('HPA a, b berhenti bekerja selama replika 0'));
      expect(zero, isNot(contains('mengubahnya lagi')));
    });
  });

  group('rollback', () {
    final replicaSets = [
      _rs('api-111', '1', image: 'nginx:1.23', hash: 'h1'),
      _rs('api-333', '3', image: 'nginx:1.27', hash: 'h3'),
      _rs(
        'api-222',
        '2',
        image: 'nginx:1.25',
        hash: 'h2',
        cause: 'naik ke 1.25',
      ),
      // Bukan milik Deployment ini (uid lain), walau namanya mirip.
      _rs('api-999', '9', owner: 'uid-lain'),
      // Tanpa anotasi revisi.
      _rs('api-000', null),
    ];

    test('revisi dari ReplicaSet milik Deployment (uid), urut terbaru dulu, '
        'revisi aktif ditandai', () {
      final revs = revisionsOf(_workload(revision: '3'), replicaSets);
      expect([for (final r in revs) r.number], [3, 2, 1]);
      expect(
        [for (final r in revs) r.replicaSet],
        ['api-333', 'api-222', 'api-111'],
      );
      expect([for (final r in revs) r.current], [true, false, false]);
      expect(revs[1].changeCause, 'naik ke 1.25');
      expect(revs[1].images, ['nginx:1.25']);
      expect(revs[1].created, DateTime.utc(2026, 12, 20, 10));
    });

    test('template revisi: tanpa label pod-template-hash, sisanya utuh', () {
      final revs = revisionsOf(_workload(), replicaSets);
      final t = revs.firstWhere((r) => r.number == 2).template;
      expect(t, {
        'metadata': {
          'labels': {'app': 'api'},
          'annotations': {'prometheus.io/scrape': 'true'},
        },
        'spec': {
          'containers': [
            {'name': 'app', 'image': 'nginx:1.25'},
          ],
        },
      });
      // ReplicaSet asalnya tidak ikut berubah.
      expect(
        replicaSets[2]['spec']['template']['metadata']['labels'],
        containsPair('pod-template-hash', 'h2'),
      );
    });

    test('revisi yang templatenya sama dengan template sekarang tidak bisa '
        'dipilih', () {
      final dep = _workload(
        revision: '3',
        template: {
          'metadata': {
            'labels': {'app': 'api'},
            'annotations': {'prometheus.io/scrape': 'true'},
          },
          'spec': {
            'containers': [
              {'name': 'app', 'image': 'nginx:1.25'},
            ],
          },
        },
      );
      final revs = revisionsOf(dep, replicaSets);
      final r2 = revs.firstWhere((r) => r.number == 2);
      expect(r2.current, isFalse);
      expect(r2.sameAsCurrent, isTrue);
      expect(rollbackRefusal(r2), isNotNull);
      expect(
        rollbackRefusal(revs.firstWhere((r) => r.current)),
        contains('aktif'),
      );
      expect(rollbackRefusal(revs.firstWhere((r) => r.number == 1)), isNull);
    });

    test('JSON patch: test uid, revisi, dan template yang dilihat, lalu '
        'replace /spec/template; destruktif; tanpa resourceVersion', () {
      final dep = _workload(rv: '77');
      final to = revisionsOf(dep, replicaSets).firstWhere((r) => r.number == 2);
      final s = rollbackSpec(dep, to);
      final r = s.build();
      expect(s.action, KubeAction.destructive);
      expect(s.verb, 'patch');
      expect(r.patch, PatchKind.json);
      expect(r.subresource, isNull);
      expect(r.type.plural, 'deployments');
      expect(r.name, 'api');
      expect(r.namespace, 'shop');
      final ops = _ops(s);
      expect(ops, [
        {'op': 'test', 'path': '/metadata/uid', 'value': 'dep-uid'},
        {
          'op': 'test',
          'path': '/metadata/annotations/deployment.kubernetes.io~1revision',
          'value': '3',
        },
        {
          'op': 'test',
          'path': '/spec/template',
          'value': dep['spec']['template'],
        },
        {'op': 'replace', 'path': '/spec/template', 'value': to.template},
        {
          'op': 'add',
          'path': '/metadata/annotations/kubernetes.io~1change-cause',
          'value': 'naik ke 1.25',
        },
      ]);
      expect(r.bodyText, isNot(contains('resourceVersion')));
      expect(s.title, 'Rollback Deployment api ke revisi 2');
      expect(s.summary, contains('api-222'));
      expect(s.details.last, contains('berubah sejak dilihat'));
    });

    test('diff template: dari template sekarang ke revisi yang dipilih', () {
      final dep = _workload();
      final to = revisionsOf(dep, replicaSets).firstWhere((r) => r.number == 2);
      final d = rollbackDiff(dep, to);
      final s = rollbackSpec(dep, to);
      expect(s.diff, isNotNull);
      final added = [
        for (final l in d)
          if (l.kind == DiffKind.added) l.text.trim(),
      ];
      final removed = [
        for (final l in d)
          if (l.kind == DiffKind.removed) l.text.trim(),
      ];
      expect(added.join('\n'), contains('nginx:1.25'));
      expect(removed.join('\n'), contains('nginx:1.27'));
      expect(added.join('\n'), isNot(contains('pod-template-hash')));
    });

    test('Deployment di-pause: rollback ditolak, juga tombolnya', () {
      final dep = _workload()..['spec']['paused'] = true;
      final to = revisionsOf(dep, replicaSets).firstWhere((r) => r.number == 1);
      expect(rollbackDeploymentRefusal(dep), contains('di-pause'));
      expect(() => rollbackSpec(dep, to).build(), throwsArgumentError);
      expect(
        () => rollbackProbeSpec(_deployments, dep).build(),
        throwsArgumentError,
      );
      expect(rollbackDeploymentRefusal(_workload()), isNull);
      rollbackProbeSpec(_deployments, _workload()).build();
    });

    test('revisi tanpa catatan perubahan tidak menambah apa-apa', () {
      final r1 = revisionsOf(
        _workload(),
        replicaSets,
      ).firstWhere((r) => r.number == 1);
      expect(_ops(rollbackSpec(_workload(), r1)), hasLength(4));
    });

    test('revisi aktif tidak bisa dijadikan tujuan rollback', () {
      final dep = _workload(revision: '3');
      final cur = revisionsOf(dep, replicaSets).firstWhere((r) => r.current);
      expect(() => rollbackSpec(dep, cur).build(), throwsArgumentError);
    });

    test('Deployment tanpa uid atau tanpa anotasi revisi: permintaan tidak '
        'bisa dibuat; tanpa resourceVersion tetap bisa', () {
      final to = revisionsOf(
        _workload(),
        replicaSets,
      ).firstWhere((r) => r.number == 1);
      final noUid = _workload()..['metadata'].remove('uid');
      expect(() => rollbackSpec(noUid, to).build(), throwsArgumentError);
      final noRev = _workload(revision: null);
      expect(() => rollbackSpec(noRev, to).build(), throwsArgumentError);
      final noRv = _workload()..['metadata'].remove('resourceVersion');
      rollbackSpec(noRv, to).build();
    });
  });

  group('objek berubah di server', () {
    test('409 dan test resourceVersion yang gagal sama-sama "berubah"', () {
      expect(
        staleObject(KubeFailure(KubeFailureKind.conflict, 'x', status: 409)),
        isTrue,
      );
      expect(
        staleObject(KubeFailure(KubeFailureKind.other, 'x', status: 422)),
        isFalse,
      );
    });

    final generic = KubeFailure(
      KubeFailureKind.other,
      'Server menolak permintaan: the server rejected our request due to '
      'an error in our request',
      status: 422,
    );
    final invalid = KubeFailure(KubeFailureKind.other, 'x', status: 400);
    final conflict = KubeFailure(KubeFailureKind.conflict, 'x', status: 409);

    test('scale: 422 berpesan umum dipastikan lewat uid dan replika '
        'terbaru, bukan resourceVersion', () {
      final seen = _workload(rv: '41');
      // Hanya status/resourceVersion yang berubah: bukan karena berubah.
      expect(
        scaleStale(generic, seen, _workload(rv: '42')..['status'] = {'x': 1}),
        isFalse,
      );
      expect(scaleStale(generic, seen, _workload(replicas: 4)), isTrue);
      expect(
        scaleStale(generic, seen, _workload()..['metadata']['uid'] = 'baru'),
        isTrue,
      );
      expect(scaleStale(invalid, seen, _workload(replicas: 4)), isFalse);
      expect(scaleStale(conflict, seen, _workload()), isTrue);
    });

    test('rollback: 422 berpesan umum dipastikan lewat uid, revisi, dan '
        'template terbaru, bukan resourceVersion', () {
      final seen = _workload(rv: '41');
      // Anotasi lain, status, dan resourceVersion berubah: bukan karena
      // berubah.
      final other = _workload(rv: '42')
        ..['metadata']['annotations']['orang-lain'] = 'ubah'
        ..['status'] = {'replicas': 2};
      expect(rollbackStale(generic, seen, other), isFalse);
      expect(rollbackStale(generic, seen, _workload(revision: '4')), isTrue);
      // Bagian spec lain berubah (mis. replika oleh HPA): bukan template.
      expect(rollbackStale(generic, seen, _workload(replicas: 5)), isFalse);
      expect(
        rollbackStale(
          generic,
          seen,
          _workload(
            template: {
              'metadata': {
                'labels': {'app': 'api'},
              },
              'spec': {
                'containers': [
                  {'name': 'app', 'image': 'nginx:1.28'},
                ],
              },
            },
          ),
        ),
        isTrue,
      );
      expect(
        rollbackStale(generic, seen, _workload()..['metadata']['uid'] = 'baru'),
        isTrue,
      );
      expect(rollbackStale(invalid, seen, _workload(revision: '4')), isFalse);
      expect(rollbackStale(conflict, seen, _workload()), isTrue);
    });
  });
}
