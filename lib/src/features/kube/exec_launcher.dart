// Membuka shell container ke dock: izin RBAC pods/exec, keadaan pod yang
// sekarang, pemilih container, konfirmasi, lalu sesi. Dimiliki tab cluster.
//
// Persetujuan hanya berlaku untuk yang ditampilkan. Pod-nya dibaca ulang
// sebelum memilih dan sesudah tiap dialog: nama yang sama dengan uid lain
// adalah pod lain. Pemeriksaan terakhir ada di `ExecSession`, setelah shell
// dibuka dan sebelum bisa dipakai.
import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../kube/cluster_session.dart';
import '../../kube/kube_access.dart';
import '../../kube/kube_channel.dart' show execTarget;
import '../../kube/kube_errors.dart';
import '../../kube/kubectl_fallback.dart';
import '../../kube/protection.dart';
import 'access_dialog.dart';
import 'cluster_dock.dart';
import 'container_picker.dart';
import 'exec_view.dart';
import 'kube_action_button.dart';
import 'pod_permission.dart';
import 'resource_summary.dart' show kubeToast;

/// Tidak jadi dibuka; [message] untuk pengguna.
class _Refused implements Exception {
  const _Refused(this.message);
  final String message;
}

/// Pendengar diberi tahu saat jawaban izin tiba atau [isOpening] berubah.
class ShellLauncher extends ChangeNotifier {
  ShellLauncher({
    required this.session,
    required this.access,
    required this.dock,
    this.kubectl,
  }) {
    _permission.addListener(notifyListeners);
  }

  final ClusterSession session;
  final KubeAccess access;
  final DockController dock;

  /// Lihat [ShellDockItem.kubectl].
  final KubectlFallback? kubectl;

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

  @override
  void dispose() {
    _disposed = true;
    _permission.dispose();
    super.dispose();
  }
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
