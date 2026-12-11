// Kolom tabel per tipe sumber daya + pemetaan status/severity. Murni data:
// semua nilai dihitung dari objek yang sudah ada (tanpa permintaan tambahan),
// dan semua akses bersifat null-safe agar objek ganjil tidak melempar.
import 'kube_client.dart';

enum RowSeverity { ok, warning, error, neutral }

class ResourceColumn {
  const ResourceColumn(this.title, this.width, this.cell, {this.time});

  final String title;
  final double width;
  final String Function(Map<String, dynamic>) cell;

  /// Waktu asli di balik kolom umur; dipakai untuk mengurutkan (teks umur
  /// berubah seiring jam berjalan). null = urutkan dari [cell].
  final DateTime? Function(Map<String, dynamic>)? time;
}

typedef Status = ({String text, RowSeverity severity});

/// Jam yang dipakai sel Umur/Terakhir; dapat diganti di tes.
DateTime Function() columnsClock = DateTime.now;

// --- akses aman -----------------------------------------------------------

Object? _at(Object? o, List<Object> path) {
  var cur = o;
  for (final k in path) {
    if (k is String && cur is Map) {
      cur = cur[k];
    } else if (k is int && cur is List && k >= 0 && k < cur.length) {
      cur = cur[k];
    } else {
      return null;
    }
  }
  return cur;
}

String _s(Object? o, List<Object> path, [String def = '']) {
  final v = _at(o, path);
  return v == null ? def : v.toString();
}

int _i(Object? o, List<Object> path, [int def = 0]) {
  final v = _at(o, path);
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v) ?? def;
  return def;
}

List<Map> _maps(Object? o, List<Object> path) {
  final v = _at(o, path);
  if (v is! List) return const [];
  return [
    for (final e in v)
      if (e is Map) e,
  ];
}

DateTime? _time(Object? v) => v is String ? DateTime.tryParse(v) : null;

String _ageOf(Object? v) {
  final t = _time(v);
  return t == null ? '' : formatAge(t, columnsClock());
}

String formatAge(DateTime created, DateTime now) {
  var d = now.difference(created);
  if (d.isNegative) d = Duration.zero;
  if (d.inDays >= 1) return '${d.inDays}d';
  if (d.inHours >= 1) {
    final m = d.inMinutes % 60;
    return m == 0 ? '${d.inHours}h' : '${d.inHours}h${m}m';
  }
  if (d.inMinutes >= 1) return '${d.inMinutes}m';
  return '${d.inSeconds}s';
}

// --- status -----------------------------------------------------------------

const _errorWaiting = {
  'CrashLoopBackOff',
  'ImagePullBackOff',
  'ErrImagePull',
  'ErrImageNeverPull',
  'InvalidImageName',
  'CreateContainerConfigError',
  'CreateContainerError',
  'RunContainerError',
  'StartError',
};

/// Nama kanonik tipe bawaan (cocok grup + plural), atau '' untuk CRD/tipe lain.
String _builtin(KubeResourceType t) {
  final g = t.group;
  final ok = switch (t.plural) {
    'deployments' ||
    'statefulsets' ||
    'replicasets' ||
    'daemonsets' => g == 'apps',
    'jobs' || 'cronjobs' => g == 'batch',
    'pods' ||
    'persistentvolumeclaims' ||
    'persistentvolumes' ||
    'namespaces' ||
    'nodes' => g.isEmpty,
    'events' => g.isEmpty || g == 'events.k8s.io',
    _ => false,
  };
  return ok ? t.plural : '';
}

Status _st(String text, RowSeverity s) => (text: text, severity: s);

