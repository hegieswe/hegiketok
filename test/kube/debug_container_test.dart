// Container debug ephemeral (spec 7.3 Shell, §12): spec patch-nya (strategic
// merge patch ke subresource `ephemeralcontainers`, berkunci uid, aksi
// pengubah dengan nama pod yang diketik di Produksi), nama container yang
// unik, image diingat per cluster, menunggu container berjalan (batas,
// image gagal ditarik, berhenti), `KubeClient.openAttach` (izin `shell`
// untuk container debug, bukan izin pengubah), dan `ExecSession` mode
// attach. Semua lalu lintas ke FakeKubeApi di 127.0.0.1.
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/action_runner.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/debug_container.dart';
import 'package:nexus_term/src/kube/exec_session.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_channel.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_kube_api.dart';

const _podPath = '/api/v1/namespaces/shop/pods/api-0';

Map<String, dynamic> _pod({
  String uid = 'uid-1',
  List<String> containers = const ['app', 'sidecar'],
  List<Map<String, dynamic>> ephemeral = const [],
  List<Map<String, dynamic>> ephemeralStatuses = const [],
}) => {
  'metadata': {
    'name': 'api-0',
    'namespace': 'shop',
    'uid': uid,
    'resourceVersion': '7',
  },
  'spec': {
    'containers': [
      for (final c in containers) {'name': c, 'image': 'contoh/$c:1'},
    ],
    if (ephemeral.isNotEmpty) 'ephemeralContainers': ephemeral,
  },
  'status': {
    'phase': 'Running',
    'containerStatuses': [
      for (final c in containers)
        {
          'name': c,
          'state': {'running': <String, dynamic>{}},
        },
    ],
    if (ephemeralStatuses.isNotEmpty)
      'ephemeralContainerStatuses': ephemeralStatuses,
  },
};

