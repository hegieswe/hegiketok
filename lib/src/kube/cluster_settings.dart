import 'dart:convert';

import 'package:flutter/foundation.dart' show immutable, setEquals;
import 'package:shared_preferences/shared_preferences.dart';

import 'kubeconfig.dart';
import 'protection.dart';
import 'x509_check.dart' show isSha256Fingerprint;

const Object _keep = Object();

/// Pengaturan per konteks. Tidak berisi rahasia.
class ClusterSettings {
  const ClusterSettings({
    required this.contextKey,
    this.protection = ProtectionLevel.careful,
    this.sshHostId,
    this.apiServerViaBastion,
    this.protectionConfirmed = true,
    this.server,
    this.serverChanged = false,
    this.certificatePin,
  });

  final String contextKey;
  final ProtectionLevel protection;
  final String? sshHostId;
  final String? apiServerViaBastion;

  /// False bila tingkat hanya saran otomatis (nama mirip produksi) dan
  /// belum ditinjau pengguna.
  final bool protectionConfirmed;

  /// [kubeServerIdentity] server saat pengaturan ini ditinjau; null = entri
  /// lama yang belum mencatatnya.
  final String? server;

  /// Konteks kini menunjuk ke server lain daripada [server] (diturunkan saat
  /// dibaca, tidak disimpan). Tingkatnya sudah yang paling ketat dan menunggu
  /// tinjauan.
  final bool serverChanged;

  /// Sidik jari SHA-256 sertifikat API server yang dipercayai pengguna walau
  /// berlaku di atas 825 hari, untuk server konteks ini saja (diturunkan saat
  /// dibaca dari simpanan terpisah, lihat
  /// [ClusterSettingsRepository.pinCertificate]; tidak ikut [toJson]).
  final String? certificatePin;

  /// Alamat API lewat bastion yang boleh DIPAKAI menyambung. Alamat yang
  /// dipilih untuk server lama diabaikan sampai ditinjau: kalau tidak,
  /// kredensial konteks baru bisa terkirim ke API server lama.
  String? get activeApiServerViaBastion =>
      serverChanged ? null : apiServerViaBastion;

  /// Salinan dengan perubahan. Untuk [sshHostId] dan [apiServerViaBastion],
  /// argumen yang tidak diberikan mempertahankan nilai lama, sedangkan
  /// `null` eksplisit MENGHAPUSnya (mis. kembali ke koneksi langsung).
  ClusterSettings copyWith({
    ProtectionLevel? protection,
    Object? sshHostId = _keep,
    Object? apiServerViaBastion = _keep,
    bool? protectionConfirmed,
  }) =>
      ClusterSettings(
        contextKey: contextKey,
        protection: protection ?? this.protection,
        sshHostId:
            identical(sshHostId, _keep) ? this.sshHostId : sshHostId as String?,
        apiServerViaBastion: identical(apiServerViaBastion, _keep)
            ? this.apiServerViaBastion
            : apiServerViaBastion as String?,
        protectionConfirmed: protectionConfirmed ?? this.protectionConfirmed,
        server: server,
        serverChanged: serverChanged,
        certificatePin: certificatePin,
      );

  ClusterSettings _withPin(String? pin) => ClusterSettings(
        contextKey: contextKey,
        protection: protection,
        sshHostId: sshHostId,
        apiServerViaBastion: apiServerViaBastion,
        protectionConfirmed: protectionConfirmed,
        server: server,
        serverChanged: serverChanged,
        certificatePin: pin,
      );

  /// Sudah ditinjau pengguna untuk server [ctx] saat ini.
  ClusterSettings reviewedFor(KubeContext ctx) => ClusterSettings(
        contextKey: contextKey,
        protection: protection,
        sshHostId: sshHostId,
        apiServerViaBastion: apiServerViaBastion,
        server: kubeServerIdentity(ctx.cluster.server),
        certificatePin: certificatePin,
      );

  Map<String, Object?> toJson() => {
        'protection': protection.name,
        'sshHostId': sshHostId,
        'apiServerViaBastion': apiServerViaBastion,
        'protectionConfirmed': protectionConfirmed,
        if (server != null) 'server': server,
      };
}

/// Cara menampilkan log satu workload, diingat antar-pembukaan.
///
/// Hanya pilihan tampilan. Teks saringan TIDAK disimpan: orang mencari token,
/// email, atau nomor pelanggan di sana. Isi log juga tidak pernah.
@immutable
class LogSettings {
  const LogSettings({
    this.containers,
    this.timestamps = false,
    this.wrap = false,
    this.regex = false,
    this.tailLines = defaultTail,
  });

