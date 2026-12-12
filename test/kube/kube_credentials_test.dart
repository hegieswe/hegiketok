import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/shell_env.dart';

import '../support/kube_guard.dart';

class _Call {
  _Call(this.exe, this.args, this.env);
  final String exe;
  final List<String> args;
  final Map<String, String>? env;
}

ProcessResult _ok(String out) => ProcessResult(1, 0, out, '');

String _status({
  String? token,
  String? cert,
  String? key,
  String? exp,
}) => jsonEncode({
  'apiVersion': 'client.authentication.k8s.io/v1',
  'kind': 'ExecCredential',
  'status': {
    'token': ?token,
    'clientCertificateData': ?cert,
    'clientKeyData': ?key,
    'expirationTimestamp': ?exp,
  },
});

class _OpenPipeProcess extends _HungProcess {
  _OpenPipeProcess() {
    _exit.complete(0);
  }
  final _out = StreamController<List<int>>();
  @override
  Stream<List<int>> get stdout => _out.stream;
}

class _HungProcess implements Process {
  final kills = <ProcessSignal>[];
  final _exit = Completer<int>();
  Completer<int> get exitCompleter => _exit;
  @override
  int get pid => 42;
  @override
  Future<int> get exitCode => _exit.future;
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  IOSink get stdin => throw UnimplementedError();
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    kills.add(signal);
    return true;
  }
}

