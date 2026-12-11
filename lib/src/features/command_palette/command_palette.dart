import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/host_providers.dart';
import '../../kube/cluster_settings.dart';
import '../../kube/kube_providers.dart';
import '../../kube/kubeconfig.dart';
import '../../kube/protection.dart';
import '../../models/ssh_host.dart';
import '../../session/link_state.dart';
import '../../theme/app_theme.dart';
import '../../util/search.dart';
import '../hosts/host_sidebar.dart' show hostOsColor, hostOsIcon;
import '../hosts/host_status_badge.dart';
import '../kube/cluster_settings_dialog.dart';
import '../kube/kube_home.dart' show KubeBadge;

/// Satu aksi statis di command palette (mis. "Terminal Lokal").
class PaletteCommand {
  const PaletteCommand({
    required this.icon,
    required this.label,
    required this.run,
    this.shortcut,
    this.keywords = '',
  });

  final IconData icon;
  final String label;
  final VoidCallback run;

  /// Petunjuk pintasan di sisi kanan baris (mis. `⌘T`).
  final String? shortcut;

  /// Kata tambahan yang ikut dicocokkan saat mencari (sinonim).
  final String keywords;
}

/// Aturan pencocokan palet (lihat [matchesAllTokens]).
bool paletteMatches(String haystack, String query) =>
    matchesAllTokens(haystack, query);

/// Tampilkan command palette (⌘K): cari host untuk connect + aksi cepat.
///
/// Sepenuhnya bisa dipakai dari keyboard: ketik untuk menyaring, ↑/↓ memilih,
/// Enter menjalankan, Esc menutup.
///
/// Dengan [onOpenCluster], konteks Kubernetes ikut ditawarkan. Kubeconfig
/// (berkas lokal) baru dibaca saat palet pertama kali dibuka, di latar
/// belakang; tidak ada cluster yang dihubungi sampai salah satunya dipilih.
/// [openClusterKeys] = konteks yang sudah punya tab.
Future<void> showCommandPalette(
  BuildContext context, {
  required void Function(SshHost host) onConnectHost,
  required List<PaletteCommand> commands,
  Map<String, HostLink> hostLinks = const {},
  void Function(KubeContext ctx)? onOpenCluster,
  Set<String> openClusterKeys = const {},
}) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.45),
    builder: (_) => _CommandPalette(
      onConnectHost: onConnectHost,
      commands: commands,
      hostLinks: hostLinks,
      onOpenCluster: onOpenCluster,
      openClusterKeys: openClusterKeys,
    ),
  );
}

/// Konteks Kubernetes yang siap ditampilkan sebagai baris palet.
class _Cluster {
  const _Cluster(this.ctx, this.settings, this.file);

  final KubeContext ctx;
  final ClusterSettings settings;

  /// Label berkas asal (pembeda konteks bernama sama).
  final String file;

  String get label => 'Buka cluster: ${ctx.name}';
  String get server => kubeServerLabel(ctx.cluster.server);

  String get haystack =>
      '$label ${ctx.cluster.name} $server $file ${ctx.namespace ?? ''} '
      '${settings.protection.label} kubernetes k8s kube konteks';
}

/// Satu baris yang bisa dipilih: host, perintah, ATAU cluster.
class _Entry {
  const _Entry.host(SshHost this.host) : command = null, cluster = null;
  const _Entry.command(PaletteCommand this.command)
    : host = null,
      cluster = null;
  const _Entry.cluster(_Cluster this.cluster) : host = null, command = null;

  final SshHost? host;
  final PaletteCommand? command;
  final _Cluster? cluster;

  String get section => host != null
      ? 'HOST'
      : command != null
      ? 'AKSI'
      : 'CLUSTER KUBERNETES';
}

class _CommandPalette extends ConsumerStatefulWidget {
  const _CommandPalette({
    required this.onConnectHost,
    required this.commands,
    required this.hostLinks,
    required this.onOpenCluster,
    required this.openClusterKeys,
  });

  final void Function(KubeContext ctx)? onOpenCluster;
  final Set<String> openClusterKeys;
  final void Function(SshHost host) onConnectHost;
  final List<PaletteCommand> commands;
  final Map<String, HostLink> hostLinks;

