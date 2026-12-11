import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/kube_providers.dart';
import '../../theme/app_theme.dart';

/// Ubah mode hanya-baca global (sakelar bilah atas & Pengaturan).
///
/// Menyalakan = satu klik. Mematikan minta konfirmasi hanya bila ada cluster
/// Produksi yang sedang terbuka ([openProduction] = nama konteksnya) —
/// penjaganya hilang di sana seketika. Bila pilihannya tidak bisa disimpan,
/// pengguna diberi tahu; perubahan tetap berlaku selama app berjalan.
Future<void> changeGlobalReadOnly(
  BuildContext context,
  WidgetRef ref,
  bool value, {
  required List<String> openProduction,
}) async {
  final notifier = ref.read(globalReadOnlyProvider.notifier);
  if (!value && openProduction.isNotEmpty) {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => _TurnOffDialog(openProduction),
    );
    if (ok != true || !context.mounted) return;
  }
  try {
    await notifier.set(value);
  } catch (_) {
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => _NotSavedDialog(value),
    );
  }
}

Widget _title(String text) => Text(
  text,
  style: TextStyle(color: AppTheme.textPrimary, fontSize: 16),
);

Widget _body(String text) => ConstrainedBox(
  constraints: const BoxConstraints(maxWidth: 420),
  child: Text(text, style: TextStyle(color: AppTheme.textMuted, fontSize: 13)),
);

class _TurnOffDialog extends StatelessWidget {
  const _TurnOffDialog(this.production);

  final List<String> production;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: _title('Matikan mode hanya-baca?'),
      content: _body(
        'Cluster Produksi sedang terbuka: ${production.join(', ')}. '
        'Setelah mode ini mati, aksi pengubah, shell ke container, dan '
        'terminal kubectl bisa dipakai lagi sesuai tingkat perlindungan '
        'tiap cluster.',
      ),
      actions: [
        TextButton(
          autofocus: true, // Enter tak sengaja = tetap terlindungi
          onPressed: () => Navigator.pop(context, false),
          child: Text('Batal', style: TextStyle(color: AppTheme.textMuted)),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          style: FilledButton.styleFrom(backgroundColor: AppTheme.danger),
          child: const Text('Matikan'),
        ),
      ],
    );
  }
}

class _NotSavedDialog extends StatelessWidget {
  const _NotSavedDialog(this.value);

  final bool value;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: _title('Pilihan tidak tersimpan'),
      content: _body(
        value
            ? 'Mode hanya-baca aktif selama HegiKetok berjalan, tetapi '
                  'tidak tersimpan. Setelah app dibuka ulang, mode ini bisa '
                  'mati lagi. Periksa ruang disk, lalu matikan dan nyalakan '
                  'kembali.'
            : 'Mode hanya-baca sudah mati, tetapi pilihan ini tidak '
                  'tersimpan. Setelah app dibuka ulang, mode ini bisa aktif '
                  'lagi. Periksa ruang disk, lalu coba lagi.',
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.pop(context),
          style: FilledButton.styleFrom(
            backgroundColor: AppTheme.accent,
            foregroundColor: AppTheme.onAccent,
          ),
          child: const Text('Mengerti'),
        ),
      ],
    );
  }
}
