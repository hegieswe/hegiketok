// Satu jalur untuk setiap aksi pengubah dari tab cluster (spec 7.2, 7.3):
//
//   RBAC (`can`) → izin `KubeAccess` (dialog sesuai tingkat) → catatan
//   `begin` → dry-run server → dialog hasil dry-run dan peringatannya →
//   catatan `begin` permintaan nyata → permintaan nyata → catatan `finish`.
//
// Permintaan nyata tidak pernah dikirim sebelum pengguna melihat hasil
// dry-run, dan tidak pernah dikirim bila tingkat, mode hanya-baca global,
// atau server tab berubah di titik mana pun sebelumnya: izinnya diperiksa
// ulang oleh `KubeClient.mutate` tepat sebelum dikirim.
//
// Catatan aksi hanya memuat kategori galat (kode HTTP, jenis, nama field),
// tidak pernah pesan server atau webhook: pesan itu bisa memantulkan nilai
// yang dikirim, mis. isi Secret. Pesan utuhnya hanya tampil di dialog.
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show BuildContext;

import 'action_log.dart';
import 'cluster_session.dart';
import 'kube_access.dart';
import 'kube_client.dart';
import 'kube_errors.dart';
import 'line_diff.dart';
import 'protection.dart';

/// Satu aksi pengubah atas satu objek.
class KubeActionSpec {
  const KubeActionSpec({
    required this.action,
    required this.verb,
    required this.type,
    this.namespace,
    required this.name,
    required this.title,
    required this.summary,
    this.details = const [],
    required this.build,
    this.rbacVerb,
    this.rbacSubresource,
    this.diff,
    this.logNote,
    this.redact,
    this.confirmName,
    this.confirmKind,
    this.verify,
    this.selfShown,
  });

  /// [KubeAction.mutate] atau [KubeAction.destructive] (hapus, drain, scale
  /// ke 0, rollback).
  final KubeAction action;

  /// Verb RBAC permintaannya (`patch`, `update`, `create`, `delete`); harus
  /// sama dengan `build().verb`. Ikut dicatat.
  final String verb;
  final KubeResourceType type;

  /// null untuk resource tanpa namespace.
  final String? namespace;
  final String name;

  /// Nama aksinya, juga label tombol konfirmasi: "Hapus pod api-0".
  final String title;

  /// Akibatnya dalam satu atau dua kalimat; selalu tampil di dialog.
  final String summary;

  /// Akibat tambahan, satu butir per baris.
  final List<String> details;

  /// Permintaannya. Dipanggil sekali per [ActionRunner.run], dan permintaan
  /// yang sama dipakai untuk dry-run dan permintaan nyata.
  final MutationRequest Function() build;

  /// Pengganti [verb] untuk pemeriksaan RBAC.
  final String? rbacVerb;

  /// Pengganti subresource permintaan untuk pemeriksaan RBAC.
  final String? rbacSubresource;

  /// Diff baris perubahannya (edit YAML), tampil di dialog. Sudah aman
  /// ditampilkan: nilai Secret tersamar.
  final List<DiffLine>? diff;

  /// Keterangan tambahan untuk catatan aksi, sesudah [title]. Tanpa nilai
  /// Secret atau isi YAML.
  final String? logNote;

  /// Penyamar teks dari server (pesan galat, webhook, peringatan) sebelum
  /// ditampilkan, mis. nilai Secret yang dikirim; null = apa adanya.
  final String Function(String text)? redact;

  /// Nama yang diketik di Produksi bila bukan [name]: objek yang ditindak
  /// pengguna, mis. CronJob untuk Job yang dibuat darinya (namanya acak).
  final String? confirmName;

  /// Jenis objek [confirmName] untuk label dialog ("Ketik nama CronJob").
  final String? confirmKind;

  /// Pemeriksaan terakhir sesudah hasil dry-run disetujui, tepat sebelum
  /// permintaan nyata: alasan menolak (layak ditampilkan), atau null. Untuk
  /// permintaan tanpa prasyarat di server (membuat Job dari CronJob): objek
  /// asalnya dibaca ulang dan dibandingkan dengan yang dilihat pengguna.
  final Future<String?> Function(KubeClient client)? verify;

  /// Hasil yang ditampilkan pemanggilnya sendiri (mis. konflik yang dialog
  /// edit jelaskan di pitanya, atau hapus yang memberi tahu sesudah membaca
  /// ulang): [ActionRunner.run] tidak menampilkannya lagi.
  final bool Function(ActionResult result)? selfShown;

  /// Salinan dengan [selfShown] diganti [shown].
  KubeActionSpec shownBy(bool Function(ActionResult result) shown) =>
      KubeActionSpec(
        action: action,
        verb: verb,
        type: type,
        namespace: namespace,
        name: name,
        title: title,
        summary: summary,
        details: details,
        build: build,
        rbacVerb: rbacVerb,
        rbacSubresource: rbacSubresource,
        diff: diff,
        logNote: logNote,
        redact: redact,
        confirmName: confirmName,
        confirmKind: confirmKind,
        verify: verify,
        selfShown: shown,
      );

