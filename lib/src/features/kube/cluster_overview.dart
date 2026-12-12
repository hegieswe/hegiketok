import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../kube/cluster_session.dart';
import '../../kube/kube_client.dart';
import '../../kube/kube_errors.dart';
import '../../kube/overview.dart';
import '../../kube/relations.dart';
import '../../kube/resource_columns.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import 'protection_banner.dart' show KubeInlineButton;
import 'resource_table.dart' show objectKey, severityColor;

/// Baris yang tampil sebelum daftar dibentangkan.
const _collapsedRows = 8;

/// Node yang dirinci di kartu Pemakaian (paling sibuk dulu).
const _usageRows = 6;

/// Halaman Ringkasan: kesehatan node, pemakaian, pod bermasalah, dan event
/// Warning terbaru. Diperbarui berkala hanya selama tab dan halaman ini
/// tampil; setiap kartu gagal sendiri dengan alasannya.
class ClusterOverview extends StatefulWidget {
  const ClusterOverview({
    super.key,
    required this.session,
    this.namespaces = const {},
    this.controller,
    this.scope,
    this.action,
    this.onOpen,
  });

  /// Sesi yang sudah tersambung.
  final ClusterSession session;

  /// Namespace terpilih untuk pod dan event (kosong = semua).
  final Set<String> namespaces;

  /// Diisi bila datanya perlu bertahan saat halaman ini ditinggalkan; milik
  /// pemanggil. null = dibuat dan dibuang sendiri.
  final OverviewController? controller;

  /// Pemilih namespace di bilah atas.
  final Widget? scope;

  /// Tombol di samping [scope].
  final Widget? action;

  /// Buka objek (pod, node, atau objek sebuah event).
  final ValueChanged<RelatedRef>? onOpen;

  @override
  State<ClusterOverview> createState() => _ClusterOverviewState();
}

