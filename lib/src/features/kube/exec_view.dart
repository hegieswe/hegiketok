// Satu shell container di dock: sesinya, tanda Produksi, dan tampilannya.
//
// Yang digambar di sekitar terminal (judul, keadaan, alasan) selalu dari data
// app sendiri, tidak pernah dari keluaran container.
import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart';

import '../../kube/exec_session.dart';
import '../../kube/kube_access.dart';
import '../../kube/kube_client.dart';
import '../../kube/kubectl_fallback.dart';
import '../../kube/protection.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import '../terminal/session_view.dart';
import 'cluster_dock.dart';
import 'debug_dialog.dart' show DebugTag;
import 'kube_action_button.dart';
import 'kubectl_tag.dart';
import 'log_list.dart' show readableColor;

enum ShellPhase {
  connecting,
  open,

  /// Shell sudah selesai, keluaran terakhirnya masih digambar.
  closing,
  ended,
}

class ShellDockItem extends ChangeNotifier implements DockItem {
  /// Lihat [ExecSession] untuk [grant]. [confirmed]: pengguna menyetujui dialog
  /// Produksi untuk shell ini.
  ShellDockItem({
    required KubeClient client,
    required this.access,
    required AccessGrant grant,
    required bool confirmed,
    required this.cluster,
    required this.namespace,
    required this.pod,
    required this.uid,
    required this.container,
    this.kubectl,
    required this._onReopen,
    this.debug = false,
    this.debugOffer,
  }) {
    access.addListener(_onAccess);
    _start(client, grant, confirmed);
  }

  final KubeAccess access;
  final String cluster;
  final String namespace;
  final String pod;

  /// Nama pod bisa dipakai lagi oleh pod lain; uid tidak.
  final String uid;
  final String container;

  /// Pengganti bila server tidak melayani WebSocket; null = tidak ada.
  final KubectlFallback? kubectl;
  final void Function(BuildContext context, ShellDockItem item) _onReopen;

  /// Shell di container debug ephemeral: disambung lewat attach, tanpa
  /// jalur kubectl, dan tidak dibuka lagi (prosesnya berhenti setelah keluar).
  final bool debug;

  /// Tawaran "Jalankan container debug" saat image tidak punya shell; null =
  /// tanpa tawaran.
  final Widget Function(BuildContext context)? debugOffer;

  ExecSession get session => _session!;
  ExecSession? _session;
  Terminal get terminal => session.terminal;

  bool _confirmed = false;
  bool _wasOpen = false;

  /// Dibatalkan di sini sebelum sempat terbuka.
  ExecEnd? _aborted;
  bool _disposed = false;

  void _start(KubeClient client, AccessGrant grant, bool confirmed) {
    _confirmed = confirmed;
    _wasOpen = false;
    _aborted = null;
    final s = _session = ExecSession(
      client: client,
      access: access,
      grant: grant,
      namespace: namespace,
      pod: pod,
      container: container,
      uid: uid,
      kubectl: debug ? null : kubectl,
      attach: debug,
    )..start();
    for (final n in _signals(s)) {
      n.addListener(_changed);
    }
  }

  static List<Listenable> _signals(ExecSession s) => [
    s.connected,
    s.ended,
    s.inputLocked,
    s.lockReason,
    s.inputCut,
    s.viaKubectl,
  ];

  void _drop(ExecSession s) {
    for (final n in _signals(s)) {
      n.removeListener(_changed);
    }
    s.dispose();
  }

  /// Ganti sesi yang sudah berakhir dengan yang baru, di tab yang sama.
  void restart({
    required KubeClient client,
    required AccessGrant grant,
    required bool confirmed,
  }) {
    if (_disposed) return;
    _drop(session);
    _start(client, grant, confirmed);
    _changed();
  }

  void reopen(BuildContext context) => _onReopen(context, this);

  /// Lihat [ExecSession.viaKubectl].
  bool get viaKubectl => session.viaKubectl.value;

  ExecEnd? get end => _aborted ?? session.ended.value;

