// Hapus objek (spec 4, 7.2, 7.3 "Aksi"), sebagai fungsi murni yang
// menghasilkan [KubeActionSpec]. Dijalankan lewat ActionRunner tab (RBAC →
// izin → catatan → dry-run → permintaan nyata), tidak pernah langsung ke
// `KubeClient.mutate`.
//
// - Satu objek per aksi: satu klik salah tidak boleh menghapus banyak objek
//   (tidak ada hapus banyak sekaligus).
// - Selalu [KubeAction.destructive]: konfirmasi tegas di Hati-hati, ketik
//   nama di Produksi. Untuk Namespace yang diketik nama namespace-nya
//   (targetnya tingkat cluster, namanya nama namespace).
// - Prasyarat `uid` dan `resourceVersion` objek yang dilihat: objek
//   pengganti bernama sama, atau objek yang berubah sejak dilihat, ditolak
//   API server dengan 409 dan tidak ada yang terhapus (dicek di lab).
// - `propagationPolicy: Background`: objek miliknya dihapus garbage
//   collector sesudahnya, seperti bawaan kubectl.
// - Tidak ada hapus paksa (grace period 0) dan tidak ada pelepasan
//   finalizer: objek yang menunggu finalizer tampil "sedang dihapus".
import 'action_runner.dart';
import 'kube_client.dart';
import 'protection.dart';