  static const defaultTail = 1000;
  static const tailChoices = [100, 500, 1000, 5000];

  /// Nama container yang dibaca; null = semua.
  final Set<String>? containers;
  final bool timestamps;
  final bool wrap;

  /// Saringan dibaca sebagai ekspresi reguler.
  final bool regex;
  final int tailLines;

  LogSettings copyWith({
    Set<String>? Function()? containers,
    bool? timestamps,
    bool? wrap,
    bool? regex,
    int? tailLines,
  }) =>
      LogSettings(
        containers: containers == null ? this.containers : containers(),
        timestamps: timestamps ?? this.timestamps,
        wrap: wrap ?? this.wrap,
        regex: regex ?? this.regex,
        tailLines: tailLines ?? this.tailLines,
      );

  static LogSettings _fromJson(Object? j) {
    if (j is! Map) return const LogSettings();
    final names = j['containers'];
    final tail = j['tail'];
    return LogSettings(
      containers:
          names is List && names.isNotEmpty && names.every((n) => n is String)
              ? names.cast<String>().toSet()
              : null,
      timestamps: j['time'] == true,
      wrap: j['wrap'] == true,
      regex: j['regex'] == true,
      tailLines: tailChoices.contains(tail) ? tail as int : defaultTail,
    );
  }

  Map<String, Object?> _toJson() => {
        if (containers != null) 'containers': containers!.toList(),
        if (timestamps) 'time': true,
        if (wrap) 'wrap': true,
        if (regex) 'regex': true,
        if (tailLines != defaultTail) 'tail': tailLines,
      };

  @override
  bool operator ==(Object other) =>
      other is LogSettings &&
      setEquals(containers, other.containers) &&
      timestamps == other.timestamps &&
      wrap == other.wrap &&
      regex == other.regex &&
      tailLines == other.tailLines;

  @override
  int get hashCode => Object.hash(
        containers == null ? null : Object.hashAllUnordered(containers!),
        timestamps,
        wrap,
        regex,
        tailLines,
      );
}

/// Penyimpanan app menolak sebuah pengaturan.
class KubeSettingsNotSaved implements Exception {
  const KubeSettingsNotSaved();

  @override
  String toString() =>
      'penyimpanan app menolak perubahan. Periksa ruang disk, lalu coba lagi.';
}

class ClusterSettingsRepository {
  ClusterSettingsRepository(this._prefs);

  final SharedPreferences _prefs;

  /// Nilai sebelum penulisan yang GAGAL. SharedPreferences mengubah
  /// cache-nya sebelum tulisannya berhasil; tanpa ini pengaturan yang
  /// dilaporkan gagal tetap diam-diam berlaku.
  final _kept = <String, Object?>{};

  Object? _read(String key) =>
      _kept.containsKey(key) ? _kept[key] : _prefs.get(key);

  /// Tulis [key]; melempar bila gagal ATAU ditolak (`false`), dan nilai lama
  /// tetap yang terbaca.
  Future<void> _write(String key, Future<bool> Function() write) async {
    final before = _read(key);
    var ok = false;
    try {
      ok = await write();
    } finally {
      if (ok) {
        _kept.remove(key);
      } else {
        _kept[key] = before;
      }
    }
    if (!ok) throw const KubeSettingsNotSaved();
  }

  static const _globalKey = 'kube.globalReadOnly';
  static const _extraKey = 'kube.extraKubeconfigs';

  static String _keyFor(String contextKey) =>
      'kube.cluster.${Uri.encodeComponent(contextKey)}';

  ClusterSettings _defaults(KubeContext ctx) => looksLikeProduction(ctx)
      ? ClusterSettings(
          contextKey: ctx.key,
          protection: ProtectionLevel.production,
          protectionConfirmed: false)
      : ClusterSettings(contextKey: ctx.key);

  ClusterSettings forContext(KubeContext ctx) =>
      _forContext(ctx)._withPin(certificatePin(ctx));

