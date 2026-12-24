// Edit YAML satu objek (spec 7.2): editor monospace bernomor baris, diff
// terhadap objek yang dimuat, lalu simpan lewat ActionRunner (izin sesuai
// tingkat → dry-run → diff dilihat → perubahan nyata).
//
// - Isi awal dari objek MENTAH (bukan tampilan): tanpa managedFields,
//   anotasi last-applied, dan status; nilai Secret tampil sebagai penanda.
// - Server menolak karena objeknya berubah (409): teks pengguna tetap, versi
//   terbaru dibaca, diff dihitung ulang terhadapnya, dan simpan harus diulang
//   (dry-run baru).
// - Esc dengan perubahan yang belum disimpan bertanya dulu.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/action_runner.dart';
import '../../kube/cluster_session.dart';
import '../../kube/kube_client.dart';
import '../../kube/kube_errors.dart';
import '../../kube/kube_yaml.dart';
import '../../kube/line_diff.dart';
import '../../kube/yaml_edit.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import 'kube_action_button.dart';
import 'resource_summary.dart' show kubeToast;

const _mono = 'Menlo';
const _fontSize = 12.0;
const _lineHeight = 1.5;

const _strut = StrutStyle(
  fontFamily: _mono,
  fontSize: _fontSize,
  height: _lineHeight,
  forceStrutHeight: true,
);

TextStyle _code(Color color) => TextStyle(
  color: color,
  fontFamily: _mono,
  fontSize: _fontSize,
  height: _lineHeight,
);

/// Tombol "Edit" di tab YAML: nonaktif dengan alasan (Hanya-baca, mode
/// hanya-baca global, RBAC `patch`, objek terlalu besar atau sudah
/// dihapus).
class YamlEditButton extends StatelessWidget {
  const YamlEditButton({
    super.key,
    required this.runner,
    required this.session,
    required this.type,
    required this.object,
    this.deleted = false,
  });

  final ActionRunner runner;
  final ClusterSession session;
  final KubeResourceType type;

  /// Objek mentah (bukan hasil `displayObject`).
  final Map<String, dynamic> object;
  final bool deleted;

  /// Alasan menolak per objek (diingat: membuat YAML-nya tidak murah, dan
  /// tombolnya dibangun ulang tiap kali panel berubah). false = boleh.
  static final _refusals = Expando<Object>();

  static String? _refusalOf(Map<String, dynamic> o, KubeResourceType type) {
    final hit = _refusals[o];
    if (hit != null) return hit is String ? hit : null;
    final r = EditBase.fromRaw(
      o,
      apiVersion: type.apiVersion,
      kind: type.kind,
    ).refusal;
    _refusals[o] = r ?? false;
    return r;
  }

  static const _label = 'Edit';
  static const _tooltip = 'Edit YAML objek ini (e)';

  @override
  Widget build(BuildContext context) {
    final m = object['metadata'];
    final name = m is Map ? '${m['name'] ?? ''}' : '';
    final ns = m is Map ? m['namespace'] as String? : null;
    final refusal = deleted
        ? 'Objek ini sudah dihapus dari cluster, jadi tidak bisa diedit.'
        : _refusalOf(object, type);
    if (refusal != null) {
      return KubeActionButton(
        key: const Key('kube.yaml.edit'),
        icon: Icons.edit_outlined,
        label: _label,
        tooltip: _tooltip,
        deniedReason: refusal,
        onTap: () {},
      );
    }
    return KubeRunnerButton(
      key: const Key('kube.yaml.edit'),
      runner: runner,
      spec: editProbeSpec(type, namespace: ns, name: name),
      icon: Icons.edit_outlined,
      label: _label,
      tooltip: _tooltip,
      onPressed: () => openYamlEditor(
        context,
        runner: runner,
        session: session,
        type: type,
        object: object,
      ),
    );
  }
}

