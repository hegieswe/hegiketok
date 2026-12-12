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
/// Tanpa tab yang tersambung ([connectedTab] false) yang berubah adalah isi
/// daftar cluster: tidak ada tab lama untuk ditampilkan, jadi hanya
/// "Sambungkan" atau batal. [fromTab]: diminta lewat "Sambungkan ulang" di
/// tab itu sendiri.
///
/// Hanya alamat server yang disebut; kredensial yang berbeda tidak pernah
/// ditampilkan.
Future<bool?> showStaleClusterDialog(
  BuildContext context, {
  required KubeContext old,
  required KubeContext current,
  required ProtectionLevel protection,
  bool connectedTab = true,
  bool fromTab = false,
}) {
  final before = kubeServerLabel(old.cluster.server);
  final after = kubeServerLabel(current.cluster.server);
  final weaker = [
    if (isUnencrypted(current.cluster) && !isUnencrypted(old.cluster))
      'Koneksinya kini tanpa enkripsi (http): token login dan data cluster bisa '
          'dibaca di jaringan.',
    if (current.cluster.insecureSkipTlsVerify &&
        !old.cluster.insecureSkipTlsVerify)
      'Sertifikat server kini tidak diverifikasi (insecure-skip-tls-verify): '
          'server palsu tidak akan ketahuan.',
  ];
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
              !connectedTab
                  ? before == after
                        ? 'Alamat servernya sama ($after), tetapi pengaturan '
                              'TLS atau proxy-nya berbeda dari yang terakhir '
                              'Anda lihat.'
                        : 'Terakhir terlihat server $before, sedangkan '
                              'kubeconfig kini menunjuk ke $after. '
                              'Kredensial belum dikirim ke sana.'
                  : before == after
                  ? 'Tab yang terbuka masih memakai konfigurasi lama. Alamat '
                        'servernya sama ($after), tetapi kredensial atau '
                        'pengaturan koneksinya berbeda.'
                  : 'Tab yang terbuka masih memakai server $before, sedangkan '
                        'kubeconfig kini menunjuk ke $after.',
              style: TextStyle(color: AppTheme.textMuted, fontSize: 13),
            ),
            for (final text in weaker) ...[
              const SizedBox(height: 10),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.warning_amber_rounded,
                    size: 15,
                    color: AppTheme.warning,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      text,
                      style: TextStyle(color: AppTheme.warning, fontSize: 12.5),
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 14),
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              children: [
                Text(
                  connectedTab
                      ? 'Perlindungan setelah disambungkan ulang:'
                      : 'Perlindungan setelah disambungkan:',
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
            connectedTab && !fromTab ? 'Tampilkan tab lama' : 'Batal',
            style: TextStyle(color: AppTheme.textMuted),
          ),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          style: FilledButton.styleFrom(
            backgroundColor: AppTheme.accent,
            foregroundColor: AppTheme.onAccent,
          ),
          child: Text(connectedTab ? 'Sambungkan ulang' : 'Sambungkan'),
        ),
      ],
    ),
  );
}
