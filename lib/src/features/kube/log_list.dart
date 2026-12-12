// Daftar baris log: virtual, boleh dibungkus, dan tidak pernah menggeser yang
// sedang dibaca.
//
// Viewport-nya terbalik dengan titik nol di baris `LogDockItem.anchor`: baris
// yang lebih lama tumbuh ke atas dan yang lebih baru ke bawah titik itu.
// Baris baru di bawah dan baris lama yang dibuang di ujung atas karena itu
// tidak mengubah letak apa pun di layar, berapa pun tinggi barisnya. Selama
// mengikuti, titik nolnya selalu baris terbaru dan gulirannya tetap 0.
//
// Titik nol hanya dipindah bila perlu (hampir terbuang, lebar berubah), dari
// letak baris yang benar-benar tertata di layar, bukan dari perkiraan tinggi.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/log_search.dart';
import '../../kube/log_session.dart';
import '../../theme/app_theme.dart';
import 'log_dock_item.dart';

/// Warna sumber ke-[index] (`LogSource.colorIndex`): terbaca (kontras >= 4,5)
/// di atas latar dan baris terpilih. Warna hanya pembantu; nama pod selalu
/// ikut ditampilkan.
Color logSourceColor(int index, Palette p) =>
    _colors[(index, p.isDark)] ??= _makeColor(index, p);

final _colors = <(int, bool), Color>{};

Color _makeColor(int index, Palette p) {
  final hue = (210 + index * 137.508) % 360;
  final sat = const [0.75, 0.55, 0.9][index % 3];
  final light = p.isDark
      ? 0.64 + (index % 4) * 0.04
      : 0.42 - (index % 4) * 0.04;
  return readableColor(HSLColor.fromAHSL(1, hue, sat, light).toColor(), [
    p.bg,
    p.surface,
    p.accentSoft,
  ], p);
}

/// [color], digelapkan (tema terang) atau diterangkan (gelap) seperlunya
/// sampai terbaca sebagai teks di atas semua [grounds].
Color readableColor(Color color, List<Color> grounds, Palette p) {
  bool readable(Color c) => grounds.every((g) {
    final a = c.computeLuminance(), b = g.computeLuminance();
    return (math.max(a, b) + 0.05) / (math.min(a, b) + 0.05) >= 4.6;
  });
  final hsl = HSLColor.fromColor(color);
  var light = hsl.lightness;
  while (true) {
    final c = hsl.withLightness(light).toColor();
    if (readable(c) || light <= 0.05 || light >= 0.95) return c;
    light += p.isDark ? 0.02 : -0.02;
  }
}

/// Pendekkan [s] ke [max] karakter dengan membuang tengahnya: ujung nama pod
/// yang membedakannya dari saudara-saudaranya.
String shortenMiddle(String s, int max) {
  if (s.length <= max) return s;
  final tail = math.min(12, (max - 1) ~/ 2);
  return '${s.substring(0, max - 1 - tail)}…${s.substring(s.length - tail)}';
}

/// `pod/container` dalam [max] karakter. Dipendekkan terpisah, supaya nama
/// container yang panjang tidak memakan ujung nama pod.
String shortenSource(String pod, String container, int max) {
  if (pod.length + container.length + 1 <= max) return '$pod/$container';
  final c = shortenMiddle(container, math.max(4, max ~/ 3));
  return '${shortenMiddle(pod, max - c.length - 1)}/$c';
}

const _fontSize = 11.5;

TextStyle _mono(Color color) =>
    TextStyle(color: color, fontFamily: 'Menlo', fontSize: _fontSize);

const _strut = StrutStyle(
  fontFamily: 'Menlo',
  fontSize: _fontSize,
  height: 1.5,
  forceStrutHeight: true,
);

TextStyle _bodyStyle(LogLine l, Palette p) =>
    _mono(l.isMarker ? p.textMuted : p.textPrimary)
        .copyWith(fontStyle: l.isMarker ? FontStyle.italic : null);

/// Ukuran satu huruf dan satu baris.
class _Metrics {
  _Metrics(TextScaler scaler) {
    final p = TextPainter(
      text: TextSpan(text: '0' * 20, style: _mono(const Color(0xFF000000))),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
    )..layout();
    char = p.width / 20;
    p.dispose();
    row = (scaler.scale(_fontSize) * 1.55).ceilToDouble();
  }
  late final double char;
  late final double row;
}

/// (latar, teks) potongan yang cocok dengan pencarian.
(Color, Color) logMatchColors(Palette p, {required bool current}) => current
    ? (p.warning, const Color(0xFF000000))
    : (p.warning.withValues(alpha: 0.28), p.textPrimary);

