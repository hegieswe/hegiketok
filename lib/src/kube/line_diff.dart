/// Diff baris (algoritme Myers) untuk edit YAML. Dart murni, tanpa
/// dependensi luar.
library;

import 'dart:typed_data';

enum DiffKind {
  /// Baris ada di kedua teks.
  same,

  /// Baris hanya ada di teks baru.
  added,

  /// Baris hanya ada di teks lama.
  removed,

  /// Ringkasan baris sama yang disembunyikan ([withContext]).
  gap,
}

class DiffLine {
  const DiffLine(
    this.kind,
    this.text, {
    this.oldLine,
    this.newLine,
    this.skipped = 0,
  });

  final DiffKind kind;
  final String text;

  /// Nomor baris (mulai 1) di teks lama; null untuk [DiffKind.added].
  final int? oldLine;

  /// Nomor baris (mulai 1) di teks baru; null untuk [DiffKind.removed].
  final int? newLine;

  /// Jumlah baris yang diringkas, hanya untuk [DiffKind.gap].
  final int skipped;

  @override
  String toString() => switch (kind) {
    DiffKind.same => '  $text',
    DiffKind.added => '+ $text',
    DiffKind.removed => '- $text',
    DiffKind.gap => '… $skipped baris sama',
  };
}

/// Batas jumlah suntingan yang dicari dengan Myers. Lebih dari ini, bagian
/// tengah yang berbeda dilaporkan sebagai satu blok dihapus lalu ditambah:
/// tetap benar, tidak lagi minimal, dan memori serta waktunya terbatas.
const _maxEdits = 1000;

List<String> _split(String s) {
  if (s.isEmpty) return const [];
  final lines = s.split('\n');
  if (lines.last.isEmpty) lines.removeLast();
  return lines;
}

/// Diff baris dari [a] ke [b]. Baris baru di akhir teks tidak dihitung
/// sebagai baris kosong tambahan.
List<DiffLine> diffLines(String a, String b) {
  final x = _split(a), y = _split(b);
  // Baris diubah jadi bilangan supaya perbandingannya murah.
  final ids = <String, int>{};
  final xs = Int32List(x.length), ys = Int32List(y.length);
  for (var i = 0; i < x.length; i++) {
    xs[i] = ids.putIfAbsent(x[i], () => ids.length);
  }
  for (var i = 0; i < y.length; i++) {
    ys[i] = ids.putIfAbsent(y[i], () => ids.length);
  }

  var start = 0;
  while (start < xs.length && start < ys.length && xs[start] == ys[start]) {
    start++;
  }
  var endX = xs.length, endY = ys.length;
  while (endX > start && endY > start && xs[endX - 1] == ys[endY - 1]) {
    endX--;
    endY--;
  }

  final out = <DiffLine>[];
  var oi = 0, ni = 0;
  void same() {
    out.add(DiffLine(DiffKind.same, x[oi], oldLine: oi + 1, newLine: ni + 1));
    oi++;
    ni++;
  }

  void removed() {
    out.add(DiffLine(DiffKind.removed, x[oi], oldLine: oi + 1));
    oi++;
  }

  void added() {
    out.add(DiffLine(DiffKind.added, y[ni], newLine: ni + 1));
    ni++;
  }

  for (var i = 0; i < start; i++) {
    same();
  }
  for (final op in _middle(xs, ys, start, endX, endY)) {
    switch (op) {
      case _Op.same:
        same();
      case _Op.removed:
        removed();
      case _Op.added:
        added();
    }
  }
  while (oi < x.length) {
    same();
  }
  return out;
}

enum _Op { same, removed, added }

/// Langkah dari `xs[s..endX]` ke `ys[s..endY]`, berurutan.
List<_Op> _middle(Int32List xs, Int32List ys, int s, int endX, int endY) {
  final n = endX - s, m = endY - s;
  if (n == 0) return List.filled(m, _Op.added);
  if (m == 0) return List.filled(n, _Op.removed);

  final limit = n + m < _maxEdits ? n + m : _maxEdits;
  final off = limit + 1;
  final v = Int32List(2 * limit + 3);
  // trace[d] = v[-d..d] setelah langkah d.
  final trace = <Int32List>[];
  var found = -1;
  for (var d = 0; d <= limit && found < 0; d++) {
    for (var k = -d; k <= d; k += 2) {
      int px;
      if (k == -d || (k != d && v[off + k - 1] < v[off + k + 1])) {
        px = v[off + k + 1];
      } else {
        px = v[off + k - 1] + 1;
      }
      var py = px - k;
      while (px < n && py < m && xs[s + px] == ys[s + py]) {
        px++;
        py++;
      }
      v[off + k] = px;
      if (px >= n && py >= m) {
        found = d;
        break;
      }
    }
    trace.add(Int32List.fromList(v.sublist(off - d, off + d + 1)));
  }
  if (found < 0) {
    return [...List.filled(n, _Op.removed), ...List.filled(m, _Op.added)];
  }

  final ops = <_Op>[];
  var px = n, py = m;
  for (var d = found; d > 0; d--) {
    final prev = trace[d - 1];
    int at(int k) => prev[k + d - 1];
    final k = px - py;
    final down = k == -d || (k != d && at(k - 1) < at(k + 1));
    final pk = down ? k + 1 : k - 1;
    final sx = at(pk);
    final sy = sx - pk;
    // Ular (baris sama) sesudah suntingan langkah d.
    final ex = down ? sx : sx + 1;
    while (px > ex) {
      ops.add(_Op.same);
      px--;
      py--;
    }
    ops.add(down ? _Op.added : _Op.removed);
    px = sx;
    py = sy;
  }
  while (px > 0) {
    ops.add(_Op.same);
    px--;
    py--;
  }
  return ops.reversed.toList();
}

/// [lines] dengan baris sama yang lebih dari [context] baris dari perubahan
/// diganti satu baris [DiffKind.gap]. Tanpa perubahan → kosong. Celah satu
/// baris tidak diringkas.
List<DiffLine> withContext(List<DiffLine> lines, {int context = 3}) {
  final changed = [
    for (var i = 0; i < lines.length; i++)
      if (lines[i].kind != DiffKind.same) i,
  ];
  if (changed.isEmpty) return const [];
  final keep = List<bool>.filled(lines.length, false);
  for (final i in changed) {
    final from = i - context < 0 ? 0 : i - context;
    final to = i + context >= lines.length ? lines.length - 1 : i + context;
    for (var j = from; j <= to; j++) {
      keep[j] = true;
    }
  }
  final out = <DiffLine>[];
  var i = 0;
  while (i < lines.length) {
    if (keep[i]) {
      out.add(lines[i++]);
      continue;
    }
    var j = i;
    while (j < lines.length && !keep[j]) {
      j++;
    }
    if (j - i == 1) {
      out.add(lines[i]);
    } else {
      out.add(
        DiffLine(
          DiffKind.gap,
          '',
          oldLine: lines[i].oldLine,
          newLine: lines[i].newLine,
          skipped: j - i,
        ),
      );
    }
    i = j;
  }
  return out;
}
