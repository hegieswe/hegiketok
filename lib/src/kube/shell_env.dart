import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

/// Menjalankan proses; dapat diganti di tes.
typedef ProcessRunner =
    Future<ProcessResult> Function(
      String exe,
      List<String> args, {
      Map<String, String>? environment,
    });

const kEnvBegin = '__HEGIKETOK_ENV_BEGIN__';
const kEnvEnd = '__HEGIKETOK_ENV_END__';

/// Memulai proses; dapat diganti di tes.
typedef ProcessStarter =
    Future<Process> Function(
      String exe,
      List<String> args, {
      Map<String, String>? environment,
      bool includeParentEnvironment,
    });

/// Jalankan proses; saat [timeout] habis proses di-kill (SIGTERM, lalu
/// SIGKILL setelah [grace]) dan hasil exit 124 dikembalikan. Begitu [cancel]
/// selesai, proses di-kill dengan cara yang sama (exit 125).
///
/// stdin langsung ditutup: tidak ada yang akan mengisinya, dan proses yang
/// menunggu masukan (mis. meminta sandi) harus gagal, bukan menggantung.
Future<ProcessResult> runKilling(
  String exe,
  List<String> args, {
  Map<String, String>? environment,
  bool includeParentEnvironment = true,
  Duration timeout = const Duration(seconds: 30),
  Duration grace = const Duration(seconds: 2),
  ProcessStarter? start,
  Future<void>? cancel,
}) async {
  final p = await (start ?? Process.start)(
    exe,
    args,
    environment: environment,
    includeParentEnvironment: includeParentEnvironment,
  );
  try {
    // Proses bisa sudah selesai: pipa yang putus bukan masalah.
    p.stdin.done.ignore();
    p.stdin.close().ignore();
  } catch (_) {}
  final outBuf = StringBuffer();
  final errBuf = StringBuffer();
  final subs = <StreamSubscription<String>>[];
  final done = <Future<void>>[];
  void drain(Stream<List<int>> src, StringBuffer buf) {
    final c = Completer<void>();
    subs.add(
      src
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen(
            buf.write,
            onDone: () => c.isCompleted ? null : c.complete(),
            onError: (_) => c.isCompleted ? null : c.complete(),
          ),
    );
    done.add(c.future);
  }

  drain(p.stdout, outBuf);
  drain(p.stderr, errBuf);

  // Future terpisah dari sentinel: exit code -1 sah (mis. SIGHUP).
  var timedOut = false;
  var cancelled = false;
  var code = 0;
  try {
    code = await Future.any([
      p.exitCode,
      if (cancel != null)
        cancel.then((_) {
          cancelled = true;
          return 125;
        }),
    ]).timeout(timeout);
  } on TimeoutException {
    timedOut = true;
  }
  if (timedOut || cancelled) {
    p.kill();
    try {
      await p.exitCode.timeout(grace);
    } on TimeoutException {
      p.kill(ProcessSignal.sigkill);
    }
  }
  // Cucu proses bisa menahan pipa tetap terbuka: batasi waktu pengurasan.
  try {
    await Future.wait(done).timeout(grace);
  } on TimeoutException {
    // pakai keluaran parsial
  }
  for (final sub in subs) {
    unawaited(sub.cancel());
  }
  if (timedOut) return ProcessResult(p.pid, 124, '', 'timeout');
  if (cancelled) return ProcessResult(p.pid, 125, '', 'dibatalkan');
  return ProcessResult(p.pid, code, outBuf.toString(), errBuf.toString());
}

/// Dipanggil tepat sebelum shell login SUNGGUHAN dijalankan. Tes memasangnya
/// agar hal itu terlihat sebagai kegagalan.
@visibleForTesting
void Function()? onLoginShellStart;

Map<String, String>? _memo;
Future<Map<String, String>>? _inFlight;
DateTime? _lastFailure;

/// Hanya untuk tes: lupakan hasil memo.
void resetLoginShellEnvironmentForTest() {
  _memo = null;
  _inFlight = null;
  _lastFailure = null;
}

/// Ambil environment dari shell login pengguna (aplikasi GUI macOS tidak
/// mewarisi PATH dari `.zshrc`). Hasil sukses di-memo sekali per proses.
/// Gagal/timeout -> `Platform.environment` (tidak di-memo; dicoba ulang
/// paling cepat setelah [retryAfter]).
Future<Map<String, String>> loginShellEnvironment({
  String? shell,
  Duration timeout = const Duration(seconds: 5),
  ProcessRunner? run,
  Duration retryAfter = const Duration(seconds: 30),
}) async {
  final memo = _memo;
  if (memo != null) return memo;
  final last = _lastFailure;
  if (last != null && DateTime.now().difference(last) < retryAfter) {
    return Map<String, String>.of(Platform.environment);
  }
  return _inFlight ??= _capture(shell, timeout, run).whenComplete(
    () => _inFlight = null,
  );
}

Future<Map<String, String>> _capture(
  String? shell,
  Duration timeout,
  ProcessRunner? run,
) async {
  try {
    final sh = shell ?? Platform.environment['SHELL'] ?? '/bin/zsh';
    const script =
        'printf "%s\\n" $kEnvBegin; env -0; printf "%s\\n" $kEnvEnd';
    final args = ['-l', '-i', '-c', script];
    if (shell == null && run == null) onLoginShellStart?.call();
    final r = run == null
        ? await runKilling(sh, args, timeout: timeout)
        : await run(sh, args).timeout(timeout);
    if (r.exitCode == 0) {
      final env = parseEnvBlock(r.stdout.toString());
      if (env != null) return _memo = env;
    }
  } catch (_) {}
  _lastFailure = DateTime.now();
  return Map<String, String>.of(Platform.environment);
}

/// Ambil blok `env -0` di antara penanda; abaikan noise di luarnya.
Map<String, String>? parseEnvBlock(String out) {
  final b = out.indexOf(kEnvBegin);
  if (b < 0) return null;
  final e = out.indexOf(kEnvEnd, b);
  if (e < 0) return null;
  var block = out.substring(b + kEnvBegin.length, e);
  if (block.startsWith('\n')) block = block.substring(1);
  final env = <String, String>{};
  for (final entry in block.split('\u0000')) {
    final i = entry.indexOf('=');
    if (i <= 0) continue;
    env[entry.substring(0, i)] = entry.substring(i + 1);
  }
  return env.isEmpty ? null : env;
}
