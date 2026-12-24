// Tombol "Hapus" dan alurnya: keterangan akibat disiapkan (untuk PVC, PV
// yang terikat dibaca dulu), aksinya dijalankan lewat ActionRunner tab, lalu
// objeknya dibaca ulang untuk memastikan hasilnya: sudah hilang, sedang
// dihapus (finalizer), atau, bila server menolak dengan konflik, apakah
// objeknya memang sudah diganti atau berubah. Pesan galat server tidak
// dipercaya untuk itu (lihat catatan lab di kube_errors.dart): yang
// menentukan adalah uid dan resourceVersion hasil GET.
import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../kube/action_runner.dart';
import '../../kube/cluster_session.dart';
import '../../kube/delete_action.dart';
import '../../kube/kube_client.dart';
import '../../kube/kube_errors.dart';
import 'kube_action_button.dart';
import 'resource_summary.dart' show kubeToast;

String _meta(Map<String, dynamic>? o, String field) {
  final m = o?['metadata'];
  final v = m is Map ? m[field] : null;
  return v is String ? v : '';
}

const _gone = kObjectGoneReason;

/// Tombol "Hapus" di panel detail. Tetap terlihat bila tidak bisa, nonaktif
/// dengan alasan (sudah dihapus, sedang dihapus, tingkat, RBAC).
class DeleteButton extends StatelessWidget {
  const DeleteButton({
    super.key,
    required this.runner,
    required this.session,
    required this.type,
    required this.object,
    this.deleted = false,
    this.onRefreshed,
  });

  final ActionRunner runner;
  final ClusterSession session;
  final KubeResourceType type;
  final Map<String, dynamic> object;
  final bool deleted;

  /// Lihat [runDelete].
  final ValueChanged<Map<String, dynamic>?>? onRefreshed;

  static const _key = Key('kube.delete');
  static const _label = 'Hapus';
  static const _tooltip = 'Hapus objek ini (Ctrl+D di tabel)';

  @override
  Widget build(BuildContext context) {
    final refusal = deleted ? _gone : deleteRefusal(object);
    if (refusal != null) {
      return KubeActionButton(
        key: _key,
        icon: Icons.delete_outline_rounded,
        label: _label,
        tooltip: _tooltip,
        deniedReason: refusal,
        onTap: () {},
      );
    }
    return KubeRunnerButton(
      key: _key,
      runner: runner,
      spec: deleteSpec(type, object),
      icon: Icons.delete_outline_rounded,
      label: _label,
      tooltip: _tooltip,
      onPressed: () => runDelete(
        context,
        runner: runner,
        session: session,
        type: type,
        object: object,
        onRefreshed: onRefreshed,
      ),
    );
  }
}

/// Hapus [object] lewat [runner]: hanya membuka dialog konfirmasinya; tidak
/// ada yang terkirim sebelum pengguna menyetujui dry-run.
///
/// [checkFirst] (Ctrl+D dari tabel): tingkat, mode global, dan RBAC
/// diperiksa dulu, dan penolakannya tampil sebagai pemberitahuan singkat
/// tanpa dialog.
///
/// Sesudah aksinya selesai atau ditolak karena konflik, objeknya dibaca
/// ulang dan [onRefreshed] menerima isinya kini (null = sudah tidak ada),
/// agar panel detail tidak menunggu watch.
Future<void> runDelete(
  BuildContext context, {
  required ActionRunner runner,
  required ClusterSession session,
  required KubeResourceType type,
  required Map<String, dynamic> object,
  ValueChanged<Map<String, dynamic>?>? onRefreshed,
  bool checkFirst = false,
}) async {
  // Klik kedua selagi alur yang sama (atau lain) bersiap: tombolnya sudah
  // sibuk, jadi diabaikan tanpa pesan.
  final ready = runner.beginPrepare();
  if (ready == null) return;
  try {
    await _runDelete(
      ready,
      context,
      runner: runner,
      session: session,
      type: type,
      object: object,
      onRefreshed: onRefreshed,
      checkFirst: checkFirst,
    );
  } finally {
    ready();
  }
}

