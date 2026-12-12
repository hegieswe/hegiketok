// Port-forward ke pod, Service, atau workload lewat kanal WebSocket. Tanpa UI.
//
// - Satu persetujuan pengguna = satu pendengar di 127.0.0.1 = satu
//   [AccessLease]. Tiap koneksi TCP memakai kanalnya sendiri dengan izin baru
//   dari sewa itu, tanpa bertanya lagi.
// - Untuk target Pod, persetujuannya hanya untuk pod ber-uid itu: uid-nya
//   dibaca ulang SESUDAH kanal terbuka dan sebelum satu byte pun lewat. Untuk
//   Service dan workload, persetujuannya untuk pod siap mana pun yang sedang
//   melayaninya, dipilih dari data hidup ([_Backends]).
// - Kedua arah tertahan bila seberangnya lambat; yang ditampung per koneksi
//   dan arah hanya sekitar [_window].
// - Protokolnya tidak mengenal setengah-tutup. Klien yang selesai mengirim
//   tetap dilayani sampai balasannya habis atau pod diam 10 detik.
//
// Isi koneksi tidak pernah masuk ke log atau pesan galat.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'cluster_session.dart';
import 'kube_access.dart';
import 'kube_channel.dart';
import 'kube_client.dart';
import 'kube_errors.dart';
import 'log_lines.dart' show sanitizeLogText;
import 'protection.dart';
import 'relations.dart' show labelSelectorOf;
import 'resource_store.dart';

/// Koneksi serentak paling banyak per port-forward. Yang berikutnya langsung
/// ditutup: menahannya hanya membuat aplikasi di seberang tampak macet.
const kMaxForwardConnections = 64;

/// Kanal yang dibuka serentak per port-forward; sisanya mengantre.
const _maxOpening = 6;

/// Data terbesar per pesan ke pod.
const _piece = 32 * 1024;

/// Byte yang ditampung sebelum sisi pengirimnya dijeda, per arah.
const _window = 64 * 1024;

/// Teks galat dari server yang ditampung paling banyak (byte).
const _maxErrorBytes = 1024;

/// Jarak terpendek antara dua percobaan memuat ulang daftar pod yang gagal.
const _reloadGap = Duration(seconds: 2);

/// Batas waktu satu koneksi; dipendekkan di tes.
class ForwardTiming {
  const ForwardTiming({
    this.opening = const Duration(seconds: 60),
    this.identity = const Duration(seconds: 10),
    this.backends = const Duration(seconds: 15),
    this.quiet = const Duration(seconds: 10),
    this.leftover = const Duration(seconds: 1),
    this.linger = const Duration(seconds: 5),
    this.errorGrace = const Duration(seconds: 1),
  });

  /// Dari koneksi diterima sampai data boleh mengalir, termasuk antre.
  final Duration opening;

  /// Memastikan podnya masih yang disetujui.
  final Duration identity;

  /// Menunggu daftar pod pertama.
  final Duration backends;

  /// Pod diam selama ini setelah klien selesai mengirim: selesai.
  final Duration quiet;

  /// Seperti [quiet], bila balasannya sudah ada dan tempat koneksi habis.
  final Duration leftover;

  /// Menunggu klien menutup setelah semua data diserahkan.
  final Duration linger;

  /// Menunggu server menutup kanal setelah melaporkan galat.
  final Duration errorGrace;
}

/// Tidak bisa diteruskan; [reason] untuk pengguna.
class ForwardRefused implements Exception {
  const ForwardRefused(this.reason);
  final String reason;

