// Kanal exec dan port-forward di atas WebSocket (subprotokol
// `*.channel.k8s.io`): tiap pesan biner diawali satu byte nomor kanal.
//
// Dipakai `WebSocket.fromUpgradedSocket` di atas soket milik `KubeTransport`,
// dengan tambahan yang tidak disediakan dart:io:
// - [_Wire] membatasi ukuran pesan SEBELUM isinya ditampung (batas bawaan
//   hanya per bingkai, jadi pesan yang dipecah-pecah tetap tak terbatas), dan
//   menahan ping yang menyela pesan terpecah (bawaannya merusak pesan itu);
// - ping berhenti selama pembacaan dijeda atau penulisan tertahan: pong tidak
//   akan terbaca saat itu, dan dart:io akan menganggap kanalnya mati.
//
// Isi kanal tidak pernah masuk ke pesan galat.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/digests/sha1.dart';

import 'kube_errors.dart';

/// Pesan masuk terbesar. API server mengirim potongan puluhan KB.
const kMaxChannelMessage = 4 * 1024 * 1024;

/// Batas menunggu data terakhir dan balasan penutupan saat [KubeChannel.close].
const _closeGrace = Duration(seconds: 1);

/// Exec atau port-forward tidak bisa dibuka.
class ChannelRejected implements Exception {
  ChannelRejected(this.failure, {this.websocketUnsupported = false});

  final KubeFailure failure;

  /// true hanya bila jelas bahwa server, atau proxy di depannya, tidak
  /// melayani WebSocket di sini, dan perintahnya belum berjalan: kubectl
  /// (SPDY) mungkin masih bisa. Tidak pernah true untuk 401, 403, 404, 5xx,
  /// atau gangguan jaringan.
  final bool websocketUnsupported;

  @override
  String toString() => failure.full;
}

/// Segmen path/target. `.` dan `..` akan diciutkan `Uri`, sehingga path-nya
/// menunjuk resource lain.
String kubeSegment(String name) {
  if (name.isEmpty || name == '.' || name == '..') {
    throw ArgumentError('Nama resource tidak sah.');
  }
  return Uri.encodeComponent(name);
}

/// Target izin shell: satu container.
String execTarget(String namespace, String pod, String container) =>
    '${kubeSegment(namespace)}/${kubeSegment(pod)}/${kubeSegment(container)}';

const _forwardKinds = {
  'pod',
  'service',
  'deployment',
  'statefulset',
  'daemonset',
  'replicaset',
};

/// Target izin port-forward. [kind] harus pod, service, deployment,
/// statefulset, daemonset, atau replicaset (huruf besar tidak dibedakan);
/// selain itu [ArgumentError].
String forwardTarget(String namespace, String kind, String name) {
  final k = kind.toLowerCase();
  if (!_forwardKinds.contains(k)) {
    throw ArgumentError('Jenis target port-forward tidak dikenal.');
  }
  return '${kubeSegment(namespace)}/$k/${kubeSegment(name)}';
}

/// `Sec-WebSocket-Key` baru.
String newWebSocketKey() {
  final r = Random.secure();
  return base64.encode([for (var i = 0; i < 16; i++) r.nextInt(256)]);
}

/// `Sec-WebSocket-Accept` yang benar untuk [key] (RFC 6455 §4.2.2).
String webSocketAccept(String key) => base64.encode(
  SHA1Digest().process(
    ascii.encode('${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11'),
  ),
);

/// Satu kanal terbuka. Berakhir bila server menutupnya, koneksi putus,
/// [close] atau pembatalan langganan [frames], atau `KubeClient` ditutup.
class KubeChannel {
  /// [socket] sudah selesai jabat tangan. [where] dipakai di pesan galat.
  KubeChannel(
    Socket socket, {
    required this.protocol,
    required this._pingInterval,
    required this._where,
    this._onClosed,
  }) {
    _wire = _Wire(socket, onActivity: _syncPing);
    _ws = WebSocket.fromUpgradedSocket(
      _wire,
      protocol: protocol,
      serverSide: false,
      compression: CompressionOptions.compressionOff,
    );
    _ws.done.ignore();
    _in = _ws.listen(_onMessage, onDone: _onInputDone, onError: (_) {})
      ..pause();
    _written = _ws.addStream(_out.stream).then((_) {}, onError: (_) {});
    unawaited(_written.then((_) => _onOutputDone()));
  }

