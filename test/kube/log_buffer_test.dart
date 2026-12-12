// Penyangga log: batas baris dan byte, saringan inkremental, ekspresi yang
// tidak bisa membekukan UI, dan penguraian byte yang tidak dipercaya.
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/log_buffer.dart';
import 'package:nexus_term/src/kube/log_filter.dart';
import 'package:nexus_term/src/kube/log_lines.dart';

LogSource src(String pod, [int color = 0]) =>
    LogSource(namespace: 'n', pod: pod, container: 'app', colorIndex: color);

void main() {
  final a = src('a');
  final b = src('b');
  LogLine line(String t, [LogSource? s]) => LogLine(source: s ?? a, text: t);
  List<String> texts(List<LogLine> l) => [for (final x in l) x.text];

  group('LogBuffer', () {
    test('tertua dibuang dan dihitung; seq tetap', () {
      final buf = LogBuffer(maxLines: 3);
      buf.addAll([for (var i = 0; i < 10; i++) line('$i')]);
      expect(texts(buf.view()), ['7', '8', '9']);
      expect(buf.dropped, 7);
      expect([for (final l in buf.view()) l.seq], [7, 8, 9]);
      expect(a.lines, 3);
    });

    test('200.000 baris: tetap maxLines, dropped benar', () {
      final buf = LogBuffer(maxLines: 5000);
      for (var i = 0; i < 200; i++) {
        buf.addAll([for (var j = 0; j < 1000; j++) line('${i * 1000 + j}')]);
      }
      expect(buf.length, 5000);
      expect(buf.dropped, 195000);
      expect(buf.view().first.text, '195000');
    });

    test('batas byte berlaku walau barisnya sedikit', () {
      final buf = LogBuffer(maxBytes: 1 << 20);
      final s = src('besar');
      buf.addAll([for (var i = 0; i < 500; i++) line('x' * 16384, s)]);
      expect(buf.bytes, lessThanOrEqualTo(1 << 20));
      expect(buf.length, inInclusiveRange(10, 70));
      expect(buf.dropped, 500 - buf.length);
    });

    test('mengecilkan maxLines membuang yang tertua', () {
      final buf = LogBuffer(maxLines: 10)
        ..addAll([for (var i = 0; i < 10; i++) line('$i')]);
      buf.maxLines = 2;
      expect(texts(buf.view()), ['8', '9']);
      expect(buf.dropped, 8);
    });

    test('saringan tidak peka huruf, sumber tersembunyi, penanda tetap', () {
      final buf = LogBuffer()
        ..addAll([
          line('GET /ok'),
          line('error: A', b),
          LogLine.marker(a, 'container dimulai ulang'),
          line('ERROR: b'),
        ]);
      expect(texts(buf.view(filter: 'Error')), [
        'error: A',
        'container dimulai ulang',
        'ERROR: b',
      ]);
      expect(texts(buf.view(filter: 'error', hidden: {b})), [
        'container dimulai ulang',
        'ERROR: b',
      ]);
      expect(texts(buf.view(hidden: {a})), ['error: A']);
      expect(texts(buf.view(filter: 'a.c')), ['container dimulai ulang']);
    });

    test('hasil tersimpan bila tidak ada yang berubah, dan hasil lama tidak '
        'ikut berubah', () {
      final buf = LogBuffer()..addAll([line('satu')]);
      final v = buf.view(filter: 's');
      expect(identical(buf.view(filter: 's'), v), isTrue);
      buf.addAll([line('sdua')]);
      expect(v, hasLength(1));
      expect(buf.view(filter: 's'), hasLength(2));
      expect(() => v.clear(), throwsUnsupportedError);
    });

    test('saringan hanya memeriksa baris baru, dan mengikuti pembuangan', () {
      final buf = LogBuffer(maxLines: 100)
        ..addAll([for (var i = 0; i < 100; i++) line('x$i')]);
      buf.view(filter: 'x');
      final before = buf.scanned;
      expect(before, 100);
      buf.addAll([line('x100'), line('y')]);
      expect(buf.view(filter: 'x'), hasLength(99));
      expect(buf.scanned - before, 2);
      expect(buf.view(filter: 'x').first.text, 'x2');
    });

    test('ekspresi salah dilaporkan, tidak dilempar; semua baris tampil', () {
      final buf = LogBuffer()..addAll([line('a'), line('b')]);
      expect(buf.view(filter: '(a', regex: true), hasLength(2));
      expect(buf.filterError, isNotNull);
      expect(texts(buf.view(filter: '^a|z\$', regex: true)), ['a']);
      expect(buf.filterError, isNull);
    });

    test('ekspresi jahat tidak membekukan: tiap view dibatasi waktunya', () {
      final buf = LogBuffer()
        ..addAll([for (var i = 0; i < 5000; i++) line('${'a' * 2000}!')]);
      var pending = 0;
      buf.onPending = () => pending++;
      var worst = Duration.zero;
      var rounds = 0;
      do {
        final sw = Stopwatch()..start();
        buf.view(filter: r'(a+)+(a|aa)+(.*)*$x', regex: true);
        if (sw.elapsed > worst) worst = sw.elapsed;
        rounds++;
      } while (buf.scanning && rounds < 20000);
      expect(buf.scanning, isFalse);
      expect(pending, rounds - 1);
      expect(worst, lessThan(const Duration(milliseconds: 250)));
    });

    test('removeSource menghapus barisnya tanpa menghitungnya terbuang', () {
      final buf = LogBuffer()..addAll([line('1'), line('2', b), line('3')]);
      buf.view(filter: '');
      buf.removeSource(a);
      expect(texts(buf.view()), ['2']);
      expect(buf.dropped, 0);
    });
  });

  group('LogFilter', () {
    test('sama dengan RegExp Dart pada ekspresi acak', () {
      final r = Random(7);
      const atoms = [
        'a', 'b', '.', r'\d', r'\w', r'\s', r'\W', '[ab]', '[^a]', '[a-c1]',
        r'\b', r'\B', '^', r'$', '(a|b)', '(?:ab)', 'A', r'\.', '-', r'[\d-]',
        '(a|)', '1', ' ', r'\x61', r'[^\w]',
      ];
      const reps = ['', '', '', '*', '+', '?', '{2}', '{1,2}', '{0,}', '*?'];
      String expr(int depth) {
        final b = StringBuffer();
        for (var i = 0; i <= r.nextInt(4); i++) {
          if (depth < 2 && r.nextInt(5) == 0) {
            b.write('(${expr(depth + 1)}|${expr(depth + 1)})');
            b.write(reps[r.nextInt(reps.length)]);
            continue;
          }
          final at = atoms[r.nextInt(atoms.length)];
          b.write(at);
          if (!const [r'\b', r'\B', '^', r'$'].contains(at)) {
            b.write(reps[r.nextInt(reps.length)]);
          }
        }
        return b.toString();
      }

      const chars = 'abcAB1 .-_é\t';
      for (var i = 0; i < 4000; i++) {
        final e = expr(0);
        final ours = LogFilter(e, regex: true);
        expect(ours.error, isNull, reason: e);
        final theirs = RegExp(e, caseSensitive: false);
        for (var j = 0; j < 12; j++) {
          final s = [
            for (var k = r.nextInt(9); k > 0; k--) chars[r.nextInt(chars.length)],
          ].join();
          expect(ours.matches(s), theirs.hasMatch(s), reason: '/$e/ pada "$s"');
        }
      }
    });

    test('yang tidak didukung atau salah punya pesan', () {
      for (final e in [
        '(', ')', '[a', '*a', 'a**', r'(a)\1', '(?=a)', '(?<!a)b', r'\', 'a{3,1}',
        '[z-a]', '(a{900}){900}', '((){1000}){1000}', 'x' * 600,
      ]) {
        final f = LogFilter(e, regex: true);
        expect(f.error, isNotNull, reason: e);
        expect(f.matches('a'), isTrue, reason: 'salah = tidak menyaring');
      }
    });
  });

  group('LogLineParser', () {
    late List<(int?, String)> got;
    late LogLineParser p;
    setUp(() {
      got = [];
      p = LogLineParser((ns, t, _) => got.add((ns, t)));
    });
    const ts = '2026-12-12T01:02:03.123456789Z';
    final ns =
        DateTime.utc(2026, 12, 12, 1, 2, 3).microsecondsSinceEpoch * 1000 +
        123456789;

    test('waktu nanodetik, zona, pecahan pendek, tanpa waktu', () {
      p.add(utf8.encode(
        '$ts halo\n'
        '2026-12-12T08:02:03.123456789+07:00 zona\n'
        '2026-12-12T01:02:03.5Z pendek\n'
        '$ts \n'
        'unable to retrieve container logs\n',
      ));
      expect(got, [
        (ns, 'halo'),
        (ns, 'zona'),
        (ns - 123456789 + 500000000, 'pendek'),
        (ns, ''),
        (null, 'unable to retrieve container logs'),
      ]);
    });

    test('terbelah di mana pun: hasilnya sama, UTF-8 utuh', () {
      final data = utf8.encode('$ts satu €👍 dua\n$ts tiga\n');
      for (var size = 1; size < data.length; size++) {
        for (var i = 0; i < data.length; i += size) {
          p.add(Uint8List.fromList(data.sublist(i, min(i + size, data.length))));
        }
        expect(got, [(ns, 'satu €👍 dua'), (ns, 'tiga')], reason: '$size');
        got.clear();
      }
    });

    test('baris 1 MB dipotong di 16 KB dengan tanda, memori tidak ikut', () {
      for (var i = 0; i < 64; i++) {
        p.add(utf8.encode(i == 0 ? '$ts ${'é' * 8000}' : 'é' * 8000));
      }
      p.add(utf8.encode('\n$ts lanjut\n'));
      expect(got, hasLength(2));
      expect(got.first.$2, startsWith('ééé'));
      expect(got.first.$2, contains('dipotong'));
      expect(got.first.$2, isNot(contains('�')));
      expect(utf8.encode(got.first.$2).length, lessThan(16384 + 60));
      expect(got.last.$2, 'lanjut');
    });

    test('ANSI, kontrol, dan pembalik arah dibuang', () {
      const esc = '\x1b';
      for (final (raw, want) in [
        ('$esc[31;1mmerah$esc[0m', 'merah'),
        ('$esc]0;judul\x07isi', 'isi'),
        ('$esc]8;;http://x$esc\\tautan$esc]8;;$esc\\', 'tautan'),
        ('a$esc[2J$esc[Hb', 'ab'),
        ('a\x00b\x07c\x08d\x7f', 'abcd'),
        ('akhir\r', 'akhir'),
        ('10%\r20%', '10% 20%'),
        ('tab\tada', 'tab\tada'),
        ('$esc]tanpa akhir', 'tanpa akhir'),
        ('kiri\u202ekanan\u2066x', 'kirikananx'),
        ('a\u2028b\u009b31mc', 'a bc'),
        ('${esc}Pdcs$esc\\ok', 'ok'),
      ]) {
        p.add(utf8.encode('$ts $raw\n'));
        expect(got.removeLast().$2, want, reason: jsonEncode(raw));
      }
    });

    test('biner: tidak melempar', () {
      final r = Random(1);
      p.add(Uint8List.fromList([for (var i = 0; i < 300000; i++) r.nextInt(256)]));
      p.finish();
      expect(got, isNotEmpty);
    });

    test('baris belum selesai: finish mengirimnya, reset membuangnya', () {
      p.add(utf8.encode('$ts separuh'));
      expect(got, isEmpty);
      p.reset();
      p.add(utf8.encode('$ts utuh'));
      p.finish();
      expect(got, [(ns, 'utuh')]);
    });
  });

  group('LogCursor', () {
    List<String> feed(LogCursor c, List<(int?, String)> lines) => [
      for (final (ns, t) in lines)
        if (c.accept(ns, t)) t,
    ];
    const s = 1000000000;

    test('waktu yang sama dihitung, juga teks yang sama', () {
      final c = LogCursor();
      final all = [(s, 'a'), (2 * s, 'x'), (2 * s, 'y'), (2 * s, 'x')];
      expect(feed(c, all), ['a', 'x', 'y', 'x']);
      expect(c.since, DateTime.fromMillisecondsSinceEpoch(1000, isUtc: true));
      c.reopen('celah');
      expect(
        feed(c, [...all, (2 * s, 'x'), (2 * s, 'z'), (3 * s, 'b')]),
        ['x', 'z', 'b'],
      );
      expect(c.marker, isNull);
    });

    test('baris lama yang lebih tua dari ekor awal tidak muncul', () {
      final c = LogCursor();
      feed(c, [(5 * s + 2, 'c'), (5 * s + 3, 'd')]);
      c.reopen('celah');
      expect(
        feed(c, [(5 * s, 'a'), (5 * s + 1, 'b'), (5 * s + 2, 'c'),
            (5 * s + 3, 'd'), (5 * s + 4, 'e')]),
        ['e'],
      );
    });

    test('urutan waktu mundur (stdout/stderr) tetap tanpa ganda', () {
      final c = LogCursor();
      feed(c, [(5 * s + 9, 'err'), (5 * s + 5, 'out')]);
      c.reopen('celah');
      expect(
        feed(c, [(5 * s + 9, 'err'), (5 * s + 5, 'out'), (5 * s + 7, 'baru')]),
        ['baru'],
      );
      expect(c.marker, isNull);
    });

    test('jangkar hilang: penanda celah tetap ada', () {
      final c = LogCursor();
      feed(c, [(s, 'a'), (2 * s, 'b')]);
      c.reopen('celah');
      expect(feed(c, [(9 * s, 'z')]), ['z']);
      expect(c.marker, 'celah');
    });

    test('pesan kubelet tanpa waktu tidak diulang', () {
      final c = LogCursor();
      expect(feed(c, [(null, 'gagal')]), ['gagal']);
      c.reopen(null);
      expect(feed(c, [(null, 'gagal'), (null, 'lain')]), ['lain']);
    });
  });
}
