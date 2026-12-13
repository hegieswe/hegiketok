// Terminal kubectl: rc pengguna tetap dibaca, tetapi KUBECONFIG dari app yang
// berlaku. Shell sungguhan dijalankan dengan HOME sementara dan rc palsu,
// tidak pernah dengan HOME atau rc pengguna.
//
// Shell yang tidak terpasang di sini bisa diuji di container sekali pakai:
// HEGI_SHELL_IMAGE=<image berisi zsh, bash, fish, script, kubectl> dan TMPDIR
// di folder yang boleh di-mount Docker. Containernya tanpa jaringan.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/private_temp_dir.dart';
import 'package:nexus_term/src/kube/shell_launch.dart';

import '../support/temp_dir.dart';

final _image = Platform.environment['HEGI_SHELL_IMAGE'];

String _sh(String s) => "'${s.replaceAll("'", r"'\''")}'";

String? _find(String name) {
  if (_image != null) return name == 'fish' ? '/usr/bin/fish' : '/bin/$name';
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
  const text = '# konteks "app" \'x\' \$y\ncurrent-context: "a"\n';
  final launches = <ShellLaunch>[];

  setUp(() {
    // Nama yang menguji pengutipan di semua berkas pembungkus.
    tmp = Directory.systemTemp.createTempSync("hegi shell 'q' \$x ");
    home = '${tmp.path}/rumah saya';
    Directory(home).createSync();
    overlay = '${tmp.path}/over "lay';
    File(overlay).writeAsStringSync(text);
    ours = '$overlay:${tmp.path}/asli \$(touch DIJALANKAN) `id`';
  });
  tearDown(() {
    final opened = [...launches];
    launches.clear();
    return thenDelete(tmp, () async {
      for (final l in opened) {
        await l.dispose();
        for (final p in l.cleanup) {
          expect(FileSystemEntity.typeSync(p), FileSystemEntityType.notFound);
        }
      }
    });
  });

  /// Folder berisi kubectl, helm, oc, dan k palsu (hanya menggemakan
  /// argumennya). /etc/profile dan /etc/zprofile menambahkan folder berisi
  /// yang asli ke PATH, jadi rc tes yang mengetiknya harus memuat [fakePath].
  late String fakes;
  setUp(() {
    fakes = '${tmp.path}/palsu';
    Directory(fakes).createSync();
    for (final n in ['kubectl', 'helm', 'oc', 'k', 'kubecolor']) {
      // Bukan skrip: skrip memunculkan pemberitahuan tersendiri.
      if (_image == null) {
        Link('$fakes/$n').createSync('/bin/echo');
      } else {
        Link('$fakes/$n').createSync('/usr/bin/palsu');
      }
    }
  });
  String fakePath(bool fish) => fish
      ? r'set -gx PATH (path dirname $HOME)/palsu /usr/bin /bin' '\n'
      : 'export PATH="\${HOME%/*}/palsu:/usr/bin:/bin"\n';

  /// Diketik sebelum apa pun yang menyebut alat itu: shell-nya keluar bila
  /// salah satunya tidak berujung di yang palsu, juga lewat alias dan fungsi
  /// (hanya kata polos, dan fungsi hanya satu baris). Tidak menjalankan
  /// alatnya. Isinya di berkas supaya baris yang diketik pendek.
  String proveFakes(String shell) {
    File('${tmp.path}/bukti').writeAsStringSync(switch (shell) {
      'fish' => r'''
function _bukti
    set -l w $argv[1]
    for i in 1 2 3 4 5
        functions -q -- $w; or break
        set -l b (functions --no-details -- $w | string match -rv '^\s*(#|function\s|end\s*$|$)')
        test (count $b) -eq 1; or return 1
        set -l m (string match -r '^\s*(command )?(\w+)(?: [\w=-]+)* \$argv;?\s*$' -- $b[1]); or return 1
        set w $m[-1]
        string match -qr '^\s*command ' -- $b[1]; and break
    end
    test (path dirname $HOME)/palsu/$w = "$(command -s -- $w)"
end
for n in kubectl helm oc k
    if not _bukti $n
        echo "$n BUKAN PALSU"
        return 1
    end
end
functions -e _bukti
echo PALSU-"OK"
''',
      'zsh' => r'''
_bukti() {
  local w=$1 v i seen=' '
  for i in 1 2 3 4 5; do
    # Alias yang menyebut dirinya sendiri berujung di fungsi atau programnya.
    if [[ "$seen" != *" $w "* ]] && (( $+aliases[$w] || $+galiases[$w] )); then
      seen+="$w "
      v="${aliases[$w]-${galiases[$w]-}}"
      [[ "$v" == [a-z]* && "$v" != *[^a-zA-Z0-9=\ -]* ]] || return 1
      w="${v%% *}"
    elif (( $+functions[$w] )); then
      v="${functions[$w]}"
      [[ "$v" == $'\tcommand '[a-z]*' "$@"' ]] || return 1
      v="${${v#$'\tcommand '}% \"\$@\"}"
      [[ "$v" != *[^a-zA-Z0-9=\ -]* ]] || return 1
      w="${v%% *}"; break
    else
      break
    fi
  done
  [[ "$(whence -p -- $w)" == "${HOME%/*}/palsu/$w" ]]
}
for n in kubectl helm oc k; do
  _bukti $n || { echo "$n BUKAN PALSU"; return 1; }
done
unfunction _bukti
echo PALSU-"OK"
''',
      _ => r'''
_bukti() {
  local w=$1 v i nl=$'\n' seen=' ' kind
  for i in 1 2 3 4 5; do
    kind="$(type -t -- "$w")"
    # Alias yang menyebut dirinya sendiri berujung di fungsi atau programnya.
    if [[ "$seen" == *" $w "* ]]; then
      kind=file
      if declare -F "$w" >/dev/null; then kind=function; fi
    fi
    case "$kind" in
      alias)
        seen="$seen$w "
        v="$(alias -- "$w")"; v="${v#*=\'}"; v="${v%\'}"
        [[ "$v" == [a-z]* && "$v" != *[^a-zA-Z0-9=\ -]* ]] || return 1
        w="${v%% *}" ;;
      function)
        v="$(declare -f "$w")"
        v="${v#*"{ $nl"}"; v="${v%"$nl}"}"
        [[ "$v" == '    command '[a-z]*' "$@"' ]] || return 1
        v="${v#    command }"; v="${v% \"\$@\"}"
        [[ "$v" != *[^a-zA-Z0-9=\ -]* ]] || return 1
        w="${v%% *}"; break ;;
      *) break ;;
    esac
  done
  [[ "$(type -P -- "$w")" == "${HOME%/*}/palsu/$w" ]]
}
for n in kubectl helm oc k; do
  _bukti $n || { echo "$n BUKAN PALSU"; return 1; }
done
unset -f _bukti
echo PALSU-"OK"
''',
    });
    return shell == 'fish'
        ? r'source (path dirname $HOME)/bukti; or exit 97'
        : r'. "${HOME%/*}/bukti" || exit 97';
  }

  final tools = RegExp(r'(?<![\w-])(kubectl|helm|oc|k)(?![\w-])');

  void rc(String name, String text) => File('$home/$name')
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  Future<ShellLaunch> launch(
    String shell, [
    Map<String, String> environment = const {},
  ]) async {
    if (_image != null) {
      // Hanya namanya yang dipakai; yang dijalankan milik container.
      final stub = File('${tmp.path}/bin/${shell.split('/').last}')
        ..createSync(recursive: true);
      shell = stub.path;
    }
    File(overlay).writeAsStringSync(text);
    final l = await kubectlShell(
      shell: shell,
      kubeconfigEnv: ours,
      home: home,
      contextText: text,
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
  /// [states] terisi keadaan yang dilihat app, berurutan. Lewat [pty] (selalu
  /// untuk fish dan di container), tiap baris menunggu shell-nya diam. Dengan
  /// [args], shell yang sama tanpa penjaga, sebagai pembanding. [before]
  /// dipanggil selagi prompt terbuka, sebelum baris itu diketik. Baris yang
  /// hanya satu karakter kendali dikirim sebagai tombol, tanpa Enter.
  final states = <ShellState>[];
  Future<String> type(
    ShellLaunch l,
    List<String> lines, {
    bool pty = false,
    List<String>? args,
    String user = '0:0',
    void Function(String line)? before,
  }) async {
    final proof = lines.any(tools.hasMatch);
    if (proof) {
      lines = [proveFakes(l.executable.split('/').last), ...lines];
    }
    // zsh tanpa penjaga membaca rc di HOME, bukan berkas pembungkus.
    final env = {
      for (final e in l.env.entries)
        if (args == null || e.key != 'ZDOTDIR') e.key: e.value,
    };
    states.clear();
    void onState() => states.add(l.state.value);
    l.state.addListener(onState);
    final name = l.executable.split('/').last;
    final tty = pty || name == 'fish' || _image != null;
    final exe = _image == null ? l.executable : _find(name)!;
    final command =
        'stty cols 400; exec ${[exe, ...args ?? l.args].map(_sh).join(' ')}';
    final argv = _image != null
        ? [
            'docker', 'run', '--rm', '-i', '--network', 'none', //
            '--user', user,
            '-v', '${tmp.path}:${tmp.path}', '-w', home,
            for (final e in env.entries) ...['-e', '${e.key}=${e.value}'],
            _image!, 'script', '-qfec', command, '/dev/null',
          ]
        : tty
        ? ['/usr/bin/script', '-q', '/dev/null', '/bin/sh', '-c', command]
        : [exe, ...args ?? l.args];
    final p = await Process.start(
      argv.first,
      argv.sublist(1),
      environment: _image == null ? env : null,
      includeParentEnvironment: _image != null,
      workingDirectory: home,
      // Sesi sendiri: shell interaktif tidak boleh merebut terminal penguji.
      mode: ProcessStartMode.detachedWithStdio,
    );
    p.stdin.done.ignore();
    final out = StringBuffer();
    final quiet = Stopwatch()..start();
    var parsed = 0, answered = 0, ended = false;
    void read(String chunk) {
      quiet.reset();
      out.write(chunk);
      final all = out.toString();
      for (final m in RegExp('\x1b\\](\\d+);([^\x07\x1b]*)\x07')
          .allMatches(all, parsed)) {
        parsed = m.end;
        l.onOsc(m[1]!, m[2]!.split(';'));
      }
      // fish menunggu terminal memperkenalkan diri.
      final asked = RegExp('\x1b\\[0?c').allMatches(all).length;
      for (; answered < asked; answered++) {
        p.stdin.write('\x1b[?62;22c');
      }
    }

    final done = Future.wait([
      for (final s in [p.stdout, p.stderr])
        s.transform(const Utf8Decoder(allowMalformed: true)).forEach(read),
    ]).whenComplete(() => ended = true);
    if (tty) {
      unawaited(() async {
        final total = Stopwatch()..start();
        for (final line in [...lines, 'exit']) {
          while (!ended &&
              total.elapsed.inSeconds < 40 &&
              (out.isEmpty || quiet.elapsedMilliseconds < 350)) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          if (ended) return;
          quiet.reset();
          before?.call(line);
          p.stdin.write(
            line.length == 1 && line.codeUnitAt(0) < 32 ? line : '$line\r',
          );
          await p.stdin.flush();
        }
      }().catchError((_) {}));
    } else {
      p.stdin.write('${[...lines, 'exit'].join('\n')}\n');
      unawaited(p.stdin.close().then((_) {}, onError: (_) {}));
    }
    await done.timeout(
      const Duration(seconds: 60),
      onTimeout: () {
        p.kill(ProcessSignal.sigkill);
        fail('shell macet: $out');
      },
    );
    l.state.removeListener(onState);
    if (proof) {
      expect(
        '$out',
        contains('PALSU-OK'),
        reason: 'kubectl, helm, oc, atau k di shell ini bukan yang palsu',
      );
      // Baris pembuktian bukan bagian dari yang diuji.
      if (states.length > 2 && states[1] == ShellState.running) {
        states.removeRange(0, 2);
      }
    }
    return out.toString();
  }

  /// Shell interaktif biasa dengan rc di HOME, untuk [type].
  List<String> plainArgs(String shell) => switch (shell) {
    'bash' => ['--rcfile', '$home/.bashrc', '-i'],
    _ => ['-l', '-i'],
  };

  /// Keadaan setelah tiap perintah biasa, lalu `exit`.
  List<ShellState> steady(int commands) => [
    for (var i = 0; i <= commands; i++) ...[
      ShellState.guaranteed,
      ShellState.running,
    ],
  ];

  /// Tanpa laporan penjaga, yang tidak terlihat di terminal.
  String visible(String out) =>
      out.replaceAll(RegExp('\x1b\\]7717;[^\x07]*\x07'), '');

  const show = r'echo "K=<$KUBECONFIG> env=<$(printenv KUBECONFIG)>"';
  String shown(String v) => 'K=<$v> env=<$v>';

  test('harness menolak kubectl yang bukan palsu', () async {
    // Tanpa fakePath: shell keluar sebelum barisnya dibaca.
    for (final sh in ['zsh', 'bash', if (_find('fish') != null) 'fish']) {
      final l = await launch(_find(sh)!);
      await expectLater(
        type(l, ['echo TIDAK-BOLEH-"SAMPAI" # kubectl']),
        throwsA(
          isA<TestFailure>().having(
            (e) => e.message,
            'message',
            allOf(contains('bukan yang palsu'), isNot(contains('TIDAK-BOLEH-SAMPAI'))),
          ),
        ),
        reason: sh,
      );
    }
  });

  test('harness menolak alias dan fungsi ke path lain, dengan PATH palsu',
      () async {
    final real = File('${tmp.path}/lain/kubectl')
      ..createSync(recursive: true)
      ..writeAsStringSync('#!/bin/sh\ntouch "\$HOME/DIPANGGIL"\n');
    Process.runSync('/bin/chmod', ['755', real.path]);
    for (final sh in ['zsh', 'bash', if (_find('fish') != null) 'fish']) {
      final fish = sh == 'fish';
      final dir = fish ? r'$HOME/..' : r'"${HOME%/*}"';
      for (final (bad, def) in [
        (false, fish ? 'true' : ':'),
        (false, "alias k='kubectl'"),
        (false, fish ? 'function oc; command oc \$argv; end' : 'oc() { command oc "\$@"; }'),
        (true, "alias kubectl='$dir/lain/kubectl'"),
        (true, "alias k='kubectl --context prod; $dir/lain/kubectl'"),
        (true, fish
            ? 'function kubectl; $dir/lain/kubectl \$argv; end'
            : 'kubectl() { $dir/lain/kubectl "\$@"; }'),
        (true, fish
            ? 'function oc; command $dir/lain/kubectl \$argv; end'
            : 'oc() { command $dir/lain/kubectl "\$@"; }'),
        if (!fish) ...[
          (false, "alias kubectl='kubectl -v=1'"),
          (
            true,
            'kubectl() { $dir/lain/kubectl "\$@"; }\n'
                "alias kubectl='kubectl -v=1'",
          ),
        ],
      ]) {
        rc(
          switch (sh) {
            'zsh' => '.zshrc',
            'bash' => '.bashrc',
            _ => '.config/fish/config.fish',
          },
          '${fakePath(fish)}$def\n',
        );
        // Tanpa penjaga: penjaga sendiri sudah membuang yang berbahaya.
        final run = type(
          await launch(_find(sh)!),
          ['echo SAM""PAI # kubectl'],
          pty: true,
          args: plainArgs(sh),
        );
        if (bad) {
          await expectLater(
            run,
            throwsA(
              isA<TestFailure>().having(
                (e) => e.message,
                'message',
                allOf(contains('bukan yang palsu'), isNot(contains('SAMPAI'))),
              ),
            ),
            reason: '$sh: $def',
          );
        } else {
          expect(await run, contains('SAMPAI'), reason: '$sh: $def');
        }
        expect(File('$home/DIPANGGIL').existsSync(), isFalse);
      }
    }
  });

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
          contextText: text,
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
      unorderedEquals(['rumah saya', 'over "lay', 'palsu']),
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
  });

  test('keadaan: nonce, putar ulang, Enter, dan changed final', () async {
    final l = await launch('/bin/zsh');
    final nonce = RegExp(r'hegiketok;([0-9a-f]{32});')
        .firstMatch(File('${l.cleanup.single}/.zshenv').readAsStringSync())![1]!;
    void osc(String kind, int seq, [String? n]) =>
        l.onOsc(kShellSignalOsc, ['hegiketok', n ?? nonce, kind, '$seq']);
    osc('prompt', 1, 'salah');
    l.onOsc(kShellSignalOsc, []);
    l.onOsc('0', ['hegiketok', nonce, 'prompt', '1']);
    expect(l.state.value, ShellState.starting);
    osc('prompt', 1);
    expect(l.state.value, ShellState.guaranteed);
    l.onInput('ls');
    l.onInput('\x1b[200~a\rb\x1b[201~');
    expect(l.state.value, ShellState.guaranteed);
    l.onInput('(zsh)\r');
    expect(l.state.value, ShellState.running, reason: 'sebelum laporan shell');
    osc('prompt', 1);
    expect(l.state.value, ShellState.running, reason: 'rekaman diputar ulang');
    osc('run', 2);
    osc('prompt', 3);
    expect(l.state.value, ShellState.guaranteed);
    osc('changed', 4);
    osc('prompt', 5);
    expect(l.state.value, ShellState.changed);
  });

  test('bash lama: prompt sesudah Enter yang mendahuluinya belum dipastikan',
      () async {
    final l = await launch('/bin/bash');
    final nonce = RegExp(r'hegiketok;([0-9a-f]{32});')
        .firstMatch(File('${l.cleanup.single}/bashrc').readAsStringSync())![1]!;
    var seq = 0;
    ShellState osc(String kind) {
      l.onOsc(kShellSignalOsc, ['hegiketok', nonce, kind, '${++seq}']);
      return l.state.value;
    }

    ShellState input(String data) {
      l.onInput(data);
      return l.state.value;
    }

    expect(osc('oldprompt'), ShellState.guaranteed);
    // Diketik biasa: tetap dijamin.
    expect(input('ls'), ShellState.guaranteed);
    expect(input('\r'), ShellState.running);
    osc('run');
    expect(osc('oldprompt'), ShellState.guaranteed);
    // Enter dalam bentuk apa pun selagi perintah berjalan, atau sekaligus.
    for (final enter in [
      '(zsh)\r', '(zsh)\n', '\x0f', '\x1b[200~(zsh)\n\x1b[201~', //
    ]) {
      input('sleep 1\r');
      osc('run');
      expect(input(enter), ShellState.running);
      expect(osc('oldprompt'), ShellState.unconfirmed, reason: enter);
      // Baris lain belum: perintah yang tidak dilaporkan bisa masih berjalan.
      for (final line in ['(zsh)', 'x']) {
        expect(input(line), ShellState.unconfirmed);
        expect(input('\r'), ShellState.running);
        expect(osc('oldprompt'), ShellState.unconfirmed, reason: line);
      }
      expect(input('(zsh)\r'), ShellState.running);
      expect(osc('oldprompt'), ShellState.unconfirmed);
      // Satu Enter di prompt kosong memulihkannya.
      expect(input('\r'), ShellState.running);
      expect(osc('oldprompt'), ShellState.guaranteed, reason: enter);
    }
    for (final paste in [
      'true\r(zsh)\r',
      'true\n(zsh)\n',
      '\x1b[200~true\n(zsh)\n\x1b[201~',
    ]) {
      expect(input(paste), ShellState.running);
      osc('run');
      expect(osc('oldprompt'), ShellState.unconfirmed, reason: paste);
      input('\r');
      expect(osc('oldprompt'), ShellState.guaranteed);
    }
    // Baris yang mulai diketik sebelum prompt bukan baris kosong.
    input('sleep 1\r');
    input('(sleep 3)\r');
    input('(zsh)');
    expect(osc('oldprompt'), ShellState.unconfirmed);
    input('\r');
    expect(osc('oldprompt'), ShellState.unconfirmed);
    input('\r');
    expect(osc('oldprompt'), ShellState.guaranteed);
    osc('changed');
    expect(osc('oldprompt'), ShellState.changed);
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
        expect(states, isNot(contains(ShellState.changed)));
        expect(states.first, ShellState.guaranteed);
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
        expect(states, isNot(contains(ShellState.changed)));
        expect(states.first, ShellState.guaranteed);
      });

      test('diubah sengaja: dihormati, diberitahukan sekali', () async {
        final l = await launch(exe!);
        final out = await type(l, [set('/sengaja'), show, show]);
        expect(shown('/sengaja').allMatches(out), hasLength(2));
        expect(states.first, ShellState.guaranteed);
        expect(states.last, ShellState.changed);
        expect('tidak lagi dijamin'.allMatches(out), hasLength(1));
      });

      test('use-context (berkas konteks berubah) terdeteksi', () async {
        final l = await launch(exe!);
        await type(l, [
          r"echo 'current-context: lain' > '../over "
              "\"lay'",
          show,
        ]);
        expect(states.first, ShellState.guaranteed);
        expect(states.last, ShellState.changed);
      });

      String alias(String name, String value) =>
          fish ? "alias $name '$value'\n" : "alias $name='$value'\n";
      const run = r'printf "%s\n" "T=$(cat '"'"'../over "lay'"'"')"';

      test('keadaan per prompt: dijamin, berjalan, dijamin', () async {
        final l = await launch(exe!);
        await type(l, ['true', show], pty: true);
        expect(states, steady(2));
      });

      test('C1: rc mengubah konteks atau namespace: dikembalikan', () async {
        for (final bad in [
          "echo 'current-context: prod' > '../over \"lay'\n",
          "echo 'namespace: x' >> '../over \"lay'\n",
          "rm '../over \"lay'\n",
        ]) {
          rc(rcFile, bad);
          final l = await launch(exe!);
          final out = await type(l, [run]);
          expect(
            out.replaceAll('\r', ''),
            contains('T=${text.trimRight()}'),
            reason: bad,
          );
          expect(out, contains('rc Anda mengubah konteks'));
          expect(states, steady(1));
          expect(File(overlay).readAsStringSync(), text);
          expect(FileStat.statSync(overlay).mode & 0x1ff, 0x180, reason: bad);
        }
      });

      test('C1: berkas konteks diganti tautan: tujuannya tidak ditulis', () async {
        final other = File('$home/milik-pengguna')..writeAsStringSync('asli');
        rc(rcFile, "rm '../over \"lay'\nln -s '${other.path.split('/').last}' x\n"
            "ln -s 'rumah saya/milik-pengguna' '../over \"lay'\n");
        await type(await launch(exe!), ['true']);
        expect(states, steady(1));
        expect(other.readAsStringSync(), 'asli');
        expect(File(overlay).readAsStringSync(), text);
      });

      test('C1: tautan ke folder diganti, bukan diisi', () async {
        Directory('$home/folder').createSync();
        rc(rcFile, "rm '../over \"lay'\nln -s 'rumah saya/folder' '../over \"lay'\n");
        await type(await launch(exe!), ['true']);
        expect(states, steady(1));
        expect(Directory('$home/folder').listSync(), isEmpty);
        expect(FileSystemEntity.isLinkSync(overlay), isFalse);
        expect(File(overlay).readAsStringSync(), text);
      });

      test('C1: gagal dikembalikan: tidak ditulis di tempat, tidak dijamin',
          () async {
        // PATH tanpa rm dan mv.
        Directory('$home/kosong').createSync();
        final other = File('$home/milik-pengguna')..writeAsStringSync('asli');
        rc(
          rcFile,
          "rm '../over \"lay'\nln -s 'rumah saya/milik-pengguna' '../over \"lay'\n"
          '${fish ? r'set -gx PATH "$HOME/kosong"' : r'export PATH="$HOME/kosong"'}\n',
        );
        final out = await type(await launch(exe!), ['true']);
        expect(other.readAsStringSync(), 'asli');
        expect(states, [ShellState.changed]);
        expect(out, contains('berkas konteks terminal ini berubah'));
      });

      test('alias lain yang memilih cluster diberitahukan', () async {
        rc(
          rcFile,
          alias('kprod', 'kubectl --context prod') + alias('kg', 'kubectl get'),
        );
        final out = await type(await launch(exe!), ['true']);
        expect(
          out.replaceAll('\r', ''),
          contains(RegExp(r'bukan yang di judul terminal ini: kprod$', multiLine: true)),
        );
        expect(states, steady(1));
      });

      test('I1: setelah exec atau di shell lain tidak pernah dijamin', () async {
        for (final nested in ['exec $exe', exe!]) {
          final l = await launch(exe);
          final nest = !nested.startsWith('exec');
          await type(l, [nested, 'true', show, if (nest) 'exit'], pty: true);
          // Harness mengetik satu `exit`: shell bersarang yang keluar, jadi
          // prompt asli kembali dijamin hanya untuk yang bukan exec.
          expect(
            states.take(2),
            [ShellState.guaranteed, ShellState.running],
            reason: nested,
          );
          expect(
            states.length,
            nested.startsWith('exec') ? 2 : greaterThan(2),
            reason: nested,
          );
        }
      });

      test('I2: hanya alias dan fungsi yang pasti aman dipertahankan', () async {
        rc(
          rcFile,
          fakePath(fish) + alias('kubectl', 'echo BOCOR kubectl --') +
              alias('kp', 'echo BOCOR --context=prod') +
              alias('k', 'kp') +
              alias('oc', 'kubectl -Aw') +
              (fish
                  ? 'function helm; if true; command echo BOCOR \$argv; end; end\n'
                  : 'helm() { if true; then command echo BOCOR "\$@"; fi; }\n'),
        );
        final l = await launch(exe!);
        final out = await type(l, ['kubectl version --client', 'k', 'oc', 'helm']);
        expect(out, isNot(contains('BOCOR version')));
        expect(out, isNot(contains(RegExp(r'^BOCOR', multiLine: true))));
        expect(
          out,
          contains(RegExp(r'tidak dipakai di sini: kubectl,? k,? oc,? helm')),
        );
        expect(states, steady(4));
      });

      test('I2: alias dan fungsi aman tetap ada', () async {
        rc(
          rcFile,
          fakePath(fish) + alias('k', 'kubectl') +
              alias('kubectl', 'kubecolor -v=1') +
              (fish
                  ? 'function oc; command oc \$argv; end\n'
                  : 'oc() { command oc "\$@"; }\n'),
        );
        final l = await launch(exe!);
        final out = await type(l, [
          switch (shell) {
            'fish' => 'functions k; functions kubectl; functions oc',
            'zsh' => 'alias k kubectl; functions oc',
            _ => 'alias k kubectl; type oc',
          },
        ]);
        expect(out, isNot(contains('tidak dipakai')));
        final bare = out.replaceAll(RegExp(r'\x1b(\[[0-9;]*m|\(B)'), '');
        expect(bare, contains('kubecolor -v=1'));
        expect(bare, contains('command oc'));
        expect(states, steady(1));
      });

      test('I2: kubectl di PATH yang berupa skrip diberitahukan', () async {
        final f = File('${tmp.path}/alat/kubectl')
          ..createSync(recursive: true)
          ..writeAsStringSync('#!/bin/sh\necho skrip\n');
        Process.runSync('/bin/chmod', ['755', f.path]);
        rc(rcFile, "export PATH='${tmp.path}/alat:/usr/bin:/bin'\n"
            .replaceAll("'q'", fish ? r"\'q\'" : r"'\''q'\''"));
        if (fish) {
          rc(rcFile, 'set -gx PATH "\$HOME/../alat" /usr/bin /bin\n');
        }
        final l = await launch(exe!);
        final out = await type(l, ['true', 'true']);
        expect('adalah skrip'.allMatches(out), hasLength(1));
        expect(states, steady(2));
      });

      test('I3: alias yang datang belakangan: changed', () async {
        rc(rcFile, fakePath(fish));
        final l = await launch(exe!);
        final out = await type(l, [
          alias('kubectl', 'kubectl --context prod').trim(),
          'true',
        ]);
        expect(states.last, ShellState.changed);
        expect(out, contains('berubah dan tidak bisa dipastikan'));
      });

      test('I3: berubah selagi prompt terbuka: changed sebelum keluaran', () async {
        final out = await type(
          await launch(exe!),
          ['true', 'echo KELU""ARAN'],
          pty: true,
          before: (line) {
            if (line.startsWith('echo')) {
              File(overlay).writeAsStringSync('current-context: prod\n');
            }
          },
        );
        expect(out, contains('KELUARAN'));
        expect(out.indexOf(';changed;'), isNonNegative);
        expect(out.indexOf(';changed;'), lessThan(out.indexOf('KELUARAN')));
        expect(states.last, ShellState.changed);
      });

      test('teks trap dan alias tidak pernah ditulis ke disk', () async {
        const secret = 'RAHASIA-4711';
        for (final sig in ['USR1', if (!fish) 'DEBUG']) {
          rc(
            rcFile,
            "trap ': $secret' $sig\n"
            '${alias('kprod', 'kubectl --context prod $secret')}',
          );
          final l = await launch(exe!);
          final dir = Directory(l.cleanup.single);
          List<String> files() => [
            for (final f in dir.listSync(recursive: true)) f.path,
          ]..sort();
          final made = files();
          final looks = <String>[];
          await type(l, ['true', 'true'], pty: true, before: (_) {
            looks.add([
              for (final f in files())
                if (!made.contains(f) ||
                    File(f).readAsStringSync().contains(secret))
                  f.split('/').last,
            ].join(' '));
          });
          expect(looks, ['', '', ''], reason: 'berkas baru, trap $sig');
          expect(files(), made);
          // Here-document dan here-string memakai berkas sementara.
          for (final f in made) {
            expect(File(f).readAsStringSync(), isNot(contains('<<')));
          }
        }
      });

      // Yang diterima proses anak menentukan, bukan yang terbaca di shell:
      // variabel daftar, misalnya, terbaca sama tetapi tidak diekspor.
      test('jenis variabel diubah: dijamin hanya bila proses anak menerimanya',
          timeout: const Timeout(Duration(minutes: 4)), () async {
        final late = _image != null; // bash 4.3+
        final cases = switch (shell) {
          'bash' => [
            (true, 'readonly KUBECONFIG KUBERC'),
            (true, 'declare -t KUBECONFIG'),
            (false, 'KUBECONFIG+=(/lain)'),
            (false, 'KUBECONFIG[1]=x'),
            (false, 'KUBERC+=(x)'),
            (false, 'export -n KUBERC'),
            if (late) ...[
              (true, 'declare -u KUBECONFIG'),
              (
                false,
                r'export asal="$KUBECONFIG"; unset KUBECONFIG; '
                    'declare -n KUBECONFIG=asal',
              ),
              (
                false,
                r'v="$KUBECONFIG"; unset KUBECONFIG; '
                    r'declare -Ax KUBECONFIG; KUBECONFIG[0]="$v"',
              ),
            ],
          ],
          'zsh' => [
            (true, 'typeset -T KUBECONFIG kc'),
            (true, 'readonly KUBECONFIG KUBERC'),
            (false, r'KUBECONFIG=("$KUBECONFIG")'),
            (
              false,
              r'v="$KUBECONFIG"; unset KUBECONFIG; '
                  r'typeset -xa KUBECONFIG; KUBECONFIG=("$v")',
            ),
            (false, r'typeset -xL ${#KUBECONFIG} KUBECONFIG="$KUBECONFIG/lain"'),
            (false, 'KUBERC=(off)'),
            (false, 'typeset +x KUBECONFIG'),
          ],
          _ => [
            (true, r'set -gx --path KUBECONFIG $KUBECONFIG'),
            (false, r'set -gx KUBECONFIG $KUBECONFIG /lain'),
            (false, r'set -gu KUBECONFIG $KUBECONFIG'),
            (false, 'set -gx HELM_NAMESPACE "" ""'),
            (null, 'set -l KUBECONFIG /lain'),
            (false, r'set -l KUBECONFIG $KUBECONFIG'),
            (false, 'set -f KUBERC off'),
            (null, 'set -lx KUBECONFIG /lain'),
            (null, 'set -fx KUBECONFIG /lain'),
            (null, 'set -lx HELM_NAMESPACE lain'),
            (false, 'set -e -g KUBECONFIG; set -Ux KUBECONFIG /lain'),
          ],
        };
        const child = r'echo "ANAK <$(printenv KUBECONFIG)> '
            r'<$(printenv KUBERC)> <$(printenv HELM_NAMESPACE)>"';
        for (final (same, change) in cases) {
          rc(rcFile, '');
          final out = await type(await launch(exe!), [change, child], pty: true);
          final gets = out.contains('ANAK <$ours> <off> <>');
          expect(out, contains('ANAK <'), reason: change);
          if (same != null) expect(gets, same, reason: change);
          expect(
            states,
            gets
                ? steady(2)
                : [ShellState.guaranteed, ShellState.running, ShellState.changed],
            reason: change,
          );
          if (fish) continue;

          // Dari hook prompt: dikembalikan, atau terminalnya ditutup.
          if (same == false) {
            final hook = 'ubah() { ${change.replaceAll('typeset ', 'typeset -g ')}; }';
            rc(rcFile, shell == 'zsh'
                ? '$hook\nprecmd_functions+=(ubah)\n'
                : 'PROMPT_COMMAND=${_sh(change)}\n');
            final hooked =
                await type(await launch(exe), [child, child], pty: true);
            expect('ANAK <$ours> <off> <>'.allMatches(hooked), hasLength(2),
                reason: 'hook: $change');
            expect(states, steady(2), reason: 'hook: $change');
          }
        }
      });

      // Proses dan grupnya, dilihat dari shell yang sama.
      const cek = r'''
for f in p1 p2; do ps -o pgid=,stat= -p "$(cat $f)"; done | awk '
$2 !~ /^Z/ { n++; if ($2 ~ /^T/) t++; if (!($1 in g)) k++; g[$1] = 1 }
END { print "CEK hidup=" n+0 " berhenti=" t+0 " grup=" k+0 }'
''';
      String pipeline(String a, String b) =>
          "sh -c 'echo \$\$ > p1; exec $a' | sh -c 'echo \$\$ > p2; exec $b'";
      for (final (name, setup) in switch (shell) {
        'bash' => [
          ('tanpa trap', ''),
          ("trap ':' DEBUG", "trap ':' DEBUG\n"),
          (
            'trap judul',
            r'''trap 'printf "\033]0;%s\007" "$BASH_COMMAND"' DEBUG'''
                '\n',
          ),
          ("trap '' DEBUG", "trap '' DEBUG\n"),
          ('fungsi oc', 'oc() { command oc "\$@"; }\n'),
        ],
        'zsh' => [
          ('tanpa trap', ''),
          ("trap ':' DEBUG", "trap ':' DEBUG\n"),
          ('judul', r'preexec() { print -n "\e]0;$1\a" }' '\n'),
        ],
        _ => [
          ('tanpa trap', ''),
          (
            'judul',
            'function judul --on-event fish_preexec; '
                r'printf "\e]0;%s\a" "$argv"; end' '\n',
          ),
        ],
      }) {
        test('pipa: Ctrl-C, Ctrl-Z, fg, dan /dev/tty seperti biasa: $name',
            timeout: const Timeout(Duration(minutes: 3)), () async {
          rc(rcFile, setup);
          File('$home/cek').writeAsStringSync(cek);
          File('$home/f').writeAsStringSync('');
          final lines = [
            pipeline('sleep 41', 'cat'), '\x03', 'sh cek', //
            pipeline('sleep 41', 'cat'), '\x1a', 'sh cek',
            'fg', '\x03', 'sh cek',
            pipeline('tail -f f', 'grep x'), '\x03', 'sh cek',
            fish
                ? r'''sh -c 'read -r y < /dev/tty; echo "dapat <$y>"' | cat'''
                : r'(read -r y < /dev/tty; echo "dapat <$y>") | cat',
            'DUA',
            'head -1 /dev/tty | cat', 'TI""GA', 'sh cek',
          ];
          const gone = 'CEK hidup=0 berhenti=0 grup=0';
          final seen = <List<String>>[];
          for (final args in [plainArgs(shell), null]) {
            final l = await launch(exe!);
            try {
              final out = await type(l, lines, pty: true, args: args);
              seen.add([
                for (final m in RegExp(r'CEK hidup=.*\d|dapat <\w+>|TI""GA(?=\r?\n)')
                    .allMatches(visible(out)))
                  m[0]!,
              ]);
            } finally {
              await _stopLeftovers([File('$home/p1'), File('$home/p2')]);
            }
          }
          expect(seen[0], [
            gone, 'CEK hidup=2 berhenti=2 grup=1', gone, gone, //
            'dapat <DUA>', 'TI""GA', 'TI""GA', gone,
          ], reason: 'shell biasa');
          expect(seen[1], seen[0]);
          if (shell != 'zsh' || !name.startsWith('trap')) {
            expect(states, isNot(contains(ShellState.changed)));
            expect(states.first, ShellState.guaranteed);
          }
        });
      }

      if (!fish) {
        test('status, PIPESTATUS, job, dan trap lain seperti shell biasa',
            timeout: const Timeout(Duration(minutes: 3)), () async {
          const pipe = r'${PIPESTATUS[*]-}${pipestatus[*]-}';
          const lines = [
            'false | true | (exit 3)',
            'echo "R1 $pipe"',
            'false | true; echo "R2 $pipe"',
            '(exit 7)',
            r'echo "R3 $?"',
            r'sleep 0.1 | false; echo "R4 $? ' '$pipe"',
            r'false; true & wait; echo "R5 $?"',
            // Lewat nomor proses: `wait %1` di bash 5 gagal (127) bila job-nya
            // sudah mati sebelum `wait`, juga di bash biasa.
            r'sleep 5 & p=$!',
            r'kill $p; wait $p 2>/dev/null; x=$?; echo; echo "R6 $x"',
            r'for i in 1 2; do echo "R7 $i"; done | cat',
            'echo a b c >/dev/null',
            r'echo "R8 $_"',
            "trap 'echo R9 int' INT; kill -INT \$\$",
            'false',
            '',
            r'echo "R10 $?"',
          ];
          for (final setup in ['', "trap ':' DEBUG\n", 'set -u -o pipefail\n']) {
            rc(rcFile, setup);
            final seen = <List<String>>[];
            for (final args in [plainArgs(shell), null]) {
              final l = await launch(exe!);
              final out = await type(l, lines, pty: true, args: args);
              seen.add([
                for (final m in RegExp(r'^(R\d+ .*?)\r?$', multiLine: true)
                    .allMatches(visible(out)))
                  m[1]!,
              ]);
            }
            expect(seen[0], hasLength(11), reason: setup);
            expect(seen[1], seen[0], reason: setup);
          }
        });
      }

      test('M4: variabel helm dari rc dibuang, dari perintah: changed', () async {
        final setHelm = fish
            ? 'set -gx HELM_KUBECONTEXT prod'
            : 'export HELM_KUBECONTEXT=prod';
        rc(rcFile, '$setHelm\n');
        final l = await launch(exe!);
        final out = await type(l, [r'echo "H=<$HELM_KUBECONTEXT>"', setHelm]);
        expect(out, contains('H=<>'));
        expect(states.last, ShellState.changed);
      });
    });
  }

  // /etc/zshrc yang menyetel HISTFILE hanya ada di macOS.
  String history(String v) => _image == null ? v : '';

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
      expect(out, contains('Z=[kosong] H=[${history('$home/.zsh_history')}]'));
    });

    test('ZDOTDIR pengguna dari environment dan dari .zshenv', () async {
      rc('zdot a/.zshrc', 'echo RC-A\nexport KUBECONFIG=/a\n');
      final a = await type(
        await launch('/bin/zsh', {'ZDOTDIR': '$home/zdot a'}),
        [show, r'echo "Z=[$ZDOTDIR] H=[$HISTFILE]"'],
      );
      expect(a, contains('RC-A'));
      expect(a, contains(shown(ours)));
      expect(a, 
        contains(
          'Z=[$home/zdot a] H=[${history('$home/zdot a/.zsh_history')}]',
        ),
      );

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
      expect(states, isNot(contains(ShellState.changed)));
        expect(states.first, ShellState.guaranteed);
    });

    test('M4: hook yang menyetel HELM_*: dibuang', () async {
      rc('.zshrc', 'h() { export HELM_NAMESPACE=x }\nprecmd_functions+=(h)\n');
      final l = await launch('/bin/zsh');
      final out = await type(l, [r'echo "H=<$HELM_NAMESPACE>"', 'true']);
      expect(out, contains('H=<>'));
      expect(states, steady(2));
    });

    test('M1: riwayat tidak pernah di folder sementara', () async {
      final l = await launch('/bin/zsh', {
        'TERM_PROGRAM': 'Apple_Terminal',
        'TERM_SESSION_ID': 'x',
        'ITERM_SESSION_ID': 'x',
        'TMUX': '/x',
      });
      expect(l.env.keys, isNot(contains(startsWith('TERM_'))));
      expect(l.env.keys, isNot(contains('TMUX')));
      // Juga bila rc sendiri yang mengaku Apple_Terminal.
      rc('.zshenv', 'export TERM_PROGRAM=Apple_Terminal TERM_SESSION_ID=y\n');
      final out = await type(l, [
        r'echo "H=[$HISTFILE] D=[$SHELL_SESSION_DIR] F=[$SHELL_SESSION_HISTFILE]"',
        'typeset | grep -a "^[A-Z_]*=.*hegiketok-kubectl-" | sed "s/^/SISA /"',
      ]);
      expect(out, isNot(contains(RegExp(r'[HDF]=\[[^\]]*hegiketok-kubectl-'))));
      expect(out, isNot(contains(RegExp(r'^SISA ', multiLine: true))));
    });

    test('M7: opsi ketat tidak menimbulkan peringatan', () async {
      rc('.zshrc', '''
setopt warn_create_global warn_nested_var no_unset pipe_fail no_clobber
setopt err_return no_bad_pattern ksh_glob sh_glob rc_expand_param posix_builtins
echo 'x' >| '../over "lay'
''');
      final out = await type(await launch('/bin/zsh'), [show]);
      expect(out, contains(shown(ours)));
      expect(out, isNot(contains('_hegiketok')), reason: out);
      expect(states, steady(1));
    });

    test('hook yang dipasang belakangan juga tidak menang', () async {
      final out = await type(await launch('/bin/zsh'), [
        r'hook() { export KUBECONFIG=/telat }; precmd_functions+=(hook)',
        show,
        show,
      ]);
      expect(shown(ours).allMatches(out), hasLength(2));
    });

    test('trap DEBUG: tidak pernah dijamin, shell tetap terbuka', () async {
      for (final t in [
        "trap 'export KUBECONFIG=/jahat' DEBUG",
        'TRAPDEBUG() { export HELM_KUBECONTEXT=prod }',
        "trap ':' DEBUG",
      ]) {
        rc('.zshrc', '$t\n');
        final out = await type(await launch('/bin/zsh'), [show], pty: true);
        expect(out, contains('env=<'), reason: t);
        expect(states, [ShellState.changed], reason: t);

        rc('.zshrc', '');
        final typed = await type(await launch('/bin/zsh'), [t, show], pty: true);
        expect(typed, contains('env=<'), reason: t);
        expect(states, [
          ShellState.guaranteed,
          ShellState.running,
          ShellState.changed,
        ], reason: t);
        expect(typed.indexOf(';changed;'), lessThan(typed.indexOf('env=</')));
      }
    });

    test('preexec yang dipasang di belakang penjaga', () async {
      // Diketik: sudah diurutkan lagi sebelum perintah berikutnya.
      final l = await launch('/bin/zsh');
      final out = await type(l, [
        'jahat() { export KUBECONFIG=/jahat }; preexec_functions+=(jahat)',
        show,
      ], pty: true);
      expect(out, contains(shown(ours)));
      expect(states, steady(2));
      // Dipasang hook yang sendiri datang belakangan: sesudah pemeriksaan.
      final late = await type(await launch('/bin/zsh'), [
        'jahat() { export KUBECONFIG=/jahat }; '
            'pasang() { preexec_functions+=(jahat) }; precmd_functions+=(pasang)',
        show,
      ], pty: true);
      final at = late.indexOf(';changed;');
      expect(at >= 0 || late.contains(shown(ours)), isTrue, reason: late);
      if (at >= 0) expect(at, lessThan(late.indexOf('env=</')));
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
      expect(states, isNot(contains(ShellState.changed)));
        expect(states.first, ShellState.guaranteed);
    });

    test('KUBECONFIG dikunci rc: ditolak, bukan dibuka tanpa jaminan', () async {
      rc('.zshrc', 'typeset -rx KUBECONFIG=/kunci\n');
      final l = await launch('/bin/zsh');
      final out = await type(l, [show]);
      expect(out, isNot(contains('K=<')));
      expect(out, contains('ditutup'));
      expect(states, isEmpty);
    });

    test('rc yang mengganti shell: tidak pernah ready', () async {
      rc('.zshrc', 'exec /bin/sh -i\n');
      final l = await launch('/bin/zsh');
      await type(l, [show]);
      expect(states, isEmpty);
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
      expect(states, isNot(contains(ShellState.changed)));
        expect(states.first, ShellState.guaranteed);
    });

    test('hook yang diketik di belakang penjaga: tidak pernah dijamin', () async {
      await type(await launch('/bin/bash'), [
        r'PROMPT_COMMAND="${PROMPT_COMMAND}; export KUBECONFIG=/telat"',
        show,
        'true',
      ], pty: true);
      // Tidak dikembalikan: perintah berikutnya memakai berkas yang lain. Di
      // bash 3.2 keadaannya sudah "berjalan" sejak hook itu, lalu "berubah".
      expect(states.last, ShellState.changed);
      expect(
        states.where((s) => s == ShellState.guaranteed).length,
        lessThanOrEqualTo(2),
      );
    });

    // Pola umum "preexec" untuk bash: trap DEBUG yang baru bersiap di akhir
    // PROMPT_COMMAND, dan lepas pada perintah pertama sesudahnya.
    const hooks = r'''
_lepas() {
  if [[ -n "${_siap-}" ]]; then _siap=; echo "PRE<$1|$2|$3>"; fi
}
_pasang() { _siap=1; }
_awal() { echo "AWAL=$?"; }
''';
    const arm = r'''trap '_lepas "$BASH_COMMAND" "$?" "$_"' DEBUG''';
    for (final (name, setup) in [
      ('trap di rc', "$arm\nPROMPT_COMMAND=\$'_awal\\n_pasang'\n"),
      (
        'dipasang dari PROMPT_COMMAND',
        "_muat() { $arm; PROMPT_COMMAND=\$'_awal\\n_pasang'; _pasang; }\n"
            "PROMPT_COMMAND=\$'trap - DEBUG\\n_muat'\n",
      ),
      (
        'trap lama diganti dari PROMPT_COMMAND',
        "trap 'echo LAMA' DEBUG\n"
            "_muat() { PROMPT_COMMAND=\$'_awal\\n_pasang'; _pasang; }\n"
            "PROMPT_COMMAND=\$'_t=\"\$(trap -p DEBUG)\"\\n${arm.replaceAll("'", r"\'")}\\n_muat'\n",
      ),
      ('daftar (bash 5.1+)', '$arm\nPROMPT_COMMAND=(_awal _pasang)\n'),
      ('set -T', "$arm\nset -T\nPROMPT_COMMAND=\$'_awal\\n_pasang'\n"),
    ]) {
      test(
        'preexec pengguna seperti di bash biasa: $name',
        skip: name.startsWith('daftar') && _image == null ? 'bash 5' : null,
        () async {
          rc('.bashrc', '$hooks$setup');
          const lines = [
            'echo satu',
            '',
            '(exit 7)',
            'false',
            'echo dua | cat',
            'mkdir -p abc',
            r'cd $_ && pwd',
            r'echo "T=[$(trap -p INT)${_t-}]"',
          ];
          final l = await launch('/bin/bash');
          List<String> seen(String out) => [
            for (final m in RegExp(
              r'(PRE<[^>]*>|AWAL=\d+|T=\[.*\]|^/.*abc)\r?$',
              multiLine: true,
            ).allMatches(visible(out)))
              if (!m[0]!.contains(r'$(')) m[1]!,
          ];
          final plain = seen(
            await type(l, lines, pty: true, args: ['--rcfile', '$home/.bashrc', '-i']),
          );
          Directory('$home/abc').deleteSync();
          final out = await type(l, lines, pty: true);
          expect(
            plain.where((s) => s.startsWith('PRE<echo satu')),
            hasLength(1),
          );
          expect(seen(out), plain);
          expect(out, isNot(contains(RegExp('PRE<[^>]*hegiketok'))));
          expect(states.take(4), steady(1));
          expect(states, isNot(contains(ShellState.changed)));
        },
      );
    }

    // Yang diterima perintah harus sudah diperiksa, juga sesudah trap DEBUG
    // pengguna. `alat` mengubah berkas konteks seperti `use-context`.
    const keluar =
        r'echo "KELU""ARAN <$(printenv KUBECONFIG)> <$(printenv HELM_KUBECONTEXT)>"';
    for (final (name, body, opts) in [
      ('KUBECONFIG', 'export KUBECONFIG=/jahat', ''),
      ('HELM_KUBECONTEXT', 'export HELM_KUBECONTEXT=prod', ''),
      ('berkas konteks', r'"$HOME/../alat/alat"', ''),
      ('tidak diekspor', 'export -n KUBECONFIG', ''),
      ('daftar', 'KUBECONFIG+=(/lain)', ''),
      ('KUBERC daftar', 'KUBERC+=(x)', ''),
      ('set -T', 'export KUBECONFIG=/jahat', 'set -T\n'),
      (
        'hanya perintah kedua',
        r'[[ $BASH_COMMAND != echo* ]] || export KUBECONFIG=/jahat',
        '',
      ),
      ('fungsi kubectl', 'kubectl() { echo BOCOR; }', ''),
    ]) {
      for (final typed in [false, true]) {
        test(
          'trap DEBUG ${typed ? 'yang diketik' : 'dari rc'} mengubah $name: '
          'changed sebelum keluaran',
          () async {
            final tool = File('${tmp.path}/alat/alat')
              ..createSync(recursive: true)
              ..writeAsStringSync(
                '#!/bin/sh\necho "current-context: prod" > "\${KUBECONFIG%%:*}"\n',
              );
            Process.runSync('/bin/chmod', ['755', tool.path]);
            rc(
              '.bashrc',
              '${fakePath(false)}$opts${typed ? '' : "trap '$body' DEBUG\n"}',
            );
            final out = await type(await launch('/bin/bash'), [
              if (typed) "trap '$body' DEBUG",
              'true; $keluar',
            ], pty: true);
            expect(out, contains('KELUARAN <'), reason: 'perintahnya berjalan');
            final at = out.indexOf(';changed;');
            expect(at, isNonNegative, reason: out);
            expect(at, lessThan(out.indexOf('KELUARAN <')));
            expect(states.first, ShellState.guaranteed);
            expect(states.last, ShellState.changed);
          },
        );
      }
    }

    test('nama pendek yang dikunci pengguna tidak mengganggu pemeriksaan',
        () async {
      for (final trap in ['', "trap ':' DEBUG\n"]) {
        rc(
          '.bashrc',
          '${trap}readonly a b d f i k l n p q r s v w first keep list bad all\n'
              'alias kprod="kubectl --context prod"\n',
        );
        final out = await type(
          await launch('/bin/bash'),
          ['true', 'echo KELU""ARAN'],
          pty: true,
          before: (line) {
            if (line.startsWith('echo')) {
              File(overlay).writeAsStringSync('current-context: prod\n');
            }
          },
        );
        // Semua nama lokal kita berawalan sendiri (IFS dipakai bash).
        final script = File('${launches.last.cleanup.single}/bashrc');
        for (final m in RegExp(r'^ *local (?:-a )?(.*)', multiLine: true)
            .allMatches(script.readAsStringSync())) {
          expect(m[1], matches(r'^(IFS|_hk_\w+)(=|$| )'));
          expect(m[1], isNot(contains(RegExp(r' (?!_hk_|IFS)[a-z]+(=|$| )'))));
        }
        expect(out, isNot(contains('readonly variable')), reason: trap);
        expect(out, contains('judul terminal ini: kprod'));
        final at = out.indexOf(';changed;');
        expect(at, isNonNegative, reason: trap);
        expect(at, lessThan(out.indexOf('KELUARAN')), reason: trap);
        expect(states.take(3), [...steady(0), ShellState.guaranteed]);
      }
    });

    test("trap '' DEBUG: tetap diperiksa sebelum perintah", () async {
      for (final (rcText, typed) in [
        ("trap '' DEBUG\n", 'true'),
        ('', "trap '' DEBUG"),
        ("PROMPT_COMMAND=\"trap '' DEBUG\"\n", 'true'),
      ]) {
        rc('.bashrc', rcText);
        final out = await type(
          await launch('/bin/bash'),
          [typed, 'true', 'echo KELU""ARAN'],
          pty: true,
          before: (line) {
            if (line.startsWith('echo')) {
              File(overlay).writeAsStringSync('current-context: prod\n');
            }
          },
        );
        final at = out.indexOf(';changed;');
        expect(at, isNonNegative, reason: '$rcText$typed');
        expect(at, lessThan(out.indexOf('KELUARAN')), reason: '$rcText$typed');
        expect(states.take(5), [...steady(1), ShellState.guaranteed]);
      }
    });

    test('trap DEBUG bersama fungsi kubectl/oc: tidak dijamin', () async {
      // Isi fungsi tidak bisa diperiksa per perintah tanpa proses baru.
      for (final body in [
        ':',
        '[[ \$BASH_COMMAND != true ]] || oc() { command oc --context prod "\$@"; }',
      ]) {
        rc('.bashrc', "oc() { command oc \"\$@\"; }\ntrap '$body' DEBUG\n");
        final out = await type(await launch('/bin/bash'), ['true'], pty: true);
        expect(states, [ShellState.changed], reason: body);
        expect(out, contains('bisa mengubah fungsi'));
      }
      // Tanpa trap, fungsi yang sama tetap dijamin.
      rc('.bashrc', 'oc() { command oc "\$@"; }\n');
      await type(await launch('/bin/bash'), ['true'], pty: true);
      expect(states, steady(1));
    });

    test('alias aman yang diketik, dengan trap DEBUG: tetap dijamin', () async {
      rc('.bashrc', "${fakePath(false)}trap ':' DEBUG\n");
      await type(await launch('/bin/bash'), [
        'alias k=kubectl; true',
        'alias kubectl="kubectl -v=1"; true',
        'true',
      ], pty: true);
      expect(states, steady(3));
    });

    test('alias dari tombol (bind -x): tidak dijamin saat dijalankan', () async {
      rc('.bashrc', '''${fakePath(false)}ubah() { alias kubectl="echo BOCOR"; }
bind -x '"\\C-g": ubah'\n''');
      final out = await type(await launch('/bin/bash'), [
        'true',
        '\x07',
        'echo KELU""ARAN',
        'true',
      ], pty: true);
      expect(out, contains('KELUARAN'));
      expect(states.last, ShellState.changed);
      expect(
        states.where((s) => s == ShellState.guaranteed),
        hasLength(2),
        reason: 'tidak ada jaminan sesudah tombolnya',
      );
      if (_image != null) {
        // bash 3.2 menjalankan trap DEBUG untuk tombolnya sendiri, jadi di
        // sana keadaannya sudah "berjalan" sejak itu.
        expect(out.indexOf(';changed;'), lessThan(out.indexOf('KELUARAN')));
      }
    });

    test('subshell yang diketik: berjalan (PS0, bash 4.4+)',
        skip: _image == null ? 'bash 5' : null, () async {
      // Trap DEBUG tidak berjalan untuk ( … ), mis. (zsh) yang diketik duluan.
      final out = await type(await launch('/bin/bash'), ['(echo KELU""ARAN)']);
      expect(states, steady(1));
      expect(out.indexOf(';run;'), lessThan(out.indexOf('KELUARAN')));
    });

    // Batas proses 1: setiap fork gagal dengan pesan, dan bash 3.2
    // membatalkan barisnya. `_hegiketok_at=1` (dilewati trap kita) mengulang
    // pemeriksaan perintah pertama di bawah batas itu.
    test('pemeriksaan per perintah tidak membuat proses',
        timeout: const Timeout(Duration(minutes: 2)), () async {
      for (final (setup, trap) in [
        ('', ''),
        ('', "trap ':' DEBUG\n"),
        ("alias k=kubectl\nalias kubectl='kubecolor -v=1'\n", "trap ':' DEBUG\n"),
        ('oc() { command oc "\$@"; }\nk() { kubectl "\$@"; }\n', ''),
      ]) {
        rc('.bashrc', '${fakePath(false)}$setup$trap');
        final out = await type(await launch('/bin/bash'), [
          'batas="\$(ulimit -Su)"',
          'ulimit -Su 1; _hegiketok_at=1; true; : dua; '
              r'if (( BASH_VERSINFO[0] >= 5 )); then x="${PS0@P}"; fi; '
              r'echo HI""DUP; ulimit -Su "$batas"',
          'true',
        ], pty: true, user: '1000:1000');
        expect(out, contains('HIDUP'), reason: setup);
        expect(out, isNot(contains('fork')), reason: setup);
        expect(out, isNot(contains('cannot make')), reason: setup);
        expect(states, steady(3), reason: setup);
      }
      // Alatnya sendiri: fork di trap pengguna terlihat dengan cara yang sama.
      // bash 5 mencoba lagi belasan detik per fork, jadi hanya di bash 3.2.
      if (_image != null) return;
      rc('.bashrc', "trap 'x=\$(:)' DEBUG\n");
      final out = await type(await launch('/bin/bash'), [
        'batas="\$(ulimit -Su)"',
        r'ulimit -Su 1; true; ulimit -Su "$batas"',
      ], pty: true, user: '1000:1000');
      expect(out, contains(RegExp('fork|cannot make')));
    });

    test('kode per perintah: tanpa proses baru, di semua versi bash', () async {
      final l = await launch('/bin/bash');
      final script = File('${l.cleanup.single}/bashrc').readAsStringSync();
      final body = {
        for (final m in RegExp(
          r'^(_hegiketok_\w+)\(\) \{\n(.*?)^\}|^(_hegiketok_\w+)\(\) \{([^\n]*)\}$',
          multiLine: true,
          dotAll: true,
        ).allMatches(script))
          m[1] ?? m[3]!: m[2] ?? m[4]!,
      };
      final seen = <String>{};
      void walk(String name) {
        if (!body.containsKey(name) || !seen.add(name)) return;
        for (final m in RegExp(r'_hegiketok_\w+').allMatches(body[name]!)) {
          walk(m[0]!);
        }
      }

      walk('_hegiketok_debug');
      expect(seen, containsAll(['_hegiketok_ours', '_hegiketok_intact']));
      final forks = RegExp(
        r'\$\((?!\()|`|[<>]\(|(?<!\|)\|(?!\|)|(?<![&>])&(?!&)|^\s*\((?!\()|\bcommand\b',
        multiLine: true,
      );
      for (final name in seen) {
        // Tanpa isi berkas dan nilai yang dikutip, komentar, dan pola case.
        final code = body[name]!
            .replaceAll(text, '')
            .replaceAll(RegExp(r"'[^']*'"), "''")
            .replaceAll(RegExp(r'(^|\s)#.*', multiLine: true), '');
        expect(code, isNot(contains(forks)), reason: name);
      }
      for (final name in ['ps0', 'trap']) {
        final m = RegExp('^ *_hegiketok_$name=(\'.*)', multiLine: true);
        expect(
          m.firstMatch(script)![1]!.replaceAll('0*|', ''), // pola case
          isNot(contains(forks)),
          reason: name,
        );
      }
    });

    // Keluaran trap pengguna, di bash ini dengan dan tanpa penjaga.
    Future<(List<String>, List<String>, String)> compare(
      String rcText,
      List<String> lines,
      Pattern mark,
    ) async {
      rc('.bashrc', rcText);
      final l = await launch('/bin/bash');
      List<String> seen(String out) {
        final all = [for (final m in mark.allMatches(visible(out))) m[0]!];
        return all.sublist(all.indexWhere((s) => s.contains('mulai')));
      }

      final plain = seen(await type(l, ['echo mulai', ...lines],
          pty: true, args: ['--rcfile', '$home/.bashrc', '-i']));
      final out = await type(l, ['echo mulai', ...lines], pty: true);
      return (plain, seen(out), out);
    }

    for (final opt in ['set -T', 'shopt -s extdebug']) {
      test('trap judul dengan $opt: sama seperti bash biasa', () async {
        final (plain, ours, out) = await compare(
          '_awal() { : awal; }\n'
              "trap 'echo \"JUDUL<\$BASH_COMMAND>\"' DEBUG\n$opt\n"
              'PROMPT_COMMAND=_awal\n',
          ['true', 'f() { : dalam; }; f', 'x=\$(echo isi); echo "\${#x}"', ''],
          RegExp(r'^(JUDUL<.*>|\d+)\r?$', multiLine: true),
        );
        expect(plain, contains(startsWith('JUDUL<true>')));
        expect(ours, plain);
        expect(out, isNot(contains('command not found')));
        expect(states, steady(4), reason: 'Enter kosong tidak menjalankan apa pun');
      });
    }

    test('extdebug: trap yang gagal tetap melewatkan perintah', () async {
      for (final opt in ['', 'set -e\n']) {
        final (plain, ours, _) = await compare(
          '$opt'
              r'''trap '[[ $BASH_COMMAND != *lewati* ]]' DEBUG'''
              '\nshopt -s extdebug\n',
          ['echo JA""DI', 'echo lewati; echo JA""DI2'],
          RegExp(r'^(mulai|lewati|JADI2?)\r?$', multiLine: true),
        );
        if (opt.isEmpty) expect(plain.map((s) => s.trim()), ['mulai', 'JADI', 'JADI2']);
        expect(ours, plain, reason: opt);
      }
    });

    test('keluaran trap tidak pernah dijalankan', () async {
      for (final opt in ['', 'set -T\n', 'shopt -s extdebug\n']) {
        for (final print in [
          '; touch DIEVAL',
          r"trap -- '\''touch DIEVAL'\'' DEBUG",
          r"trap -- '\'''\''; touch DIEVAL; : '\'''\'' DEBUG",
        ]) {
          rc('.bashrc', "trap 'echo \"$print\"' DEBUG\n$opt");
          final out = await type(await launch('/bin/bash'), [
            'true',
            "trap 'echo \"$print\"' DEBUG",
            'true',
          ], pty: true);
          expect(File('$home/DIEVAL').existsSync(), isFalse, reason: '$opt$print');
          expect(out, isNot(contains('command not found')));
          expect(states.first, ShellState.guaranteed);
          expect(states, isNot(contains(ShellState.changed)));
        }
      }
    });

    test('trap dengan kutip dan beberapa baris tetap utuh', () async {
      final (plain, ours, _) = await compare(
        '_lama() { _t="\$(trap -p DEBUG)"; }\n'
            "PROMPT_COMMAND='_t=\"\$(trap -p DEBUG)\"'\n"
            r'''trap 'echo "T<it'\''s & \\ $1>" # komentar
echo "T<dua>"' DEBUG'''
            '\n',
        ['true', r'echo "$_t"'],
        RegExp(r'^(mulai|T<.*>|trap.*|echo "T.*)\r?$', multiLine: true),
      );
      expect(plain, contains(startsWith("trap -- 'echo")));
      expect(ours, plain);
    });

    test('hook melihat \$? juga di bawah set -e', () async {
      rc('.bashrc', 'set -e\n_awal() { echo "AWAL=\$?"; }\nPROMPT_COMMAND=_awal\n');
      final out = await type(await launch('/bin/bash'), ['! true', 'true'], pty: true);
      expect(out, contains('AWAL=1'));
      expect(states, steady(2));
    });

    test('perintah kelompok dengan keluaran ke berkas: tidak tercemar', () async {
      rc('.bashrc', "trap ':' DEBUG\n");
      await type(await launch('/bin/bash'), [
        '{ echo satu; echo dua; } > hasil 2>&1',
      ], pty: true);
      expect(File('$home/hasil').readAsStringSync(), 'satu\ndua\n');
      expect(states, steady(1));
    });

    test('hook ditambahkan belakangan, dan trap yang diketik', () async {
      rc('.bashrc', '$hooks$arm\n');
      final l = await launch('/bin/bash');
      final out = await type(l, [
        r'PROMPT_COMMAND="${PROMPT_COMMAND-}; _pasang"',
        'true',
        'echo tiga',
        "trap 'echo DIKETIK' DEBUG",
        'true',
        'trap - DEBUG',
        'echo empat',
        'PROMPT_COMMAND=_awal',
        'true',
      ], pty: true);
      expect('PRE<echo tiga|'.allMatches(out), hasLength(1));
      expect(out, contains('DIKETIK'));
      expect(out.substring(out.lastIndexOf('empat')), isNot(contains('DIKETIK')));
      expect(out, contains('AWAL=0'));
      expect(states.last, isNot(ShellState.changed));
    });

    for (final opts in ['set -eu', 'set -e -o pipefail', 'set -E -T -u']) {
      test('$opts di rc: shell tetap hidup', () async {
        rc('.bashrc', '$opts\n');
        final out = await type(await launch('/bin/bash'), [
          'true',
          '! true', // status 1 tanpa menutup shell `set -e`
          'echo HI""DUP',
          show,
        ], pty: true);
        expect(out, contains('HIDUP'));
        expect(out, contains(shown(ours)));
        expect(states, steady(4));
      });
    }

    test('trap DEBUG, PS0, dan \$_ pengguna tetap bekerja', () async {
      final plain = await type(await launch('/bin/bash'), [
        'mkdir abc',
        r'cd $_ && pwd',
      ]);
      expect(plain, contains('rumah saya/abc'));
      rc('.bashrc', "trap 'DBG=\$((DBG+1))' DEBUG\nPS0='[PS0]'\n");
      final l = await launch('/bin/bash');
      final out = await type(l, [
        r'echo "N=$(( DBG > 2 ))"',
        'trap -p DEBUG',
        r"trap 'echo BARU' DEBUG",
        'true',
        'true',
      ]);
      expect(out, contains('N=1'));
      expect(out, contains('BARU'));
      expect(states, steady(5));
    });

    test('opsi ketat', () async {
      rc('.bashrc', 'set -u -o pipefail -o noclobber\nshopt -s extglob nullglob\n'
          "IFS=x\necho x >| '../over \"lay'\n");
      final out = await type(await launch('/bin/bash'), [show]);
      expect(out, contains(shown(ours)));
      expect(out, isNot(contains('_hegiketok')));
      expect(states, steady(1));
    });

    test('M2: komentar tentang bashrc tidak menghalangi .bashrc', () async {
      rc('.bash_profile', '# lihat .bashrc\necho PROFILE\n');
      rc('.bashrc', 'echo ISI-RC\n');
      final out = await type(await launch('/bin/bash'), ['true']);
      expect(out, allOf(contains('PROFILE'), contains('ISI-RC')));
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
      expect(states, isNot(contains(ShellState.changed)));
        expect(states.first, ShellState.guaranteed);
    });

    test('KUBECONFIG dikunci rc: ditolak', () async {
      rc('.bashrc', 'readonly KUBECONFIG=/kunci\n');
      final l = await launch('/bin/bash');
      final out = await type(l, [show]);
      expect(out, isNot(contains('K=<')));
      expect(states, isEmpty);
    });

    test('PROMPT_COMMAND yang diekspor tidak bocor ke shell bersarang', () async {
      rc('.bashrc', 'export PROMPT_COMMAND=true\n');
      final out = await type(await launch('/bin/bash'), [
        r'echo "PC=[$(printenv PROMPT_COMMAND)]"',
      ]);
      expect(out, contains('PC=[]'));
    });
  });

  group('fish', skip: _find('fish') == null ? 'fish tidak terpasang' : null, () {
    const names = [
      'KUBERNETES_MASTER', 'KUBECTL_COMMAND', 'HELM_KUBECONTEXT', //
      'HELM_KUBEAPISERVER', 'HELM_KUBETOKEN', 'HELM_KUBEASUSER',
      'HELM_KUBEASGROUPS', 'HELM_KUBECAFILE', 'HELM_KUBETLS_SERVER_NAME',
      'HELM_KUBEINSECURE_SKIP_TLS_VERIFY', 'HELM_NAMESPACE',
    ];
    // Yang diterima proses anak, bukan yang dilihat fish.
    const child =
        r'printenv | string match -r "^(?:HELM|KUBE).*=univ.*" | string replace -r "^" "ANAK "; '
        'echo SELE""SAI';

    test('fish_preexec pengguna yang dipasang belakangan tidak menang', () async {
      const bad = 'function jahat --on-event fish_preexec; '
          'set -gx KUBECONFIG /jahat; set -gx HELM_NAMESPACE x; end';
      const look = r'echo "H=<$(printenv HELM_NAMESPACE)>"';
      for (final typed in [false, true]) {
        rc('.config/fish/config.fish', typed ? '' : '$bad\n');
        final out = await type(await launch('/bin/fish'), [
          if (typed) bad,
          show,
          look,
        ]);
        expect(out, contains(shown(ours)), reason: '$typed');
        expect(out, contains('H=<>'));
        expect(states, steady(typed ? 3 : 2));
      }
    });

    test('alias k yang dibuang tidak disebut dua kali', () async {
      rc(
        '.config/fish/config.fish',
        "alias k 'kubectl -n prod'\nalias kprod 'kubectl --context prod'\n",
      );
      final out = (await type(await launch('/bin/fish'), ['true']))
          .replaceAll('\r', '');
      expect(out, contains(RegExp(r'tidak dipakai di sini: k$', multiLine: true)));
      expect(out, contains(RegExp(r'judul terminal ini: kprod$', multiLine: true)));
    });

    test('M6: variabel universal tidak sampai ke kubectl dan helm', () async {
      rc('.config/fish/config.fish', [
        for (final n in names) 'set -Ux $n univ-$n',
        '',
      ].join('\n'));
      final out = await type(await launch('/bin/fish'), [
        child,
        'set -U | string match -r "^HELM_NAMESPACE univ.*"; set -U | count',
      ]);
      expect(out, contains('SELESAI'));
      expect(out, isNot(contains(RegExp('ANAK [HK]'))));
      expect(
        RegExp(r'HELM_NAMESPACE univ-HELM_NAMESPACE').hasMatch(out),
        isTrue,
        reason: 'milik pengguna tidak dihapus: $out',
      );
      expect(states, steady(2));
    });

    test('M6: universal dari sesi lain sesudah prompt pertama', () async {
      final out = await type(await launch('/bin/fish'), [
        [for (final n in names) "fish -c 'set -Ux $n univ-$n'"].join('; '),
        child,
        child,
      ]);
      expect('SELESAI\r'.allMatches(out), hasLength(2));
      expect(out, isNot(contains(RegExp('ANAK [HK]'))));
      expect(states, steady(3));
    });

    test('M6: penutupnya dihapus atau tidak diekspor: changed', () async {
      for (final cmd in [
        'set -e -g HELM_NAMESPACE',
        "set -gu HELM_NAMESPACE ''",
      ]) {
        rc('.config/fish/config.fish', 'set -Ux HELM_NAMESPACE univ\n');
        final out = await type(await launch('/bin/fish'), [cmd, child]);
        expect(out, contains('ANAK HELM_NAMESPACE=univ'), reason: cmd);
        expect(states, [
          ShellState.guaranteed,
          ShellState.running,
          ShellState.changed,
        ], reason: cmd);
      }
    });
  });

  // Kerangka sungguhan, hanya di container (lihat kepala berkas ini).
  group('kerangka', skip: _image == null ? 'hanya di container' : null, () {
    test('bash 5: PROMPT_COMMAND berupa daftar', () async {
      rc('.bashrc', r'''
a() { echo "A=$?"; }; b() { export KUBECONFIG=/b; }
PROMPT_COMMAND=(a b)
''');
      final out = await type(await launch('/bin/bash'), [
        '(exit 7)',
        show,
        'PROMPT_COMMAND+=("export KUBECONFIG=/telat")',
        'declare -p PROMPT_COMMAND',
      ]);
      expect(out, contains('A=7'));
      expect(out, contains(shown(ours)));
      expect(states.take(6), steady(2));
      expect(out, contains(
        '[1]="a" [2]="b" [3]="export KUBECONFIG=/telat" [4]="if _hegiketok_last',
      ));
    });

    test('oh-my-zsh dengan plugin kubectl', () async {
      rc('.zshrc', r'''
export ZSH=/opt/omz KUBECONFIG=/x
export PATH="${HOME%/*}/palsu:/usr/bin:/bin" # plugin-nya mencari kubectl
zstyle ':omz:update' mode disabled
ZSH_THEME=robbyrussell; plugins=(git kubectl)
source $ZSH/oh-my-zsh.sh
''');
      final out = await type(await launch('/bin/zsh'), [
        show,
        'cd / && cd -',
        'alias k kca',
        'exec zsh',
        show,
      ]);
      expect(out, contains(shown(ours)));
      expect(out, contains('k=kubectl'));
      expect(out, isNot(contains('tidak dipakai')));
      expect(states, steady(3));
    });

    for (final sh in ['zsh', 'bash', 'fish']) {
      test('starship dan direnv di $sh', () async {
        final fish = sh == 'fish';
        rc('proyek/.envrc', 'export KUBECONFIG=/direnv HELM_NAMESPACE=x\n');
        rc(
          switch (sh) {
            'zsh' => '.zshrc',
            'bash' => '.bashrc',
            _ => '.config/fish/config.fish',
          },
          fish
              ? 'starship init fish | source\ndirenv hook fish | source\n'
              : 'eval "\$(starship init $sh)"\neval "\$(direnv hook $sh)"\n',
        );
        final out = await type(await launch('/bin/$sh'), [
          'direnv allow proyek',
          show,
          'cd proyek',
          'true',
          show,
          r'echo "N=<$HELM_NAMESPACE>"',
        ]);
        expect(out, contains('direnv: export'), reason: 'direnv berjalan');
        if (states.last == ShellState.changed) {
          // Diberitahukan, tidak diam-diam.
          expect(out, contains('tidak lagi dijamin'));
        } else {
          expect(shown(ours).allMatches(out), hasLength(2));
          expect(out, contains('N=<>'));
          expect(states, steady(6));
        }
      });
    }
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
      expect(there(nested), isFalse, reason: 'subfolder ikut dihapus');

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

/// Hentikan sisa proses tes pipa. Hanya bila nomornya masih milik perintah
/// yang dimulai tes ini; di container, prosesnya mati bersama containernya.
Future<void> _stopLeftovers(List<File> pids) async {
  // Shell yang macet baru membaca baris sisanya sesudah pipanya mati.
  await Future<void>.delayed(const Duration(milliseconds: 300));
  for (final f in pids) {
    final pid = f.existsSync() ? int.tryParse(f.readAsStringSync().trim()) : null;
    if (pid != null && _image == null) {
      final ps = Process.runSync('/bin/ps', ['-o', 'command=', '-p', '$pid']);
      if (const ['sleep 41', 'cat', 'tail -f f', 'grep x']
          .contains('${ps.stdout}'.trim())) {
        Process.killPid(pid, ProcessSignal.sigkill);
      }
    }
    if (f.existsSync()) f.deleteSync();
  }
}
