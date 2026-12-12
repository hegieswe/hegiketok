// Mesin log: semua container dari satu pod atau satu workload digabung ke
// satu [LogBuffer] yang hidup, melewati putusnya koneksi, restart container,
// dan rollout. Tanpa UI; log hanya ada di memori.
//
// - Pod ditemukan lewat satu LIST+WATCH di namespace-nya (dibatasi selector
//   workload), disaring lewat uid pemilik. Deployment, DeploymentConfig, dan
//   CronJob butuh satu LIST+WATCH lagi untuk ReplicaSet/RC/Job perantaranya.
// - Setiap sumber menyimpan [LogCursor]. Setiap kali tersambung lagi (putus,
//   jeda, klien baru, pulih dari gangguan) log diminta dari sedikit sebelum
//   baris terakhir dan yang sudah diterima dibuang. Bila tidak bisa dijamin
//   lengkap, satu baris penanda mengatakannya.
// - Akhir stream yang rapi belum tentu berarti container selesai (kubelet yang
//   mati juga berakhir rapi di API server). Sebuah instans baru dianggap
//   tuntas bila dibaca sampai habis SESUDAH statusnya berhenti.
// - Urutan: per sumber selalu urutan server. Saat mulai, lanjut dari jeda,
//   atau klien baru, kumpulan pertama digabung menurut waktu; sesudahnya
//   menurut kedatangan. Baris yang sudah tampil tidak pernah dipindah.
// - Kredensial ditolak → berhenti total. Hanya klien baru (pengguna
//   menyambungkan ulang) atau [LogSession.retry] yang memulai lagi.
import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'cluster_session.dart';
import 'kube_client.dart';
import 'kube_errors.dart';
import 'log_buffer.dart';
import 'log_lines.dart';
import 'relations.dart';
import 'resource_store.dart';

export 'log_buffer.dart';

/// Container yang dibaca serentak paling banyak oleh satu [LogSession].
const kMaxLogSources = 50;

/// Baris cadangan saat meminta ulang, untuk yang sudah diterima dan akan
/// dibuang lagi.
const _resumeSlack = 5000;

class LogOptions {
  const LogOptions({
    this.containers,
    this.follow = true,
    this.previous = false,
    this.timestamps = false,
    this.tailLines = 1000,
    this.maxLines = 5000,
  });

  /// Nama container yang dibaca; null = semua.
  final Set<String>? containers;
  final bool follow;

  /// Log instans sebelum restart terakhir (sekali baca, tanpa [follow]).
  final bool previous;

  /// Hanya pilihan tampilan; waktu selalu ada di [LogLine.time].
  final bool timestamps;

  /// Baris terakhir per sumber saat mulai. Dengan banyak sumber dikurangi
  /// agar jumlahnya tetap muat di [maxLines].
  final int tailLines;
  final int maxLines;

  LogOptions copyWith({
    Set<String>? Function()? containers,
    bool? follow,
    bool? previous,
    bool? timestamps,
    int? tailLines,
    int? maxLines,
  }) => LogOptions(
    containers: containers == null ? this.containers : containers(),
    follow: follow ?? this.follow,
    previous: previous ?? this.previous,
    timestamps: timestamps ?? this.timestamps,
    tailLines: tailLines ?? this.tailLines,
    maxLines: maxLines ?? this.maxLines,
  );
}

/// Jeda dan batas waktu [LogSession]; dipendekkan di tes.
class LogTiming {
  const LogTiming({
    this.notify = const Duration(milliseconds: 50),
    this.settle = const Duration(milliseconds: 150),
    this.mergeLimit = const Duration(seconds: 2),
    this.backoff = defaultWatchBackoff,
    this.healthy = healthyWatchAge,
    this.podGrace = const Duration(seconds: 10),
    this.gapNotice = const Duration(seconds: 10),
    this.recoveryGap = const Duration(seconds: 10),
  });

  /// Jarak minimum antar-notifikasi.
  final Duration notify;

  /// Sumber yang diam selama ini sudah mengirim semua ekornya.
  final Duration settle;

  /// Penggabungan menurut waktu tidak menahan baris lebih lama dari ini.
  final Duration mergeLimit;

  /// Jeda sambung ulang (1–30 dtk).
  final Duration Function(int attempt) backoff;

  /// Stream yang hidup selama ini mengembalikan [backoff] ke awal.
  final Duration healthy;

  /// Waktu menghabiskan log pod yang baru dihapus.
  final Duration podGrace;

  /// Baris terakhir yang diterima belum terlihat lagi selama ini sesudah
  /// tersambung → penanda celah ditampilkan walau log-nya sepi.
  final Duration gapNotice;

  /// Jarak minimum antar-pembukaan ulang karena gangguan cluster pulih.
  final Duration recoveryGap;
}

// --- Status container -------------------------------------------------------