Map<String, dynamic> _map(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : const {};

String _str(Object? v) => v is String ? v : '';

Map<String, dynamic> _meta(Map<String, dynamic> o) => _map(o['metadata']);

String _name(Map<String, dynamic> o) => _str(_meta(o)['name']);

String? _namespace(Map<String, dynamic> o) {
  final ns = _meta(o)['namespace'];
  return ns is String && ns.isNotEmpty ? ns : null;
}

/// Nilai metadata [field] yang wajib ada; [ArgumentError] bila kosong
/// (tanpanya tidak ada prasyarat, jadi permintaan tidak dibuat).
String _required(Map<String, dynamic> o, String field) {
  final v = _meta(o)[field];
  if (v is! String || v.isEmpty) {
    throw ArgumentError('objeknya tidak membawa $field');
  }
  return v;
}

bool _is(KubeResourceType t, String group, String kind) =>
    t.group == group && t.kind == kind;

/// Tombol "Hapus" ditawarkan untuk [t]: hanya bila discovery menyebut verb
/// `delete` untuknya.
bool deleteOffered(KubeResourceType t) => t.supports('delete');

/// Pemilik pengendali [o] (`ownerReferences` dengan `controller: true`):
/// (kind, nama), atau null.
(String, String)? _controller(Map<String, dynamic> o) {
  final refs = _meta(o)['ownerReferences'];
  if (refs is! List) return null;
  for (final r in refs) {
    if (r is Map && r['controller'] == true) {
      final kind = _str(r['kind']);
      final name = _str(r['name']);
      if (kind.isNotEmpty && name.isNotEmpty) return (kind, name);
    }
  }
  return null;
}

const _podControllers = {'ReplicaSet', 'StatefulSet', 'DaemonSet', 'Job'};

/// Akibat menghapus [obj], satu kalimat per butir, untuk dialog
/// konfirmasi. [boundVolume]: PV yang terikat ke PVC [obj], bila sudah
/// dibaca; tanpanya keterangan datanya umum.
List<String> deleteConsequences(
  KubeResourceType t,
  Map<String, dynamic> obj, {
  Map<String, dynamic>? boundVolume,
}) {
  final name = _name(obj);
  final spec = _map(obj['spec']);
  final owner = _controller(obj);
  final out = <String>[];

  if (_is(t, '', 'Pod')) {
    if (owner case (final kind, final by) when _podControllers.contains(kind)) {
      out.add(
        kind == 'Job'
            ? 'Pod ini akan dibuat ulang oleh Job $by bila Job-nya belum '
                  'selesai.'
            : 'Pod ini akan dibuat ulang oleh $kind $by'
                  '${kind == 'StatefulSet' ? ' dengan nama yang sama' : ''}.',
      );
    } else if (owner case (final kind, final by)) {
      out.add('Pod ini dimiliki $kind $by, yang mungkin membuatnya ulang.');
    } else {
      out.add(
        'Pod ini tidak punya pemilik, jadi tidak dibuat ulang: setelah '
        'dihapus, pod-nya hilang.',
      );
    }
    final grace = spec['terminationGracePeriodSeconds'];
    out.add(
      'Container-nya dihentikan dulu dengan masa tenggang '
      '${grace is int ? grace : 30} detik.',
    );
    return out;
  }

  if (_is(t, '', 'Namespace')) {
    return [
      'Semua isi namespace $name ikut terhapus: pod, Deployment, Service, '
          'ConfigMap, Secret, PVC, dan objek lain di dalamnya. Tidak bisa '
          'dibatalkan.',
      'Selama dihapus, namespace-nya berstatus Terminating dan tidak bisa '
          'diisi objek baru.',
    ];
  }

  if (_is(t, '', 'PersistentVolume')) {
    out.add(_reclaim(_str(spec['persistentVolumeReclaimPolicy']), 'PV ini'));
    final claim = _map(spec['claimRef']);
    if (_str(claim['name']).isNotEmpty) {
      out.add(
        'PV ini masih terikat ke PVC ${_str(claim['namespace'])}/'
        '${_str(claim['name'])}. Selama PVC itu ada, penghapusannya menunggu.',
      );
    }
    return out;
  }

  if (_is(t, '', 'PersistentVolumeClaim')) {
    final volume = _str(spec['volumeName']);
    if (volume.isEmpty) {
      out.add(
        'PVC ini belum terikat ke volume, jadi tidak ada data yang ikut '
        'terhapus.',
      );
    } else {
      final policy = boundVolume == null
          ? ''
          : _str(_map(boundVolume['spec'])['persistentVolumeReclaimPolicy']);
      out.add(
        policy.isEmpty
            ? 'PVC ini terikat ke PV $volume. Datanya bisa ikut hilang, '
                  'tergantung reclaimPolicy PV itu (bawaan StorageClass '
                  'umumnya Delete).'
            : _reclaim(policy, 'PV $volume yang terikat ke PVC ini'),
      );
      out.add(
        'Bila masih dipakai pod, penghapusannya menunggu sampai pod itu tidak '
        'memakainya lagi.',
      );
    }
    return out;
  }

  if (_is(t, 'apps', 'ReplicaSet') && owner?.$1 == 'Deployment') {
    out.add('ReplicaSet ini akan dibuat ulang oleh Deployment ${owner!.$2}.');
  }
  if (_is(t, 'batch', 'CronJob')) {
    out.add(
      'Jadwalnya berhenti. Job dan pod miliknya ikut dihapus di latar '
      'belakang.',
    );
  } else if (t.group == 'apps' &&
          const {
            'Deployment',
            'StatefulSet',
            'DaemonSet',
            'ReplicaSet',
          }.contains(t.kind) ||
      _is(t, 'batch', 'Job')) {
    out.add(
      'Pod miliknya ikut dihapus di latar belakang (propagationPolicy '
      'Background).',
    );
  }
  return out;
}

String _reclaim(String policy, String what) => switch (policy) {
  'Delete' =>
    '$what ber-reclaimPolicy Delete: volume di penyimpanannya ikut dihapus, '
        'dan datanya hilang permanen.',
  'Retain' =>
    '$what ber-reclaimPolicy Retain: datanya tetap ada di penyimpanan, '
        'tetapi harus dibersihkan atau dipasang ulang secara manual.',
  'Recycle' => '$what ber-reclaimPolicy Recycle: isi volumenya dikosongkan.',
  _ =>
    '$what: reclaimPolicy-nya tidak diketahui, jadi datanya bisa ikut '
        'hilang.',
};

/// Penghapusan yang sedang berjalan: objek sudah punya `deletionTimestamp`
/// tetapi masih ada, menunggu [finalizers] (atau masa tenggang pod
/// [graceSeconds]).
class Deleting {
  const Deleting({required this.finalizers, this.graceSeconds});
  final List<String> finalizers;
  final int? graceSeconds;
}

/// [Deleting] untuk [obj], atau null bila tidak sedang dihapus.
Deleting? deletingOf(Map<String, dynamic> obj) {
  final m = _meta(obj);
  if (_str(m['deletionTimestamp']).isEmpty) return null;
  final f = m['finalizers'];
  final grace = m['deletionGracePeriodSeconds'];
  return Deleting(
    finalizers: [
      if (f is List)
        for (final x in f)
          if (x is String && x.isNotEmpty) x,
    ],
    graceSeconds: grace is int ? grace : null,
  );
}

/// Keterangan [d] untuk panel detail.
String deletingText(KubeResourceType t, Deleting d) {
  if (d.finalizers.isNotEmpty) {
    return 'Objek ini sedang dihapus: menunggu finalizer '
        '${d.finalizers.join(', ')} selesai. Pengendali yang memasangnya '
        'yang melepasnya; dari sini tidak ada yang perlu dilakukan.';
  }
  if (_is(t, '', 'Pod')) {
    return 'Pod ini sedang dihapus: menunggu container-nya berhenti'
        '${d.graceSeconds == null ? '' : ' (masa tenggang ${d.graceSeconds} '
                  'detik)'}.';
  }
  return 'Objek ini sedang dihapus: menunggu server menyelesaikannya.';
}

/// Alasan [obj] tidak bisa dihapus dari sini; null = bisa.
String? deleteRefusal(Map<String, dynamic> obj) => deletingOf(obj) == null
    ? null
    : 'Objek ini sudah sedang dihapus; tinggal menunggu penghapusannya '
          'selesai.';

/// Hapus [obj] bertipe [t]: DELETE dengan prasyarat `uid` dan
/// `resourceVersion` objek yang dilihat, `propagationPolicy: Background`.
/// [consequences] (dari [deleteConsequences]) tampil di dialog. Tanpa uid
/// atau resourceVersion permintaannya tidak dibuat ([ArgumentError] dari
/// `build`, dilaporkan ActionRunner sebagai "tidak bisa disiapkan").
KubeActionSpec deleteSpec(
  KubeResourceType t,
  Map<String, dynamic> obj, {
  List<String> consequences = const [],
}) {
  final name = _name(obj);
  final ns = t.namespaced ? _namespace(obj) : null;
  final what = '${t.kind} $name';
  return KubeActionSpec(
    action: KubeAction.destructive,
    verb: 'delete',
    type: t,
    namespace: ns,
    name: name,
    title: 'Hapus $what',
    summary: _is(t, '', 'Namespace')
        ? 'Namespace $name dan seluruh isinya dihapus dari cluster.'
        : ns == null
        ? '$what dihapus dari cluster.'
        : '$what dihapus dari namespace $ns.',
    details: [
      ...consequences,
      'Bila objeknya sudah diganti atau berubah sejak dilihat, server '
          'menolaknya dan tidak ada yang dihapus.',
    ],
    logNote: 'propagasi Background',
    build: () => MutationRequest.delete(
      t,
      namespace: ns,
      name: name,
      uid: _required(obj, 'uid'),
      resourceVersion: _required(obj, 'resourceVersion'),
    ),
  );
}