  /// Subprotokol yang dipilih server.
  final String protocol;
  final Duration _pingInterval;
  final String _where;
  final void Function()? _onClosed;

  late final _Wire _wire;
  late final WebSocket _ws;
  late final StreamSubscription<dynamic> _in;
  late final _frames = StreamController<(int, Uint8List)>(
    onListen: () => _read(true),
    onPause: () => _read(false),
    onResume: () => _read(true),
    onCancel: () => unawaited(close()),
  );
  late final StreamController<List<int>> _out = StreamController(
    sync: true,
    onPause: () {
      _stalled = true;
      _syncPing();
    },
    // Menambah data dari dalam callback ini hanya akan menumpuk di controller.
    onResume: () => scheduleMicrotask(() {
      _stalled = _out.isPaused;
      _syncPing();
      _pump();
    }),
  );

  /// Selesai saat seluruh [_out] ditulis, atau penulisan gagal.
  late final Future<void> _written;

  final _queue = ListQueue<Uint8List>();
  final _drained = <Completer<void>>[];
  final _done = Completer<void>();
  Timer? _grace;
  int _queued = 0;
  bool _reading = false;
  bool _stalled = false;
  bool _outputBroken = false;
  bool _closing = false;
  KubeFailure? _failure;

  /// Pesan dari server: (nomor kanal, isi). Hanya bisa didengarkan sekali;
  /// membatalkan langganannya menutup kanal. Menjedanya menghentikan
  /// pembacaan soket, sehingga server ikut tertahan.
  ///
  /// Dengarkan segera setelah kanal dibuka: pembacaan dan ping baru mulai di
  /// sini. Sebelumnya, kanal yang ditutup server atau putus tidak ketahuan
  /// ([closed] dan [done] tidak berubah). Tidak pernah berisi
  /// galat: setelah selesai, lihat [failure].
  Stream<(int channel, Uint8List data)> get frames => _frames.stream;

  /// Kanal tidak bisa dipakai lagi ([close] sudah dipanggil, atau berakhir).
  bool get closed => _closing || _done.isCompleted;

  /// Selesai (tanpa galat) saat kanal berakhir dan soketnya dilepas.
  Future<void> get done => _done.future;

  /// Alasan kanal berakhir tidak semestinya; null selama terbuka, atau bila
  /// ditutup dengan rapi oleh server atau lewat [close].
  KubeFailure? get failure => _failure;

  /// Byte dari [send] yang belum diserahkan ke soket.
  int get bufferedBytes => _queued;

  /// Kirim satu pesan; diabaikan setelah kanal [closed]. Tidak menunggu:
  /// untuk data besar, kirim per potongan (mis. 32 KB) dan tunggu [flush]
  /// di antaranya agar memori tetap terbatas.
  void send(int channel, List<int> data) {
    RangeError.checkValueInInterval(channel, 0, 255, 'channel');
    if (closed || _outputBroken) return;
    final message = Uint8List(data.length + 1)
      ..[0] = channel
      ..setAll(1, data);
    _queue.add(message);
    _queued += message.length;
    _pump();
  }

  /// Selesai saat semua yang sudah di-[send] diserahkan ke soket dan soketnya
  /// siap menerima lagi. Juga selesai, tanpa galat, bila kanal berakhir:
  /// periksa [closed] sesudahnya.
  Future<void> flush() {
    if (_done.isCompleted || _outputBroken || _idle) return Future.value();
    final c = Completer<void>();
    _drained.add(c);
    return c.future;
  }

  bool get _idle => _queue.isEmpty && !_stalled;

  /// Tutup kanal. Data yang sudah di-[send] masih dikirim, paling lama satu
  /// detik. [frames] langsung selesai.
  Future<void> close() {
    if (closed) return done;
    _closing = true;
    if (!_frames.isClosed) unawaited(_frames.close());
    _grace ??= Timer(_closeGrace, _end);
    _syncPing();
    _read(true); // supaya balasan penutupan server terbaca
    _pump();
    return done;
  }

  /// Putus seketika.
  void terminate(KubeFailure reason) => _end(reason);

