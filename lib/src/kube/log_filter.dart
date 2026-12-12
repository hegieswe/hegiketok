// Saringan baris log: teks biasa, atau ekspresi reguler yang waktunya selalu
// sebanding dengan panjang baris.
//
// RegExp Dart mundur-coba (backtracking): `(a+)+$` pada satu baris 40 huruf
// sudah bisa berjalan bermenit-menit tanpa bisa dihentikan, dan membatasi
// panjang baris tidak menolong. Karena itu ekspresi pengguna dijalankan mesin
// kecil di sini (automata yang dibangun sambil jalan): setiap karakter dilihat
// sekali, dan ukuran ekspresinya dibatasi. Ekspresi seperti `a.{500}z` tetap
// bisa memakan puluhan mikrodetik per karakter, jadi pemeriksaan satu baris
// bisa dihentikan di tengah dan dilanjutkan ([LogFilter.resume]). Harganya: rujukan mundur (`\1`) dan
// lihat-sekitar (`(?=…)`) tidak ada — dilaporkan sebagai galat, bukan diam-diam
// salah. Hasilnya diuji sama dengan RegExp Dart untuk sisanya.
import 'dart:typed_data';

class _Bad implements Exception {
  _Bad(this.message);
  final String message;
}

class LogFilter {
  LogFilter(this.text, {this.regex = false}) {
    if (text.isEmpty) return;
    if (text.length > maxLength) {
      _error = 'Saringan terlalu panjang (paling banyak $maxLength karakter).';
      return;
    }
    if (!regex) {
      // Teks harfiah: tidak ada yang bisa diulang, jadi RegExp aman.
      _plain = RegExp(RegExp.escape(text), caseSensitive: false);
      return;
    }
    try {
      _machine = _Machine(_Parser(text).parse());
    } on _Bad catch (e) {
      _error = 'Ekspresi tidak bisa dipakai: ${e.message}.';
    }
  }

  static const maxLength = 500;

  final String text;
  final bool regex;
  RegExp? _plain;
  _Machine? _machine;

  /// Kenapa ekspresinya tidak bisa dipakai; [matches] lalu selalu true.
  String? get error => _error;
  String? _error;

  /// Baris yang pemeriksaannya belum selesai, dan sampai mana.
  String? _line;
  int _at = 0;

  bool matches(String line) => resume(line, () => false)!;

  /// Apakah [line] cocok; null bila [expired] menjadi true sebelum selesai.
  /// Panggilan berikutnya dengan baris yang sama melanjutkan dari situ, dan
  /// setiap panggilan selalu maju. [expired] ditanya paling jarang sesudah
  /// satu langkah mesin atau [_window] karakter.
  bool? resume(String line, bool Function() expired) {
    final plain = _plain;
    final machine = _machine;
    if (plain == null && machine == null) return true;
    if (!identical(line, _line)) {
      _line = line;
      _at = 0;
      machine?.begin();
    }
    final bool? hit;
    if (plain != null) {
      hit = _resumePlain(plain, line, expired);
    } else {
      final (result, next) = machine!.run(line, _at, expired);
      hit = result;
      _at = next;
    }
    if (hit != null) _line = null;
    return hit;
  }

  /// Mesin untuk [ranges]; teks harfiah dijadikan ekspresi juga.
  late final _Machine? _finder = _plain == null
      ? _machine
      : _Machine(
          _Cat([for (final u in text.codeUnits) _Chars([(u, u)])]),
        );

  /// Letak semua kecocokan yang tidak kosong di [line], seperti
  /// `RegExp.allMatches`. Null bila letaknya tidak bisa dipastikan:
  /// pekerjaannya melewati [maxSteps] langkah, kecocokannya lebih dari
  /// [maxRanges], atau ekspresinya mengulang sesuatu yang boleh kosong
  /// (aturan RegExp untuk itu tidak ditiru).
  List<(int, int)>? ranges(
    String line, {
    int maxSteps = 100000,
    int maxRanges = 1000,
  }) => error != null ? null : _finder?.ranges(line, maxSteps, maxRanges);

  static const _window = 1024;

  /// Teks harfiah dicari per jendela yang saling menutupi sepanjang teksnya.
  bool? _resumePlain(RegExp plain, String line, bool Function() expired) {
    while (true) {
      final end = _at + _window + text.length - 1;
      if (end >= line.length) {
        return plain.hasMatch(_at == 0 ? line : line.substring(_at));
      }
      if (plain.hasMatch(line.substring(_at, end))) return true;
      _at += _window;
      if (expired()) return null;
    }
  }
}

