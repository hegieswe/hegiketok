// Sesi satu konteks Kubernetes untuk satu tab cluster: menyambung (langsung,
// lewat proxy, atau lewat jump host SSH), melaporkan progres dengan langkah
// yang sama seperti jabat tangan SSH (`HandshakeStepper`), mendeteksi
// namespace yang boleh dilihat (termasuk Project OpenShift), dan memiliki
// semua [ResourceStore] milik tab itu.
//
// Bebas Riverpod: pembuka SSH diberikan sebagai callback (`openSsh`).
// Tidak ada aktivitas jaringan sebelum [ClusterSession.connect].
//
// Siapa boleh memicu apa (selebihnya tidak boleh):
// - Pengguna — membuka tab ([connect]), "Sambungkan ulang"/"Coba lagi"
//   ([reconnect], [userRetry]): membaca ulang kubeconfig, menjalankan plugin
//   login walau tadi gagal, dan menyambung dari awal.
// - Otomatis — hanya setelah terowongan SSH dari koneksi yang tadinya hidup
//   putus: menyambung ulang ke konteks YANG SAMA dengan jeda yang makin lama
//   dan jumlah terbatas. Tidak membaca ulang kubeconfig, tidak mengulang
//   plugin yang gagal, dan berhenti pada kegagalan selain "tak terjangkau".
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../session/link_state.dart';
import '../ssh/connection_progress.dart';
import '../ssh/ssh_attempt.dart';
import '../ssh/ssh_connector.dart';
import '../ssh/ssh_errors.dart';
import 'cluster_settings.dart';
import 'kube_client.dart';
import 'kube_credentials.dart';
import 'kube_errors.dart';
import 'kube_transport.dart';
import 'kubeconfig.dart';
import 'resource_store.dart';
import 'shell_env.dart';

/// Membuka koneksi SSH ke host tersimpan [hostId] (dipakai sebagai bastion).
/// [attempt] wajib diteruskan ke `connectSsh`: batas waktu, pembatalan, dan
/// larangan dialog untuk percobaan otomatis.
typedef OpenSsh =
    Future<SshConnection> Function(String hostId, SshAttempt attempt);

