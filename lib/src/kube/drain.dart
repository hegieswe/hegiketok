// Cordon, uncordon, dan drain node (spec 7.2, 7.3 "Aksi": drain dengan
// penjelasan pod yang akan dievakuasi).
//
// - Cordon/uncordon: JSON merge patch `spec.unschedulable` (uncordon
//   mengirim null, jadi field-nya hilang seperti kubectl uncordon), berkunci
//   `metadata.uid` seperti restart: node pengganti bernama sama ditolak 422.
//   Bukan resourceVersion: status node berubah terus, dan cordon idempoten.
// - Rencana drain ([planDrain]): pod DaemonSet dan mirror (static pod)
//   dilewati; pod tanpa pengendali memblokir kecuali dicentang (setelah
//   dievakuasi pod-nya hilang); pod ber-`emptyDir` disebut kehilangan data
//   dan butuh centang. Pod yang sudah selesai (Succeeded/Failed) tidak
//   memblokir, seperti kubectl drain.
// - Jalannya ([DrainRun]): satu persetujuan destruktif untuk node itu
//   (`ActionRunner.approveScoped`, nama node diketik di Produksi) menjadi
//   sewa yang hanya mengeluarkan izin untuk cordon node itu dan eviction
//   pod di rencana yang disetujui. Cordon dulu, lalu eviction (`policy/v1`)
//   per pod; setiap langkah dry-run lalu permintaan nyata, tercatat
//   sendiri-sendiri. Tidak pernah hapus paksa.
// - 429 (PodDisruptionBudget atau API server sibuk) berarti eviction
//   ditolak, bukan diterapkan: pod itu dicoba lagi tiap 5 detik, dengan
//   dry-run baru. Nama PDB diambil dari pesan server (sebab
//   `DisruptionBudget`, dicek di lab k3s v1.31.5), bukan dicocokkan sendiri.
// - Hasil yang tidak pasti (putus setelah permintaan nyata terkirim) tidak
//   pernah diulang: pod itu dilaporkan "tidak bisa dipastikan" dan pod lain
//   tetap dilanjutkan, karena tiap eviction berdiri sendiri dan sudah
//   disetujui di rencananya.
// - Batas 10 menit, lalu berhenti dengan daftar sisa. Batal: eviction yang
//   belum dikirim tidak dikirim; node tetap di-cordon.
// - Tingkat turun ke Hanya-baca, mode hanya-baca global, atau server tab
//   berganti di tengah jalan: izin berikutnya ditolak gerbang, drain
//   berhenti, sisanya tidak dikirim.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show BuildContext;

import 'action_runner.dart';
import 'kube_client.dart';
import 'kube_errors.dart';
import 'protection.dart';

const kNodeType = KubeResourceType(
  group: '',
  version: 'v1',
  kind: 'Node',
  plural: 'nodes',
  namespaced: false,
);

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

String _nameOf(Map<String, dynamic> o) => _str(_map(o['metadata'])['name']);

/// Node sedang di-cordon (`spec.unschedulable`).
bool nodeCordoned(Map<String, dynamic> node) =>
    _map(node['spec'])['unschedulable'] == true;

/// Cordon ([on]) atau uncordon node [node].
KubeActionSpec cordonSpec(Map<String, dynamic> node, {required bool on}) {
  final name = _nameOf(node);
  final uid = _str(_map(node['metadata'])['uid']);
  return KubeActionSpec(
    action: KubeAction.mutate,
    verb: 'patch',
    type: kNodeType,
    name: name,
    title: on ? 'Cordon node $name' : 'Uncordon node $name',
    summary: on
        ? 'Pod baru tidak dijadwalkan lagi ke node $name. Pod yang sudah '
              'berjalan di sana tidak terganggu.'
        : 'Node $name bisa menerima pod baru lagi.',
    details: [
      on
          ? 'spec.unschedulable diisi true, seperti kubectl cordon.'
          : 'spec.unschedulable dihapus, seperti kubectl uncordon.',
      'Bila node $name sudah diganti objek baru bernama sama sejak dilihat, '
          'server menolaknya dan tidak ada yang diubah.',
    ],
    logNote: on ? 'unschedulable=true' : 'unschedulable dihapus',
    build: () {
      if (uid.isEmpty) throw ArgumentError('objeknya tidak membawa uid');
      return MutationRequest.patch(
        kNodeType,
        name: name,
        body: {
          'metadata': {'uid': uid},
          'spec': {'unschedulable': on ? true : null},
        },
      );
    },
  );
}

/// Satu pod di rencana drain.
@immutable
class PodRef {
  const PodRef({
    required this.namespace,
    required this.name,
    required this.uid,
    this.owner,
    this.emptyDirs = const [],
  });

  final String namespace;
  final String name;

  /// Prasyarat eviction: pod pengganti bernama sama tidak ikut dievakuasi.
  final String uid;

  /// Pengendalinya, mis. "ReplicaSet web-7d9f"; null = tanpa pengendali.
  final String? owner;

  /// Nama volume `emptyDir`-nya.
  final List<String> emptyDirs;

  String get label => '$namespace/$name';

  @override
  bool operator ==(Object other) =>
      other is PodRef &&
      other.namespace == namespace &&
      other.name == name &&
      other.uid == uid;

