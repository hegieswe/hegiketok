// Pengaman keluaran terminal: urutan wajar lewat utuh, yang berbahaya tidak
// sampai ke xterm, dan tidak ada teks yang hilang selamanya.
import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/session/terminal_output_filter.dart';
import 'package:xterm/xterm.dart';

const _e = '\x1b';

String _filter(String text) => TerminalOutputFilter().add(text);

/// Seperti pemakaian sebenarnya. Mengembalikan pekerjaan terbanyak dalam satu
/// potong.
int _feed(_Counting t, TerminalOutputFilter f, String text) {
  var worst = 0;
  final safe = f.add(text);
  for (var i = 0; i < safe.length;) {
    final end = terminalPieceEnd(safe, i);
    expect(end, greaterThan(i));
    t.work = 0;
    writeTerminalPiece(t, safe.substring(i, end));
    worst = max(worst, t.work);
    i = end;
  }
  return worst;
}

/// Menghitung sel yang disentuh oleh operasi yang biayanya ikut parameter
/// atau ukuran layar.
class _Counting extends Terminal {
  _Counting({super.maxLines = 1000});
  int work = 0;
  int resizes = 0;
  int get _screen => viewWidth * viewHeight;

  @override
  void resize(int w, int h, [int? pw, int? ph]) {
    resizes++;
    super.resize(w, h, pw, ph);
  }

  @override
  void writeChar(int char) {
    work++;
    super.writeChar(char);
  }

  @override
  void repeatPreviousCharacter(int count) {
    work += count;
    super.repeatPreviousCharacter(count);
  }

  @override
  void clearAltBuffer() {
    work += _screen;
    super.clearAltBuffer();
  }

  @override
  void eraseDisplay() {
    work += _screen;
    super.eraseDisplay();
  }

  @override
  void eraseDisplayBelow() {
    work += _screen;
    super.eraseDisplayBelow();
  }

  @override
  void eraseDisplayAbove() {
    work += _screen;
    super.eraseDisplayAbove();
  }

  @override
  void scrollUp(int amount) {
    work += _screen;
    super.scrollUp(amount);
  }

  @override
  void scrollDown(int amount) {
    work += _screen;
    super.scrollDown(amount);
  }

  @override
  void insertLines(int amount) {
    work += _screen;
    super.insertLines(amount);
  }

  @override
  void deleteLines(int amount) {
    work += _screen;
    super.deleteLines(amount);
  }
}

