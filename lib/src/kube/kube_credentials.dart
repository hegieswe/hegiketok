import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'kubeconfig.dart';
import 'shell_env.dart';

export 'shell_env.dart' show ProcessRunner, ProcessStarter;

/// Kredensial hasil resolusi. Hanya di memori, tidak pernah disimpan/dilog.
class KubeCredential {
  KubeCredential({
    this.token,
    this.clientCertPem,
    this.clientKeyPem,
    this.expiresAt,
    this.username,
    this.password,
  }) : serial = _nextSerial++;

  static int _nextSerial = 0;

  /// Urutan pembuatan (naik monoton). Kredensial yang dibuat lebih akhir
  /// selalu punya [serial] lebih besar — dipakai transport agar permintaan
  /// yang masih membawa kredensial lama tidak memutar balik sertifikat
  /// klien ke versi sebelum rotasi.
  final int serial;

  String? token;
  String? clientCertPem;
  String? clientKeyPem;
  DateTime? expiresAt;
  String? username;
  String? password;
}

class KubeAuthException implements Exception {
  KubeAuthException(this.message, {this.hint});

  /// Tidak pernah berisi token/kunci; hanya ringkasan stderr (maks 400).
  final String message;
  final String? hint;

  @override
  String toString() => hint == null ? message : '$message $hint';
}

const _skew = Duration(seconds: 30);

/// Batas waktu plugin `exec`. Longgar karena plugin seperti OIDC/`aws sso`
/// bisa membuka browser dan menunggu pengguna login.
const kExecPluginTimeout = Duration(seconds: 120);
const _maxStderr = 400;

class KubeCredentialProvider {
  KubeCredentialProvider(
    this.user, {
    ProcessRunner? run,
    Future<Map<String, String>> Function()? env,
    DateTime Function()? now,
  }) : _run = run ?? defaultExecRunner,
       _env = env ?? loginShellEnvironment,
       _now = now ?? DateTime.now;

  final KubeUser user;
  final ProcessRunner _run;
  final Future<Map<String, String>> Function() _env;
  final DateTime Function() _now;

  KubeCredential? _cached;
  Future<KubeCredential>? _inFlight;
  int _generation = 0;

  void invalidate() {
    _generation++;
    _cached = null;
    _inFlight = null;
  }

  Future<KubeCredential> get() {
    final exec = user.exec;
    if (exec == null) return _static();
    final c = _cached;
    if (c != null && !_expired(c)) return Future.value(c);
    final existing = _inFlight;
    if (existing != null) return existing;
    late final Future<KubeCredential> f;
    f = _runExec(exec).whenComplete(() {
      if (identical(_inFlight, f)) _inFlight = null;
    });
    return _inFlight = f;
  }

  bool _expired(KubeCredential c) {
    final e = c.expiresAt;
    return e != null && !_now().isBefore(e.subtract(_skew));
  }

  Future<KubeCredential> _static() async {
    if (user.authProviderName != null &&
        user.token == null &&
        user.tokenFile == null &&
        user.clientCertData == null &&
        user.clientCertFile == null) {
      throw KubeAuthException(
        'Metode login "${user.authProviderName}" (auth-provider) sudah tidak '
        'didukung.',
        hint:
            'Ubah kubeconfig agar memakai plugin `exec` (misalnya '
            '`gke-gcloud-auth-plugin` atau `kubelogin`), lalu muat ulang.',
      );
    }
    String? token = user.token;
    final tf = user.tokenFile;
    if (tf != null) {
      try {
        token = (await File(tf).readAsString()).trim();
      } on FileSystemException {
        throw KubeAuthException(
          'Berkas token tidak bisa dibaca: $tf',
          hint: 'Periksa path dan izin aksesnya.',
        );
      }
    }
    return KubeCredential(
      token: token,
      clientCertPem: await _pem(user.clientCertData, user.clientCertFile),
      clientKeyPem: await _pem(user.clientKeyData, user.clientKeyFile),
      username: user.username,
      password: user.password,
    );
  }

  Future<String?> _pem(String? data, String? file) async {
    try {
      if (data != null) return utf8.decode(base64.decode(data.trim()));
      if (file != null) return await File(file).readAsString();
    } on FormatException {
      throw KubeAuthException(
        'Data sertifikat/kunci klien di kubeconfig bukan base64 yang valid.',
      );
    } on FileSystemException {
      throw KubeAuthException(
        'Berkas sertifikat/kunci klien tidak bisa dibaca: $file',
        hint: 'Periksa path dan izin aksesnya.',
      );
    }
    return null;
  }