  @override
  String toString() => reason;
}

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
  /// [onGone] dipanggil paling banyak sekali, bila Service yang disetujui
  /// sudah dihapus atau diganti.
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
    switch (type.kind) {
      case _services:
        _service = _open(
          '',
          'services',
          fieldSelector: 'metadata.name=$name',
        );
      case 'Deployment':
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

  /// Service: yang terbaru. Selector workload tidak bisa diubah.
  Map<String, dynamic> _object;
  ResourceStore? _service;
  ResourceStore? _owners;
  ResourceStore? _pods;
  String? _selector;
  var _changed = Completer<void>();
  Stopwatch? _sinceReload;
  bool _gone = false;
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
    _close(_pods);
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
    final service = _service;
    if (service != null && service.listedAt != null && !_gone) {
      final now = service.find(namespace, name);
      final replaced = now != null && _meta(now)['uid'] != uid;
      if (now == null || replaced) {
        _gone = true;
        // Store tidak boleh dibuang di tengah pemberitahuannya sendiri.
        scheduleMicrotask(() {
          if (_disposed) return;
          onGone?.call(
            replaced
                ? '$_what sudah diganti yang baru bernama sama, jadi '
                      'port-forward dihentikan. Buka lagi bila yang baru yang '
                      'dimaksud.'
                : '$_what sudah dihapus, jadi port-forward dihentikan.',
          );
        });
      } else {
        _object = now;
        _syncPods();
      }
    }
    final c = _changed;
    _changed = Completer();
    c.complete();
  }

  /// Yang wajib terbaca. Service boleh tidak: isinya sudah dibaca saat
  /// diselesaikan, dan akunnya mungkin hanya boleh GET.
  Iterable<ResourceStore> get _needed => [
    if (_service case final s? when !_mayMiss(s)) s,
    ?_owners,
    ?_pods,
  ];

  static bool _mayMiss(ResourceStore service) =>
      service.failure?.kind == KubeFailureKind.forbidden;

  static bool _pending(ResourceStore s) => s.loading
      // LIST ulang biasa: daftar sebelumnya masih dipakai.
      ? s.listedAt == null || s.failure != null
      : s.listedAt == null && s.failure == null;

  /// Kenapa pod-nya tidak bisa diketahui; null bila bisa, atau belum pasti.
  KubeFailure? get failure {
    for (final s in _needed) {
      if (s.listedAt == null && s.failure != null && !s.loading) {
        return s.failure;
      }
    }
    return null;
  }

  /// Tunggu daftarnya termuat, paling lama [limit]. Daftar yang tadi gagal
  /// dimuat dicoba lagi (store tidak mengulang LIST yang gagal).
  Future<void> settle(Duration limit) async {
    final since = _sinceReload;
    if (since == null || since.elapsed >= _reloadGap) {
      for (final s in _needed.toList()) {
        if (s.failure == null || s.loading) continue;
        _sinceReload = Stopwatch()..start();
        unawaited(s.retry());
      }
    }
    if (!_needed.any(_pending)) return;
    final late = Completer<void>();
    final timer = Timer(limit, late.complete);
    try {
      while (!_disposed && !late.isCompleted && _needed.any(_pending)) {
        await Future.any([_changed.future, late.future]);
      }
    } finally {
      timer.cancel();
    }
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
    [_service, _owners, _pods].forEach(_close);
    _changed.complete();
  }
}

// --- Port-forward -----------------------------------------------------------

enum ForwardState {
  listening,

  /// Pendengarnya masih ada, tetapi cluster sedang tidak tersambung: koneksi
  /// baru ditolak seketika, dan berfungsi lagi setelah tersambung.
  offline,

  /// Selesai; tidak bisa dihidupkan lagi.
  stopped,
}

/// Satu pendengar lokal. Perubahannya diberitahukan lewat
/// [KubeForwardManager].
class KubeForward {
  KubeForward._(this._manager, this.target, this._lease, this._server)
    : localPort = _server.port {
    _accepting = _server.listen(
      _accept,
      onError: (_) => _report(
        'Port lokal $localPort gagal menerima sebuah koneksi. Coba lagi.',
      ),
      onDone: () => _halt('Port lokal $localPort ditutup oleh sistem.'),
    );
  }

  final KubeForwardManager _manager;
  final ForwardTarget target;
  final AccessLease _lease;
  final ServerSocket _server;
  late final StreamSubscription<Socket> _accepting;
  final int localPort;

  final _gate = KubeGate(_maxOpening);
  final _connections = <_Connection>{};

  /// Kanal yang belum melepas soketnya, termasuk yang sedang ditutup.
  final _channels = <KubeChannel>{};
  KubeClient? _client;
  _Backends? _backends;
  String? _podUid;
  String? _avoid;

  /// Koneksi yang sedang dibuka atau berjalan.
  int get active => _connections.length;

  /// Semua koneksi yang pernah dilayani, termasuk yang gagal dibuka.
  int get total => _total;
  int _total = 0;

  /// Galat koneksi terakhir; null lagi setelah koneksi yang lebih baru
  /// mendapat balasan dari pod.
  String? get lastError => _lastError;
  String? _lastError;
  int _errorAt = 0;

