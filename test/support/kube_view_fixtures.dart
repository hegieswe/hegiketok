// Perlengkapan tes widget tab cluster: sesi ke FakeKubeApi (loopback), objek
// contoh, dan `pumpUntil` untuk menunggu I/O sungguhan dari dalam
// `testWidgets` (zona fake-async).
//
// Tidak membaca ~/.kube dan tidak menjalankan shell: environment selalu
// kosong, kredensial berupa token tetap.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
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
    openSsh: (_, _) => throw StateError('tidak ada SSH di tes'),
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

/// Deployment `web` → ReplicaSet `web-1` → dua Pod (satu crash), Pod lepas
/// berlabel sama, Service + Ingress `web`, CronJob `c` → Job → Pod, dan
/// Secret berisi nilai PALSU ([fakeSecretValues]).
void seedRelations(FakeKubeApi api) {
  final ts = _created.toIso8601String();
  Map<String, dynamic> meta(
    String name,
    String uid, {
    Map<String, String> labels = const {'app': 'web'},
    (String, String, String, String)? owner,
  }) => {
    'name': name,
    'namespace': 'default',
    'uid': uid,
    'creationTimestamp': ts,
    'labels': labels,
    if (owner != null)
      'ownerReferences': [
        {
          'apiVersion': owner.$1,
          'kind': owner.$2,
          'name': owner.$3,
          'uid': owner.$4,
          'controller': true,
        },
      ],
  };
  Map<String, dynamic> podOf(String state, Map<String, dynamic> m) =>
      {...pod(m['name'] as String, state: state, restarts: 2), 'metadata': m};

  api.addObjects(FakeKubeApi.deployments, [
    {
      'metadata': meta('web', 'dep-1'),
      'spec': {
        'replicas': 2,
        'selector': {
          'matchLabels': {'app': 'web'},
        },
        'template': {
          'spec': {
            'containers': [
              {'name': 'app', 'image': 'nginx:1.27'},
            ],
          },
        },
      },
      'status': {
        'replicas': 2,
        'readyReplicas': 1,
        'updatedReplicas': 2,
        'availableReplicas': 1,
      },
    },
  ]);
  api.addObjects(FakeKubeApi.replicaSets, [
    {
      'metadata': meta(
        'web-1',
        'rs-1',
        owner: ('apps/v1', 'Deployment', 'web', 'dep-1'),
      ),
      'spec': {
        'replicas': 2,
        'selector': {
          'matchLabels': {'app': 'web'},
        },
      },
      'status': {'readyReplicas': 1},
    },
    {
      'metadata': meta(
        'asing-1',
        'rs-asing',
        owner: ('apps/v1', 'Deployment', 'asing', 'dep-asing'),
      ),
      'spec': {'replicas': 1},
    },
  ]);
  const rs = ('apps/v1', 'ReplicaSet', 'web-1', 'rs-1');
  api.addObjects(FakeKubeApi.pods, [
    podOf('running', meta('web-1-a', 'pod-a', owner: rs)),
    podOf('crash', meta('web-1-b', 'pod-b', owner: rs)),
    podOf('running', meta('web-lepas', 'pod-l')),
    podOf(
      'running',
      meta(
        'c-1-x',
        'pod-c',
        labels: {'job-name': 'c-1'},
        owner: ('batch/v1', 'Job', 'c-1', 'job-1'),
      ),
    ),
  ]);
  api.addObjects(FakeKubeApi.services, [
    {
      'metadata': meta('web', 'svc-1'),
      'spec': {
        'type': 'ClusterIP',
        'clusterIP': '10.96.0.20',
        'selector': {'app': 'web'},
        'ports': [
          {'name': 'http', 'port': 80, 'targetPort': 8080, 'protocol': 'TCP'},
        ],
      },
    },
  ]);
  api.addObjects(FakeKubeApi.ingresses, [
    {
      'metadata': meta('web', 'ing-1'),
      'spec': {
        'defaultBackend': {
          'service': {'name': 'cadangan'},
        },
        'rules': [
          {
            'http': {
              'paths': [
                {
                  'backend': {
                    'service': {'name': 'web'},
                  },
                },
                {
                  'backend': {
                    'service': {'name': 'api'},
                  },
                },
                {
                  'backend': {
                    'service': {'name': 'web'},
                  },
                },
              ],
            },
          },
        ],
      },
    },
  ]);
  api.addObjects(FakeKubeApi.cronJobs, [
    {
      'metadata': meta('c', 'cron-1', labels: {}),
      'spec': {'schedule': '*/5 * * * *'},
    },
  ]);
  api.addObjects(FakeKubeApi.jobs, [
    {
      'metadata': meta(
        'c-1',
        'job-1',
        labels: {},
        owner: ('batch/v1', 'CronJob', 'c', 'cron-1'),
      ),
      'spec': {
        'selector': {
          'matchLabels': {'job-name': 'c-1'},
        },
      },
    },
  ]);
  api.addObjects(FakeKubeApi.secrets, [fakeSecret()]);
}

