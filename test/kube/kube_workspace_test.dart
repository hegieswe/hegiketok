// Workspace + Kubernetes: membuka cluster dari palet perintah, mode
// hanya-baca global di bilah atas, dan bagian "Kubernetes" di Pengaturan.
// Kubeconfig palsu lewat override provider; cluster = FakeKubeApi (loopback).
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/kube/cluster_view.dart';
import 'package:nexus_term/src/features/kube/kube_home.dart';
import 'package:nexus_term/src/features/kube/protection_banner.dart';
import 'package:nexus_term/src/features/terminal/terminal_tab.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/app_harness.dart';
import '../support/demo_sessions.dart';
import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';

KubeContext kctx(
  String name, {
  String path = '/cfg/team/config',
  String server = 'https://10.0.0.1:6443',
}) => KubeContext(
  sourcePath: path,
  name: name,
  cluster: KubeCluster(name: name, server: Uri.parse(server)),
  user: KubeUser(name: 'u-$name'),
);

/// Pembaca kubeconfig palsu yang mencatat pemanggilan.
class Loader {
  Loader(this.load);
  Future<KubeconfigLoad> Function() load;
  final extras = <List<String>>[];
  String? nextPick;

  List<Override> get overrides => [
    kubeconfigLoaderProvider.overrideWithValue((extra) {
      extras.add(extra);
      return load();
    }),
    kubeconfigFilePickerProvider.overrideWithValue(() async => nextPick),
    kubeEnvironmentProvider.overrideWithValue(() async => const {}),
  ];
}

Loader contexts(List<KubeContext> c) =>
    Loader(() async => KubeconfigLoad(contexts: c));

/// Preferensi yang menolak tulisan (disk penuh, plist terkunci, dsb.).
class DeadPrefs extends Fake implements SharedPreferences {
  @override
  bool? getBool(String key) => null;
  @override
  Future<bool> setBool(String key, bool value) async => false;
}

class FailingSettings extends ClusterSettingsRepository {
  FailingSettings(super.prefs);
  @override
  Future<void> setGlobalReadOnly(bool v) async => throw StateError('disk');
}

const lockKey = Key('workspace.globalReadOnly');
const searchKey = Key('palette.search');
final lock = find.byKey(lockKey);
final band = find.text('Mode hanya-baca');

InitialWorkspaceTab localTab() =>
    InitialWorkspaceTab(TerminalTab(DemoLocalSession()));

Future<void> openPalette(WidgetTester tester) async {
  await pressChord(tester, LogicalKeyboardKey.keyK);
  await settleBriefly(tester);
}

Future<void> type(WidgetTester tester, String q) async {
  await tester.enterText(find.byKey(searchKey), q);
  await tester.pump();
}

ProviderContainer containerOf(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(WorkspaceScreen)));

