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

  /// Percobaan sambung ulang watch beruntun yang gagal.
  int attempt = 0;
  int goneStreak = 0;
  bool loading = false;
  bool complete = false;
  KubeFailure? failure;

  void stop() {
    generation++;
    unawaited(listSub?.cancel());
    unawaited(watchSub?.cancel());
    listSub = null;
    watchSub = null;
    retryTimer?.cancel();
    retryTimer = null;
    loading = false;
    _finishList();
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
    this.pageSize = 500,
    this.notifyInterval = const Duration(milliseconds: 50),
    Duration Function(int attempt)? backoff,
  }) : _backoff = backoff ?? defaultWatchBackoff {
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

  /// Jumlah objek per halaman LIST.
  final int pageSize;

  /// Jarak minimum antar-notifikasi listener.
  final Duration notifyInterval;

  final Duration Function(int attempt) _backoff;
  late final List<_Feed> _feeds;

  final _byKey = <String, _Entry>{};
  var _sorted = <_Entry>[];

  /// true: [_sorted] perlu diurutkan ulang dari [_byKey].
  bool _dirty = false;
  List<Map<String, dynamic>>? _itemsCache;

  bool _disposed = false;
  bool _paused = false;
  bool _started = false;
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

  /// Ada LIST yang sedang berjalan.
  bool get loading => _feeds.any((f) => f.loading);

  /// LIST terakhir semua feed selesai utuh.
  bool get complete => _feeds.every((f) => f.complete);

  /// Galat yang perlu ditampilkan (LIST gagal, atau watch ditolak).
  KubeFailure? get failure {
    for (final f in _feeds) {
      if (f.failure != null) return f.failure;
    }
    return null;
  }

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

  /// LIST ulang semua feed (mis. setelah [failure]).
  Future<void> retry() {
    if (_disposed) return Future.value();
    _started = true;
    _paused = false;
    return Future.wait([for (final f in _feeds) _list(f)]);
  }

  /// Hentikan semua LIST/WATCH (koneksi ditutup); objek dipertahankan.
  void pause() {
    if (_disposed || _paused) return;
    _paused = true;
    for (final f in _feeds) {
      f.stop();
    }
    _changed();
  }

  /// Lanjut setelah [pause]: LIST ulang (perubahan selama jeda tidak
  /// diketahui), lalu WATCH.
  void resume() {
    if (_disposed || !_paused) return;
    unawaited(retry());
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
    final seen = <String>{};
    f.listSub = client
        .listPages(type, namespace: f.namespace, limit: pageSize)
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
            f.resourceVersion = page.resourceVersion;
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
                ..attempt = 0
                ..listSub = null;
              f._finishList();
              _watch(f);
            }
            _changed();
          },
          onError: (Object e) {
            if (_stale(f, gen)) return;
            final failure = describeKubeError(e, context: client.context);
            f.listSub = null;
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
            _changed();
          },
          cancelOnError: true,
        );
    return done.future;
  }

  bool _stale(_Feed f, int gen) => _disposed || f.generation != gen;

  // --- WATCH -------------------------------------------------------------

  void _watch(_Feed f) {
    if (_disposed || _paused) return;
    final rv = f.resourceVersion;
    if (rv == null) return;
    unawaited(f.watchSub?.cancel());
    f.retryTimer?.cancel();
    f.retryTimer = null;
    final gen = ++f.generation;
    // Sehat = sempat mengirim event (bukan ERROR) atau hidup cukup lama;
    // hanya stream sehat yang mengembalikan backoff ke awal.
    var healthy = false;
    final age = Stopwatch()..start();
    f.watchSub = client
        .watch(type, namespace: f.namespace, resourceVersion: rv)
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
            f.watchSub = null;
            final failure = describeKubeError(e, context: client.context);
            switch (failure.kind) {
              case KubeFailureKind.gone:
                unawaited(_list(f));
              case KubeFailureKind.auth ||
                  KubeFailureKind.forbidden ||
                  KubeFailureKind.notFound ||
                  KubeFailureKind.tooOld:
                // Tidak akan pulih sendiri; tunggu retry().
                f.failure = failure;
                _changed();
              default:
                _reconnect(f, gen);
            }
          },
          onDone: () {
            if (_stale(f, gen)) return;
            f.watchSub = null;
            // Akhir rapi (timeoutSeconds server): lanjut dari rv terakhir.
            if (healthy || age.elapsed >= healthyWatchAge) f.attempt = 0;
            _reconnect(f, gen);
          },
          cancelOnError: true,
        );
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
        unawaited(f.watchSub?.cancel());
        f.watchSub = null;
        final gen = ++f.generation;
        if (code == 410 || reason == 'Expired' || reason == 'Gone') {
          unawaited(_list(f));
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