/// Nilai rahasia PALSU di [fakeSecret]; tidak boleh tampil tanpa "Tampilkan".
const fakePassword = 'palsu-kata-sandi-123';
const fakeToken = 'palsu-token-abc-456';

/// Semua bentuk nilai palsu (asli + base64) untuk diperiksa di tes.
final fakeSecretValues = [
  fakePassword,
  fakeToken,
  base64.encode(utf8.encode(fakePassword)),
  base64.encode(utf8.encode(fakeToken)),
];

/// Secret contoh: dua kunci teks, satu kunci biner, dan anotasi last-applied
/// yang memuat datanya (seperti hasil `kubectl apply`).
Map<String, dynamic> fakeSecret({String uid = 'sec-1', String? password}) {
  final pw = base64.encode(utf8.encode(password ?? fakePassword));
  return {
    'metadata': {
      'name': 'kredensial',
      'namespace': 'default',
      'uid': uid,
      'creationTimestamp': _created.toIso8601String(),
      'labels': {'app': 'web'},
      'annotations': {
        'kubectl.kubernetes.io/last-applied-configuration': jsonEncode({
          'kind': 'Secret',
          'data': {'password': pw},
          'stringData': {'token': fakeToken},
        }),
        'catatan': 'contoh',
      },
    },
    'type': 'Opaque',
    'data': {
      'password': pw,
      'token': base64.encode(utf8.encode(fakeToken)),
      'kunci.bin': base64.encode([0xff, 0xfe, 0x00, 0x01, 0x80]),
    },
  };
}

/// [seedRelations] + Pod `web-1-b` yang lengkap (kondisi, anotasi, pesan) dan
/// event-nya, untuk tinjauan visual panel detail.
void seedDetail(FakeKubeApi api) {
  seedRelations(api);
  String ago(int minutes) => DateTime.now()
      .toUtc()
      .subtract(Duration(minutes: minutes))
      .toIso8601String();
  final o = pod('web-1-b', state: 'crash', restarts: 14);
  final status = o['status'] as Map<String, dynamic>;
  ((status['containerStatuses'] as List).first as Map)['state'] = {
    'waiting': {
      'reason': 'CrashLoopBackOff',
      'message': 'back-off 5m0s restarting failed container=app',
    },
  };
  api.emit(FakeKubeApi.pods, {
    ...o,
    'metadata': {
      ...o['metadata'] as Map<String, dynamic>,
      'uid': 'pod-b',
      'labels': {'app': 'web', 'pod-template-hash': '7d9f', 'tier': 'frontend'},
      'annotations': {
        'prometheus.io/scrape': 'true',
        'checksum/config': 'b1946ac92492d2347c6235b4d2611184' * 5,
      },
      'ownerReferences': [
        {
          'apiVersion': 'apps/v1',
          'kind': 'ReplicaSet',
          'name': 'web-1',
          'uid': 'rs-1',
        },
      ],
    },
    'status': {
      ...status,
      'podIP': '10.42.0.17',
      'conditions': [
        {
          'type': 'PodScheduled',
          'status': 'True',
          'lastTransitionTime': ago(180),
        },
        {
          'type': 'Ready',
          'status': 'False',
          'reason': 'ContainersNotReady',
          'message': 'containers with unready status: [app]',
          'lastTransitionTime': ago(4),
        },
      ],
    },
  });
  api.addObjects(FakeKubeApi.events, [
    for (final (name, type, reason, message, count, minutes) in [
      ('e1', 'Normal', 'Scheduled', 'Successfully assigned to node-1', 1, 180),
      ('e2', 'Normal', 'Pulled', 'Container image "nginx:1.27" present', 15, 6),
      (
        'e3',
        'Warning',
        'BackOff',
        'Back-off restarting failed container app in pod web-1-b',
        312,
        1,
      ),
    ])
      {
        'metadata': {'name': name, 'namespace': 'default'},
        'involvedObject': {'kind': 'Pod', 'name': 'web-1-b', 'uid': 'pod-b'},
        'type': type,
        'reason': reason,
        'message': message,
        'count': count,
        'source': {'component': name == 'e1' ? 'default-scheduler' : 'kubelet'},
        'lastTimestamp': ago(minutes),
      },
  ]);
}

