// Membuka shell container ke dock: izin RBAC pods/exec, keadaan pod yang
// sekarang, pemilih container, konfirmasi, lalu sesi. Dimiliki tab cluster.
//
// Persetujuan hanya berlaku untuk yang ditampilkan. Pod-nya dibaca ulang
// sebelum memilih dan sesudah tiap dialog: nama yang sama dengan uid lain
// adalah pod lain. Pemeriksaan terakhir ada di `ExecSession`, setelah shell
// dibuka dan sebelum bisa dipakai.
//
// Container debug ephemeral (image tanpa shell, atau tombol Debug di detail
// pod): dialog image dan sasaran, lalu dua izin terpisah. Menambah container
// adalah aksi pengubah lewat `ActionRunner` (RBAC, izin sesuai tingkat, di
// Produksi nama pod diketik, dry-run, catatan aksi). Setelah container-nya
// berjalan, shell-nya dibuka lewat attach dengan izin `shell` baru (di
// Produksi satu klik lagi), tidak pernah dengan izin pengubah tadi.
import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../kube/action_runner.dart';
import '../../kube/cluster_session.dart';
import '../../kube/cluster_settings.dart';
import '../../kube/debug_container.dart';
import '../../kube/kube_access.dart';
import '../../kube/kube_channel.dart' show execTarget;
import '../../kube/kube_client.dart';
import '../../kube/kube_errors.dart';
import '../../kube/kubectl_fallback.dart';
import '../../kube/protection.dart';
import 'access_dialog.dart';
import 'cluster_dock.dart';
import 'container_picker.dart';
import 'debug_dialog.dart';
import 'exec_view.dart';
import 'kube_action_button.dart';
import 'pod_permission.dart';
import 'resource_summary.dart' show kubeToast;

/// Tidak jadi dibuka; [message] untuk pengguna.
/// [pod] (mentah) sudah memuat container ephemeral [name].
bool _hasEphemeral(Map<String, dynamic> pod, String name) {
  final spec = pod['spec'];
  final list = spec is Map ? spec['ephemeralContainers'] : null;
  return list is List && list.any((c) => c is Map && c['name'] == name);
}

class _Refused implements Exception {
  const _Refused(this.message, {this.mentionsKept = false});
  final String message;

  /// [message] sudah menyebut bahwa container debug-nya tetap ada di pod.
  final bool mentionsKept;
}

/// Pendengar diberi tahu saat jawaban izin tiba atau [isOpening] berubah.
class ShellLauncher extends ChangeNotifier {
  ShellLauncher({
    required this.session,
    required this.access,
    required this.dock,
    this.kubectl,
    this.runner,
    this.debugImages,
  }) {
    _permission.addListener(notifyListeners);
    _attach.addListener(notifyListeners);
  }

  final ClusterSession session;
  final KubeAccess access;
  final DockController dock;

  /// Lihat [ShellDockItem.kubectl].
  final KubectlFallback? kubectl;

  /// Jalur aksi pengubah tab, untuk menambah container debug; null = tanpa
  /// container debug.
  final ActionRunner? runner;

  /// Tempat image debug diingat per cluster; null = tidak diingat.
  final ClusterSettingsRepository? Function()? debugImages;

  late final _attach = PodPermission(
    session,
    subresource: 'attach',
    // Seperti exec: server lama memetakan WebSocket GET ke `get`.
    verbs: const ['create', 'get'],
  );

  /// Batas dan jarak membaca pod selama menunggu container debug.
  @visibleForTesting
  Duration debugWaitLimit = kDebugWaitLimit;
  @visibleForTesting
  Duration debugPollInterval = const Duration(seconds: 1);

  late final _permission = PodPermission(
    session,
    subresource: 'exec',
    // Server lama memetakan WebSocket GET ke `get`, yang baru ke `create`.
    verbs: const ['create', 'get'],
  );

  bool _disposed = false;

