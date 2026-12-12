// Daftar port-forward satu tab cluster di dock: alamat lokal, tujuan, keadaan,
// koneksi, galat, dan tindakannya. Isi koneksi tidak pernah sampai ke sini.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/kube_access.dart';
import '../../kube/port_forwarder.dart';
import '../../kube/protection.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import 'cluster_dock.dart';
import 'kube_action_button.dart';
import 'kubectl_tag.dart';
import 'log_list.dart' show readableColor, shortenMiddle;
import 'resource_summary.dart' show kubeToast;
import 'server_text.dart' show plainServerText;

const kForwardIcon = Icons.swap_horiz_rounded;

/// Port ini kemungkinan bicara https? Menurut [name]-nya; bila tidak
/// mengatakan apa-apa, menurut nomor-nomornya ([ports]).
bool guessHttps(String? name, List<int?> ports) {
  final words = (name ?? '').toLowerCase().split(RegExp('[^a-z0-9]+'));
  if (words.any(const {'https', 'tls', 'ssl'}.contains)) return true;
  if (words.any(const {'http', 'http2', 'h2c'}.contains)) return false;
  return ports.any((p) => p == 443 || p == 8443);
}

/// Jumlah port-forward yang belum berhenti; hanya memberi tahu bila berubah.
class ActiveForwards extends ValueNotifier<int> {
  ActiveForwards(this._manager) : super(_count(_manager)) {
    _manager.addListener(_sync);
  }

  final KubeForwardManager _manager;

  static int _count(KubeForwardManager m) =>
      m.forwards.where((f) => f.state != ForwardState.stopped).length;

  void _sync() => value = _count(_manager);

  @override
  void dispose() {
    _manager.removeListener(_sync);
    super.dispose();
  }
}

/// Satu-satunya tab "Port-forward" di dock sebuah cluster. Menutupnya
/// menghentikan semua isinya.
class ForwardDockItem extends ChangeNotifier implements DockItem {
  ForwardDockItem({
    required this.manager,
    required this.access,
    required this.cluster,
    required this.openUrl,
    required this._onReopen,
  }) {
    _shown = _header();
    manager.addListener(_sync);
    access.addListener(_sync);
  }

  final KubeForwardManager manager;
  final KubeAccess access;
  final String Function() cluster;
  final Future<void> Function(String url) openUrl;
  final void Function(BuildContext context, KubeForward stopped) _onReopen;

  late (bool, int, int, bool) _shown;
  bool _disposed = false;

  List<KubeForward> get _open => [
    for (final f in manager.forwards)
      if (f.state != ForwardState.stopped) f,
  ];

  int get _errors => _open.where((f) => f.lastError != null).length;

  /// Yang berhenti sendiri dan belum sempat dilihat di daftarnya.
  int get _unseen => manager.forwards
      .where((f) => f.state == ForwardState.stopped && !_seen.contains(f))
      .length;

  final _seen = <KubeForward>{};

  /// Daftarnya sedang tampil, jadi yang berhenti langsung terlihat.
  bool _viewing = false;
  set viewing(bool v) {
    _viewing = v;
    _sync();
  }

  (bool, int, int, bool) _header() =>
      (needsCloseConfirm, _errors, _unseen, danger);

  /// Koneksi yang datang dan pergi tidak mengubah tab dock-nya.
  void _sync() {
    if (_disposed) return;
    final all = manager.forwards;
    _seen.retainWhere(all.contains);
    if (_viewing) {
      _seen.addAll(all.where((f) => f.state == ForwardState.stopped));
    }
    final now = _header();
    if (now == _shown) return;
    _shown = now;
    notifyListeners();
  }

  /// Baris yang dipilih papan ketik; yang pertama bila pilihannya sudah tidak
  /// ada.
  KubeForward? get selected {
    final all = manager.forwards;
    return all.contains(_selected) ? _selected : all.firstOrNull;
  }

  KubeForward? _selected;

  /// Pilih [f] dan gulir ke sana.
  void select(KubeForward f) {
    _selected = f;
    reveal.value++;
  }

  final reveal = ValueNotifier(0);

  /// Skema untuk "Buka di browser": pilihan pengguna, atau tebakan.
  final _https = Expando<bool>();
  bool https(KubeForward f) => _https[f] ??= guessHttps(f.target.portName, [
    f.target.port.number,
    f.podPort ?? f.target.podPort,
  ]);
  void setHttps(KubeForward f, {required bool to}) {
    _https[f] = to;
    schemes.value++;
  }

