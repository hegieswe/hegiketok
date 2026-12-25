// Panel tmux control mode: `%output`, isi awal (capture-pane), dan keluaran
// yang ditahan lewat saringan yang sama dengan terminal SSH biasa. Tanpa
// server: keluaran control mode disuapkan lewat debugFeed.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/models/ssh_credentials.dart';
import 'package:nexus_term/src/ssh/tmux_control_client.dart';
import 'package:xterm/xterm.dart';

import 'support/terminal_output_cases.dart';

const _creds = SshCredentials(host: 'example.test', username: 'u');
const _e = '\x1b';

/// Byte keluaran panel seperti dikirim tmux: kontrol, `\`, dan byte di atas
/// ASCII sebagai oktal.
String _escape(List<int> bytes) => [
  for (final b in bytes)
    b < 0x20 || b == 0x5c || b >= 0x7f
        ? '\\${b.toRadixString(8).padLeft(3, '0')}'
        : String.fromCharCode(b),
].join();

class _Tmux {
  _Tmux() {
    client = TmuxControlClient.forTest(_creds, (_) {});
  }

  late final TmuxControlClient client;
  int _n = 0;

  void feed(String s) => client.debugFeed(s);

  void reply(List<String> lines, {bool error = false, int flags = 1}) {
    _n++;
    feed('%begin 1700000000 $_n $flags\n');
    for (final l in lines) {
      feed('$l\n');
    }
    feed('${error ? '%error' : '%end'} 1700000000 $_n $flags\n');
  }

  /// Satu jendela, panel %3 80x24, isi awal [captured] dan kursor [cursor].
  void boot({List<String> captured = const [], String cursor = '0,0'}) {
    reply(const [], flags: 0);
    reply(['@1 b25d,80x24,0,0,3 bash']);
    reply(captured);
    reply([cursor]);
  }

  void output(List<int> bytes) => feed('%output %3 ${_escape(bytes)}\n');

  Terminal get terminal => client.panes[3]!.terminal;
}

void main() {
  late _Tmux t;
  setUp(() => t = _Tmux()..boot());
  tearDown(() => t.client.dispose());

  terminalOutputTests(
    terminal: () => t.terminal,
    feed: (bytes) => t.output(bytes),
    settle: () => settleTerminal(t.terminal),
  );

  group('isi awal dan keluaran yang ditahan', () {
    test('capture berwarna tampil seperti di server', () async {
      final s = _Tmux()
        ..boot(
          captured: [
            '$_e[1;32muser@host$_e[0m:$_e[34m~$_e[0m\$ ls',
            '$_e[01;34mfolder$_e[0m  berkas.txt 漢字',
            'user@host:~\$ ',
          ],
          cursor: '14,2',
        );
      addTearDown(s.client.dispose);
      await settleTerminal(s.terminal);
      final want = Terminal(maxLines: 10000)
        ..resize(80, 24)
        ..write(
          '$_e[0m$_e[H$_e[2J'
          '$_e[1;32muser@host$_e[0m:$_e[34m~$_e[0m\$ ls\r\n'
          '$_e[01;34mfolder$_e[0m  berkas.txt 漢字\r\n'
          'user@host:~\$ $_e[0m$_e[3;15H',
        );
      expect(terminalSnapshot(s.terminal), terminalSnapshot(want));
    });

    test('capture berisi urutan berbahaya tidak membekukan', () async {
      final s = _Tmux()
        ..boot(captured: ['a$_e[4000000b$_e[8;5;5t', 'sesudahnya']);
      addTearDown(s.client.dispose);
      await settleTerminal(s.terminal);
      expect(s.terminal.buffer.getText(), contains('sesudahnya'));
      expect((s.terminal.viewWidth, s.terminal.viewHeight), (80, 24));
    });

    test('keluaran yang ditahan selama menunggu kursor juga disaring',
        () async {
      final s = _Tmux();
      addTearDown(s.client.dispose);
      s
        ..reply(const [], flags: 0)
        ..reply(['@1 b25d,80x24,0,0,3 bash'])
        ..reply(['awal']);
      s.output(utf8.encode('$_e[8;5;5tx$_e[99999999b\r\nditahan'));
      s.reply(['0,0']);
      await settleTerminal(s.terminal);
      final text = s.terminal.buffer.getText();
      expect(text, contains('ditahan'));
      // Pengulangan dibatasi 512, bukan 99999999.
      expect('x'.allMatches(text).length, inInclusiveRange(1, 513));
      expect((s.terminal.viewWidth, s.terminal.viewHeight), (80, 24));
    });
  });

  test('ubah ukuran panel berurutan dengan keluarannya', () async {
    // Keluaran sebelum layout baru digambar dengan lebar lama.
    final before = [for (var i = 0; i < 3000; i++) 'baris $i'].join('\r\n');
    t.output(utf8.encode(before));
    t.feed('%layout-change @1 abcd,100x30,0,0,3\n');
    t.output(utf8.encode('\r\n${'y' * 100}'));
    await settleTerminal(t.terminal);
    expect((t.terminal.viewWidth, t.terminal.viewHeight), (100, 30));
    final want = Terminal(maxLines: 10000)
      ..resize(80, 24)
      ..write(before)
      ..resize(100, 30)
      ..write('\r\n${'y' * 100}');
    expect(t.terminal.buffer.getText(), want.buffer.getText());
  });

  test('ukuran A, B, lalu A lagi selagi antrean panjang: berakhir di A',
      () async {
    // Banyak baris: antrean panel masih tertinggal saat layout berganti.
    t.output(utf8.encode([for (var i = 0; i < 20000; i++) 'baris $i'].join('\r\n')));
    t.feed('%layout-change @1 abcd,160x48,0,0,3\n');
    t.feed('%layout-change @1 abcd,80x24,0,0,3\n');
    expect(t.terminal.viewWidth, 80, reason: 'antreannya memang tertinggal');
    await settleTerminal(t.terminal);
    expect((t.terminal.viewWidth, t.terminal.viewHeight), (80, 24));
    // Dan sebaliknya: B tetap berlaku bila itu yang terakhir.
    t.output(utf8.encode([for (var i = 0; i < 20000; i++) 'lagi $i'].join('\r\n')));
    t.feed('%layout-change @1 abcd,160x48,0,0,3\n');
    t.feed('%layout-change @1 abcd,80x24,0,0,3\n');
    t.feed('%layout-change @1 abcd,160x48,0,0,3\n');
    await settleTerminal(t.terminal);
    expect((t.terminal.viewWidth, t.terminal.viewHeight), (160, 48));
  });

  test('panel yang ditutup berhenti menggambar', () async {
    t.feed('%layout-change @1 abcd,80x24,0,0{40x24,0,0,3,39x24,41,0,4}\n');
    final old = t.terminal;
    t.output(utf8.encode([for (var i = 0; i < 20000; i++) 'baris $i'].join('\r\n')));
    t.feed('%layout-change @1 abcd,80x24,0,0,4\n');
    expect(t.client.panes.keys, [4]);
    var writes = 0;
    old.addListener(() => writes++);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // Antreannya dibuang bersama panelnya: sisanya tidak pernah digambar.
    expect(writes, 0);
    expect(old.buffer.getText(), isNot(contains('baris 19999')));
  });
}
