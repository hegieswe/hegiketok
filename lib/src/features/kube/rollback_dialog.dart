// Dialog rollback Deployment (spec 7.3 "Aksi"): daftar revisi dari
// ReplicaSet milik Deployment (uid pemilik), revisi aktif ditandai dan
// tidak bisa dipilih, diff template pod sekarang → revisi tujuan, lalu
// dijalankan lewat ActionRunner sebagai aksi destruktif.
//
// Prasyarat dari Deployment yang dilihat (JSON patch `test` atas uid,
// revisi, dan template pod): bila salah satunya berubah di server sejak
// itu, server menolaknya, lalu Deployment dan daftar revisinya dimuat ulang
// dan diff dihitung lagi. Status dan anotasi lain yang berubah tidak
// menolaknya.
import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../kube/action_runner.dart';
import '../../kube/cluster_session.dart';
import '../../kube/kube_client.dart';
import '../../kube/kube_errors.dart';
import '../../kube/line_diff.dart';
import '../../kube/relations.dart' show labelSelectorOf;
import '../../kube/resource_columns.dart' show formatAge;
import '../../kube/workload_actions.dart';
import '../../theme/app_theme.dart';
import 'action_dialog.dart' show showActionResult;
import 'diff_view.dart';
import 'workload_dialog_parts.dart';

/// ReplicaSet yang dibaca paling banyak untuk daftar revisi.
const _rsScanLimit = 2000;

/// Buka dialog rollback untuk [object] (Deployment mentah). true = berhasil.
Future<bool> openRollbackDialog(
  BuildContext context, {
  required ActionRunner runner,
  required ClusterSession session,
  required KubeResourceType type,
  required Map<String, dynamic> object,
}) async {
  final done = await showDialog<bool>(
    context: context,
    builder: (_) => RollbackDialog(
      runner: runner,
      session: session,
      type: type,
      object: object,
    ),
  );
  return done ?? false;
}

class RollbackDialog extends StatefulWidget {
  const RollbackDialog({
    super.key,
    required this.runner,
    required this.session,
    required this.type,
    required this.object,
  });

  final ActionRunner runner;
  final ClusterSession session;
  final KubeResourceType type;
  final Map<String, dynamic> object;

  @override
  State<RollbackDialog> createState() => _RollbackDialogState();
}

class _RollbackDialogState extends State<RollbackDialog> {
  late Map<String, dynamic> _deployment = widget.object;

  /// null = sedang dimuat.
  List<Revision>? _revisions;
  bool _truncated = false;
  int? _selected;
  String? _problem;
  String? _conflict;

  /// Hasil rollback sebelumnya tidak pasti: periksa dulu, bukan mengulang.
  String? _uncertain;
  bool _running = false;
  bool _disposed = false;
  int _loads = 0;

  /// Diff untuk revisi terpilih, diingat sampai Deployment atau pilihannya
  /// berubah.
  (Map<String, dynamic>, Revision, List<DiffLine>)? _diff;

  String get _name => _meta('name') ?? '';
  String? get _namespace => _meta('namespace');

  String? _meta(String field) {
    final m = _deployment['metadata'];
    final v = m is Map ? m[field] : null;
    return v is String && v.isNotEmpty ? v : null;
  }

  @override
  void initState() {
    super.initState();
    widget.runner.addListener(_rebuild);
    unawaited(_load());
  }