  final schemes = ValueNotifier(0);

  void reopen(BuildContext context, KubeForward f) => _onReopen(context, f);

  /// Hentikan dan hapus dari daftar; pilihannya pindah ke tetangganya.
  void stop(KubeForward f) {
    final all = manager.forwards;
    final at = all.indexOf(f);
    if (at >= 0 && identical(f, selected) && all.length > 1) {
      _selected = all[at + 1 < all.length ? at + 1 : at - 1];
    }
    unawaited(manager.stop(f));
  }

  // --- DockItem ---------------------------------------------------------------

  @override
  String get title {
    final news = [
      if (_errors > 0) '$_errors galat',
      if (_unseen > 0) '$_unseen berhenti',
    ];
    return news.isEmpty ? 'Port-forward' : 'Port-forward (${news.join(', ')})';
  }

  @override
  IconData get icon =>
      _errors + _unseen == 0 ? kForwardIcon : Icons.error_outline_rounded;
  @override
  bool get danger => access.production;
  @override
  bool get needsCloseConfirm => _open.isNotEmpty;
  @override
  String get closeWarning {
    const max = 4;
    final open = _open;
    final names = [
      for (final f in open.take(max)) 'localhost:${f.localPort}',
      if (open.length > max) '${open.length - max} lainnya',
    ];
    return 'Port-forward di ${names.join(', ')} dihentikan. Koneksi program '
        'di Mac ini yang sedang memakainya langsung terputus.';
  }

  @override
  Listenable get changes => this;
  @override
  final focusNode = FocusNode(debugLabel: 'kube-forward');

  @override
  Widget build(BuildContext context) => ForwardView(item: this);

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    manager.removeListener(_sync);
    access.removeListener(_sync);
    for (final f in manager.forwards) {
      unawaited(manager.stop(f));
    }
    reveal.dispose();
    schemes.dispose();
    focusNode.dispose();
    super.dispose();
  }
}

class ForwardView extends StatefulWidget {
  const ForwardView({super.key, required this.item});

  final ForwardDockItem item;

  @override
  State<ForwardView> createState() => _ForwardViewState();
}

