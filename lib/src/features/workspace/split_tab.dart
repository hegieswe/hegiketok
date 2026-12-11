import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../session/link_state.dart';
import '../../session/terminal_session.dart';
import '../../session/workspace_tab.dart';
import '../../theme/app_theme.dart';
import '../ssh/ssh_terminal_session.dart';
import '../terminal/terminal_tab.dart';
import 'pane_scope.dart';

/// Membungkus DUA [WorkspaceTab] dalam satu tab dengan pembatas yang bisa
/// digeser (split pane ala Termius/iTerm/tmux). Bisa berdampingan ([Axis.
/// horizontal]) atau bertumpuk ([Axis.vertical]). Tiap panel punya tombol tutup
/// kecil untuk kembali ke satu panel. Mendukung synchronized-input (broadcast
/// ketikan ke kedua panel, ala tmux `synchronize-panes`).
class SplitTab implements WorkspaceTab {
  SplitTab(
    this.left,
    this.right, {
    this.onUnsplit,
    this.direction = Axis.horizontal,
  });

  final WorkspaceTab left;
  final WorkspaceTab right;

  /// Arah pembagian: [Axis.horizontal] = dua panel bersebelahan (kiri|kanan),
  /// [Axis.vertical] = bertumpuk (atas/bawah).
  final Axis direction;

  /// Dipanggil saat salah satu panel ditutup: [keep] dipertahankan sebagai
  /// tab tunggal, [drop] dilepas sumber dayanya. Diisi oleh workspace.
  void Function(WorkspaceTab keep, WorkspaceTab drop)? onUnsplit;

  /// Diisi oleh tampilan split selama terpasang: menutup panel yang sedang
  /// memegang fokus keyboard.
  bool Function()? _closeFocused;

  /// Tutup panel yang sedang difokus (panel satunya menjadi tab tunggal).
  /// Mengembalikan false bila tidak ada panel yang memegang fokus — pemanggil
  /// lalu memutuskan sendiri (mis. menutup seluruh tab).
  bool closeFocusedPane() => _closeFocused?.call() ?? false;

  @override
  String get title => '${left.title} | ${right.title}';

  @override
  IconData get icon => direction == Axis.horizontal
      ? Icons.vertical_split_rounded
      : Icons.horizontal_split_rounded;

  @override
  Widget build(BuildContext context) => _SplitView(tab: this);

  /// Keadaan gabungan kedua panel (lihat [mergeLink]). Panel tanpa pelacakan
  /// koneksi dianggap tersambung.
  DerivedLink? _merged;

  @override
  ValueListenable<LinkState> get link => _merged ??= DerivedLink(
    () => mergeLink(
      left.link?.value ?? LinkState.connected,
      right.link?.value ?? LinkState.connected,
    ),
    [?left.link, ?right.link],
  );

  /// Lepas penggabung status tanpa menutup panel anak — dipakai saat unsplit,
  /// di mana salah satu panel tetap hidup sebagai tab tunggal.
  void releaseLink() {
    _merged?.dispose();
    _merged = null;
  }

  @override
  void dispose() {
    _merged?.dispose(); // sebelum anak-anaknya dibuang
    _merged = null;
    left.dispose();
    right.dispose();
  }
}

class _SplitView extends StatefulWidget {
  const _SplitView({required this.tab});

  final SplitTab tab;

  @override
  State<_SplitView> createState() => _SplitViewState();
}

class _SplitViewState extends State<_SplitView> {
  double _ratio = 0.5;
  bool _sync = false;