void main() {
  const execCfg = KubeExecConfig(
    command: 'aws',
    args: ['eks', 'get-token'],
    env: {'AWS_PROFILE': 'dev', 'PATH': '/kubeconfig/bin'},
  );

  group('loginShellEnvironment', () {
    setUp(resetLoginShellEnvironmentForTest);

    test('parse blok env -0 meski shell interaktif mencetak noise', () async {
      final calls = <_Call>[];
      final env = await loginShellEnvironment(
        shell: '/bin/zsh',
        run: (exe, args, {environment}) async {
          calls.add(_Call(exe, args, environment));
          return _ok(
            'welcome banner\n$kEnvBegin\n'
            'PATH=/opt/bin:/usr/bin\u0000FOO=a=b\u0000EMPTY=\u0000'
            '$kEnvEnd\nbye\n',
          );
        },
      );
      expect(env['PATH'], '/opt/bin:/usr/bin');
      expect(env['FOO'], 'a=b');
      expect(env['EMPTY'], '');
      expect(calls.single.exe, '/bin/zsh');
      expect(calls.single.args.take(3), ['-l', '-i', '-c']);
      expect(calls.single.args.last, contains('env -0'));
    });

    test('memo: dijalankan sekali per proses', () async {
      var n = 0;
      Future<ProcessResult> run(String e, List<String> a, {environment}) async {
        n++;
        return _ok('$kEnvBegin\nA=1\u0000$kEnvEnd\n');
      }

      await loginShellEnvironment(shell: '/bin/sh', run: run);
      await loginShellEnvironment(shell: '/bin/sh', run: run);
      expect(n, 1);
    });

    test('gagal / exit != 0 -> Platform.environment', () async {
      final env = await loginShellEnvironment(
        shell: '/bin/sh',
        run: (e, a, {environment}) async => ProcessResult(1, 1, '', 'boom'),
      );
      expect(env, Platform.environment);
    });

    test('exception -> Platform.environment', () async {
      final env = await loginShellEnvironment(
        shell: '/bin/sh',
        run: (e, a, {environment}) async => throw const ProcessException('x', []),
      );
      expect(env, Platform.environment);
    });

    test('gagal tidak di-memo; panggilan berikut mencoba lagi', () async {
      var n = 0;
      Future<ProcessResult> run(String e, List<String> a, {environment}) async {
        n++;
        return n == 1
            ? ProcessResult(1, 1, '', 'boom')
            : _ok('$kEnvBegin\nA=1\u0000$kEnvEnd\n');
      }

      final first = await loginShellEnvironment(
        shell: '/bin/sh',
        run: run,
        retryAfter: Duration.zero,
      );
      expect(first, Platform.environment);
      final second = await loginShellEnvironment(
        shell: '/bin/sh',
        run: run,
        retryAfter: Duration.zero,
      );
      expect(second, {'A': '1'});
      expect(n, 2);
    });

    test('backoff: tidak mencoba ulang sebelum retryAfter', () async {
      var n = 0;
      Future<ProcessResult> run(String e, List<String> a, {environment}) async {
        n++;
        return ProcessResult(1, 1, '', 'boom');
      }

      await loginShellEnvironment(shell: '/bin/sh', run: run);
      await loginShellEnvironment(shell: '/bin/sh', run: run);
      expect(n, 1);
    });

    test('runKilling: timeout mematikan proses (SIGTERM lalu SIGKILL)',
        () async {
      final proc = _HungProcess();
      final r = await runKilling(
        'x',
        const [],
        timeout: const Duration(milliseconds: 20),
        grace: const Duration(milliseconds: 20),
        start: (e, a, {environment, includeParentEnvironment = true}) async =>
            proc,
      );
      expect(r.exitCode, 124);
      expect(proc.kills, [ProcessSignal.sigterm, ProcessSignal.sigkill]);
    });

    test('exit selesai tapi stdout tak pernah tertutup -> kembali dalam grace',
        () async {
      final proc = _OpenPipeProcess();
      final sw = Stopwatch()..start();
      final r = await runKilling(
        'x',
        const [],
        timeout: const Duration(seconds: 5),
        grace: const Duration(milliseconds: 50),
        start: (e, a, {environment, includeParentEnvironment = true}) async =>
            proc,
      );
      expect(r.exitCode, 0);
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('stdin ditutup: proses yang membacanya tidak menggantung', () async {
      final r = await runKilling(
        '/bin/cat',
        const [],
        timeout: const Duration(seconds: 5),
      );
      expect(r.exitCode, 0);
    });

    test('timeout -> Platform.environment', () async {
      final env = await loginShellEnvironment(
        shell: '/bin/sh',
        timeout: const Duration(milliseconds: 20),
        run: (e, a, {environment}) =>
            Future.delayed(const Duration(seconds: 2), () => _ok('')),
      );
      expect(env, Platform.environment);
    });
  });

  group('KubeCredentialProvider statis', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('kubecred'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('token statis', () async {
      final p = KubeCredentialProvider(const KubeUser(name: 'u', token: 't0'));
      expect((await p.get()).token, 't0');
    });

    test('tokenFile dibaca tiap get (rotasi), trim whitespace', () async {
      final f = File('${tmp.path}/tok')..writeAsStringSync('one\n');
      final p = KubeCredentialProvider(
        KubeUser(name: 'u', tokenFile: f.path),
      );
      expect((await p.get()).token, 'one');
      f.writeAsStringSync('two\n');
      expect((await p.get()).token, 'two');
    });

    test('tokenFile hilang -> KubeAuthException', () async {
      final p = KubeCredentialProvider(
        KubeUser(name: 'u', tokenFile: '${tmp.path}/nope'),
      );
      expect(p.get(), throwsA(isA<KubeAuthException>()));
    });

    test('client cert/key dari data base64 dan file', () async {
      final f = File('${tmp.path}/k.pem')..writeAsStringSync('KEYFILE');
      final p = KubeCredentialProvider(
        KubeUser(
          name: 'u',
          clientCertData: base64Encode(utf8.encode('CERTPEM')),
          clientKeyFile: f.path,
        ),
      );
      final c = await p.get();
      expect(c.clientCertPem, 'CERTPEM');
      expect(c.clientKeyPem, 'KEYFILE');
    });

    test('authProviderName -> saran beralih ke exec', () async {
      final p = KubeCredentialProvider(
        const KubeUser(name: 'u', authProviderName: 'gcp'),
      );
      await expectLater(
        p.get(),
        throwsA(
          isA<KubeAuthException>().having(
            (e) => e.message + (e.hint ?? ''),
            'teks',
            contains('exec'),
          ),
        ),
      );
    });

    test('impersonation ditolak sebelum plugin dijalankan', () async {
      var ran = 0;
      for (final user in const [
        KubeUser(name: 'u', token: 'RAHASIA', impersonates: true),
        KubeUser(name: 'u', exec: execCfg, impersonates: true),
      ]) {
        final p = KubeCredentialProvider(
          user,
          env: () async => {},
          run: (exe, args, {environment}) async {
            ran++;
            return ProcessResult(1, 1, '', '');
          },
        );
        await expectLater(
          p.get(),
          throwsA(
            isA<KubeAuthException>().having(
              (e) => '$e',
              'teks',
              allOf(
                contains('identitas yang lebih kuat daripada yang Anda maksud'),
                isNot(contains('RAHASIA')),
              ),
            ),
          ),
        );
      }
      expect(ran, 0);
    });

    test('hanya nama pengguna dan sandi: ditolak dengan sebab aslinya',
        () async {
      for (final user in const [
        KubeUser(name: 'u', username: 'a', password: 'RAHASIA'),
        KubeUser(name: 'u', username: 'a'),
      ]) {
        await expectLater(
          KubeCredentialProvider(user).get(),
          throwsA(
            isA<KubeAuthException>().having(
              (e) => '$e',
              'teks',
              allOf(contains('1.19'), isNot(contains('RAHASIA'))),
            ),
          ),
        );
      }
      // Cara login lain di pengguna yang sama tetap dipakai.
      final c = await KubeCredentialProvider(
        const KubeUser(name: 'u', token: 't', username: 'a', password: 'b'),
      ).get();
      expect(c.token, 't');
      final cert = base64Encode(utf8.encode('PEM'));
      final d = await KubeCredentialProvider(
        KubeUser(
          name: 'u',
          clientCertData: cert,
          clientKeyData: cert,
          username: 'a',
          password: 'b',
        ),
      ).get();
      expect(d.clientCertPem, 'PEM');
    });
  });

  group('KubeCredentialProvider exec', () {
    test('batas waktu plugin exec 120 dtk; timeout disebut sebagai login',
        () async {
      expect(kExecPluginTimeout, const Duration(seconds: 120));
      final p = KubeCredentialProvider(
        const KubeUser(name: 'u', exec: execCfg),
        env: () async => {},
        run: (exe, args, {environment}) async =>
            ProcessResult(1, 124, '', 'timeout'),
      );
      await expectLater(
        p.get(),
        throwsA(
          isA<KubeAuthException>()
              .having((e) => e.message, 'message', contains('tidak selesai'))
              .having((e) => e.message, 'message', contains('aws'))
              .having((e) => e.message, 'message', isNot(contains('API'))),
        ),
      );
    });

    test('defaultExecRunner memakai batas waktunya sendiri', () async {
      final hung = _HungProcess();
      final r = await defaultExecRunner(
        '/bin/fake',
        const [],
        environment: const {},
        timeout: const Duration(milliseconds: 20),
        start: (exe, args, {environment, includeParentEnvironment = true}) async {
          // ignore: unawaited_futures
          Future<void>.delayed(
            const Duration(milliseconds: 50),
            () => hung.exitCompleter.complete(-15),
          );
          return hung;
        },
      );
      expect(r.exitCode, 124);
    });

    final shellEnv = {'PATH': '/shell/bin', 'HOME': '/h', 'AWS_PROFILE': 'x'};
    Future<Map<String, String>> env() async => shellEnv;

    test('argumen, env (kubeconfig di atas shell), KUBERNETES_EXEC_INFO',
        () async {
      final calls = <_Call>[];
      final p = KubeCredentialProvider(
        const KubeUser(name: 'u', exec: execCfg),
        env: env,
        run: (exe, args, {environment}) async {
          calls.add(_Call(exe, args, environment));
          return _ok(_status(token: 'abc'));
        },
      );
      expect((await p.get()).token, 'abc');
      final c = calls.single;
      expect(c.exe, 'aws');
      expect(c.args, ['eks', 'get-token']);
      expect(c.env!['HOME'], '/h');
      expect(c.env!['AWS_PROFILE'], 'dev');
      expect(c.env!['PATH'], '/kubeconfig/bin');
      expect(jsonDecode(c.env!['KUBERNETES_EXEC_INFO']!), {
        'apiVersion': 'client.authentication.k8s.io/v1',
        'kind': 'ExecCredential',
        'spec': {'interactive': false},
      });
    });

    test('cache sampai expiresAt - 30 dtk, lalu jalankan ulang', () async {
      var now = DateTime.utc(2026, 1, 1, 12);
      var n = 0;
      final p = KubeCredentialProvider(
        const KubeUser(name: 'u', exec: execCfg),
        env: env,
        now: () => now,
        run: (e, a, {environment}) async {
          n++;
          return _ok(_status(token: 't$n', exp: '2026-01-01T12:10:00Z'));
        },
      );
      final first = await p.get();
      expect(first.token, 't1');
      expect(first.expiresAt, DateTime.utc(2026, 1, 1, 12, 10));
      now = DateTime.utc(2026, 1, 1, 12, 9, 29);
      expect((await p.get()).token, 't1');
      now = DateTime.utc(2026, 1, 1, 12, 9, 30);
      expect((await p.get()).token, 't2');
      expect(n, 2);
    });

    test('tanpa expirationTimestamp di-cache sampai invalidate', () async {
      var n = 0;
      final p = KubeCredentialProvider(
        const KubeUser(name: 'u', exec: execCfg),
        env: env,
        run: (e, a, {environment}) async {
          n++;
          return _ok(_status(token: 't$n'));
        },
      );
      await p.get();
      await p.get();
      expect(n, 1);
      p.invalidate();
      expect((await p.get()).token, 't2');
    });

    test('status berisi sertifikat klien', () async {
      final p = KubeCredentialProvider(
        const KubeUser(name: 'u', exec: execCfg),
        env: env,
        run: (e, a, {environment}) async =>
            _ok(_status(cert: 'CERT', key: 'KEY')),
      );
      final c = await p.get();
      expect(c.token, isNull);
      expect(c.clientCertPem, 'CERT');
      expect(c.clientKeyPem, 'KEY');
    });

    test('exit != 0 -> KubeAuthException, stderr dipotong 400', () async {
      final p = KubeCredentialProvider(
        const KubeUser(name: 'u', exec: execCfg),
        env: env,
        run: (e, a, {environment}) async =>
            ProcessResult(1, 1, '', 'x' * 1000),
      );
      try {
        await p.get();
        fail('harus melempar');
      } on KubeAuthException catch (e) {
        expect(e.message, contains('x' * 400));
        expect(e.message, isNot(contains('x' * 401)));
      }
    });

    test('exit 127 -> petunjuk perintah tidak ditemukan', () async {
      final p = KubeCredentialProvider(
        const KubeUser(name: 'u', exec: execCfg),
        env: env,
        run: (e, a, {environment}) async =>
            ProcessResult(1, 127, '', 'command not found'),
      );
      await expectLater(
        p.get(),
        throwsA(
          isA<KubeAuthException>().having(
            (e) => e.hint,
            'hint',
            contains('perintah `aws` tidak ditemukan di PATH shell login'),
          ),
        ),
      );
    });

    test('output bukan JSON / tanpa kredensial -> KubeAuthException', () async {
      for (final out in ['bukan json', _status()]) {
        final p = KubeCredentialProvider(
          const KubeUser(name: 'u', exec: execCfg),
          env: env,
          run: (e, a, {environment}) async => _ok(out),
        );
        await expectLater(p.get(), throwsA(isA<KubeAuthException>()));
      }
    });

    test('interactiveMode Always -> galat jelas tanpa menjalankan', () async {
      var n = 0;
      final p = KubeCredentialProvider(
        const KubeUser(
          name: 'u',
          exec: KubeExecConfig(command: 'aws', interactiveMode: 'Always'),
        ),
        env: env,
        run: (e, a, {environment}) async {
          n++;
          return _ok(_status(token: 'x'));
        },
      );
      await expectLater(
        p.get(),
        throwsA(
          isA<KubeAuthException>().having(
            (e) => e.message,
            'message',
            contains('login interaktif'),
          ),
        ),
      );
      expect(n, 0);
    });

    test('dua get() bersamaan -> satu eksekusi', () async {
      var n = 0;
      final p = KubeCredentialProvider(
        const KubeUser(name: 'u', exec: execCfg),
        env: env,
        run: (e, a, {environment}) async {
          n++;
          await Future<void>.delayed(const Duration(milliseconds: 30));
          return _ok(_status(token: 'abc'));
        },
      );
      final r = await Future.wait([p.get(), p.get()]);
      expect(n, 1);
      expect(r[0].token, 'abc');
      expect(r[1].token, 'abc');
    });

    test('invalidate saat eksekusi berjalan: hasil basi tidak di-cache',
        () async {
      var n = 0;
      final gate = Completer<void>();
      final p = KubeCredentialProvider(
        const KubeUser(name: 'u', exec: execCfg),
        env: env,
        run: (e, a, {environment}) async {
          n++;
          if (n == 1) await gate.future;
          return _ok(_status(token: 'v$n'));
        },
      );
      final stale = p.get();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      p.invalidate();
      gate.complete();
      expect((await stale).token, 'v1');
      expect((await p.get()).token, 'v2');
      expect(n, 2);
    });

    test('kegagalan diingat: plugin tidak dijalankan lagi sampai pengguna '
        'mencoba lagi', () async {
      var n = 0;
      final p = KubeCredentialProvider(
        const KubeUser(name: 'u', exec: execCfg),
        env: env,
        run: (e, a, {environment}) async {
          n++;
          return n == 1
              ? ProcessResult(1, 1, '', 'SSO habis')
              : _ok(_status(token: 'ok'));
        },
      );
      for (var i = 0; i < 5; i++) {
        await expectLater(
          p.get(),
          throwsA(
            isA<KubeAuthException>().having(
              (e) => e.message,
              'message',
              contains('SSO habis'),
            ),
          ),
        );
      }
      expect(n, 1);
      p.allowRetry();
      expect((await p.get()).token, 'ok');
      expect(n, 2);
    });

    test('login ulang setelah 401 hanya sekali bila hasilnya juga ditolak; '
        'penolakan satu endpoint tidak mengulang login', () async {
      var n = 0;
      KubeCredentialProvider make() {
        n = 0;
        return KubeCredentialProvider(
          const KubeUser(name: 'u', exec: execCfg),
          env: env,
          run: (e, a, {environment}) async => _ok(_status(token: 't${++n}')),
        );
      }

      var p = make();
      final first = await p.get();
      p.accepted(first);
      expect(p.rejected(first), isTrue); // token habis: login ulang
      final second = await p.get();
      expect(second.token, 't2');
      expect(p.rejected(first), isTrue, reason: 'jawaban lama: pakai t2');
      expect(p.rejected(second), isFalse);
      await expectLater(p.get(), throwsA(isA<KubeAuthException>()));
      expect(n, 2);
      p.allowRetry();
      expect((await p.get()).token, 't3');

      // t2 diterima di tempat lain; satu API saja yang terus menolak.
      p = make();
      p.accepted(await p.get());
      expect(p.rejected(await p.get()), isTrue);
      final c = await p.get();
      p.accepted(c);
      p.rejected(c, afterLogin: true);
      for (var i = 0; i < 5; i++) {
        expect(p.rejected(await p.get()), isFalse);
      }
      expect((await p.get()).token, 't2');
      expect(n, 2);
    });

    test('dispose mematikan plugin yang sedang berjalan; tidak bisa dimulai '
        'lagi', () async {
      final hung = _HungProcess();
      final p = KubeCredentialProvider(
        const KubeUser(name: 'u', exec: KubeExecConfig(command: '/bin/fake')),
        env: env,
        start: (exe, args, {environment, includeParentEnvironment = true}) async =>
            hung,
      );
      final f = p.get();
      unawaited(expectLater(f, throwsA(isA<KubeAuthException>())));
      await pumpEventQueue();
      expect(hung.kills, isEmpty);
      p.dispose();
      await pumpEventQueue();
      expect(hung.kills, [ProcessSignal.sigterm]);
      hung.exitCompleter.complete(-15);
      await expectLater(p.get(), throwsA(isA<KubeAuthException>()));
    });

    test('dispose selagi environment masih dibaca: plugin tidak dimulai',
        () async {
      final gate = Completer<Map<String, String>>();
      var starts = 0;
      final p = KubeCredentialProvider(
        const KubeUser(name: 'u', exec: KubeExecConfig(command: '/bin/fake')),
        env: () => gate.future,
        start: (exe, args, {environment, includeParentEnvironment = true}) async {
          starts++;
          return _HungProcess();
        },
      );
      unawaited(expectLater(p.get(), throwsA(isA<KubeAuthException>())));
      p.dispose();
      gate.complete(const {});
      await pumpEventQueue();
      expect(starts, 0);
    });
  });

  test('plugin berupa path yang tidak ada: pesan menyebut path, bukan PATH',
      () async {
    final p = KubeCredentialProvider(
      const KubeUser(
        name: 'u',
        exec: KubeExecConfig(command: '/tidak/ada/login'),
      ),
      env: () async => const {'PATH': '/usr/bin'},
    );
    await expectLater(
      p.get(),
      throwsA(
        isA<KubeAuthException>()
            .having((e) => e.hint, 'hint', contains('/tidak/ada/login'))
            .having((e) => e.hint, 'hint', isNot(contains('PATH'))),
      ),
    );
  });

  test('pengaman: shell login asli tidak pernah dijalankan dari tes', () async {
    resetLoginShellEnvironmentForTest();
    addTearDown(resetLoginShellEnvironmentForTest);
    await loginShellEnvironment();
    expect(kubeViolations, hasLength(1));
    kubeViolations.clear(); // disengaja di tes ini
  });
}