  /// Nama yang diketik di Produksi.
  String get typedName => confirmName ?? name;

  /// Jenis objek yang namanya diketik.
  String get typedKind => confirmName == null
      ? type.kind
      : (confirmKind ?? type.kind);
}

/// Hasil [ActionRunner.run].
sealed class ActionResult {
  const ActionResult({this.logProblem});

  /// Hasilnya tidak bisa dicatat (pesan [ActionLogUnavailable]); null bila
  /// tercatat atau tidak ada yang perlu dicatat.
  final String? logProblem;
}

/// Perubahan diterapkan.
class ActionDone extends ActionResult {
  const ActionDone(this.result, {super.logProblem});
  final MutationResult result;
}

/// Tidak dijalankan; [reason] layak ditampilkan.
class ActionDenied extends ActionResult {
  const ActionDenied(this.reason);
  final String reason;
}

/// Pengguna membatalkan sebelum ada perubahan.
class ActionCancelled extends ActionResult {
  const ActionCancelled();
}

/// Ditolak server: tidak ada yang berubah. [dryRun]: penolakannya saat
/// dry-run, jadi permintaan nyata tidak pernah dikirim.
class ActionFailed extends ActionResult {
  const ActionFailed(this.failure, {this.dryRun = false, super.logProblem});
  final KubeFailure failure;
  final bool dryRun;
}

/// Permintaan nyata sudah terkirim tetapi hasilnya tidak diketahui. Tidak
/// dikirim ulang. Objeknya dibaca ulang sesudahnya: [current] keadaannya
/// kini, [gone] objeknya sudah tidak ada, [rereadFailure] tidak terbaca.
class ActionUncertain extends ActionResult {
  const ActionUncertain(
    this.failure, {
    this.current,
    this.gone = false,
    this.rereadFailure,
    super.logProblem,
  });
  final KubeFailure failure;
  final Map<String, dynamic>? current;
  final bool gone;
  final KubeFailure? rereadFailure;
}

/// Dialog yang dipakai [ActionRunner]; di app `DialogActionUi`
/// (`features/kube/action_dialog.dart`).
abstract interface class ActionUi {
  /// Tanyakan [d] untuk [spec]. Tanpa [dryRun]: konfirmasi sesuai tingkat
  /// (jawabannya untuk `KubeAccess.request`). Dengan [dryRun]: hasil dry-run
  /// sudah ada, dan jawaban non-null berarti terapkan. null = batal.
  Future<Confirmation?> confirm(
    BuildContext c,
    AccessDecision d,
    KubeActionSpec spec, {
    required String cluster,
    required bool production,
    MutationResult? dryRun,
  });

  /// Tampilkan [result] (selain [ActionCancelled]).
  Future<void> show(
    BuildContext c,
    KubeActionSpec spec,
    ActionResult result, {
    required String cluster,
    required bool production,
  });
}

/// Kategori [f] untuk catatan aksi: kode HTTP, jenis, dan nama field yang
/// ditolak. Tanpa pesan server: bisa memantulkan nilai yang dikirim.
String failureCategory(KubeFailure f) {
  final fields = {
    for (final c in f.causes)
      ?c.field,
  }.take(5).toList();
  return [
    if (f.status != null) 'HTTP ${f.status}',
    f.kind.name,
    if (fields.isNotEmpty) 'field: ${fields.join(', ')}',
  ].join(', ');
}

/// Menjalankan aksi pengubah satu tab cluster, satu aksi pada satu waktu.
/// Pendengar diberi tahu saat [busy] berubah.
class ActionRunner extends ChangeNotifier {
  ActionRunner(
    this._session,
    this._access,
    this._log, {
    required this._ui,
  });

  final ClusterSession _session;
  final KubeAccess _access;

  /// Catatan aksi. Galat darinya = catatan tidak tersedia: aksi tidak
  /// dijalankan.
  final Future<ActionLog> Function() _log;
  final ActionUi _ui;

  bool _disposed = false;
  String? _running;

  /// Ada aksi yang sedang berjalan (dari klik sampai hasilnya dilaporkan).
  bool get busy => _running != null;

  /// Judul aksi yang sedang berjalan.
  String? get runningTitle => _running;

  /// Yang berjalan adalah persetujuan bercakupan ([approveScoped]) yang
  /// sudah diserahkan ke pemanggilnya (drain): ia punya tampilan dan
  /// peringatan tutupnya sendiri di dock.
  bool get scopedBusy => _scopedOpen;
  bool _scopedOpen = false;

