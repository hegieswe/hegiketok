// Koleksi objek Kubernetes yang hidup untuk satu tipe (opsional dibatasi ke
// beberapa namespace): LIST bertahap lalu WATCH dari resourceVersion daftar,
// diperbarui inkremental. Inilah mesin data di balik setiap tabel Kubernetes.
//
// - Satu "feed" (LIST+WATCH) per namespace yang dipilih, atau satu feed untuk
//   semua namespace / tipe cluster-scoped.
// - Objek dikunci `namespace/name`, diurutkan nama lalu namespace. Event
//   tunggal memakai pencarian biner (tanpa urut ulang); halaman LIST cukup
//   menandai daftar "kotor" dan diurutkan sekali saat notifikasi.
// - 410 Gone (saat watch dibuka, event ERROR, atau token `continue`) → LIST
//   ulang otomatis. Watch yang putus → sambung ulang dengan backoff dari
//   resourceVersion terakhir. LIST yang gagal → [ResourceStore.failure],
//   objek yang sudah ada dipertahankan; [ResourceStore.retry] memulihkan.
// - Notifikasi listener dikelompokkan (paling banyak satu per
//   [ResourceStore.notifyInterval]).
import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'kube_client.dart';
import 'kube_errors.dart';

/// Backoff sambung ulang watch: ~1 dtk, berlipat dua tiap percobaan gagal,
/// maks 30 dtk, jitter ±20%.
Duration defaultWatchBackoff(int attempt, [Random? random]) {
  const maxMs = 30000;
  final base = attempt >= 15 ? maxMs : min(maxMs, 1000 << attempt);
  final jitter = 0.8 + (random ?? _rng).nextDouble() * 0.4;
  return Duration(milliseconds: min(maxMs, (base * jitter).round()));
}

final _rng = Random();

/// Watch yang hidup selama ini dianggap sehat walau tanpa event.
const healthyWatchAge = Duration(seconds: 10);

/// Berapa kali 410 beruntun pada LIST ditoleransi sebelum jadi [failure].
const _maxGoneRelists = 3;

class _Entry {
  _Entry(this.sortKey, this.object);

  /// `name\u0000namespace` — urut nama, lalu namespace.
  final String sortKey;
  Map<String, dynamic> object;
}

/// Satu LIST+WATCH (per namespace, atau null = semua / cluster-scoped).
class _Feed {
  _Feed(this.namespace);

  final String? namespace;

  /// Kunci objek milik feed ini (untuk membuang objek basi setelah LIST).
  final keys = <String>{};
  String? resourceVersion;

  /// Naik tiap LIST/WATCH baru; callback dari generasi lama diabaikan.
  int generation = 0;
  StreamSubscription<KubeListPage>? listSub;
  StreamSubscription<KubeWatchEvent>? watchSub;
  Timer? retryTimer;
  Completer<void>? listDone;

  /// Giliran LIST ([KubeClient.listGate]) yang dipegang atau ditunggu.
  KubeTicket? ticket;

  /// Percobaan beruntun (sambung ulang watch / LIST ulang karena 410) yang
  /// tidak menghasilkan watch sehat. Hanya watch sehat atau [retry] yang
  /// mengembalikannya ke 0.
  int attempt = 0;

  /// Watch sedang terbuka (server sudah menerimanya).
  bool watching = false;

  /// Sejak LIST terakhir selesai (untuk mengenali 410 beruntun).
  Stopwatch? listedAt;
  int goneStreak = 0;
  bool loading = false;
  bool complete = false;
  KubeFailure? failure;

  void stop() {
    generation++;
    // Galat generator LIST yang datang setelah batal muncul lewat future
    // cancel(); abaikan agar tidak jadi galat async tak tertangani.
    listSub?.cancel().ignore();
    watchSub?.cancel().ignore();
    releaseTurn();
    watching = false;
    listSub = null;
    watchSub = null;
    retryTimer?.cancel();
    retryTimer = null;
    loading = false;
    _finishList();
  }

  void releaseTurn() {
    final t = ticket;
    ticket = null;
    t?.release();
  }

  void _finishList() {
    final d = listDone;
    listDone = null;
    if (d != null && !d.isCompleted) d.complete();
  }
}

