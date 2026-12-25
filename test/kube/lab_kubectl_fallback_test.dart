// Cadangan lewat kubectl SUNGGUHAN terhadap lab lokal (./testlab/lab.sh
// k8s-up): memastikan anggapan tentang kubectl yang tidak bisa dibuktikan
// kubectl palsu. Dilewati bila lab mati. "WebSocket tidak dilayani" ditirukan
// di sisi app. Yang dibuat hanya pod uji berlabel, selalu dihapus lagi.
//
// kubectl dicari di PATH milik tes, dijalankan dengan path lengkap, dengan
// KUBECONFIG berisi kubeconfig lab yang sudah diperiksa dan HOME sementara.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_pty/flutter_pty.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/exec_session.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_channel.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubectl_context.dart';
import 'package:nexus_term/src/kube/kubectl_fallback.dart';
import 'package:nexus_term/src/kube/port_forwarder.dart';
import 'package:nexus_term/src/kube/protection.dart';

import '../support/kube_lab.dart';
import '../support/real_pty.dart';
import '../support/temp_dir.dart';

/// Klien yang dijawab seperti oleh API server tanpa WebSocket.
class _OldServerClient extends KubeClient {
  _OldServerClient(KubeClient real)
    : super(
        context: real.context,
        transport: real.transport,
        credentials: real.credentials,
      );

  static Never _refuse() => throw ChannelRejected(
    KubeFailure(KubeFailureKind.tooOld, 'ditirukan'),
    websocketUnsupported: true,
  );

  @override
  Future<KubeChannel> openExec({
    required String namespace,
    required String pod,
    required String container,
    required List<String> command,
    bool tty = true,
    bool stdin = true,
    required AccessGrant grant,
  }) async => _refuse();

  @override
  Future<KubeChannel> openPortForward({
    required String namespace,
    required String pod,
    required int port,
    required String targetKind,
    required String targetName,
    required AccessGrant grant,
    Future<void>? cancel,
  }) async => _refuse();
}

class _OldServerSession extends ClusterSession {
  _OldServerSession(
    super.context,
    super.settings, {
    required super.openSsh,
    super.environment,
    super.dialer,
  });

  KubeClient? _real;
  KubeClient? _old;

  @override
  KubeClient? get client {
    final now = super.client;
    if (now == null) return null;
    if (!identical(now, _real)) _old = _OldServerClient(_real = now);
    return _old;
  }
}

