// Tinjauan visual: render layar-layar utama ke PNG (tema gelap & terang)
// dengan data contoh. BUKAN bagian dari `flutter test` biasa (nama berkas
// tanpa akhiran _test); jalankan sengaja:
//
//   flutter test test/visual/render_screens.dart
//
// Hasil: build/visual/*.png
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show ProviderScope;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, ServerSocket, Socket;

import 'package:dartssh2/dartssh2.dart';
import 'package:nexus_term/src/features/kube/action_dialog.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/kube/exec_view.dart'
    show ShellDockItem, ShellPhase, ShellView;
import 'package:nexus_term/src/features/kube/kubectl_terminal.dart';
import 'package:nexus_term/src/features/server_info/server_info_view.dart';
import 'package:nexus_term/src/features/terminal/terminal_tab.dart';
import 'package:nexus_term/src/features/workspace/split_tab.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:nexus_term/src/kube/action_log.dart';
import 'package:nexus_term/src/kube/action_runner.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/overview.dart' show kOverviewNodeScan;
import 'package:nexus_term/src/kube/port_forwarder.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/kube/x509_check.dart' show sha256Fingerprint;
import 'package:nexus_term/src/models/ssh_credentials.dart';
import 'package:nexus_term/src/models/ssh_host.dart';
import 'package:nexus_term/src/ssh/ssh_connector.dart';

import '../support/app_harness.dart';
import '../support/demo_panels.dart';
import '../support/demo_sessions.dart';
import '../support/fake_kube_api.dart';
import '../support/fake_kubectl.dart';
import '../support/fake_kubectl_terminal.dart';
import '../support/fake_pod_logs.dart';
import '../support/kube_view_fixtures.dart';
import '../support/silent_ssh.dart';
import '../support/temp_dir.dart';
import '../support/visual.dart';

/// Pasang app untuk dipotret: font asli, bayangan asli, kerapatan 2x.
Future<void> pumpApp(
  WidgetTester tester, {
  required String theme, // 'dark' | 'light'
  List<SshHost>? hosts,
  List<InitialWorkspaceTab> tabs = const [],
  double width = 1280,
  double height = 800,
  bool settle = true,
  List<Override> overrides = const [],
  Map<String, Object> prefs = const {},
}) async {
  // Mesin uji menggambar bayangan sebagai garis hitam pejal; untuk tinjauan
  // visual kita mau bayangan asli. WAJIB dikembalikan sebelum tes selesai
  // (lihat [visual]).
  debugDisableShadows = false;
  await pumpWorkspace(
    tester,
    theme: theme,
    hosts: hosts,
    tabs: tabs,
    width: width,
    height: height,
    pixelRatio: 2.0,
    settle: settle,
    overrides: overrides,
    initialPrefs: prefs,
    wrap: (app) => RepaintBoundary(key: shotBoundaryKey, child: app),
  );
}

/// Bungkus badan tes visual: memulihkan pengaturan debug mesin uji, dan
/// melepas pohon widget agar timer (kursor terminal, dsb.) tidak tertinggal.
Future<void> visual(WidgetTester tester, Future<void> Function() body) async {
  try {
    await body();
  } finally {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
    debugDisableShadows = true;
  }
}

SshCredentials _creds(SshHost h) => demoCreds(h);

/// Tiga tab: tersambung, gagal login, sedang menyambung.
List<InitialWorkspaceTab> demoTabs() {
  final hosts = {for (final h in sampleHosts()) h.id: h};
  final web = hosts['web1']!, db = hosts['db']!, k8s = hosts['k8s']!;
  final bastion = hosts['bastion']!;
  // Sesi lewat bastion + tmux persisten + agent forwarding → lencana di bar.
  final webCreds = SshCredentials(
    host: web.host,
    username: web.username,
    privateKey: 'x',
    forwardAgent: true,
    jumpHosts: [_creds(bastion)],
  );
  return [
    InitialWorkspaceTab(
        TerminalTab(
            DemoConnectedSsh(webCreds, label: web.label, persistent: true)),
        hostId: web.id),
    InitialWorkspaceTab(TerminalTab(demoFailedSsh(_creds(db), label: db.label)),
        hostId: db.id),
    InitialWorkspaceTab(
        TerminalTab(demoConnectingSsh(_creds(k8s), label: k8s.label)),
        hostId: k8s.id),
    InitialWorkspaceTab(TerminalTab(DemoLocalSession())),
  ];
}

KubeContext _kctx(String name, String path, String server,
        {String? ns, bool insecure = false, String? authProvider}) =>
    KubeContext(
      sourcePath: path,
      name: name,
      namespace: ns,
      cluster: KubeCluster(
          name: name, server: Uri.parse(server), insecureSkipTlsVerify: insecure),
      user: KubeUser(name: 'u', authProviderName: authProvider),
    );

/// Kubeconfig contoh (fiktif) untuk beranda Kubernetes.
final _kubeLoad = KubeconfigLoad(
  contexts: [
    _kctx('dev-cluster', '/Users/demo/.kube/config', 'https://10.20.0.5:6443',
        ns: 'team-a'),
    _kctx('acme-prod', '/Users/demo/kube/acme-prod.yaml',
        'https://api.acme.example.com'),
    _kctx('staging-onprem', '/Users/demo/.kube/config',
        'https://10.30.0.10:6443', ns: 'staging'),
    _kctx('audit-readonly', '/Users/demo/.kube/config',
        'https://audit.example.com:8443'),
    _kctx('legacy-gke', '/Users/demo/kube/legacy.yaml',
        'https://203.0.113.10', insecure: true, authProvider: 'gcp'),
    _kctx('k3d-hegilab', '/Users/demo/.kube/config', 'https://127.0.0.1:6550'),
  ],
  problems: const [
    KubeconfigProblem(
      path: '/Users/demo/kube/rusak.yaml',
      message: 'Berkas bukan YAML yang valid, periksa sintaksnya.',
    ),
  ],
);

String _kubeKey(String path, String name) =>
    'kube.cluster.${Uri.encodeComponent('$path#$name')}';

final _kubePrefs = <String, Object>{
  _kubeKey('/Users/demo/.kube/config', 'staging-onprem'):
      '{"protection":"careful","sshHostId":"bastion",'
          '"apiServerViaBastion":"10.30.0.10:6443"}',
  _kubeKey('/Users/demo/.kube/config', 'audit-readonly'):
      '{"protection":"readOnly"}',
  'kube.extraKubeconfigs': [
    '/Users/demo/kube/acme-prod.yaml',
    '/Users/demo/kube/legacy.yaml',
  ],
};

List<Override> _kubeOverrides(KubeconfigLoad load) => [
      kubeconfigLoaderProvider.overrideWithValue((_) async => load),
      kubeconfigFilePickerProvider.overrideWithValue(() async => null),
    ];

