// Panel Cron: kegagalan menulis tetap terbaca, juga bila barisnya sudah tidak
// digambar lagi, dan crontab lama bisa disalin. Servernya tiruan.
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/cron/cron_controller.dart';
import 'package:nexus_term/src/features/cron/cron_service.dart';
import 'package:nexus_term/src/features/cron/cron_view.dart';
import 'package:nexus_term/src/models/ssh_credentials.dart';

void main() {
  for (final width in [1000.0, 420.0]) {
    testWidgets('sambungan putus saat mengubah job (lebar $width)',
        (tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = Size(width, 600);
      addTearDown(tester.view.reset);
      const content = '0 1 * * * cadangan\n';
      var cut = false;
      final c = CronController(
        const SshCredentials(host: 'contoh', username: 'hegi'),
        exec: (cmd, input) async {
          if (cut) throw const CronUnanswered();
          final mark = RegExp(r'HEGI_CRON_\w+').firstMatch(cmd)![0]!;
          return (
            stdout: utf8.encode('$mark\n$content\n$mark 0\n'),
            stderr: utf8.encode('$mark\n'),
          );
        },
      );
      addTearDown(c.dispose);
      await c.refresh();
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: CronView(controller: c)),
      ));
      expect(find.text('cadangan'), findsOneWidget);
      cut = true;
      await tester.tap(find.text('Nonaktifkan'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 10));

      expect(find.textContaining('tidak bisa dipastikan'), findsOneWidget,
          reason: 'masih terbaca');
      expect(find.text('Sambungan ke server terputus.'), findsOneWidget);
      await tester.tap(find.byKey(const Key('cron.old.copy')));
      expect(copied, content);
      await tester.tap(find.text('Tutup'));
      await tester.pump();
      expect(find.byKey(const Key('cron.old')), findsNothing);
      await tester.pump(const Duration(seconds: 30));
      await tester.pump(const Duration(seconds: 1));
    });
  }

  testWidgets('pita crontab lama: byte bukan UTF-8, lalu simpanan berhasil, '
      'lalu gagal lagi', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(420, 600);
    addTearDown(tester.view.reset);
    final first = latin1.encode('0 1 * * * caf\xe9\n');
    var content = <int>[...first];
    List<int>? other; // disimpan orang lain tepat sesudah simpanan kita
    final c = CronController(
      const SshCredentials(host: 'contoh', username: 'hegi'),
      exec: (cmd, input) async {
        final mark = RegExp(r'HEGI_CRON_\w+').firstMatch(cmd)![0]!;
        final write = input.isNotEmpty;
        if (write) content = other ?? input.sublist(content.length);
        return (
          stdout: [
            ...utf8.encode(write ? '$mark\n\n$mark isi\n' : '$mark\n'),
            ...content,
            ...utf8.encode(write ? '\n$mark pasang 0 0\n' : '\n$mark 0\n'),
          ],
          stderr: utf8.encode('$mark\n'),
        );
      },
    );
    addTearDown(c.dispose);
    await c.refresh();
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: CronView(controller: c)),
    ));

    other = utf8.encode('0 9 * * * lain\n');
    expect(await c.addJob('@daily', 'x'), isNotNull);
    await tester.pump();
    expect(find.textContaining('belum pasti'), findsOneWidget);
    await tester.tap(find.byKey(const Key('cron.old.copy')));
    expect(copied, '0 1 * * * caf\xe9\n');

    other = null;
    expect(await c.addJob('@daily', 'y'), isNull);
    await tester.pump();
    expect(find.textContaining('belum pasti'), findsNothing);
    expect(find.textContaining('sudah diperiksa'), findsOneWidget);
    copied = null;
    await tester.tap(find.byKey(const Key('cron.old.copy')));
    expect(copied, '0 1 * * * caf\xe9\n');

    other = utf8.encode('0 8 * * * lain lagi\n');
    expect(await c.addJob('@daily', 'z'), isNotNull);
    await tester.pump();
    expect(find.textContaining('belum pasti'), findsOneWidget);
    await tester.tap(find.byKey(const Key('cron.old.copy')));
    await tester.pumpAndSettle();
    final items = find.byType(MenuItemButton);
    expect(items, findsNWidgets(2));
    await tester.tap(items.first);
    await tester.pumpAndSettle();
    expect(copied, '0 9 * * * lain\n@daily y\n');
    await tester.tap(find.byKey(const Key('cron.old.copy')));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(MenuItemButton).last);
    await tester.pumpAndSettle();
    expect(copied, '0 1 * * * caf\xe9\n');
    expect(tester.takeException(), isNull);
  });
}
