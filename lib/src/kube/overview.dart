// Kesehatan cluster untuk halaman Ringkasan: node, pod bermasalah, event
// Warning satu jam terakhir, dan pemakaian node (metrics-server).
//
// Beban dijaga rendah: hanya LIST bertahap yang dibatasi (tanpa watch), yang
// disimpan hanya objek yang ditampilkan, dan setiap bagian gagal sendiri
// dengan alasannya (mis. 403 untuk node tidak menggagalkan pod).
import 'dart:async';

import 'package:flutter/foundation.dart';

import 'cluster_session.dart';
import 'kube_client.dart';
import 'kube_errors.dart';
import 'relations.dart';
import 'resource_columns.dart';

/// Pod / event yang disimpan paling banyak (terbaru).
const kOverviewKeep = 50;

/// Objek yang dibaca paling banyak per pembaruan.
const kOverviewPodScan = 5000;
const kOverviewEventScan = 2000;
const kOverviewNodeScan = 2000;

/// Tambahan jendela event bila jam server tidak diketahui (tanpa header
/// `Date`), agar jam Mac yang sedikit cepat tidak membuang peringatan baru.
const kOverviewClockSlack = Duration(minutes: 5);

/// Event yang lebih lama dari ini tidak ditampilkan.
const kOverviewEventWindow = Duration(hours: 1);

/// Selang pembaruan otomatis selama halamannya tampil.
const kOverviewInterval = Duration(seconds: 60);

const _pageSize = 500;

typedef NodeResources = ({double cpuMilli, double memBytes});

// --- Kuantitas ----------------------------------------------------------------

final _quantity = RegExp(
  r'^([+-]?(?:\d+\.?\d*|\.\d+))(?:[eE]([+-]?\d+)|([KMGTPE]i|[numkMGTPE]))?$',
);

const _suffixes = <String, double>{
  'n': 1e-9,
  'u': 1e-6,
  'm': 1e-3,
  'k': 1e3,
  'M': 1e6,
  'G': 1e9,
  'T': 1e12,
  'P': 1e15,
  'E': 1e18,
  'Ki': 1024,
  'Mi': 1048576,
  'Gi': 1073741824,
  'Ti': 1099511627776,
  'Pi': 1125899906842624,
  'Ei': 1152921504606846976,
};

/// Nilai kuantitas Kubernetes (`250m`, `1.5Gi`, `12e6`, …) dalam satuan
/// dasarnya (core / byte); null bila tidak sah.
double? parseQuantity(Object? v) {
  if (v is num) return v.toDouble();
  if (v is! String) return null;
  final m = _quantity.firstMatch(v.trim());
  if (m == null) return null;
  final exponent = m[2];
  if (exponent != null) return double.tryParse('${m[1]}e$exponent');
  final n = double.tryParse(m[1]!);
  return n == null ? null : n * (_suffixes[m[3]] ?? 1);
}

NodeResources? _resources(Object? o) {
  if (o is! Map) return null;
  final cpu = parseQuantity(o['cpu']);
  final mem = parseQuantity(o['memory']);
  if (cpu == null || mem == null) return null;
  return (cpuMilli: cpu * 1000, memBytes: mem);
}

// --- Akses aman ---------------------------------------------------------------

Object? _at(Object? o, List<String> path) {
  var cur = o;
  for (final k in path) {
    if (cur is! Map) return null;
    cur = cur[k];
  }
  return cur;
}

String _str(Object? o, List<String> path) {
  final v = _at(o, path);
  return v is String ? v : '';
}

Iterable<Map> _maps(Object? o, List<String> path) {
  final v = _at(o, path);
  return v is List ? v.whereType<Map>() : const [];
}

String nameOf(Map<String, dynamic> o) => _str(o, ['metadata', 'name']);
String namespaceOf(Map<String, dynamic> o) => _str(o, ['metadata', 'namespace']);

DateTime? createdOf(Map<String, dynamic> o) =>
    DateTime.tryParse(_str(o, ['metadata', 'creationTimestamp']));