void main() {
  setUpAll(() async {
    // Tab cluster bicara HTTP sungguhan ke FakeKubeApi (127.0.0.1).
    useRealHttpForFakeApi();
    final ok = await loadRealFonts();
    if (!ok) {
      // ignore: avoid_print
      print('⚠️  Font sistem tidak ditemukan — hasil render memakai font uji.');
    }
  });

  final mac = TargetPlatformVariant.only(TargetPlatform.macOS);

  /// Daftarkan satu skenario visual untuk kedua tema.
  void scene(String name,
      Future<void> Function(WidgetTester tester, String theme) body) {
    for (final theme in ['dark', 'light']) {
      testWidgets('$name ($theme)', (tester) async {
        await visual(tester, () => body(tester, theme));
      }, variant: mac);
    }
  }

  scene('home', (tester, theme) async {
    await pumpApp(tester, theme: theme);
    await shoot(tester, 'home-$theme');
  });

  scene('home kosong', (tester, theme) async {
    await pumpApp(tester, theme: theme, hosts: const []);
    await shoot(tester, 'home-empty-$theme');
  });

  scene('workspace bertab', (tester, theme) async {
    await pumpApp(tester, theme: theme, tabs: demoTabs(), settle: false);
    await shoot(tester, 'ws-connected-$theme');
    await tester.tap(find.text('db-primary').last);
    await settleBriefly(tester);
    await shoot(tester, 'ws-failed-$theme');
    await tester.tap(find.text('k8s-control-1').last);
    await settleBriefly(tester);
    await shoot(tester, 'ws-connecting-$theme');
    await tester.tap(find.text('Local').last);
    await settleBriefly(tester);
    await shoot(tester, 'ws-local-$theme');
  });

  scene('split', (tester, theme) async {
    final hosts = {for (final h in sampleHosts()) h.id: h};
    final a = hosts['web1']!, b = hosts['web2']!;
    await pumpApp(tester, theme: theme, settle: false, tabs: [
      InitialWorkspaceTab(
          SplitTab(
            TerminalTab(DemoConnectedSsh(_creds(a), label: a.label)),
            TerminalTab(DemoConnectedSsh(_creds(b), label: b.label)),
          ),
          hostId: a.id),
    ]);
    await shoot(tester, 'ws-split-$theme');
    // Nyalakan "ketik ke semua" lewat tombol di bar panel.
    await tester.tap(find.byTooltip('Ketik ke semua panel sekaligus').first);
    await settleBriefly(tester);
    await shoot(tester, 'ws-split-sync-$theme');
  });

  scene('split atas-bawah (SSH + lokal)', (tester, theme) async {
    final hosts = {for (final h in sampleHosts()) h.id: h};
    final a = hosts['db']!;
    await pumpApp(tester, theme: theme, settle: false, tabs: [
      InitialWorkspaceTab(
          SplitTab(
            TerminalTab(DemoConnectedSsh(_creds(a), label: a.label)),
            TerminalTab(DemoLocalSession()),
            direction: Axis.vertical,
          ),
          hostId: a.id),
    ]);
    await shoot(tester, 'ws-split-vertical-$theme');
  });

  scene('editor host', (tester, theme) async {
    Finder field(String name) => find.byKey(Key('host-editor.$name'));

    await pumpApp(tester, theme: theme);
    await tester.tap(find.text('Host baru'));
    await tester.pumpAndSettle();
    await shoot(tester, 'editor-empty-$theme');

    await tester.enterText(field('host'), 'root@10.0.1.13');
    await tester.enterText(field('username'), 'deploy!Rahasia1');
    await tester.enterText(field('password'), 'rahasia');
    await tester.enterText(field('label'), 'web-03');
    await tester.pumpAndSettle();
    await shoot(tester, 'editor-warnings-$theme');

    await tester.enterText(field('host'), '10.0.1.13');
    await tester.enterText(field('username'), 'deploy');
    await tester.tap(find.text('SSH Key'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Buat key baru (ed25519)'));
    await tester.pumpAndSettle();
    await shoot(tester, 'editor-key-$theme');

    // Opsi lanjutan terbuka (di layar tinggi supaya semuanya terlihat).
    await tester.ensureVisible(field('advancedToggle'));
    await tester.pumpAndSettle();
    await tester.tap(field('advancedToggle'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Agent forwarding'));
    await tester.pumpAndSettle();
    await shoot(tester, 'editor-advanced-$theme');
  });

  scene('editor host: hasil tes & galat', (tester, theme) async {
    Finder field(String name) => find.byKey(Key('host-editor.$name'));

    await pumpApp(tester, theme: theme, height: 720);
    await tester.tap(find.text('Host baru'));
    await tester.pumpAndSettle();
    // Simpan tanpa mengisi → validasi kolom wajib.
    await tester.tap(find.text('Simpan'));
    await tester.pumpAndSettle();
    await shoot(tester, 'editor-validation-$theme');

    await tester.enterText(field('host'), '10.0.1.13');
    await tester.enterText(field('username'), 'deploy');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Tes koneksi'));
    await tester.pumpAndSettle();
    await shoot(tester, 'editor-test-note-$theme');
  });

  scene('koneksi cepat', (tester, theme) async {
    await pumpApp(tester, theme: theme);
    await tester.tap(find.text('SSH'));
    await tester.pumpAndSettle();
    await shoot(tester, 'quick-connect-$theme');

    await tester.enterText(
        find.byKey(const Key('quick-connect.host')), 'deploy@10.0.1.13:2200');
    await tester.pumpAndSettle();
    await shoot(tester, 'quick-connect-warning-$theme');
    await tester.tap(find.byKey(const Key('quick-connect.password')));
    await tester.pumpAndSettle();
    await shoot(tester, 'quick-connect-split-$theme');
  });

  scene('pengaturan', (tester, theme) async {
    await pumpApp(tester, theme: theme, height: 900);
    await pressChord(tester, LogicalKeyboardKey.comma);
    await tester.pumpAndSettle();
    await shoot(tester, 'settings-$theme');

    await tester.scrollUntilVisible(
      find.text('PINTASAN KEYBOARD'),
      300,
      scrollable: find.descendant(
        of: find.byType(Drawer),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.pumpAndSettle();
    await shoot(tester, 'settings-shortcuts-$theme');
  });

  for (final (size, w, h) in [('', 1280.0, 760.0), (' 800x520', 800.0, 520.0)]) {
    scene('catatan aksi$size', (tester, theme) async {
      final tag = size.isEmpty ? '' : '-min';
      late Directory dir;
      late ActionLog log;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('hegi-visual-actionlog-');
        log = ActionLog('${dir.path}/kube-actions.jsonl');
        var minute = 0;
        Future<String> begin(String ctx, String file, String? ns, String kind,
                String name, String verb, {bool dryRun = false}) =>
            log.begin(ActionRecord(
              time: DateTime(2026, 12, 24, 9, minute += 3, 12),
              contextName: ctx,
              contextFile: file,
              server: ctx == 'acme-prod'
                  ? 'https://api.acme.example.com'
                  : 'https://10.20.0.5:6443',
              namespace: ns,
              kind: kind,
              name: name,
              verb: verb,
              dryRun: dryRun,
            ));
        const dev = '/Users/demo/.kube/config';
        const prod = '/Users/demo/kube/acme-prod.yaml';
        await begin('dev-cluster', dev, null, 'Node', 'k3d-hegilab-agent-1', 'cordon');
        var id = await begin('dev-cluster', dev, 'team-a', 'Pod', 'api-7f9c-x2', 'delete', dryRun: true);
        await log.finish(id, ActionOutcome.succeeded);
        id = await begin('dev-cluster', dev, 'team-a', 'Pod', 'api-7f9c-x2', 'delete');
        await log.finish(id, ActionOutcome.succeeded);
        id = await begin('acme-prod', prod, 'payments', 'Deployment', 'checkout', 'scale', dryRun: true);
        await log.finish(id, ActionOutcome.failed,
            detail: 'admission webhook "policy.acme.example.com" menolak: '
                'replicas di namespace payments minimal 3.');
        id = await begin('acme-prod', prod, 'payments',
            'Deployment', 'checkout-service-with-a-really-long-generated-name-v2', 'patch');
        await log.finish(id, ActionOutcome.uncertain,
            detail: 'Sambungan putus setelah permintaan terkirim; objek dibaca ulang.');
        id = await begin('dev-cluster', dev, 'team-a', 'CronJob', 'nightly-report', 'patch');
        await log.finish(id, ActionOutcome.cancelled);
        await begin('acme-prod', prod, 'payments', 'Deployment', 'checkout', 'restart');
      });
      addTearDown(() => deleteTemp(dir, quiet: true));
      await pumpApp(tester, theme: theme, width: w, height: h, overrides: [
        actionLogProvider.overrideWith((ref) async => log),
      ]);
      await pressChord(tester, LogicalKeyboardKey.comma);
      await tester.pumpAndSettle();
      final entry = find.byKey(const Key('settings.actionLog'));
      await tester.scrollUntilVisible(entry, 200,
          scrollable: find
              .descendant(of: find.byType(Drawer), matching: find.byType(Scrollable))
              .first);
      await tester.pumpAndSettle();
      await shoot(tester, 'action-log-entry$tag-$theme');
      await tester.tap(entry);
      for (var i = 0; i < 100 && find.text('berhasil').evaluate().isEmpty; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      await tester.pumpAndSettle();
      await shoot(tester, 'action-log$tag-$theme');
      await tester.tap(find.byKey(const Key('actionLog.cluster')));
      await tester.pumpAndSettle();
      await shoot(tester, 'action-log-clusters$tag-$theme');
      await tester.tap(find.text('acme-prod').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('actionLog.outcome.failed')));
      await tester.pumpAndSettle();
      await shoot(tester, 'action-log-filtered$tag-$theme');
      await tester.tap(find.byKey(const Key('actionLog.outcome.succeeded')));
      await tester.pumpAndSettle();
      await shoot(tester, 'action-log-nomatch$tag-$theme');
    });
  }

  scene('command palette', (tester, theme) async {
    await pumpApp(tester, theme: theme);
    await pressChord(tester, LogicalKeyboardKey.keyK);
    await tester.pumpAndSettle();
    await shoot(tester, 'palette-$theme');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await shoot(tester, 'palette-selected-$theme');

    await tester.enterText(find.byKey(const Key('palette.search')), 'te');
    await tester.pumpAndSettle();
    await shoot(tester, 'palette-filter-$theme');

    await tester.enterText(find.byKey(const Key('palette.search')), 'zzz');
    await tester.pumpAndSettle();
    await shoot(tester, 'palette-empty-$theme');
  });

  scene('command palette di workspace', (tester, theme) async {
    await pumpApp(tester, theme: theme, tabs: demoTabs(), settle: false);
    await pressChord(tester, LogicalKeyboardKey.keyK);
    await settleBriefly(tester);
    await tester.enterText(find.byKey(const Key('palette.search')), 'spl');
    await settleBriefly(tester);
    await shoot(tester, 'palette-workspace-$theme');
  });

  scene('menu kartu host', (tester, theme) async {
    await pumpApp(tester, theme: theme);
    await tester.tap(find.byTooltip('Aksi').first);
    await tester.pumpAndSettle();
    await shoot(tester, 'card-menu-$theme');
  });
  // ── Panel server (data contoh) ─────────────────────────────────────────
  scene('panel server', (tester, theme) async {
    final panels = {
      'info': demoServerInfoTab(),
      'docker': demoDockerTab(),
      'services': demoServicesTab(),
      'cron': demoCronTab(),
      'users': demoUsersTab(),
      'sftp': demoSftpTab(),
    };
    await pumpApp(tester, theme: theme, settle: false, height: 900, tabs: [
      for (final t in panels.values) InitialWorkspaceTab(t, hostId: 'web1'),
    ]);
    var index = 0;
    for (final name in panels.keys) {
      index++;
      await pressChord(tester, LogicalKeyboardKey(0x30 + index));
      await settleBriefly(tester);
      await shoot(tester, 'panel-$name-$theme');
    }
  });

  scene('info server: beban tinggi', (tester, theme) async {
    await pumpApp(tester, theme: theme, settle: false, height: 900, tabs: [
      InitialWorkspaceTab(demoServerInfoTab(stressed: true), hostId: 'web1'),
    ]);
    await shoot(tester, 'panel-info-stressed-$theme');

    // Bagian bawah: penyimpanan & jaringan.
    await tester.scrollUntilVisible(
      find.text('JARINGAN'),
      400,
      scrollable: find
          .descendant(
            of: find.byType(ServerInfoView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await settleBriefly(tester);
    await shoot(tester, 'panel-info-bottom-$theme');
  });

  scene('info server: jendela sempit', (tester, theme) async {
    await pumpApp(tester,
        theme: theme, settle: false, width: 900, height: 900, tabs: [
      InitialWorkspaceTab(demoServerInfoTab(), hostId: 'web1'),
    ]);
    await shoot(tester, 'panel-info-narrow-$theme');
  });
  // ── Ukuran jendela terkecil (800×520) ──────────────────────────────────
  scene('jendela terkecil', (tester, theme) async {
    await pumpApp(tester, theme: theme, width: 800, height: 520);
    await shoot(tester, 'min-home-$theme');
  });

  scene('jendela terkecil: workspace', (tester, theme) async {
    await pumpApp(tester,
        theme: theme, width: 800, height: 520, tabs: demoTabs(), settle: false);
    await shoot(tester, 'min-ws-$theme');
    await pressChord(tester, LogicalKeyboardKey.keyB); // sembunyikan sidebar
    await settleBriefly(tester);
    await shoot(tester, 'min-ws-nosidebar-$theme');
  });
  scene('menu klik-kanan terminal', (tester, theme) async {
    await pumpApp(tester, theme: theme, tabs: demoTabs(), settle: false);
    await tester.tapAt(
      const Offset(700, 420),
      buttons: kSecondaryMouseButton,
      kind: PointerDeviceKind.mouse,
    );
    await settleBriefly(tester);
    await shoot(tester, 'terminal-menu-$theme');
  });

  // ── Kubernetes (kubeconfig contoh; tanpa berkas & jaringan) ─────────────
  Future<void> openKube(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('home.view.kube')));
    await tester.pumpAndSettle();
  }

  scene('kube beranda', (tester, theme) async {
    await pumpApp(tester,
        theme: theme,
        overrides: _kubeOverrides(_kubeLoad),
        prefs: _kubePrefs);
    await openKube(tester);
    await shoot(tester, 'kube-home-$theme');

    await tester.tap(find.byTooltip('Pengaturan cluster').at(1)); // acme-prod
    await tester.pumpAndSettle();
    await shoot(tester, 'kube-settings-suggested-$theme');
    await tester.tap(find.text('Batal'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Pengaturan cluster').at(2)); // bastion
    await tester.pumpAndSettle();
    await shoot(tester, 'kube-settings-bastion-$theme');
    await tester.tap(find.text('Batal'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Berkas kubeconfig…'));
    await tester.pumpAndSettle();
    await shoot(tester, 'kube-files-$theme');
  });

  // Dialog aksi pengubah: tiga tingkat, hasil dry-run, dan laporannya.
  for (final (size, w, h) in [('', 1280.0, 800.0), (' 800x520', 800.0, 520.0)]) {
    scene('kube dialog aksi$size', (tester, theme) async {
      await pumpApp(tester, theme: theme, width: w, height: h);
      final tag = size.isEmpty ? '' : '-min';
      final ctx = tester.element(find.byType(Scaffold).first);
      KubeActionSpec spec(KubeAction action, String title, String summary,
              {List<String> details = const []}) =>
          KubeActionSpec(
            action: action,
            verb: 'delete',
            type: FakeKubeApi.pods,
            namespace: 'payments',
            name: 'checkout-7f9c5d-x2kq',
            title: title,
            summary: summary,
            details: details,
            build: () => MutationRequest.delete(FakeKubeApi.pods,
                namespace: 'payments', name: 'checkout-7f9c5d-x2kq', uid: 'u'),
          );
      final restart = spec(
          KubeAction.mutate,
          'Restart pod checkout-7f9c5d-x2kq',
          'Container di pod ini dimulai ulang satu per satu.');
      final delete = spec(
          KubeAction.destructive,
          'Hapus pod checkout-7f9c5d-x2kq',
          'Pod ini dihapus; ReplicaSet-nya membuat pod pengganti dengan nama '
              'baru.',
          details: const [
            'Koneksi yang sedang berjalan ke pod ini terputus.',
            'Log pod ini tidak bisa dibaca lagi setelah dihapus.',
          ]);
      Future<void> close() async {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
      }

      Future<void> open(AccessDecision d, KubeActionSpec s, String name,
          {String cluster = 'staging-onprem',
          bool production = false,
          MutationResult? dryRun,
          String? typed}) async {
        unawaited(confirmAction(ctx, d, s,
            cluster: cluster, production: production, dryRun: dryRun));
        await tester.pumpAndSettle();
        if (typed != null) {
          await tester.enterText(
              find.byKey(const Key('kube.action.typedName')), typed);
          await tester.pumpAndSettle();
        }
        await shoot(tester, 'kube-action-$name$tag-$theme');
        await close();
      }

      await open(
          const NeedsClick(message: 'Terapkan perubahan ini ke cluster?'),
          restart,
          'careful');
      await open(
          const NeedsClick(
              strict: true,
              message: 'Tindakan ini menghapus atau menghentikan workload dan '
                  'tidak bisa dibatalkan. Yakin ingin melanjutkan?'),
          delete,
          'strict');
      await open(const NeedsTypedName(expected: 'checkout-7f9c5d-x2kq'), delete,
          'production',
          cluster: 'acme-prod', production: true, typed: 'checkout-7f9c');
      await open(const NeedsTypedName(expected: 'checkout-7f9c5d-x2kq'), delete,
          'production-dryrun',
          cluster: 'acme-prod',
          production: true,
          dryRun: const MutationResult(
              object: {},
              warnings: [
                'policy/v1beta1 PodDisruptionBudget sudah usang; pakai policy/v1',
              ],
              dryRun: true));
      unawaited(showActionResult(
          ctx,
          delete,
          ActionFailed(
              KubeFailure(
                KubeFailureKind.other,
                'Perubahan ditolak kebijakan cluster: admission webhook '
                '"guard.acme.example.com" denied the request: pod di namespace '
                'payments hanya boleh dihapus lewat rollout.',
                hint: 'Sesuaikan perubahan dengan kebijakan itu, atau '
                    'tanyakan admin cluster.',
                status: 403,
                warnings: const ['namespace payments dibekukan sampai 26 Des'],
              ),
              dryRun: true),
          cluster: 'acme-prod',
          production: true));
      await tester.pumpAndSettle();
      await shoot(tester, 'kube-action-failed$tag-$theme');
      await close();
      unawaited(showActionResult(
          ctx,
          delete,
          ActionUncertain(
            KubeFailure(
                KubeFailureKind.unreachable,
                'Sambungan ke cluster putus. Permintaannya sudah terkirim, '
                'jadi tidak bisa dipastikan apakah perubahan sudah diterapkan.',
                hint: 'Perubahan tidak dikirim ulang.'),
            current: const {
              'metadata': {
                'name': 'checkout-7f9c5d-x2kq',
                'namespace': 'payments',
                'resourceVersion': '81234',
                'deletionTimestamp': '2026-12-24T10:02:11Z',
              },
              'status': {'phase': 'Running'},
            },
          ),
          cluster: 'staging-onprem',
          production: false));
      await tester.pumpAndSettle();
      await shoot(tester, 'kube-action-uncertain$tag-$theme');
      await close();
    });
  }

  scene('kube kosong', (tester, theme) async {
    await pumpApp(tester,
        theme: theme, overrides: _kubeOverrides(const KubeconfigLoad()));
    await openKube(tester);
    await shoot(tester, 'kube-empty-$theme');
  });

  scene('kube jendela terkecil', (tester, theme) async {
    await pumpApp(tester,
        theme: theme,
        width: 800,
        height: 520,
        overrides: _kubeOverrides(_kubeLoad),
        prefs: _kubePrefs);
    await shoot(tester, 'kube-min-ssh-$theme');
    await openKube(tester);
    await shoot(tester, 'kube-min-$theme');
  });

  // ── Tab cluster (FakeKubeApi di 127.0.0.1; tanpa ~/.kube & shell) ──────
  /// Pasang workspace dengan satu tab cluster ke [api]; tunggu baris tampil
  /// (kecuali [waitRows] false).
  Future<void> pumpCluster(
    WidgetTester tester,
    String theme,
    FakeKubeApi api, {
    String name = 'hegilab',
    String? namespace,
    Map<String, Object> prefs = const {},
    Future<Map<String, String>> Function()? environment,
    bool waitRows = true,
    double width = 1280,
    double height = 800,
    List<Override> extraOverrides = const [],
  }) async {
    final session = fakeSession(
      api,
      name: name,
      namespace: namespace,
      environment: environment,
    );
    await pumpApp(tester,
        theme: theme,
        settle: false,
        width: width,
        height: height,
        prefs: prefs,
        overrides: [
          ..._kubeOverrides(const KubeconfigLoad()),
          ...extraOverrides,
        ],
        tabs: [InitialWorkspaceTab(ClusterTab(session))]);
    if (waitRows) {
      await pumpUntil(tester, () => find.text('worker-crash').evaluate().isNotEmpty,
          reason: 'baris pod');
      await pumpUntil(tester, () => api.activeWatches > 0, reason: 'watch');
      await pumpReal(tester, 5);
    } else {
      await pumpReal(tester, 5);
    }
  }

  Future<FakeKubeApi> labApi(WidgetTester tester) async {
    late FakeKubeApi api;
    await tester.runAsync(() async => api = await FakeKubeApi.start());
    seedLab(api);
    return api;
  }

  Future<void> closeCluster(WidgetTester tester, FakeKubeApi api) async {
    await tester.pumpWidget(const SizedBox());
    await pumpUntil(tester, () => api.openConnections == 0,
        reason: 'koneksi tertutup');
    await tester.runAsync(api.close);
  }

  scene('kube cluster menyambung', (tester, theme) async {
    final api = await labApi(tester);
    final env = Completer<Map<String, String>>();
    await pumpCluster(tester, theme, api,
        environment: () => env.future, waitRows: false);
    await shoot(tester, 'kube-cluster-connecting-$theme');
    env.complete(const {});
    await closeCluster(tester, api);
  });

  scene('kube cluster pods', (tester, theme) async {
    final api = await labApi(tester);
    await pumpCluster(tester, theme, api);
    await shoot(tester, 'kube-cluster-pods-$theme');

    await tester.tap(find.byKey(const Key('kube.ns-picker')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await shoot(tester, 'kube-cluster-ns-picker-$theme');
    await tester.tap(find.text('Batal'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Watch putus → pita "mungkin usang".
    await tester.runAsync(api.dropWatches);
    await pumpUntil(tester,
        () => find.textContaining('mungkin usang').evaluate().isNotEmpty,
        reason: 'usang');
    await shoot(tester, 'kube-cluster-stale-$theme');
    await closeCluster(tester, api);
  });

  scene('kube cluster izin & galat', (tester, theme) async {
    final api = await labApi(tester);
    api.accessPolicy = (a) =>
        !(['team-a', 'team-b'].contains(a['namespace']) &&
            ['deployments', 'secrets', 'jobs'].contains(a['resource']));
    api.forbid('/api/v1/namespaces/team-b/pods');
    await pumpCluster(tester, theme, api, namespace: 'team-a', waitRows: false);
    await pumpUntil(tester, () => find.text('api-0').evaluate().isNotEmpty,
        reason: 'team-a');
    await tester.tap(find.byKey(const Key('kube.ns-picker')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const Key('kube.ns.check.team-b')));
    await tester.tap(find.byKey(const Key('kube.ns.apply')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await pumpUntil(tester,
        () => find.textContaining('tidak bisa dipantau').evaluate().isNotEmpty,
        reason: 'galat per ns');
    await pumpReal(tester, 10);
    await shoot(tester, 'kube-cluster-partial-$theme');
    await closeCluster(tester, api);
  });

  scene('kube cluster produksi', (tester, theme) async {
    final api = await labApi(tester);
    await pumpCluster(tester, theme, api,
        name: 'acme-prod',
        namespace: 'default',
        prefs: {
          _kubeKey('/tes/config', 'acme-prod'): '{"protection":"production"}',
        });
    await shoot(tester, 'kube-cluster-prod-$theme');
    await closeCluster(tester, api);
  });

  for (final min in [false, true]) {
    final size = min ? '-min' : '';
    scene('kube cluster produksi nama panjang$size', (tester, theme) async {
      final name = 'arn:aws:eks:ap-southeast-3:000000000000:cluster/'
              'acme-pembayaran-produksi-jakarta'
          .padRight(80, '1');
      final api = await labApi(tester);
      await pumpCluster(tester, theme, api,
          name: name,
          namespace: 'default',
          width: min ? 800 : 1280,
          height: min ? 520 : 800,
          prefs: {
            _kubeKey('/tes/config', name): '{"protection":"production"}',
          });
      await shoot(tester, 'kube-cluster-prod-long$size-$theme');
      await closeCluster(tester, api);
    });
  }

  scene('kube detail', (tester, theme) async {
    final api = await labApi(tester);
    seedDetail(api);
    await pumpCluster(tester, theme, api, width: 1440, height: 900);

    Future<void> tab(String id) async {
      await tester.tap(find.byKey(Key('kube.detail.tab.$id')));
      await pumpReal(tester, 12);
    }

    // Bayangan ketukan & toast selesai sebelum dipotret.
    Future<void> snap(String name) async {
      await pumpReal(tester, 15);
      await shoot(tester, 'kube-detail-$name-$theme');
    }

    await tester.tap(find.text('web-1-b'));
    await snap('pod');
    await tab('event');
    await snap('events');
    await tab('yaml');
    await snap('yaml');
    await tab('relasi');
    await tester.tap(find.byKey(const Key('kube.rel.apps/replicasets/web-1')));
    await pumpReal(tester, 12);
    await tab('relasi');
    await tester.tap(find.byKey(const Key('kube.rel.apps/deployments/web')));
    await pumpReal(tester, 12);
    await tab('relasi');
    await snap('relations');

    await tester.tap(find.byKey(const Key('kube.nav./secrets')));
    await pumpUntil(tester, () => find.text('kredensial').evaluate().isNotEmpty,
        reason: 'secret');
    await tester.tap(find.text('kredensial'));
    await tester.pump();
    await tester.tap(find.byKey(const Key('kube.secret.show.password')));
    await snap('secret');
    await tab('yaml');
    await snap('secret-yaml');
    api.emit(FakeKubeApi.secrets, fakeSecret(), event: 'DELETED');
    await pumpUntil(tester,
        () => find.textContaining('sudah dihapus').evaluate().isNotEmpty,
        reason: 'dihapus');
    await snap('deleted');
    await closeCluster(tester, api);
  });

  // Pemilik yang tidak bisa dibuka / sudah diganti objek lain bernama sama.
  scene('kube detail pemilik hilang', (tester, theme) async {
    final api = await labApi(tester);
    seedDetail(api);
    final base = pod('worker-yatim');
    Map<String, String> owner(String api, String kind, String name) => {
          'apiVersion': api,
          'kind': kind,
          'name': name,
          'uid': 'uid-lama',
        };
    api.addObjects(FakeKubeApi.pods, [
      {
        ...base,
        'metadata': {
          ...base['metadata'] as Map<String, dynamic>,
          'ownerReferences': [
            owner('apps/v1', 'ReplicaSet', 'web-1'),
            owner('workflows.example.com/v1alpha1', 'WorkflowRun',
                'laporan-bulanan'),
          ],
        },
      },
    ]);
    await pumpCluster(tester, theme, api, width: 1440, height: 900);
    await tester.tap(find.text('worker-yatim'));
    await pumpReal(tester, 12);
    await tester.tap(find.byKey(const Key('kube.detail.tab.relasi')));
    await pumpReal(tester, 20);
    await shoot(tester, 'kube-detail-owner-unknown-$theme');
    await tester.tap(find.byKey(const Key('kube.rel.apps/replicasets/web-1')));
    await pumpUntil(tester,
        () => find.textContaining('sudah diganti').evaluate().isNotEmpty,
        reason: 'pita diganti');
    await pumpReal(tester, 20);
    await shoot(tester, 'kube-detail-replaced-$theme');
    await closeCluster(tester, api);
  });

  scene('kube detail jendela terkecil', (tester, theme) async {
    final api = await labApi(tester);
    seedDetail(api);
    await pumpCluster(tester, theme, api,
        namespace: 'default', width: 800, height: 520, waitRows: false);
    await pumpUntil(tester, () => find.text('web-1-b').evaluate().isNotEmpty,
        reason: 'baris pod');
    await tester.ensureVisible(find.text('web-1-b'));
    await tester.pump();
    await tester.tap(find.text('web-1-b'));
    await pumpReal(tester, 15);
    await shoot(tester, 'kube-detail-min-$theme');
    await closeCluster(tester, api);
  });

  // Edit YAML: editor, diff, dialog dengan diff, konflik, dan Secret.
  for (final (size, w, h) in [('', 1440.0, 900.0), (' 800x520', 800.0, 520.0)]) {
    scene('kube edit yaml$size', (tester, theme) async {
      final tag = size.isEmpty ? '' : '-min';
      final api = await labApi(tester);
      api.addObjects(FakeKubeApi.deployments, [
        {
          'metadata': {
            'name': 'checkout',
            'namespace': 'default',
            'labels': {'app': 'checkout', 'tier': 'web'},
            'annotations': {
              'kubectl.kubernetes.io/last-applied-configuration': '{}',
              'deployment.kubernetes.io/revision': '7',
            },
            'managedFields': [
              {'manager': 'kubectl', 'operation': 'Update'},
            ],
          },
          'spec': {
            'replicas': 3,
            'selector': {
              'matchLabels': {'app': 'checkout'},
            },
            'template': {
              'metadata': {
                'labels': {'app': 'checkout'},
              },
              'spec': {
                'containers': [
                  {
                    'name': 'app',
                    'image': 'registry.example.com/shop/checkout:2.14.1',
                    'ports': [
                      {'containerPort': 8080, 'name': 'http'},
                    ],
                    'env': [
                      {'name': 'LOG_LEVEL', 'value': 'info'},
                    ],
                  },
                ],
              },
            },
          },
          'status': {'replicas': 3, 'readyReplicas': 3},
        },
      ]);
      api.addObjects(FakeKubeApi.secrets, [fakeSecret()]);
      late Directory dir;
      late ActionLog log;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('hegi-visual-yamledit-');
        log = ActionLog('${dir.path}/kube-actions.jsonl');
      });
      await pumpCluster(tester, theme, api,
          namespace: 'default',
          width: w,
          height: h,
          waitRows: false,
          extraOverrides: [actionLogProvider.overrideWith((ref) async => log)]);
      Future<void> until(Key key, String reason) => pumpUntil(
          tester, () => find.byKey(key).evaluate().isNotEmpty,
          reason: reason);
      await until(const Key('kube.nav.apps/deployments'), 'navigasi');
      await tester.tap(find.byKey(const Key('kube.nav.apps/deployments')));
      await pumpUntil(tester, () => find.text('checkout').evaluate().isNotEmpty,
          reason: 'deployment');
      await tester.tap(find.text('checkout'));
      await pumpReal(tester, 12);
      await tester.tap(find.byKey(const Key('kube.detail.tab.yaml')));
      await pumpReal(tester, 15);
      await shoot(tester, 'kube-yaml-tab$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.yaml.edit')));
      await pumpReal(tester, 15);
      await shoot(tester, 'kube-yaml-editor$tag-$theme');

      final field = find.byKey(const Key('kube.yaml.text'));
      String text() => tester.widget<TextField>(field).controller!.text;
      await tester.enterText(
          field,
          text()
              .replaceFirst('replicas: 3', 'replicas: 5')
              .replaceFirst('checkout:2.14.1', 'checkout:2.15.0')
              .replaceFirst('    tier: web\n', ''));
      await pumpReal(tester, 5);
      await tester.tap(find.byKey(const Key('kube.yaml.view.diff')));
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-yaml-diff$tag-$theme');

      // Langkah 1 dan 2 (hasil dry-run), keduanya dengan diff.
      await tester.tap(find.byKey(const Key('kube.yaml.save')));
      await until(const Key('kube.action.dialog'), 'dialog izin');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-yaml-step1$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(const Key('kube.action.dryRunOk'), 'dry-run');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-yaml-step2$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.action.cancel')));
      await pumpReal(tester, 10);

      // Konflik: objeknya berubah di server sebelum disimpan.
      final other =
          api.object(FakeKubeApi.deployments, 'default', 'checkout')!;
      (other['metadata']['labels'] as Map)['rilis'] = 'kanari';
      api.emit(FakeKubeApi.deployments, other);
      await tester.tap(find.byKey(const Key('kube.yaml.save')));
      await until(const Key('kube.action.dialog'), 'dialog izin 2');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(const Key('kube.action.result'), 'dry-run ditolak');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-yaml-409$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.action.resultClose')));
      await until(const Key('kube.yaml.conflict'), 'konflik');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-yaml-conflict$tag-$theme');

      // YAML tidak sah.
      await tester.tap(find.byKey(const Key('kube.yaml.view.editor')));
      await pumpReal(tester, 5);
      await tester.enterText(
          field, text().replaceFirst('replicas: 5', 'replicas: [5'));
      await pumpReal(tester, 5);
      await tester.tap(find.byKey(const Key('kube.yaml.save')));
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-yaml-invalid$tag-$theme');

      // Esc dengan perubahan: ditanya dulu, lalu dibuang.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-yaml-discard$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.yaml.discardConfirm')));
      await pumpReal(tester, 10);

      // Secret: nilai tersamar; nilai baru tampil sebagai "nilai diubah".
      // Di jendela terkecil navigasinya terlipat; cukup di ukuran biasa.
      if (tag.isNotEmpty) {
        await closeCluster(tester, api);
        await tester.runAsync(() async => deleteTemp(dir, quiet: true));
        return;
      }
      await tester.tap(find.byKey(const Key('kube.nav./secrets')));
      await pumpUntil(
          tester, () => find.text('kredensial').evaluate().isNotEmpty,
          reason: 'secret');
      await tester.tap(find.text('kredensial'));
      await pumpReal(tester, 12);
      await tester.tap(find.byKey(const Key('kube.detail.tab.yaml')));
      await pumpReal(tester, 10);
      await tester.tap(find.byKey(const Key('kube.yaml.edit')));
      await pumpReal(tester, 15);
      await shoot(tester, 'kube-yaml-secret$tag-$theme');
      await tester.enterText(
          field,
          text().replaceFirst('password: ••••••',
              'password: ${base64.encode(utf8.encode('baru-sekali'))}'));
      await pumpReal(tester, 5);
      await tester.tap(find.byKey(const Key('kube.yaml.view.diff')));
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-yaml-secret-diff$tag-$theme');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpReal(tester, 10);
      await tester.tap(find.byKey(const Key('kube.yaml.discardConfirm')));
      await pumpReal(tester, 10);

      await closeCluster(tester, api);
      await tester.runAsync(() async => deleteTemp(dir, quiet: true));
    });
  }

  // Aksi workload: tombol di panel detail, dialog scale (HPA, ke 0), dan
  // dialog rollback (revisi, diff template, konflik).
  for (final (size, w, h) in [('', 1440.0, 900.0), (' 800x520', 800.0, 520.0)]) {
    scene('kube aksi workload$size', (tester, theme) async {
      final tag = size.isEmpty ? '' : '-min';
      final api = await labApi(tester);
      Map<String, dynamic> template(String image, {String? hash}) => {
            'metadata': {
              'labels': {'app': 'checkout', 'pod-template-hash': ?hash},
            },
            'spec': {
              'containers': [
                {
                  'name': 'app',
                  'image': image,
                  'ports': [
                    {'containerPort': 8080, 'name': 'http'},
                  ],
                  'env': [
                    {'name': 'LOG_LEVEL', 'value': 'info'},
                  ],
                },
              ],
            },
          };
      Map<String, dynamic> rs(String hash, int rev, String image,
              {String? cause}) =>
          {
            'metadata': {
              'name': 'checkout-$hash',
              'namespace': 'default',
              'uid': 'rs-$hash',
              'creationTimestamp': DateTime.now()
                  .toUtc()
                  .subtract(Duration(days: 8 - rev))
                  .toIso8601String(),
              'labels': {'app': 'checkout', 'pod-template-hash': hash},
              'annotations': {
                'deployment.kubernetes.io/revision': '$rev',
                'kubernetes.io/change-cause': ?cause,
              },
              'ownerReferences': [
                {
                  'apiVersion': 'apps/v1',
                  'kind': 'Deployment',
                  'name': 'checkout',
                  'uid': 'dep-checkout',
                  'controller': true,
                },
              ],
            },
            'spec': {
              'replicas': rev == 7 ? 3 : 0,
              'template': template(image, hash: hash),
            },
          };
      api.addObjects(FakeKubeApi.deployments, [
        {
          'metadata': {
            'name': 'checkout',
            'namespace': 'default',
            'uid': 'dep-checkout',
            'labels': {'app': 'checkout'},
            'annotations': {'deployment.kubernetes.io/revision': '7'},
          },
          'spec': {
            'replicas': 3,
            'selector': {
              'matchLabels': {'app': 'checkout'},
            },
            'template': template('registry.example.com/shop/checkout:2.14.1'),
          },
          'status': {'replicas': 3, 'readyReplicas': 3},
        },
      ]);
      api.addObjects(FakeKubeApi.replicaSets, [
        rs('5d8f9', 5, 'registry.example.com/shop/checkout:2.12.0',
            cause: 'rilis 2.12'),
        rs('6b7c4', 6, 'registry.example.com/shop/checkout:2.13.3',
            cause: 'perbaikan timeout pembayaran'),
        rs('7f2a1', 7, 'registry.example.com/shop/checkout:2.14.1'),
      ]);
      api.addObjects(const KubeResourceType(
        group: 'autoscaling',
        version: 'v2',
        kind: 'HorizontalPodAutoscaler',
        plural: 'horizontalpodautoscalers',
        namespaced: true,
        verbs: ['get', 'list', 'watch'],
      ), [
        {
          'metadata': {'name': 'checkout', 'namespace': 'default'},
          'spec': {
            'scaleTargetRef': {
              'apiVersion': 'apps/v1',
              'kind': 'Deployment',
              'name': 'checkout',
            },
            'minReplicas': 2,
            'maxReplicas': 8,
          },
        },
      ]);
      late Directory dir;
      late ActionLog log;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('hegi-visual-workload-');
        log = ActionLog('${dir.path}/kube-actions.jsonl');
      });
      await pumpCluster(tester, theme, api,
          namespace: 'default',
          width: w,
          height: h,
          waitRows: false,
          extraOverrides: [actionLogProvider.overrideWith((ref) async => log)]);
      Future<void> until(Key key, String reason) => pumpUntil(
          tester, () => find.byKey(key).evaluate().isNotEmpty,
          reason: reason);
      await until(const Key('kube.nav.apps/deployments'), 'navigasi');
      await tester.tap(find.byKey(const Key('kube.nav.apps/deployments')));
      await pumpUntil(tester, () => find.text('checkout').evaluate().isNotEmpty,
          reason: 'deployment');
      await tester.tap(find.text('checkout'));
      await pumpReal(tester, 15);
      await shoot(tester, 'kube-workload-detail$tag-$theme');

      // Scale: HPA, jumlah baru, lalu ke 0 (destruktif).
      await tester.tap(find.byKey(const Key('kube.workload.scale')));
      await until(const Key('kube.scale.hpa'), 'HPA');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-scale$tag-$theme');
      final input = find.byKey(const Key('kube.scale.input'));
      await tester.enterText(input, '5');
      await pumpReal(tester, 5);
      await shoot(tester, 'kube-scale-5$tag-$theme');
      await tester.enterText(input, 'lima');
      await pumpReal(tester, 5);
      await shoot(tester, 'kube-scale-invalid$tag-$theme');
      await tester.enterText(input, '0');
      await pumpReal(tester, 5);
      await shoot(tester, 'kube-scale-zero$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.scale.submit')));
      await until(const Key('kube.action.dialog'), 'dialog izin');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-scale-step1$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.action.cancel')));
      await pumpReal(tester, 10);
      await tester.tap(find.byKey(const Key('kube.scale.cancel')));
      await pumpReal(tester, 10);

      // Rollback: daftar revisi, diff, langkah 1, lalu konflik.
      await tester.tap(find.byKey(const Key('kube.workload.rollback')));
      await until(const Key('kube.rollback.rev.5'), 'revisi');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-rollback$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.rollback.rev.6')));
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-rollback-diff$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.rollback.submit')));
      await until(const Key('kube.action.dialog'), 'dialog izin rollback');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-rollback-step1$tag-$theme');
      // Deployment berubah sebelum dry-run.
      final other =
          api.object(FakeKubeApi.deployments, 'default', 'checkout')!;
      (other['metadata']['labels'] as Map)['rilis'] = 'kanari';
      api.emit(FakeKubeApi.deployments, other);
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(const Key('kube.action.result'), 'ditolak');
      await pumpReal(tester, 10);
      await tester.tap(find.byKey(const Key('kube.action.resultClose')));
      await until(const Key('kube.rollback.conflict'), 'konflik');
      await pumpReal(tester, 15);
      await shoot(tester, 'kube-rollback-conflict$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.rollback.cancel')));
      await pumpReal(tester, 10);

      await closeCluster(tester, api);
      await tester.runAsync(() async => deleteTemp(dir, quiet: true));
    });
  }

  // CronJob: tombol Suspend dan "Jalankan sekarang" di panel detail, dialog
  // suspend (keadaan + jadwal berikutnya), dry-run Job manual, dan
  // pemberitahuan "Buka log".
  for (final (size, w, h) in [('', 1280.0, 800.0), (' 800x520', 800.0, 520.0)]) {
    scene('kube cronjob$size', (tester, theme) async {
      final tag = size.isEmpty ? '' : '-min';
      final api = await labApi(tester);
      api.addObjects(FakeKubeApi.cronJobs, [
        {
          'metadata': {
            'name': 'backup-nightly',
            'namespace': 'default',
            'uid': 'cj-backup',
            'labels': {'app': 'backup'},
          },
          'spec': {
            'schedule': '30 2 * * *',
            'timeZone': 'Asia/Jakarta',
            'concurrencyPolicy': 'Forbid',
            'jobTemplate': {
              'metadata': {
                'labels': {'app': 'backup'},
              },
              'spec': {
                'template': {
                  'spec': {
                    'restartPolicy': 'OnFailure',
                    'containers': [
                      {'name': 'dump', 'image': 'postgres:16'},
                    ],
                  },
                },
              },
            },
          },
          'status': {},
        },
      ]);
      late Directory dir;
      late ActionLog log;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('hegi-visual-cronjob-');
        log = ActionLog('${dir.path}/kube-actions.jsonl');
      });
      await pumpCluster(tester, theme, api,
          namespace: 'default',
          width: w,
          height: h,
          waitRows: false,
          extraOverrides: [actionLogProvider.overrideWith((ref) async => log)]);
      Future<void> until(Key key, String reason) => pumpUntil(
          tester, () => find.byKey(key).evaluate().isNotEmpty,
          reason: reason);
      await until(const Key('kube.nav.batch/cronjobs'), 'navigasi');
      await tester.tap(find.byKey(const Key('kube.nav.batch/cronjobs')));
      await pumpUntil(
          tester, () => find.text('backup-nightly').evaluate().isNotEmpty,
          reason: 'cronjob');
      await tester.tap(find.text('backup-nightly'));
      await pumpReal(tester, 15);
      await shoot(tester, 'kube-cronjob-detail$tag-$theme');

      await tester.tap(find.byKey(const Key('kube.cronjob.suspend')));
      await until(const Key('kube.action.dialog'), 'dialog suspend');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-cronjob-suspend$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.action.cancel')));
      await pumpReal(tester, 10);

      await tester.tap(find.byKey(const Key('kube.cronjob.run')));
      await until(const Key('kube.action.dialog'), 'dialog jalankan');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(const Key('kube.action.dryRunOk'), 'dry-run');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-cronjob-run-dryrun$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(const Key('kube.cronjob.openLogs'), 'pemberitahuan');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-cronjob-run-done$tag-$theme');

      await tester.pump(const Duration(seconds: 10));
      await closeCluster(tester, api);
      await tester.runAsync(() async => deleteTemp(dir, quiet: true));
    });
  }

  // Drain node: rencana (dievakuasi, dilewati, yang perlu dicentang), dialog
  // izin, hasil dry-run (satu pod ditahan PDB: 429 juga saat dry-run, seperti
  // di lab), kemajuan di dock, dan hasil setelah dibatalkan.
  for (final (size, w, h) in [('', 1280.0, 800.0), (' 800x520', 800.0, 520.0)]) {
    scene('kube drain$size', (tester, theme) async {
      final tag = size.isEmpty ? '' : '-min';
      final api = await labApi(tester);
      const node = 'worker-3';
      Map<String, dynamic> onNode(String name, String ns,
              {(String, String)? owner, bool emptyDir = false}) =>
          {
            'metadata': {
              'name': name,
              'namespace': ns,
              'uid': 'uid-$ns-$name',
              if (owner != null)
                'ownerReferences': [
                  {
                    'apiVersion': 'apps/v1',
                    'kind': owner.$1,
                    'name': owner.$2,
                    'uid': 'o-${owner.$2}',
                    'controller': true,
                  },
                ],
            },
            'spec': {
              'nodeName': node,
              'containers': [
                {'name': 'app', 'image': 'nginx:1.27'},
              ],
              if (emptyDir)
                'volumes': [
                  {'name': 'cache', 'emptyDir': <String, dynamic>{}},
                ],
            },
            'status': {'phase': 'Running'},
          };
      api.addObjects(FakeKubeApi.nodes, [
        {
          'metadata': {
            'name': node,
            'uid': 'node-worker-3',
            'labels': {'kubernetes.io/hostname': node},
          },
          'spec': <String, dynamic>{},
          'status': {
            'conditions': [
              {'type': 'Ready', 'status': 'True'},
            ],
          },
        },
      ]);
      api.addObjects(FakeKubeApi.pods, [
        onNode('checkout-7f2a1-x9k2p', 'shop',
            owner: ('ReplicaSet', 'checkout-7f2a1')),
        onNode('checkout-7f2a1-m4q8z', 'shop',
            owner: ('ReplicaSet', 'checkout-7f2a1')),
        onNode('postgres-0', 'shop', owner: ('StatefulSet', 'postgres')),
        onNode('cache-warmer', 'shop', emptyDir: true),
        onNode('node-agent-k2x9', 'kube-system',
            owner: ('DaemonSet', 'node-agent')),
      ]);
      api.replyTo = (m) =>
          m.uri.path.endsWith('/checkout-7f2a1-x9k2p/eviction')
              ? (
                  code: 429,
                  reason: 'TooManyRequests',
                  message: "Cannot evict pod as it would violate the pod's "
                      'disruption budget.',
                  details: {
                    'causes': [
                      {
                        'reason': 'DisruptionBudget',
                        'message': 'The disruption budget checkout-pdb needs '
                            '2 healthy pods and has 2 currently',
                      },
                    ],
                  },
                )
              : null;
      late Directory dir;
      late ActionLog log;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('hegi-visual-drain-');
        log = ActionLog('${dir.path}/kube-actions.jsonl');
      });
      await pumpCluster(tester, theme, api,
          width: w,
          height: h,
          waitRows: false,
          extraOverrides: [actionLogProvider.overrideWith((ref) async => log)]);
      Future<void> until(Finder f, String reason) =>
          pumpUntil(tester, () => f.evaluate().isNotEmpty, reason: reason);
      final nodes = find.byKey(const Key('kube.nav./nodes'));
      final anyNav = find.byWidgetPredicate((w) =>
          w.key is ValueKey<String> &&
          (w.key! as ValueKey<String>).value.startsWith('kube.nav.'));
      await until(anyNav, 'navigasi');
      // Daftar navigasi dibangun malas: Nodes baru ada setelah digulir.
      await tester.scrollUntilVisible(nodes, 120,
          scrollable: find
              .ancestor(of: anyNav.first, matching: find.byType(Scrollable))
              .first);
      await tester.tap(nodes);
      await until(find.text(node), 'baris node');
      await tester.tap(find.text(node));
      await pumpReal(tester, 15);
      await tester.ensureVisible(find.byKey(const Key('kube.node.drain')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('kube.node.drain')));
      await until(find.byKey(const Key('kube.drain.plan')), 'rencana');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-drain-plan$tag-$theme');
      for (final k in ['kube.drain.unmanaged', 'kube.drain.emptyDir']) {
        await tester.ensureVisible(find.byKey(Key(k)));
        await tester.pump();
        await tester.tap(find.byKey(Key(k)));
        await tester.pump();
      }
      await pumpReal(tester, 5);
      await shoot(tester, 'kube-drain-plan-checked$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.drain.next')));
      await until(find.byKey(const Key('kube.action.dialog')), 'izin');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-drain-approve$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(find.byKey(const Key('kube.action.dryRunOk')), 'dry-run');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-drain-dryrun$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(
          find.textContaining('Ditahan PodDisruptionBudget checkout-pdb'),
          'ditahan PDB');
      await pumpUntil(
          tester,
          () => find
              .byKey(const Key('kube.drain.pod.shop/postgres-0'))
              .evaluate()
              .isNotEmpty,
          reason: 'baris pod');
      // Pod lain sudah dievakuasi, yang ditahan PDB menunggu.
      await until(find.textContaining('Dievakuasi; pod sedang berhenti'),
          'pod dievakuasi');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-drain-progress$tag-$theme');
      await tester.tap(find.byKey(const Key('kube.drain.cancel')));
      await until(find.byKey(const Key('kube.drain.result')), 'hasil');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-drain-result$tag-$theme');

      await tester.pump(const Duration(seconds: 10));
      await closeCluster(tester, api);
      await tester.runAsync(() async => deleteTemp(dir, quiet: true));
    });
  }

  // Hapus objek: dialog langkah 1 untuk pod milik ReplicaSet, namespace, dan
  // PVC, di Hati-hati dan Produksi; lalu band "sedang dihapus" (finalizer).
  for (final (size, w, h) in [('', 1280.0, 800.0), (' 800x520', 800.0, 520.0)]) {
    for (final prod in [false, true]) {
      scene('kube hapus${prod ? ' produksi' : ''}$size', (tester, theme) async {
        final tag = '${prod ? '-prod' : ''}${size.isEmpty ? '' : '-min'}';
        final api = await labApi(tester);
        const pvType = KubeResourceType(
          group: '',
          version: 'v1',
          kind: 'PersistentVolume',
          plural: 'persistentvolumes',
          namespaced: false,
          verbs: ['delete', 'get', 'list', 'watch'],
        );
        const pvcType = KubeResourceType(
          group: '',
          version: 'v1',
          kind: 'PersistentVolumeClaim',
          plural: 'persistentvolumeclaims',
          namespaced: true,
          verbs: ['delete', 'get', 'list', 'watch'],
        );
        api.addObjects(FakeKubeApi.pods, [
          {
            ...pod('checkout-7f2a1-x9k2p'),
            'metadata': <String, dynamic>{
              ...(pod('checkout-7f2a1-x9k2p')['metadata'] as Map),
              'ownerReferences': [
                {
                  'apiVersion': 'apps/v1',
                  'kind': 'ReplicaSet',
                  'name': 'checkout-7f2a1',
                  'uid': 'rs-7f2a1',
                  'controller': true,
                },
              ],
            },
          },
        ]);
        api.addObjects(FakeKubeApi.namespaces, [namespaceObj('toko')]);
        api.addObjects(pvType, [
          {
            'metadata': {'name': 'pvc-3f9a2c1e'},
            'spec': {
              'persistentVolumeReclaimPolicy': 'Delete',
              'claimRef': {'namespace': 'default', 'name': 'data-postgres-0'},
            },
            'status': {'phase': 'Bound'},
          },
        ]);
        api.addObjects(pvcType, [
          {
            'metadata': {
              'name': 'data-postgres-0',
              'namespace': 'default',
              'finalizers': ['kubernetes.io/pvc-protection'],
            },
            'spec': {'volumeName': 'pvc-3f9a2c1e'},
            'status': {'phase': 'Bound'},
          },
        ]);
        late Directory dir;
        late ActionLog log;
        await tester.runAsync(() async {
          dir = await Directory.systemTemp.createTemp('hegi-visual-hapus-');
          log = ActionLog('${dir.path}/kube-actions.jsonl');
        });
        final name = prod ? 'acme-prod' : 'hegilab';
        await pumpCluster(tester, theme, api,
            name: name,
            width: w,
            height: h,
            waitRows: false,
            prefs: {
              _kubeKey('/tes/config', name):
                  '{"protection":"${prod ? 'production' : 'careful'}",'
                      '"protectionConfirmed":true}',
            },
            extraOverrides: [
              actionLogProvider.overrideWith((ref) async => log),
            ]);
        Future<void> until(Finder f, String reason) => pumpUntil(
            tester, () => f.evaluate().isNotEmpty,
            reason: reason);
        Future<void> nav(String key, {double delta = 120}) async {
          // Di jendela sempit panel menutupi navigasi: tutup dulu.
          final close = find.byKey(const Key('kube.detail.close'));
          if (close.evaluate().isNotEmpty) {
            await tester.tap(close);
            await pumpReal(tester, 10);
          }
          final item = find.byKey(Key('kube.nav.$key'));
          await tester.scrollUntilVisible(item, delta,
              scrollable: find
                  .ancestor(
                      of: find.byWidgetPredicate((w) =>
                          w.key is ValueKey<String> &&
                          (w.key! as ValueKey<String>)
                              .value
                              .startsWith('kube.nav.')),
                      matching: find.byType(Scrollable))
                  .first);
          await tester.tap(item);
        }

        Future<void> step1(String file) async {
          await tester.tap(find.byKey(const Key('kube.delete')));
          await until(find.byKey(const Key('kube.action.dialog')), 'dialog');
          await pumpReal(tester, 10);
          await shoot(tester, '$file$tag-$theme');
          await tester.tap(find.byKey(const Key('kube.action.cancel')));
          await pumpReal(tester, 10);
        }

        await until(find.text('checkout-7f2a1-x9k2p'), 'baris pod');
        await tester.tap(find.text('checkout-7f2a1-x9k2p'));
        await pumpReal(tester, 15);
        await shoot(tester, 'kube-delete-detail$tag-$theme');
        await step1('kube-delete-pod');

        await nav('/namespaces');
        await until(find.text('toko'), 'namespace');
        await tester.tap(find.text('toko'));
        await pumpReal(tester, 15);
        await step1('kube-delete-namespace');

        await nav('/persistentvolumeclaims', delta: -120);
        await until(find.text('data-postgres-0'), 'pvc');
        await tester.tap(find.text('data-postgres-0'));
        await pumpReal(tester, 15);
        await step1('kube-delete-pvc');

        // Finalizer pvc-protection: objeknya tetap, "sedang dihapus".
        if (!prod) {
          final pvc = api.object(pvcType, 'default', 'data-postgres-0')!;
          pvc['metadata']['deletionTimestamp'] = '2026-12-24T10:00:00Z';
          api.emit(pvcType, pvc);
          await until(find.byKey(const Key('kube.detail.deleting')), 'band');
          await pumpReal(tester, 10);
          await shoot(tester, 'kube-delete-deleting$tag-$theme');
        }

        await closeCluster(tester, api);
        await tester.runAsync(() async => deleteTemp(dir, quiet: true));
      });
    }
  }

  Future<void> openOverview(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('kube.nav.overview')));
    await pumpUntil(
        tester,
        () =>
            find.byKey(const Key('kube.overview.pods')).evaluate().isNotEmpty &&
            find.text('Memuat…').evaluate().isEmpty,
        reason: 'ringkasan');
    await pumpReal(tester, 15);
  }

  scene('kube ringkasan sehat', (tester, theme) async {
    late FakeKubeApi api;
    await tester.runAsync(() async => api = await FakeKubeApi.start());
    api.addObjects(FakeKubeApi.pods, [
      for (var i = 0; i < 12; i++) pod('web-$i'),
    ]);
    seedNodes(api, problems: false);
    await pumpCluster(tester, theme, api, waitRows: false);
    await pumpUntil(tester, () => find.text('web-1').evaluate().isNotEmpty,
        reason: 'baris pod');
    await openOverview(tester);
    await shoot(tester, 'kube-overview-healthy-$theme');
    await closeCluster(tester, api);
  });

  scene('kube ringkasan bermasalah', (tester, theme) async {
    final api = await labApi(tester);
    seedNodes(api);
    seedWarnings(api);
    api.emit(FakeKubeApi.nodes, node('node-2', pressure: 'DiskPressure'));
    await pumpCluster(tester, theme, api, height: 900);
    await openOverview(tester);
    await shoot(tester, 'kube-overview-problems-$theme');
    await tester.tap(
        find.byKey(const Key('kube.overview.pod.default/worker-crash')));
    await pumpReal(tester, 20);
    await shoot(tester, 'kube-overview-detail-$theme');
    await closeCluster(tester, api);
  });

  scene('kube ringkasan akses terbatas', (tester, theme) async {
    final api = await labApi(tester);
    seedNodes(api, metrics: false);
    api
      ..forbid('/api/v1/nodes')
      ..forbid('/api/v1/namespaces/default/events')
      ..accessPolicy =
          (a) => a['namespace'] == 'default' && a['resource'] != 'nodes';
    await pumpCluster(tester, theme, api, namespace: 'default');
    await openOverview(tester);
    await shoot(tester, 'kube-overview-limited-$theme');
    await closeCluster(tester, api);
  });

  // Lebih banyak node daripada batas baca: tidak ada klaim "semua siap".
  scene('kube ringkasan sebagian', (tester, theme) async {
    final api = await labApi(tester);
    const n = kOverviewNodeScan + 100;
    api.addObjects(
        FakeKubeApi.nodes, [for (var i = 0; i < n; i++) node('node-$i')]);
    api.addObjects(nodeMetricsType, [
      for (var i = 0; i < n; i++) nodeMetrics('node-$i', '900m', '3Gi'),
    ]);
    await pumpCluster(tester, theme, api, height: 900);
    await openOverview(tester);
    await shoot(tester, 'kube-overview-partial-$theme');
    await closeCluster(tester, api);
  });

  scene('kube ringkasan jendela terkecil', (tester, theme) async {
    final api = await labApi(tester);
    seedNodes(api);
    seedWarnings(api);
    await pumpCluster(tester, theme, api, width: 800, height: 520);
    await openOverview(tester);
    await shoot(tester, 'kube-overview-min-$theme');
    await closeCluster(tester, api);
  });

  scene('kube cluster jendela terkecil', (tester, theme) async {
    final api = await labApi(tester);
    await pumpCluster(tester, theme, api,
        name: 'acme-prod', width: 800, height: 520);
    await shoot(tester, 'kube-cluster-min-$theme');
    await closeCluster(tester, api);
  });

  // ── Dock log ───────────────────────────────────────────────────────────
  /// Deployment `web` dengan tiga pod yang menulis log, plus [extra] pod.
  FakePodLogs seedLogs(FakeKubeApi api, {int extra = 0}) {
    seedDetail(api);
    final logs = FakePodLogs(api)
      ..clock =
          DateTime.now()
                  .subtract(const Duration(minutes: 2))
                  .microsecondsSinceEpoch *
              1000;
    void put(String name, String uid, {Map<String, Map<String, dynamic>> states = const {}}) =>
        api.emit(
          FakeKubeApi.pods,
          fakePod(logs, name,
              uid: uid,
              ns: 'default',
              owner: 'rs-1',
              labels: const {'app': 'web'},
              containers: const ['app', 'proxy'],
              states: states),
        );
    const pods = ['web-1-a', 'web-1-b', 'web-layanan-pembayaran-7d9f8b6c5-x2x4z'];
    const lines = [
      'INFO  permintaan selesai method=GET path=/api/pesanan status=200 ms=12',
      'INFO  permintaan selesai method=POST path=/api/keranjang status=201 ms=48',
      'WARN  antrean hampir penuh kedalaman=870 batas=1000',
      '{"level":"error","pesan":"gagal menghubungi gudang","percobaan":3,"rincian":"waktu tunggu 5 detik habis saat membaca balasan; permintaan akan diulang dengan jeda yang makin panjang sampai lima kali","layanan":"pembayaran"}',
      'DEBUG tembolok kena kunci=produk:1042',
    ];
    for (var i = 0; i < 90; i++) {
      logs.clock += 731000000;
      logs.write(pods[i % 3], lines[i % lines.length],
          container: i % 7 == 3 ? 'proxy' : 'app');
    }
    put(pods[0], 'pod-a');
    put(pods[1], 'pod-b', states: {
      'proxy': {
        'waiting': {'reason': 'ImagePullBackOff'},
      },
    });
    put(pods[2], 'pod-c');
    for (var i = 0; i < extra; i++) {
      logs.write('web-1-tambahan-$i', lines[i % lines.length]);
      put('web-1-tambahan-$i', 'pod-x$i');
    }
    return logs;
  }

  Future<void> openWebLog(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('kube.nav.apps/deployments')));
    final cell = find.descendant(
        of: find.byKey(const Key('kube.table')), matching: find.text('web'));
    await pumpUntil(tester, () => cell.evaluate().isNotEmpty,
        reason: 'deployment web');
    await tester.tap(cell);
    await pumpReal(tester, 8);
    await tester.tap(find.byKey(const Key('kube.detail.log')));
    await pumpUntil(tester,
        () => find.textContaining('tembolok').evaluate().isNotEmpty,
        reason: 'baris log');
    await pumpReal(tester, 20);
  }

  Future<void> tapLog(WidgetTester tester, String id) async {
    await tester.tap(find.byKey(Key('kube.log.$id')));
    await pumpReal(tester, 25);
  }

  scene('kube log', (tester, theme) async {
    final api = await labApi(tester);
    seedLogs(api);
    await pumpCluster(tester, theme, api, width: 1440, height: 900);
    await openWebLog(tester);
    await shoot(tester, 'kube-log-$theme');
    await tapLog(tester, 'time');
    await tapLog(tester, 'sources');
    await tester.tap(find.textContaining('antrean hampir penuh').last);
    await pumpReal(tester, 15);
    await shoot(tester, 'kube-log-sources-$theme');
    await tapLog(tester, 'wrap');
    await tapLog(tester, 'regex');
    await tester.enterText(find.byKey(const Key('kube.log.filter')), '(error');
    await tester.tap(find.byKey(const Key('kube.dock.maximize')));
    await pumpReal(tester, 15);
    await shoot(tester, 'kube-log-max-$theme');
    await closeCluster(tester, api);
  });

  scene('kube log banyak sumber', (tester, theme) async {
    final api = await labApi(tester);
    seedLogs(api, extra: 40);
    await pumpCluster(tester, theme, api, waitRows: false);
    await pumpUntil(tester, () => find.text('web-1-a').evaluate().isNotEmpty,
        reason: 'baris pod');
    await openWebLog(tester);
    await tapLog(tester, 'sources');
    await tapLog(tester, 'pause');
    await shoot(tester, 'kube-log-many-$theme');
    await closeCluster(tester, api);
  });

  scene('kube log tanpa izin', (tester, theme) async {
    final api = await labApi(tester);
    seedLogs(api);
    api.accessPolicy = (a) => a['subresource'] != 'log';
    await pumpCluster(tester, theme, api);
    await tester.tap(find.text('web-1-a'));
    await pumpReal(tester, 20);
    await shoot(tester, 'kube-log-denied-$theme');
    await closeCluster(tester, api);
  });

  scene('kube log jendela terkecil', (tester, theme) async {
    final api = await labApi(tester);
    seedLogs(api);
    await pumpCluster(tester, theme, api,
        namespace: 'default', width: 800, height: 520, waitRows: false);
    await pumpUntil(tester, () => find.text('web-1-b').evaluate().isNotEmpty,
        reason: 'baris pod');
    await openWebLog(tester);
    await shoot(tester, 'kube-log-min-$theme');
    await tapLog(tester, 'sources');
    await shoot(tester, 'kube-log-min-sources-$theme');
    await tapLog(tester, 'sources');
    await tester.tap(find.byKey(const Key('kube.dock.maximize')));
    await tapLog(tester, 'previous');
    await shoot(tester, 'kube-log-min-max-$theme');
    await closeCluster(tester, api);
  });

  Future<void> searchLog(WidgetTester tester, String text) async {
    await tapLog(tester, 'search');
    await tester.enterText(find.byKey(const Key('kube.log.search.field')), text);
    await pumpReal(tester, 5);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpReal(tester, 10);
  }

  scene('kube log cari', (tester, theme) async {
    final api = await labApi(tester);
    seedLogs(api);
    await pumpCluster(tester, theme, api, width: 1440, height: 900);
    await openWebLog(tester);
    await searchLog(tester, 'permintaan');
    await shoot(tester, 'kube-log-search-$theme');
    await closeCluster(tester, api);
  });

  scene('kube log cari jendela terkecil', (tester, theme) async {
    final api = await labApi(tester);
    seedLogs(api);
    await pumpCluster(tester, theme, api,
        namespace: 'default', width: 800, height: 520, waitRows: false);
    await pumpUntil(tester, () => find.text('web-1-b').evaluate().isNotEmpty,
        reason: 'baris pod');
    await openWebLog(tester);
    await searchLog(tester, 'lima kali');
    await shoot(tester, 'kube-log-search-min-$theme');
    await closeCluster(tester, api);
  });

  // ── Palet, mode hanya-baca global, pengaturan ──────────────────────────
  // ── Shell container ────────────────────────────────────────────────────
  /// Pod `web-1-a` dengan container `app` dan `proxy`; shell-nya menampilkan
  /// contoh keluaran.
  Future<FakeKubeApi> shellApi(WidgetTester tester, {bool shell = true}) async {
    final api = await labApi(tester);
    seedLogs(api);
    api.onChannel = (c) {
      if (!shell) {
        c.send(
          3,
          utf8.encode(
            '{"status":"Failure","reason":"InternalError","message":"exec: '
            '\\"/bin/sh\\": stat /bin/sh: no such file or directory"}',
          ),
        );
        unawaited(c.close());
        return;
      }
      c.send(
        1,
        utf8.encode(
          '\x1b[1;32mroot@web-1-a\x1b[0m:\x1b[1;34m/srv/app\x1b[0m# ls -l\r\n'
          'total 24\r\n'
          'drwxr-xr-x 2 root root 4096 Nov 30 08:12 \x1b[1;34mkonfigurasi\x1b[0m\r\n'
          '-rwxr-xr-x 1 root root 9216 Nov 30 08:12 \x1b[1;32mlayanan\x1b[0m\r\n'
          '-rw-r--r-- 1 root root  812 Nov 30 08:12 README\r\n'
          '\x1b[1;32mroot@web-1-a\x1b[0m:\x1b[1;34m/srv/app\x1b[0m# ps\r\n'
          '  PID TTY          TIME CMD\r\n'
          '    1 ?        00:04:11 layanan\r\n'
          '   88 pts/0    00:00:00 bash\r\n'
          '\x1b[1;32mroot@web-1-a\x1b[0m:\x1b[1;34m/srv/app\x1b[0m# ',
        ),
      );
    };
    return api;
  }

  Future<void> pumpShell(
    WidgetTester tester,
    String theme,
    FakeKubeApi api, {
    bool prod = false,
    bool min = false,
  }) async {
    final name = prod ? 'acme-prod' : 'dev-cluster';
    await pumpCluster(
      tester,
      theme,
      api,
      name: name,
      namespace: 'default',
      width: min ? 800 : 1280,
      height: min ? 520 : 800,
      waitRows: false,
      prefs: {
        _kubeKey('/tes/config', name):
            '{"protection":"${prod ? 'production' : 'careful'}"}',
      },
    );
    await pumpUntil(tester, () => find.text('web-1-a').evaluate().isNotEmpty,
        reason: 'baris pod');
    await tester.tap(find.text('web-1-a'));
    await pumpReal(tester, 10);
    await tester.tap(find.byKey(const Key('kube.detail.shell')));
    final app = find.byKey(const Key('kube.container.app'));
    await pumpUntil(tester, () => app.evaluate().isNotEmpty, reason: 'pemilih');
    await pumpReal(tester, 20);
  }

  Future<void> enterShell(WidgetTester tester, {bool prod = false}) async {
    await tester.tap(find.byKey(const Key('kube.container.app')));
    if (prod) {
      final ok = find.byKey(const Key('kube.access.confirm'));
      await pumpUntil(tester, () => ok.evaluate().isNotEmpty, reason: 'dialog');
      await pumpReal(tester, 20);
      await tester.tap(ok);
    }
    await pumpUntil(
        tester, () => find.byType(ShellView).evaluate().isNotEmpty,
        reason: 'shell');
    await pumpReal(tester, 25);
  }

  for (final min in [false, true]) {
    final size = min ? '-min' : '';
    scene('kube shell${min ? ' jendela terkecil' : ''}', (tester, theme) async {
      final api = await shellApi(tester);
      await pumpShell(tester, theme, api, min: min);
      await shoot(tester, 'kube-shell-picker$size-$theme');
      await enterShell(tester);
      await shoot(tester, 'kube-shell$size-$theme');
      await tester.tap(find.byTooltip('Tutup Shell web-1-a · app'));
      await pumpReal(tester, 20);
      await shoot(tester, 'kube-shell-close$size-$theme');
      await tester.tap(find.text('Batal'));
      await pumpReal(tester, 20);
      api.channels.single
        ..send(1, utf8.encode('exit\r\n'))
        ..send(3, utf8.encode('{"status":"Success"}'));
      unawaited(api.channels.single.close());
      await pumpReal(tester, 20);
      await shoot(tester, 'kube-shell-ended$size-$theme');
      await closeCluster(tester, api);
    });

    scene('kube shell produksi${min ? ' jendela terkecil' : ''}',
        (tester, theme) async {
      final api = await shellApi(tester);
      await pumpShell(tester, theme, api, prod: true, min: min);
      await tester.tap(find.byKey(const Key('kube.container.app')));
      await pumpReal(tester, 25);
      await shoot(tester, 'kube-shell-confirm$size-$theme');
      await tester.tap(find.byKey(const Key('kube.access.confirm')));
      await pumpReal(tester, 40);
      await shoot(tester, 'kube-shell-prod$size-$theme');
      await tester.runAsync(() => ProviderScope.containerOf(
              tester.element(find.byType(WorkspaceScreen)))
          .read(globalReadOnlyProvider.notifier)
          .set(true));
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-shell-locked$size-$theme');
      api.channels.single.destroy();
      await pumpReal(tester, 20);
      await shoot(tester, 'kube-shell-lost$size-$theme');
      await closeCluster(tester, api);
    });

    scene('kube shell tidak ada${min ? ' jendela terkecil' : ''}',
        (tester, theme) async {
      final api = await shellApi(tester, shell: false);
      api.stallUpgrades = true;
      await pumpShell(tester, theme, api, min: min);
      await enterShell(tester);
      await shoot(tester, 'kube-shell-connecting$size-$theme');
      await closeCluster(tester, api);
      final again = await shellApi(tester, shell: false);
      await pumpShell(tester, theme, again, min: min);
      await enterShell(tester);
      await shoot(tester, 'kube-shell-none$size-$theme');
      await closeCluster(tester, again);
    });
  }

  // Container debug ephemeral: tawaran saat image tidak punya shell, dialog
  // image dan sasaran, lalu shell debug di dock bertanda DEBUG.
  for (final min in [false, true]) {
    final size = min ? '-min' : '';
    scene('kube debug${min ? ' jendela terkecil' : ''}', (tester, theme) async {
      final api = await shellApi(tester, shell: false);
      api.onChannel = (c) {
        if (c.uri.path.endsWith('/attach')) {
          c.send(1, utf8.encode('/ # ps\r\nPID   USER     TIME  COMMAND\r\n'
              '    1 root      4:11 /layanan\r\n'
              '   23 root      0:00 sh\r\n/ # '));
          return;
        }
        c.send(
          3,
          utf8.encode(
            '{"status":"Failure","reason":"InternalError","message":"exec: '
            '\\"/bin/sh\\": stat /bin/sh: no such file or directory"}',
          ),
        );
        unawaited(c.close());
      };
      late Directory dir;
      late ActionLog log;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('hegi-visual-debug-');
        log = ActionLog('${dir.path}/kube-actions.jsonl');
      });
      await pumpCluster(
        tester,
        theme,
        api,
        name: 'dev-cluster',
        namespace: 'default',
        width: min ? 800 : 1280,
        height: min ? 520 : 800,
        waitRows: false,
        prefs: {
          _kubeKey('/tes/config', 'dev-cluster'): '{"protection":"careful"}',
        },
        extraOverrides: [actionLogProvider.overrideWith((ref) async => log)],
      );
      Future<void> until(Key key, String reason) => pumpUntil(
          tester, () => find.byKey(key).evaluate().isNotEmpty,
          reason: reason);
      await pumpUntil(tester, () => find.text('web-1-a').evaluate().isNotEmpty,
          reason: 'baris pod');
      await tester.tap(find.text('web-1-a'));
      await pumpReal(tester, 10);
      await tester.tap(find.byKey(const Key('kube.detail.shell')));
      await until(const Key('kube.container.app'), 'pemilih');
      await enterShell(tester);
      await until(const Key('kube.shell.debug'), 'tawaran debug');
      await pumpReal(tester, 20);
      await shoot(tester, 'kube-debug-offer$size-$theme');

      await tester.tap(find.byKey(const Key('kube.shell.debug')));
      await until(const Key('kube.debug.dialog'), 'dialog debug');
      await pumpReal(tester, 15);
      await shoot(tester, 'kube-debug-dialog$size-$theme');
      await tester.tap(find.byKey(const Key('kube.debug.submit')));
      await until(const Key('kube.action.dialog'), 'langkah 1');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-debug-confirm$size-$theme');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(const Key('kube.action.dryRunOk'), 'dry-run');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(const Key('kube.shell.debugTag'), 'shell debug');
      await pumpReal(tester, 25);
      await shoot(tester, 'kube-debug-shell$size-$theme');
      await tester.pump(const Duration(seconds: 10));
      await closeCluster(tester, api);
      await tester.runAsync(() async => deleteTemp(dir, quiet: true));
    });
  }

  // ── Port-forward ───────────────────────────────────────────────────────
  Map<String, dynamic> forwardPod(String name, String uid) => {
        ...pod(name),
        'metadata': {
          'name': name,
          'namespace': 'default',
          'uid': uid,
          'labels': {'app': 'toko'},
        },
        'spec': {
          'containers': [
            {
              'name': 'app',
              'image': 'contoh/toko:2.4',
              'ports': [
                {'name': 'http', 'containerPort': 18080},
                {'name': 'https', 'containerPort': 18443},
                {'name': 'metrics', 'containerPort': 19090},
                {'name': 'dns', 'containerPort': 53, 'protocol': 'UDP'},
              ],
            },
          ],
        },
        'status': {
          ...pod(name)['status'] as Map<String, dynamic>,
          'conditions': [
            {'type': 'Ready', 'status': 'True'},
          ],
        },
      };

  Future<(FakeKubeApi, ClusterTab)> pumpForwards(
    WidgetTester tester,
    String theme, {
    bool prod = false,
    bool min = false,
    List<InitialWorkspaceTab> before = const [],
    List<InitialWorkspaceTab> after = const [],
  }) async {
    final api = await labApi(tester);
    api.onChannel = (c) => c
      ..send(0, [0, 0])
      ..send(1, [0, 0]);
    api
      ..emit(FakeKubeApi.pods, forwardPod('toko-7d9f8c6b5-x2k4q', 'p1'))
      ..emit(FakeKubeApi.pods,
          forwardPod('layanan-pembayaran-internal-canary-6f7b9d5c44-zq8wn', 'p2'))
      ..emit(FakeKubeApi.services, {
        'metadata': {'name': 'toko', 'namespace': 'default', 'uid': 's1'},
        'spec': {
          'selector': {'app': 'toko'},
          'ports': [
            {'name': 'https', 'port': 18444, 'targetPort': 'https'},
          ],
        },
      });
    final name = prod ? 'acme-prod' : 'dev-cluster';
    final tab = ClusterTab(fakeSession(api, name: name, namespace: 'default'));
    await pumpApp(tester,
        theme: theme,
        settle: false,
        width: min ? 800 : 1280,
        height: min ? 520 : 800,
        overrides: _kubeOverrides(const KubeconfigLoad()),
        prefs: {
          _kubeKey('/tes/config', name):
              '{"protection":"${prod ? 'production' : 'careful'}",'
                  '"protectionConfirmed":true}',
        },
        tabs: [...before, InitialWorkspaceTab(tab), ...after]);
    if (before.isNotEmpty) {
      await tester.tap(find.text(name).first);
      await settleBriefly(tester);
    }
    await pumpUntil(tester,
        () => find.text('toko-7d9f8c6b5-x2k4q').evaluate().isNotEmpty,
        reason: 'baris pod');
    await tester.tap(find.text('toko-7d9f8c6b5-x2k4q'));
    await pumpReal(tester, 10);
    return (api, tab);
  }

  Finder fwd(String key) => find.byKey(Key('kube.forward.$key'));

  // ── Terminal kubectl ───────────────────────────────────────────────────
  for (final (size, width, height) in [
    ('', 1280.0, 800.0),
    ('-min', 800.0, 520.0),
  ]) {
    for (final prod in [false, true]) {
      scene('kube terminal kubectl${prod ? ' produksi' : ''}$size',
          (tester, theme) async {
        final lab = KubectlLab();
        addTearDown(lab.delete);
        final name = prod ? 'acme-prod' : 'dev-cluster';
        final base = 'kube-kubectl${prod ? '-prod' : ''}$size';
        final api = await labApi(tester);
        late ClusterTab tab;
        await tester.runAsync(() async => tab = ClusterTab(
            await lab.sessionFor(api, name: name, namespace: 'team-a')));
        Future<void> snap(String what) async {
          await pumpReal(tester, 25);
          await shoot(tester, '$base-$what-$theme');
        }

        // Juga di dock terendah: pita tidak boleh menutupi terminalnya.
        Future<void> snapLow(String what) async {
          await snap(what);
          final before = tab.dock.height;
          tab.dock.height = 160;
          await snap('$what-low');
          tab.dock.height = before;
        }

        await pumpApp(tester,
            theme: theme,
            settle: false,
            width: width,
            height: height,
            prefs: {
              _kubeKey('${lab.root.path}/config', name):
                  '{"protection":"${prod ? 'production' : 'careful'}"}',
            },
            overrides: [
              ..._kubeOverrides(const KubeconfigLoad()),
              kubectlHostProvider.overrideWithValue(lab.host),
            ],
            tabs: [InitialWorkspaceTab(tab)]);
        final button = find.byKey(const Key('kube.kubectl'));
        await pumpUntil(tester, () => button.evaluate().isNotEmpty);
        await snap('button');
        if (!prod) {
          await tester.tap(find.text('Ringkasan'));
          await snap('overview');
        }
        await tester.tap(button);
        if (prod) {
          await snap('confirm');
          await tester.tap(find.byKey(const Key('kube.access.confirm')));
        }
        await pumpUntil(tester, () => lab.ptys.isNotEmpty, reason: 'shell');
        await snap('starting');
        final item = tab.dock.active! as KubectlTerminalItem;
        lab.ptys.first.prompt('~ % ');
        await snap('guaranteed');
        await tester.tap(find.byKey(const Key('kube.kubectl.info')));
        await snap('info');
        await tester.tap(find.text('Tutup').last);
        await pumpReal(tester, 20);
        item.shell!.terminal.textInput('kubectl get pods --watch\r');
        lab.ptys.first.out('kubectl get pods --watch\r\n'
            'NAME    READY   STATUS    RESTARTS   AGE\r\n'
            'api-0   1/1     Running   0          3h\r\n');
        await snap('running');
        for (var i = 0; i < 2; i++) {
          item.shell!.terminal.paste('contoh: nilai\n' * 60);
        }
        await snap('paste');
        await tester.tap(find.text('Batal').last);
        await pumpReal(tester, 20);
        final readOnly = ProviderScope.containerOf(
                tester.element(find.byType(WorkspaceScreen)))
            .read(globalReadOnlyProvider.notifier);
        await tester.runAsync(() => readOnly.set(true));
        await snapLow('locked');
        if (!prod) {
          await pressChord(tester, LogicalKeyboardKey.keyK);
          await pumpReal(tester, 20);
          await tester.enterText(
              find.byKey(const Key('palette.search')), 'terminal');
          await snap('palette');
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await pumpReal(tester, 20);
        }
        await tester.runAsync(() => readOnly.set(false));
        lab.ptys.first
          ..out('\r\n')
          ..report('changed')
          ..out('~ % ');
        await snapLow('changed');
        await tester.runAsync(() => readOnly.set(true));
        await snapLow('locked-changed');
        await tester.runAsync(() => readOnly.set(false));
        await pumpReal(tester, 3);
        lab.kubectl.deleteSync();
        lab.beforePty = () => throw StateError('contoh');
        await tester.tap(find.byKey(const Key('kube.kubectl.new')));
        if (prod) {
          await pumpReal(tester, 25);
          await tester.tap(find.byKey(const Key('kube.access.confirm')));
        }
        await pumpUntil(
            tester, () => find.text('Buka lagi').evaluate().isNotEmpty,
            reason: 'gagal');
        await snapLow('failed');
        lab.beforePty = null;
        await tester.tap(find.byKey(const Key('kube.kubectl.new')));
        if (prod) {
          await pumpReal(tester, 25);
          await tester.tap(find.byKey(const Key('kube.access.confirm')));
        }
        await pumpUntil(tester, () => lab.ptys.length == 2, reason: 'shell 2');
        lab.ptys.last.prompt('~ % ');
        await snapLow('missing');
        await tester.runAsync(() => readOnly.set(true));
        await snapLow('locked-missing');
        await tester.runAsync(() => readOnly.set(false));
        // Server lain di kubeconfig: terminal lama tidak berlaku lagi.
        await tester.runAsync(() async {
          lab.writeConfig({
            name: api.url.replace(host: 'localhost'),
          }, namespace: 'team-a');
          unawaited(tab.session.connectTo(await lab.context(name)));
        });
        await snapLow('stale');
        await tester.pumpWidget(const SizedBox());
        await pumpUntil(
            tester,
            () =>
                !KubectlTerminalItem.anyLive(tab.session) &&
                api.openConnections == 0,
            reason: 'tertutup');
        await tester.runAsync(api.close);
        lab.dispose();
      });
    }
  }

  Future<void> forwardDialog(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('kube.detail.forward')));
    await pumpUntil(tester, () => fwd('dialog').evaluate().isNotEmpty,
        reason: 'dialog');
    await pumpReal(tester, 20);
  }

  /// Buka langsung lewat mesinnya, tanpa dialog.
  Future<KubeForward> addForward(
    WidgetTester tester,
    ClusterTab tab,
    KubeResourceType type,
    String name,
    int port,
  ) async {
    late KubeForward f;
    await tester.runAsync(() async {
      final t = await tab.forwards.resolve(type, {
        'metadata': {'name': name, 'namespace': 'default'},
      }, ForwardPort(port));
      final grant = await tab.access.request(KubeAction.portForward,
          target: t.grantTarget, confirm: (_) async => const Clicked());
      f = await tab.forwards.open(t, grant: grant!);
    });
    return f;
  }

  Future<Socket> dialForward(WidgetTester tester, KubeForward f) async {
    late Socket s;
    await tester.runAsync(
        () async => s = await Socket.connect('127.0.0.1', f.localPort));
    s.done.ignore();
    s.listen((_) {}, onError: (_) {});
    await pumpReal(tester, 25);
    return s;
  }

  /// Satu dibuka lewat dialog; sisanya: bergalat, berjalan, dan berhenti.
  Future<List<Socket>> fillForwards(
      WidgetTester tester, FakeKubeApi api, ClusterTab tab) async {
    final panjang = await addForward(tester, tab, FakeKubeApi.pods,
        'layanan-pembayaran-internal-canary-6f7b9d5c44-zq8wn', 18080);
    final toko =
        await addForward(tester, tab, FakeKubeApi.services, 'toko', 18444);
    final sockets = [
      await dialForward(tester, toko),
      await dialForward(tester, toko),
    ];
    sockets.add(await dialForward(tester, tab.forwards.forwards.first));
    api.channels.last.send(
        1,
        utf8.encode('an error occurred forwarding 18080 -> 18080: failed to '
            'connect to localhost:18080 inside namespace: read: connection '
            'reset by peer'));
    api.emit(FakeKubeApi.pods,
        forwardPod('layanan-pembayaran-internal-canary-6f7b9d5c44-zq8wn', 'p3'));
    sockets.add(await dialForward(tester, panjang));
    await pumpReal(tester, 30);
    await tester.pump(const Duration(seconds: 2));
    await pumpReal(tester, 10);
    return sockets;
  }

  for (final min in [false, true]) {
    final size = min ? '-min' : '';
    final label = min ? ' jendela terkecil' : '';
    scene('kube port-forward$label', (tester, theme) async {
      final (api, tab) = await pumpForwards(tester, theme, min: min);
      await forwardDialog(tester);
      await shoot(tester, 'kube-forward-dialog$size-$theme');
      late ServerSocket busy;
      await tester
          .runAsync(() async => busy = await ServerSocket.bind('127.0.0.1', 0));
      await tester.enterText(fwd('local'), '${busy.port}');
      await tester.tap(fwd('submit'));
      await pumpUntil(tester, () => fwd('error.local').evaluate().isNotEmpty,
          reason: 'galat');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-forward-error$size-$theme');
      await tester.enterText(fwd('local'), '');
      await tester.tap(fwd('submit'));
      await pumpUntil(tester, () => fwd('list').evaluate().isNotEmpty,
          reason: 'daftar');
      await pumpReal(tester, 20);
      final sockets = await fillForwards(tester, api, tab);
      await shoot(tester, 'kube-forward-list$size-$theme');
      // Yang berikutnya berhenti selagi tab dock lain yang dilihat.
      await tester.tap(find.byKey(const Key('kube.detail.log')));
      await pumpReal(tester, 20);
      api.emit(FakeKubeApi.pods, forwardPod('toko-7d9f8c6b5-x2k4q', 'p9'));
      sockets.add(await dialForward(tester, tab.forwards.forwards.first));
      await pumpUntil(
          tester,
          () => tab.forwards.forwards.first.state == ForwardState.stopped,
          reason: 'berhenti');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-forward-unseen$size-$theme');
      tab.dock.active = tab.dock.items.first;
      await pumpReal(tester, 10);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      tab.dock.maximized = true;
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-forward-max$size-$theme');
      tab.dock.maximized = false;
      await tester.pump();
      for (final s in sockets) {
        s.destroy();
      }
      await tester.tap(find.byTooltip(RegExp('^Tutup Port-forward')));
      await pumpReal(tester, 20);
      await shoot(tester, 'kube-forward-close$size-$theme');
      await tester.tap(find.text('Batal'));
      await pumpReal(tester, 20);
      for (final f in tab.forwards.forwards) {
        unawaited(tab.forwards.stop(f));
      }
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-forward-empty$size-$theme');
      await tester.runAsync(busy.close);
      await closeCluster(tester, api);
    });

    scene('kube port-forward produksi$label', (tester, theme) async {
      final (api, tab) =
          await pumpForwards(tester, theme, prod: true, min: min);
      await forwardDialog(tester);
      await tester.tap(fwd('submit'));
      final ok = find.byKey(const Key('kube.access.confirm'));
      await pumpUntil(tester, () => ok.evaluate().isNotEmpty, reason: 'tanya');
      await pumpReal(tester, 20);
      await shoot(tester, 'kube-forward-confirm$size-$theme');
      await tester.tap(ok);
      await pumpUntil(tester, () => fwd('list').evaluate().isNotEmpty,
          reason: 'daftar');
      await pumpReal(tester, 20);
      final sockets = await fillForwards(tester, api, tab);
      // Server mati: yang masih terbuka menunggu cluster.
      for (final s in sockets) {
        s.destroy();
      }
      // Ditutup sambil memompa: sisa tulisan watch menunggu zona waktu palsu.
      var down = false;
      unawaited(api.close().whenComplete(() => down = true));
      await pumpUntil(tester, () => down, reason: 'server mati');
      unawaited(tab.session.reconnect());
      await pumpUntil(
          tester,
          () => tab.forwards.forwards
              .any((f) => f.state == ForwardState.offline),
          reason: 'offline');
      await pumpReal(tester, 20);
      await shoot(tester, 'kube-forward-offline$size-$theme');
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 70));
    });

    scene('kube port-forward bilah tab$label', (tester, theme) async {
      final (api, tab) = await pumpForwards(tester, theme,
          min: min,
          before: demoTabs().take(1).toList(),
          after: demoTabs().skip(1).toList());
      for (final port in [18080, 18443]) {
        await addForward(
            tester, tab, FakeKubeApi.pods, 'toko-7d9f8c6b5-x2k4q', port);
      }
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-forward-tab$size-$theme');
      await tester.tap(find.text('web-01').last);
      await pumpReal(tester, 10);
      for (var i = 0; i < 10; i++) {
        await addForward(
            tester, tab, FakeKubeApi.pods, 'toko-7d9f8c6b5-x2k4q', 18080);
      }
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-forward-tab-other$size-$theme');
      await closeCluster(tester, api);
    });
  }

  // ── Cadangan lewat kubectl ─────────────────────────────────────────────
  for (final min in [false, true]) {
    final size = min ? '-min' : '';
    final label = min ? ' jendela terkecil' : '';

    /// Pod `web-1-a` di server yang menolak WebSocket, dengan kubectl palsu.
    Future<(KubectlLab, FakeKubeApi, ClusterTab)> pumpOld(
      WidgetTester tester,
      String theme, {
      bool prod = false,
    }) async {
      final lab = KubectlLab()..installFake();
      addTearDown(lab.delete);
      const base = '/api/v1/namespaces/default/pods/web-1-a';
      late FakeKubeApi api;
      late ClusterTab tab;
      await tester.runAsync(() async {
        api = await FakeKubeApi.start();
        api
          ..emit(FakeKubeApi.pods, forwardPod('web-1-a', 'uid-1'))
          ..override('$base/exec', '', status: 426)
          ..override('$base/portforward', '', status: 426);
        tab = ClusterTab(await lab.sessionFor(api, namespace: 'default'));
      });
      await pumpApp(tester,
          theme: theme,
          settle: false,
          width: min ? 800 : 1280,
          height: min ? 520 : 800,
          overrides: [
            ..._kubeOverrides(const KubeconfigLoad()),
            kubectlHostProvider.overrideWithValue(lab.fakeHost),
          ],
          prefs: {
            'kube.cluster.${Uri.encodeComponent(tab.session.context.key)}':
                '{"protection":"${prod ? 'production' : 'careful'}"}',
          },
          tabs: [InitialWorkspaceTab(tab)]);
      await pumpUntil(tester, () => find.text('web-1-a').evaluate().isNotEmpty,
          reason: 'baris pod');
      await tester.tap(find.text('web-1-a'));
      await pumpReal(tester, 10);
      return (lab, api, tab);
    }

    Future<void> closeOld(
        WidgetTester tester, KubectlLab lab, FakeKubeApi api) async {
      await closeCluster(tester, api);
      await tester.runAsync(lab.expectClean);
      lab.dispose();
    }

    ShellPhase? phase(ClusterTab tab) => switch (tab.dock.active) {
          final ShellDockItem i => i.phase,
          _ => null,
        };

    scene('kube kubectl shell$label', (tester, theme) async {
      final (lab, api, tab) = await pumpOld(tester, theme, prod: true);
      lab.hold();
      await tester.tap(find.byKey(const Key('kube.detail.shell')));
      final ok = find.byKey(const Key('kube.access.confirm'));
      await pumpUntil(tester, () => ok.evaluate().isNotEmpty, reason: 'dialog');
      await pumpReal(tester, 20);
      await tester.tap(ok);
      await pumpUntil(tester, () => lab.calls.isNotEmpty, reason: 'kubectl');
      await pumpReal(tester, 15);
      await shoot(tester, 'kube-viakubectl-connecting$size-$theme');
      lab.release();
      await pumpUntil(tester, () => phase(tab) == ShellPhase.open,
          reason: 'shell');
      await pumpReal(tester, 15);
      await shoot(tester, 'kube-viakubectl-shell$size-$theme');
      (tab.dock.active! as ShellDockItem).session.writeInput('exit 3\n');
      await pumpUntil(tester, () => phase(tab) == ShellPhase.ended,
          reason: 'berakhir');
      await pumpReal(tester, 10);
      await shoot(tester, 'kube-viakubectl-ended$size-$theme');
      await closeOld(tester, lab, api);
    });

    scene('kube kubectl terpotong$label', (tester, theme) async {
      final (lab, api, tab) = await pumpOld(tester, theme, prod: true);
      await tester.tap(find.byKey(const Key('kube.detail.shell')));
      final ok = find.byKey(const Key('kube.access.confirm'));
      await pumpUntil(tester, () => ok.evaluate().isNotEmpty, reason: 'dialog');
      await pumpReal(tester, 20);
      await tester.tap(ok);
      await pumpUntil(tester, () => phase(tab) == ShellPhase.open,
          reason: 'shell');
      await pumpReal(tester, 15);
      final s = (tab.dock.active! as ShellDockItem).session;
      Future<void> readOnly(bool on) async {
        await tester.runAsync(() => ProviderScope.containerOf(
                tester.element(find.byKey(const Key('kube.shell.frame'))))
            .read(globalReadOnlyProvider.notifier)
            .set(on));
        await pumpReal(tester, 15);
      }

      s.writeInput('rm -rf /data/contoh-a /data/contoh-b\n' * 3000);
      await pumpUntil(
          tester, () => s.terminal.buffer.getText().contains('<rm'),
          reason: 'tempelan berjalan');
      await readOnly(true);
      expect(s.inputCut.value, isTrue);
      await shoot(tester, 'kube-cut-locked$size-$theme');
      await readOnly(false);
      await shoot(tester, 'kube-cut$size-$theme');
      tab.dock.height = 160;
      await pumpReal(tester, 5);
      await shoot(tester, 'kube-cut-dock160$size-$theme');
      await closeOld(tester, lab, api);
    });

    for (final (name, mode) in [('missing', null), ('failed', 'fail')]) {
      scene('kube kubectl galat $name$label', (tester, theme) async {
        final (lab, api, tab) = await pumpOld(tester, theme);
        mode == null ? lab.kubectl.deleteSync() : lab.mode = mode;
        await tester.tap(find.byKey(const Key('kube.detail.shell')));
        await pumpUntil(tester, () => phase(tab) == ShellPhase.ended,
            reason: 'gagal');
        await pumpReal(tester, 15);
        await shoot(tester, 'kube-viakubectl-$name$size-$theme');
        final f = await addForward(tester, tab, FakeKubeApi.pods, 'web-1-a',
            18080);
        await dialForward(tester, f);
        await pumpUntil(tester, () => f.lastError != null, reason: 'galat');
        await pumpReal(tester, 15);
        await tester.tap(find.textContaining('Port-forward (').first);
        await pumpReal(tester, 15);
        await shoot(tester, 'kube-viakubectl-forward-$name$size-$theme');
        await closeOld(tester, lab, api);
      });
    }

    scene('kube kubectl port-forward$label', (tester, theme) async {
      final (lab, api, tab) = await pumpOld(tester, theme, prod: true);
      final ok = find.byKey(const Key('kube.access.confirm'));
      await tester.tap(find.byKey(const Key('kube.detail.forward')));
      final submit = find.byKey(const Key('kube.forward.submit'));
      await pumpUntil(tester, () => submit.evaluate().isNotEmpty,
          reason: 'dialog');
      await pumpReal(tester, 20);
      await tester.tap(submit);
      await pumpUntil(tester, () => ok.evaluate().isNotEmpty,
          reason: 'konfirmasi');
      await pumpReal(tester, 20);
      await tester.tap(ok);
      await pumpUntil(tester, () => tab.forwards.forwards.isNotEmpty,
          reason: 'forward');
      final f = tab.forwards.forwards.single;
      final s = await dialForward(tester, f);
      await pumpUntil(tester, () => f.viaKubectl, reason: 'lewat kubectl');
      await pumpReal(tester, 15);
      await shoot(tester, 'kube-viakubectl-forward$size-$theme');
      s.destroy();
      await closeOld(tester, lab, api);
    });
  }

  scene('kube palet', (tester, theme) async {
    final api = await labApi(tester);
    final session = fakeSession(api, name: 'acme-prod', namespace: 'default');
    final stale = fakeSession(api, name: 'gudang');
    final load = KubeconfigLoad(
      contexts: [
        session.context,
        _kctx('gudang', '/tes/config', 'https://10.50.0.9:6443'),
        ..._kubeLoad.contexts,
        _kctx('dev-cluster', '/Users/demo/kube/klien-b.yaml',
            'https://10.44.0.5:6443'),
      ],
      problems: _kubeLoad.problems,
    );
    await pumpApp(tester,
        theme: theme,
        settle: false,
        prefs: _kubePrefs,
        overrides: _kubeOverrides(load),
        tabs: [
          ...demoTabs(),
          InitialWorkspaceTab(ClusterTab(session)),
          // Tab dengan konfigurasi yang sudah berubah di kubeconfig.
          InitialWorkspaceTab(ClusterTab(stale)),
        ]);
    await pressChord(tester, LogicalKeyboardKey.keyK);
    await settleBriefly(tester);
    await tester.enterText(
        find.byKey(const Key('palette.search')), 'buka cluster');
    await settleBriefly(tester);
    await shoot(tester, 'kube-palette-$theme');
    await tester.enterText(find.byKey(const Key('palette.search')), 'gudang');
    await settleBriefly(tester);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await pumpReal(tester, 20);
    await shoot(tester, 'kube-stale-dialog-$theme');
    await closeCluster(tester, api);
  });

  // Sertifikat API server berlaku > 825 hari: panel gagal, dialog sematan,
  // dan sematan di pengaturan cluster.
  for (final (size, w, h) in [('', 1280.0, 800.0), (' 800x520', 800.0, 520.0)]) {
    scene('kube sertifikat 825 hari$size', (tester, theme) async {
      final tag = size.isEmpty ? '' : '-min';
      final ctx = KubeContext(
        sourcePath: '/Users/demo/.kube/config',
        name: 'kubeadm-lab',
        cluster: KubeCluster(
          name: 'kubeadm-lab',
          server: Uri.parse('https://api.kubeadm.example.com:6443'),
        ),
        user: const KubeUser(name: 'u', token: 'contoh'),
      );
      final fp = sha256Fingerprint(utf8.encode('sertifikat contoh'));
      final start = DateTime(2025, 3, 14);
      final refusal = KubeCertificateRefusal(
        'Sertifikat API server berlaku 3650 hari, sedangkan macOS menolak '
        'sertifikat server yang berlaku lebih dari 825 hari.',
        hint: 'Selain masa berlakunya, sertifikat ini sah: ditandatangani CA '
            'di kubeconfig dan cocok untuk nama api.kubeadm.example.com. Anda '
            'bisa mempercayainya untuk cluster ini saja, atau meminta admin '
            'cluster menerbitkan ulang sertifikat API server dengan masa '
            'berlaku paling lama 825 hari.',
        host: 'api.kubeadm.example.com',
        subject: '/CN=kube-apiserver',
        start: start,
        end: start.add(const Duration(days: 3650)),
        fingerprint: fp,
        server: kubeServerIdentity(ctx.cluster.server),
      );
      final session = ClusterSession(
        ctx,
        ClusterSettings(contextKey: ctx.key),
        openSsh: (_, _) => throw StateError('tanpa SSH'),
        environment: () async => const {},
        dialer: (_, _) => (host, port) async => throw refusal,
      );
      await pumpApp(tester,
          theme: theme,
          width: w,
          height: h,
          settle: false,
          tabs: [InitialWorkspaceTab(ClusterTab(session))]);
      await pumpUntil(tester, () => session.failure != null, reason: 'gagal');
      await settleBriefly(tester);
      await shoot(tester, 'kube-cert-failed$tag-$theme');

      await tester.tap(find.byKey(const Key('kube.reviewCertificate')));
      await settleBriefly(tester);
      await shoot(tester, 'kube-cert-pin$tag-$theme');
      await tester.tap(find.text('Batal'));
      await settleBriefly(tester);

      // Sidik jari berganti setelah disematkan.
      final other = sha256Fingerprint(utf8.encode('sertifikat lama'));
      final changed = decideServerCertificate(
        der: utf8.encode('sertifikat contoh'),
        subject: refusal.subject,
        start: refusal.start,
        end: refusal.end,
        anchors: const [],
        host: refusal.host,
        macOS: true,
        pinned: other,
      );
      final mismatch = (changed as CertificateRefused).reason!;
      // Pohon lama dilepas dulu: workspace baru, tab baru.
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      final s2 = ClusterSession(
        ctx,
        ClusterSettings(contextKey: ctx.key),
        openSsh: (_, _) => throw StateError('tanpa SSH'),
        environment: () async => const {},
        dialer: (_, _) => (host, port) async => throw mismatch,
      );
      await pumpApp(tester,
          theme: theme,
          width: w,
          height: h,
          settle: false,
          prefs: {
            'kube.certPin.${Uri.encodeComponent(ctx.key)}': jsonEncode({
              'server': kubeServerIdentity(ctx.cluster.server),
              'sha256': other,
            }),
          },
          tabs: [InitialWorkspaceTab(ClusterTab(s2))]);
      await pumpUntil(tester, () => s2.failure != null, reason: 'berganti');
      await settleBriefly(tester);
      await shoot(tester, 'kube-cert-changed$tag-$theme');

      await tester.tap(find.text('Pengaturan cluster').last);
      await settleBriefly(tester);
      await tester.ensureVisible(
          find.byKey(const Key('cluster-settings.removePin')));
      await settleBriefly(tester);
      await shoot(tester, 'kube-cert-settings$tag-$theme');
      // Tab (dan sesinya) dibuang oleh workspace saat pohonnya dilepas.
    });
  }

  scene('kube server berubah', (tester, theme) async {
    const entry = '{"protection":"careful","protectionConfirmed":true,'
        '"sshHostId":"bastion","apiServerViaBastion":"10.30.0.10:6443",'
        '"server":"https://lama.example.com:6443"}';
    await pumpApp(tester,
        theme: theme,
        overrides: _kubeOverrides(_kubeLoad),
        prefs: {
          _kubeKey('/Users/demo/.kube/config', 'dev-cluster'): entry,
          _kubeKey('/Users/demo/kube/acme-prod.yaml', 'acme-prod'): entry,
        });
    await openKube(tester);
    await shoot(tester, 'kube-server-changed-home-$theme');
    await tester.tap(find.byTooltip('Pengaturan cluster').first);
    await tester.pumpAndSettle();
    await shoot(tester, 'kube-server-changed-dialog-$theme');
    await tester.pumpWidget(const SizedBox()); // app baru, prefs baru

    final api = await labApi(tester);
    await pumpCluster(tester, theme, api, prefs: {
      _kubeKey('/tes/config', 'hegilab'):
          '{"protection":"careful","server":"https://lama.example.com:6443"}',
    });
    await shoot(tester, 'kube-server-changed-tab-$theme');
    await closeCluster(tester, api);
  });

  // Banyak cluster di satu host (Rancher): path server membedakannya.
  scene('kube server dengan path', (tester, theme) async {
    late FakeKubeApi api;
    await tester.runAsync(() async => api = await FakeKubeApi.start());
    api.basePath = '/k8s/clusters/c-m-7xk2q9vd';
    seedLab(api);
    final session = fakeSession(api, name: 'rancher-dev');
    final load = KubeconfigLoad(contexts: [
      session.context,
      for (final (name, id) in [
        ('rancher-staging', 'c-m-4bq8zt5n'),
        ('rancher-prod', 'c-m-9wl6hr2p'),
      ])
        _kctx(name, '/Users/demo/.kube/config',
            'https://rancher.example.com/k8s/clusters/$id'),
      _kctx('rancher-panjang', '/Users/demo/.kube/config',
          'https://rancher-ha.infra.ap-southeast-3.example.com:8443'
              '/k8s/clusters/c-m-2jf7sd8g'),
    ]);
    await pumpApp(tester, theme: theme, overrides: _kubeOverrides(load));
    await openKube(tester);
    await shoot(tester, 'kube-path-home-$theme');
    await tester.pumpWidget(const SizedBox());

    await pumpApp(tester,
        theme: theme,
        settle: false,
        overrides: _kubeOverrides(load),
        tabs: [InitialWorkspaceTab(ClusterTab(session))]);
    await pumpUntil(tester, () => find.text('worker-crash').evaluate().isNotEmpty,
        reason: 'baris pod');
    await pumpReal(tester, 10);
    await shoot(tester, 'kube-path-tab-$theme');
    await pressChord(tester, LogicalKeyboardKey.keyK);
    await settleBriefly(tester);
    await tester.enterText(
        find.byKey(const Key('palette.search')), 'rancher');
    await settleBriefly(tester);
    await shoot(tester, 'kube-path-palette-$theme');
    await closeCluster(tester, api);
  });

  scene('kube palet memuat', (tester, theme) async {
    await pumpApp(tester, theme: theme, overrides: [
      kubeconfigLoaderProvider
          .overrideWithValue((_) => Completer<KubeconfigLoad>().future),
    ]);
    await pressChord(tester, LogicalKeyboardKey.keyK);
    await settleBriefly(tester);
    await shoot(tester, 'kube-palette-loading-$theme');
  });

  scene('kube palet pertama kali', (tester, theme) async {
    await pumpApp(tester,
        theme: theme,
        prefs: {'kube.used': false},
        overrides: _kubeOverrides(_kubeLoad));
    await pressChord(tester, LogicalKeyboardKey.keyK);
    await settleBriefly(tester);
    await tester.enterText(find.byKey(const Key('palette.search')), 'kube');
    await settleBriefly(tester);
    await shoot(tester, 'kube-palette-first-$theme');
  });

  scene('kube sambung ulang', (tester, theme) async {
    final api = await labApi(tester);
    final sockets = <SilentSocket>[];
    final ctx = fakeContext(api, name: 'acme-onprem', namespace: 'default');
    final session = ClusterSession(
      ctx,
      ClusterSettings(contextKey: ctx.key, sshHostId: 'h1'),
      refreshContext: (_) async => throw KubeFailure(KubeFailureKind.other,
          'Konteks "acme-onprem" tidak ada lagi di kubeconfig config.',
          hint: 'Buka cluster lain dari daftar, atau pulihkan konteks itu.'),
      openSsh: (_, attempt) async {
        if (attempt.unattended) await Completer<void>().future; // bastion diam
        final socket = SilentSocket();
        sockets.add(socket);
        final client = SSHClient(socket, username: 'tes');
        return SshConnection(client, [client]);
      },
      hostLabel: (_) => 'bastion-prod',
      environment: () async => const {},
      tunnelDialer: (_) async => directDialer(),
      pingTunnel: (_) async {},
    );
    await pumpApp(tester,
        theme: theme,
        settle: false,
        overrides: _kubeOverrides(const KubeconfigLoad()),
        tabs: [InitialWorkspaceTab(ClusterTab(session))]);
    await pumpUntil(tester, () => find.text('worker-crash').evaluate().isNotEmpty,
        reason: 'baris');
    await tester.tap(find.byKey(const Key('kube.reconnect')));
    await pumpReal(tester, 10);
    await shoot(tester, 'kube-reconnect-notice-$theme');

    api.requiredToken = 'lain';
    await tester.runAsync(api.dropWatches);
    await tester.tap(find.byKey(const Key('kube.nav.apps/deployments')));
    await pumpUntil(tester,
        () => find.byKey(const Key('kube.trouble')).evaluate().isNotEmpty,
        reason: 'ditolak');
    await pumpReal(tester, 10);
    await shoot(tester, 'kube-reconnect-auth-$theme');

    sockets.last.destroy();
    await pumpUntil(tester, () => session.lost != null, reason: 'putus');
    await pumpReal(tester, 3);
    await shoot(tester, 'kube-reconnect-lost-$theme');

    await tester.pump(const Duration(seconds: 3));
    await pumpUntil(tester, () => session.autoConnecting, reason: 'otomatis');
    await pumpReal(tester, 3);
    await shoot(tester, 'kube-reconnect-auto-$theme');
    await closeCluster(tester, api);
  });

  scene('kube cluster tidak lengkap', (tester, theme) async {
    final api = await labApi(tester);
    KubeResourceType t(String group, String plural, String kind) =>
        KubeResourceType(
            group: group,
            version: 'v1',
            kind: kind,
            plural: plural,
            namespaced: true,
            verbs: const ['get', 'list']);
    final diam = t('laporan.contoh.id', 'ringkasan', 'Ringkasan');
    api
      ..addObjects(t('storage.k8s.io', 'csidrivers', 'CSIDriver'), [])
      ..addObjects(diam, [
        {
          'metadata': {'name': 'harian', 'namespace': 'default'},
        },
      ])
      ..addObjects(FakeKubeApi.namespaces,
          [for (var i = 10; i < 45; i++) namespaceObj('tim-$i')]);
    for (final g in ['custom.metrics.k8s.io', 'external.metrics.k8s.io']) {
      api
        ..addObjects(t(g, 'x', 'X'), [])
        ..staleVersions.add('$g/v1');
    }
    final base = fakeContext(api, name: 'lab-lama', namespace: 'default');
    final ctx = KubeContext(
        sourcePath: base.sourcePath,
        name: base.name,
        namespace: base.namespace,
        user: base.user,
        cluster: KubeCluster(
            name: 'lab-lama', server: api.url, insecureSkipTlsVerify: true));
    final session = ClusterSession(
      ctx,
      ClusterSettings(contextKey: ctx.key),
      openSsh: (_, _) => throw StateError('tanpa SSH'),
      environment: () async => const {},
    );
    await pumpApp(tester,
        theme: theme,
        settle: false,
        overrides: _kubeOverrides(const KubeconfigLoad()),
        tabs: [InitialWorkspaceTab(ClusterTab(session))]);
    await pumpUntil(tester, () => find.text('worker-crash').evaluate().isNotEmpty,
        reason: 'baris');
    final item = find.byKey(Key('kube.nav.${diam.group}/${diam.plural}'));
    final nav = find.ancestor(of: find.text('Pods').first,
        matching: find.byType(Scrollable)).first;
    await tester.scrollUntilVisible(item, 100, scrollable: nav);
    await tester.tap(item);
    await pumpUntil(tester, () => find.text('harian').evaluate().isNotEmpty,
        reason: 'daftar');
    await tester.scrollUntilVisible(
        find.byKey(const Key('kube.unavailable')), 200,
        scrollable: find
            .ancestor(of: item, matching: find.byType(Scrollable))
            .first);
    await pumpReal(tester, 5);
    await shoot(tester, 'kube-incomplete-$theme');

    await tester.tap(find.byKey(const Key('kube.ns-picker')));
    await settleBriefly(tester);
    final list = find
        .descendant(
            of: find.byType(ListView), matching: find.byType(Checkbox))
        .evaluate()
        .length;
    for (var i = 10; i < 32; i++) {
      final box = find.byKey(Key('kube.ns.check.tim-$i'));
      await tester.scrollUntilVisible(box, 60,
          scrollable: find.byType(Scrollable).last);
      await tester.ensureVisible(box);
      await tester.pump();
      await tester.tap(box);
      await tester.pump();
    }
    expect(list, greaterThan(0));
    await settleBriefly(tester);
    await shoot(tester, 'kube-ns-many-$theme');
    await closeCluster(tester, api);
  });

  scene('kube hanya-baca global', (tester, theme) async {
    final api = await labApi(tester);
    await pumpCluster(tester, theme, api,
        prefs: {'kube.globalReadOnly': true});
    await shoot(tester, 'kube-readonly-$theme');
    await closeCluster(tester, api);
  });

  scene('kube hanya-baca global: matikan dengan produksi terbuka',
      (tester, theme) async {
    final api = await labApi(tester);
    await pumpCluster(tester, theme, api,
        name: 'acme-prod', prefs: {'kube.globalReadOnly': true});
    await tester.tap(find.byKey(const Key('workspace.globalReadOnly')));
    await pumpReal(tester, 20);
    await shoot(tester, 'kube-readonly-confirm-$theme');
    await closeCluster(tester, api);
  });

  scene('kube hanya-baca global jendela terkecil', (tester, theme) async {
    await pumpApp(tester,
        theme: theme,
        width: 800,
        height: 520,
        settle: false,
        tabs: demoTabs(),
        prefs: {'kube.globalReadOnly': true});
    await shoot(tester, 'kube-readonly-min-$theme');
  });

  scene('kube pengaturan', (tester, theme) async {
    await pumpApp(tester,
        theme: theme,
        prefs: {..._kubePrefs, 'kube.globalReadOnly': true});
    await pressChord(tester, LogicalKeyboardKey.comma);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('KUBERNETES'),
      300,
      scrollable: find.descendant(
        of: find.byType(Drawer),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.pumpAndSettle();
    await shoot(tester, 'kube-settings-section-$theme');
  });
}
