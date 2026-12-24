// Dock bawah tab cluster: wadah umum bertab untuk log, shell, port-forward,
// dan terminal kubectl. Dock tidak tahu jenis isinya; semua lewat [DockItem].
//
// [DockController] dimiliki tab cluster (bukan widget), jadi isinya bertahan
// saat tab dipindah panel atau cluster menyambung ulang, dan semuanya dibuang
// saat tab ditutup.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import '../workspace/workspace_shortcuts.dart' show kDockSwitchShortcut;
import 'resource_summary.dart' show kubeToast;

/// Satu tab di dock.
///
/// Hanya item yang aktif yang digambar, jadi keadaan yang harus bertahan
/// (gulir, isi kolom, terminal) disimpan di item, bukan di State widget-nya.
abstract class DockItem {
  /// Nama di tab, lengkap (dock memotongnya sendiri).
  String get title;
  IconData get icon;

  /// Tandai merah, mis. shell di cluster Produksi.
  bool get danger;

  /// Berbunyi saat [title], [icon], [danger], atau [needsCloseConfirm]
  /// berubah; bukan saat isinya berubah.
  Listenable get changes;

  /// Menutupnya menghentikan sesuatu yang masih berjalan: tanya dulu.
  bool get needsCloseConfirm;

  /// Yang terjadi pada isinya bila ditutup sekarang, sejujurnya; tampil di
  /// konfirmasi. Hanya dipakai bila [needsCloseConfirm].
  String get closeWarning;

  /// Simpul fokus isinya (terminal, daftar log, ...). Dock memberinya fokus
  /// saat bagian mana pun dari dock diklik. Dibuang oleh item.
  FocusNode get focusNode;

  /// Isi tab. Dipanggil saat item ditampilkan, bukan tiap dock digambar;
  /// pembaruan isi diurus widget-nya sendiri. Ambil fokus saat dipasang.
  Widget build(BuildContext context);

  /// Dipanggil tepat sekali, oleh [DockController].
  void dispose();
}

class DockController extends ChangeNotifier {
  final _items = <DockItem>[];
  List<DockItem> get items => List.unmodifiable(_items);

  DockItem? get active => _active;
  DockItem? _active;
  set active(DockItem? i) {
    if (i == null || identical(i, _active) || !_items.contains(i)) return;
    _active = i;
    _quiet = null;
    notifyListeners();
  }

  /// Menutupi seluruh tab cluster.
  bool get maximized => _maximized;
  bool _maximized = false;
  set maximized(bool v) {
    if (v == _maximized || _disposed) return;
    _maximized = v;
    notifyListeners();
  }

  /// Tinggi pilihan pengguna; null = bawaan.
  double? get height => _height;
  double? _height;
  set height(double? v) {
    if (v == _height || _disposed) return;
    _height = v;
    notifyListeners();
  }

  /// Tab cluster lama tersembunyi. Item yang hanya memantau (log) melepas
  /// koneksinya; shell dan port-forward mengabaikannya.
  ValueListenable<bool> get suspended => _suspended;
  final _suspended = ValueNotifier(false);
  void suspend(bool v) {
    if (!_disposed) _suspended.value = v;
  }

  /// Simpul di atas semua isi dock.
  final focusNode = FocusNode(
    debugLabel: 'kube-dock',
    canRequestFocus: false,
    skipTraversal: true,
  );

  /// Papan ketik sedang milik isi dock: pintasan tabel tidak berlaku.
  bool get hasFocus => focusNode.hasFocus;

  bool get disposed => _disposed;
  bool _disposed = false;

  /// Konfirmasi tutup sedang tampil.
  bool _asking = false;

  /// Tampilkan [i], ditambahkan bila belum ada. Sesudah dock dibuang, [i]
  /// langsung dibuang.
  void open(DockItem i) {
    if (_disposed) return i.dispose();
    if (!_items.contains(i)) _items.add(i);
    _active = i;
    _quiet = null;
    notifyListeners();
  }

  /// Tampil tanpa diminta pengguna: [claimDockFocus] pertama dari tampilannya
  /// diabaikan.
  DockItem? _quiet;

  /// Tambahkan [i] tanpa memindahkan pengguna dari item yang sedang dilihat
  /// atau dari tempatnya mengetik.
  void add(DockItem i) {
    if (_disposed) return i.dispose();
    if (_items.contains(i)) return;
    _items.add(i);
    _active ??= _quiet = i;
    notifyListeners();
  }

