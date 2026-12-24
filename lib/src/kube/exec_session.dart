// Shell ke dalam satu container lewat kanal exec. Tanpa UI.
//
// - Satu persetujuan pengguna = satu [AccessLease] selama shell ini hidup.
//   Setiap masukan diperiksa lagi tepat sebelum dikirim; selama terkunci,
//   ketikan dan antrean yang belum terkirim dibuang, bukan ditunda.
// - Masukan dikirim per potong, hanya saat soketnya siap. Di antara potongan
//   tempelan besar ditunggu gemanya: jaringan dan server menampung puluhan MB
//   tanpa menahan, sehingga Ctrl+C akan mengantre lama di belakangnya.
// - Tempelan yang terpotong bisa menyisakan setengah perintah di prompt. App
//   tidak membatalkannya sendiri; Enter ditahan sampai pengguna memutuskan.
// - Keluaran digambar sedikit demi sedikit. Bila menumpuk, pembacaan soket
//   dijeda sehingga prosesnya ikut tertahan.
// - Shell baru tidak pernah dibuka sendiri: perintahnya bisa jalan dua kali.
//
// Isi masukan dan keluaran tidak pernah masuk ke log atau alasan berakhir.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';

import '../session/terminal_output_filter.dart';
import '../session/terminal_session.dart';
import 'exit_gate.dart';
import 'kube_access.dart';
import 'kube_channel.dart';
import 'kube_client.dart';
import 'kube_errors.dart';
import 'kubectl_fallback.dart';
import 'log_lines.dart' show sanitizeLogText;
import 'protection.dart';

const _shell = '/bin/sh';
const _script =
    'TERM=xterm-256color; export TERM; '
    'if command -v bash >/dev/null 2>&1; then exec bash; else exec sh; fi';
const _command = [_shell, '-c', _script];

/// Masukan terbesar per pesan.
const _pieceBytes = 32 * 1024;

/// Jeda antara dua potong satu tempelan besar selama keluarannya belum
/// menyusul; lihat [_PastePace].
const _minPatience = Duration(milliseconds: 50);
const _maxPatience = Duration(milliseconds: 500);

/// Batas antrean untuk balasan otomatis terminal (mis. posisi kursor):
/// keluaran yang memintanya terus-menerus tidak boleh menumpuk antrean.
const _maxQueuedReplies = 4 * 1024;

/// Keluaran yang belum digambar (karakter): jeda pembacaan di atas yang
/// pertama, lanjut di bawah yang kedua.
const _highWater = 512 * 1024;
const _lowWater = 128 * 1024;

/// Terminal diisi selama [_drawSlice], lalu UI diberi giliran [_drawGap].
const _drawSlice = Duration(milliseconds: 6);
const _drawGap = Duration(milliseconds: 2);

/// Keluaran berhenti di tengah OSC selama ini: anggap OSC-nya tidak ditutup
/// dan tampilkan teksnya.
const _holdLimit = Duration(seconds: 2);

/// Batas yang sama dihitung dari awal OSC, untuk program yang terus mencetak
/// sedikit-sedikit. Cukup longgar untuk OSC 52 lewat jaringan lambat.
const _holdTotal = Duration(seconds: 6);

/// Jarak terpendek antara dua pesan ukuran (pembatas sedang diseret).
const _resizeGap = Duration(milliseconds: 100);

/// Batas menunggu server menutup kanal setelah mengirim status akhir.
const _statusGrace = Duration(seconds: 1);

const _ctrlC = '\x03';
const _pasteStart = '\x1b[200~';
const _pasteEnd = '\x1b[201~';

/// Cara sebuah shell berakhir.
class ExecEnd {
  const ExecEnd({
    this.exitCode,
    this.reason,
    this.noShell = false,
    this.websocketUnsupported = false,
  });

  /// Kode keluar shell; null bila tidak pernah dilaporkan server.
  final int? exitCode;

  /// Penjelasan untuk pengguna; null bila shell selesai dengan wajar (kode
  /// keluar selain 0 juga wajar: itu hasil perintah terakhirnya).
  final String? reason;

  /// Image container ini tidak punya `/bin/sh`.
  final bool noShell;

  /// Lihat [ChannelRejected.websocketUnsupported].
  final bool websocketUnsupported;
}