/// Isi [runDelete]. [ready] dipanggil begitu bacaan awalnya selesai, sebelum
/// dialog pertama.
Future<void> _runDelete(
  VoidCallback ready,
  BuildContext context, {
  required ActionRunner runner,
  required ClusterSession session,
  required KubeResourceType type,
  required Map<String, dynamic> object,
  ValueChanged<Map<String, dynamic>?>? onRefreshed,
  bool checkFirst = false,
}) async {
  if (runner.busy) {
    kubeToast(context, kTabBusyMessage);
    return;
  }
  if (deleteRefusal(object) case final refusal?) {
    kubeToast(
      context,
      'Tidak bisa menghapus: $refusal',
      duration: const Duration(seconds: 4),
    );
    return;
  }
  if (checkFirst) {
    final probe = deleteSpec(type, object);
    final reason =
        runner.blockedReason(probe) ?? await runner.deniedReason(probe);
    if (!context.mounted) return;
    if (reason != null) {
      kubeToast(
        context,
        'Tidak bisa menghapus: $reason',
        duration: const Duration(seconds: 4),
      );
      return;
    }
  }

  // PVC: reclaimPolicy PV yang terikat menentukan nasib datanya.
  Map<String, dynamic>? volume;
  final volumeName = switch (object['spec']) {
    final Map s
        when type.group.isEmpty && type.kind == 'PersistentVolumeClaim' =>
      s['volumeName'],
    _ => null,
  };
  final client = session.client;
  if (volumeName is String && volumeName.isNotEmpty && client != null) {
    final pvType =
        session.discovery?.byPlural('', 'persistentvolumes') ??
        const KubeResourceType(
          group: '',
          version: 'v1',
          kind: 'PersistentVolume',
          plural: 'persistentvolumes',
          namespaced: false,
        );
    try {
      volume = await client
          .getJson(pvType.path(name: volumeName))
          .timeout(const Duration(seconds: 5));
    } catch (_) {
      // Tanpa PV: keterangannya umum.
    }
    if (!context.mounted) return;
  }

  ready();
  bool staleOf(ActionResult r) =>
      r is ActionFailed && r.failure.kind == KubeFailureKind.conflict;
  // Selesai tanpa catatan bermasalah atau peringatan, dan konflik: satu
  // pemberitahuan dari sini sesudah dibaca ulang, bukan toast runner lalu
  // toast ini (atau dialog lalu toast).
  final spec =
      deleteSpec(
        type,
        object,
        consequences: deleteConsequences(type, object, boundVolume: volume),
      ).shownBy(
        (r) =>
            staleOf(r) ||
            (r is ActionDone &&
                r.logProblem == null &&
                r.result.warnings.isEmpty),
      );
  final result = await runner.run(context, spec);
  final stale = staleOf(result);
  if (result is! ActionDone && !stale) return;
  if (!context.mounted) return;

  final what = '${type.kind} ${spec.name}';
  // Bila tidak bisa dibaca ulang: tetap satu pemberitahuan.
  final fallback = stale
      ? '$what tidak dihapus: objeknya berubah di server sejak dilihat. '
            'Lihat perubahannya, lalu ulangi bila masih perlu.'
      : '$what sudah diminta dihapus.';

  // Baca ulang: GET saja, tanpa izin pengubah.
  final now = session.client;
  if (now == null) {
    if (spec.selfShown?.call(result) ?? false) kubeToast(context, fallback);
    return;
  }
  Map<String, dynamic>? latest;
  var gone = false;
  try {
    latest = await now.getJson(
      type.path(namespace: spec.namespace, name: spec.name),
    );
  } catch (e) {
    gone = describeKubeError(e).kind == KubeFailureKind.notFound;
    if (!gone) {
      if (context.mounted && (spec.selfShown?.call(result) ?? false)) {
        kubeToast(context, fallback);
      }
      return;
    }
  }
  if (!context.mounted) return;
  onRefreshed?.call(latest);

  final sameObject = _meta(latest, 'uid') == _meta(object, 'uid');
  final String message;
  if (!stale) {
    message = gone
        ? '$what sudah dihapus.'
        : !sameObject
        ? '$what sudah dihapus; objek baru bernama sama sudah dibuat lagi.'
        : switch (latest == null ? null : deletingOf(latest)) {
            final d? => deletingText(type, d),
            null => '$what sudah diminta dihapus.',
          };
  } else {
    message = gone
        ? '$what tidak dihapus dari sini: objeknya sudah tidak ada di server.'
        : !sameObject
        ? '$what tidak dihapus: objeknya sudah diganti dengan objek baru '
              'bernama sama. Periksa yang baru dulu bila memang ingin '
              'menghapusnya.'
        : _meta(latest, 'resourceVersion') != _meta(object, 'resourceVersion')
        ? '$what tidak dihapus: objeknya sudah berubah sejak dilihat. Lihat '
              'perubahannya, lalu ulangi bila masih perlu.'
        : '$what tidak dihapus: server menolak karena konflik. Coba lagi.';
  }
  kubeToast(context, message, duration: const Duration(seconds: 5));
}
