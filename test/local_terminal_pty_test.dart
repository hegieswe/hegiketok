// Terminal lokal biasa dengan flutter_pty sungguhan: selama antrean gambar
// tertinggal, PTY berhenti dibaca (ackRead), jadi keluaran deras tidak
// menumpuk di memori dan Ctrl-C menghentikannya segera.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_pty/flutter_pty.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/terminal/local_terminal_session.dart';

import 'support/real_pty.dart';

/// PTY sungguhan yang dihitung: potongan yang sampai ke pembacanya dan izin
/// baca yang diberikan.
class _CountingPty implements Pty {
  _CountingPty(this.inner);
  final Pty inner;
  int chunks = 0;
  int bytes = 0;
  int acks = 0;

  @override
  late final Stream<Uint8List> output = inner.output.map((c) {
    chunks++;
    bytes += c.length;
    return c;
  });
  @override
  void ackRead() {
    acks++;
    inner.ackRead();
  }

  @override
  Future<int> get exitCode => inner.exitCode;
  @override
  int get pid => inner.pid;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) =>
      inner.kill(signal);
  @override
  void resize(int rows, int cols) => inner.resize(rows, cols);
  @override
  void write(Uint8List data) => inner.write(data);
  @override
  String get executable => inner.executable;
  @override
  List<String> get arguments => inner.arguments;
}

void main() {
  String? skip;
  setUpAll(() async => skip = await loadRealPty());

  late _CountingPty pty;
  bool? ackRequested;

  LocalTerminalSession start(String script) {
    final session = LocalTerminalSession(
      startPty:
          (
            exe, {
            arguments = const [],
            workingDirectory,
            environment,
            rows = 25,
            columns = 80,
            ackRead = false,
          }) {
            ackRequested = ackRead;
            return pty = _CountingPty(
              Pty.start(
                '/bin/sh',
                arguments: ['-c', script],
                environment: environment,
                rows: rows,
                columns: columns,
                ackRead: ackRead,
              ),
            );
          },
    )..start();
    session.terminal.resize(80, 24);
    return session;
  }

  Future<void> quiet(LocalTerminalSession s, {int seconds = 10}) async {
    final w = Stopwatch()..start();
    var last = -1;
    for (var same = 0; same < 5;) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      same = pty.bytes == last && s.outputBacklog == 0 ? same + 1 : 0;
      last = pty.bytes;
      if (w.elapsed.inSeconds > seconds) fail('keluaran tidak berhenti');
    }
  }

  test('yes: yang diterima tetapi belum digambar tetap terbatas', () async {
    if (skip != null) return markTestSkipped(skip!);
    final s = start('exec yes');
    addTearDown(() {
      pty.kill(ProcessSignal.sigkill);
      s.dispose();
    });
    var maxBacklog = 0;
    var maxUnacked = 0;
    var heldWhileFull = false;
    final w = Stopwatch()..start();
    while (w.elapsed < const Duration(milliseconds: 1500)) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
      final unacked = pty.chunks - pty.acks;
      if (s.outputBacklog > maxBacklog) maxBacklog = s.outputBacklog;
      if (unacked > maxUnacked) maxUnacked = unacked;
      if (unacked == 1 && s.outputBacklog > 512 * 1024) heldWhileFull = true;
    }
    expect(ackRequested, isTrue);
    expect(pty.bytes, greaterThan(1024 * 1024), reason: 'yes harus deras');
    // Satu potongan PTY (1 KB) paling banyak di atas batas atas antrean.
    expect(maxBacklog, lessThanOrEqualTo(512 * 1024 + 1024));
    // Pembaca PTY menunggu izin: paling banyak satu potongan tertunda.
    expect(maxUnacked, lessThanOrEqualTo(1));
    expect(heldWhileFull, isTrue, reason: 'izin ditahan selama dijeda');
  });

  test('Ctrl-C menghentikan keluaran deras dengan segera', () async {
    if (skip != null) return markTestSkipped(skip!);
    final s = start('yes; sleep 30');
    addTearDown(() {
      pty.kill(ProcessSignal.sigkill);
      s.dispose();
    });
    await Future<void>.delayed(const Duration(seconds: 1));
    bool yesRunning() =>
        Process.runSync('/usr/bin/pgrep', ['-P', '${pty.pid}', 'yes'])
            .exitCode ==
        0;
    expect(yesRunning(), isTrue);
    final w = Stopwatch()..start();
    s.writeInput('\x03');
    // Bukti Ctrl-C sampai: `yes` berhenti seketika, berapa pun yang masih
    // mengantre untuk digambar (masukan tidak ikut dijeda).
    while (yesRunning()) {
      if (w.elapsed > const Duration(milliseconds: 1500)) {
        fail('yes masih berjalan sesudah Ctrl-C');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    // Sisanya (antrean paling banyak 512 K dan isi PTY) tergambar, dengan
    // batas longgar: menggambar baris sebanyak itu lambat di bawah beban.
    await quiet(s, seconds: 20);
    final bytesAfter = pty.bytes;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(pty.bytes, bytesAfter, reason: 'tidak ada keluaran lagi');
  });

  test('[sesi berakhir] tampil sesudah semua keluarannya', () async {
    if (skip != null) return markTestSkipped(skip!);
    // Sejuta baris: keluarannya masih mengalir saat shell keluar.
    final s = start("yes '' | head -n 1000000; echo AKHIR; exit 3");
    addTearDown(s.dispose);
    await pty.exitCode;
    await quiet(s);
    final text = s.terminal.buffer.getText().trimRight();
    expect(text, endsWith('\nAKHIR\n\n[sesi berakhir — kode 3]'));
  });
}
