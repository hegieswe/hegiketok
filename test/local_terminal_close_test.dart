// Menutup tab terminal lokal biasa benar-benar menghentikan shell-nya, seperti
// Terminal.app: SIGHUP, lalu SIGKILL bila masih hidup sesudah tenggang waktu.
// Shell sungguhan lewat flutter_pty sungguhan (macOS).
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_pty/flutter_pty.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/terminal/local_terminal_session.dart';

import 'support/real_pty.dart';

/// PTY sungguhan yang menghitung potongan yang dibaca dan izin baca.
class _CountingPty implements Pty {
  _CountingPty(this.inner);
  final Pty inner;
  int chunks = 0;
  int acks = 0;

  @override
  late final Stream<Uint8List> output = inner.output.map((c) {
    chunks++;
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

/// Durasi sleep yang khas: program uji yang tertinggal bisa dikenali.
const _marker = 1717;

void main() {
  String? skip;
  setUpAll(() async => skip = await loadRealPty());

  bool alive(int pid) =>
      Process.runSync('/bin/kill', ['-0', '$pid']).exitCode == 0;

  /// Semua pid yang dimulai tes ini dan belum diketahui berhenti; dibunuh di
  /// akhir apa pun hasilnya. Shell keluar dari sini begitu exitCode-nya
  /// datang, dan yang lain hanya dibunuh bila masih hidup: pid yang sudah
  /// berhenti bisa dipakai ulang proses lain di laptop ini.
  final started = <int>{};
  tearDown(() {
    for (final pid in started) {
      if (alive(pid)) Process.killPid(pid, ProcessSignal.sigkill);
    }
    started.clear();
    // Program uji yang mungkin belum sempat terdaftar (tesnya gagal lebih
    // dulu): ditandai durasi sleep yang khas.
    Process.runSync('/usr/bin/pkill', ['-KILL', '-f', 'sleep $_marker']);
  });

  Future<bool> goneWithin(int pid, Duration limit) async {
    final w = Stopwatch()..start();
    while (w.elapsed < limit) {
      if (!alive(pid)) return true;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return !alive(pid);
  }

  /// Sesi tab biasa dengan [shell] interaktif sebagai pengganti shell login.
  (LocalTerminalSession, _CountingPty Function()) open(List<String> shell) {
    _CountingPty? pty;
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
            final p = Pty.start(
              shell.first,
              arguments: shell.sublist(1),
              environment: {...?environment, 'ENV': '/dev/null', 'PS1': r'$ '},
              rows: rows,
              columns: columns,
              ackRead: ackRead,
            );
            started.add(p.pid);
            unawaited(p.exitCode.then((_) => started.remove(p.pid)));
            return pty = _CountingPty(p);
          },
    )..start();
    session.terminal.resize(80, 24);
    return (session, () => pty!);
  }

  Future<void> waitFor(LocalTerminalSession s, Pattern text) async {
    final w = Stopwatch()..start();
    while (!s.terminal.buffer.getText().contains(text)) {
      if (w.elapsed.inSeconds > 10) fail('tidak muncul: $text');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// Anak langsung [pid].
  List<int> children(int pid) {
    final r = Process.runSync('/usr/bin/pgrep', ['-P', '$pid']);
    return [for (final l in '${r.stdout}'.split('\n')) ?int.tryParse(l.trim())];
  }

  const grace = LocalTerminalSession.closeGrace;
  const margin = Duration(seconds: 2);

  /// Tenggang lebih panjang untuk tes "mati oleh SIGHUP, bukan SIGKILL":
  /// di bawah beban shell bisa butuh lebih dari 1 detik untuk keluar.
  const roomy = Duration(seconds: 3);

  for (final shell in [
    ['/bin/sh', '-i'],
    ['/bin/zsh', '-f', '-i'],
  ]) {
    test(
      '${shell.first} interaktif berhenti oleh SIGHUP saat tab ditutup',
      () async {
        if (skip != null) return markTestSkipped(skip!);
        final (s, pty) = open(shell);
        s.writeInput('echo SIAP\$((40+2))\n');
        await waitFor(s, 'SIAP42');
        final pid = pty().pid;
        unawaited(s.close(grace: roomy));
        s.dispose(); // menunggu penutupan yang sama
        expect(await goneWithin(pid, roomy + margin), isTrue);
        // Berhenti oleh SIGHUP (sh mati oleh sinyalnya, zsh keluar dengan
        // kode 1), bukan oleh SIGKILL sesudah tenggang.
        expect(
          await pty().exitCode,
          isNot(-ProcessSignal.sigkill.signalNumber),
        );
      },
    );
  }

  test('shell yang mengabaikan SIGHUP berhenti oleh SIGKILL', () async {
    if (skip != null) return markTestSkipped(skip!);
    final (s, pty) = open(['/bin/sh', '-i']);
    s.writeInput("trap '' HUP; echo SIAP\$((40+2))\n");
    await waitFor(s, 'SIAP42');
    final pid = pty().pid;
    final w = Stopwatch()..start();
    s.dispose();
    await Future<void>.delayed(grace ~/ 2);
    expect(alive(pid), isTrue, reason: 'SIGHUP diabaikan');
    expect(await goneWithin(pid, grace + margin), isTrue);
    expect(await pty().exitCode, -ProcessSignal.sigkill.signalNumber);
    expect(w.elapsed, greaterThanOrEqualTo(grace));
  });

  test('shell berhenti walau programnya mengabaikan SIGHUP', () async {
    if (skip != null) return markTestSkipped(skip!);
    final (s, pty) = open(['/bin/sh', '-i']);
    // Hanya programnya yang mengabaikan SIGHUP, shell-nya tidak.
    s.writeInput(
      "/bin/sh -c \"trap '' HUP; echo SIAP\$((40+2)); "
      "exec sleep $_marker\"\n",
    );
    await waitFor(s, 'SIAP42');
    final pid = pty().pid;
    final program = children(pid);
    started.addAll(program);
    expect(program, hasLength(1));
    s.dispose();
    expect(await goneWithin(pid, grace + margin), isTrue);
    // Programnya sendiri, seperti job nohup, tidak dihentikan (lihat
    // [LocalTerminalSession.close]); dibunuh di tearDown.
    expect(alive(program.single), isTrue);
  });

  test(
    'ditutup selagi keluaran deras dan antrean dijeda: tidak tergantung',
    () async {
      if (skip != null) return markTestSkipped(skip!);
      final (s, pty) = open(['/bin/sh', '-i']);
      // Baris kosong: lebih cepat diterima daripada digambar.
      s.writeInput("yes ''\n");
      final w = Stopwatch()..start();
      // Dijeda: antrean penuh dan izin baca potongan terakhir ditahan.
      while (s.outputBacklog < 512 * 1024 || pty().chunks - pty().acks != 1) {
        if (w.elapsed.inSeconds > 10) fail('antrean tidak pernah dijeda');
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      final pid = pty().pid;
      final yes = children(pid);
      started.addAll(yes);
      expect(yes, hasLength(1));
      var writes = 0;
      s.terminal.addListener(() => writes++);
      s.dispose();
      expect(await goneWithin(pid, grace + margin), isTrue);
      expect(await goneWithin(yes.single, margin), isTrue);
      // Pembaca PTY dilepas (drain 1 detik), dan tidak ada yang digambar ke
      // terminal yang sudah ditutup.
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(writes, 0);
      expect(s.outputBacklog, 0);
    },
  );

  test('job nohup tetap hidup, seperti di Terminal.app', () async {
    if (skip != null) return markTestSkipped(skip!);
    final (s, pty) = open(['/bin/sh', '-i']);
    s.writeInput(
      'nohup sleep $_marker >/dev/null 2>&1 & echo JOB=\$!\n',
    );
    await waitFor(s, RegExp(r'JOB=\d+'));
    final job = int.parse(
      RegExp(r'JOB=(\d+)').firstMatch(s.terminal.buffer.getText())!.group(1)!,
    );
    started.add(job);
    final pid = pty().pid;
    s.dispose();
    expect(await goneWithin(pid, grace + margin), isTrue);
    expect(alive(job), isTrue, reason: 'nohup tidak ikut dihentikan');
  });

  test(
    'app berhenti: semua shell dihentikan bersamaan, dalam satu tenggang',
    () async {
      if (skip != null) return markTestSkipped(skip!);
      final opened = [
        for (var i = 0; i < 3; i++) open(['/bin/sh', '-i']),
      ];
      for (final (s, _) in opened) {
        s.writeInput("trap '' HUP; echo SIAP\$((40+2))\n");
        await waitFor(s, 'SIAP42');
      }
      // Satu tab sudah ditutup sebelumnya; penutupannya masih berjalan.
      opened.first.$1.dispose();
      // Tenggang 2 detik: satu tenggang per tab (3 × 2 detik) jelas
      // melewati batas 2 × tenggang, dengan ruang cukup di bawah beban.
      const wide = Duration(seconds: 2);
      final w = Stopwatch()..start();
      await LocalTerminalSession.closeAll(grace: wide);
      expect(
        w.elapsed,
        lessThan(wide * 2),
        reason: 'tidak satu tenggang per tab',
      );
      for (final (_, pty) in opened) {
        expect(await goneWithin(pty().pid, margin), isTrue);
      }
      for (final (s, _) in opened.skip(1)) {
        s.dispose();
      }
    },
  );
}
