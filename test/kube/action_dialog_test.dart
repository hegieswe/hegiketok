// Dialog konfirmasi bertingkat untuk aksi pengubah: Hati-hati satu klik,
// destruktif konfirmasi tegas (tombol merah bernama aksinya, Enter tidak
// mengonfirmasi), Produksi ketik nama persis. Dialog selalu menyebut
// cluster, namespace, jenis, dan nama; hasil dry-run dan peringatannya tampil
// sebelum perubahan nyata.
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/action_dialog.dart';
import 'package:nexus_term/src/features/kube/kube_action_button.dart';
import 'package:nexus_term/src/kube/action_log.dart';
import 'package:nexus_term/src/kube/action_runner.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';
import '../support/temp_dir.dart';

const _pods = FakeKubeApi.pods;
const _jobs = KubeResourceType(
  group: 'batch',
  version: 'v1',
  kind: 'Job',
  plural: 'jobs',
  namespaced: true,
);

KubeActionSpec _spec({
  KubeAction action = KubeAction.destructive,
  String name = 'api-0',
  String? namespace = 'shop',
}) => KubeActionSpec(
  action: action,
  verb: 'delete',
  type: _pods,
  namespace: namespace,
  name: name,
  title: 'Hapus pod $name',
  summary: 'Pod $name dihapus; controller-nya membuat pod pengganti.',
  details: const ['Koneksi yang sedang berjalan ke pod ini terputus.'],
  build: () => MutationRequest.delete(
    _pods,
    namespace: 'shop',
    name: name,
    uid: 'uid-1',
  ),
);

Future<void> _host(WidgetTester tester, {ThemeData? theme}) async {
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme ?? AppTheme.dark,
      home: const Scaffold(body: SizedBox.expand()),
    ),
  );
}

BuildContext _ctx(WidgetTester tester) => tester.element(find.byType(Scaffold));

/// Buka [confirmAction] tanpa menunggu; hasilnya di [out].
Future<Completer<Confirmation?>> _open(
  WidgetTester tester,
  AccessDecision d, {
  KubeActionSpec? spec,
  bool production = false,
  MutationResult? dryRun,
  String cluster = 'lab',
}) async {
  final out = Completer<Confirmation?>();
  unawaited(
    confirmAction(
      _ctx(tester),
      d,
      spec ?? _spec(),
      cluster: cluster,
      production: production,
      dryRun: dryRun,
    ).then(out.complete),
  );
  await tester.pumpAndSettle();
  return out;
}

FilledButton _confirmButton(WidgetTester tester) =>
    tester.widget<FilledButton>(find.byKey(const Key('kube.action.confirm')));

const _strict = NeedsClick(message: 'Yakin?', strict: true);
const _click = NeedsClick(message: 'Terapkan perubahan ini ke cluster?');

