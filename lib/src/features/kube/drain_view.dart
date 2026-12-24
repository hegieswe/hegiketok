// Tombol node (cordon/uncordon, drain), dialog rencana drain, dan
// kemajuannya di dock tab cluster.
//
// Alur drain: daftar pod di node dibaca (`spec.nodeName`, semua namespace)
// → dialog rencana: pod yang dievakuasi, yang dilewati (DaemonSet, static
// pod), dan centang untuk pod tanpa pengendali dan data emptyDir → dialog
// izin sesuai tingkat (nama node diketik di Produksi) → dry-run semuanya →
// hasil dry-run dilihat → cordon → eviction per pod, kemajuannya di dock.
// Semua permintaan lewat ActionRunner tab (lihat `kube/drain.dart`).
import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../kube/action_runner.dart';
import '../../kube/cluster_session.dart';
import '../../kube/drain.dart';
import '../../kube/kube_client.dart';
import '../../kube/kube_errors.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import 'cluster_dock.dart';
import 'kube_action_button.dart';
import 'resource_summary.dart' show kubeToast;
import 'scale_dialog.dart' show DialogFooter, DialogHeader, WorkloadNote;

const _podType = KubeResourceType(
  group: '',
  version: 'v1',
  kind: 'Pod',
  plural: 'pods',
  namespaced: true,
);

String _nodeName(Map<String, dynamic> node) {
  final m = node['metadata'];
  final n = m is Map ? m['name'] : null;
  return n is String ? n : '';
}

const _gone = 'Objek ini sudah dihapus dari cluster, jadi tidak bisa diubah.';

/// Tombol aksi node di panel detail: Cordon atau Uncordon (menurut
/// `spec.unschedulable`), dan Drain. Yang tidak bisa tetap terlihat,
/// nonaktif dengan alasan.
List<Widget> nodeActions(
  BuildContext context, {
  required ActionRunner runner,
  required ClusterSession session,
  required DockController? dock,
  required Map<String, dynamic> node,
  bool deleted = false,
}) {
  final cordoned = nodeCordoned(node);
  final cordonLabel = cordoned ? 'Uncordon' : 'Cordon';
  final cordonTip = cordoned
      ? 'Izinkan pod baru dijadwalkan ke node ini lagi'
      : 'Jangan jadwalkan pod baru ke node ini';
  final cordonIcon = cordoned
      ? Icons.play_circle_outline_rounded
      : Icons.block_rounded;
  const drainTip = 'Cordon lalu evakuasi pod-nya, menghormati PDB';
  const cordonKey = Key('kube.node.cordon');
  const drainKey = Key('kube.node.drain');
  return [
    if (deleted)
      KubeActionButton(
        key: cordonKey,
        icon: cordonIcon,
        label: cordonLabel,
        tooltip: cordonTip,
        deniedReason: _gone,
        onTap: () {},
      )
    else
      KubeRunnerButton(
        key: cordonKey,
        runner: runner,
        spec: cordonSpec(node, on: !cordoned),
        icon: cordonIcon,
        label: cordonLabel,
        tooltip: cordonTip,
      ),
    if (deleted || dock == null)
      KubeActionButton(
        key: drainKey,
        icon: Icons.move_down_rounded,
        label: 'Drain',
        tooltip: drainTip,
        deniedReason: deleted
            ? _gone
            : 'Dock tab cluster belum siap. Coba lagi sebentar.',
        onTap: () {},
      )
    else
      KubeRunnerButton(
        key: drainKey,
        runner: runner,
        // Hanya untuk alasan penolakan (tingkat, mode global, RBAC patch
        // nodes); rencananya dibaca saat diklik.
        spec: drainProbeSpec(node),
        icon: Icons.move_down_rounded,
        label: 'Drain',
        tooltip: drainTip,
        onPressed: () => openDrain(
          context,
          runner: runner,
          session: session,
          dock: dock,
          node: node,
        ),
      ),
  ];
}

/// Spec untuk alasan tombol Drain nonaktif: destruktif atas node itu.
KubeActionSpec drainProbeSpec(Map<String, dynamic> node) => drainSpec(
  node,
  DrainPlan(
    node: _nodeName(node),
    evict: const [],
    skippedDaemonSet: const [],
    skippedMirror: const [],
    blockedUnmanaged: const [],
    withEmptyDir: const [],
  ),
  includeUnmanaged: false,
);

