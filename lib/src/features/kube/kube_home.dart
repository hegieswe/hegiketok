import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/host_providers.dart';
import '../../kube/cluster_settings.dart';
import '../../kube/kube_providers.dart';
import '../../kube/kubeconfig.dart';
import '../../kube/protection.dart';
import '../../models/ssh_host.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import '../../util/search.dart';
import 'cluster_settings_dialog.dart';
import 'resource_summary.dart' show kubeToast;
import 'server_text.dart';

/// Beranda Kubernetes: kartu tiap konteks kubeconfig (nama, server, berkas
/// asal, tingkat perlindungan, bastion), baris peringatan untuk berkas yang
/// rusak, dan pencarian. Hanya membaca kubeconfig lokal — tidak ada yang
/// tersambung sampai sebuah konteks dibuka lewat [onOpen].
class KubeHome extends ConsumerStatefulWidget {
  const KubeHome({super.key, required this.onOpen, this.searchFocusNode});

  final void Function(KubeContext ctx) onOpen;

  /// Fokus kolom cari (agar ⌘F dari beranda mengarah ke sini).
  final FocusNode? searchFocusNode;

  @override
  ConsumerState<KubeHome> createState() => _KubeHomeState();
}

class _KubeHomeState extends ConsumerState<KubeHome> {
  final _searchField = TextEditingController();
  String _search = '';

  @override
  void initState() {
    super.initState();
    unawaited(ref.read(clusterSettingsRepositoryProvider).markKubernetesUsed());
  }

  @override
  void dispose() {
    _searchField.dispose();
    super.dispose();
  }

  bool _matches(KubeContext c, ClusterSettings s) => matchesAllTokens(
        '${c.name} ${c.cluster.name} ${kubeServerLabel(c.cluster.server)} '
        '${fileNameOf(c.sourcePath)} ${c.namespace ?? ''} '
        '${s.protection.label}',
        _search,
      );

