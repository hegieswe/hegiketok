// Tampilan log di dock: membuka dari tabel dan detail, izin, ikuti, saring,
// sumber, salin, pengaturan yang diingat, papan ketik, dan pembersihan.
// Semua lalu lintas ke FakeKubeApi di 127.0.0.1.
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_dock.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/kube/log_dock_item.dart';
import 'package:nexus_term/src/features/kube/log_list.dart';
import 'package:nexus_term/src/features/kube/log_sources_panel.dart';
import 'package:nexus_term/src/features/kube/log_view.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/log_session.dart';
import 'package:nexus_term/src/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/app_harness.dart';
import '../support/fake_kube_api.dart';
import '../support/fake_pod_logs.dart';
import '../support/kube_view_fixtures.dart';

const _labels = {'app': 'web', 'pod-template-hash': '1'};

/// Pod milik ReplicaSet `web-1` dari Deployment `web`, seperti aslinya.
Map<String, dynamic> _owned(Map<String, dynamic> pod) {
  final meta = pod['metadata'] as Map<String, dynamic>;
  meta['ownerReferences'] = [
    {
      'apiVersion': 'apps/v1',
      'kind': 'ReplicaSet',
      'name': 'web-1',
      'uid': 'rs-1',
      'controller': true,
    },
  ];
  return pod;
}

/// Teks tanpa pola: hampir tiap hurufnya keadaan baru bagi mesin ekspresi,
/// jadi `a.{300}q` jauh melewati anggaran waktu di mesin mana pun.
String noise(int length, int seed) {
  final r = math.Random(seed);
  return String.fromCharCodes([
    for (var i = 0; i < length; i++) 97 + r.nextInt(2),
  ]);
}

