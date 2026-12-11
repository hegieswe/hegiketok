import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/host_providers.dart';
import '../../kube/kube_providers.dart';
import '../../kube/kubeconfig.dart';
import '../../models/ssh_host.dart';
import '../../session/link_state.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import '../../util/search.dart';
import '../kube/cluster_settings_dialog.dart';
import '../kube/kube_home.dart';
import '../snippets/snippets_dialog.dart';
import 'host_editor.dart';
import 'host_sidebar.dart' show hostOsIcon, hostOsColor;
import 'host_status_badge.dart';
import 'ssh_config_import.dart';

/// Tampilan beranda: host SSH atau konteks Kubernetes.
enum HomeView { ssh, kube }

/// Tampilan beranda yang dipilih; diingat selama app berjalan (beranda
/// dibangun ulang setiap kali semua tab ditutup).
final homeViewProvider =
    NotifierProvider<HomeViewNotifier, HomeView>(HomeViewNotifier.new);

class HomeViewNotifier extends Notifier<HomeView> {
  @override
  HomeView build() => HomeView.ssh;

  void set(HomeView v) => state = v;
}

/// Layar "home": grid semua host tersimpan ala Termius — kartu dengan ikon OS,
/// nama, alamat, dan tag; plus pencarian & filter tag. Tampil saat tak ada
/// sesi/tab terbuka.
class HostsHome extends ConsumerStatefulWidget {
  const HostsHome({
    super.key,
    required this.onConnect,
    required this.onOpenSftp,
    required this.onOpenInfo,
    required this.onOpenDocker,
    required this.onOpenServices,
    required this.onOpenCron,
    required this.onOpenUsers,
    required this.onOpenTmux,
    this.onOpenCluster,
    this.hostLinks = const {},
    this.searchFocusNode,
  });

  /// Buka tab cluster untuk sebuah konteks kubeconfig. Bila null (belum
  /// dirangkai), kartu konteks membuka pengaturan cluster.
  final void Function(KubeContext ctx)? onOpenCluster;

  /// Keadaan koneksi host yang punya tab terbuka (yang lain = menganggur).
  final Map<String, HostLink> hostLinks;

  /// Fokus kolom cari — dipegang pemanggil supaya ⌘F bisa mengarah ke sini.
  final FocusNode? searchFocusNode;

  final void Function(SshHost host) onConnect;
  final void Function(SshHost host) onOpenSftp;
  final void Function(SshHost host) onOpenInfo;
  final void Function(SshHost host) onOpenDocker;
  final void Function(SshHost host) onOpenServices;
  final void Function(SshHost host) onOpenCron;
  final void Function(SshHost host) onOpenUsers;
  final void Function(SshHost host) onOpenTmux;

  @override
  ConsumerState<HostsHome> createState() => _HostsHomeState();
}

class _HostsHomeState extends ConsumerState<HostsHome> {
  final _searchField = TextEditingController();
  String _search = '';

  @override
  void dispose() {
    _searchField.dispose();
    super.dispose();
  }
  final Set<String> _activeTags = {};

