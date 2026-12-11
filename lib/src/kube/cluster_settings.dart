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
  });

  final String contextKey;
  final ProtectionLevel protection;
  final String? sshHostId;
  final String? apiServerViaBastion;

  /// False bila tingkat hanya saran otomatis (nama mirip produksi) dan
  /// belum ditinjau pengguna.
  final bool protectionConfirmed;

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
      );

  Map<String, Object?> toJson() => {
        'protection': protection.name,
        'sshHostId': sshHostId,
        'apiServerViaBastion': apiServerViaBastion,
        'protectionConfirmed': protectionConfirmed,
      };
}

class ClusterSettingsRepository {
  ClusterSettingsRepository(this._prefs);

  final SharedPreferences _prefs;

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
    final raw = _prefs.get(_keyFor(ctx.key));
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
      return ClusterSettings(
        contextKey: ctx.key,
        protection: level,
        sshHostId: host is String ? host : null,
        apiServerViaBastion: api is String ? api : null,
        protectionConfirmed: confirmed is bool ? confirmed : true,
      );
    } catch (_) {
      return _defaults(ctx);
    }
  }

  Future<void> save(ClusterSettings s) async {
    await _prefs.setString(_keyFor(s.contextKey), jsonEncode(s.toJson()));
  }

  List<String> extraKubeconfigFiles() {
    try {
      return _prefs.getStringList(_extraKey) ?? const [];
    } catch (_) {
      return const [];
    }
  }

  Future<void> setExtraKubeconfigFiles(List<String> paths) async {
    await _prefs.setStringList(_extraKey, paths);
  }

  bool get globalReadOnly => _prefs.getBool(_globalKey) ?? false;

  /// Melempar bila penyimpanan menolak — pemanggil wajib memberi tahu
  /// pengguna, bukan menganggapnya tersimpan.
  Future<void> setGlobalReadOnly(bool v) async {
    if (!await _prefs.setBool(_globalKey, v)) {
      throw StateError('Mode hanya-baca global tidak bisa disimpan.');
    }
  }
}
