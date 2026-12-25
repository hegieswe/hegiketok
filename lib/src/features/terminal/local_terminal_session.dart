import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_pty/flutter_pty.dart';
import 'package:xterm/xterm.dart';

import '../../session/pty_command.dart';
import '../../session/terminal_output_queue.dart';
import '../../session/terminal_session.dart';

export '../../session/pty_command.dart';

/// Shell yang disiapkan app, pengganti shell biasa di [LocalTerminalSession].
class LocalLaunch {
  const LocalLaunch({
    required this.executable,
    required this.arguments,
    required this.environment,
    required this.start,
    required this.onInput,
    required this.onOsc,
    required this.onExit,
  });

  final String executable;
  final List<String> arguments;

  /// Lengkap: variabel app yang tidak ada di sini tidak sampai ke shell-nya.
  final Map<String, String> environment;

  /// Boleh melempar; galatnya sampai ke [onExit].
  final PtyStarter start;

  /// Setiap masukan, dari jalur mana pun, tepat sebelum ditulis ke PTY.
  /// false = masukannya dibuang.
  final bool Function(String data) onInput;
  final void Function(String code, List<String> args) onOsc;

  /// Sekali, saat shell-nya berhenti, atau tidak bisa dimulai ([error]).
  final void Function(int? code, Object? error) onExit;
}

/// Sesi terminal LOKAL: menjalankan shell asli pengguna (zsh/bash di
/// macOS/Linux, cmd di Windows) dan menyambungkannya ke [Terminal] xterm.
///
/// Fondasi "local-first": berjalan di mesin pengguna, tanpa server.
class LocalTerminalSession implements TerminalSession {
  LocalTerminalSession({this.launch, @visibleForTesting PtyStarter? startPty})
    : _startPty = startPty ?? Pty.start;

  /// null = shell login pengguna, seperti biasa.
  final LocalLaunch? launch;

  /// Pemulai PTY shell biasa (tanpa [launch]).
  final PtyStarter _startPty;

  @override
  final Terminal terminal = Terminal(maxLines: 10000);

  Pty? _pty;

  /// Keluaran shell menuju [terminal], disaring dan digambar per potong.
  TerminalOutputQueue? _output;

  /// Karakter keluaran yang sudah diterima tetapi belum digambar.
  @visibleForTesting
  int get outputBacklog => _output?.backlog ?? 0;

  /// Shell lokal selalu "tersambung" (berjalan di mesin ini, tanpa jaringan).
  final ValueNotifier<bool> _connected = ValueNotifier(true);

  @override
  ValueListenable<bool> get connected => _connected;

  /// Keran input synchronized-input (di-set oleh split pane).
  void Function(String data)? _onUserInput;

  @override
  set onUserInput(void Function(String data)? cb) => _onUserInput = cb;

  @override
  void writeInput(String data) {
    if (data.isEmpty) return;
    if (launch != null) return _launchInput(data);
    if (_closed) return;
    _pty?.write(const Utf8Encoder().convert(data));
  }

  @override
  bool get isLocal => true;

  @override
  String get title => 'Local';

  @override
  void start() {
    // PENTING: shell TIDAK diluncurkan di sini. Pada saat start() dipanggil
    // (ketika tab dibuat), [TerminalView] belum di-layout sehingga ukuran
    // sebenarnya belum diketahui — [Terminal] masih memakai default 80×24.
    // Kalau shell diluncurkan dengan ukuran itu lalu diubah belakangan, zsh
    // sudah terlanjur mencetak prompt pertamanya memakai lebar yang salah,
    // dan penanda akhir-baris "%" (PROMPT_EOL_MARK) tak ikut terhapus →
    // tersisa sebagai "%" terbalik di pojok kiri atas.
    //
    // Solusi: tunda peluncuran sampai onResize pertama dari layout memberi
    // ukuran nyata, sehingga zsh memakai lebar yang benar sejak prompt
    // pertama. `Terminal.resize()` selalu memanggil onResize (tanpa guard),
    // jadi callback ini dijamin terpicu saat view di-layout.
    terminal.onResize = _handleResize;
  }

  void _handleResize(int width, int height, int pixelWidth, int pixelHeight) {
    // Sesudah ditutup: tidak memulai shell, dan tidak mengubah ukuran PTY
    // yang sedang dihentikan (fd-nya bisa sudah ditutup dan dipakai ulang).
    if (_closed) return;
    final pty = _pty;
    if (pty == null) {
      final launch = this.launch;
      launch == null
          ? _spawn(width, height)
          : _spawnLaunch(launch, width, height);
    } else {
      pty.resize(height, width);
    }
  }

  void _spawn(int columns, int rows) {
    final pty = _startPty(
      _resolveShell(),
      columns: columns,
      rows: rows,
      environment: {
        ...Platform.environment,
        'TERM': 'xterm-256color',
      },
      ackRead: true,
    );
    _pty = pty;
    _running = true;
    _live.add(this);

    // shell -> terminal, lewat saringan: program apa pun bisa mencetak urutan
    // escape yang membekukan xterm (mis. `cat` berkas biner).
    final output = _output = TerminalOutputQueue(terminal);
    output.pipe(pty.output, onDone: output.finish, ackRead: pty.ackRead);

    // terminal -> shell (sambil menyalurkan ke keran synchronized-input)
    terminal.onOutput = (data) {
      if (_closed) return;
      _onUserInput?.call(data);
      pty.write(const Utf8Encoder().convert(data));
    };

    _exited = pty.exitCode.then((code) {
      _running = false;
      _live.remove(this);
      // Sesudah sisa keluarannya, supaya pesannya di baris terakhir.
      output.addAfterSources(
        '\r\n\x1b[90m[sesi berakhir — kode $code]\x1b[0m\r\n',
      );
    });
  }

