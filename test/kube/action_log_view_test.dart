// Tampilan catatan aksi di Pengaturan: terbaru dulu, saring per cluster dan
// hasil, aksi tanpa hasil tampil "tidak diketahui (app berhenti?)".
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/action_log_view.dart';
import 'package:nexus_term/src/kube/action_log.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import '../support/app_harness.dart';
import '../support/temp_dir.dart';

ActionRecord r(
  String id,
  String name, {
  String ctx = 'dev',
  String file = '/Users/demo/.kube/config',
  ActionOutcome outcome = ActionOutcome.succeeded,
  bool dryRun = false,
  String verb = 'delete',
  String? detail,
  int minute = 0,
}) => ActionRecord(
  id: id,
  time: DateTime(2026, 12, 24, 10, minute),
  contextName: ctx,
  contextFile: file,
  server: 'https://10.0.0.1:6443',
  namespace: 'default',
  kind: 'Pod',
  name: name,
  verb: verb,
  dryRun: dryRun,
  outcome: outcome,
  detail: detail,
);

/// Terbaru dulu, seperti yang dipancarkan [ActionLog.watch].
final sample = [
  r('5', 'web-5', ctx: 'prod', outcome: ActionOutcome.started, minute: 5),
  r(
    '4',
    'web-4',
    ctx: 'prod',
    outcome: ActionOutcome.failed,
    detail: 'ditolak webhook',
    minute: 4,
  ),
  r('3', 'web-3', outcome: ActionOutcome.uncertain, minute: 3),
  r('2', 'web-2', outcome: ActionOutcome.cancelled, dryRun: true, minute: 2),
  r('1', 'web-1', minute: 1),
];