  @override
  int get hashCode => Object.hash(namespace, name, uid);

  @override
  String toString() => label;
}

/// Rencana drain satu node, dari pod yang berjalan di sana.
class DrainPlan {
  DrainPlan({
    required this.node,
    required this.evict,
    required this.skippedDaemonSet,
    required this.skippedMirror,
    required this.blockedUnmanaged,
    required this.withEmptyDir,
  });

  final String node;

  /// Pod berpengendali yang dievakuasi.
  final List<PodRef> evict;
  final List<PodRef> skippedDaemonSet;
  final List<PodRef> skippedMirror;

  /// Pod tanpa pengendali: tidak dibuat ulang setelah dievakuasi. Memblokir
  /// drain kecuali dicentang.
  final List<PodRef> blockedUnmanaged;

  /// Pod (di [evict] atau [blockedUnmanaged]) yang datanya di `emptyDir`
  /// hilang setelah dievakuasi. Butuh centang.
  final List<PodRef> withEmptyDir;

  /// Pod yang akan dievakuasi.
  List<PodRef> targets({required bool includeUnmanaged}) => [
    ...evict,
    if (includeUnmanaged) ...blockedUnmanaged,
  ];

  /// Alasan drain belum bisa dimulai dengan pilihan itu; null = bisa.
  String? refusal({
    required bool includeUnmanaged,
    required bool allowEmptyDir,
  }) {
    if (blockedUnmanaged.isNotEmpty && !includeUnmanaged) {
      return '${blockedUnmanaged.length} pod tanpa pengendali tidak akan '
          'dibuat ulang setelah dievakuasi. Centang bila memang boleh hilang.';
    }
    final lost = withEmptyDir
        .where((p) => includeUnmanaged || !blockedUnmanaged.contains(p))
        .length;
    if (lost > 0 && !allowEmptyDir) {
      return '$lost pod menyimpan data di emptyDir yang hilang setelah '
          'dievakuasi. Centang bila datanya boleh hilang.';
    }
    return null;
  }
}

const _mirrorAnnotation = 'kubernetes.io/config.mirror';

(String, String)? _controller(Map<String, dynamic> pod) {
  for (final r in _maps(_map(pod['metadata'])['ownerReferences'])) {
    if (r['controller'] == true) return (_str(r['kind']), _str(r['name']));
  }
  return null;
}

/// Rencana drain [node] dari [pods] (pod di node lain diabaikan). Pod yang
/// sudah selesai (Succeeded/Failed) ikut dievakuasi tanpa memblokir, seperti
/// kubectl drain.
DrainPlan planDrain(String node, List<Map<String, dynamic>> pods) {
  final evict = <PodRef>[];
  final daemon = <PodRef>[];
  final mirror = <PodRef>[];
  final unmanaged = <PodRef>[];
  final emptyDir = <PodRef>[];
  final sorted =
      [
        for (final p in pods)
          if (_str(_map(p['spec'])['nodeName']) == node) p,
      ]..sort((a, b) {
        final ma = _map(a['metadata']), mb = _map(b['metadata']);
        final c = _str(ma['namespace']).compareTo(_str(mb['namespace']));
        return c != 0 ? c : _str(ma['name']).compareTo(_str(mb['name']));
      });
  for (final p in sorted) {
    final meta = _map(p['metadata']);
    final owner = _controller(p);
    final phase = _str(_map(p['status'])['phase']);
    final finished = phase == 'Succeeded' || phase == 'Failed';
    final dirs = [
      for (final v in _maps(_map(p['spec'])['volumes']))
        if (v['emptyDir'] is Map) _str(v['name']),
    ];
    final ref = PodRef(
      namespace: _str(meta['namespace']),
      name: _str(meta['name']),
      uid: _str(meta['uid']),
      owner: owner == null ? null : '${owner.$1} ${owner.$2}',
      emptyDirs: dirs,
    );
    if (_map(meta['annotations']).containsKey(_mirrorAnnotation)) {
      mirror.add(ref);
    } else if (owner?.$1 == 'DaemonSet') {
      daemon.add(ref);
    } else {
      if (owner == null && !finished) {
        unmanaged.add(ref);
      } else {
        evict.add(ref);
      }
      if (dirs.isNotEmpty && !finished) emptyDir.add(ref);
    }
  }
  return DrainPlan(
    node: node,
    evict: evict,
    skippedDaemonSet: daemon,
    skippedMirror: mirror,
    blockedUnmanaged: unmanaged,
    withEmptyDir: emptyDir,
  );
}

/// Persetujuan drain [node] menurut [plan], untuk dialog izin: destruktif
/// atas node itu (di Produksi nama node diketik), dengan rencana lengkapnya
/// sebagai rincian.
KubeActionSpec drainSpec(
  Map<String, dynamic> node,
  DrainPlan plan, {
  required bool includeUnmanaged,
}) {
  final name = _nameOf(node);
  final targets = plan.targets(includeUnmanaged: includeUnmanaged);
  return KubeActionSpec(
    action: KubeAction.destructive,
    verb: 'patch',
    type: kNodeType,
    name: name,
    title: 'Drain node $name',
    summary:
        'Node $name di-cordon, lalu ${targets.length} pod dievakuasi satu per '
        'satu, menghormati PodDisruptionBudget. Tidak ada hapus paksa.',
    details: drainPlanLines(plan, includeUnmanaged: includeUnmanaged),
    logNote: 'drain: cordon + ${targets.length} eviction',
    build: cordonSpec(node, on: true).build,
  );
}