/// Baca pod di [node], tampilkan rencana drain, lalu jalankan; kemajuannya
/// di [dock]. Tidak ada yang dikirim sebelum pengguna menyetujui rencana
/// dan hasil dry-run-nya.
Future<void> openDrain(
  BuildContext context, {
  required ActionRunner runner,
  required ClusterSession session,
  required DockController dock,
  required Map<String, dynamic> node,
}) async {
  // Klik kedua selagi alur yang sama (atau lain) bersiap: tombolnya sudah
  // sibuk, jadi diabaikan tanpa pesan.
  final ready = runner.beginPrepare();
  if (ready == null) return;
  try {
    await _openDrain(
      ready,
      context,
      runner: runner,
      session: session,
      dock: dock,
      node: node,
    );
  } finally {
    ready();
  }
}

/// Isi [openDrain]. [ready] dipanggil begitu bacaan awalnya selesai, sebelum
/// dialog pertama.
Future<void> _openDrain(
  VoidCallback ready,
  BuildContext context, {
  required ActionRunner runner,
  required ClusterSession session,
  required DockController dock,
  required Map<String, dynamic> node,
}) async {
  if (runner.busy) {
    kubeToast(
      context,
      'Aksi lain sedang berjalan di tab ini. Tunggu sampai selesai.',
    );
    return;
  }
  final name = _nodeName(node);
  for (final i in dock.items) {
    if (i is DrainDockItem && i.run.nodeName == name && i.run.running) {
      DockRequest(dock).show(context, i);
      return;
    }
  }
  final client = session.client;
  if (client == null) {
    kubeToast(
      context,
      'Cluster belum tersambung. Tunggu sampai tersambung, lalu coba lagi.',
    );
    return;
  }
  final from = DockRequest(dock);
  final List<Map<String, dynamic>> pods;
  try {
    pods = [
      await for (final page in client.listPages(
        _podType,
        limit: 500,
        fieldSelector: 'spec.nodeName=$name',
      ))
        ...page.items,
    ];
  } catch (e) {
    if (context.mounted) {
      final f = e is KubeFailure ? e : describeKubeError(e);
      kubeToast(
        context,
        'Daftar pod di node $name tidak terbaca: ${f.message}',
        duration: const Duration(seconds: 5),
      );
    }
    return;
  }
  if (!context.mounted) return;
  ready();
  final plan = planDrain(name, pods);
  final choice = await showDialog<({bool unmanaged, bool emptyDir})>(
    context: context,
    builder: (_) => DrainPlanDialog(
      plan: plan,
      cluster: session.context.name,
      runner: runner,
      node: node,
    ),
  );
  if (choice == null || !context.mounted) return;
  final run = DrainRun(
    runner,
    plan,
    node: node,
    includeUnmanaged: choice.unmanaged,
    allowEmptyDir: choice.emptyDir,
  );
  DrainDockItem? item;
  void reveal() {
    if (item != null || !run.running || !context.mounted) return;
    item = DrainDockItem(run, runner: runner);
    from.show(context, item!);
  }

  run.addListener(reveal);
  await run.start(context);
  run.removeListener(reveal);
  if (item == null) {
    // Tidak pernah berjalan: ditolak atau dibatalkan sebelum ada yang
    // dikirim.
    if (run.phase != DrainPhase.cancelled && context.mounted) {
      kubeToast(
        context,
        run.note ?? 'Drain tidak dijalankan.',
        duration: const Duration(seconds: 5),
      );
    }
    run.dispose();
  }
}

// --------------------------------------------------------------- rencana

/// Dialog rencana drain: siapa yang dievakuasi, dilewati, dan apa yang
/// perlu dicentang. Hasilnya pilihan centang; null = batal.
class DrainPlanDialog extends StatefulWidget {
  const DrainPlanDialog({
    super.key,
    required this.plan,
    required this.cluster,
    this.runner,
    this.node,
  });

  final DrainPlan plan;
  final String cluster;

  /// Bila ada: Lanjut nonaktif dengan alasannya selama drain atas [node]
  /// ditolak (tingkat dinaikkan, mode hanya-baca global, sambungan putus).
  final ActionRunner? runner;
  final Map<String, dynamic>? node;