  ShellPhase get phase => end != null
      ? ShellPhase.ended
      : session.connected.value
      ? ShellPhase.open
      : _wasOpen
      ? ShellPhase.closing
      : ShellPhase.connecting;

  void _changed() {
    if (session.connected.value) _wasOpen = true;
    notifyListeners();
  }

  void _onAccess() {
    // Permintaannya mungkin belum terkirim, dan pengguna belum pernah ditanya
    // untuk cluster Produksi. Shell yang sudah terbuka dibiarkan.
    if (phase == ShellPhase.connecting && !_confirmed && access.production) {
      _drop(session);
      _aborted = const ExecEnd(
        reason:
            'Cluster ini menjadi Produksi sebelum shell terbuka, jadi shell '
            'dibatalkan. "Buka lagi" akan meminta konfirmasi.',
      );
    }
    notifyListeners();
  }

  // --- DockItem --------------------------------------------------------------

  @override
  String get title => '${debug ? 'Debug' : 'Shell'} $pod · $container';
  @override
  IconData get icon =>
      debug ? Icons.bug_report_outlined : Icons.terminal_rounded;
  @override
  bool get danger => access.production;
  @override
  bool get needsCloseConfirm => phase == ShellPhase.open;
  @override
  String get closeWarning => debug
      ? 'Container debug, dan apa pun yang berjalan di dalamnya, tetap '
            'berjalan bila ditutup begitu saja, dan app tidak bisa '
            'menyambungnya lagi. Untuk menghentikannya, pilih Batal lalu ketik '
            'exit di shell.'
      : 'Shell, dan apa pun yang berjalan di dalamnya, bisa tetap berjalan di '
            'container bila ditutup begitu saja. Untuk mengakhirinya, pilih '
            'Batal lalu ketik exit di shell.';
  @override
  Listenable get changes => this;
  @override
  final focusNode = FocusNode(debugLabel: 'kube-shell');

  @override
  Widget build(BuildContext context) => ShellView(item: this);

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    access.removeListener(_onAccess);
    _drop(session);
    focusNode.dispose();
    super.dispose();
  }
}

class ShellView extends StatefulWidget {
  const ShellView({super.key, required this.item});

  final ShellDockItem item;

  @override
  State<ShellView> createState() => _ShellViewState();
}

class _ShellViewState extends State<ShellView> {
  ShellDockItem get _item => widget.item;

