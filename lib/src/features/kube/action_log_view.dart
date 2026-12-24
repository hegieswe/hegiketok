// Catatan aksi Kubernetes di Pengaturan: daftar terbaru dulu, disaring per
// cluster dan per hasil. Hanya membaca berkas catatan; tidak pernah
// tersambung ke cluster.
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/action_log.dart';
import '../../kube/kube_providers.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';

/// Buka catatan aksi sebagai dialog.
Future<void> showActionLogDialog(BuildContext context) =>
    showDialog<void>(context: context, builder: (_) => const ActionLogDialog());

class ActionLogDialog extends ConsumerWidget {
  const ActionLogDialog({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final log = ref.watch(actionLogProvider);
    final height = (MediaQuery.sizeOf(context).height - 96).clamp(320.0, 640.0);
    return Dialog(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 780, maxHeight: height),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 12, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.history_rounded, size: 20, color: AppTheme.accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Catatan aksi Kubernetes',
                      style: TextStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  GhostIconButton(
                    icon: Icons.close_rounded,
                    tooltip: 'Tutup',
                    onTap: () => Navigator.of(context).maybePop(),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Text(
                  'Setiap aksi pengubah dicatat sebelum dijalankan, lalu '
                  'hasilnya. Tanpa isi YAML, body permintaan, atau nilai '
                  'Secret.',
                  style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
                ),
              ),
              if (log.value case final l?) ...[
                const SizedBox(height: 2),
                SelectableText(
                  l.path,
                  maxLines: 1,
                  style: TextStyle(
                    color: AppTheme.textFaint,
                    fontSize: 11,
                    fontFamily: 'Menlo',
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: switch (log) {
                    AsyncData(:final value) => _LiveList(log: value),
                    AsyncError(:final error) => _Message(
                      icon: Icons.error_outline_rounded,
                      color: AppTheme.danger,
                      text: error is ActionLogUnavailable
                          ? error.message
                          : 'Catatan aksi tidak bisa dibuka: $error',
                    ),
                    _ => const Center(child: CircularProgressIndicator()),
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Mendengar [ActionLog.watch] selama tampil.
class _LiveList extends StatefulWidget {
  const _LiveList({required this.log});
  final ActionLog log;

  @override
  State<_LiveList> createState() => _LiveListState();
}

class _LiveListState extends State<_LiveList> {
  StreamSubscription<List<ActionRecord>>? _sub;
  List<ActionRecord>? _records;
  String? _error;

  @override
  void initState() {
    super.initState();
    _sub = widget.log.watch().listen(
      (v) => setState(() {
        _records = v;
        _error = null;
      }),
      onError: (Object e) => setState(
        () => _error = e is ActionLogUnavailable
            ? e.message
            : 'Catatan aksi tidak terbaca: $e',
      ),
    );
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_error case final error?) {
      return _Message(
        icon: Icons.error_outline_rounded,
        color: AppTheme.danger,
        text: error,
      );
    }
    final records = _records;
    if (records == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return ActionLogList(records: records, isRunning: widget.log.isRunning);
  }
}

/// Saringan hasil. [unknown] = tanpa hasil (berhenti di tengah, atau masih
/// berjalan).
enum _OutcomeFilter { all, succeeded, failed, uncertain, cancelled, unknown }

const _filterLabels = {
  _OutcomeFilter.all: 'Semua',
  _OutcomeFilter.succeeded: 'Berhasil',
  _OutcomeFilter.failed: 'Gagal',
  _OutcomeFilter.uncertain: 'Tidak pasti',
  _OutcomeFilter.cancelled: 'Dibatalkan',
  _OutcomeFilter.unknown: 'Belum ada hasil',
};

bool _matches(_OutcomeFilter f, ActionOutcome o) => switch (f) {
  _OutcomeFilter.all => true,
  _OutcomeFilter.succeeded => o == ActionOutcome.succeeded,
  _OutcomeFilter.failed => o == ActionOutcome.failed,
  _OutcomeFilter.uncertain => o == ActionOutcome.uncertain,
  _OutcomeFilter.cancelled => o == ActionOutcome.cancelled,
  _OutcomeFilter.unknown => o == ActionOutcome.started,
};

String _clusterKey(ActionRecord r) => '${r.contextFile}#${r.contextName}';

String _baseName(String path) => path.split('/').last;

/// Daftar catatan (sudah terbaru dulu) dengan saringan cluster dan hasil.
class ActionLogList extends StatefulWidget {
  const ActionLogList({super.key, required this.records, this.isRunning});

  final List<ActionRecord> records;

  /// Aksi yang masih berjalan di app ini: tanpa hasil, tetapi belum tentu
  /// berhenti.
  final bool Function(String id)? isRunning;

  @override
  State<ActionLogList> createState() => _ActionLogListState();
}

class _ActionLogListState extends State<ActionLogList> {
  String? _cluster; // null = semua
  var _outcome = _OutcomeFilter.all;

  /// Kunci cluster → label. Nama konteks yang sama di berkas lain dibedakan
  /// dengan nama berkasnya.
  Map<String, String> _clusters() {
    final byKey = <String, ActionRecord>{};
    for (final r in widget.records) {
      byKey.putIfAbsent(_clusterKey(r), () => r);
    }
    final names = <String, int>{};
    for (final r in byKey.values) {
      names[r.contextName] = (names[r.contextName] ?? 0) + 1;
    }
    final entries = byKey.entries.toList()
      ..sort((a, b) => a.value.contextName.compareTo(b.value.contextName));
    return {
      for (final e in entries)
        e.key: names[e.value.contextName]! > 1
            ? '${e.value.contextName} · ${_baseName(e.value.contextFile)}'
            : e.value.contextName,
    };
  }

  @override
  Widget build(BuildContext context) {
    final clusters = _clusters();
    final shown = [
      for (final r in widget.records)
        if ((_cluster == null || _clusterKey(r) == _cluster) &&
            _matches(_outcome, r.outcome))
          r,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _clusterPicker(clusters),
            const SizedBox(width: 4),
            for (final f in _OutcomeFilter.values)
              FilterTab(
                key: Key('actionLog.outcome.${f.name}'),
                label: _filterLabels[f]!,
                active: _outcome == f,
                onTap: () => setState(() => _outcome = f),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          widget.records.isEmpty
              ? ''
              : 'Menampilkan ${shown.length} dari ${widget.records.length} aksi',
          style: TextStyle(color: AppTheme.textFaint, fontSize: 11),
        ),
        const SizedBox(height: 6),
        Expanded(
          child: widget.records.isEmpty
              ? const _Message(
                  icon: Icons.history_toggle_off_rounded,
                  text:
                      'Belum ada aksi yang tercatat. Aksi pengubah dari tab '
                      'cluster (hapus, scale, edit, dan lainnya) akan muncul '
                      'di sini.',
                )
              : shown.isEmpty
              ? const _Message(
                  icon: Icons.filter_alt_off_outlined,
                  text: 'Tidak ada aksi yang cocok dengan saringan ini.',
                )
              : ListView.separated(
                  itemCount: shown.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 6),
                  itemBuilder: (_, i) => _Row(
                    record: shown[i],
                    running:
                        shown[i].id != null &&
                        (widget.isRunning?.call(shown[i].id!) ?? false),
                  ),
                ),
        ),
      ],
    );
  }

  Widget _clusterPicker(Map<String, String> clusters) {
    final label = clusters[_cluster] ?? 'Semua cluster';
    TextStyle item = TextStyle(color: AppTheme.textPrimary, fontSize: 13);
    return PopupMenuButton<String>(
      key: const Key('actionLog.cluster'),
      tooltip: 'Saring per cluster',
      position: PopupMenuPosition.under,
      initialValue: _cluster ?? '',
      onSelected: (v) => setState(() => _cluster = v.isEmpty ? null : v),
      itemBuilder: (_) => [
        PopupMenuItem(
          value: '',
          height: 38,
          child: Text('Semua cluster', style: item),
        ),
        for (final e in clusters.entries)
          PopupMenuItem(
            value: e.key,
            height: 38,
            child: Text(e.value, style: item),
          ),
      ],
      child: Container(
        constraints: const BoxConstraints(maxWidth: 240),
        padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppTheme.rSm),
          border: Border.all(
            color: _cluster == null ? AppTheme.border : AppTheme.accent,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.hub_outlined, size: 14, color: AppTheme.textMuted),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: _cluster == null
                      ? AppTheme.textMuted
                      : AppTheme.textPrimary,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Icon(
              Icons.arrow_drop_down_rounded,
              size: 18,
              color: AppTheme.textMuted,
            ),
          ],
        ),
      ),
    );
  }
}

const _months = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'Mei',
  'Jun',
  'Jul',
  'Agu',
  'Sep',
  'Okt',
  'Nov',
  'Des',
];

String _two(int n) => n.toString().padLeft(2, '0');

/// Label dan warna hasil di daftar.
(String, Color, IconData) _outcomeView(
  ActionOutcome o, {
  required bool running,
}) => switch (o) {
  ActionOutcome.succeeded => (
    'berhasil',
    AppTheme.success,
    Icons.check_circle_outline_rounded,
  ),
  ActionOutcome.failed => (
    'gagal',
    AppTheme.danger,
    Icons.error_outline_rounded,
  ),
  ActionOutcome.uncertain => (
    'tidak pasti',
    AppTheme.warning,
    Icons.help_outline_rounded,
  ),
  ActionOutcome.cancelled => (
    'dibatalkan',
    AppTheme.textMuted,
    Icons.block_rounded,
  ),
  ActionOutcome.started when running => (
    'sedang berjalan',
    AppTheme.info,
    Icons.hourglass_top_rounded,
  ),
  ActionOutcome.started => (
    'tidak diketahui (app berhenti?)',
    AppTheme.warning,
    Icons.report_gmailerrorred_rounded,
  ),
};

class _Row extends StatelessWidget {
  const _Row({required this.record, required this.running});

