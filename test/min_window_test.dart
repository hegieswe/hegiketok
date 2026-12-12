// Pada ukuran jendela terkecil (800×520, lihat MainFlutterWindow.swift) tidak
// boleh ada layar yang meluber — termasuk dengan sidebar & tab terbuka.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/terminal/terminal_tab.dart';
import 'package:nexus_term/src/features/workspace/split_tab.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';

import 'support/app_harness.dart';
import 'support/demo_panels.dart';
import 'support/demo_sessions.dart';

const _w = 800.0, _h = 520.0;

void main() {
  test('batas ukuran jendela di sisi macOS = yang diuji di sini', () {
    final swift =
        File('macos/Runner/MainFlutterWindow.swift').readAsStringSync();
    expect(swift, contains('contentMinSize = NSSize(width: 800, height: 520)'));
  });

  testWidgets('beranda, palet, pengaturan, editor host', (tester) async {
    await pumpWorkspace(tester, width: _w, height: _h);
    expect(tester.takeException(), isNull, reason: 'beranda');

    await pressChord(tester, LogicalKeyboardKey.keyK);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: 'palet');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await pressChord(tester, LogicalKeyboardKey.comma);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: 'pengaturan');
    await tester.scrollUntilVisible(
      find.text('⌘J'),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('Pindah antara dock dan tabel cluster'), findsOneWidget);
    await pressChord(tester, LogicalKeyboardKey.comma);
    await tester.pumpAndSettle();

    await pressChord(tester, LogicalKeyboardKey.keyN);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: 'editor host');
    // Tombol aksi editor tetap di dalam layar.
    expect(tester.getRect(find.text('Simpan')).bottom, lessThan(_h));
    await tester.tap(find.text('SSH Key'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: 'editor host (SSH key)');
  });

  testWidgets('workspace: sesi SSH (tersambung/gagal/menyambung) + sidebar',
      (tester) async {
    final hosts = {for (final h in sampleHosts()) h.id: h};
    final web = hosts['web1']!, db = hosts['db']!, k8s = hosts['k8s']!;
    await pumpWorkspace(tester, width: _w, height: _h, settle: false, tabs: [
      InitialWorkspaceTab(
          TerminalTab(DemoConnectedSsh(demoCreds(web),
              label: web.label, persistent: true)),
          hostId: web.id),
      InitialWorkspaceTab(
          TerminalTab(demoFailedSsh(demoCreds(db), label: db.label)),
          hostId: db.id),
      InitialWorkspaceTab(
          TerminalTab(demoConnectingSsh(demoCreds(k8s), label: k8s.label)),
          hostId: k8s.id),
    ]);
    expect(tester.takeException(), isNull, reason: 'tersambung');
    for (final (n, what) in [(2, 'gagal'), (3, 'menyambung')]) {
      await pressChord(tester, LogicalKeyboardKey(0x30 + n));
      await settleBriefly(tester);
      expect(tester.takeException(), isNull, reason: what);
    }
    await unmountWorkspace(tester);
  });

  testWidgets('workspace: split kiri|kanan dan atas/bawah', (tester) async {
    for (final axis in Axis.values) {
      final hosts = {for (final h in sampleHosts()) h.id: h};
      final a = hosts['web1']!, b = hosts['web2']!;
      await pumpWorkspace(tester, width: _w, height: _h, settle: false, tabs: [
        InitialWorkspaceTab(
            SplitTab(
              TerminalTab(DemoConnectedSsh(demoCreds(a), label: a.label)),
              TerminalTab(DemoConnectedSsh(demoCreds(b), label: b.label)),
              direction: axis,
            ),
            hostId: a.id),
      ]);
      expect(tester.takeException(), isNull, reason: 'split $axis');
      await unmountWorkspace(tester);
    }
  });

  testWidgets('panel server', (tester) async {
    final panels = {
      'info': demoServerInfoTab(),
      'docker': demoDockerTab(),
      'services': demoServicesTab(),
      'cron': demoCronTab(),
      'users': demoUsersTab(),
      'sftp': demoSftpTab(),
    };
    await pumpWorkspace(tester, width: _w, height: _h, settle: false, tabs: [
      for (final t in panels.values) InitialWorkspaceTab(t, hostId: 'web1'),
    ]);
    var i = 0;
    for (final name in panels.keys) {
      i++;
      await pressChord(tester, LogicalKeyboardKey(0x30 + i));
      await settleBriefly(tester);
      expect(tester.takeException(), isNull, reason: name);
    }
    await unmountWorkspace(tester);
  });
}