  @override
  void dispose() {
    _disposed = true;
    widget.runner.removeListener(_rebuild);
    super.dispose();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  Revision? get _chosen {
    for (final r in _revisions ?? const <Revision>[]) {
      if (r.number == _selected) return r;
    }
    return null;
  }

  /// Baca ReplicaSet milik [_deployment] dan susun revisinya.
  Future<void> _load() async {
    final n = ++_loads;
    final client = widget.session.client;
    final ns = _namespace;
    final rsType = widget.session.discovery?.byPlural('apps', 'replicasets');
    if (client == null || ns == null || rsType == null) {
      setState(() {
        _revisions = const [];
        _problem = client == null
            ? 'Cluster belum tersambung, jadi revisi belum bisa dibaca.'
            : 'Jenis ReplicaSet tidak tersedia di cluster ini, jadi revisinya '
                  'tidak bisa dibaca.';
      });
      return;
    }
    final spec = _deployment['spec'];
    final selector = labelSelectorOf(spec is Map ? spec['selector'] : null);
    try {
      final items = <Map<String, dynamic>>[];
      var truncated = false;
      await for (final page in client.listPages(
        rsType,
        namespace: ns,
        labelSelector: selector,
      )) {
        if (_disposed || n != _loads) return;
        items.addAll(page.items);
        if (!page.last && items.length >= _rsScanLimit) {
          truncated = true;
          break;
        }
      }
      if (_disposed || n != _loads) return;
      final revs = revisionsOf(_deployment, items);
      setState(() {
        _revisions = revs;
        _truncated = truncated;
        _problem = null;
        // Pilihan lama tetap bila masih bisa dipilih.
        final keep = _chosen;
        if (keep == null || rollbackRefusal(keep) != null) _selected = null;
      });
    } catch (e) {
      if (_disposed || n != _loads) return;
      final f = e is KubeFailure ? e : describeKubeError(e);
      setState(() {
        _revisions = const [];
        _problem = 'Daftar ReplicaSet (revisi) tidak bisa dibaca: ${f.message}';
      });
    }
  }

  Future<void> _submit() async {
    if (_running || widget.runner.busy) return;
    final to = _chosen;
    if (to == null || rollbackRefusal(to) != null) return;
    if (rollbackDeploymentRefusal(_deployment) != null) return;
    // Konflik dijelaskan pita dialog ini sesudah dibaca ulang; 422 baru
    // ditampilkan sesudah dipastikan bukan konflik (lihat _confirmStale).
    final spec = rollbackSpec(_deployment, to, type: widget.type).shownBy(
      (r) =>
          r is ActionFailed &&
          (staleObject(r.failure) || r.failure.status == 422),
    );
    final seen = _deployment;
    setState(() => _running = true);
    final ActionResult r;
    try {
      r = await widget.runner.run(context, spec);
    } finally {
      if (mounted) setState(() => _running = false);
    }
    if (!mounted) return;
    switch (r) {
      case ActionDone():
        Navigator.of(context).pop(true);
      case ActionFailed(:final failure) when staleObject(failure):
        await _reload(seen);
      case ActionFailed(:final failure) when failure.status == 422:
        // `test` yang gagal dijawab 422 berpesan umum: pastikan dengan
        // membaca ulang apakah uid, revisi, atau template-nya memang lain.
        if (!await _confirmStale(failure, seen) && mounted) {
          await showActionResult(
            context,
            spec,
            r,
            cluster: widget.session.context.name,
            production: widget.runner.production,
          );
        }
      case ActionUncertain(:final current?):
        _use(
          current,
          'Hasil rollback tidak bisa dipastikan. Deployment dan daftar '
          'revisinya dibaca ulang dari server; periksa sebelum mencoba lagi.',
          uncertain: true,
        );
      case ActionUncertain(gone: true):
        setState(() => _problem = 'Deployment-nya sudah tidak ada di server.');
      default:
        break;
    }
  }

  /// Pesan untuk Deployment [seen] yang ditolak karena kini [latest].
  /// Penyebabnya dipilih dari [latest] yang dibaca ulang, bukan dari kode
  /// status: 409 pun tidak menyebut apa yang berubah.
  String _staleNote(Map<String, dynamic> seen, Map<String, dynamic> latest) =>
      switch (rollbackChange(seen, latest)) {
        RollbackChange.replaced =>
          'Deployment $_name sudah diganti objek baru bernama sama sejak '
              'dilihat, jadi rollback belum dijalankan. Daftar revisi dan diff '
              'di bawah milik objek baru itu; periksa, lalu rollback lagi.',
        RollbackChange.template =>
          'Deployment $_name berubah sejak dilihat (revisi atau template '
              'pod-nya lain), jadi rollback belum dijalankan. Daftar revisi '
              'dan diff di bawah sudah dimuat ulang; periksa, lalu rollback '
              'lagi.',
        null =>
          'Deployment $_name berubah di server sejak dilihat, jadi rollback '
              'belum dijalankan. Daftar revisi dan diff di bawah sudah dimuat '
              'ulang; periksa, lalu rollback lagi.',
      };

  /// Galat 422 tanpa keterangan: Deployment yang uid, revisi, atau
  /// template-nya kini lain dari [seen] berarti berubah (dimuat ulang,
  /// true); selain itu galat biasa (false) yang ditampilkan pemanggil, tanpa
  /// memuat ulang.
  Future<bool> _confirmStale(
    KubeFailure failure,
    Map<String, dynamic> seen,
  ) async {
    final client = widget.session.client;
    if (client == null) return false;
    final Map<String, dynamic> latest;
    try {
      latest = await client.getJson(
        widget.type.path(namespace: _namespace, name: _name),
      );
    } catch (_) {
      // Tanpa versi terbaru tidak ada yang bisa dipastikan.
      return false;
    }
    if (!mounted || !rollbackStale(failure, seen, latest)) return false;
    _use(latest, _staleNote(seen, latest));
    return true;
  }

  /// 409: Deployment berubah atau diganti sejak [seen]; muat ulang.
  Future<void> _reload(Map<String, dynamic> seen) async {
    final client = widget.session.client;
    if (client == null) {
      setState(
        () => _problem =
            'Versi terbaru belum bisa dibaca: cluster '
            'tidak tersambung.',
      );
      return;
    }
    try {
      final latest = await client.getJson(
        widget.type.path(namespace: _namespace, name: _name),
      );
      if (!mounted) return;
      _use(latest, _staleNote(seen, latest));
    } catch (e) {
      if (!mounted) return;
      final f = e is KubeFailure ? e : describeKubeError(e);
      setState(
        () => _problem = f.kind == KubeFailureKind.notFound
            ? 'Deployment-nya sudah dihapus dari server.'
            : 'Deployment berubah di server, tetapi versi terbarunya tidak '
                  'bisa dibaca: ${f.message}',
      );
    }
  }

  void _use(
    Map<String, dynamic> latest,
    String note, {
    bool uncertain = false,
  }) {
    setState(() {
      _deployment = latest;
      _conflict = uncertain ? null : note;
      _uncertain = uncertain ? note : null;
      _problem = null;
      _diff = null;
    });
    unawaited(_load());
  }

  List<DiffLine> _diffFor(Revision r) {
    final memo = _diff;
    if (memo != null &&
        identical(memo.$1, _deployment) &&
        identical(memo.$2, r)) {
      return memo.$3;
    }
    final d = rollbackDiff(_deployment, r);
    _diff = (_deployment, r, d);
    return d;
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final busy = _running || widget.runner.busy;
    final chosen = _chosen;
    final ok = chosen != null && rollbackRefusal(chosen) == null;
    return Dialog(
      key: const Key('kube.rollback.dialog'),
      insetPadding: const EdgeInsets.all(24),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: math.min(820, size.width - 48),
          maxHeight: size.height - 48,
        ),
        child: SizedBox(
          width: math.min(820, size.width - 48),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DialogHeader(
                icon: Icons.history_rounded,
                title: 'Rollback Deployment $_name',
                subtitle: [
                  ?_namespace,
                  widget.session.context.name,
                ].join(' · '),
              ),
              if (_conflict case final note?)
                WorkloadBand(
                  key: const Key('kube.rollback.conflict'),
                  color: AppTheme.warning,
                  icon: Icons.sync_problem_rounded,
                  title: 'Objek berubah di server',
                  text: note,
                ),
              if (_uncertain case final note?)
                WorkloadBand(
                  key: const Key('kube.rollback.uncertain'),
                  color: AppTheme.warning,
                  icon: Icons.help_outline_rounded,
                  title: 'Hasilnya tidak pasti',
                  text: note,
                ),
              if (rollbackDeploymentRefusal(_deployment) case final why?)
                WorkloadBand(
                  key: const Key('kube.rollback.paused'),
                  color: AppTheme.warning,
                  icon: Icons.pause_circle_outline_rounded,
                  text: why,
                ),
              if (_problem case final p?)
                WorkloadBand(
                  key: const Key('kube.rollback.problem'),
                  color: AppTheme.danger,
                  icon: Icons.error_outline_rounded,
                  text: p,
                ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _label('Pilih revisi tujuan'),
                      const SizedBox(height: 6),
                      _revisionList(busy),
                      const SizedBox(height: 14),
                      if (chosen == null)
                        Text(
                          'Pilih revisi untuk melihat perubahan template '
                          'pod-nya.',
                          style: TextStyle(
                            color: AppTheme.textFaint,
                            fontSize: 12,
                          ),
                        )
                      else if (rollbackRefusal(chosen) case final why?)
                        WorkloadNote(
                          color: AppTheme.textMuted,
                          icon: Icons.info_outline_rounded,
                          text: why,
                        )
                      else ...[
                        _label(
                          'Perubahan template pod: sekarang → revisi '
                          '${chosen.number}',
                        ),
                        const SizedBox(height: 6),
                        DiffView(
                          key: const Key('kube.rollback.diff'),
                          lines: _diffFor(chosen),
                          maxHeight: math.max(160, size.height - 520),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'Template yang sedang berjalan diganti, lalu pod '
                          'diganti bertahap. Label pod-template-hash tidak '
                          'ikut dikirim; selain itu template revisi '
                          '${chosen.number} dipakai apa adanya.',
                          style: TextStyle(
                            color: AppTheme.textFaint,
                            fontSize: 11.5,
                            height: 1.35,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              DialogFooter(
                status: busy ? 'Menjalankan: ikuti dialognya…' : null,
                cancelKey: const Key('kube.rollback.cancel'),
                onCancel: busy ? null : () => Navigator.of(context).pop(false),
                submitKey: const Key('kube.rollback.submit'),
                submitLabel: _conflict == null ? 'Rollback…' : 'Rollback lagi…',
                danger: true,
                onSubmit:
                    busy ||
                        !ok ||
                        rollbackDeploymentRefusal(_deployment) != null
                    ? null
                    : () => unawaited(_submit()),
                runner: widget.runner,
                // Paused punya pitanya sendiri.
                probe: rollbackDeploymentRefusal(_deployment) == null
                    ? () => rollbackProbeSpec(widget.type, _deployment)
                    : null,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _label(String text) => Text(
    text.toUpperCase(),
    style: TextStyle(
      color: AppTheme.textFaint,
      fontSize: 10.5,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.6,
    ),
  );

  Widget _revisionList(bool busy) {
    final revs = _revisions;
    if (revs == null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(
          children: [
            SizedBox.square(
              dimension: 12,
              child: CircularProgressIndicator(
                strokeWidth: 1.6,
                color: AppTheme.textMuted,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              'Membaca revisi…',
              style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
            ),
          ],
        ),
      );
    }
    if (revs.isEmpty) {
      return Text(
        _problem == null
            ? 'Tidak ada revisi lain yang tercatat untuk Deployment ini.'
            : 'Tidak ada revisi yang bisa ditampilkan.',
        style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
      );
    }
    final now = DateTime.now();
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppTheme.rSm),
        border: Border.all(color: AppTheme.border),
      ),
      clipBehavior: Clip.antiAlias,
      constraints: const BoxConstraints(maxHeight: 220),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (i, r) in revs.indexed) ...[
              if (i > 0) Divider(height: 1, color: AppTheme.border),
              _revisionRow(r, now, busy),
            ],
            if (_truncated)
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(
                  'Hanya $_rsScanLimit ReplicaSet pertama yang dibaca.',
                  style: TextStyle(color: AppTheme.textFaint, fontSize: 11.5),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _revisionRow(Revision r, DateTime now, bool busy) {
    final refusal = rollbackRefusal(r);
    final selected = r.number == _selected;
    final faint = refusal != null;
    final created = r.created;
    return Material(
      color: selected
          ? AppTheme.accent.withValues(alpha: 0.12)
          : Colors.transparent,
      child: InkWell(
        key: Key('kube.rollback.rev.${r.number}'),
        mouseCursor: refusal == null && !busy
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        onTap: busy ? null : () => setState(() => _selected = r.number),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  selected && refusal == null
                      ? Icons.radio_button_checked_rounded
                      : Icons.radio_button_unchecked_rounded,
                  size: 15,
                  color: faint
                      ? AppTheme.textFaint
                      : selected
                      ? AppTheme.accent
                      : AppTheme.textMuted,
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 92,
                child: Text(
                  'Revisi ${r.number}',
                  style: TextStyle(
                    color: faint ? AppTheme.textMuted : AppTheme.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      r.images.isEmpty ? '(tanpa image)' : r.images.join(', '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: faint
                            ? AppTheme.textMuted
                            : AppTheme.textPrimary,
                        fontFamily: 'Menlo',
                        fontSize: 11.5,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      [
                        r.replicaSet,
                        if (created != null) formatAge(created, now),
                        ?r.changeCause,
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: AppTheme.textFaint,
                        fontSize: 11.5,
                      ),
                    ),
                  ],
                ),
              ),
              if (r.current)
                _chip(
                  const Key('kube.rollback.current'),
                  'aktif',
                  AppTheme.success,
                )
              else if (r.sameAsCurrent)
                _chip(null, 'sama dengan sekarang', AppTheme.textMuted),
            ],
          ),
        ),
      ),
    );
  }

  Widget _chip(Key? key, String text, Color color) => Container(
    key: key,
    margin: const EdgeInsets.only(left: 8),
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.12),
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      border: Border.all(color: color.withValues(alpha: 0.4)),
    ),
    child: Text(
      text,
      style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600),
    ),
  );
}