  final ActionRecord record;
  final bool running;

  @override
  Widget build(BuildContext context) {
    final r = record;
    final t = r.time.toLocal();
    final (label, color, icon) = _outcomeView(r.outcome, running: running);
    final where = [
      r.contextName,
      if (r.namespace != null) 'ns ${r.namespace}',
      r.server,
    ].join('  ·  ');
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 9, 10, 9),
      decoration: BoxDecoration(
        color: AppTheme.surfaceInput,
        borderRadius: BorderRadius.circular(AppTheme.rMd),
        border: Border.all(color: AppTheme.border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 64,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}',
                  style: TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 12,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${t.day} ${_months[t.month - 1]} ${t.year}',
                  style: TextStyle(color: AppTheme.textFaint, fontSize: 10.5),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(
                              text: '${r.verb} ',
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            TextSpan(
                              text: '${r.kind}/${r.name}',
                              style: const TextStyle(fontFamily: 'Menlo'),
                            ),
                          ],
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppTheme.textPrimary,
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                    if (r.dryRun) ...[
                      const SizedBox(width: 8),
                      Pill(
                        'dry-run',
                        color: AppTheme.violet,
                        icon: Icons.science_outlined,
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  where,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: AppTheme.textFaint, fontSize: 11),
                ),
                if (r.detail case final d? when d.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    d,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: AppTheme.textMuted, fontSize: 11.5),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 10),
          Pill(label, color: color, icon: icon),
        ],
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({required this.icon, required this.text, this.color});

  final IconData icon;
  final String text;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = color ?? AppTheme.textFaint;
    return Center(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 32, color: c),
            const SizedBox(height: 10),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Text(
                text,
                textAlign: TextAlign.center,
                style: TextStyle(color: AppTheme.textMuted, fontSize: 12.5),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
