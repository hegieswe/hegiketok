import 'dart:async';
import 'dart:math' as math;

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
import '../kube/server_text.dart';

/// Satu aksi statis di command palette (mis. "Terminal Lokal").
class PaletteCommand {
  const PaletteCommand({
    required this.icon,
    required this.label,
    required this.run,
    this.shortcut,
    this.keywords = '',
    this.disabledReason,
    this.forCluster = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback run;

  /// Petunjuk pintasan di sisi kanan baris (mis. `⌘T`).
  final String? shortcut;

  /// Kata tambahan yang ikut dicocokkan saat mencari (sinonim).
  final String keywords;

  /// Alasan perintah ini tidak bisa dijalankan sekarang; tetap tampil,
  /// nonaktif, supaya alasannya terbaca. null = bisa.
  final String? disabledReason;

  /// Menyebut nama cluster: ditaruh di bawah baris cluster, supaya mengetik
  /// nama cluster lalu Enter tetap membuka cluster-nya.
  final bool forCluster;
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
///
/// Selama Kubernetes belum pernah dipakai di app ini, kubeconfig tidak dibaca
/// sendiri (itu menjalankan shell login); yang tampil satu perintah
/// "Tampilkan cluster Kubernetes…".
/// [openClusters] = konteks yang dipakai tab yang sedang terbuka, per kunci;
/// bisa berbeda dari isi kubeconfig terbaru.
Future<void> showCommandPalette(
  BuildContext context, {
  required void Function(SshHost host) onConnectHost,
  required List<PaletteCommand> commands,
  Map<String, HostLink> hostLinks = const {},
  void Function(KubeContext ctx)? onOpenCluster,
  Map<String, KubeContext> openClusters = const {},
}) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.45),
    builder: (_) => _CommandPalette(
      onConnectHost: onConnectHost,
      commands: commands,
      hostLinks: hostLinks,
      onOpenCluster: onOpenCluster,
      openClusters: openClusters,
    ),
  );
}

/// Konteks Kubernetes yang siap ditampilkan sebagai baris palet.
class _Cluster {
  _Cluster(this.ctx, this.settings, this.file, KubeContext? openAs)
    : open = openAs != null,
      stale = openAs != null && !sameConnection(openAs, ctx);

  /// Sudah punya tab; [stale] = tab itu memakai konfigurasi lama.
  final bool open;
  final bool stale;

  final KubeContext ctx;
  final ClusterSettings settings;

  /// Label berkas asal (pembeda konteks bernama sama).
  final String file;

  String get label => 'Buka cluster: ${ctx.name}';
  String get server => kubeServerLabel(ctx.cluster.server);

  late final String haystack =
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

  /// Perintah yang memuat daftar cluster; palet tetap terbuka.
  static const showClusters = _Entry.command(
    PaletteCommand(
      icon: Icons.hub_outlined,
      label: 'Tampilkan cluster Kubernetes…',
      keywords: 'k8s kube kubeconfig konteks buka',
      run: _nothing,
    ),
  );
  static void _nothing() {}

  final SshHost? host;
  final PaletteCommand? command;
  final _Cluster? cluster;

  /// Tetap sama saat daftarnya disusun ulang. Server termasuk: konteks yang
  /// kini menunjuk ke server lain bukan lagi pilihan yang sama.
  Object get id => host != null
      ? ('host', host!.id)
      : cluster != null
      ? ('cluster', cluster!.ctx.key, cluster!.ctx.cluster.server)
      : command!;

  String get section => host != null
      ? 'HOST'
      : command != null
      ? (command!.forCluster ? 'TERMINAL KUBECTL' : 'AKSI')
      : 'CLUSTER KUBERNETES';
}

class _CommandPalette extends ConsumerStatefulWidget {
  const _CommandPalette({
    required this.onConnectHost,
    required this.commands,
    required this.hostLinks,
    required this.onOpenCluster,
    required this.openClusters,
  });

