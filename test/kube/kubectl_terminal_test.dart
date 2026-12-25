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
import 'package:nexus_term/src/features/terminal/session_view.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:nexus_term/src/kube/exit_gate.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/kubectl_context.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/kube/shell_launch.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import 'package:xterm/xterm.dart';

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

  /// Alasan yang tidak sedang tampil sebagai pita.
  String? others(WidgetTester tester) {
    final f = find.ancestor(
      of: find.byKey(const Key('kube.band.more')),
      matching: find.byType(Tooltip),
    );
    return f.evaluate().isEmpty
        ? null
        : tester.widget<Tooltip>(f.first).message;
  }

  KubectlTerminalItem item() => dock.active! as KubectlTerminalItem;

  Future<void> start(
    WidgetTester tester, {
    String protection = 'careful',
    Map<String, Object> prefs = const {},
    String? namespace,
    String theme = 'dark',
    double width = 1280,
    double height = 800,
    String name = 'lab',
    Future<KubeconfigLoad> Function()? load,
  }) async {
    await tester.runAsync(() async {
      api = await FakeKubeApi.start();
      seedLab(api);
      tab = ClusterTab(
        await lab.sessionFor(api, name: name, namespace: namespace),
      );
    });
    dock = tab.dock;
    await pumpWorkspace(
      tester,
      settle: false,
      theme: theme,
      width: width,
      height: height,
      overrides: [
        kubectlHostProvider.overrideWithValue(lab.host),
        kubeconfigLoaderProvider.overrideWithValue(
          (_) =>
              load?.call() ??
              Future.value(KubeconfigLoad(contexts: [tab.session.context])),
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

  testWidgets('bash lama: Enter yang mendahului prompt menahan jaminannya, '
      'satu Enter di prompt kosong memulihkannya', (tester) async {
    await start(tester);
    final p = await open(tester);
    p.report('oldprompt');
    await pumpReal(tester, 5);
    expect(status(tester), '$promise lab/default');
    final t = item().shell!.terminal;
    t.textInput('sleep 1\r');
    p.report('run');
    t.textInput('(zsh)\r');
    p.report('oldprompt');
    await pumpReal(tester, 5);
    expect(status(tester), contains('tekan Enter di prompt kosong'));
    expect(shows(promise), isFalse);
    expect(item().needsCloseConfirm, isTrue);
    t.textInput('\r');
    p.report('oldprompt');
    await pumpReal(tester, 5);
    expect(status(tester), '$promise lab/default');
    await finish(tester);
  });

  // --- Tempelan ke program yang mungkin tidak membaca --------------------------

  final ask = find.byKey(const Key('kube.paste.dialog'));
  final send = find.byKey(const Key('kube.paste.send'));
  final trust = find.byKey(const Key('kube.paste.trust'));
  String lines(int bytes) => 'abcdefg\n' * (bytes ~/ 8);

  testWidgets('tempelan besar ke program yang berjalan: ditanya dulu, dikirim '
      'utuh atau tidak sama sekali', (tester) async {
    await start(tester);
    final p = await guaranteed(tester);
    final t = item().shell!.terminal;
    // Di prompt: shell membacanya, sebesar apa pun.
    final long = 'x' * 5000;
    t.paste(long);
    expect(p.input, long);
    t.textInput('\r');
    await pumpReal(tester, 5);
    expect(ask, findsNothing);
    var sent = p.input;

    // Beberapa tempelan kecil dijumlahkan; ketikan tidak.
    for (var i = 0; i < 200; i++) {
      t.textInput('tik ');
    }
    t.paste(lines(480));
    t.paste(lines(320));
    sent += 'tik ' * 200 + lines(800);
    await pumpReal(tester, 5);
    expect(ask, findsNothing);
    expect(p.input, sent);

    t.paste(lines(240));
    await pumpReal(tester, 20);
    expect(ask, findsOneWidget);
    expect(shows('kubectl logs -f'), isTrue);
    expect(shows('800 byte dari tempelan sebelumnya'), isTrue);
    expect(p.input, sent, reason: 'belum ada yang dikirim');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter); // bawaan: batal
    await pumpReal(tester, 20);
    expect(ask, findsNothing);
    expect(p.input, sent);
    expect(item().focusNode.hasFocus, isTrue);

    final big = lines(3200);
    t.paste(big);
    await pumpReal(tester, 20);
    expect(shows('Kirim tempelan 3,1 KB'), isTrue);
    await tester.tap(send);
    await pumpReal(tester, 20);
    sent += big;
    expect(p.input, sent);
    t.paste(big);
    await pumpReal(tester, 20);
    expect(ask, findsOneWidget, reason: 'persetujuannya untuk satu tempelan');

    await tester.tap(trust);
    await tester.pump();
    await tester.tap(send);
    await pumpReal(tester, 20);
    t.paste(big);
    await pumpReal(tester, 20);
    expect(ask, findsNothing);
    sent += big * 2;
    expect(p.input, sent);

    // Program berikutnya ditanyakan lagi.
    p.prompt();
    await pumpReal(tester, 5);
    t.textInput('sleep 9\r');
    t.paste(big);
    await pumpReal(tester, 20);
    expect(ask, findsOneWidget);
    await tester.tap(find.text('Batal'));
    await pumpReal(tester, 20);
    await finish(tester);
  });

  testWidgets('shell bersarang dan vim yang menunggu ketikan (bracketed '
      'paste) tidak ditanya, juga sesudah jaminannya hilang', (tester) async {
    await start(tester);
    final p = await guaranteed(tester);
    final t = item().shell!.terminal;
    t.textInput('zsh\r');
    p.out('\x1b[?2004h% ');
    await pumpReal(tester, 5);
    for (var i = 0; i < 3; i++) {
      t.paste(lines(3200));
    }
    p.report('changed');
    await pumpReal(tester, 5);
    t.paste(lines(3200));
    await pumpReal(tester, 5);
    expect(ask, findsNothing);
    expect(p.input.length, greaterThan(4 * 3200));

    // Perintah di dalam shell itu: ditanya lagi.
    p.out('\x1b[?2004l');
    await pumpReal(tester, 5);
    t.paste(lines(3200));
    await pumpReal(tester, 20);
    expect(ask, findsOneWidget);
    await tester.tap(find.text('Batal'));
    await pumpReal(tester, 20);
    await finish(tester);
  });

  testWidgets('selagi shell masih mulai: ditanya juga', (tester) async {
    await start(tester);
    final p = await open(tester);
    item().shell!.terminal.paste(lines(2000));
    await pumpReal(tester, 20);
    expect(ask, findsOneWidget);
    expect(p.input, isEmpty);
    await tester.tap(find.text('Batal'));
    await pumpReal(tester, 20);
    await finish(tester);
  });

  for (final (what, report) in [
    ('programnya selesai', (FakePty p) => p.prompt()),
    ('jaminannya hilang', (FakePty p) => p.report('changed')),
  ]) {
    testWidgets('$what selagi ditanya: tempelannya tidak dijalankan prompt',
        (tester) async {
      await start(tester);
      final p = await guaranteed(tester);
      final t = item().shell!.terminal;
      t.textInput('sleep 1\r');
      final sent = p.input;
      t.paste(lines(2000));
      await pumpReal(tester, 20);
      expect(ask, findsOneWidget);
      report(p);
      await pumpReal(tester, 5);
      await tester.tap(send);
      await pumpReal(tester, 20);
      expect(p.input, sent);
      expect(shows('tempelan tidak dikirim'), isTrue);
      t.textInput('ls');
      expect(p.input, '${sent}ls', reason: 'terminalnya tetap bisa dipakai');
      await finish(tester);
    });
  }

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
      expect(
        find.ancestor(of: find.text(why), matching: find.byTooltip(why)),
        findsOneWidget,
        reason: 'bisa terpotong: utuh di tooltip',
      );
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

  testWidgets('palet di Produksi: konfirmasi dulu, batal tidak membuka '
      'apa-apa', (tester) async {
    await start(tester, protection: 'production');
    for (final yes in [false, true]) {
      await palette(tester, 'terminal kubectl');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpReal(tester, 25);
      expect(shows('Ini cluster Produksi. Buka terminal kubectl?'), isTrue);
      expect(dock.items, isEmpty);
      expect(lab.contexts, isEmpty);
      await tester.tap(yes ? confirm : find.text('Batal'));
      await pumpReal(tester, 20);
    }
    await running(tester);
    expect(dock.active!.danger, isTrue);
    await finish(tester);
  });

  // --- Pilihan palet saat daftar cluster berubah -------------------------------

  /// Baris yang disorot di palet; null bila tidak ada.
  String? highlighted(WidgetTester tester) {
    final rows = find.byWidgetPredicate(
      (w) =>
          w is Container &&
          w.decoration is BoxDecoration &&
          (w.decoration! as BoxDecoration).color == AppTheme.accentSoft,
    );
    final texts = find.descendant(
      of: find.descendant(
        of: find
            .ancestor(
              of: find.byKey(const Key('palette.search')),
              matching: find.byType(CallbackShortcuts),
            )
            .first,
        matching: rows,
      ),
      matching: find.byType(Text),
    );
    return texts.evaluate().isEmpty
        ? null
        : tester.widget<Text>(texts.first).data;
  }

  KubeContext other(String name) => KubeContext(
    name: name,
    cluster: tab.session.context.cluster,
    user: tab.session.context.user,
    sourcePath: tab.session.context.sourcePath,
  );

  testWidgets('palet: cluster yang datang belakangan tidak memindahkan '
      'pilihan', (tester) async {
    final late_ = Completer<KubeconfigLoad>();
    await start(tester, prefs: {'kube.used': true}, load: () => late_.future);
    await palette(tester, 'kube lab');
    expect(highlighted(tester), 'Terminal kubectl: lab');

    // Cukup banyak untuk mendorong barisnya keluar dari layar palet.
    late_.complete(
      KubeconfigLoad(
        contexts: [for (var i = 0; i < 15; i++) other('lab-lain-$i')],
      ),
    );
    await pumpReal(tester, 10);
    expect(
      find.text('Buka cluster: lab-lain-0'),
      findsNothing,
      reason: 'daftar digulir ke pilihannya',
    );
    expect(highlighted(tester), 'Terminal kubectl: lab');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await running(tester);
    expect(dock.active!.title, 'Terminal lab/default');
    await finish(tester);
  });

  testWidgets('palet: pilihan yang hilang tidak digantikan; Enter diam sampai '
      'dipilih lagi', (tester) async {
    var names = ['lab-a', 'lab-b', 'lab-c'];
    await start(
      tester,
      prefs: {'kube.used': true},
      load: () async =>
          KubeconfigLoad(contexts: [for (final n in names) other(n)]),
    );
    await palette(tester, 'buka cluster lab');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await pumpReal(tester, 3);
    expect(highlighted(tester), 'Buka cluster: lab-b');

    Future<void> reload(List<String> next) async {
      names = next;
      await tester.runAsync(
        () => providers(tester).read(kubeconfigProvider.notifier).reload(),
      );
      await pumpReal(tester, 3);
    }

    await reload(['lab-b', 'lab-c', 'lab-a']);
    expect(highlighted(tester), 'Buka cluster: lab-b');
    await reload(['lab-a', 'lab-c']);
    expect(find.text('Buka cluster: lab-c'), findsOneWidget);
    expect(highlighted(tester), isNull);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await pumpReal(tester, 25);
    expect(find.byKey(const Key('palette.search')), findsOneWidget);
    expect(find.byType(ClusterView), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await pumpReal(tester, 3);
    expect(highlighted(tester), 'Buka cluster: lab-a');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await pumpReal(tester, 20);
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
    for (final t in [
      '--kubeconfig',
      'skrip',
      'kprod',
      'mengatur KUBECONFIG',
      'hanya diperiksa setiap kali prompt muncul',
      'perintah berikutnya sudah memakai yang baru',
      'tmux',
      'Buka terminal baru',
    ]) {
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

  testWidgets('Hanya-baca dipasang selagi terbuka: terkunci, keluaran tetap '
      'tampil; dilepas: bisa diketik lagi', (tester) async {
    await start(tester);
    final p = await guaranteed(tester);
    await setLevel(tester, ProtectionLevel.readOnly);
    await pumpReal(tester, 3);
    expect(locked, findsOneWidget);
    expect(shows('Cluster ini Hanya-baca'), isTrue);
    item().shell!.terminal.textInput('a\r');
    p.out('masih mengalir');
    await pumpReal(tester, 5);
    expect(p.input, isEmpty);
    expect(p.dead, isFalse);
    expect(item().shell!.terminal.buffer.getText(), contains('masih mengalir'));

    await setLevel(tester, ProtectionLevel.careful);
    await pumpReal(tester, 3);
    expect(locked, findsNothing);
    expect(p.input, isEmpty);
    item().shell!.terminal.textInput('b');
    expect(p.input, 'b');
    await finish(tester);
  });

  testWidgets('menjadi Produksi selagi terbuka: ditandai merah, tetap bisa '
      'dipakai', (tester) async {
    await start(tester);
    final p = await guaranteed(tester);
    expect(shows('PRODUKSI'), isFalse);
    await setLevel(tester, ProtectionLevel.production);
    await pumpReal(tester, 3);
    expect(dock.active!.danger, isTrue);
    final frame = find.byKey(const Key('kube.kubectl.frame'));
    expect(tester.widget<Container>(frame).foregroundDecoration, isNotNull);
    expect(
      find.descendant(of: frame, matching: find.text('PRODUKSI')),
      findsOneWidget,
    );
    expect(status(tester), '$promise lab/default');
    expect(locked, findsNothing);
    item().shell!.terminal.textInput('a');
    expect(p.input, 'a');
    await finish(tester);
  });

  testWidgets('balasan terminal dan laporan mouse: tidak melepas jaminan, dan '
      'dibuang selagi terkunci', (tester) async {
    await start(tester);
    final p = await guaranteed(tester);
    final terminal = item().shell!.terminal;
    Future<void> send() async {
      p.out('\x1b[6n');
      await pumpReal(tester, 5);
      for (final state in [
        TerminalMouseButtonState.down,
        TerminalMouseButtonState.up,
      ]) {
        terminal.mouseInput(
          TerminalMouseButton.left,
          state,
          const CellOffset(2, 1),
        );
      }
      await pumpReal(tester, 3);
    }

    p.out('\x1b[?1000h\x1b[?1006h');
    await pumpReal(tester, 5);
    await send();
    expect(
      p.input,
      matches(RegExp(r'^\x1b\[\d+;\d+R\x1b\[<0;.*M\x1b\[<0;.*m$')),
    );
    expect(item().guaranteed, isTrue);

    final before = p.input;
    await setReadOnly(tester, true);
    await send();
    expect(p.input, before);
    expect(item().guaranteed, isTrue);
    await setReadOnly(tester, false);
    await pumpReal(tester, 5);
    expect(p.input, before, reason: 'tidak dikirim belakangan');
    await finish(tester);
  });

  // --- Pita di dock yang rendah ------------------------------------------------

  for (final (width, height) in [(1280.0, 800.0), (800.0, 520.0)]) {
    for (final noKubectl in [false, true]) {
      testWidgets('dock rendah ${width.toInt()}x${height.toInt()}'
          '${noKubectl ? ', kubectl tidak ada' : ''}: satu pita, terminal '
          'tetap terlihat', (tester) async {
        final ns = 'tim-pembayaran-${'x' * 48}';
        if (noKubectl) lab.kubectl.deleteSync();
        await start(
          tester,
          protection: 'production',
          width: width,
          height: height,
          namespace: ns,
          name:
              'arn:aws:eks:ap-southeast-1:123456789012:cluster/'
              'bayar-utama',
        );
        await tester.tap(button);
        await pumpReal(tester, 20);
        await tester.tap(confirm);
        final p = await running(tester);
        p.prompt();
        await pumpReal(tester, 5);

        final bad = <String>[];
        Future<void> check(
          String what,
          Finder? band, {
          int others = 0,
          String? says,
        }) async {
          for (final h in [160.0, 240.0]) {
            dock.height = h;
            await pumpReal(tester, 3);
            final at = '$what di $h';
            if (tester.takeException() case final e?) {
              bad.add('$at: ${'$e'.split('\n').first}');
            }
            final size = tester.getSize(find.byType(SessionView)).height;
            if (size < 44) bad.add('$at: tinggi terminal $size');
            final all = [
              stale,
              locked,
              changed,
              missing,
              ended,
            ].where((f) => f.evaluate().isNotEmpty);
            if (all.length != (band == null ? 0 : 1) ||
                (band != null && band.evaluate().isEmpty)) {
              bad.add('$at: ${all.length} pita');
            }
            final more = find.byKey(const Key('kube.band.more'));
            if (more.evaluate().isEmpty
                ? others != 0
                : tester.widget<Text>(more).data != '+$others lagi') {
              bad.add('$at: alasan lain tidak terlihat');
            }
            if (says != null && find.byTooltip(says).evaluate().isEmpty) {
              bad.add('$at: alasan utuh tidak ada');
            }
          }
        }

        const readOnly =
            'Mode hanya-baca global aktif: terminal kubectl dinonaktifkan.';
        final extra = noKubectl ? 1 : 0;
        await check('biasa', noKubectl ? missing : null);
        await setReadOnly(tester, true);
        await check('terkunci', locked, others: extra, says: readOnly);
        await setReadOnly(tester, false);
        p.report('changed');
        await pumpReal(tester, 5);
        await check('berubah', changed, others: extra);
        await setReadOnly(tester, true);
        await check(
          'terkunci dan berubah',
          locked,
          others: 1 + extra,
          says: readOnly,
        );
        expect(status(tester), startsWith('Tidak dijamin lagi'));
        expect(dock.active!.title, startsWith('Tidak dijamin'));
        if (others(tester) case final text?) {
          expect(text, contains('bisa mengarah ke cluster lain'));
          if (noKubectl) expect(text, contains('tidak ditemukan di PATH'));
        }
        await setReadOnly(tester, false);
        final why = 'Alasan yang sangat panjang sekali. ' * 12;
        (lab.contexts.single.expired as ValueNotifier<String?>).value = why;
        await pumpReal(tester, 3);
        await check('konfigurasi lama', stale, others: extra, says: why);
        p.exit(0);
        await pumpReal(tester, 10);
        await check('berakhir', ended);
        expect(bad, isEmpty, reason: bad.join('\n'));
        await finish(tester);
      });
    }
  }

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

  for (final (name, hold) in [
    ('konteks disiapkan', (Future<void> Function() f) => lab.beforeContext = f),
    ('shell jadi', (Future<void> Function() f) => lab.afterShell = f),
  ]) {
    testWidgets('app ditutup selagi $name: tidak ada shell; bila batal, '
        'terminal baru berfungsi', (tester) async {
      final gate = Completer<void>();
      var reached = false;
      hold(() {
        reached = true;
        return gate.future;
      });
      await start(tester);
      await tester.tap(button);
      await pumpUntil(tester, () => reached, reason: name);
      var answered = false;
      unawaited(
        tester.binding.handleRequestAppExit().then((_) => answered = true),
      );
      await pumpReal(tester, 3);
      expect(answered, isFalse);
      expect(shows('App sedang ditutup'), isTrue);
      // Dibuka selagi ditutup: ditolak.
      lab
        ..beforeContext = null
        ..afterShell = null;
      await tester.tap(button);
      await pumpReal(tester, 5);
      gate.complete();
      await pumpUntil(tester, () => answered, reason: 'boleh berhenti');
      expect(lab.ptys, isEmpty);
      expect(lab.leftovers, isEmpty);
      expect(shows('App sedang ditutup'), isTrue);
      await tester.tap(button);
      await running(tester);
      await finish(tester);
    });
  }

  testWidgets('terminal sudah habis tetapi app masih ditutup: ditolak', (
    tester,
  ) async {
    await start(tester);
    final rest = Completer<bool>();
    unawaited(
      ExitGate.closing(const Duration(seconds: 4), () => rest.future),
    );
    await tester.tap(button);
    await pumpUntil(tester, () => ended.evaluate().isNotEmpty);
    expect(shows('App sedang ditutup'), isTrue);
    expect(lab.contexts, isEmpty);
    rest.complete(true);
    await pumpReal(tester, 3);
    await tester.tap(button);
    await running(tester);
    await finish(tester);
  });

  for (final whole in [true, false]) {
    testWidgets('${whole ? 'app' : 'tab'}: penutupan yang lewat batas waktu '
        'tidak menutup terminal yang dibuka sesudahnya', (tester) async {
      await start(tester);
      final old = await open(tester)
        ..stubborn = true;
      bool? done;
      unawaited(
        KubectlTerminalItem.closeAll(
          session: whole ? null : tab.session,
          limit: const Duration(milliseconds: 200),
        ).then((v) => done = v),
      );
      await tester.pump(const Duration(milliseconds: 250));
      expect(done, isFalse);
      expect(old.dead, isFalse);
      await tester.tap(button);
      final next = await running(tester, 2);
      await pumpUntil(tester, () => old.dead, reason: 'yang lama berhenti');
      await pumpReal(tester, 30);
      expect(next.signals, isEmpty);
      expect(next.dead, isFalse);
      await finish(tester);
    });
  }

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
          ackRead = false,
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