void main() {
  final osc52 = '$_e]52;c;${'QUJD' * 20000}\x07';
  final real = {
    'vim':
        '$_e[?1049h$_e[22;0;0t$_e[>4;2m$_e[?1h$_e=$_e[?2004h$_e[?1004h'
        '$_e[1;24r$_e[?12h$_e[?12l$_e[22;2t$_e[22;1t$_e[27m$_e[23m$_e[29m'
        '$_e[m$_e[H$_e[2J$_e[?25l$_e[24;1H"a.txt" 3L, 12B$_e[2;1H▽$_e[6n'
        '$_e[2;1H  $_e[3;1H${_e}P+q436f$_e\\${_e}P\$q q$_e\\$_e[>c'
        '$_e]10;?\x07$_e]11;?\x07$_e[1;1Hhalo 漢😀$_e[?25h$_e[2 q',
    'vim keluar':
        '$_e[23;2t$_e[23;1t$_e[24;1H$_e[K$_e[?1004l$_e[?2004l'
        '$_e[?1l$_e>$_e[?1049l$_e[23;0;0t$_e[?25h$_e[>4;m',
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
  };

  group('lewat byte demi byte', () {
    for (final MapEntry(:key, :value) in real.entries) {
      test('$key, di setiap titik belah', () {
        expect(_filter(value), value);
        for (var i = 0; i <= value.length; i++) {
          final f = TerminalOutputFilter();
          expect(
            f.add(value.substring(0, i)) + f.add(value.substring(i)),
            value,
            reason: 'dibelah di $i',
          );
        }
        final f = TerminalOutputFilter();
        expect(value.split('').map(f.add).join(), value);
        expect(f.holdsText, isFalse);
      });
    }

    test('OSC 52 sebesar 80 KB', () {
      expect(_filter(osc52), osc52);
      final f = TerminalOutputFilter();
      expect(
        [
          for (var i = 0; i < osc52.length; i += 1000)
            f.add(osc52.substring(i, min(i + 1000, osc52.length))),
        ].join(),
        osc52,
      );
    });
  });

  group('parameter', () {
    final cases = <String, String>{
      // Digit yang terpisah tetap bersambung bagi xterm.
      '[9999 999b': '[512b',
      '[9999:9999:9999b': '[512b',
      '[9\x009\x0199<9b': '[512b',
      '[513b': '[512b',
      '[512b': '[512b',
      '[0000000512b': '[0000000512b',
      '[00001b': '[00001b',
      '[;99999b': '[;512b',
      '[99999;3b': '[512;3b',
      '[99999999999999999999999999b': '[512b',
      // 2^64 + 600 dan 2^63: berputar di hitungan 64-bit.
      '[18446744073709552216b': '[512b',
      '[9223372036854775808S': '[9999S',
      '[99 999S': '[9999S',
      '[99999;99999H': '[9999;9999H',
      for (final c in 'ABCDEFGLMPTX@dfr'.split('')) '[123456$c': '[9999$c',
      // Ukuran hanya milik tampilan.
      '[8;50;90t': '',
      '[8;50;3000t': '',
      '[0008;50;90t': '',
      '[;8;50;90t': '',
      '[:8 ;5:0;9 0t': '',
      '[?8;50;90t': '',
      '[8t': '',
      '[18446744073709551624;50;90t': '[9999;50;90t',
      '[18t': '[18t',
      // Layar cadangan dikosongkan sekali per urutan.
      '[?1049;1049;1049h': '[?1049h',
      '[?1047;1049;01047l': '[?1047;1049l',
      // Nomor palet di luar 0..255 merusak penggambaran.
      '[38;5;256m': '[38;5;255m',
      '[1;48;5;99 99;4m': '[1;48;5;255;4m',
      '[38;2;999;0;256m': '[38;2;255;0;255m',
      '[38;2;1;38;5;999m': '[38;2;1;38;5;999m',
      '[18446744073709551654;5;999m': '[9999;5;999m',
    };
    for (final MapEntry(:key, :value) in cases.entries) {
      test('ESC${key.replaceAll(RegExp(r'[\x00-\x1f]'), '.')}', () {
        final want = value.isEmpty ? '' : '$_e$value';
        expect(_filter('a$_e${key}z'), 'a${want}z');
      });
    }

    test('38;2;1;38;5;999: 999 bukan komponen warna bagi xterm', () {
      final t = Terminal()..write('$_e[38;2;1;38;5;999mX');
      expect(
        t.buffer.lines[0].getForeground(0),
        1 << 16 | 38 << 8 | 5 | 3 << 25,
      );
    });

    test('CSI kepanjangan dibuang, teks sesudahnya tidak', () {
      expect(_filter('$_e[${'1;' * 500}mteks'), 'teks');
      final f = TerminalOutputFilter();
      expect(f.add('$_e[${'1' * 100000}mteks'), endsWith('1mteks'));
    });
  });

  group('urutan yang tidak selesai', () {
    for (final (name, text, want) in [
      ('CAN', '$_e]0;judul\x18teks', 'teks'),
      ('SUB', '$_e]0;judul\x1ateks', 'teks'),
      ('CR LF', '$_e]/ # ls\r\nteks', '/ # ls\r\nteks'),
      ('LF', '$_e]a\nb', 'a\nb'),
      ('ESC lain', '$_e]/ # $_e[6n', '/ # $_e[6n'),
      ('CSI disela CSI', '$_e[12$_e[31mx', '$_e[31mx'),
      ('CSI disela baris baru', '$_e[12\r\nx', '\r\nx'),
      ('CSI disela CAN', '$_e[12\x18x', 'x'),
      ('CSI disela huruf lain', '$_e[12漢', '漢'),
      ('ESC ESC', '$_e$_e[31mx', '$_e[31mx'),
      ('ESC LF', '$_e\nx', '\nx'),
      ('charset disela', '$_e($_e[8;50;90tx', 'x'),
      ('kontrol dibuang', '$_e]a\x08\x00\tb\x9bc\n', 'a\tbc\n'),
    ]) {
      test(name, () {
        expect(_filter(text), want);
        for (var i = 0; i <= text.length; i++) {
          final f = TerminalOutputFilter();
          expect(f.add(text.substring(0, i)) + f.add(text.substring(i)), want);
        }
      });
    }

    test('release: teks keluar sekali, sesudahnya normal', () {
      final f = TerminalOutputFilter();
      expect(f.add('$_e]/ # '), '');
      expect(f.holdsText, isTrue);
      expect(f.release(), '/ # ');
      expect(f.holdsText, isFalse);
      expect(f.release(), '');
      expect(f.add('ls'), 'ls');
    });

    test('release di antara ESC dan lanjutannya', () {
      final f = TerminalOutputFilter();
      expect(f.add('$_e]/ # $_e'), '');
      expect(f.release(), '/ # ');
      expect(f.add('[6n'), '$_e[6n');
    });

    test('release hanya bagian akhir yang wajar', () {
      final f = TerminalOutputFilter()..add('$_e]${'x' * 100000}akhir');
      final text = f.release();
      expect(text.length, 4096);
      expect(text, endsWith('akhir'));
    });

    test('yang tidak pernah ditutup berhenti ditelan', () {
      final f = TerminalOutputFilter();
      var got = 0;
      for (var i = 0; i < 40; i++) {
        got += f.add('${i == 0 ? '$_e]' : ''}${'x' * 32768}').length;
      }
      expect(got, inInclusiveRange(1, 32768 * 10));
      expect(f.holdsText, isFalse);
    });
  });

  group('menggambar', () {
    test('potongan tidak membelah pasangan surrogate', () {
      final text = 'a${'😀' * 5000}';
      for (var i = 0; i < text.length;) {
        final end = terminalPieceEnd(text, i);
        expect(text.substring(i, end).runes, isNot(contains(0xfffd)));
        expect(text.codeUnitAt(end - 1) & 0xfc00, isNot(0xd800));
        i = end;
      }
    });

    test('urutan mahal dan baris baru memendekkan potongan', () {
      expect(terminalPieceEnd('x' * 9000, 0), 4096);
      expect(terminalPieceEnd('$_e[2J' * 1000, 0), 8 * 4);
      expect(terminalPieceEnd('\n' * 1000, 0), 64);
    });

    test('kursor di luar layar sesudah mengecil tidak menelan teks', () {
      final t = Terminal()..resize(80, 30);
      t.write('$_e[30;1H${_e}7');
      t.resize(80, 10);
      writeTerminalPiece(t, '${_e}8abcdef');
      expect(t.buffer.getText(), contains('bcdef'));
    });

    for (final (name, text) in [
      ('REP', '$_e[9999b'),
      ('REP terpecah', '$_e[9999:9999b'),
      ('hapus layar', '$_e[2J'),
      ('layar cadangan', '$_e[?1049;1047;1049;1047l'),
      ('gulir', '$_e[99S$_e[99T'),
      ('sisip dan hapus baris', '$_e[H$_e[50L$_e[50M'),
    ]) {
      test('pekerjaan per potong terbatas: $name', () {
        final t = _Counting()..resize(300, 100);
        final worst = _feed(t, TerminalOutputFilter(), 'x${text * 400}');
        // Delapan layar penuh; tanpa batas, satu potong berisi ratusan.
        expect(worst, lessThanOrEqualTo(8 * 300 * 100 + 64));
      });
    }
  });

  test('acak: pekerjaan terbatas, ukuran tetap, penanda selalu tampil', () {
    const atoms = [
      _e, '$_e[', '$_e]', '$_e(', '$_e)', '${_e}P', '$_e\\', '\x07', ';', ':',
      ' ', '?', '>', '<', '\x00', '\x18', '\x1a', '\r', '\n', '\t', '\x08',
      '\x0e', '\x0f', '\x7f', '\x9b', '8', '9999', '0', '1', '38;5;', '48;2;',
      '1049', '1047', '2004', '18446744073709551624', '50;90t', '8;50;3000t',
      '$_e[8;50;90t', '$_e[9999 999b', '$_e[1;38m', '$_e[?1049h',
      '$_e[?1049l', '${_e}7', '${_e}8', '${_e}M', '$_e[5;9r', '$_e[?6h',
      '$_e[3g', '$_e[3J', '$_e[2J', 'teks', '漢', '😀', 'é', 'b', 'm', 't',
      'H', 'J', 'K', 'L', 'M', 'P', 'S', 'T', 'X', '@', 'r', 'h', 'l', //
    ];
    for (var seed = 0; seed < 400; seed++) {
      final r = Random(seed);
      final t = _Counting(maxLines: 200);
      final (w, h) = (2 + r.nextInt(120), 1 + r.nextInt(40));
      t
        ..resize(w, h)
        ..resizes = 0;
      final f = TerminalOutputFilter();
      var worst = 0;
      for (var n = 0; n < 40; n++) {
        final text = [
          for (var i = r.nextInt(60); i > 0; i--)
            r.nextInt(12) == 0
                ? String.fromCharCode(r.nextInt(0x250))
                : atoms[r.nextInt(atoms.length)],
        ].join();
        worst = max(worst, _feed(t, f, text));
      }
      final why = 'benih $seed';
      expect(worst, lessThan(16 * w * h + 16 * 512 + 4096), reason: why);
      expect((t.viewWidth, t.viewHeight, t.resizes), (w, h, 0), reason: why);
      // Semua warna bisa digambar.
      for (var y = 0; y < t.buffer.lines.length; y++) {
        final line = t.buffer.lines[y];
        for (var x = 0; x < line.length; x++) {
          for (final c in [line.getForeground(x), line.getBackground(x)]) {
            if (c >> 25 & 3 == 1 || c >> 25 & 3 == 2) {
              expect(c & 0xffffff, lessThan(256), reason: why);
            }
          }
        }
      }
      _feed(t, f, '\r\n');
      _feed(t, f, 'Z');
      final b = t.buffer;
      expect(b.currentLine.getCodePoint(b.cursorX - 1), 90, reason: why);
    }
  });

  test('batas panjang CSI: 255 dan 256 lewat, 257 dibuang', () {
    for (final (length, kept) in [(255, true), (256, true), (257, false)]) {
      // ESC [ ... m, parameternya nol semua supaya isinya tidak diubah.
      final csi = '$_e[${'0;' * ((length - 3) ~/ 2)}${'0' * ((length - 3) % 2)}m';
      expect(csi.length, length);
      final text = 'a${csi}z';
      final want = kept ? text : 'az';
      expect(_filter(text), want, reason: 'utuh, $length');
      for (var i = 0; i <= text.length; i++) {
        final f = TerminalOutputFilter();
        expect(
          f.add(text.substring(0, i)) + f.add(text.substring(i)),
          want,
          reason: '$length, dibelah di $i',
        );
      }
    }
  });

  test('jalur cepat CSI sama persis dengan jalur byte demi byte', () {
    // Satu karakter per potong tidak pernah memakai jalur cepat.
    const atoms = [
      '$_e[', '$_e[?', '$_e[>', '$_e]', _e, ';', ':', ' ', '!', '0', '1',
      '5', '8', '9', '38', '48', '255', '256', '512', '513', '9999', '10000',
      '1049', '1047', '18446744073709551624', '\x00', '\x08', '\x18', '\n',
      '\r', '\x07', '漢', 'é', 'teks', 'b', 'm', 't', 'h', 'l', 'H', 'J', 'S',
      'q', 'p', '~', '@', //
    ];
    for (var seed = 0; seed < 2000; seed++) {
      final r = Random(seed);
      final text = [
        for (var i = r.nextInt(40); i > 0; i--) atoms[r.nextInt(atoms.length)],
      ].join();
      final slow = TerminalOutputFilter();
      final want = text.split('').map(slow.add).join() + slow.release();
      final fast = TerminalOutputFilter();
      final got = fast.add(text) + fast.release();
      expect(got, want, reason: 'benih $seed: ${jsonEncode(text)}');
      expect(fast.holdsText, slow.holdsText);
    }
  });
}