Status statusOf(KubeResourceType t, Map<String, dynamic> obj) {
  if (_at(obj, ['metadata', 'deletionTimestamp']) != null) {
    return _st('Terminating', RowSeverity.warning);
  }
  switch (_builtin(t)) {
    case 'pods':
      return _podStatus(obj);
    case 'deployments':
      return _deploymentStatus(obj);
    case 'statefulsets' || 'replicasets':
      return _replicas(
        _i(obj, ['spec', 'replicas'], 1),
        _i(obj, ['status', 'readyReplicas']),
      );
    case 'daemonsets':
      return _replicas(
        _i(obj, ['status', 'desiredNumberScheduled']),
        _i(obj, ['status', 'numberReady']),
      );
    case 'jobs':
      return _jobStatus(obj);
    case 'cronjobs':
      return _at(obj, ['spec', 'suspend']) == true
          ? _st('Suspended', RowSeverity.neutral)
          : _st('Active', RowSeverity.ok);
    case 'nodes':
      return _nodeStatus(obj);
    case 'events':
      final warn = _s(obj, ['type']) == 'Warning';
      return _st(
        _s(obj, ['reason']),
        warn ? RowSeverity.warning : RowSeverity.neutral,
      );
    case 'persistentvolumeclaims' || 'persistentvolumes':
      return switch (_s(obj, ['status', 'phase'])) {
        'Bound' => _st('Bound', RowSeverity.ok),
        'Available' => _st('Available', RowSeverity.ok),
        'Pending' => _st('Pending', RowSeverity.warning),
        'Released' => _st('Released', RowSeverity.warning),
        'Lost' => _st('Lost', RowSeverity.error),
        'Failed' => _st('Failed', RowSeverity.error),
        final p => _st(p, RowSeverity.neutral),
      };
    case 'namespaces':
      return _s(obj, ['status', 'phase']) == 'Terminating'
          ? _st('Terminating', RowSeverity.warning)
          : _st('Active', RowSeverity.ok);
  }
  return _st('', RowSeverity.neutral);
}

Status _deploymentStatus(Map<String, dynamic> obj) {
  final desired = _i(obj, ['spec', 'replicas'], 1);
  final ready = _i(obj, ['status', 'readyReplicas']);
  final text = '$ready/$desired';
  for (final c in _maps(obj, ['status', 'conditions'])) {
    if (c['type'] == 'Progressing' &&
        c['status'] == 'False' &&
        c['reason'] == 'ProgressDeadlineExceeded') {
      return _st('ProgressDeadlineExceeded', RowSeverity.error);
    }
  }
  if (_at(obj, ['spec', 'paused']) == true) {
    return _st('Paused', RowSeverity.warning);
  }
  if (desired == 0) return _st(text, RowSeverity.neutral);
  if (ready < desired ||
      _i(obj, ['status', 'updatedReplicas']) < desired ||
      _i(obj, ['status', 'availableReplicas']) < desired) {
    return _st(text, RowSeverity.warning);
  }
  return _st(text, RowSeverity.ok);
}

Status _replicas(int desired, int ready) {
  final text = '$ready/$desired';
  if (desired == 0) return _st(text, RowSeverity.neutral);
  return _st(text, ready >= desired ? RowSeverity.ok : RowSeverity.warning);
}

Status _jobStatus(Map<String, dynamic> obj) {
  for (final c in _maps(obj, ['status', 'conditions'])) {
    if (c['status'] != 'True') continue;
    if (c['type'] == 'Complete') return _st('Complete', RowSeverity.ok);
    if (c['type'] == 'Failed') return _st('Failed', RowSeverity.error);
    if (c['type'] == 'Suspended') {
      return _st('Suspended', RowSeverity.neutral);
    }
  }
  final failed = _i(obj, ['status', 'failed']);
  if (failed > 0) {
    return _st('Retrying ($failed gagal)', RowSeverity.warning);
  }
  return _st('Running', RowSeverity.neutral);
}

Status _nodeStatus(Map<String, dynamic> obj) {
  var ready = false;
  for (final c in _maps(obj, ['status', 'conditions'])) {
    if (c['type'] == 'Ready') ready = c['status'] == 'True';
  }
  final cordon = _at(obj, ['spec', 'unschedulable']) == true;
  final base = ready ? 'Ready' : 'NotReady';
  final text = cordon ? '$base,SchedulingDisabled' : base;
  if (!ready) return _st(text, RowSeverity.error);
  return _st(text, cordon ? RowSeverity.warning : RowSeverity.ok);
}

