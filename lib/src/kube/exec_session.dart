// Shell ke dalam satu container lewat kanal exec. Tanpa UI.
//
// - Satu persetujuan pengguna = satu [AccessLease] selama shell ini hidup.
//   Setiap masukan diperiksa lagi tepat sebelum dikirim; selama terkunci,
//   ketikan dan antrean yang belum terkirim dibuang, bukan ditunda.
// - Masukan dikirim per potong, hanya saat soketnya siap. Di antara potongan
//   tempelan besar ditunggu gemanya: jaringan dan server menampung puluhan MB
//   tanpa menahan, sehingga Ctrl+C akan mengantre lama di belakangnya.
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

import '../session/terminal_session.dart';
import 'kube_access.dart';
import 'kube_channel.dart';
import 'kube_client.dart';
import 'kube_errors.dart';
import 'log_lines.dart' show sanitizeLogText;
import 'protection.dart';

const _shell = '/bin/sh';
const _command = [
  _shell,
  '-c',
  'TERM=xterm-256color; export TERM; '
      'if command -v bash >/dev/null 2>&1; then exec bash; else exec sh; fi',
];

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
const _drawPiece = 4096;

/// Jarak terpendek antara dua pesan ukuran (pembatas sedang diseret).
const _resizeGap = Duration(milliseconds: 100);

/// Batas menunggu server menutup kanal setelah mengirim status akhir.
const _statusGrace = Duration(seconds: 1);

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
  /// Dipakai saat [start].
  ExecSession({
    required this._client,
    required this._access,
    required this._grant,
    required this.namespace,
    required this.pod,
    required this.container,
  }) {
    // Dipasang sejak awal: terminal bisa di-layout sebelum [start].
    terminal
      ..onResize = _onResize
      ..onOutput = _onTerminalOutput;
  }

  final KubeClient _client;
  final KubeAccess _access;
  final AccessGrant _grant;
  final String namespace;
  final String pod;
  final String container;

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

  String? _lockReason;
  String? get lockReason => _lockReason;

  void Function(String data)? _onUserInput;
  @override
  set onUserInput(void Function(String data)? cb) => _onUserInput = cb;

  AccessLease? _lease;
  KubeChannel? _channel;
  StreamSubscription<(int, Uint8List)>? _frames;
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
    try {
      _lease = _grant.lease(KubeAction.shell);
    } on AccessDenied catch (e) {
      _finish(ExecEnd(reason: e.reason));
      return;
    }
    _access.addListener(_checkLock);
    _openOnce();
  }

  void _openOnce() {
    if (_opening || _stopped || _lease == null || _size == null) return;
    _opening = true;
    unawaited(_open());
  }

  Future<void> _open() async {
    final KubeChannel channel;
    try {
      channel = await _client.openExec(
        namespace: namespace,
        pod: pod,
        container: container,
        command: _command,
        grant: _lease!.issue(),
      );
    } on AccessDenied catch (e) {
      return _finish(ExecEnd(reason: e.reason));
    } on ChannelRejected catch (e) {
      // Satu-satunya galat yang menjamin perintahnya belum berjalan adalah
      // `websocketUnsupported`; di sinilah jalur lain boleh dicoba, dengan
      // `_lease!.issue()` yang baru, sebelum [_finish] mengakhiri sewanya.
      return _finish(
        ExecEnd(
          reason: e.failure.full,
          websocketUnsupported: e.websocketUnsupported,
        ),
      );
    } catch (e) {
      return _finish(ExecEnd(reason: describeKubeError(e).full));
    }
    if (_stopped) {
      unawaited(channel.close());
      return;
    }
    _channel = channel;
    _frames = channel.frames.listen(_onFrame, onDone: _complete);
    unawaited(_pump());
    _connected.value = true;
  }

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
  var _pace = _PastePace();

  /// Tempelan berkurung terpotong di tengah: penutupnya harus dikirim sebelum
  /// masukan berikutnya, agar tidak dianggap bagian dari tempelan itu.
  bool _pasteCut = false;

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
    if ((data == '\x03' || data == '\x1c') &&
        (_queued > _pieceBytes || (_input.firstOrNull?.sent ?? 0) > 0)) {
      _dropInput();
    }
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
    if (first != null && first.bracketed && first.sent > 0) _pasteCut = true;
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
    _lockReason = reason;
    if (reason != null) _dropInput();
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
        await channel.flush();
        if (_stopped || channel.closed) return;
        // Tidak ada `await` antara pemeriksaan ini dan pengirimannya.
        _checkLock();
        if (_stopped) return;
        if (_sizeDue) {
          _sendSize(channel);
        } else if (_input.isNotEmpty) {
          channel.send(0, _nextPiece());
          _inputSent = true;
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
    if (first.sent == 0) _pace = _PastePace();
    final piece = first.next();
    _pace.sent(piece.length);
    _queued -= piece.length;
    if (first.done) _input.removeFirst();
    return piece;
  }

  // --- Keluaran -----------------------------------------------------------

  late final _stdout = _decoder();
  late final _stderr = _decoder();
  final _escapes = _EscapeGuard();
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
    final safe = _escapes.add(text);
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
      var end = min(_drawn + _drawPiece, text.length);
      // Jangan membelah pasangan surrogate.
      if (end < text.length && text.codeUnitAt(end) & 0xfc00 == 0xdc00) end++;
      final piece = text.substring(_drawn, end);
      _backlog -= piece.length;
      if (end == text.length) {
        _pending.removeFirst();
        _drawn = 0;
      } else {
        _drawn = end;
      }
      try {
        terminal.write(piece);
      } catch (_) {
        // Keluaran aneh yang membuat paket xterm tersandung tidak boleh
        // menghentikan sisanya.
      }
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
      return (code == 126 || code == 127) && !_inputSent
          ? _noShell(code)
          : ExecEnd(exitCode: code);
    }

    final raw = json['message'];
    final message = raw is String ? sanitizeLogText(raw).trim() : '';
    final t = message.toLowerCase();
    if (t.contains(_shell) &&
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
    _frames?.cancel().ignore();
    _frames = null;
    _channel?.close().ignore();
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
    _connected.dispose();
    _inputLocked.dispose();
    _ended.dispose();
  }
}

