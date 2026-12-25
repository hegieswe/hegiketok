import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/action_log.dart';
import '../../kube/action_runner.dart';
import '../../kube/cluster_session.dart';
import '../../kube/kube_access.dart';
import '../../kube/kube_providers.dart';
import '../../kube/kubeconfig.dart' show kubeServerIdentity;
import '../../kube/kubectl_fallback.dart';
import '../../kube/port_forwarder.dart';
import '../../session/link_state.dart';
import '../../session/workspace_tab.dart';
import '../../util/open_external.dart';
import 'action_dialog.dart';
import 'certificate_pin_dialog.dart';
import 'cluster_dock.dart';
import 'cluster_settings_dialog.dart';
import 'cluster_view.dart';
import 'exec_launcher.dart';
import 'forward_launcher.dart';
import 'forward_view.dart' show ActiveForwards;
import 'kubectl_terminal.dart';
import 'log_launcher.dart';

/// Tab workspace untuk satu konteks Kubernetes. Menyambung saat dibuat (yaitu
/// saat pengguna membuka cluster), memutus semuanya saat ditutup.
class ClusterTab implements WorkspaceTab {
  ClusterTab(this.session) {
    session.addListener(access.refresh);
    unawaited(session.connect());
  }

  final ClusterSession session;

  /// Satu-satunya gerbang untuk shell, port-forward, dan terminal kubectl tab
  /// ini. Tertutup untuk SEMUA aksi sampai tab pertama kali digambar, karena
  /// baru saat itu pengaturan bisa dibaca.
  late final KubeAccess access = KubeAccess(
    level: () => _container
        ?.read(clusterSettingsProvider.notifier)
        .forContext(session.context)
        .protection,
    globalReadOnly: () => _container?.read(globalReadOnlyProvider) ?? true,
    routeIdentity: () => session.routeIdentity,
  );

  /// Log, shell, port-forward, dan terminal tab ini; hidup selama tab.
  final dock = DockController();

  /// Satu-satunya jalur aksi pengubah tab ini, satu aksi pada satu waktu.
  late final actions = ActionRunner(
    session,
    access,
    () async {
      final container = _container;
      if (container == null) {
        throw const ActionLogUnavailable(
          'Catatan aksi belum bisa dibuka, jadi aksinya tidak dijalankan. '
          'Coba lagi sebentar.',
        );
      }
      return container.read(actionLogProvider.future);
    },
    ui: const DialogActionUi(),
  );

  /// Menutup tab ini perlu ditanyakan dulu: ada aksi pengubah yang sedang
  /// berjalan, atau isi dock yang akan terputus.
  bool get closeNeedsConfirm =>
      actions.busy || dock.items.any((i) => i.needsCloseConfirm);

  /// Aksi pengubah yang berjalan di luar dock, sebagai `(judul,
  /// peringatan)` untuk konfirmasi menutup, menyambung ulang, atau keluar.
  /// Drain tidak ikut: item dock-nya sudah menyebutnya.
  List<(String, String)> get runningActions => [
    if (actions.runningTitle case final title? when !actions.scopedBusy)
      (title, ActionRunner.closeWarning),
  ];

  late final logs = LogLauncher(
    session: session,
    access: access,
    dock: dock,
    settings: () => _container?.read(clusterSettingsRepositoryProvider),
  );

  /// Pengganti WebSocket untuk shell dan port-forward di server lama.
  late final kubectlFallback = KubectlFallback(
    session,
    createContext: (s, {namespace, required grant}) =>
        _host().createContext(s, namespace: namespace, grant: grant),
    startPty:
        (
          exe, {
          arguments = const [],
          workingDirectory,
          environment,
          rows = 25,
          columns = 80,
          ackRead = false,
        }) => _host().startPty(
          exe,
          arguments: arguments,
          workingDirectory: workingDirectory,
          environment: environment,
          rows: rows,
          columns: columns,
          ackRead: ackRead,
        ),
    startProcess:
        (exe, args, {environment, includeParentEnvironment = true}) =>
            _host().startProcess(
              exe,
              args,
              environment: environment,
              includeParentEnvironment: includeParentEnvironment,
            ),
  );
  KubectlHost _host() => _container!.read(kubectlHostProvider);

  late final shells = ShellLauncher(
    session: session,
    access: access,
    dock: dock,
    kubectl: kubectlFallback,
    runner: actions,
    debugImages: () => _container?.read(clusterSettingsRepositoryProvider),
  );

  /// Tetap jalan selama tab ini tersembunyi, dan selama cluster menyambung
  /// ulang ke server yang sama.
  late final forwards = KubeForwardManager(
    session: session,
    access: access,
    kubectl: kubectlFallback,
  );

  late final forwarding = ForwardLauncher(
    session: session,
    access: access,
    dock: dock,
    manager: forwards,
    openUrl: (url) async => _container?.read(externalOpenerProvider)(url),
  );

  late final kubectl = KubectlLauncher(
    session: session,
    access: access,
    dock: dock,
    host: _host,
  );

