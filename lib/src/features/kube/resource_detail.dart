import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/action_runner.dart';
import '../../kube/cluster_session.dart';
import '../../kube/cronjob_actions.dart';
import '../../kube/delete_action.dart';
import '../../kube/kube_client.dart';
import '../../kube/kube_errors.dart';
import '../../kube/kube_yaml.dart';
import '../../kube/relations.dart';
import '../../kube/resource_columns.dart';
import '../../kube/resource_store.dart';
import '../../kube/workload_actions.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import 'cluster_dock.dart' show DockController;
import 'delete_flow.dart';
import 'drain_view.dart' show nodeActions;
import 'kube_action_button.dart';
import 'protection_banner.dart' show KubeInlineButton;
import 'resource_summary.dart';
import 'resource_table.dart' show severityColor;
import 'rollback_dialog.dart';
import 'scale_dialog.dart';
import 'yaml_editor.dart';

enum _Tab {
  summary('ringkasan', 'Ringkasan'),
  events('event', 'Event'),
  relations('relasi', 'Relasi'),
  yaml('yaml', 'YAML');

  const _Tab(this.id, this.label);
  final String id;
  final String label;
}

String _metaText(Map<String, dynamic> o, String field) {
  final m = o['metadata'];
  final v = m is Map ? m[field] : null;
  return v is String ? v : '';
}

/// Panel detail satu objek (hanya-baca): Ringkasan, Event, Relasi, YAML.
///
/// [object] boleh diganti kapan saja dengan versi yang lebih baru (dari
/// watch); panel mengikutinya. Objek lain (uid/nama berbeda) mengembalikan
/// panel ke Ringkasan.
///
/// Nilai Secret: semua tampilan memakai hasil [displayObject] yang sudah
/// tersamar; hanya bagian Data di Ringkasan yang menerima nilai mentah.
class ResourceDetail extends StatefulWidget {
  const ResourceDetail({
    super.key,
    required this.session,
    required this.type,
    required this.object,
    required this.onNavigate,
    this.onBack,
    this.backLabel,
    this.onClose,
    this.deleted = false,
    this.replaced = false,
    this.onReopen,
    this.paused,
    this.actions = const [],
    this.runner,
    this.onRefreshed,
    this.dock,
    this.onOpenLogs,
  });

  final ClusterSession session;
  final KubeResourceType type;
  final Map<String, dynamic> object;
  final void Function(RelatedRef) onNavigate;

  /// Kembali ke objek sebelumnya; null = tidak ada.
  final VoidCallback? onBack;
  final String? backLabel;
  final VoidCallback? onClose;

  /// Objek sudah tidak ada di cluster; [object] adalah isi terakhirnya.
  final bool deleted;

  /// [object] bukan objek yang dirujuk asalnya, melainkan objek lain bernama
  /// sama yang dibuat kemudian.
  final bool replaced;

  /// Buka objek baru bernama sama yang dibuat setelah yang ini dihapus.
  final VoidCallback? onReopen;

  /// Tab cluster lama tersembunyi: hentikan pantauan event. Didengarkan
  /// langsung, tidak lewat rebuild: tidak ada frame selama jendela app
  /// tersembunyi.
  final ValueListenable<bool>? paused;

  /// Tombol aksi objek ini (log, shell, port-forward), di atas tab-tabnya.
  final List<Widget> actions;

  /// Jalur aksi pengubah tab: tombol "Edit" di tab YAML, aksi workload
  /// (restart, scale, rollback), dan "Hapus"; null = tanpa.
  final ActionRunner? runner;

  /// Dock tab cluster, untuk kemajuan drain node; null = Drain nonaktif.
  final DockController? dock;

  /// Isi objek yang dibaca ulang setelah dihapus atau ditolak karena
  /// konflik (null = sudah tidak ada), agar panel tidak menunggu watch.
  final ValueChanged<Map<String, dynamic>?>? onRefreshed;

  /// Buka log objek lain di dock, mis. Job yang baru dibuat dari CronJob
  /// ini; null = pemberitahuannya tanpa tombol "Buka log".
  final void Function(KubeResourceType type, Map<String, dynamic> object)?
  onOpenLogs;

  @override
  State<ResourceDetail> createState() => _ResourceDetailState();
}

class _ResourceDetailState extends State<ResourceDetail> {
  _Tab _tab = _Tab.summary;
  late Map<String, dynamic> _shown = _display();

  Map<String, dynamic> _display() => displayObject(
    widget.object,
    apiVersion: widget.type.apiVersion,
    kind: widget.type.kind,
  );

  static String _identity(ResourceDetail w) =>
      '${w.type}|${_metaText(w.object, 'namespace')}/'
      '${_metaText(w.object, 'name')}|${_metaText(w.object, 'uid')}';