  /// Ada alur yang sedang menyiapkan aksinya ([prepare]): membaca pod,
  /// PV, atau izin sebelum dialognya muncul.
  bool get preparing => _preparing;
  bool _preparing = false;

  /// Ambil giliran bersiap untuk alur yang bekerja async sebelum dialog
  /// pertamanya (mis. membaca pod di node sebelum rencana drain tampil):
  /// paling banyak satu per tab, jadi klik kedua tidak membuka dialog kedua.
  /// Hasilnya melepas giliran itu (boleh dipanggil berkali-kali); null =
  /// alur lain sedang bersiap.
  VoidCallback? beginPrepare() {
    if (_preparing) return null;
    _preparing = true;
    _notify();
    var done = false;
    return () {
      if (done) return;
      done = true;
      _preparing = false;
      _notify();
    };
  }

  /// Cluster tab ini sedang bertingkat Produksi: tampilan aksi ditandai
  /// merah.
  bool get production => _access.production;

  /// Pesan untuk konfirmasi menutup tab selagi [busy].
  static const closeWarning =
      'Aksi pengubah sedang berjalan. Menutup tab memutus sambungannya: bila '
      'permintaannya sudah terkirim, hasilnya tidak bisa dipastikan dari sini.';

  /// Jawaban RBAC yang mengizinkan, per koneksi.
  final _allowed = <String>{};
  KubeClient? _allowedFor;

  /// Alasan [spec] tidak bisa dijalankan sekarang, untuk tombol nonaktif;
  /// null = boleh dicoba. Dari tingkat perlindungan dan mode hanya-baca
  /// global dulu, lalu RBAC (`SelfSubjectAccessReview`). Galat saat
  /// bertanya ke server dianggap boleh: penolakannya tampil saat dijalankan.
  Future<String?> deniedReason(KubeActionSpec spec) async {
    if (blockedReason(spec) case final reason?) return reason;
    final client = _session.client;
    final (r, _) = _prepare(spec);
    if (client == null) return _notConnected;
    if (!identical(client, _allowedFor)) {
      _allowedFor = client;
      _allowed.clear();
    }
    final key = _rbacKey(spec, r);
    if (_allowed.contains(key)) return null;
    try {
      if (await _can(client, spec, r)) {
        if (identical(client, _allowedFor)) _allowed.add(key);
        return null;
      }
      return _rbacReason(spec, r);
    } catch (_) {
      return null;
    }
  }

  /// Bagian [deniedReason] yang tidak bertanya ke server: tingkat
  /// perlindungan, mode hanya-baca global, sambungan, dan permintaan yang
  /// tidak bisa dibuat. Tidak berubah sebelum [decisionChanges] berbunyi.
  String? blockedReason(KubeActionSpec spec) {
    final String target;
    try {
      (_, target) = _prepare(spec);
    } on KubeFailure catch (f) {
      return f.message;
    }
    if (_check(spec, target) case Denied(:final reason)) return reason;
    return _session.client == null ? _notConnected : null;
  }

  /// Berbunyi saat keputusan untuk tombol mungkin berubah: tingkat, mode
  /// global, server, atau sambungan.
  late final Listenable decisionChanges = Listenable.merge([_access, _session]);

  /// Jalankan [spec]. Klik kedua selagi aksi lain berjalan langsung
  /// [ActionCancelled], tanpa bertanya dan tanpa mengirim apa-apa (tombolnya
  /// sudah menunjukkan aksi yang berjalan). Semua hasil selain
  /// [ActionCancelled] sudah ditampilkan lewat [ActionUi.show], kecuali yang
  /// [KubeActionSpec.selfShown] (pemanggil yang menampilkannya).
  Future<ActionResult> run(BuildContext c, KubeActionSpec spec) async {
    if (_running != null) return const ActionCancelled();
    _running = spec.title;
    _notify();
    try {
      final result = await _run(c, spec);
      // Tab yang sudah ditutup tidak menampilkan apa-apa lagi.
      if (result is! ActionCancelled &&
          !(spec.selfShown?.call(result) ?? false) &&
          c.mounted) {
        await _ui.show(
          c,
          spec,
          result,
          cluster: _session.context.name,
          production: _access.production,
        );
      }
      return result;
    } finally {
      _running = null;
      _notify();
    }
  }

