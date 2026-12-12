// Alat bantu soket untuk transport Kubernetes: pembaca jabat tangan proxy yang
// tidak menelan byte setelah header, dan jembatan loopback sekali-pakai yang
// mengubah aliran apa pun (kanal SSH, socket proxy) menjadi `Socket` native.
//
// Kenapa jembatan: `SecureSocket.secure` hanya menerima `Socket` native yang
// belum pernah di-listen. Socket proxy sudah di-listen untuk membaca balasan
// jabat tangan, dan kanal SSH bukan `Socket` sama sekali — maka keduanya
// disambungkan ke pasangan socket 127.0.0.1 dan sisi kliennya yang dipakai.
import 'dart:async';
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

  var finished = false;
  void teardown() {
    if (finished) return;
    finished = true;
    peer.destroy();
    closeRemote();
  }

  // lokal → remote. Selesai saat klien menutup socket-nya.
  output.addStream(peer).then((_) => teardown(), onError: (_) => teardown());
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
