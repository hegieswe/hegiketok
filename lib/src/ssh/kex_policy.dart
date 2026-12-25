// Urutan algoritma SSH yang bergantung pada strict key exchange (mitigasi
// Terrapin, CVE-2023-48795).
//
// chacha20-poly1305 jauh lebih cepat daripada AES-GCM di pustaka SSH ini,
// tetapi bersama MAC *-etm untuk CBC/CTR ia rentan Terrapin bila server tidak
// mendukung strict kex. Klien dartssh2 mengirim KEXINIT-nya segera sesudah
// banner, sebelum KEXINIT server diterima, dan urutan klienlah yang
// menentukan algoritma terpilih. Jadi KEXINIT server dibaca lebih dulu di
// sini, di atas soket yang sama, lalu diputar ulang apa adanya ke klien
// SSH yang dibuat dengan urutan yang sesuai.
import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

/// Identitas versi klien. Harus sama dengan `ident` yang diberikan ke
/// `SSHClient`, karena banner ini dikirim lebih dulu oleh [readKexPrelude].
const sshClientIdent = 'DartSSH_2.0';

/// Penanda server yang mendukung strict kex.
const strictKexServerIndicator = 'kex-strict-s-v00@openssh.com';

/// Batas waktu menunggu KEXINIT server sesudah banner kita terkirim. Server
/// yang lebih lambat (atau menunggu KEXINIT klien) mendapat daftar aman.
const kexPreludeWait = Duration(seconds: 3);

/// Batas pertukaran versi dartssh2 untuk satu baris (penyangganya ditolak di
/// atas 10240 byte), dan batas baris pra-banner OpenSSH dan dartssh2.
const _maxLineBytes = 10240;
const _maxPreBannerLines = 1024;
const _maxKexInitPacket = 256 * 1024;

void _defaultDebugLog(String message) =>
    developer.log(message, name: 'hegiketok.ssh', level: 500);

/// Algoritma yang ditawarkan ke server.
///
/// Dengan strict kex: chacha20-poly1305 paling depan, sisanya bawaan pustaka.
/// Tanpa strict kex: chacha20 tidak ditawarkan sama sekali, AES-GCM paling
/// depan, dan MAC *-etm tidak ditawarkan supaya AES-CTR hanya berpasangan
/// dengan MAC biasa (encrypt-and-MAC), yang tidak rentan Terrapin.
SSHAlgorithms sshAlgorithmsFor({required bool strictKex}) {
  const defaults = SSHAlgorithms();
  if (strictKex) {
    return SSHAlgorithms(
      cipher: [
        SSHCipherType.chacha20poly1305,
        for (final c in defaults.cipher)
          if (c != SSHCipherType.chacha20poly1305) c,
      ],
    );
  }
  return SSHAlgorithms(
    cipher: [
      SSHCipherType.aes256gcm,
      SSHCipherType.aes128gcm,
      for (final c in defaults.cipher)
        if (c != SSHCipherType.chacha20poly1305 &&
            c != SSHCipherType.aes256gcm &&
            c != SSHCipherType.aes128gcm)
          c,
    ],
    mac: [
      for (final m in defaults.mac)
        if (!m.isEtm) m,
    ],
  );
}

/// Hasil [readKexPrelude]: soket untuk `SSHClient` dan apakah server
/// mengiklankan strict kex.
class KexPrelude {
  KexPrelude(this.socket, {required this.strictKex, this.timedOut = false});

  /// Soket yang memutar ulang semua byte yang sudah dibaca. Berikan ke
  /// `SSHClient` bersama `ident: sshClientIdent`.
  final SSHSocket socket;

  /// true hanya bila KEXINIT server terbaca utuh dan memuat
  /// [strictKexServerIndicator].
  final bool strictKex;

  /// KEXINIT server tidak datang dalam batas waktu (server yang menunggu
  /// KEXINIT klien, atau sangat lambat).
  final bool timedOut;
}