/// Eviction [pod] sebagai bagian drain [node].
KubeActionSpec evictionSpec(PodRef pod, {required String node}) =>
    KubeActionSpec(
      action: KubeAction.destructive,
      verb: 'create',
      type: _podType,
      namespace: pod.namespace,
      name: pod.name,
      title: 'Evakuasi pod ${pod.name}',
      summary:
          'Pod ${pod.label} dihentikan dengan masa tenggangnya, menghormati '
          'PodDisruptionBudget.',
      logNote: 'drain node $node',
      build: () => MutationRequest.evict(
        namespace: pod.namespace,
        name: pod.name,
        uid: pod.uid,
      ),
    );

/// Langkah satu pod dalam drain.
enum PodDrainPhase {
  /// Belum dikirim.
  pending,

  /// Dry-run sedang dikirim.
  checking,

  /// Dry-run berhasil; eviction nyata menunggu giliran.
  checked,

  /// Eviction nyata sedang dikirim.
  evicting,

  /// Ditolak 429 (PDB atau server sibuk); dicoba lagi.
  waiting,

  /// Eviction diterima: pod sedang berhenti.
  evicted,

  /// Pod sudah tidak ada (404).
  gone,

  /// Pod sudah diganti pod baru bernama sama (uid lain): tidak dievakuasi.
  replaced,

  /// Ditolak server; tidak dicoba lagi.
  failed,

  /// Permintaan nyata terkirim tetapi hasilnya tidak diketahui; tidak
  /// dikirim ulang.
  uncertain,

  /// Tidak dikirim (batal, batas waktu, izin berhenti).
  notSent,
}

@immutable
class PodDrainState {
  const PodDrainState(this.phase, {this.message, this.pdb, this.attempts = 0});
  final PodDrainPhase phase;

  /// Keterangan untuk pengguna.
  final String? message;

  /// Nama PodDisruptionBudget yang menahan (dari pesan server).
  final String? pdb;

  /// Eviction nyata yang sudah dikirim untuk pod ini.
  final int attempts;

  /// Selesai, apa pun hasilnya.
  bool get settled => const {
    PodDrainPhase.evicted,
    PodDrainPhase.gone,
    PodDrainPhase.replaced,
    PodDrainPhase.failed,
    PodDrainPhase.uncertain,
    PodDrainPhase.notSent,
  }.contains(phase);
}

/// Keadaan keseluruhan [DrainRun].
enum DrainPhase {
  /// Belum dimulai.
  ready,

  /// Dialog persetujuan terbuka.
  approving,

  /// Dry-run cordon dan eviction.
  checking,

  /// Hasil dry-run sedang dilihat pengguna.
  reviewing,
  cordoning,
  evicting,

  /// Semua pod selesai (lihat [PodDrainState] tiap pod).
  done,

  /// Dibatalkan pengguna.
  cancelled,

  /// Batas waktu habis.
  timedOut,

  /// Izin berhenti berlaku (tingkat, mode global, server) atau ditolak
  /// sebelum mulai.
  denied,

  /// Cordon atau dry-run gagal; tidak ada eviction yang dikirim.
  failed,
}

/// Nama PDB dari sebab 429 `DisruptionBudget` ("The disruption budget
/// web-pdb needs 1 healthy pods ..."); null bila tidak disebut.
String? pdbNameOf(KubeFailure f) {
  for (final c in f.causes) {
    if (c.reason != 'DisruptionBudget') continue;
    final m = _pdbName.firstMatch(c.message);
    if (m != null) return m[1];
  }
  return null;
}

bool _pdbBlocked(KubeFailure f) =>
    f.causes.any((c) => c.reason == 'DisruptionBudget');

final _pdbName = RegExp(r'disruption budget (\S+)');

/// Jalannya drain satu node. Pendengar diberi tahu tiap keadaan berubah.
class DrainRun extends ChangeNotifier {
  DrainRun(
    this._runner,
    this.plan, {
    required this.node,
    required this.includeUnmanaged,
    required this.allowEmptyDir,
    this.retryDelay = const Duration(seconds: 5),
    this.limit = const Duration(minutes: 10),
    Duration Function()? clock,
  }) : _clock = clock ?? _monotonic() {
    if (_nameOf(node) != plan.node) {
      throw ArgumentError('Rencana drain untuk node lain.');
    }
    for (final p in plan.targets(includeUnmanaged: includeUnmanaged)) {
      _states[p] = const PodDrainState(PodDrainPhase.pending);
    }
  }

  static Duration Function() _monotonic() {
    final w = Stopwatch()..start();
    return () => w.elapsed;
  }

  final ActionRunner _runner;
  final DrainPlan plan;

  /// Objek node saat drain diminta (uid untuk prasyarat cordon).
  final Map<String, dynamic> node;
  final bool includeUnmanaged;
  final bool allowEmptyDir;

  /// Jeda sebelum mencoba lagi pod yang ditolak 429.
  final Duration retryDelay;

