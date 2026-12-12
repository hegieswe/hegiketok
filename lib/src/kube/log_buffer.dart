// Penyangga baris log yang terbatas, dengan saringan yang diperbarui hanya
// untuk baris baru.
//
// Dua batas berlaku sekaligus: jumlah baris, dan [LogBuffer.maxBytes] (32 MB
// bawaan) karena 5.000 baris 16 KB saja sudah 80 MB. Yang dibuang selalu yang
// tertua, dan dihitung di [LogBuffer.dropped]. Isinya hanya di memori.
import 'dart:collection';

import 'log_filter.dart';

/// Batas memori bawaan satu penyangga.
const kLogBufferBytes = 32 * 1024 * 1024;

/// Perkiraan ongkos objek per baris di luar teksnya.
const _lineOverhead = 96;

enum LogContainerKind { init, main, ephemeral }

enum LogSourceState {
  /// Sedang dibuka pertama kali (atau menunggu giliran).
  connecting,

  /// Container belum mulai; alasannya di [LogSource.reason].
  waiting,

  /// Tersambung; baris baru langsung masuk.
  streaming,

  /// Terputus, disambung lagi sendiri.
  reconnecting,

  /// Dijeda lewat `LogSession.pause`.
  paused,

  /// Semua sudah dibaca dan tidak akan ada lagi.
  ended,

  /// Tidak akan dicoba lagi sendiri; alasannya di [LogSource.reason].
  failed,
}

/// Satu container di satu pod. Dibandingkan menurut identitas: pod
/// StatefulSet yang dibuat ulang dengan nama sama adalah sumber baru.
class LogSource {
  LogSource({
    required this.namespace,
    required this.pod,
    required this.container,
    required this.colorIndex,
    this.kind = LogContainerKind.main,
    this.podUid = '',
    this.state = LogSourceState.connecting,
    this.reason,
  });

  final String namespace;
  final String pod;
  final String container;
  final String podUid;
  final LogContainerKind kind;

  /// Urutan warna; sumber dengan pod dan container bernama sama memakai warna
  /// yang sama.
  final int colorIndex;

  LogSourceState state;

  /// Penjelasan [state] untuk pengguna, tanpa isi log.
  String? reason;

  /// Barisnya yang masih ada di penyangga.
  int get lines => _lines;
  int _lines = 0;
}

class LogLine {
  LogLine({
    DateTime? time,
    int? nanos,
    required this.source,
    required this.text,
    bool wide = true,
  }) : nanos =
           nanos ?? (time == null ? null : time.microsecondsSinceEpoch * 1000),
       isMarker = false,
       cost = text.length * (wide ? 2 : 1) + _lineOverhead;

  /// Keterangan dari aplikasi (mis. container dimulai ulang), bukan isi log.
  LogLine.marker(this.source, this.text)
    : nanos = null,
      isMarker = true,
      cost = text.length * 2 + _lineOverhead;

  /// Waktu server, nanodetik sejak epoch; null bila barisnya tanpa waktu.
  final int? nanos;
  final LogSource source;
  final String text;
  final bool isMarker;

  /// Perkiraan byte di memori.
  final int cost;

  /// Mungkin berisi huruf selebar dua kolom (CJK, emoji).
  bool get wide => cost >= text.length * 2 + _lineOverhead;

  /// Nomor urut di penyangga, naik terus: kunci stabil untuk daftar dan
  /// pilihan baris walau yang tertua dibuang.
  int get seq => _seq;
  int _seq = -1;

  /// Waktu server (UTC, sampai mikrodetik).
  DateTime? get time => nanos == null
      ? null
      : DateTime.fromMicrosecondsSinceEpoch(nanos! ~/ 1000, isUtc: true);
}

/// Antrean dengan akses indeks dan buang-depan O(1).
class _Deque {
  var _items = <LogLine?>[];
  int _head = 0;

  int get length => _items.length - _head;
  LogLine operator [](int i) => _items[_head + i]!;
  void add(LogLine l) => _items.add(l);

  LogLine removeFirst() {
    final l = _items[_head]!;
    _items[_head++] = null;
    if (_head > 1024 && _head * 2 > _items.length) {
      _items.removeRange(0, _head);
      _head = 0;
    }
    return l;
  }

  void clear() {
    _items = [];
    _head = 0;
  }

  List<LogLine> snapshot() => List.unmodifiable([
    for (var i = _head; i < _items.length; i++) _items[i]!,
  ]);
}

class LogBuffer {
  LogBuffer({
    this._maxLines = 5000,
    this.maxBytes = kLogBufferBytes,
    this.scanBudget = const Duration(milliseconds: 8),
  });

  /// Batas byte (perkiraan, lihat [LogLine.cost]).
  final int maxBytes;

  int get maxLines => _maxLines;
  int _maxLines;
  set maxLines(int v) {
    _maxLines = v;
    _trim();
  }

  final _lines = _Deque();
  int _nextSeq = 0;

  int get length => _lines.length;

  /// `seq` baris tertua yang masih ada (atau baris berikutnya bila kosong).
  int get oldestSeq => _lines.length > 0 ? _lines[0].seq : _nextSeq;
  int get bytes => _bytes;
  int _bytes = 0;

