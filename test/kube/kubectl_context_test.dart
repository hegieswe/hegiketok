// Berkas konteks tanpa kredensial, urutan KUBECONFIG, dan terowongan ke API
// server. kubectl hanya dipakai untuk `config` (tanpa server), selalu dengan
// KUBECONFIG eksplisit dan HOME sementara.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/kubectl_context.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/kube/shell_launch.dart';
import 'package:nexus_term/src/ssh/ssh_connector.dart';

import '../support/fake_kube_api.dart';
import '../support/silent_ssh.dart';
import '../support/temp_dir.dart';

/// kubectl sungguhan, hanya bila diminta: `HEGI_REAL_KUBECTL` berisi path lengkapnya.
/// Suite biasa tidak pernah menjalankannya. Pemakainya di sini selalu memberi
/// KUBECONFIG dan HOME sementara.
final _kubectl = Platform.environment['HEGI_REAL_KUBECTL'];
const _noKubectl = 'butuh HEGI_REAL_KUBECTL';

/// kubectl palsu untuk diketik di shell: hanya mengubah atau mencetak
/// current-context di berkas pertama KUBECONFIG.
const _fakeKubectl = r'''
#!/bin/sh
f="${KUBECONFIG%%:*}"
case "$1 $2" in
  'config use-context')
    sed "s/^current-context: .*/current-context: $3/" "$f" > "$f.x" && cat "$f.x" > "$f"; /bin/rm -f "$f.x" ;;
  'config set-context')
    sed "s/^    namespace: .*/    namespace: ${4#--namespace=}/" "$f" > "$f.x" && cat "$f.x" > "$f"; /bin/rm -f "$f.x" ;;
  'config view') sed -n 's/^current-context: //p; s/^    namespace: //p' "$f" | tr '\n' ' '; echo ;;
  'config current-context') sed -n 's/^current-context: //p' "$f" ;;
  *) exit 1 ;;
esac
''';

const _secrets = {
  'token': 'RAHASIA-token',
  'sandi': 'RAHASIA-sandi',
  'kunci': 'UkFIQVNJQS1rdW5jaQ==',
  'cert': 'UkFIQVNJQS1jZXJ0',
  'exec': 'RAHASIA-exec',
};

/// Server yang menggemakan apa pun, di tempat API server.
class _Echo {
  _Echo(this.server, this.name) {
    server.listen((s) {
      open.add(s);
      s.done.ignore();
      s.listen(
        (d) => s.add(utf8.encode('$name:') + d),
        onDone: s.destroy,
        onError: (_) => s.destroy(),
      );
    });
  }
  final ServerSocket server;
  final String name;
  final open = <Socket>[];
  static Future<_Echo> start(String name) async =>
      _Echo(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0), name);
  Future<void> close() async {
    for (final s in open) {
      s.destroy();
    }
    await server.close();
  }
}

Future<void> _until(bool Function() cond, String why) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > const Duration(seconds: 10)) fail('Waktu habis: $why');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Kirim "hai" ke [port]; balasannya, atau null bila ditolak.
Future<String?> _ask(int port) async {
  Socket? s;
  try {
    s = await Socket.connect(InternetAddress.loopbackIPv4, port);
    s.done.ignore();
    s.add(utf8.encode('hai'));
    return utf8.decode(await s.first.timeout(const Duration(seconds: 5)));
  } on SocketException {
    return null;
  } on StateError {
    return null; // ditutup tanpa balasan
  } finally {
    s?.destroy();
  }
}

