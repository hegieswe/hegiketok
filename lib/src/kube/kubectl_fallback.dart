// kubectl milik pengguna sebagai pengganti WebSocket untuk exec dan
// port-forward, bila API server (atau proxy di depannya) tidak melayaninya.
// Tanpa UI.
//
// - Dijalankan langsung dengan daftar argumen, tanpa shell, dengan berkas
//   konteks app ([KubectlContext]) dan environment yang lengkap.
// - Yang dibuka di sini berbentuk [KubeChannel], sehingga pemakainya
//   memperlakukannya sama: penguncian masukan, batas, dan hitungannya satu.
// - kubectl hanya mengenal nama pod. Pemakainya WAJIB memastikan uid pod-nya
//   sesudah `open()` dan sebelum ada masukan atau data yang lewat.
//   `open()` baru selesai setelah kubectl benar-benar terhubung, dan
//   kubeconfig dibandingkan lagi sesudahnya: yang dibaca kubectl pasti masih
//   cluster yang sama.
// - Teks dari kubectl hanya dipakai untuk mengenali sebabnya. Isinya (bisa
//   memuat nama server, path, atau keluaran container) tidak pernah dikutip.
// - Menutup = menghentikan kubectl dan anak prosesnya, menunggunya berakhir,
//   lalu menghapus berkas konteksnya.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_pty/flutter_pty.dart';

import '../session/pty_command.dart';
import 'cluster_session.dart';
import 'kube_access.dart';
import 'kube_channel.dart';
import 'kube_errors.dart';
import 'kubectl_context.dart';
import 'shell_env.dart';
import 'shell_launch.dart' show kubectlEnvironment;

/// kubectl tidak bisa dipakai; [reason] untuk pengguna.
class KubectlFailed implements Exception {
  const KubectlFailed(this.reason, {this.noShell = false});
  final String reason;

  /// Image container-nya tidak punya shell yang diminta.
  final bool noShell;

  @override
  String toString() => reason;
}

const _missing = KubectlFailed(
  'Server lama ini (atau proxy-nya) menolak WebSocket, dan kubectl tidak ada '
  'di PATH. Pasang kubectl, mis. `brew install kubectl`, lalu coba lagi.',
);

const _closedFailure = KubectlFailed('kubectl sudah dihentikan.');

/// Path kubectl menurut PATH di [environment] (bawaannya dari shell login);
/// null bila tidak ada. Hanya mencari berkasnya: kubectl tidak dijalankan.
Future<String?> findKubectl([Map<String, String>? environment]) async {
  final env = environment ?? await loginShellEnvironment();
  for (final dir in (env['PATH'] ?? '').split(':')) {
    // PATH relatif bergantung pada folder kerja app. Path yang memuat "="
    // dibaca `env` sebagai variabel (lihat [exactEnvironmentCommand]).
    if (!dir.startsWith('/') || dir.contains('=')) continue;
    final path = dir.endsWith('/') ? '${dir}kubectl' : '$dir/kubectl';
    final f = await FileStat.stat(path);
    if (f.type == FileSystemEntityType.file && f.mode & 0x49 != 0) return path;
  }
  return null;
}

/// Batas waktu; dipendekkan di tes.
class KubectlTiming {
  const KubectlTiming({
    this.opening = const Duration(seconds: 30),
    this.grace = const Duration(seconds: 1),
  });

  /// Sejak kubectl dijalankan sampai terhubung, termasuk plugin login.
  final Duration opening;

  /// Antara meminta kubectl berhenti dan memaksanya.
  final Duration grace;
}

/// Masukan yang dikirim tanpa ada keluaran sama sekali paling banyak segini
/// (byte). Menulis ke PTY menahan seluruh UI bila kubectl berhenti membaca;
/// teruji, itu baru terjadi setelah belasan MB.
const _maxSilentInput = 4 * 1024 * 1024;

/// Penyangga masukan PTY di macOS hanya 1 KB: tulis di bawahnya, lalu beri
/// kubectl giliran membaca.
const _ptyPiece = 512;
const _ptyGap = Duration(milliseconds: 1);

/// Keluaran yang ditahan selagi podnya dipastikan (byte).
const _maxHeld = 256 * 1024;

