// Tombol aksi CronJob di panel detail: Suspend/Resume dan "Jalankan
// sekarang", lewat ActionRunner tab. Yang tidak bisa tetap terlihat,
// nonaktif dengan alasan.
import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../kube/action_runner.dart';
import '../../kube/cronjob_actions.dart';
import '../../kube/kube_client.dart';
import 'kube_action_button.dart';

/// Tombol CronJob [object] (mentah). [deleted]: objeknya sudah dihapus,
/// tombolnya nonaktif dengan alasan. [onOpenLogs]: buka log Job yang baru
/// dibuat; null = pemberitahuannya tanpa tombol "Buka log".
List<Widget> cronJobButtons({
  required ActionRunner runner,
  required KubeResourceType type,
  required Map<String, dynamic> object,
  required bool deleted,
  void Function(KubeResourceType type, Map<String, dynamic> object)? onOpenLogs,
}) => [
  CronJobSuspendButton(
    runner: runner,
    type: type,
    object: object,
    deleted: deleted,
  ),
  _button(
    key: const Key('kube.cronjob.run'),
    runner: runner,
    deleted: deleted,
    icon: Icons.play_circle_outline_rounded,
    label: 'Jalankan sekarang',
    tooltip: 'Buat Job baru dari template CronJob ini sekarang',
    // Hanya untuk alasan penolakan (tingkat, mode global, RBAC create
    // jobs); nama Job yang sebenarnya dibuat baru tiap klik.
    probe: runNowSpec(object, 'xxxxx', cronJobType: type),
    onPressed: (context) => _runNow(context, runner, type, object, onOpenLogs),
  ),
];

Widget _button({
  required Key key,
  required ActionRunner runner,
  required bool deleted,
  required IconData icon,
  required String label,
  required String tooltip,
  required KubeActionSpec probe,
  required Future<void> Function(BuildContext context) onPressed,
}) => deleted
    ? KubeActionButton(
        key: key,
        icon: icon,
        label: label,
        tooltip: tooltip,
        deniedReason: kObjectGoneReason,
        onTap: () {},
      )
    : Builder(
        key: key,
        builder: (context) => KubeRunnerButton(
          runner: runner,
          spec: probe,
          icon: icon,
          label: label,
          tooltip: tooltip,
          onPressed: () => onPressed(context),
        ),
      );

/// Suspend atau Resume, dengan jadwal berikutnya di tooltip. Dibangun ulang
/// tiap 30 detik agar "dalam N menit" tidak basi selama panel terbuka.
class CronJobSuspendButton extends StatefulWidget {
  const CronJobSuspendButton({
    super.key,
    required this.runner,
    required this.type,
    required this.object,
    required this.deleted,
  });

  final ActionRunner runner;
  final KubeResourceType type;
  final Map<String, dynamic> object;
  final bool deleted;

  @override
  State<CronJobSuspendButton> createState() => _CronJobSuspendButtonState();
}

class _CronJobSuspendButtonState extends State<CronJobSuspendButton> {
  late final Timer _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 30), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final object = widget.object;
    final type = widget.type;
    final suspended = isSuspended(object);
    final now = DateTime.now();
    final next = describeNextRun(nextRunOf(object, now), now);
    return _button(
      key: const Key('kube.cronjob.suspend'),
      runner: widget.runner,
      deleted: widget.deleted,
      icon: suspended ? Icons.play_arrow_rounded : Icons.pause_rounded,
      label: suspended ? 'Resume' : 'Suspend',
      tooltip: suspended
          ? 'Di-suspend. Resume: Job terjadwal dibuat lagi.\n'
                '${next.replaceFirst('Jadwal berikutnya', 'Bila di-resume, jadwal berikutnya')}'
          : 'Hentikan sementara pembuatan Job terjadwal.\n$next',
      probe: suspendSpec(object, suspend: !suspended, type: type, now: now),
      // Jadwal berikutnya dihitung saat diklik, bukan saat panel dibangun.
      onPressed: (context) => widget.runner.run(
        context,
        suspendSpec(object, suspend: !suspended, type: type),
      ),
    );
  }
}

Future<void> _runNow(
  BuildContext context,
  ActionRunner runner,
  KubeResourceType type,
  Map<String, dynamic> cronJob,
  void Function(KubeResourceType type, Map<String, dynamic> object)? onOpenLogs,
) async {
  final spec = runNowSpec(cronJob, manualJobSuffix(), cronJobType: type);
  final result = await runner.run(context, spec);
  if (result is! ActionDone || !context.mounted) return;
  final job = result.result.object;
  final meta = cronJob['metadata'];
  final name = meta is Map ? '${meta['name'] ?? ''}' : '';
  // Menggantikan toast "selesai" dari runner. Peringatan server sudah
  // tampil di dialog hasil runner.
  ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text('Job ${spec.name} dibuat dari CronJob $name.'),
        duration: const Duration(seconds: 8),
        behavior: SnackBarBehavior.floating,
        // Dengan tombol aksi, SnackBar bawaannya menetap sampai disentuh;
        // pemberitahuan ini harus hilang sendiri.
        persist: false,
        showCloseIcon: true,
        action: onOpenLogs == null || job == null
            ? null
            : SnackBarAction(
                key: const Key('kube.cronjob.openLogs'),
                label: 'Buka log',
                onPressed: () => onOpenLogs(kJobType, job),
              ),
      ),
    );
}
