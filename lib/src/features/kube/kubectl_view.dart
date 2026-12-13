// Tampilan satu terminal kubectl. Judul, keadaan, dan alasannya selalu dari
// data app sendiri, tidak pernah dari isi terminal.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/protection.dart';
import '../../kube/shell_launch.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import '../terminal/session_view.dart';
import 'cluster_dock.dart';
import 'exec_view.dart' show DockBand;
import 'kube_action_button.dart';
import 'kubectl_terminal.dart';
import 'log_list.dart' show readableColor;
import 'resource_summary.dart' show kubeToast;

class KubectlView extends StatefulWidget {
  const KubectlView({super.key, required this.item});

  final KubectlTerminalItem item;

  @override
  State<KubectlView> createState() => _KubectlViewState();
}

class _KubectlViewState extends State<KubectlView> {
  KubectlTerminalItem get _item => widget.item;

  late bool _hadShell = _item.shell != null;

  @override
  void initState() {
    super.initState();
    _item.addListener(_onItem);
    _claimFocus();
  }

  @override
  void dispose() {
    _item.removeListener(_onItem);
    super.dispose();
  }

  void _claimFocus() => SchedulerBinding.instance.addPostFrameCallback((_) {
    if (mounted) claimDockFocus(context, _item);
  });

  /// Terminalnya menggantikan tampilan "menyiapkan", yang memegang fokusnya.
  /// Pengguna yang sudah pindah ke tempat lain dibiarkan di sana.
  void _onItem() {
    if (_item.heldPaste != null) unawaited(_askPaste());
    if (_hadShell || _item.shell == null) return;
    _hadShell = true;
    if (_item.focusNode.hasFocus) _claimFocus();
  }

  bool _asking = false;