  /// Pod yang sedang dibuka dan tanda pembukaannya; permintaan terbaru
  /// menggantikan yang lama.
  (String, Object)? _opening;

  static String _id(Map<String, dynamic> pod) {
    final m = metaOf(pod);
    return '${m['namespace']}/${m['name']}/${m['uid']}';
  }

  bool isOpening(Map<String, dynamic> pod) => _opening?.$1 == _id(pod);

  /// Alasan shell [pod] tidak bisa dibuka, sejauh yang diketahui.
  String? denied(Map<String, dynamic> pod) {
    if (access.check(KubeAction.shell) case Denied(:final reason)) {
      return reason;
    }
    return _permission.denied(kPodType, pod)
        ? _permission.reason(pod)
        : nothingRunning(pod);
  }

  /// Ditolak karena izin RBAC, yang bisa diperiksa lagi dengan [open].
  bool canRecheck(Map<String, dynamic> pod) =>
      access.check(KubeAction.shell) is! Denied &&
      _permission.denied(kPodType, pod);

  /// Lihat [PodPermission.check].
  Future<bool> check(Map<String, dynamic> pod, {bool again = false}) =>
      _permission.check(kPodType, pod, again: again);

  /// Buka shell di [pod], atau tampilkan yang masih hidup di container yang
  /// sama. Bila tidak bisa, alasannya ditampilkan.
  Future<void> open(BuildContext context, Map<String, dynamic> pod) =>
      _guarded(context, pod, null);

  Future<void> _reopen(BuildContext context, ShellDockItem item) =>
      _guarded(context, {
        'metadata': {
          'namespace': item.namespace,
          'name': item.pod,
          'uid': item.uid,
        },
      }, item);

  Future<void> _guarded(
    BuildContext context,
    Map<String, dynamic> pod,
    ShellDockItem? again,
  ) async {
    final id = _id(pod);
    if (_disposed || _opening?.$1 == id) return;
    final from = DockRequest(dock);
    final run = _opening = (id, Object());
    notifyListeners();
    // Bukan sekadar objeknya: A, B, lalu A lagi adalah pembukaan yang baru.
    bool current() => !_disposed && identical(_opening?.$2, run.$2);
    String? message;
    try {
      await _run(context, pod, again, current, from);
    } on _Refused catch (e) {
      message = e.message;
    } finally {
      if (current()) {
        _opening = null;
        notifyListeners();
      } else {
        message = null;
      }
    }
    if (message != null && context.mounted) {
      kubeToast(context, message, duration: const Duration(seconds: 5));
    }
  }

