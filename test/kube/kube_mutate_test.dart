// Pintu tunggal untuk permintaan pengubah: `KubeClient.mutate` hanya mengirim
// dengan izin untuk target yang sama, selalu dry-run dulu, tidak pernah
// mengulang setelah body mungkin diterima, dan memetakan jawaban server
// (409, 422, 403, 429, header `Warning`) menjadi pesan yang jelas.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/protection.dart';

import '../support/fake_kube_api.dart';

const _pods = FakeKubeApi.pods;
const _deployments = FakeKubeApi.deployments;
const _nodes = FakeKubeApi.nodes;
const _jobs = FakeKubeApi.jobs;

const _token = 'rahasia-token-9f3c';

String _targetOf(MutationRequest r) => mutationTarget(
  r.verb,
  r.type,
  namespace: r.namespace,
  name: r.name,
  subresource: r.subresource,
);

void main() {
  late FakeKubeApi api;
  late KubeAccess access;
  var level = ProtectionLevel.careful;
  Object route = 'jalur-1';
  var now = Duration.zero;
  final clients = <KubeClient>[];

  KubeClient client({
    KubeCredentialProvider? credentials,
    Duration requestTimeout = const Duration(seconds: 30),
  }) {
    final ctx = KubeContext(
      sourcePath: '/tes/config',
      name: 'fake',
      cluster: KubeCluster(name: 'fake', server: api.url),
      user: const KubeUser(name: 'u', token: _token),
    );
    final c = KubeClient(
      context: ctx,
      transport: KubeTransport(cluster: ctx.cluster, dial: directDialer()),
      credentials: credentials ?? KubeCredentialProvider(ctx.user),
      requestTimeout: requestTimeout,
    );
    clients.add(c);
    return c;
  }

  Future<AccessGrant> grant(
    MutationRequest r, {
    KubeAction action = KubeAction.mutate,
    String? target,
  }) async {
    final t = target ?? _targetOf(r);
    final g = await access.request(
      action,
      target: t,
      confirm: (d) async =>
          d is NeedsTypedName ? TypedName(d.expected) : const Clicked(),
    );
    return g!;
  }

  Map<String, dynamic> pod(String name, {String ns = 'shop'}) => {
    'metadata': {'name': name, 'namespace': ns},
    'spec': {
      'containers': [
        {'name': 'app', 'image': 'nginx:1'},
      ],
    },
    'status': {'phase': 'Running'},
  };

  setUp(() async {
    api = await FakeKubeApi.start();
    level = ProtectionLevel.careful;
    route = 'jalur-1';
    now = Duration.zero;
    access = KubeAccess(
      level: () => level,
      globalReadOnly: () => false,
      routeIdentity: () => route,
      clock: () => now,
    );
    api.addObjects(_pods, [pod('api-0'), pod('api-1')]);
    api.addObjects(_deployments, [
      {
        'metadata': {'name': 'api', 'namespace': 'shop'},
        'spec': {'replicas': 2},
      },
    ]);
    api.addObjects(_nodes, [
      {
        'metadata': {'name': 'k3d-hegilab-agent-1'},
        'spec': <String, dynamic>{},
      },
    ]);
  });

  tearDown(() async {
    for (final c in clients) {
      c.close();
    }
    clients.clear();
    access.dispose();
    await api.close();
  });

  /// uid objek di fake (prasyarat patch).
  String uidOf(KubeResourceType t, String? ns, String name) =>
      api.object(t, ns, name)?['metadata']['uid'] as String? ?? 'tidak-ada';

  String rvOf(KubeResourceType t, String? ns, String name) =>
      api.object(t, ns, name)!['metadata']['resourceVersion'] as String;

  MutationRequest labelPod(String name, {String value = 'b'}) =>
      MutationRequest.patch(
        _pods,
        namespace: 'shop',
        name: name,
        body: {
          'metadata': {
            'uid': uidOf(_pods, 'shop', name),
            'labels': {'tim': value},
          },
        },
      );

  group('gerbang izin: tanpa izin yang cocok tidak ada byte terkirim', () {
    test('izin untuk objek lain', () async {
      final c = client();
      final g = await grant(labelPod('api-0'));
      await expectLater(
        c.mutate(labelPod('api-1'), grant: g, dryRun: true),
        throwsA(isA<AccessDenied>()),
      );
      expect(api.requestUris, isEmpty);
    });

    test('izin untuk verb atau subresource lain', () async {
      final c = client();
      final del = MutationRequest.delete(
        _pods,
        namespace: 'shop',
        name: 'api-0',
        uid: 'x',
      );
      final g = await grant(del, action: KubeAction.destructive);
      await expectLater(
        c.mutate(labelPod('api-0'), grant: g, dryRun: true),
        throwsA(isA<AccessDenied>()),
      );
      final scale = MutationRequest.patch(
        _deployments,
        namespace: 'shop',
        name: 'api',
        subresource: 'scale',
        body: {
          'metadata': {'resourceVersion': rvOf(_deployments, 'shop', 'api')},
          'spec': {'replicas': 3},
        },
      );
      final g2 = await grant(
        MutationRequest.patch(
          _deployments,
          namespace: 'shop',
          name: 'api',
          body: {
            'metadata': {'uid': uidOf(_deployments, 'shop', 'api')},
            'spec': {'replicas': 3},
          },
        ),
      );
      await expectLater(
        c.mutate(scale, grant: g2, dryRun: true),
        throwsA(isA<AccessDenied>()),
      );
      expect(api.requestUris, isEmpty);
    });

    test('izin untuk aksi bukan pengubah, walau targetnya sama', () async {
      final c = client();
      final r = labelPod('api-0');
      for (final a in [
        KubeAction.viewLogs,
        KubeAction.portForward,
        KubeAction.shell,
      ]) {
        final g = await grant(r, action: a);
        await expectLater(
          c.mutate(r, grant: g, dryRun: true),
          throwsA(isA<AccessDenied>()),
        );
      }
      expect(api.requestUris, isEmpty);
    });

    test('izin kedaluwarsa (lebih dari 30 detik belum dipakai)', () async {
      final c = client();
      final r = labelPod('api-0');
      final g = await grant(r);
      now += AccessGrant.lifetime + const Duration(seconds: 1);
      await expectLater(
        c.mutate(r, grant: g, dryRun: true),
        throwsA(isA<AccessDenied>()),
      );
      expect(api.requestUris, isEmpty);
    });

    test('tingkat menjadi Hanya-baca setelah izin keluar', () async {
      final c = client();
      final r = labelPod('api-0');
      final g = await grant(r);
      level = ProtectionLevel.readOnly;
      await expectLater(
        c.mutate(r, grant: g, dryRun: true),
        throwsA(isA<AccessDenied>()),
      );
      expect(api.requestUris, isEmpty);
    });

    test('Hati-hati lalu naik ke Produksi di antara dry-run dan permintaan '
        'nyata: izin tanpa nama yang diketik ditolak', () async {
      final c = client();
      final r = labelPod('api-0');
      final g = await grant(r);
      await c.mutate(r, grant: g, dryRun: true);
      level = ProtectionLevel.production;
      await expectLater(
        c.mutate(r, grant: g, dryRun: false),
        throwsA(isA<AccessDenied>()),
      );
      expect(api.mutations, hasLength(1));
      expect(api.object(_pods, 'shop', 'api-0')!['metadata']['labels'], isNull);
    });

    test('Produksi dengan nama yang diketik: lolos', () async {
      level = ProtectionLevel.production;
      final c = client();
      final r = labelPod('api-0');
      final g = await grant(r);
      expect(g.typedName, 'api-0');
      await c.mutate(r, grant: g, dryRun: true);
      await c.mutate(r, grant: g, dryRun: false);
      expect(api.object(_pods, 'shop', 'api-0')!['metadata']['labels'], {
        'tim': 'b',
      });
    });

    test('server atau jalur berganti setelah dry-run', () async {
      final c = client();
      final r = labelPod('api-0');
      final g = await grant(r);
      await c.mutate(r, grant: g, dryRun: true);
      route = 'jalur-2';
      await expectLater(
        c.mutate(r, grant: g, dryRun: false),
        throwsA(isA<AccessDenied>()),
      );
      expect(api.mutations, hasLength(1));
    });

    test(
      'izin dicek ulang tepat sebelum header dikirim (login lama)',
      () async {
        final release = Completer<void>();
        var runs = 0;
        final creds = KubeCredentialProvider(
          const KubeUser(
            name: 'u',
            exec: KubeExecConfig(command: 'login'),
          ),
          env: () async => {},
          run: (exe, args, {environment}) async {
            runs++;
            await release.future;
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
        final c = client(credentials: creds);
        final r = labelPod('api-0');
        final g = await grant(r);
        final f = c.mutate(r, grant: g, dryRun: true);
        await pumpEventQueue();
        expect(runs, 1);
        level = ProtectionLevel.readOnly;
        release.complete();
        await expectLater(f, throwsA(isA<AccessDenied>()));
        expect(api.requestUris, isEmpty);
      },
    );
  });

  group('dry-run dan sekali pakai', () {
    test('dryRun: true → ?dryRun=All dan objek tidak berubah; permintaan '
        'nyata tanpa dryRun', () async {
      final c = client();
      final r = labelPod('api-0');
      final g = await grant(r);
      final dry = await c.mutate(r, grant: g, dryRun: true);
      expect(dry.dryRun, isTrue);
      expect(dry.object!['metadata']['labels'], {'tim': 'b'});
      expect(api.mutations.single.uri.queryParameters, {'dryRun': 'All'});
      expect(api.object(_pods, 'shop', 'api-0')!['metadata']['labels'], isNull);

      final real = await c.mutate(r, grant: g, dryRun: false);
      expect(real.dryRun, isFalse);
      expect(api.mutations.last.uri.queryParameters, isEmpty);
      expect(api.mutations.last.method, 'PATCH');
      expect(api.mutations.last.uri.path, '/api/v1/namespaces/shop/pods/api-0');
      expect(api.object(_pods, 'shop', 'api-0')!['metadata']['labels'], {
        'tim': 'b',
      });
    });

    test('permintaan nyata tanpa dry-run yang berhasil ditolak', () async {
      final c = client();
      final r = labelPod('api-0');
      final g = await grant(r);
      await expectLater(
        c.mutate(r, grant: g, dryRun: false),
        throwsA(isA<AccessDenied>()),
      );
      expect(api.requestUris, isEmpty);
    });

    test('permintaan nyata harus sama dengan yang di-dry-run', () async {
      final c = client();
      final g = await grant(labelPod('api-0'));
      await c.mutate(labelPod('api-0'), grant: g, dryRun: true);
      await expectLater(
        c.mutate(labelPod('api-0', value: 'lain'), grant: g, dryRun: false),
        throwsA(isA<AccessDenied>()),
      );
      expect(api.mutations, hasLength(1));
    });

    test('dry-run yang gagal tidak membuka permintaan nyata', () async {
      final c = client();
      final r = labelPod('api-0');
      final g = await grant(r);
      api.rejectNextMutation(400, 'BadRequest', 'admission webhook menolak');
      await expectLater(
        c.mutate(r, grant: g, dryRun: true),
        throwsA(isA<KubeFailure>()),
      );
      await expectLater(
        c.mutate(r, grant: g, dryRun: false),
        throwsA(isA<AccessDenied>()),
      );
      expect(api.mutations, hasLength(1));
    });

    test('izin tidak bisa dipakai untuk permintaan nyata kedua', () async {
      final c = client();
      final r = labelPod('api-0');
      final g = await grant(r);
      await c.mutate(r, grant: g, dryRun: true);
      await c.mutate(r, grant: g, dryRun: false);
      await expectLater(
        c.mutate(r, grant: g, dryRun: false),
        throwsA(isA<AccessDenied>()),
      );
      // Dry-run lagi juga tidak: izinnya sudah habis.
      await expectLater(
        c.mutate(r, grant: g, dryRun: true),
        throwsA(isA<AccessDenied>()),
      );
      expect(api.mutations, hasLength(2));
    });

    test(
      'izin yang sudah dipakai di tempat lain tidak bisa dipakai di sini',
      () async {
        final c = client();
        final r = labelPod('api-0');
        final g = await grant(r);
        g.consume(KubeAction.mutate);
        await expectLater(
          c.mutate(r, grant: g, dryRun: true),
          throwsA(isA<AccessDenied>()),
        );
        expect(api.requestUris, isEmpty);
      },
    );

    test('query tidak boleh membawa dryRun sendiri', () async {
      final c = client();
      final r = MutationRequest.patch(
        _pods,
        namespace: 'shop',
        name: 'api-0',
        body: const {},
        query: const {'dryRun': 'All'},
        unconditional: true,
      );
      final g = await grant(r);
      await expectLater(
        c.mutate(r, grant: g, dryRun: false),
        throwsA(isA<ArgumentError>()),
      );
      expect(api.requestUris, isEmpty);
    });

    test(
      'dry-run terakhir yang gagal membatalkan dry-run lama yang berhasil',
      () async {
        final c = client();
        final r = labelPod('api-0');
        final g = await grant(r);
        await c.mutate(r, grant: g, dryRun: true);
        api.rejectNextMutation(400, 'BadRequest', 'webhook menolak sekarang');
        await expectLater(
          c.mutate(r, grant: g, dryRun: true),
          throwsA(isA<KubeFailure>()),
        );
        final before = api.mutations.length;
        await expectLater(
          c.mutate(r, grant: g, dryRun: false),
          throwsA(isA<AccessDenied>()),
        );
        expect(api.mutations.length, before);
      },
    );

    test('sambungan ditutup sesudah dry-run: permintaan nyata tidak dikirim, '
        'ditolak sebagai tidak terkirim', () async {
      final c = client();
      final r = labelPod('api-0');
      final g = await grant(r);
      await c.mutate(r, grant: g, dryRun: true);
      final before = api.mutations.length;
      c.close();
      await expectLater(
        c.mutate(r, grant: g, dryRun: false),
        throwsA(
          isA<AccessDenied>().having(
            (e) => e.reason,
            'reason',
            contains('tidak ada yang dikirim'),
          ),
        ),
      );
      expect(api.mutations.length, before);
    });
  });

  group('bentuk permintaan', () {
    test('body ditulis seperti encoding/json Go (dan kubectl): & < > U+2028 '
        'U+2029 dalam string sebagai \\u…, agar `test` JSON patch cocok '
        'dengan dokumen server', () {
      const command = 'migrate && serve <in >out \u2028\u2029';
      final body = [
        {'op': 'test', 'path': '/metadata/uid', 'value': 'u-1'},
        {
          'op': 'test',
          'path': '/spec/template',
          'value': {
            'spec': {
              'containers': [
                {
                  'command': ['sh', '-c', command],
                  'env': [
                    {'name': 'A', 'value': 'x\n\t"\\'},
                  ],
                },
              ],
            },
          },
        },
      ];
      final r = MutationRequest.patch(
        _deployments,
        namespace: 'shop',
        name: 'api',
        patch: PatchKind.json,
        body: body,
      );
      final text = r.bodyText!;
      expect(text, isNot(matches(RegExp('[&<>\u2028\u2029]'))));
      expect(
        text,
        contains(r'migrate \u0026\u0026 serve \u003cin \u003eout'),
      );
      expect(text, contains(r'\u2028\u2029'));
      expect(text, contains(r'x\n\t\"\\'));
      expect(jsonDecode(text), body);
    });

    test('body dibekukan saat dibuat: mengubah map sesudahnya tidak mengubah '
        'yang dikirim', () async {
      final c = client();
      final job = <String, dynamic>{
        'apiVersion': 'batch/v1',
        'kind': 'Job',
        'metadata': <String, dynamic>{'name': 'backup-manual-1'},
        'spec': <String, dynamic>{},
      };
      final r = MutationRequest.create(
        _jobs,
        namespace: 'shop',
        name: 'backup-manual-1',
        body: job,
      );
      (job['metadata'] as Map)['name'] = 'lain';
      (r.body! as Map)['metadata']['name'] = 'lain';
      final g = await grant(r);
      await c.mutate(r, grant: g, dryRun: true);
      await c.mutate(r, grant: g, dryRun: false);
      expect(api.object(_jobs, 'shop', 'lain'), isNull);
      expect(api.object(_jobs, 'shop', 'backup-manual-1'), isNotNull);
      for (final m in api.mutations) {
        expect((m.json! as Map)['metadata']['name'], 'backup-manual-1');
      }

      // Prasyarat hapus tidak bisa dibuang lewat body.
      final del = MutationRequest.delete(
        _pods,
        namespace: 'shop',
        name: 'api-0',
        uid: 'uid-lama',
      );
      (del.body! as Map).remove('preconditions');
      final g2 = await grant(del, action: KubeAction.destructive);
      await expectLater(
        c.mutate(del, grant: g2, dryRun: true),
        throwsA(
          isA<KubeFailure>().having(
            (f) => f.kind,
            'kind',
            KubeFailureKind.conflict,
          ),
        ),
      );
      expect((api.mutations.last.json! as Map)['preconditions'], {
        'uid': 'uid-lama',
      });
      expect(api.object(_pods, 'shop', 'api-0'), isNotNull);
    });

    test('patch tanpa prasyarat uid/resourceVersion ditolak saat dibuat', () {
      for (final (kind, body) in <(PatchKind, Object)>[
        (
          PatchKind.merge,
          {
            'spec': {'replicas': 1},
          },
        ),
        (
          PatchKind.strategic,
          {
            'metadata': {'uid': ''},
          },
        ),
        (
          PatchKind.json,
          [
            {'op': 'replace', 'path': '/spec/replicas', 'value': 1},
          ],
        ),
        (
          PatchKind.json,
          [
            {'op': 'test', 'path': '/spec/replicas', 'value': 1},
          ],
        ),
      ]) {
        expect(
          () => MutationRequest.patch(
            _deployments,
            namespace: 'shop',
            name: 'api',
            body: body,
            patch: kind,
          ),
          throwsArgumentError,
          reason: '$kind $body',
        );
      }
      for (final (kind, body) in <(PatchKind, Object)>[
        (
          PatchKind.merge,
          {
            'metadata': {'resourceVersion': '5'},
          },
        ),
        (
          PatchKind.strategic,
          {
            'metadata': {'uid': 'u'},
          },
        ),
        (
          PatchKind.json,
          [
            {'op': 'test', 'path': '/metadata/resourceVersion', 'value': '5'},
          ],
        ),
      ]) {
        MutationRequest.patch(
          _deployments,
          namespace: 'shop',
          name: 'api',
          body: body,
          patch: kind,
        );
      }
      MutationRequest.patch(
        _deployments,
        namespace: 'shop',
        name: 'api',
        body: const {'spec': <String, dynamic>{}},
        unconditional: true,
      );
    });

    test('Content-Type mengikuti PatchKind', () async {
      final c = client();
      final cases = {
        PatchKind.merge: (
          'application/merge-patch+json',
          <String, dynamic>{
            'metadata': {'uid': uidOf(_deployments, 'shop', 'api')},
            'spec': {'replicas': 3},
          },
        ),
        PatchKind.strategic: (
          'application/strategic-merge-patch+json',
          <String, dynamic>{
            'metadata': {'uid': uidOf(_deployments, 'shop', 'api')},
            'spec': {'replicas': 4},
          },
        ),
        PatchKind.json: (
          'application/json-patch+json',
          [
            {
              'op': 'test',
              'path': '/metadata/uid',
              'value': uidOf(_deployments, 'shop', 'api'),
            },
            {'op': 'replace', 'path': '/spec/replicas', 'value': 5},
          ],
        ),
      };
      for (final MapEntry(key: kind, value: (type, body)) in cases.entries) {
        final r = MutationRequest.patch(
          _deployments,
          namespace: 'shop',
          name: 'api',
          body: body,
          patch: kind,
        );
        expect(r.patch, kind);
        final g = await grant(r);
        await c.mutate(r, grant: g, dryRun: true);
        await c.mutate(r, grant: g, dryRun: false);
        expect(api.mutations.last.contentType, type);
      }
      expect(api.object(_deployments, 'shop', 'api')!['spec']['replicas'], 5);
    });

    test('subresource scale dan node tanpa namespace', () async {
      final c = client();
      final scale = MutationRequest.patch(
        _deployments,
        namespace: 'shop',
        name: 'api',
        subresource: 'scale',
        body: {
          'metadata': {'resourceVersion': rvOf(_deployments, 'shop', 'api')},
          'spec': {'replicas': 0},
        },
      );
      expect(scale.verb, 'patch');
      final g = await grant(scale, action: KubeAction.destructive);
      await c.mutate(scale, grant: g, dryRun: true);
      final res = await c.mutate(scale, grant: g, dryRun: false);
      expect(res.object!['kind'], 'Scale');
      expect(
        api.mutations.last.uri.path,
        '/apis/apps/v1/namespaces/shop/deployments/api/scale',
      );
      expect(api.object(_deployments, 'shop', 'api')!['spec']['replicas'], 0);

      final cordon = MutationRequest.patch(
        _nodes,
        name: 'k3d-hegilab-agent-1',
        body: {
          'metadata': {'uid': uidOf(_nodes, null, 'k3d-hegilab-agent-1')},
          'spec': {'unschedulable': true},
        },
      );
      final g2 = await grant(cordon);
      await c.mutate(cordon, grant: g2, dryRun: true);
      await c.mutate(cordon, grant: g2, dryRun: false);
      expect(api.mutations.last.uri.path, '/api/v1/nodes/k3d-hegilab-agent-1');
      expect(api.object(_nodes, null, 'k3d-hegilab-agent-1')!['spec'], {
        'unschedulable': true,
      });
    });

    test(
      'create: POST ke koleksi; nama di body harus sama dengan target',
      () async {
        final c = client();
        final job = {
          'apiVersion': 'batch/v1',
          'kind': 'Job',
          'metadata': {'name': 'backup-manual-1'},
          'spec': <String, dynamic>{},
        };
        final r = MutationRequest.create(
          _jobs,
          namespace: 'shop',
          name: 'backup-manual-1',
          body: job,
        );
        expect((r.method, r.verb), ('POST', 'create'));
        final g = await grant(r);
        await c.mutate(r, grant: g, dryRun: true);
        expect(api.object(_jobs, 'shop', 'backup-manual-1'), isNull);
        final res = await c.mutate(r, grant: g, dryRun: false);
        expect(res.object!['metadata']['name'], 'backup-manual-1');
        expect(
          api.mutations.last.uri.path,
          '/apis/batch/v1/namespaces/shop/jobs',
        );
        expect(api.mutations.last.contentType, 'application/json');
        expect(api.object(_jobs, 'shop', 'backup-manual-1'), isNotNull);

        expect(
          () => MutationRequest.create(
            _jobs,
            namespace: 'shop',
            name: 'lain',
            body: job,
          ),
          throwsArgumentError,
        );
        expect(
          () => MutationRequest.create(
            _jobs,
            namespace: 'shop',
            name: 'x',
            body: const {
              'metadata': {'generateName': 'x-'},
            },
          ),
          throwsArgumentError,
        );
      },
    );

    test(
      'delete membawa prasyarat uid/resourceVersion dan propagasi',
      () async {
        final c = client();
        final meta = api.object(_pods, 'shop', 'api-0')!['metadata'] as Map;
        final r = MutationRequest.delete(
          _pods,
          namespace: 'shop',
          name: 'api-0',
          uid: meta['uid'] as String,
          resourceVersion: meta['resourceVersion'] as String,
        );
        expect((r.method, r.verb), ('DELETE', 'delete'));
        final g = await grant(r, action: KubeAction.destructive);
        await c.mutate(r, grant: g, dryRun: true);
        // Lab k3s v1.31: DELETE dengan body DeleteOptions mengabaikan
        // `?dryRun=All` dan benar-benar menghapus; dry-run-nya harus ada di
        // body juga.
        expect(api.object(_pods, 'shop', 'api-0'), isNotNull);
        final dry = api.mutations.last;
        expect(dry.uri.queryParameters['dryRun'], 'All');
        expect((dry.json as Map)['dryRun'], ['All']);
        await c.mutate(r, grant: g, dryRun: false);
        expect(api.object(_pods, 'shop', 'api-0'), isNull);
        final sent = api.mutations.last;
        expect(sent.method, 'DELETE');
        expect(sent.json, {
          'apiVersion': 'v1',
          'kind': 'DeleteOptions',
          'propagationPolicy': 'Background',
          'preconditions': {
            'uid': meta['uid'],
            'resourceVersion': meta['resourceVersion'],
          },
        });

        expect(
          () => MutationRequest.delete(_pods, namespace: 'shop', name: 'api-1'),
          throwsArgumentError,
        );
        expect(
          () => MutationRequest.delete(
            _pods,
            namespace: 'shop',
            name: 'api-1',
            uid: 'u',
            propagation: 'Semua',
          ),
          throwsArgumentError,
        );
      },
    );

    test('pod pengganti bernama sama: hapus dengan uid lama ditolak', () async {
      final c = client();
      final old = api.object(_pods, 'shop', 'api-1')!['metadata']['uid'];
      api.emit(_pods, pod('api-1'), event: 'DELETED');
      api.emit(_pods, pod('api-1'));
      expect(
        api.object(_pods, 'shop', 'api-1')!['metadata']['uid'],
        isNot(old),
      );
      final r = MutationRequest.delete(
        _pods,
        namespace: 'shop',
        name: 'api-1',
        uid: old as String,
      );
      final g = await grant(r, action: KubeAction.destructive);
      await expectLater(
        c.mutate(r, grant: g, dryRun: true),
        throwsA(
          isA<KubeFailure>().having(
            (f) => f.kind,
            'kind',
            KubeFailureKind.conflict,
          ),
        ),
      );
      expect(api.object(_pods, 'shop', 'api-1'), isNotNull);
    });

    test('evict: POST pods/<nama>/eviction dengan prasyarat uid', () async {
      final c = client();
      final uid = api.object(_pods, 'shop', 'api-0')!['metadata']['uid'];
      final r = MutationRequest.evict(
        namespace: 'shop',
        name: 'api-0',
        uid: uid as String,
      );
      expect(
        (r.method, r.verb, r.subresource, r.type.plural),
        ('POST', 'create', 'eviction', 'pods'),
      );
      final g = await grant(r, action: KubeAction.destructive);
      await c.mutate(r, grant: g, dryRun: true);
      await c.mutate(r, grant: g, dryRun: false);
      final sent = api.mutations.last;
      expect(sent.uri.path, '/api/v1/namespaces/shop/pods/api-0/eviction');
      expect(sent.json, {
        'apiVersion': 'policy/v1',
        'kind': 'Eviction',
        'metadata': {'name': 'api-0', 'namespace': 'shop'},
        'deleteOptions': {
          'preconditions': {'uid': uid},
        },
      });
      expect(api.object(_pods, 'shop', 'api-0'), isNull);
      expect(
        () => MutationRequest.evict(namespace: 'shop', name: 'api-1'),
        throwsArgumentError,
      );
    });

    test('dry-run eviction: dryRun juga di deleteOptions (seperti kubectl '
        'drain), pod tetap ada; body nyata tanpa dryRun', () async {
      final c = client();
      final uid = api.object(_pods, 'shop', 'api-0')!['metadata']['uid'];
      final r = MutationRequest.evict(
        namespace: 'shop',
        name: 'api-0',
        uid: uid as String,
      );
      final g = await grant(r, action: KubeAction.destructive);
      await c.mutate(r, grant: g, dryRun: true);
      final dry = api.mutations.last;
      expect(dry.uri.queryParameters['dryRun'], 'All');
      expect(dry.json, {
        'apiVersion': 'policy/v1',
        'kind': 'Eviction',
        'metadata': {'name': 'api-0', 'namespace': 'shop'},
        'deleteOptions': {
          'preconditions': {'uid': uid},
          'dryRun': ['All'],
        },
      });
      expect(
        api.object(_pods, 'shop', 'api-0'),
        isNotNull,
        reason: 'dry-run tidak boleh mengevakuasi pod',
      );
      // Body nyata tetap seperti dibuat, dan sidik dry-run-nya cocok.
      expect(jsonDecode(r.bodyText!)['deleteOptions'], {
        'preconditions': {'uid': uid},
      });
      await c.mutate(r, grant: g, dryRun: false);
      expect((api.mutations.last.json as Map)['deleteOptions'], {
        'preconditions': {'uid': uid},
      });
      expect(api.object(_pods, 'shop', 'api-0'), isNull);
    });
  });

  group('pengulangan dan hasil tidak pasti', () {
    test('5xx yang tidak memastikan (500, 502, 504, 52x, 599, 503 tanpa '
        'Retry-After) pada permintaan nyata → MutationUncertain', () async {
      final c = client();
      final r = labelPod('api-0');
      final cases =
          <(int, String, Map<String, String>, Map<String, dynamic>?, bool)>[
            (504, 'Timeout', const {}, null, true),
            (500, 'InternalError', const {}, null, true),
            (502, 'BadGateway', const {}, null, true),
            (503, 'ServiceUnavailable', const {}, null, true),
            // Gateway di depan API server (Cloudflare 520-524, LB 598/599):
            // body sudah diteruskan, hasilnya tidak diketahui.
            (520, 'Unknown', const {}, null, true),
            (524, 'Timeout', const {}, null, true),
            (599, 'Timeout', const {}, null, true),
            // Tidak dipahami sama sekali: pasti tidak diterapkan.
            (501, 'NotImplemented', const {}, null, false),
            (505, 'VersionNotSupported', const {}, null, false),
            (
              503,
              'ServiceUnavailable',
              const {'Retry-After': '2'},
              null,
              false,
            ),
            (
              503,
              'ServiceUnavailable',
              const {},
              {'retryAfterSeconds': 2},
              false,
            ),
            (422, 'Invalid', const {}, null, false),
            (409, 'Conflict', const {}, null, false),
          ];
      for (final (code, reason, headers, details, uncertain) in cases) {
        final g = await grant(r);
        await c.mutate(r, grant: g, dryRun: true);
        api.rejectNextMutation(
          code,
          reason,
          'the server may still be processing the request',
          headers: headers,
          details: details,
        );
        final before = api.mutations.length;
        Object? error;
        try {
          await c.mutate(r, grant: g, dryRun: false);
        } catch (e) {
          error = e;
        }
        expect(
          error,
          uncertain ? isA<MutationUncertain>() : isA<KubeFailure>(),
          reason: '$code $headers $details',
        );
        if (error is MutationUncertain) {
          expect(error.failure.full, contains('tidak bisa dipastikan'));
          expect(error.failure.status, code);
        }
        // Tidak pernah diulang.
        expect(api.mutations.length, before + 1);
      }
    });

    test('504, 520 dan 524 pada dry-run tetap KubeFailure biasa', () async {
      final c = client();
      final r = labelPod('api-0');
      for (final code in [504, 520, 524]) {
        final g = await grant(r);
        api.rejectNextMutation(code, 'Timeout', 'still processing');
        await expectLater(
          c.mutate(r, grant: g, dryRun: true),
          throwsA(isA<KubeFailure>().having((f) => f.status, 'status', code)),
        );
      }
    });

    test('401 sebelum body dibaca → login ulang, kirim sekali lagi', () async {
      var runs = 0;
      final creds = KubeCredentialProvider(
        const KubeUser(
          name: 'u',
          exec: KubeExecConfig(command: 'login'),
        ),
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
      final c = client(credentials: creds);
      final r = labelPod('api-0');
      final g = await grant(r);
      await c.mutate(r, grant: g, dryRun: true);
      api.requiredToken = 'tok-2';
      final res = await c.mutate(r, grant: g, dryRun: false);
      expect(res.object!['metadata']['labels'], {'tim': 'b'});
      expect(runs, 2);
      // Dry-run, lalu permintaan nyata dua kali: yang pertama ditolak 401.
      expect(api.authorizations, [
        'Bearer tok-1',
        'Bearer tok-1',
        'Bearer tok-2',
      ]);
      expect(api.requestUris, hasLength(3));
    });

    test(
      'putus setelah body diterima → MutationUncertain, tidak diulang',
      () async {
        final c = client();
        final r = labelPod('api-0');
        final g = await grant(r);
        await c.mutate(r, grant: g, dryRun: true);
        api.dropNextMutationAfterBody = true;
        Object? error;
        try {
          await c.mutate(r, grant: g, dryRun: false);
        } catch (e) {
          error = e;
        }
        expect(error, isA<MutationUncertain>());
        final f = (error! as MutationUncertain).failure;
        expect(f.full, contains('tidak bisa dipastikan'));
        expect(f.full, isNot(contains(_token)));
        expect(api.mutations, hasLength(2));
        await pumpEventQueue();
        expect(api.mutations, hasLength(2));
        // Izinnya habis: mengulang harus lewat izin baru.
        await expectLater(
          c.mutate(r, grant: g, dryRun: false),
          throwsA(isA<AccessDenied>()),
        );
        expect(api.mutations, hasLength(2));
      },
    );

    test('server diam setelah body terkirim → MutationUncertain', () async {
      final c = client(requestTimeout: const Duration(milliseconds: 300));
      final r = labelPod('api-0');
      final g = await grant(r);
      await c.mutate(r, grant: g, dryRun: true);
      api.latency = const Duration(seconds: 2);
      await expectLater(
        c.mutate(r, grant: g, dryRun: false),
        throwsA(isA<MutationUncertain>()),
      );
      expect(api.requestUris, hasLength(2));
    });

    test(
      'dry-run yang putus bukan "tidak pasti": tidak ada yang berubah',
      () async {
        final c = client();
        final r = labelPod('api-0');
        final g = await grant(r);
        api.dropNextMutationAfterBody = true;
        await expectLater(
          c.mutate(r, grant: g, dryRun: true),
          throwsA(
            isA<KubeFailure>().having(
              (f) => f.kind,
              'kind',
              KubeFailureKind.unreachable,
            ),
          ),
        );
        expect(api.mutations, hasLength(1));
      },
    );

    test('login gagal sebelum terkirim → KubeFailure biasa', () async {
      final creds = KubeCredentialProvider(
        const KubeUser(
          name: 'u',
          exec: KubeExecConfig(command: 'login'),
        ),
        env: () async => {},
        run: (exe, args, {environment}) async => ProcessResult(1, 1, '', 'x'),
      );
      final c = client(credentials: creds);
      final r = labelPod('api-0');
      final g = await grant(r);
      await expectLater(
        c.mutate(r, grant: g, dryRun: true),
        throwsA(
          isA<KubeFailure>().having(
            (f) => f.kind,
            'kind',
            KubeFailureKind.auth,
          ),
        ),
      );
      expect(api.requestUris, isEmpty);
    });
  });

  group('jawaban server', () {
    test(
      '409 (resourceVersion basi) → konflik "objek sudah berubah"',
      () async {
        final c = client();
        final r = MutationRequest.patch(
          _deployments,
          namespace: 'shop',
          name: 'api',
          body: {
            'metadata': {'resourceVersion': '1'},
            'spec': {'replicas': 9},
          },
        );
        final g = await grant(r);
        await expectLater(
          c.mutate(r, grant: g, dryRun: true),
          throwsA(
            isA<KubeFailure>()
                .having((f) => f.kind, 'kind', KubeFailureKind.conflict)
                .having((f) => f.status, 'status', 409)
                .having((f) => f.message, 'message', contains('sudah berubah')),
          ),
        );
      },
    );

    test('422 → details.causes (field + pesan)', () async {
      final c = client();
      final r = labelPod('api-0');
      final g = await grant(r);
      final message =
          'Deployment.apps "api" is invalid: spec.replicas: Invalid value: '
          '-1: must be greater than or equal to 0';
      api.rejectNextMutation(
        422,
        'Invalid',
        message,
        details: {
          'name': 'api',
          'group': 'apps',
          'kind': 'Deployment',
          'causes': [
            {
              'reason': 'FieldValueInvalid',
              'message':
                  'Invalid value: -1: must be greater than or equal to 0',
              'field': 'spec.replicas',
            },
            {'reason': 'FieldValueRequired', 'message': 'Required value'},
          ],
        },
      );
      try {
        await c.mutate(r, grant: g, dryRun: true);
        fail('harus ditolak');
      } on KubeFailure catch (f) {
        expect(f.status, 422);
        expect(f.message, contains(message));
        expect(f.causes, hasLength(2));
        expect(f.causes.first.field, 'spec.replicas');
        expect(
          f.causes.first.message,
          'Invalid value: -1: must be greater than or equal to 0',
        );
        expect(f.causes.last.field, isNull);
        expect(f.causes.last.message, 'Required value');
      }
    });

    test('pesan penolakan webhook tampil utuh, juga yang panjang', () async {
      final c = client();
      final r = labelPod('api-0');
      final g = await grant(r);
      final long =
          'admission webhook "policy.example.com" denied the request: '
          '${List.filled(40, 'label tim wajib diisi.').join(' ')} AKHIR';
      api.rejectNextMutation(400, 'BadRequest', long);
      await expectLater(
        c.mutate(r, grant: g, dryRun: true),
        throwsA(
          isA<KubeFailure>().having(
            (f) => f.message,
            'message',
            contains(long),
          ),
        ),
      );
      // Webhook menolak dengan 403 (bawaan API server): bukan soal RBAC.
      final g2 = await grant(r);
      api.rejectNextMutation(403, 'Forbidden', long);
      await expectLater(
        c.mutate(r, grant: g2, dryRun: true),
        throwsA(
          isA<KubeFailure>()
              .having((f) => f.message, 'message', contains(long))
              .having(
                (f) => f.message,
                'message',
                isNot(contains('Tidak ada izin')),
              ),
        ),
      );
    });

    test('403 RBAC → verb, resource, dan namespace disebut', () async {
      final c = client();
      api.forbid('/api/v1/namespaces/shop/pods');
      final r = MutationRequest.delete(
        _pods,
        namespace: 'shop',
        name: 'api-0',
        uid: 'u',
      );
      final g = await grant(r, action: KubeAction.destructive);
      await expectLater(
        c.mutate(r, grant: g, dryRun: true),
        throwsA(
          isA<KubeFailure>()
              .having((f) => f.kind, 'kind', KubeFailureKind.forbidden)
              .having((f) => f.message, 'message', contains('delete'))
              .having((f) => f.message, 'message', contains('pods'))
              .having((f) => f.message, 'message', contains('"shop"')),
        ),
      );
    });

    test('429 → retryAfter dari header Retry-After', () async {
      final c = client();
      final r = labelPod('api-0');
      final g = await grant(r);
      api.rejectNextMutation(
        429,
        'TooManyRequests',
        'too many requests',
        headers: {'Retry-After': '7'},
      );
      await expectLater(
        c.mutate(r, grant: g, dryRun: true),
        throwsA(
          isA<KubeFailure>()
              .having((f) => f.kind, 'kind', KubeFailureKind.server)
              .having(
                (f) => f.retryAfter,
                'retryAfter',
                const Duration(seconds: 7),
              )
              .having((f) => f.full, 'full', contains('7 detik')),
        ),
      );
      // Tanpa header: dari details.retryAfterSeconds.
      final g2 = await grant(r);
      api.rejectNextMutation(
        429,
        'TooManyRequests',
        'too many requests',
        details: {'retryAfterSeconds': 3},
      );
      await expectLater(
        c.mutate(r, grant: g2, dryRun: true),
        throwsA(
          isA<KubeFailure>().having(
            (f) => f.retryAfter,
            'retryAfter',
            const Duration(seconds: 3),
          ),
        ),
      );
    });

    test('header Warning masuk warnings, tanpa kode dan tanda kutip', () async {
      final c = client();
      api.mutationWarnings.addAll([
        '299 - "spec.template: metadata.labels tidak dipakai"',
        '299 - "kata \\"kutip\\" di dalam", 299 - "peringatan kedua"',
      ]);
      final r = labelPod('api-0');
      final g = await grant(r);
      final dry = await c.mutate(r, grant: g, dryRun: true);
      expect(dry.warnings, [
        'spec.template: metadata.labels tidak dipakai',
        'kata "kutip" di dalam',
        'peringatan kedua',
      ]);
      final real = await c.mutate(r, grant: g, dryRun: false);
      expect(real.warnings, hasLength(3));
    });

    test(
      'header Warning pada penolakan ikut di KubeFailure.warnings',
      () async {
        final c = client();
        api.mutationWarnings.add('299 - "field lama sudah usang"');
        api.rejectNextMutation(422, 'Invalid', 'spec.replicas: Invalid value');
        final r = labelPod('api-0');
        final g = await grant(r);
        await expectLater(
          c.mutate(r, grant: g, dryRun: true),
          throwsA(
            isA<KubeFailure>().having((f) => f.status, 'status', 422).having(
              (f) => f.warnings,
              'warnings',
              ['field lama sudah usang'],
            ),
          ),
        );
      },
    );
  });

  test('token tidak pernah ada di URL, pesan, atau galat', () async {
    final c = client();
    final errors = <Object>[];
    final r = labelPod('api-0');
    final g = await grant(r);
    await c.mutate(r, grant: g, dryRun: true);
    api.dropNextMutationAfterBody = true;
    try {
      await c.mutate(r, grant: g, dryRun: false);
    } catch (e) {
      errors.add(e);
    }
    for (final code in [403, 409, 422, 429, 500]) {
      final g2 = await grant(r);
      api.rejectNextMutation(code, 'X', 'ditolak');
      try {
        await c.mutate(r, grant: g2, dryRun: true);
      } catch (e) {
        errors.add(e);
      }
    }
    try {
      await c.mutate(r, grant: g, dryRun: false);
    } catch (e) {
      errors.add(e);
    }
    expect(errors, hasLength(7));
    for (final e in errors) {
      final text = e is MutationUncertain
          ? e.failure.full
          : e is KubeFailure
          ? e.full
          : '$e';
      expect(text, isNot(contains(_token)));
      expect('$e', isNot(contains(_token)));
    }
    for (final u in api.requestUris) {
      expect('$u', isNot(contains(_token)));
    }
    for (final m in api.mutations) {
      expect(m.body, isNot(contains(_token)));
    }
    expect(api.authorizations.toSet(), {'Bearer $_token'});
  });

  group('satu-satunya pintu', () {
    test(
      'tidak ada POST/PUT/PATCH/DELETE di lib/ selain di mutate dan can',
      () {
        final violations = <String>[];
        for (final f in Directory('lib').listSync(recursive: true)) {
          if (f is! File || !f.path.endsWith('.dart')) continue;
          final rel = f.path.replaceAll(r'\', '/');
          violations.addAll(mutatingCallSites(rel, f.readAsStringSync()));
        }
        expect(violations, isEmpty);
      },
    );

    test('pemindai benar-benar menangkap pelanggaran', () {
      const ok = '''
class MutationRequest {
  MutationRequest.patch() : method = 'PATCH';
}
class KubeClient {
  Future<bool> can(String verb, {String? name}) async {
    final j = await _json(
      'POST',
      '/apis/authorization.k8s.io/v1/selfsubjectaccessreviews',
    );
  }

  Future<MutationResult> mutate(MutationRequest r) async {
    final (res, d) = await _send(r.method, path);
  }

  Future<Map<String, dynamic>> _json(String method, String path) async {
    final (res, d) = await _send(method, path);
  }

  Future<HttpClientResponse> _attempt(String method) async {
    final req = await _http.openUrl(method, uri);
  }
}
KubeRequestInfo _requestInfo(String method) {
  final verb = switch (method) {
    'POST' => 'create',
    'DELETE' => 'delete',
  };
}
''';
      expect(mutatingCallSites('lib/src/kube/kube_client.dart', ok), isEmpty);
      for (final bad in [
        "Future<void> x() => _json('DELETE', p);",
        'Future<void> x() => _send("PUT", p);',
        "void x() { final m = 'PATCH'; }",
        'void x() => http.deleteUrl(u);',
        "void x() => http.openUrl('POST', u);",
        'void x() => _send(method, p);',
      ]) {
        expect(
          mutatingCallSites('lib/src/kube/kube_client.dart', '$ok\n$bad'),
          isNotEmpty,
          reason: bad,
        );
      }
      for (final bad in [
        "void x() => _json('DELETE', p);",
        "void x() { final m = 'PATCH'; }",
        'void x() => client.deleteUrl(u);',
      ]) {
        expect(mutatingCallSites('lib/src/lain.dart', bad), isNotEmpty);
      }
      // `can` dengan POST kedua, atau `_requestInfo` yang mengirim, ditolak.
      expect(
        mutatingCallSites(
          'lib/src/kube/kube_client.dart',
          ok.replaceFirst(
            "      '/apis/authorization",
            "      'POST',\n      '/apis/authorization",
          ),
        ),
        isNotEmpty,
      );
    });
  });
}

/// Tempat di [source] (berkas [path]) yang bisa mengirim permintaan pengubah
/// di luar pintunya. Yang dikecualikan, hanya di `kube_client.dart`:
/// - `class MutationRequest`: konstruktornya menamai metodenya;
/// - `can`: satu `'POST'` untuk SelfSubjectAccessReview;
/// - `_requestInfo`: peta metode → verb untuk pesan galat (tidak mengirim).
/// Selain itu setiap pemanggilan `_send`/`_json` harus memakai `'GET'`,
/// kecuali `_send(r.method, …)` di `mutate`, dan `openUrl` hanya di
/// `_attempt` dengan variabel `method` (dasar milik `_send`).
List<String> mutatingCallSites(String path, String source) {
  final out = <String>[];
  final inClient = path.endsWith('lib/src/kube/kube_client.dart');
  final allowed = <(String, int, int)>[];
  if (inClient) {
    for (final (name, decl) in [
      ('MutationRequest', RegExp(r'^class MutationRequest\b', multiLine: true)),
      ('can', RegExp(r'^  Future<bool> can\(', multiLine: true)),
      (
        'mutate',
        RegExp(r'^  Future<MutationResult> mutate\(', multiLine: true),
      ),
      (
        '_json',
        RegExp(r'^  Future<Map<String, dynamic>> _json\(', multiLine: true),
      ),
      (
        '_attempt',
        RegExp(r'^  Future<HttpClientResponse> _attempt\(', multiLine: true),
      ),
      (
        '_requestInfo',
        RegExp(r'^KubeRequestInfo _requestInfo\(', multiLine: true),
      ),
    ]) {
      final m = decl.firstMatch(source);
      if (m == null) continue;
      allowed.add((name, m.start, _blockEnd(source, m.end)));
    }
  }
  String? region(int i) {
    for (final (name, start, end) in allowed) {
      if (i >= start && i < end) return name;
    }
    return null;
  }

  int line(int i) => '\n'.allMatches(source.substring(0, i)).length + 1;

  final literal = RegExp(r'''(['"])(POST|PUT|PATCH|DELETE)\1''');
  var canPosts = 0;
  for (final m in literal.allMatches(source)) {
    final where = region(m.start);
    if (where == 'MutationRequest') continue;
    if (where == '_requestInfo' &&
        RegExp(r'^\s*$').hasMatch(_lineBefore(source, m.start)) &&
        source.startsWith(' =>', m.end)) {
      continue;
    }
    if (where == 'can' && m[2] == 'POST' && ++canPosts == 1) continue;
    out.add('$path:${line(m.start)}: ${m[0]}');
  }
  for (final m in RegExp(
    r'\.(postUrl|putUrl|patchUrl|deleteUrl)\(',
  ).allMatches(source)) {
    out.add('$path:${line(m.start)}: ${m[0]}');
  }
  // `_send`, `_json`, dan `openUrl` milik HttpClient hanya dipakai di
  // `kube_client.dart`; di berkas lain nama itu fungsi lain (tmux, browser).
  if (!inClient) return out;
  for (final m in RegExp(r'\b_(send|json)\(\s*([^,\s]+)').allMatches(source)) {
    final arg = m[2]!;
    if (arg == "'GET'") continue;
    final where = region(m.start);
    if (where == 'mutate' && m[1] == 'send' && arg == 'r.method') continue;
    if (where == 'can' && m[1] == 'json' && arg == "'POST'") continue;
    // Dasar milik `_json`: meneruskan metode pemanggilnya.
    if (where == '_json' && m[1] == 'send' && arg == 'method') continue;
    // Deklarasi `_json(String method, …)` / `_send(String method, …)`.
    if (arg == 'String') continue;
    out.add('$path:${line(m.start)}: ${m[0]}');
  }
  for (final m in RegExp(r'\bopenUrl\(\s*([^,\s]+)').allMatches(source)) {
    if (region(m.start) == '_attempt' && m[1] == 'method') continue;
    out.add('$path:${line(m.start)}: ${m[0]}');
  }
  return out;
}

String _lineBefore(String s, int i) {
  final start = s.lastIndexOf('\n', i - 1) + 1;
  return s.substring(start, i);
}

/// Akhir badan deklarasi yang dimulai sebelum [from]: bila [from] tepat
/// sesudah `(`, daftar parameternya dilewati dulu (bisa memuat `{…}`
/// parameter bernama). Kurung dihitung kasar; cukup untuk kode terformat.
int _blockEnd(String s, int from) {
  var i0 = from;
  if (s[from - 1] == '(') {
    var parens = 1;
    while (i0 < s.length && parens > 0) {
      if (s[i0] == '(') parens++;
      if (s[i0] == ')') parens--;
      i0++;
    }
  }
  final open = s.indexOf('{', i0);
  if (open < 0) return s.length;
  var depth = 0;
  for (var i = open; i < s.length; i++) {
    final ch = s[i];
    if (ch == '{') depth++;
    if (ch == '}' && --depth == 0) return i + 1;
  }
  return s.length;
}
