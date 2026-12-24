// Tombol aksi bersama untuk log, shell, port-forward, dan aksi pengubah.
import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../kube/action_runner.dart';
import '../../theme/app_theme.dart';


/// Alasan tombol aksi nonaktif untuk objek yang sudah dihapus.
const kObjectGoneReason =
    'Objek ini sudah dihapus dari cluster, jadi tidak bisa diubah.';

/// Pesan saat aksi lain di tab yang sama masih berjalan.
const kTabBusyMessage =
    'Ada aksi yang sedang berjalan di tab ini. Tunggu sampai selesai.';

/// Tombol aksi di panel detail. Yang tidak boleh tetap terlihat, nonaktif,
/// dengan [deniedReason] sebagai penjelasan.
///
/// [canRecheck]: penolakannya dari RBAC dan bisa berubah kapan saja, jadi
/// [onTap] tetap dipanggil dan harus memeriksanya lagi.
class KubeActionButton extends StatefulWidget {
  const KubeActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.deniedReason,
    this.canRecheck = false,
    this.busy = false,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;
  final String? deniedReason;
  final bool canRecheck;

  /// Aksi (ini atau yang lain di tab yang sama) sedang berjalan: nonaktif
  /// sementara, tanpa alasan penolakan.
  final bool busy;

  @override
  State<KubeActionButton> createState() => _KubeActionButtonState();
}

class _KubeActionButtonState extends State<KubeActionButton> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final KubeActionButton(
      :icon,
      :label,
      :tooltip,
      :onTap,
      :deniedReason,
      :canRecheck,
      :busy,
    ) = widget;
    final denied = deniedReason != null && !busy;
    final enabled = !busy && (!denied || canRecheck);
    final color = denied || busy ? AppTheme.textFaint : AppTheme.textPrimary;
    return Tooltip(
      message: busy
          ? kTabBusyMessage
          : !denied
          ? tooltip
          : canRecheck
          ? '$deniedReason\nKlik untuk memeriksa izinnya lagi.'
          : deniedReason,
      child: Semantics(
        button: true,
        enabled: enabled,
        child: Material(
          color: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppTheme.rSm),
            side: _focused
                ? BorderSide(
                    color: AppTheme.textPrimary,
                    width: 2,
                    strokeAlign: BorderSide.strokeAlignOutside,
                  )
                : BorderSide(color: AppTheme.border),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(AppTheme.rSm),
            mouseCursor: enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.forbidden,
            onTap: enabled ? onTap : null,
            onFocusChange: (v) => setState(() => _focused = v),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (busy)
                    SizedBox.square(
                      dimension: 12,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.6,
                        color: AppTheme.textMuted,
                      ),
                    )
                  else
                    Icon(
                      denied ? Icons.lock_outline_rounded : icon,
                      size: 14,
                      color: denied ? color : AppTheme.textMuted,
                    ),
                  const SizedBox(width: 6),
                  Text(label, style: TextStyle(color: color, fontSize: 12)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// [KubeActionButton] untuk aksi pengubah lewat [runner]: alasan penolakan
/// dari tingkat perlindungan, mode hanya-baca global, dan RBAC
/// ([ActionRunner.deniedReason]), nonaktif selagi aksi tab ini berjalan.
/// Penolakan RBAC tetap bisa diklik: izinnya diperiksa lagi saat dijalankan.
class KubeRunnerButton extends StatefulWidget {
  const KubeRunnerButton({
    super.key,
    required this.runner,
    required this.spec,
    required this.icon,
    required this.label,
    required this.tooltip,
    this.onResult,
    this.onPressed,
  });

  final ActionRunner runner;

  /// Dibuat ulang tiap build dari objek yang sedang dilihat.
  final KubeActionSpec spec;
  final IconData icon;
  final String label;
  final String tooltip;

  /// Hasil [ActionRunner.run]; sudah ditampilkan ke pengguna.
  final void Function(ActionResult result)? onResult;

  /// Pengganti menjalankan [spec] saat diklik, mis. membuka editor YAML yang
  /// nanti menjalankan aksinya sendiri lewat [runner]. [spec] tetap dipakai
  /// untuk alasan penolakan. Selama Future-nya belum selesai klik berikutnya
  /// diabaikan, jadi alurnya tidak terbuka dua kali; tombolnya tampak sibuk
  /// hanya selama alurnya bersiap ([ActionRunner.preparing]).
  final Future<void> Function()? onPressed;

  @override
  State<KubeRunnerButton> createState() => _KubeRunnerButtonState();
}

class _KubeRunnerButtonState extends State<KubeRunnerButton> {
  String? _denied;
  bool _blocked = false;
  int _asked = 0;

  @override
  void initState() {
    super.initState();
    widget.runner.addListener(_rebuild);
    widget.runner.decisionChanges.addListener(_recheck);
    _recheck();
    _started = true;
  }

  @override
  void didUpdateWidget(KubeRunnerButton old) {
    super.didUpdateWidget(old);
    if (!identical(old.runner, widget.runner)) {
      old.runner.removeListener(_rebuild);
      old.runner.decisionChanges.removeListener(_recheck);
      widget.runner.addListener(_rebuild);
      widget.runner.decisionChanges.addListener(_recheck);
    }
    final a = old.spec, b = widget.spec;
    if (!identical(old.runner, widget.runner) ||
        a.action != b.action ||
        a.verb != b.verb ||
        a.type != b.type ||
        a.namespace != b.namespace ||
        a.name != b.name ||
        a.rbacVerb != b.rbacVerb ||
        a.rbacSubresource != b.rbacSubresource) {
      _recheck();
    }
  }

  @override
  void dispose() {
    widget.runner.removeListener(_rebuild);
    widget.runner.decisionChanges.removeListener(_recheck);
    super.dispose();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  /// Hitung ulang alasannya; jawaban yang terlambat dari pertanyaan lama
  /// diabaikan.
  void _recheck() {
    final n = ++_asked;
    final spec = widget.spec;
    final blocked = widget.runner.blockedReason(spec);
    if (blocked != null) {
      _set(blocked, blocked: true);
      return;
    }
    unawaited(
      widget.runner.deniedReason(spec).then((reason) {
        if (mounted && n == _asked) _set(reason, blocked: false);
      }),
    );
  }

  bool _started = false;

  void _set(String? reason, {required bool blocked}) {
    if (!_started) {
      // Dari initState: build pertama memakainya langsung.
      _denied = reason;
      _blocked = blocked;
      return;
    }
    setState(() {
      _denied = reason;
      _blocked = blocked;
    });
  }

  bool _pressing = false;

  Future<void> _run() async {
    if (_pressing) return;
    if (widget.onPressed case final open?) {
      _pressing = true;
      try {
        await open();
      } finally {
        _pressing = false;
      }
      return;
    }
    final r = await widget.runner.run(context, widget.spec);
    widget.onResult?.call(r);
    if (mounted) _recheck();
  }

  @override
  Widget build(BuildContext context) => KubeActionButton(
    icon: widget.icon,
    label: widget.label,
    tooltip: widget.tooltip,
    deniedReason: _denied,
    canRecheck: !_blocked,
    busy: widget.runner.busy || widget.runner.preparing,
    onTap: () => unawaited(_run()),
  );
}