Status _podStatus(Map<String, dynamic> obj) {
  final phase = _s(obj, ['status', 'phase']);
  if (_s(obj, ['status', 'reason']) == 'Evicted') {
    return _st('Evicted', RowSeverity.error);
  }
  if (phase == 'Succeeded') return _st('Completed', RowSeverity.neutral);

  final inits = _maps(obj, ['status', 'initContainerStatuses']);
  var initDone = 0;
  for (final c in inits) {
    final term = _at(c, ['state', 'terminated']);
    if (term is Map) {
      if (_i(term, ['exitCode']) == 0) {
        initDone++;
        continue;
      }
      final r = _s(term, ['reason'], 'Error');
      return _st('Init:$r', RowSeverity.error);
    }
    final w = _s(c, ['state', 'waiting', 'reason']);
    if (w.isNotEmpty && w != 'PodInitializing') {
      return _st(
        'Init:$w',
        _errorWaiting.contains(w) ? RowSeverity.error : RowSeverity.warning,
      );
    }
  }

  final cs = _maps(obj, ['status', 'containerStatuses']);
  Status? warn;
  String? termReason;
  for (final c in cs) {
    final waiting = _at(c, ['state', 'waiting']) != null;
    final terminated = _at(c, ['state', 'terminated']);
    final ready = c['ready'] == true;
    final lastReason = _s(c, ['lastState', 'terminated', 'reason']);
    final restarting =
        waiting ||
        terminated != null ||
        (!ready && _i(c, ['restartCount']) > 0);
    if (lastReason == 'OOMKilled' && restarting) {
      return _st('OOMKilled', RowSeverity.error);
    }
    final w = _s(c, ['state', 'waiting', 'reason']);
    if (w.isNotEmpty) {
      if (_errorWaiting.contains(w)) return _st(w, RowSeverity.error);
      warn ??= _st(w, RowSeverity.warning);
    }
    if (terminated is Map && _i(terminated, ['exitCode']) != 0) {
      final r = _s(terminated, ['reason']);
      termReason ??= r.isEmpty ? 'Error' : r;
    }
  }
  if (termReason != null && phase != 'Failed') {
    return _st(termReason, RowSeverity.error);
  }
  if (warn != null) return warn;

  if (phase == 'Failed') {
    final r = _s(obj, ['status', 'reason']);
    return _st(r.isNotEmpty ? r : (termReason ?? 'Failed'), RowSeverity.error);
  }
  if (phase == 'Pending') {
    if (inits.isNotEmpty && initDone < inits.length) {
      return _st('Init:$initDone/${inits.length}', RowSeverity.warning);
    }
    return _st('Pending', RowSeverity.warning);
  }
  if (phase == 'Running') {
    final total = _podTotal(obj);
    final ready = cs.where((c) => c['ready'] == true).length;
    if (total > 0 && ready >= total) return _st('Running', RowSeverity.ok);
    if (total == 0) return _st('Running', RowSeverity.ok);
    return _st('Running ($ready/$total siap)', RowSeverity.warning);
  }
  // Node-nya tidak bisa dihubungi; keadaan pod sebenarnya tidak diketahui.
  if (phase == 'Unknown') return _st(phase, RowSeverity.warning);
  return _st(phase.isEmpty ? 'Unknown' : phase, RowSeverity.neutral);
}

int _podTotal(Map<String, dynamic> obj) {
  final spec = _maps(obj, ['spec', 'containers']).length;
  final st = _maps(obj, ['status', 'containerStatuses']).length;
  return spec > st ? spec : st;
}

// --- kolom ------------------------------------------------------------------

String _name(Map<String, dynamic> o) => _s(o, ['metadata', 'name']);
String _ns(Map<String, dynamic> o) => _s(o, ['metadata', 'namespace']);
String _age(Map<String, dynamic> o) =>
    _ageOf(_at(o, ['metadata', 'creationTimestamp']));

DateTime? _created(Map<String, dynamic> o) =>
    _time(_at(o, ['metadata', 'creationTimestamp']));

const _cName = ResourceColumn('Nama', 280, _name);
const _cNs = ResourceColumn('Namespace', 160, _ns);
const _cAge = ResourceColumn('Umur', 70, _age, time: _created);

ResourceColumn _statusCol(KubeResourceType t) =>
    ResourceColumn('Status', 150, (o) => statusOf(t, o).text);

String _readyOf(Map<String, dynamic> o) =>
    '${_i(o, ['status', 'readyReplicas'])}/${_i(o, ['spec', 'replicas'], 1)}';

String _objectRef(Map<String, dynamic> o) {
  final ref = _at(o, ['involvedObject']) ?? _at(o, ['regarding']);
  final kind = _s(ref, ['kind']).toLowerCase();
  final name = _s(ref, ['name']);
  if (name.isEmpty) return kind;
  return kind.isEmpty ? name : '$kind/$name';
}

String _eventLast(Map<String, dynamic> o) {
  final t = eventLastTime(o);
  return t == null ? '' : formatAge(t, columnsClock());
}