// --- Ekspresi ---------------------------------------------------------------

sealed class _Node {
  /// Bisa cocok tanpa memakan karakter.
  bool get nullable;
}

class _Empty extends _Node {
  @override
  bool get nullable => true;
}

class _Cat extends _Node {
  _Cat(this.parts);
  final List<_Node> parts;
  @override
  late final nullable = parts.every((p) => p.nullable);
}

class _Alt extends _Node {
  _Alt(this.options);
  final List<_Node> options;
  @override
  late final nullable = options.any((o) => o.nullable);
}

class _Repeat extends _Node {
  _Repeat(this.node, this.min, this.max, {this.lazy = false});
  final _Node node;
  final int min;

  /// null = tanpa batas.
  final int? max;

  /// Sesedikit mungkin; hanya berpengaruh pada letak kecocokan.
  final bool lazy;
  @override
  late final nullable = min == 0 || node.nullable;
}

enum _Edge { start, end, word, notWord }

class _Assert extends _Node {
  _Assert(this.edge);
  final _Edge edge;
  @override
  bool get nullable => true;
}

bool _isWord(int c) =>
    (c >= 48 && c <= 57) ||
    (c >= 65 && c <= 90) ||
    (c >= 97 && c <= 122) ||
    c == 95;

/// Himpunan karakter, tidak peka huruf besar/kecil.
class _Chars extends _Node {
  _Chars(this.ranges, {this.negated = false});
  final List<(int, int)> ranges;
  final bool negated;
  @override
  bool get nullable => false;

  late final _ascii = [for (var c = 0; c < 128; c++) _has(c)];
  bool has(int c) => c < 128 ? _ascii[c] : _has(c);

  bool _has(int c) {
    if (_in(c)) return !negated;
    final s = String.fromCharCode(c);
    for (final f in [s.toLowerCase(), s.toUpperCase()]) {
      if (f.length != 1) continue;
      final u = f.codeUnitAt(0);
      // Seperti RegExp: huruf non-ASCII tidak disamakan dengan ASCII.
      if (c >= 128 && u < 128) continue;
      if (_in(u)) return !negated;
    }
    return negated;
  }

  bool _in(int c) {
    for (final (a, b) in ranges) {
      if (c >= a && c <= b) return true;
    }
    return false;
  }
}

const _digits = [(48, 57)];
const _words = [(48, 57), (65, 90), (95, 95), (97, 122)];
const _spaces = [
  (9, 13), (32, 32), (160, 160), (0x1680, 0x1680), (0x2000, 0x200a), //
  (0x2028, 0x2029), (0x202f, 0x202f), (0x205f, 0x205f), (0x3000, 0x3000),
  (0xfeff, 0xfeff),
];

List<(int, int)> _complement(List<(int, int)> r) {
  final out = <(int, int)>[];
  var next = 0;
  for (final (a, b) in r) {
    if (a > next) out.add((next, a - 1));
    next = b + 1;
  }
  return out..add((next, 0xffff));
}

class _Parser {
  _Parser(this.s);
  final String s;
  int i = 0;

  bool get _more => i < s.length;

  _Node parse() {
    final n = _alt();
    if (_more) throw _Bad('kurung tutup tanpa pasangan');
    return n;
  }

  _Node _alt() {
    final options = [_cat()];
    while (_more && s[i] == '|') {
      i++;
      options.add(_cat());
    }
    return options.length == 1 ? options.single : _Alt(options);
  }

  _Node _cat() {
    final parts = <_Node>[];
    while (_more && s[i] != '|' && s[i] != ')') {
      parts.add(_quantified());
    }
    return switch (parts.length) {
      0 => _Empty(),
      1 => parts.single,
      _ => _Cat(parts),
    };
  }

  static final _braces = RegExp(r'\{(\d+)(,?)(\d*)\}');

  /// (min, max, panjang) pengulang di posisi ini.
  (int, int?, int)? _quantifier() {
    if (!_more) return null;
    switch (s[i]) {
      case '*':
        return (0, null, 1);
      case '+':
        return (1, null, 1);
      case '?':
        return (0, 1, 1);
      case '{':
        final m = _braces.matchAsPrefix(s, i);
        if (m == null || (m[2]!.isEmpty && m[3]!.isNotEmpty)) return null;
        final min = int.tryParse(m[1]!) ?? 1 << 30;
        final max = m[2]!.isEmpty
            ? min
            : m[3]!.isEmpty
            ? null
            : int.tryParse(m[3]!) ?? 1 << 30;
        if (max != null && max < min) throw _Bad('urutan {min,maks} terbalik');
        if (min > 1000 || (max ?? 0) > 1000) {
          throw _Bad('pengulangan lebih dari 1000');
        }
        return (min, max, m[0]!.length);
    }
    return null;
  }

