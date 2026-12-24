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
/// tanpa dialog (dialog ketik nama untuk aksi pengubah terpisah). Batal →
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

  Widget _facts() => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    decoration: BoxDecoration(
      color: AppTheme.danger.withValues(alpha: 0.08),
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      border: Border.all(color: AppTheme.danger.withValues(alpha: 0.5)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _row('Cluster', cluster),
        for (final line in target.split('\n'))
          switch (line.indexOf(': ')) {
            -1 => _row('', line),
            final at => _row(
              line.substring(0, at),
              line.substring(at + 2),
            ),
          },
      ],
    ),
  );

  Widget _row(String label, String value) => Padding(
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
          child: Text(
            value,
            style: TextStyle(
              color: AppTheme.textPrimary,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    ),
  );
}
