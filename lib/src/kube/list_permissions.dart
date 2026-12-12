// Pemeriksaan izin `list` (SelfSubjectAccessReview) untuk satu koneksi:
// hasilnya di-cache, yang sedang berjalan tidak diulang, dan antrean yang
// belum dimulai mengikuti permintaan terakhir.
import 'dart:async';

import 'kube_client.dart';
import 'kube_errors.dart';

/// true bila akun boleh `list` tipe ini di namespace (null = semua).
typedef ListCheck = Future<bool> Function(KubeResourceType type, String? ns);

class ListPermissions {
  ListPermissions(this._check, {required this.onChanged, this.concurrency = 6});

  final ListCheck _check;

  /// Dipanggil sekali setiap semua pemeriksaan yang diminta selesai.
  final void Function() onChanged;

  /// Banyak pemeriksaan yang berjalan bersamaan.
  final int concurrency;

  final _results = <String, bool>{};
  final _running = <String>{};
  List<(KubeResourceType, String?)> _queue = const [];
  int _next = 0;
  bool _disposed = false;

  /// Selama true (tab tersembunyi), pemeriksaan baru tidak dimulai.
  bool get paused => _paused;
  bool _paused = false;
  set paused(bool v) {
    _paused = v;
    _pump();
  }

  static String _key(KubeResourceType t, String? ns) =>
      '${t.group}/${t.plural}|${ns ?? '*'}';

  /// Diketahui TIDAK boleh. Belum/tidak bisa diperiksa → false.
  bool denied(KubeResourceType t, String? ns) => _results[_key(t, ns)] == false;

  /// Minta hasil untuk [targets]; menggantikan antrean sebelumnya.
  void request(List<(KubeResourceType, String?)> targets) {
    if (_disposed) return;
    _queue = targets;
    _next = 0;
    _pump();
  }

  void dispose() {
    _disposed = true;
    _queue = const [];
    _next = 0;
  }

  void _pump() {
    while (!_paused &&
        _running.length < concurrency &&
        _next < _queue.length) {
      final (type, ns) = _queue[_next++];
      final key = _key(type, ns);
      if (_results.containsKey(key) || !_running.add(key)) continue;
      unawaited(_run(key, type, ns));
    }
  }

  Future<void> _run(String key, KubeResourceType type, String? ns) async {
    bool allowed;
    try {
      allowed = await _check(type, ns);
    } catch (e) {
      if (e is KubeFailure && e.kind == KubeFailureKind.auth) {
        // Kredensial ditolak: semua pemeriksaan lain akan gagal sama.
        _running.remove(key);
        _queue = const [];
        _next = 0;
        return;
      }
      // Tidak tahu → jangan menonaktifkan; galat LIST (bila ada) tetap
      // tampil dengan alasannya.
      allowed = true;
    }
    _running.remove(key);
    if (_disposed) return;
    _results[key] = allowed;
    _pump();
    if (_running.isEmpty) onChanged();
  }
}