  final void Function(KubeContext ctx)? onOpenCluster;
  final Map<String, KubeContext> openClusters;
  final void Function(SshHost host) onConnectHost;
  final List<PaletteCommand> commands;
  final Map<String, HostLink> hostLinks;

  @override
  ConsumerState<_CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends ConsumerState<_CommandPalette> {
  final _ctrl = TextEditingController();
  final _scroll = ScrollController();

  String _q = '';

  /// [_Entry.id] baris yang dipilih; null = baris pertama, yang lalu dicatat
  /// di sini. Bukan posisinya: daftar cluster bisa datang atau berubah selagi
  /// palet terbuka, dan Enter harus menjalankan yang tadi disorot. Bila
  /// barisnya hilang, tidak ada yang terpilih sampai pengguna memilih lagi.
  Object? _pick;

  /// Posisi [_pick] pada build terakhir; -1 = tidak ada yang terpilih.
  int _selected = -1;

  /// [_pick] pada build terakhir.
  Object? _shownPick;

  @override
  void initState() {
    super.initState();
    _loadClusters =
        widget.onOpenCluster != null &&
        ref.read(clusterSettingsRepositoryProvider).kubernetesUsed;
    if (_loadClusters) {
      // Pembacaan sebelumnya gagal → coba lagi tiap palet dibuka; saat ada
      // tab lain, palet satu-satunya jalan untuk membuka cluster.
      if (ref.read(kubeconfigProvider).hasError) unawaited(_retry());
    }
  }

  /// Kubeconfig boleh dibaca (lihat [showCommandPalette]).
  bool _loadClusters = false;

  void _showClusters() {
    const q = 'Buka cluster';
    _ctrl.value = const TextEditingValue(
      text: q,
      selection: TextSelection(baseOffset: 0, extentOffset: q.length),
    );
    setState(() {
      _loadClusters = true;
      _q = q;
      _pick = null;
    });
    if (ref.read(kubeconfigProvider).hasError) unawaited(_retry());
  }

  /// Sedang mencoba lagi setelah gagal (galat lama jangan ditampilkan).
  bool _retrying = false;

  Future<void> _retry() async {
    _retrying = true;
    await ref.read(kubeconfigProvider.notifier).reload();
    if (mounted) setState(() => _retrying = false);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    _scroll.dispose();
    super.dispose();
  }

  List<_Cluster> _clusterCache = const [];
  KubeconfigLoad? _cachedLoad;
  Object? _cachedSettings;

  /// Baris cluster; disusun ulang hanya bila kubeconfig atau pengaturan
  /// cluster berubah — bukan tiap ketikan.
  List<_Cluster> _clusters(KubeconfigLoad? load) {
    if (load == null) return const [];
    final saved = ref.watch(clusterSettingsProvider);
    if (identical(load, _cachedLoad) && identical(saved, _cachedSettings)) {
      return _clusterCache;
    }
    _cachedLoad = load;
    _cachedSettings = saved;
    final settings = ref.read(clusterSettingsProvider.notifier);
    final files = contextFileLabels(load.contexts);
    return _clusterCache = [
      for (final c in load.contexts)
        _Cluster(
          c,
          settings.forContext(c),
          files[c.key]!,
          widget.openClusters[c.key],
        ),
    ];
  }

  /// Cluster ditaruh di bawah host dan aksi: mereka bisa datang belakangan,
  /// dan baris-baris itu tidak boleh bergeser di bawah kursor. Hanya perintah
  /// milik cluster ([PaletteCommand.forCluster]) yang ada di bawahnya dan bisa
  /// terdorong turun; pilihannya ikut barisnya (lihat [_pick]).
  List<_Entry> _entries(List<SshHost> hosts, List<_Cluster> clusters) {
    final q = _q.trim();
    Iterable<_Entry> commands({required bool forCluster}) => [
      for (final c in widget.commands)
        if (c.forCluster == forCluster &&
            paletteMatches('${c.label} ${c.keywords}', q))
          _Entry.command(c),
    ];
    return [
      for (final h in hosts)
        if (paletteMatches(
          '${h.label} ${h.host} ${h.username} ${h.tags.join(' ')}',
          q,
        ))
          _Entry.host(h),
      ...commands(forCluster: false),
      if (widget.onOpenCluster != null &&
          !_loadClusters &&
          paletteMatches(
            '${_Entry.showClusters.command!.label} '
            '${_Entry.showClusters.command!.keywords}',
            q,
          ))
        _Entry.showClusters,
      for (final c in clusters)
        if (paletteMatches(c.haystack, q)) _Entry.cluster(c),
      ...commands(forCluster: true),
    ];
  }

  void _run(_Entry entry) {
    if (identical(entry, _Entry.showClusters)) return _showClusters();
    if (entry.command?.disabledReason != null) return;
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

  /// Geser pilihan (melingkar); tanpa pilihan, mulai dari ujung daftar.
  void _move(int delta, List<_Entry> entries) {
    if (entries.isEmpty) return;
    final next = _selected < 0
        ? (delta > 0 ? 0 : entries.length - 1)
        : (_selected + delta) % entries.length;
    setState(() => _pick = entries[next].id);
    _reveal();
  }

  /// Gulir agar baris terpilih terlihat, setelah build berikutnya.
  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || _selected < 0) return;
      // Baris dibangun malas, jadi posisinya dihitung, bukan dicari.
      final top = _selected == 0
          ? 0.0
          : _listPadding + _extents.take(_selected).fold(0.0, (a, b) => a + b);
      var bottom =
          _listPadding + _extents.take(_selected + 1).fold(0.0, (a, b) => a + b);
      // Baris terakhir: sertakan jarak bawah. (maxScrollExtent hanya taksiran
      // selama baris-baris di bawah belum dibangun.)
      if (_selected == _extents.length - 1) bottom += _listPadding;
      final viewport = _scroll.position.viewportDimension;
      if (top < _scroll.offset) {
        _scroll.jumpTo(top);
      } else if (bottom > _scroll.offset + viewport) {
        _scroll.jumpTo(bottom - viewport);
      }
    });
  }

  static const _listPadding = 6.0;
  static const _maxHeight = 480.0;

  /// Tinggi tiap entri (termasuk judul bagian di atasnya) pada build terakhir.
  List<double> _extents = const [];

  bool _startsSection(List<_Entry> entries, int i) =>
      i == 0 || entries[i].section != entries[i - 1].section;

  double _extentOf(List<_Entry> entries, int i, double scale) {
    final e = entries[i];
    final row = e.cluster?.stale ?? false
        ? 68.0
        : e.command == null || e.command!.disabledReason != null
        ? 51.0
        : 44.0;
    return (row + (_startsSection(entries, i) ? 26.0 : 0.0)) * scale;
  }

  @override
  Widget build(BuildContext context) {
    final hosts = ref.watch(hostsProvider).asData?.value ?? const <SshHost>[];
    final kube = !_loadClusters
        ? null
        : ref.watch(kubeconfigProvider);
    final entries = _entries(hosts, _clusters(kube?.value));
    final count = entries.length;
    if (count > 0) _pick ??= entries.first.id;
    final selected = entries.indexWhere((e) => e.id == _pick);
    // Barisnya terdorong oleh perubahan daftar: jangan sampai yang dijalankan
    // Enter tidak terlihat. (Pilihan pengguna sendiri sudah terlihat.)
    if (selected != _selected && _pick == _shownPick) _reveal();
    _selected = selected;
    _shownPick = _pick;
    final scale = math.max(1.0, MediaQuery.textScalerOf(context).scale(1));
    _extents = [for (var i = 0; i < count; i++) _extentOf(entries, i, scale)];
    final listHeight = _extents.fold(_listPadding * 2, (a, b) => a + b);
    // Tepi atas hanya bergantung pada tinggi jendela, bukan pada isi: baris
    // yang sudah tampil tidak bergeser saat cluster menyusul.
    final window = MediaQuery.sizeOf(context).height;
    final top = math.max(12.0, (window - _maxHeight) * 0.275);

    return Container(
      alignment: Alignment.topCenter,
      padding: EdgeInsets.only(top: top, bottom: 12),
      child: Material(
        color: Colors.transparent,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 580, maxHeight: _maxHeight),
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
                    _move(1, entries),
                const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                    _move(-1, entries),
                const SingleActivator(
                  LogicalKeyboardKey.keyN,
                  control: true,
                ): () =>
                    _move(1, entries),
                const SingleActivator(
                  LogicalKeyboardKey.keyP,
                  control: true,
                ): () =>
                    _move(-1, entries),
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
                                _retrying ||
                                (kube != null &&
                                    !kube.hasValue &&
                                    !kube.hasError),
                          )
                        : SizedBox(
                            height: listHeight,
                            child: ListView.builder(
                              controller: _scroll,
                              padding: const EdgeInsets.symmetric(
                                vertical: _listPadding,
                              ),
                              itemCount: count,
                              itemExtentBuilder: (i, _) =>
                                  i < count ? _extents[i] : null,
                              itemBuilder: (_, i) => Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (_startsSection(entries, i))
                                    SizedBox(
                                      height: 26 * scale,
                                      child: _sectionLabel(entries[i].section),
                                    ),
                                  Expanded(
                                    child: _row(entries[i], i, i == selected),
                                  ),
                                ],
                              ),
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
                _pick = null;
                if (_scroll.hasClients) _scroll.jumpTo(0);
              }),
              // Bawaan melepas fokus; Enter yang tidak menjalankan apa-apa tidak
              // boleh mematikan tombol panah.
              onEditingComplete: () {},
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
    } else if (_retrying) {
      text = 'Memuat cluster…';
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
    final disabled = command?.disabledReason != null;
    final subtitle =
        host?.subtitle ??
        command?.disabledReason ??
        (cluster == null ? null : '${cluster.file}  ·  ${cluster.server}');
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      child: MouseRegion(
        // onHover (bukan onEnter): pilihan hanya ikut bila mouse BENAR-BENAR
        // digerakkan, tidak saat daftar bergulir di bawah kursor yang diam.
        onHover: (_) {
          if (_selected != index) setState(() => _pick = entry.id);
        },
        cursor: disabled
            ? SystemMouseCursors.forbidden
            : SystemMouseCursors.click,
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
                      disabled ? Icons.lock_outline_rounded : command!.icon,
                      size: 17,
                      color: disabled
                          ? AppTheme.textFaint
                          : selected ? AppTheme.accent : AppTheme.textMuted,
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
                          color: disabled
                              ? AppTheme.textFaint
                              : AppTheme.textPrimary,
                          fontSize: 13.5,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                        ),
                      ),
                      if (cluster != null)
                        // Dua alamat panjang bisa terpotong sama.
                        Tooltip(
                          message: subtitle!,
                          child: ServerText(
                            subtitle,
                            style: TextStyle(
                              color: AppTheme.textMuted,
                              fontSize: 11.5,
                            ),
                          ),
                        )
                      else if (subtitle != null)
                        Tooltip(
                          // Alasan nonaktif harus bisa dibaca utuh.
                          message: command?.disabledReason ?? '',
                          child: Text(
                            subtitle,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: AppTheme.textMuted,
                              fontSize: 11.5,
                            ),
                          ),
                        ),
                      if (cluster?.stale ?? false)
                        Text(
                          'Terbuka dengan konfigurasi lama',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: AppTheme.warning,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                    ],
                  ),
                ),
                if (cluster != null) ...[
                  const SizedBox(width: 8),
                  if (cluster.open && !cluster.stale) ...[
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
    protectionBadgeText(s),
    color: protectionBadgeColor(s),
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