class _ClusterOverviewState extends State<ClusterOverview>
    with WidgetsBindingObserver {
  late OverviewController _c;
  bool _tabVisible = true;
  bool _windowVisible = _showsWindow(WidgetsBinding.instance.lifecycleState);
  bool _allPods = false;
  bool _allEvents = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _attach();
  }

  void _attach() {
    _c = widget.controller ?? OverviewController(widget.session);
    _c.addListener(_changed);
  }

  void _detach(ClusterOverview from) {
    _c.removeListener(_changed);
    if (from.controller == null) {
      _c.dispose();
    } else {
      _c.configure(namespaces: _c.namespaces, active: false);
    }
  }

  void _changed() => setState(() {});

  @override
  void didUpdateWidget(ClusterOverview old) {
    super.didUpdateWidget(old);
    if (!identical(old.controller, widget.controller) ||
        !identical(old.session, widget.session)) {
      _detach(old);
      _attach();
    }
    _sync();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _tabVisible = Visibility.of(context);
    _sync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Jendela diminimalkan / tertutup penuh; `inactive` masih terlihat.
    _windowVisible = _showsWindow(state);
    // Langsung, tidak lewat [_sync]: tidak ada frame selama tersembunyi.
    _configure();
  }

  static bool _showsWindow(AppLifecycleState? state) =>
      state == null ||
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive;

  void _retry(OverviewSlot slot, KubeFailure? failure) {
    if (!widget.session.userRetry(failure)) _c.retry(slot);
  }

  void _configure() => _c.configure(
    namespaces: widget.namespaces,
    active: _tabVisible && _windowVisible,
  );

  /// Dipanggil selagi build: ditunda sampai frame selesai, karena pengendali
  /// memberi tahu pendengarnya.
  void _sync() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _configure();
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _detach(widget);
    super.dispose();
  }

  // --- Bilah atas ------------------------------------------------------------

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _toolbar(),
      Expanded(
        child: LayoutBuilder(
          builder: (context, c) => SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: _cards(wide: c.maxWidth >= 720),
          ),
        ),
      ),
    ],
  );

  Widget _toolbar() {
    final at = _c.updatedAt;
    final l = at?.toLocal();
    final today = columnsClock().toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    final date =
        l == null ||
            (l.year == today.year &&
                l.month == today.month &&
                l.day == today.day)
        ? ''
        : '${l.year}-${two(l.month)}-${two(l.day)} ';
    final title = Text(
      'Ringkasan',
      key: const Key('kube.title'),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: AppTheme.textPrimary,
        fontSize: 15,
        fontWeight: FontWeight.w700,
      ),
    );
    final time = l == null
        ? ''
        : 'Diperbarui $date${two(l.hour)}:${two(l.minute)}';
    final updated = Tooltip(
      message:
          'Diperbarui otomatis tiap ${_c.interval.inSeconds} detik selama '
          'halaman ini tampil',
      child: Text(
        time,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
      ),
    );
    final refresh = GhostIconButton(
      key: const Key('kube.overview.refresh'),
      icon: Icons.refresh_rounded,
      tooltip: time.isEmpty ? 'Perbarui' : 'Perbarui ($time)',
      busy: _c.loading,
      onTap: () {
        if (!widget.session.userRetry()) _c.refresh();
      },
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      child: SizedBox(
        height: 36,
        child: LayoutBuilder(
          builder: (context, c) => Row(
            children: [
              title,
              const SizedBox(width: 10),
              // Sempit: waktunya hanya di tooltip tombol perbarui.
              Expanded(child: c.maxWidth < 480 ? const SizedBox() : updated),
              if (widget.scope != null) ...[
                const SizedBox(width: 10),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: math.max(
                      80,
                      math.min(
                        220,
                        c.maxWidth - (widget.action == null ? 150 : 250),
                      ),
                    ),
                  ),
                  child: widget.scope,
                ),
              ],
              if (widget.action case final action?) ...[
                const SizedBox(width: 10),
                action,
              ],
              const SizedBox(width: 6),
              refresh,
            ],
          ),
        ),
      ),
    );
  }

  // --- Kartu -----------------------------------------------------------------

  Widget _cards({required bool wide}) {
    const gap = 12.0;
    final nodes = _nodesCard();
    final usage = _usageCard();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (wide)
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(flex: 2, child: nodes),
                const SizedBox(width: gap),
                Expanded(flex: 3, child: usage),
              ],
            ),
          )
        else ...[
          nodes,
          const SizedBox(height: gap),
          usage,
        ],
        const SizedBox(height: gap),
        _podsCard(),
        const SizedBox(height: gap),
        _eventsCard(),
      ],
    );
  }

  Widget _card(
    String id, {
    required IconData icon,
    required String title,
    required OverviewSlot slot,
    Widget? badge,
    String? deniedHint,
    required List<Widget> Function() body,
  }) {
    final value = slot.value;
    final failure = value?.failure;
    final denied = failure?.kind == KubeFailureKind.forbidden;
    final stale = slot.staleFailure;
    final ink = denied ? AppTheme.textFaint : AppTheme.textPrimary;
    final List<Widget> content;
    if (value == null) {
      content = [_loading()];
    } else if (failure != null) {
      content = [
        _line(
          denied ? Icons.lock_outline_rounded : Icons.error_outline_rounded,
          denied ? AppTheme.textFaint : AppTheme.danger,
          failure.message,
          detail: denied ? deniedHint ?? failure.hint : failure.hint,
          onRetry: denied ? null : () => _retry(slot, failure),
        ),
      ];
    } else {
      content = [
        if (stale != null)
          _line(
            Icons.schedule_rounded,
            AppTheme.warning,
            'Gagal diperbarui — yang tampil adalah data terakhir yang '
            'diketahui. ${stale.message}',
            onRetry: () => _retry(slot, stale),
          ),
        if (value is ScannedSection)
          for (final f in value.failures.entries)
            _line(
              Icons.error_outline_rounded,
              AppTheme.danger,
              f.key == null
                  ? 'Daftar tidak lengkap — ${f.value.message}'
                  : 'ns ${f.key}: ${f.value.message}',
            ),
        ...body(),
      ];
    }
    return Container(
      key: Key('kube.overview.$id'),
      padding: const EdgeInsets.fromLTRB(16, 13, 16, 14),
      decoration: BoxDecoration(
        color: AppTheme.surface,
        borderRadius: BorderRadius.circular(AppTheme.rLg),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, size: 15, color: denied ? ink : AppTheme.textMuted),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: ink,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (value != null && failure == null) ?badge,
            ],
          ),
          const SizedBox(height: 10),
          ...content,
        ],
      ),
    );
  }

  Widget _loading() => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Row(
      children: [
        SizedBox(
          width: 13,
          height: 13,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: AppTheme.accent,
          ),
        ),
        const SizedBox(width: 9),
        Text(
          'Memuat…',
          style: TextStyle(color: AppTheme.textMuted, fontSize: 12.5),
        ),
      ],
    ),
  );

  /// Satu keterangan: ikon + teks, opsional saran dan "Coba lagi".
  Widget _line(
    IconData icon,
    Color color,
    String text, {
    String? detail,
    VoidCallback? onRetry,
  }) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(icon, size: 15, color: color),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                text,
                style: TextStyle(color: AppTheme.textMuted, fontSize: 12.5),
              ),
              if (detail != null)
                Text(
                  detail,
                  style: TextStyle(color: AppTheme.textFaint, fontSize: 12),
                ),
            ],
          ),
        ),
        if (onRetry != null) ...[
          const SizedBox(width: 8),
          KubeInlineButton(
            label: 'Coba lagi',
            color: AppTheme.textMuted,
            onTap: onRetry,
          ),
        ],
      ],
    ),
  );

  KubeResourceType? _type(String plural) =>
      widget.session.discovery?.byPlural('', plural);

  VoidCallback? _opener(RelatedRef? ref) {
    final open = widget.onOpen;
    return open == null || ref == null ? null : () => open(ref);
  }

  /// Rujukan ke [o] sendiri; null bila tipenya tidak dikenal.
  RelatedRef? _self(String plural, Map<String, dynamic> o) {
    final type = _type(plural);
    if (type == null) return null;
    final uid = (o['metadata'] as Map?)?['uid'];
    return RelatedRef(
      type: type,
      namespace: namespaceOf(o),
      name: nameOf(o),
      relation: 'Ringkasan',
      uid: uid is String ? uid : '',
    );
  }

  // --- Node --------------------------------------------------------------------

  Widget _nodesCard() => _card(
    'nodes',
    icon: Icons.dns_outlined,
    title: 'Node',
    slot: _c.nodes,
    deniedHint: 'Minta admin cluster menambahkan izin ini (ClusterRole).',
    body: () {
      final h = _c.nodes.value!;
      if (h.total == 0) {
        return [
          _line(
            Icons.info_outline_rounded,
            AppTheme.textFaint,
            'Cluster ini tidak melaporkan node.',
          ),
        ];
      }
      final down = h.total - h.ready;
      final more = h.problems.length - _collapsedRows;
      final (icon, color) = down > 0
          ? (Icons.error_rounded, AppTheme.danger)
          : h.partial || h.problems.isNotEmpty
          ? (Icons.warning_rounded, AppTheme.warning)
          : (Icons.check_circle_rounded, AppTheme.success);
      return [
        Row(
          children: [
            Icon(icon, size: 20, color: color),
            const SizedBox(width: 9),
            Flexible(
              child: Text(
                '${_count(h.ready)}/${_count(h.total)} '
                '${h.partial ? 'yang diperiksa siap' : 'siap'}',
                style: TextStyle(
                  color: AppTheme.textPrimary,
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (h.truncated)
          _truncated('Hanya ${_count(h.total)} node pertama yang diperiksa.'),
        for (final n in h.problems.take(_collapsedRows)) _nodeRow(n),
        if (more > 0) _note('+${_count(more)} node lain — lihat Nodes'),
        if (h.problems.isEmpty)
          _note(
            h.partial
                ? 'Tidak ada masalah pada ${_count(h.total)} node yang '
                      'diperiksa; node lainnya tidak diketahui.'
                : 'Tidak ada tekanan memori, disk, PID, atau jaringan, dan '
                      'tidak ada yang di-cordon.',
          ),
      ];
    },
  );

  Widget _nodeRow(Map<String, dynamic> n) {
    final status = nodeStatus(n);
    return _Row(
      key: Key('kube.overview.node.${nameOf(n)}'),
      severity: status.severity,
      title: nameOf(n),
      status: status.text,
      detail: nodeProblemDetail(n),
      onTap: _opener(_self('nodes', n)),
    );
  }

  // --- Pemakaian ---------------------------------------------------------------

  Widget _usageCard() => _card(
    'usage',
    icon: Icons.speed_rounded,
    title: 'Pemakaian node',
    slot: _c.usage,
    deniedHint: 'Minta admin cluster menambahkan izin ini (ClusterRole).',
    body: () {
      final h = _c.usage.value!;
      if (!h.installed) {
        return [
          _line(
            Icons.info_outline_rounded,
            AppTheme.textFaint,
            'metrics-server tidak terpasang',
            detail:
                'Pasang metrics-server di cluster untuk melihat pemakaian CPU '
                'dan memori.',
          ),
        ];
      }
      final usage = h.usage!;
      if (usage.isEmpty) {
        return [
          _line(
            Icons.info_outline_rounded,
            AppTheme.textFaint,
            'metrics-server belum punya data node. Biasanya tersedia sekitar '
            'satu menit setelah dipasang.',
          ),
        ];
      }
      return _usageBody(h, usage);
    },
  );

  List<Widget> _usageBody(UsageHealth h, Map<String, NodeResources> usage) {
    final nodes = _c.nodes.value;
    final capacity = nodes?.allocatable ?? const <String, NodeResources>{};
    // Persentase hanya dari node yang pemakaian DAN kapasitasnya diketahui.
    final known = [
      for (final name in usage.keys)
        if (capacity.containsKey(name)) name,
    ];
    final counted = known.isEmpty ? usage.keys : known;
    var cpu = 0.0, mem = 0.0, cpuMax = 0.0, memMax = 0.0;
    for (final name in counted) {
      cpu += usage[name]!.cpuMilli;
      mem += usage[name]!.memBytes;
      cpuMax += capacity[name]?.cpuMilli ?? 0;
      memMax += capacity[name]?.memBytes ?? 0;
    }
    double busiest(String name) {
      final u = usage[name]!, c = capacity[name];
      return c == null
          ? -1
          : math.max(
              _ratio(u.cpuMilli, c.cpuMilli) ?? 0,
              _ratio(u.memBytes, c.memBytes) ?? 0,
            );
    }

    final rows = usage.keys.toList()
      ..sort((a, b) {
        final c = busiest(b).compareTo(busiest(a));
        return c != 0 ? c : a.compareTo(b);
      });
    final names = nodes?.names ?? const <String>{};
    final missing = h.partial
        ? 0
        : names.where((n) => !usage.containsKey(n)).length;
    final noCapacity = known.isEmpty
        ? 0
        : names
              .where((n) => usage.containsKey(n) && !capacity.containsKey(n))
              .length;
    final more = rows.length - _usageRows;
    return [
      if (h.truncated)
        _truncated(
          'Hanya pemakaian ${_count(h.scanned)} node pertama yang dibaca.',
        ),
      if (h.truncated) const SizedBox(height: 8),
      Row(
        children: [
          Expanded(
            child: _Meter(
              label: 'CPU',
              amount: _cpu(cpu, cpuMax),
              ratio: _ratio(cpu, cpuMax),
            ),
          ),
          const SizedBox(width: 18),
          Expanded(
            child: _Meter(
              label: 'Memori',
              amount: _memory(mem, memMax),
              ratio: _ratio(mem, memMax),
            ),
          ),
        ],
      ),
      const SizedBox(height: 10),
      if (rows.length > 1) ...[
        _usageColumns(_note('Node'), _note('CPU'), _note('Memori')),
        for (final name in rows.take(_usageRows))
          _usageRow(name, usage[name]!, capacity[name]),
      ],
      if (more > 0)
        _note(
          '+${_count(more)} node lain'
          '${known.length == usage.length ? ' yang lebih longgar' : ''}',
        ),
      if (known.isEmpty && nodes != null)
        _note('Kapasitas node tidak diketahui, jadi persentase tidak dihitung.'),
      if (noCapacity > 0)
        _note(
          '${_count(noCapacity)} node tidak melaporkan kapasitas, jadi tidak '
          'ikut dihitung dalam persentase.',
        ),
      if (missing > 0) _note('${_count(missing)} node tanpa data pemakaian.'),
    ];
  }

  Widget _usageColumns(Widget name, Widget cpu, Widget memory) => Row(
    children: [
      Expanded(child: name),
      const SizedBox(width: 12),
      Expanded(child: cpu),
      const SizedBox(width: 12),
      Expanded(child: memory),
    ],
  );

  Widget _usageRow(String name, NodeResources u, NodeResources? c) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: _usageColumns(
      Text(
        name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: AppTheme.textPrimary, fontSize: 12),
      ),
      _MiniMeter(
        label: 'CPU',
        amount: _cpu(u.cpuMilli, c?.cpuMilli ?? 0),
        ratio: _ratio(u.cpuMilli, c?.cpuMilli ?? 0),
      ),
      _MiniMeter(
        label: 'Memori',
        amount: _memory(u.memBytes, c?.memBytes ?? 0),
        ratio: _ratio(u.memBytes, c?.memBytes ?? 0),
      ),
    ),
  );

  // --- Pod & event ---------------------------------------------------------------

  String get _where {
    final ns = widget.namespaces.toList()..sort();
    return switch (ns.length) {
      0 => 'di semua namespace',
      1 => 'di namespace ${ns.first}',
      final n => 'di $n namespace terpilih',
    };
  }

  Widget _podsCard() {
    final h = _c.pods.value;
    return _card(
      'pods',
      icon: Icons.report_problem_outlined,
      title: 'Pod bermasalah',
      slot: _c.pods,
      badge: _badge(h, AppTheme.danger),
      body: () => [
        if (h!.truncated)
          _truncated(
            'Hanya ${_count(h.scanned)} pod pertama yang diperiksa; pod '
            'lainnya mungkin juga bermasalah. Pilih namespace untuk '
            'mempersempit.',
          ),
        if (h.items.isEmpty)
          _none(
            h,
            h.partial
                ? 'Tidak ada yang bermasalah di antara ${_count(h.scanned)} '
                      'pod yang diperiksa.'
                : 'Tidak ada pod bermasalah $_where '
                      '(${_count(h.scanned)} pod diperiksa).',
          ),
        for (final p in _shown(h.items, _allPods)) _podRow(p),
        ..._more(h, _allPods, () => setState(() => _allPods = !_allPods)),
      ],
    );
  }

  Widget _podRow(Map<String, dynamic> p) {
    final status = statusOf(_type('pods') ?? _podType, p);
    final restarts = restartsOf(p);
    final created = createdOf(p);
    return _Row(
      key: Key('kube.overview.pod.${objectKey(p)}'),
      severity: status.severity,
      title: nameOf(p),
      namespace: namespaceOf(p),
      status: status.text,
      detail: podProblemDetail(p),
      extra: restarts == 0 ? '' : '$restarts× restart',
      age: created == null ? '' : formatAge(created, _now()),
      ageTip: 'Umur pod',
      onTap: _opener(_self('pods', p)),
    );
  }

  Widget _eventsCard() {
    final h = _c.events.value;
    return _card(
      'events',
      icon: Icons.notifications_none_rounded,
      title: 'Peringatan 1 jam terakhir',
      slot: _c.events,
      badge: _badge(h, AppTheme.warning),
      body: () => [
        if (h!.truncated)
          _truncated(
            'Hanya ${_count(h.scanned)} event peringatan pertama yang '
            'diperiksa. Pilih namespace untuk mempersempit.',
          ),
        if (h.items.isEmpty)
          _none(
            h,
            h.partial
                ? 'Tidak ada peringatan di antara event yang diperiksa.'
                : 'Tidak ada peringatan $_where.',
          ),
        for (final e in _shown(h.items, _allEvents)) _eventRow(e),
        ..._more(h, _allEvents, () => setState(() => _allEvents = !_allEvents)),
      ],
    );
  }

  Widget _eventRow(Map<String, dynamic> e) {
    final d = widget.session.discovery;
    final count = eventCount(e);
    final last = eventLastTime(e);
    final reason = e['reason'];
    return _Row(
      key: Key('kube.overview.event.${objectKey(e)}'),
      severity: RowSeverity.warning,
      title: eventObjectLabel(e),
      namespace: namespaceOf(e),
      status: reason is String ? reason : '',
      detail: eventMessage(e),
      extra: count > 1 ? '×${_count(count)}' : '',
      age: last == null ? '' : formatAge(last, _now()),
      ageTip: 'Terakhir terjadi',
      onTap: _opener(d == null ? null : eventObjectRef(e, d)),
    );
  }

  Widget? _badge(ItemsHealth? h, Color color) => h == null || h.count == 0
      ? null
      : Pill('${_count(h.count)}${h.truncated ? '+' : ''}', color: color);

  Iterable<Map<String, dynamic>> _shown(
    List<Map<String, dynamic>> items,
    bool all,
  ) => all ? items : items.take(_collapsedRows);

  List<Widget> _more(ItemsHealth h, bool all, VoidCallback toggle) {
    final n = h.items.length;
    return [
      if (all && h.count > n)
        _note('${_count(h.count - n)} lainnya yang lebih lama tidak ditampilkan.'),
      if (n > _collapsedRows)
        Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: KubeInlineButton(
              label: all
                  ? 'Ciutkan'
                  : h.count > n
                  ? 'Tampilkan $n terbaru'
                  : 'Tampilkan semua ($n)',
              color: AppTheme.textMuted,
              onTap: toggle,
            ),
          ),
        ),
    ];
  }

  /// Tidak ada temuan; centang hijau hanya bila semuanya diperiksa.
  Widget _none(ItemsHealth h, String text) => h.partial
      ? _line(Icons.info_outline_rounded, AppTheme.textFaint, text)
      : _line(Icons.check_circle_outline_rounded, AppTheme.success, text);

  /// Jam server (perkiraan), agar umur cocok dengan waktu dari cluster.
  DateTime _now() => columnsClock().add(
    widget.session.client?.clockOffset ?? Duration.zero,
  );

  Widget _truncated(String text) =>
      _line(Icons.warning_amber_rounded, AppTheme.warning, text);

  Widget _note(String text) => Padding(
    padding: const EdgeInsets.only(top: 5),
    child: Text(
      text,
      style: TextStyle(color: AppTheme.textFaint, fontSize: 12),
    ),
  );
}