  Future<void> _askPaste() async {
    if (_asking) return;
    _asking = true;
    final ({bool trust})? answer;
    try {
      answer = await showDialog<({bool trust})>(
        context: context,
        builder: (_) => _PasteDialog(
          size: utf8.encode(_item.heldPaste!).length,
          before: _item.unread,
        ),
      );
    } finally {
      _asking = false;
    }
    final sent = _item.answerPaste(
      send: answer != null,
      trust: answer?.trust ?? false,
    );
    if (!mounted) return;
    claimDockFocus(context, _item);
    if (!sent) {
      kubeToast(
        context,
        'Keadaan terminal ini berubah selagi ditanya, jadi tempelan tidak '
        'dikirim. Tempel lagi bila masih diperlukan.',
        duration: const Duration(seconds: 5),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    Theme.of(context); // warna AppTheme ikut tema
    return ListenableBuilder(
      listenable: Listenable.merge([_item, _item.launcher]),
      builder: (context, _) {
        final shell = _item.shell;
        return Container(
          key: const Key('kube.kubectl.frame'),
          foregroundDecoration: _item.danger
              ? BoxDecoration(
                  border: Border.all(color: AppTheme.danger, width: 2),
                )
              : null,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _bar(),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, c) {
                    final room = math.max(0.0, c.maxHeight - _minTerminal);
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        ?_topBand(room),
                        Expanded(
                          key: const ValueKey('terminal'),
                          child: shell == null
                              ? Focus(
                                  focusNode: _item.focusNode,
                                  child: _preparing(),
                                )
                              : SessionView(
                                  key: ObjectKey(shell),
                                  shell.terminal,
                                  focusNode: _item.focusNode,
                                ),
                        ),
                        if (_item.phase == KubectlPhase.ended) _ended(room),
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
  /// Pita bertumpuk menutupi keluaran di dock yang rendah.
  Widget? _topBand(double room) {
    if (_item.phase != KubectlPhase.open) return null;
    final stale = _item.stale;
    final lock = _item.lockReason;
    final bands = [
      if (stale)
        (
          key: 'stale',
          icon: Icons.history_rounded,
          color: AppTheme.warning,
          title: 'Konfigurasi lama, masukan dikunci',
          text: lock ?? '',
          action: _openNew('Terminal baru'),
        )
      else if (lock != null)
        (
          key: 'locked',
          icon: Icons.lock_outline_rounded,
          color: AppTheme.warning,
          title: 'Masukan dikunci',
          text: lock,
          action: null,
        ),
      // Konfigurasi lama selalu juga berarti tidak dijamin lagi.
      if (!stale && _item.state == ShellState.changed)
        (
          key: 'changed',
          icon: Icons.gpp_maybe_outlined,
          color: AppTheme.danger,
          title: 'kubectl di sini bisa mengarah ke cluster lain',
          text:
              'Kubeconfig, konteks, atau perintah kubectl di terminal ini '
              'berubah.',
          action: _openNew('Terminal baru'),
        ),
      if (_item.kubectlMissing)
        (
          key: 'missing',
          icon: Icons.info_outline_rounded,
          color: AppTheme.textMuted,
          title: 'kubectl tidak ditemukan di PATH Anda',
          text:
              'Terminal tetap bisa dipakai. Pasang kubectl, lalu buka '
              'terminal baru.',
          action: KubeActionButton(
            key: const Key('kube.kubectl.missing.close'),
            icon: Icons.close_rounded,
            label: 'Tutup',
            tooltip: 'Tutup keterangan ini',
            onTap: _item.dismissMissing,
          ),
        ),
    ];
    if (bands.isEmpty) return null;
    final b = bands.first;
    return DockBand(
      key: Key('kube.kubectl.${b.key}'),
      maxLines: 5,
      maxHeight: room,
      icon: b.icon,
      color: b.color,
      title: b.title,
      text: b.text,
      others: [for (final o in bands.skip(1)) '${o.title}. ${o.text}'],
      action: b.action,
    );
  }

  Widget _preparing() => Center(
    child: _item.phase == KubectlPhase.opening
        ? SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: AppTheme.accent,
            ),
          )
        : Icon(
            Icons.do_not_disturb_on_outlined,
            size: 24,
            color: AppTheme.textFaint,
          ),
  );

  Widget _openNew(String label) => KubeActionButton(
    key: const Key('kube.kubectl.new'),
    icon: Icons.add_rounded,
    label: label,
    tooltip:
        'Buka terminal kubectl baru untuk '
        '${_item.session.context.name}/${_item.namespace}',
    deniedReason: _item.launcher.denied,
    onTap: () => unawaited(_item.launcher.open(context, from: _item)),
  );

  Widget _bar() {
    final danger = _item.danger;
    final target = _item.target;
    final (color, text) = switch (_item.phase) {
      KubectlPhase.opening => (
        AppTheme.textFaint,
        'Menyiapkan terminal untuk $target…',
      ),
      KubectlPhase.ended => (
        AppTheme.textFaint,
        'Berakhir · dibuka untuk $target',
      ),
      KubectlPhase.open when _item.stale => (
        AppTheme.warning,
        'Konfigurasi lama · dibuka untuk $target',
      ),
      KubectlPhase.open when _item.guaranteed => (
        AppTheme.success,
        'kubectl mengarah ke $target',
      ),
      KubectlPhase.open => switch (_item.state) {
        ShellState.running => (
          AppTheme.textMuted,
          'Program berjalan · dibuka untuk $target',
        ),
        ShellState.unconfirmed => (
          AppTheme.textFaint,
          'Tujuan belum dipastikan, tekan Enter di prompt kosong · dibuka '
              'untuk $target',
        ),
        ShellState.changed => (
          AppTheme.danger,
          'Tidak dijamin lagi · dibuka untuk $target',
        ),
        _ => (
          AppTheme.textFaint,
          'Tujuan kubectl belum dipastikan · dibuka untuk $target',
        ),
      },
    };
    final ground = danger
        ? Color.alphaBlend(
            AppTheme.danger.withValues(alpha: 0.14),
            AppTheme.surface,
          )
        : AppTheme.surface;
    final red = readableColor(AppTheme.danger, [ground], AppTheme.current);
    return Container(
      constraints: const BoxConstraints(minHeight: 30),
      padding: const EdgeInsets.fromLTRB(12, 2, 6, 2),
      decoration: BoxDecoration(
        color: ground,
        border: Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      child: Row(
        children: [
          StatusDot(color, size: 7),
          const SizedBox(width: 8),
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Tooltip(
                    message: text,
                    child: Text(
                      text,
                      key: const Key('kube.kubectl.status'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 11.5,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                SizedBox.square(
                  dimension: 28,
                  child: IconButton(
                    key: const Key('kube.kubectl.info'),
                    tooltip: 'Yang dijamin dan yang tidak',
                    padding: EdgeInsets.zero,
                    icon: Icon(
                      Icons.info_outline_rounded,
                      size: 15,
                      color: AppTheme.textMuted,
                    ),
                    onPressed: () => unawaited(_explain()),
                  ),
                ),
              ],
            ),
          ),
          if (danger) ...[
            const SizedBox(width: 6),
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
            const SizedBox(width: 6),
          ],
        ],
      ),
    );
  }

  Widget _ended(double room) {
    final failure = _item.failure;
    return DockBand(
      key: const Key('kube.kubectl.ended'),
      maxLines: 5,
      maxHeight: room,
      top: true,
      icon: failure == null
          ? Icons.stop_circle_outlined
          : Icons.error_outline_rounded,
      color: failure == null ? AppTheme.textMuted : AppTheme.danger,
      title: failure == null ? 'Terminal selesai' : 'Terminal tidak terbuka',
      text: failure ?? 'kode keluar ${_item.exitCode}',
      action: _openNew('Buka lagi'),
    );
  }

  Future<void> _explain() async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(
          'Yang dijamin di terminal ini',
          style: TextStyle(color: AppTheme.textPrimary, fontSize: 16),
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final line in const [
                'Selama di atas terminal tertulis "kubectl mengarah ke …", '
                    'perintah kubectl dan helm yang diketik langsung di '
                    'prompt ini memakai cluster dan namespace itu.',
                'Perintah dengan --context atau --kubeconfig tetap menuju '
                    'yang ditulis di sana.',
                'Perintah kubectl di PATH yang ternyata skrip, alias Anda '
                    'sendiri seperti kprod, dan skrip yang mengatur '
                    'KUBECONFIG menuju yang tertulis di dalamnya.',
                'Kubeconfig Anda di disk hanya diperiksa setiap kali prompt '
                    'muncul. Bila cluster atau loginnya diganti selagi '
                    'prompt terbuka, perintah berikutnya sudah memakai yang '
                    'baru; pemberitahuannya baru tampil sesudah perintah itu.',
                'Di dalam shell lain, tmux, atau ssh tidak ada jaminan.',
                'Setelah jaminannya hilang, terminal ini tidak mendapatkannya '
                    'lagi. Buka terminal baru.',
              ])
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    line,
                    style: TextStyle(
                      color: AppTheme.textPrimary,
                      fontSize: 13,
                      height: 1.35,
                    ),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context),
            style: withFocusRing(const ButtonStyle()),
            child: const Text('Tutup'),
          ),
        ],
      ),
    );
    if (mounted) claimDockFocus(context, _item);
  }
}

