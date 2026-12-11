// Menu klik-kanan di terminal: salin, tempel, pilih semua, cari, bersihkan.
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/terminal/terminal_tab.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:xterm/xterm.dart';

import 'support/app_harness.dart';
import 'support/demo_sessions.dart';

class _Clipboard {
  String? copied;
  String? toPaste;

  void install(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      switch (call.method) {
        case 'Clipboard.setData':
          copied = (call.arguments as Map)['text'] as String?;
        case 'Clipboard.getData':
          return toPaste == null ? null : {'text': toPaste};
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
  }
}

Future<(DemoLocalSession, List<String>)> _open(WidgetTester tester) async {
  final session = DemoLocalSession();
  final sent = <String>[];
  session.terminal.onOutput = sent.add;
  await pumpWorkspace(tester, settle: false, tabs: [
    InitialWorkspaceTab(TerminalTab(session)),
  ]);
  return (session, sent);
}

Future<void> _rightClick(WidgetTester tester) async {
  await tester.tap(
    find.byType(TerminalView),
    buttons: kSecondaryMouseButton,
    kind: PointerDeviceKind.mouse,
  );
  await settleBriefly(tester);
}

Future<void> _choose(WidgetTester tester, String label) async {
  await tester.tap(find.text(label));
  await settleBriefly(tester);
}

void main() {
  testWidgets('klik kanan menampilkan menu dengan petunjuk pintasan',
      (tester) async {
    _Clipboard().install(tester);
    await _open(tester);
    expect(find.text('Tempel'), findsNothing);

    await _rightClick(tester);
    for (final label in [
      'Salin',
      'Tempel',
      'Pilih semua',
      'Cari…',
      'Bersihkan layar',
    ]) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(find.text('⌘C'), findsOneWidget);
    expect(find.text('⌃L'), findsOneWidget);

    // Esc menutup menu tanpa efek.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settleBriefly(tester);
    expect(find.text('Tempel'), findsNothing);
    await unmountWorkspace(tester);
  });

  testWidgets('Salin nonaktif tanpa seleksi; aktif setelah Pilih semua',
      (tester) async {
    final clip = _Clipboard()..install(tester);
    await _open(tester);

    await _rightClick(tester);
    await _choose(tester, 'Salin'); // nonaktif → tidak berbuat apa-apa
    expect(clip.copied, isNull);
    // Menu masih terbuka (butir nonaktif tidak menutupnya) → tutup dulu.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settleBriefly(tester);

    await _rightClick(tester);
    await _choose(tester, 'Pilih semua');
    await _rightClick(tester);
    await _choose(tester, 'Salin');
    expect(clip.copied, contains('flutter test'));
    expect(clip.copied, contains('All tests passed!'));
    await unmountWorkspace(tester);
  });

  testWidgets('Tempel mengirim isi clipboard ke sesi', (tester) async {
    final clip = _Clipboard()
      ..install(tester)
      ..toPaste = 'echo halo';
    final (_, sent) = await _open(tester);
    await _rightClick(tester);
    await _choose(tester, 'Tempel');
    expect(sent.join(), contains('echo halo'));
    expect(clip.copied, isNull);
    await unmountWorkspace(tester);
  });

  testWidgets('Tempel saat clipboard kosong tidak mengirim apa pun',
      (tester) async {
    _Clipboard().install(tester);
    final (_, sent) = await _open(tester);
    await _rightClick(tester);
    await _choose(tester, 'Tempel');
    expect(sent, isEmpty);
    expect(tester.takeException(), isNull);
    await unmountWorkspace(tester);
  });

  testWidgets('Cari… membuka bilah cari; Bersihkan layar mengirim ⌃L',
      (tester) async {
    _Clipboard().install(tester);
    final (_, sent) = await _open(tester);

    await _rightClick(tester);
    await _choose(tester, 'Cari…');
    expect(find.text('Cari di terminal…'), findsOneWidget);

    await _rightClick(tester);
    await _choose(tester, 'Bersihkan layar');
    expect(sent, contains('\x0c'));
    await unmountWorkspace(tester);
  });

  testWidgets('pintasan workspace tidak aktif selama menu terbuka',
      (tester) async {
    _Clipboard().install(tester);
    await _open(tester);
    await _rightClick(tester);
    await pressChord(tester, LogicalKeyboardKey.keyW);
    await settleBriefly(tester);
    // Tab tidak tertutup oleh ⌘W selagi menu di atasnya.
    expect(find.byType(TerminalView, skipOffstage: false), findsOneWidget);
    await unmountWorkspace(tester);
  });
}
