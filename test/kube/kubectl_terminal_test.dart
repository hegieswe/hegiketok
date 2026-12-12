// Terminal kubectl di dock: izin, konfirmasi Produksi, yang boleh dikatakan
// tentang tujuan kubectl, jalur masukan, penguncian, dan penutupan.
// Shell-nya tiruan (lihat fake_kubectl_terminal.dart), kecuali satu tes di
// akhir yang menjalankan zsh dengan HOME sementara.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/hosts/hosts_home.dart';
import 'package:nexus_term/src/features/kube/cluster_dock.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/kube/cluster_view.dart';
import 'package:nexus_term/src/features/kube/kubectl_terminal.dart';
import 'package:nexus_term/src/features/terminal/local_terminal_session.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/kubectl_context.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/kube/shell_launch.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import '../support/app_harness.dart';
import '../support/fake_kube_api.dart';
import '../support/fake_kubectl_terminal.dart';
import '../support/kube_view_fixtures.dart';

void main() {
  late KubectlLab lab;
  late FakeKubeApi api;
  late ClusterTab tab;
  late DockController dock;

  setUpAll(useRealHttpForFakeApi);
  setUp(() => lab = KubectlLab());
  tearDown(() => lab.dispose());

  final button = find.byKey(const Key('kube.kubectl'));
  final confirm = find.byKey(const Key('kube.access.confirm'));
  final locked = find.byKey(const Key('kube.kubectl.locked'));
  final stale = find.byKey(const Key('kube.kubectl.stale'));
  final changed = find.byKey(const Key('kube.kubectl.changed'));
  final missing = find.byKey(const Key('kube.kubectl.missing'));
  final ended = find.byKey(const Key('kube.kubectl.ended'));
  final again = find.byKey(const Key('kube.kubectl.new'));
  const promise = 'kubectl mengarah ke';

  bool shows(String part) => find.textContaining(part).evaluate().isNotEmpty;
  String status(WidgetTester tester) =>
      tester.widget<Text>(find.byKey(const Key('kube.kubectl.status'))).data!;
  KubectlTerminalItem item() => dock.active! as KubectlTerminalItem;

  Future<void> start(
    WidgetTester tester, {
    String protection = 'careful',
    Map<String, Object> prefs = const {},
    String? namespace,
    String theme = 'dark',
    double width = 1280,
  }) async {
    await tester.runAsync(() async {
      api = await FakeKubeApi.start();
      seedLab(api);
      tab = ClusterTab(await lab.sessionFor(api, namespace: namespace));
    });
    dock = tab.dock;
    await pumpWorkspace(
      tester,
      settle: false,
      theme: theme,
      width: width,
      overrides: [
        kubectlHostProvider.overrideWithValue(lab.host),
        kubeconfigLoaderProvider.overrideWithValue(
          (_) async => KubeconfigLoad(contexts: [tab.session.context]),
        ),
        kubeEnvironmentProvider.overrideWithValue(() async => const {}),
      ],
      initialPrefs: {
        'kube.cluster.${Uri.encodeComponent(tab.session.context.key)}':
            '{"protection":"$protection"}',
        ...prefs,
      },
      tabs: [InitialWorkspaceTab(tab)],
    );
    await pumpUntil(
      tester,
      () => button.evaluate().isNotEmpty && api.activeWatches > 0,
      reason: 'tab cluster',
    );
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await pumpUntil(
      tester,
      () =>
          api.openConnections == 0 &&
          !KubectlTerminalItem.anyLive(tab.session) &&
          tab.session.disposed,
      reason: 'semua tertutup',
    );
    await tester.runAsync(api.close);
    await tester.pump(const Duration(seconds: 20));
  }

  ProviderContainer providers(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(WorkspaceScreen)));

  Future<void> setReadOnly(WidgetTester tester, bool v) async {
    await tester.runAsync(
      () => providers(tester).read(globalReadOnlyProvider.notifier).set(v),
    );
    await tester.pump();
  }

  Future<void> setLevel(WidgetTester tester, ProtectionLevel l) async {
    final n = providers(tester).read(clusterSettingsProvider.notifier);
    final s = n.forContext(tab.session.context).copyWith(protection: l);
    await tester.runAsync(() => n.save(s));
    await tester.pump();
  }

  /// Shell ke-[n] berjalan; penjaganya belum melapor.
  Future<FakePty> running(WidgetTester tester, [int n = 1]) async {
    await pumpUntil(
      tester,
      () => lab.ptys.length == n,
      reason: 'shell $n berjalan',
    );
    await pumpReal(tester, 3);
    return lab.ptys[n - 1];
  }

  Future<FakePty> open(WidgetTester tester, [int n = 1]) async {
    await tester.tap(button);
    return running(tester, n);
  }

  Future<FakePty> guaranteed(WidgetTester tester, [int n = 1]) async {
    final p = await open(tester, n);
    p.prompt();
    await pumpUntil(tester, () => item().guaranteed, reason: 'dijamin');
    await pumpReal(tester, 3);
    return p;
  }

  Future<void> palette(WidgetTester tester, String query) async {
    await pressChord(tester, LogicalKeyboardKey.keyK);
    await pumpReal(tester, 20);
    await tester.enterText(find.byKey(const Key('palette.search')), query);
    await pumpReal(tester, 3);
  }

  // --- Membuka dan yang boleh dikatakan --------------------------------------

  testWidgets('hanya prompt yang sudah diperiksa yang tampil sebagai jaminan; '
      'berubah itu final', (tester) async {
    await start(tester, namespace: 'team-a');
    final p = await open(tester);

    // Namespace terpilih ada di berkas konteks yang dibaca kubectl.
    final overlay = File(p.environment['KUBECONFIG']!.split(':').first);
    expect(overlay.readAsStringSync(), contains('namespace: "team-a"'));
    expect(p.environment['HOME'], lab.home);
    expect(p.workingDirectory, lab.home);
    expect(dock.active!.title, 'Terminal lab/team-a');
    expect(item().focusNode.hasFocus, isTrue);

    expect(status(tester), contains('belum dipastikan'));
    expect(status(tester), contains('lab/team-a'));
    p.out('kubectl mengarah ke lab/team-a\r\n\$ '); // prompt palsu
    await pumpReal(tester, 5);
    expect(status(tester), isNot(contains(promise)));

    p.prompt();
    await pumpReal(tester, 5);
    expect(status(tester), '$promise lab/team-a');

    item().shell!.terminal.textInput('sleep 1\r');
    await pumpReal(tester, 3);
    expect(status(tester), contains('Program berjalan'));
    p.prompt();
    await pumpReal(tester, 5);
    expect(status(tester), '$promise lab/team-a');

    p.report('changed');
    await pumpReal(tester, 5);
    expect(changed, findsOneWidget);
    expect(dock.active!.title, startsWith('Tidak dijamin'));
    p.prompt();
    await pumpReal(tester, 5);
    expect(status(tester), contains('Tidak dijamin lagi'));
    expect(shows(promise), isFalse);

    await tester.tap(again);
    final next = await running(tester, 2);
    expect(dock.items, hasLength(2));
    next.prompt();
    await pumpReal(tester, 5);
    expect(status(tester), '$promise lab/team-a');
    dock.active = dock.items.first;
    await pumpReal(tester, 3);
    expect(status(tester), contains('Tidak dijamin lagi'));
    await finish(tester);
  });

  testWidgets('namespace yang dipilih di tab', (tester) async {
    await start(tester);
    expect(tab.kubectl.namespace, 'default');
    await tester.tap(find.byKey(const Key('kube.ns-picker')));
    await pumpReal(tester, 20);
    await tester.tap(find.byKey(const Key('kube.ns.only.team-b')));
    await pumpReal(tester, 20);
    final p = await open(tester);
    expect(
      File(p.environment['KUBECONFIG']!.split(':').first).readAsStringSync(),
      contains('namespace: "team-b"'),
    );
    expect(dock.active!.title, 'Terminal lab/team-b');
    tab.kubectl.selected = {'z', 'b'};
    expect(tab.kubectl.namespace, 'b');
    tab.kubectl.selected = {'z', 'default'};
    expect(tab.kubectl.namespace, 'default');
    await finish(tester);
  });

  testWidgets('Produksi: konfirmasi, batal tidak membuka apa-apa, lalu merah', (
    tester,
  ) async {
    await start(tester, protection: 'production');
    await tester.tap(button);
    await pumpReal(tester, 20);
    expect(shows('Ini cluster Produksi. Buka terminal kubectl?'), isTrue);
    await tester.tap(find.text('Batal'));
    await pumpReal(tester, 20);
    expect(dock.items, isEmpty);
    expect(lab.contexts, isEmpty);

    await tester.tap(button);
    await pumpReal(tester, 20);
    await tester.tap(confirm);
    await running(tester);
    expect(dock.active!.danger, isTrue);
    final frame = tester.widget<Container>(
      find.byKey(const Key('kube.kubectl.frame')),
    );
    final border =
        (frame.foregroundDecoration! as BoxDecoration).border! as Border;
    expect(border.top.color, AppTheme.danger);
    expect(shows('PRODUKSI'), isTrue);
    await finish(tester);
  });

  testWidgets('menjadi Produksi sebelum shell berjalan: dibatalkan', (
    tester,
  ) async {
    final gate = Completer<void>();
    lab.beforeShell = () => gate.future;
    await start(tester);
    await tester.tap(button);
    await pumpUntil(tester, () => lab.contexts.isNotEmpty);
    await setLevel(tester, ProtectionLevel.production);
    gate.complete();
    await pumpReal(tester, 10);
    expect(ended, findsOneWidget);
    expect(shows('menjadi Produksi'), isTrue);
    expect(lab.ptys, isEmpty);
    await finish(tester);
  });

  for (final global in [false, true]) {
    testWidgets('${global ? 'hanya-baca global' : 'Hanya-baca'}: tombol dan '
        'palet nonaktif dengan alasan', (tester) async {
      await start(
        tester,
        protection: global ? 'careful' : 'readOnly',
        prefs: {if (global) 'kube.globalReadOnly': true},
      );
      if (global) await setReadOnly(tester, true);
      final why = global
          ? 'Mode hanya-baca global aktif: terminal kubectl dinonaktifkan.'
          : 'Cluster ini Hanya-baca: terminal kubectl dinonaktifkan.';
      await tester.tap(button, warnIfMissed: false);
      await pumpReal(tester, 5);
      expect(dock.items, isEmpty);
      expect(
        find.descendant(of: button, matching: find.byTooltip(why)),
        findsOneWidget,
      );

      await palette(tester, 'terminal kubectl');
      expect(find.text('Terminal kubectl: lab'), findsOneWidget);
      expect(find.text(why), findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpReal(tester, 25);
      expect(find.byKey(const Key('palette.search')), findsOneWidget);
      expect(dock.items, isEmpty);
      await finish(tester);
    });
  }

  testWidgets('palet membuka di tab cluster-nya', (tester) async {
    await start(tester);
    await palette(tester, 'terminal kubectl');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await running(tester);
    expect(dock.active!.title, 'Terminal lab/default');
    await finish(tester);
  });

  testWidgets('palet: nama cluster lalu Enter ke cluster-nya, bukan ke '
      'terminal', (tester) async {
    await start(tester, prefs: {'kube.used': true});
    await palette(tester, 'lab');
    final cluster = find.text('Buka cluster: lab');
    final terminal = find.text('Terminal kubectl: lab');
    expect(
      tester.getTopLeft(cluster).dy,
      lessThan(tester.getTopLeft(terminal).dy),
    );
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await pumpReal(tester, 25);
    expect(find.byKey(const Key('palette.search')), findsNothing);
    expect(dock.items, isEmpty);
    expect(lab.ptys, isEmpty);
    await finish(tester);
  });

  testWidgets('kubectl tidak terpasang: terminal terbuka dengan keterangan', (
    tester,
  ) async {
    await start(tester);
    final p = await guaranteed(tester);
    expect(missing, findsNothing);
    p.exit(0);
    await pumpReal(tester, 10);
    expect(shows('Terminal selesai'), isTrue);
    expect(lab.leftovers, isEmpty);

    lab.kubectl.deleteSync();
    await tester.tap(again);
    final next = await running(tester, 2);
    await pumpUntil(tester, () => missing.evaluate().isNotEmpty);
    expect(dock.items, hasLength(1), reason: 'yang berakhir digantikan');
    item().shell!.terminal.textInput('ls\r');
    expect(next.input, 'ls\r');
    await tester.tap(find.byKey(const Key('kube.kubectl.missing.close')));
    await pumpReal(tester, 3);
    expect(missing, findsNothing);
    await finish(tester);
  });

  testWidgets('penjelasan batas jaminan', (tester) async {
    await start(tester);
    await guaranteed(tester);
    await tester.tap(find.byKey(const Key('kube.kubectl.info')));
    await pumpReal(tester, 20);
    for (final t in ['--kubeconfig', 'tmux', 'Buka terminal baru']) {
      expect(shows(t), isTrue, reason: t);
    }
    await tester.tap(find.text('Tutup'));
    await pumpReal(tester, 20);
    expect(item().focusNode.hasFocus, isTrue);
    await finish(tester);
  });

  // --- Jalur masukan ----------------------------------------------------------

  /// Papan klip tiruan; [gate] menahan isinya.
  void clipboard(WidgetTester tester, String text, {Future<void>? gate}) =>
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method != 'Clipboard.getData') return null;
          await gate;
          return {'text': text};
        },
      );

  Future<void> menuPaste(WidgetTester tester) async {
    final at = tester.getCenter(find.byKey(const Key('kube.kubectl.frame')));
    final g = await tester.startGesture(
      at,
      kind: PointerDeviceKind.mouse,
      buttons: 2,
    );
    await g.up();
    await pumpReal(tester, 20);
    await tester.tap(find.text('Tempel'));
    await pumpReal(tester, 20);
  }

  /// Semua jalur dari pengguna ke shell; masing-masing mengirim Enter.
  final paths = <String, Future<void> Function(WidgetTester)>{
    'tombol Enter': (t) => t.sendKeyEvent(LogicalKeyboardKey.enter),
    'ketikan': (_) async => item().shell!.terminal.textInput('a\r'),
    'tempel dari menu': menuPaste,
    'tempel dengan ⌘V': (t) async {
      await pressChord(t, LogicalKeyboardKey.keyV);
      await pumpReal(t, 5);
    },
    'masukan tersinkron': (_) async => item().shell!.writeInput('a\r'),
  };

  testWidgets('setiap jalur: jaminan dilepas sebelum masukannya ditulis', (
    tester,
  ) async {
    await start(tester);
    final p = await guaranteed(tester);
    clipboard(tester, 'a\r');
    final seen = <ShellState>[];
    p.onWrite = (_) => seen.add(item().state);
    for (final MapEntry(key: name, value: send) in paths.entries) {
      p.prompt();
      await pumpReal(tester, 5);
      expect(item().guaranteed, isTrue, reason: name);
      seen.clear();
      await send(tester);
      await pumpReal(tester, 3);
      expect(seen, [ShellState.running], reason: name);
    }
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('hanya-baca global mengunci setiap jalur seketika, keluaran '
      'tetap tampil, dan tidak ada yang dikirim belakangan', (tester) async {
    await start(tester);
    final p = await guaranteed(tester);
    final slow = Completer<void>();
    clipboard(tester, 'rahasia-klip\r', gate: slow.future);
    await pressChord(tester, LogicalKeyboardKey.keyV); // masih di perjalanan
    await setReadOnly(tester, true);
    slow.complete();
    await pumpReal(tester, 5);
    expect(locked, findsOneWidget);
    expect(shows('Mode hanya-baca global aktif'), isTrue);

    clipboard(tester, 'a\r');
    for (final MapEntry(key: name, value: send) in paths.entries) {
      await send(tester);
      await pumpReal(tester, 3);
      expect(p.input, isEmpty, reason: name);
    }
    expect(item().guaranteed, isTrue, reason: 'tidak ada Enter yang sampai');
    p.out('keluaran terus mengalir');
    await pumpReal(tester, 5);
    expect(
      item().shell!.terminal.buffer.getText(),
      contains('keluaran terus mengalir'),
    );

    await setReadOnly(tester, false);
    await pumpReal(tester, 5);
    expect(locked, findsNothing);
    expect(p.input, isEmpty);
    item().shell!.terminal.textInput('b');
    expect(p.input, 'b');
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('server tab berganti: konfigurasi lama, terkunci selamanya, dan '
      'bisa dibuka lagi', (tester) async {
    await start(tester);
    final p = await guaranteed(tester);
    late FakeKubeApi other;
    await tester.runAsync(() async {
      other = await FakeKubeApi.start();
      lab.writeConfig({'lab': other.url});
      final next = await lab.context('lab');
      unawaited(tab.session.connectTo(next));
    });
    await tester.pump();
    expect(stale, findsOneWidget);
    expect(shows('Konfigurasi lama'), isTrue);
    expect(dock.active!.title, startsWith('Konfigurasi lama'));
    expect(shows(promise), isFalse);
    clipboard(tester, 'a\r');
    for (final MapEntry(key: name, value: send) in paths.entries) {
      await send(tester);
      await pumpReal(tester, 3);
      expect(p.input, isEmpty, reason: name);
    }
    p.prompt('masih jalan');
    await pumpReal(tester, 5);
    expect(shows(promise), isFalse);
    expect(item().shell!.terminal.buffer.getText(), contains('masih jalan'));

    await pumpUntil(tester, () => tab.session.connected, reason: 'tersambung');
    await pumpReal(tester, 5);
    await tester.tap(again);
    (await running(tester, 2)).prompt();
    await pumpReal(tester, 5);
    expect(status(tester), '$promise lab/default');
    expect(p.dead, isFalse);
    await finish(tester);
    await pumpUntil(tester, () => other.openConnections == 0);
    await tester.runAsync(other.close);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('menyambung ulang: server yang sama mempertahankan jaminan tanpa '
      'bertanya; server lain memperingatkan dulu', (tester) async {
    await tester.runAsync(() async {
      api = await FakeKubeApi.start();
      seedLab(api);
      lab.writeConfig({'lab': api.url});
    });
    await pumpWorkspace(
      tester,
      overrides: [
        kubectlHostProvider.overrideWithValue(lab.host),
        kubeEnvironmentProvider.overrideWithValue(() async => lab.env),
        kubeconfigLoaderProvider.overrideWithValue(
          (_) => loadKubeconfigs(
            home: lab.home,
            kubeconfigEnv: lab.env['KUBECONFIG'],
          ),
        ),
      ],
    );
    final ctx = (await tester.runAsync(() => lab.context('lab')))!;
    tester.widget<HostsHome>(find.byType(HostsHome)).onOpenCluster!(ctx);
    await pumpUntil(tester, () => button.evaluate().isNotEmpty);
    final view = tester.widget<ClusterView>(find.byType(ClusterView));
    dock = view.dock!;
    final session = view.session;
    final p = await guaranteed(tester);
    item().shell!.terminal.textInput('vim\r');
    await pumpReal(tester, 3);

    final client = session.client;
    await tester.tap(find.byKey(const Key('kube.reconnect')));
    await pumpUntil(
      tester,
      () => session.connected && !identical(session.client, client),
      reason: 'tersambung ulang',
    );
    await pumpReal(tester, 5);
    expect(find.byType(AlertDialog), findsNothing);
    p.prompt();
    await pumpReal(tester, 5);
    expect(status(tester), '$promise lab/default');
    expect(item().lockReason, isNull);

    item().shell!.terminal.textInput('vim\r');
    lab.writeConfig({'lab': api.url.replace(host: 'localhost')});
    await tester.tap(find.byKey(const Key('kube.reconnect')));
    await pumpUntil(
      tester,
      () => find.byType(AlertDialog).evaluate().isNotEmpty,
    );
    await pumpReal(tester, 20);
    expect(shows('•  Terminal lab/default'), isTrue);
    expect(shows('Terminal kubectl tidak ikut pindah'), isTrue);
    await tester.tap(find.text('Batal'));
    await pumpReal(tester, 20);
    expect(p.dead, isFalse);
    await tester.pumpWidget(const SizedBox());
    await pumpUntil(
      tester,
      () => session.disposed && api.openConnections == 0,
      reason: 'tertutup',
    );
    await tester.runAsync(api.close);
    await tester.pump(const Duration(seconds: 20));
  });

  testWidgets('kubeconfig berganti login di disk: terkunci di prompt '
      'berikutnya', (tester) async {
    await start(tester);
    final p = await guaranteed(tester);
    final f = File('${lab.root.path}/config');
    f.writeAsStringSync(
      f.readAsStringSync().replaceAll('RAHASIA-token', 'token-orang-lain'),
    );
    item().shell!.terminal.textInput('\r');
    p.prompt();
    await pumpUntil(tester, () => stale.evaluate().isNotEmpty);
    item().shell!.terminal.textInput('a');
    expect(p.input, '\r');
    expect(shows(promise), isFalse);
    await finish(tester);
  });

  // --- Menutup ---------------------------------------------------------------

  /// Catat apa yang masih ada tepat saat shell mati.
  List<(bool, bool, bool)> watchOrder(FakePty p) {
    final seen = <(bool, bool, bool)>[];
    final rc = Directory(p.environment['ZDOTDIR']!);
    final overlay = File(p.environment['KUBECONFIG']!.split(':').first);
    p.onDead = () => seen.add((
      rc.existsSync(),
      overlay.existsSync(),
      !tab.session.disposed,
    ));
    return seen;
  }

  testWidgets('menutup item: tanya bila ada program, SIGHUP, lalu berkasnya '
      'hilang; tabnya tetap', (tester) async {
    await start(tester);
    final p = await guaranteed(tester);
    final seen = watchOrder(p);
    item().shell!.terminal.textInput('top\r');
    await pumpReal(tester, 3);
    await tester.tap(find.byTooltip('Tutup Terminal lab/default'));
    await pumpReal(tester, 20);
    expect(shows('Shell ini dihentikan'), isTrue);
    await tester.tap(find.byKey(const Key('kube.dock.confirmClose')));
    await pumpUntil(tester, () => lab.leftovers.isEmpty, reason: 'bersih');
    expect(p.signals, [ProcessSignal.sighup]);
    expect(seen, [(true, true, true)]);
    expect(dock.items, isEmpty);
    expect(tab.session.connected, isTrue);

    // Di prompt, tidak ada yang perlu ditanyakan.
    await guaranteed(tester, 2);
    await tester.tap(find.byTooltip('Tutup Terminal lab/default'));
    await pumpUntil(tester, () => lab.leftovers.isEmpty, reason: 'bersih');
    expect(lab.ptys[1].dead, isTrue);
    await finish(tester);
  });

  testWidgets('menutup tab: shell keras kepala di-SIGKILL, sesi terakhir', (
    tester,
  ) async {
    await start(tester);
    final p = await guaranteed(tester);
    p.stubborn = true;
    final seen = watchOrder(p);
    await tester.pumpWidget(const SizedBox());
    await pumpUntil(tester, () => p.dead, reason: 'mati');
    expect(p.signals, [ProcessSignal.sighup, ProcessSignal.sigkill]);
    expect(seen, [(true, true, true)]);
    await finish(tester);
  });

  for (final (name, hold) in [
    ('konteks disiapkan', (Future<void> Function() f) => lab.beforeContext = f),
    ('konteks jadi', (Future<void> Function() f) => lab.afterContext = f),
    ('shell disiapkan', (Future<void> Function() f) => lab.beforeShell = f),
    ('shell jadi', (Future<void> Function() f) => lab.afterShell = f),
  ]) {
    testWidgets('tab ditutup selagi $name: tidak ada yang tertinggal', (
      tester,
    ) async {
      final gate = Completer<void>();
      var reached = false;
      hold(() {
        reached = true;
        return gate.future;
      });
      await start(tester);
      await tester.tap(button);
      await pumpUntil(tester, () => reached, reason: name);
      await tester.pumpWidget(const SizedBox());
      expect(tab.session.disposed, isFalse);
      gate.complete();
      await finish(tester);
      expect(lab.ptys, isEmpty);
      expect(lab.leftovers, isEmpty);
    });
  }

  testWidgets('pembukaan yang macet tidak menahan sesi selamanya', (
    tester,
  ) async {
    final gate = Completer<void>();
    lab.beforeShell = () => gate.future;
    await start(tester);
    await tester.tap(button);
    await pumpUntil(tester, () => lab.contexts.isNotEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
    expect(tab.session.disposed, isTrue);
    gate.complete();
    await finish(tester);
  });

  testWidgets('app ditutup: shell dan berkasnya hilang sebelum app berhenti', (
    tester,
  ) async {
    await start(tester);
    final p = await guaranteed(tester);
    (AppExitResponse, bool, int)? answer;
    unawaited(
      tester.binding.handleRequestAppExit().then(
        (r) => answer = (r, p.dead, lab.leftovers.length),
      ),
    );
    await pumpUntil(tester, () => answer != null, reason: 'boleh berhenti');
    expect(answer, (AppExitResponse.exit, true, 0));
    await finish(tester);
  });

  // --- Gagal membuka ----------------------------------------------------------

  for (final (name, fail, text) in <(String, void Function(), String)>[
    (
      'konteks ditolak',
      () =>
          lab.beforeContext = () async =>
              throw const KubectlRefused('alasan konteks'),
      'alasan konteks',
    ),
    (
      'shell ditolak',
      () =>
          lab.beforeShell = () async =>
              throw const ShellRefused('alasan shell'),
      'alasan shell',
    ),
    (
      'galat lain',
      () =>
          lab.beforeShell = () async =>
              throw const FileSystemException('isi', '/path/rahasia'),
      'Terminal tidak bisa disiapkan',
    ),
    (
      'PTY gagal',
      () => lab.beforePty = () => throw StateError('rahasia'),
      'Shell tidak bisa dijalankan',
    ),
  ]) {
    testWidgets('$name: alasannya tampil, tidak ada sisa, bisa diulang', (
      tester,
    ) async {
      fail();
      await start(tester);
      await tester.tap(button);
      await pumpUntil(tester, () => ended.evaluate().isNotEmpty, reason: name);
      expect(shows(text), isTrue);
      expect(shows('rahasia'), isFalse);
      expect(shows(promise), isFalse);
      await pumpUntil(tester, () => lab.leftovers.isEmpty, reason: 'bersih');
      lab
        ..beforeContext = null
        ..beforeShell = null
        ..beforePty = null;
      await tester.tap(again);
      await running(tester);
      expect(dock.items, hasLength(1));
      await finish(tester);
    });
  }

  testWidgets('shell berhenti sebelum siap: bukan "selesai"', (tester) async {
    await start(tester);
    final p = await open(tester);
    p.out('HegiKetok: berkas rc Anda mengunci KUBECONFIG');
    await pumpReal(tester, 3);
    p.exit(1);
    await pumpReal(tester, 10);
    expect(shows('Shell berhenti sebelum siap'), isTrue);
    expect(
      item().shell!.terminal.buffer.getText(),
      contains('mengunci KUBECONFIG'),
    );
    expect(lab.leftovers, isEmpty);
    item().shell!.terminal.textInput('a'); // ke shell yang sudah mati
    await finish(tester);
  });

  testWidgets('dua cluster sekaligus: judul dan keadaan tidak tertukar', (
    tester,
  ) async {
    late ClusterTab second;
    await start(tester);
    final a = await guaranteed(tester);
    await tester.runAsync(() async {
      lab.writeConfig({'lab': api.url, 'kedua': api.url});
      second = ClusterTab(await lab.session('kedua'));
    });
    await tester.pumpWidget(const SizedBox());
    await pumpUntil(tester, () => tab.session.disposed && a.dead);

    await tester.runAsync(
      () async => tab = ClusterTab(await lab.session('lab')),
    );
    await pumpWorkspace(
      tester,
      settle: false,
      overrides: [kubectlHostProvider.overrideWithValue(lab.host)],
      tabs: [InitialWorkspaceTab(tab), InitialWorkspaceTab(second)],
    );
    dock = tab.dock;
    await pumpUntil(tester, () => button.evaluate().isNotEmpty);
    final one = await guaranteed(tester, 2);
    await tester.tap(find.text('kedua').first);
    await pumpReal(tester, 5);
    await pumpUntil(tester, () => second.session.connected);
    await pumpUntil(tester, () => button.evaluate().isNotEmpty);
    dock = second.dock;
    final two = await open(tester, 3);
    expect(status(tester), contains('belum dipastikan'));
    expect(dock.active!.title, 'Terminal kedua/default');
    one.report('changed');
    two.prompt();
    await pumpReal(tester, 5);
    expect(status(tester), '$promise kedua/default');
    final first = tab.dock.active! as KubectlTerminalItem;
    expect(first.title, 'Tidak dijamin · lab/default');
    expect(first.guaranteed, isFalse);
    expect(one.environment['KUBECONFIG'], isNot(two.environment['KUBECONFIG']));
    await finish(tester);
    await pumpUntil(tester, () => second.session.disposed);
  });

  // --- Proses sungguhan, HOME sementara ---------------------------------------

  test(
    'environment shell persis: variabel app yang dibuang tidak bocor',
    () async {
      const env = {'PATH': '/usr/bin:/bin', 'A': 'satu dua'};
      const inherited = {'PATH': '/x', 'HELM_KUBECONTEXT': 'lain', 'TMUX': '1'};
      final (exe, args) = exactEnvironmentCommand(
        '/usr/bin/printenv',
        const [],
        env,
        inherited: inherited,
      );
      expect(args.join(' '), isNot(contains('satu dua')));
      // Seperti flutter_pty: menambah di atas environment app.
      final r = await Process.run(
        exe,
        args,
        environment: {...inherited, ...env},
        includeParentEnvironment: false,
      );
      expect(const LineSplitter().convert(r.stdout as String).toSet(), {
        'PATH=/usr/bin:/bin',
        'A=satu dua',
      });
    },
  );

  test('zsh sungguhan sampai ke "dijamin", dan berhenti oleh SIGHUP', () async {
    api = await FakeKubeApi.start();
    final text = 'current-context: "x"\n';
    final overlay = File('${lab.root.path}/overlay')..writeAsStringSync(text);
    final launch = await kubectlShell(
      shell: '/bin/zsh',
      kubeconfigEnv: '${overlay.path}:${lab.root.path}/config',
      home: lab.home,
      contextText: text,
      environment: {'PATH': '/usr/bin:/bin', 'TERM': 'xterm-256color'},
      base: lab.work,
    );
    late Process process;
    int? code;
    final session = LocalTerminalSession(
      launch: LocalLaunch(
        executable: launch.executable,
        arguments: launch.args,
        environment: launch.env,
        start: (
          exe, {
          arguments = const [],
          workingDirectory,
          environment,
          rows = 25,
          columns = 80,
        }) => _ProcessPty(process = _started!, exe, arguments),
        onInput: (data) {
          launch.onInput(data);
          return true;
        },
        onOsc: launch.onOsc,
        onExit: (c, _) => code = c,
      ),
    )..start();
    final (exe, args) = exactEnvironmentCommand(
      launch.executable,
      launch.args,
      launch.env,
    );
    _started = await Process.start(
      exe,
      args,
      environment: launch.env,
      workingDirectory: lab.home,
      // Sesi sendiri: shell interaktif tidak boleh merebut terminal penguji.
      mode: ProcessStartMode.detachedWithStdio,
    );
    session.terminal.resize(80, 24);
    Future<void> until(ShellState s) async {
      final sw = Stopwatch()..start();
      while (launch.state.value != s) {
        if (sw.elapsed.inSeconds > 15) fail('tidak sampai ke $s');
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    await until(ShellState.guaranteed);
    session.terminal.textInput('printenv KUBECONFIG\n');
    expect(launch.state.value, ShellState.running);
    await until(ShellState.guaranteed);
    expect(
      session.terminal.buffer.getText().replaceAll('\n', ''),
      contains(overlay.path),
    );
    Process.killPid(process.pid); // SIGTERM, diabaikan shell interaktif
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(code, isNull);
    await session.close(grace: const Duration(seconds: 10));
    expect(code, isNotNull);
    await launch.dispose();
    await api.close();
  }, skip: Platform.isMacOS ? false : 'butuh /bin/zsh');
}

Process? _started;

/// Proses lewat pipa sebagai [FakePty]; shell-nya tetap interaktif (`-i`).
class _ProcessPty extends FakePty {
  _ProcessPty(this.process, String exe, List<String> args)
    : super(exe, args, const {}, null);

  final Process process;
  final _ended = Completer<int>();

  /// Proses terlepas tidak melaporkan kode keluar: mati = keluarannya habis.
  @override
  Stream<Uint8List> get output => process.stdout.transform(
    StreamTransformer.fromHandlers(
      handleData: (d, sink) => sink.add(Uint8List.fromList(d)),
      handleDone: (sink) => _ended.complete(0),
    ),
  );
  @override
  Future<int> get exitCode => _ended.future;
  @override
  void write(Uint8List data) => process.stdin.add(data);
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) =>
      Process.killPid(process.pid, signal);
}