  _Node _quantified() {
    if (_quantifier() != null) throw _Bad('pengulang tanpa sasaran');
    final n = _atom();
    final q = _quantifier();
    if (q == null) return n;
    if (n is _Assert) throw _Bad('pengulang pada penanda posisi');
    i += q.$3;
    final lazy = _more && s[i] == '?';
    if (lazy) i++;
    if (_quantifier() != null) throw _Bad('pengulang berurutan');
    return _Repeat(n, q.$1, q.$2, lazy: lazy);
  }

  _Node _atom() {
    final c = s[i++];
    switch (c) {
      case '(':
        if (_more && s[i] == '?') {
          final name = RegExp(r'\?<[A-Za-z_]\w*>').matchAsPrefix(s, i);
          if (name != null) {
            i = name.end;
          } else if (s.startsWith('?:', i)) {
            i += 2;
          } else {
            throw _Bad('"(?" hanya didukung sebagai (?:…)');
          }
        }
        final n = _alt();
        if (!_more) throw _Bad('kurung tidak ditutup');
        i++;
        // Pengulang di belakang kurung mengenai isinya, walau hanya penanda.
        return _Cat([n]);
      case '[':
        return _class();
      case '.':
        return _Chars(const [(10, 10), (13, 13), (0x2028, 0x2029)],
            negated: true);
      case '^':
        return _Assert(_Edge.start);
      case r'$':
        return _Assert(_Edge.end);
      case r'\':
        if (_more && s[i] == 'b') {
          i++;
          return _Assert(_Edge.word);
        }
        if (_more && s[i] == 'B') {
          i++;
          return _Assert(_Edge.notWord);
        }
        return _Chars(_escape().$1);
    }
    final u = c.codeUnitAt(0);
    return _Chars([(u, u)]);
  }

  /// Sesudah `\`: (rentangnya, karakternya bila tunggal).
  (List<(int, int)>, int?) _escape() {
    if (!_more) throw _Bad(r'"\" di akhir');
    final c = s[i++];
    (List<(int, int)>, int?) one(int u) => ([(u, u)], u);
    switch (c) {
      case 'd':
        return (_digits, null);
      case 'D':
        return (_complement(_digits), null);
      case 'w':
        return (_words, null);
      case 'W':
        return (_complement(_words), null);
      case 's':
        return (_spaces, null);
      case 'S':
        return (_complement(_spaces), null);
      case 't':
        return one(9);
      case 'n':
        return one(10);
      case 'v':
        return one(11);
      case 'f':
        return one(12);
      case 'r':
        return one(13);
      case 'x' || 'u':
        final n = c == 'x' ? 2 : 4;
        final v = i + n <= s.length
            ? int.tryParse(s.substring(i, i + n), radix: 16)
            : null;
        if (v == null) throw _Bad('kode \\$c tidak lengkap');
        i += n;
        return one(v);
    }
    final u = c.codeUnitAt(0);
    if (u >= 48 && u <= 57) throw _Bad('rujukan mundur (\\$c) tidak didukung');
    if (_isWord(u) && u != 95) throw _Bad('"\\$c" tidak dikenal');
    return one(u);
  }

  _Node _class() {
    final negated = _more && s[i] == '^';
    if (negated) i++;
    final ranges = <(int, int)>[];
    (List<(int, int)>, int?) item() {
      final c = s[i++];
      if (c != r'\') return ([(c.codeUnitAt(0), c.codeUnitAt(0))], c.codeUnitAt(0));
      if (_more && s[i] == 'b') {
        i++;
        return (const [(8, 8)], 8);
      }
      if (_more && s[i] == '-') {
        i++;
        return (const [(45, 45)], 45);
      }
      return _escape();
    }

    while (true) {
      if (!_more) throw _Bad('"[" tidak ditutup');
      if (s[i] == ']') break;
      final (a, lo) = item();
      if (i + 1 < s.length && s[i] == '-' && s[i + 1] != ']') {
        i++;
        final (b, hi) = item();
        if (lo != null && hi != null) {
          if (hi < lo) throw _Bad('rentang di "[…]" terbalik');
          ranges.add((lo, hi));
        } else {
          ranges
            ..addAll(a)
            ..addAll(b)
            ..add((45, 45));
        }
      } else {
        ranges.addAll(a);
      }
    }
    i++;
    return _Chars(ranges, negated: negated);
  }
}

// --- Mesin ------------------------------------------------------------------

/// Keadaan: posisi yang mungkin di program sebelum karakter berikutnya.
class _State {
  _State(this.at, {required this.start, required this.word});
  final List<int> at;