  // Tiap panel punya lingkup fokus sendiri: panel yang baru dibuat langsung
  // menerima ketikan, dan bisa diketahui panel mana yang sedang aktif.
  final _firstFocus = FocusScopeNode(
    debugLabel: 'pane-1',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  final _secondFocus = FocusScopeNode(
    debugLabel: 'pane-2',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );

  static const double _dividerWidth = 6;
  static const double _minPaneFraction = 0.2;

  TerminalSession? get _leftSession {
    final t = widget.tab.left;
    return t is TerminalTab ? t.session : null;
  }

  TerminalSession? get _rightSession {
    final t = widget.tab.right;
    return t is TerminalTab ? t.session : null;
  }

  /// Dua panel terminal = syarat synchronized-input.
  bool get _canSync => _leftSession != null && _rightSession != null;

  @override
  void initState() {
    super.initState();
    widget.tab._closeFocused = _closeFocusedPane;
  }

  @override
  void didUpdateWidget(_SplitView old) {
    super.didUpdateWidget(old);
    if (!identical(old.tab, widget.tab)) {
      if (old.tab._closeFocused == _closeFocusedPane) {
        old.tab._closeFocused = null;
      }
      widget.tab._closeFocused = _closeFocusedPane;
    }
  }

  @override
  void dispose() {
    if (widget.tab._closeFocused == _closeFocusedPane) {
      widget.tab._closeFocused = null;
    }
    _wireSync(false); // lepas keran agar tidak menggantung
    _firstFocus.dispose();
    _secondFocus.dispose();
    super.dispose();
  }

  bool _closeFocusedPane() {
    final tab = widget.tab;
    if (tab.onUnsplit == null) return false;
    if (_secondFocus.hasFocus) {
      tab.onUnsplit!(tab.left, tab.right);
      return true;
    }
    if (_firstFocus.hasFocus) {
      tab.onUnsplit!(tab.right, tab.left);
      return true;
    }
    return false;
  }

  void _toggleSync() {
    setState(() => _sync = !_sync);
    _wireSync(_sync);
  }

  /// Pasang/lepas broadcast ketikan antar kedua sesi. Tulisan ke sesi lain
  /// lewat [TerminalSession.writeInput] (tidak memicu keran-nya → tanpa loop).
  void _wireSync(bool on) {
    final l = _leftSession;
    final r = _rightSession;
    if (l == null || r == null) return;
    if (on) {
      l.onUserInput = (d) => r.writeInput(d);
      r.onUserInput = (d) => l.writeInput(d);
    } else {
      l.onUserInput = null;
      r.onUserInput = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return _panes(widget.tab.direction == Axis.horizontal);
  }

  Widget _panes(bool horizontal) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final total = horizontal ? constraints.maxWidth : constraints.maxHeight;
        final avail = total - _dividerWidth;
        final firstExtent = (avail * _ratio).clamp(
          avail * _minPaneFraction,
          avail * (1 - _minPaneFraction),
        );
        final first = SizedBox(
          width: horizontal ? firstExtent : null,
          height: horizontal ? null : firstExtent,
          child: _Pane(
            tab: widget.tab.left,
            focusNode: _firstFocus,
            canSync: _canSync,
            syncOn: _sync,
            onToggleSync: _toggleSync,
            onClose: () =>
                widget.tab.onUnsplit?.call(widget.tab.right, widget.tab.left),
          ),
        );
        final divider = _Divider(
          horizontal: horizontal,
          onDrag: (delta) {
            setState(() {
              _ratio = ((firstExtent + delta) / avail).clamp(
                _minPaneFraction,
                1 - _minPaneFraction,
              );
            });
          },
        );
        final second = Expanded(
          child: _Pane(
            tab: widget.tab.right,
            focusNode: _secondFocus,
            canSync: _canSync,
            syncOn: _sync,
            onToggleSync: _toggleSync,
            onClose: () =>
                widget.tab.onUnsplit?.call(widget.tab.left, widget.tab.right),
          ),
        );
        final children = [first, divider, second];
        return horizontal
            ? Row(children: children)
            : Column(children: children);
      },
    );
  }
}

/// Satu panel split. Menyediakan [PaneScope] agar kontrol panel (tutup,
/// ketik-ke-semua) tampil di bar milik konten, bukan mengambang menimpanya.
class _Pane extends StatelessWidget {
  const _Pane({
    required this.tab,
    required this.focusNode,
    required this.onClose,
    required this.canSync,
    required this.syncOn,
    required this.onToggleSync,
  });

  final WorkspaceTab tab;
  final FocusScopeNode focusNode;
  final VoidCallback onClose;
  final bool canSync;
  final bool syncOn;
  final VoidCallback onToggleSync;

  /// Sesi SSH punya bar sendiri yang menampilkan [PaneControls]; panel lain
  /// (terminal lokal) diberi header tipis di sini.
  bool get _contentHasBar {
    final t = tab;
    return t is TerminalTab && t.session is SshTerminalSession;
  }

  @override
  Widget build(BuildContext context) {
    return FocusScope(
      node: focusNode,
      // Garis aksen tipis di tepi atas menandai panel yang sedang menerima
      // ketikan (saat ketik-ke-semua aktif, keduanya menerima).
      child: ListenableBuilder(
        listenable: focusNode,
        builder: (context, child) => DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(
                color: focusNode.hasFocus || syncOn
                    ? AppTheme.accent
                    : Colors.transparent,
                width: 2,
              ),
            ),
          ),
          child: child,
        ),
        child: _content(),
      ),
    );
  }

  Widget _content() {
    return PaneScope(
      onClose: onClose,
      canSync: canSync,
      syncOn: syncOn,
      onToggleSync: onToggleSync,
      child: Builder(
        builder: (context) {
          final content = tab.build(context);
          if (_contentHasBar) return content;
          return Column(
            children: [
              Container(
                height: 32,
                decoration: BoxDecoration(
                  color: AppTheme.surface,
                  border: Border(bottom: BorderSide(color: AppTheme.border)),
                ),
                padding: const EdgeInsets.only(left: 12, right: 4),
                child: Row(
                  children: [
                    Icon(tab.icon, size: 13, color: AppTheme.textFaint),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        tab.title,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppTheme.textMuted,
                          fontSize: 12,
                        ),
                      ),
                    ),
                    const PaneControls(),
                  ],
                ),
              ),
              Expanded(child: content),
            ],
          );
        },
      ),
    );
  }
}

class _Divider extends StatefulWidget {
  const _Divider({required this.onDrag, required this.horizontal});

  final ValueChanged<double> onDrag;
  final bool horizontal;

  @override
  State<_Divider> createState() => _DividerState();
}

class _DividerState extends State<_Divider> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final h = widget.horizontal;
    final bar = Container(
      width: h ? _SplitViewState._dividerWidth : double.infinity,
      height: h ? double.infinity : _SplitViewState._dividerWidth,
      color: _hover ? AppTheme.accent.withValues(alpha: 0.5) : AppTheme.border,
    );
    return MouseRegion(
      cursor: h
          ? SystemMouseCursors.resizeLeftRight
          : SystemMouseCursors.resizeUpDown,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragUpdate: h ? (d) => widget.onDrag(d.delta.dx) : null,
        onVerticalDragUpdate: h ? null : (d) => widget.onDrag(d.delta.dy),
        child: bar,
      ),
    );
  }
}
