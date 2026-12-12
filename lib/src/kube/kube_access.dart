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
    : _issuedAt = _access._now();

  static const _lifetime = Duration(seconds: 30);

  final KubeAccess _access;
  final KubeAction action;
  final String target;
  final int _epoch;
  final AccessLease? _lease;
  final DateTime _issuedAt;
  bool _used = false;

  /// Pakai izin ini, tepat sebelum membuka akses. Melempar [AccessDenied]
  /// bila [expected] bukan [action], sudah dipakai, berumur lebih dari 30
  /// detik, sesi sudah pindah server, atau aksinya kini ditolak.
  void consume(KubeAction expected) {
    if (expected != action) {
      throw const AccessDenied('Izin ini untuk aksi lain. Ulangi dari awal.');
    }
    final age = _access._now().difference(_issuedAt);
    if (_used ||
        (_lease?._revoked ?? false) ||
        age.isNegative || // jam sistem dimundurkan: umurnya tak diketahui
        age > _lifetime) {
      throw const AccessDenied(_expired);
    }
    _access._ensure(action, target, _epoch);
    _used = true;
  }

  /// Pakai izin ini (pemeriksaan sama dengan [consume]) untuk akses yang
  /// membuka beberapa koneksi: satu shell atau satu pendengar port-forward
  /// memegang satu sewa, jadi pengguna cukup menyetujui sekali.
  AccessLease lease(KubeAction expected) {
    consume(expected);
    return AccessLease._(_access, action, target, _epoch);
  }
}

/// Persetujuan yang bertahan selama satu shell/pendengar terbuka.
///
/// Gugur selamanya setelah [revoke], sesi pindah server, atau tab ditutup.
/// Tingkat yang menjadi lebih ketat tidak menggugurkannya; selama aksinya
/// ditolak, [issue] melempar, lalu berfungsi lagi setelah larangan dicabut.
final class AccessLease {
  AccessLease._(this._access, this.action, this.target, this._epoch);

  final KubeAccess _access;
  final KubeAction action;
  final String target;
  final int _epoch;
  bool _revoked = false;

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
/// tingkat, mode hanya-baca global, atau server sesi berubah.
final class KubeAccess extends ChangeNotifier {
  KubeAccess({
    required this._level,
    required this._globalReadOnly,
    required this._serverIdentity,
    this._now = DateTime.now,
  }) {
    _server = _serverIdentity();
    _notified = _state();
  }

  final ProtectionLevel Function() _level;
  final bool Function() _globalReadOnly;

  /// `kubeServerIdentity` server yang dipakai sesi saat ini.
  final String Function() _serverIdentity;
  final DateTime Function() _now;

  late String _server;

  /// Naik tiap server berganti. Izin dan sewa mencatat nilainya, jadi tetap
  /// gugur walau sesi kembali ke server semula.
  int _epoch = 0;
  late (ProtectionLevel, bool, int) _notified;
  bool _disposed = false;

  int _currentEpoch() {
    final server = _serverIdentity();
    if (server != _server) {
      _server = server;
      _epoch++;
    }
    return _epoch;
  }

  (ProtectionLevel, bool, int) _state() =>
      (_level(), _globalReadOnly(), _currentEpoch());

  /// Keputusan saat ini, untuk menggambar tombol. BUKAN izin.
  AccessDecision check(KubeAction a, {String? target}) => _disposed
      ? const Denied(reason: 'Tab cluster ini sudah ditutup.')
      : decideAccess(
          _level(),
          a,
          globalReadOnly: _globalReadOnly(),
          targetName: target,
        );

  void _ensure(KubeAction a, String target, int epoch) {
    // Dicatat lebih dulu, supaya pergantian server tidak terlewat bila
    // aksinya juga sedang ditolak.
    final current = _currentEpoch();
    if (check(a, target: target) case Denied(:final reason)) {
      throw AccessDenied(reason);
    }
    if (current != epoch) {
      throw const AccessDenied(
        'Tab ini sudah pindah ke server lain, jadi izin untuk server '
        'sebelumnya tidak berlaku. Ulangi dari awal.',
      );
    }
  }

  /// Minta izin. [confirm] dipanggil sekali, hanya bila perlu konfirmasi satu
  /// klik. null = ditolak, dibatalkan, atau keadaannya berubah (jadi lebih
  /// ketat, server berganti) selagi dialog terbuka.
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