/// Teks kubectl yang diingat untuk mengenali sebab (karakter).
const _maxText = 8 * 1024;

String _tail(String s, [int max = _maxText]) =>
    s.length <= max ? s : s.substring(s.length - max);

/// Membuka kubectl untuk satu sesi cluster.
class KubectlFallback {
  KubectlFallback(
    this.session, {
    this.createContext = KubectlContext.create,
    this.startPty = Pty.start,
    this.startProcess = Process.start,
    this.timing = const KubectlTiming(),
  });

  final ClusterSession session;
  final Future<KubectlContext> Function(
    ClusterSession session, {
    String? namespace,
    required AccessGrant grant,
  })
  createContext;
  final PtyStarter startPty;
  final ProcessStarter startProcess;
  final KubectlTiming timing;

  /// Yang belum selesai ditutup, dari semua tab.
  static final _live = <_KubectlRun>{};

  /// Hentikan semua kubectl yang dijalankan di sini, saat tab atau app
  /// ditutup. Tidak pernah melempar dan tidak menunggu lebih lama dari
  /// [limit].
  static Future<void> closeAll({
    ClusterSession? session,
    Duration limit = const Duration(seconds: 4),
  }) => Future.wait([
    for (final r in _live.toList())
      if (session == null || identical(r._host.session, session)) r._shut(),
  ]).timeout(limit, onTimeout: () => const []);

  static bool anyLive(ClusterSession session) =>
      _live.any((r) => identical(r._host.session, session));

  /// Shell lewat `kubectl exec`; belum dijalankan sampai [KubectlExec.open].
  /// [script] dijalankan oleh [shell] di dalam container.
  ///
  /// [lease] milik permintaan aslinya: diperiksa lagi tepat sebelum kubectl
  /// dijalankan dan sesudah ia terhubung.
  KubectlExec exec({
    required String namespace,
    required String pod,
    required String container,
    required String shell,
    required String script,
    required (int columns, int rows) size,
    required AccessLease lease,
  }) => KubectlExec._(
    this,
    namespace,
    pod,
    lease,
    container,
    shell,
    script,
    size,
  );

  /// Satu `kubectl port-forward` ke [port] di [pod]; belum dijalankan sampai
  /// [KubectlForward.open]. [onTrouble]: galat yang perlu diketahui pengguna
  /// sesudahnya.
  KubectlForward forward({
    required String namespace,
    required String pod,
    required int port,
    required AccessLease lease,
    required void Function(String message) onTrouble,
  }) => KubectlForward._(this, namespace, pod, lease, port, onTrouble);
}

/// Nama objek seperti yang diterima API server. Yang lain (mis. diawali "-"
/// atau memuat "/") bisa dibaca kubectl sebagai hal lain.
final _objectName = RegExp(r'^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$');

/// Satu proses kubectl: disiapkan, dijalankan, dan dibereskan.
abstract class _KubectlRun {
  _KubectlRun(this._host, this.namespace, this.pod, this._lease) {
    KubectlFallback._live.add(this);
  }

  final KubectlFallback _host;
  final String namespace;
  final String pod;
  final AccessLease _lease;

  KubectlContext? _context;
  int? get _pid;

  /// kubectl-nya pernah dijalankan.
  bool get started => _pid != null;
  bool _exited = false;
  final _exit = Completer<int>();
  final _ready = Completer<void>();
  Future<void>? _opening;
  Future<void>? _shutting;

  /// Teks terakhir dari kubectl, untuk [_explain].
  String _text = '';

  /// SIGTERM, atau sinyal lain yang dipahami jenis proses ini.
  ProcessSignal get _stopSignal;
  bool _signal(ProcessSignal s);

  /// Jalankan kubectl. Pemeriksaan terakhir sudah lewat: tidak boleh ada
  /// `await` sebelum prosesnya dibuat.
  Future<void> _start(String kubectl, Map<String, String> environment);

  List<String> get _names => [namespace, pod];

  /// Jalankan kubectl dan tunggu sampai terhubung ke pod bernama [pod].
  /// Melempar [KubectlFailed] atau [AccessDenied]; semuanya sudah dibereskan.
  ///
  /// Sesudahnya, dan sebelum dipakai, pemanggil wajib memastikan uid podnya.
  Future<void> open() => _opening = _open();

