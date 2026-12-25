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
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

/// Identitas versi klien. Harus sama dengan `ident` yang diberikan ke
/// `SSHClient`, karena banner ini dikirim lebih dulu oleh [readKexPrelude].
const sshClientIdent = 'DartSSH_2.0';

/// Penanda server yang mendukung strict kex.
const strictKexServerIndicator = 'kex-strict-s-v00@openssh.com';

/// Batas waktu menunggu KEXINIT server sesudah banner kita terkirim. Server
/// yang lebih lambat (atau menunggu KEXINIT klien) mendapat daftar aman.
const kexPreludeWait = Duration(seconds: 5);

const _maxPreBannerBytes = 64 * 1024;
const _maxKexInitPacket = 256 * 1024;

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
  KexPrelude(this.socket, {required this.strictKex});

  /// Soket yang memutar ulang semua byte yang sudah dibaca. Berikan ke
  /// `SSHClient` bersama `ident: sshClientIdent`.
  final SSHSocket socket;

  /// true hanya bila KEXINIT server terbaca utuh dan memuat
  /// [strictKexServerIndicator].
  final bool strictKex;
}

/// Kirim banner klien, baca banner dan KEXINIT server, lalu serahkan soketnya.
///
/// Tidak pernah melempar galat: soket yang putus, data yang aneh, atau server
/// yang tidak mengirim KEXINIT dalam [wait] semuanya menghasilkan
/// `strictKex: false` (daftar aman), dan galatnya muncul seperti biasa dari
/// klien SSH yang memakai soket hasil.
Future<KexPrelude> readKexPrelude(
  SSHSocket socket, {
  Duration wait = kexPreludeWait,
}) {
  final banner = latin1.encode('SSH-2.0-$sshClientIdent\r\n');
  final out = Completer<KexPrelude>();
  final buffered = BytesBuilder(copy: false);
  final events = StreamController<Uint8List>();
  late final StreamSubscription<Uint8List> sub;
  Timer? timer;
  var handedOver = false;
  var ended = false;

  void handOver(bool strict) {
    if (handedOver) return;
    handedOver = true;
    timer?.cancel();
    if (buffered.isNotEmpty) events.add(buffered.takeBytes());
    if (ended) {
      events.close();
    } else {
      sub.onData(events.add);
    }
    out.complete(KexPrelude(
      _PreludeSocket(socket, events, sub, banner),
      strictKex: strict,
    ));
  }

  void inspect() {
    final r = _scanServerKexInit(buffered.toBytes());
    if (r != null) handOver(r);
  }

  sub = socket.stream.listen(
    (data) {
      buffered.add(data);
      inspect();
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
  timer = Timer(wait, () => handOver(false));
  return out.future;
}

/// null = belum cukup data; true/false = keputusan strict kex.
bool? _scanServerKexInit(Uint8List b) {
  // Baris sebelum banner (RFC 4253 §4.2), lalu banner `SSH-…`.
  var off = 0;
  while (true) {
    if (off > _maxPreBannerBytes) return false;
    final nl = b.indexOf(0x0a, off);
    if (nl < 0) return b.length - off > _maxPreBannerBytes ? false : null;
    final isBanner = nl - off >= 4 &&
        b[off] == 0x53 && // S
        b[off + 1] == 0x53 && // S
        b[off + 2] == 0x48 && // H
        b[off + 3] == 0x2d; // -
    off = nl + 1;
    if (isBanner) break;
  }
  // Paket KEXINIT pertama, belum terenkripsi.
  if (b.length - off < 5) return null;
  final view = ByteData.sublistView(b);
  final len = view.getUint32(off);
  if (len < 2 || len > _maxKexInitPacket) return false;
  if (b.length - off < 4 + len) return null;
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

  @override
  void destroy() {
    _sub.cancel();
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
