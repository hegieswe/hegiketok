// Daftar baris log: virtual, boleh dibungkus, dan tidak pernah menggeser yang
// sedang dibaca.
//
// Viewport-nya terbalik dengan titik nol di baris `LogDockItem.anchor`: baris
// yang lebih lama tumbuh ke atas dan yang lebih baru ke bawah titik itu.
// Baris baru di bawah dan baris lama yang dibuang di ujung atas karena itu
// tidak mengubah letak apa pun di layar, berapa pun tinggi barisnya. Selama
// mengikuti, titik nolnya selalu baris terbaru dan gulirannya tetap 0.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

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
  var light = p.isDark ? 0.64 + (index % 4) * 0.04 : 0.42 - (index % 4) * 0.04;
  final grounds = [p.bg, p.surface, p.accentSoft];
  bool readable(Color c) => grounds.every((g) {
    final a = c.computeLuminance(), b = g.computeLuminance();
    return (math.max(a, b) + 0.05) / (math.min(a, b) + 0.05) >= 4.6;
  });
  while (true) {
    final c = HSLColor.fromAHSL(1, hue, sat, light).toColor();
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

class LogList extends StatefulWidget {
  const LogList({super.key, required this.item});

  final LogDockItem item;

  @override
  State<LogList> createState() => LogListState();
}

class LogListState extends State<LogList> {
  LogDockItem get _item => widget.item;

  late final _v = ScrollController(
    initialScrollOffset: _item.following ? 0 : _item.scrollOffset,
    keepScrollOffset: false,
  );
  final _h = ScrollController(keepScrollOffset: false);
  late final _changes = Listenable.merge([_item, _item.visible]);
  static const _center = ValueKey('kube.log.center');

  _Metrics? _metrics;
  TextScaler? _scaler;
  late int _moves = _item.moves;

  /// Baris yang sudah dibangun untuk [_rowsFor]; instans yang sama dipakai
  /// ulang, jadi baris lama tidak dibangun lagi tiap baris baru datang.
  final _rows = <int, (bool selected, Widget row)>{};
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
    super.dispose();
  }

  void _onItem() {
    if (_moves != _item.moves) {
      _moves = _item.moves;
      if (_v.hasClients) {
        _jumping = true;
        _v.jumpTo(0);
        _jumping = false;
      }
    }
    setState(() {});
  }

  void _onHorizontal() {
    if (_columnOffset() != _offset) setState(() {});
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
      _item.scrollOffset = m.pixels;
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

  /// Banyak baris sampai titik nol. Bila yang lama sudah hampir habis
  /// terbuang, titik nol dipindah ke baris yang lebih baru supaya daftar
  /// tetap terisi.
  int _split(List<LogLine> lines, double rowHeight) {
    if (_item.following) return lines.length;
    final at = _item.indexOfSeq(_item.anchor + 1);
    final split = at < 0 ? lines.length : at;
    if (split >= lines.length || split > _rowsPerView) return split;
    final next = math.min(lines.length, split + _rowsPerView * 3);
    _item.moveAnchor(lines[next - 1].seq);
    if (_v.hasClients && _v.position.hasPixels) {
      final p = _v.position;
      // Yang dibaca sendiri sudah terbuang: ke baris tertua yang tersisa.
      final top = math.max(0.0, next * rowHeight - p.viewportDimension);
      p.correctPixels(math.min(p.pixels + (next - split) * rowHeight, top));
      _item.scrollOffset = p.pixels;
    }
    return next;
  }

  // --- Tampilan --------------------------------------------------------------

  Widget _row(LogLine l, _Layout layout) {
    final selected = _item.isSelected(l);
    final old = _rows[l.seq];
    if (old != null && old.$1 == selected) return old.$2;
    final row = LogRow._(
      key: ValueKey(l.seq),
      line: l,
      label: layout.container
          ? shortenSource(l.source.pod, l.source.container, layout.label)
          : shortenMiddle(l.source.pod, layout.label),
      clock: layout.clock == 0 ? null : _item.clockOf(l),
      selected: selected,
      layout: layout,
      onTap: _tap,
    );
    _rows[l.seq] = (selected, row);
    return row;
  }

  void _tap(LogLine l) {
    final kb = HardwareKeyboard.instance;
    _item.focusNode.requestFocus();
    // Baris yang dipilih tidak boleh lari dari bawah kursor.
    if (_v.hasClients && _v.position.maxScrollExtent > 0) {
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
    if (layout != _rowsFor || _rows.length > 1000) {
      _rowsFor = layout;
      _rows.clear();
    }

    final bar = hidden > 0 ? 10.0 : 0.0;
    final height = math.max(0.0, c.maxHeight - bar);
    _rowsPerView = math.max(1, (height / m.row).ceil());
    final split = _split(lines, m.row);
    final newer = lines.length - split;

    final list = CustomScrollView(
      controller: _v,
      reverse: true,
      center: _center,
      physics: const ClampingScrollPhysics(),
      slivers: [
        _sliver(newer, wrap, m.row, (i) => _row(lines[split + i], layout),
            (at) => at - split),
        if (newer == 0 && split < _rowsPerView)
          // Sedikit baris: mulai dari atas, bukan menempel di bawah.
          SliverToBoxAdapter(
            key: _center,
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: height),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [for (final l in lines) _row(l, layout)],
              ),
            ),
          )
        else
          _sliver(split, wrap, m.row,
              (i) => _row(lines[split - 1 - i], layout),
              (at) => split - 1 - at,
              key: _center),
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
                    visible: lines.length >= _rowsPerView,
                    child: ScrollConfiguration(
                      behavior: ScrollConfiguration.of(
                        context,
                      ).copyWith(scrollbars: false),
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
            child: _Latest(count: newer, onTap: _item.follow),
          ),
      ],
    );
  }

  Widget _sliver(
    int count,
    bool wrap,
    double rowHeight,
    Widget Function(int) row,
    int Function(int at) indexOf, {
    Key? key,
  }) {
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
        ? _WrappedRows(key: key, delegate: delegate)
        : _FixedRows(key: key, delegate: delegate, itemExtent: rowHeight);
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
  const _FixedRows({
    super.key,
    required super.delegate,
    required super.itemExtent,
  });

  @override
  void updateRenderObject(
    BuildContext context,
    RenderSliverFixedExtentList renderObject,
  ) {
    super.updateRenderObject(context, renderObject);
    renderObject.markNeedsLayout();
  }
}