int restartsOf(Map<String, dynamic> pod) {
  var n = 0;
  for (final c in _maps(pod, ['status', 'containerStatuses'])) {
    final r = c['restartCount'];
    if (r is num) n += r.toInt();
  }
  return n;
}

/// Kondisi `Ready` sebuah node.
Map? _readyCondition(Map<String, dynamic> node) =>
    _maps(node, ['status', 'conditions'])
        .where((c) => c['type'] == 'Ready')
        .firstOrNull;

const _nodePressures = {
  'MemoryPressure',
  'DiskPressure',
  'PIDPressure',
  'NetworkUnavailable',
};

/// Kondisi bermasalah yang sedang berlaku pada node (selain Ready).
List<Map> _pressures(Map<String, dynamic> node) => [
  for (final c in _maps(node, ['status', 'conditions']))
    if (_nodePressures.contains(c['type']) && c['status'] == 'True') c,
];

const _nodes = KubeResourceType(
  group: '',
  version: 'v1',
  kind: 'Node',
  plural: 'nodes',
  namespaced: false,
  verbs: _verbs,
);

/// Status node seperti di tabel, ditambah tekanan memori/disk/PID dan
/// jaringan: node semacam itu tetap `Ready` tetapi bermasalah.
Status nodeStatus(Map<String, dynamic> node) {
  final base = statusOf(_nodes, node);
  final pressures = _pressures(node);
  if (base.severity == RowSeverity.error || pressures.isEmpty) return base;
  return (
    text: [
      for (final c in pressures) '${c['type']}',
      if (_at(node, ['spec', 'unschedulable']) == true) 'SchedulingDisabled',
      if (base.text == 'Terminating') base.text,
    ].join(', '),
    severity: RowSeverity.warning,
  );
}

/// Taint node seperti kubectl: `key=value:effect`, atau `key:effect` bila
/// tanpa nilai.
List<String> nodeTaints(Map<String, dynamic> node) => [
  for (final t in _maps(node, ['spec', 'taints']))
    if (_str(t, ['key']).isNotEmpty)
      '${_str(t, ['key'])}'
          '${_str(t, ['value']).isEmpty ? '' : '=${_str(t, ['value'])}'}'
          ':${_str(t, ['effect'])}',
];

/// Penjelasan masalah node (pesan kubelet), lalu taint-nya; '' bila tidak
/// ada.
String nodeProblemDetail(Map<String, dynamic> node) {
  final ready = _readyCondition(node);
  final taints = nodeTaints(node);
  return [
    ...[
      if (ready != null && ready['status'] != 'True')
        ready
      else
        ..._pressures(node),
    ].map((c) {
      final message = _str(c, ['message']);
      return message.isEmpty ? _str(c, ['reason']) : message;
    }),
    if (taints.isNotEmpty) 'taint: ${taints.join(', ')}',
  ].where((s) => s.isNotEmpty).join('; ');
}

/// Alasan yang lebih rinci daripada teks status: pesan container yang
/// menunggu, kode keluar terakhir, atau kenapa pod belum dijadwalkan.
String podProblemDetail(Map<String, dynamic> pod) {
  final containers = [
    ..._maps(pod, ['status', 'initContainerStatuses']),
    ..._maps(pod, ['status', 'containerStatuses']),
  ].where((c) => c['ready'] != true);
  String exited = '';
  for (final c in containers) {
    final name = _str(c, ['name']);
    final message = _str(c, ['state', 'waiting', 'message']);
    if (message.isNotEmpty) return '$name: $message';
    for (final state in ['state', 'lastState']) {
      final t = _at(c, [state, 'terminated']);
      if (exited.isNotEmpty || t is! Map || t['exitCode'] == 0) continue;
      final reason = _str(t, ['reason']);
      exited =
          '$name: berhenti dengan kode ${t['exitCode']}'
          '${reason.isEmpty ? '' : ' ($reason)'}';
    }
  }
  if (exited.isNotEmpty) return exited;
  final own = _str(pod, ['status', 'message']);
  if (own.isNotEmpty) return own;
  for (final type in ['PodScheduled', 'Ready']) {
    for (final c in _maps(pod, ['status', 'conditions'])) {
      if (c['type'] != type || c['status'] != 'False') continue;
      final message = _str(c, ['message']);
      if (message.isNotEmpty) return message;
    }
  }
  return '';
}