  ClusterSettings _forContext(KubeContext ctx) {
    final raw = _read(_keyFor(ctx.key));
    if (raw is! String) return _defaults(ctx);
    try {
      final j = jsonDecode(raw);
      if (j is! Map) return _defaults(ctx);
      final level = ProtectionLevel.values
          .where((l) => l.name == j['protection'])
          .firstOrNull;
      if (level == null) return _defaults(ctx);
      final host = j['sshHostId'];
      final api = j['apiServerViaBastion'];
      final confirmed = j['protectionConfirmed'];
      final rawServer = j['server'];
      final server = rawServer is String ? rawServer : null;
      final changed =
          server != null && server != kubeServerIdentity(ctx.cluster.server);
      return ClusterSettings(
        contextKey: ctx.key,
        server: server,
        serverChanged: changed,
        protection: changed
            ? stricterProtection(level, _defaults(ctx).protection)
            : level,
        sshHostId: host is String ? host : null,
        apiServerViaBastion: api is String ? api : null,
        protectionConfirmed: !changed && (confirmed is bool ? confirmed : true),
      );
    } catch (_) {
      return _defaults(ctx);
    }
  }

  /// Catat server [ctx] saat cluster pertama dibuka, sebelum ada aksi
  /// pengubah: tanpa catatan itu, konteks yang kemudian menunjuk server lain
  /// tidak dikenali ([ClusterSettings.serverChanged]).
  ///
  /// Tanpa pengaturan tersimpan: yang dicatat tingkat yang berlaku sekarang
  /// (bawaan atau saran Produksi, yang tetap belum ditinjau) beserta
  /// servernya. Entri lama tanpa server: servernya ditambahkan, sisanya tetap.
  /// Entri yang sudah mencatat server, rusak, atau bertingkat tak dikenal
  /// dibiarkan, jadi server yang sudah berganti tidak pernah diam-diam
  /// disetujui dan tingkatnya tidak pernah turun.
  ///
  /// Melempar bila tidak tersimpan (lihat [_write]).
  Future<void> recordFirstSeen(KubeContext ctx) {
    final key = _keyFor(ctx.key);
    final raw = _read(key);
    final ClusterSettings first;
    if (raw == null) {
      first = _defaults(ctx);
    } else {
      // Dibaca dan ditulis tanpa jeda: tidak ada simpanan lain di antaranya.
      Object? j;
      try {
        j = raw is String ? jsonDecode(raw) : null;
      } catch (_) {
        return Future.value();
      }
      if (j is! Map || j['server'] != null) return Future.value();
      final s = forContext(ctx);
      if (s.protection.name != j['protection']) return Future.value();
      first = s;
    }
    final seen = ClusterSettings(
      contextKey: first.contextKey,
      protection: first.protection,
      sshHostId: first.sshHostId,
      apiServerViaBastion: first.apiServerViaBastion,
      protectionConfirmed: first.protectionConfirmed,
      server: kubeServerIdentity(ctx.cluster.server),
    );
    return _write(key, () => _prefs.setString(key, jsonEncode(seen.toJson())));
  }

  static String _pinKey(String contextKey) =>
      'kube.certPin.${Uri.encodeComponent(contextKey)}';

  /// Sidik jari sertifikat API server yang disematkan untuk [ctx]: berkas
  /// kubeconfig + konteks ([KubeContext.key]) + server. Sematan yang dibuat
  /// untuk server lain tidak berlaku (null).
  String? certificatePin(KubeContext ctx) {
    final raw = _read(_pinKey(ctx.key));
    if (raw is! String) return null;
    try {
      final j = jsonDecode(raw);
      if (j is! Map) return null;
      final pin = j['sha256'];
      if (j['server'] != kubeServerIdentity(ctx.cluster.server) ||
          pin is! String ||
          !isSha256Fingerprint(pin)) {
        return null;
      }
      return pin;
    } catch (_) {
      return null;
    }
  }

  /// Percayai sertifikat bersidik jari [fingerprint] untuk server [ctx] saat
  /// ini. Hanya sidik jari yang disimpan, tidak pernah sertifikatnya.
  ///
  /// Sematan lain untuk server yang sama tidak pernah ditimpa diam-diam:
  /// [StateError] dilempar, dan pengguna harus menghapusnya lebih dulu
  /// ([removeCertificatePin]). Melempar juga bila tidak tersimpan.
  Future<void> pinCertificate(KubeContext ctx, String fingerprint) {
    if (!isSha256Fingerprint(fingerprint)) {
      throw ArgumentError.value(fingerprint, 'fingerprint');
    }
    final old = certificatePin(ctx);
    if (old == fingerprint) return Future.value();
    if (old != null) {
      throw StateError(
        'Cluster ini sudah menyematkan sertifikat lain. Hapus sematannya di '
        'Pengaturan cluster lebih dulu.',
      );
    }
    final key = _pinKey(ctx.key);
    final value = jsonEncode({
      'server': kubeServerIdentity(ctx.cluster.server),
      'sha256': fingerprint,
    });
    return _write(key, () => _prefs.setString(key, value));
  }

