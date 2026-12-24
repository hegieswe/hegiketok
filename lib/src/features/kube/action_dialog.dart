// Dialog aksi pengubah (spec 7.2): konfirmasi sesuai tingkat, hasil dry-run
// sebelum perubahan nyata, dan laporan hasilnya.
//
// - Hati-hati, aksi pengubah: satu klik.
// - Hati-hati, aksi destruktif (konfirmasi tegas): tombol merah yang menyebut
//   aksinya, ringkasan akibat selalu tampil.
// - Produksi: nama objek diketik persis; tombol aktif hanya bila sama.
//   Tempel boleh, tidak pernah diisi otomatis.
//
// Enter tidak pernah mengonfirmasi (fokus awal di "Batal" atau di kolom
// nama), Esc selalu membatalkan.
import 'package:material_ui/material_ui.dart';

import '../../kube/action_runner.dart';
import '../../kube/kube_client.dart';
import '../../kube/kube_errors.dart';
import '../../kube/kube_yaml.dart';
import '../../kube/protection.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import 'access_dialog.dart';
import 'resource_summary.dart' show kubeToast;
import 'yaml_editor.dart' show DiffView;

/// [ActionUi] untuk app: [confirmAction] dan [showActionResult].
class DialogActionUi implements ActionUi {
  const DialogActionUi();

  @override
  Future<Confirmation?> confirm(
    BuildContext c,
    AccessDecision d,
    KubeActionSpec spec, {
    required String cluster,
    required bool production,
    MutationResult? dryRun,
  }) => confirmAction(
    c,
    d,
    spec,
    cluster: cluster,
    production: production,
    dryRun: dryRun,
  );

  @override
  Future<void> show(
    BuildContext c,
    KubeActionSpec spec,
    ActionResult result, {
    required String cluster,
    required bool production,
  }) => showActionResult(
    c,
    spec,
    result,
    cluster: cluster,
    production: production,
  );
}

/// Tanyakan [d] untuk [spec] di [cluster].
///
/// Tanpa [dryRun] (langkah 1): konfirmasi sesuai tingkat, sebagai `confirm`
/// untuk `KubeAccess.request`. [Allowed] → [Clicked] tanpa dialog; [Denied]
/// → null. [NeedsTypedName] → [TypedName] berisi teks yang diketik.
///
/// Dengan [dryRun] (langkah 2): hasil dry-run dan peringatan server tampil,
/// dan [Clicked] berarti terapkan. Nama tidak diketik ulang: izinnya sudah
/// mencatatnya, dan gerbangnya memeriksa ulang sebelum dikirim.
///
/// Batal, Esc, atau [c] yang sudah dilepas → null.
Future<Confirmation?> confirmAction(
  BuildContext c,
  AccessDecision d,
  KubeActionSpec spec, {
  required String cluster,
  required bool production,
  MutationResult? dryRun,
}) async {
  if (!c.mounted) return null;
  if (d is Denied) return null;
  if (dryRun == null && d is Allowed) return const Clicked();
  return showDialog<Confirmation>(
    context: c,
    builder: (_) => _ActionDialog(
      decision: d,
      spec: spec,
      cluster: cluster,
      production: production,
      dryRun: dryRun,
    ),
  );
}

/// Baris fakta objek [spec]: namespace, jenis, nama.
List<(String, String)> _objectRows(KubeActionSpec spec) => [
  ('Namespace', spec.namespace ?? '— (tingkat cluster)'),
  ('Jenis', spec.type.kind),
  ('Nama', spec.name),
];

/// Tombol merah: aksi destruktif, atau cluster Produksi.
bool _danger(KubeActionSpec spec, bool production) =>
    production || spec.action == KubeAction.destructive;

TextStyle _muted([double size = 12.5]) =>
    TextStyle(color: AppTheme.textMuted, fontSize: size, height: 1.35);

TextStyle _body([double size = 13]) =>
    TextStyle(color: AppTheme.textPrimary, fontSize: size, height: 1.35);

class _ActionDialog extends StatefulWidget {
  const _ActionDialog({
    required this.decision,
    required this.spec,
    required this.cluster,
    required this.production,
    required this.dryRun,
  });

  final AccessDecision decision;
  final KubeActionSpec spec;
  final String cluster;
  final bool production;
  final MutationResult? dryRun;

  @override
  State<_ActionDialog> createState() => _ActionDialogState();
}

class _ActionDialogState extends State<_ActionDialog> {
  /// Kolom nama, hanya di langkah 1 Produksi. Selalu mulai kosong.
  final _typed = TextEditingController();

