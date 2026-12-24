import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/kube_providers.dart';
import '../../theme/app_theme.dart';
import '../kube/action_log_view.dart' show showActionLogDialog;
import '../kube/cluster_settings_dialog.dart' show showKubeconfigFilesDialog;
import '../ssh/known_hosts_dialog.dart';
import '../updates/update_checker.dart';
import '../updates/update_ui.dart';
import '../workspace/workspace_shortcuts.dart';
import 'backup_actions.dart';
import 'host_backups_dialog.dart';
import 'settings_providers.dart';
import 'terminal_themes.dart';

/// Panel pengaturan (drawer kanan): mode tema aplikasi, terminal (ukuran
/// font + tema dengan pratinjau), keamanan, data, pintasan, dan pembaruan.
class SettingsPanel extends ConsumerWidget {
  const SettingsPanel({super.key, required this.onGlobalReadOnlyChanged});

  /// Ubah mode hanya-baca global. Diberikan workspace, yang tahu cluster mana
  /// yang sedang terbuka (mematikan bisa butuh konfirmasi).
  final ValueChanged<bool> onGlobalReadOnlyChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final notifier = ref.read(settingsProvider.notifier);
    // Kecerahan app yang SEDANG berlaku (mode "Sistem" sudah terselesaikan).
    final brightness = Theme.of(context).brightness;
    final light = brightness == Brightness.light;
    final currentTheme = settings.terminalPresetFor(brightness).name;
    // Tema yang serasi dengan mode saat ini ditaruh lebih dulu.
    final themes = [
      ...kTerminalThemes.where((t) => t.isLight == light),
      ...kTerminalThemes.where((t) => t.isLight != light),
    ];