Future<void> _until(bool Function() cond, String what) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > const Duration(seconds: 10)) fail('Menunggu $what');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  group('debugSpec', () {
    test('strategic merge patch ke ephemeralcontainers, berkunci uid, '
        'tanpa command (bawaan image)', () {
      final spec = debugSpec(
        _pod(),
        image: 'busybox:1.36',
        targetContainer: 'app',
        name: 'debugger-x7k2p',
      );
      expect(spec.action, KubeAction.mutate);
      expect(spec.verb, 'patch');
      expect(spec.type.plural, 'pods');
      expect(spec.type.group, '');
      expect(spec.namespace, 'shop');
      // Yang diketik di Produksi: nama pod.
      expect(spec.name, 'api-0');
      final r = spec.build();
      expect(r.method, 'PATCH');
      expect(r.subresource, 'ephemeralcontainers');
      expect(r.patch, PatchKind.strategic);
      expect(jsonDecode(r.bodyText!), {
        'metadata': {'uid': 'uid-1'},
        'spec': {
          'ephemeralContainers': [
            {
              'name': 'debugger-x7k2p',
              'image': 'busybox:1.36',
              'targetContainerName': 'app',
              'stdin': true,
              'tty': true,
            },
          ],
        },
      });
      expect(
        mutationTarget(
          r.verb,
          r.type,
          namespace: 'shop',
          name: 'api-0',
          subresource: 'ephemeralcontainers',
        ),
        'patch /v1/pods/ephemeralcontainers shop/api-0',
      );
    });

    test('tanpa container sasaran: tidak ada targetContainerName', () {
      final r = debugSpec(
        _pod(),
        image: 'busybox:1.36',
        name: 'debugger-aaaaa',
      ).build();
      final c =
          (jsonDecode(r.bodyText!)['spec']['ephemeralContainers'] as List)
                  .single
              as Map;
      expect(c.containsKey('targetContainerName'), isFalse);
      expect(c.containsKey('command'), isFalse);
    });

    test('dialog menyebut container debug tetap ada sampai pod dihapus, dan '
        'image, sasaran, serta log container', () {
      final spec = debugSpec(
        _pod(),
        image: 'busybox:1.36',
        targetContainer: 'app',
        name: 'debugger-x7k2p',
      );
      final all = [spec.title, spec.summary, ...spec.details].join('\n');
      expect(all, contains('sampai pod dihapus'));
      expect(all, contains('busybox:1.36'));
      expect(all, contains('app'));
      expect(all, contains('debugger-x7k2p'));
      expect(spec.logNote, contains('debugger-x7k2p'));
      expect(spec.logNote, contains('busybox:1.36'));
    });

    test('tanpa uid, image tidak sah, sasaran tak dikenal, atau nama sudah '
        'dipakai: build() menolak', () {
      final noUid = _pod()
        ..['metadata'] = {'name': 'api-0', 'namespace': 'shop'};
      expect(
        () =>
            debugSpec(noUid, image: 'busybox:1.36', name: 'debugger-a').build(),
        throwsArgumentError,
      );
      for (final bad in ['', ' busybox', 'busy box:1', 'a\nb']) {
        expect(
          () => debugSpec(_pod(), image: bad, name: 'debugger-a').build(),
          throwsArgumentError,
          reason: bad,
        );
      }
      expect(
        () => debugSpec(
          _pod(),
          image: 'busybox:1.36',
          targetContainer: 'tidak-ada',
          name: 'debugger-a',
        ).build(),
        throwsArgumentError,
      );
      expect(
        () => debugSpec(_pod(), image: 'busybox:1.36', name: 'sidecar').build(),
        throwsArgumentError,
      );
    });
  });

  test('image dengan nama pengguna atau sandi ditolak; digest boleh', () {
    for (final bad in [
      'user:pass@registry.local/alat:1',
      'user@registry.local/alat',
      'busybox@latest',
    ]) {
      final why = checkDebugImage(bad);
      expect(why, contains('nama pengguna atau sandi'), reason: bad);
      expect(why, isNot(contains('pass')), reason: bad);
    }
    expect(
      checkDebugImage('busybox@sha256:${'a' * 64}'),
      isNull,
    );
    expect(
      checkDebugImage('registry.local:5000/alat/debug:1@sha256:${'0' * 64}'),
      isNull,
    );
  });

  group('nama container debug', () {
    test('debugger-<5 huruf>, unik terhadap semua container pod', () {
      final pod = _pod(
        ephemeral: [
          {'name': 'debugger-bbbbb', 'image': 'busybox:1.36'},
        ],
      );
      // Random yang selalu memberi 0 → "bbbbb" dulu, lalu harus mencoba lagi.
      final picks = <int>[0, 0, 0, 0, 0, 1, 1, 1, 1, 1];
      final r = _Scripted(picks);
      final name = newDebugContainerName(pod, r);
      expect(name, startsWith('debugger-'));
      expect(name, isNot('debugger-bbbbb'));
      expect(name, hasLength('debugger-'.length + 5));
      expect(
        podContainerNames(pod),
        containsAll(['app', 'sidecar', 'debugger-bbbbb']),
      );
    });

    test('sasaran: container biasa saja', () {
      expect(debugTargets(_pod()), ['app', 'sidecar']);
    });
  });

  group('dukungan server', () {
    test('Kubernetes di bawah 1.23: nonaktif dengan alasan', () {
      expect(
        debugUnsupportedReason(
          const KubeVersion(gitVersion: 'v1.22.9', major: 1, minor: 22),
        ),
        contains('1.23'),
      );
      expect(
        debugUnsupportedReason(
          const KubeVersion(gitVersion: 'v1.31.5+k3s1', major: 1, minor: 31),
        ),
        isNull,
      );
      expect(debugUnsupportedReason(null), isNull);
    });
  });

  group('keadaan container debug', () {
    Map<String, dynamic> withState(Map<String, dynamic> state) => _pod(
      ephemeral: [
        {'name': 'debugger-a', 'image': 'busybox:1.36'},
      ],
      ephemeralStatuses: [
        {'name': 'debugger-a', 'state': state},
      ],
    );

    test('running → siap; ContainerCreating → tunggu', () {
      expect(
        debugStateOf(withState({'running': {}}), 'debugger-a'),
        isA<DebugRunning>(),
      );
      expect(
        debugStateOf(
          withState({
            'waiting': {'reason': 'ContainerCreating'},
          }),
          'debugger-a',
        ),
        isNull,
      );
      expect(debugStateOf(_pod(), 'debugger-a'), isNull);
    });

    test('ErrImagePull / ImagePullBackOff → berhenti dengan pesan status', () {
      for (final reason in ['ErrImagePull', 'ImagePullBackOff']) {
        final s = debugStateOf(
          withState({
            'waiting': {
              'reason': reason,
              'message': 'failed to pull image "x": no such host',
            },
          }),
          'debugger-a',
        );
        expect(s, isA<DebugStopped>(), reason: reason);
        final text = (s! as DebugStopped).reason;
        expect(text, contains(reason));
        expect(text, contains('no such host'));
        expect(text, contains('busybox:1.36'));
      }
    });

    test('terminated → alasannya', () {
      final s = debugStateOf(
        withState({
          'terminated': {'reason': 'Error', 'exitCode': 1},
        }),
        'debugger-a',
      );
      expect(
        (s! as DebugStopped).reason,
        allOf(contains('Error'), contains('1')),
      );
    });
  });

  group('dengan server', () {
    late FakeKubeApi api;
    late KubeClient client;
    late KubeAccess access;
    var level = ProtectionLevel.careful;

    setUp(() async {
      api = await FakeKubeApi.start();
      level = ProtectionLevel.careful;
      const user = KubeUser(name: 'u', token: 'tok-1');
      final ctx = KubeContext(
        sourcePath: '/tes/config',
        name: 'fake',
        cluster: KubeCluster(name: 'fake', server: api.url),
        user: user,
      );
      client = KubeClient(
        context: ctx,
        transport: KubeTransport(cluster: ctx.cluster, dial: directDialer()),
        credentials: KubeCredentialProvider(user),
      );
      access = KubeAccess(
        level: () => level,
        globalReadOnly: () => false,
        routeIdentity: () => 'a',
      );
      api.emit(FakeKubeApi.pods, _pod());
    });
    tearDown(() async {
      client.close();
      await api.close();
    });

    Future<AccessGrant> grant(KubeAction a, String target) async =>
        (await access.request(
          a,
          target: target,
          typedName: a == KubeAction.mutate ? 'api-0' : null,
          confirm: (d) async =>
              d is NeedsTypedName ? const TypedName('api-0') : const Clicked(),
        ))!;

    test('patch: dry-run tidak mengubah pod; nyata menambah satu container, '
        'yang lama tetap', () async {
      api.emit(
        FakeKubeApi.pods,
        _pod(
          ephemeral: [
            {'name': 'debugger-lama', 'image': 'busybox:1.36'},
          ],
        ),
      );
      final spec = debugSpec(
        api.object(FakeKubeApi.pods, 'shop', 'api-0')!,
        image: 'busybox:1.36',
        targetContainer: 'app',
        name: 'debugger-baru',
      );
      final r = spec.build();
      final g = await grant(
        KubeAction.mutate,
        mutationTarget(
          'patch',
          r.type,
          namespace: 'shop',
          name: 'api-0',
          subresource: 'ephemeralcontainers',
        ),
      );
      await client.mutate(r, grant: g, dryRun: true);
      List<Object?> names() => [
        for (final c
            in (api.object(
                      FakeKubeApi.pods,
                      'shop',
                      'api-0',
                    )!['spec']['ephemeralContainers']
                    as List? ??
                const []))
          (c as Map)['name'],
      ];
      expect(names(), ['debugger-lama']);
      await client.mutate(r, grant: g, dryRun: false);
      expect(names(), ['debugger-lama', 'debugger-baru']);
      expect(api.mutations.map((m) => m.uri.path).toSet(), {
        '$_podPath/ephemeralcontainers',
      });
      expect(api.mutations.map((m) => m.contentType).toSet(), {
        'application/strategic-merge-patch+json',
      });
    });

    test('pod diganti bernama sama: 422 metadata.uid, tidak ada yang '
        'berubah', () async {
      final spec = debugSpec(
        _pod(uid: 'uid-lama'),
        image: 'busybox:1.36',
        name: 'debugger-baru',
      );
      final r = spec.build();
      final g = await grant(
        KubeAction.mutate,
        mutationTarget(
          'patch',
          r.type,
          namespace: 'shop',
          name: 'api-0',
          subresource: 'ephemeralcontainers',
        ),
      );
      await expectLater(
        client.mutate(r, grant: g, dryRun: true),
        throwsA(anything),
      );
      expect(
        api.object(
          FakeKubeApi.pods,
          'shop',
          'api-0',
        )!['spec']['ephemeralContainers'],
        isNull,
      );
    });

    test('menunggu: running setelah beberapa kali baca', () async {
      api.emit(
        FakeKubeApi.pods,
        _pod(
          ephemeral: [
            {'name': 'debugger-a', 'image': 'busybox:1.36'},
          ],
          ephemeralStatuses: [
            {
              'name': 'debugger-a',
              'state': {
                'waiting': {'reason': 'ContainerCreating'},
              },
            },
          ],
        ),
      );
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 120), () {
          api.emit(
            FakeKubeApi.pods,
            _pod(
              ephemeral: [
                {'name': 'debugger-a', 'image': 'busybox:1.36'},
              ],
              ephemeralStatuses: [
                {
                  'name': 'debugger-a',
                  'state': {'running': <String, dynamic>{}},
                },
              ],
            ),
          );
        }),
      );
      final w = await waitForDebugContainer(
        client,
        namespace: 'shop',
        pod: 'api-0',
        uid: 'uid-1',
        container: 'debugger-a',
        interval: const Duration(milliseconds: 20),
      );
      expect(w, isA<DebugRunning>());
      expect(api.requestCount(_podPath), greaterThan(1));
    });

    test('menunggu: batas habis → pesan dengan status terakhir', () async {
      api.emit(
        FakeKubeApi.pods,
        _pod(
          ephemeral: [
            {'name': 'debugger-a', 'image': 'busybox:1.36'},
          ],
          ephemeralStatuses: [
            {
              'name': 'debugger-a',
              'state': {
                'waiting': {'reason': 'ContainerCreating'},
              },
            },
          ],
        ),
      );
      final w = await waitForDebugContainer(
        client,
        namespace: 'shop',
        pod: 'api-0',
        uid: 'uid-1',
        container: 'debugger-a',
        limit: const Duration(milliseconds: 150),
        interval: const Duration(milliseconds: 20),
      );
      expect(
        (w as DebugStopped).reason,
        allOf(contains('ContainerCreating'), contains('tetap ada di pod')),
      );
    });

    test('menunggu: pod hilang atau diganti → berhenti', () async {
      final replaced = await waitForDebugContainer(
        client,
        namespace: 'shop',
        pod: 'api-0',
        uid: 'uid-lain',
        container: 'debugger-a',
        interval: const Duration(milliseconds: 20),
      );
      expect((replaced as DebugStopped).reason, contains('diganti'));
      api.emit(FakeKubeApi.pods, _pod(), event: 'DELETED');
      final gone = await waitForDebugContainer(
        client,
        namespace: 'shop',
        pod: 'api-0',
        uid: 'uid-1',
        container: 'debugger-a',
        interval: const Duration(milliseconds: 20),
      );
      expect((gone as DebugStopped).reason, contains('sudah tidak ada'));
    });

    test('menunggu: 403 atau 401 → langsung berhenti, menyebut container '
        'tetap ada', () async {
      api.forbid('/api/v1/namespaces/shop/pods/api-0');
      final watch = Stopwatch()..start();
      final r = await waitForDebugContainer(
        client,
        namespace: 'shop',
        pod: 'api-0',
        uid: 'uid-1',
        container: 'debugger-a',
        limit: const Duration(seconds: 20),
        interval: const Duration(milliseconds: 20),
      );
      api.unforbid('/api/v1/namespaces/shop/pods/api-0');
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      final stopped = r as DebugStopped;
      expect(stopped.reason, contains('tidak bisa dibaca lagi'));
      expect(stopped.reason, contains('tetap ada'));
      expect(stopped.mentionsKept, isTrue);
    });

    test('menunggu: dibatalkan → berhenti tanpa membaca lagi', () async {
      var stop = false;
      final f = waitForDebugContainer(
        client,
        namespace: 'shop',
        pod: 'api-0',
        uid: 'uid-1',
        container: 'debugger-a',
        interval: const Duration(milliseconds: 20),
        cancelled: () => stop,
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      stop = true;
      expect(await f, isA<DebugCancelled>());
    });

    group('openAttach', () {
      test('WebSocket pods/attach: container debug, stdin, stdout, tty; '
          'izin shell untuk container itu habis terpakai', () async {
        final g = await grant(
          KubeAction.shell,
          execTarget('shop', 'api-0', 'debugger-a'),
        );
        final ch = await client.openAttach(
          namespace: 'shop',
          pod: 'api-0',
          container: 'debugger-a',
          grant: g,
        );
        final fake = api.channels.single;
        expect(fake.uri.path, '$_podPath/attach');
        expect(fake.uri.queryParameters, {
          'container': 'debugger-a',
          'stdin': 'true',
          'stdout': 'true',
          'stderr': 'false',
          'tty': 'true',
        });
        expect(fake.uri.queryParameters.containsKey('command'), isFalse);
        await ch.close();
        // Sekali pakai.
        await expectLater(
          client.openAttach(
            namespace: 'shop',
            pod: 'api-0',
            container: 'debugger-a',
            grant: g,
          ),
          throwsA(isA<AccessDenied>()),
        );
      });

      test('izin untuk container lain, atau izin pengubah patch, ditolak '
          'tanpa permintaan', () async {
        final other = await grant(
          KubeAction.shell,
          execTarget('shop', 'api-0', 'app'),
        );
        await expectLater(
          client.openAttach(
            namespace: 'shop',
            pod: 'api-0',
            container: 'debugger-a',
            grant: other,
          ),
          throwsA(isA<AccessDenied>()),
        );
        // Izin pengubah untuk target yang persis sama pun ditolak: aksinya
        // lain (Hati-hati, jadi tanpa nama diketik).
        final mutate = (await access.request(
          KubeAction.mutate,
          target: execTarget('shop', 'api-0', 'debugger-a'),
          confirm: (_) async => const Clicked(),
        ))!;
        await expectLater(
          client.openAttach(
            namespace: 'shop',
            pod: 'api-0',
            container: 'debugger-a',
            grant: mutate,
          ),
          throwsA(isA<AccessDenied>()),
        );
        expect(api.channels, isEmpty);
        expect(api.requestCount('$_podPath/attach'), 0);
      });
    });

    group('ExecSession attach', () {
      Future<ExecSession> session() async {
        final g = await grant(
          KubeAction.shell,
          execTarget('shop', 'api-0', 'debugger-a'),
        );
        final s = ExecSession(
          client: client,
          access: access,
          grant: g,
          namespace: 'shop',
          pod: 'api-0',
          container: 'debugger-a',
          uid: 'uid-1',
          attach: true,
        );
        addTearDown(s.dispose);
        return s
          ..start()
          ..terminal.resize(100, 30);
      }

      test('memakai attach, bukan exec; petunjuk Enter dari app', () async {
        final s = await session();
        await _until(() => s.connected.value, 'terbuka');
        expect(api.requestCount('$_podPath/attach'), 1);
        expect(api.requestCount('$_podPath/exec'), 0);
        await _until(
          () => s.terminal.buffer.getText().contains('Enter'),
          'petunjuk',
        );
        s.writeInput('echo halo\r');
        final ch = api.channels.single;
        await _until(
          () => utf8
              .decode([
                for (final (n, d) in ch.received)
                  if (n == 0) ...d,
              ])
              .contains('echo halo'),
          'masukan',
        );
      });

      test('keluar 127 bukan "tanpa shell"', () async {
        final s = await session();
        await _until(() => s.connected.value, 'terbuka');
        api.channels.single.send(
          3,
          utf8.encode(
            jsonEncode({
              'status': 'Failure',
              'reason': 'NonZeroExitCode',
              'details': {
                'causes': [
                  {'reason': 'ExitCode', 'message': '127'},
                ],
              },
            }),
          ),
        );
        unawaited(api.channels.single.close());
        await _until(() => s.ended.value != null, 'berakhir');
        expect(s.ended.value!.noShell, isFalse);
        expect(s.ended.value!.exitCode, 127);
      });
    });
  });

  group('image debug per cluster', () {
    test('tersimpan per konteks, bawaan null', () async {
      SharedPreferences.setMockInitialValues({});
      final r = ClusterSettingsRepository(
        await SharedPreferences.getInstance(),
      );
      expect(r.debugImage('/a#dev'), isNull);
      await r.saveDebugImage('/a#dev', 'registry.local/alat:2');
      expect(r.debugImage('/a#dev'), 'registry.local/alat:2');
      expect(r.debugImage('/a#prod'), isNull);
      expect(kDebugDefaultImage, 'busybox:1.36');
    });
  });

  test(
    'KubeActionSpec memakai rbac bawaan: patch pods/ephemeralcontainers',
    () {
      final spec = debugSpec(_pod(), image: 'busybox:1.36', name: 'debugger-a');
      expect(spec.rbacVerb ?? spec.verb, 'patch');
      expect(
        spec.rbacSubresource ?? spec.build().subresource,
        'ephemeralcontainers',
      );
      expect(spec, isA<KubeActionSpec>());
    },
  );
}

/// Random yang mengembalikan [values] berurutan (lalu berulang).
class _Scripted implements Random {
  _Scripted(this.values);
  final List<int> values;
  int _i = 0;

  @override
  int nextInt(int max) => values[_i++ % values.length] % max;

  @override
  bool nextBool() => false;

  @override
  double nextDouble() => 0;
}