void main() {
  late FakeKubeApi api;
  late FakePodLogs logs;
  ClusterTab? tab;
  ClusterSession? lone;
  DockController? loneDock;
  final copied = <String>[];

  setUpAll(useRealHttpForFakeApi);
  setUp(() {
    copied.clear();
    tab = null;
    lone = null;
    loneDock = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (c) async {
          if (c.method == 'Clipboard.setData') {
            copied.add((c.arguments as Map)['text'] as String);
          }
          return null;
        });
  });

  void put(String name, {String uid = '', List<String> containers = const ['app'],
      String? event}) =>
      api.emit(
        FakeKubeApi.pods,
        _owned(fakePod(logs, name, uid: uid, ns: 'default', owner: 'rs-1',
            labels: _labels, containers: containers)),
        event: event,
      );

  Future<void> startApi(WidgetTester tester) async {
    await tester.runAsync(() async => api = await FakeKubeApi.start());
    logs = FakePodLogs(api);
    seedRelations(api);
    put('web-1-a', uid: 'pod-a');
    put('web-1-b', uid: 'pod-b');
  }

  /// Seluruh app dengan satu tab cluster.
  Future<void> pumpTab(
    WidgetTester tester, {
    double width = 1280,
    double height = 800,
    Map<String, Object> prefs = const {},
  }) async {
    tab = ClusterTab(fakeSession(api, namespace: 'default'));
    await pumpWorkspace(tester,
        width: width,
        height: height,
        settle: false,
        initialPrefs: prefs,
        tabs: [InitialWorkspaceTab(tab!)]);
    await pumpUntil(tester, () => find.text('web-1-a').evaluate().isNotEmpty,
        reason: 'baris pod');
    await pumpUntil(tester, () => api.activeWatches > 0, reason: 'watch');
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    loneDock?.dispose();
    lone?.dispose();
    await pumpUntil(tester, () => api.openConnections == 0,
        reason: 'koneksi tertutup');
    await tester.runAsync(api.close);
    await tester.pump(const Duration(seconds: 5));
  }

  Future<void> nav(WidgetTester tester, String id, String row) async {
    await tester.tap(find.byKey(Key('kube.nav.$id')));
    await pumpUntil(
      tester,
      () => find
          .descendant(
            of: find.byKey(const Key('kube.table')),
            matching: find.text(row),
          )
          .evaluate()
          .isNotEmpty,
      reason: row,
    );
  }

  Finder cell(String name) => find.descendant(
    of: find.byKey(const Key('kube.table')),
    matching: find.text(name),
  );

  LogDockItem item() => (tab?.dock ?? loneDock!).active! as LogDockItem;
  List<String> texts() => [for (final l in item().lines) l.text];

  Future<void> openDetailLog(WidgetTester tester, String name) async {
    await tester.tap(cell(name));
    await pumpReal(tester, 4);
    await tester.tap(find.byKey(const Key('kube.detail.log')));
    await pumpUntil(
      tester,
      () => find.byType(LogView).evaluate().isNotEmpty,
      reason: 'dock log',
    );
  }

  Future<void> tapKey(WidgetTester tester, String key) async {
    await tester.tap(find.byKey(Key(key)));
    await tester.pump();
  }

  Finder field(String key) => find.descendant(
    of: find.byKey(Key(key)),
    matching: find.byType(EditableText),
  );

  /// Hanya dock dengan satu log workload `web`, tanpa tab cluster.
  Future<LogDockItem> pumpLog(
    WidgetTester tester, {
    double width = 1000,
    double height = 400,
    LogSettings settings = const LogSettings(),
    Widget? child,
    LogTiming timing = const LogTiming(),
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, height);
    addTearDown(tester.view.reset);
    final s = lone = fakeSession(api, namespace: 'default');
    await tester.runAsync(s.connect);
    final dock = loneDock = DockController()..height = height - 130;
    late Map<String, dynamic> rs;
    await tester.runAsync(() async {
      rs = await s.client!.getJson(
        FakeKubeApi.replicaSets.path(namespace: 'default', name: 'web-1'),
      );
    });
    final i = LogDockItem(
      s,
      type: FakeKubeApi.replicaSets,
      object: rs,
      settings: settings,
      suspended: dock.suspended,
      timing: timing,
    );
    dock.open(i);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: ClusterDock(controller: dock, child: child ?? const SizedBox()),
        ),
      ),
    );
    return i;
  }

  void write(int from, int to, {String pod = 'web-1-a', String tail = ''}) {
    for (var i = from; i < to; i++) {
      logs.write(pod, 'baris $i$tail');
    }
  }

  // --- Membuka ---------------------------------------------------------------

  testWidgets('tombol Log di detail pod membuka dock; isinya selalu dengan '
      'nama pod; menutupnya menutup stream', (tester) async {
    await startApi(tester);
    logs.write('web-1-a', 'halo dari a');
    await pumpTab(tester);
    await openDetailLog(tester, 'web-1-a');
    await pumpUntil(tester, () => find.text('halo dari a').evaluate().isNotEmpty,
        reason: 'baris log');
    expect(tab!.dock.active!.title, 'Log web-1-a');
    expect(
      find.descendant(
        of: find.byType(LogList),
        matching: find.text('web-1-a'),
      ),
      findsOneWidget,
    );
    logs.write('web-1-a', 'baris langsung');
    await pumpUntil(tester,
        () => find.text('baris langsung').evaluate().isNotEmpty,
        reason: 'langsung');
    // Log yang sama dibuka lagi: tidak ada tab kedua.
    await tester.tap(find.byKey(const Key('kube.detail.log')));
    await pumpReal(tester);
    expect(tab!.dock.items, hasLength(1));

    await tester.tap(find.byTooltip('Tutup Log web-1-a'));
    await pumpUntil(tester, () => api.logStreams.every((s) => s.closed),
        reason: 'stream tertutup');
    expect(find.byKey(const Key('kube.dock')), findsNothing);
    await finish(tester);
  });

  testWidgets('l pada baris deployment membuka log semua pod-nya; l di kolom '
      'saring hanya huruf', (tester) async {
    await startApi(tester);
    logs
      ..write('web-1-a', 'satu')
      ..write('web-1-b', 'dua');
    await pumpTab(tester);
    await nav(tester, 'apps/deployments', 'web');
    await tester.tap(field('kube.filter'));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
    await pumpReal(tester);
    expect(tab!.dock.items, isEmpty);

    await tester.tap(cell('web')); // fokus ke tabel
    await pumpReal(tester, 3);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
    await pumpUntil(
      tester,
      () => find.text('satu').evaluate().isNotEmpty &&
          find.text('dua').evaluate().isNotEmpty,
      reason: 'dua pod',
    );
    expect(tab!.dock.active!.title, 'Log web');
    expect(tab!.dock.hasFocus, isTrue);
    await finish(tester);
  });

  testWidgets('tipe tanpa pod tidak punya tombol, dan l tidak berbuat apa-apa', (
    tester,
  ) async {
    await startApi(tester);
    await pumpTab(tester);
    await nav(tester, '/services', 'web');
    await tester.tap(cell('web'));
    await pumpReal(tester, 4);
    expect(find.byKey(const Key('kube.detail')), findsOneWidget);
    expect(find.byKey(const Key('kube.detail.log')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
    await pumpReal(tester);
    expect(tab!.dock.items, isEmpty);
    await finish(tester);
  });

  testWidgets('tanpa izin get pods/log: tombol nonaktif dengan alasan, l '
      'menjelaskan, tidak ada permintaan log', (tester) async {
    await startApi(tester);
    api.accessPolicy = (a) =>
        !(a['resource'] == 'pods' && a['subresource'] == 'log');
    await pumpTab(tester);
    await tester.tap(cell('web-1-a'));
    const reason = 'Butuh izin get pods/log di namespace default.';
    final denied =
        find.byTooltip('$reason\nKlik untuk memeriksa izinnya lagi.');
    await pumpUntil(tester, () => denied.evaluate().isNotEmpty,
        reason: 'alasan');
    await tester.tap(find.byKey(const Key('kube.detail.log')),
        warnIfMissed: false);
    await pumpReal(tester);
    expect(tab!.dock.items, isEmpty);
    expect(api.accessReviews.where((a) => a['subresource'] == 'log').first,
        containsPair('verb', 'get'));
    await tester.tap(cell('web-1-b'));
    await pumpReal(tester, 4);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
    await pumpUntil(tester, () => find.text(reason).evaluate().isNotEmpty,
        reason: 'pesan');
    expect(api.logStreams, isEmpty);
    expect(tab!.dock.items, isEmpty);

    // Izinnya baru diberikan: tombol yang sama memeriksa lagi dan membukanya.
    api.accessPolicy = (_) => true;
    await tester.tap(find.byKey(const Key('kube.detail.log')));
    await pumpUntil(tester, () => tab!.dock.items.isNotEmpty, reason: 'log');
    await pumpUntil(tester, () => denied.evaluate().isEmpty);
    await finish(tester);
  });

  testWidgets('izin hanya untuk satu pod bernama: pod itu tetap bisa dibaca', (
    tester,
  ) async {
    await startApi(tester);
    api.accessPolicy = (a) =>
        a['subresource'] != 'log' || a['name'] == 'web-1-a';
    logs.write('web-1-a', 'boleh');
    await pumpTab(tester);
    await openDetailLog(tester, 'web-1-a');
    await pumpUntil(tester, () => find.text('boleh').evaluate().isNotEmpty,
        reason: 'log');
    await finish(tester);
  });

  for (final level in ['readOnly', 'production']) {
    testWidgets('log boleh di tingkat $level, tanpa konfirmasi', (tester) async {
      await startApi(tester);
      logs.write('web-1-a', 'isi');
      await pumpTab(tester, prefs: {
        'kube.cluster.${Uri.encodeComponent('/tes/config#lab')}':
            '{"protection":"$level"}',
        'kube.globalReadOnly': level == 'readOnly',
      });
      await openDetailLog(tester, 'web-1-a');
      await pumpUntil(tester, () => find.text('isi').evaluate().isNotEmpty,
          reason: 'log');
      expect(find.byType(AlertDialog), findsNothing);
      await finish(tester);
    });
  }

  testWidgets('menutup tab cluster: tidak ada koneksi tersisa', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    await openDetailLog(tester, 'web-1-a');
    await pumpUntil(tester, () => logs.openFollowers == 1, reason: 'stream');
    final dock = tab!.dock;
    await tester.tap(find.byIcon(Icons.close_rounded).first);
    await pumpReal(tester, 5);
    if (!dock.disposed) tab!.dispose();
    await pumpUntil(tester, () => api.openConnections == 0, reason: '0 koneksi');
    expect(dock.items, isEmpty);
    expect(tester.takeException(), isNull);
    await finish(tester);
  });

  testWidgets('cluster tersambung ulang: log tetap tampil dan berlanjut', (
    tester,
  ) async {
    await startApi(tester);
    logs.write('web-1-a', 'sebelum');
    await pumpTab(tester);
    await openDetailLog(tester, 'web-1-a');
    await pumpUntil(tester, () => find.text('sebelum').evaluate().isNotEmpty);
    api.latency = const Duration(milliseconds: 30);
    await tester.tap(find.byKey(const Key('kube.reconnect')));
    await pumpUntil(
      tester,
      () => find.textContaining('Cluster sedang terputus').evaluate().isNotEmpty,
      reason: 'keterangan terputus',
    );
    expect(find.text('sebelum'), findsOneWidget);
    logs.write('web-1-a', 'sesudah');
    await pumpUntil(tester, () => find.text('sesudah').evaluate().isNotEmpty,
        reason: 'berlanjut');
    expect(texts(), ['sebelum', 'sesudah']);
    api.latency = Duration.zero;
    await finish(tester);
  });

  // --- Papan ketik -----------------------------------------------------------

  testWidgets('Esc dan / di dock milik log: detail tetap terbuka, saringan '
      'tabel tidak terfokus, huruf di kolom saring hanya huruf', (tester) async {
    await startApi(tester);
    logs.write('web-1-a', 'isi');
    await pumpTab(tester);
    await openDetailLog(tester, 'web-1-a');
    await pumpUntil(tester, () => find.text('isi').evaluate().isNotEmpty);
    expect(tab!.dock.hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.slash);
    await tester.pump();
    final logFilter = tester.widget<EditableText>(field('kube.log.filter'));
    expect(logFilter.focusNode.hasFocus, isTrue);
    expect(
      tester.widget<EditableText>(field('kube.filter')).focusNode.hasFocus,
      isFalse,
    );
    await tester.enterText(field('kube.log.filter'), 'zzz');
    await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
    await tester.sendKeyEvent(LogicalKeyboardKey.slash);
    await pumpReal(tester);
    expect(tab!.dock.items, hasLength(1));

    // Kosongkan, lalu ke daftar, lalu ke tabel; detail tidak ikut tertutup.
    for (var i = 0; i < 3; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byKey(const Key('kube.detail')), findsOneWidget);
    }
    expect(item().filter.text, '');
    expect(tab!.dock.hasFocus, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byKey(const Key('kube.detail')), findsNothing);
    await finish(tester);
  });

  testWidgets('klik tombol selagi mengetik di saringan atau pencarian: fokus '
      'tetap di dock', (tester) async {
    await startApi(tester);
    logs.write('web-1-a', 'isi');
    await pumpTab(tester);
    await openDetailLog(tester, 'web-1-a');
    await tester.pump();
    await tester.tap(field('kube.log.filter'));
    await tester.pump();
    await tester.tap(find.byKey(const Key('kube.log.wrap')),
        kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(tab!.dock.hasFocus, isTrue);
    await tapKey(tester, 'kube.log.search');
    await tester.pump();
    expect(item().searchFocus.hasFocus, isTrue);
    await tester.tap(find.byKey(const Key('kube.log.search.next')),
        kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(item().searchFocus.hasFocus, isTrue, reason: 'Enter tetap jalan');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(item().searching, isFalse);
    expect(find.byKey(const Key('kube.detail')), findsOneWidget);
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  // --- Ikuti -----------------------------------------------------------------

  testWidgets('ikuti berhenti saat digulir ke atas; baris baru dan baris lama '
      'yang dibuang tidak menggeser yang dibaca; "Ke terbaru" kembali', (
    tester,
  ) async {
    await startApi(tester);
    write(0, 200);
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => find.text('baris 199').evaluate().isNotEmpty,
        reason: 'ekor');
    expect(find.byKey(const Key('kube.log.latest')), findsNothing);

    Future<void> wheel(double dy) async {
      final p = TestPointer(1, PointerDeviceKind.mouse)
        ..hover(tester.getCenter(find.byType(LogList)));
      await tester.sendEventToBinding(p.scroll(Offset(0, dy)));
      await tester.pump();
    }

    await wheel(-600);
    expect(i.following, isFalse);
    expect(find.byKey(const Key('kube.log.latest')), findsOneWidget);
    final row = [
      for (var n = 199; n >= 0; n--)
        if (find.text('baris $n').evaluate().isNotEmpty) n,
    ][3];
    final y = tester.getTopLeft(find.text('baris $row')).dy;

    write(200, 260);
    await pumpUntil(tester, () => i.lines.length == 260, reason: 'baris baru');
    expect(tester.getTopLeft(find.text('baris $row')).dy, y);
    expect(find.text('baris 259'), findsNothing);
    expect(find.textContaining('baris di bawah layar'), findsOneWidget);

    // Batas penyangga membuang yang tertua, di luar layar.
    i.log.buffer.maxLines = 130;
    write(260, 262);
    await pumpUntil(tester, () => i.lines.last.text == 'baris 261');
    expect(i.lines.first.text, 'baris 132');
    expect(tester.getTopLeft(find.text('baris $row')).dy, y);

    // Yang dibaca sendiri ikut terbuang: daftar tetap terisi.
    i.log.buffer.maxLines = 20;
    write(262, 264);
    await pumpUntil(tester, () => i.lines.last.text == 'baris 263');
    await tester.pump();
    expect(find.text('baris 244'), findsOneWidget);
    expect(i.following, isFalse);

    await tapKey(tester, 'kube.log.latest');
    await tester.pump();
    expect(i.following, isTrue);
    expect(find.text('baris 263'), findsOneWidget);
    i.log.buffer.maxLines = 5000;
    write(264, 400);
    await pumpUntil(tester, () => find.text('baris 399').evaluate().isNotEmpty,
        reason: 'mengikuti lagi');

    // Menggulir sendiri sampai bawah juga mengikuti lagi.
    await wheel(-600);
    expect(i.following, isFalse);
    write(400, 410);
    await pumpUntil(tester, () => i.lines.last.text == 'baris 409');
    await wheel(5000);
    await tester.pump();
    expect(i.following, isTrue);
    expect(find.text('baris 409'), findsOneWidget);
    await finish(tester);
  });

  testWidgets('baris dibungkus: posisi baca juga tidak bergeser', (tester) async {
    await startApi(tester);
    write(0, 150, tail: ' ${'kata ' * 60}');
    final i = await pumpLog(tester, settings: const LogSettings(wrap: true));
    await pumpUntil(tester, () => i.lines.length == 150, reason: 'ekor');
    await tester.pump();
    final p = TestPointer(1, PointerDeviceKind.mouse)
      ..hover(tester.getCenter(find.byType(LogList)));
    await tester.sendEventToBinding(p.scroll(const Offset(0, -900)));
    await tester.pump();
    final rows = find.byType(LogRow);
    final key = tester.widget(rows.at(1)).key!;
    final y = tester.getTopLeft(find.byKey(key)).dy;
    write(150, 180, tail: ' ${'kata ' * 60}');
    await pumpUntil(tester, () => i.lines.length == 180);
    expect(tester.getTopLeft(find.byKey(key)).dy, y);
    await finish(tester);
  });

  // --- Posisi baca, tinggi baris berbeda-beda ---------------------------------

  /// Baris yang terlihat: (seq, letak atasnya di dalam daftar).
  List<(int, double)> seen(WidgetTester tester) {
    final box = tester.getRect(find.byType(LogList));
    return [
      for (final e in find.byType(LogRow).evaluate())
        if (tester.getRect(find.byWidget(e.widget)) case final r
            when r.bottom > box.top + 0.5 && r.top < box.bottom - 0.5)
          ((e.widget as LogRow).line.seq, r.top - box.top),
    ]..sort((a, b) => a.$2.compareTo(b.$2));
  }

  /// Langsung ke penyangga: yang dibuang dan kapan sepenuhnya di tangan tes.
  void feed(LogDockItem i, int from, int to, String Function(int) text) {
    for (var n = from; n < to; n++) {
      i.log.buffer.add(
        LogLine(source: i.log.sources.first, text: text(n), wide: false),
      );
    }
    i.refresh();
  }

  /// 1 sampai 8 baris layar per baris log.
  String mixed(int n) => '$n ${'kata ' * ((n * 37) % 97 * 3 + 1)}';

  Future<LogDockItem> pumpMixed(WidgetTester tester, {bool wrap = true}) async {
    await startApi(tester);
    final i = await pumpLog(tester, settings: LogSettings(wrap: wrap));
    await pumpUntil(tester, () => i.log.sources.isNotEmpty);
    await pumpReal(tester, 5);
    i.log.buffer.maxLines = 200;
    feed(i, 0, 200, mixed);
    await tester.pump();
    return i;
  }

  Future<void> wheelBy(WidgetTester tester, double dy) async {
    final p = TestPointer(1, PointerDeviceKind.mouse)
      ..hover(tester.getCenter(find.byType(LogList)));
    await tester.sendEventToBinding(p.scroll(Offset(0, dy)));
    await tester.pump();
    await tester.pump();
  }

  for (final wrap in [true, false]) {
    testWidgets('tinggi campuran (${wrap ? 'dibungkus' : 'tidak'}): baris lama '
        'dibuang berkali-kali, yang dibaca tetap di tempat', (tester) async {
      final i = await pumpMixed(tester, wrap: wrap);
      i.stopFollowing();
      await wheelBy(tester, -9000);
      feed(i, 200, 330, mixed);
      await tester.pump();
      // Ke bawah melewati titik berhentinya, tanpa sampai ujung.
      await wheelBy(tester, wrap ? 12000 : 2000);
      var n = 330, rounds = 0;
      while (seen(tester).first.$1 - i.lines.first.seq > 3) {
        final before = seen(tester);
        final drop = math.min(
          [1, 17, 40][rounds % 3],
          before.first.$1 - i.lines.first.seq,
        );
        feed(i, n, n += drop, mixed);
        await tester.pump();
        await tester.pump();
        expect(seen(tester), before, reason: 'putaran $rounds, buang $drop');
        rounds++;
        if (rounds % 2 == 0) await wheelBy(tester, 90);
      }
      expect(rounds, greaterThan(3));
      expect(i.following, isFalse);

      // Yang dibaca ikut terbuang: mulai dari baris tertua yang tersisa.
      feed(i, n, n + 60, mixed);
      await tester.pump();
      await tester.pump();
      expect(seen(tester).first, (i.lines.first.seq, 0.0));
      await wheelBy(tester, -500); // sudah di ujung atas
      expect(seen(tester).first, (i.lines.first.seq, 0.0));
      expect(tester.takeException(), isNull);
      await finish(tester);
    });
  }

  testWidgets('dibungkus: lebar berubah (jendela, panel sumber), baris yang '
      'dibaca tetap terlihat', (tester) async {
    final i = await pumpMixed(tester);
    i.stopFollowing();
    await wheelBy(tester, -6000);
    for (final change in <Future<void> Function()>[
      () => tapKey(tester, 'kube.log.sources'),
      () async => tester.view.physicalSize = const Size(700, 400),
      () => tapKey(tester, 'kube.log.sources'),
      () async => tester.view.physicalSize = const Size(1200, 520),
    ]) {
      final read = seen(tester)
          .firstWhere((e) => e.$2 >= 0, orElse: () => seen(tester).first);
      await change();
      await tester.pump();
      await tester.pump();
      expect(seen(tester).map((e) => e.$1), contains(read.$1));
      expect(i.following, isFalse);
    }
    // Satu baris lebih tinggi dari layar: tetap baris itu.
    i.filter.text = 'tidak ada';
    i.filter.text = '';
    feed(i, 200, 210, (n) => '$n ${'kata ' * 2500}');
    await tester.pump();
    await wheelBy(tester, -900);
    final tall = seen(tester).first.$1;
    tester.view.physicalSize = const Size(760, 520);
    await tester.pump();
    await tester.pump();
    expect(seen(tester).map((e) => e.$1), contains(tall));
    await finish(tester);
  });

  testWidgets('dibungkus, mengikuti: baris terbaru selalu utuh di dasar', (
    tester,
  ) async {
    final i = await pumpMixed(tester);
    for (var n = 200, k = 0; k < 40; n += 1 + k % 9, k++) {
      feed(i, n, n + 1 + k % 9, mixed);
      await tester.pump();
      final last = find.byKey(ValueKey(i.lines.last.seq));
      expect(tester.getRect(last).bottom,
          moreOrLessEquals(tester.getRect(find.byType(LogList)).bottom));
      expect(i.following, isTrue);
    }
    await finish(tester);
  });

  testWidgets('urutan acak: yang dibaca tidak bergeser selama masih ada, dan '
      'tidak pernah ada ruang kosong', (tester) async {
    final i = await pumpMixed(tester);
    i.stopFollowing();
    final r = math.Random(17);
    var n = 200, kept = 0, lost = 0;
    await wheelBy(tester, -3000);
    for (var step = 0; step < 250; step++) {
      final why = 'langkah $step';
      switch (r.nextInt(6)) {
        case 0 || 1:
          await wheelBy(tester, (r.nextDouble() - 0.5) * 2500);
        case 2:
          tester.view.physicalSize = Size(
            620 + r.nextInt(500).toDouble(),
            300 + r.nextInt(250).toDouble(),
          );
          await tester.pump();
        case 3:
          // Masih meluncur saat baris baru datang.
          await tester.fling(
            find.byType(LogList),
            Offset(0, r.nextBool() ? 60 : -60),
            900,
          );
          await tester.pump(const Duration(milliseconds: 30));
          feed(i, n, n += 3, mixed);
          await tester.pump(const Duration(milliseconds: 30));
          await tester.pumpAndSettle();
        default:
          if (i.following) break;
          final before = seen(tester);
          final oldest = i.lines.first.seq;
          feed(i, n, n += r.nextInt(r.nextInt(8) == 0 ? 150 : 12), mixed);
          await tester.pump();
          final alive = before.first.$1 >= i.lines.first.seq;
          if (alive) {
            final now = seen(tester);
            expect(now.map((e) => e.$1), before.map((e) => e.$1), reason: why);
            for (final (k, e) in now.indexed) {
              expect(e.$2, moreOrLessEquals(before[k].$2, epsilon: 0.01),
                  reason: why);
            }
            if (i.lines.first.seq > oldest) kept++;
          } else {
            lost++;
          }
      }
      await tester.pump();
      final rows = seen(tester);
      final box = tester.getRect(find.byType(LogList));
      final last = find.byKey(ValueKey(rows.last.$1));
      expect(rows.first.$2, lessThan(0.6), reason: '$why: kosong di atas');
      expect(tester.getRect(last).bottom, greaterThan(box.bottom - 12),
          reason: '$why: kosong di bawah');
      expect(tester.takeException(), isNull, reason: why);
      if (i.following && r.nextInt(3) == 0) {
        await wheelBy(tester, -1500 - r.nextDouble() * 6000);
      }
    }
    expect(kept, greaterThan(5));
    expect(lost, greaterThan(3));
    await finish(tester);
  });

  testWidgets('tab dock lain lalu kembali: tetap di baris yang dibaca', (
    tester,
  ) async {
    final i = await pumpMixed(tester);
    i.stopFollowing();
    await wheelBy(tester, -5000);
    final before = seen(tester).firstWhere((e) => e.$2 >= 0);
    final other = LogDockItem(
      lone!,
      type: FakeKubeApi.pods,
      object: fakePod(logs, 'web-1-b', uid: 'pod-b', ns: 'default'),
    );
    loneDock!.open(other);
    await pumpReal(tester, 3);
    for (var n = 200; n < 230; n++) {
      i.log.buffer.add(
        LogLine(source: i.log.sources.first, text: mixed(n), wide: false),
      );
    }
    loneDock!.active = i;
    await tester.pump();
    await tester.pump();
    final after = seen(tester).firstWhere((e) => e.$1 == before.$1);
    expect(after.$2, moreOrLessEquals(before.$2, epsilon: 0.5));
    await finish(tester);
  });

  testWidgets('"Ke terbaru" menyebut baris yang benar-benar di bawah layar', (
    tester,
  ) async {
    final i = await pumpMixed(tester);
    i.stopFollowing();
    for (final dy in [-3000.0, -900.0, 700.0]) {
      await wheelBy(tester, dy);
      final below = i.lines.last.seq - seen(tester).last.$1;
      expect(below, greaterThan(0));
      expect(find.text('Ke terbaru · $below baris di bawah layar'),
          findsOneWidget);
    }
    await finish(tester);
  });

  // --- Fokus -----------------------------------------------------------------

  testWidgets('Esc keluar dari dock walau tabelnya tidak ada (Ringkasan)', (
    tester,
  ) async {
    await startApi(tester);
    logs.write('web-1-a', 'isi');
    await pumpTab(tester);
    await openDetailLog(tester, 'web-1-a');
    await tester.tap(find.byKey(const Key('kube.detail.close')));
    await pumpReal(tester, 2);
    await tester.tap(find.byKey(const Key('kube.nav.overview')));
    await pumpReal(tester, 5);
    item().focusNode.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(tab!.dock.hasFocus, isFalse);
    // Permintaan fokus yang tertunda tidak boleh merebut fokus nanti.
    item().focusNode.requestFocus();
    await nav(tester, '/pods', 'web-1-a');
    expect(tab!.dock.hasFocus, isTrue);
    await finish(tester);
  });

  testWidgets('Esc keluar dari dock walau tabelnya tertutup detail: Esc '
      'berikutnya menutup detail', (tester) async {
    await startApi(tester);
    logs.write('web-1-a', 'isi');
    await pumpTab(tester, width: 800, height: 520);
    await openDetailLog(tester, 'web-1-a');
    await tester.pump();
    expect(tab!.dock.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(tab!.dock.hasFocus, isFalse);
    expect(find.byKey(const Key('kube.detail')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await pumpReal(tester, 2);
    expect(find.byKey(const Key('kube.detail')), findsNothing);
    await finish(tester);
  });

  testWidgets('klik di bilah alat memindahkan fokus ke dock: Esc berikutnya '
      'tidak menutup detail', (tester) async {
    await startApi(tester);
    logs.write('web-1-a', 'isi');
    await pumpTab(tester);
    await openDetailLog(tester, 'web-1-a');
    await tester.pump();
    for (final key in ['kube.log.wrap', 'kube.dock.maximize']) {
      await tester.tap(cell('web-1-a'));
      await pumpReal(tester, 2);
      expect(tab!.dock.hasFocus, isFalse);
      await tester.tap(find.byKey(Key(key)), kind: PointerDeviceKind.mouse);
      await tester.pump();
      expect(tab!.dock.hasFocus, isTrue, reason: key);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byKey(const Key('kube.detail')), findsOneWidget);
    }
    await finish(tester);
  });

  // --- Saring dan sumber -----------------------------------------------------

  testWidgets('saring teks dan ekspresi; ekspresi salah dijelaskan tanpa '
      'menyembunyikan baris', (tester) async {
    await startApi(tester);
    logs
      ..write('web-1-a', 'GET /sehat 200')
      ..write('web-1-a', 'GET /bayar 500')
      ..write('web-1-b', 'POST /masuk 401');
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.lines.length == 3);
    await tester.enterText(field('kube.log.filter'), 'get');
    await tester.pump();
    expect(texts(), ['GET /sehat 200', 'GET /bayar 500']);
    expect(find.text('POST /masuk 401'), findsNothing);
    await tester.enterText(field('kube.log.filter'), r'\b[45]\d\d$');
    await tester.pump();
    expect(texts(), isEmpty);
    expect(find.textContaining('Tidak ada baris yang cocok'), findsOneWidget);
    await tapKey(tester, 'kube.log.regex');
    expect(texts(), ['GET /bayar 500', 'POST /masuk 401']);
    expect(find.byKey(const Key('kube.log.filterError')), findsNothing);
    await tester.enterText(field('kube.log.filter'), '(');
    await tester.pump();
    expect(find.byKey(const Key('kube.log.filterError')), findsOneWidget);
    expect(find.textContaining('Semua baris ditampilkan'), findsOneWidget);
    expect(texts(), hasLength(3));
    await finish(tester);
  });

  testWidgets('saringan berat: dikatakan masih berjalan dan hasilnya sebagian', (
    tester,
  ) async {
    await startApi(tester);
    for (var n = 0; n < 60; n++) {
      logs.write('web-1-a', noise(12000, n));
    }
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.lines.length == 60);
    await tapKey(tester, 'kube.log.regex');
    await tester.enterText(
      field('kube.log.filter'),
      'a.{300}q',
    );
    await tester.pump();
    expect(i.log.buffer.scanning, isTrue);
    expect(find.textContaining('Masih menyaring'), findsWidgets);
    expect(find.textContaining('Tidak ada baris yang cocok'), findsNothing);
    await tester.enterText(field('kube.log.filter'), '');
    await tester.pump();
    expect(find.textContaining('Masih menyaring'), findsNothing);
    await finish(tester);
  });

  testWidgets('baris terpilih tetap terlihat setelah saringan dikosongkan', (
    tester,
  ) async {
    await startApi(tester);
    write(0, 300);
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.lines.length == 300);
    await tester.enterText(field('kube.log.filter'), 'baris 77');
    await tester.pump();
    await tester.tap(find.text('baris 77').last);
    await tester.pump();
    await tester.enterText(field('kube.log.filter'), '');
    await tester.pump();
    await tester.pump();
    expect(find.text('baris 77'), findsOneWidget);
    expect(find.text('baris 78'), findsOneWidget); // konteksnya ikut
    await finish(tester);
  });

  testWidgets('panel sumber: keadaan dan alasan; sembunyikan, hanya satu, '
      'semua', (tester) async {
    await startApi(tester);
    logs
      ..write('web-1-a', 'dari a')
      ..write('web-1-b', 'dari b');
    api.emit(FakeKubeApi.pods, {
      ...fakePod(logs, 'web-1-c', ns: 'default', owner: 'rs-1', labels: _labels,
          phase: 'Pending',
          states: {
            'app': {
              'waiting': {'reason': 'ImagePullBackOff'},
            },
          }),
    });
    logs.log('web-1-c');
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.lines.length == 2 &&
        i.log.sources.length == 3);
    await tapKey(tester, 'kube.log.sources');
    await pumpReal(tester, 5);
    final panel = find.byKey(const Key('kube.log.panel'));
    for (final t in ['web-1-a', 'web-1-b', 'web-1-c']) {
      expect(find.descendant(of: panel, matching: find.text(t)), findsOneWidget);
    }
    expect(find.textContaining('ImagePullBackOff'), findsWidgets);
    await tapKey(tester, 'kube.log.source.web-1-b/app');
    expect(texts(), ['dari a']);
    await tapKey(tester, 'kube.log.source.web-1-b/app');
    expect(texts(), hasLength(2));
    await tapKey(tester, 'kube.log.only.web-1-b/app');
    expect(texts(), ['dari b']);
    // Pod yang dibuat sesudahnya bukan "ini".
    logs.write('web-1-d', 'dari d');
    put('web-1-d', uid: 'pod-d');
    await pumpUntil(tester, () => i.counts.value.total == 3, reason: 'pod baru');
    await tester.pump();
    expect(texts(), ['dari b']);
    await tapKey(tester, 'kube.log.showAll');
    expect(texts(), hasLength(3));
    await finish(tester);
  });

  testWidgets('container dipilih di panel; pilihan terakhir tidak bisa '
      'dikosongkan', (tester) async {
    await startApi(tester);
    put('web-1-a', uid: 'pod-a', containers: ['app', 'proxy']);
    logs
      ..write('web-1-a', 'app a')
      ..write('web-1-a', 'proxy a', container: 'proxy');
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.lines.length == 2);
    // Lebih dari satu container: namanya ikut di baris.
    expect(
      find.descendant(
        of: find.byType(LogList),
        matching: find.text('web-1-a/proxy'),
      ),
      findsOneWidget,
    );
    await tapKey(tester, 'kube.log.sources');
    await tapKey(tester, 'kube.log.container.proxy');
    await pumpUntil(tester, () => i.lines.length == 1, reason: 'proxy dilepas');
    expect(i.log.options.containers, {'app'});
    await tapKey(tester, 'kube.log.container.app');
    expect(i.log.options.containers, isNull);
    await finish(tester);
  });

  testWidgets('sumber yang dibatasi dan baris yang dibuang disebut', (
    tester,
  ) async {
    await startApi(tester);
    for (var n = 0; n < 58; n++) {
      put('web-1-x$n');
    }
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.log.omitted == 10, reason: 'omitted');
    await pumpReal(tester);
    expect(find.textContaining('10 sumber lain tidak ditampilkan'),
        findsWidgets);
    i.log.buffer.maxLines = 10;
    final p = i.log.sources.first.pod;
    write(0, 25, pod: p);
    await pumpUntil(tester, () => i.log.buffer.dropped == 15);
    await pumpReal(tester, 4);
    expect(find.textContaining('15 baris lama dibuang'), findsOneWidget);
    await finish(tester);
  });

  // --- Cari ------------------------------------------------------------------

  Future<void> cmd(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(key);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    await tester.pump();
  }

  Future<void> enter(WidgetTester tester, {bool back = false}) async {
    if (back) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    if (back) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    await tester.pump();
  }

  Future<void> search(WidgetTester tester, String text) async {
    await cmd(tester, LogicalKeyboardKey.keyF);
    await tester.enterText(field('kube.log.search.field'), text);
    await tester.pump();
    await tester.pump();
  }

  String count(WidgetTester tester) => tester
      .widget<Text>(find.byKey(const Key('kube.log.search.count')))
      .data!;

  /// Potongan yang disorot di baris yang digambar.
  List<String> marked(WidgetTester tester) => [
    for (final e in find
        .descendant(of: find.byType(LogRow), matching: find.byType(RichText))
        .evaluate())
      ...() {
        final out = <String>[];
        (e.widget as RichText).text.visitChildren((s) {
          if (s is TextSpan && s.style?.backgroundColor != null) {
            out.add(s.text!);
          }
          return true;
        });
        return out;
      }(),
  ];

  testWidgets('cari: menyorot tanpa menyembunyikan, hitungan, Enter dan '
      'Shift+Enter, berhenti mengikuti; Esc menutup pencarian dulu', (
    tester,
  ) async {
    await startApi(tester);
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.log.sources.isNotEmpty);
    feed(i, 0, 300, (n) => n % 50 == 7 ? 'baris $n GAGAL total' : 'baris $n');
    await tester.pump();
    await search(tester, 'gagal');
    expect(i.lines, hasLength(300));
    expect(i.following, isTrue, reason: 'mengetik saja tidak memindahkan');
    expect(count(tester), '6 baris');

    // Dari dasar: tidak ada lagi sesudahnya, jadi yang terdekat di atas.
    await enter(tester);
    expect(count(tester), '6 dari 6');
    expect(i.following, isFalse);
    expect(seen(tester).map((e) => e.$1), contains(257));
    expect(marked(tester), ['GAGAL']);
    await enter(tester, back: true);
    expect(count(tester), '5 dari 6');
    expect(seen(tester).map((e) => e.$1), containsAll([206, 207, 208]));
    await tapKey(tester, 'kube.log.search.next');
    await tapKey(tester, 'kube.log.search.next');
    await tester.pump();
    expect(count(tester), '1 dari 6'); // berputar
    expect(seen(tester).map((e) => e.$1), containsAll([6, 7, 8]));
    await tapKey(tester, 'kube.log.search.prev');
    expect(count(tester), '6 dari 6');

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byKey(const Key('kube.log.search.field')), findsNothing);
    expect(marked(tester), isEmpty);
    expect(i.focusNode.hasFocus, isTrue);
    expect(loneDock!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(loneDock!.hasFocus, isFalse);
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('cari: kecocokan di layar tidak menggulir; baris baru menambah '
      'hitungan tanpa menggeser; yang sekarang terbuang pindah ke berikutnya', (
    tester,
  ) async {
    await startApi(tester);
    final i = await pumpLog(tester, settings: const LogSettings(wrap: true));
    await pumpUntil(tester, () => i.log.sources.isNotEmpty);
    i.log.buffer.maxLines = 100;
    String text(int n) => '${mixed(n)}${n % 10 == 5 ? ' jarum' : ''}';
    feed(i, 0, 100, text);
    await tester.pump();
    await search(tester, 'jarum');
    await enter(tester, back: true);
    await enter(tester, back: true);
    for (var k = 0; k < 4; k++) {
      await enter(tester, back: true);
    }
    final current = count(tester);
    expect(current, endsWith('dari 10'));
    final at = seen(tester);
    feed(i, 100, 120, text);
    await tester.pump();
    await tester.pump();
    expect(count(tester), endsWith('dari 10')); // 2 masuk, 2 terbuang
    expect(seen(tester), at);

    // Kecocokan yang sekarang (dan layarnya) terbuang.
    feed(i, 120, 200, text);
    await tester.pump();
    await tester.pump();
    expect(count(tester), '1 dari 10');
    expect(tester.takeException(), isNull);
    final before = seen(tester);
    await enter(tester);
    expect(count(tester), '2 dari 10');
    expect(before, isNotEmpty);
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('cari di baris sangat panjang: kecocokannya sendiri yang '
      'terlihat, dibungkus maupun tidak', (tester) async {
    await startApi(tester);
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.log.sources.isNotEmpty);
    feed(i, 0, 60, (n) => n == 20 ? '${'kata ' * 1500}JARUM${' kata' * 900}' : 'b $n');
    await tester.pump();
    await search(tester, 'jarum');
    await enter(tester);
    expect(marked(tester), ['JARUM']);
    i.update(i.settings.copyWith(wrap: true));
    await tester.pump();
    await enter(tester);
    expect(marked(tester), ['JARUM']);
    final para = tester.renderObject<RenderParagraph>(
      find.descendant(
        of: find.byType(LogRow),
        matching: find.byWidgetPredicate(
          (w) => w is RichText && w.text.toPlainText().contains('JARUM'),
        ),
      ),
    );
    final box = tester.getRect(find.byType(LogList));
    final y = para.localToGlobal(
      para.getOffsetForCaret(const TextPosition(offset: 7502), Rect.zero),
    ).dy;
    expect(y, inInclusiveRange(box.top, box.bottom - 10));
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('cari: Enter dua kali dalam satu frame, dan daftar yang sangat '
      'pendek: kecocokannya tetap terlihat, tidak tertutup tombol', (
    tester,
  ) async {
    await startApi(tester);
    final i = await pumpLog(tester, width: 560, height: 355);
    await pumpUntil(tester, () => i.log.sources.isNotEmpty);
    feed(i, 0, 40, (n) => n == 20
        ? '${'kata ' * 60}JARUM'
        : n == 10 ? 'JARUM di awal ${'kata ' * 60}' : 'b $n');
    await tester.pump();
    await search(tester, 'jarum');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    await tester.pump();
    expect(count(tester), '1 dari 2');
    expect(marked(tester), contains('JARUM'));
    for (final back in [false, true]) {
      await enter(tester, back: back);
      final row = find.ancestor(
        of: find.byWidgetPredicate((w) =>
            w is RichText && w.text.toPlainText().contains('JARUM')),
        matching: find.byType(LogRow),
      );
      expect(row, findsOneWidget);
      expect(
        tester.getRect(row).overlaps(
              tester.getRect(find.byKey(const Key('kube.log.latest'))),
            ),
        isFalse,
      );
    }
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('dock setinggi minimum: bilah cari, pemberitahuan, dan baris log '
      'tetap muat', (tester) async {
    await startApi(tester);
    logs.write('web-1-a', 'isi jarum');
    final i = await pumpLog(tester, width: 560, height: 290);
    await pumpUntil(tester, () => i.lines.length == 1);
    i.togglePause();
    await tester.enterText(field('kube.log.filter'), '(');
    await tapKey(tester, 'kube.log.regex');
    await cmd(tester, LogicalKeyboardKey.keyF);
    expect(tester.takeException(), isNull);
    expect(find.byKey(const Key('kube.log.search.field')).hitTestable(),
        findsOneWidget);
    feed(i, 0, 3, (n) => 'jarum $n');
    await tester.pump();
    expect(tester.getSize(find.byType(LogList)).height,
        greaterThanOrEqualTo(40));
    expect(tester.takeException(), isNull);
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('cari bersama saringan dan ekspresi; ekspresi yang letaknya '
      'tidak pasti menyorot seluruh baris; galat dijelaskan', (tester) async {
    await startApi(tester);
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.log.sources.isNotEmpty);
    feed(i, 0, 40, (n) => '${n.isEven ? 'GET' : 'POST'} /x status=${200 + n}');
    await tester.enterText(field('kube.log.filter'), 'post');
    await tester.pump();
    await search(tester, 'status=20');
    expect(i.lines, hasLength(20));
    expect(count(tester), '5 baris');
    await tester.enterText(field('kube.log.search.field'), r'=2[0]\d$');
    await tester.pump();
    expect(count(tester), 'Tidak ada');
    await tapKey(tester, 'kube.log.search.regex');
    expect(count(tester), '5 baris');
    expect(i.settings.regex, isFalse, reason: 'milik saringan');
    await enter(tester);
    expect(marked(tester), contains('=209'));
    await tester.enterText(field('kube.log.search.field'), r'(x?)*=209');
    await tester.pump();
    expect(marked(tester), ['POST /x status=209']);
    await tester.enterText(field('kube.log.search.field'), '(');
    await tester.pump();
    expect(count(tester), contains('tidak bisa dipakai'));
    expect(marked(tester), isEmpty);
    expect(i.lines, hasLength(20));
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('cari yang berat: hitungan disebut belum lengkap, selesai '
      'sendiri, dan tidak ada yang berjalan setelah ditutup', (tester) async {
    await startApi(tester);
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.log.sources.isNotEmpty);
    feed(i, 0, 25, (n) => '${noise(8000, n)}${n == 3 ? 'a${'b' * 300}q' : ''}');
    await tester.pump();
    await cmd(tester, LogicalKeyboardKey.keyF);
    await tapKey(tester, 'kube.log.search.regex');
    await tester.enterText(
        field('kube.log.search.field'), 'a.{300}q');
    await tester.pump();
    expect(count(tester), contains('masih mencari'));
    await pumpUntil(tester, () => !count(tester).contains('masih'),
        reason: 'selesai sendiri');
    expect(count(tester), '1 baris');
    await tester.enterText(
        field('kube.log.search.field'), 'a.{301}q');
    await tester.pump();
    expect(count(tester), contains('masih mencari'));
    loneDock!.close(i);
    await tester.pump();
    await finish(tester); // timer tersisa menggagalkan tes
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('⌘F hanya di dock: di luar tidak berubah; teks cari tidak '
      'tersimpan; muat di 800x520', (tester) async {
    await startApi(tester);
    logs.write('web-1-a', 'isi jarum');
    await pumpTab(tester, width: 800, height: 520);
    await openDetailLog(tester, 'web-1-a');
    await pumpUntil(tester, () => texts().isNotEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await cmd(tester, LogicalKeyboardKey.keyF);
    expect(find.byKey(const Key('kube.log.search.field')), findsNothing);
    item().focusNode.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.slash); // kolom saring juga
    final before = tester.getSize(find.byType(LogList)).height;
    await search(tester, 'jarum-rahasia');
    expect(tester.takeException(), isNull);
    expect(before - tester.getSize(find.byType(LogList)).height,
        lessThanOrEqualTo(36));
    expect(item().filter.text, '');
    late SharedPreferences prefs;
    await tester.runAsync(
      () async => prefs = await SharedPreferences.getInstance(),
    );
    for (final k in prefs.getKeys()) {
      expect('${prefs.get(k)}', isNot(contains('rahasia')));
    }
    // Tombolnya juga.
    await tapKey(tester, 'kube.log.search.close');
    expect(find.byKey(const Key('kube.log.search.field')), findsNothing);
    expect(tab!.dock.hasFocus, isTrue);
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('cari di sistem lain: Ctrl+F', (tester) async {
    await startApi(tester);
    final i = await pumpLog(tester);
    await tester.pump();
    await cmd(tester, LogicalKeyboardKey.keyF);
    expect(i.searching, isFalse);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    await tester.pump();
    expect(i.searching, isTrue);
    expect(i.searchFocus.hasFocus, isTrue);
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  /// Sampai tidak ada frame yang dijadwalkan: `tester.pump()` sesudahnya tidak
  /// menggambar apa-apa.
  Future<void> quiet(WidgetTester tester) async {
    for (var n = 0; n < 50 && tester.binding.hasScheduledFrame; n++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(tester.binding.hasScheduledFrame, isFalse, reason: 'log diam');
  }

  testWidgets('⌘F saat pencarian sudah terbuka dan log diam: fokus langsung ke '
      'kolomnya dan teksnya terpilih', (tester) async {
    await startApi(tester);
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.log.sources.isNotEmpty);
    feed(i, 0, 30, (n) => 'baris $n');
    await tester.pump();
    await search(tester, 'baris');
    await tester.tap(find.byType(LogRow).first);
    await tester.pump();
    expect(i.searchFocus.hasFocus, isFalse);
    await quiet(tester);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    // Sebelum pump apa pun.
    expect(i.searchFocus.hasFocus, isTrue);
    expect(i.searchText.selection,
        const TextSelection(baseOffset: 0, extentOffset: 5));
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('Home saat sudah di baris tertua dan log diam tidak menarik '
      'guliran berikutnya kembali ke atas', (tester) async {
    await startApi(tester);
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.log.sources.isNotEmpty);
    feed(i, 0, 300, (n) => 'baris $n');
    await tester.pump();
    i.focusNode.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.home);
    await tester.pump();
    await quiet(tester);
    expect(seen(tester).first.$1, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.home);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await tester.pump();
    await tester.pump();
    expect(seen(tester).first.$1, greaterThan(5));
    await finish(tester);
  });

  testWidgets('cari: kecocokan yang disembunyikan saringan tidak dianggap '
      'terbuang; layar ke baris terbaru, dan kembali saat dikosongkan', (
    tester,
  ) async {
    await startApi(tester);
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.log.sources.isNotEmpty);
    feed(i, 0, 300, (n) =>
        '${n >= 80 ? 'baru' : 'lama'} $n${n == 30 || n == 80 ? ' jarum' : ''}');
    await tester.pump();
    await search(tester, 'jarum');
    await enter(tester, back: true);
    await enter(tester, back: true);
    expect(i.currentMatch, 30);
    await tester.enterText(field('kube.log.filter'), 'baru');
    await tester.pump();
    await tester.pump();
    expect(i.following, isTrue);
    expect(seen(tester).last.$1, 299);
    expect(i.currentMatch, 30);
    await tester.enterText(field('kube.log.filter'), '');
    await tester.pump();
    await tester.pump();
    expect(seen(tester).map((e) => e.$1), contains(30));
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('cari: kecocokan yang terbuang selagi mengikuti tidak diganti '
      'dengan yang tidak pernah dituju', (tester) async {
    await startApi(tester);
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.log.sources.isNotEmpty);
    i.log.buffer.maxLines = 300;
    feed(i, 0, 300, (n) => 'b $n${n % 100 == 30 ? ' jarum' : ''}');
    await tester.pump();
    await search(tester, 'jarum');
    for (var k = 0; k < 3; k++) {
      await enter(tester, back: true);
    }
    expect(i.currentMatch, 30);
    await tester.enterText(field('kube.log.filter'), 'b 2');
    await tester.pump();
    expect(i.following, isTrue);
    feed(i, 300, 350, (n) => 'b $n');
    await tester.enterText(field('kube.log.filter'), '');
    await tester.pump();
    await tester.pump();
    expect(i.following, isTrue);
    expect(seen(tester).last.$1, 349);
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final back in [false, true]) {
    testWidgets('cari belum selesai: ${back ? 'Shift+Enter' : 'Enter'} dari '
        'dasar menunggu bagian yang terlihat, tidak melompat jauh ke atas; '
        'tindakan lain membatalkannya', (tester) async {
      await startApi(tester);
      final i = await pumpLog(tester);
      await pumpUntil(tester, () => i.log.sources.isNotEmpty);
      final needle = 'a${'b' * 300}q';
      feed(i, 0, 30, (n) =>
          '${n == 0 || n == 28 ? needle : ''}${noise(8000, n)}');
      await tester.pump();
      await cmd(tester, LogicalKeyboardKey.keyF);
      await tapKey(tester, 'kube.log.search.regex');

      Future<void> start(String text) async {
        await tester.enterText(field('kube.log.search.field'), text);
        await tester.pump();
        await pumpUntil(tester, () => (i.found.value?.count ?? 0) > 0);
        expect(i.found.value!.scanning, isTrue);
        await enter(tester, back: back);
        expect(i.found.value!.scanning, isTrue);
        expect(i.following, isTrue, reason: 'belum ke mana-mana');
        expect(i.currentMatch, isNull);
      }

      await start('a.{300}q');
      await pumpUntil(tester, () => i.currentMatch != null, reason: 'sampai');
      await tester.pump();
      expect(i.currentMatch, 28);
      expect(seen(tester).map((e) => e.$1), contains(28));

      // Memilih baris atau menggulir sesudahnya: tidak ada lompatan susulan.
      i.follow();
      await tester.pump();
      for (final other in [
        () => i.select(i.lines[25]),
        () => tester.state<LogListState>(find.byType(LogList)).scrollRows(-5),
        () => i.follow(),
      ]) {
        i
          ..follow()
          ..closeSearch(); // melupakan kecocokan yang dituju
        await tester.pump();
        await cmd(tester, LogicalKeyboardKey.keyF);
        await tester.enterText(field('kube.log.search.field'), '');
        await tester.pump();
        await start('a.{300}q');
        other();
        await tester.pump();
        final at = seen(tester);
        await pumpUntil(tester, () => !i.found.value!.scanning);
        await tester.pump();
        expect(i.currentMatch, isNull);
        expect(seen(tester), at);
      }
      await finish(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  testWidgets('saringan dikosongkan: tindakan terakhir yang menentukan, '
      'kecocokan yang dituju atau baris yang dipilih', (tester) async {
    await startApi(tester);
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.log.sources.isNotEmpty);
    feed(i, 0, 400, (n) => '${n % 10 == 0 ? 'puluh' : 'b'} $n'
        '${n == 50 ? ' jarum' : ''}');
    await tester.pump();
    Future<void> filter(String text) async {
      await tester.enterText(field('kube.log.filter'), text);
      await tester.pump();
      await tester.pump();
    }

    Iterable<int> rows() => seen(tester).map((e) => e.$1);
    await search(tester, 'jarum');
    await filter('puluh');
    i.select(i.lines.firstWhere((l) => l.seq == 300));
    i.searchFocus.requestFocus();
    await tester.pump();
    await enter(tester, back: true);
    expect(i.currentMatch, 50);
    await filter('');
    expect(rows(), contains(50));
    expect(rows(), isNot(contains(300)));

    // Memilih sesudahnya: barisnya yang menang.
    await filter('puluh');
    i.select(i.lines.firstWhere((l) => l.seq == 200));
    await filter('');
    expect(rows(), contains(200));

    // Kembali ke yang terbaru sesudahnya: tetap di sana.
    i.follow();
    await tester.pump();
    await filter('puluh');
    await filter('');
    expect(i.following, isTrue);
    expect(rows().last, 399);
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  test('teks yang disorot terbaca di kedua tema', () {
    double contrast(Color a, Color b) {
      final x = a.computeLuminance(), y = b.computeLuminance();
      return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
    }

    for (final p in [Palette.dark, Palette.light]) {
      for (final current in [true, false]) {
        final (bg, fg) = logMatchColors(p, current: current);
        for (final ground in [p.bg, p.accentSoft]) {
          expect(contrast(Color.alphaBlend(bg, ground), fg),
              greaterThanOrEqualTo(4.5));
        }
      }
    }
  });

  // --- Pilihan ---------------------------------------------------------------

  testWidgets('waktu, sebelumnya, batas baris, dan jeda', (tester) async {
    await startApi(tester);
    logs.write('web-1-a', 'instans lama');
    await tester.runAsync(() => logs.stop('web-1-a'));
    logs.restart('web-1-a');
    put('web-1-a', uid: 'pod-a');
    final at = logs.write('web-1-a', 'instans baru');
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.lines.length == 1);
    final t = DateTime.fromMicrosecondsSinceEpoch(at ~/ 1000);
    final clock = '${'${t.hour}'.padLeft(2, '0')}:'
        '${'${t.minute}'.padLeft(2, '0')}:${'${t.second}'.padLeft(2, '0')}.'
        '${'${t.millisecond}'.padLeft(3, '0')}';
    expect(find.textContaining(clock), findsNothing);
    await tapKey(tester, 'kube.log.time');
    expect(find.textContaining(clock), findsOneWidget);

    await tapKey(tester, 'kube.log.previous');
    expect(find.textContaining('sebelum container terakhir dimulai ulang'),
        findsOneWidget);
    await pumpUntil(tester, () => find.text('instans lama').evaluate().isNotEmpty,
        reason: 'previous');
    expect(find.text('instans baru'), findsNothing);
    await tapKey(tester, 'kube.log.previous');
    await pumpUntil(tester, () => find.text('instans baru').evaluate().isNotEmpty);

    await tester.tap(find.byKey(const Key('kube.log.tail')));
    await tester.pumpAndSettle(const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate, const Duration(seconds: 2));
    await tester.tap(find.text('100 baris terakhir'));
    await pumpReal(tester, 10);
    expect(i.log.options.tailLines, 100);

    await pumpUntil(
      tester,
      () => api.logStreams.where((s) => !s.closed).length == 2,
    );
    await tapKey(tester, 'kube.log.pause');
    await pumpUntil(tester, () => api.logStreams.every((s) => s.closed),
        reason: 'dijeda');
    expect(find.textContaining('Dijeda'), findsWidgets);
    await tapKey(tester, 'kube.log.pause');
    await pumpUntil(
      tester,
      () => api.logStreams.where((s) => !s.closed).length == 2,
      reason: 'lanjut',
    );
    await finish(tester);
  });

  testWidgets('tab lama tersembunyi melepas log; tampil lagi melanjutkan, '
      'kecuali pengguna sendiri yang menjeda', (tester) async {
    await startApi(tester);
    logs.write('web-1-a', 'a');
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => logs.openFollowers == 2);
    loneDock!.suspend(true);
    await pumpUntil(tester, () => api.logStreams.every((s) => s.closed));
    logs.write('web-1-a', 'b');
    loneDock!.suspend(false);
    await pumpUntil(tester, () => texts().join() == 'ab', reason: 'lanjut');
    i.togglePause();
    loneDock!.suspend(true);
    loneDock!.suspend(false);
    await pumpReal(tester);
    expect(i.log.paused, isTrue);
    await finish(tester);
  });

  // --- Salin -----------------------------------------------------------------

  testWidgets('salin: baris terpilih (klik, shift, ⌘) dan semua yang tampil, '
      'persis teks yang dibersihkan; tidak pernah tanpa diminta', (
    tester,
  ) async {
    await startApi(tester);
    logs
      ..write('web-1-a', 'satu \x1b[31mmerah\x1b[0m')
      ..write('web-1-a', 'dua https://contoh.test/x')
      ..write('web-1-a', 'tiga')
      ..write('web-1-a', 'empat');
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.lines.length == 4);
    await tester.tap(find.text('satu merah'));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.tap(find.text('tiga'));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.tap(find.text('dua https://contoh.test/x'));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    expect(copied, isEmpty);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    expect(copied, ['satu merah\ntiga']);

    Future<void> menu(String label) async {
      await tester.tap(find.byKey(const Key('kube.log.copy')));
      await pumpReal(tester, 20);
      await tester.tap(find.textContaining(label));
      await pumpReal(tester, 20);
    }

    await menu('Salin 2 baris terpilih');
    expect(copied.last, 'satu merah\ntiga');
    await menu('Salin semua yang tampil');
    expect(
      copied.last,
      'satu merah\ndua https://contoh.test/x\ntiga\nempat',
    );
    // Dari dua pod: asalnya ikut, supaya bisa dibedakan.
    logs.write('web-1-b', 'lain');
    await pumpUntil(tester, () => i.lines.length == 5);
    await tester.enterText(field('kube.log.filter'), 'a');
    await tester.pump();
    await menu('Salin semua yang tampil');
    expect(copied.last.split('\n').last, 'web-1-b  lain');
    await tester.pump(const Duration(seconds: 3));
    await finish(tester);
  });

  testWidgets('salin: baris terpilih yang sudah dibuang disebut jumlahnya', (
    tester,
  ) async {
    await startApi(tester);
    write(0, 6);
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.lines.length == 6);
    await tester.tap(find.text('baris 0'));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.tap(find.text('baris 3'));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    Future<void> copy() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await pumpReal(tester, 5);
    }

    i.log.buffer.maxLines = 3;
    i.refresh();
    await tester.pump();
    expect(find.textContaining('3 terpilih sudah dibuang'), findsOneWidget);
    await copy();
    expect(copied, ['baris 3']);
    expect(
      find.text('1 baris disalin. 3 baris terpilih lain sudah dibuang dari '
          'penyangga.'),
      findsOneWidget,
    );
    i.log.buffer.maxLines = 1;
    i.refresh();
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 1));
    await copy();
    await pumpUntil(
      tester,
      () => find.textContaining('Tidak ada yang disalin').evaluate().isNotEmpty,
      reason: 'pesan',
    );
    expect(copied, hasLength(1));
    expect(find.textContaining('Tidak ada yang disalin'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await finish(tester);
  });

  test('teks keadaan sumber terbaca di kedua tema', () {
    double contrast(Color a, Color b) {
      final x = a.computeLuminance(), y = b.computeLuminance();
      return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
    }

    for (final p in [Palette.dark, Palette.light]) {
      for (final s in LogSourceState.values) {
        expect(contrast(logStateColor(s, p), p.surface),
            greaterThanOrEqualTo(4.5), reason: '$s gelap=${p.isDark}');
      }
    }
  });

  // --- Diingat ---------------------------------------------------------------

  testWidgets('pengaturan diingat per workload setelah dibuka ulang; isi log '
      'dan teks saringan tidak pernah tersimpan', (tester) async {
    await startApi(tester);
    logs.write('web-1-a', 'rahasia-di-log');
    await pumpTab(tester);
    await nav(tester, 'apps/deployments', 'web');
    await openDetailLog(tester, 'web');
    await pumpUntil(tester, () => texts().isNotEmpty);
    await tapKey(tester, 'kube.log.time');
    await tapKey(tester, 'kube.log.wrap');
    await tapKey(tester, 'kube.log.regex');
    await tester.enterText(field('kube.log.filter'), 'token-yang-dicari');
    await tester.pump();
    await tester.tap(find.byTooltip('Tutup Log web'));
    await pumpReal(tester, 5);
    await tester.tap(find.byKey(const Key('kube.detail.log')));
    await pumpUntil(tester, () => find.byType(LogView).evaluate().isNotEmpty);
    expect(item().settings,
        const LogSettings(timestamps: true, wrap: true, regex: true));
    expect(item().filter.text, '');

    // Pod milik deployment yang sama memakai pengaturan yang sama.
    await nav(tester, '/pods', 'web-1-a');
    await openDetailLog(tester, 'web-1-a');
    await pumpUntil(tester, () => tab!.dock.items.length == 2);
    expect(item().settings.wrap, isTrue);

    late SharedPreferences prefs;
    await tester.runAsync(
      () async => prefs = await SharedPreferences.getInstance(),
    );
    final all = [for (final k in prefs.getKeys()) '$k=${prefs.get(k)}'].join();
    expect(all, contains('kube.logs.'));
    expect(all, isNot(contains('rahasia-di-log')));
    expect(all, isNot(contains('token-yang-dicari')));
    await finish(tester);
  });

  testWidgets('container yang diingat sudah tidak ada: baca semua', (
    tester,
  ) async {
    await startApi(tester);
    logs.write('web-1-a', 'isi');
    final i = await pumpLog(tester,
        settings: const LogSettings(containers: {'dulu-ada'}));
    await pumpUntil(tester, () => i.lines.length == 1, reason: 'dibaca semua');
    expect(i.log.options.containers, isNull);
    await finish(tester);
  });

  test('kunci workload: pod memakai pemiliknya, hash ReplicaSet dibuang', () {
    Map<String, dynamic> o(String name, {String? hash, List<String>? owner}) => {
      'metadata': {
        'name': name,
        'namespace': 'shop',
        'labels': {'pod-template-hash': ?hash},
        if (owner != null)
          'ownerReferences': [
            {'apiVersion': owner[0], 'kind': owner[1], 'name': owner[2],
              'uid': 'u', 'controller': true},
          ],
      },
    };
    const dep = 'apps/Deployment|shop/web';
    expect(logWorkloadKey(FakeKubeApi.deployments, o('web')), dep);
    expect(
      logWorkloadKey(
        FakeKubeApi.pods,
        o('web-7d9f-x', hash: '7d9f', owner: ['apps/v1', 'ReplicaSet', 'web-7d9f']),
      ),
      dep,
    );
    expect(
      logWorkloadKey(
        FakeKubeApi.pods,
        o('db-0', owner: ['apps/v1', 'StatefulSet', 'db']),
      ),
      'apps/StatefulSet|shop/db',
    );
    expect(logWorkloadKey(FakeKubeApi.pods, o('lepas')), '/Pod|shop/lepas');
  });

  // --- Tampilan --------------------------------------------------------------

  test('warna 50 sumber: berbeda semua dan terbaca di kedua tema', () {
    double contrast(Color a, Color b) {
      final x = a.computeLuminance(), y = b.computeLuminance();
      return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
    }

    for (final p in [Palette.dark, Palette.light]) {
      final colors = [for (var i = 0; i < 50; i++) logSourceColor(i, p)];
      expect(colors.toSet(), hasLength(50));
      for (final (i, c) in colors.indexed) {
        for (final bg in [p.bg, p.accentSoft]) {
          expect(contrast(c, bg), greaterThanOrEqualTo(4.5), reason: '$i $bg');
        }
      }
    }
  });

  test('nama pod panjang dipendekkan di tengah, ujungnya tetap', () {
    expect(shortenMiddle('web-1-a', 20), 'web-1-a');
    final s = shortenMiddle('layanan-pembayaran-internal-7d9f8b6c5-x2x4z', 24);
    expect(s, hasLength(24));
    expect(s, endsWith('-x2x4z'));
    expect(s, startsWith('layanan'));
    expect(s, contains('…'));

    // Nama container yang panjang tidak memakan ujung nama pod.
    const c = 'pengumpul-metrik-tambahan';
    final both = shortenSource('web-layanan-pembayaran-7d9f8b6c5-x2x4z', c, 24);
    expect(both.length, lessThanOrEqualTo(24));
    expect(both, contains('-x2x4z/'));
    expect(shortenSource('web-1', 'app', 24), 'web-1/app');
  });

  testWidgets('jendela terkecil dengan dock: pesan kosong, menyambung, dan '
      'gagal tetap muat', (tester) async {
    await startApi(tester);
    logs.write('web-1-a', 'isi');
    await pumpTab(tester, width: 800, height: 520);
    await openDetailLog(tester, 'web-1-a');
    await pumpUntil(tester, () => texts().isNotEmpty);
    await tester.tap(find.byKey(const Key('kube.detail.close')));
    await tester.pump();
    await tester.enterText(field('kube.filter'), 'tidak-ada');
    await tester.pump();
    expect(tester.takeException(), isNull, reason: 'saringan tabel');
    // Daftar navigasi dibangun seperlunya dan areanya pendek: gulir sendiri.
    final navList = Scrollable.of(
      tester.element(
        find
            .byWidgetPredicate(
              (w) => '${w.key}'.contains('kube.nav.') && w is! Scrollable,
            )
            .first,
      ),
    ).position;
    final maps = find.byKey(const Key('kube.nav./configmaps'));
    for (var at = 0.0; maps.hitTestable().evaluate().isEmpty; at += 30) {
      expect(at, lessThan(3000), reason: 'ConfigMaps tidak ditemukan');
      navList.jumpTo(math.min(at, navList.maxScrollExtent));
      await tester.pump();
    }
    await tester.tap(find.byKey(const Key('kube.nav./configmaps')));
    await pumpUntil(tester,
        () => find.textContaining('Tidak ada configmaps').evaluate().isNotEmpty);
    expect(tester.takeException(), isNull, reason: 'kosong');
    api.override('/version', 'rusak', status: 500);
    await tester.tap(find.byKey(const Key('kube.reconnect')));
    await tester.pump();
    expect(tester.takeException(), isNull, reason: 'menyambung');
    await pumpUntil(tester,
        () => find.textContaining('Gagal tersambung').evaluate().isNotEmpty,
        reason: 'gagal');
    expect(tester.takeException(), isNull, reason: 'gagal');
    expect(find.text('isi'), findsOneWidget);
    await finish(tester);
  });

  testWidgets('baris panjang: digulir mendatar, nama pod tetap di tempat', (
    tester,
  ) async {
    await startApi(tester);
    logs.write('web-1-a', '${'x' * 3000}UJUNG');
    final i = await pumpLog(tester);
    await pumpUntil(tester, () => i.lines.length == 1);
    await tester.pump();
    expect(find.textContaining('UJUNG'), findsNothing);
    final name = find.descendant(
      of: find.byType(LogList),
      matching: find.text('web-1-a'),
    );
    final at = tester.getTopLeft(name);
    final p = TestPointer(1, PointerDeviceKind.mouse)
      ..hover(tester.getCenter(find.byType(LogList)));
    await tester.sendEventToBinding(p.scroll(const Offset(1e6, 0)));
    await tester.pump();
    expect(find.textContaining('UJUNG'), findsOneWidget);
    expect(tester.getTopLeft(name), at);
    await finish(tester);
  });

  for (final size in [const Size(800, 520), const Size(1440, 900)]) {
    testWidgets('muat di ${size.width.round()}x${size.height.round()}, '
        'termasuk maksimal dan panel sumber', (tester) async {
      await startApi(tester);
      const long = 'web-1-nama-pod-yang-sangat-panjang-sekali-7d9f8b6c5-x2x4z';
      put(long);
      logs
        ..write(long, 'isi ${'panjang ' * 400}')
        ..write('web-1-a', 'pendek');
      await pumpTab(tester, width: size.width, height: size.height);
      await nav(tester, 'apps/deployments', 'web');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await openDetailLog(tester, 'web');
      await pumpUntil(tester, () => texts().length == 2);
      for (final k in [
        'kube.log.sources',
        'kube.log.time',
        'kube.log.wrap',
        'kube.dock.maximize',
        'kube.log.previous',
      ]) {
        await tapKey(tester, k);
        await pumpReal(tester, 3);
        expect(tester.takeException(), isNull, reason: k);
      }
      await finish(tester);
    });
  }

  // --- Beban -----------------------------------------------------------------

  testWidgets('log deras: isi tab cluster tidak digambar ulang, dan hanya '
      'baris di layar yang dibangun', (tester) async {
    await startApi(tester);
    write(0, 5000);
    var content = 0;
    final i = await pumpLog(
      tester,
      settings: const LogSettings(tailLines: 5000),
      child: Builder(
        builder: (_) {
          content++;
          return const SizedBox();
        },
      ),
    );
    // Dua pod berbagi 5.000 baris penyangga.
    await pumpUntil(tester, () => i.lines.length >= 2500, reason: 'ekor');
    await tester.pump();
    content = 0;
    final visible = find.byType(LogRow).evaluate().length;
    expect(visible, lessThan(60));

    LogRow.debugBuilds = 0;
    var ticks = 0;
    i.log.addListener(() => ticks++);
    write(5000, 5003);
    await pumpUntil(tester, () => i.lines.last.text == 'baris 5002');
    await tester.pump();
    // Mengikuti: hanya baris baru yang dibangun, yang lama dipakai ulang.
    expect(ticks, greaterThan(0));
    expect(LogRow.debugBuilds, lessThanOrEqualTo(3 + 2));
    expect(content, 0);

    // Membaca di atas: baris baru di luar layar tidak membangun apa-apa.
    i.stopFollowing();
    final p = TestPointer(1, PointerDeviceKind.mouse)
      ..hover(tester.getCenter(find.byType(LogList)));
    await tester.sendEventToBinding(p.scroll(const Offset(0, -2000)));
    await tester.pump();
    LogRow.debugBuilds = 0;
    write(5003, 5500);
    await pumpUntil(tester, () => i.lines.last.text == 'baris 5499');
    await tester.pump();
    // Sliver baris baru membangun satu anak untuk mengukur dirinya.
    expect(LogRow.debugBuilds, lessThanOrEqualTo(1));
    expect(content, 0);

    // Dengan saringan: baris yang tidak cocok tidak membangun baris.
    i.filter.text = 'baris 54';
    await pumpUntil(tester, () => !i.log.buffer.scanning);
    await tester.pump();
    final shown = i.lines.length;
    LogRow.debugBuilds = 0;
    final total = i.counts.value.total + i.counts.value.dropped;
    write(6000, 6200);
    await pumpUntil(tester,
        () => i.counts.value.total + i.counts.value.dropped >= total + 200);
    await tester.pump();
    expect(i.lines.length, shown);
    expect(LogRow.debugBuilds, 0);
    expect(content, 0);
    await finish(tester);
  });
}