class ResourceStore extends ChangeNotifier {
  ResourceStore(
    this.client,
    this.type, {
    Set<String> namespaces = const {},
    this.fieldSelector,
    this.labelSelector,
    this.pageSize = 500,
    this.pollInterval = const Duration(minutes: 1),
    this.notifyInterval = const Duration(milliseconds: 50),
    Duration Function(int attempt)? backoff,
    DateTime Function()? now,
  }) : _backoff = backoff ?? defaultWatchBackoff,
       _now = now ?? DateTime.now,
       // Verb tidak diumumkan sama sekali: anggap bisa di-watch.
       _polled = type.verbs.isNotEmpty && !type.supports('watch') {
    final scoped = type.namespaced && namespaces.isNotEmpty;
    _feeds = [
      if (scoped)
        for (final ns in (namespaces.toList()..sort())) _Feed(ns)
      else
        _Feed(null),
    ];
  }

  final KubeClient client;
  final KubeResourceType type;

  /// Saringan `fieldSelector` untuk LIST dan WATCH (mis. event satu objek).
  final String? fieldSelector;

  /// Saringan `labelSelector` untuk LIST dan WATCH (mis. pod satu workload).
  final String? labelSelector;

  /// Jumlah objek per halaman LIST.
  final int pageSize;

  /// Selang LIST ulang untuk tipe yang tidak bisa di-watch ([polled]).
  final Duration pollInterval;

  /// Tipe ini tidak mendukung `watch`: [items] disegarkan tiap
  /// [pollInterval] atau lewat [retry], tidak pernah [live].
  bool get polled => _polled;
  bool _polled;

  /// Kapan LIST terakhir selesai utuh.
  DateTime? get listedAt => _listedAt;
  DateTime? _listedAt;

  /// Jarak minimum antar-notifikasi listener.
  final Duration notifyInterval;

  final Duration Function(int attempt) _backoff;
  final DateTime Function() _now;
  late final List<_Feed> _feeds;

  final _byKey = <String, _Entry>{};
  var _sorted = <_Entry>[];

  /// true: [_sorted] perlu diurutkan ulang dari [_byKey].
  bool _dirty = false;
  List<Map<String, dynamic>>? _itemsCache;

  bool _disposed = false;
  bool _paused = false;
  bool _started = false;
  bool _live = false;
  bool _everLive = false;
  DateTime? _staleSince;
  Timer? _notifyTimer;
  final _sinceNotify = Stopwatch();

  bool get disposed => _disposed;

  /// Objek terurut (nama, lalu namespace). Daftar tak-bisa-diubah; berganti
  /// instance setiap kali isinya berubah.
  List<Map<String, dynamic>> get items {
    _sortIfDirty();
    return _itemsCache ??= List.unmodifiable([
      for (final e in _sorted) e.object,
    ]);
  }

  /// Objek [namespace]/[name] ('' untuk cluster-scoped), atau null.
  Map<String, dynamic>? find(String namespace, String name) =>
      _byKey['$namespace/$name']?.object;

  /// Ada LIST yang sedang berjalan. `loading && items.isNotEmpty` berarti
  /// "menyegarkan": objek lama tetap tampil sampai LIST baru selesai.
  bool get loading => _feeds.any((f) => f.loading);

  /// LIST terakhir semua feed selesai utuh. Menjadi false selama LIST ulang
  /// (lihat [loading]) walau objek lama masih tampil.
  bool get complete => _feeds.every((f) => f.complete);

  /// true bila setiap feed punya watch yang terbuka: [items] mengikuti
  /// cluster secara langsung. false selama LIST, sambung ulang, jeda, atau
  /// setelah galat.
  bool get live => _live;

  /// Sejak kapan data tidak lagi dipantau langsung (lihat [live]); null bila
  /// [live] atau belum pernah live.
  DateTime? get staleSince => _staleSince;

  /// Galat pertama yang perlu ditampilkan (LIST gagal, atau watch ditolak).
  KubeFailure? get failure {
    for (final f in _feeds) {
      if (f.failure != null) return f.failure;
    }
    return null;
  }

  /// Galat per namespace (null = semua namespace / cluster-scoped). Namespace
  /// lain tetap dipantau.
  Map<String?, KubeFailure> get failures => {
    for (final f in _feeds)
      if (f.failure != null) f.namespace: f.failure!,
  };

  /// resourceVersion terakhir per feed (kunci: namespace, null = semua).
  @visibleForTesting
  Map<String?, String?> get resourceVersions => {
    for (final f in _feeds) f.namespace: f.resourceVersion,
  };