  /// Batas waktu sejak cordon; sesudahnya berhenti dengan daftar sisa.
  final Duration limit;
  final Duration Function() _clock;

  String get nodeName => plan.node;

  final _states = <PodRef, PodDrainState>{};

  /// Pod yang tidak boleh dicoba sebelum waktu ini ([elapsed]): 429 bukan
  /// PDB dengan `Retry-After` lebih lama dari [retryDelay].
  final _notBefore = <PodRef, Duration>{};

  /// Pod yang muncul di node setelah rencana dibuat (dilihat sesudah cordon
  /// dan di akhir): tidak dievakuasi, karena tidak ada di rencana yang
  /// disetujui, tetapi dilaporkan.
  List<PodRef> get newcomers => List.unmodifiable(_newcomers.values);
  final _newcomers = <String, PodRef>{};

  /// Daftar pod di node tidak bisa dibaca ulang; pesannya.
  String? get newcomerProblem => _newcomerProblem;
  String? _newcomerProblem;

  /// Keadaan tiap pod yang dievakuasi, urut seperti rencananya.
  Map<PodRef, PodDrainState> get states => Map.unmodifiable(_states);

  DrainPhase get phase => _phase;
  DrainPhase _phase = DrainPhase.ready;

  /// Keterangan keadaan akhir (alasan berhenti, batal, gagal).
  String? get note => _note;
  String? _note;

  /// Node sudah di-cordon oleh drain ini.
  bool get cordoned => _cordoned;
  bool _cordoned = false;

  /// Sedang berjalan (setelah disetujui, sebelum selesai).
  bool get running => const {
    DrainPhase.checking,
    DrainPhase.reviewing,
    DrainPhase.cordoning,
    DrainPhase.evicting,
  }.contains(_phase);

  /// Sudah selesai, apa pun hasilnya.
  bool get finished => const {
    DrainPhase.done,
    DrainPhase.cancelled,
    DrainPhase.timedOut,
    DrainPhase.denied,
    DrainPhase.failed,
  }.contains(_phase);

  /// Selesai tanpa sisa: semua pod di rencana ditangani dan tidak ada pod
  /// baru di node (atau daftarnya tidak terbaca).
  bool get clean =>
      remaining.isEmpty && _newcomers.isEmpty && _newcomerProblem == null;

  /// Pod yang hasilnya tidak pasti (tidak dikirim ulang).
  List<PodRef> get uncertain => [
    for (final e in _states.entries)
      if (e.value.phase == PodDrainPhase.uncertain) e.key,
  ];

  /// Pod yang eviction-nya diterima, sudah tidak ada, atau sudah diganti pod
  /// di node lain.
  int get handled => _states.length - remaining.length;

  /// Pod yang belum berhasil dievakuasi: tidak dikirim, ditolak, atau tidak
  /// pasti.
  List<PodRef> get remaining => [
    for (final e in _states.entries)
      if (!const {
        PodDrainPhase.evicted,
        PodDrainPhase.gone,
        PodDrainPhase.replaced,
      }.contains(e.value.phase))
        e.key,
  ];

  Duration? _startedAt;

  /// Waktu berjalan sejak cordon.
  Duration get elapsed =>
      _startedAt == null ? Duration.zero : _clock() - _startedAt!;

  bool _cancelled = false;
  Completer<void>? _sleeping;
  bool _disposed = false;

  /// Persetujuan drain untuk dialog izin: rencana lengkapnya.
  KubeActionSpec approvalSpec() =>
      drainSpec(node, plan, includeUnmanaged: includeUnmanaged);

  /// Mulai: persetujuan, dry-run, hasil dry-run dilihat, cordon, eviction.
  /// Sekali saja. [c]: tempat dialognya.
  Future<void> start(BuildContext c) async {
    if (_phase != DrainPhase.ready) return;
    if (plan.refusal(
          includeUnmanaged: includeUnmanaged,
          allowEmptyDir: allowEmptyDir,
        )
        case final why?) {
      return _end(DrainPhase.denied, why);
    }
    final cordon = cordonSpec(node, on: true);
    final specs = {
      for (final p in _states.keys) p: evictionSpec(p, node: nodeName),
    };
    _set(DrainPhase.approving);
    final (:approval, :refused) = await _runner.approveScoped(
      c,
      approvalSpec(),
      [cordon, ...specs.values],
    );
    if (approval == null) {
      _markRemaining('Tidak dikirim.');
      return _end(
        switch (refused) {
          ActionCancelled() => DrainPhase.cancelled,
          ActionFailed() => DrainPhase.failed,
          _ => DrainPhase.denied,
        },
        switch (refused) {
          ActionCancelled() => 'Dibatalkan sebelum ada yang dikirim.',
          ActionDenied(:final reason) => reason,
          ActionFailed(:final failure) => failure.message,
          _ => null,
        },
      );
    }
    try {
      await _drive(c, approval, cordon, specs);
    } catch (e) {
      // Galat yang tidak terduga tidak boleh meninggalkan drain "berjalan"
      // selamanya, atau tab sibuk sampai ditutup.
      _markRemaining('Tidak dikirim: drain berhenti karena galat.');
      _end(
        DrainPhase.failed,
        'Drain berhenti karena galat ($e).'
        '${_cordoned ? ' Node $nodeName tetap di-cordon.' : ''}',
      );
    } finally {
      approval.close();
      _notify();
    }
  }

