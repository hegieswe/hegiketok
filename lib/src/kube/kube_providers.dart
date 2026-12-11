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