  Future<void> _open() async {
    try {
      for (final n in _names) {
        if (_objectName.hasMatch(n)) continue;
        throw const KubectlFailed(
          'Nama namespace, pod, atau container ini tidak bisa diberikan ke '
          'kubectl dengan aman, jadi tidak dibuka.',
        );
      }
      final env = await _host.session.environment();
      _alive();
      final kubectl = await findKubectl(env);
      _alive();
      if (kubectl == null) throw _missing;
      final context = _context = await _host.createContext(
        _host.session,
        namespace: namespace,
        grant: _lease.issue(),
      );
      await _recheck();
      await _start(kubectl, kubectlEnvironment(env, context.kubeconfigEnv));
      await _ready.future.timeout(_host.timing.opening);
      // kubectl membaca kubeconfig sendiri, sesudah pemeriksaan di atas. Masih
      // sama sekarang berarti yang dibacanya juga yang itu.
      await _recheck();
    } catch (e) {
      unawaited(_shut());
      switch (e) {
        case KubectlFailed() || AccessDenied():
          rethrow;
        case KubectlRefused(:final reason):
          throw KubectlFailed(reason);
        case TimeoutException():
          throw KubectlFailed(
            'kubectl tidak terhubung dalam ${_host.timing.opening.inSeconds} '
            'detik, jadi dihentikan. Coba lagi; bila berulang, periksa '
            'jaringan/VPN, atau jalankan perintah login cluster ini di '
            'terminal biasa.',
          );
        default:
          throw KubectlFailed(
            'kubectl tidak bisa dijalankan (${e.runtimeType}). Periksa '
            'pemasangannya, lalu coba lagi.',
          );
      }
    }
  }

  void _alive() {
    if (_shutting != null) throw _closedFailure;
  }

  /// kubeconfig, jalur, dan izinnya masih yang disetujui.
  Future<void> _recheck() async {
    await _context!.verify();
    _alive();
    final why = _context!.expired.value;
    if (why != null) throw KubectlFailed(why);
    _lease.issue(); // hanya bertanya
  }

  void _onExit(int code) {
    if (_exited) return;
    _exited = true;
    _exit.complete(code);
    if (!_ready.isCompleted) {
      _fail(_explain(_text, code));
    } else {
      _onLost(code);
    }
    unawaited(_shut());
  }

  void _fail(KubectlFailed why) {
    if (_ready.isCompleted) return;
    _ready.future.ignore();
    _ready.completeError(why);
  }

  /// Berakhir sendiri setelah terhubung.
  void _onLost(int code);

  /// Lepaskan yang memakai proses ini, seketika.
  void _release();

  /// Hentikan kubectl dan anak prosesnya, lalu hapus berkas konteksnya.
  /// Selesai setelah semuanya hilang; tidak pernah melempar.
  Future<void> _shut() => _shutting ??= () async {
    _release();
    _fail(_closedFailure);
    await null; // [_opening] dan [_shutting] terisi dulu
    try {
      await _opening;
    } catch (_) {
      // Sudah dilaporkan ke pemanggilnya.
    }
    for (final step in [_stop, () async => _context?.dispose()]) {
      try {
        await step();
      } catch (_) {
        // Langkah berikutnya tetap harus jalan; sisa berkas disapu saat start.
      }
    }
    KubectlFallback._live.remove(this);
  }();