  Future<ActionResult> _run(BuildContext c, KubeActionSpec spec) async {
    final MutationRequest request;
    final String target;
    try {
      (request, target) = _prepare(spec);
    } on KubeFailure catch (f) {
      // Tidak ada yang dikirim: bukan penolakan server.
      return ActionDenied(f.message);
    }
    if (_check(spec, target) case Denied(:final reason)) {
      return ActionDenied(reason);
    }
    final client = _session.client;
    if (client == null) return const ActionDenied(_notConnected);

    // 1. RBAC. Galat bertanya dianggap boleh: servernya tetap menolak saat
    //    dry-run, dengan pesan yang jelas.
    try {
      if (!await _can(client, spec, request)) {
        return ActionDenied(_rbacReason(spec, request));
      }
    } catch (_) {}

    // Catatan dibuka sebelum bertanya, supaya pengguna tidak mengetik nama
    // untuk aksi yang toh tidak bisa dicatat.
    final ActionLog log;
    try {
      log = await _log();
    } catch (e) {
      return ActionDenied(_logReason(e));
    }

    // 2. Izin sesuai tingkat.
    Confirmation? answer;
    final grant = await _access.request(
      spec.action,
      target: target,
      typedName: spec.typedName,
      confirmName: spec.confirmName,
      confirm: (d) async => answer = await _confirm(c, d, spec),
    );
    if (grant == null) {
      if (answer case TypedName(:final text) when text != spec.typedName) {
        return const ActionDenied(
          'Nama yang diketik tidak sama dengan nama objeknya, jadi tidak ada '
          'yang dikirim.',
        );
      }
      if (answer == null) {
        return switch (_check(spec, target)) {
          Denied(:final reason) => ActionDenied(reason),
          _ => const ActionCancelled(),
        };
      }
      return ActionDenied(switch (_check(spec, target)) {
        Denied(:final reason) => reason,
        _ => _changed,
      });
    }

    // 3. Dry-run, tercatat.
    final String dryId;
    try {
      dryId = await log.begin(_record(spec, dryRun: true));
    } on ActionLogUnavailable catch (e) {
      return ActionDenied(e.message);
    }
    final MutationResult dry;
    try {
      dry = await client.mutate(request, grant: grant, dryRun: true);
    } on AccessDenied catch (e) {
      final problem = await _finish(
        log,
        dryId,
        ActionOutcome.cancelled,
        'izin tidak berlaku lagi sebelum dry-run dikirim',
        sent: ActionSent.notSent,
      );
      return problem == null ? ActionDenied(e.reason) : ActionDenied(problem);
    } catch (e) {
      final f = _failureOf(e);
      final problem = await _finish(
        log,
        dryId,
        ActionOutcome.failed,
        failureCategory(f),
        sent: ActionSent.notSent,
      );
      return ActionFailed(f, dryRun: true, logProblem: problem);
    }
    final dryProblem = await _finish(
      log,
      dryId,
      ActionOutcome.succeeded,
      null,
      sent: ActionSent.notSent,
    );
    if (dryProblem != null) return ActionDenied(dryProblem);

    // 4. Hasil dry-run dilihat pengguna, dengan keputusan saat ini. Izin yang
    //    toh tidak akan lolos lagi (mis. tingkat naik ke Produksi) tidak
    //    ditawarkan lagi.
    try {
      grant.recheck();
    } on AccessDenied catch (e) {
      return ActionDenied(e.reason);
    }
    final now = _check(spec, target);
    if (now case Denied(:final reason)) return ActionDenied(reason);
    if (!c.mounted) return const ActionCancelled();
    final go = await _confirm(c, now, spec, dryRun: dry);
    if (go == null) return const ActionCancelled();
    try {
      grant.recheck();
    } on AccessDenied catch (e) {
      return ActionDenied(e.reason);
    }
    if (spec.verify case final verify?) {
      final String? refusal;
      try {
        refusal = await verify(client);
      } catch (e) {
        return ActionDenied(
          'Pemeriksaan terakhir sebelum dikirim gagal ($e), jadi tidak ada '
          'yang dikirim.',
        );
      }
      if (refusal != null) return ActionDenied(refusal);
    }

    // 5. Permintaan nyata, tercatat sebelum dikirim.
    final String realId;
    try {
      realId = await log.begin(_record(spec, dryRun: false));
    } on ActionLogUnavailable catch (e) {
      return ActionDenied(e.message);
    }
    return _real(log, realId, client, spec, request, grant);
  }

  /// Permintaan nyata yang sudah tercatat [id], lalu hasilnya dicatat.
  /// Keberhasilan dicatat di luar penangkap galat permintaan, jadi perubahan
  /// yang sudah diterapkan tidak pernah dilaporkan gagal.
  Future<ActionResult> _real(
    ActionLog log,
    String id,
    KubeClient client,
    KubeActionSpec spec,
    MutationRequest request,
    AccessGrant grant,
  ) async {
    final MutationResult done;
    try {
      done = await client.mutate(request, grant: grant, dryRun: false);
    } on AccessDenied catch (e) {
      // Ditolak gerbang (atau sambungan sudah ditutup) sebelum ada byte
      // terkirim.
      final problem = await _finish(
        log,
        id,
        ActionOutcome.cancelled,
        'tidak dikirim: ${e.reason}',
        sent: ActionSent.notSent,
      );
      return ActionDenied(problem ?? e.reason);
    } on MutationUncertain catch (u) {
      final problem = await _finish(
        log,
        id,
        ActionOutcome.uncertain,
        failureCategory(u.failure),
        sent: ActionSent.uncertain,
      );
      return _reread(client, spec, u.failure, problem);
    } catch (e) {
      final f = _failureOf(e);
      final problem = await _finish(
        log,
        id,
        ActionOutcome.failed,
        failureCategory(f),
        sent: ActionSent.rejected,
      );
      return ActionFailed(f, logProblem: problem);
    }
    final problem = await _finish(log, id, ActionOutcome.succeeded, null);
    return ActionDone(done, logProblem: problem);
  }