  Future<void> _run(
    BuildContext context,
    Map<String, dynamic> shown,
    ShellDockItem? again,
    bool Function() current,
    DockRequest from,
  ) async {
    void show(ShellDockItem i) => from.show(context, i);

    void allowed() {
      if (access.check(KubeAction.shell) case Denied(:final reason)) {
        throw _Refused(reason);
      }
    }

    allowed();
    final ok = await check(shown, again: true);
    if (!current()) return;
    if (!ok) throw _Refused(_permission.reason(shown));
    var pod = await _read(shown);
    if (!current()) return;

    String container;
    if (again != null) {
      container = again.container;
    } else {
      if (nothingRunning(pod) case final why?) throw _Refused(why);
      final all = podContainers(pod);
      if (all.where((c) => !c.init || c.running).length == 1) {
        container = all.firstWhere((c) => c.running).name;
      } else {
        if (!context.mounted) return;
        final picked = await pickContainer(context, pod);
        if (picked == null || !current()) return;
        container = picked;
        pod = await _read(pod);
        if (!current()) return;
      }
    }
    _mustRun(pod, container);

    final meta = metaOf(pod);
    final ns = '${meta['namespace']}', name = '${meta['name']}';
    final uid = '${meta['uid']}';
    again ??= dock.items
        .whereType<ShellDockItem>()
        .where((i) => i.uid == uid && i.container == container)
        .firstOrNull;
    if (again != null && again.phase != ShellPhase.ended) {
      return show(again);
    }

    var confirmed = false, cancelled = false;
    final grant = await access.request(
      KubeAction.shell,
      target: execTarget(ns, name, container),
      confirm: (d) async {
        // Tampilan yang memulai sudah ditutup: tidak ada tempat bertanya.
        // Dilaporkan oleh [debug] (container tetap ada di pod).
        confirmed =
            context.mounted &&
            (await confirmAccess(
                  context,
                  d,
                  cluster: session.context.name,
                  target: 'Namespace: $ns\nPod: $name\nContainer: $container',
                )) !=
                null;
        cancelled = !confirmed;
        if (cancelled || !current()) return null;
        _mustRun(await _read(pod), container);
        return const Clicked();
      },
    );
    if (cancelled || !current()) return;
    if (grant == null) {
      allowed();
      throw const _Refused(
        'Server atau jalur cluster ini berganti selagi dialog terbuka, jadi '
        'shell tidak dibuka. Periksa tujuannya, lalu ulangi.',
      );
    }
    // Dari sini sampai sesi dimulai tidak ada jeda.
    final client = session.client;
    if (client == null) throw const _Refused(_offline);
    if (again == null) {
      show(
        ShellDockItem(
          client: client,
          access: access,
          grant: grant,
          confirmed: confirmed,
          cluster: session.context.name,
          namespace: ns,
          pod: name,
          uid: uid,
          container: container,
          kubectl: kubectl,
          onReopen: (c, i) => unawaited(_reopen(c, i)),
          debugOffer: runner == null
              ? null
              : (c) => DebugButton(
                  key: const Key('kube.shell.debug'),
                  launcher: this,
                  pod: {
                    'metadata': {'namespace': ns, 'name': name, 'uid': uid},
                  },
                  target: container,
                  label: 'Jalankan container debug',
                ),
        ),
      );
    } else if (dock.items.contains(again)) {
      again.restart(client: client, grant: grant, confirmed: confirmed);
      show(again);
    }
  }

  static const _offline =
      'Cluster ini sedang tidak tersambung. Tunggu sampai tersambung, lalu '
      'buka shell lagi.';

  /// Isi pod sekarang; [known] menentukan pod yang mana.
  Future<Map<String, dynamic>> _read(Map<String, dynamic> known) async {
    final meta = metaOf(known);
    final name = '${meta['name']}';
    final client = session.client;
    if (client == null) throw const _Refused(_offline);
    final Map<String, dynamic> now;
    try {
      now = await client.getJson(
        kPodType.path(namespace: '${meta['namespace']}', name: name),
      );
    } catch (e) {
      final f = describeKubeError(e, context: session.context);
      throw _Refused(
        f.kind == KubeFailureKind.notFound
            ? 'Pod $name sudah tidak ada, jadi shell tidak dibuka.'
            : 'Keadaan pod $name tidak bisa diperiksa, jadi shell tidak '
                  'dibuka. ${f.full}',
      );
    }
    final uid = meta['uid'];
    if (uid != null && uid != metaOf(now)['uid']) {
      throw _Refused(
        'Pod $name sudah diganti pod baru bernama sama, jadi shell tidak '
        'dibuka. Buka lagi dari tabel bila pod yang baru yang dimaksud.',
      );
    }
    return now;
  }

  void _mustRun(Map<String, dynamic> pod, String container) {
    if (podContainers(pod).any((c) => c.running && c.name == container)) return;
    throw _Refused(
      'Container $container di pod ${metaOf(pod)['name']} tidak lagi berjalan, '
      'jadi shell tidak dibuka.',
    );
  }

  // --- Container debug ------------------------------------------------------

  /// Koneksi yang menjawab 404 untuk subresource `ephemeralcontainers`.
  KubeClient? _noEphemeralFor;

  /// Container debug yang sedang disiapkan, per pod: satu pod tidak pernah
  /// membatalkan yang lain. Setelah patch nyata, container-nya sudah ada di
  /// pod, jadi jalannya tidak boleh berhenti diam-diam (lihat [debug]).
  final _debugRuns = <String, _DebugRun>{};