  @override
  void didUpdateWidget(ResourceDetail old) {
    super.didUpdateWidget(old);
    if (identical(old.object, widget.object) && old.type == widget.type) return;
    _shown = _display();
    if (_identity(old) != _identity(widget)) _tab = _Tab.summary;
  }

  @override
  Widget build(BuildContext context) {
    final type = widget.type;
    final id = _identity(widget);
    final secret = isSecret(apiVersion: type.apiVersion, kind: type.kind);
    final rawData = widget.object['data'];
    final client = widget.session.client;
    final actions = [
      ...widget.actions,
      ..._workloadActions(),
      ..._cronJobActions(),
      if (widget.runner case final runner?
          when type.group.isEmpty && type.plural == 'nodes')
        ...nodeActions(
          context,
          runner: runner,
          session: widget.session,
          dock: widget.dock,
          node: widget.object,
          deleted: widget.deleted,
        ),
      if (widget.runner case final runner? when deleteOffered(type))
        DeleteButton(
          runner: runner,
          session: widget.session,
          type: type,
          object: widget.object,
          deleted: widget.deleted,
          onRefreshed: widget.onRefreshed,
        ),
    ];
    final deleting = widget.deleted ? null : deletingOf(widget.object);
    return ResourceDetailFrame(
      type: type,
      namespace: _metaText(_shown, 'namespace'),
      name: _metaText(_shown, 'name'),
      status: statusOf(type, _shown),
      statusMuted: widget.deleted,
      onBack: widget.onBack,
      backLabel: widget.backLabel,
      onClose: widget.onClose,
      child: LayoutBuilder(
        builder: (context, box) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Di atas dock panelnya bisa sangat pendek: bagian ini digulir,
            // bukan meluber.
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: box.maxHeight / 2),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (widget.deleted || widget.replaced) _band(),
                    if (deleting != null && !widget.replaced)
                      _deletingBand(deleting),
                    if (actions.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                        child: Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: actions,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            _tabs(),
            Expanded(
              child: switch (_tab) {
                _Tab.summary => ResourceSummary(
                  key: ValueKey('ringkasan|$id'),
                  type: type,
                  object: _shown,
                  secretData: !secret
                      ? null
                      : rawData is Map
                      ? rawData.cast<String, dynamic>()
                      : const {},
                  version: '$id|${_metaText(widget.object, 'resourceVersion')}',
                ),
                _Tab.events when client != null => _EventsTab(
                  key: ValueKey('event|$id|${identityHashCode(client)}'),
                  session: widget.session,
                  client: client,
                  object: _shown,
                  paused: widget.paused,
                ),
                _Tab.relations when client != null => _RelationsTab(
                  key: ValueKey('relasi|$id|${identityHashCode(client)}'),
                  session: widget.session,
                  client: client,
                  object: _shown,
                  frozen: widget.deleted || (widget.paused?.value ?? false),
                  onNavigate: widget.onNavigate,
                ),
                _Tab.yaml => _YamlTab(
                  key: ValueKey('yaml|$id'),
                  object: _shown,
                  secret: secret,
                  edit: switch (widget.runner) {
                    final runner? => YamlEditButton(
                      runner: runner,
                      session: widget.session,
                      type: type,
                      object: widget.object,
                      deleted: widget.deleted,
                    ),
                    _ => null,
                  },
                ),
                _ => const PanelMessage(
                  icon: Icons.link_off_rounded,
                  message: 'Cluster belum tersambung.',
                ),
              },
            ),
          ],
        ),
      ),
    );
  }

  /// Restart, scale, dan rollback untuk workload, lewat [runner]. Yang
  /// tidak bisa tetap terlihat, nonaktif dengan alasan.
  List<Widget> _workloadActions() {
    final runner = widget.runner;
    if (runner == null) return const [];
    final type = widget.type;
    final object = widget.object;
    const gone =
        'Objek ini sudah dihapus dari cluster, jadi tidak bisa diubah.';
    final out = <Widget>[];

    if (restartOffered(type)) {
      const key = Key('kube.workload.restart');
      const label = 'Restart';
      const tooltip = 'Ganti pod bertahap (rollout restart)';
      final refusal = widget.deleted ? gone : restartRefusal(type, object);
      out.add(
        refusal != null
            ? KubeActionButton(
                key: key,
                icon: Icons.restart_alt_rounded,
                label: label,
                tooltip: tooltip,
                deniedReason: refusal,
                onTap: () {},
              )
            : KubeRunnerButton(
                key: key,
                runner: runner,
                spec: restartSpec(type, object, DateTime.now()),
                icon: Icons.restart_alt_rounded,
                label: label,
                tooltip: tooltip,
                // Waktunya saat diklik, bukan saat panel dibangun.
                onPressed: () => unawaited(
                  runner.run(context, restartSpec(type, object, DateTime.now())),
                ),
              ),
      );
    }

    if (scalable(type)) {
      const key = Key('kube.workload.scale');
      const label = 'Scale';
      const tooltip = 'Ubah jumlah replika';
      final current = currentReplicas(object);
      out.add(
        widget.deleted
            ? KubeActionButton(
                key: key,
                icon: Icons.unfold_more_rounded,
                label: label,
                tooltip: tooltip,
                deniedReason: gone,
                onTap: () {},
              )
            : KubeRunnerButton(
                key: key,
                runner: runner,
                // Hanya untuk alasan penolakan (tingkat, mode global, RBAC
                // patch …/scale); jumlahnya dipilih di dialog.
                spec: scaleSpec(type, object, current == 0 ? 1 : current),
                icon: Icons.unfold_more_rounded,
                label: label,
                tooltip: tooltip,
                onPressed: () => unawaited(
                  openScaleDialog(
                    context,
                    runner: runner,
                    session: widget.session,
                    type: type,
                    object: object,
                  ),
                ),
              ),
      );
    }

    if (type.group == 'apps' && type.kind == 'Deployment') {
      const key = Key('kube.workload.rollback');
      const label = 'Rollback';
      const tooltip = 'Kembali ke revisi sebelumnya';
      out.add(
        widget.deleted
            ? KubeActionButton(
                key: key,
                icon: Icons.history_rounded,
                label: label,
                tooltip: tooltip,
                deniedReason: gone,
                onTap: () {},
              )
            : KubeRunnerButton(
                key: key,
                runner: runner,
                spec: rollbackProbeSpec(type, object),
                icon: Icons.history_rounded,
                label: label,
                tooltip: tooltip,
                onPressed: () => unawaited(
                  openRollbackDialog(
                    context,
                    runner: runner,
                    session: widget.session,
                    type: type,
                    object: object,
                  ),
                ),
              ),
      );
    }
    return out;
  }

  /// Suspend/lanjutkan dan "Jalankan sekarang" untuk CronJob, lewat
  /// [runner]. Yang tidak bisa tetap terlihat, nonaktif dengan alasan.
  List<Widget> _cronJobActions() {
    final runner = widget.runner;
    final type = widget.type;
    if (runner == null || type.group != 'batch' || type.kind != 'CronJob') {
      return const [];
    }
    final object = widget.object;
    const gone =
        'Objek ini sudah dihapus dari cluster, jadi tidak bisa diubah.';
    final suspended = isSuspended(object);
    final now = DateTime.now();
    final next = describeNextRun(nextRunOf(object, now), now);

    Widget button({
      required Key key,
      required IconData icon,
      required String label,
      required String tooltip,
      required KubeActionSpec probe,
      required VoidCallback onPressed,
    }) => widget.deleted
        ? KubeActionButton(
            key: key,
            icon: icon,
            label: label,
            tooltip: tooltip,
            deniedReason: gone,
            onTap: () {},
          )
        : KubeRunnerButton(
            key: key,
            runner: runner,
            spec: probe,
            icon: icon,
            label: label,
            tooltip: tooltip,
            onPressed: onPressed,
          );

    return [
      button(
        key: const Key('kube.cronjob.suspend'),
        icon: suspended ? Icons.play_arrow_rounded : Icons.pause_rounded,
        label: suspended ? 'Lanjutkan' : 'Suspend',
        tooltip: suspended
            ? 'Di-suspend. Lanjutkan pembuatan Job terjadwal.\n$next'
            : 'Hentikan sementara pembuatan Job terjadwal.\n$next',
        probe: suspendSpec(object, suspend: !suspended, type: type, now: now),
        // Jadwal berikutnya dihitung saat diklik, bukan saat panel dibangun.
        onPressed: () => unawaited(
          runner.run(
            context,
            suspendSpec(object, suspend: !suspended, type: type),
          ),
        ),
      ),
      button(
        key: const Key('kube.cronjob.run'),
        icon: Icons.play_circle_outline_rounded,
        label: 'Jalankan sekarang',
        tooltip: 'Buat Job baru dari template CronJob ini sekarang',
        // Hanya untuk alasan penolakan (tingkat, mode global, RBAC create
        // jobs); nama Job yang sebenarnya dibuat baru tiap klik.
        probe: runNowSpec(object, 'xxxxx', cronJobType: type),
        onPressed: () => unawaited(_runNow(runner, object)),
      ),
    ];
  }

  Future<void> _runNow(ActionRunner runner, Map<String, dynamic> cronJob) async {
    final spec = runNowSpec(cronJob, manualJobSuffix(), cronJobType: widget.type);
    final result = await runner.run(context, spec);
    if (result is! ActionDone || !mounted) return;
    final job = result.result.object;
    final open = widget.onOpenLogs;
    // Menggantikan toast "selesai" dari runner: peringatan server ikut.
    final w = result.result.warnings;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            'Job ${spec.name} dibuat dari CronJob '
            '${_metaText(cronJob, 'name')}.'
            '${w.isEmpty ? '' : ' Peringatan server: ${w.join('; ')}'}',
          ),
          duration: const Duration(seconds: 8),
          behavior: SnackBarBehavior.floating,
          // Dengan tombol aksi, SnackBar bawaannya menetap sampai disentuh;
          // pemberitahuan ini harus hilang sendiri.
          persist: false,
          showCloseIcon: true,
          action: open == null || job == null
              ? null
              : SnackBarAction(
                  key: const Key('kube.cronjob.openLogs'),
                  label: 'Buka log',
                  onPressed: () => open(kJobType, job),
                ),
        ),
      );
  }

  /// Objek masih ada tetapi sedang dihapus (finalizer, masa tenggang pod).
  /// Tidak ada tombol hapus paksa atau lepas finalizer.
  Widget _deletingBand(Deleting d) => Container(
    key: const Key('kube.detail.deleting'),
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
    decoration: BoxDecoration(
      color: AppTheme.warning.withValues(alpha: 0.10),
      border: Border(
        bottom: BorderSide(color: AppTheme.warning.withValues(alpha: 0.3)),
      ),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(
            Icons.hourglass_top_rounded,
            size: 15,
            color: AppTheme.warning,
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            deletingText(widget.type, d),
            style: TextStyle(color: AppTheme.textPrimary, fontSize: 12),
          ),
        ),
      ],
    ),
  );

  Widget _band() => Container(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
    decoration: BoxDecoration(
      color: AppTheme.warning.withValues(alpha: 0.10),
      border: Border(
        bottom: BorderSide(color: AppTheme.warning.withValues(alpha: 0.3)),
      ),
    ),
    child: Row(
      children: [
        Icon(
          widget.deleted
              ? Icons.delete_outline_rounded
              : Icons.swap_horiz_rounded,
          size: 15,
          color: AppTheme.warning,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            !widget.deleted
                ? 'Objek aslinya sudah diganti. Yang tampil adalah objek lain '
                      'dengan nama yang sama.'
                : widget.onReopen == null
                ? 'Objek ini sudah dihapus dari cluster. Yang tampil adalah '
                      'isi terakhir yang diketahui.'
                : 'Objek ini sudah dihapus, lalu dibuat lagi dengan nama yang '
                      'sama. Yang tampil adalah isi terakhir objek lama.',
            style: TextStyle(color: AppTheme.textPrimary, fontSize: 12),
          ),
        ),
        if (widget.onReopen != null) ...[
          const SizedBox(width: 8),
          KubeInlineButton(
            key: const Key('kube.detail.reopen'),
            label: 'Buka yang baru',
            color: AppTheme.warning,
            onTap: widget.onReopen!,
          ),
        ],
      ],
    ),
  );

  Widget _tabs() => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8),
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: AppTheme.border)),
    ),
    child: Row(
      children: [
        for (final t in _Tab.values)
          Flexible(
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                key: Key('kube.detail.tab.${t.id}'),
                onTap: () => setState(() => _tab = t),
                child: Container(
                  height: 34,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(
                        width: 2,
                        color: t == _tab ? AppTheme.accent : Colors.transparent,
                      ),
                    ),
                  ),
                  child: Text(
                    t.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: t == _tab
                          ? AppTheme.textPrimary
                          : AppTheme.textMuted,
                      fontSize: 12.5,
                      fontWeight: t == _tab ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

/// Bingkai panel: kepala (kembali, jenis, nama, status, tutup) + isi. Dipakai
/// juga selagi objek terkait masih diambil.
class ResourceDetailFrame extends StatelessWidget {
  const ResourceDetailFrame({
    super.key,
    required this.type,
    required this.namespace,
    required this.name,
    required this.child,
    this.status,
    this.statusMuted = false,
    this.onBack,
    this.backLabel,
    this.onClose,
  });

  final KubeResourceType type;
  final String namespace;
  final String name;
  final Widget child;
  final Status? status;
  final bool statusMuted;
  final VoidCallback? onBack;
  final String? backLabel;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final s = status;
    return Container(
      key: const Key('kube.detail'),
      decoration: BoxDecoration(
        color: AppTheme.bg,
        border: Border(left: BorderSide(color: AppTheme.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            color: AppTheme.surface,
            padding: EdgeInsets.fromLTRB(onBack == null ? 16 : 6, 8, 6, 8),
            child: Row(
              children: [
                if (onBack != null)
                  GhostIconButton(
                    key: const Key('kube.detail.back'),
                    icon: Icons.arrow_back_rounded,
                    tooltip: backLabel == null
                        ? 'Kembali'
                        : 'Kembali ke $backLabel',
                    onTap: onBack,
                  ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        [
                          type.kind,
                          if (namespace.isNotEmpty) namespace,
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppTheme.textMuted,
                          fontSize: 11.5,
                        ),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppTheme.textPrimary,
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
                if (s != null && s.text.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Pill(
                    s.text,
                    color: statusMuted
                        ? AppTheme.textMuted
                        : severityColor(s.severity),
                  ),
                ],
                if (onClose != null)
                  GhostIconButton(
                    key: const Key('kube.detail.close'),
                    icon: Icons.close_rounded,
                    tooltip: 'Tutup (Esc)',
                    onTap: onClose,
                  ),
              ],
            ),
          ),
          Divider(height: 1, color: AppTheme.border),
          Expanded(child: child),
        ],
      ),
    );
  }
}

Widget _spinner(String text) => Center(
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
      Text(text, style: TextStyle(color: AppTheme.textMuted, fontSize: 13)),
    ],
  ),
);

/// Isi panel selagi objek terkait diambil, atau alasan ia tidak bisa dibuka.
class ResourceDetailPending extends StatelessWidget {
  const ResourceDetailPending({
    super.key,
    required this.name,
    required this.failure,
    required this.onRetry,
  });

  final String name;
  final KubeFailure? failure;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final f = failure;
    if (f == null) return _spinner('Memuat $name…');
    return _failureBox('Tidak bisa membuka $name', f, onRetry);
  }
}

