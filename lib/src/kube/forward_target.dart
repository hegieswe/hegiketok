// Tujuan port-forward: membaca port dari objeknya, dan memilih pod di balik
// Service atau workload dari data hidup. Daftar yang tidak lagi dipantau
// dimuat ulang dulu, dan tidak dipakai bila itu gagal.
//
// Bagian dari `port_forwarder.dart`, supaya [ForwardTarget] tetap hanya bisa
// dibuat oleh [KubeForwardManager.resolve].
part of 'port_forwarder.dart';

/// Jarak terpendek antara dua percobaan memuat ulang daftar yang gagal.
const _reloadGap = Duration(seconds: 2);

/// Daftar yang tidak sedang dipantau hanya dipercaya selama ini.
const _freshList = Duration(seconds: 2);

/// Belum ada pod siap: bisa pulih sendiri.
class _NoReadyPod extends ForwardRefused {
  const _NoReadyPod(super.reason);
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

/// Teks yang mungkin berasal dari server: satu baris, tanpa karakter kontrol.
String _clean(String s, [int max = 400]) {
  final t = sanitizeLogText(s.replaceAll(RegExp(r'\s+'), ' ')).trim();
  return t.length <= max ? t : '${String.fromCharCodes(t.runes.take(max))}…';
}

// --- Port -------------------------------------------------------------------

/// Port tujuan: nomor, atau nama yang dicari di tiap pod.
@immutable
class ForwardPort {
  const ForwardPort(int this.number) : name = null;
  const ForwardPort.named(String this.name) : number = null;

  final int? number;
  final String? name;

  @override
  bool operator ==(Object other) =>
      other is ForwardPort && other.number == number && other.name == name;

  @override
  int get hashCode => Object.hash(number, name);

  @override
  String toString() => name ?? '$number';
}

/// Port yang dinyatakan di objeknya. Pod bisa saja mendengarkan di port lain.
@immutable
class DeclaredPort {
  const DeclaredPort(this.number, {this.name, this.protocol = 'TCP'});

  final int number;
  final String? name;
  final String protocol;

  /// Port-forward hanya mengenal TCP.
  bool get forwardable => protocol == 'TCP';
}

DeclaredPort? _declared(Map<String, dynamic> p, String numberKey) {
  final n = p[numberKey];
  if (n is! int) return null;
  final name = _str(p['name']);
  final protocol = _str(p['protocol']);
  return DeclaredPort(
    n,
    name: name.isEmpty ? null : name,
    protocol: protocol.isEmpty ? 'TCP' : protocol,
  );
}

List<DeclaredPort> _containerPorts(Map<String, dynamic> podSpec) => [
  for (final c in [
    ..._maps(podSpec['containers']),
    // Sidecar: init container yang terus berjalan.
    for (final i in _maps(podSpec['initContainers']))
      if (i['restartPolicy'] == 'Always') i,
  ])
    for (final p in _maps(c['ports'])) ?_declared(p, 'containerPort'),
];

const _services = 'Service';
const _kinds = {
  'Pod': '',
  _services: '',
  'Deployment': 'apps',
  'StatefulSet': 'apps',
  'DaemonSet': 'apps',
  'ReplicaSet': 'apps',
};

/// Port yang dinyatakan [object] (port Service, atau port container di pod
/// atau template workload), untuk ditawarkan ke pengguna.
List<DeclaredPort> declaredPorts(
  KubeResourceType type,
  Map<String, dynamic> object,
) {
  final spec = _map(object['spec']);
  return switch (type.kind) {
    _services => [
      for (final p in _maps(spec['ports'])) ?_declared(p, 'port'),
    ],
    'Pod' => _containerPorts(spec),
    _ => _containerPorts(_map(_map(spec['template'])['spec'])),
  };
}

/// Port TCP [port] di [declared]; null bila tidak dinyatakan.
DeclaredPort? _tcpPort(
  List<DeclaredPort> declared,
  ForwardPort port,
  String where,
) {
  DeclaredPort? other;
  for (final d in declared) {
    if (port.name != null ? d.name != port.name : d.number != port.number) {
      continue;
    }
    if (d.forwardable) return d;
    other ??= d;
  }
  if (other == null) return null;
  throw ForwardRefused(
    'Port $port di $where memakai ${_clean(other.protocol, 10)}; port-forward '
    'hanya bisa untuk TCP.',
  );
}

/// Nomor [port] di pod berspesifikasi [podSpec].
int _podPort(Map<String, dynamic> podSpec, ForwardPort port, String where) {
  final found = _tcpPort(_containerPorts(podSpec), port, where);
  return found?.number ??
      port.number ??
      (throw ForwardRefused('Port bernama "$port" tidak ada di $where.'));
}

/// (nomor port Service, port di pod) untuk [port] di Service [service].
(int, ForwardPort) _servicePort(
  Map<String, dynamic> service,
  ForwardPort port,
) {
  final spec = _map(service['spec']);
  final where = 'Service ${_meta(service)['name']}';
  if (spec['type'] == 'ExternalName') {
    throw ForwardRefused(
      '$where hanya menunjuk ke nama di luar cluster (ExternalName), jadi '
      'tidak punya pod untuk diteruskan.',
    );
  }
  final ports = _maps(spec['ports']);
  final found = _tcpPort(
    [for (final p in ports) ?_declared(p, 'port')],
    port,
    where,
  );
  if (found == null) throw ForwardRefused('Port $port tidak ada di $where.');
  if (_map(spec['selector']).isEmpty) {
    throw ForwardRefused(
      '$where tidak punya selector, jadi pod tujuannya tidak bisa '
      'ditentukan. Buka port-forward langsung dari pod-nya.',
    );
  }
  final raw = ports.firstWhere(
    (p) =>
        p['port'] == found.number &&
        (_str(p['protocol']).isEmpty || p['protocol'] == 'TCP'),
  )['targetPort'];
  return (
    found.number,
    switch (raw) {
      final int n when n > 0 => ForwardPort(n),
      final String s when s.isNotEmpty => switch (int.tryParse(s)) {
        final n? => ForwardPort(n),
        _ => ForwardPort.named(s),
      },
      _ => ForwardPort(found.number),
    },
  );
}

// --- Target -----------------------------------------------------------------

/// Tujuan yang sudah diperiksa, dari [KubeForwardManager.resolve].
class ForwardTarget {
  ForwardTarget._({
    required this.type,
    required this.namespace,
    required this.name,
    required this.uid,
    required this.port,
    required this._object,
    required this._route,
    required this.preferredLocalPort,
    this.pod,
    this.podPort,
    this.readyPods = 0,
    this.warning,
  });

