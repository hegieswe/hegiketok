// Ukuran biaya saringan keluaran di jalur `cat` berkas besar: teks bercampur
// warna lewat xterm langsung dibanding lewat saringan dan penggambaran per
// potong. Hanya berjalan bila diminta, mis.
//   HEGI_BENCH=1 flutter test test/terminal_output_benchmark_test.dart
// HEGI_BENCH_MB mengganti ukurannya (bawaan 20). Angkanya dicetak; batasnya
// longgar supaya tidak goyah di laptop yang sibuk.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/session/terminal_output_filter.dart';
import 'package:nexus_term/src/session/terminal_output_queue.dart';
import 'package:xterm/xterm.dart';

const _e = '\x1b';

/// Potongan sebesar paket kanal SSH.
List<String> _chunks(int bytes) {
  const lines = [
    '$_e[32m2026-12-25T10:00:00Z$_e[0m $_e[1;34mINFO$_e[0m '
        'server: permintaan selesai dalam 12ms (200) jalur=/api/v1/x\r\n',
    'export function hitung(a, b) { return a + b * 2; } // komentar biasa\r\n',
    '$_e[31mERROR$_e[39m galat: koneksi ditolak oleh 10.0.0.1:5432 漢字 é\r\n',
    '  -rw-r--r--  1 user  staff   4096 Dec 25 10:00 $_e[01;34mfolder$_e[0m\r\n',
    'teks biasa tanpa warna sama sekali yang cukup panjang untuk satu baris\r\n',
    '$_e[38;5;208mjingga$_e[0m dan $_e[38;2;10;200;30mhijau$_e[0m 😀 selesai\r\n',
  ];
  final all = StringBuffer();
  for (var i = 0; all.length < bytes; i++) {
    all.write(lines[i % lines.length]);
  }
  final text = all.toString();
  return [
    for (var i = 0; i < text.length; i += 32768)
      text.substring(i, i + 32768 > text.length ? text.length : i + 32768),
  ];
}

Terminal _terminal() => Terminal(maxLines: 10000)..resize(160, 48);

double _mbps(int chars, Duration d) =>
    chars / (1024 * 1024) / (d.inMicroseconds / 1e6);

void main() {
  final mb = int.tryParse(Platform.environment['HEGI_BENCH_MB'] ?? '') ?? 20;
  late final chunks = _chunks(mb * 1024 * 1024);
  late final total = chunks.fold<int>(0, (n, c) => n + c.length);

  Duration time(void Function() run) {
    final w = Stopwatch()..start();
    run();
    return w.elapsed;
  }

  test('saringan tidak memperlambat cat berkas besar secara berarti',
      skip: Platform.environment['HEGI_BENCH'] == null
          ? 'tolok ukur: jalankan dengan HEGI_BENCH=1'
          : null, () async {
    // Pemanasan JIT untuk semua jalur.
    final warm = _chunks(512 * 1024);
    final wt = _terminal();
    for (final c in warm) {
      wt.write(c);
    }
    final wf = TerminalOutputFilter();
    for (final c in warm) {
      final safe = wf.add(c);
      for (var i = 0; i < safe.length;) {
        final end = terminalPieceEnd(safe, i);
        writeTerminalPiece(wt, safe.substring(i, end));
        i = end;
      }
    }

    final plain = time(() {
      final t = _terminal();
      for (final c in chunks) {
        t.write(c);
      }
    });

    final filterOnly = time(() {
      final f = TerminalOutputFilter();
      for (final c in chunks) {
        f.add(c);
      }
    });

    final filtered = time(() {
      final t = _terminal();
      final f = TerminalOutputFilter();
      for (final c in chunks) {
        final safe = f.add(c);
        for (var i = 0; i < safe.length;) {
          final end = terminalPieceEnd(safe, i);
          writeTerminalPiece(t, safe.substring(i, end));
          i = end;
        }
      }
    });

    // Jalur lengkap seperti di app: antrean dengan jeda untuk UI.
    final queued = await () async {
      final t = _terminal();
      final q = TerminalOutputQueue(t);
      final w = Stopwatch()..start();
      for (final c in chunks) {
        q.add(c);
        await Future<void>.delayed(Duration.zero);
      }
      while (q.backlog > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(t.buffer.getText(), contains('selesai'));
      q.dispose();
      return w.elapsed;
    }();

    String row(String name, Duration d) =>
        '${name.padRight(30)} ${d.inMilliseconds.toString().padLeft(6)} ms'
        '  ${_mbps(total, d).toStringAsFixed(1).padLeft(6)} MB/s';
    // ignore: avoid_print
    print([
      'Keluaran ${(total / 1024 / 1024).toStringAsFixed(1)} MB '
          '(${chunks.length} potongan 32 KB):',
      row('xterm langsung', plain),
      row('saringan saja', filterOnly),
      row('saringan + per potong', filtered),
      row('antrean lengkap', queued),
    ].join('\n'));

    expect(filtered.inMicroseconds, lessThan(plain.inMicroseconds * 2));
  }, timeout: const Timeout(Duration(minutes: 5)));
}