  /// Pod yang terakhir dipakai.
  String? get pod => _pod;
  String? _pod;

  ForwardState get state => _stopped
      ? ForwardState.stopped
      : _client == null
      ? ForwardState.offline
      : ForwardState.listening;
  bool _stopped = false;

  /// Kenapa berhenti sendiri; null bila dihentikan pengguna.
  String? get stopReason => _stopReason;
  String? _stopReason;

  /// Server tidak melayani WebSocket (lihat
  /// [ChannelRejected.websocketUnsupported]), jadi tidak ada koneksi yang
  /// akan berhasil lewat jalur ini.
  bool get websocketUnsupported => _websocketUnsupported;
  bool _websocketUnsupported = false;

  void _accept(Socket socket) {
    if (!_stopped && _connections.length >= kMaxForwardConnections) {
      _connections.where((c) => c.leftover).firstOrNull?.end();
    }
    if (_stopped || _connections.length >= kMaxForwardConnections) {
      socket.done.ignore();
      socket.destroy();
      if (!_stopped) {
        _report(
          'Sudah ada $kMaxForwardConnections koneksi serentak, jadi koneksi '
          'berikutnya ditutup. Tutup sebagian, lalu coba lagi.',
        );
      }
      return;
    }
    final c = _Connection(this, socket, ++_total);
    _connections.add(c);
    c.start();
    _manager._changed();
  }

  void _report(String message) {
    if (_stopped) return;
    _lastError = _clean(message);
    _errorAt = _total;
    _manager._changed();
  }

  /// Koneksi nomor [connection] mendapat balasan.
  void _answered(int connection) {
    if (_lastError == null || connection <= _errorAt) return;
    _lastError = null;
    _manager._changed();
  }

  /// Keadaan sesi atau akses mungkin berubah.
  void _sync(KubeClient? client) {
    if (_stopped) return;
    if (_lease.expired) {
      _halt(
        'Tab ini sudah pindah ke server atau jalur lain, jadi port-forward '
        'dihentikan. Buka lagi bila masih diperlukan.',
      );
      return;
    }
    if (identical(client, _client)) return;
    // Kanal lama ikut tertutup bersama kliennya.
    _endAll();
    _backends?.dispose();
    _backends = null;
    _client = client;
    final t = target;
    if (client != null && !t.isPod) {
      _backends = _Backends(
        client,
        type: t.type,
        namespace: t.namespace,
        name: t.name,
        uid: t.uid,
        port: t.port,
        object: t._object,
        onGone: _halt,
      );
    }
    _manager._changed();
  }

  void _endAll() {
    for (final c in _connections.toList()) {
      c.end(hard: true);
    }
    for (final c in _channels.toList()) {
      c.terminate(_dropped);
    }
  }

  Future<void> _halt([String? reason]) {
    if (_stopped) return Future.value();
    _stopped = true;
    _stopReason = reason == null ? null : _clean(reason);
    _lease.revoke();
    _accepting.cancel().ignore();
    final closed = _server.close().then<void>((_) {}, onError: (_) {});
    _endAll();
    _backends?.dispose();
    _backends = null;
    _client = null;
    _manager._changed();
    return closed;
  }
}

final _dropped = KubeFailure(
  KubeFailureKind.other,
  'Port-forward ini sudah dihentikan.',
);

const _offline =
    'Cluster sedang tidak tersambung, jadi koneksi ditolak. Port-forward '
    'berfungsi lagi setelah cluster tersambung.';

/// Satu koneksi TCP lokal dan kanalnya.
class _Connection {
  _Connection(this._f, this._socket, this._number);

  final KubeForward _f;
  final Socket _socket;
  final int _number;

  late final StreamSubscription<Uint8List> _fromClient;
  StreamSubscription<(int, Uint8List)>? _fromPod;
  KubeChannel? _channel;
  KubeTicket? _ticket;
  Timer? _openTimer;
  Timer? _quietTimer;
  Timer? _errorTimer;
  Timer? _lingerTimer;

  /// Selesai saat koneksi ini berakhir; memutus pembukaan yang berjalan.
  final _gone = Completer<void>();
  bool _ended = false;

  /// Podnya sudah dipastikan: data boleh mengalir.
  bool _ready = false;

  /// Klien selesai mengirim.
  bool _clientDone = false;

