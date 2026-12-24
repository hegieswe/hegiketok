// Gerbang akses satu tab cluster (spec 7.2). Shell, port-forward, terminal
// kubectl, dan aksi pengubah hanya bisa dijalankan dengan [AccessGrant], dan
// satu-satunya sumbernya adalah [KubeAccess.request] (atau [AccessLease.issue]
// sesudahnya).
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

final _verb = RegExp(r'^[a-z]+$');

/// Nama objek di [target] buatan `mutationTarget` (`kube_client.dart`); null
/// bila bukan.
String? _mutationName(String target) {
  final parts = target.split(' ');
  if (parts.length != 3 || !_verb.hasMatch(parts[0])) return null;
  if (parts[1].split('/').length != 4) return null;
  final where = parts[2].split('/');
  if (where.length != 2) return null;
  try {
    return Uri.decodeComponent(where[1]);
  } catch (_) {
    return null;
  }
}

/// Yang harus diketik untuk [a] pada [target] di Produksi: [confirmName]
/// bila diberikan (objek yang ditindak pengguna, mis. CronJob untuk Job
/// bernama acak yang dibuat darinya), lalu nama objeknya bila [target] buatan
/// `mutationTarget`, selain itu seluruh target. [confirmName] hanya berlaku
/// untuk aksi pengubah.
String _nameToType(KubeAction a, String target, [String? confirmName]) =>
    switch (a) {
      KubeAction.mutate || KubeAction.destructive =>
        confirmName ?? _mutationName(target) ?? target,
      _ => target,
    };

/// Izin sekali pakai untuk satu [action] pada [target].
final class AccessGrant {
  AccessGrant._(
    this._access,
    this.action,
    this.target,
    this._epoch,
    this._lease,
    this.typedName, {
    String? scope,
    this.confirmName,
  }) : _scope = scope ?? target,
       _issuedAt = _access._clock();

  /// Umur izin yang belum dipakai.
  static const lifetime = Duration(seconds: 30);

  final KubeAccess _access;
  final KubeAction action;
  final String target;

  /// Nama yang diketik pengguna untuk [target] (sudah dicocokkan persis
  /// dengan yang diminta); null bila tidak diketik. Hanya izin dengan
  /// catatan ini yang lolos saat tingkatnya meminta ketik nama
  /// ([NeedsTypedName]), juga bila tingkatnya baru naik sesudah izin keluar.
  final String? typedName;

  /// Nama yang diminta diketik bila bukan nama objek [target]; lihat
  /// [KubeAccess.request].
  final String? confirmName;
  final int _epoch;
  final AccessLease? _lease;

  /// Target yang keputusannya ditegakkan saat izin dipakai: [target] itu
  /// sendiri, kecuali izin dari sewa bercakupan ([AccessGrant.scopedLease]),
  /// yang ditegakkan pada target persetujuan asalnya (mis. node yang
  /// di-drain), dengan nama yang diketik untuk target itu.
  final String _scope;
  final Duration _issuedAt;
  bool _used = false;

  /// Pakai izin ini, saat mulai membuka akses. Melempar [AccessDenied]
  /// bila [expected] bukan [action], sudah dipakai, berumur lebih dari 30
  /// detik, sesi sudah pindah server atau jalur, atau aksinya kini ditolak
  /// atau butuh ketik nama yang tidak tercatat di [typedName].
  void consume(KubeAction expected) {
    if (expected != action) {
      throw const AccessDenied('Izin ini untuk aksi lain. Ulangi dari awal.');
    }
    if (_used ||
        (_lease?._revoked ?? false) ||
        _access._clock() - _issuedAt > lifetime) {
      throw const AccessDenied(_expired);
    }
    _access._ensure(action, _scope, _epoch, typedName, confirmName);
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
    _access._ensure(action, _scope, _epoch, typedName, confirmName);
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
    return AccessLease._(
      _access,
      action,
      target,
      _epoch,
      typedName,
      confirmName: confirmName,
    );
  }

