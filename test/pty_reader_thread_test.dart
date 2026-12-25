// flutter_pty 0.4.2 dengan ackRead: utas pembaca menunggu izin sebelum setiap
// `read`. PTY yang berhenti di tengah keluaran tidak boleh meninggalkan utas
// itu tertahan selamanya.
//
// Probe regresi, bukan bukti drain-nya: di macOS keluarnya shell mencabut
// tty-nya, jadi tes ini juga lulus tanpa drain di TerminalOutputQueue. Berat
// (25 × 5 MB lewat xterm), jadi dilewati suite biasa (tag `probe` di
// dart_test.yaml). Jalankan sendiri:
//   flutter test --run-skipped -t probe test/pty_reader_thread_test.dart
@Tags(['probe'])
library;

import 'dart:io';

import 'package:flutter_pty/flutter_pty.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/session/terminal_output_queue.dart';
import 'package:xterm/xterm.dart';

import 'support/real_pty.dart';

/// Jumlah utas proses tes ini.
int _threads() {
  final r = Process.runSync('/bin/ps', ['-M', '-p', '$pid']);
  // Baris judul tidak dihitung.
  return '${r.stdout}'.trim().split('\n').length - 1;
}

Future<void> _until(bool Function() done, String what) async {
  final w = Stopwatch()..start();
  while (!done()) {
    if (w.elapsed.inSeconds > 20) fail('tidak kunjung: $what');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Satu PTY yang berhenti di tengah keluaran deras. [kill]: dibunuh selagi
/// antreannya penuh dan dijeda, jadi izin bacanya sedang ditahan.
Future<void> _run(String script, {bool kill = false}) async {
  final t = Terminal(maxLines: 1000)..resize(80, 24);
  final q = TerminalOutputQueue(t);
  if (kill) {
    // Baris baru mahal digambar: antreannya penuh dulu.
    q.add('\n' * 600000);
    expect(q.backlog, greaterThan(512 * 1024));
  }
  final pty = Pty.start('/bin/sh', arguments: ['-c', script], ackRead: true);
  var done = false;
  q.pipe(pty.output, ackRead: pty.ackRead, onDone: () => done = true);
  if (kill) {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(q.backlog, greaterThan(128 * 1024), reason: 'masih dijeda');
    pty.kill(ProcessSignal.sigkill);
  }
  await pty.exitCode;
  await _until(() => done, 'keluaran selesai');
  q.dispose();
}

void main() {
  String? skip;
  setUpAll(() async => skip = await loadRealPty());

  test('PTY yang berhenti di tengah keluaran tidak meninggalkan utas',
      () async {
    if (skip != null) return markTestSkipped(skip!);
    // Utas yang dipakai VM untuk pekerjaan lain dibiarkan tenang dulu.
    await _run('true');
    await Future<void>.delayed(const Duration(seconds: 1));
    final before = _threads();
    for (var i = 0; i < 25; i++) {
      await _run('yes | head -c 5000000');
      await _run('exec yes', kill: true);
    }
    final after = await _settledThreads(before);
    // ignore: avoid_print
    print('utas sebelum: $before, sesudah 50 PTY: $after');
    expect(after, lessThanOrEqualTo(before + 2));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('keluaran sesudah shell keluar (proses latar) tetap dibaca habis',
      () async {
    if (skip != null) return markTestSkipped(skip!);
    await _run('true');
    await Future<void>.delayed(const Duration(seconds: 1));
    final before = _threads();
    // Shell-nya keluar seketika; proses latar masih menulis 200 KB ke PTY
    // sesudah port keluarannya ditutup flutter_pty. Tanpa izin baca lagi,
    // pembacanya dan proses latar itu tertahan selamanya.
    const marker = 'hegi-latar-uji';
    for (var i = 0; i < 10; i++) {
      await _run(
        "(trap '' HUP; sleep 0.05; head -c 200000 /dev/zero | tr '\\0' x; "
        ": $marker) & exit 0",
      );
    }
    final after = await _settledThreads(before);
    // ignore: avoid_print
    print('utas sebelum: $before, sesudah 10 PTY berproses latar: $after');
    String left() =>
        '${Process.runSync('/usr/bin/pgrep', ['-f', marker]).stdout}'.trim();
    final w = Stopwatch()..start();
    while (left().isNotEmpty && w.elapsed.inSeconds < 5) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final stuck = left();
    if (stuck.isNotEmpty) Process.runSync('/usr/bin/pkill', ['-f', marker]);
    expect(stuck, isEmpty, reason: 'proses latar selesai menulis');
    expect(after, lessThanOrEqualTo(before + 2));
  }, timeout: const Timeout(Duration(minutes: 2)));
}

/// Jumlah utas sesudah utas yang sedang berhenti diberi waktu.
Future<int> _settledThreads(int before) async {
  var now = _threads();
  final w = Stopwatch()..start();
  while (now > before + 2 && w.elapsed.inSeconds < 5) {
    await Future<void>.delayed(const Duration(milliseconds: 200));
    now = _threads();
  }
  return now;
}
