// Dialog scale workload (spec 7.3 "Aksi"): jumlah replika baru, dicek
// (bilangan bulat ≥ 0, berbeda dari sekarang), peringatan bila ada HPA yang
// mengatur workload ini, lalu dijalankan lewat ActionRunner (izin sesuai
// tingkat → dry-run → perubahan nyata). Scale ke 0 aksi destruktif.
//
// Prasyarat resourceVersion dari objek saat dialog dibuka: bila objeknya
// berubah di server sejak itu, server menolak (409), objek dibaca ulang, dan
// pengguna memutuskan lagi dengan jumlah terbaru.
import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../kube/action_runner.dart';
import '../../kube/cluster_session.dart';
import '../../kube/kube_client.dart';
import '../../kube/kube_errors.dart';
import '../../kube/workload_actions.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';

/// HPA yang dibaca paling banyak saat memeriksa (satu namespace).
const _hpaScanLimit = 2000;

/// Buka dialog scale untuk [object] (mentah). true = berhasil di-scale.
Future<bool> openScaleDialog(
  BuildContext context, {
  required ActionRunner runner,
  required ClusterSession session,
  required KubeResourceType type,
  required Map<String, dynamic> object,
}) async {
  final done = await showDialog<bool>(
    context: context,
    builder: (_) => ScaleDialog(
      runner: runner,
      session: session,
      type: type,
      object: object,
    ),
  );
  return done ?? false;
}