/// Kapan event terakhir terjadi.
DateTime? eventLastTime(Map<String, dynamic> o) {
  for (final p in const [
    ['series', 'lastObservedTime'],
    ['lastTimestamp'],
    ['deprecatedLastTimestamp'],
    ['eventTime'],
    ['metadata', 'creationTimestamp'],
  ]) {
    final t = _time(_at(o, p));
    if (t != null) return t;
  }
  return null;
}

List<ResourceColumn> columnsFor(KubeResourceType t) {
  final nsCols = t.namespaced ? [_cNs] : <ResourceColumn>[];
  switch (_builtin(t)) {
    case 'pods':
      return [
        _cName,
        _cNs,
        ResourceColumn('Siap', 60, (o) {
          final ready = _maps(o, [
            'status',
            'containerStatuses',
          ]).where((c) => c['ready'] == true).length;
          return '$ready/${_podTotal(o)}';
        }),
        _statusCol(t),
        ResourceColumn('Restart', 70, (o) {
          var n = 0;
          for (final c in _maps(o, ['status', 'containerStatuses'])) {
            n += _i(c, ['restartCount']);
          }
          return '$n';
        }),
        ResourceColumn('Node', 180, (o) => _s(o, ['spec', 'nodeName'])),
        _cAge,
      ];
    case 'deployments':
      return [
        _cName,
        ...nsCols,
        const ResourceColumn('Siap', 70, _readyOf),
        ResourceColumn(
          'Terbaru',
          80,
          (o) => '${_i(o, ['status', 'updatedReplicas'])}',
        ),
        ResourceColumn(
          'Tersedia',
          80,
          (o) => '${_i(o, ['status', 'availableReplicas'])}',
        ),
        _cAge,
      ];
    case 'statefulsets' || 'replicasets':
      return [
        _cName,
        ...nsCols,
        const ResourceColumn('Siap', 70, _readyOf),
        _cAge,
      ];
    case 'daemonsets':
      return [
        _cName,
        ...nsCols,
        ResourceColumn(
          'Siap',
          70,
          (o) =>
              '${_i(o, ['status', 'numberReady'])}/'
              '${_i(o, ['status', 'desiredNumberScheduled'])}',
        ),
        _cAge,
      ];
    case 'jobs':
      return [
        _cName,
        ...nsCols,
        ResourceColumn(
          'Completions',
          100,
          (o) =>
              '${_i(o, ['status', 'succeeded'])}/'
              '${_i(o, ['spec', 'completions'], 1)}',
        ),
        _statusCol(t),
        _cAge,
      ];
    case 'cronjobs':
      return [
        _cName,
        ...nsCols,
        ResourceColumn('Jadwal', 130, (o) => _s(o, ['spec', 'schedule'])),
        _statusCol(t),
        _cAge,
      ];
    case 'nodes':
      return [
        _cName,
        _statusCol(t),
        ResourceColumn('Peran', 140, (o) {
          final roles = <String>[];
          final labels = _at(o, ['metadata', 'labels']);
          if (labels is Map) {
            for (final k in labels.keys) {
              final key = '$k';
              const prefix = 'node-role.kubernetes.io/';
              if (key.startsWith(prefix) && key.length > prefix.length) {
                roles.add(key.substring(prefix.length));
              }
            }
          }
          roles.sort();
          return roles.isEmpty ? '<none>' : roles.join(',');
        }),
        ResourceColumn(
          'Versi',
          110,
          (o) => _s(o, ['status', 'nodeInfo', 'kubeletVersion']),
        ),
        _cAge,
      ];
    case 'events':
      return [
        ResourceColumn('Tipe', 80, (o) => _s(o, ['type'])),
        ResourceColumn('Alasan', 160, (o) => _s(o, ['reason'])),
        ResourceColumn('Objek', 260, _objectRef),
        ResourceColumn(
          'Pesan',
          420,
          (o) => _s(o, ['message']).isNotEmpty
              ? _s(o, ['message'])
              : _s(o, ['note']),
        ),
        const ResourceColumn(
          'Terakhir',
          80,
          _eventLast,
          time: eventLastTime,
        ),
      ];
    case 'persistentvolumeclaims' || 'persistentvolumes':
      return [_cName, ...nsCols, _statusCol(t), _cAge];
  }
  return [_cName, ...nsCols, _cAge];
}