/// (host, port) dari isian "alamat API server lewat bastion": `host:port`,
/// `host` (port [defaultPort]), `[ipv6]:port`, IPv6 polos, atau URL
/// `https://host:port/`. null bila tidak valid.
(String, int)? parseHostPort(String raw, {int defaultPort = 443}) {
  var s = raw.trim();
  if (s.isEmpty) return null;
  if (s.contains('://')) {
    final u = Uri.tryParse(s);
    if (u == null || u.host.isEmpty) return null;
    final port = u.hasPort
        ? u.port
        : switch (u.scheme) {
            'http' => 80,
            _ => defaultPort,
          };
    return (u.host, port);
  }
  while (s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  String host;
  String? port;
  if (s.startsWith('[')) {
    final close = s.indexOf(']');
    if (close < 0) return null;
    host = s.substring(1, close);
    final rest = s.substring(close + 1);
    if (rest.isNotEmpty) {
      if (!rest.startsWith(':')) return null;
      port = rest.substring(1);
    }
  } else if (':'.allMatches(s).length > 1) {
    // IPv6 tanpa kurung: tidak ada port.
    host = s;
  } else {
    final i = s.indexOf(':');
    host = i < 0 ? s : s.substring(0, i);
    port = i < 0 ? null : s.substring(i + 1);
  }
  if (host.isEmpty || host.contains(RegExp(r'[\s/]'))) return null;
  if (port == null) return (host, defaultPort);
  final p = int.tryParse(port);
  if (p == null || p < 1 || p > 65535) return null;
  return (host, p);
}

/// Pengguna menyambungkan ulang: kembalikan isi terbaru konteks yang lama
/// (kubeconfig dibaca ulang), null bila pengguna membatalkan (mis. servernya
/// berubah dan tidak disetujui), atau lempar [KubeFailure] bila tidak ada.
typedef RefreshContext = Future<KubeContext?> Function(KubeContext old);

/// Jeda sebelum tiap percobaan sambung ulang otomatis (terbatas sebanyak ini).
const kReconnectDelays = [
  Duration(seconds: 2),
  Duration(seconds: 5),
  Duration(seconds: 10),
  Duration(seconds: 20),
  Duration(seconds: 40),
  Duration(seconds: 60),
  Duration(seconds: 60),
  Duration(seconds: 60),
];

/// Langkah progres (label tampil di `HandshakeStepper`).
const kStepCredentials = 'Kredensial';
const kStepApiServer = 'Menghubungi API server';
const kStepDiscovery = 'Membaca jenis resource';
String stepTunnel(String host) => 'Terowongan SSH lewat $host';

const _namespacesType = KubeResourceType(
  group: '',
  version: 'v1',
  kind: 'Namespace',
  plural: 'namespaces',
  namespaced: false,
  verbs: ['list', 'watch', 'get'],
);

const _projectsType = KubeResourceType(
  group: 'project.openshift.io',
  version: 'v1',
  kind: 'Project',
  plural: 'projects',
  namespaced: false,
  verbs: ['list', 'watch', 'get'],
);

/// Kegagalan internal yang sudah diterjemahkan, menandai langkah mana gagal.
class _StepFailed implements Exception {
  _StepFailed(this.failure);
  final KubeFailure failure;
}

/// Percobaan connect dibatalkan (sesi dibuang / connect baru dimulai).
class _Superseded implements Exception {}

class ClusterSession extends ChangeNotifier {
  ClusterSession(
    KubeContext context,
    ClusterSettings settings, {
    this._currentSettings,
    this._refreshContext,
    required this.openSsh,
    this.hostLabel,
    KubeCredentialProvider? credentials,
    KubeCredentialProvider Function(KubeUser user)? createCredentials,
    Future<Map<String, String>> Function()? environment,
    RawDialer Function(KubeCluster cluster, Map<String, String> env)? dialer,
    Future<RawDialer> Function(SshConnection conn)? tunnelDialer,
    this.reconnectDelays = kReconnectDelays,
    this.stableAfter = const Duration(minutes: 1),
    Future<void> Function(SshConnection conn)? pingTunnel,
    this.tunnelPingInterval = const Duration(seconds: 30),
    this.tunnelPingTimeout = const Duration(seconds: 40),
    this.unattendedSshLimit = kUnattendedSshLimit,
    this.sshPhaseLimit = kSshPhaseLimit,
  }) : _context = context,
       _settings = settings,
       _environment = environment ?? loginShellEnvironment,
       _dialer = dialer ?? dialerFor,
       _tunnelDialer = tunnelDialer ?? sshTunnelDialer,
       _pingTunnel = pingTunnel ?? ((c) => c.client.ping()) {
    _createCredentials =
        createCredentials ??
        (u) => KubeCredentialProvider(u, env: _environment);
    _credentials = credentials ?? _createCredentials(context.user);
  }

  /// Konteks yang dipakai. Hanya berganti lewat [reconnect]/[connectTo].
  KubeContext get context => _context;
  KubeContext _context;
  final RefreshContext? _refreshContext;

  /// Pengaturan yang dipakai percobaan connect terakhir. Dibaca ulang lewat
  /// `currentSettings` di setiap [connect], sehingga "Coba lagi" memakai
  /// perubahan yang disimpan setelah tab dibuka.
  ClusterSettings get settings => _settings;
  ClusterSettings _settings;
  final ClusterSettings Function(KubeContext ctx)? _currentSettings;

  /// Server DAN jalur ke sana yang dipakai percobaan connect terakhir: alamat
  /// privat yang sama lewat bastion lain bisa menunjuk cluster lain. Berasal
  /// dari [settings], jadi pengaturan yang baru disimpan belum dihitung
  /// sampai sesi menyambung ulang. Hanya untuk dibandingkan (`==`).
  Object get routeIdentity => _routeOf(_context, _settings);

  /// Menyambung ulang dengan [next] memakai server dan jalur yang sama dengan
  /// sekarang, jadi port-forward yang terbuka bertahan.
  bool keepsRoute(KubeContext next) =>
      _routeOf(next, _currentSettings?.call(next) ?? _settings) ==
      routeIdentity;

  static Object _routeOf(KubeContext context, ClusterSettings settings) {
    final server = context.cluster.server;
    final bastion = settings.sshHostId ?? '';
    final via = settings.activeApiServerViaBastion?.trim() ?? '';
    final api = via.isEmpty
        ? (server.host, server.port)
        : parseHostPort(via) ?? via;
    return (
      kubeServerIdentity(server),
      // Tanpa bastion, alamat lewat bastion tidak dipakai.
      bastion.isEmpty ? null : (bastion, api),
    );
  }

  /// Nama bastion (dari id host) untuk label langkah; null → id host.
  final String? Function(String hostId)? hostLabel;

  /// Penyedia kredensial; dipakai bersama oleh semua permintaan sesi ini.
  KubeCredentialProvider get credentials => _credentials;
  late KubeCredentialProvider _credentials;
  late final KubeCredentialProvider Function(KubeUser) _createCredentials;

  /// Pembuka koneksi SSH ke bastion (diisi workspace).
  final OpenSsh openSsh;
  final Future<Map<String, String>> Function() _environment;
  final RawDialer Function(KubeCluster, Map<String, String>) _dialer;
  final Future<RawDialer> Function(SshConnection) _tunnelDialer;
  final Future<void> Function(SshConnection) _pingTunnel;

  /// Jeda percobaan sambung ulang otomatis; habis → menunggu pengguna.
  final List<Duration> reconnectDelays;

  /// Koneksi yang hidup selama ini mengembalikan jatah percobaan otomatis.
  final Duration stableAfter;

  /// Bastion ditanya tiap selang ini. Setelah Mac tidur, koneksi TCP bisa
  /// mati tanpa kabar; tanpa jawaban selama [tunnelPingTimeout] ia dianggap
  /// putus.
  final Duration tunnelPingInterval;
  final Duration tunnelPingTimeout;

  /// Batas seluruh percobaan SSH otomatis, dan batas tiap tahap jaringan pada
  /// percobaan yang dimulai pengguna (lihat [SshAttempt]).
  final Duration unattendedSshLimit;
  final Duration sshPhaseLimit;

  /// Progres koneksi (langkah-langkah untuk `HandshakeStepper`).
  final ConnectionProgress progress = ConnectionProgress();

  KubeClient? _client;
  SshConnection? _ssh;

  /// Sumber daya percobaan connect yang sedang berjalan (belum berlaku).
  KubeClient? _pendingClient;
  SshConnection? _pendingSsh;
  SshAttempt? _sshAttempt;
  KubeDiscovery? _discovery;
  KubeVersion? _version;
  List<String> _namespaces = const [];
  bool _namespacesFromFallback = false;
  KubeFailure? _failure;
  final _stores = <String, ResourceStore>{};

  /// Naik tiap percobaan connect / dispose; percobaan lama berhenti.
  int _attempt = 0;
  Future<void>? _connecting;
  bool _disposed = false;

  /// [_connecting] dimulai sendiri, bukan oleh pengguna.
  bool _auto = false;
  int _autoAttempt = 0;
  Timer? _autoTimer;
  Timer? _pingTimer;
  final _up = Stopwatch();
  Future<void>? _reconnecting;

  KubeClient? get client => _client;

  /// Pembuka koneksi TCP lewat bastion sesi ini; null bila sedang tidak
  /// tersambung atau tidak lewat bastion. Alamat server dari kubeconfig
  /// diarahkan ke `activeApiServerViaBastion`. Berganti tiap kali sesi
  /// tersambung ulang, jadi ambil lagi untuk tiap koneksi.
  RawDialer? get tunnelDial => _tunnelDial;
  RawDialer? _tunnelDial;

  /// Environment shell login, sama dengan yang dipakai kredensial dan proxy.
  Future<Map<String, String>> environment() => _environment();
  KubeDiscovery? get discovery => _discovery;
  KubeVersion? get version => _version;

  /// Namespace yang boleh dilihat, terurut.
  List<String> get namespaces => _namespaces;

  /// true bila pengguna tidak boleh list namespace/project dan
  /// [namespaces] hanya berisi namespace konteks (atau `default`).
  bool get namespacesFromFallback => _namespacesFromFallback;

  KubeFailure? get failure => _failure;
  bool get connecting => _connecting != null;

  /// Sedang mencoba menyambung sendiri; pengguna boleh menggantikannya lewat
  /// [reconnect].
  bool get autoConnecting => _connecting != null && _auto;
  bool get connected => progress.finished && _failure == null && !_disposed;
  bool get disposed => _disposed;

  /// Koneksi yang tadinya hidup terputus karena ini; null bila tidak. Terisi
  /// selama menunggu/mencoba menyambung ulang, sampai berhasil.
  KubeFailure? get lost => _lost;
  KubeFailure? _lost;

  /// Kapan percobaan otomatis berikutnya; null bila tidak ada (sedang
  /// mencoba, sudah tersambung, atau menunggu pengguna).
  DateTime? get reconnectAt => _reconnectAt;
  DateTime? _reconnectAt;

  /// Percobaan otomatis ke berapa (1..`reconnectDelays.length`).
  int get reconnectAttempt => _autoAttempt;

  /// Tersambung, tetapi permintaan terakhir gagal karena jaringan, TLS, atau
  /// kredensial; null lagi begitu server menjawab.
  KubeFailure? get trouble => connected ? _trouble : null;
  KubeFailure? _trouble;

  /// Sertifikat API server yang ditolak karena berbeda dari sematan cluster
  /// ini, sejak sambungan terakhir yang berhasil; null bila tidak ada.
  /// Sematan hanya berlaku untuk sambungan app sendiri: kubectl memeriksa
  /// sertifikat dengan CA di kubeconfig saja, jadi selama ini terisi
  /// terminal kubectl dan kubectl cadangan tab ini dikunci (lihat
  /// `KubectlContext`). Kosong lagi hanya sesudah tersambung kembali.
  KubeCertificateRefusal? get certificateChanged => _certificateChanged;
  KubeCertificateRefusal? _certificateChanged;

  /// Catat [f] bila ia penolakan karena sematan; true bila baru tercatat.
  bool _notePinRefusal(KubeFailure? f) {
    final c = f?.certificate;
    if (c?.pinned == null || _certificateChanged != null) return false;
    _certificateChanged = c;
    return true;
  }

  /// Kenapa [reconnect] terakhir tidak jadi, selagi koneksi lama masih
  /// dipakai (mis. konteksnya tidak ada lagi di kubeconfig).
  KubeFailure? get notice => _notice;
  KubeFailure? _notice;
  void dismissNotice() {
    if (_notice == null || _disposed) return;
    _notice = null;
    notifyListeners();
  }

  /// Keadaan NYATA untuk titik status tab.
  LinkState get link {
    if (_failure != null) {
      return _reconnectAt != null ? LinkState.connecting : LinkState.failed;
    }
    if (!connected) return LinkState.connecting;
    return switch (_trouble?.kind) {
      null => LinkState.connected,
      KubeFailureKind.auth => LinkState.failed,
      _ => LinkState.connecting, // watch mencoba lagi sendiri
    };
  }

  /// Sambungkan (pengguna membuka tab). Saat masih berjalan → future yang
  /// sama; sudah tersambung → tidak melakukan apa-apa; sesudah gagal → ulang
  /// dari awal dengan konteks yang sama.
  Future<void> connect() {
    if (_disposed) return Future.value();
    final running = _connecting;
    if (running != null) return running;
    if (connected) return Future.value();
    return connectTo(_context);
  }

  /// Sambungkan dari awal memakai [next], yang sudah disetujui pengguna.
  /// Koneksi lama (store, watch, klien, SSH) ditutup dulu, dan percobaan yang
  /// sedang berjalan digantikan.
  Future<void> connectTo(KubeContext next) {
    if (_disposed) return Future.value();
    _autoAttempt = 0;
    _lost = null;
    _notice = null;
    return _begin(auto: false, next: next);
  }

  /// Pengguna menekan "Sambungkan ulang" / "Coba lagi": baca ulang konteks
  /// dari kubeconfig, lalu sambungkan dari awal. Ditekan lagi selagi berjalan
  /// → future yang sama. Dibatalkan atau konteksnya tidak ada → koneksi yang
  /// masih hidup dibiarkan.
  Future<void> reconnect() {
    if (_disposed) return Future.value();
    return _reconnecting ??= _reconnect().whenComplete(
      () => _reconnecting = null,
    );
  }

  Future<void> _reconnect() async {
    final running = _connecting;
    if (running != null && !_auto) return running;
    _stopTimer();
    if (_notice != null) _notice = null;
    notifyListeners();
    final KubeContext? next;
    try {
      next = _refreshContext == null ? _context : await _refreshContext(_context);
    } catch (e) {
      if (_disposed) return;
      final f = describeKubeError(e, context: _context);
      if (connected) {
        _notice = f;
      } else {
        _stopTimer();
        _attempt++; // hentikan percobaan otomatis yang sedang berjalan
        _connecting = null;
        _teardown();
        _lost = null;
        _failure = f;
        progress.reset();
      }
      notifyListeners();
      return;
    }
    if (_disposed || next == null) return;
    await connectTo(next);
  }

  /// "Coba lagi" pengguna pada satu daftar/kartu yang gagal dengan [failure].
  /// Bila kredensial sesi ini sedang ditolak, seluruh sesi disambungkan ulang (true: store lama
  /// dibuang); selain itu plugin login yang tadi gagal boleh dicoba lagi dan
  /// pemanggil mengulang permintaannya (false).
  bool userRetry([KubeFailure? failure]) {
    if (_disposed) return true;
    if (trouble?.kind == KubeFailureKind.auth ||
        failure?.kind == KubeFailureKind.auth) {
      unawaited(reconnect());
      return true;
    }
    credentials.allowRetry();
    return false;
  }

  Future<void> _begin({required bool auto, KubeContext? next}) {
    _stopTimer();
    // Ditetapkan SEBELUM notifikasi pertama: pendengar melihat
    // `connecting == true`, dan connect() re-entran dari pendengar
    // mendapat future yang sama.
    final done = Completer<void>();
    final f = _connecting = done.future;
    _auto = auto;
    final attempt = ++_attempt;
    _teardown();
    if (next != null) {
      if (!sameLogin(_context.user, next.user)) {
        _credentials.dispose();
        _credentials = _createCredentials(next.user);
      }
      _context = next;
    }
    if (!auto) credentials.allowRetry();
    _connect(attempt).then(done.complete, onError: done.completeError);
    return f;
  }

  void _stopTimer() {
    _autoTimer?.cancel();
    _autoTimer = null;
    _reconnectAt = null;
  }

  /// Jadwalkan percobaan otomatis berikutnya; jatah habis → menunggu pengguna.
  void _scheduleReconnect() {
    _stopTimer();
    if (_autoAttempt >= reconnectDelays.length) return;
    final delay = reconnectDelays[_autoAttempt++];
    _reconnectAt = DateTime.now().add(delay);
    _autoTimer = Timer(delay, () => unawaited(_begin(auto: true)));
  }

  /// Pantau bastion [conn] selama ia dipakai.
  void _watchTunnel(SshConnection conn) {
    unawaited(conn.done.then((_) => _tunnelLost(conn)));
    var asking = false;
    _pingTimer = Timer.periodic(tunnelPingInterval, (_) async {
      if (asking) return;
      asking = true;
      try {
        await _pingTunnel(conn).timeout(tunnelPingTimeout);
      } on TimeoutException {
        _tunnelLost(conn);
      } catch (_) {
        // Koneksi yang benar-benar tertutup dilaporkan lewat `done`.
      }
      asking = false;
    });
  }

  void _tunnelLost(SshConnection conn) {
    if (_disposed || !identical(_ssh, conn)) return;
    final hostId = settings.sshHostId ?? '';
    _teardown();
    _failure = _lost = KubeFailure(
      KubeFailureKind.unreachable,
      'Terowongan SSH lewat ${hostLabel?.call(hostId) ?? hostId} terputus.',
      hint:
          'Biasanya karena Mac sempat tidur, jaringan berganti, atau bastion '
          'dimulai ulang.',
    );
    progress.reset();
    if (_up.elapsed >= stableAfter) _autoAttempt = 0;
    _scheduleReconnect();
    notifyListeners();
  }

  void _onOutcome(KubeClient client, KubeFailure? f) {
    if (_disposed || !identical(client, _client)) return;
    if (_notePinRefusal(f)) notifyListeners();
    if (f?.kind == _trouble?.kind) return;
    // Kredensial ditolak tidak "pulih" karena jaringan ikut bermasalah; hanya
    // jawaban server yang menghapusnya.
    if (f != null && _trouble?.kind == KubeFailureKind.auth) return;
    _trouble = f;
    notifyListeners();
  }

  /// Akhiri status "menyambung" milik [attempt] (tidak menyentuh milik
  /// percobaan yang lebih baru).
  void _endConnecting(int attempt) {
    if (attempt == _attempt) _connecting = null;
  }

  Future<void> _connect(int attempt) async {
    _settings = _currentSettings?.call(_context) ?? _settings;
    _failure = null;
    _discovery = null;
    _version = null;
    _namespaces = const [];
    _namespacesFromFallback = false;
    progress.reset();
    notifyListeners();

    void check() {
      if (_disposed || attempt != _attempt) throw _Superseded();
    }

    HandshakeStep? step;
    Future<T> run<T>(
      String label,
      Future<T> Function() body, {
      String? Function(T)? detail,
    }) async {
      check();
      final s = step = progress.begin(label);
      final T r;
      try {
        r = await body();
      } on _Superseded {
        rethrow;
      } on _StepFailed {
        rethrow;
      } catch (e) {
        check();
        throw _StepFailed(describeKubeError(e, context: context));
      }
      check();
      progress.complete(s, detail: detail?.call(r));
      return r;
    }

    try {
      RawDialer? tunnel;
      final hostId = settings.sshHostId;
      if (hostId != null && hostId.isNotEmpty) {
        tunnel = await run(stepTunnel(hostLabel?.call(hostId) ?? hostId), () async {
          final target = _bastionTarget();
          final SshConnection conn;
          final ssh = _sshAttempt = _auto
              ? SshAttempt.unattended(total: unattendedSshLimit)
              : SshAttempt.interactive(phase: sshPhaseLimit);
          try {
            conn = await ssh.guard(
              () => openSsh(hostId, ssh),
              late: (c) => c.close(),
              network: false,
            );
            ssh.finish();
          } catch (e) {
            ssh.finish();
            check();
            if (e is KubeFailure) rethrow;
            final f = describeSshError(e);
            throw _StepFailed(
              KubeFailure(
                // Galat soket apa pun = jaringan, walau teksnya tak dikenal.
                f.kind == SshFailureKind.other && e is SocketException
                    ? KubeFailureKind.unreachable
                    : _kindOfSsh(f.kind),
                f.message,
                hint: f.hint,
              ),
            );
          }
          if (_disposed || attempt != _attempt) {
            // Sesi dibuang selagi SSH dibuka: jangan biarkan terowongan ke
            // bastion tetap hidup.
            conn.close();
            throw _Superseded();
          }
          _pendingSsh = conn;
          final viaBastion = await _tunnelDialer(conn);
          final server = context.cluster.server;
          return (String host, int port) =>
              host == server.host && port == server.port
              ? viaBastion(target.$1, target.$2)
              : viaBastion(host, port);
        });
      }

      final cred = await run(kStepCredentials, credentials.get);

      final client = await run(kStepApiServer, () async {
        final RawDialer dial;
        if (tunnel != null) {
          dial = tunnel;
        } else {
          final env = await _environment();
          check();
          dial = _dialer(context.cluster, env);
        }
        final c = _pendingClient = KubeClient(
          context: context,
          transport: KubeTransport(
            cluster: context.cluster,
            dial: dial,
            credential: cred,
            pinnedCertificate: settings.certificatePin,
          ),
          credentials: credentials,
        );
        _version = await c.version();
        return c;
      }, detail: (_) => 'Kubernetes ${_version?.gitVersion ?? ''}'.trim());

      await run(kStepDiscovery, () async {
        final d = await client.discover();
        check();
        final (ns, fallback) = await _detectNamespaces(client, d);
        _discovery = d;
        _namespaces = ns;
        _namespacesFromFallback = fallback;
      }, detail: (_) => '${_discovery!.types.length} jenis');

      _client = client..onOutcome = (f) => _onOutcome(client, f);
      final ssh = _ssh = _pendingSsh;
      _tunnelDial = tunnel;
      _pendingClient = null;
      _pendingSsh = null;
      _endConnecting(attempt);
      _lost = null;
      _trouble = null;
      _certificateChanged = null;
      _up
        ..reset()
        ..start();
      progress.finish();
      notifyListeners();
      if (ssh != null && identical(_ssh, ssh)) _watchTunnel(ssh);
    } on _Superseded {
      // Sumber dayanya sudah ditutup oleh dispose() (lihat _teardown) atau
      // di titik pembatalan.
    } on _StepFailed catch (e) {
      if (_disposed || attempt != _attempt) return;
      _closePending();
      _endConnecting(attempt);
      _failure = e.failure;
      _notePinRefusal(e.failure);
      if (_auto && e.failure.kind == KubeFailureKind.unreachable) {
        _scheduleReconnect();
      }
      final s = step;
      if (s != null) progress.fail(s, e.failure.message);
      notifyListeners();
    }
  }

  static KubeFailureKind _kindOfSsh(SshFailureKind k) => switch (k) {
    SshFailureKind.auth || SshFailureKind.badKey => KubeFailureKind.auth,
    // Host key bastion ditolak/berubah: masalah verifikasi identitas, bukan
    // jaringan.
    SshFailureKind.hostKey => KubeFailureKind.tls,
    SshFailureKind.serverClosed ||
    SshFailureKind.refused ||
    SshFailureKind.timeout ||
    SshFailureKind.hostNotFound ||
    SshFailureKind.network => KubeFailureKind.unreachable,
    _ => KubeFailureKind.other,
  };

  (String, int) _bastionTarget() {
    final server = context.cluster.server;
    final via = settings.activeApiServerViaBastion?.trim();
    if (via == null || via.isEmpty) return (server.host, server.port);
    final parsed = parseHostPort(via);
    if (parsed == null) {
      throw _StepFailed(
        KubeFailure(
          KubeFailureKind.other,
          'Alamat API server lewat bastion "$via" tidak valid.',
          hint:
              'Isi dengan host:port, mis. 10.0.0.5:6443, atau kosongkan '
              'untuk memakai alamat dari kubeconfig.',
        ),
      );
    }
    return parsed;
  }

  /// Namespace yang boleh dilihat: list namespaces → (403 + OpenShift) list
  /// projects → namespace konteks / `default`.
  Future<(List<String>, bool)> _detectNamespaces(
    KubeClient client,
    KubeDiscovery d,
  ) async {
    final nsType = d.byPlural('', 'namespaces') ?? _namespacesType;
    try {
      return (await _names(client, nsType), false);
    } on KubeFailure catch (e) {
      if (e.kind != KubeFailureKind.forbidden) rethrow;
    }
    if (d.isOpenShift) {
      final projType =
          d.byPlural('project.openshift.io', 'projects') ?? _projectsType;
      try {
        return (await _names(client, projType), false);
      } on KubeFailure catch (e) {
        if (e.kind != KubeFailureKind.forbidden) rethrow;
      }
    }
    final own = context.namespace;
    return ([own == null || own.isEmpty ? 'default' : own], true);
  }

  Future<List<String>> _names(KubeClient client, KubeResourceType t) async {
    final names = <String>[];
    await for (final page in client.listPages(t)) {
      for (final o in page.items) {
        final n = (o['metadata'] as Map?)?['name'];
        if (n is String && n.isNotEmpty) names.add(n);
      }
    }
    return names..sort();
  }

  /// Store hidup untuk [type] di [namespaces] (kosong = semua). Di-cache per
  /// (grup, plural, namespaces terurut); panggilan berulang mengembalikan
  /// instans yang sama yang sudah dimulai. Hanya boleh setelah tersambung.
  ///
  /// Kepemilikan: store DIMILIKI sesi. Pemakai (widget/controller) boleh
  /// mendengarkan, `pause()`/`resume()`, dan `retry()`, tetapi TIDAK BOLEH
  /// memanggil `dispose()` — sesi membuangnya saat sesi dibuang atau saat
  /// connect ulang (sesudahnya panggil [store] lagi untuk instans baru).
  ResourceStore store(KubeResourceType type, Set<String> namespaces) {
    final c = _client;
    if (c == null || _disposed) {
      throw StateError('ClusterSession belum tersambung.');
    }
    final ns = type.namespaced ? (namespaces.toList()..sort()) : <String>[];
    final key = '${type.group}/${type.plural}|${ns.join(',')}';
    final existing = _stores[key];
    if (existing != null && !existing.disposed) return existing;
    final s = ResourceStore(c, type, namespaces: ns.toSet());
    _stores[key] = s;
    s.start();
    return s;
  }

  /// Lepaskan [s] yang tidak lagi tampil (tipe/namespace lain dipilih):
  /// LIST/WATCH-nya dihentikan dan instansnya dibuang; [store] berikutnya
  /// untuk kunci yang sama membuat instans baru. Store yang bukan milik sesi
  /// ini diabaikan.
  void release(ResourceStore s) {
    final before = _stores.length;
    _stores.removeWhere((_, v) => identical(v, s));
    if (_stores.length != before) s.dispose();
  }

  void _closePending() {
    _sshAttempt?.cancel();
    _sshAttempt = null;
    _pendingClient?.close();
    _pendingClient = null;
    _pendingSsh?.close();
    _pendingSsh = null;
  }

  /// Tutup store, klien, dan SSH milik koneksi yang sedang berlaku (dan
  /// percobaan yang sedang berjalan).
  void _teardown() {
    _pingTimer?.cancel();
    _pingTimer = null;
    _closePending();
    for (final s in _stores.values) {
      s.dispose();
    }
    _stores.clear();
    _client?.close();
    _client = null;
    _tunnelDial = null;
    _ssh?.close();
    _ssh = null;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _attempt++;
    _stopTimer();
    _teardown();
    credentials.dispose();
    super.dispose();
    progress.dispose();
  }
}
