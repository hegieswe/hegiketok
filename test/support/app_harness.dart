// Menjalankan app utuh (HegiKetokApp + WorkspaceScreen) di dalam testWidgets
// dengan repository host & preferensi tiruan — tanpa jaringan, tanpa Keychain,
// tanpa PTY. Dipakai tes perilaku maupun tinjauan visual.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/app.dart';
import 'package:nexus_term/src/data/host_providers.dart';
import 'package:nexus_term/src/features/kube/kubectl_terminal.dart';
import 'package:nexus_term/src/features/settings/settings_providers.dart';
import 'package:nexus_term/src/features/kube/kube_exit.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/models/ssh_credentials.dart';
import 'package:nexus_term/src/models/ssh_host.dart';
import 'package:nexus_term/src/util/open_external.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

import 'demo_sessions.dart';
import 'fakes.dart';
import 'kube_guard.dart';

/// Host contoh (data fiktif) untuk mengisi layar.
List<SshHost> sampleHosts() => const [
      SshHost(
          id: 'bastion',
          label: 'bastion',
          host: 'bastion.example.com',
          username: 'ops',
          authMethod: SshAuthMethod.key,
          tags: ['infra'],
          os: HostOs.alpine),
      SshHost(
          id: 'web1',
          label: 'web-01',
          host: '10.0.1.11',
          username: 'deploy',
          tags: ['prod', 'web'],
          os: HostOs.ubuntu),
      SshHost(
          id: 'web2',
          label: 'web-02',
          host: '10.0.1.12',
          username: 'deploy',
          tags: ['prod', 'web'],
          os: HostOs.ubuntu),
      SshHost(
          id: 'db',
          label: 'db-primary',
          host: '10.0.2.5',
          port: 2222,
          username: 'postgres',
          authMethod: SshAuthMethod.key,
          tags: ['prod', 'db'],
          os: HostOs.debian),
      SshHost(
          id: 'k8s',
          label: 'k8s-control-1',
          host: '10.0.3.10',
          username: 'ops',
          authMethod: SshAuthMethod.key,
          jumpHostId: 'bastion',
          tags: ['prod', 'k8s', 'onprem', 'critical'],
          os: HostOs.linux),
      SshHost(
          id: 'stg',
          label: 'staging-api',
          host: 'staging.example.com',
          username: 'deploy',
          tags: ['staging'],
          os: HostOs.fedora),
      SshHost(
          id: 'ci',
          label: 'ci-runner',
          host: '10.0.9.4',
          username: 'runner',
          tags: ['ci'],
          os: HostOs.arch),
      SshHost(
          id: 'nas',
          label: 'nas-rumah',
          host: '192.168.1.20',
          username: 'admin',
          tags: ['home'],
          os: HostOs.freebsd),
    ];

/// Kredensial tiruan untuk sebuah host contoh.
SshCredentials demoCreds(SshHost h) => SshCredentials(
    host: h.host, port: h.port, username: h.username, password: 'x');

/// Pengaman: palet perintah, beranda Kubernetes, dan pengaturan membaca
/// kubeconfig — di pengujian TIDAK boleh sampai ke ~/.kube atau menjalankan
/// shell login sungguhan. Yang sudah diganti pemanggil lewat [overrides]
/// tidak diganti lagi (Riverpod menolak override ganda).
///
/// Pembaca ASLI hanya dipakai bila diminta terang-terangan lewat
/// [realKubeconfigEnvironment], yang wajib memberi HOME dan KUBECONFIG
/// buatan. Mengganti `kubeEnvironmentProvider` saja tidak mengaktifkannya.
List<Override> safeKubeOverrides(
  List<Override> overrides, {
  Future<Map<String, String>> Function()? realKubeconfigEnvironment,
}) {
  final taken = {for (final o in overrides) (o as dynamic).origin};
  final real = realKubeconfigEnvironment;
  if (real != null &&
      (taken.contains(kubeEnvironmentProvider) ||
          taken.contains(kubeconfigLoaderProvider))) {
    throw ArgumentError('realKubeconfigEnvironment tidak bisa digabung dengan '
        'override lingkungan/pembaca kubeconfig.');
  }
  return [
    if (real != null)
      kubeEnvironmentProvider.overrideWithValue(() async {
        final env = await real();
        // Nilai kosong membuat pembaca asli jatuh ke environment proses.
        final home = env['HOME'] ?? '', files = env['KUBECONFIG'] ?? '';
        if (home.isEmpty ||
            home == Platform.environment['HOME'] ||
            files.split(':').every((f) => f.isEmpty)) {
          kubeViolation('Pembaca kubeconfig asli butuh HOME dan KUBECONFIG '
              'buatan di pengujian.');
        }
        return env;
      })
    else ...[
      if (!taken.contains(kubeEnvironmentProvider))
        kubeEnvironmentProvider.overrideWithValue(() async => const {
              'HOME': '/nonexistent-hegi-home',
              'KUBECONFIG': '/nonexistent-hegi-home/config',
            }),
      if (!taken.contains(kubeconfigLoaderProvider))
        kubeconfigLoaderProvider
            .overrideWithValue((_) async => const KubeconfigLoad()),
    ],
    // Terminal kubectl menjalankan shell pengguna dengan HOME-nya.
    if (!taken.contains(kubectlHostProvider))
      kubectlHostProvider.overrideWithValue(KubectlHost(
        createContext: (_, {namespace, required grant}) =>
            kubeViolation('Pengujian mencoba membuka terminal kubectl '
                'sungguhan.'),
      )),
    if (!taken.contains(kubeconfigFilePickerProvider))
      kubeconfigFilePickerProvider.overrideWithValue(() async => null),
  ];
}

