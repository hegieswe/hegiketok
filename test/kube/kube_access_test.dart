// Gerbang akses: tabel "Akses interaktif" spec 7.2 ditegakkan saat izin
// DIPAKAI, izin hanya sekali pakai, dan semuanya gugur saat server berganti.
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/settings/settings_providers.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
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
  var now = Duration.zero;
  late KubeAccess access;
  final asked = <AccessDecision>[];

  setUp(() {
    level = ProtectionLevel.careful;
    global = false;
    server = 'https://a.example:6443';
    now = Duration.zero;
    asked.clear();
    access = KubeAccess(
      level: () => level,
      globalReadOnly: () => global,
      routeIdentity: () => server,
      clock: () => now,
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

  test('recheck: hanya setelah dipakai, dan mengikuti keadaan terkini',
      () async {
    final g = await grant();
    expect(g.recheck, _denied);
    g.consume(KubeAction.shell);
    now = const Duration(minutes: 2); // login ulang boleh lama
    g.recheck();
    global = true;
    expect(g.recheck, _denied);
    global = false;
    g.recheck();
    server = 'https://b.example:6443';
    expect(g.recheck, _denied);

    server = 'https://a.example:6443';
    final lease = (await grant()).lease(KubeAction.shell);
    final issued = lease.issue()..consume(KubeAction.shell);
    issued.recheck();
    lease.revoke();
    expect(issued.recheck, _denied);
  });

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

    // Mode hanya-baca global × tingkat × aksi: y = langsung, ? = satu
    // konfirmasi, - = ditolak. Urutan aksinya seperti [_interactive].
    const tables = {
      (false, ProtectionLevel.readOnly): 'yy--',
      (false, ProtectionLevel.careful): 'yyyy',
      (false, ProtectionLevel.production): 'y???',
      (true, ProtectionLevel.readOnly): 'yy--',
      (true, ProtectionLevel.careful): 'yy--',
      (true, ProtectionLevel.production): 'y?--',
    };
    tables.forEach((state, row) {
      for (final (i, a) in _interactive.indexed) {
        test('mode global ${state.$1}, ${state.$2.name}, ${a.name}: '
            '${row[i]}', () async {
          (global, level) = state;
          final g = await ask(a);
          expect(asked, hasLength(row[i] == '?' ? 1 : 0));
          expect(g, row[i] == '-' ? isNull : isNotNull);
          if (g == null) return;
          final lease = g.lease(a);
          g.recheck();
          lease.issue()
            ..consume(a)
            ..recheck();
          asked.clear();
          if (row[i] == '?') expect(await ask(a, answer: false), isNull);
        });
      }
    });

    test('mode global menyala atau mati: port-forward Produksi yang sudah '
        'disetujui tetap berlaku, yang baru ditanya lagi', () async {
      const a = KubeAction.portForward;
      level = ProtectionLevel.production;
      for (final on in [true, false]) {
        global = !on;
        asked.clear();
        final g = await grant(a);
        final lease = g.lease(a);
        global = on;
        access.refresh();
        g.recheck();
        lease.issue().consume(a);
        expect(lease.expired, isFalse);
        expect(access.inputAllowed(a), isTrue);
        expect(asked, hasLength(1));
        expect(await ask(a), isNotNull);
        expect(asked, hasLength(2));
      }
    });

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

  test('confirm melempar: galatnya diteruskan, tanpa izin', () async {
    level = ProtectionLevel.production;
    await expectLater(
      access.request(
        KubeAction.shell,
        target: 't',
        confirm: (_) async => throw StateError('dialog gagal'),
      ),
      throwsStateError,
    );
    expect(await ask(KubeAction.shell), isNotNull);
  });

  test('dua permintaan bersamaan: jawabannya tidak tertukar', () async {
    level = ProtectionLevel.production;
    final answers = [Completer<bool>(), Completer<bool>(), Completer<bool>()];
    final targets = ['a', 'b', 'c'];
    final results = [
      for (var i = 0; i < 3; i++)
        access.request(
          KubeAction.shell,
          target: targets[i],
          confirm: (_) => answers[i].future,
        ),
    ];
    answers[1].complete(false);
    expect(await results[1], isNull);
    answers[0].complete(true);
    final a = (await results[0])!;
    expect(a.target, 'a');
    a.consume(KubeAction.shell);
    global = true;
    answers[2].complete(true);
    expect(await results[2], isNull);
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
        now += const Duration(seconds: 30);
        use(g, KubeAction.shell);
        now += const Duration(seconds: 1);
        expect(() => use(late, KubeAction.shell), _denied);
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
      now += const Duration(hours: 2);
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

    test('izin dari sewa tidak bisa menjadi sewa baru', () async {
      final parent = (await grant()).lease(KubeAction.shell);
      AccessLease? child;
      expect(() => child = parent.issue().lease(KubeAction.shell), _denied);
      parent.revoke();
      expect(child, isNull);
      expect(parent.issue, _denied);
    });

    test('butuh ketik nama sesudah izin keluar → izin dan sewa berhenti',
        () async {
      for (final a in [KubeAction.mutate, KubeAction.destructive]) {
        level = ProtectionLevel.careful;
        final g = await grant(a);
        final unused = await grant(a);
        final l = g.lease(a);
        level = ProtectionLevel.production;
        expect(() => unused.consume(a), _denied);
        expect(() => unused.lease(a), _denied);
        expect(l.issue, _denied);
      }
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

    late FakeKubeApi api;
    late SharedPreferences prefs;
    late ClusterSession s;
    late ClusterTab tab;
    ProviderContainer? container;

    /// Sesi yang membaca pengaturan tersimpan di setiap sambungan, seperti
    /// di workspace.
    Future<void> open(WidgetTester tester) async {
      container = null;
      SharedPreferences.setMockInitialValues({});
      await tester.runAsync(() async {
        api = await FakeKubeApi.start();
        prefs = await SharedPreferences.getInstance();
      });
      seedLab(api);
      final ctx = fakeContext(api, namespace: 'team-a');
      s = ClusterSession(
        ctx,
        ClusterSettings(contextKey: ctx.key),
        currentSettings: (c) =>
            container
                ?.read(clusterSettingsProvider.notifier)
                .forContext(c) ??
            ClusterSettings(contextKey: c.key),
        openSsh: (_, _) async => throw StateError('tidak ada SSH di tes'),
        environment: () async => const {},
        dialer: (_, _) => directDialer(),
      );
      tab = ClusterTab(s);
    }

    Future<void> show(WidgetTester tester, Widget body, {Widget? bar}) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            kubeconfigLoaderProvider.overrideWithValue(
              (_) async => const KubeconfigLoad(),
            ),
            kubeEnvironmentProvider.overrideWithValue(() async => const {}),
          ],
          child: MaterialApp(
            theme: AppTheme.dark,
            home: Scaffold(
              body: Column(
                children: [
                  ?bar,
                  Expanded(child: body),
                ],
              ),
            ),
          ),
        ),
      );
      container = ProviderScope.containerOf(
        tester.element(find.byType(Scaffold).first),
      );
    }

    Future<void> save(ClusterSettings v) =>
        container!.read(clusterSettingsProvider.notifier).save(v);

    Future<AccessLease> lease() async => (await tab.access.request(
      KubeAction.portForward,
      target: 't',
      confirm: (_) async => true,
    ))!.lease(KubeAction.portForward);

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      tab.dispose();
      await pumpUntil(tester, () => api.openConnections == 0, reason: 'tutup');
      await tester.runAsync(api.close);
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('tertutup penuh sebelum digambar; pendengar di luar isi tab '
        'diberi tahu tanpa mengganggu build', (tester) async {
      await open(tester);
      final gate = tab.access;
      for (final a in KubeAction.values) {
        expect(gate.check(a, target: 't'), isA<Denied>(), reason: a.name);
        expect(gate.inputAllowed(a), isFalse, reason: a.name);
      }
      final bar = ListenableBuilder(
        listenable: gate,
        builder: (_, _) =>
            Text(gate.inputAllowed(KubeAction.shell) ? 'buka' : 'kunci'),
      );
      await show(tester, const SizedBox(), bar: bar);
      expect(find.text('kunci'), findsOneWidget);
      await show(tester, Builder(builder: tab.build), bar: bar);
      expect(tester.takeException(), isNull);
      await tester.pump();
      expect(find.text('buka'), findsOneWidget);
      await close(tester);
    });

    testWidgets('mengikuti pengaturan dan mode global, juga saat tab tidak '
        'tampil', (tester) async {
      await open(tester);
      final gate = tab.access;
      await show(tester, Builder(builder: tab.build));
      await pumpUntil(tester, () => s.connected, reason: 'tersambung');
      expect(gate.inputAllowed(KubeAction.shell), isTrue);
      await show(tester, const SizedBox());
      var notified = 0;
      gate.addListener(() => notified++);

      unawaited(container!.read(globalReadOnlyProvider.notifier).set(true));
      expect(notified, 1, reason: 'terkunci seketika, tanpa menunggu bingkai');
      expect(gate.inputAllowed(KubeAction.shell), isFalse);
      await container!.read(globalReadOnlyProvider.notifier).set(false);
      expect(notified, 2);
      await save(
        ClusterSettings(
          contextKey: s.context.key,
          protection: ProtectionLevel.production,
        ),
      );
      expect(notified, 3);
      expect(gate.check(KubeAction.shell), isA<NeedsClick>());

      final last = await lease();
      await close(tester);
      expect(last.issue, _denied);
    });

    testWidgets('sewa terikat pada server dan jalur yang dipakai sesi', (
      tester,
    ) async {
      await open(tester);
      await show(tester, Builder(builder: tab.build));
      await pumpUntil(tester, () => s.connected, reason: 'tersambung');
      final ctx = s.context;
      final direct = ClusterSettings(contextKey: ctx.key);

      // Server lain, walau langsung kembali.
      var l = await lease();
      unawaited(s.connectTo(ctx));
      l.issue(); // jalur yang sama
      unawaited(
        s.connectTo(
          KubeContext(
            name: ctx.name,
            cluster: KubeCluster(
              name: ctx.cluster.name,
              server: ctx.cluster.server.replace(path: '/lain'),
            ),
            user: ctx.user,
            namespace: ctx.namespace,
            sourcePath: ctx.sourcePath,
          ),
        ),
      );
      unawaited(s.connectTo(ctx));
      expect(l.issue, _denied);

      // Tiap perubahan jalur baru berlaku saat sesi menyambung ulang.
      for (final next in [
        direct.copyWith(sshHostId: 'bastion-1'),
        direct.copyWith(sshHostId: 'bastion-2'),
        direct.copyWith(
          sshHostId: 'bastion-2',
          apiServerViaBastion: '10.0.0.5:6443',
        ),
        direct,
      ]) {
        l = await lease();
        await save(next);
        l.issue(); // tersimpan, belum dipakai
        unawaited(s.connectTo(ctx));
        expect(l.issue, _denied, reason: '${next.toJson()}');
        final again = await lease();
        unawaited(s.connectTo(ctx));
        again.issue();
      }

      // Alamat lewat bastion tanpa bastion tidak dipakai: bukan jalur lain.
      l = await lease();
      await save(direct.copyWith(apiServerViaBastion: '10.0.0.5:6443'));
      unawaited(s.connectTo(ctx));
      l.issue();
      await close(tester);
    });
  });
}