/// Kirim banner klien, baca banner dan KEXINIT server, lalu serahkan soketnya.
///
/// Tidak pernah melempar galat: soket yang putus, data yang aneh, atau server
/// yang tidak mengirim KEXINIT dalam [wait] semuanya menghasilkan
/// `strictKex: false` (daftar aman), dan galatnya muncul seperti biasa dari
/// klien SSH yang memakai soket hasil.
///
/// [debugLog] menerima satu baris tanpa data host saat batas waktu habis.
Future<KexPrelude> readKexPrelude(
  SSHSocket socket, {
  Duration wait = kexPreludeWait,
  void Function(String message) debugLog = _defaultDebugLog,
}) {
  final banner = latin1.encode('SSH-2.0-$sshClientIdent\r\n');
  final out = Completer<KexPrelude>();
  final scan = _KexInitScanner();
  final events = StreamController<Uint8List>();
  late final StreamSubscription<Uint8List> sub;
  Timer? timer;
  var handedOver = false;
  var ended = false;

  void handOver(bool strict, {bool timedOut = false}) {
    if (handedOver) return;
    handedOver = true;
    timer?.cancel();
    // Baris pra-banner yang sudah utuh tidak diputar ulang: tidak masuk hash
    // pertukaran (V_S hanya baris banner, RFC 4253 §8) dan dartssh2 toh
    // membuangnya; diputar ulang sekaligus, jumlahnya bisa melewati batas
    // 10240 byte penyangga versi dartssh2 yang sebenarnya per baris. Banner
    // sebagai satu event, sisanya event berikutnya: dartssh2 mengurai banner
    // sendirian, persis seperti tanpa prelude.
    final bytes = scan.bytes;
    final from = scan.replayFrom;
    final cut = scan.bannerEnd ?? bytes.length;
    if (cut > from) events.add(Uint8List.fromList(bytes.sublist(from, cut)));
    if (bytes.length > cut) events.add(Uint8List.fromList(bytes.sublist(cut)));
    scan.release();
    if (ended) {
      events.close();
    } else {
      sub.onData(events.add);
    }
    out.complete(KexPrelude(
      _PreludeSocket(socket, events, sub, banner),
      strictKex: strict,
      timedOut: timedOut,
    ));
  }

  sub = socket.stream.listen(
    (data) {
      final r = scan.add(data);
      if (r != null) handOver(r);
    },
    onError: (Object e, StackTrace st) {
      // Byte yang sudah dibaca lebih dulu, baru galatnya.
      handOver(false);
      events.addError(e, st);
    },
    onDone: () {
      ended = true;
      if (handedOver) {
        events.close();
      } else {
        handOver(false);
      }
    },
  );
  events
    ..onPause = sub.pause
    ..onResume = sub.resume
    ..onCancel = sub.cancel;

  try {
    socket.sink.add(banner);
  } catch (_) {
    handOver(false);
    return out.future;
  }
  timer = Timer(wait, () {
    debugLog('KEXINIT server tidak datang dalam ${wait.inMilliseconds} ms; '
        'memakai daftar cipher aman tanpa chacha20.');
    handOver(false, timedOut: true);
  });
  return out.future;
}

/// Pembaca bertahap banner dan KEXINIT pertama server. Byte disimpan di
/// penyangga yang tumbuh berlipat (tanpa menyalin ulang semuanya tiap potong),
/// dan pemindaian baris dilanjutkan dari posisi terakhir.
class _KexInitScanner {
  Uint8List _buf = Uint8List(4096);
  int _len = 0;
  int _lineStart = 0;

  /// Posisi tepat sesudah baris banner `SSH-…`, bila sudah terbaca.
  int? bannerEnd;
  int? _bannerStart;
  int _preBannerLines = 0;
  bool? _result;

  /// Awal byte yang diputar ulang: banner, atau baris yang belum utuh.
  /// Baris pra-banner yang sudah utuh dilewati.
  int get replayFrom => _bannerStart ?? _lineStart;

  Uint8List get bytes => Uint8List.sublistView(_buf, 0, _len);