Object? _involved(Map<String, dynamic> event) =>
    event['involvedObject'] ?? event['regarding'];

/// `Kind/nama` objek yang dibicarakan event.
String eventObjectLabel(Map<String, dynamic> event) {
  final o = _involved(event);
  return [
    _str(o, ['kind']),
    _str(o, ['name']),
  ].where((s) => s.isNotEmpty).join('/');
}

String eventMessage(Map<String, dynamic> event) {
  final m = _str(event, ['message']);
  return m.isEmpty ? _str(event, ['note']) : m;
}

/// Berapa kali event terjadi.
int eventCount(Map<String, dynamic> event) {
  for (final v in [
    _at(event, ['series', 'count']),
    event['count'],
    event['deprecatedCount'],
  ]) {
    if (v is num && v > 0) return v.toInt();
  }
  return 1;
}

final _staticPodUid = RegExp(r'^[0-9a-f]{32}$');

/// Objek yang dibicarakan [event]; null bila tipenya tidak ada di discovery.
RelatedRef? eventObjectRef(Map<String, dynamic> event, KubeDiscovery d) {
  final o = _involved(event);
  final name = _str(o, ['name']);
  if (name.isEmpty) return null;
  final type = typeFor(d, _at(o, ['apiVersion']), _at(o, ['kind']));
  if (type == null) return null;
  var uid = _str(o, ['uid']);
  // kubelet menulis nama node sebagai uid Node, dan hash manifest sebagai uid
  // static pod; keduanya bukan uid objek di API server.
  if (type.plural == 'nodes' || _staticPodUid.hasMatch(uid)) uid = '';
  return RelatedRef(
    type: type,
    namespace: type.namespaced ? _str(o, ['namespace']) : '',
    name: name,
    relation: 'Event',
    uid: uid,
  );
}

// --- Hasil per bagian ---------------------------------------------------------

/// Satu kartu Ringkasan.
abstract class OverviewSection {
  const OverviewSection();

  /// Alasan tidak ada data sama sekali; null bila ada yang terbaca.
  KubeFailure? get failure;
}

/// Hasil LIST yang dibatasi, di satu atau beberapa namespace.
abstract class ScannedSection extends OverviewSection {
  const ScannedSection({
    this.scanned = 0,
    this.truncated = false,
    this.failures = const {},
    this.read = true,
  });

  /// Banyak objek yang dibaca.
  final int scanned;

  /// Batas baca tercapai: masih ada objek yang tidak diperiksa.
  final bool truncated;

  /// Kegagalan per namespace (null = LIST se-cluster).
  final Map<String?, KubeFailure> failures;

  /// Paling sedikit satu halaman terbaca.
  final bool read;

  /// Tidak semua objek diperiksa: jangan simpulkan apa pun tentang sisanya.
  bool get partial => truncated || failures.isNotEmpty;

  @override
  KubeFailure? get failure => read ? null : failures.values.firstOrNull;
}

class NodesHealth extends ScannedSection {
  const NodesHealth({
    this.ready = 0,
    this.problems = const [],
    this.names = const {},
    this.allocatable = const {},
    super.scanned,
    super.truncated,
    super.failures,
    super.read,
  });

  final int ready;
  int get total => scanned;

  /// Node yang tidak siap, tertekan (memori/disk/PID/jaringan), di-cordon,
  /// atau sedang dihapus. Taint tidak membuat node bermasalah, tetapi
  /// ditampilkan di keterangannya ([nodeProblemDetail]).
  final List<Map<String, dynamic>> problems;

  /// Nama semua node yang terbaca.
  final Set<String> names;

