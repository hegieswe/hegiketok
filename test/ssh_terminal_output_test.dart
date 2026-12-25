// Terminal SSH biasa: keluaran server (stdout dan stderr) lewat saringan yang
// sama dengan terminal kubectl dan shell container. Tanpa jaringan: aliran
// kanalnya tiruan.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/ssh/ssh_terminal_session.dart';
import 'package:nexus_term/src/models/ssh_credentials.dart';

import 'support/terminal_output_cases.dart';

void main() {
  late SshTerminalSession session;
  late StreamController<Uint8List> stdout;
  late StreamController<Uint8List> stderr;

  setUp(() {
    session = SshTerminalSession(
      SshCredentials(host: '127.0.0.1', port: 22, username: 'u'),
    );
    session.terminal.resize(80, 24);
    stdout = StreamController<Uint8List>();
    stderr = StreamController<Uint8List>();
    session.pipeOutput(stdout.stream, stderr.stream);
  });
  tearDown(() async {
    session.dispose();
    await stdout.close();
    await stderr.close();
  });

  terminalOutputTests(
    terminal: () => session.terminal,
    feed: (bytes) => stdout.add(Uint8List.fromList(bytes)),
    settle: () => settleTerminal(session.terminal),
  );

  test('stderr juga disaring', () async {
    stderr.add(Uint8List.fromList('a\x1b[4000000b\x1b[8;5;5t\r\nok'.codeUnits));
    await settleTerminal(session.terminal);
    expect(session.terminal.buffer.getText(), contains('ok'));
    expect(session.terminal.viewWidth, 80);
    final first = session.terminal.buffer.getText().split('\n').first;
    expect('a'.allMatches(first).length, lessThanOrEqualTo(513));
  });

  test('stdout dan stderr tetap berurutan', () async {
    stdout.add(Uint8List.fromList('satu\r\n'.codeUnits));
    await Future<void>.delayed(Duration.zero);
    stderr.add(Uint8List.fromList('dua\r\n'.codeUnits));
    await Future<void>.delayed(Duration.zero);
    stdout.add(Uint8List.fromList('tiga\r\n'.codeUnits));
    await settleTerminal(session.terminal);
    expect(session.terminal.buffer.getText(), contains('satu\ndua\ntiga'));
  });

  test('keluaran deras dijeda di sumbernya, tidak menumpuk di memori',
      () async {
    var paused = 0;
    final big = StreamController<Uint8List>(onPause: () => paused++);
    final s = SshTerminalSession(
      SshCredentials(host: '127.0.0.1', port: 22, username: 'u'),
    )..terminal.resize(80, 24);
    addTearDown(s.dispose);
    s.pipeOutput(big.stream, const Stream.empty());
    final line = Uint8List.fromList('${'x' * 70}\r\n'.codeUnits);
    for (var i = 0; i < 40000; i++) {
      big.add(line);
    }
    await big.close();
    await settleTerminal(s.terminal);
    expect(paused, greaterThan(0));
    final lines = s.terminal.buffer.lines;
    expect(lines.length, 10000);
    expect(lines[lines.length - 2].toString().trimRight(), 'x' * 70);
  });

  test('sesudah ditutup, keluaran yang masih datang diabaikan', () async {
    final out = StreamController<Uint8List>();
    final s = SshTerminalSession(
      SshCredentials(host: '127.0.0.1', port: 22, username: 'u'),
    )..terminal.resize(80, 24);
    s.pipeOutput(out.stream, const Stream.empty());
    s.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(out.hasListener, isFalse);
    await out.close();
  });

  test('saran port tetap terbaca dari keluaran', () async {
    // Tanpa koneksi tidak ada pengelola forward, jadi tidak ada saran; yang
    // diuji: memindai tidak mengganggu penggambaran.
    stdout.add(Uint8List.fromList('Listening on port 3000\r\n'.codeUnits));
    await settleTerminal(session.terminal);
    expect(session.terminal.buffer.getText(), contains('port 3000'));
  });
}
