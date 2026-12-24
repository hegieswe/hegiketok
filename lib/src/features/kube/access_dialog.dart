// Konfirmasi satu klik untuk akses interaktif (spec 7.2): shell,
// port-forward, dan terminal kubectl di cluster Produksi.
import 'package:material_ui/material_ui.dart';

import '../../kube/protection.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';

/// Tanyakan [d] bila perlu. [cluster] dan [target] selalu ditampilkan utuh,
/// karena persetujuannya hanya untuk itu. [target]: satu baris `Label: nilai`
/// per bagian, mis. `Namespace: shop\nPod: api-0`.
///
/// [note]: akibatnya, bila tidak jelas dengan sendirinya.
///
/// [Allowed] → [Clicked] tanpa dialog. [Denied] dan [NeedsTypedName] → null
/// tanpa dialog: aksi pengubah (ketik nama, konfirmasi tegas) memakai
/// `confirmAction` di `action_dialog.dart`. Batal →
/// null. Dipakai sebagai `confirm` untuk `KubeAccess.request`, yang
/// menghitung ulang keputusannya setelah dialog ditutup.
Future<Confirmation?> confirmAccess(
  BuildContext c,
  AccessDecision d, {
  required String cluster,
  required String target,
  String? note,
}) async {
  switch (d) {
    case Allowed():
      return const Clicked();
    case Denied() || NeedsTypedName():
      return null;
    case NeedsClick(:final message):
      final ok = await showDialog<bool>(
        context: c,
        builder: (_) => _AccessDialog(message, cluster, target, note),
      );
      return ok == true ? const Clicked() : null;
  }
}

class _AccessDialog extends StatelessWidget {
  const _AccessDialog(this.message, this.cluster, this.target, this.note);

  final String message;
  final String cluster;
  final String target;
  final String? note;

  @override
  Widget build(BuildContext context) {
    void answer(bool ok) {
      // Klik kedua selagi dialog memudar tidak boleh menutup layar di bawahnya.
      if (ModalRoute.of(context)?.isCurrent ?? false) {
        Navigator.pop(context, ok);
      }
    }

    return AlertDialog(
      key: const Key('kube.access.dialog'),
      scrollable: true,
      title: Row(
        children: [
          Icon(Icons.warning_amber_rounded, size: 20, color: AppTheme.danger),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: TextStyle(color: AppTheme.textPrimary, fontSize: 16),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _facts(),
            if (note case final note?) ...[
              const SizedBox(height: 10),
              Text(
                note,
                style: TextStyle(color: AppTheme.textPrimary, fontSize: 12.5),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          autofocus: true, // Enter tak sengaja = tidak dibuka
          onPressed: () => answer(false),
          style: withFocusRing(const ButtonStyle()),
          child: Text('Batal', style: TextStyle(color: AppTheme.textMuted)),
        ),
        FilledButton(
          key: const Key('kube.access.confirm'),
          onPressed: () => answer(true),
          style: withFocusRing(
            FilledButton.styleFrom(
              backgroundColor: AppTheme.danger,
              foregroundColor: AppTheme.onAccent,
            ),
          ),
          child: const Text('Buka'),
        ),
      ],
    );
  }

  Widget _facts() => AccessFacts(
    cluster: cluster,
    color: AppTheme.danger,
    rows: [
      for (final line in target.split('\n'))
        switch (line.indexOf(': ')) {
          -1 => ('', line),
          final at => (line.substring(0, at), line.substring(at + 2)),
        },
    ],
  );
}

/// Kotak fakta di dialog izin dan dialog aksi: cluster (dengan tanda
/// Produksi bila [production]) lalu [rows] (`(label, nilai)`), selalu utuh.
class AccessFacts extends StatelessWidget {
  const AccessFacts({
    super.key,
    required this.cluster,
    required this.rows,
    required this.color,
    this.production = false,
  });

  final String cluster;
  final List<(String, String)> rows;

  /// Warna bingkai dan latarnya.
  final Color color;
  final bool production;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.08),
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      border: Border.all(color: color.withValues(alpha: 0.5)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _row(
          'Cluster',
          cluster,
          mark: production
              ? Padding(
                  key: const Key('kube.action.production'),
                  padding: const EdgeInsets.only(left: 8),
                  child: Pill(
                    ProtectionLevel.production.label,
                    color: AppTheme.danger,
                    icon: Icons.shield_outlined,
                  ),
                )
              : null,
        ),
        for (final (label, value) in rows) _row(label, value),
      ],
    ),
  );

  Widget _row(String label, String value, {Widget? mark}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 3),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 88,
          child: Text(
            label,
            style: TextStyle(color: AppTheme.textMuted, fontSize: 12.5),
          ),
        ),
        Expanded(
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                value,
                style: TextStyle(
                  color: AppTheme.textPrimary,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              ?mark,
            ],
          ),
        ),
      ],
    ),
  );
}
