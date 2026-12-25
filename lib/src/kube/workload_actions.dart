// Aksi workload (spec 7.3 "Aksi"): restart rollout, scale, dan rollback
// Deployment, sebagai fungsi murni yang menghasilkan [KubeActionSpec].
// Semuanya dijalankan lewat ActionRunner tab (RBAC → izin → catatan →
// dry-run → permintaan nyata), tidak pernah langsung ke `KubeClient.mutate`.
//
// Prasyarat (spec 7.2 butir 4): setiap permintaan membawa penanda objek
// yang dilihat pengguna, jadi objek yang sudah berubah atau diganti di
// server ditolak dan tidak ada yang diterapkan.
//
// - Restart: merge patch anotasi `kubectl.kubernetes.io/restartedAt` di
//   template pod, seperti `kubectl rollout restart`, dengan `metadata.uid`
//   sebagai prasyarat (bukan resourceVersion: status rollout terus
//   mengubahnya). Objek pengganti bernama sama punya uid lain; API server
//   menolaknya dengan 422 "field is immutable", yang dipetakan ke conflict.
// - Scale: JSON patch ke subresource `scale`: `test /metadata/uid` dan
//   `test` jumlah replika yang dilihat, lalu `add /spec/replicas`. Bukan
//   resourceVersion: status rollout terus mengubahnya, jadi scale di
//   Deployment yang sibuk selalu ditolak walau replikanya tetap. Nilai yang
//   diuji diambil dari objek yang dilihat, bukan dari GET `scale` yang baru,
//   yang justru akan menerima perubahan (mis. dari HPA) yang belum dilihat
//   pengguna. Scale tidak menulis `spec.replicas` bernilai 0 (omitempty,
//   dicek di lab k3s v1.31.5), jadi dari 0 yang diuji `spec` kosong.
// - Rollback: JSON patch `test` atas uid, anotasi revisi, dan template pod
//   yang dilihat, lalu `replace /spec/template` dengan template ReplicaSet
//   revisi tujuan tanpa label `pod-template-hash`. Anotasi lain dan status
//   yang berubah tidak menolaknya.
//
// Body-nya ditulis seperti encoding/json Go ([goJsonEncode]): API server
// membandingkan nilai primitif `test` sebagai byte dengan dokumen tulisan
// Go, yang menulis `&<>` sebagai `\u0026` dst., jadi template berisi
// `sh -c "a && b"` hanya cocok begitu (dicek di lab k3s v1.31.5). Bukan
// `metadata.generation`: di Deployment generation juga naik saat anotasi
// berubah (dicek di lab), padahal anotasi lain tidak boleh menolaknya.
//
// `test` yang gagal dijawab API server dengan 422 berpesan umum tanpa
// rincian (dicek di lab), jadi dialognya memastikan lewat GET ulang apakah
// nilai yang diuji memang sudah lain ([scaleStale], [rollbackStale]).
import 'kube_client.dart';
import 'kube_errors.dart';
import 'kube_yaml.dart' show toYaml;
import 'line_diff.dart';
import 'protection.dart';
import 'action_runner.dart';

/// Anotasi template pod yang diisi `kubectl rollout restart`.
const kRestartedAt = 'kubectl.kubernetes.io/restartedAt';

/// Anotasi nomor revisi pada Deployment dan ReplicaSet-nya.
const kRevisionAnnotation = 'deployment.kubernetes.io/revision';

const _changeCause = 'kubernetes.io/change-cause';

/// [_changeCause] sebagai bagian jalur JSON patch ("/" ditulis "~1").
const _changeCauseJsonPath = 'kubernetes.io~1change-cause';

/// [kRevisionAnnotation] sebagai bagian jalur JSON patch.
const _revisionJsonPath = 'deployment.kubernetes.io~1revision';
const _hashLabel = 'pod-template-hash';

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

/// uid objek; [ArgumentError] bila tidak ada (tanpanya tidak ada
/// prasyarat, jadi permintaan tidak dibuat).
String _uid(Map<String, dynamic> o) {
  final uid = _meta(o)['uid'];
  if (uid is! String || uid.isEmpty) {
    throw ArgumentError('objeknya tidak membawa uid');
  }
  return uid;
}

bool _is(KubeResourceType t, String group, String kind) =>
    t.group == group && t.kind == kind;

Object? _copy(Object? v) => switch (v) {
  Map() => <String, dynamic>{
    for (final e in v.entries) '${e.key}': _copy(e.value),
  },
  List() => [for (final e in v) _copy(e)],
  _ => v,
};