  @override
  ConsumerState<_CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends ConsumerState<_CommandPalette> {
  final _ctrl = TextEditingController();
  final _scroll = ScrollController();

  /// Menempel pada baris terpilih supaya bisa digulir agar terlihat.
  final _selectedKey = GlobalKey();

  String _q = '';
  int _selected = 0;

  @override
  void initState() {
    super.initState();
    if (widget.onOpenCluster != null) {
      // Pembacaan sebelumnya gagal → coba lagi tiap palet dibuka; saat ada
      // tab lain, palet satu-satunya jalan untuk membuka cluster.
      if (ref.read(kubeconfigProvider).hasError) {
        unawaited(ref.read(kubeconfigProvider.notifier).reload());
      }
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    _scroll.dispose();
    super.dispose();
  }

  List<_Cluster> _clusters(KubeconfigLoad? load) {
    if (load == null) return const [];
    ref.watch(clusterSettingsProvider);
    final settings = ref.read(clusterSettingsProvider.notifier);
    final files = contextFileLabels(load.contexts);
    return [
      for (final c in load.contexts)
        _Cluster(c, settings.forContext(c), files[c.key]!),
    ];
  }

  /// Cluster ditaruh PALING BAWAH: mereka bisa datang belakangan, dan baris
  /// yang sudah tampil (juga pilihan saat itu) tidak boleh bergeser di bawah
  /// kursor atau tombol Enter.
  List<_Entry> _entries(List<SshHost> hosts, List<_Cluster> clusters) {
    final q = _q.trim();
    return [
      for (final h in hosts)
        if (paletteMatches(
          '${h.label} ${h.host} ${h.username} ${h.tags.join(' ')}',
          q,
        ))
          _Entry.host(h),
      for (final c in widget.commands)
        if (paletteMatches('${c.label} ${c.keywords}', q)) _Entry.command(c),
      for (final c in clusters)
        if (paletteMatches(c.haystack, q)) _Entry.cluster(c),
    ];
  }

  void _run(_Entry entry) {
    Navigator.of(context).pop();
    final host = entry.host;
    if (host != null) {
      widget.onConnectHost(host);
    } else if (entry.cluster != null) {
      widget.onOpenCluster!(entry.cluster!.ctx);
    } else {
      entry.command!.run();
    }
  }

  /// Geser pilihan (melingkar) lalu gulir agar baris terpilih terlihat.
  void _move(int delta, int count) {
    if (count == 0) return;
    final previous = _selected;
    setState(() => _selected = (_selected + delta) % count);
    final forward = _selected > previous;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_selected == 0 && _scroll.hasClients) {
        // Baris pertama: gulir sampai puncak supaya judul bagian ikut tampil.
        _scroll.jumpTo(0);
        return;
      }
      final ctx = _selectedKey.currentContext;
      if (ctx == null) return;
      Scrollable.ensureVisible(
        ctx,
        alignmentPolicy: forward
            ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
            : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final hosts = ref.watch(hostsProvider).asData?.value ?? const <SshHost>[];
    final kube = widget.onOpenCluster == null
        ? null
        : ref.watch(kubeconfigProvider);
    final entries = _entries(hosts, _clusters(kube?.value));
    final count = entries.length;
    final selected = count == 0 ? -1 : _selected.clamp(0, count - 1);

    return Align(
      alignment: const Alignment(0, -0.45),
      child: Material(
        color: Colors.transparent,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 580, maxHeight: 480),
          child: Container(
            decoration: BoxDecoration(
              color: AppTheme.surfaceHigh,
              borderRadius: BorderRadius.circular(AppTheme.rLg),
              border: Border.all(color: AppTheme.border),
              boxShadow: AppTheme.softShadow(AppTheme.current),
            ),
            clipBehavior: Clip.antiAlias,
            // Panah ditangkap di sini — sebelum kolom teks memakainya untuk
            // memindahkan kursor.
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                    _move(1, count),
                const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                    _move(-1, count),
                const SingleActivator(
                  LogicalKeyboardKey.keyN,
                  control: true,
                ): () =>
                    _move(1, count),
                const SingleActivator(
                  LogicalKeyboardKey.keyP,
                  control: true,
                ): () =>
                    _move(-1, count),
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _searchRow(
                    onSubmit: () {
                      if (selected >= 0) _run(entries[selected]);
                    },
                  ),
                  Divider(height: 1, color: AppTheme.border),
                  Flexible(
                    child: count == 0
                        ? _empty(
                            loading:
                                kube != null && !kube.hasValue && !kube.hasError,
                          )
                        : SingleChildScrollView(
                            controller: _scroll,
                            padding: const EdgeInsets.symmetric(vertical: 6),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (var i = 0; i < count; i++) ...[
                                  if (i == 0 ||
                                      entries[i].section !=
                                          entries[i - 1].section)
                                    _sectionLabel(entries[i].section),
                                  _row(entries[i], i, i == selected),
                                ],
                              ],
                            ),
                          ),
                  ),
                  Divider(height: 1, color: AppTheme.border),
                  _footer(count, kube),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _searchRow({required VoidCallback onSubmit}) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 14, 10),
      child: Row(
        children: [
          Icon(Icons.search_rounded, size: 18, color: AppTheme.textMuted),
          const SizedBox(width: 10),
          Expanded(
            child: TextField(
              key: const Key('palette.search'),
              controller: _ctrl,
              autofocus: true,
              style: TextStyle(color: AppTheme.textPrimary, fontSize: 15),
              decoration: InputDecoration(
                border: InputBorder.none,
                isDense: true,
                hintText: 'Cari host, cluster, atau perintah…',
                hintStyle: TextStyle(color: AppTheme.textFaint, fontSize: 15),
              ),
              onChanged: (v) => setState(() {
                _q = v;
                _selected = 0;
                if (_scroll.hasClients) _scroll.jumpTo(0);
              }),
              onSubmitted: (_) => onSubmit(),
            ),
          ),
          const _Kbd('esc'),
        ],
      ),
    );
  }

