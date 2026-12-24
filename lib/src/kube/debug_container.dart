// Container debug ephemeral (spec 7.3 Shell, §12): untuk image tanpa shell,
// seperti `kubectl debug`. Tanpa UI.
//
// - Ditambahkan lewat strategic merge patch ke subresource
//   `ephemeralcontainers`, dengan `metadata.uid` sebagai prasyarat seperti
//   restart (bukan resourceVersion: status pod berubah terus, dan menambah
//   container bersifat aditif). Dicek di lab k3s v1.31.5: uid lain di body
//   ditolak 422 "field is immutable" pada metadata.uid, juga di subresource
//   ini. Nama yang sudah dipakai ditolak 422 (container ephemeral tidak bisa
//   diubah).
// - Aksi pengubah: lewat `ActionRunner` (RBAC `patch pods/ephemeralcontainers`,
//   izin, dry-run, catatan). Di Produksi yang diketik nama pod.
// - Shell ke dalamnya lewat `pods/attach` dengan izin `shell` tersendiri,
//   tidak pernah memakai izin pengubah tadi.
// - Container debug tidak bisa dilepas lagi dari pod; ia tetap tercatat di
//   spec pod sampai podnya dihapus. Prosesnya berhenti saat shell-nya keluar
//   dan tidak bisa dijalankan lagi.
import 'dart:async';
import 'dart:math';

import 'action_runner.dart';
import 'kube_client.dart';
import 'kube_errors.dart';
import 'log_lines.dart' show sanitizeLogText;
import 'protection.dart';

/// Image bawaan, sama dengan contoh `kubectl debug`.
const kDebugDefaultImage = 'busybox:1.36';

/// Batas menunggu container debug berjalan setelah ditambahkan.
const kDebugWaitLimit = Duration(minutes: 2);

const _prefix = 'debugger-';

const _podType = KubeResourceType(
  group: '',
  version: 'v1',
  kind: 'Pod',
  plural: 'pods',
  namespaced: true,
);

Map<String, dynamic> _map(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : const {};

List<Map<String, dynamic>> _maps(Object? v) => [
  if (v is List)
    for (final e in v)
      if (e is Map) e.cast<String, dynamic>(),
];

String _str(Object? v) => v is String ? v : '';

Map<String, dynamic> _meta(Map<String, dynamic> o) => _map(o['metadata']);

/// Nama semua container [pod]: biasa, init, dan ephemeral. Nama container
/// debug baru tidak boleh sama dengan salah satunya.
Set<String> podContainerNames(Map<String, dynamic> pod) {
  final spec = _map(pod['spec']);
  return {
    for (final key in ['containers', 'initContainers', 'ephemeralContainers'])
      for (final c in _maps(spec[key]))
        if (_str(c['name']).isNotEmpty) _str(c['name']),
  };
}

/// Container yang bisa dijadikan sasaran berbagi proses: container biasa
/// (`spec.containers`), berurutan.
List<String> debugTargets(Map<String, dynamic> pod) => [
  for (final c in _maps(_map(pod['spec'])['containers']))
    if (_str(c['name']).isNotEmpty) _str(c['name']),
];

const _alphabet = 'bcdfghjklmnpqrstvwxz2456789';

/// `debugger-<5 karakter>`, dari abjad `generateName` Kubernetes, unik
/// terhadap [podContainerNames].
String newDebugContainerName(Map<String, dynamic> pod, [Random? random]) {
  final r = random ?? Random.secure();
  final taken = podContainerNames(pod);
  while (true) {
    final name =
        _prefix +
        String.fromCharCodes([
          for (var i = 0; i < 5; i++)
            _alphabet.codeUnitAt(r.nextInt(_alphabet.length)),
        ]);
    if (!taken.contains(name)) return name;
  }
}

/// Alasan server [v] tidak mendukung container debug; null = didukung atau
/// belum diketahui (galatnya tampil saat dry-run). Sebelum 1.23 fiturnya
/// alpha dan subresource-nya berbentuk lain.
String? debugUnsupportedReason(KubeVersion? v) {
  if (v == null || v.major != 1 || v.minor >= 23) return null;
  return 'Server ini Kubernetes ${v.gitVersion}; container debug ephemeral '
      'butuh Kubernetes 1.23 atau lebih baru.';
}

final _imagePattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._/:@-]*$');