class _WrappedRows extends SliverList {
  const _WrappedRows({super.key, required super.delegate});

  @override
  void updateRenderObject(BuildContext context, RenderSliverList renderObject) {
    super.updateRenderObject(context, renderObject);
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
    required this._layout,
    required this.onTap,
  });

  final LogLine line;
  final String label;
  final String? clock;
  final bool selected;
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

  /// Potongan teks yang terlihat, tanpa membelah pasangan surrogate.
  String _slice(String s) {
    var from = math.min(_layout.offset, s.length);
    var to = math.min(from + _layout.columns + 1, s.length);
    bool low(int i) => i > 0 && i < s.length && (s.codeUnitAt(i) & 0xFC00) == 0xDC00;
    if (low(from)) from++;
    if (low(to)) to--;
    return from == 0 && to == s.length ? s : s.substring(from, math.max(from, to));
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
    final strut = StrutStyle(
      fontFamily: 'Menlo',
      fontSize: _fontSize,
      height: 1.5,
      forceStrutHeight: true,
    );
    Text one(String s, TextStyle style) => Text(
      s,
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.clip,
      strutStyle: strut,
      style: style,
    );
    final text = LogDockItem.textOf(line);
    final body = _mono(
      line.isMarker ? p.textMuted : p.textPrimary,
    ).copyWith(fontStyle: line.isMarker ? FontStyle.italic : null);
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
        SizedBox(
          width: l.label * l.char + 1,
          child: one(label, _mono(color)),
        ),
        const SizedBox(width: _gap),
        Expanded(
          child: l.wrap
              ? Text(text, strutStyle: strut, style: body)
              : one(_slice(text), body),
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
          border: Border(left: BorderSide(color: color, width: _barWidth)),
        ),
        child: row,
      ),
    );
  }
}

class _Latest extends StatelessWidget {
  const _Latest({required this.count, required this.onTap});

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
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
        padding: const EdgeInsets.fromLTRB(9, 5, 12, 5),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.arrow_downward_rounded, size: 13, color: AppTheme.accent),
            const SizedBox(width: 5),
            Text(
              count == 0 ? 'Ke terbaru' : 'Ke terbaru · ${logCount(count)} baris di bawah',
              style: TextStyle(
                color: AppTheme.textPrimary,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

/// 12345 → `12.345`.
String logCount(int n) => n.toString().replaceAllMapped(
  RegExp(r'\B(?=(\d{3})+$)'),
  (_) => '.',
);