class _ForwardViewState extends State<ForwardView> {
  ForwardDockItem get _item => widget.item;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _item.reveal.addListener(_onReveal);
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _reveal();
      claimDockFocus(context, _item);
    });
  }

  @override
  void dispose() {
    _item.reveal.removeListener(_onReveal);
    _item.viewing = false;
    _scroll.dispose();
    super.dispose();
  }

  void _onReveal() {
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (mounted) _reveal();
    });
  }

  void _reveal() {
    final f = _item.selected;
    final c = f == null ? null : GlobalObjectKey(f).currentContext;
    if (c == null) return;
    for (final policy in const [
      ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      ScrollPositionAlignmentPolicy.keepVisibleAtStart,
    ]) {
      unawaited(Scrollable.ensureVisible(c, alignmentPolicy: policy));
    }
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    final step = switch (e.logicalKey) {
      LogicalKeyboardKey.arrowDown => 1,
      LogicalKeyboardKey.arrowUp => -1,
      _ => null,
    };
    final all = _item.manager.forwards;
    final now = _item.selected;
    if (step == null || now == null) return KeyEventResult.ignored;
    final next = (all.indexOf(now) + step).clamp(0, all.length - 1);
    _item.select(all[next]);
    _item.focusNode.requestFocus(); // dari tombol baris sebelumnya
    return KeyEventResult.handled;
  }

  void _stop(KubeForward f) {
    _item.stop(f);
    _item.focusNode.requestFocus(); // tombolnya ikut hilang
  }

  Future<void> _copy(KubeForward f) async {
    final text = 'localhost:${f.localPort}';
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) kubeToast(context, '$text disalin.');
  }

  /// Alamatnya hanya dari nomor port lokal, tidak pernah dari teks cluster.
  Future<void> _browse(KubeForward f) async {
    final url = Uri(
      scheme: _item.https(f) ? 'https' : 'http',
      host: 'localhost',
      port: f.localPort,
    );
    try {
      await _item.openUrl('$url');
    } catch (_) {
      if (mounted) {
        kubeToast(
          context,
          'Browser tidak bisa dibuka. Salin alamatnya, lalu buka sendiri.',
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final visible = Visibility.of(context);
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (mounted) _item.viewing = visible;
    });
    // Kelompok sendiri: dari daftar, Tab masuk ke tombol baris terpilih.
    return FocusTraversalGroup(
      child: Focus(
        focusNode: _item.focusNode,
        onKeyEvent: _onKey,
        child: _body(),
      ),
    );
  }

  Widget _body() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _Watch(
        listenable: Listenable.merge([_item.manager, _item.access]),
        values: () => [
          _item.cluster(),
          _item.danger,
          _item._open.length,
          _item.manager.forwards.length,
        ],
        builder: () => _bar(_item.manager.forwards),
      ),
      Expanded(
        child: _Watch(
          listenable: _item.manager,
          values: () => _item.manager.forwards,
          builder: () => _list(_item.manager.forwards),
        ),
      ),
    ],
  );

  Widget _list(List<KubeForward> all) => all.isEmpty
      ? const PanelMessage(
          key: Key('kube.forward.empty'),
          icon: kForwardIcon,
          title: 'Belum ada port-forward',
          message:
              'Pilih Pod, Service, atau workload di tabel, lalu tekan f.',
        )
      : Scrollbar(
          controller: _scroll,
          // Bukan daftar malas: jumlahnya sedikit, dan baris terpilih harus
          // selalu bisa digulir ke layar.
          child: SingleChildScrollView(
            controller: _scroll,
            child: Column(
              key: const Key('kube.forward.list'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final f in all)
                  _Watch(
                    key: GlobalObjectKey(f),
                    listenable: _rowChanges,
                    values: () => _rowValues(f),
                    builder: () => _row(f),
                  ),
              ],
            ),
          ),
        );

  Widget _bar(List<KubeForward> all) {
    final danger = _item.danger;
    final open = _item._open.length;
    final stopped = all.length - open;
    final ground = danger
        ? Color.alphaBlend(
            AppTheme.danger.withValues(alpha: 0.14),
            AppTheme.surface,
          )
        : AppTheme.surface;
    final red = readableColor(AppTheme.danger, [ground], AppTheme.current);
    return Container(
      height: 28,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: ground,
        border: Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '${_item.cluster()}  ›  $open terbuka'
              '${stopped == 0 ? '' : ', $stopped berhenti'}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: AppTheme.textPrimary, fontSize: 11.5),
            ),
          ),
          if (danger) ...[
            const SizedBox(width: 10),
            Icon(Icons.warning_amber_rounded, size: 14, color: red),
            const SizedBox(width: 4),
            Text(
              ProtectionLevel.production.label.toUpperCase(),
              style: TextStyle(
                color: red,
                fontSize: 11.5,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.6,
              ),
            ),
          ],
        ],
      ),
    );
  }

  // --- Baris -------------------------------------------------------------------

  late final _rowChanges = Listenable.merge([
    _item.manager,
    _item.access,
    _item.focusNode,
    _item.reveal,
    _item.schemes,
  ]);

  /// Semua yang berubah-ubah di [_row]: koneksi di satu baris tidak
  /// menggambar ulang baris lain.
  List<Object?> _rowValues(KubeForward f) {
    final selected = identical(f, _item.selected);
    return [
      selected,
      selected && _item.focusNode.hasPrimaryFocus,
      f.state,
      f.active,
      f.total,
      f.pod,
      f.podPort,
      f.viaKubectl,
      f.lastError,
      f.lastNote,
      f.stopReason,
      _item.https(f),
      _reopenDenied(),
    ];
  }

  String? _reopenDenied() =>
      switch (_item.access.check(KubeAction.portForward)) {
        Denied(:final reason) => reason,
        _ => null,
      };

  Widget _row(KubeForward f) {
    final selected = identical(f, _item.selected);
    final focused = selected && _item.focusNode.hasPrimaryFocus;
    return Semantics(
      container: true,
      selected: selected,
      label: 'Port-forward localhost:${f.localPort}',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          _item.select(f);
          _item.focusNode.requestFocus();
        },
        child: Container(
          key: Key('kube.forward.row.${f.localPort}'),
          padding: const EdgeInsets.fromLTRB(9, 7, 12, 7),
          decoration: BoxDecoration(
            color: selected ? AppTheme.surfaceHigh : null,
            border: Border(
              left: BorderSide(
                width: 3,
                color: focused
                    ? AppTheme.accent
                    : selected
                    ? AppTheme.borderStrong
                    : Colors.transparent,
              ),
              bottom: BorderSide(color: AppTheme.border),
            ),
          ),
          child: LayoutBuilder(
            builder: (context, c) {
              final info = _info(f);
              // Tombol di baris yang tidak terpilih dilewati Tab; panah
              // memindahkan pilihan.
              final actions = ExcludeFocusTraversal(
                excluding: !selected,
                child: Wrap(spacing: 6, runSpacing: 6, children: _actions(f)),
              );
              if (c.maxWidth < 620) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [info, const SizedBox(height: 7), actions],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: info),
                  const SizedBox(width: 12),
                  actions,
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  List<Widget> _actions(KubeForward f) {
    final stopped = f.state == ForwardState.stopped;
    final where = 'localhost:${f.localPort}';
    if (stopped) {
      return [
        KubeActionButton(
          key: const Key('kube.forward.reopen'),
          icon: Icons.replay_rounded,
          label: 'Buka lagi…',
          tooltip: 'Buka port-forward baru ke tujuan yang sama',
          deniedReason: _reopenDenied(),
          onTap: () => _item.reopen(context, f),
        ),
        KubeActionButton(
          key: const Key('kube.forward.remove'),
          icon: Icons.close_rounded,
          label: 'Hapus',
          tooltip: 'Hapus dari daftar ini',
          onTap: () => _stop(f),
        ),
      ];
    }
    final https = _item.https(f);
    return [
      KubeActionButton(
        key: const Key('kube.forward.copy'),
        icon: Icons.copy_rounded,
        label: 'Salin',
        tooltip: 'Salin $where',
        onTap: () => unawaited(_copy(f)),
      ),
      KubeActionButton(
        key: const Key('kube.forward.scheme'),
        icon: https ? Icons.lock_rounded : Icons.public_rounded,
        label: https ? 'https' : 'http',
        tooltip:
            'Dibuka sebagai ${https ? 'https' : 'http'}. Klik untuk ganti ke '
            '${https ? 'http' : 'https'}.',
        onTap: () => _item.setHttps(f, to: !https),
      ),
      KubeActionButton(
        key: const Key('kube.forward.browse'),
        icon: Icons.open_in_new_rounded,
        label: 'Buka di browser',
        tooltip: 'Buka ${https ? 'https' : 'http'}://$where',
        onTap: () => unawaited(_browse(f)),
      ),
      KubeActionButton(
        key: const Key('kube.forward.stop'),
        icon: Icons.stop_rounded,
        label: 'Hentikan',
        tooltip: 'Tutup $where dan putuskan semua koneksinya',
        onTap: () => _stop(f),
      ),
    ];
  }

  static TextStyle _mono(Color c, {FontWeight? w}) =>
      TextStyle(color: c, fontSize: 12.5, fontFamily: 'Menlo', fontWeight: w);

  Widget _info(KubeForward f) {
    final t = f.target;
    final stopped = f.state == ForwardState.stopped;
    final pod = f.pod ?? t.pod;
    final podPort = f.podPort ?? t.podPort;
    final owner = '${t.type.kind} ${plainServerText(t.name, 253)}';
    final (name, port) = pod != null && podPort != null
        ? (plainServerText(pod, 253), podPort)
        : (owner, t.port.number);
    final (icon, color, state) = switch (f.state) {
      ForwardState.listening => (
        Icons.check_circle_outline_rounded,
        AppTheme.success,
        'Mendengarkan',
      ),
      ForwardState.offline => (
        Icons.cloud_off_rounded,
        AppTheme.warning,
        'Menunggu cluster',
      ),
      ForwardState.stopped => (
        Icons.stop_circle_outlined,
        AppTheme.textMuted,
        'Berhenti',
      ),
    };
    final muted = TextStyle(color: AppTheme.textMuted, fontSize: 11.5);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Tooltip(
          message:
              'localhost:${f.localPort} → $name:$port\n'
              '$owner, namespace ${plainServerText(t.namespace)}',
          child: Row(
            children: [
              Icon(icon, size: 15, color: color),
              const SizedBox(width: 8),
              Text(
                'localhost:${f.localPort}',
                style: _mono(
                  stopped ? AppTheme.textMuted : AppTheme.textPrimary,
                  w: FontWeight.w700,
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 7),
                child: Icon(
                  Icons.arrow_forward_rounded,
                  size: 13,
                  color: AppTheme.textMuted,
                ),
              ),
              Expanded(child: _destination(name, port)),
            ],
          ),
        ),
        const SizedBox(height: 3),
        Padding(
          padding: const EdgeInsets.only(left: 23),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (f.viaKubectl) ...[
                const KubectlTag(),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: state,
                        style: TextStyle(
                          color: AppTheme.textPrimary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      TextSpan(
                        text: stopped
                            ? '  ·  ${f.total} koneksi pernah dilayani'
                            : '  ·  ${f.active} koneksi aktif · ${f.total} total',
                      ),
                      TextSpan(
                        text:
                            '  ·  ${shortenMiddle(owner, 60)} '
                            '(${plainServerText(t.namespace, 40)})',
                      ),
                    ],
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: muted,
                ),
              ),
            ],
          ),
        ),
        if (f.state == ForwardState.offline)
          _line(
            f,
            'offline',
            'Cluster sedang terputus. Koneksi baru ditolak sampai tersambung '
                'lagi.',
          ),
        if (stopped && f.stopReason != null)
          _line(f, 'reason', f.stopReason!, color: AppTheme.warning),
        if (f.lastError case final e?)
          _line(f, 'error', e, color: AppTheme.danger, title: 'Galat terakhir'),
        if (f.lastNote case final n? when !stopped)
          Padding(
            key: const Key('kube.forward.note'),
            padding: const EdgeInsets.only(left: 23, top: 3),
            child: Tooltip(
              message: n,
              child: Text(
                'Catatan: $n',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: muted,
              ),
            ),
          ),
      ],
    );
  }

  /// Ujung nama pod yang membedakannya dari saudaranya, jadi yang dipotong
  /// bagian tengahnya; port-nya selalu terlihat.
  Widget _destination(String name, int? port) => LayoutBuilder(
    builder: (context, c) {
      final style = _mono(AppTheme.textPrimary);
      final end = port == null ? '' : ':$port';
      final em = MediaQuery.textScalerOf(context).scale(12.5) * 0.605;
      final room = (c.maxWidth / em).floor() - end.length;
      return Text(
        '${shortenMiddle(name, math.max(6, room))}$end',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
    },
  );

  /// Keterangan berwarna di bawah baris. [title] membuatnya tetap dikenali
  /// tanpa warna.
  Widget _line(
    KubeForward f,
    String key,
    String text, {
    Color? color,
    String? title,
  }) => Container(
    key: Key('kube.forward.$key'),
    margin: const EdgeInsets.only(left: 23, top: 5),
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
    decoration: BoxDecoration(
      color: (color ?? AppTheme.warning).withValues(alpha: 0.12),
      borderRadius: BorderRadius.circular(6),
      border: Border.all(
        color: (color ?? AppTheme.warning).withValues(alpha: 0.45),
      ),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          title == null
              ? Icons.info_outline_rounded
              : Icons.error_outline_rounded,
          size: 14,
          color: color ?? AppTheme.warning,
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Tooltip(
            message: text,
            child: Text.rich(
              TextSpan(
                children: [
                  if (title != null)
                    TextSpan(
                      text: '$title: ',
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                  TextSpan(text: text),
                ],
              ),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: AppTheme.textPrimary, fontSize: 12),
            ),
          ),
        ),
      ],
    ),
  );
}