  /// Selesai saat shell-nya berhenti (null = belum pernah dimulai).
  Future<void>? _exited;
  bool _running = false;
  bool _closed = false;
  Future<void>? _closing;

  /// Shell biasa (tanpa [launch]) yang masih berjalan, termasuk yang tabnya
  /// sudah ditutup tetapi shell-nya belum berhenti.
  static final _live = <LocalTerminalSession>{};

  /// Tenggang antara SIGHUP dan SIGKILL.
  static const closeGrace = Duration(seconds: 1);

  /// Shell pernah dimulai.
  bool get started => _exited != null;

  // --- Shell dari [launch] --------------------------------------------------

  void _spawnLaunch(LocalLaunch launch, int columns, int rows) {
    if (_closed || started) return;
    final (exe, args) = exactEnvironmentCommand(
      launch.executable,
      launch.arguments,
      launch.environment,
    );
    terminal.onPrivateOSC = launch.onOsc;
    final Pty pty;
    try {
      pty = launch.start(
        exe,
        arguments: args,
        workingDirectory: launch.environment['HOME'],
        environment: launch.environment,
        rows: rows,
        columns: columns,
        ackRead: true,
      );
    } catch (e) {
      _exited = Future.value();
      // Dipanggil dari tengah layout: pendengarnya belum boleh menggambar.
      scheduleMicrotask(() => launch.onExit(null, e));
      return;
    }
    _pty = pty;
    _running = true;
    // Isinya bisa dari mana saja (mis. `kubectl logs`), dan xterm bisa
    // membeku karena satu urutan escape.
    final output = _output = TerminalOutputQueue(terminal);
    output.pipe(pty.output, onDone: output.finish, ackRead: pty.ackRead);
    terminal.onOutput = _launchInput;
    _exited = pty.exitCode.then((code) {
      _running = false;
      launch.onExit(code, null);
    });
  }

  void _launchInput(String data) {
    if (!_running || _closed || !launch!.onInput(data)) return;
    _onUserInput?.call(data);
    _pty!.write(const Utf8Encoder().convert(data));
  }

  /// Hentikan shell-nya dan tunggu sampai berhenti, seperti Terminal.app
  /// menutup jendela: SIGHUP, lalu SIGKILL bila masih hidup sesudah [grace].
  /// Boleh berulang; panggilan berikutnya menunggu penutupan yang pertama.
  ///
  /// SIGHUP, bukan SIGTERM: shell interaktif mengabaikan SIGTERM, sedangkan
  /// SIGHUP diteruskannya ke job-nya. Sinyal hanya ke shell (pid-nya), bukan
  /// ke seluruh grup proses: program yang mengabaikan SIGHUP, misalnya yang
  /// dijalankan dengan `nohup`, tetap hidup, sama seperti di Terminal.app.
  Future<void> close({Duration grace = closeGrace}) {
    _closed = true;
    return _closing ??= _stop(grace);
  }

  Future<void> _stop(Duration grace) async {
    final pty = _pty;
    final exited = _exited;
    if (pty == null || exited == null) return;
    for (final signal in [ProcessSignal.sighup, ProcessSignal.sigkill]) {
      // Kabar keluar yang sudah mengantre ditangani dulu: pid shell yang sudah
      // berhenti bisa dipakai ulang proses lain. Tidak bisa ditutup sepenuhnya
      // (waitpid milik flutter_pty), hanya dipersempit.
      if (signal == ProcessSignal.sigkill) {
        await Future<void>.delayed(Duration.zero);
      }
      if (!_running) return;
      pty.kill(signal);
      await exited.timeout(grace, onTimeout: () {});
    }
  }

  /// App akan berhenti: semua shell biasa dihentikan bersamaan dengan
  /// [close], jadi paling lama sekitar satu [grace], berapa pun jumlah tabnya.
  /// Shell dari [launch] ditutup pemiliknya (terminal kubectl).
  static Future<void> closeAll({Duration grace = closeGrace}) =>
      Future.wait([for (final s in [..._live]) s.close(grace: grace)]);

  /// Tidak menunggu shell-nya berhenti (lihat [close]): penutupannya tetap
  /// berjalan sesudah tabnya hilang. Antrean keluaran yang di-dispose tetap
  /// membaca PTY sampai habis, jadi shell yang sedang menulis tidak tertahan.
  @override
  void dispose() {
    _output?.dispose();
    unawaited(close());
    _connected.value = false;
    if (launch == null) _connected.dispose();
  }

  static String _resolveShell() {
    if (Platform.isWindows) {
      return Platform.environment['COMSPEC'] ?? r'C:\Windows\System32\cmd.exe';
    }
    return Platform.environment['SHELL'] ?? '/bin/zsh';
  }
}
