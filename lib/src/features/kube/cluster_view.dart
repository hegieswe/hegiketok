import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/cluster_session.dart';
import '../../kube/cluster_settings.dart';
import '../../kube/kube_client.dart';
import '../../kube/kube_errors.dart';
import '../../kube/protection.dart';
import '../../kube/resource_catalog.dart';
import '../../kube/resource_store.dart';
import '../../ssh/handshake_stepper.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import 'namespace_picker.dart';
import 'protection_banner.dart';
import 'resource_table.dart';

/// Lama tab boleh tersembunyi sebelum watch-nya dijeda (spec §7.2.1).
const kHiddenPauseAfter = Duration(minutes: 3);

/// Banyak SelfSubjectAccessReview yang berjalan bersamaan.
const _permConcurrency = 6;

String _hhmm(DateTime t) {
  final l = t.toLocal();
  return '${l.hour.toString().padLeft(2, '0')}:'
      '${l.minute.toString().padLeft(2, '0')}';
}

/// Isi tab cluster: progres koneksi, lalu navigasi kiri (dari discovery),
/// bilah atas (pemilih namespace, saringan), dan tabel yang diperbarui
/// langsung oleh watch. Hanya satu [ResourceStore] hidup per tampilan: ganti
/// tipe/namespace → store lama dilepas (watch-nya berhenti).
class ClusterView extends StatefulWidget {
  const ClusterView({
    super.key,
    required this.session,
    required this.settings,
    this.globalReadOnly = false,
    this.onOpenSettings,
  });

  final ClusterSession session;
  final ClusterSettings settings;

  /// Mode hanya-baca global (berlaku seperti tingkat Hanya-baca).
  final bool globalReadOnly;

  /// Buka dialog pengaturan cluster (tingkat perlindungan, bastion).
  final VoidCallback? onOpenSettings;

  @override
  State<ClusterView> createState() => _ClusterViewState();
}

class _ClusterViewState extends State<ClusterView> {
  ClusterSession get _session => widget.session;

  KubeDiscovery? _discovery;
  List<NavSection> _nav = const [];
  NavEntry? _selected;

  /// Namespace terpilih (kosong = semua); null = belum ditentukan.
  Set<String>? _ns;
  bool _canListAll = false;
  int _initGen = 0;

  ResourceStore? _store;

  /// Hasil SelfSubjectAccessReview `list`: kunci `grup/plural|namespace`.
  final _perm = <String, bool>{};
  int _permGen = 0;

  final _filter = TextEditingController();
  final _filterFocus = FocusNode(debugLabel: 'kube-filter');
  String _query = '';

  bool _visible = true;
  Timer? _hiddenTimer;

  @override
  void initState() {
    super.initState();
    _session.addListener(_onSession);
    HardwareKeyboard.instance.addHandler(_onKey);
    _onSession();
  }

