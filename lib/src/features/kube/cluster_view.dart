import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/action_runner.dart';
import '../../kube/cluster_session.dart';
import '../../kube/cluster_settings.dart';
import '../../kube/delete_action.dart' show deleteOffered;
import '../../kube/kube_client.dart';
import '../../kube/kube_errors.dart';
import '../../kube/kube_transport.dart' show KubeCertificateRefusal;
import '../../kube/kubeconfig.dart' show isUnencrypted;
import '../../kube/list_permissions.dart';
import '../../kube/log_session.dart' show LogSession;
import '../../kube/overview.dart';
import '../../kube/port_forwarder.dart' show ForwardTarget;
import '../../kube/protection.dart';
import '../../kube/relations.dart';
import '../../kube/resource_catalog.dart';
import '../../kube/resource_store.dart';
import '../../ssh/handshake_stepper.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import 'cluster_dock.dart';
import 'cluster_overview.dart';
import 'cluster_settings_dialog.dart' show kubeServerLabel;
import 'delete_flow.dart' show runDelete;
import 'exec_launcher.dart';
import 'forward_launcher.dart';
import 'kubectl_terminal.dart';
import 'log_launcher.dart';
import 'namespace_picker.dart';
import 'pod_permission.dart' show isPodType;
import 'protection_banner.dart';
import 'resource_detail.dart';
import 'resource_table.dart';
import 'server_text.dart';
import 'yaml_editor.dart' show openYamlEditorChecked;

/// Lama tab boleh tersembunyi sebelum watch-nya dijeda (spec §7.2.1).
const kHiddenPauseAfter = Duration(minutes: 3);

/// Lebar area utama minimum agar panel detail berada di samping tabel; di
/// bawahnya panel menutupi tabel.
const kDetailSideMinWidth = 760.0;

/// Satu objek yang dibuka di panel detail, beserta tampilan tabel saat itu
/// (untuk "kembali").
class _OpenDetail {
  _OpenDetail({
    required this.entry,
    required this.ns,
    required this.namespace,
    required this.name,
    this.object,
    this.expectedUid = '',
    this.overviewNs,
  });

  final NavEntry entry;
  Set<String> ns;
  final String namespace;
  final String name;

  /// uid yang dirujuk objek asal; '' bila tidak diketahui.
  String expectedUid;

  /// Yang ditemukan bukan objek yang dirujuk, melainkan penggantinya.
  bool get replaced {
    final o = object;
    return o != null && expectedUid.isNotEmpty && _uid(o) != expectedUid;
  }

  /// Dibuka dari Ringkasan: namespace terpilih di sana (untuk "kembali").
  Set<String>? overviewNs;

  /// Isi terakhir yang diketahui; null selagi diambil / gagal.
  Map<String, dynamic>? object;

  /// Objek BARU bernama sama (uid lain) setelah yang ini dihapus.
  Map<String, dynamic>? replacement;
  bool deleted = false;
  KubeFailure? failure;

  /// Pernah terlihat di store yang sedang tampil.
  bool seen = false;

  /// Teks saringan tabel saat objek lain dibuka dari sini.
  String query = '';

  String get key => '$namespace/$name';

  static Object? _uid(Map<String, dynamic> o) {
    final m = o['metadata'];
    return m is Map ? m['uid'] : null;
  }

  /// Terapkan versi terbaru dari cluster.
  void update(Map<String, dynamic> latest) {
    final known = object;
    if (known == null || _uid(known) == _uid(latest)) {
      object = latest;
      replacement = null;
      deleted = false;
      failure = null;
    } else {
      replacement = latest;
      deleted = true;
    }
  }
}

String _hhmm(DateTime t) {
  final l = t.toLocal();
  return '${l.hour.toString().padLeft(2, '0')}:'
      '${l.minute.toString().padLeft(2, '0')}';
}

/// Isi tab cluster: progres koneksi, lalu navigasi kiri (dari discovery),
/// bilah atas (pemilih namespace, saringan), dan tabel yang diperbarui
/// langsung oleh watch. Hanya satu [ResourceStore] hidup per tampilan: ganti
/// tipe/namespace → store lama dilepas (watch-nya berhenti).
class ClusterView extends StatefulWidget {
  const ClusterView({
    super.key,
    required this.session,
    required this.settings,
    this.globalReadOnly = false,
    this.onOpenSettings,
    this.onTrustCertificate,
    this.hiddenPauseAfter = kHiddenPauseAfter,
    this.dock,
    this.logs,
    this.shells,
    this.forwards,
    this.kubectl,
    this.runner,
  });

  final ClusterSession session;
  final ClusterSettings settings;

  /// Mode hanya-baca global (hanya memperketat tingkat cluster).
  final bool globalReadOnly;

  /// Buka dialog pengaturan cluster (tingkat perlindungan, bastion).
  final VoidCallback? onOpenSettings;

  /// Tinjau lalu percayai sertifikat API server yang ditolak hanya karena
  /// berlaku di atas 825 hari ([KubeCertificateRefusal.pinnable]).
  final void Function(KubeCertificateRefusal certificate)? onTrustCertificate;

  /// Lama tersembunyi sebelum watch dijeda (dipersingkat di tes).
  final Duration hiddenPauseAfter;

  /// Dock bawah dan pembuka isinya, milik tab; null = tidak ada.
  final DockController? dock;
  final LogLauncher? logs;
  final ShellLauncher? shells;
  final ForwardLauncher? forwards;
  final KubectlLauncher? kubectl;

  /// Jalur aksi pengubah tab (edit YAML); null = tanpa aksi pengubah.
  final ActionRunner? runner;

  @override
  State<ClusterView> createState() => _ClusterViewState();
}

class _ClusterViewState extends State<ClusterView> {
  ClusterSession get _session => widget.session;

  KubeDiscovery? _discovery;
  List<NavSection> _nav = const [];
  NavEntry? _selected;

  /// Namespace terpilih (kosong = semua); null = belum ditentukan.
  Set<String>? _ns;
  bool _canListAll = false;

  /// Pilihan namespace sebelum sambung ulang, selama belum diperiksa.
  Set<String>? _keepNs;
  int _initGen = 0;

  ResourceStore? _store;

  /// Halaman Ringkasan sedang tampil menggantikan tabel [_selected].
  bool _overview = false;

  /// Data Ringkasan koneksi ini; bertahan saat pindah ke tabel agar bolak-balik
  /// tidak memicu LIST ulang.
  OverviewController? _overviewData;

  /// Izin `list` untuk koneksi saat ini (satu per koneksi).
  ListPermissions? _perm;

  final _filter = TextEditingController();
  final _filterFocus = FocusNode(debugLabel: 'kube-filter');
  String _query = '';

  bool _visible = true;
  Timer? _hiddenTimer;

