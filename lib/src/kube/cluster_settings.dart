import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'kubeconfig.dart';
import 'protection.dart';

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
      );

  /// Sudah ditinjau pengguna untuk server [ctx] saat ini.
  ClusterSettings reviewedFor(KubeContext ctx) => ClusterSettings(
        contextKey: contextKey,
        protection: protection,
        sshHostId: sshHostId,
        apiServerViaBastion: apiServerViaBastion,
        server: kubeServerIdentity(ctx.cluster.server),
      );

  Map<String, Object?> toJson() => {
        'protection': protection.name,
        'sshHostId': sshHostId,
        'apiServerViaBastion': apiServerViaBastion,
        'protectionConfirmed': protectionConfirmed,
        if (server != null) 'server': server,
      };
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

  ClusterSettings forContext(KubeContext ctx) {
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

  /// Melempar bila tidak tersimpan (lihat [_write]).
  Future<void> save(ClusterSettings s) {
    final key = _keyFor(s.contextKey);
    return _write(key, () => _prefs.setString(key, jsonEncode(s.toJson())));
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