class ScaleDialog extends StatefulWidget {
  const ScaleDialog({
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
  State<ScaleDialog> createState() => _ScaleDialogState();
}

sealed class _Hpa {
  const _Hpa();
}

class _HpaLoading extends _Hpa {
  const _HpaLoading();
}

class _HpaNames extends _Hpa {
  const _HpaNames(this.names);
  final List<String> names;
}

class _HpaUnknown extends _Hpa {
  const _HpaUnknown(this.reason);
  final String reason;
}

class _ScaleDialogState extends State<ScaleDialog> {
  late Map<String, dynamic> _obj = widget.object;
  late final _text = TextEditingController(text: '${_current()}');
  final _focus = FocusNode(debugLabel: 'scale-input');
  _Hpa _hpa = const _HpaLoading();
  String? _conflict;

  /// Hasil scale sebelumnya tidak pasti: periksa dulu, bukan mengulang.
  String? _uncertain;
  String? _problem;
  bool _running = false;
  bool _disposed = false;

  int _current() => currentReplicas(_obj);

  String get _name {
    final m = _obj['metadata'];
    return m is Map ? '${m['name'] ?? ''}' : '';
  }

  String? get _namespace {
    final m = _obj['metadata'];
    final ns = m is Map ? m['namespace'] : null;
    return ns is String && ns.isNotEmpty ? ns : null;
  }

  @override
  void initState() {
    super.initState();
    _text.addListener(_rebuild);
    widget.runner.addListener(_rebuild);
    unawaited(_loadHpa());
    // Seluruh angka terpilih: langsung bisa diketik ulang.
    _text.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _text.text.length,
    );
  }

  @override
  void dispose() {
    _disposed = true;
    widget.runner.removeListener(_rebuild);
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  /// HPA di namespace objek yang menunjuknya. Tipe HPA tidak ada di
  /// discovery = tidak mungkin ada HPA.
  Future<void> _loadHpa() async {
    final client = widget.session.client;
    final ns = _namespace;
    final hpaType = widget.session.discovery?.byPlural(
      'autoscaling',
      'horizontalpodautoscalers',
    );
    if (hpaType == null || ns == null) {
      _setHpa(const _HpaNames([]));
      return;
    }
    if (client == null) {
      _setHpa(
        const _HpaUnknown('Tidak bisa memeriksa HPA: cluster belum tersambung.'),
      );
      return;
    }
    try {
      final found = <String>[];
      var scanned = 0;
      var truncated = false;
      await for (final page in client.listPages(hpaType, namespace: ns)) {
        if (_disposed) return;
        found.addAll(hpasTargeting(widget.type, _name, page.items));
        scanned += page.items.length;
        if (scanned >= _hpaScanLimit && !page.last) {
          truncated = true;
          break;
        }
      }
      if (truncated && found.isEmpty) {
        _setHpa(
          _HpaUnknown(
            'HPA di namespace $ns terlalu banyak untuk diperiksa semua (lebih '
            'dari $_hpaScanLimit). Bila ada HPA yang mengatur workload ini, ia '
            'akan mengubah jumlah replikanya lagi.',
          ),
        );
        return;
      }
      _setHpa(_HpaNames(found));
    } catch (e) {
      final f = e is KubeFailure ? e : describeKubeError(e);
      _setHpa(
        _HpaUnknown(
          'Tidak bisa memeriksa HPA di namespace $ns: ${_sentence(f.message)} '
          'Bila ada HPA yang mengatur workload ini, ia akan mengubah jumlah '
          'replikanya lagi.',
        ),
      );
    }
  }

  void _setHpa(_Hpa h) {
    if (_disposed) return;
    setState(() => _hpa = h);
  }

  /// [text] berakhir dengan tanda baca kalimat.
  static String _sentence(String text) {
    final t = text.trim();
    return t.endsWith('.') || t.endsWith('!') || t.endsWith('?') ? t : '$t.';
  }

  String? _hpaNote(int replicas) => switch (_hpa) {
    _HpaNames(:final names) when names.isNotEmpty => hpaWarning(
      names,
      replicas: replicas,
    ),
    _HpaUnknown(:final reason) => reason,
    _ => null,
  };

  void _step(int by) {
    final now = int.tryParse(_text.text.trim()) ?? _current();
    final next = math.max(0, now + by);
    _text.value = TextEditingValue(
      text: '$next',
      selection: TextSelection.collapsed(offset: '$next'.length),
    );
  }

  Future<void> _submit() async {
    if (_running || widget.runner.busy) return;
    final check = checkReplicas(_text.text, _current());
    if (check is! ReplicasOk) return;
    if (_hpa is _HpaLoading) return;
    // Konflik dijelaskan pita dialog ini sesudah dibaca ulang.
    final spec = scaleSpec(
      widget.type,
      _obj,
      check.value,
      hpaNote: _hpaNote(check.value),
    ).shownBy((r) => r is ActionFailed && staleObject(r.failure));
    setState(() {
      _running = true;
      _problem = null;
    });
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
        await _reload(
          '${widget.type.kind} $_name berubah di server sejak dialog dibuka, '
          'jadi belum di-scale.',
        );
      case ActionUncertain(:final current?):
        _use(
          current,
          'Hasil scale tidak bisa dipastikan. Jumlah di atas dibaca ulang '
          'dari server; periksa sebelum mencoba lagi.',
          uncertain: true,
        );
      case ActionUncertain(gone: true):
        setState(() => _problem = 'Objeknya sudah tidak ada di server.');
      default:
        break;
    }
  }

  /// Baca versi terbaru dan jadikan dasar; masukan pengguna tidak diubah.
  Future<void> _reload(String note) async {
    final client = widget.session.client;
    if (client == null) {
      setState(() => _problem = '$note Versi terbarunya belum bisa dibaca: '
          'cluster tidak tersambung.');
      return;
    }
    try {
      final latest = await client.getJson(
        widget.type.path(namespace: _namespace, name: _name),
      );
      if (!mounted) return;
      final replaced = _uid(latest) != _uid(_obj);
      _use(
        latest,
        replaced
            ? '${widget.type.kind} $_name sudah diganti objek baru bernama '
                  'sama sejak dialog dibuka, jadi belum di-scale. Jumlah di '
                  'atas milik objek baru itu; periksa, lalu scale lagi.'
            : '$note Periksa jumlahnya, lalu scale lagi.',
      );
    } catch (e) {
      if (!mounted) return;
      final f = e is KubeFailure ? e : describeKubeError(e);
      setState(
        () => _problem = f.kind == KubeFailureKind.notFound
            ? 'Objeknya sudah dihapus dari server.'
            : '$note Versi terbarunya tidak bisa dibaca: ${f.message}',
      );
    }
  }

  static Object? _uid(Map<String, dynamic> o) =>
      (o['metadata'] as Map?)?['uid'];

  void _use(
    Map<String, dynamic> latest,
    String note, {
    bool uncertain = false,
  }) => setState(() {
    _obj = latest;
    _conflict = uncertain ? null : note;
    _uncertain = uncertain ? note : null;
    _problem = null;
  });

  @override
  Widget build(BuildContext context) {
    final busy = _running || widget.runner.busy;
    final current = _current();
    final check = checkReplicas(_text.text, current);
    final zero = check is ReplicasOk && check.value == 0;
    final ready = _obj['status'] is Map
        ? (_obj['status'] as Map)['readyReplicas']
        : null;
    final what = [?_namespace, widget.session.context.name].join(' · ');
    return Dialog(
      key: const Key('kube.scale.dialog'),
      insetPadding: const EdgeInsets.all(24),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DialogHeader(
              icon: Icons.unfold_more_rounded,
              title: 'Scale ${widget.type.kind} $_name',
              subtitle: what,
            ),
            if (_conflict case final note?)
              WorkloadBand(
                key: const Key('kube.scale.conflict'),
                color: AppTheme.warning,
                icon: Icons.sync_problem_rounded,
                title: 'Objek berubah di server',
                text: note,
              ),
            if (_uncertain case final note?)
              WorkloadBand(
                key: const Key('kube.scale.uncertain'),
                color: AppTheme.warning,
                icon: Icons.help_outline_rounded,
                title: 'Hasilnya tidak pasti',
                text: note,
              ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      'Jumlah replika sekarang $current'
                      '${ready is int ? ' · siap $ready' : ''}',
                      style: TextStyle(
                        color: AppTheme.textMuted,
                        fontSize: 12.5,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        _stepButton(
                          const Key('kube.scale.minus'),
                          Icons.remove_rounded,
                          'Kurangi satu',
                          busy ? null : () => _step(-1),
                        ),
                        const SizedBox(width: 8),
                        SizedBox(
                          width: 110,
                          child: TextField(
                            key: const Key('kube.scale.input'),
                            controller: _text,
                            focusNode: _focus,
                            autofocus: true,
                            enabled: !busy,
                            textAlign: TextAlign.center,
                            keyboardType: TextInputType.number,
                            autocorrect: false,
                            enableSuggestions: false,
                            onSubmitted: (_) => unawaited(_submit()),
                            style: TextStyle(
                              color: AppTheme.textPrimary,
                              fontFamily: 'Menlo',
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                            decoration: const InputDecoration(isDense: true),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _stepButton(
                          const Key('kube.scale.plus'),
                          Icons.add_rounded,
                          'Tambah satu',
                          busy ? null : () => _step(1),
                        ),
                        const SizedBox(width: 10),
                        Text(
                          'replika',
                          style: TextStyle(
                            color: AppTheme.textMuted,
                            fontSize: 12.5,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    switch (check) {
                      ReplicasInvalid(:final message) => Text(
                        message,
                        key: const Key('kube.scale.problem'),
                        style: TextStyle(color: AppTheme.danger, fontSize: 12),
                      ),
                      ReplicasSame() => Text(
                        'Sama dengan jumlah sekarang. Ubah angkanya untuk '
                        'men-scale.',
                        style: TextStyle(
                          color: AppTheme.textFaint,
                          fontSize: 12,
                        ),
                      ),
                      ReplicasOk(:final value) => Text(
                        value > current
                            ? 'Menambah ${value - current} pod.'
                            : 'Mengurangi ${current - value} pod.',
                        style: TextStyle(
                          color: AppTheme.textFaint,
                          fontSize: 12,
                        ),
                      ),
                    },
                    if (zero) ...[
                      const SizedBox(height: 12),
                      WorkloadNote(
                        key: const Key('kube.scale.zero'),
                        color: AppTheme.danger,
                        icon: Icons.warning_amber_rounded,
                        text:
                            'Scale ke 0 menghentikan semua pod, dan layanan '
                            'yang memakainya berhenti melayani. Ini aksi '
                            'destruktif: konfirmasinya lebih tegas.',
                      ),
                    ],
                    ..._hpaNotes(),
                    if (_problem case final p?) ...[
                      const SizedBox(height: 12),
                      WorkloadNote(
                        key: const Key('kube.scale.failure'),
                        color: AppTheme.danger,
                        icon: Icons.error_outline_rounded,
                        text: p,
                      ),
                    ],
                  ],
                ),
              ),
            ),
            DialogFooter(
              status: busy ? 'Menjalankan: ikuti dialognya…' : null,
              cancelKey: const Key('kube.scale.cancel'),
              onCancel: busy ? null : () => Navigator.of(context).pop(false),
              submitKey: const Key('kube.scale.submit'),
              submitLabel: _conflict == null ? 'Scale…' : 'Scale lagi…',
              danger: zero,
              // HPA yang belum selesai diperiksa: peringatannya belum ada.
              onSubmit: busy || check is! ReplicasOk || _hpa is _HpaLoading
                  ? null
                  : () => unawaited(_submit()),
              runner: widget.runner,
              probe: () => scaleSpec(
                widget.type,
                _obj,
                check is ReplicasOk ? check.value : current,
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _hpaNotes() => switch (_hpa) {
    _HpaLoading() => [
      const SizedBox(height: 12),
      Row(
        children: [
          SizedBox.square(
            dimension: 11,
            child: CircularProgressIndicator(
              strokeWidth: 1.5,
              color: AppTheme.textFaint,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            'Memeriksa HPA…',
            style: TextStyle(color: AppTheme.textFaint, fontSize: 12),
          ),
        ],
      ),
    ],
    _HpaNames(:final names) when names.isNotEmpty => [
      const SizedBox(height: 12),
      WorkloadNote(
        key: const Key('kube.scale.hpa'),
        color: AppTheme.warning,
        icon: Icons.autorenew_rounded,
        text: hpaWarning(
          names,
          replicas: switch (checkReplicas(_text.text, _current())) {
            ReplicasOk(:final value) => value,
            _ => null,
          },
        ),
      ),
    ],
    _HpaUnknown(:final reason) => [
      const SizedBox(height: 12),
      WorkloadNote(
        key: const Key('kube.scale.hpaUnknown'),
        color: AppTheme.textMuted,
        icon: Icons.help_outline_rounded,
        text: reason,
      ),
    ],
    _ => const [],
  };

  Widget _stepButton(
    Key key,
    IconData icon,
    String tip,
    VoidCallback? onTap,
  ) => Tooltip(
    message: tip,
    child: IconButton(
      key: key,
      onPressed: onTap,
      icon: Icon(icon, size: 16),
      visualDensity: VisualDensity.compact,
      style: withFocusRing(
        IconButton.styleFrom(
          foregroundColor: AppTheme.textPrimary,
          side: BorderSide(color: AppTheme.border),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppTheme.rSm),
          ),
        ),
      ),
    ),
  );
}

/// Kepala dialog aksi workload: ikon, judul, dan objeknya.
class DialogHeader extends StatelessWidget {
  const DialogHeader({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  final IconData icon;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.fromLTRB(20, 14, 16, 12),
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: AppTheme.border)),
    ),
    child: Row(
      children: [
        Icon(icon, size: 20, color: AppTheme.accent),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: AppTheme.textPrimary,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

/// Kaki dialog aksi workload: status, Batal, dan tombol aksinya.
class DialogFooter extends StatelessWidget {
  const DialogFooter({
    super.key,
    this.status,
    required this.cancelKey,
    required this.onCancel,
    required this.submitKey,
    required this.submitLabel,
    required this.onSubmit,
    this.danger = false,
    this.runner,
    this.probe,
  });

  final String? status;
  final Key cancelKey;
  final VoidCallback? onCancel;
  final Key submitKey;
  final String submitLabel;
  final VoidCallback? onSubmit;

  /// Aksi destruktif: tombol merah.
  final bool danger;

  /// Bila keduanya ada: tombol aksi nonaktif dengan alasannya selama
  /// [ActionRunner.blockedReason] untuk [probe] tidak null (tingkat
  /// perlindungan dinaikkan, mode hanya-baca global, sambungan putus) selagi
  /// dialog terbuka.
  final ActionRunner? runner;
  final KubeActionSpec Function()? probe;

  @override
  Widget build(BuildContext context) {
    final r = runner, p = probe;
    if (r == null || p == null) return _bar(null);
    return ListenableBuilder(
      listenable: r.decisionChanges,
      builder: (_, _) => _bar(status == null ? r.blockedReason(p()) : null),
    );
  }

  Widget _bar(String? blocked) => Container(
    padding: const EdgeInsets.fromLTRB(20, 10, 16, 12),
    decoration: BoxDecoration(
      border: Border(top: BorderSide(color: AppTheme.border)),
    ),
    child: Row(
      children: [
        Expanded(
          child: Text(
            status ??
                (blocked == null
                    ? 'Esc untuk menutup'
                    : 'Tidak bisa dijalankan: $blocked'),
            key: switch (submitKey) {
              ValueKey<String>(:final value) => Key('$value.status'),
              _ => null,
            },
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: blocked == null ? AppTheme.textFaint : AppTheme.warning,
              fontSize: 11.5,
            ),
          ),
        ),
        TextButton(
          key: cancelKey,
          onPressed: onCancel,
          style: withFocusRing(const ButtonStyle()),
          child: Text('Batal', style: TextStyle(color: AppTheme.textMuted)),
        ),
        const SizedBox(width: 8),
        FilledButton(
          key: submitKey,
          onPressed: blocked == null ? onSubmit : null,
          style: withFocusRing(
            danger
                ? FilledButton.styleFrom(
                    backgroundColor: AppTheme.danger,
                    foregroundColor: AppTheme.onAccent,
                  )
                : const ButtonStyle(),
          ),
          child: Text(submitLabel),
        ),
      ],
    ),
  );
}

/// Pita keterangan selebar dialog, di bawah kepalanya.
class WorkloadBand extends StatelessWidget {
  const WorkloadBand({
    super.key,
    required this.color,
    required this.icon,
    required this.text,
    this.title,
  });

  final Color color;
  final IconData icon;
  final String text;
  final String? title;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.10),
      border: Border(bottom: BorderSide(color: color.withValues(alpha: 0.3))),
    ),
    child: _noteRow(color, icon, text, title),
  );
}

/// Catatan berbingkai di dalam isi dialog.
class WorkloadNote extends StatelessWidget {
  const WorkloadNote({
    super.key,
    required this.color,
    required this.icon,
    required this.text,
  });

  final Color color;
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.08),
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      border: Border.all(color: color.withValues(alpha: 0.35)),
    ),
    child: _noteRow(color, icon, text, null),
  );
}

Widget _noteRow(Color color, IconData icon, String text, String? title) => Row(
  crossAxisAlignment: CrossAxisAlignment.start,
  children: [
    Padding(
      padding: const EdgeInsets.only(top: 1),
      child: Icon(icon, size: 15, color: color),
    ),
    const SizedBox(width: 8),
    Expanded(
      child: Text.rich(
        TextSpan(
          children: [
            if (title != null)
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
  ],
);