/// Alasan gagal; bisa digulir agar muat di panel yang pendek.
Widget _failureBox(String title, KubeFailure f, VoidCallback onRetry) => Center(
  child: SingleChildScrollView(
    child: PanelMessage(
      icon: f.kind == KubeFailureKind.forbidden
          ? Icons.lock_outline_rounded
          : Icons.error_outline_rounded,
      iconColor: AppTheme.danger,
      title: title,
      message: f.full,
      onAction: onRetry,
    ),
  ),
);

// --- Event -------------------------------------------------------------------

const _eventsType = KubeResourceType(
  group: '',
  version: 'v1',
  kind: 'Event',
  plural: 'events',
  namespaced: true,
  verbs: ['list', 'watch'],
);

/// Event milik satu objek, dipantau langsung selama tab ini tampil.
class _EventsTab extends StatefulWidget {
  const _EventsTab({
    super.key,
    required this.session,
    required this.client,
    required this.object,
    required this.paused,
  });

  final ClusterSession session;
  final KubeClient client;
  final Map<String, dynamic> object;
  final ValueListenable<bool>? paused;

  @override
  State<_EventsTab> createState() => _EventsTabState();
}

class _EventsTabState extends State<_EventsTab> {
  late final List<ResourceStore> _stores;
  bool _warningsOnly = false;

