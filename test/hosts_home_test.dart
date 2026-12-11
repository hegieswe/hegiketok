// Beranda (grid host): pencarian, filter tag, dan keadaan kosong.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/app_harness.dart';

const _all = [
  'bastion',
  'web-01',
  'web-02',
  'db-primary',
  'k8s-control-1',
  'staging-api',
  'ci-runner',
  'nas-rumah',
];

Finder get _search => find.widgetWithText(TextField, 'Cari host, alamat, atau tag…');

void _expectShown(List<String> shown) {
  for (final name in _all) {
    expect(find.text(name), shown.contains(name) ? findsOneWidget : findsNothing,
        reason: name);
  }
}

void main() {
  testWidgets('menampilkan semua host; port bawaan disembunyikan',
      (tester) async {
    await pumpWorkspace(tester);
    _expectShown(_all);
    expect(find.text('deploy@10.0.1.11'), findsOneWidget);
    expect(find.textContaining(':22'), findsOneWidget,
        reason: 'hanya port non-bawaan (2222) yang ditulis');
    expect(find.text('postgres@10.0.2.5:2222'), findsOneWidget);
    // Belum ada sesi → semua lencana netral, tak ada yang merah.
    expect(find.byTooltip('Tidak ada sesi terbuka'), findsNWidgets(8));
    expect(find.byTooltip('Gagal tersambung'), findsNothing);
  });

  group('pencarian', () {
    testWidgets('semua kata harus cocok (nama, alamat, user, tag)',
        (tester) async {
      await pumpWorkspace(tester);
      await tester.enterText(_search, 'prod web');
      await tester.pumpAndSettle();
      _expectShown(['web-01', 'web-02']);

      await tester.enterText(_search, 'OPS 10.0');
      await tester.pumpAndSettle();
      _expectShown(['k8s-control-1']);

      await tester.enterText(_search, 'example.com');
      await tester.pumpAndSettle();
      _expectShown(['bastion', 'staging-api']);
    });

    testWidgets('tombol hapus mengosongkan kolom & mengembalikan daftar',
        (tester) async {
      await pumpWorkspace(tester);
      expect(find.byTooltip('Hapus pencarian (Esc)'), findsNothing);
      await tester.enterText(_search, 'nas');
      await tester.pumpAndSettle();
      _expectShown(['nas-rumah']);

      await tester.tap(find.byTooltip('Hapus pencarian (Esc)'));
      await tester.pumpAndSettle();
      _expectShown(_all);
      expect(tester.widget<TextField>(_search).controller!.text, isEmpty);
      expect(find.byTooltip('Hapus pencarian (Esc)'), findsNothing);
    });

    testWidgets('Esc mengosongkan pencarian', (tester) async {
      await pumpWorkspace(tester);
      await tester.enterText(_search, 'nas');
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      _expectShown(_all);
      expect(tester.widget<TextField>(_search).controller!.text, isEmpty);
    });

    testWidgets('tanpa hasil → pesan + Reset filter mengosongkan kolom juga',
        (tester) async {
      await pumpWorkspace(tester);
      await tester.enterText(_search, 'tidak-ada-xyz');
      await tester.pumpAndSettle();
      _expectShown([]);
      expect(find.text('Tak ada host yang cocok dengan filter.'),
          findsOneWidget);

      await tester.tap(find.text('Reset filter'));
      await tester.pumpAndSettle();
      _expectShown(_all);
      expect(tester.widget<TextField>(_search).controller!.text, isEmpty,
          reason: 'teks lama tidak boleh tertinggal di kolom');
    });
  });

  group('filter tag', () {
    // Chip tag = teks tag di bilah filter (yang pertama di pohon widget;
    // lencana tag di kartu muncul sesudahnya).
    Future<void> tapTag(WidgetTester tester, String tag) async {
      await tester.tap(find.text(tag).first);
      await tester.pumpAndSettle();
    }

    testWidgets('satu tag menyaring; "Semua" mengembalikan', (tester) async {
      await pumpWorkspace(tester);
      await tapTag(tester, 'db');
      _expectShown(['db-primary']);
      await tapTag(tester, 'Semua');
      _expectShown(_all);
    });

    testWidgets('beberapa tag = gabungan (ATAU)', (tester) async {
      await pumpWorkspace(tester);
      await tapTag(tester, 'db');
      await tapTag(tester, 'ci');
      _expectShown(['db-primary', 'ci-runner']);
      // Klik lagi untuk melepas.
      await tapTag(tester, 'db');
      _expectShown(['ci-runner']);
    });

    testWidgets('tag + pencarian saling mempersempit', (tester) async {
      await pumpWorkspace(tester);
      await tapTag(tester, 'prod');
      await tester.enterText(_search, 'web');
      await tester.pumpAndSettle();
      _expectShown(['web-01', 'web-02']);
    });
  });

  testWidgets('tanpa host: ajakan menambah host, tanpa bilah filter',
      (tester) async {
    await pumpWorkspace(tester, hosts: const []);
    _expectShown([]);
    expect(_search, findsNothing);
    expect(tester.takeException(), isNull);
    // Tombol untuk mulai menambah host tersedia — sekali saja (kepala tidak
    // mengulang tombol besar di tengah).
    expect(find.textContaining('Host'), findsWidgets);
    expect(find.text('Host baru'), findsOneWidget);
    expect(find.text('Import config'), findsOneWidget);
    expect(find.text('Import'), findsNothing);
    // Sakelar ke Kubernetes tetap ada walau belum ada host.
    expect(find.byKey(const Key('home.view.kube')), findsOneWidget);
  });

  testWidgets('"Host baru" membuka editor', (tester) async {
    await pumpWorkspace(tester);
    await tester.tap(find.text('Host baru'));
    await tester.pumpAndSettle();
    expect(find.text('Host Baru'), findsOneWidget);
    expect(find.byKey(const Key('host-editor.host')), findsOneWidget);
  });

  testWidgets('tata letak tidak meluber dari ukuran jendela terkecil ke lebar',
      (tester) async {
    await pumpWorkspace(tester);
    // 800×520 = ukuran isi terkecil jendela (macos/Runner/MainFlutterWindow).
    for (final w in [800.0, 1024.0, 1600.0]) {
      tester.view.physicalSize = Size(w, w == 800 ? 520 : 700);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'lebar $w');
    }
  });
}