  /// Seperti [lease], tetapi sewanya hanya mengeluarkan izin untuk target di
  /// [targets] lewat [AccessLease.issueFor]: satu persetujuan untuk
  /// serangkaian permintaan yang sudah ditampilkan ke pengguna (drain: cordon
  /// node lalu eviction tiap pod di rencananya).
  ///
  /// Rancangannya:
  /// - Cakupannya dibekukan saat sewa dibuat. Target di luarnya (pod yang
  ///   tidak ada di rencana yang disetujui) ditolak [AccessDenied].
  /// - Tiap izin turunan tetap sekali pakai dan bertarget persis satu
  ///   permintaan, jadi `KubeClient.mutate` tetap memeriksa targetnya dan
  ///   tetap meminta dry-run yang sama sebelum permintaan nyata.
  /// - Keputusan tingkat ditegakkan pada target izin ini (persetujuannya),
  ///   setiap kali izin turunan keluar, dipakai, atau diperiksa ulang: tingkat
  ///   yang turun ke Hanya-baca, mode hanya-baca global, atau pindah server
  ///   menghentikan sisanya. Di Produksi nama yang diketik adalah nama objek
  ///   persetujuan (node), bukan nama tiap pod.
  AccessLease scopedLease(KubeAction expected, Iterable<String> targets) {
    if (_lease != null) {
      throw const AccessDenied(
        'Izin ini hanya untuk satu koneksi. Ulangi dari awal.',
      );
    }
    final scope = Set<String>.unmodifiable(targets);
    if (scope.isEmpty) {
      throw const AccessDenied('Tidak ada yang disetujui. Ulangi dari awal.');
    }
    consume(expected);
    return AccessLease._(
      _access,
      action,
      target,
      _epoch,
      typedName,
      scope: scope,
      confirmName: confirmName,
    );
  }
}

/// Persetujuan yang bertahan selama satu shell/pendengar terbuka.
///
/// Gugur selamanya setelah [revoke], sesi pindah server atau jalur, atau tab
/// ditutup. Tingkat yang menjadi lebih ketat tidak menggugurkannya; selama
/// aksinya ditolak atau butuh ketik nama yang tidak tercatat di [typedName],
/// [issue] melempar, lalu berfungsi lagi setelah tingkatnya mengizinkan.
final class AccessLease {
  AccessLease._(
    this._access,
    this.action,
    this.target,
    this._epoch,
    this.typedName, {
    Set<String>? scope,
    this.confirmName,
  }) : _allowed = scope;

  final KubeAccess _access;
  final KubeAction action;
  final String target;

  /// Dari izin asalnya; lihat [AccessGrant.typedName].
  final String? typedName;

  /// Dari izin asalnya; lihat [AccessGrant.confirmName].
  final String? confirmName;
  final int _epoch;

  /// Cakupan sewa dari [AccessGrant.scopedLease]; null = sewa biasa.
  final Set<String>? _allowed;
  bool _revoked = false;

  /// Target yang boleh diminta lewat [issueFor]; kosong untuk sewa biasa.
  Set<String> get scope => _allowed ?? const {};

  /// Gugur selamanya: [issue] tidak akan pernah berfungsi lagi.
  bool get expired => _revoked || _access._currentEpoch() != _epoch;

  /// Izin sekali pakai yang baru, tanpa bertanya lagi.
  AccessGrant issue() {
    if (_revoked) throw const AccessDenied(_expired);
    if (_allowed != null) return issueFor(target);
    _access._ensure(action, target, _epoch, typedName, confirmName);
    return AccessGrant._(
      _access,
      action,
      target,
      _epoch,
      this,
      typedName,
      confirmName: confirmName,
    );
  }

  /// Sewa ini masih akan mengeluarkan izin sekarang (keputusan tingkat,
  /// mode global, server); [AccessDenied] bila tidak. Hanya pemeriksaan.
  void recheck() {
    if (_revoked) throw const AccessDenied(_expired);
    _access._ensure(action, target, _epoch, typedName, confirmName);
  }

  /// Izin sekali pakai untuk [requested], hanya dari sewa bercakupan dan
  /// hanya bila [requested] ada di cakupannya; lihat
  /// [AccessGrant.scopedLease].
  AccessGrant issueFor(String requested) {
    if (_revoked) throw const AccessDenied(_expired);
    final allowed = _allowed;
    if (allowed == null || !allowed.contains(requested)) {
      throw const AccessDenied(
        'Permintaan ini tidak termasuk yang disetujui, jadi tidak dikirim.',
      );
    }
    _access._ensure(action, target, _epoch, typedName, confirmName);
    return AccessGrant._(
      _access,
      action,
      requested,
      _epoch,
      this,
      typedName,
      scope: target,
      confirmName: confirmName,
    );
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
  ///
  /// Untuk `mutate` dan `destructive`, [target] harus buatan
  /// `mutationTarget` (`kube_client.dart`): di Produksi yang diminta diketik
  /// hanya nama objeknya.
  /// Target lain diketik utuh. [confirmName]: lihat [request].
  AccessDecision check(KubeAction a, {String? target, String? confirmName}) {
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
      targetName: target == null ? null : _nameToType(a, target, confirmName),
    );
  }

