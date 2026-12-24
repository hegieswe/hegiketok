// Container debug ephemeral dari tab cluster: tawaran saat image tidak punya
// shell dan tombol Debug di detail pod, dialog (image bawaan busybox:1.36
// yang diingat per cluster, container sasaran, keterangan tetap ada di pod),
// dua izin terpisah (aksi pengubah untuk patch lewat ActionRunner, lalu
// shell untuk attach; di Produksi ketik nama pod lalu satu klik), menunggu
// container berjalan, attach di dock bertanda debug, dan alasan nonaktif.
// Semua lalu lintas ke FakeKubeApi di 127.0.0.1; tidak ada container nyata.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/kube/debug_dialog.dart';
import 'package:nexus_term/src/features/kube/exec_view.dart';
import 'package:nexus_term/src/features/kube/kube_action_button.dart';
import 'package:nexus_term/src/features/kube/workload_dialog_parts.dart'
    show WorkloadNote;
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:nexus_term/src/kube/action_log.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import '../support/app_harness.dart';
import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';
import '../support/temp_dir.dart';

const _podPath = '/api/v1/namespaces/default/pods/web-1-a';
const _ephemeral = '$_podPath/ephemeralcontainers';

Map<String, dynamic> _pod({String uid = 'uid-1', String name = 'web-1-a'}) => {
  'metadata': {'name': name, 'namespace': 'default', 'uid': uid},
  'spec': {
    'containers': [
      {'name': 'app', 'image': 'contoh/distroless:1'},
      {'name': 'proxy', 'image': 'contoh/proxy:1'},
    ],
  },
  'status': {
    'phase': 'Running',
    'containerStatuses': [
      for (final c in ['app', 'proxy'])
        {
          'name': c,
          'restartCount': 0,
          'state': {'running': <String, dynamic>{}},
        },
    ],
  },
};

