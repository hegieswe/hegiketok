// Server SSH palsu yang hanya sampai KEXINIT: mengirim banner dan KEXINIT
// (dengan atau tanpa strict kex), mencatat KEXINIT klien, lalu memutus.
// Dipakai untuk memastikan daftar algoritma yang DITAWARKAN klien.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

const strictKexServerName = 'kex-strict-s-v00@openssh.com';

/// Cipher yang ditawarkan server palsu: semuanya, chacha20 lebih dulu.
const fakeServerCiphers = [
  'chacha20-poly1305@openssh.com',
  'aes256-gcm@openssh.com',
  'aes128-gcm@openssh.com',
  'aes256-ctr',
  'aes128-ctr',
];

const fakeServerMacs = [
  'hmac-sha2-256-etm@openssh.com',
  'hmac-sha2-512-etm@openssh.com',
  'hmac-sha2-256',
  'hmac-sha2-512',
];

/// Isi KEXINIT yang dikirim klien.
class ClientKexInit {
  ClientKexInit(this.lists, {required this.bannerCount});

  /// Urutan RFC 4253 §7.1: kex, hostkey, enc c→s, enc s→c, mac c→s, mac s→c.
  final List<List<String>> lists;

  /// Berapa kali klien mengirim baris versi `SSH-…` sebelum KEXINIT-nya.
  final int bannerCount;

  List<String> get kex => lists[0];
  List<String> get cipherC2S => lists[2];
  List<String> get cipherS2C => lists[3];
  List<String> get macC2S => lists[4];
  List<String> get macS2C => lists[5];

  /// Cipher yang akan terpilih: entri pertama klien yang juga dimiliki server.
  String negotiatedCipher() =>
      cipherC2S.firstWhere(fakeServerCiphers.contains);
}

enum FakeKexMode {
  /// Banner, lalu KEXINIT begitu banner klien diterima (seperti OpenSSH).
  normal,

  /// KEXINIT server baru dikirim sesudah KEXINIT klien diterima.
  waitForClient,

  /// Putus tepat sesudah banner klien diterima.
  closeAfterBanner,
}

class FakeKexServer {
  FakeKexServer._(this._server, this._strictKex, this._mode, this._preBanner);

  final ServerSocket _server;
  final bool _strictKex;
  final FakeKexMode _mode;
  final List<String> _preBanner;
  final _kexInit = Completer<ClientKexInit>();

  static Future<FakeKexServer> start({
    required bool strictKex,
    FakeKexMode mode = FakeKexMode.normal,
    List<String> preBanner = const [],
    InternetAddress? address,
  }) async {
    final server =
        await ServerSocket.bind(address ?? InternetAddress.loopbackIPv4, 0);
    final fake = FakeKexServer._(server, strictKex, mode, preBanner);
    server.listen(fake._serve);
    return fake;
  }

  int get port => _server.port;

  /// KEXINIT klien pertama yang diterima.
  Future<ClientKexInit> get clientKexInit => _kexInit.future;

  Future<void> close() => _server.close();

  void _serve(Socket s) {
    final buf = BytesBuilder(copy: false);
    var bannerSeen = false;
    var sentKexInit = false;
    var done = false;
    for (final line in _preBanner) {
      s.add(latin1.encode('$line\r\n'));
    }
    s.add(latin1.encode('SSH-2.0-FakeSSH_1.0\r\n'));

    void sendKexInit() {
      if (sentKexInit) return;
      sentKexInit = true;
      s.add(_kexInitPacket());
    }

    s.listen((data) {
      if (done) return;
      buf.add(data);
      var bytes = buf.toBytes();
      if (!bannerSeen) {
        final nl = bytes.indexOf(0x0a);
        if (nl < 0) return;
        bannerSeen = true;
        bytes = Uint8List.sublistView(bytes, nl + 1);
        buf
          ..clear()
          ..add(bytes);
        switch (_mode) {
          case FakeKexMode.normal:
            sendKexInit();
          case FakeKexMode.waitForClient:
            break;
          case FakeKexMode.closeAfterBanner:
            done = true;
            s.destroy();
            return;
        }
      }
      // Baris versi kedua (seharusnya tidak pernah ada).
      var banners = 1;
      if (bytes.length >= 4 && latin1.decode(bytes.sublist(0, 4)) == 'SSH-') {
        banners = 2;
        final nl = bytes.indexOf(0x0a);
        if (nl < 0) return;
        bytes = Uint8List.sublistView(bytes, nl + 1);
      }
      if (bytes.length < 4) return;
      final len = ByteData.sublistView(bytes).getUint32(0);
      if (bytes.length < 4 + len) return;
      final pad = bytes[4];
      final payload = Uint8List.sublistView(bytes, 5, 4 + len - pad);
      done = true;
      if (payload.isEmpty || payload[0] != 20) {
        if (!_kexInit.isCompleted) {
          _kexInit.completeError(StateError('bukan KEXINIT: ${payload.first}'));
        }
      } else if (!_kexInit.isCompleted) {
        _kexInit.complete(
            ClientKexInit(_nameLists(payload), bannerCount: banners));
      }
      if (_mode == FakeKexMode.waitForClient) sendKexInit();
      Timer(const Duration(milliseconds: 50), s.destroy);
    }, onError: (_) {}, cancelOnError: true);
  }

  Uint8List _kexInitPacket() {
    final p = BytesBuilder()
      ..addByte(20)
      ..add(List.filled(16, 7));
    void nameList(List<String> names) {
      final b = latin1.encode(names.join(','));
      p
        ..add(_u32(b.length))
        ..add(b);
    }

    nameList([
      'curve25519-sha256',
      'curve25519-sha256@libssh.org',
      if (_strictKex) strictKexServerName,
    ]);
    nameList(['ssh-ed25519']);
    nameList(fakeServerCiphers);
    nameList(fakeServerCiphers);
    nameList(fakeServerMacs);
    nameList(fakeServerMacs);
    nameList(['none']);
    nameList(['none']);
    nameList([]);
    nameList([]);
    p
      ..addByte(0)
      ..add(_u32(0));
    final payload = p.toBytes();
    var pad = 8 - (5 + payload.length) % 8;
    if (pad < 4) pad += 8;
    return (BytesBuilder()
          ..add(_u32(1 + payload.length + pad))
          ..addByte(pad)
          ..add(payload)
          ..add(List.filled(pad, 0)))
        .toBytes();
  }

  static List<int> _u32(int v) =>
      (ByteData(4)..setUint32(0, v)).buffer.asUint8List();

  static List<List<String>> _nameLists(Uint8List payload) {
    final view = ByteData.sublistView(payload);
    var off = 17;
    final lists = <List<String>>[];
    for (var i = 0; i < 6; i++) {
      final n = view.getUint32(off);
      off += 4;
      final s = latin1.decode(payload.sublist(off, off + n));
      off += n;
      lists.add(s.isEmpty ? [] : s.split(','));
    }
    return lists;
  }
}