  @override
  void initState() {
    super.initState();
    final o = widget.object;
    final ns = _metaText(o, 'namespace');
    final uid = _metaText(o, 'uid');
    final name = _metaText(o, 'name');
    _stores = [
      for (final id in {
        if (uid.isNotEmpty) uid,
        // Kubelet mengisi uid event Node dengan NAMA node-nya.
        if (o['kind'] == 'Node' && o['apiVersion'] == 'v1') name,
      })
        ResourceStore(
          widget.client,
          widget.session.discovery?.byPlural('', 'events') ?? _eventsType,
          // Event objek cluster-scoped disimpan di namespace `default`.
          namespaces: {ns.isEmpty ? 'default' : ns},
          fieldSelector: 'involvedObject.uid=$id',
        ),
    ];
    for (final s in _stores) {
      s.addListener(_changed);
      unawaited(s.start());
    }
    widget.paused?.addListener(_syncPause);
    _syncPause();
  }

  @override
  void didUpdateWidget(_EventsTab old) {
    super.didUpdateWidget(old);
    if (identical(old.paused, widget.paused)) return;
    old.paused?.removeListener(_syncPause);
    widget.paused?.addListener(_syncPause);
    _syncPause();
  }

  void _syncPause() {
    final paused = widget.paused?.value ?? false;
    for (final s in _stores) {
      paused ? s.pause() : s.resume();
    }
  }

