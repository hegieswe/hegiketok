// Sisi server untuk log dan kanal WebSocket di `fake_kube_api.dart`. Bingkai
// ditulis dan dibaca sendiri (bukan lewat `WebSocket` dart:io) supaya tes bisa
// mengirim bingkai rusak, berhenti membaca, atau tidak menjawab ping.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pointycastle/digests/sha1.dart';

String fakeWebSocketAccept(String key) => base64.encode(
  SHA1Digest().process(
    ascii.encode('${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11'),
  ),
);

/// Satu permintaan `pods/<nama>/log`; header 200 sudah terkirim.
class FakeLogStream {
  FakeLogStream(this.uri, this._socket) {
    _socket.done.ignore();
    _socket.listen((_) {}, onDone: destroy, onError: (_) => destroy());
  }

  final Uri uri;
  final Socket _socket;

  /// Klien sudah pergi, atau stream sudah diakhiri dari sini.
  bool closed = false;

  void write(List<int> data) {
    if (closed) return;
    _socket
      ..write('${data.length.toRadixString(16)}\r\n')
      ..add(data)
      ..write('\r\n');
  }

  Future<void> flush() => _socket.flush();

  /// Container selesai: stream diakhiri dengan rapi.
  Future<void> end() async {
    if (closed) return;
    _socket.write('0\r\n\r\n');
    await _socket.flush();
    destroy();
  }

  /// Koneksi putus di tengah jalan.
  void destroy() {
    closed = true;
    _socket.destroy();
  }
}

/// Satu kanal exec/port-forward dari sisi server.
class FakeChannel {
  FakeChannel(this.uri, this.offered, this._socket) {
    _socket.done.ignore();
    _sub = _socket.listen(_onData, onDone: destroy, onError: (_) => destroy());
  }

  final Uri uri;

  /// Subprotokol yang ditawarkan klien, berurutan.
  final List<String> offered;
  final Socket _socket;
  late final StreamSubscription<Uint8List> _sub;

  /// Pesan klien: (kanal, isi), berurutan.
  final received = <(int, Uint8List)>[];

  /// Dipanggil untuk tiap pesan klien, setelah dicatat.
  void Function(int channel, Uint8List data)? onMessage;
  int receivedBytes = 0;
  int pings = 0;

  /// Isi tiap pong dari klien.
  final pongs = <List<int>>[];

  /// Semua bingkai klien bertopeng (wajib menurut RFC 6455).
  bool allMasked = true;

  /// Kode dari bingkai close klien.
  int? closeCode;
  bool closed = false;
  bool answerPings = true;

  var _buf = Uint8List(0);

  static Uint8List frame(int opcode, List<int> data, {bool fin = true}) {
    final b = BytesBuilder()..addByte((fin ? 0x80 : 0) | opcode);
    if (data.length < 126) {
      b.addByte(data.length);
    } else if (data.length < 65536) {
      b.add([126, data.length >> 8, data.length & 0xff]);
    } else {
      b
        ..addByte(127)
        ..add(Uint8List(8)..buffer.asByteData().setUint64(0, data.length));
    }
    b.add(data);
    return b.takeBytes();
  }

  void send(int channel, List<int> data) =>
      raw(frame(2, Uint8List.fromList([channel, ...data])));

  /// Byte apa adanya ke klien.
  void raw(List<int> bytes) {
    if (!closed) _socket.add(bytes);
  }

  Future<void> flush() => _socket.flush();

  /// Berhenti/lanjut membaca dari klien.
  void pauseReading() => _sub.pause();
  void resumeReading() => _sub.resume();

  Future<void> close([int? code = 1000]) async {
    raw(frame(8, code == null ? const [] : [code >> 8, code & 0xff]));
    await _socket.flush();
    destroy();
  }

  void destroy() {
    closed = true;
    _socket.destroy();
  }

  void _onData(Uint8List data) {
    _buf = _buf.isEmpty
        ? data
        : (BytesBuilder()
                ..add(_buf)
                ..add(data))
              .takeBytes();
    while (_buf.length >= 2) {
      final masked = _buf[1] & 0x80 != 0;
      var len = _buf[1] & 0x7f;
      var at = 2;
      if (len == 126) {
        if (_buf.length < 4) return;
        len = _buf[2] << 8 | _buf[3];
        at = 4;
      } else if (len == 127) {
        if (_buf.length < 10) return;
        len = ByteData.sublistView(_buf, 2, 10).getUint64(0);
        at = 10;
      }
      if (!masked) allMasked = false;
      final mask = masked && _buf.length >= at + 4
          ? _buf.sublist(at, at + 4)
          : Uint8List(4);
      if (masked) at += 4;
      if (_buf.length < at + len) return;
      final body = _buf.sublist(at, at + len);
      for (var i = 0; i < body.length; i++) {
        body[i] ^= mask[i & 3];
      }
      final opcode = _buf[0] & 0xf;
      _buf = _buf.sublist(at + len);
      switch (opcode) {
        case 8:
          closeCode = body.length < 2 ? 1005 : body[0] << 8 | body[1];
          raw(frame(8, body));
        case 9:
          pings++;
          if (answerPings) raw(frame(10, body));
        case 10:
          pongs.add(body);
        case 1 || 2:
          receivedBytes += body.length - 1;
          received.add((body[0], body.sublist(1)));
          onMessage?.call(body[0], received.last.$2);
      }
    }
  }
}
