// Pencarian di log yang tampil: menandai yang cocok tanpa menyembunyikan
// baris lain. Memakai mesin dan batas waktu yang sama dengan saringan
// ([LogFilter]), dan seperti saringan hanya memeriksa baris baru.
import 'log_buffer.dart';
import 'log_filter.dart';

class LogSearch {
  LogSearch(
    String text, {
    bool regex = false,
    this.budget = const Duration(milliseconds: 8),
  }) : _filter = LogFilter(text, regex: regex);

  final LogFilter _filter;

  /// Waktu paling lama per [update]; sisanya ditandai [scanning].
  final Duration budget;

  String? get error => _filter.error;

  /// Seq baris yang cocok, naik, mulai dari [_head].
  final _hits = <int>[];
  int _head = 0;
  int _epoch = -1;

  /// Seq terakhir yang sudah diperiksa.
  int _done = -1;

  /// Belum semua baris diperiksa: [count] masih sebagian.
  bool get scanning => _scanning;
  bool _scanning = false;

  /// Semua baris sampai [seq] sudah diperiksa.
  bool reached(int seq) => _done >= seq;

  /// Baris yang pernah diperiksa.
  int get scanned => _scanned;
  int _scanned = 0;

  /// Banyak BARIS yang cocok.
  int get count => _hits.length - _head;
  int seqAt(int i) => _hits[_head + i];

  /// Indeks kecocokan pertama dengan seq >= [seq]; [count] bila tidak ada.
  int indexFrom(int seq) {
    var lo = _head, hi = _hits.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      _hits[mid] < seq ? lo = mid + 1 : hi = mid;
    }
    return lo - _head;
  }

  bool contains(int seq) {
    final i = indexFrom(seq);
    return i < count && seqAt(i) == seq;
  }

  /// Samakan dengan [lines] (hasil `LogBuffer.view`). [epoch] dari
  /// `LogBuffer.epoch`: selama sama, [lines] hanya bertambah di belakang dan
  /// berkurang di depan.
  void update(List<LogLine> lines, int epoch) {
    if (error != null) return;
    if (epoch != _epoch) {
      _epoch = epoch;
      _hits.clear();
      _head = 0;
      _done = -1;
    }
    final oldest = lines.isEmpty ? _done + 1 : lines.first.seq;
    while (_head < _hits.length && _hits[_head] < oldest) {
      _head++;
    }
    if (_head > 1024 && _head * 2 > _hits.length) {
      _hits.removeRange(0, _head);
      _head = 0;
    }

    var lo = 0, hi = lines.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      lines[mid].seq <= _done ? lo = mid + 1 : hi = mid;
    }
    final sw = Stopwatch()..start();
    bool expired() => sw.elapsedMicroseconds > budget.inMicroseconds;
    var i = lo;
    while (i < lines.length) {
      final l = lines[i];
      final hit = l.isMarker ? false : _filter.resume(l.text, expired);
      if (hit == null) break; // dilanjutkan panggilan berikutnya
      i++;
      _scanned++;
      _done = l.seq;
      if (hit) _hits.add(l.seq);
      if (expired()) break;
    }
    _scanning = i < lines.length;
  }

  /// Letak yang cocok di [text]; null = tandai seluruh barisnya (lihat
  /// [LogFilter.ranges]).
  List<(int, int)>? ranges(String text) => _filter.ranges(text);
}
