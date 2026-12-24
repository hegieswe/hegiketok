// Dialog container debug ephemeral: image (bawaan busybox:1.36, diingat per
// cluster), container sasaran untuk berbagi proses, dan keterangan bahwa
// container debug tetap ada di pod sampai pod dihapus. Hanya memilih; izin,
// dry-run, dan catatan aksi menyusul lewat ActionRunner.
import 'package:material_ui/material_ui.dart';

import '../../kube/action_runner.dart';
import '../../kube/debug_container.dart';
import '../../theme/app_theme.dart';
import 'scale_dialog.dart' show DialogFooter, DialogHeader, WorkloadNote;

/// Pilihan pengguna di [showDebugDialog].
class DebugChoice {
  const DebugChoice({required this.image, this.target});
  final String image;

  /// Container sasaran berbagi proses; null = tanpa.
  final String? target;
}

/// Tanyakan image dan container sasaran untuk container debug di [pod].
/// [targets]: container biasa pod itu; [target] yang dipilihkan. null = batal.
Future<DebugChoice?> showDebugDialog(
  BuildContext context, {
  required String cluster,
  required String namespace,
  required String pod,
  required List<String> targets,
  String? target,
  required String image,
  bool production = false,
  ActionRunner? runner,
  KubeActionSpec Function()? probe,
}) => showDialog<DebugChoice>(
  context: context,
  builder: (_) => DebugDialog(
    cluster: cluster,
    namespace: namespace,
    pod: pod,
    targets: targets,
    target: target,
    image: image,
    production: production,
    runner: runner,
    probe: probe,
  ),
);

class DebugDialog extends StatefulWidget {
  const DebugDialog({
    super.key,
    required this.cluster,
    required this.namespace,
    required this.pod,
    required this.targets,
    this.target,
    required this.image,
    this.production = false,
    this.runner,
    this.probe,
  });

  final String cluster;
  final String namespace;
  final String pod;
  final List<String> targets;
  final String? target;
  final String image;
  final bool production;

  /// Bila keduanya ada: Lanjut nonaktif dengan alasannya selama aksinya
  /// ditolak (tingkat dinaikkan, mode hanya-baca global, sambungan putus).
  final ActionRunner? runner;
  final KubeActionSpec Function()? probe;

  @override
  State<DebugDialog> createState() => _DebugDialogState();
}

class _DebugDialogState extends State<DebugDialog> {
  late final _image = TextEditingController(text: widget.image);
  late String? _target = widget.targets.contains(widget.target)
      ? widget.target
      : widget.targets.firstOrNull;

  @override
  void dispose() {
    _image.dispose();
    super.dispose();
  }

  String get _text => _image.text.trim();

  void _submit() {
    if (checkDebugImage(_text) != null) return;
    Navigator.of(context).pop(DebugChoice(image: _text, target: _target));
  }

  @override
  Widget build(BuildContext context) {
    final problem = _image.text.isEmpty ? null : checkDebugImage(_text);
    return Dialog(
      key: const Key('kube.debug.dialog'),
      insetPadding: const EdgeInsets.all(24),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: 500,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DialogHeader(
              icon: Icons.bug_report_outlined,
              title: 'Container debug di pod ${widget.pod}',
              subtitle: '${widget.namespace} · ${widget.cluster}',
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    WorkloadNote(
                      key: const Key('kube.debug.permanent'),
                      color: widget.production
                          ? AppTheme.danger
                          : AppTheme.warning,
                      icon: Icons.push_pin_outlined,
                      text:
                          'Container debug tetap ada di pod sampai pod '
                          'dihapus: ia tidak bisa dilepas lagi. Setelah shell '
                          'debug keluar, container-nya berhenti dan tidak bisa '
                          'dijalankan lagi.',
                    ),
                    const SizedBox(height: 14),
                    _label('Image'),
                    const SizedBox(height: 6),
                    TextField(
                      key: const Key('kube.debug.image'),
                      controller: _image,
                      autofocus: true,
                      autocorrect: false,
                      enableSuggestions: false,
                      onChanged: (_) => setState(() {}),
                      onSubmitted: (_) => _submit(),
                      style: TextStyle(
                        color: AppTheme.textPrimary,
                        fontFamily: 'Menlo',
                        fontSize: 13,
                      ),
                      decoration: const InputDecoration(isDense: true),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      problem ??
                          'Image punya shell sendiri, mis. $kDebugDefaultImage. '
                              'Ditarik oleh node pod ini; diingat untuk cluster '
                              'ini.',
                      key: const Key('kube.debug.imageHint'),
                      style: TextStyle(
                        color: problem == null
                            ? AppTheme.textFaint
                            : AppTheme.danger,
                        fontSize: 12,
                      ),
                    ),
                    const SizedBox(height: 14),
                    _label('Berbagi proses dengan'),
                    const SizedBox(height: 6),
                    for (final t in [...widget.targets, null]) _targetRow(t),
                    const SizedBox(height: 4),
                    Text(
                      'Proses container sasaran terlihat dari container '
                      'debug (mis. lewat ps), bila runtime cluster mendukung.',
                      style: TextStyle(color: AppTheme.textFaint, fontSize: 12),
                    ),
                  ],
                ),
              ),
            ),
            DialogFooter(
              cancelKey: const Key('kube.debug.cancel'),
              onCancel: () => Navigator.of(context).pop(),
              submitKey: const Key('kube.debug.submit'),
              submitLabel: 'Lanjut…',
              onSubmit: checkDebugImage(_text) == null ? _submit : null,
              runner: widget.runner,
              probe: widget.probe,
            ),
          ],
        ),
      ),
    );
  }

  Widget _label(String text) => Text(
    text,
    style: TextStyle(
      color: AppTheme.textMuted,
      fontSize: 12,
      fontWeight: FontWeight.w600,
    ),
  );

  Widget _targetRow(String? t) {
    final selected = _target == t;
    return InkWell(
      key: Key('kube.debug.target.${t ?? '-'}'),
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      onTap: () => setState(() => _target = t),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 4),
        child: Row(
          children: [
            Icon(
              selected
                  ? Icons.radio_button_checked_rounded
                  : Icons.radio_button_unchecked_rounded,
              size: 16,
              color: selected ? AppTheme.accent : AppTheme.textFaint,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                t ?? 'Tanpa berbagi proses',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: AppTheme.textPrimary,
                  fontSize: 12.5,
                  fontFamily: t == null ? null : 'Menlo',
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Tanda "DEBUG" di bilah shell container debug.
class DebugTag extends StatelessWidget {
  const DebugTag({super.key});

  @override
  Widget build(BuildContext context) {
    Theme.of(context); // warna AppTheme ikut tema
    return Tooltip(
      message:
          'Shell di container debug ephemeral. Container-nya tetap ada di pod '
          'sampai pod dihapus.',
      child: Container(
        key: const Key('kube.shell.debugTag'),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
          color: AppTheme.warning.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(AppTheme.rSm),
          border: Border.all(color: AppTheme.warning.withValues(alpha: 0.45)),
        ),
        child: Text(
          'DEBUG',
          style: TextStyle(
            color: AppTheme.textPrimary,
            fontSize: 10.5,
            fontWeight: FontWeight.w800,
            letterSpacing: 0.6,
          ),
        ),
      ),
    );
  }
}