/// Tempelan besar ke program yang mungkin tidak membaca masukannya.
/// null = batal.
class _PasteDialog extends StatefulWidget {
  const _PasteDialog({required this.size, required this.before});

  /// Byte tempelan ini, dan yang sudah dikirim sejak prompt terakhir.
  final int size;
  final int before;

  @override
  State<_PasteDialog> createState() => _PasteDialogState();
}

class _PasteDialogState extends State<_PasteDialog> {
  bool _trust = false;

  static String _kb(int bytes) => bytes < 1024
      ? '$bytes byte'
      : '${(bytes / 1024).toStringAsFixed(1).replaceAll('.', ',')} KB';

  void _answer(bool send) {
    // Klik kedua selagi dialog memudar tidak boleh menutup layar di bawahnya.
    if (ModalRoute.of(context)?.isCurrent ?? false) {
      Navigator.pop(context, send ? (trust: _trust) : null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      color: AppTheme.textPrimary,
      fontSize: 13,
      height: 1.35,
    );
    return AlertDialog(
      key: const Key('kube.paste.dialog'),
      scrollable: true,
      title: Text(
        'Kirim tempelan ${_kb(widget.size)} ke program yang sedang berjalan?',
        style: TextStyle(color: AppTheme.textPrimary, fontSize: 16),
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Bila programnya tidak membaca masukan, seperti kubectl logs -f '
              'atau sleep, terminal hanya menampung sekitar 1 KB. Sisanya '
              'membuat seluruh app macet sampai program itu berhenti.'
              '${widget.before == 0 ? '' : ' ${_kb(widget.before)} dari '
                        'tempelan sebelumnya mungkin juga belum dibaca.'}',
              style: style,
            ),
            const SizedBox(height: 10),
            Text(
              'Kirim hanya bila programnya memang menunggu masukan. Bila '
              'tidak, hentikan dulu dengan Ctrl-C, lalu tempel di prompt.',
              style: style,
            ),
            const SizedBox(height: 6),
            CheckboxListTile(
              key: const Key('kube.paste.trust'),
              value: _trust,
              onChanged: (v) => setState(() => _trust = v ?? false),
              controlAffinity: ListTileControlAffinity.leading,
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: Text('Jangan tanya lagi untuk program ini', style: style),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          autofocus: true, // Enter tak sengaja = tidak dikirim
          onPressed: () => _answer(false),
          style: withFocusRing(const ButtonStyle()),
          child: Text('Batal', style: TextStyle(color: AppTheme.textMuted)),
        ),
        FilledButton(
          key: const Key('kube.paste.send'),
          onPressed: () => _answer(true),
          style: withFocusRing(
            FilledButton.styleFrom(
              backgroundColor: AppTheme.accent,
              foregroundColor: AppTheme.onAccent,
            ),
          ),
          child: const Text('Kirim'),
        ),
      ],
    );
  }
}