  String? get _expected => switch (widget.decision) {
    NeedsTypedName(:final expected) when widget.dryRun == null => expected,
    _ => null,
  };

  bool get _ready => _expected == null || _typed.text == _expected;

  @override
  void initState() {
    super.initState();
    _typed.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _typed.dispose();
    super.dispose();
  }

  void _answer(Confirmation? a) {
    // Klik kedua selagi dialog memudar tidak boleh menutup layar di bawahnya.
    if (ModalRoute.of(context)?.isCurrent ?? false) Navigator.pop(context, a);
  }

  @override
  Widget build(BuildContext context) {
    final spec = widget.spec;
    final dryRun = widget.dryRun;
    final expected = _expected;
    final danger = _danger(spec, widget.production);
    final strict = switch (widget.decision) {
      NeedsClick(:final strict) => strict,
      _ => false,
    };
    final tone = danger ? AppTheme.danger : AppTheme.accent;
    return AlertDialog(
      key: const Key('kube.action.dialog'),
      scrollable: true,
      titlePadding: const EdgeInsets.fromLTRB(24, 20, 24, 0),
      contentPadding: const EdgeInsets.fromLTRB(24, 12, 24, 14),
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            dryRun == null
                ? 'LANGKAH 1 DARI 2 · DRY-RUN DULU'
                : 'LANGKAH 2 DARI 2 · PERUBAHAN NYATA',
            style: TextStyle(
              color: AppTheme.textFaint,
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.6,
            ),
          ),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Icon(
                  danger
                      ? Icons.warning_amber_rounded
                      : Icons.edit_note_rounded,
                  size: 20,
                  color: tone,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  '${spec.title}?',
                  style: TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
      content: SizedBox(
        width: spec.diff == null ? 460 : 640,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AccessFacts(
              cluster: widget.cluster,
              production: widget.production,
              color: tone,
              rows: _objectRows(spec),
            ),
            if (dryRun != null) ...[
              const SizedBox(height: 10),
              _DryRunOk(dryRun, redact: spec.redact),
            ],
            const SizedBox(height: 12),
            Text(spec.summary, style: _body()),
            for (final d in spec.details)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('•  ', style: _muted()),
                    Expanded(child: Text(d, style: _muted())),
                  ],
                ),
              ),
            if (spec.diff case final diff?) ...[
              const SizedBox(height: 10),
              DiffView(
                key: const Key('kube.action.diff'),
                lines: diff,
                maxHeight: 240,
              ),
            ],
            if (strict && dryRun == null) ...[
              const SizedBox(height: 10),
              Text(
                (widget.decision as NeedsClick).message,
                style: TextStyle(
                  color: AppTheme.danger,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  height: 1.35,
                ),
              ),
            ],
            const SizedBox(height: 10),
            Text(
              dryRun == null
                  ? 'Perubahan ini dicoba dulu sebagai dry-run di server. '
                        'Belum ada yang berubah sampai Anda menyetujui '
                        'hasilnya.'
                  : 'Menekan tombol di bawah menerapkannya ke cluster.',
              style: _muted(12),
            ),
            if (expected != null) ...[
              const SizedBox(height: 14),
              Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: 'Ketik nama ${spec.typedKind} untuk melanjutkan: ',
                    ),
                    TextSpan(
                      text: expected,
                      style: TextStyle(
                        color: AppTheme.textPrimary,
                        fontFamily: 'Menlo',
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                style: _muted(),
              ),
              const SizedBox(height: 6),
              TextField(
                key: const Key('kube.action.typedName'),
                controller: _typed,
                autofocus: true,
                autocorrect: false,
                enableSuggestions: false,
                // Enter tidak mengonfirmasi; tombolnya harus ditekan.
                onSubmitted: (_) {},
                style: TextStyle(
                  color: AppTheme.textPrimary,
                  fontFamily: 'Menlo',
                  fontSize: 13,
                ),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: expected,
                  hintStyle: TextStyle(
                    color: AppTheme.textFaint,
                    fontFamily: 'Menlo',
                    fontSize: 13,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const Key('kube.action.cancel'),
          // Enter tak sengaja = batal. Di Produksi fokus awalnya di kolom
          // nama, yang juga tidak mengonfirmasi.
          autofocus: expected == null,
          onPressed: () => _answer(null),
          style: withFocusRing(const ButtonStyle()),
          child: Text('Batal', style: TextStyle(color: AppTheme.textMuted)),
        ),
        FilledButton(
          key: const Key('kube.action.confirm'),
          onPressed: _ready
              ? () => _answer(
                  expected == null ? const Clicked() : TypedName(_typed.text),
                )
              : null,
          style: withFocusRing(
            FilledButton.styleFrom(
              backgroundColor: tone,
              foregroundColor: AppTheme.onAccent,
            ),
          ),
          child: Text(spec.title),
        ),
      ],
    );
  }
}