  static bool supports(KubeResourceType type) =>
      _kinds[type.kind] == type.group;

  final KubeResourceType type;
  final String namespace;
  final String name;
  final String uid;

  /// Yang diminta: port Service, atau port pod.
  final ForwardPort port;
  final Map<String, dynamic> _object;
  final Object _route;

  /// Nama [port] menurut objeknya, untuk menebak isinya; null bila tidak ada.
  String? get portName =>
      port.name ??
      declaredPorts(type, _object)
          .where((p) => p.forwardable && p.number == port.number)
          .firstOrNull
          ?.name;

  /// Port lokal yang dicoba lebih dulu bila pengguna tidak memilih.
  final int preferredLocalPort;

  /// Pod dan port yang akan dipakai bila dibuka sekarang; null bila belum
  /// ada pod siap. Untuk Service dan workload bisa berganti nanti.
  final String? pod;
  final int? podPort;
  final int readyPods;

  /// Bisa dibuka, tetapi belum akan berfungsi; null bila tidak ada masalah.
  final String? warning;

  bool get isPod => type.kind == 'Pod';

  /// Target untuk `KubeAccess.request`.
  String get grantTarget => forwardTarget(namespace, type.kind, name);

  @override
  String toString() => '${type.kind} $namespace/$name:$port';
}

typedef _Pick = ({String name, String uid, int port});

/// Pod di balik satu Service atau workload, dipantau langsung.
class _Backends {
  /// [onGone] dipanggil paling banyak sekali, bila objek yang disetujui sudah
  /// dihapus atau diganti.
  _Backends(
    this._client, {
    required this.type,
    required this.namespace,
    required this.name,
    required this.uid,
    required this.port,
    required this._object,
    this.onGone,
  }) {
    _source = _open(
      type.group,
      type.plural,
      fieldSelector: 'metadata.name=$name',
    );
    if (type.kind == 'Deployment') {
      _owners = _open('apps', 'replicasets', labelSelector: _wanted);
    }
    _syncPods();
  }

  final KubeClient _client;
  final KubeResourceType type;
  final String namespace;
  final String name;
  final String uid;
  final ForwardPort port;
  final void Function(String reason)? onGone;

  /// Service atau workload-nya, yang terbaru.
  Map<String, dynamic> _object;
  late final ResourceStore _source;
  ResourceStore? _owners;
  ResourceStore? _pods;
  String? _selector;
  var _changed = Completer<void>();

  /// Sejak percobaan terakhir memuat ulang, dan sejak LIST terakhir selesai.
  final _reloads = Expando<Stopwatch>();
  final _lists = Expando<(DateTime, Stopwatch)>();

  /// [settle] yang sedang menunggu; selesai = berhenti menunggu.
  final _waiting = <Completer<void>>{};