  /// [loading]: daftar cluster masih dibaca — jangan bilang "tidak ada".
  Widget _empty({required bool loading}) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          loading ? Icons.hub_outlined : Icons.search_off_rounded,
          size: 26,
          color: AppTheme.textFaint,
        ),
        const SizedBox(height: 10),
        Text(
          loading
              ? 'Memuat daftar cluster…'
              : 'Tidak ada hasil untuk "${_q.trim()}"',
          textAlign: TextAlign.center,
          style: TextStyle(color: AppTheme.textMuted, fontSize: 13),
        ),
      ],
    ),
  );

  /// Keadaan daftar cluster di kaki palet (tanpa menggeser baris): sedang
  /// dibaca, gagal, atau ada berkas yang bermasalah.
  Widget _kubeNote(AsyncValue<KubeconfigLoad>? kube) {
    final String text;
    String? detail;
    if (kube == null) {
      return const SizedBox.shrink();
    } else if (kube.hasError) {
      text = 'Kubeconfig gagal dibaca';
      detail = '${kube.error}';
    } else if (!kube.hasValue) {
      text = 'Memuat cluster…';
    } else {
      final problems = kube.requireValue.problems;
      if (problems.isEmpty) return const SizedBox.shrink();
      text = '${problems.length} berkas kubeconfig bermasalah';
      detail = [
        for (final p in problems) '${fileNameOf(p.path)}: ${p.message}',
      ].join('\n');
    }
    final row = Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        if (detail != null) ...[
          Icon(Icons.warning_amber_rounded, size: 13, color: AppTheme.warning),
          const SizedBox(width: 5),
        ],
        Flexible(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: AppTheme.textMuted, fontSize: 11),
          ),
        ),
      ],
    );
    return detail == null ? row : Tooltip(message: detail, child: row);
  }

  Widget _footer(int count, AsyncValue<KubeconfigLoad>? kube) {
    Widget hint(String key, String label) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _Kbd(key),
        const SizedBox(width: 6),
        Text(label, style: TextStyle(color: AppTheme.textFaint, fontSize: 11)),
      ],
    );
    return Container(
      color: AppTheme.surface,
      padding: const EdgeInsets.fromLTRB(14, 7, 14, 7),
      child: Row(
        children: [
          hint('↑↓', 'pilih'),
          const SizedBox(width: 14),
          hint('⏎', 'buka'),
          const SizedBox(width: 14),
          Expanded(child: _kubeNote(kube)),
          const SizedBox(width: 14),
          Text(
            count == 0 ? '' : '$count hasil',
            style: TextStyle(color: AppTheme.textFaint, fontSize: 11),
          ),
        ],
      ),
    );
  }

  Widget _sectionLabel(String t) => Padding(
    padding: const EdgeInsets.fromLTRB(18, 8, 16, 4),
    child: Text(
      t,
      style: TextStyle(
        color: AppTheme.textFaint,
        fontSize: 10.5,
        fontWeight: FontWeight.w700,
        letterSpacing: 0.6,
      ),
    ),
  );

  Widget _row(_Entry entry, int index, bool selected) {
    final host = entry.host;
    final command = entry.command;
    final cluster = entry.cluster;
    final subtitle =
        host?.subtitle ??
        (cluster == null ? null : '${cluster.file}  ·  ${cluster.server}');
    final open =
        cluster != null && widget.openClusterKeys.contains(cluster.ctx.key);
    return Padding(
      key: selected ? _selectedKey : null,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      child: MouseRegion(
        // onHover (bukan onEnter): pilihan hanya ikut bila mouse BENAR-BENAR
        // digerakkan, tidak saat daftar bergulir di bawah kursor yang diam.
        onHover: (_) {
          if (_selected != index) setState(() => _selected = index);
        },
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _run(entry),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: selected ? AppTheme.accentSoft : Colors.transparent,
              borderRadius: BorderRadius.circular(AppTheme.rSm),
            ),
            child: Row(
              children: [
                if (host != null)
                  _hostIcon(host)
                else if (cluster != null)
                  _clusterIcon(cluster)
                else
                  SizedBox(
                    width: 28,
                    height: 28,
                    child: Icon(
                      command!.icon,
                      size: 17,
                      color: selected ? AppTheme.accent : AppTheme.textMuted,
                    ),
                  ),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        host?.label ?? cluster?.label ?? command!.label,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppTheme.textPrimary,
                          fontSize: 13.5,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                        ),
                      ),
                      if (subtitle != null)
                        Text(
                          subtitle,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: AppTheme.textMuted,
                            fontSize: 11.5,
                          ),
                        ),
                    ],
                  ),
                ),
                if (cluster != null) ...[
                  const SizedBox(width: 8),
                  if (open) ...[
                    Text(
                      'Sudah terbuka',
                      style: TextStyle(color: AppTheme.textFaint, fontSize: 11),
                    ),
                    const SizedBox(width: 8),
                  ],
                  // Selalu tampil (bukan hanya saat terpilih): cluster
                  // produksi harus dikenali sebelum dibuka.
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 180),
                    child: _protectionBadge(cluster.settings),
                  ),
                ] else if (host != null && selected) ...[
                  const SizedBox(width: 8),
                  Text(
                    'Sambungkan',
                    style: TextStyle(color: AppTheme.textFaint, fontSize: 11),
                  ),
                  const SizedBox(width: 6),
                  const _Kbd('⏎'),
                ] else if (command?.shortcut != null) ...[
                  const SizedBox(width: 8),
                  _Kbd(command!.shortcut!),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _protectionBadge(ClusterSettings s) => KubeBadge(
    s.protection == ProtectionLevel.production && !s.protectionConfirmed
        ? '${s.protection.label} (disarankan)'
        : s.protection.label,
    color: protectionColor(s.protection),
    icon: protectionIcon(s.protection),
  );

  Widget _clusterIcon(_Cluster cluster) {
    final level = cluster.settings.protection;
    final color = level == ProtectionLevel.careful
        ? AppTheme.accent
        : protectionColor(level);
    return Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(7),
      ),
      child: Icon(Icons.hub_outlined, size: 15, color: color),
    );
  }

  /// Ikon OS berwarna + lencana status koneksi (sama seperti di sidebar).
  Widget _hostIcon(SshHost host) {
    final color = hostOsColor(host);
    return SizedBox(
      width: 28,
      height: 28,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(7),
            ),
            child: Icon(hostOsIcon(host), size: 15, color: color),
          ),
          Positioned(
            right: -3,
            bottom: -3,
            child: HostStatusBadge(
              status: widget.hostLinks[host.id] ?? HostLink.idle,
              size: 9,
            ),
          ),
        ],
      ),
    );
  }
}

/// "Tombol keyboard" kecil untuk petunjuk pintasan.
class _Kbd extends StatelessWidget {
  const _Kbd(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: AppTheme.surfaceInput,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: AppTheme.border),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: AppTheme.textMuted,
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          height: 1.25,
        ),
      ),
    );
  }
}