  void _read(bool on) {
    final want = on || _closing;
    if (want == _reading) return;
    _reading = want;
    want ? _in.resume() : _in.pause();
    _syncPing();
  }

  /// (Ulang) hitung mundur ping. Dipanggil juga tiap kali ada byte masuk:
  /// pong yang tertahan di belakang data besar bukan tanda kanal mati.
  void _syncPing() {
    _ws.pingInterval = _reading && !_stalled && !closed ? _pingInterval : null;
  }

  void _pump() {
    while (_queue.isNotEmpty && !_stalled && !_outputBroken) {
      final m = _queue.removeFirst();
      _queued -= m.length;
      _out.add(m);
    }
    if (!_idle) return;
    _releaseFlush();
    if (_closing && !_out.isClosed) {
      unawaited(_out.close());
      unawaited(
        _written.then((_) {
          if (!_done.isCompleted) {
            _ws.close(WebSocketStatus.normalClosure).ignore();
          }
        }),
      );
    }
  }

  void _releaseFlush() {
    for (final c in _drained) {
      c.complete();
    }
    _drained.clear();
  }

  /// Penulisan berhenti. Bila bukan karena [close], soketnya putus; yang
  /// sudah diterima (mis. status keluar) masih sempat dibaca.
  void _onOutputDone() {
    if (_closing || _done.isCompleted) return;
    _outputBroken = true;
    _queue.clear();
    _queued = 0;
    _releaseFlush();
    _grace ??= Timer(_closeGrace, () => _end(_lost));
  }

  void _onMessage(dynamic m) {
    if (closed) return;
    if (m is! List<int> || m.isEmpty) {
      _end(_malformed);
      return;
    }
    final data = m is Uint8List ? m : Uint8List.fromList(m);
    _frames.add((data[0], Uint8List.sublistView(data, 1)));
  }

  void _onInputDone() {
    final code = _ws.closeCode;
    _end(switch (code) {
      _ when _wire.violated => _malformed,
      // Ditetapkan dart:io saat bingkai tidak sah.
      WebSocketStatus.protocolError ||
      WebSocketStatus.invalidFramePayloadData => _malformed,
      _ when _wire.peerClosed => switch (code) {
        null ||
        WebSocketStatus.normalClosure ||
        WebSocketStatus.noStatusReceived => null,
        _ => KubeFailure(
          KubeFailureKind.server,
          '$_where menutup kanal ini karena galat (kode $code).',
          hint: 'Coba buka lagi.',
        ),
      },
      _ when _wire.ended => _lost,
      _ => KubeFailure(
        KubeFailureKind.unreachable,
        '$_where tidak merespons di kanal ini.',
        hint: 'Periksa koneksi jaringan/VPN, lalu buka lagi.',
      ),
    });
  }

  KubeFailure get _lost => KubeFailure(
    KubeFailureKind.unreachable,
    'Kanal ke $_where terputus.',
    hint: 'Coba buka lagi; bila berulang, periksa jaringan atau proxy.',
  );

  KubeFailure get _malformed => KubeFailure(
    KubeFailureKind.other,
    'Kanal ditutup karena data dari $_where tidak sesuai protokol.',
    hint: 'Mungkin ada proxy yang mengubah lalu lintas WebSocket.',
  );

  void _end([KubeFailure? reason]) {
    if (_done.isCompleted) return;
    if (!_closing) _failure = reason;
    _done.complete();
    _grace?.cancel();
    _syncPing();
    _queue.clear();
    _queued = 0;
    _releaseFlush();
    _wire.destroy();
    // Biarkan `WebSocket` melihat akhir soketnya, supaya ia membereskan diri.
    if (!_reading) _in.resume();
    if (!_out.isClosed) unawaited(_out.close());
    if (!_frames.isClosed) unawaited(_frames.close());
    _onClosed?.call();
  }
}

/// Soket di bawah `WebSocket`: membaca header bingkai yang lewat untuk
/// membatasi ukuran pesan, dan mencatat bagaimana koneksinya berakhir.
class _Wire extends Stream<Uint8List> implements Socket {
  _Wire(this._socket, {required this.onActivity}) {
    _socket.done.ignore();
  }

  final Socket _socket;

