// Relasi antar-objek: pemilik (ownerReferences) dan turunan (Deployment →
// ReplicaSet → Pod, Service → Pod, Ingress/Route → Service). Semua lalu lintas
// ke FakeKubeApi di 127.0.0.1.
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/relations.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';

/// Tipe ber-nama sama di grup lain (tidak boleh tertukar).
const _otherDeployments = KubeResourceType(
  group: 'contoh.dev',
  version: 'v1',
  kind: 'Deployment',
  plural: 'deployments',
  namespaced: true,
  verbs: ['get', 'list', 'watch'],
);

void main() {
  late FakeKubeApi api;
  late KubeClient client;
  late KubeDiscovery d;

  Future<void> start({bool openShift = false}) async {
    api = await FakeKubeApi.start(openShift: openShift);
    api.addObjects(_otherDeployments, [
      {
        'metadata': {'name': 'web', 'namespace': 'default', 'uid': 'lain'},
      },
    ]);
    seedRelations(api);
    final ctx = fakeContext(api);
    final cred = KubeCredentialProvider(ctx.user);
    client = KubeClient(
      context: ctx,
      transport: KubeTransport(
        cluster: ctx.cluster,
        dial: directDialer(),
        credential: await cred.get(),
      ),
      credentials: cred,
    );
    d = await client.discover();
    addTearDown(() async {
      client.close();
      await api.close();
    });
  }

  Future<Map<String, dynamic>> get(KubeResourceType t, String name) =>
      client.getJson(t.path(namespace: 'default', name: name));

  List<String> show(List<RelatedRef> refs) => [
    for (final r in refs)
      '${r.type.group}/${r.type.plural}:${r.namespace}/${r.name}',
  ];

  group('ownersOf', () {
    test('mencocokkan grup API, bukan hanya kind', () async {
      await start();
      final rs = await get(FakeKubeApi.replicaSets, 'web-1');
      expect(show(ownersOf(rs, d)), ['apps/deployments:default/web']);
      expect(ownersOf(rs, d).single.relation, 'Pemilik');
      expect(ownersOf(rs, d).single.uid, 'dep-1');

      rs['metadata']['ownerReferences'] = [
        {'apiVersion': 'contoh.dev/v1', 'kind': 'Deployment', 'name': 'web'},
      ];
      expect(show(ownersOf(rs, d)), ['contoh.dev/deployments:default/web']);
    });

    test('versi pemilik berbeda dari versi discovery tetap dikenali', () async {
      await start();
      expect(
        show(
          ownersOf({
            'metadata': {
              'name': 'x',
              'namespace': 'default',
              'ownerReferences': [
                {
                  'apiVersion': 'apps/v1beta2',
                  'kind': 'Deployment',
                  'name': 'a',
                },
              ],
            },
          }, d),
        ),
        ['apps/deployments:default/a'],
      );
    });

    test('pemilik cluster-scoped tanpa namespace; tipe tak dikenal dan data '
        'ganjil dilewati', () async {
      await start();
      final refs = ownersOf({
        'metadata': {
          'name': 'x',
          'namespace': 'default',
          'ownerReferences': [
            {'apiVersion': 'v1', 'kind': 'Node', 'name': 'node-1'},
            {'apiVersion': 'hilang.dev/v1', 'kind': 'Foo', 'name': 'f'},
            'rusak',
            {'kind': 'Pod'},
          ],
        },
      }, d);
      expect(show(refs), ['/nodes:/node-1']);
      expect(
        unresolvedOwnersOf({
          'metadata': {
            'ownerReferences': [
              {'apiVersion': 'v1', 'kind': 'Node', 'name': 'node-1'},
              {'apiVersion': 'hilang.dev/v1', 'kind': 'Foo', 'name': 'f'},
            ],
          },
        }, d),
        [(apiVersion: 'hilang.dev/v1', kind: 'Foo', name: 'f')],
      );
      expect(ownersOf({'metadata': null}, d), isEmpty);
      expect(ownersOf({}, d), isEmpty);
    });
  });

  group('childrenOf', () {
    test('Deployment → ReplicaSet → Pod lewat ownerReferences', () async {
      await start();
      final refs = await childrenOf(
        client,
        d,
        await get(FakeKubeApi.deployments, 'web'),
      );
      // Pod ber-label sama tetapi bukan milik ReplicaSet ini tidak ikut.
      expect(show(refs), [
        'apps/replicasets:default/web-1',
        '/pods:default/web-1-b',
        '/pods:default/web-1-a',
      ]);
      // Yang bermasalah didahulukan, dan statusnya ikut.
      expect(refs[1].status!.text, 'CrashLoopBackOff');
    });

    test('daftar dibatasi: hanya namespace objek + labelSelector', () async {
      await start();
      final dep = await get(FakeKubeApi.deployments, 'web');
      api.requestUris.clear();
      await childrenOf(client, d, dep);
      expect(api.requestUris, hasLength(2));
      for (final u in api.requestUris) {
        expect(u.path, contains('/namespaces/default/'));
        expect(u.queryParameters['labelSelector'], 'app=web');
        expect(u.queryParameters['limit'], isNotNull);
      }
    });

    test(
      'Service → Pod lewat selector; tanpa selector tidak meminta apa pun',
      () async {
        await start();
        final refs = await childrenOf(
          client,
          d,
          await get(FakeKubeApi.services, 'web'),
        );
        expect(show(refs), [
          '/pods:default/web-1-b',
          '/pods:default/web-1-a',
          '/pods:default/web-lepas',
        ]);

        api.requestUris.clear();
        for (final spec in [
          <String, dynamic>{},
          {'selector': <String, dynamic>{}},
          {
            'type': 'ExternalName',
            'selector': {'app': 'web'},
          },
        ]) {
          final r = await childrenOf(client, d, {
            'apiVersion': 'v1',
            'kind': 'Service',
            'metadata': {'name': 's', 'namespace': 'default'},
            'spec': spec,
          });
          expect(r, isEmpty);
        }
        expect(api.requestUris, isEmpty);
      },
    );

    test('Ingress dan Route → Service tanpa permintaan', () async {
      await start(openShift: true);
      final ing = await get(FakeKubeApi.ingresses, 'web');
      api.requestUris.clear();
      expect(show(await childrenOf(client, d, ing)), [
        '/services:default/cadangan',
        '/services:default/web',
        '/services:default/api',
      ]);
      expect(
        show(
          await childrenOf(client, d, {
            'apiVersion': 'route.openshift.io/v1',
            'kind': 'Route',
            'metadata': {'name': 'r', 'namespace': 'default'},
            'spec': {
              'to': {'kind': 'Service', 'name': 'web'},
              'alternateBackends': [
                {'kind': 'Service', 'name': 'web-baru'},
              ],
            },
          }),
        ),
        ['/services:default/web', '/services:default/web-baru'],
      );
      expect(api.requestUris, isEmpty);
    });

    test('CronJob → Job; Job → Pod', () async {
      await start();
      expect(
        show(await childrenOf(client, d, await get(FakeKubeApi.cronJobs, 'c'))),
        ['batch/jobs:default/c-1'],
      );
      expect(
        show(await childrenOf(client, d, await get(FakeKubeApi.jobs, 'c-1'))),
        ['/pods:default/c-1-x'],
      );
    });

    test('CronJob: Job dengan label dari template lama tetap muncul', () async {
      await start();
      api.emit(FakeKubeApi.cronJobs, {
        'metadata': {'name': 'c', 'namespace': 'default', 'uid': 'cron-1'},
        'spec': {
          'jobTemplate': {
            'metadata': {
              'labels': {'helm.sh/chart': 'c-2.0.0'},
            },
          },
        },
      });
      api.addObjects(FakeKubeApi.jobs, [
        for (final (name, chart) in [('c-lama', '1.0.0'), ('c-baru', '2.0.0')])
          {
            'metadata': {
              'name': name,
              'namespace': 'default',
              'labels': {'helm.sh/chart': 'c-$chart'},
              'ownerReferences': [
                {
                  'apiVersion': 'batch/v1',
                  'kind': 'CronJob',
                  'name': 'c',
                  'uid': 'cron-1',
                },
              ],
            },
          },
      ]);
      final o = await get(FakeKubeApi.cronJobs, 'c');
      api.requestUris.clear();
      expect(show(await childrenOf(client, d, o)).toSet(), {
        'batch/jobs:default/c-1',
        'batch/jobs:default/c-lama',
        'batch/jobs:default/c-baru',
      });
      expect(api.requestUris.single.path, contains('/namespaces/default/'));
    });

    test(
      'DeploymentConfig: RC dan Pod dari selector lama tetap muncul',
      () async {
        await start();
        const rcs = KubeResourceType(
          group: '',
          version: 'v1',
          kind: 'ReplicationController',
          plural: 'replicationcontrollers',
          namespaced: true,
          verbs: ['get', 'list'],
        );
        Map<String, dynamic> owned(
          String name,
          String uid,
          String kind,
          String owner,
        ) => {
          'metadata': {
            'name': name,
            'namespace': 'default',
            'uid': uid,
            'labels': {'versi': 'lama'},
            'ownerReferences': [
              {'apiVersion': 'v1', 'kind': kind, 'name': 'x', 'uid': owner},
            ],
          },
        };
        api.addObjects(rcs, [owned('dc-1', 'rc-1', 'DeploymentConfig', 'dc')]);
        api.addObjects(FakeKubeApi.pods, [
          owned('dc-1-x', 'p', 'ReplicationController', 'rc-1'),
        ]);
        final refs = await childrenOf(client, await client.discover(), {
          'apiVersion': 'apps.openshift.io/v1',
          'kind': 'DeploymentConfig',
          'metadata': {'name': 'dc', 'namespace': 'default', 'uid': 'dc'},
          'spec': {
            'selector': {'versi': 'baru'},
          },
        });
        expect(refs.map((r) => r.name), ['dc-1', 'dc-1-x']);
      },
    );

    test('kind sama di grup lain bukan Deployment', () async {
      await start();
      final o = await get(_otherDeployments, 'web');
      api.requestUris.clear();
      expect(await childrenOf(client, d, o), isEmpty);
      expect(api.requestUris, isEmpty);
    });

    test('tanpa namespace tidak pernah list se-cluster', () async {
      await start();
      api.requestUris.clear();
      await childrenOf(client, d, {
        'apiVersion': 'v1',
        'kind': 'Service',
        'metadata': {'name': 's'},
        'spec': {
          'selector': {'a': 'b'},
        },
      });
      expect(api.requestUris, isEmpty);
    });
  });

  group('childGroups', () {
    test(
      '403 pada Pod: grup Pod berisi alasan, ReplicaSet tetap ada',
      () async {
        await start();
        api.forbid('/api/v1/namespaces/default/pods');
        final dep = await get(FakeKubeApi.deployments, 'web');
        final g = await childGroups(client, d, dep);
        expect(g.map((e) => e.title), ['ReplicaSet', 'Pod']);
        expect(g[0].failure, isNull);
        expect(show(g[0].refs), ['apps/replicasets:default/web-1']);
        expect(g[1].failure!.kind, KubeFailureKind.forbidden);
        expect(g[1].refs, isEmpty);
        // childrenOf: tetap mengembalikan yang bisa dibaca.
        expect(await childrenOf(client, d, dep), hasLength(1));
      },
    );

    test('403 pada ReplicaSet: Pod juga tak tersedia, dengan alasan', () async {
      await start();
      api.forbid('/apis/apps/v1/namespaces/default/replicasets');
      final dep = await get(FakeKubeApi.deployments, 'web');
      final g = await childGroups(client, d, dep);
      expect(g.every((e) => e.failure != null), isTrue);
      await expectLater(
        childrenOf(client, d, dep),
        throwsA(isA<KubeFailure>()),
      );
    });

    test('tipe yang tidak ada di discovery → tak tersedia', () async {
      await start();
      final noPods = KubeDiscovery(
        types: [
          for (final t in d.types)
            if (t.plural != 'pods') t,
        ],
      );
      final g = await childGroups(
        client,
        noPods,
        await get(FakeKubeApi.services, 'web'),
      );
      expect(g.single.failure!.kind, KubeFailureKind.tooOld);
    });

    test('pemindaian dibatasi dan hasil terpotong ditandai', () async {
      await start();
      api.addObjects(FakeKubeApi.pods, [
        for (var i = 0; i < kRelationScanLimit + 700; i++)
          {
            'metadata': {
              'name': 'b$i',
              'namespace': 'default',
              'labels': {'app': 'besar'},
            },
          },
      ]);
      final svc = {
        'apiVersion': 'v1',
        'kind': 'Service',
        'metadata': {'name': 's', 'namespace': 'default'},
        'spec': {
          'selector': {'app': 'besar'},
        },
      };
      api.requestUris.clear();
      final g = await childGroups(client, d, svc);
      expect(g.single.truncated, isTrue);
      expect(g.single.refs.length, kRelationShowLimit);
      expect(api.requestUris.length, kRelationScanLimit ~/ 500);

      // Dibatalkan setelah halaman pertama: halaman berikutnya tidak diminta.
      api.requestUris.clear();
      await childGroups(client, d, svc, cancelled: () => true);
      expect(api.requestUris, hasLength(1));
    });
  });

  test('labelSelectorOf: matchLabels + matchExpressions', () {
    expect(
      labelSelectorOf({
        'matchLabels': {'a': 'b', 'c': ''},
        'matchExpressions': [
          {
            'key': 'x',
            'operator': 'In',
            'values': ['1', '2'],
          },
          {
            'key': 'y',
            'operator': 'NotIn',
            'values': ['3'],
          },
          {'key': 'z', 'operator': 'Exists'},
          {'key': 'w', 'operator': 'DoesNotExist'},
        ],
      }),
      'a=b,c=,x in (1,2),y notin (3),z,!w',
    );
    expect(labelSelectorOf(const {}), isNull);
    expect(labelSelectorOf(null), isNull);
  });
}