void main() {
  setUpAll(useRealHttpForFakeApi);

  late FakeKubeApi api;
  Future<void> startApi(WidgetTester tester) async {
    await tester.runAsync(() async => api = await FakeKubeApi.start());
    seedLab(api);
  }

  Future<void> closeAll(WidgetTester tester) async {
    await unmountWorkspace(tester);
    await pumpUntil(
      tester,
      () => api.openConnections == 0,
      reason: 'koneksi tertutup',
    );
    await tester.runAsync(api.close);
  }

  group('palet', () {
    testWidgets('menyaring konteks; Enter membuka ClusterTab walau ada tab '
        'lain; membuka palet tidak menyambung', (tester) async {
      await startApi(tester);
      final lab = fakeContext(api, name: 'hegilab', namespace: 'default');
      final l = contexts([kctx('dev'), lab]);
      await pumpWorkspace(
        tester,
        settle: false,
        tabs: [localTab()],
        overrides: l.overrides,
      );
      expect(l.extras, isEmpty, reason: 'belum dibaca saat app mulai');

      await openPalette(tester);
      expect(l.extras, hasLength(1));
      await type(tester, 'hegilab');
      expect(find.text('Buka cluster: hegilab'), findsOneWidget);
      expect(find.text('Buka cluster: dev'), findsNothing);
      expect(find.text('1 hasil'), findsOneWidget);
      await pumpReal(tester);
      expect(api.requestUris, isEmpty, reason: 'palet tidak menyambung');

      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpUntil(
        tester,
        () => find.text('worker-crash').evaluate().isNotEmpty,
        reason: 'tab cluster tersambung',
      );
      expect(find.byType(ClusterView), findsOneWidget);

      // Pindah ke terminal, pilih konteks yang sama lagi → tab lama difokus.
      await pressChord(tester, LogicalKeyboardKey.digit1);
      await settleBriefly(tester);
      expect(find.byType(ClusterView), findsNothing);
      await openPalette(tester);
      await type(tester, 'hegilab');
      expect(find.text('Sudah terbuka'), findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settleBriefly(tester);
      expect(find.byType(ClusterView, skipOffstage: false), findsOneWidget);
      expect(find.byType(ClusterView), findsOneWidget);
      expect(api.requestCount('/version'), 1);
      expect(l.extras, hasLength(1), reason: 'kubeconfig diingat');
      await closeAll(tester);
    });

    testWidgets('palet langsung tampil; cluster menyusul tanpa menggeser '
        'pilihan', (tester) async {
      final pending = Completer<KubeconfigLoad>();
      final l = Loader(() => pending.future);
      await pumpWorkspace(tester, overrides: l.overrides);
      await openPalette(tester);
      expect(find.text('Terminal lokal baru'), findsOneWidget);
      expect(find.text('Memuat cluster…'), findsOneWidget);

      await type(tester, 'hegilab');
      expect(find.textContaining('Tidak ada hasil'), findsNothing);
      expect(find.text('Memuat daftar cluster…'), findsOneWidget);

      // Baris yang sudah tampil tidak bergeser saat cluster datang.
      await type(tester, 'te');
      final before = tester.getTopLeft(find.text('Terminal lokal baru'));
      pending.complete(KubeconfigLoad(contexts: [kctx('tes-a')]));
      await settleBriefly(tester);
      expect(find.text('Memuat cluster…'), findsNothing);
      final cluster = find.text('Buka cluster: tes-a');
      expect(cluster, findsOneWidget);
      expect(
        tester.getTopLeft(cluster).dy -
            tester.getTopLeft(find.text('Terminal lokal baru')).dy,
        greaterThan(0),
        reason: 'ditambahkan di bawah, bukan disisipkan',
      );
      expect(before.dx, tester.getTopLeft(find.text('Terminal lokal baru')).dx);
    });

    testWidgets('gagal membaca kubeconfig: perintah lain tetap jalan, gagalnya '
        'terlihat, dan palet berikutnya mencoba lagi', (tester) async {
      var fail = true;
      final l = Loader(() async {
        if (fail) throw StateError('rusak');
        return KubeconfigLoad(contexts: [kctx('pulih')]);
      });
      await pumpWorkspace(tester, settle: false, overrides: l.overrides);
      await openPalette(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('Kubeconfig gagal dibaca'), findsOneWidget);
      expect(find.text('Terminal lokal baru'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settleBriefly(tester);

      fail = false;
      await openPalette(tester);
      await type(tester, 'pulih');
      expect(find.text('Buka cluster: pulih'), findsOneWidget);
      expect(find.text('Kubeconfig gagal dibaca'), findsNothing);
      await unmountWorkspace(tester);
    });

    testWidgets('berkas rusak disebut; konteks dari berkas lain tetap ada', (
      tester,
    ) async {
      final l = Loader(
        () async => KubeconfigLoad(
          contexts: [kctx('dev')],
          problems: const [
            KubeconfigProblem(path: '/cfg/rusak.yaml', message: 'Bukan YAML.'),
          ],
        ),
      );
      await pumpWorkspace(tester, overrides: l.overrides);
      await openPalette(tester);
      expect(find.text('1 berkas kubeconfig bermasalah'), findsOneWidget);
      await type(tester, 'dev');
      expect(find.text('Buka cluster: dev'), findsOneWidget);
    });

    testWidgets('nama sama dari berkas berbeda bisa dibedakan; tingkat '
        'perlindungan terlihat', (tester) async {
      final l = contexts([
        kctx('admin', path: '/cfg/satu.yaml'),
        kctx('admin', path: '/cfg/dua.yaml'),
        kctx('ops', path: '/a/kube/config'),
        kctx('ops', path: '/b/kube/config'),
        kctx('acme-prod', path: '/cfg/acme.yaml'),
      ]);
      await pumpWorkspace(tester, overrides: l.overrides);
      await openPalette(tester);
      await type(tester, 'admin');
      expect(find.text('Buka cluster: admin'), findsNWidgets(2));
      expect(find.textContaining('satu.yaml'), findsOneWidget);
      expect(find.textContaining('dua.yaml'), findsOneWidget);
      // Berkasnya sendiri bisa dicari.
      await type(tester, 'admin dua');
      expect(find.text('Buka cluster: admin'), findsOneWidget);
      // Nama berkas pun sama → folder pembeda ikut tampil.
      await type(tester, 'ops');
      expect(find.textContaining('a/kube/config'), findsOneWidget);
      expect(find.textContaining('b/kube/config'), findsOneWidget);

      await type(tester, 'acme');
      final badge = tester.widget<KubeBadge>(find.byType(KubeBadge));
      expect(badge.text, 'Produksi (disarankan)');
      expect(badge.color, AppTheme.danger);
    });

    testWidgets('"Muat ulang daftar cluster" membaca ulang kubeconfig', (
      tester,
    ) async {
      final l = contexts([kctx('dev')]);
      await pumpWorkspace(tester, overrides: l.overrides);
      await openPalette(tester);
      l.load = () async =>
          KubeconfigLoad(contexts: [kctx('dev'), kctx('baru')]);
      await type(tester, 'muat ulang');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settleBriefly(tester);
      expect(find.textContaining('2 cluster'), findsOneWidget);
      await openPalette(tester);
      await type(tester, 'baru cluster:');
      expect(find.text('Buka cluster: baru'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 1));
    });
  });

  group('mode hanya-baca global', () {
    testWidgets('satu klik menyala: pita kuning, tersimpan, dan masih aktif '
        'setelah app dibuka ulang', (tester) async {
      await pumpWorkspace(tester);
      expect(band, findsNothing);
      expect(
        tester.widget<Tooltip>(_tooltipOf(lock)).message,
        allOf(contains('cluster Kubernetes'), contains('SSH')),
      );
      await tester.tap(lock);
      await tester.pumpAndSettle();
      expect(band, findsOneWidget);
      expect(tester.widget<Text>(band).style!.color, AppTheme.warning);
      expect(
        tester.widget<Tooltip>(_tooltipOf(lock)).message,
        contains('SSH'),
      );

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('kube.globalReadOnly'), isTrue);

      await tester.pumpWidget(const SizedBox());
      await pumpWorkspace(
        tester,
        initialPrefs: {'kube.globalReadOnly': prefs.getBool('kube.globalReadOnly')!},
      );
      expect(band, findsOneWidget);
      final on = containerOf(tester).read(globalReadOnlyProvider);
      expect(
        decideAccess(
          ProtectionLevel.careful,
          KubeAction.mutate,
          globalReadOnly: on,
        ),
        isA<Denied>(),
      );

      // Tanpa cluster produksi terbuka: mati dengan satu klik.
      await tester.tap(lock);
      await tester.pumpAndSettle();
      expect(band, findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
      final again = await SharedPreferences.getInstance();
      expect(again.getBool('kube.globalReadOnly'), isFalse);
    });

    testWidgets('langsung berlaku di tab cluster; mematikannya minta '
        'konfirmasi hanya bila ada cluster produksi terbuka', (tester) async {
      await startApi(tester);
      await pumpWorkspace(
        tester,
        settle: false,
        tabs: [
          InitialWorkspaceTab(
            ClusterTab(fakeSession(api, name: 'acme-prod', namespace: 'default')),
          ),
          InitialWorkspaceTab(
            ClusterTab(fakeSession(api, name: 'lab', namespace: 'team-a')),
          ),
        ],
      );
      await pressChord(tester, LogicalKeyboardKey.digit2);
      await settleBriefly(tester);
      bool live() => tester
          .widgetList<ClusterView>(
            find.byType(ClusterView, skipOffstage: false),
          )
          .every((v) => v.globalReadOnly);
      expect(live(), isFalse);
      expect(find.byType(ProtectionBanner), findsNothing);

      await tester.tap(lock);
      await settleBriefly(tester);
      expect(find.byType(ClusterView, skipOffstage: false), findsNWidgets(2));
      expect(live(), isTrue);
      expect(find.byType(ProtectionBanner), findsOneWidget);

      // Produksi terbuka (walau bukan tab aktif) → konfirmasi.
      await tester.tap(lock);
      await settleBriefly(tester);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.textContaining('acme-prod'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Batal'));
      await settleBriefly(tester);
      expect(band, findsOneWidget);
      expect(live(), isTrue);

      await tester.tap(lock);
      await settleBriefly(tester);
      await tester.tap(find.text('Matikan'));
      await settleBriefly(tester);
      expect(band, findsNothing);
      expect(live(), isFalse);

      // Tab produksi ditutup → tidak perlu konfirmasi lagi.
      await tester.tap(lock);
      await settleBriefly(tester);
      await pressChord(tester, LogicalKeyboardKey.digit1);
      await settleBriefly(tester);
      await pressChord(tester, LogicalKeyboardKey.keyW);
      await settleBriefly(tester);
      await tester.tap(lock);
      await settleBriefly(tester);
      expect(find.byType(AlertDialog), findsNothing);
      expect(band, findsNothing);
      await closeAll(tester);
    });

    testWidgets('gagal menyimpan → dikatakan, bukan diam-diam', (tester) async {
      await pumpWorkspace(
        tester,
        overrides: [
          clusterSettingsRepositoryProvider.overrideWith(
            (ref) => FailingSettings(DeadPrefs()),
          ),
        ],
      );
      await tester.tap(lock);
      await tester.pumpAndSettle();
      expect(band, findsOneWidget, reason: 'perlindungan tetap berlaku');
      expect(find.textContaining('tidak tersimpan'), findsWidgets);
      await tester.tap(find.text('Mengerti'));
      await tester.pumpAndSettle();
      expect(band, findsOneWidget);
    });

    test('penyimpanan yang menolak (false) dilaporkan sebagai galat', () async {
      await expectLater(
        ClusterSettingsRepository(DeadPrefs()).setGlobalReadOnly(true),
        throwsA(anything),
      );
    });

    for (final theme in ['dark', 'light']) {
      testWidgets('800×520 ($theme): pita aktif tidak meluber, palet tetap '
          'bisa diklik', (tester) async {
        await pumpWorkspace(
          tester,
          theme: theme,
          width: 800,
          height: 520,
          settle: false,
          tabs: [localTab()], // terminal → tombol split & sidebar ikut tampil
          initialPrefs: {'kube.globalReadOnly': true},
        );
        expect(tester.takeException(), isNull);
        expect(band, findsOneWidget);
        expect(tester.getRect(lock).right, lessThanOrEqualTo(800));
        await tester.tap(find.byKey(const Key('workspace.paletteButton')));
        await settleBriefly(tester);
        expect(find.byKey(searchKey), findsOneWidget);
        expect(tester.takeException(), isNull);
        await unmountWorkspace(tester);
      });
    }
  });

  group('pengaturan', () {
    Future<void> openSection(WidgetTester tester) async {
      await pressChord(tester, LogicalKeyboardKey.comma);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('KUBERNETES'),
        200,
        scrollable: find
            .descendant(
              of: find.byType(Drawer),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();
    }

    testWidgets('sakelar yang sama dengan bilah atas; membuka pengaturan '
        'tidak membaca kubeconfig', (tester) async {
      final l = contexts([kctx('dev')]);
      await pumpWorkspace(tester, overrides: l.overrides);
      await openSection(tester);
      expect(find.text('KUBERNETES'), findsOneWidget);
      expect(l.extras, isEmpty);
      await tester.tap(find.text('Mode hanya-baca global'));
      await tester.pumpAndSettle();
      expect(band, findsOneWidget);
      expect(containerOf(tester).read(globalReadOnlyProvider), isTrue);
    });

    testWidgets('produksi terbuka: sakelar pengaturan juga minta konfirmasi', (
      tester,
    ) async {
      await startApi(tester);
      await pumpWorkspace(
        tester,
        settle: false,
        height: 1200,
        initialPrefs: {'kube.globalReadOnly': true},
        tabs: [InitialWorkspaceTab(ClusterTab(fakeSession(api, name: 'x-prod')))],
      );
      await pressChord(tester, LogicalKeyboardKey.comma);
      await settleBriefly(tester);
      await tester.drag(
        find
            .descendant(
              of: find.byType(Drawer),
              matching: find.byType(Scrollable),
            )
            .first,
        const Offset(0, -500),
      );
      await settleBriefly(tester);
      await tester.tap(find.text('Mode hanya-baca global'));
      await settleBriefly(tester);
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('Batal'));
      await settleBriefly(tester);
      expect(containerOf(tester).read(globalReadOnlyProvider), isTrue);
      await closeAll(tester);
    });

    testWidgets('menambah & menghapus berkas kubeconfig; beranda memuat ulang', (
      tester,
    ) async {
      final l = Loader(() async => const KubeconfigLoad());
      l.load = () async => KubeconfigLoad(
        contexts: [
          kctx('dev'),
          if (l.extras.last.contains('/x/tambahan.yaml'))
            kctx('dari-tambahan', path: '/x/tambahan.yaml'),
        ],
      );
      await pumpWorkspace(tester, overrides: l.overrides);
      await tester.tap(find.byKey(const Key('home.view.kube')));
      await tester.pumpAndSettle();
      expect(find.text('dari-tambahan'), findsNothing);

      await openSection(tester);
      await tester.tap(find.byKey(const Key('settings.kubeconfigFiles')));
      await tester.pumpAndSettle();
      l.nextPick = '/x/tambahan.yaml';
      await tester.tap(find.text('Tambah berkas…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Selesai'));
      await tester.pumpAndSettle();
      expect(find.textContaining('1 berkas tambahan'), findsOneWidget);
      expect(find.text('dari-tambahan'), findsOneWidget);

      await tester.tap(find.byKey(const Key('settings.kubeconfigFiles')));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Hapus dari daftar'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Selesai'));
      await tester.pumpAndSettle();
      expect(find.textContaining('berkas tambahan'), findsNothing);
      expect(find.text('dari-tambahan'), findsNothing);
      expect(l.extras.last, isEmpty);
    });
  });

  testWidgets('pengaman harness: tanpa override pun kubeconfig asli tidak '
      'dibaca', (tester) async {
    await pumpWorkspace(tester);
    final c = containerOf(tester);
    final env = await c.read(kubeEnvironmentProvider)();
    expect(env['HOME'], '/nonexistent-hegi-home');
    final load = await c.read(kubeconfigLoaderProvider)(const []);
    expect(load.contexts, isEmpty);
  });
}

/// Tooltip pada (atau tepat di sekitar) widget [f].
Finder _tooltipOf(Finder f) {
  final inside = find.descendant(of: f, matching: find.byType(Tooltip));
  return inside.evaluate().isNotEmpty
      ? inside.first
      : find.ancestor(of: f, matching: find.byType(Tooltip)).first;
}
