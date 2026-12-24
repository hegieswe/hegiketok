// Cadangan lewat kubectl di dock: label, pesan tanpa kubectl, dan penutupan
// bersama tab atau app. kubectl-nya palsu; lihat support/fake_kubectl.dart.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show AppExitResponse;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/kube/exec_view.dart';
import 'package:nexus_term/src/features/kube/forward_view.dart';
import 'package:nexus_term/src/features/kube/kubectl_terminal.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kubectl_fallback.dart';
import 'package:nexus_term/src/kube/port_forwarder.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import '../support/app_harness.dart';
import '../support/fake_kube_api.dart';
import '../support/fake_kubectl.dart';
import '../support/fake_kubectl_terminal.dart';
import '../support/kube_view_fixtures.dart';

const _base = '/api/v1/namespaces/default/pods/web-1-a';

Map<String, dynamic> _pod([String uid = 'uid-1']) => {
  'metadata': {'name': 'web-1-a', 'namespace': 'default', 'uid': uid},
  'spec': {
    'containers': [
      {
        'name': 'app',
        'image': 'contoh/app:1',
        'ports': [
          {'name': 'http', 'containerPort': 8080},
        ],
      },
    ],
  },
  'status': {
    'phase': 'Running',
    'containerStatuses': [
      {
        'name': 'app',
        'ready': true,
        'restartCount': 0,
        'state': {'running': <String, dynamic>{}},
      },
    ],
  },
};

class _StayOpen with WidgetsBindingObserver {
  @override
  Future<AppExitResponse> didRequestAppExit() async => AppExitResponse.cancel;
}

