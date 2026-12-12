// Penyangga log: batas baris dan byte, saringan inkremental, ekspresi yang
// tidak bisa membekukan UI, dan penguraian byte yang tidak dipercaya.
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/log_buffer.dart';
import 'package:nexus_term/src/kube/log_filter.dart';
import 'package:nexus_term/src/kube/log_search.dart';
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

    test('batas waktu berlaku juga di dalam satu baris, hasilnya tetap benar',
        () {
      final r = Random(3);
      const abc = 'abcdxyz0189_,;:';
      final noise = [
        for (var i = 0; i < 15800; i++) abc[r.nextInt(abc.length)],
      ].join();
      for (final (e, hit) in [
        (r'a.{400}q', 'a${'b' * 400}q'),
        (r'[a-dxyz0-9_,;:].{500}q', 'c${'b' * 500}q'),
      ]) {
        // Anggaran nol: berhenti sedini mungkin, tak bergantung laju mesin.
        final buf = LogBuffer(scanBudget: Duration.zero)
          ..addAll([
            line(noise),
            line('$noise${hit.substring(0, 200)}'),
            line('${noise.substring(0, 15000)}$hit'),
          ]);
        buf.view(filter: e, regex: true);
        expect(buf.scanning, isTrue, reason: 'berhenti di tengah baris');
        expect(buf.scanned, 0);
        var rounds = 1;
        while (buf.scanning) {
          if (++rounds == 5) buf.add(line(hit)); // baris baru di tengah kerja
          buf.view(filter: e, regex: true);
        }
        expect([for (final l in buf.view(filter: e, regex: true)) l.seq], [2, 3]);
        expect(buf.scanned, 4);
      }
    });

    test('baris yang sedang diperiksa terbuang: lanjut ke berikutnya', () {
      final buf = LogBuffer(maxLines: 1, scanBudget: Duration.zero)
        ..add(line('abx' * 5000));
      buf.view(filter: r'[ab].{500}q', regex: true);
      expect(buf.scanning, isTrue);
      buf.add(line('a${'b' * 500}q'));
      while (buf.scanning) {
        buf.view(filter: r'[ab].{500}q', regex: true);
      }
      expect(buf.view(filter: r'[ab].{500}q', regex: true), hasLength(1));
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

    test('letak kecocokan sama dengan RegExp Dart pada ekspresi acak', () {
      final r = Random(19);
      const atoms = [
        'a', 'b', '.', r'\d', r'\w', r'\s', '[ab]', '[^a]', '[a-c1]', r'\b',
        r'\B', '^', r'$', '(a|ab)', '(ab|a)', '(?:ab)', 'A', r'\.', '(a|)',
        '(|b)', '1', ' ', 'é', r'[^\w]',
      ];
      const reps = ['', '', '', '*', '+', '?', '{2}', '{1,2}', '*?', '+?', '??'];
      String expr(int depth) {
        final b = StringBuffer();
        for (var i = 0; i <= r.nextInt(4); i++) {
          if (depth < 2 && r.nextInt(4) == 0) {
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

      const chars = 'aabbAB1 .é';
      var exact = 0, found = 0;
      for (var i = 0; i < 6000; i++) {
        final regex = i % 4 != 0;
        final e = regex
            ? expr(0)
            : [for (var k = 0; k <= r.nextInt(3); k++) chars[r.nextInt(10)]]
                  .join();
        final ours = LogFilter(e, regex: regex);
        final theirs = RegExp(
          regex ? e : RegExp.escape(e),
          caseSensitive: false,
        );
        for (var j = 0; j < 8; j++) {
          final s = [
            for (var k = r.nextInt(14); k > 0; k--) chars[r.nextInt(10)],
          ].join();
          final got = ours.ranges(s);
          if (got == null) continue; // letaknya tidak bisa dipastikan
          exact++;
          final want = [
            for (final m in theirs.allMatches(s))
              if (m.end > m.start) (m.start, m.end),
          ];
          found += want.length;
          expect(got, want, reason: '/$e/ pada "$s"');
        }
      }
      expect(exact, greaterThan(30000));
      expect(found, greaterThan(20000));
    });

    test('letak kecocokan: pekerjaannya terbatas, terlalu berat = null', () {
      // Tiap kecocokan harus melihat sampai akhir baris: kuadratik.
      final line = 'a' * 16000;
      final sw = Stopwatch()..start();
      expect(LogFilter('a.*z|a', regex: true).ranges(line), isNull);
      expect(LogFilter('(a|b).{500}q', regex: true).ranges(line), isNull);
      expect(LogFilter('(', regex: true).ranges(line), isNull);
      expect(LogFilter('(a*)*b', regex: true).ranges('ab'), isNull);
      // Pengaman longgar saja; tanpa batas ini bermenit-menit.
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
      expect(LogFilter('jarum').ranges('${'x' * 15000} Jarum'), [
        (15001, 15006),
      ]);
    });

    test('dihentikan dan dilanjutkan di mana pun: hasilnya sama', () {
      final r = Random(5);
      const exprs = [
        r'a.{3}b', r'\bab\b', r'^b.*a$', r'(a|bb)+-$', r'é.?b', r'[ab]{4}',
      ];
      for (var i = 0; i < 3000; i++) {
        final e = exprs[i % exprs.length];
        final s = [
          for (var k = r.nextInt(14); k > 0; k--) 'aabb-é '[r.nextInt(7)],
        ].join();
        final f = LogFilter(e, regex: true);
        bool? hit;
        var calls = 0;
        while ((hit = f.resume(s, () => r.nextBool())) == null) {
          expect(++calls, lessThanOrEqualTo(s.length), reason: 'selalu maju');
        }
        expect(hit, RegExp(e, caseSensitive: false).hasMatch(s),
            reason: '/$e/ pada "$s"');
      }
    });

    test('teks biasa di baris panjang: lewat batas jendela, bisa dilanjutkan',
        () {
      for (final at in [0, 1000, 1020, 1023, 1024, 2047, 5000, 8990]) {
        final s = '${'a' * at}JaRuM${'a' * (8995 - at)}';
        final f = LogFilter('jarum');
        var calls = 1;
        bool? hit;
        while ((hit = f.resume(s, () => true)) == null) {
          calls++;
        }
        expect(hit, isTrue, reason: '$at');
        expect(calls, at ~/ 1024 + 1);
      }
      expect(LogFilter('jarum').matches('jaru' * 4000), isFalse);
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

  group('LogSearch', () {
    List<int> hits(LogSearch s) => [for (var i = 0; i < s.count; i++) s.seqAt(i)];

    test('mencari di baris yang tampil, bertahap, mengikuti pembuangan', () {
      final buf = LogBuffer(maxLines: 6)
        ..addAll([for (var i = 0; i < 6; i++) line(i.isEven ? 'ada' : 'lain')])
        ..add(LogLine.marker(a, 'ada penanda'));
      final s = LogSearch('ADA')..update(buf.view(), buf.epoch);
      expect(hits(s), [2, 4]); // 0 terbuang; penanda bukan isi log
      expect(s.scanning, isFalse);
      final before = s.scanned;
      buf.add(line('ada lagi'));
      s.update(buf.view(), buf.epoch);
      expect(s.scanned, before + 1);
      expect(hits(s), [2, 4, 7]);
      expect(s.contains(4), isTrue);
      expect(s.contains(5), isFalse);
      // Saringan berganti: hanya yang tampil.
      s.update(buf.view(filter: 'lagi'), buf.epoch);
      expect(hits(s), [7]);
      s.update(buf.view(), buf.epoch);
      expect(hits(s), [2, 4, 7]);
      buf.removeSource(a);
      s.update(buf.view(), buf.epoch);
      expect(s.count, 0);
    });

    test('anggaran habis: sebagian, dilanjutkan, hasil akhirnya benar', () {
      final buf = LogBuffer()
        ..addAll([
          for (var i = 0; i < 20; i++)
            line('${'abcd' * 900}${i % 3 == 0 ? 'a${'b' * 200}q' : ''}'),
        ]);
      final s = LogSearch('[ac].{200}q', regex: true, budget: Duration.zero)
        ..update(buf.view(), buf.epoch);
      expect(s.scanning, isTrue);
      expect(s.count, 0);
      var rounds = 0;
      while (s.scanning) {
        s.update(buf.view(), buf.epoch);
        expect(++rounds, lessThan(200000));
      }
      expect(hits(s), [for (var i = 0; i < 20; i += 3) i]);
    });

    test('ekspresi salah: galat, tidak ada yang cocok', () {
      final buf = LogBuffer()..add(line('x'));
      final s = LogSearch('(', regex: true)..update(buf.view(), buf.epoch);
      expect(s.error, isNotNull);
      expect((s.count, s.scanning), (0, false));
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

    // Pembersih lama (RegExp), patokan hasil: yang baru harus sama persis.
    String reference(String text) {
      final escapes = RegExp(
        '(?:\x1b\\[|\x9b)[0-?]*[ -/]*[@-~]'
        '|(?:\x1b\\]|\x9d)[^\x07\x1b\x9c]*(?:\x07|\x1b\\\\|\x9c)'
        '|\x1b[PX^_][^\x1b\x9c]*(?:\x1b\\\\|\x9c)'
        '|\x1b[ -/]*[0-~]',
      );
      return text
          .replaceFirst(RegExp(r'\r+$'), '')
          .replaceAll(escapes, '')
          .replaceAll(RegExp('[\r\u2028\u2029]'), ' ')
          .replaceAll(
            RegExp('[\x00-\x08\x0a-\x1f\x7f-\x9f\u200e\u200f\u061c'
                '\u202a-\u202e\u2066-\u2069]'),
            '',
          );
    }

    test('hasil pembersihan sama dengan patokan untuk masukan acak', () {
      final r = Random(11);
      const parts = [
        '\x1b', '\x1b[', '\x1b]', '\x1bP', '\x1bX', '\x1b^', '\x1b_',
        '\x1b\\', '\x9b', '\x9d', '\x9c', '\x90', '\x98', '\x9e', '\x9f',
        '\x07', '\r', '\t', '\x00', '\x7f', '31', ';', '?', ' ', '/', '(',
        'm', 'K', '~', '@', '[', ']', '\\', 'P', 'a', 'é', '€', '\u2028',
        '\u202e', '\u200f', '0',
      ];
      for (var i = 0; i < 60000; i++) {
        final s = [
          for (var k = r.nextInt(14); k > 0; k--) parts[r.nextInt(parts.length)],
        ].join();
        expect(sanitizeLogText(s), reference(s), reason: jsonEncode(s));
      }
    });

    test('U+061C ikut dibuang', () {
      expect(sanitizeLogText('a\u061cb'), 'ab');
    });

    // Setiap jenis escape: 7-bit dan C1, tidak diakhiri, bersarang, campur.
    const hostile = {
      'CSI': '\x1b[', 'CSI C1': '\x9b', 'CSI parameter': '\x1b[1;2 ',
      'CSI C1 parameter': '\x9b1 ', 'OSC': '\x1b]', 'OSC C1': '\x9d',
      'OSC isi': '\x1b]ab', 'OSC C1 isi': '\x9dab', 'DCS': '\x1bP',
      'DCS C1': '\x90', 'SOS': '\x1bX', 'SOS C1': '\x98', 'PM': '\x1b^',
      'PM C1': '\x9e', 'APC': '\x1b_', 'APC C1': '\x9f',
      'DCS berisi BEL': '\x1bP\x07', 'ESC': '\x1b', 'ESC antara': '\x1b   ',
      'CR': '\r', 'CR di tengah': '\ra', 'CR lalu ESC': '\r\x1b]',
      'campur': '\x9d\x1bP\x9b1\x1b]\x90\x1b^', 'ST': '\x1b\\',
      'OSC C1 lalu DCS': '\x9d\x9d\x1bP',
    };

    test('waktu pembersihan sebanding dengan panjang baris', () {
      // Panjang 8x: linear ~8x, kuadratik ~64x. Waktu tersingkat dari
      // beberapa ulangan, supaya gangguan mesin tidak terhitung.
      int best(String s) {
        var m = 1 << 60;
        for (var i = 0; i < 5; i++) {
          final sw = Stopwatch()..start();
          for (var k = 0; k < 4; k++) {
            sanitizeLogText(s);
          }
          m = min(m, sw.elapsedMicroseconds);
        }
        return max(m, 1);
      }

      final bad = <String, int>{};
      for (final MapEntry(key: name, value: unit) in hostile.entries) {
        String of(int n) => (unit * (n ~/ unit.length + 1)).substring(0, n);
        best(of(2048));
        var ratio = 1 << 30;
        for (var go = 0; go < 3 && ratio > 24; go++) {
          ratio = min(ratio, best(of(16384)) ~/ best(of(2048)));
        }
        if (ratio > 24) bad[name] = ratio;
      }
      expect(bad, isEmpty);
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