  /// Kenapa objek yang disetujui sudah tidak ada; null selama masih ada.
  String? _gone;
  bool _disposed = false;

  String get _what => '${type.kind} $name';

  String? get _wanted {
    final selector = _map(_object['spec'])['selector'];
    return labelSelectorOf(
      type.kind == _services ? {'matchLabels': selector} : selector,
    );
  }

  ResourceStore _open(
    String group,
    String plural, {
    String? labelSelector,
    String? fieldSelector,
  }) {
    final s = ResourceStore(
      _client,
      KubeResourceType(
        group: group,
        version: 'v1',
        kind: '',
        plural: plural,
        namespaced: true,
      ),
      namespaces: {namespace},
      labelSelector: labelSelector,
      fieldSelector: fieldSelector,
    );
    s.addListener(_onStore);
    unawaited(s.start());
    return s;
  }

  void _syncPods() {
    final wanted = _wanted;
    if (_pods != null && wanted == _selector) return;
    final old = _pods;
    old?.removeListener(_onStore);
    // Bisa dipanggil dari pemberitahuan [old] sendiri, dan di tengah itu ia
    // tidak boleh dibuang.
    if (old != null) scheduleMicrotask(old.dispose);
    _selector = wanted;
    // Tanpa selector, LIST akan memuat semua pod di namespace.
    _pods = wanted == null ? null : _open('', 'pods', labelSelector: wanted);
  }

  void _close(ResourceStore? s) {
    s
      ?..removeListener(_onStore)
      ..dispose();
  }

  void _onStore() {
    if (_disposed) return;
    _needed.forEach(_listAge);
    // Selama [_getOnly], isi daftarnya lebih lama dari yang dibaca GET.
    if (_source.listedAt != null && !_getOnly) {
      _adopt(_source.find(namespace, name));
    }
    final c = _changed;
    _changed = Completer();
    c.complete();
  }

  /// [now]: objeknya menurut server saat ini; null = tidak ada.
  void _adopt(Map<String, dynamic>? now) {
    if (_gone != null) return;
    if (now != null && _meta(now)['uid'] == uid) {
      _object = now;
      _syncPods();
      return;
    }
    final reason = _gone = now == null
        ? '$_what sudah dihapus, jadi port-forward dihentikan.'
        : '$_what sudah diganti yang baru bernama sama, jadi port-forward '
              'dihentikan. Buka lagi bila yang baru yang dimaksud.';
    // Store tidak boleh dibuang di tengah pemberitahuannya sendiri.
    scheduleMicrotask(() {
      if (!_disposed) onGone?.call(reason);
    });
  }

  /// Yang wajib terbaca.
  Iterable<ResourceStore> get _needed => [
    if (!_getOnly) _source,
    ?_owners,
    ?_pods,
  ];

  /// Akunnya tidak boleh mendaftar jenis objek ini, sejak awal atau sejak
  /// LIST terakhir. GET sudah dipakai saat targetnya diperiksa, jadi objeknya
  /// dibaca dengan itu tiap koneksi ([_readSource]).
  bool get _getOnly =>
      _listFailed(_source) &&
      _source.failure!.kind == KubeFailureKind.forbidden;

  /// Sejak LIST terakhir [s] selesai, dengan jam yang tidak bisa mundur.
  Duration? _listAge(ResourceStore s) {
    final at = s.listedAt;
    if (at == null) return null;
    var seen = _lists[s];
    if (!identical(seen?.$1, at)) {
      _lists[s] = seen = (at, Stopwatch()..start());
    }
    return seen!.$2.elapsed;
  }

  /// Isi [s] adalah keadaan cluster saat ini: sedang dipantau, atau baru saja
  /// didaftar. Persetujuannya untuk pod yang melayani target SEKARANG, jadi
  /// daftar yang lebih lama tidak boleh dipakai memilih pod.
  bool _current(ResourceStore s) {
    final age = _listAge(s);
    return age != null && (s.live || age < _freshList);
  }

  /// LIST terakhir gagal (bukan hanya WATCH-nya).
  static bool _listFailed(ResourceStore s) =>
      !s.loading && !s.complete && s.failure != null;

  bool _pending(ResourceStore s) => s.loading
      ? s.failure != null || !_current(s)
      : s.listedAt == null && s.failure == null;

  /// Kenapa pod-nya tidak bisa diketahui; null bila bisa, atau belum pasti.
  KubeFailure? get failure {
    for (final s in _needed) {
      if (_listFailed(s) ||
          (!s.loading && s.failure != null && !_current(s))) {
        return s.failure;
      }
    }
    return null;
  }

