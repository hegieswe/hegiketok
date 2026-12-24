// Aksi CronJob (spec 7.3 "Aksi"): suspend/resume, dan jalankan Job dari
// CronJob, sebagai fungsi murni yang menghasilkan [KubeActionSpec].
// Dijalankan lewat ActionRunner tab (RBAC → izin → catatan → dry-run →
// permintaan nyata), tidak pernah langsung ke `KubeClient.mutate`.
//
// - Suspend/resume: merge patch `spec.suspend` dengan `metadata.uid` sebagai
//   prasyarat (bukan resourceVersion: status CronJob berubah tiap jadwal).
//   Mengirim nilai yang sama dua kali tidak berbahaya; CronJob pengganti
//   bernama sama ditolak API server (422 pada metadata.uid → conflict).
// - Jalankan sekarang: POST Job `<cronjob>-manual-<akhiran>` dari
//   `spec.jobTemplate`, seperti `kubectl create job --from=cronjob/…`: label
//   dan anotasi template, spec template persis, anotasi
//   `cronjob.kubernetes.io/instantiate: manual`, dan ownerReferences ke
//   CronJob. Objek baru tidak bisa mengenai objek yang sudah berubah; nama
//   yang sudah dipakai ditolak 409 AlreadyExists.
import 'dart:math';

import 'action_runner.dart';
import 'cron_schedule.dart';
import 'kube_client.dart';
import 'kube_errors.dart';
import 'protection.dart';

/// CronJob `batch/v1`.
const kCronJobType = KubeResourceType(
  group: 'batch',
  version: 'v1',
  kind: 'CronJob',
  plural: 'cronjobs',
  namespaced: true,
  verbs: ['create', 'delete', 'get', 'list', 'patch', 'update', 'watch'],
);

/// Job `batch/v1`.
const kJobType = KubeResourceType(
  group: 'batch',
  version: 'v1',
  kind: 'Job',
  plural: 'jobs',
  namespaced: true,
  verbs: ['create', 'delete', 'get', 'list', 'patch', 'update', 'watch'],
);

/// Anotasi Job yang dibuat manual dari CronJob.
const kInstantiateAnnotation = 'cronjob.kubernetes.io/instantiate';

// ------------------------------------------------------------------ bantuan