  /// Watch dijeda karena tab lama tersembunyi.
  final _paused = ValueNotifier(false);

  /// Objek yang dibuka, dari yang pertama; yang terakhir sedang tampil.
  final _trail = <_OpenDetail>[];
  _OpenDetail? get _detail => _trail.lastOrNull;

  /// Baris tabel yang terpilih (tetap setelah panel ditutup).
  String? _selectedKey;
  final _tableKey = GlobalKey(debugLabel: 'kube-resource-table');
  final _tableFocus = FocusNode(debugLabel: 'kube-table');

  /// Panel detail sedang menutupi tabel (jendela sempit).
  bool _covered = false;

  @override
  void initState() {
    super.initState();
    widget.dock?.suspend(false); // tampilan sebelumnya mungkin dijeda
    _session.addListener(_onSession);
    HardwareKeyboard.instance.addHandler(_onKey);
    _onSession();
  }

  @override
  void didUpdateWidget(ClusterView old) {
    super.didUpdateWidget(old);
    if (!identical(old.session, widget.session)) {
      old.session.removeListener(_onSession);
      _dropStore(old.session);
      _trail.clear();
      _discovery = null;
      _dropOverview();
      _dropPermissions();
      widget.session.addListener(_onSession);
      _onSession();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = Visibility.of(context);
    if (visible == _visible) return;
    _visible = visible;
    _perm?.paused = !visible;
    _hiddenTimer?.cancel();
    _hiddenTimer = null;
    if (visible) {
      _paused.value = false;
      widget.dock?.suspend(false);
      _store?.resume();
    } else {
      // Tab tidak tampil lama: hentikan watch (koneksi ditutup), objek
      // dipertahankan; saat tampil lagi LIST ulang lalu WATCH.
      _hiddenTimer = Timer(widget.hiddenPauseAfter, () {
        _hiddenTimer = null;
        _store?.pause();
        widget.dock?.suspend(true);
        setState(() => _paused.value = true);
      });
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _hiddenTimer?.cancel();
    _session.removeListener(_onSession);
    _dropStore(_session);
    _dropOverview();
    _dropPermissions();
    _filter.dispose();
    _filterFocus.dispose();
    _tableFocus.dispose();
    _paused.dispose();
    super.dispose();
  }

  // --- Sesi & store --------------------------------------------------------

  void _onSession() {
    if (!mounted) return;
    final d = _session.connected ? _session.discovery : null;
    if (d != null && !identical(d, _discovery)) {
      _discovery = d;
      _store = null; // store koneksi lama sudah dibuang sesi
      _trail.clear();
      _dropOverview();
      _dropPermissions();
      unawaited(_initBrowser(d));
    } else if (d == null && _discovery != null) {
      _discovery = null;
      _store = null;
      _trail.clear();
      _dropOverview();
      _dropPermissions();
    }
    setState(() {});
  }

  Future<void> _initBrowser(KubeDiscovery d) async {
    final gen = ++_initGen;
    _nav = buildNavigation(d);
    final entries = [for (final s in _nav) ...s.entries];
    final pods = entries
        .where((e) => e.type.group.isEmpty && e.type.plural == 'pods')
        .firstOrNull;
    // Sambung ulang: pertahankan pilihan pengguna selama masih berlaku. Versi
    // API-nya boleh berubah.
    final old = _selected?.type;
    final same = old == null
        ? null
        : entries.where((e) => e.type.sameResource(old)).firstOrNull;
    _selected = same ?? pods ?? entries.firstOrNull;
    if (old != null && same == null) {
      _selectedKey = null;
      _query = '';
      _filter.clear();
    }
    final keep = _keepNs = _ns ?? _keepNs;
    _ns = null; // belum diperiksa terhadap koneksi ini
    final (ns, canAll) = await _defaultNamespaces(pods?.type);
    if (!mounted || gen != _initGen || !_session.connected) return;
    setState(() {
      _canListAll = canAll;
      _ns = _stillValid(keep, canAll) ?? ns;
      _keepNs = null;
    });
    _openStore();
    _checkPermissions();
  }

  /// Bagian dari pilihan namespace [old] yang masih berlaku; null → pakai
  /// pilihan awal.
  Set<String>? _stillValid(Set<String>? old, bool canAll) {
    if (old == null) return null;
    if (old.isEmpty) return canAll ? old : null;
    // Akun tanpa izin melihat daftar namespace: tidak bisa diperiksa.
    if (_session.namespacesFromFallback) return old;
    final left = old.intersection(_session.namespaces.toSet());
    return left.isEmpty ? null : left;
  }

  /// Pilihan awal: namespace konteks bila ada; selain itu semua namespace
  /// bila boleh list lintas namespace; selain itu `default`.
  Future<(Set<String>, bool)> _defaultNamespaces(KubeResourceType? pods) async {
    var canAll = false;
    final client = _session.client;
    if (!_session.namespacesFromFallback && client != null) {
      if (pods == null) {
        canAll = true;
      } else {
        try {
          canAll = await client.can('list', pods);
        } catch (_) {
          // Tanpa jawaban izin: coba saja; galatnya tampil di tabel.
          canAll = true;
        }
      }
    }
    final own = _session.context.namespace;
    if (own != null && own.isNotEmpty) return ({own}, canAll);
    if (canAll) return (<String>{}, true);
    final known = _session.namespaces;
    final fallback = known.isEmpty || known.contains('default')
        ? 'default'
        : known.first;
    return ({fallback}, false);
  }

  void _openStore() {
    final entry = _selected;
    final ns = _ns;
    if (_overview || entry == null || ns == null || !_session.connected) {
      return;
    }
    final old = _store;
    final next = _session.store(entry.type, ns);
    if (identical(old, next)) return;
    if (old != null) {
      old.removeListener(_onStore);
      _session.release(old);
    }
    next.addListener(_onStore);
    if (!_visible && _hiddenTimer == null) next.pause();
    _detail?.seen = false;
    setState(() => _store = next);
    _syncDetail();
  }

  void _dropStore(ClusterSession session) {
    final s = _store;
    _store = null;
    if (s == null) return;
    if (!s.disposed) s.removeListener(_onStore);
    if (!session.disposed) session.release(s);
  }

  void _onStore() {
    if (!mounted) return;
    setState(_syncDetail);
  }

  void _select(NavEntry e) {
    if (_deniedReason(e) != null) return;
    if (!_overview && _selected?.type == e.type) return;
    setState(() {
      _overview = false;
      _selected = e;
      _selectedKey = null;
      _trail.clear();
    });
    _openStore();
  }

  void _selectOverview() {
    if (_overview) return;
    setState(() {
      _overview = true;
      _selectedKey = null;
      _trail.clear();
      _dropStore(_session); // Ringkasan tidak memakai watch
    });
  }

  void _dropOverview() {
    _overviewData?.dispose();
    _overviewData = null;
  }

  void _setNamespaces(Set<String> ns) {
    if (_ns != null && ns.length == _ns!.length && ns.containsAll(_ns!)) {
      return;
    }
    setState(() {
      _ns = ns;
      final d = _detail;
      if (d == null) return;
      if (ns.isEmpty || d.namespace.isEmpty || ns.contains(d.namespace)) {
        d.ns = ns;
        if (d.overviewNs != null) d.overviewNs = ns;
      } else {
        _trail.clear(); // objeknya tidak lagi termasuk tampilan
      }
    });
    _openStore();
    _checkPermissions();
  }

  // --- Panel detail ----------------------------------------------------------

  /// Samakan panel dengan isi store. Objek yang hilang dari store dianggap
  /// dihapus hanya bila tadinya ada di sana atau daftarnya sudah lengkap.
  void _syncDetail() {
    final d = _detail;
    final s = _store;
    if (d == null || s == null || s.type != d.entry.type) return;
    final latest = s.find(d.namespace, d.name);
    if (latest != null) {
      d
        ..seen = true
        ..update(latest);
    } else {
      d.replacement = null;
      if (d.object != null && (d.seen || s.complete)) d.deleted = true;
    }
  }

  void _openDetail(Map<String, dynamic> o) {
    final key = objectKey(o);
    final open = _detail;
    if (open != null && open.key == key && !open.deleted) return;
    final slash = key.indexOf('/');
    setState(() {
      _selectedKey = key;
      _trail
        ..clear()
        ..add(
          _OpenDetail(
            entry: _selected!,
            ns: _ns!,
            namespace: key.substring(0, slash),
            name: key.substring(slash + 1),
            object: o,
          )..seen = true,
        );
    });
  }

  void _closeDetail() {
    setState(_trail.clear);
    // Setelah frame: di jendela sempit tabel masih dikecualikan dari fokus
    // sampai panelnya benar-benar hilang.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _detail == null && !_typing) _tableFocus.requestFocus();
    });
  }