  /// Satu persetujuan untuk serangkaian aksi [steps] yang sudah ditampilkan
  /// ke pengguna lewat [approval] (drain: cordon node lalu eviction tiap pod
  /// di rencananya).
  ///
  /// Urutannya sama dengan [run] sampai izin: tingkat, sambungan, RBAC
  /// ([approval] dan tiap langkah), catatan aksi, lalu dialog izin untuk
  /// [approval] (di Produksi nama objek [approval] yang diketik). Izinnya
  /// dijadikan sewa bercakupan ([AccessGrant.scopedLease]) yang hanya
  /// mengeluarkan izin untuk target [steps]; target lain ditolak.
  ///
  /// Selama persetujuan terbuka, [busy] benar dengan judul [approval]; tutup
  /// dengan [ScopedApproval.close]. Hasilnya: persetujuan, atau
  /// [ActionResult] penolakan/pembatalan (tanpa dialog hasil).
  Future<({ScopedApproval? approval, ActionResult? refused})> approveScoped(
    BuildContext c,
    KubeActionSpec approval,
    List<KubeActionSpec> steps,
  ) async {
    ({ScopedApproval? approval, ActionResult? refused}) no(ActionResult r) =>
        (approval: null, refused: r);
    if (_running != null) return no(const ActionCancelled());
    // Langkah turunan membawa aksi persetujuannya: langkah yang lebih ketat
    // akan melewati konfirmasi yang seharusnya diminta.
    for (final s in steps) {
      if (s.action == KubeAction.destructive &&
          approval.action != KubeAction.destructive) {
        return no(
          ActionDenied(
            'Langkah "${s.title}" butuh persetujuan yang lebih tegas daripada '
            '"${approval.title}", jadi tidak dijalankan.',
          ),
        );
      }
    }
    final String target;
    final List<(KubeActionSpec, MutationRequest, String)> prepared;
    try {
      final (_, t) = _prepare(approval);
      target = t;
      prepared = [
        for (final s in steps)
          switch (_prepare(s)) {
            (final r, final st) => (s, r, st),
          },
      ];
    } on KubeFailure catch (f) {
      return no(ActionDenied(f.message));
    }
    if (_check(approval, target) case Denied(:final reason)) {
      return no(ActionDenied(reason));
    }
    final client = _session.client;
    if (client == null) return no(const ActionDenied(_notConnected));

    _running = approval.title;
    _notify();
    var handedOver = false;
    try {
      // RBAC: per namespace dulu (satu pertanyaan untuk banyak pod), per
      // nama bila yang itu ditolak. Galat bertanya dianggap boleh, seperti
      // [run].
      final asked = <String, bool>{};
      Future<bool> allowed(KubeActionSpec s, MutationRequest r) async {
        final wide = [
          _rbacVerb(s),
          s.type.group,
          s.type.plural,
          _rbacSub(s, r) ?? '',
          s.namespace ?? '',
        ].join('\u0000');
        try {
          final ok = asked[wide] ??= await client.can(
            _rbacVerb(s),
            s.type,
            subresource: _rbacSub(s, r),
            namespace: s.namespace,
          );
          return ok || await _can(client, s, r);
        } catch (_) {
          return true;
        }
      }

      final (approvalRequest, _) = _prepare(approval);
      if (!await allowed(approval, approvalRequest)) {
        return no(ActionDenied(_rbacReason(approval, approvalRequest)));
      }
      for (final (s, r, _) in prepared) {
        if (!await allowed(s, r)) return no(ActionDenied(_rbacReason(s, r)));
      }

      final ActionLog log;
      try {
        log = await _log();
      } catch (e) {
        return no(ActionDenied(_logReason(e)));
      }

      Confirmation? answer;
      final grant = await _access.request(
        approval.action,
        target: target,
        typedName: approval.typedName,
        confirmName: approval.confirmName,
        confirm: (d) async => answer = await _confirm(c, d, approval),
      );
      if (grant == null) {
        if (answer case TypedName(:final text)
            when text != approval.typedName) {
          return no(
            const ActionDenied(
              'Nama yang diketik tidak sama dengan nama objeknya, jadi tidak '
              'ada yang dikirim.',
            ),
          );
        }
        return no(switch (_check(approval, target)) {
          Denied(:final reason) => ActionDenied(reason),
          _ when answer == null => const ActionCancelled(),
          _ => const ActionDenied(_changed),
        });
      }
      final AccessLease lease;
      try {
        lease = grant.scopedLease(approval.action, [
          for (final (_, _, t) in prepared) t,
        ]);
      } on AccessDenied catch (e) {
        return no(ActionDenied(e.reason));
      }
      handedOver = true;
      return (
        approval: ScopedApproval._(this, approval, target, lease, log, client),
        refused: null,
      );
    } finally {
      if (!handedOver) {
        _running = null;
        _notify();
      }
    }
  }

