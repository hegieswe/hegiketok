// Alat bantu soket untuk transport Kubernetes: pembaca jabat tangan proxy yang
// tidak menelan byte setelah header, dan jembatan loopback sekali-pakai yang
// mengubah aliran apa pun (kanal SSH, socket proxy) menjadi `Socket` native.
//
// Kenapa jembatan: `SecureSocket.secure` hanya menerima `Socket` native yang
// belum pernah di-listen. Socket proxy sudah di-listen untuk membaca balasan
// jabat tangan, dan kanal SSH bukan `Socket` sama sekali — maka keduanya
// disambungkan ke pasangan socket 127.0.0.1 dan sisi kliennya yang dipakai.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Nyalakan keepalive TCP di [s]: kernel bertanya ke seberang setelah 30 dtk
/// diam, lalu tiap 10 dtk, dan memutus soketnya setelah 6 kali tak terjawab
/// (±90 dtk). Ini yang mengenali koneksi mati di bawah stream yang sah diam
/// lama, seperti log.
///
/// Harus dipasang di soket yang keluar dari mesin ini, bukan di jembatan
/// loopback. Di belakang proxy, yang diperiksa hanya jalur ke proxy-nya.
Socket enableKeepAlive(Socket s) {
  final (socket, options) = Platform.isMacOS
      ? (0x0008, const [(0x10, 30), (0x101, 10), (0x102, 6)])
      : Platform.isLinux
      ? (9, const [(4, 30), (5, 10), (6, 6)])
      : (null, const <(int, int)>[]);
  if (socket == null) return s;
  try {
    s.setRawOption(
      RawSocketOption.fromBool(RawSocketOption.levelSocket, socket, true),
    );
    for (final (option, value) in options) {
      s.setRawOption(
        RawSocketOption.fromInt(RawSocketOption.levelTcp, option, value),
      );
    }
  } catch (_) {
    // Tambahan saja: koneksinya tetap sah tanpa ini.
  }
  return s;
}

/// Pembaca berbasis langganan untuk jabat tangan proxy. Setelah jabat tangan
/// selesai, [detach] mengembalikan sisa aliran — termasuk byte yang sudah
/// terbaca setelah header — tanpa ada yang hilang.
class HandshakeReader {
  HandshakeReader(Stream<List<int>> source) {
    _sub = source.listen(_onData, onError: _onError, onDone: _onDone);
  }

  late final StreamSubscription<List<int>> _sub;
  final _buf = <int>[];
  Completer<void>? _wake;
  Object? _error;
  StackTrace? _errorTrace;
  bool _done = false;
  StreamController<List<int>>? _out;

  void _onData(List<int> data) {
    final out = _out;
    if (out != null) {
      out.add(data);
      return;
    }
    _buf.addAll(data);
    _signal();
  }

  void _onError(Object e, StackTrace st) {
    final out = _out;
    if (out != null) {
      out.addError(e, st);
      return;
    }
    _error = e;
    _errorTrace = st;
    _signal();
  }

  void _onDone() {
    _done = true;
    final out = _out;
    if (out != null) {
      out.close();
      return;
    }
    _signal();
  }

  void _signal() {
    final w = _wake;
    _wake = null;
    w?.complete();
  }

  Future<void> _more() async {
    final e = _error;
    if (e != null) Error.throwWithStackTrace(e, _errorTrace!);
    if (_done) {
      throw const SocketException('Koneksi ditutup di tengah jabat tangan.');
    }
    await (_wake = Completer<void>()).future;
  }

  /// Tepat [n] byte.
  Future<Uint8List> read(int n) async {
    while (_buf.length < n) {
      await _more();
    }
    final out = Uint8List.fromList(_buf.sublist(0, n));
    _buf.removeRange(0, n);
    return out;
  }

  /// Byte sampai dan termasuk [delimiter]; gagal bila melebihi [max] byte.
  Future<Uint8List> readUntil(List<int> delimiter, {int max = 16384}) async {
    var from = 0;
    while (true) {
      final i = _indexOf(delimiter, from);
      if (i >= 0) return read(i + delimiter.length);
      if (_buf.length > max) {
        throw const FormatException('Balasan jabat tangan terlalu panjang.');
      }
      from = _buf.length - delimiter.length + 1;
      if (from < 0) from = 0;
      await _more();
    }
  }

  int _indexOf(List<int> d, int from) {
    for (var i = from; i + d.length <= _buf.length; i++) {
      var ok = true;
      for (var j = 0; j < d.length; j++) {
        if (_buf[i + j] != d[j]) {
          ok = false;
          break;
        }
      }
      if (ok) return i;
    }
    return -1;
  }