  /// Buka objek terkait: tabel ikut pindah ke tipe dan namespace-nya.
  void _navigate(RelatedRef ref, {Set<String>? overviewNs}) {
    final ns = _ns;
    if (ns == null) return;
    final type = ref.type;
    final inScope =
        !type.namespaced || ns.isEmpty || ns.contains(ref.namespace);
    _detail?.query = _query;
    _trail.add(
      _OpenDetail(
        entry:
            [for (final s in _nav) ...s.entries]
                .where((e) => e.type == type)
                .firstOrNull ??
            NavEntry(type: type, label: type.kind),
        ns: inScope ? ns : {ref.namespace},
        namespace: ref.namespace,
        name: ref.name,
        expectedUid: ref.uid,
        overviewNs: overviewNs,
      ),
    );
    _showDetail(query: '');
  }

  /// Aksi "kembali" untuk objek di ujung [_trail]; null bila tidak ada.
  VoidCallback? get _onBack =>
      _trail.length > 1 || _detail?.overviewNs != null ? _back : null;

  String? get _backLabel =>
      _trail.length > 1 ? _trail[_trail.length - 2].name : 'Ringkasan';

  void _back() {
    if (_trail.length < 2) {
      final ns = _detail?.overviewNs;
      if (ns == null) return;
      final nsChanged = ns != _ns;
      _ns = ns;
      _selectOverview();
      if (nsChanged) _checkPermissions();
      return;
    }
    _trail.removeLast();
    _showDetail(query: _detail!.query);
  }

  /// Arahkan tabel ke objek di ujung [_trail], lalu ambil isinya bila store
  /// belum memilikinya.
  void _showDetail({required String query}) {
    final d = _detail!;
    final nsChanged = d.ns != _ns;
    setState(() {
      _overview = false;
      _selected = d.entry;
      _ns = d.ns;
      _selectedKey = d.key;
      _query = query;
      _filter.text = query;
    });
    _openStore();
    if (nsChanged) _checkPermissions();
    setState(_syncDetail);
    if (!d.seen) unawaited(_fetchDetail(d));
  }

  Future<void> _fetchDetail(_OpenDetail d) async {
    final client = _session.client;
    if (client == null) return;
    if (d.failure != null) setState(() => d.failure = null);
    Map<String, dynamic>? object;
    KubeFailure? failure;
    try {
      object = await client.getJson(
        d.entry.type.path(namespace: d.namespace, name: d.name),
      );
    } catch (e) {
      failure = describeKubeError(e, context: _session.context);
    }
    // Panel ditutup / pindah objek, atau store sudah lebih dulu punya isinya.
    if (!mounted || !identical(d, _detail) || d.seen) return;
    setState(() {
      if (object != null) {
        d.update(object);
      } else if (d.object == null) {
        d.failure = failure;
      } else if (failure!.kind == KubeFailureKind.notFound) {
        d.deleted = true;
      }
    });
  }

  /// Isi [d] yang dibaca ulang setelah hapus (null = sudah tidak ada),
  /// tanpa menunggu watch.
  void _refreshed(_OpenDetail d, Map<String, dynamic>? latest) {
    if (!mounted || !identical(d, _detail)) return;
    setState(() {
      if (latest != null) {
        d.update(latest);
      } else {
        d
          ..replacement = null
          ..deleted = true;
      }
    });
  }

  void _reopen() {
    final d = _detail;
    final o = d?.replacement;
    if (d == null || o == null) return;
    setState(() {
      d
        ..object = null
        ..expectedUid = ''
        ..update(o);
    });
  }

