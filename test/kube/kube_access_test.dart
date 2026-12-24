// Gerbang akses: tabel "Akses interaktif" spec 7.2 ditegakkan saat izin
// DIPAKAI, izin hanya sekali pakai, dan semuanya gugur saat server berganti.
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/settings/settings_providers.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_client.dart'
    show KubeResourceType, mutationTarget;
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';

const _interactive = [
  KubeAction.viewLogs,
  KubeAction.portForward,
  KubeAction.shell,
  KubeAction.kubectlTerminal,
];

final _denied = throwsA(isA<AccessDenied>());

void main() {
  var level = ProtectionLevel.careful;
  var global = false;
  var server = 'https://a.example:6443';
  var now = Duration.zero;
  late KubeAccess access;
  final asked = <AccessDecision>[];

  setUp(() {
    level = ProtectionLevel.careful;
    global = false;
    server = 'https://a.example:6443';
    now = Duration.zero;
    asked.clear();
    access = KubeAccess(
      level: () => level,
      globalReadOnly: () => global,
      routeIdentity: () => server,
      clock: () => now,
    );
  });

  Future<AccessGrant?> ask(KubeAction a, {bool answer = true}) =>
      access.request(
        a,
        target: 'default/api-0',
        confirm: (d) async {
          asked.add(d);
          return answer ? const Clicked() : null;
        },
      );
  Future<AccessGrant> grant([KubeAction a = KubeAction.shell]) async =>
      (await ask(a))!;

  test('recheck: hanya setelah dipakai, dan mengikuti keadaan terkini',
      () async {
    final g = await grant();
    expect(g.recheck, _denied);
    g.consume(KubeAction.shell);
    now = const Duration(minutes: 2); // login ulang boleh lama
    g.recheck();
    global = true;
    expect(g.recheck, _denied);
    global = false;
    g.recheck();
    server = 'https://b.example:6443';
    expect(g.recheck, _denied);

    server = 'https://a.example:6443';
    final lease = (await grant()).lease(KubeAction.shell);
    final issued = lease.issue()..consume(KubeAction.shell);
    issued.recheck();
    lease.revoke();
    expect(issued.recheck, _denied);
  });

  group('request mengikuti tabel 7.2', () {
    for (final a in _interactive) {
      test('Hati-hati: ${a.name} diizinkan tanpa dialog', () async {
        final g = await grant(a);
        expect(g.action, a);
        expect(g.target, 'default/api-0');
        expect(asked, isEmpty);
        g.consume(a);
      });

      for (final viaGlobal in [false, true]) {
        test('${viaGlobal ? 'global' : 'Hanya-baca'}: ${a.name}', () async {
          viaGlobal ? global = true : level = ProtectionLevel.readOnly;
          final ok = a == KubeAction.viewLogs || a == KubeAction.portForward;
          expect(await ask(a), ok ? isNotNull : isNull);
          expect(asked, isEmpty);
        });
      }
    }

    test('Produksi: log tanpa dialog', () async {
      level = ProtectionLevel.production;
      expect(await ask(KubeAction.viewLogs), isNotNull);
      expect(asked, isEmpty);
    });

    for (final a in _interactive.skip(1)) {
      test('Produksi: ${a.name} bertanya sekali', () async {
        level = ProtectionLevel.production;
        expect(await ask(a), isNotNull);
        expect(asked.single, isA<NeedsClick>());
        asked.clear();
        expect(await ask(a, answer: false), isNull);
        expect(asked, hasLength(1));
      });
    }

    // Mode hanya-baca global × tingkat × aksi: y = langsung, ? = satu
    // konfirmasi, - = ditolak. Urutan aksinya seperti [_interactive].
    const tables = {
      (false, ProtectionLevel.readOnly): 'yy--',
      (false, ProtectionLevel.careful): 'yyyy',
      (false, ProtectionLevel.production): 'y???',
      (true, ProtectionLevel.readOnly): 'yy--',
      (true, ProtectionLevel.careful): 'yy--',
      (true, ProtectionLevel.production): 'y?--',
    };
    tables.forEach((state, row) {
      for (final (i, a) in _interactive.indexed) {
        test('mode global ${state.$1}, ${state.$2.name}, ${a.name}: '
            '${row[i]}', () async {
          (global, level) = state;
          final g = await ask(a);
          expect(asked, hasLength(row[i] == '?' ? 1 : 0));
          expect(g, row[i] == '-' ? isNull : isNotNull);
          if (g == null) return;
          final lease = g.lease(a);
          g.recheck();
          lease.issue()
            ..consume(a)
            ..recheck();
          asked.clear();
          if (row[i] == '?') expect(await ask(a, answer: false), isNull);
        });
      }
    });

    test('mode global menyala atau mati: port-forward Produksi yang sudah '
        'disetujui tetap berlaku, yang baru ditanya lagi', () async {
      const a = KubeAction.portForward;
      level = ProtectionLevel.production;
      for (final on in [true, false]) {
        global = !on;
        asked.clear();
        final g = await grant(a);
        final lease = g.lease(a);
        global = on;
        access.refresh();
        g.recheck();
        lease.issue().consume(a);
        expect(lease.expired, isFalse);
        expect(access.inputAllowed(a), isTrue);
        expect(asked, hasLength(1));
        expect(await ask(a), isNotNull);
        expect(asked, hasLength(2));
      }
    });

    test('ketik nama: klik saja tidak memberi izin', () async {
      level = ProtectionLevel.production;
      for (final a in [KubeAction.mutate, KubeAction.destructive]) {
        expect(access.check(a, target: 'api'), isA<NeedsTypedName>());
        expect(await ask(a), isNull);
      }
      expect(asked, hasLength(2));
      expect(asked, everyElement(isA<NeedsTypedName>()));
    });
  });

  group('keputusan berubah selagi dialog terbuka', () {
    Future<AccessGrant?> during(KubeAction a, void Function() change) =>
        access.request(
          a,
          target: 't',
          confirm: (_) async {
            change();
            return const Clicked();
          },
        );

    test('jadi ditolak → null', () async {
      level = ProtectionLevel.production;
      expect(await during(KubeAction.shell, () => global = true), isNull);
    });

    test('jadi ketik nama → null', () async {
      expect(
        await during(
          KubeAction.mutate,
          () => level = ProtectionLevel.production,
        ),
        isNull,
      );
    });

    test('server berganti → null, walau sudah kembali', () async {
      level = ProtectionLevel.production;
      final a = server;
      expect(await during(KubeAction.shell, () => server = 'b'), isNull);
      server = a;
      expect(
        await during(KubeAction.shell, () {
          server = 'b';
          access.refresh();
          server = a;
          access.refresh();
        }),
        isNull,
      );
    });

    test('gerbang dibuang → null', () async {
      level = ProtectionLevel.production;
      expect(await during(KubeAction.shell, access.dispose), isNull);
    });
  });

  test('confirm melempar: galatnya diteruskan, tanpa izin', () async {
    level = ProtectionLevel.production;
    await expectLater(
      access.request(
        KubeAction.shell,
        target: 't',
        confirm: (_) async => throw StateError('dialog gagal'),
      ),
      throwsStateError,
    );
    expect(await ask(KubeAction.shell), isNotNull);
  });

  test('dua permintaan bersamaan: jawabannya tidak tertukar', () async {
    level = ProtectionLevel.production;
    final answers = [
      Completer<Confirmation?>(),
      Completer<Confirmation?>(),
      Completer<Confirmation?>(),
    ];
    final targets = ['a', 'b', 'c'];
    final results = [
      for (var i = 0; i < 3; i++)
        access.request(
          KubeAction.shell,
          target: targets[i],
          confirm: (_) => answers[i].future,
        ),
    ];
    answers[1].complete(null);
    expect(await results[1], isNull);
    answers[0].complete(const Clicked());
    final a = (await results[0])!;
    expect(a.target, 'a');
    a.consume(KubeAction.shell);
    global = true;
    answers[2].complete(const Clicked());
    expect(await results[2], isNull);
  });

  group('AccessGrant', () {
    // consume dan lease memeriksa hal yang sama.
    final uses = <String, void Function(AccessGrant, KubeAction)>{
      'consume': (g, a) => g.consume(a),
      'lease': (g, a) => g.lease(a),
    };
    uses.forEach((name, use) {
      test('$name: hanya sekali', () async {
        final g = await grant();
        use(g, KubeAction.shell);
        expect(() => g.consume(KubeAction.shell), _denied);
        expect(() => g.lease(KubeAction.shell), _denied);
      });

      test('$name: aksi lain ditolak', () async {
        final g = await grant();
        expect(() => use(g, KubeAction.portForward), _denied);
      });

      test('$name: berlaku 30 detik', () async {
        final g = await grant();
        final late = await grant();
        now += const Duration(seconds: 30);
        use(g, KubeAction.shell);
        now += const Duration(seconds: 1);
        expect(() => use(late, KubeAction.shell), _denied);
      });

      test('$name: mode global menyala sesudah izin keluar', () async {
        final g = await grant();
        global = true; // tanpa refresh(): dihitung saat dipakai
        expect(
          () => use(g, KubeAction.shell),
          throwsA(
            isA<AccessDenied>().having(
              (e) => '$e',
              'alasan',
              contains('hanya-baca global'),
            ),
          ),
        );
      });

      test('$name: server berganti, termasuk yang kembali lagi', () async {
        final g = await grant();
        final a = server;
        server = 'b';
        expect(() => use(g, KubeAction.shell), _denied);
        server = a;
        expect(() => use(g, KubeAction.shell), _denied);
      });

      test('$name: server berganti selagi ditolak, lalu kembali', () async {
        final g = await grant();
        final a = server;
        server = 'b';
        global = true;
        expect(() => use(g, KubeAction.shell), _denied);
        server = a;
        global = false;
        expect(() => use(g, KubeAction.shell), _denied);
      });

      test('$name: gerbang dibuang', () async {
        final g = await grant();
        access.dispose();
        expect(() => use(g, KubeAction.shell), _denied);
      });
    });
  });

  group('AccessLease', () {
    test('satu persetujuan untuk banyak izin sekali pakai', () async {
      level = ProtectionLevel.production;
      final l = (await grant(
        KubeAction.portForward,
      )).lease(KubeAction.portForward);
      expect(l.action, KubeAction.portForward);
      expect(l.target, 'default/api-0');
      now += const Duration(hours: 2);
      for (var i = 0; i < 3; i++) {
        final g = l.issue();
        expect(g.target, 'default/api-0');
        expect(() => g.consume(KubeAction.shell), _denied);
        g.consume(KubeAction.portForward);
        expect(() => g.consume(KubeAction.portForward), _denied);
      }
      expect(asked, hasLength(1));
    });

    test('Hati-hati → Produksi tetap berlaku; ditolak memblokir sementara',
        () async {
      final l = (await grant()).lease(KubeAction.shell);
      level = ProtectionLevel.production;
      l.issue().consume(KubeAction.shell);
      global = true;
      expect(l.issue, _denied);
      expect(access.inputAllowed(KubeAction.shell), isFalse);
      global = false;
      l.issue().consume(KubeAction.shell);
      expect(access.inputAllowed(KubeAction.shell), isTrue);
    });

    test('izin dari sewa tidak bisa menjadi sewa baru', () async {
      final parent = (await grant()).lease(KubeAction.shell);
      AccessLease? child;
      expect(() => child = parent.issue().lease(KubeAction.shell), _denied);
      parent.revoke();
      expect(child, isNull);
      expect(parent.issue, _denied);
    });

    test('butuh ketik nama sesudah izin keluar → izin dan sewa berhenti',
        () async {
      for (final a in [KubeAction.mutate, KubeAction.destructive]) {
        level = ProtectionLevel.careful;
        final g = await grant(a);
        final unused = await grant(a);
        final l = g.lease(a);
        level = ProtectionLevel.production;
        expect(() => unused.consume(a), _denied);
        expect(() => unused.lease(a), _denied);
        expect(l.issue, _denied);
      }
    });

    test('revoke mengakhiri sewa dan izin yang belum dipakai', () async {
      final l = (await grant()).lease(KubeAction.shell);
      final g = l.issue();
      l.revoke();
      expect(l.issue, _denied);
      expect(() => g.consume(KubeAction.shell), _denied);
      expect(() => g.lease(KubeAction.shell), _denied);
    });

    test('server berganti: gugur selamanya', () async {
      final l = (await grant()).lease(KubeAction.shell);
      final a = server;
      server = 'b';
      access.refresh();
      server = a;
      access.refresh();
      expect(l.issue, _denied);
      // Izin baru untuk server sekarang tetap bisa diminta.
      (await grant()).lease(KubeAction.shell).issue();
    });

    test('gerbang dibuang: gugur', () async {
      final l = (await grant()).lease(KubeAction.shell);
      access.dispose();
      expect(l.issue, _denied);
      expect(access.inputAllowed(KubeAction.viewLogs), isFalse);
    });
  });

  test('inputAllowed memberi tahu saat mode global menyala lalu mati', () {
    final seen = <bool>[];
    access.addListener(() => seen.add(access.inputAllowed(KubeAction.shell)));
    access.refresh();
    expect(seen, isEmpty, reason: 'tidak ada yang berubah');
    global = true;
    expect(access.inputAllowed(KubeAction.shell), isFalse);
    access.refresh();
    access.refresh();
    global = false;
    access.refresh();
    expect(seen, [false, true]);
    level = ProtectionLevel.production;
    access.refresh();
    server = 'b';
    access.check(KubeAction.shell); // pemeriksaan tidak menelan pemberitahuan
    access.refresh();
    expect(seen, hasLength(4));
  });

  group('aksi pengubah', () {
    const pods = KubeResourceType(
      group: '',
      version: 'v1',
      kind: 'Pod',
      plural: 'pods',
      namespaced: true,
    );
    const deployments = KubeResourceType(
      group: 'apps',
      version: 'v1',
      kind: 'Deployment',
      plural: 'deployments',
      namespaced: true,
    );
    const nodes = KubeResourceType(
      group: '',
      version: 'v1',
      kind: 'Node',
      plural: 'nodes',
      namespaced: false,
    );
    final api0 = mutationTarget('delete', pods, namespace: 'shop', name: 'api-0');
    final api1 = mutationTarget('delete', pods, namespace: 'shop', name: 'api-1');

    Future<AccessGrant?> answer(
      KubeAction a,
      String target,
      Confirmation? reply, {
      String? typedName,
      void Function()? during,
    }) => access.request(
      a,
      target: target,
      typedName: typedName,
      confirm: (d) async {
        asked.add(d);
        during?.call();
        return reply;
      },
    );

    test('confirmName: di Produksi yang diketik nama itu, bukan nama objek '
        'target; dicatat di izin dan ditegakkan saat dipakai', () async {
      level = ProtectionLevel.production;
      const jobs = KubeResourceType(
        group: 'batch',
        version: 'v1',
        kind: 'Job',
        plural: 'jobs',
        namespaced: true,
      );
      final job = mutationTarget(
        'create',
        jobs,
        namespace: 'shop',
        name: 'backup-manual-x1y2z',
      );
      expect(
        access.check(KubeAction.mutate, target: job, confirmName: 'backup'),
        isA<NeedsTypedName>().having((d) => d.expected, 'expected', 'backup'),
      );
      // Nama Job-nya sendiri tidak diterima.
      final wrong = await access.request(
        KubeAction.mutate,
        target: job,
        typedName: 'backup',
        confirmName: 'backup',
        confirm: (_) async => const TypedName('backup-manual-x1y2z'),
      );
      expect(wrong, isNull);
      final g = await access.request(
        KubeAction.mutate,
        target: job,
        typedName: 'backup',
        confirmName: 'backup',
        confirm: (d) async {
          asked.add(d);
          return const TypedName('backup');
        },
      );
      expect((asked.single as NeedsTypedName).expected, 'backup');
      expect(g, isNotNull);
      expect((g!.typedName, g.confirmName), ('backup', 'backup'));
      g.consume(KubeAction.mutate);
      g.recheck();
      // typedName yang tidak sama dengan confirmName: tanpa bertanya.
      expect(
        await access.request(
          KubeAction.mutate,
          target: job,
          typedName: 'backup-manual-x1y2z',
          confirmName: 'backup',
          confirm: (_) async => fail('tidak boleh bertanya'),
        ),
        isNull,
      );
    });

    group('mutationTarget', () {
      test('format tetap: verb, grup/versi/resource/subresource, '
          'namespace/nama', () {
        expect(api0, 'delete /v1/pods/ shop/api-0');
        expect(
          mutationTarget(
            'patch',
            deployments,
            namespace: 'shop',
            name: 'api',
            subresource: 'scale',
          ),
          'patch apps/v1/deployments/scale shop/api',
        );
        expect(
          mutationTarget('patch', nodes, name: 'k3d-hegilab-agent-1'),
          'patch /v1/nodes/ /k3d-hegilab-agent-1',
        );
      });

      test('setiap bagian membedakan target', () {
        final all = {
          api0,
          api1,
          mutationTarget('patch', pods, namespace: 'shop', name: 'api-0'),
          mutationTarget('delete', pods, namespace: 'shop2', name: 'api-0'),
          mutationTarget('delete', deployments, namespace: 'shop', name: 'api-0'),
          mutationTarget(
            'delete',
            const KubeResourceType(
              group: 'apps',
              version: 'v1beta1',
              kind: 'Deployment',
              plural: 'deployments',
              namespaced: true,
            ),
            namespace: 'shop',
            name: 'api-0',
          ),
          mutationTarget(
            'delete',
            pods,
            namespace: 'shop',
            name: 'api-0',
            subresource: 'eviction',
          ),
          // Garis miring dan spasi di nama tidak bisa menggeser bagian lain.
          mutationTarget('delete', pods, namespace: 'shop', name: 'a/b c'),
          mutationTarget('delete', pods, namespace: 'shop/a', name: 'b c'),
        };
        expect(all, hasLength(9));
        expect(
          mutationTarget('delete', pods, namespace: 'shop', name: 'a/b c'),
          'delete /v1/pods/ shop/a%2Fb%20c',
        );
      });

      test('masukan yang tidak sah ditolak', () {
        for (final make in <void Function()>[
          () => mutationTarget('delete', pods, name: 'api-0'),
          () => mutationTarget('delete', pods, namespace: '', name: 'api-0'),
          () => mutationTarget('patch', nodes, namespace: 'shop', name: 'n'),
          () => mutationTarget('delete', pods, namespace: 'shop', name: ''),
          () => mutationTarget('delete', pods, namespace: 'shop', name: '..'),
          () => mutationTarget('', pods, namespace: 'shop', name: 'api-0'),
          () => mutationTarget('DELETE', pods, namespace: 'shop', name: 'a'),
          () => mutationTarget('del ete', pods, namespace: 'shop', name: 'a'),
          () => mutationTarget(
            'patch',
            pods,
            namespace: 'shop',
            name: 'api-0',
            subresource: '',
          ),
        ]) {
          expect(make, throwsArgumentError);
        }
      });

      test('Produksi: yang diketik hanya nama objeknya', () {
        level = ProtectionLevel.production;
        final d = access.check(
          KubeAction.mutate,
          target: mutationTarget('delete', pods, namespace: 'shop', name: 'a/b c'),
        );
        expect((d as NeedsTypedName).expected, 'a/b c');
        expect(
          (access.check(KubeAction.destructive, target: api0) as NeedsTypedName)
              .expected,
          'api-0',
        );
      });
    });

    group('Produksi: ketik nama', () {
      setUp(() => level = ProtectionLevel.production);

      for (final a in [KubeAction.mutate, KubeAction.destructive]) {
        test('${a.name}: nama yang tepat → izin yang mencatatnya', () async {
          final g = (await answer(a, api0, const TypedName('api-0')))!;
          expect(asked.single, isA<NeedsTypedName>());
          expect((asked.single as NeedsTypedName).expected, 'api-0');
          expect(g.action, a);
          expect(g.target, api0);
          expect(g.typedName, 'api-0');
          g
            ..consume(a)
            ..recheck();
        });
      }

      test('target polos (bukan mutationTarget): seluruh target diketik',
          () async {
        final g = (await answer(
          KubeAction.mutate,
          'api-0',
          const TypedName('api-0'),
        ))!;
        expect(g.typedName, 'api-0');
        g.consume(KubeAction.mutate);
      });

      for (final wrong in [
        'api-1',
        'api-0 ',
        ' api-0',
        'API-0',
        'Api-0',
        'api-0\n',
        '',
        'delete /v1/pods/ shop/api-0',
      ]) {
        test('teks ${wrong.codeUnits} tidak cocok → null', () async {
          expect(
            await answer(KubeAction.destructive, api0, TypedName(wrong)),
            isNull,
          );
        });
      }

      test('klik saja atau batal → null', () async {
        expect(await answer(KubeAction.mutate, api0, const Clicked()), isNull);
        expect(await answer(KubeAction.mutate, api0, null), isNull);
      });

      test('nama untuk api-0 tidak berlaku untuk api-1', () async {
        expect(
          await answer(KubeAction.destructive, api1, const TypedName('api-0')),
          isNull,
        );
      });

      test('typedName pemanggil berbeda dengan nama target → null tanpa '
          'bertanya', () async {
        expect(
          await answer(
            KubeAction.destructive,
            api1,
            const TypedName('api-0'),
            typedName: 'api-0',
          ),
          isNull,
        );
        expect(asked, isEmpty);
        final g = await answer(
          KubeAction.destructive,
          api0,
          const TypedName('api-0'),
          typedName: 'api-0',
        );
        expect(g?.typedName, 'api-0');
      });

      test('mode global menyala setelah izin keluar → consume dan recheck '
          'melempar', () async {
        final g = (await answer(KubeAction.mutate, api0, const TypedName('api-0')))!;
        final used = (await answer(
          KubeAction.mutate,
          api0,
          const TypedName('api-0'),
        ))!..consume(KubeAction.mutate);
        global = true;
        expect(() => g.consume(KubeAction.mutate), _denied);
        expect(used.recheck, _denied);
      });

      test('server berganti selagi dialog → null', () async {
        expect(
          await answer(
            KubeAction.destructive,
            api0,
            const TypedName('api-0'),
            during: () => server = 'https://b.example:6443',
          ),
          isNull,
        );
      });

      test('mode global menyala selagi dialog → null', () async {
        expect(
          await answer(
            KubeAction.destructive,
            api0,
            const TypedName('api-0'),
            during: () => global = true,
          ),
          isNull,
        );
      });

      test('tingkat turun ke Hati-hati selagi dialog: nama yang diketik '
          'tetap persetujuan', () async {
        final g = await answer(
          KubeAction.destructive,
          api0,
          const TypedName('api-0'),
          during: () => level = ProtectionLevel.careful,
        );
        expect(g?.typedName, 'api-0');
        g!.consume(KubeAction.destructive);
      });

      test('sewa dari izin ketik nama tetap berlaku di Produksi', () async {
        final l = (await answer(
          KubeAction.mutate,
          api0,
          const TypedName('api-0'),
        ))!.lease(KubeAction.mutate);
        final g = l.issue();
        expect(g.typedName, 'api-0');
        g.consume(KubeAction.mutate);
      });
    });

    group('Hati-hati', () {
      test('destruktif: konfirmasi tegas; pengubah: konfirmasi biasa',
          () async {
        final d = (await answer(KubeAction.destructive, api0, const Clicked()))!;
        expect((asked.single as NeedsClick).strict, isTrue);
        expect(d.typedName, isNull);
        d.consume(KubeAction.destructive);
        asked.clear();
        (await answer(KubeAction.mutate, api0, const Clicked()))!
            .consume(KubeAction.mutate);
        expect((asked.single as NeedsClick).strict, isFalse);
        expect(await answer(KubeAction.mutate, api0, null), isNull);
      });

      test('izin tanpa nama diketik ditolak setelah tingkat naik ke '
          'Produksi', () async {
        for (final a in [KubeAction.mutate, KubeAction.destructive]) {
          level = ProtectionLevel.careful;
          final unused = (await answer(a, api0, const Clicked()))!;
          final used = (await answer(a, api0, const Clicked()))!..consume(a);
          final l = (await answer(a, api0, const Clicked()))!.lease(a);
          level = ProtectionLevel.production;
          expect(() => unused.consume(a), _denied);
          expect(used.recheck, _denied);
          expect(l.issue, _denied);
        }
      });

      test('nama diketik di Hati-hati yang salah tidak lolos di Produksi',
          () async {
        final wrong = (await answer(
          KubeAction.destructive,
          api0,
          const TypedName('api-1'),
        ))!;
        expect(wrong.typedName, isNull);
        final right = (await answer(
          KubeAction.destructive,
          api0,
          const TypedName('api-0'),
        ))!;
        level = ProtectionLevel.production;
        expect(() => wrong.consume(KubeAction.destructive), _denied);
        right.consume(KubeAction.destructive);
      });
    });

    test('Hanya-baca: tidak bertanya, tidak ada izin', () async {
      level = ProtectionLevel.readOnly;
      for (final a in [KubeAction.mutate, KubeAction.destructive]) {
        expect(await answer(a, api0, const TypedName('api-0')), isNull);
      }
      expect(asked, isEmpty);
    });
  });

  group('ClusterTab', () {
    setUpAll(useRealHttpForFakeApi);

    late FakeKubeApi api;
    late SharedPreferences prefs;
    late ClusterSession s;
    late ClusterTab tab;
    ProviderContainer? container;

    /// Sesi yang membaca pengaturan tersimpan di setiap sambungan, seperti
    /// di workspace.
    Future<void> open(WidgetTester tester) async {
      container = null;
      SharedPreferences.setMockInitialValues({});
      await tester.runAsync(() async {
        api = await FakeKubeApi.start();
        prefs = await SharedPreferences.getInstance();
      });
      seedLab(api);
      final ctx = fakeContext(api, namespace: 'team-a');
      s = ClusterSession(
        ctx,
        ClusterSettings(contextKey: ctx.key),
        currentSettings: (c) =>
            container
                ?.read(clusterSettingsProvider.notifier)
                .forContext(c) ??
            ClusterSettings(contextKey: c.key),
        openSsh: (_, _) async => throw StateError('tidak ada SSH di tes'),
        environment: () async => const {},
        dialer: (_, _) => directDialer(),
      );
      tab = ClusterTab(s);
    }

    Future<void> show(WidgetTester tester, Widget body, {Widget? bar}) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(prefs),
            kubeconfigLoaderProvider.overrideWithValue(
              (_) async => const KubeconfigLoad(),
            ),
            kubeEnvironmentProvider.overrideWithValue(() async => const {}),
          ],
          child: MaterialApp(
            theme: AppTheme.dark,
            home: Scaffold(
              body: Column(
                children: [
                  ?bar,
                  Expanded(child: body),
                ],
              ),
            ),
          ),
        ),
      );
      container = ProviderScope.containerOf(
        tester.element(find.byType(Scaffold).first),
      );
    }

    Future<void> save(ClusterSettings v) =>
        container!.read(clusterSettingsProvider.notifier).save(v);

    Future<AccessLease> lease() async => (await tab.access.request(
      KubeAction.portForward,
      target: 't',
      confirm: (_) async => const Clicked(),
    ))!.lease(KubeAction.portForward);

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      tab.dispose();
      await pumpUntil(tester, () => api.openConnections == 0, reason: 'tutup');
      await tester.runAsync(api.close);
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('tertutup penuh sebelum digambar; pendengar di luar isi tab '
        'diberi tahu tanpa mengganggu build', (tester) async {
      await open(tester);
      final gate = tab.access;
      for (final a in KubeAction.values) {
        expect(gate.check(a, target: 't'), isA<Denied>(), reason: a.name);
        expect(gate.inputAllowed(a), isFalse, reason: a.name);
      }
      final bar = ListenableBuilder(
        listenable: gate,
        builder: (_, _) =>
            Text(gate.inputAllowed(KubeAction.shell) ? 'buka' : 'kunci'),
      );
      await show(tester, const SizedBox(), bar: bar);
      expect(find.text('kunci'), findsOneWidget);
      await show(tester, Builder(builder: tab.build), bar: bar);
      expect(tester.takeException(), isNull);
      await tester.pump();
      expect(find.text('buka'), findsOneWidget);
      await close(tester);
    });

    testWidgets('dibuka pertama kali: server tercatat sebelum ada aksi, '
        'pengaturan lain tetap bawaan', (tester) async {
      await open(tester);
      final key = 'kube.cluster.${Uri.encodeComponent(s.context.key)}';
      expect(prefs.getString(key), isNull);
      await show(tester, Builder(builder: tab.build));
      await tester.pump();
      final repo = container!.read(clusterSettingsRepositoryProvider);
      final saved = repo.forContext(s.context);
      expect(saved.server, kubeServerIdentity(s.context.cluster.server));
      expect(saved.protection, ProtectionLevel.careful);
      expect(saved.serverChanged, isFalse);
      await close(tester);
    });

    testWidgets('mengikuti pengaturan dan mode global, juga saat tab tidak '
        'tampil', (tester) async {
      await open(tester);
      final gate = tab.access;
      await show(tester, Builder(builder: tab.build));
      await pumpUntil(tester, () => s.connected, reason: 'tersambung');
      expect(gate.inputAllowed(KubeAction.shell), isTrue);
      await show(tester, const SizedBox());
      var notified = 0;
      gate.addListener(() => notified++);

      unawaited(container!.read(globalReadOnlyProvider.notifier).set(true));
      expect(notified, 1, reason: 'terkunci seketika, tanpa menunggu bingkai');
      expect(gate.inputAllowed(KubeAction.shell), isFalse);
      await container!.read(globalReadOnlyProvider.notifier).set(false);
      expect(notified, 2);
      await save(
        ClusterSettings(
          contextKey: s.context.key,
          protection: ProtectionLevel.production,
        ),
      );
      expect(notified, 3);
      expect(gate.check(KubeAction.shell), isA<NeedsClick>());

      final last = await lease();
      await close(tester);
      expect(last.issue, _denied);
    });

    testWidgets('sewa terikat pada server dan jalur yang dipakai sesi', (
      tester,
    ) async {
      await open(tester);
      await show(tester, Builder(builder: tab.build));
      await pumpUntil(tester, () => s.connected, reason: 'tersambung');
      final ctx = s.context;
      final direct = ClusterSettings(contextKey: ctx.key);

      // Server lain, walau langsung kembali.
      var l = await lease();
      unawaited(s.connectTo(ctx));
      l.issue(); // jalur yang sama
      unawaited(
        s.connectTo(
          KubeContext(
            name: ctx.name,
            cluster: KubeCluster(
              name: ctx.cluster.name,
              server: ctx.cluster.server.replace(path: '/lain'),
            ),
            user: ctx.user,
            namespace: ctx.namespace,
            sourcePath: ctx.sourcePath,
          ),
        ),
      );
      unawaited(s.connectTo(ctx));
      expect(l.issue, _denied);

      // Tiap perubahan jalur baru berlaku saat sesi menyambung ulang.
      for (final next in [
        direct.copyWith(sshHostId: 'bastion-1'),
        direct.copyWith(sshHostId: 'bastion-2'),
        direct.copyWith(
          sshHostId: 'bastion-2',
          apiServerViaBastion: '10.0.0.5:6443',
        ),
        direct,
      ]) {
        l = await lease();
        await save(next);
        l.issue(); // tersimpan, belum dipakai
        unawaited(s.connectTo(ctx));
        expect(l.issue, _denied, reason: '${next.toJson()}');
        final again = await lease();
        unawaited(s.connectTo(ctx));
        again.issue();
      }

      // Alamat lewat bastion tanpa bastion tidak dipakai: bukan jalur lain.
      l = await lease();
      await save(direct.copyWith(apiServerViaBastion: '10.0.0.5:6443'));
      unawaited(s.connectTo(ctx));
      l.issue();
      await close(tester);
    });
  });
}
