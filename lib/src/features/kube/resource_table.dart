import 'dart:math' as math;

import 'package:flutter/rendering.dart' show RenderSliver;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/kube_client.dart';
import '../../kube/resource_columns.dart';
import '../../theme/app_theme.dart';
import '../../util/search.dart';
import 'row_sorter.dart';

/// Tinggi tetap satu baris tabel (ListView `itemExtent`).
const kResourceRowHeight = 30.0;
const _headerHeight = 34.0;
const _hPad = 14.0;

/// Ruang di luar kolom: padding kiri-kanan + garis keparahan.
const _hExtra = _hPad * 2 + 6;

/// Lebar minimum kolom panjang saat ruang sempit, per tahap: tahap pertama
/// masih nyaman dibaca, tahap kedua menjaga Status tetap terlihat.
const _shrinkTiers = <Map<String, double>>[
  {
    'Nama': 180,
    'Namespace': 110,
    'Node': 100,
    'Peran': 100,
    'Alasan': 120,
    'Objek': 170,
    'Pesan': 240,
  },
  {
    'Nama': 132,
    'Namespace': 72,
    'Status': 110,
    'Node': 80,
    'Alasan': 100,
    'Objek': 130,
    'Pesan': 200,
  },
];

/// Warna untuk tingkat keparahan status.
Color severityColor(RowSeverity s) => switch (s) {
  RowSeverity.ok => AppTheme.success,
  RowSeverity.warning => AppTheme.warning,
  RowSeverity.error => AppTheme.danger,
  RowSeverity.neutral => AppTheme.textMuted,
};

/// Kunci objek `namespace/name`.
String objectKey(Map<String, dynamic> o) {
  final m = o['metadata'];
  if (m is! Map) return '';
  return '${m['namespace'] ?? ''}/${m['name'] ?? ''}';
}

String? _namespaceOf(Map<String, dynamic> o) {
  final m = o['metadata'];
  return m is Map ? m['namespace'] as String? : null;
}

/// Tabel virtual objek Kubernetes: kepala kolom bisa diurutkan, baris
/// bertinggi tetap, status berwarna, baris basi ditandai (bukan disembunyikan).
class ResourceTable extends StatefulWidget {
  const ResourceTable({
    super.key,
    required this.type,
    required this.items,
    this.query = '',
    this.staleAll = false,
    this.staleNamespaces = const {},
    this.selectedKey,
    this.onHighlight,
    this.onSelect,
    this.onLog,
    this.onShell,
    this.onForward,
    this.onEdit,
    this.onDelete,
    this.focusNode,
  });

  final KubeResourceType type;

  /// Objek dari store (instans baru tiap isi berubah).
  final List<Map<String, dynamic>> items;

  /// Saringan teks (semua kata harus cocok).
  final String query;

  /// Semua baris mungkin usang (watch tidak berjalan).
  final bool staleAll;

  /// Namespace yang tidak bisa dipantau; barisnya ditandai usang.
  final Set<String?> staleNamespaces;

  /// Kunci ([objectKey]) baris terpilih. Dipegang pemanggil, sehingga pilihan
  /// bertahan saat panel detail dibuka, ditutup, atau berpindah objek.
  final String? selectedKey;

  /// Pilihan dipindah dengan panah atas/bawah (belum dibuka).
  final ValueChanged<String>? onHighlight;

  /// Baris dibuka: klik, atau Enter pada baris terpilih.
  final ValueChanged<Map<String, dynamic>>? onSelect;

  /// `l` pada baris terpilih; null = tipe ini tidak punya log.
  final ValueChanged<Map<String, dynamic>>? onLog;

  /// `s` pada baris terpilih; null = tipe ini bukan pod.
  final ValueChanged<Map<String, dynamic>>? onShell;

  /// `f` pada baris terpilih; null = tipe ini tidak bisa di-port-forward.
  final ValueChanged<Map<String, dynamic>>? onForward;