class ExecSession implements TerminalSession {
  /// [grant] dari [access], untuk `execTarget(namespace, pod, container)`.
  /// Ditukar setelah [start], begitu ukuran terminal diketahui; bila itu lebih
  /// lama dari umur izinnya, shell tidak dibuka.
  ExecSession({
    required this._client,
    required this._access,
    required this._grant,
    required this.namespace,
    required this.pod,
    required this.container,
    required this.uid,
    this._kubectl,
    this.attach = false,
  }) : assert(!attach || _kubectl == null, 'attach tanpa jalur kubectl') {
    // Dipasang sejak awal: terminal bisa di-layout sebelum [start].
    terminal
      ..onResize = _onResize
      ..onOutput = _onTerminalOutput;
  }

  final KubeClient _client;
  final KubeAccess _access;
  final AccessGrant _grant;

  /// Pengganti bila server tidak melayani WebSocket; null = tidak ada.
  final KubectlFallback? _kubectl;
  final _ticket = ExitGate.ticket();
  final String namespace;
  final String pod;
  final String container;

  /// Pod yang disetujui pengguna. Nama yang sama bisa dipakai lagi oleh pod
  /// lain, dan API exec tidak menerima uid; lihat [_samePod].
  final String uid;

  /// Sambung ke proses utama [container] (`pods/attach`, container debug
  /// ephemeral) alih-alih menjalankan shell baru lewat exec. Tanpa jalur
  /// kubectl, dan kode keluar 126/127 tidak berarti "tanpa shell": prosesnya
  /// sudah berjalan sebelum disambung.
  final bool attach;

  /// Batas memastikan podnya masih yang sama.
  @visibleForTesting
  Duration identityTimeout = const Duration(seconds: 10);

  @override
  final Terminal terminal = Terminal(maxLines: 10000);

  @override
  bool get isLocal => false;

  @override
  String get title => '$pod · $container';

  final _connected = ValueNotifier(false);
  @override
  ValueListenable<bool> get connected => _connected;

  final _ended = ValueNotifier<ExecEnd?>(null);

  /// Terisi sekali, setelah semua keluaran tergambar. Sesi yang sudah
  /// berakhir tidak bisa dimulai lagi: buat yang baru dengan izin baru.
  ValueListenable<ExecEnd?> get ended => _ended;

  final _inputLocked = ValueNotifier(false);

  /// Akses ke shell ini sedang tidak diizinkan; alasannya di [lockReason].
  /// Keluaran tetap mengalir. Tidak berubah lagi setelah shell berakhir.
  ValueListenable<bool> get inputLocked => _inputLocked;

  final _lockReason = ValueNotifier<String?>(null);

  /// Alasan terkunci, selalu yang terbaru; null bila tidak terkunci. Berubah
  /// lebih dulu dari [inputLocked].
  ValueListenable<String?> get lockReason => _lockReason;

  final _inputCut = ValueNotifier(false);

  /// Sebuah tempelan terpotong setelah sebagiannya terkirim, dan sisanya di
  /// prompt belum dibatalkan. Selama true, masukan yang bisa menjalankannya
  /// ditolak (lihat [_executes]), sampai pengguna menekan Ctrl+C atau
  /// [allowEnter] dipanggil. Tidak berubah lagi setelah shell berakhir.
  ValueListenable<bool> get inputCut => _inputCut;

  /// Pengguna memilih melanjutkan tanpa Ctrl+C. Tidak mengirim apa pun.
  void allowEnter() {
    _cut = false;
    _tellCut();
  }

  /// Server atau jalur cluster ini berganti sejak shell ini dibuka.
  bool get routeChanged => _lease?.expired ?? false;

  /// Terkunci untuk seterusnya (server, jalur, atau login kubectl-nya
  /// berganti): hanya shell baru yang bisa dipakai lagi.
  bool get lockedForGood =>
      routeChanged || _viaChannel?.expired.value != null;

  final _viaKubectl = ValueNotifier(false);

  /// Shell ini dibuka lewat kubectl, bukan WebSocket. Sudah true selama
  /// menyambung, dan tetap setelah berakhir kecuali kubectl tidak pernah
  /// dijalankan.
  ValueListenable<bool> get viaKubectl => _viaKubectl;

