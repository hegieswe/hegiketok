// Membuka port-forward: izin RBAC pods/portforward, dialog port, pemeriksaan
// target, satu konfirmasi di Produksi, lalu pendengarnya. Dimiliki tab cluster.
//
// Persetujuan hanya berlaku untuk yang ditampilkan. Objek ber-uid lain, server
// lain, atau tingkat yang naik ke Produksi selagi dialog terbuka tidak pernah
// berujung pada port-forward yang terbuka tanpa ditanyakan lagi.
import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../kube/cluster_session.dart';
import '../../kube/kube_access.dart';
import '../../kube/kube_client.dart';
import '../../kube/kube_errors.dart';
import '../../kube/port_forwarder.dart';
import '../../kube/protection.dart';
import 'access_dialog.dart';
import 'cluster_dock.dart';
import 'forward_dialog.dart';
import 'forward_view.dart';
import 'kube_action_button.dart';
import 'pod_permission.dart';
import 'resource_summary.dart' show kubeToast;
import 'server_text.dart' show plainServerText;

/// Pendengar diberi tahu saat jawaban izin tiba atau [isOpening] berubah;
/// bukan saat koneksi sebuah port-forward berubah.
class ForwardLauncher extends ChangeNotifier {
  ForwardLauncher({
    required this.session,
    required this.access,
    required this.dock,
    required this.manager,
    required this.openUrl,
  }) {
    _permission.addListener(notifyListeners);
    manager.addListener(_keepListed);
  }

  final ClusterSession session;
  final KubeAccess access;
  final DockController dock;
  final KubeForwardManager manager;

  /// Buka alamat di peramban.
  final Future<void> Function(String url) openUrl;

  late final _permission = PodPermission(
    session,
    subresource: 'portforward',
    // Server lama memetakan WebSocket GET ke `get`, yang baru ke `create`.
    verbs: const ['create', 'get'],
  );

  bool _disposed = false;

  /// Objek yang sedang dibuka, sampai dialognya tertutup, dan tanda
  /// pembukaannya.
  (String, Object)? _opening;

  /// Selesai saat tab cluster-nya ditutup.
  final _gone = Completer<void>();

  /// Pendengar yang sedang dibuka [_launch] dan belum diputuskan nasibnya.
  int _unsettled = 0;

  static String _id(KubeResourceType type, Map<String, dynamic> o) {
    final m = metaOf(o);
    return '${type.group}/${type.kind}/${m['namespace']}/${m['name']}/'
        '${m['uid']}';
  }

  bool isOpening(KubeResourceType type, Map<String, dynamic> object) =>
      _opening?.$1 == _id(type, object);

  /// Alasan port-forward ke [object] tidak bisa dibuka, sejauh yang diketahui.
  String? denied(KubeResourceType type, Map<String, dynamic> object) {
    if (access.check(KubeAction.portForward) case Denied(:final reason)) {
      return reason;
    }
    return _permission.denied(type, object) ? _permission.reason(object) : null;
  }

  /// Ditolak karena izin RBAC, yang bisa diperiksa lagi dengan [open].
  bool canRecheck(KubeResourceType type, Map<String, dynamic> object) =>
      access.check(KubeAction.portForward) is! Denied &&
      _permission.denied(type, object);

  /// Lihat [PodPermission.check]. Untuk Service dan workload: izin atas pod
  /// di namespace-nya.
  Future<bool> check(
    KubeResourceType type,
    Map<String, dynamic> object, {
    bool again = false,
  }) => _permission.check(type, object, again: again);

  /// Pilih port [object] lalu buka. Bila tidak boleh, alasannya ditampilkan.
  Future<void> open(
    BuildContext context,
    KubeResourceType type,
    Map<String, dynamic> object,
  ) => _guarded(context, type, object, null);

  /// Buka lagi [stopped], yang sudah berhenti sendiri, dengan persetujuan
  /// baru. Objeknya dibaca ulang: yang sudah diganti dikatakan di dialognya.
  Future<void> reopen(BuildContext context, KubeForward stopped) =>
      _guarded(context, stopped.target.type, {
        'metadata': {
          'namespace': stopped.target.namespace,
          'name': stopped.target.name,
          'uid': stopped.target.uid,
        },
      }, stopped);

