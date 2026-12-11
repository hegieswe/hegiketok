// Panel detail: Ringkasan, Event, Relasi, YAML, dan keamanan Secret — berdiri
// sendiri (ResourceDetail) maupun dibuka dari tabel di ClusterView. Semua lalu
// lintas ke FakeKubeApi di 127.0.0.1; semua nilai rahasia palsu.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_view.dart';
import 'package:nexus_term/src/features/kube/resource_detail.dart';
import 'package:nexus_term/src/features/kube/resource_table.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/relations.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';

void main() {
  late FakeKubeApi api;
  late ClusterSession session;
  String? clipboard;

  setUpAll(useRealHttpForFakeApi);

  Future<void> start(WidgetTester tester) async {
    clipboard = null;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.runAsync(() async => api = await FakeKubeApi.start());
    seedRelations(api);
    session = fakeSession(api, namespace: 'default');
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    session.dispose();
    await pumpUntil(
      tester,
      () => api.openConnections == 0,
      reason: 'koneksi fake tertutup',
    );
    await tester.runAsync(api.close);
    await tester.pump(const Duration(seconds: 5));
  }

  Future<Map<String, dynamic>> get(
    WidgetTester tester,
    KubeResourceType t,
    String name,
  ) async {
    late Map<String, dynamic> o;
    await tester.runAsync(
      () async => o = await session.client!.getJson(
        t.path(namespace: 'default', name: name),
      ),
    );
    return o;
  }

  void size(WidgetTester tester, double w, double h) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(w, h);
    addTearDown(tester.view.reset);
  }

  /// Panel saja, tanpa ClusterView.
  Future<void> pumpDetail(
    WidgetTester tester,
    KubeResourceType type,
    Map<String, dynamic> object, {
    void Function(RelatedRef)? onNavigate,
  }) async {
    size(tester, 520, 900);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: ResourceDetail(
            session: session,
            type: type,
            object: object,
            onNavigate: onNavigate ?? (_) {},
          ),
        ),
      ),
    );
  }

  Future<void> connect(WidgetTester tester) async {
    unawaited(session.connect());
    await pumpUntil(tester, () => session.connected, reason: 'tersambung');
  }

  Future<void> tab(WidgetTester tester, String id) async {
    await tester.tap(find.byKey(Key('kube.detail.tab.$id')));
    await tester.pump();
  }

  /// Seluruh teks yang ada di pohon (termasuk RichText dan tooltip).
  String allText(WidgetTester tester) {
    final b = StringBuffer();
    for (final w in tester.allWidgets) {
      if (w is RichText) b.writeln(w.text.toPlainText());
      if (w is EditableText) b.writeln(w.controller.text);
      if (w is Tooltip) b.writeln(w.message ?? w.richMessage?.toPlainText());
      if (w is Semantics) {
        b
          ..writeln(w.properties.label)
          ..writeln(w.properties.value);
      }
    }
    return b.toString();
  }

  void expectNoSecret(WidgetTester tester, {List<String> except = const []}) {
    final text = allText(tester);
    for (final v in fakeSecretValues) {
      if (!except.contains(v)) expect(text, isNot(contains(v)));
    }
  }

  testWidgets('Ringkasan: status, label, anotasi diringkas, kondisi, '
      'container', (tester) async {
    await start(tester);
    await connect(tester);
    final o = await get(tester, FakeKubeApi.pods, 'web-1-b');
    final long = 'x' * 500;
    o['metadata']['annotations'] = {
      'catatan': long,
      'kubectl.kubernetes.io/last-applied-configuration': '{"a":1}',
      for (var i = 0; i < 9; i++) 'anotasi-$i': 'v$i',
    };
    o['status']['conditions'] = [
      {
        'type': 'Ready',
        'status': 'False',
        'reason': 'ContainersNotReady',
        'message': 'containers with unready status: [app]',
      },
      {'type': 'PodScheduled', 'status': 'True'},
    ];
    await pumpDetail(tester, FakeKubeApi.pods, o);
    expect(find.text('web-1-b'), findsOneWidget);
    expect(find.text('CrashLoopBackOff'), findsWidgets);
    expect(find.text('app=web'), findsOneWidget);
    expect(find.text('nginx:1.27'), findsOneWidget);
    expect(find.text('ContainersNotReady'), findsOneWidget);
    expect(find.textContaining('unready status'), findsOneWidget);

    final text = allText(tester);
    expect(text, isNot(contains(long)));
    expect(text, contains('xxxx'));
    expect(text, isNot(contains('last-applied')));
    expect(find.text('anotasi-8'), findsNothing);
    await tester.ensureVisible(find.byKey(const Key('kube.detail.ann.all')));
    await tester.tap(find.byKey(const Key('kube.detail.ann.all')));
    await tester.pump();
    expect(find.text('anotasi-8', skipOffstage: false), findsOneWidget);
    await finish(tester);
  });

  testWidgets('Event: hanya milik objek (fieldSelector uid), saring '
      'peringatan, langsung', (tester) async {
    await start(tester);
    Map<String, dynamic> event(
      String name,
      String uid,
      String type,
      String msg,
      int minutes,
    ) => {
      'metadata': {'name': name, 'namespace': 'default'},
      'involvedObject': {'kind': 'Pod', 'name': 'web-1-b', 'uid': uid},
      'type': type,
      'reason': type == 'Warning' ? 'BackOff' : 'Pulled',
      'message': msg,
      'count': 7,
      'lastTimestamp': DateTime.now()
          .toUtc()
          .subtract(Duration(minutes: minutes))
          .toIso8601String(),
    };
    api.addObjects(FakeKubeApi.events, [
      event('a', 'pod-b', 'Normal', 'image sudah ada', 9),
      event('b', 'pod-b', 'Warning', 'container gagal', 2),
      event('c', 'pod-lain', 'Warning', 'bukan milik objek ini', 1),
    ]);
    await connect(tester);
    final o = await get(tester, FakeKubeApi.pods, 'web-1-b');
    await pumpDetail(tester, FakeKubeApi.pods, o);
    // Belum ada permintaan event sebelum tab-nya dibuka.
    expect(api.requestUris.where((u) => u.path.endsWith('/events')), isEmpty);
    await tab(tester, 'event');
    await pumpUntil(
      tester,
      () => find.text('container gagal').evaluate().isNotEmpty,
      reason: 'event',
    );
    final uris = api.requestUris.where((u) => u.path.endsWith('/events'));
    for (final u in uris) {
      expect(u.path, '/api/v1/namespaces/default/events');
      expect(u.queryParameters['fieldSelector'], 'involvedObject.uid=pod-b');
    }
    expect(find.text('image sudah ada'), findsOneWidget);
    expect(find.text('bukan milik objek ini'), findsNothing);
    // Terbaru di atas.
    expect(
      tester.getTopLeft(find.text('container gagal')).dy,
      lessThan(tester.getTopLeft(find.text('image sudah ada')).dy),
    );

    await tester.tap(find.byKey(const Key('kube.detail.events.warnings')));
    await tester.pump();
    expect(find.text('image sudah ada'), findsNothing);
    expect(find.text('container gagal'), findsOneWidget);

    await pumpUntil(tester, () => api.activeWatches == 1, reason: 'watch');
    api.emit(
      FakeKubeApi.events,
      event('d', 'pod-b', 'Warning', 'peringatan baru', 0),
    );
    await pumpUntil(
      tester,
      () => find.text('peringatan baru').evaluate().isNotEmpty,
      reason: 'event langsung',
    );
    // Pindah tab → watch event berhenti.
    await tab(tester, 'ringkasan');
    await pumpUntil(tester, () => api.activeWatches == 0, reason: 'berhenti');
    await finish(tester);
  });

  testWidgets('Event 403 → alasan + Coba lagi', (tester) async {
    await start(tester);
    api.forbid('/api/v1/namespaces/default/events');
    await connect(tester);
    final o = await get(tester, FakeKubeApi.pods, 'web-1-b');
    await pumpDetail(tester, FakeKubeApi.pods, o);
    await tab(tester, 'event');
    await pumpUntil(
      tester,
      () => find
          .textContaining('Tidak ada izin list events')
          .evaluate()
          .isNotEmpty,
      reason: 'alasan',
    );
    api.unforbid('/api/v1/namespaces/default/events');
    await tester.tap(find.text('Coba lagi'));
    await pumpUntil(
      tester,
      () => find.textContaining('Tidak ada event').evaluate().isNotEmpty,
      reason: 'pulih',
    );
    await finish(tester);
  });

  testWidgets('Relasi: pemilik + turunan, klik → onNavigate; satu relasi 403 '
      'tidak menggagalkan yang lain', (tester) async {
    await start(tester);
    await connect(tester);
    final got = <RelatedRef>[];
    await pumpDetail(
      tester,
      FakeKubeApi.replicaSets,
      await get(tester, FakeKubeApi.replicaSets, 'web-1'),
      onNavigate: got.add,
    );
    await tab(tester, 'relasi');
    await pumpUntil(
      tester,
      () => find.text('web-1-a').evaluate().isNotEmpty,
      reason: 'pod',
    );
    await tester.tap(find.byKey(const Key('kube.rel.apps/deployments/web')));
    await tester.tap(find.byKey(const Key('kube.rel./pods/web-1-b')));
    expect(got.map((r) => '${r.type.plural}/${r.name}'), [
      'deployments/web',
      'pods/web-1-b',
    ]);

    api.forbid('/api/v1/namespaces/default/pods');
    await pumpDetail(
      tester,
      FakeKubeApi.deployments,
      await get(tester, FakeKubeApi.deployments, 'web'),
    );
    await tab(tester, 'relasi');
    await pumpUntil(
      tester,
      () =>
          find.textContaining('Tidak ada izin list pods').evaluate().isNotEmpty,
      reason: 'alasan pod',
    );
    expect(
      find.byKey(const Key('kube.rel.apps/replicasets/web-1')),
      findsOneWidget,
    );
    await finish(tester);
  });

  testWidgets('Relasi: jawaban untuk objek yang sudah diganti diabaikan', (
    tester,
  ) async {
    await start(tester);
    await connect(tester);
    final web = await get(tester, FakeKubeApi.services, 'web');
    final job = await get(tester, FakeKubeApi.jobs, 'c-1');
    api.latency = const Duration(milliseconds: 80);
    await pumpDetail(tester, FakeKubeApi.services, web);
    await tab(tester, 'relasi');
    await pumpReal(tester, 2);
    await pumpDetail(tester, FakeKubeApi.jobs, job);
    await tab(tester, 'relasi');
    await pumpUntil(
      tester,
      () => find.text('c-1-x').evaluate().isNotEmpty,
      reason: 'pod job',
    );
    await pumpReal(tester, 20);
    expect(find.text('web-1-a'), findsNothing);
    // Ditutup selagi meminta: tidak ada galat tertinggal.
    await tab(tester, 'ringkasan');
    await tab(tester, 'relasi');
    await tester.pumpWidget(const SizedBox());
    await pumpReal(tester, 20);
    expect(tester.takeException(), isNull);
    api.latency = Duration.zero;
    await finish(tester);
  });

  testWidgets('YAML: hanya-baca, apiVersion/kind ada, tanpa managedFields, '
      'bisa disalin', (tester) async {
    await start(tester);
    await connect(tester);
    final o = await get(tester, FakeKubeApi.pods, 'web-1-a')
      ..remove('kind') // item LIST tidak menyertakannya
      ..remove('apiVersion');
    o['metadata']['managedFields'] = [
      {'manager': 'kubectl'},
    ];
    await pumpDetail(tester, FakeKubeApi.pods, o);
    await tab(tester, 'yaml');
    final text = allText(tester);
    expect(text, contains('apiVersion: v1'));
    expect(text, contains('kind: Pod'));
    expect(text, contains('image: nginx:1.27'));
    expect(text, isNot(contains('managedFields:')));
    expect(find.byType(EditableText), findsNothing);

    await tester.tap(find.byKey(const Key('kube.detail.yaml.copy')));
    await tester.pump();
    expect(clipboard, startsWith('apiVersion: v1\nkind: Pod\nmetadata:\n'));
    expect(clipboard, isNot(contains('managedFields')));
    expect(find.textContaining('disalin'), findsOneWidget);
    await finish(tester);
  });

  testWidgets('Secret: tertutup; "Tampilkan" membuka satu kunci saja; biner '
      'hanya ukuran; YAML & salinan selalu tersamar; debugPrint bersih', (
    tester,
  ) async {
    final logs = <String>[];
    final old = debugPrint;
    debugPrint = (m, {wrapWidth}) => logs.add(m ?? '');
    try {
      await start(tester);
      await connect(tester);
      await pumpDetail(
        tester,
        FakeKubeApi.secrets,
        await get(tester, FakeKubeApi.secrets, 'kredensial'),
      );
      expect(find.text('password'), findsOneWidget);
      expect(find.text('token'), findsOneWidget);
      expect(find.text('••••••'), findsNWidgets(3));
      expect(find.text('${fakePassword.length} byte'), findsOneWidget);
      expect(find.text('contoh'), findsOneWidget); // anotasi biasa tampil
      expectNoSecret(tester);
      expect(allText(tester), isNot(contains('last-applied')));
      // Tertutup: tidak ada yang bisa disalin.
      expect(find.byKey(const Key('kube.secret.copy.password')), findsNothing);

      Finder show(String k) => find.byKey(Key('kube.secret.show.$k'));
      await tester.tap(show('password'));
      await tester.pump();
      expect(find.text(fakePassword), findsOneWidget);
      expectNoSecret(tester, except: [fakePassword]);

      await tester.tap(find.byKey(const Key('kube.secret.copy.password')));
      await tester.pump();
      expect(clipboard, fakePassword);
      expect(find.textContaining('disalin'), findsOneWidget);

      // Pilih semua + salin di Ringkasan tidak membawa nilai yang terbuka.
      tester
          .state<SelectableRegionState>(find.byType(SelectableRegion))
          .selectAll();
      await tester.pump();
      Actions.invoke(
        tester.element(find.text('Opaque')),
        CopySelectionTextIntent.copy,
      );
      await tester.pump();
      expect(clipboard, contains('Opaque'));
      expect(clipboard, isNot(contains(fakePassword)));

      // Kunci lain dibuka → yang sebelumnya tertutup lagi.
      await tester.tap(show('token'));
      await tester.pump();
      expect(find.text(fakeToken), findsOneWidget);
      expectNoSecret(tester, except: [fakeToken]);
      await tester.tap(show('token')); // Sembunyikan
      await tester.pump();
      expectNoSecret(tester);

      await tester.tap(show('kunci.bin'));
      await tester.pump();
      expect(find.textContaining('Data biner (5 byte)'), findsOneWidget);
      expect(find.byKey(const Key('kube.secret.copy.kunci.bin')), findsNothing);
      expect(allText(tester), isNot(contains('�')));

      // YAML tersamar, juga saat sebuah kunci baru saja dibuka.
      await tester.tap(show('password'));
      await tester.pump();
      await tab(tester, 'yaml');
      expectNoSecret(tester);
      expect(allText(tester), contains('password: ••••••'));
      expect(allText(tester), isNot(contains('last-applied')));
      await tester.tap(find.byKey(const Key('kube.detail.yaml.copy')));
      await tester.pump();
      for (final v in fakeSecretValues) {
        expect(clipboard, isNot(contains(v)));
      }
      expect(clipboard, isNot(contains('last-applied')));
      // Kembali ke Ringkasan → tertutup lagi.
      await tab(tester, 'ringkasan');
      expectNoSecret(tester);
      await finish(tester);
    } finally {
      debugPrint = old;
    }
    for (final v in fakeSecretValues) {
      expect(logs.join('\n'), isNot(contains(v)));
    }
  });

  testWidgets('Secret: nilai yang terbuka tertutup saat objek berganti atau '
      'berubah; base64 rusak tidak bocor', (tester) async {
    await start(tester);
    await connect(tester);
    final a = await get(tester, FakeKubeApi.secrets, 'kredensial');
    final show = find.byKey(const Key('kube.secret.show.password'));
    await pumpDetail(tester, FakeKubeApi.secrets, a);
    await tester.tap(show);
    await tester.pump();
    expect(find.text(fakePassword), findsOneWidget);

    // Objek sama, versi baru.
    api.emit(FakeKubeApi.secrets, fakeSecret(password: 'palsu-berikutnya'));
    final b = await get(tester, FakeKubeApi.secrets, 'kredensial');
    await pumpDetail(tester, FakeKubeApi.secrets, b);
    expectNoSecret(tester);
    expect(allText(tester), isNot(contains('palsu-berikutnya')));
    await tester.tap(show);
    await tester.pump();
    expect(find.text('palsu-berikutnya'), findsOneWidget);

    // Objek lain dengan kunci bernama sama.
    await pumpDetail(tester, FakeKubeApi.secrets, {
      ...fakeSecret(uid: 'sec-2'),
      'data': {'password': 'bukan base64 %%%'},
    });
    expect(allText(tester), isNot(contains('palsu-berikutnya')));
    await tester.tap(show);
    await tester.pump();
    expect(find.textContaining('tidak bisa dibaca'), findsOneWidget);
    expect(allText(tester), isNot(contains('%%%')));
    expect(tester.takeException(), isNull);
    await finish(tester);
  });

  // --- Di dalam ClusterView --------------------------------------------------

  final panel = find.byKey(const Key('kube.detail'));

  Future<void> pumpView(
    WidgetTester tester, {
    double width = 1280,
    double height = 800,
  }) async {
    size(tester, width, height);
    unawaited(session.connect());
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: ClusterView(session: session, settings: session.settings),
        ),
      ),
    );
    await pumpUntil(
      tester,
      () => find.text('web-1-a').evaluate().isNotEmpty,
      reason: 'tabel',
    );
    await pumpUntil(tester, () => api.activeWatches == 1, reason: 'watch');
  }

  Finder inPanel(Finder f) => find.descendant(of: panel, matching: f);

  Future<void> esc(WidgetTester tester) async {
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
  }

  testWidgets('klik baris membuka panel; Esc/tombol menutup; pilihan dan '
      'gulir tabel tetap; Enter & panah', (tester) async {
    await start(tester);
    api.addObjects(FakeKubeApi.pods, [
      for (var i = 0; i < 100; i++) pod('zz-${i.toString().padLeft(3, '0')}'),
    ]);
    await pumpView(tester);
    ScrollPosition pos() => Scrollable.of(
      tester.element(find.byKey(const ValueKey('kube.cell.name')).first),
    ).position;
    pos().jumpTo(900);
    await tester.pump();
    await tester.tap(find.text('zz-030'));
    await tester.pump();
    expect(panel, findsOneWidget);
    expect(inPanel(find.text('zz-030')), findsOneWidget);
    expect(pos().pixels, 900);
    // Panel di samping: tabel masih terlihat.
    expect(
      tester.getRect(panel).left,
      greaterThan(tester.getRect(find.text('zz-031')).left),
    );

    await esc(tester);
    expect(panel, findsNothing);
    expect(pos().pixels, 900);

    // Panah memindah pilihan, Enter membuka.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(panel, findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(inPanel(find.text('zz-031')), findsOneWidget);
    await tester.tap(find.byKey(const Key('kube.detail.close')));
    await tester.pump();
    expect(panel, findsNothing);

    // Esc di saringan berisi teks mengosongkan saringan dulu.
    await tester.tap(find.text('zz-030'));
    await tester.pump();
    await tester.enterText(
      find.descendant(
        of: find.byKey(const Key('kube.filter')),
        matching: find.byType(EditableText),
      ),
      'zz',
    );
    await tester.pump();
    await esc(tester);
    expect(panel, findsOneWidget);
    await esc(tester);
    expect(panel, findsNothing);
    await finish(tester);
  });

  testWidgets('panah/Enter dengan ⌘/Ctrl/Alt bukan milik tabel', (
    tester,
  ) async {
    await start(tester);
    await pumpView(tester);
    await tester.tap(find.text('web-1-a'));
    await tester.pump();
    await esc(tester);
    for (final m in [
      LogicalKeyboardKey.metaLeft,
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.altLeft,
    ]) {
      await tester.sendKeyDownEvent(m);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(m);
      await tester.pump();
      expect(panel, findsNothing);
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(inPanel(find.text('web-1-a')), findsOneWidget);
    await finish(tester);
  });

  testWidgets('baris terpilih yang belum ada: digulir saat datang, kecuali '
      'pengguna sudah menggulir atau menyaring', (tester) async {
    size(tester, 812, 400);
    final all = [
      for (var i = 0; i < 100; i++) pod('p-${i.toString().padLeft(3, '0')}'),
    ];
    Future<void> table(
      String? selected,
      List<Map<String, dynamic>> items, [
      String query = '',
    ]) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: ResourceTable(
              type: FakeKubeApi.pods,
              items: items,
              selectedKey: selected,
              query: query,
            ),
          ),
        ),
      );
      await tester.pump();
    }

    double pixels() => Scrollable.of(
      tester.element(find.byKey(const ValueKey('kube.cell.name')).first),
    ).position.pixels;
    final first = all.sublist(0, 50);

    await table(null, first);
    await table('default/p-090', first);
    expect(pixels(), 0);
    await table('default/p-090', all);
    expect(find.text('p-090'), findsOneWidget);

    // Roda tetikus selagi menunggu → tidak ditarik lagi.
    await table('default/p-095', first);
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    mouse.hover(tester.getCenter(find.byType(ResourceTable)));
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, -200)));
    await tester.pump();
    final at = pixels();
    await table('default/p-095', all);
    expect(pixels(), at);

    // Saringan berubah selagi menunggu → tidak ditarik lagi.
    await table('default/p-099', first);
    await table('default/p-099', first, 'p-0');
    final before = pixels();
    await table('default/p-099', all, 'p-0');
    expect(pixels(), before);
  });

  testWidgets('jendela sempit: panel menutupi tabel, gulir tetap setelah '
      'ditutup', (tester) async {
    await start(tester);
    api.addObjects(FakeKubeApi.pods, [
      for (var i = 0; i < 100; i++) pod('zz-${i.toString().padLeft(3, '0')}'),
    ]);
    await pumpView(tester, width: 800, height: 520);
    final cell = find.byKey(const ValueKey('kube.cell.name'));
    Scrollable.of(tester.element(cell.first)).position.jumpTo(600);
    await tester.pump();
    final name = tester.widget<Text>(cell.at(3)).data!;
    await tester.tap(cell.at(3));
    await tester.pump();
    expect(inPanel(find.text(name)), findsOneWidget);
    expect(cell, findsNothing); // tabel tertutup
    expect(tester.takeException(), isNull);
    await esc(tester);
    expect(Scrollable.of(tester.element(cell.first)).position.pixels, 600);
    // Keyboard langsung kembali ke tabel.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(panel, findsOneWidget);
    expect(inPanel(find.text(name)), findsNothing);
    await tester.tap(find.byKey(const Key('kube.detail.close')));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(panel, findsOneWidget);
    await finish(tester);
  });

  testWidgets('panel mengikuti watch; dihapus → isi terakhir + keterangan; '
      'dibuat lagi → ditawarkan', (tester) async {
    await start(tester);
    await pumpView(tester);
    await tester.tap(find.text('web-1-a'));
    await tester.pump();
    expect(inPanel(find.text('Running')), findsWidgets);

    final o = await get(tester, FakeKubeApi.pods, 'web-1-a');
    o['metadata']['labels']['versi'] = 'dua';
    api.emit(FakeKubeApi.pods, o);
    await pumpUntil(
      tester,
      () => inPanel(find.text('versi=dua')).evaluate().isNotEmpty,
      reason: 'label baru',
    );

    api.emit(FakeKubeApi.pods, o, event: 'DELETED');
    await pumpUntil(
      tester,
      () => inPanel(find.textContaining('sudah dihapus')).evaluate().isNotEmpty,
      reason: 'keterangan dihapus',
    );
    expect(inPanel(find.text('versi=dua')), findsOneWidget);

    final baru = {
      ...pod('web-1-a'),
      'metadata': {
        'name': 'web-1-a',
        'namespace': 'default',
        'uid': 'pod-a2',
        'labels': {'versi': 'tiga'},
      },
    };
    api.emit(FakeKubeApi.pods, baru);
    await pumpUntil(
      tester,
      () => find.byKey(const Key('kube.detail.reopen')).evaluate().isNotEmpty,
      reason: 'tawaran',
    );
    expect(inPanel(find.text('versi=dua')), findsOneWidget);
    await tester.tap(find.byKey(const Key('kube.detail.reopen')));
    await tester.pump();
    expect(inPanel(find.text('versi=tiga')), findsOneWidget);
    expect(find.textContaining('sudah dihapus'), findsNothing);
    await finish(tester);
  });

  testWidgets('Relasi → buka objek terkait, lalu kembali', (tester) async {
    await start(tester);
    await pumpView(tester);
    String title() =>
        tester.widget<Text>(find.byKey(const Key('kube.title'))).data!;
    await tester.tap(find.text('web-1-a'));
    await tester.pump();
    await tab(tester, 'relasi');
    await tester.tap(find.byKey(const Key('kube.rel.apps/replicasets/web-1')));
    await tester.pump();
    expect(title(), 'ReplicaSets');
    await pumpUntil(
      tester,
      () => inPanel(find.text('1/2')).evaluate().isNotEmpty,
      reason: 'detail ReplicaSet',
    );
    await tab(tester, 'relasi');
    await tester.tap(find.byKey(const Key('kube.rel.apps/deployments/web')));
    await pumpUntil(
      tester,
      () => inPanel(find.text('nginx:1.27')).evaluate().isNotEmpty,
      reason: 'detail Deployment',
    );
    expect(title(), 'Deployments');

    await tester.tap(find.byKey(const Key('kube.detail.back')));
    await tester.pump();
    expect(title(), 'ReplicaSets');
    await tester.tap(find.byKey(const Key('kube.detail.back')));
    await tester.pump();
    expect(title(), 'Pods');
    expect(inPanel(find.text('web-1-a')), findsOneWidget);
    expect(find.byKey(const Key('kube.detail.back')), findsNothing);
    await pumpUntil(tester, () => api.activeWatches == 1, reason: '1 watch');

    // Pilih tipe lain dari navigasi → panel ditutup.
    await tester.tap(find.byKey(const Key('kube.nav./secrets')));
    await tester.pump();
    expect(panel, findsNothing);
    await finish(tester);
  });

  testWidgets('objek terkait yang tidak ada atau ditolak → alasan, bisa '
      'kembali', (tester) async {
    await start(tester);
    await pumpView(tester);
    await tester.tap(
      find.byKey(const Key('kube.nav.networking.k8s.io/ingresses')),
    );
    final ing = find.byKey(const ValueKey('kube.cell.name'));
    await pumpUntil(
      tester,
      () =>
          ing.evaluate().length == 1 &&
          (ing.evaluate().single.widget as Text).data == 'web',
      reason: 'ingress',
    );
    await tester.tap(ing);
    await tester.pump();
    await tab(tester, 'relasi');
    final target = find.byKey(const Key('kube.rel./services/cadangan'));
    await pumpUntil(
      tester,
      () => target.evaluate().isNotEmpty,
      reason: 'service tujuan',
    );
    await tester.tap(target);
    await pumpUntil(
      tester,
      () =>
          inPanel(find.textContaining('tidak ditemukan')).evaluate().isNotEmpty,
      reason: '404',
    );
    await tester.tap(find.byKey(const Key('kube.detail.back')));
    await tester.pump();
    expect(inPanel(find.text('web')), findsOneWidget);
    await finish(tester);
  });

  testWidgets('Relasi: pemilik bertipe tak dikenal tampil dengan alasan; '
      'pemilik yang sudah diganti diberi keterangan', (tester) async {
    await start(tester);
    final base = pod('anak');
    final o = {
      ...base,
      'metadata': {
        ...base['metadata'] as Map<String, dynamic>,
        'ownerReferences': [
          {
            'apiVersion': 'hilang.dev/v1',
            'kind': 'Foo',
            'name': 'induk-foo',
            'uid': 'foo-1',
          },
          {
            'apiVersion': 'apps/v1',
            'kind': 'ReplicaSet',
            'name': 'web-1',
            'uid': 'rs-lama',
          },
        ],
      },
    };
    api.addObjects(FakeKubeApi.pods, [o]);
    await pumpView(tester);
    await tester.tap(find.text('anak'));
    await tester.pump();
    await tab(tester, 'relasi');
    expect(inPanel(find.textContaining('induk-foo')), findsOneWidget);
    expect(
      inPanel(find.textContaining('(hilang.dev/v1) tidak tersedia')),
      findsOneWidget,
    );
    await tester.tap(inPanel(find.textContaining('induk-foo')));
    await tester.pump();
    expect(inPanel(find.text('anak')), findsOneWidget);

    await tester.tap(find.byKey(const Key('kube.rel.apps/replicasets/web-1')));
    await pumpUntil(
      tester,
      () => inPanel(find.textContaining('sudah diganti')).evaluate().isNotEmpty,
      reason: 'keterangan diganti',
    );
    expect(inPanel(find.text('web-1')), findsOneWidget);
    expect(find.textContaining('sudah dihapus'), findsNothing);
    await finish(tester);
  });

  testWidgets('ConfigMap binaryData: ukuran asli, bukan panjang base64', (
    tester,
  ) async {
    await start(tester);
    await connect(tester);
    await pumpDetail(tester, FakeKubeApi.configMaps, {
      'metadata': {'name': 'cm', 'namespace': 'default', 'uid': 'cm-1'},
      'data': {'teks': 'halo'},
      'binaryData': {'biner': base64.encode(List.filled(100, 7))},
    });
    expect(find.text('4 karakter'), findsOneWidget);
    expect(find.text('100 byte'), findsOneWidget);
    await finish(tester);
  });

  testWidgets('Secret di ClusterView: ganti baris → tertutup; tabel tidak '
      'memuat nilai', (tester) async {
    await start(tester);
    final lain = fakeSecret(uid: 'sec-2');
    (lain['metadata'] as Map)['name'] = 'lain';
    api.addObjects(FakeKubeApi.secrets, [lain]);
    await pumpView(tester);
    await tester.tap(find.byKey(const Key('kube.nav./secrets')));
    await pumpUntil(
      tester,
      () => find.text('kredensial').evaluate().isNotEmpty,
      reason: 'secret',
    );
    expectNoSecret(tester);
    await tester.tap(find.text('kredensial'));
    await tester.pump();
    await tester.tap(find.byKey(const Key('kube.secret.show.password')));
    await tester.pump();
    expect(find.text(fakePassword), findsOneWidget);
    await tester.tap(find.text('lain'));
    await tester.pump();
    expectNoSecret(tester);
    // Tutup lalu buka lagi → tetap tertutup.
    await tester.tap(find.byKey(const Key('kube.secret.show.password')));
    await tester.pump();
    await esc(tester);
    await tester.tap(find.text('lain'));
    await tester.pump();
    expectNoSecret(tester);
    await finish(tester);
  });
}
