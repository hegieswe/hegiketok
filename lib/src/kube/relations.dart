// Relasi antar-objek untuk panel detail: pemilik (dari `ownerReferences`) dan
// turunan (Deployment → ReplicaSet → Pod, Service → Pod lewat `spec.selector`,
// Ingress/Route → Service).
//
// Turunan hanya dicari di namespace objek, dengan `labelSelector` bila ada,
// dan paling banyak [kRelationScanLimit] objek per relasi — tidak pernah LIST
// se-cluster. Satu relasi yang ditolak (403/404) tidak menggagalkan yang lain.
import 'kube_client.dart';
import 'kube_errors.dart';
import 'resource_columns.dart';

/// Objek yang dibaca paling banyak untuk satu relasi.
const kRelationScanLimit = 2000;

/// Objek yang ditampilkan paling banyak untuk satu relasi.
const kRelationShowLimit = 200;

const _pageSize = 500;

/// Rujukan ke objek lain yang berhubungan.
class RelatedRef {
  const RelatedRef({
    required this.type,
    required this.namespace,
    required this.name,
    required this.relation,
    this.status,
    this.uid = '',
  });

  final KubeResourceType type;

  /// '' untuk tipe cluster-scoped.
  final String namespace;
  final String name;

  /// Hubungannya dengan objek asal, mis. `Pemilik`.
  final String relation;

  /// Status saat relasi dibaca; null bila objeknya tidak ikut dibaca.
  final Status? status;

  /// uid objek yang dimaksud; '' bila tidak diketahui (dirujuk lewat nama).
  final String uid;

  @override
  bool operator ==(Object other) =>
      other is RelatedRef &&
      other.type == type &&
      other.namespace == namespace &&
      other.name == name &&
      other.relation == relation;

  @override
  int get hashCode => Object.hash(type, namespace, name, relation);

  @override
  String toString() => '$relation: $type $namespace/$name';
}

/// Satu kelompok turunan (mis. semua Pod), atau alasan ia tidak tersedia.
class RelationGroup {
  const RelationGroup(
    this.title, {
    this.refs = const [],
    this.failure,
    this.truncated = false,
  });

  final String title;
  final List<RelatedRef> refs;
  final KubeFailure? failure;

  /// Masih ada objek lain yang tidak dibaca / ditampilkan.
  final bool truncated;
}

// --- Akses aman -------------------------------------------------------------

