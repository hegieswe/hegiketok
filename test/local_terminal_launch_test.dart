// Keluaran shell yang disiapkan app (terminal kubectl) sampai ke xterm.
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/terminal/local_terminal_session.dart';

import 'support/fake_kubectl_terminal.dart';

void main() {
  late FakePty pty;
  late List<String> osc;
  late LocalTerminalSession session;

  setUp(() {
    osc = [];
    session = LocalTerminalSession(
      launch: LocalLaunch(
        executable: '/bin/zsh',
        arguments: const [],
        environment: const {},
        start:
            (
              exe, {
              arguments = const [],
              workingDirectory,
              environment,
              rows = 25,
              columns = 80,
              ackRead = false,
            }) => pty = FakePty(exe, arguments, environment!, null),
        onInput: (_) => true,
        onOsc: (code, args) => osc.add('$code ${args.join(' ')}'),
        onExit: (_, _) {},
      ),
    )..start();
    session.terminal.resize(80, 24);
  });
  tearDown(() => session.dispose());

  String screen() => session.terminal.buffer.getText();
  Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

  test('satu baris log tidak bisa membekukan app atau mengubah ukuran layar',
      () async {
    final w = Stopwatch()..start();
    pty.out('a\x1b[4000000b\x1b[8;5;5t');
    pty.out('\r\nsesudahnya');
    await wait(50);
    expect(w.elapsedMilliseconds, lessThan(400));
    expect(screen(), contains('sesudahnya'));
    expect(session.terminal.viewWidth, 80);
  });

  test('keluaran deras digambar sepotong-sepotong, berurutan', () async {
    pty.out([for (var i = 0; i < 60000; i++) 'baris $i\r\n'].join());
    var turns = 0;
    final w = Stopwatch()..start();
    while (!screen().contains('baris 59999')) {
      if (w.elapsed.inSeconds > 20) fail('tidak selesai');
      turns++;
      await wait(1);
    }
    expect(turns, greaterThan(3));
    expect(screen(), contains('baris 59998\nbaris 59999'));
  });

  test('laporan penjaga shell tetap sampai, juga bila terpotong', () async {
    pty.out('x\x1b]7717;hegiketok;n1;prompt;3\x07');
    pty.out('\x1b]7717;hegi');
    await wait(20);
    pty.out('ketok;n1;run;4');
    await wait(20);
    pty.out('\x07y');
    await wait(20);
    expect(osc, ['7717 hegiketok n1 prompt 3', '7717 hegiketok n1 run 4']);
    expect(screen(), contains('xy'));
  });

  test('OSC yang tidak ditutup tidak menelan teks selamanya', () async {
    pty.out('\x1b]0;judul tanpa penutup');
    await wait(50);
    expect(screen(), isNot(contains('judul')));
    await wait(2300);
    expect(screen(), contains('judul tanpa penutup'));
  });

  test('yang tertahan tampil saat shell-nya selesai', () async {
    pty.out('\x1b]0;pesan terakhir');
    await wait(20);
    await pty.closeOutput();
    await wait(20);
    expect(screen(), contains('pesan terakhir'));
  });
}
