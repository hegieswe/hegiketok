// Log, shell, port-forward, dan terminal kubectl terhadap lab SUNGGUHAN
// (./testlab/lab.sh k8s-up), langsung dan lewat bastion SSH lab. Dilewati bila
// lab mati; pemilihan server dijaga ../support/kube_lab.dart.
//
// Yang dibuat hanya satu pod uji berlabel per tes, selalu dihapus lagi.
//
// kubectl sungguhan dijalankan di zsh sungguhan dengan HOME sementara, dan
// baru diketik setelah shell itu sendiri membuktikan KUBECONFIG dan HOME-nya
// (lihat [_Terminal.prove]).
@Timeout(Duration(minutes: 4))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter_pty/flutter_pty.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/cluster_dock.dart';
import 'package:nexus_term/src/features/kube/cluster_tab.dart';
import 'package:nexus_term/src/features/kube/exec_view.dart'
    show ShellDockItem;
import 'package:nexus_term/src/features/kube/kube_action_button.dart';
import 'package:nexus_term/src/features/kube/kubectl_terminal.dart';
import 'package:nexus_term/src/features/kube/log_dock_item.dart';
import 'package:nexus_term/src/features/kube/pod_permission.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/exec_session.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_channel.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kubectl_context.dart';
import 'package:nexus_term/src/kube/log_session.dart';
import 'package:nexus_term/src/kube/port_forwarder.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/kube/shell_launch.dart';
import 'package:nexus_term/src/util/open_external.dart';
import 'package:xterm/xterm.dart' show TerminalKey;

import '../support/app_harness.dart';
import '../support/kube_lab.dart';
import '../support/kube_view_fixtures.dart';
import '../support/real_pty.dart';