Map<String, dynamic> _map(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : const {};

String _str(Object? v) => v is String ? v : '';

Map<String, dynamic> _meta(Map<String, dynamic> o) => _map(o['metadata']);

String _name(Map<String, dynamic> o) => _str(_meta(o)['name']);

String? _namespace(Map<String, dynamic> o) {
  final ns = _meta(o)['namespace'];
  return ns is String && ns.isNotEmpty ? ns : null;
}

String _uid(Map<String, dynamic> o) {
  final uid = _meta(o)['uid'];
  if (uid is! String || uid.isEmpty) {
    throw ArgumentError('objeknya tidak membawa uid');
  }
  return uid;
}

Object? _copy(Object? v) => switch (v) {
  Map() => <String, dynamic>{
    for (final e in v.entries) '${e.key}': _copy(e.value),
  },
  List() => [for (final e in v) _copy(e)],
  _ => v,
};

String _two(int n) => n.toString().padLeft(2, '0');

// ------------------------------------------------------------------- jadwal

/// CronJob [cronJob] sedang di-suspend (`spec.suspend: true`).
bool isSuspended(Map<String, dynamic> cronJob) =>
    _map(cronJob['spec'])['suspend'] == true;

/// Jadwal berikutnya sebuah CronJob ([nextRunOf]).
sealed class NextRun {
  const NextRun(this.schedule);

  /// `spec.schedule` apa adanya.
  final String schedule;
}

/// Jadwal berikutnya diketahui.
class NextRunAt extends NextRun {
  const NextRunAt(
    super.schedule, {
    required this.at,
    required this.wall,
    required this.zone,
    required this.assumedUtc,
  });

  /// Waktunya (UTC).
  final DateTime at;

  /// Jam dinding di [zone] (bidangnya dibaca apa adanya).
  final DateTime wall;
  final String zone;

  /// `spec.timeZone` kosong: dihitung sebagai UTC.
  final bool assumedUtc;
}

/// Jadwal berikutnya tidak bisa dihitung; [reason] layak ditampilkan.
class NextRunUnknown extends NextRun {
  const NextRunUnknown(super.schedule, this.reason);
  final String reason;
}

/// Jadwal berikutnya [cronJob] sesudah [now], dari `spec.schedule` dan
/// `spec.timeZone`. Tanpa `spec.timeZone` CronJob memakai zona waktu
/// kube-controller-manager, yang di sini dianggap UTC (dan disebut begitu).
NextRun nextRunOf(Map<String, dynamic> cronJob, DateTime now) {
  final spec = _map(cronJob['spec']);
  final schedule = _str(spec['schedule']);
  final tz = _str(spec['timeZone']);
  final parsed = CronSchedule.parse(schedule);
  if (parsed == null) {
    return NextRunUnknown(schedule, 'bentuk jadwalnya tidak dikenali di sini');
  }
  final offset = tz.isEmpty ? Duration.zero : fixedZoneOffset(tz);
  if (offset == null) {
    return NextRunUnknown(
      schedule,
      'zona waktu $tz tidak bisa dihitung di sini',
    );
  }
  final wall = parsed.next(now.toUtc().add(offset));
  if (wall == null) {
    return NextRunUnknown(schedule, 'tidak ada jadwal dalam 5 tahun ke depan');
  }
  return NextRunAt(
    schedule,
    at: wall.subtract(offset),
    wall: wall,
    zone: tz.isEmpty ? 'UTC' : tz,
    assumedUtc: tz.isEmpty,
  );
}

String _until(Duration d) {
  if (d.inMinutes < 1) return 'kurang dari 1 menit';
  final days = d.inDays;
  final hours = d.inHours % 24;
  final minutes = d.inMinutes % 60;
  return [
    if (days > 0) '$days hari',
    if (hours > 0) '$hours jam',
    if (minutes > 0 && days == 0) '$minutes menit',
  ].join(' ');
}

/// Jadwal berikutnya [r] sebagai satu kalimat.
String describeNextRun(NextRun r, DateTime now) => switch (r) {
  NextRunAt(:final wall, :final zone, :final at, :final assumedUtc) =>
    'Jadwal berikutnya: ${wall.year}-${_two(wall.month)}-${_two(wall.day)} '
        '${_two(wall.hour)}:${_two(wall.minute)} $zone '
        '(dalam ${_until(at.difference(now.toUtc()))}).'
        '${assumedUtc ? ' spec.timeZone kosong: dihitung sebagai UTC, zona '
                  'bawaan controller; bisa berbeda bila controller memakai '
                  'zona lain.' : ''}',
  NextRunUnknown(:final schedule, :final reason) =>
    'Jadwal "$schedule": jadwal berikutnya tidak bisa dihitung ($reason).',
};

// ------------------------------------------------------------ suspend/resume