  /// Keputusan saat ini untuk [a] pada [target] masih mengizinkan izin yang
  /// mencatat [typedName]. Dipanggil setiap izin dipakai, dengan tingkat yang
  /// berlaku detik itu.
  void _ensure(
    KubeAction a,
    String target,
    int epoch,
    String? typedName, [
    String? confirmName,
  ]) {
    // Dicatat lebih dulu, supaya pergantian jalur tidak terlewat bila
    // aksinya juga sedang ditolak.
    final current = _currentEpoch();
    switch (check(a, target: target, confirmName: confirmName)) {
      case Denied(:final reason):
        throw AccessDenied(reason);
      case NeedsTypedName(:final expected) when typedName != expected:
        throw const AccessDenied(
          'Tingkat perlindungan cluster ini kini meminta nama resource '
          'diketik, jadi izin sebelumnya tidak berlaku. Ulangi dari awal.',
        );
      case Allowed() || NeedsClick() || NeedsTypedName():
    }
    if (current != epoch) {
      throw const AccessDenied(
        'Tab ini sudah pindah ke server atau jalur lain, jadi izin untuk '
        'koneksi sebelumnya tidak berlaku. Ulangi dari awal.',
      );
    }
  }

  /// Minta izin. [confirm] dipanggil sekali, hanya bila perlu konfirmasi
  /// ([NeedsClick]) atau ketik nama ([NeedsTypedName]); null darinya = batal.
  /// Hasilnya null bila ditolak, dibatalkan, atau keadaannya berubah selagi
  /// dialog terbuka: server atau jalur berganti, atau keputusan yang dihitung
  /// ulang sesudahnya tidak dipenuhi jawabannya (mis. [Clicked] padahal kini
  /// harus mengetik nama).
  ///
  /// [TypedName] dicocokkan persis (tanpa merapikan spasi, huruf besar dan
  /// kecil dibedakan) dengan nama untuk [target] ini. Yang cocok dicatat di
  /// [AccessGrant.typedName]; yang tidak cocok tidak pernah memberi izin
  /// ketik nama.
  ///
  /// [typedName]: nama yang akan diminta dialog pemanggil. Bila diisi dan
  /// berbeda dengan nama untuk [target], hasilnya null tanpa bertanya: dialog
  /// tidak boleh meminta nama yang lain dari yang ditegakkan di sini.
  ///
  /// [confirmName]: untuk aksi pengubah, nama yang diketik di Produksi bila
  /// bukan nama objek [target] (Job dari CronJob: nama CronJob-nya). Ikut
  /// tercatat di izin dan ditegakkan setiap izin dipakai.
  Future<AccessGrant?> request(
    KubeAction a, {
    required String target,
    String? typedName,
    String? confirmName,
    required Future<Confirmation?> Function(AccessDecision) confirm,
  }) async {
    var decision = check(a, target: target, confirmName: confirmName);
    if (decision is Denied) return null;
    final expected = _nameToType(a, target, confirmName);
    if (typedName != null && typedName != expected) return null;
    final epoch = _currentEpoch();
    Confirmation? answer;
    if (decision is NeedsClick || decision is NeedsTypedName) {
      answer = await confirm(decision);
      if (answer == null) return null;
      if (_currentEpoch() != epoch) return null;
      decision = check(a, target: target, confirmName: confirmName);
    }
    final typed = switch (answer) {
      TypedName(:final text) when text == expected => text,
      _ => null,
    };
    AccessGrant grant() => AccessGrant._(
      this,
      a,
      target,
      epoch,
      null,
      typed,
      confirmName: confirmName,
    );
    return switch (decision) {
      Allowed() || NeedsClick() => grant(),
      NeedsTypedName(expected: final e) when typed == e => grant(),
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