// --- Angka ----------------------------------------------------------------------

/// Ribuan dipisah titik: 5000 → `5.000`.
String _count(int n) => n.toString().replaceAllMapped(
  RegExp(r'(?<=\d)(?=(?:\d{3})+$)'),
  (_) => '.',
);

double? _ratio(double used, double max) => max <= 0 ? null : used / max;

String _number(double v) {
  if (v >= 10) return _count(v.round());
  final s = v.toStringAsFixed(1);
  return (s.endsWith('.0') ? s.substring(0, s.length - 2) : s).replaceAll(
    '.',
    ',',
  );
}

String _cpu(double milli, double max) => max > 0
    ? '${_number(milli / 1000)} / ${_number(max / 1000)} core'
    : '${_number(milli / 1000)} core';

String _memory(double bytes, double max) {
  final big = math.max(bytes, max);
  final (unit, label) = big >= 1099511627776
      ? (1099511627776.0, 'TiB')
      : big >= 1073741824
      ? (1073741824.0, 'GiB')
      : (1048576.0, 'MiB');
  return max > 0
      ? '${_number(bytes / unit)} / ${_number(max / unit)} $label'
      : '${_number(bytes / unit)} $label';
}

String _percent(double ratio) => '${(ratio * 100).round()}%';

const _podType = KubeResourceType(
  group: '',
  version: 'v1',
  kind: 'Pod',
  plural: 'pods',
  namespaced: true,
);

