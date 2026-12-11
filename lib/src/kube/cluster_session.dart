// Sesi satu konteks Kubernetes untuk satu tab cluster: menyambung (langsung,
// lewat proxy, atau lewat jump host SSH), melaporkan progres dengan langkah
// yang sama seperti jabat tangan SSH (`HandshakeStepper`), mendeteksi
// namespace yang boleh dilihat (termasuk Project OpenShift), dan memiliki
// semua [ResourceStore] milik tab itu.
//
// Bebas Riverpod: pembuka SSH diberikan sebagai callback (`openSsh`).
// Tidak ada aktivitas jaringan sebelum [ClusterSession.connect].
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../ssh/connection_progress.dart';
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
typedef OpenSsh = Future<SshConnection> Function(String hostId);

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
    this.context,
    ClusterSettings settings, {
    this._currentSettings,
    required this.openSsh,
    this.hostLabel,
    KubeCredentialProvider? credentials,
    Future<Map<String, String>> Function()? environment,
    RawDialer Function(KubeCluster cluster, Map<String, String> env)? dialer,
    Future<RawDialer> Function(SshConnection conn)? tunnelDialer,
  }) : _settings = settings,
       credentials = credentials ?? KubeCredentialProvider(context.user),
       _environment = environment ?? loginShellEnvironment,
       _dialer = dialer ?? dialerFor,
       _tunnelDialer = tunnelDialer ?? sshTunnelDialer;

  final KubeContext context;

  /// Pengaturan yang dipakai percobaan connect terakhir. Dibaca ulang lewat
  /// `currentSettings` di setiap [connect], sehingga "Coba lagi" memakai
  /// perubahan yang disimpan setelah tab dibuka.
  ClusterSettings get settings => _settings;
  ClusterSettings _settings;
  final ClusterSettings Function()? _currentSettings;

  /// Nama bastion (dari id host) untuk label langkah; null → id host.
  final String? Function(String hostId)? hostLabel;

  /// Penyedia kredensial; dipakai bersama oleh semua permintaan sesi ini.
  final KubeCredentialProvider credentials;

  /// Pembuka koneksi SSH ke bastion (diisi workspace).
  final OpenSsh openSsh;
  final Future<Map<String, String>> Function() _environment;
  final RawDialer Function(KubeCluster, Map<String, String>) _dialer;
  final Future<RawDialer> Function(SshConnection) _tunnelDialer;

  /// Progres koneksi (langkah-langkah untuk `HandshakeStepper`).
  final ConnectionProgress progress = ConnectionProgress();

  KubeClient? _client;
  SshConnection? _ssh;

  /// Sumber daya percobaan connect yang sedang berjalan (belum berlaku).
  KubeClient? _pendingClient;
  SshConnection? _pendingSsh;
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

  KubeClient? get client => _client;
  KubeDiscovery? get discovery => _discovery;
  KubeVersion? get version => _version;

  /// Namespace yang boleh dilihat, terurut.
  List<String> get namespaces => _namespaces;

  /// true bila pengguna tidak boleh list namespace/project dan
  /// [namespaces] hanya berisi namespace konteks (atau `default`).
  bool get namespacesFromFallback => _namespacesFromFallback;

  KubeFailure? get failure => _failure;
  bool get connecting => _connecting != null;
  bool get connected => progress.finished && _failure == null && !_disposed;
  bool get disposed => _disposed;

  /// Sambungkan. Saat masih berjalan → future yang sama; sudah tersambung
  /// → tidak melakukan apa-apa; sesudah gagal → ulang dari awal.
  Future<void> connect() {
    if (_disposed) return Future.value();
    final running = _connecting;
    if (running != null) return running;
    if (connected) return Future.value();
    // Ditetapkan SEBELUM notifikasi pertama: pendengar melihat
    // `connecting == true`, dan connect() re-entran dari pendengar
    // mendapat future yang sama.
    final done = Completer<void>();
    final f = _connecting = done.future;
    final attempt = ++_attempt;
    _connect(attempt).then(done.complete, onError: done.completeError);
    return f;
  }

  /// Akhiri status "menyambung" milik [attempt] (tidak menyentuh milik
  /// percobaan yang lebih baru).
  void _endConnecting(int attempt) {
    if (attempt == _attempt) _connecting = null;
  }

  Future<void> _connect(int attempt) async {
    _teardown();
    _settings = _currentSettings?.call() ?? _settings;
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
          try {
            conn = await openSsh(hostId);
          } catch (e) {
            if (e is KubeFailure) rethrow;
            final f = describeSshError(e);
            throw _StepFailed(
              KubeFailure(_kindOfSsh(f.kind), f.message, hint: f.hint),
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

      _client = client;
      _ssh = _pendingSsh;
      _pendingClient = null;
      _pendingSsh = null;
      _endConnecting(attempt);
      progress.finish();
      notifyListeners();
    } on _Superseded {
      // Sumber dayanya sudah ditutup oleh dispose() (lihat _teardown) atau
      // di titik pembatalan.
    } on _StepFailed catch (e) {
      if (_disposed || attempt != _attempt) return;
      _closePending();
      _endConnecting(attempt);
      _failure = e.failure;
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
    _pendingClient?.close();
    _pendingClient = null;
    _pendingSsh?.close();
    _pendingSsh = null;
  }

  /// Tutup store, klien, dan SSH milik koneksi yang sedang berlaku (dan
  /// percobaan yang sedang berjalan).
  void _teardown() {
    _closePending();
    for (final s in _stores.values) {
      s.dispose();
    }
    _stores.clear();
    _client?.close();
    _client = null;
    _ssh?.close();
    _ssh = null;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _attempt++;
    _teardown();
    super.dispose();
    progress.dispose();
  }
}