  /// Mulai LIST+WATCH. Selesai saat LIST pertama semua feed selesai (atau
  /// gagal — lihat [failure]); tidak pernah melempar.
  Future<void> start() {
    if (_disposed || _started) return _pending();
    _started = true;
    _paused = false;
    return Future.wait([for (final f in _feeds) _list(f)]);
  }

  /// LIST ulang feed yang gagal (lihat [failures]); feed yang sehat tidak
  /// disentuh. Tanpa galat: LIST ulang semua feed.
  Future<void> retry() {
    if (_disposed) return Future.value();
    final failed = [
      for (final f in _feeds)
        if (f.failure != null) f,
    ];
    return _relist(failed.isEmpty ? _feeds : failed);
  }

  Future<void> _relist(List<_Feed> feeds) {
    _started = true;
    _paused = false;
    for (final f in feeds) {
      f.attempt = 0;
    }
    return Future.wait([for (final f in feeds) _list(f)]);
  }

  /// Hentikan semua LIST/WATCH (koneksi ditutup); objek dipertahankan.
  void pause() {
    if (_disposed || _paused) return;
    _paused = true;
    for (final f in _feeds) {
      f.stop();
    }
    _updateLive();
    _changed();
  }

  /// Lanjut setelah [pause]: LIST ulang (perubahan selama jeda tidak
  /// diketahui), lalu WATCH.
  void resume() {
    if (_disposed || !_paused) return;
    unawaited(_relist(_feeds));
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final f in _feeds) {
      f.stop();
    }
    _notifyTimer?.cancel();
    _notifyTimer = null;
    super.dispose();
  }

  Future<void> _pending() => Future.wait([
    for (final f in _feeds)
      if (f.listDone != null) f.listDone!.future,
  ]);

  // --- LIST --------------------------------------------------------------

  Future<void> _list(_Feed f) {
    f.stop();
    final gen = f.generation;
    final done = f.listDone = Completer<void>();
    f
      ..loading = true
      ..complete = false;
    _updateLive();
    // "Memuat…" tampil sejak LIST mulai, bukan saat halaman pertama tiba.
    _changed();
    f.ticket = client.listGate.enter(() => _startList(f, gen, done));
    return done.future;
  }

  void _startList(_Feed f, int gen, Completer<void> done) {
    final seen = <String>{};
    f.listSub = client
        .listPages(
          type,
          namespace: f.namespace,
          limit: pageSize,
          fieldSelector: fieldSelector,
          labelSelector: labelSelector,
        )
        .listen(
          (page) {
            if (_stale(f, gen)) return;
            for (final o in page.items) {
              final key = _upsert(o, bulk: true);
              if (key != null) {
                seen.add(key);
                f.keys.add(key);
              }
            }
            if (page.resourceVersion.isNotEmpty) {
              f.resourceVersion = page.resourceVersion;
            }
            if (page.last) {
              // Buang objek yang tidak ada lagi di daftar terbaru.
              final stale = f.keys.difference(seen);
              if (stale.isNotEmpty) _removeAll(stale);
              f.keys
                ..clear()
                ..addAll(seen);
              f
                ..loading = false
                ..complete = true
                ..failure = null
                ..goneStreak = 0
                ..listedAt = (Stopwatch()..start())
                ..listSub = null;
              _listedAt = _now();
              f
                ..releaseTurn()
                .._finishList();
              if (_polled) {
                _poll(f);
              } else if (page.resourceVersion.isEmpty) {
                // Tanpa resourceVersion, watch akan mulai "dari sekarang"
                // dan diam-diam melewatkan perubahan.
                f.failure = KubeFailure(
                  KubeFailureKind.server,
                  'Server tidak mengirim resourceVersion untuk daftar '
                  '${type.plural}, jadi perubahan tidak bisa dipantau.',
                  hint:
                      'Muat ulang untuk melihat data terbaru. Bila terus '
                      'terjadi, periksa proxy di depan API server.',
                );
              } else {
                _watch(f);
              }
            }
            _changed();
          },
          onError: (Object e) {
            if (_stale(f, gen)) return;
            final failure = describeKubeError(e, context: client.context);
            f
              ..listSub = null
              ..releaseTurn();
            if (failure.kind == KubeFailureKind.gone &&
                f.goneStreak < _maxGoneRelists) {
              // Token `continue` kedaluwarsa: mulai dari awal, tetap
              // menyelesaikan Future pemanggil awal.
              f
                ..goneStreak += 1
                ..listDone = null;
              final next = _list(f);
              unawaited(
                next.whenComplete(() {
                  if (!done.isCompleted) done.complete();
                }),
              );
              return;
            }
            f
              ..loading = false
              ..failure = failure;
            f._finishList();
            if (_polled && !_permanent(failure)) _poll(f);
            _changed();
          },
          cancelOnError: true,
        );
  }

  /// Tidak akan pulih sendiri: tunggu [retry] dari pengguna.
  static bool _permanent(KubeFailure f) => switch (f.kind) {
    KubeFailureKind.auth ||
    KubeFailureKind.forbidden ||
    KubeFailureKind.notFound ||
    KubeFailureKind.tooOld => true,
    _ => false,
  };

  /// Jadwalkan LIST berikutnya untuk tipe tanpa `watch`.
  void _poll(_Feed f) {
    final gen = f.generation;
    f.retryTimer?.cancel();
    f.retryTimer = Timer(pollInterval, () {
      if (_stale(f, gen) || _paused) return;
      f.retryTimer = null;
      unawaited(_list(f));
    });
  }

  bool _stale(_Feed f, int gen) => _disposed || f.generation != gen;

  // --- WATCH -------------------------------------------------------------

  void _watch(_Feed f) {
    if (_disposed || _paused) return;
    final rv = f.resourceVersion;
    if (rv == null) return;
    f.watchSub?.cancel().ignore();
    f.retryTimer?.cancel();
    f.retryTimer = null;
    final gen = ++f.generation;
    f.watching = false;
    // Sehat = sempat mengirim event (bukan ERROR) atau hidup cukup lama;
    // hanya stream sehat yang mengembalikan backoff ke awal.
    var healthy = false;
    final age = Stopwatch()..start();
    f.watchSub = client
        .watch(
          type,
          namespace: f.namespace,
          resourceVersion: rv,
          fieldSelector: fieldSelector,
          labelSelector: labelSelector,
          onOpen: () {
            if (_stale(f, gen)) return;
            f.watching = true;
            _updateLive();
          },
        )
        .listen(
          (e) {
            if (_stale(f, gen)) return;
            if (!healthy && e.type != KubeWatchType.error) {
              healthy = true;
              f.attempt = 0;
              if (f.failure != null) {
                f.failure = null;
                _changed();
              }
            }
            _onEvent(f, e);
          },
          onError: (Object e) {
            if (_stale(f, gen)) return;
            f
              ..watchSub = null
              ..watching = false;
            _updateLive();
            final failure = describeKubeError(e, context: client.context);
            if (failure.status == 405) {
              // Diumumkan bisa, ternyata tidak.
              _polled = true;
              _poll(f);
              _changed();
            } else if (failure.kind == KubeFailureKind.gone) {
              _gone(f, gen);
            } else if (_permanent(failure)) {
              f.failure = failure;
              _changed();
            } else {
              _reconnect(f, gen);
            }
          },
          onDone: () {
            if (_stale(f, gen)) return;
            f
              ..watchSub = null
              ..watching = false;
            _updateLive();
            // Akhir rapi (timeoutSeconds server): lanjut dari rv terakhir.
            if (healthy || age.elapsed >= healthyWatchAge) f.attempt = 0;
            _reconnect(f, gen);
          },
          cancelOnError: true,
        );
  }

  /// 410: LIST ulang. Bila 410 datang tak lama setelah LIST (cache watch
  /// server tertinggal), LIST ulang ditunda dengan backoff agar tidak terjadi
  /// loop LIST penuh yang rapat.
  void _gone(_Feed f, int gen) {
    final since = f.listedAt?.elapsed;
    if (since == null || since >= healthyWatchAge) {
      unawaited(_list(f));
      return;
    }
    final delay = _backoff(f.attempt);
    f.attempt++;
    f.retryTimer = Timer(delay, () {
      if (_stale(f, gen) || _paused) return;
      f.retryTimer = null;
      unawaited(_list(f));
    });
  }

  void _reconnect(_Feed f, int gen) {
    if (_stale(f, gen) || _paused) return;
    final delay = _backoff(f.attempt);
    f.attempt++;
    f.retryTimer = Timer(delay, () {
      if (_stale(f, gen) || _paused) return;
      f.retryTimer = null;
      _watch(f);
    });
  }

  void _onEvent(_Feed f, KubeWatchEvent e) {
    final meta = e.object['metadata'];
    final rv = meta is Map ? meta['resourceVersion'] as String? : null;
    switch (e.type) {
      case KubeWatchType.bookmark:
        if (rv != null && rv.isNotEmpty) f.resourceVersion = rv;
      case KubeWatchType.added || KubeWatchType.modified:
        final key = _upsert(e.object);
        if (key != null) f.keys.add(key);
        if (rv != null && rv.isNotEmpty) f.resourceVersion = rv;
        _changed();
      case KubeWatchType.deleted:
        final key = _keyOf(e.object);
        if (key != null) {
          f.keys.remove(key);
          _remove(key);
        }
        if (rv != null && rv.isNotEmpty) f.resourceVersion = rv;
        _changed();
      case KubeWatchType.error:
        final code = e.object['code'];
        final reason = e.object['reason'];
        f.watchSub?.cancel().ignore();
        f
          ..watchSub = null
          ..watching = false;
        final gen = ++f.generation;
        _updateLive();
        if (code == 410 || reason == 'Expired' || reason == 'Gone') {
          _gone(f, gen);
        } else {
          _reconnect(f, gen);
        }
    }
  }

  // --- Koleksi -----------------------------------------------------------

  static String? _keyOf(Map<String, dynamic> o) {
    final meta = o['metadata'];
    if (meta is! Map) return null;
    final name = meta['name'];
    if (name is! String) return null;
    final ns = meta['namespace'];
    return '${ns is String ? ns : ''}/$name';
  }

  /// Sisipkan/ganti [o]; kunci-nya, atau null bila tanpa nama. [bulk]:
  /// hanya tandai kotor (diurutkan sekali nanti).
  String? _upsert(Map<String, dynamic> o, {bool bulk = false}) {
    final key = _keyOf(o);
    if (key == null) return null;
    _itemsCache = null;
    final existing = _byKey[key];
    if (existing != null) {
      // Kunci urut tidak berubah: cukup ganti objeknya.
      existing.object = o;
      return key;
    }
    final slash = key.indexOf('/');
    final entry = _Entry(
      '${key.substring(slash + 1)}\u0000${key.substring(0, slash)}',
      o,
    );
    _byKey[key] = entry;
    if (bulk || _dirty) {
      _dirty = true;
    } else {
      _sorted.insert(_lowerBound(entry.sortKey), entry);
    }
    return key;
  }

  void _remove(String key) {
    final e = _byKey.remove(key);
    if (e == null) return;
    _itemsCache = null;
    if (_dirty) return;
    final i = _lowerBound(e.sortKey);
    if (i < _sorted.length && identical(_sorted[i], e)) _sorted.removeAt(i);
  }

  void _removeAll(Set<String> keys) {
    for (final k in keys) {
      _byKey.remove(k);
    }
    _itemsCache = null;
    _dirty = true;
  }

  int _lowerBound(String sortKey) {
    var lo = 0;
    var hi = _sorted.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_sorted[mid].sortKey.compareTo(sortKey) < 0) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  void _sortIfDirty() {
    if (!_dirty) return;
    _dirty = false;
    _sorted = _byKey.values.toList()
      ..sort((a, b) => a.sortKey.compareTo(b.sortKey));
  }

  // --- Notifikasi --------------------------------------------------------

  void _updateLive() {
    if (_disposed) return;
    final live = _feeds.every((f) => f.watching);
    if (live == _live) return;
    _live = live;
    if (live) {
      _everLive = true;
      _staleSince = null;
    } else if (_everLive) {
      _staleSince = _now();
    }
    _changed();
  }

  /// Jadwalkan satu notifikasi: segera bila notifikasi terakhir sudah lewat
  /// [notifyInterval], selain itu di akhir selang.
  void _changed() {
    if (_disposed || _notifyTimer != null) return;
    final since = _sinceNotify.isRunning ? _sinceNotify.elapsed : null;
    final wait = since == null || since >= notifyInterval
        ? Duration.zero
        : notifyInterval - since;
    _notifyTimer = Timer(wait, () {
      _notifyTimer = null;
      if (_disposed) return;
      _sortIfDirty();
      _sinceNotify
        ..reset()
        ..start();
      notifyListeners();
    });
  }
}