/// Tanda cari satu baris; [ranges] null = seluruh barisnya.
typedef _Mark = ({bool current, List<(int, int)>? ranges});

/// Tata letak yang sama untuk semua baris; berubah → semua dibangun ulang.
@immutable
class _Layout {
  const _Layout({
    required this.label,
    required this.clock,
    required this.columns,
    required this.offset,
    required this.wrap,
    required this.container,
    required this.palette,
    required this.char,
    required this.row,
  });

  /// Lebar nama sumber dan waktu, dalam huruf (0 = tidak tampil).
  final int label;
  final int clock;

  /// Huruf teks yang muat, dan yang tergulir ke kiri.
  final int columns;
  final int offset;
  final bool wrap;
  final bool container;
  final Palette palette;
  final double char;
  final double row;

  @override
  bool operator ==(Object other) =>
      other is _Layout &&
      label == other.label &&
      clock == other.clock &&
      columns == other.columns &&
      offset == other.offset &&
      wrap == other.wrap &&
      container == other.container &&
      identical(palette, other.palette) &&
      char == other.char &&
      row == other.row;

  @override
  int get hashCode => Object.hash(label, clock, columns, offset, wrap);
}

/// Render object sliver yang sedang terpasang.
class _SliverRef {
  RenderSliverMultiBoxAdaptor? sliver;
}

/// Satu baris di [_Laid]; [top] dan [bottom] dari titik nol, ke bawah positif.
typedef _LaidRow = ({int index, double top, double bottom});

/// Baris yang tertata di frame terakhir. Letaknya dihitung dari titik nol,
/// jadi tetap benar walau sudah digulir sejak itu.
class _Laid {
  _Laid(this.lines, this.split, this.gap, this.height, this.rows);
  final List<LogLine> lines;
  final int split;
  final double gap;
  final double height;
  final List<_LaidRow> rows;
}

class _Controller extends ScrollController {
  _Controller() : super(keepScrollOffset: false);

  /// Gulir awal, diketahui sesaat sebelum viewport-nya dibuat.
  double start = 0;
  @override
  double get initialScrollOffset => start;
}

class LogList extends StatefulWidget {
  const LogList({super.key, required this.item});

  final LogDockItem item;

  @override
  State<LogList> createState() => LogListState();
}

class LogListState extends State<LogList> {
  LogDockItem get _item => widget.item;

  final _v = _Controller();
  final _h = ScrollController(keepScrollOffset: false);
  late final _changes = Listenable.merge([_item, _item.visible, _item.found]);
  static const _center = ValueKey('kube.log.center');

  _Metrics? _metrics;
  TextScaler? _scaler;
  late int _moves = _item.moves;
  TextStyle _inherited = const TextStyle();

  /// [LogDockItem.target] belum ditampilkan.
  late bool _placing = !_item.following && _item.target != null;

  final _older = _SliverRef(), _newer = _SliverRef();

  /// Susunan yang dibangun terakhir, dan yang tertata di frame terakhir.
  _Laid? _built;
  _Laid? _laid;

  /// Naik setiap titik nol dipindah: sliver-nya dibuat baru. SliverList yang
  /// anaknya berpindah indeks memakai letak lama mereka lalu mengoreksi
  /// gulirannya sendiri, sehingga yang dibaca bergeser.
  int _zero = 0;
  bool _noting = false;

  /// Baris yang seluruhnya di bawah layar.
  final _below = ValueNotifier(0);

  /// Tinggi baris terbungkus untuk [_rowsFor], menurut seq.
  final _heights = <int, double>{};
  double _textWidth = 0;
  double _height = 0;

  /// Baris yang sudah dibangun untuk [_rowsFor]; instans yang sama dipakai
  /// ulang, jadi baris lama tidak dibangun lagi tiap baris baru datang.
  final _rows = <int, (bool selected, bool hit, bool current, Widget row)>{};

  /// Letak kecocokan [_rangesOf] per baris; dihitung hanya untuk baris yang
  /// dibangun.
  final _ranges = <int, List<(int, int)>?>{};
  LogSearch? _rangesOf;
  _Layout? _rowsFor;

  int _rowsPerView = 1;
  int _offset = 0;

  /// Pengguna menggulir sampai ujung bawah dalam gerakan ini.
  bool _atEnd = false;

  /// Guliran sedang dipindah oleh kode ini, bukan pengguna.
  bool _jumping = false;

  @override
  void initState() {
    super.initState();
    _changes.addListener(_onItem);
    _h.addListener(_onHorizontal);
  }

  @override
  void dispose() {
    _changes.removeListener(_onItem);
    _v.dispose();
    _h.dispose();
    _below.dispose();
    super.dispose();
  }