  /// Kapasitas yang bisa dipakai pod, per nama node (bila bisa dibaca).
  final Map<String, NodeResources> allocatable;
}

/// Objek terpilih (pod bermasalah / event Warning), terbaru dulu.
class ItemsHealth extends ScannedSection {
  const ItemsHealth({
    this.items = const [],
    this.count = 0,
    super.scanned,
    super.truncated,
    super.failures,
    super.read,
  });

  /// Paling banyak [kOverviewKeep].
  final List<Map<String, dynamic>> items;

  /// Semua yang cocok di antara yang dibaca.
  final int count;
}

class UsageHealth extends ScannedSection {
  const UsageHealth({
    this.installed = true,
    this.usage,
    super.scanned,
    super.truncated,
    super.failures,
    super.read,
  });

  /// Grup `metrics.k8s.io` diumumkan server.
  final bool installed;
  final Map<String, NodeResources>? usage;
}

class ClusterHealth {
  const ClusterHealth({
    required this.nodes,
    required this.pods,
    required this.events,
    required this.usage,
  });

  final NodesHealth nodes;
  final ItemsHealth pods;
  final ItemsHealth events;
  final UsageHealth usage;

  int get nodesReady => nodes.ready;
  int get nodesTotal => nodes.total;
  List<Map<String, dynamic>> get problemPods => pods.items;
  List<Map<String, dynamic>> get warningEvents => events.items;

  /// null bila metrics-server tidak terpasang atau tidak menjawab.
  Map<String, NodeResources>? get nodeUsage => usage.usage;
}

// --- Pengambilan ----------------------------------------------------------------

/// Pengambilan dihentikan karena hasilnya tidak lagi diperlukan.
class _Stopped implements Exception {}

typedef _Scan = ({
  int scanned,
  bool truncated,
  Map<String?, KubeFailure> failures,
  bool read,
});

Future<_Scan> _scan(
  KubeClient client,
  KubeResourceType type,
  Set<String> namespaces, {
  required int max,
  String? fieldSelector,
  required bool Function() stopped,
  required void Function(List<Map<String, dynamic>> items) onPage,
}) async {
  final targets = type.namespaced && namespaces.isNotEmpty
      ? (namespaces.toList()..sort())
      : const <String?>[null];
  final failures = <String?, KubeFailure>{};
  var scanned = 0;
  var read = false;
  var truncated = false;
  for (final ns in targets) {
    if (scanned >= max) {
      truncated = true;
      break;
    }
    try {
      await for (final page in client.listPages(
        type,
        namespace: ns,
        limit: _pageSize,
        fieldSelector: fieldSelector,
      )) {
        if (stopped()) throw _Stopped();
        read = true;
        scanned += page.items.length;
        onPage(page.items);
        if (scanned >= max && !page.last) {
          truncated = true;
          break;
        }
      }
    } on _Stopped {
      rethrow;
    } catch (e) {
      if (stopped()) throw _Stopped();
      failures[ns] = describeKubeError(e, context: client.context);
    }
  }
  return (
    scanned: scanned,
    truncated: truncated,
    failures: failures,
    read: read,
  );
}

const _verbs = ['get', 'list'];

/// Tipe inti; dipakai apa adanya bila discovery tidak menyebutkannya, agar
/// alasannya datang dari API server.
KubeResourceType _core(ClusterSession s, String kind, String plural) =>
    s.discovery?.byPlural('', plural) ??
    KubeResourceType(
      group: '',
      version: 'v1',
      kind: kind,
      plural: plural,
      namespaced: plural != 'nodes',
      verbs: _verbs,
    );

const _metricsGroup = 'metrics.k8s.io';
const _nodeMetrics = KubeResourceType(
  group: _metricsGroup,
  version: 'v1beta1',
  kind: 'NodeMetrics',
  plural: 'nodes',
  namespaced: false,
  verbs: _verbs,
);

