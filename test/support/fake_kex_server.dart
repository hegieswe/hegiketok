// Server SSH palsu untuk tes urutan algoritma: mengirim banner dan KEXINIT
// (dengan atau tanpa strict kex) dan mencatat KEXINIT klien. Dalam mode
// [FakeKexMode.fullKex] ia juga menyelesaikan pertukaran kunci curve25519
// dengan host key ed25519 sungguhan sampai NEWKEYS klien diterima, sehingga
// tanda tangan atas hash pertukaran (V_C, V_S, I_C, I_S) benar-benar diuji.
// ignore_for_file: implementation_imports
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/kex/kex_x25519.dart';
import 'package:dartssh2/src/ssh_kex_utils.dart';
import 'package:nexus_term/src/ssh/ssh_keys.dart';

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

  /// Seperti [normal], lalu pertukaran kunci lengkap sampai NEWKEYS klien.
  fullKex,
}

class FakeKexServer {
  FakeKexServer._(this._server, this._strictKex, this._mode, this._preBanner,
      this._bareLf, this._extraKexNames, this._crlfCookie, this._ciphers,
      this._macs);

  final ServerSocket _server;
  final bool _strictKex;
  final FakeKexMode _mode;
  final List<String> _preBanner;
  final bool _bareLf;
  final List<String> _extraKexNames;
  final bool _crlfCookie;
  final List<String> _ciphers;
  final List<String> _macs;
  final _kexInit = Completer<ClientKexInit>();
  final _newKeys = Completer<void>();
  late final SSHKeyPair _hostKey =
      SSHKeyPair.fromPem(generateEd25519Key().privatePem).first;

