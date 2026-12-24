// Tampilan diff baris bersama: editor YAML, dialog aksi, dan rollback.
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../kube/line_diff.dart';
import '../../theme/app_theme.dart';

const _mono = 'Menlo';

/// Diff baris yang mudah dibaca: hanya bagian yang berubah dengan tiga baris
/// konteks, nomor baris lama dan baru, dan warna tambah/hapus. Digulir.
/// [maxHeight] null = mengisi tempat yang ada.
class DiffView extends StatefulWidget {
  const DiffView({super.key, required this.lines, this.maxHeight});

  final List<DiffLine> lines;
  final double? maxHeight;

  @override
  State<DiffView> createState() => _DiffViewState();
}

class _DiffViewState extends State<DiffView> {
  final _scroll = ScrollController();
  late List<DiffLine> _rows = withContext(widget.lines);

  @override
  void didUpdateWidget(DiffView old) {
    super.didUpdateWidget(old);
    if (!identical(old.lines, widget.lines)) _rows = withContext(widget.lines);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final lines = widget.lines;
    final maxHeight = widget.maxHeight;
    final rows = _rows;
    final added = lines.where((l) => l.kind == DiffKind.added).length;
    final removed = lines.where((l) => l.kind == DiffKind.removed).length;
    final digits = '${math.max(lines.length, 1)}'.length;
    final numWidth = 8.0 * math.max(digits, 2) + 6;
    final list = ListView.builder(
      key: const Key('kube.diff.list'),
      controller: _scroll,
      padding: const EdgeInsets.symmetric(vertical: 6),
      itemCount: rows.length,
      itemBuilder: (_, i) => _row(rows[i], numWidth),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: maxHeight == null ? MainAxisSize.max : MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: '+$added',
                  style: TextStyle(color: AppTheme.success),
                ),
                const TextSpan(text: '  '),
                TextSpan(
                  text: '−$removed',
                  style: TextStyle(color: AppTheme.danger),
                ),
                TextSpan(
                  text: '  baris',
                  style: TextStyle(color: AppTheme.textMuted),
                ),
              ],
            ),
            style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600),
          ),
        ),
        if (maxHeight == null)
          Expanded(child: _frame(list))
        else
          // Tinggi pasti, bukan shrink-wrap: dialog mengukur isinya secara
          // intrinsik, yang tidak didukung daftar malas.
          SizedBox(
            height: math.min(maxHeight, rows.length * 17.0 + 14),
            child: _frame(list),
          ),
      ],
    );
  }

  Widget _frame(Widget child) => Container(
    decoration: BoxDecoration(
      color: AppTheme.surfaceInput,
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      border: Border.all(color: AppTheme.border),
    ),
    clipBehavior: Clip.antiAlias,
    child: Scrollbar(controller: _scroll, child: child),
  );

  Widget _row(DiffLine l, double numWidth) {
    final style = TextStyle(
      fontFamily: _mono,
      fontSize: 11.5,
      height: 1.45,
      color: AppTheme.textPrimary,
    );
    final faint = style.copyWith(color: AppTheme.textFaint);
    if (l.kind == DiffKind.gap) {
      return Container(
        color: AppTheme.border.withValues(alpha: 0.25),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
        child: Text(
          '··· ${l.skipped} baris sama ···',
          style: faint.copyWith(fontStyle: FontStyle.italic),
        ),
      );
    }
    final (bg, sign, signColor) = switch (l.kind) {
      DiffKind.added => (
        AppTheme.success.withValues(alpha: 0.12),
        '+',
        AppTheme.success,
      ),
      DiffKind.removed => (
        AppTheme.danger.withValues(alpha: 0.12),
        '−',
        AppTheme.danger,
      ),
      _ => (Colors.transparent, ' ', AppTheme.textFaint),
    };
    return Container(
      color: bg,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: numWidth,
            child: Text(
              '${l.oldLine ?? ''}',
              textAlign: TextAlign.right,
              style: faint,
            ),
          ),
          SizedBox(
            width: numWidth,
            child: Text(
              '${l.newLine ?? ''}',
              textAlign: TextAlign.right,
              style: faint,
            ),
          ),
          SizedBox(
            width: 18,
            child: Text(
              sign,
              textAlign: TextAlign.center,
              style: style.copyWith(
                color: signColor,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          Expanded(child: Text(l.text, style: style)),
        ],
      ),
    );
  }
}
