// Workspace + Kubernetes: membuka cluster dari palet perintah, mode
// hanya-baca global di bilah atas, dan bagian "Kubernetes" di Pengaturan.
// Kubeconfig palsu lewat override provider; cluster = FakeKubeApi (loopback).
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/hosts/hosts_home.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/kube/cluster_view.dart';
import 'package:nexus_term/src/features/kube/kube_home.dart';
import 'package:nexus_term/src/features/kube/protection_banner.dart';
import 'package:nexus_term/src/features/kube/server_text.dart';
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
import '../support/kube_guard.dart';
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
  Object? get(String key) => _cache[key];
  final _cache = <String, Object?>{'kube.used': true};
  // Seperti aslinya: cache berubah dulu, baru tulisannya gagal.
  Future<bool> _reject(String key, Object value) async {
    _cache[key] = value;
    return false;
  }

  @override
  Future<bool> setBool(String key, bool value) => _reject(key, value);
  @override
  Future<bool> setString(String key, String value) => _reject(key, value);
  @override
  Future<bool> setStringList(String key, List<String> value) =>
      _reject(key, value);
}

/// Repo yang menghitung berapa kali pengaturan didekode.
class CountingSettings extends ClusterSettingsRepository {
  CountingSettings(super.prefs);
  int reads = 0;
  @override
  ClusterSettings forContext(KubeContext ctx) {
    reads++;
    return super.forContext(ctx);
  }
}