  Future<void> _drive(
    BuildContext c,
    ScopedApproval approval,
    KubeActionSpec cordon,
    Map<PodRef, KubeActionSpec> specs,
  ) async {
    // 1. Dry-run semuanya sebelum ada perubahan nyata.
    _set(DrainPhase.checking);
    final cordonStep = await approval.dryRun(cordon);
    if (cordonStep.failure case final f?) {
      _markRemaining('Tidak dikirim: dry-run cordon tidak berhasil.');
      return _end(_phaseOf(f), 'Dry-run cordon tidak berhasil: ${_why(f)}');
    }
    final ready = <PodRef, ScopedStep>{};
    // Peringatan server dari dry-run eviction tiap pod (mis. kebijakan dalam
    // mode warn), ditampilkan di langkah 2 bersama peringatan cordon.
    final warnings = [...cordonStep.dry!.warnings];
    for (final p in specs.keys) {
      if (_cancelled) return _cancelEnd();
      _put(p, const PodDrainState(PodDrainPhase.checking));
      final step = await approval.dryRun(specs[p]!);
      if (step.failure case ActionDenied(:final reason)) {
        _put(p, const PodDrainState(PodDrainPhase.pending));
        _markRemaining('Tidak dikirim: izin berhenti berlaku.');
        return _end(DrainPhase.denied, reason);
      }
      if (step.failure case final ActionFailed r) {
        _put(
          p,
          _withLog(
            await _refusedState(approval, p, r.failure, dryRun: true),
            r,
          ),
        );
      } else if (step.failure != null) {
        _put(p, const PodDrainState(PodDrainPhase.failed));
      } else {
        ready[p] = step;
        final w = step.dry!.warnings;
        warnings.addAll([for (final x in w) '${p.label}: $x']);
        _put(
          p,
          PodDrainState(
            PodDrainPhase.checked,
            message: w.isEmpty ? null : 'Peringatan server: ${w.join(' · ')}',
          ),
        );
      }
    }
    if (_cancelled) return _cancelEnd();

    // 2. Hasil dry-run dilihat pengguna.
    _set(DrainPhase.reviewing);
    if (!c.mounted) return _cancelEnd();
    final go = await approval.confirmDryRun(
      c,
      _reviewSpec(approval.spec),
      MutationResult(
        object: cordonStep.dry!.object,
        warnings: warnings,
        dryRun: true,
      ),
    );
    if (!go || _cancelled) {
      _markRemaining('Tidak dikirim.');
      return _end(
        approval.deniedReason == null
            ? DrainPhase.cancelled
            : DrainPhase.denied,
        approval.deniedReason ??
            'Dibatalkan setelah dry-run; node tidak di-cordon dan tidak ada '
                'pod yang dievakuasi.',
      );
    }

    // 3. Cordon.
    _set(DrainPhase.cordoning);
    _startedAt = _clock();
    final cordoned = await cordonStep.apply();
    if (cordoned.logProblem case final problem?) {
      _cordonLogProblem = problem;
    }
    switch (cordoned) {
      case ActionDone():
        _cordoned = true;
      case ActionDenied(:final reason):
        _markRemaining('Tidak dikirim: izin berhenti berlaku.');
        return _end(DrainPhase.denied, reason);
      case ActionUncertain(:final failure):
        _markRemaining('Tidak dikirim: hasil cordon tidak pasti.');
        return _end(
          DrainPhase.failed,
          'Cordon sudah terkirim tetapi hasilnya tidak bisa dipastikan '
          '(${failure.message}). Tidak ada pod yang dievakuasi; lihat node-nya '
          'sebelum mencoba lagi.',
        );
      case final r:
        _markRemaining('Tidak dikirim: cordon gagal.');
        return _end(DrainPhase.failed, 'Cordon gagal: ${_why(r)}');
    }

    // Pod yang dijadwalkan ke node selagi dialog terbuka (sebelum cordon)
    // tidak ada di rencana: dilaporkan, tidak dievakuasi.
    await _findNewcomers(approval);

    // 4. Eviction, bergiliran; yang ditahan 429 dicoba lagi di putaran
    //    berikutnya sesudah jeda, jadi satu PDB tidak menahan pod lain.
    _set(DrainPhase.evicting);
    while (true) {
      final pending = [
        for (final e in _states.entries)
          if (!e.value.settled) e.key,
      ];
      if (pending.isEmpty) break;
      for (final p in pending) {
        if (_cancelled) return _cancelEnd();
        if (_overdue) return _timeoutEnd();
        if (_notBefore[p] case final at? when elapsed < at) continue;
        final stop = await _attempt(approval, p, specs[p]!, ready.remove(p));
        if (stop != null) {
          _markRemaining('Tidak dikirim: izin berhenti berlaku.');
          return _end(DrainPhase.denied, stop);
        }
      }
      if (_states.values.every((s) => s.settled)) break;
      if (_cancelled) return _cancelEnd();
      await _sleep();
      if (_cancelled) return _cancelEnd();
      if (_overdue) return _timeoutEnd();
    }
    await _findNewcomers(approval);
    _end(DrainPhase.done, _doneNote());
  }