void main() {
  late Directory tmp;
  late Directory work;
  late Directory state;
  late FakeKubeApi api;
  late _Echo echo;
  final sessions = <ClusterSession>[];
  final made = <KubectlContext>[];
  final ssh = <SilentSocket>[];
  final dialed = <String>[];
  late Map<String, String> env;
  var level = ProtectionLevel.careful;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('hegi-kubectl-test');
    work = Directory('${tmp.path}/tmp')..createSync();
    state = Directory('${tmp.path}/Application Support')..createSync();
    api = await FakeKubeApi.start();
    echo = await _Echo.start('satu');
    env = {'HOME': '${tmp.path}/home', 'PATH': '/usr/bin:/bin'};
    Directory('${tmp.path}/home').createSync();
    level = ProtectionLevel.careful;
    dialed.clear();
  });
  tearDown(
    () => thenDelete(tmp, () async {
      for (final c in made) {
        await c.dispose();
      }
      made.clear();
      for (final s in sessions) {
        if (!s.disposed) s.dispose();
      }
      sessions.clear();
      ssh.clear();
      expect(work.listSync(), isEmpty, reason: 'berkas sementara tertinggal');
      await echo.close();
      await api.close();
    }),
  );

  File file(String name, String text) => File('${tmp.path}/$name')
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  String config({
    String context = 'c',
    String cluster = 'cl',
    String user = 'u',
    String? server,
    String userBody = '{token: RAHASIA-token}',
    String extra = '',
  }) =>
      '''
apiVersion: v1
kind: Config
current-context: lain
contexts:
- name: ${jsonEncode(context)}
  context: {cluster: $cluster, user: $user}
clusters:
- name: $cluster
  cluster: {server: "${server ?? api.url}"$extra}
users:
- name: $user
  user: $userBody
''';

  Future<KubeContext> load(String name, {String? path}) async {
    final l = await loadKubeconfigs(
      home: env['HOME']!,
      kubeconfigEnv: env['KUBECONFIG'],
      extraFiles: [?path],
    );
    return l.contexts.firstWhere(
      (c) => c.name == name && (path == null || c.sourcePath == path),
    );
  }

  ClusterSession session(
    KubeContext c, {
    ClusterSettings Function()? settings,
    Future<KubeContext?> Function(KubeContext)? refresh,
    Future<Map<String, String>> Function()? environment,
    KubeUser? credentials,
  }) {
    final s = ClusterSession(
      c,
      credentials: credentials == null
          ? null
          : KubeCredentialProvider(credentials, env: () async => env),
      settings?.call() ?? ClusterSettings(contextKey: c.key),
      currentSettings: settings == null ? null : (_) => settings(),
      refreshContext: refresh,
      environment: environment ?? () async => env,
      openSsh: (_, _) async {
        final sock = SilentSocket();
        ssh.add(sock);
        final client = SSHClient(sock, username: 'tes');
        return SshConnection(client, [client]);
      },
      pingTunnel: (_) async {},
      reconnectDelays: const [Duration(milliseconds: 20)],
      tunnelDialer: (_) async => (host, port) {
        dialed.add('$host:$port');
        return Socket.connect(
          InternetAddress.loopbackIPv4,
          toEcho ? echo.server.port : api.url.port,
        );
      },
    );
    sessions.add(s);
    return s;
  }

  KubeAccess access(ClusterSession s) => KubeAccess(
    level: () => level,
    globalReadOnly: () => false,
    routeIdentity: () => s.routeIdentity,
  );

  Future<AccessGrant> grant(
    ClusterSession s, [
    KubeAction a = KubeAction.kubectlTerminal,
    String? target,
  ]) async => (await access(s).request(
    a,
    target: target ?? s.context.name,
    confirm: (_) async => const Clicked(),
  ))!;

  Future<KubectlContext> create(
    ClusterSession s, {
    String? namespace,
    AccessGrant? g,
  }) async {
    final c = await KubectlContext.create(
      s,
      namespace: namespace,
      grant: g ?? await grant(s),
      tempBase: work,
      stateDir: state,
    );
    made.add(c);
    return c;
  }

  Matcher refused(String text) => throwsA(
    isA<KubectlRefused>().having((e) => e.reason, 'reason', contains(text)),
  );

  Future<Map<String, dynamic>> view(
    String kubeconfig, [
    List<String> args = const ['config', 'view', '--raw', '--minify'],
  ]) async {
    final r = await Process.run(
      _kubectl!,
      [...args, '-o', 'json'],
      environment: kubectlEnvironment(env, kubeconfig),
      includeParentEnvironment: false,
    );
    expect(r.exitCode, 0, reason: '${r.stderr}');
    return jsonDecode(r.stdout as String) as Map<String, dynamic>;
  }

  group('buildOverlay', () {
    final ctx = KubeContext(
      sourcePath: '/x',
      name: 'a: "b" \'c\' \$d #é😀',
      namespace: 'ns-konteks',
      cluster: KubeCluster(
        name: 'cl',
        server: Uri.parse('https://api.internal:6443/k8s/clusters/c-1'),
        caData: 'Q0E=',
      ),
      user: KubeUser(
        name: 'u',
        token: _secrets['token'],
        tokenFile: '/rahasia/token',
        password: _secrets['sandi'],
        username: 'RAHASIA-nama',
        clientKeyData: _secrets['kunci'],
        clientCertData: _secrets['cert'],
        exec: KubeExecConfig(command: _secrets['exec']!),
      ),
    );

    test('tanpa kredensial, langsung dan lewat bastion', () {
      for (final tunnel in [null, Uri.parse('https://127.0.0.1:5000')]) {
        final y = buildOverlay(ctx, tunnel: tunnel);
        for (final s in _secrets.values) {
          expect(y, isNot(contains(s)));
        }
        expect(y, isNot(contains('RAHASIA')));
        expect(y.toLowerCase(), isNot(contains('rahasia')));
        expect(y, isNot(contains('users:')));
      }
      expect(buildOverlay(ctx), isNot(contains('clusters:')));
    });

    test('dibaca kembali: nama, namespace, TLS', () {
      final y = buildOverlay(
        ctx,
        namespace: 'pilih',
        tunnel: Uri.parse('https://127.0.0.1:5000/k8s/clusters/c-1'),
      );
      final l = parseKubeconfig(
        '$y\nusers:\n- name: u\n  user: {}\n',
        sourcePath: '/x',
      );
      expect(l.problems, isEmpty);
      final c = l.contexts.single;
      expect(l.currentContext, ctx.name);
      expect((c.name, c.namespace), (ctx.name, 'pilih'));
      expect(c.cluster.name, 'hegiketok-tunnel');
      expect(
        '${c.cluster.server}',
        'https://127.0.0.1:5000/k8s/clusters/c-1',
      );
      expect(c.cluster.tlsServerName, 'api.internal');
      expect(c.cluster.caData, 'Q0E=');
      expect(y, isNot(contains('insecure')), reason: 'tidak pernah ditambah');
    });

    test('tls-server-name, berkas CA, dan skip-verify dari pengguna', () {
      KubeCluster cl({bool skip = false, String? ca, String? name}) =>
          KubeCluster(
            name: 'cl',
            server: Uri.parse('https://10.0.0.5'),
            caFile: ca,
            tlsServerName: name,
            insecureSkipTlsVerify: skip,
          );
      String of(KubeCluster c) => buildOverlay(
        KubeContext(sourcePath: '/x', name: 'c', cluster: c, user: ctx.user),
        tunnel: Uri.parse('https://127.0.0.1:1'),
      );
      expect(of(cl(ca: '/a b/ca.crt')), contains('"/a b/ca.crt"'));
      expect(of(cl()), contains('tls-server-name: "10.0.0.5"'));
      expect(of(cl(name: 'asli')), contains('tls-server-name: "asli"'));
      expect(of(cl(skip: true)), contains('insecure-skip-tls-verify: true'));
      expect(of(cl()), contains('namespace: "default"'));
    });
  });

  group('create', () {
    test('urutan KUBECONFIG, mode berkas, dan pembersihan', () async {
      final a = file('a b/\$x "q\'.yaml', config(context: 'aneh: "x" \$(id)'));
      final b = file('b.yaml', config(context: 'lain'));
      env['KUBECONFIG'] = '${b.path}:${a.path}';
      final s = session(await load('aneh: "x" \$(id)'));
      await s.connect();
      final c = await create(s, namespace: 'ns-1');
      final parts = c.kubeconfigEnv.split(':');
      expect(parts, hasLength(4));
      expect(parts.sublist(2), [a.path, b.path]);
      expect(parts[0], startsWith(work.path));
      expect(parts[1], startsWith(state.path));
      expect(FileStat.statSync(parts[0]).mode & 0x1ff, 0x180);
      expect(FileStat.statSync(File(parts[0]).parent.path).mode & 0x1ff, 0x1c0);
      final text = File(parts[0]).readAsStringSync();
      expect(text, isNot(contains('RAHASIA')));
      if (_kubectl != null) {
        final v = await view(c.kubeconfigEnv);
        expect(v['current-context'], 'aneh: "x" \$(id)');
        final cx = ((v['contexts'] as List).single as Map)['context'] as Map;
        expect(cx, {'cluster': 'cl', 'user': 'u', 'namespace': 'ns-1'});
      }
      await c.dispose();
      await c.dispose();
      expect(File(parts[0]).existsSync(), isFalse);
      expect(a.readAsStringSync(), config(context: 'aneh: "x" \$(id)'));
    });

    test('nama yang sama di beberapa berkas: app dan kubectl sepakat',
        skip: _kubectl == null ? _noKubectl : null, () async {
      // Tiga berkas, semua memakai nama konteks, cluster, dan pengguna yang
      // sama; `c` tidak punya cluster, jadi diambil dari berkas lain.
      final a = file(
        'a.yaml',
        config(userBody: '{token: tok-a}', extra: ', tls-server-name: di-a'),
      );
      final b = file(
        'b.yaml',
        config(
          userBody: '{username: ub, password: pb}',
          extra: ', tls-server-name: di-b, insecure-skip-tls-verify: true',
        ),
      );
      final c = file('c.yaml', '''
contexts:
- name: c
  context: {cluster: cl, user: u, namespace: dari-c}
users:
- name: u
  user: {token: tok-c}
''');
      env['KUBECONFIG'] = [a, b, c].map((f) => f.path).join(':');
      final all = await loadKubeconfigs(
        home: env['HOME']!,
        kubeconfigEnv: env['KUBECONFIG'],
      );
      expect(all.contexts, hasLength(3));
      for (final ctx in all.contexts) {
        final s = session(ctx);
        await s.connect();
        final k = await create(s);
        final v = await view(k.kubeconfigEnv);
        final cl = ((v['clusters'] as List).single as Map)['cluster'] as Map;
        final us = ((v['users'] as List).single as Map)['user'] as Map;
        final cx = ((v['contexts'] as List).single as Map)['context'] as Map;
        final why = ctx.sourcePath;
        expect(cl['server'], '${ctx.cluster.server}', reason: why);
        expect(cl['tls-server-name'], ctx.cluster.tlsServerName, reason: why);
        expect(
          cl['insecure-skip-tls-verify'] ?? false,
          ctx.cluster.insecureSkipTlsVerify,
          reason: why,
        );
        expect(us['token'], ctx.user.token, reason: why);
        expect(us['username'], ctx.user.username, reason: why);
        expect(cx['namespace'], ctx.namespace ?? 'default', reason: why);
      }
    });

    test('path relatif di berkas asli tetap terhadap berkas itu',
        skip: _kubectl == null ? _noKubectl : null, () async {
      final f = file(
        'sub/a.yaml',
        config(
          userBody: '{exec: {command: ./bin/login, '
              'apiVersion: client.authentication.k8s.io/v1, '
              'interactiveMode: Never}}',
          extra: ', certificate-authority: ca.crt',
        ).replaceFirst('${api.url}', 'https://127.0.0.1:1'),
      );
      env['KUBECONFIG'] = f.path;
      final ctx = await load('c');
      File('${tmp.path}/sub/ca.crt').writeAsStringSync('CA-BENAR');
      file('ca.crt', 'CA-SALAH'); // di samping berkas konteks
      final overlay = file('ov.yaml', buildOverlay(ctx));
      final v = await view('${overlay.path}:${f.path}', [
        'config', 'view', '--raw', '--minify', '--flatten', //
      ]);
      final cl = ((v['clusters'] as List).single as Map)['cluster'] as Map;
      expect(
        utf8.decode(base64.decode(cl['certificate-authority-data'] as String)),
        'CA-BENAR',
      );
      expect(ctx.cluster.caFile, '${tmp.path}/sub/ca.crt');
      expect(ctx.user.exec!.command, '${tmp.path}/sub/bin/login');
    });

    test('berkas tambahan: hanya berkas itu, bukan KUBECONFIG', () async {
      final a = file('a.yaml', config(context: 'lain'));
      final x = file('x.yaml', config());
      env['KUBECONFIG'] = a.path;
      final s = session(await load('c', path: x.path));
      await s.connect();
      final c = await create(s);
      expect(c.kubeconfigEnv.split(':').sublist(2), [x.path]);
    });

    test('tanda titik dua di path ditolak', () async {
      final x = file('a:b.yaml', config());
      env['KUBECONFIG'] = file('a.yaml', config(context: 'lain')).path;
      final s = session(await load('c', path: x.path));
      await s.connect();
      await expectLater(create(s), refused('titik dua'));
    });

    test('kubeconfig sudah berubah sejak tersambung: ditolak', () async {
      final a = file('a.yaml', config());
      env['KUBECONFIG'] = a.path;
      final s = session(await load('c'));
      await s.connect();
      for (final changed in [
        config(server: 'https://lain.test'),
        config(userBody: '{token: token-baru}'),
        config(context: 'ganti-nama'),
      ]) {
        a.writeAsStringSync(changed);
        await expectLater(
          create(s),
          throwsA(
            isA<KubectlRefused>().having(
              (e) => e.reason,
              'reason',
              allOf(contains('Sambungkan ulang'), isNot(contains('token-baru'))),
            ),
          ),
        );
      }
    });

    test('identitas yang bisa berbeda di kubectl: ditolak', () async {
      final a = file('a.yaml', '');
      env['KUBECONFIG'] = a.path;
      for (final body in [
        '{token: RAHASIA, as: admin}',
        '{token: RAHASIA, as-groups: [a]}',
        '{token: RAHASIA, username: a, password: RAHASIA}',
        '{auth-provider: {name: x}, client-certificate-data: ${_secrets['cert']}, '
            'client-key-data: ${_secrets['kunci']}}',
      ]) {
        a.writeAsStringSync(config(userBody: body));
        // Kredensial palsu: yang diuji hanya pemeriksaan create().
        final s = session(await load('c'), credentials: const KubeUser(name: 'u', token: 't'));
        await s.connect();
        expect(s.connected, isTrue, reason: '$body ${s.failure}');
        await expectLater(
          create(s),
          throwsA(
            isA<KubectlRefused>().having(
              (e) => e.reason,
              'reason',
              allOf(isNot(contains('RAHASIA')), contains('"u"')),
            ),
          ),
          reason: body,
        );
      }
    });

    test('izin: aksinya sendiri, sekali pakai, dan target terminal', () async {
      env['KUBECONFIG'] = file('a.yaml', config()).path;
      final s = session(await load('c'));
      await s.connect();
      for (final (a, t) in [
        (KubeAction.kubectlTerminal, 'c'),
        (KubeAction.shell, 'ns/pod'),
        (KubeAction.portForward, 'ns/pod'),
      ]) {
        final g = await grant(s, a, t);
        await create(s, g: g);
        expect(() => g.consume(a), throwsA(isA<AccessDenied>()));
        await expectLater(create(s, g: g), throwsA(isA<AccessDenied>()));
      }
      await expectLater(
        create(s, g: await grant(s, KubeAction.viewLogs)),
        throwsA(isA<AccessDenied>()),
      );
      await expectLater(
        create(s, g: await grant(s, KubeAction.kubectlTerminal, 'lain')),
        throwsA(isA<AccessDenied>()),
      );
      // Port-forward boleh di cluster hanya-baca, terminal tidak.
      final g = await grant(s);
      final pf = await grant(s, KubeAction.portForward);
      level = ProtectionLevel.readOnly;
      await expectLater(create(s, g: g), throwsA(isA<AccessDenied>()));
      await create(s, g: pf);
    });

    test('belum tersambung, ditutup, atau dicabut di tengah jalan', () async {
      env['KUBECONFIG'] = file('a.yaml', config()).path;
      final ctx = await load('c');
      await expectLater(create(session(ctx)), refused('belum tersambung'));

      for (final interrupt in ['dispose', 'level']) {
        final gate = Completer<void>();
        var asked = false;
        final s = session(
          ctx,
          environment: () async {
            if (asked) await gate.future;
            return env;
          },
        );
        await s.connect();
        asked = true;
        final g = await grant(s);
        final pending = create(s, g: g);
        final check = expectLater(
          pending,
          throwsA(anyOf(isA<KubectlRefused>(), isA<AccessDenied>())),
        );
        if (interrupt == 'dispose') {
          s.dispose();
        } else {
          level = ProtectionLevel.readOnly;
        }
        gate.complete();
        await check;
        level = ProtectionLevel.careful;
      }
    });

    test('folder sementara yang tidak bisa ditulis: tidak ada sisa', () async {
      env['KUBECONFIG'] = file('a.yaml', config()).path;
      final s = session(await load('c'));
      await s.connect();
      await expectLater(
        KubectlContext.create(
          s,
          grant: await grant(s),
          tempBase: Directory('${tmp.path}/tidak-ada'),
          stateDir: state,
        ),
        refused('Berkas konteks'),
      );
    });
  });

  group('kubectl config', skip: _kubectl == null ? _noKubectl : null, () {
    late File a;
    late KubectlContext c;
    setUp(() async {
      a = file(
        'a.yaml',
        '${config()}- name: lain\n  user: {token: x}\n'
            .replaceFirst('clusters:', '- name: lain\n  context: {cluster: cl, user: lain}\nclusters:'),
      );
      env['KUBECONFIG'] = a.path;
      final s = session(await load('c'));
      await s.connect();
      c = await create(s);
    });

    Future<ProcessResult> run(List<String> args) => Process.run(
      _kubectl!,
      args,
      environment: kubectlEnvironment(env, c.kubeconfigEnv),
      includeParentEnvironment: false,
    );

    test('use-context menulis ke berkas app, bukan milik pengguna', () async {
      final before = a.readAsStringSync();
      for (final args in [
        ['set-context', '--current', '--namespace=z'],
        ['set-credentials', 'baru', '--token=x'],
        ['set-cluster', 'baru', '--server=https://x.test'],
        ['use-context', 'lain'],
      ]) {
        final r = await run(['config', ...args]);
        expect(r.exitCode, 0, reason: '${r.stderr}');
        expect(a.readAsStringSync(), before, reason: '$args');
      }
      expect((await run(['config', 'current-context'])).stdout, 'lain\n');
    });

    test('mengubah entri milik pengguna menulis ke berkasnya (batas)', () async {
      final before = a.readAsStringSync();
      await run(['config', 'set-credentials', 'u', '--token=x']);
      expect(a.readAsStringSync(), isNot(before));
    });

    test('berkas konteks hilang: kubectl gagal, tidak pindah cluster', () async {
      final before = a.readAsStringSync();
      await c.dispose();
      final r = await run(['get', 'ns', '--request-timeout=1s']);
      expect(r.exitCode, isNot(0));
      expect('${r.stderr}', contains('hegiketok-terminal-sudah-ditutup'));
      final w = await run(['config', 'use-context', 'lain']);
      expect(w.exitCode, isNot(0));
      expect(a.readAsStringSync(), before);
      // kubectl membuat ulang foldernya (kosong) untuk kunci berkasnya.
      for (final d in work.listSync()) {
        d.deleteSync(); // melempar bila tidak kosong
      }
    });
  });

  group('verify dan openShell', () {
    late File a;
    late ClusterSession s;
    late KubectlContext c;
    const extra = '''
- name: prod
  user: {token: tok-prod}
''';
    String both({String token = 'RAHASIA-token', String more = extra}) =>
        config(userBody: '{token: $token}').replaceFirst(
          'clusters:',
          '- name: prod\n  context: {cluster: cl, user: prod}\nclusters:',
        ) +
        more;

    setUp(() async {
      a = file('a.yaml', both());
      env['KUBECONFIG'] = a.path;
      s = session(await load('c'), refresh: (_) => load('c'));
      await s.connect();
      c = await create(s);
    });

    test('entri lain berubah: tetap berlaku; login berubah: gugur', () async {
      a.writeAsStringSync(
        both(more: '$extra- name: baru\n  user: {token: lain}\n'),
      );
      await c.verify();
      expect(c.expired.value, isNull);

      // App sudah mengikuti berkasnya: tetap sama.
      a.writeAsStringSync(both(token: 'tok-2'));
      await s.reconnect();
      expect(s.connected, isTrue);
      await c.verify();
      expect(c.expired.value, isNull);

      a.writeAsStringSync(both(token: 'tok-RAHASIA-3'));
      await c.verify();
      expect(c.expired.value, contains('sudah berubah'));
      expect(c.expired.value, isNot(contains('tok-')));
    });

    test('sertifikat berbeda dari sematan: gugur, konteks baru ditolak, '
        'sampai tersambung lagi', () async {
      final shell = await c.openShell(
        shell: '/bin/zsh',
        home: env['HOME']!,
        base: work,
      );
      addTearDown(shell.dispose);
      s.client!.onOutcome!(
        KubeFailure(
          KubeFailureKind.tls,
          'ditolak',
          certificate: certificateChanged(
            host: '127.0.0.1',
            subject: '/CN=kube-apiserver',
            start: DateTime.utc(2026),
            end: DateTime.utc(2030),
            fingerprint: 'BB',
            pinned: 'AA',
          ),
        ),
      );
      expect(s.certificateChanged?.pinned, 'AA');
      expect(c.expired.value, contains('sematan'));
      expect(c.expired.value, contains('kubectl'));
      expect(shell.state.value, ShellState.changed);
      await expectLater(create(s), refused('sematan'));
      // Sambungan app yang berhasil lagi (sertifikat tersemat, atau sematan
      // dihapus pengguna) membuka kubectl lagi; yang lama tetap gugur.
      await s.reconnect();
      expect(s.certificateChanged, isNull);
      expect((await create(s)).expired.value, isNull);
      expect(c.expired.value, contains('sematan'));
    });

    test('berkas konteksnya hilang: gugur', () async {
      a.deleteSync();
      await c.verify();
      expect(c.expired.value, isNotNull);
    });

    for (final sh in ['/bin/zsh', '/bin/bash']) {
      Future<(String, ShellLaunch)> run(String rc, List<String> lines) async {
        // /etc/zprofile dan /etc/profile menambahkan folder kubectl yang
        // asli. rc ini dibaca sesudahnya; shell-nya keluar bila `kubectl`
        // bukan yang palsu, sebelum apa pun menyebutnya.
        final fake = file('palsu/kubectl', _fakeKubectl);
        Process.runSync('/bin/chmod', ['755', fake.path]);
        final prove =
            '[ "\$(command -v kubectl)" = "${fake.path}" ] || exit 97; '
            'echo PALSU-"OK"';
        for (final f in ['.zshrc', '.bashrc']) {
          file(
            'home/$f',
            'export PATH="${fake.parent.path}:/usr/bin:/bin"\n$prove\n$rc\n',
          );
        }
        final l = await c.openShell(
          shell: sh,
          home: env['HOME']!,
          environment: {...env, 'TERM': 'xterm-256color'},
          base: work,
        );
        addTearDown(l.dispose);
        final p = await Process.start(
          l.executable,
          l.args,
          environment: l.env,
          includeParentEnvironment: false,
          workingDirectory: tmp.path,
          mode: ProcessStartMode.detachedWithStdio,
        );
        p.stdin.done.ignore();
        final out = StringBuffer();
        var at = 0;
        final done = Future.wait([
          for (final st in [p.stdout, p.stderr])
            st.transform(utf8.decoder).forEach((t) {
              out.write(t);
              for (final m in RegExp('\x1b\\](7717);([^\x07]*)\x07')
                  .allMatches('$out', at)) {
                at = m.end;
                l.onOsc(m[1]!, m[2]!.split(';'));
              }
            }),
        ]);
        p.stdin.write('${[prove, ...lines, 'exit'].join('\n')}\n');
        unawaited(p.stdin.close().then((_) {}, onError: (_) {}));
        await done.timeout(const Duration(seconds: 30));
        expect('PALSU-OK'.allMatches('$out').length, 2, reason: '$out');
        return ('$out', l);
      }

      test('C1 di $sh: rc menjalankan kubectl config', () async {
        for (final bad in [
          'kubectl config use-context prod',
          'kubectl config set-context --current --namespace=jahat',
        ]) {
          final (out, l) = await run('$bad >/dev/null', [
            'kubectl config view | sed "s/^/CTX /"',
          ]);
          expect(out, contains('CTX "c" "default"'), reason: bad);
          expect(out, contains('rc Anda mengubah konteks'));
          expect(l.state.value, ShellState.running, reason: 'setelah exit');
          await l.dispose();
        }
      });

      test('terminal kedua tidak mewarisi perubahan yang pertama ($sh)',
          () async {
        final (_, l) = await run('', ['kubectl config use-context prod', 'true']);
        expect(l.state.value, ShellState.changed);
        final first = File(l.env['KUBECONFIG']!.split(':').first);
        final (out, m) = await run('', [
          'kubectl config current-context | sed "s/^/CTX /"',
        ]);
        expect(out, contains('CTX "c"'));
        expect(out, isNot(contains('mengubah konteks')));
        // Yang pertama sengaja pindah: tidak dikembalikan diam-diam.
        expect(first.readAsStringSync(), contains('current-context: prod'));
        await l.dispose();
        await m.dispose();
      });

      test('kubeconfig berubah selagi terminal terbuka ($sh)', () async {
        final (_, l) = await run('', [
          "sed -i.bak 's/RAHASIA-token/tok-lain/' '${a.path}'",
          'sleep 1',
          'true',
        ]);
        await _until(() => c.expired.value != null, 'verify dari prompt');
        expect(l.state.value, ShellState.changed);
        await expectLater(
          c.openShell(shell: sh, home: env['HOME']!, base: work),
          refused('sudah berubah'),
        );
        await l.dispose();
      });
    }
  });

  group('terowongan', () {
    late ClusterSettings settings;
    late KubeContext ctx;
    setUp(() async {
      toEcho = false;
      env['KUBECONFIG'] = file(
        'a.yaml',
        config(server: 'http://api.internal:6443'),
      ).path;
      ctx = await load('c');
      settings = ClusterSettings(
        contextKey: ctx.key,
        sshHostId: 'h1',
        apiServerViaBastion: '10.0.0.9:7443',
      );
    });

    int portOf(KubectlContext c) => parseKubeconfig(
      '${File(c.kubeconfigEnv.split(':').first).readAsStringSync()}\n'
      'users:\n- name: u\n  user: {}\n',
      sourcePath: '/x',
    ).contexts.single.cluster.server.port;

    test('meneruskan lewat sesi, ikut sambung ulang, mati saat dispose',
        () async {
      final s = session(ctx, settings: () => settings);
      await s.connect();
      expect(s.connected, isTrue, reason: '${s.failure}');
      final c = await create(s);
      final port = portOf(c);
      toEcho = true;
      dialed.clear();
      expect(await _ask(port), 'satu:hai');
      expect(dialed, ['10.0.0.9:7443'], reason: 'alamat lewat bastion');

      // Koneksi yang terbuka ikut putus bersama SSH-nya.
      final open = await Socket.connect('127.0.0.1', port);
      open.done.ignore();
      open.add([1]);
      final closed = open.drain<void>().then((_) {}, onError: (_) {});
      await _until(() => echo.open.length >= 2, 'koneksi kedua');
      toEcho = false;
      ssh.last.destroy();
      await closed.timeout(const Duration(seconds: 5));
      open.destroy();
      expect(s.tunnelDial, isNull);
      expect(await _ask(port), isNull, reason: 'ditolak selagi putus');
      await _until(() => s.connected, 'sambung ulang');
      toEcho = true;
      expect(await _ask(port), 'satu:hai', reason: 'port yang sama');
      expect(c.expired.value, isNull);

      await c.dispose();
      await expectLater(
        Socket.connect('127.0.0.1', port),
        throwsA(isA<SocketException>()),
      );
    });

    test('jalur berganti: berhenti selamanya, port tetap dipegang', () async {
      final s = session(ctx, settings: () => settings);
      await s.connect();
      final c = await create(s);
      final port = portOf(c);
      final first = settings;
      settings = settings.copyWith(sshHostId: 'h2');
      await s.connectTo(ctx);
      expect(c.expired.value, isNotNull);
      toEcho = true;
      expect(await _ask(port), isNull);
      toEcho = false;
      settings = first;
      await s.connectTo(ctx);
      expect(s.connected, isTrue);
      toEcho = true;
      expect(await _ask(port), isNull, reason: 'tidak hidup lagi');
      await expectLater(
        ServerSocket.bind('127.0.0.1', port),
        throwsA(isA<SocketException>()),
      );
    });

    test('alamat server memuat sandi: ditolak tanpa menyebutnya', () async {
      env['KUBECONFIG'] = file(
        'b.yaml',
        config(server: 'http://a:RAHASIA@api.internal:6443'),
      ).path;
      final s = session(await load('c'), settings: () => settings);
      await s.connect();
      expect(s.connected, isTrue, reason: '${s.failure}');
      await expectLater(
        create(s),
        throwsA(
          isA<KubectlRefused>().having(
            (e) => e.reason,
            'reason',
            isNot(contains('RAHASIA')),
          ),
        ),
      );
    });

    test('sesi ditutup: koneksi ditolak', () async {
      final s = session(ctx, settings: () => settings);
      await s.connect();
      final c = await create(s);
      final port = portOf(c);
      s.dispose();
      expect(await _ask(port), isNull);
      expect(c.expired.value, isNotNull);
    });
  });
}

/// Terowongan palsu diarahkan ke [_Echo], bukan ke API palsu.
bool toEcho = false;