  Future<KubeCredential> _runExec(KubeExecConfig exec) async {
    final gen = _generation;
    if (exec.interactiveMode == 'Always') {
      throw KubeAuthException(
        'Plugin `${exec.displayCommand}` butuh login interaktif.',
        hint: 'Jalankan sekali di terminal, lalu coba lagi.',
      );
    }
    final shellEnv = await _env();
    final environment = <String, String>{
      ...shellEnv,
      ...exec.env,
      'KUBERNETES_EXEC_INFO': jsonEncode({
        'apiVersion': exec.apiVersion,
        'kind': 'ExecCredential',
        'spec': {'interactive': false},
      }),
    };
    final ProcessResult r;
    try {
      r = await _run(exec.command, exec.args, environment: environment);
    } on ProcessException {
      throw _notFound(exec);
    } on TimeoutException {
      throw _timedOut(exec);
    }
    if (r.exitCode == 127) throw _notFound(exec);
    // runKilling melapor timeout sebagai exit 124 dengan stderr "timeout".
    if (r.exitCode == 124 && r.stderr.toString() == 'timeout') {
      throw _timedOut(exec);
    }
    if (r.exitCode != 0) {
      final err = _summary(r.stderr.toString());
      throw KubeAuthException(
        'Plugin `${exec.displayCommand}` gagal (exit ${r.exitCode})'
        '${err.isEmpty ? '.' : ': $err'}',
        hint: 'Coba jalankan perintah yang sama di terminal untuk melihat '
            'penyebabnya (misalnya sesi login sudah habis).',
      );
    }
    final cred = _parse(r.stdout.toString(), exec);
    if (gen == _generation) _cached = cred;
    return cred;
  }

  KubeAuthException _timedOut(KubeExecConfig exec) => KubeAuthException(
    'Plugin login `${exec.displayCommand}` tidak selesai dalam '
    '${kExecPluginTimeout.inSeconds} detik.',
    hint:
        'Bila plugin membuka browser untuk login, selesaikan login di sana; '
        'atau jalankan perintah login di terminal dulu, lalu coba lagi.',
  );

  KubeAuthException _notFound(KubeExecConfig exec) => KubeAuthException(
    'Plugin `${exec.displayCommand}` tidak bisa dijalankan.',
    hint:
        'Karena perintah `${exec.displayCommand}` tidak ditemukan di PATH shell '
        'login. Pasang perintahnya atau tambahkan ke PATH di profil shell '
        'Anda.',
  );

  String _summary(String s) {
    final t = s.trim();
    return t.length <= _maxStderr ? t : t.substring(0, _maxStderr);
  }

  KubeCredential _parse(String out, KubeExecConfig exec) {
    final bad = KubeAuthException(
      'Keluaran plugin `${exec.displayCommand}` bukan ExecCredential yang valid.',
      hint: 'Pastikan plugin mencetak JSON ExecCredential ke stdout.',
    );
    final Object? j;
    try {
      j = jsonDecode(out);
    } on FormatException {
      throw bad;
    }
    final status = j is Map ? j['status'] : null;
    if (status is! Map) throw bad;
    String? s(String k) {
      final v = status[k];
      return v is String && v.isNotEmpty ? v : null;
    }

    final token = s('token');
    final cert = s('clientCertificateData');
    final key = s('clientKeyData');
    if (token == null && (cert == null || key == null)) throw bad;
    final exp = s('expirationTimestamp');
    return KubeCredential(
      token: token,
      clientCertPem: cert,
      clientKeyPem: key,
      expiresAt: exp == null ? null : DateTime.tryParse(exp)?.toUtc(),
    );
  }
}

/// Resolusi perintah memakai PATH dari environment shell login (PATH proses
/// GUI terlalu minim).
Future<ProcessResult> defaultExecRunner(
  String exe,
  List<String> args, {
  Map<String, String>? environment,
  ProcessStarter? start,
  Duration timeout = kExecPluginTimeout,
}) async {
  final env = environment ?? Platform.environment;
  var path = exe;
  if (!exe.contains('/')) {
    final found = (env['PATH'] ?? '')
        .split(':')
        .where((d) => d.isNotEmpty)
        .map((d) => '$d/$exe')
        .where((p) => File(p).existsSync())
        .firstOrNull;
    if (found == null) return ProcessResult(0, 127, '', '$exe: not found');
    path = found;
  }
  return runKilling(
    path,
    args,
    environment: env,
    includeParentEnvironment: false,
    start: start,
    timeout: timeout,
  );
}
