// Kasus bersama untuk saringan keluaran di setiap jenis terminal: urutan
// yang dulu membekukan atau merusak xterm 4.0.0, dan keluaran normal yang
// harus tampil persis seperti tanpa saringan.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

const _e = '\x1b';

/// Keluaran program sungguhan, dari `real` di terminal_output_filter_test.dart,
/// ditambah OSC 52, teks UTF-8, dan log berwarna.
final normalTerminalOutput = <String, String>{
  'vim':
      '$_e[?1049h$_e[22;0;0t$_e[>4;2m$_e[?1h$_e=$_e[?2004h$_e[?1004h'
      '$_e[1;24r$_e[?12h$_e[?12l$_e[22;2t$_e[22;1t$_e[27m$_e[23m$_e[29m'
      '$_e[m$_e[H$_e[2J$_e[?25l$_e[24;1H"a.txt" 3L, 12B$_e[2;1H▽$_e[6n'
      '$_e[2;1H  $_e[3;1H${_e}P+q436f$_e\\${_e}P\$q q$_e\\$_e[>c'
      '$_e]10;?\x07$_e]11;?\x07$_e[1;1Hhalo 漢😀$_e[?25h$_e[2 q',
  'vim keluar':
      '$_e[?1049h$_e[1;1Hisi$_e[23;2t$_e[23;1t$_e[24;1H$_e[K$_e[?1004l'
      '$_e[?2004l$_e[?1l$_e>$_e[?1049l$_e[23;0;0t$_e[?25h$_e[>4;m',
  'less':
      '$_e[?1049h$_e[22;0;0t$_e[?1h$_e=\r$_e[7mEND$_e[27m$_e[K'
      '\r$_e[K${_e}M$_e[H$_e[J\x08\x08$_e[?1l$_e>',
  'top':
      '$_e[?1h$_e=$_e[?25l$_e[H$_e[2J$_e(B$_e[mtop - 10:00$_e(B$_e[m'
      '$_e[39;49m$_e[K\r\n$_e[7m  PID USER$_e[0m$_e[39;49m\x0f$_e[J',
  'tmux':
      '$_e[?1049h$_e[22;0;0t$_e[?1h$_e=$_e[H$_e[2J$_e[?12l$_e[?25h'
      '$_e[?1000l$_e[?1002l$_e[?1003l$_e[?1006l$_e[?1005l$_e[c$_e[>c'
      '$_e[>q$_e]112\x07$_e[1;23r$_e[23S$_e[10T$_e[5L$_e[5M$_e[3@$_e[3P'
      '$_e[40X$_e[79b$_e)0\x0eqqq\x0f',
  'tempelan dan tetikus':
      '$_e[?2004h$_e[?1000h$_e[?1002h$_e[?1003h'
      '$_e[?1006h$_e[?1015h$_e[?1000;1002;1006l$_e[?10061000h',
  'warna':
      '$_e[38;2;255;128;0mA$_e[48;2;1;2;3;1mB$_e[38:2::255:128:0mC'
      '$_e[38:2:255:255:255mD$_e[38;5;208mE$_e[48:5:255mF$_e[4:3mG'
      '$_e[58:2::255:0:0mH$_e[1;38;5;0;48;5;255;4mI$_e[0m',
  'judul':
      '$_e]0;user@host: ~/proyek\x07$_e]2;漢字; a;b$_e\\$_e]1;x\x07'
      '$_e]8;;https://example.org/a?b=1$_e\\tautan$_e]8;;$_e\\'
      '$_e]133;A\x07$_e]7;file://h/tmp$_e\\$_e]4;1;rgb:ff/00/00\x07',
  'gerak':
      '$_e[A$_e[12B$_e[3C$_e[4D$_e[2E$_e[2F$_e[80G$_e[24d'
      '$_e[24;80H$_e[;5H$_e[5;f$_e[2;20r$_e[r$_e[999;999H$_e[0K$_e[1K'
      '$_e[3J$_e[0g$_e[3g${_e}7${_e}8${_e}D${_e}E${_e}H$_e[!p$_e[00001b'
      '$_e[s$_e[u$_e[5n$_e[18t$_e[4h$_e[20l\t\x07',
  'sisa lain': 'a\x18b\x1ac\x00d\x9be${_e}c$_e#8$_e%G$_e*B',
  'OSC 52 sebesar 80 KB': '$_e]52;c;${'QUJD' * 20000}\x07sesudahnya',
  'UTF-8': 'halo 漢字 😀 é ñ ß Ω ✓ 👍🏽 ﷽\r\n${'ä' * 200}',
  'log berwarna': [
    for (var i = 0; i < 200; i++)
      '$_e[32m10:00:${i % 60}$_e[0m $_e[1;34mINFO$_e[0m baris $i\r\n',
  ].join(),
};

/// Keadaan [t] yang terlihat dan modenya, untuk dibandingkan.
String terminalSnapshot(Terminal t) {
  final b = t.buffer;
  final out = StringBuffer()
    ..writeln(
      [
        t.viewWidth, t.viewHeight, t.isUsingAltBuffer, t.bracketedPasteMode,
        t.mouseMode, t.mouseReportMode, t.cursorKeysMode, t.appKeypadMode,
        t.cursorVisibleMode, t.reportFocusMode, t.insertMode, t.originMode,
        t.autoWrapMode, b.cursorX, b.cursorY, b.lines.length,
      ].join(' '),
    );
  for (var y = 0; y < b.lines.length; y++) {
    final line = b.lines[y];
    for (var x = 0; x < line.length; x++) {
      out.write(
        '${line.getCodePoint(x)},${line.getForeground(x)},'
        '${line.getBackground(x)},${line.getAttributes(x)} ',
      );
    }
    out.writeln();
  }
  return out.toString();
}