Map<String, dynamic> _map(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : const {};

List<Map<String, dynamic>> _maps(Object? v) => [
  if (v is List)
    for (final e in v)
      if (e is Map) e.cast<String, dynamic>(),
];

String _str(Object? v) => v is String ? v : '';

Map<String, dynamic> _meta(Map<String, dynamic> o) => _map(o['metadata']);

String _groupOf(Object? apiVersion) {
  final s = _str(apiVersion);
  final i = s.indexOf('/');
  return i < 0 ? '' : s.substring(0, i);
}

/// Tipe untuk `apiVersion` + `kind`. Dicocokkan lewat grup dan kind; versinya
/// boleh berbeda (discovery hanya menyimpan versi pilihan tiap grup).
KubeResourceType? typeFor(KubeDiscovery d, Object? apiVersion, Object? kind) {
  final group = _groupOf(apiVersion);
  for (final t in d.types) {
    if (t.group == group && t.kind == kind) return t;
  }
  return null;
}

// --- Pemilik ----------------------------------------------------------------

/// Pemilik [obj]. Yang tipenya tidak ada di discovery: [unresolvedOwnersOf].
List<RelatedRef> ownersOf(Map<String, dynamic> obj, KubeDiscovery d) {
  final meta = _meta(obj);
  final out = <RelatedRef>[];
  for (final o in _maps(meta['ownerReferences'])) {
    final name = _str(o['name']);
    final type = typeFor(d, o['apiVersion'], o['kind']);
    if (name.isEmpty || type == null) continue;
    out.add(
      RelatedRef(
        type: type,
        namespace: type.namespaced ? _str(meta['namespace']) : '',
        name: name,
        relation: 'Pemilik',
        uid: _str(o['uid']),
      ),
    );
  }
  return out;
}

/// Pemilik [obj] yang tipenya tidak ada di discovery, jadi tidak bisa dibuka.
List<({String apiVersion, String kind, String name})> unresolvedOwnersOf(
  Map<String, dynamic> obj,
  KubeDiscovery d,
) => [
  for (final o in _maps(_meta(obj)['ownerReferences']))
    if (_str(o['name']).isNotEmpty &&
        typeFor(d, o['apiVersion'], o['kind']) == null)
      (
        apiVersion: _str(o['apiVersion']),
        kind: _str(o['kind']),
        name: _str(o['name']),
      ),
];

// --- Turunan ----------------------------------------------------------------

/// `labelSelector` API dari `LabelSelector` (`matchLabels` +
/// `matchExpressions`); null bila kosong.
String? labelSelectorOf(Object? selector) {
  final s = _map(selector);
  final parts = <String>[
    for (final e in _map(s['matchLabels']).entries) '${e.key}=${e.value}',
  ];
  for (final e in _maps(s['matchExpressions'])) {
    final key = e['key'];
    final values = (e['values'] as List? ?? const []).join(',');
    switch (e['operator']) {
      case 'In':
        parts.add('$key in ($values)');
      case 'NotIn':
        parts.add('$key notin ($values)');
      case 'Exists':
        parts.add('$key');
      case 'DoesNotExist':
        parts.add('!$key');
    }
  }
  return parts.isEmpty ? null : parts.join(',');
}

String? _mapSelector(Object? labels) =>
    labelSelectorOf({'matchLabels': _map(labels)});

/// Nama Service yang dituju Ingress (termasuk bentuk `serviceName` lama).
Iterable<String> _ingressServices(Map<String, dynamic> obj) sync* {
  String name(Object? backend) {
    final b = _map(backend);
    final n = _str(_map(b['service'])['name']);
    return n.isEmpty ? _str(b['serviceName']) : n;
  }

  final spec = _map(obj['spec']);
  yield name(spec['defaultBackend'] ?? spec['backend']);
  for (final r in _maps(spec['rules'])) {
    for (final p in _maps(_map(r['http'])['paths'])) {
      yield name(p['backend']);
    }
  }
}

Iterable<String> _routeServices(Map<String, dynamic> obj) sync* {
  final spec = _map(obj['spec']);
  for (final t in [_map(spec['to']), ..._maps(spec['alternateBackends'])]) {
    if ((t['kind'] ?? 'Service') == 'Service') yield _str(t['name']);
  }
}

class _Cancelled implements Exception {}

/// Turunan [obj] per kelompok. [obj] wajib membawa `apiVersion` dan `kind`.
///
/// Kegagalan satu kelompok dicatat di [RelationGroup.failure]. Bila
/// [cancelled] menjadi true, halaman berikutnya tidak diminta dan hasilnya
/// daftar kosong.
Future<List<RelationGroup>> childGroups(
  KubeClient c,
  KubeDiscovery d,
  Map<String, dynamic> obj, {
  bool Function()? cancelled,
}) async {
  final ns = _str(_meta(obj)['namespace']);
  // Tanpa namespace, LIST akan menjangkau seluruh cluster.
  if (ns.isEmpty) return const [];
  final uid = _str(_meta(obj)['uid']);
  final spec = _map(obj['spec']);

  /// Baca satu relasi; [uids] null = selector saja sudah menentukan.
  /// Mengembalikan kelompoknya dan uid semua objek yang cocok.
  Future<(RelationGroup, Set<String>)> read(
    String title,
    String group,
    String plural, {
    required String relation,
    String? selector,
    Set<String>? uids,
  }) async {
    final type = d.byPlural(group, plural);
    if (type == null) {
      return (
        RelationGroup(
          title,
          failure: KubeFailure(
            KubeFailureKind.tooOld,
            'Jenis $title tidak tersedia di cluster ini.',
          ),
        ),
        <String>{},
      );
    }
    final found = <(RelatedRef, int)>[];
    final foundUids = <String>{};
    var scanned = 0;
    var truncated = false;
    try {
      await for (final page in c.listPages(
        type,
        namespace: ns,
        limit: _pageSize,
        labelSelector: selector,
      )) {
        if (cancelled?.call() ?? false) throw _Cancelled();
        for (final o in page.items) {
          final m = _meta(o);
          if (uids != null &&
              !_maps(m['ownerReferences'])
                  .any((r) => uids.contains(r['uid']))) {
            continue;
          }
          final name = _str(m['name']);
          if (name.isEmpty) continue;
          foundUids.add(_str(m['uid']));
          final status = statusOf(type, o);
          found.add((
            RelatedRef(
              type: type,
              namespace: ns,
              name: name,
              relation: relation,
              status: status,
              uid: _str(m['uid']),
            ),
            switch (status.severity) {
              RowSeverity.error => 0,
              RowSeverity.warning => 1,
              RowSeverity.ok => 2,
              RowSeverity.neutral => 3,
            },
          ));
        }
        scanned += page.items.length;
        if (!page.last && scanned >= kRelationScanLimit) {
          truncated = true;
          break;
        }
      }
    } on KubeFailure catch (e) {
      return (RelationGroup(title, failure: e), <String>{});
    }
    // Yang bermasalah dulu, lalu nama.
    found.sort((a, b) {
      final s = a.$2.compareTo(b.$2);
      return s != 0 ? s : a.$1.name.compareTo(b.$1.name);
    });
    return (
      RelationGroup(
        title,
        refs: [for (final f in found.take(kRelationShowLimit)) f.$1],
        truncated: truncated || found.length > kRelationShowLimit,
      ),
      foundUids,
    );
  }

  Future<List<RelationGroup>> owned(
    String title,
    String group,
    String plural,
    String? selector,
  ) async {
    if (uid.isEmpty) return const [];
    final (g, _) = await read(
      title,
      group,
      plural,
      relation: 'Turunan',
      selector: selector,
      uids: {uid},
    );
    return [g];
  }

  /// Deployment/DeploymentConfig: pengendali perantara, lalu Pod miliknya.
  Future<List<RelationGroup>> rollout(
    String title,
    String group,
    String plural,
    String? selector,
  ) async {
    if (uid.isEmpty) return const [];
    final (mid, uids) = await read(
      title,
      group,
      plural,
      relation: 'Turunan',
      selector: selector,
      uids: {uid},
    );
    if (mid.failure != null) {
      // Tanpa perantaranya, kepemilikan Pod tidak bisa dipastikan.
      return [mid, RelationGroup('Pod', failure: mid.failure)];
    }
    if (uids.isEmpty) return [mid, const RelationGroup('Pod')];
    final (pods, _) = await read(
      'Pod',
      '',
      'pods',
      relation: 'Turunan',
      selector: selector,
      uids: uids,
    );
    return [mid, pods];
  }

  List<RelationGroup> services(Iterable<String> names) {
    final type = d.byPlural('', 'services');
    return [
      RelationGroup(
        'Service',
        failure: type == null
            ? KubeFailure(
                KubeFailureKind.tooOld,
                'Jenis Service tidak tersedia di cluster ini.',
              )
            : null,
        refs: [
          if (type != null)
            for (final n in {...names})
              if (n.isNotEmpty)
                RelatedRef(
                  type: type,
                  namespace: ns,
                  name: n,
                  relation: 'Tujuan',
                ),
        ],
      ),
    ];
  }

  try {
    switch ((_groupOf(obj['apiVersion']), obj['kind'])) {
      case ('networking.k8s.io' || 'extensions', 'Ingress'):
        return services(_ingressServices(obj));
      case ('route.openshift.io', 'Route'):
        return services(_routeServices(obj));
      case ('', 'Service'):
        final selector = _mapSelector(spec['selector']);
        // Selector kosong berarti "tidak memilih apa pun", bukan "semua".
        if (selector == null || spec['type'] == 'ExternalName') return const [];
        final (pods, _) = await read(
          'Pod',
          '',
          'pods',
          relation: 'Dipilih selector',
          selector: selector,
        );
        return [pods];
      case ('apps', 'Deployment'):
        return await rollout(
          'ReplicaSet',
          'apps',
          'replicasets',
          labelSelectorOf(spec['selector']),
        );
      case ('apps.openshift.io', 'DeploymentConfig'):
        return await rollout(
          'ReplicationController',
          '',
          'replicationcontrollers',
          // Selector DeploymentConfig bisa diubah; RC lama memakai yang lama.
          null,
        );
      case ('apps', 'ReplicaSet' || 'StatefulSet' || 'DaemonSet') ||
          ('batch', 'Job'):
        return await owned(
          'Pod',
          '',
          'pods',
          labelSelectorOf(spec['selector']),
        );
      case ('', 'ReplicationController'):
        return await owned('Pod', '', 'pods', _mapSelector(spec['selector']));
      case ('batch', 'CronJob'):
        // Label jobTemplate bisa berubah (mis. helm.sh/chart) sedangkan Job
        // lama membawa label lama; hanya uid pemilik yang menentukan.
        return await owned('Job', 'batch', 'jobs', null);
    }
  } on _Cancelled {
    // Pemanggil sudah pergi.
  }
  return const [];
}

/// Semua turunan [obj] (lihat [childGroups]) dalam satu daftar. Melempar
/// [KubeFailure] hanya bila tidak ada yang bisa dibaca sama sekali.
Future<List<RelatedRef>> childrenOf(
  KubeClient c,
  KubeDiscovery d,
  Map<String, dynamic> obj,
) async {
  final groups = await childGroups(c, d, obj);
  final refs = [for (final g in groups) ...g.refs];
  if (refs.isEmpty) {
    for (final g in groups) {
      if (g.failure != null) throw g.failure!;
    }
  }
  return refs;
}