  @override
  void initState() {
    super.initState();
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (mounted) claimDockFocus(context, _item);
    });
  }

  @override
  Widget build(BuildContext context) {
    Theme.of(context); // warna AppTheme ikut tema
    return ListenableBuilder(
      listenable: Listenable.merge([_item, _item.access]),
      builder: (context, _) {
        final phase = _item.phase;
        final end = _item.end;
        return Container(
          key: const Key('kube.shell.frame'),
          foregroundDecoration: _item.danger
              ? BoxDecoration(
                  border: Border.all(color: AppTheme.danger, width: 2),
                )
              : null,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _bar(phase),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, c) {
                    final room = math.max(0.0, c.maxHeight - _minTerminal);
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        ?_topBand(phase, room),
                        Expanded(
                          key: const ValueKey('terminal'),
                          child: _terminal(phase),
                        ),
                        if (end != null) _ended(end, room),
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// Tinggi yang selalu disisakan untuk terminalnya, juga di dock terendah.
  static const _minTerminal = 48.0;

  /// Hanya satu pita, yang paling penting; keterangan lainnya di "+1 lagi".
  Widget? _topBand(ShellPhase phase, double room) {
    if (phase == ShellPhase.ended) return null;
    final s = _item.session;
    const cutTitle = 'Tempelan terpotong';
    const cutText =
        'Enter ditahan: tekan Ctrl+C dulu. Sisanya mungkin masih ada di '
        'prompt, walau tidak terlihat. '
        'Ikut ditahan: Ctrl+J, M, O, D, X, dan tempelan yang memuat baris '
        'baru.';
    // Terkunci selamanya: tidak ada lagi yang bisa diketik.
    final cut =
        phase == ShellPhase.open && s.inputCut.value && !s.lockedForGood;
    if (s.inputLocked.value) {
      return DockBand(
        key: const Key('kube.shell.locked'),
        maxHeight: room,
        icon: Icons.lock_outline_rounded,
        color: AppTheme.warning,
        title: 'Masukan dikunci',
        text: s.routeChanged
            ? 'Server atau jalur cluster ini sudah berganti. Shell ini tidak '
                  'bisa dipakai lagi. Buka shell baru untuk melanjutkan.'
            : s.lockReason.value ?? '',
        others: [if (cut) '$cutTitle. $cutText'],
      );
    }
    if (!cut) return null;
    return DockBand(
      key: const Key('kube.shell.cut'),
      maxHeight: room,
      icon: Icons.content_cut_rounded,
      color: AppTheme.warning,
      title: cutTitle,
      text: cutText,
      action: KubeActionButton(
        key: const Key('kube.shell.cut.allow'),
        icon: Icons.keyboard_return_rounded,
        label: 'Izinkan Enter',
        tooltip:
            'Tutup keterangan ini tanpa Ctrl+C. Enter berikutnya menjalankan '
            'apa pun yang masih ada di prompt.',
        onTap: s.allowEnter,
      ),
    );
  }

  Widget _terminal(ShellPhase phase) => Stack(
    fit: StackFit.expand,
    children: [
      // Sudah dipasang sejak menyambung: shell dibuka dengan ukuran nyata.
      SessionView(
        key: ObjectKey(_item.session),
        _item.terminal,
        focusNode: _item.focusNode,
      ),
      if (phase == ShellPhase.connecting)
        IgnorePointer(
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                color: AppTheme.surface,
                borderRadius: BorderRadius.circular(AppTheme.rSm),
                border: Border.all(color: AppTheme.border),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 13,
                    height: 13,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: AppTheme.accent,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Flexible(
                    child: Text(
                      'Membuka shell di ${_item.container}'
                      '${_item.session.viaKubectl.value ? ' lewat kubectl' : ''}…',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 12.5,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
    ],
  );

  Widget _bar(ShellPhase phase) {
    final danger = _item.danger;
    final (color, label) = switch (phase) {
      ShellPhase.connecting => (AppTheme.warning, 'Menyambung'),
      ShellPhase.open => (AppTheme.success, 'Terbuka'),
      ShellPhase.closing => (AppTheme.textFaint, 'Mengakhiri'),
      ShellPhase.ended => (AppTheme.textFaint, 'Berakhir'),
    };
    final ground = danger
        ? Color.alphaBlend(
            AppTheme.danger.withValues(alpha: 0.14),
            AppTheme.surface,
          )
        : AppTheme.surface;
    final red = readableColor(AppTheme.danger, [ground], AppTheme.current);
    final where =
        '${_item.cluster}  ›  ${_item.namespace}  ›  ${_item.pod}  ›  '
        '${_item.container}';
    return Container(
      height: 28,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: ground,
        border: Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      child: Row(
        children: [
          StatusDot(color, size: 7),
          const SizedBox(width: 7),
          Text(
            label,
            key: const Key('kube.shell.status'),
            style: TextStyle(color: AppTheme.textMuted, fontSize: 11.5),
          ),
          if (_item.viaKubectl) ...[
            const SizedBox(width: 8),
            const KubectlTag(),
          ],
          if (_item.debug) ...[const SizedBox(width: 8), const DebugTag()],
          const SizedBox(width: 12),
          Expanded(
            child: Tooltip(
              message: where,
              child: Text(
                where,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: AppTheme.textPrimary, fontSize: 11.5),
              ),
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

  Widget _ended(ExecEnd end, double room) {
    final code = end.exitCode;
    final normal = end.reason == null;
    return DockBand(
      key: const Key('kube.shell.ended'),
      maxHeight: room,
      top: true,
      icon: normal
          ? Icons.stop_circle_outlined
          : end.noShell
          ? Icons.do_not_disturb_on_outlined
          : Icons.error_outline_rounded,
      color: normal
          ? AppTheme.textMuted
          : end.noShell
          ? AppTheme.warning
          : AppTheme.danger,
      title: normal
          ? _item.debug
                ? 'Shell debug selesai'
                : 'Shell selesai'
          : end.noShell
          ? 'Tidak ada shell di image ini'
          : _item.debug
          ? 'Shell debug berakhir'
          : 'Shell berakhir',
      text: [
        normal ? 'kode keluar ${code ?? 'tidak diketahui'}' : end.reason!,
        if (_item.debug)
          'Container debug ini tidak bisa disambung lagi dari app; jalankan '
              'container debug baru dari detail pod bila perlu.',
      ].join('. '),
      // Image yang sama tidak akan tiba-tiba punya shell: yang ditawarkan
      // container debug. Container debug tidak dibuka lagi: prosesnya
      // berhenti setelah keluar, dan menyambung ulang ke yang masih jalan
      // tidak didukung.
      action: end.noShell
          ? _item.debugOffer?.call(context)
          : _item.debug
          ? null
          : KubeActionButton(
              key: const Key('kube.shell.reopen'),
              icon: Icons.replay_rounded,
              label: 'Buka lagi',
              tooltip: 'Buka shell baru di container yang sama',
              deniedReason: switch (_item.access.check(KubeAction.shell)) {
                Denied(:final reason) => reason,
                _ => null,
              },
              onTap: () => _item.reopen(context),
            ),
    );
  }
}

/// Pita keterangan di atas atau di bawah terminal, tidak pernah menutupinya.
class DockBand extends StatelessWidget {
  const DockBand({
    super.key,
    required this.icon,
    required this.color,
    required this.title,
    required this.text,
    this.action,
    this.top = false,
    this.maxLines = 3,
    this.maxHeight = double.infinity,
    this.others = const [],
  });

  final IconData icon;
  final Color color;
  final String title;
  final String text;
  final Widget? action;

  /// Garisnya di atas (pita di bawah terminal).
  final bool top;
  final int maxLines;

  /// Teksnya dipotong supaya pita muat di sini, paling sedikit satu baris;
  /// utuhnya ada di tooltip.
  final double maxHeight;

  /// Keterangan lain yang sedang tidak punya pita sendiri: "+1 lagi", isinya
  /// di tooltip.
  final List<String> others;

  static const _padding = 5.0;

  int _lines(BuildContext context, TextStyle style) {
    if (maxHeight.isInfinite) return maxLines;
    final painter = TextPainter(
      text: TextSpan(
        text: ' ',
        style: DefaultTextStyle.of(context).style.merge(style),
      ),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    );
    final line = painter.preferredLineHeight;
    painter.dispose();
    return ((maxHeight - _padding * 2 - 1) / line).floor().clamp(1, maxLines);
  }

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(color: AppTheme.textPrimary, fontSize: 12);
    final line = BorderSide(color: color.withValues(alpha: 0.35));
    return Container(
      constraints: const BoxConstraints(minHeight: 34),
      padding: const EdgeInsets.symmetric(
        horizontal: 12,
        vertical: _padding,
      ),
      decoration: BoxDecoration(
        color: Color.alphaBlend(color.withValues(alpha: 0.10), AppTheme.surface),
        border: top ? Border(top: line) : Border(bottom: line),
      ),
      child: Row(
        children: [
          Icon(icon, size: 15, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Tooltip(
              message: text,
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: title,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const TextSpan(text: '  ·  '),
                    TextSpan(text: text),
                  ],
                ),
                maxLines: _lines(context, style),
                overflow: TextOverflow.ellipsis,
                style: style,
              ),
            ),
          ),
          if (others.isNotEmpty) ...[
            const SizedBox(width: 10),
            Tooltip(
              message: others.join('\n\n'),
              child: Text(
                '+${others.length} lagi',
                key: const Key('kube.band.more'),
                style: TextStyle(color: AppTheme.textMuted, fontSize: 11.5),
              ),
            ),
          ],
          if (action != null) ...[const SizedBox(width: 10), action!],
        ],
      ),
    );
  }
}