  @override
  void deactivate() {
    // Tab dock lain ditampilkan: ingat barisnya, bukan gulirannya.
    if (!_item.following && !_placing) {
      final rows = _visible();
      final at = rows.where((r) => r.top >= 0).firstOrNull ?? rows.firstOrNull;
      if (at != null) {
        _item.target = (
          seq: _laid!.lines[at.index].seq,
          top: at.top,
          match: false,
        );
      }
    }
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _placing = !_item.following && _item.target != null;
  }

  void _onItem() {
    if (_moves != _item.moves) {
      _moves = _item.moves;
      _placing = !_item.following && _item.target != null;
      if (_v.hasClients) {
        _jumping = true;
        // Menghentikan guliran yang masih meluncur juga.
        _v.jumpTo(_placing ? _v.offset : 0);
        _jumping = false;
        _revealColumn();
      }
    }
    setState(() {});
  }

  void _onHorizontal() {
    if (_columnOffset() != _offset) setState(() {});
  }

  /// Baris tidak dibungkus: gulir mendatar sampai kecocokannya terlihat.
  void _revealColumn() {
    final t = _item.target, l = _rowsFor;
    if (!_placing || t == null || !t.match || l == null) return;
    if (l.wrap || !_h.hasClients) return;
    final at = _item.indexOfSeq(t.seq);
    final range = at < 0 ? null : _rangesFor(_item.lines[at])?.firstOrNull;
    final (from, to) = range ?? (0, 0);
    // Langsung dari gulirannya: [_offset] baru diperbarui saat digambar.
    final now = _columnOffset();
    if (from >= now && to <= now + l.columns) return;
    final column = math.max(0, from - l.columns ~/ 4);
    _h.jumpTo((column * l.char).clamp(0.0, _h.position.maxScrollExtent));
  }

  List<(int, int)>? _rangesFor(LogLine l) {
    final s = _item.search;
    if (s == null) return const [];
    if (!identical(s, _rangesOf) || _ranges.length > 1000) {
      _rangesOf = s;
      _ranges.clear();
      _rows.clear();
    }
    return _ranges.putIfAbsent(l.seq, () {
      final r = s.ranges(l.text);
      // Cocok tanpa huruf (mis. `x*`): tidak ada potongan untuk ditunjuk.
      return r == null || r.isEmpty ? null : r;
    });
  }

  /// `seq` baris pertama dan terakhir yang terlihat.
  (int, int)? get visibleSeqs {
    final rows = _visible();
    if (rows.isEmpty) return null;
    final lines = _laid!.lines;
    return (lines[rows.first.index].seq, lines[rows.last.index].seq);
  }

  int _columnOffset() {
    final m = _metrics;
    if (m == null || !_h.hasClients) return 0;
    final p = _h.position;
    if (!p.hasPixels || !p.hasContentDimensions) return 0;
    return (p.pixels.clamp(0, p.maxScrollExtent) / m.char).ceil();
  }

  // --- Gulir -----------------------------------------------------------------

  /// Gulir [rows] baris ke bawah (negatif: ke atas).
  void scrollRows(double rows) {
    if (!_v.hasClients) return;
    _v.position.pointerScroll(-rows * (_metrics?.row ?? 18));
  }

  void scrollPage(int pages) => scrollRows(pages * (_rowsPerView - 1.0));