  /// Tutup dan buang [i] TANPA bertanya; tombol tutup di layar memakai
  /// [confirmCloseDockItem].
  void close(DockItem i) {
    final at = _items.indexOf(i);
    if (at < 0) return;
    _items.removeAt(at);
    if (identical(_active, i)) {
      _active = _items.isEmpty ? null : _items[math.min(at, _items.length - 1)];
    }
    if (_items.isEmpty) _maximized = false;
    notifyListeners();
    i.dispose();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    final items = List.of(_items);
    _items.clear();
    _active = null;
    for (final i in items) {
      i.dispose();
    }
    _suspended.dispose();
    super.dispose();
    focusNode.dispose();
  }
}

/// Tempat pengguna saat meminta sesuatu yang baru jadi setelah menunggu
/// server. Buat tepat saat diminta, sebelum menunggu apa pun.
///
/// Bila ia sudah pindah, ketikannya milik tempatnya yang baru: sisa ketikan
/// berikut Enter tidak boleh sampai ke shell yang baru terbuka.
class DockRequest {
  DockRequest(this._dock)
    : _active = _dock.active,
      _focus = FocusManager.instance.primaryFocus;

  final DockController _dock;
  final DockItem? _active;
  final FocusNode? _focus;

  bool get _moved {
    final now = FocusManager.instance.primaryFocus;
    return !identical(_dock.active, _active) ||
        // Lingkup atau null: tidak ada yang menerima ketikan.
        !(now == null || now is FocusScopeNode || identical(now, _focus));
  }

  /// Tampilkan [i] dan beri fokus; bila pengguna sudah pindah, hanya
  /// tambahkan dan katakan. [context]: di dalam tab cluster.
  void show(BuildContext context, DockItem i) {
    if (_moved) {
      _dock.add(i);
      if (!_dock.disposed && context.mounted && !identical(_dock.active, i)) {
        kubeToast(context, 'Siap di dock: ${i.title}');
      }
      return;
    }
    _dock.open(i);
    claimDockFocus(context, i);
  }
}

/// Beri fokus ke isi [item], kecuali tab cluster-nya tersembunyi atau ada
/// dialog di atasnya: ketikannya milik dialog itu, mis. pertanyaan host key
/// dari tab SSH yang sedang menyambung. [context]: di dalam tab cluster.
void claimDockFocus(BuildContext context, DockItem item) {
  if (!context.mounted) return;
  final dock = context.findAncestorWidgetOfExactType<ClusterDock>()?.controller;
  if (dock != null && identical(dock._quiet, item)) {
    dock._quiet = null;
    return;
  }
  if (!Visibility.of(context)) return;
  if (ModalRoute.isCurrentOf(context) ?? true) item.focusNode.requestFocus();
}

/// Tutup [item], sesudah konfirmasi bila [DockItem.needsCloseConfirm].
Future<void> confirmCloseDockItem(
  BuildContext context,
  DockController dock,
  DockItem item,
) async {
  final ok = await confirmEndDockItems(
    context,
    dock,
    items: [item],
    title: 'Tutup "${item.title}"?',
    action: 'Tutup',
  );
  if (ok) dock.close(item); // mungkin sudah ditutup selagi dialog terbuka
}