/// Suspend ([suspend] true) atau lanjutkan [cronJob]: merge patch
/// `spec.suspend` dengan uid sebagai prasyarat. Keterangannya menyebut
/// keadaan sekarang dan jadwal berikutnya (dihitung pada [now]).
KubeActionSpec suspendSpec(
  Map<String, dynamic> cronJob, {
  required bool suspend,
  KubeResourceType type = kCronJobType,
  DateTime? now,
}) {
  final name = _name(cronJob);
  final ns = _namespace(cronJob);
  final at = now ?? DateTime.now();
  final spec = _map(cronJob['spec']);
  final next = describeNextRun(nextRunOf(cronJob, at), at);
  final state = isSuspended(cronJob)
      ? 'Sekarang: di-suspend, tidak ada Job terjadwal yang dibuat.'
      : 'Sekarang: aktif, Job dibuat sesuai jadwal.';
  final what = 'CronJob $name';
  return KubeActionSpec(
    action: KubeAction.mutate,
    verb: 'patch',
    type: type,
    namespace: ns,
    name: name,
    title: suspend ? 'Suspend $what' : 'Resume $what',
    summary: suspend
        ? '$what berhenti membuat Job terjadwal sampai dilanjutkan. Job yang '
              'sedang berjalan tidak dihentikan.'
        : '$what kembali membuat Job sesuai jadwalnya.',
    details: [
      state,
      if (suspend)
        next
      else
        next.replaceFirst(
          'Jadwal berikutnya',
          'Bila dilanjutkan, jadwal berikutnya',
        ),
      if (!suspend)
        spec['startingDeadlineSeconds'] is int
            ? 'Jadwal yang terlewat selama di-suspend masih bisa langsung '
                  'menjalankan satu Job bila masih dalam '
                  'startingDeadlineSeconds (${spec['startingDeadlineSeconds']} '
                  'detik).'
            : 'Jadwal yang terlewat selama di-suspend bisa langsung '
                  'menjalankan satu Job saat dilanjutkan (startingDeadlineSeconds '
                  'tidak diisi).',
      'Bila $what sudah diganti objek baru bernama sama sejak dilihat, '
          'server menolaknya dan tidak ada yang diubah.',
    ],
    logNote: 'spec.suspend=$suspend',
    build: () => MutationRequest.patch(
      type,
      namespace: ns,
      name: name,
      body: {
        'metadata': {'uid': _uid(cronJob)},
        'spec': {'suspend': suspend},
      },
    ),
  );
}

// ------------------------------------------------------- jalankan sekarang

const _manual = '-manual-';
final _suffixPattern = RegExp(r'^[a-z0-9]([-a-z0-9]*[a-z0-9])?$');

/// Nama Job manual dari CronJob [cronJob]: `<cronJob>-manual-<suffix>`,
/// bagian nama CronJob dipotong agar seluruhnya ≤ 63 karakter (nama Job
/// jadi nilai label `job-name`), tanpa `-` atau `.` di ujung potongan.
String manualJobName(String cronJob, String suffix) {
  if (suffix.length > 20 || !_suffixPattern.hasMatch(suffix)) {
    throw ArgumentError('akhiran nama Job tidak sah');
  }
  final room = 63 - _manual.length - suffix.length;
  var prefix = cronJob.length > room ? cronJob.substring(0, room) : cronJob;
  prefix = prefix.replaceFirst(RegExp(r'[-.]+$'), '');
  if (prefix.isEmpty) throw ArgumentError('nama CronJob kosong');
  return '$prefix$_manual$suffix';
}

const _suffixAlphabet = 'bcdfghjklmnpqrstvwxz2456789';

/// Akhiran acak 5 karakter untuk [manualJobName], dari abjad yang sama
/// dengan `generateName` Kubernetes.
String manualJobSuffix([Random? random]) {
  final r = random ?? Random.secure();
  return String.fromCharCodes([
    for (var i = 0; i < 5; i++)
      _suffixAlphabet.codeUnitAt(r.nextInt(_suffixAlphabet.length)),
  ]);
}

/// CronJob [shown] dibaca ulang tepat sebelum Job dibuat darinya: alasan
/// menolak bila sudah dihapus, diganti objek baru bernama sama (uid), atau
/// spec-nya diubah (generation; status yang berubah tiap jadwal tidak
/// dihitung); null bila masih yang dilihat. Membuat Job tidak punya
/// prasyarat di server, jadi ini satu-satunya penjaga template yang basi.
Future<String?> cronJobChangedReason(
  KubeClient client,
  Map<String, dynamic> shown,
  KubeResourceType cronJobType,
) async {
  final cj = _name(shown);
  final ns = _namespace(shown);
  const tail =
      ', jadi Job-nya tidak dibuat. Periksa CronJob-nya lalu '
      'jalankan lagi.';
  final Map<String, dynamic> now;
  try {
    now = await client.getJson(cronJobType.path(namespace: ns, name: cj));
  } catch (e) {
    final f = e is KubeFailure ? e : describeKubeError(e);
    return f.kind == KubeFailureKind.notFound
        ? 'CronJob $cj sudah dihapus$tail'
        : 'CronJob $cj tidak bisa dibaca ulang (${f.message})$tail';
  }
  if (_meta(now)['uid'] != _meta(shown)['uid']) {
    return 'CronJob $cj sudah diganti objek baru bernama sama$tail';
  }
  if (_meta(now)['generation'] != _meta(shown)['generation']) {
    return 'CronJob $cj berubah sejak dilihat (spec-nya diubah)$tail';
  }
  return null;
}

