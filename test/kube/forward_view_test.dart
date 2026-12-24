// Port-forward di tab cluster: dialog pilih port, konfirmasi Produksi, daftar
// di dock, hitungan di bilah tab, dan menutup. Klien dan pendengarnya soket
// sungguhan di 127.0.0.1; servernya FakeKubeApi.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/hosts/hosts_home.dart';
import 'package:nexus_term/src/features/kube/cluster_dock.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/kube/cluster_view.dart';
import 'package:nexus_term/src/features/kube/exec_view.dart';
import 'package:nexus_term/src/features/kube/forward_launcher.dart';
import 'package:nexus_term/src/features/kube/forward_view.dart';
import 'package:nexus_term/src/features/kube/log_dock_item.dart';
import 'package:nexus_term/src/features/terminal/terminal_tab.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/port_forwarder.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/theme/app_theme.dart';
import 'package:nexus_term/src/util/open_external.dart';

import '../support/app_harness.dart';
import '../support/demo_sessions.dart';
import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';

const _forwardPath = '/api/v1/namespaces/default/pods/web-1-a/portforward';

const _http = {'name': 'http', 'containerPort': 18473};
const _dns = {'name': 'dns', 'containerPort': 53, 'protocol': 'UDP'};
const _admin = {'name': 'admin', 'containerPort': 18474};

Map<String, dynamic> _pod(
  String name, {
  String uid = 'uid-1',
  List<Map<String, Object>> ports = const [_http],
  Map<String, String> labels = const {'app': 'web'},
}) => {
  'metadata': {
    'name': name,
    'namespace': 'default',
    'uid': uid,
    'labels': labels,
  },
  'spec': {
    'containers': [
      {'name': 'app', 'image': 'contoh/app:1', 'ports': ports},
    ],
  },
  'status': {
    'phase': 'Running',
    'conditions': [
      {'type': 'Ready', 'status': 'True'},
    ],
    'containerStatuses': [
      {
        'name': 'app',
        'restartCount': 0,
        'state': {'running': <String, dynamic>{}},
      },
    ],
  },
};

Map<String, dynamic> _service({
  String uid = 'svc-1',
  List<Map<String, Object>> ports = const [
    {'name': 'web', 'port': 18475, 'targetPort': 'http'},
  ],
}) => {
  'metadata': {'name': 'toko', 'namespace': 'default', 'uid': uid},
  'spec': {
    'selector': {'app': 'web'},
    'ports': ports,
  },
};

extension on FakeChannel {
  void hello() {
    send(0, [0, 0]);
    send(1, [0, 0]);
  }

  void text(String s) => send(0, utf8.encode(s));
  String get sent => utf8.decode([
    for (final (n, d) in received)
      if (n == 0) ...d,
  ]);
  String get podName => uri.pathSegments[5];
}

class _Client {
  _Client(this.socket) {
    socket.done.ignore();
    socket.listen(
      (d) => got.write(utf8.decode(d, allowMalformed: true)),
      onDone: () => ended = true,
      onError: (_) => ended = true,
    );
  }
  final Socket socket;
  final got = StringBuffer();
  bool ended = false;
}

/// Pendengarnya sudah terbuka, tetapi [open] baru selesai saat [gate] dibuka.
class _SlowManager extends KubeForwardManager {
  _SlowManager({required super.session, required super.access});

  final gate = Completer<void>();

  @override
  Future<KubeForward> open(
    ForwardTarget t, {
    int? localPort,
    required AccessGrant grant,
  }) async {
    final f = await super.open(t, localPort: localPort, grant: grant);
    await gate.future;
    return f;
  }
}

/// Program lain merebut port lokalnya sesudah diperiksa, sebelum dibuka.
class _RobbedManager extends KubeForwardManager {
  _RobbedManager({required super.session, required super.access});

  ServerSocket? thief;

  @override
  Future<KubeForward> open(
    ForwardTarget t, {
    int? localPort,
    required AccessGrant grant,
  }) async {
    thief = await ServerSocket.bind('127.0.0.1', localPort!);
    return super.open(t, localPort: localPort, grant: grant);
  }
}

class _Rig {
  _Rig(
    this.session,
    KubeForwardManager Function(ClusterSession, KubeAccess) build,
  ) {
    manager = build(session, access);
    launcher = ForwardLauncher(
      session: session,
      access: access,
      dock: dock,
      manager: manager,
      openUrl: (_) async {},
    );
  }

  final ClusterSession session;
  late final access = KubeAccess(
    level: () => ProtectionLevel.careful,
    globalReadOnly: () => false,
    routeIdentity: () => session.routeIdentity,
  );
  final dock = DockController();
  late final KubeForwardManager manager;
  late final ForwardLauncher launcher;

  /// Seperti urutan di `ClusterTab.dispose`.
  void dispose() {
    manager.dispose();
    launcher.dispose();
    dock.dispose();
    access.dispose();
    session.dispose();
  }
}

