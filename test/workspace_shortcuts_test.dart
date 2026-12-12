// Pintasan keyboard workspace dan perpindahan fokus antar-tab.
import 'dart:ui' show AppExitResponse;

import 'package:flutter/gestures.dart' show kMiddleMouseButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/terminal/terminal_tab.dart';
import 'package:nexus_term/src/features/workspace/split_tab.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:nexus_term/src/features/workspace/workspace_shortcuts.dart';
import 'package:nexus_term/src/session/terminal_session.dart';
import 'package:xterm/xterm.dart';

import 'support/app_harness.dart';
import 'support/demo_sessions.dart';

WorkspaceShortcut? _match(
  LogicalKeyboardKey logical, {
  PhysicalKeyboardKey physical = PhysicalKeyboardKey.keyA,
  bool meta = false,
  bool control = false,
  bool shift = false,
  bool alt = false,
}) =>
    matchWorkspaceShortcut(
      logical: logical,
      physical: physical,
      meta: meta,
      control: control,
      shift: shift,
      alt: alt,
    );

const _palette = 'Cari host, cluster, atau perintah…';

/// Sesi contoh: tiga tab SSH "tersambung" untuk host berbeda.
class _Tabs {
  _Tabs() {
    final hosts = {for (final h in sampleHosts()) h.id: h};
    for (final id in ['web1', 'web2', 'db']) {
      final h = hosts[id]!;
      final session = DemoConnectedSsh(demoCreds(h), label: h.label);
      sessions.add(session);
      tabs.add(InitialWorkspaceTab(TerminalTab(session), hostId: id));
    }
  }

  final List<TerminalSession> sessions = [];
  final List<InitialWorkspaceTab> tabs = [];

  Terminal terminal(int i) => sessions[i].terminal;
}

/// Tab yang sedang tampil = satu-satunya TerminalView yang tidak offstage.
Terminal _visibleTerminal(WidgetTester tester) =>
    tester.widget<TerminalView>(find.byType(TerminalView)).terminal;