  void Function(String data)? _onUserInput;
  @override
  set onUserInput(void Function(String data)? cb) => _onUserInput = cb;

  AccessLease? _lease;
  KubeChannel? _channel;
  StreamSubscription<(int, Uint8List)>? _frames;
  Timer? _sizeTimer;
  bool _started = false;
  bool _opening = false;
  bool _disposed = false;

  /// Shell tidak menerima apa-apa lagi: status akhir sudah datang, kanalnya
  /// berakhir, atau sesi ditutup.
  bool _stopped = false;

  @override
  void start() {
    if (_started || _disposed) return;
    _started = true;
    // Tanpa bingkai (jendela tersembunyi) ukurannya bisa tidak pernah datang,
    // dan persetujuan lama tidak boleh dipakai jauh sesudahnya.
    _sizeTimer = Timer(
      AccessGrant.lifetime,
      () => _finish(
        const ExecEnd(
          reason:
              'Shell tidak jadi dibuka: tampilannya belum siap dalam 30 detik '
              'sejak diminta, jadi izinnya tidak berlaku lagi. Buka lagi bila '
              'masih diperlukan.',
        ),
      ),
    );
    _openOnce();
  }

  void _openOnce() {
    if (!_started || _opening || _stopped || _size == null) return;
    _opening = true;
    _sizeTimer?.cancel();
    final AccessLease lease;
    try {
      lease = _lease = _grant.lease(KubeAction.shell);
    } on AccessDenied catch (e) {
      _finish(ExecEnd(reason: e.reason));
      return;
    }
    _access.addListener(_checkLock);
    unawaited(_open(lease));
  }

  Future<void> _open(AccessLease lease) async {
    KubeChannel channel;
    try {
      channel = attach
          ? await _client.openAttach(
              namespace: namespace,
              pod: pod,
              container: container,
              grant: lease.issue(),
            )
          : await _client.openExec(
              namespace: namespace,
              pod: pod,
              container: container,
              command: _command,
              grant: lease.issue(),
            );
    } on AccessDenied catch (e) {
      return _finish(ExecEnd(reason: e.reason));
    } on ChannelRejected catch (e) {
      // Satu-satunya galat yang menjamin perintahnya belum berjalan adalah
      // `websocketUnsupported`; hanya di sini jalur lain boleh dicoba, dengan
      // sewa yang sama. Yang dibukanya juga harus lulus [_samePod] di bawah.
      final kubectl = _kubectl;
      if (!e.websocketUnsupported || kubectl == null) {
        return _finish(
          ExecEnd(
            reason: e.failure.full,
            websocketUnsupported: e.websocketUnsupported,
          ),
        );
      }
      if (_stopped) return;
      final opened = await _openKubectl(kubectl, lease);
      if (opened == null) return; // sudah dilaporkan
      channel = opened;
    } catch (e) {
      return _finish(ExecEnd(reason: describeKubeError(e).full));
    }
    if (_stopped) {
      unawaited(channel.close());
      return;
    }
    // Belum didengarkan dan belum menjadi [_channel]: sampai podnya dipastikan,
    // keluarannya tidak terbaca dan masukan tidak punya tujuan.
    _unverified = channel;
    var refusal = await _samePod();
    if (_stopped) return; // [_release] sudah menutup kanalnya
    try {
      lease.issue(); // aksesnya bisa berubah selagi menunggu
    } on AccessDenied catch (e) {
      refusal ??= e.reason;
    }
    if (refusal != null) return _finish(ExecEnd(reason: refusal));
    _unverified = null;
    _channel = channel;
    if (channel is KubectlExec) {
      _viaChannel = channel..expired.addListener(_checkLock);
      _checkLock();
    }
    if (attach) {
      // Prompt shell-nya sudah tercetak sebelum disambung, jadi belum tentu
      // tampil; seperti kubectl attach. Teks app sendiri, bukan dari
      // container, dan tidak dikirim ke sana.
      terminal.write(
        '\x1b[2m[Tersambung ke container debug. Tekan Enter bila prompt '
        'belum tampil.]\x1b[0m\r\n',
      );
    }
    _frames = channel.frames.listen(_onFrame, onDone: _complete);
    unawaited(_pump());
    _connected.value = true;
  }