/// Pasang app dengan [hosts] dan [tabs] tertentu.
///
/// [wrap] membungkus seluruh app (mis. dengan `RepaintBoundary` untuk
/// dipotret). [settle] = false untuk layar yang punya animasi tak berujung
/// (kursor terminal, spinner) — `pumpAndSettle` akan menggantung di sana.
Future<void> pumpWorkspace(
  WidgetTester tester, {
  List<SshHost>? hosts,
  List<InitialWorkspaceTab> tabs = const [],
  String theme = 'dark',
  double width = 1280,
  double height = 800,
  double pixelRatio = 1.0,
  bool settle = true,
  Widget Function(Widget app)? wrap,
  List<Override> overrides = const [],
  Map<String, Object> initialPrefs = const {},
  Future<Map<String, String>> Function()? realKubeconfigEnvironment,
  Future<void> Function()? closeForExit,
}) async {
  tester.view.devicePixelRatio = pixelRatio;
  tester.view.physicalSize = ui.Size(width * pixelRatio, height * pixelRatio);
  addTearDown(tester.view.reset);

  SharedPreferences.setMockInitialValues({
    'themeMode': theme,
    'autoCheckUpdates': false,
    // Kubernetes sudah pernah dipakai: palet memuat cluster sendiri.
    'kube.used': true,
    ...initialPrefs,
  });
  late SharedPreferences prefs;
  await tester.runAsync(() async {
    prefs = await SharedPreferences.getInstance();
  });

  final Widget app = ProviderScope(
    overrides: [
      sharedPrefsProvider.overrideWithValue(prefs),
      hostRepositoryProvider.overrideWithValue(
          FakeHostRepository(hosts: hosts ?? sampleHosts())),
      // Tes tidak pernah membuka peramban sungguhan.
      if (!overrides.any(
          (o) => identical((o as dynamic).origin, externalOpenerProvider)))
        externalOpenerProvider.overrideWithValue(
            (target) async => throw StateError('tes membuka $target')),
      ...safeKubeOverrides(overrides,
          realKubeconfigEnvironment: realKubeconfigEnvironment),
      ...overrides,
    ],
    child: HegiKetokApp(
      home: WorkspaceScreen(
        initialTabs: tabs,
        createLocalSession: DemoLocalSession.new,
        closeForExit: closeForExit ?? closeKubeForExit,
      ),
    ),
  );
  await tester.pumpWidget(wrap?.call(app) ?? app);
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await settleBriefly(tester);
  }
}

/// Selesaikan animasi singkat tanpa `pumpAndSettle` (yang menggantung bila
/// ada animasi tak berujung seperti spinner atau kursor terminal).
Future<void> settleBriefly(WidgetTester tester) async {
  await tester.pump();
  // Dua langkah: animasi yang BARU dimulai setelah frame pertama (mis. dari
  // post-frame callback) baru mendapat tik awalnya di langkah pertama.
  await tester.pump(const Duration(milliseconds: 200));
  await tester.pump(const Duration(milliseconds: 200));
}

/// Lepas pohon widget dan biarkan timer (kursor terminal, tooltip, dsb.)
/// selesai. Panggil di akhir tes yang membuka tab terminal.
Future<void> unmountWorkspace(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 1));
}

/// Terminal yang sedang memegang fokus keyboard (null bila fokus tidak
/// berada di sebuah terminal).
Terminal? focusedTerminal(WidgetTester tester) {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return null;
  final views = find
      .ancestor(
        of: find.byElementPredicate((e) => identical(e, context),
            skipOffstage: false),
        matching: find.byType(TerminalView, skipOffstage: false),
      )
      .evaluate();
  if (views.isEmpty) return null;
  return (views.first.widget as TerminalView).terminal;
}

/// Tekan tombol [key] sambil menahan pengubah [modifiers].
Future<void> pressChord(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  List<LogicalKeyboardKey> modifiers = const [LogicalKeyboardKey.metaLeft],
}) async {
  for (final m in modifiers) {
    await tester.sendKeyDownEvent(m);
  }
  await tester.sendKeyEvent(key);
  for (final m in modifiers.reversed) {
    await tester.sendKeyUpEvent(m);
  }
}
