import 'package:material_ui/material_ui.dart';

import '../../kube/cluster_settings.dart' show KubeSettingsNotSaved;
import '../../kube/kube_transport.dart'
    show KubeCertificateRefusal, certificateDay, kMacMaxCertificateDays;
import '../../theme/app_theme.dart';
import '../../theme/form_fields.dart';
import 'resource_summary.dart' show kubeToast;

/// Sidik jari dalam dua baris (16 bita per baris), agar mudah dicocokkan.
String fingerprintLines(String fingerprint) {
  final parts = fingerprint.split(':');
  if (parts.length != 32) return fingerprint;
  return '${parts.take(16).join(':')}\n${parts.skip(16).join(':')}';
}

/// Tanya apakah sertifikat API server yang ditolak HANYA karena masa
/// berlakunya di atas 825 hari boleh dipercayai untuk cluster ini. true =
/// "Percayai sertifikat ini"; false/null = batal.
///
/// Hanya dipanggil untuk [KubeCertificateRefusal.pinnable]: rantai ke CA
/// kubeconfig, nama server, dan tanggalnya sudah diperiksa.
Future<bool> showCertificatePinDialog(
  BuildContext context, {
  required String cluster,
  required String server,
  required KubeCertificateRefusal certificate,
}) async {
  assert(certificate.pinnable);
  final ok = await showDialog<bool>(
    context: context,
    builder: (_) => CertificatePinDialog(
      cluster: cluster,
      server: server,
      certificate: certificate,
    ),
  );
  return ok == true;
}

/// Kalimat Indonesia untuk galat menyimpan atau menghapus sematan [e],
/// tanpa awalan Dart seperti "Bad state:".
String pinFailureText(Object e) => switch (e) {
  StateError(:final message) => message,
  KubeSettingsNotSaved() => '$e',
  _ =>
    'penyimpanan app menolak perubahan (${e.runtimeType}). Periksa ruang '
        'disk, lalu coba lagi.',
};

/// Alur lengkap dari panel "Gagal tersambung": dialog, lalu [pin] menyimpan
/// sidik jarinya dan [reconnect] menyambung lagi. Gagal menyimpan dilaporkan
/// dan tidak menyambung. Dialog hanya dibuka bila sertifikatnya ditolak oleh
/// [currentServer] (`kubeServerIdentity` server konteks saat ini).
Future<void> trustCertificateFlow(
  BuildContext context, {
  required String cluster,
  required String server,
  required KubeCertificateRefusal certificate,
  required String currentServer,
  required Future<void> Function(String fingerprint) pin,
  required void Function() reconnect,
}) async {
  if (!certificate.pinnable) return;
  // Sematan hanya untuk server yang menolak sertifikat ini: kubeconfig bisa
  // berubah di antara penolakan dan klik.
  if (certificate.server != currentServer) {
    kubeToast(
      context,
      'Server cluster ini berubah sejak sertifikat itu ditolak. Sambungkan '
      'lagi, lalu tinjau sertifikatnya.',
      duration: const Duration(seconds: 6),
    );
    return;
  }
  final ok = await showCertificatePinDialog(
    context,
    cluster: cluster,
    server: server,
    certificate: certificate,
  );
  if (!ok) return;
  try {
    await pin(certificate.fingerprint);
  } catch (e) {
    if (context.mounted) {
      kubeToast(
        context,
        'Sidik jari sertifikat gagal disimpan: ${pinFailureText(e)}',
        duration: const Duration(seconds: 6),
      );
    }
    return;
  }
  reconnect();
}

class CertificatePinDialog extends StatelessWidget {
  const CertificatePinDialog({
    super.key,
    required this.cluster,
    required this.server,
    required this.certificate,
  });

  final String cluster;
  final String server;
  final KubeCertificateRefusal certificate;

  @override
  Widget build(BuildContext context) {
    final c = certificate;
    final maxHeight = MediaQuery.sizeOf(context).height - 48;
    final serverText = c.host == Uri.tryParse('https://$server')?.host
        ? server
        : '$server (nama diperiksa: ${c.host})';
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 540, maxHeight: maxHeight),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DialogHeader(
              icon: Icons.verified_user_outlined,
              title: 'Percayai sertifikat API server?',
              subtitle: cluster,
              onClose: () => Navigator.of(context).pop(false),
            ),
            Divider(height: 1, color: AppTheme.border),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 16, 24, 18),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'macOS menolak sertifikat ini hanya karena berlaku '
                      '${c.days} hari, lebih dari $kMacMaxCertificateDays '
                      'hari. Pemeriksaan lainnya lolos: sertifikat ini '
                      'ditandatangani CA di kubeconfig, cocok untuk nama '
                      '${c.host}, dan masih dalam masa berlaku.',
                      style: TextStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 13,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 14),
                    _Details(rows: [
                      ('Cluster', cluster, false),
                      ('Server', serverText, false),
                      ('Subjek', c.subject, false),
                      (
                        'Masa berlaku',
                        '${certificateDay(c.start)} s.d. '
                            '${certificateDay(c.end)} (${c.days} hari)',
                        false,
                      ),
                      ('SHA-256', fingerprintLines(c.fingerprint), true),
                    ]),
                    const SizedBox(height: 12),
                    const FieldWarning(
                      'Bila ragu, cocokkan sidik jari ini dengan admin cluster. '
                      'Sidik jarinya disimpan untuk cluster ini saja. Bila '
                      'sertifikat server berganti, sambungan HegiKetok '
                      'ditolak lagi dan kubectl di tab cluster ini dikunci; '
                      'kubectl sendiri tidak mengenal sematan.',
                    ),
                  ],
                ),
              ),
            ),
            Divider(height: 1, color: AppTheme.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    key: const Key('cert-pin.cancel'),
                    autofocus: true,
                    onPressed: () => Navigator.of(context).pop(false),
                    child: Text(
                      'Batal',
                      style: TextStyle(color: AppTheme.textMuted),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    key: const Key('cert-pin.trust'),
                    onPressed: () => Navigator.of(context).pop(true),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppTheme.accent,
                      foregroundColor: AppTheme.onAccent,
                    ),
                    child: const Text('Percayai sertifikat ini'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Details extends StatelessWidget {
  const _Details({required this.rows});

  /// (label, nilai, huruf monospace).
  final List<(String, String, bool)> rows;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: AppTheme.surfaceInput,
        borderRadius: BorderRadius.circular(AppTheme.rSm),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final (i, (label, value, mono)) in rows.indexed) ...[
            if (i > 0) const SizedBox(height: 7),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 96,
                  child: Text(
                    label,
                    style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
                  ),
                ),
                Expanded(
                  child: SelectableText(
                    value,
                    style: TextStyle(
                      color: AppTheme.textPrimary,
                      fontSize: mono ? 11.5 : 12.5,
                      fontFamily: mono ? 'Menlo' : null,
                      height: mono ? 1.45 : null,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