  /// Tidak ada lagi data dari pod.
  bool _podDone = false;

  String _pod = '';
  int _port = 0;

  ForwardTiming get _timing => _f._manager.timing;

  void start() {
    // Galat tulis bisa hanya muncul di sini setelah klien selesai mengirim.
    _socket.done.then((_) {}, onError: (_) => end());
    try {
      _socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {
      // Sudah putus: ketahuan lewat langganannya.
    }
    _fromClient = _socket.listen(
      _onClient,
      onError: (_) => end(),
      onDone: _onClientDone,
    );
    _openTimer = Timer(
      _timing.opening,
      () => _refuse(
        'Koneksi ke ${_f.target.name} tidak terbuka dalam '
        '${_timing.opening.inSeconds} detik. Coba lagi.',
      ),
    );
    unawaited(_open());
  }

  // --- Membuka --------------------------------------------------------------

  Future<void> _open() async {
    final client = _f._client;
    if (client == null) return _refuse(_offline);
    try {
      _f._lease.issue(); // hanya bertanya: tolak sebelum menunggu apa pun
      final turn = Completer<void>();
      _ticket = _f._gate.enter(turn.complete);
      await turn.future;
      if (_ended) return;

      final t = _f.target;
      final _Pick to;
      if (t.isPod) {
        to = (name: t.name, uid: t.uid, port: t.podPort!);
      } else {
        final backends = _f._backends!;
        await backends.settle(_timing.backends);
        if (_ended) return;
        to = backends.pick(current: _f._podUid, avoid: _f._avoid);
      }
      _pod = to.name;
      _port = to.port;

      final KubeChannel channel;
      try {
        channel = await client.openPortForward(
          namespace: t.namespace,
          pod: to.name,
          port: to.port,
          targetKind: t.type.kind,
          targetName: t.name,
          grant: _f._lease.issue(),
          cancel: _gone.future,
        );
      } on ChannelRejected catch (e) {
        if (_ended) return;
        if (e.websocketUnsupported) {
          // Satu-satunya penolakan yang menjamin belum ada yang diteruskan.
          // Jalur lain (kubectl) dipasang di sini, dengan `_lease.issue()`
          // yang baru, dan wajib lulus [_samePod] sebelum dipakai.
          _f._websocketUnsupported = true;
        } else {
          _f._avoid = to.uid;
        }
        if (t.isPod && e.failure.kind == KubeFailureKind.notFound) {
          if (!await _samePod(client) || _ended) return;
        }
        return _refuse(e.failure.full);
      }
      if (_ended) {
        channel.terminate(_dropped);
        return;
      }
      _channel = channel;
      final channels = _f._channels..add(channel);
      unawaited(channel.done.then((_) => channels.remove(channel)));

      // Belum didengarkan: sampai podnya dipastikan, data kedua arah tertahan.
      if (t.isPod && (!await _samePod(client) || _ended)) return;
      _f._lease.issue(); // aksesnya bisa berubah selagi menunggu

      _openTimer?.cancel();
      _ticket?.release();
      _f
        .._pod = to.name
        .._podUid = to.uid;
      if (_f._avoid == to.uid) _f._avoid = null;
      _ready = true;
      _fromPod = channel.frames.listen(_onFrame, onDone: _onPodDone);
      unawaited(_pump());
      _f._manager._changed();
    } on AccessDenied catch (e) {
      _refuse(e.reason);
      _f._manager._sync(); // sewanya mungkin gugur untuk seterusnya
    } on ForwardRefused catch (e) {
      _refuse(e.reason);
    } catch (e) {
      _refuse(describeKubeError(e).full);
    }
  }

  /// Pod target masih ber-uid yang disetujui. Bila tidak, atau tidak bisa
  /// dipastikan, koneksi ini sudah diakhiri (dan port-forward-nya dihentikan
  /// bila pod itu memang sudah tidak ada).
  ///
  /// Harus dibaca SESUDAH kanal terbuka: uid yang masih sama sesudahnya
  /// berarti pod itulah yang tersambung. Sebelumnya saja tidak cukup.
  Future<bool> _samePod(KubeClient client) async {
    final t = _f.target;
    final Object? now;
    try {
      final json = await client
          .getJson(
            t.type.path(namespace: t.namespace, name: t.name),
            cancel: _gone.future,
          )
          .timeout(_timing.identity);
      now = _meta(json)['uid'];
    } catch (e) {
      if (_ended) return false;
      final f = describeKubeError(e);
      if (f.kind == KubeFailureKind.notFound) {
        unawaited(
          _f._halt('Pod ${t.name} sudah tidak ada, jadi port-forward dihentikan.'),
        );
      } else {
        _refuse(
          '$_unsure ${e is TimeoutException ? 'Server tidak menjawab.' : f.full}',
        );
      }
      return false;
    }
    if (_ended) return false;
    if (now is! String || now.isEmpty) {
      _refuse(_unsure);
      return false;
    }
    if (now == t.uid) return true;
    unawaited(
      _f._halt(
        'Pod ${t.name} sudah diganti pod baru bernama sama, jadi port-forward '
        'dihentikan. Buka lagi bila pod yang baru yang dimaksud.',
      ),
    );
    return false;
  }

  String get _unsure =>
      'Pod ${_f.target.name} tidak bisa dipastikan masih yang disetujui, jadi '
      'koneksi ditutup sebelum dipakai.';

  void _refuse(String message) {
    if (_ended) return;
    _f._report(message);
    end();
  }

  // --- Klien → pod ----------------------------------------------------------

  final _up = ListQueue<Uint8List>();
  int _upBytes = 0;
  final _quietFor = Stopwatch();
  bool _gotReply = false;
  bool _pumping = false;

  void _onClient(Uint8List data) {
    if (_ended || _podDone) return; // tidak ada lagi yang menerimanya
    _up.add(data);
    _upBytes += data.length;
    if (_upBytes >= _window) _fromClient.pause();
    unawaited(_pump());
  }

  Future<void> _pump() async {
    final channel = _channel;
    if (!_ready || _pumping || channel == null) return;
    _pumping = true;
    try {
      while (true) {
        while (_up.isNotEmpty) {
          final data = _up.first;
          for (var i = 0; i < data.length; i += _piece) {
            await channel.flush();
            if (_ended || _podDone || channel.closed) return;
            channel.send(
              0,
              Uint8List.sublistView(data, i, min(i + _piece, data.length)),
            );
          }
          _up.removeFirst();
          _upBytes -= data.length;
          if (_upBytes < _window && _fromClient.isPaused) _fromClient.resume();
        }
        await channel.flush();
        if (_ended || _podDone || channel.closed) return;
        if (_up.isEmpty) break;
      }
      if (_clientDone) _armQuiet();
    } finally {
      _pumping = false;
    }
  }

  /// Klien sudah selesai, balasannya sudah diserahkan semua, dan pod diam:
  /// hampir pasti klien yang sudah pergi (soketnya tidak bisa membedakannya
  /// dari setengah-tutup). Boleh memberi tempat bagi koneksi baru, supaya
  /// klien yang menyambung berkali-kali tidak menghabiskan batasnya sendiri.
  bool get leftover =>
      _quietFor.isRunning &&
      _quietFor.elapsed >= _timing.leftover &&
      _gotReply &&
      _unflushed == 0 &&
      _flushing == null;

  void _onClientDone() {
    _clientDone = true;
    if (_ended) return;
    if (_podDone) {
      // [_finish] mungkin masih menyerahkan data terakhir.
      if (_lingerTimer != null) end();
      return;
    }
    unawaited(_pump());
  }

  /// Klien sudah selesai mengirim, tetapi pod tidak bisa diberi tahu: tunggu
  /// balasannya sampai habis atau diam.
  void _armQuiet() {
    if (_unflushed > 0 && _flushing == null) _flush();
    _quietFor
      ..reset()
      ..start();
    _quietTimer?.cancel();
    _quietTimer = Timer(_timing.quiet, () {
      // Bukan pod yang diam, melainkan klien yang lambat membaca.
      _flushing != null ? _armQuiet() : unawaited(_finish());
    });
  }

  // --- Pod → klien ----------------------------------------------------------

  /// Byte nomor port yang sudah dibuang, per kanal.
  final _portBytes = [0, 0];
  int _unflushed = 0;
  Future<void>? _flushing;
  final _error = BytesBuilder();

  void _onFrame((int, Uint8List) frame) {
    var (channel, data) = frame;
    if (_ended || _podDone || channel > 1) return;
    final skip = min(2 - _portBytes[channel], data.length);
    _portBytes[channel] += skip;
    if (skip == data.length) return;
    data = Uint8List.sublistView(data, skip);
    if (channel == 1) return _onPodError(data);
    _f._answered(_number);
    _gotReply = true;
    _socket.add(data);
    _unflushed += data.length;
    if (_unflushed >= _window) _flush();
    if (_quietTimer != null) _armQuiet();
  }

  void _flush() {
    _unflushed = 0;
    _fromPod?.pause();
    _flushing = _socket.flush().then<void>(
      (_) {
        _flushing = null;
        if (!_ended) _fromPod?.resume();
      },
      onError: (_) => end(),
    );
  }

  void _onPodError(Uint8List data) {
    final room = _maxErrorBytes - _error.length;
    if (room > 0) {
      _error.add(Uint8List.sublistView(data, 0, min(room, data.length)));
    }
    // Biasanya server langsung menutup kanalnya.
    _errorTimer ??= Timer(_timing.errorGrace, () => unawaited(_finish()));
  }

  void _onPodDone() => unawaited(_finish());

  String? _problem() {
    if (_error.isEmpty) return _channel?.failure?.full;
    final text = _clean(
      utf8.decode(_error.toBytes(), allowMalformed: true),
      _maxErrorBytes,
    );
    // Sebabnya ada di ujung, sesudah id pod dan namespace jaringannya.
    final cause = text.length <= 200
        ? text
        : '…${String.fromCharCodes(text.runes.toList().reversed.take(200).toList().reversed)}';
    return text.toLowerCase().contains('connection refused')
        ? 'Tidak ada yang mendengarkan di port $_port pod $_pod. Periksa nomor '
              'port-nya, dan apakah aplikasinya sudah berjalan.'
        : 'Koneksi ke port $_port pod $_pod gagal di server'
              '${cause.isEmpty ? '.' : ': $cause'}';
  }

  // --- Akhir ----------------------------------------------------------------

  /// Sisi pod selesai: serahkan semua yang sudah diterima ke klien, tutup
  /// arah itu, lalu tunggu klien ikut menutup. Soket yang langsung dibuang
  /// selagi klien masih mengirim bisa membuat data terakhirnya hilang.
  Future<void> _finish() async {
    if (_ended || _podDone) return;
    _podDone = true;
    _quietTimer?.cancel();
    _errorTimer?.cancel();
    final problem = _problem();
    if (problem != null) _f._report(problem);
    _fromPod?.cancel().ignore(); // menutup kanalnya
    _up.clear();
    _upBytes = 0;
    if (_fromClient.isPaused) _fromClient.resume();
    try {
      await _flushing;
      if (_ended) return;
      await _socket.flush();
      if (_ended) return;
      _socket.close().ignore();
    } catch (_) {
      return end();
    }
    if (_clientDone) return end();
    _lingerTimer = Timer(_timing.linger, end);
  }

  /// Lepaskan semuanya. [hard]: tanpa menunggu server menutup kanalnya.
  void end({bool hard = false}) {
    if (_ended) return;
    _ended = true;
    for (final t in [_openTimer, _quietTimer, _errorTimer, _lingerTimer]) {
      t?.cancel();
    }
    _ticket?.release();
    _gone.complete();
    _up.clear();
    _fromClient.cancel().ignore();
    _socket.destroy();
    final channel = _channel;
    if (hard) channel?.terminate(_dropped);
    _fromPod?.cancel().ignore();
    channel?.close().ignore();
    _f._connections.remove(this);
    _f._manager._changed();
  }
}

// --- Pengelola --------------------------------------------------------------

/// Semua port-forward satu tab cluster. Dimiliki tab itu: buang SEBELUM
/// `KubeAccess` dan [ClusterSession]-nya.
class KubeForwardManager extends ChangeNotifier {
  KubeForwardManager({
    required this._session,
    required this._access,
    this.timing = const ForwardTiming(),
  }) {
    _session.addListener(_sync);
    _access.addListener(_sync);
  }