/// Satu ketikan atau tempelan yang sedang dikirim.
class _Input {
  _Input(this._bytes, {required this.bracketed});

  final Uint8List _bytes;

  /// Diapit penanda tempelan (bracketed paste).
  final bool bracketed;
  int sent = 0;

  bool get done => sent == _bytes.length;

  /// Potongan berikutnya: berakhir di akhir baris bila ada, supaya tempelan
  /// yang dihentikan tidak menyisakan sepotong perintah; tidak pernah
  /// membelah karakter atau penanda penutup tempelan.
  Uint8List next() {
    final start = sent;
    var end = min(start + _pieceBytes, _bytes.length);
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
  static const _slack = _pieceBytes ~/ 4;

  int _behind = 0;
  bool _echoes = false;
  Duration _patience = _minPatience;
  Completer<void>? _waiting;
  Timer? _timer;

  void sent(int bytes) => _behind += bytes;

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

enum _Escape { none, escape, csi, osc, oscEscape }

/// Menahan urutan escape sampai lengkap sebelum diberikan ke terminal.
///
/// Keluaran container tidak dipercaya, sedangkan paket xterm mengulang urutan
/// yang belum lengkap dari awal di setiap `write` dan menyimpannya tanpa batas
/// (`\x1b]` yang tidak pernah ditutup membekukan app), serta menjalankan
/// pengulangan sebanyak angka di dalamnya (`\x1b[999999999b`). Di sini urutan
/// yang kelewat panjang dibuang dan angkanya dibatasi.
class _EscapeGuard {
  static const _maxCsi = 256;
  static const _maxOsc = 4096;
  static final _hugeNumber = RegExp(r'\d{5,}');

  var _state = _Escape.none;
  final _held = StringBuffer();
  int _length = 0;

  String add(String text) {
    if (_state == _Escape.none && !text.contains('\x1b')) return text;
    final out = StringBuffer();
    var i = 0;
    while (i < text.length) {
      if (_state == _Escape.none) {
        final esc = text.indexOf('\x1b', i);
        if (esc < 0) {
          out.write(text.substring(i));
          break;
        }
        out.write(text.substring(i, esc));
        i = esc + 1;
        _begin();
        continue;
      }
      final c = text.codeUnitAt(i++);
      switch (_state) {
        case _Escape.none:
          break;
        case _Escape.escape:
          _hold(c);
          if (c == 0x5b) {
            _state = _Escape.csi;
          } else if (c == 0x5d) {
            _state = _Escape.osc;
          } else {
            _emit(out);
          }
        case _Escape.csi:
          _hold(c);
          if (c >= 0x40 && c <= 0x7e) {
            if (_length <= _maxCsi) {
              out.write(_held.toString().replaceAll(_hugeNumber, '9999'));
            }
            _state = _Escape.none;
          }
        case _Escape.osc:
          if (c == 0x1b) {
            _state = _Escape.oscEscape;
          } else {
            _hold(c);
            if (c == 0x07) _emitOsc(out);
          }
        case _Escape.oscEscape:
          if (c == 0x5c) {
            _hold(0x1b);
            _hold(c);
            _emitOsc(out);
          } else {
            // OSC yang disela urutan lain: OSC-nya batal.
            _begin();
            i--;
          }
      }
    }
    return out.toString();
  }

  void _begin() {
    _held
      ..clear()
      ..writeCharCode(0x1b);
    _length = 1;
    _state = _Escape.escape;
  }

  void _hold(int c) {
    if (++_length <= _maxOsc) _held.writeCharCode(c);
  }

  void _emitOsc(StringBuffer out) {
    if (_length <= _maxOsc) {
      _emit(out);
    } else {
      _state = _Escape.none;
    }
  }

  void _emit(StringBuffer out) {
    out.write(_held);
    _state = _Escape.none;
  }
}