/// Buka editor bila boleh; bila tidak, alasannya tampil singkat. Untuk
/// pintasan `e` di tabel (tombol "Edit" sudah menampilkan alasannya).
Future<void> openYamlEditorChecked(
  BuildContext context, {
  required ActionRunner runner,
  required ClusterSession session,
  required KubeResourceType type,
  required Map<String, dynamic> object,
}) async {
  // Klik kedua selagi alur yang sama (atau lain) bersiap: tombolnya sudah
  // sibuk, jadi diabaikan tanpa pesan.
  final ready = runner.beginPrepare();
  if (ready == null) return;
  try {
    await _openYamlEditorChecked(
      ready,
      context,
      runner: runner,
      session: session,
      type: type,
      object: object,
    );
  } finally {
    ready();
  }
}

/// Isi [openYamlEditorChecked]. [ready] dipanggil begitu bacaan awalnya selesai, sebelum
/// dialog pertama.
Future<void> _openYamlEditorChecked(
  VoidCallback ready,
  BuildContext context, {
  required ActionRunner runner,
  required ClusterSession session,
  required KubeResourceType type,
  required Map<String, dynamic> object,
}) async {
  final m = object['metadata'];
  final probe = editProbeSpec(
    type,
    namespace: m is Map ? m['namespace'] as String? : null,
    name: m is Map ? '${m['name'] ?? ''}' : '',
  );
  if (runner.busy) {
    kubeToast(
      context,
      'Aksi lain sedang berjalan di tab ini. Tunggu sampai '
      'selesai.',
    );
    return;
  }
  final reason =
      runner.blockedReason(probe) ?? await runner.deniedReason(probe);
  if (!context.mounted) return;
  if (reason != null) {
    kubeToast(
      context,
      'Tidak bisa mengedit: $reason',
      duration: const Duration(seconds: 4),
    );
    return;
  }
  ready();
  await openYamlEditor(
    context,
    runner: runner,
    session: session,
    type: type,
    object: object,
  );
}

/// Buka editor YAML untuk [object] (mentah). Selesai saat editor ditutup;
/// true = perubahan tersimpan.
Future<bool> openYamlEditor(
  BuildContext context, {
  required ActionRunner runner,
  required ClusterSession session,
  required KubeResourceType type,
  required Map<String, dynamic> object,
}) async {
  final base = EditBase.fromRaw(
    object,
    apiVersion: type.apiVersion,
    kind: type.kind,
  );
  if (base.refusal case final reason?) {
    kubeToast(context, reason, duration: const Duration(seconds: 5));
    return false;
  }
  final saved = await showDialog<bool>(
    context: context,
    // Esc dan klik di luar sama-sama lewat PopScope editor: perubahan yang
    // belum disimpan selalu ditanyakan dulu.
    barrierDismissible: true,
    builder: (_) =>
        YamlEditor(runner: runner, session: session, type: type, base: base),
  );
  return saved ?? false;
}

enum _View { editor, diff }

/// Editor YAML dalam dialog besar.
class YamlEditor extends StatefulWidget {
  const YamlEditor({
    super.key,
    required this.runner,
    required this.session,
    required this.type,
    required this.base,
  });

  final ActionRunner runner;
  final ClusterSession session;
  final KubeResourceType type;
  final EditBase base;

  @override
  State<YamlEditor> createState() => _YamlEditorState();
}

class _YamlEditorState extends State<YamlEditor> {
  late EditBase _base = widget.base;
  late final _text = TextEditingController(text: widget.base.text);
  final _focus = FocusNode(debugLabel: 'yaml-editor');
  _View _view = _View.editor;

  /// Masalah terakhir (YAML tidak sah, field terlarang, galat baca ulang).
  String? _problem;
  int? _problemLine;

  /// Keterangan bahwa dasar edit diganti versi server terbaru.
  String? _refreshedNote;

  /// Hasil simpan sebelumnya tidak pasti; dasar edit dibaca ulang.
  String? _uncertainNote;
  bool _saving = false;

  bool get _dirty => _text.text != widget.base.text && _text.text != _base.text;

  @override
  void initState() {
    super.initState();
    _text.addListener(_onText);
    widget.runner.addListener(_onRunner);
    widget.runner.decisionChanges.addListener(_onRunner);
  }

