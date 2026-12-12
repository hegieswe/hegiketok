import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../kube/protection.dart';
import '../../theme/app_theme.dart';
import 'cluster_settings_dialog.dart' show protectionColor, protectionIcon;

/// Teks di atas latar merah Produksi: gelap di tema gelap (merahnya terang),
/// putih di tema terang (merahnya pekat) — kontras tetap terbaca.
Color onDanger() =>
    AppTheme.current.isDark ? const Color(0xFF1B0B0D) : Colors.white;

/// Pita tingkat perlindungan di atas tab cluster (spec §7.2):
/// - Produksi: pita merah pejal (bersama bingkai merah di seluruh tab).
/// - Hanya-baca: pita tint biru.
/// - Mode hanya-baca global: pita tint kuning.
/// Hati-hati tanpa mode global tidak punya pita ([needed] false).
class ProtectionBanner extends StatelessWidget {
  const ProtectionBanner({
    super.key,
    required this.level,
    required this.contextName,
    this.globalReadOnly = false,
    this.suggested = false,
    this.serverChanged = false,
    this.ignoredApiAddress = false,
    this.onOpenSettings,
  });

  final ProtectionLevel level;
  final String contextName;
  final bool globalReadOnly;

  /// Tingkat hanya saran otomatis (nama mirip produksi), belum ditinjau.
  final bool suggested;

  /// Konteks menunjuk ke server lain daripada saat tingkatnya dipilih; tampil
  /// di semua tingkat, termasuk Hati-hati.
  final bool serverChanged;

  /// Alamat API lewat bastion milik server lama sedang diabaikan.
  final bool ignoredApiAddress;

  /// Buka pengaturan cluster (tombol "Ubah"); null = tanpa tombol.
  final VoidCallback? onOpenSettings;

  static bool needed(
    ProtectionLevel level, {
    required bool globalReadOnly,
    bool serverChanged = false,
  }) => globalReadOnly || serverChanged || level != ProtectionLevel.careful;

  @override
  Widget build(BuildContext context) {
    final prod = level == ProtectionLevel.production;
    final Color bg;
    final Color fg;
    final Color? border;
    final IconData icon;
    final String title;
    String body;
    if (prod) {
      bg = AppTheme.danger;
      fg = onDanger();
      border = null;
      icon = protectionIcon(level);
      title = 'PRODUKSI · $contextName';
      body = globalReadOnly
          ? 'Mode hanya-baca global aktif: aksi pengubah, shell, dan terminal '
                'kubectl dinonaktifkan; port-forward minta konfirmasi.'
          : 'Perubahan harus diketik ulang nama resource/namespace-nya; '
                'shell, port-forward, dan terminal kubectl minta konfirmasi.';
    } else if (level == ProtectionLevel.readOnly) {
      final c = protectionColor(level);
      bg = c.withValues(alpha: 0.14);
      fg = AppTheme.textPrimary;
      border = c.withValues(alpha: 0.35);
      icon = protectionIcon(level);
      title = 'HANYA-BACA · $contextName';
      body = globalReadOnly
          ? 'Mode hanya-baca global juga aktif.'
          : 'Aksi pengubah, shell ke container, dan terminal kubectl '
                'dinonaktifkan untuk cluster ini.';
    } else if (!globalReadOnly) {
      // Hati-hati hanya punya pita bila servernya berubah.
      final c = AppTheme.warning;
      bg = c.withValues(alpha: 0.14);
      fg = AppTheme.textPrimary;
      border = c.withValues(alpha: 0.35);
      icon = Icons.warning_amber_rounded;
      title = 'HATI-HATI · $contextName';
      body = '';
    } else {
      final c = AppTheme.warning;
      bg = c.withValues(alpha: 0.14);
      fg = AppTheme.textPrimary;
      border = c.withValues(alpha: 0.35);
      icon = Icons.lock_outline_rounded;
      title = 'Mode hanya-baca global aktif';
      body =
          'Aksi pengubah, shell, dan terminal kubectl dinonaktifkan di '
          'semua cluster.';
    }
    if (serverChanged) {
      body = [
        'Server konteks ini berbeda dari saat tingkatnya dipilih; tinjau '
            'tingkat perlindungannya.',
        if (ignoredApiAddress)
          'Alamat API lewat bastion yang lama diabaikan sampai ditinjau.',
        if (body.isNotEmpty) body,
      ].join(' ');
    }
    final accent = prod
        ? fg
        : level == ProtectionLevel.readOnly
        ? protectionColor(level)
        : AppTheme.warning;
    return Container(
      key: const Key('kube.banner'),
      height: 34,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      decoration: BoxDecoration(
        color: bg,
        border: border == null
            ? null
            : Border(bottom: BorderSide(color: border)),
      ),
      child: LayoutBuilder(
        builder: (context, c) {
          // Sempit: judul + saran ringkas saja; penjelasan lewat tooltip.
          final narrow = c.maxWidth < 720;
          final row = Row(
            children: [
              Icon(icon, size: 15, color: accent),
              const SizedBox(width: 8),
              // Judul didahulukan; penjelasan mendapat sisanya. Nama yang
              // sangat panjang dipotong di ujung, tidak mendorong tombol.
              Expanded(
                child: LayoutBuilder(
                  builder: (context, room) => Row(
                    children: [
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: math.max(0, room.maxWidth - 10),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: prod ? fg : accent,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: 0.3,
                                ),
                              ),
                            ),
                            if (suggested || serverChanged) ...[
                              const SizedBox(width: 6),
                              Text(
                                serverChanged
                                    ? '(server berubah)'
                                    : c.maxWidth < 1000
                                    ? '(disarankan)'
                                    : '(disarankan dari nama konteks)',
                                maxLines: 1,
                                style: TextStyle(
                                  color: fg.withValues(alpha: 0.85),
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 10),
                      if (!narrow)
                        Expanded(
                          child: Text(
                            body,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: prod ? fg : AppTheme.textMuted,
                              fontSize: 12,
                              fontWeight: prod
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (onOpenSettings != null &&
                  (serverChanged || level != ProtectionLevel.careful))
                KubeInlineButton(
                  label: suggested || serverChanged ? 'Tinjau' : 'Ubah',
                  color: prod ? fg : accent,
                  onTap: onOpenSettings!,
                ),
            ],
          );
          return Tooltip(
            message: [title, if (body.isNotEmpty) body].join('\n'),
            child: row,
          );
        },
      ),
    );
  }
}

/// Tombol ringkas bergaris untuk pita/pemberitahuan (TextButton tema app
/// berlatar sendiri dan tidak terbaca di atas latar berwarna).
class KubeInlineButton extends StatelessWidget {
  const KubeInlineButton({
    super.key,
    required this.label,
    required this.color,
    required this.onTap,
  });

  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppTheme.rSm),
        child: Container(
          height: 24,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppTheme.rSm),
            border: Border.all(color: color.withValues(alpha: 0.7)),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ),
    );
  }
}
