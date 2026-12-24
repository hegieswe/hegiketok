// Bagian dialog aksi bersama (scale, rollback, rencana drain, debug):
// kepala, kaki dengan tombol yang mengikuti izin, pita, dan catatan.
import 'package:material_ui/material_ui.dart';

import '../../kube/action_runner.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';

/// Kepala dialog aksi workload: ikon, judul, dan objeknya.
class DialogHeader extends StatelessWidget {
  const DialogHeader({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  final IconData icon;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.fromLTRB(20, 14, 16, 12),
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: AppTheme.border)),
    ),
    child: Row(
      children: [
        Icon(icon, size: 20, color: AppTheme.accent),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: AppTheme.textPrimary,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

/// Kaki dialog aksi workload: status, Batal, dan tombol aksinya.
class DialogFooter extends StatelessWidget {
  const DialogFooter({
    super.key,
    this.status,
    required this.cancelKey,
    required this.onCancel,
    required this.submitKey,
    required this.submitLabel,
    required this.onSubmit,
    this.danger = false,
    this.runner,
    this.probe,
  });

  final String? status;
  final Key cancelKey;
  final VoidCallback? onCancel;
  final Key submitKey;
  final String submitLabel;
  final VoidCallback? onSubmit;

  /// Aksi destruktif: tombol merah.
  final bool danger;

  /// Bila keduanya ada: tombol aksi nonaktif dengan alasannya selama
  /// [ActionRunner.blockedReason] untuk [probe] tidak null (tingkat
  /// perlindungan dinaikkan, mode hanya-baca global, sambungan putus) selagi
  /// dialog terbuka.
  final ActionRunner? runner;
  final KubeActionSpec Function()? probe;

  @override
  Widget build(BuildContext context) {
    final r = runner, p = probe;
    if (r == null || p == null) return _bar(null);
    return ListenableBuilder(
      listenable: r.decisionChanges,
      builder: (_, _) => _bar(status == null ? r.blockedReason(p()) : null),
    );
  }

  Widget _bar(String? blocked) => Container(
    padding: const EdgeInsets.fromLTRB(20, 10, 16, 12),
    decoration: BoxDecoration(
      border: Border(top: BorderSide(color: AppTheme.border)),
    ),
    child: Row(
      children: [
        Expanded(
          child: Text(
            status ??
                (blocked == null
                    ? 'Esc untuk menutup'
                    : 'Tidak bisa dijalankan: $blocked'),
            key: switch (submitKey) {
              ValueKey<String>(:final value) => Key('$value.status'),
              _ => null,
            },
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: blocked == null ? AppTheme.textFaint : AppTheme.warning,
              fontSize: 11.5,
            ),
          ),
        ),
        TextButton(
          key: cancelKey,
          onPressed: onCancel,
          style: withFocusRing(const ButtonStyle()),
          child: Text('Batal', style: TextStyle(color: AppTheme.textMuted)),
        ),
        const SizedBox(width: 8),
        FilledButton(
          key: submitKey,
          onPressed: blocked == null ? onSubmit : null,
          style: withFocusRing(
            danger
                ? FilledButton.styleFrom(
                    backgroundColor: AppTheme.danger,
                    foregroundColor: AppTheme.onAccent,
                  )
                : const ButtonStyle(),
          ),
          child: Text(submitLabel),
        ),
      ],
    ),
  );
}

/// Pita keterangan selebar dialog, di bawah kepalanya.
class WorkloadBand extends StatelessWidget {
  const WorkloadBand({
    super.key,
    required this.color,
    required this.icon,
    required this.text,
    this.title,
  });

  final Color color;
  final IconData icon;
  final String text;
  final String? title;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.10),
      border: Border(bottom: BorderSide(color: color.withValues(alpha: 0.3))),
    ),
    child: _noteRow(color, icon, text, title),
  );
}

/// Catatan berbingkai di dalam isi dialog.
class WorkloadNote extends StatelessWidget {
  const WorkloadNote({
    super.key,
    required this.color,
    required this.icon,
    required this.text,
  });

  final Color color;
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.08),
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      border: Border.all(color: color.withValues(alpha: 0.35)),
    ),
    child: _noteRow(color, icon, text, null),
  );
}

Widget _noteRow(Color color, IconData icon, String text, String? title) => Row(
  crossAxisAlignment: CrossAxisAlignment.start,
  children: [
    Padding(
      padding: const EdgeInsets.only(top: 1),
      child: Icon(icon, size: 15, color: color),
    ),
    const SizedBox(width: 8),
    Expanded(
      child: Text.rich(
        TextSpan(
          children: [
            if (title != null)
              TextSpan(
                text: '$title. ',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            TextSpan(text: text),
          ],
        ),
        style: TextStyle(
          color: AppTheme.textPrimary,
          fontSize: 12,
          height: 1.35,
        ),
      ),
    ),
  ],
);