  @override
  void dispose() {
    widget.runner.removeListener(_onRunner);
    widget.runner.decisionChanges.removeListener(_onRunner);
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  late String _lastText = _text.text;

  /// Teks berubah: masalah lama tidak berlaku lagi. Pindah kursor saja
  /// tidak dihitung.
  void _onText() {
    if (_text.text == _lastText) return;
    _lastText = _text.text;
    setState(() {
      _problem = null;
      _problemLine = null;
    });
  }

  void _onRunner() {
    if (mounted) setState(() {});
  }

  String get _what {
    final ns = _base.namespace;
    return [
      '${widget.type.kind} ${_base.name}',
      ?ns,
      widget.session.context.name,
    ].join(' · ');
  }

  void _setProblem(String? message, [int? line]) => setState(() {
    _problem = message;
    _problemLine = line;
  });

  (EditBase, String, EditCheck)? _checked;

  /// [checkEdit] untuk teks dan dasar saat ini, diingat sampai salah
  /// satunya berubah.
  EditCheck _check() {
    final memo = _checked;
    if (memo != null && identical(memo.$1, _base) && memo.$2 == _text.text) {
      return memo.$3;
    }
    final c = checkEdit(_base, _text.text);
    _checked = (_base, _text.text, c);
    return c;
  }

  Future<void> _save() async {
    if (_saving || widget.runner.busy) return;
    final c = _check();
    switch (c) {
      case EditInvalid(:final message, :final line):
        _setProblem(message, line);
        return;
      case EditForbidden(:final message):
        _setProblem(message);
        return;
      case EditUnchanged():
        _setProblem('Tidak ada perubahan untuk disimpan.');
        return;
      case EditOk():
    }
    // Konflik dijelaskan pita editor sesudah dibandingkan ulang.
    final spec =
        editSpec(
          widget.type,
          _base,
          c,
          refreshed: _refreshedNote != null,
        ).shownBy(
          (r) =>
              r is ActionFailed && r.failure.kind == KubeFailureKind.conflict,
        );
    setState(() => _saving = true);
    final ActionResult r;
    try {
      r = await widget.runner.run(context, spec);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return;
    switch (r) {
      case ActionDone():
        Navigator.of(context).pop(true);
      case ActionFailed(:final failure)
          when failure.kind == KubeFailureKind.conflict:
        await _rebase(
          'Objek berubah di server sejak dimuat, jadi perubahan Anda belum '
          'disimpan. Teks Anda tetap; diff di bawah sekarang dibandingkan '
          'dengan versi terbaru di server. Periksa, lalu simpan lagi.',
        );
      case ActionUncertain(:final current?):
        _useBase(
          current,
          'Hasil penyimpanan tidak bisa dipastikan. Diff di bawah '
          'dibandingkan dengan keadaan objek yang dibaca ulang dari server; '
          'periksa sebelum menyimpan lagi.',
          uncertain: true,
        );
      case ActionUncertain(gone: true):
        _setProblem('Objeknya sudah tidak ada di server.');
      default:
        break;
    }
  }

  /// Baca versi terbaru, jadikan dasar diff; teks pengguna tidak diubah.
  Future<void> _rebase(String note) async {
    final client = widget.session.client;
    if (client == null) {
      _setProblem(
        '$note\nVersi terbarunya belum bisa dibaca: cluster tidak '
        'tersambung.',
      );
      return;
    }
    try {
      final latest = await client.getJson(
        widget.type.path(namespace: _base.namespace, name: _base.name),
      );
      if (!mounted) return;
      _useBase(latest, note);
    } catch (e) {
      if (!mounted) return;
      final f = e is KubeFailure ? e : describeKubeError(e);
      _setProblem(
        f.kind == KubeFailureKind.notFound
            ? 'Objeknya sudah dihapus dari server, jadi perubahan ini tidak '
                  'bisa disimpan.'
            : 'Objek berubah di server, tetapi versi terbarunya tidak bisa '
                  'dibaca: ${f.message}',
      );
    }
  }

  void _useBase(
    Map<String, dynamic> raw,
    String note, {
    bool uncertain = false,
  }) {
    setState(() {
      _base = EditBase.fromRaw(
        raw,
        apiVersion: widget.type.apiVersion,
        kind: widget.type.kind,
      );
      _refreshedNote = uncertain ? null : note;
      _uncertainNote = uncertain ? note : null;
      _problem = null;
      _problemLine = null;
      _view = _View.diff;
    });
  }

  Future<void> _close() async {
    if (_saving) return;
    if (!_dirty) {
      Navigator.of(context).pop(false);
      return;
    }
    final discard = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        key: const Key('kube.yaml.discard'),
        title: const Text('Buang perubahan?'),
        content: Text(
          'Perubahan YAML yang belum disimpan akan hilang. Belum ada yang '
          'dikirim ke cluster.',
          style: TextStyle(color: AppTheme.textMuted, fontSize: 13),
        ),
        actions: [
          TextButton(
            key: const Key('kube.yaml.keep'),
            autofocus: true,
            onPressed: () => Navigator.pop(c, false),
            style: withFocusRing(const ButtonStyle()),
            child: const Text('Lanjut mengedit'),
          ),
          FilledButton(
            key: const Key('kube.yaml.discardConfirm'),
            onPressed: () => Navigator.pop(c, true),
            style: withFocusRing(
              FilledButton.styleFrom(
                backgroundColor: AppTheme.danger,
                foregroundColor: AppTheme.onAccent,
              ),
            ),
            child: const Text('Buang'),
          ),
        ],
      ),
    );
    if (discard == true && mounted) Navigator.of(context).pop(false);
  }