  Widget _detailPanel(_OpenDetail d) {
    final o = d.object;
    if (o == null) {
      return ResourceDetailFrame(
        type: d.entry.type,
        namespace: d.namespace,
        name: d.name,
        onBack: _onBack,
        backLabel: _backLabel,
        onClose: _closeDetail,
        child: ResourceDetailPending(
          name: d.name,
          failure: d.failure,
          onRetry: () {
            if (!_session.userRetry(d.failure)) unawaited(_fetchDetail(d));
          },
        ),
      );
    }
    return ResourceDetail(
      // Instans baru tiap objek dibuka: tab dan nilai Secret yang terbuka
      // tidak terbawa ke objek lain.
      key: ObjectKey(d),
      session: _session,
      type: d.entry.type,
      object: o,
      onNavigate: _navigate,
      onBack: _onBack,
      backLabel: _backLabel,
      onClose: _closeDetail,
      deleted: d.deleted,
      replaced: d.replaced,
      onReopen: d.replacement == null ? null : _reopen,
      paused: _paused,
      runner: widget.runner,
      dock: widget.dock,
      onRefreshed: (latest) => _refreshed(d, latest),
      onOpenLogs: switch (widget.logs) {
        // Pemberitahuannya bisa ditekan setelah tampilan ini dilepas.
        final logs? => (t, o) {
          if (!mounted) return;
          unawaited(logs.open(context, t, o));
        },
        null => null,
      },
      actions: [
        if (widget.logs case final logs? when LogSession.supports(d.entry.type))
          LogButton(
            launcher: logs,
            type: d.entry.type,
            object: o,
            deleted: d.deleted,
          ),
        if (widget.shells case final shells? when isPodType(d.entry.type))
          ShellButton(
            launcher: shells,
            pod: o,
            onOpen: () => unawaited(shells.open(context, o)),
            deleted: d.deleted,
          ),
        if (widget.shells case final shells?
            when isPodType(d.entry.type) && shells.runner != null)
          DebugButton(
            key: const Key('kube.detail.debug'),
            launcher: shells,
            pod: o,
            deleted: d.deleted,
          ),
        if (widget.forwards case final forwards?
            when ForwardTarget.supports(d.entry.type))
          ForwardButton(
            launcher: forwards,
            type: d.entry.type,
            object: o,
            onOpen: () => unawaited(forwards.open(context, d.entry.type, o)),
            deleted: d.deleted,
          ),
      ],
    );
  }

  // --- Izin ----------------------------------------------------------------

  List<String?> get _targets {
    final ns = _ns;
    if (ns == null || ns.isEmpty) return const [null];
    return ns.toList()..sort();
  }

  void _checkPermissions() {
    final client = _session.client;
    if (client == null) return;
    final perm = _perm ??= ListPermissions(
      (type, ns) => client.can('list', type, namespace: ns),
      onChanged: () {
        if (mounted) setState(() {});
      },
    )..paused = !_visible;
    final targets = _targets;
    perm.request([
      for (final s in _nav)
        for (final e in s.entries)
          for (final ns in e.type.namespaced ? targets : const <String?>[null])
            (e.type, ns),
    ]);
  }

  void _dropPermissions() {
    _perm?.dispose();
    _perm = null;
  }

  /// Alasan entri navigasi nonaktif, atau null bila boleh dibuka.
  String? _deniedReason(NavEntry e) {
    final t = e.type;
    if (!t.namespaced) {
      return _perm?.denied(t, null) ?? false
          ? 'Tidak ada izin list ${t.plural} di tingkat cluster'
          : null;
    }
    final targets = _targets;
    if (!targets.every((ns) => _perm?.denied(t, ns) ?? false)) return null;
    final where = targets.first == null
        ? 'di semua namespace'
        : 'di ${targets.join(', ')}';
    return 'Tidak ada izin list ${t.plural} $where';
  }

  // --- Keyboard ------------------------------------------------------------

  /// Sedang mengetik di kolom teks mana pun (termasuk saringan).
  bool get _typing => _editing != null;