  bool isDebugging(Map<String, dynamic> pod) =>
      _debugRuns.containsKey(_id(pod));

  /// Sedang menunggu container debug [pod] berjalan.
  bool isWaitingForDebug(Map<String, dynamic> pod) =>
      _debugRuns[_id(pod)]?.waiting ?? false;

  static const _noEphemeral =
      'Server ini tidak melayani container debug ephemeral (subresource '
      'pods/ephemeralcontainers tidak ada). Butuh Kubernetes 1.23 atau lebih '
      'baru dengan fitur itu aktif.';

  /// Alasan container debug tidak bisa dijalankan di [pod], sejauh diketahui
  /// tanpa bertanya ke server: tingkat dan mode global untuk shell, versi
  /// server, subresource yang tidak ada, dan izin RBAC attach yang sudah
  /// diketahui ditolak. Tingkat untuk aksi pengubah dan RBAC patch
  /// `pods/ephemeralcontainers` dari [ActionRunner.deniedReason].
  String? debugDenied(Map<String, dynamic> pod) {
    if (runner == null) return 'Container debug tidak tersedia di sini.';
    if (access.check(KubeAction.shell) case Denied(:final reason)) {
      return reason;
    }
    if (debugUnsupportedReason(session.version) case final why?) return why;
    final client = session.client;
    if (client != null && identical(client, _noEphemeralFor)) {
      return _noEphemeral;
    }
    if (_attach.denied(kPodType, pod)) return _attach.reason(pod);
    return null;
  }

  /// Ditolak karena izin RBAC attach, yang bisa diperiksa lagi lewat [debug].
  bool debugCanRecheck(Map<String, dynamic> pod) =>
      debugDenied(pod) != null &&
      debugDenied(pod) == _attach.reason(pod) &&
      _attach.denied(kPodType, pod);

  /// Lihat [PodPermission.check], untuk `pods/attach`.
  Future<bool> checkDebug(Map<String, dynamic> pod) =>
      _attach.check(kPodType, pod, again: true);

  /// Jalankan container debug di [pod] dan buka shell-nya di dock.
  /// [target]: container yang dipilihkan untuk berbagi proses (biasanya yang
  /// tadi dicoba dibuka shell-nya). Bila tidak bisa, alasannya ditampilkan.
  ///
  /// Setelah patch nyata berhasil, container debug-nya sudah ada di pod dan
  /// tidak bisa dilepas. Sejak itu setiap akhir selain shell yang terbuka
  /// dilaporkan (juga bila tampilan yang memulainya sudah ditutup, atau tab
  /// ditutup selagi menunggu), lewat pemberitahuan app, bukan lewat
  /// [context] yang mungkin sudah dilepas.
  Future<void> debug(
    BuildContext context,
    Map<String, dynamic> pod, {
    String? target,
  }) async {
    final runner = this.runner;
    final id = _id(pod);
    if (runner == null || _disposed || _debugRuns.containsKey(id)) return;
    final from = DockRequest(dock);
    final run = _debugRuns[id] = _DebugRun(
      ScaffoldMessenger.maybeOf(context),
    );
    notifyListeners();
    bool current() => !_disposed && identical(_debugRuns[id], run);
    String? message;
    var mentionsKept = false;
    try {
      await _debug(context, runner, pod, target, current, from, run);
    } on _Refused catch (e) {
      message = e.message;
      mentionsKept = e.mentionsKept;
    } finally {
      if (current()) {
        _debugRuns.remove(id);
        notifyListeners();
      }
    }
    if (run.container case final c? when !run.opened) {
      final kept =
          'Container debug $c tetap ada di pod ${run.pod} sampai pod '
          'dihapus.';
      message = message != null
          ? '$message${mentionsKept ? '' : ' $kept'}'
          : run.running
          ? 'Container debug $c sudah berjalan di pod ${run.pod}, tetapi '
                'shell-nya tidak dibuka. $kept'
          : 'Container debug $c sudah ditambahkan ke pod ${run.pod}, tetapi '
                'shell-nya tidak dibuka. $kept';
    } else if (_disposed) {
      message = null; // tab ditutup sebelum ada yang berubah
    }
    if (message != null) run.say(message, const Duration(seconds: 10));
  }

