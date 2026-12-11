import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';

import '../support/fake_kube_api.dart';

KubeContext _context(Uri server, KubeUser user) => KubeContext(
  sourcePath: '/tes/config',
  name: 'fake',
  cluster: KubeCluster(name: 'fake', server: server),
  user: user,
);

Map<String, dynamic> _pod(String ns, String name) => {
  'metadata': {'name': name, 'namespace': ns},
  'status': {'phase': 'Running'},
};

void main() {
  late FakeKubeApi api;
  final clients = <KubeClient>[];

  KubeClient client({
    KubeUser user = const KubeUser(name: 'u', token: 'tok-1'),
    KubeCredentialProvider? credentials,
    Uri? server,
  }) {
    final ctx = _context(server ?? api.url, user);
    final c = KubeClient(
      context: ctx,
      transport: KubeTransport(cluster: ctx.cluster, dial: directDialer()),
      credentials: credentials ?? KubeCredentialProvider(user),
    );
    clients.add(c);
    return c;
  }

  setUp(() async {
    api = await FakeKubeApi.start();
  });

  tearDown(() async {
    for (final c in clients) {
      c.close();
    }
    clients.clear();
    await api.close();
  });

  group('KubeResourceType', () {
    test('apiPath core vs grup', () {
      expect(FakeKubeApi.pods.apiPath, '/api/v1');
      expect(FakeKubeApi.deployments.apiPath, '/apis/apps/v1');
      expect(FakeKubeApi.deployments.apiVersion, 'apps/v1');
      expect(
        FakeKubeApi.pods.path(namespace: 'a', name: 'p'),
        '/api/v1/namespaces/a/pods/p',
      );
      expect(FakeKubeApi.nodes.path(), '/api/v1/nodes');
    });
  });

  group('KubeClient', () {
    test('version()', () async {
      api.gitVersion = 'v1.31.4+k3s1';
      final v = await client().version();
      expect(v.gitVersion, 'v1.31.4+k3s1');
      expect(v.major, 1);
      expect(v.minor, 31);
    });

    test('version() menerima minor "27+" (GKE/EKS)', () async {
      api.versionMinor = '27+';
      expect((await client().version()).minor, 27);
    });

    for (final aggregated in [true, false]) {
      final mode = aggregated ? 'aggregated v2' : 'per-group';
      test('discover() lewat $mode', () async {
        api.aggregatedDiscovery = aggregated;
        final d = await client().discover();
        final pods = d.byPlural('', 'pods')!;
        expect(pods.kind, 'Pod');
        expect(pods.namespaced, isTrue);
        expect(pods.verbs, containsAll(['list', 'watch', 'get']));
        expect(pods.apiPath, '/api/v1');
        final dep = d.byPlural('apps', 'deployments')!;
        expect(dep.version, 'v1');
        expect(dep.apiPath, '/apis/apps/v1');
        expect(d.byPlural('', 'nodes')!.namespaced, isFalse);
        expect(d.types.where((t) => t.plural.contains('/')), isEmpty);
        expect(d.isOpenShift, isFalse);
        expect(api.requestCount('/apis/apps/v1'), aggregated ? 0 : 1);
      });

      test('discover() mengenali OpenShift ($mode)', () async {
        await api.close();
        api = await FakeKubeApi.start(openShift: true);
        api.aggregatedDiscovery = aggregated;
        final d = await client().discover();
        expect(d.isOpenShift, isTrue);
        expect(d.byPlural('route.openshift.io', 'routes')!.kind, 'Route');
      });

      test('discover() memuat CRD ($mode)', () async {
        api.aggregatedDiscovery = aggregated;
        const crd = KubeResourceType(
          group: 'acme.io',
          version: 'v1alpha1',
          kind: 'Widget',
          plural: 'widgets',
          namespaced: true,
          verbs: ['get', 'list', 'watch'],
        );
        api.addObjects(crd, [_pod('a', 'w1')]);
        final d = await client().discover();
        expect(
          d.byPlural('acme.io', 'widgets')!.apiPath,
          '/apis/acme.io/v1alpha1',
        );
      });
    }

    test('discover() per-group: grup yang gagal dilewati', () async {
      api.aggregatedDiscovery = false;
      api.forbid('/apis/batch/v1');
      final d = await client().discover();
      expect(d.byPlural('batch', 'jobs'), isNull);
      expect(d.byPlural('apps', 'deployments'), isNotNull);
      expect(d.unavailable, ['batch/v1']);
    });

    test('Authorization: Bearer hanya bila ada token', () async {
      await client().getJson('/api/v1/namespaces');
      await client(user: const KubeUser(name: 'cert')).getJson('/api/v1/nodes');
      expect(api.authorizations, ['Bearer tok-1', null]);
    });

    test('401 sekali → invalidate, ulang dengan token baru', () async {
      var runs = 0;
      const user = KubeUser(
        name: 'u',
        exec: KubeExecConfig(command: 'fake-login'),
      );
      final creds = KubeCredentialProvider(
        user,
        env: () async => {},
        run: (exe, args, {environment}) async {
          runs++;
          return ProcessResult(
            1,
            0,
            jsonEncode({
              'kind': 'ExecCredential',
              'status': {'token': 'tok-$runs'},
            }),
            '',
          );
        },
      );
      api.requiredToken = 'tok-2';
      final c = client(user: user, credentials: creds);
      final ns = await c.getJson('/api/v1/namespaces');
      expect(ns['kind'], 'NamespaceList');
      expect(runs, 2);
      expect(api.authorizations, ['Bearer tok-1', 'Bearer tok-2']);
    });

    test('401 dua kali → KubeFailure auth, tidak mengulang lagi', () async {
      api.requiredToken = 'lain';
      await expectLater(
        client().getJson('/api/v1/namespaces'),
        throwsA(
          isA<KubeFailure>()
              .having((f) => f.kind, 'kind', KubeFailureKind.auth)
              .having((f) => f.status, 'status', 401)
              .having((f) => f.full, 'full', isNot(contains('tok-1'))),
        ),
      );
      expect(api.requestCount('/api/v1/namespaces'), 2);
    });

    test(
      'can() mengirim SelfSubjectAccessReview dan membaca allowed',
      () async {
        api.accessPolicy = (a) =>
            a['verb'] == 'list' &&
            a['resource'] == 'deployments' &&
            a['namespace'] == 'team-a';
        final c = client();
        expect(
          await c.can('list', FakeKubeApi.deployments, namespace: 'team-a'),
          isTrue,
        );
        expect(
          await c.can(
            'delete',
            FakeKubeApi.deployments,
            namespace: 'team-a',
            name: 'web',
          ),
          isFalse,
        );
        expect(api.accessReviews.first, {
          'verb': 'list',
          'group': 'apps',
          'version': 'v1',
          'resource': 'deployments',
          'namespace': 'team-a',
        });
        expect(api.accessReviews.last['name'], 'web');
        expect(
          api.requestCount(
            '/apis/authorization.k8s.io/v1/selfsubjectaccessreviews',
          ),
          2,
        );
      },
    );

    test(
      '403 → KubeFailure forbidden dengan verb/resource/namespace',
      () async {
        api.forbid('/api/v1/namespaces/team-a/secrets');
        await expectLater(
          client().getJson('/api/v1/namespaces/team-a/secrets'),
          throwsA(
            isA<KubeFailure>()
                .having((f) => f.kind, 'kind', KubeFailureKind.forbidden)
                .having(
                  (f) => f.message,
                  'message',
                  'Tidak ada izin list secrets di namespace "team-a".',
                ),
          ),
        );
      },
    );

    test('404 objek → notFound', () async {
      await expectLater(
        client().getJson('/api/v1/namespaces/a/pods/hilang'),
        throwsA(
          isA<KubeFailure>()
              .having((f) => f.kind, 'kind', KubeFailureKind.notFound)
              .having((f) => f.message, 'message', contains('"hilang"')),
        ),
      );
    });

    test('server mati → unreachable', () async {
      final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = s.port;
      await s.close();
      await expectLater(
        client(server: Uri.parse('http://127.0.0.1:$port')).version(),
        throwsA(
          isA<KubeFailure>()
              .having((f) => f.kind, 'kind', KubeFailureKind.unreachable)
              .having((f) => f.message, 'message', contains('127.0.0.1')),
        ),
      );
    });

    test('respons besar (> 256 KB) tetap ter-decode', () async {
      api.addObjects(FakeKubeApi.pods, [
        for (var i = 0; i < 3000; i++) _pod('a', 'pod-$i-${'x' * 80}'),
      ]);
      final list = await client().getJson('/api/v1/pods');
      expect(list['items'], hasLength(3000));
    });

    test('decodeKubeJson: kecil dan besar menghasilkan hasil sama', () async {
      final small = utf8.encode('{"a":[1,2]}');
      final big = utf8.encode(jsonEncode({'s': 'y' * 300000}));
      expect(await decodeKubeJson(small), {
        'a': [1, 2],
      });
      expect((await decodeKubeJson(big))['s'], hasLength(300000));
    });
  });

  group('FakeKubeApi', () {
    test('LIST ber-limit/continue', () async {
      api.addObjects(FakeKubeApi.pods, [
        for (var i = 0; i < 1200; i++) _pod(i.isEven ? 'a' : 'b', 'p$i'),
      ]);
      final c = client();
      final names = <String>[];
      String? cont;
      var pages = 0;
      do {
        final page = await c.getJson(
          '/api/v1/pods',
          query: {'limit': '500', 'continue': ?cont},
        );
        pages++;
        expect(page['kind'], 'PodList');
        expect(page['metadata']['resourceVersion'], isNotEmpty);
        for (final p in page['items'] as List) {
          names.add(p['metadata']['name'] as String);
        }
        cont = page['metadata']['continue'] as String?;
        if (cont != null && cont.isEmpty) cont = null;
      } while (cont != null);
      expect(pages, 3);
      expect(names, hasLength(1200));
      expect(names.toSet(), hasLength(1200));
      expect(api.requestCount('/api/v1/pods'), 3);

      final ns = await c.getJson('/api/v1/namespaces/b/pods');
      expect(ns['items'], hasLength(600));
    });

    test('expireResourceVersion → 410 sekali', () async {
      api.addObjects(FakeKubeApi.pods, [
        for (var i = 0; i < 3; i++) _pod('a', 'p$i'),
      ]);
      final c = client();
      final first = await c.getJson('/api/v1/pods', query: {'limit': '1'});
      final cont = first['metadata']['continue'] as String;
      api.expireResourceVersion = true;
      await expectLater(
        c.getJson('/api/v1/pods', query: {'limit': '1', 'continue': cont}),
        throwsA(
          isA<KubeFailure>().having(
            (f) => f.kind,
            'kind',
            KubeFailureKind.gone,
          ),
        ),
      );
      expect(api.expireResourceVersion, isFalse);
      await c.getJson('/api/v1/pods', query: {'limit': '1', 'continue': cont});
    });

    test('truncateNextList memotong respons LIST berikutnya', () async {
      api.addObjects(FakeKubeApi.pods, [
        for (var i = 0; i < 50; i++) _pod('a', 'p$i'),
      ]);
      api.truncateNextList = true;
      final c = client();
      await expectLater(
        c.getJson('/api/v1/pods'),
        throwsA(
          isA<KubeFailure>().having(
            (f) => f.kind,
            'kind',
            KubeFailureKind.unreachable,
          ),
        ),
      );
      expect(api.truncateNextList, isFalse);
      expect((await c.getJson('/api/v1/pods'))['items'], hasLength(50));
    });

    test('latency menunda setiap respons', () async {
      api.latency = const Duration(milliseconds: 150);
      final sw = Stopwatch()..start();
      await client().version();
      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(140));
    });

    test('WATCH: event setelah resourceVersion, BOOKMARK, putus', () async {
      api.bookmarkInterval = const Duration(milliseconds: 100);
      api.addObjects(FakeKubeApi.pods, [_pod('a', 'lama')]);
      final rv = api.resourceVersion;
      final http = HttpClient();
      addTearDown(() => http.close(force: true));
      final req = await http.getUrl(
        api.url.replace(
          path: '/api/v1/namespaces/a/pods',
          queryParameters: {
            'watch': 'true',
            'resourceVersion': rv,
            'allowWatchBookmarks': 'true',
          },
        ),
      );
      final res = await req.close();
      expect(res.statusCode, 200);
      final events = <Map<String, dynamic>>[];
      final done = Completer<void>();
      res
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
            (l) => events.add(jsonDecode(l) as Map<String, dynamic>),
            onDone: done.complete,
          );
      await _until(() => api.activeWatches == 1);

      api.emit(FakeKubeApi.pods, _pod('a', 'baru'));
      api.emit(FakeKubeApi.pods, _pod('b', 'lain-ns'));
      api.emit(FakeKubeApi.pods, {
        ..._pod('a', 'baru'),
        'status': {'phase': 'Failed'},
      });
      api.emit(FakeKubeApi.pods, _pod('a', 'lama'), event: 'DELETED');
      await _until(() => events.any((e) => e['type'] == 'DELETED'));
      await _until(
        () => events.any(
          (e) =>
              e['type'] == 'BOOKMARK' &&
              e['object']['metadata']['resourceVersion'] == api.resourceVersion,
        ),
      );

      final typed = events.where((e) => e['type'] != 'BOOKMARK').toList();
      expect(typed.map((e) => e['type']), ['ADDED', 'MODIFIED', 'DELETED']);
      expect(typed.first['object']['metadata']['name'], 'baru');
      expect(events.last['object']['kind'], 'Pod');
      expect(api.requestCount('/api/v1/namespaces/a/pods'), 1);

      await api.dropWatches();
      await done.future.timeout(const Duration(seconds: 2));
      expect(api.activeWatches, 0);
    });

    test('WATCH: klien memutus → activeWatches kembali 0', () async {
      api.addObjects(FakeKubeApi.pods, [_pod('a', 'ada')]);
      final http = HttpClient();
      addTearDown(() => http.close(force: true));
      final req = await http.getUrl(
        api.url.replace(
          path: '/api/v1/pods',
          queryParameters: {'watch': 'true'},
        ),
      );
      final res = await req.close();
      final lines = <String>[];
      final sub = res
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(lines.add);
      await _until(() => api.activeWatches == 1);
      // Tanpa resourceVersion: semua objek yang ada dikirim sebagai ADDED.
      await _until(() => lines.isNotEmpty);
      expect(jsonDecode(lines.first)['object']['metadata']['name'], 'ada');
      await sub.cancel();
      http.close(force: true);
      api.emit(FakeKubeApi.pods, _pod('a', 'x'));
      await _until(() => api.activeWatches == 0);
    });

    test('WATCH dengan resourceVersion kedaluwarsa → 410', () async {
      api.expireResourceVersion = true;
      final http = HttpClient();
      addTearDown(() => http.close(force: true));
      final req = await http.getUrl(
        api.url.replace(
          path: '/api/v1/pods',
          queryParameters: {'watch': '1', 'resourceVersion': '1'},
        ),
      );
      final res = await req.close();
      expect(res.statusCode, 410);
      final body = jsonDecode(await res.transform(utf8.decoder).join());
      expect(body['reason'], 'Expired');
    });
  });
}

Future<void> _until(bool Function() ok) async {
  final sw = Stopwatch()..start();
  while (!ok()) {
    if (sw.elapsed > const Duration(seconds: 3)) {
      fail('kondisi tidak terpenuhi dalam 3 detik');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