  /// Sisa aliran setelah jabat tangan: dimulai dengan byte yang sudah
  /// tersangga, lalu data berikutnya. Hanya boleh dipanggil sekali.
  Stream<List<int>> detach() {
    final out = _out = StreamController<List<int>>(
      onPause: _sub.pause,
      onResume: _sub.resume,
      onCancel: _sub.cancel,
    );
    if (_buf.isNotEmpty) {
      out.add(Uint8List.fromList(_buf));
      _buf.clear();
    }
    final e = _error;
    if (e != null) out.addError(e, _errorTrace);
    if (_done) out.close();
    return out.stream;
  }
}

/// true bila koneksi yang diterima listener adalah sisi klien kita sendiri.
bool isBridgePeer({
  required InternetAddress peerAddress,
  required int peerPort,
  required InternetAddress clientAddress,
  required int clientPort,
}) => peerPort == clientPort && peerAddress.address == clientAddress.address;

/// Semua yang dibuka untuk SATU upaya menyambung, supaya bisa dilepas seketika
/// saat upaya itu dibatalkan. Dibawa lewat zone, jadi dialer mana pun bisa
/// mendaftarkan soketnya tanpa menambah parameter.
class ConnectScope {
  static ConnectScope? get current =>
      Zone.current[ConnectScope] as ConnectScope?;

  final _owned = <void Function()>[];
  final _cancelled = Completer<void>();

  bool get cancelled => _cancelled.isCompleted;
  Future<void> get whenCancelled => _cancelled.future;

  Future<T> run<T>(Future<T> Function() body) =>
      runZoned(body, zoneValues: {ConnectScope: this});

  /// Panggil [release] saat dibatalkan; langsung bila sudah dibatalkan.
  void own(void Function() release) {
    if (cancelled) {
      release();
    } else {
      _owned.add(release);
    }
  }

  /// Koneksinya jadi: sejak ini pemakainya yang menutup.
  void finish() => _owned.clear();

  void cancel() {
    if (cancelled) return;
    _cancelled.complete();
    for (final release in _owned.toList()) {
      release();
    }
    _owned.clear();
  }
}

/// Jembatan di belakang sebuah soket klien hasil [loopbackBridge].
class BridgeLink {
  BridgeLink._(this._stop);

  static final _of = Expando<BridgeLink>();

  /// Jembatan milik [client], atau null bila soket itu bukan hasil jembatan.
  static BridgeLink? of(Socket client) => _of[client];

  final void Function() _stop;
  bool _finished = false;
  int _taken = 0;
  Timer? _drain;

  /// Putuskan kedua sisi sekarang juga.
  void cut() {
    if (_finished) return;
    _finished = true;
    _drain?.cancel();
    _stop();
  }

  /// Sisi klien sudah dibuang. Yang sudah ditulisnya masih diteruskan, tetapi
  /// seberang yang berhenti membaca tidak boleh menahan koneksinya.
  void clientGone() {
    if (_finished || _drain != null) return;
    var seen = _taken;
    _drain = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_taken == seen) cut();
      seen = _taken;
    });
  }
}

/// TLS di atas [raw], dengan batas waktu yang benar-benar melepas soketnya.
///
/// `SecureSocket.secure` mengambil alih soketnya: sejak itu `destroy()` pada
/// [raw] tidak berpengaruh, dan jabat tangan yang tidak dijawab memegangnya
/// selamanya. Karena itu TLS selalu dipasang di ujung jembatan loopback, dan
/// yang diputus adalah ujung lainnya.
Future<SecureSocket> secureBridged(
  Socket raw, {
  required String host,
  required Duration timeout,
  required Exception Function() onTimeout,
  SecurityContext? context,
  bool Function(X509Certificate certificate)? onBadCertificate,
}) async {
  var client = raw;
  if (BridgeLink.of(raw) == null) {
    // HttpClient hanya menyetelnya di ujung jembatan.
    raw.setOption(SocketOption.tcpNoDelay, true);
    client = await loopbackBridge(
      input: raw,
      output: raw,
      closeRemote: raw.destroy,
    );
  }
  final link = BridgeLink.of(client)!;
  ConnectScope.current?.own(link.cut);
  try {
    final tls = await SecureSocket.secure(
      client,
      host: host,
      context: context,
      onBadCertificate: onBadCertificate,
    ).timeout(timeout, onTimeout: () => throw onTimeout());
    return _BridgedSecureSocket(tls, link);
  } catch (_) {
    link.cut();
    rethrow;
  }
}