  Future<void> _stop() async {
    final pid = _pid, grace = _host.timing.grace;
    if (pid == null || _exited) return;
    // Dicatat selagi induknya masih hidup; sesudahnya tidak bisa dikenali.
    final children = await _descendants(pid);
    for (final signal in [_stopSignal, ProcessSignal.sigkill]) {
      if (_exited) break;
      _signal(signal);
      _signal(ProcessSignal.sigcont); // mungkin sedang dijeda
      for (final c in signal == _stopSignal ? children : const <_Proc>[]) {
        Process.killPid(c.pid, ProcessSignal.sigterm);
      }
      await _exit.future.timeout(grace, onTimeout: () => 0);
    }
    if (children.isEmpty) return;
    Future<List<_Proc>> left() async {
      final now = {for (final p in await _processes()) (p.pid, p.started)};
      return [
        for (final c in children)
          if (now.contains((c.pid, c.started))) c,
      ];
    }

    final since = Stopwatch()..start();
    var rest = await left();
    while (rest.isNotEmpty && since.elapsed < grace) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      rest = await left();
    }
    for (final c in rest) {
      Process.killPid(c.pid, ProcessSignal.sigkill);
    }
  }

  // --- Sebab ----------------------------------------------------------------

  /// Kenapa kubectl berhenti sebelum terhubung, dari [text]-nya.
  KubectlFailed _explain(String text, int code) {
    final t = text.toLowerCase();
    for (final (signs, why) in [
      (
        ['unknown flag', 'unknown command', 'unknown shorthand'],
        'kubectl yang terpasang tidak mengenal perintah yang dibutuhkan. '
            'Perbarui kubectl, lalu coba lagi.',
      ),
      (
        ['getting credentials', 'must be logged in', 'unauthorized'],
        'Login kubectl ke cluster ini gagal. Login ulang dengan cara biasa '
            '(mis. perintah login penyedia cluster), lalu coba lagi.',
      ),
      (
        ['forbidden'],
        'Server menolak permintaan kubectl: akun ini tidak punya izin yang '
            'dibutuhkan di namespace $namespace.',
      ),
      (['(notfound)'], 'Pod $pod sudah tidak ada.'),
      (
        ['pod is not running', 'in a completed pod'],
        'Pod $pod tidak sedang berjalan.',
      ),
      (
        ['x509', 'certificate'],
        'kubectl tidak menerima sertifikat server cluster ini. Periksa '
            'kubeconfig, lalu coba lagi.',
      ),
      (
        [
          'unable to upgrade connection',
          'upgrade request required',
          'error upgrading connection',
        ],
        'Server, atau proxy di depannya, juga menolak sambungan lewat '
            'kubectl. Periksa proxy di depan API server.',
      ),
      (
        [
          'unable to connect to the server',
          'dial tcp',
          'i/o timeout',
          'no such host',
          'connection refused',
        ],
        'kubectl tidak bisa menjangkau server cluster ini. Periksa jaringan '
            'atau VPN, lalu coba lagi.',
      ),
    ]) {
      if (signs.any(t.contains)) return KubectlFailed(why);
    }
    return KubectlFailed(
      'kubectl berhenti sebelum terhubung (kode $code). Pesan aslinya bisa '
      'dilihat dengan menjalankan kubectl untuk cluster ini di terminal.',
    );
  }
}

// --- Exec --------------------------------------------------------------------

/// Shell di dalam container lewat `kubectl exec -i -t` di PTY.
///
/// Perintahnya lebih dulu mencetak penanda acak. Yang tercetak sebelumnya
/// adalah pesan kubectl dan tidak pernah tampil; begitu penandanya datang,
/// perintah itu pasti sudah berjalan di dalam pod. Keluaran sesudahnya ditahan
/// sampai [frames] didengarkan.
///
/// Nomor kanalnya sama dengan WebSocket: 0 masukan, 1 keluaran, 3 status
/// akhir, 4 ukuran.
class KubectlExec extends _KubectlRun implements KubeChannel {
  KubectlExec._(
    super.host,
    super.namespace,
    super.pod,
    super.lease,
    this.container,
    this._shell,
    this._script,
    this._size,
  );

  final String container;
  final String _shell;
  final String _script;
  final (int, int) _size;