/// Tunggu sampai tidak ada lagi yang ditulis ke [t] selama 60 ms.
Future<void> settleTerminal(Terminal t) async {
  var writes = 0;
  void count() => writes++;
  t.addListener(count);
  try {
    final w = Stopwatch()..start();
    var last = -1;
    for (var same = 0; same < 4;) {
      await Future<void>.delayed(const Duration(milliseconds: 15));
      same = writes == last ? same + 1 : 0;
      last = writes;
      if (w.elapsed.inSeconds > 20) fail('terminal tidak kunjung diam');
    }
  } finally {
    t.removeListener(count);
  }
}

/// Callback xterm yang dipanggil keluaran: judul dan OSC lain.
List<String> watchTerminal(Terminal t) {
  final seen = <String>[];
  t
    ..onTitleChange = ((s) => seen.add('judul $s'))
    ..onIconChange = ((s) => seen.add('ikon $s'))
    ..onPrivateOSC = ((code, args) => seen.add('osc $code ${args.join(';')}'));
  return seen;
}

/// Tes untuk satu jenis terminal. [terminal] milik sesi yang diuji, ukuran
/// 80x24; [feed] mengirim byte seperti dari shell atau server; [settle]
/// menunggu sampai semuanya digambar.
void terminalOutputTests({
  required Terminal Function() terminal,
  required void Function(List<int> bytes) feed,
  required Future<void> Function() settle,
}) {
  String screen() => terminal().buffer.getText();
  void send(String text) => feed(utf8.encode(text));

  group('urutan yang dulu membekukan atau merusak', () {
    test('pengulangan raksasa dan permintaan ubah ukuran', () async {
      final w = Stopwatch()..start();
      send('a$_e[4000000b$_e[8;5;5t$_e[8;50;3000t');
      send('\r\nsesudahnya');
      await settle();
      expect(w.elapsedMilliseconds, lessThan(3000));
      expect(screen(), contains('sesudahnya'));
      final first = screen().split('\n').first;
      expect(first.split('').where((c) => c == 'a').length, inInclusiveRange(1, 513));
      expect((terminal().viewWidth, terminal().viewHeight), (80, 24));
    });

    test('nomor palet di luar 0..255 tidak merusak penggambaran', () async {
      send('$_e[38;5;256mX$_e[48;2;999;0;256mY$_e[0m');
      await settle();
      final line = terminal().buffer.lines[0];
      for (var x = 0; x < 2; x++) {
        for (final c in [line.getForeground(x), line.getBackground(x)]) {
          // Jenis 1 dan 2: nomor palet; 3: RGB.
          if (c >> 25 & 3 == 1 || c >> 25 & 3 == 2) {
            expect(c & 0xffffff, lessThan(256));
          }
        }
      }
    });

    test('CSI yang tidak selesai, sepotong demi sepotong, tidak membeku',
        () async {
      // xterm mengulang urutan yang belum lengkap dari awal di tiap potong.
      final w = Stopwatch()..start();
      send('$_e[');
      for (var i = 0; i < 20000; i++) {
        send('1;');
      }
      send('mOK');
      await settle();
      expect(w.elapsed.inSeconds, lessThan(5));
      expect(screen(), contains('OK'));
    });

    test('OSC yang tidak pernah ditutup tidak menelan memori dan teks',
        () async {
      send('$_e]0;');
      for (var i = 0; i < 64; i++) {
        send('x' * 32768);
      }
      send('\r\nterlihat');
      await settle();
      expect(screen(), contains('terlihat'));
    });

    test('layar cadangan dan hapus layar beruntun digambar bergiliran',
        () async {
      send('x${'$_e[?1049;1047;1049;1047l$_e[2J$_e[99S' * 3000}akhir');
      await settle();
      expect(screen(), contains('akhir'));
    });
  });

  group('keluaran normal tampil persis seperti tanpa saringan', () {
    for (final MapEntry(:key, :value) in normalTerminalOutput.entries) {
      test(key, () async {
        final seen = watchTerminal(terminal());
        final want = Terminal(maxLines: 10000)..resize(80, 24);
        final wantSeen = watchTerminal(want);
        want.write(value);
        // Dibelah di sembarang byte, juga di tengah karakter UTF-8.
        final bytes = utf8.encode(value);
        for (var i = 0; i < bytes.length; i += 7) {
          feed(bytes.sublist(i, i + 7 > bytes.length ? bytes.length : i + 7));
        }
        await settle();
        expect(terminalSnapshot(terminal()), terminalSnapshot(want));
        expect(seen, wantSeen);
      });
    }

    test('karakter UTF-8 yang terbelah di antara dua potongan', () async {
      final bytes = utf8.encode('漢😀é');
      // 漢 = 3 byte, 😀 = 4 byte, é = 2 byte: setiap batas jatuh di tengah.
      feed(bytes.sublist(0, 1));
      feed(bytes.sublist(1, 5));
      feed(bytes.sublist(5, 8));
      feed(bytes.sublist(8));
      await settle();
      expect(screen(), contains('漢😀é'));
      expect(screen(), isNot(contains('\ufffd')));
    });
  });
}