  /// `e` pada baris terpilih: edit YAML; null = tanpa aksi pengubah.
  final ValueChanged<Map<String, dynamic>>? onEdit;

  /// Ctrl+D pada baris terpilih: buka dialog hapus untuk baris itu saja;
  /// null = tipe ini tidak bisa dihapus.
  final ValueChanged<Map<String, dynamic>>? onDelete;

  /// Fokus keyboard tabel (satu untuk semua baris).
  final FocusNode? focusNode;

  @override
  State<ResourceTable> createState() => _ResourceTableState();
}

class _ResourceTableState extends State<ResourceTable> {
  late List<ResourceColumn> _columns = columnsFor(widget.type);
  int? _sortColumn;
  bool _ascending = true;

  /// Baris terpilih dari luar yang belum digulir ke layar.
  late String? _reveal = widget.selectedKey;

  /// Daftar baris yang sudah dicari untuk [_reveal] tanpa hasil.
  List<Map<String, dynamic>>? _revealTried;

  void _stopReveal() => _reveal = null;

  final _ownFocus = FocusNode(debugLabel: 'kube-table');
  FocusNode get _focus => widget.focusNode ?? _ownFocus;

  /// Teks gabungan per objek untuk saringan (objek berganti instans saat
  /// berubah, jadi cache per instans selalu benar).
  Expando<String> _haystack = Expando();

  List<Map<String, dynamic>>? _rowsFor;
  String? _rowsQuery;
  int? _rowsSort;
  bool? _rowsAsc;
  List<Map<String, dynamic>> _rows = const [];

  /// Pengurut untuk kolom & arah aktif; null = urutan store.
  RowSorter? _sorter;

  final _vertical = ScrollController();
  final _horizontal = ScrollController();
  final _listKey = GlobalKey(debugLabel: 'kube.table');
  int _laidOutCount = -1;

  @override
  void didUpdateWidget(ResourceTable old) {
    super.didUpdateWidget(old);
    if (old.type != widget.type) {
      _columns = columnsFor(widget.type);
      _sortColumn = null;
      _ascending = true;
      _haystack = Expando();
      _sorter = null;
      _rowsFor = null;
    }
    // Saringan berubah: pengguna mencari hal lain, jangan tarik tabelnya.
    if (old.query != widget.query) _reveal = null;
    if (old.selectedKey != widget.selectedKey) {
      _reveal = widget.selectedKey;
      _revealTried = null;
    }
  }

  @override
  void dispose() {
    _vertical.dispose();
    _horizontal.dispose();
    _ownFocus.dispose();
    super.dispose();
  }

  String _hay(Map<String, dynamic> o) => _haystack[o] ??= [
    objectKey(o),
    for (final c in _columns) c.cell(o),
  ].join(' ').toLowerCase();

  List<Map<String, dynamic>> _visible() {
    final items = widget.items;
    final q = widget.query.trim();
    if (identical(items, _rowsFor) &&
        q == _rowsQuery &&
        _sortColumn == _rowsSort &&
        _ascending == _rowsAsc) {
      return _rows;
    }
    var rows = q.isEmpty
        ? items
        : [
            for (final o in items)
              if (matchesAllTokens(_hay(o), q)) o,
          ];
    final sc = _sortColumn;
    final sorter = _sorter;
    if (sorter != null) rows = sorter.sort(rows);
    _rowsFor = items;
    _rowsQuery = q;
    _rowsSort = sc;
    _rowsAsc = _ascending;
    return _rows = rows;
  }

  void _sortBy(int i) {
    setState(() {
      if (_sortColumn == i) {
        _ascending = !_ascending;
      } else {
        _sortColumn = i;
        _ascending = true;
      }
      _sorter = RowSorter(_columns[i], ascending: _ascending);
    });
  }