  @override
  State<DrainPlanDialog> createState() => _DrainPlanDialogState();
}

class _DrainPlanDialogState extends State<DrainPlanDialog> {
  bool _unmanaged = false;
  bool _emptyDir = false;

  @override
  Widget build(BuildContext context) {
    final plan = widget.plan;
    final refusal = plan.refusal(
      includeUnmanaged: _unmanaged,
      allowEmptyDir: _emptyDir,
    );
    final targets = plan.targets(includeUnmanaged: _unmanaged);
    final lost = [
      for (final p in plan.withEmptyDir)
        if (_unmanaged || !plan.blockedUnmanaged.contains(p)) p,
    ];
    return Dialog(
      key: const Key('kube.drain.plan'),
      insetPadding: const EdgeInsets.all(24),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: 560,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DialogHeader(
              icon: Icons.move_down_rounded,
              title: 'Drain node ${plan.node}',
              subtitle:
                  '${widget.cluster} · node di-cordon dulu, lalu pod '
                  'dievakuasi',
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _group(
                      'Dievakuasi',
                      targets,
                      key: 'evict',
                      empty:
                          'Tidak ada pod yang perlu dievakuasi; node hanya '
                          'di-cordon.',
                      color: AppTheme.accent,
                      icon: Icons.logout_rounded,
                    ),
                    if (plan.blockedUnmanaged.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      _check(
                        key: const Key('kube.drain.unmanaged'),
                        value: _unmanaged,
                        onChanged: (v) => setState(() => _unmanaged = v),
                        color: AppTheme.danger,
                        title:
                            '${plan.blockedUnmanaged.length} pod tanpa '
                            'pengendali',
                        text:
                            'Tidak ada Deployment, StatefulSet, atau Job yang '
                            'membuatnya ulang: setelah dievakuasi pod-nya '
                            'hilang. Centang untuk ikut mengevakuasinya.',
                        pods: plan.blockedUnmanaged,
                      ),
                    ],
                    if (lost.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      _check(
                        key: const Key('kube.drain.emptyDir'),
                        value: _emptyDir,
                        onChanged: (v) => setState(() => _emptyDir = v),
                        color: AppTheme.warning,
                        title: '${lost.length} pod dengan data emptyDir',
                        text:
                            'Isi volume emptyDir (mis. cache, berkas '
                            'sementara) hilang saat pod dievakuasi. Centang '
                            'bila datanya boleh hilang.',
                        pods: lost,
                        volumes: true,
                      ),
                    ],
                    if (plan.skippedDaemonSet.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      _group(
                        'Dilewati: milik DaemonSet',
                        plan.skippedDaemonSet,
                        key: 'daemonset',
                        color: AppTheme.textFaint,
                        icon: Icons.skip_next_rounded,
                        note:
                            'DaemonSet menjalankan pod di setiap node; pod '
                            'ini tetap berjalan.',
                      ),
                    ],
                    if (plan.skippedMirror.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      _group(
                        'Dilewati: static pod',
                        plan.skippedMirror,
                        key: 'mirror',
                        color: AppTheme.textFaint,
                        icon: Icons.skip_next_rounded,
                        note:
                            'Dijalankan kubelet dari berkas di node, tidak '
                            'bisa dievakuasi lewat API.',
                      ),
                    ],
                    const SizedBox(height: 12),
                    Text(
                      'Pod yang ditahan PodDisruptionBudget ditunggu dan '
                      'dicoba lagi tiap 5 detik, paling lama 10 menit. Tidak '
                      'ada hapus paksa. Setelah drain, node tetap di-cordon '
                      'sampai di-uncordon.',
                      style: TextStyle(
                        color: AppTheme.textMuted,
                        fontSize: 12,
                        height: 1.35,
                      ),
                    ),
                    if (refusal != null) ...[
                      const SizedBox(height: 10),
                      WorkloadNote(
                        key: const Key('kube.drain.refusal'),
                        color: AppTheme.danger,
                        icon: Icons.lock_outline_rounded,
                        text: refusal,
                      ),
                    ],
                  ],
                ),
              ),
            ),
            DialogFooter(
              cancelKey: const Key('kube.drain.cancelPlan'),
              onCancel: () => Navigator.of(context).pop(),
              submitKey: const Key('kube.drain.next'),
              submitLabel: 'Lanjut…',
              danger: true,
              onSubmit: refusal != null
                  ? null
                  : () =>
                        Navigator.of(context)
                            .pop((unmanaged: _unmanaged, emptyDir: _emptyDir)),
              runner: widget.runner,
              probe: switch (widget.node) {
                final n? => () => drainProbeSpec(n),
                null => null,
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _group(
    String title,
    List<PodRef> pods, {
    required String key,
    required Color color,
    required IconData icon,
    String? empty,
    String? note,
  }) => Column(
    key: Key('kube.drain.group.$key'),
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Row(
        children: [
          Icon(icon, size: 15, color: color),
          const SizedBox(width: 6),
          Text(
            '$title (${pods.length})',
            style: TextStyle(
              color: AppTheme.textPrimary,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
      if (note != null)
        Padding(
          padding: const EdgeInsets.only(left: 21, top: 2),
          child: Text(
            note,
            style: TextStyle(color: AppTheme.textFaint, fontSize: 11.5),
          ),
        ),
      const SizedBox(height: 4),
      if (pods.isEmpty && empty != null)
        Padding(
          padding: const EdgeInsets.only(left: 21),
          child: Text(
            empty,
            style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
          ),
        ),
      for (final p in pods) _podLine(p),
    ],
  );

  Widget _podLine(PodRef p, {bool volumes = false}) => Padding(
    padding: const EdgeInsets.only(left: 21, top: 2),
    child: Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: p.label,
            style: TextStyle(
              color: AppTheme.textPrimary,
              fontFamily: 'Menlo',
              fontSize: 11.5,
            ),
          ),
          TextSpan(
            text: volumes
                ? '  emptyDir: ${p.emptyDirs.join(', ')}'
                : p.owner == null
                ? '  tanpa pengendali'
                : '  ${p.owner}',
            style: TextStyle(color: AppTheme.textFaint, fontSize: 11.5),
          ),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    ),
  );

  Widget _check({
    required Key key,
    required bool value,
    required ValueChanged<bool> onChanged,
    required Color color,
    required String title,
    required String text,
    required List<PodRef> pods,
    bool volumes = false,
  }) => Container(
    padding: const EdgeInsets.fromLTRB(4, 4, 10, 8),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.07),
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      border: Border.all(color: color.withValues(alpha: 0.35)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Checkbox(
              key: key,
              value: value,
              onChanged: (v) => onChanged(v ?? false),
              visualDensity: VisualDensity.compact,
            ),
            const SizedBox(width: 2),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: '$title. ',
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      TextSpan(text: text),
                    ],
                  ),
                  style: TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 12,
                    height: 1.35,
                  ),
                ),
              ),
            ),
          ],
        ),
        for (final p in pods.take(8))
          Padding(
            padding: const EdgeInsets.only(left: 19),
            child: _podLine(p, volumes: volumes),
          ),
        if (pods.length > 8)
          Padding(
            padding: const EdgeInsets.only(left: 40, top: 2),
            child: Text(
              'dan ${pods.length - 8} lainnya',
              style: TextStyle(color: AppTheme.textFaint, fontSize: 11.5),
            ),
          ),
      ],
    ),
  );
}