void main() {
  late FakeKubeApi api;
  late ClusterTab tab;
  late DockController dock;
  final clients = <_Client>[];
  final opened = <String>[];

  setUpAll(useRealHttpForFakeApi);
  setUp(opened.clear);

  void put(Map<String, dynamic> o, {KubeResourceType? type, String? event}) =>
      api.emit(type ?? FakeKubeApi.pods, o, event: event);

  Future<void> startApi(WidgetTester tester) async {
    await tester.runAsync(() async => api = await FakeKubeApi.start());
    api.onChannel = (c) => c.uri.path.endsWith('/exec')
        ? c.send(1, utf8.encode('/ # '))
        : c.hello();
    put(_pod('web-1-a'));
  }

  Map<String, Object> level(String l) => {
    'kube.cluster.${Uri.encodeComponent('/tes/config#lab')}':
        '{"protection":"$l"}',
  };

  Future<void> pumpTab(
    WidgetTester tester, {
    double width = 1280,
    double height = 800,
    Map<String, Object> prefs = const {},
    List<InitialWorkspaceTab> before = const [],
    List<InitialWorkspaceTab> more = const [],
    String theme = 'dark',
  }) async {
    tab = ClusterTab(fakeSession(api, namespace: 'default'));
    dock = tab.dock;
    await pumpWorkspace(
      tester,
      width: width,
      height: height,
      theme: theme,
      settle: false,
      initialPrefs: prefs,
      overrides: [
        externalOpenerProvider.overrideWithValue((t) async => opened.add(t)),
      ],
      tabs: [...before, InitialWorkspaceTab(tab), ...more],
    );
    if (before.isNotEmpty) {
      await tester.tap(find.text('lab').first);
      await tester.pump();
    }
    await pumpUntil(
      tester,
      () => find.text('web-1-a').evaluate().isNotEmpty && api.activeWatches > 0,
      reason: 'baris pod',
    );
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    for (final c in clients) {
      c.socket.destroy();
    }
    clients.clear();
    await pumpUntil(
      tester,
      () => api.openConnections == 0,
      reason: 'koneksi tertutup',
    );
    await tester.runAsync(api.close);
    await tester.pump(const Duration(seconds: 70));
  }

  ProviderContainer providers(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(WorkspaceScreen)));

  Future<void> setLevel(WidgetTester tester, ProtectionLevel l) async {
    final n = providers(tester).read(clusterSettingsProvider.notifier);
    final s = n.forContext(tab.session.context).copyWith(protection: l);
    await tester.runAsync(() => n.save(s));
    await tester.pump();
  }

  Finder cell(String name) => find.descendant(
    of: find.byKey(const Key('kube.table')),
    matching: find.text(name),
  );
  Finder k(String name) => find.byKey(Key(name));
  final button = k('kube.detail.forward');
  final form = k('kube.forward.dialog');
  final submit = k('kube.forward.submit');
  final manual = k('kube.forward.manual');
  final local = k('kube.forward.local');
  final portError = k('kube.forward.error.port');
  final localError = k('kube.forward.error.local');
  final otherError = k('kube.forward.error.other');
  final confirm = k('kube.access.confirm');
  final endConfirm = k('kube.dock.confirmClose');
  final badge = k('workspace.forwardCount');
  bool shows(String part) => find.textContaining(part).evaluate().isNotEmpty;
  bool has(Finder f) => f.evaluate().isNotEmpty;

  Finder inRow(KubeForward f, String name) => find.descendant(
    of: k('kube.forward.row.${f.localPort}'),
    matching: k('kube.forward.$name'),
  );

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyEvent(key);
    await pumpReal(tester, 3);
  }

  Future<void> detail(WidgetTester tester, [String name = 'web-1-a']) async {
    await tester.tap(cell(name));
    await pumpReal(tester, 6);
  }

  Future<void> showForm(WidgetTester tester) async {
    await pumpUntil(tester, () => has(form), reason: 'dialog');
    await settle(tester);
  }

  Future<void> openForm(WidgetTester tester, [String name = 'web-1-a']) async {
    await detail(tester, name);
    await tester.tap(button);
    await showForm(tester);
  }

  List<KubeForward> forwards() => tab.forwards.forwards;

  /// Forward ke-[n] tampil di dock dan dialognya sudah tertutup.
  Future<KubeForward> listed(WidgetTester tester, [int n = 1]) async {
    await pumpUntil(
      tester,
      () =>
          forwards().length == n &&
          dock.active is ForwardDockItem &&
          has(k('kube.forward.row.${forwards().last.localPort}')),
      reason: 'forward $n di daftar',
    );
    await settle(tester);
    expect(form, findsNothing);
    return forwards().last;
  }

  Future<KubeForward> openForward(
    WidgetTester tester, {
    String name = 'web-1-a',
    int n = 1,
  }) async {
    await openForm(tester, name);
    await press(tester, LogicalKeyboardKey.enter);
    return listed(tester, n);
  }

  Future<_Client> dial(WidgetTester tester, KubeForward f) async {
    late _Client c;
    await tester.runAsync(() async {
      c = _Client(await Socket.connect('127.0.0.1', f.localPort));
    });
    clients.add(c);
    return c;
  }

  Future<bool> refuses(WidgetTester tester, int port) async {
    var refused = false;
    await tester.runAsync(() async {
      try {
        (await Socket.connect('127.0.0.1', port)).destroy();
      } on SocketException {
        refused = true;
      }
    });
    return refused;
  }

  Future<(_Client, FakeChannel)> flowing(
    WidgetTester tester,
    KubeForward f,
  ) async {
    final before = api.channels.length;
    final c = await dial(tester, f);
    await pumpUntil(tester, () => api.channels.length > before);
    final ch = api.channels.last..text('hai');
    await pumpUntil(tester, () => '${c.got}' == 'hai', reason: 'data');
    await pumpReal(tester, 2);
    return (c, ch);
  }

  /// Pertanyaan host key dari tab SSH lain, di atas apa pun yang tampil.
  final cover = k('cover');
  Future<void> raiseCover(WidgetTester tester) async {
    unawaited(
      showDialog<void>(
        context: tester.element(find.byType(Scaffold).first),
        barrierDismissible: false,
        builder: (c) => AlertDialog(
          key: const Key('cover'),
          title: const Text('Host baru'),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(c),
              child: const Text('Percayai'),
            ),
          ],
        ),
      ),
    );
    await settle(tester);
  }

  Future<void> dropCover(WidgetTester tester) async {
    await tester.tap(find.text('Percayai'));
    await settle(tester);
    expect(cover, findsNothing);
  }

  /// Launcher dengan manajer buatan sendiri, tanpa tab cluster.
  Future<_Rig> rig(
    WidgetTester tester,
    KubeForwardManager Function(ClusterSession, KubeAccess) manager,
  ) async {
    final s = fakeSession(api, namespace: 'default');
    await tester.runAsync(s.connect);
    final r = _Rig(s, manager);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: const Scaffold(body: SizedBox(key: Key('x'))),
      ),
    );
    return r;
  }

  Future<int> freePort(WidgetTester tester) async {
    late int port;
    await tester.runAsync(() async {
      final s = await ServerSocket.bind('127.0.0.1', 0);
      port = s.port;
      await s.close();
    });
    return port;
  }

  Future<KubeForward> openDirectly(WidgetTester tester, ClusterTab tab) async {
    late KubeForward f;
    await tester.runAsync(() async {
      final t = await tab.forwards.resolve(
        FakeKubeApi.pods,
        _pod('web-1-a'),
        const ForwardPort(18473),
      );
      final grant = await tab.access.request(
        KubeAction.portForward,
        target: t.grantTarget,
        confirm: (_) async => const Clicked(),
      );
      f = await tab.forwards.open(t, grant: grant!);
    });
    return f;
  }

  // --- Dialog ----------------------------------------------------------------

  testWidgets('dialog lain menutupi selagi dibuka: forward tetap tampil di '
      'dock dan dialognya pergi', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    await openForm(tester);
    await tester.tap(submit);
    await raiseCover(tester);
    await pumpUntil(
      tester,
      () => forwards().isNotEmpty && !has(form),
      reason: 'dialog port-forward pergi',
    );
    await pumpReal(tester, 3);
    expect(cover, findsOneWidget);
    expect(dock.hasFocus, isFalse, reason: 'ketikan milik dialog teratas');
    expect(dock.active, isA<ForwardDockItem>());
    expect(
      k('kube.forward.row.${forwards().single.localPort}'),
      findsOneWidget,
    );
    await dropCover(tester);
    expect(find.text('Membuka…'), findsNothing);
    await tester.tap(find.byTooltip(RegExp('^Tutup Port-forward')));
    await settle(tester);
    await tester.tap(endConfirm);
    await settle(tester);
    expect(forwards(), isEmpty);
    await finish(tester);
  });

  for (final opened in [false, true]) {
    testWidgets('tab ditutup selagi dialog lain menutupi, '
        '${opened ? 'sesudah' : 'sebelum'} selesai dibuka: tidak ada yang '
        'tertinggal', (tester) async {
      await startApi(tester);
      final r = await rig(
        tester,
        (s, a) => _SlowManager(session: s, access: a),
      );
      final manager = r.manager as _SlowManager;
      unawaited(
        r.launcher.open(
          tester.element(k('x')),
          FakeKubeApi.pods,
          _pod('web-1-a'),
        ),
      );
      await showForm(tester);
      await tester.tap(submit);
      await pumpUntil(tester, () => manager.forwards.isNotEmpty);
      final port = manager.forwards.single.localPort;
      await raiseCover(tester);
      if (opened) {
        manager.gate.complete();
        await pumpReal(tester, 3);
      }
      r.dispose();
      if (!opened) manager.gate.complete();
      await pumpReal(tester, 5);
      expect(form, findsNothing);
      expect(cover, findsOneWidget);
      expect(await refuses(tester, port), isTrue);
      await dropCover(tester);
      expect(k('x'), findsOneWidget);
      await finish(tester);
    });
  }

  testWidgets('dialog di atas dock: log, shell, dan port-forward yang baru '
      'terbuka tidak merebut ketikannya', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    await detail(tester);
    for (final (name, type) in [
      ('kube.detail.log', LogDockItem),
      ('kube.detail.shell', ShellDockItem),
    ]) {
      await tester.tap(k(name));
      final before = dock.active;
      await raiseCover(tester);
      await pumpUntil(
        tester,
        () => dock.items.any((i) => i.runtimeType == type),
        reason: name,
      );
      expect(dock.active, before ?? dock.items.single, reason: name);
      await pumpReal(tester, 3);
      expect(dock.hasFocus, isFalse, reason: name);
      await dropCover(tester);
    }
    await finish(tester);
  });

  testWidgets('A, B, lalu A lagi dengan cepat: satu dialog', (tester) async {
    await startApi(tester);
    put(_pod('web-1-b', uid: 'uid-2'));
    final r = await rig(
      tester,
      (s, a) => KubeForwardManager(session: s, access: a),
    );
    final x = tester.element(k('x'));
    for (final p in [
      _pod('web-1-a'),
      _pod('web-1-b', uid: 'uid-2'),
      _pod('web-1-a'),
    ]) {
      unawaited(r.launcher.open(x, FakeKubeApi.pods, p));
    }
    await showForm(tester);
    await pumpReal(tester, 10);
    expect(form, findsOneWidget);
    expect(shows('Pod web-1-a'), isTrue);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(form, findsNothing);
    expect(
      r.launcher.isOpening(FakeKubeApi.pods, _pod('web-1-a')),
      isFalse,
    );
    await tester.pumpWidget(const SizedBox());
    r.dispose();
    await finish(tester);
  });

  testWidgets('nomor port yang sama dengan nama atau protokol lain: semuanya '
      'tampil', (tester) async {
    await startApi(tester);
    put(
      _pod(
        'web-1-a',
        ports: const [
          {'name': 'statsd', 'containerPort': 8125, 'protocol': 'UDP'},
          {'name': 'statsd', 'containerPort': 8125, 'protocol': 'SCTP'},
          {'name': 'http', 'containerPort': 18473},
          {'name': 'web', 'containerPort': 18473},
        ],
      ),
    );
    await pumpTab(tester);
    await openForm(tester);
    expect(tester.takeException(), isNull);
    expect(find.textContaining('8125  statsd'), findsNWidgets(2));
    expect(
      find.descendant(of: form, matching: find.text('18473')),
      findsNWidgets(2),
    );
    await finish(tester);
  });

  testWidgets('port lokal yang direbut sesudah diperiksa: galatnya di kolom '
      'port lokal', (tester) async {
    await startApi(tester);
    final port = await freePort(tester);
    final r = await rig(
      tester,
      (s, a) => _RobbedManager(session: s, access: a),
    );
    unawaited(
      r.launcher.open(
        tester.element(k('x')),
        FakeKubeApi.pods,
        _pod('web-1-a'),
      ),
    );
    await showForm(tester);
    await tester.enterText(local, '$port');
    await tester.tap(submit);
    await pumpUntil(tester, () => has(localError) || has(otherError));
    await tester.pump();
    expect(localError, findsOneWidget);
    expect(otherError, findsNothing);
    expect(tester.widget<TextField>(local).focusNode!.hasFocus, isTrue);
    expect(tester.widget<TextField>(local).controller!.text, '$port');
    await tester.runAsync((r.manager as _RobbedManager).thief!.close);
    await tester.pumpWidget(const SizedBox());
    r.dispose();
    await finish(tester);
  });

  testWidgets('f lalu Enter: port satu-satunya terpilih, tanpa konfirmasi; '
      'baris, hitungan koneksi, dan bilah tab ikut', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    await detail(tester);
    expect(badge, findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await showForm(tester);
    expect(form, findsOneWidget);
    for (final t in ['18473', 'http', 'lab']) {
      expect(
        find.descendant(of: form, matching: find.textContaining(t)),
        findsWidgets,
        reason: t,
      );
    }
    expect(api.requestCount(_forwardPath), 0);
    // Ditekan dua kali tetap satu.
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    final f = await listed(tester);
    await pumpReal(tester, 15);
    expect(forwards(), hasLength(1));
    expect(f.target.podPort, 18473);
    expect(find.text('localhost:${f.localPort}'), findsOneWidget);
    expect(find.text('web-1-a:18473'), findsOneWidget);
    expect(shows('Mendengarkan'), isTrue);
    expect(
      find.descendant(of: badge, matching: find.text('1')),
      findsOneWidget,
    );
    expect(dock.active!.focusNode.hasFocus, isTrue);

    final (c, ch) = await flowing(tester, f);
    expect(shows('1 koneksi aktif · 1 total'), isTrue);
    c.socket.write('halo');
    await pumpUntil(tester, () => ch.sent == 'halo');
    unawaited(ch.close());
    await pumpUntil(tester, () => shows('0 koneksi aktif · 1 total'));
    expect(shows('halo'), isFalse);
    await finish(tester);
  });

  testWidgets('port yang dinyatakan, UDP dijelaskan, isian manual diperiksa '
      'dan tetap di tempatnya', (tester) async {
    await startApi(tester);
    put(_pod('web-1-a', ports: [_http, _dns, _admin]));
    await pumpTab(tester);
    await openForm(tester);
    expect(k('kube.forward.port.18473.http.TCP'), findsOneWidget);
    expect(k('kube.forward.port.18474.admin.TCP'), findsOneWidget);
    expect(shows('UDP'), isTrue);
    expect(shows('hanya bisa untuk TCP'), isTrue);

    for (final bad in ['', '0', '65536']) {
      await tester.tap(k('kube.forward.manualRow'));
      await tester.enterText(manual, bad);
      await tester.tap(submit);
      await pumpReal(tester, 3);
      expect(portError, findsOneWidget, reason: bad);
      expect(shows('1 sampai 65535'), isTrue);
      expect(tester.widget<TextField>(manual).controller!.text, bad);
    }
    // UDP, juga lewat nomor: alasannya dari pemeriksaan, isian tetap.
    await tester.enterText(manual, '53');
    await pumpReal(tester, 2);
    expect(portError, findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await pumpUntil(tester, () => has(portError));
    expect(
      find.descendant(of: portError, matching: find.textContaining('UDP')),
      findsOneWidget,
    );
    expect(forwards(), isEmpty);

    await tester.enterText(manual, '18480');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    final f = await listed(tester);
    expect(f.target.podPort, 18480);
    await finish(tester);
  });

  testWidgets('papan ketik: panah memilih port, Tab ke kolom lain tidak '
      'mengubah pilihan, Esc membatalkan', (tester) async {
    await startApi(tester);
    put(_pod('web-1-a', ports: [_http, _dns, _admin]));
    await pumpTab(tester);
    await openForm(tester);
    await press(tester, LogicalKeyboardKey.arrowDown);
    for (var i = 0; i < 2; i++) {
      await press(tester, LogicalKeyboardKey.tab);
    }
    expect(tester.widget<TextField>(local).focusNode!.hasFocus, isTrue);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    final f = await listed(tester);
    expect(f.target.podPort, 18474);

    await tester.tap(button);
    await showForm(tester);
    await tester.enterText(local, '1');
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(form, findsNothing);
    await pumpReal(tester, 10);
    expect(forwards(), hasLength(1));
    await finish(tester);
  });

  testWidgets('port lokal: yang terpakai atau di bawah 1024 ditolak di '
      'sebelah kolomnya sebelum meminta persetujuan; yang bebas dipakai', (
    tester,
  ) async {
    await startApi(tester);
    await pumpTab(tester, prefs: level('production'));
    late ServerSocket busy;
    late int free;
    await tester.runAsync(() async {
      busy = await ServerSocket.bind('127.0.0.1', 0);
      final probe = await ServerSocket.bind('127.0.0.1', 0);
      free = probe.port;
      await probe.close();
    });
    await openForm(tester);
    for (final (value, why) in [('80', '1024'), ('${busy.port}', 'dipakai')]) {
      await tester.enterText(local, value);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpUntil(tester, () => has(localError));
      expect(
        find.descendant(of: localError, matching: find.textContaining(why)),
        findsOneWidget,
      );
      expect(tester.widget<TextField>(local).controller!.text, value);
      expect(confirm, findsNothing);
      await tester.enterText(local, '');
    }
    await tester.enterText(local, '$free');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await pumpUntil(tester, () => has(confirm));
    await settle(tester);
    await tester.tap(confirm);
    expect((await listed(tester)).localPort, free);
    await tester.runAsync(busy.close);
    await finish(tester);
  });

  testWidgets('Esc selagi diperiksa: tidak ada yang dibuka atau ditanyakan', (
    tester,
  ) async {
    await startApi(tester);
    await pumpTab(tester, prefs: level('production'));
    await openForm(tester);
    api.latency = const Duration(milliseconds: 80);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(form, findsNothing);
    await pumpReal(tester, 40);
    expect(confirm, findsNothing);
    expect(forwards(), isEmpty);
    expect(dock.items, isEmpty);
    api.latency = Duration.zero;
    await finish(tester);
  });

  testWidgets('Esc tepat selagi pendengarnya dibuka: ditutup lagi', (
    tester,
  ) async {
    await startApi(tester);
    final s = fakeSession(api, namespace: 'default');
    await tester.runAsync(s.connect);
    final access = KubeAccess(
      level: () => ProtectionLevel.careful,
      globalReadOnly: () => false,
      routeIdentity: () => s.routeIdentity,
    );
    final d = DockController();
    final manager = _SlowManager(session: s, access: access);
    final launcher = ForwardLauncher(
      session: s,
      access: access,
      dock: d,
      manager: manager,
      openUrl: (_) async {},
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: const Scaffold(body: SizedBox(key: Key('x'))),
      ),
    );
    unawaited(
      launcher.open(tester.element(k('x')), FakeKubeApi.pods, _pod('web-1-a')),
    );
    await showForm(tester);
    await tester.tap(submit);
    await pumpUntil(tester, () => manager.forwards.isNotEmpty);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(form, findsNothing);
    manager.gate.complete();
    await pumpReal(tester, 5);
    expect(manager.forwards, isEmpty);
    expect(d.items, isEmpty);
    await tester.pumpWidget(const SizedBox());
    launcher.dispose();
    manager.dispose();
    d.dispose();
    access.dispose();
    s.dispose();
    await finish(tester);
  });

  // --- Izin dan konfirmasi ---------------------------------------------------

  testWidgets('Produksi: satu konfirmasi yang menyebut semuanya; batal '
      'kembali ke isian', (tester) async {
    await startApi(tester);
    await pumpTab(tester, prefs: level('production'));
    await openForm(tester);
    await tester.tap(submit);
    await tester.tap(submit, warnIfMissed: false);
    await pumpUntil(tester, () => has(confirm));
    await settle(tester);
    final ask = k('kube.access.dialog');
    expect(ask, findsOneWidget);
    for (final t in ['lab', 'default', 'Pod', 'web-1-a', '18473 (http)']) {
      expect(
        find.descendant(of: ask, matching: find.text(t)),
        findsOneWidget,
        reason: t,
      );
    }
    expect(
      find.descendant(of: ask, matching: find.textContaining('localhost')),
      findsOneWidget,
    );
    await press(tester, LogicalKeyboardKey.enter); // Batal yang terfokus
    await settle(tester);
    expect(ask, findsNothing);
    expect(form, findsOneWidget);
    await pumpReal(tester, 10);
    expect(forwards(), isEmpty);

    await tester.tap(submit);
    await pumpUntil(tester, () => has(confirm));
    await settle(tester);
    await tester.tap(confirm);
    final f = await listed(tester);
    expect(confirm, findsNothing);
    expect(dock.active!.danger, isTrue);
    expect(find.text('PRODUKSI'), findsWidgets);
    // Banyak koneksi, satu persetujuan; tingkat diikuti langsung.
    await flowing(tester, f);
    await flowing(tester, f);
    expect(confirm, findsNothing);
    await setLevel(tester, ProtectionLevel.careful);
    expect(dock.active!.danger, isFalse);
    expect(forwards().single.state, ForwardState.listening);
    await finish(tester);
  });

  testWidgets('Produksi dengan hanya-baca global: tetap satu konfirmasi; '
      'mematikan dan menyalakan mode tidak menutupnya', (tester) async {
    await startApi(tester);
    await pumpTab(
      tester,
      prefs: {...level('production'), 'kube.globalReadOnly': true},
    );
    expect(shows('port-forward minta konfirmasi'), isTrue);
    await openForm(tester);
    await tester.tap(submit);
    await pumpUntil(tester, () => has(confirm));
    expect(forwards(), isEmpty);
    await settle(tester);
    await tester.tap(confirm);
    final f = await listed(tester);
    await flowing(tester, f);
    final mode = ProviderScope.containerOf(
      tester.element(find.byType(WorkspaceScreen)),
    ).read(globalReadOnlyProvider.notifier);
    for (final on in [false, true]) {
      await tester.runAsync(() => mode.set(on));
      await pumpReal(tester, 5);
      expect(forwards().single.state, ForwardState.listening);
      await flowing(tester, f);
    }
    expect(confirm, findsNothing);
    await finish(tester);
  });

  testWidgets('tujuan yang tidak sah tidak pernah sampai ke konfirmasi', (
    tester,
  ) async {
    await startApi(tester);
    await pumpTab(tester, prefs: level('production'));
    await openForm(tester);
    put(_pod('web-1-a', uid: 'uid-baru'));
    await tester.tap(submit);
    await pumpUntil(tester, () => has(portError));
    expect(shows('sudah diganti'), isTrue);
    expect(confirm, findsNothing);
    expect(forwards(), isEmpty);
    await finish(tester);
  });

  for (final global in [false, true]) {
    testWidgets('hanya-baca ${global ? 'global' : 'cluster'}: boleh, tanpa '
        'konfirmasi', (tester) async {
      await startApi(tester);
      await pumpTab(
        tester,
        prefs: global ? {'kube.globalReadOnly': true} : level('readOnly'),
      );
      final f = await openForward(tester);
      await flowing(tester, f);
      await finish(tester);
    });
  }

  testWidgets('tanpa izin: nonaktif dengan alasan; salah satu verb cukup; '
      'klik memeriksa lagi', (tester) async {
    await startApi(tester);
    var allowed = <String>{};
    api.accessPolicy = (a) =>
        a['subresource'] != 'portforward' || allowed.contains(a['verb']);
    await pumpTab(tester);
    await detail(tester);
    const reason =
        'Butuh izin create atau get pods/portforward di namespace default.';
    final denied = find.byTooltip(
      '$reason\nKlik untuk memeriksa izinnya lagi.',
    );
    await pumpUntil(tester, () => has(denied));
    await press(tester, LogicalKeyboardKey.keyF);
    await pumpUntil(tester, () => has(find.text(reason)));
    expect(form, findsNothing);
    for (final verb in ['get', 'create']) {
      allowed = {verb};
      await tester.tap(button);
      await showForm(tester);
      await press(tester, LogicalKeyboardKey.escape);
      await settle(tester);
    }
    await finish(tester);
  });

  for (final prod in [false, true]) {
    testWidgets('tab dibuang selagi ${prod ? 'konfirmasi terbuka' : 'port '
              'sedang dibuka'}: tidak ada pendengar yang tertinggal', (
      tester,
    ) async {
      await startApi(tester);
      await pumpTab(tester, prefs: level(prod ? 'production' : 'careful'));
      late int port;
      await tester.runAsync(() async {
        final s = await ServerSocket.bind('127.0.0.1', 0);
        port = s.port;
        await s.close();
      });
      await openForm(tester);
      await tester.enterText(local, '$port');
      await tester.tap(submit);
      if (prod) await pumpUntil(tester, () => has(confirm));
      await tester.pumpWidget(const SizedBox());
      await pumpReal(tester, 20);
      expect(tester.takeException(), isNull);
      expect(await refuses(tester, port), isTrue);
      await finish(tester);
    });
  }

  testWidgets('menjadi Produksi selagi dialog terbuka: tetap ditanya', (
    tester,
  ) async {
    await startApi(tester);
    await pumpTab(tester);
    await openForm(tester);
    await setLevel(tester, ProtectionLevel.production);
    await tester.tap(submit);
    await pumpUntil(tester, () => has(confirm));
    expect(forwards(), isEmpty);
    await finish(tester);
  });

  testWidgets('pod diganti selagi konfirmasi terbuka: tidak dibuka', (
    tester,
  ) async {
    await startApi(tester);
    await pumpTab(tester, prefs: level('production'));
    await openForm(tester);
    await tester.tap(submit);
    await pumpUntil(tester, () => has(confirm));
    await settle(tester);
    put(_pod('web-1-a', uid: 'uid-baru'));
    await tester.tap(confirm);
    await pumpUntil(tester, () => has(portError));
    expect(shows('sudah diganti'), isTrue);
    expect(forwards(), isEmpty);
    expect(dock.items, isEmpty);
    await finish(tester);
  });

  testWidgets('tingkat menjadi Produksi di saat mana pun: ditanya, atau tidak '
      'ada yang tertinggal terbuka', (tester) async {
    await startApi(tester);
    final s = fakeSession(api, namespace: 'default');
    await tester.runAsync(s.connect);
    var asked = 0, unasked = 0;
    for (var at = 0; at < 24; at++) {
      var calls = 0;
      var armed = false;
      String? first;
      final access = KubeAccess(
        level: () {
          if (!armed || ++calls <= at) return ProtectionLevel.careful;
          first ??= '${StackTrace.current}';
          return ProtectionLevel.production;
        },
        globalReadOnly: () => false,
        routeIdentity: () => s.routeIdentity,
      );
      final dock = DockController();
      final manager = KubeForwardManager(session: s, access: access);
      final launcher = ForwardLauncher(
        session: s,
        access: access,
        dock: dock,
        manager: manager,
        openUrl: (_) async {},
      );
      await tester.pumpWidget(
        MaterialApp(
          key: ValueKey(at),
          theme: AppTheme.dark,
          home: const Scaffold(body: SizedBox(key: Key('x'))),
        ),
      );
      unawaited(
        launcher.open(
          tester.element(k('x')),
          FakeKubeApi.pods,
          _pod('web-1-a'),
        ),
      );
      await showForm(tester);
      armed = true;
      await tester.tap(submit);
      await pumpUntil(
        tester,
        () => has(confirm) || has(otherError) || !has(form),
        reason: 'selesai ($at)',
      );
      await pumpReal(tester, 3);
      if (has(confirm)) {
        asked++;
        expect(manager.forwards, isEmpty);
      } else if (has(otherError)) {
        expect(manager.forwards, isEmpty);
      } else {
        // Perubahannya baru terjadi sesudah terbuka: pertama kali dibaca oleh
        // tab dock-nya, yang dibuat seketika sesudah keputusan terakhir.
        if (!'$first'.contains('ForwardDockItem')) {
          expect(first, isNot(contains('ForwardLauncher._launch')));
        }
        expect(first, isNot(contains('KubeForwardManager.open')));
        unasked++;
      }
      await tester.pumpWidget(const SizedBox());
      launcher.dispose();
      manager.dispose();
      dock.dispose();
      access.dispose();
    }
    expect(asked, greaterThan(0));
    expect(unasked, greaterThan(0), reason: 'seluruh rentang tercakup');
    s.dispose();
    await finish(tester);
  });

  testWidgets('cluster pindah server selagi dialog terbuka: harus memilih '
      'lagi', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    await openForm(tester);
    late FakeKubeApi other;
    await tester.runAsync(() async => other = await FakeKubeApi.start());
    other.emit(FakeKubeApi.pods, _pod('web-1-a'));
    await tester.runAsync(
      () => tab.session.connectTo(fakeContext(other, namespace: 'default')),
    );
    await tester.tap(submit);
    await pumpUntil(tester, () => has(otherError));
    expect(shows('server atau jalur lain'), isTrue);
    expect(forwards(), isEmpty);
    await finish(tester);
    await tester.runAsync(other.close);
  });

  // --- Service dan workload --------------------------------------------------

  testWidgets('Service dan Deployment punya tombol dan f; Ingress tidak', (
    tester,
  ) async {
    await startApi(tester);
    put(_service(), type: FakeKubeApi.services);
    put({
      'metadata': {'name': 'pintu', 'namespace': 'default', 'uid': 'i'},
      'spec': <String, Object>{},
    }, type: FakeKubeApi.ingresses);
    put({
      'metadata': {'name': 'toko-web', 'namespace': 'default', 'uid': 'd'},
      'spec': {
        'selector': {
          'matchLabels': {'app': 'web'},
        },
        'template': {'spec': _pod('x')['spec']},
      },
    }, type: FakeKubeApi.deployments);
    put({
      'metadata': {
        'name': 'toko-web-1',
        'namespace': 'default',
        'uid': 'r',
        'labels': {'app': 'web'},
        'ownerReferences': [
          {'uid': 'd', 'kind': 'Deployment', 'name': 'toko-web'},
        ],
      },
      'spec': {
        'selector': {
          'matchLabels': {'app': 'web'},
        },
      },
    }, type: FakeKubeApi.replicaSets);
    final owned = _pod('web-1-a');
    (owned['metadata'] as Map)['ownerReferences'] = [
      {'uid': 'r', 'kind': 'ReplicaSet', 'name': 'toko-web-1'},
    ];
    put(owned);
    await pumpTab(tester);
    await tester.tap(k('kube.nav./services'));
    await pumpUntil(tester, () => has(cell('toko')));
    final f = await openForward(tester, name: 'toko');
    expect(f.target.type.kind, 'Service');
    expect(find.text('web-1-a:18473'), findsOneWidget);
    expect(shows('Service toko'), isTrue);
    await flowing(tester, f);

    await tester.tap(k('kube.nav.apps/deployments'));
    await pumpUntil(tester, () => has(cell('toko-web')));
    final w = await openForward(tester, name: 'toko-web', n: 2);
    expect(w.target.grantTarget, 'default/deployment/toko-web');
    await flowing(tester, w);

    final nav = k('kube.nav.networking.k8s.io/ingresses');
    await tester.scrollUntilVisible(
      nav,
      60,
      scrollable: find
          .ancestor(
            of: k('kube.nav.apps/deployments'),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.tap(nav);
    await pumpUntil(tester, () => has(cell('pintu')));
    await detail(tester, 'pintu');
    expect(button, findsNothing);
    await press(tester, LogicalKeyboardKey.keyF);
    await pumpReal(tester, 5);
    expect(form, findsNothing);
    await finish(tester);
  });

  testWidgets('belum ada pod siap: tetap dibuka, dan dikatakan', (
    tester,
  ) async {
    await startApi(tester);
    put(_service(), type: FakeKubeApi.services);
    await pumpTab(tester);
    await tester.tap(k('kube.nav./services'));
    await pumpUntil(tester, () => has(cell('toko')));
    put(_pod('web-1-a', labels: {'app': 'lain'}));
    final f = await openForward(tester, name: 'toko');
    expect(shows('Belum ada pod siap'), isTrue);
    expect(find.text('Service toko:18475'), findsOneWidget);
    expect(f.state, ForwardState.listening);
    await finish(tester);
  });

  // --- Daftar ----------------------------------------------------------------

  testWidgets('Salin, Buka di browser (hanya sesudah diklik, skema bisa '
      'diganti), Hentikan seketika', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (c) async {
        if (c.method == 'Clipboard.setData') {
          copied.add((c.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    final f = await openForward(tester);
    expect(opened, isEmpty);
    await tester.tap(inRow(f, 'copy'));
    await tester.pump();
    expect(copied, ['localhost:${f.localPort}']);
    await tester.tap(inRow(f, 'browse'));
    await tester.pump();
    expect(opened, ['http://localhost:${f.localPort}']);
    await tester.tap(inRow(f, 'scheme'));
    await tester.pump();
    await tester.tap(inRow(f, 'browse'));
    await tester.pump();
    expect(opened.last, 'https://localhost:${f.localPort}');
    final (c, _) = await flowing(tester, f);
    await tester.tap(inRow(f, 'stop'));
    await pumpUntil(tester, () => c.ended);
    expect(await refuses(tester, f.localPort), isTrue);
    expect(shows('Belum ada port-forward'), isTrue);
    expect(dock.items, hasLength(1));
    expect(dock.active!.needsCloseConfirm, isFalse);
    expect(badge, findsNothing);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
    await finish(tester);
  });

  test('skema ditebak dari nama port, lalu nomornya', () {
    for (final (name, ports, https) in [
      ('https', [8080], true),
      ('web-https', [8080], true),
      ('http', [8443], false),
      (null, [8443], true),
      (null, [443, 9000], true),
      ('web', [80, 8443], true),
      (null, [8080, null], false),
      ('metrics', [8080], false),
      ('http2', [80], false),
    ]) {
      expect(guessHttps(name, ports), https, reason: '$name $ports');
    }
  });

  testWidgets('galat terakhir jelas di baris dan di tab dock; teks server '
      'tetap teks biasa', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    final f = await openForward(tester);
    expect(dock.active!.title, 'Port-forward');
    final (_, ch) = await flowing(tester, f);
    ch.send(1, utf8.encode('\x1b[31mgawat\x1b[0m\nkedua ${'x' * 3000}'));
    await pumpUntil(tester, () => has(inRow(f, 'error')));
    final text = tester
        .widget<Text>(
          find.descendant(
            of: inRow(f, 'error'),
            matching: find.textContaining('gagal di server'),
          ),
        )
        .textSpan!
        .toPlainText();
    expect(text.length, lessThan(600));
    expect(text, isNot(contains('\x1b')));
    expect(text, isNot(contains('\n')));
    await tester.pump();
    expect(dock.active!.title, 'Port-forward (1 galat)');
    await flowing(tester, f);
    await pumpUntil(tester, () => !has(inRow(f, 'error')));
    expect(dock.active!.title, 'Port-forward');
    await finish(tester);
  });

  testWidgets('catatan hanya keterangan tenang, bukan galat', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    final f = await openForward(tester);
    final (c, ch) = await flowing(tester, f);
    await tester.runAsync(() async {
      await c.socket.close();
    });
    await pumpReal(tester, 10);
    await tester.pump(const Duration(seconds: 11));
    await pumpUntil(tester, () => f.lastNote != null && ch.closed);
    await tester.pump();
    expect(inRow(f, 'note'), findsOneWidget);
    expect(inRow(f, 'error'), findsNothing);
    expect(dock.active!.title, 'Port-forward');
    await finish(tester);
  });

  testWidgets('berhenti sendiri: alasan, bisa dihapus, dan "Buka lagi" minta '
      'persetujuan baru dengan penjelasan', (tester) async {
    await startApi(tester);
    await pumpTab(tester, prefs: level('production'));
    await openForm(tester);
    await tester.tap(submit);
    await pumpUntil(tester, () => has(confirm));
    await settle(tester);
    await tester.tap(confirm);
    final f = await listed(tester);
    final port = f.localPort;
    put(_pod('web-1-a', uid: 'uid-baru'));
    await dial(tester, f);
    await pumpUntil(tester, () => f.state == ForwardState.stopped);
    await tester.pump();
    expect(shows('sudah diganti pod baru'), isTrue);
    expect(inRow(f, 'stop'), findsNothing);
    expect(inRow(f, 'browse'), findsNothing);
    expect(dock.active!.needsCloseConfirm, isFalse);
    expect(badge, findsNothing);

    await tester.tap(inRow(f, 'reopen'));
    await tester.tap(inRow(f, 'reopen'), warnIfMissed: false);
    await showForm(tester);
    expect(shows('dibuat ulang'), isTrue);
    expect(tester.widget<TextField>(local).controller!.text, '$port');
    await press(tester, LogicalKeyboardKey.enter);
    await pumpUntil(tester, () => has(confirm));
    await settle(tester);
    expect(forwards().single, same(f));
    await tester.tap(confirm);
    await pumpUntil(tester, () => !identical(forwards().single, f));
    final again = await listed(tester);
    expect(again.localPort, port);
    expect(again.target.uid, 'uid-baru');
    await flowing(tester, again);

    put(_pod('web-1-a'), event: 'DELETED');
    await dial(tester, again);
    await pumpUntil(tester, () => again.state == ForwardState.stopped);
    await tester.pump();
    await tester.tap(inRow(again, 'reopen'));
    await pumpUntil(tester, () => shows('sudah tidak ada, jadi'));
    expect(form, findsNothing);
    await tester.tap(inRow(again, 'remove'));
    await pumpReal(tester, 3);
    expect(forwards(), isEmpty);
    expect(shows('Belum ada port-forward'), isTrue);
    await finish(tester);
  });

  testWidgets('cluster terputus: dikatakan menunggu, pendengar tetap ada, lalu '
      'pulih', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    final f = await openForward(tester);
    final port = api.url.port;
    await tester.runAsync(api.close);
    await tester.runAsync(tab.session.reconnect);
    await pumpUntil(tester, () => f.state == ForwardState.offline);
    await tester.pump();
    expect(shows('Menunggu cluster'), isTrue);
    expect(dock.active!.needsCloseConfirm, isTrue);
    expect(badge, findsOneWidget);
    await tester.runAsync(() async {
      api = await FakeKubeApi.start(port: port);
    });
    api.onChannel = (c) => c.hello();
    put(_pod('web-1-a'));
    await tester.runAsync(tab.session.reconnect);
    await pumpUntil(tester, () => f.state == ForwardState.listening);
    await flowing(tester, f);
    expect(shows('Mendengarkan'), isTrue);
    await finish(tester);
  });

  testWidgets('papan ketik di daftar: panah memilih baris, Tab ke tombolnya, '
      'Esc meninggalkan dock', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    final a = await openForward(tester);
    await tester.tap(button);
    await showForm(tester);
    await press(tester, LogicalKeyboardKey.enter);
    final b = await listed(tester, 2);
    expect(b.localPort, isNot(a.localPort));
    final item = dock.active! as ForwardDockItem;
    expect(item.selected, same(b));
    await press(tester, LogicalKeyboardKey.arrowUp);
    expect(item.selected, same(a));
    // Salin, skema, buka: yang ketiga.
    for (var i = 0; i < 3; i++) {
      await press(tester, LogicalKeyboardKey.tab);
    }
    await press(tester, LogicalKeyboardKey.enter);
    expect(opened, ['http://localhost:${a.localPort}']);
    await press(tester, LogicalKeyboardKey.arrowDown);
    expect(item.selected, same(b));
    await press(tester, LogicalKeyboardKey.escape);
    expect(dock.hasFocus, isFalse);
    expect(dock.items, hasLength(1));
    await finish(tester);
  });

  testWidgets('jumlah koneksi berubah: tabel, isi cluster, dan bilah tab tidak '
      'digambar ulang', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    final f = await openForward(tester);
    await pumpReal(tester, 20);
    final rebuilt = <String>{};
    debugOnRebuildDirtyWidget = (e, _) =>
        rebuilt.add('${e.widget.runtimeType}');
    await flowing(tester, f);
    await flowing(tester, f);
    debugOnRebuildDirtyWidget = null;
    expect(rebuilt, isNotEmpty);
    for (final w in [
      'ClusterView',
      'ResourceTable',
      'ClusterDock',
      '_TabItem',
      'WorkspaceScreen',
    ]) {
      expect(rebuilt, isNot(contains(w)));
    }
    await finish(tester);
  });

  testWidgets('hanya baris yang berubah yang digambar ulang', (tester) async {
    await startApi(tester);
    put(_pod('web-1-b', uid: 'uid-2'));
    await pumpTab(tester);
    final a = await openForward(tester);
    final b = await openForward(tester, name: 'web-1-b', n: 2);
    await pumpReal(tester, 20);
    final counts = {a: 0, b: 0};
    debugOnRebuildDirtyWidget = (e, _) => e.visitAncestorElements((up) {
      for (final f in counts.keys) {
        if (up.widget.key == Key('kube.forward.row.${f.localPort}')) {
          counts[f] = counts[f]! + 1;
          return false;
        }
      }
      return true;
    });
    // Baris baru tidak menggambar ulang yang sudah ada.
    final c = await openDirectly(tester, tab);
    await pumpReal(tester, 3);
    expect(k('kube.forward.row.${c.localPort}'), findsOneWidget);
    expect(counts, {a: 0, b: 0});
    await flowing(tester, a);
    await flowing(tester, a);
    debugOnRebuildDirtyWidget = null;
    expect(
      find.descendant(
        of: k('kube.forward.row.${a.localPort}'),
        matching: find.textContaining('2 koneksi aktif · 2 total'),
      ),
      findsOneWidget,
    );
    expect(counts[b], 0);
    expect(counts[a], greaterThan(0));
    await finish(tester);
  });

  testWidgets('berhenti sendiri selagi daftar tidak dilihat: disebut di tab '
      'dock sampai dilihat', (tester) async {
    await startApi(tester);
    await pumpTab(
      tester,
      more: [InitialWorkspaceTab(TerminalTab(DemoLocalSession()))],
    );
    final f = await openForward(tester);
    final list = dock.active! as ForwardDockItem;
    await tester.tap(k('kube.detail.shell'));
    await pumpUntil(tester, () => dock.active is ShellDockItem);
    put(_pod('web-1-a', uid: 'uid-baru'));
    await dial(tester, f);
    await pumpUntil(tester, () => f.state == ForwardState.stopped);
    await pumpReal(tester, 2);
    expect(list.title, 'Port-forward (1 berhenti)');
    expect(find.text('Port-forward (1 berhenti)'), findsOneWidget);
    expect(list.icon, Icons.error_outline_rounded);
    dock.active = list;
    await pumpReal(tester, 3);
    expect(list.title, 'Port-forward');
    expect(shows('sudah diganti pod baru'), isTrue);

    // Daftarnya tab dock yang aktif, tetapi tab cluster-nya tersembunyi.
    list.stop(f);
    put(_pod('web-1-a', uid: 'uid-1'));
    final g = await openDirectly(tester, tab);
    await tester.tap(find.text('Local').last);
    await pumpReal(tester, 3);
    put(_pod('web-1-a', uid: 'uid-3'));
    await dial(tester, g);
    await pumpUntil(tester, () => g.state == ForwardState.stopped);
    await pumpReal(tester, 2);
    expect(list.title, 'Port-forward (1 berhenti)');
    await tester.tap(find.text('lab').first);
    await pumpReal(tester, 5);
    expect(list.title, 'Port-forward');
    await finish(tester);
  });

  // --- Menutup ---------------------------------------------------------------

  testWidgets('forward tanpa tab dock: tabnya dibuat, tanpa merebut tempat, '
      'dan menutup tab cluster bertanya', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    await detail(tester);
    await tester.tap(k('kube.detail.log'));
    await pumpUntil(tester, () => dock.active is LogDockItem);
    final f = await openDirectly(tester, tab);
    await pumpReal(tester, 3);
    expect(dock.items.whereType<ForwardDockItem>(), hasLength(1));
    expect(dock.active, isA<LogDockItem>());
    await pressChord(tester, LogicalKeyboardKey.keyW);
    await settle(tester);
    expect(find.text('•  Port-forward'), findsOneWidget);
    await tester.tap(endConfirm);
    await settle(tester);
    expect(await refuses(tester, f.localPort), isTrue);
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('tab cluster dibuang: forward yang dibuka langsung lewat '
      'manajernya ikut berhenti, dan manajernya ditutup', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    final f = await openDirectly(tester, tab);
    final manager = tab.forwards;
    await tester.pumpWidget(const SizedBox());
    expect(f.state, ForwardState.stopped);
    expect(await refuses(tester, f.localPort), isTrue);
    Object? error;
    await tester.runAsync(
      () => manager
          .resolve(FakeKubeApi.pods, _pod('web-1-a'), const ForwardPort(18473))
          .then<void>((_) {}, onError: (Object e) => error = e),
    );
    expect('$error', contains('sudah ditutup'));
    await finish(tester);
  });

  testWidgets('menutup daftar: tanya dulu, menyebut alamatnya, lalu semuanya '
      'berhenti; berpindah tab dock tidak', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    final f = await openForward(tester);
    await tester.tap(k('kube.detail.log'));
    await pumpUntil(tester, () => dock.items.length == 2);
    await pumpReal(tester, 5);
    expect(dock.active, isNot(isA<ForwardDockItem>()));
    await flowing(tester, f);
    await tester.tap(find.byTooltip('Tutup Port-forward'));
    await settle(tester);
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.textContaining('localhost:${f.localPort}'),
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Batal'));
    await settle(tester);
    expect(f.state, ForwardState.listening);
    await tester.tap(find.byTooltip('Tutup Port-forward'));
    await settle(tester);
    await tester.tap(endConfirm);
    await pumpReal(tester, 5);
    expect(forwards(), isEmpty);
    expect(await refuses(tester, f.localPort), isTrue);
    await finish(tester);
  });

  testWidgets('menutup tab cluster dengan forward dan shell: satu pertanyaan '
      'yang menyebut keduanya; sesudahnya port-nya bebas', (tester) async {
    await startApi(tester);
    await pumpTab(
      tester,
      more: [InitialWorkspaceTab(TerminalTab(DemoLocalSession()))],
    );
    final f = await openForward(tester);
    await tester.tap(k('kube.detail.shell'));
    await pumpUntil(
      tester,
      () => switch (dock.active) {
        final ShellDockItem i => i.session.connected.value,
        _ => false,
      },
    );
    await pumpReal(tester, 3);
    await pressChord(tester, LogicalKeyboardKey.keyW);
    await settle(tester);
    final ask = find.byType(AlertDialog);
    expect(ask, findsOneWidget);
    for (final t in ['•  Port-forward', '•  Shell web-1-a · app']) {
      expect(find.descendant(of: ask, matching: find.text(t)), findsOneWidget);
    }
    await tester.tap(endConfirm);
    await settle(tester);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(ClusterView), findsNothing);
    expect(await refuses(tester, f.localPort), isTrue);
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('menyambung ulang: forward ke server yang sama bertahan tanpa '
      'ditanya; hanya shell yang disebut; jalur lain menyebut keduanya', (
    tester,
  ) async {
    await startApi(tester);
    late FakeKubeApi other;
    await tester.runAsync(() async => other = await FakeKubeApi.start());
    final ctx = fakeContext(api, namespace: 'default');
    var current = ctx;
    await pumpWorkspace(
      tester,
      overrides: [
        kubeconfigLoaderProvider.overrideWithValue(
          (_) async => KubeconfigLoad(contexts: [current]),
        ),
        kubeEnvironmentProvider.overrideWithValue(() async => const {}),
      ],
    );
    tester.widget<HostsHome>(find.byType(HostsHome)).onOpenCluster!(ctx);
    await pumpUntil(
      tester,
      () => has(cell('web-1-a')) && api.activeWatches > 0,
    );
    final view = tester.widget<ClusterView>(find.byType(ClusterView));
    dock = view.dock!;
    final manager = view.forwards!.manager;
    await openForm(tester);
    await press(tester, LogicalKeyboardKey.enter);
    await pumpUntil(tester, () => manager.forwards.length == 1);
    await settle(tester);
    final f = manager.forwards.single;
    final again = k('kube.reconnect');
    var client = view.session.client;
    Future<void> reconnected() async {
      await pumpUntil(
        tester,
        () =>
            view.session.client != null &&
            !identical(view.session.client, client) &&
            has(cell('web-1-a')),
        reason: 'tersambung ulang',
      );
      client = view.session.client;
    }

    await tester.tap(again);
    await reconnected();
    expect(find.byType(AlertDialog), findsNothing);
    expect(f.state, ForwardState.listening);

    await detail(tester);
    await tester.tap(k('kube.detail.shell'));
    await pumpUntil(tester, () => dock.active?.needsCloseConfirm ?? false);
    await pumpUntil(tester, () => dock.active is ShellDockItem);
    await pumpUntil(tester, () => dock.active!.needsCloseConfirm);
    await tester.tap(again);
    await pumpUntil(tester, () => has(endConfirm));
    await settle(tester);
    expect(shows('•  Shell web-1-a'), isTrue);
    expect(shows('•  Port-forward'), isFalse);
    expect(shows('Port-forward tetap terbuka'), isTrue);
    await tester.tap(endConfirm);
    await reconnected();
    expect(f.state, ForwardState.listening);

    current = fakeContext(other, namespace: 'default');
    await tester.tap(again);
    await pumpUntil(tester, () => has(endConfirm));
    await settle(tester);
    expect(shows('•  Port-forward'), isTrue);
    expect(shows('localhost:${f.localPort}'), isTrue);
    await tester.tap(find.text('Batal'));
    await pumpReal(tester, 10);
    expect(f.state, ForwardState.listening);
    await finish(tester);
    await tester.runAsync(other.close);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
    'tab cluster tersembunyi lama: forward tetap jalan, dan mengikuti '
    'pod yang baru',
    (tester) async {
      await startApi(tester);
      put(_service(), type: FakeKubeApi.services);
      await pumpTab(
        tester,
        more: [InitialWorkspaceTab(TerminalTab(DemoLocalSession()))],
      );
      await tester.tap(k('kube.nav./services'));
      await pumpUntil(tester, () => has(cell('toko')));
      final f = await openForward(tester, name: 'toko');
      await tester.tap(find.text('Local').last);
      await tester.pump();
      await tester.pump(kHiddenPauseAfter + const Duration(seconds: 1));
      expect(dock.suspended.value, isTrue);
      expect(
        find.descendant(of: badge, matching: find.text('1')),
        findsOneWidget,
      );
      await flowing(tester, f);
      expect(api.channels.last.podName, 'web-1-a');
      put(_pod('web-1-b', uid: 'uid-2'));
      put(_pod('web-1-a'), event: 'DELETED');
      await pumpUntil(tester, () => f.readyPods.join() == 'web-1-b');
      await flowing(tester, f);
      expect(api.channels.last.podName, 'web-1-b');
      await finish(tester);
    },
  );

  // --- Bilah tab dan ukuran --------------------------------------------------

  testWidgets('hitungan di bilah tab tidak menggeser tab mana pun', (
    tester,
  ) async {
    await startApi(tester);
    final many = [
      for (var i = 0; i < 7; i++)
        InitialWorkspaceTab(TerminalTab(DemoLocalSession())),
    ];
    await pumpTab(
      tester,
      width: 800,
      height: 520,
      before: many.take(2).toList(),
      more: many.skip(2).toList(),
    );
    List<Rect> tabs() => [
      for (final e
          in find
              .byWidgetPredicate((w) => '${w.runtimeType}' == '_TabItem')
              .evaluate())
        tester.getRect(find.byElementPredicate((x) => identical(x, e))),
    ];
    await pumpReal(tester, 10);
    final before = tabs();
    expect(before, hasLength(8));
    await openForward(tester);
    await pumpReal(tester, 10);
    expect(badge, findsOneWidget);
    expect(tabs(), before);
    expect(
      find.ancestor(
        of: badge,
        matching: find.byTooltip('lab\n1 port-forward terbuka'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await finish(tester);
  });

  for (final theme in ['dark', 'light']) {
    testWidgets('jendela terkecil, nama panjang, banyak baris: tidak ada yang '
        'meluber ($theme)', (tester) async {
      final long = 'layanan-${'sangat-' * 20}panjang-0';
      await startApi(tester);
      put(
        _pod(
          long,
          uid: 'uid-p',
          ports: [
            {'name': 'a\nb${'n' * 300}', 'containerPort': 18490},
            for (var i = 0; i < 20; i++)
              {'name': 'p$i', 'containerPort': 18500 + i},
          ],
        ),
      );
      await pumpTab(
        tester,
        width: 800,
        height: 520,
        prefs: level('production'),
        theme: theme,
      );
      final at = tester.getRect(k('kube.table')).center;
      expect(at, isNotNull);
      for (var i = 1; i <= 8; i++) {
        unawaited(
          tab.forwarding.open(
            tester.element(find.byType(ClusterView)),
            FakeKubeApi.pods,
            _pod(
              long,
              uid: 'uid-p',
              ports: [
                {'name': 'a\nb${'n' * 300}', 'containerPort': 18490},
                for (var i = 0; i < 20; i++)
                  {'name': 'p$i', 'containerPort': 18500 + i},
              ],
            ),
          ),
        );
        await showForm(tester);
        expect(tester.takeException(), isNull);
        await press(tester, LogicalKeyboardKey.enter);
        await pumpUntil(tester, () => has(confirm));
        await settle(tester);
        expect(tester.takeException(), isNull);
        await tester.tap(confirm);
        await listed(tester, i);
      }
      expect(tester.takeException(), isNull);
      dock.height = 1;
      await tester.pump();
      expect(tester.takeException(), isNull);
      final f = forwards().last;
      put(_pod(long, uid: 'lain'));
      await dial(tester, f);
      await pumpUntil(tester, () => f.state == ForwardState.stopped);
      await tester.pump();
      expect(tester.takeException(), isNull);
      await finish(tester);
    });
  }
}
