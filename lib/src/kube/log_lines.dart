// Dari byte `pods/log` (selalu `timestamps=true`) menjadi baris yang aman
// ditampilkan, dan [LogCursor] yang mengenali baris yang sudah diterima saat
// log diminta ulang.
//
// Isi log tidak dipercaya: escape ANSI, karakter kontrol, dan pembalik arah
// teks dibuang; UTF-8 rusak diganti, tidak melempar. Isi baris tidak pernah
// masuk ke galat atau log aplikasi.
import 'dart:convert';
import 'dart:typed_data';

/// Isi satu baris (byte, tanpa waktu) dipotong di sini, dengan tanda.
const kMaxLogLineBytes = 16 * 1024;

/// Cukup untuk stempel RFC3339 terpanjang beserta spasinya.
const _stampRoom = 64;

/// Penerima baris. [nanos]: waktu dari server dalam nanodetik sejak epoch
/// (DateTime hanya sampai mikrodetik), null bila barisnya tanpa waktu (pesan
/// kubelet sendiri). [wide]: teksnya memuat karakter di luar Latin-1, jadi
/// memakan 2 byte per karakter.
typedef LogLineSink = void Function(int? nanos, String text, bool wide);

/// Menyusun baris dari potongan byte yang terbelah di mana pun. Baris yang
/// terlalu panjang tidak pernah ditampung utuh.
class LogLineParser {
  LogLineParser(this._sink);

  final LogLineSink _sink;
  final _buf = Uint8List(kMaxLogLineBytes + _stampRoom);
  int _len = 0;

  /// Byte baris ini yang tidak muat di [_buf].
  int _over = 0;

  void add(List<int> data) {
    final chunk = data is Uint8List ? data : Uint8List.fromList(data);
    var i = 0;
    while (i < chunk.length) {
      final nl = chunk.indexOf(10, i);
      final end = nl < 0 ? chunk.length : nl;
      if (nl >= 0 && _len == 0 && end - i <= _buf.length) {
        _emit(chunk, i, end, 0);
      } else {
        final room = _buf.length - _len;
        final take = end - i < room ? end - i : room;
        _buf.setRange(_len, _len + take, chunk, i);
        _len += take;
        _over += end - i - take;
        if (nl >= 0) _flush();
      }
      i = end + 1;
    }
  }

  /// Kirim baris terakhir yang tidak diakhiri baris baru.
  void finish() {
    if (_len > 0) _flush();
  }

  /// Buang baris yang belum selesai (akan diminta ulang).
  void reset() => _len = _over = 0;

  void _flush() {
    final (len, over) = (_len, _over);
    reset();
    _emit(_buf, 0, len, over);
  }

  void _emit(Uint8List b, int start, int end, int over) {
    final stamp = _parseStamp(b, start, end);
    final from = stamp == null ? start : stamp.$2;
    final total = end - from + over;
    var to = end;
    if (total > kMaxLogLineBytes) {
      to = from + kMaxLogLineBytes;
      if (to > end) to = end;
      // Jangan memotong di tengah karakter UTF-8.
      for (var back = 0; back < 3 && to > from; back++) {
        final next = to < end ? b[to] : 0x80;
        if (next & 0xC0 != 0x80) break;
        to--;
      }
    }
    var dirty = false;
    var ascii = true;
    for (var i = from; i < to; i++) {
      final c = b[i];
      if (c >= 0x80) {
        ascii = false;
      } else if ((c < 0x20 && c != 9) || c == 0x7f) {
        dirty = true;
      }
    }
    var text = ascii
        ? String.fromCharCodes(b, from, to)
        : _utf8.convert(b, from, to);
    if (dirty || !ascii) text = sanitizeLogText(text);
    var wide = false;
    if (total > kMaxLogLineBytes) {
      text = '$text … [baris dipotong, aslinya ${(total / 1024).ceil()} KB]';
      wide = true;
    } else if (!ascii) {
      wide = text.codeUnits.any((c) => c > 0xff);
    }
    _sink(stamp?.$1, text, wide);
  }

  static const _utf8 = Utf8Decoder(allowMalformed: true);
}