  Future<void> _guarded(
    BuildContext context,
    KubeResourceType type,
    Map<String, dynamic> object,
    KubeForward? again,
  ) async {
    final id = _id(type, object);
    if (_disposed || _opening?.$1 == id || !ForwardTarget.supports(type)) return;
    final run = _opening = (id, Object());
    notifyListeners();
    // Bukan sekadar objeknya: A, B, lalu A lagi adalah pembukaan yang baru.
    bool current() => !_disposed && identical(_opening?.$2, run.$2);
    String? message;
    try {
      message = await _run(context, type, object, again, current);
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

  /// Yang perlu dikatakan sesudahnya; null = tidak ada.
  Future<String?> _run(
    BuildContext context,
    KubeResourceType type,
    Map<String, dynamic> object,
    KubeForward? again,
    bool Function() current,
  ) async {
    if (access.check(KubeAction.portForward) case Denied(:final reason)) {
      return reason;
    }
    final allowed = await check(type, object, again: true);
    if (!current()) return null;
    if (!allowed) return _permission.reason(object);

    final route = session.routeIdentity;
    String? notice;
    if (again != null) {
      final what = '${type.kind} ${again.target.name}';
      final client = session.client;
      if (client == null) {
        return 'Cluster ini sedang tidak tersambung. Tunggu sampai '
            'tersambung, lalu ulangi.';
      }
      try {
        object = await client.getJson(
          type.path(namespace: again.target.namespace, name: again.target.name),
        );
      } catch (e) {
        final f = describeKubeError(e, context: session.context);
        return f.kind == KubeFailureKind.notFound
            ? '$what sudah tidak ada, jadi tidak bisa dibuka lagi.'
            : '$what tidak bisa diperiksa. ${plainServerText(f.full, 300)}';
      }
      if (!current()) return null;
      if (metaOf(object)['uid'] != again.target.uid) {
        notice =
            '$what sudah dibuat ulang dengan nama yang sama sejak '
            'port-forward sebelumnya. Yang dibuka sekarang adalah yang baru.';
      }
    }
    if (!context.mounted) return null;

    final opened = await showForwardDialog(
      context,
      cluster: session.context.name,
      type: type,
      object: object,
      notice: notice,
      port: again?.target.port.number,
      localPort: again?.localPort,
      closed: _gone.future,
      open: (c, port, local, alive) => _launch(
        c,
        type: type,
        object: object,
        route: route,
        port: port,
        localPort: local,
        alive: () => alive() && current(),
        again: again,
      ),
    );
    if (opened == null || !current()) return null;
    if (_item case final item? when context.mounted) {
      claimDockFocus(context, item);
    }
    return opened.target.warning;
  }

  static const _moved = ForwardProblem(
    'Tab ini sudah pindah ke server atau jalur lain. Tutup dialog ini, lalu '
    'pilih lagi tujuannya dari tabel.',
  );

  /// Periksa, tanyakan bila perlu, lalu buka. null = dibatalkan; tidak ada
  /// yang tertinggal terbuka. Melempar [ForwardProblem].
  ///
  /// Yang dikembalikan sudah tampil di dock, menggantikan [again]: nasibnya
  /// tidak bergantung pada dialog yang memintanya.
  Future<KubeForward?> _launch(
    BuildContext context, {
    required KubeResourceType type,
    required Map<String, dynamic> object,
    required Object route,
    required DeclaredPort port,
    required int? localPort,
    required bool Function() alive,
    KubeForward? again,
  }) async {
    void allowed() {
      if (access.check(KubeAction.portForward) case Denied(:final reason)) {
        throw ForwardProblem(reason);
      }
      if (session.routeIdentity != route) throw _moved;
    }

    Future<ForwardTarget> resolve() async {
      try {
        return await manager.resolve(type, object, ForwardPort(port.number));
      } on ForwardRefused catch (e) {
        throw ForwardProblem(e.reason, ForwardField.port);
      }
    }

    allowed();
    var target = await resolve();
    if (!alive()) return null;
    if (localPort != null) {
      final problem = await manager.localPortProblem(localPort);
      if (!alive()) return null;
      if (problem != null) throw ForwardProblem(problem, ForwardField.local);
    }
    allowed();

    var asked = false, cancelled = false;
    try {
      final grant = await access.request(
        KubeAction.portForward,
        target: target.grantTarget,
        confirm: (d) async {
          asked =
              context.mounted &&
              (await confirmAccess(
                context,
                d,
                cluster: session.context.name,
                target:
                    'Namespace: ${target.namespace}\n'
                    '${type.kind}: ${target.name}\n'
                    'Port: ${port.number}'
                    '${port.name == null ? '' : ' (${plainServerText(port.name)})'}',
                note: [
                  'Selama terbuka, program apa pun di Mac ini bisa '
                      'menjangkaunya lewat localhost'
                      '${localPort == null ? '' : ':$localPort'}.',
                  ?target.warning,
                ].join('\n\n'),
              )) !=
                  null;
          cancelled = !asked;
          if (cancelled || !alive()) return null;
          // Ditolak di sini bila objeknya sudah diganti yang baru.
          target = await resolve();
          return const Clicked();
        },
      );
      if (cancelled || !alive()) return null;
      if (grant == null) {
        allowed();
        throw _moved;
      }
      _unsettled++;
      try {
        final f = await manager.open(target, localPort: localPort, grant: grant);
        if (!alive()) {
          unawaited(manager.stop(f));
          return null;
        }
        if (!asked && access.check(KubeAction.portForward) is! Allowed) {
          unawaited(manager.stop(f));
          throw const ForwardProblem(
            'Pengaturan cluster ini berubah selagi port-forward dibuka, jadi '
            'dibatalkan. Tekan Buka lagi untuk memutuskannya sekali lagi.',
          );
        }
        if (again != null) unawaited(manager.stop(again)); // digantikan
        final item = _item ?? _newItem();
        item.select(f);
        dock.open(item);
        return f;
      } finally {
        _unsettled--;
        _keepListed();
      }
    } on LocalPortRefused catch (e) {
      throw ForwardProblem(e.reason, ForwardField.local);
    } on ForwardRefused catch (e) {
      throw ForwardProblem(e.reason);
    } on AccessDenied catch (e) {
      throw ForwardProblem(e.reason);
    }
  }

  ForwardDockItem? get _item =>
      dock.items.whereType<ForwardDockItem>().firstOrNull;

  ForwardDockItem _newItem() => ForwardDockItem(
    manager: manager,
    access: access,
    cluster: () => session.context.name,
    openUrl: openUrl,
    onReopen: (c, f) => unawaited(reopen(c, f)),
  );

  /// Port-forward yang terbuka selalu ada di dock, siapa pun yang membukanya:
  /// di situlah ia terlihat, bisa dihentikan, dan ditanyakan saat ditutup.
  void _keepListed() {
    if (_disposed || _unsettled > 0 || _item != null) return;
    if (manager.forwards.any((f) => f.state != ForwardState.stopped)) {
      dock.add(_newItem());
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _gone.complete();
    manager.removeListener(_keepListed);
    _permission.dispose();
    super.dispose();
  }
}

/// Tombol "Port-forward" di panel detail; nonaktif dengan alasan bila tidak
/// boleh.
class ForwardButton extends StatefulWidget {
  const ForwardButton({
    super.key,
    required this.launcher,
    required this.type,
    required this.object,
    required this.onOpen,
    this.deleted = false,
  });

  final ForwardLauncher launcher;
  final KubeResourceType type;
  final Map<String, dynamic> object;
  final VoidCallback onOpen;
  final bool deleted;

  @override
  State<ForwardButton> createState() => _ForwardButtonState();
}

class _ForwardButtonState extends State<ForwardButton> {
  @override
  void initState() {
    super.initState();
    unawaited(widget.launcher.check(widget.type, widget.object, again: true));
  }

  @override
  Widget build(BuildContext context) {
    final launcher = widget.launcher;
    return ListenableBuilder(
      listenable: Listenable.merge([launcher, launcher.access]),
      builder: (context, _) => KubeActionButton(
        key: const Key('kube.detail.forward'),
        icon: kForwardIcon,
        label: launcher.isOpening(widget.type, widget.object)
            ? 'Membuka…'
            : 'Port-forward',
        tooltip: 'Jangkau port-nya dari Mac ini lewat localhost (f di tabel)',
        deniedReason: widget.deleted
            ? 'Objek ini sudah dihapus dari cluster.'
            : launcher.denied(widget.type, widget.object),
        canRecheck:
            !widget.deleted && launcher.canRecheck(widget.type, widget.object),
        onTap: widget.onOpen,
      ),
    );
  }
}
