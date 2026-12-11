// Perlengkapan tes widget tab cluster: sesi ke FakeKubeApi (loopback), objek
// contoh, dan `pumpUntil` untuk menunggu I/O sungguhan dari dalam
// `testWidgets` (zona fake-async).
//
// Tidak membaca ~/.kube dan tidak menjalankan shell: environment selalu
// kosong, kredensial berupa token tetap.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';

import 'fake_kube_api.dart';

/// Binding `testWidgets` memasang HttpClient tiruan global (semua permintaan
/// → 400). Tab cluster bicara HTTP sungguhan ke FakeKubeApi di 127.0.0.1,
/// jadi lepaskan tiruan itu. Panggil dari `setUpAll`.
void useRealHttpForFakeApi() {
  HttpOverrides.global = null;
}

/// Tunggu sampai [cond] benar: bergantian memberi waktu nyata (I/O soket,
/// isolate) dan memajukan waktu palsu (timer notifikasi store, frame).
Future<void> pumpUntil(
  WidgetTester tester,
  bool Function() cond, {
  Duration timeout = const Duration(seconds: 20),
  String reason = '',
}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > timeout) {
      fail('Waktu habis menunggu: $reason');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
}

/// Jalankan [n] putaran I/O nyata + frame (untuk "tidak ada yang berubah").
Future<void> pumpReal(WidgetTester tester, [int n = 10]) async {
  for (var i = 0; i < n; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
}

KubeContext fakeContext(
  FakeKubeApi api, {
  String name = 'lab',
  String? namespace,
}) => KubeContext(
  sourcePath: '/tes/config',
  name: name,
  cluster: KubeCluster(name: name, server: api.url),
  user: const KubeUser(name: 'u', token: 'tok-1'),
  namespace: namespace,
);

/// Sesi ke [api]: dial langsung ke loopback, environment kosong.
ClusterSession fakeSession(
  FakeKubeApi api, {
  String name = 'lab',
  String? namespace,
  ClusterSettings? settings,
  Future<Map<String, String>> Function()? environment,
}) {
  final ctx = fakeContext(api, name: name, namespace: namespace);
  return ClusterSession(
    ctx,
    settings ?? ClusterSettings(contextKey: ctx.key),
    openSsh: (_) => throw StateError('tidak ada SSH di tes'),
    environment: environment ?? () async => const {},
    dialer: (_, _) => directDialer(),
  );
}

final _created = DateTime.now().toUtc().subtract(const Duration(hours: 3));

/// Pod contoh. [state]: `running`, `crash`, `pending`, `oom`.
Map<String, dynamic> pod(
  String name, {
  String namespace = 'default',
  String state = 'running',
  int restarts = 0,
  String node = 'node-1',
  DateTime? created,
}) {
  final running = state == 'running';
  return {
    'metadata': {
      'name': name,
      'namespace': namespace,
      'creationTimestamp': (created ?? _created).toIso8601String(),
    },
    'spec': {
      'nodeName': node,
      'containers': [
        {'name': 'app', 'image': 'nginx:1.27'},
      ],
    },
    'status': {
      'phase': switch (state) {
        'pending' => 'Pending',
        _ => 'Running',
      },
      if (state != 'pending')
        'containerStatuses': [
          {
            'name': 'app',
            'ready': running,
            'restartCount': restarts,
            'state': switch (state) {
              'crash' => {
                'waiting': {'reason': 'CrashLoopBackOff'},
              },
              'oom' => {
                'terminated': {'reason': 'OOMKilled', 'exitCode': 137},
              },
              _ => {
                'running': {'startedAt': _created.toIso8601String()},
              },
            },
            if (state == 'oom')
              'lastState': {
                'terminated': {'reason': 'OOMKilled', 'exitCode': 137},
              },
            if (state == 'crash')
              'lastState': {
                'terminated': {'reason': 'Error', 'exitCode': 1},
              },
          },
        ],
    },
  };
}

Map<String, dynamic> namespaceObj(String name) => {
  'metadata': {'name': name},
  'status': {'phase': 'Active'},
};

/// Isi lab contoh: namespace team-a/team-b + beberapa pod berstatus beragam.
void seedLab(FakeKubeApi api) {
  api.addObjects(FakeKubeApi.namespaces, [
    namespaceObj('team-a'),
    namespaceObj('team-b'),
  ]);
  api.addObjects(FakeKubeApi.pods, [
    pod('web-7d9f-abcde', node: 'node-1'),
    pod('web-7d9f-fghij', node: 'node-2'),
    pod('worker-crash', state: 'crash', restarts: 14),
    pod('batch-pending', state: 'pending', node: ''),
    pod('cache-oom', state: 'oom', restarts: 3),
    pod('coredns-5d78', namespace: 'kube-system'),
    pod('api-0', namespace: 'team-a'),
    pod('api-1', namespace: 'team-a'),
    pod('db-0', namespace: 'team-b'),
  ]);
  api.addObjects(FakeKubeApi.deployments, [
    {
      'metadata': {
        'name': 'web',
        'namespace': 'default',
        'creationTimestamp': _created.toIso8601String(),
      },
      'spec': {'replicas': 2},
      'status': {
        'replicas': 2,
        'readyReplicas': 2,
        'updatedReplicas': 2,
        'availableReplicas': 2,
      },
    },
  ]);
}