  EditableTextState? get _editing {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx is StatefulElement && ctx.state is EditableTextState) {
      return ctx.state as EditableTextState;
    }
    return ctx?.findAncestorStateOfType<EditableTextState>();
  }

  bool _onKey(KeyEvent e) {
    if (e is! KeyDownEvent) return false;
    if (!mounted || !_visible) return false;
    // Papan ketik milik isi dock (mis. "/" dan Esc di shell), atau tabelnya
    // sedang tertutup dock.
    final dock = widget.dock;
    if (dock != null && (dock.hasFocus || dock.maximized)) return false;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    // Laci (mis. pengaturan) terbuka di atas tab ini: tombolnya milik laci.
    final scaffold = Scaffold.maybeOf(context);
    if (scaffold != null &&
        (scaffold.isEndDrawerOpen || scaffold.isDrawerOpen)) {
      return false;
    }
    final kb = HardwareKeyboard.instance;
    if (kb.isMetaPressed || kb.isControlPressed || kb.isAltPressed) {
      return false;
    }
    if (e.logicalKey == LogicalKeyboardKey.escape) {
      if (_detail == null) return false;
      // Esc di kolom berisi teks mengosongkan kolomnya dulu.
      final text = _editing?.textEditingValue.text;
      if (text != null && text.isNotEmpty) return false;
      _closeDetail();
      return true;
    }
    if (e.logicalKey != LogicalKeyboardKey.slash) return false;
    if (_store == null || _covered || _typing) return false;
    _filterFocus.requestFocus();
    _filter.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _filter.text.length,
    );
    return true;
  }

  // --- Tampilan ------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final level = widget.settings.protection;
    final prod = level == ProtectionLevel.production;
    widget.kubectl?.selected = _ns; // juga dipakai palet
    final banner =
        ProtectionBanner.needed(
          level,
          globalReadOnly: widget.globalReadOnly,
          serverChanged: widget.settings.serverChanged,
        )
        ? ProtectionBanner(
            level: level,
            contextName: _session.context.name,
            globalReadOnly: widget.globalReadOnly,
            suggested: prod && !widget.settings.protectionConfirmed,
            serverChanged: widget.settings.serverChanged,
            ignoredApiAddress:
                widget.settings.serverChanged &&
                widget.settings.sshHostId != null &&
                widget.settings.apiServerViaBastion != null,
            onOpenSettings: widget.onOpenSettings,
          )
        : null;
    return Container(
      key: const Key('kube.frame'),
      color: AppTheme.bg,
      foregroundDecoration: prod
          ? BoxDecoration(border: Border.all(color: AppTheme.danger, width: 2))
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ?banner,
          ?_insecure(),
          Expanded(
            child: switch (widget.dock) {
              null => _content(),
              final dock => ClusterDock(
                controller: dock,
                mainFocus: _tableFocus,
                child: _content(),
              ),
            },
          ),
        ],
      ),
    );
  }

  /// Koneksi yang bisa disadap. Selalu tampil, tidak hanya di kartu beranda:
  /// di tab inilah data dan token lewat.
  Widget? _insecure() {
    final c = _session.context.cluster;
    final text = isUnencrypted(c)
        ? 'Koneksi http:// tanpa enkripsi: token login dan data cluster '
              'terkirim terbuka dan bisa dibaca di jaringan.'
        : c.insecureSkipTlsVerify
        ? 'Sertifikat server tidak diverifikasi '
              '(insecure-skip-tls-verify): server palsu tidak akan ketahuan, '
              'termasuk yang mencuri token.'
        : null;
    if (text == null) return null;
    return _Notice(
      key: const Key('kube.insecure'),
      icon: Icons.no_encryption_gmailerrorred_outlined,
      color: AppTheme.warning,
      text: text,
      tooltip: text,
    );
  }

  Widget _content() {
    final s = _session;
    if (s.failure != null) return _connectFailed(s.failure!);
    if (!s.connected) {
      return HandshakeLoading(
        progress: s.progress,
        title: s.lost == null
            ? 'Menyambungkan ke ${s.context.name}…'
            : 'Menyambungkan ulang ke ${s.context.name}…',
        action: s.autoConnecting
            ? OutlinedButton.icon(
                key: const Key('kube.reconnectNow'),
                onPressed: _reconnect,
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppTheme.textPrimary,
                  side: BorderSide(color: AppTheme.border),
                ),
                icon: const Icon(Icons.refresh_rounded, size: 15),
                label: const Text('Sambungkan ulang'),
              )
            : null,
      );
    }
    if (_nav.isEmpty && _discovery != null) {
      return PanelMessage(
        icon: Icons.inventory_2_outlined,
        title: 'Tidak ada jenis resource yang bisa ditampilkan',
        message:
            'API server tidak mengumumkan jenis resource yang bisa di-list '
            'oleh akun ini.',
      );
    }
    final browser = LayoutBuilder(
      builder: (context, c) => Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Jendela sempit: navigasi lebih ramping agar tabel tetap lega.
          _navPane(
            width: c.maxWidth < 600
                ? 152
                : c.maxWidth < 760
                ? 168
                : 212,
          ),
          Expanded(child: _main()),
        ],
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [..._sessionNotices(), Expanded(child: browser)],
    );
  }

  /// Keadaan yang berlaku untuk seluruh tab, bukan satu daftar.
  List<Widget> _sessionNotices() {
    final notice = _session.notice;
    final trouble = _session.trouble;
    return [
      if (notice != null)
        _Notice(
          key: const Key('kube.notice'),
          icon: Icons.link_off_rounded,
          color: AppTheme.warning,
          text: 'Tidak disambungkan ulang: ${notice.full}',
          tooltip: notice.full,
          actionLabel: 'Tutup',
          onAction: _session.dismissNotice,
        ),
      if (trouble != null && trouble.kind == KubeFailureKind.auth)
        _Notice(
          key: const Key('kube.trouble'),
          icon: Icons.key_off_outlined,
          color: AppTheme.danger,
          text: trouble.full,
          tooltip: trouble.full,
          actionLabel: 'Sambungkan ulang',
          onAction: _reconnect,
        ),
    ];
  }

  void _reconnect() => unawaited(_session.reconnect());

  void _retryStore(ResourceStore store, KubeFailure? failure) {
    if (!_session.userRetry(failure)) unawaited(store.retry());
  }

  /// Kapan (dan apakah) tab ini menyambung lagi sendiri.
  String? get _autoRetryText {
    final s = _session;
    if (s.lost == null) return null;
    final at = s.reconnectAt?.toLocal();
    if (at == null) return 'Percobaan menyambung otomatis dihentikan.';
    return 'Menyambung lagi otomatis pukul ${_hhmm(at)}:'
        '${at.second.toString().padLeft(2, '0')} '
        '(percobaan ${s.reconnectAttempt} dari ${s.reconnectDelays.length}).';
  }

  Widget _connectFailed(KubeFailure f) {
    final lost = _session.lost != null;
    final auto = _autoRetryText;
    return Container(
      color: AppTheme.bg,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(24),
      // Area pendek (mis. di atas dock): digulir, bukan meluber.
      child: SingleChildScrollView(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: AppTheme.danger.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(AppTheme.rMd),
                    ),
                    child: Icon(
                      Icons.link_off_rounded,
                      size: 18,
                      color: AppTheme.danger,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Text(
                      lost
                          ? 'Koneksi ke ${_session.context.name} terputus'
                          : 'Gagal tersambung ke ${_session.context.name}',
                      style: TextStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              if (_session.progress.steps.isNotEmpty) ...[
                HandshakeStepper(
                  progress: _session.progress,
                  showFailureDetail: false,
                ),
                const SizedBox(height: 14),
              ],
              Text(
                f.message,
                style: TextStyle(color: AppTheme.textPrimary, fontSize: 13),
              ),
              if (f.hint != null) ...[
                const SizedBox(height: 6),
                Text(
                  f.hint!,
                  style: TextStyle(color: AppTheme.textMuted, fontSize: 12.5),
                ),
              ],
              if (auto != null) ...[
                const SizedBox(height: 10),
                Text(
                  auto,
                  key: const Key('kube.autoRetry'),
                  style: TextStyle(color: AppTheme.textPrimary, fontSize: 12.5),
                ),
              ],
              const SizedBox(height: 18),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (f.certificate case final cert?
                      when cert.pinnable && widget.onTrustCertificate != null)
                    FilledButton.icon(
                      key: const Key('kube.reviewCertificate'),
                      onPressed: () => widget.onTrustCertificate!(cert),
                      style: FilledButton.styleFrom(
                        backgroundColor: AppTheme.accent,
                        foregroundColor: AppTheme.onAccent,
                      ),
                      icon: const Icon(Icons.verified_user_outlined, size: 15),
                      label: const Text('Tinjau sertifikat…'),
                    ),
                  OutlinedButton.icon(
                    onPressed: _reconnect,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppTheme.textPrimary,
                      side: BorderSide(color: AppTheme.border),
                    ),
                    icon: const Icon(Icons.refresh_rounded, size: 15),
                    label: Text(lost ? 'Sambungkan ulang' : 'Coba lagi'),
                  ),
                  if (widget.onOpenSettings != null)
                    TextButton.icon(
                      onPressed: widget.onOpenSettings,
                      style: TextButton.styleFrom(
                        foregroundColor: AppTheme.textMuted,
                      ),
                      icon: const Icon(Icons.tune_rounded, size: 15),
                      label: const Text('Pengaturan cluster'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  // --- Navigasi kiri -------------------------------------------------------

  Widget _navPane({required double width}) {
    final version = _session.version?.gitVersion;
    final server = kubeServerLabel(_session.context.cluster.server);
    return Container(
      width: width,
      decoration: BoxDecoration(
        color: AppTheme.surface,
        border: Border(right: BorderSide(color: AppTheme.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 14, 12, 10),
            child: Row(
              children: [
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: AppTheme.accentSoft,
                    borderRadius: BorderRadius.circular(AppTheme.rSm),
                  ),
                  child: Icon(
                    Icons.hub_outlined,
                    size: 15,
                    color: AppTheme.accent,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _session.context.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppTheme.textPrimary,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      // Ke mana tab ini NYATANYA tersambung (kubeconfig bisa
                      // sudah berubah sejak tab dibuka).
                      Tooltip(
                        message: 'Server: $server',
                        child: ServerText(
                          server,
                          key: const Key('kube.header.server'),
                          style: TextStyle(
                            color: AppTheme.textMuted,
                            fontSize: 11,
                          ),
                        ),
                      ),
                      if (version != null && version.isNotEmpty)
                        Text(
                          'Kubernetes $version',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: AppTheme.textFaint,
                            fontSize: 11,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: AppTheme.border),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 12),
              children: [
                _NavItem(
                  key: const Key('kube.nav.overview'),
                  label: 'Ringkasan',
                  selected: _overview,
                  onTap: _selectOverview,
                ),
                for (final s in _nav) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 12, 8, 5),
                    child: SectionLabel(s.title),
                  ),
                  for (final e in s.entries)
                    _NavItem(
                      key: Key('kube.nav.${e.type.group}/${e.type.plural}'),
                      label: e.label,
                      subtitle: e.group,
                      selected: !_overview && _selected?.type == e.type,
                      deniedReason: _deniedReason(e),
                      onTap: () => _select(e),
                    ),
                ],
                ..._unavailableApis(),
              ],
            ),
          ),
          Divider(height: 1, color: AppTheme.border),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 5, 8, 6),
            child: Tooltip(
              message:
                  'Baca ulang kubeconfig dan sambungkan dari awal (login, '
                  'jenis resource, namespace, izin)',
              child: _NavItem(
                key: const Key('kube.reconnect'),
                label: 'Sambungkan ulang',
                icon: Icons.sync_rounded,
                selected: false,
                onTap: _reconnect,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Grup API yang diumumkan server tetapi tidak bisa dimuat: jenis
  /// resource-nya tidak ada di navigasi.
  List<Widget> _unavailableApis() {
    final all = _discovery?.unavailable ?? const <String>[];
    if (all.isEmpty) return const [];
    const max = 6;
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(8, 12, 8, 5),
        child: SectionLabel('API tidak tersedia'),
      ),
      Tooltip(
        key: const Key('kube.unavailable'),
        message:
            'Server mengumumkan API ini, tetapi isinya tidak bisa dimuat '
            '(mis. layanannya mati), jadi jenis resource-nya tidak ada di '
            'daftar. "Sambungkan ulang" memeriksanya lagi.\n\n'
            '${all.take(40).join('\n')}'
            '${all.length > 40 ? '\n+${all.length - 40} lainnya' : ''}',
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final a in [
                ...all.take(max),
                if (all.length > max) '+${all.length - max} lainnya',
              ])
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    a,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: AppTheme.textMuted, fontSize: 11.5),
                  ),
                ),
            ],
          ),
        ),
      ),
    ];
  }

  // --- Area utama ----------------------------------------------------------

  Widget _main() {
    final entry = _selected;
    final store = _store;
    final ns = _ns;
    if (_overview && ns != null) {
      return ClusterOverview(
        session: _session,
        controller: _overviewData ??= OverviewController(_session),
        namespaces: ns,
        scope: _namespacePicker(),
        action: _kubectlButton(),
        onOpen: (ref) => _navigate(ref, overviewNs: ns),
      );
    }
    if (entry == null || store == null || ns == null) {
      return Center(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: AppTheme.accent,
          ),
        ),
      );
    }
    final base = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _toolbar(entry, store),
        ..._notices(store),
        Expanded(child: _body(entry, store)),
      ],
    );
    final d = _detail;
    return LayoutBuilder(
      builder: (context, c) {
        final w = c.maxWidth;
        final side = w >= kDetailSideMinWidth;
        final panel = side ? (w * 0.42).clamp(400.0, 620.0) : w;
        final covered = _covered = d != null && !side;
        // Susunan tetap sama dengan/tanpa panel, agar tabel mempertahankan
        // gulir dan urutannya.
        return Stack(
          children: [
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              right: d != null && side ? panel : 0,
              child: Offstage(
                offstage: covered,
                child: ExcludeFocus(excluding: covered, child: base),
              ),
            ),
            if (d != null)
              Positioned(
                top: 0,
                right: 0,
                bottom: 0,
                width: panel,
                child: _detailPanel(d),
              ),
          ],
        );
      },
    );
  }

  Widget _namespacePicker() => NamespacePicker(
    namespaces: _session.namespaces,
    selected: _ns!,
    canListAll: _canListAll,
    allDeniedReason: _canListAll
        ? null
        : 'Tidak ada izin melihat semua namespace',
    onChanged: _setNamespaces,
  );

  Widget? _kubectlButton() => switch (widget.kubectl) {
    final kubectl? => KubectlButton(launcher: kubectl),
    _ => null,
  };

  /// Lebar tombol segarkan di judul toolbar (ikon 16 + bantalan).
  static const _refreshWidth = 32.0;

  /// Ruang paling sempit untuk nama jenis di judul toolbar satu baris.
  static const _minTitleWidth = 90.0;

  /// Sisa judul (beberapa huruf dan elipsis) sebelum jumlah dan status
  /// pantauan diringkas.
  static const _stubTitleWidth = 12.0;

  Widget _toolbar(NavEntry entry, ResourceStore store) {
    final type = entry.type;
    final count = '${store.items.length} ${type.plural}';
    const countStyle = TextStyle(fontSize: 12);
    final live = _LiveChip.describe(store);
    // Lebar alami bagian kanan judul (jumlah, status pantauan, tombol
    // segarkan), diukur dengan gaya yang sama dengan yang digambar: dipakai
    // untuk memilih susunan yang muat tanpa luber.
    double textWidth(String text, TextStyle style) {
      final p = TextPainter(
        text: TextSpan(
          text: text,
          style: DefaultTextStyle.of(context).style.merge(style),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        textScaler: MediaQuery.textScalerOf(context),
      )..layout();
      final w = p.width;
      p.dispose();
      return w;
    }

    final countTail = 10 + textWidth(count, countStyle) + 12;
    final refresh = store.polled ? _refreshWidth : 0;
    // Dengan label status saat ini: penentu kapan jumlah dan status
    // diringkas (tinggi toolbar tidak berubah karenanya).
    final tail =
        countTail +
        _LiveChip.leadWidth(store) +
        textWidth(live.label, _LiveChip.labelStyle) +
        refresh;
    // Dengan label status terlebar yang bisa tampil untuk jenis ini: penentu
    // satu atau dua baris, supaya pergantian "Memuat…" tiap muat ulang tidak
    // membuat toolbar (dan tabel di bawahnya) melompat.
    final widestTail =
        countTail +
        _LiveChip.maxLeadWidth +
        _LiveChip.labels(store)
            .map((l) => textWidth(l, _LiveChip.labelStyle))
            .reduce(math.max) +
        refresh;
    // Lebar tombol Terminal: bantalan, ikon dan jarak tetap, labelnya diukur
    // (ikut skala teks), ditambah sedikit cadangan untuk garis tepinya.
    final terminalWidth =
        KubectlButton.chromeWidth +
        textWidth(KubectlButton.label, KubectlButton.labelStyle) +
        2;
    // Judul satu baris boleh dipotong, tetapi tidak lebih sempit dari ini.
    final title = math.min(
      textWidth(
        entry.label,
        const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
      ),
      _minTitleWidth,
    );
    // [compact]: ruangnya kurang untuk semuanya; jumlah dipotong dan status
    // pantauan tinggal titiknya (labelnya tetap di tooltip).
    Widget heading({required bool compact}) => Row(
      children: [
        Flexible(
          child: Text(
            entry.label,
            key: const Key('kube.title'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: AppTheme.textPrimary,
              fontSize: 15,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        const SizedBox(width: 10),
        if (compact)
          Flexible(
            child: Text(
              count,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: countStyle.copyWith(color: AppTheme.textMuted),
            ),
          )
        else
          Text(
            count,
            maxLines: 1,
            style: countStyle.copyWith(color: AppTheme.textMuted),
          ),
        const SizedBox(width: 12),
        _LiveChip(store: store, compact: compact),
        if (store.polled)
          GhostIconButton(
            key: const Key('kube.refresh'),
            icon: Icons.refresh_rounded,
            tooltip: 'Segarkan daftar',
            size: 16,
            busy: store.loading,
            onTap: () => _retryStore(store, store.failure),
          ),
      ],
    );
    final scope = type.namespaced
        ? _namespacePicker()
        : Tooltip(
            message: 'Tipe ini tidak ber-namespace',
            child: Pill(
              'tingkat cluster',
              color: AppTheme.textMuted,
              icon: Icons.public_rounded,
            ),
          );
    final terminal = _kubectlButton();
    SearchField filter(String hint) => SearchField(
      key: const Key('kube.filter'),
      hint: hint,
      controller: _filter,
      focusNode: _filterFocus,
      onChanged: (v) => setState(() => _query = v),
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      child: LayoutBuilder(
        builder: (context, c) {
          final filterWidth = terminal == null || c.maxWidth >= 900
              ? 240.0
              : 170.0;
          // Bagian kanan satu baris, dengan lebar terbesarnya (pemilih
          // namespace paling lebar 220).
          final right =
              10 +
              220 +
              10 +
              (terminal == null ? 0 : terminalWidth + 10) +
              filterWidth;
          // Sempit, atau judul tidak muat di samping pemilih dan saringan:
          // dua baris (judul, lalu namespace + saringan).
          if (c.maxWidth < (terminal == null ? 640 : 740) ||
              c.maxWidth - right < widestTail + title) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  height: 32,
                  // Di sini judul boleh menyusut sampai beberapa huruf
                  // dulu; baru bila itu pun tidak cukup, jumlah dan status
                  // diringkas.
                  child: heading(
                    compact: c.maxWidth < tail + _stubTitleWidth,
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Flexible(child: scope),
                    const SizedBox(width: 8),
                    if (terminal != null) ...[
                      terminal,
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: filter(
                        terminal == null ? 'Saring…   ( / )' : 'Saring…',
                      ),
                    ),
                  ],
                ),
              ],
            );
          }
          return SizedBox(
            height: 36,
            child: Row(
              children: [
                Expanded(child: heading(compact: false)),
                const SizedBox(width: 10),
                // Lebar pemilih sudah dibatasi sendiri (maks 220).
                scope,
                const SizedBox(width: 10),
                if (terminal != null) ...[
                  terminal,
                  const SizedBox(width: 10),
                ],
                SizedBox(
                  width: filterWidth,
                  child: filter('Saring…   ( / )'),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  List<Widget> _notices(ResourceStore store) {
    final items = store.items;
    final failures = store.failures;
    // Tanpa objek + galat: ditampilkan penuh di badan (bukan pita).
    if (items.isEmpty && failures.isNotEmpty) return const [];
    final out = <Widget>[];
    final since = store.staleSince;
    if (since != null && !store.live) {
      out.add(
        _Notice(
          icon: Icons.schedule_rounded,
          color: AppTheme.warning,
          text:
              'Data mungkin usang sejak ${_hhmm(since)} — pantauan terputus; '
              'menyambung ulang otomatis. Baris yang tampil adalah data '
              'terakhir yang diketahui.',
          actionLabel: 'Sambungkan ulang',
          onAction: _reconnect,
        ),
      );
    }
    final rejected = _session.trouble?.kind == KubeFailureKind.auth;
    for (final e in failures.entries) {
      final f = e.value;
      // Sudah dikatakan pita tab (_sessionNotices).
      if (rejected && f.kind == KubeFailureKind.auth) continue;
      out.add(
        _Notice(
          icon: Icons.error_outline_rounded,
          color: AppTheme.danger,
          text: e.key == null
              ? f.full
              : 'ns ${e.key}: tidak bisa dipantau — ${f.message}',
          tooltip: f.full,
          actionLabel: 'Coba lagi',
          onAction: () => _retryStore(store, f),
        ),
      );
    }
    return out;
  }

  Widget _body(NavEntry entry, ResourceStore store) {
    final items = store.items;
    final type = entry.type;
    if (items.isEmpty) {
      final failures = store.failures;
      if (failures.isNotEmpty) {
        final first = failures.entries.first;
        final f = first.value;
        return PanelMessage(
          icon: f.kind == KubeFailureKind.forbidden
              ? Icons.lock_outline_rounded
              : Icons.error_outline_rounded,
          iconColor: AppTheme.danger,
          title: 'Gagal memuat ${entry.label}',
          message: failures.length > 1 || first.key != null
              ? [
                  for (final e in failures.entries)
                    e.key == null
                        ? e.value.full
                        : 'ns ${e.key}: ${e.value.full}',
                ].join('\n')
              : f.full,
          actionLabel: 'Coba lagi',
          onAction: () => _retryStore(store, f),
        );
      }
      if (store.loading || !store.complete) {
        return Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: AppTheme.accent,
                ),
              ),
              const SizedBox(width: 10),
              Text(
                'Memuat ${type.plural}…',
                style: TextStyle(color: AppTheme.textMuted, fontSize: 13),
              ),
            ],
          ),
        );
      }
      final ns = _ns!;
      final where = !type.namespaced
          ? 'di cluster ini'
          : ns.isEmpty
          ? 'di semua namespace'
          : 'di namespace ${(ns.toList()..sort()).join(', ')}';
      return PanelMessage(
        icon: Icons.inbox_outlined,
        message: 'Tidak ada ${type.plural} $where.',
      );
    }
    final failed = store.failures;
    return ResourceTable(
      key: _tableKey,
      type: type,
      items: items,
      query: _query,
      staleAll:
          failed.containsKey(null) ||
          (store.staleSince != null && !store.live && failed.isEmpty),
      staleNamespaces: failed.keys.toSet(),
      selectedKey: _selectedKey,
      onHighlight: (key) => setState(() => _selectedKey = key),
      onSelect: _openDetail,
      onLog: switch (widget.logs) {
        final logs? when LogSession.supports(type) =>
          (o) => unawaited(logs.open(context, type, o)),
        _ => null,
      },
      onShell: switch (widget.shells) {
        final shells? when isPodType(type) =>
          (o) => unawaited(shells.open(context, o)),
        _ => null,
      },
      onForward: switch (widget.forwards) {
        final forwards? when ForwardTarget.supports(type) =>
          (o) => unawaited(forwards.open(context, type, o)),
        _ => null,
      },
      onEdit: switch (widget.runner) {
        final runner? => (o) => unawaited(
          openYamlEditorChecked(
            context,
            runner: runner,
            session: _session,
            type: type,
            object: o,
          ),
        ),
        _ => null,
      },
      onDelete: switch (widget.runner) {
        final runner? when deleteOffered(type) => (o) => unawaited(
          runDelete(
            context,
            runner: runner,
            session: _session,
            type: type,
            object: o,
            checkFirst: true,
            onRefreshed: (latest) {
              final d = _detail;
              if (d != null && d.key == objectKey(o) && d.entry.type == type) {
                _refreshed(d, latest);
              }
            },
          ),
        ),
        _ => null,
      },
      focusNode: _tableFocus,
    );
  }
}

/// Indikator kecil keadaan data: langsung / memuat / usang.
class _LiveChip extends StatelessWidget {
  const _LiveChip({required this.store, this.compact = false});
  final ResourceStore store;

  /// Hanya titik status; labelnya di tooltip.
  final bool compact;

  static const labelStyle = TextStyle(
    fontSize: 11.5,
    fontWeight: FontWeight.w600,
  );

  /// Lebar titik (atau putaran saat memuat) dan jaraknya ke label.
  static double leadWidth(ResourceStore store) =>
      (store.loading ? 10.0 : 7.0) + 6;

  /// [leadWidth] terlebar (putaran saat memuat).
  static const maxLeadWidth = 10.0 + 6;

  /// Semua label yang bisa ditampilkan [describe] untuk mode [store]
  /// (dipantau langsung atau dimuat ulang berkala).
  static List<String> labels(ResourceStore store) => [
    'Memuat…',
    if (store.polled) 'Tidak dipantau langsung',
    'Langsung',
    'Gagal',
    'Sebagian',
    'Usang',
    'Menunggu',
  ];

  static ({Color color, String label, String tip, bool loading}) describe(
    ResourceStore store,
  ) {
    final Color color;
    final String label;
    final String tip;
    if (store.loading) {
      color = AppTheme.textMuted;
      label = 'Memuat…';
      tip = 'Daftar sedang diambil bertahap';
    } else if (store.polled && store.failures.isEmpty) {
      final at = store.listedAt;
      color = AppTheme.textMuted;
      label = 'Tidak dipantau langsung';
      tip =
          'Jenis ini tidak bisa dipantau langsung; daftarnya dimuat ulang '
          'tiap ${store.pollInterval.inSeconds} detik.'
          '${at == null ? '' : ' Terakhir: ${_hhmm(at)}.'}';
    } else if (store.live) {
      color = AppTheme.success;
      label = 'Langsung';
      tip = 'Perubahan di cluster langsung tampil';
    } else if (store.failures.isNotEmpty) {
      color = AppTheme.danger;
      label = store.items.isEmpty ? 'Gagal' : 'Sebagian';
      tip = 'Sebagian data tidak bisa dipantau';
    } else if (store.staleSince != null) {
      color = AppTheme.warning;
      label = 'Usang';
      tip = 'Pantauan terputus; menyambung ulang';
    } else {
      color = AppTheme.textFaint;
      label = 'Menunggu';
      tip = 'Belum dipantau';
    }
    return (color: color, label: label, tip: tip, loading: store.loading);
  }

  @override
  Widget build(BuildContext context) {
    final (:color, :label, :tip, :loading) = describe(store);
    return Tooltip(
      message: compact ? '$label: $tip' : tip,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (loading)
            SizedBox(
              width: 10,
              height: 10,
              child: CircularProgressIndicator(strokeWidth: 1.5, color: color),
            )
          else
            StatusDot(color, size: 7),
          if (!compact) ...[
            const SizedBox(width: 6),
            Text(label, style: labelStyle.copyWith(color: color)),
          ],
        ],
      ),
    );
  }
}