Future<NodesHealth> _loadNodes(
  ClusterSession s,
  KubeClient client,
  bool Function() stopped,
) async {
  final type = _core(s, 'Node', 'nodes');
  var ready = 0;
  final problems = <Map<String, dynamic>>[];
  final names = <String>{};
  final allocatable = <String, NodeResources>{};
  final r = await _scan(
    client,
    type,
    const {},
    max: kOverviewNodeScan,
    stopped: stopped,
    onPage: (items) {
      for (final n in items) {
        if (_readyCondition(n)?['status'] == 'True') ready++;
        names.add(nameOf(n));
        if (_bad(nodeStatus(n))) problems.add(n);
        final a = _resources(_at(n, ['status', 'allocatable']));
        if (a != null) allocatable[nameOf(n)] = a;
      }
    },
  );
  // Yang tidak siap lebih dulu daripada yang tertekan / di-cordon.
  int rank(Map<String, dynamic> n) =>
      nodeStatus(n).severity == RowSeverity.error ? 0 : 1;
  problems.sort((a, b) {
    final c = rank(a).compareTo(rank(b));
    return c != 0 ? c : nameOf(a).compareTo(nameOf(b));
  });
  return NodesHealth(
    ready: ready,
    problems: problems,
    names: names,
    allocatable: allocatable,
    scanned: r.scanned,
    truncated: r.truncated,
    failures: r.failures,
    read: r.read,
  );
}

bool _bad(Status s) =>
    s.severity == RowSeverity.error || s.severity == RowSeverity.warning;

/// Baca [type] dan simpan [kOverviewKeep] terbaru (menurut [time]) yang cocok.
Future<ItemsHealth> _loadItems(
  KubeClient client,
  KubeResourceType type,
  Set<String> namespaces,
  bool Function() stopped, {
  required int max,
  String? fieldSelector,
  required bool Function(Map<String, dynamic>) where,
  required DateTime? Function(Map<String, dynamic>) time,
}) async {
  var keep = <(DateTime, Map<String, dynamic>)>[];
  var count = 0;
  final epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  final r = await _scan(
    client,
    type,
    namespaces,
    max: max,
    fieldSelector: fieldSelector,
    stopped: stopped,
    onPage: (items) {
      for (final o in items) {
        if (!where(o)) continue;
        count++;
        keep.add((time(o) ?? epoch, o));
      }
      keep.sort((a, b) {
        final c = b.$1.compareTo(a.$1);
        return c != 0 ? c : nameOf(a.$2).compareTo(nameOf(b.$2));
      });
      if (keep.length > kOverviewKeep) keep = keep.sublist(0, kOverviewKeep);
    },
  );
  return ItemsHealth(
    items: [for (final k in keep) k.$2],
    count: count,
    scanned: r.scanned,
    truncated: r.truncated,
    failures: r.failures,
    read: r.read,
  );
}

Future<ItemsHealth> _loadPods(
  ClusterSession s,
  KubeClient client,
  Set<String> namespaces,
  bool Function() stopped,
) {
  final type = _core(s, 'Pod', 'pods');
  return _loadItems(
    client,
    type,
    namespaces,
    stopped,
    max: kOverviewPodScan,
    where: (o) => _bad(statusOf(type, o)),
    time: createdOf,
  );
}

Future<ItemsHealth> _loadEvents(
  ClusterSession s,
  KubeClient client,
  Set<String> namespaces,
  DateTime now,
  bool Function() stopped,
) {
  // Waktu event ditulis di cluster: ukur dengan jam server, bukan jam Mac.
  final offset = client.clockOffset;
  final since = now
      .add(offset ?? -kOverviewClockSlack)
      .subtract(kOverviewEventWindow);
  return _loadItems(
    client,
    _core(s, 'Event', 'events'),
    namespaces,
    stopped,
    max: kOverviewEventScan,
    fieldSelector: 'type=Warning',
    where: (o) {
      final t = eventLastTime(o);
      return o['type'] == 'Warning' && t != null && !t.isBefore(since);
    },
    time: eventLastTime,
  );
}