  /// Baris yang sudah dibuang karena batas.
  int get dropped => _dropped;
  int _dropped = 0;

  void add(LogLine l) {
    l._seq = _nextSeq++;
    _lines.add(l);
    _bytes += l.cost;
    l.source._lines++;
    _all = null;
    _trim();
  }

  void addAll(Iterable<LogLine> lines) => lines.forEach(add);

  void _trim() {
    while (_lines.length > _maxLines ||
        (_bytes > maxBytes && _lines.length > 1)) {
      final l = _lines.removeFirst();
      _bytes -= l.cost;
      l.source._lines--;
      _dropped++;
      _all = null;
      if (_position > 0) _position--;
      if (_matched.length > 0 && identical(_matched[0], l)) {
        _matched.removeFirst();
        _result = null;
      }
    }
  }

  /// Kosongkan, termasuk [dropped].
  void clear() {
    while (_lines.length > 0) {
      _lines.removeFirst().source._lines--;
    }
    _lines.clear();
    _bytes = _dropped = 0;
    _all = null;
    _rescan();
  }

  /// Hapus semua baris [s] (sumbernya tidak lagi dipilih); tidak dihitung di
  /// [dropped].
  void removeSource(LogSource s) {
    if (s._lines == 0) return;
    final keep = [
      for (final l in _lines.snapshot())
        if (!identical(l.source, s)) l,
    ];
    _lines.clear();
    _bytes = 0;
    for (final l in keep) {
      _lines.add(l);
      _bytes += l.cost;
    }
    s._lines = 0;
    _all = null;
    _rescan();
  }

  // --- Tampilan ------------------------------------------------------------

  /// Waktu memeriksa saringan paling lama per [view], juga di dalam satu
  /// baris: yang belum selesai dilanjutkan panggilan berikutnya (lihat
  /// [LogFilter.resume]), jadi kelebihannya satu langkah saringan saja.
  /// Terukur (debug, baris 16 KB, ekspresi terberat): satu baris butuh sampai
  /// 910 md seluruhnya, sedangkan satu [view] paling lama 13 md.
  final Duration scanBudget;

  List<LogLine>? _all;
  LogFilter _filter = LogFilter('');
  var _hidden = <LogSource>{};

  /// Baris yang lolos dari [_position] baris pertama.
  final _matched = _Deque();
  int _position = 0;
  List<LogLine>? _result;

  /// Kenapa saringan terakhir tidak bisa dipakai (semua baris lalu tampil);
  /// null bila sah.
  String? get filterError => _filter.error;

  /// Saringan belum selesai memeriksa semua baris: hasil [view] masih
  /// sebagian dan panggilan berikutnya melanjutkan.
  bool get scanning => _scanning;
  bool _scanning = false;

  /// Dipanggil saat [view] berhenti dengan [scanning] true.
  void Function()? onPending;

  /// Total baris yang pernah diperiksa saringan.
  int get scanned => _scanned;
  int _scanned = 0;

  /// Naik setiap isi [view] bisa berubah selain bertambah di belakang dan
  /// berkurang di depan (saringan berganti, sumber dihapus, dikosongkan).
  int get epoch => _epoch;
  int _epoch = 0;

  void _rescan() {
    _epoch++;
    _matched.clear();
    _position = 0;
    _result = null;
    _scanning = false;
  }

  /// Baris yang tampil, terurut: cocok dengan [filter] (tidak peka huruf
  /// besar/kecil; dengan [regex] berupa ekspresi reguler, lihat [LogFilter])
  /// dan bukan dari sumber di [hidden]. Penanda selalu lolos [filter].
  ///
  /// Hasilnya salinan tetap yang aman disimpan; instans yang sama
  /// dikembalikan selama tidak ada yang berubah. Panggilan berulang hanya
  /// memeriksa baris baru. Pekerjaannya dibatasi [scanBudget]; sisanya
  /// ditandai [scanning].
  List<LogLine> view({
    String? filter,
    bool regex = false,
    Set<LogSource>? hidden,
  }) {
    final text = filter ?? '';
    final hide = hidden ?? const <LogSource>{};
    if (text != _filter.text ||
        regex != _filter.regex ||
        hide.length != _hidden.length ||
        !hide.containsAll(_hidden)) {
      if (text != _filter.text || regex != _filter.regex) {
        _filter = LogFilter(text, regex: regex);
      }
      _hidden = HashSet.identity()..addAll(hide);
      _rescan();
    }
    if (_hidden.isEmpty && (text.isEmpty || _filter.error != null)) {
      return _all ??= _lines.snapshot();
    }
    final sw = Stopwatch()..start();
    bool expired() => sw.elapsedMicroseconds > scanBudget.inMicroseconds;
    while (_position < _lines.length) {
      final l = _lines[_position];
      final bool? hit;
      if (_hidden.contains(l.source)) {
        hit = false;
      } else {
        hit = l.isMarker ? true : _filter.resume(l.text, expired);
      }
      if (hit == null) break; // baris ini dilanjutkan panggilan berikutnya
      _position++;
      _scanned++;
      if (hit) {
        _matched.add(l);
        _result = null;
      }
      if (expired()) break;
    }
    _scanning = _position < _lines.length;
    final out = _result ??= _matched.snapshot();
    if (_scanning) onPending?.call();
    return out;
  }
}
