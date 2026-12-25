import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/host_credentials.dart';
import '../../data/host_providers.dart';
import '../../kube/cluster_session.dart';
import '../../kube/cluster_settings.dart';
import '../../kube/kube_errors.dart';
import '../../kube/kube_providers.dart';
import '../../kube/kubeconfig.dart';
import '../../kube/protection.dart';
import '../../models/ssh_credentials.dart';
import '../../models/ssh_host.dart';
import '../../session/link_state.dart';
import '../../session/terminal_session.dart';
import '../../session/workspace_tab.dart';
import '../../ssh/ssh_connector.dart';
import '../../theme/app_theme.dart';
import '../../theme/brand.dart';
import '../command_palette/command_palette.dart';
import '../cron/cron_tab.dart';
import '../docker/docker_tab.dart';
import '../hosts/host_editor.dart';
import '../hosts/host_sidebar.dart';
import '../hosts/hosts_home.dart';
import '../hosts/ssh_config_import.dart';
import '../kube/cluster_dock.dart' show confirmEndDockItems;
import '../kube/forward_view.dart' show ForwardDockItem;
import '../kube/cluster_settings_dialog.dart' show fileNameOf;
import '../kube/cluster_tab.dart';
import '../kube/drain_view.dart' show DrainDockItem;
import '../kube/global_read_only.dart';
import '../kube/kube_exit.dart';
import '../kube/kubectl_terminal.dart';
import '../kube/resource_summary.dart' show kubeToast;
import '../kube/stale_cluster_dialog.dart';
import '../server_info/server_info_tab.dart';
import '../snippets/snippets_dialog.dart';
import '../services/service_tab.dart';
import '../settings/host_backups_dialog.dart';
import '../settings/settings_panel.dart';
import '../settings/settings_providers.dart';
import '../sftp/sftp_tab.dart';
import '../ssh/connection_form.dart';
import '../ssh/ssh_terminal_session.dart';
import '../ssh/tmux_control_tab.dart';
import '../terminal/local_terminal_session.dart';
import '../terminal/terminal_tab.dart';
import '../updates/update_ui.dart';
import '../users/user_tab.dart';
import 'split_tab.dart';
import 'workspace_shortcuts.dart';

/// Layar utama: sidebar host tersimpan + workspace ber-tab yang menampung
/// terminal lokal, koneksi SSH, dan panel-panel server sekaligus.
/// Tab yang sudah terbuka saat layar dibuat (lihat
/// [WorkspaceScreen.initialTabs]).
class InitialWorkspaceTab {
  const InitialWorkspaceTab(this.tab, {this.hostId});

  final WorkspaceTab tab;

  /// Id host tersimpan yang diwakili tab ini (null = tidak terikat host).
  final String? hostId;
}

class WorkspaceScreen extends ConsumerStatefulWidget {
  const WorkspaceScreen({
    super.key,
    this.initialTabs = const [],
    this.createLocalSession,
    this.closeForExit = closeKubeForExit,
  });

  /// Tab awal. App selalu mulai tanpa tab; ini dipakai pratinjau & pengujian
  /// tampilan agar bisa me-render workspace dalam keadaan tertentu.
  final List<InitialWorkspaceTab> initialTabs;

  /// Pembuat sesi terminal lokal. Bawaan: shell sungguhan (PTY). Pengujian
  /// menggantinya dengan sesi tiruan.
  final TerminalSession Function()? createLocalSession;

  /// Yang dihentikan sebelum app berhenti. Diganti hanya oleh pengujian.
  final Future<void> Function() closeForExit;

  @override
  ConsumerState<WorkspaceScreen> createState() => _WorkspaceScreenState();
}


/// Penutupan sebelum app keluar: [kube] (tab cluster, kubectl, dan berkas
/// sementaranya) dan [local] (shell terminal lokal) bersamaan, jadi paling
/// lama satu tenggang SIGHUP-SIGKILL, berapa pun jumlah tabnya. Tidak pernah
/// melempar: galat di sini tidak boleh membuat app tidak bisa ditutup.
@visibleForTesting
Future<void> closeForQuit(
  Future<void> Function() kube,
  Future<void> Function() local,
) async {
  try {
    await Future.wait([kube(), local()]);
  } catch (e) {
    debugPrint('Penutupan sebelum keluar gagal (${e.runtimeType})');
  }
}
class _WorkspaceScreenState extends ConsumerState<WorkspaceScreen> {
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  late final AppLifecycleListener _lifecycle;
  final List<WorkspaceTab> _tabs = [];
  int _active = 0;
  bool _showSidebar = true;

  /// Peta tab → id host yang diwakilinya.
  final Map<WorkspaceTab, String> _tabHostId = {};

  /// Lingkup fokus tiap tab. Tiap tab mengingat sendiri elemen yang terakhir
  /// difokus (terminal, kolom cari, dsb.), sehingga saat kembali ke tab itu
  /// ketikan langsung masuk ke tempat yang sama — tanpa harus mengklik dulu.
  final Map<WorkspaceTab, FocusScopeNode> _tabFocus = {};

  /// Tab yang sudah pernah tampil. Isi tab baru dibangun saat PERTAMA kali
  /// aktif, bukan selagi tersembunyi: fokus otomatis (mis. ke terminal) hanya
  /// berlaku pada widget yang terlihat.
  final Set<WorkspaceTab> _shown = {};

  /// Kolom cari di beranda (difokus oleh ⌘F).
  final FocusNode _homeSearchFocus = FocusNode(debugLabel: 'home-search');

  /// Rute tempat layar ini berada — pintasan hanya berlaku saat rute ini
  /// paling atas (tidak ada dialog/menu yang menutupinya).
  ModalRoute<Object?>? _route;

  FocusScopeNode _scopeFor(WorkspaceTab tab) =>
      _tabFocus[tab] ??= FocusScopeNode(
        debugLabel: 'tab:${tab.title}',
        // Tab dari kontrol terakhir di tab tetap bisa keluar ke bilah atas.
        traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
      );

  /// Buang lingkup fokus sebuah tab SETELAH frame berikut — saat widget
  /// pemakainya sudah dilepas dari pohon.
  void _releaseScope(WorkspaceTab tab) {
    _shown.remove(tab);
    final node = _tabFocus.remove(tab);
    if (node == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => node.dispose());
  }

