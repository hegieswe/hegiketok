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
}