/// Server/kredensial baru untuk konteks yang sama (kunci tetap).
KubeContext changed(KubeContext c, {Uri? server, String? token}) => KubeContext(
  sourcePath: c.sourcePath,
  name: c.name,
  namespace: c.namespace,
  cluster: KubeCluster(name: c.cluster.name, server: server ?? c.cluster.server),
  user: KubeUser(name: c.user.name, token: token ?? c.user.token),
);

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

  group('palet sebelum Kubernetes pernah dipakai', () {
    const unused = {'kube.used': false};
    final show = find.text('Tampilkan cluster Kubernetes…');

    testWidgets('kubeconfig tidak dibaca; satu perintah memuatnya', (
      tester,
    ) async {
      final l = contexts([kctx('dev')]);
      await pumpWorkspace(tester, overrides: l.overrides, initialPrefs: unused);
      await openPalette(tester);
      await type(tester, 'kube');
      expect(l.extras, isEmpty);
      expect(show, findsOneWidget);
      expect(find.text('Muat ulang daftar cluster'), findsNothing);
      expect(find.text('Memuat cluster…'), findsNothing);

      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settleBriefly(tester);
      expect(l.extras, hasLength(1));
      expect(show, findsNothing);
      expect(find.text('Buka cluster: dev'), findsOneWidget);

      // Melihat daftarnya saja belum dihitung memakai Kubernetes.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settleBriefly(tester);
      await openPalette(tester);
      await type(tester, 'kube');
      expect(show, findsOneWidget);
      await unmountWorkspace(tester);
    });

    testWidgets('beranda Kubernetes dibuka → diingat', (tester) async {
      final l = contexts([kctx('dev')]);
      await pumpWorkspace(tester, overrides: l.overrides, initialPrefs: unused);
      await tester.tap(find.byKey(const Key('home.view.kube')));
      await settleBriefly(tester);
      await openPalette(tester);
      await type(tester, 'dev');
      expect(find.text('Buka cluster: dev'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('kube.used'), isTrue);
      await unmountWorkspace(tester);
    });

    testWidgets('cluster dibuka dari palet → diingat', (tester) async {
      await startApi(tester);
      final l = contexts([fakeContext(api, namespace: 'default')]);
      await pumpWorkspace(
        tester,
        settle: false,
        tabs: [localTab()],
        overrides: l.overrides,
        initialPrefs: unused,
      );
      await openPalette(tester);
      await type(tester, 'tampilkan cluster');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settleBriefly(tester);
      await tester.tap(find.text('Buka cluster: lab'));
      await pumpUntil(tester, () => api.activeWatches == 1, reason: 'buka');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('kube.used'), isTrue);
      await closeAll(tester);
    });

    testWidgets('berkas kubeconfig tambahan = sudah dipakai', (tester) async {
      final l = contexts([kctx('dev')]);
      await pumpWorkspace(
        tester,
        overrides: l.overrides,
        initialPrefs: {
          ...unused,
          'kube.extraKubeconfigs': ['/cfg/x'],
        },
      );
      await openPalette(tester);
      await type(tester, 'dev');
      expect(find.text('Buka cluster: dev'), findsOneWidget);
      await unmountWorkspace(tester);
    });
  });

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
      // Alamat bisa terpotong: tooltip memuatnya utuh.
      final address = find.byType(ServerText).hitTestable();
      expect(
        find.ancestor(
          of: address,
          matching: find.byTooltip(tester.widget<ServerText>(address).text),
        ),
        findsOneWidget,
      );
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
      // Palet memakai daftar yang diingat; MEMBUKA cluster membacanya ulang.
      expect(l.extras, hasLength(3), reason: '1 palet + 2 kali dibuka');
      await closeAll(tester);
    });

    testWidgets('palet langsung tampil; cluster menyusul tanpa menggeser '
        'pilihan', (tester) async {
      final pending = Completer<KubeconfigLoad>();
      final l = Loader(() => pending.future);
      await pumpWorkspace(tester, overrides: l.overrides);
      await openPalette(tester);
      expect(
        find.text('Terminal lokal baru', skipOffstage: false),
        findsOneWidget,
      );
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
      expect(tester.getTopLeft(find.text('Terminal lokal baru')), before);
    });

    testWidgets('gagal membaca kubeconfig: perintah lain tetap jalan, gagalnya '
        'terlihat, dan palet berikutnya mencoba lagi', (tester) async {
      var fail = true;
      final l = Loader(() async {
        if (fail) throw StateError('rusak');
        return KubeconfigLoad(contexts: [kctx('zeta')]);
      });
      await pumpWorkspace(tester, settle: false, overrides: l.overrides);
      await openPalette(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('Kubeconfig gagal dibaca'), findsOneWidget);
      expect(
        find.text('Terminal lokal baru', skipOffstage: false),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settleBriefly(tester);

      // Selama percobaan ulang berjalan: "memuat", bukan galat lama.
      fail = false;
      final retry = Completer<KubeconfigLoad>();
      l.load = () => retry.future;
      await openPalette(tester);
      await type(tester, 'zeta');
      expect(find.text('Kubeconfig gagal dibaca'), findsNothing);
      expect(find.textContaining('Tidak ada hasil'), findsNothing);
      expect(find.text('Memuat daftar cluster…'), findsOneWidget);
      retry.complete(KubeconfigLoad(contexts: [kctx('zeta')]));
      await settleBriefly(tester);
      expect(find.text('Buka cluster: zeta'), findsOneWidget);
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
      l.load = () async => KubeconfigLoad(
        contexts: [kctx('dev'), kctx('baru')],
        problems: const [
          KubeconfigProblem(path: '/cfg/rusak.yaml', message: 'Bukan YAML.'),
        ],
      );
      await type(tester, 'muat ulang');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settleBriefly(tester);
      expect(
        find.text(
          'Kubeconfig dibaca ulang: 2 cluster. 1 berkas bermasalah: '
          'rusak.yaml.',
        ),
        findsOneWidget,
      );
      await openPalette(tester);
      await type(tester, 'baru cluster:');
      expect(find.text('Buka cluster: baru'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 1));
    });
  });

  group('kubeconfig berubah selagi tab terbuka', () {
    /// Buka "lab" lewat palet, ubah kubeconfig jadi [next], muat ulang.
    Future<void> openThenReload(
      WidgetTester tester,
      KubeContext Function(KubeContext old) next,
    ) async {
      await startApi(tester);
      final old = fakeContext(api, namespace: 'default');
      final l = contexts([old]);
      await pumpWorkspace(
        tester,
        settle: false,
        tabs: [localTab()],
        overrides: l.overrides,
      );
      await openPalette(tester);
      await type(tester, 'lab');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpUntil(
        tester,
        () => api.activeWatches == 1,
        reason: 'tersambung',
      );
      l.load = () async => KubeconfigLoad(contexts: [next(old)]);
      await openPalette(tester);
      await type(tester, 'muat ulang');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settleBriefly(tester);
      await pressChord(tester, LogicalKeyboardKey.digit1);
      await settleBriefly(tester);
      await openPalette(tester);
      await type(tester, 'lab');
    }

    Future<void> choose(WidgetTester tester) async {
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settleBriefly(tester);
    }

    String headerServer(WidgetTester tester) => tester
        .widget<ServerText>(find.byKey(const Key('kube.header.server')))
        .text;

    testWidgets('server berubah: baris menandai tab lama, tingkat dari '
        'konfigurasi baru; sambung ulang mengganti sesi di tempat', (
      tester,
    ) async {
      late FakeKubeApi b;
      await tester.runAsync(() async => b = await FakeKubeApi.start());
      b.addObjects(FakeKubeApi.pods, [pod('pod-di-b')]);
      await openThenReload(
        tester,
        // Nama cluster baru mirip produksi → tingkatnya ikut berubah.
        (o) => KubeContext(
          sourcePath: o.sourcePath,
          name: o.name,
          namespace: o.namespace,
          cluster: KubeCluster(name: 'b-prod', server: b.url),
          user: o.user,
        ),
      );
      expect(find.text('Terbuka dengan konfigurasi lama'), findsOneWidget);
      expect(find.text('Sudah terbuka'), findsNothing);
      expect(find.textContaining(':${b.url.port}'), findsOneWidget);
      expect(
        tester.widget<KubeBadge>(find.byType(KubeBadge)).text,
        contains('Produksi'),
      );

      // Lihat tab lama saja: masih server A, dan terlihat di kepalanya.
      await choose(tester);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.textContaining('${api.url.port}'), findsWidgets);
      await tester.tap(find.text('Tampilkan tab lama'));
      await settleBriefly(tester);
      expect(find.byType(ClusterView), findsOneWidget);
      expect(headerServer(tester), '127.0.0.1:${api.url.port}');
      expect(b.requestUris, isEmpty);

      // Sambungkan ulang.
      await openPalette(tester);
      await type(tester, 'lab');
      await choose(tester);
      await tester.tap(find.widgetWithText(FilledButton, 'Sambungkan ulang'));
      await pumpUntil(
        tester,
        () => find.text('pod-di-b').evaluate().isNotEmpty,
        reason: 'tersambung ke B',
      );
      expect(headerServer(tester), '127.0.0.1:${b.url.port}');
      expect(find.byType(ClusterView, skipOffstage: false), findsOneWidget);
      await pumpUntil(
        tester,
        () => api.openConnections == 0 && api.activeWatches == 0,
        reason: 'sesi lama ditutup',
      );

      // Kini sama dengan kubeconfig → fokus biasa.
      await openPalette(tester);
      await type(tester, 'lab');
      expect(find.text('Sudah terbuka'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await closeAll(tester);
      await pumpUntil(tester, () => b.openConnections == 0, reason: 'B tutup');
      await tester.runAsync(b.close);
    });

    testWidgets('hanya path server berubah: ditandai, dialog menyebut path', (
      tester,
    ) async {
      await openThenReload(
        tester,
        (o) => KubeContext(
          sourcePath: o.sourcePath,
          name: o.name,
          namespace: o.namespace,
          cluster: KubeCluster(
            name: o.cluster.name,
            server: o.cluster.server.replace(path: '/k8s/clusters/c-xyz'),
          ),
          user: o.user,
        ),
      );
      expect(find.text('Terbuka dengan konfigurasi lama'), findsOneWidget);
      await choose(tester);
      final host = '127.0.0.1:${api.url.port}';
      expect(
        find.textContaining(
          'memakai server $host, sedangkan kubeconfig kini menunjuk ke '
          '$host/k8s/clusters/c-xyz.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Tampilkan tab lama'));
      await settleBriefly(tester);
      await closeAll(tester);
    });

    testWidgets('hanya token berubah: ditandai tanpa menampilkan nilainya', (
      tester,
    ) async {
      await openThenReload(tester, (o) => changed(o, token: 'tok-rahasia-2'));
      expect(find.text('Terbuka dengan konfigurasi lama'), findsOneWidget);
      await choose(tester);
      expect(find.textContaining('kredensial'), findsOneWidget);
      expect(find.textContaining('tok-'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape); // batal
      await settleBriefly(tester);
      expect(find.byType(ClusterView), findsNothing, reason: 'tetap di tab 1');
      expect(api.requestCount('/version'), 1);
      await closeAll(tester);
    });

    testWidgets('tidak berubah: langsung fokus tanpa pertanyaan', (
      tester,
    ) async {
      await openThenReload(tester, changed);
      expect(find.text('Sudah terbuka'), findsOneWidget);
      await choose(tester);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(ClusterView), findsOneWidget);
      expect(api.requestCount('/version'), 1);
      await closeAll(tester);
    });

    for (final width in [1280.0, 800.0]) {
      testWidgets('tingkat tersimpan untuk server lain: pita di tab menyebut '
          'alasannya, juga di Hati-hati ($width)', (tester) async {
        await startApi(tester);
        final s = fakeSession(api, namespace: 'default');
        await pumpWorkspace(
          tester,
          settle: false,
          width: width,
          height: 520,
          tabs: [InitialWorkspaceTab(ClusterTab(s))],
          initialPrefs: {
            'kube.cluster.${Uri.encodeComponent(s.context.key)}':
                '{"protection":"careful","protectionConfirmed":true,'
                '"server":"https://lama.example:6443"}',
          },
        );
        final banner = find.byType(ProtectionBanner);
        expect(
          find.descendant(of: banner, matching: find.text('(server berubah)')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        await tester.tap(
          find.descendant(of: banner, matching: find.text('Tinjau')),
        );
        await settleBriefly(tester);
        await tester.tap(find.text('Simpan'));
        await settleBriefly(tester);
        expect(banner, findsNothing);
        await closeAll(tester);
      });
    }

    testWidgets('jalur beranda memakai aturan yang sama', (tester) async {
      await startApi(tester);
      final ctx = fakeContext(api, namespace: 'default');
      final l = contexts([ctx]);
      await pumpWorkspace(tester, overrides: l.overrides);
      final open = tester
          .widget<HostsHome>(find.byType(HostsHome))
          .onOpenCluster!;
      open(ctx);
      await pumpUntil(tester, () => api.activeWatches == 1, reason: 'watch');
      l.load = () async =>
          KubeconfigLoad(contexts: [changed(ctx, token: 'lain')]);
      open(ctx);
      await settleBriefly(tester);
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settleBriefly(tester);
      await closeAll(tester);
    });
  });

  // Tab di belakang tab lain belum pernah dibangun; jendela yang ditutup tetap
  // membuangnya.
  test('tab cluster yang belum pernah ditampilkan bisa dibuang', () async {
    final api = await FakeKubeApi.start();
    addTearDown(api.close);
    ClusterTab(fakeSession(api)).dispose();
  });

  testWidgets('palet di jendela terkecil: muat, dan posisinya tidak bergantung '
      'pada isi', (tester) async {
    final pending = Completer<KubeconfigLoad>();
    await pumpWorkspace(
      tester,
      width: 800,
      height: 520,
      hosts: const [],
      overrides: Loader(() => pending.future).overrides,
    );
    await openPalette(tester);
    await type(tester, 'te');
    final row = find.text('Terminal lokal baru');
    final before = tester.getTopLeft(row);
    pending.complete(
      KubeconfigLoad(contexts: [for (var i = 0; i < 30; i++) kctx('tes-$i')]),
    );
    await settleBriefly(tester);
    expect(tester.getTopLeft(row), before);
    expect(tester.getRect(find.textContaining(' hasil')).bottom, lessThan(520));
    expect(tester.takeException(), isNull);
  });

  testWidgets('500 konteks: baris malas, pengaturan tidak didekode per '
      'ketikan, ↑ sampai ke baris terakhir', (tester) async {
    final l = contexts([
      for (var i = 0; i < 500; i++) kctx('c$i', path: '/cfg/$i/config'),
    ]);
    late CountingSettings repo;
    await pumpWorkspace(
      tester,
      overrides: [
        ...l.overrides,
        clusterSettingsRepositoryProvider.overrideWith(
          (ref) => repo = CountingSettings(DeadPrefs()),
        ),
      ],
    );
    await openPalette(tester);
    await type(tester, 'buka cluster');
    expect(find.text('500 hasil'), findsOneWidget);
    expect(repo.reads, 500);
    expect(
      find.byType(KubeBadge, skipOffstage: false).evaluate().length,
      lessThan(40),
    );
    await type(tester, 'buka cluster:');
    await type(tester, 'buka');
    expect(repo.reads, 500);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    await tester.pump();
    expect(find.text('Buka cluster: c499'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.pump();
    expect(find.text('Buka cluster: c0'), findsOneWidget);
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
            (ref) => ClusterSettingsRepository(DeadPrefs()),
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

    test('pengaturan cluster & daftar berkas yang ditolak: dilaporkan, nilai '
        'lama tetap berlaku', () async {
      final repo = ClusterSettingsRepository(DeadPrefs());
      final prod = kctx('acme-prod');
      await expectLater(
        repo.save(ClusterSettings(contextKey: prod.key)),
        throwsA(isA<KubeSettingsNotSaved>()),
      );
      expect(repo.forContext(prod).protection, ProtectionLevel.production);
      await expectLater(
        repo.setExtraKubeconfigFiles(['/x']),
        throwsA(isA<KubeSettingsNotSaved>()),
      );
      expect(repo.extraKubeconfigFiles(), isEmpty);
    });

    testWidgets('tingkat perlindungan & berkas yang gagal disimpan '
        'diberitahukan di dialognya', (tester) async {
      final l = contexts([kctx('acme-prod')])..nextPick = '/x/baru.yaml';
      await pumpWorkspace(
        tester,
        overrides: [
          ...l.overrides,
          clusterSettingsRepositoryProvider.overrideWith(
            (ref) => ClusterSettingsRepository(DeadPrefs()),
          ),
        ],
      );
      await tester.tap(find.byKey(const Key('home.view.kube')));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Pengaturan cluster'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('cluster-settings.level.careful')),
      );
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Pengaturan gagal disimpan'),
        findsOneWidget,
      );
      await tester.tap(find.text('Batal'));
      await tester.pumpAndSettle();
      expect(find.text('Produksi (disarankan)'), findsOneWidget);

      await tester.tap(find.text('Berkas kubeconfig…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tambah berkas…'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Tidak bisa mengubah daftar berkas'),
        findsOneWidget,
      );
      expect(find.text('baru.yaml'), findsNothing);
    });

    for (final (theme, width) in [
      for (final w in [800.0, 900.0, 980.0])
        for (final t in ['dark', 'light']) (t, w),
    ]) {
      testWidgets('$width ($theme): pita aktif tidak meluber, palet tetap '
          'bisa diklik', (tester) async {
        await pumpWorkspace(
          tester,
          theme: theme,
          width: width,
          height: 520,
          settle: false,
          tabs: [localTab()], // terminal → tombol split & sidebar ikut tampil
          initialPrefs: {'kube.globalReadOnly': true},
        );
        expect(tester.takeException(), isNull);
        expect(band, findsOneWidget);
        expect(tester.getRect(lock).right, lessThanOrEqualTo(width));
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

  testWidgets('pengaman harness: mengganti environment saja tidak mengaktifkan '
      'pembaca asli', (tester) async {
    await pumpWorkspace(
      tester,
      overrides: [
        kubeEnvironmentProvider.overrideWithValue(
          () async => fail('pembaca asli terpakai'),
        ),
      ],
    );
    final load = await containerOf(tester).read(kubeconfigLoaderProvider)([]);
    expect(load.contexts, isEmpty);
  });

  test('pengaman: ~/.kube asli ditolak dan dicatat; environment kosong juga', () async {
    expect(() => File('$realKubeDir/config'), throwsStateError);
    final c = ProviderContainer(
      overrides: safeKubeOverrides(
        const [],
        realKubeconfigEnvironment: () async => const {},
      ),
    );
    addTearDown(c.dispose);
    await expectLater(c.read(kubeEnvironmentProvider)(), throwsStateError);
    expect(kubeViolations, hasLength(2));
    kubeViolations.clear(); // disengaja di tes ini
  });
}

/// Tooltip pada (atau tepat di sekitar) widget [f].
Finder _tooltipOf(Finder f) {
  final inside = find.descendant(of: f, matching: find.byType(Tooltip));
  return inside.evaluate().isNotEmpty
      ? inside.first
      : find.ancestor(of: f, matching: find.byType(Tooltip)).first;
}
