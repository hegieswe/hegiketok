import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../features/settings/settings_providers.dart';
import 'cluster_settings.dart';
import 'kubeconfig.dart';

final clusterSettingsRepositoryProvider = Provider<ClusterSettingsRepository>(
  (ref) => ClusterSettingsRepository(ref.watch(sharedPrefsProvider)),
);

/// Pengaturan per cluster. State = cache yang diubah; setiap [save]
/// memicu rebuild pendengar.
final clusterSettingsProvider =
    NotifierProvider<ClusterSettingsNotifier, Map<String, ClusterSettings>>(
        ClusterSettingsNotifier.new);

class ClusterSettingsNotifier extends Notifier<Map<String, ClusterSettings>> {
  ClusterSettingsRepository get _repo =>
      ref.read(clusterSettingsRepositoryProvider);

  @override
  Map<String, ClusterSettings> build() => const {};

  ClusterSettings forContext(KubeContext ctx) =>
      state[ctx.key] ?? _repo.forContext(ctx);

  Future<void> save(ClusterSettings s) async {
    await _repo.save(s);
    state = {...state, s.contextKey: s};
  }
}

/// Mode hanya-baca global (sakelar di bilah atas).
final globalReadOnlyProvider =
    NotifierProvider<GlobalReadOnlyNotifier, bool>(GlobalReadOnlyNotifier.new);

class GlobalReadOnlyNotifier extends Notifier<bool> {
  @override
  bool build() => ref.read(clusterSettingsRepositoryProvider).globalReadOnly;

  Future<void> set(bool v) async {
    state = v;
    await ref.read(clusterSettingsRepositoryProvider).setGlobalReadOnly(v);
  }
}

/// Pembaca kubeconfig: menerima daftar berkas tambahan, mengembalikan hasil
/// [loadKubeconfigs]. Dipisah sebagai provider agar pengujian tidak pernah
/// membaca berkas sungguhan.
typedef KubeconfigLoader = Future<KubeconfigLoad> Function(
    List<String> extraFiles);

final kubeconfigLoaderProvider = Provider<KubeconfigLoader>(
  (ref) => (extraFiles) async {
    final home = Platform.environment['HOME'] ?? '';
    final env = Platform.environment['KUBECONFIG'];
    final load = await loadKubeconfigs(
      home: home,
      kubeconfigEnv: env,
      extraFiles: extraFiles,
    );
    return withoutMissingDefault(
      load,
      home: home,
      kubeconfigEnv: env,
      exists: (p) => File(p).existsSync(),
    );
  },
);

/// Tanpa `KUBECONFIG` dan tanpa `~/.kube/config`, pengguna sekadar belum
/// memakai Kubernetes — itu bukan berkas rusak. Buang problem untuk path
/// bawaan yang memang tidak ada; berkas yang diminta pengguna (lewat
/// `KUBECONFIG` atau daftar tambahan) tetap dilaporkan.
KubeconfigLoad withoutMissingDefault(
  KubeconfigLoad load, {
  required String home,
  String? kubeconfigEnv,
  required bool Function(String path) exists,
}) {
  if ((kubeconfigEnv ?? '').split(':').any((s) => s.isNotEmpty)) return load;
  final def = '$home/.kube/config';
  if (exists(def)) return load;
  return KubeconfigLoad(
    contexts: load.contexts,
    currentContext: load.currentContext,
    problems: [
      for (final p in load.problems)
        if (p.path != def) p,
    ],
  );
}

/// Daftar konteks dari semua kubeconfig. Hanya membaca berkas lokal (tanpa
/// jaringan) dan baru dibaca saat pertama kali diminta — yaitu ketika
/// beranda Kubernetes tampil, tidak pernah saat app mulai. Hasilnya diingat
/// selama app berjalan; [reload] membaca ulang.
final kubeconfigProvider =
    AsyncNotifierProvider<KubeconfigNotifier, KubeconfigLoad>(
        KubeconfigNotifier.new);

class KubeconfigNotifier extends AsyncNotifier<KubeconfigLoad> {
  ClusterSettingsRepository get _repo =>
      ref.read(clusterSettingsRepositoryProvider);

  Future<KubeconfigLoad> _load() =>
      ref.read(kubeconfigLoaderProvider)(_repo.extraKubeconfigFiles());

  @override
  Future<KubeconfigLoad> build() => _load();

  /// Baca ulang semua kubeconfig (mis. setelah berkasnya diubah di luar app).
  Future<void> reload() async {
    state = await AsyncValue.guard(_load);
  }

  /// Berkas kubeconfig tambahan yang dipilih pengguna.
  List<String> get extraFiles => _repo.extraKubeconfigFiles();

  /// Simpan daftar berkas tambahan lalu baca ulang.
  Future<void> setExtraFiles(List<String> paths) async {
    await _repo.setExtraKubeconfigFiles(paths);
    await reload();
  }
}

/// Pemilih berkas kubeconfig (path, atau null bila dibatalkan). Dapat diganti
/// di pengujian.
final kubeconfigFilePickerProvider = Provider<Future<String?> Function()>(
  (ref) => () async {
    final file = await FilePicker.pickFile(
      dialogTitle: 'Pilih berkas kubeconfig',
    );
    return file?.path;
  },
);