  // Ditulis terpisah di perintahnya, supaya pesan galat yang mengutip
  // perintah itu tidak dikira penandanya.
  late final _markerParts = (_random(), _random());
  static String _random() {
    final r = Random.secure();
    return [
      for (var i = 0; i < 8; i++)
        r.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }

  Pty? _pty;
  @override
  int? get _pid => _pty?.pid;

  @override
  List<String> get _names => [...super._names, container];

  /// Shell interaktif, dan kubectl yang menjaganya, mengenal SIGHUP sebagai
  /// terminal yang ditutup.
  @override
  ProcessSignal get _stopSignal => ProcessSignal.sighup;
  @override
  bool _signal(ProcessSignal s) => !_exited && (_pty?.kill(s) ?? false);

  @override
  Future<void> _start(String kubectl, Map<String, String> environment) async {
    final env = {...environment, 'TERM': 'xterm-256color'};
    final (a, b) = _markerParts;
    final (exe, args) = exactEnvironmentCommand(kubectl, [
      'exec',
      '--context=${_context!.contextName}',
      '--namespace=$namespace',
      '--container=$container',
      '--stdin',
      '--tty',
      'pod/$pod',
      '--',
      _shell,
      '-c',
      'm=$a; echo "\$m"$b; unset m; $_script',
    ], env);
    final (columns, rows) = _size;
    final pty = _pty = _host.startPty(
      exe,
      arguments: args,
      environment: env,
      rows: rows,
      columns: columns,
    );
    unawaited(pty.exitCode.then(_onExit));
    pty.output.listen(_onOutput);
  }

  // --- Keluaran ---------------------------------------------------------------

  late final StreamController<(int, Uint8List)> _frames = StreamController(
    onListen: () {
      _held = 0;
      _pause(false);
    },
    onPause: () => _pause(true),
    onResume: () => _pause(false),
    onCancel: () => unawaited(close()),
  );
  int _held = 0;
  bool _paused = false;

  /// PTY-nya dibaca terus oleh flutter_pty, jadi menahan keluaran deras hanya
  /// bisa dengan menjeda kubectl.
  void _pause(bool on) {
    if (on == _paused || _exited) return;
    _paused = on;
    _signal(on ? ProcessSignal.sigstop : ProcessSignal.sigcont);
    if (!on) _write();
  }

  void _onOutput(Uint8List data) {
    _silent = 0;
    if (!_ready.isCompleted) return _findMarker(data);
    if (closed) return;
    _text = _tail(_text + latin1.decode(data), 512);
    _frames.add((1, data));
    if (!_frames.hasListener && (_held += data.length) > _maxHeld) _pause(true);
  }

  void _findMarker(Uint8List data) {
    // latin1: satu karakter per byte, jadi sisanya bisa dikembalikan utuh.
    final text = _text + latin1.decode(data);
    final (a, b) = _markerParts;
    final at = text.indexOf('$a$b');
    final end = at < 0 ? -1 : text.indexOf('\n', at);
    if (end < 0) {
      _text = _tail(text);
      return;
    }
    _text = '';
    _ready.complete();
    final rest = latin1.encode(text.substring(end + 1));
    if (rest.isNotEmpty) _onOutput(rest);
  }

  static final _remoteExit = RegExp(
    r'command terminated with exit code (\d+)\s*$',
  );

  @override
  KubectlFailed _explain(String text, int code) {
    final t = text.toLowerCase();
    if (t.contains(_shell) &&
        (t.contains('no such file') || t.contains('not found'))) {
      return const KubectlFailed('', noShell: true);
    }
    return t.contains('is not valid for pod') ||
            t.contains('container not found') ||
            t.contains('container is not running') ||
            t.contains('not created or running')
        ? KubectlFailed(
            'Container "$container" belum berjalan atau sudah berhenti. '
            'Tunggu sampai berjalan, lalu buka lagi.',
          )
        : super._explain(text, code);
  }

  /// kubectl keluar dengan kode perintahnya, tetapi juga dengan 1 untuk
  /// galatnya sendiri; hanya yang pertama menyebut kodenya.
  @override
  void _onLost(int code) {
    if (closed) return;
    final remote = _remoteExit.firstMatch(_text)?.group(1);
    if (code == 0 || code > 1 || remote == '$code') {
      _frames.add((
        3,
        utf8.encode(
          jsonEncode(
            code == 0
                ? {'status': 'Success'}
                : {
                    'status': 'Failure',
                    'details': {
                      'causes': [
                        {'reason': 'ExitCode', 'message': '$code'},
                      ],
                    },
                  },
          ),
        ),
      ));
    } else {
      _failure = KubeFailure(
        KubeFailureKind.unreachable,
        code < 0
            ? 'kubectl dihentikan dari luar app.'
            : 'kubectl berhenti (kode $code) tanpa melaporkan hasil shell; '
                  'kemungkinan sambungannya putus.',
        hint: 'Coba buka lagi.',
      );
    }
  }

  // --- Masukan ----------------------------------------------------------------

  final _queue = ListQueue<Uint8List>();
  final _drained = <Completer<void>>[];
  Timer? _gap;
  int _silent = 0;

  @override
  int get bufferedBytes => _queue.fold(0, (n, d) => n + d.length);

  @override
  void send(int channel, List<int> data) {
    if (closed || data.isEmpty) return;
    if (channel == 4) {
      if (jsonDecode(utf8.decode(data)) case {
        'Width': final int width,
        'Height': final int height,
      }) {
        _pty!.resize(height, width);
      }
      return;
    }
    if (channel != 0) return;
    final bytes = Uint8List.fromList(data);
    for (var i = 0; i < bytes.length; i += _ptyPiece) {
      _queue.add(
        Uint8List.sublistView(bytes, i, min(i + _ptyPiece, bytes.length)),
      );
    }
    _write();
  }

  void _write() {
    if (_gap != null || _paused || closed) return;
    if (_queue.isEmpty) return _releaseFlush();
    final piece = _queue.removeFirst();
    _silent += piece.length;
    if (_silent > _maxSilentInput) {
      return terminate(
        KubeFailure(
          KubeFailureKind.other,
          'Program di shell ini tidak membaca masukan, jadi shell ditutup dan '
          'sisa tempelannya tidak terkirim.',
          hint: 'Buka lagi; untuk data besar, pakai kubectl cp di terminal.',
        ),
      );
    }
    _pty!.write(piece);
    _gap = Timer(_ptyGap, () {
      _gap = null;
      _write();
    });
  }

  @override
  Future<void> flush() {
    if (closed || (_queue.isEmpty && _gap == null && !_paused)) {
      return Future.value();
    }
    final c = Completer<void>();
    _drained.add(c);
    return c.future;
  }

  void _releaseFlush() {
    for (final c in _drained) {
      c.complete();
    }
    _drained.clear();
  }

  // --- Akhir ------------------------------------------------------------------

  KubeFailure? _failure;
  bool _closed = false;

  @override
  String get protocol => 'kubectl';
  @override
  Stream<(int, Uint8List)> get frames => _frames.stream;
  @override
  bool get closed => _closed;
  @override
  KubeFailure? get failure => _failure;

  /// Selesai setelah kubectl berhenti dan berkasnya dihapus.
  @override
  Future<void> get done => _done.future;
  final _done = Completer<void>();

  @override
  Future<void> close() {
    unawaited(
      _shut().then((_) {
        if (!_done.isCompleted) _done.complete();
      }),
    );
    return done;
  }

  @override
  void terminate(KubeFailure reason) {
    if (closed) return;
    _failure = reason;
    unawaited(close());
  }

  @override
  void _release() {
    _closed = true;
    _gap?.cancel();
    _queue.clear();
    _releaseFlush();
    if (!_frames.isClosed) unawaited(_frames.close());
  }
}

// --- Port-forward --------------------------------------------------------------

/// Satu `kubectl port-forward` ke satu pod, di port acak 127.0.0.1 milik
/// kubectl. Pengguna tidak pernah melihat port itu; koneksinya diterima app,
/// lalu disambungkan ke sini lewat [connect].
///
/// Teruji di lab: sejak mencetak "Forwarding from", satu proses kubectl terikat
/// ke satu sandbox pod. Bila pod itu diganti yang bernama sama, kubectl gagal
/// dan berhenti; ia tidak pindah dan tidak menyambung ulang.
class KubectlForward extends _KubectlRun {
  KubectlForward._(
    super.host,
    super.namespace,
    super.pod,
    super.lease,
    this.port,
    this._onTrouble,
  );