/// Buat Job dari [cronJob] sekarang, bernama [manualJobName] dengan
/// [suffix]. [cronJobType] untuk apiVersion ownerReferences.
KubeActionSpec runNowSpec(
  Map<String, dynamic> cronJob,
  String suffix, {
  KubeResourceType cronJobType = kCronJobType,
}) {
  final cj = _name(cronJob);
  final ns = _namespace(cronJob);
  final spec = _map(cronJob['spec']);
  String job;
  try {
    job = manualJobName(cj, suffix);
  } on ArgumentError {
    // Tetap bisa ditampilkan; build() menolaknya.
    job = '$cj$_manual$suffix';
  }
  final suspended = spec['suspend'] == true;
  final running = _map(cronJob['status'])['active'];
  final runningCount = running is List ? running.length : 0;
  final policy = _str(spec['concurrencyPolicy']);
  final what = 'CronJob $cj';
  return KubeActionSpec(
    action: KubeAction.mutate,
    verb: 'create',
    type: kJobType,
    namespace: ns,
    name: job,
    title: 'Jalankan Job dari $what',
    summary:
        'Job baru $job dibuat dari template $what, seperti kubectl '
        'create job --from=cronjob/$cj. Jadwal CronJob-nya tidak berubah.',
    details: [
      'Label, anotasi, dan spec Job disalin persis dari spec.jobTemplate, '
          'ditambah anotasi $kInstantiateAnnotation: manual.',
      'Job ini dimiliki $what (ownerReferences): ikut terhapus bila '
          'CronJob-nya dihapus, dan bisa dibersihkan menurut batas '
          'riwayat Job-nya.',
      if (suspended)
        'CronJob ini sedang di-suspend; Job manual tetap dijalankan.',
      if (runningCount > 0)
        'Sudah ada $runningCount Job dari CronJob ini yang berjalan. '
            'concurrencyPolicy${policy.isEmpty ? '' : ' ($policy)'} tidak '
            'berlaku untuk Job manual, jadi keduanya jalan bersamaan.',
    ],
    logNote: 'job=$job',
    // Nama Job-nya acak: di Produksi yang diketik nama CronJob-nya, objek
    // yang ditindak pengguna.
    confirmName: cj,
    confirmKind: 'CronJob',
    verify: (client) => cronJobChangedReason(client, cronJob, cronJobType),
    build: () {
      final name = manualJobName(cj, suffix);
      final tpl = _map(spec['jobTemplate']);
      final tplMeta = _map(tpl['metadata']);
      final labels = tplMeta['labels'];
      return MutationRequest.create(
        kJobType,
        namespace: ns,
        name: name,
        body: {
          'apiVersion': kJobType.apiVersion,
          'kind': 'Job',
          'metadata': {
            'name': name,
            'namespace': ?ns,
            if (labels is Map && labels.isNotEmpty) 'labels': _copy(labels),
            'annotations': {
              ..._map(_copy(tplMeta['annotations'])),
              kInstantiateAnnotation: 'manual',
            },
            'ownerReferences': [
              {
                'apiVersion': cronJobType.apiVersion,
                'kind': 'CronJob',
                'name': cj,
                'uid': _uid(cronJob),
                'controller': true,
                'blockOwnerDeletion': true,
              },
            ],
          },
          'spec': _copy(tpl['spec'] ?? const <String, dynamic>{}),
        },
      );
    },
  );
}