/// Buang escape ANSI, karakter kontrol (tab dipertahankan), dan pengatur arah
/// teks. `\r` di tengah baris (bilah progres) dan pemisah baris Unicode
/// menjadi spasi, supaya tidak ada isi yang tertimpa atau pindah baris.
///
/// Satu kali jalan dari kiri ke kanan: tiap karakter dilihat paling banyak
/// beberapa kali, apa pun isinya. (RegExp mengulang pencarian penutup untuk
/// setiap pembuka yang tidak pernah ditutup, jadi waktunya kuadratik.)
String sanitizeLogText(String text) {
  var end = text.length;
  while (end > 0 && text.codeUnitAt(end - 1) == 13) {
    end--;
  }

  int at(int i) => i < end ? text.codeUnitAt(i) : -1;

  /// Sesudah semua karakter dari [i] yang di antara [lo] dan [hi].
  int skip(int i, int lo, int hi) {
    var k = i;
    while (k < end && at(k) >= lo && at(k) <= hi) {
      k++;
    }
    return k;
  }

  // Letak penghenti berikutnya, disimpan karena pembuka yang beruntun
  // menanyakan tempat yang sama: pencariannya hanya bergerak maju.
  var osc = -1; // BEL, ESC, atau ST
  var dcs = -1; // ESC atau ST

  /// Akhir string kontrol yang isinya mulai di [i], atau -1 bila tidak
  /// diakhiri dengan benar.
  int closed(int i, {required bool bel}) {
    var k = bel ? osc : dcs;
    if (k < i) {
      k = i;
      while (k < end) {
        final c = at(k);
        if (c == 0x1b || c == 0x9c || (bel && c == 7)) break;
        k++;
      }
      if (bel) {
        osc = k;
      } else {
        dcs = k;
      }
    }
    if (k >= end) return -1;
    if (at(k) != 0x1b) return k + 1;
    return at(k + 1) == 0x5c ? k + 2 : -1;
  }

  /// Akhir CSI yang parameternya mulai di [i], atau -1.
  int csi(int i) {
    final k = skip(skip(i, 0x30, 0x3f), 0x20, 0x2f);
    final c = at(k);
    return c >= 0x40 && c <= 0x7e ? k + 1 : -1;
  }

  /// Akhir escape yang mulai di [i], atau -1 bila bukan escape yang utuh.
  int escape(int i) {
    switch (at(i)) {
      case 0x9b:
        return csi(i + 1);
      case 0x9d:
        return closed(i + 1, bel: true);
      case 0x1b:
        final e = switch (at(i + 1)) {
          0x5b => csi(i + 2),
          0x5d => closed(i + 2, bel: true),
          0x50 || 0x58 || 0x5e || 0x5f => closed(i + 2, bel: false),
          _ => -1,
        };
        if (e >= 0) return e;
        final k = skip(i + 1, 0x20, 0x2f);
        final c = at(k);
        return c >= 0x30 && c <= 0x7e ? k + 1 : -1;
    }
    return -1;
  }

  StringBuffer? out;
  var kept = 0;
  var i = 0;
  while (i < end) {
    final c = text.codeUnitAt(i);
    if (c == 9 || (c >= 0x20 && c < 0x7f)) {
      i++;
      continue;
    }
    final space = c == 13 || c == 0x2028 || c == 0x2029;
    final drop =
        c < 0x20 ||
        c <= 0x9f ||
        c == 0x061c ||
        c == 0x200e ||
        c == 0x200f ||
        (c >= 0x202a && c <= 0x202e) ||
        (c >= 0x2066 && c <= 0x2069);
    if (!space && !drop) {
      i++;
      continue;
    }
    out ??= StringBuffer();
    out.write(text.substring(kept, i));
    if (space) out.write(' ');
    final after = escape(i);
    i = kept = after < 0 ? i + 1 : after;
  }
  if (out == null) return end == text.length ? text : text.substring(0, end);
  out.write(text.substring(kept, end));
  return out.toString();
}

