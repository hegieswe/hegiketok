// Pengaman antara keluaran yang tidak dipercaya dan paket xterm 4.0.0.
//
// xterm mengulang urutan escape yang belum lengkap dari awal di setiap
// `write` dan menyimpannya tanpa batas, menjalankan pengulangan sebanyak
// angka di dalamnya, dan menuruti permintaan mengubah ukuran. Keluaran
// semacam itu bisa membekukan app atau menghabiskan memorinya.
//
// Urutan yang wajar lewat byte demi byte. Pemakaian:
//   for tiap teks: antrekan `filter.add(teks)`;
//   gambar per potong [terminalPieceEnd] lewat [writeTerminalPiece].
import 'dart:math';

import 'package:xterm/xterm.dart';

/// Angka terbesar untuk parameter yang melebihi [_maxParam] di xterm berarti
/// sama saja: tidak ada layar sebesar itu.
const _maxParam = 9999;

/// `CSI n b` mengulang satu karakter n kali. Program memakainya untuk mengisi
/// paling banyak satu baris.
const _maxRepeat = 512;

/// CSI terpanjang. xterm tidak mengenal yang lebih panjang dari belasan.
const _maxCsi = 256;

/// OSC terpanjang yang diteruskan; cukup untuk OSC 52 (salin ke papan klip).
const _maxString = 128 * 1024;

/// Sesudah sekian karakter tanpa penutup, sisanya dianggap teks biasa.
const _maxSwallowed = 1024 * 1024;

/// Teks terbanyak yang ditampilkan dari OSC yang ternyata tidak ditutup.
const _maxReleased = 4096;

enum _State { text, escape, charset, csi, string, stringEscape }

/// Menyaring satu aliran keluaran. Yang dikembalikan selalu berisi urutan
/// yang lengkap; sisanya ditahan sampai potongan berikutnya datang.
class TerminalOutputFilter {
  var _state = _State.text;

  /// Urutan yang ditahan, termasuk pembukanya.
  final _held = StringBuffer();

  /// Panjang urutan ini, termasuk yang tidak lagi disimpan di [_held].
  int _length = 0;

  /// Bertambah tiap urutan escape baru: membedakan satu OSC yang lama tidak
  /// ditutup dari beberapa OSC yang datang berturut-turut.
  int get sequence => _sequence;
  int _sequence = 0;

  /// Ada OSC yang belum ditutup. Bila keluaran berhenti dalam keadaan ini,
  /// yang tertahan mungkin teks biasa (mis. prompt): panggil [release].
  bool get holdsText =>
      _state == _State.string || _state == _State.stringEscape;

  /// Teks yang aman untuk terminal dari potongan keluaran berikutnya.
  String add(String text) {
    if (_state == _State.text && !text.contains('\x1b')) return text;
    final out = StringBuffer();
    var i = 0;
    // Awal teks yang lewat apa adanya tetapi belum disalin ke [out].
    var from = 0;
    while (i < text.length) {
      if (_state == _State.text) {
        final esc = text.indexOf('\x1b', i);
        if (esc < 0) break;
        final end = _csiEnd(text, esc);
        if (end > 0) {
          _sequence++;
          final csi = text.substring(esc, end);
          final safe = _smallParams(csi) ? csi : _safeCsi(csi);
          if (!identical(safe, csi)) {
            out
              ..write(text.substring(from, esc))
              ..write(safe);
            from = end;
          }
          i = end;
          continue;
        }
        out.write(text.substring(from, esc));
        i = esc + 1;
        _begin();
        continue;
      }
      final c = text.codeUnitAt(i);
      // true: [c] sudah diolah; false: ulangi dengan keadaan yang baru.
      final taken = switch (_state) {
        _State.text => false,
        _State.escape => _onEscape(c, out),
        _State.charset => _onCharset(c, out),
        _State.csi => _onCsi(c, out),
        _State.string => _onString(c, out),
        _State.stringEscape => _onStringEscape(c, out),
      };
      if (taken) i++;
      if (_state == _State.text) from = i;
    }
    if (_state != _State.text) return out.toString();
    if (from == 0 && out.isEmpty) return text;
    out.write(text.substring(from));
    return out.toString();
  }

  /// Jalur cepat untuk CSI yang lengkap di dalam [text] mulai dari [esc] dan
  /// hanya berisi parameter dan perantara biasa: akhirnya, atau -1 bila harus
  /// lewat jalur byte demi byte. Hasilnya sama dengan jalur itu.
  static int _csiEnd(String text, int esc) {
    if (esc + 1 >= text.length || text.codeUnitAt(esc + 1) != 0x5b) return -1;
    final last = min(text.length, esc + _maxCsi);
    for (var j = esc + 2; j < last; j++) {
      final c = text.codeUnitAt(j);
      if (c >= 0x40 && c <= 0x7e) return j + 1;
      if (c < 0x20 || c > 0x3f) return -1;
    }
    return -1;
  }