Future<void> pumpList(
  WidgetTester tester,
  List<ActionRecord> records, {
  bool Function(String id)? isRunning,
}) async {
  tester.view
    ..physicalSize = const ui.Size(900, 700)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.dark,
      home: Scaffold(
        body: ActionLogList(records: records, isRunning: isRunning),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

List<String> shownNames(WidgetTester tester) {
  final texts = tester
      .widgetList<Text>(find.byType(Text))
      .map((t) => t.data ?? t.textSpan?.toPlainText() ?? '')
      .toList();
  return [
    for (final t in texts)
      for (final n in ['web-1', 'web-2', 'web-3', 'web-4', 'web-5'])
        if (t.contains('Pod/$n')) n,
  ];
}

void main() {
  testWidgets('terbaru dulu; hasil tiap aksi berbahasa Indonesia', (
    tester,
  ) async {
    await pumpList(tester, sample);
    expect(shownNames(tester), ['web-5', 'web-4', 'web-3', 'web-2', 'web-1']);
    expect(find.text('tidak diketahui (app berhenti?)'), findsOneWidget);
    expect(find.text('gagal'), findsOneWidget);
    expect(find.text('tidak pasti'), findsOneWidget);
    expect(find.text('dibatalkan'), findsOneWidget);
    expect(find.text('berhasil'), findsOneWidget);
    expect(find.text('dry-run'), findsOneWidget);
    expect(find.textContaining('ditolak webhook'), findsOneWidget);
  });

  testWidgets('aksi yang masih berjalan di app ini tidak disebut berhenti', (
    tester,
  ) async {
    await pumpList(tester, sample, isRunning: (id) => id == '5');
    expect(find.text('sedang berjalan'), findsOneWidget);
    expect(find.text('tidak diketahui (app berhenti?)'), findsNothing);
  });

  testWidgets('saring per hasil', (tester) async {
    await pumpList(tester, sample);
    await tester.tap(find.byKey(const Key('actionLog.outcome.failed')));
    await tester.pumpAndSettle();
    expect(shownNames(tester), ['web-4']);
    await tester.tap(find.byKey(const Key('actionLog.outcome.unknown')));
    await tester.pumpAndSettle();
    expect(shownNames(tester), ['web-5']);
    await tester.tap(find.byKey(const Key('actionLog.outcome.all')));
    await tester.pumpAndSettle();
    expect(shownNames(tester), hasLength(5));
  });

  testWidgets('saring per cluster, digabung dengan saringan hasil', (
    tester,
  ) async {
    await pumpList(tester, [
      ...sample,
      // Nama konteks sama di berkas lain: cluster berbeda.
      r('0', 'web-0', ctx: 'dev', file: '/Users/demo/kube/lain.yaml'),
    ]);
    await tester.tap(find.byKey(const Key('actionLog.cluster')));
    await tester.pumpAndSettle();
    // Dua "dev" dibedakan dengan nama berkasnya.
    expect(find.text('dev · config'), findsOneWidget);
    expect(find.text('dev · lain.yaml'), findsOneWidget);
    await tester.tap(find.text('prod').last);
    await tester.pumpAndSettle();
    expect(shownNames(tester), ['web-5', 'web-4']);
    await tester.tap(find.byKey(const Key('actionLog.outcome.succeeded')));
    await tester.pumpAndSettle();
    expect(shownNames(tester), isEmpty);
    expect(find.textContaining('Tidak ada aksi yang cocok'), findsOneWidget);

    await tester.tap(find.byKey(const Key('actionLog.cluster')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Semua cluster').last);
    await tester.pumpAndSettle();
    expect(shownNames(tester), ['web-1']);
  });

  testWidgets('catatan kosong', (tester) async {
    await pumpList(tester, const []);
    expect(find.textContaining('Belum ada aksi'), findsOneWidget);
  });

  testWidgets('Pengaturan → Catatan aksi membuka daftar dari berkas', (
    tester,
  ) async {
    late Directory dir;
    late ActionLog log;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('hegi-actionlog-ui-');
      log = ActionLog('${dir.path}/kube-actions.jsonl');
      final id = await log.begin(r('', 'api-0'));
      await log.finish(id, ActionOutcome.succeeded);
      await log.begin(r('', 'api-1', verb: 'scale'));
    });
    addTearDown(() => deleteTemp(dir, quiet: true));

    await pumpWorkspace(
      tester,
      height: 900,
      overrides: [actionLogProvider.overrideWith((ref) async => log)],
    );
    await pressChord(tester, LogicalKeyboardKey.comma);
    await tester.pumpAndSettle();
    final entry = find.byKey(const Key('settings.actionLog'));
    await tester.scrollUntilVisible(
      entry,
      200,
      scrollable: find
          .descendant(
            of: find.byType(Drawer),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.tap(entry);
    // Berkas dibaca dengan I/O sungguhan.
    for (var i = 0; i < 100 && find.text('berhasil').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.text('Catatan aksi Kubernetes'), findsOneWidget);
    expect(find.textContaining('Pod/api-1'), findsOneWidget);
    expect(find.textContaining('Pod/api-0'), findsOneWidget);
    expect(find.text('berhasil'), findsOneWidget);
    expect(find.text('sedang berjalan'), findsOneWidget);
  });

  testWidgets('berkas catatan tidak terbaca → pesan, bukan memuat terus', (
    tester,
  ) async {
    late Directory dir;
    late ActionLog log;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('hegi-actionlog-ui-');
      log = ActionLog('${dir.path}/kube-actions.jsonl');
      await log.begin(r('', 'api-0'));
      Process.runSync('/bin/chmod', ['000', log.path]);
    });
    addTearDown(() {
      Process.runSync('/bin/chmod', ['-R', 'u+rwx', dir.path]);
      deleteTemp(dir, quiet: true);
    });

    await pumpWorkspace(
      tester,
      height: 900,
      overrides: [actionLogProvider.overrideWith((ref) async => log)],
    );
    await pressChord(tester, LogicalKeyboardKey.comma);
    await tester.pumpAndSettle();
    final entry = find.byKey(const Key('settings.actionLog'));
    await tester.scrollUntilVisible(
      entry,
      200,
      scrollable: find
          .descendant(
            of: find.byType(Drawer),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.tap(entry);
    for (
      var i = 0;
      i < 100 && find.textContaining('tidak terbaca').evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.textContaining('Catatan aksi tidak terbaca'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('catatan tidak bisa dibuka → pesan, bukan layar rusak', (
    tester,
  ) async {
    await pumpWorkspace(
      tester,
      height: 900,
      overrides: [
        actionLogProvider.overrideWith(
          (ref) async => throw const ActionLogUnavailable(
            'Catatan aksi tidak bisa dibuka di /x.',
          ),
        ),
      ],
    );
    await pressChord(tester, LogicalKeyboardKey.comma);
    await tester.pumpAndSettle();
    final entry = find.byKey(const Key('settings.actionLog'));
    await tester.scrollUntilVisible(
      entry,
      200,
      scrollable: find
          .descendant(
            of: find.byType(Drawer),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.textContaining('tidak bisa dibuka di /x'), findsOneWidget);
  });
}