  /// Port di pod.
  final int port;
  final void Function(String message) _onTrouble;

  Process? _process;
  @override
  int? get _pid => _process?.pid;
  int? _localPort;
  final _channels = <_TcpChannel>{};
  bool _troubled = false;
  Stopwatch? _sinceUse;

  /// Tidak bisa dipakai lagi.
  bool get dead => _exited || _shutting != null;

  Future<void> close() => _shut();

  @override
  ProcessSignal get _stopSignal => ProcessSignal.sigterm;
  @override
  bool _signal(ProcessSignal s) => !_exited && (_process?.kill(s) ?? false);

  @override
  Future<void> _start(String kubectl, Map<String, String> environment) async {
    final p = _process = await _host.startProcess(
      kubectl,
      [
        'port-forward',
        '--context=${_context!.contextName}',
        '--namespace=$namespace',
        '--address=127.0.0.1',
        'pod/$pod',
        ':$port',
      ],
      environment: environment,
      includeParentEnvironment: false,
    );
    unawaited(p.exitCode.then(_onExit));
    p.stdin.done.ignore();
    p.stdin.close().ignore();
    _lines(p.stdout, _onLine);
    _lines(p.stderr, _onErrorLine);
  }

  /// Baris utuh; yang terlalu panjang dipotong, bukan ditampung.
  static void _lines(Stream<List<int>> from, void Function(String) line) {
    final b = StringBuffer();
    from
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(
          (text) {
            final parts = text.split('\n');
            for (var i = 0; i < parts.length; i++) {
              final room = _maxText - b.length;
              b.write(
                parts[i].length <= room
                    ? parts[i]
                    : parts[i].substring(0, room),
              );
              if (i == parts.length - 1) break;
              line(b.toString());
              b.clear();
            }
          },
          onDone: () {
            if (b.isNotEmpty) line(b.toString());
          },
          onError: (_) {},
        );
  }