  final ClusterSession _session;
  final KubeAccess _access;
  final ForwardTiming timing;

  /// Urut dibuka. Yang berhenti sendiri tetap ada, dengan
  /// [KubeForward.stopReason], sampai [stop] dipanggil untuknya.
  List<KubeForward> get forwards => List.unmodifiable(_forwards);
  final _forwards = <KubeForward>[];
  final _resolving = <_Backends>{};
  final _disposing = Completer<void>();
  bool _notifying = false;

  bool get _disposed => _disposing.isCompleted;

  void _changed() {
    if (_notifying || _disposed) return;
    // Digabung, dan di luar tumpukan yang sedang mengubah keadaan.
    _notifying = true;
    scheduleMicrotask(() {
      _notifying = false;
      if (!_disposed) notifyListeners();
    });
  }

  void _sync() {
    if (_disposed) return;
    for (final f in _forwards.toList()) {
      f._sync(_session.client);
    }
  }

  static const _closed = ForwardRefused('Tab cluster ini sudah ditutup.');

  /// Periksa [object] (seperti yang tampil di tabel) dan [port]-nya di
  /// server, sebelum pengguna diminta menyetujui apa pun. Belum ada yang
  /// dibuka. Melempar [ForwardRefused] bila tidak bisa diteruskan; belum ada
  /// pod siap hanya menjadi [ForwardTarget.warning].
  Future<ForwardTarget> resolve(
    KubeResourceType type,
    Map<String, dynamic> object,
    ForwardPort port,
  ) async {
    if (_disposed) throw _closed;
    if (!ForwardTarget.supports(type)) {
      throw ForwardRefused('Port-forward tidak tersedia untuk ${type.kind}.');
    }
    if (port.number case final n? when n < 1 || n > 65535) {
      throw const ForwardRefused('Port tujuan harus antara 1 dan 65535.');
    }
    final client = _session.client;
    if (client == null) {
      throw const ForwardRefused(
        'Cluster ini sedang tidak tersambung. Tunggu sampai tersambung, lalu '
        'ulangi.',
      );
    }
    final route = _session.routeIdentity;
    final namespace = _str(_meta(object)['namespace']);
    final name = _str(_meta(object)['name']);
    final what = '${type.kind} $name';

    final Map<String, dynamic> now;
    try {
      now = await client.getJson(
        type.path(namespace: namespace, name: name),
        cancel: _disposing.future,
      );
    } catch (e) {
      if (_disposed) throw _closed;
      final f = describeKubeError(e);
      throw ForwardRefused(
        f.kind == KubeFailureKind.notFound
            ? '$what sudah tidak ada.'
            : '$what tidak bisa diperiksa. ${_clean(f.full)}',
      );
    }
    if (_disposed) throw _closed;
    final uid = _str(_meta(now)['uid']);
    final shown = _str(_meta(object)['uid']);
    if (uid.isEmpty || (shown.isNotEmpty && shown != uid)) {
      throw ForwardRefused(
        uid.isEmpty
            ? '$what tidak bisa dikenali: server tidak mengirim uid-nya.'
            : '$what sudah diganti yang baru bernama sama. Pilih lagi dari '
                  'tabel bila yang baru yang dimaksud.',
      );
    }

    ForwardTarget target(
      int local, {
      _Pick? pick,
      int ready = 0,
      String? warning,
    }) => ForwardTarget._(
      type: type,
      namespace: namespace,
      name: name,
      uid: uid,
      port: port,
      object: now,
      route: route,
      preferredLocalPort: local,
      pod: pick?.name,
      podPort: pick?.port,
      readyPods: ready,
      warning: warning,
    );

    final spec = _map(now['spec']);
    if (type.kind == 'Pod') {
      final number = _podPort(spec, port, what);
      if (_meta(now)['deletionTimestamp'] != null ||
          _map(now['status'])['phase'] != 'Running') {
        throw ForwardRefused('$what tidak sedang berjalan.');
      }
      return target(
        number,
        pick: (name: name, uid: uid, port: number),
        ready: _Backends._ready(now) ? 1 : 0,
      );
    }
    final local = type.kind == _services
        ? _servicePort(now, port).$1
        : _podPort(_map(_map(spec['template'])['spec']), port, what);

    final backends = _Backends(
      client,
      type: type,
      namespace: namespace,
      name: name,
      uid: uid,
      port: port,
      object: now,
    );
    _resolving.add(backends);
    try {
      await backends.settle(timing.backends);
      if (_disposed) throw _closed;
      final pick = backends.pick();
      return target(local, pick: pick, ready: backends.ready().length);
    } on _NoReadyPod catch (e) {
      return target(local, warning: e.reason);
    } on ForwardRefused catch (e) {
      throw ForwardRefused(_clean(e.reason));
    } finally {
      _resolving.remove(backends);
      backends.dispose();
    }
  }