Map<String, dynamic> _map(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : const {};
List<Map<String, dynamic>> _maps(Object? v) => [
  if (v is List)
    for (final e in v)
      if (e is Map) e.cast<String, dynamic>(),
];
String _str(Object? v) => v is String ? v : '';

/// Keadaan satu container menurut status pod-nya.
class _Status {
  const _Status({
    this.instance,
    this.last,
    this.running = false,
    this.waiting = false,
    this.restarts = 0,
    this.startedAt,
    this.reason,
    this.exitCode,
    this.restarting = false,
  });

  factory _Status.of(Map<String, dynamic> pod, String container) {
    final status = _map(pod['status']);
    final phase = _str(status['phase']);
    final over = phase == 'Succeeded' || phase == 'Failed';
    final spec = _map(pod['spec']);
    Map<String, dynamic>? c;
    Object? policy;
    for (final (k, specs) in const [
      ('containerStatuses', 'containers'),
      ('initContainerStatuses', 'initContainers'),
      ('ephemeralContainerStatuses', ''),
    ]) {
      for (final e in _maps(status[k])) {
        if (e['name'] != container) continue;
        c = e;
        // Init container biasa yang gagal diulang, kecuali di pod `Never`.
        policy = switch (spec['restartPolicy']) {
          'Always' || 'OnFailure' when specs == 'initContainers' => 'OnFailure',
          final p => specs.isEmpty ? null : p,
        };
        // Sidecar: init container dengan restartPolicy sendiri.
        for (final s in _maps(spec[specs])) {
          if (s['name'] == container) policy = s['restartPolicy'] ?? policy;
        }
      }
    }
    if (c == null) {
      return _Status(
        waiting: !over,
        reason: over
            ? _str(status['reason'])
            : phase == 'Pending'
            ? 'Pending'
            : null,
      );
    }
    final restarts = c['restartCount'] is int ? c['restartCount'] as int : 0;
    final state = _map(c['state']);
    final last = _map(_map(c['lastState'])['terminated']);
    final running = state['running'];
    final terminated = _map(state['terminated']);
    String? id(Object? v) => _str(v).isEmpty ? null : _str(v);
    final lastId = last.isEmpty
        ? null
        : id(last['containerID']) ?? 'restart-${restarts - 1}';
    // Yang dikirim kubelet untuk "log sekarang": yang berjalan, yang baru
    // berhenti, atau (selagi menunggu dimulai lagi) yang terakhir berhenti.
    if (running != null) {
      return _Status(
        instance: id(c['containerID']) ?? 'restart-$restarts',
        last: lastId,
        running: true,
        restarts: restarts,
        startedAt: _str(_map(running)['startedAt']),
      );
    }
    if (terminated.isNotEmpty) {
      return _Status(
        instance:
            id(terminated['containerID']) ??
            id(c['containerID']) ??
            'restart-$restarts',
        last: lastId,
        restarts: restarts,
        startedAt: _str(terminated['startedAt']),
        reason: _str(terminated['reason']),
        exitCode: terminated['exitCode'] as Object?,
        restarting:
            !over &&
            _map(pod['metadata'])['deletionTimestamp'] == null &&
            (policy == 'Always' ||
                (policy == 'OnFailure' && terminated['exitCode'] != 0)),
      );
    }
    return _Status(
      instance: lastId,
      last: lastId,
      waiting: !over,
      restarts: restarts,
      startedAt: _str(last['startedAt']),
      reason: _str(_map(state['waiting'])['reason']),
      exitCode: last['exitCode'],
    );
  }

  /// Instans yang dikirim server sebagai log sekarang; null = belum pernah
  /// berjalan.
  final String? instance;

  /// Instans sebelum itu (`previous`).
  final String? last;
  final bool running;

  /// Akan (kembali) berjalan.
  final bool waiting;

  /// Baru berhenti, tetapi kubelet akan memulainya lagi.
  final bool restarting;

  /// Container-nya belum benar-benar selesai.
  bool get live => running || waiting || restarting;
  final int restarts;
  final String? startedAt;
  final String? reason;
  final Object? exitCode;

  int? get startedNanos {
    final t = DateTime.tryParse(startedAt ?? '');
    return t == null ? null : t.microsecondsSinceEpoch * 1000;
  }

  String get waitingText => switch (reason) {
    'ContainerCreating' => 'Container sedang dibuat.',
    'PodInitializing' => 'Menunggu init container selesai.',
    'Pending' => 'Pod belum mendapat node.',
    'CrashLoopBackOff' =>
      'Container berulang kali berhenti; menunggu dimulai lagi '
          '(CrashLoopBackOff).',
    'ImagePullBackOff' || 'ErrImagePull' => 'Image belum bisa diambil ($reason).',
    null || '' => 'Container belum mulai.',
    final r => 'Container belum mulai ($r).',
  };

  String get endedText {
    final why = [
      if (exitCode != null) 'kode $exitCode',
      if ((reason ?? '').isNotEmpty && reason != 'Completed') reason!,
    ].join(', ');
    return why.isEmpty ? 'Container selesai.' : 'Container selesai ($why).';
  }
}

// --- Pembaca satu sumber ----------------------------------------------------

/// Apa yang diminta satu stream.
enum _Read {
  /// Log sekarang (instans terkini).
  current,

  /// Akhir instans lama yang belum sempat terbaca, lewat `previous`.
  oldEnd,

  /// Pilihan pengguna `LogOptions.previous`.
  previous,
}

class _Reader {
  _Reader(this.source, this.status);

  final LogSource source;
  _Status status;
  final cursor = LogCursor();

  /// Pod-nya tidak ada lagi.
  bool gone = false;

  /// Sekali baca (tanpa `follow`, atau `previous`) sudah selesai.
  bool done = false;
  bool failed = false;

  // Koneksi.
  int generation = 0;
  KubeTicket? ticket;
  StreamSubscription<List<int>>? sub;
  LogLineParser? parser;
  Timer? retry;
  Timer? grace;
  Timer? settle;
  Timer? notice;
  int attempt = 0;
  bool everOpened = false;

  /// [retry] menunggu kabar status, bukan pulih dari kegagalan.
  bool idle = false;

  /// Stream terakhir putus sebelum selesai, jadi mungkin ada yang belum
  /// terbaca.
  bool broken = false;

  /// Ada baris baru sejak stream ini dibuka.
  bool progressed = false;
  int received = 0;
  int expected = 0;

  // Instans container.
  /// Asal baris-baris sejauh ini; null = tidak pasti.
  String? instance;

  /// Instans yang sudah dibaca sampai habis.
  String? finished;

  /// Akhir instans [instance] sudah dicoba lewat `previous`.
  bool oldDone = false;
  bool oldLost = false;
  int restarts = 0;

  /// Celah sesudah baris terakhir sudah diberi penanda.
  bool gapShown = false;

  /// Log instans ini tadinya kosong, jadi semua isinya baru.
  bool wantAll = false;

  /// `tailLines` 0: mulai dari saat ini, bukan dari isi lama.
  DateTime? from;

  bool get busy => ticket != null || sub != null;

  /// Tidak ada lagi yang akan dibaca sendiri.
  bool get settledForGood =>
      source.state == LogSourceState.ended ||
      source.state == LogSourceState.failed;

  /// Memakai satu dari [kMaxLogSources] tempat. Yang sudah selesai dibaca
  /// atau gagal tetap menempatinya selama container-nya masih hidup; kalau
  /// tidak, sumber lain terus menggantikan sampai semua pod terbaca.
  bool get holdsSlot => !settledForGood || (!gone && status.live);

  void cut() {
    generation++;
    ticket?.release();
    ticket = null;
    sub?.cancel().ignore();
    sub = null;
    parser = null;
    for (final t in [retry, grace, settle, notice]) {
      t?.cancel();
    }
    retry = grace = settle = notice = null;
    idle = false;
  }
}

/// Satu pod yang cocok beserta satu container-nya.
class _Candidate {
  _Candidate(this.pod, this.uid, this.container, this.kind, this.created,
      this.order, this.status);
  final String pod;
  final String uid;
  final String container;
  final LogContainerKind kind;
  final String created;
  final int order;
  final _Status status;

  String get key => '$uid/$pod/$container';
  bool get live => status.live;
}

// --- Sesi -------------------------------------------------------------------

class LogSession extends ChangeNotifier {
  /// [object] adalah Pod atau workload ([supports]) bertipe [type]. Langsung
  /// mulai membaca. Pemanggil yang membuangnya lewat [dispose], sebelum atau
  /// sesudah [cluster] dibuang.
  LogSession(
    this.cluster, {
    required this.type,
    required this.object,
    LogOptions options = const LogOptions(),
    this.timing = const LogTiming(),
  }) : _options = options,
       buffer = LogBuffer(maxLines: max(1, options.maxLines)) {
    buffer.onPending = _changed;
    _route = cluster.routeIdentity;
    _troubled = cluster.trouble != null;
    cluster.addListener(_onCluster);
    if (!supports(type)) {
      _failure = KubeFailure(
        KubeFailureKind.other,
        '${type.kind} tidak punya pod, jadi tidak ada log-nya.',
      );
      return;
    }
    _attach(cluster.client);
  }

  /// Apakah log bisa dibaca untuk [type].
  static bool supports(KubeResourceType type) => switch ((
    type.group,
    type.kind,
  )) {
    ('', 'Pod' || 'ReplicationController') ||
    ('apps', 'Deployment' || 'ReplicaSet' || 'StatefulSet' || 'DaemonSet') ||
    ('apps.openshift.io', 'DeploymentConfig') ||
    ('batch', 'Job' || 'CronJob') => true,
    _ => false,
  };

  final ClusterSession cluster;
  final KubeResourceType type;
  final Map<String, dynamic> object;
  final LogTiming timing;
  final LogBuffer buffer;

  LogOptions get options => _options;
  LogOptions _options;

  /// Sumber yang dibaca (paling banyak [kMaxLogSources] yang aktif), termasuk
  /// yang sudah selesai selama barisnya masih ada.
  List<LogSource> get sources =>
      List.unmodifiable([for (final r in _readers) r.source]);

  /// Container yang tidak dibaca karena batas [kMaxLogSources].
  int get omitted => _omitted;
  int _omitted = 0;

  /// Semua nama container di pod-pod ini, untuk pilihan
  /// [LogOptions.containers].
  Set<String> get containerNames => Set.unmodifiable(_containerNames);
  var _containerNames = <String>{};

  /// Kegagalan seluruh sesi (pod tidak bisa didaftar, kredensial ditolak).
  /// Kegagalan satu sumber ada di [LogSource.reason].
  KubeFailure? get failure => _failure;
  KubeFailure? _failure;

  /// Daftar pod belum pernah selesai dimuat.
  bool get loading => !_listed && _failure == null && !_paused;
  bool _listed = false;

  bool get paused => _paused;
  bool _paused = false;

  /// Menunggu [cluster] tersambung lagi.
  bool get offline => _client == null;

  bool _disposed = false;
  KubeClient? _client;
  late Object _route;
  bool _troubled = false;
  bool _authStopped = false;
  Timer? _recoverTimer;
  final _sinceRecovery = Stopwatch();

  ResourceStore? _pods;
  ResourceStore? _owners;
  Timer? _storeRetry;
  int _storeAttempt = 0;

  /// Daftar pod tidak boleh dibaca, tetapi pod tunggalnya diketahui.
  bool _podOnly = false;
  late Map<String, dynamic> _pod = object;

  /// uid perantara (ReplicaSet, RC, Job) milik workload ini, kumulatif.
  final _ownerUids = <String>{};

  final _readers = <_Reader>[];
  final _byKey = <String, _Reader>{};
  final _colors = <String, int>{};

  String get _ns => _str(_map(object['metadata'])['namespace']);
  String get _name => _str(_map(object['metadata'])['name']);
  String get _uid => _str(_map(object['metadata'])['uid']);
  bool get _single => type.kind == 'Pod';

  // --- Kendali --------------------------------------------------------------

  /// Terapkan [o]. `previous` atau `tailLines` yang berubah mulai dari awal;
  /// selain itu yang sudah tampil dipertahankan (kecuali baris container yang
  /// tidak lagi dipilih).
  void setOptions(LogOptions o) {
    if (_disposed) return;
    final old = _options;
    _options = o;
    buffer.maxLines = max(1, o.maxLines);
    if (o.previous != old.previous || o.tailLines != old.tailLines) {
      _restart();
    } else {
      if (!setEquals(o.containers, old.containers)) {
        for (final r in List.of(_readers)) {
          if (!(o.containers?.contains(r.source.container) ?? true)) {
            _forget(r);
            buffer.removeSource(r.source);
          }
        }
      }
      if (o.follow != old.follow) _followChanged();
      _reconcile();
    }
    _changed();
  }

  void _followChanged() {
    for (final r in _readers) {
      if (_options.follow) {
        if (r.done && !r.gone) {
          r
            ..done = false
            ..finished = null;
          _state(r, LogSourceState.reconnecting);
        }
      } else if (r.sub != null) {
        r
          ..cut()
          ..done = true;
        _unsettle(r);
        _state(r, LogSourceState.ended);
      }
    }
  }

  /// Buang semuanya dan baca lagi dari ekor.
  void _restart() {
    for (final r in List.of(_readers)) {
      _forget(r);
    }
    _endRound(drop: true);
    buffer.clear();
    _beginRound();
    _reconcile();
  }

  /// Lepaskan semua koneksi; isi yang ada tetap tampil. [resume] melanjutkan
  /// dari baris terakhir tiap sumber.
  void pause() {
    if (_disposed || _paused) return;
    _paused = true;
    _detach();
    for (final r in _readers) {
      if (!r.settledForGood) _state(r, LogSourceState.paused);
    }
    _changed();
  }

  void resume() {
    if (_disposed || !_paused) return;
    _paused = false;
    _attach(cluster.client);
  }

  /// "Coba lagi" dari pengguna, sesudah [failure] atau sumber yang gagal.
  /// Kredensial yang ditolak menyambungkan ulang seluruh cluster.
  void retry() {
    if (_disposed || !supports(type)) return;
    if (cluster.userRetry(_failure)) return;
    _paused = false;
    _attach(cluster.client);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    cluster.removeListener(_onCluster);
    buffer.onPending = null;
    _detach();
    _recoverTimer?.cancel();
    _notifyTimer?.cancel();
    _chokeTimer?.cancel();
    buffer.clear();
    super.dispose();
  }

  // --- Cluster --------------------------------------------------------------

  void _onCluster() {
    if (_disposed || !supports(type)) return;
    final client = cluster.client;
    final troubled = cluster.trouble != null;
    final recovered = _troubled && !troubled;
    _troubled = troubled;
    if (!identical(client, _client)) {
      if (_paused) return;
      _attach(client);
    } else if (recovered && client != null) {
      _recover();
    }
  }

  /// Cluster menjawab lagi sesudah gangguan: stream yang diam mungkin sudah
  /// mati tanpa kabar, jadi semuanya dibuka ulang (dengan jarak minimum,
  /// supaya gangguan yang berkedip tidak menjadi badai permintaan).
  void _recover() {
    if (_paused || _authStopped || _recoverTimer != null) return;
    final wait = _sinceRecovery.isRunning
        ? timing.recoveryGap - _sinceRecovery.elapsed
        : Duration.zero;
    _recoverTimer = Timer(wait.isNegative ? Duration.zero : wait, () {
      _recoverTimer = null;
      if (_paused || _authStopped || cluster.trouble != null) return;
      _sinceRecovery
        ..reset()
        ..start();
      _attach(cluster.client);
    });
  }

  /// Tutup stream dan store; letak baca tiap sumber dipertahankan.
  void _detach() {
    for (final r in _readers) {
      if (r.settledForGood) {
        r.cut();
      } else if (r.gone) {
        // Namanya tidak bisa diminta lagi: yang belum terbaca hilang.
        _endGone(r, cut: true);
      } else {
        r
          ..cut()
          ..broken = r.everOpened;
      }
    }
    _endRound();
    _storeRetry?.cancel();
    _storeRetry = null;
    _pods?.dispose();
    _owners?.dispose();
    _pods = _owners = null;
  }

  /// Mulai (lagi) lewat [client]; null = cluster sedang terputus.
  void _attach(KubeClient? client) {
    _detach();
    _client = client;
    _authStopped = false;
    _failure = null;
    _storeAttempt = 0;
    for (final r in _readers) {
      r
        ..attempt = 0
        ..failed = false;
      final s = r.source.state;
      if (s != LogSourceState.ended) {
        _state(
          r,
          r.everOpened || s == LogSourceState.failed
              ? LogSourceState.reconnecting
              : LogSourceState.connecting,
        );
      }
    }
    _changed();
    if (client == null || cluster.disposed) return;
    if (_podOnly && _route != cluster.routeIdentity) {
      // Tanpa daftar pod, uid-nya tidak bisa dipastikan di cluster lain.
      _failure = KubeFailure(
        KubeFailureKind.other,
        'Tab ini sekarang tersambung ke cluster lain.',
        hint: 'Buka log pod-nya lagi dari daftar.',
      );
      return;
    }
    _route = cluster.routeIdentity;
    _podOnly = false;
    _beginRound();
    _startStores(client);
  }

  void _startStores(KubeClient client) {
    ResourceStore open(String group, String plural, String? selector,
        {String? field}) {
      final t =
          cluster.discovery?.byPlural(group, plural) ??
          KubeResourceType(
            group: group,
            version: 'v1',
            kind: '',
            plural: plural,
            namespaced: true,
          );
      final s = ResourceStore(
        client,
        t,
        namespaces: {_ns},
        labelSelector: selector,
        fieldSelector: field,
        notifyInterval: timing.notify,
      );
      s.addListener(_onStore);
      unawaited(s.start());
      return s;
    }

    final selector = _map(object['spec'])['selector'];
    final labels = labelSelectorOf(selector);
    String? podLabels;
    switch (type.kind) {
      case 'Pod':
        _pods = open('', 'pods', null, field: 'metadata.name=$_name');
        return;
      case 'Deployment':
        podLabels = labels;
        _owners = open('apps', 'replicasets', labels);
      case 'DeploymentConfig':
        // Selector-nya bisa diubah, dan RC lama memakai yang lama.
        podLabels = labelSelectorOf({'matchLabels': selector});
        _owners = open('', 'replicationcontrollers', null);
      case 'ReplicationController':
        podLabels = labelSelectorOf({'matchLabels': selector});
      case 'CronJob':
        // Label jobTemplate bisa berubah; semua pod Job membawa `job-name`.
        podLabels = 'job-name';
        _owners = open('batch', 'jobs', null);
      default:
        podLabels = labels;
    }
    _pods = open('', 'pods', podLabels);
  }

  void _onStore() {
    if (_disposed || _paused) return;
    for (final s in [?_owners, ?_pods]) {
      final f = s.failure;
      if (f == null) continue;
      if (f.kind == KubeFailureKind.auth) return _stopAuth(f);
      final permanent =
          f.kind == KubeFailureKind.forbidden ||
          f.kind == KubeFailureKind.notFound ||
          f.kind == KubeFailureKind.tooOld;
      if (permanent && !s.complete) {
        if (_single) {
          // Boleh membaca pod ini tetapi tidak mendaftar pod: pakai objek
          // yang sudah ada.
          _podOnly = true;
          break;
        }
        if (_failure == null) {
          _failure = f;
          _endRound();
          _changed();
        }
        return;
      }
      _storeRetry ??= Timer(
        permanent ? const Duration(seconds: 30) : timing.backoff(_storeAttempt++),
        () {
          _storeRetry = null;
          if (!s.disposed) unawaited(s.retry());
        },
      );
    }
    if (_pods?.live ?? false) _storeAttempt = 0;
    _reconcile();
  }

  void _stopAuth(KubeFailure f) {
    if (_authStopped) return;
    _authStopped = true;
    _failure = f;
    _storeRetry?.cancel();
    _storeRetry = null;
    for (final r in _readers) {
      // Stream yang masih mengalir dibiarkan; yang lain tidak dicoba lagi.
      if (r.sub != null || r.settledForGood) continue;
      r.cut();
      _unsettle(r);
      _state(r, LogSourceState.failed, f.message);
    }
    _changed();
  }

  // --- Pod dan sumber -------------------------------------------------------

  List<Map<String, dynamic>>? _matchingPods() {
    if (_podOnly) return [_pod];
    final pods = _pods;
    if (pods == null || !pods.complete) return null;
    bool ownedBy(Map<String, dynamic> o, bool Function(String uid) test) =>
        _maps(_map(o['metadata'])['ownerReferences'])
            .any((r) => test(_str(r['uid'])));
    final owners = _owners;
    if (owners != null) {
      if (!owners.complete) return null;
      for (final o in owners.items) {
        if (ownedBy(o, (u) => u == _uid)) {
          _ownerUids.add(_str(_map(o['metadata'])['uid']));
        }
      }
    }
    return [
      for (final p in pods.items)
        if (_single
            ? _uid.isEmpty || _str(_map(p['metadata'])['uid']) == _uid
            : _uid.isNotEmpty &&
                  ownedBy(
                    p,
                    owners == null ? (u) => u == _uid : _ownerUids.contains,
                  ))
          p,
    ];
  }

  /// Samakan sumber dengan daftar pod terbaru, lalu buka yang perlu dibuka.
  void _reconcile() {
    if (_disposed || _paused || _client == null) return;
    final pods = _matchingPods();
    if (pods == null) return;
    final first = !_listed;
    _listed = true;

    final found = <String, _Candidate>{};
    final names = <String>{};
    for (final p in pods) {
      final meta = _map(p['metadata']);
      final spec = _map(p['spec']);
      var order = 0;
      for (final (field, kind) in const [
        ('initContainers', LogContainerKind.init),
        ('containers', LogContainerKind.main),
        ('ephemeralContainers', LogContainerKind.ephemeral),
      ]) {
        for (final c in _maps(spec[field])) {
          final name = _str(c['name']);
          names.add(name);
          if (!(_options.containers?.contains(name) ?? true)) continue;
          final cand = _Candidate(
            _str(meta['name']),
            _str(meta['uid']),
            name,
            kind,
            _str(meta['creationTimestamp']),
            order++,
            _Status.of(p, name),
          );
          found[cand.key] = cand;
        }
      }
    }
    if (!setEquals(names, _containerNames)) {
      _containerNames = names;
      _changed();
    }

    for (final e in _byKey.entries) {
      final r = e.value;
      final c = found.remove(e.key);
      if (c == null) {
        _podGone(r);
      } else {
        _statusChanged(r, c.status);
      }
    }
    _admit(found.values.toList());
    if (_waitingPods) {
      _waitingPods = false;
      _round?.addAll([
        for (final r in _readers)
          if (!r.settledForGood && r.source.state != LogSourceState.waiting) r,
      ]);
    }
    for (final r in List.of(_readers)) {
      _sync(r);
    }
    _waitingOrDone();
    _prune();
    if (first) _changed();
  }

  bool _reconciling = false;

  /// Ada sumber yang menunggu stream lain berakhir.
  bool _crowded = false;
  void _streamFreed() {
    if (!_crowded) return;
    _crowded = false;
    _reconcileSoon();
  }

  /// Ada tempat kosong untuk sumber yang belum dibaca.
  void _reconcileSoon() {
    if (_reconciling) return;
    _reconciling = true;
    scheduleMicrotask(() {
      _reconciling = false;
      _reconcile();
    });
  }

  /// Tambahkan sumber baru sebanyak yang muat: yang masih hidup didahulukan,
  /// lalu container utama, lalu pod terbaru. Yang sudah selesai hanya mengisi
  /// tempat kosong, jadi ribuan pod Job lama tidak dibaca bergiliran. Tempat
  /// baru kosong bila pod-nya hilang atau container-nya benar-benar selesai.
  void _admit(List<_Candidate> cands) {
    const rank = {
      LogContainerKind.main: 0,
      LogContainerKind.ephemeral: 1,
      LogContainerKind.init: 2,
    };
    cands.sort((a, b) {
      if (a.live != b.live) return a.live ? -1 : 1;
      final k = rank[a.kind]!.compareTo(rank[b.kind]!);
      if (k != 0) return k;
      final t = b.created.compareTo(a.created);
      return t != 0 ? t : a.pod.compareTo(b.pod);
    });
    var active = 0;
    var present = 0;
    for (final r in _readers) {
      if (!r.gone) present++;
      if (r.holdsSlot) active++;
    }
    final chosen = <_Candidate>[];
    for (final c in cands) {
      if (active >= kMaxLogSources) break;
      if (!c.live && present >= kMaxLogSources) break;
      chosen.add(c);
      active++;
      present++;
    }
    if (_omitted != cands.length - chosen.length) {
      _omitted = cands.length - chosen.length;
      _changed();
    }
    chosen.sort((a, b) {
      final p = a.pod.compareTo(b.pod);
      return p != 0 ? p : a.order.compareTo(b.order);
    });
    for (final c in chosen) {
      final r = _Reader(
        LogSource(
          namespace: _ns,
          pod: c.pod,
          podUid: c.uid,
          container: c.container,
          kind: c.kind,
          colorIndex: _colors.putIfAbsent(
            '${c.pod}/${c.container}',
            () => _colors.length,
          ),
        ),
        c.status,
      );
      _readers.add(r);
      _byKey[c.key] = r;
      _changed();
    }
  }

  /// Sumber pod lama yang barisnya sudah habis terbuang tidak disimpan terus
  /// (CronJob bisa membuat satu pod per menit berhari-hari).
  void _prune() {
    var gone = _readers.where((r) => r.gone).length;
    for (final r in List.of(_readers)) {
      if (gone <= kMaxLogSources) return;
      if (r.gone && r.settledForGood && r.source.lines == 0) {
        _forget(r);
        gone--;
      }
    }
  }

  void _forget(_Reader r) {
    r.cut();
    _unsettle(r);
    _held?.removeWhere((l) => identical(l.source, r.source));
    _readers.remove(r);
    _byKey.removeWhere((_, v) => identical(v, r));
  }

  void _podGone(_Reader r) {
    if (r.gone) return;
    r.gone = true;
    if (r.settledForGood) return;
    if (r.sub == null) return _endGone(r);
    // Server menutupnya sendiri sesudah baris terakhir.
    r.grace = Timer(timing.podGrace, () => _endGone(r, cut: true));
  }

  /// [cut]: stream-nya masih mengalir saat diputus.
  void _endGone(_Reader r, {bool cut = false}) {
    final lost = cut || r.broken || r.cursor.catching || _unopened(r);
    r.cut();
    if (lost && !r.done) {
      _mark(r, 'pod dihapus sebelum log-nya selesai dibaca; baris '
          'terakhirnya mungkin hilang');
    }
    _unsettle(r);
    _state(r, LogSourceState.ended, 'Pod sudah dihapus.');
    _streamFreed();
  }

  /// Container-nya punya instans yang belum pernah dibuka (mis. hidup lagi
  /// lalu menunggu tempat).
  bool _unopened(_Reader r) {
    final s = r.status;
    if (_options.previous || s.instance == null) return false;
    if (s.instance == r.finished || s.instance == r.instance) return false;
    if (!r.everOpened) return true;
    if (r.instance == null) return false; // tidak pasti, sudah ditandai
    // Baris dari sesudah instans ini mulai: yang terbaca sudah dia.
    final anchor = r.cursor.anchor;
    final started = s.startedNanos;
    return anchor == null ||
        started == null ||
        anchor < started + 1000000000;
  }

  void _statusChanged(_Reader r, _Status s) {
    final old = r.status;
    r.status = s;
    if (old.instance == s.instance && old.running == s.running) return;
    if (r.retry != null && (r.idle || old.instance != s.instance)) {
      r.retry!.cancel();
      r
        ..retry = null
        ..idle = false;
    }
  }

  // --- Membuka stream -------------------------------------------------------

  /// Buka stream [r] bila masih ada yang perlu dibaca dan tidak ada yang
  /// sedang berjalan atau dijadwalkan.
  void _sync(_Reader r) {
    if (_disposed || _paused || _client == null || cluster.disposed) return;
    if (r.gone || r.failed || r.busy || r.retry != null) return;
    if (r.done) {
      _unsettle(r);
      return _state(r, LogSourceState.ended, r.source.reason);
    }
    if (!_freshen(r)) return;
    final s = r.status;
    if (!_podOnly && s.instance == null) {
      _unsettle(r);
      return s.waiting
          ? _state(r, LogSourceState.waiting, s.waitingText)
          : _state(r, LogSourceState.ended, s.endedText);
    }
    if (s.instance != null && s.instance == r.finished) {
      r.broken = false;
      _unsettle(r);
      return s.waiting
          ? _state(r, LogSourceState.waiting, s.waitingText)
          : _state(r, LogSourceState.ended, s.endedText);
    }
    if (_authStopped) {
      _unsettle(r);
      return _state(r, LogSourceState.failed, _failure?.message);
    }
    // Container lama yang hidup lagi bisa melebihi batas.
    if (_readers.where((x) => x.busy).length >= kMaxLogSources) {
      _crowded = true;
      _unsettle(r);
      return _state(
        r,
        LogSourceState.waiting,
        'Menunggu tempat: paling banyak $kMaxLogSources log dibuka sekaligus.',
      );
    }
    // Nama pod StatefulSet dipakai ulang: jangan minta ulang lewat nama
    // sebelum daftar pod kembali mengikuti cluster.
    final pods = _pods;
    if (!_podOnly &&
        r.everOpened &&
        pods != null &&
        !pods.live &&
        !pods.polled &&
        pods.failure == null) {
      return;
    }
    _state(
      r,
      r.everOpened ? LogSourceState.reconnecting : LogSourceState.connecting,
    );
    final client = _client!;
    final gen = ++r.generation;
    r.ticket = client.logGate.enter(() {
      // Bisa dipanggil sebelum enter() selesai, jadi dikirim sesudahnya.
      scheduleMicrotask(() {
        if (_disposed || r.generation != gen) return;
        if (_freshen(r)) _request(r, gen, client);
      });
    });
  }

  /// Baca status pod langsung dari store (notifikasinya digabung, jadi bisa
  /// tertinggal). false: pod itu sudah tidak ada, atau sudah diganti pod lain
  /// bernama sama, sehingga namanya tidak boleh diminta lagi.
  bool _freshen(_Reader r) {
    final pods = _pods;
    if (_podOnly || pods == null || !pods.complete) return true;
    final p = pods.find(_ns, r.source.pod);
    if (p != null && _str(_map(p['metadata'])['uid']) == r.source.podUid) {
      r.status = _Status.of(p, r.source.container);
      return true;
    }
    _podGone(r);
    return false;
  }

  static const _gapText =
      'sebagian baris mungkin hilang: log di server sudah dirotasi, atau '
      'terlalu banyak sejak terakhir tersambung';

  void _request(_Reader r, int gen, KubeClient client) {
    final s = r.status;
    final resumeTail = _options.maxLines + _resumeSlack;

    // Baris yang jelas lebih baru dari mulainya instans ini berasal darinya,
    // walau status pod waktu itu masih menyebut yang lama.
    final anchor = r.cursor.anchor;
    final started = s.startedNanos;
    if (anchor != null && started != null && anchor >= started + 1000000000) {
      r.instance = s.instance;
    }
    final changed =
        r.instance != null && s.instance != null && s.instance != r.instance;
    var read = _Read.current;
    var restarted = false;
    if (_options.previous) {
      read = _Read.previous;
    } else if (changed) {
      if (!r.oldDone && r.finished != r.instance && s.last == r.instance) {
        read = _Read.oldEnd;
      } else {
        restarted = true;
        if (r.finished != r.instance && !r.oldDone) r.oldLost = true;
      }
    }

    final int? tail;
    DateTime? since;
    if (restarted) {
      tail = resumeTail;
    } else if (!r.cursor.isEmpty) {
      since = r.cursor.since;
      tail = resumeTail;
      r.cursor.reopen(r.gapShown ? null : _gapText);
    } else if (r.wantAll) {
      tail = resumeTail;
      r.cursor.reopen(null);
    } else if (r.from != null) {
      since = r.from;
      tail = resumeTail;
      r.cursor.reopen(null);
    } else {
      tail = _share;
      r.cursor.reopen(null);
    }
    final complete = read != _Read.current || (!s.running && s.instance != null);
    r
      ..progressed = false
      ..received = 0
      ..expected = since == null && !restarted ? tail : 1 << 30
      ..parser = LogLineParser((ns, text, wide) => _line(r, ns, text, wide));

    final open = Stopwatch()..start();
    bool stale() => _disposed || r.generation != gen;
    r.sub = client
        .openLog(
          _ns,
          r.source.pod,
          LogQuery(
            container: r.source.container,
            follow: _options.follow && read == _Read.current,
            tailLines: tail,
            sinceTime: since,
            previous: read != _Read.current,
          ),
          onOpen: () {
            if (stale()) return;
            _opened(r, read, restarted: restarted);
          },
        )
        .listen(
          (data) {
            if (!stale()) _data(r, data);
          },
          onError: (Object e) {
            if (stale()) return;
            _failed(r, read, describeKubeError(e, context: client.context));
          },
          onDone: () {
            if (stale()) return;
            if (open.elapsed >= timing.healthy) r.attempt = 0;
            _ended(r, read, s.instance, complete: complete);
          },
          cancelOnError: true,
        );
    if (_choked) r.sub!.pause();
  }

  /// Ekor per sumber, supaya semuanya bersama-sama muat di penyangga.
  int get _share {
    final o = _options;
    if (o.tailLines <= 0) return 0;
    final n = max(1, _readers.where((r) => !r.gone).length);
    return min(o.tailLines, max(10, o.maxLines ~/ n));
  }

  void _opened(_Reader r, _Read read, {required bool restarted}) {
    r
      ..ticket?.release()
      ..ticket = null
      ..everOpened = true
      ..broken = false;
    if (restarted) {
      final s = r.status;
      final skipped = s.restarts - r.restarts - 1;
      _mark(
        r,
        [
          'container dimulai ulang',
          if (skipped > 0) ' (${skipped + 1} kali; log di antaranya dilewati)',
          if (r.oldLost) '; akhir log sebelumnya mungkin tidak lengkap',
        ].join(),
      );
      r
        ..cursor.clear()
        ..wantAll = true
        ..instance = s.instance
        ..oldDone = false
        ..oldLost = false;
    } else if (read == _Read.current) {
      r.instance ??= r.status.instance;
    }
    if (read == _Read.current) r.restarts = r.status.restarts;
    if (_options.tailLines <= 0 && r.cursor.isEmpty) {
      r.from ??= DateTime.now()
          .add(_client?.clockOffset ?? Duration.zero)
          .subtract(const Duration(seconds: 1));
    }
    _state(r, LogSourceState.streaming);
    _quiet(r);
    if (r.cursor.catching) {
      r.notice = Timer(timing.gapNotice, () => _takeGap(r));
    }
  }

  /// Anggap [r] selesai mengirim ekornya bila diam selama `settle`.
  void _quiet(_Reader r) {
    r.settle?.cancel();
    r.settle = null;
    if (_round == null && !r.cursor.isEmpty) return;
    r.settle = Timer(timing.settle, () {
      r.settle = null;
      // Tersambung tetapi kosong: apa pun yang datang kelak adalah baru.
      if (r.cursor.isEmpty && r.from == null) r.wantAll = true;
      _unsettle(r);
    });
  }

  // --- Data -----------------------------------------------------------------

  /// Mengurai memakan waktu thread UI. Dalam tiap jendela [_window] paling
  /// lama [_busyLimit]; lebih dari itu semua stream dijeda sampai jendela
  /// berikutnya dan TCP menahan server, jadi tidak ada yang hilang.
  static const _window = Duration(milliseconds: 32);
  static const _busyLimit = Duration(milliseconds: 14);
  final _busy = Stopwatch();
  final _windowAge = Stopwatch()..start();
  Timer? _chokeTimer;
  bool _choked = false;

  void _data(_Reader r, List<int> data) {
    if (_windowAge.elapsed >= _window) {
      _windowAge.reset();
      _busy.reset();
    }
    _busy.start();
    r.parser?.add(data);
    _busy.stop();
    _quiet(r);
    if (_round != null && r.received >= r.expected) _unsettle(r);
    if (_choked || _busy.elapsed < _busyLimit) return;
    _choked = true;
    for (final x in _readers) {
      x.sub?.pause();
    }
    final rest = _window - _windowAge.elapsed;
    _chokeTimer = Timer(
      rest < const Duration(milliseconds: 4)
          ? const Duration(milliseconds: 4)
          : rest,
      () {
        _choked = false;
        _windowAge.reset();
        _busy.reset();
        for (final x in List.of(_readers)) {
          x.sub?.resume();
        }
      },
    );
  }

  void _line(_Reader r, int? ns, String text, bool wide) {
    r.received++;
    if (!r.cursor.accept(ns, text)) return;
    if (ns != null) {
      if (!r.progressed) {
        r
          ..progressed = true
          ..attempt = 0;
      }
      if (r.cursor.marker != null) _takeGap(r);
      r.gapShown = false;
    }
    _emit(LogLine(nanos: ns, source: r.source, text: text, wide: wide));
  }

  /// Tampilkan penanda celah yang tertunda.
  void _takeGap(_Reader r) {
    r.notice?.cancel();
    r.notice = null;
    final m = r.cursor.marker;
    if (m == null) return;
    r
      ..cursor.marker = null
      ..gapShown = true;
    // Bisa juga instans baru yang statusnya belum sampai.
    if (r.status.instance == r.instance) r.instance = null;
    _mark(r, m);
  }

  void _mark(_Reader r, String text) =>
      _emit(LogLine.marker(r.source, text));

  // --- Akhir stream ---------------------------------------------------------

  /// Server mengakhiri stream dengan rapi. [complete]: yang dibaca sudah
  /// tidak bertambah saat diminta, jadi isinya utuh.
  void _ended(
    _Reader r,
    _Read read,
    String? instance, {
    required bool complete,
  }) {
    final once = !_options.follow || read == _Read.previous;
    if (complete || once || r.gone) {
      r.parser?.finish();
      if (read != _Read.oldEnd || r.cursor.marker != null) _takeGap(r);
    }
    _closed(r);
    if (read == _Read.oldEnd) {
      r.oldDone = true;
    } else if (once) {
      r.done = true;
    } else if (complete) {
      r.finished = instance;
    }
    if (r.gone) return _endGone(r);
    if (once && read != _Read.oldEnd) {
      _unsettle(r);
      return _state(
        r,
        LogSourceState.ended,
        read == _Read.previous ? 'Akhir log instans sebelumnya.' : null,
      );
    }
    if (read == _Read.oldEnd || complete) return _sync(r);
    _unsettle(r);
    _later(r, idle: true);
    if (_podOnly) unawaited(_refreshPod(r));
  }

  void _failed(_Reader r, _Read read, KubeFailure f) {
    _closed(r);
    r.broken = r.everOpened;
    if (r.gone) return _endGone(r);
    if (f.kind == KubeFailureKind.auth) {
      r.retry = null;
      return _stopAuth(f);
    }
    if (f.status == 400 || f.status == 404) {
      if (read == _Read.oldEnd) {
        // Instans lama sudah dibersihkan; lanjut ke yang baru.
        r
          ..oldDone = true
          ..oldLost = true;
        return _sync(r);
      }
      if (f.status == 400 && read == _Read.previous) {
        r.done = true;
        _unsettle(r);
        return _state(
          r,
          LogSourceState.ended,
          r.status.restarts > 0
              ? 'Log sebelum restart terakhir sudah tidak ada di server.'
              : 'Container ini belum pernah dimulai ulang, jadi tidak ada log '
                    'sebelumnya.',
        );
      }
      if (f.status == 400) {
        // Status yang kita tahu sedikit tertinggal dari kubelet.
        _unsettle(r);
        _later(r, idle: true);
        if (_podOnly) unawaited(_refreshPod(r));
        return _state(
          r,
          LogSourceState.waiting,
          f.message.contains('waiting to start') || r.status.waiting
              ? r.status.waitingText
              : f.message,
        );
      }
    }
    if (f.kind == KubeFailureKind.forbidden ||
        f.kind == KubeFailureKind.tooOld ||
        (_podOnly && f.kind == KubeFailureKind.notFound)) {
      r.failed = true;
      _unsettle(r);
      return _state(r, LogSourceState.failed, f.message);
    }
    _unsettle(r);
    _later(r);
    _state(r, LogSourceState.reconnecting, f.message);
  }

  /// Bereskan stream yang sudah berakhir.
  void _closed(_Reader r) {
    r
      ..ticket?.release()
      ..ticket = null
      ..sub = null
      ..parser = null
      ..generation += 1;
    r.settle?.cancel();
    r.settle = null;
    r.notice?.cancel();
    r.notice = null;
    _streamFreed();
  }

  void _later(_Reader r, {bool idle = false}) {
    if (_authStopped) return _sync(r);
    if (_paused || cluster.disposed) return;
    r
      ..idle = idle
      ..retry = Timer(timing.backoff(r.attempt++), () {
        r
          ..retry = null
          ..idle = false;
        _sync(r);
      });
    if (idle) _state(r, LogSourceState.reconnecting);
  }

  /// Tanpa izin mendaftar pod, statusnya dibaca satu per satu.
  Future<void> _refreshPod(_Reader r) async {
    final client = _client;
    if (client == null) return;
    const pods = KubeResourceType(
      group: '',
      version: 'v1',
      kind: 'Pod',
      plural: 'pods',
      namespaced: true,
    );
    try {
      final p = await client.getJson(pods.path(namespace: _ns, name: _name));
      if (_disposed || !identical(client, _client)) return;
      if (_uid.isNotEmpty && _str(_map(p['metadata'])['uid']) != _uid) {
        return _podGone(r);
      }
      _pod = p;
      _reconcile();
    } on KubeFailure catch (e) {
      if (_disposed || !identical(client, _client)) return;
      if (e.kind == KubeFailureKind.notFound) _podGone(r);
    }
  }

  // --- Penggabungan menurut waktu -------------------------------------------

  /// Sumber yang ekornya masih ditunggu; null = tidak sedang menggabungkan.
  Set<_Reader>? _round;
  List<LogLine>? _held;
  int _heldBytes = 0;
  bool _waitingPods = false;
  Timer? _roundTimer;

  void _beginRound() {
    _endRound();
    _round = {};
    _held = [];
    _heldBytes = 0;
    _waitingPods = true;
  }

  /// Daftar sumber sudah diketahui: mulai batas waktu, atau selesai bila
  /// tidak ada yang ditunggu.
  void _waitingOrDone() {
    final round = _round;
    if (round == null || _waitingPods) return;
    if (round.isEmpty) return _endRound();
    _roundTimer ??= Timer(timing.mergeLimit, _endRound);
  }

  void _unsettle(_Reader r) {
    final round = _round;
    if (round == null || !round.remove(r) || _waitingPods) return;
    if (round.isEmpty) _endRound();
  }

  void _emit(LogLine l) {
    final held = _held;
    if (held == null) {
      buffer.add(l);
      return _changed();
    }
    held.add(l);
    _heldBytes += l.cost;
    if (held.length > 2 * max(1000, _options.maxLines) ||
        _heldBytes > buffer.maxBytes) {
      _endRound();
    }
  }

  /// Gabungkan yang tertahan menurut waktu. Waktu tiap baris dinaikkan ke
  /// waktu tertinggi sebelumnya di sumber yang sama, sehingga urutan server
  /// tidak pernah terbalik.
  void _endRound({bool drop = false}) {
    _roundTimer?.cancel();
    _roundTimer = null;
    final held = _held;
    _round = null;
    _held = null;
    _waitingPods = false;
    if (drop || held == null || held.isEmpty) return;
    final top = <LogSource, int>{};
    final keys = [
      for (final l in held)
        top[l.source] = max(top[l.source] ?? 0, l.nanos ?? 0),
    ];
    final order = [for (var i = 0; i < held.length; i++) i]
      ..sort((a, b) {
        final t = keys[a].compareTo(keys[b]);
        return t != 0 ? t : a.compareTo(b);
      });
    for (final i in order) {
      buffer.add(held[i]);
    }
    _changed();
  }

  // --- Notifikasi -----------------------------------------------------------

  Timer? _notifyTimer;
  final _sinceNotify = Stopwatch();

  void _state(_Reader r, LogSourceState s, [String? reason]) {
    if (r.source.state == s && r.source.reason == reason) return;
    r.source
      ..state = s
      ..reason = reason;
    if (_omitted > 0 && r.settledForGood) _reconcileSoon();
    _changed();
  }

  void _changed() {
    if (_disposed || _notifyTimer != null) return;
    final wait = _sinceNotify.isRunning
        ? timing.notify - _sinceNotify.elapsed
        : Duration.zero;
    _notifyTimer = Timer(wait.isNegative ? Duration.zero : wait, () {
      _notifyTimer = null;
      if (_disposed) return;
      _sinceNotify
        ..reset()
        ..start();
      notifyListeners();
    });
  }
}
