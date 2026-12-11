import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
/// SIGKILL setelah [grace]) dan hasil exit 124 dikembalikan.
Future<ProcessResult> runKilling(
  String exe,
  List<String> args, {
  Map<String, String>? environment,
  bool includeParentEnvironment = true,
  Duration timeout = const Duration(seconds: 30),
  Duration grace = const Duration(seconds: 2),
  ProcessStarter? start,
}) async {
  final p = await (start ?? Process.start)(
    exe,
    args,
    environment: environment,
    includeParentEnvironment: includeParentEnvironment,
  );
  final out = p.stdout.transform(utf8.decoder).join();
  final err = p.stderr.transform(utf8.decoder).join();
  final exit = await p.exitCode.timeout(timeout, onTimeout: () => -1);
  if (exit != -1) return ProcessResult(p.pid, exit, await out, await err);
  p.kill();
  final died = await p.exitCode.timeout(grace, onTimeout: () => -1);
  if (died == -1) p.kill(ProcessSignal.sigkill);
  return ProcessResult(p.pid, 124, '', 'timeout');
}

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