void main() {
  group('isi dialog', () {
    testWidgets('selalu menyebut cluster, namespace, jenis, nama, dan '
        'akibatnya', (tester) async {
      await _host(tester);
      await _open(tester, _click, spec: _spec(action: KubeAction.mutate));
      final dialog = find.byKey(const Key('kube.action.dialog'));
      expect(dialog, findsOneWidget);
      for (final t in [
        'lab',
        'shop',
        'Pod',
        'api-0',
        'Pod api-0 dihapus; controller-nya membuat pod pengganti.',
        'Koneksi yang sedang berjalan ke pod ini terputus.',
      ]) {
        expect(
          find.descendant(of: dialog, matching: find.textContaining(t)),
          findsWidgets,
          reason: t,
        );
      }
      expect(find.byKey(const Key('kube.action.production')), findsNothing);
    });

    testWidgets('cluster Produksi ditandai', (tester) async {
      await _host(tester);
      await _open(
        tester,
        const NeedsTypedName(expected: 'api-0'),
        production: true,
        cluster: 'acme-prod',
      );
      expect(find.byKey(const Key('kube.action.production')), findsOneWidget);
      expect(find.text('acme-prod'), findsOneWidget);
    });

    testWidgets('resource tingkat cluster: namespace disebut tidak ada', (
      tester,
    ) async {
      await _host(tester);
      await _open(tester, _click, spec: _spec(namespace: null));
      expect(find.textContaining('tingkat cluster'), findsOneWidget);
    });

    testWidgets('Denied → null tanpa dialog', (tester) async {
      await _host(tester);
      final out = await _open(tester, const Denied(reason: 'tidak boleh'));
      expect(find.byKey(const Key('kube.action.dialog')), findsNothing);
      expect(await out.future, isNull);
    });
  });

  group('Hati-hati', () {
    testWidgets('mutate: satu klik, tombolnya menyebut aksinya', (
      tester,
    ) async {
      await _host(tester);
      final out = await _open(
        tester,
        _click,
        spec: _spec(action: KubeAction.mutate),
      );
      expect(
        find.descendant(
          of: find.byKey(const Key('kube.action.confirm')),
          matching: find.text('Hapus pod api-0'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await tester.pumpAndSettle();
      expect(await out.future, isA<Clicked>());
    });

    testWidgets('destructive: tombol merah bernama aksinya', (tester) async {
      await _host(tester);
      await _open(tester, _strict);
      final b = _confirmButton(tester);
      expect(b.style!.backgroundColor!.resolve(const {}), AppTheme.danger);
      expect(
        find.descendant(
          of: find.byKey(const Key('kube.action.confirm')),
          matching: find.text('Hapus pod api-0'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('dihapus'), findsWidgets);
    });

    testWidgets('destructive: fokus awal di Batal; Enter, Enter numpad, '
        'Spasi, dan Enter yang ditahan tidak mengonfirmasi', (tester) async {
      await _host(tester);
      var out = await _open(tester, _strict);
      // Fokus awal di Batal, bukan di tombol merah.
      final focused = FocusManager.instance.primaryFocus?.context;
      expect(focused, isNotNull);
      expect(
        find
                .ancestor(
                  of: find.byElementPredicate((e) => e == focused),
                  matching: find.byKey(const Key('kube.action.cancel')),
                )
                .evaluate()
                .isNotEmpty ||
            focused!.widget.key == const Key('kube.action.cancel'),
        isTrue,
        reason: 'fokus awal harus di Batal',
      );
      for (final key in [
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.numpadEnter,
        LogicalKeyboardKey.space,
      ]) {
        await tester.sendKeyEvent(key);
        await tester.pumpAndSettle();
        // Batal yang berfokus boleh menutup dialog; mengonfirmasi tidak.
        if (out.isCompleted) {
          expect(await out.future, isNull, reason: '$key');
          out = await _open(tester, _strict);
        } else {
          expect(find.byKey(const Key('kube.action.dialog')), findsOneWidget);
        }
      }
      // Enter ditahan (berulang) tetap tidak mengonfirmasi.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      for (var i = 0; i < 5; i++) {
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      if (out.isCompleted) expect(await out.future, isNull);
    });

    testWidgets('destructive: Esc membatalkan', (tester) async {
      await _host(tester);
      final out = await _open(tester, _strict);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(out.isCompleted, isTrue);
      expect(await out.future, isNull);
    });

    testWidgets('Batal → null', (tester) async {
      await _host(tester);
      final out = await _open(tester, _strict);
      await tester.tap(find.byKey(const Key('kube.action.cancel')));
      await tester.pumpAndSettle();
      expect(await out.future, isNull);
    });
  });

  group('Produksi', () {
    const typed = NeedsTypedName(expected: 'api-0');

    testWidgets('kolom kosong, tombol aktif hanya bila sama persis', (
      tester,
    ) async {
      await _host(tester);
      final out = await _open(tester, typed, production: true);
      final field = find.byKey(const Key('kube.action.typedName'));
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      expect(_confirmButton(tester).onPressed, isNull);
      for (final wrong in ['api', 'Api-0', 'api-0 ', ' api-0', 'api-01']) {
        await tester.enterText(field, wrong);
        await tester.pump();
        expect(_confirmButton(tester).onPressed, isNull, reason: wrong);
      }
      await tester.enterText(field, 'api-0');
      await tester.pump();
      expect(_confirmButton(tester).onPressed, isNotNull);
      // Enter di kolom tidak mengonfirmasi.
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(out.isCompleted, isFalse);
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await tester.pumpAndSettle();
      final answer = await out.future;
      expect(answer, isA<TypedName>().having((t) => t.text, 'text', 'api-0'));
    });

    testWidgets('tempel diperbolehkan', (tester) async {
      await _host(tester);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => switch (call.method) {
          'Clipboard.getData' => {'text': 'api-0'},
          'Clipboard.hasStrings' => {'value': true},
          _ => null,
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await _open(tester, typed, production: true);
      final field = find.byKey(const Key('kube.action.typedName'));
      await tester.tap(field);
      await tester.pump();
      final editable = tester.state<EditableTextState>(
        find.descendant(of: field, matching: find.byType(EditableText)),
      );
      editable.pasteText(SelectionChangedCause.keyboard);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).controller!.text, 'api-0');
      expect(_confirmButton(tester).onPressed, isNotNull);
    });
  });

  group('hasil dry-run', () {
    testWidgets('menampilkan hasilnya dan peringatan server sebelum perubahan '
        'nyata', (tester) async {
      await _host(tester);
      final out = await _open(
        tester,
        _click,
        spec: _spec(action: KubeAction.mutate),
        dryRun: const MutationResult(
          object: {},
          warnings: ['spec.template: label lama sudah usang'],
          dryRun: true,
        ),
      );
      expect(find.byKey(const Key('kube.action.dryRunOk')), findsOneWidget);
      expect(
        find.text('spec.template: label lama sudah usang'),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await tester.pumpAndSettle();
      expect(await out.future, isA<Clicked>());
    });

    testWidgets('Produksi: tidak diketik ulang, tombol merah bernama aksinya', (
      tester,
    ) async {
      await _host(tester);
      final out = await _open(
        tester,
        const NeedsTypedName(expected: 'api-0'),
        production: true,
        dryRun: const MutationResult(object: {}, warnings: [], dryRun: true),
      );
      expect(find.byKey(const Key('kube.action.typedName')), findsNothing);
      expect(
        _confirmButton(tester).style!.backgroundColor!.resolve(const {}),
        AppTheme.danger,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      if (out.isCompleted) expect(await out.future, isNull);
    });
  });

  group('laporan hasil', () {
    testWidgets('dry-run ditolak: pesan utuh, sebab, peringatan, dan bahwa '
        'tidak ada yang berubah', (tester) async {
      await _host(tester);
      final f = KubeFailure(
        KubeFailureKind.other,
        'Perubahan ditolak kebijakan cluster: admission webhook "x" denied '
        'the request: replicas minimal 3',
        status: 403,
        causes: const [KubeCause(message: 'minimal 3', field: 'spec.replicas')],
        warnings: const ['peringatan dari webhook'],
      );
      unawaited(
        showActionResult(
          _ctx(tester),
          _spec(),
          ActionFailed(f, dryRun: true),
          cluster: 'lab',
          production: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('replicas minimal 3'), findsOneWidget);
      expect(find.textContaining('spec.replicas'), findsOneWidget);
      expect(find.text('peringatan dari webhook'), findsOneWidget);
      expect(find.textContaining('Tidak ada yang diubah'), findsOneWidget);
    });

    testWidgets('tidak pasti: objek yang dibaca ulang ditampilkan', (
      tester,
    ) async {
      await _host(tester);
      unawaited(
        showActionResult(
          _ctx(tester),
          _spec(),
          ActionUncertain(
            KubeFailure(KubeFailureKind.unreachable, 'Sambungan putus.'),
            current: const {
              'metadata': {
                'name': 'api-0',
                'resourceVersion': '812',
                'deletionTimestamp': '2026-12-24T10:00:00Z',
              },
            },
          ),
          cluster: 'lab',
          production: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('tidak bisa dipastikan'), findsWidgets);
      expect(find.textContaining('deletionTimestamp'), findsOneWidget);
    });

    testWidgets('tidak pasti, objek sudah tidak ada', (tester) async {
      await _host(tester);
      unawaited(
        showActionResult(
          _ctx(tester),
          _spec(),
          ActionUncertain(
            KubeFailure(KubeFailureKind.unreachable, 'Sambungan putus.'),
            gone: true,
          ),
          cluster: 'lab',
          production: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('sudah tidak ada'), findsOneWidget);
    });

    testWidgets('selesai dengan peringatan server: dialog, bukan toast '
        'yang hilang sendiri', (tester) async {
      await _host(tester);
      unawaited(
        showActionResult(
          _ctx(tester),
          _spec(),
          const ActionDone(
            MutationResult(
              object: null,
              warnings: ['policy/v1beta1 sudah usang'],
              dryRun: false,
            ),
          ),
          cluster: 'lab',
          production: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kube.action.result')), findsOneWidget);
      expect(find.textContaining('Selesai dengan peringatan'), findsOneWidget);
      expect(find.text('policy/v1beta1 sudah usang'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('tidak pasti: peringatan server ikut tampil', (tester) async {
      await _host(tester);
      unawaited(
        showActionResult(
          _ctx(tester),
          _spec(),
          ActionUncertain(
            KubeFailure(
              KubeFailureKind.unreachable,
              'Sambungan putus.',
              warnings: const ['peringatan sebelum putus'],
            ),
            gone: true,
          ),
          cluster: 'lab',
          production: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('peringatan sebelum putus'), findsOneWidget);
    });

    testWidgets('tidak pasti saat membuat, objeknya tidak ditemukan: '
        'kemungkinan belum dibuat, bukan "sudah tidak ada"', (tester) async {
      await _host(tester);
      final create = KubeActionSpec(
        action: KubeAction.mutate,
        verb: 'create',
        type: _jobs,
        namespace: 'shop',
        name: 'db-migrate-manual-ab12c',
        title: 'Jalankan CronJob db-migrate sekarang',
        summary: '',
        build: () => throw UnimplementedError(),
      );
      unawaited(
        showActionResult(
          _ctx(tester),
          create,
          ActionUncertain(
            KubeFailure(KubeFailureKind.unreachable, 'Sambungan putus.'),
            gone: true,
          ),
          cluster: 'lab',
          production: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('sudah tidak ada'), findsNothing);
      expect(
        find.textContaining(
          'Job db-migrate-manual-ab12c tidak ditemukan. Kemungkinan belum '
          'dibuat',
        ),
        findsOneWidget,
      );
    });

    testWidgets('catatan gagal setelah selesai: peringatannya tampil', (
      tester,
    ) async {
      await _host(tester);
      unawaited(
        showActionResult(
          _ctx(tester),
          _spec(),
          const ActionDone(
            MutationResult(object: null, warnings: [], dryRun: false),
            logProblem:
                'Aksinya sudah dijalankan, tetapi hasilnya tidak '
                'bisa dicatat.',
          ),
          cluster: 'lab',
          production: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('tidak bisa dicatat'), findsOneWidget);
    });
  });

  group('tombol aksi lewat runner', () {
    late FakeKubeApi api;
    late ClusterSession session;
    late KubeAccess access;
    late ActionRunner runner;
    late Directory dir;
    var globalReadOnly = false;

    setUpAll(useRealHttpForFakeApi);

    Future<void> open(WidgetTester tester) async {
      globalReadOnly = false;
      await tester.runAsync(() async {
        api = await FakeKubeApi.start();
        api.addObjects(_pods, [
          {
            'metadata': {'name': 'api-0', 'namespace': 'shop'},
            'spec': <String, dynamic>{},
          },
        ]);
        session = fakeSession(api);
        await session.connect();
        dir = await Directory.systemTemp.createTemp('hegi-actbtn-');
      });
      access = KubeAccess(
        level: () => ProtectionLevel.careful,
        globalReadOnly: () => globalReadOnly,
        routeIdentity: () => session.routeIdentity,
      );
      final log = ActionLog('${dir.path}/kube-actions.jsonl');
      runner = ActionRunner(
        session,
        access,
        () async => log,
        ui: const DialogActionUi(),
      );
    }

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      runner.dispose();
      access.dispose();
      session.dispose();
      await tester.runAsync(() async {
        await api.close();
        deleteTemp(dir, quiet: true);
      });
    }

    KubeActionSpec spec() {
      final uid =
          api.object(_pods, 'shop', 'api-0')!['metadata']['uid'] as String;
      return KubeActionSpec(
        action: KubeAction.destructive,
        verb: 'delete',
        type: _pods,
        namespace: 'shop',
        name: 'api-0',
        title: 'Hapus pod api-0',
        summary: 'Pod api-0 dihapus.',
        build: () => MutationRequest.delete(
          _pods,
          namespace: 'shop',
          name: 'api-0',
          uid: uid,
        ),
      );
    }

    Future<void> pumpButton(
      WidgetTester tester,
      void Function(ActionResult r) onResult,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: Center(
              child: KubeRunnerButton(
                runner: runner,
                spec: spec(),
                icon: Icons.delete_outline,
                label: 'Hapus',
                tooltip: 'Hapus pod ini',
                onResult: onResult,
              ),
            ),
          ),
        ),
      );
    }

    testWidgets('RBAC menolak: tombol nonaktif dengan alasannya', (
      tester,
    ) async {
      await open(tester);
      api.accessPolicy = (a) => a['verb'] != 'delete';
      await pumpButton(tester, (_) {});
      await pumpUntil(
        tester,
        () => find.byIcon(Icons.lock_outline_rounded).evaluate().isNotEmpty,
        reason: 'alasan RBAC',
      );
      final tip = tester.widget<Tooltip>(
        find.ancestor(of: find.text('Hapus'), matching: find.byType(Tooltip)),
      );
      expect(tip.message, contains('delete pods'));
      expect(tip.message, contains('shop'));
      await close(tester);
    });

    testWidgets('mode hanya-baca global: tombol tetap terlihat, nonaktif', (
      tester,
    ) async {
      await open(tester);
      globalReadOnly = true;
      await pumpButton(tester, (_) {});
      await pumpUntil(
        tester,
        () => find.byIcon(Icons.lock_outline_rounded).evaluate().isNotEmpty,
        reason: 'alasan mode global',
      );
      expect(find.text('Hapus'), findsOneWidget);
      await close(tester);
    });

    testWidgets('alur penuh dengan dialog sungguhan', (tester) async {
      await open(tester);
      ActionResult? result;
      await pumpButton(tester, (r) => result = r);
      await pumpReal(tester);
      await tester.tap(find.text('Hapus'));
      await pumpUntil(
        tester,
        () => find.byKey(const Key('kube.action.dialog')).evaluate().isNotEmpty,
        reason: 'dialog izin',
      );
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await pumpUntil(
        tester,
        () =>
            find.byKey(const Key('kube.action.dryRunOk')).evaluate().isNotEmpty,
        reason: 'dialog hasil dry-run',
      );
      expect(api.mutations.where((m) => !m.dryRun), isEmpty);
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await pumpUntil(tester, () => result != null, reason: 'hasil');
      expect(result, isA<ActionDone>());
      expect(api.mutations.map((m) => m.dryRun), [true, false]);
      await tester.pump(const Duration(seconds: 5));
      await close(tester);
    });
  });
}
