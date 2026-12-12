// Gerbang akses satu tab cluster (spec 7.2). Shell, port-forward, dan
// terminal kubectl hanya bisa dibuka dengan [AccessGrant], dan satu-satunya
// sumbernya adalah [KubeAccess.request] (atau [AccessLease.issue] sesudahnya).
//
// Keputusan selalu dihitung ulang saat izin DIPAKAI, dari pengaturan yang
// berlaku detik itu: tombol yang telanjur aktif tidak membuka apa-apa.
import 'package:flutter/foundation.dart';

import 'protection.dart';

/// Akses ditolak saat izin dipakai. [reason] layak ditampilkan ke pengguna.
class AccessDenied implements Exception {
  const AccessDenied(this.reason);
  final String reason;

  @override
  String toString() => reason;
}

const _expired = 'Izin akses sudah tidak berlaku. Ulangi dari awal.';

/// Izin sekali pakai untuk satu [action] pada [target].
final class AccessGrant {
  AccessGrant._(this._access, this.action, this.target, this._epoch, this._lease)
    : _issuedAt = _access._clock();

  /// Umur izin yang belum dipakai.
  static const lifetime = Duration(seconds: 30);

  final KubeAccess _access;
  final KubeAction action;
  final String target;
  final int _epoch;
  final AccessLease? _lease;
  final Duration _issuedAt;
  bool _used = false;

  /// Pakai izin ini, saat mulai membuka akses. Melempar [AccessDenied]
  /// bila [expected] bukan [action], sudah dipakai, berumur lebih dari 30
  /// detik, sesi sudah pindah server atau jalur, atau aksinya kini ditolak
  /// atau butuh ketik nama.
  void consume(KubeAction expected) {
    if (expected != action) {
      throw const AccessDenied('Izin ini untuk aksi lain. Ulangi dari awal.');
    }
    if (_used ||
        (_lease?._revoked ?? false) ||
        _access._clock() - _issuedAt > lifetime) {
      throw const AccessDenied(_expired);
    }
    _access._ensure(action, target, _epoch);
    _used = true;
  }

  /// Setelah [consume]: aksinya masih boleh, di server dan jalur yang sama.
  /// Dipanggil tepat sebelum tiap permintaan dikirim, karena login di
  /// antaranya bisa lama; umur izin karena itu tidak diperiksa lagi. Ini
  /// hanya pemeriksaan: izinnya tetap sudah habis terpakai.
  void recheck() {
    if (!_used || (_lease?._revoked ?? false)) {
      throw const AccessDenied(_expired);
    }
    _access._ensure(action, target, _epoch);
  }

  /// Pakai izin ini (pemeriksaan sama dengan [consume]) untuk akses yang
  /// membuka beberapa koneksi: satu shell atau satu pendengar port-forward
  /// memegang satu sewa, jadi pengguna cukup menyetujui sekali.
  ///
  /// Ditolak untuk izin yang berasal dari sewa: sewa turunan akan tetap hidup
  /// setelah induknya di-[AccessLease.revoke].
  AccessLease lease(KubeAction expected) {
    if (_lease != null) {
      throw const AccessDenied(
        'Izin ini hanya untuk satu koneksi. Ulangi dari awal.',
      );
    }
    consume(expected);
    return AccessLease._(_access, action, target, _epoch);
  }
}

/// Persetujuan yang bertahan selama satu shell/pendengar terbuka.
///
/// Gugur selamanya setelah [revoke], sesi pindah server atau jalur, atau tab
/// ditutup. Tingkat yang menjadi lebih ketat tidak menggugurkannya; selama
/// aksinya ditolak atau butuh ketik nama, [issue] melempar, lalu berfungsi
/// lagi setelah tingkatnya mengizinkan.
final class AccessLease {
  AccessLease._(this._access, this.action, this.target, this._epoch);

  final KubeAccess _access;
  final KubeAction action;
  final String target;
  final int _epoch;
  bool _revoked = false;

  /// Gugur selamanya: [issue] tidak akan pernah berfungsi lagi.
  bool get expired => _revoked || _access._currentEpoch() != _epoch;

  /// Izin sekali pakai yang baru, tanpa bertanya lagi.
  AccessGrant issue() {
    if (_revoked) throw const AccessDenied(_expired);
    _access._ensure(action, target, _epoch);
    return AccessGrant._(_access, action, target, _epoch, this);
  }

  /// Akhiri sewa ini, berikut izin darinya yang belum dipakai.
  void revoke() => _revoked = true;
}