    return Drawer(
      width: 364,
      backgroundColor: AppTheme.surface,
      shape: Border(left: BorderSide(color: AppTheme.border)),
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 10, 12),
              child: Row(
                children: [
                  Icon(Icons.tune_rounded, size: 18, color: AppTheme.accent),
                  const SizedBox(width: 10),
                  Text(
                    'Pengaturan',
                    style: TextStyle(
                      color: AppTheme.textPrimary,
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    tooltip: 'Tutup',
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      Icons.close_rounded,
                      size: 18,
                      color: AppTheme.textMuted,
                    ),
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: AppTheme.border),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 18, 16, 24),
                children: [
                  _sectionLabel('TAMPILAN'),
                  const SizedBox(height: 10),
                  _ModeToggle(
                    mode: settings.themeMode,
                    onChanged: notifier.setThemeMode,
                  ),
                  const SizedBox(height: 24),
                  _sectionLabel('TERMINAL'),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Icon(
                        Icons.text_fields_rounded,
                        size: 16,
                        color: AppTheme.textMuted,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        'Ukuran font',
                        style: TextStyle(
                          color: AppTheme.textPrimary,
                          fontSize: 12.5,
                        ),
                      ),
                      Expanded(
                        child: Slider(
                          value: settings.fontSize,
                          min: 10,
                          max: 22,
                          divisions: 12,
                          label: settings.fontSize.toStringAsFixed(0),
                          onChanged: notifier.setFontSize,
                        ),
                      ),
                      SizedBox(
                        width: 36,
                        child: Text(
                          '${settings.fontSize.toStringAsFixed(0)} pt',
                          textAlign: TextAlign.right,
                          style: TextStyle(
                            color: AppTheme.textMuted,
                            fontSize: 12,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Tema untuk mode ${light ? 'terang' : 'gelap'}. Mode '
                    '${light ? 'gelap' : 'terang'} menyimpan pilihannya '
                    'sendiri.',
                    style: TextStyle(color: AppTheme.textFaint, fontSize: 11.5),
                  ),
                  const SizedBox(height: 10),
                  _ThemeGrid(
                    themes: themes,
                    selected: currentTheme,
                    onSelect: (name) =>
                        notifier.setTheme(name, forMode: brightness),
                  ),
                  const SizedBox(height: 24),
                  _sectionLabel('KUBERNETES'),
                  const SizedBox(height: 10),
                  _SwitchTile(
                    icon: Icons.lock_outline_rounded,
                    title: 'Mode hanya-baca global',
                    subtitle:
                        'Nonaktifkan aksi pengubah di semua cluster. Sesi '
                        'SSH tidak terpengaruh.',
                    value: ref.watch(globalReadOnlyProvider),
                    onChanged: onGlobalReadOnlyChanged,
                  ),
                  const SizedBox(height: 8),
                  const _KubeconfigFilesTile(),
                  const SizedBox(height: 8),
                  _SettingsTile(
                    key: const Key('settings.actionLog'),
                    icon: Icons.history_rounded,
                    title: 'Catatan aksi',
                    subtitle: 'Riwayat aksi pengubah dan hasilnya',
                    onTap: () => showActionLogDialog(context),
                  ),
                  const SizedBox(height: 24),
                  _sectionLabel('KEAMANAN'),
                  const SizedBox(height: 10),
                  _SettingsTile(
                    icon: Icons.verified_user_outlined,
                    title: 'Known Hosts',
                    subtitle: 'Kelola host key tepercaya (TOFU)',
                    onTap: () => showKnownHostsDialog(context),
                  ),
                  const SizedBox(height: 24),
                  _sectionLabel('DATA'),
                  const SizedBox(height: 10),
                  _SettingsTile(
                    icon: Icons.lock_outline_rounded,
                    title: 'Backup terenkripsi',
                    subtitle: 'Ekspor host, snippet & known-host (AES-256)',
                    onTap: () => exportVault(context, ref),
                  ),
                  const SizedBox(height: 8),
                  _SettingsTile(
                    icon: Icons.restore_rounded,
                    title: 'Restore dari backup',
                    subtitle: 'Impor berkas .hvault',
                    onTap: () => importVault(context, ref),
                  ),
                  const SizedBox(height: 8),
                  _SettingsTile(
                    icon: Icons.history_rounded,
                    title: 'Riwayat daftar host',
                    subtitle: 'Cadangan otomatis — pulihkan versi sebelumnya',
                    onTap: () => showHostBackupsDialog(context),
                  ),
                  const SizedBox(height: 24),
                  _sectionLabel('PINTASAN KEYBOARD'),
                  const SizedBox(height: 10),
                  const _ShortcutList(),
                  const SizedBox(height: 24),
                  _sectionLabel('APLIKASI'),
                  const SizedBox(height: 10),
                  _SettingsTile(
                    icon: Icons.system_update_alt_rounded,
                    title: 'Periksa pembaruan',
                    subtitle: 'HegiKetok v$kAppVersion',
                    onTap: () => checkForUpdateInteractive(context),
                  ),
                  const SizedBox(height: 8),
                  _SwitchTile(
                    icon: Icons.autorenew_rounded,
                    title: 'Periksa otomatis',
                    subtitle: 'Sekali sehari saat app dibuka (GitHub Releases)',
                    value: settings.autoCheckUpdates,
                    onChanged: notifier.setAutoCheckUpdates,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionLabel(String text) => Text(
    text,
    style: TextStyle(
      color: AppTheme.textFaint,
      fontSize: 11,
      fontWeight: FontWeight.w700,
      letterSpacing: 0.9,
    ),
  );
}

/// Pintu ke dialog berkas kubeconfig tambahan. Hanya membaca daftar path
/// dari pengaturan app — tidak membuka berkas kubeconfig-nya.
class _KubeconfigFilesTile extends ConsumerStatefulWidget {
  const _KubeconfigFilesTile();

  @override
  ConsumerState<_KubeconfigFilesTile> createState() =>
      _KubeconfigFilesTileState();
}

class _KubeconfigFilesTileState extends ConsumerState<_KubeconfigFilesTile> {
  @override
  Widget build(BuildContext context) {
    final n = ref
        .read(clusterSettingsRepositoryProvider)
        .extraKubeconfigFiles()
        .length;
    return _SettingsTile(
      key: const Key('settings.kubeconfigFiles'),
      icon: Icons.description_outlined,
      title: 'Berkas kubeconfig',
      subtitle: n == 0
          ? 'Hanya kubeconfig bawaan'
          : 'Kubeconfig bawaan + $n berkas tambahan',
      onTap: () async {
        await showKubeconfigFilesDialog(context);
        if (mounted) setState(() {}); // jumlah berkas bisa berubah
      },
    );
  }
}

/// Daftar pintasan keyboard (ringkas, dua kolom: aksi — tombol).
class _ShortcutList extends StatelessWidget {
  const _ShortcutList();

  static const List<(String, WorkspaceCommand)> _rows = [
    ('Cari host / jalankan perintah', WorkspaceCommand.palette),
    ('Terminal lokal baru', WorkspaceCommand.newLocalTab),
    ('Host baru', WorkspaceCommand.newHost),
    ('Tutup tab atau panel', WorkspaceCommand.closeTab),
    ('Pindah ke tab ke-n', WorkspaceCommand.selectTab),
    ('Tab berikutnya', WorkspaceCommand.nextTab),
    ('Tab sebelumnya', WorkspaceCommand.previousTab),
    ('Split kanan', WorkspaceCommand.splitRight),
    ('Split bawah', WorkspaceCommand.splitDown),
    ('Tampil/sembunyi daftar host', WorkspaceCommand.toggleSidebar),
    ('Cari (host di beranda, teks di terminal dan log)', WorkspaceCommand.find),
    ('Pengaturan', WorkspaceCommand.settings),
  ];

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: AppTheme.surfaceInput,
        borderRadius: BorderRadius.circular(AppTheme.rMd),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        children: [
          for (final (label, keys) in [
            for (final (l, c) in _rows) (l, kShortcutLabels[c]!),
            ('Pindah antara dock dan tabel cluster', kDockSwitchShortcut),
          ])
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      label,
                      style: TextStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 12.5,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: AppTheme.surface,
                      borderRadius: BorderRadius.circular(5),
                      border: Border.all(color: AppTheme.border),
                    ),
                    child: Text(
                      keys,
                      style: TextStyle(
                        color: AppTheme.textMuted,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        height: 1.25,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Kisi dua kolom kartu tema terminal.
class _ThemeGrid extends StatelessWidget {
  const _ThemeGrid({
    required this.themes,
    required this.selected,
    required this.onSelect,
  });

  final List<TerminalThemePreset> themes;
  final String selected;
  final ValueChanged<String> onSelect;

  static const double _gap = 8;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, c) {
        final width = (c.maxWidth - _gap) / 2;
        return Wrap(
          spacing: _gap,
          runSpacing: _gap,
          children: [
            for (final preset in themes)
              SizedBox(
                width: width,
                child: _ThemeCard(
                  preset: preset,
                  selected: preset.name == selected,
                  onTap: () => onSelect(preset.name),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Baris pengaturan yang bisa ditekan (membuka dialog/aksi).
/// Baris pengaturan dengan sakelar (hidup/mati).
class _SwitchTile extends StatelessWidget {
  const _SwitchTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => onChanged(!value),
        borderRadius: BorderRadius.circular(AppTheme.rMd),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 7, 6, 7),
          decoration: BoxDecoration(
            color: AppTheme.surfaceInput,
            borderRadius: BorderRadius.circular(AppTheme.rMd),
            border: Border.all(color: AppTheme.border),
          ),
          child: Row(
            children: [
              Icon(icon, size: 17, color: AppTheme.textMuted),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      subtitle,
                      style: TextStyle(
                        color: AppTheme.textMuted,
                        fontSize: 11.5,
                      ),
                    ),
                  ],
                ),
              ),
              Transform.scale(
                scale: 0.78,
                child: Switch(
                  value: value,
                  onChanged: onChanged,
                  activeThumbColor: AppTheme.onAccent,
                  activeTrackColor: AppTheme.accent,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SettingsTile extends StatelessWidget {
  const _SettingsTile({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppTheme.rMd),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
          decoration: BoxDecoration(
            color: AppTheme.surfaceInput,
            borderRadius: BorderRadius.circular(AppTheme.rMd),
            border: Border.all(color: AppTheme.border),
          ),
          child: Row(
            children: [
              Icon(icon, size: 17, color: AppTheme.textMuted),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      subtitle,
                      style: TextStyle(
                        color: AppTheme.textMuted,
                        fontSize: 11.5,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: AppTheme.textFaint,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Segmented control untuk memilih mode tema aplikasi.
class _ModeToggle extends StatelessWidget {
  const _ModeToggle({required this.mode, required this.onChanged});

  final ThemeMode mode;
  final ValueChanged<ThemeMode> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: AppTheme.surfaceInput,
        borderRadius: BorderRadius.circular(AppTheme.rMd),
        border: Border.all(color: AppTheme.border),
      ),
      child: Row(
        children: [
          _seg(ThemeMode.system, Icons.brightness_auto_outlined, 'Sistem'),
          _seg(ThemeMode.light, Icons.light_mode_outlined, 'Terang'),
          _seg(ThemeMode.dark, Icons.dark_mode_outlined, 'Gelap'),
        ],
      ),
    );
  }

  Widget _seg(ThemeMode m, IconData icon, String label) {
    final selected = mode == m;
    return Expanded(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: () => onChanged(m),
          child: AnimatedContainer(
            duration: AppTheme.fast,
            padding: const EdgeInsets.symmetric(vertical: 9),
            decoration: BoxDecoration(
              color: selected ? AppTheme.accent : Colors.transparent,
              borderRadius: BorderRadius.circular(AppTheme.rSm),
            ),
            child: Column(
              children: [
                Icon(
                  icon,
                  size: 16,
                  color: selected ? AppTheme.onAccent : AppTheme.textMuted,
                ),
                const SizedBox(height: 4),
                Text(
                  label,
                  style: TextStyle(
                    color: selected ? AppTheme.onAccent : AppTheme.textMuted,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ThemeCard extends StatelessWidget {
  const _ThemeCard({
    required this.preset,
    required this.selected,
    required this.onTap,
  });

  final TerminalThemePreset preset;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: 'Tema terminal ${preset.name}',
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppTheme.rMd),
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppTheme.rMd),
            border: Border.all(
              color: selected ? AppTheme.accent : AppTheme.border,
              width: selected ? 2 : 1,
            ),
          ),
          // Padding menjaga ukuran isi tetap sama saat garis tepi menebal.
          padding: EdgeInsets.all(selected ? 0 : 1),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                height: 46,
                color: preset.background,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    RichText(
                      maxLines: 1,
                      overflow: TextOverflow.clip,
                      softWrap: false,
                      text: TextSpan(
                        style: const TextStyle(
                          fontFamily: 'Menlo',
                          fontSize: 10.5,
                        ),
                        children: [
                          TextSpan(
                            text: 'hegi',
                            style: TextStyle(color: preset.theme.green),
                          ),
                          TextSpan(
                            text: '@ketok ',
                            style: TextStyle(color: preset.foreground),
                          ),
                          TextSpan(
                            text: '~ ',
                            style: TextStyle(color: preset.theme.blue),
                          ),
                          TextSpan(
                            text: r'$ ls',
                            style: TextStyle(color: preset.foreground),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        for (final c in preset.swatches)
                          Container(
                            width: 13,
                            height: 6,
                            margin: const EdgeInsets.only(right: 3),
                            decoration: BoxDecoration(
                              color: c,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              Container(
                color: selected ? AppTheme.accentSoft : AppTheme.bg,
                padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        preset.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: selected
                              ? AppTheme.accent
                              : AppTheme.textPrimary,
                          fontSize: 12,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                        ),
                      ),
                    ),
                    if (selected)
                      Icon(
                        Icons.check_circle,
                        size: 14,
                        color: AppTheme.accent,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