/// Satu pertanyaan untuk semua [items] (bawaan: seluruh isi [dock]) yang
/// [DockItem.needsCloseConfirm], sebelum tindakan yang mengakhirinya. true =
/// lanjutkan; tanpa bertanya bila tidak ada yang perlu ditanyakan.
///
/// [where]: yang benar-benar diakhiri tindakan itu. [note]: keterangan
/// tambahan, bila pertanyaannya jadi tampil. [warning] menggantikan
/// [DockItem.closeWarning] bila tindakannya bukan menutup item itu.
/// [running]: yang berjalan di luar dock (mis. aksi pengubah), sebagai
/// `(judul, peringatan)`; ikut ditanyakan walau dock-nya kosong.
Future<bool> confirmEndDockItems(
  BuildContext context,
  DockController dock, {
  required String title,
  required String action,
  List<DockItem>? items,
  bool Function(DockItem item)? where,
  String? note,
  String Function(DockItem item)? warning,
  List<(String, String)> running = const [],
}) async {
  final live = [
    for (final i in items ?? dock.items)
      if (i.needsCloseConfirm && (where?.call(i) ?? true)) i,
  ];
  if (live.isEmpty && running.isEmpty) return true;
  if (dock._asking) return false; // ditekan dua kali
  dock._asking = true;
  final danger = running.isNotEmpty || live.any((i) => i.danger);
  TextStyle muted() => TextStyle(color: AppTheme.textMuted, fontSize: 13);
  try {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(
          title,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: AppTheme.textPrimary, fontSize: 16),
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (items == null) ...[
                Text('Masih berjalan di tab ini:', style: muted()),
                const SizedBox(height: 6),
                for (final t in [
                  for (final (t, _) in running) t,
                  for (final i in live) i.title,
                ])
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      '•  $t',
                      style: TextStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 13,
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
              ],
              // Beberapa shell cukup satu penjelasan.
              for (final (n, w) in {
                for (final (_, w) in running) w,
                for (final i in live) warning?.call(i) ?? i.closeWarning,
              }.indexed) ...[
                if (n > 0) const SizedBox(height: 8),
                Text(w, style: muted()),
              ],
              if (note != null) ...[
                const SizedBox(height: 8),
                Text(note, style: muted()),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            style: withFocusRing(const ButtonStyle()),
            child: Text('Batal', style: TextStyle(color: AppTheme.textMuted)),
          ),
          FilledButton(
            key: const Key('kube.dock.confirmClose'),
            onPressed: () => Navigator.pop(context, true),
            style: withFocusRing(
              FilledButton.styleFrom(
                backgroundColor: danger ? AppTheme.danger : AppTheme.accent,
                foregroundColor: AppTheme.onAccent,
              ),
            ),
            child: Text(action),
          ),
        ],
      ),
    );
    return ok == true;
  } finally {
    dock._asking = false;
  }
}

const _headerHeight = 34.0;
const _minHeight = 160.0;

/// Sisa minimum untuk isi tab cluster di atas dock.
const _minRest = 130.0;

/// [child] dengan dock [controller] di bawahnya. Tanpa item, dock tidak
/// memakan tempat.
class ClusterDock extends StatefulWidget {
  const ClusterDock({
    super.key,
    required this.controller,
    required this.child,
    this.mainFocus,
  });

  final DockController controller;
  final Widget child;

  /// Penerima fokus di [child] (tabel) saat meninggalkan dock: Esc, atau item
  /// terakhir ditutup. Bila sedang tidak terpasang atau tertutup, fokus ke
  /// [child] sendiri, jadi dock selalu bisa ditinggalkan.
  final FocusNode? mainFocus;

  @override
  State<ClusterDock> createState() => _ClusterDockState();
}

class _ClusterDockState extends State<ClusterDock> {
  DockController get _dock => widget.controller;

  /// Widget isi item aktif. Instans yang sama dipakai ulang, supaya dock atau
  /// tabel yang digambar ulang tidak ikut menggambar ulang isi item.
  DockItem? _bodyOf;
  Widget? _body;

  Widget _bodyFor(DockItem item) {
    if (!identical(item, _bodyOf)) {
      _bodyOf = item;
      _body = RepaintBoundary(
        key: ObjectKey(item),
        child: Builder(
          builder: (context) {
            Theme.of(context); // warna AppTheme ikut tema
            return item.build(context);
          },
        ),
      );
    }
    return _body!;
  }

  final _content = FocusNode(debugLabel: 'kube-content', skipTraversal: true);

  void _leave() {
    final main = widget.mainFocus;
    // Meminta fokus untuk simpul yang tidak terpasang hanya menundanya, lalu
    // merebut fokus entah kapan.
    final ready =
        main != null && main.enclosingScope != null && main.canRequestFocus;
    (ready ? main : _content).requestFocus();
  }

  @override
  void initState() {
    super.initState();
    _dock.addListener(_onDock);
  }

  @override
  void didUpdateWidget(ClusterDock old) {
    super.didUpdateWidget(old);
    if (identical(old.controller, widget.controller)) return;
    old.controller.removeListener(_onDock);
    _dock.addListener(_onDock);
  }

  @override
  void dispose() {
    _dock.removeListener(_onDock);
    _content.dispose();
    super.dispose();
  }

