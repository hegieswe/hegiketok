import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../features/settings/settings_providers.dart';
import 'action_log.dart';
import 'cluster_settings.dart';
import 'kube_errors.dart';
import 'kubeconfig.dart';
import 'shell_env.dart';

final clusterSettingsRepositoryProvider = Provider<ClusterSettingsRepository>(
  (ref) => ClusterSettingsRepository(ref.watch(sharedPrefsProvider)),
);

/// Pengaturan per cluster. State = yang disimpan selama app berjalan, hanya
/// untuk memicu rebuild pendengar; baca lewat [ClusterSettingsNotifier.forContext].
final clusterSettingsProvider =
    NotifierProvider<ClusterSettingsNotifier, Map<String, ClusterSettings>>(
        ClusterSettingsNotifier.new);

class ClusterSettingsNotifier extends Notifier<Map<String, ClusterSettings>> {
  ClusterSettingsRepository get _repo =>
      ref.read(clusterSettingsRepositoryProvider);

  @override
  Map<String, ClusterSettings> build() => const {};

  /// Selalu lewat repo: tingkat yang berlaku bergantung pada server [ctx],
  /// bukan hanya pada yang tersimpan.
  ClusterSettings forContext(KubeContext ctx) => _repo.forContext(ctx);

  Future<void> save(ClusterSettings s) async {
    await _repo.save(s);
    state = {...state, s.contextKey: s};
  }

  /// Lihat [ClusterSettingsRepository.pinCertificate].
  Future<void> pinCertificate(KubeContext ctx, String fingerprint) async {
    await _repo.pinCertificate(ctx, fingerprint);
    state = {...state, ctx.key: _repo.forContext(ctx)};
  }

  /// Lihat [ClusterSettingsRepository.removeCertificatePin].
  Future<void> removeCertificatePin(KubeContext ctx) async {
    await _repo.removeCertificatePin(ctx);
    state = {...state, ctx.key: _repo.forContext(ctx)};
  }
}

/// Mode hanya-baca global (sakelar di bilah atas).
final globalReadOnlyProvider =
    NotifierProvider<GlobalReadOnlyNotifier, bool>(GlobalReadOnlyNotifier.new);

class GlobalReadOnlyNotifier extends Notifier<bool> {
  @override
  bool build() => ref.read(clusterSettingsRepositoryProvider).globalReadOnly;

  /// Berlaku seketika di semua tab, lalu disimpan. Melempar bila gagal
  /// disimpan (keadaan di memori tetap [v]).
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

/// Lingkungan shell login (memuat `KUBECONFIG` dari .zshrc dsb. — app yang
/// dibuka dari Finder/Dock tidak mewarisinya). Sama dengan yang dipakai
/// [ClusterSession]/kredensial. Dapat diganti di pengujian agar tidak ada
/// shell sungguhan yang dijalankan.
final kubeEnvironmentProvider = Provider<Future<Map<String, String>> Function()>(
  (ref) => loginShellEnvironment,
);

final kubeconfigLoaderProvider = Provider<KubeconfigLoader>((ref) {
  final environment = ref.read(kubeEnvironmentProvider);
  return (extraFiles) async {
    // Dipanggil malas: shell login baru dijalankan saat kubeconfig pertama
    // kali dibaca (beranda Kubernetes tampil), bukan saat app mulai.
    Map<String, String> shellEnv;
    try {
      shellEnv = await environment();
    } catch (_) {
      shellEnv = const {};
    }
    final (:home, kubeconfig: env) = kubeconfigLocation(shellEnv);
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
  };
});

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

  /// Naik tiap pembacaan; hanya hasil pembacaan terakhir yang dipakai
  /// (muat ulang yang tumpang-tindih bisa selesai tidak berurutan).
  int _generation = 0;

  @override
  Future<KubeconfigLoad> build() {
    _generation++;
    return _load();
  }

  /// Baca ulang semua kubeconfig (mis. setelah berkasnya diubah di luar app).
  Future<void> reload() => _read();

  Future<AsyncValue<KubeconfigLoad>> _read() async {
    final gen = ++_generation;
    final result = await AsyncValue.guard(_load);
    if (ref.mounted && gen == _generation) state = result;
    return result;
  }

  /// Isi TERBARU konteks [old] (berkas lokal dibaca ulang): dipakai sebelum
  /// setiap koneksi yang diminta pengguna, agar token dari `oc login` dsb.
  /// ikut berlaku. Melempar [KubeFailure] bila konteksnya tidak ada lagi.
  Future<KubeContext> refresh(KubeContext old) async {
    final result = await _read();
    final load = result.value;
    if (result.hasError || load == null) {
      throw KubeFailure(
        KubeFailureKind.other,
        'Kubeconfig gagal dibaca ulang.',
        hint: '${result.error}',
      );
    }
    final found = load.contexts.where((c) => c.key == old.key).firstOrNull;
    if (found != null) return found;
    final file = old.sourcePath.split('/').last;
    final problem = load.problems
        .where((p) => p.path == old.sourcePath)
        .firstOrNull;
    throw KubeFailure(
      KubeFailureKind.other,
      'Konteks "${old.name}" tidak ada lagi di kubeconfig $file.',
      hint:
          problem?.message ??
          'Mungkin dihapus, diganti nama, atau berkasnya tidak lagi dibaca. '
              'Buka cluster lain dari daftar, atau pulihkan konteks itu lalu '
              'coba lagi.',
    );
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

/// Catatan aksi lokal di folder data app. Satu instans selama app berjalan,
/// jadi semua tulis lewat satu antrean. Gagal menemukan foldernya dilaporkan
/// sebagai [ActionLogUnavailable]: aksi tanpa catatan tidak dijalankan.
final actionLogProvider = FutureProvider<ActionLog>((ref) async {
  final Directory dir;
  try {
    dir = await getApplicationSupportDirectory();
  } catch (e) {
    throw ActionLogUnavailable(
      'Catatan aksi tidak bisa dibuka: folder data app tidak ditemukan ($e), '
      'jadi aksinya tidak dijalankan. Mulai ulang app lalu coba lagi.',
    );
  }
  return ActionLog('${dir.path}/$kActionLogFileName');
});
