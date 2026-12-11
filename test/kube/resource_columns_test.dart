import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/resource_columns.dart';

KubeResourceType _t(String group, String plural, {bool ns = true}) =>
    KubeResourceType(
      group: group,
      version: 'v1',
      kind: plural,
      plural: plural,
      namespaced: ns,
      verbs: const ['list'],
    );

final _pods = _t('', 'pods');

Map<String, dynamic> _pod({
  String phase = 'Running',
  List<Map<String, dynamic>> cs = const [],
  List<Map<String, dynamic>> init = const [],
  Map<String, dynamic> meta = const {},
  String? reason,
}) => {
  'metadata': {'name': 'p', ...meta},
  'spec': {
    'containers': [
      for (var i = 0; i < (cs.isEmpty ? 1 : cs.length); i++) {'name': 'c$i'},
    ],
  },
  'status': {
    'phase': phase,
    'reason': ?reason,
    'containerStatuses': cs,
    'initContainerStatuses': init,
  },
};

Map<String, dynamic> _c({
  bool ready = true,
  Map<String, dynamic>? state,
  Map<String, dynamic>? last,
  int restarts = 0,
}) => {
  'name': 'c',
  'ready': ready,
  'restartCount': restarts,
  'state': state ?? {'running': {}},
  'lastState': ?last,
};

