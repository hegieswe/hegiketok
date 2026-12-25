// Terminal kubectl untuk tes: konteks kubectl dan berkas pembungkus shell-nya
// asli, di folder sementara dengan HOME buatan; PTY-nya tiruan. Tidak ada
// shell, kubectl, atau ~/.kube yang disentuh.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_pty/flutter_pty.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/kube/kubectl_terminal.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/kubectl_context.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';

import 'fake_kube_api.dart';
import 'temp_dir.dart';

class FakePty implements Pty {
  FakePty(
    this.executable,
    this.arguments,
    this.environment,
    this.workingDirectory,
  );

  @override
  final String executable;
  @override
  final List<String> arguments;
  final Map<String, String> environment;
  final String? workingDirectory;

  final _out = StreamController<Uint8List>();
  final _exit = Completer<int>();
  final _written = <int>[];
  final signals = <ProcessSignal>[];

  /// Dipanggil tepat sebelum [write] mencatat masukannya.
  void Function(String data)? onWrite;
  void Function()? onDead;

  /// Shell yang mengabaikan SIGHUP.
  bool stubborn = false;

  String get input => utf8.decode(_written);
  bool get dead => _exit.isCompleted;

  void out(String s) => _out.add(utf8.encode(s));
  void outBytes(List<int> bytes) => _out.add(Uint8List.fromList(bytes));
  Future<void> closeOutput() => _out.close();

  void exit(int code) {
    if (dead) return;
    onDead?.call();
    _exit.complete(code);
  }

  // Laporan penjaga shell, seperti yang dicetak shell sungguhan.
  int _seq = 0;
  late final _nonce = RegExp(r'7717;hegiketok;([0-9a-f]{32});')
      .firstMatch(File('${environment['ZDOTDIR']}/.zshenv').readAsStringSync())!
      .group(1)!;
  void report(String what) =>
      out('\x1b]7717;hegiketok;$_nonce;$what;${++_seq}\x07');
  void prompt([String text = r'$ ']) {
    report('prompt');
    out(text);
  }

  @override
  Stream<Uint8List> get output => _out.stream;
  @override
  Future<int> get exitCode => _exit.future;
  @override
  int get pid => -1;
  @override
  void write(Uint8List data) {
    // Bukan `expect`: bisa dipanggil di tengah `tap`.
    if (dead) fail('menulis ke shell yang sudah berhenti');
    onWrite?.call(utf8.decode(data));
    _written.addAll(data);
  }

  @override
  void resize(int rows, int cols) {}
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    // Bukan `expect`: bisa dipanggil timer di tengah `pump`.
    if (dead) fail('sinyal ke pid yang sudah berhenti');
    signals.add(signal);
    if (signal == ProcessSignal.sigkill ||
        (signal == ProcessSignal.sighup && !stubborn)) {
      exit(-1);
    }
    return true;
  }

  @override
  void ackRead() {}
}

/// Komputer pengguna tiruan: HOME, kubeconfig, dan folder sementara.
class KubectlLab {
  KubectlLab() : root = Directory.systemTemp.createTempSync('hegi-kterm') {
    for (final d in ['home', 'tmp', 'state', 'bin']) {
      Directory('${root.path}/$d').createSync();
    }
    installKubectl();
  }

  final Directory root;
  String get home => '${root.path}/home';
  Directory get work => Directory('${root.path}/tmp');
  File get kubectl => File('${root.path}/bin/kubectl');

  /// Bila pernah dijalankan, meninggalkan berkas ini.
  File get kubectlRan => File('${root.path}/DIJALANKAN');

  Map<String, String> get env => {
    'HOME': home,
    'PATH': '${root.path}/bin',
    'KUBECONFIG': '${root.path}/config',
  };

  final ptys = <FakePty>[];
  final contexts = <KubectlContext>[];

  /// Menahan atau menggagalkan satu langkah.
  Future<void> Function()? beforeContext;
  Future<void> Function()? afterContext;
  Future<void> Function()? beforeShell;
  Future<void> Function()? afterShell;
  void Function()? beforePty;

  void installKubectl() {
    kubectl.writeAsStringSync('#!/bin/sh\ntouch "${kubectlRan.path}"\n');
    Process.runSync('/bin/chmod', ['755', kubectl.path]);
  }

  late final host = KubectlHost(
    createContext: (session, {namespace, required grant}) async {
      await beforeContext?.call();
      final c = await KubectlContext.create(
        session,
        namespace: namespace,
        grant: grant,
        tempBase: work,
        stateDir: Directory('${root.path}/state'),
      );
      contexts.add(c);
      await afterContext?.call();
      return c;
    },
    openShell: (context) async {
      await beforeShell?.call();
      final l = await context.openShell(
        shell: '/bin/zsh',
        home: home,
        environment: {'PATH': env['PATH']!, 'TERM': 'xterm-256color'},
        base: work,
      );
      await afterShell?.call();
      return l;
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
          beforePty?.call();
          final p = FakePty(exe, arguments, environment!, workingDirectory);
          ptys.add(p);
          return p;
        },
  );

  void writeConfig(Map<String, Uri> clusters, {String? namespace}) =>
      File('${root.path}/config').writeAsStringSync('''
apiVersion: v1
kind: Config
contexts:
${clusters.keys.map((n) => '- name: $n\n  context: {cluster: $n, user: u${namespace == null ? '' : ', namespace: $namespace'}}').join('\n')}
clusters:
${clusters.entries.map((e) => '- name: ${e.key}\n  cluster: {server: "${e.value}"}').join('\n')}
users:
- name: u
  user: {token: RAHASIA-token}
''');

  Future<KubeContext> context(String name) async => (await loadKubeconfigs(
    home: home,
    kubeconfigEnv: env['KUBECONFIG'],
  )).contexts.firstWhere((c) => c.name == name);

  Future<ClusterSession> session(String name) async {
    final c = await context(name);
    return ClusterSession(
      c,
      ClusterSettings(contextKey: c.key),
      openSsh: (_, _) => throw StateError('tidak ada SSH di tes'),
      environment: () async => env,
      dialer: (_, _) => directDialer(),
    );
  }

  Future<ClusterSession> sessionFor(
    FakeKubeApi api, {
    String name = 'lab',
    String? namespace,
  }) {
    writeConfig({name: api.url}, namespace: namespace);
    return session(name);
  }

  /// Berkas sementara yang belum dihapus.
  List<String> get leftovers => [
    for (final e in work.listSync()) e.path.split('/').last,
  ];

  /// Foldernya dihapus juga bila ada yang tertinggal.
  void dispose() {
    var passed = false;
    try {
      expect(leftovers, isEmpty, reason: 'berkas sementara tertinggal');
      expect(ptys.where((p) => !p.dead), isEmpty, reason: 'shell tertinggal');
      expect(kubectlRan.existsSync(), isFalse, reason: 'kubectl dijalankan');
      passed = true;
    } finally {
      delete(quiet: !passed);
    }
  }

  /// Hanya menghapus foldernya, untuk tes yang gagal sebelum [dispose].
  void delete({bool quiet = false}) => deleteTemp(root, quiet: quiet);
}