  void scrollToOldest() {
    if (!_v.hasClients) return;
    // Sudah di ujung: tidak ada frame baru, jadi callback di bawah baru jalan
    // di guliran berikutnya dan menariknya kembali ke atas.
    if (_v.offset == _v.position.maxScrollExtent) return;
    _v.jumpTo(_v.position.maxScrollExtent);
    // Dibungkus, tinggi seluruhnya baru diketahui setelah ditata.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_v.hasClients || _item.following) return;
      final p = _v.position;
      if (p.pixels < p.maxScrollExtent) p.jumpTo(p.maxScrollExtent);
    });
  }

  bool _onScroll(ScrollNotification n) {
    final m = n.metrics;
    if (m.axis != Axis.vertical || _jumping) return false;
    final edge = (_metrics?.row ?? 18) / 2;
    if (n is ScrollUpdateNotification) {
      _noteLaid();
      _item.cancelStep();
      if (_item.following) {
        if (m.pixels > 1) _item.stopFollowing();
        _atEnd = false;
      } else {
        final d = n.scrollDelta ?? 0;
        if (d > 0) _atEnd = false;
        if (d <= 0 && m.pixels <= m.minScrollExtent + edge) _atEnd = true;
      }
    } else if (n is ScrollEndNotification && _atEnd && !_item.following) {
      _atEnd = false;
      // Bukan dari dalam notifikasi gulir: posisinya dipindah.
      scheduleMicrotask(() {
        if (mounted && !_item.following) _item.follow();
      });
    }
    return false;
  }

  // --- Posisi baca -----------------------------------------------------------

  /// Catat letak baris setelah frame ini ditata.
  void _noteLaid() {
    if (_noting) return;
    _noting = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _noting = false;
      final b = _built;
      if (!mounted || b == null || !_v.hasClients) return;
      final rows = <_LaidRow>[];
      void read(
        _SliverRef ref,
        _LaidRow Function(int i, double at, double h) of,
      ) {
        final s = ref.sliver;
        if (s == null || !s.attached) return;
        for (var c = s.firstChild; c != null; c = s.childAfter(c)) {
          final d = c.parentData! as SliverMultiBoxAdaptorParentData;
          if (!d.keptAlive) {
            rows.add(of(d.index!, d.layoutOffset!, c.size.height));
          }
        }
      }

      read(
        _older,
        (i, at, h) =>
            (index: b.split - 1 - i, top: -b.gap - at - h, bottom: -b.gap - at),
      );
      read(_newer, (i, at, h) => (index: b.split + i, top: at, bottom: at + h));
      rows.sort((a, b) => a.index.compareTo(b.index));
      _laid = _Laid(b.lines, b.split, b.gap, b.height, rows);
      final last = _visible().lastOrNull;
      _below.value = last == null ? 0 : b.lines.length - 1 - last.index;
      // Panjang daftar terbungkus hanya perkiraan sampai ujungnya ditata:
      // jangan biarkan ruang kosong di atas baris tertua.
      final p = _v.position;
      final edge = p.pixels.clamp(p.minScrollExtent, p.maxScrollExtent);
      if ((p.pixels - edge).abs() > 0.5) {
        _jumping = true;
        p.jumpTo(edge);
        _jumping = false;
        _noteLaid();
      }
    });
  }

  /// Baris yang terlihat, dengan letak dari atas daftar.
  List<_LaidRow> _visible() {
    final l = _laid;
    if (l == null || !_v.hasClients || !_v.position.hasPixels) return const [];
    final zero = l.height + _v.position.pixels;
    return [
      for (final r in l.rows)
        if (r.bottom + zero > 0.5 && r.top + zero < l.height - 0.5)
          (index: r.index, top: r.top + zero, bottom: r.bottom + zero),
    ];
  }

  /// Titik nol sekarang di bawah baris [anchor], [v] di bawah dasar layar.
  void _moveZero(int anchor, double v) {
    if (anchor != _item.anchor) _zero++;
    _item.moveAnchor(anchor);
    _v.hasClients && _v.position.hasPixels
        ? _v.position.correctPixels(v)
        : _v.start = v;
  }

  double _heightOf(LogLine l) {
    if (!_item.settings.wrap) return _metrics!.row;
    return _heights[l.seq] ??= () {
      final p = _painter(l)..layout(maxWidth: _textWidth);
      final h = math.max(_metrics!.row, p.height);
      p.dispose();
      return h;
    }();
  }

  /// Sama dengan teks di [LogRow].
  TextPainter _painter(LogLine l) => TextPainter(
    text: TextSpan(
      text: LogDockItem.textOf(l),
      style: _inherited.merge(_bodyStyle(l, AppTheme.current)),
    ),
    textDirection: TextDirection.ltr,
    textScaler: _scaler!,
    strutStyle: _strut,
  );

  /// Tata ulang supaya atas baris ke-[i] berada [top] dari atas daftar, tanpa
  /// ruang kosong di kedua ujung. Hasilnya banyak baris sampai titik nol.
  int _place(List<LogLine> lines, int i, double top) {
    var above = 0.0;
    for (var k = i - 1; k >= 0 && above < top; k--) {
      above += _heightOf(lines[k]);
    }
    final room = _height - math.min(top, above);
    var sum = 0.0, k = i;
    do {
      sum += _heightOf(lines[k++]);
    } while (k < lines.length && sum < room);
    _zero++;
    _moveZero(lines[k - 1].seq, math.max(0, sum - room));
    return k;
  }

  /// Letak atas baris [l] supaya kecocokannya terlihat: tetap di tempatnya
  /// bila sudah, juga di dalam baris terbungkus yang lebih tinggi dari layar.
  double _matchTop(LogLine l, {required bool relaid}) {
    var inner = 0.0;
    final range = _rangesFor(l)?.firstOrNull;
    if (_item.settings.wrap && range != null) {
      final p = _painter(l)..layout(maxWidth: _textWidth);
      inner = p.getOffsetForCaret(TextPosition(offset: range.$1), Rect.zero).dy;
      p.dispose();
    }
    // Di atas tombol "Ke terbaru".
    final lowest = _height - _Latest.reach - _metrics!.row;
    if (!relaid) {
      for (final r in _visible()) {
        if (_laid!.lines[r.index].seq != l.seq) continue;
        final y = r.top + inner;
        if (y >= 0 && y <= lowest) return r.top;
      }
    }
    return math.min(_height * 0.3, math.max(0, lowest)) - inner;
  }

  /// Banyak baris sampai titik nol. [relaid]: ukuran atau tata letaknya
  /// berubah sejak frame terakhir.
  int _split(List<LogLine> lines, {required bool relaid}) {
    if (_item.following) return lines.length;
    int find(int seq) {
      final at = _item.indexOfSeq(seq);
      return at >= 0 && lines[at].seq == seq ? at : -1;
    }

    final target = _item.target;
    if (_placing && target != null) {
      _placing = false;
      final at = _item.indexOfSeq(target.seq);
      return at < 0
          ? _place(lines, lines.length - 1, 0)
          : _place(
              lines,
              at,
              target.match
                  ? _matchTop(lines[at], relaid: relaid)
                  : target.top ?? _height * 0.3,
            );
    }
    final next = _item.indexOfSeq(_item.anchor + 1);
    final split = next < 0 ? lines.length : next;
    final old = _laid;
    if (old == null || (!relaid && identical(old.lines, lines))) return split;
    final rows = _visible();
    if (rows.isEmpty) {
      return split > _rowsPerView || split == lines.length
          ? split
          : _place(lines, split, 0);
    }

    if (relaid) {
      // Yang dibaca: baris utuh pertama, atau yang memenuhi layar.
      final alive = rows.where((r) => find(old.lines[r.index].seq) >= 0);
      final r =
          alive
              .where((r) => r.top >= 0 && r.top < old.height / 2)
              .firstOrNull ??
          alive.firstOrNull;
      if (r != null) {
        final at = find(old.lines[r.index].seq);
        return _place(
          lines,
          at,
          r.top >= 0
              ? r.top
              // Bagian yang sama dari baris itu, walau tingginya berubah.
              : r.top / (r.bottom - r.top) * _heightOf(lines[at]),
        );
      }
    }

    final first = find(old.lines[rows.first.index].seq);
    final last = find(old.lines[rows.last.index].seq);
    final whole =
        first >= 0 && last - first == rows.last.index - rows.first.index;
    if (whole && old.gap == 0) {
      // Titik nol masih di tempatnya, dengan cukup baris di atasnya.
      if (split > _rowsPerView &&
          first - split == rows.first.index - old.split) {
        return split;
      }
      if (rows.last.bottom >= _height - 0.5) {
        _moveZero(lines[last].seq, math.max(0, rows.last.bottom - _height));
        return last + 1;
      }
    }
    for (final r in rows) {
      final at = find(old.lines[r.index].seq);
      if (at >= 0) return _place(lines, at, r.top);
    }
    // Semua yang dibaca sudah terbuang: baris tertua sesudahnya.
    final at = _item.indexOfSeq(old.lines[rows.first.index].seq);
    return _place(lines, at < 0 ? lines.length - 1 : at, 0);
  }

  // --- Tampilan --------------------------------------------------------------

  Widget _row(LogLine l, _Layout layout) {
    final selected = _item.isSelected(l);
    final hit = _item.search?.contains(l.seq) ?? false;
    final current = hit && _item.currentMatch == l.seq;
    final ranges = hit ? _rangesFor(l) : null; // bisa mengosongkan _rows
    final old = _rows[l.seq];
    if (old != null && (old.$1, old.$2, old.$3) == (selected, hit, current)) {
      return old.$4;
    }
    final row = LogRow._(
      key: ValueKey(l.seq),
      line: l,
      label: layout.container
          ? shortenSource(l.source.pod, l.source.container, layout.label)
          : shortenMiddle(l.source.pod, layout.label),
      clock: layout.clock == 0 ? null : _item.clockOf(l),
      selected: selected,
      mark: hit ? (current: current, ranges: ranges) : null,
      layout: layout,
      onTap: _tap,
    );
    _rows[l.seq] = (selected, hit, current, row);
    return row;
  }

  void _tap(LogLine l) {
    final kb = HardwareKeyboard.instance;
    _item.focusNode.requestFocus();
    // Baris yang dipilih tidak boleh lari dari bawah kursor.
    if (_v.hasClients && _v.position.maxScrollExtent > 1) {
      _item.stopFollowing();
    }
    _item.select(
      l,
      extend: kb.isShiftPressed,
      toggle: kb.isMetaPressed || kb.isControlPressed,
    );
  }

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    final inherited = DefaultTextStyle.of(context).style;
    if (inherited != _inherited) {
      _inherited = inherited;
      _rowsFor = null;
    }
    final scaler = MediaQuery.textScalerOf(context);
    if (_metrics == null || scaler != _scaler) {
      _scaler = scaler;
      _metrics = _Metrics(scaler);
    }
    return LayoutBuilder(builder: _build);
  }

  Widget _build(BuildContext context, BoxConstraints c) {
    final m = _metrics!;
    final lines = _item.lines;
    final settings = _item.settings;
    final wrap = settings.wrap;

    var label = 0;
    for (final i in _item.sources.value) {
      label = math.max(label, _item.labelOf(i.source).length);
    }
    label = math.min(label, (c.maxWidth * 0.28 / m.char).floor().clamp(12, 48));
    var clock = settings.timestamps ? (_item.showDate ? 18 : 12) : 0;
    var fixed = LogRow._fixedWidth(label, clock, m.char);
    if (clock > 0 && c.maxWidth - fixed < 12 * m.char) {
      // Panel sangat sempit: nama pod dan teksnya lebih penting.
      clock = 0;
      fixed = LogRow._fixedWidth(label, clock, m.char);
    }
    final columns = math.max(8, ((c.maxWidth - fixed) / m.char).floor());
    final hidden = wrap ? 0 : math.max(0, _item.columns - columns);
    final offset = _offset = math.min(_columnOffset(), hidden);
    final layout = _Layout(
      label: label,
      clock: clock,
      columns: columns,
      offset: offset,
      wrap: wrap,
      container: _item.showContainer,
      palette: AppTheme.current,
      char: m.char,
      row: m.row,
    );
    final bar = hidden > 0 ? 10.0 : 0.0;
    final height = math.max(0.0, c.maxHeight - bar);
    final textWidth = math.max(0.0, c.maxWidth - fixed);
    final relaid =
        height != _height || textWidth != _textWidth || layout != _rowsFor;
    if (layout != _rowsFor || textWidth != _textWidth || _rows.length > 1000) {
      _rowsFor = layout;
      _rows.clear();
      _heights.clear();
    }
    if (!identical(_item.search, _rangesOf)) {
      _rangesOf = _item.search;
      _ranges.clear();
      _rows.clear();
    }
    _height = height;
    _textWidth = textWidth;
    _rowsPerView = math.max(1, (height / m.row).ceil());
    final split = _split(lines, relaid: relaid);
    final newer = lines.length - split;
    // Sedikit baris: mulai dari atas, bukan menempel di bawah.
    var gap = 0.0;
    if (newer == 0 && lines.length < _rowsPerView) {
      gap = lines.fold(height, (rest, l) => rest - _heightOf(l));
      gap = math.max(0, gap);
    }
    _built = _Laid(lines, split, gap, height, const []);
    _noteLaid();

    final list = CustomScrollView(
      controller: _v,
      reverse: true,
      center: _center,
      physics: const ClampingScrollPhysics(),
      slivers: [
        _sliver(
          _newer,
          newer,
          wrap,
          m.row,
          (i) => _row(lines[split + i], layout),
          (at) => at - split,
        ),
        SliverToBoxAdapter(
          key: _center,
          child: SizedBox(height: gap),
        ),
        _sliver(
          _older,
          split,
          wrap,
          m.row,
          (i) => _row(lines[split - 1 - i], layout),
          (at) => split - 1 - at,
        ),
      ],
    );

    return Stack(
      children: [
        Positioned.fill(
          child: _bar(
            controller: _h,
            axis: Axis.horizontal,
            visible: hidden > 0,
            child: Scrollable(
              controller: _h,
              axisDirection: AxisDirection.right,
              physics: const ClampingScrollPhysics(),
              excludeFromSemantics: true,
              viewportBuilder: (context, position) => _HorizontalExtent(
                position: position,
                extent: hidden * m.char,
                child: Padding(
                  padding: EdgeInsets.only(bottom: bar),
                  child: _bar(
                    controller: _v,
                    axis: Axis.vertical,
                    visible: gap == 0,
                    child: ScrollConfiguration(
                      behavior: ScrollConfiguration.of(context)
                          .copyWith(scrollbars: false),
                      child: NotificationListener<ScrollNotification>(
                        onNotification: _onScroll,
                        child: list,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        if (!_item.following)
          Positioned(
            right: 18,
            bottom: 10 + bar,
            child: ValueListenableBuilder(
              valueListenable: _below,
              builder: (_, below, _) => _Latest(
                count: below,
                compact: height < 120,
                onTap: _item.follow,
              ),
            ),
          ),
      ],
    );
  }

  Widget _sliver(
    _SliverRef ref,
    int count,
    bool wrap,
    double rowHeight,
    Widget Function(int) row,
    int Function(int at) indexOf,
  ) {
    final key = ValueKey((identical(ref, _older), _zero));
    final delegate = SliverChildBuilderDelegate(
      (_, i) => row(i),
      childCount: count,
      addAutomaticKeepAlives: false,
      addRepaintBoundaries: false,
      addSemanticIndexes: false,
      findChildIndexCallback: (k) {
        final seq = (k as ValueKey<int>).value;
        final at = _item.indexOfSeq(seq);
        if (at < 0 || _item.lines[at].seq != seq) return null; // terbuang
        final i = indexOf(at);
        return i >= 0 && i < count ? i : null;
      },
    );
    return wrap
        ? _WrappedRows(ref, key: key, delegate: delegate)
        : _FixedRows(ref, key: key, delegate: delegate, itemExtent: rowHeight);
  }

  Widget _bar({
    required ScrollController controller,
    required Axis axis,
    required bool visible,
    required Widget child,
  }) => RawScrollbar(
    controller: controller,
    thumbVisibility: visible,
    interactive: visible,
    notificationPredicate: (n) => n.metrics.axis == axis,
    thickness: 7,
    radius: const Radius.circular(4),
    crossAxisMargin: 2,
    minThumbLength: 28,
    thumbColor: AppTheme.textFaint.withValues(alpha: 0.6),
    child: child,
  );
}

// Sliver berdaftar tidak menata ulang dirinya bila hanya jumlah baris di LUAR
// layar yang berubah, sehingga panjang gulirnya tertinggal. Keduanya di sini
// selalu ditata ulang saat daftarnya berganti.
class _FixedRows extends SliverFixedExtentList {
  const _FixedRows(
    this.ref, {
    super.key,
    required super.delegate,
    required super.itemExtent,
  });

  final _SliverRef ref;

  @override
  RenderSliverFixedExtentList createRenderObject(BuildContext context) =>
      ref.sliver = super.createRenderObject(context);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderSliverFixedExtentList renderObject,
  ) {
    super.updateRenderObject(context, renderObject);
    ref.sliver = renderObject;
    renderObject.markNeedsLayout();
  }
}

class _WrappedRows extends SliverList {
  const _WrappedRows(this.ref, {super.key, required super.delegate});

  final _SliverRef ref;

  @override
  RenderSliverList createRenderObject(BuildContext context) =>
      ref.sliver = super.createRenderObject(context);

  @override
  void updateRenderObject(BuildContext context, RenderSliverList renderObject) {
    super.updateRenderObject(context, renderObject);
    ref.sliver = renderObject;
    renderObject.markNeedsLayout();
  }
}

/// Memberi [position] lebar gulir tanpa menggeser [child]: baris memotong
/// teksnya sendiri, jadi nama pod tetap di tempat dan baris 16 ribu huruf
/// hanya digambar sepanjang yang terlihat.
class _HorizontalExtent extends SingleChildRenderObjectWidget {
  const _HorizontalExtent({
    required this.position,
    required this.extent,
    required super.child,
  });

  final ViewportOffset position;
  final double extent;

  @override
  _RenderHorizontalExtent createRenderObject(BuildContext context) =>
      _RenderHorizontalExtent(position, extent);

  @override
  void updateRenderObject(BuildContext context, _RenderHorizontalExtent r) {
    if (identical(r.position, position) && r.extent == extent) return;
    r
      ..position = position
      ..extent = extent
      ..markNeedsLayout();
  }
}

class _RenderHorizontalExtent extends RenderProxyBox {
  _RenderHorizontalExtent(this.position, this.extent);

  ViewportOffset position;
  double extent;

  @override
  void performLayout() {
    super.performLayout();
    position.applyViewportDimension(size.width);
    if (!position.applyContentDimensions(0, extent)) {
      position.applyContentDimensions(0, extent);
    }
  }
}

/// Satu baris log. Teksnya dari container yang tidak dipercaya: selalu teks
/// polos, tanpa tautan atau markup.
class LogRow extends StatelessWidget {
  const LogRow._({
    super.key,
    required this.line,
    required this.label,
    required this.clock,
    required this.selected,
    required this._mark,
    required this._layout,
    required this.onTap,
  });

  final LogLine line;
  final String label;
  final String? clock;
  final bool selected;
  final _Mark? _mark;
  final _Layout _layout;
  final void Function(LogLine) onTap;

  /// Banyak baris yang dibangun; hanya dihitung di mode debug, untuk tes.
  @visibleForTesting
  static int debugBuilds = 0;

  static const _barWidth = 3.0;
  static const _gap = 10.0;
  static const _right = 14.0;

  static double _fixedWidth(int label, int clock, double char) =>
      _barWidth +
      _gap +
      (clock == 0 ? 0 : clock * char + _gap) +
      label * char +
      1 + // pembulatan lebar huruf
      _gap +
      _right;

  static bool _low(String s, int i) =>
      i > 0 && i < s.length && (s.codeUnitAt(i) & 0xFC00) == 0xDC00;

  /// [s] dari huruf ke-[from] sampai [to], dengan kecocokan cari disorot.
  InlineSpan _spans(String s, int from, int to, TextStyle style) {
    final mark = _mark;
    if (mark == null) {
      return TextSpan(text: s.substring(from, to), style: style);
    }
    final (bg, fg) = logMatchColors(_layout.palette, current: mark.current);
    final lit = TextStyle(backgroundColor: bg, color: fg);
    final out = <TextSpan>[];
    var at = from;
    for (var (a, b) in mark.ranges ?? [(0, s.length)]) {
      if (_low(s, a)) a--;
      if (_low(s, b)) b++;
      if (b <= at) continue;
      if (a >= to) break;
      a = math.max(a, at);
      b = math.min(b, to);
      if (a > at) out.add(TextSpan(text: s.substring(at, a)));
      out.add(TextSpan(text: s.substring(a, b), style: lit));
      at = b;
    }
    if (at < to) out.add(TextSpan(text: s.substring(at, to)));
    return TextSpan(style: style, children: out);
  }

  /// Potongan teks yang terlihat, tanpa membelah pasangan surrogate.
  (int, int) _slice(String s) {
    var from = math.min(_layout.offset, s.length);
    var to = math.min(from + _layout.columns + 1, s.length);
    if (_low(s, from)) from++;
    if (_low(s, to)) to--;
    return (from, math.max(from, to));
  }

  @override
  Widget build(BuildContext context) {
    assert(() {
      debugBuilds++;
      return true;
    }());
    final l = _layout;
    final p = l.palette;
    final color = logSourceColor(line.source.colorIndex, p);
    Text one(String s, TextStyle style) => Text(
      s,
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.clip,
      strutStyle: _strut,
      style: style,
    );
    final text = LogDockItem.textOf(line);
    final body = _bodyStyle(line, p);
    final (from, to) = l.wrap ? (0, text.length) : _slice(text);
    final row = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(width: _gap),
        if (clock != null) ...[
          SizedBox(
            width: l.clock * l.char,
            child: one(clock!, _mono(p.textMuted)),
          ),
          const SizedBox(width: _gap),
        ],
        SizedBox(width: l.label * l.char + 1, child: one(label, _mono(color))),
        const SizedBox(width: _gap),
        Expanded(
          child: l.wrap
              ? Text.rich(
                  _spans(text, 0, text.length, body),
                  strutStyle: _strut,
                )
              : Text.rich(
                  _spans(text, from, to, body),
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.clip,
                  strutStyle: _strut,
                ),
        ),
        const SizedBox(width: _right),
      ],
    );
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => onTap(line),
      child: Container(
        constraints: BoxConstraints(
          minHeight: l.row,
          maxHeight: l.wrap ? double.infinity : l.row,
        ),
        decoration: BoxDecoration(
          color: selected ? p.accentSoft : null,
          border: Border(
            left: BorderSide(color: color, width: _barWidth),
          ),
        ),
        child: row,
      ),
    );
  }
}

class _Latest extends StatelessWidget {
  const _Latest({
    required this.count,
    required this.compact,
    required this.onTap,
  });

  /// Tinggi daftar di dasar yang ditempati tombol ini.
  static const reach = 40.0;

  final int count;

  /// Daftarnya pendek: ikon saja.
  final bool compact;
  final VoidCallback onTap;

  String get _label => count == 0
      ? 'Ke terbaru'
      : 'Ke terbaru · ${logCount(count)} baris di bawah layar';

  @override
  Widget build(BuildContext context) =>
      compact ? Tooltip(message: _label, child: _button()) : _button();

  Widget _button() => Material(
    key: const Key('kube.log.latest'),
    color: AppTheme.surfaceHigh,
    elevation: 3,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppTheme.rPill),
      side: BorderSide(color: AppTheme.accent.withValues(alpha: 0.6)),
    ),
    child: InkWell(
      canRequestFocus: false,
      borderRadius: BorderRadius.circular(AppTheme.rPill),
      onTap: onTap,
      child: Padding(
        padding: compact
            ? const EdgeInsets.all(6)
            : const EdgeInsets.fromLTRB(9, 5, 12, 5),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.arrow_downward_rounded,
              size: 13,
              color: AppTheme.accent,
            ),
            if (!compact) ...[
              const SizedBox(width: 5),
              Text(
                _label,
                style: TextStyle(
                  color: AppTheme.textPrimary,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ],
        ),
      ),
    ),
  );
}

/// 12345 → `12.345`.
String logCount(int n) =>
    n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (_) => '.');