void main() {
  late KubectlLab lab;
  late FakeKubeApi api;
  late ClusterTab tab;
  final sockets = <Socket>[];
  final tag = find.byKey(const Key('kube.viaKubectl'));

  setUpAll(useRealHttpForFakeApi);
  setUp(() => lab = KubectlLab()..installFake());
  // Tes yang gagal tidak sampai ke [finish].
  tearDown(() {
    if (!lab.root.existsSync()) return;
    lab.killFakes();
    lab.delete();
  });

  Future<void> start(
    WidgetTester tester, {
    String protection = 'careful',
    String theme = 'dark',
    double width = 1280,
    double height = 800,
    bool websocket = false,
    Future<List<ClusterTab>> Function()? more,
  }) async {
    var others = const <ClusterTab>[];
    await tester.runAsync(() async {
      api = await FakeKubeApi.start();
      api.emit(FakeKubeApi.pods, _pod());
      if (!websocket) {
        api
          ..override('$_base/exec', '', status: 426)
          ..override('$_base/portforward', '', status: 426);
      }
      tab = ClusterTab(await lab.sessionFor(api, namespace: 'default'));
      others = await more?.call() ?? const [];
    });
    await pumpWorkspace(
      tester,
      settle: false,
      theme: theme,
      width: width,
      height: height,
      overrides: [kubectlHostProvider.overrideWithValue(lab.fakeHost)],
      initialPrefs: {
        'kube.cluster.${Uri.encodeComponent(tab.session.context.key)}':
            '{"protection":"$protection"}',
      },
      tabs: [
        InitialWorkspaceTab(tab),
        for (final t in others) InitialWorkspaceTab(t),
      ],
    );
    await pumpUntil(
      tester,
      () => find.text('web-1-a').evaluate().isNotEmpty && api.activeWatches > 0,
      reason: 'baris pod',
    );
    await tester.tap(find.text('web-1-a'));
    await pumpReal(tester, 6);
  }

  Future<void> finish(WidgetTester tester) async {
    for (final s in sockets) {
      s.destroy();
    }
    sockets.clear();
    await tester.pumpWidget(const SizedBox());
    await pumpUntil(
      tester,
      () =>
          api.openConnections == 0 &&
          !KubectlFallback.anyLive(tab.session) &&
          tab.session.disposed,
      reason: 'semua tertutup',
    );
    await tester.runAsync(() async {
      await lab.expectClean();
      await api.close();
    });
    await tester.pump(const Duration(seconds: 40));
    lab.dispose();
  }

  ShellDockItem shell() => tab.dock.active! as ShellDockItem;

  Future<void> openShell(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('kube.detail.shell')));
    await pumpUntil(
      tester,
      () => tab.dock.active is ShellDockItem,
      reason: 'shell di dock',
    );
  }

  Future<void> shellReady(WidgetTester tester) => pumpUntil(
    tester,
    () =>
        shell().phase == ShellPhase.open &&
        shell().terminal.buffer.getText().contains(r'siap$'),
    reason: 'shell terbuka (${shell().end?.reason})',
  );

  Future<KubeForward> openForward(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('kube.detail.forward')));
    final submit = find.byKey(const Key('kube.forward.submit'));
    await pumpUntil(tester, () => submit.evaluate().isNotEmpty);
    await pumpReal(tester, 15);
    await tester.tap(submit);
    await pumpUntil(
      tester,
      () =>
          tab.dock.active is ForwardDockItem &&
          tab.forwards.forwards.isNotEmpty,
      reason: 'forward di daftar',
    );
    await pumpReal(tester, 15);
    return tab.forwards.forwards.single;
  }

  /// Kirim "halo" dan tunggu balasannya, atau galat.
  Future<String> use(WidgetTester tester, KubeForward f) async {
    final got = BytesBuilder();
    var ended = false;
    await tester.runAsync(() async {
      final s = await Socket.connect('127.0.0.1', f.localPort);
      sockets.add(s);
      s.done.ignore();
      s
        ..listen(got.add, onDone: () => ended = true, onError: (_) {})
        ..write('halo');
    });
    await pumpUntil(
      tester,
      () => ended || utf8.decode(got.toBytes()).endsWith('|halo'),
      reason: 'balasan (${f.lastError})',
    );
    await pumpReal(tester, 5);
    return utf8.decode(got.toBytes());
  }

  testWidgets('shell: label saat menyambung, terbuka, dan berakhir', (
    tester,
  ) async {
    await start(tester);
    lab.hold();
    await openShell(tester);
    await pumpUntil(tester, () => lab.calls.isNotEmpty, reason: 'kubectl');
    await tester.pump();
    expect(shell().phase, ShellPhase.connecting);
    expect(tag, findsOneWidget);
    expect(find.textContaining('lewat kubectl…'), findsOneWidget);
    lab.release();
    await shellReady(tester);
    await tester.pump();
    expect(
      find.descendant(of: tag, matching: find.text('lewat kubectl')),
      findsOneWidget,
    );
    shell().session.writeInput('exit 3\n');
    await pumpUntil(tester, () => shell().phase == ShellPhase.ended);
    await tester.pump();
    expect(find.textContaining('kode keluar 3'), findsOneWidget);
    expect(tag, findsOneWidget);
    // Buka lagi: izin baru, WebSocket dicoba lebih dulu lagi.
    final before = api.requestCount('$_base/exec');
    await tester.tap(find.byKey(const Key('kube.shell.reopen')));
    await pumpUntil(tester, () => shell().phase != ShellPhase.ended);
    await shellReady(tester);
    expect(api.requestCount('$_base/exec'), before + 1);
    expect(lab.calls.length, 2);
    await finish(tester);
  });

  testWidgets('WebSocket dilayani: tanpa label dan tanpa kubectl', (
    tester,
  ) async {
    await start(tester, websocket: true);
    api.onChannel = (c) => c.send(1, utf8.encode(r'siap$ '));
    await openShell(tester);
    await shellReady(tester);
    expect(tag, findsNothing);
    expect(lab.calls, isEmpty);
    await finish(tester);
  });

  testWidgets('tanpa kubectl: sebabnya tampil di shell dan port-forward', (
    tester,
  ) async {
    lab.kubectl.deleteSync();
    await start(tester);
    await openShell(tester);
    await pumpUntil(tester, () => shell().phase == ShellPhase.ended);
    await tester.pump();
    expect(find.textContaining('Pasang kubectl'), findsOneWidget);
    final f = await openForward(tester);
    expect(await use(tester, f), isEmpty);
    expect(find.textContaining('Pasang kubectl'), findsOneWidget);
    expect(tag, findsNothing);
    await finish(tester);
  });

  testWidgets('port-forward: label di barisnya setelah dipakai', (
    tester,
  ) async {
    await start(tester);
    final f = await openForward(tester);
    expect(tag, findsNothing, reason: 'belum diketahui');
    expect(await use(tester, f), 'uid-1|halo');
    expect(tag, findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(Key('kube.forward.row.${f.localPort}')),
        matching: tag,
      ),
      findsOneWidget,
    );
    await finish(tester);
  });

  for (final theme in ['dark', 'light']) {
    for (final width in [1280.0, 800.0]) {
      testWidgets('label terbaca: $theme, lebar $width, Produksi', (
        tester,
      ) async {
        await start(
          tester,
          protection: 'production',
          theme: theme,
          width: width,
          height: width == 800 ? 520 : 800,
        );
        await tester.tap(find.byKey(const Key('kube.detail.shell')));
        final ok = find.byKey(const Key('kube.access.confirm'));
        await pumpUntil(tester, () => ok.evaluate().isNotEmpty);
        await pumpReal(tester, 15);
        await tester.tap(ok);
        await pumpUntil(tester, () => tab.dock.active is ShellDockItem);
        await shellReady(tester);
        await pumpReal(tester, 5);
        final text = find.descendant(
          of: tag,
          matching: find.text('lewat kubectl'),
        );
        final box = tester.getRect(text);
        expect(box.left, greaterThanOrEqualTo(0));
        expect(box.right, lessThanOrEqualTo(width));
        expect(box.width, greaterThan(50), reason: 'tidak terpotong');
        expect(ok, findsNothing, reason: 'satu konfirmasi saja');
        final fg = tester.widget<Text>(text).style!.color!;
        final ground = Color.alphaBlend(
          AppTheme.danger.withValues(alpha: 0.14),
          AppTheme.surface,
        );
        final (a, b) = (fg.computeLuminance(), ground.computeLuminance());
        final ratio =
            (a > b ? a + 0.05 : b + 0.05) / (a > b ? b + 0.05 : a + 0.05);
        expect(ratio, greaterThan(4.5));
        await finish(tester);
      });
    }
  }

  testWidgets('tab ditutup: kubectl berhenti sebelum sesinya dibuang', (
    tester,
  ) async {
    lab.mode = 'stubborn child';
    await start(tester);
    await openShell(tester);
    await shellReady(tester);
    final f = await openForward(tester);
    await use(tester, f);
    expect(lab.calls.where((c) => c.alive).length, 2);
    var disposedWhileLive = false;
    tab.session.addListener(() {
      if (tab.session.disposed && lab.calls.any((c) => c.alive)) {
        disposedWhileLive = true;
      }
    });
    await tester.pumpWidget(const SizedBox());
    expect(tab.session.disposed, isFalse);
    await finish(tester);
    expect(disposedWhileLive, isFalse);
  });

  testWidgets('app ditutup: kubectl dan berkasnya hilang lebih dulu', (
    tester,
  ) async {
    await start(tester);
    await openShell(tester);
    await shellReady(tester);
    await use(tester, await openForward(tester));
    (AppExitResponse, int, int)? answer;
    unawaited(
      tester.binding.handleRequestAppExit().then(
        (r) => answer = (
          r,
          lab.calls.where((c) => c.alive).length,
          lab.leftovers.length,
        ),
      ),
    );
    await pumpUntil(tester, () => answer != null, reason: 'boleh berhenti');
    expect(answer, (AppExitResponse.exit, 0, 0));
    await finish(tester);
  });

  testWidgets('app batal ditutup: forward berhenti dengan alasan, dan yang '
      'dibuka lagi berfungsi', (tester) async {
    await start(tester);
    await openShell(tester);
    await shellReady(tester);
    final f = await openForward(tester);
    await use(tester, f);
    final stay = _StayOpen();
    tester.binding.addObserver(stay);
    addTearDown(() => tester.binding.removeObserver(stay));
    AppExitResponse? answer;
    unawaited(tester.binding.handleRequestAppExit().then((r) => answer = r));
    await pumpUntil(tester, () => answer != null, reason: 'jawaban');
    expect(answer, AppExitResponse.cancel);
    expect(f.state, ForwardState.stopped);
    expect(f.stopReason, contains('App sedang ditutup'));
    expect(lab.calls.where((c) => c.alive), isEmpty);
    await tester.tap(find.byKey(const Key('kube.detail.shell')));
    await pumpUntil(
      tester,
      () => lab.calls.where((c) => c.alive).length == 1,
      reason: 'shell baru',
    );
    await shellReady(tester);
    await finish(tester);
  });

  testWidgets('app ditutup dengan dua tab dan klien yang terus menyambung', (
    tester,
  ) async {
    lab.mode = 'stubborn';
    late ClusterTab second;
    await start(
      tester,
      more: () async {
        lab.writeConfig({
          'lab': api.url,
          'kedua': api.url,
        }, namespace: 'default');
        second = ClusterTab(await lab.session('kedua'));
        return [second];
      },
    );
    await openShell(tester);
    await shellReady(tester);
    final first = await openForward(tester);
    await use(tester, first);
    await tester.tap(find.text('kedua').first);
    await pumpReal(tester, 10);
    await pumpUntil(
      tester,
      () =>
          second.session.connected &&
          find.text('web-1-a').evaluate().isNotEmpty,
      reason: 'tab kedua',
    );
    final KubeForward other = (await tester.runAsync(() async {
      final t = await second.forwards.resolve(
        FakeKubeApi.pods,
        _pod(),
        const ForwardPort(8080),
      );
      final grant = await second.access.request(
        KubeAction.portForward,
        target: t.grantTarget,
        confirm: (_) async => const Clicked(),
      );
      return second.forwards.open(t, grant: grant!);
    }))!;
    await use(tester, other);
    final running = lab.calls.length;
    expect(running, 3);
    var dialing = true;
    final dialed = <Socket>[];
    // Di luar waktu buatan tes: klien sungguhan tidak menunggu bingkai.
    final client = Zone.root.run(
      () => Future<void>(() async {
        while (dialing) {
          for (final f in [first, other]) {
            try {
              final s = await Socket.connect('127.0.0.1', f.localPort);
              dialed.add(s);
              s.done.ignore();
              s.listen((_) {}, onError: (_) {});
            } on SocketException {
              // Pendengarnya sudah ditutup.
            }
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }),
    );
    int? alive;
    unawaited(
      tester.binding.handleRequestAppExit().then(
        (_) => alive = lab.calls.where((c) => c.alive).length,
      ),
    );
    await pumpUntil(tester, () => alive != null, reason: 'boleh berhenti');
    dialing = false;
    await tester.runAsync(() => client);
    sockets.addAll(dialed);
    expect(alive, 0);
    expect([first.state, other.state], everyElement(ForwardState.stopped));
    await pumpReal(tester, 20);
    expect(lab.calls.length, running);
    expect(lab.leftovers, isEmpty);
    await finish(tester);
  });

  testWidgets('menjadi Produksi selagi kubectl menyambung: dibatalkan', (
    tester,
  ) async {
    await start(tester);
    lab.hold();
    await openShell(tester);
    await pumpUntil(tester, () => lab.calls.isNotEmpty, reason: 'kubectl');
    final settings = ProviderScope.containerOf(
      tester.element(find.byType(WorkspaceScreen)),
    ).read(clusterSettingsProvider.notifier);
    await tester.runAsync(
      () => settings.save(
        settings
            .forContext(tab.session.context)
            .copyWith(protection: ProtectionLevel.production),
      ),
    );
    await pumpUntil(tester, () => shell().phase == ShellPhase.ended);
    expect(shell().end!.reason, contains('menjadi Produksi'));
    await pumpUntil(
      tester,
      () => !KubectlFallback.anyLive(tab.session),
      reason: 'kubectl berhenti',
    );
    await finish(tester);
  });
}
