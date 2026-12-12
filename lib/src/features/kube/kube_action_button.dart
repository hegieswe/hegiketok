// Tombol aksi bersama untuk log, shell, dan port-forward.
import 'package:material_ui/material_ui.dart';

import '../../theme/app_theme.dart';

/// Tombol aksi di panel detail. Yang tidak boleh tetap terlihat, nonaktif,
/// dengan [deniedReason] sebagai penjelasan.
///
/// [canRecheck]: penolakannya dari RBAC dan bisa berubah kapan saja, jadi
/// [onTap] tetap dipanggil dan harus memeriksanya lagi.
class KubeActionButton extends StatefulWidget {
  const KubeActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.deniedReason,
    this.canRecheck = false,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;
  final String? deniedReason;
  final bool canRecheck;

  @override
  State<KubeActionButton> createState() => _KubeActionButtonState();
}

class _KubeActionButtonState extends State<KubeActionButton> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final KubeActionButton(
      :icon,
      :label,
      :tooltip,
      :onTap,
      :deniedReason,
      :canRecheck,
    ) = widget;
    final denied = deniedReason != null;
    final enabled = !denied || canRecheck;
    final color = denied ? AppTheme.textFaint : AppTheme.textPrimary;
    return Tooltip(
      message: !denied
          ? tooltip
          : canRecheck
          ? '$deniedReason\nKlik untuk memeriksa izinnya lagi.'
          : deniedReason,
      child: Semantics(
        button: true,
        enabled: enabled,
        child: Material(
          color: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppTheme.rSm),
            side: _focused
                ? BorderSide(
                    color: AppTheme.textPrimary,
                    width: 2,
                    strokeAlign: BorderSide.strokeAlignOutside,
                  )
                : BorderSide(color: AppTheme.border),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(AppTheme.rSm),
            mouseCursor: enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.forbidden,
            onTap: enabled ? onTap : null,
            onFocusChange: (v) => setState(() => _focused = v),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    denied ? Icons.lock_outline_rounded : icon,
                    size: 14,
                    color: denied ? color : AppTheme.textMuted,
                  ),
                  const SizedBox(width: 6),
                  Text(label, style: TextStyle(color: color, fontSize: 12)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