  void _goToLine(int line) {
    final lines = _text.text.split('\n');
    var offset = 0;
    for (var i = 0; i < line - 1 && i < lines.length; i++) {
      offset += lines[i].length + 1;
    }
    setState(() => _view = _View.editor);
    _text.selection = TextSelection.collapsed(
      offset: math.min(offset, _text.text.length),
    );
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final busy = _saving || widget.runner.busy;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_close());
      },
      child: Dialog(
        key: const Key('kube.yaml.editor'),
        insetPadding: const EdgeInsets.all(24),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: math.min(1100, size.width - 48),
          height: size.height - 48,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _header(),
              if (_base.secret)
                _Band(
                  key: const Key('kube.yaml.secretNote'),
                  color: AppTheme.info,
                  icon: Icons.lock_outline_rounded,
                  text:
                      'Nilai Secret tampil sebagai $kMaskedValue. Penanda '
                      'yang tidak diubah tidak dikirim, jadi nilai lamanya '
                      'tetap. Ganti penanda untuk mengisi nilai baru '
                      '(data: base64, stringData: teks biasa); hapus barisnya '
                      'untuk menghapus kunci.',
                ),
              if (_refreshedNote case final note?)
                _Band(
                  key: const Key('kube.yaml.conflict'),
                  color: AppTheme.warning,
                  icon: Icons.sync_problem_rounded,
                  title: 'Objek berubah di server',
                  text: note,
                ),
              if (_uncertainNote case final note?)
                _Band(
                  key: const Key('kube.yaml.uncertain'),
                  color: AppTheme.warning,
                  icon: Icons.help_outline_rounded,
                  title: 'Hasilnya tidak pasti',
                  text: note,
                ),
              if (_problem case final p?)
                _Band(
                  key: const Key('kube.yaml.problem'),
                  color: AppTheme.danger,
                  icon: Icons.error_outline_rounded,
                  text: _problemLine == null ? p : 'Baris $_problemLine: $p',
                  action: _problemLine == null
                      ? null
                      : (
                          'Ke baris $_problemLine',
                          () => _goToLine(_problemLine!),
                        ),
                ),
              Expanded(
                child: switch (_view) {
                  _View.editor => _CodeEditor(
                    controller: _text,
                    focusNode: _focus,
                    readOnly: busy,
                  ),
                  _View.diff => _diffBody(),
                },
              ),
              _footer(busy),
            ],
          ),
        ),
      ),
    );
  }

  Widget _header() => Container(
    padding: const EdgeInsets.fromLTRB(20, 14, 16, 12),
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: AppTheme.border)),
    ),
    child: Row(
      children: [
        Icon(Icons.edit_note_rounded, size: 20, color: AppTheme.accent),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Edit YAML',
                style: TextStyle(
                  color: AppTheme.textPrimary,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                _what,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
              ),
            ],
          ),
        ),
        const SizedBox(width: 12),
        FilterTab(
          key: const Key('kube.yaml.view.editor'),
          label: 'Editor',
          active: _view == _View.editor,
          onTap: () => setState(() => _view = _View.editor),
        ),
        const SizedBox(width: 6),
        FilterTab(
          key: const Key('kube.yaml.view.diff'),
          label: 'Diff',
          active: _view == _View.diff,
          onTap: () => setState(() => _view = _View.diff),
        ),
      ],
    ),
  );

  (String, String, List<DiffLine>)? _diffMemo;

  /// Diff dasar → [display], diingat sampai salah satunya berubah (diff
  /// YAML besar mahal dihitung tiap gambar ulang).
  List<DiffLine> _diffOf(String display) {
    final memo = _diffMemo;
    if (memo != null && memo.$1 == _base.text && memo.$2 == display) {
      return memo.$3;
    }
    final d = diffLines(_base.text, display);
    _diffMemo = (_base.text, display, d);
    return d;
  }

  /// Alasan menyimpan tidak bisa sekarang (tingkat, mode hanya-baca global,
  /// sambungan), yang bisa berubah selagi editor terbuka.
  String? get _blocked => widget.runner.blockedReason(
    editProbeSpec(widget.type, namespace: _base.namespace, name: _base.name),
  );

  Widget _diffBody() {
    final c = _check();
    return switch (c) {
      EditOk() => Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
        child: DiffView(
          key: const Key('kube.yaml.diff'),
          lines: _diffOf(c.display),
        ),
      ),
      EditUnchanged() => const PanelMessage(
        icon: Icons.check_rounded,
        message: 'Belum ada perubahan.',
      ),
      EditInvalid(:final message, :final line) => PanelMessage(
        icon: Icons.error_outline_rounded,
        message:
            'Diff belum bisa dibuat: '
            '${line == null ? message : 'baris $line: $message'}',
      ),
      EditForbidden(:final message) => PanelMessage(
        icon: Icons.block_rounded,
        message: message,
      ),
    };
  }

  Widget _footer(bool busy) {
    final blocked = busy ? null : _blocked;
    return Container(
      padding: const EdgeInsets.fromLTRB(20, 10, 16, 12),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: AppTheme.border)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              busy
                  ? 'Menyimpan: ikuti dialognya…'
                  : blocked != null
                  ? 'Tidak bisa disimpan: $blocked'
                  : _dirty
                  ? 'Ada perubahan yang belum disimpan · Esc untuk menutup'
                  : 'Belum ada perubahan · Esc untuk menutup',
              key: const Key('kube.yaml.status'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: blocked != null ? AppTheme.warning : AppTheme.textFaint,
                fontSize: 11.5,
              ),
            ),
          ),
          TextButton(
            key: const Key('kube.yaml.cancel'),
            onPressed: busy ? null : () => unawaited(_close()),
            style: withFocusRing(const ButtonStyle()),
            child: Text('Batal', style: TextStyle(color: AppTheme.textMuted)),
          ),
          const SizedBox(width: 8),
          FilledButton(
            key: const Key('kube.yaml.save'),
            onPressed: busy || blocked != null
                ? null
                : () => unawaited(_save()),
            style: withFocusRing(const ButtonStyle()),
            child: Text(_refreshedNote == null ? 'Simpan…' : 'Simpan lagi…'),
          ),
        ],
      ),
    );
  }
}