  @override
  void dispose() {
    widget.paused?.removeListener(_syncPause);
    for (final s in _stores) {
      s.dispose();
    }
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _retry() {
    final f = _stores.map((s) => s.failure).nonNulls.firstOrNull;
    if (widget.session.userRetry(f)) return;
    for (final s in _stores) {
      unawaited(s.retry());
    }
  }

  static bool _warning(Map<String, dynamic> e) => e['type'] == 'Warning';

  @override
  Widget build(BuildContext context) {
    final all = [for (final s in _stores) ...s.items];
    final failure = _stores.map((s) => s.failure).nonNulls.firstOrNull;
    if (all.isEmpty) {
      if (failure != null) {
        return _failureBox('Gagal memuat event', failure, _retry);
      }
      if (_stores.any((s) => !s.complete)) return _spinner('Memuat event…');
      return const PanelMessage(
        icon: Icons.event_note_outlined,
        message:
            'Tidak ada event untuk objek ini. Kubernetes hanya menyimpan '
            'event beberapa waktu (biasanya 1 jam).',
      );
    }
    final epoch = DateTime.fromMillisecondsSinceEpoch(0);
    final times = {for (final e in all) e: eventLastTime(e) ?? epoch};
    final rows = [
      for (final e in all)
        if (!_warningsOnly || _warning(e)) e,
    ]..sort((a, b) => times[b]!.compareTo(times[a]!));
    final warnings = all.where(_warning).length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              FilterTab(
                label: 'Semua (${all.length})',
                active: !_warningsOnly,
                onTap: () => setState(() => _warningsOnly = false),
              ),
              FilterTab(
                key: const Key('kube.detail.events.warnings'),
                label: 'Peringatan ($warnings)',
                active: _warningsOnly,
                color: AppTheme.warning,
                onTap: () => setState(() => _warningsOnly = true),
              ),
            ],
          ),
        ),
        if (failure != null) _stale(failure.full, _retry),
        Expanded(
          child: rows.isEmpty
              ? const PanelMessage(
                  icon: Icons.check_circle_outline_rounded,
                  message: 'Tidak ada peringatan untuk objek ini.',
                )
              : SelectionArea(
                  child: ListView.builder(
                    padding: const EdgeInsets.fromLTRB(16, 6, 16, 20),
                    itemCount: rows.length,
                    itemBuilder: (_, i) => _event(rows[i], times[rows[i]]!),
                  ),
                ),
        ),
      ],
    );
  }

  Widget _event(Map<String, dynamic> e, DateTime last) {
    final color = _warning(e) ? AppTheme.warning : AppTheme.textMuted;
    final series = e['series'];
    final count = (series is Map ? series['count'] : null) ?? e['count'];
    final source = e['source'];
    final from =
        (source is Map ? source['component'] : null) ?? e['reportingComponent'];
    final faint = TextStyle(color: AppTheme.textFaint, fontSize: 11.5);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: StatusDot(color, size: 7),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          Flexible(
                            child: Text(
                              '${e['reason'] ?? ''}',
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: _warning(e)
                                    ? color
                                    : AppTheme.textPrimary,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (count is num && count > 1) ...[
                            const SizedBox(width: 6),
                            Text('×$count', style: faint),
                          ],
                        ],
                      ),
                    ),
                    if (last.millisecondsSinceEpoch > 0)
                      Text(
                        '${formatAge(last, columnsClock())} lalu',
                        style: faint,
                      ),
                  ],
                ),
                Text(
                  '${e['message'] ?? e['note'] ?? ''}',
                  style: TextStyle(color: AppTheme.textMuted, fontSize: 12.5),
                ),
                if (from is String && from.isNotEmpty) Text(from, style: faint),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Pita kecil: data yang tampil tidak lagi lengkap.