// --- Potongan tampilan --------------------------------------------------------

Widget _bar(double? ratio, double height) => ClipRRect(
  borderRadius: BorderRadius.circular(AppTheme.rPill),
  child: LinearProgressIndicator(
    value: (ratio ?? 0).clamp(0, 1),
    minHeight: height,
    backgroundColor: AppTheme.surfaceInput,
    valueColor: AlwaysStoppedAnimation(
      ratio == null || ratio < 0.7
          ? AppTheme.accent
          : ratio < 0.9
          ? AppTheme.warning
          : AppTheme.danger,
    ),
  ),
);

/// Meteran total: label, jumlah, persen, lalu batang.
class _Meter extends StatelessWidget {
  const _Meter({required this.label, required this.amount, this.ratio});

  final String label;
  final String amount;

  /// null = kapasitasnya tidak diketahui.
  final double? ratio;

  @override
  Widget build(BuildContext context) {
    final r = ratio;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
        ),
        Text(
          r == null ? amount : _percent(r),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: AppTheme.textPrimary,
            fontSize: 20,
            fontWeight: FontWeight.w700,
          ),
        ),
        if (r != null) ...[
          const SizedBox(height: 4),
          _bar(r, 7),
          const SizedBox(height: 4),
          Text(
            amount,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
          ),
        ],
      ],
    );
  }
}