  /// Di awal baris / karakter sebelumnya karakter kata.
  final bool start;
  final bool word;

  /// Keadaan sesudah tiap karakter ASCII; indeks 128 = akhir baris.
  final ascii = List<_State?>.filled(129, null);
  final other = <int, _State>{};
}

class _Machine {
  _Machine(_Node n) {
    _emit(n);
    _ops.add(null);
    _x.add(_match);
    _y.add(-1);
    _mark = Uint32List(_ops.length);
    _first = _intern(const [], start: true, word: false);
  }

  static const _maxSize = 600;
  static const _maxStates = 500;
  static const _match = -2;

  /// Per instruksi: [_Chars], [_Edge], atau null (cabang ke _x/_y; -1 = tidak
  /// ada; [_match] = cocok). Karakter dan penanda lanjut ke instruksi
  /// berikutnya.
  final _ops = <Object?>[];
  final _x = <int>[];
  final _y = <int>[];
  int _steps = 0;

  late final Uint32List _mark;
  int _stamp = 0;
  final _states = <String, _State>{};
  late _State _first;
  static final _accept = _State(const [], start: false, word: false);

  int _op(Object? op, [int x = -1, int y = -1]) {
    if (_ops.length >= _maxSize) throw _Bad('terlalu besar');
    _ops.add(op);
    _x.add(x);
    _y.add(y);
    return _ops.length - 1;
  }

  void _emit(_Node n) {
    // Pengulangan atas isi kosong tidak menambah instruksi, jadi dihitung.
    if (++_steps > 20000) throw _Bad('terlalu besar');
    switch (n) {
      case _Empty():
        break;
      case _Chars():
        _op(n);
      case _Assert():
        _op(n.edge);
      case _Cat():
        n.parts.forEach(_emit);
      case _Alt():
        final ends = <int>[];
        for (var i = 0; i < n.options.length; i++) {
          if (i == n.options.length - 1) {
            _emit(n.options[i]);
          } else {
            final split = _op(null);
            _x[split] = split + 1;
            _emit(n.options[i]);
            ends.add(_op(null));
            _y[split] = _ops.length;
          }
        }
        for (final e in ends) {
          _x[e] = _ops.length;
        }
      case _Repeat():
        if (n.max != n.min && n.node.nullable) _exact = false;
        // Cabang yang dicoba lebih dulu ada di _x.
        void branch(int split, int skip) {
          if (n.lazy) {
            _y[split] = _x[split];
            _x[split] = skip;
          } else {
            _y[split] = skip;
          }
        }

        for (var i = 0; i < n.min; i++) {
          _emit(n.node);
        }
        if (n.max == null) {
          final split = _op(null);
          _x[split] = split + 1;
          _emit(n.node);
          _op(null, split);
          branch(split, _ops.length);
        } else {
          final splits = <int>[];
          for (var i = n.min; i < n.max!; i++) {
            final split = _op(null);
            _x[split] = split + 1;
            splits.add(split);
            _emit(n.node);
          }
          for (final s in splits) {
            branch(s, _ops.length);
          }
        }
    }
  }

  _State _intern(List<int> at, {required bool start, required bool word}) {
    final key = '$start$word${String.fromCharCodes(at)}';
    final known = _states[key];
    if (known != null) return known;
    if (_states.length >= _maxStates) {
      // Ekspresi yang keadaannya meledak: mulai lagi dengan memori kosong.
      _states.clear();
      _first = _intern(const [], start: true, word: false);
    }
    return _states[key] = _State(at, start: start, word: word);
  }

  // --- Letak kecocokan ---

  /// Urutan cabang di program sama dengan urutan coba RegExp.
  bool _exact = true;