Widget _stale(String text, VoidCallback onRetry) => Padding(
  padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
  child: Row(
    children: [
      Icon(Icons.error_outline_rounded, size: 15, color: AppTheme.danger),
      const SizedBox(width: 8),
      Expanded(
        child: Text(
          text,
          style: TextStyle(color: AppTheme.textPrimary, fontSize: 12),
        ),
      ),
      const SizedBox(width: 8),
      KubeInlineButton(
        label: 'Coba lagi',
        color: AppTheme.danger,
        onTap: onRetry,
      ),
    ],
  ),
);

// --- Relasi ------------------------------------------------------------------

/// Pemilik dan turunan objek. Turunan dibaca saat tab dibuka, lalu dibaca
/// ulang (ditunda sebentar) setiap objeknya berubah.
class _RelationsTab extends StatefulWidget {
  const _RelationsTab({
    super.key,
    required this.session,
    required this.client,
    required this.object,
    required this.frozen,
    required this.onNavigate,
  });

  final ClusterSession session;
  final KubeClient client;
  final Map<String, dynamic> object;

  /// Jangan membaca ulang (objek dihapus / tab tersembunyi).
  final bool frozen;
  final void Function(RelatedRef) onNavigate;

  @override
  State<_RelationsTab> createState() => _RelationsTabState();
}

class _RelationsTabState extends State<_RelationsTab> {
  static const _reloadDelay = Duration(seconds: 1);