/// Masalah pada nama image [image] untuk pengguna; null = boleh dipakai.
String? checkDebugImage(String image) {
  if (image.isEmpty) return 'Isi nama image.';
  if (image.length > 512 || !_imagePattern.hasMatch(image)) {
    return 'Nama image tidak sah: tanpa spasi, contoh busybox:1.36 atau '
        'registry.contoh.id/alat/debug:1.';
  }
  // @ hanya untuk digest di ujung. `pengguna:sandi@registry/...` bukan
  // nama image, dan sandinya akan ikut tercatat di catatan aksi.
  if (image.contains('@') && !_digestSuffix.hasMatch(image)) {
    return 'Nama image tidak boleh memuat nama pengguna atau sandi. Tanda @ '
        'hanya untuk digest di ujung, contoh busybox@sha256:….';
  }
  return null;
}

final _digestSuffix = RegExp(
  r'^[^@]+@[A-Za-z][A-Za-z0-9+._-]*:[0-9a-fA-F]{32,}$',
);

/// Tambahkan container debug [name] dari [image] ke [pod] (objek mentah).
/// [targetContainer]: container yang prosesnya ikut terlihat (berbagi
/// namespace proses); null = tanpa. Tanpa `command`: perintah bawaan image.
KubeActionSpec debugSpec(
  Map<String, dynamic> pod, {
  required String image,
  String? targetContainer,
  required String name,
}) {
  final meta = _meta(pod);
  final podName = _str(meta['name']);
  final ns = _str(meta['namespace']);
  return KubeActionSpec(
    action: KubeAction.mutate,
    verb: 'patch',
    type: _podType,
    namespace: ns.isEmpty ? null : ns,
    name: podName,
    title: 'Jalankan container debug di pod $podName',
    summary:
        'Container debug $name dari image $image ditambahkan ke pod $podName, '
        'lalu shell-nya dibuka di dock. Container debug tetap ada di pod '
        'sampai pod dihapus: ia tidak bisa dilepas lagi.',
    details: [
      if (targetContainer != null)
        'Berbagi proses dengan container $targetContainer: prosesnya terlihat '
            'dari container debug, bila runtime cluster mendukung.'
      else
        'Tanpa container sasaran: proses container lain tidak terlihat.',
      'Image ditarik oleh node pod ini. Registry privat butuh imagePullSecrets '
          'di pod.',
      'Setelah shell debug keluar, container-nya berhenti dan tidak bisa '
          'dijalankan lagi; jalankan container debug baru bila perlu.',
      'Semua yang diketik dan tampil di shell debug ikut tercatat di log '
          'container $name.',
      'Bila pod $podName sudah diganti pod baru bernama sama sejak dilihat, '
          'server menolaknya dan tidak ada yang diubah.',
    ],
    logNote:
        'container=$name image=$image'
        '${targetContainer == null ? '' : ' target=$targetContainer'}',
    build: () {
      final uid = meta['uid'];
      if (uid is! String || uid.isEmpty) {
        throw ArgumentError('objeknya tidak membawa uid');
      }
      if (checkDebugImage(image) case final why?) throw ArgumentError(why);
      if (targetContainer != null &&
          !debugTargets(pod).contains(targetContainer)) {
        throw ArgumentError('container $targetContainer tidak ada di pod ini');
      }
      if (!name.startsWith(_prefix) || podContainerNames(pod).contains(name)) {
        throw ArgumentError('nama container debug sudah dipakai');
      }
      return MutationRequest.patch(
        _podType,
        namespace: ns.isEmpty ? null : ns,
        name: podName,
        subresource: 'ephemeralcontainers',
        patch: PatchKind.strategic,
        body: {
          'metadata': {'uid': uid},
          'spec': {
            'ephemeralContainers': [
              {
                'name': name,
                'image': image,
                'targetContainerName': ?targetContainer,
                'stdin': true,
                'tty': true,
              },
            ],
          },
        },
      );
    },
  );
}

/// Keadaan container debug yang ditunggu.
sealed class DebugWait {
  const DebugWait();
}

/// Berjalan: shell-nya bisa dibuka.
class DebugRunning extends DebugWait {
  const DebugRunning();
}

/// Tidak akan berjalan, atau batasnya habis; [reason] layak ditampilkan.
class DebugStopped extends DebugWait {
  const DebugStopped(this.reason, {this.mentionsKept = false});
  final String reason;

  /// [reason] sudah menyebut bahwa container-nya tetap ada di pod.
  final bool mentionsKept;
}

/// Pemanggil berhenti menunggu.
class DebugCancelled extends DebugWait {
  const DebugCancelled();
}

/// Alasan menunggu yang tidak akan berubah sendiri.
const _hopeless = {
  'ErrImagePull',
  'ImagePullBackOff',
  'InvalidImageName',
  'ErrImageNeverPull',
  'CreateContainerConfigError',
  'CreateContainerError',
  'RunContainerError',
};

String _clip(String s) {
  final t = sanitizeLogText(s).trim();
  return t.length > 300 ? '${t.substring(0, 300)}…' : t;
}