  bool _matches(SshHost h) {
    if (_activeTags.isNotEmpty && !_activeTags.any((t) => h.tags.contains(t))) {
      return false;
    }
    // Semua kata harus cocok (`prod web` → ber-tag prod DAN web).
    return matchesAllTokens(
      '${h.label} ${h.host} ${h.username} ${h.tags.join(' ')}',
      _search,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (ref.watch(homeViewProvider) == HomeView.kube) return _kubeView();
    final hostsAsync = ref.watch(hostsProvider);

    return Container(
      color: AppTheme.bg,
      child: hostsAsync.when(
        loading: () => Center(
          child: SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: AppTheme.accent,
            ),
          ),
        ),
        error: (e, _) => PanelMessage(
          icon: Icons.error_outline_rounded,
          iconColor: AppTheme.danger,
          title: 'Gagal memuat host',
          message: '$e',
        ),
        data: (hosts) {
          if (hosts.isEmpty) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              // Tombol tambah/import sudah ada besar di tengah; kepala tidak
              // mengulanginya.
              children: [
                _header(0, showAddActions: false),
                Expanded(child: _empty()),
              ],
            );
          }
          final allTags = <String>{for (final h in hosts) ...h.tags}.toList()
            ..sort();
          final filtered = hosts.where(_matches).toList();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _header(hosts.length),
              _filterBar(allTags),
              Expanded(
                child: filtered.isEmpty
                    ? PanelMessage(
                        icon: Icons.search_off_rounded,
                        message: 'Tak ada host yang cocok dengan filter.',
                        actionLabel: 'Reset filter',
                        onAction: () => setState(() {
                          _searchField.clear(); // teks di kolom ikut kosong
                          _search = '';
                          _activeTags.clear();
                        }),
                      )
                    : _grid(filtered),
              ),
            ],
          );
        },
      ),
    );
  }

  /// Beranda Kubernetes: kepala yang sama (sakelar + aksi kubeconfig), lalu
  /// [KubeHome]. Kubeconfig baru dibaca di sini — tidak saat app mulai.
  Widget _kubeView() {
    final count = ref.watch(kubeconfigProvider).asData?.value.contexts.length;
    return Container(
      color: AppTheme.bg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _header(count, view: HomeView.kube),
          Expanded(
            child: KubeHome(
              searchFocusNode: widget.searchFocusNode,
              onOpen: widget.onOpenCluster ??
                  (ctx) => showClusterSettingsDialog(context, ctx),
            ),
          ),
        ],
      ),
    );
  }

  /// Kepala beranda: judul + sakelar di kiri, aksi di kanan. Bila tidak
  /// muat (jendela sempit), kelompok aksi turun ke baris berikutnya —
  /// tidak pernah meluber.
  Widget _header(
    int? total, {
    HomeView view = HomeView.ssh,
    bool showAddActions = true,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 22, 24, 14),
      child: SizedBox(
        width: double.infinity,
        child: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          runSpacing: 10,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ..._title(view == HomeView.ssh ? 'Hosts' : 'Kubernetes', total),
                const SizedBox(width: 16),
                _HomeViewSwitch(
                  view: view,
                  onChanged: (v) => ref.read(homeViewProvider.notifier).set(v),
                ),
              ],
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children:
                  view == HomeView.ssh
                      ? _sshActions(showAddActions: showAddActions)
                      : _kubeActions(),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _kubeActions() => [
        ToolButton(
          icon: Icons.refresh_rounded,
          label: 'Muat ulang',
          tooltip: 'Baca ulang semua berkas kubeconfig',
          onTap: () => ref.read(kubeconfigProvider.notifier).reload(),
        ),
        const SizedBox(width: 2),
        ToolButton(
          icon: Icons.description_outlined,
          label: 'Berkas kubeconfig…',
          onTap: () => showKubeconfigFilesDialog(context),
        ),
      ];

  List<Widget> _sshActions({bool showAddActions = true}) => [
        ToolButton(
          icon: Icons.code_rounded,
          label: 'Snippets',
          onTap: () => showSnippetsDialog(context),
        ),
        if (showAddActions) ..._addActions(),
      ];

  List<Widget> _addActions() => [
        const SizedBox(width: 2),
        ToolButton(
          icon: Icons.download_outlined,
          label: 'Import',
          tooltip: 'Import dari ~/.ssh/config',
          onTap: () => showSshConfigImport(context),
        ),
        const SizedBox(width: 2),
        ToolButton(
          icon: Icons.add_rounded,
          label: 'Host baru',
          primary: true,
          onTap: () => showHostEditor(context),
        ),
      ];

  List<Widget> _title(String title, int? total) {
    return [
          Text(
            title,
            style: TextStyle(
              color: AppTheme.textPrimary,
              fontSize: 22,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.4,
            ),
          ),
          if (total != null) ...[
            const SizedBox(width: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(
                color: AppTheme.surfaceInput,
                borderRadius: BorderRadius.circular(AppTheme.rPill),
              ),
              child: Text(
                '$total',
                style: TextStyle(
                  color: AppTheme.textMuted,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
    ];
  }

  /// Baris filter: kolom cari (lebar tetap) + chip tag di sebelahnya. Chip
  /// melipat ke baris berikutnya bila banyak.
  Widget _filterBar(List<String> tags) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 300,
            child: SearchField(
              hint: 'Cari host, alamat, atau tag…',
              controller: _searchField,
              focusNode: widget.searchFocusNode,
              onChanged: (v) => setState(() => _search = v),
            ),
          ),
          if (tags.isNotEmpty) ...[
            const SizedBox(width: 12),
            Expanded(
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  FilterTab(
                    label: 'Semua',
                    active: _activeTags.isEmpty,
                    onTap: () => setState(() => _activeTags.clear()),
                  ),
                  for (final t in tags)
                    FilterTab(
                      label: t,
                      active: _activeTags.contains(t),
                      onTap: () => setState(() {
                        if (!_activeTags.remove(t)) _activeTags.add(t);
                      }),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _grid(List<SshHost> hosts) {
    return LayoutBuilder(
      builder: (context, c) {
        const gap = 14.0;
        final w = c.maxWidth - 48; // dikurangi padding kiri-kanan
        // Target lebar kartu ~320px; batasi 1..5 kolom agar tak melar di layar
        // lebar maupun terlalu sempit.
        var cols = (w / 320).floor();
        cols = cols.clamp(1, 5);
        final cardW = (w - gap * (cols - 1)) / cols;
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
          child: Wrap(
            spacing: gap,
            runSpacing: gap,
            children: [
              for (final h in hosts)
                SizedBox(
                  width: cardW,
                  child: _HostGridCard(
                    host: h,
                    status: widget.hostLinks[h.id] ?? HostLink.idle,
                    onConnect: () => widget.onConnect(h),
                    onOpenSftp: () => widget.onOpenSftp(h),
                    onOpenInfo: () => widget.onOpenInfo(h),
                    onOpenDocker: () => widget.onOpenDocker(h),
                    onOpenServices: () => widget.onOpenServices(h),
                    onOpenCron: () => widget.onOpenCron(h),
                    onOpenUsers: () => widget.onOpenUsers(h),
                    onOpenTmux: () => widget.onOpenTmux(h),
                    onEdit: () => showHostEditor(context, existing: h),
                    onDelete: () => _confirmDelete(h),
                    onTapTag: (t) => setState(() {
                      _activeTags
                        ..clear()
                        ..add(t);
                    }),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _empty() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(
              color: AppTheme.surface,
              borderRadius: BorderRadius.circular(AppTheme.rXl),
              border: Border.all(color: AppTheme.border),
            ),
            child: Icon(
              Icons.dns_outlined,
              size: 32,
              color: AppTheme.textFaint,
            ),
          ),
          const SizedBox(height: 20),
          Text(
            'Belum ada host tersimpan',
            style: TextStyle(
              color: AppTheme.textPrimary,
              fontSize: 15,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Tambahkan server untuk mulai, atau import dari ~/.ssh/config.',
            style: TextStyle(color: AppTheme.textMuted, fontSize: 13),
          ),
          const SizedBox(height: 22),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              OutlinedButton.icon(
                onPressed: () => showSshConfigImport(context),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppTheme.textPrimary,
                  side: BorderSide(color: AppTheme.border),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 14,
                  ),
                ),
                icon: const Icon(Icons.download_outlined, size: 16),
                label: const Text('Import config'),
              ),
              const SizedBox(width: 12),
              FilledButton.icon(
                onPressed: () => showHostEditor(context),
                style: FilledButton.styleFrom(
                  backgroundColor: AppTheme.accent,
                  foregroundColor: AppTheme.onAccent,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 14,
                  ),
                ),
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const Text('Host baru'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _confirmDelete(SshHost host) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(
          'Hapus host?',
          style: TextStyle(color: AppTheme.textPrimary, fontSize: 16),
        ),
        content: Text(
          'Host "${host.label}" dan rahasianya akan dihapus permanen.',
          style: TextStyle(color: AppTheme.textMuted, fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text('Batal', style: TextStyle(color: AppTheme.textMuted)),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            style: FilledButton.styleFrom(backgroundColor: AppTheme.danger),
            child: const Text('Hapus'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await ref.read(hostsProvider.notifier).delete(host.id);
    }
  }
}

class _HostGridCard extends StatefulWidget {
  const _HostGridCard({
    required this.host,
    required this.status,
    required this.onConnect,
    required this.onOpenSftp,
    required this.onOpenInfo,
    required this.onOpenDocker,
    required this.onOpenServices,
    required this.onOpenCron,
    required this.onOpenUsers,
    required this.onOpenTmux,
    required this.onEdit,
    required this.onDelete,
    required this.onTapTag,
  });

  final SshHost host;
  final HostLink status;
  final VoidCallback onConnect;
  final VoidCallback onOpenSftp;
  final VoidCallback onOpenInfo;
  final VoidCallback onOpenDocker;
  final VoidCallback onOpenServices;
  final VoidCallback onOpenCron;
  final VoidCallback onOpenUsers;
  final VoidCallback onOpenTmux;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final void Function(String tag) onTapTag;

  @override
  State<_HostGridCard> createState() => _HostGridCardState();
}

class _HostGridCardState extends State<_HostGridCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final host = widget.host;
    final isKey = host.authMethod == SshAuthMethod.key;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedContainer(
        duration: AppTheme.fast,
        height: 112,
        decoration: BoxDecoration(
          color: AppTheme.surface,
          borderRadius: BorderRadius.circular(AppTheme.rLg),
          border: Border.all(
            color: _hover ? AppTheme.borderStrong : AppTheme.border,
          ),
          boxShadow: _hover ? AppTheme.softShadow(AppTheme.current) : null,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: widget.onConnect,
            borderRadius: BorderRadius.circular(AppTheme.rLg),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Container(
                            width: 40,
                            height: 40,
                            decoration: BoxDecoration(
                              color: hostOsColor(host).withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(AppTheme.rMd),
                            ),
                            child: Icon(
                              hostOsIcon(host),
                              size: 20,
                              color: hostOsColor(host),
                            ),
                          ),
                          Positioned(
                            right: -3,
                            bottom: -3,
                            child: HostStatusBadge(status: widget.status),
                          ),
                        ],
                      ),
                      const SizedBox(width: 11),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    host.label,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: AppTheme.textPrimary,
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                if (host.jumpHostId != null) ...[
                                  const SizedBox(width: 6),
                                  Icon(
                                    Icons.alt_route,
                                    size: 13,
                                    color: AppTheme.violet,
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 3),
                            Row(
                              children: [
                                Icon(
                                  isKey
                                      ? Icons.vpn_key_rounded
                                      : Icons.password_rounded,
                                  size: 11,
                                  color: AppTheme.textFaint,
                                ),
                                const SizedBox(width: 5),
                                Flexible(
                                  child: Text(
                                    host.subtitle,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: AppTheme.textMuted,
                                      fontSize: 11.5,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      _menu(),
                    ],
                  ),
                  const Spacer(),
                  Row(
                    children: [
                      Expanded(child: _tagRow(host.tags)),
                      _quickActions(),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _tagRow(List<String> tags) {
    if (tags.isEmpty) return const SizedBox.shrink();
    final shown = tags.take(3).toList();
    final extra = tags.length - shown.length;
    // Tinggi tetap + runSpacing besar: chip yang tak muat di baris pertama
    // jatuh ke baris kedua yang sepenuhnya terpotong (tidak terlihat separuh).
    return SizedBox(
      height: 24,
      child: ClipRect(
        child: Wrap(
          spacing: 6,
          runSpacing: 12,
          clipBehavior: Clip.hardEdge,
          children: [
            for (final t in shown) _tagChip(t),
            if (extra > 0)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(AppTheme.rPill),
                  border: Border.all(color: AppTheme.border),
                ),
                child: Text(
                  '+$extra',
                  style: TextStyle(
                    color: AppTheme.textFaint,
                    fontSize: 11,
                    height: 1.25,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _tagChip(String t) {
    return InkWell(
      onTap: () => widget.onTapTag(t),
      borderRadius: BorderRadius.circular(AppTheme.rPill),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
        decoration: BoxDecoration(
          color: AppTheme.surfaceInput,
          borderRadius: BorderRadius.circular(AppTheme.rPill),
          border: Border.all(color: AppTheme.border),
        ),
        child: Text(
          t,
          style: TextStyle(
            color: AppTheme.textMuted,
            fontSize: 11,
            height: 1.25,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  /// Aksi yang paling sering dipakai, muncul saat kursor di atas kartu —
  /// supaya SFTP & Info Server satu klik, tanpa membuka menu "⋯".
  Widget _quickActions() {
    return IgnorePointer(
      ignoring: !_hover,
      child: AnimatedOpacity(
        opacity: _hover ? 1 : 0,
        duration: AppTheme.fast,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _QuickAction(
              icon: Icons.folder_outlined,
              tooltip: 'SFTP (file)',
              onTap: widget.onOpenSftp,
            ),
            _QuickAction(
              icon: Icons.monitor_heart_outlined,
              tooltip: 'Info Server',
              onTap: widget.onOpenInfo,
            ),
          ],
        ),
      ),
    );
  }

  Widget _menu() {
    return AnimatedOpacity(
      opacity: _hover ? 1 : 0.35,
      duration: AppTheme.fast,
      child: PopupMenuButton<String>(
        tooltip: 'Aksi',
        padding: EdgeInsets.zero,
        position: PopupMenuPosition.under,
        constraints: const BoxConstraints(minWidth: 180),
        icon: Icon(
          Icons.more_horiz_rounded,
          size: 18,
          color: AppTheme.textMuted,
        ),
        onSelected: (v) {
          switch (v) {
            case 'terminal':
              widget.onConnect();
            case 'info':
              widget.onOpenInfo();
            case 'sftp':
              widget.onOpenSftp();
            case 'docker':
              widget.onOpenDocker();
            case 'services':
              widget.onOpenServices();
            case 'cron':
              widget.onOpenCron();
            case 'users':
              widget.onOpenUsers();
            case 'tmux':
              widget.onOpenTmux();
            case 'edit':
              widget.onEdit();
            case 'delete':
              widget.onDelete();
          }
        },
        itemBuilder: (_) => [
          _item('terminal', Icons.terminal_rounded, 'Buka Terminal'),
          _item('info', Icons.monitor_heart_outlined, 'Info Server'),
          _item('sftp', Icons.folder_outlined, 'SFTP (file)'),
          _item('docker', Icons.directions_boat_filled_outlined, 'Docker'),
          _item('services', Icons.settings_suggest_outlined, 'Services'),
          _item('cron', Icons.schedule, 'Cron'),
          _item('users', Icons.group_outlined, 'Users'),
          _item('tmux', Icons.grid_view_rounded, 'tmux (control mode)'),
          const PopupMenuDivider(),
          _item('edit', Icons.edit_outlined, 'Edit'),
          _item('delete', Icons.delete_outline, 'Hapus', danger: true),
        ],
      ),
    );
  }

  PopupMenuItem<String> _item(
    String value,
    IconData icon,
    String label, {
    bool danger = false,
  }) {
    final color = danger ? AppTheme.danger : AppTheme.textMuted;
    return PopupMenuItem<String>(
      value: value,
      height: 38,
      child: Row(
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 10),
          Text(
            label,
            style: TextStyle(
              color: danger ? AppTheme.danger : AppTheme.textPrimary,
              fontSize: 13,
            ),
          ),
        ],
      ),
    );
  }
}

/// Tombol ikon kecil di kartu host (aksi cepat).
class _QuickAction extends StatelessWidget {
  const _QuickAction({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppTheme.rSm),
        child: Padding(
          padding: const EdgeInsets.all(5),
          child: Icon(icon, size: 16, color: AppTheme.textMuted),
        ),
      ),
    );
  }
}

/// Sakelar segmen "Server SSH | Kubernetes" di kepala beranda.
class _HomeViewSwitch extends StatefulWidget {
  const _HomeViewSwitch({required this.view, required this.onChanged});

  final HomeView view;
  final ValueChanged<HomeView> onChanged;

  @override
  State<_HomeViewSwitch> createState() => _HomeViewSwitchState();
}

class _HomeViewSwitchState extends State<_HomeViewSwitch> {
  /// Segmen yang sedang memegang fokus keyboard (diberi bingkai aksen).
  HomeView? _focused;

  @override
  Widget build(BuildContext context) {
    final view = widget.view;
    Widget segment(HomeView v, IconData icon, String label) {
      final selected = v == view;
      // InkWell: bisa difokus dengan Tab dan diaktifkan dengan Enter/Spasi;
      // Semantics mengumumkannya sebagai tombol terpilih/tidak.
      return Semantics(
        button: true,
        selected: selected,
        child: InkWell(
          key: Key('home.view.${v.name}'),
          onTap: () => widget.onChanged(v),
          onFocusChange: (f) => setState(() {
            if (f) {
              _focused = v;
            } else if (_focused == v) {
              _focused = null;
            }
          }),
          borderRadius: BorderRadius.circular(AppTheme.rSm - 2),
          focusColor: Colors.transparent,
          hoverColor: Colors.transparent,
          child: AnimatedContainer(
            duration: AppTheme.fast,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: selected ? AppTheme.surface : Colors.transparent,
              borderRadius: BorderRadius.circular(AppTheme.rSm - 2),
              border: Border.all(
                color: _focused == v
                    ? AppTheme.accent
                    : (selected ? AppTheme.borderStrong : Colors.transparent),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: 14,
                  color: selected ? AppTheme.accent : AppTheme.textFaint,
                ),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: TextStyle(
                    color: selected ? AppTheme.textPrimary : AppTheme.textMuted,
                    fontSize: 12,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: AppTheme.surfaceInput,
        borderRadius: BorderRadius.circular(AppTheme.rSm),
        border: Border.all(color: AppTheme.border),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            segment(HomeView.ssh, Icons.dns_outlined, 'Server SSH'),
            segment(HomeView.kube, Icons.hub_outlined, 'Kubernetes'),
          ],
        ),
      ),
    );
  }
}