  List<RelationGroup>? _groups;
  KubeFailure? _failure;
  bool _loading = false;

  /// Naik tiap pembacaan; jawaban dari pembacaan lama diabaikan.
  int _gen = 0;
  Timer? _reload;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(_RelationsTab old) {
    super.didUpdateWidget(old);
    if (widget.frozen) {
      _reload?.cancel();
      _reload = null;
    } else if (old.frozen ||
        _metaText(old.object, 'resourceVersion') !=
            _metaText(widget.object, 'resourceVersion')) {
      _reload ??= Timer(_reloadDelay, () {
        _reload = null;
        unawaited(_load());
      });
    }
  }

  @override
  void dispose() {
    _gen++;
    _reload?.cancel();
    super.dispose();
  }

  void _retry() {
    if (!widget.session.userRetry(_failure)) unawaited(_load());
  }

  Future<void> _load() async {
    final d = widget.session.discovery;
    if (d == null) return;
    final gen = ++_gen;
    setState(() => _loading = true);
    List<RelationGroup>? groups;
    KubeFailure? failure;
    try {
      groups = await childGroups(
        widget.client,
        d,
        widget.object,
        cancelled: () => gen != _gen,
      );
    } catch (e) {
      failure = describeKubeError(e, context: widget.session.context);
    }
    if (gen != _gen) return;
    setState(() {
      _loading = false;
      _groups = groups ?? _groups;
      _failure = failure;
    });
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.session.discovery;
    final owners = d == null
        ? const <RelatedRef>[]
        : ownersOf(widget.object, d);
    final unknown = d == null
        ? const <({String apiVersion, String kind, String name})>[]
        : unresolvedOwnersOf(widget.object, d);
    final groups = _groups ?? const <RelationGroup>[];
    if (owners.isEmpty && unknown.isEmpty && groups.isEmpty) {
      if (_failure != null) {
        return _failureBox('Gagal memuat relasi', _failure!, _retry);
      }
      if (_loading) return _spinner('Memuat relasi…');
      return const PanelMessage(
        icon: Icons.account_tree_outlined,
        message: 'Tidak ada relasi yang dikenali untuk objek ini.',
      );
    }
    // Baris dibuat malas: satu Service bisa memilih ratusan Pod.
    final rows = <Widget Function()>[
      if (owners.isNotEmpty || unknown.isNotEmpty)
        () => _title('Pemilik', null, first: true),
      for (final r in owners) () => _ref(r),
      for (final o in unknown)
        () => _blocked(
          Icons.help_outline_rounded,
          '${o.kind} ${o.name}: tidak bisa dibuka, jenis ${o.kind} '
          '(${o.apiVersion}) tidak tersedia di cluster ini.',
        ),
      if (_failure != null) () => _stale(_failure!.full, _retry),
      for (final g in groups) ...[
        () => _title(
          g.title,
          g.failure != null
              ? null
              : '${g.refs.length}${g.truncated ? '+' : ''}',
        ),
        if (g.failure != null)
          () => _unavailable(g.failure!)
        else if (g.refs.isEmpty)
          () => _note(
            g.truncated
                ? 'Tidak ditemukan di $kRelationScanLimit objek pertama yang '
                      'dibaca; sisanya tidak diperiksa.'
                : 'Tidak ada.',
          ),
        for (final r in g.refs) () => _ref(r),
        if (g.truncated && g.refs.isNotEmpty)
          () => _note(
            'Hanya ${g.refs.length} yang ditampilkan; masih ada yang lain. '
            'Pakai tabel dan saringan untuk melihat semuanya.',
          ),
      ],
      if (_groups == null && _loading)
        () => Padding(
          padding: const EdgeInsets.only(top: 20),
          child: _spinner('Memuat turunan…'),
        ),
    ];
    return Stack(
      children: [
        ListView.builder(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
          itemCount: rows.length,
          itemBuilder: (_, i) => rows[i](),
        ),
        Positioned(
          top: 4,
          right: 6,
          child: GhostIconButton(
            icon: Icons.refresh_rounded,
            tooltip: 'Muat ulang relasi',
            size: 16,
            busy: _loading,
            onTap: _retry,
          ),
        ),
      ],
    );
  }

  Widget _title(String title, String? count, {bool first = false}) => Padding(
    padding: EdgeInsets.only(top: first ? 4 : 16, bottom: 6),
    child: Row(
      children: [
        SectionLabel(title),
        if (count != null) ...[
          const SizedBox(width: 8),
          Text(
            count,
            style: TextStyle(color: AppTheme.textFaint, fontSize: 11.5),
          ),
        ],
      ],
    ),
  );

  Widget _note(String text) =>
      Text(text, style: TextStyle(color: AppTheme.textMuted, fontSize: 12.5));

