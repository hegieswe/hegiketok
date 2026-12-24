// Shell container di dock tab cluster: izin, pemilih container, konfirmasi
// Produksi, tanda merah, terkunci, berakhir, menutup, dan papan ketik.
// Semua lalu lintas ke FakeKubeApi di 127.0.0.1; tidak ada container nyata.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/settings/settings_providers.dart';
import 'package:nexus_term/src/features/hosts/hosts_home.dart';
import 'package:nexus_term/src/features/kube/access_dialog.dart';
import 'package:nexus_term/src/features/kube/cluster_dock.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/kube/cluster_view.dart';
import 'package:nexus_term/src/features/kube/container_picker.dart';
import 'package:nexus_term/src/features/kube/exec_view.dart';
import 'package:nexus_term/src/features/kube/log_dock_item.dart';
import 'package:nexus_term/src/features/terminal/session_view.dart';
import 'package:nexus_term/src/features/terminal/terminal_tab.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_channel.dart' show execTarget;
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

import '../support/app_harness.dart';
import '../support/demo_sessions.dart';
import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';

const _podPath = '/api/v1/namespaces/default/pods/web-1-a';

Map<String, dynamic> _pod(
  String name, {
  String uid = 'uid-1',
  List<String> containers = const ['app'],
  List<String> init = const [],
  Map<String, Map<String, dynamic>> states = const {},
  String? preferred,
}) {
  Map<String, dynamic> status(String c) => {
    'name': c,
    'restartCount': 0,
    'state': states[c] ?? {'running': <String, dynamic>{}},
  };
  return {
    'metadata': {
      'name': name,
      'namespace': 'default',
      'uid': uid,
      if (preferred != null)
        'annotations': {'kubectl.kubernetes.io/default-container': preferred},
    },
    'spec': {
      'containers': [
        for (final c in containers) {'name': c, 'image': 'contoh/$c:1'},
      ],
      'initContainers': [
        for (final c in init) {'name': c, 'image': 'contoh/$c:1'},
      ],
    },
    'status': {
      'phase': 'Running',
      'containerStatuses': [for (final c in containers) status(c)],
      'initContainerStatuses': [for (final c in init) status(c)],
    },
  };
}

const _waiting = {
  'waiting': {'reason': 'CrashLoopBackOff'},
};
const _done = {
  'terminated': {'reason': 'Completed', 'exitCode': 0},
};

extension on FakeChannel {
  void out(String s) => send(1, utf8.encode(s));
  String get input => utf8.decode([
    for (final (n, d) in received)
      if (n == 0) ...d,
  ]);
  void exit(int code) {
    send(
      3,
      utf8.encode(
        jsonEncode(
          code == 0
              ? {'status': 'Success'}
              : {
                  'status': 'Failure',
                  'reason': 'NonZeroExitCode',
                  'details': {
                    'causes': [
                      {'reason': 'ExitCode', 'message': '$code'},
                    ],
                  },
                },
        ),
      ),
    );
    unawaited(close());
  }
}