Future<void> _until(
  FutureOr<bool> Function() cond,
  String what, [
  int seconds = 30,
]) async {
  final sw = Stopwatch()..start();
  while (!await cond()) {
    if (sw.elapsed > Duration(seconds: seconds)) fail('Menunggu $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<void> main() async {
  final skip = await kubeLabSkipReason();
  final bastionSkip = skip ?? await kubeLabBastionSkipReason();

  String? ptySkip;
  late Directory root;
  late ClusterSession cluster;
  late KubeAccess access;
  late KubectlFallback fallback;
  late KubeForwardManager manager;
  late String pod;
  var readOnly = false;
  final shells = <ExecSession>[];
  final ptys = <Pty>[];
  final processes = <Process>[];
  Future<void> Function()? afterContext;

  setUpAll(() async {
    if (skip == null) ptySkip = await loadRealPty();
  });

  Map<String, String> environment(String config) => {
    'HOME': '${root.path}/home',
    'PATH': Platform.environment['PATH'] ?? '',
    'KUBECONFIG': File(config).absolute.path,
  };

  KubectlFallback fallbackFor(ClusterSession s) => KubectlFallback(
    s,
    createContext: (s, {namespace, required grant}) async {
      final c = await KubectlContext.create(
        s,
        namespace: namespace,
        grant: grant,
        tempBase: Directory('${root.path}/tmp'),
        stateDir: Directory('${root.path}/state'),
      );
      await afterContext?.call();
      return c;
    },
    startPty:
        (
          exe, {
          arguments = const [],
          workingDirectory,
          environment,
          rows = 25,
          columns = 80,
          ackRead = false,
        }) {
          final p = Pty.start(
            exe,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment,
            rows: rows,
            columns: columns,
            ackRead: ackRead,
          );
          ptys.add(p);
          return p;
        },
    startProcess:
        (exe, args, {environment, includeParentEnvironment = true}) async {
          final p = await Process.start(
            exe,
            args,
            environment: environment,
            includeParentEnvironment: includeParentEnvironment,
          );
          processes.add(p);
          return p;
        },
  );

  setUp(() async {
    pod = newLabProbeName();
    root = Directory.systemTemp.createTempSync('hegi-lab-fallback');
    for (final d in ['home', 'tmp']) {
      Directory('${root.path}/$d').createSync();
    }
    final ctx = labContext(File(labAdminConfig).absolute.path);
    final s = ctx.cluster.server;
    cluster = trackedLabSession(
      _OldServerSession(
        ctx,
        ClusterSettings(contextKey: ctx.key),
        openSsh: (_, _) => throw StateError('tes ini tidak memakai SSH'),
        environment: () async => environment(labAdminConfig),
        dialer: (_, _) => (host, port) {
          if (host != s.host || port != s.port) throw StateError('di luar lab');
          return directDialer()(host, port);
        },
      ),
    );
    readOnly = false;
    afterContext = null;
    access = KubeAccess(
      level: () => ProtectionLevel.careful,
      globalReadOnly: () => readOnly,
      routeIdentity: () => cluster.routeIdentity,
    );
    cluster.addListener(access.refresh);
    await cluster.connect();
    expect(cluster.failure?.full, isNull);
    fallback = fallbackFor(cluster);
    manager = KubeForwardManager(
      session: cluster,
      access: access,
      kubectl: fallback,
    );
  });

  bool alive(int pid) {
    final r = Process.runSync('/bin/ps', ['-o', 'stat=', '-p', '$pid']);
    final stat = '${r.stdout}'.trim();
    return stat.isNotEmpty && !stat.startsWith('Z');
  }

  // Terakhir, juga bila yang di bawah ini gagal lebih dulu.
  tearDown(() => deleteTemp(root));
  tearDown(() => deleteLabProbes(pod));
  tearDown(() async {
    for (final s in shells) {
      s.dispose();
    }
    manager.dispose();
    await KubectlFallback.closeAll();
    for (final pid in [
      for (final p in ptys) p.pid,
      for (final p in processes) p.pid,
    ]) {
      await _until(() => !alive(pid), 'kubectl $pid berhenti', 5);
    }
    expect(Directory('${root.path}/tmp').listSync(), isEmpty);
    shells.clear();
    ptys.clear();
    processes.clear();
  });

  Future<void> createPod({String image = 'busybox:1.36', String? run}) async {
    await labKubectl([
      'run', pod, '-n', labProbeNamespace, '--labels=$labProbeLabel', //
      '--image=$image', '--restart=Never', labProbeDeadline,
      if (run != null) ...['--command', '--', 'sh', '-c', run],
    ]);
    await labKubectl([
      'wait', '--for=condition=Ready', 'pod/$pod', '-n', labProbeNamespace, //
      '--timeout=60s',
    ], timeout: const Duration(seconds: 70));
  }

  Future<void> removePod() => labKubectl([
    'delete', 'pod', pod, '-n', labProbeNamespace, '--grace-period=1', //
  ]);

  Future<Map<String, dynamic>> readPod() => cluster.client!.getJson(
    '/api/v1/namespaces/$labProbeNamespace/pods/$pod',
  );

  Future<AccessGrant> grantFor(KubeAction a, String target) async =>
      (await access.request(
        a,
        target: target,
        confirm: (_) async => const Clicked(),
      ))!;

  Future<ExecSession> shell() async {
    final uid = ((await readPod())['metadata'] as Map)['uid'] as String;
    final s = ExecSession(
      client: cluster.client!,
      access: access,
      grant: await grantFor(
        KubeAction.shell,
        execTarget(labProbeNamespace, pod, pod),
      ),
      namespace: labProbeNamespace,
      pod: pod,
      container: pod,
      uid: uid,
      kubectl: fallback,
    );
    shells.add(s);
    s
      ..start()
      ..terminal.resize(101, 31);
    return s;
  }

  String screen(ExecSession s) => s.terminal.buffer.getText();

  Future<ExecSession> opened() async {
    final s = await shell();
    await _until(
      () => s.connected.value && screen(s).contains('#'),
      'shell (${s.ended.value?.reason})',
    );
    return s;
  }

  Future<ExecEnd> end(ExecSession s) async {
    await _until(() => s.ended.value != null, 'berakhir');
    return s.ended.value!;
  }

  Future<KubeForward> forward(int port) async {
    final t = await manager.resolve(
      await _podType(cluster),
      await readPod(),
      ForwardPort(port),
    );
    return manager.open(
      t,
      grant: await grantFor(KubeAction.portForward, t.grantTarget),
    );
  }

  Future<List<int>> get(KubeForward f, String path) async {
    final s = await Socket.connect('127.0.0.1', f.localPort);
    s.done.ignore();
    s.write('GET $path HTTP/1.0\r\n\r\n');
    final got = BytesBuilder();
    try {
      await s.forEach(got.add).timeout(const Duration(seconds: 60));
    } on SocketException {
      // Diputus app.
    }
    s.destroy();
    return got.toBytes();
  }

  group('kubectl sungguhan', skip: skip, () {
    test('exec: penanda tersembunyi, ukuran, masukan, kode keluar', () async {
      if (ptySkip != null) return markTestSkipped(ptySkip!);
      await createPod(run: 'sleep 3000');
      final s = await opened();
      // Hanya prompt. busybox menggambarnya lagi bila ukuran terminal dari
      // kubectl baru tiba sesudah shell mulai.
      expect(screen(s).trim(), matches(RegExp(r'^(\S*\s?#\s*)+$')));
      s.writeInput('stty size\r');
      await _until(() => screen(s).contains('31 101'), 'ukuran');
      s.terminal.resize(90, 20);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      s.writeInput('stty size; echo \$TERM\r');
      await _until(() => screen(s).contains('20 90'), 'ukuran baru');
      await _until(() => screen(s).contains('xterm-256color'), 'TERM');
      readOnly = true;
      access.refresh();
      s.writeInput('echo TERKIRIM\r');
      readOnly = false;
      access.refresh();
      s.writeInput('exit 7\r');
      final e = await end(s);
      expect((e.exitCode, e.reason), (7, null));
      expect(screen(s), isNot(contains('TERKIRIM')));
    });

    test('exec: pod diganti selagi dibuka → ditutup tanpa masukan', () async {
      if (ptySkip != null) return markTestSkipped(ptySkip!);
      await createPod(run: 'sleep 3000');
      afterContext = () async {
        afterContext = null;
        await removePod();
        await createPod(run: 'sleep 3000');
      };
      final s = await shell();
      await _until(() => s.ended.value != null, 'berakhir', 90);
      expect(ptys, hasLength(1), reason: 'kubectl sampai ke pod yang baru');
      expect(s.ended.value!.reason, contains('diganti pod baru'));
      expect(screen(s).trim(), isEmpty);
    });

    test('exec: image tanpa shell dikenali', () async {
      if (ptySkip != null) return markTestSkipped(ptySkip!);
      await createPod(image: 'registry.k8s.io/pause:3.9');
      final e = await end(await shell());
      expect(e.noShell, isTrue, reason: e.reason);
    });

    test('exec: keluaran deras dan masukan yang tidak dibaca', () async {
      if (ptySkip != null) return markTestSkipped(ptySkip!);
      await createPod(run: 'sleep 3000');
      final s = await opened();
      var worst = Duration.zero;
      final tick = Stopwatch()..start();
      final watch = Timer.periodic(const Duration(milliseconds: 5), (_) {
        worst = tick.elapsed > worst ? tick.elapsed : worst;
        tick.reset();
      });
      s.writeInput(
        'yes 0123456789abcdef | head -c 8000000; echo SELESAI-\$?\r',
      );
      var peak = 0;
      await _until(
        () {
          peak = max(peak, s.outputBacklog);
          return screen(s).contains('SELESAI-0');
        },
        'keluaran deras',
        90,
      );
      expect(peak, lessThan(8 * 1024 * 1024));
      // `sleep` tidak membaca: 1 MB tidak boleh menahan UI.
      s.writeInput('sleep 100\r');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      s.writeInput('${'x' * 99}\r' * 10000);
      await Future<void>.delayed(const Duration(seconds: 5));
      watch.cancel();
      expect(worst, lessThan(const Duration(milliseconds: 500)));
      s.dispose();
      await KubectlFallback.closeAll();
    });

    test('port-forward: 20 MB utuh, port tertutup, lalu pulih', () async {
      await createPod(
        run:
            'mkdir /w; head -c 20971520 /dev/urandom > /w/besar; '
            'cksum < /w/besar > /w/jumlah; httpd -p 8080 -h /w; sleep 3000',
      );
      final f = await forward(8080);
      late String sum;
      await _until(() async {
        final t = latin1.decode(await get(f, '/jumlah'));
        sum = t.split('\r\n\r\n').last.trim();
        return t.contains('200 OK') && sum.isNotEmpty;
      }, 'httpd (${f.lastError})');
      expect(f.viaKubectl, isTrue);
      expect(f.lastError, isNull);
      final reply = await get(f, '/besar');
      final head = latin1.decode(reply.take(1000).toList()).indexOf('\r\n\r\n');
      final check = await Process.start('/usr/bin/cksum', const []);
      check.stdin.add(reply.sublist(head + 4));
      await check.stdin.close();
      final local = await check.stdout.transform(utf8.decoder).join();
      expect(local.trim(), sum);
      expect(processes, hasLength(1));

      final bad = await forward(9999);
      expect(await get(bad, '/'), isEmpty);
      await _until(() => bad.lastError != null, 'galat');
      expect(
        bad.lastError,
        contains('Tidak ada yang mendengarkan di port 9999'),
      );
      expect(latin1.decode(await get(f, '/jumlah')), contains(sum));
    });

    test('port-forward: pod diganti sesudahnya → berhenti', () async {
      const run = 'httpd -p 8080 -h /etc; sleep 3000';
      await createPod(run: run);
      final f = await forward(8080);
      await _until(
        () async => latin1.decode(await get(f, '/hostname')).contains(pod),
        'httpd',
      );
      await removePod();
      await createPod(run: run);
      expect(await get(f, '/hostname'), isEmpty);
      await _until(() => f.state == ForwardState.stopped, 'berhenti');
      expect(f.stopReason, contains('diganti pod baru'));
    });

    test('port-forward: pod diganti selagi dibuka → tidak dipakai', () async {
      const run = 'httpd -p 8080 -h /etc; sleep 3000';
      await createPod(run: run);
      final f = await forward(8080);
      afterContext = () async {
        afterContext = null;
        await removePod();
        await createPod(run: run);
      };
      expect(await get(f, '/hostname'), isEmpty);
      expect(processes, hasLength(1), reason: 'sampai ke pod yang baru');
      expect(f.stopReason, contains('diganti pod baru'));
    });
  });

  test('lewat bastion: exec dan port-forward', skip: bastionSkip, () async {
    if (ptySkip != null) return markTestSkipped(ptySkip!);
    await createPod(run: 'httpd -p 8080 -h /etc; sleep 3000');
    final s = labBastionSession(environment: environment(labBastionConfig));
    await s.connect();
    expect(s.failure?.full, isNull);
    final gate = KubeAccess(
      level: () => ProtectionLevel.careful,
      globalReadOnly: () => false,
      routeIdentity: () => s.routeIdentity,
    );
    Future<AccessLease> lease(KubeAction a) async => (await gate.request(
      a,
      target: 'x',
      confirm: (_) async => const Clicked(),
    ))!.lease(a);
    final via = fallbackFor(s);
    final k = via.exec(
      namespace: labProbeNamespace,
      pod: pod,
      container: pod,
      shell: '/bin/sh',
      script: 'exec sh',
      size: (80, 24),
      lease: await lease(KubeAction.shell),
    );
    await k.open();
    final out = StringBuffer();
    k.frames.listen((f) {
      if (f.$1 == 1) out.write(utf8.decode(f.$2, allowMalformed: true));
    });
    k.send(0, utf8.encode('hostname\r'));
    await _until(() => '$out'.contains(pod), 'hostname');
    await k.close();

    final p = via.forward(
      namespace: labProbeNamespace,
      pod: pod,
      port: 8080,
      lease: await lease(KubeAction.portForward),
      onTrouble: fail,
    );
    await p.open();
    final c = await p.connect();
    final got = StringBuffer();
    c.frames.listen((f) => got.write(latin1.decode(f.$2)));
    c.send(0, ascii.encode('GET /hostname HTTP/1.0\r\n\r\n'));
    await _until(() => '$got'.contains(pod), 'balasan httpd');
    await p.close();
    expect(KubectlFallback.anyLive(s), isFalse);
    gate.dispose();
  });
}

Future<KubeResourceType> _podType(ClusterSession s) async =>
    s.discovery!.types.firstWhere((t) => t.group == '' && t.kind == 'Pod');