  /// Port-forward yang belum berhenti, untuk bilah tab.
  late final activeForwards = ActiveForwards(forwards);

  ProviderContainer? _container;
  final _subscriptions = <ProviderSubscription<Object?>>[];
  bool _firstSeen = false;

  /// Didengarkan lewat container, bukan `ref` widget: perubahan harus
  /// mengunci shell yang terbuka walau tab ini sedang tidak tampil.
  void _bind(ProviderContainer container) {
    if (identical(container, _container)) return;
    _unbind();
    _container = container;
    if (!_firstSeen) {
      _firstSeen = true;
      // Server dicatat sebelum ada aksi pengubah, supaya konteks yang nanti
      // menunjuk server lain dikenali. Gagal menyimpan tidak menghalangi
      // membuka cluster: tingkatnya tetap yang berlaku sekarang.
      unawaited(
        container
            .read(clusterSettingsRepositoryProvider)
            .recordFirstSeen(session.context)
            .catchError((Object _) {}),
      );
    }
    _subscriptions.addAll([
      container.listen(clusterSettingsProvider, (_, _) => access.refresh()),
      container.listen(globalReadOnlyProvider, (_, _) => access.refresh()),
    ]);
    // Dipanggil di tengah build: pendengar di luar tab ini baru boleh diberi
    // tahu sesudahnya. Microtask, bukan post-frame callback, karena yang
    // terakhir tidak jalan selama jendela tersembunyi. Keputusannya sendiri
    // sudah memakai pengaturan ini sejak sekarang.
    scheduleMicrotask(access.refresh);
  }

  void _unbind() {
    for (final s in _subscriptions) {
      s.close();
    }
    _subscriptions.clear();
    _container = null;
  }

  @override
  String get title => session.context.name;

  @override
  IconData get icon => Icons.hub_outlined;

  // Keadaan nyata sesi, juga SETELAH tersambung: terowongan putus, server tak
  // terjangkau, atau kredensial ditolak.
  late final DerivedLink _link = DerivedLink(() => session.link, [session]);

  @override
  ValueListenable<LinkState> get link => _link;

  @override
  Widget build(BuildContext context) => Consumer(
    builder: (context, ref, _) {
      _bind(ProviderScope.containerOf(context, listen: false));
      // Ditonton agar pita/bingkai ikut berubah setelah pengaturan disimpan.
      ref.watch(clusterSettingsProvider);
      final settings = ref.read(clusterSettingsProvider.notifier);
      final globalReadOnly = ref.watch(globalReadOnlyProvider);
      // Sambung ulang bisa mengganti konteks sesi (mis. server baru yang
      // disetujui): tingkat perlindungannya ikut konteks yang dipakai.
      return ListenableBuilder(
        listenable: session,
        builder: (context, _) => ClusterView(
          session: session,
          settings: settings.forContext(session.context),
          globalReadOnly: globalReadOnly,
          dock: dock,
          logs: logs,
          shells: shells,
          forwards: forwarding,
          kubectl: kubectl,
          runner: actions,
          onOpenSettings: () =>
              showClusterSettingsDialog(context, session.context),
          onTrustCertificate: (cert) {
            // Konteks saat dialog dibuka: sematan berlaku untuk server itu.
            final ctx = session.context;
            unawaited(
              trustCertificateFlow(
                context,
                cluster: ctx.name,
                server: kubeServerLabel(ctx.cluster.server),
                certificate: cert,
                currentServer: kubeServerIdentity(ctx.cluster.server),
                pin: (fp) => settings.pinCertificate(ctx, fp),
                reconnect: () {
                  if (identical(session.context, ctx)) {
                    unawaited(session.reconnect());
                  }
                },
              ),
            );
          },
        ),
      );
    },
  );

  @override
  void dispose() {
    // Lebih dulu dari dock, gerbang akses, dan sesi.
    activeForwards.dispose();
    // Sebelum pengelolanya: di tab yang belum pernah ditampilkan, peluncur ini
    // baru dibuat di sini dan mendengarkan pengelola itu.
    forwarding.dispose();
    forwards.dispose();
    logs.dispose();
    shells.dispose();
    kubectl.dispose();
    // Aksi yang masih berjalan selesai sendiri: sesinya ditutup di bawah,
    // jadi permintaannya gagal atau dilaporkan tidak pasti.
    actions.dispose();
    dock.dispose(); // isinya memakai sesi
    _link.dispose(); // lepas pendengar sebelum sesi (dan progresnya) dibuang
    session.removeListener(access.refresh);
    access.dispose();
    _unbind();
    // Proses, berkas konteks, dan terowongan kubectl berhenti lebih dulu; yang
    // macet tidak menahan sesi selamanya.
    final fallback = kubectlFallback.close();
    if (KubectlTerminalItem.anyLive(session) ||
        KubectlFallback.anyLive(session)) {
      unawaited(
        Future.wait([
          KubectlTerminalItem.closeAll(session: session),
          fallback,
        ]).whenComplete(session.dispose),
      );
    } else {
      session.dispose();
    }
  }
}
