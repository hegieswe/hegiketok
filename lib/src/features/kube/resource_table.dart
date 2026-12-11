import 'dart:math' as math;

import 'package:flutter/rendering.dart' show RenderSliver;
import 'package:material_ui/material_ui.dart';

import '../../kube/kube_client.dart';
import '../../kube/resource_columns.dart';
import '../../theme/app_theme.dart';
import '../../util/search.dart';

/// Tinggi tetap satu baris tabel (ListView `itemExtent`).
const kResourceRowHeight = 30.0;
const _headerHeight = 34.0;
const _hPad = 14.0;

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

/// Bandingkan secara "alami": deret angka dibandingkan sebagai bilangan
/// (`pod-2` < `pod-10`, `3` < `14`), sisanya tanpa peduli huruf besar.
int naturalCompare(String a, String b) {
  var i = 0, j = 0;
  while (i < a.length && j < b.length) {
    final ca = a.codeUnitAt(i), cb = b.codeUnitAt(j);
    final da = ca >= 48 && ca <= 57, db = cb >= 48 && cb <= 57;
    if (da && db) {
      var ei = i, ej = j;
      while (ei < a.length && _isDigit(a.codeUnitAt(ei))) {
        ei++;
      }
      while (ej < b.length && _isDigit(b.codeUnitAt(ej))) {
        ej++;
      }
      final na = BigInt.parse(a.substring(i, ei));
      final nb = BigInt.parse(b.substring(j, ej));
      final c = na.compareTo(nb);
      if (c != 0) return c;
      i = ei;
      j = ej;
      continue;
    }
    final la = String.fromCharCode(ca).toLowerCase();
    final lb = String.fromCharCode(cb).toLowerCase();
    final c = la.compareTo(lb);
    if (c != 0) return c;
    i++;
    j++;
  }
  return (a.length - i).compareTo(b.length - j);
}

bool _isDigit(int c) => c >= 48 && c <= 57;

final _ageRe = RegExp(r'^(?:(\d+)d)?(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?$');

/// Detik dari teks umur `3d` / `2h5m` / `40s`; null bila bukan umur.
int? parseAge(String s) {
  if (s.isEmpty) return null;
  final m = _ageRe.firstMatch(s);
  if (m == null) return null;
  int g(int i) => int.tryParse(m[i] ?? '') ?? 0;
  return g(1) * 86400 + g(2) * 3600 + g(3) * 60 + g(4);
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
    this.onSelect,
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

  final ValueChanged<Map<String, dynamic>>? onSelect;

  @override
  State<ResourceTable> createState() => _ResourceTableState();
}

class _ResourceTableState extends State<ResourceTable> {
  late List<ResourceColumn> _columns = columnsFor(widget.type);
  int? _sortColumn;
  bool _ascending = true;
  String? _selectedKey;

  /// Teks gabungan per objek untuk saringan (objek berganti instans saat
  /// berubah, jadi cache per instans selalu benar).
  Expando<String> _haystack = Expando();

  List<Map<String, dynamic>>? _rowsFor;
  String? _rowsQuery;
  int? _rowsSort;
  bool? _rowsAsc;
  List<Map<String, dynamic>> _rows = const [];

  final _listKey = GlobalKey(debugLabel: 'kube.table');
  int _laidOutCount = -1;

  @override
  void didUpdateWidget(ResourceTable old) {
    super.didUpdateWidget(old);
    if (old.type != widget.type) {
      _columns = columnsFor(widget.type);
      _sortColumn = null;
      _ascending = true;
      _selectedKey = null;
      _haystack = Expando();
      _rowsFor = null;
    }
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
    if (sc != null && sc < _columns.length) {
      rows = _sorted(rows, _columns[sc]);
    }
    _rowsFor = items;
    _rowsQuery = q;
    _rowsSort = sc;
    _rowsAsc = _ascending;
    return _rows = rows;
  }

  List<Map<String, dynamic>> _sorted(
    List<Map<String, dynamic>> rows,
    ResourceColumn col,
  ) {
    final isAge = col.title == 'Umur' || col.title == 'Terakhir';
    final keyed = [
      for (var i = 0; i < rows.length; i++) (col.cell(rows[i]), i, rows[i]),
    ];
    int cmp(
      (String, int, Map<String, dynamic>) a,
      (String, int, Map<String, dynamic>) b,
    ) {
      int c;
      if (isAge) {
        // Kosong selalu di akhir urutan naik.
        final x = parseAge(a.$1) ?? 1 << 62;
        final y = parseAge(b.$1) ?? 1 << 62;
        c = x.compareTo(y);
      } else {
        c = naturalCompare(a.$1, b.$1);
      }
      if (!_ascending) c = -c;
      // Stabil: urutan store (nama, namespace) sebagai pemecah seri.
      return c != 0 ? c : a.$2.compareTo(b.$2);
    }

    keyed.sort(cmp);
    return [for (final k in keyed) k.$3];
  }

  void _sortBy(int i) {
    setState(() {
      if (_sortColumn == i) {
        _ascending = !_ascending;
      } else {
        _sortColumn = i;
        _ascending = true;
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
    final statusCol = _columns.indexWhere((c) => c.title == 'Status');
    return LayoutBuilder(
      builder: (context, cons) {
        final base =
            _columns.fold<double>(0, (s, c) => s + c.width) + _hPad * 2 + 6;
        final width = math.max(cons.maxWidth, base);
        final extra = width - base;
        final flex = _flexColumn;
        final widths = [
          for (var i = 0; i < _columns.length; i++)
            _columns[i].width + (i == flex ? extra : 0),
        ];
        final table = SizedBox(
          width: width,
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
        if (width <= cons.maxWidth) return table;
        return SingleChildScrollView(
          key: const Key('kube.table.h'),
          scrollDirection: Axis.horizontal,
          child: SizedBox(height: cons.maxHeight, child: table),
        );
      },
    );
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
    final selected = key == _selectedKey;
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
        onTap: () {
          setState(() => _selectedKey = key);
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