Map<String, dynamic>? _statusOf(Map<String, dynamic> pod, String container) =>
    _maps(_map(pod['status'])['ephemeralContainerStatuses'])
        .where((s) => s['name'] == container)
        .firstOrNull;

String _imageOf(Map<String, dynamic> pod, String container) => _str(
  _maps(_map(pod['spec'])['ephemeralContainers'])
      .where((c) => c['name'] == container)
      .firstOrNull?['image'],
);

/// Keadaan [container] (ephemeral) di [pod]: null = belum ada keputusan,
/// tunggu lagi.
DebugWait? debugStateOf(Map<String, dynamic> pod, String container) {
  final status = _statusOf(pod, container);
  if (status == null) return null;
  final state = _map(status['state']);
  if (state['running'] != null) return const DebugRunning();
  final image = _imageOf(pod, container);
  final ended = _map(state['terminated']);
  if (state['terminated'] != null) {
    final reason = _clip(_str(ended['reason']));
    final code = ended['exitCode'];
    final message = _clip(_str(ended['message']));
    final bits = [
      if (reason.isNotEmpty) reason,
      if (code is int) 'kode keluar $code',
    ];
    return DebugStopped(
      'Container debug $container berhenti sebelum shell-nya dibuka'
      '${bits.isEmpty ? '' : ' (${bits.join(', ')})'}'
      '${message.isEmpty ? '' : ': $message'}. Image '
      '${image.isEmpty ? 'nya' : image} mungkin tidak punya shell atau '
      'langsung selesai; coba image lain.',
    );
  }
  final waiting = _map(state['waiting']);
  final reason = _str(waiting['reason']);
  if (_hopeless.contains(reason)) {
    final message = _clip(_str(waiting['message']));
    return DebugStopped(
      'Container debug $container tidak bisa dijalankan ($reason)'
      '${message.isEmpty ? '' : ': $message'}. Periksa nama image '
      '${image.isEmpty ? 'nya' : image}, atau pakai image yang bisa ditarik '
      'node ini. Container-nya tetap ada di pod.',
      mentionsKept: true,
    );
  }
  return null;
}

/// Baca pod [pod] tiap [interval] sampai container debug [container]
/// berjalan, berhenti, atau [limit] habis. [uid]: pod yang dimaksud; pod
/// pengganti bernama sama menghentikan penantian.
Future<DebugWait> waitForDebugContainer(
  KubeClient client, {
  required String namespace,
  required String pod,
  required String uid,
  required String container,
  Duration limit = kDebugWaitLimit,
  Duration interval = const Duration(seconds: 1),
  bool Function()? cancelled,
}) async {
  final watch = Stopwatch()..start();
  var last = '';
  final path = _podType.path(namespace: namespace, name: pod);
  while (true) {
    if (cancelled?.call() ?? false) return const DebugCancelled();
    try {
      final now = await client.getJson(path);
      if (cancelled?.call() ?? false) return const DebugCancelled();
      if (_str(_meta(now)['uid']) != uid) {
        return DebugStopped(
          'Pod $pod sudah diganti pod baru bernama sama, jadi shell debug '
          'tidak dibuka.',
        );
      }
      if (debugStateOf(now, container) case final decided?) return decided;
      final state = _map(_statusOf(now, container)?['state']);
      final reason = _str(_map(state['waiting'])['reason']);
      if (reason.isNotEmpty) last = reason;
    } catch (e) {
      final f = describeKubeError(e);
      if (f.kind == KubeFailureKind.notFound) {
        return DebugStopped(
          'Pod $pod sudah tidak ada, jadi shell debug tidak dibuka.',
        );
      }
      if (f.kind == KubeFailureKind.auth ||
          f.kind == KubeFailureKind.forbidden) {
        // Tidak akan pulih dengan menunggu.
        return DebugStopped(
          'Status pod $pod tidak bisa dibaca lagi: ${f.message} Container '
          'debug $container tetap ada di pod sampai pod dihapus.',
          mentionsKept: true,
        );
      }
      // Galat sesaat: coba lagi sampai batasnya.
      last = f.message;
    }
    if (watch.elapsed >= limit) {
      return DebugStopped(
        'Container debug $container belum berjalan setelah '
        '${_duration(limit)}'
        '${last.isEmpty ? '' : ' (status terakhir: ${_clip(last)})'}. '
        'Container-nya tetap ada di pod; periksa event pod ini.',
        mentionsKept: true,
      );
    }
    await Future<void>.delayed(interval);
  }
}

String _duration(Duration d) => d.inMinutes >= 1 && d.inSeconds % 60 == 0
    ? '${d.inMinutes} menit'
    : d.inSeconds >= 1
    ? '${d.inSeconds} detik'
    : '${d.inMilliseconds} md';
