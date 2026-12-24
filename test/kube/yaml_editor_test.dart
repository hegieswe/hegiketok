// Editor YAML: nomor baris dan monospace, Esc bertanya bila ada perubahan,
// simpan lewat ActionRunner dengan diff di dialognya, konflik 409 menjaga
// teks dan membandingkan ulang dengan versi server terbaru, Secret tetap
// tersamar di editor, diff, dan catatan, tombol "Edit" nonaktif dengan
// alasan, dan pintasan `e` di tabel.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/action_dialog.dart';
import 'package:nexus_term/src/features/kube/resource_detail.dart';
import 'package:nexus_term/src/features/kube/resource_table.dart';
import 'package:nexus_term/src/features/kube/yaml_editor.dart';
import 'package:nexus_term/src/kube/action_log.dart';
import 'package:nexus_term/src/kube/action_runner.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_yaml.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/kube/yaml_edit.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';
import '../support/temp_dir.dart';

const _deployments = FakeKubeApi.deployments;
const _secrets = FakeKubeApi.secrets;
const _lastApplied = 'kubectl.kubernetes.io/last-applied-configuration';

const _pw = 'palsu-sandi-lama-123';
const _newPw = 'palsu-sandi-baru-456';
final _pwB64 = base64.encode(utf8.encode(_pw));
final _newB64 = base64.encode(utf8.encode(_newPw));

Map<String, dynamic> _deployment() => {
  'metadata': {
    'name': 'api',
    'namespace': 'shop',
    'labels': {'app': 'api'},
    'annotations': {_lastApplied: '{"spec":{"replicas":2}}'},
    'managedFields': [
      {'manager': 'kubectl', 'operation': 'Update'},
    ],
  },
  'spec': {
    'replicas': 2,
    'template': {
      'spec': {
        'containers': [
          {'name': 'app', 'image': 'nginx:1'},
        ],
      },
    },
  },
  'status': {'readyReplicas': 2},
};

Map<String, dynamic> _secret() => {
  'metadata': {
    'name': 'kredensial',
    'namespace': 'shop',
    'annotations': {
      _lastApplied: jsonEncode({
        'data': {'password': _pwB64},
      }),
    },
  },
  'type': 'Opaque',
  'data': {'password': _pwB64},
};