  Future<void> _debug(
    BuildContext context,
    ActionRunner runner,
    Map<String, dynamic> shown,
    String? target,
    bool Function() current,
    DockRequest from,
    _DebugRun run,
  ) async {
    final early = debugDenied(shown);
    if (early != null && early != _attach.reason(shown)) throw _Refused(early);
    final ok = await checkDebug(shown);
    if (!current()) return;
    if (!ok) throw _Refused(_attach.reason(shown));
    var pod = await _read(shown);
    if (!current()) return;

    final meta = metaOf(pod);
    final ns = '${meta['namespace']}', name = '${meta['name']}';
    final uid = '${meta['uid']}';
    final targets = debugTargets(pod);
    final repo = debugImages?.call();
    final key = session.context.key;
    if (!context.mounted) return;
    final choice = await showDebugDialog(
      context,
      cluster: session.context.name,
      namespace: ns,
      pod: name,
      targets: targets,
      target: targets.contains(target)
          ? target
          : defaultContainer(pod, podContainers(pod))?.name,
      image: repo?.debugImage(key) ?? kDebugDefaultImage,
      production: access.production,
      runner: runner,
      // Hanya untuk alasan penolakan; nama container dibuat sesudahnya.
      probe: () =>
          debugSpec(pod, image: kDebugDefaultImage, name: 'debugger-0'),
    );
    if (choice == null || !current()) return;
    if (repo != null && repo.debugImage(key) != choice.image) {
      // Hanya kemudahan: bila tidak tersimpan, lain kali bawaannya yang
      // tampil lagi. Aksinya tetap jalan.
      unawaited(
        repo.saveDebugImage(key, choice.image).catchError((Object _) {}),
      );
    }
    // Daftar container dan uid yang terbaru: nama baru harus unik.
    pod = await _read(pod);
    if (!current() || !context.mounted) return;
    final container = newDebugContainerName(pod);
    final spec = debugSpec(
      pod,
      image: choice.image,
      targetContainer: choice.target,
      name: container,
    );
    final result = await runner.run(context, spec);
    if (result case ActionUncertain(:final current)) {
      // Patch-nya mungkin sudah diterapkan, dan container debug tidak bisa
      // dilepas lagi: cari di pod yang dibaca ulang.
      if (current == null || !_hasEphemeral(current, container)) {
        throw _Refused(
          'Container debug $container mungkin sudah ditambahkan ke pod '
          '$name; bila ada, ia tetap ada sampai pod dihapus.',
          mentionsKept: true,
        );
      }
    }
    if (result is ActionDone ||
        (result is ActionUncertain && result.current != null)) {
      // Dari sini container-nya sudah ada di pod: [debug] melaporkan setiap
      // akhir yang tidak membuka shell, juga bila tab ditutup sekarang.
      run
        ..container = container
        ..pod = name;
    }
    if (!current()) return;
    if (result case ActionFailed(:final failure, dryRun: true)
        when failure.kind == KubeFailureKind.notFound ||
            failure.kind == KubeFailureKind.tooOld) {
      // 404. Pod-nya masih ada → subresource-nya yang tidak ada (server lama
      // atau fiturnya dimatikan). Hasilnya sudah ditampilkan runner.
      final client = session.client;
      await _read(pod);
      if (!current()) return;
      _noEphemeralFor = client;
      notifyListeners();
      return;
    }
    // Tidak pasti tetapi container-nya ada di pod: lanjut menunggu.
    if (result is! ActionDone && result is! ActionUncertain) return;

    final client = session.client;
    if (client == null) throw const _Refused(_offline);
    run.waiting = true;
    notifyListeners();
    run.say(
      'Menunggu container debug $container berjalan (paling lama '
      '${debugWaitLimit.inMinutes >= 1 ? '${debugWaitLimit.inMinutes} menit' : '${debugWaitLimit.inSeconds} detik'})…',
      const Duration(seconds: 4),
    );
    final wait = await waitForDebugContainer(
      client,
      namespace: ns,
      pod: name,
      uid: uid,
      container: container,
      limit: debugWaitLimit,
      interval: debugPollInterval,
      cancelled: () => !current(),
    );
    if (!current()) return;
    switch (wait) {
      case DebugCancelled():
        return;
      case DebugStopped(:final reason, :final mentionsKept):
        throw _Refused(reason, mentionsKept: mentionsKept);
      case DebugRunning():
        break;
    }
    run
      ..waiting = false
      ..running = true;
    notifyListeners();
    run.hide(); // "Menunggu…" sudah tidak benar lagi

    // Izin kedua, terpisah: shell ke container debug itu.
    if (access.check(KubeAction.shell) case Denied(:final reason)) {
      throw _Refused(
        '$reason Container debug $container sudah berjalan di pod $name, '
        'tetapi shell-nya tidak dibuka.',
      );
    }
    var confirmed = false, cancelled = false;
    final grant = await access.request(
      KubeAction.shell,
      target: execTarget(ns, name, container),
      confirm: (d) async {
        confirmed =
            context.mounted &&
            (await confirmAccess(
                  context,
                  d,
                  cluster: session.context.name,
                  target:
                      'Namespace: $ns\nPod: $name\nContainer debug: $container',
                )) !=
                null;
        cancelled = !confirmed;
        if (cancelled || !current()) return null;
        return const Clicked();
      },
    );
    if (cancelled || !current()) return;
    if (grant == null) {
      throw _Refused(switch (access.check(KubeAction.shell)) {
        Denied(:final reason) => reason,
        _ =>
          'Server atau jalur cluster ini berganti selagi dialog terbuka, jadi '
              'shell debug tidak dibuka. Container debug $container tetap '
              'ada di pod.',
      });
    }
    final now = session.client;
    if (now == null) throw const _Refused(_offline);
    if (dock.disposed) return; // tab ditutup: dilaporkan oleh [debug]
    final item = ShellDockItem(
      client: now,
      access: access,
      grant: grant,
      confirmed: confirmed,
      cluster: session.context.name,
      namespace: ns,
      pod: name,
      uid: uid,
      container: container,
      debug: true,
      onReopen: (_, _) {},
    );
    run.opened = true;
    if (context.mounted) {
      from.show(context, item);
    } else {
      // Tampilan yang memulainya (mis. shell "tanpa shell" di dock) sudah
      // ditutup: shell-nya tetap masuk dock, tanpa merebut fokus.
      dock.add(item);
      run.say('Siap di dock: ${item.title}', const Duration(seconds: 4));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _permission.dispose();
    _attach.dispose();
    super.dispose();
  }
}

/// Satu container debug yang sedang disiapkan.
class _DebugRun {
  _DebugRun(this._messenger);