  /// Shell yang sama lewat kubectl. null = sesi ini sudah diakhiri.
  Future<KubeChannel?> _openKubectl(
    KubectlFallback kubectl,
    AccessLease lease,
  ) async {
    _viaKubectl.value = true;
    // Sudah jelas diganti: jangan menjalankan apa pun di pod yang baru.
    final refusal = await _samePod();
    if (_stopped) return null;
    if (refusal != null) {
      _viaKubectl.value = false;
      _finish(ExecEnd(reason: refusal));
      return null;
    }
    final k = kubectl.exec(
      namespace: namespace,
      pod: pod,
      container: container,
      shell: _shell,
      script: _script,
      size: _size!,
      lease: lease,
      ticket: _ticket,
    );
    _unverified = k; // [_release] menghentikannya, juga di tengah jalan
    try {
      await k.open();
      return k;
    } on KubectlFailed catch (e) {
      if (!_disposed) _viaKubectl.value = k.started;
      _finish(
        e.noShell
            ? _noShell()
            : ExecEnd(reason: e.reason, websocketUnsupported: true),
      );
    } on AccessDenied catch (e) {
      if (!_disposed) _viaKubectl.value = k.started;
      _finish(ExecEnd(reason: e.reason));
    }
    return null;
  }

  /// [_channel], bila itu kubectl.
  KubectlExec? _viaChannel;

  /// Kanal yang podnya belum dipastikan.
  KubeChannel? _unverified;