  @override
  Widget build(BuildContext context) {
    final loadAsync = ref.watch(kubeconfigProvider);
    // Ditonton agar kartu ikut berubah setelah pengaturan disimpan.
    ref.watch(clusterSettingsProvider);
    return Container(
      color: AppTheme.bg,
      child: loadAsync.when(
        // Muat ulang menyimpan data lama di layar (tanpa kedipan spinner).
        skipLoadingOnReload: true,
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
          title: 'Gagal membaca kubeconfig',
          message: '$e',
          onAction: () => ref.read(kubeconfigProvider.notifier).reload(),
        ),
        data: _body,
      ),
    );
  }

  Widget _body(KubeconfigLoad load) {
    final settings = ref.read(clusterSettingsProvider.notifier);
    final hosts = ref.watch(hostsProvider).asData?.value ?? const <SshHost>[];
    final problems = load.problems.isEmpty
        ? const SizedBox.shrink()
        : Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
            child: Column(
              children: [for (final p in load.problems) _ProblemRow(p)],
            ),
          );
    if (load.contexts.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [problems, Expanded(child: _empty())],
      );
    }
    final entries = [
      for (final c in load.contexts) (c, settings.forContext(c)),
    ];
    final filtered = entries.where((e) => _matches(e.$1, e.$2)).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _filterBar(),
        problems,
        Expanded(
          child: filtered.isEmpty
              ? PanelMessage(
                  icon: Icons.search_off_rounded,
                  message: 'Tak ada konteks yang cocok dengan pencarian.',
                  actionLabel: 'Reset pencarian',
                  onAction: () => setState(() {
                    _searchField.clear();
                    _search = '';
                  }),
                )
              : _grid(filtered, hosts),
        ),
      ],
    );
  }

  Widget _filterBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
      child: Align(
        alignment: Alignment.centerLeft,
        child: SizedBox(
          width: 300,
          child: SearchField(
            hint: 'Cari konteks, server, atau berkas…',
            controller: _searchField,
            focusNode: widget.searchFocusNode,
            onChanged: (v) => setState(() => _search = v),
          ),
        ),
      ),
    );
  }

  /// Grid kartu per baris; kartu dalam satu baris sama tinggi (chip
  /// peringatan bisa membuat satu kartu lebih tinggi).
  Widget _grid(
    List<(KubeContext, ClusterSettings)> items,
    List<SshHost> hosts,
  ) {
    return LayoutBuilder(
      builder: (context, c) {
        const gap = 14.0;
        final w = c.maxWidth - 48;
        final cols = (w / 320).floor().clamp(1, 5);
        final rows = <Widget>[];
        for (var i = 0; i < items.length; i += cols) {
          final chunk = items.skip(i).take(cols).toList();
          rows.add(Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : gap),
            child: IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var j = 0; j < cols; j++) ...[
                    if (j > 0) const SizedBox(width: gap),
                    Expanded(
                      child: j < chunk.length
                          ? _card(chunk[j].$1, chunk[j].$2, hosts)
                          : const SizedBox.shrink(),
                    ),
                  ],
                ],
              ),
            ),
          ));
        }
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
          child: Column(children: rows),
        );
      },
    );
  }

  Widget _card(KubeContext c, ClusterSettings s, List<SshHost> hosts) {
    String? bastion;
    if (s.sshHostId != null) {
      bastion = hosts.where((h) => h.id == s.sshHostId).firstOrNull?.label ??
          'host terhapus';
    }
    return _KubeCard(
      key: Key('kube-card.${c.key}'),
      ctx: c,
      settings: s,
      bastionLabel: bastion,
      onOpen: () => widget.onOpen(c),
      onSettings: () => showClusterSettingsDialog(context, c),
    );
  }

  Future<void> _addFile() async {
    try {
      await pickAndAddKubeconfig(ref);
    } catch (e) {
      if (mounted) kubeToast(context, 'Berkas tidak bisa ditambahkan: $e');
    }
  }

  Widget _empty() {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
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
              child: Icon(Icons.hub_outlined, size: 32, color: AppTheme.textFaint),
            ),
            const SizedBox(height: 20),
            Text(
              'Belum ada konteks Kubernetes',
              style: TextStyle(
                color: AppTheme.textPrimary,
                fontSize: 15,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            SizedBox(
              width: 420,
              child: Text(
                'HegiKetok membaca kubeconfig dari ~/.kube/config, atau dari '
                'berkas-berkas di variabel KUBECONFIG bila diset di shell '
                'login Anda (mis. ~/.zshrc). Tambahkan '
                'berkas lain bila cluster Anda disimpan di tempat lain. '
                'Tidak ada yang tersambung sampai Anda membuka sebuah cluster.',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppTheme.textMuted, fontSize: 13),
              ),
            ),
            const SizedBox(height: 22),
            FilledButton.icon(
              onPressed: _addFile,
              style: FilledButton.styleFrom(
                backgroundColor: AppTheme.accent,
                foregroundColor: AppTheme.onAccent,
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              ),
              icon: const Icon(Icons.add_rounded, size: 16),
              label: const Text('Tambah berkas kubeconfig'),
            ),
          ],
        ),
      ),
    );
  }
}

/// Baris peringatan ringkas untuk satu berkas kubeconfig yang bermasalah.
class _ProblemRow extends StatelessWidget {
  const _ProblemRow(this.problem);
  final KubeconfigProblem problem;