Future<void> _until(
  FutureOr<bool> Function() cond,
  String Function() what, {
  int seconds = 30,
}) async {
  final sw = Stopwatch()..start();
  while (!await cond()) {
    if (sw.elapsed > Duration(seconds: seconds)) fail('Menunggu ${what()}');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<ClusterSession> _connected(ClusterSession s) async {
  await s.connect();
  expect(s.failure?.full, isNull);
  return s;
}

KubeResourceType _type(ClusterSession s, String group, String plural) =>
    s.discovery!.byPlural(group, plural)!;

Future<Map<String, dynamic>> _read(
  ClusterSession s,
  KubeResourceType type,
  String namespace,
  String name,
) => s.client!.getJson(type.path(namespace: namespace, name: name));

String _screen(ExecSession s) => s.terminal.buffer.getText();

/// Tanya ukurannya di dalam container sampai [size]. App mengirim ukuran
/// sebelum ketikannya, tetapi lewat kanal lain: di node yang sibuk, shell bisa
/// membaca ketikan lebih dulu dan menjawab dengan ukuran lama.
Future<void> _sizeBecomes(ExecSession s, String size) async {
  var asked = Stopwatch();
  await _until(() {
    if (_screen(s).contains(size)) return true;
    if (!asked.isRunning || asked.elapsed > const Duration(seconds: 1)) {
      s.writeInput('stty size\r');
      asked = Stopwatch()..start();
    }
    return false;
  }, () => 'ukuran $size, di layar: ${_screen(s).trim()}');
}

/// Nomor di akhir baris `n-<nomor>`.
List<int> _numbers(Iterable<LogLine> lines) => [
  for (final l in lines) int.parse(l.text.split('-').last),
];

List<int> _range(int from, int to) => [for (var i = from; i <= to; i++) i];

Future<List<int>> _get(int port, String path) async {
  final s = await Socket.connect('127.0.0.1', port);
  s.done.ignore();
  s.write('GET $path HTTP/1.0\r\n\r\n');
  final got = BytesBuilder(copy: false);
  try {
    await s.forEach(got.add).timeout(const Duration(seconds: 90));
  } on SocketException {
    // Diputus app.
  } finally {
    s.destroy();
  }
  return got.takeBytes();
}

Future<String> _cksum(List<int> bytes) async {
  final p = await Process.start('/usr/bin/cksum', const []);
  p.stdin.add(bytes);
  await p.stdin.close();
  return (await p.stdout.transform(utf8.decoder).join()).trim();
}

/// Gerbang akses, pengelola port-forward, dan dock untuk satu sesi, seperti
/// yang dimiliki tab cluster.
class _Rig {
  _Rig(this.session) {
    session.addListener(access.refresh);
  }

  final ClusterSession session;
  late final access = KubeAccess(
    level: () => ProtectionLevel.careful,
    globalReadOnly: () => false,
    routeIdentity: () => session.routeIdentity,
  );
  late final manager = KubeForwardManager(session: session, access: access);
  final dock = DockController();
  final shells = <ExecSession>[];

  Future<AccessGrant> grant(KubeAction a, String target) async =>
      (await access.request(
        a,
        target: target,
        confirm: (_) async => const Clicked(),
      ))!;

  Future<ExecSession> shell(String pod) async {
    final o = await _read(
      session,
      _type(session, '', 'pods'),
      labProbeNamespace,
      pod,
    );
    final s = ExecSession(
      client: session.client!,
      access: access,
      grant: await grant(
        KubeAction.shell,
        execTarget(labProbeNamespace, pod, pod),
      ),
      namespace: labProbeNamespace,
      pod: pod,
      container: pod,
      uid: (o['metadata'] as Map)['uid'] as String,
    );
    shells.add(s);
    s
      ..start()
      ..terminal.resize(101, 31);
    return s;
  }

  Future<ExecSession> opened(String pod) async {
    final s = await shell(pod);
    await _until(
      () => s.connected.value && _screen(s).contains('#'),
      () => 'shell (${s.ended.value?.reason})',
    );
    // busybox membuang ketikan yang tiba bersama jawaban posisi kursornya.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    return s;
  }

  Future<KubeForward> forward(
    KubeResourceType type,
    Map<String, dynamic> object,
    int port,
  ) async {
    final t = await manager.resolve(type, object, ForwardPort(port));
    return manager.open(
      t,
      grant: await grant(KubeAction.portForward, t.grantTarget),
    );
  }

  Future<KubeForward> forwardPod(String pod, int port) async {
    final type = _type(session, '', 'pods');
    return forward(
      type,
      await _read(session, type, labProbeNamespace, pod),
      port,
    );
  }

  Future<ExecEnd> ended(ExecSession s) async {
    await _until(() => s.ended.value != null, () => 'shell berakhir');
    return s.ended.value!;
  }

  void dispose() {
    for (final s in shells) {
      s.dispose();
    }
    manager.dispose();
    dock.dispose();
    session.removeListener(access.refresh);
    access.dispose();
  }
}

/// Terminal kubectl app dengan zsh, PTY, dan kubectl sungguhan; HOME, rc, dan
/// semua berkasnya di [root].
class _Terminal {
  _Terminal(this.rig, this.root, this.config) {
    launcher = KubectlLauncher(
      session: rig.session,
      access: rig.access,
      dock: rig.dock,
      host: () => host,
    );
  }

  final _Rig rig;
  final Directory root;

  /// Kubeconfig lab yang dipakai sesinya, path lengkap.
  final String config;
  final ptys = <Pty>[];
  late final KubectlLauncher launcher;
  KubectlTerminalItem? _item;
  KubectlTerminalItem get item => _item!;

  String get home => '${root.path}/home';
  Directory get work => Directory('${root.path}/tmp');

  /// Yang disetel rc pengguna: cluster lain, di port yang tidak dilayani.
  String get other => '${root.path}/lain';

  static Map<String, String> environment(Directory root, String config) => {
    'HOME': '${root.path}/home',
    'PATH': Platform.environment['PATH'] ?? '',
    'KUBECONFIG': File(config).absolute.path,
  };

  static Directory prepare() {
    final root = Directory.systemTemp.createTempSync('hegi-lab-terminal');
    for (final d in ['home', 'tmp', 'state']) {
      Directory('${root.path}/$d').createSync();
    }
    File('${root.path}/lain').writeAsStringSync('''
apiVersion: v1
kind: Config
current-context: bukan-lab
contexts:
- name: bukan-lab
  context: {cluster: bukan-lab, user: bukan-lab}
clusters:
- name: bukan-lab
  cluster: {server: "https://127.0.0.1:1"}
users:
- name: bukan-lab
  user: {token: bukan-token}
''');
    File('${root.path}/home/.zshrc').writeAsStringSync(
      'export KUBECONFIG="${root.path}/lain"\n'
      "PS1='siap> '\n",
    );
    return root;
  }

  late final host = KubectlHost(
    createContext: (session, {namespace, required grant}) =>
        KubectlContext.create(
          session,
          namespace: namespace,
          grant: grant,
          tempBase: work,
          stateDir: Directory('${root.path}/state'),
        ),
    openShell: (context) => context.openShell(
      shell: '/bin/zsh',
      home: home,
      environment: {
        'PATH': Platform.environment['PATH'] ?? '',
        'TERM': 'xterm-256color',
        'LANG': 'en_US.UTF-8',
      },
      base: work,
    ),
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
  );

  /// Buka, dan tunggu sampai app sendiri menyatakannya dijamin.
  Future<void> open() async {
    final i = _item = KubectlTerminalItem(
      launcher: launcher,
      host: host,
      grant: await rig.grant(
        KubeAction.kubectlTerminal,
        rig.session.context.name,
      ),
      confirmed: false,
      namespace: launcher.namespace,
    );
    expect(i.guaranteed, isFalse);
    await _until(() => i.shell != null, () => 'shell (${i.failure})');
    expect(i.guaranteed, isFalse, reason: 'shell-nya belum berjalan');
    i.shell!.terminal.resize(400, 50); // satu baris per keluaran
    await _until(() => i.guaranteed, () => 'dijamin (${i.failure}): $text');
    await prove();
  }

  String get text => item.shell!.terminal.buffer.getText();

  /// Ketik [command] dan kembalikan keluarannya, setelah prompt berikutnya
  /// diperiksa penjaga.
  Future<String> run(
    String command, {
    ShellState then = ShellState.guaranteed,
  }) async {
    expect(item.state, ShellState.guaranteed);
    final from = text.trimRight().length;
    item.shell!.terminal.textInput('$command\r');
    expect(item.guaranteed, isFalse, reason: 'perintahnya sedang berjalan');
    await _until(() => item.state == then, () => '$then: $text', seconds: 60);
    if (then == ShellState.guaranteed) expect(item.guaranteed, isTrue);
    final t = text;
    return t.substring(from < t.length ? from : 0);
  }

  /// Shell ini sendiri membuktikan bahwa yang dipakai kubectl adalah berkas
  /// konteks app di folder sementara lalu kubeconfig lab, dan HOME-nya bukan
  /// milik pengguna. Tanpa ini kubectl tidak boleh diketik.
  Future<void> prove() async {
    final out = await run(
      'for n in HOME KUBECONFIG KUBERC; do /usr/bin/printenv \$n; done',
    );
    final lines = [for (final l in const LineSplitter().convert(out)) l.trim()];
    expect(lines, contains(home));
    expect(lines, contains('off'));
    final value = lines.singleWhere((l) => l.startsWith('/') && l.contains(':'));
    final files = value.split(':');
    // Konteks app dulu, lalu pengaman milik app, lalu kubeconfig lab.
    expect(files, hasLength(3));
    expect(files[0], startsWith('${work.path}/'));
    expect(files[1], startsWith('${root.path}/state/'));
    expect(files[2], config);
    expect(config, endsWith('testlab/kube/${config.split('/').last}'));
  }

  Future<void> close() async {
    if (_item != null) await item.close();
    launcher.dispose();
    for (final p in ptys) {
      final r = Process.runSync('/bin/ps', ['-o', 'stat=', '-p', '${p.pid}']);
      final stat = '${r.stdout}'.trim();
      expect(stat.isEmpty || stat.startsWith('Z'), isTrue, reason: stat);
    }
    expect(work.listSync(), isEmpty, reason: 'berkas terminal tertinggal');
    _item?.dispose();
  }
}

Future<void> main() async {
  final skip = await kubeLabSkipReason();
  final bastionSkip = skip ?? await kubeLabBastionSkipReason();

  String? ptySkip;
  late String pod;

  setUpAll(useRealHttpForFakeApi);
  setUpAll(() async {
    if (skip == null) ptySkip = await loadRealPty();
  });
  setUp(() => pod = newLabProbeName());
  // Juga sesudah tes yang gagal.
  tearDown(() async {
    if (skip == null) await deleteLabProbes(pod);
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

  Future<_Rig> rigFor(ClusterSession s) async {
    final r = _Rig(await _connected(s));
    addTearDown(r.dispose);
    return r;
  }

  Future<LogSession> logOf(
    ClusterSession s,
    KubeResourceType type,
    String namespace,
    String name, [
    LogOptions options = const LogOptions(),
  ]) async {
    final l = LogSession(
      s,
      type: type,
      object: await _read(s, type, namespace, name),
      options: options,
    );
    addTearDown(l.dispose);
    return l;
  }

  const ticking =
      r'i=0; while :; do i=$((i+1)); echo "n-$i"; sleep 0.1; done';

  /// Diikuti 5 dtk: setiap nomor tepat sekali, berurutan.
  Future<void> followWithoutGaps(ClusterSession s) async {
    await createPod(run: ticking);
    final l = await logOf(s, _type(s, '', 'pods'), labProbeNamespace, pod);
    await _until(
      () => !l.loading && l.buffer.length > 0,
      () => 'log (${l.failure?.full})',
    );
    final before = _numbers(l.buffer.view()).last;
    await Future<void>.delayed(const Duration(seconds: 5));
    final got = _numbers(l.buffer.view());
    expect(l.sources.single.state, LogSourceState.streaming);
    expect(got, _range(1, got.last));
    expect(got.last - before, greaterThan(25), reason: 'mengalir');
  }

  /// `stty`, ganti ukuran, dan kode keluar.
  Future<void> shellBasics(_Rig rig) async {
    final s = await rig.opened(pod);
    await _sizeBecomes(s, '31 101');
    s.terminal.resize(90, 20);
    await _sizeBecomes(s, '20 90');
    s.writeInput('hostname\r');
    await _until(
      () => RegExp('^$pod\$', multiLine: true).hasMatch(_screen(s)),
      () => 'hostname',
    );
    s.writeInput('exit 7\r');
    final e = await rig.ended(s);
    expect((e.exitCode, e.reason, e.noShell), (7, null, false));
  }

  /// Service `web` → halaman nginx.
  Future<void> serviceForward(_Rig rig) async {
    final type = _type(rig.session, '', 'services');
    final f = await rig.forward(
      type,
      await _read(rig.session, type, 'shop', 'web'),
      80,
    );
    final page = latin1.decode(await _get(f.localPort, '/'));
    expect(page, contains('200 OK'));
    expect(page, contains('Welcome to nginx!'));
    expect(f.viaKubectl, isFalse);
    expect(f.lastError, isNull);
  }

  const bigFile =
      'mkdir /w; head -c 20971520 /dev/urandom > /w/besar; '
      'cksum < /w/besar > /w/jumlah; httpd -p 8080 -h /w; sleep 3000';

  Future<void> largeForward(_Rig rig) async {
    await createPod(run: bigFile);
    final f = await rig.forwardPod(pod, 8080);
    var sum = '';
    await _until(() async {
      final t = latin1.decode(await _get(f.localPort, '/jumlah'));
      sum = t.split('\r\n\r\n').last.trim();
      return t.contains('200 OK') && sum.isNotEmpty;
    }, () => 'httpd (${f.lastError})');
    final reply = await _get(f.localPort, '/besar');
    final head = latin1.decode(reply.take(1000).toList()).indexOf('\r\n\r\n');
    expect(reply.length - head - 4, 20971520);
    expect(await _cksum(reply.sublist(head + 4)), sum);
  }

  /// Terminal kubectl dengan rc yang menyetel KUBECONFIG lain.
  Future<void> realTerminal(
    String config,
    ClusterSession Function(Map<String, String> environment) session,
  ) async {
    if (ptySkip != null) return markTestSkipped(ptySkip!);
    final root = _Terminal.prepare();
    addTearDown(() => root.deleteSync(recursive: true));
    final absolute = File(config).absolute.path;
    final rig = await rigFor(session(_Terminal.environment(root, absolute)));
    final t = _Terminal(rig, root, absolute);
    addTearDown(t.close);
    await t.open();
    expect(rig.session.context.name, isNot('bukan-lab'));

    final name = await t.run('kubectl config current-context');
    expect(
      const LineSplitter().convert(name).map((l) => l.trim()),
      contains(rig.session.context.name),
    );
    final pods = await t.run('kubectl get pods');
    expect(pods, contains('sample'));
    expect(pods, contains('Running'));

    await t.run('export KUBECONFIG="${t.other}"', then: ShellState.changed);
    expect(t.item.guaranteed, isFalse);
    expect(t.item.title, startsWith('Tidak dijamin'));
    // Final, juga setelah prompt berikutnya. Yang diketik bukan kubectl.
    t.item.shell!.terminal.textInput('echo SELESAI-\$((1+1))\r');
    await _until(() => t.text.contains('SELESAI-2'), () => 'echo');
    expect(t.item.state, ShellState.changed);
  }

  group('log', skip: skip, () {
    test('pod yang menulis tiap 100 ms, diikuti 5 dtk: tanpa celah atau '
        'baris ganda', () async {
      await followWithoutGaps(await _connected(labSession()));
    });

    test('jeda lalu lanjut: tanpa celah atau baris ganda', () async {
      final s = await _connected(labSession());
      await createPod(run: ticking);
      final l = await logOf(s, _type(s, '', 'pods'), labProbeNamespace, pod);
      await _until(() => l.buffer.length > 5, () => 'log');
      l.pause();
      final paused = _numbers(l.buffer.view()).last;
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(_numbers(l.buffer.view()).last, lessThan(paused + 5));
      l.resume();
      await _until(
        () => _numbers(l.buffer.view()).last > paused + 30,
        () => 'menyusul',
      );
      final got = _numbers(l.buffer.view());
      expect(got, _range(1, got.last));
    });

    test('crasher: log instans sebelum restart', () async {
      // Tepat saat pod dimulai ulang, kubelet sudah membuang container lama
      // yang masih disebut statusnya, dan menjawab dengan teks galat.
      await awaitCalmLab({'crasher'});
      final s = await _connected(labSession());
      final pods = _type(s, '', 'pods');
      final list = await s.client!.getJson(
        pods.path(namespace: 'shop'),
        query: {'labelSelector': 'app=crasher'},
      );
      final name =
          ((list['items'] as List).single['metadata'] as Map)['name'] as String;
      final l = await logOf(
        s,
        pods,
        'shop',
        name,
        const LogOptions(previous: true),
      );
      await _until(
        () => !l.loading && l.buffer.length > 0,
        () => 'previous (${l.failure?.full}, ${l.sources.map((s) => s.reason)})',
      );
      expect(
        [for (final x in l.buffer.view()) if (!x.isMarker) x.text],
        ['gagal start: config tidak ditemukan'],
      );
    });

    test('log gabungan Deployment api: 3 pod, isinya sama dengan kubectl, '
        'terurut waktu', () async {
      final s = await _connected(labSession());
      final l = await logOf(
        s,
        _type(s, 'apps', 'deployments'),
        'shop',
        'api',
      );
      await _until(
        () =>
            !l.loading &&
            l.sources.length >= 3 &&
            l.sources.every((x) => x.lines > 0),
        () => 'tiga sumber (${l.sources.map((x) => x.state)})',
      );
      final lines = l.buffer.view();
      expect(lines.where((x) => x.isMarker), isEmpty);
      final times = [for (final x in lines) x.nanos!];
      expect(times, [...times]..sort());
      for (final x in l.sources) {
        final raw = await labKubectl([
          'logs', x.pod, '-c', x.container, '-n', 'shop', '--tail=1000', //
        ]);
        final mine = [
          for (final y in lines)
            if (identical(y.source, x)) y.text.trimRight(),
        ];
        final theirs = [
          for (final y in const LineSplitter().convert(raw)) y.trimRight(),
        ];
        expect(theirs.take(mine.length), mine, reason: x.pod);
      }
    });

    test('log deras lewat tab app: penyangga terbatas, saringan dan '
        'pencarian tepat', () async {
      const rounds = 24, each = 5000, total = rounds * each;
      await createPod(
        run:
            'sleep 2; r=0; while [ \$r -lt $rounds ]; do '
            'seq \$((r*$each+1)) \$((r*$each+$each)) | sed s/^/n-/; '
            'r=\$((r+1)); sleep 0.2; done; sleep 3000',
      );
      final s = await _connected(labSession());
      final type = _type(s, '', 'pods');
      final item = LogDockItem(
        s,
        type: type,
        object: await _read(s, type, labProbeNamespace, pod),
      )..show();
      addTearDown(item.dispose);
      var worst = Duration.zero;
      final tick = Stopwatch()..start();
      final watch = Timer.periodic(const Duration(milliseconds: 5), (_) {
        if (tick.elapsed > worst) worst = tick.elapsed;
        tick.reset();
      });
      addTearDown(watch.cancel);
      item.filter.text = '77';
      item
        ..openSearch()
        ..searchText.text = '777';
      int last() {
        final all = item.log.buffer;
        return all.length == 0 ? 0 : _numbers(item.lines).lastOrNull ?? 0;
      }

      // Nomor terakhir yang memuat "77".
      const end = 119977;
      await _until(() => last() == end, () => 'nomor $end (${last()})',
          seconds: 90);
      await _until(
        () =>
            !item.counts.value.scanning &&
            !(item.found.value?.scanning ?? true) &&
            item.counts.value.total == 5000,
        () => 'saringan selesai (${item.counts.value})',
      );
      watch.cancel();
      debugPrint('log deras: jeda terpanjang ${worst.inMilliseconds} ms');
      expect(item.lines.where((x) => x.isMarker), isEmpty);
      final kept = _range(total - 4999, total);
      expect(_numbers(item.lines), [
        for (final n in kept)
          if ('$n'.contains('77')) n,
      ]);
      expect(
        item.found.value!.count,
        kept.where((n) => '$n'.contains('777')).length,
      );
      expect(item.counts.value.dropped + 5000, total);
      item.filter.clear();
      await _until(() => !item.counts.value.scanning, () => 'tanpa saringan');
      expect(_numbers(item.lines), kept);
      expect(worst, lessThan(const Duration(seconds: 1)));
    });
  });

  group('shell', skip: skip, () {
    test('stty size, ganti ukuran, kode keluar', () async {
      await createPod(run: 'sleep 3000');
      await shellBasics(await rigFor(labSession()));
    });

    test('diam 90 dtk tetap hidup', () async {
      await createPod(run: 'sleep 3000');
      final rig = await rigFor(labSession());
      final s = await rig.opened(pod);
      await Future<void>.delayed(const Duration(seconds: 90));
      expect(s.ended.value, isNull);
      s.writeInput('echo MASIH-\$((40+2))\r');
      await _until(() => _screen(s).contains('MASIH-42'), () => 'jawaban');
      expect(s.connected.value, isTrue);
    });

    test('image tanpa shell (pause) → noShell', () async {
      await createPod(image: 'registry.k8s.io/pause:3.9');
      final rig = await rigFor(labSession());
      final e = await rig.ended(await rig.shell(pod));
      expect(e.noShell, isTrue, reason: e.reason);
    });

    test('vi, less, dan top: ukuran berganti di tengah jalan, layar kembali '
        'utuh', () async {
      await createPod(run: 'sleep 3000');
      final rig = await rigFor(labSession());
      final s = await rig.opened(pod);
      final t = s.terminal;

      Future<void> back(String mark) async {
        s.writeInput('echo $mark-\$((1+1))\r');
        await _until(
          () => _screen(s).contains('$mark-2'),
          () => 'prompt sesudah $mark: ${_screen(s)}',
        );
        expect(t.isUsingAltBuffer, isFalse);
        expect(s.ended.value, isNull);
      }

      Future<void> sizes() async {
        for (final (w, h) in [(60, 12), (140, 45), (101, 31)]) {
          t.resize(w, h);
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }

      s.writeInput('seq 1 300 > /tmp/f; less /tmp/f\r');
      await _until(
        () => RegExp(r'^2$', multiLine: true).hasMatch(_screen(s)),
        () => 'less: ${_screen(s)}',
      );
      await sizes();
      s.writeInput('G');
      await _until(
        () => RegExp(r'^300$', multiLine: true).hasMatch(_screen(s)),
        () => 'akhir berkas',
      );
      s.writeInput('q');
      await back('LESS');

      s.writeInput('vi /tmp/g\r');
      await _until(() => _screen(s).contains('~'), () => 'vi');
      await sizes();
      s.writeInput('ihalo dunia');
      await _until(() => _screen(s).contains('halo dunia'), () => 'teks');
      // Kursor kiri lewat pemetaan tombol terminal, bukan teks.
      t.keyInput(TerminalKey.arrowLeft);
      s.writeInput('X\x1b');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      s.writeInput(':wq\r');
      await back('VI');
      s.writeInput('clear; cat /tmp/g\r');
      await _until(() => _screen(s).contains('halo duniXa'), () => 'isi berkas');

      s.writeInput('top -d 1\r');
      await _until(() => _screen(s).contains('Load average'), () => 'top');
      await sizes();
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(_screen(s), contains('sleep 3000'));
      s.writeInput('q');
      await back('TOP');
      await _sizeBecomes(s, '31 101');
      s.writeInput('exit 0\r');
      expect((await rig.ended(s)).exitCode, 0);
    });
  });

  group('port-forward', skip: skip, () {
    test('Service web → halaman nginx', () async {
      await serviceForward(await rigFor(labSession()));
    });

    test('20 MB utuh', () async {
      await largeForward(await rigFor(labSession()));
    });

    test('port tertutup: dikatakan; pod diganti: berhenti, tidak pindah '
        'diam-diam', () async {
      const run = 'httpd -p 8080 -h /etc; sleep 3000';
      await createPod(run: run);
      final rig = await rigFor(labSession());
      final f = await rig.forwardPod(pod, 8080);
      await _until(
        () async =>
            latin1.decode(await _get(f.localPort, '/hostname')).contains(pod),
        () => 'httpd (${f.lastError})',
      );
      final bad = await rig.forwardPod(pod, 9999);
      expect(await _get(bad.localPort, '/'), isEmpty);
      await _until(() => bad.lastError != null, () => 'galat');
      expect(
        bad.lastError,
        contains('Tidak ada yang mendengarkan di port 9999'),
      );
      expect(bad.state, ForwardState.listening);

      await labKubectl([
        'delete', 'pod', pod, '-n', labProbeNamespace, '--grace-period=1', //
      ]);
      await createPod(run: run);
      expect(await _get(f.localPort, '/hostname'), isEmpty);
      await _until(() => f.state == ForwardState.stopped, () => 'berhenti');
      expect(f.stopReason, contains('diganti pod baru'));
    });
  });

  group('terminal kubectl', skip: skip, () {
    test('rc menyetel KUBECONFIG lain: kubectl tetap ke konteks app; '
        'export sesudahnya → tidak dijamin', () async {
      await realTerminal(
        labAdminConfig,
        (env) => labSession(
          File(labAdminConfig).absolute.path,
          labProbeNamespace,
          env,
        ),
      );
    });
  });

  group('lewat bastion', skip: bastionSkip, () {
    test('log diikuti tanpa celah', () async {
      await followWithoutGaps(await _connected(labBastionSession()));
    });

    test('shell: ukuran dan kode keluar', () async {
      await createPod(run: 'sleep 3000');
      await shellBasics(await rigFor(labBastionSession()));
    });

    test('Service web → halaman nginx', () async {
      await serviceForward(await rigFor(labBastionSession()));
    });

    test('20 MB utuh', () async {
      await largeForward(await rigFor(labBastionSession()));
    });

    test('terminal kubectl lewat terowongan app', () async {
      await realTerminal(
        labBastionConfig,
        (env) => labBastionSession(
          environment: env,
          namespace: labProbeNamespace,
        ),
      );
    });
  });

  // --- Tab yang utuh ----------------------------------------------------------

  group('tab cluster', skip: skip, () {
    late ClusterTab tab;

    Finder key(String k) => find.byKey(Key(k));
    final detail = key('kube.detail');

    Future<void> open(WidgetTester tester, String config, String ns) async {
      tab = ClusterTab(labSession(config, ns));
      await pumpWorkspace(
        tester,
        settle: false,
        width: 1440,
        height: 900,
        overrides: [
          externalOpenerProvider.overrideWithValue(
            (_) async => fail('peramban tidak boleh dibuka'),
          ),
        ],
        tabs: [InitialWorkspaceTab(tab)],
      );
      await pumpUntil(
        tester,
        () => tab.session.connected || tab.session.failure != null,
        reason: 'tersambung',
      );
      expect(tab.session.failure?.full, isNull);
    }

    Future<void> select(WidgetTester tester, String name) async {
      final row = find.descendant(
        of: key('kube.table'),
        matching: find.text(name),
      );
      await pumpUntil(
        tester,
        () => row.evaluate().isNotEmpty,
        reason: 'baris $name',
      );
      await tester.tap(row.first);
      await pumpUntil(
        tester,
        () => detail.evaluate().isNotEmpty,
        reason: 'panel detail',
      );
      await pumpReal(tester, 5);
    }

    Future<void> press(WidgetTester tester, String k) async {
      await tester.ensureVisible(key(k));
      await tester.pump();
      await tester.tap(key(k));
      await pumpReal(tester, 5);
    }

    Future<void> finish(WidgetTester tester) async {
      await unmountWorkspace(tester);
      await pumpUntil(
        tester,
        () => tab.session.disposed,
        reason: 'sesi ditutup',
      );
      await pumpReal(tester, 5);
      await tester.pump(const Duration(seconds: 20));
    }

    testWidgets('pod uji: log mengalir dan disaring, lalu shell menerima '
        'ketikan', (tester) async {
      await tester.runAsync(() => createPod(run: ticking));
      await open(tester, labAdminConfig, labProbeNamespace);
      await select(tester, pod);

      await press(tester, 'kube.detail.log');
      await pumpUntil(
        tester,
        () => tab.dock.active != null,
        reason: 'log terbuka',
      );
      final log = tab.dock.active! as LogDockItem;
      await pumpUntil(
        tester,
        () => log.lines.length > 20,
        reason: 'baris log',
      );
      await tester.enterText(key('kube.log.filter'), 'n-1');
      await pumpUntil(
        tester,
        () => log.lines.isNotEmpty && !log.counts.value.scanning,
        reason: 'disaring',
      );
      expect(log.lines.every((l) => l.text.startsWith('n-1')), isTrue);

      await press(tester, 'kube.detail.shell');
      await pumpUntil(
        tester,
        () =>
            tab.dock.active is ShellDockItem &&
            (tab.dock.active! as ShellDockItem).terminal.buffer
                .getText()
                .contains('#'),
        reason: 'shell',
      );
      await pumpReal(tester, 60);
      final shell = tab.dock.active! as ShellDockItem;
      shell.terminal.textInput('hostname; exit 3\r');
      await pumpUntil(
        tester,
        () => key('kube.shell.ended').evaluate().isNotEmpty,
        reason: 'shell berakhir',
      );
      expect(shell.session.ended.value!.exitCode, 3);
      expect(
        RegExp('^$pod', multiLine: true).hasMatch(
          shell.terminal.buffer.getText(),
        ),
        isTrue,
      );
      expect(tester.takeException(), isNull);
      await finish(tester);
    });

    testWidgets('Service web: dialog, baris di dock, halaman nginx, lalu '
        'dihentikan', (tester) async {
      await open(tester, labAdminConfig, 'shop');
      await tester.scrollUntilVisible(
        key('kube.nav./services'),
        100,
        scrollable: find
            .ancestor(
              of: key('kube.nav.overview'),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await press(tester, 'kube.nav./services');
      await select(tester, 'web');
      await press(tester, 'kube.detail.forward');
      await pumpUntil(
        tester,
        () => key('kube.forward.submit').evaluate().isNotEmpty,
        reason: 'dialog',
      );
      await press(tester, 'kube.forward.submit');
      await pumpUntil(
        tester,
        () => tab.forwards.forwards.isNotEmpty,
        reason: 'terbuka',
      );
      final f = tab.forwards.forwards.single;
      await pumpUntil(
        tester,
        () => key('kube.forward.row.${f.localPort}').evaluate().isNotEmpty,
        reason: 'baris port-forward',
      );
      List<int>? page;
      await tester.runAsync(() async {
        unawaited(_get(f.localPort, '/').then((v) => page = v));
      });
      await pumpUntil(tester, () => page != null, reason: 'halaman');
      expect(latin1.decode(page!), contains('Welcome to nginx!'));
      await press(tester, 'kube.forward.stop');
      await pumpUntil(
        tester,
        () => tab.forwards.forwards.isEmpty,
        reason: 'dihentikan',
      );
      expect(tester.takeException(), isNull);
      await finish(tester);
    });

    testWidgets('akun terbatas: shell dan port-forward nonaktif dengan '
        'alasannya', (tester) async {
      await open(tester, labLimitedConfig, labProbeNamespace);
      await select(tester, 'sample');
      KubeActionButton button(String k) => tester.widget<KubeActionButton>(
        find.descendant(
          of: key(k),
          matching: find.byType(KubeActionButton),
          matchRoot: true,
        ),
      );
      for (final (k, what) in [
        ('kube.detail.shell', 'exec'),
        ('kube.detail.forward', 'portforward'),
      ]) {
        await pumpUntil(
          tester,
          () => button(k).deniedReason != null,
          reason: 'alasan $what',
        );
        expect(
          button(k).deniedReason,
          'Butuh izin create atau get pods/$what di namespace team-a.',
        );
      }
      expect(button('kube.detail.log').deniedReason, isNull);
      // Ditekan tetap: diperiksa lagi, tidak ada yang terbuka.
      await press(tester, 'kube.detail.shell');
      await press(tester, 'kube.detail.forward');
      await pumpReal(tester, 20);
      expect(tab.dock.items, isEmpty);
      expect(key('kube.forward.dialog'), findsNothing);
      await finish(tester);
    });

    test('akun terbatas: server sendiri yang menolak exec dan port-forward',
        () async {
      final rig = await rigFor(labSession(labLimitedConfig));
      final s = rig.session;
      final o = await _read(s, kPodType, labProbeNamespace, 'sample');
      final shell = ExecSession(
        client: s.client!,
        access: rig.access,
        grant: await rig.grant(
          KubeAction.shell,
          execTarget(labProbeNamespace, 'sample', 'sample'),
        ),
        namespace: labProbeNamespace,
        pod: 'sample',
        container: 'sample',
        uid: (o['metadata'] as Map)['uid'] as String,
      );
      rig.shells.add(shell);
      shell
        ..start()
        ..terminal.resize(80, 24);
      final e = await rig.ended(shell);
      expect(e.reason, contains('pods/exec'));
      expect(e.exitCode, isNull);

      final f = await rig.forward(kPodType, o, 80);
      expect(await _get(f.localPort, '/'), isEmpty);
      await _until(() => f.lastError != null, () => 'galat');
      expect(f.lastError, contains('pods/portforward'));
    });
  });
}
