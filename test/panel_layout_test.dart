// Tata letak panel server & bilah tab: aksi header rata kanan, kisi yang
// mengisi lebar tanpa meluber, dan tab aktif yang selalu terlihat.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/cron/cron_view.dart';
import 'package:nexus_term/src/features/docker/docker_view.dart';
import 'package:nexus_term/src/features/server_info/server_info_view.dart';
import 'package:nexus_term/src/features/services/service_view.dart';
import 'package:nexus_term/src/features/sftp/sftp_dual_view.dart';
import 'package:nexus_term/src/features/users/user_view.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:nexus_term/src/theme/ui.dart';

import 'support/app_harness.dart';
import 'support/demo_panels.dart';

void main() {
  group('PanelHeader', () {
    Future<void> pump(WidgetTester tester, {String? meta, double width = 800}) {
      tester.view.physicalSize = Size(width, 200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      return tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PanelHeader(
            icon: Icons.settings,
            title: 'Docker',
            meta: meta,
            actions: const [SizedBox(key: Key('action'), width: 40, height: 20)],
          ),
        ),
      ));
    }

    testWidgets('aksi rata kanan, dengan maupun tanpa meta', (tester) async {
      for (final meta in [null, 'v27.3.1', '10 unit · 7 aktif · 2 gagal']) {
        await pump(tester, meta: meta);
        final right = tester.getRect(find.byKey(const Key('action'))).right;
        expect(right, closeTo(800 - 16, 0.5), reason: 'meta: $meta');
      }
    });

    testWidgets('meta panjang dipotong, aksi tetap terlihat', (tester) async {
      await pump(tester, meta: 'keterangan ' * 40, width: 420);
      expect(tester.takeException(), isNull);
      final action = tester.getRect(find.byKey(const Key('action')));
      expect(action.right, closeTo(420 - 16, 0.5));
      expect(action.left, greaterThan(200));
    });
  });

  group('coresPerRow', () {
    test('sedikit core → satu baris', () {
      expect(coresPerRow(1), 1);
      expect(coresPerRow(4), 4);
      expect(coresPerRow(8), 8);
    });

    test('banyak core → baris seimbang, tidak ada baris sisa satu', () {
      expect(coresPerRow(12), 6); // 6 + 6
      expect(coresPerRow(16), 8); // 8 + 8
      expect(coresPerRow(10), 5); // 5 + 5
      expect(coresPerRow(9), 5); // 5 + 4
      expect(coresPerRow(24), 8); // 3 × 8
      expect(coresPerRow(64), 8);
      expect(coresPerRow(20), 7); // 7 + 7 + 6
    });

    test('masukan tak wajar tidak melempar', () {
      expect(coresPerRow(0), 1);
      expect(coresPerRow(-3), 1);
    });
  });

  group('formatFileSize', () {
    test('satuan & presisi seragam', () {
      expect(formatFileSize(null), '');
      expect(formatFileSize(0), '0 B');
      expect(formatFileSize(1023), '1023 B');
      expect(formatFileSize(1024), '1.0 kB');
      expect(formatFileSize(2913), '2.8 kB');
      expect(formatFileSize(73400320), '70.0 MB');
      expect(formatFileSize(418381824), '399 MB');
      expect(formatFileSize(1610612736), '1.5 GB');
      expect(formatFileSize(1024 * 1024 * 1024 * 1024 * 3), '3.0 TB');
    });

    test('pembulatan di batas 100 tidak menghasilkan "100.0"', () {
      expect(formatFileSize((99.96 * 1024).round()), '100 kB');
      expect(formatFileSize((99.94 * 1024 * 1024).round()), '99.9 MB');
    });

    test('nilai sangat besar tetap dalam TB', () {
      expect(formatFileSize(1024 * 1024 * 1024 * 1024 * 5000), '5000 TB');
    });
  });

  group('panel dengan data contoh', () {
    // Lebar sempit s.d. lebar: tidak boleh ada yang meluber.
    const widths = [760.0, 900.0, 1100.0, 1280.0, 1700.0];

    final panels = <String, (PreviewTab Function(), Type)>{
      'Info': (demoServerInfoTab, ServerInfoView),
      'Info (beban tinggi)': (
        () => demoServerInfoTab(stressed: true),
        ServerInfoView,
      ),
      'Docker': (demoDockerTab, DockerView),
      'Services': (demoServicesTab, ServiceView),
      'Cron': (demoCronTab, CronView),
      'Users': (demoUsersTab, UserView),
      'SFTP': (demoSftpTab, SftpDualView),
    };

    for (final entry in panels.entries) {
      for (final theme in ['dark', 'light']) {
        testWidgets('${entry.key} ($theme) — tanpa luberan di berbagai lebar',
            (tester) async {
          final (make, viewType) = entry.value;
          await pumpWorkspace(tester, theme: theme, settle: false, tabs: [
            InitialWorkspaceTab(make(), hostId: 'web1'),
          ]);
          expect(find.byType(viewType), findsOneWidget);
          for (final w in widths) {
            tester.view.physicalSize = Size(w, 820);
            await settleBriefly(tester);
            expect(tester.takeException(), isNull,
                reason: '${entry.key} pada lebar $w');
          }
          await unmountWorkspace(tester);
        });
      }
    }

    testWidgets('Info: kartu meter mengisi lebar & sama tinggi', (tester) async {
      await pumpWorkspace(tester, settle: false, width: 1400, height: 900, tabs: [
        InitialWorkspaceTab(demoServerInfoTab(), hostId: 'web1'),
      ]);
      // Kartu = Container terdekat yang membungkus judulnya.
      Rect card(String title) => tester.getRect(find
          .ancestor(of: find.text(title), matching: find.byType(Container))
          .first);
      final panel = tester.getRect(find.byType(ServerInfoView));
      final cpu = card('PER-CORE'), mem = card('Memory'), swap = card('Swap');

      // Mengisi lebar konten (padding 20 di kiri & kanan).
      expect(cpu.left, closeTo(panel.left + 20, 1));
      expect(swap.right, closeTo(panel.right - 20, 1));
      // Berurutan tanpa tumpang-tindih, tinggi sama.
      expect(mem.left, greaterThan(cpu.right));
      expect(swap.left, greaterThan(mem.right));
      expect(mem.height, closeTo(cpu.height, 0.5));
      expect(swap.height, closeTo(cpu.height, 0.5));

      // Ubin "Sistem": 4 kolom; ubin ke-4 (Uptime) menempel tepi kanan.
      final uptime = card('Uptime'), hostname = card('Hostname');
      expect(hostname.left, closeTo(panel.left + 20, 1));
      expect(uptime.right, closeTo(panel.right - 20, 2));
      expect(uptime.top, hostname.top);
      expect(uptime.width, closeTo(hostname.width, 0.5));
      await unmountWorkspace(tester);
    });

    testWidgets('Info: di jendela sempit kartu meter bertumpuk', (tester) async {
      await pumpWorkspace(tester, settle: false, width: 860, height: 900, tabs: [
        InitialWorkspaceTab(demoServerInfoTab(), hostId: 'web1'),
      ]);
      Rect card(String title) => tester.getRect(find
          .ancestor(of: find.text(title), matching: find.byType(Container))
          .first);
      final cpu = card('PER-CORE'), mem = card('Memory'), swap = card('Swap');
      expect(mem.top, greaterThan(cpu.bottom));
      expect(swap.top, greaterThan(mem.bottom));
      expect(mem.width, closeTo(cpu.width, 0.5));
      expect(tester.takeException(), isNull);
      await unmountWorkspace(tester);
    });

    testWidgets('Info: port bawaan (22) tidak ditampilkan', (tester) async {
      await pumpWorkspace(tester, settle: false, tabs: [
        InitialWorkspaceTab(demoServerInfoTab(), hostId: 'web1'),
      ]);
      expect(find.textContaining('deploy@10.0.1.11'), findsWidgets);
      expect(find.textContaining('10.0.1.11:22'), findsNothing);
      await unmountWorkspace(tester);
    });

    testWidgets('Services: status tidak ditulis ganda', (tester) async {
      await pumpWorkspace(tester, settle: false, tabs: [
        InitialWorkspaceTab(demoServicesTab(), hostId: 'web1'),
      ]);
      expect(find.text('failed'), findsNWidgets(2));
      expect(find.text('failed (failed)'), findsNothing);
      expect(find.text('active (running)'), findsWidgets);
      await unmountWorkspace(tester);
    });

    testWidgets('Cron: jadwal mingguan dijelaskan, tidak diulang mentah',
        (tester) async {
      await pumpWorkspace(tester, settle: false, tabs: [
        InitialWorkspaceTab(demoCronTab(), hostId: 'web1'),
      ]);
      expect(find.text('Tiap Minggu pukul 04:00'), findsOneWidget);
      // Ekspresinya sendiri hanya muncul sekali (di lencana).
      expect(find.text('0 4 * * 0'), findsOneWidget);
      await unmountWorkspace(tester);
    });
  });

  group('bilah tab', () {
    List<InitialWorkspaceTab> manyTabs(int n) => [
          for (var i = 1; i <= n; i++)
            InitialWorkspaceTab(PreviewTab(
              title: 'Tab nomor $i',
              icon: Icons.tab,
              builder: (_) => Center(child: Text('isi $i')),
            )),
        ];

    testWidgets('tab aktif di luar layar digulir sampai terlihat utuh',
        (tester) async {
      await pumpWorkspace(tester,
          settle: false, width: 900, tabs: manyTabs(14));
      // Tab terakhir belum terlihat.
      expect(tester.getRect(find.text('Tab nomor 14')).left, greaterThan(900));

      await pressChord(tester, LogicalKeyboardKey.digit9); // tab terakhir
      await settleBriefly(tester);
      expect(find.text('isi 14'), findsOneWidget);
      final last = tester.getRect(find.text('Tab nomor 14'));
      expect(last.right, lessThan(900 - 40), reason: 'tidak tertutup tombol +');
      expect(last.left, greaterThan(256), reason: 'di kanan sidebar');

      // Kembali ke tab pertama → digulir balik.
      await pressChord(tester, LogicalKeyboardKey.digit1);
      await settleBriefly(tester);
      final first = tester.getRect(find.text('Tab nomor 1'));
      expect(first.left, greaterThan(256));
      expect(first.right, lessThan(900));
      await unmountWorkspace(tester);
    });

    testWidgets('memilih tab yang sudah terlihat tidak menggeser bilah',
        (tester) async {
      await pumpWorkspace(tester,
          settle: false, width: 900, tabs: manyTabs(14));
      final before = tester.getRect(find.text('Tab nomor 1')).left;
      await pressChord(tester, LogicalKeyboardKey.digit2);
      await settleBriefly(tester);
      expect(tester.getRect(find.text('Tab nomor 1')).left, before);
      await unmountWorkspace(tester);
    });
  });
}
