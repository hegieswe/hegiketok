// Terminal lokal biasa: keluaran shell lewat saringan yang sama dengan
// terminal kubectl dan shell container. PTY-nya tiruan; tidak ada shell yang
// dijalankan.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/terminal/local_terminal_session.dart';

import 'support/fake_kubectl_terminal.dart';
import 'support/terminal_output_cases.dart';

/// Seperti PTY sungguhan: sinyal ke shell yang sudah berhenti tidak apa-apa,
/// tetapi semuanya dicatat di [sent]: pid shell yang sudah berhenti bisa
/// dipakai ulang proses lain milik pengguna.
class _Pty extends FakePty {
  _Pty(super.executable, super.arguments, super.environment, super.wd);

  final sent = <ProcessSignal>[];
  final resized = <(int, int)>[];

  @override
  void resize(int rows, int cols) => resized.add((rows, cols));

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    sent.add(signal);
    return !dead && super.kill(signal);
  }

  /// Seperti shell yang keluar karena SIGHUP sesudah memprosesnya, tidak
  /// seketika di dalam `kill`.
  bool lateHup = false;
  @override
  bool get stubborn => lateHup || super.stubborn;
}

void main() {
  late FakePty pty;
  late LocalTerminalSession session;

  setUp(() {
    session = LocalTerminalSession(
      startPty:
          (
            exe, {
            arguments = const [],
            workingDirectory,
            environment,
            rows = 25,
            columns = 80,
            ackRead = false,
          }) => pty = _Pty(exe, arguments, environment!, workingDirectory),
    )..start();
    session.terminal.resize(80, 24);
  });
  tearDown(() => session.dispose());

  test('shell biasa dimulai dengan TERM xterm-256color', () {
    expect(pty.environment['TERM'], 'xterm-256color');
    expect(pty.executable, Platform.environment['SHELL'] ?? '/bin/zsh');
  });

  terminalOutputTests(
    terminal: () => session.terminal,
    feed: (bytes) => pty.outBytes(bytes),
    settle: () => settleTerminal(session.terminal),
  );

  test('keluaran deras digambar sepotong-sepotong, berurutan', () async {
    pty.out([for (var i = 0; i < 60000; i++) 'baris $i\r\n'].join());
    var turns = 0;
    final w = Stopwatch()..start();
    while (!session.terminal.buffer.getText().contains('baris 59999')) {
      if (w.elapsed.inSeconds > 20) fail('tidak selesai');
      turns++;
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(turns, greaterThan(3));
    expect(
      session.terminal.buffer.getText(),
      contains('baris 59998\nbaris 59999'),
    );
  });

  test('pesan akhir sesi tampil sesudah sisa keluarannya', () async {
    pty.out('keluaran terakhir\r\n');
    pty.exit(3);
    await pty.closeOutput();
    await settleTerminal(session.terminal);
    final text = session.terminal.buffer.getText();
    expect(text, contains('keluaran terakhir'));
    expect(text, contains('[sesi berakhir — kode 3]'));
    expect(
      text.indexOf('keluaran terakhir'),
      lessThan(text.indexOf('[sesi berakhir')),
    );
  });

  test('teks OSC yang tertahan tampil sebelum pesan akhir sesi', () async {
    // Mis. `cat` berkas biner yang dihentikan di tengah urutan escape.
    pty.out('\x1b]0;sisa tanpa penutup');
    pty.exit(1);
    await pty.closeOutput();
    await settleTerminal(session.terminal);
    final text = session.terminal.buffer.getText();
    expect(text, contains('sisa tanpa penutup'));
    expect(text, contains('[sesi berakhir — kode 1]'));
    expect(
      text.indexOf('sisa tanpa penutup'),
      lessThan(text.indexOf('[sesi berakhir')),
    );
  });

  group('sinyal hanya ke shell yang masih hidup', () {
    test('shell sudah keluar: menutup tab tidak mengirim sinyal apa pun',
        () async {
      pty.exit(0);
      await pty.closeOutput();
      await settleTerminal(session.terminal);
      await session.close(grace: const Duration(milliseconds: 50));
      expect((pty as _Pty).sent, isEmpty);
    });

    test('shell keluar karena SIGHUP: tidak ada SIGKILL sesudahnya', () async {
      await session.close(grace: const Duration(milliseconds: 200));
      expect((pty as _Pty).sent, [ProcessSignal.sighup]);
    });

    test('shell keluar sesudah SIGHUP, sebelum tenggangnya habis: tidak ada '
        'SIGKILL', () async {
      final p = pty as _Pty..lateHup = true;
      final closing = session.close(grace: const Duration(milliseconds: 300));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      p.exit(-1);
      await closing;
      expect(p.sent, [ProcessSignal.sighup]);
    });
  });

  test('ukuran baru sesudah ditutup tidak sampai ke PTY', () async {
    final p = pty as _Pty;
    session.terminal.resize(100, 30);
    expect(p.resized, [(30, 100)]);
    await session.close(grace: const Duration(milliseconds: 50));
    session.terminal.resize(120, 40);
    expect(p.resized, [(30, 100)]);
  });

  test('masukan pengguna tetap sampai ke shell', () async {
    session.terminal.textInput('ls');
    expect(pty.input, 'ls');
    // Jawaban terminal atas pertanyaan program juga.
    pty.out('\x1b[6n');
    await settleTerminal(session.terminal);
    expect(pty.input, matches(RegExp(r'^ls\x1b\[\d+;\d+R$')));
  });
}
