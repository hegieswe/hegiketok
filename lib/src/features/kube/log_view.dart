// Isi tab log di dock: bilah alat, pemberitahuan, daftar baris, panel sumber,
// dan baris keterangan. Tiap bagian mendengarkan hanya yang dipakainya; baris
// baru tidak menggambar ulang bilah alat atau tab cluster.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/cluster_settings.dart';
import '../../kube/kube_errors.dart';
import '../../kube/log_session.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import 'cluster_dock.dart' show claimDockFocus;
import 'log_dock_item.dart';
import 'log_list.dart';
import 'log_search_bar.dart';
import 'log_sources_panel.dart';
import 'protection_banner.dart' show KubeInlineButton;
import 'resource_summary.dart' show kubeToast;

/// Tinggi daftar yang selalu tersisa.
const _minList = 40.0;

class LogView extends StatefulWidget {
  const LogView({super.key, required this.item});

  final LogDockItem item;

  @override
  State<LogView> createState() => _LogViewState();
}

class _LogViewState extends State<LogView> {
  LogDockItem get _item => widget.item;
  final _list = GlobalKey<LogListState>();
  bool _panel = false;

  @override
  void initState() {
    super.initState();
    _item.show();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) claimDockFocus(context, _item);
    });
  }

  @override
  void dispose() {
    _item.hide();
    super.dispose();
  }

  Future<void> _copy(List<LogLine> lines) async {
    if (lines.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: _item.copyText(lines)));
    if (mounted) kubeToast(context, '${logCount(lines.length)} baris disalin.');
  }

  /// Salin pilihan; yang sudah dibuang dari penyangga disebut.
  Future<void> _copySelection() async {
    final lost = _item.lostSelection;
    final lines = _item.selection;
    if (lost == 0) return _copy(lines);
    if (lines.isNotEmpty) {
      await Clipboard.setData(ClipboardData(text: _item.copyText(lines)));
    }
    if (!mounted) return;
    kubeToast(
      context,
      lines.isEmpty
          ? 'Tidak ada yang disalin: ${logCount(lost)} baris terpilih sudah '
                'dibuang dari penyangga.'
          : '${logCount(lines.length)} baris disalin. ${logCount(lost)} baris '
                'terpilih lain sudah dibuang dari penyangga.',
    );
  }

  void _openSearch() {
    _item.openSearch();
    if (_item.searchFocus.context?.mounted ?? false) return _focusSearch();
    // Kolomnya baru dipasang di frame berikutnya. Callback ini sendiri tidak
    // menjadwalkan frame.
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        if (mounted && _item.searching) _focusSearch();
      })
      ..scheduleFrame();
  }

  void _focusSearch() {
    _item.searchFocus.requestFocus();
    _item.searchText.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _item.searchText.text.length,
    );
  }

  void _step(int dir) {
    final (first, last) = _list.currentState?.visibleSeqs ?? (0, 0);
    _item.stepSearch(dir, first: first, last: last);
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    final key = e.logicalKey;
    final typing = _item.filterFocus.hasFocus || _item.searchFocus.hasFocus;
    final kb = HardwareKeyboard.instance;
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    if (key == LogicalKeyboardKey.keyF &&
        (mac ? kb.isMetaPressed : kb.isControlPressed) &&
        (mac ? !kb.isControlPressed : !kb.isMetaPressed) &&
        !kb.isShiftPressed &&
        !kb.isAltPressed) {
      if (e is KeyDownEvent) _openSearch();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape && e is KeyDownEvent) {
      // Kolom yang berisi teks sudah mengosongkan dirinya lebih dulu.
      if (_item.searching) {
        _item.closeSearch();
      } else if (typing) {
        _item.focusNode.requestFocus();
      } else if (_item.selection.isNotEmpty || _item.lostSelection > 0) {
        _item.clearSelection();
      } else {
        return KeyEventResult.ignored; // milik dock
      }
      return KeyEventResult.handled;
    }
    if (typing) return KeyEventResult.ignored;
    if (kb.isMetaPressed || kb.isControlPressed) {
      if (key != LogicalKeyboardKey.keyC ||
          (_item.selection.isEmpty && _item.lostSelection == 0)) {
        return KeyEventResult.ignored;
      }
      if (e is KeyDownEvent) unawaited(_copySelection());
      return KeyEventResult.handled;
    }
    if (kb.isAltPressed) return KeyEventResult.ignored;
    final list = _list.currentState;
    switch (key) {
      case LogicalKeyboardKey.slash:
        _item.filterFocus.requestFocus();
        _item.filter.selection = TextSelection(
          baseOffset: 0,
          extentOffset: _item.filter.text.length,
        );
      case LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter
          when _item.searching:
        _step(kb.isShiftPressed ? -1 : 1);
      case LogicalKeyboardKey.arrowUp:
        list?.scrollRows(-1);
      case LogicalKeyboardKey.arrowDown:
        list?.scrollRows(1);
      case LogicalKeyboardKey.pageUp:
        list?.scrollPage(-1);
      case LogicalKeyboardKey.pageDown:
        list?.scrollPage(1);
      case LogicalKeyboardKey.home:
        list?.scrollToOldest();
      case LogicalKeyboardKey.end:
        _item.follow();
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    Theme.of(context); // warna AppTheme ikut tema
    return Focus(
      focusNode: _item.focusNode,
      onKeyEvent: _onKey,
      child: LayoutBuilder(
        builder: (context, c) => ListenableBuilder(
          listenable: _item,
          builder: (_, body) => _frame(c.maxHeight, body!),
          child: _main(),
        ),
      ),
    );
  }

  /// Susunan tampilan. Dock yang sangat pendek: bilah alatnya yang digulir,
  /// supaya selalu ada baris log dan bilah cari yang terlihat.
  Widget _frame(double height, Widget body) {
    final rest = 22 + _minList + (_item.searching ? LogSearchBar.height : 0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: math.max(0, height - rest)),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ListenableBuilder(
                  listenable: _item.meta,
                  builder: (_, _) => _toolbar(),
                ),
                ListenableBuilder(
                  listenable: _item.meta,
                  builder: (_, _) => _notices(),
                ),
              ],
            ),
          ),
        ),
        if (_item.searching) LogSearchBar(item: _item, onStep: _step),
        Expanded(child: body),
        ListenableBuilder(
          listenable: Listenable.merge([_item.counts, _item.meta]),
          builder: (_, _) => _status(),
        ),
      ],
    );
  }

  Widget _main() => LayoutBuilder(
    builder: (context, c) {
      // Sempit: panelnya menutupi daftar, bukan menjepitnya.
      final over = c.maxWidth < 620;
      return Stack(
        children: [
          Positioned.fill(right: _panel && !over ? 270 : 0, child: _body()),
          if (_panel)
            Positioned(
              top: 0,
              right: 0,
              bottom: 0,
              width: over ? c.maxWidth : 270,
              child: LogSourcesPanel(item: _item),
            ),
        ],
      );
    },
  );

  // --- Bilah alat ------------------------------------------------------------

  Widget _toolbar() {
    final s = _item.settings;
    final meta = _item.meta.value;
    final filter = Row(
      children: [
        Expanded(
          child: SizedBox(
            height: 30,
            child: SearchField(
              key: const Key('kube.log.filter'),
              hint: s.regex ? 'Ekspresi reguler…' : 'Saring log…   ( / )',
              controller: _item.filter,
              focusNode: _item.filterFocus,
              onChanged: (_) {}, // item mendengarkan controller-nya
            ),
          ),
        ),
        const SizedBox(width: 4),
        _Toggle(
          key: const Key('kube.log.regex'),
          text: '.*',
          tooltip: 'Saring dengan ekspresi reguler',
          active: s.regex,
          onTap: () => _item.update(s.copyWith(regex: !s.regex)),
        ),
      ],
    );
    final tools = [
      _Toggle(
        key: const Key('kube.log.search'),
        icon: Icons.manage_search_rounded,
        tooltip:
            'Cari tanpa menyembunyikan baris lain '
            '(${defaultTargetPlatform == TargetPlatform.macOS ? '⌘F' : 'Ctrl+F'})',
        active: _item.searching,
        onTap: _item.searching ? _item.closeSearch : _openSearch,
      ),
      _Toggle(
        key: const Key('kube.log.follow'),
        icon: Icons.vertical_align_bottom_rounded,
        tooltip: _item.following
            ? 'Mengikuti baris terbaru'
            : 'Ikuti baris terbaru (End)',
        active: _item.following,
        onTap: _item.following ? _item.stopFollowing : _item.follow,
      ),
      _Toggle(
        key: const Key('kube.log.pause'),
        icon: meta.paused ? Icons.play_arrow_rounded : Icons.pause_rounded,
        tooltip: meta.paused ? 'Lanjutkan' : 'Jeda (lepas koneksi log)',
        active: meta.paused,
        onTap: _item.togglePause,
      ),
      const _Gap(),
      _Toggle(
        key: const Key('kube.log.time'),
        icon: Icons.schedule_rounded,
        tooltip: 'Tampilkan waktu',
        active: s.timestamps,
        onTap: () => _item.update(s.copyWith(timestamps: !s.timestamps)),
      ),
      _Toggle(
        key: const Key('kube.log.wrap'),
        icon: Icons.wrap_text_rounded,
        tooltip: 'Bungkus baris panjang',
        active: s.wrap,
        onTap: () => _item.update(s.copyWith(wrap: !s.wrap)),
      ),
      _Toggle(
        key: const Key('kube.log.previous'),
        icon: Icons.history_rounded,
        tooltip: 'Log sebelum container terakhir dimulai ulang',
        active: _item.previous,
        onTap: () => _item.previous = !_item.previous,
      ),
      _tail(s),
      const _Gap(),
      _copyMenu(),
      _sourcesButton(meta),
    ];
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 5, 8, 5),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      child: LayoutBuilder(
        builder: (context, c) {
          if (c.maxWidth < 660) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                filter,
                const SizedBox(height: 4),
                SizedBox(
                  height: 28,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    children: tools,
                  ),
                ),
              ],
            );
          }
          return Row(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 420),
                    child: filter,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              ...tools,
            ],
          );
        },
      ),
    );
  }

  Widget _tail(LogSettings s) => PopupMenuButton<int>(
    key: const Key('kube.log.tail'),
    tooltip: 'Baris terakhir yang diambil per container',
    initialValue: s.tailLines,
    position: PopupMenuPosition.under,
    onSelected: (v) => _item.update(_item.settings.copyWith(tailLines: v)),
    itemBuilder: (_) => [
      for (final n in LogSettings.tailChoices)
        PopupMenuItem(
          value: n,
          height: 34,
          child: Text(
            '${logCount(n)} baris terakhir',
            style: TextStyle(color: AppTheme.textPrimary, fontSize: 12.5),
          ),
        ),
    ],
    child: _MenuLabel('${logCount(s.tailLines)} baris'),
  );

  Widget _copyMenu() => PopupMenuButton<bool>(
    key: const Key('kube.log.copy'),
    tooltip: 'Salin',
    position: PopupMenuPosition.under,
    onSelected: (picked) =>
        unawaited(picked ? _copySelection() : _copy(_item.lines)),
    itemBuilder: (_) {
      final picked = _item.selection.length;
      final lost = _item.lostSelection;
      PopupMenuItem<bool> entry(bool value, String label, bool enabled) =>
          PopupMenuItem(
            value: value,
            height: 34,
            enabled: enabled,
            child: Text(
              label,
              style: TextStyle(
                color: enabled ? AppTheme.textPrimary : AppTheme.textFaint,
                fontSize: 12.5,
              ),
            ),
          );
      return [
        entry(
          true,
          picked == 0 && lost > 0
              ? 'Baris terpilih sudah dibuang (${logCount(lost)})'
              : picked == 0
              ? 'Belum ada baris terpilih (klik barisnya)'
              : 'Salin ${logCount(picked)} baris terpilih   ⌘C',
          picked > 0,
        ),
        entry(
          false,
          'Salin semua yang tampil (${logCount(_item.lines.length)} baris)',
          _item.lines.isNotEmpty,
        ),
      ];
    },
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
      child: Icon(
        Icons.content_copy_rounded,
        size: 15,
        color: AppTheme.textMuted,
      ),
    ),
  );

  Widget _sourcesButton(LogMeta meta) => _Toggle(
    key: const Key('kube.log.sources'),
    icon: meta.failed > 0 ? Icons.error_outline_rounded : Icons.layers_outlined,
    iconColor: meta.failed > 0 ? AppTheme.danger : null,
    text: 'Sumber ${meta.sources}',
    tooltip: meta.failed > 0
        ? '${meta.failed} sumber gagal dibaca. Lihat alasannya.'
        : 'Pod dan container yang dibaca',
    active: _panel,
    onTap: () => setState(() => _panel = !_panel),
  );

  // --- Pemberitahuan ---------------------------------------------------------

  Widget _notices() {
    final meta = _item.meta.value;
    final f = meta.failure;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (f != null)
          _Notice(
            icon: f.kind == KubeFailureKind.forbidden
                ? Icons.lock_outline_rounded
                : Icons.error_outline_rounded,
            color: AppTheme.danger,
            text: f.full,
            action: 'Coba lagi',
            onAction: _item.log.retry,
          )
        else if (meta.offline)
          _Notice(
            icon: Icons.link_off_rounded,
            color: AppTheme.warning,
            text:
                'Cluster sedang terputus. Log berlanjut sendiri setelah '
                'tersambung lagi.',
          ),
        if (meta.paused)
          _Notice(
            icon: Icons.pause_rounded,
            color: AppTheme.info,
            text: 'Dijeda. Baris baru diambil setelah dilanjutkan.',
            action: 'Lanjutkan',
            onAction: _item.togglePause,
          ),
        if (_item.previous)
          _Notice(
            icon: Icons.history_rounded,
            color: AppTheme.info,
            text: 'Log sebelum container terakhir dimulai ulang.',
            action: 'Log sekarang',
            onAction: () => _item.previous = false,
          ),
        if (meta.filterError != null)
          _Notice(
            key: const Key('kube.log.filterError'),
            icon: Icons.filter_alt_off_outlined,
            color: AppTheme.warning,
            text: '${meta.filterError} Semua baris ditampilkan.',
          ),
      ],
    );
  }

  // --- Isi -------------------------------------------------------------------

  Widget _body() => ListenableBuilder(
    listenable: Listenable.merge([_item.visible, _item.meta]),
    builder: (_, _) {
      // Daftar hanya dilepas saat kosong; selain itu ia mengurus dirinya.
      if (_item.lines.isNotEmpty) return LogList(key: _list, item: _item);
      return ListenableBuilder(
        listenable: Listenable.merge([_item, _item.counts, _item.sources]),
        builder: (_, _) => _empty(),
      );
    },
  );

  Widget _empty() {
    final meta = _item.meta.value;
    final counts = _item.counts.value;
    final infos = _item.sources.value;
    var busy = false;
    final String text;
    if (meta.loading) {
      busy = !meta.offline;
      text = meta.offline ? 'Belum ada log.' : 'Mencari pod…';
    } else if (meta.failure != null && infos.isEmpty) {
      text = 'Log tidak bisa dibaca.';
    } else if (infos.isEmpty) {
      text = 'Belum ada pod. Log muncul sendiri begitu pod-nya dibuat.';
    } else if (infos.every((i) => _item.isHidden(i.source))) {
      text = 'Semua sumber disembunyikan. Tampilkan lagi lewat "Sumber".';
    } else if (counts.scanning) {
      busy = true;
      text = 'Masih menyaring. Belum ada baris yang cocok sejauh ini.';
    } else if (counts.total > 0) {
      text = 'Tidak ada baris yang cocok dari ${logCount(counts.total)} baris.';
    } else {
      // Alasan yang sama cukup sekali, dengan asalnya bila tidak semua.
      final by = <String, List<LogSource>>{};
      for (final i in infos) {
        if (i.reason case final r?) (by[r] ??= []).add(i.source);
      }
      final why = [
        for (final MapEntry(key: reason, value: from) in by.entries)
          from.length == infos.length
              ? reason
              : from.length == 1
              ? '${LogDockItem.nameOf(from.single)}: $reason'
              : '${from.length} sumber: $reason',
      ];
      busy = infos.any((i) => i.state == LogSourceState.connecting);
      text = why.isNotEmpty
          ? [
              ...why.take(3),
              if (why.length > 3) 'Selengkapnya di "Sumber".',
            ].join('\n')
          : busy
          ? 'Membuka log…'
          : 'Belum ada baris log.';
    }
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (busy) ...[
              SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: AppTheme.accent,
                ),
              ),
              const SizedBox(width: 10),
            ],
            Flexible(
              child: Text(
                text,
                textAlign: TextAlign.center,
                style: TextStyle(color: AppTheme.textMuted, fontSize: 13),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // --- Keterangan ------------------------------------------------------------

  Widget _status() {
    final c = _item.counts.value;
    final meta = _item.meta.value;
    final picked = _item.selection;
    final lost = _item.lostSelection;
    final filtered = c.shown != c.total;
    final parts = [
      filtered
          ? '${logCount(c.shown)} dari ${logCount(c.total)} baris'
          : '${logCount(c.total)} baris',
      if (c.dropped > 0) '${logCount(c.dropped)} baris lama dibuang',
      if (meta.omitted > 0)
        '${logCount(meta.omitted)} sumber lain tidak ditampilkan '
            '(paling banyak $kMaxLogSources)',
      if (picked.length == 1)
        'Terpilih: ${LogDockItem.nameOf(picked.first.source)}'
      else if (picked.isNotEmpty)
        '${logCount(picked.length)} baris terpilih',
      if (lost > 0) '${logCount(lost)} terpilih sudah dibuang',
    ];
    final text = parts.join('   ·   ');
    return Container(
      key: const Key('kube.log.status'),
      height: 22,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: AppTheme.surface,
        border: Border(top: BorderSide(color: AppTheme.border)),
      ),
      child: Row(
        children: [
          if (c.scanning) ...[
            SizedBox(
              width: 10,
              height: 10,
              child: CircularProgressIndicator(
                strokeWidth: 1.5,
                color: AppTheme.warning,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              'Masih menyaring, hasil belum lengkap',
              maxLines: 1,
              style: TextStyle(
                color: readableColor(AppTheme.warning, [
                  AppTheme.surface,
                ], AppTheme.current),
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 12),
          ],
          Expanded(
            child: Tooltip(
              message: text,
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: AppTheme.textMuted, fontSize: 11.5),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Gap extends StatelessWidget {
  const _Gap();
  @override
  Widget build(BuildContext context) => Container(
    width: 1,
    height: 16,
    margin: const EdgeInsets.symmetric(horizontal: 5),
    color: AppTheme.border,
  );
}

class _MenuLabel extends StatelessWidget {
  const _MenuLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(7, 6, 2, 6),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(text, style: TextStyle(color: AppTheme.textMuted, fontSize: 12)),
        Icon(
          Icons.arrow_drop_down_rounded,
          size: 16,
          color: AppTheme.textMuted,
        ),
      ],
    ),
  );
}

/// Sakelar kecil di bilah alat, berikon dan/atau berteks.
class _Toggle extends StatelessWidget {
  const _Toggle({
    super.key,
    this.icon,
    this.iconColor,
    this.text,
    required this.tooltip,
    required this.active,
    required this.onTap,
  });

  final IconData? icon;
  final Color? iconColor;
  final String? text;
  final String tooltip;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = active ? AppTheme.accent : AppTheme.textMuted;
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        toggled: active,
        child: Material(
          color: active ? AppTheme.accentSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(AppTheme.rSm - 2),
          child: InkWell(
            borderRadius: BorderRadius.circular(AppTheme.rSm - 2),
            onTap: onTap,
            child: Container(
              height: 26,
              constraints: const BoxConstraints(minWidth: 28),
              padding: EdgeInsets.symmetric(horizontal: text == null ? 0 : 7),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (icon != null)
                    Icon(icon, size: 15, color: iconColor ?? color),
                  if (icon != null && text != null) const SizedBox(width: 5),
                  if (text != null)
                    Text(
                      text!,
                      style: TextStyle(
                        color: color,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({
    super.key,
    required this.icon,
    required this.color,
    required this.text,
    this.action,
    this.onAction,
  });

  final IconData icon;
  final Color color;
  final String text;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) => Container(
    height: 28,
    padding: const EdgeInsets.symmetric(horizontal: 12),
    color: color.withValues(alpha: 0.10),
    child: Row(
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: 8),
        Expanded(
          child: Tooltip(
            message: text,
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: AppTheme.textPrimary, fontSize: 12),
            ),
          ),
        ),
        if (onAction != null) ...[
          const SizedBox(width: 8),
          SizedBox(
            height: 22,
            child: KubeInlineButton(
              label: action!,
              color: color,
              onTap: onAction!,
            ),
          ),
        ],
      ],
    ),
  );
}