  String? _cordonLogProblem;

  /// Ringkasan akhir: eviction yang diterima (pod mungkin masih berhenti),
  /// yang tidak pasti dan yang gagal dipisah, lalu pod yang baru muncul.
  String _doneNote() {
    final unsure = uncertain;
    final failed = remaining.length - unsure.length;
    final fresh = newcomers;
    String names(List<PodRef> l) => l.map((p) => p.label).join(', ');
    return [
      if (failed == 0 && unsure.isEmpty)
        _states.isEmpty
            ? 'Tidak ada pod yang perlu dievakuasi.'
            : 'Eviction diterima untuk semua pod di rencana; pod mungkin '
                  'masih berhenti.'
      else ...[
        if (failed > 0)
          '$failed pod tidak berhasil dievakuasi; lihat daftarnya.',
        if (unsure.isNotEmpty)
          '${unsure.length} pod tidak pasti (tidak dikirim ulang): '
              '${names(unsure)}.',
      ],
      if (fresh.isNotEmpty)
        '${fresh.length} pod baru muncul di node setelah rencana dibuat dan '
            'tidak dievakuasi: ${names(fresh)}. Jalankan drain lagi untuk '
            'rencana baru.',
      ?_newcomerProblem,
      if (_cordonLogProblem case final problem?) 'Catatan aksi: $problem',
      'Node $nodeName tetap di-cordon sampai di-uncordon.',
    ].join(' ');
  }

  /// Daftar ulang pod di node; yang tidak ada di rencana masuk [newcomers].
  Future<void> _findNewcomers(ScopedApproval approval) async {
    final known = {
      for (final p in [
        ...plan.evict,
        ...plan.skippedDaemonSet,
        ...plan.skippedMirror,
        ...plan.blockedUnmanaged,
      ])
        p.uid,
    };
    try {
      final now = planDrain(
        nodeName,
        await approval.list(_podType, fieldSelector: 'spec.nodeName=$nodeName'),
      );
      _newcomerProblem = null;
      // Pengganti bernama sama sudah dilaporkan di baris pod-nya.
      final planned = {for (final p in _states.keys) p.label};
      for (final p in [...now.evict, ...now.blockedUnmanaged]) {
        if (!known.contains(p.uid) && !planned.contains(p.label)) {
          _newcomers[p.uid] = p;
        }
      }
    } on KubeFailure catch (f) {
      _newcomerProblem =
          'Daftar pod di node tidak bisa dibaca ulang (${f.message}), jadi pod '
          'yang baru muncul sesudah rencana dibuat tidak diperiksa.';
    }
    _notify();
  }

  /// Satu percobaan [p]; alasan bila izin berhenti (drain dihentikan).
  Future<String?> _attempt(
    ScopedApproval approval,
    PodRef p,
    KubeActionSpec spec,
    ScopedStep? checked,
  ) async {
    final before = _states[p]!;
    var step = checked;
    if (step == null) {
      _put(
        p,
        PodDrainState(
          PodDrainPhase.checking,
          attempts: before.attempts,
          pdb: before.pdb,
          message: before.message,
        ),
      );
      step = await approval.dryRun(spec);
      if (step.failure case ActionDenied(:final reason)) {
        _put(p, before);
        return reason;
      }
      if (step.failure case final ActionFailed r) {
        _put(
          p,
          _withLog(
            await _refusedState(
              approval,
              p,
              r.failure,
              dryRun: true,
              previous: before.attempts,
            ),
            r,
          ),
        );
        return null;
      }
      if (step.failure != null) {
        _put(p, PodDrainState(PodDrainPhase.failed, attempts: before.attempts));
        return null;
      }
    }
    // Batal atau batas waktu di antara dry-run dan permintaan nyata: yang
    // nyata tidak dikirim.
    if (_cancelled || _overdue) {
      _put(
        p,
        PodDrainState(
          PodDrainPhase.notSent,
          message: 'Hanya dry-run; eviction tidak dikirim.',
          attempts: before.attempts,
        ),
      );
      return null;
    }
    final attempts = before.attempts + 1;
    _put(p, PodDrainState(PodDrainPhase.evicting, attempts: attempts));
    final r = await step.apply();
    switch (r) {
      case ActionDone():
        _put(
          p,
          _withLog(
            PodDrainState(
              PodDrainPhase.evicted,
              attempts: attempts,
              message: 'Eviction diterima; pod sedang berhenti.',
            ),
            r,
          ),
        );
      case ActionDenied(:final reason):
        _put(
          p,
          PodDrainState(
            PodDrainPhase.notSent,
            message: 'Tidak dikirim.',
            attempts: before.attempts,
          ),
        );
        return reason;
      case ActionUncertain(:final gone, :final current):
        final now = current == null
            ? null
            : _str(_map(current['metadata'])['uid']);
        _put(
          p,
          _withLog(
            PodDrainState(
              PodDrainPhase.uncertain,
              attempts: attempts,
              message: gone || (now != null && now != p.uid)
                  ? 'Eviction terkirim tetapi jawabannya tidak sampai. '
                        'Pod-nya kini sudah tidak ada (atau sudah diganti), '
                        'jadi kemungkinan sudah dievakuasi. Tidak dikirim '
                        'ulang.'
                  : 'Eviction terkirim tetapi jawabannya tidak sampai, jadi '
                        'tidak bisa dipastikan. Tidak dikirim ulang; lihat '
                        'pod-nya.',
            ),
            r,
          ),
        );
      case ActionFailed(:final failure):
        _put(
          p,
          _withLog(
            await _refusedState(
              approval,
              p,
              failure,
              dryRun: false,
              previous: attempts,
            ),
            r,
          ),
        );
      case ActionCancelled():
        // Tidak ada yang dikirim.
        _put(
          p,
          PodDrainState(PodDrainPhase.notSent, attempts: before.attempts),
        );
    }
    return null;
  }