  /// Ada byte masuk.
  final void Function() onActivity;

  /// Pesan terlalu besar.
  bool violated = false;

  /// Server mengirim bingkai close.
  bool peerClosed = false;

  /// Soket ditutup atau putus dari sisi sana.
  bool ended = false;

  StreamSubscription<Uint8List>? _sub;
  late final _in = StreamController<Uint8List>(
    sync: true,
    onListen: () => _sub = _socket.listen(
      _onData,
      onError: (_) => _onDone(),
      onDone: _onDone,
      cancelOnError: true,
    ),
    onPause: () => _sub?.pause(),
    onResume: () => _sub?.resume(),
    onCancel: destroy,
  );

  /// Header bingkai yang belum lengkap.
  final _header = <int>[];

  /// Sisa isi bingkai yang sedang lewat.
  int _left = 0;
  bool _control = false;

  /// Ukuran pesan sejauh ini; null bila tidak ada pesan yang belum selesai.
  int? _message;

  /// Ping/pong yang datang di tengah pesan terpecah, ditahan sampai pesannya
  /// selesai: dart:io menampung keduanya di tempat yang sama, sehingga isi
  /// ping merusak pesannya. Cukup yang terakhir (RFC 6455 §5.5.3).
  final _held = BytesBuilder();

  void _onData(Uint8List data) {
    onActivity();
    var i = 0;
    while (i < data.length && !_in.isClosed) {
      if (_left == 0) {
        _header.add(data[i++]);
        if (!_headerDone()) continue;
        if (violated) return destroy();
      } else {
        final n = min(_left, data.length - i);
        _pass(Uint8List.sublistView(data, i, i + n));
        i += n;
        _left -= n;
      }
      if (_left == 0 && _message == null && _held.isNotEmpty) {
        _in.add(_held.takeBytes());
      }
    }
  }

  void _pass(Uint8List bytes) {
    if (_control && _message != null) {
      _held.add(bytes);
    } else if (!_in.isClosed) {
      _in.add(bytes);
    }
  }

  /// true bila [_header] sudah lengkap dan diteruskan. Di sini hanya ukuran
  /// dan urutannya yang diperiksa; kesalahan lain dikenali `WebSocket`.
  bool _headerDone() {
    if (_header.length < 2) return false;
    final short = _header[1] & 0x7f;
    final extra = short == 127 ? 8 : (short == 126 ? 2 : 0);
    if (_header.length < 2 + extra) return false;
    var len = extra == 0 ? short : 0;
    for (final b in _header.skip(2)) {
      len = len << 8 | b;
    }
    final fin = _header[0] & 0x80 != 0;
    final opcode = _header[0] & 0xf;
    final bytes = Uint8List.fromList(_header);
    _header.clear();
    _control = opcode >= 8;
    if (_control) {
      if (len < 0 || len > 125 || (opcode == 8 && _message != null)) {
        violated = true;
        return true;
      }
      if (opcode == 8) peerClosed = true;
      if (_message != null) _held.clear();
    } else {
      final size = (_message ?? 0) + len;
      if (len < 0 || len > kMaxChannelMessage || size > kMaxChannelMessage) {
        violated = true;
        return true;
      }
      _message = fin ? null : size;
    }
    _left = len;
    _pass(bytes);
    return true;
  }

  void _onDone() {
    ended = true;
    if (!_in.isClosed) unawaited(_in.close());
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _in.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Future<dynamic> addStream(Stream<List<int>> stream) =>
      _socket.addStream(stream);

  @override
  Future<dynamic> close() => _socket.close();

  @override
  Future<dynamic> get done => _socket.done;

  @override
  void destroy() {
    // Lepas dulu: `destroy` mengirim "selesai" ke pendengarnya, padahal
    // [ended] berarti seberang yang mengakhiri.
    _sub?.cancel().ignore();
    _socket.destroy();
    if (!_in.isClosed) unawaited(_in.close());
  }

  // Hanya label untuk DevTools; yang asli melempar bila soket telanjur putus.
  @override
  InternetAddress get remoteAddress => InternetAddress.loopbackIPv4;
  @override
  int get remotePort => 0;

  /// Anggota `Socket` lain tidak dipakai `WebSocket`.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
