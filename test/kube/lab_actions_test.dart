// Aksi tahap 3 terhadap API server SUNGGUHAN (lab k3d `hegilab`), lewat kode
// app yang sama dengan tombolnya: ActionRunner → KubeAccess → catatan aksi →
// dry-run → permintaan nyata, DrainRun, dan alur container debug. kubectl
// hanya dipakai untuk menyiapkan, mengamati, dan membersihkan.
//
// Yang boleh diubah tes ini hanya namespace `hegi-uji-aksi` (dibuat di awal,
// dihapus di akhir sampai benar-benar hilang) dan node `k3d-hegilab-agent-1`
// (cordon/drain; selalu di-uncordon lagi, juga bila tesnya gagal). Drain
// hanya mengevakuasi pod di `hegi-uji-aksi`: rencananya disusun dari pod
// namespace itu saja, dan sewa izinnya hanya mencakup pod di rencana itu.
// Pod namespace lain di node itu (load, batch, shop, kube-system) tidak
// disentuh, dan itu diperiksa.
//
// Setiap aksi diperiksa: dry-run-nya tidak meninggalkan jejak di server
// (diamati dengan kubectl tepat saat dialog hasil dry-run terbuka).
//
// Lab mati → semua grup dilewati dengan alasan dari kubeLabSkipReason.
// Pemilihan server dijaga ../support/kube_lab.dart.
@Timeout(Duration(minutes: 8))
// Mengubah lab (cordon node uji): jalankan sendiri, tidak bersamaan dengan
// tes lab lain (lihat testlab/README.md).
@Tags(['lab-aksi'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show BuildContext;
import 'package:nexus_term/src/kube/action_log.dart';
import 'package:nexus_term/src/kube/action_runner.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cronjob_actions.dart';
import 'package:nexus_term/src/kube/debug_container.dart';
import 'package:nexus_term/src/kube/delete_action.dart';
import 'package:nexus_term/src/kube/drain.dart';
import 'package:nexus_term/src/kube/exec_session.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_channel.dart' show execTarget;
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_yaml.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/kube/workload_actions.dart';
import 'package:nexus_term/src/kube/yaml_edit.dart';

import '../support/kube_lab.dart';

const _ns = labActionNamespace;
const _node = labActionNode;

/// Nilai Secret palsu yang dikenal: tidak boleh muncul di catatan aksi.
const _fakeOld = 'palsu-hegi-uji-7Q2w-lama';
const _fakeNew = 'palsu-hegi-uji-9Z4k-baru';

String _b64(String s) => base64.encode(utf8.encode(s));

/// Konteks pengganti: runner hanya meneruskannya ke [_LabUi].
class _Ctx extends Fake implements BuildContext {
  @override
  bool get mounted => true;
}

/// Dialog tanpa widget: menyetujui sesuai tingkatnya (klik, atau mengetik
/// nama yang diminta), dan memanggil [onDryRun] tepat saat hasil dry-run
/// ditampilkan, sebelum permintaan nyata.
class _LabUi implements ActionUi {
  final decisions = <AccessDecision>[];
  final dryRuns = <MutationResult>[];
  final shown = <ActionResult>[];
  Future<void> Function(KubeActionSpec spec, MutationResult dry)? onDryRun;

  @override
  Future<Confirmation?> confirm(
    BuildContext c,
    AccessDecision d,
    KubeActionSpec spec, {
    required String cluster,
    required bool production,
    MutationResult? dryRun,
  }) async {
    if (dryRun != null) {
      expect(dryRun.dryRun, isTrue);
      dryRuns.add(dryRun);
      await onDryRun?.call(spec, dryRun);
      return const Clicked();
    }
    decisions.add(d);
    return d is NeedsTypedName ? TypedName(d.expected) : const Clicked();
  }

  @override
  Future<void> show(
    BuildContext c,
    KubeActionSpec spec,
    ActionResult result, {
    required String cluster,
    required bool production,
  }) async => shown.add(result);
}

/// Gerbang, runner, dan dialog satu tab cluster, seperti `ClusterTab`.
class _Rig {
  _Rig(this.session, this.log) {
    session.addListener(access.refresh);
  }

  final ClusterSession session;
  final ActionLog log;
  var level = ProtectionLevel.careful;
  late final access = KubeAccess(
    level: () => level,
    globalReadOnly: () => false,
    routeIdentity: () => session.routeIdentity,
  );
  final ui = _LabUi();
  late final runner = ActionRunner(session, access, () async => log, ui: ui);
  final _shells = <ExecSession>[];

  KubeClient get client => session.client!;

  KubeResourceType type(String group, String plural) =>
      session.discovery!.byPlural(group, plural)!;

  Future<Map<String, dynamic>> get(
    KubeResourceType t,
    String name, {
    String? namespace = _ns,
  }) => client.getJson(
    t.path(namespace: t.namespaced ? namespace : null, name: name),
  );

  /// Jalankan [spec] lewat runner. [probe] membaca keadaan server yang
  /// relevan (kubectl); hasilnya saat dry-run selesai harus sama dengan
  /// sebelum aksi: dry-run tidak meninggalkan jejak.
  Future<ActionResult> run(
    KubeActionSpec spec, {
    required Future<Object?> Function() probe,
  }) async {
    final before = jsonEncode(await probe());
    var checked = 0;
    ui.onDryRun = (s, dry) async {
      checked++;
      final now = jsonEncode(await probe());
      if (now != before) {
        fail('Dry-run "${s.title}" meninggalkan jejak di server.');
      }
    };
    try {
      final r = await runner.run(_Ctx(), spec);
      if (r is ActionDone) {
        expect(checked, 1, reason: 'dry-run "${spec.title}" diperiksa');
      }
      return r;
    } finally {
      ui.onDryRun = null;
    }
  }

  Future<AccessGrant> shellGrant(String pod, String container) async =>
      (await access.request(
        KubeAction.shell,
        target: execTarget(_ns, pod, container),
        confirm: (_) async => const Clicked(),
      ))!;

  ExecSession shell(
    String pod,
    String container,
    String uid,
    AccessGrant grant, {
    bool attach = false,
  }) {
    final s = ExecSession(
      client: client,
      access: access,
      grant: grant,
      namespace: _ns,
      pod: pod,
      container: container,
      uid: uid,
      attach: attach,
    );
    _shells.add(s);
    s
      ..start()
      ..terminal.resize(101, 31);
    return s;
  }

  void dispose() {
    for (final s in _shells) {
      s.dispose();
    }
    runner.dispose();
    session.removeListener(access.refresh);
    access.dispose();
  }
}

// ───────────────────────────── pengamatan (kubectl) ─────────────────────────

/// Objek dari server lewat kubectl; null bila tidak ada.
Future<Map<String, dynamic>?> _kget(
  String resource,
  String name, {
  String? namespace = _ns,
}) async {
  final out = await labKubectl([
    'get', resource, name, '--ignore-not-found', '-o', 'json', //
    if (namespace != null) ...['-n', namespace],
  ]);
  return out.trim().isEmpty ? null : jsonDecode(out) as Map<String, dynamic>;
}

Map<String, dynamic> _meta(Map<String, dynamic>? o) =>
    (o?['metadata'] as Map?)?.cast<String, dynamic>() ?? const {};

String _uid(Map<String, dynamic>? o) => '${_meta(o)['uid']}';
String _rvOf(Map<String, dynamic>? o) => '${_meta(o)['resourceVersion']}';

/// Bagian objek yang diubah aksi (bukan status): untuk membandingkan
/// sebelum dan sesudah dry-run.
Map<String, dynamic>? _print(Map<String, dynamic>? o) => o == null
    ? null
    : {
        'uid': _meta(o)['uid'],
        'generation': _meta(o)['generation'],
        'deletionTimestamp': _meta(o)['deletionTimestamp'],
        'labels': _meta(o)['labels'],
        'annotations': _meta(o)['annotations'],
        'spec': o['spec'],
        'data': o['data'],
      };

Future<Object?> Function() _probe(String resource, String name) =>
    () async => _print(await _kget(resource, name));

Future<void> _until(
  Future<bool> Function() cond,
  String what, {
  Duration timeout = const Duration(seconds: 90),
}) async {
  final sw = Stopwatch()..start();
  while (!await cond()) {
    if (sw.elapsed > timeout) fail('Menunggu $what: habis waktu.');
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
}

Future<void> _rollout(String deployment) => labKubectl([
  'rollout', 'status', 'deployment/$deployment', '-n', _ns, //
  '--timeout=150s',
], timeout: const Duration(seconds: 160));

/// Tunggu sampai [resource] [name] tidak berubah lagi (resourceVersion
/// sama selama 2 detik). Prasyarat resourceVersion di edit menolak SETIAP
/// perubahan sejak dimuat, juga status dari controller, seperti kubectl
/// edit; objek yang baru dibuat masih sering berubah.
Future<void> _settled(String resource, String name) async {
  var last = '';
  final sw = Stopwatch()..start();
  while (true) {
    final rv = _rvOf(await _kget(resource, name));
    if (rv == last) return;
    if (sw.elapsed > const Duration(seconds: 60)) {
      fail('$resource $name tidak kunjung tenang.');
    }
    last = rv;
    await Future<void>.delayed(const Duration(seconds: 2));
  }
}

Future<List<Map<String, dynamic>>> _pods(String selector) async {
  final out = await labKubectl([
    'get',
    'pods',
    '-n',
    _ns,
    '-l',
    selector,
    '-o',
    'json',
  ]);
  return ((jsonDecode(out) as Map)['items'] as List)
      .cast<Map<String, dynamic>>();
}

const _pauseImage = '          image: registry.k8s.io/pause:3.9\n';

/// Template dengan `&` di command: Go menyimpannya sebagai `\u0026`.
const _shellImage =
    '          image: busybox:1.36\n'
    '          command: ["sh", "-c", "true && sleep 3600"]\n';

String _deployment(
  String name, {
  int replicas = 1,
  String version = 'satu',
  bool pin = false,
  bool shell = false,
}) =>
    '''
apiVersion: apps/v1
kind: Deployment
metadata: {name: $name, namespace: $_ns, labels: {app: $name}}
spec:
  replicas: $replicas
  revisionHistoryLimit: 10
  selector: {matchLabels: {app: $name}}
  strategy: {type: RollingUpdate, rollingUpdate: {maxSurge: 1, maxUnavailable: 1}}
  template:
    metadata: {labels: {app: $name}}
    spec:
      terminationGracePeriodSeconds: 1
${pin ? '      nodeSelector: {kubernetes.io/hostname: $_node}\n' : ''}      containers:
        - name: app
${shell ? _shellImage : _pauseImage}          imagePullPolicy: IfNotPresent
          env: [{name: VERSI, value: "$version"}]
          resources: {requests: {cpu: 1m, memory: 4Mi}}
''';

String _pod(String name, {String container = 'app'}) =>
    '''
apiVersion: v1
kind: Pod
metadata: {name: $name, namespace: $_ns, labels: {app: $name}}
spec:
  terminationGracePeriodSeconds: 1
  containers:
    - name: $container
      image: registry.k8s.io/pause:3.9
      imagePullPolicy: IfNotPresent
      resources: {requests: {cpu: 1m, memory: 4Mi}}
''';

/// YAML [base] dengan label [key]=[value], seperti yang diketik pengguna.
String _withLabel(EditBase base, String key, String value) {
  final o = jsonDecode(jsonEncode(base.shown)) as Map<String, dynamic>;
  final m = o['metadata'] as Map<String, dynamic>;
  (m['labels'] ??= <String, dynamic>{}) as Map;
  (m['labels'] as Map)[key] = value;
  return toYaml(o);
}

String _env(Map<String, dynamic>? deployment) {
  final c =
      ((((deployment!['spec'] as Map)['template'] as Map)['spec']
                      as Map)['containers']
                  as List)
              .first
          as Map;
  return '${((c['env'] as List).first as Map)['value']}';
}

String _why(ActionResult r) => switch (r) {
  ActionFailed(:final failure, :final dryRun) =>
    'ditolak${dryRun ? ' saat dry-run' : ''}: ${failure.full}',
  ActionDenied(:final reason) => 'tidak dijalankan: $reason',
  ActionUncertain(:final failure) => 'tidak pasti: ${failure.full}',
  ActionCancelled() => 'dibatalkan',
  ActionDone() => 'selesai',
};

String _screen(ExecSession s) => s.terminal.buffer.getText();

Future<ClusterSession> _connected(ClusterSession s) async {
  await s.connect();
  expect(s.failure?.full, isNull);
  expect(s.connected, isTrue);
  return s;
}

/// CronJob [name]: suspend dan lanjutkan, lalu "jalankan sekarang": Job-nya
/// punya pemilik dan anotasi manual, dan log-nya terbaca lewat [rig].
Future<void> _cronJob(_Rig rig, String name) async {
  await labApply('''
apiVersion: batch/v1
kind: CronJob
metadata: {name: $name, namespace: $_ns}
spec:
  schedule: "0 0 1 1 *"
  suspend: false
  jobTemplate:
    metadata: {labels: {app: $name}}
    spec:
      backoffLimit: 0
      template:
        metadata: {labels: {app: $name}}
        spec:
          restartPolicy: Never
          terminationGracePeriodSeconds: 1
          containers:
            - name: kerja
              image: busybox:1.36
              imagePullPolicy: IfNotPresent
              command: ["sh", "-c", "echo HALO-UJI-CRON-\$((40+2))"]
''');
  final t = rig.type('batch', 'cronjobs');
  Future<Object?> suspended() async =>
      ((await _kget('cronjob', name))!['spec'] as Map)['suspend'];
  for (final on in [true, false]) {
    final r = await rig.run(
      suspendSpec(await rig.get(t, name), suspend: on, type: t),
      probe: _probe('cronjob', name),
    );
    expect(r, isA<ActionDone>(), reason: _why(r));
    expect(await suspended(), on);
  }

  final cj = await rig.get(t, name);
  final spec = runNowSpec(cj, manualJobSuffix(), cronJobType: t);
  final r = await rig.run(spec, probe: _probe('job', spec.name));
  expect(r, isA<ActionDone>(), reason: _why(r));
  final job = await _kget('job', spec.name);
  final owner = (_meta(job)['ownerReferences'] as List).single as Map;
  expect(
    (owner['kind'], owner['name'], owner['uid'], owner['controller']),
    ('CronJob', name, _uid(cj), true),
  );
  expect(
    _meta(job)['annotations'],
    containsPair(kInstantiateAnnotation, 'manual'),
  );
  await labKubectl([
    'wait', '--for=condition=complete', 'job/${spec.name}', '-n', _ns, //
    '--timeout=120s',
  ], timeout: const Duration(seconds: 130));
  final pod = (await _pods('job-name=${spec.name}')).single;
  final text = utf8.decode(
    await rig.client
        .openLog(_ns, '${_meta(pod)['name']}', const LogQuery())
        .expand((c) => c)
        .toList(),
  );
  expect(text, contains('HALO-UJI-CRON-42'));
}

/// Pod `pause` [podName] tanpa shell: shell biasa menawarkan container debug,
/// container debug ditambahkan lewat [rig], lalu attach dan `echo`.
Future<void> _debug(_Rig rig, String podName) async {
  await labApply(_pod(podName, container: 'pause'));
  await labKubectl([
    'wait', '--for=condition=Ready', 'pod/$podName', '-n', _ns, //
    '--timeout=90s',
  ], timeout: const Duration(seconds: 100));
  final t = rig.type('', 'pods');
  var pod = await rig.get(t, podName);
  final uid = _uid(pod);

  // Shell biasa: image tanpa shell → tawaran container debug.
  final plain = rig.shell(
    podName,
    'pause',
    uid,
    await rig.shellGrant(podName, 'pause'),
  );
  await _until(() async => plain.ended.value != null, 'shell berakhir');
  expect(plain.ended.value!.noShell, isTrue, reason: plain.ended.value!.reason);

  pod = await rig.get(t, podName);
  final name = newDebugContainerName(pod);
  final spec = debugSpec(
    pod,
    image: kDebugDefaultImage,
    targetContainer: 'pause',
    name: name,
  );
  final r = await rig.run(spec, probe: _probe('pod', podName));
  expect(r, isA<ActionDone>(), reason: _why(r));
  final wait = await waitForDebugContainer(
    rig.client,
    namespace: _ns,
    pod: podName,
    uid: uid,
    container: name,
  );
  expect(wait, isA<DebugRunning>());

  final s = rig.shell(
    podName,
    name,
    uid,
    await rig.shellGrant(podName, name),
    attach: true,
  );
  await _until(
    () async => s.connected.value || s.ended.value != null,
    'attach',
  );
  expect(s.ended.value?.reason, isNull);
  // busybox membuang ketikan yang tiba bersama jawaban posisi kursor;
  // ulangi sampai jawabannya tampil.
  final sw = Stopwatch()..start();
  while (!_screen(s).contains('DEBUG-42')) {
    if (sw.elapsed > const Duration(seconds: 30)) {
      fail('echo di container debug: ${_screen(s)}');
    }
    s.writeInput('echo DEBUG-\$((40+2))\r');
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  expect(s.ended.value, isNull);
}

Future<void> main() async {
  final skip = await kubeLabSkipReason();
  final bastionSkip = skip ?? await kubeLabBastionSkipReason();

  late Directory logDir;
  late ActionLog log;

  // Tes aksi yang terdaftar dan yang benar-benar berjalan di proses ini:
  // "catatan aksi" memeriksa catatan dari tes-tes itu, jadi hanya bermakna
  // bila semuanya berjalan (bukan saat dipilih sendiri dengan --plain-name).
  var declared = 0;
  var ran = 0;
  void actionTest(
    String description,
    Future<void> Function() body, {
    bool counted = true,
  }) {
    if (counted) declared++;
    test(description, body);
  }

  group('lab aksi', () {
    setUpAll(() async {
      logDir = Directory.systemTemp.createTempSync('hegi-lab-aksi');
      log = ActionLog('${logDir.path}/kube-actions.jsonl');
      await freshActionNamespace();
    });

    tearDownAll(() async {
      // Selalu, apa pun hasil tesnya: node kembali menerima pod, namespace
      // benar-benar hilang.
      try {
        await uncordonActionNode();
        expect(await actionNodeCordoned(), isFalse);
      } finally {
        await deleteActionNamespace();
        logDir.deleteSync(recursive: true);
      }
    });

    group('admin', () {
      late _Rig rig;
      setUp(() async {
        ran++;
        rig = _Rig(await _connected(labSession()), log);
      });
      tearDown(() => rig.dispose());

      actionTest('edit YAML: merge patch tersimpan tanpa menimpa bagian tersembunyi; '
          '409 bila objek berubah di antaranya, lalu simpan lagi', () async {
        await labApply(_deployment('edit-web'));
        await _rollout('edit-web');
        await _settled('deployment', 'edit-web');
        final t = rig.type('apps', 'deployments');
        var base = EditBase.fromRaw(
          await rig.get(t, 'edit-web'),
          apiVersion: t.apiVersion,
          kind: t.kind,
        );
        expect(base.text, isNot(contains('managedFields')));
        expect(base.text, isNot(contains('last-applied-configuration')));
        final ok = checkEdit(base, _withLabel(base, 'diubah', 'satu'));
        expect(ok, isA<EditOk>());
        final r = await rig.run(
          editSpec(t, base, ok as EditOk),
          probe: _probe('deployment', 'edit-web'),
        );
        expect(r, isA<ActionDone>(), reason: _why(r));
        var now = await _kget('deployment', 'edit-web');
        expect(_meta(now)['labels'], containsPair('diubah', 'satu'));
        expect(
          _meta(now)['annotations'],
          contains('kubectl.kubernetes.io/last-applied-configuration'),
        );
        // kubectl menyembunyikan managedFields; baca mentah dari server.
        final raw = await rig.get(t, 'edit-web');
        expect([
          for (final m in _meta(raw)['managedFields'] as List)
            (m as Map)['manager'],
        ], contains('kubectl-client-side-apply'));

        // Orang lain mengubahnya selagi editor terbuka.
        base = EditBase.fromRaw(
          await rig.get(t, 'edit-web'),
          apiVersion: t.apiVersion,
          kind: t.kind,
        );
        final stale = checkEdit(base, _withLabel(base, 'diubah', 'dua'));
        await labKubectl([
          'annotate',
          'deployment',
          'edit-web',
          '-n',
          _ns,
          'orang-lain=ubah',
        ]);
        final dryRuns = rig.ui.dryRuns.length;
        final r2 = await rig.run(
          editSpec(t, base, stale as EditOk),
          probe: _probe('deployment', 'edit-web'),
        );
        expect(r2, isA<ActionFailed>());
        final f = (r2 as ActionFailed).failure;
        expect(
          (f.status, f.kind, r2.dryRun),
          (409, KubeFailureKind.conflict, true),
        );
        expect(rig.ui.dryRuns.length, dryRuns, reason: 'tidak ada yang nyata');
        now = await _kget('deployment', 'edit-web');
        expect(_meta(now)['labels'], containsPair('diubah', 'satu'));
        expect(_meta(now)['annotations'], containsPair('orang-lain', 'ubah'));

        // Seperti editor: dasar diff diperbarui ke versi terbaru, simpan lagi.
        base = EditBase.fromRaw(
          await rig.get(t, 'edit-web'),
          apiVersion: t.apiVersion,
          kind: t.kind,
        );
        final again = checkEdit(base, _withLabel(base, 'diubah', 'dua'));
        final r3 = await rig.run(
          editSpec(t, base, again as EditOk, refreshed: true),
          probe: _probe('deployment', 'edit-web'),
        );
        expect(r3, isA<ActionDone>(), reason: _why(r3));
        now = await _kget('deployment', 'edit-web');
        expect(_meta(now)['labels'], containsPair('diubah', 'dua'));
        expect(_meta(now)['annotations'], containsPair('orang-lain', 'ubah'));
      });

      actionTest(
        'edit Secret: penanda tidak terkirim, nilai baru tersimpan, dan '
        'tidak ada nilai di diff maupun catatan',
        () async {
          await labApply('''
apiVersion: v1
kind: Secret
metadata: {name: uji-rahasia, namespace: $_ns}
type: Opaque
data: {kunci: ${_b64(_fakeOld)}}
''');
          final t = rig.type('', 'secrets');
          final base = EditBase.fromRaw(
            await rig.get(t, 'uji-rahasia'),
            apiVersion: t.apiVersion,
            kind: t.kind,
          );
          expect(base.secret, isTrue);
          for (final v in [_fakeOld, _b64(_fakeOld)]) {
            expect(base.text.contains(v), isFalse);
          }
          final o = jsonDecode(jsonEncode(base.shown)) as Map<String, dynamic>;
          (o['data'] as Map)['baru'] = _b64(_fakeNew);
          ((o['metadata'] as Map)['labels'] ??= <String, dynamic>{}) as Map;
          ((o['metadata'] as Map)['labels'] as Map)['diubah'] = 'ya';
          final ok = checkEdit(base, toYaml(o));
          expect(ok, isA<EditOk>(), reason: '$ok');
          final spec = editSpec(t, base, ok as EditOk);
          final shownText = [
            spec.title,
            spec.summary,
            spec.logNote ?? '',
            ...spec.details,
            for (final l in spec.diff!) l.text,
          ].join('\n');
          for (final v in [
            _fakeOld,
            _fakeNew,
            _b64(_fakeOld),
            _b64(_fakeNew),
          ]) {
            expect(shownText.contains(v), isFalse);
          }
          expect(spec.logNote, contains('data.baru: kunci baru'));
          final r = await rig.run(spec, probe: _probe('secret', 'uji-rahasia'));
          expect(r, isA<ActionDone>(), reason: _why(r));
          final now = await _kget('secret', 'uji-rahasia');
          expect(now!['data'], {
            'kunci': _b64(_fakeOld), // penanda tidak menimpa nilai lama
            'baru': _b64(_fakeNew),
          });
          expect(_meta(now)['labels'], containsPair('diubah', 'ya'));
        },
      );

      actionTest('restart memicu rollout baru; objek pengganti bernama sama '
          'ditolak (uid)', () async {
        await labApply(_deployment('restart-web'));
        await _rollout('restart-web');
        await _settled('deployment', 'restart-web');
        final t = rig.type('apps', 'deployments');
        final obj = await rig.get(t, 'restart-web');
        expect(
          _meta(obj)['annotations'],
          containsPair(kRevisionAnnotation, '1'),
        );
        final r = await rig.run(
          restartSpec(t, obj, DateTime.now()),
          probe: _probe('deployment', 'restart-web'),
        );
        expect(r, isA<ActionDone>(), reason: _why(r));
        await _until(
          () async =>
              _meta(
                await _kget('deployment', 'restart-web'),
              )['annotations']?[kRevisionAnnotation] ==
              '2',
          'revisi 2',
        );
        await _rollout('restart-web');
        final now = await _kget('deployment', 'restart-web');
        final tpl =
            ((now!['spec'] as Map)['template'] as Map)['metadata'] as Map;
        expect(tpl['annotations'], contains(kRestartedAt));
        final rs = await labKubectl([
          'get',
          'rs',
          '-n',
          _ns,
          '-l',
          'app=restart-web',
          '-o',
          'name',
        ]);
        expect(rs.trim().split('\n'), hasLength(2));

        // Diganti objek baru bernama sama.
        final stale = await rig.get(t, 'restart-web');
        await labKubectl([
          'delete',
          'deployment',
          'restart-web',
          '-n',
          _ns,
          '--wait=true',
        ]);
        await labApply(_deployment('restart-web'));
        await _settled('deployment', 'restart-web');
        final r2 = await rig.run(
          restartSpec(t, stale, DateTime.now()),
          probe: _probe('deployment', 'restart-web'),
        );
        expect(r2, isA<ActionFailed>(), reason: _why(r2));
        expect((r2 as ActionFailed).dryRun, isTrue);
        expect(r2.failure.kind, KubeFailureKind.conflict);
        final fresh = await _kget('deployment', 'restart-web');
        expect(_uid(fresh), isNot(_uid(stale)));
        final freshTpl =
            ((fresh!['spec'] as Map)['template'] as Map)['metadata'] as Map;
        expect(
          freshTpl['annotations'] ?? const {},
          isNot(contains(kRestartedAt)),
        );
      });

      actionTest(
        'scale 3 → 1 → 0 → 2; perubahan status saja tidak menolak; replika '
        'yang berubah dan uid lain ditolak 422, dipastikan lewat GET',
        () async {
          await labApply(_deployment('scale-web', replicas: 3));
          await _rollout('scale-web');
          final t = rig.type('apps', 'deployments');
          Future<Object?> replicas() async =>
              ((await _kget('deployment', 'scale-web'))!['spec']
                  as Map)['replicas'];
          // 0 → 2 menguji `test /spec` kosong: Scale tidak menulis replika 0.
          for (final (n, level) in [
            (1, ProtectionLevel.careful),
            (0, ProtectionLevel.production),
            (2, ProtectionLevel.careful),
          ]) {
            rig.level = level;
            final asked = rig.ui.decisions.length;
            final spec = scaleSpec(t, await rig.get(t, 'scale-web'), n);
            expect(
              spec.action,
              n == 0 ? KubeAction.destructive : KubeAction.mutate,
            );
            final r = await rig.run(spec, probe: replicas);
            expect(r, isA<ActionDone>(), reason: 'ke $n: ${_why(r)}');
            expect(await replicas(), n);
            final d = rig.ui.decisions[asked];
            if (level == ProtectionLevel.production) {
              expect(d, isA<NeedsTypedName>());
              expect((d as NeedsTypedName).expected, 'scale-web');
            } else {
              expect(d, isA<NeedsClick>());
            }
            await _until(
              () async =>
                  (await _pods('app=scale-web'))
                      .where((p) => _meta(p)['deletionTimestamp'] == null)
                      .length ==
                  n,
              '$n pod',
            );
          }
          rig.level = ProtectionLevel.careful;
          await _rollout('scale-web');
          await _settled('deployment', 'scale-web');

          // Hanya status yang berubah sejak dilihat: pod dihapus, status
          // Deployment diperbarui controller (resourceVersion lain), spec
          // tetap. Dulu (prasyarat resourceVersion) ini ditolak 409.
          var seen = await rig.get(t, 'scale-web');
          final pod = _meta((await _pods('app=scale-web')).first)['name'];
          await labKubectl([
            'delete', 'pod', '$pod', '-n', _ns, '--wait=false', //
          ]);
          await _until(
            () async => _rvOf(await _kget('deployment', 'scale-web')) !=
                _rvOf(seen),
            'status Deployment berubah',
          );
          final moved = await _kget('deployment', 'scale-web');
          expect(_meta(moved)['generation'], _meta(seen)['generation']);
          expect(moved!['spec'], seen['spec']);
          final r0 = await rig.run(scaleSpec(t, seen, 3), probe: replicas);
          expect(r0, isA<ActionDone>(), reason: _why(r0));
          expect(await replicas(), 3);
          await _rollout('scale-web');

          // Orang lain (atau HPA) men-scale selagi dialog terbuka, juga ke
          // angka yang diminta pengguna: ditolak di dry-run, bukan
          // diterapkan diam-diam.
          for (final (other, asked) in [(5, 1), (4, 4)]) {
            seen = await rig.get(t, 'scale-web');
            await labKubectl([
              'scale', 'deployment/scale-web', '-n', _ns, //
              '--replicas=$other',
            ]);
            final r = await rig.run(
              scaleSpec(t, seen, asked),
              probe: replicas,
            );
            expect(r, isA<ActionFailed>(), reason: _why(r));
            final f = (r as ActionFailed).failure;
            expect((f.status, r.dryRun), (422, true));
            final latest = await rig.get(t, 'scale-web');
            expect(scaleStale(f, seen, latest), isTrue);
            // 422-nya sendiri tidak membedakan: tanpa GET ulang yang
            // menunjukkan replika lain, ini galat biasa.
            expect(scaleStale(f, seen, seen), isFalse);
            expect(await replicas(), other);
          }

          // Objek pengganti bernama sama, replika sama: uid-nya lain.
          await _rollout('scale-web');
          seen = await rig.get(t, 'scale-web');
          await labKubectl([
            'delete', 'deployment', 'scale-web', '-n', _ns, '--wait=true', //
          ]);
          await labApply(_deployment('scale-web', replicas: 4));
          final r3 = await rig.run(scaleSpec(t, seen, 2), probe: replicas);
          expect(r3, isA<ActionFailed>(), reason: _why(r3));
          final f3 = (r3 as ActionFailed).failure;
          expect((f3.status, r3.dryRun), (422, true));
          final fresh = await rig.get(t, 'scale-web');
          expect(_uid(fresh), isNot(_uid(seen)));
          expect(scaleStale(f3, seen, fresh), isTrue);
          expect(await replicas(), 4);
        },
      );

      actionTest(
        'rollback ke revisi 1; anotasi lain berubah tidak menolak; revisi '
        'berubah dan uid lain → 422 umum, dikenali dengan membaca ulang',
        () async {
          await labApply(_deployment('rollback-web'));
          await _rollout('rollback-web');
          await labKubectl([
            'set',
            'env',
            'deployment/rollback-web',
            '-n',
            _ns,
            'VERSI=dua',
          ]);
          await _rollout('rollback-web');
          await _settled('deployment', 'rollback-web');
          final t = rig.type('apps', 'deployments');
          final rsType = rig.type('apps', 'replicasets');
          Future<List<Map<String, dynamic>>> replicaSets() async => [
            await for (final p in rig.client.listPages(rsType, namespace: _ns))
              ...p.items,
          ];

          var dep = await rig.get(t, 'rollback-web');
          var revs = revisionsOf(dep, await replicaSets());
          expect(revs.map((r) => (r.number, r.current)), [
            (2, true),
            (1, false),
          ]);
          final to = revs.last;
          expect(rollbackRefusal(to), isNull);
          final spec = rollbackSpec(dep, to, type: t);
          expect(spec.action, KubeAction.destructive);
          final r = await rig.run(
            spec,
            probe: _probe('deployment', 'rollback-web'),
          );
          expect(r, isA<ActionDone>(), reason: _why(r));
          expect(rig.ui.decisions.last, isA<NeedsClick>());
          expect((rig.ui.decisions.last as NeedsClick).strict, isTrue);
          await _until(
            () async =>
                _meta(
                  await _kget('deployment', 'rollback-web'),
                )['annotations']?[kRevisionAnnotation] ==
                '3',
            'revisi 3',
          );
          await _rollout('rollback-web');
          expect(_env(await _kget('deployment', 'rollback-web')), 'satu');
          await _settled('deployment', 'rollback-web');

          // Hanya anotasi lain dan status yang berubah sejak dilihat:
          // rollback tetap diterapkan (dulu ditolak lewat resourceVersion).
          dep = await rig.get(t, 'rollback-web');
          revs = revisionsOf(dep, await replicaSets());
          final back = revs.singleWhere((r) => r.number == 2);
          expect(rollbackRefusal(back), isNull);
          await labKubectl([
            'annotate',
            'deployment',
            'rollback-web',
            '-n',
            _ns,
            'orang-lain=ubah',
          ]);
          await _settled('deployment', 'rollback-web');
          expect(
            _rvOf(await _kget('deployment', 'rollback-web')),
            isNot(_rvOf(dep)),
          );
          final r1 = await rig.run(
            rollbackSpec(dep, back, type: t),
            probe: _probe('deployment', 'rollback-web'),
          );
          expect(r1, isA<ActionDone>(), reason: _why(r1));
          await _until(
            () async =>
                _meta(
                  await _kget('deployment', 'rollback-web'),
                )['annotations']?[kRevisionAnnotation] ==
                '4',
            'revisi 4',
          );
          await _rollout('rollback-web');
          expect(_env(await _kget('deployment', 'rollback-web')), 'dua');
          await _settled('deployment', 'rollback-web');

          // Rollback dari dialog yang dibuka sebelum orang lain menjalankan
          // rollout lain (revisi dan template berubah).
          dep = await rig.get(t, 'rollback-web');
          revs = revisionsOf(dep, await replicaSets());
          final to3 = revs.singleWhere((r) => r.number == 3);
          await labKubectl([
            'set',
            'env',
            'deployment/rollback-web',
            '-n',
            _ns,
            'VERSI=tiga',
          ]);
          await _rollout('rollback-web');
          final r2 = await rig.run(
            rollbackSpec(dep, to3, type: t),
            probe: _probe('deployment', 'rollback-web'),
          );
          expect(r2, isA<ActionFailed>(), reason: _why(r2));
          final f = (r2 as ActionFailed).failure;
          expect((f.status, r2.dryRun), (422, true));
          var latest = await rig.get(t, 'rollback-web');
          expect(rollbackStale(f, dep, latest), isTrue);
          expect(rollbackStale(f, dep, dep), isFalse);
          expect(_env(await _kget('deployment', 'rollback-web')), 'tiga');

          // Deployment pengganti bernama sama: uid-nya lain.
          dep = await rig.get(t, 'rollback-web');
          revs = revisionsOf(dep, await replicaSets());
          final to4 = revs.singleWhere((r) => r.number == 4);
          await labKubectl([
            'delete', 'deployment', 'rollback-web', '-n', _ns, //
            '--wait=true',
          ]);
          await labApply(_deployment('rollback-web', version: 'baru'));
          await _rollout('rollback-web');
          final r3 = await rig.run(
            rollbackSpec(dep, to4, type: t),
            probe: _probe('deployment', 'rollback-web'),
          );
          expect(r3, isA<ActionFailed>(), reason: _why(r3));
          final f3 = (r3 as ActionFailed).failure;
          expect((f3.status, r3.dryRun), (422, true));
          latest = await rig.get(t, 'rollback-web');
          expect(_uid(latest), isNot(_uid(dep)));
          expect(rollbackStale(f3, dep, latest), isTrue);
          expect(_env(await _kget('deployment', 'rollback-web')), 'baru');
        },
      );

      actionTest(
        'rollback template berisi & (Go menulisnya \\u0026): diterapkan; '
        'template yang diubah orang lain tetap ditolak',
        () async {
          const name = 'rollback-sh';
          await labApply(_deployment(name, shell: true));
          await _rollout(name);
          await labKubectl(['set', 'env', 'deployment/$name', '-n', _ns, //
            'VERSI=dua']);
          await _rollout(name);
          await _settled('deployment', name);
          final t = rig.type('apps', 'deployments');
          final rsType = rig.type('apps', 'replicasets');
          Future<List<Map<String, dynamic>>> replicaSets() async => [
            await for (final p in rig.client.listPages(rsType, namespace: _ns))
              ...p.items,
          ];

          var dep = await rig.get(t, name);
          final command =
              ((((dep['spec'] as Map)['template'] as Map)['spec']
                          as Map)['containers']
                      as List)
                  .first['command'];
          expect(command, ['sh', '-c', 'true && sleep 3600']);
          var revs = revisionsOf(dep, await replicaSets());
          final r = await rig.run(
            rollbackSpec(dep, revs.singleWhere((r) => r.number == 1), type: t),
            probe: _probe('deployment', name),
          );
          expect(r, isA<ActionDone>(), reason: _why(r));
          await _until(
            () async =>
                _meta(await _kget('deployment', name))['annotations']?[
                    kRevisionAnnotation] ==
                '3',
            'revisi 3',
          );
          await _rollout(name);
          expect(_env(await _kget('deployment', name)), 'satu');
          await _settled('deployment', name);

          // Orang lain mengubah template sesudah dialognya dibuka.
          dep = await rig.get(t, name);
          revs = revisionsOf(dep, await replicaSets());
          final to = revs.singleWhere((r) => r.number == 2);
          await labKubectl(['set', 'env', 'deployment/$name', '-n', _ns, //
            'VERSI=empat']);
          await _rollout(name);
          final r2 = await rig.run(
            rollbackSpec(dep, to, type: t),
            probe: _probe('deployment', name),
          );
          expect(r2, isA<ActionFailed>(), reason: _why(r2));
          final f = (r2 as ActionFailed).failure;
          expect((f.status, r2.dryRun), (422, true));
          expect(rollbackStale(f, dep, await rig.get(t, name)), isTrue);
          expect(_env(await _kget('deployment', name)), 'empat');
        },
      );

      actionTest('hapus Pod berprasyarat uid: pod pengganti bernama sama tidak '
          'terhapus (409); pod yang dilihat terhapus', () async {
        await labApply(_pod('hapus-pod'));
        final t = rig.type('', 'pods');
        rig.level = ProtectionLevel.production;
        final old = await rig.get(t, 'hapus-pod');
        await labKubectl([
          'delete',
          'pod',
          'hapus-pod',
          '-n',
          _ns,
          '--wait=true',
        ]);
        await labApply(_pod('hapus-pod'));
        final r = await rig.run(
          deleteSpec(t, old),
          probe: _probe('pod', 'hapus-pod'),
        );
        expect(r, isA<ActionFailed>(), reason: _why(r));
        expect(
          ((r as ActionFailed).failure.status, r.failure.kind, r.dryRun),
          (409, KubeFailureKind.conflict, true),
        );
        final kept = await _kget('pod', 'hapus-pod');
        expect(_uid(kept), isNot(_uid(old)));
        expect(_meta(kept)['deletionTimestamp'], isNull);

        final asked = rig.ui.decisions.length;
        await _settled('pod', 'hapus-pod');
        final seen = await rig.get(t, 'hapus-pod');
        final r2 = await rig.run(
          deleteSpec(t, seen),
          probe: _probe('pod', 'hapus-pod'),
        );
        expect(r2, isA<ActionDone>(), reason: _why(r2));
        final d = rig.ui.decisions[asked];
        expect(d, isA<NeedsTypedName>());
        expect((d as NeedsTypedName).expected, 'hapus-pod');
        await _until(
          () async => _uid(await _kget('pod', 'hapus-pod')) != _uid(seen),
          'pod terhapus',
        );
      });

      actionTest(
        'drain $_node: hanya pod $_ns; PDB menahan satu pod (429 juga saat '
        'dry-run), ditunggu, lalu dilepas; node di-uncordon lewat app',
        () async {
          addTearDown(uncordonActionNode);
          await labApply(_deployment('drain-bebas', pin: true));
          await labApply(_deployment('drain-tahan', pin: true));
          await labApply('''
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: drain-tahan-pdb, namespace: $_ns}
spec:
  minAvailable: 1
  selector: {matchLabels: {app: drain-tahan}}
''');
          await _rollout('drain-bebas');
          await _rollout('drain-tahan');
          // PDB baru menghitung pod sehat sesaat kemudian.
          await _until(
            () async =>
                ((await _kget('pdb', 'drain-tahan-pdb'))?['status']
                    as Map?)?['currentHealthy'] ==
                1,
            'status PDB',
          );

          final podType = rig.type('', 'pods');
          Future<List<Map<String, dynamic>>> onNode({
            String? namespace,
            String? labelSelector,
          }) async => [
            await for (final p in rig.client.listPages(
              podType,
              namespace: namespace,
              labelSelector: labelSelector,
              fieldSelector: 'spec.nodeName=$_node',
            ))
              ...p.items,
          ];
          final all = await onNode();
          // Pod namespace lain yang masih berjalan dan bukan milik Job:
          // pod Job selesai (mis. CronJob batch/tick tiap menit) bisa dibuang
          // controller-nya kapan saja, jadi bukan bukti apa-apa.
          bool lives(Map<String, dynamic> p) {
            final owners = _meta(p)['ownerReferences'];
            final byJob =
                owners is List &&
                owners.any((o) => o is Map && o['kind'] == 'Job');
            final phase = (p['status'] as Map?)?['phase'];
            return !byJob && phase != 'Succeeded' && phase != 'Failed';
          }

          final others = {
            for (final p in all)
              if (_meta(p)['namespace'] != _ns && lives(p)) _uid(p),
          };
          final logBefore = (await log.watch().first).length;
          // Rencana untuk SELURUH node akan menyentuh namespace lain; yang
          // dijalankan hanya rencana dari pod namespace uji.
          final wide = planDrain(_node, all);
          expect(
            wide
                .targets(includeUnmanaged: true)
                .map((p) => p.namespace)
                .toSet(),
            contains(isNot(_ns)),
            reason: 'node uji menjalankan pod namespace lain',
          );
          // Hanya pod namespace uji, dan hanya milik dua Deployment drain
          // (pod uji lain bisa kebetulan di node ini).
          final plan = planDrain(
            _node,
            await onNode(
              namespace: _ns,
              labelSelector: 'app in (drain-bebas,drain-tahan)',
            ),
          );
          expect(plan.evict.map((p) => p.namespace).toSet(), {_ns});
          expect(plan.evict.map((p) => p.name), [
            startsWith('drain-bebas-'),
            startsWith('drain-tahan-'),
          ]);
          expect(plan.blockedUnmanaged, isEmpty);
          expect(
            plan.refusal(includeUnmanaged: false, allowEmptyDir: false),
            isNull,
          );
          final bebas = plan.evict.first, tahan = plan.evict.last;

          final node = await rig.get(kNodeType, _node, namespace: null);
          expect(nodeCordoned(node), isFalse);
          final run = DrainRun(
            rig.runner,
            plan,
            node: node,
            includeUnmanaged: false,
            allowEmptyDir: false,
            retryDelay: const Duration(seconds: 1),
            limit: const Duration(minutes: 3),
          );
          addTearDown(run.dispose);

          Future<Object?> probe() async => {
            'cordoned': await actionNodeCordoned(),
            for (final p in plan.evict)
              p.name: _print(await _kget('pod', p.name)),
          };
          final before = jsonEncode(await probe());
          PodDrainState? reviewed;
          rig.ui.onDryRun = (spec, dry) async {
            expect(jsonEncode(await probe()), before, reason: 'dry-run drain');
            expect(run.states[bebas]!.phase, PodDrainPhase.checked);
            reviewed = run.states[tahan];
          };
          // Lepas PDB begitu eviction nyata dimulai dan pod-nya sudah ditahan.
          var released = false;
          var sawWaitingWhileEvicting = false;
          void watch() {
            if (released ||
                run.phase != DrainPhase.evicting ||
                run.states[tahan]!.phase != PodDrainPhase.waiting ||
                !run.states[bebas]!.settled) {
              return;
            }
            released = true;
            sawWaitingWhileEvicting = true;
            unawaited(
              labKubectl(['delete', 'pdb', 'drain-tahan-pdb', '-n', _ns]),
            );
          }

          run.addListener(watch);
          await run.start(_Ctx());
          run.removeListener(watch);
          rig.ui.onDryRun = null;

          expect(run.phase, DrainPhase.done, reason: run.note);
          expect(run.remaining, isEmpty);
          expect(run.cordoned, isTrue);
          expect(reviewed?.phase, PodDrainPhase.waiting, reason: 'dry-run 429');
          expect(reviewed?.pdb, 'drain-tahan-pdb');
          expect(sawWaitingWhileEvicting, isTrue);
          expect(run.states[bebas]!.phase, PodDrainPhase.evicted);
          expect(run.states[tahan]!.phase, PodDrainPhase.evicted);
          expect(await actionNodeCordoned(), isTrue);
          for (final p in plan.evict) {
            final now = await _kget('pod', p.name);
            expect(
              now == null || _meta(now)['deletionTimestamp'] != null,
              isTrue,
              reason: '${p.name} dievakuasi',
            );
          }
          // Tidak ada pod namespace lain yang dievakuasi. Dibuktikan dari
          // yang dikirim app: semua eviction yang tercatat selama drain ini
          // untuk pod namespace uji, dan hanya pod di rencana yang diurus.
          // Catatan terbaru ada di depan.
          final records = await log.watch().first;
          final evictions = [
            for (final r in records.take(records.length - logBefore))
              if (r.kind == 'Pod' && r.verb == 'create') r,
          ];
          expect(evictions, isNotEmpty);
          for (final r in evictions) {
            expect(r.namespace, _ns, reason: 'eviction ${r.name}');
            expect(
              plan.evict.map((p) => p.name),
              contains(r.name),
              reason: 'eviction ${r.name} di luar rencana',
            );
          }
          expect(
            plan.evict.toSet().containsAll(run.states.keys),
            isTrue,
            reason: 'pod di luar rencana',
          );
          // Pod namespace lain yang masih ada tidak sedang dihapus (pod
          // yang sudah hilang karena churn lab tidak dihitung).
          for (final p in await onNode()) {
            if (others.contains(_uid(p))) {
              expect(
                _meta(p)['deletionTimestamp'],
                isNull,
                reason: '${_meta(p)['namespace']}/${_meta(p)['name']}',
              );
            }
          }

          // Uncordon lewat app.
          final cordonedNode = await rig.get(kNodeType, _node, namespace: null);
          final r = await rig.run(
            cordonSpec(cordonedNode, on: false),
            probe: () async => await actionNodeCordoned(),
          );
          expect(r, isA<ActionDone>(), reason: _why(r));
          expect(await actionNodeCordoned(), isFalse);
        },
      );

      actionTest(
        'CronJob: suspend dan lanjutkan; Job dari CronJob punya pemilik dan '
        'anotasi manual, dan log-nya terbaca',
        () async {
          await _cronJob(rig, 'uji-cron');
        },
      );

      actionTest(
        'container debug di pod pause: tanpa shell → debug, lalu attach '
        'dan echo',
        () async {
          await _debug(rig, 'debug-pause');
        },
      );
    });

    group('lewat bastion', () {
      late _Rig rig;
      setUp(() async {
        ran++;
        rig = _Rig(await _connected(labBastionSession()), log);
      });
      tearDown(() => rig.dispose());

      final counted = bastionSkip == null;
      actionTest(
        'edit, scale, hapus pod, dan satu eviction',
        counted: counted,
        () async {
          await labApply(_deployment('bastion-web', replicas: 2));
          await labApply(_pod('bastion-pod'));
          await _rollout('bastion-web');
          await _settled('deployment', 'bastion-web');
          await _settled('pod', 'bastion-pod');
          final t = rig.type('apps', 'deployments');
          final podType = rig.type('', 'pods');

          final base = EditBase.fromRaw(
            await rig.get(t, 'bastion-web'),
            apiVersion: t.apiVersion,
            kind: t.kind,
          );
          final ok = checkEdit(base, _withLabel(base, 'lewat', 'bastion'));
          var r = await rig.run(
            editSpec(t, base, ok as EditOk),
            probe: _probe('deployment', 'bastion-web'),
          );
          expect(r, isA<ActionDone>(), reason: _why(r));
          expect(
            _meta(await _kget('deployment', 'bastion-web'))['labels'],
            containsPair('lewat', 'bastion'),
          );

          r = await rig.run(
            scaleSpec(t, await rig.get(t, 'bastion-web'), 1),
            probe: _probe('deployment', 'bastion-web'),
          );
          expect(r, isA<ActionDone>(), reason: _why(r));
          expect(
            ((await _kget('deployment', 'bastion-web'))!['spec']
                as Map)['replicas'],
            1,
          );

          final pod = await rig.get(podType, 'bastion-pod');
          r = await rig.run(
            deleteSpec(podType, pod),
            probe: _probe('pod', 'bastion-pod'),
          );
          expect(r, isA<ActionDone>(), reason: _why(r));

          await _rollout('bastion-web');
          final victim = (await _pods('app=bastion-web'))
              .firstWhere((p) => _meta(p)['deletionTimestamp'] == null);
          final ref = PodRef(
            namespace: _ns,
            name: '${_meta(victim)['name']}',
            uid: _uid(victim),
          );
          r = await rig.run(
            evictionSpec(ref, node: '${(victim['spec'] as Map)['nodeName']}'),
            probe: _probe('pod', ref.name),
          );
          expect(r, isA<ActionDone>(), reason: _why(r));
          await _until(() async {
            final now = await _kget('pod', ref.name);
            return now == null || _meta(now)['deletionTimestamp'] != null;
          }, 'pod dievakuasi');
          await _until(
            () async => (await _kget('pod', 'bastion-pod')) == null,
            'bastion-pod terhapus',
          );
        },
      );

      actionTest(
        'CronJob: suspend, lanjutkan, dan jalankan sekarang lewat '
        'terowongan',
        counted: counted,
        () async {
          await _cronJob(rig, 'bastion-cron');
        },
      );

      actionTest(
        'container debug di pod pause, lalu attach (websocket lewat '
        'terowongan) dan echo',
        counted: counted,
        () async {
          await _debug(rig, 'bastion-debug');
        },
      );
    }, skip: bastionSkip);

    group('akun terbatas', () {
      test('semua aksi nonaktif dengan alasan RBAC, tanpa dialog dan tanpa '
          'catatan; permintaan yang dipaksa ditolak server (403)', () async {
        await labApply(_deployment('terbatas-web'));
        await labApply(_pod('terbatas-pod'));
        await labApply('''
apiVersion: batch/v1
kind: CronJob
metadata: {name: terbatas-cron, namespace: $_ns}
spec:
  schedule: "0 0 1 1 *"
  suspend: true
  jobTemplate:
    spec:
      template:
        spec:
          restartPolicy: Never
          containers: [{name: kerja, image: busybox:1.36, command: ["true"]}]
''');
        // Objek dibaca admin: akun terbatas tidak bisa membaca namespace uji.
        final dep = (await _kget('deployment', 'terbatas-web'))!;
        final pod = (await _kget('pod', 'terbatas-pod'))!;
        final cj = (await _kget('cronjob', 'terbatas-cron'))!;
        final node = (await _kget('node', _node, namespace: null))!;

        final limitedDir = Directory.systemTemp.createTempSync(
          'hegi-lab-terbatas',
        );
        addTearDown(() => limitedDir.deleteSync(recursive: true));
        final limitedLog = ActionLog('${limitedDir.path}/kube-actions.jsonl');
        final rig = _Rig(
          await _connected(labSession(labLimitedConfig)),
          limitedLog,
        );
        addTearDown(rig.dispose);
        final t = rig.type('apps', 'deployments');
        final podType = rig.type('', 'pods');
        // Yang boleh dibaca akun ini: pod team-a/sample.
        final sample = await rig.get(podType, 'sample', namespace: 'team-a');

        final base = EditBase.fromRaw(
          dep,
          apiVersion: t.apiVersion,
          kind: t.kind,
        );
        final edit =
            checkEdit(base, _withLabel(base, 'diubah', 'ya')) as EditOk;
        final plan = planDrain(_node, [pod]);
        final specs = <KubeActionSpec>[
          editSpec(t, base, edit),
          restartSpec(t, dep, DateTime.now()),
          scaleSpec(t, dep, 2),
          scaleSpec(t, dep, 0),
          rollbackProbeSpec(t, dep),
          deleteSpec(podType, pod),
          deleteSpec(podType, sample),
          cordonSpec(node, on: true),
          drainSpec(node, plan, includeUnmanaged: true),
          evictionSpec(
            PodRef(namespace: 'team-a', name: 'sample', uid: _uid(sample)),
            node: _node,
          ),
          suspendSpec(cj, suspend: false, type: rig.type('batch', 'cronjobs')),
          runNowSpec(cj, manualJobSuffix()),
          debugSpec(
            pod,
            image: kDebugDefaultImage,
            name: newDebugContainerName(pod),
          ),
        ];
        for (final s in specs) {
          expect(rig.runner.blockedReason(s), isNull, reason: s.title);
          final why = await rig.runner.deniedReason(s);
          expect(why, startsWith('Butuh izin'), reason: s.title);
          final r = await rig.runner.run(_Ctx(), s);
          expect(r, isA<ActionDenied>(), reason: s.title);
          expect((r as ActionDenied).reason, why);
        }
        expect(rig.ui.decisions, isEmpty, reason: 'tanpa dialog izin');
        expect(rig.ui.dryRuns, isEmpty);
        expect(
          await limitedLog.watch().first,
          isEmpty,
          reason: 'tanpa catatan',
        );

        // Dipaksa: izin akses dari gerbang, langsung ke KubeClient.mutate.
        // Hanya sasaran di namespace uji (dan node uji): akun ini tidak
        // boleh menyentuhnya, jadi tetap 403, tanpa mengarah ke team-a.
        final terbatasEviction = evictionSpec(
          PodRef(namespace: _ns, name: 'terbatas-pod', uid: _uid(pod)),
          node: _node,
        );
        for (final s in [
          specs[0],
          specs[3],
          specs[5],
          specs[7],
          terbatasEviction,
        ]) {
          final req = s.build();
          final grant = await rig.access.request(
            s.action,
            target: mutationTarget(
              req.verb,
              req.type,
              namespace: req.namespace,
              name: req.name,
              subresource: req.subresource,
            ),
            typedName: s.name,
            confirm: (_) async => const Clicked(),
          );
          Object? error;
          try {
            await rig.client.mutate(req, grant: grant!, dryRun: true);
          } catch (e) {
            error = e;
          }
          expect(error, isA<KubeFailure>(), reason: s.title);
          final f = error! as KubeFailure;
          expect(
            (f.status, f.kind),
            (403, KubeFailureKind.forbidden),
            reason: s.title,
          );
        }
        expect(
          _uid(await _kget('pod', 'sample', namespace: 'team-a')),
          _uid(sample),
        );
        final terbatas = await _kget('pod', 'terbatas-pod');
        expect(_uid(terbatas), _uid(pod));
        expect(_meta(terbatas)['deletionTimestamp'], isNull);
        expect(await actionNodeCordoned(), isFalse);
      });
    });

    // Paling akhir: menghapus namespace uji itu sendiri. Registry namespace
    // menangani dryRun di jalurnya sendiri (bukan store umum), jadi dibuktikan
    // di server sungguhan bahwa dry-run DELETE tidak memulai penghapusan.
    group('hapus namespace', () {
      late _Rig rig;
      setUp(() async {
        ran++;
        rig = _Rig(await _connected(labSession()), log);
      });
      tearDown(() => rig.dispose());

      actionTest('hapus Namespace $_ns lewat app: dry-run tidak memulai '
          'penghapusan, yang nyata membuatnya Terminating', () async {
        final t = rig.type('', 'namespaces');
        rig.level = ProtectionLevel.production;
        final ns = await rig.get(t, _ns, namespace: null);
        Future<Object?> probe() async {
          final o = await _kget('namespace', _ns, namespace: null);
          return {
            'uid': _meta(o)['uid'],
            'deletionTimestamp': _meta(o)['deletionTimestamp'],
            'phase': (o?['status'] as Map?)?['phase'],
          };
        }

        // Selagi dialog langkah 2 terbuka: masih Active, belum dihapus.
        expect(await probe(), {
          'uid': _uid(ns),
          'deletionTimestamp': null,
          'phase': 'Active',
        });
        final asked = rig.ui.decisions.length;
        final r = await rig.run(deleteSpec(t, ns), probe: probe);
        expect(r, isA<ActionDone>(), reason: _why(r));
        final d = rig.ui.decisions[asked];
        expect(d, isA<NeedsTypedName>());
        expect((d as NeedsTypedName).expected, _ns);
        final after = await _kget('namespace', _ns, namespace: null);
        expect(
          after == null ||
              (_meta(after)['deletionTimestamp'] != null &&
                  (after['status'] as Map?)?['phase'] == 'Terminating'),
          isTrue,
          reason: 'namespace sedang dihapus',
        );
      });
    });

    group('catatan aksi', () {
      test('memuat semua aksi (dry-run dan nyata) dan tidak memuat nilai '
          'Secret', () async {
        if (ran < declared) {
          return markTestSkipped(
            'Hanya $ran dari $declared tes aksi berjalan di proses ini; '
            'catatan aksi memeriksa catatan semuanya. Jalankan seluruh '
            'berkas tanpa --plain-name/--name.',
          );
        }
        final text = File(log.path).readAsStringSync();
        for (final v in [_fakeOld, _fakeNew, _b64(_fakeOld), _b64(_fakeNew)]) {
          expect(text.contains(v), isFalse, reason: 'nilai Secret di catatan');
        }
        final records = await log.watch().first;
        expect(records, isNotEmpty);
        for (final r in records) {
          expect(
            r.outcome,
            isNot(ActionOutcome.started),
            reason: '${r.detail}',
          );
          expect(r.contextFile, contains('testlab/kube/'));
        }
        bool has(String kind, String name, String verb, {bool prefix = false}) {
          bool hit(ActionRecord r, bool dry) =>
              r.kind == kind &&
              (prefix ? r.name.startsWith(name) : r.name == name) &&
              r.verb == verb &&
              r.dryRun == dry &&
              r.outcome == ActionOutcome.succeeded &&
              r.namespace ==
                  (kind == 'Node' || kind == 'Namespace' ? null : _ns);
          return records.any((r) => hit(r, true)) &&
              records.any((r) => hit(r, false));
        }

        for (final (kind, name, verb, prefix) in [
          ('Deployment', 'edit-web', 'patch', false),
          ('Secret', 'uji-rahasia', 'patch', false),
          ('Deployment', 'restart-web', 'patch', false),
          ('Deployment', 'scale-web', 'patch', false),
          ('Deployment', 'rollback-web', 'patch', false),
          ('Deployment', 'rollback-sh', 'patch', false),
          ('Pod', 'hapus-pod', 'delete', false),
          ('Node', _node, 'patch', false),
          ('Pod', 'drain-bebas-', 'create', true),
          ('Pod', 'drain-tahan-', 'create', true),
          ('CronJob', 'uji-cron', 'patch', false),
          ('Job', 'uji-cron-manual-', 'create', true),
          ('Pod', 'debug-pause', 'patch', false),
          ('Namespace', _ns, 'delete', false),
        ]) {
          expect(
            has(kind, name, verb, prefix: prefix),
            isTrue,
            reason: '$kind $name $verb',
          );
        }
        if (bastionSkip == null) {
          expect(has('Deployment', 'bastion-web', 'patch'), isTrue);
          expect(has('Pod', 'bastion-pod', 'delete'), isTrue);
          expect(has('Pod', 'bastion-web-', 'create', prefix: true), isTrue);
          expect(has('CronJob', 'bastion-cron', 'patch'), isTrue);
          expect(
            has('Job', 'bastion-cron-manual-', 'create', prefix: true),
            isTrue,
          );
          expect(has('Pod', 'bastion-debug', 'patch'), isTrue);
        }
        // Penolakan konflik tercatat sebagai dry-run gagal, tanpa yang nyata.
        expect(
          records.any(
            (r) =>
                r.name == 'hapus-pod' &&
                r.dryRun &&
                r.outcome == ActionOutcome.failed &&
                (r.detail ?? '').contains('HTTP 409'),
          ),
          isTrue,
        );
      });
    });
  }, skip: skip);
}
