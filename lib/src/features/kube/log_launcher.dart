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
import '../../theme/app_theme.dart';
import 'cluster_dock.dart';
import 'log_dock_item.dart';
import 'resource_summary.dart' show kubeToast;

const _pods = KubeResourceType(
  group: '',
  version: 'v1',
  kind: 'Pod',
  plural: 'pods',
  namespaced: true,
);

/// Pendengar diberi tahu saat jawaban izin tiba.
class LogLauncher extends ChangeNotifier {
  LogLauncher({
    required this.session,
    required this.access,
    required this.dock,
    required this._settings,
  });

  final ClusterSession session;
  final KubeAccess access;
  final DockController dock;
  final ClusterSettingsRepository? Function() _settings;

  bool _disposed = false;

  /// Jawaban izin untuk koneksi [_client], per namespace atau pod.
  final _allowed = <String, Future<bool>>{};
  final _denied = <String>{};
  KubeClient? _client;

  static (String ns, String name) _where(Map<String, dynamic> o) {
    final m = o['metadata'];
    return m is Map
        ? ('${m['namespace'] ?? ''}', '${m['name'] ?? ''}')
        : ('', '');
  }

  static String _key(KubeResourceType type, Map<String, dynamic> o) {
    final (ns, name) = _where(o);
    return type.kind == 'Pod' ? '$ns/$name' : ns;
  }

  static String _noPermission(String ns) =>
      'Butuh izin get pods/log di namespace $ns.';

  /// Alasan log [object] tidak bisa dibuka, sejauh yang diketahui; null =
  /// boleh. Panggil [check] dulu agar izinnya diperiksa.
  String? denied(KubeResourceType type, Map<String, dynamic> object) {
    if (access.check(KubeAction.viewLogs) case Denied(:final reason)) {
      return reason;
    }
    return identical(_client, session.client) &&
            _denied.contains(_key(type, object))
        ? _noPermission(_where(object).$1)
        : null;
  }

  /// Boleh membaca log [object]? Ditanyakan sekali per koneksi. Tanpa jawaban
  /// → dianggap boleh; galat sebenarnya tampil di log-nya.
  Future<bool> check(KubeResourceType type, Map<String, dynamic> object) {
    final client = session.client;
    if (client == null) return Future.value(true);
    if (!identical(client, _client)) {
      _client = client;
      _allowed.clear();
      _denied.clear();
    }
    final (ns, name) = _where(object);
    final key = _key(type, object);
    return _allowed[key] ??= () async {
      try {
        Future<bool> can(String? name) => client.can(
          'get',
          _pods,
          subresource: 'log',
          namespace: ns,
          name: name,
        );
        // RBAC juga bisa memberi izin hanya untuk pod bernama tertentu.
        if (await can(null)) return true;
        if (type.kind == 'Pod' && await can(name)) return true;
      } catch (_) {
        if (identical(client, _client)) _allowed.remove(key);
        return true;
      }
      if (!_disposed && identical(client, _client)) {
        _denied.add(key);
        notifyListeners();
      }
      return false;
    }();
  }

  bool _show(String identity) {
    for (final i in dock.items) {
      if (i is LogDockItem && i.identity == identity) {
        dock.open(i);
        i.focusNode.requestFocus();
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
    if (_show(identity)) return;
    final allowed = await check(type, object);
    if (_disposed) return;
    final (ns, name) = _where(object);
    final grant = allowed
        ? await access.request(
            KubeAction.viewLogs,
            target: '$ns/$name',
            // Log tidak pernah butuh konfirmasi (spec 7.2).
            confirm: (_) async => false,
          )
        : null;
    if (_disposed) return;
    if (grant == null) {
      final reason = denied(type, object) ?? _noPermission(ns);
      if (context.mounted) kubeToast(context, reason);
      return;
    }
    if (_show(identity)) return; // ditekan dua kali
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
    unawaited(widget.launcher.check(widget.type, widget.object));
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
      onTap: () => unawaited(
        widget.launcher.open(context, widget.type, widget.object),
      ),
    ),
  );
}

/// Tombol aksi di panel detail. Yang tidak boleh tetap terlihat, nonaktif,
/// dengan [deniedReason] sebagai penjelasan.
class KubeActionButton extends StatelessWidget {
  const KubeActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.deniedReason,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;
  final String? deniedReason;

  @override
  Widget build(BuildContext context) {
    final denied = deniedReason != null;
    final color = denied ? AppTheme.textFaint : AppTheme.textPrimary;
    return Tooltip(
      message: deniedReason ?? tooltip,
      child: Semantics(
        button: true,
        enabled: !denied,
        child: Material(
          color: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppTheme.rSm),
            side: BorderSide(color: AppTheme.border),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(AppTheme.rSm),
            mouseCursor: denied
                ? SystemMouseCursors.forbidden
                : SystemMouseCursors.click,
            onTap: denied ? null : onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    denied ? Icons.lock_outline_rounded : icon,
                    size: 14,
                    color: denied ? color : AppTheme.textMuted,
                  ),
                  const SizedBox(width: 6),
                  Text(label, style: TextStyle(color: color, fontSize: 12)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