/// Batang kecil + persen untuk satu node; jumlahnya di tooltip.
class _MiniMeter extends StatelessWidget {
  const _MiniMeter({required this.label, required this.amount, this.ratio});

  final String label;
  final String amount;
  final double? ratio;

  @override
  Widget build(BuildContext context) {
    final r = ratio;
    final text = TextStyle(color: AppTheme.textMuted, fontSize: 11.5);
    return Tooltip(
      message: '$label: $amount',
      child: r == null
          ? Text(
              amount,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text,
            )
          : Row(
              children: [
                Expanded(child: _bar(r, 5)),
                const SizedBox(width: 7),
                SizedBox(
                  width: 34,
                  child: Text(
                    _percent(r),
                    maxLines: 1,
                    textAlign: TextAlign.right,
                    style: text,
                  ),
                ),
              ],
            ),
    );
  }
}

/// Satu objek bermasalah: ikon keparahan, nama, status, alasan, umur.
class _Row extends StatelessWidget {
  const _Row({
    super.key,
    required this.severity,
    required this.title,
    this.namespace = '',
    required this.status,
    this.detail = '',
    this.extra = '',
    this.age = '',
    this.ageTip = '',
    this.onTap,
  });

  final RowSeverity severity;
  final String title;
  final String namespace;
  final String status;
  final String detail;
  final String extra;
  final String age;
  final String ageTip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final color = severityColor(severity);
    final faint = TextStyle(color: AppTheme.textFaint, fontSize: 11.5);
    Widget one(String text, TextStyle style) => Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
    final row = InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(
                severity == RowSeverity.error
                    ? Icons.error_outline_rounded
                    : Icons.warning_amber_rounded,
                size: 15,
                color: color,
              ),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        flex: 3,
                        child: one(
                          title,
                          TextStyle(
                            color: AppTheme.textPrimary,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (namespace.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        Flexible(child: one(namespace, faint)),
                      ],
                    ],
                  ),
                  const SizedBox(height: 1),
                  Row(
                    children: [
                      // Status lebih penting daripada rinciannya: tidak ikut
                      // menyusut.
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 190),
                        child: one(
                          status,
                          TextStyle(
                            color: color,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (detail.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        Expanded(
                          child: Tooltip(
                            message: detail,
                            child: one(
                              detail.replaceAll(RegExp(r'\s+'), ' '),
                              TextStyle(
                                color: AppTheme.textMuted,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                if (age.isNotEmpty)
                  Tooltip(message: ageTip, child: Text(age, style: faint)),
                if (extra.isNotEmpty) Text(extra, style: faint),
              ],
            ),
            // Tanda bisa dibuka; tempatnya tetap agar kolom umur sejajar.
            SizedBox(
              width: 20,
              child: onTap == null
                  ? null
                  : Icon(
                      Icons.chevron_right_rounded,
                      size: 16,
                      color: AppTheme.textFaint,
                    ),
            ),
          ],
        ),
      ),
    );
    return Material(color: Colors.transparent, child: row);
  }
}
