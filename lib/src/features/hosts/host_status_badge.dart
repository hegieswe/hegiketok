import 'package:material_ui/material_ui.dart';

import '../../session/link_state.dart';
import '../../theme/app_theme.dart';

/// Label singkat sebuah keadaan host (dipakai tooltip & pembaca layar).
String hostLinkLabel(HostLink s) => switch (s) {
  HostLink.idle => 'Tidak ada sesi terbuka',
  HostLink.connecting => 'Sedang menyambung…',
  HostLink.connected => 'Tersambung',
  HostLink.failed => 'Gagal tersambung',
};

/// Warna sebuah keadaan host. Menganggur = abu-abu netral (BUKAN merah —
/// merah dicadangkan untuk kegagalan yang benar-benar terjadi).
Color hostLinkColor(HostLink s) => switch (s) {
  HostLink.idle => AppTheme.textFaint,
  HostLink.connecting => AppTheme.warning,
  HostLink.connected => AppTheme.success,
  HostLink.failed => AppTheme.danger,
};

/// Titik status di pojok avatar host.
class HostStatusBadge extends StatelessWidget {
  const HostStatusBadge({super.key, required this.status, this.size = 11});

  final HostLink status;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = hostLinkColor(status);
    final idle = status == HostLink.idle;
    return Tooltip(
      message: hostLinkLabel(status),
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          // Menganggur: cincin kosong, supaya tidak "berteriak" di daftar.
          color: idle ? AppTheme.surface : c,
          shape: BoxShape.circle,
          border: Border.all(
            color: idle ? c : AppTheme.surface,
            width: idle ? 1.5 : 2,
          ),
          boxShadow: status == HostLink.connected
              ? [
                  BoxShadow(
                    color: c.withValues(alpha: 0.6),
                    blurRadius: 5,
                    spreadRadius: 0.5,
                  ),
                ]
              : null,
        ),
      ),
    );
  }
}
