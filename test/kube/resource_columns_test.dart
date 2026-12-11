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
        'status': {'readyReplicas': 3},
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
}