/// Animasi dialog sampai selesai.
Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  late FakeKubeApi api;
  late ClusterTab tab;
  late DockController dock;

  setUpAll(useRealHttpForFakeApi);

  void put(Map<String, dynamic> pod, {String? event}) =>
      api.emit(FakeKubeApi.pods, pod, event: event);

  Future<void> startApi(WidgetTester tester) async {
    await tester.runAsync(() async => api = await FakeKubeApi.start());
    api.onChannel = (c) => c.out('/ # ');
    put(_pod('web-1-a'));
    put(_pod('web-1-b', uid: 'uid-2'));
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
      tabs: [InitialWorkspaceTab(tab), ...more],
    );
    await pumpUntil(
      tester,
      () => find.text('web-1-a').evaluate().isNotEmpty && api.activeWatches > 0,
      reason: 'baris pod',
    );
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await pumpUntil(
      tester,
      () => api.openConnections == 0,
      reason: 'koneksi tertutup',
    );
    await tester.runAsync(api.close);
    await tester.pump(const Duration(seconds: 20));
  }

  ProviderContainer providers(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(WorkspaceScreen)));

  Future<void> setLevel(WidgetTester tester, ProtectionLevel l) async {
    final n = providers(tester).read(clusterSettingsProvider.notifier);
    final s = n.forContext(tab.session.context).copyWith(protection: l);
    await tester.runAsync(() => n.save(s));
    await tester.pump();
  }

  Future<void> setReadOnly(WidgetTester tester, bool v) async {
    await tester.runAsync(
      () => providers(tester).read(globalReadOnlyProvider.notifier).set(v),
    );
    await tester.pump();
  }

  Finder cell(String name) => find.descendant(
    of: find.byKey(const Key('kube.table')),
    matching: find.text(name),
  );
  final button = find.byKey(const Key('kube.detail.shell'));
  final confirm = find.byKey(const Key('kube.access.confirm'));
  final dialog = find.byType(AlertDialog);
  final locked = find.byKey(const Key('kube.shell.locked'));
  final cut = find.byKey(const Key('kube.shell.cut'));
  final ended = find.byKey(const Key('kube.shell.ended'));
  final reopen = find.byKey(const Key('kube.shell.reopen'));
  final endConfirm = find.byKey(const Key('kube.dock.confirmClose'));
  Finder container(String n) => find.byKey(Key('kube.container.$n'));
  bool shows(String part) => find.textContaining(part).evaluate().isNotEmpty;

  Future<void> detail(WidgetTester tester, [String name = 'web-1-a']) async {
    await tester.tap(cell(name));
    await pumpReal(tester, 6);
  }

  ShellDockItem item() => dock.active! as ShellDockItem;

  /// Shell [n] (mulai 1) terbuka dan promptnya tampil.
  Future<FakeChannel> opened(WidgetTester tester, [int n = 1]) async {
    await pumpUntil(
      tester,
      () =>
          api.channels.length == n &&
          dock.active is ShellDockItem &&
          item().session.connected.value &&
          item().terminal.buffer.getText().contains('/ #'),
      reason: 'shell $n terbuka',
    );
    await pumpReal(tester, 3);
    return api.channels.last;
  }

  Future<FakeChannel> openShell(
    WidgetTester tester, {
    String name = 'web-1-a',
    int n = 1,
  }) async {
    await detail(tester, name);
    await tester.tap(button);
    return opened(tester, n);
  }

  /// Danger: Color di bingkai shell (null = tidak merah).
  bool framed(WidgetTester tester) {
    final c = tester.widget<Container>(
      find.byKey(const Key('kube.shell.frame')),
    );
    final d = c.foregroundDecoration as BoxDecoration?;
    return (d?.border as Border?)?.top.color == AppTheme.danger;
  }

  Future<void> press(WidgetTester tester, LogicalKeyboardKey k) async {
    await tester.sendKeyEvent(k);
    await pumpReal(tester, 3);
  }

  // --- Membuka ---------------------------------------------------------------

  testWidgets('satu container: langsung terbuka, ketikan sampai, judul dari '
      'data sendiri', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    final ch = await openShell(tester);
    expect(dialog, findsNothing);
    expect(ch.uri.queryParameters['container'], 'app');
    expect(dock.active!.title, 'Shell web-1-a · app');
    expect(dock.active!.danger, isFalse);
    expect(framed(tester), isFalse);
    expect(item().focusNode.hasFocus, isTrue);
    item().terminal.textInput('ls\r');
    await pumpUntil(tester, () => ch.input == 'ls\r', reason: 'ketikan');
    ch.out('\x1b]2;judul palsu\x07');
    await pumpReal(tester);
    expect(dock.active!.title, 'Shell web-1-a · app');
    expect(shows('judul palsu'), isFalse);
    await finish(tester);
  });

  testWidgets('s di tabel membuka; ditekan cepat berkali-kali tetap satu shell; '
      'shell yang sama ditampilkan, bukan dibuka lagi', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    api.latency = const Duration(milliseconds: 40);
    await detail(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.pump();
    await tester.tap(button);
    await opened(tester);
    api.latency = Duration.zero;
    await tester.tap(button);
    await pumpReal(tester, 15);
    expect(api.channels, hasLength(1));
    expect(dock.items, hasLength(1));
    expect(item().focusNode.hasFocus, isTrue);
    await finish(tester);
  });

  testWidgets('bukan pod: tidak ada tombol dan s tidak berbuat apa-apa', (
    tester,
  ) async {
    await startApi(tester);
    seedRelations(api);
    await pumpTab(tester);
    await tester.tap(find.byKey(const Key('kube.nav.apps/deployments')));
    await pumpUntil(tester, () => cell('web').evaluate().isNotEmpty);
    await detail(tester, 'web');
    expect(find.byKey(const Key('kube.detail.log')), findsOneWidget);
    expect(button, findsNothing);
    await press(tester, LogicalKeyboardKey.keyS);
    expect(dock.items, isEmpty);
    await finish(tester);
  });

  testWidgets('beberapa container: hanya yang berjalan ditawarkan, bawaan dari '
      'anotasi; batal = 0 permintaan', (tester) async {
    await startApi(tester);
    put(
      _pod(
        'web-1-a',
        containers: ['app', 'proxy', 'rusak'],
        init: ['siap', 'jaring'],
        states: {'rusak': _waiting, 'siap': _done},
        preferred: 'proxy',
      ),
    );
    await pumpTab(tester);
    await detail(tester);
    await tester.tap(button);
    await pumpUntil(tester, () => container('app').evaluate().isNotEmpty);
    await settle(tester);
    expect(container('proxy'), findsOneWidget);
    expect(container('jaring'), findsOneWidget, reason: 'init yang berjalan');
    expect(container('rusak'), findsNothing);
    expect(container('siap'), findsNothing);
    expect(shows('rusak (CrashLoopBackOff)'), isTrue);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(container('app'), findsNothing);
    expect(api.channels, isEmpty);
    expect(dock.items, isEmpty);

    await tester.tap(button);
    await pumpUntil(tester, () => container('app').evaluate().isNotEmpty);
    await settle(tester);
    await press(tester, LogicalKeyboardKey.enter); // bawaan
    final ch = await opened(tester);
    expect(ch.uri.queryParameters['container'], 'proxy');
    await finish(tester);
  });

  test('isi pemilih: urutan, bawaan, dan alasan', () {
    final pod = _pod(
      'p',
      containers: ['app', 'proxy'],
      init: ['siap'],
      states: {'app': _waiting, 'siap': _done},
      preferred: 'app',
    );
    final all = podContainers(pod);
    expect([for (final c in all) (c.name, c.running, c.init)], [
      ('app', false, false),
      ('proxy', true, false),
      ('siap', false, true),
    ]);
    // Bawaan yang tidak berjalan tidak dipilihkan.
    expect(defaultContainer(pod, all)?.name, 'proxy');
    expect(nothingRunning(_pod('p')), isNull);
    final none = _pod('p', states: {'app': _waiting});
    expect(nothingRunning(none), contains('app (CrashLoopBackOff)'));
    expect(
      nothingRunning({
        'metadata': {'name': 'p'},
        'spec': {
          'containers': [
            {'name': 'app'},
          ],
        },
      }),
      contains('app (belum dibuat)'),
    );
  });

  testWidgets('A, B, lalu A lagi dengan cepat: satu pemilih container', (
    tester,
  ) async {
    await startApi(tester);
    final a = _pod('web-1-a', containers: const ['app', 'sidecar']);
    final b = _pod(
      'web-1-b',
      uid: 'uid-2',
      containers: const ['app', 'sidecar'],
    );
    put(a);
    put(b);
    await pumpTab(tester);
    final context = tester.element(find.byType(Scaffold).first);
    for (final p in [a, b, a]) {
      unawaited(tab.shells.open(context, p));
    }
    await pumpUntil(tester, () => dialog.evaluate().isNotEmpty);
    await pumpReal(tester, 10);
    expect(dialog, findsOneWidget);
    expect(find.text('Pod web-1-a'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.escape);
    await settle(tester);
    expect(dialog, findsNothing);
    expect(tab.shells.isOpening(a), isFalse);
    await finish(tester);
  });

  testWidgets('tidak ada container yang berjalan: nonaktif dengan alasan', (
    tester,
  ) async {
    await startApi(tester);
    put(_pod('web-1-a', states: {'app': _waiting}));
    await pumpTab(tester);
    await detail(tester);
    await tester.tap(button, warnIfMissed: false);
    await press(tester, LogicalKeyboardKey.keyS);
    await pumpUntil(tester, () => shows('app (CrashLoopBackOff)'));
    expect(dock.items, isEmpty);
    expect(api.channels, isEmpty);
    await finish(tester);
  });

  // --- Izin ------------------------------------------------------------------

  for (final global in [false, true]) {
    testWidgets('hanya-baca ${global ? 'global' : 'cluster'}: nonaktif dengan '
        'alasan', (tester) async {
      await startApi(tester);
      await pumpTab(
        tester,
        prefs: global ? {'kube.globalReadOnly': true} : level('readOnly'),
      );
      await detail(tester);
      final reason = global
          ? 'Mode hanya-baca global aktif: shell ke container dinonaktifkan.'
          : 'Cluster ini Hanya-baca: shell ke container dinonaktifkan.';
      expect(
        find.descendant(of: find.byTooltip(reason), matching: button)
                .evaluate()
                .isNotEmpty ||
            find.descendant(of: button, matching: find.byTooltip(reason))
                .evaluate()
                .isNotEmpty,
        isTrue,
      );
      await tester.tap(button, warnIfMissed: false);
      await press(tester, LogicalKeyboardKey.keyS);
      await pumpUntil(tester, () => find.text(reason).evaluate().isNotEmpty);
      expect(api.channels, isEmpty);
      expect(dock.items, isEmpty);
      await finish(tester);
    });
  }

  testWidgets('izin pods/exec: create atau get cukup; tanpa keduanya nonaktif', (
    tester,
  ) async {
    await startApi(tester);
    var allowed = <String>{};
    api.accessPolicy = (a) =>
        a['subresource'] != 'exec' || allowed.contains('${a['verb']}');
    await pumpTab(tester);
    await detail(tester);
    const reason =
        'Butuh izin create atau get pods/exec di namespace default.';
    await pumpUntil(
      tester,
      () => find.byTooltip('$reason\nKlik untuk memeriksa izinnya lagi.').evaluate().isNotEmpty,
      reason: 'alasan',
    );
    expect(
      {
        for (final a in api.accessReviews)
          if (a['subresource'] == 'exec') a['verb'],
      },
      {'create', 'get'},
    );
    await press(tester, LogicalKeyboardKey.keyS);
    await pumpUntil(tester, () => find.text(reason).evaluate().isNotEmpty);
    expect(api.channels, isEmpty);

    // Tombol yang nonaktif bertanya lagi saat diklik.
    allowed = {'get'};
    await tester.tap(button);
    await opened(tester);
    expect(find.byTooltip('$reason\nKlik untuk memeriksa izinnya lagi.'), findsNothing);
    await finish(tester);
  });

  testWidgets('izin yang baru diberikan: cukup buka lagi detailnya atau tekan '
      's; tanpa banjir pertanyaan', (tester) async {
    await startApi(tester);
    var allowed = false;
    api.accessPolicy = (a) => a['subresource'] != 'exec' || allowed;
    int asked() =>
        api.accessReviews.where((a) => a['subresource'] == 'exec').length;
    final denied = find.byTooltip(RegExp('^Butuh izin create'));
    await pumpTab(tester);
    await detail(tester);
    await pumpUntil(tester, () => denied.evaluate().isNotEmpty);
    expect(asked(), 4); // dua verb, untuk namespace lalu pod-nya

    // Menggambar ulang tidak bertanya lagi; menekan berkali-kali bertanya
    // sekali selama jawabannya belum datang.
    put(_pod('web-1-a')..['metadata']['labels'] = {'a': 'b'});
    await pumpReal(tester, 20);
    expect(asked(), 4);
    for (var i = 0; i < 5; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    }
    await pumpReal(tester, 20);
    expect(asked(), 8);
    expect(denied, findsOneWidget);

    allowed = true;
    await tester.tap(find.byKey(const Key('kube.detail.close')));
    await pumpReal(tester, 6);
    await detail(tester);
    await pumpUntil(tester, () => denied.evaluate().isEmpty);
    await tester.tap(button);
    await opened(tester);
    await finish(tester);
  });

  testWidgets('pemeriksaan izin tanpa jawaban: tetap dicoba', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    await pumpReal(tester, 30); // pemeriksaan navigasi selesai dulu
    api.override(
      '/apis/authorization.k8s.io/v1/selfsubjectaccessreviews',
      '{}',
      status: 500,
    );
    await openShell(tester);
    await finish(tester);
  });

  // --- Produksi --------------------------------------------------------------

  testWidgets('Produksi: konfirmasi menyebut semuanya, Enter = batal = 0 '
      'permintaan, lalu bingkai dan judul merah', (tester) async {
    await startApi(tester);
    await pumpTab(tester, prefs: level('production'));
    await detail(tester);
    await tester.tap(button);
    await pumpUntil(tester, () => dialog.evaluate().isNotEmpty);
    await settle(tester);
    for (final t in ['lab', 'default', 'web-1-a', 'app']) {
      expect(
        find.descendant(of: dialog, matching: find.text(t)),
        findsOneWidget,
        reason: t,
      );
    }
    await press(tester, LogicalKeyboardKey.enter);
    await settle(tester);
    expect(dialog, findsNothing);
    await pumpReal(tester, 15);
    expect(api.requestCount('$_podPath/exec'), 0);
    expect(dock.items, isEmpty);

    await tester.tap(button);
    await pumpUntil(tester, () => confirm.evaluate().isNotEmpty);
    await settle(tester);
    await tester.tap(confirm);
    await tester.tap(confirm, warnIfMissed: false);
    await opened(tester);
    await settle(tester);
    expect(find.byType(WorkspaceScreen), findsOneWidget);
    expect(dock.active!.danger, isTrue);
    expect(framed(tester), isTrue);
    expect(find.text('PRODUKSI'), findsOneWidget);
    expect(item().focusNode.hasFocus, isTrue);
    await finish(tester);
  });

  testWidgets('menjadi Produksi selagi pemilih terbuka: tetap ditanya', (
    tester,
  ) async {
    await startApi(tester);
    put(_pod('web-1-a', containers: ['app', 'proxy']));
    await pumpTab(tester);
    await detail(tester);
    await tester.tap(button);
    await pumpUntil(tester, () => container('app').evaluate().isNotEmpty);
    await setLevel(tester, ProtectionLevel.production);
    await tester.tap(container('proxy'));
    await pumpUntil(tester, () => confirm.evaluate().isNotEmpty);
    expect(
      find.descendant(of: dialog, matching: find.text('proxy')),
      findsOneWidget,
    );
    expect(api.channels, isEmpty);
    await finish(tester);
  });

  for (final (what, change, message) in [
    (
      'pod diganti yang baru bernama sama',
      () => put(_pod('web-1-a', uid: 'uid-baru')),
      'sudah diganti',
    ),
    (
      'pod dihapus',
      () => put(_pod('web-1-a'), event: 'DELETED'),
      'sudah tidak ada',
    ),
    (
      'container berhenti',
      () => put(_pod('web-1-a', states: {'app': _waiting})),
      'tidak lagi berjalan',
    ),
  ]) {
    testWidgets('$what selagi konfirmasi terbuka: tidak dibuka', (
      tester,
    ) async {
      await startApi(tester);
      await pumpTab(tester, prefs: level('production'));
      await detail(tester);
      await tester.tap(button);
      await pumpUntil(tester, () => confirm.evaluate().isNotEmpty);
      await settle(tester);
      change();
      await pumpReal(tester);
      await tester.tap(confirm);
      await pumpUntil(tester, () => shows(message), reason: message);
      await pumpReal(tester, 15);
      expect(api.channels, isEmpty);
      expect(dock.items, isEmpty);
      await finish(tester);
    });
  }

  testWidgets('disetujui, lalu jendela tidak tampil dan pod-nya diganti: '
      'tidak ada shell ke pod baru', (tester) async {
    await startApi(tester);
    await pumpTab(tester, prefs: level('production'));
    await detail(tester);
    await tester.tap(button);
    await pumpUntil(tester, () => confirm.evaluate().isNotEmpty);
    await settle(tester);
    await tester.tap(confirm);
    // Waktu berjalan tanpa satu bingkai pun.
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.binding.delayed(const Duration(milliseconds: 20));
    }
    expect(dock.active, isA<ShellDockItem>());
    expect(api.channels, isEmpty);
    put(_pod('web-1-a', uid: 'uid-BARU'));
    await pumpUntil(tester, () => ended.evaluate().isNotEmpty);
    expect(shows('sudah diganti'), isTrue);
    expect(item().terminal.buffer.getText(), isNot(contains('/ #')));
    final ch = api.channels.single;
    await pumpUntil(tester, () => ch.closed);
    expect(ch.received, isEmpty);
    await finish(tester);
  });

  testWidgets('jendela tidak tampil sampai izinnya habis: tidak dibuka, dan '
      'dikatakan sebabnya', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    await detail(tester);
    await tester.tap(button);
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 2)),
      );
      await tester.binding.delayed(const Duration(milliseconds: 20));
    }
    expect(item().end, isNull);
    await tester.binding.delayed(const Duration(seconds: 31));
    expect(item().end?.reason, contains('30 detik'));
    await pumpReal(tester, 10);
    expect(ended, findsOneWidget);
    expect(api.channels, isEmpty);
    await tester.tap(reopen);
    await opened(tester);
    await finish(tester);
  });

  testWidgets('hanya-baca menyala selagi konfirmasi terbuka: tidak dibuka', (
    tester,
  ) async {
    await startApi(tester);
    await pumpTab(tester, prefs: level('production'));
    await detail(tester);
    await tester.tap(button);
    await pumpUntil(tester, () => confirm.evaluate().isNotEmpty);
    await settle(tester);
    await setReadOnly(tester, true);
    await tester.tap(confirm);
    await pumpUntil(tester, () => shows('Mode hanya-baca global aktif'));
    await pumpReal(tester, 15);
    expect(api.channels, isEmpty);
    await finish(tester);
  });

  testWidgets('menjadi Produksi sebelum terbuka tanpa pernah ditanya: '
      'dibatalkan', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    await detail(tester);
    api.stallUpgrades = true;
    await tester.tap(button);
    await pumpUntil(tester, () => dock.active is ShellDockItem);
    await pumpReal(tester);
    expect(shows('Membuka shell'), isTrue);
    await setLevel(tester, ProtectionLevel.production);
    await tester.pump();
    expect(shows('menjadi Produksi sebelum shell terbuka'), isTrue);
    expect(item().session.connected.value, isFalse);
    api.stallUpgrades = false;
    await tester.tap(reopen);
    await pumpUntil(tester, () => confirm.evaluate().isNotEmpty);
    await settle(tester);
    await tester.tap(confirm);
    await opened(tester, 2); // yang pertama: permintaan yang macet
    await finish(tester);
  });

  for (final theme in ['dark', 'light']) {
    testWidgets('tombol yang terfokus terlihat di kedua konfirmasi ($theme)', (
      tester,
    ) async {
      await startApi(tester);
      await pumpTab(tester, prefs: level('production'), theme: theme);
      await detail(tester);

      double contrast(Color a, Color b) {
        final x = a.computeLuminance(), y = b.computeLuminance();
        return (x > y ? x + 0.05 : y + 0.05) / (x > y ? y + 0.05 : x + 0.05);
      }

      BorderSide side(Finder b) {
        final m = tester.widget<Material>(
          find.descendant(of: b, matching: find.byType(Material)).first,
        );
        return (m.shape! as OutlinedBorder).side;
      }

      Future<void> check(Finder safe, Finder go) async {
        void only(Finder on, Finder off) {
          expect(side(on).width, greaterThanOrEqualTo(2));
          expect(
            contrast(side(on).color, AppTheme.surfaceHigh),
            greaterThanOrEqualTo(3),
          );
          expect(side(off).style, BorderStyle.none);
        }

        only(safe, go);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await settle(tester);
        only(go, safe);
      }

      await tester.tap(button);
      await pumpUntil(tester, () => confirm.evaluate().isNotEmpty);
      await settle(tester);
      final safe = find.widgetWithText(TextButton, 'Batal');
      await check(safe, confirm);
      await tester.tap(confirm);
      await opened(tester);
      await tester.tap(find.byTooltip('Tutup Shell web-1-a · app'));
      await settle(tester);
      await check(safe, endConfirm);
      await tester.tap(safe);
      await settle(tester);
      await finish(tester);
    });
  }

  testWidgets('confirmAccess: boleh langsung tanpa dialog, ditolak tetap '
      'ditolak', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: const Scaffold(body: SizedBox(key: Key('x'))),
      ),
    );
    final c = tester.element(find.byKey(const Key('x')));
    Future<Confirmation?> ask(AccessDecision d) =>
        confirmAccess(c, d, cluster: 'lab', target: 'Pod: a');
    expect(await ask(const Allowed()), isA<Clicked>());
    expect(await ask(const Denied(reason: 'x')), isNull);
    expect(await ask(const NeedsTypedName(expected: 'a')), isNull);
    expect(dialog, findsNothing);
  });

  // --- Selama terbuka --------------------------------------------------------

  testWidgets('hanya-baca global saat terbuka: pita dengan alasan, ketikan '
      'tidak terkirim, lalu kembali', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    final ch = await openShell(tester);
    expect(locked, findsNothing);
    await setReadOnly(tester, true);
    expect(locked, findsOneWidget);
    expect(shows('Masukan dikunci'), isTrue);
    expect(
      find.descendant(
        of: locked,
        matching: find.textContaining('Mode hanya-baca global aktif'),
      ),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    item().terminal.textInput('rm\r');
    ch.out('masih mengalir');
    await pumpUntil(
      tester,
      () => item().terminal.buffer.getText().contains('masih mengalir'),
    );
    expect(ch.input, '');
    await setReadOnly(tester, false);
    expect(locked, findsNothing);
    item().terminal.textInput('a');
    await pumpUntil(tester, () => ch.input == 'a');
    await finish(tester);
  });

  /// Tempelan yang terpotong oleh mode hanya-baca, sudah dibuka lagi.
  Future<void> cutPaste(WidgetTester tester, FakeChannel ch) async {
    item().terminal.paste('rm -rf /data/a ' * (64 * 1024));
    await pumpUntil(tester, () => ch.input.isNotEmpty, reason: 'berjalan');
    await setReadOnly(tester, true);
    expect(locked, findsOneWidget);
    expect(cut, findsNothing, reason: 'satu pita saja');
    expect(
      find.descendant(
        of: locked,
        matching: find.byKey(const Key('kube.band.more')),
      ),
      findsOneWidget,
    );
    await setReadOnly(tester, false);
    expect(locked, findsNothing);
    expect(cut, findsOneWidget);
    await pumpReal(tester, 5);
  }

  testWidgets('tempelan terpotong: pita tetap setelah dibuka lagi, Enter '
      'ditahan, sampai Ctrl+C atau dilepas', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    final ch = await openShell(tester);
    expect(cut, findsNothing);
    await cutPaste(tester, ch);
    expect(shows('Enter ditahan'), isTrue);
    expect(shows('walau tidak terlihat'), isTrue);
    expect(shows('tempelan yang memuat baris baru'), isTrue);
    expect(shows('Ctrl+C'), isTrue);
    var n = ch.input.length;
    await press(tester, LogicalKeyboardKey.enter);
    await press(tester, LogicalKeyboardKey.numpadEnter);
    expect(ch.input.length, n);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await pumpUntil(tester, () => ch.input.substring(n) == '\x03');
    await tester.pump();
    expect(cut, findsNothing);
    await press(tester, LogicalKeyboardKey.enter);
    await pumpUntil(tester, () => ch.input.substring(n) == '\x03\r');

    await cutPaste(tester, ch);
    n = ch.input.length;
    // Lewat papan ketik: tombolnya yang memegang fokus, lalu hilang.
    Focus.of(tester.element(find.text('Izinkan Enter'))).requestFocus();
    await tester.pump();
    expect(item().focusNode.hasFocus, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpReal(tester, 5);
    expect(cut, findsNothing);
    expect(ch.input.length, n);
    expect(item().focusNode.hasFocus, isTrue);
    await press(tester, LogicalKeyboardKey.enter);
    await pumpUntil(tester, () => ch.input.substring(n) == '\r');

    // Shell yang sudah berakhir tidak menyimpan pitanya.
    await cutPaste(tester, ch);
    ch.exit(0);
    await pumpUntil(tester, () => ended.evaluate().isNotEmpty);
    await tester.pump();
    expect(cut, findsNothing);
    await finish(tester);
  });

  for (final (w, h) in [(1280.0, 800.0), (800.0, 520.0)]) {
    testWidgets('tempelan terpotong di dock terendah ($w): terminalnya tetap '
        'terlihat', (tester) async {
      await startApi(tester);
      await pumpTab(
        tester,
        width: w,
        height: h,
        prefs: level('production'),
      );
      await detail(tester);
      await tester.tap(button);
      await pumpUntil(tester, () => confirm.evaluate().isNotEmpty);
      await settle(tester);
      await tester.tap(confirm);
      final ch = await opened(tester);
      dock.height = 1;
      await tester.pump();
      final view = find.byType(TerminalView);
      final state = tester.state(view);
      await cutPaste(tester, ch);
      expect(
        tester.getSize(find.byType(SessionView)).height,
        greaterThanOrEqualTo(48),
      );
      expect(tester.state(view), same(state), reason: 'tidak dibuat ulang');
      expect(shows('Enter ditahan'), isTrue);
      expect(tester.takeException(), isNull);
      await finish(tester);
    });
  }

  testWidgets('menjadi Produksi saat terbuka: merah tanpa pertanyaan, masukan '
      'tetap terbuka; turun lagi, merahnya hilang', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    final ch = await openShell(tester);
    await setLevel(tester, ProtectionLevel.production);
    expect(dialog, findsNothing);
    expect(framed(tester), isTrue);
    expect(dock.active!.danger, isTrue);
    expect(locked, findsNothing);
    item().terminal.textInput('a');
    await pumpUntil(tester, () => ch.input == 'a');
    // Tetap merah selama mode global mengunci.
    await setReadOnly(tester, true);
    expect(framed(tester), isTrue);
    await setReadOnly(tester, false);
    await setLevel(tester, ProtectionLevel.careful);
    expect(framed(tester), isFalse);
    await finish(tester);
  });

  testWidgets('pindah server atau jalur: terkunci terus, dan dikatakan butuh '
      'shell baru', (tester) async {
    await startApi(tester);
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 500);
    addTearDown(tester.view.reset);
    final s = fakeSession(api, namespace: 'default');
    await tester.runAsync(s.connect);
    var route = 'a';
    final access = KubeAccess(
      level: () => ProtectionLevel.careful,
      globalReadOnly: () => false,
      routeIdentity: () => route,
    );
    final dock = DockController();
    SharedPreferences.setMockInitialValues({});
    late SharedPreferences prefs;
    await tester.runAsync(
      () async => prefs = await SharedPreferences.getInstance(),
    );
    final grant = await access.request(
      KubeAction.shell,
      target: execTarget('default', 'web-1-a', 'app'),
      confirm: (_) async => null,
    );
    final i = ShellDockItem(
      client: s.client!,
      access: access,
      grant: grant!,
      confirmed: false,
      cluster: 'lab',
      namespace: 'default',
      pod: 'web-1-a',
      uid: 'uid-1',
      container: 'app',
      onReopen: (_, _) {},
    );
    dock.open(i);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
        child: MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: ClusterDock(controller: dock, child: const SizedBox()),
          ),
        ),
      ),
    );
    await pumpUntil(tester, () => i.session.connected.value);
    route = 'b';
    access.refresh();
    route = 'a';
    access.refresh();
    await tester.pump();
    expect(locked, findsOneWidget);
    expect(shows('Buka shell baru'), isTrue);
    await tester.pumpWidget(const SizedBox());
    dock.dispose();
    access.dispose();
    s.dispose();
    await finish(tester);
  });

  // --- Berakhir --------------------------------------------------------------

  testWidgets('selesai: kode keluar, keluaran terakhir tetap terlihat, "Buka '
      'lagi" membuka sesi baru', (tester) async {
    await startApi(tester);
    await pumpTab(tester, width: 800, height: 520);
    final ch = await openShell(tester);
    ch.out([for (var i = 0; i < 60; i++) 'baris $i\r\n'].join());
    ch.out('terakhir');
    ch.exit(3);
    await pumpUntil(tester, () => ended.evaluate().isNotEmpty);
    await pumpReal(tester, 4);
    expect(
      find.descendant(of: ended, matching: find.textContaining('kode keluar 3')),
      findsOneWidget,
    );
    expect(dock.active!.needsCloseConfirm, isFalse);
    // Terminal digulir sampai dasar, dan pitanya di bawah terminal.
    final scroll = tester
        .widget<TerminalView>(find.byType(TerminalView))
        .scrollController!;
    expect(scroll.offset, scroll.position.maxScrollExtent);
    expect(
      tester.getBottomLeft(find.byType(TerminalView)).dy,
      lessThanOrEqualTo(tester.getTopLeft(ended).dy),
    );
    // Enter yang telanjur ditekan tidak membuka shell baru.
    await press(tester, LogicalKeyboardKey.enter);
    await pumpReal(tester, 10);
    expect(api.channels, hasLength(1));

    final before = item().session;
    await tester.tap(reopen);
    await tester.tap(reopen, warnIfMissed: false);
    await opened(tester, 2);
    expect(dock.items, hasLength(1));
    expect(identical(item().session, before), isFalse);
    expect(ended, findsNothing);
    expect(item().focusNode.hasFocus, isTrue);
    await pumpReal(tester, 10);
    expect(api.channels, hasLength(2));
    await finish(tester);
  });

  testWidgets('"Buka lagi" di Produksi bertanya lagi; batal mempertahankan '
      'keluaran lama', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    final ch = await openShell(tester);
    ch.out('hasil lama');
    await setLevel(tester, ProtectionLevel.production);
    ch.exit(0);
    await pumpUntil(tester, () => ended.evaluate().isNotEmpty);
    await tester.tap(reopen);
    await pumpUntil(tester, () => confirm.evaluate().isNotEmpty);
    await settle(tester);
    await tester.tap(find.text('Batal'));
    await pumpReal(tester, 15);
    expect(api.channels, hasLength(1));
    expect(item().terminal.buffer.getText(), contains('hasil lama'));
    await tester.tap(reopen);
    await pumpUntil(tester, () => confirm.evaluate().isNotEmpty);
    await settle(tester);
    await tester.tap(confirm);
    await opened(tester, 2);
    await finish(tester);
  });

  testWidgets('"Buka lagi" untuk pod yang sudah diganti: dijelaskan, tidak '
      'dibuka', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    final ch = await openShell(tester);
    ch.exit(0);
    put(_pod('web-1-a', uid: 'uid-baru'));
    await pumpUntil(tester, () => ended.evaluate().isNotEmpty);
    await tester.tap(reopen);
    await pumpUntil(tester, () => shows('sudah diganti'));
    expect(api.channels, hasLength(1));
    await finish(tester);
  });

  testWidgets('tanpa shell: dijelaskan, tanpa "Buka lagi"; yang ditawarkan '
      'container debug (tahap 3)', (
    tester,
  ) async {
    await startApi(tester);
    api.onChannel = (c) {
      c.send(
        3,
        utf8.encode(
          jsonEncode({
            'status': 'Failure',
            'reason': 'InternalError',
            'message':
                'exec: "/bin/sh": stat /bin/sh: no such file or directory',
          }),
        ),
      );
      unawaited(c.close());
    };
    await pumpTab(tester, width: 800, height: 520);
    await detail(tester);
    await tester.tap(button);
    await pumpUntil(tester, () => ended.evaluate().isNotEmpty);
    expect(shows('tidak punya shell'), isTrue);
    expect(reopen, findsNothing);
    expect(find.byKey(const Key('kube.shell.debug')), findsOneWidget);
    expect(shows('Jalankan container debug'), isTrue);
    expect(tester.takeException(), isNull);
    await finish(tester);
  });

  // --- Menutup ---------------------------------------------------------------

  testWidgets('menutup shell yang hidup: konfirmasi jujur menyarankan exit; '
      'batal mempertahankan; ya menutup seketika tanpa mengirim apa pun', (
    tester,
  ) async {
    await startApi(tester);
    await pumpTab(tester);
    final ch = await openShell(tester);
    await tester.tap(find.byTooltip('Tutup Shell web-1-a · app'));
    await tester.tap(
      find.byTooltip('Tutup Shell web-1-a · app'),
      warnIfMissed: false,
    );
    await settle(tester);
    expect(dialog, findsOneWidget);
    expect(shows('exit'), isTrue);
    expect(shows('tetap berjalan di container'), isTrue);
    await press(tester, LogicalKeyboardKey.enter); // Batal yang terfokus
    await settle(tester);
    expect(dock.items, hasLength(1));
    expect(item().focusNode.hasFocus, isTrue);

    ch.pauseReading();
    await tester.tap(find.byTooltip('Tutup Shell web-1-a · app'));
    await settle(tester);
    await tester.tap(endConfirm);
    await tester.pump();
    expect(dock.items, isEmpty);
    ch.resumeReading();
    await pumpUntil(tester, () => ch.closed);
    expect(ch.input, '');
    await finish(tester);
  });

  testWidgets('⌘V menempel ke shell', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (c) async =>
          c.method == 'Clipboard.getData' ? {'text': 'echo tempel'} : null,
    );
    final ch = await openShell(tester);
    await pressChord(tester, LogicalKeyboardKey.keyV);
    await pumpUntil(tester, () => ch.input == 'echo tempel');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('shell yang sudah selesai ditutup tanpa pertanyaan', (
    tester,
  ) async {
    await startApi(tester);
    await pumpTab(tester);
    final ch = await openShell(tester);
    ch.exit(0);
    await pumpUntil(tester, () => ended.evaluate().isNotEmpty);
    await tester.tap(find.byTooltip('Tutup Shell web-1-a · app'));
    await tester.pump();
    expect(dialog, findsNothing);
    expect(dock.items, isEmpty);
    await finish(tester);
  });

  Future<void> tapTabClose(WidgetTester tester) async =>
      tester.tap(find.byIcon(Icons.close_rounded).first);
  for (final (how, close) in <(String, Future<void> Function(WidgetTester))>[
    ('tombol', tapTabClose),
    (
      'klik tengah',
      (t) => t.tap(find.text('lab').first, buttons: kTertiaryButton),
    ),
    ('⌘W', (t) => pressChord(t, LogicalKeyboardKey.keyW)),
    (
      'palet',
      (t) async {
        await pressChord(t, LogicalKeyboardKey.keyK);
        await settle(t);
        await t.enterText(find.byKey(const Key('palette.search')), 'tutup tab');
        await settle(t);
        await t.tap(find.text('Tutup tab ini'));
        await settle(t);
      },
    ),
  ]) {
    testWidgets('menutup tab cluster lewat $how: satu pertanyaan yang menyebut '
        'semua shell', (tester) async {
      await startApi(tester);
      await pumpTab(tester);
      await openShell(tester);
      await openShell(tester, name: 'web-1-b', n: 2);
      await close(tester);
      await settle(tester);
      expect(dialog, findsOneWidget);
      for (final t in ['Shell web-1-a · app', 'Shell web-1-b · app']) {
        expect(
          find.descendant(of: dialog, matching: find.textContaining(t)),
          findsOneWidget,
        );
      }
      expect(shows('exit'), isTrue);
      // Diminta lagi selagi pertanyaannya tampil: tidak ada pertanyaan kedua.
      unawaited(
        confirmCloseDockItem(tester.element(dialog), dock, dock.items.first),
      );
      await settle(tester);
      expect(dialog, findsOneWidget);
      await tester.tap(find.text('Batal'));
      await settle(tester);
      expect(dock.items, hasLength(2));
      await close(tester);
      await settle(tester);
      await tester.tap(endConfirm);
      await settle(tester);
      expect(dock.disposed, isTrue);
      expect(dialog, findsNothing);
      await pumpUntil(tester, () => api.channels.every((c) => c.closed));
      await finish(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  testWidgets('menutup tab cluster tanpa shell hidup: tanpa pertanyaan', (
    tester,
  ) async {
    await startApi(tester);
    await pumpTab(tester);
    final ch = await openShell(tester);
    ch.exit(0);
    await pumpUntil(tester, () => ended.evaluate().isNotEmpty);
    await tapTabClose(tester);
    await tester.pump();
    expect(dialog, findsNothing);
    expect(dock.disposed, isTrue);
    await finish(tester);
  });

  // --- Papan ketik -----------------------------------------------------------

  testWidgets('/, l, s, Esc, dan panah milik shell; ⌘J keluar dan kembali', (
    tester,
  ) async {
    await startApi(tester);
    await pumpTab(tester);
    final ch = await openShell(tester);
    for (final k in [
      LogicalKeyboardKey.escape,
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowDown,
    ]) {
      await tester.sendKeyEvent(k);
    }
    await pumpUntil(tester, () => ch.input == '\x1b\x1b[A\x1b[B');
    for (final k in [
      LogicalKeyboardKey.slash,
      LogicalKeyboardKey.keyL,
      LogicalKeyboardKey.keyS,
    ]) {
      await tester.sendKeyEvent(k);
    }
    tester.testTextInput.enterText('/ls');
    await pumpReal(tester);
    expect(item().focusNode.hasFocus, isTrue);
    expect(find.byKey(const Key('kube.detail')), findsOneWidget);
    expect(dock.items, hasLength(1));
    expect(api.channels, hasLength(1));

    final sent = ch.input;
    expect(shows('⌘J'), isTrue);
    await pressChord(tester, LogicalKeyboardKey.keyJ);
    await pumpReal(tester, 3);
    expect(dock.hasFocus, isFalse);
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'kube-table',
    );
    await pressChord(tester, LogicalKeyboardKey.keyJ);
    await pumpReal(tester, 3);
    expect(item().focusNode.hasFocus, isTrue);

    // Dock penuh: ukurannya dikembalikan, lalu tabel terfokus.
    dock.maximized = true;
    await tester.pump();
    await pressChord(tester, LogicalKeyboardKey.keyJ);
    await pumpReal(tester, 3);
    expect(dock.maximized, isFalse);
    expect(dock.hasFocus, isFalse);
    // Petunjuknya juga bisa diklik.
    await tester.tap(find.byType(TerminalView));
    await pumpReal(tester, 3);
    expect(item().focusNode.hasFocus, isTrue);
    await tester.tap(find.byKey(const Key('kube.dock.leave')));
    await pumpReal(tester, 3);
    expect(dock.hasFocus, isFalse);
    expect(ch.input, sent, reason: '⌘J tidak sampai ke shell');
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final (what, key, type) in [
    ('shell', 'kube.detail.shell', ShellDockItem),
    ('log', 'kube.detail.log', LogDockItem),
  ]) {
    testWidgets('$what yang baru jadi selagi pengguna mengetik di terminal '
        'lain: ditambahkan saja', (tester) async {
      await startApi(tester);
      await pumpTab(tester);
      // Bukan lewat detail, supaya izin log belum pernah ditanyakan.
      final context = tester.element(find.byKey(const Key('kube.table')));
      unawaited(tab.shells.open(context, _pod('web-1-a')));
      final ch = await opened(tester);
      final first = dock.active!;
      api.latency = const Duration(milliseconds: 150);
      await tester.tap(cell('web-1-b'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(Key(key)));
      await tester.pump();
      await tester.tap(find.byType(TerminalView));
      await tester.pump();
      expect(first.focusNode.hasFocus, isTrue);
      item().terminal.textInput('rm -rf ');
      await pumpUntil(
        tester,
        () => dock.items.length == 2,
        reason: '$what kedua',
      );
      await pumpReal(tester, 6);
      api.latency = Duration.zero;
      expect(dock.items.last.runtimeType, type);
      expect(dock.active, first);
      expect(first.focusNode.hasFocus, isTrue);
      expect(shows('Siap di dock: ${dock.items.last.title}'), isTrue);
      item().terminal.textInput('x\r');
      await pumpUntil(tester, () => ch.input == 'rm -rf x\r');

      // Dipilih sendiri: fokusnya pindah seperti biasa.
      dock.active = dock.items.last;
      await pumpReal(tester, 4);
      expect(dock.items.last.focusNode.hasFocus, isTrue);
      await finish(tester);
    });
  }

  testWidgets('shell pertama jadi selagi pengguna mengetik di kolom saring: '
      'tampil tanpa merebut fokus', (tester) async {
    await startApi(tester);
    await pumpTab(tester);
    await detail(tester);
    api.latency = const Duration(milliseconds: 60);
    await tester.tap(button);
    await tester.pump();
    await press(tester, LogicalKeyboardKey.slash);
    final typing = FocusManager.instance.primaryFocus;
    expect(typing?.context?.findAncestorWidgetOfExactType<EditableText>(),
        isNotNull);
    final ch = await opened(tester);
    api.latency = Duration.zero;
    expect(FocusManager.instance.primaryFocus, typing);
    expect(item().focusNode.hasFocus, isFalse);
    expect(ch.input, isEmpty);
    await tester.tap(find.byType(TerminalView));
    await pumpReal(tester, 3);
    expect(item().focusNode.hasFocus, isTrue);
    await finish(tester);
  });

  testWidgets('shell terbuka selagi tab lain tampil: fokus tidak direbut', (
    tester,
  ) async {
    await startApi(tester);
    await pumpTab(
      tester,
      more: [InitialWorkspaceTab(TerminalTab(DemoLocalSession()))],
    );
    await detail(tester);
    api.latency = const Duration(milliseconds: 60);
    await tester.tap(button);
    await tester.pump();
    await pressChord(tester, LogicalKeyboardKey.digit2);
    await tester.pump();
    await opened(tester);
    api.latency = Duration.zero;
    expect(item().focusNode.hasPrimaryFocus, isFalse);
    expect(focusedTerminal(tester), isNot(item().terminal));
    expect(focusedTerminal(tester), isNotNull);
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('jendela terkecil dan dock setinggi minimum: tidak ada yang '
      'meluber di keadaan mana pun', (tester) async {
    await startApi(tester);
    await pumpTab(
      tester,
      width: 800,
      height: 520,
      prefs: level('production'),
    );
    await detail(tester);
    await tester.tap(button);
    await pumpUntil(tester, () => confirm.evaluate().isNotEmpty);
    await settle(tester);
    expect(tester.takeException(), isNull);
    await tester.tap(confirm);
    final ch = await opened(tester);
    dock.height = 1;
    await tester.pump();
    await setReadOnly(tester, true);
    expect(locked, findsOneWidget);
    expect(tester.takeException(), isNull);
    ch.destroy();
    await pumpUntil(tester, () => ended.evaluate().isNotEmpty);
    await tester.pump();
    expect(locked, findsNothing);
    expect(tester.takeException(), isNull);
    await finish(tester);
  });

  testWidgets('menyambung ulang cluster memutus shell: ditanya dulu', (
    tester,
  ) async {
    await startApi(tester);
    final ctx = fakeContext(api, name: 'lab', namespace: 'default');
    await pumpWorkspace(
      tester,
      overrides: [
        kubeconfigLoaderProvider.overrideWithValue(
          (_) async => KubeconfigLoad(contexts: [ctx]),
        ),
        kubeEnvironmentProvider.overrideWithValue(() async => const {}),
      ],
    );
    tester.widget<HostsHome>(find.byType(HostsHome)).onOpenCluster!(ctx);
    await pumpUntil(
      tester,
      () => cell('web-1-a').evaluate().isNotEmpty && api.activeWatches > 0,
    );
    dock = tester.widget<ClusterView>(find.byType(ClusterView)).dock!;
    final ch = await openShell(tester);
    final again = find.byKey(const Key('kube.reconnect'));
    await tester.tap(again);
    await pumpUntil(tester, () => dialog.evaluate().isNotEmpty);
    await settle(tester);
    expect(shows('Shell web-1-a · app'), isTrue);
    await tester.tap(find.text('Batal'));
    await pumpReal(tester, 15);
    expect(ch.closed, isFalse);
    expect(item().session.connected.value, isTrue);
    await tester.tap(again);
    await pumpUntil(tester, () => endConfirm.evaluate().isNotEmpty);
    await settle(tester);
    await tester.tap(endConfirm);
    await pumpUntil(tester, () => ch.closed);
    await pumpUntil(tester, () => ended.evaluate().isNotEmpty);
    await finish(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}
