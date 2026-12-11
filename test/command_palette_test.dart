// Palet perintah (⌘K): penyaringan dan navigasi keyboard.
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/data/host_providers.dart';
import 'package:nexus_term/src/features/command_palette/command_palette.dart';
import 'package:nexus_term/src/models/ssh_host.dart';
import 'package:nexus_term/src/session/link_state.dart';

import 'support/app_harness.dart';
import 'support/fakes.dart';

class _Log {
  final List<String> ran = [];
  final List<SshHost> connected = [];

  List<PaletteCommand> get commands => [
        PaletteCommand(
            icon: Icons.terminal_rounded,
            label: 'Terminal lokal baru',
            keywords: 'local shell',
            shortcut: '⌘T',
            run: () => ran.add('local')),
        PaletteCommand(
            icon: Icons.add_rounded,
            label: 'Host baru…',
            shortcut: '⌘N',
            run: () => ran.add('host')),
        PaletteCommand(
            icon: Icons.tune_rounded,
            label: 'Pengaturan',
            keywords: 'settings',
            run: () => ran.add('settings')),
      ];
}

Future<_Log> _open(
  WidgetTester tester, {
  List<SshHost>? hosts,
  Map<String, HostLink> links = const {},
  double height = 800,
}) async {
  tester.view.physicalSize = ui.Size(1000, height);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final log = _Log();
  await tester.pumpWidget(ProviderScope(
    overrides: [
      hostRepositoryProvider.overrideWithValue(
          FakeHostRepository(hosts: hosts ?? sampleHosts())),
    ],
    child: MaterialApp(
      home: Scaffold(
        body: Consumer(
          builder: (context, ref, _) {
            ref.watch(hostsProvider); // muat daftar host lebih dulu
            return ElevatedButton(
              onPressed: () => showCommandPalette(
                context,
                onConnectHost: log.connected.add,
                commands: log.commands,
                hostLinks: links,
              ),
              child: const Text('open'),
            );
          },
        ),
      ),
    ),
  ));
  await tester.pumpAndSettle();
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return log;
}

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pumpAndSettle();
}

Future<void> _enter(WidgetTester tester) async {
  await tester.testTextInput.receiveAction(TextInputAction.done);
  await tester.pumpAndSettle();
}

bool _isOpen() => find.byKey(const Key('palette.search')).evaluate().isNotEmpty;

