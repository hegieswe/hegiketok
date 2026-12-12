import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_pty/flutter_pty.dart';
import 'package:xterm/xterm.dart';

import '../../session/terminal_session.dart';

/// Memulai PTY; `Pty.start`, diganti di tes.
typedef PtyStarter =
    Pty Function(
      String executable, {
      List<String> arguments,
      String? workingDirectory,
      Map<String, String>? environment,
      int rows,
      int columns,
    });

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

/// Perintah untuk [executable] dengan environment persis [environment].
///
/// flutter_pty menjalankan anaknya di atas environment app dan hanya bisa
/// menambah atau mengganti. Yang tidak ada di [environment] (mis.
/// `HELM_KUBECONTEXT`) dihapus lewat `env -u`; nilainya tidak pernah masuk ke
/// argumen, yang bisa dibaca pengguna lain di mesin ini.
(String, List<String>) exactEnvironmentCommand(
  String executable,
  List<String> arguments,
  Map<String, String> environment, {
  Map<String, String>? inherited,
}) => (
  '/usr/bin/env',
  [
    for (final name in (inherited ?? Platform.environment).keys)
      if (!environment.containsKey(name)) ...['-u', name],
    executable,
    ...arguments,
  ],
);

/// Sesi terminal LOKAL: menjalankan shell asli pengguna (zsh/bash di
/// macOS/Linux, cmd di Windows) dan menyambungkannya ke [Terminal] xterm.
///
/// Fondasi "local-first": berjalan di mesin pengguna, tanpa server.
class LocalTerminalSession implements TerminalSession {
  LocalTerminalSession({this.launch});

  /// null = shell login pengguna, seperti biasa.
  final LocalLaunch? launch;

  @override
  final Terminal terminal = Terminal(maxLines: 10000);

  Pty? _pty;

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
    final pty = Pty.start(
      _resolveShell(),
      columns: columns,
      rows: rows,
      environment: {
        ...Platform.environment,
        'TERM': 'xterm-256color',
      },
    );
    _pty = pty;

    // shell -> terminal
    pty.output
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(terminal.write);

    // terminal -> shell (sambil menyalurkan ke keran synchronized-input)
    terminal.onOutput = (data) {
      _onUserInput?.call(data);
      pty.write(const Utf8Encoder().convert(data));
    };

    pty.exitCode.then((code) {
      terminal.write('\r\n\x1b[90m[sesi berakhir — kode $code]\x1b[0m\r\n');
    });
  }

  // --- Shell dari [launch] --------------------------------------------------

  Future<void>? _exited;
  bool _running = false;
  bool _closed = false;

  /// Shell dari [launch] pernah dimulai.
  bool get started => _exited != null;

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
      );
    } catch (e) {
      _exited = Future.value();
      // Dipanggil dari tengah layout: pendengarnya belum boleh menggambar.
      scheduleMicrotask(() => launch.onExit(null, e));
      return;
    }
    _pty = pty;
    _running = true;
    pty.output
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(terminal.write);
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

  /// Hentikan shell dari [launch] dan tunggu sampai berhenti. Boleh berulang.
  ///
  /// SIGHUP, bukan SIGTERM: shell interaktif mengabaikan SIGTERM, sedangkan
  /// SIGHUP diteruskannya ke program yang dijalankannya.
  Future<void> close({Duration grace = const Duration(seconds: 1)}) async {
    _closed = true;
    for (final signal in [ProcessSignal.sighup, ProcessSignal.sigkill]) {
      if (!_running) return;
      _pty!.kill(signal);
      await _exited!.timeout(grace, onTimeout: () {});
    }
  }

  @override
  void dispose() {
    if (launch != null) {
      unawaited(close());
      _connected.value = false;
      return;
    }
    _pty?.kill();
    _pty = null;
    _connected.value = false;
    _connected.dispose();
  }

  static String _resolveShell() {
    if (Platform.isWindows) {
      return Platform.environment['COMSPEC'] ?? r'C:\Windows\System32\cmd.exe';
    }
    return Platform.environment['SHELL'] ?? '/bin/zsh';
  }
}
