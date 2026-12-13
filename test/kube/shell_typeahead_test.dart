// bash lama dan shell bersarang yang diketik mendahului prompt: PTY, shell,
// dan sesi terminal sungguhan; HOME dan rc buatan. Tidak ada kubectl.
import 'dart:io';

import 'package:flutter_pty/flutter_pty.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/kube/kubectl_terminal.dart';
import 'package:nexus_term/src/features/terminal/local_terminal_session.dart';
import 'package:nexus_term/src/kube/shell_launch.dart';

import '../support/real_pty.dart';
import '../support/temp_dir.dart';

void main() {
  String? skip;
  setUpAll(() async {
    skip = await loadRealPty();
    if (skip != null) return;
    final r = await Process.run('/bin/bash', [
      '-c',
      r'echo $(( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] ))',
    ]);
    if (int.parse('${r.stdout}'.trim()) >= 404) skip = 'butuh bash lama';
  });

  late Directory tmp;
  late ShellLaunch launch;
  late LocalTerminalSession session;

  Future<void> start() async {
    tmp = Directory.systemTemp.createTempSync('hegi-ahead');
    final home = Directory('${tmp.path}/home')..createSync();
    // /etc/profile tidak boleh menaruh apa pun di PATH tes ini.
    File('${home.path}/.bashrc').writeAsStringSync('PATH=/usr/bin:/bin\n');
    final overlay = File('${tmp.path}/o.yaml')..writeAsStringSync('x: 1\n');
    launch = await kubectlShell(
      shell: '/bin/bash',
      kubeconfigEnv: overlay.path,
      home: home.path,
      contextText: 'x: 1\n',
      environment: const {
        'PATH': '/usr/bin:/bin',
        'TERM': 'xterm-256color',
        'BASH_SILENCE_DEPRECATION_WARNING': '1',
      },
      base: tmp,
    );
    session = LocalTerminalSession(
      launch: LocalLaunch(
        executable: launch.executable,
        arguments: launch.args,
        environment: launch.env,
        start: Pty.start,
        onInput: (data) {
          launch.onInput(data);
          return true;
        },
        onOsc: launch.onOsc,
        onExit: (_, _) {},
      ),
    )..start();
    session.terminal.resize(80, 24);
  }

  Future<void> stop() => thenDelete(tmp, () async {
    await session.close(grace: const Duration(seconds: 5));
    await launch.dispose();
  });

  Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));
  Future<void> until(ShellState s) async {
    final w = Stopwatch()..start();
    while (launch.state.value != s) {
      if (w.elapsed.inSeconds > 10) fail('${launch.state.value}, bukan $s');
      await wait(10);
    }
  }

  String screen() => session.terminal.buffer.getText();
  const nested = '(/bin/bash --norc -i)\r';

  /// Shell bersarang benar-benar terbuka, dan tidak pernah tampil dijamin.
  Future<void> expectNested() async {
    final w = Stopwatch()..start();
    while (!screen().contains('bash-3.2')) {
      if (w.elapsed.inSeconds > 10) fail('shell bersarang tidak terbuka');
      await wait(10);
    }
    for (final line in ['', 'echo di-dalam\r', '\r']) {
      session.writeInput(line);
      await wait(250);
      expect(launch.state.value, isNot(ShellState.guaranteed));
    }
    expect(screen(), contains('di-dalam'));
  }

  for (final (name, steps) in [
    ('diketik di prompt', [nested]),
    ('diketik lebih dulu', ['sleep 1\r', nested]),
    ('dua baris lebih dulu', ['sleep 1\r', 'true\r', nested]),
    ('ditempel sekaligus', ['true\r$nested']),
    ('ditempel dengan LF', ['true\n(/bin/bash --norc -i)\n']),
  ]) {
    test('shell bersarang $name tidak pernah dijamin', () async {
      if (skip != null) return markTestSkipped(skip!);
      await start();
      try {
        await until(ShellState.guaranteed);
        for (final s in steps) {
          session.writeInput(s);
          await wait(100);
        }
        await expectNested();
        session.writeInput('exit\r');
        await until(ShellState.unconfirmed);
        session.writeInput('\r');
        await until(ShellState.guaranteed);
      } finally {
        await stop();
      }
    });
  }

  for (final (name, early, late) in [
    ('diketik selagi ( … ) berjalan', '', nested),
    ('mulai diketik sebelum prompt', '(/bin/bash --norc -i)', '\r'),
  ]) {
    test('shell bersarang $name tanpa dilaporkan tidak pernah dijamin',
        () async {
      if (skip != null) return markTestSkipped(skip!);
      await start();
      try {
        await until(ShellState.guaranteed);
        session.writeInput('sleep 1\r');
        await wait(100);
        session.writeInput('(sleep 2)\r$early');
        await until(ShellState.unconfirmed);
        await wait(300);
        session.writeInput(late);
        await expectNested();
        session.writeInput('exit\r');
        await until(ShellState.unconfirmed);
        session.writeInput('\r');
        await until(ShellState.guaranteed);
      } finally {
        await stop();
      }
    });
  }

  test('pemakaian biasa tetap dijamin, dan pager tidak menyangkutkannya',
      () async {
    if (skip != null) return markTestSkipped(skip!);
    await start();
    try {
      await until(ShellState.guaranteed);
      for (final line in ['true\r', 'sleep 0.2\r', '\r']) {
        session.writeInput(line);
        expect(launch.state.value, ShellState.running);
        await until(ShellState.guaranteed);
      }
      session.writeInput('cat\r');
      await wait(200);
      session.writeInput('a\rb\r');
      await wait(100);
      session.writeInput('\x04');
      await until(ShellState.unconfirmed);
      // Ctrl-D tadi bisa saja masih di baris ini, jadi Enter kedua diperlukan.
      session.writeInput('\r');
      await until(ShellState.unconfirmed);
      session.writeInput('\r');
      await until(ShellState.guaranteed);
    } finally {
      await stop();
    }
  });

  test('yang dikirim tanpa bertanya muat di antrean program yang tidak membaca',
      () async {
    if (skip != null) return markTestSkipped(skip!);
    await start();
    try {
      await until(ShellState.guaranteed);
      session.writeInput('sleep 3\r');
      await wait(300);
      final w = Stopwatch()..start();
      session.writeInput('abcdefg\r' * (KubectlTerminalItem.pasteRoom ~/ 8));
      // Memblokir sampai sleep selesai bila tidak muat.
      expect(w.elapsedMilliseconds, lessThan(1000));
    } finally {
      await stop();
    }
  });
}