  static String _taken(int port) =>
      'Port lokal $port sudah dipakai program lain. Pilih port lain, atau '
      'kosongkan agar dipilihkan.';

  /// Kenapa [port] tidak bisa dipakai sebagai port lokal; null bila bisa.
  Future<String?> localPortProblem(int port) async {
    if (port < 1 || port > 65535) {
      return 'Port lokal harus antara 1024 dan 65535.';
    }
    if (port < 1024) {
      return 'Port lokal $port butuh hak root karena di bawah 1024. Pakai '
          'port 1024 ke atas.';
    }
    if (_forwards.any((f) => !f._stopped && f.localPort == port)) {
      return 'Port lokal $port sudah dipakai port-forward lain di tab ini.';
    }
    // Bind saja tidak cukup: program yang mendengarkan di semua alamat, atau
    // hanya di ::1, tidak menghalangi 127.0.0.1, dan `localhost` akan
    // menunjuk ke salah satunya tanpa kepastian.
    for (final address in [
      InternetAddress.loopbackIPv4,
      InternetAddress.loopbackIPv6,
    ]) {
      try {
        final s = await Socket.connect(
          address,
          port,
          timeout: const Duration(milliseconds: 300),
        );
        s.destroy();
        return _taken(port);
      } on SocketException {
        // Tidak ada yang mendengarkan.
      }
    }
    return null;
  }