void main() {
  group('matchWorkspaceShortcut', () {
    test('⌘ + huruf', () {
      WorkspaceCommand? cmd(LogicalKeyboardKey k) =>
          _match(k, meta: true)?.command;
      expect(cmd(LogicalKeyboardKey.keyK), WorkspaceCommand.palette);
      expect(cmd(LogicalKeyboardKey.keyT), WorkspaceCommand.newLocalTab);
      expect(cmd(LogicalKeyboardKey.keyN), WorkspaceCommand.newHost);
      expect(cmd(LogicalKeyboardKey.keyW), WorkspaceCommand.closeTab);
      expect(cmd(LogicalKeyboardKey.keyD), WorkspaceCommand.splitRight);
      expect(cmd(LogicalKeyboardKey.keyB), WorkspaceCommand.toggleSidebar);
      expect(cmd(LogicalKeyboardKey.comma), WorkspaceCommand.settings);
      expect(cmd(LogicalKeyboardKey.keyF), WorkspaceCommand.find);
    });

    test('⇧⌘D → split bawah; ⇧⌘ + huruf lain bukan pintasan', () {
      expect(_match(LogicalKeyboardKey.keyD, meta: true, shift: true),
          const WorkspaceShortcut(WorkspaceCommand.splitDown));
      expect(_match(LogicalKeyboardKey.keyK, meta: true, shift: true), isNull);
      expect(_match(LogicalKeyboardKey.keyW, meta: true, shift: true), isNull);
    });

    test('⌘1…⌘8 memilih tab; ⌘9 = tab terakhir (tombol fisik)', () {
      expect(
          _match(LogicalKeyboardKey.digit1,
              physical: PhysicalKeyboardKey.digit1, meta: true),
          const WorkspaceShortcut(WorkspaceCommand.selectTab, tabIndex: 0));
      expect(
          _match(LogicalKeyboardKey.digit8,
              physical: PhysicalKeyboardKey.digit8, meta: true),
          const WorkspaceShortcut(WorkspaceCommand.selectTab, tabIndex: 7));
      expect(
          _match(LogicalKeyboardKey.digit9,
              physical: PhysicalKeyboardKey.digit9, meta: true),
          const WorkspaceShortcut(WorkspaceCommand.selectTab,
              tabIndex: WorkspaceShortcut.lastTab));
      // Tata letak yang angkanya butuh Shift (mis. AZERTY): tombol logisnya
      // bukan angka, tetapi tombol fisiknya tetap baris angka.
      expect(
          _match(LogicalKeyboardKey.ampersand,
              physical: PhysicalKeyboardKey.digit1, meta: true),
          const WorkspaceShortcut(WorkspaceCommand.selectTab, tabIndex: 0));
    });

    test('pindah tab: ⌃Tab, ⌃⇧Tab, ⇧⌘], ⇧⌘[', () {
      expect(_match(LogicalKeyboardKey.tab, control: true)?.command,
          WorkspaceCommand.nextTab);
      expect(
          _match(LogicalKeyboardKey.tab, control: true, shift: true)?.command,
          WorkspaceCommand.previousTab);
      expect(
          _match(LogicalKeyboardKey.braceRight,
                  physical: PhysicalKeyboardKey.bracketRight,
                  meta: true,
                  shift: true)
              ?.command,
          WorkspaceCommand.nextTab);
      expect(
          _match(LogicalKeyboardKey.braceLeft,
                  physical: PhysicalKeyboardKey.bracketLeft,
                  meta: true,
                  shift: true)
              ?.command,
          WorkspaceCommand.previousTab);
    });

    test('tombol milik shell/teks tidak direbut', () {
      // Tanpa pengubah → ketikan biasa.
      expect(_match(LogicalKeyboardKey.keyK), isNull);
      expect(_match(LogicalKeyboardKey.tab), isNull);
      // ⌃ + huruf → milik shell (⌃K, ⌃W, ⌃D, ⌃B, ⌃T, ⌃N, ⌃F).
      for (final k in [
        LogicalKeyboardKey.keyK,
        LogicalKeyboardKey.keyW,
        LogicalKeyboardKey.keyD,
        LogicalKeyboardKey.keyB,
        LogicalKeyboardKey.keyT,
        LogicalKeyboardKey.keyN,
        LogicalKeyboardKey.keyF,
      ]) {
        expect(_match(k, control: true), isNull, reason: '⌃${k.keyLabel}');
        expect(_match(k, control: true, meta: true), isNull);
        expect(_match(k, alt: true), isNull, reason: '⌥${k.keyLabel}');
        expect(_match(k, alt: true, meta: true), isNull);
      }
      // ⌘ + tombol yang tidak dipetakan (salin/tempel, dsb.).
      expect(_match(LogicalKeyboardKey.keyC, meta: true), isNull);
      expect(_match(LogicalKeyboardKey.keyV, meta: true), isNull);
      expect(_match(LogicalKeyboardKey.keyA, meta: true), isNull);
      // ⌘Tab milik sistem; ⌥Tab bukan pintasan.
      expect(_match(LogicalKeyboardKey.tab, meta: true), isNull);
      expect(_match(LogicalKeyboardKey.tab, alt: true, control: true), isNull);
    });

    test('withShortcut menempelkan petunjuk', () {
      expect(withShortcut('Pengaturan', WorkspaceCommand.settings),
          'Pengaturan (⌘,)');
      for (final c in WorkspaceCommand.values) {
        expect(kShortcutLabels[c], isNotNull, reason: c.name);
      }
    });
  });

  group('pintasan di beranda', () {
    testWidgets('⌘K membuka palet walau tidak ada yang sedang fokus',
        (tester) async {
      await pumpWorkspace(tester);
      expect(find.byKey(const Key('palette.search')), findsNothing);

      await pressChord(tester, LogicalKeyboardKey.keyK);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('palette.search')), findsOneWidget);

      // ⌘K lagi saat palet terbuka tidak menumpuk palet kedua.
      await pressChord(tester, LogicalKeyboardKey.keyK);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('palette.search')), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('palette.search')), findsNothing);
    });

    testWidgets('tombol cari di bilah atas membuka palet', (tester) async {
      await pumpWorkspace(tester);
      expect(find.text(_palette), findsOneWidget); // teks di tombol
      await tester.tap(find.byKey(const Key('workspace.paletteButton')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('palette.search')), findsOneWidget);
    });

    testWidgets('⌘N membuka editor host; pintasan lain diam selama dialog',
        (tester) async {
      await pumpWorkspace(tester);
      await pressChord(tester, LogicalKeyboardKey.keyN);
      await tester.pumpAndSettle();
      expect(find.text('Host Baru'), findsOneWidget);

      // Di atas dialog: ⌘K, ⌘T, ⌘, tidak berlaku.
      await pressChord(tester, LogicalKeyboardKey.keyK);
      await pressChord(tester, LogicalKeyboardKey.keyT);
      await pressChord(tester, LogicalKeyboardKey.comma);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('palette.search')), findsNothing);
      expect(find.byType(TerminalView), findsNothing);
      expect(find.text('Host Baru'), findsOneWidget);
    });

    testWidgets('⌘, membuka lalu menutup pengaturan', (tester) async {
      await pumpWorkspace(tester);
      final scaffold = tester.state<ScaffoldState>(find.byType(Scaffold).first);
      expect(scaffold.isEndDrawerOpen, isFalse);
      await pressChord(tester, LogicalKeyboardKey.comma);
      await tester.pumpAndSettle();
      expect(scaffold.isEndDrawerOpen, isTrue);
      await pressChord(tester, LogicalKeyboardKey.comma);
      await tester.pumpAndSettle();
      expect(scaffold.isEndDrawerOpen, isFalse);
    });

    testWidgets('⌘F memindahkan fokus ke kolom cari host', (tester) async {
      await pumpWorkspace(tester);
      await pressChord(tester, LogicalKeyboardKey.keyF);
      await tester.pump();
      // Ketikan sekarang masuk ke kolom cari → daftar tersaring.
      tester.testTextInput.enterText('db-pri');
      await tester.pumpAndSettle();
      expect(find.text('db-primary'), findsOneWidget);
      expect(find.text('web-01'), findsNothing);
    });

    testWidgets('⌘T membuka terminal lokal; ⌘W menutupnya', (tester) async {
      await pumpWorkspace(tester);
      await pressChord(tester, LogicalKeyboardKey.keyT);
      await settleBriefly(tester);
      expect(find.byType(TerminalView), findsOneWidget);
      expect(focusedTerminal(tester), isNotNull,
          reason: 'tab baru langsung menerima ketikan');

      await pressChord(tester, LogicalKeyboardKey.keyW);
      await settleBriefly(tester);
      expect(find.byType(TerminalView), findsNothing);
      expect(find.text('Hosts'), findsOneWidget); // kembali ke beranda
      await unmountWorkspace(tester);
    });

    testWidgets('⌘W / ⌘1 tanpa tab tidak berbuat apa-apa', (tester) async {
      await pumpWorkspace(tester);
      await pressChord(tester, LogicalKeyboardKey.keyW);
      await pressChord(tester, LogicalKeyboardKey.digit1);
      await pressChord(tester, LogicalKeyboardKey.keyD);
      await pressChord(tester, LogicalKeyboardKey.keyB);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Hosts'), findsOneWidget);
    });
  });

  group('tab & fokus', () {
    testWidgets('⌘1…⌘9 memilih tab dan fokus ikut pindah', (tester) async {
      final t = _Tabs();
      await pumpWorkspace(tester, tabs: t.tabs, settle: false);
      expect(_visibleTerminal(tester), t.terminal(0));
      expect(focusedTerminal(tester), t.terminal(0));

      await pressChord(tester, LogicalKeyboardKey.digit2);
      await settleBriefly(tester);
      expect(_visibleTerminal(tester), t.terminal(1));
      expect(focusedTerminal(tester), t.terminal(1));

      await pressChord(tester, LogicalKeyboardKey.digit9);
      await settleBriefly(tester);
      expect(_visibleTerminal(tester), t.terminal(2), reason: '⌘9 = terakhir');
      expect(focusedTerminal(tester), t.terminal(2));

      await pressChord(tester, LogicalKeyboardKey.digit1);
      await settleBriefly(tester);
      expect(focusedTerminal(tester), t.terminal(0));

      // Indeks di luar jangkauan diabaikan.
      await pressChord(tester, LogicalKeyboardKey.digit7);
      await settleBriefly(tester);
      expect(_visibleTerminal(tester), t.terminal(0));
      await unmountWorkspace(tester);
    });

    testWidgets('⌃Tab / ⌃⇧Tab / ⇧⌘] berputar antar-tab', (tester) async {
      final t = _Tabs();
      await pumpWorkspace(tester, tabs: t.tabs, settle: false);
      const ctrl = [LogicalKeyboardKey.controlLeft];
      const ctrlShift = [
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.shiftLeft,
      ];

      await pressChord(tester, LogicalKeyboardKey.tab, modifiers: ctrl);
      await settleBriefly(tester);
      expect(_visibleTerminal(tester), t.terminal(1));

      await pressChord(tester, LogicalKeyboardKey.tab, modifiers: ctrlShift);
      await pressChord(tester, LogicalKeyboardKey.tab, modifiers: ctrlShift);
      await settleBriefly(tester);
      expect(_visibleTerminal(tester), t.terminal(2), reason: 'melingkar');

      await pressChord(tester, LogicalKeyboardKey.bracketRight, modifiers: [
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.shiftLeft,
      ]);
      await settleBriefly(tester);
      expect(_visibleTerminal(tester), t.terminal(0));
      expect(focusedTerminal(tester), t.terminal(0));

      // ⌃Tab tidak sampai ke terminal sebagai ketikan.
      await unmountWorkspace(tester);
    });

    testWidgets('klik tab memindahkan fokus ke terminal tab itu',
        (tester) async {
      final t = _Tabs();
      await pumpWorkspace(tester, tabs: t.tabs, settle: false);
      await tester.tap(find.text('db-primary').last);
      await settleBriefly(tester);
      expect(_visibleTerminal(tester), t.terminal(2));
      expect(focusedTerminal(tester), t.terminal(2));
      await unmountWorkspace(tester);
    });

    testWidgets('fokus kembali ke terminal setelah palet ditutup',
        (tester) async {
      final t = _Tabs();
      await pumpWorkspace(tester, tabs: t.tabs, settle: false);
      await pressChord(tester, LogicalKeyboardKey.keyK);
      await settleBriefly(tester);
      expect(find.byKey(const Key('palette.search')), findsOneWidget);
      expect(focusedTerminal(tester), isNull);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settleBriefly(tester);
      expect(find.byKey(const Key('palette.search')), findsNothing);
      expect(focusedTerminal(tester), t.terminal(0));
      await unmountWorkspace(tester);
    });

    testWidgets('⌘W menutup tab aktif; tab di sebelahnya jadi aktif & fokus',
        (tester) async {
      final t = _Tabs();
      await pumpWorkspace(tester, tabs: t.tabs, settle: false);
      // Judul host muncul di sidebar (1x) + di tab-nya (1x).
      expect(find.text('web-01'), findsNWidgets(2));
      await pressChord(tester, LogicalKeyboardKey.keyW);
      await settleBriefly(tester);
      expect(find.text('web-01'), findsOneWidget, reason: 'tabnya tertutup');
      expect(find.text('web-02'), findsNWidgets(2));
      expect(find.text('db-primary'), findsNWidgets(2));
      expect(_visibleTerminal(tester), t.terminal(1));
      expect(focusedTerminal(tester), t.terminal(1));
      await unmountWorkspace(tester);
    });

    testWidgets('menutup tab di KIRI tab aktif tidak mengganti tab yang tampil',
        (tester) async {
      final t = _Tabs();
      await pumpWorkspace(tester, tabs: t.tabs, settle: false);
      await pressChord(tester, LogicalKeyboardKey.digit2);
      await settleBriefly(tester);
      expect(_visibleTerminal(tester), t.terminal(1));

      // Klik-tengah pada tab pertama menutupnya.
      await tester.tap(find.text('web-01').last, buttons: kMiddleMouseButton);
      await settleBriefly(tester);
      expect(find.text('web-01'), findsOneWidget, reason: 'tabnya tertutup');
      expect(_visibleTerminal(tester), t.terminal(1),
          reason: 'tab yang sedang dilihat tidak boleh berganti');
      await unmountWorkspace(tester);
    });

    testWidgets('state tampilan ikut tab-nya saat tab lain ditutup',
        (tester) async {
      final t = _Tabs();
      await pumpWorkspace(tester, tabs: t.tabs, settle: false);
      // Buka pencarian (⌘F) di tab kedua.
      await pressChord(tester, LogicalKeyboardKey.digit2);
      await settleBriefly(tester);
      await pressChord(tester, LogicalKeyboardKey.keyF);
      await settleBriefly(tester);
      expect(find.text('Cari di terminal…'), findsOneWidget);

      // Tutup tab pertama → tab kedua bergeser posisi, bilah carinya tetap.
      await tester.tap(find.text('web-01').last, buttons: kMiddleMouseButton);
      await settleBriefly(tester);
      expect(_visibleTerminal(tester), t.terminal(1));
      expect(find.text('Cari di terminal…'), findsOneWidget);
      await unmountWorkspace(tester);
    });

    testWidgets('⌘B menyembunyikan/menampilkan daftar host', (tester) async {
      final t = _Tabs();
      await pumpWorkspace(tester, tabs: t.tabs, settle: false);
      // Di sidebar + di tab → dua kali.
      expect(find.text('staging-api'), findsOneWidget);
      await pressChord(tester, LogicalKeyboardKey.keyB);
      await settleBriefly(tester);
      expect(find.text('staging-api'), findsNothing);
      await pressChord(tester, LogicalKeyboardKey.keyB);
      await settleBriefly(tester);
      expect(find.text('staging-api'), findsOneWidget);
      await unmountWorkspace(tester);
    });
  });

  testWidgets('galat saat menutup tidak menahan app tetap terbuka',
      (tester) async {
    for (final fail in [
      () => Future<void>.error(StateError('rahasia')),
      () => throw StateError('rahasia'),
    ]) {
      await pumpWorkspace(tester, closeForExit: fail);
      expect(await tester.binding.handleRequestAppExit(),
          AppExitResponse.exit);
      await unmountWorkspace(tester);
    }
  });

  group('panel Pengaturan terbuka', () {
    Finder terminals() => find.byType(TerminalView, skipOffstage: false);

    Future<ScaffoldState> openSettings(WidgetTester tester) async {
      await pressChord(tester, LogicalKeyboardKey.comma);
      await settleBriefly(tester);
      final s = tester.state<ScaffoldState>(find.byType(Scaffold).first);
      expect(s.isEndDrawerOpen, isTrue);
      return s;
    }

    for (final (name, key) in [
      ('⌘W', LogicalKeyboardKey.keyW),
      ('⌘,', LogicalKeyboardKey.comma),
    ]) {
      testWidgets('$name menutup panelnya, bukan sesi di belakangnya',
          (tester) async {
        final t = _Tabs();
        await pumpWorkspace(tester, tabs: t.tabs, settle: false);
        final s = await openSettings(tester);
        await pressChord(tester, key);
        await settleBriefly(tester);
        expect(s.isEndDrawerOpen, isFalse);
        expect(find.text('web-01'), findsNWidgets(2), reason: 'tab tetap ada');
        expect(_visibleTerminal(tester), t.terminal(0));
        // Panelnya sudah tertutup: ⌘W kembali menutup tab.
        await pressChord(tester, LogicalKeyboardKey.keyW);
        await settleBriefly(tester);
        expect(find.text('web-01'), findsOneWidget);
        await unmountWorkspace(tester);
      });
    }

    testWidgets('⌘W tidak menutup split di belakangnya', (tester) async {
      final t = _Tabs();
      await pumpWorkspace(tester, settle: false, tabs: [
        InitialWorkspaceTab(SplitTab(t.tabs[0].tab, t.tabs[1].tab)),
      ]);
      await settleBriefly(tester);
      final s = await openSettings(tester);
      await pressChord(tester, LogicalKeyboardKey.keyW);
      await settleBriefly(tester);
      expect(s.isEndDrawerOpen, isFalse);
      expect(terminals(), findsNWidgets(2));
      await unmountWorkspace(tester);
    });

    testWidgets('pintasan tab dan panel lain diam', (tester) async {
      final t = _Tabs();
      await pumpWorkspace(tester, tabs: t.tabs, settle: false);
      final s = await openSettings(tester);
      const meta = LogicalKeyboardKey.metaLeft;
      const shift = LogicalKeyboardKey.shiftLeft;
      const ctrl = LogicalKeyboardKey.controlLeft;
      for (final (key, mods) in [
        (LogicalKeyboardKey.keyD, [meta]),
        (LogicalKeyboardKey.keyD, [meta, shift]),
        (LogicalKeyboardKey.digit2, [meta]),
        (LogicalKeyboardKey.digit9, [meta]),
        (LogicalKeyboardKey.tab, [ctrl]),
        (LogicalKeyboardKey.tab, [ctrl, shift]),
        (LogicalKeyboardKey.bracketRight, [meta, shift]),
        (LogicalKeyboardKey.keyT, [meta]),
        (LogicalKeyboardKey.keyB, [meta]),
        (LogicalKeyboardKey.keyF, [meta]),
      ]) {
        await pressChord(tester, key, modifiers: mods);
        await settleBriefly(tester);
        expect(s.isEndDrawerOpen, isTrue, reason: key.keyLabel);
        expect(_visibleTerminal(tester), t.terminal(0), reason: key.keyLabel);
        expect(terminals(), findsOneWidget, reason: key.keyLabel);
        expect(find.text('staging-api'), findsOneWidget, reason: 'sidebar');
      }
      await unmountWorkspace(tester);
    });
  });

  group('split', () {
    testWidgets('⌘D memecah tab; panel BARU yang menerima ketikan',
        (tester) async {
      await pumpWorkspace(tester);
      await pressChord(tester, LogicalKeyboardKey.keyT);
      await settleBriefly(tester);
      final first = _visibleTerminal(tester);

      await pressChord(tester, LogicalKeyboardKey.keyD);
      await settleBriefly(tester);
      expect(find.byType(TerminalView), findsNWidgets(2));
      final focused = focusedTerminal(tester);
      expect(focused, isNotNull);
      expect(focused, isNot(first), reason: 'fokus di panel baru');

      // ⌘W menutup panel yang difokus saja → kembali satu panel (yang lama).
      await pressChord(tester, LogicalKeyboardKey.keyW);
      await settleBriefly(tester);
      expect(find.byType(TerminalView), findsOneWidget);
      expect(_visibleTerminal(tester), first);
      expect(focusedTerminal(tester), first);

      // ⌘W sekali lagi menutup tabnya.
      await pressChord(tester, LogicalKeyboardKey.keyW);
      await settleBriefly(tester);
      expect(find.byType(TerminalView), findsNothing);
      await unmountWorkspace(tester);
    });

    testWidgets('⇧⌘D memecah atas/bawah', (tester) async {
      await pumpWorkspace(tester);
      await pressChord(tester, LogicalKeyboardKey.keyT);
      await settleBriefly(tester);
      await pressChord(tester, LogicalKeyboardKey.keyD, modifiers: [
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.shiftLeft,
      ]);
      await settleBriefly(tester);
      final views = find.byType(TerminalView);
      expect(views, findsNWidgets(2));
      // Bertumpuk: panel kedua di bawah panel pertama.
      expect(tester.getTopLeft(views.at(1)).dy,
          greaterThan(tester.getTopLeft(views.at(0)).dy + 100));
      expect(tester.getTopLeft(views.at(1)).dx,
          tester.getTopLeft(views.at(0)).dx);
      await unmountWorkspace(tester);
    });

    testWidgets('klik panel lain memindahkan fokus; ⌘W menutup panel itu',
        (tester) async {
      final hosts = {for (final h in sampleHosts()) h.id: h};
      final a = DemoConnectedSsh(demoCreds(hosts['web1']!), label: 'web-01');
      final b = DemoConnectedSsh(demoCreds(hosts['web2']!), label: 'web-02');
      await pumpWorkspace(tester, settle: false, tabs: [
        InitialWorkspaceTab(SplitTab(TerminalTab(a), TerminalTab(b)),
            hostId: 'web1'),
      ]);
      // Awalnya panel terakhir yang fokus.
      expect(focusedTerminal(tester), b.terminal);

      await tester.tap(find.byType(TerminalView).first);
      await settleBriefly(tester);
      expect(focusedTerminal(tester), a.terminal);

      await pressChord(tester, LogicalKeyboardKey.keyW);
      await settleBriefly(tester);
      expect(find.byType(TerminalView), findsOneWidget);
      expect(_visibleTerminal(tester), b.terminal,
          reason: 'panel kiri (yang difokus) ditutup, kanan dipertahankan');
      await unmountWorkspace(tester);
    });
  });
}
