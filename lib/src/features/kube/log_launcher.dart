// Membuka log ke dock: izin RBAC `get pods/log`, gerbang akses tab, dan
// pengaturan yang diingat. Dimiliki tab cluster.
import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../kube/cluster_session.dart';
import '../../kube/cluster_settings.dart';
import '../../kube/kube_access.dart';
import '../../kube/kube_client.dart';
import '../../kube/log_session.dart';
import '../../kube/protection.dart';
import 'cluster_dock.dart';
import 'kube_action_button.dart';
import 'log_dock_item.dart';
import 'pod_permission.dart';
import 'resource_summary.dart' show kubeToast;

/// Pendengar diberi tahu saat jawaban izin tiba.
class LogLauncher extends ChangeNotifier {
  LogLauncher({
    required this.session,
    required this.access,
    required this.dock,
    required this._settings,
  }) {
    _permission.addListener(notifyListeners);
  }

  final ClusterSession session;
  final KubeAccess access;
  final DockController dock;
  final ClusterSettingsRepository? Function() _settings;

  bool _disposed = false;

  late final _permission = PodPermission(
    session,
    subresource: 'log',
    verbs: const ['get'],
  );

  /// Alasan log [object] tidak bisa dibuka, sejauh yang diketahui; null =
  /// boleh. Panggil [check] dulu agar izinnya diperiksa.
  String? denied(KubeResourceType type, Map<String, dynamic> object) {
    if (access.check(KubeAction.viewLogs) case Denied(:final reason)) {
      return reason;
    }
    return _permission.denied(type, object) ? _permission.reason(object) : null;
  }

  /// Ditolak karena izin RBAC, yang bisa diperiksa lagi dengan [open].
  bool canRecheck(KubeResourceType type, Map<String, dynamic> object) =>
      access.check(KubeAction.viewLogs) is! Denied &&
      _permission.denied(type, object);

  /// Boleh membaca log [object]? Lihat [PodPermission.check].
  Future<bool> check(
    KubeResourceType type,
    Map<String, dynamic> object, {
    bool again = false,
  }) => _permission.check(type, object, again: again);

  bool _show(String identity, void Function(DockItem) focus) {
    for (final i in dock.items) {
      if (i is LogDockItem && i.identity == identity) {
        dock.open(i);
        focus(i);
        return true;
      }
    }
    return false;
  }

  /// Buka log [object], atau tampilkan yang sudah terbuka. Bila tidak boleh,
  /// alasannya ditampilkan.
  Future<void> open(
    BuildContext context,
    KubeResourceType type,
    Map<String, dynamic> object,
  ) async {
    if (!LogSession.supports(type)) return;
    final identity = LogDockItem.identityOf(type, object);
    void focus(DockItem i) => claimDockFocus(context, i);
    if (_show(identity, focus)) return;
    final allowed = await check(type, object, again: true);
    if (_disposed) return;
    final meta = metaOf(object);
    final grant = allowed
        ? await access.request(
            KubeAction.viewLogs,
            target: '${meta['namespace']}/${meta['name']}',
            // Log tidak pernah butuh konfirmasi (spec 7.2).
            confirm: (_) async => false,
          )
        : null;
    if (_disposed) return;
    if (grant == null) {
      final reason = denied(type, object) ?? _permission.reason(object);
      if (context.mounted) kubeToast(context, reason);
      return;
    }
    if (_show(identity, focus)) return; // ditekan dua kali
    grant.consume(KubeAction.viewLogs);
    final context0 = session.context.key;
    final workload = logWorkloadKey(type, object);
    dock.open(
      LogDockItem(
        session,
        type: type,
        object: object,
        settings:
            _settings()?.logSettings(context0, workload) ?? const LogSettings(),
        onSettings: (s) => unawaited(_save(context0, workload, s)),
        suspended: dock.suspended,
      ),
    );
  }

  Future<void> _save(String context, String workload, LogSettings s) async {
    try {
      await _settings()?.saveLogSettings(context, workload, s);
    } catch (_) {
      // Hanya pilihan tampilan: tetap berlaku di tab ini.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _permission.dispose();
    super.dispose();
  }
}

/// Tombol "Log" di panel detail; nonaktif dengan alasan bila tidak boleh.
class LogButton extends StatefulWidget {
  const LogButton({
    super.key,
    required this.launcher,
    required this.type,
    required this.object,
    this.deleted = false,
  });

  final LogLauncher launcher;
  final KubeResourceType type;
  final Map<String, dynamic> object;
  final bool deleted;

  @override
  State<LogButton> createState() => _LogButtonState();
}

class _LogButtonState extends State<LogButton> {
  @override
  void initState() {
    super.initState();
    unawaited(
      widget.launcher.check(widget.type, widget.object, again: true),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.launcher, widget.launcher.access]),
    builder: (context, _) => KubeActionButton(
      key: const Key('kube.detail.log'),
      icon: Icons.subject_rounded,
      label: 'Log',
      tooltip: 'Buka log di bawah (l di tabel)',
      deniedReason: widget.deleted
          ? 'Objek ini sudah dihapus dari cluster.'
          : widget.launcher.denied(widget.type, widget.object),
      canRecheck:
          !widget.deleted &&
          widget.launcher.canRecheck(widget.type, widget.object),
      onTap: () => unawaited(
        widget.launcher.open(context, widget.type, widget.object),
      ),
    ),
  );
}