void main() {
  group('statusOf pod', () {
    test('Running semua siap -> ok', () {
      final r = statusOf(_pods, _pod(cs: [_c(), _c()]));
      expect((r.text, r.severity), ('Running', RowSeverity.ok));
    });
    test('Running tapi sebagian siap -> warning', () {
      final r = statusOf(_pods, _pod(cs: [_c(), _c(ready: false)]));
      expect((r.text, r.severity), ('Running (1/2 siap)', RowSeverity.warning));
    });
    test('CrashLoopBackOff, ImagePullBackOff -> error', () {
      for (final reason in ['CrashLoopBackOff', 'ImagePullBackOff']) {
        final r = statusOf(
          _pods,
          _pod(
            cs: [
              _c(
                ready: false,
                state: {
                  'waiting': {'reason': reason},
                },
              ),
            ],
          ),
        );
        expect((r.text, r.severity), (reason, RowSeverity.error));
      }
    });
    test('OOMKilled dari lastState saat restart -> error', () {
      final r = statusOf(
        _pods,
        _pod(
          cs: [
            _c(
              ready: false,
              restarts: 3,
              state: {
                'waiting': {'reason': 'CrashLoopBackOff'},
              },
              last: {
                'terminated': {'reason': 'OOMKilled', 'exitCode': 137},
              },
            ),
          ],
        ),
      );
      expect((r.text, r.severity), ('OOMKilled', RowSeverity.error));
    });
    test('OOMKilled lama tapi sudah pulih -> ok', () {
      final r = statusOf(
        _pods,
        _pod(
          cs: [
            _c(
              restarts: 1,
              last: {
                'terminated': {'reason': 'OOMKilled'},
              },
            ),
          ],
        ),
      );
      expect(r.severity, RowSeverity.ok);
    });
    test('init container waiting dihitung', () {
      final r = statusOf(
        _pods,
        _pod(
          phase: 'Pending',
          init: [
            _c(
              ready: false,
              state: {
                'waiting': {'reason': 'CrashLoopBackOff'},
              },
            ),
          ],
        ),
      );
      expect(
        (r.text, r.severity),
        ('Init:CrashLoopBackOff', RowSeverity.error),
      );
    });
    test('Unknown (node tidak terjangkau) -> warning', () {
      final r = statusOf(_pods, _pod(phase: 'Unknown'));
      expect((r.text, r.severity), ('Unknown', RowSeverity.warning));
    });
    test('Pending -> warning; Succeeded -> neutral Completed', () {
      final p = statusOf(_pods, _pod(phase: 'Pending'));
      expect((p.text, p.severity), ('Pending', RowSeverity.warning));
      final s = statusOf(_pods, _pod(phase: 'Succeeded'));
      expect((s.text, s.severity), ('Completed', RowSeverity.neutral));
    });
    test('Terminating, Evicted, fase asing', () {
      final t = statusOf(
        _pods,
        _pod(meta: {'deletionTimestamp': '2026-01-01T00:00:00Z'}),
      );
      expect((t.text, t.severity), ('Terminating', RowSeverity.warning));
      final e = statusOf(_pods, _pod(phase: 'Failed', reason: 'Evicted'));
      expect((e.text, e.severity), ('Evicted', RowSeverity.error));
      final u = statusOf(_pods, _pod(phase: 'Weird'));
      expect((u.text, u.severity), ('Weird', RowSeverity.neutral));
    });
  });

  group('statusOf lain', () {
    test('deployment 2/3 -> warning, 3/3 -> ok', () {
      final d = _t('apps', 'deployments');
      final w = statusOf(d, {
        'spec': {'replicas': 3},
        'status': {'readyReplicas': 2},
      });
      expect((w.text, w.severity), ('2/3', RowSeverity.warning));
      final ok = statusOf(d, {
        'spec': {'replicas': 3},
        'status': {
          'readyReplicas': 3,
          'updatedReplicas': 3,
          'availableReplicas': 3,
        },
      });
      expect(ok.severity, RowSeverity.ok);
    });
    test('node NotReady / cordon', () {
      final n = _t('', 'nodes', ns: false);
      Map<String, dynamic> node(String ready, {bool cordon = false}) => {
        'spec': {if (cordon) 'unschedulable': true},
        'status': {
          'conditions': [
            {'type': 'Ready', 'status': ready},
          ],
        },
      };
      expect(statusOf(n, node('True')).severity, RowSeverity.ok);
      final nr = statusOf(n, node('False'));
      expect((nr.text, nr.severity), ('NotReady', RowSeverity.error));
      final c = statusOf(n, node('True', cordon: true));
      expect(c.text, 'Ready,SchedulingDisabled');
      expect(c.severity, RowSeverity.warning);
    });
    test('event Warning -> warning', () {
      final e = statusOf(_t('', 'events'), {
        'type': 'Warning',
        'reason': 'BackOff',
      });
      expect((e.text, e.severity), ('BackOff', RowSeverity.warning));
    });
  });

  group('formatAge', () {
    final now = DateTime.utc(2026, 12, 12, 12);
    test('batas', () {
      expect(
        formatAge(now.subtract(const Duration(days: 45, hours: 3)), now),
        '45d',
      );
      expect(
        formatAge(now.subtract(const Duration(hours: 3, minutes: 12)), now),
        '3h12m',
      );
      expect(
        formatAge(now.subtract(const Duration(minutes: 5, seconds: 9)), now),
        '5m',
      );
      expect(formatAge(now.subtract(const Duration(seconds: 20)), now), '20s');
      expect(formatAge(now, now), '0s');
      expect(formatAge(now.add(const Duration(minutes: 3)), now), '0s');
      expect(formatAge(now.subtract(const Duration(hours: 24)), now), '1d');
    });
  });

  group('columnsFor', () {
    test('judul kolom per kind', () {
      List<String> titles(KubeResourceType t) =>
          columnsFor(t).map((c) => c.title).toList();
      expect(titles(_pods), [
        'Nama',
        'Namespace',
        'Siap',
        'Status',
        'Restart',
        'Node',
        'Umur',
      ]);
      expect(titles(_t('apps', 'deployments')), [
        'Nama',
        'Namespace',
        'Siap',
        'Terbaru',
        'Tersedia',
        'Umur',
      ]);
      expect(titles(_t('', 'nodes', ns: false)), [
        'Nama',
        'Status',
        'Peran',
        'Versi',
        'Umur',
      ]);
      expect(titles(_t('', 'events')), [
        'Tipe',
        'Alasan',
        'Objek',
        'Pesan',
        'Terakhir',
      ]);
      expect(titles(_t('x.io', 'foos')), ['Nama', 'Namespace', 'Umur']);
      expect(titles(_t('x.io', 'bars', ns: false)), ['Nama', 'Umur']);
    });

    test('sel tidak pernah melempar pada objek minimal', () {
      final types = [
        _pods,
        _t('apps', 'deployments'),
        _t('apps', 'statefulsets'),
        _t('apps', 'daemonsets'),
        _t('apps', 'replicasets'),
        _t('batch', 'jobs'),
        _t('batch', 'cronjobs'),
        _t('', 'nodes', ns: false),
        _t('', 'events'),
        _t('events.k8s.io', 'events'),
        _t('', 'persistentvolumeclaims'),
        _t('x.io', 'foos'),
      ];
      for (final t in types) {
        for (final obj in <Map<String, dynamic>>[
          {
            'metadata': {'name': 'x'},
          },
          {},
          {'metadata': 'oops', 'spec': [], 'status': 5},
        ]) {
          for (final c in columnsFor(t)) {
            expect(
              () => c.cell(obj),
              returnsNormally,
              reason: '${t.plural}/${c.title}',
            );
          }
          expect(() => statusOf(t, obj), returnsNormally, reason: t.plural);
        }
      }
    });

    test('nilai sel pod', () {
      final cols = {for (final c in columnsFor(_pods)) c.title: c.cell};
      final p = _pod(cs: [_c(restarts: 2), _c(ready: false, restarts: 1)])
        ..['spec'] = {
          'nodeName': 'n1',
          'containers': [{}, {}],
        };
      (p['metadata'] as Map)['namespace'] = 'ns1';
      expect(cols['Siap']!(p), '1/2');
      expect(cols['Restart']!(p), '3');
      expect(cols['Node']!(p), 'n1');
      expect(cols['Namespace']!(p), 'ns1');
    });
  });

  group('perbaikan review', () {
    final deploy = _t('apps', 'deployments');
    Map<String, dynamic> dep({
      int replicas = 3,
      int ready = 3,
      int updated = 3,
      int avail = 3,
      bool paused = false,
      List<Map<String, dynamic>> conds = const [],
    }) => {
      'spec': {'replicas': replicas, 'paused': paused},
      'status': {
        'readyReplicas': ready,
        'updatedReplicas': updated,
        'availableReplicas': avail,
        'conditions': conds,
      },
    };

    test('CRD dengan plural sama memakai kolom & status generik', () {
      for (final (g, p) in [
        ('apps.kruise.io', 'statefulsets'),
        ('batch.volcano.sh', 'jobs'),
        ('batch.volcano.sh', 'cronjobs'),
        ('x.io', 'pods'),
        ('x.io', 'nodes'),
      ]) {
        final t = _t(g, p);
        expect(columnsFor(t).map((c) => c.title).toList(), [
          'Nama',
          'Namespace',
          'Umur',
        ]);
        final r = statusOf(t, {
          'spec': {'replicas': 3},
          'status': {'phase': 'Failed'},
        });
        expect((r.text, r.severity), ('', RowSeverity.neutral));
      }
    });

    test('deployment: updated/available kurang, deadline, paused', () {
      expect(statusOf(deploy, dep()).severity, RowSeverity.ok);
      expect(statusOf(deploy, dep(updated: 1)).severity, RowSeverity.warning);
      expect(statusOf(deploy, dep(avail: 2)).severity, RowSeverity.warning);
      final dl = statusOf(
        deploy,
        dep(
          conds: [
            {
              'type': 'Progressing',
              'status': 'False',
              'reason': 'ProgressDeadlineExceeded',
            },
          ],
        ),
      );
      expect(
        (dl.text, dl.severity),
        ('ProgressDeadlineExceeded', RowSeverity.error),
      );
      final pz = statusOf(deploy, dep(paused: true));
      expect((pz.text, pz.severity), ('Paused', RowSeverity.warning));
    });

    test('job', () {
      final j = _t('batch', 'jobs');
      Status s(Map<String, dynamic> st) => statusOf(j, {'status': st});
      expect(
        s({
          'conditions': [
            {'type': 'Complete', 'status': 'True'},
          ],
        }).severity,
        RowSeverity.ok,
      );
      expect(
        s({
          'conditions': [
            {'type': 'Failed', 'status': 'True'},
          ],
        }).severity,
        RowSeverity.error,
      );
      final su = s({
        'conditions': [
          {'type': 'Suspended', 'status': 'True'},
        ],
      });
      expect((su.text, su.severity), ('Suspended', RowSeverity.neutral));
      final rt = s({'failed': 2});
      expect(
        (rt.text, rt.severity),
        ('Retrying (2 gagal)', RowSeverity.warning),
      );
      expect(s({'active': 1}).severity, RowSeverity.neutral);
      final comp = columnsFor(j).firstWhere((c) => c.title == 'Completions');
      expect(
        comp.cell({
          'spec': {'completions': 5},
          'status': {'succeeded': 2},
        }),
        '2/5',
      );
    });

    test('cronjob, daemonset, pvc, pv, namespace', () {
      expect(
        statusOf(_t('batch', 'cronjobs'), {
          'spec': {'suspend': true},
        }).text,
        'Suspended',
      );
      expect(statusOf(_t('batch', 'cronjobs'), {}).severity, RowSeverity.ok);
      final ds = _t('apps', 'daemonsets');
      expect(
        statusOf(ds, {
          'status': {'desiredNumberScheduled': 3, 'numberReady': 2},
        }).severity,
        RowSeverity.warning,
      );
      expect(
        statusOf(ds, {
          'status': {'desiredNumberScheduled': 3, 'numberReady': 3},
        }).severity,
        RowSeverity.ok,
      );
      final pvc = _t('', 'persistentvolumeclaims');
      expect(
        statusOf(pvc, {
          'status': {'phase': 'Bound'},
        }).severity,
        RowSeverity.ok,
      );
      expect(
        statusOf(pvc, {
          'status': {'phase': 'Pending'},
        }).severity,
        RowSeverity.warning,
      );
      expect(
        statusOf(pvc, {
          'status': {'phase': 'Lost'},
        }).severity,
        RowSeverity.error,
      );
      final pv = _t('', 'persistentvolumes', ns: false);
      expect(columnsFor(pv).map((c) => c.title), contains('Status'));
      final n = _t('', 'namespaces', ns: false);
      expect(
        statusOf(n, {
          'status': {'phase': 'Terminating'},
        }).severity,
        RowSeverity.warning,
      );
      expect(
        statusOf(n, {
          'status': {'phase': 'Active'},
        }).severity,
        RowSeverity.ok,
      );
    });

    test('pod: error mengalahkan warning; Failed memakai alasan container', () {
      final r = statusOf(
        _pods,
        _pod(
          phase: 'Pending',
          cs: [
            _c(
              ready: false,
              state: {
                'waiting': {'reason': 'ContainerCreating'},
              },
            ),
            _c(
              ready: false,
              state: {
                'waiting': {'reason': 'CrashLoopBackOff'},
              },
            ),
          ],
        ),
      );
      expect((r.text, r.severity), ('CrashLoopBackOff', RowSeverity.error));
      final f = statusOf(
        _pods,
        _pod(
          phase: 'Failed',
          cs: [
            _c(
              ready: false,
              state: {
                'terminated': {'reason': 'Error', 'exitCode': 1},
              },
            ),
          ],
        ),
      );
      expect((f.text, f.severity), ('Error', RowSeverity.error));
    });

    test('sel Peran/Terbaru/Tersedia/Events', () {
      final nodes = {
        for (final c in columnsFor(_t('', 'nodes', ns: false))) c.title: c.cell,
      };
      expect(
        nodes['Peran']!({
          'metadata': {
            'labels': {
              'node-role.kubernetes.io/worker': '',
              'node-role.kubernetes.io/': '',
              'node-role.kubernetes.io/control-plane': '',
            },
          },
        }),
        'control-plane,worker',
      );
      expect(nodes['Peran']!({}), '<none>');
      final dc = {
        for (final c in columnsFor(_t('apps', 'deployments'))) c.title: c.cell,
      };
      final d = dep(updated: 2, avail: 1);
      expect(dc['Terbaru']!(d), '2');
      expect(dc['Tersedia']!(d), '1');
      expect(dc['Siap']!(d), '3/3');
      final saved = columnsClock;
      columnsClock = () => DateTime.utc(2026, 1, 1, 1);
      addTearDown(() => columnsClock = saved);
      final ec = {
        for (final c in columnsFor(_t('', 'events'))) c.title: c.cell,
      };
      final e = {
        'type': 'Warning',
        'reason': 'BackOff',
        'message': 'm',
        'involvedObject': {'kind': 'Pod', 'name': 'p1'},
        'lastTimestamp': '2026-01-01T00:00:00Z',
      };
      expect(ec['Tipe']!(e), 'Warning');
      expect(ec['Objek']!(e), 'pod/p1');
      expect(ec['Pesan']!(e), 'm');
      expect(ec['Terakhir']!(e), '1h');
    });
  });
}