  /// [s] dengan pesan catatan aksi yang gagal ditulis dari [r], bila ada.
  static PodDrainState _withLog(PodDrainState s, ActionResult r) {
    final problem = r.logProblem;
    if (problem == null) return s;
    return PodDrainState(
      s.phase,
      message: [?s.message, 'Catatan aksi: $problem'].join(' '),
      pdb: s.pdb,
      attempts: s.attempts,
    );
  }

  /// Keadaan pod [p] setelah server menolak [f]. 409 tidak selalu berarti
  /// prasyarat uid gagal (eviction juga menjawab 409 saat PDB atau pod-nya
  /// berubah bersamaan), jadi pod-nya dibaca ulang dulu.
  Future<PodDrainState> _refusedState(
    ScopedApproval approval,
    PodRef p,
    KubeFailure f, {
    required bool dryRun,
    int previous = 0,
  }) async {
    final wait = 'dicoba lagi tiap ${retryDelay.inSeconds} detik';
    if (f.status == 429) {
      final pdb = pdbNameOf(f);
      final blocked = _pdbBlocked(f);
      final after = f.retryAfter;
      final longer = !blocked && after != null && after > retryDelay;
      if (longer) {
        _notBefore[p] = elapsed + after;
      } else {
        _notBefore.remove(p);
      }
      return PodDrainState(
        PodDrainPhase.waiting,
        attempts: previous,
        pdb: pdb,
        message: blocked
            ? pdb == null
                  ? 'Ditahan PodDisruptionBudget (namanya tidak disebut '
                        'server); $wait.'
                  : 'Ditahan PodDisruptionBudget $pdb; $wait.'
            : longer
            ? 'API server sedang sibuk (HTTP 429); dicoba lagi dalam '
                  '${after.inSeconds} detik, sesuai permintaan server.'
            : 'API server sedang sibuk (HTTP 429); $wait.',
      );
    }
    if (f.kind == KubeFailureKind.notFound) {
      return PodDrainState(
        PodDrainPhase.gone,
        attempts: previous,
        message: 'Pod-nya sudah tidak ada.',
      );
    }
    if (f.kind == KubeFailureKind.conflict) {
      final Map<String, dynamic>? now;
      try {
        now = await approval.read(
          _podType,
          namespace: p.namespace,
          name: p.name,
        );
      } on KubeFailure catch (e) {
        return PodDrainState(
          PodDrainPhase.failed,
          attempts: previous,
          message:
              'Server menjawab konflik (HTTP 409) dan pod-nya tidak bisa '
              'dibaca ulang (${e.message}), jadi tidak bisa dipastikan sudah '
              'pergi. Lihat pod-nya.',
        );
      }
      if (now == null) {
        return PodDrainState(
          PodDrainPhase.gone,
          attempts: previous,
          message: 'Pod-nya sudah tidak ada.',
        );
      }
      final meta = _map(now['metadata']);
      if (_str(meta['uid']) == p.uid) {
        return PodDrainState(
          PodDrainPhase.waiting,
          attempts: previous,
          message:
              'Server menjawab konflik (HTTP 409) karena pod atau '
              'PodDisruptionBudget-nya sedang berubah; $wait.',
        );
      }
      if (_str(_map(now['spec'])['nodeName']) == nodeName) {
        return PodDrainState(
          PodDrainPhase.failed,
          attempts: previous,
          message:
              'Diganti pod baru bernama sama yang masih di node ini; tidak '
              'dievakuasi karena bukan bagian rencana. Jalankan drain lagi '
              'untuk rencana baru.',
        );
      }
      return PodDrainState(
        PodDrainPhase.replaced,
        attempts: previous,
        message:
            'Pod ini sudah diganti pod baru bernama sama di node lain, jadi '
            'tidak dievakuasi.',
      );
    }
    return PodDrainState(
      PodDrainPhase.failed,
      attempts: previous,
      message: '${dryRun ? 'Dry-run ditolak' : 'Ditolak'}: ${f.message}',
    );
  }

  DrainPhase _phaseOf(ActionResult r) =>
      r is ActionDenied ? DrainPhase.denied : DrainPhase.failed;

  String _why(ActionResult r) => switch (r) {
    ActionDenied(:final reason) => reason,
    ActionFailed(:final failure) => failure.message,
    ActionUncertain(:final failure) => failure.message,
    _ => 'tidak diketahui',
  };