/// (nanodetik sejak epoch, awal teks) dari stempel RFC3339 di [b], atau null.
(int, int)? _parseStamp(Uint8List b, int start, int end) {
  if (end - start < 20) return null;
  var bad = false;
  int num(int at, int n) {
    var v = 0;
    for (var i = at; i < at + n; i++) {
      final d = b[start + i] - 48;
      if (d < 0 || d > 9) {
        bad = true;
        return 0;
      }
      v = v * 10 + d;
    }
    return v;
  }

  bool at(int i, int c) => b[start + i] == c;
  if (!at(4, 45) || !at(7, 45) || !at(10, 84) || !at(13, 58) || !at(16, 58)) {
    return null;
  }
  final year = num(0, 4);
  final month = num(5, 2);
  final day = num(8, 2);
  final secs = num(11, 2) * 3600 + num(14, 2) * 60 + num(17, 2);
  if (bad || month < 1 || month > 12) return null;
  var i = start + 19;
  var frac = 0;
  if (b[i] == 46) {
    i++;
    var digits = 0;
    for (; i < end; i++) {
      final d = b[i] - 48;
      if (d < 0 || d > 9) break;
      if (digits < 9) {
        frac = frac * 10 + d;
        digits++;
      }
    }
    for (; digits < 9; digits++) {
      frac *= 10;
    }
  }
  if (i >= end) return null;
  var offset = 0;
  if (b[i] == 90) {
    i++;
  } else if (b[i] == 43 || b[i] == 45) {
    if (i + 6 > end || b[i + 3] != 58) return null;
    final rel = i - start;
    offset = num(rel + 1, 2) * 3600 + num(rel + 4, 2) * 60;
    if (bad) return null;
    if (b[i] == 45) offset = -offset;
    i += 6;
  } else {
    return null;
  }
  if (i < end && b[i] != 32) return null;
  // Hari sejak epoch (kalender Gregorian), tanpa membuat DateTime per baris.
  final y = month <= 2 ? year - 1 : year;
  final era = y ~/ 400;
  final yoe = y - era * 400;
  final doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) ~/ 5 + day - 1;
  final days =
      era * 146097 + yoe * 365 + yoe ~/ 4 - yoe ~/ 100 + doy - 719468;
  return (
    (days * 86400 + secs - offset) * 1000000000 + frac,
    i < end ? i + 1 : i,
  );
}

/// Letak baca satu sumber: baris terakhir yang diterima ("jangkar").
///
/// `sinceTime` hanya sampai detik, jadi setelah putus log diminta dari
/// beberapa saat sebelum jangkar. Server mengirim baris dalam urutan berkas
/// yang sama, sehingga semua SEBELUM jangkar sudah diterima (atau lebih tua
/// dari ekor awal) dan dibuang; sesudahnya baru. Jangkar dikenali dari waktu
/// nanodetik + teks + hitungan kemunculannya, karena beberapa baris bisa
/// berwaktu dan berisi sama persis.
///
/// Baris yang lebih baru dari apa pun yang pernah diterima, padahal
/// jangkarnya belum lewat, berarti jangkar sudah tidak ada di server (log
/// dirotasi): [marker] dibiarkan terisi untuk ditampilkan pemanggil.
class LogCursor {
  int? _ns;
  String _text = '';
  int _count = 0;
  int _max = 0;

  /// Kemunculan tiap teks (lewat hash) pada waktu [_ns]; null selama baru ada
  /// satu baris pada waktu itu.
  Map<int, int>? _same;
  static const _maxSame = 4096;

  String? _untimed;
  bool _reopened = false;
  int _seen = 0;

  /// Jangkar belum lewat pada stream yang sekarang.
  bool get catching => _catching;
  bool _catching = false;

  /// Penanda yang harus mendahului baris berikutnya, bila masih terisi.
  String? marker;

  bool get isEmpty => _ns == null;

  /// Waktu jangkar.
  int? get anchor => _ns;

  /// `sinceTime` untuk meminta ulang: awal detik sebelum jangkar. Satu detik
  /// cadangan menampung baris stdout/stderr yang waktunya sedikit mundur.
  DateTime? get since {
    final ns = _ns;
    return ns == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(
            (ns ~/ 1000000000 - 1) * 1000,
            isUtc: true,
          );
  }

  /// Stream baru yang mengulang dari [since]; [gap] dipakai bila jangkar
  /// ternyata hilang.
  void reopen(String? gap) {
    _reopened = true;
    _seen = 0;
    _catching = !isEmpty;
    marker = _catching ? gap : null;
  }

  /// Instans container baru: semua barisnya baru.
  void clear() {
    _ns = null;
    _same = null;
    _untimed = null;
    _reopened = _catching = false;
    marker = null;
  }

  /// true bila baris ini belum pernah diterima.
  bool accept(int? ns, String text) {
    if (ns == null) {
      if (_reopened && text == _untimed) return false;
      _untimed = text;
      return true;
    }
    if (_catching) {
      if (ns == _ns && text == _text) {
        if (++_seen >= _count) {
          _catching = false;
          marker = null;
        }
        return false;
      }
      if (ns <= _max) return false;
      _catching = false;
    }
    if (ns == _ns) {
      final same = _same ??= {_text.hashCode: 1};
      final h = text.hashCode;
      _count = (same[h] ?? 0) + 1;
      if (_count > 1 || same.length < _maxSame) same[h] = _count;
    } else {
      _same = null;
      _count = 1;
      if (_ns == null || ns > _max) _max = ns;
      _ns = ns;
    }
    _text = text;
    return true;
  }
}