  static final _forwarding = RegExp(
    r'^Forwarding from 127\.0\.0\.1:(\d{1,5}) -> (\d{1,5})\s*$',
  );

  void _onLine(String line) {
    if (_ready.isCompleted) return;
    final m = _forwarding.firstMatch(line);
    if (m == null || m[2] != '$port') return;
    _localPort = int.parse(m[1]!);
    _ready.complete();
  }

  void _onErrorLine(String line) {
    _text = _tail('$_text\n$line');
    if (_ready.isCompleted &&
        _shutting == null &&
        line.contains('an error occurred forwarding')) {
      _trouble(
        line.toLowerCase().contains('connection refused')
            ? 'Tidak ada yang mendengarkan di port $port pod $pod. Periksa '
                  'nomor port-nya, dan apakah aplikasinya sudah berjalan.'
            : 'Koneksi lewat kubectl ke port $port pod $pod gagal di server. '
                  'Pod-nya mungkin berhenti atau diganti. Coba lagi.',
      );
    }
  }

  void _trouble(String message) {
    if (_troubled) return;
    _troubled = true;
    _onTrouble(message);
  }

  /// kubectl berhenti setelah satu koneksi gagal, jadi koneksi lain di proses
  /// yang sama ikut putus. Koneksi berikutnya memakai proses baru.
  @override
  void _onLost(int code) {
    if (_shutting != null) return;
    final used = _sinceUse;
    if (_channels.isEmpty &&
        (used == null || used.elapsed > const Duration(seconds: 2))) {
      return; // sedang tidak dipakai: yang berikutnya memulai yang baru
    }
    _trouble(
      'kubectl kehilangan sambungan ke pod $pod, jadi koneksi yang sedang '
      'berjalan terputus. Coba lagi; koneksi berikutnya memulai yang baru.',
    );
  }

  /// Satu koneksi TCP ke port [port] di pod. Hanya setelah uid podnya
  /// dipastikan.
  Future<KubeChannel> connect() async {
    const gone = KubectlFailed(
      'kubectl berhenti sebelum koneksi ini tersambung. Coba lagi.',
    );
    if (dead) throw gone;
    final Socket socket;
    try {
      socket = await Socket.connect(InternetAddress.loopbackIPv4, _localPort!);
    } on SocketException {
      throw gone;
    }
    // Port itu hanya pasti milik kubectl selama kubectl hidup.
    if (dead) {
      socket.done.ignore();
      socket.destroy();
      throw gone;
    }
    final c = _TcpChannel(socket);
    _channels.add(c);
    unawaited(
      c.done.then((_) {
        _channels.remove(c);
        _sinceUse = Stopwatch()..start();
        if (_retired && _channels.isEmpty) unawaited(close());
      }),
    );
    return c;
  }

  bool _retired = false;

  /// Tidak akan dipakai lagi: berhenti setelah koneksi terakhirnya selesai.
  void retire() {
    _retired = true;
    if (_channels.isEmpty) unawaited(close());
  }