  /// Pemberitahuan app, ditangkap saat mulai: tetap ada walau tampilan yang
  /// memulainya dilepas.
  final ScaffoldMessengerState? _messenger;

  /// Container debug yang sudah ditambahkan ke [pod] (patch nyata berhasil);
  /// null = belum ada yang berubah.
  String? container;
  String pod = '';
  bool waiting = false;
  bool running = false;

  /// Shell-nya sudah masuk dock.
  bool opened = false;

  void say(String message, Duration duration) {
    final m = _messenger;
    if (m == null || !m.mounted) return;
    m
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: duration,
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  void hide() {
    final m = _messenger;
    if (m != null && m.mounted) m.hideCurrentSnackBar();
  }
}

/// Tombol "Debug" di panel detail pod, dan tawaran "Jalankan container
/// debug" saat image tidak punya shell. Nonaktif dengan alasan bila tidak
/// bisa: tingkat dan mode global (shell dan aksi pengubah), versi server,
/// RBAC `patch pods/ephemeralcontainers` dan `create`/`get pods/attach`.
class DebugButton extends StatefulWidget {
  const DebugButton({
    super.key,
    required this.launcher,
    required this.pod,
    this.target,
    this.label = 'Debug',
    this.deleted = false,
  });

  final ShellLauncher launcher;
  final Map<String, dynamic> pod;