/// Hasil dry-run yang berhasil, berikut peringatan server.
class _DryRunOk extends StatelessWidget {
  const _DryRunOk(this.result, {this.redact});
  final MutationResult result;
  final String Function(String)? redact;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _Note(
        key: const Key('kube.action.dryRunOk'),
        color: AppTheme.success,
        icon: Icons.check_circle_outline_rounded,
        text:
            'Server menerima dry-run: perubahan ini lolos validasi dan '
            'webhook. Belum ada yang berubah.',
      ),
      if (result.warnings.isNotEmpty) ...[
        const SizedBox(height: 8),
        _Warnings([for (final w in result.warnings) redact?.call(w) ?? w]),
      ],
    ],
  );
}

class _Note extends StatelessWidget {
  const _Note({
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
      color: color.withValues(alpha: 0.10),
      borderRadius: BorderRadius.circular(AppTheme.rSm),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(icon, size: 15, color: color),
        ),
        const SizedBox(width: 8),
        Expanded(child: Text(text, style: _body(12.5))),
      ],
    ),
  );
}

/// Peringatan server (header `Warning`), utuh.
class _Warnings extends StatelessWidget {
  const _Warnings(this.warnings);
  final List<String> warnings;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    decoration: BoxDecoration(
      color: AppTheme.warning.withValues(alpha: 0.10),
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      border: Border.all(color: AppTheme.warning.withValues(alpha: 0.4)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(Icons.info_outline_rounded, size: 15, color: AppTheme.warning),
            const SizedBox(width: 8),
            Text(
              'Peringatan dari server',
              style: TextStyle(
                color: AppTheme.textPrimary,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        for (final w in warnings)
          Padding(
            padding: const EdgeInsets.only(top: 4, left: 23),
            child: SelectableText(w, style: _body(12.5)),
          ),
      ],
    ),
  );
}

/// Tampilkan [result] aksi [spec]: berhasil tanpa peringatan → pemberitahuan
/// singkat; yang lain (juga berhasil dengan peringatan server, yang tidak
/// ikut dicatat dan harus bisa dibaca) → dialog dengan pesan utuh.
/// [ActionCancelled] tidak ditampilkan.
Future<void> showActionResult(
  BuildContext c,
  KubeActionSpec spec,
  ActionResult result, {
  required String cluster,
  required bool production,
}) async {
  if (!c.mounted) return;
  switch (result) {
    case ActionCancelled():
      return;
    case ActionDone(:final result, logProblem: null)
        when result.warnings.isEmpty:
      kubeToast(c, '${spec.title}: selesai.');
      return;
    case _:
      await showDialog<void>(
        context: c,
        builder: (_) => _ResultDialog(
          spec: spec,
          result: result,
          cluster: cluster,
          production: production,
        ),
      );
  }
}

class _ResultDialog extends StatelessWidget {
  const _ResultDialog({
    required this.spec,
    required this.result,
    required this.cluster,
    required this.production,
  });

  final KubeActionSpec spec;
  final ActionResult result;
  final String cluster;
  final bool production;