  /// Semua jalur dijalankan bersamaan, terurut menurut yang lebih diutamakan
  /// RegExp; tiap langkah paling banyak satu jalur per instruksi. Satu
  /// kecocokan bisa harus melihat sampai akhir baris, jadi jumlah langkah
  /// seluruhnya dibatasi.
  List<(int, int)>? ranges(String line, int maxSteps, int maxRanges) {
    if (!_exact) return null;
    final out = <(int, int)>[];
    var steps = 0;
    var now = <(int pc, int start)>[], next = <(int, int)>[];

    /// Ikuti cabang dan penanda posisi dari [pc] tepat sebelum karakter [at].
    void follow(List<(int, int)> into, int pc, int start, int at) {
      _stack
        ..clear()
        ..add(pc);
      while (_stack.isNotEmpty) {
        final pc = _stack.removeLast();
        if (pc < 0 || _mark[pc] == _stamp) continue;
        _mark[pc] = _stamp;
        steps++;
        final op = _ops[pc];
        if (op is _Chars || _x[pc] == _match) {
          into.add((pc, start));
        } else if (op is _Edge) {
          final before = at > 0 && _isWord(line.codeUnitAt(at - 1));
          final after = at < line.length && _isWord(line.codeUnitAt(at));
          final ok = switch (op) {
            _Edge.start => at == 0,
            _Edge.end => at == line.length,
            _Edge.word => before != after,
            _Edge.notWord => before == after,
          };
          if (ok) _stack.add(pc + 1);
        } else {
          _stack
            ..add(_y[pc])
            ..add(_x[pc]);
        }
      }
    }

    var from = 0;
    while (from <= line.length) {
      var start = -1, end = -1;
      now.clear();
      _stamp++;
      for (var i = from; ; i++) {
        // Yang mulai lebih kiri selalu diutamakan.
        if (start < 0) follow(now, 0, i, i);
        _stamp++;
        next.clear();
        for (final (pc, at) in now) {
          if (_x[pc] == _match) {
            (start, end) = (at, i);
            break; // jalur sesudahnya kalah utama
          }
          if (i < line.length &&
              (_ops[pc]! as _Chars).has(line.codeUnitAt(i))) {
            follow(next, pc + 1, at, i + 1);
          }
        }
        if (++steps > maxSteps) return null;
        (now, next) = (next, now);
        if (i >= line.length || (start >= 0 && now.isEmpty)) break;
      }
      if (start < 0) break;
      if (end > start) {
        if (out.length >= maxRanges) return null;
        out.add((start, end));
        from = end;
      } else {
        from = end + 1;
      }
    }
    return out;
  }

  /// Keadaan baris yang sedang diperiksa.
  late _State _now;
  void begin() => _now = _first;

  /// Lanjutkan [line] dari karakter [from]: (hasilnya atau null bila
  /// [expired], karakter berikutnya). Keadaan yang sudah dikenal hanya
  /// beberapa nanodetik per karakter, jadi waktu ditanya sesudah langkah
  /// yang harus dihitung, atau tiap 1024 karakter.
  (bool?, int) run(String line, int from, bool Function() expired) {
    var s = _now;
    for (var i = from; i < line.length; i++) {
      final c = line.codeUnitAt(i);
      final known = c < 128 ? s.ascii[c] : s.other[c];
      if (known == null) {
        final next = _step(s, c);
        if (c < 128) {
          s.ascii[c] = next;
        } else {
          // Isi log menentukan karakternya, jadi simpanannya dibatasi.
          if (s.other.length >= 512) s.other.clear();
          s.other[c] = next;
        }
        s = next;
      } else {
        s = known;
      }
      if (identical(s, _accept)) return (true, i);
      if ((known == null || i & 1023 == 1023) && expired()) {
        _now = s;
        return (null, i + 1);
      }
    }
    return (identical(s.ascii[128] ??= _step(s, -1), _accept), line.length);
  }

  final _stack = <int>[];

  /// Keadaan sesudah [c] (-1 = akhir baris). Pencarian bisa mulai di mana
  /// saja, jadi instruksi 0 selalu ikut.
  _State _step(_State s, int c) {
    final nextWord = c >= 0 && _isWord(c);
    final next = <int>[];
    _stamp++;
    _stack
      ..clear()
      ..add(0)
      ..addAll(s.at);
    while (_stack.isNotEmpty) {
      final pc = _stack.removeLast();
      if (pc < 0 || _mark[pc] == _stamp) continue;
      _mark[pc] = _stamp;
      final op = _ops[pc];
      if (op is _Chars) {
        if (c >= 0 && op.has(c)) next.add(pc + 1);
      } else if (op is _Edge) {
        final ok = switch (op) {
          _Edge.start => s.start,
          _Edge.end => c < 0,
          _Edge.word => s.word != nextWord,
          _Edge.notWord => s.word == nextWord,
        };
        if (ok) _stack.add(pc + 1);
      } else if (_x[pc] == _match) {
        return _accept;
      } else {
        _stack
          ..add(_y[pc])
          ..add(_x[pc]);
      }
    }
    return _intern(next..sort(), start: false, word: nextWord);
  }
}
