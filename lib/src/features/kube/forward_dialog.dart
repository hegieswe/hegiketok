// Dialog port-forward: pilih port tujuan dan, bila mau, port lokalnya. Yang
// salah dijelaskan di sebelah kolomnya, dan isiannya tetap.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/kube_client.dart';
import '../../kube/port_forwarder.dart';
import '../../theme/app_theme.dart';
import '../../theme/form_fields.dart';
import '../../theme/ui.dart';
import 'log_list.dart' show readableColor;
import 'pod_permission.dart' show metaOf;
import 'server_text.dart' show plainServerText;

enum ForwardField { port, local, other }

/// Tidak jadi dibuka; [message] untuk pengguna, tampil di [field].
class ForwardProblem implements Exception {
  const ForwardProblem(this.message, [this.field = ForwardField.other]);
  final String message;
  final ForwardField field;
}

/// Membuka port-forward ke [port]; null = dibatalkan. [alive] menjadi false
/// begitu dialognya ditutup.
typedef ForwardOpener = Future<KubeForward?> Function(
  BuildContext context,
  DeclaredPort port,
  int? localPort,
  bool Function() alive,
);

/// [port] dan [localPort]: isian awal. [closed]: dialognya harus pergi. null =
/// batal.
Future<KubeForward?> showForwardDialog(
  BuildContext context, {
  required String cluster,
  required KubeResourceType type,
  required Map<String, dynamic> object,
  required ForwardOpener open,
  required Future<void> closed,
  String? notice,
  int? port,
  int? localPort,
}) => showDialog<KubeForward>(
  context: context,
  builder: (_) => _ForwardDialog(
    cluster: cluster,
    type: type,
    object: object,
    open: open,
    closed: closed,
    notice: notice,
    port: port,
    localPort: localPort,
  ),
);

class _ForwardDialog extends StatefulWidget {
  const _ForwardDialog({
    required this.cluster,
    required this.type,
    required this.object,
    required this.open,
    required this.closed,
    this.notice,
    this.port,
    this.localPort,
  });

  final String cluster;
  final KubeResourceType type;
  final Map<String, dynamic> object;
  final ForwardOpener open;
  final Future<void> closed;
  final String? notice;
  final int? port;
  final int? localPort;

  @override
  State<_ForwardDialog> createState() => _ForwardDialogState();
}

class _ForwardDialogState extends State<_ForwardDialog> {
  late final List<DeclaredPort> _usable;
  late final List<DeclaredPort> _unusable;
  late final List<FocusNode> _rows;

  /// Indeks di [_usable]; null = port yang diketik sendiri.
  int? _selected;