  @override
  void didUpdateWidget(ClusterView old) {
    super.didUpdateWidget(old);
    if (!identical(old.session, widget.session)) {
      old.session.removeListener(_onSession);
      _dropStore(old.session);
      _discovery = null;
      _perm.clear();
      widget.session.addListener(_onSession);
      _onSession();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = Visibility.of(context);
    if (visible == _visible) return;
    _visible = visible;
    _hiddenTimer?.cancel();
    _hiddenTimer = null;
    if (visible) {
      _store?.resume();
    } else {
      // Tab tidak tampil lama: hentikan watch (koneksi ditutup), objek
      // dipertahankan; saat tampil lagi LIST ulang lalu WATCH.
      _hiddenTimer = Timer(kHiddenPauseAfter, () {
        _hiddenTimer = null;
        _store?.pause();
      });
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _hiddenTimer?.cancel();
    _session.removeListener(_onSession);
    _dropStore(_session);
    _filter.dispose();
    _filterFocus.dispose();
    super.dispose();
  }

  // --- Sesi & store --------------------------------------------------------

  void _onSession() {
    if (!mounted) return;
    final d = _session.connected ? _session.discovery : null;
    if (d != null && !identical(d, _discovery)) {
      _discovery = d;
      _store = null; // store koneksi lama sudah dibuang sesi
      _perm.clear();
      unawaited(_initBrowser(d));
    } else if (d == null && _discovery != null) {
      _discovery = null;
      _store = null;
    }
    setState(() {});
  }

  Future<void> _initBrowser(KubeDiscovery d) async {
    final gen = ++_initGen;
    _nav = buildNavigation(d);
    final entries = [for (final s in _nav) ...s.entries];
    final pods = entries
        .where((e) => e.type.group.isEmpty && e.type.plural == 'pods')
        .firstOrNull;
    _selected = _selected == null
        ? (pods ?? entries.firstOrNull)
        : entries.where((e) => e.type == _selected!.type).firstOrNull ??
              pods ??
              entries.firstOrNull;
    final keep = _ns;
    final (ns, canAll) = await _defaultNamespaces(pods?.type);
    if (!mounted || gen != _initGen || !_session.connected) return;
    setState(() {
      _canListAll = canAll;
      // Sambung ulang: pertahankan pilihan pengguna.
      _ns = keep ?? ns;
    });
    _openStore();
    unawaited(_checkPermissions());
  }

  /// Pilihan awal: namespace konteks bila ada; selain itu semua namespace
  /// bila boleh list lintas namespace; selain itu `default`.
  Future<(Set<String>, bool)> _defaultNamespaces(KubeResourceType? pods) async {
    var canAll = false;
    final client = _session.client;
    if (!_session.namespacesFromFallback && client != null) {
      if (pods == null) {
        canAll = true;
      } else {
        try {
          canAll = await client.can('list', pods);
        } catch (_) {
          // Tanpa jawaban izin: coba saja; galatnya tampil di tabel.
          canAll = true;
        }
      }
    }
    final own = _session.context.namespace;
    if (own != null && own.isNotEmpty) return ({own}, canAll);
    if (canAll) return (<String>{}, true);
    final known = _session.namespaces;
    final fallback = known.isEmpty || known.contains('default')
        ? 'default'
        : known.first;
    return ({fallback}, false);
  }

  void _openStore() {
    final entry = _selected;
    final ns = _ns;
    if (entry == null || ns == null || !_session.connected) return;
    final old = _store;
    final next = _session.store(entry.type, ns);
    if (identical(old, next)) return;
    if (old != null) {
      old.removeListener(_onStore);
      _session.release(old);
    }
    next.addListener(_onStore);
    if (!_visible && _hiddenTimer == null) next.pause();
    setState(() => _store = next);
  }

  void _dropStore(ClusterSession session) {
    final s = _store;
    _store = null;
    if (s == null) return;
    if (!s.disposed) s.removeListener(_onStore);
    if (!session.disposed) session.release(s);
  }

  void _onStore() {
    if (mounted) setState(() {});
  }

  void _select(NavEntry e) {
    if (_deniedReason(e) != null) return;
    if (_selected?.type == e.type) return;
    setState(() => _selected = e);
    _openStore();
  }

  void _setNamespaces(Set<String> ns) {
    if (_ns != null && ns.length == _ns!.length && ns.containsAll(_ns!)) {
      return;
    }
    setState(() => _ns = ns);
    _openStore();
    unawaited(_checkPermissions());
  }

  // --- Izin ----------------------------------------------------------------

  static String _permKey(KubeResourceType t, String? ns) =>
      '${t.group}/${t.plural}|${ns ?? '*'}';

  List<String?> get _targets {
    final ns = _ns;
    if (ns == null || ns.isEmpty) return const [null];
    return ns.toList()..sort();
  }

  Future<void> _checkPermissions() async {
    final client = _session.client;
    if (client == null) return;
    final gen = ++_permGen;
    final jobs = <(KubeResourceType, String?)>[];
    for (final s in _nav) {
      for (final e in s.entries) {
        final targets = e.type.namespaced ? _targets : const <String?>[null];
        for (final t in targets) {
          if (!_perm.containsKey(_permKey(e.type, t))) jobs.add((e.type, t));
        }
      }
    }
    var next = 0;
    Future<void> worker() async {
      while (next < jobs.length) {
        if (gen != _permGen || !mounted || _session.disposed) return;
        final (type, ns) = jobs[next++];
        bool allowed;
        try {
          allowed = await client.can('list', type, namespace: ns);
        } catch (_) {
          // Tidak tahu → jangan menonaktifkan; galat LIST (bila ada) tetap
          // tampil dengan alasannya.
          allowed = true;
        }
        _perm[_permKey(type, ns)] = allowed;
      }
    }

    await Future.wait([for (var i = 0; i < _permConcurrency; i++) worker()]);
    if (mounted && gen == _permGen) setState(() {});
  }

  /// Alasan entri navigasi nonaktif, atau null bila boleh dibuka.
  String? _deniedReason(NavEntry e) {
    final t = e.type;
    if (!t.namespaced) {
      return _perm[_permKey(t, null)] == false
          ? 'Tidak ada izin list ${t.plural} di tingkat cluster'
          : null;
    }
    final targets = _targets;
    if (!targets.every((ns) => _perm[_permKey(t, ns)] == false)) return null;
    final where = targets.first == null
        ? 'di semua namespace'
        : 'di ${targets.join(', ')}';
    return 'Tidak ada izin list ${t.plural} $where';
  }

  // --- Keyboard ------------------------------------------------------------

  bool _onKey(KeyEvent e) {
    if (e is! KeyDownEvent || e.logicalKey != LogicalKeyboardKey.slash) {
      return false;
    }
    if (!mounted || !_visible || _store == null) return false;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    final kb = HardwareKeyboard.instance;
    if (kb.isMetaPressed || kb.isControlPressed || kb.isAltPressed) {
      return false;
    }
    // Sedang mengetik di kolom teks mana pun (termasuk saringan ini).
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx != null &&
        (ctx.widget is EditableText ||
            ctx.findAncestorStateOfType<EditableTextState>() != null)) {
      return false;
    }
    _filterFocus.requestFocus();
    _filter.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _filter.text.length,
    );
    return true;
  }