  /// Berhenti menunggu penutup OSC: teks yang tertahan, tanpa karakter
  /// kontrol. Kosong bila tidak ada.
  String release() {
    if (!holdsText) return '';
    final text = _visible();
    // ESC terakhir bisa jadi awal urutan baru.
    _state == _State.stringEscape ? _begin() : _state = _State.text;
    return text;
  }

  void _begin() {
    _held
      ..clear()
      ..writeCharCode(0x1b);
    _length = 1;
    _sequence++;
    _state = _State.escape;
  }

  void _hold(int c) {
    _length++;
    if (_length <= _maxString) {
      _held.writeCharCode(c);
    } else if (_length == _maxString + 1) {
      _held.clear();
    }
  }

  void _emit(StringBuffer out) {
    if (_length <= _maxString) out.write(_held);
    _state = _State.text;
  }

  /// Karakter yang membatalkan urutan apa pun. CAN dan SUB ikut dibuang;
  /// yang lain tetap diolah seperti biasa.
  static bool _cancels(int c) =>
      c == 0x1b || c == 0x18 || c == 0x1a || c == 0x0a || c == 0x0d;

  bool _cancel(int c) {
    _state = _State.text;
    return c == 0x18 || c == 0x1a;
  }

  bool _onEscape(int c, StringBuffer out) {
    if (_cancels(c)) return _cancel(c);
    _hold(c);
    switch (c) {
      case 0x5b: // [
        _state = _State.csi;
      case 0x5d: // ]
        _state = _State.string;
      case 0x28 || 0x29: // ( dan ): satu karakter lagi
        _state = _State.charset;
      default:
        _emit(out);
    }
    return true;
  }

  bool _onCharset(int c, StringBuffer out) {
    if (_cancels(c)) return _cancel(c);
    _hold(c);
    _emit(out);
    return true;
  }

  bool _onCsi(int c, StringBuffer out) {
    // Di luar ASCII jelas bukan bagian dari CSI.
    if (_cancels(c) || c >= 0x80) return _cancel(c);
    _hold(c);
    if (c >= 0x40 && c <= 0x7e) {
      if (_length <= _maxCsi) out.write(_safeCsi(_held.toString()));
      _state = _State.text;
    } else if (_length > _maxReleased) {
      _state = _State.text;
    }
    return true;
  }

  bool _onString(int c, StringBuffer out) {
    if (c == 0x1b) {
      _state = _State.stringEscape;
      return true;
    }
    if (c == 0x0a || c == 0x0d) out.write(_visible());
    if (_cancels(c)) return _cancel(c);
    _hold(c);
    if (c == 0x07) {
      _emit(out);
    } else if (_length > _maxSwallowed) {
      _state = _State.text;
    }
    return true;
  }

  bool _onStringEscape(int c, StringBuffer out) {
    if (c == 0x5c) {
      _hold(0x1b);
      _hold(c);
      _emit(out);
      return true;
    }
    // OSC-nya disela urutan lain, yang dimulai oleh ESC tadi.
    out.write(_visible());
    _begin();
    return false;
  }

  String _visible() {
    if (_length > _maxString) return '';
    // Tanpa `ESC ]`.
    var text = _held.toString().substring(2);
    if (text.length > _maxReleased) {
      var from = text.length - _maxReleased;
      if (text.codeUnitAt(from) & 0xfc00 == 0xdc00) from++;
      text = text.substring(from);
    }
    return text.replaceAll(RegExp('[\x00-\x08\x0b-\x1f\x7f-\x9f]'), '');
  }
}

/// Di atas ini hitungan 64-bit xterm bisa berputar menjadi angka lain.
const _overflow = 100000000000000000;

/// Urutan CSI [csi] yang lengkap, atau gantinya bila parameternya berbahaya.
/// Kosong bila harus dibuang.
String _safeCsi(String csi) {
  final last = csi.codeUnitAt(csi.length - 1);
  final (prefix, params) = _parseLikeXterm(csi);
  var safe = [for (final p in params) p >= _overflow ? _maxParam : p];
  switch (last) {
    case 0x74: // t
      // 8: ubah ukuran. Hanya tampilan yang menentukan ukuran terminal.
      if (params.isNotEmpty && params.first == 8) return '';
    case 0x62: // b
      safe = [for (final p in safe) min(p, _maxRepeat)];
    case 0x68 || 0x6c: // h dan l
      // Tiap 1049 dan 1047 mengosongkan layar cadangan.
      safe = safe.toSet().toList();
    case 0x6d: // m
      _capColors(safe);
    default:
      safe = [for (final p in safe) min(p, _maxParam)];
  }
  var same = safe.length == params.length;
  for (var i = 0; same && i < safe.length; i++) {
    same = safe[i] == params[i];
  }
  if (same) return csi;
  return '\x1b[${prefix == null ? '' : String.fromCharCode(prefix)}'
      '${safe.join(';')}${String.fromCharCode(last)}';
}