  void _onDock() {
    final leaving = _dock.items.isEmpty && _dock.hasFocus;
    setState(() {
      if (_dock.active == null) _bodyOf = _body = null;
    });
    if (!leaving) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _leave();
    });
  }

  /// Seperti [_leave], juga selagi dock menutupi seluruh tab.
  void _leaveDock() {
    if (!_dock.maximized) return _leave();
    _dock.maximized = false;
    // Tabelnya baru bisa difokus setelah tampil lagi.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _leave();
    });
  }

  /// ⌘J: berpindah antara dock dan tabel. Esc tidak cukup, karena terminal
  /// memakainya sendiri; shell tidak pernah menerima tombol ⌘.
  static bool _isSwitch(KeyEvent e) {
    final kb = HardwareKeyboard.instance;
    return e is KeyDownEvent &&
        e.logicalKey == LogicalKeyboardKey.keyJ &&
        kb.isMetaPressed &&
        !kb.isControlPressed &&
        !kb.isAltPressed &&
        !kb.isShiftPressed;
  }

  KeyEventResult _onContentKey(FocusNode _, KeyEvent e) {
    final item = _dock.active;
    if (item == null || !_isSwitch(e)) return KeyEventResult.ignored;
    item.focusNode.requestFocus();
    return KeyEventResult.handled;
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (_isSwitch(e)) {
      _leaveDock();
      return KeyEventResult.handled;
    }
    if (e is! KeyDownEvent || e.logicalKey != LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    // Isi dock tidak memakai Esc ini.
    if (_dock.maximized) {
      _dock.maximized = false;
    } else {
      _leave();
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, c) {
      final item = _dock.active;
      final max = _dock.maximized && item != null;
      final full = c.maxHeight;
      final low = math.min(_minHeight, full * 0.6);
      final top = math.max(low, full - _minRest);
      final height = item == null
          ? 0.0
          : max
          ? full
          : (_dock.height ?? (full * 0.5).clamp(240.0, 360.0)).clamp(low, top);
      // Susunan tetap dengan atau tanpa dock, agar tabel mempertahankan
      // gulir dan fokusnya.
      return Stack(
        children: [
          Positioned.fill(
            bottom: max ? 0 : height,
            child: Offstage(
              offstage: max,
              child: ExcludeFocus(
                excluding: max,
                child: Focus(
                  focusNode: _content,
                  onKeyEvent: _onContentKey,
                  child: widget.child,
                ),
              ),
            ),
          ),
          if (item != null)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: height,
              child: _panel(item, height, max),
            ),
        ],
      );
    },
  );

  void _claimFocus(DockItem item) {
    if (!_dock.hasFocus) item.focusNode.requestFocus();
  }

  Widget _panel(DockItem item, double height, bool max) => Focus(
    focusNode: _dock.focusNode,
    onKeyEvent: _onKey,
    // Tombol tidak mengambil fokus saat diklik; tanpa ini Esc sesudahnya
    // masih milik tabel. Kolom teks yang diklik mengambilnya sendiri.
    child: Listener(
      onPointerDown: (_) => _claimFocus(item),
      // Kolom teks melepas fokusnya saat tombol di luarnya ditekan.
      onPointerUp: (_) => _claimFocus(item),
      child: Container(
        key: const Key('kube.dock'),
        decoration: BoxDecoration(
          color: AppTheme.bg,
          border: Border(
            top: max ? BorderSide.none : BorderSide(color: AppTheme.borderStrong),
          ),
        ),
        child: Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _header(max),
                Expanded(child: _bodyFor(item)),
              ],
            ),
            if (!max)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                height: 6,
                child: MouseRegion(
                  cursor: SystemMouseCursors.resizeUpDown,
                  child: GestureDetector(
                    key: const Key('kube.dock.resize'),
                    behavior: HitTestBehavior.opaque,
                    onVerticalDragStart: (_) => _dock.height = height,
                    onVerticalDragUpdate: (d) => _drag(d.delta.dy),
                  ),
                ),
              ),
          ],
        ),
      ),
    ),
  );

  void _drag(double dy) {
    final full = (context.findRenderObject()! as RenderBox).size.height;
    final low = math.min(_minHeight, full * 0.6);
    _dock.height = ((_dock.height ?? low) - dy).clamp(
      low,
      math.max(low, full - _minRest),
    );
  }

  Widget _header(bool max) => Container(
    height: _headerHeight,
    decoration: BoxDecoration(
      color: AppTheme.surface,
      border: Border(bottom: BorderSide(color: AppTheme.border)),
    ),
    child: Row(
      children: [
        Expanded(
          // Bukan ListView: tab aktif yang jauh di luar layar pun harus ada
          // supaya bisa digulir ke sana.
          child: LayoutBuilder(
            builder: (_, box) => SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.only(left: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final i in _dock.items)
                    _DockTab(
                      key: ObjectKey(i),
                      item: i,
                      selected: identical(i, _dock.active),
                      room: box.maxWidth,
                      onTap: () => _dock.active = i,
                      onClose: () =>
                          unawaited(confirmCloseDockItem(context, _dock, i)),
                    ),
                ],
              ),
            ),
          ),
        ),
        Tooltip(
          message:
              'Pindahkan ketikan dari dock ke tabel. Tekan '
              '$kDockSwitchShortcut lagi untuk '
              'kembali ke dock.',
          child: InkWell(
            key: const Key('kube.dock.leave'),
            canRequestFocus: false,
            borderRadius: BorderRadius.circular(AppTheme.rSm),
            onTap: _leaveDock,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              child: Text(
                '$kDockSwitchShortcut ke tabel',
                style: TextStyle(color: AppTheme.textMuted, fontSize: 11.5),
              ),
            ),
          ),
        ),
        GhostIconButton(
          key: const Key('kube.dock.maximize'),
          icon: max
              ? Icons.close_fullscreen_rounded
              : Icons.open_in_full_rounded,
          size: 15,
          tooltip: max ? 'Kembalikan ukuran (Esc)' : 'Penuhi tab',
          onTap: () => _dock.maximized = !_dock.maximized,
        ),
        const SizedBox(width: 4),
      ],
    ),
  );
}