  @override
  Widget build(BuildContext context) {
    final c = AppTheme.warning;
    return Tooltip(
      message: problem.path,
      child: Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: c.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(AppTheme.rSm),
          border: Border.all(color: c.withValues(alpha: 0.35)),
        ),
        child: Row(
          children: [
            Icon(Icons.warning_amber_rounded, size: 15, color: c),
            const SizedBox(width: 8),
            Expanded(
              child: Text.rich(
                TextSpan(children: [
                  TextSpan(
                    text: fileNameOf(problem.path),
                    style: TextStyle(
                      color: AppTheme.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  TextSpan(
                    text: '  ${problem.message}',
                    style: TextStyle(color: AppTheme.textMuted),
                  ),
                ]),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _KubeCard extends StatefulWidget {
  const _KubeCard({
    super.key,
    required this.ctx,
    required this.settings,
    required this.bastionLabel,
    required this.onOpen,
    required this.onSettings,
  });

  final KubeContext ctx;
  final ClusterSettings settings;
  final String? bastionLabel;
  final VoidCallback onOpen;
  final VoidCallback onSettings;

  @override
  State<_KubeCard> createState() => _KubeCardState();
}

class _KubeCardState extends State<_KubeCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final ctx = widget.ctx;
    final s = widget.settings;
    final level = s.protection;
    final tint = level == ProtectionLevel.careful
        ? AppTheme.accent
        : protectionColor(level);
    final meta = [
      fileNameOf(ctx.sourcePath),
      if (ctx.namespace != null) 'ns: ${ctx.namespace}',
    ].join('  ·  ');
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedContainer(
        duration: AppTheme.fast,
        constraints: const BoxConstraints(minHeight: 118),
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
            onTap: widget.onOpen,
            borderRadius: BorderRadius.circular(AppTheme.rLg),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: tint.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(AppTheme.rMd),
                        ),
                        child: Icon(Icons.hub_outlined, size: 20, color: tint),
                      ),
                      const SizedBox(width: 11),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              ctx.name,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: AppTheme.textPrimary,
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 3),
                            // Dua alamat panjang bisa terpotong sama.
                            Tooltip(
                              message: 'Server: '
                                  '${kubeServerLabel(ctx.cluster.server)}',
                              child: _line(Icons.dns_outlined,
                                  kubeServerLabel(ctx.cluster.server),
                                  AppTheme.textMuted),
                            ),
                            const SizedBox(height: 2),
                            _line(Icons.description_outlined, meta,
                                AppTheme.textFaint),
                          ],
                        ),
                      ),
                      AnimatedOpacity(
                        opacity: _hover ? 1 : 0.45,
                        duration: AppTheme.fast,
                        child: GhostIconButton(
                          icon: Icons.tune_rounded,
                          size: 17,
                          tooltip: 'Pengaturan cluster',
                          onTap: widget.onSettings,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Spacer(),
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: _chips(ctx, s),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _chips(KubeContext ctx, ClusterSettings s) {
    final level = s.protection;
    return [
      KubeBadge(
        protectionBadgeText(s),
        color: protectionBadgeColor(s),
        icon: protectionIcon(level),
      ),
      if (widget.bastionLabel != null)
        KubeBadge('via ${widget.bastionLabel}',
            color: AppTheme.violet, icon: Icons.alt_route),
      if (widget.bastionLabel != null &&
          s.serverChanged &&
          s.apiServerViaBastion != null)
        KubeBadge('alamat API lama diabaikan',
            color: AppTheme.warning, icon: Icons.warning_amber_rounded),
      if (ctx.cluster.insecureSkipTlsVerify)
        KubeBadge('tidak aman: TLS tidak diverifikasi',
            color: AppTheme.warning, icon: Icons.warning_amber_rounded),
      if (isUnencrypted(ctx.cluster))
        KubeBadge('tidak aman: tanpa enkripsi (http)',
            color: AppTheme.warning, icon: Icons.warning_amber_rounded),
      if (ctx.user.authProviderName != null)
        KubeBadge('auth-provider lama tidak didukung',
            color: AppTheme.warning, icon: Icons.warning_amber_rounded),
      if (ctx.user.impersonates)
        KubeBadge('impersonation (as) belum didukung',
            color: AppTheme.warning, icon: Icons.warning_amber_rounded),
      if (ctx.user.basicAuthOnly)
        KubeBadge('login nama dan sandi tidak didukung',
            color: AppTheme.warning, icon: Icons.warning_amber_rounded),
    ];
  }

  Widget _line(IconData icon, String text, Color color) {
    return Row(
      children: [
        Icon(icon, size: 11, color: AppTheme.textFaint),
        const SizedBox(width: 5),
        Flexible(
          child: ServerText(
            text,
            style: TextStyle(color: color, fontSize: 11.5),
          ),
        ),
      ],
    );
  }
}

/// Chip berlatar tint (seperti [Pill]) yang teksnya terpotong dengan elipsis
/// bila kartu sempit, bukan meluber.
class KubeBadge extends StatelessWidget {
  const KubeBadge(this.text, {super.key, required this.color, this.icon});
  final String text;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final chip = Container(
      padding: EdgeInsets.fromLTRB(icon == null ? 8 : 6, 3, 8, 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(AppTheme.rPill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 11, color: color),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: color,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
    return Tooltip(message: text, child: chip);
  }
}
