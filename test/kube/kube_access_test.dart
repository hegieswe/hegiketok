// Gerbang akses: tabel "Akses interaktif" spec 7.2 ditegakkan saat izin
// DIPAKAI, izin hanya sekali pakai, dan semuanya gugur saat server berganti.
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/settings/settings_providers.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';

const _interactive = [
  KubeAction.viewLogs,
  KubeAction.portForward,
  KubeAction.shell,
  KubeAction.kubectlTerminal,
];

final _denied = throwsA(isA<AccessDenied>());

void main() {
  var level = ProtectionLevel.careful;
  var global = false;
  var server = 'https://a.example:6443';
  var now = DateTime(2026, 12, 12);
  late KubeAccess access;
  final asked = <AccessDecision>[];

  setUp(() {
    level = ProtectionLevel.careful;
    global = false;
    server = 'https://a.example:6443';
    now = DateTime(2026, 12, 12);
    asked.clear();
    access = KubeAccess(
      level: () => level,
      globalReadOnly: () => global,
      serverIdentity: () => server,
      now: () => now,
    );
  });

  Future<AccessGrant?> ask(KubeAction a, {bool answer = true}) =>
      access.request(
        a,
        target: 'default/api-0',
        confirm: (d) async {
          asked.add(d);
          return answer;
        },
      );
  Future<AccessGrant> grant([KubeAction a = KubeAction.shell]) async =>
      (await ask(a))!;

  group('request mengikuti tabel 7.2', () {
    for (final a in _interactive) {
      test('Hati-hati: ${a.name} diizinkan tanpa dialog', () async {
        final g = await grant(a);
        expect(g.action, a);
        expect(g.target, 'default/api-0');
        expect(asked, isEmpty);
        g.consume(a);
      });

      for (final viaGlobal in [false, true]) {
        test('${viaGlobal ? 'global' : 'Hanya-baca'}: ${a.name}', () async {
          viaGlobal ? global = true : level = ProtectionLevel.readOnly;
          final ok = a == KubeAction.viewLogs || a == KubeAction.portForward;
          expect(await ask(a), ok ? isNotNull : isNull);
          expect(asked, isEmpty);
        });
      }
    }

    test('Produksi: log tanpa dialog', () async {
      level = ProtectionLevel.production;
      expect(await ask(KubeAction.viewLogs), isNotNull);
      expect(asked, isEmpty);
    });

    for (final a in _interactive.skip(1)) {
      test('Produksi: ${a.name} bertanya sekali', () async {
        level = ProtectionLevel.production;
        expect(await ask(a), isNotNull);
        expect(asked.single, isA<NeedsClick>());
        asked.clear();
        expect(await ask(a, answer: false), isNull);
        expect(asked, hasLength(1));
      });
    }

    test('ketik nama: tidak pernah memberi izin, tidak bertanya', () async {
      level = ProtectionLevel.production;
      for (final a in [KubeAction.mutate, KubeAction.destructive]) {
        expect(access.check(a, target: 'api'), isA<NeedsTypedName>());
        expect(await ask(a), isNull);
      }
      expect(asked, isEmpty);
    });
  });

  group('keputusan berubah selagi dialog terbuka', () {
    Future<AccessGrant?> during(KubeAction a, void Function() change) =>
        access.request(
          a,
          target: 't',
          confirm: (_) async {
            change();
            return true;
          },
        );

    test('jadi ditolak → null', () async {
      level = ProtectionLevel.production;
      expect(await during(KubeAction.shell, () => global = true), isNull);
    });

    test('jadi ketik nama → null', () async {
      expect(
        await during(
          KubeAction.mutate,
          () => level = ProtectionLevel.production,
        ),
        isNull,
      );
    });

    test('server berganti → null, walau sudah kembali', () async {
      level = ProtectionLevel.production;
      final a = server;
      expect(await during(KubeAction.shell, () => server = 'b'), isNull);
      server = a;
      expect(
        await during(KubeAction.shell, () {
          server = 'b';
          access.refresh();
          server = a;
          access.refresh();
        }),
        isNull,
      );
    });

    test('gerbang dibuang → null', () async {
      level = ProtectionLevel.production;
      expect(await during(KubeAction.shell, access.dispose), isNull);
    });
  });

  group('AccessGrant', () {
    // consume dan lease memeriksa hal yang sama.
    final uses = <String, void Function(AccessGrant, KubeAction)>{
      'consume': (g, a) => g.consume(a),
      'lease': (g, a) => g.lease(a),
    };
    uses.forEach((name, use) {
      test('$name: hanya sekali', () async {
        final g = await grant();
        use(g, KubeAction.shell);
        expect(() => g.consume(KubeAction.shell), _denied);
        expect(() => g.lease(KubeAction.shell), _denied);
      });

      test('$name: aksi lain ditolak', () async {
        final g = await grant();
        expect(() => use(g, KubeAction.portForward), _denied);
      });

      test('$name: berlaku 30 detik', () async {
        final g = await grant();
        final late = await grant();
        now = now.add(const Duration(seconds: 30));
        use(g, KubeAction.shell);
        now = now.add(const Duration(seconds: 1));
        expect(() => use(late, KubeAction.shell), _denied);
      });

      test('$name: jam yang mundur tidak memperpanjang izin', () async {
        final g = await grant();
        now = now.subtract(const Duration(hours: 1));
        expect(() => use(g, KubeAction.shell), _denied);
      });

      test('$name: mode global menyala sesudah izin keluar', () async {
        final g = await grant();
        global = true; // tanpa refresh(): dihitung saat dipakai
        expect(
          () => use(g, KubeAction.shell),
          throwsA(
            isA<AccessDenied>().having(
              (e) => '$e',
              'alasan',
              contains('hanya-baca global'),
            ),
          ),
        );
      });

      test('$name: server berganti, termasuk yang kembali lagi', () async {
        final g = await grant();
        final a = server;
        server = 'b';
        expect(() => use(g, KubeAction.shell), _denied);
        server = a;
        expect(() => use(g, KubeAction.shell), _denied);
      });

      test('$name: server berganti selagi ditolak, lalu kembali', () async {
        final g = await grant();
        final a = server;
        server = 'b';
        global = true;
        expect(() => use(g, KubeAction.shell), _denied);
        server = a;
        global = false;
        expect(() => use(g, KubeAction.shell), _denied);
      });

      test('$name: gerbang dibuang', () async {
        final g = await grant();
        access.dispose();
        expect(() => use(g, KubeAction.shell), _denied);
      });
    });
  });

  group('AccessLease', () {
    test('satu persetujuan untuk banyak izin sekali pakai', () async {
      level = ProtectionLevel.production;
      final l = (await grant(
        KubeAction.portForward,
      )).lease(KubeAction.portForward);
      expect(l.action, KubeAction.portForward);
      expect(l.target, 'default/api-0');
      now = now.add(const Duration(hours: 2));
      for (var i = 0; i < 3; i++) {
        final g = l.issue();
        expect(g.target, 'default/api-0');
        expect(() => g.consume(KubeAction.shell), _denied);
        g.consume(KubeAction.portForward);
        expect(() => g.consume(KubeAction.portForward), _denied);
      }
      expect(asked, hasLength(1));
    });

    test('Hati-hati → Produksi tetap berlaku; ditolak memblokir sementara',
        () async {
      final l = (await grant()).lease(KubeAction.shell);
      level = ProtectionLevel.production;
      l.issue().consume(KubeAction.shell);
      global = true;
      expect(l.issue, _denied);
      expect(access.inputAllowed(KubeAction.shell), isFalse);
      global = false;
      l.issue().consume(KubeAction.shell);
      expect(access.inputAllowed(KubeAction.shell), isTrue);
    });

    test('revoke mengakhiri sewa dan izin yang belum dipakai', () async {
      final l = (await grant()).lease(KubeAction.shell);
      final g = l.issue();
      l.revoke();
      expect(l.issue, _denied);
      expect(() => g.consume(KubeAction.shell), _denied);
      expect(() => g.lease(KubeAction.shell), _denied);
    });

    test('server berganti: gugur selamanya', () async {
      final l = (await grant()).lease(KubeAction.shell);
      final a = server;
      server = 'b';
      access.refresh();
      server = a;
      access.refresh();
      expect(l.issue, _denied);
      // Izin baru untuk server sekarang tetap bisa diminta.
      (await grant()).lease(KubeAction.shell).issue();
    });

    test('gerbang dibuang: gugur', () async {
      final l = (await grant()).lease(KubeAction.shell);
      access.dispose();
      expect(l.issue, _denied);
      expect(access.inputAllowed(KubeAction.viewLogs), isFalse);
    });
  });

  test('inputAllowed memberi tahu saat mode global menyala lalu mati', () {
    final seen = <bool>[];
    access.addListener(() => seen.add(access.inputAllowed(KubeAction.shell)));
    access.refresh();
    expect(seen, isEmpty, reason: 'tidak ada yang berubah');
    global = true;
    expect(access.inputAllowed(KubeAction.shell), isFalse);
    access.refresh();
    access.refresh();
    global = false;
    access.refresh();
    expect(seen, [false, true]);
    level = ProtectionLevel.production;
    access.refresh();
    server = 'b';
    access.check(KubeAction.shell); // pemeriksaan tidak menelan pemberitahuan
    access.refresh();
    expect(seen, hasLength(4));
  });

  group('ClusterTab', () {
    setUpAll(useRealHttpForFakeApi);

    testWidgets('gerbang mengikuti pengaturan, mode global, dan server sesi, '
        'juga saat tab tidak tampil', (tester) async {
      late FakeKubeApi api;
      late SharedPreferences prefs;
      SharedPreferences.setMockInitialValues({});
      await tester.runAsync(() async {
        api = await FakeKubeApi.start();
        prefs = await SharedPreferences.getInstance();
      });
      seedLab(api);
      final s = fakeSession(api, namespace: 'team-a');
      final tab = ClusterTab(s);
      final gate = tab.access;
      expect(
        gate.inputAllowed(KubeAction.shell),
        isFalse,
        reason: 'pengaturan belum terbaca → tertutup',
      );

      Widget app(Widget body) => ProviderScope(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          kubeconfigLoaderProvider.overrideWithValue(
            (_) async => const KubeconfigLoad(contexts: [], problems: []),
          ),
          kubeEnvironmentProvider.overrideWithValue(() async => const {}),
        ],
        child: MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(body: body),
        ),
      );
      await tester.pumpWidget(app(Builder(builder: tab.build)));
      await pumpUntil(tester, () => s.connected, reason: 'tersambung');
      expect(gate.inputAllowed(KubeAction.shell), isTrue);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(Scaffold).first),
      );
      await tester.pumpWidget(app(const SizedBox())); // tab tidak tampil
      var notified = 0;
      gate.addListener(() => notified++);

      unawaited(container.read(globalReadOnlyProvider.notifier).set(true));
      expect(notified, 1, reason: 'terkunci seketika, tanpa menunggu bingkai');
      expect(gate.inputAllowed(KubeAction.shell), isFalse);
      await container.read(globalReadOnlyProvider.notifier).set(false);
      expect(notified, 2);

      await container
          .read(clusterSettingsProvider.notifier)
          .save(
            ClusterSettings(
              contextKey: s.context.key,
              protection: ProtectionLevel.production,
            ),
          );
      expect(notified, 3);
      expect(gate.check(KubeAction.shell), isA<NeedsClick>());

      Future<AccessLease> lease() async => (await gate.request(
        KubeAction.shell,
        target: 't',
        confirm: (_) async => true,
      ))!.lease(KubeAction.shell);

      final same = await lease();
      final old = s.context;
      unawaited(s.connectTo(old));
      same.issue(); // server yang sama: sambung ulang tidak menggugurkan
      final c = old.cluster;
      unawaited(
        s.connectTo(
          KubeContext(
            name: old.name,
            cluster: KubeCluster(
              name: c.name,
              server: c.server.replace(path: '/lain'),
            ),
            user: old.user,
            namespace: old.namespace,
            sourcePath: old.sourcePath,
          ),
        ),
      );
      unawaited(s.connectTo(old));
      expect(same.issue, _denied);

      final last = await lease();
      tab.dispose();
      expect(last.issue, _denied);
      await tester.pumpWidget(const SizedBox());
      await pumpUntil(tester, () => api.openConnections == 0, reason: 'tutup');
      await tester.runAsync(api.close);
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