  @override
  void _release() {
    for (final c in _channels.toList()) {
      c._end();
    }
  }
}

/// Satu koneksi ke port kubectl, berbentuk kanal port-forward: 0 data, dan
/// pesan pertamanya nomor port (diabaikan penerimanya).
class _TcpChannel implements KubeChannel {
  _TcpChannel(this._socket) {
    _socket.done.then((_) {}, onError: (_) => _end());
    try {
      _socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {
      // Sudah putus: ketahuan lewat langganannya.
    }
    _in = _socket.listen(
      (data) {
        if (!_frames.isClosed) _frames.add((0, data));
      },
      onError: (_) => _end(),
      onDone: () {
        if (!_frames.isClosed) unawaited(_frames.close());
      },
    )..pause();
  }

  final Socket _socket;
  late final StreamSubscription<Uint8List> _in;
  late final StreamController<(int, Uint8List)> _frames = StreamController(
    onListen: () {
      if (_frames.isClosed) return; // putus sebelum sempat dipakai
      _frames.add((0, Uint8List(2)));
      _in.resume();
    },
    onPause: () => _in.pause(),
    onResume: () => _in.resume(),
    onCancel: () => unawaited(close()),
  );
  final _done = Completer<void>();

  @override
  String get protocol => 'kubectl';
  @override
  Stream<(int, Uint8List)> get frames => _frames.stream;
  @override
  bool get closed => _closing || _done.isCompleted;
  bool _closing = false;
  @override
  Future<void> get done => _done.future;
  @override
  KubeFailure? get failure => _failure;
  KubeFailure? _failure;
  @override
  int get bufferedBytes => 0;

  @override
  void send(int channel, List<int> data) {
    if (channel == 0 && !closed) _socket.add(data);
  }

  @override
  Future<void> flush() async {
    if (closed) return;
    try {
      await Future.any([_socket.flush(), done]);
    } catch (_) {
      _end();
    }
  }

  /// Yang sudah dikirim masih sempat sampai, paling lama satu detik.
  @override
  Future<void> close() {
    if (closed) return done;
    _closing = true;
    if (!_frames.isClosed) unawaited(_frames.close());
    unawaited(() async {
      try {
        await _socket.close().timeout(const Duration(seconds: 1));
      } catch (_) {
        // Penerimanya sudah pergi atau tidak membaca lagi.
      }
      _end();
    }());
    return done;
  }

  @override
  void terminate(KubeFailure reason) {
    if (!closed) _failure = reason;
    _end();
  }

  void _end() {
    if (_done.isCompleted) return;
    _done.complete();
    _in.cancel().ignore();
    _socket.destroy();
    if (!_frames.isClosed) unawaited(_frames.close());
  }
}

// --- Proses --------------------------------------------------------------------

class _Proc {
  const _Proc(this.pid, this.parent, this.started);
  final int pid;
  final int parent;

  /// Bersama [pid] mengenali satu proses: nomornya bisa dipakai ulang.
  final String started;
}

Future<List<_Proc>> _processes() async {
  final r = await Process.run(
    '/bin/ps',
    [
      '-A', '-o', 'pid=,ppid=,lstart=', //
    ],
    environment: const {'LC_ALL': 'C'},
  );
  final row = RegExp(r'^\s*(\d+)\s+(\d+)\s+(.+?)\s*$');
  return [
    for (final line in const LineSplitter().convert('${r.stdout}'))
      if (row.firstMatch(line) case final m?)
        _Proc(int.parse(m[1]!), int.parse(m[2]!), m[3]!),
  ];
}

/// Anak, cucu, dan seterusnya dari proses [root] milik kita.
Future<List<_Proc>> _descendants(int root) async {
  if (root <= 1) return const [];
  final List<_Proc> all;
  try {
    all = await _processes();
  } on ProcessException {
    return const [];
  }
  final found = <_Proc>[];
  final parents = {root};
  for (var before = -1; before != found.length;) {
    before = found.length;
    for (final p in all) {
      if (p.pid > 1 && parents.contains(p.parent) && parents.add(p.pid)) {
        found.add(p);
      }
    }
  }
  return found;
}