Future<UsageHealth> _loadUsage(
  ClusterSession s,
  KubeClient client,
  bool Function() stopped,
) async {
  final d = s.discovery;
  final type = d?.byPlural(_metricsGroup, 'nodes');
  // Grup diumumkan tanpa tipe = APIService terdaftar tetapi sedang mati:
  // tetap ditanya, agar alasannya tampil (bukan "tidak terpasang").
  if (type == null && !(d?.groups.contains(_metricsGroup) ?? false)) {
    return const UsageHealth(installed: false);
  }
  final usage = <String, NodeResources>{};
  final r = await _scan(
    client,
    type ?? _nodeMetrics,
    const {},
    max: kOverviewNodeScan,
    stopped: stopped,
    onPage: (items) {
      for (final n in items) {
        final u = _resources(n['usage']);
        if (u != null) usage[nameOf(n)] = u;
      }
    },
  );
  return UsageHealth(
    usage: r.read ? usage : null,
    scanned: r.scanned,
    truncated: r.truncated,
    failures: r.failures,
    read: r.read,
  );
}

bool _never() => false;

/// Hitung kesehatan cluster sekali. [namespaces] (kosong = semua) berlaku
/// untuk pod dan event; node selalu se-cluster. Kegagalan satu bagian
/// tercatat di bagian itu, tidak dilempar.
Future<ClusterHealth> computeHealth(
  ClusterSession s, {
  Set<String> namespaces = const {},
  DateTime Function()? clock,
}) async {
  final client = s.client;
  if (client == null) throw StateError('ClusterSession belum tersambung.');
  final (nodes, pods, events, usage) = await (
    _loadNodes(s, client, _never),
    _loadPods(s, client, namespaces, _never),
    _loadEvents(s, client, namespaces, (clock ?? columnsClock)(), _never),
    _loadUsage(s, client, _never),
  ).wait;
  return ClusterHealth(nodes: nodes, pods: pods, events: events, usage: usage);
}

// --- Pembaruan berkala --------------------------------------------------------

/// Keadaan satu kartu.
class OverviewSlot<T extends OverviewSection> {
  T? value;

  /// Pembaruan terakhir gagal; [value] masih hasil sebelumnya.
  KubeFailure? staleFailure;

  /// Kapan [value] didapat.
  DateTime? valueAt;

  /// Kapan percobaan terakhir selesai.
  DateTime? _triedAt;
  bool loading = false;
  int _gen = 0;

  void _stop() {
    _gen++;
    loading = false;
  }

  void _clear() {
    _stop();
    value = null;
    staleFailure = null;
    valueAt = null;
    _triedAt = null;
  }
}

/// Memuat dan menyegarkan Ringkasan selama [configure] menyatakannya tampil.
/// Setiap kartu punya permintaannya sendiri dan tidak pernah bertumpuk;
/// jawaban untuk namespace/koneksi lama dibuang. Milik satu koneksi sesi.
class OverviewController extends ChangeNotifier {
  OverviewController(
    this.session, {
    this.interval = kOverviewInterval,
    this._clock,
  });

  final ClusterSession session;
  final Duration interval;
  final DateTime Function()? _clock;
  DateTime _now() => (_clock ?? columnsClock)();

  final nodes = OverviewSlot<NodesHealth>();
  final pods = OverviewSlot<ItemsHealth>();
  final events = OverviewSlot<ItemsHealth>();
  final usage = OverviewSlot<UsageHealth>();
  List<OverviewSlot> get _slots => [nodes, pods, events, usage];

  Set<String> _namespaces = const {};
  Set<String> get namespaces => _namespaces;
  bool _active = false;
  bool _disposed = false;
  Timer? _timer;

  bool get loading => _slots.any((s) => s.loading);

  /// Data tertua yang sedang tampil.
  DateTime? get updatedAt {
    DateTime? oldest;
    for (final s in _slots) {
      final t = s.valueAt;
      if (t != null && (oldest == null || t.isBefore(oldest))) oldest = t;
    }
    return oldest;
  }