/// [builder] dipanggil lagi hanya bila salah satu [values] berubah, bukan tiap
/// [listenable] berbunyi atau induknya digambar ulang. Semua yang tampil dan
/// bisa berubah harus ada di [values].
class _Watch extends StatefulWidget {
  const _Watch({
    super.key,
    required this.listenable,
    required this.values,
    required this.builder,
  });

  final Listenable listenable;
  final List<Object?> Function() values;
  final Widget Function() builder;

  @override
  State<_Watch> createState() => _WatchState();
}

class _WatchState extends State<_Watch> {
  late List<Object?> _values;
  Widget? _child;

  @override
  void initState() {
    super.initState();
    widget.listenable.addListener(_check);
  }

  @override
  void didUpdateWidget(_Watch old) {
    super.didUpdateWidget(old);
    if (identical(old.listenable, widget.listenable)) return;
    old.listenable.removeListener(_check);
    widget.listenable.addListener(_check);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _child = null; // tema berganti
  }

  @override
  void dispose() {
    widget.listenable.removeListener(_check);
    super.dispose();
  }

  void _check() {
    if (!listEquals(widget.values(), _values)) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    Theme.of(context); // warna AppTheme ikut tema
    final now = widget.values();
    if (_child == null || !listEquals(now, _values)) {
      _child = widget.builder();
      _values = now;
    }
    return _child!;
  }
}