  KubeActionSpec _reviewSpec(KubeActionSpec approved) {
    final lines = <String>[];
    var ok = 0;
    for (final e in _states.entries) {
      final s = e.value;
      switch (s.phase) {
        case PodDrainPhase.checked:
          ok++;
        case PodDrainPhase.waiting:
          lines.add('${e.key.label}: ${s.message}');
        default:
          lines.add('${e.key.label}: ${s.message ?? s.phase.name}');
      }
    }
    return KubeActionSpec(
      action: approved.action,
      verb: approved.verb,
      type: approved.type,
      name: approved.name,
      title: approved.title,
      summary:
          'Dry-run cordon berhasil. Dry-run eviction: $ok dari '
          '${_states.length} pod diterima.',
      details: [
        ...lines,
        if (_states.isEmpty) 'Tidak ada pod yang perlu dievakuasi.',
        'Pod yang ditahan PodDisruptionBudget ditunggu dan dicoba lagi tiap '
            '${retryDelay.inSeconds} detik, paling lama '
            '${limit.inMinutes} menit.',
      ],
      logNote: approved.logNote,
      build: approved.build,
    );
  }

  bool get _overdue => _startedAt != null && elapsed >= limit;

  Future<void> _sleep() async {
    final c = _sleeping = Completer<void>();
    final t = Timer(retryDelay, () {
      if (!c.isCompleted) c.complete();
    });
    await c.future;
    t.cancel();
    _sleeping = null;
  }

  /// Hentikan: eviction yang belum dikirim tidak dikirim. Permintaan yang
  /// sedang di jalan tidak bisa ditarik; hasilnya tetap dicatat.
  void cancel() {
    if (finished || _cancelled) return;
    _cancelled = true;
    final s = _sleeping;
    if (s != null && !s.isCompleted) s.complete();
    _notify();
  }

  bool get cancelRequested => _cancelled;

  void _cancelEnd() {
    _markRemaining('Tidak dikirim: dibatalkan.');
    _end(
      DrainPhase.cancelled,
      _cordoned
          ? 'Dibatalkan. Eviction yang belum dikirim tidak dikirim. Node '
                '$nodeName tetap di-cordon: uncordon bila ingin menerima pod '
                'baru lagi.'
          : 'Dibatalkan sebelum node di-cordon; tidak ada yang berubah.',
    );
  }

  void _timeoutEnd() {
    _markRemaining('Tidak dikirim: batas waktu habis.');
    _end(
      DrainPhase.timedOut,
      'Batas ${limit.inMinutes} menit habis. ${remaining.length} pod belum '
      'dievakuasi; lihat daftar sisanya. Node $nodeName tetap di-cordon.',
    );
  }

  void _markRemaining(String message) {
    for (final e in _states.entries.toList()) {
      final s = e.value;
      if (!s.settled) {
        _states[e.key] = PodDrainState(
          PodDrainPhase.notSent,
          message: s.phase != PodDrainPhase.waiting
              ? message
              : s.pdb != null
              ? '$message Terakhir ditahan PodDisruptionBudget ${s.pdb}.'
              : '$message Terakhir ditolak server dengan HTTP 429.',
          pdb: s.pdb,
          attempts: s.attempts,
        );
      }
    }
  }

  void _put(PodRef p, PodDrainState s) {
    _states[p] = s;
    _notify();
  }

  void _set(DrainPhase p) {
    _phase = p;
    _notify();
  }

  void _end(DrainPhase p, String? note) {
    _phase = p;
    _note = note;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    cancel();
    super.dispose();
  }
}

/// Rencana drain dalam kalimat, untuk dialog izin.
List<String> drainPlanLines(DrainPlan plan, {required bool includeUnmanaged}) {
  String names(List<PodRef> l) {
    const max = 8;
    final shown = l.take(max).map((p) => p.label).join(', ');
    return l.length > max ? '$shown, dan ${l.length - max} lainnya' : shown;
  }

  final targets = plan.targets(includeUnmanaged: includeUnmanaged);
  final lost = [
    for (final p in plan.withEmptyDir)
      if (targets.contains(p)) p,
  ];
  return [
    if (targets.isEmpty)
      'Tidak ada pod yang perlu dievakuasi; node hanya di-cordon.'
    else
      'Akan dievakuasi (${targets.length}): ${names(targets)}.',
    if (plan.skippedDaemonSet.isNotEmpty)
      'Dilewati, milik DaemonSet (${plan.skippedDaemonSet.length}): '
          '${names(plan.skippedDaemonSet)}.',
    if (plan.skippedMirror.isNotEmpty)
      'Dilewati, static pod dari kubelet (${plan.skippedMirror.length}): '
          '${names(plan.skippedMirror)}.',
    if (includeUnmanaged && plan.blockedUnmanaged.isNotEmpty)
      'Tanpa pengendali, tidak dibuat ulang setelah dievakuasi '
          '(${plan.blockedUnmanaged.length}): ${names(plan.blockedUnmanaged)}.',
    if (lost.isNotEmpty)
      'Data emptyDir hilang (${lost.length}): ${names(lost)}.',
    if (plan.evict.isNotEmpty)
      'Pengendali pod tidak diperiksa masih ada: pod yang pengendalinya '
          'sudah dihapus tetap dievakuasi dan tidak dibuat ulang (kubectl '
          'drain menolaknya tanpa --force).',
  ];
}