  /// Pindahkan fokus keyboard ke tab aktif (ke elemen terakhir yang difokus
  /// di tab itu). Dipanggil tiap tab aktif berganti.
  void _focusActiveTab() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _tabs.isEmpty || _active >= _tabs.length) return;
      if (!(_route?.isCurrent ?? true)) return; // jangan rebut fokus dialog
      _tabFocus[_tabs[_active]]?.requestFocus();
    });
  }

  /// Keadaan tiap host yang punya tab terbuka (gabungan semua tabnya). Host
  /// yang tidak ada di peta ini = menganggur (tanpa sesi). Mencerminkan
  /// koneksi NYATA: tab yang masih menyambung atau gagal tidak dihitung
  /// tersambung.
  Map<String, HostLink> get _hostLinks {
    final byHost = <String, List<LinkState>>{};
    _tabHostId.forEach((tab, hostId) {
      (byHost[hostId] ??= []).add(tab.link?.value ?? LinkState.connected);
    });
    return {for (final e in byHost.entries) e.key: mergeHostLink(e.value)};
  }

  /// Host yang diwakili tab aktif (untuk menyorotnya di sidebar).
  String? get _activeHostId => (_tabs.isEmpty || _active >= _tabs.length)
      ? null
      : _tabHostId[_tabs[_active]];

  /// Dipanggil tiap status koneksi sebuah tab berubah → perbarui indikator.
  void _refreshOnline() {
    if (mounted) setState(() {});
  }

  /// Ikat sebuah tab ke host + pantau status koneksinya.
  void _bindHost(WorkspaceTab tab, String hostId) {
    _tabHostId[tab] = hostId;
    tab.link?.addListener(_refreshOnline);
  }

  /// Lepas ikatan host sebuah tab; kembalikan id host sebelumnya (bila ada).
  String? _unbindHost(WorkspaceTab tab) {
    final hostId = _tabHostId.remove(tab);
    if (hostId != null) tab.link?.removeListener(_refreshOnline);
    return hostId;
  }

  @override
  void initState() {
    super.initState();
    // Mendarat di grid host (home), bukan langsung terminal lokal — seperti
    // Termius. Terminal lokal dibuka lewat tombol saat dibutuhkan.
    for (final t in widget.initialTabs) {
      final tab = t.tab;
      _tabs.add(tab);
      if (t.hostId != null) _bindHost(tab, t.hostId!);
      if (tab is SplitTab) {
        tab.onUnsplit ??= (keep, drop) => _unsplit(tab, keep, drop);
      }
    }

    // Pintasan keyboard ditangkap SEBELUM pohon fokus: berlaku di mana pun
    // fokus berada (termasuk saat tidak ada yang difokus), dan tidak
    // tertelan terminal.
    FocusManager.instance.addEarlyKeyEventHandler(_onEarlyKey);

    // App ditutup: tab tidak di-dispose, padahal shell terminal lokal dan
    // kubectl, kubectl untuk shell dan port-forward, dan berkas sementaranya
    // harus ikut hilang.
    _lifecycle = AppLifecycleListener(
      onExitRequested: () async {
        // Aksi pengubah atau drain yang sedang berjalan terputus tanpa hasil
        // yang pasti: tanya dulu. Port-forward dan shell tidak (spec 11).
        if (!await _confirmExitActions()) return AppExitResponse.cancel;
        await closeForQuit(widget.closeForExit, LocalTerminalSession.closeAll);
        return AppExitResponse.exit;
      },
    );

    // Cek pembaruan senyap (maks. sekali sehari; bisa dimatikan di Settings).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) maybeAutoCheckForUpdate(context, ref);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_onEarlyKey);
    _lifecycle.dispose();
    for (final t in _tabs) {
      t.dispose();
    }
    for (final node in _tabFocus.values) {
      node.dispose();
    }
    _homeSearchFocus.dispose();
    super.dispose();
  }

  void _addTab(WorkspaceTab tab) {
    setState(() {
      _tabs.add(tab);
      _active = _tabs.length - 1;
    });
    _focusActiveTab();
  }

  /// Pindah ke tab [index] (diabaikan bila di luar jangkauan).
  void _select(int index) {
    if (index < 0 || index >= _tabs.length) return;
    if (index != _active) setState(() => _active = index);
    _focusActiveTab();
  }

  /// Tab berikut (+1) / sebelumnya (-1), melingkar.
  void _cycleTab(int delta) {
    if (_tabs.length < 2) return;
    _select((_active + delta) % _tabs.length);
  }

  /// Tambah tab yang terikat ke sebuah host (statusnya mengikuti koneksi).
  void _addHostTab(WorkspaceTab tab, String hostId) {
    _bindHost(tab, hostId);
    _addTab(tab);
  }

  TerminalSession _newLocalSession() =>
      widget.createLocalSession?.call() ?? (LocalTerminalSession()..start());

  void _openLocal() => _addTab(TerminalTab(_newLocalSession()));

  Future<void> _openSsh() async {
    final creds = await showSshConnectionForm(context);
    if (creds == null) return;
    _addTab(TerminalTab(SshTerminalSession(creds)..start()));
  }

  /// Kredensial lengkap sebuah host tersimpan (termasuk rantai bastion).
  Future<SshCredentials> _credentialsFor(SshHost host) => buildHostCredentials(
    host,
    loadSecret: ref.read(hostRepositoryProvider).loadSecret,
    allHosts: ref.read(hostsProvider).asData?.value ?? const <SshHost>[],
  );

  Future<void> _openSavedHost(SshHost host) async {
    final creds = await _credentialsFor(host);
    final session = SshTerminalSession(
      creds,
      label: host.label,
      startupCommand: host.startupCommand,
      persistent: host.persistentSession,
    );
    final tab = TerminalTab(session);
    // Banner kegagalan → "Edit host": buka editor; bila disimpan, tutup tab
    // yang gagal dan sambungkan ulang dengan data terbaru.
    session.onEditHost = () => _editHostAndReconnect(host.id, tab);
    session.start();
    _addHostTab(tab, host.id);
  }

  Future<void> _editHostAndReconnect(String hostId, WorkspaceTab tab) async {
    SshHost? find() {
      final hosts = ref.read(hostsProvider).asData?.value ?? const <SshHost>[];
      for (final h in hosts) {
        if (h.id == hostId) return h;
      }
      return null;
    }

    final current = find();
    if (current == null || !mounted) return;
    final saved = await showHostEditor(context, existing: current);
    if (saved != true || !mounted) return;
    final index = _tabs.indexOf(tab);
    if (index >= 0) _close(index);
    final updated = find();
    if (updated != null) await _openSavedHost(updated);
  }

  Future<void> _openSftp(SshHost host) async {
    final creds = await _credentialsFor(host);
    _addHostTab(
      SftpTab(creds, label: host.label, resolveCreds: _credentialsFor),
      host.id,
    );
  }

  Future<void> _openInfo(SshHost host) async {
    final creds = await _credentialsFor(host);
    _addHostTab(ServerInfoTab(creds, label: host.label), host.id);
  }

  Future<void> _openDocker(SshHost host) async {
    final creds = await _credentialsFor(host);
    _addHostTab(DockerTab(creds, label: host.label), host.id);
  }

  Future<void> _openServices(SshHost host) async {
    final creds = await _credentialsFor(host);
    _addHostTab(ServiceTab(creds, label: host.label), host.id);
  }

  Future<void> _openCron(SshHost host) async {
    final creds = await _credentialsFor(host);
    _addHostTab(CronTab(creds, label: host.label), host.id);
  }

  Future<void> _openUsers(SshHost host) async {
    final creds = await _credentialsFor(host);
    _addHostTab(UserTab(creds, label: host.label), host.id);
  }

  Future<void> _openTmux(SshHost host) async {
    final creds = await _credentialsFor(host);
    _addHostTab(TmuxControlTab(creds, label: host.label), host.id);
  }

  /// Buka tab cluster untuk [picked]. Kubeconfig dibaca ulang dulu (berkas
  /// lokal saja) agar token dari `oc login` dsb. terpakai. Konteks yang sudah
  /// terbuka di sebuah tab cukup difokus (tanpa sesi & watch kedua) — kecuali
  /// kubeconfig-nya sudah berubah: pengguna memilih menyambungkan ulang atau
  /// sekadar melihat tab lama. Server yang berbeda dari yang dipilih pengguna
  /// tidak pernah disambungi tanpa persetujuan.
  Future<void> _openCluster(KubeContext picked) async {
    ClusterTab? find() => _tabs
        .whereType<ClusterTab>()
        .where((t) => t.session.context.key == picked.key)
        .firstOrNull;
    final KubeContext ctx;
    try {
      ctx = await ref.read(kubeconfigProvider.notifier).refresh(picked);
    } on KubeFailure catch (f) {
      if (!mounted) return;
      final open = find();
      if (open != null) _select(_tabs.indexOf(open));
      kubeToast(context, f.full);
      return;
    }
    if (!mounted) return;
    // Dicari SETELAH jeda: ditekan dua kali tetap satu tab.
    var open = find();
    if (open == null) {
      if (!sameEndpoint(picked.cluster, ctx.cluster)) {
        final ok = await _confirmChanged(picked, ctx, connectedTab: false);
        if (ok != true || !mounted) return;
        open = find();
      }
      if (open == null) {
        _addTab(ClusterTab(_newClusterSession(ctx)));
        return;
      }
    }
    if (!sameConnection(open.session.context, ctx)) {
      final reconnect = await _confirmChanged(open.session.context, ctx);
      if (reconnect == null || !mounted || !_tabs.contains(open)) return;
      // Di tab yang sama: sesi, watch, dan terowongan lama ditutup dulu.
      if (reconnect) {
        if (!await _confirmCut(open, ctx) || !mounted || !_tabs.contains(open)) {
          return;
        }
        unawaited(open.session.connectTo(ctx));
      }
    }
    _select(_tabs.indexOf(open));
  }

  Future<bool?> _confirmChanged(
    KubeContext old,
    KubeContext current, {
    bool connectedTab = true,
    bool fromTab = false,
  }) => showStaleClusterDialog(
    context,
    old: old,
    current: current,
    protection: ref
        .read(clusterSettingsProvider.notifier)
        .forContext(current)
        .protection,
    connectedTab: connectedTab,
    fromTab: fromTab,
  );

  /// Keluar dari app memutus aksi pengubah dan drain yang sedang berjalan
  /// di tab cluster mana pun: boleh? true = keluar.
  Future<bool> _confirmExitActions() async {
    for (final tab in [..._tabs.whereType<ClusterTab>()]) {
      if (!mounted) return true;
      final ok = await confirmEndDockItems(
        context,
        tab.dock,
        title: 'Keluar dari HegiKetok?',
        action: 'Keluar',
        where: (i) => i is DrainDockItem,
        running: tab.runningActions,
        note: 'Catatan aksinya akan menyebut hasilnya tidak diketahui.',
      );
      if (!ok) return false;
    }
    return true;
  }

  /// Menyambung ulang [tab] dengan [next] memutus shell yang masih terbuka:
  /// boleh? Port-forward hanya ikut berakhir bila server atau jalurnya
  /// berganti.
  Future<bool> _confirmCut(ClusterTab tab, KubeContext next) {
    final kept = tab.session.keepsRoute(next);
    return confirmEndDockItems(
      context,
      tab.dock,
      title: 'Sambungkan ulang "${tab.title}"?',
      action: 'Sambungkan ulang',
      where: (i) =>
          !(kept && (i is ForwardDockItem || i is KubectlTerminalItem)),
      // Terminal kubectl tidak ditutup, hanya tidak bisa dipakai lagi.
      warning: (i) => i is KubectlTerminalItem ? i.leaveWarning : i.closeWarning,
      // Aksi pengubah yang sedang dikirim ikut terputus.
      running: tab.runningActions,
      note: kept && tab.activeForwards.value > 0
          ? 'Port-forward tetap terbuka; hanya koneksi yang sedang berjalan di '
                'dalamnya yang terputus.'
          : null,
    );
  }

  /// Dipanggil sesi saat pengguna menekan "Sambungkan ulang"/"Coba lagi":
  /// isi terbaru konteksnya, atau null bila pengguna tidak mau memutus isi
  /// dock-nya, atau servernya berubah dan pengguna tidak menyetujuinya.
  Future<KubeContext?> _refreshContext(KubeContext old) async {
    final tab = _tabs
        .whereType<ClusterTab>()
        .where((t) => t.session.context.key == old.key)
        .firstOrNull;
    // Dibaca dulu: apa yang terputus bergantung pada tujuannya.
    final next = await ref.read(kubeconfigProvider.notifier).refresh(old);
    if (!mounted) return null;
    if (tab != null && !await _confirmCut(tab, next)) return null;
    if (!mounted) return null;
    if (sameEndpoint(old.cluster, next.cluster)) return next;
    final ok = await _confirmChanged(old, next, fromTab: true);
    return ok == true ? next : null;
  }

  ClusterSession _newClusterSession(KubeContext ctx) {
    unawaited(ref.read(clusterSettingsRepositoryProvider).markKubernetesUsed());
    ClusterSettings settings(KubeContext c) =>
        ref.read(clusterSettingsProvider.notifier).forContext(c);
    SshHost? findHost(String id) {
      final hosts = ref.read(hostsProvider).asData?.value ?? const <SshHost>[];
      return hosts.where((h) => h.id == id).firstOrNull;
    }

    return ClusterSession(
      ctx,
      settings(ctx),
      // Dibaca ulang tiap connect: "Coba lagi" memakai rute terbaru.
      currentSettings: settings,
      refreshContext: _refreshContext,
      hostLabel: (id) => findHost(id)?.label,
      environment: ref.read(kubeEnvironmentProvider),
      openSsh: (hostId, attempt) async {
        final host = findHost(hostId);
        if (host == null) {
          throw KubeFailure(
            KubeFailureKind.other,
            'Host SSH bastion untuk cluster ini sudah tidak ada.',
            hint: 'Pilih host lain atau "Langsung" di pengaturan cluster.',
          );
        }
        return connectSsh(await _credentialsFor(host), attempt: attempt);
      },
    );
  }

  /// Tampilkan [tab], lalu buka terminal kubectl di sana.
  void _openKubectl(ClusterTab tab) {
    final index = _tabs.indexOf(tab);
    if (index < 0) return;
    _select(index);
    unawaited(tab.kubectl.open(context));
  }

  /// Ubah mode hanya-baca global; lihat [changeGlobalReadOnly].
  Future<void> _setGlobalReadOnly(bool value) {
    final settings = ref.read(clusterSettingsProvider.notifier);
    return changeGlobalReadOnly(
      context,
      ref,
      value,
      openProduction: [
        for (final t in _tabs.whereType<ClusterTab>())
          if (settings.forContext(t.session.context).protection ==
              ProtectionLevel.production)
            t.session.context.name,
      ],
    );
  }

  /// Baca ulang kubeconfig dari palet (beranda Kubernetes tidak terjangkau
  /// selagi ada tab terbuka).
  Future<void> _reloadKubeconfig() async {
    String message;
    try {
      await ref.read(kubeconfigProvider.notifier).reload();
      if (!mounted) return;
      // Bukan `requireValue`: pemuatan lain bisa masih berjalan.
      final load = await ref.read(kubeconfigProvider.future);
      final broken = load.problems;
      message =
          'Kubeconfig dibaca ulang: ${load.contexts.length} cluster.'
          '${broken.isEmpty ? '' : ' ${broken.length} berkas bermasalah: '
                    '${broken.map((p) => fileNameOf(p.path)).join(', ')}.'}';
    } catch (e) {
      message = 'Kubeconfig gagal dibaca: $e';
    }
    if (mounted) kubeToast(context, message);
  }

  /// Semua cara menutup tab lewat sini. Tab cluster yang dock-nya masih
  /// menjalankan sesuatu bertanya dulu, satu kali untuk semuanya.
  void _close(int index) {
    final tab = _tabs[index];
    if (tab is ClusterTab && tab.closeNeedsConfirm) {
      unawaited(_confirmClose(tab));
    } else {
      _closeNow(index);
    }
  }

  Future<void> _confirmClose(ClusterTab tab) async {
    final ok = await confirmEndDockItems(
      context,
      tab.dock,
      title: 'Tutup tab "${tab.title}"?',
      action: 'Tutup tab',
      running: tab.runningActions,
    );
    if (!ok || !mounted) return;
    final index = _tabs.indexOf(tab);
    if (index >= 0) _closeNow(index);
  }

  void _closeNow(int index) {
    final tab = _tabs[index];
    _unbindHost(tab); // host jadi offline bila ini tab terakhirnya
    _releaseScope(tab);
    tab.dispose();
    setState(() {
      _tabs.removeAt(index);
      // Menutup tab di kiri tab aktif: tab aktif bergeser satu ke kiri —
      // ikuti, supaya yang tampil tetap tab yang sama.
      if (index < _active) _active--;
      if (_active >= _tabs.length) _active = _tabs.length - 1;
      if (_active < 0) _active = 0;
    });
    _focusActiveTab();
  }

  /// Tutup tab aktif. Pada tab split: tutup hanya panel yang sedang difokus.
  void _closeActive() {
    if (_tabs.isEmpty || _active >= _tabs.length) return;
    final tab = _tabs[_active];
    if (tab is SplitTab && tab.closeFocusedPane()) return;
    _close(_active);
  }

  /// Buat sesi kembar dari sebuah tab terminal (untuk panel split kedua).
  /// SSH → sambung ulang host yang sama; lokal → shell lokal baru.
  WorkspaceTab? _cloneTerminal(WorkspaceTab tab) {
    if (tab is! TerminalTab) return null;
    final s = tab.session;
    if (s is SshTerminalSession) {
      return TerminalTab(
        SshTerminalSession(
          s.credentials,
          label: s.label,
          startupCommand: s.startupCommand,
          persistent: s.persistent,
        )..start(),
      );
    }
    return TerminalTab(_newLocalSession());
  }

  bool get _canSplitActive =>
      _tabs.isNotEmpty &&
      _active < _tabs.length &&
      _tabs[_active] is TerminalTab;

  /// Pecah tab aktif jadi dua panel berdampingan (panel kiri = sesi sekarang,
  /// panel kanan = sesi kembar). Panel kiri TIDAK tersambung ulang.
  void _splitActive(Axis direction) {
    if (!_canSplitActive) return;
    final current = _tabs[_active];
    final clone = _cloneTerminal(current);
    if (clone == null) return;
    final split = SplitTab(current, clone, direction: direction);
    split.onUnsplit = (keep, drop) => _unsplit(split, keep, drop);
    // Pindahkan ikatan host dari tab lama ke SplitTab (host yang sama).
    final hostId = _unbindHost(current);
    _releaseScope(current);
    setState(() {
      _tabs[_active] = split;
      if (hostId != null) _bindHost(split, hostId);
    });
    _focusActiveTab();
  }

  /// Tutup salah satu panel split: pertahankan [keep] sebagai tab tunggal,
  /// lepas [drop].
  void _unsplit(SplitTab split, WorkspaceTab keep, WorkspaceTab drop) {
    final index = _tabs.indexOf(split);
    if (index < 0) return;
    drop.dispose();
    final hostId = _unbindHost(split);
    _releaseScope(split);
    split.releaseLink(); // panel 'keep' tetap hidup, jangan ikut dilepas
    setState(() {
      _tabs[index] = keep;
      if (hostId != null) _bindHost(keep, hostId);
    });
    _focusActiveTab();
  }

  void _toggleSettings() {
    final scaffold = _scaffoldKey.currentState;
    if (scaffold == null) return;
    if (scaffold.isEndDrawerOpen) {
      scaffold.closeEndDrawer();
    } else {
      scaffold.openEndDrawer();
    }
  }

  void _toggleSidebar() => setState(() => _showSidebar = !_showSidebar);

  void _openPalette() {
    String? hint(WorkspaceCommand c) => kShortcutLabels[c];
    final hasTabs = _tabs.isNotEmpty;
    showCommandPalette(
      context,
      onConnectHost: _openSavedHost,
      hostLinks: _hostLinks,
      onOpenCluster: _openCluster,
      openClusters: {
        for (final t in _tabs.whereType<ClusterTab>())
          t.session.context.key: t.session.context,
      },
      commands: [
        PaletteCommand(
          icon: Icons.terminal_rounded,
          label: 'Terminal lokal baru',
          keywords: 'local shell tab',
          shortcut: hint(WorkspaceCommand.newLocalTab),
          run: _openLocal,
        ),
        PaletteCommand(
          icon: Icons.cloud_outlined,
          label: 'Koneksi SSH cepat…',
          keywords: 'quick connect sambung',
          run: _openSsh,
        ),
        PaletteCommand(
          icon: Icons.add_rounded,
          label: 'Host baru…',
          keywords: 'tambah server new',
          shortcut: hint(WorkspaceCommand.newHost),
          run: () => showHostEditor(context),
        ),
        if (_canSplitActive) ...[
          PaletteCommand(
            icon: Icons.vertical_split_rounded,
            label: 'Split kanan',
            keywords: 'bagi panel berdampingan',
            shortcut: hint(WorkspaceCommand.splitRight),
            run: () => _splitActive(Axis.horizontal),
          ),
          PaletteCommand(
            icon: Icons.horizontal_split_rounded,
            label: 'Split bawah',
            keywords: 'bagi panel bertumpuk',
            shortcut: hint(WorkspaceCommand.splitDown),
            run: () => _splitActive(Axis.vertical),
          ),
        ],
        if (hasTabs) ...[
          PaletteCommand(
            icon: Icons.close_rounded,
            label: 'Tutup tab ini',
            keywords: 'close',
            shortcut: hint(WorkspaceCommand.closeTab),
            run: _closeActive,
          ),
          PaletteCommand(
            icon: Icons.view_sidebar_outlined,
            label: _showSidebar
                ? 'Sembunyikan daftar host'
                : 'Tampilkan daftar host',
            keywords: 'sidebar panel kiri',
            shortcut: hint(WorkspaceCommand.toggleSidebar),
            run: _toggleSidebar,
          ),
        ],
        for (final t in _tabs.whereType<ClusterTab>())
          PaletteCommand(
            icon: Icons.laptop_mac_rounded,
            label: 'Terminal kubectl: ${t.title}',
            keywords: 'kubernetes k8s helm shell ${t.kubectl.namespace}',
            disabledReason: t.kubectl.denied,
            forCluster: true,
            run: () => _openKubectl(t),
          ),
        PaletteCommand(
          icon: Icons.code_rounded,
          label: 'Snippets',
          keywords: 'perintah tersimpan cuplikan',
          run: () => showSnippetsDialog(context),
        ),
        PaletteCommand(
          icon: Icons.download_outlined,
          label: 'Import ~/.ssh/config',
          keywords: 'impor',
          run: () => showSshConfigImport(context),
        ),
        if (ref.read(clusterSettingsRepositoryProvider).kubernetesUsed)
          PaletteCommand(
            icon: Icons.refresh_rounded,
            label: 'Muat ulang daftar cluster',
            keywords: 'kubernetes k8s kubeconfig reload baca',
            run: _reloadKubeconfig,
          ),
        PaletteCommand(
          icon: Icons.history_rounded,
          label: 'Cadangan host…',
          keywords: 'backup pulihkan restore',
          run: () => showHostBackupsDialog(context),
        ),
        PaletteCommand(
          icon: Icons.contrast_rounded,
          label: 'Ganti tema (gelap / terang / sistem)',
          keywords: 'theme dark light mode',
          run: _cycleTheme,
        ),
        PaletteCommand(
          icon: Icons.tune_rounded,
          label: 'Pengaturan',
          keywords: 'settings preferensi',
          shortcut: hint(WorkspaceCommand.settings),
          run: _toggleSettings,
        ),
      ],
    );
  }

  /// Penangan tombol tingkat-app (lihat [initState]).
  KeyEventResult _onEarlyKey(KeyEvent event) {
    if (!mounted || event is! KeyDownEvent) return KeyEventResult.ignored;
    // Ada dialog/menu di atas workspace → pintasannya tidak berlaku.
    if (!(_route?.isCurrent ?? true)) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final shortcut = matchWorkspaceShortcut(
      logical: event.logicalKey,
      physical: event.physicalKey,
      meta: keyboard.isMetaPressed,
      control: keyboard.isControlPressed,
      shift: keyboard.isShiftPressed,
      alt: keyboard.isAltPressed,
    );
    if (shortcut == null) return KeyEventResult.ignored;
    if (_scaffoldKey.currentState?.isEndDrawerOpen ?? false) {
      return _runInSettings(shortcut);
    }
    return _runShortcut(shortcut)
        ? KeyEventResult.handled
        : KeyEventResult.ignored;
  }

  /// Panel Pengaturan menutupi tab, tetapi bukan rute tersendiri: pintasan
  /// tidak boleh mengenai sesi di belakangnya.
  KeyEventResult _runInSettings(WorkspaceShortcut shortcut) {
    switch (shortcut.command) {
      case WorkspaceCommand.closeTab || WorkspaceCommand.settings:
        _scaffoldKey.currentState?.closeEndDrawer();
      case WorkspaceCommand.palette || WorkspaceCommand.newHost:
        _runShortcut(shortcut); // dialog di atas panel, seperti biasa
      case WorkspaceCommand.newLocalTab ||
          WorkspaceCommand.nextTab ||
          WorkspaceCommand.previousTab ||
          WorkspaceCommand.selectTab ||
          WorkspaceCommand.splitRight ||
          WorkspaceCommand.splitDown ||
          WorkspaceCommand.toggleSidebar ||
          WorkspaceCommand.find:
        break;
    }
    return KeyEventResult.handled;
  }

  /// Jalankan sebuah pintasan. Mengembalikan false bila tombolnya harus
  /// diteruskan ke widget yang sedang fokus.
  bool _runShortcut(WorkspaceShortcut shortcut) {
    switch (shortcut.command) {
      case WorkspaceCommand.palette:
        _openPalette();
      case WorkspaceCommand.newLocalTab:
        _openLocal();
      case WorkspaceCommand.newHost:
        showHostEditor(context);
      case WorkspaceCommand.closeTab:
        _closeActive();
      case WorkspaceCommand.nextTab:
        // Tanpa tab, ⌃Tab dibiarkan ke perilaku bawaan.
        if (_tabs.isEmpty) return false;
        _cycleTab(1);
      case WorkspaceCommand.previousTab:
        if (_tabs.isEmpty) return false;
        _cycleTab(-1);
      case WorkspaceCommand.selectTab:
        final index = shortcut.tabIndex == WorkspaceShortcut.lastTab
            ? _tabs.length - 1
            : shortcut.tabIndex!;
        _select(index);
      case WorkspaceCommand.splitRight:
        _splitActive(Axis.horizontal);
      case WorkspaceCommand.splitDown:
        _splitActive(Axis.vertical);
      case WorkspaceCommand.toggleSidebar:
        if (_tabs.isNotEmpty) _toggleSidebar();
      case WorkspaceCommand.settings:
        _toggleSettings();
      case WorkspaceCommand.find:
        // Di beranda: fokus ke kolom cari host. Di dalam tab, ⌘F milik
        // kontennya (pencarian di terminal).
        if (_tabs.isNotEmpty) return false;
        _homeSearchFocus.requestFocus();
    }
    return true;
  }

  void _cycleTheme() {
    final cur = ref.read(settingsProvider).themeMode;
    final next = switch (cur) {
      ThemeMode.dark => ThemeMode.light,
      ThemeMode.light => ThemeMode.system,
      ThemeMode.system => ThemeMode.dark,
    };
    ref.read(settingsProvider.notifier).setThemeMode(next);
  }

  @override
  Widget build(BuildContext context) {
    final mode = ref.watch(settingsProvider.select((s) => s.themeMode));
    // Pada mode "Sistem", OS bisa berganti terang/gelap tanpa mengubah
    // themeMode. Membaca platformBrightness mendaftarkan dependency MediaQuery
    // sehingga layar ikut rebuild saat OS beralih appearance — tanpa ini palet
    // facade (AppTheme.current) basi dan sebagian UI "nyangkut" di tema lama.
    if (mode == ThemeMode.system) {
      MediaQuery.platformBrightnessOf(context);
    }
    if (_tabs.isNotEmpty && _active < _tabs.length) _shown.add(_tabs[_active]);
    final globalReadOnly = ref.watch(globalReadOnlyProvider);
    return Scaffold(
      key: _scaffoldKey,
      endDrawer: SettingsPanel(onGlobalReadOnlyChanged: _setGlobalReadOnly),
      body: Column(
        children: [
          _TitleBar(
            showSidebar: _showSidebar,
            sidebarToggleEnabled: _tabs.isNotEmpty,
            splitEnabled: _canSplitActive,
            themeMode: mode,
            globalReadOnly: globalReadOnly,
            onGlobalReadOnlyChanged: _setGlobalReadOnly,
            onToggleSidebar: _toggleSidebar,
            onOpenPalette: _openPalette,
            onNewLocal: _openLocal,
            onNewSsh: _openSsh,
            onSplitRight: () => _splitActive(Axis.horizontal),
            onSplitDown: () => _splitActive(Axis.vertical),
            onCycleTheme: _cycleTheme,
            onOpenSettings: _toggleSettings,
          ),
          Expanded(
            child: Row(
              children: [
                // Sidebar host hanya saat ada sesi terbuka (sebagai pengalih
                // cepat). Di home, grid sudah jadi daftar host-nya → tak perlu
                // daftar ganda.
                if (_showSidebar && _tabs.isNotEmpty)
                  HostSidebar(
                    hostLinks: _hostLinks,
                    activeHostId: _activeHostId,
                    onConnect: _openSavedHost,
                    onOpenSftp: _openSftp,
                    onOpenInfo: _openInfo,
                    onOpenDocker: _openDocker,
                    onOpenServices: _openServices,
                    onOpenCron: _openCron,
                    onOpenUsers: _openUsers,
                    onOpenTmux: _openTmux,
                  ),
                Expanded(
                  child: Column(
                    children: [
                      _TabBar(
                        tabs: _tabs,
                        active: _active,
                        onSelect: _select,
                        onClose: _close,
                        onNewLocal: _openLocal,
                      ),
                      Expanded(
                        child: _tabs.isEmpty
                            ? HostsHome(
                                hostLinks: _hostLinks,
                                searchFocusNode: _homeSearchFocus,
                                onConnect: _openSavedHost,
                                onOpenSftp: _openSftp,
                                onOpenInfo: _openInfo,
                                onOpenDocker: _openDocker,
                                onOpenServices: _openServices,
                                onOpenCron: _openCron,
                                onOpenUsers: _openUsers,
                                onOpenTmux: _openTmux,
                                onOpenCluster: _openCluster,
                              )
                            : IndexedStack(
                                index: _active,
                                children: [
                                  // Kunci global per tab: state tampilan
                                  // (gulir, pencarian, fokus) ikut tab-nya
                                  // walau posisinya bergeser saat tab lain
                                  // ditutup.
                                  for (final t in _tabs)
                                    KeyedSubtree(
                                      key: GlobalObjectKey(t),
                                      child: _shown.contains(t)
                                          ? FocusScope(
                                              node: _scopeFor(t),
                                              child: t.build(context),
                                            )
                                          : const SizedBox.shrink(),
                                    ),
                                ],
                              ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _TitleBar extends StatelessWidget {
  const _TitleBar({
    required this.showSidebar,
    required this.sidebarToggleEnabled,
    required this.splitEnabled,
    required this.themeMode,
    required this.globalReadOnly,
    required this.onGlobalReadOnlyChanged,
    required this.onToggleSidebar,
    required this.onOpenPalette,
    required this.onNewLocal,
    required this.onNewSsh,
    required this.onSplitRight,
    required this.onSplitDown,
    required this.onCycleTheme,
    required this.onOpenSettings,
  });

  final bool showSidebar;
  final bool sidebarToggleEnabled;
  final bool splitEnabled;
  final ThemeMode themeMode;
  final bool globalReadOnly;
  final ValueChanged<bool> onGlobalReadOnlyChanged;
  final VoidCallback onToggleSidebar;
  final VoidCallback onOpenPalette;
  final VoidCallback onNewLocal;
  final VoidCallback onNewSsh;
  final VoidCallback onSplitRight;
  final VoidCallback onSplitDown;
  final VoidCallback onCycleTheme;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 50,
      // Mode hanya-baca global: seluruh bilah jadi pita kuning.
      decoration: BoxDecoration(
        color: globalReadOnly
            ? Color.alphaBlend(
                AppTheme.warning.withValues(alpha: 0.12),
                AppTheme.surface,
              )
            : AppTheme.surface,
        border: Border(
          bottom: BorderSide(
            color: globalReadOnly
                ? AppTheme.warning.withValues(alpha: 0.55)
                : AppTheme.border,
          ),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        children: [
          if (sidebarToggleEnabled) ...[
            _GhostIcon(
              icon: showSidebar
                  ? Icons.view_sidebar_outlined
                  : Icons.view_sidebar,
              tooltip: withShortcut(
                showSidebar
                    ? 'Sembunyikan daftar host'
                    : 'Tampilkan daftar host',
                WorkspaceCommand.toggleSidebar,
              ),
              onTap: onToggleSidebar,
            ),
            const SizedBox(width: 6),
          ],
          // Lencana "local-first" hanya hiasan → disembunyikan di jendela
          // sempit supaya tombol-tombol di kanan tetap muat.
          // Label "Mode hanya-baca" di jendela sempit memakai tempat nama app.
          if (globalReadOnly && MediaQuery.sizeOf(context).width < 900)
            const BrandMark()
          else
            BrandLogo(
              showTag:
                  MediaQuery.sizeOf(context).width >=
                  (globalReadOnly ? 1100 : 980),
            ),
          // Tengah: pintu masuk palet perintah — supaya ⌘K ketemu tanpa
          // harus tahu pintasannya. Jendela sempit: tinggal ikonnya.
          Expanded(
            child: LayoutBuilder(
              builder: (context, c) => c.maxWidth < 190
                  ? Center(
                      child: _GhostIcon(
                        key: const Key('workspace.paletteButton'),
                        icon: Icons.search_rounded,
                        tooltip: withShortcut(
                          _kPaletteTooltip,
                          WorkspaceCommand.palette,
                        ),
                        onTap: onOpenPalette,
                      ),
                    )
                  : Center(child: _PaletteButton(onTap: onOpenPalette)),
            ),
          ),
          _NewButton(
            icon: Icons.add_rounded,
            label: 'Local',
            tooltip: withShortcut(
              'Terminal lokal baru',
              WorkspaceCommand.newLocalTab,
            ),
            onTap: onNewLocal,
          ),
          const SizedBox(width: 8),
          _NewButton(
            icon: Icons.cloud_outlined,
            label: 'SSH',
            primary: true,
            tooltip: 'Koneksi SSH cepat (tanpa menyimpan host)',
            onTap: onNewSsh,
          ),
          const SizedBox(width: 10),
          Container(width: 1, height: 22, color: AppTheme.border),
          const SizedBox(width: 6),
          if (splitEnabled) ...[
            _GhostIcon(
              icon: Icons.vertical_split_rounded,
              tooltip: withShortcut(
                'Split kanan — dua terminal berdampingan',
                WorkspaceCommand.splitRight,
              ),
              onTap: onSplitRight,
            ),
            _GhostIcon(
              icon: Icons.horizontal_split_rounded,
              tooltip: withShortcut(
                'Split bawah — dua terminal bertumpuk',
                WorkspaceCommand.splitDown,
              ),
              onTap: onSplitDown,
            ),
          ],
          _ReadOnlySwitch(
            active: globalReadOnly,
            onChanged: onGlobalReadOnlyChanged,
          ),
          _GhostIcon(
            icon: switch (themeMode) {
              ThemeMode.dark => Icons.dark_mode_outlined,
              ThemeMode.light => Icons.light_mode_outlined,
              ThemeMode.system => Icons.brightness_auto_outlined,
            },
            tooltip:
                'Tema: ${switch (themeMode) {
                  ThemeMode.dark => 'Gelap',
                  ThemeMode.light => 'Terang',
                  ThemeMode.system => 'Ikuti sistem',
                }}',
            onTap: onCycleTheme,
          ),
          _GhostIcon(
            icon: Icons.tune_rounded,
            tooltip: withShortcut('Pengaturan', WorkspaceCommand.settings),
            onTap: onOpenSettings,
          ),
        ],
      ),
    );
  }
}

/// Sakelar mode hanya-baca global. Mati: ikon gembok terbuka. Aktif: label
/// kuning "Mode hanya-baca" (bersama latar kuning bilah atas).
class _ReadOnlySwitch extends StatelessWidget {
  const _ReadOnlySwitch({required this.active, required this.onChanged});

  final bool active;
  final ValueChanged<bool> onChanged;

  static const _key = Key('workspace.globalReadOnly');

  @override
  Widget build(BuildContext context) {
    if (!active) {
      return _GhostIcon(
        key: _key,
        icon: Icons.lock_open_rounded,
        tooltip:
            'Aktifkan mode hanya-baca untuk semua cluster Kubernetes\n'
            '(sesi SSH tidak terpengaruh)',
        onTap: () => onChanged(true),
      );
    }
    final c = AppTheme.warning;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Tooltip(
        message:
            'Mode hanya-baca aktif di semua cluster Kubernetes: aksi '
            'pengubah,\nshell ke container, dan terminal kubectl '
            'dinonaktifkan.\nSesi SSH tidak terpengaruh. Klik untuk '
            'mematikan.',
        child: Semantics(
          button: true,
          toggled: true,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              key: _key,
              onTap: () => onChanged(false),
              borderRadius: BorderRadius.circular(AppTheme.rSm),
              child: Container(
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: 9),
                decoration: BoxDecoration(
                  color: c.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(AppTheme.rSm),
                  border: Border.all(color: c.withValues(alpha: 0.6)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.lock_rounded, size: 14, color: c),
                    const SizedBox(width: 6),
                    Text(
                      'Mode hanya-baca',
                      style: TextStyle(
                        color: c,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

const _kPaletteTooltip = 'Cari host, buka cluster, atau jalankan perintah';

/// Tombol "kolom cari" di tengah bilah atas yang membuka palet perintah.
class _PaletteButton extends StatefulWidget {
  const _PaletteButton({required this.onTap});

  final VoidCallback onTap;

  @override
  State<_PaletteButton> createState() => _PaletteButtonState();
}

class _PaletteButtonState extends State<_PaletteButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: withShortcut(
        _kPaletteTooltip,
        WorkspaceCommand.palette,
      ),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          key: const Key('workspace.paletteButton'),
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: AppTheme.fast,
            constraints: const BoxConstraints(maxWidth: 320),
            height: 30,
            margin: const EdgeInsets.symmetric(horizontal: 16),
            padding: const EdgeInsets.only(left: 10, right: 6),
            decoration: BoxDecoration(
              color: _hover ? AppTheme.surfaceHigh : AppTheme.surfaceInput,
              borderRadius: BorderRadius.circular(AppTheme.rSm),
              border: Border.all(
                color: _hover ? AppTheme.borderStrong : AppTheme.border,
              ),
            ),
            child: Row(
              children: [
                Icon(Icons.search_rounded, size: 15, color: AppTheme.textFaint),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Cari host, cluster, atau perintah…',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: AppTheme.textFaint, fontSize: 12.5),
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: AppTheme.surface,
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(color: AppTheme.border),
                  ),
                  child: Text(
                    kShortcutLabels[WorkspaceCommand.palette]!,
                    style: TextStyle(
                      color: AppTheme.textMuted,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      height: 1.25,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _GhostIcon extends StatelessWidget {
  const _GhostIcon({
    super.key,
    required this.icon,
    required this.onTap,
    required this.tooltip,
  });

  final IconData icon;
  final VoidCallback onTap;
  final String tooltip;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: Icon(icon, size: 18, color: AppTheme.textMuted),
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      onPressed: onTap,
    );
  }
}

class _NewButton extends StatefulWidget {
  const _NewButton({
    required this.icon,
    required this.label,
    required this.onTap,
    required this.tooltip,
    this.primary = false,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;
  final bool primary;

  @override
  State<_NewButton> createState() => _NewButtonState();
}

class _NewButtonState extends State<_NewButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final primary = widget.primary;
    final Color fg = primary ? AppTheme.onAccent : AppTheme.textMuted;
    final Color bg = primary
        ? (_hover ? AppTheme.accentHover : AppTheme.accent)
        : (_hover ? AppTheme.surfaceInput : Colors.transparent);
    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: AppTheme.fast,
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(AppTheme.rSm),
              border: Border.all(
                color: primary ? Colors.transparent : AppTheme.border,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(widget.icon, size: 15, color: fg),
                const SizedBox(width: 6),
                Text(
                  widget.label,
                  style: TextStyle(
                    color: fg,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TabBar extends StatelessWidget {
  const _TabBar({
    required this.tabs,
    required this.active,
    required this.onSelect,
    required this.onClose,
    required this.onNewLocal,
  });

  final List<WorkspaceTab> tabs;
  final int active;
  final ValueChanged<int> onSelect;
  final ValueChanged<int> onClose;
  final VoidCallback onNewLocal;

  @override
  Widget build(BuildContext context) {
    if (tabs.isEmpty) return const SizedBox.shrink();
    return Container(
      height: 44,
      decoration: BoxDecoration(
        color: AppTheme.bg,
        border: Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        children: [
          Expanded(
            // Row (bukan ListView malas): semua tab dibangun, sehingga tab
            // aktif yang berada di luar layar bisa digulir agar terlihat.
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < tabs.length; i++) ...[
                    if (i > 0) const SizedBox(width: 4),
                    _TabItem(
                      key: ObjectKey(tabs[i]),
                      tab: tabs[i],
                      selected: i == active,
                      onTap: () => onSelect(i),
                      onClose: () => onClose(i),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            icon: Icon(Icons.add_rounded, size: 18, color: AppTheme.textMuted),
            tooltip: withShortcut(
              'Terminal lokal baru',
              WorkspaceCommand.newLocalTab,
            ),
            visualDensity: VisualDensity.compact,
            onPressed: onNewLocal,
          ),
        ],
      ),
    );
  }
}

class _TabItem extends StatefulWidget {
  const _TabItem({
    super.key,
    required this.tab,
    required this.selected,
    required this.onTap,
    required this.onClose,
  });

  final WorkspaceTab tab;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  State<_TabItem> createState() => _TabItemState();
}

class _TabItemState extends State<_TabItem> {
  bool _hover = false;

  @override
  void initState() {
    super.initState();
    if (widget.selected) _reveal();
  }

  @override
  void didUpdateWidget(_TabItem old) {
    super.didUpdateWidget(old);
    if (widget.selected && !old.selected) _reveal();
  }

  /// Gulir bilah tab seperlunya (tidak lebih) agar tab ini terlihat utuh.
  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      for (final policy in const [
        ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      ]) {
        Scrollable.ensureVisible(
          context,
          duration: AppTheme.fast,
          curve: Curves.easeOut,
          alignmentPolicy: policy,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final tab = widget.tab;
    if (tab is! ClusterTab) return _item(widget.selected);
    return ValueListenableBuilder<int>(
      valueListenable: tab.activeForwards,
      builder: (context, forwards, _) {
        final item = _item(widget.selected, forwards: forwards);
        if (forwards == 0) return item;
        return Tooltip(
          message: '${tab.title}\n$forwards port-forward terbuka',
          child: item,
        );
      },
    );
  }

  Widget _item(bool selected, {int forwards = 0}) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        // Klik tengah menutup tab (kebiasaan browser/editor).
        onTertiaryTapUp: (_) => widget.onClose(),
        child: AnimatedContainer(
          duration: AppTheme.fast,
          constraints: const BoxConstraints(minWidth: 118, maxWidth: 220),
          padding: const EdgeInsets.symmetric(horizontal: 11),
          decoration: BoxDecoration(
            color: selected
                ? AppTheme.surface
                : (_hover ? AppTheme.surfaceInput : Colors.transparent),
            borderRadius: BorderRadius.circular(AppTheme.rSm),
            border: Border.all(
              color: selected ? AppTheme.border : Colors.transparent,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _icon(selected, forwards),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  widget.tab.title,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: selected ? AppTheme.textPrimary : AppTheme.textMuted,
                    fontSize: 12.5,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
              ),
              const SizedBox(width: 7),
              _closeBtn(selected),
            ],
          ),
        ),
      ),
    );
  }

  /// Ikon tab + titik kecil bila koneksinya TIDAK sehat (kuning = masih
  /// menyambung, merah = gagal). Tab yang tersambung dibiarkan polos supaya
  /// yang bermasalah langsung menonjol.
  Widget _icon(bool selected, int forwards) {
    Widget icon = Icon(
      widget.tab.icon,
      size: 13,
      color: selected ? AppTheme.accent : AppTheme.textFaint,
    );
    if (forwards > 0) {
      icon = Stack(
        clipBehavior: Clip.none,
        children: [icon, _forwardCount(forwards)],
      );
    }
    final link = widget.tab.link;
    if (link == null) return icon;
    return ValueListenableBuilder<LinkState>(
      valueListenable: link,
      builder: (context, state, _) {
        if (state == LinkState.connected) return icon;
        final failed = state == LinkState.failed;
        return Tooltip(
          message: failed ? 'Gagal tersambung' : 'Sedang menyambung…',
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              icon,
              Positioned(
                right: -4,
                bottom: -3,
                child: Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: failed ? AppTheme.danger : AppTheme.warning,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: selected ? AppTheme.surface : AppTheme.bg,
                      width: 1.5,
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// Menumpang di sudut ikon, tanpa memakan tempat: muncul dan hilangnya
  /// tidak menggeser tab lain. Angka panjang melebar ke kiri, menjauhi judul.
  Widget _forwardCount(int count) => Positioned(
    right: -5,
    top: -8,
    child: Container(
      key: const Key('workspace.forwardCount'),
      height: 14,
      constraints: const BoxConstraints(minWidth: 14),
      padding: const EdgeInsets.symmetric(horizontal: 3),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: AppTheme.textPrimary,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Text(
        count > 99 ? '99+' : '$count',
        semanticsLabel: '$count port-forward terbuka',
        style: TextStyle(
          color: AppTheme.bg,
          fontSize: 10,
          height: 1,
          fontWeight: FontWeight.w700,
        ),
      ),
    ),
  );

  Widget _closeBtn(bool selected) {
    final visible = _hover || selected;
    return AnimatedOpacity(
      opacity: visible ? 1 : 0,
      duration: AppTheme.fast,
      child: InkWell(
        onTap: widget.onClose,
        borderRadius: BorderRadius.circular(5),
        child: Padding(
          padding: const EdgeInsets.all(2),
          child: Icon(Icons.close_rounded, size: 14, color: AppTheme.textMuted),
        ),
      ),
    );
  }
}