/// Soket TLS yang ikut memberi tahu jembatannya saat dibuang; selain itu
/// meneruskan semuanya.
class _BridgedSecureSocket extends StreamView<Uint8List>
    implements SecureSocket {
  _BridgedSecureSocket(this._tls, this._link) : super(_tls);

  final SecureSocket _tls;
  final BridgeLink _link;

  @override
  void destroy() {
    _tls.destroy();
    _link.clientGone();
  }

  @override
  Encoding get encoding => _tls.encoding;
  @override
  set encoding(Encoding value) => _tls.encoding = value;
  @override
  void add(List<int> data) => _tls.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _tls.addError(error, stackTrace);
  @override
  Future<dynamic> addStream(Stream<List<int>> stream) => _tls.addStream(stream);
  @override
  Future<dynamic> flush() => _tls.flush();
  @override
  Future<dynamic> close() => _tls.close();
  @override
  Future<dynamic> get done => _tls.done;
  @override
  void write(Object? object) => _tls.write(object);
  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      _tls.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _tls.writeCharCode(charCode);
  @override
  void writeln([Object? object = '']) => _tls.writeln(object);
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _tls.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) => _tls.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _tls.setRawOption(option);
  @override
  InternetAddress get address => _tls.address;
  @override
  int get port => _tls.port;
  @override
  InternetAddress get remoteAddress => _tls.remoteAddress;
  @override
  int get remotePort => _tls.remotePort;
  @override
  X509Certificate? get peerCertificate => _tls.peerCertificate;
  @override
  String? get selectedProtocol => _tls.selectedProtocol;
  @override
  void renegotiate({
    bool useSessionCache = true,
    bool requestClientCertificate = false,
    bool requireClientCertificate = false,
  }) => throw UnsupportedError('renegotiate');
}

const _acceptTimeout = Duration(seconds: 5);

/// Jembatan loopback sekali-pakai: membuka `ServerSocket` di 127.0.0.1:0,
/// menyambung ke sana, menerima tepat satu koneksi (milik kita sendiri —
/// dicocokkan lewat alamat + port sumber; koneksi lain ditolak), lalu menutup
/// listener. Data mengalir dua arah antara socket yang diterima dan
/// [input]/[output]. Mengembalikan sisi klien: `Socket` native yang belum
/// di-listen, siap untuk `SecureSocket.secure`.
///
/// [closeRemote] dipanggil sekali saat salah satu sisi selesai atau galat.
/// [beforeConnect] hanya untuk tes: dipanggil dengan port listener sebelum
/// kita menyambung (mensimulasikan proses lain yang menyerobot).
Future<Socket> loopbackBridge({
  required Stream<List<int>> input,
  required StreamSink<List<int>> output,
  required void Function() closeRemote,
  Future<void> Function(int port)? beforeConnect,
}) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final early = <Socket>[];
  final matched = Completer<Socket>();
  Socket? client;
  int? clientPort;

  void consider(Socket s) {
    // 4-tuple penuh: di Linux seluruh 127.0.0.0/8 ada di `lo`, jadi proses
    // lain bisa memakai port sumber yang sama dari 127.0.0.2.
    final c = client!;
    if (!matched.isCompleted &&
        isBridgePeer(
          peerAddress: s.remoteAddress,
          peerPort: s.remotePort,
          clientAddress: c.address,
          clientPort: c.port,
        )) {
      matched.complete(s);
    } else {
      s.destroy();
    }
  }

  final sub = server.listen((s) {
    if (clientPort == null) {
      early.add(s);
    } else {
      consider(s);
    }
  });

  Socket peer;
  try {
    if (beforeConnect != null) await beforeConnect(server.port);
    final connected = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.port,
    );
    client = connected;
    clientPort = connected.port;
    for (final s in early) {
      consider(s);
    }
    early.clear();
    peer = await matched.future.timeout(_acceptTimeout);
  } catch (_) {
    client?.destroy();
    for (final s in early) {
      s.destroy();
    }
    closeRemote();
    rethrow;
  } finally {
    await sub.cancel();
    await server.close();
  }

  client.setOption(SocketOption.tcpNoDelay, true);
  peer.setOption(SocketOption.tcpNoDelay, true);

  final link = BridgeLink._(() {
    peer.destroy();
    closeRemote();
  });
  BridgeLink._of[client] = link;
  final teardown = link.cut;

  // lokal → remote. Selesai saat klien menutup socket-nya.
  final upstream = peer.map((data) {
    link._taken++;
    return data;
  });
  output.addStream(upstream).then((_) => teardown(), onError: (_) => teardown());
  // remote → lokal. Saat remote selesai, kirim sisa data lalu FIN ke klien;
  // klien menutup → cabang di atas memanggil teardown.
  peer
      .addStream(input)
      .then(
        (_) => peer.close().then((_) {}, onError: (_) => teardown()),
        onError: (_) => teardown(),
      );
  return client;
}