/// Tipe `metrics.k8s.io/v1beta1 nodes` milik metrics-server.
const nodeMetricsType = KubeResourceType(
  group: 'metrics.k8s.io',
  version: 'v1beta1',
  kind: 'NodeMetrics',
  plural: 'nodes',
  namespaced: false,
  verbs: ['get', 'list'],
);

String _ago(Duration d) => DateTime.now().toUtc().subtract(d).toIso8601String();

/// Node contoh dengan 4 core / 8 GiB yang bisa dipakai. [pressure]: nama
/// kondisi bermasalah yang berstatus True (mis. `DiskPressure`).
Map<String, dynamic> node(
  String name, {
  bool ready = true,
  bool cordon = false,
  String? pressure,
}) => {
  'metadata': {'name': name, 'creationTimestamp': _ago(const Duration(days: 40))},
  'spec': {if (cordon) 'unschedulable': true},
  'status': {
    'allocatable': {'cpu': '4', 'memory': '8Gi'},
    'conditions': [
      {
        'type': 'Ready',
        'status': ready ? 'True' : 'Unknown',
        'reason': ready ? 'KubeletReady' : 'NodeStatusUnknown',
        'message': ready
            ? 'kubelet is posting ready status'
            : 'Kubelet stopped posting node status.',
      },
      {'type': 'MemoryPressure', 'status': 'False', 'message': 'cukup'},
      if (pressure != null)
        {
          'type': pressure,
          'status': 'True',
          'reason': 'KubeletHas$pressure',
          'message': 'kubelet has $pressure',
        },
    ],
  },
};

Map<String, dynamic> nodeMetrics(String name, String cpu, String memory) => {
  'metadata': {'name': name},
  'usage': {'cpu': cpu, 'memory': memory},
};

/// Event contoh tentang [kind]/[on], terakhir terjadi [ago] lalu.
Map<String, dynamic> event(
  String name,
  Duration ago, {
  String namespace = 'default',
  String type = 'Warning',
  String reason = 'BackOff',
  String message = 'Back-off restarting failed container',
  String apiVersion = 'v1',
  String kind = 'Pod',
  String on = 'worker-crash',
  String uid = '',
  int count = 1,
}) => {
  'metadata': {'name': name, 'namespace': namespace},
  'involvedObject': {
    'apiVersion': apiVersion,
    'kind': kind,
    'name': on,
    if (kind != 'Node') 'namespace': namespace,
    'uid': uid,
  },
  'type': type,
  'reason': reason,
  'message': message,
  'count': count,
  'lastTimestamp': _ago(ago),
};

/// Tiga node (node-3 NotReady bila [problems]) untuk halaman Ringkasan.
void seedNodes(FakeKubeApi api, {bool problems = true, bool metrics = true}) {
  api.addObjects(FakeKubeApi.nodes, [
    node('node-1'),
    node('node-2'),
    node('node-3', ready: !problems),
  ]);
  if (!metrics) return;
  api.addObjects(nodeMetricsType, [
    nodeMetrics('node-1', '1000m', '2Gi'),
    nodeMetrics('node-2', '3400000000n', '7340032Ki'),
    if (!problems) nodeMetrics('node-3', '250m', '1Gi'),
  ]);
}

/// Event Warning contoh untuk pod-pod [seedLab].
void seedWarnings(FakeKubeApi api) {
  api.addObjects(FakeKubeApi.events, [
    event('w1', const Duration(minutes: 2), count: 312),
    event(
      'w2',
      const Duration(minutes: 9),
      reason: 'FailedScheduling',
      message:
          '0/3 nodes are available: 1 node(s) had untolerated taint, '
          '2 Insufficient memory.',
      on: 'batch-pending',
      count: 4,
    ),
    event(
      'w3',
      const Duration(minutes: 21),
      reason: 'NodeNotReady',
      message: 'Node node-3 status is now: NodeNotReady',
      kind: 'Node',
      on: 'node-3',
      uid: 'node-3',
    ),
    event(
      'w4',
      const Duration(minutes: 40),
      namespace: 'team-a',
      reason: 'SyncFailed',
      message: 'sinkronisasi gagal',
      apiVersion: 'contoh.io/v1',
      kind: 'Aplikasi',
      on: 'toko',
    ),
    event('lama', const Duration(hours: 2), reason: 'SudahLama'),
    event('biasa', const Duration(minutes: 1), type: 'Normal', reason: 'Pulled'),
  ]);
}
