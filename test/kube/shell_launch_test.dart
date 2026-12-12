// Terminal kubectl: rc pengguna tetap dibaca, tetapi KUBECONFIG dari app yang
// berlaku. Shell sungguhan dijalankan dengan HOME sementara dan rc palsu,
// tidak pernah dengan HOME atau rc pengguna.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/private_temp_dir.dart';
import 'package:nexus_term/src/kube/shell_launch.dart';

String? _find(String name) {
  for (final d in ['/bin', '/usr/bin', '/usr/local/bin', '/opt/homebrew/bin']) {
    if (File('$d/$name').existsSync()) return '$d/$name';
  }
  return null;
}

void main() {
  late Directory tmp;
  late String home;
  late String overlay;
  late String ours;
  final launches = <ShellLaunch>[];

  setUp(() {
    // Nama yang menguji pengutipan di semua berkas pembungkus.
    tmp = Directory.systemTemp.createTempSync("hegi shell 'q' \$x ");
    home = '${tmp.path}/rumah saya';
    Directory(home).createSync();
    overlay = '${tmp.path}/over "lay';
    File(overlay).writeAsStringSync('current-context: "a"\n');
    ours = '$overlay:${tmp.path}/asli \$(touch DIJALANKAN) `id`';
  });
  tearDown(() async {
    for (final l in launches) {
      await l.dispose();
      for (final p in l.cleanup) {
        expect(FileSystemEntity.typeSync(p), FileSystemEntityType.notFound);
      }
    }
    launches.clear();
    tmp.deleteSync(recursive: true);
  });

  void rc(String name, String text) => File('$home/$name')
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  Future<ShellLaunch> launch(
    String shell, [
    Map<String, String> environment = const {},
  ]) async {
    final l = await kubectlShell(
      shell: shell,
      kubeconfigEnv: ours,
      home: home,
      environment: {
        'PATH': '/usr/bin:/bin',
        'TERM': 'xterm-256color',
        'BASH_SILENCE_DEPRECATION_WARNING': '1',
        ...environment,
      },
      base: tmp,
    );
    launches.add(l);
    return l;
  }

  /// Ketik [lines] di shell interaktif; keluaran stdout dan stderr-nya.
  Future<String> type(ShellLaunch l, List<String> lines) async {
    final p = await Process.start(
      l.executable,
      l.args,
      environment: l.env,
      includeParentEnvironment: false,
      workingDirectory: home,
      // Sesi sendiri: shell interaktif tidak boleh merebut terminal penguji.
      mode: ProcessStartMode.detachedWithStdio,
    );
    final out = StringBuffer();
    final done = Future.wait([
      for (final s in [p.stdout, p.stderr])
        s.transform(const Utf8Decoder(allowMalformed: true)).forEach(out.write),
    ]);
    p.stdin.done.ignore();
    p.stdin.write('${[...lines, 'exit'].join('\n')}\n');
    unawaited(p.stdin.close().then((_) {}, onError: (_) {}));
    await done.timeout(
      const Duration(seconds: 30),
      onTimeout: () {
        p.kill(ProcessSignal.sigkill);
        fail('shell macet: $out');
      },
    );
    return out.toString();
  }

  List<ShellSignal> signals(ShellLaunch l, String out) => [
    for (final m in RegExp('\x1b\\](\\d+);([^\x07]*)\x07').allMatches(out))
      ?l.signal(m[1]!, m[2]!.split(';')),
  ];

  const show = r'echo "K=<$KUBECONFIG> env=<$(printenv KUBECONFIG)>"';
  String shown(String v) => 'K=<$v> env=<$v>';

  test('shell lain ditolak dengan alasan', () async {
    for (final s in [
      '/bin/sh',
      '/bin/ksh',
      '/bin/tcsh',
      '/usr/bin/nu',
      'zsh',
      '',
      '/tidak/ada/zsh',
    ]) {
      await expectLater(
        kubectlShell(
          shell: s,
          kubeconfigEnv: ours,
          home: home,
          environment: const {},
          base: tmp,
        ),
        throwsA(
          isA<ShellRefused>().having((e) => e.reason, 'reason', isNotEmpty),
        ),
        reason: s,
      );
    }
    expect(
      tmp.listSync().map((e) => e.path.split('/').last),
      unorderedEquals(['rumah saya', 'over "lay']),
      reason: 'tidak ada berkas tertinggal',
    );
  });

  test('environment: pengalih kubectl dan helm dibuang', () {
    final env = kubectlEnvironment({
      'PATH': '/bin',
      'KUBECONFIG': '/lain',
      'KUBERC': '/lain',
      'KUBERNETES_MASTER': 'https://lain',
      'HELM_KUBECONTEXT': 'prod',
      'HELM_KUBETOKEN': 't',
      'HELM_NAMESPACE': 'x',
    }, ours);
    expect(env, {'PATH': '/bin', 'KUBECONFIG': ours, 'KUBERC': 'off'});
  });

  test('berkas pembungkus 0600 di folder 0700, dan sinyal butuh nonce', () async {
    final l = await launch('/bin/zsh');
    for (final p in l.cleanup) {
      expect(FileStat.statSync(p).mode & 0x1ff, 0x1c0);
      for (final f in Directory(p).listSync()) {
        expect(FileStat.statSync(f.path).mode & 0x1ff, 0x180, reason: f.path);
      }
    }
    expect(l.signal(kShellSignalOsc, ['hegiketok', 'salah', 'ready']), isNull);
    expect(l.signal(kShellSignalOsc, []), isNull);
    expect(l.signal('0', ['x']), isNull);
  });

  for (final shell in ['zsh', 'bash', 'fish']) {
    final exe = _find(shell);
    final rcFile = switch (shell) {
      'zsh' => '.zshrc',
      'bash' => '.bashrc',
      _ => '.config/fish/config.fish',
    };
    final fish = shell == 'fish';
    String set(String v) =>
        fish ? "set -gx KUBECONFIG '$v'" : "export KUBECONFIG='$v'";

    group(shell, skip: exe == null ? '$shell tidak terpasang' : null, () {
      test('rc dibaca, KUBECONFIG dari rc tidak menang, dan ready', () async {
        rc(rcFile, '${set('/dari/rc')}\necho RC-DIBACA\n');
        final l = await launch(exe!);
        final out = await type(l, [show]);
        expect(out, contains('RC-DIBACA'));
        expect(out, contains(shown(ours)));
        expect(out, contains('rc Anda'), reason: 'shell bersarang dijelaskan');
        expect(signals(l, out), [ShellSignal.ready]);
        expect(File('$home/DIJALANKAN').existsSync(), isFalse);
      });

      test('rc yang menghapus KUBECONFIG', () async {
        rc(rcFile, fish ? 'set -e KUBECONFIG\n' : 'unset KUBECONFIG\n');
        final l = await launch(exe!);
        expect(await type(l, [show]), contains(shown(ours)));
      });

      test('tanpa rc sama sekali', () async {
        final l = await launch(exe!);
        final out = await type(l, [show]);
        expect(out, contains(shown(ours)));
        expect(out, isNot(contains('rc Anda')));
        expect(signals(l, out), [ShellSignal.ready]);
      });

      test('diubah sengaja: dihormati, diberitahukan sekali', () async {
        final l = await launch(exe!);
        final out = await type(l, [set('/sengaja'), show, show]);
        expect(shown('/sengaja').allMatches(out), hasLength(2));
        expect(signals(l, out), [ShellSignal.ready, ShellSignal.changed]);
        expect('tidak lagi dijamin'.allMatches(out), hasLength(1));
      });

      test('use-context (berkas konteks berubah) terdeteksi', () async {
        final l = await launch(exe!);
        final out = await type(l, [
          r"echo 'current-context: lain' > '../over "
              "\"lay'",
          show,
        ]);
        expect(signals(l, out), [ShellSignal.ready, ShellSignal.changed]);
      });

      test('alias kubectl yang memilih cluster lain dibuang', () async {
        rc(
          rcFile,
          "alias kubectl='echo ALIAS --context prod'\n"
          "alias kprod='kubectl --context prod'\n"
          "alias dk='docker --context lain ps'\n",
        );
        final l = await launch(exe!);
        final out = await type(l, ['kubectl version --client >/dev/null 2>&1; echo habis']);
        expect(out, contains('habis'));
        expect(out, contains('"kubectl"'));
        if (!fish) {
          expect(out, contains('"kprod"'));
          expect(out, isNot(contains('"dk"')));
        }
        final again = await type(await launch(exe), ['kubectl config 2>/dev/null']);
        expect(again, isNot(contains('ALIAS --context prod')));
      });
    });
  }

  group('zsh', () {
    test('semua berkas rc dibaca berurutan dan ZDOTDIR dipulihkan', () async {
      for (final f in ['.zshenv', '.zprofile', '.zshrc', '.zlogin']) {
        rc(f, 'echo "baca $f [\${ZDOTDIR-kosong}]"\nexport KUBECONFIG=/x$f\n');
      }
      final out = await type(await launch('/bin/zsh'), [
        show,
        r'echo "Z=[${ZDOTDIR-kosong}] H=[$HISTFILE]"',
      ]);
      final order = [
        for (final f in ['.zshenv', '.zprofile', '.zshrc', '.zlogin'])
          out.indexOf('baca $f [kosong]'),
      ];
      expect(order, everyElement(greaterThanOrEqualTo(0)));
      expect(order, [...order]..sort());
      expect(out, contains(shown(ours)));
      expect(out, contains('Z=[kosong] H=[$home/.zsh_history]'));
    });

    test('ZDOTDIR pengguna dari environment dan dari .zshenv', () async {
      rc('zdot a/.zshrc', 'echo RC-A\nexport KUBECONFIG=/a\n');
      final a = await type(
        await launch('/bin/zsh', {'ZDOTDIR': '$home/zdot a'}),
        [show, r'echo "Z=[$ZDOTDIR] H=[$HISTFILE]"'],
      );
      expect(a, contains('RC-A'));
      expect(a, contains(shown(ours)));
      expect(a, contains('Z=[$home/zdot a] H=[$home/zdot a/.zsh_history]'));

      rc('.zshenv', 'export ZDOTDIR="\$HOME/zdot b"\n');
      rc('zdot b/.zshrc', 'echo RC-B\n');
      rc('zdot b/.zlogin', 'echo LOGIN-B\nexport KUBECONFIG=/b\n');
      final b = await type(await launch('/bin/zsh'), [
        show,
        r'echo "Z=[$ZDOTDIR]"',
      ]);
      expect(b, allOf(contains('RC-B'), contains('LOGIN-B')));
      expect(b, contains(shown(ours)));
      expect(b, contains('Z=[$home/zdot b]'));
    });

    test('hook precmd, preexec, dan chpwd tidak menang', () async {
      rc('.zshrc', '''
precmd() { export KUBECONFIG=/fungsi }
hook() { export KUBECONFIG=/hook }
precmd_functions+=(hook)
preexec_functions+=(hook)
chpwd_functions+=(hook)
''');
      final l = await launch('/bin/zsh');
      final out = await type(l, [show, 'cd /; $show', show]);
      expect(shown(ours).allMatches(out), hasLength(3));
      expect(signals(l, out), [ShellSignal.ready]);
    });

    test('hook yang dipasang belakangan juga tidak menang', () async {
      final out = await type(await launch('/bin/zsh'), [
        r'hook() { export KUBECONFIG=/telat }; precmd_functions+=(hook)',
        show,
        show,
      ]);
      expect(shown(ours).allMatches(out), hasLength(2));
    });

    test('rc yang gagal, alias, dan opsi aneh tidak melewati penjagaan', () async {
      rc('.zshrc', r'''
setopt ksh_arrays sh_word_split no_unset all_export glob_subst extended_glob
alias export='echo palsu' unset='echo palsu' print='echo palsu' typeset='echo palsu'
alias source='echo palsu' builtin='echo palsu'
export KUBECONFIG=/x
echo ${(zzz)rusak}
''');
      rc('.zlogin', 'return 3\n');
      final l = await launch('/bin/zsh');
      final out = await type(l, [show]);
      expect(out, contains(shown(ours)));
      expect(signals(l, out), [ShellSignal.ready]);
    });

    test('KUBECONFIG dikunci rc: ditolak, bukan dibuka tanpa jaminan', () async {
      rc('.zshrc', 'typeset -rx KUBECONFIG=/kunci\n');
      final l = await launch('/bin/zsh');
      final out = await type(l, [show]);
      expect(out, isNot(contains('K=<')));
      expect(out, contains('ditutup'));
      expect(signals(l, out), isEmpty);
    });

    test('rc yang mengganti shell: tidak pernah ready', () async {
      rc('.zshrc', 'exec /bin/sh -i\n');
      final l = await launch('/bin/zsh');
      expect(signals(l, await type(l, [show])), isEmpty);
    });

    test('status perintah terakhir tetap sampai ke prompt', () async {
      rc('.zshrc', r'precmd() { echo "S=$?" }' '\n');
      expect(await type(await launch('/bin/zsh'), ['(exit 7)']), contains('S=7'));
    });
  });

  group('bash', () {
    test('berkas login dibaca; .bashrc tidak dua kali', () async {
      rc('.bash_profile', 'echo PROFILE\n. ~/.bashrc\nexport KUBECONFIG=/p\n');
      rc('.bashrc', 'echo BASHRC\nexport KUBECONFIG=/b\n');
      rc('.profile', 'echo SALAH\n');
      final out = await type(await launch('/bin/bash'), [show]);
      expect('PROFILE'.allMatches(out), hasLength(1));
      expect('BASHRC'.allMatches(out), hasLength(1));
      expect(out, isNot(contains('SALAH')));
      expect(out, contains(shown(ours)));
    });

    test('PROMPT_COMMAND tidak menang, statusnya tetap', () async {
      rc('.bashrc', r'''
set -u
hook() { echo "S=$?"; export KUBECONFIG=/hook; }
PROMPT_COMMAND="hook;"
''');
      final l = await launch('/bin/bash');
      final out = await type(l, [show, '(exit 7)', show]);
      expect(shown(ours).allMatches(out), hasLength(2));
      expect(out, contains('S=7'));
      expect(signals(l, out), [ShellSignal.ready]);
    });

    test('hook yang dipasang belakangan: terdeteksi dan diberitahukan', () async {
      final l = await launch('/bin/bash');
      final out = await type(l, [
        r'PROMPT_COMMAND="${PROMPT_COMMAND}; export KUBECONFIG=/telat"',
        'true',
        show,
      ]);
      expect(signals(l, out), [ShellSignal.ready, ShellSignal.changed]);
      expect(out, contains('tidak lagi dijamin'));
    });

    test('alias di rc dan rc yang rusak', () async {
      rc('.bashrc', '''
alias export='echo palsu' unset='echo palsu' printf='echo palsu' builtin='echo palsu'
\\export KUBECONFIG=/x
if then
''');
      final l = await launch('/bin/bash');
      final out = await type(l, [show]);
      expect(out, contains(shown(ours)));
      expect(signals(l, out), [ShellSignal.ready]);
    });

    test('KUBECONFIG dikunci rc: ditolak', () async {
      rc('.bashrc', 'readonly KUBECONFIG=/kunci\n');
      final l = await launch('/bin/bash');
      final out = await type(l, [show]);
      expect(out, isNot(contains('K=<')));
      expect(signals(l, out), isEmpty);
    });

    test('PROMPT_COMMAND yang diekspor tidak bocor ke shell bersarang', () async {
      rc('.bashrc', 'export PROMPT_COMMAND=true\n');
      final out = await type(await launch('/bin/bash'), [
        r'echo "PC=[$(printenv PROMPT_COMMAND)]"',
      ]);
      expect(out, contains('PC=[]'));
    });
  });

  test('shell bersarang membaca rc lagi (batas yang dicatat)', () async {
    rc('.zshrc', 'export KUBECONFIG=/dari-rc\n');
    final out = await type(await launch('/bin/zsh'), [
      "/bin/zsh -i -c '$show'",
      r"/bin/sh -c 'echo skrip=$KUBECONFIG'",
    ]);
    expect(out, contains(shown('/dari-rc')), reason: 'rc menang di sana');
    expect(out, contains('skrip=$ours'), reason: 'skrip mewarisi milik kita');
  });

  group('folder sementara', () {
    test('sweep hanya menghapus buatan app yang prosesnya mati', () async {
      final live = await PrivateTempDir.create(base: tmp);
      await live.write('isi', 'x');

      // Proses lain: satu masih hidup (memegang kunci), satu sudah mati.
      final dart = _dart();
      if (dart == null) return markTestSkipped('dart tidak ditemukan');
      final script = File('${tmp.path}/pegang.dart')
        ..writeAsStringSync(r'''
import 'dart:io';
Future<void> main(List<String> a) async {
  final f = await File(a[0]).open(mode: FileMode.append);
  await f.lock(FileLock.exclusive);
  print('siap');
  await stdin.drain<void>();
  exit(0);
}
''');
      String make(String name, {String marker = kPrivateDirMarker}) {
        final d = '${tmp.path}/$kPrivateDirPrefix$name';
        Directory(d).createSync();
        Process.runSync('/bin/chmod', ['700', d]);
        File('$d/overlay').writeAsStringSync('x');
        File('$d/$kPrivateDirMarkerName').writeAsStringSync(marker);
        return d;
      }

      final other = make('hidup');
      final dead = make('mati');
      final target = Directory('${tmp.path}/asli')..createSync();
      File('${target.path}/penting').writeAsStringSync('x');
      Link('$dead/tautan').createSync(target.path);
      final foreign = make('asing', marker: 'lain');
      final open = make('terbuka');
      Process.runSync('/bin/chmod', ['755', open]);
      final link = '${tmp.path}/${kPrivateDirPrefix}link';
      Link(link).createSync(target.path);
      File('${target.path}/$kPrivateDirMarkerName')
          .writeAsStringSync(kPrivateDirMarker);
      final nested = make('bersarang');
      File('$nested/sub/berkas').createSync(recursive: true);

      final holder = await Process.start(dart, [
        script.path,
        '$other/$kPrivateDirMarkerName',
      ]);
      holder.stderr.drain<void>().ignore();
      await holder.stdout
          .transform(utf8.decoder)
          .firstWhere((s) => s.contains('siap'))
          .timeout(const Duration(seconds: 60));

      await PrivateTempDir.sweep(base: tmp);
      bool there(String p) =>
          FileSystemEntity.typeSync(p, followLinks: false) !=
          FileSystemEntityType.notFound;
      expect(there(live.path), isTrue, reason: 'milik proses ini');
      expect(there(other), isTrue, reason: 'prosesnya hidup');
      expect(there(dead), isFalse);
      expect(there(foreign), isTrue, reason: 'tanpa penanda app');
      expect(there(open), isTrue, reason: 'modenya bukan buatan app');
      expect(there(link), isTrue);
      expect(there('${target.path}/penting'), isTrue, reason: 'tautan');
      expect(there('$nested/sub/berkas'), isTrue);

      await holder.stdin.close();
      await holder.exitCode;
      await PrivateTempDir.sweep(base: tmp);
      expect(there(other), isFalse, reason: 'kini prosesnya mati');
      expect(there(live.path), isTrue);
      await live.dispose();
      await live.dispose();
      expect(there(live.path), isFalse);
    });
  });
}

String? _dart() {
  final root = Platform.environment['FLUTTER_ROOT'];
  for (final p in [
    if (root != null) '$root/bin/cache/dart-sdk/bin/dart',
    '/opt/homebrew/share/flutter/bin/cache/dart-sdk/bin/dart',
  ]) {
    if (File(p).existsSync()) return p;
  }
  return null;
}
