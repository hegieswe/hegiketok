// Dock bawah tab cluster dengan isi palsu: tab, tinggi, maksimal, konfirmasi
// tutup, fokus, Esc, dan pembuangan. Dock tidak tahu isinya log atau shell.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_dock.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

class FakeItem extends ChangeNotifier implements DockItem {
  FakeItem(this._title, {this.danger = false, this.needsCloseConfirm = false});

  String _title;
  @override
  String get title => _title;
  set title(String v) {
    _title = v;
    notifyListeners();
  }

  @override
  IconData get icon => Icons.terminal_rounded;
  @override
  bool danger;
  @override
  bool needsCloseConfirm;
  @override
  String get closeWarning => 'akibat menutup $title';
  @override
  Listenable get changes => this;

  @override
  final focusNode = FocusNode();
  int builds = 0;
  int disposed = 0;

  @override
  Widget build(BuildContext context) {
    builds++;
    return Focus(
      focusNode: focusNode,
      autofocus: true,
      child: Center(child: Text('isi $title')),
    );
  }

  @override
  void dispose() {
    disposed++;
    super.dispose();
    focusNode.dispose();
  }
}

void main() {
  late DockController dock;
  final table = FocusNode(debugLabel: 'tabel');
  var contentBuilds = 0;

  setUp(() {
    dock = DockController();
    contentBuilds = 0;
  });

  Future<void> show(WidgetTester tester, {double w = 1000, double h = 700}) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(w, h);
    addTearDown(tester.view.reset);
    return tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: ClusterDock(
            controller: dock,
            mainFocus: table,
            child: Builder(
              builder: (_) {
                contentBuilds++;
                return Focus(focusNode: table, child: const Text('tabel'));
              },
            ),
          ),
        ),
      ),
    );
  }

  double panelHeight(WidgetTester tester) =>
      tester.getSize(find.byKey(const Key('kube.dock'))).height;

  testWidgets('kosong: tidak memakan tempat; dibuka: tabnya aktif; tab lain '
      'bisa dipilih', (tester) async {
    await show(tester);
    expect(find.byKey(const Key('kube.dock')), findsNothing);
    final a = FakeItem('satu'), b = FakeItem('dua');
    dock.open(a);
    await tester.pump();
    expect(find.text('isi satu'), findsOneWidget);
    expect(find.text('tabel'), findsOneWidget);
    dock.open(b);
    await tester.pump();
    expect(dock.items, [a, b]);
    expect(dock.active, b);
    expect(find.text('isi satu'), findsNothing);
    await tester.tap(find.text('satu'));
    await tester.pump();
    expect(dock.active, a);
    // Membuka yang sudah ada hanya menampilkannya.
    dock.open(b);
    expect(dock.items, [a, b]);
    expect(dock.active, b);
    dock.dispose();
    expect((a.disposed, b.disposed), (1, 1));
  });

  testWidgets('tab aktif selalu tampak utuh, juga yang baru dibuka di jendela '
      'sempit', (tester) async {
    await show(tester, w: 480, h: 420);
    final items = [for (var i = 0; i < 6; i++) FakeItem('terminal nomor $i')];
    void whole(FakeItem item) {
      final end = tester.getRect(find.byKey(const Key('kube.dock.leave'))).left;
      final close = tester.getRect(find.byTooltip('Tutup ${item.title}'));
      expect(close.right, lessThanOrEqualTo(end), reason: item.title);
      expect(tester.getRect(find.text(item.title)).left, greaterThan(0));
    }

    items.forEach(dock.open);
    await tester.pumpAndSettle();
    whole(items.last);
    dock.active = items.first;
    await tester.pumpAndSettle();
    whole(items.first);
    // Judul tab aktif yang memanjang tidak mendorongnya keluar lagi.
    dock.active = items.last;
    await tester.pumpAndSettle();
    items.last.title = 'Tidak dijamin nomor 5';
    await tester.pumpAndSettle();
    whole(items.last);
    dock.dispose();
  });

  testWidgets('jendela menyempit: tombol tutup tab aktif tetap tampak; gulir '
      'tangan tidak diganggu tanpa perubahan lebar', (tester) async {
    await show(tester, w: 1400, h: 420);
    final items = [for (var i = 0; i < 6; i++) FakeItem('terminal nomor $i')];
    items.forEach(dock.open);
    await tester.pumpAndSettle();
    Rect close() => tester.getRect(find.byTooltip('Tutup ${items.last.title}'));
    double end() =>
        tester.getRect(find.byKey(const Key('kube.dock.leave'))).left;
    expect(close().right, lessThanOrEqualTo(end()));
    for (final w in [900.0, 700.0, 480.0]) {
      tester.view.physicalSize = Size(w, 420);
      await tester.pumpAndSettle();
      expect(close().right, lessThanOrEqualTo(end()), reason: 'lebar $w');
    }

    await tester.drag(find.text(items.last.title), const Offset(200, 0));
    await tester.pumpAndSettle();
    final scrolled = close();
    expect(scrolled.right, greaterThan(end()));
    tester.view.physicalSize = const Size(480, 400);
    await tester.pumpAndSettle();
    expect(close().left, scrolled.left);
    dock.dispose();
  });

  testWidgets('judul dan bahaya mengikuti item; bahaya tidak hanya warna', (
    tester,
  ) async {
    final a = FakeItem('satu', danger: true);
    await show(tester);
    dock.open(a);
    await tester.pump();
    expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);
    a.title = 'baru';
    await tester.pump();
    expect(find.text('baru'), findsOneWidget);
    a.danger = false;
    a.title = 'aman';
    await tester.pump();
    expect(find.byIcon(Icons.warning_amber_rounded), findsNothing);
    dock.dispose();
  });

  testWidgets('tinggi diubah dengan menyeret, dibatasi; maksimal dan kembali '
      'tanpa membangun ulang tabel', (tester) async {
    await show(tester);
    dock.open(FakeItem('satu'));
    await tester.pump();
    final before = panelHeight(tester);
    final builds = contentBuilds;
    await tester.drag(
      find.byKey(const Key('kube.dock.resize')),
      const Offset(0, -80),
    );
    await tester.pump();
    expect(panelHeight(tester), greaterThan(before + 50));
    await tester.drag(
      find.byKey(const Key('kube.dock.resize')),
      const Offset(0, -2000),
    );
    await tester.pump();
    expect(panelHeight(tester), lessThan(700 - 100));
    await tester.drag(
      find.byKey(const Key('kube.dock.resize')),
      const Offset(0, 2000),
    );
    await tester.pump();
    final low = panelHeight(tester);
    expect(low, greaterThanOrEqualTo(120));

    await tester.tap(find.byKey(const Key('kube.dock.maximize')));
    await tester.pump();
    expect(dock.maximized, isTrue);
    expect(panelHeight(tester), 700);
    expect(find.text('tabel'), findsNothing); // offstage
    await tester.tap(find.byKey(const Key('kube.dock.maximize')));
    await tester.pump();
    expect(panelHeight(tester), low);
    expect(find.text('tabel'), findsOneWidget);
    expect(contentBuilds, builds);
    dock.dispose();
  });

  testWidgets('tutup: yang butuh konfirmasi bertanya dulu', (tester) async {
    await show(tester);
    final safe = FakeItem('log'), shell = FakeItem('shell', needsCloseConfirm: true);
    dock
      ..open(safe)
      ..open(shell);
    await tester.pump();
    Future<void> tapClose(String title) async {
      await tester.tap(find.byTooltip('Tutup $title'));
      await tester.pumpAndSettle();
    }

    await tapClose('shell');
    expect(find.textContaining('Tutup "shell"?'), findsOneWidget);
    expect(shell.disposed, 0);
    await tester.tap(find.text('Batal'));
    await tester.pumpAndSettle();
    expect(dock.items, [safe, shell]);

    await tapClose('shell');
    await tester.tap(find.byKey(const Key('kube.dock.confirmClose')));
    await tester.pumpAndSettle();
    expect(shell.disposed, 1);
    expect(dock.items, [safe]);
    expect(dock.active, safe);

    await tapClose('log');
    expect(find.byType(AlertDialog), findsNothing);
    expect(safe.disposed, 1);
    expect(find.byKey(const Key('kube.dock')), findsNothing);
    dock.dispose();
  });

  testWidgets('aksi yang berjalan di luar dock ikut ditanyakan, walau '
      'dock-nya kosong', (tester) async {
    await show(tester);
    Future<bool>? answer;
    final context = tester.element(find.text('tabel'));
    answer = confirmEndDockItems(
      context,
      dock,
      title: 'Tutup tab "lab"?',
      action: 'Tutup tab',
      running: const [('Hapus pod api-0', 'Aksi pengubah sedang berjalan.')],
    );
    await tester.pumpAndSettle();
    expect(find.text('•  Hapus pod api-0'), findsOneWidget);
    expect(find.text('Aksi pengubah sedang berjalan.'), findsOneWidget);
    await tester.tap(find.text('Batal'));
    await tester.pumpAndSettle();
    expect(await answer, isFalse);
    expect(
      await confirmEndDockItems(
        context,
        dock,
        title: 'Tutup tab "lab"?',
        action: 'Tutup tab',
      ),
      isTrue,
    );
    dock.dispose();
  });

  testWidgets('Enter dua kali di konfirmasi tutup: layar di bawahnya tidak '
      'ikut tertutup', (tester) async {
    await show(tester);
    dock.open(FakeItem('shell', needsCloseConfirm: true));
    await tester.pump();
    await tester.tap(find.byTooltip('Tutup shell'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter); // "Batal" terfokus
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('tabel'), findsOneWidget);
    expect(dock.items, hasLength(1));
  });

  testWidgets('item yang hilang selagi dialog terbuka tidak dibuang dua kali', (
    tester,
  ) async {
    await show(tester);
    final a = FakeItem('shell', needsCloseConfirm: true);
    dock.open(a);
    await tester.pump();
    await tester.tap(find.byTooltip('Tutup shell'));
    await tester.pumpAndSettle();
    dock.close(a);
    await tester.tap(find.byKey(const Key('kube.dock.confirmClose')));
    await tester.pumpAndSettle();
    expect(a.disposed, 1);
    dock.dispose();
  });

  testWidgets('Esc di dock: kembali dari maksimal, lalu fokus ke tabel; '
      'menutup item terakhir mengembalikan fokus', (tester) async {
    await show(tester);
    final a = FakeItem('satu');
    dock.open(a);
    await tester.pump();
    await tester.pump();
    expect(dock.hasFocus, isTrue);
    dock.maximized = true;
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(dock.maximized, isFalse);
    expect(dock.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(dock.hasFocus, isFalse);
    expect(table.hasFocus, isTrue);

    a.focusNode.requestFocus();
    await tester.pump();
    dock.close(a);
    await tester.pump();
    await tester.pump();
    expect(table.hasFocus, isTrue);
    dock.dispose();
  });

  testWidgets('jendela pendek: tetap muat', (tester) async {
    await show(tester, w: 500, h: 300);
    for (var i = 0; i < 8; i++) {
      dock.open(FakeItem('shell web-$i-dengan-nama-yang-panjang-sekali'));
    }
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(panelHeight(tester), lessThan(300));
    dock.maximized = true;
    await tester.pump();
    expect(tester.takeException(), isNull);
    dock.dispose();
  });

  test('tertutup: buka sesudah dibuang langsung membuang itemnya', () {
    dock.dispose();
    final a = FakeItem('telat');
    dock.open(a);
    expect(a.disposed, 1);
    expect(dock.items, isEmpty);
  });
}
