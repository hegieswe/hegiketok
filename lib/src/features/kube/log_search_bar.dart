// Bilah cari di bawah bilah alat log: satu baris, tidak menutupi log.
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import 'log_dock_item.dart';
import 'log_list.dart';

class LogSearchBar extends StatelessWidget {
  const LogSearchBar({super.key, required this.item, required this.onStep});

  static const height = 32.0;

  final LogDockItem item;

  /// 1 = berikutnya, -1 = sebelumnya.
  final void Function(int dir) onStep;

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is KeyUpEvent ||
        (e.logicalKey != LogicalKeyboardKey.enter &&
            e.logicalKey != LogicalKeyboardKey.numpadEnter)) {
      return KeyEventResult.ignored;
    }
    // Enter untuk metode masukan (mis. Jepang), bukan untuk mencari.
    final composing = item.searchText.value.composing;
    if (composing.isValid && !composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    onStep(HardwareKeyboard.instance.isShiftPressed ? -1 : 1);
    return KeyEventResult.handled;
  }

  static String _label(LogFound f) {
    if (f.error case final e?) return e;
    if (f.scanning) {
      return '${f.index > 0 ? '${logCount(f.index)} dari ' : ''}'
          '${logCount(f.count)}+ · masih mencari';
    }
    if (f.count == 0) return 'Tidak ada';
    return f.index > 0
        ? '${logCount(f.index)} dari ${logCount(f.count)}'
        : '${logCount(f.count)} baris';
  }

  @override
  Widget build(BuildContext context) => TextFieldTapRegion(
    // Tombolnya bagian dari kolom: mengkliknya tidak melepas fokus kolom.
    child: Container(
      height: height,
      padding: const EdgeInsets.fromLTRB(12, 0, 8, 0),
      decoration: BoxDecoration(
        color: AppTheme.surface,
        border: Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      child: Row(
        children: [
          Icon(
            Icons.manage_search_rounded,
            size: 16,
            color: AppTheme.textMuted,
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onKeyEvent: _onKey,
              child: TextField(
                key: const Key('kube.log.search.field'),
                controller: item.searchText,
                focusNode: item.searchFocus,
                style: TextStyle(color: AppTheme.textPrimary, fontSize: 13),
                cursorColor: AppTheme.accent,
                decoration: InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                  contentPadding: EdgeInsets.zero,
                  hintText: 'Cari di baris yang tampil…',
                  hintStyle: TextStyle(color: AppTheme.textFaint, fontSize: 13),
                ),
              ),
            ),
          ),
          ValueListenableBuilder(
            valueListenable: item.found,
            builder: (context, f, _) {
              if (f == null) return const SizedBox();
              final label = _label(f);
              return ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 230),
                child: Tooltip(
                  message:
                      f.error ?? 'Dihitung per baris, di baris yang tampil',
                  child: Text(
                    label,
                    key: const Key('kube.log.search.count'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: f.error != null
                          ? AppTheme.danger
                          : f.scanning
                          ? readableColor(AppTheme.warning, [
                              AppTheme.surface,
                            ], AppTheme.current)
                          : AppTheme.textMuted,
                      fontSize: 11.5,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              );
            },
          ),
          const SizedBox(width: 6),
          Tooltip(
            message: 'Cari dengan ekspresi reguler',
            child: InkWell(
              key: const Key('kube.log.search.regex'),
              canRequestFocus: false,
              borderRadius: BorderRadius.circular(AppTheme.rSm - 2),
              onTap: item.toggleSearchRegex,
              child: Container(
                width: 26,
                height: 24,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: item.searchRegex ? AppTheme.accentSoft : null,
                  borderRadius: BorderRadius.circular(AppTheme.rSm - 2),
                ),
                child: Text(
                  '.*',
                  style: TextStyle(
                    color: item.searchRegex
                        ? AppTheme.accent
                        : AppTheme.textMuted,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
          for (final (id, icon, tip, tap) in [
            (
              'prev',
              Icons.keyboard_arrow_up_rounded,
              'Sebelumnya (⇧⏎)',
              () => onStep(-1),
            ),
            (
              'next',
              Icons.keyboard_arrow_down_rounded,
              'Berikutnya (⏎)',
              () => onStep(1),
            ),
            ('close', Icons.close_rounded, 'Tutup (Esc)', item.closeSearch),
          ])
            GhostIconButton(
              key: Key('kube.log.search.$id'),
              icon: icon,
              size: 16,
              tooltip: tip,
              onTap: tap,
            ),
        ],
      ),
    ),
  );
}