/// Gerbang akses satu tab. Pendengar diberi tahu (lewat [refresh]) saat
/// tingkat, mode hanya-baca global, server, atau jalur sesi berubah.
final class KubeAccess extends ChangeNotifier {
  KubeAccess({
    required this._level,
    required this._globalReadOnly,
    required this._routeIdentity,
    Duration Function()? clock,
  }) : _clock = clock ?? _monotonic() {
    _route = _routeIdentity();
    _notified = _state();
  }

  /// Bukan jam dinding: mengubah jam sistem tidak memperpanjang izin.
  static Duration Function() _monotonic() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  /// null = tingkatnya belum diketahui: semua aksi ditolak.
  final ProtectionLevel? Function() _level;
  final bool Function() _globalReadOnly;

  /// `ClusterSession.routeIdentity`: server dan jalur yang dipakai sesi.
  final Object Function() _routeIdentity;
  final Duration Function() _clock;

  late Object _route;

  /// Naik tiap server atau jalur berganti. Izin dan sewa mencatat nilainya,
  /// jadi tetap gugur walau sesi kembali ke yang semula.
  int _epoch = 0;
  late (ProtectionLevel?, bool, int) _notified;
  bool _disposed = false;

  int _currentEpoch() {
    final route = _routeIdentity();
    if (route != _route) {
      _route = route;
      _epoch++;
    }
    return _epoch;
  }

  (ProtectionLevel?, bool, int) _state() =>
      (_level(), _globalReadOnly(), _currentEpoch());

  /// Cluster ini sedang bertingkat Produksi, juga selama mode hanya-baca
  /// global menyala: akses yang terbuka ditandai merah.
  bool get production =>
      !_disposed && _level() == ProtectionLevel.production;

  /// Keputusan saat ini, untuk menggambar tombol. BUKAN izin.
  AccessDecision check(KubeAction a, {String? target}) {
    if (_disposed) {
      return const Denied(reason: 'Tab cluster ini sudah ditutup.');
    }
    final level = _level();
    if (level == null) {
      return const Denied(
        reason: 'Pengaturan cluster ini belum terbaca. Coba lagi sebentar.',
      );
    }
    return decideAccess(
      level,
      a,
      globalReadOnly: _globalReadOnly(),
      targetName: target,
    );
  }

  void _ensure(KubeAction a, String target, int epoch) {
    // Dicatat lebih dulu, supaya pergantian jalur tidak terlewat bila
    // aksinya juga sedang ditolak.
    final current = _currentEpoch();
    switch (check(a, target: target)) {
      case Denied(:final reason):
        throw AccessDenied(reason);
      case NeedsTypedName():
        throw const AccessDenied(
          'Tingkat perlindungan cluster ini kini meminta nama resource '
          'diketik, jadi izin sebelumnya tidak berlaku. Ulangi dari awal.',
        );
      case Allowed() || NeedsClick():
    }
    if (current != epoch) {
      throw const AccessDenied(
        'Tab ini sudah pindah ke server atau jalur lain, jadi izin untuk '
        'koneksi sebelumnya tidak berlaku. Ulangi dari awal.',
      );
    }
  }

  /// Minta izin. [confirm] dipanggil sekali, hanya bila perlu konfirmasi satu
  /// klik. null = ditolak, dibatalkan, atau keadaannya berubah (jadi lebih
  /// ketat, server atau jalur berganti) selagi dialog terbuka.
  ///
  /// Aksi yang butuh ketik nama ([NeedsTypedName]) belum didukung (tahap 3):
  /// selalu null, tanpa memanggil [confirm].
  Future<AccessGrant?> request(
    KubeAction a, {
    required String target,
    required Future<bool> Function(AccessDecision) confirm,
  }) async {
    var decision = check(a, target: target);
    if (decision is Denied) return null;
    final epoch = _currentEpoch();
    if (decision is NeedsClick) {
      if (!await confirm(decision)) return null;
      if (_currentEpoch() != epoch) return null;
      decision = check(a, target: target);
    }
    return switch (decision) {
      Allowed() || NeedsClick() => AccessGrant._(this, a, target, epoch, null),
      NeedsTypedName() || Denied() => null,
    };
  }

  /// Masukan ke akses [a] yang sudah terbuka boleh diteruskan sekarang.
  bool inputAllowed(KubeAction a) => check(a) is! Denied;

  /// Panggil setiap kali pengaturan, mode global, atau konteks sesi mungkin
  /// berubah. Pendengar hanya diberi tahu bila memang ada yang berubah.
  void refresh() {
    if (_disposed) return;
    final state = _state();
    if (state == _notified) return;
    _notified = state;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
