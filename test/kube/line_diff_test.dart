// Diff baris (Myers) untuk edit YAML: benar, minimal untuk kasus klasik,
// nomor baris lama/baru, ringkasan konteks, dan cepat untuk 5.000 baris.
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/line_diff.dart';

String _text(List<String> lines) =>
    lines.isEmpty ? '' : '${lines.join('\n')}\n';

/// Teks lama dan baru disusun kembali dari diff.
(String, String) _rebuild(List<DiffLine> d) => (
  _text([
    for (final l in d)
      if (l.kind != DiffKind.added) l.text,
  ]),
  _text([
    for (final l in d)
      if (l.kind != DiffKind.removed) l.text,
  ]),
);

int _edits(List<DiffLine> d) => d.where((l) => l.kind != DiffKind.same).length;

void main() {
  test('teks sama: semua baris sama, bernomor lama dan baru', () {
    final d = diffLines('a\nb\nc\n', 'a\nb\nc\n');
    expect(d.map((l) => l.kind), everyElement(DiffKind.same));
    expect(d.map((l) => (l.oldLine, l.newLine)), [(1, 1), (2, 2), (3, 3)]);
  });

  test('baris diganti: dihapus lalu ditambah, nomor masing-masing', () {
    final d = diffLines('a\nb\nc\n', 'a\nB\nc\n');
    expect(
      [for (final l in d) (l.kind, l.text, l.oldLine, l.newLine)],
      [
        (DiffKind.same, 'a', 1, 1),
        (DiffKind.removed, 'b', 2, null),
        (DiffKind.added, 'B', null, 2),
        (DiffKind.same, 'c', 3, 3),
      ],
    );
  });

  test('tambah di awal dan hapus di akhir', () {
    final d = diffLines('a\nb\n', 'x\na\n');
    expect(
      [for (final l in d) (l.kind, l.text)],
      [(DiffKind.added, 'x'), (DiffKind.same, 'a'), (DiffKind.removed, 'b')],
    );
  });

  test('teks kosong', () {
    expect(diffLines('', ''), isEmpty);
    expect(diffLines('', 'a\n').single.kind, DiffKind.added);
    expect(diffLines('a\n', '').single.kind, DiffKind.removed);
  });

  test('tanpa baris baru di akhir tetap dihitung sebagai baris', () {
    final d = diffLines('a\nb', 'a\nb\n');
    expect(d.map((l) => l.kind), everyElement(DiffKind.same));
  });

  test('minimal untuk contoh klasik Myers (ABCABBA → CBABAC: 5 suntingan)', () {
    final d = diffLines(_text('ABCABBA'.split('')), _text('CBABAC'.split('')));
    expect(_edits(d), 5);
    expect(_rebuild(d), (
      _text('ABCABBA'.split('')),
      _text('CBABAC'.split('')),
    ));
  });

  test('acak: diff selalu menyusun kembali kedua teks', () {
    final r = Random(7);
    for (var i = 0; i < 200; i++) {
      List<String> gen() {
        final n = r.nextInt(30);
        return [for (var j = 0; j < n; j++) 'l${r.nextInt(6)}'];
      }

      final a = gen(), b = gen();
      final d = diffLines(_text(a), _text(b));
      expect(_rebuild(d), (_text(a), _text(b)));
      // Nomor baris naik berurutan.
      final olds = [for (final l in d) ?l.oldLine];
      final news = [for (final l in d) ?l.newLine];
      expect(olds, [for (var j = 1; j <= a.length; j++) j]);
      expect(news, [for (var j = 1; j <= b.length; j++) j]);
    }
  });

  group('5.000 baris', () {
    final base = [for (var i = 0; i < 5000; i++) '  key$i: value-$i'];

    test('perubahan tersebar < 200 ms', () {
      final edited = List.of(base);
      for (var i = 0; i < 5000; i += 97) {
        edited[i] = '  key$i: changed';
      }
      edited.insert(2500, '  baru: ya');
      edited.removeAt(4000);
      final a = _text(base), b = _text(edited);
      diffLines(a, b); // pemanasan JIT
      final sw = Stopwatch()..start();
      final d = diffLines(a, b);
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(200));
      expect(_rebuild(d), (a, b));
      expect(_edits(d), lessThan(200));
    });

    test('isi berbeda seluruhnya tetap < 200 ms dan benar', () {
      final other = [for (var i = 0; i < 5000; i++) '  other$i: x'];
      final a = _text(base), b = _text(other);
      diffLines(a, b);
      final sw = Stopwatch()..start();
      final d = diffLines(a, b);
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(200));
      expect(_rebuild(d), (a, b));
    });
  });

  group('withContext', () {
    test('baris sama yang jauh dari perubahan diringkas', () {
      final a = [for (var i = 0; i < 20; i++) 'l$i'];
      final b = List.of(a)..[10] = 'X';
      final rows = withContext(diffLines(_text(a), _text(b)), context: 2);
      expect(
        [for (final r in rows) (r.kind, r.text, r.skipped)],
        [
          (DiffKind.gap, '', 8),
          (DiffKind.same, 'l8', 0),
          (DiffKind.same, 'l9', 0),
          (DiffKind.removed, 'l10', 0),
          (DiffKind.added, 'X', 0),
          (DiffKind.same, 'l11', 0),
          (DiffKind.same, 'l12', 0),
          (DiffKind.gap, '', 7),
        ],
      );
    });

    test('tanpa perubahan: kosong', () {
      expect(withContext(diffLines('a\nb\n', 'a\nb\n')), isEmpty);
    });

    test('celah pendek tidak diringkas', () {
      final a = ['a', 'b', 'c', 'd', 'e'];
      final b = ['A', 'b', 'c', 'd', 'E'];
      final rows = withContext(diffLines(_text(a), _text(b)), context: 1);
      expect(rows.any((r) => r.kind == DiffKind.gap), isFalse);
    });
  });
}