  /// Buka pendengar di 127.0.0.1 untuk [t]. [grant] dari `access.request`
  /// dengan target [ForwardTarget.grantTarget].
  ///
  /// Tanpa [localPort]: port yang sama dengan tujuannya bila bebas dan bukan
  /// di bawah 1024, selain itu port bebas mana pun. Dengan [localPort]: port
  /// itu, atau gagal. Melempar [ForwardRefused] (izinnya belum terpakai bila
  /// [localPort] sudah jelas tidak bisa) atau [AccessDenied].
  Future<KubeForward> open(
    ForwardTarget t, {
    int? localPort,
    required AccessGrant grant,
  }) async {
    if (_disposed) throw _closed;
    if (grant.target != t.grantTarget) {
      throw const AccessDenied('Izin ini untuk tujuan lain. Ulangi dari awal.');
    }
    if (t._route != _session.routeIdentity) {
      throw const ForwardRefused(
        'Tab ini sudah pindah ke server atau jalur lain. Pilih tujuannya lagi.',
      );
    }
    var port = localPort ?? t.preferredLocalPort;
    final problem = await localPortProblem(port);
    if (_disposed) throw _closed;
    if (problem != null) {
      if (localPort != null) throw ForwardRefused(problem);
      port = 0;
    }
    final lease = grant.lease(KubeAction.portForward);
    ServerSocket? server;
    try {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
    } on SocketException {
      // Diserobot sejak diperiksa.
      if (localPort == null && port != 0 && !_disposed) {
        try {
          server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        } on SocketException {
          // Dilaporkan di bawah.
        }
      }
    }
    if (server == null || _disposed || lease.expired) {
      lease.revoke();
      unawaited(server?.close());
      if (_disposed) throw _closed;
      throw ForwardRefused(
        server != null
            ? 'Tab ini sudah pindah ke server atau jalur lain. Pilih tujuannya '
                  'lagi.'
            : localPort != null
            ? _taken(localPort)
            : 'Tidak ada port lokal yang bisa dibuka di 127.0.0.1.',
      );
    }
    final f = KubeForward._(this, t, lease, server);
    _forwards.add(f);
    f._sync(_session.client);
    _changed();
    return f;
  }

  /// Hentikan [f] dan hapus dari [forwards]. Semua koneksinya diputus; selesai
  /// setelah port lokalnya dilepas.
  Future<void> stop(KubeForward f) {
    final closed = f._halt();
    if (_forwards.remove(f)) _changed();
    return closed;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposing.complete();
    _session.removeListener(_sync);
    _access.removeListener(_sync);
    for (final b in _resolving.toList()) {
      b.dispose();
    }
    for (final f in _forwards) {
      unawaited(f._halt());
    }
    _forwards.clear();
    super.dispose();
  }
}
