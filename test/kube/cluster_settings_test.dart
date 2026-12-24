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

  group('server konteks berubah', () {
    KubeContext at(String server, {String name = 'kerja'}) => KubeContext(
          sourcePath: '/a',
          name: name,
          cluster: KubeCluster(name: 'c', server: Uri.parse(server)),
          user: const KubeUser(name: 'u'),
        );
    final old = at('https://api.dev.example:6443');
    final toProd = at('https://api.prod.example:6443');
    final toDev = at('https://api.dev2.example:6443');

    Future<ClusterSettingsRepository> saved(ProtectionLevel l) async {
      final r = await repo();
      await r.save(ClusterSettings(
        contextKey: old.key,
        protection: l,
        sshHostId: 'h1',
        apiServerViaBastion: '10.0.0.5:6443',
      ).reviewedFor(old));
      return r;
    }

    test('tingkat = yang lebih ketat dari tersimpan & saran; belum ditinjau',
        () async {
      for (final (level, ctx, want) in [
        (ProtectionLevel.careful, toProd, ProtectionLevel.production),
        (ProtectionLevel.careful, toDev, ProtectionLevel.careful),
        (ProtectionLevel.production, toDev, ProtectionLevel.production),
        (ProtectionLevel.readOnly, toProd, ProtectionLevel.readOnly),
        (ProtectionLevel.readOnly, toDev, ProtectionLevel.readOnly),
      ]) {
        final s = (await saved(level)).forContext(ctx);
        expect(s.protection, want, reason: '$level → ${ctx.cluster.server}');
        expect(s.protectionConfirmed, isFalse);
        expect(s.serverChanged, isTrue);
      }
    });

    test('alamat API lama tetap terlihat tetapi tidak dipakai menyambung',
        () async {
      final r = await saved(ProtectionLevel.careful);
      final s = r.forContext(toProd);
      expect(s.sshHostId, 'h1');
      expect(s.apiServerViaBastion, '10.0.0.5:6443');
      expect(s.activeApiServerViaBastion, isNull);
      expect(r.forContext(old).activeApiServerViaBastion, '10.0.0.5:6443');
      // Setelah ditinjau untuk server baru: berlaku lagi, tanpa peringatan.
      await r.save(s.reviewedFor(toProd));
      final after = r.forContext(toProd);
      expect(after.serverChanged, isFalse);
      expect(after.protectionConfirmed, isTrue);
      expect(after.activeApiServerViaBastion, '10.0.0.5:6443');
    });

    test('hanya path berbeda (Rancher) → server berubah', () async {
      final r = await repo();
      final a = at('https://rancher.example/k8s/clusters/c-abc');
      await r.save(ClusterSettings(
        contextKey: a.key,
        apiServerViaBastion: '10.0.0.5:443',
      ).reviewedFor(a));
      for (final other in [
        'https://rancher.example/k8s/clusters/c-xyz',
        'https://rancher.example',
      ]) {
        final s = r.forContext(at(other));
        expect(s.serverChanged, isTrue, reason: other);
        expect(s.protectionConfirmed, isFalse);
        expect(s.activeApiServerViaBastion, isNull);
      }
    });

    test('hanya garis miring akhir, query, atau fragmen berbeda → sama',
        () async {
      for (final (x, y) in [
        ('https://rancher.example/k8s/c-abc', 'https://rancher.example/k8s/c-abc/'),
        ('https://api.example', 'https://api.example/'),
        ('https://api.example/x', 'https://api.example/x/?token=t#f'),
      ]) {
        for (final (from, to) in [(x, y), (y, x)]) {
          final r = await repo();
          await r.save(
              ClusterSettings(contextKey: at(from).key).reviewedFor(at(from)));
          final s = r.forContext(at(to));
          expect(s.serverChanged, isFalse, reason: '$from → $to');
          expect(s.protectionConfirmed, isTrue);
        }
      }
    });

    test('server sama (penulisan, userinfo berbeda) → tanpa peringatan',
        () async {
      final r = await repo();
      final a = at('https://API.example');
      await r.save(ClusterSettings(contextKey: a.key).reviewedFor(a));
      final s = r.forContext(at('https://user:rahasia@api.example:443/'));
      expect(s.serverChanged, isFalse);
      expect(s.protectionConfirmed, isTrue);
    });

    test('userinfo tidak pernah disimpan', () async {
      final r = await repo();
      final a = at('https://user:rahasia@api.example:6443/x?token=t');
      await r.save(ClusterSettings(contextKey: a.key).reviewedFor(a));
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(p.getKeys().single)!;
      expect(raw, contains('https://api.example:6443/x"'));
      expect(raw, isNot(contains('rahasia')));
      expect(raw, isNot(contains('token')));
    });

    group('recordFirstSeen', () {
      String? raw(SharedPreferences p, KubeContext c) =>
          p.getString('kube.cluster.${Uri.encodeComponent(c.key)}');

      test('tanpa pengaturan: server tercatat, tingkat bawaan tetap', () async {
        final r = await repo();
        await r.recordFirstSeen(old);
        final s = r.forContext(old);
        expect(s.server, kubeServerIdentity(old.cluster.server));
        expect(s.protection, ProtectionLevel.careful);
        expect(s.protectionConfirmed, isTrue);
        expect(s.serverChanged, isFalse);
        expect(s.sshHostId, isNull);
        expect(s.apiServerViaBastion, isNull);
      });

      test('lalu konteks menunjuk server lain → serverChanged, saran '
          'ditinjau ulang, tingkat tidak turun', () async {
        for (final (next, want) in [
          (toProd, ProtectionLevel.production),
          (toDev, ProtectionLevel.careful),
        ]) {
          final r = await repo();
          await r.recordFirstSeen(old);
          final s = r.forContext(next);
          expect(s.serverChanged, isTrue, reason: '${next.cluster.server}');
          expect(s.protectionConfirmed, isFalse);
          expect(s.protection, want);
        }
      });

      test('nama mirip produksi: saran Produksi tetap belum ditinjau', () async {
        final r = await repo();
        await r.recordFirstSeen(toProd);
        final s = r.forContext(toProd);
        expect(s.protection, ProtectionLevel.production);
        expect(s.protectionConfirmed, isFalse);
        expect(s.serverChanged, isFalse);
        expect(s.server, kubeServerIdentity(toProd.cluster.server));
        // Pindah ke server dev tidak menurunkan tingkatnya.
        final moved = r.forContext(toDev);
        expect(moved.serverChanged, isTrue);
        expect(moved.protection, ProtectionLevel.production);
      });

      test('pengaturan yang sudah mencatat server tidak disentuh, juga saat '
          'servernya sudah berganti', () async {
        for (final level in ProtectionLevel.values) {
          final r = await saved(level);
          final p = await SharedPreferences.getInstance();
          final before = raw(p, old);
          await r.recordFirstSeen(toDev);
          await r.recordFirstSeen(old);
          expect(raw(p, old), before);
          expect(r.forContext(toDev).serverChanged, isTrue);
          expect(r.forContext(toDev).protection, level);
        }
      });

      test('entri lama tanpa server: server ditambahkan, sisanya tetap',
          () async {
        final r = await repo({
          'kube.cluster.${Uri.encodeComponent(old.key)}':
              '{"protection":"readOnly","sshHostId":"h1",'
                  '"apiServerViaBastion":"10.0.0.5:6443",'
                  '"protectionConfirmed":true}',
        });
        await r.recordFirstSeen(old);
        final s = r.forContext(old);
        expect(s.server, kubeServerIdentity(old.cluster.server));
        expect(s.protection, ProtectionLevel.readOnly);
        expect(s.sshHostId, 'h1');
        expect(s.apiServerViaBastion, '10.0.0.5:6443');
        expect(s.protectionConfirmed, isTrue);
        expect(r.forContext(toProd).serverChanged, isTrue);
      });

      test('isi rusak atau tingkat tak dikenal: dibiarkan', () async {
        for (final bad in [
          '{nope',
          '[1]',
          '{"protection":"zzz"}',
          '"x"',
        ]) {
          final r = await repo({
            'kube.cluster.${Uri.encodeComponent(old.key)}': bad,
          });
          await r.recordFirstSeen(old);
          final p = await SharedPreferences.getInstance();
          expect(raw(p, old), bad);
        }
      });

      test('tidak pernah menurunkan tingkat yang berlaku', () async {
        for (final ctx in [old, toProd, toDev]) {
          for (final stored in [null, ...ProtectionLevel.values]) {
            final r = stored == null ? await repo() : await saved(stored);
            final before = r.forContext(ctx);
            await r.recordFirstSeen(ctx);
            final after = r.forContext(ctx);
            expect(
              protectionStrictness(after.protection),
              greaterThanOrEqualTo(protectionStrictness(before.protection)),
              reason: '$stored → ${ctx.cluster.server}',
            );
            if (!before.protectionConfirmed) {
              expect(after.protectionConfirmed, isFalse);
            }
          }
        }
      });

      test('tidak userinfo, token, atau query yang tersimpan', () async {
        final r = await repo();
        final a = at('https://user:rahasia@api.example:6443/x?token=t');
        await r.recordFirstSeen(a);
        final p = await SharedPreferences.getInstance();
        final text = raw(p, a)!;
        expect(text, isNot(contains('rahasia')));
        expect(text, isNot(contains('token')));
      });
    });

    test('entri lama tanpa server: perilaku tetap', () async {
      final r = await repo({
        'kube.cluster.${Uri.encodeComponent(toProd.key)}':
            '{"protection":"careful","sshHostId":"h1",'
                '"apiServerViaBastion":"10.0.0.5:6443",'
                '"protectionConfirmed":true}',
      });
      final s = r.forContext(toProd);
      expect(s.protection, ProtectionLevel.careful);
      expect(s.protectionConfirmed, isTrue);
      expect(s.serverChanged, isFalse);
      expect(s.activeApiServerViaBastion, '10.0.0.5:6443');
    });
  });

  group('pengaturan log per workload', () {
    const web = 'apps/Deployment|shop/web';

    test('bawaan, simpan, muat; per cluster dan per workload', () async {
      final r = await repo();
      expect(r.logSettings('/a#dev', web), const LogSettings());
      const s = LogSettings(
        containers: {'app'},
        timestamps: true,
        wrap: true,
        regex: true,
        tailLines: 100,
      );
      await r.saveLogSettings('/a#dev', web, s);
      expect(r.logSettings('/a#dev', web), s);
      expect(r.logSettings('/a#lain', web), const LogSettings());
      expect(
        r.logSettings('/a#dev', 'apps/Deployment|shop/api'),
        const LogSettings(),
      );
      // Pengaturan cluster-nya sendiri tidak tersentuh.
      expect(r.forContext(ctx('/a', 'dev')).protection, ProtectionLevel.careful);
    });

    test('isi rusak diabaikan; nilai aneh kembali ke bawaan', () async {
      final key = 'kube.logs.${Uri.encodeComponent('/a#dev')}';
      for (final bad in <Object>[
        'bukan json',
        '[]',
        7,
        '{"$web": 3}',
        '{"$web": {"tail": -5, "containers": [1], "wrap": "ya"}}',
      ]) {
        final r = await repo({key: bad});
        expect(r.logSettings('/a#dev', web), const LogSettings(), reason: '$bad');
        await r.saveLogSettings('/a#dev', web, const LogSettings(wrap: true));
        expect(r.logSettings('/a#dev', web).wrap, isTrue);
      }
    });

    test('jumlahnya dibatasi, yang lama dipakai dibuang dulu', () async {
      final r = await repo();
      for (var i = 0; i < 250; i++) {
        await r.saveLogSettings('/a#dev', 'w$i', const LogSettings(wrap: true));
        await r.saveLogSettings('/a#dev', 'w0', LogSettings(wrap: i.isEven));
      }
      await r.saveLogSettings('/a#dev', 'w0', const LogSettings(wrap: true));
      expect(r.logSettings('/a#dev', 'w0').wrap, isTrue);
      expect(r.logSettings('/a#dev', 'w249').wrap, isTrue);
      expect(r.logSettings('/a#dev', 'w1').wrap, isFalse);
    });
  });
}