  @override
  Widget build(BuildContext context) {
    final (title, color, icon) = switch (result) {
      ActionDone(logProblem: null) => (
        'Selesai dengan peringatan',
        AppTheme.warning,
        Icons.report_outlined,
      ),
      ActionDone() => (
        'Selesai, tetapi tidak tercatat',
        AppTheme.warning,
        Icons.report_outlined,
      ),
      ActionDenied() => (
        'Tidak dijalankan',
        AppTheme.textMuted,
        Icons.block_rounded,
      ),
      ActionFailed(dryRun: true) => (
        'Dry-run ditolak',
        AppTheme.danger,
        Icons.error_outline_rounded,
      ),
      ActionFailed() => (
        'Ditolak server',
        AppTheme.danger,
        Icons.error_outline_rounded,
      ),
      ActionUncertain() => (
        'Hasilnya tidak bisa dipastikan',
        AppTheme.warning,
        Icons.help_outline_rounded,
      ),
      ActionCancelled() => ('Dibatalkan', AppTheme.textMuted, Icons.close),
    };
    return AlertDialog(
      key: const Key('kube.action.result'),
      scrollable: true,
      title: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 20, color: color),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '$title: ${spec.title}',
              style: TextStyle(
                color: AppTheme.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 460,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AccessFacts(
              cluster: cluster,
              production: production,
              color: AppTheme.borderStrong,
              rows: _objectRows(spec),
            ),
            const SizedBox(height: 12),
            ..._content(),
            if (result.logProblem case final problem?) ...[
              const SizedBox(height: 12),
              _Note(
                color: AppTheme.warning,
                icon: Icons.report_outlined,
                text: problem,
              ),
            ],
          ],
        ),
      ),
      actions: [
        FilledButton(
          key: const Key('kube.action.resultClose'),
          autofocus: true,
          onPressed: () => Navigator.pop(context),
          style: withFocusRing(const ButtonStyle()),
          child: const Text('Tutup'),
        ),
      ],
    );
  }

  List<Widget> _content() => switch (result) {
    ActionDone(:final result) => [
      Text(
        'Perubahannya sudah diterapkan di cluster.',
        style: _bodyStyle(),
      ),
      if (result.warnings.isNotEmpty) ...[
        const SizedBox(height: 10),
        _Warnings([for (final w in result.warnings) _r(w)]),
      ],
    ],
    ActionDenied(:final reason) => [
      SelectableText(reason, style: _bodyStyle()),
    ],
    ActionFailed(:final failure) => [
      ..._failure(failure),
      const SizedBox(height: 10),
      Text(
        'Tidak ada yang diubah di cluster.',
        style: _muted(12),
      ),
    ],
    ActionUncertain(
      :final failure,
      :final current,
      :final gone,
      :final rereadFailure,
    ) =>
      [
        SelectableText(_r(failure.full), style: _bodyStyle()),
        const SizedBox(height: 12),
        if (gone && spec.verb == 'create')
          Text(
            'Dibaca ulang: ${spec.type.kind} ${spec.name} tidak ditemukan. '
            'Kemungkinan belum dibuat; periksa daftar ${spec.type.kind} '
            'sebelum menjalankan lagi.',
            style: _bodyStyle(),
          )
        else if (gone)
          Text(
            'Dibaca ulang: objeknya sudah tidak ada di server.',
            style: _bodyStyle(),
          )
        else if (current != null) ...[
          Text('Keadaan objeknya sekarang (dibaca ulang):', style: _muted()),
          const SizedBox(height: 6),
          _Yaml(
            toYaml(
              displayObject(
                current,
                apiVersion: spec.type.apiVersion,
                kind: spec.type.kind,
              ),
            ),
          ),
        ] else if (rereadFailure != null)
          Text(
            'Objeknya tidak bisa dibaca ulang: ${_r(rereadFailure.message)}',
            style: _bodyStyle(),
          ),
        if (failure.warnings.isNotEmpty) ...[
          const SizedBox(height: 10),
          _Warnings([for (final w in failure.warnings) _r(w)]),
        ],
      ],
    ActionCancelled() => const [],
  };

  static TextStyle _bodyStyle() => _body();

  /// Teks dari server, disamarkan bila aksinya membawa nilai Secret.
  String _r(String text) => spec.redact?.call(text) ?? text;

  List<Widget> _failure(KubeFailure f) => [
    SelectableText(_r(f.message), style: _bodyStyle()),
    if (f.causes.isNotEmpty) ...[
      const SizedBox(height: 8),
      for (final c in f.causes)
        Padding(
          padding: const EdgeInsets.only(top: 3),
          child: SelectableText(
            '•  ${_r('$c')}',
            style: TextStyle(
              color: AppTheme.textPrimary,
              fontSize: 12,
              fontFamily: 'Menlo',
              height: 1.4,
            ),
          ),
        ),
    ],
    if (f.hint case final hint?) ...[
      const SizedBox(height: 8),
      Text(_r(hint), style: _muted()),
    ],
    if (f.warnings.isNotEmpty) ...[
      const SizedBox(height: 10),
      _Warnings([for (final w in f.warnings) _r(w)]),
    ],
  ];
}

/// YAML objek, dipotong agar dialog tetap ringkas.
class _Yaml extends StatelessWidget {
  const _Yaml(this.text);
  final String text;

  static const _maxLines = 60;

  @override
  Widget build(BuildContext context) {
    final lines = text.split('\n');
    final shown = lines.length > _maxLines
        ? '${lines.take(_maxLines).join('\n')}\n…'
        : text;
    return Container(
      constraints: const BoxConstraints(maxHeight: 220),
      decoration: BoxDecoration(
        color: AppTheme.surfaceInput,
        borderRadius: BorderRadius.circular(AppTheme.rSm),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(10),
        child: SelectableText(
          shown,
          style: TextStyle(
            color: AppTheme.textPrimary,
            fontSize: 11.5,
            fontFamily: 'Menlo',
            height: 1.4,
          ),
        ),
      ),
    );
  }
}