  /// Lihat [ShellLauncher.debug].
  final String? target;
  final String label;
  final bool deleted;

  @override
  State<DebugButton> createState() => _DebugButtonState();
}

class _DebugButtonState extends State<DebugButton> {
  @override
  void initState() {
    super.initState();
    unawaited(widget.launcher.checkDebug(widget.pod));
  }

  void _open() => unawaited(
    widget.launcher.debug(context, widget.pod, target: widget.target),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.launcher, widget.launcher.access]),
    builder: (context, _) {
      final l = widget.launcher;
      final runner = l.runner;
      const icon = Icons.bug_report_outlined;
      const tooltip =
          'Tambahkan container debug ephemeral ke pod ini, lalu buka '
          'shell-nya. Berguna bila image-nya tidak punya shell.';
      final label = l.isWaitingForDebug(widget.pod)
          ? 'Menunggu container…'
          : l.isDebugging(widget.pod)
          ? 'Menyiapkan…'
          : widget.label;
      final why = widget.deleted
          ? 'Objek ini sudah dihapus dari cluster.'
          : l.debugDenied(widget.pod);
      if (runner == null || why != null || l.isDebugging(widget.pod)) {
        return KubeActionButton(
          icon: icon,
          label: label,
          tooltip: tooltip,
          deniedReason: why,
          canRecheck: !widget.deleted && l.debugCanRecheck(widget.pod),
          busy: why == null && l.isDebugging(widget.pod),
          onTap: _open,
        );
      }
      return KubeRunnerButton(
        runner: runner,
        // Hanya untuk alasan penolakan (tingkat aksi pengubah, RBAC patch
        // pods/ephemeralcontainers). Nama container yang sebenarnya dibuat
        // baru tiap klik; `debugger-0` tidak pernah dibuat kubectl.
        spec: debugSpec(
          widget.pod,
          image: kDebugDefaultImage,
          name: 'debugger-0',
        ),
        icon: icon,
        label: label,
        tooltip: tooltip,
        // ShellLauncher.debug sudah menjaga satu debug per pod.
        onPressed: () async => _open(),
      );
    },
  );
}

/// Tombol "Shell" di panel detail pod; nonaktif dengan alasan bila tidak bisa.
class ShellButton extends StatefulWidget {
  const ShellButton({
    super.key,
    required this.launcher,
    required this.pod,
    required this.onOpen,
    this.deleted = false,
  });

  final ShellLauncher launcher;
  final Map<String, dynamic> pod;
  final VoidCallback onOpen;
  final bool deleted;

  @override
  State<ShellButton> createState() => _ShellButtonState();
}

class _ShellButtonState extends State<ShellButton> {
  @override
  void initState() {
    super.initState();
    unawaited(widget.launcher.check(widget.pod, again: true));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.launcher, widget.launcher.access]),
    builder: (context, _) => KubeActionButton(
      key: const Key('kube.detail.shell'),
      icon: Icons.terminal_rounded,
      label: widget.launcher.isOpening(widget.pod) ? 'Membuka…' : 'Shell',
      tooltip: 'Buka shell di container (s di tabel)',
      deniedReason: widget.deleted
          ? 'Objek ini sudah dihapus dari cluster.'
          : widget.launcher.denied(widget.pod),
      canRecheck: !widget.deleted && widget.launcher.canRecheck(widget.pod),
      onTap: widget.onOpen,
    ),
  );
}