// ------------------------------------------------------------------ dock

/// Tab dock untuk satu drain. Menutupnya selagi berjalan membatalkan
/// eviction yang belum dikirim; node tetap di-cordon.
class DrainDockItem extends ChangeNotifier implements DockItem {
  DrainDockItem(this.run, {required this.runner}) {
    _shown = _header();
    run.addListener(_sync);
  }

  final DrainRun run;
  final ActionRunner runner;
  late (String, bool) _shown;
  bool _disposed = false;

  /// Node sudah di-uncordon dari tab ini.
  bool uncordoned = false;

  (String, bool) _header() => (title, needsCloseConfirm);

  void _sync() {
    if (_disposed) return;
    final now = _header();
    if (now == _shown) return;
    _shown = now;
    notifyListeners();
  }

  void markUncordoned() {
    if (_disposed) return;
    uncordoned = true;
    notifyListeners();
  }

  @override
  String get title => switch (run.phase) {
    DrainPhase.done when run.clean => 'Drain ${run.nodeName}: selesai',
    DrainPhase.done ||
    DrainPhase.timedOut ||
    DrainPhase.denied ||
    DrainPhase.failed => 'Drain ${run.nodeName}: berhenti',
    DrainPhase.cancelled => 'Drain ${run.nodeName}: dibatalkan',
    _ => 'Drain ${run.nodeName}',
  };

