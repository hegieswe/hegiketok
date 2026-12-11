import 'dart:async';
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

Future<Map<String, String>>? _memo;

/// Hanya untuk tes: lupakan hasil memo.
void resetLoginShellEnvironmentForTest() => _memo = null;

/// Ambil environment dari shell login pengguna (aplikasi GUI macOS tidak
/// mewarisi PATH dari `.zshrc`). Sekali per proses. Gagal/timeout ->
/// `Platform.environment`.
Future<Map<String, String>> loginShellEnvironment({
  String? shell,
  Duration timeout = const Duration(seconds: 5),
  ProcessRunner? run,
}) => _memo ??= _capture(shell, timeout, run ?? _defaultRun);

Future<ProcessResult> _defaultRun(
  String exe,
  List<String> args, {
  Map<String, String>? environment,
}) => Process.run(exe, args, environment: environment);

Future<Map<String, String>> _capture(
  String? shell,
  Duration timeout,
  ProcessRunner run,
) async {
  final fallback = Map<String, String>.of(Platform.environment);
  try {
    final sh = shell ?? Platform.environment['SHELL'] ?? '/bin/zsh';
    final r = await run(sh, [
      '-l',
      '-i',
      '-c',
      'printf "%s\\n" $kEnvBegin; env -0; printf "%s\\n" $kEnvEnd',
    ]).timeout(timeout);
    if (r.exitCode != 0) return fallback;
    return parseEnvBlock(r.stdout.toString()) ?? fallback;
  } catch (_) {
    return fallback;
  }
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