  /// Permintaan [spec] dan targetnya; [KubeFailure] bila tidak bisa dibuat
  /// atau bukan untuk objek [spec].
  (MutationRequest, String) _prepare(KubeActionSpec spec) {
    final MutationRequest r;
    try {
      r = spec.build();
      if (r.verb != spec.verb ||
          r.type != spec.type ||
          r.namespace != spec.namespace ||
          r.name != spec.name) {
        throw ArgumentError('permintaannya untuk objek atau verb lain');
      }
      return (
        r,
        mutationTarget(
          r.verb,
          r.type,
          namespace: r.namespace,
          name: r.name,
          subresource: r.subresource,
        ),
      );
    } on ArgumentError catch (e) {
      throw KubeFailure(
        KubeFailureKind.other,
        'Aksi "${spec.title}" tidak bisa disiapkan: ${e.message}.',
        hint: 'Muat ulang objeknya, lalu coba lagi.',
      );
    }
  }

  /// Keputusan saat ini untuk [spec] pada [target].
  AccessDecision _check(KubeActionSpec spec, String target) => _access.check(
    spec.action,
    target: target,
    confirmName: spec.confirmName,
  );

  /// Tab yang sudah ditutup (atau [c] yang sudah dilepas) = batal.
  Future<Confirmation?> _confirm(
    BuildContext c,
    AccessDecision d,
    KubeActionSpec spec, {
    MutationResult? dryRun,
  }) {
    if (_disposed || !c.mounted) return Future.value();
    return _ui.confirm(
      c,
      d,
      spec,
      cluster: _session.context.name,
      production: _access.production,
      dryRun: dryRun,
    );
  }

  static String? _rbacSub(KubeActionSpec spec, MutationRequest r) =>
      spec.rbacSubresource ?? r.subresource;

  static String _rbacVerb(KubeActionSpec spec) => spec.rbacVerb ?? spec.verb;

  /// Objek baru belum bernama saat diotorisasi: RBAC per nama tidak berlaku
  /// untuk `create` ke koleksi.
  static String? _rbacName(KubeActionSpec spec, MutationRequest r) =>
      _rbacVerb(spec) == 'create' && _rbacSub(spec, r) == null
      ? null
      : spec.name;

  static String _rbacKey(KubeActionSpec spec, MutationRequest r) => [
    _rbacVerb(spec),
    spec.type.group,
    spec.type.plural,
    _rbacSub(spec, r) ?? '',
    spec.namespace ?? '',
    _rbacName(spec, r) ?? '',
  ].join('\u0000');

  Future<bool> _can(KubeClient client, KubeActionSpec spec, MutationRequest r) =>
      client.can(
        _rbacVerb(spec),
        spec.type,
        subresource: _rbacSub(spec, r),
        namespace: spec.namespace,
        name: _rbacName(spec, r),
      );

  static String _rbacReason(KubeActionSpec spec, MutationRequest r) {
    final sub = _rbacSub(spec, r);
    final resource = '${spec.type.plural}${sub == null ? '' : '/$sub'}';
    final group = spec.type.group.isEmpty
        ? ''
        : ' (grup ${spec.type.group})';
    final scope = spec.namespace == null
        ? 'di tingkat cluster'
        : 'di namespace ${spec.namespace}';
    return 'Butuh izin ${_rbacVerb(spec)} $resource$group $scope.';
  }

  static const _notConnected =
      'Cluster belum tersambung. Tunggu sampai tersambung, lalu coba lagi.';

  static const _changed =
      'Tingkat perlindungan, mode hanya-baca, atau server tab ini berubah '
      'selagi dialog terbuka, jadi tidak ada yang dikirim. Ulangi dari awal.';

  static String _logReason(Object e) => e is ActionLogUnavailable
      ? e.message
      : 'Catatan aksi tidak bisa dibuka ($e), jadi aksinya tidak dijalankan.';

  ActionRecord _record(KubeActionSpec spec, {required bool dryRun}) =>
      ActionRecord(
        time: DateTime.now(),
        contextName: _session.context.name,
        contextFile: _session.context.sourcePath,
        server: _session.context.cluster.server.toString(),
        namespace: spec.namespace,
        kind: spec.type.kind,
        name: spec.name,
        verb: spec.verb,
        dryRun: dryRun,
        detail: spec.logNote == null
            ? spec.title
            : '${spec.title} · ${spec.logNote}',
      );

