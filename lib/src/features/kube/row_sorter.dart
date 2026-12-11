// Pengurutan baris tabel yang murah untuk daftar besar (puluhan ribu objek)
// yang berubah terus oleh watch. Dart murni, tanpa Flutter.
import '../../kube/resource_columns.dart';

bool _isDigit(int c) => c >= 48 && c <= 57;

/// Bandingkan secara "alami": deret angka dibandingkan sebagai bilangan
/// (`pod-2` < `pod-10`, `3` < `14`), sisanya tanpa peduli huruf besar.
int naturalCompare(String a, String b) =>
    _naturalCompareLower(a.toLowerCase(), b.toLowerCase());

/// [naturalCompare] untuk teks yang SUDAH huruf kecil; tanpa alokasi.
int _naturalCompareLower(String a, String b) {
  final la = a.length, lb = b.length;
  var i = 0, j = 0;
  while (i < la && j < lb) {
    final ca = a.codeUnitAt(i), cb = b.codeUnitAt(j);
    if (_isDigit(ca) && _isDigit(cb)) {
      // Nol di depan tidak bernilai; lalu deret lebih panjang = lebih besar;
      // sama panjang → digit pertama yang berbeda menentukan.
      while (i < la && a.codeUnitAt(i) == 48) {
        i++;
      }
      while (j < lb && b.codeUnitAt(j) == 48) {
        j++;
      }
      var diff = 0;
      while (true) {
        final da = i < la && _isDigit(a.codeUnitAt(i));
        final db = j < lb && _isDigit(b.codeUnitAt(j));
        if (!da || !db) {
          if (da) return 1;
          if (db) return -1;
          break;
        }
        if (diff == 0) diff = a.codeUnitAt(i) - b.codeUnitAt(j);
        i++;
        j++;
      }
      if (diff != 0) return diff;
      continue;
    }
    if (ca != cb) return ca - cb;
    i++;
    j++;
  }
  return (la - i) - (lb - j);
}

/// Kunci urut satu objek + posisinya pada pemanggilan terakhir.
class _Row {
  _Row(this.object, this.text, this.number);

  final Map<String, dynamic> object;

  /// Teks sel, huruf kecil (kosong untuk kolom waktu).
  final String text;

  /// Nilai bila sel hanya angka, atau waktu; null = bandingkan [text].
  final int? number;

  int order = 0;
  int generation = 0;
}

/// Mengurutkan baris menurut satu kolom dan mengingat hasilnya: kunci
/// dihitung sekali per instans objek (store mengganti instans saat objek
/// berubah), dan panggilan berikutnya hanya mengurutkan baris baru/berubah
/// lalu menyisipkannya ke hasil sebelumnya.
class RowSorter {
  RowSorter(this.column, {required this.ascending});

  final ResourceColumn column;
  final bool ascending;

  final _keys = Expando<_Row>();
  List<_Row> _sorted = const [];
  int _generation = 0;

  static const _noTime = 1 << 62;

  _Row _key(Map<String, dynamic> o) {
    final time = column.time;
    if (time != null) {
      // Umur naik = termuda dulu; tanpa waktu di akhir. Waktu asli dipakai
      // (bukan teks "3h") supaya kunci tidak basi seiring jam berjalan.
      final t = time(o);
      return _Row(o, '', t == null ? _noTime : -t.microsecondsSinceEpoch);
    }
    final text = column.cell(o).toLowerCase();
    return _Row(o, text, _asInt(text));
  }

  static int? _asInt(String s) {
    if (s.isEmpty || s.length > 18) return null;
    var n = 0;
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (!_isDigit(c)) return null;
      n = n * 10 + (c - 48);
    }
    return n;
  }

  int _compare(_Row a, _Row b) {
    final x = a.number, y = b.number;
    final c = x != null && y != null
        ? x.compareTo(y)
        : _naturalCompareLower(a.text, b.text);
    if (c != 0) return ascending ? c : -c;
    // Stabil: urutan store (nama, namespace) sebagai pemecah seri.
    return a.order - b.order;
  }

  /// Urutkan [rows] (instans objek harus unik). Selalu daftar baru.
  List<Map<String, dynamic>> sort(List<Map<String, dynamic>> rows) {
    final previous = _generation;
    final generation = ++_generation;
    final fresh = <_Row>[];
    for (var i = 0; i < rows.length; i++) {
      final o = rows[i];
      final known = _keys[o];
      final row = known ?? (_keys[o] = _key(o));
      if (known == null || row.generation != previous) fresh.add(row);
      row
        ..order = i
        ..generation = generation;
    }

    final kept = <_Row>[];
    var ordered = true;
    for (final r in _sorted) {
      if (r.generation != generation) continue;
      if (ordered && kept.isNotEmpty && _compare(kept.last, r) > 0) {
        ordered = false; // urutan store berubah: seri harus disusun ulang
      }
      kept.add(r);
    }

    if (!ordered || fresh.length > kept.length) {
      _sorted = [...kept, ...fresh]..sort(_compare);
    } else {
      fresh.sort(_compare);
      _sorted = _merge(kept, fresh);
    }
    return [for (final r in _sorted) r.object];
  }

  /// Sisipkan [fresh] ke [kept] (keduanya terurut); posisi dicari biner.
  List<_Row> _merge(List<_Row> kept, List<_Row> fresh) {
    if (fresh.isEmpty) return kept;
    final out = <_Row>[];
    var from = 0;
    for (final f in fresh) {
      var lo = from, hi = kept.length;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        if (_compare(kept[mid], f) < 0) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      out
        ..addAll(kept.getRange(from, lo))
        ..add(f);
      from = lo;
    }
    return out..addAll(kept.getRange(from, kept.length));
  }
}