  /// Samakan dengan tampilan: namespace terpilih dan apakah halamannya
  /// terlihat. Tersembunyi → pengambilan dihentikan; tampil lagi → hanya
  /// yang sudah lebih tua dari [interval] diambil ulang.
  void configure({required Set<String> namespaces, required bool active}) {
    if (_disposed) return;
    final scopeChanged = !setEquals(namespaces, _namespaces);
    if (!scopeChanged && active == _active) return;
    _active = active;
    if (scopeChanged) {
      _namespaces = {...namespaces};
      pods._clear();
      events._clear();
    }
    _timer?.cancel();
    if (active) {
      for (final s in _slots) {
        if (!s.loading && !_rejected(s) && _due(s)) _start(s);
      }
      _schedule();
    } else {
      for (final s in _slots) {
        if (s.loading) s._stop();
      }
    }
    notifyListeners();
  }

  bool _due(OverviewSlot s) {
    final t = s._triedAt;
    if (t == null) return true;
    final age = _now().difference(t);
    return age.isNegative || age >= interval;
  }

  /// Kredensial ditolak: pembaruan otomatis tidak mengulanginya (percuma, dan
  /// bisa mengunci akun); menunggu pengguna.
  static bool _rejected(OverviewSlot s) =>
      (s.staleFailure ?? s.value?.failure)?.kind == KubeFailureKind.auth;

  void _autoRefresh() {
    if (_disposed || !_active || loading) return;
    _slots.where((s) => !_rejected(s)).forEach(_start);
    notifyListeners();
  }

  /// Pengguna meminta: perbarui semua kartu. Yang sedang memuat dibiarkan
  /// selesai; kartu lain tidak menunggunya.
  void refresh() {
    if (_disposed || !_active) return;
    _slots.where((s) => !s.loading).forEach(_start);
    notifyListeners();
  }

  /// Ulangi satu kartu saja.
  void retry(OverviewSlot slot) {
    if (_disposed || !_active || slot.loading) return;
    _start(slot);
    notifyListeners();
  }

  /// Pembaruan berikutnya dihitung sejak semua kartu selesai.
  void _schedule() {
    _timer?.cancel();
    if (_disposed || !_active || loading || _slots.every(_rejected)) return;
    _timer = Timer(interval, _autoRefresh);
  }

  void _start(OverviewSlot slot) {
    final client = session.client;
    if (client == null) return;
    _timer?.cancel();
    if (identical(slot, nodes)) {
      unawaited(_run(nodes, client, (stop) => _loadNodes(session, client, stop)));
    } else if (identical(slot, pods)) {
      unawaited(
        _run(
          pods,
          client,
          (stop) => _loadPods(session, client, _namespaces, stop),
        ),
      );
    } else if (identical(slot, events)) {
      unawaited(
        _run(
          events,
          client,
          (stop) => _loadEvents(session, client, _namespaces, _now(), stop),
        ),
      );
    } else {
      unawaited(_run(usage, client, (stop) => _loadUsage(session, client, stop)));
    }
  }

  Future<void> _run<T extends OverviewSection>(
    OverviewSlot<T> slot,
    KubeClient client,
    Future<T> Function(bool Function() stopped) load,
  ) async {
    final gen = ++slot._gen;
    slot.loading = true;
    bool stopped() =>
        _disposed || gen != slot._gen || !identical(client, session.client);
    final T result;
    try {
      result = await load(stopped);
    } on _Stopped {
      if (!_disposed && gen == slot._gen) slot.loading = false;
      return;
    }
    if (stopped()) return;
    final f = result.failure;
    slot.loading = false;
    slot._triedAt = _now();
    if (f != null &&
        f.kind != KubeFailureKind.forbidden &&
        slot.value != null &&
        slot.value!.failure == null) {
      // Gangguan sesaat: data terakhir tetap tampil, ditandai usang.
      slot.staleFailure = f;
    } else {
      slot
        ..value = result
        ..valueAt = f == null ? slot._triedAt : null
        ..staleFailure = null;
    }
    _schedule();
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}