  /// Catat hasil; pesan galatnya bila gagal.
  static Future<String?> _finish(
    ActionLog log,
    String id,
    ActionOutcome o,
    String? detail, {
    ActionSent sent = ActionSent.applied,
  }) async {
    try {
      await log.finish(id, o, detail: detail, sent: sent);
      return null;
    } on ActionLogUnavailable catch (e) {
      return e.message;
    } catch (e) {
      // Galat lain tidak boleh mengubah hasil aksinya.
      return 'Hasil aksi ini tidak bisa dicatat ($e).';
    }
  }

  static KubeFailure _failureOf(Object e) => switch (e) {
    KubeFailure() => e,
    _ => describeKubeError(e),
  };

  /// Baca ulang objeknya setelah hasil yang tidak pasti (GET, tanpa izin
  /// pengubah).
  Future<ActionUncertain> _reread(
    KubeClient client,
    KubeActionSpec spec,
    KubeFailure failure,
    String? logProblem,
  ) async {
    try {
      final o = await client.getJson(
        spec.type.path(namespace: spec.namespace, name: spec.name),
      );
      return ActionUncertain(failure, current: o, logProblem: logProblem);
    } catch (e) {
      final f = _failureOf(e);
      return f.kind == KubeFailureKind.notFound
          ? ActionUncertain(failure, gone: true, logProblem: logProblem)
          : ActionUncertain(failure, rereadFailure: f, logProblem: logProblem);
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// Persetujuan dari [ActionRunner.approveScoped]. Tiap langkah tetap
/// dry-run dulu lalu permintaan nyata, dengan izin sekali pakai baru dari
/// sewanya, dan tercatat sendiri-sendiri di catatan aksi.
class ScopedApproval {
  ScopedApproval._(
    this._runner,
    this.spec,
    this._target,
    this._lease,
    this._log,
    this._client,
  ) {
    _runner._access.addListener(_watch);
    _runner._scopedOpen = true;
  }

  final ActionRunner _runner;

  /// Aksi yang disetujui (mis. "Drain node worker-1").
  final KubeActionSpec spec;
  final String _target;
  final AccessLease _lease;
  final ActionLog _log;
  final KubeClient _client;
  bool _closed = false;

  /// Alasan persetujuan ini tidak berlaku lagi sekarang (tingkat, mode
  /// hanya-baca global, server tab, atau sudah ditutup); null = masih.
  String? get deniedReason {
    if (_closed || _lease.expired) return _revokedReason ?? _expiredReason;
    return switch (_runner._check(spec, _target)) {
      Denied(:final reason) => reason,
      _ => null,
    };
  }

  /// Alasan sewa digugurkan oleh [_watch].
  String? _revokedReason;

  /// Setiap perubahan tingkat, mode global, atau server: bila sewanya kini
  /// tidak lolos, ia gugur selamanya. Menyalakan lalu mematikan lagi mode
  /// hanya-baca di antara dua permintaan tetap menghentikan sisanya.
  void _watch() {
    if (_closed || _lease.expired) return;
    try {
      _lease.recheck();
    } on AccessDenied catch (e) {
      _revokedReason =
          '${e.reason} Persetujuan ini dihentikan; ulangi dari awal bila '
          'masih perlu.';
      _lease.revoke();
    }
  }

  static const _expiredReason =
      'Izin akses sudah tidak berlaku. Ulangi dari awal.';

  /// Dry-run [step] dengan izin baru dari sewa (ditolak bila targetnya di
  /// luar yang disetujui), tercatat.
  Future<ScopedStep> dryRun(KubeActionSpec step) async {
    final MutationRequest request;
    final String target;
    try {
      (request, target) = _runner._prepare(step);
    } on KubeFailure catch (f) {
      return ScopedStep._failed(this, step, ActionDenied(f.message));
    }
    if (_closed) {
      return ScopedStep._failed(this, step, const ActionDenied(_expiredReason));
    }
    final AccessGrant grant;
    try {
      grant = _lease.issueFor(target);
    } on AccessDenied catch (e) {
      return ScopedStep._failed(this, step, ActionDenied(e.reason));
    }
    final String id;
    try {
      id = await _log.begin(_runner._record(step, dryRun: true));
    } on ActionLogUnavailable catch (e) {
      return ScopedStep._failed(this, step, ActionDenied(e.message));
    }
    try {
      final dry = await _client.mutate(request, grant: grant, dryRun: true);
      final problem = await ActionRunner._finish(
        _log,
        id,
        ActionOutcome.succeeded,
        null,
        sent: ActionSent.notSent,
      );
      if (problem != null) {
        return ScopedStep._failed(this, step, ActionDenied(problem));
      }
      return ScopedStep._(this, step, request, grant, dry);
    } on AccessDenied catch (e) {
      final problem = await ActionRunner._finish(
        _log,
        id,
        ActionOutcome.cancelled,
        'izin tidak berlaku lagi sebelum dry-run dikirim',
        sent: ActionSent.notSent,
      );
      return ScopedStep._failed(this, step, ActionDenied(problem ?? e.reason));
    } catch (e) {
      final f = ActionRunner._failureOf(e);
      final problem = await ActionRunner._finish(
        _log,
        id,
        ActionOutcome.failed,
        failureCategory(f),
        sent: ActionSent.notSent,
      );
      return ScopedStep._failed(
        this,
        step,
        ActionFailed(f, dryRun: true, logProblem: problem),
      );
    }
  }

  /// Tampilkan hasil dry-run ([shown] memuat ringkasannya, [dry] hasil
  /// langkah pertamanya) dengan keputusan saat ini; true = terapkan.
  Future<bool> confirmDryRun(
    BuildContext c,
    KubeActionSpec shown,
    MutationResult dry,
  ) async {
    if (deniedReason != null) return false;
    // Sewa yang toh tidak akan mengeluarkan izin lagi (mis. tingkat naik ke
    // Produksi) tidak ditawarkan.
    try {
      _lease.recheck();
    } on AccessDenied {
      return false;
    }
    final now = _runner._check(spec, _target);
    if (!c.mounted) return false;
    final go = await _runner._confirm(c, now, shown, dryRun: dry);
    return go != null && deniedReason == null;
  }

  /// Baca [type] bernama [name] (GET, tanpa izin pengubah), untuk
  /// memastikan jawaban yang meragukan (mis. 409 eviction); null bila sudah
  /// tidak ada. Galat lain dilempar sebagai [KubeFailure].
  Future<Map<String, dynamic>?> read(
    KubeResourceType type, {
    String? namespace,
    required String name,
  }) async {
    try {
      return await _client.getJson(
        type.path(namespace: namespace, name: name),
      );
    } catch (e) {
      final f = ActionRunner._failureOf(e);
      if (f.kind == KubeFailureKind.notFound) return null;
      throw f;
    }
  }

  /// Semua [type] dengan [fieldSelector] (LIST, tanpa izin pengubah).
  Future<List<Map<String, dynamic>>> list(
    KubeResourceType type, {
    String? fieldSelector,
  }) async {
    try {
      return [
        await for (final page in _client.listPages(
          type,
          fieldSelector: fieldSelector,
        ))
          ...page.items,
      ];
    } catch (e) {
      throw ActionRunner._failureOf(e);
    }
  }

  /// Akhiri persetujuan: sewanya gugur, dan tab boleh menjalankan aksi lain.
  void close() {
    if (_closed) return;
    _closed = true;
    _lease.revoke();
    _runner._access.removeListener(_watch);
    _runner._scopedOpen = false;
    _runner._running = null;
    _runner._notify();
  }
}

/// Satu langkah [ScopedApproval]: dry-run-nya sudah dikirim.
class ScopedStep {
  ScopedStep._(this._approval, this.spec, this._request, this._grant, this.dry)
    : failure = null;

  ScopedStep._failed(this._approval, this.spec, ActionResult this.failure)
    : _request = null,
      _grant = null,
      dry = null;

  final ScopedApproval _approval;
  final KubeActionSpec spec;
  final MutationRequest? _request;
  final AccessGrant? _grant;

  /// Hasil dry-run yang berhasil; null bila [failure].
  final MutationResult? dry;

  /// Dry-run tidak berhasil atau tidak dikirim: [ActionDenied] (izin, mis.
  /// tingkat turun ke Hanya-baca) atau [ActionFailed] (ditolak server).
  final ActionResult? failure;
  bool _applied = false;

  /// Permintaan nyata, persis sama dengan dry-run-nya; sekali saja.
  /// Tercatat sebelum dikirim. Hasil yang tidak pasti tidak pernah dikirim
  /// ulang: objeknya dibaca ulang.
  Future<ActionResult> apply() async {
    final request = _request;
    final grant = _grant;
    if (failure != null || request == null || grant == null || _applied) {
      return ActionDenied(
        failure == null
            ? 'Langkah ini sudah dijalankan.'
            : 'Dry-run langkah ini tidak berhasil, jadi tidak dikirim.',
      );
    }
    _applied = true;
    final a = _approval;
    if (a._closed) return const ActionDenied(ScopedApproval._expiredReason);
    final runner = a._runner;
    final String id;
    try {
      id = await a._log.begin(runner._record(spec, dryRun: false));
    } on ActionLogUnavailable catch (e) {
      return ActionDenied(e.message);
    }
    return runner._real(a._log, id, a._client, spec, request, grant);
  }
}