  // --- Keyboard & gulir ------------------------------------------------------

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    final kb = HardwareKeyboard.instance;
    // Ctrl+D: hanya membuka dialog hapus untuk satu baris terpilih. Tabel
    // hanya menerima tombol saat ia sendiri berfokus, jadi tidak pernah
    // dari kolom teks.
    if (e.logicalKey == LogicalKeyboardKey.keyD &&
        kb.isControlPressed &&
        !kb.isMetaPressed &&
        !kb.isAltPressed &&
        !kb.isShiftPressed &&
        widget.onDelete != null) {
      if (e is! KeyDownEvent) return KeyEventResult.handled;
      final key = widget.selectedKey;
      final row = key == null
          ? null
          : _visible().where((o) => objectKey(o) == key).firstOrNull;
      if (row == null) return KeyEventResult.ignored;
      widget.onDelete!(row);
      return KeyEventResult.handled;
    }
    if (kb.isMetaPressed || kb.isControlPressed || kb.isAltPressed) {
      return KeyEventResult.ignored;
    }
    final step = switch (e.logicalKey) {
      LogicalKeyboardKey.arrowDown => 1,
      LogicalKeyboardKey.arrowUp => -1,
      LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter => 0,
      LogicalKeyboardKey.keyL when widget.onLog != null => 0,
      LogicalKeyboardKey.keyS when widget.onShell != null => 0,
      LogicalKeyboardKey.keyF when widget.onForward != null => 0,
      LogicalKeyboardKey.keyE when widget.onEdit != null => 0,
      _ => null,
    };
    if (step == null) return KeyEventResult.ignored;
    final rows = _visible();
    final key = widget.selectedKey;
    final at = key == null ? -1 : rows.indexWhere((o) => objectKey(o) == key);
    if (step == 0) {
      if (at < 0 || e is! KeyDownEvent) return KeyEventResult.ignored;
      final action = switch (e.logicalKey) {
        LogicalKeyboardKey.keyL => widget.onLog,
        LogicalKeyboardKey.keyS => widget.onShell,
        LogicalKeyboardKey.keyF => widget.onForward,
        LogicalKeyboardKey.keyE => widget.onEdit,
        _ => widget.onSelect,
      };
      action?.call(rows[at]);
    } else if (rows.isNotEmpty) {
      final next = at < 0 ? 0 : (at + step).clamp(0, rows.length - 1);
      widget.onHighlight?.call(objectKey(rows[next]));
    }
    return KeyEventResult.handled;
  }

  /// Gulir seperlunya agar baris terpilih dari luar (panah, relasi, kembali)
  /// terlihat; baris yang sudah terlihat tidak menggeser tabel.
  void _revealSelected(List<Map<String, dynamic>> rows) {
    final key = _reveal;
    if (key == null || identical(rows, _revealTried)) return;
    _revealTried = rows;
    final i = rows.indexWhere((o) => objectKey(o) == key);
    if (i < 0) return; // mungkin datang di halaman LIST berikutnya
    _stopReveal();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_vertical.hasClients) return;
      final p = _vertical.position;
      final top = i * kResourceRowHeight;
      final bottom = top + kResourceRowHeight - p.viewportDimension;
      if (p.pixels > top) {
        _vertical.jumpTo(top);
      } else if (p.pixels < bottom) {
        _vertical.jumpTo(bottom);
      }
    });
  }

  int get _flexColumn {
    final i = _columns.indexWhere((c) => c.title == 'Nama');
    if (i >= 0) return i;
    final p = _columns.indexWhere((c) => c.title == 'Pesan');
    return p >= 0 ? p : 0;
  }

  /// Daftar ber-`itemExtent` tidak menata ulang sliver-nya bila hanya
  /// jumlah baris di LUAR layar yang berubah (anak-anak yang tampil adalah
  /// relayout boundary), sehingga panjang gulir & scrollbar tertinggal —
  /// mis. tetap 500 baris setelah halaman LIST berikutnya datang. Tandai
  /// sliver-nya perlu ditata ulang setiap jumlah baris berubah.
  void _relayoutIfCountChanged(int count) {
    if (count == _laidOutCount) return;
    _laidOutCount = count;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final root = _listKey.currentContext?.findRenderObject();
      if (root == null) return;
      void visit(RenderObject r) {
        // Semua sliver (mis. SliverPadding → SliverFixedExtentList):
        // menandai pembungkus saja tidak menata ulang anaknya.
        if (r is RenderSliver) r.markNeedsLayout();
        r.visitChildren(visit);
      }

      visit(root);
    });
  }

  @override
  Widget build(BuildContext context) {
    final rows = _visible();
    _relayoutIfCountChanged(rows.length);
    _revealSelected(rows);
    final statusCol = _columns.indexWhere((c) => c.title == 'Status');
    return Focus(
      focusNode: _focus,
      onKeyEvent: _onKey,
      // Pengguna menyentuh tabel (roda, trackpad, scrollbar, klik): baris
      // yang baru datang tidak lagi menarik gulirannya.
      child: Listener(
        onPointerDown: (_) => _stopReveal(),
        onPointerSignal: (_) => _stopReveal(),
        onPointerPanZoomStart: (_) => _stopReveal(),
        child: LayoutBuilder(
          builder: (context, cons) {
            final widths = _widths(cons.maxWidth);
            final width = widths.fold<double>(_hExtra, (s, w) => s + w);
            final table = SizedBox(
              width: width,
              height: cons.maxHeight,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _header(widths),
                  Expanded(
                    child: rows.isEmpty
                        ? _noMatch()
                        : KeyedSubtree(
                            key: const Key('kube.table'),
                            child: ListView.builder(
                              key: _listKey,
                              controller: _vertical,
                              // Baris terakhir tidak tertutup scrollbar mendatar.
                              padding: EdgeInsets.only(
                                bottom: width > cons.maxWidth ? 12 : 0,
                              ),
                              itemExtent: kResourceRowHeight,
                              itemCount: rows.length,
                              itemBuilder: (context, i) =>
                                  _row(rows[i], i, widths, statusCol),
                            ),
                          ),
                  ),
                ],
              ),
            );
            // Scrollbar vertikal di LUAR gulir mendatar: selalu di tepi kanan
            // yang terlihat, walau tabel lebih lebar daripada panelnya.
            return _scrollbar(
              key: const Key('kube.table.vbar'),
              controller: _vertical,
              axis: Axis.vertical,
              visible: rows.isNotEmpty,
              padding: const EdgeInsets.only(top: _headerHeight),
              child: _scrollbar(
                controller: _horizontal,
                axis: Axis.horizontal,
                visible: width > cons.maxWidth,
                child: ScrollConfiguration(
                  behavior: ScrollConfiguration.of(context)
                      .copyWith(scrollbars: false),
                  child: SingleChildScrollView(
                    key: const Key('kube.table.h'),
                    controller: _horizontal,
                    scrollDirection: Axis.horizontal,
                    child: table,
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _scrollbar({
    Key? key,
    required ScrollController controller,
    required Axis axis,
    required bool visible,
    EdgeInsets padding = EdgeInsets.zero,
    required Widget child,
  }) => RawScrollbar(
    key: key,
    controller: controller,
    thumbVisibility: visible,
    interactive: visible,
    notificationPredicate: (n) => n.metrics.axis == axis,
    padding: padding,
    thickness: 7,
    radius: const Radius.circular(4),
    crossAxisMargin: 2,
    minThumbLength: 28,
    thumbColor: AppTheme.textFaint.withValues(alpha: 0.6),
    child: child,
  );

  /// Lebar kolom untuk ruang [available]. Longgar: kolom lentur mengambil
  /// sisanya. Sempit: kolom panjang menyusut bertahap sampai batas wajar;
  /// bila tetap tidak muat, tabel bergulir mendatar.
  List<double> _widths(double available) {
    final widths = [for (final c in _columns) c.width];
    var missing = widths.fold<double>(_hExtra, (s, w) => s + w) - available;
    if (missing <= 0) {
      widths[_flexColumn] -= missing;
      return widths;
    }
    for (final minimums in _shrinkTiers) {
      final slack = [
        for (var i = 0; i < widths.length; i++)
          math.max(0.0, widths[i] - (minimums[_columns[i].title] ?? widths[i])),
      ];
      final total = slack.fold<double>(0, (s, w) => s + w);
      if (total <= 0) continue;
      final take = math.min(missing, total);
      for (var i = 0; i < widths.length; i++) {
        widths[i] -= slack[i] * take / total;
      }
      missing -= take;
      if (missing <= 0) break;
    }
    return widths;
  }

  Widget _noMatch() => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Text(
        'Tidak ada ${widget.type.plural} yang cocok dengan saringan.',
        style: TextStyle(color: AppTheme.textMuted, fontSize: 13),
      ),
    ),
  );

  Widget _header(List<double> widths) {
    return Container(
      height: _headerHeight,
      padding: const EdgeInsets.only(left: _hPad + 6, right: _hPad),
      decoration: BoxDecoration(
        color: AppTheme.surface,
        border: Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      child: Row(
        children: [
          for (var i = 0; i < _columns.length; i++)
            SizedBox(
              width: widths[i],
              child: InkWell(
                onTap: () => _sortBy(i),
                child: Padding(
                  padding: const EdgeInsets.only(right: 10),
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          _columns[i].title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: _sortColumn == i
                                ? AppTheme.textPrimary
                                : AppTheme.textMuted,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 0.2,
                          ),
                        ),
                      ),
                      if (_sortColumn == i) ...[
                        const SizedBox(width: 3),
                        Icon(
                          _ascending
                              ? Icons.arrow_upward_rounded
                              : Icons.arrow_downward_rounded,
                          size: 12,
                          color: AppTheme.accent,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _row(
    Map<String, dynamic> o,
    int index,
    List<double> widths,
    int statusCol,
  ) {
    final key = objectKey(o);
    final selected = key == widget.selectedKey;
    final stale =
        widget.staleAll || widget.staleNamespaces.contains(_namespaceOf(o));
    final status = statusOf(widget.type, o);
    final textColor = stale ? AppTheme.textFaint : AppTheme.textPrimary;
    final mutedColor = stale ? AppTheme.textFaint : AppTheme.textMuted;
    final bar = switch (status.severity) {
      RowSeverity.error ||
      RowSeverity.warning => severityColor(status.severity),
      _ => Colors.transparent,
    };
    final cells = <Widget>[];
    for (var i = 0; i < _columns.length; i++) {
      final col = _columns[i];
      final text = col.cell(o);
      Widget cell;
      if (i == statusCol) {
        final c = stale ? AppTheme.textFaint : severityColor(status.severity);
        cell = Row(
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(color: c, shape: BoxShape.circle),
            ),
            const SizedBox(width: 7),
            Flexible(
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: c,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        );
      } else {
        final isName = col.title == 'Nama';
        cell = Text(
          text,
          key: isName ? const ValueKey('kube.cell.name') : null,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: isName ? textColor : mutedColor,
            fontSize: 12.5,
            fontWeight: isName ? FontWeight.w500 : FontWeight.w400,
          ),
        );
      }
      cells.add(
        SizedBox(
          width: widths[i],
          child: Padding(
            padding: const EdgeInsets.only(right: 10),
            child: cell,
          ),
        ),
      );
    }
    return Material(
      color: selected
          ? AppTheme.accentSoft
          : index.isOdd
          ? AppTheme.surface.withValues(alpha: 0.55)
          : Colors.transparent,
      child: InkWell(
        // Fokus dipegang tabel, bukan tiap baris.
        canRequestFocus: false,
        onTap: () {
          _focus.requestFocus();
          widget.onSelect?.call(o);
        },
        child: Row(
          children: [
            Container(width: 3, color: bar),
            const SizedBox(width: _hPad + 3),
            ...cells,
          ],
        ),
      ),
    );
  }
}