  /// null bila [pod] masih pod ber-[uid] yang disetujui; selain itu alasan
  /// untuk pengguna, termasuk bila tidak bisa dipastikan.
  ///
  /// Harus dibaca SESUDAH shell dibuka: uid yang masih sama sesudahnya berarti
  /// podnya tidak pernah diganti sejak disetujui. Sebelumnya saja tidak cukup.
  Future<String?> _samePod() async {
    final Object? now;
    try {
      final json = await _client
          .getJson(
            '/api/v1/namespaces/${kubeSegment(namespace)}/pods/'
            '${kubeSegment(pod)}',
          )
          .timeout(identityTimeout);
      final meta = json['metadata'];
      now = meta is Map ? meta['uid'] : null;
    } catch (e) {
      final f = describeKubeError(e);
      return f.kind == KubeFailureKind.notFound
          ? 'Pod $pod sudah tidak ada, jadi shell ditutup sebelum dipakai.'
          : '$_unsure ${e is TimeoutException ? 'Server tidak menjawab. Coba '
                    'buka lagi.' : f.full}';
    }
    if (now is! String || now.isEmpty) return _unsure;
    return now == uid
        ? null
        : 'Pod $pod sudah diganti pod baru bernama sama, jadi shell ditutup '
              'sebelum dipakai. Buka lagi dari tabel bila pod yang baru yang '
              'dimaksud.';
  }

  String get _unsure =>
      'Pod $pod tidak bisa dipastikan masih yang tadi dipilih, jadi shell '
      'ditutup sebelum dipakai.';

  // --- Ukuran -------------------------------------------------------------

  (int, int)? _size;
  (int, int)? _sentSize;
  Timer? _resizeTimer;

  void _onResize(int width, int height, int pixelWidth, int pixelHeight) {
    if (_stopped) return;
    _size = (width, height);
    _openOnce();
    unawaited(_pump());
  }

  /// Masukan tidak pernah mendahului ukuran yang berlaku saat diketik.
  bool get _sizeDue =>
      _size != _sentSize && (_resizeTimer == null || _input.isNotEmpty);

  void _sendSize(KubeChannel channel) {
    final (width, height) = _sentSize = _size!;
    channel.send(4, utf8.encode('{"Width":$width,"Height":$height}'));
    _resizeTimer?.cancel();
    _resizeTimer = Timer(_resizeGap, () {
      _resizeTimer = null;
      unawaited(_pump());
    });
  }

  // --- Masukan ------------------------------------------------------------

  final _input = ListQueue<_Input>();
  bool _pumping = false;
  var _pace = _PastePace(every: 0);

  /// Tempelan berkurung terpotong di tengah: penutupnya harus dikirim sebelum
  /// masukan berikutnya, agar tidak dianggap bagian dari tempelan itu.
  bool _pasteCut = false;

  /// Yang sudah terkirim dari tempelan terpotong mungkin masih di prompt.
  bool _cut = false;

  /// Ctrl+C untuk itu masih di antrean. Baru dianggap sampai saat diserahkan
  /// ke kanal: penguncian bisa membuangnya lebih dulu.
  bool _cancelling = false;

  void _tellCut() {
    if (_stopped) return;
    _inputCut.value = _cut && !_cancelling;
  }

  /// Masukan yang bisa menjalankan isi prompt: baris baru, Ctrl+O (readline),
  /// Ctrl+D (shell tanpa penyunting baris menyerahkan barisnya), dan Ctrl+X
  /// (Ctrl+X Ctrl+E di bash menjalankannya lewat editor).
  static final _executes = RegExp('[\r\n\x0f\x04\x18]');

  /// Byte masukan yang belum diserahkan ke kanal.
  int get queuedInputBytes => _queued;
  int _queued = 0;

  @override
  void writeInput(String data) => _enqueue(data);

  void _onTerminalOutput(String data) {
    if (_drawing) {
      // Balasan otomatis terminal, bukan ketikan pengguna.
      if (_queued < _maxQueuedReplies) _enqueue(data);
    } else if (_enqueue(data)) {
      _onUserInput?.call(data);
    }
  }

  bool _enqueue(String data) {
    if (data.isEmpty || _stopped || _channel == null) return false;
    _checkLock();
    if (_inputLocked.value || _stopped) return false;
    // Ctrl+C dan Ctrl+\ di tengah tempelan besar: hentikan tempelannya, seperti
    // terminal mengosongkan antreannya saat sinyal itu datang.
    if ((data == _ctrlC || data == '\x1c') &&
        (_queued > _pieceBytes || (_input.firstOrNull?.sent ?? 0) > 0)) {
      _dropInput();
    }
    if (data == _ctrlC) {
      _cancelling = _cut;
    } else if (_cut && !_cancelling && data.contains(_executes)) {
      _tellCut();
      return false; // ditolak, bukan ditunda
    }
    _tellCut();
    if (_stopped) return false; // ditutup oleh pendengarnya
    final bytes = utf8.encode(data);
    _input.add(
      _Input(
        bytes,
        bracketed: data.startsWith(_pasteStart) && data.endsWith(_pasteEnd),
      ),
    );
    _queued += bytes.length;
    unawaited(_pump());
    return true;
  }

  void _dropInput() {
    final first = _input.firstOrNull;
    if (first != null && first.sent > 0) {
      _cut = true;
      if (first.bracketed) _pasteCut = true;
    }
    _cancelling = false;
    _input.clear();
    _queued = 0;
    _pace.cancel();
  }

  void _checkLock() {
    final lease = _lease;
    if (lease == null || _stopped) return;
    String? reason;
    try {
      // Hanya bertanya; izinnya tidak dipakai.
      lease.issue();
    } on AccessDenied catch (e) {
      reason = e.reason;
    }
    reason ??= _viaChannel?.expired.value;
    if (reason != null) _dropInput();
    _lockReason.value = reason;
    if (_disposed) return; // ditutup oleh pendengarnya
    _tellCut();
    if (_disposed) return;
    _inputLocked.value = reason != null;
  }

  /// Satu-satunya pengirim: ukuran dan masukan, berurutan, satu pesan tiap
  /// kali soketnya siap.
  Future<void> _pump() async {
    final channel = _channel;
    if (_pumping || channel == null) return;
    _pumping = true;
    try {
      while (_sizeDue || _input.isNotEmpty) {
        if ((_input.firstOrNull?.sent ?? 0) > 0) await _pace.ready();
        do {
          await channel.flush();
        } while (!_stopped &&
            !channel.closed &&
            !(_viaChannel?.ready ?? true));
        if (_stopped || channel.closed) return;
        // Tidak ada `await` antara pemeriksaan ini dan pengirimannya.
        _checkLock();
        if (_stopped) return;
        if (_sizeDue) {
          _sendSize(channel);
        } else if (_input.isNotEmpty) {
          channel.send(0, _nextPiece());
          _inputSent = true;
          _tellCut();
        }
      }
    } finally {
      _pumping = false;
    }
  }

  Uint8List _nextPiece() {
    if (_pasteCut) {
      _pasteCut = false;
      return utf8.encode(_pasteEnd);
    }
    final first = _input.first;
    final viaKubectl = _viaChannel != null;
    if (first.sent == 0) {
      // Jedanya menurut banyaknya data, bukan banyaknya potongan.
      _pace = _PastePace(every: viaKubectl ? _pieceBytes : 0);
    }
    if (first.cancels) _cut = _cancelling = false;
    // kubectl: sekecil yang langsung tertulis, supaya sisanya tetap di sini
    // dan ikut terbuang bila aksesnya hilang.
    final piece = first.next(viaKubectl ? KubectlExec.maxInput : _pieceBytes);
    _pace.sent(piece.length);
    _queued -= piece.length;
    if (first.done) _input.removeFirst();
    return piece;
  }

  // --- Keluaran -----------------------------------------------------------

  late final _stdout = _decoder();
  late final _stderr = _decoder();
  final _filter = TerminalOutputFilter();
  Timer? _holdTimer;

  /// Lama OSC bernomor [_heldSequence] tertahan.
  final _heldFor = Stopwatch();
  int? _heldSequence;
  final _pending = ListQueue<String>();
  int _drawn = 0;
  Timer? _drawTimer;
  bool _drawing = false;

  /// Karakter yang sudah diterima tetapi belum digambar.
  @visibleForTesting
  int get outputBacklog => _backlog;
  int _backlog = 0;

  ByteConversionSink _decoder() =>
      const Utf8Decoder(allowMalformed: true)
          .startChunkedConversion(_TextSink(_onText));

  void _onFrame((int, Uint8List) frame) {
    final (channel, data) = frame;
    // Server membuka tiap kanal dengan pesan kosong.
    if (_disposed || data.isEmpty) return;
    if (channel == 1 || channel == 2) _pace.echoed(data.length);
    switch (channel) {
      case 1:
        _stdout.add(data);
      case 2:
        _stderr.add(data);
      case 3:
        _onStatus(data);
    }
  }

  void _onText(String text) {
    if (_disposed) return;
    _queueOutput(_filter.add(text));
    if (_disposed) return;
    _holdTimer?.cancel();
    _holdTimer = null;
    if (!_filter.holdsText) return;
    if (_heldSequence != _filter.sequence) {
      _heldSequence = _filter.sequence;
      _heldFor
        ..reset()
        ..start();
    }
    final left = _holdTotal - _heldFor.elapsed;
    _holdTimer = Timer(left < _holdLimit ? left : _holdLimit, _releaseHeld);
  }

  void _releaseHeld() {
    // Selama dijeda, lanjutannya mungkin sudah menunggu di soket.
    if (_frames?.isPaused ?? false) {
      _heldFor.reset();
      _holdTimer = Timer(_holdLimit, _releaseHeld);
    } else {
      _queueOutput(_filter.release());
    }
  }

  void _queueOutput(String safe) {
    if (safe.isEmpty || _disposed) return;
    _pending.add(safe);
    _backlog += safe.length;
    if (_backlog > _highWater && !(_frames?.isPaused ?? true)) {
      _frames!.pause();
    }
    if (_drawTimer == null && !_drawing) _draw();
  }

  void _draw() {
    final watch = Stopwatch()..start();
    _drawing = true;
    while (_pending.isNotEmpty && watch.elapsed < _drawSlice) {
      final text = _pending.first;
      final end = terminalPieceEnd(text, _drawn);
      final piece = text.substring(_drawn, end);
      _backlog -= piece.length;
      if (end == text.length) {
        _pending.removeFirst();
        _drawn = 0;
      } else {
        _drawn = end;
      }
      writeTerminalPiece(terminal, piece);
      if (_disposed) return;
    }
    _drawing = false;
    if (_backlog < _lowWater && (_frames?.isPaused ?? false)) {
      _frames!.resume();
    }
    // Dipasang juga saat sudah habis, supaya keluaran berikutnya yang datang
    // seketika tetap memberi UI giliran.
    _drawTimer = Timer(_drawGap, () {
      _drawTimer = null;
      if (_pending.isNotEmpty) _draw();
    });
    _report();
  }

  // --- Akhir --------------------------------------------------------------

  ExecEnd? _status;
  ExecEnd? _end;
  Timer? _statusTimer;
  bool _inputSent = false;

  void _onStatus(Uint8List data) {
    if (_status != null) return;
    _status = _describeStatus(data);
    _stop();
    if (_disposed) return; // ditutup oleh pendengar [connected]
    _statusTimer = Timer(_statusGrace, _complete);
  }

  ExecEnd _describeStatus(Uint8List data) {
    Object? json;
    try {
      json = jsonDecode(utf8.decode(data));
    } on FormatException {
      // Dilaporkan di bawah, tanpa mengutip isinya.
    }
    if (json is! Map) {
      return const ExecEnd(
        reason: 'Shell berakhir, tetapi laporan dari server tidak terbaca.',
      );
    }
    if (json['status'] == 'Success') return const ExecEnd(exitCode: 0);

    final details = json['details'];
    final causes = details is Map ? details['causes'] : null;
    for (final cause in causes is List ? causes : const []) {
      if (cause is! Map || cause['reason'] != 'ExitCode') continue;
      final code = int.tryParse('${cause['message']}');
      if (code == null) continue;
      // Sebagian runtime melaporkan perintah yang tidak bisa dijalankan
      // sebagai kode keluar. Setelah ada masukan, 127 bisa juga hasil perintah
      // terakhir pengguna.
      return (code == 126 || code == 127) && !_inputSent && !attach
          ? _noShell(code)
          : ExecEnd(exitCode: code);
    }

    final raw = json['message'];
    final message = raw is String ? sanitizeLogText(raw).trim() : '';
    final t = message.toLowerCase();
    if (!attach &&
        t.contains(_shell) &&
        (t.contains('no such file') ||
            t.contains('not found') ||
            t.contains('cannot find'))) {
      return _noShell();
    }
    if (t.contains('container not found') ||
        t.contains('container is not running') ||
        t.contains('is not created or running')) {
      return ExecEnd(
        reason:
            'Container "$container" belum berjalan atau sudah berhenti. '
            'Tunggu sampai berjalan, lalu buka lagi.',
      );
    }
    final short = message.length > 200
        ? '${message.substring(0, 200)}…'
        : message;
    return ExecEnd(
      reason: short.isEmpty
          ? 'Shell berakhir karena galat di server.'
          : 'Shell berakhir karena galat di server: $short',
    );
  }

  ExecEnd _noShell([int? exitCode]) => ExecEnd(
    exitCode: exitCode,
    noShell: true,
    reason:
        'Image container "$container" tidak punya shell ($_shell). Ini wajar '
        'untuk image minimal seperti distroless; log-nya tetap bisa dibaca.',
  );

  /// Kanal selesai, atau statusnya sudah ada dan server tidak kunjung menutup.
  void _complete() {
    if (_disposed || _end != null) return;
    _stdout.close();
    _stderr.close();
    _queueOutput(_filter.release());
    if (_disposed) return;
    _finish(
      _status ??
          ExecEnd(
            reason:
                _channel?.failure?.full ??
                'Server menutup shell ini tanpa memberi tahu sebabnya. '
                    'Buka lagi bila masih diperlukan.',
          ),
    );
  }

  /// Berhenti menerima masukan dan akhiri sewanya.
  void _stop() {
    if (_stopped) return;
    _stopped = true;
    _dropInput();
    _lease?.revoke();
    _access.removeListener(_checkLock);
    _viaChannel?.expired.removeListener(_checkLock);
    _sizeTimer?.cancel();
    _resizeTimer?.cancel();
    _connected.value = false;
  }

  void _finish(ExecEnd end) {
    if (_disposed || _end != null) return;
    _end = end;
    _stop();
    _release();
    _report();
  }

  void _release() {
    _statusTimer?.cancel();
    _holdTimer?.cancel();
    _frames?.cancel().ignore();
    _frames = null;
    _channel?.close().ignore();
    _unverified?.close().ignore();
  }

  void _report() {
    if (_disposed || _end == null || _pending.isNotEmpty) return;
    _ended.value ??= _end;
  }

  /// Selalu seketika: tidak menunggu server maupun proses di dalam container.
  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _stop();
    _release();
    _drawTimer?.cancel();
    _pending.clear();
    _backlog = 0;
    _onUserInput = null;
    terminal
      ..onResize = null
      ..onOutput = null;
    // Bisa dipanggil dari salah satu pendengarnya, dan pemberitahu tidak boleh
    // dibuang selagi berbunyi.
    scheduleMicrotask(() {
      _connected.dispose();
      _inputLocked.dispose();
      _lockReason.dispose();
      _inputCut.dispose();
      _viaKubectl.dispose();
      _ended.dispose();
    });
  }
}