/// Pita keterangan di bawah kepala editor.
class _Band extends StatelessWidget {
  const _Band({
    super.key,
    required this.color,
    required this.icon,
    required this.text,
    this.title,
    this.action,
  });

  final Color color;
  final IconData icon;
  final String text;
  final String? title;
  final (String, VoidCallback)? action;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.10),
      border: Border(bottom: BorderSide(color: color.withValues(alpha: 0.3))),
    ),
    child: Row(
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
        if (action case (final label, final onTap)) ...[
          const SizedBox(width: 10),
          TextButton(
            key: const Key('kube.yaml.goToLine'),
            onPressed: onTap,
            style: withFocusRing(
              TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                minimumSize: const Size(0, 18),
                padding: const EdgeInsets.symmetric(horizontal: 6),
                foregroundColor: color,
              ),
            ),
            child: Text(label, style: const TextStyle(fontSize: 12)),
          ),
        ],
      ],
    ),
  );
}

/// Editor teks monospace bernomor baris, tanpa pembungkusan baris (supaya
/// nomornya tetap sejajar); baris panjang digulir mendatar. Tab menyisipkan
/// dua spasi.
class _CodeEditor extends StatefulWidget {
  const _CodeEditor({
    required this.controller,
    required this.focusNode,
    required this.readOnly,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool readOnly;

  @override
  State<_CodeEditor> createState() => _CodeEditorState();
}

class _CodeEditorState extends State<_CodeEditor> {
  final _vertical = ScrollController();
  final _horizontal = ScrollController();
  int _lines = 0;
  String _numbers = '';
  int _longest = 0;
  double? _charWidth;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_measure);
    _measure();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_measure);
    _vertical.dispose();
    _horizontal.dispose();
    super.dispose();
  }

  void _measure() {
    final text = widget.controller.text;
    var lines = 1, longest = 0, run = 0;
    for (var i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) == 0x0A) {
        lines++;
        if (run > longest) longest = run;
        run = 0;
      } else {
        run++;
      }
    }
    if (run > longest) longest = run;
    if (lines == _lines && longest == _longest) return;
    void apply() {
      if (lines != _lines) {
        _numbers = [for (var i = 1; i <= lines; i++) '$i'].join('\n');
      }
      _lines = lines;
      _longest = longest;
    }

    if (_charWidth == null) {
      apply();
    } else {
      setState(apply);
    }
  }

  double _char(BuildContext context) {
    if (_charWidth case final w?) return w;
    final p = TextPainter(
      text: TextSpan(text: 'M' * 10, style: _code(AppTheme.textPrimary)),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final w = p.width / 10;
    p.dispose();
    return _charWidth = w;
  }

  void _indent() {
    final c = widget.controller;
    final sel = c.selection;
    if (!sel.isValid || widget.readOnly) return;
    c.value = c.value.replaced(TextRange(start: sel.start, end: sel.end), '  ');
  }

  @override
  Widget build(BuildContext context) {
    final cw = _char(context);
    final digits = '$_lines'.length;
    return Container(
      color: AppTheme.surfaceInput,
      child: Scrollbar(
        controller: _vertical,
        child: SingleChildScrollView(
          controller: _vertical,
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                key: const Key('kube.yaml.gutter'),
                width: cw * math.max(digits, 3) + 24,
                padding: const EdgeInsets.only(right: 12),
                child: Text(
                  _numbers,
                  textAlign: TextAlign.right,
                  strutStyle: _strut,
                  style: _code(AppTheme.textFaint),
                ),
              ),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, box) => Scrollbar(
                    controller: _horizontal,
                    child: SingleChildScrollView(
                      controller: _horizontal,
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(
                        width: math.max(box.maxWidth, cw * (_longest + 4) + 24),
                        child: CallbackShortcuts(
                          bindings: {
                            const SingleActivator(LogicalKeyboardKey.tab):
                                _indent,
                          },
                          child: TextField(
                            key: const Key('kube.yaml.text'),
                            controller: widget.controller,
                            focusNode: widget.focusNode,
                            autofocus: true,
                            readOnly: widget.readOnly,
                            maxLines: null,
                            keyboardType: TextInputType.multiline,
                            autocorrect: false,
                            enableSuggestions: false,
                            smartDashesType: SmartDashesType.disabled,
                            smartQuotesType: SmartQuotesType.disabled,
                            strutStyle: _strut,
                            style: _code(AppTheme.textPrimary),
                            cursorColor: AppTheme.accent,
                            decoration: const InputDecoration.collapsed(
                              hintText: null,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Diff baris yang mudah dibaca: hanya bagian yang berubah dengan tiga baris
/// konteks, nomor baris lama dan baru, dan warna tambah/hapus. Digulir.
/// [maxHeight] null = mengisi tempat yang ada.
class DiffView extends StatefulWidget {
  const DiffView({super.key, required this.lines, this.maxHeight});

  final List<DiffLine> lines;
  final double? maxHeight;

  @override
  State<DiffView> createState() => _DiffViewState();
}

class _DiffViewState extends State<DiffView> {
  final _scroll = ScrollController();
  late List<DiffLine> _rows = withContext(widget.lines);

  @override
  void didUpdateWidget(DiffView old) {
    super.didUpdateWidget(old);
    if (!identical(old.lines, widget.lines)) _rows = withContext(widget.lines);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final lines = widget.lines;
    final maxHeight = widget.maxHeight;
    final rows = _rows;
    final added = lines.where((l) => l.kind == DiffKind.added).length;
    final removed = lines.where((l) => l.kind == DiffKind.removed).length;
    final digits = '${math.max(lines.length, 1)}'.length;
    final numWidth = 8.0 * math.max(digits, 2) + 6;
    final list = ListView.builder(
      key: const Key('kube.diff.list'),
      controller: _scroll,
      padding: const EdgeInsets.symmetric(vertical: 6),
      itemCount: rows.length,
      itemBuilder: (_, i) => _row(rows[i], numWidth),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: maxHeight == null ? MainAxisSize.max : MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: '+$added',
                  style: TextStyle(color: AppTheme.success),
                ),
                const TextSpan(text: '  '),
                TextSpan(
                  text: '−$removed',
                  style: TextStyle(color: AppTheme.danger),
                ),
                TextSpan(
                  text: '  baris',
                  style: TextStyle(color: AppTheme.textMuted),
                ),
              ],
            ),
            style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600),
          ),
        ),
        if (maxHeight == null)
          Expanded(child: _frame(list))
        else
          // Tinggi pasti, bukan shrink-wrap: dialog mengukur isinya secara
          // intrinsik, yang tidak didukung daftar malas.
          SizedBox(
            height: math.min(maxHeight, rows.length * 17.0 + 14),
            child: _frame(list),
          ),
      ],
    );
  }

  Widget _frame(Widget child) => Container(
    decoration: BoxDecoration(
      color: AppTheme.surfaceInput,
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      border: Border.all(color: AppTheme.border),
    ),
    clipBehavior: Clip.antiAlias,
    child: Scrollbar(controller: _scroll, child: child),
  );

  Widget _row(DiffLine l, double numWidth) {
    final style = TextStyle(
      fontFamily: _mono,
      fontSize: 11.5,
      height: 1.45,
      color: AppTheme.textPrimary,
    );
    final faint = style.copyWith(color: AppTheme.textFaint);
    if (l.kind == DiffKind.gap) {
      return Container(
        color: AppTheme.border.withValues(alpha: 0.25),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
        child: Text(
          '··· ${l.skipped} baris sama ···',
          style: faint.copyWith(fontStyle: FontStyle.italic),
        ),
      );
    }
    final (bg, sign, signColor) = switch (l.kind) {
      DiffKind.added => (
        AppTheme.success.withValues(alpha: 0.12),
        '+',
        AppTheme.success,
      ),
      DiffKind.removed => (
        AppTheme.danger.withValues(alpha: 0.12),
        '−',
        AppTheme.danger,
      ),
      _ => (Colors.transparent, ' ', AppTheme.textFaint),
    };
    return Container(
      color: bg,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: numWidth,
            child: Text(
              '${l.oldLine ?? ''}',
              textAlign: TextAlign.right,
              style: faint,
            ),
          ),
          SizedBox(
            width: numWidth,
            child: Text(
              '${l.newLine ?? ''}',
              textAlign: TextAlign.right,
              style: faint,
            ),
          ),
          SizedBox(
            width: 18,
            child: Text(
              sign,
              textAlign: TextAlign.center,
              style: style.copyWith(
                color: signColor,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          Expanded(child: Text(l.text, style: style)),
        ],
      ),
    );
  }
}