class _DockTab extends StatefulWidget {
  const _DockTab({
    super.key,
    required this.item,
    required this.selected,
    required this.room,
    required this.onTap,
    required this.onClose,
  });

  final DockItem item;
  final bool selected;

  /// Lebar yang tersedia untuk semua tab.
  final double room;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  State<_DockTab> createState() => _DockTabState();
}

class _DockTabState extends State<_DockTab> {
  late var _title = widget.item.title;

  @override
  void initState() {
    super.initState();
    widget.item.changes.addListener(_onItem);
    _reveal();
  }

  @override
  void didUpdateWidget(_DockTab old) {
    super.didUpdateWidget(old);
    if (!old.selected || widget.room != old.room) _reveal();
  }

  @override
  void dispose() {
    widget.item.changes.removeListener(_onItem);
    super.dispose();
  }

  // Hanya saat judulnya berubah: gulir tangan pengguna tidak diganggu.
  void _onItem() {
    if (widget.item.title == _title) return;
    _title = widget.item.title;
    _reveal();
  }

  /// Gulir supaya tab aktif tampak utuh, termasuk tombol tutupnya; juga saat
  /// judulnya memanjang atau jendelanya menyempit.
  void _reveal() {
    if (!widget.selected) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.selected) return;
      for (final policy in const [
        ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      ]) {
        unawaited(Scrollable.ensureVisible(context, alignmentPolicy: policy));
      }
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.item.changes,
    builder: (context, _) {
      final _DockTab(:item, :selected, :onTap, :onClose) = widget;
      final danger = item.danger;
      final color = danger
          ? AppTheme.danger
          : selected
          ? AppTheme.accent
          : Colors.transparent;
      final text = danger
          ? AppTheme.danger
          : selected
          ? AppTheme.textPrimary
          : AppTheme.textMuted;
      return Material(
        color: danger && selected
            ? AppTheme.danger.withValues(alpha: 0.10)
            : Colors.transparent,
        child: InkWell(
          canRequestFocus: false,
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 260),
            padding: const EdgeInsets.only(left: 10),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  width: 2,
                  color: selected ? color : Colors.transparent,
                ),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(item.icon, size: 14, color: text),
                if (danger) ...[
                  const SizedBox(width: 4),
                  Icon(
                    Icons.warning_amber_rounded,
                    size: 13,
                    color: AppTheme.danger,
                  ),
                ],
                const SizedBox(width: 6),
                Flexible(
                  child: Tooltip(
                    message: item.title,
                    child: Text(
                      item.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: text,
                        fontSize: 12.5,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w400,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                Tooltip(
                  message: 'Tutup ${item.title}',
                  child: InkResponse(
                    canRequestFocus: false,
                    radius: 12,
                    onTap: onClose,
                    child: Padding(
                      padding: const EdgeInsets.all(5),
                      child: Icon(
                        Icons.close_rounded,
                        size: 13,
                        color: AppTheme.textMuted,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
              ],
            ),
          ),
        ),
      );
    },
  );
}