  final _manual = TextEditingController();
  final _manualFocus = FocusNode(debugLabel: 'port-tujuan');
  final _local = TextEditingController();
  final _localFocus = FocusNode(debugLabel: 'port-lokal');
  ForwardProblem? _problem;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final seen = <(int, String?, String)>{};
    final all = [
      for (final p in declaredPorts(widget.type, widget.object))
        // Dua container bisa menyatakan port yang sama.
        if (seen.add((p.number, p.name, p.protocol))) p,
    ];
    _usable = [
      for (final p in all)
        if (p.forwardable) p,
    ];
    _unusable = [
      for (final p in all)
        if (!p.forwardable) p,
    ];
    _rows = [for (final _ in _usable) FocusNode()];
    final wanted = widget.port;
    if (wanted == null) {
      _selected = _usable.isEmpty ? null : 0;
    } else {
      final at = _usable.indexWhere((p) => p.number == wanted);
      if (at >= 0) {
        _selected = at;
      } else {
        _manual.text = '$wanted';
      }
    }
    _local.text = '${widget.localPort ?? ''}';
    unawaited(
      widget.closed.then((_) {
        if (mounted) _close();
      }),
    );
  }

  @override
  void dispose() {
    for (final n in _rows) {
      n.dispose();
    }
    _manual.dispose();
    _manualFocus.dispose();
    _local.dispose();
    _localFocus.dispose();
    super.dispose();
  }

  DeclaredPort? get _port {
    final at = _selected;
    if (at != null) return _usable[at];
    final n = int.tryParse(_manual.text);
    return n == null || n < 1 || n > 65535 ? null : DeclaredPort(n);
  }

  /// Pilih baris [at]; null = isian sendiri.
  void _select(int? at, {bool focus = true}) {
    if (_busy) return;
    if (focus) {
      final node = at == null ? _manualFocus : _rows[at];
      node.requestFocus();
      if (node.context case final c?) {
        unawaited(
          Scrollable.ensureVisible(
            c,
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          ),
        );
      }
    }
    if (at == _selected && _problem?.field != ForwardField.port) return;
    setState(() {
      _selected = at;
      _clear(ForwardField.port);
    });
  }

  void _clear(ForwardField field) {
    final at = _problem?.field;
    if (at == field || at == ForwardField.other) _problem = null;
  }

  void _close([KubeForward? f]) {
    final route = ModalRoute.of(context);
    // Klik kedua selagi dialog memudar tidak boleh menutup layar di bawahnya.
    if (route == null || !route.isActive) return;
    if (route.isCurrent) return Navigator.pop(context, f);
    // Tertutup dialog lain (mis. host key dari tab SSH): hanya yang ini pergi.
    Navigator.removeRoute(context, route, f);
  }

  Future<void> _submit() async {
    if (_busy) return;
    final port = _port;
    final text = _local.text;
    final local = int.tryParse(text);
    final route = ModalRoute.of(context);
    setState(() {
      _problem = port == null
          ? const ForwardProblem(
              'Isi nomor port dari 1 sampai 65535.',
              ForwardField.port,
            )
          : null;
      _busy = _problem == null;
    });
    if (port == null) return;
    // Sesudah ditutup widget ini masih terpasang sebentar, selagi memudar.
    bool alive() => mounted && (route?.isActive ?? false);
    KubeForward? opened;
    ForwardProblem? problem;
    try {
      opened = await widget.open(context, port, local, alive);
    } on ForwardProblem catch (e) {
      problem = e;
    } catch (_) {
      problem = const ForwardProblem('Port-forward gagal dibuka. Coba lagi.');
    }
    if (!mounted) return;
    if (opened != null) return _close(opened);
    setState(() {
      _busy = false;
      _problem = problem;
    });
    if (problem?.field == ForwardField.local) _localFocus.requestFocus();
  }

  KeyEventResult _onRowKey(int at, KeyEvent e) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    switch (e.logicalKey) {
      case LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter:
        if (e is KeyDownEvent) unawaited(_submit());
      case LogicalKeyboardKey.space:
        _select(at);
      case LogicalKeyboardKey.arrowDown:
        _select(at + 1 < _usable.length ? at + 1 : null);
      case LogicalKeyboardKey.arrowUp:
        if (at > 0) _select(at - 1);
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  // --- Tampilan ---------------------------------------------------------------

  bool get _isService => widget.type.kind == 'Service';

  String get _localHelp {
    final n = _port?.number;
    return 'Kosong = '
        '${n == null || n < 1024 ? 'port bebas mana pun' : '$n bila bebas, selain itu port bebas mana pun'}'
        '. Hanya program di Mac ini yang bisa memakainya.';
  }

  @override
  Widget build(BuildContext context) {
    final meta = metaOf(widget.object);
    return AlertDialog(
      key: const Key('kube.forward.dialog'),
      scrollable: true,
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Port-forward ke ${widget.type.kind} '
            '${plainServerText(meta['name'], 253)}',
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: AppTheme.textPrimary, fontSize: 16),
          ),
          const SizedBox(height: 4),
          Text(
            '${widget.cluster}  ›  ${plainServerText(meta['namespace'])}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: AppTheme.textMuted, fontSize: 12.5),
          ),
        ],
      ),
      contentPadding: const EdgeInsets.fromLTRB(24, 14, 24, 8),
      content: SizedBox(
        width: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.notice case final notice?) _notice(notice),
            Text(
              _isService ? 'Port Service' : 'Port di pod',
              style: appFieldLabelStyle(),
            ),
            const SizedBox(height: 4),
            for (var i = 0; i < _usable.length; i++) _portRow(i),
            for (final p in _unusable) _unusableRow(p),
            _manualRow(),
            if (_usable.isEmpty)
              _help(
                _unusable.isEmpty
                    ? 'Objek ini tidak menyatakan port apa pun. Isi port yang '
                          'didengarkan aplikasinya.'
                    : 'Tidak ada port TCP yang dinyatakan. Isi port TCP yang '
                          'didengarkan aplikasinya.',
              )
            else if (_isService && _selected == null)
              _help('Service hanya meneruskan port yang dimilikinya.'),
            _error(ForwardField.port, 'port'),
            const SizedBox(height: 14),
            Text('Port lokal (opsional)', style: appFieldLabelStyle()),
            const SizedBox(height: 6),
            _numberField(
              key: const Key('kube.forward.local'),
              controller: _local,
              focusNode: _localFocus,
              field: ForwardField.local,
              hint: 'otomatis',
              label: 'Port lokal, opsional',
            ),
            _error(ForwardField.local, 'local'),
            _help(_localHelp),
            _error(ForwardField.other, 'other'),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _close,
          style: withFocusRing(const ButtonStyle()),
          child: Text('Batal', style: TextStyle(color: AppTheme.textMuted)),
        ),
        FilledButton(
          key: const Key('kube.forward.submit'),
          // Tetap aktif selagi memeriksa, supaya fokusnya tidak hilang.
          onPressed: _submit,
          style: withFocusRing(
            FilledButton.styleFrom(
              backgroundColor: AppTheme.accent,
              foregroundColor: AppTheme.onAccent,
            ),
          ),
          child: Text(_busy ? 'Memeriksa…' : 'Buka'),
        ),
      ],
    );
  }

  Widget _notice(String text) => Container(
    margin: const EdgeInsets.only(bottom: 12),
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    decoration: BoxDecoration(
      color: AppTheme.warning.withValues(alpha: 0.10),
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      border: Border.all(color: AppTheme.warning.withValues(alpha: 0.5)),
    ),
    child: Text(
      text,
      style: TextStyle(color: AppTheme.textPrimary, fontSize: 12.5),
    ),
  );

  Widget _help(String text) => Padding(
    padding: const EdgeInsets.only(top: 6),
    child: Text(
      text,
      style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
    ),
  );

  Widget _error(ForwardField field, String key) {
    final p = _problem;
    if (p == null || p.field != field) return const SizedBox.shrink();
    final color = readableColor(AppTheme.danger, [
      AppTheme.surfaceHigh,
    ], AppTheme.current);
    return Padding(
      key: Key('kube.forward.error.$key'),
      padding: const EdgeInsets.only(top: 6),
      child: Semantics(
        liveRegion: true,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.error_outline_rounded, size: 15, color: color),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                plainServerText(p.message, 600),
                style: TextStyle(color: color, fontSize: 12.5),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _radio(bool on, {bool enabled = true}) => Icon(
    !enabled
        ? Icons.block_rounded
        : on
        ? Icons.radio_button_checked_rounded
        : Icons.radio_button_off_rounded,
    size: 16,
    color: on && enabled ? AppTheme.accent : AppTheme.textMuted,
  );

  /// Nomor yang sama boleh dinyatakan dengan nama atau protokol lain.
  static String _id(DeclaredPort p) =>
      '${p.number}.${p.name ?? ''}.${p.protocol}';

  Widget _portRow(int i) {
    final p = _usable[i];
    final on = _selected == i;
    final node = _rows[i]
      // Satu grup pilihan: Tab berhenti sekali, panah berpindah di dalamnya.
      ..skipTraversal = i != (_selected ?? 0);
    return MergeSemantics(
      child: Semantics(
        inMutuallyExclusiveGroup: true,
        checked: on,
        child: _focusRow(i, p, on, node),
      ),
    );
  }

  Widget _focusRow(int i, DeclaredPort p, bool on, FocusNode node) => Focus(
    focusNode: node,
    autofocus: on,
    onKeyEvent: (_, e) => _onRowKey(i, e),
    child: ListenableBuilder(
      listenable: node,
      builder: (context, _) => Material(
        key: Key('kube.forward.port.${_id(p)}'),
        color: on ? AppTheme.accentSoft : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppTheme.rSm),
          side: BorderSide(
            color: node.hasFocus ? AppTheme.accent : Colors.transparent,
            width: 1.5,
          ),
        ),
        child: InkWell(
          canRequestFocus: false,
          borderRadius: BorderRadius.circular(AppTheme.rSm),
          onTap: () => _select(i),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            child: Row(
              children: [
                _radio(on),
                const SizedBox(width: 10),
                Text(
                  '${p.number}',
                  style: TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    plainServerText(p.name),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: AppTheme.textMuted, fontSize: 12.5),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  Widget _unusableRow(DeclaredPort p) => Padding(
    key: Key('kube.forward.unusable.${_id(p)}'),
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _radio(false, enabled: false),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            '${p.number}  ${plainServerText(p.name)}  ·  '
            '${plainServerText(p.protocol, 10)}, tidak bisa: port-forward '
            'hanya bisa untuk TCP',
            style: TextStyle(color: AppTheme.textMuted, fontSize: 12.5),
          ),
        ),
      ],
    ),
  );

  Widget _manualRow() {
    final on = _selected == null;
    return Padding(
      key: const Key('kube.forward.manualRow'),
      padding: const EdgeInsets.fromLTRB(10, 4, 0, 0),
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              inMutuallyExclusiveGroup: true,
              checked: on,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _select(null),
                child: Row(
                  children: [
                    _radio(on),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Port lain (1–65535)',
                        style: TextStyle(
                          color: AppTheme.textPrimary,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          SizedBox(
            width: 120,
            child: CallbackShortcuts(
              bindings: {
                if (_usable.isNotEmpty)
                  const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                      _select(_usable.length - 1),
              },
              child: _numberField(
                key: const Key('kube.forward.manual'),
                controller: _manual,
                focusNode: _manualFocus,
                field: ForwardField.port,
                hint: 'mis. 8080',
                label: 'Port tujuan lain',
                autofocus: on,
                onTap: () => _select(null),
                onChanged: () => _selected = null,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _numberField({
    required Key key,
    required TextEditingController controller,
    required FocusNode focusNode,
    required ForwardField field,
    required String hint,
    required String label,
    bool autofocus = false,
    VoidCallback? onTap,
    VoidCallback? onChanged,
  }) => Semantics(
    label: label,
    child: TextField(
      key: key,
      controller: controller,
      focusNode: focusNode,
      autofocus: autofocus,
      readOnly: _busy,
      keyboardType: TextInputType.number,
      inputFormatters: [
        FilteringTextInputFormatter.digitsOnly,
        LengthLimitingTextInputFormatter(5),
      ],
      onTap: onTap,
      onChanged: (_) => setState(() {
        onChanged?.call();
        _clear(field);
      }),
      // Bukan onSubmitted: fokusnya tetap di kolom ini.
      onEditingComplete: () => unawaited(_submit()),
      style: appFieldTextStyle(),
      decoration: appFieldDecoration(
        hint: hint,
        vertical: 9,
      ).copyWith(hintStyle: TextStyle(color: AppTheme.textMuted, fontSize: 13)),
    ),
  );
}