  // --- Tampilan ------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final level = widget.settings.protection;
    final prod = level == ProtectionLevel.production;
    final banner =
        ProtectionBanner.needed(level, globalReadOnly: widget.globalReadOnly)
        ? ProtectionBanner(
            level: level,
            contextName: _session.context.name,
            globalReadOnly: widget.globalReadOnly,
            suggested: prod && !widget.settings.protectionConfirmed,
            onOpenSettings: widget.onOpenSettings,
          )
        : null;
    return Container(
      key: const Key('kube.frame'),
      color: AppTheme.bg,
      foregroundDecoration: prod
          ? BoxDecoration(border: Border.all(color: AppTheme.danger, width: 2))
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ?banner,
          Expanded(child: _content()),
        ],
      ),
    );
  }

  Widget _content() {
    final s = _session;
    if (s.failure != null) return _connectFailed(s.failure!);
    if (!s.connected) {
      return HandshakeLoading(
        progress: s.progress,
        title: 'Menyambungkan ke ${s.context.name}…',
      );
    }
    if (_nav.isEmpty && _discovery != null) {
      return PanelMessage(
        icon: Icons.inventory_2_outlined,
        title: 'Tidak ada jenis resource yang bisa ditampilkan',
        message:
            'API server tidak mengumumkan jenis resource yang bisa di-list '
            'oleh akun ini.',
      );
    }
    return LayoutBuilder(
      builder: (context, c) => Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Jendela sempit: navigasi lebih ramping agar tabel tetap lega.
          _navPane(width: c.maxWidth < 760 ? 168 : 212),
          Expanded(child: _main()),
        ],
      ),
    );
  }

  Widget _connectFailed(KubeFailure f) {
    return Container(
      color: AppTheme.bg,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: AppTheme.danger.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(AppTheme.rMd),
                  ),
                  child: Icon(
                    Icons.link_off_rounded,
                    size: 18,
                    color: AppTheme.danger,
                  ),
                ),
                const SizedBox(width: 12),
                Flexible(
                  child: Text(
                    'Gagal tersambung ke ${_session.context.name}',
                    style: TextStyle(
                      color: AppTheme.textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            HandshakeStepper(
              progress: _session.progress,
              showFailureDetail: false,
            ),
            const SizedBox(height: 14),
            Text(
              f.message,
              style: TextStyle(color: AppTheme.textPrimary, fontSize: 13),
            ),
            if (f.hint != null) ...[
              const SizedBox(height: 6),
              Text(
                f.hint!,
                style: TextStyle(color: AppTheme.textMuted, fontSize: 12.5),
              ),
            ],
            const SizedBox(height: 18),
            Row(
              children: [
                OutlinedButton.icon(
                  onPressed: () => unawaited(_session.connect()),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppTheme.textPrimary,
                    side: BorderSide(color: AppTheme.border),
                  ),
                  icon: const Icon(Icons.refresh_rounded, size: 15),
                  label: const Text('Coba lagi'),
                ),
                if (widget.onOpenSettings != null) ...[
                  const SizedBox(width: 8),
                  TextButton.icon(
                    onPressed: widget.onOpenSettings,
                    style: TextButton.styleFrom(
                      foregroundColor: AppTheme.textMuted,
                    ),
                    icon: const Icon(Icons.tune_rounded, size: 15),
                    label: const Text('Pengaturan cluster'),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  // --- Navigasi kiri -------------------------------------------------------

  Widget _navPane({required double width}) {
    final version = _session.version?.gitVersion;
    return Container(
      width: width,
      decoration: BoxDecoration(
        color: AppTheme.surface,
        border: Border(right: BorderSide(color: AppTheme.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 14, 12, 10),
            child: Row(
              children: [
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: AppTheme.accentSoft,
                    borderRadius: BorderRadius.circular(AppTheme.rSm),
                  ),
                  child: Icon(
                    Icons.hub_outlined,
                    size: 15,
                    color: AppTheme.accent,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _session.context.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppTheme.textPrimary,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (version != null && version.isNotEmpty)
                        Text(
                          'Kubernetes $version',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: AppTheme.textFaint,
                            fontSize: 11,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: AppTheme.border),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 12),
              children: [
                for (final s in _nav) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 12, 8, 5),
                    child: SectionLabel(s.title),
                  ),
                  for (final e in s.entries)
                    _NavItem(
                      key: Key('kube.nav.${e.type.group}/${e.type.plural}'),
                      label: e.label,
                      subtitle: e.group,
                      selected: _selected?.type == e.type,
                      deniedReason: _deniedReason(e),
                      onTap: () => _select(e),
                    ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  // --- Area utama ----------------------------------------------------------

  Widget _main() {
    final entry = _selected;
    final store = _store;
    if (entry == null || store == null || _ns == null) {
      return Center(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: AppTheme.accent,
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _toolbar(entry, store),
        ..._notices(store),
        Expanded(child: _body(entry, store)),
      ],
    );
  }

  Widget _toolbar(NavEntry entry, ResourceStore store) {
    final type = entry.type;
    final heading = Row(
      children: [
        Flexible(
          child: Text(
            entry.label,
            key: const Key('kube.title'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: AppTheme.textPrimary,
              fontSize: 15,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Text(
          '${store.items.length} ${type.plural}',
          maxLines: 1,
          style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
        ),
        const SizedBox(width: 12),
        _LiveChip(store: store),
      ],
    );
    final scope = type.namespaced
        ? NamespacePicker(
            namespaces: _session.namespaces,
            selected: _ns!,
            canListAll: _canListAll,
            allDeniedReason: _canListAll
                ? null
                : 'Tidak ada izin melihat semua namespace',
            onChanged: _setNamespaces,
          )
        : Tooltip(
            message: 'Tipe ini tidak ber-namespace',
            child: Pill(
              'tingkat cluster',
              color: AppTheme.textMuted,
              icon: Icons.public_rounded,
            ),
          );
    final filter = SearchField(
      key: const Key('kube.filter'),
      hint: 'Saring…   ( / )',
      controller: _filter,
      focusNode: _filterFocus,
      onChanged: (v) => setState(() => _query = v),
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      child: LayoutBuilder(
        builder: (context, c) {
          // Sempit: dua baris (judul, lalu namespace + saringan).
          if (c.maxWidth < 640) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(height: 32, child: heading),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Flexible(child: scope),
                    const SizedBox(width: 8),
                    Expanded(child: filter),
                  ],
                ),
              ],
            );
          }
          return SizedBox(
            height: 36,
            child: Row(
              children: [
                Expanded(child: heading),
                const SizedBox(width: 10),
                // Lebar pemilih sudah dibatasi sendiri (maks 220).
                scope,
                const SizedBox(width: 10),
                SizedBox(width: 240, child: filter),
              ],
            ),
          );
        },
      ),
    );
  }

  List<Widget> _notices(ResourceStore store) {
    final items = store.items;
    final failures = store.failures;
    // Tanpa objek + galat: ditampilkan penuh di badan (bukan pita).
    if (items.isEmpty && failures.isNotEmpty) return const [];
    final out = <Widget>[];
    final since = store.staleSince;
    if (since != null && !store.live) {
      out.add(
        _Notice(
          icon: Icons.schedule_rounded,
          color: AppTheme.warning,
          text:
              'Data mungkin usang sejak ${_hhmm(since)} — pantauan terputus; '
              'menyambung ulang otomatis. Baris yang tampil adalah data '
              'terakhir yang diketahui.',
        ),
      );
    }
    for (final e in failures.entries) {
      final f = e.value;
      out.add(
        _Notice(
          icon: Icons.error_outline_rounded,
          color: AppTheme.danger,
          text: e.key == null
              ? f.full
              : 'ns ${e.key}: tidak bisa dipantau — ${f.message}',
          tooltip: f.full,
          actionLabel: 'Coba lagi',
          onAction: () => unawaited(store.retry()),
        ),
      );
    }
    return out;
  }

  Widget _body(NavEntry entry, ResourceStore store) {
    final items = store.items;
    final type = entry.type;
    if (items.isEmpty) {
      final failures = store.failures;
      if (failures.isNotEmpty) {
        final first = failures.entries.first;
        final f = first.value;
        return PanelMessage(
          icon: f.kind == KubeFailureKind.forbidden
              ? Icons.lock_outline_rounded
              : Icons.error_outline_rounded,
          iconColor: AppTheme.danger,
          title: 'Gagal memuat ${entry.label}',
          message: failures.length > 1 || first.key != null
              ? [
                  for (final e in failures.entries)
                    e.key == null
                        ? e.value.full
                        : 'ns ${e.key}: ${e.value.full}',
                ].join('\n')
              : f.full,
          actionLabel: 'Coba lagi',
          onAction: () => unawaited(store.retry()),
        );
      }
      if (store.loading || !store.complete) {
        return Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: AppTheme.accent,
                ),
              ),
              const SizedBox(width: 10),
              Text(
                'Memuat ${type.plural}…',
                style: TextStyle(color: AppTheme.textMuted, fontSize: 13),
              ),
            ],
          ),
        );
      }
      final ns = _ns!;
      final where = !type.namespaced
          ? 'di cluster ini'
          : ns.isEmpty
          ? 'di semua namespace'
          : 'di namespace ${(ns.toList()..sort()).join(', ')}';
      return PanelMessage(
        icon: Icons.inbox_outlined,
        message: 'Tidak ada ${type.plural} $where.',
      );
    }
    final failed = store.failures;
    return ResourceTable(
      type: type,
      items: items,
      query: _query,
      staleAll:
          failed.containsKey(null) ||
          (store.staleSince != null && !store.live && failed.isEmpty),
      staleNamespaces: failed.keys.toSet(),
    );
  }
}

/// Indikator kecil keadaan data: langsung / memuat / usang.
class _LiveChip extends StatelessWidget {
  const _LiveChip({required this.store});
  final ResourceStore store;

  @override
  Widget build(BuildContext context) {
    final Color color;
    final String label;
    final String tip;
    Widget? lead;
    if (store.loading) {
      color = AppTheme.textMuted;
      label = 'Memuat…';
      tip = 'Daftar sedang diambil bertahap';
      lead = SizedBox(
        width: 10,
        height: 10,
        child: CircularProgressIndicator(strokeWidth: 1.5, color: color),
      );
    } else if (store.live) {
      color = AppTheme.success;
      label = 'Langsung';
      tip = 'Perubahan di cluster langsung tampil';
    } else if (store.failures.isNotEmpty) {
      color = AppTheme.danger;
      label = store.items.isEmpty ? 'Gagal' : 'Sebagian';
      tip = 'Sebagian data tidak bisa dipantau';
    } else if (store.staleSince != null) {
      color = AppTheme.warning;
      label = 'Usang';
      tip = 'Pantauan terputus; menyambung ulang';
    } else {
      color = AppTheme.textFaint;
      label = 'Menunggu';
      tip = 'Belum dipantau';
    }
    return Tooltip(
      message: tip,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          lead ?? StatusDot(color, size: 7),
          const SizedBox(width: 6),
          Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

/// Satu baris pemberitahuan di atas tabel.
class _Notice extends StatelessWidget {
  const _Notice({
    required this.icon,
    required this.color,
    required this.text,
    this.tooltip,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final Color color;
  final String text;
  final String? tooltip;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final row = Container(
      constraints: const BoxConstraints(minHeight: 34),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        border: Border(bottom: BorderSide(color: color.withValues(alpha: 0.3))),
      ),
      child: Row(
        children: [
          Icon(icon, size: 15, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: AppTheme.textPrimary, fontSize: 12),
            ),
          ),
          if (onAction != null)
            KubeInlineButton(
              label: actionLabel ?? 'Coba lagi',
              color: color,
              onTap: onAction!,
            ),
        ],
      ),
    );
    final tip = tooltip;
    return tip == null ? row : Tooltip(message: tip, child: row);
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.subtitle,
    this.deniedReason,
  });

  final String label;
  final String? subtitle;
  final bool selected;
  final String? deniedReason;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final denied = deniedReason != null;
    final color = denied
        ? AppTheme.textFaint
        : selected
        ? AppTheme.accent
        : AppTheme.textPrimary;
    final item = Material(
      color: selected ? AppTheme.accentSoft : Colors.transparent,
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      child: InkWell(
        onTap: denied ? null : onTap,
        mouseCursor: denied
            ? SystemMouseCursors.forbidden
            : SystemMouseCursors.click,
        borderRadius: BorderRadius.circular(AppTheme.rSm),
        child: Container(
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          alignment: Alignment.centerLeft,
          child: Row(
            children: [
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: color,
                    fontSize: 12.5,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
              if (denied) ...[
                const SizedBox(width: 6),
                Icon(
                  Icons.lock_outline_rounded,
                  size: 12,
                  color: AppTheme.textFaint,
                ),
              ],
            ],
          ),
        ),
      ),
    );
    if (denied) return Tooltip(message: deniedReason!, child: item);
    if (subtitle != null) return Tooltip(message: subtitle!, child: item);
    return item;
  }
}