/// Satu ketikan atau tempelan yang sedang dikirim.
class _Input {
  _Input(this._bytes, {required this.bracketed});

  final Uint8List _bytes;

  /// Diapit penanda tempelan (bracketed paste).
  final bool bracketed;
  int sent = 0;

  /// Tepat satu Ctrl+C.
  bool get cancels => _bytes.length == 1 && _bytes.single == 3;

  bool get done => sent == _bytes.length;

  /// Potongan berikutnya: berakhir di akhir baris bila ada, supaya tempelan
  /// yang dihentikan tidak menyisakan sepotong perintah; tidak pernah
  /// membelah karakter atau penanda penutup tempelan.
  Uint8List next(int most) {
    final start = sent;
    var end = min(start + most, _bytes.length);
    if (end < _bytes.length) {
      var line = end;
      while (line > start && !_isNewline(_bytes[line - 1])) {
        line--;
      }
      if (line > start) {
        end = line;
      } else {
        while (_bytes[end] & 0xc0 == 0x80) {
          end--;
        }
      }
      if (bracketed) end = min(end, _bytes.length - _pasteEnd.length);
    }
    sent = end;
    return Uint8List.sublistView(_bytes, start, end);
  }

  static bool _isNewline(int byte) => byte == 10 || byte == 13;
}

