import 'package:material_ui/material_ui.dart';

import '../../kube/kubeconfig.dart';
import '../../kube/protection.dart';
import '../../theme/app_theme.dart';
import 'cluster_settings_dialog.dart';
import 'kube_home.dart' show KubeBadge;

/// Tab untuk konteks ini masih memakai konfigurasi [old], sedangkan
/// kubeconfig kini berisi [current]. true = sambungkan ulang tab itu,
/// false = tampilkan tab lama apa adanya, null = batal.
///
/// Hanya alamat server yang disebut; kredensial yang berbeda tidak pernah
/// ditampilkan.
Future<bool?> showStaleClusterDialog(
  BuildContext context, {
  required KubeContext old,
  required KubeContext current,
  required ProtectionLevel protection,
}) {
  final before = kubeServerLabel(old.cluster.server);
  final after = kubeServerLabel(current.cluster.server);
  return showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(
        'Konfigurasi "${current.name}" sudah berubah',
        style: TextStyle(color: AppTheme.textPrimary, fontSize: 16),
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              before == after
                  ? 'Tab yang terbuka masih memakai konfigurasi lama. Alamat '
                        'servernya sama ($after), tetapi kredensial atau '
                        'pengaturan koneksinya berbeda.'
                  : 'Tab yang terbuka masih memakai server $before, sedangkan '
                        'kubeconfig kini menunjuk ke $after.',
              style: TextStyle(color: AppTheme.textMuted, fontSize: 13),
            ),
            const SizedBox(height: 14),
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              children: [
                Text(
                  'Perlindungan setelah disambungkan ulang:',
                  style: TextStyle(color: AppTheme.textMuted, fontSize: 12.5),
                ),
                KubeBadge(
                  protection.label,
                  color: protectionColor(protection),
                  icon: protectionIcon(protection),
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.pop(context, false),
          child: Text(
            'Tampilkan tab lama',
            style: TextStyle(color: AppTheme.textMuted),
          ),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          style: FilledButton.styleFrom(
            backgroundColor: AppTheme.accent,
            foregroundColor: AppTheme.onAccent,
          ),
          child: const Text('Sambungkan ulang'),
        ),
      ],
    ),
  );
}