void main() {
  late FakeKubeApi api;
  late ClusterSession session;
  late KubeAccess access;
  late ActionRunner runner;
  late Directory dir;
  late String logPath;
  var level = ProtectionLevel.careful;
  var globalReadOnly = false;
  late BuildContext ctx;

  setUpAll(useRealHttpForFakeApi);

  Future<void> start(WidgetTester tester) async {
    level = ProtectionLevel.careful;
    globalReadOnly = false;
    await tester.runAsync(() async {
      api = await FakeKubeApi.start();
      api.addObjects(_deployments, [_deployment()]);
      api.addObjects(_secrets, [_secret()]);
      session = fakeSession(api);
      await session.connect();
      dir = await Directory.systemTemp.createTemp('hegi-yamledit-');
    });
    logPath = '${dir.path}/kube-actions.jsonl';
    access = KubeAccess(
      level: () => level,
      globalReadOnly: () => globalReadOnly,
      routeIdentity: () => session.routeIdentity,
    );
    final log = ActionLog(logPath);
    runner = ActionRunner(
      session,
      access,
      () async => log,
      ui: const DialogActionUi(),
    );
  }

  Future<void> stop(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    runner.dispose();
    access.dispose();
    session.dispose();
    await tester.runAsync(() async {
      await api.close();
      deleteTemp(dir, quiet: true);
    });
  }

  Future<void> host(WidgetTester tester, {Widget? child}) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: Builder(
            builder: (c) {
              ctx = c;
              return Center(child: child ?? const SizedBox());
            },
          ),
        ),
      ),
    );
  }

  Future<bool?> openEditor(
    WidgetTester tester, {
    KubeResourceType type = _deployments,
    String name = 'api',
  }) async {
    bool? saved;
    final object = api.object(type, 'shop', name)!;
    unawaited(
      openYamlEditor(
        ctx,
        runner: runner,
        session: session,
        type: type,
        object: object,
      ).then((v) => saved = v),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('kube.yaml.editor')), findsOneWidget);
    return saved;
  }

  TextEditingController text(WidgetTester tester) => tester
      .widget<TextField>(find.byKey(const Key('kube.yaml.text')))
      .controller!;

  Future<void> type(WidgetTester tester, String value) async {
    await tester.enterText(find.byKey(const Key('kube.yaml.text')), value);
    await tester.pump();
  }

  Future<void> waitFor(WidgetTester tester, Key key, String reason) =>
      pumpUntil(
        tester,
        () => find.byKey(key).evaluate().isNotEmpty,
        reason: reason,
      );

  List<FakeMutation> real() => api.mutations.where((m) => !m.dryRun).toList();

  /// Simpan → dialog izin → dry-run → dialog hasil dry-run (berhenti di sini).
  Future<void> saveToStep2(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('kube.yaml.save')));
    await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
    await tester.tap(find.byKey(const Key('kube.action.confirm')));
    await waitFor(tester, const Key('kube.action.dryRunOk'), 'hasil dry-run');
  }

  /// Semua teks yang sedang tampil (Text, RichText, dan isi TextField).
  String screenText(WidgetTester tester) {
    final out = StringBuffer();
    for (final e in find.byType(RichText).evaluate()) {
      out.writeln((e.widget as RichText).text.toPlainText());
    }
    for (final e in find.byType(EditableText).evaluate()) {
      out.writeln((e.widget as EditableText).controller.text);
    }
    return out.toString();
  }

  group('editor', () {
    testWidgets('isi dari objek mentah tanpa managedFields, last-applied, '
        'status; monospace dan bernomor baris', (tester) async {
      await start(tester);
      await host(tester);
      await openEditor(tester);
      final t = text(tester).text;
      expect(t, startsWith('apiVersion: apps/v1\nkind: Deployment\n'));
      expect(t, contains('replicas: 2'));
      for (final hidden in ['managedFields', _lastApplied, 'readyReplicas']) {
        expect(t, isNot(contains(hidden)));
      }
      final field = tester.widget<TextField>(
        find.byKey(const Key('kube.yaml.text')),
      );
      expect(field.style?.fontFamily, 'Menlo');
      final gutter = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('kube.yaml.gutter')),
          matching: find.byType(Text),
        ),
      );
      final lines = t.split('\n').length;
      expect(gutter.data, startsWith('1\n2\n3\n'));
      expect(gutter.data!.split('\n').last, '$lines');
      expect(gutter.style?.fontFamily, 'Menlo');
      await stop(tester);
    });

    testWidgets('Esc tanpa perubahan langsung menutup', (tester) async {
      await start(tester);
      await host(tester);
      await openEditor(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kube.yaml.editor')), findsNothing);
      await stop(tester);
    });

    testWidgets('Esc dengan perubahan bertanya dulu', (tester) async {
      await start(tester);
      await host(tester);
      await openEditor(tester);
      final edited = text(tester).text
          .replaceFirst('replicas: 2', 'replicas: 5');
      await type(tester, edited);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kube.yaml.discard')), findsOneWidget);
      // Lanjut mengedit: teks tetap.
      await tester.tap(find.byKey(const Key('kube.yaml.keep')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kube.yaml.editor')), findsOneWidget);
      expect(text(tester).text, edited);
      // Buang: editor tertutup, tidak ada yang dikirim.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('kube.yaml.discardConfirm')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kube.yaml.editor')), findsNothing);
      expect(api.mutations, isEmpty);
      await stop(tester);
    });

    testWidgets('YAML tidak sah: baris dan pesan, tidak ada yang dikirim', (
      tester,
    ) async {
      await start(tester);
      await host(tester);
      await openEditor(tester);
      final edited = text(tester).text
          .replaceFirst('replicas: 2', 'replicas: [2');
      await type(tester, edited);
      await tester.tap(find.byKey(const Key('kube.yaml.save')));
      await tester.pumpAndSettle();
      final band = find.byKey(const Key('kube.yaml.problem'));
      expect(band, findsOneWidget);
      expect(
        find.descendant(of: band, matching: find.textContaining('Baris ')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('kube.yaml.goToLine')), findsOneWidget);
      expect(find.byKey(const Key('kube.action.dialog')), findsNothing);
      expect(api.mutations, isEmpty);
      await stop(tester);
    });

    testWidgets('mengubah nama ditolak sebelum dialog', (tester) async {
      await start(tester);
      await host(tester);
      await openEditor(tester);
      await type(
        tester,
        text(tester).text.replaceFirst('name: api\n', 'name: api-2\n'),
      );
      await tester.tap(find.byKey(const Key('kube.yaml.save')));
      await tester.pumpAndSettle();
      expect(find.textContaining('metadata.name'), findsOneWidget);
      expect(api.mutations, isEmpty);
      await stop(tester);
    });

    testWidgets('tampilan Diff menunjukkan perubahan baris', (tester) async {
      await start(tester);
      await host(tester);
      await openEditor(tester);
      await type(
        tester,
        text(tester).text.replaceFirst('replicas: 2', 'replicas: 3'),
      );
      await tester.tap(find.byKey(const Key('kube.yaml.view.diff')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kube.yaml.diff')), findsOneWidget);
      expect(find.text('  replicas: 3'), findsOneWidget);
      expect(find.text('  replicas: 2'), findsOneWidget);
      await stop(tester);
    });
  });

  group('simpan', () {
    testWidgets('alur penuh: diff di dialog, dry-run dulu, merge patch dengan '
        'resourceVersion', (tester) async {
      await start(tester);
      await host(tester);
      await openEditor(tester);
      final rv = api.object(
        _deployments,
        'shop',
        'api',
      )!['metadata']['resourceVersion'];
      await type(
        tester,
        text(tester).text.replaceFirst('replicas: 2', 'replicas: 3'),
      );
      await saveToStep2(tester);
      final diff = find.byKey(const Key('kube.action.diff'));
      expect(diff, findsOneWidget);
      expect(
        find.descendant(of: diff, matching: find.text('  replicas: 3')),
        findsOneWidget,
      );
      expect(real(), isEmpty);
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await pumpUntil(
        tester,
        () => find.byKey(const Key('kube.yaml.editor')).evaluate().isEmpty,
        reason: 'editor tertutup setelah tersimpan',
      );
      expect(api.mutations.map((m) => m.dryRun), [true, false]);
      final m = real().single;
      expect(m.method, 'PATCH');
      expect(m.contentType, 'application/merge-patch+json');
      expect(jsonDecode(m.body), {
        'metadata': {'resourceVersion': rv},
        'spec': {'replicas': 3},
      });
      expect(api.object(_deployments, 'shop', 'api')!['spec']['replicas'], 3);
      await tester.pump(const Duration(seconds: 5));
      await stop(tester);
    });

    testWidgets('409: teks tetap, diff dibandingkan ulang dengan versi '
        'terbaru, simpan harus diulang', (tester) async {
      await start(tester);
      await host(tester);
      await openEditor(tester);
      final edited = text(tester).text
          .replaceFirst('replicas: 2', 'replicas: 3');
      await type(tester, edited);
      // Orang lain mengubah objeknya sesudah editor dibuka.
      final other = api.object(_deployments, 'shop', 'api')!;
      (other['metadata']['labels'] as Map)['versi'] = 'baru';
      api.emit(_deployments, other);
      final newRv = api.object(
        _deployments,
        'shop',
        'api',
      )!['metadata']['resourceVersion'];

      await tester.tap(find.byKey(const Key('kube.yaml.save')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.yaml.conflict'), 'konflik');
      expect(real(), isEmpty);
      // Konflik dijelaskan oleh pita editor saja, tanpa dialog hasil ganda.
      expect(find.byKey(const Key('kube.action.result')), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const Key('kube.yaml.conflict')),
          matching: find.textContaining(
            RegExp('objek berubah di server', caseSensitive: false),
            findRichText: true,
          ),
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('kube.yaml.editor')), findsOneWidget);
      // Diff tampil, dibandingkan dengan versi terbaru: label orang lain
      // akan terhapus bila disimpan begini.
      expect(find.byKey(const Key('kube.yaml.diff')), findsOneWidget);
      expect(find.text('    versi: baru'), findsOneWidget);
      // Teks pengguna tetap.
      await tester.tap(find.byKey(const Key('kube.yaml.view.editor')));
      await tester.pumpAndSettle();
      expect(text(tester).text, edited);
      expect(find.text('Simpan lagi…'), findsOneWidget);

      // Simpan lagi: dry-run baru dengan resourceVersion terbaru.
      await saveToStep2(tester);
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await pumpUntil(
        tester,
        () => find.byKey(const Key('kube.yaml.editor')).evaluate().isEmpty,
        reason: 'tersimpan',
      );
      final body = jsonDecode(real().single.body) as Map;
      expect((body['metadata'] as Map)['resourceVersion'], newRv);
      expect(api.mutations.where((m) => m.dryRun), hasLength(2));
      await tester.pump(const Duration(seconds: 5));
      await stop(tester);
    });
  });

  group('simpan: keadaan lain', () {
    testWidgets('hasil tidak pasti: pita "Hasilnya tidak pasti", bukan '
        'pita konflik', (tester) async {
      await start(tester);
      await host(tester);
      await openEditor(tester);
      await type(
        tester,
        text(tester).text.replaceFirst('replicas: 2', 'replicas: 3'),
      );
      await saveToStep2(tester);
      api.dropNextMutationAfterBody = true;
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.action.result'), 'tidak pasti');
      await tester.tap(find.byKey(const Key('kube.action.resultClose')));
      await waitFor(tester, const Key('kube.yaml.uncertain'), 'pita');
      expect(find.byKey(const Key('kube.yaml.conflict')), findsNothing);
      expect(find.byKey(const Key('kube.yaml.editor')), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await stop(tester);
    });

    testWidgets('hanya-baca dinyalakan selagi editor terbuka: Simpan '
        'nonaktif dengan alasan', (tester) async {
      await start(tester);
      await host(tester);
      await openEditor(tester);
      await type(
        tester,
        text(tester).text.replaceFirst('replicas: 2', 'replicas: 3'),
      );
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('kube.yaml.save')))
            .onPressed,
        isNotNull,
      );
      globalReadOnly = true;
      access.refresh();
      await tester.pump();
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('kube.yaml.save')))
            .onPressed,
        isNull,
      );
      final status = tester.widget<Text>(
        find.byKey(const Key('kube.yaml.status')),
      );
      expect(status.data, startsWith('Tidak bisa disimpan: '));
      globalReadOnly = false;
      access.refresh();
      await tester.pump();
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('kube.yaml.save')))
            .onPressed,
        isNotNull,
      );
      await stop(tester);
    });
  });

  group('Secret', () {
    testWidgets('nilai tersamar di editor, diff, dialog, dan catatan; '
        'nilai baru dikirim apa adanya, penanda tidak pernah', (tester) async {
      await start(tester);
      await host(tester);
      await openEditor(tester, type: _secrets, name: 'kredensial');
      expect(find.byKey(const Key('kube.yaml.secretNote')), findsOneWidget);
      final t = text(tester).text;
      expect(t, contains('password: $kMaskedValue'));
      for (final leak in [_pw, _pwB64]) {
        expect(screenText(tester), isNot(contains(leak)));
      }
      final edited = t.replaceFirst(
        'password: $kMaskedValue',
        'password: $_newB64',
      );
      await type(tester, edited);
      await saveToStep2(tester);
      final dialog = find.byKey(const Key('kube.action.dialog'));
      expect(
        find.descendant(
          of: dialog,
          matching: find.textContaining('nilai diubah'),
        ),
        findsWidgets,
      );
      // Selain di kolom editor (milik pengguna), nilai baru tidak tampil.
      final shown = [
        for (final e
            in find
                .descendant(of: dialog, matching: find.byType(RichText))
                .evaluate())
          (e.widget as RichText).text.toPlainText(),
      ].join('\n');
      for (final leak in [_newB64, _newPw, _pw, _pwB64]) {
        expect(shown, isNot(contains(leak)));
      }
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await pumpUntil(
        tester,
        () => find.byKey(const Key('kube.yaml.editor')).evaluate().isEmpty,
        reason: 'tersimpan',
      );
      final body = real().single.body;
      expect(jsonDecode(body)['data'], {'password': _newB64});
      expect(body, isNot(contains(kMaskedValue)));
      final log = File(logPath).readAsStringSync();
      expect(log, contains('nilai diubah'));
      for (final leak in [_newB64, _newPw, _pw, _pwB64, kMaskedValue]) {
        expect(log, isNot(contains(leak)));
      }
      await tester.pump(const Duration(seconds: 5));
      await stop(tester);
    });

    testWidgets('409 lalu dibandingkan ulang: nilai Secret di server tetap '
        'tersamar, simpan lagi hanya mengirim nilai yang diubah', (
      tester,
    ) async {
      await start(tester);
      await host(tester);
      await openEditor(tester, type: _secrets, name: 'kredensial');
      final edited = text(tester).text
          .replaceFirst('password: $kMaskedValue', 'password: $_newB64');
      await type(tester, edited);
      // Orang lain menambah kunci baru sesudah editor dibuka.
      final other = api.object(_secrets, 'shop', 'kredensial')!;
      (other['data'] as Map)['token'] = base64.encode(utf8.encode('tok-rhs'));
      api.emit(_secrets, other);
      await tester.tap(find.byKey(const Key('kube.yaml.save')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.yaml.conflict'), 'konflik');
      // Nilai server (lama dan baru) tidak tampil di mana pun.
      for (final leak in [
        _pw,
        _pwB64,
        'tok-rhs',
        base64.encode(utf8.encode('tok-rhs')),
      ]) {
        expect(screenText(tester), isNot(contains(leak)), reason: leak);
      }
      await tester.tap(find.byKey(const Key('kube.yaml.view.editor')));
      await tester.pumpAndSettle();
      expect(text(tester).text, edited);
      await saveToStep2(tester);
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await pumpUntil(
        tester,
        () => find.byKey(const Key('kube.yaml.editor')).evaluate().isEmpty,
        reason: 'tersimpan',
      );
      final body = real().single.body;
      // Tanpa penanda dan tanpa nilai lama; nilai baru apa adanya.
      expect(body, isNot(contains(kMaskedValue)));
      expect(body, isNot(contains(_pwB64)));
      expect((jsonDecode(body)['data'] as Map)['password'], _newB64);
      await tester.pump(const Duration(seconds: 5));
      await stop(tester);
    });
  });

  group('tombol Edit', () {
    Future<void> pumpButton(
      WidgetTester tester, {
      Map<String, dynamic>? object,
    }) async {
      await host(
        tester,
        child: YamlEditButton(
          runner: runner,
          session: session,
          type: _deployments,
          object: object ?? api.object(_deployments, 'shop', 'api')!,
        ),
      );
    }

    String tip(WidgetTester tester) => tester
        .widget<Tooltip>(
          find.ancestor(of: find.text('Edit'), matching: find.byType(Tooltip)),
        )
        .message!;

    Future<void> waitLocked(WidgetTester tester) => pumpUntil(
      tester,
      () => find.byIcon(Icons.lock_outline_rounded).evaluate().isNotEmpty,
      reason: 'tombol terkunci',
    );

    testWidgets('Hanya-baca: nonaktif dengan alasan', (tester) async {
      await start(tester);
      level = ProtectionLevel.readOnly;
      await pumpButton(tester);
      await waitLocked(tester);
      expect(tip(tester), contains('Hanya-baca'));
      await stop(tester);
    });

    testWidgets('mode hanya-baca global: nonaktif dengan alasan', (
      tester,
    ) async {
      await start(tester);
      globalReadOnly = true;
      await pumpButton(tester);
      await waitLocked(tester);
      expect(tip(tester), contains('hanya-baca'));
      await stop(tester);
    });

    testWidgets('tanpa izin RBAC patch: alasannya disebut', (tester) async {
      await start(tester);
      api.accessPolicy = (a) => a['verb'] != 'patch';
      await pumpButton(tester);
      await waitLocked(tester);
      expect(tip(tester), contains('patch deployments'));
      await stop(tester);
    });

    testWidgets('objek lebih dari 1 MB: nonaktif dengan alasan', (
      tester,
    ) async {
      await start(tester);
      final big = api.object(_deployments, 'shop', 'api')!
        ..['spec']['catatan'] = 'x' * (1024 * 1024);
      await pumpButton(tester, object: big);
      await tester.pump();
      expect(tip(tester), contains('1 MB'));
      await stop(tester);
    });

    testWidgets('boleh: klik membuka editor', (tester) async {
      await start(tester);
      await pumpButton(tester);
      await pumpReal(tester);
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kube.yaml.editor')), findsOneWidget);
      await stop(tester);
    });
  });

  group('tab YAML panel detail', () {
    Future<void> pumpDetail(
      WidgetTester tester, {
      ActionRunner? withRunner,
    }) async {
      tester.view.physicalSize = const Size(700, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: ResourceDetail(
              session: session,
              type: _deployments,
              object: api.object(_deployments, 'shop', 'api')!,
              onNavigate: (_) {},
              runner: withRunner,
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const Key('kube.detail.tab.yaml')));
      await tester.pump();
    }

    testWidgets('tombol Edit di samping Salin membuka editor dari objek '
        'mentah', (tester) async {
      await start(tester);
      await pumpDetail(tester, withRunner: runner);
      expect(find.byKey(const Key('kube.detail.yaml.copy')), findsOneWidget);
      expect(find.byKey(const Key('kube.yaml.edit')), findsOneWidget);
      await pumpReal(tester);
      await tester.tap(find.byKey(const Key('kube.yaml.edit')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('kube.yaml.editor')), findsOneWidget);
      // Dari objek mentah: resourceVersion ada (ditampilkan apa adanya).
      expect(text(tester).text, contains('resourceVersion:'));
      await stop(tester);
    });

    testWidgets('tanpa runner: tidak ada tombol Edit', (tester) async {
      await start(tester);
      await pumpDetail(tester);
      expect(find.byKey(const Key('kube.yaml.edit')), findsNothing);
      await stop(tester);
    });
  });

  group('pintasan e di tabel', () {
    testWidgets('e pada baris terpilih memanggil onEdit; tidak saat kolom '
        'teks berfokus', (tester) async {
      final edits = <String>[];
      String? selected;
      final items = [
        {
          'metadata': {'name': 'api', 'namespace': 'shop'},
        },
      ];
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => Column(
                children: [
                  const TextField(key: Key('lain')),
                  Expanded(
                    child: ResourceTable(
                      type: _deployments,
                      items: items,
                      query: '',
                      selectedKey: selected,
                      onHighlight: (k) => setState(() => selected = k),
                      onSelect: (o) => setState(() => selected = objectKey(o)),
                      onEdit: (o) => edits.add(objectKey(o)),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('api'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await tester.pump();
      expect(edits, ['shop/api']);
      // Mengetik "e" di kolom teks tidak membuka editor.
      await tester.tap(find.byKey(const Key('lain')));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await tester.pump();
      expect(edits, ['shop/api']);
    });
  });

  test('editSpec: aksi pengubah, verb patch, diff dan catatan tanpa nilai', () {
    final base = EditBase.fromRaw(
      {..._secret(), 'apiVersion': 'v1', 'kind': 'Secret'}
        ..['metadata'] = {
          ...(_secret()['metadata'] as Map),
          'resourceVersion': '3',
        },
    );
    final ok = checkEdit(
      base,
      base.text.replaceFirst('password: $kMaskedValue', 'password: $_newB64'),
    ) as EditOk;
    final spec = editSpec(_secrets, base, ok);
    expect(spec.action, KubeAction.mutate);
    expect(spec.verb, 'patch');
    expect(spec.name, 'kredensial');
    expect(spec.namespace, 'shop');
    expect(spec.diff, isNotNull);
    expect(spec.logNote, contains('nilai diubah'));
    expect(spec.logNote, isNot(contains(_newB64)));
    final r = spec.build();
    expect(r.verb, 'patch');
    expect(r.patch, PatchKind.merge);
    expect(spec.redact!('x $_newB64 y'), isNot(contains(_newB64)));
  });
}