/// Satu baris pemberitahuan di atas tabel.
class _Notice extends StatelessWidget {
  const _Notice({
    super.key,
    required this.icon,
    required this.color,
    required this.text,
    this.tooltip,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final Color color;
  final String text;
  final String? tooltip;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final row = Container(
      constraints: const BoxConstraints(minHeight: 34),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        border: Border(bottom: BorderSide(color: color.withValues(alpha: 0.3))),
      ),
      child: Row(
        children: [
          Icon(icon, size: 15, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: AppTheme.textPrimary, fontSize: 12),
            ),
          ),
          if (onAction != null)
            KubeInlineButton(
              label: actionLabel ?? 'Coba lagi',
              color: color,
              onTap: onAction!,
            ),
        ],
      ),
    );
    final tip = tooltip;
    return tip == null ? row : Tooltip(message: tip, child: row);
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.subtitle,
    this.deniedReason,
    this.icon,
  });

  final String label;
  final IconData? icon;
  final String? subtitle;
  final bool selected;
  final String? deniedReason;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final denied = deniedReason != null;
    final color = denied
        ? AppTheme.textFaint
        : selected
        ? AppTheme.accent
        : AppTheme.textPrimary;
    final item = Material(
      color: selected ? AppTheme.accentSoft : Colors.transparent,
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      child: InkWell(
        onTap: denied ? null : onTap,
        mouseCursor: denied
            ? SystemMouseCursors.forbidden
            : SystemMouseCursors.click,
        borderRadius: BorderRadius.circular(AppTheme.rSm),
        child: Container(
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          alignment: Alignment.centerLeft,
          child: Row(
            children: [
              if (icon != null) ...[
                Icon(icon, size: 14, color: AppTheme.textMuted),
                const SizedBox(width: 7),
              ],
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: color,
                    fontSize: 12.5,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
              if (denied) ...[
                const SizedBox(width: 6),
                Icon(
                  Icons.lock_outline_rounded,
                  size: 12,
                  color: AppTheme.textFaint,
                ),
              ],
            ],
          ),
        ),
      ),
    );
    if (denied) return Tooltip(message: deniedReason!, child: item);
    if (subtitle != null) return Tooltip(message: subtitle!, child: item);
    return item;
  }
}