/// [csi] pasti dibiarkan [_safeCsi]: bukan `t`, `h`, atau `l`, dan tidak ada
/// parameter di atas 255, dihitung seperti [_parseLikeXterm].
bool _smallParams(String csi) {
  final last = csi.codeUnitAt(csi.length - 1);
  if (last == 0x74 || last == 0x68 || last == 0x6c) return false;
  var value = 0;
  for (var i = 2; i < csi.length - 1; i++) {
    final c = csi.codeUnitAt(i);
    if (c == 0x3b) {
      value = 0;
    } else if (c >= 0x30 && c <= 0x39) {
      value = value * 10 + c - 0x30;
      if (value > 255) return false;
    }
  }
  return true;
}

/// Parameter seperti yang dihitung `EscapeParser._consumeCsi`: hanya `;` yang
/// memisahkan angka; karakter lain dilewati dan digitnya tetap bersambung.
(int? prefix, List<int> params) _parseLikeXterm(String csi) {
  var i = 2;
  int? prefix;
  final first = csi.codeUnitAt(i);
  if (first >= 0x3a && first <= 0x3f) {
    prefix = first;
    i++;
  }
  final params = <int>[];
  var value = 0;
  var any = false;
  for (; i < csi.length - 1; i++) {
    final c = csi.codeUnitAt(i);
    if (c == 0x3b) {
      if (any) params.add(value);
      value = 0;
    } else if (c >= 0x30 && c <= 0x39) {
      any = true;
      value = min(value * 10 + c - 0x30, _overflow);
    }
  }
  if (any) params.add(value);
  return (prefix, params);
}

/// Batasi komponen warna di [params], dibaca seperti `_csiHandleSgr`: nomor
/// palet di atas 255 membuat setiap penggambaran layar melempar.
void _capColors(List<int> params) {
  for (var i = 0; i < params.length; i++) {
    if ((params[i] != 38 && params[i] != 48) || i + 1 >= params.length) {
      continue;
    }
    final count = switch (params[i + 1]) {
      2 => 3,
      5 => 1,
      _ => 0,
    };
    if (count == 0) continue;
    for (var k = i + 2; k < params.length && k < i + 2 + count; k++) {
      params[k] = min(params[k], 255);
    }
    i += count + 1;
  }
}

/// Akhir potongan berikutnya dari [text] (hasil [TerminalOutputFilter.add]),
/// mulai dari [start]. Pekerjaan xterm untuk satu potong terbatas: satu urutan
/// escape bisa menghapus seluruh layar, dan satu baris baru bisa menggeser
/// semua barisnya, jadi keduanya dihitung lebih berat dari huruf biasa.
int terminalPieceEnd(String text, int start) {
  const maxWork = 64;
  final end = min(start + 4096, text.length);
  var work = 0;
  for (var i = start; i < end; i++) {
    final c = text.codeUnitAt(i);
    if (c == 0x1b) {
      work += 8;
    } else if (c >= 0x0a && c <= 0x0c) {
      work++;
    } else {
      continue;
    }
    if (work > maxWork) return i;
  }
  // Jangan membelah pasangan surrogate.
  return end < text.length && text.codeUnitAt(end) & 0xfc00 == 0xdc00
      ? end + 1
      : end;
}

/// Seperti `terminal.write`, tetapi galat di dalam xterm tidak menahan sisa
/// [piece] di antreannya dan tidak sampai ke pemanggil.
void writeTerminalPiece(Terminal terminal, String piece) {
  var text = piece;
  // Setiap galat sudah memakan paling sedikit satu karakter.
  for (var left = piece.length + 1; left > 0; left--) {
    try {
      terminal.write(text);
      return;
    } catch (_) {
      // Kursor bisa tertinggal di luar layar (dipulihkan sesudah layar
      // mengecil), sehingga semua karakter berikutnya ikut gagal.
      final b = terminal.buffer;
      terminal
        ..setCursorX(b.cursorX)
        ..setCursorY(b.cursorY);
      text = '';
    }
  }
}