  void release() {
    _buf = Uint8List(0);
    _len = 0;
  }

  /// null = belum cukup data; true/false = keputusan strict kex.
  bool? add(Uint8List data) {
    if (_len + data.length > _buf.length) {
      var cap = _buf.length * 2;
      while (cap < _len + data.length) {
        cap *= 2;
      }
      _buf = Uint8List(cap)..setRange(0, _len, _buf);
    }
    _buf.setRange(_len, _len + data.length, data);
    _len += data.length;
    return _result ??= _scan();
  }

  bool? _scan() {
    final b = _buf;
    // Baris sebelum banner (RFC 4253 §4.2), lalu banner `SSH-…`.
    while (bannerEnd == null) {
      var nl = -1;
      for (var i = _lineStart; i < _len; i++) {
        if (b[i] == 0x0a) {
          nl = i;
          break;
        }
      }
      if (nl < 0) return _len - _lineStart > _maxLineBytes ? false : null;
      if (nl + 1 - _lineStart > _maxLineBytes) return false;
      final isBanner = nl - _lineStart >= 4 &&
          b[_lineStart] == 0x53 && // S
          b[_lineStart + 1] == 0x53 && // S
          b[_lineStart + 2] == 0x48 && // H
          b[_lineStart + 3] == 0x2d; // -
      if (isBanner) {
        _bannerStart = _lineStart;
        bannerEnd = nl + 1;
      } else if (++_preBannerLines > _maxPreBannerLines) {
        _lineStart = nl + 1;
        return false;
      }
      _lineStart = nl + 1;
    }
    // Paket KEXINIT pertama, belum terenkripsi.
    final off = bannerEnd!;
    if (_len - off < 5) return null;
    final view = ByteData.sublistView(b, 0, _len);
    final len = view.getUint32(off);
    if (len < 2 || len > _maxKexInitPacket) return false;
    if (_len - off < 4 + len) return null;
    final pad = b[off + 4];
    final end = off + 4 + len - pad;
    var p = off + 5;
    if (end <= p || b[p] != 20) return false;
    p += 1 + 16; // id + cookie
    if (end - p < 4) return false;
    final n = view.getUint32(p);
    p += 4;
    if (n > end - p) return false;
    final kex = latin1.decode(Uint8List.sublistView(b, p, p + n)).split(',');
    return kex.contains(strictKexServerIndicator);
  }
}

/// Soket yang memutar ulang byte yang sudah dibaca dan menelan banner klien
/// kedua (banner itu sudah dikirim oleh [readKexPrelude]).
class _PreludeSocket implements SSHSocket {
  _PreludeSocket(this._inner, this._events, this._sub, List<int> banner)
      : sink = _SkipFirstSink(_inner.sink, banner);

  final SSHSocket _inner;
  final StreamController<Uint8List> _events;
  final StreamSubscription<Uint8List> _sub;

  @override
  Stream<Uint8List> get stream => _events.stream;

  @override
  final StreamSink<List<int>> sink;

  @override
  Future<void> get done => _inner.done;

  @override
  Future<void> close() => _inner.close();

  /// Seperti soket mentah: pendengar [stream] mendapat selesai (mis.
  /// transport yang masih hidup menutup dirinya).
  @override
  void destroy() {
    _sub.cancel();
    if (!_events.isClosed) _events.close();
    _inner.destroy();
  }

  @override
  Future<void> flush() => _inner.flush();

  @override
  String toString() => _inner.toString();
}

class _SkipFirstSink implements StreamSink<List<int>> {
  _SkipFirstSink(this._inner, this._skip);

  final StreamSink<List<int>> _inner;
  List<int>? _skip;

  @override
  void add(List<int> data) {
    final skip = _skip;
    _skip = null;
    if (skip != null && _sameBytes(skip, data)) return;
    _inner.add(data);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _inner.addError(error, stackTrace);

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final d in stream) {
      add(d);
    }
  }

  @override
  Future<void> close() => _inner.close();

  @override
  Future<void> get done => _inner.done;

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