  /// Pastikan semuanya terbaca dan [_current], paling lama [limit]. Store
  /// tidak mengulang sendiri LIST yang gagal atau WATCH yang ditolak.
  Future<void> settle(Duration limit) async {
    final late = Completer<void>();
    _waiting.add(late);
    final timer = Timer(limit, late.complete);
    final tried = <ResourceStore>{};
    var read = false;
    try {
      while (!_disposed && !late.isCompleted && _gone == null) {
        for (final s in _needed.toList()) {
          if (s.loading || _pending(s)) continue;
          if (_listFailed(s)) {
            final since = _reloads[s];
            if (since != null && since.elapsed < _reloadGap) continue;
            if (!tried.add(s)) continue;
          } else if (_current(s)) {
            continue;
          }
          _reloads[s] = Stopwatch()..start();
          unawaited(s.retry());
        }
        if (_getOnly && !read) {
          read = true;
          await _readSource(late);
        } else if (_needed.any(_pending)) {
          await Future.any([_changed.future, late.future]);
        } else {
          return;
        }
      }
    } finally {
      timer.cancel();
      _waiting.remove(late);
    }
  }

  Future<void> _readSource(Completer<void> cancel) async {
    Map<String, dynamic>? now;
    try {
      now = await _client.getJson(
        type.path(namespace: namespace, name: name),
        cancel: cancel.future,
      );
    } catch (e) {
      if (_disposed) return;
      final f = describeKubeError(e);
      if (f.kind != KubeFailureKind.notFound) {
        throw ForwardRefused(
          '$_what tidak bisa dibaca. '
          '${cancel.isCompleted ? 'Server tidak menjawab.' : f.full}',
        );
      }
    }
    if (!_disposed) _adopt(now);
  }

  static bool _ready(Map<String, dynamic> pod) {
    if (_meta(pod)['deletionTimestamp'] != null) return false;
    final status = _map(pod['status']);
    return status['phase'] == 'Running' &&
        _maps(status['conditions'])
            .any((c) => c['type'] == 'Ready' && c['status'] == 'True');
  }

  /// Pod siap milik target ini.
  List<Map<String, dynamic>> ready() {
    final Set<Object?>? owners;
    switch (type.kind) {
      case _services:
        owners = null;
      case 'Deployment':
        owners = {
          for (final rs in _owners!.items)
            if (_ownedBy(rs, {uid})) _meta(rs)['uid'],
        };
      default:
        owners = {uid};
    }
    return [
      for (final p in _pods?.items ?? const <Map<String, dynamic>>[])
        if (_ready(p) && (owners == null || _ownedBy(p, owners))) p,
    ];
  }

  static bool _ownedBy(Map<String, dynamic> o, Set<Object?> uids) =>
      _maps(_meta(o)['ownerReferences']).any((r) => uids.contains(r['uid']));

  /// Pod untuk koneksi berikutnya: [current] selama ia masih siap (seperti
  /// kubectl, supaya satu peramban tidak berpindah-pindah pod), dan [avoid]
  /// hanya bila tidak ada yang lain. Melempar [ForwardRefused].
  _Pick pick({String? current, String? avoid}) {
    final gone = _gone;
    if (gone != null) throw ForwardRefused(gone);
    final f = failure;
    if (f != null) {
      throw ForwardRefused('Pod untuk $_what tidak bisa dibaca. ${f.full}');
    }
    final wanted = type.kind == _services
        ? _servicePort(_object, port).$2
        : port;
    if (_disposed || _needed.any(_pending)) {
      throw _NoReadyPod(
        'Daftar pod untuk $_what belum termuat. Coba lagi sebentar.',
      );
    }
    final pods = ready();
    if (pods.isEmpty) {
      throw _NoReadyPod(
        'Belum ada pod siap untuk $_what. Port-forward berfungsi begitu ada '
        'pod yang siap.',
      );
    }
    _Pick? best;
    var bestRank = -1;
    ForwardRefused? problem;
    for (final p in pods) {
      final podName = _str(_meta(p)['name']);
      final podUid = _str(_meta(p)['uid']);
      final int number;
      try {
        // Nomor dari Service sudah pasti TCP, apa pun yang ditulis pod-nya.
        number = type.kind == _services && wanted.number != null
            ? wanted.number!
            : _podPort(_map(p['spec']), wanted, 'pod $podName');
      } on ForwardRefused catch (e) {
        problem ??= e;
        continue;
      }
      final rank = podUid == avoid ? 0 : (podUid == current ? 2 : 1);
      if (rank > bestRank) {
        bestRank = rank;
        best = (name: podName, uid: podUid, port: number);
      }
    }
    return best ?? (throw problem!);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    [_source, _owners, _pods].forEach(_close);
    _changed.complete();
    for (final c in _waiting) {
      if (!c.isCompleted) c.complete();
    }
  }
}
