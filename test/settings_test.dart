// Pengaturan: tema terminal per mode app, katalog tema, dan panel Pengaturan.
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/settings/settings_providers.dart';
import 'package:nexus_term/src/features/settings/terminal_themes.dart';
import 'package:nexus_term/src/features/terminal/terminal_tab.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

import 'support/app_harness.dart';
import 'support/demo_sessions.dart';

double _contrast(Color a, Color b) {
  final la = a.computeLuminance(), lb = b.computeLuminance();
  final hi = la > lb ? la : lb, lo = la > lb ? lb : la;
  return (hi + 0.05) / (lo + 0.05);
}

Future<ProviderContainer> _container(Map<String, Object> values) async {
  SharedPreferences.setMockInitialValues(values);
  final prefs = await SharedPreferences.getInstance();
  final c = ProviderContainer(
      overrides: [sharedPrefsProvider.overrideWithValue(prefs)]);
  addTearDown(c.dispose);
  return c;
}

void main() {
  group('katalog tema terminal', () {
    test('nama unik; tema bawaan gelap & terang ada di katalog', () {
      final names = kTerminalThemes.map((t) => t.name).toList();
      expect(names.toSet(), hasLength(names.length));
      expect(names, contains(kDefaultThemeName));
      expect(names, contains(kDefaultLightThemeName));
      expect(themeByName(kDefaultThemeName).isLight, isFalse);
      expect(themeByName(kDefaultLightThemeName).isLight, isTrue);
    });

    test('ada pilihan untuk kedua mode', () {
      expect(kTerminalThemes.where((t) => t.isLight).length,
          greaterThanOrEqualTo(3));
      expect(kTerminalThemes.where((t) => !t.isLight).length,
          greaterThanOrEqualTo(3));
    });

    test('teks utama terbaca di atas latarnya (semua tema)', () {
      for (final t in kTerminalThemes) {
        expect(_contrast(t.foreground, t.background), greaterThan(3.5),
            reason: '${t.name}: teks vs latar');
        expect(_contrast(t.theme.cursor, t.background), greaterThan(1.5),
            reason: '${t.name}: kursor vs latar');
      }
    });

    test('themeByName: nama tak dikenal → cadangan, lalu bawaan', () {
      expect(themeByName('Dracula').name, 'Dracula');
      expect(themeByName('tidak-ada').name, kDefaultThemeName);
      expect(themeByName('tidak-ada', fallback: 'Nord').name, 'Nord');
      expect(themeByName('tidak-ada', fallback: 'juga-tidak-ada').name,
          kDefaultThemeName);
    });
  });

  group('tema terminal per mode app', () {
    test('bawaan: gelap → HegiKetok Dark, terang → HegiKetok Light', () {
      const s = AppSettings();
      expect(s.terminalPresetFor(Brightness.dark).name, kDefaultThemeName);
      expect(
          s.terminalPresetFor(Brightness.light).name, kDefaultLightThemeName);
    });

    test('nama tersimpan yang sudah tidak ada jatuh ke bawaan mode-nya', () {
      const s = AppSettings(themeName: 'hilang', lightThemeName: 'hilang');
      expect(s.terminalPresetFor(Brightness.dark).name, kDefaultThemeName);
      expect(
          s.terminalPresetFor(Brightness.light).name, kDefaultLightThemeName);
    });

    test('pilihan lama (hanya themeName) tetap dipakai untuk mode gelap',
        () async {
      final c = await _container({'themeName': 'Nord'});
      final s = c.read(settingsProvider);
      expect(s.terminalThemeFor(Brightness.dark), 'Nord');
      expect(s.terminalThemeFor(Brightness.light), kDefaultLightThemeName);
    });

    test('setTheme menyimpan per mode tanpa mengubah mode lain', () async {
      final c = await _container({});
      final n = c.read(settingsProvider.notifier);
      n.setTheme('Solarized Light', forMode: Brightness.light);
      n.setTheme('Dracula', forMode: Brightness.dark);
      var s = c.read(settingsProvider);
      expect(s.terminalThemeFor(Brightness.light), 'Solarized Light');
      expect(s.terminalThemeFor(Brightness.dark), 'Dracula');

      // Boleh memilih tema gelap untuk mode terang.
      n.setTheme('Nord', forMode: Brightness.light);
      s = c.read(settingsProvider);
      expect(s.terminalThemeFor(Brightness.light), 'Nord');
      expect(s.terminalThemeFor(Brightness.dark), 'Dracula');

      // Tersimpan permanen.
      final prefs = c.read(sharedPrefsProvider);
      expect(prefs.getString('lightThemeName'), 'Nord');
      expect(prefs.getString('themeName'), 'Dracula');
    });
  });

  group('panel Pengaturan', () {
    AppSettings settingsOf(WidgetTester tester) =>
        ProviderScope.containerOf(tester.element(find.byType(WorkspaceScreen)))
            .read(settingsProvider);

    Future<void> openSettings(WidgetTester tester) async {
      await pressChord(tester, LogicalKeyboardKey.comma);
      await tester.pumpAndSettle();
    }

    testWidgets('berjudul Pengaturan dan memuat tiap bagian', (tester) async {
      await pumpWorkspace(tester, height: 900);
      await openSettings(tester);
      expect(find.text('Pengaturan'), findsOneWidget);
      for (final section in ['TAMPILAN', 'TERMINAL']) {
        expect(find.text(section), findsOneWidget);
      }
      // Bagian bawah dibangun malas → gulir sampai ketemu.
      final list = find.descendant(
          of: find.byType(Drawer), matching: find.byType(Scrollable));
      for (final section in [
        'KEAMANAN',
        'DATA',
        'PINTASAN KEYBOARD',
        'APLIKASI',
      ]) {
        await tester.scrollUntilVisible(find.text(section), 200,
            scrollable: list);
        expect(find.text(section), findsOneWidget);
      }
    });

    testWidgets('mode gelap: memilih tema hanya mengubah pilihan mode gelap',
        (tester) async {
      await pumpWorkspace(tester, theme: 'dark', height: 1000);
      await openSettings(tester);
      expect(find.textContaining('Tema untuk mode gelap'), findsOneWidget);

      await tester.tap(find.text('Dracula'));
      await tester.pumpAndSettle();
      final s = settingsOf(tester);
      expect(s.themeName, 'Dracula');
      expect(s.lightThemeName, kDefaultLightThemeName);
    });

    testWidgets('mode terang: tema terang didahulukan dan disimpan terpisah',
        (tester) async {
      await pumpWorkspace(tester, theme: 'light', height: 1000);
      await openSettings(tester);
      expect(find.textContaining('Tema untuk mode terang'), findsOneWidget);

      // Urutan: tema terang lebih dulu daripada tema gelap.
      final lightTop = tester.getTopLeft(find.text('Solarized Light')).dy;
      final darkTop = tester.getTopLeft(find.text('Dracula')).dy;
      expect(lightTop, lessThan(darkTop));

      await tester.tap(find.text('Solarized Light'));
      await tester.pumpAndSettle();
      final s = settingsOf(tester);
      expect(s.lightThemeName, 'Solarized Light');
      expect(s.themeName, kDefaultThemeName);
    });

    testWidgets('mengganti mode tema lewat sakelar', (tester) async {
      await pumpWorkspace(tester, theme: 'dark', height: 900);
      await openSettings(tester);
      await tester.tap(find.text('Terang'));
      await tester.pumpAndSettle();
      expect(settingsOf(tester).themeMode, ThemeMode.light);
      expect(find.textContaining('Tema untuk mode terang'), findsOneWidget);
      await tester.tap(find.text('Sistem'));
      await tester.pumpAndSettle();
      expect(settingsOf(tester).themeMode, ThemeMode.system);
    });
  });

  group('terminal mengikuti mode app', () {
    Color terminalBackground(WidgetTester tester) =>
        tester.widget<TerminalView>(find.byType(TerminalView)).theme.background;

    for (final (mode, expected) in [
      ('dark', kDefaultThemeName),
      ('light', kDefaultLightThemeName),
    ]) {
      testWidgets('mode $mode → $expected', (tester) async {
        await pumpWorkspace(tester, theme: mode, settle: false, tabs: [
          InitialWorkspaceTab(TerminalTab(DemoLocalSession())),
        ]);
        expect(terminalBackground(tester), themeByName(expected).background);
        await unmountWorkspace(tester);
      });
    }

    testWidgets('berganti mode saat terminal terbuka langsung mengganti tema',
        (tester) async {
      await pumpWorkspace(tester, theme: 'dark', settle: false, tabs: [
        InitialWorkspaceTab(TerminalTab(DemoLocalSession())),
      ]);
      expect(terminalBackground(tester),
          themeByName(kDefaultThemeName).background);

      ProviderScope.containerOf(tester.element(find.byType(WorkspaceScreen)))
          .read(settingsProvider.notifier)
          .setThemeMode(ThemeMode.light);
      await settleBriefly(tester);
      expect(terminalBackground(tester),
          themeByName(kDefaultLightThemeName).background);
      await unmountWorkspace(tester);
    });
  });
}