/// Laju satu tempelan besar.
///
/// Tidak ada tanda terima dari proses di dalam container, jadi gema tty-nya
/// yang dipakai: potongan berikutnya dikirim setelah potongan sebelumnya
/// (hampir) seluruhnya bergema. Program yang tidak menggemakan apa-apa tetap
/// dilayani, dengan jeda pendek. Bila gema ada tetapi tertinggal, prosesnya
/// lambat: jedanya bertambah panjang, tetapi tidak pernah berhenti sama
/// sekali karena keluaran sebagian program memang lebih pendek dari masukan.
class _PastePace {
  _PastePace({required this.every});

  static const _slack = _pieceBytes ~/ 4;

  /// Baru menunggu setelah sebanyak ini terkirim sejak tunggu terakhir. Tanpa
  /// ini, potongan kecil masing-masing membayar satu jeda penuh.
  final int every;
  int _since = 0;

  int _behind = 0;
  bool _echoes = false;
  Duration _patience = _minPatience;
  Completer<void>? _waiting;
  Timer? _timer;

  void sent(int bytes) {
    _behind += bytes;
    _since += bytes;
  }

  void echoed(int bytes) {
    _echoes = true;
    _behind = max(0, _behind - bytes);
    if (_behind <= _slack) {
      _patience = _minPatience;
      cancel();
    } else if (_waiting != null) {
      _arm();
    }
  }

  Future<void> ready() {
    if (_since < every) return Future.value();
    _since = 0;
    if (_behind <= _slack) return Future.value();
    final waiting = _waiting = Completer<void>();
    _arm();
    return waiting.future;
  }

  void _arm() {
    _timer?.cancel();
    _timer = Timer(_patience, () {
      if (_echoes && _patience < _maxPatience) _patience *= 2;
      if (_patience > _maxPatience) _patience = _maxPatience;
      cancel();
    });
  }

  /// Jangan menunggu lagi.
  void cancel() {
    _timer?.cancel();
    _waiting?.complete();
    _waiting = null;
  }
}

class _TextSink implements Sink<String> {
  _TextSink(this._add);
  final void Function(String) _add;

  @override
  void add(String text) => _add(text);

  @override
  void close() {}
}
