// Mesin log terhadap kubelet palsu: sumber per workload, sambung ulang tanpa
// celah/ganda, restart, rollout, jeda, batas beban, dan sesi cluster yang
// tersambung ulang.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/log_session.dart';
import 'package:nexus_term/src/ssh/ssh_errors.dart';

import '../support/fake_kube_api.dart';
import '../support/fake_pod_logs.dart';

Future<void> until(bool Function() cond, [String reason = '']) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > const Duration(seconds: 10)) fail('Waktu habis: $reason');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

const _s = 1000000000;

void main() {
  late FakeKubeApi api;
  late FakePodLogs logs;
  late ClusterSession cluster;
  final open = <LogSession>[];

  ClusterSession connectTo({
    KubeUser user = const KubeUser(name: 'u', token: 'tok-1'),
  }) {
    final ctx = KubeContext(
      sourcePath: '/tes/config',
      name: 'lab',
      namespace: 'shop',
      cluster: KubeCluster(name: 'lab', server: api.url),
      user: user,
    );
    return ClusterSession(
      ctx,
      ClusterSettings(contextKey: ctx.key),
      createCredentials: (u) => KubeCredentialProvider(u),
      openSsh: (_, _) => throw SshFailure(SshFailureKind.other, 'tidak dipakai'),
      environment: () async => const {},
      dialer: (_, _) => directDialer(),
    );
  }

  setUp(() async {
    api = await FakeKubeApi.start();
    logs = FakePodLogs(api);
    cluster = connectTo();
    await cluster.connect();
    expect(cluster.connected, isTrue);
  });
  tearDown(() async {
    for (final l in open) {
      l.dispose();
    }
    open.clear();
    cluster.dispose();
    await until(() => api.activeWatches == 0, 'watch bocor');
    await until(() => api.logStreams.every((l) => l.closed), 'log bocor');
    await api.close();
  });

  LogSession start(
    KubeResourceType type,
    Map<String, dynamic> object, {
    LogOptions options = const LogOptions(),
    LogTiming? timing,
    ClusterSession? on,
  }) {
    final l = LogSession(
      on ?? cluster,
      type: type,
      object: object,
      options: options,
      timing:
          timing ??
          LogTiming(
            settle: const Duration(milliseconds: 60),
            mergeLimit: const Duration(milliseconds: 800),
            backoff: (a) => Duration(milliseconds: 20 * (a + 1)),
            podGrace: const Duration(milliseconds: 300),
            gapNotice: const Duration(milliseconds: 300),
            recoveryGap: const Duration(milliseconds: 100),
          ),
    );
    open.add(l);
    return l;
  }

  void put(Map<String, dynamic> pod, {String? event}) =>
      api.emit(FakeKubeApi.pods, pod, event: event);
  List<String> texts(LogSession l) => [
    for (final x in l.buffer.view()) x.text,
  ];
  List<String> plain(LogSession l) => [
    for (final x in l.buffer.view())
      if (!x.isMarker) x.text,
  ];
  List<String> markers(LogSession l) => [
    for (final x in l.buffer.view())
      if (x.isMarker) x.text,
  ];
  Future<void> shows(LogSession l, List<String> want) async {
    final sw = Stopwatch()..start();
    while (plain(l).join('|') != want.join('|')) {
      if (sw.elapsed > const Duration(seconds: 8)) {
        expect(plain(l), want);
        return;
      }
      await wait(5);
    }
  }

  Map<String, dynamic> workload(
    String uid, {
    String kind = 'Deployment',
    String api = 'apps/v1',
    String? owner,
    String name = 'api',
    Object? selector = const {
      'matchLabels': {'app': 'api'},
    },
  }) => {
    'apiVersion': api,
    'kind': kind,
    'metadata': {
      'name': name,
      'namespace': 'shop',
      'uid': uid,
      'labels': {'app': 'api'},
      if (owner != null)
        'ownerReferences': [
          {'uid': owner},
        ],
    },
    'spec': {'selector': ?selector},
  };

  LogSession follow(String pod) => start(FakeKubeApi.pods, {
    'metadata': {'name': pod, 'namespace': 'shop', 'uid': 'uid-$pod'},
  });

  group('sumber', () {
    test('satu pod: container utama, init, dan ephemeral', () async {
      for (final c in ['app', 'sidecar', 'migrasi', 'debug']) {
        logs.write('p', 'dari $c', container: c);
      }
      logs.log('p', 'migrasi').current.running = false;
      put(fakePod(logs, 'p', containers: ['app', 'sidecar'],
          init: ['migrasi'], ephemeral: ['debug']));
      final l = follow('p');
      await shows(l, ['dari app', 'dari sidecar', 'dari migrasi', 'dari debug']);
      expect([for (final s in l.sources) (s.container, s.kind)], [
        ('migrasi', LogContainerKind.init),
        ('app', LogContainerKind.main),
        ('sidecar', LogContainerKind.main),
        ('debug', LogContainerKind.ephemeral),
      ]);
      expect({for (final s in l.sources) s.colorIndex}, hasLength(4));
      await until(
        () => l.sources.first.state == LogSourceState.ended &&
            l.sources.skip(1).every((s) => s.state == LogSourceState.streaming),
        'keadaan sumber',
      );
      expect(l.containerNames, {'app', 'sidecar', 'migrasi', 'debug'});
    });

    for (final (type, kind, group) in [
      (FakeKubeApi.statefulSets, 'StatefulSet', 'apps/v1'),
      (FakeKubeApi.daemonSets, 'DaemonSet', 'apps/v1'),
      (FakeKubeApi.replicaSets, 'ReplicaSet', 'apps/v1'),
      (FakeKubeApi.jobs, 'Job', 'batch/v1'),
    ]) {
      test('$kind: pod miliknya lewat uid, satu LIST ber-selector', () async {
        logs.write('punya', 'ya');
        logs.write('orang', 'bukan');
        put(fakePod(logs, 'punya', owner: 'w1'));
        put(fakePod(logs, 'orang', owner: 'w2'));
        final l = start(type, workload('w1', kind: kind, api: group));
        await shows(l, ['ya']);
        expect(l.sources, hasLength(1));
        final lists = [
          for (final u in api.requestUris)
            if (u.path == '/api/v1/namespaces/shop/pods') u,
        ];
        expect(lists.where((u) => u.queryParameters['watch'] == null),
            hasLength(1));
        for (final u in lists) {
          expect(u.queryParameters['labelSelector'], 'app=api');
        }
      });
    }

    test('Deployment: lewat ReplicaSet-nya; rollout menambah pod baru dan '
        'menandai yang lama selesai dengan baris tetap ada', () async {
      api.addObjects(FakeKubeApi.replicaSets, [
        workload('rs1', kind: 'ReplicaSet', name: 'api-1', owner: 'd1'),
        workload('rsX', kind: 'ReplicaSet', name: 'lain', owner: 'dX'),
      ]);
      logs.write('lama', 'lama-1');
      logs.write('asing', 'asing');
      put(fakePod(logs, 'lama', owner: 'rs1'));
      put(fakePod(logs, 'asing', owner: 'rsX'));
      final l = start(FakeKubeApi.deployments, workload('d1'));
      await shows(l, ['lama-1']);

      logs.write('baru', 'baru-1');
      put(fakePod(logs, 'baru', owner: 'rs2'));
      api.addObjects(FakeKubeApi.replicaSets, [
        workload('rs2', kind: 'ReplicaSet', name: 'api-2', owner: 'd1'),
      ]);
      await shows(l, ['lama-1', 'baru-1']);
      logs.write('lama', 'lama-2');
      await logs.stop('lama');
      put(fakePod(logs, 'lama', owner: 'rs1'), event: 'DELETED');
      await until(
        () => l.sources.first.state == LogSourceState.ended,
        'pod lama selesai',
      );
      await shows(l, ['lama-1', 'baru-1', 'lama-2']);
      expect(l.sources.first.reason, contains('dihapus'));
    });

    test('CronJob: lewat Job-nya', () async {
      api.addObjects(FakeKubeApi.jobs, [
        workload('j1', kind: 'Job', name: 'tik-1', owner: 'c1'),
      ]);
      logs.write('tik-1-a', 'tik');
      logs.log('tik-1-a').current.running = false;
      put(fakePod(logs, 'tik-1-a', owner: 'j1', labels: {'job-name': 'tik-1'},
          phase: 'Succeeded'));
      final l = start(
        FakeKubeApi.cronJobs,
        workload('c1', kind: 'CronJob', api: 'batch/v1', selector: null),
      );
      await shows(l, ['tik']);
      await until(() => l.sources.single.state == LogSourceState.ended);
    });

    test('pod StatefulSet bernama sama tapi uid baru = sumber baru', () async {
      logs.write('db-0', 'satu');
      put(fakePod(logs, 'db-0', uid: 'u1', owner: 'w1'));
      final l = start(
        FakeKubeApi.statefulSets,
        workload('w1', kind: 'StatefulSet'),
      );
      await shows(l, ['satu']);
      await logs.stop('db-0');
      put(fakePod(logs, 'db-0', uid: 'u1', owner: 'w1'), event: 'DELETED');
      logs.restart('db-0');
      logs.write('db-0', 'dua');
      put(fakePod(logs, 'db-0', uid: 'u2', owner: 'w1'));
      await shows(l, ['satu', 'dua']);
      expect(l.sources, hasLength(2));
      expect(l.sources.first.colorIndex, l.sources.last.colorIndex);
    });

    test('paling banyak 50 sumber dan 6 pembukaan serentak', () async {
      for (var i = 0; i < 60; i++) {
        logs.write('p$i', 'x');
        put(fakePod(logs, 'p$i', owner: 'w1'));
      }
      api.latency = const Duration(milliseconds: 15);
      var peak = 0;
      final l = start(
        FakeKubeApi.replicaSets,
        workload('w1', kind: 'ReplicaSet'),
        timing: const LogTiming(podGrace: Duration(milliseconds: 100)),
      );
      await until(() {
        final asked = api.requestUris.where((u) => u.path.endsWith('/log'));
        peak = max(peak, asked.length - api.logStreams.length);
        return plain(l).length == 50;
      }, '50 sumber');
      expect(peak, inInclusiveRange(2, 6));
      expect(l.sources, hasLength(50));
      expect(l.omitted, 10);
      expect(api.logStreams, hasLength(50));
      expect(api.logStreams.first.uri.queryParameters['tailLines'], '100',
          reason: 'ekor dibagi antar-sumber');
      // Satu pod hilang: yang belum tampil mendapat tempatnya.
      put(fakePod(logs, l.sources.first.pod, owner: 'w1'), event: 'DELETED');
      await until(() => l.omitted == 9, 'tempat kosong dipakai');
      await until(() => plain(l).length == 51);
    });

    /// 130 pod berjalan; hasilnya (sumber, tidak dibaca, permintaan log).
    Future<(int, int, int)> crowd(LogOptions options) async {
      for (var i = 0; i < 130; i++) {
        logs.write('p$i', 'x');
        if (options.previous) logs.restart('p$i');
        put(fakePod(logs, 'p$i', owner: 'w1'));
      }
      final l = start(
        FakeKubeApi.replicaSets,
        workload('w1', kind: 'ReplicaSet'),
        options: options,
      );
      await until(
        () => l.sources.length >= 50 &&
            l.sources.every((s) => s.state != LogSourceState.connecting),
      );
      await wait(600);
      return (
        l.sources.length,
        l.omitted,
        api.requestUris.where((u) => u.path.endsWith('/log')).length,
      );
    }

    test('batas 50 berlaku saat mengikuti', () async {
      expect(await crowd(const LogOptions()), (50, 80, 50));
    });
    test('batas 50 berlaku tanpa mengikuti: yang selesai dibaca tetap '
        'memakai tempatnya', () async {
      expect(await crowd(const LogOptions(follow: false)), (50, 80, 50));
    });
    test('batas 50 berlaku untuk previous', () async {
      expect(await crowd(const LogOptions(previous: true)), (50, 80, 50));
    });
    test('batas 50 berlaku saat semua log ditolak 403', () async {
      for (var i = 0; i < 130; i++) {
        api.forbid('/api/v1/namespaces/shop/pods/p$i/log');
      }
      expect(await crowd(const LogOptions()), (50, 80, 50));
    });

    test('container yang berhenti sebentar sebelum dimulai lagi tidak '
        'melepas tempatnya; yang tuntas melepasnya', () async {
      for (var i = 0; i < 51; i++) {
        put(fakePod(logs, 'p$i', owner: 'w1', restartPolicy: 'Always'));
      }
      final l = start(
        FakeKubeApi.replicaSets,
        workload('w1', kind: 'ReplicaSet'),
      );
      await until(() => logs.openFollowers == 50);
      final pod = l.sources.first.pod;
      await logs.stop(pod);
      put(fakePod(logs, pod, owner: 'w1', restartPolicy: 'Always'));
      await until(() => l.sources.first.state == LogSourceState.ended);
      await wait(150);
      expect((l.sources.length, l.omitted), (50, 1));
      put(fakePod(logs, pod, owner: 'w1', restartPolicy: 'Never'));
      await until(() => l.omitted == 0);
      expect(l.sources, hasLength(51));
    });

    test('container selesai yang hidup lagi: tetap paling banyak 50 stream, '
        'sisanya menunggu tempat', () async {
      Map<String, dynamic> pod(String n) =>
          fakePod(logs, n, owner: 'w1', restartPolicy: 'Never');
      for (var i = 0; i < 10; i++) {
        logs.log('tuntas$i').current.running = false;
        put(pod('tuntas$i'));
      }
      for (var i = 0; i < 40; i++) {
        put(pod('hidup$i'));
      }
      final l = start(
        FakeKubeApi.replicaSets,
        workload('w1', kind: 'ReplicaSet'),
      );
      await until(() => l.sources.length == 50 && logs.openFollowers == 40);
      await until(() => l.sources
          .where((s) => s.state == LogSourceState.ended).length == 10);
      for (var i = 0; i < 10; i++) {
        put(pod('tambah$i'));
      }
      await until(() => logs.openFollowers == 50);
      for (var i = 0; i < 10; i++) {
        logs.restart('tuntas$i');
        put(pod('tuntas$i'));
      }
      await wait(400);
      expect(l.sources, hasLength(60));
      expect(api.logStreams.where((s) => !s.closed), hasLength(50));
      final queued = [
        for (final s in l.sources)
          if (s.state == LogSourceState.waiting) s,
      ];
      expect(queued, hasLength(10));
      expect(queued.first.reason, contains('50'));

      // Kabar hapus datang dulu; tempatnya baru kosong saat stream berakhir.
      put(pod('hidup0'), event: 'DELETED');
      await wait(120);
      expect(api.logStreams.where((s) => !s.closed), hasLength(50));
      await logs.stop('hidup0');
      await until(
        () => l.sources.where((s) => s.state == LogSourceState.waiting)
            .length == 9,
        'tempat kosong dipakai',
      );
      await until(() => logs.openFollowers == 50);
    });

    for (final policy in ['Always', 'OnFailure']) {
      test('init container gagal di pod $policy akan dimulai lagi, jadi '
          'tempatnya tidak dilepas', () async {
        Map<String, dynamic> pod(String n) => fakePod(
          logs,
          n,
          owner: 'w1',
          init: ['init'],
          restartPolicy: policy,
          phase: 'Pending',
        );
        for (var i = 0; i < 60; i++) {
          put(pod('p$i'));
        }
        final l = start(
          FakeKubeApi.replicaSets,
          workload('w1', kind: 'ReplicaSet'),
          options: const LogOptions(containers: {'init'}),
        );
        await until(() => logs.openFollowers == 50);
        final failing = [for (final s in l.sources.take(10)) s.pod];
        for (final p in failing) {
          await logs.stop(p, 'init');
          put(pod(p));
        }
        await until(() => l.sources
            .where((s) => s.state == LogSourceState.ended).length == 10);
        await wait(150);
        expect((l.sources.length, l.omitted), (50, 10));
      });
    }

    test('init container yang gagal di pod Never melepas tempatnya', () async {
      Map<String, dynamic> pod(String n) => fakePod(logs, n,
          owner: 'w1', init: ['init'], restartPolicy: 'Never',
          phase: 'Pending');
      for (var i = 0; i < 51; i++) {
        put(pod('p$i'));
      }
      final l = start(
        FakeKubeApi.replicaSets,
        workload('w1', kind: 'ReplicaSet'),
        options: const LogOptions(containers: {'init'}),
      );
      await until(() => logs.openFollowers == 50);
      final p = l.sources.first.pod;
      await logs.stop(p, 'init');
      put(pod(p));
      await until(() => l.omitted == 0);
    });

    test('hidup lagi, menunggu tempat, lalu pod-nya dihapus: ada penanda',
        () async {
      Map<String, dynamic> pod(String n) =>
          fakePod(logs, n, owner: 'w1', restartPolicy: 'Never');
      logs.write('lama', 'instans pertama');
      logs.log('lama').current.running = false;
      put(pod('lama'));
      for (var i = 0; i < 49; i++) {
        put(pod('hidup$i'));
      }
      final l = start(
        FakeKubeApi.replicaSets,
        workload('w1', kind: 'ReplicaSet'),
      );
      await until(() => logs.openFollowers == 49);
      final lama = l.sources.singleWhere((s) => s.pod == 'lama');
      await until(() => lama.state == LogSourceState.ended);
      put(pod('tambah'));
      await until(() => logs.openFollowers == 50);
      logs.restart('lama');
      logs.write('lama', 'tidak sempat dibaca');
      put(pod('lama'));
      await until(() => lama.state == LogSourceState.waiting);
      put(pod('lama'), event: 'DELETED');
      await until(() => lama.state == LogSourceState.ended);
      await wait(80);
      expect(plain(l), ['instans pertama']);
      expect(markers(l).single, contains('mungkin hilang'));
    });

    test('nama container baru diberitahukan walau tidak dipilih', () async {
      put(fakePod(logs, 'p', containers: ['app']));
      final l = start(FakeKubeApi.pods, fakePod(logs, 'p'),
          options: const LogOptions(containers: {'app'}));
      await until(() => logs.openFollowers == 1);
      await wait(200);
      Set<String>? told;
      l.addListener(() => told = l.containerNames);
      put(fakePod(logs, 'p', containers: ['app'], ephemeral: ['debug']));
      await until(() => told != null, 'pemberitahuan');
      expect(told, {'app', 'debug'});
      expect(l.sources, hasLength(1));
    });

    test('pilihan container membatasi sumber dan barisnya', () async {
      logs.write('p', 'a', container: 'app');
      logs.write('p', 's', container: 'sidecar');
      put(fakePod(logs, 'p', containers: ['app', 'sidecar']));
      final l = follow('p');
      await shows(l, ['a', 's']);
      l.setOptions(l.options.copyWith(containers: () => {'app'}));
      await shows(l, ['a']);
      expect(l.sources.single.container, 'app');
      l.setOptions(l.options.copyWith(containers: () => null));
      await shows(l, ['a', 's']);
    });
  });

  group('urutan', () {
    test('ekor awal digabung menurut waktu, urutan server dijaga; baris '
        'langsung menurut kedatangan', () async {
      final t = logs.clock;
      logs.write('a', 'a1', at: t + 1 * _s);
      logs.write('a', 'a5', at: t + 5 * _s);
      logs.write('a', 'a3-mundur', at: t + 3 * _s);
      logs.write('b', 'b2', at: t + 2 * _s);
      logs.write('b', 'b4', at: t + 4 * _s);
      logs.write('b', 'b6', at: t + 6 * _s);
      put(fakePod(logs, 'a', owner: 'w1'));
      put(fakePod(logs, 'b', owner: 'w1'));
      final l = start(
        FakeKubeApi.replicaSets,
        workload('w1', kind: 'ReplicaSet'),
      );
      await shows(l, ['a1', 'b2', 'b4', 'a5', 'a3-mundur', 'b6']);
      logs.write('b', 'b9', at: t + 9 * _s);
      await shows(l, ['a1', 'b2', 'b4', 'a5', 'a3-mundur', 'b6', 'b9']);
      logs.write('a', 'a8', at: t + 8 * _s);
      await shows(l, ['a1', 'b2', 'b4', 'a5', 'a3-mundur', 'b6', 'b9', 'a8']);
    });
  });

  group('sambung ulang', () {
    test('putus: tanpa baris ganda atau hilang, termasuk waktu yang sama',
        () async {
      put(fakePod(logs, 'p'));
      final t = logs.clock + _s;
      for (final x in ['a', 'sama', 'sama']) {
        logs.write('p', x, at: t);
      }
      final l = follow('p');
      await shows(l, ['a', 'sama', 'sama']);
      logs.cutNext = 2;
      await logs.cut('p');
      // Ditulis selagi terputus, dua di antaranya berwaktu sama.
      logs.write('p', 'sama', at: t);
      logs.write('p', 'b', at: t);
      logs.write('p', 'c', at: t + 1);
      await shows(l, ['a', 'sama', 'sama', 'sama', 'b', 'c']);
      final q = api.logStreams.last.uri.queryParameters;
      expect(DateTime.parse(q['sinceTime']!).microsecond, 0);
      expect(markers(l), isEmpty);
      logs.write('p', 'd', at: t + 2);
      await shows(l, ['a', 'sama', 'sama', 'sama', 'b', 'c', 'd']);
    });

    test('berulang kali putus di tengah aliran: tepat sekali semuanya',
        () async {
      put(fakePod(logs, 'p'));
      final l = follow('p');
      final want = <String>[];
      for (var i = 0; i < 300; i++) {
        want.add('baris $i');
        logs.write('p', 'baris $i', at: logs.clock += i.isEven ? 0 : 1000);
        if (i % 40 == 39) {
          await until(() => logs.log('p').followers.isNotEmpty);
          await logs.cut('p');
        }
        if (i % 7 == 0) await wait(2);
      }
      await shows(l, want);
      expect(markers(l), isEmpty);
    });

    test('log server dirotasi selagi putus: ada penanda', () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = follow('p');
      await shows(l, ['a']);
      logs.cutNext = 1;
      await logs.cut('p');
      logs.write('p', 'hilang');
      logs.write('p', 'b');
      logs.rotate('p', keep: 1);
      await shows(l, ['a', 'b']);
      expect(texts(l)[1], contains('mungkin hilang'));
    });

    test('dirotasi lalu sepi: penanda tetap muncul', () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = follow('p');
      await shows(l, ['a']);
      logs.cutNext = 1;
      await logs.cut('p');
      logs.write('p', 'hilang');
      logs.rotate('p');
      await until(() => markers(l).length == 1, 'penanda');
      // Putus lagi tanpa baris baru: celah yang sama tidak diumumkan ulang.
      await logs.cut('p');
      await until(() => logs.log('p').followers.isNotEmpty);
      await wait(500);
      expect(markers(l), hasLength(1));
      logs.write('p', 'b');
      await shows(l, ['a', 'b']);
      expect(markers(l), hasLength(1));
    });

    test('putus sebelum baris pertama: baris selama putus tetap didapat',
        () async {
      put(fakePod(logs, 'p'));
      final l = start(FakeKubeApi.pods, fakePod(logs, 'p'),
          options: const LogOptions(tailLines: 1));
      await until(() => logs.log('p').followers.isNotEmpty);
      await wait(150);
      logs.cutNext = 1;
      await logs.cut('p');
      logs.write('p', 'a');
      logs.write('p', 'b');
      await shows(l, ['a', 'b']);
    });
  });

  group('container', () {
    test('restart: lanjut ke instans baru dengan penanda', () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = follow('p');
      await shows(l, ['a']);
      logs.write('p', 'b');
      await logs.stop('p');
      logs.restart('p');
      logs.write('p', 'baru', at: logs.clock + 1);
      put(fakePod(logs, 'p'));
      await shows(l, ['a', 'b', 'baru']);
      expect(texts(l)[2], contains('container dimulai ulang'));
      expect(markers(l), hasLength(1));
      logs.write('p', 'lagi');
      await shows(l, ['a', 'b', 'baru', 'lagi']);
    });

    test('restart selagi terputus: akhir instans lama diambil dari previous',
        () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = follow('p');
      await shows(l, ['a']);
      logs.cutNext = 1;
      await logs.cut('p');
      logs.write('p', 'kata terakhir');
      await logs.stop('p');
      logs.restart('p');
      logs.write('p', 'baru');
      put(fakePod(logs, 'p'));
      await shows(l, ['a', 'kata terakhir', 'baru']);
      expect(texts(l)[2], contains('container dimulai ulang'));
      expect(markers(l), hasLength(1));
    });

    test('kabar restart memotong jeda sambung ulang', () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = start(FakeKubeApi.pods, fakePod(logs, 'p'),
          timing: LogTiming(backoff: (_) => const Duration(seconds: 30)));
      await shows(l, ['a']);
      await logs.stop('p');
      await until(
        () => l.sources.single.state == LogSourceState.reconnecting,
      );
      logs.restart('p');
      logs.write('p', 'baru');
      put(fakePod(logs, 'p'));
      await shows(l, ['a', 'baru']);
    });

    test('beberapa restart terlewat: jumlahnya disebut', () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = follow('p');
      await shows(l, ['a']);
      l.pause();
      for (var i = 0; i < 3; i++) {
        await logs.stop('p');
        logs.restart('p');
      }
      logs.write('p', 'baru');
      put(fakePod(logs, 'p'));
      l.resume();
      await shows(l, ['a', 'baru']);
      expect(markers(l).single, contains('3 kali'));
      expect(markers(l).single, contains('mungkin tidak lengkap'));
    });

    test('status pod tertinggal dari kubelet: tidak ada baris ganda atau '
        'hilang', () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = follow('p');
      await shows(l, ['a']);
      await logs.stop('p');
      logs.restart('p');
      logs.write('p', 'baru');
      await shows(l, ['a', 'baru']); // sebelum statusnya sampai
      put(fakePod(logs, 'p'));
      await wait(150);
      logs.write('p', 'lagi');
      await shows(l, ['a', 'baru', 'lagi']);
      expect(markers(l), hasLength(1));
    });

    test('pod dihapus: potongan terakhir tanpa baris baru tetap tampil',
        () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = follow('p');
      await shows(l, ['a']);
      final s = logs.log('p').followers.single.$1;
      put(fakePod(logs, 'p'), event: 'DELETED');
      await wait(100);
      s.write('${fakeTime(logs.clock + 5)} tanpa akhir'.codeUnits);
      await s.end();
      await shows(l, ['a', 'tanpa akhir']);
      expect(l.sources.single.state, LogSourceState.ended);
    });

    test('CrashLoopBackOff: log terakhir dibaca sekali, lalu menunggu tanpa '
        'meminta terus', () async {
      logs.write('p', 'gagal start');
      await logs.stop('p');
      Map<String, dynamic> crash() => fakePod(logs, 'p')
        ..['status'] = {
          'phase': 'Running',
          'containerStatuses': [
            {
              'name': 'app',
              'restartCount': 1,
              'containerID': logs.log('p').current.id,
              'state': {
                'waiting': {'reason': 'CrashLoopBackOff'},
              },
              'lastState': {
                'terminated': {
                  'containerID': logs.log('p').current.id,
                  'exitCode': 1,
                },
              },
            },
          ],
        };
      put(crash());
      final l = follow('p');
      await shows(l, ['gagal start']);
      await until(() => l.sources.single.state == LogSourceState.waiting);
      expect(l.sources.single.reason, contains('CrashLoopBackOff'));
      await wait(200);
      expect(api.logStreams, hasLength(1));
    });

    test('belum mulai: menunggu, bukan galat, tanpa permintaan sia-sia',
        () async {
      Map<String, dynamic> creating() {
        final p = fakePod(logs, 'p', phase: 'Pending');
        ((p['status'] as Map)['containerStatuses'] as List)[0] = {
          'name': 'app',
          'restartCount': 0,
          'state': {
            'waiting': {'reason': 'ContainerCreating'},
          },
        };
        return p;
      }

      put(creating());
      final l = follow('p');
      await until(() => l.sources.isNotEmpty);
      await wait(100);
      expect(l.sources.single.state, LogSourceState.waiting);
      expect(l.sources.single.reason, isNotNull);
      expect(l.failure, isNull);
      expect(api.logStreams, isEmpty);
      logs.write('p', 'hidup');
      put(fakePod(logs, 'p'));
      await shows(l, ['hidup']);
    });

    test('400 "waiting to start" walau statusnya sudah berjalan: menunggu',
        () async {
      const path = '/api/v1/namespaces/shop/pods/p/log';
      api.override(path, {
        'kind': 'Status',
        'message':
            'container "app" in pod "p" is waiting to start: ContainerCreating',
      }, status: 400);
      put(fakePod(logs, 'p'));
      final l = follow('p');
      await until(
        () => l.sources.isNotEmpty &&
            l.sources.single.state == LogSourceState.waiting,
        'menunggu',
      );
      expect(l.sources.single.reason, isNot(contains('menolak')));
    });

    test('previous: tanpa container lama pesannya jelas', () async {
      api.override('/api/v1/namespaces/shop/pods/p/log', {
        'kind': 'Status',
        'message': 'previous terminated container "app" in pod "p" not found',
      }, status: 400);
      put(fakePod(logs, 'p'));
      final l = start(FakeKubeApi.pods, fakePod(logs, 'p'),
          options: const LogOptions(previous: true));
      await until(
        () => l.sources.isNotEmpty &&
            l.sources.single.state == LogSourceState.ended,
      );
      expect(l.sources.single.reason, contains('belum pernah dimulai ulang'));
    });

    test('previous lalu kembali ke yang sekarang', () async {
      logs.write('p', 'lama');
      await logs.stop('p');
      logs.restart('p');
      logs.write('p', 'kini');
      put(fakePod(logs, 'p'));
      final l = start(FakeKubeApi.pods, fakePod(logs, 'p'),
          options: const LogOptions(previous: true));
      await shows(l, ['lama']);
      l.setOptions(l.options.copyWith(previous: false));
      await shows(l, ['kini']);
    });

    test('tanpa ikuti: sekali baca; menyalakannya melanjutkan', () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = start(FakeKubeApi.pods, fakePod(logs, 'p'),
          options: const LogOptions(follow: false));
      await shows(l, ['a']);
      await until(() => l.sources.single.state == LogSourceState.ended);
      logs.write('p', 'b');
      await wait(100);
      expect(plain(l), ['a']);
      l.setOptions(l.options.copyWith(follow: true));
      await shows(l, ['a', 'b']);
    });
  });

  group('gagal', () {
    test('kredensial ditolak: berhenti mencoba sampai pengguna', () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = follow('p');
      await shows(l, ['a']);
      api.requiredToken = 'lain';
      await logs.cut('p');
      await until(() => l.failure?.kind == KubeFailureKind.auth, 'ditolak');
      await wait(100);
      final n = api.requestCount('/api/v1/namespaces/shop/pods/p/log');
      // Watch lama masih hidup: kabarnya menghapus status gangguan cluster,
      // tetapi tidak boleh menghidupkan lagi percobaan log.
      for (var i = 0; i < 5; i++) {
        put(fakePod(logs, 'p', labels: {'app': 'api', 'i': '$i'}));
        await wait(80);
      }
      expect(cluster.trouble, isNull);
      expect(api.requestCount('/api/v1/namespaces/shop/pods/p/log'), n);
      expect(l.sources.single.state, LogSourceState.failed);

      logs.write('p', 'b');
      api.requiredToken = null;
      await cluster.reconnect();
      await shows(l, ['a', 'b']);
      expect(l.failure, isNull);
    });

    test('kredensial ditolak selagi stream lain mengalir: yang itu terus, '
        'lalu ikut berhenti bila putus', () async {
      for (final p in ['a', 'b']) {
        logs.write(p, '$p-1');
        put(fakePod(logs, p, owner: 'w1'));
      }
      final l = start(
        FakeKubeApi.replicaSets,
        workload('w1', kind: 'ReplicaSet'),
      );
      await shows(l, ['a-1', 'b-1']);
      api.requiredToken = 'lain';
      await logs.cut('a');
      await until(() => l.failure != null);
      logs.write('b', 'b-2');
      await shows(l, ['a-1', 'b-1', 'b-2']);
      expect(l.sources.last.state, LogSourceState.streaming);
      await logs.stop('b');
      await until(() => l.sources.last.state == LogSourceState.failed);
      api.requiredToken = null;
    });

    test('403: sumber gagal dengan alasan, tidak diulang', () async {
      api.forbid('/api/v1/namespaces/shop/pods/p/log');
      put(fakePod(logs, 'p'));
      final l = follow('p');
      await until(
        () => l.sources.isNotEmpty &&
            l.sources.single.state == LogSourceState.failed,
      );
      expect(l.sources.single.reason, contains('pods/log'));
      final n = api.requestCount('/api/v1/namespaces/shop/pods/p/log');
      await wait(200);
      expect(api.requestCount('/api/v1/namespaces/shop/pods/p/log'), n);
    });

    test('tanpa izin list pods: satu pod tetap bisa dibaca', () async {
      logs.write('p', 'a');
      put(fakePod(logs, 'p'));
      api.forbiddenLists.add('pods');
      final l = start(FakeKubeApi.pods, fakePod(logs, 'p'));
      await shows(l, ['a']);
      logs.write('p', 'b');
      await shows(l, ['a', 'b']);
    });

    test('tanpa izin list pods untuk workload: galat jelas', () async {
      api.forbiddenLists.add('pods');
      final l = start(
        FakeKubeApi.replicaSets,
        workload('w1', kind: 'ReplicaSet'),
      );
      await until(() => l.failure != null);
      expect(l.failure!.kind, KubeFailureKind.forbidden);
    });
  });

  group('sesi cluster', () {
    test('tersambung ulang dengan klien baru: lanjut tanpa celah', () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = follow('p');
      await shows(l, ['a']);
      final old = cluster.client;
      await cluster.reconnect();
      expect(cluster.client, isNot(same(old)));
      logs.write('p', 'b');
      await shows(l, ['a', 'b']);
      expect(markers(l), isEmpty);
      await until(() => api.logStreams.where((s) => !s.closed).length == 1);
    });

    test('pulih dari gangguan: stream yang mungkin mati dibuka lagi', () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = follow('p');
      await shows(l, ['a']);
      expect(api.logStreams, hasLength(1));
      // Stream lama "mati diam-diam": tidak menerima apa pun lagi.
      logs.log('p').followers.clear();
      logs.write('p', 'b');
      cluster.client!.onOutcome!(
        KubeFailure(KubeFailureKind.unreachable, 'jaringan'),
      );
      expect(cluster.trouble, isNotNull);
      cluster.client!.onOutcome!(null);
      await shows(l, ['a', 'b']);
      expect(l.paused, isFalse);
    });

    test('jeda lalu lanjut: koneksi dilepas, tidak ada yang hilang', () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = follow('p');
      await shows(l, ['a']);
      l.pause();
      expect(l.paused, isTrue);
      expect(l.sources.single.state, LogSourceState.paused);
      await until(() => api.activeWatches == 0 &&
          api.logStreams.every((s) => s.closed), 'koneksi dilepas');
      for (var i = 0; i < 50; i++) {
        logs.write('p', 'j$i');
      }
      await wait(50);
      expect(plain(l), ['a']);
      l.resume();
      await shows(l, ['a', for (var i = 0; i < 50; i++) 'j$i']);
      expect(markers(l), isEmpty);
    });

    /// Pod 'p' dihapus selagi stream-nya masih terbuka.
    Future<LogSession> deleted() async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = start(FakeKubeApi.pods, fakePod(logs, 'p'),
          timing: const LogTiming(recoveryGap: Duration(milliseconds: 50)));
      await shows(l, ['a']);
      put(fakePod(logs, 'p'), event: 'DELETED');
      await wait(150);
      expect(l.sources.single.state, LogSourceState.streaming);
      return l;
    }

    Future<void> endsWithMarker(LogSession l) async {
      await until(
        () => l.sources.single.state == LogSourceState.ended,
        'sumber berakhir',
      );
      await wait(50);
      expect(plain(l), ['a']);
      expect(markers(l).single, contains('mungkin hilang'));
    }

    test('pod dihapus lalu jeda di masa tenggang: berakhir dengan penanda',
        () async {
      final l = await deleted();
      l.pause();
      logs.write('p', 'b');
      l.resume();
      await endsWithMarker(l);
    });

    test('pod dihapus lalu klien baru di masa tenggang: berakhir dengan '
        'penanda', () async {
      final l = await deleted();
      await cluster.reconnect();
      await endsWithMarker(l);
    });

    test('pod dihapus lalu cluster pulih dari gangguan di masa tenggang: '
        'berakhir dengan penanda', () async {
      final l = await deleted();
      cluster.client!.onOutcome!(
        KubeFailure(KubeFailureKind.unreachable, 'jaringan'),
      );
      cluster.client!.onOutcome!(null);
      await endsWithMarker(l);
    });

    test('pod dihapus selagi dijeda: berakhir dengan penanda', () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = follow('p');
      await shows(l, ['a']);
      l.pause();
      logs.write('p', 'b');
      put(fakePod(logs, 'p'), event: 'DELETED');
      l.resume();
      await endsWithMarker(l);
    });

    test('sudah tuntas terbaca, cluster pulih, lalu pod dihapus: tanpa '
        'penanda', () async {
      logs.write('p', 'a');
      await logs.stop('p');
      final pod = fakePod(logs, 'p');
      final c = (pod['status'] as Map)['containerStatuses'][0] as Map;
      c['lastState'] = c['state'];
      c['state'] = {
        'waiting': {'reason': 'CrashLoopBackOff'},
      };
      put(pod);
      final l = follow('p');
      await until(
        () => l.sources.isNotEmpty &&
            l.sources.single.state == LogSourceState.waiting,
      );
      l.pause();
      l.resume();
      await until(() => l.sources.single.state == LogSourceState.waiting);
      put(pod, event: 'DELETED');
      await until(() => l.sources.single.state == LogSourceState.ended);
      await wait(80);
      expect(texts(l), ['a']);
    });

    test('pod dihapus, stream tidak ditutup server: berakhir sesudah masa '
        'tenggang dengan penanda', () async {
      put(fakePod(logs, 'p'));
      logs.write('p', 'a');
      final l = follow('p');
      await shows(l, ['a']);
      put(fakePod(logs, 'p'), event: 'DELETED');
      await endsWithMarker(l);
    });

    test('dibuang saat membuka: tidak ada yang tertinggal', () async {
      put(fakePod(logs, 'p'));
      api.latency = const Duration(milliseconds: 50);
      final l = follow('p');
      await wait(70);
      l.dispose();
      open.remove(l);
      await wait(200);
      expect(api.logStreams.every((s) => s.closed), isTrue);
    });
  });

  test('deras: 200.000 baris lewat mesin, terbatas, notifikasi digabung',
      () async {
    const total = 200000;
    final t = logs.clock;
    for (var i = 0; i < total; i++) {
      logs.write(
        'p',
        'GET /api/v1/orders/$i 200 12ms user-agent=curl/8.1 trace=abcdef$i',
        at: t + i * 1000,
        live: false,
      );
    }
    put(fakePod(logs, 'p'));
    var notes = 0;
    final rss = ProcessInfo.currentRss;
    final sw = Stopwatch()..start();
    var worstGap = Duration.zero;
    final beat = Stopwatch()..start();
    final timer = Timer.periodic(const Duration(milliseconds: 4), (_) {
      if (beat.elapsed > worstGap) worstGap = beat.elapsed;
      beat.reset();
    });
    final l = start(FakeKubeApi.pods, fakePod(logs, 'p'),
        options: const LogOptions(tailLines: 5000))
      ..addListener(() => notes++);
    // Seperti tampilan yang sedang menyaring.
    l.addListener(() => l.buffer.view(filter: r'orders/\d*7 200', regex: true));
    // Ekor 5.000 dulu, lalu sisanya sebagai aliran langsung.
    await until(() => l.buffer.length == 5000);
    final f = logs.log('p').followers.single.$1;
    final row = [
      for (var i = 0; i < 1000; i++)
        '${fakeTime(t + total * 1000 + i)} GET /api/v1/orders/$i 200 12ms '
            'user-agent=curl/8.1 trace=abcdef$i\n',
    ].join().codeUnits;
    sw.reset();
    notes = 0;
    var peak = rss;
    for (var i = 0; i < total ~/ 1000; i++) {
      f.write(row);
      if (i % 10 == 0) await f.flush();
      if (ProcessInfo.currentRss > peak) peak = ProcessInfo.currentRss;
    }
    await until(() => l.buffer.dropped == total, 'semua baris diterima');
    sw.stop();
    timer.cancel();
    // ignore: avoid_print
    print('200.000 baris: ${sw.elapsedMilliseconds} md, notifikasi $notes, '
        'jeda terpanjang event loop ${worstGap.inMilliseconds} md, '
        'RSS +${(peak - rss) ~/ (1 << 20)} MB, '
        'buffer ${l.buffer.bytes ~/ 1024} KB');
    expect(l.buffer.length, 5000);
    expect(notes, lessThanOrEqualTo(sw.elapsedMilliseconds ~/ 50 + 3));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('baris 16 KB: batas byte berlaku lewat mesin, bukan hanya jumlah baris',
      () async {
    put(fakePod(logs, 'p'));
    final l = follow('p');
    await until(() => logs.log('p').followers.isNotEmpty);
    final f = logs.log('p').followers.single.$1;
    final before = ProcessInfo.currentRss;
    final row = '${fakeTime(logs.clock)} ${'é' * 10000}\n';
    final bytes = utf8.encode(row);
    const total = 5000;
    var peak = before;
    for (var i = 0; i < total; i++) {
      f.write(bytes);
      if (i % 20 == 0) {
        await f.flush();
        peak = max(peak, ProcessInfo.currentRss);
      }
    }
    await until(() => l.buffer.length + l.buffer.dropped == total);
    // ignore: avoid_print
    print('100 MB baris panjang: buffer ${l.buffer.bytes >> 20} MB, '
        'RSS +${(peak - before) >> 20} MB');
    expect(l.buffer.bytes, lessThanOrEqualTo(kLogBufferBytes));
    expect(l.buffer.length, greaterThan(1000));
  });
}