  Widget _unavailable(KubeFailure f) => _blocked(
    f.kind == KubeFailureKind.forbidden
        ? Icons.lock_outline_rounded
        : Icons.error_outline_rounded,
    'Tidak tersedia: ${f.full}',
  );

  /// Baris yang tidak bisa diklik, dengan alasannya.
  Widget _blocked(IconData icon, String text) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 14, color: AppTheme.textFaint),
        const SizedBox(width: 8),
        Expanded(child: _note(text)),
      ],
    ),
  );

  Widget _ref(RelatedRef r) {
    final s = r.status;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: Key('kube.rel.${r.type.group}/${r.type.plural}/${r.name}'),
        onTap: () => widget.onNavigate(r),
        borderRadius: BorderRadius.circular(AppTheme.rSm),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
          child: Row(
            children: [
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: r.name,
                        style: TextStyle(color: AppTheme.textPrimary),
                      ),
                      if (s == null)
                        TextSpan(
                          text: '  ${r.type.kind}',
                          style: TextStyle(color: AppTheme.textFaint),
                        ),
                    ],
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12.5),
                ),
              ),
              if (s != null && s.text.isNotEmpty) ...[
                const SizedBox(width: 8),
                Text(
                  s.text,
                  style: TextStyle(
                    color: severityColor(s.severity),
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              const SizedBox(width: 4),
              Icon(
                Icons.chevron_right_rounded,
                size: 16,
                color: AppTheme.textFaint,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// --- YAML --------------------------------------------------------------------

/// Baris per paragraf: sebagian besar manifes muat dalam satu potongan, dan
/// ConfigMap besar tetap digambar malas.
const _yamlChunk = 300;
const _yamlLineChars = 2000;

final _yamlKey = RegExp(r'^(\s*(?:- )*)([^\s:#"][^:]*:)(?=\s|$)');

/// YAML hanya-baca dari objek yang sudah aman ditampilkan.
class _YamlTab extends StatefulWidget {
  const _YamlTab({
    super.key,
    required this.object,
    required this.secret,
    this.edit,
  });

  final Map<String, dynamic> object;
  final bool secret;

  /// Tombol "Edit"; null = tanpa aksi pengubah.
  final Widget? edit;

  @override
  State<_YamlTab> createState() => _YamlTabState();
}

class _YamlTabState extends State<_YamlTab> {
  late String _yaml = toYaml(widget.object);
  late List<String> _lines = _split();

  List<String> _split() => _yaml.trimRight().split('\n');

  @override
  void didUpdateWidget(_YamlTab old) {
    super.didUpdateWidget(old);
    if (identical(old.object, widget.object)) return;
    _yaml = toYaml(widget.object);
    _lines = _split();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: _yaml));
    if (!mounted) return;
    kubeToast(
      context,
      widget.secret
          ? 'YAML disalin; nilai Secret tetap disamarkan.'
          : 'YAML disalin ke papan klip.',
    );
  }

  @override
  Widget build(BuildContext context) {
    final chunks = (_lines.length + _yamlChunk - 1) ~/ _yamlChunk;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  widget.secret
                      ? 'Hanya-baca · nilai Secret disamarkan'
                      : 'Hanya-baca · tanpa managedFields',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: AppTheme.textFaint, fontSize: 11.5),
                ),
              ),
              KubeInlineButton(
                key: const Key('kube.detail.yaml.copy'),
                label: 'Salin',
                color: AppTheme.textMuted,
                onTap: _copy,
              ),
              if (widget.edit case final edit?) ...[
                const SizedBox(width: 6),
                edit,
              ],
            ],
          ),
        ),
        Expanded(
          child: SelectionArea(
            child: ListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
              itemCount: chunks,
              itemBuilder: (_, i) => Text.rich(
                TextSpan(children: _spans(i * _yamlChunk)),
                style: TextStyle(
                  color: AppTheme.textPrimary,
                  fontFamily: 'Menlo',
                  fontSize: 11.5,
                  height: 1.5,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  List<TextSpan> _spans(int from) {
    final to = (from + _yamlChunk).clamp(0, _lines.length);
    final key = TextStyle(color: AppTheme.accent);
    return [
      for (var i = from; i < to; i++) ...[
        ..._line(_lines[i], key),
        if (i < to - 1) const TextSpan(text: '\n'),
      ],
    ];
  }

  List<TextSpan> _line(String raw, TextStyle key) {
    final line = raw.length <= _yamlLineChars
        ? raw
        : '${raw.substring(0, _yamlLineChars)}… (dipotong di tampilan)';
    final m = _yamlKey.firstMatch(line);
    if (m == null) return [TextSpan(text: line)];
    return [
      TextSpan(text: m[1]),
      TextSpan(text: m[2], style: key),
      TextSpan(text: line.substring(m.end)),
    ];
  }
}