const _noShellStatus =
    '{"status":"Failure","reason":"InternalError","message":"exec: '
    '\\"/bin/sh\\": stat /bin/sh: no such file or directory"}';

Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  group('dialog', () {
    Future<Completer<DebugChoice?>> open(
      WidgetTester tester, {
      ThemeData? theme,
      String image = 'busybox:1.36',
      String? target = 'app',
      bool production = false,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: theme ?? AppTheme.dark,
          home: const Scaffold(body: SizedBox.expand()),
        ),
      );
      final out = Completer<DebugChoice?>();
      unawaited(
        showDebugDialog(
          tester.element(find.byType(Scaffold)),
          cluster: 'lab',
          namespace: 'default',
          pod: 'web-1-a',
          targets: const ['app', 'proxy'],
          target: target,
          image: image,
          production: production,
        ).then(out.complete),
      );
      await settle(tester);
      return out;
    }

    for (final (name, theme) in [
      ('gelap', AppTheme.dark),
      ('terang', AppTheme.light),
    ]) {
      testWidgets('isi bawaan ($name): busybox:1.36, sasaran dipilihkan, '
          'keterangan tetap ada sampai pod dihapus', (tester) async {
        final out = await open(tester, theme: theme);
        expect(find.byKey(const Key('kube.debug.dialog')), findsOneWidget);
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('kube.debug.image')))
              .controller!
              .text,
          'busybox:1.36',
        );
        final note = tester.widget<WorkloadNote>(
          find.byKey(const Key('kube.debug.permanent')),
        );
        expect(note.text, contains('tetap ada di pod sampai pod dihapus'));
        expect(note.text, contains('tidak bisa dilepas'));
        expect(find.text('app'), findsOneWidget);
        expect(find.text('proxy'), findsOneWidget);
        expect(find.text('Tanpa berbagi proses'), findsOneWidget);
        await tester.tap(find.byKey(const Key('kube.debug.submit')));
        await settle(tester);
        final c = await out.future;
        expect((c!.image, c.target), ('busybox:1.36', 'app'));
      });
    }

    testWidgets('image diganti, sasaran tanpa; image tidak sah menonaktifkan '
        'Lanjut', (tester) async {
      final out = await open(tester, image: 'registry.local/alat:2');
      final field = find.byKey(const Key('kube.debug.image'));
      await tester.enterText(field, 'busy box');
      await tester.pump();
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('kube.debug.submit')))
            .onPressed,
        isNull,
      );
      expect(find.textContaining('tidak sah'), findsOneWidget);
      await tester.enterText(field, 'nicolaka/netshoot:v0.13');
      await tester.tap(find.byKey(const Key('kube.debug.target.-')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('kube.debug.submit')));
      await settle(tester);
      final c = await out.future;
      expect((c!.image, c.target), ('nicolaka/netshoot:v0.13', null));
    });

    testWidgets('Batal → null', (tester) async {
      final out = await open(tester);
      await tester.tap(find.byKey(const Key('kube.debug.cancel')));
      await settle(tester);
      expect(await out.future, isNull);
    });
  });

  group('alur di tab cluster', () {
    late FakeKubeApi api;
    late ClusterTab tab;
    late Directory dir;
    late ActionLog log;

    setUpAll(useRealHttpForFakeApi);

    Future<void> start(WidgetTester tester) async {
      await tester.runAsync(() async {
        api = await FakeKubeApi.start();
        dir = await Directory.systemTemp.createTemp('hegi-debug-');
        log = ActionLog('${dir.path}/kube-actions.jsonl');
      });
      addTearDown(() => thenDelete(dir, () async {}));
      api.onChannel = (c) {
        if (c.uri.path.endsWith('/attach')) {
          c.send(1, utf8.encode('/ # '));
          return;
        }
        c.send(3, utf8.encode(_noShellStatus));
        unawaited(c.close());
      };
      api.emit(FakeKubeApi.pods, _pod());
    }

    Map<String, Object> level(String l) => {
      'kube.cluster.${Uri.encodeComponent('/tes/config#lab')}':
          '{"protection":"$l"}',
    };

    Future<void> pumpTab(
      WidgetTester tester, {
      Map<String, Object> prefs = const {},
    }) async {
      tab = ClusterTab(fakeSession(api, namespace: 'default'));
      tab.shells
        ..debugPollInterval = const Duration(milliseconds: 10)
        ..debugWaitLimit = const Duration(seconds: 5);
      await pumpWorkspace(
        tester,
        settle: false,
        initialPrefs: prefs,
        overrides: [actionLogProvider.overrideWith((ref) async => log)],
        tabs: [InitialWorkspaceTab(tab)],
      );
      await pumpUntil(
        tester,
        () =>
            find.text('web-1-a').evaluate().isNotEmpty && api.activeWatches > 0,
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

    Future<void> until(WidgetTester tester, Finder f, String why) =>
        pumpUntil(tester, () => f.evaluate().isNotEmpty, reason: why);

    Future<void> openDetail(WidgetTester tester) async {
      await tester.tap(find.text('web-1-a'));
      await until(tester, find.byKey(const Key('kube.detail.debug')), 'detail');
      await tester.pump(const Duration(milliseconds: 300));
    }

    /// Shell ke app berakhir "tanpa shell": band dan tawarannya tampil.
    Future<void> noShell(WidgetTester tester) async {
      await openDetail(tester);
      await tester.tap(find.byKey(const Key('kube.detail.shell')));
      await until(
        tester,
        find.byKey(const Key('kube.container.app')),
        'pemilih',
      );
      await tester.tap(find.byKey(const Key('kube.container.app')));
      await until(
        tester,
        find.byKey(const Key('kube.shell.debug')),
        'tawaran debug',
      );
      await tester.pump(const Duration(milliseconds: 300));
    }

    KubeActionButton buttonIn(WidgetTester tester, Key key) =>
        tester.widget<KubeActionButton>(
          find.descendant(
            of: find.byKey(key),
            matching: find.byType(KubeActionButton),
          ),
        );

    Future<String?> reasonOf(WidgetTester tester, Key key) async {
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      return buttonIn(tester, key).deniedReason;
    }

    List<FakeMutation> patches() => [
      for (final m in api.mutations)
        if (m.uri.path == _ephemeral) m,
    ];

    testWidgets('Hati-hati: tanpa shell → tawaran → dialog → patch dry-run '
        'lalu nyata → menunggu → attach di dock bertanda debug', (
      tester,
    ) async {
      await start(tester);
      await pumpTab(tester);
      await noShell(tester);
      expect(
        find.textContaining('Tidak ada shell di image ini', findRichText: true),
        findsOneWidget,
      );
      expect(
        buttonIn(tester, const Key('kube.shell.debug')).label,
        'Jalankan container debug',
      );

      await tester.tap(find.byKey(const Key('kube.shell.debug')));
      await until(tester, find.byKey(const Key('kube.debug.dialog')), 'dialog');
      // Sasaran bawaan: container yang tadi dicoba.
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('kube.debug.image')))
            .controller!
            .text,
        'busybox:1.36',
      );
      await tester.tap(find.byKey(const Key('kube.debug.submit')));

      // Langkah 1 runner: konfirmasi aksi pengubah (Hati-hati, satu klik).
      await until(
        tester,
        find.byKey(const Key('kube.action.dialog')),
        'langkah 1',
      );
      expect(patches(), isEmpty);
      expect(find.textContaining('sampai pod dihapus'), findsWidgets);
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(
        tester,
        find.byKey(const Key('kube.action.dryRunOk')),
        'dry-run',
      );
      expect(patches().map((m) => m.dryRun), [true]);
      expect(
        api.channels.where((c) => c.uri.path.endsWith('/attach')),
        isEmpty,
      );
      await tester.tap(find.byKey(const Key('kube.action.confirm')));

      await pumpUntil(
        tester,
        () => tab.dock.items.whereType<ShellDockItem>().any((i) => i.debug),
        reason: 'shell debug di dock',
      );
      final item = tab.dock.items.whereType<ShellDockItem>().singleWhere(
        (i) => i.debug,
      );
      expect(item.container, startsWith('debugger-'));
      expect(item.title, 'Debug web-1-a · ${item.container}');
      expect(patches().map((m) => m.dryRun), [true, false]);
      final body = jsonDecode(patches().last.body) as Map;
      expect(body['metadata'], {'uid': 'uid-1'});
      expect((body['spec']['ephemeralContainers'] as List).single, {
        'name': item.container,
        'image': 'busybox:1.36',
        'targetContainerName': 'app',
        'stdin': true,
        'tty': true,
      });
      await pumpUntil(
        tester,
        () => api.channels.any((c) => c.uri.path.endsWith('/attach')),
        reason: 'attach',
      );
      final attach = api.channels.singleWhere(
        (c) => c.uri.path.endsWith('/attach'),
      );
      expect(attach.uri.queryParameters['container'], item.container);
      expect(attach.uri.queryParameters['tty'], 'true');
      await until(
        tester,
        find.byKey(const Key('kube.shell.debugTag')),
        'tanda debug',
      );

      // Tercatat: dry-run dan nyata, dengan nama container dan image.
      final lines = (await tester.runAsync(() => File(log.path).readAsLines()))!
          .map((l) => jsonDecode(l) as Map)
          .where((m) => m.containsKey('dryRun'))
          .toList();
      expect(lines.map((m) => m['dryRun']), containsAll([true, false]));
      for (final m in lines) {
        expect(m['verb'], 'patch');
        expect(m['name'], 'web-1-a');
        expect(m['detail'], contains('container=${item.container}'));
        expect(m['detail'], contains('image=busybox:1.36'));
      }
      await finish(tester);
    });

    testWidgets('Produksi: nama pod diketik untuk patch, lalu satu klik '
        'terpisah untuk shell; attach baru setelah klik itu', (tester) async {
      await start(tester);
      await pumpTab(tester, prefs: level('production'));
      await openDetail(tester);
      await tester.tap(find.byKey(const Key('kube.detail.debug')));
      await until(tester, find.byKey(const Key('kube.debug.dialog')), 'dialog');
      await tester.tap(find.byKey(const Key('kube.debug.submit')));
      await until(
        tester,
        find.byKey(const Key('kube.action.typedName')),
        'ketik nama',
      );
      await tester.enterText(
        find.byKey(const Key('kube.action.typedName')),
        'web-1-a',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(
        tester,
        find.byKey(const Key('kube.action.dryRunOk')),
        'dry-run',
      );
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(
        tester,
        find.byKey(const Key('kube.access.confirm')),
        'konfirmasi shell',
      );
      expect(patches().map((m) => m.dryRun), [true, false]);
      expect(find.text('Container debug'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('kube.access.dialog')),
          matching: find.textContaining(RegExp(r'^debugger-[a-z0-9]{5}$')),
        ),
        findsOneWidget,
      );
      expect(
        api.channels.where((c) => c.uri.path.endsWith('/attach')),
        isEmpty,
      );
      await tester.tap(find.byKey(const Key('kube.access.confirm')));
      await pumpUntil(
        tester,
        () => api.channels.any((c) => c.uri.path.endsWith('/attach')),
        reason: 'attach',
      );
      await finish(tester);
    });

    testWidgets('image diingat per cluster', (tester) async {
      await start(tester);
      await pumpTab(tester);
      await openDetail(tester);
      await tester.tap(find.byKey(const Key('kube.detail.debug')));
      await until(tester, find.byKey(const Key('kube.debug.dialog')), 'dialog');
      await tester.enterText(
        find.byKey(const Key('kube.debug.image')),
        'registry.local/alat:2',
      );
      await tester.tap(find.byKey(const Key('kube.debug.submit')));
      await until(
        tester,
        find.byKey(const Key('kube.action.dialog')),
        'langkah 1',
      );
      await tester.tap(find.byKey(const Key('kube.action.cancel')));
      await settle(tester);
      await pumpUntil(
        tester,
        () => !tab.shells.isDebugging(_pod()),
        reason: 'selesai',
      );
      await tester.tap(find.byKey(const Key('kube.detail.debug')));
      await until(
        tester,
        find.byKey(const Key('kube.debug.dialog')),
        'dialog lagi',
      );
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('kube.debug.image')))
            .controller!
            .text,
        'registry.local/alat:2',
      );
      expect(patches(), isEmpty);
      await tester.tap(find.byKey(const Key('kube.debug.cancel')));
      await settle(tester);
      await finish(tester);
    });

    testWidgets('mode hanya-baca global dinyalakan selagi dialog terbuka: '
        'Lanjut nonaktif dengan alasan', (tester) async {
      await start(tester);
      await pumpTab(tester);
      await openDetail(tester);
      await tester.tap(find.byKey(const Key('kube.detail.debug')));
      await until(tester, find.byKey(const Key('kube.debug.dialog')), 'dialog');
      FilledButton next() => tester.widget<FilledButton>(
        find.byKey(const Key('kube.debug.submit')),
      );
      expect(next().onPressed, isNotNull);
      await tester.runAsync(
        () => ProviderScope.containerOf(
          tester.element(find.byType(WorkspaceScreen)),
        ).read(globalReadOnlyProvider.notifier).set(true),
      );
      await tester.pump();
      expect(next().onPressed, isNull);
      expect(
        tester
            .widget<Text>(find.byKey(const Key('kube.debug.submit.status')))
            .data,
        allOf(startsWith('Tidak bisa dijalankan: '), contains('hanya-baca')),
      );
      await tester.tap(find.byKey(const Key('kube.debug.cancel')));
      await settle(tester);
      expect(patches(), isEmpty);
      await finish(tester);
    });

    /// Debug lewat tombol detail sampai permintaan nyata dikirim.
    Future<void> debugToReal(WidgetTester tester) async {
      await openDetail(tester);
      await tester.tap(find.byKey(const Key('kube.detail.debug')));
      await until(tester, find.byKey(const Key('kube.debug.dialog')), 'dialog');
      await tester.tap(find.byKey(const Key('kube.debug.submit')));
      await until(tester, find.byKey(const Key('kube.action.dialog')), 'izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(
        tester,
        find.byKey(const Key('kube.action.dryRunOk')),
        'dry-run',
      );
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
    }

    testWidgets('patch nyata tidak pasti dan container tidak terlihat di pod: '
        'disebut mungkin sudah ditambahkan dan tetap ada', (tester) async {
      await start(tester);
      await pumpTab(tester);
      api.dropMutationWhen = (m) => !m.dryRun;
      await debugToReal(tester);
      await until(tester, find.byKey(const Key('kube.action.result')), 'hasil');
      await tester.tap(find.byKey(const Key('kube.action.resultClose')));
      await until(
        tester,
        find.textContaining('mungkin sudah ditambahkan ke pod web-1-a'),
        'pesan',
      );
      expect(
        find.textContaining('tetap ada sampai pod dihapus'),
        findsOneWidget,
      );
      expect(
        api.channels.where((c) => c.uri.path.endsWith('/attach')),
        isEmpty,
      );
      await finish(tester);
    });

    testWidgets('patch nyata tidak pasti tetapi container ada di pod: lanjut '
        'menunggu lalu shell debug terbuka', (tester) async {
      await start(tester);
      await pumpTab(tester);
      api.dropMutationWhen = (m) {
        if (m.dryRun) return false;
        // Server sempat menerapkannya sebelum sambungan putus.
        final name =
            ((jsonDecode(m.body) as Map)['spec']['ephemeralContainers'] as List)
                .single['name'];
        // Salinan JSON: peta bertipe dinamis.
        final pod = jsonDecode(jsonEncode(_pod())) as Map<String, dynamic>;
        api.emit(
          FakeKubeApi.pods,
          pod
            ..['spec']['ephemeralContainers'] = [
              {'name': name, 'image': 'busybox:1.36'},
            ]
            ..['status']['ephemeralContainerStatuses'] = [
              {
                'name': name,
                'state': {'running': <String, dynamic>{}},
              },
            ],
        );
        return true;
      };
      await debugToReal(tester);
      bool docked() =>
          tab.dock.items.whereType<ShellDockItem>().any((i) => i.debug);
      await pumpUntil(
        tester,
        () =>
            docked() ||
            find.byKey(const Key('kube.action.result')).evaluate().isNotEmpty,
        reason: 'hasil atau shell',
      );
      if (!docked()) {
        await tester.tap(find.byKey(const Key('kube.action.resultClose')));
      }
      await pumpUntil(tester, docked, reason: 'shell debug di dock');
      expect(find.textContaining('mungkin sudah ditambahkan'), findsNothing);
      await finish(tester);
    });

    testWidgets('image gagal ditarik: pesan status tampil, shell tidak '
        'dibuka', (tester) async {
      await start(tester);
      api.ephemeralState = (_) => {
        'waiting': {
          'reason': 'ErrImagePull',
          'message':
              'failed to pull image: lookup registry.invalid: no such '
              'host',
        },
      };
      await pumpTab(tester);
      await openDetail(tester);
      await tester.tap(find.byKey(const Key('kube.detail.debug')));
      await until(tester, find.byKey(const Key('kube.debug.dialog')), 'dialog');
      await tester.tap(find.byKey(const Key('kube.debug.submit')));
      await until(
        tester,
        find.byKey(const Key('kube.action.dialog')),
        'langkah 1',
      );
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(
        tester,
        find.byKey(const Key('kube.action.dryRunOk')),
        'dry-run',
      );
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(tester, find.textContaining('ErrImagePull'), 'pesan');
      expect(find.textContaining('no such host'), findsOneWidget);
      expect(
        api.channels.where((c) => c.uri.path.endsWith('/attach')),
        isEmpty,
      );
      expect(tab.dock.items.whereType<ShellDockItem>(), isEmpty);
      await tester.pump(const Duration(seconds: 10));
      await finish(tester);
    });

    testWidgets('nonaktif dengan alasan: RBAC patch pods/ephemeralcontainers, '
        'lalu mode hanya-baca global', (tester) async {
      await start(tester);
      api.accessPolicy = (a) =>
          !(a['verb'] == 'patch' && a['subresource'] == 'ephemeralcontainers');
      await pumpTab(tester);
      await openDetail(tester);
      expect(
        await reasonOf(tester, const Key('kube.detail.debug')),
        'Butuh izin patch pods/ephemeralcontainers di namespace default.',
      );
      await tester.runAsync(
        () => ProviderScope.containerOf(
          tester.element(find.byType(WorkspaceScreen)),
        ).read(globalReadOnlyProvider.notifier).set(true),
      );
      await tester.pump();
      expect(
        await reasonOf(tester, const Key('kube.detail.debug')),
        contains('hanya-baca'),
      );
      expect(patches(), isEmpty);
      await finish(tester);
    });

    testWidgets('nonaktif dengan alasan: RBAC create/get pods/attach; diklik '
        'tetap memeriksa lagi dan tidak mengirim apa-apa', (tester) async {
      await start(tester);
      api.accessPolicy = (a) => a['subresource'] != 'attach';
      await pumpTab(tester);
      await openDetail(tester);
      expect(
        await reasonOf(tester, const Key('kube.detail.debug')),
        'Butuh izin create atau get pods/attach di namespace default.',
      );
      expect(
        buttonIn(tester, const Key('kube.detail.debug')).canRecheck,
        isTrue,
      );
      await tester.tap(find.byKey(const Key('kube.detail.debug')));
      await until(tester, find.textContaining('pods/attach'), 'pesan');
      expect(find.byKey(const Key('kube.debug.dialog')), findsNothing);
      expect(patches(), isEmpty);
      await tester.pump(const Duration(seconds: 10));
      await finish(tester);
    });

    /// Container debug di pod [name] yang sudah ditambahkan dijadikan berjalan.
    void runDebug(String name) {
      final o = api.object(FakeKubeApi.pods, 'default', name)!;
      final names = [
        for (final c in o['spec']['ephemeralContainers'] as List)
          (c as Map)['name'],
      ];
      (o['status'] as Map)['ephemeralContainerStatuses'] = [
        for (final n in names)
          {
            'name': n,
            'state': {'running': <String, dynamic>{}},
          },
      ];
      api.emit(FakeKubeApi.pods, o);
    }

    Future<void> throughRunner(WidgetTester tester, {bool prod = false}) async {
      await tester.tap(find.byKey(const Key('kube.debug.submit')));
      if (prod) {
        await until(
          tester,
          find.byKey(const Key('kube.action.typedName')),
          'ketik nama',
        );
        await tester.enterText(
          find.byKey(const Key('kube.action.typedName')),
          'web-1-a',
        );
        await tester.pump();
      } else {
        await until(
          tester,
          find.byKey(const Key('kube.action.dialog')),
          'langkah 1',
        );
      }
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(
        tester,
        find.byKey(const Key('kube.action.dryRunOk')),
        'dry-run',
      );
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await pumpUntil(
        tester,
        () => tab.shells.isWaitingForDebug(_pod()),
        reason: 'menunggu container',
      );
    }

    testWidgets('shell "tanpa shell" ditutup selagi menunggu: shell debug '
        'tetap masuk dock dan dikatakan', (tester) async {
      await start(tester);
      api.ephemeralState = (_) => {
        'waiting': {'reason': 'ContainerCreating'},
      };
      await pumpTab(tester);
      await noShell(tester);
      await tester.tap(find.byKey(const Key('kube.shell.debug')));
      await until(tester, find.byKey(const Key('kube.debug.dialog')), 'dialog');
      await throughRunner(tester);
      // Tampilan yang memulai (shell yang tanpa shell) ditutup.
      final dead = tab.dock.items.whereType<ShellDockItem>().single;
      tab.dock.close(dead);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const Key('kube.shell.debug')), findsNothing);
      runDebug('web-1-a');
      await pumpUntil(
        tester,
        () => tab.dock.items.whereType<ShellDockItem>().any((i) => i.debug),
        reason: 'shell debug di dock',
      );
      await until(
        tester,
        find.textContaining('Siap di dock: Debug web-1-a'),
        'pemberitahuan',
      );
      await pumpUntil(
        tester,
        () => api.channels.any((c) => c.uri.path.endsWith('/attach')),
        reason: 'attach',
      );
      await tester.pump(const Duration(seconds: 10));
      await finish(tester);
    });

    // T10: keputusan berubah selagi menunggu container berjalan. Patch-nya
    // sudah diterapkan, jadi pesannya harus menyebut container tetap ada.
    for (final (what, change, reason) in [
      (
        'mode hanya-baca global',
        (WidgetTester tester) => tester.runAsync(
          () => ProviderScope.containerOf(
            tester.element(find.byType(WorkspaceScreen)),
          ).read(globalReadOnlyProvider.notifier).set(true),
        ),
        'hanya-baca',
      ),
      (
        'tingkat dinaikkan ke Hanya-baca',
        (WidgetTester tester) async {
          final n = ProviderScope.containerOf(
            tester.element(find.byType(WorkspaceScreen)),
          ).read(clusterSettingsProvider.notifier);
          final s = n
              .forContext(tab.session.context)
              .copyWith(protection: ProtectionLevel.readOnly);
          await tester.runAsync(() => n.save(s));
        },
        'Hanya-baca',
      ),
    ]) {
      for (final closeView in [false, true]) {
        testWidgets('$what selagi menunggu'
            '${closeView ? ', tampilan pemicu ditutup' : ''}: shell tidak '
            'dibuka, pesan menyebut container tetap ada', (tester) async {
          await start(tester);
          api.ephemeralState = (_) => {
            'waiting': {'reason': 'ContainerCreating'},
          };
          await pumpTab(tester);
          await noShell(tester);
          await tester.tap(find.byKey(const Key('kube.shell.debug')));
          await until(
            tester,
            find.byKey(const Key('kube.debug.dialog')),
            'dialog',
          );
          await throughRunner(tester);
          await pumpUntil(
            tester,
            () => tab.shells.isWaitingForDebug(_pod()),
            reason: 'menunggu',
          );
          if (closeView) {
            final dead = tab.dock.items.whereType<ShellDockItem>().single;
            tab.dock.close(dead);
            await tester.pump(const Duration(milliseconds: 300));
          }
          await change(tester);
          await tester.pump();
          runDebug('web-1-a');
          await until(
            tester,
            find.textContaining('tetap ada di pod'),
            'pesan container tetap ada',
          );
          expect(find.textContaining(reason), findsWidgets);
          expect(
            tab.dock.items.whereType<ShellDockItem>().where((i) => i.debug),
            isEmpty,
          );
          expect(
            api.channels.where((c) => c.uri.path.endsWith('/attach')),
            isEmpty,
          );
          await tester.pump(const Duration(seconds: 10));
          await finish(tester);
        });
      }
    }

    testWidgets('Produksi, shell "tanpa shell" ditutup selagi menunggu: tidak '
        'ada tempat bertanya, jadi tidak di-attach, dan dikatakan bahwa '
        'container-nya tetap ada di pod', (tester) async {
      await start(tester);
      api.ephemeralState = (_) => {
        'waiting': {'reason': 'ContainerCreating'},
      };
      await pumpTab(tester, prefs: level('production'));
      await openDetail(tester);
      await tester.tap(find.byKey(const Key('kube.detail.shell')));
      await until(
        tester,
        find.byKey(const Key('kube.container.app')),
        'pemilih',
      );
      await tester.tap(find.byKey(const Key('kube.container.app')));
      await until(
        tester,
        find.byKey(const Key('kube.access.confirm')),
        'konfirmasi shell',
      );
      await tester.tap(find.byKey(const Key('kube.access.confirm')));
      await until(
        tester,
        find.byKey(const Key('kube.shell.debug')),
        'tawaran debug',
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const Key('kube.shell.debug')));
      await until(tester, find.byKey(const Key('kube.debug.dialog')), 'dialog');
      await throughRunner(tester, prod: true);
      final dead = tab.dock.items.whereType<ShellDockItem>().single;
      tab.dock.close(dead);
      await tester.pump(const Duration(milliseconds: 300));
      runDebug('web-1-a');
      await until(
        tester,
        find.textContaining(
          'sudah berjalan di pod web-1-a, tetapi shell-nya '
          'tidak dibuka',
        ),
        'pemberitahuan',
      );
      expect(
        find.textContaining('tetap ada di pod web-1-a sampai pod dihapus'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('kube.access.dialog')), findsNothing);
      expect(
        api.channels.where((c) => c.uri.path.endsWith('/attach')),
        isEmpty,
      );
      expect(tab.dock.items.whereType<ShellDockItem>(), isEmpty);
      await tester.pump(const Duration(seconds: 12));
      await finish(tester);
    });

    testWidgets('Produksi: klik shell dibatalkan setelah container berjalan → '
        'dikatakan bahwa container-nya tetap ada di pod', (tester) async {
      await start(tester);
      await pumpTab(tester, prefs: level('production'));
      await openDetail(tester);
      await tester.tap(find.byKey(const Key('kube.detail.debug')));
      await until(tester, find.byKey(const Key('kube.debug.dialog')), 'dialog');
      await tester.tap(find.byKey(const Key('kube.debug.submit')));
      await until(
        tester,
        find.byKey(const Key('kube.action.typedName')),
        'ketik nama',
      );
      await tester.enterText(
        find.byKey(const Key('kube.action.typedName')),
        'web-1-a',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(
        tester,
        find.byKey(const Key('kube.action.dryRunOk')),
        'dry-run',
      );
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(
        tester,
        find.byKey(const Key('kube.access.confirm')),
        'konfirmasi shell',
      );
      await tester.tap(find.text('Batal'));
      await until(
        tester,
        find.textContaining('tetap ada di pod web-1-a sampai pod dihapus'),
        'pemberitahuan',
      );
      expect(find.textContaining('sudah berjalan'), findsOneWidget);
      expect(
        api.channels.where((c) => c.uri.path.endsWith('/attach')),
        isEmpty,
      );
      await tester.pump(const Duration(seconds: 12));
      await finish(tester);
    });

    testWidgets('debug pod lain selagi yang pertama menunggu: yang pertama '
        'tetap selesai', (tester) async {
      await start(tester);
      api.emit(FakeKubeApi.pods, _pod(uid: 'uid-2', name: 'web-1-b'));
      api.ephemeralState = (_) => {
        'waiting': {'reason': 'ContainerCreating'},
      };
      await pumpTab(tester);
      await openDetail(tester);
      await tester.tap(find.byKey(const Key('kube.detail.debug')));
      await until(tester, find.byKey(const Key('kube.debug.dialog')), 'dialog');
      await throughRunner(tester);

      // Pod kedua: Debug dimulai (dialognya terbuka) selagi yang pertama
      // menunggu.
      await tester.tap(find.text('web-1-b'));
      await pumpUntil(
        tester,
        () =>
            find.byKey(const Key('kube.detail.debug')).evaluate().isNotEmpty &&
            find.text('web-1-b').evaluate().length > 1,
        reason: 'detail kedua',
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const Key('kube.detail.debug')));
      await until(
        tester,
        find.byKey(const Key('kube.debug.dialog')),
        'dialog kedua',
      );
      expect(
        tab.shells.isDebugging(_pod(uid: 'uid-2', name: 'web-1-b')),
        isTrue,
      );
      expect(tab.shells.isWaitingForDebug(_pod()), isTrue);

      runDebug('web-1-a');
      await pumpUntil(
        tester,
        () => tab.dock.items.whereType<ShellDockItem>().any(
          (i) => i.debug && i.pod == 'web-1-a',
        ),
        reason: 'shell debug pod pertama',
      );
      await tester.tap(find.byKey(const Key('kube.debug.cancel')));
      await settle(tester);
      await tester.pump(const Duration(seconds: 10));
      await finish(tester);
    });

    testWidgets('server di bawah 1.23: nonaktif dengan alasan', (tester) async {
      await start(tester);
      api.gitVersion = 'v1.22.9';
      await pumpTab(tester);
      await openDetail(tester);
      expect(
        await reasonOf(tester, const Key('kube.detail.debug')),
        contains('1.23'),
      );
      await finish(tester);
    });

    testWidgets('subresource tidak ada (404 saat dry-run): sesudahnya '
        'nonaktif dengan alasan', (tester) async {
      await start(tester);
      api.noEphemeralContainers = true;
      await pumpTab(tester);
      await openDetail(tester);
      await tester.tap(find.byKey(const Key('kube.detail.debug')));
      await until(tester, find.byKey(const Key('kube.debug.dialog')), 'dialog');
      await tester.tap(find.byKey(const Key('kube.debug.submit')));
      await until(
        tester,
        find.byKey(const Key('kube.action.dialog')),
        'langkah 1',
      );
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await until(tester, find.byKey(const Key('kube.action.result')), 'hasil');
      await tester.tap(find.byKey(const Key('kube.action.resultClose')));
      await settle(tester);
      expect(
        await reasonOf(tester, const Key('kube.detail.debug')),
        contains('ephemeralcontainers tidak ada'),
      );
      expect(patches().map((m) => m.dryRun), [true]);
      await finish(tester);
    });
  });
}