void main() {
  group('paletteMatches', () {
    test('query kosong selalu cocok', () {
      expect(paletteMatches('apa saja', ''), isTrue);
      expect(paletteMatches('apa saja', '   '), isTrue);
    });

    test('semua kata harus ada, urutan & huruf besar bebas', () {
      const hay = 'web-01 10.0.1.11 deploy prod web';
      expect(paletteMatches(hay, 'WEB'), isTrue);
      expect(paletteMatches(hay, 'prod web'), isTrue);
      expect(paletteMatches(hay, 'deploy  10.0'), isTrue);
      expect(paletteMatches(hay, 'prod db'), isFalse);
      expect(paletteMatches(hay, 'staging'), isFalse);
    });
  });

  group('tampilan awal', () {
    testWidgets('memuat host lalu aksi, dengan petunjuk pintasan',
        (tester) async {
      await _open(tester);
      expect(find.text('HOST'), findsOneWidget);
      expect(find.text('bastion'), findsOneWidget);
      // Aksi ada di bawah batas gulir (dibangun, belum terlihat).
      for (final t in ['AKSI', 'Terminal lokal baru', '⌘T', '⌘N']) {
        expect(find.text(t, skipOffstage: false), findsOneWidget, reason: t);
      }
      expect(find.text('11 hasil'), findsOneWidget); // 8 host + 3 aksi
      // Baris pertama terpilih sejak awal.
      expect(find.text('Sambungkan'), findsOneWidget);
    });

    testWidgets('lencana status mengikuti keadaan host', (tester) async {
      await _open(tester, links: {'web1': HostLink.connected});
      expect(find.byTooltip('Tersambung'), findsOneWidget);
      expect(find.byTooltip('Tidak ada sesi terbuka'), findsNWidgets(7));
    });

    testWidgets('tanpa host tersimpan: hanya aksi', (tester) async {
      await _open(tester, hosts: const []);
      expect(find.text('HOST'), findsNothing);
      expect(find.text('AKSI'), findsOneWidget);
      expect(find.text('3 hasil'), findsOneWidget);
    });
  });

  group('keyboard', () {
    testWidgets('Enter menjalankan baris pertama', (tester) async {
      final log = await _open(tester);
      await _enter(tester);
      expect(log.connected.single.id, 'bastion');
      expect(_isOpen(), isFalse);
    });

    testWidgets('↓ memilih baris berikutnya', (tester) async {
      final log = await _open(tester);
      await _key(tester, LogicalKeyboardKey.arrowDown);
      await _key(tester, LogicalKeyboardKey.arrowDown);
      await _enter(tester);
      expect(log.connected.single.id, 'web2');
    });

    testWidgets('↑ dari baris pertama melingkar ke aksi terakhir',
        (tester) async {
      final log = await _open(tester);
      await _key(tester, LogicalKeyboardKey.arrowUp);
      await _enter(tester);
      expect(log.connected, isEmpty);
      expect(log.ran, ['settings']);
    });

    testWidgets('↓ melewati batas host masuk ke aksi', (tester) async {
      final log = await _open(tester);
      for (var i = 0; i < 8; i++) {
        await _key(tester, LogicalKeyboardKey.arrowDown);
      }
      await _enter(tester);
      expect(log.ran, ['local']);
    });

    testWidgets('⌃N / ⌃P setara ↓ / ↑', (tester) async {
      final log = await _open(tester);
      Future<void> ctrl(LogicalKeyboardKey k) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(k);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
      }

      await ctrl(LogicalKeyboardKey.keyN);
      await ctrl(LogicalKeyboardKey.keyN);
      await ctrl(LogicalKeyboardKey.keyP);
      await _enter(tester);
      expect(log.connected.single.id, 'web1');
    });

    testWidgets('baris terpilih tetap terlihat saat daftar lebih panjang dari '
        'jendela', (tester) async {
      final log = await _open(tester, height: 420);
      for (var i = 0; i < 10; i++) {
        await _key(tester, LogicalKeyboardKey.arrowDown);
      }
      // Baris ke-11 (aksi terakhir) kini terpilih dan berada di dalam layar.
      final rect = tester.getRect(find.text('Pengaturan'));
      expect(rect.top, greaterThan(0));
      expect(rect.bottom, lessThan(420));
      await _enter(tester);
      expect(log.ran, ['settings']);
    });

    testWidgets('Esc menutup tanpa menjalankan apa pun', (tester) async {
      final log = await _open(tester);
      await _key(tester, LogicalKeyboardKey.escape);
      expect(_isOpen(), isFalse);
      expect(log.connected, isEmpty);
      expect(log.ran, isEmpty);
    });
  });

  group('menyaring', () {
    testWidgets('mengetik menyaring host & aksi, pilihan kembali ke atas',
        (tester) async {
      final log = await _open(tester);
      await _key(tester, LogicalKeyboardKey.arrowDown);
      await _key(tester, LogicalKeyboardKey.arrowDown);
      await tester.enterText(find.byKey(const Key('palette.search')), 'prod db');
      await tester.pumpAndSettle();
      expect(find.text('db-primary'), findsOneWidget);
      expect(find.text('web-01'), findsNothing);
      expect(find.text('AKSI'), findsNothing);
      expect(find.text('1 hasil'), findsOneWidget);
      await _enter(tester);
      expect(log.connected.single.id, 'db');
    });

    testWidgets('kata kunci tambahan ikut dicari', (tester) async {
      final log = await _open(tester);
      await tester.enterText(
          find.byKey(const Key('palette.search')), 'settings');
      await tester.pumpAndSettle();
      expect(find.text('Pengaturan'), findsOneWidget);
      expect(find.text('HOST'), findsNothing);
      await _enter(tester);
      expect(log.ran, ['settings']);
    });

    testWidgets('tanpa hasil → pesan jelas, Enter tidak berbuat apa-apa',
        (tester) async {
      final log = await _open(tester);
      await tester.enterText(
          find.byKey(const Key('palette.search')), 'tidak-ada-xyz');
      await tester.pumpAndSettle();
      expect(find.text('Tidak ada hasil untuk "tidak-ada-xyz"'),
          findsOneWidget);
      await _enter(tester);
      expect(_isOpen(), isTrue);
      expect(log.connected, isEmpty);
      expect(log.ran, isEmpty);
    });
  });

  group('mouse', () {
    testWidgets('klik baris menjalankannya', (tester) async {
      final log = await _open(tester);
      await tester.tap(find.text('staging-api'));
      await tester.pumpAndSettle();
      expect(log.connected.single.id, 'stg');
      expect(_isOpen(), isFalse);
    });

    testWidgets('klik aksi menjalankannya', (tester) async {
      final log = await _open(tester);
      // Aksi ada di bawah daftar host → gulir dulu sampai terlihat.
      await tester.ensureVisible(
          find.text('Host baru…', skipOffstage: false));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Host baru…'));
      await tester.pumpAndSettle();
      expect(log.ran, ['host']);
    });
  });
}