bool _same(Object? a, Object? b) {
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final e in a.entries) {
      if (!b.containsKey(e.key) || !_same(e.value, b[e.key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_same(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

/// Server menolak karena objeknya sudah berubah atau diganti sejak dilihat
/// (409, uid lain, atau pesan `test` resourceVersion yang dikenali).
bool staleObject(KubeFailure f) => f.kind == KubeFailureKind.conflict;

/// 422 tanpa rincian: jawaban API server untuk operasi `test` JSON patch
/// yang gagal. Belum berarti berubah; harus dibandingkan dengan GET ulang.
bool _failedTest(KubeFailure f) => f.status == 422;

bool _otherUid(Map<String, dynamic> seen, Map<String, dynamic> latest) =>
    _str(_meta(seen)['uid']) != _str(_meta(latest)['uid']);

/// Scale [seen] ditolak [f]; [latest] objek yang dibaca ulang sesudahnya.
/// true = karena objeknya berubah sejak dilihat: 409, atau 422 (`test`
/// gagal, pesannya umum) dengan uid atau jumlah replika yang kini lain.
/// Status dan resourceVersion tidak dibandingkan.
bool scaleStale(
  KubeFailure f,
  Map<String, dynamic> seen,
  Map<String, dynamic> latest,
) =>
    staleObject(f) ||
    (_failedTest(f) &&
        (_otherUid(seen, latest) ||
            currentReplicas(seen) != currentReplicas(latest)));

/// Rollback [seen] ditolak [f]; [latest] Deployment yang dibaca ulang
/// sesudahnya. true = karena Deployment berubah sejak dilihat: 409, atau 422
/// (`test` gagal, pesannya umum) dengan uid, revisi, atau template pod yang
/// kini lain. Status, anotasi lain, dan resourceVersion tidak dibandingkan.
bool rollbackStale(
  KubeFailure f,
  Map<String, dynamic> seen,
  Map<String, dynamic> latest,
) =>
    staleObject(f) ||
    (_failedTest(f) && rollbackChange(seen, latest) != null);

/// Apa yang diuji rollback yang berubah di Deployment [latest] dibanding
/// [seen], untuk pesan penolakannya; null = tidak ada.
RollbackChange? rollbackChange(
  Map<String, dynamic> seen,
  Map<String, dynamic> latest,
) {
  if (_otherUid(seen, latest)) return RollbackChange.replaced;
  if (_revision(seen) != _revision(latest) ||
      !_same(_template(seen), _template(latest))) {
    return RollbackChange.template;
  }
  return null;
}

/// Jenis perubahan yang menolak rollback ([rollbackChange]).
enum RollbackChange {
  /// Objek pengganti bernama sama (uid lain).
  replaced,

  /// Revisi atau template pod lain.
  template,
}

String _revision(Map<String, dynamic> o) =>
    _str(_map(_meta(o)['annotations'])[kRevisionAnnotation]);

Map<String, dynamic> _template(Map<String, dynamic> o) =>
    _map(_map(o['spec'])['template']);

String _two(int n) => n.toString().padLeft(2, '0');

/// Waktu RFC3339 UTC tanpa pecahan detik, seperti yang ditulis kubectl:
/// `2026-12-24T15:04:05Z`.
String rfc3339Utc(DateTime t) {
  final u = t.toUtc();
  return '${u.year.toString().padLeft(4, '0')}-${_two(u.month)}-'
      '${_two(u.day)}T${_two(u.hour)}:${_two(u.minute)}:${_two(u.second)}Z';
}

// ------------------------------------------------------------------ restart

/// Tipe yang di-restart lewat template pod.
bool _restartable(KubeResourceType t) =>
    t.group == 'apps' &&
    (t.kind == 'Deployment' ||
        t.kind == 'StatefulSet' ||
        t.kind == 'DaemonSet');

/// Tombol "Restart" ditampilkan untuk [t]: yang bisa di-restart, dan Pod,
/// ReplicaSet, serta Job (nonaktif dengan alasan dari [restartRefusal]).
bool restartOffered(KubeResourceType t) =>
    _restartable(t) ||
    _is(t, '', 'Pod') ||
    _is(t, 'apps', 'ReplicaSet') ||
    _is(t, 'batch', 'Job');

/// Alasan [obj] tidak bisa di-restart; null = bisa.
String? restartRefusal(KubeResourceType t, Map<String, dynamic> obj) {
  if (_is(t, '', 'Pod')) {
    return 'Pod tidak bisa di-restart rollout. Hapus pod-nya agar dibuat '
        'ulang oleh pemiliknya, atau restart workload pemiliknya.';
  }
  if (_is(t, 'apps', 'ReplicaSet')) {
    return 'ReplicaSet tidak bisa di-restart rollout. Restart Deployment '
        'pemiliknya.';
  }
  if (_is(t, 'batch', 'Job')) {
    return 'Job tidak bisa di-restart. Jalankan Job baru (mis. dari '
        'CronJob-nya) bila perlu dijalankan ulang.';
  }
  if (!_restartable(t)) return '${t.kind} tidak bisa di-restart rollout.';
  if (_is(t, 'apps', 'Deployment') && _map(obj['spec'])['paused'] == true) {
    return 'Deployment ini sedang di-pause (spec.paused), jadi restart tidak '
        'akan menjalankan rollout. Lanjutkan (resume) dulu.';
  }
  return null;
}

/// Restart rollout [obj] (Deployment, StatefulSet, DaemonSet): anotasi
/// [kRestartedAt] di template pod diisi [now] (UTC), dengan uid objek
/// sebagai prasyarat: objek pengganti bernama sama ditolak, perubahan lain
/// (mis. status) tidak.
KubeActionSpec restartSpec(
  KubeResourceType t,
  Map<String, dynamic> obj,
  DateTime now,
) {
  final name = _name(obj);
  final ns = _namespace(obj);
  final at = rfc3339Utc(now);
  final spec = _map(obj['spec']);
  final strategy = _str(
    _map(spec[t.kind == 'Deployment' ? 'strategy' : 'updateStrategy'])['type'],
  );
  final what = '${t.kind} $name';
  return KubeActionSpec(
    action: KubeAction.mutate,
    verb: 'patch',
    type: t,
    namespace: ns,
    name: name,
    title: 'Restart $what',
    summary: t.kind == 'DaemonSet'
        ? 'Pod $what di setiap node diganti bertahap dengan yang baru, '
              'seperti kubectl rollout restart. Konfigurasinya tidak berubah.'
        : 'Pod $what diganti bertahap dengan yang baru, seperti kubectl '
              'rollout restart. Konfigurasinya tidak berubah.',
    details: [
      'Anotasi $kRestartedAt di template pod diisi $at.',
      if (strategy == 'Recreate')
        'Strategi Recreate: semua pod dihentikan dulu sebelum yang baru '
            'dibuat, jadi layanannya sempat terputus.',
      if (strategy == 'OnDelete')
        'updateStrategy OnDelete: pod baru hanya dibuat setelah pod lama '
            'dihapus.',
      'Bila $what sudah diganti objek baru bernama sama sejak dilihat, '
          'server menolaknya dan tidak ada yang diubah.',
    ],
    logNote: '$kRestartedAt=$at',
    build: () {
      if (restartRefusal(t, obj) case final why?) throw ArgumentError(why);
      return MutationRequest.patch(
        t,
        namespace: ns,
        name: name,
        body: {
          'metadata': {'uid': _uid(obj)},
          'spec': {
            'template': {
              'metadata': {
                'annotations': {kRestartedAt: at},
              },
            },
          },
        },
      );
    },
  );
}

// -------------------------------------------------------------------- scale

/// Tipe yang punya subresource `scale` di tab ini.
bool scalable(KubeResourceType t) =>
    (t.group == 'apps' &&
        (t.kind == 'Deployment' ||
            t.kind == 'StatefulSet' ||
            t.kind == 'ReplicaSet')) ||
    _is(t, 'apps.openshift.io', 'DeploymentConfig');

/// Jumlah replika yang diminta sekarang (`spec.replicas`, bawaan 1).
int currentReplicas(Map<String, dynamic> obj) {
  final r = _map(obj['spec'])['replicas'];
  return r is int ? r : 1;
}

/// Hasil [checkReplicas].
sealed class ReplicasCheck {
  const ReplicasCheck();
}

class ReplicasOk extends ReplicasCheck {
  const ReplicasOk(this.value);
  final int value;

  @override
  bool operator ==(Object other) => other is ReplicasOk && other.value == value;

  @override
  int get hashCode => value.hashCode;
}

class ReplicasInvalid extends ReplicasCheck {
  const ReplicasInvalid(this.message);
  final String message;
}

class ReplicasSame extends ReplicasCheck {
  const ReplicasSame();
}

/// Batas atas yang masuk akal untuk satu masukan (int32 di API).
const _maxReplicas = 2147483647;

final _digits = RegExp(r'^[0-9]+$');

/// Periksa masukan jumlah replika: bilangan bulat ≥ 0 dan berbeda dari
/// [current].
ReplicasCheck checkReplicas(String text, int current) {
  final s = text.trim();
  if (!_digits.hasMatch(s)) {
    return const ReplicasInvalid('Isi bilangan bulat 0 atau lebih.');
  }
  final n = int.tryParse(s);
  if (n == null || n > _maxReplicas) {
    return const ReplicasInvalid('Angkanya terlalu besar.');
  }
  if (n == current) return const ReplicasSame();
  return ReplicasOk(n);
}

/// Nama HPA di [hpas] yang `scaleTargetRef`-nya menunjuk [t] bernama
/// [name] (kind + nama; [hpas] dari namespace yang sama).
/// Grup API juga dibandingkan bila `apiVersion`-nya tertulis, jadi kind
/// sama dari grup lain (mis. CRD bernama Deployment) tidak ikut.
List<String> hpasTargeting(
  KubeResourceType t,
  String name,
  List<Map<String, dynamic>> hpas,
) => [
  for (final h in hpas)
    if (_map(_map(h['spec'])['scaleTargetRef']) case final ref
        when ref['kind'] == t.kind &&
            ref['name'] == name &&
            _sameGroup(ref['apiVersion'], t.group))
      _name(h),
];

bool _sameGroup(Object? apiVersion, String group) {
  if (apiVersion is! String || apiVersion.isEmpty) return true;
  final i = apiVersion.indexOf('/');
  return (i < 0 ? '' : apiVersion.substring(0, i)) == group;
}

/// Peringatan HPA untuk scale ke [replicas]. HPA tidak bekerja selama
/// replikanya 0, jadi ke 0 artinya workload tetap mati.
String hpaWarning(List<String> names, {int? replicas}) {
  final who = 'HPA ${names.join(', ')}';
  return replicas == 0
      ? '$who berhenti bekerja selama replika 0; workload tetap mati sampai '
            'di-scale manual lagi.'
      : '$who mengatur jumlah replika workload ini dan akan mengubahnya lagi '
            'sesuai batas min/max dan bebannya.';
}

/// Scale [obj] ke [replicas] lewat subresource `scale`, dengan uid dan
/// jumlah replika objek yang dilihat sebagai prasyarat. Ke 0 = destruktif.
/// [hpaNote]: peringatan HPA (atau bahwa HPA tidak bisa diperiksa) untuk
/// dialognya.
KubeActionSpec scaleSpec(
  KubeResourceType t,
  Map<String, dynamic> obj,
  int replicas, {
  String? hpaNote,
}) {
  final name = _name(obj);
  final ns = _namespace(obj);
  final now = currentReplicas(obj);
  final what = '${t.kind} $name';
  return KubeActionSpec(
    action: replicas == 0 ? KubeAction.destructive : KubeAction.mutate,
    verb: 'patch',
    type: t,
    namespace: ns,
    name: name,
    title: 'Scale $what ke $replicas',
    summary: replicas == 0
        ? 'Semua pod $what dihentikan (replika $now → 0). Layanan yang '
              'memakainya berhenti melayani sampai di-scale lagi.'
        : 'Jumlah replika $what diubah dari $now menjadi $replicas.',
    details: [
      ?hpaNote,
      'Bila jumlah replika $what berubah sejak dilihat (mis. oleh HPA) '
          'atau objeknya sudah diganti, server menolaknya dan tidak ada yang '
          'diubah.',
    ],
    logNote: 'replika $now → $replicas',
    build: () {
      if (replicas < 0) throw ArgumentError('jumlah replika negatif');
      return MutationRequest.patch(
        t,
        namespace: ns,
        name: name,
        subresource: 'scale',
        patch: PatchKind.json,
        body: [
          {'op': 'test', 'path': '/metadata/uid', 'value': _uid(obj)},
          // Scale menghilangkan spec.replicas bernilai 0 (omitempty).
          if (now == 0)
            {'op': 'test', 'path': '/spec', 'value': <String, dynamic>{}}
          else
            {'op': 'test', 'path': '/spec/replicas', 'value': now},
          // add, bukan replace: dari 0 jalurnya belum ada.
          {'op': 'add', 'path': '/spec/replicas', 'value': replicas},
        ],
      );
    },
  );
}

// ----------------------------------------------------------------- rollback

/// Satu revisi Deployment: ReplicaSet miliknya dengan anotasi
/// [kRevisionAnnotation].
class Revision {
  const Revision({
    required this.number,
    required this.replicaSet,
    required this.template,
    required this.current,
    required this.sameAsCurrent,
    this.created,
    this.changeCause,
    this.images = const [],
  });

  final int number;

  /// Nama ReplicaSet-nya.
  final String replicaSet;

  /// Template pod ReplicaSet tanpa label `pod-template-hash`: yang dikirim
  /// saat rollback.
  final Map<String, dynamic> template;

  /// Revisi yang sedang aktif (anotasi revisi Deployment).
  final bool current;

  /// Templatenya sama dengan template Deployment sekarang: rollback ke sini
  /// tidak mengubah apa pun.
  final bool sameAsCurrent;

  final DateTime? created;
  final String? changeCause;

  /// Image container (bukan init container), berurutan.
  final List<String> images;
}

/// Revisi [deployment] dari [replicaSets] miliknya (lewat uid pemilik),
/// terbaru dulu. ReplicaSet tanpa anotasi revisi atau milik objek lain
/// diabaikan.
List<Revision> revisionsOf(
  Map<String, dynamic> deployment,
  List<Map<String, dynamic>> replicaSets,
) {
  final uid = _str(_meta(deployment)['uid']);
  if (uid.isEmpty) return const [];
  final active = int.tryParse(
    _str(_map(_meta(deployment)['annotations'])[kRevisionAnnotation]),
  );
  final now = _map(_map(deployment['spec'])['template']);
  final out = <Revision>[];
  for (final rs in replicaSets) {
    final m = _meta(rs);
    final owners = m['ownerReferences'];
    if (owners is! List || !owners.any((o) => o is Map && o['uid'] == uid)) {
      continue;
    }
    final ann = _map(m['annotations']);
    final n = int.tryParse(_str(ann[kRevisionAnnotation]));
    if (n == null) continue;
    final template = templateOf(rs);
    final containers = _map(template['spec'])['containers'];
    final cause = _str(ann[_changeCause]);
    out.add(
      Revision(
        number: n,
        replicaSet: _str(m['name']),
        template: template,
        current: n == active,
        sameAsCurrent: _same(template, now),
        created: DateTime.tryParse(_str(m['creationTimestamp'])),
        changeCause: cause.isEmpty ? null : cause,
        images: [
          if (containers is List)
            for (final c in containers)
              if (c is Map && c['image'] is String) c['image'] as String,
        ],
      ),
    );
  }
  out.sort((a, b) => b.number.compareTo(a.number));
  return out;
}

/// Template pod [replicaSet] (salinan) tanpa label `pod-template-hash`;
/// selain label itu tidak ada yang diubah.
Map<String, dynamic> templateOf(Map<String, dynamic> replicaSet) {
  final t =
      _copy(_map(_map(replicaSet['spec'])['template'])) as Map<String, dynamic>;
  final labels = _map(t['metadata'])['labels'];
  if (labels is Map) labels.remove(_hashLabel);
  return t;
}

/// Alasan [deployment] tidak bisa di-rollback sama sekali; null = bisa.
/// Deployment yang di-pause tidak menjalankan rollout, jadi templatenya
/// berganti diam-diam sampai di-resume (kubectl juga menolaknya).
String? rollbackDeploymentRefusal(Map<String, dynamic> deployment) =>
    _map(deployment['spec'])['paused'] == true
    ? 'Deployment ${_name(deployment)} sedang di-pause, jadi rollback tidak '
          'dijalankan (kubectl juga menolaknya). Resume dulu, lalu rollback.'
    : null;

/// Alasan [r] tidak bisa dijadikan tujuan rollback; null = bisa.
String? rollbackRefusal(Revision r) {
  if (r.current) return 'Revisi ${r.number} sedang aktif.';
  if (r.sameAsCurrent) {
    return 'Template revisi ${r.number} sama dengan template sekarang, jadi '
        'rollback ke sini tidak mengubah apa pun.';
  }
  return null;
}

/// Diff template pod [deployment] sekarang → template [to].
List<DiffLine> rollbackDiff(Map<String, dynamic> deployment, Revision to) =>
    diffLines(
      toYaml(_map(_map(deployment['spec'])['template'])),
      toYaml(to.template),
    );

/// Rollback [deployment] ke revisi [to]: JSON patch `test` uid, anotasi
/// revisi, dan template pod yang dilihat, lalu `replace` `/spec/template`.
/// Destruktif:
/// template yang sedang berjalan diganti. [type]: tipe Deployment dari
/// discovery; null = dari `apiVersion` objeknya (bawaan `apps/v1`).
KubeActionSpec rollbackSpec(
  Map<String, dynamic> deployment,
  Revision to, {
  KubeResourceType? type,
}) {
  final name = _name(deployment);
  final ns = _namespace(deployment);
  type ??= _deploymentType(deployment);
  return KubeActionSpec(
    action: KubeAction.destructive,
    verb: 'patch',
    type: type,
    namespace: ns,
    name: name,
    title: 'Rollback Deployment $name ke revisi ${to.number}',
    summary:
        'Template pod Deployment $name diganti dengan template revisi '
        '${to.number} (ReplicaSet ${to.replicaSet}), lalu pod diganti '
        'bertahap. Kubernetes mencatatnya sebagai revisi baru.',
    details: [
      if (to.images.isNotEmpty) 'Image: ${to.images.join(', ')}.',
      if (to.changeCause case final c?) 'Catatan perubahan revisi itu: $c',
      'Bila revisi atau template pod Deployment $name berubah sejak '
          'dilihat, atau Deployment-nya sudah diganti, server menolaknya dan '
          'tidak ada yang diubah.',
    ],
    diff: rollbackDiff(deployment, to),
    logNote: 'ke revisi ${to.number} (${to.replicaSet})',
    build: () {
      if (rollbackDeploymentRefusal(deployment) case final why?) {
        throw ArgumentError(why);
      }
      if (rollbackRefusal(to) case final why?) throw ArgumentError(why);
      final revision = _revision(deployment);
      if (revision.isEmpty) {
        throw ArgumentError('Deployment-nya tidak membawa anotasi revisi');
      }
      return MutationRequest.patch(
        type!,
        namespace: ns,
        name: name,
        patch: PatchKind.json,
        body: [
          {'op': 'test', 'path': '/metadata/uid', 'value': _uid(deployment)},
          {
            'op': 'test',
            'path': '/metadata/annotations/$_revisionJsonPath',
            'value': revision,
          },
          {
            'op': 'test',
            'path': '/spec/template',
            'value': _template(deployment),
          },
          {'op': 'replace', 'path': '/spec/template', 'value': to.template},
          // Seperti kubectl rollout undo: catatan perubahan revisi itu ikut,
          // jadi riwayat rollout menyebut asal templatenya. Blok anotasinya
          // pasti ada: anotasi revisi sudah diuji di atas.
          if (to.changeCause case final c?)
            {
              'op': 'add',
              'path': '/metadata/annotations/$_changeCauseJsonPath',
              'value': c,
            },
        ],
      );
    },
  );
}

/// Spec untuk memeriksa apakah [deployment] boleh di-rollback (tingkat, mode
/// global, RBAC `patch deployments`) sebelum dialognya dibuka. Tidak pernah
/// dijalankan.
KubeActionSpec rollbackProbeSpec(
  KubeResourceType type,
  Map<String, dynamic> deployment,
) {
  final name = _name(deployment);
  final ns = _namespace(deployment);
  return KubeActionSpec(
    action: KubeAction.destructive,
    verb: 'patch',
    type: type,
    namespace: ns,
    name: name,
    title: 'Rollback Deployment $name',
    summary: '',
    build: () => MutationRequest.patch(
      type,
      namespace: ns,
      name: name,
      patch: PatchKind.json,
      body: () {
        // Tombolnya nonaktif dengan alasan ini.
        if (rollbackDeploymentRefusal(deployment) case final why?) {
          throw ArgumentError(why);
        }
        return const <Object>[];
      }(),
      // Tidak pernah dikirim: hanya untuk tingkat dan RBAC.
      unconditional: true,
    ),
  );
}

/// Tipe Deployment untuk [deployment]: versi dari `apiVersion`-nya bila ada,
/// selain itu `apps/v1`.
KubeResourceType _deploymentType(Map<String, dynamic> deployment) {
  final api = _str(deployment['apiVersion']);
  final version = api.startsWith('apps/') ? api.substring(5) : 'v1';
  return KubeResourceType(
    group: 'apps',
    version: version,
    kind: 'Deployment',
    plural: 'deployments',
    namespaced: true,
  );
}
