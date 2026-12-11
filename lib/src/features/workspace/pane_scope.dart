import 'package:material_ui/material_ui.dart';

import '../../theme/app_theme.dart';

/// Menandai bahwa widget di bawahnya adalah SATU PANEL dari tampilan split,
/// dan menyediakan aksi panel (tutup, ketik-ke-semua). Bar sesi membaca ini
/// untuk menampilkan kontrol panel di tempat yang semestinya — bukan
/// mengambang menimpa konten.
class PaneScope extends InheritedWidget {
  const PaneScope({
    super.key,
    required this.onClose,
    required this.canSync,
    required this.syncOn,
    required this.onToggleSync,
    required super.child,
  });

  /// Tutup panel ini (panel satunya menjadi tab tunggal).
  final VoidCallback onClose;

  /// true bila kedua panel adalah terminal (syarat ketik-ke-semua).
  final bool canSync;

  /// true bila ketikan sedang disiarkan ke kedua panel.
  final bool syncOn;
  final VoidCallback onToggleSync;

  static PaneScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PaneScope>();

  @override
  bool updateShouldNotify(PaneScope old) =>
      old.syncOn != syncOn || old.canSync != canSync;
}

/// Kontrol panel (ketik-ke-semua + tutup) — kosong bila tidak di dalam split.
class PaneControls extends StatelessWidget {
  const PaneControls({super.key});

  @override
  Widget build(BuildContext context) {
    final pane = PaneScope.maybeOf(context);
    if (pane == null) return const SizedBox.shrink();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (pane.canSync)
          _SyncToggle(on: pane.syncOn, onTap: pane.onToggleSync),
        const SizedBox(width: 2),
        IconButton(
          icon: Icon(Icons.close_rounded, size: 15, color: AppTheme.textMuted),
          tooltip: 'Tutup panel ini',
          visualDensity: VisualDensity.compact,
          constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
          padding: EdgeInsets.zero,
          onPressed: pane.onClose,
        ),
      ],
    );
  }
}

/// Sakelar "ketik ke semua panel". Saat AKTIF tampil mencolok (terisi aksen +
/// label) karena artinya tiap ketikan juga masuk ke panel lain.
class _SyncToggle extends StatelessWidget {
  const _SyncToggle({required this.on, required this.onTap});

  final bool on;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: on
          ? 'Ketikan disiarkan ke kedua panel — klik untuk mematikan'
          : 'Ketik ke semua panel sekaligus',
      child: Material(
        color: on ? AppTheme.accent : Colors.transparent,
        borderRadius: BorderRadius.circular(AppTheme.rPill),
        child: InkWell(
          borderRadius: BorderRadius.circular(AppTheme.rPill),
          onTap: onTap,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: on ? 9 : 6, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.sync_alt_rounded,
                  size: 14,
                  color: on ? AppTheme.onAccent : AppTheme.textMuted,
                ),
                if (on) ...[
                  const SizedBox(width: 5),
                  Text(
                    'Ketik ke semua',
                    style: TextStyle(
                      color: AppTheme.onAccent,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