  /// Hapus sematan sertifikat [ctx] (juga sisa sematan untuk server lama).
  /// Melempar bila tidak tersimpan.
  Future<void> removeCertificatePin(KubeContext ctx) {
    final key = _pinKey(ctx.key);
    if (_read(key) == null) return Future.value();
    return _write(key, () => _prefs.remove(key));
  }

  /// Melempar bila tidak tersimpan (lihat [_write]).
  Future<void> save(ClusterSettings s) {
    final key = _keyFor(s.contextKey);
    return _write(key, () => _prefs.setString(key, jsonEncode(s.toJson())));
  }

  static String _logKey(String contextKey) =>
      'kube.logs.${Uri.encodeComponent(contextKey)}';

  /// Workload yang pengaturan log-nya diingat per cluster.
  static const _maxLogSettings = 200;

  Map<String, Object?> _logMap(String contextKey) {
    final raw = _read(_logKey(contextKey));
    if (raw is! String) return {};
    try {
      final j = jsonDecode(raw);
      return j is Map ? j.cast<String, Object?>() : {};
    } catch (_) {
      return {};
    }
  }

  /// Pengaturan log [workload] di cluster [contextKey].
  LogSettings logSettings(String contextKey, String workload) =>
      LogSettings._fromJson(_logMap(contextKey)[workload]);

  /// Melempar bila tidak tersimpan (lihat [_write]).
  Future<void> saveLogSettings(
    String contextKey,
    String workload,
    LogSettings s,
  ) {
    // Urutan peta = urutan dipakai; yang terlama dibuang lebih dulu.
    final all = _logMap(contextKey)..remove(workload);
    final json = s._toJson();
    if (json.isNotEmpty) all[workload] = json;
    while (all.length > _maxLogSettings) {
      all.remove(all.keys.first);
    }
    final key = _logKey(contextKey);
    return _write(key, () => _prefs.setString(key, jsonEncode(all)));
  }

  static String _debugImageKey(String contextKey) =>
      'kube.debugImage.${Uri.encodeComponent(contextKey)}';

  /// Image container debug terakhir yang dipakai di cluster [contextKey];
  /// null = belum pernah (pakai bawaan).
  String? debugImage(String contextKey) {
    final v = _read(_debugImageKey(contextKey));
    return v is String && v.isNotEmpty ? v : null;
  }

  /// Melempar bila tidak tersimpan (lihat [_write]).
  Future<void> saveDebugImage(String contextKey, String image) {
    final key = _debugImageKey(contextKey);
    return _write(key, () => _prefs.setString(key, image));
  }

  List<String> extraKubeconfigFiles() {
    final raw = _read(_extraKey);
    return raw is List && raw.every((e) => e is String)
        ? raw.cast<String>()
        : const [];
  }

  /// Melempar bila tidak tersimpan (lihat [_write]).
  Future<void> setExtraKubeconfigFiles(List<String> paths) =>
      _write(_extraKey, () => _prefs.setStringList(_extraKey, paths));

  static const _usedKey = 'kube.used';

  /// Kubernetes pernah dipakai di app ini: berandanya dibuka, sebuah cluster
  /// dibuka, atau ada berkas kubeconfig tambahan.
  bool get kubernetesUsed =>
      _read(_usedKey) == true || extraKubeconfigFiles().isNotEmpty;

  /// Gagal menyimpan tidak apa-apa: paling-paling palet bertanya lagi.
  Future<void> markKubernetesUsed() async {
    if (_read(_usedKey) == true) return;
    try {
      await _prefs.setBool(_usedKey, true);
    } catch (_) {}
  }

  bool get globalReadOnly => _read(_globalKey) == true;

  /// Melempar bila penyimpanan menolak — pemanggil wajib memberi tahu
  /// pengguna, bukan menganggapnya tersimpan.
  Future<void> setGlobalReadOnly(bool v) =>
      _write(_globalKey, () => _prefs.setBool(_globalKey, v));
}