  @override
  IconData get icon => Icons.move_down_rounded;

  @override
  bool get danger => runner.production;

  @override
  Listenable get changes => this;

  @override
  bool get needsCloseConfirm => run.running;

  @override
  String get closeWarning =>
      'Drain node ${run.nodeName} dibatalkan: eviction yang belum dikirim '
      'tidak dikirim. Node tetap di-cordon.';

  @override
  final focusNode = FocusNode(debugLabel: 'kube-drain');

  @override
  Widget build(BuildContext context) => DrainProgressView(item: this);

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    run.removeListener(_sync);
    run.dispose();
    focusNode.dispose();
    super.dispose();
  }
}

/// Kemajuan dan hasil drain.
class DrainProgressView extends StatefulWidget {
  const DrainProgressView({super.key, required this.item});
  final DrainDockItem item;

  @override
  State<DrainProgressView> createState() => _DrainProgressViewState();
}

class _DrainProgressViewState extends State<DrainProgressView> {
  Timer? _tick;

  DrainRun get _run => widget.item.run;

  @override
  void initState() {
    super.initState();
    _run.addListener(_changed);
    widget.item.addListener(_changed);
    _syncTick();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) claimDockFocus(context, widget.item);
    });
  }

  void _changed() {
    if (!mounted) return;
    _syncTick();
    setState(() {});
  }

  /// Waktu berjalan diperbarui tiap detik hanya selama drain berjalan.
  void _syncTick() {
    if (_run.running && _tick == null) {
      _tick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (!_run.running) {
      _tick?.cancel();
      _tick = null;
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    _run.removeListener(_changed);
    widget.item.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final run = _run;
    final states = run.states;
    // Diganti pod di node lain juga sudah ditangani.
    final done = run.handled;
    return Focus(
      focusNode: widget.item.focusNode,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _header(run, done),
          if (run.finished && run.note != null) _resultBand(run),
          Expanded(
            child: states.isEmpty
                ? Center(
                    child: Text(
                      'Tidak ada pod yang perlu dievakuasi.',
                      style: TextStyle(
                        color: AppTheme.textMuted,
                        fontSize: 12.5,
                      ),
                    ),
                  )
                : ListView(
                    key: const Key('kube.drain.pods'),
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    children: [
                      for (final e in states.entries) _podRow(e.key, e.value),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  String _phaseText(DrainRun run) => switch (run.phase) {
    DrainPhase.ready || DrainPhase.approving => 'Menunggu persetujuan',
    DrainPhase.checking => 'Dry-run cordon dan eviction…',
    DrainPhase.reviewing => 'Menunggu hasil dry-run disetujui',
    DrainPhase.cordoning => 'Cordon node…',
    DrainPhase.evicting =>
      run.cancelRequested
          ? 'Membatalkan: menunggu permintaan yang sedang dikirim…'
          : 'Mengevakuasi pod',
    DrainPhase.done when run.clean => 'Selesai',
    DrainPhase.done => 'Selesai dengan sisa',
    DrainPhase.cancelled => 'Dibatalkan',
    DrainPhase.timedOut => 'Berhenti: batas waktu habis',
    DrainPhase.denied => 'Berhenti: izin tidak berlaku lagi',
    DrainPhase.failed => 'Gagal',
  };

  Color _phaseColor(DrainRun run) => switch (run.phase) {
    DrainPhase.done when run.clean => AppTheme.success,
    DrainPhase.done ||
    DrainPhase.cancelled ||
    DrainPhase.timedOut => AppTheme.warning,
    DrainPhase.denied || DrainPhase.failed => AppTheme.danger,
    _ => AppTheme.accent,
  };

  static String _clock(Duration d) =>
      '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  Widget _header(DrainRun run, int done) {
    final color = _phaseColor(run);
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 8, 10, 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      child: Row(
        children: [
          if (run.running)
            SizedBox.square(
              dimension: 12,
              child: CircularProgressIndicator(strokeWidth: 1.6, color: color),
            )
          else
            Icon(Icons.circle, size: 9, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: 'Drain ${run.nodeName}',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  TextSpan(
                    text:
                        '  ·  ${_phaseText(run)}  ·  $done/'
                        '${run.states.length} pod'
                        '${run.cordoned ? '  ·  node di-cordon' : ''}'
                        '${run.elapsed > Duration.zero ? '  ·  ${_clock(run.elapsed)}' : ''}',
                    style: TextStyle(color: AppTheme.textMuted),
                  ),
                ],
              ),
              key: const Key('kube.drain.status'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: AppTheme.textPrimary, fontSize: 12.5),
            ),
          ),
          if (run.running)
            TextButton.icon(
              key: const Key('kube.drain.cancel'),
              onPressed: run.cancelRequested ? null : run.cancel,
              style: withFocusRing(
                TextButton.styleFrom(foregroundColor: AppTheme.danger),
              ),
              icon: const Icon(Icons.stop_circle_outlined, size: 15),
              label: const Text('Batalkan'),
            ),
          if (run.finished && run.cordoned && !widget.item.uncordoned)
            KubeRunnerButton(
              key: const Key('kube.drain.uncordon'),
              runner: widget.item.runner,
              spec: cordonSpec(run.node, on: false),
              icon: Icons.play_circle_outline_rounded,
              label: 'Uncordon',
              tooltip: 'Izinkan pod baru dijadwalkan ke node ini lagi',
              onResult: (r) {
                if (r is ActionDone) widget.item.markUncordoned();
              },
            ),
        ],
      ),
    );
  }

  Widget _resultBand(DrainRun run) {
    final color = _phaseColor(run);
    final note = widget.item.uncordoned
        ? '${run.note} Node ${run.nodeName} sudah di-uncordon.'
        : run.note!;
    return Container(
      key: const Key('kube.drain.result'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.09),
        border: Border(bottom: BorderSide(color: color.withValues(alpha: 0.3))),
      ),
      child: Text(
        note,
        style: TextStyle(
          color: AppTheme.textPrimary,
          fontSize: 12,
          height: 1.35,
        ),
      ),
    );
  }

  (IconData, Color, String) _look(PodDrainState s) => switch (s.phase) {
    PodDrainPhase.pending => (
      Icons.schedule_rounded,
      AppTheme.textFaint,
      'menunggu',
    ),
    PodDrainPhase.checking => (
      Icons.fact_check_outlined,
      AppTheme.accent,
      'dry-run',
    ),
    PodDrainPhase.checked => (
      Icons.check_rounded,
      AppTheme.textMuted,
      'dry-run berhasil',
    ),
    PodDrainPhase.evicting => (
      Icons.logout_rounded,
      AppTheme.accent,
      'mengevakuasi',
    ),
    PodDrainPhase.waiting => (
      Icons.hourglass_top_rounded,
      AppTheme.warning,
      'ditahan',
    ),
    PodDrainPhase.evicted => (
      Icons.check_circle_rounded,
      AppTheme.success,
      'dievakuasi',
    ),
    PodDrainPhase.gone => (
      Icons.check_circle_outline_rounded,
      AppTheme.success,
      'sudah tidak ada',
    ),
    PodDrainPhase.replaced => (
      Icons.swap_horiz_rounded,
      AppTheme.textMuted,
      'diganti',
    ),
    PodDrainPhase.failed => (
      Icons.error_outline_rounded,
      AppTheme.danger,
      'ditolak',
    ),
    PodDrainPhase.uncertain => (
      Icons.help_outline_rounded,
      AppTheme.warning,
      'tidak pasti',
    ),
    PodDrainPhase.notSent => (
      Icons.remove_circle_outline_rounded,
      AppTheme.textFaint,
      'tidak dikirim',
    ),
  };

  Widget _podRow(PodRef p, PodDrainState s) {
    final (icon, color, word) = _look(s);
    return Padding(
      key: Key('kube.drain.pod.${p.label}'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 14, color: color),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 220,
            child: Text(
              p.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: AppTheme.textPrimary,
                fontFamily: 'Menlo',
                fontSize: 11.5,
              ),
            ),
          ),
          SizedBox(
            width: 110,
            child: Text(word, style: TextStyle(color: color, fontSize: 11.5)),
          ),
          Expanded(
            child: Text(
              s.message ?? '',
              style: TextStyle(color: AppTheme.textMuted, fontSize: 11.5),
            ),
          ),
        ],
      ),
    );
  }
}