  /// [bareLf]: banner server diakhiri `\n` saja. [crlfCookie]: cookie KEXINIT
  /// memuat byte `\r\n`. [extraKexNames]: nama kex tambahan (tidak dikenal
  /// klien) untuk memperbesar KEXINIT. [ciphers] dan [macs]: yang
  /// ditawarkan server (bawaan [fakeServerCiphers], [fakeServerMacs]).
  static Future<FakeKexServer> start({
    required bool strictKex,
    FakeKexMode mode = FakeKexMode.normal,
    List<String> preBanner = const [],
    bool bareLf = false,
    bool crlfCookie = false,
    List<String> extraKexNames = const [],
    List<String> ciphers = fakeServerCiphers,
    List<String> macs = fakeServerMacs,
  }) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final fake = FakeKexServer._(server, strictKex, mode, preBanner, bareLf,
        extraKexNames, crlfCookie, ciphers, macs);
    server.listen(fake._serve);
    return fake;
  }

  int get port => _server.port;

  /// KEXINIT klien pertama yang diterima.
  Future<ClientKexInit> get clientKexInit => _kexInit.future;

  /// Selesai saat klien mengirim NEWKEYS (hanya [FakeKexMode.fullKex]): klien
  /// sudah memverifikasi tanda tangan host key atas hash pertukaran.
  Future<void> get clientNewKeys => _newKeys.future;

  Future<void> close() => _server.close();

  static const _serverVersion = 'SSH-2.0-FakeSSH_1.0';

  void _serve(Socket s) {
    var buf = Uint8List(0);
    String? clientVersion;
    var banners = 0;
    var sentKexInit = false;
    var done = false;
    late Uint8List serverKexInit;
    Uint8List? clientKexInit;

    for (final line in _preBanner) {
      s.add(latin1.encode('$line\r\n'));
    }
    s.add(latin1.encode(_bareLf ? '$_serverVersion\n' : '$_serverVersion\r\n'));

    void sendKexInit() {
      if (sentKexInit) return;
      sentKexInit = true;
      serverKexInit = _kexInitPayload();
      s.add(_packet(serverKexInit));
    }

    void finish() {
      done = true;
      Timer(const Duration(milliseconds: 50), s.destroy);
    }

    void onPayload(Uint8List payload) {
      final id = payload.isEmpty ? -1 : payload[0];
      if (clientKexInit == null) {
        if (id != 20) {
          if (!_kexInit.isCompleted) {
            _kexInit.completeError(StateError('bukan KEXINIT: $id'));
          }
          finish();
          return;
        }
        clientKexInit = payload;
        if (!_kexInit.isCompleted) {
          _kexInit.complete(
              ClientKexInit(_nameLists(payload), bannerCount: banners));
        }
        if (_mode == FakeKexMode.waitForClient) sendKexInit();
        if (_mode != FakeKexMode.fullKex) finish();
        return;
      }
      if (id == 30) {
        // SSH_MSG_KEX_ECDH_INIT: string Q_C.
        final qc = _readString(payload, 1);
        final kex = SSHKexX25519();
        final hostKeyBlob = _hostKey.toPublicKey().encode();
        final hash = SSHKexUtils.computeExchangeHash(
          digest: SSHKexType.x25519Rfc.createDigest(),
          clientVersion: clientVersion!,
          serverVersion: _serverVersion,
          clientKexInit: clientKexInit!,
          serverKexInit: serverKexInit,
          hostKey: hostKeyBlob,
          clientPublicKey: qc,
          serverPublicKey: kex.publicKey,
          sharedSecret: kex.computeSecret(qc),
        );
        final reply = BytesBuilder()
          ..addByte(31)
          ..add(_string(hostKeyBlob))
          ..add(_string(kex.publicKey))
          ..add(_string(_hostKey.sign(hash).encode()));
        s
          ..add(_packet(reply.toBytes()))
          ..add(_packet(Uint8List.fromList([21])));
        return;
      }
      if (id == 21 && !_newKeys.isCompleted) _newKeys.complete();
      finish();
    }

    s.listen((data) {
      if (done) return;
      buf = Uint8List.fromList([...buf, ...data]);
      if (clientVersion == null) {
        final nl = buf.indexOf(0x0a);
        if (nl < 0) return;
        var line = latin1.decode(buf.sublist(0, nl));
        if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
        clientVersion = line;
        banners = 1;
        buf = buf.sublist(nl + 1);
        switch (_mode) {
          case FakeKexMode.normal:
          case FakeKexMode.fullKex:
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
      if (clientKexInit == null &&
          buf.length >= 4 &&
          latin1.decode(buf.sublist(0, 4)) == 'SSH-') {
        final nl = buf.indexOf(0x0a);
        if (nl < 0) return;
        banners++;
        buf = buf.sublist(nl + 1);
      }
      while (!done && buf.length >= 4) {
        final len = ByteData.sublistView(buf).getUint32(0);
        if (buf.length < 4 + len) return;
        final pad = buf[4];
        final payload = Uint8List.fromList(buf.sublist(5, 4 + len - pad));
        buf = buf.sublist(4 + len);
        onPayload(payload);
      }
    }, onError: (_) {}, cancelOnError: true);
  }

  Uint8List _kexInitPayload() {
    final cookie = List<int>.filled(16, 7);
    if (_crlfCookie) {
      cookie[3] = 0x0d;
      cookie[4] = 0x0a;
    }
    final p = BytesBuilder()
      ..addByte(20)
      ..add(cookie);
    void nameList(List<String> names) => p.add(_string(
        latin1.encode(names.join(','))));

    nameList([
      'curve25519-sha256',
      if (_strictKex) strictKexServerName,
      ..._extraKexNames,
    ]);
    nameList(['ssh-ed25519']);
    nameList(_ciphers);
    nameList(_ciphers);
    nameList(_macs);
    nameList(_macs);
    nameList(['none']);
    nameList(['none']);
    nameList([]);
    nameList([]);
    p
      ..addByte(0)
      ..add(_u32(0));
    return p.toBytes();
  }

  static Uint8List _packet(Uint8List payload) {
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

  static List<int> _string(List<int> b) => [..._u32(b.length), ...b];

  static Uint8List _readString(Uint8List payload, int off) {
    final n = ByteData.sublistView(payload).getUint32(off);
    return Uint8List.sublistView(payload, off + 4, off + 4 + n);
  }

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
