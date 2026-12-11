import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/settings/settings_providers.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:shared_preferences/shared_preferences.dart';

KubeContext ctx(String path, String name) => KubeContext(
      sourcePath: path,
      name: name,
      cluster: KubeCluster(name: 'c', server: Uri.parse('https://10.0.0.1:6443')),
      user: const KubeUser(name: 'u'),
    );

Future<ClusterSettingsRepository> repo([Map<String, Object> init = const {}]) async {
  SharedPreferences.setMockInitialValues(init);
  return ClusterSettingsRepository(await SharedPreferences.getInstance());
}

void main() {
  test('bawaan: careful, terkonfirmasi', () async {
    final s = (await repo()).forContext(ctx('/a', 'dev'));
    expect(s.protection, ProtectionLevel.careful);
    expect(s.protectionConfirmed, isTrue);
    expect(s.contextKey, '/a#dev');
  });

  test('bawaan nama produksi: production, belum dikonfirmasi', () async {
    final s = (await repo()).forContext(ctx('/a', 'acme-prod'));
    expect(s.protection, ProtectionLevel.production);
    expect(s.protectionConfirmed, isFalse);
  });

  test('simpan/muat bolak-balik', () async {
    final r = await repo();
    final c = ctx('/a', 'dev');
    await r.save(ClusterSettings(
      contextKey: c.key,
      protection: ProtectionLevel.readOnly,
      sshHostId: 'h1',
      apiServerViaBastion: '10.0.0.5:6443',
    ));
    final s = r.forContext(c);
    expect(s.protection, ProtectionLevel.readOnly);
    expect(s.sshHostId, 'h1');
    expect(s.apiServerViaBastion, '10.0.0.5:6443');
    expect(s.protectionConfirmed, isTrue);
  });

  test('berkas berbeda dengan nama konteks sama tidak saling timpa', () async {
    final r = await repo();
    final a = ctx('/a/config', 'main');
    final b = ctx('/b/config', 'main');
    await r.save(ClusterSettings(contextKey: a.key, protection: ProtectionLevel.readOnly));
    expect(r.forContext(a).protection, ProtectionLevel.readOnly);
    expect(r.forContext(b).protection, ProtectionLevel.careful);
  });

  test('JSON rusak jatuh ke bawaan tanpa melempar', () async {
    final c = ctx('/a', 'dev');
    for (final bad in ['{nope', '[1]', '{"protection":"zzz"}', '"x"']) {
      final r = await repo({'kube.cluster.${Uri.encodeComponent(c.key)}': bad});
      expect(r.forContext(c).protection, ProtectionLevel.careful);
    }
  });

  test('berkas kubeconfig tambahan', () async {
    final r = await repo();
    expect(r.extraKubeconfigFiles(), isEmpty);
    await r.setExtraKubeconfigFiles(['/x', '/y']);
    expect(r.extraKubeconfigFiles(), ['/x', '/y']);
  });

  test('global read-only default false & tersimpan', () async {
    final r = await repo();
    expect(r.globalReadOnly, isFalse);
    await r.setGlobalReadOnly(true);
    expect(r.globalReadOnly, isTrue);
  });

  test('globalReadOnlyProvider reaktif', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)]);
    addTearDown(container.dispose);
    final seen = <bool>[];
    container.listen(globalReadOnlyProvider, (_, v) => seen.add(v));
    expect(container.read(globalReadOnlyProvider), isFalse);
    await container.read(globalReadOnlyProvider.notifier).set(true);
    expect(seen, [true]);
    expect(prefs.getBool('kube.globalReadOnly'), isTrue);
  });

  test('clusterSettingsProvider reaktif saat simpan', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)]);
    addTearDown(container.dispose);
    final c = ctx('/a', 'dev');
    var n = 0;
    container.listen(clusterSettingsProvider, (_, _) => n++);
    await container.read(clusterSettingsProvider.notifier).save(
        ClusterSettings(contextKey: c.key, protection: ProtectionLevel.production));
    expect(n, 1);
    expect(container.read(clusterSettingsProvider.notifier).forContext(c).protection,
        ProtectionLevel.production);
  });

  test('copyWith bisa menghapus bastion dan alamat API', () {
    const s = ClusterSettings(
      contextKey: '/a#dev',
      protection: ProtectionLevel.readOnly,
      sshHostId: 'h1',
      apiServerViaBastion: '10.0.0.5:6443',
    );
    final kept = s.copyWith(protection: ProtectionLevel.careful);
    expect(kept.sshHostId, 'h1');
    expect(kept.apiServerViaBastion, '10.0.0.5:6443');
    expect(kept.protection, ProtectionLevel.careful);

    final cleared = s.copyWith(sshHostId: null, apiServerViaBastion: null);
    expect(cleared.sshHostId, isNull);
    expect(cleared.apiServerViaBastion, isNull);
    expect(cleared.protection, ProtectionLevel.readOnly);

    final swapped = s.copyWith(sshHostId: 'h2');
    expect(swapped.sshHostId, 'h2');
    expect(swapped.apiServerViaBastion, '10.0.0.5:6443');
  });
}
