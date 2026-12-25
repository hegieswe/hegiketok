// API server Kubernetes palsu untuk tes: HttpServer HTTP biasa (tanpa TLS) di
// 127.0.0.1. Klien memakai `KubeTransport` + `directDialer()` ke `url`-nya.
//
// Yang didukung:
// - `/version`, discovery aggregated v2 (`aggregatedDiscovery`) maupun lama
//   (`/api`, `/api/v1`, `/apis`, `/apis/<g>/<v>`), termasuk tipe yang
//   didaftarkan lewat `addObjects` (CRD) dan grup OpenShift (`openShift`).
// - `labelSelector` dan `fieldSelector` (kesetaraan) untuk LIST dan WATCH.
// - GET objek, LIST ber-`limit`/`continue`, WATCH (chunked, satu event JSON per
//   baris, BOOKMARK tiap `bookmarkInterval` bila `allowWatchBookmarks`).
// - `sendWatchError` (event ERROR di tengah stream), `requestUris`.
// - 401 bila `requiredToken` diisi dan token tidak cocok; 403 untuk prefix
//   path yang di-`forbid`; 410 sekali saat `expireResourceVersion`;
//   respons LIST terpotong sekali saat `truncateNextList`; `latency`.
// - `SelfSubjectAccessReview` lewat `accessPolicy`.
// - `pods/<nama>/log` (`logStreams`), serta `exec` dan `portforward` lewat
//   WebSocket (`channels`, `onChannel`, kontrol bingkai di [FakeChannel]).
// - Permintaan pengubah (`mutations`): POST (buat objek, eviction), PUT,
//   PATCH (merge, JSON patch, strategic), DELETE, dengan `dryRun=All`,
//   prasyarat `resourceVersion`/`uid` (409, pesan seperti di lab),
//   subresource `scale` (`spec.replicas` 0 tidak ditulis, seperti API
//   server), finalizer (DELETE hanya mengisi
//   `deletionTimestamp`),
//   `rejectNextMutation` (mis. 422, 429), `mutationWarnings` (header
//   `Warning`), dan `dropNextMutationAfterBody` (putus setelah body diterima).
// - Container debug: PATCH strategic ke `pods/<nama>/ephemeralcontainers`
//   (digabung per nama; yang sudah ada tidak boleh diubah, 422 seperti lab),
//   status awalnya dari `ephemeralState`, `noEphemeralContainers` (404 seperti
//   server lama), dan `pods/<nama>/attach` lewat WebSocket.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:nexus_term/src/kube/kube_client.dart';

import 'fake_kube_channel.dart';

export 'fake_kube_channel.dart';

class _Event {
  _Event(this.rv, this.type, this.kind, this.object);
  final int rv;
  final String type;
  final KubeResourceType kind;
  final Map<String, dynamic> object;
}

class _Watch {
  _Watch(this.type, this.namespace, this.socket, this.query);
  final KubeResourceType type;
  final String? namespace;

  /// Query permintaan (untuk `labelSelector` / `fieldSelector`).
  final Map<String, String> query;

  /// Socket yang sudah dilepas dari HttpServer; body chunked ditulis manual
  /// agar header langsung terkirim dan putusnya klien langsung terdeteksi.
  final Socket socket;
  final timers = <Timer>[];
  bool closed = false;
}

/// Satu permintaan pengubah yang diterima [FakeKubeApi].
class FakeMutation {
  FakeMutation(this.method, this.uri, this.contentType, this.body);
  final String method;
  final Uri uri;
  final String? contentType;

  /// Body mentah (JSON).
  final String body;

  /// Seperti API server (dicek di lab k3s v1.31): DELETE yang membawa body
  /// `DeleteOptions` mengambil `dryRun` dari body saja, `?dryRun=All` di
  /// query diabaikan dan objeknya benar-benar dihapus.
  ///
  /// Eviction lebih ketat dari lab (di sana query saja sudah cukup): hanya
  /// dry-run bila query DAN `deleteOptions.dryRun` sama-sama ada, jadi tes
  /// gagal bila salah satunya hilang.
  bool get dryRun => method == 'DELETE' && body.isNotEmpty
      ? _bodyDryRun(json)
      : _isEviction(method, uri)
      ? uri.queryParameters['dryRun'] == 'All' && _evictionBodyDryRun(json)
      : uri.queryParameters['dryRun'] == 'All';

  static bool _isEviction(String method, Uri uri) =>
      method == 'POST' && uri.path.endsWith('/eviction');

  static bool _evictionBodyDryRun(Object? body) =>
      body is Map && _bodyDryRun(body['deleteOptions']);

  static bool _bodyDryRun(Object? options) =>
      options is Map &&
      options['dryRun'] is List &&
      (options['dryRun'] as List).contains('All');

  Object? get json => body.isEmpty ? null : jsonDecode(body);
}

class _PatchFailed implements Exception {
  const _PatchFailed(this.message);
  final String message;
}

class FakeKubeApi {
  FakeKubeApi._(this._server, {required bool openShift}) {
    for (final t in [...builtInTypes, if (openShift) ...openShiftTypes]) {
      _register(t);
    }
    addObjects(namespaces, [
      for (final n in ['default', 'kube-system'])
        {
          'metadata': {'name': n},
          'status': {'phase': 'Active'},
        },
    ]);
  }

  /// [port]: pakai port tertentu (mis. "server hidup lagi"); 0 = bebas.
  static Future<FakeKubeApi> start({
    bool openShift = false,
    int port = 0,
  }) async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    final api = FakeKubeApi._(s, openShift: openShift);
    s.listen((r) => unawaited(api._handle(r)));
    return api;
  }

  // --- Tipe bawaan -----------------------------------------------------

  static const _rw = [
    'create',
    'delete',
    'deletecollection',
    'get',
    'list',
    'patch',
    'update',
    'watch',
  ];

  static const pods = KubeResourceType(
    group: '',
    version: 'v1',
    kind: 'Pod',
    plural: 'pods',
    namespaced: true,
    verbs: _rw,
  );
  static const namespaces = KubeResourceType(
    group: '',
    version: 'v1',
    kind: 'Namespace',
    plural: 'namespaces',
    namespaced: false,
    verbs: _rw,
  );
  static const nodes = KubeResourceType(
    group: '',
    version: 'v1',
    kind: 'Node',
    plural: 'nodes',
    namespaced: false,
    verbs: _rw,
  );
  static const services = KubeResourceType(
    group: '',
    version: 'v1',
    kind: 'Service',
    plural: 'services',
    namespaced: true,
    verbs: _rw,
  );
  static const configMaps = KubeResourceType(
    group: '',
    version: 'v1',
    kind: 'ConfigMap',
    plural: 'configmaps',
    namespaced: true,
    verbs: _rw,
  );
  static const secrets = KubeResourceType(
    group: '',
    version: 'v1',
    kind: 'Secret',
    plural: 'secrets',
    namespaced: true,
    verbs: _rw,
  );
  static const events = KubeResourceType(
    group: '',
    version: 'v1',
    kind: 'Event',
    plural: 'events',
    namespaced: true,
    verbs: _rw,
  );
  static const deployments = KubeResourceType(
    group: 'apps',
    version: 'v1',
    kind: 'Deployment',
    plural: 'deployments',
    namespaced: true,
    verbs: _rw,
  );
  static const statefulSets = KubeResourceType(
    group: 'apps',
    version: 'v1',
    kind: 'StatefulSet',
    plural: 'statefulsets',
    namespaced: true,
    verbs: _rw,
  );
  static const daemonSets = KubeResourceType(
    group: 'apps',
    version: 'v1',
    kind: 'DaemonSet',
    plural: 'daemonsets',
    namespaced: true,
    verbs: _rw,
  );
  static const replicaSets = KubeResourceType(
    group: 'apps',
    version: 'v1',
    kind: 'ReplicaSet',
    plural: 'replicasets',
    namespaced: true,
    verbs: _rw,
  );
  static const jobs = KubeResourceType(
    group: 'batch',
    version: 'v1',
    kind: 'Job',
    plural: 'jobs',
    namespaced: true,
    verbs: _rw,
  );
  static const cronJobs = KubeResourceType(
    group: 'batch',
    version: 'v1',
    kind: 'CronJob',
    plural: 'cronjobs',
    namespaced: true,
    verbs: _rw,
  );
  static const ingresses = KubeResourceType(
    group: 'networking.k8s.io',
    version: 'v1',
    kind: 'Ingress',
    plural: 'ingresses',
    namespaced: true,
    verbs: _rw,
  );
  static const routes = KubeResourceType(
    group: 'route.openshift.io',
    version: 'v1',
    kind: 'Route',
    plural: 'routes',
    namespaced: true,
    verbs: _rw,
  );
  static const projects = KubeResourceType(
    group: 'project.openshift.io',
    version: 'v1',
    kind: 'Project',
    plural: 'projects',
    namespaced: false,
    verbs: ['create', 'delete', 'get', 'list', 'patch', 'update', 'watch'],
  );

  static const builtInTypes = [
    pods,
    namespaces,
    nodes,
    services,
    configMaps,
    secrets,
    events,
    deployments,
    statefulSets,
    daemonSets,
    replicaSets,
    jobs,
    cronJobs,
    ingresses,
  ];
  static const openShiftTypes = [routes, projects];

  /// Subresource yang diumumkan discovery (harus dibuang klien).
  static const _subresources = {
    'pods': [
      'log',
      'exec',
      'attach',
      'portforward',
      'status',
      'ephemeralcontainers',
    ],
    'deployments': ['scale', 'status'],
  };

  // --- Konfigurasi tes ---------------------------------------------------

  final HttpServer _server;

  Uri get url => Uri.parse('http://127.0.0.1:${_server.port}$basePath');

  /// API dilayani di bawah path ini (seperti Rancher: banyak cluster di satu
  /// host), mis. `/k8s/clusters/c-abc`. Path lain dijawab 404.
  String basePath = '';

  Uri _uriOf(HttpRequest req) {
    final u = req.uri;
    if (basePath.isEmpty) return u;
    return u.replace(
      path: u.path.startsWith('$basePath/')
          ? u.path.substring(basePath.length)
          : '/di-luar-base-path',
    );
  }

  /// true: `/api` & `/apis` menjawab APIGroupDiscoveryList bila diminta lewat
  /// `Accept`. false: hanya discovery lama.
  bool aggregatedDiscovery = true;

  String gitVersion = 'v1.31.4';
  String? versionMinor;

  /// Bila diisi, hanya `Authorization: Bearer <requiredToken>` yang diterima.
  String? requiredToken;

  /// Header Authorization tiap permintaan (null bila tidak ada), berurutan.
  final authorizations = <String?>[];

  /// Kebijakan `SelfSubjectAccessReview` (menerima `resourceAttributes`).
  bool Function(Map<String, dynamic> attributes) accessPolicy = (_) => true;

  /// `resourceAttributes` setiap SelfSubjectAccessReview yang diterima.
  final accessReviews = <Map<String, dynamic>>[];

  /// LIST berikutnya dipotong di tengah body (koneksi diputus). Sekali pakai.
  bool truncateNextList = false;

  /// Permintaan berikutnya yang membawa `continue` atau WATCH dengan
  /// `resourceVersion` dijawab 410 Expired. Sekali pakai.
  bool expireResourceVersion = false;

  /// Setiap WATCH dengan `resourceVersion` dijawab 410 (cache watch server
  /// tertinggal terus). Tidak reset sendiri.
  bool expireAllWatches = false;

  /// Header `Date` setiap respons (API server asli selalu mengirimnya);
  /// null = tanpa header.
  DateTime Function()? serverDate = DateTime.now;

  /// Jeda sebelum setiap respons.
  Duration latency = Duration.zero;

  /// Selang BOOKMARK untuk watch yang dibuka setelah nilai ini diubah.
  Duration bookmarkInterval = const Duration(seconds: 2);

  final _forbidden = <String>[];

  /// Semua permintaan dengan path berawalan [pathPrefix] dijawab 403.
  void forbid(String pathPrefix) => _forbidden.add(pathPrefix);

  /// Batalkan [forbid] untuk [pathPrefix].
  void unforbid(String pathPrefix) => _forbidden.remove(pathPrefix);

  final _overrides =
      <
        String,
        ({
          Object body,
          int status,
          String contentType,
          Map<String, String> headers,
          bool stall,
        })
      >{};

  /// Batalkan [override] untuk [path].
  void restore(String path) => _overrides.remove(path);

  /// Jumlah koneksi `stall` yang sudah diputus klien.
  int stalledConnectionsClosed = 0;

  /// Jawaban tetap untuk [path] persis (semua metode): [body] berupa
  /// `String` dikirim apa adanya, selain itu di-encode JSON. Untuk menguji
  /// balasan aneh (HTML proxy/WAF, pengalihan SSO, JSON salah bentuk).
  void override(
    String path,
    Object body, {
    int status = 200,
    String contentType = 'application/json',
    Map<String, String> headers = const {},
    bool stall = false,
  }) => _overrides[path] = (
    body: body,
    status: status,
    contentType: contentType,
    headers: headers,
    stall: stall,
  );

  /// `grup/versi` yang diumumkan aggregated discovery sebagai `Stale` (server
  /// agregasinya mati): tanpa resource, seperti API server asli.
  final staleVersions = <String>{};

  /// [path] dijawab 503 sebanyak ini dulu, baru normal.
  final failFirst = <String, int>{};

  /// Banyak koneksi klien terbuka serentak terbanyak yang pernah terlihat.
  int peakConnections = 0;

  /// Banyak LIST yang dilayani serentak terbanyak yang pernah terlihat.
  int peakLists = 0;
  int _lists = 0;

  /// Batasi laju body LIST: potongan sebesar ini tiap selang ini.
  (int bytes, Duration every)? dripLists;

  /// LIST ber-`limit` di atas ini macet setelah sebagian body terkirim.
  int? stallListsAbove;

  /// `limit` tiap LIST yang diterima, berurutan.
  final listLimits = <int>[];

  /// `plural` yang WATCH-nya dijawab 405 walau verb-nya diumumkan.
  final rejectWatch = <String>{};

  /// `plural` yang LIST dan WATCH-nya dijawab 403, sedangkan GET satu objek
  /// dan subresource-nya tetap boleh.
  final forbiddenLists = <String>{};

  /// `plural` yang WATCH-nya dijawab dengan status ini; LIST-nya tetap boleh.
  final failWatches = <String, int>{};

  /// true: `/apis` versi aggregated dijawab 503 (discovery lama tetap jalan).
  bool breakAggregatedApis = false;

  /// Setiap permintaan log yang diterima, berurutan.
  final logStreams = <FakeLogStream>[];

  /// Dipanggil setelah header log terkirim.
  void Function(FakeLogStream log)? onLog;

  /// Setiap kanal (exec/port-forward) yang dibuka, berurutan.
  final channels = <FakeChannel>[];

  /// Dipanggil setelah balasan 101 terkirim.
  void Function(FakeChannel channel)? onChannel;

  /// Subprotokol yang dijawab; bawaannya yang pertama ditawarkan klien. null
  /// = tanpa header `Sec-WebSocket-Protocol`.
  String? Function(List<String> offered) chooseProtocol = (o) => o.first;

  /// true: `Sec-WebSocket-Accept` yang dikirim salah.
  bool wrongAccept = false;

  /// Header balasan 101 ini dikirim dua kali.
  String? repeatedHeader;

  /// Byte yang ditempel tepat setelah header 101, dalam satu tulisan.
  List<int> afterUpgrade = const [];

  /// true: permintaan upgrade tidak pernah dijawab.
  bool stallUpgrades = false;

  /// Keadaan awal (`state` di `ephemeralContainerStatuses`) container debug
  /// yang baru ditambahkan; null = belum ada status. Bawaannya berjalan.
  Map<String, dynamic>? Function(Map<String, dynamic> container)
  ephemeralState = (_) => {
    'running': {'startedAt': '2026-12-24T17:55:00Z'},
  };

  /// true: subresource `ephemeralcontainers` dijawab 404, seperti server
  /// yang belum mendukungnya.
  bool noEphemeralContainers = false;

  // --- Status ------------------------------------------------------------

  final _types = <KubeResourceType>[];
  final _objects = <KubeResourceType, Map<String, Map<String, dynamic>>>{};
  final _log = <_Event>[];
  final _watches = <_Watch>[];
  final _paths = <String>[];

  /// URI lengkap (dengan query) setiap permintaan, berurutan.
  final requestUris = <Uri>[];
  int _rv = 100;
  int _uid = 0;

  /// resourceVersion terkini.
  String get resourceVersion => '$_rv';

  int get activeWatches => _watches.length;

  /// Koneksi klien yang masih terbuka: koneksi HTTP biasa (termasuk yang
  /// menganggur keep-alive) + watch (socket yang sudah dilepas server).
  int get openConnections =>
      _server.connectionsInfo().total +
      _watches.length +
      logStreams.where((l) => !l.closed).length +
      channels.where((c) => !c.closed).length;

  /// Jumlah permintaan yang path-nya berawalan [pathPrefix] (tanpa query).
  int requestCount(String pathPrefix) =>
      _paths.where((p) => p.startsWith(pathPrefix)).length;

  void _register(KubeResourceType t) {
    if (!_types.contains(t)) _types.add(t);
    _objects.putIfAbsent(t, () => {});
  }

  static String _key(Map<String, dynamic> o) {
    final m = o['metadata'] as Map;
    return '${m['namespace'] ?? ''}/${m['name']}';
  }

  /// Tambah objek (tipe baru otomatis muncul di discovery, mis. CRD).
  void addObjects(KubeResourceType type, List<Map<String, dynamic>> objects) {
    _register(type);
    for (final o in objects) {
      emit(type, o, event: 'ADDED');
    }
  }

  /// Ubah store dan kirim event watch. [event] null → ADDED bila objek baru,
  /// MODIFIED bila sudah ada; 'DELETED' menghapusnya.
  void emit(KubeResourceType type, Map<String, dynamic> obj, {String? event}) {
    _register(type);
    final store = _objects[type]!;
    final o = jsonDecode(jsonEncode(obj)) as Map<String, dynamic>;
    final meta = (o['metadata'] ??= <String, dynamic>{}) as Map;
    final key = _key(o);
    final type0 = event ?? (store.containsKey(key) ? 'MODIFIED' : 'ADDED');
    meta['resourceVersion'] = '${++_rv}';
    meta['uid'] ??= store[key]?['metadata']?['uid'] ?? 'uid-${++_uid}';
    if (type0 == 'DELETED') {
      store.remove(key);
    } else {
      store[key] = o;
    }
    final e = _Event(_rv, type0, type, o);
    _log.add(e);
    for (final w in List.of(_watches)) {
      _deliver(w, e);
    }
  }

  /// Tutup semua koneksi watch (seperti API server yang memutus watch).
  Future<void> dropWatches() async {
    for (final w in List.of(_watches)) {
      await _endWatch(w);
    }
  }

  /// Kirim event `ERROR` (body Status ber-[code]) ke semua watch aktif lalu
  /// akhiri watch-nya — seperti API server saat resourceVersion kedaluwarsa
  /// di tengah stream.
  Future<void> sendWatchError(int code, {String reason = 'Expired'}) async {
    for (final w in List.of(_watches)) {
      _write(w, {
        'type': 'ERROR',
        'object': {
          'kind': 'Status',
          'apiVersion': 'v1',
          'metadata': <String, dynamic>{},
          'status': 'Failure',
          'message': 'galat watch (tes)',
          'reason': reason,
          'code': code,
        },
      });
      await _endWatch(w);
    }
  }

  Future<void> close() async {
    await dropWatches();
    for (final l in logStreams) {
      l.destroy();
    }
    for (final c in channels) {
      c.destroy();
    }
    await _server.close(force: true);
  }

  // --- Penanganan permintaan -------------------------------------------

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    try {
      _paths.add(_uriOf(req).path);
      requestUris.add(_uriOf(req));
      authorizations.add(req.headers.value(HttpHeaders.authorizationHeader));
      if (serverDate?.call() case final d?) res.headers.date = d;
      peakConnections = math.max(peakConnections, openConnections);
      if (latency > Duration.zero) await Future<void>.delayed(latency);
      final left = failFirst[_uriOf(req).path] ?? 0;
      if (left > 0) {
        failFirst[_uriOf(req).path] = left - 1;
        await _status(res, 503, 'ServiceUnavailable', 'sibuk (tes)');
        return;
      }
      final token = requiredToken;
      if (token != null &&
          req.headers.value(HttpHeaders.authorizationHeader) !=
              'Bearer $token') {
        await _status(res, 401, 'Unauthorized', 'Unauthorized');
        return;
      }
      final path = _uriOf(req).path;
      final o = _overrides[path];
      if (o != null) {
        res.statusCode = o.status;
        o.headers.forEach(res.headers.set);
        res.headers.set(HttpHeaders.contentTypeHeader, o.contentType);
        final b = o.body;
        final bytes = utf8.encode(b is String ? b : jsonEncode(b));
        if (o.stall) {
          // Header + sebagian body, lalu diam selamanya (Content-Length
          // menjanjikan lebih). Dicatat saat klien memutus socket.
          res.contentLength = bytes.length + 1000;
          final sock = await res.detachSocket();
          sock.add(bytes);
          await sock.flush();
          sock.listen(
            (_) {},
            onDone: () {
              stalledConnectionsClosed++;
              sock.destroy();
            },
            onError: (_) {
              stalledConnectionsClosed++;
              sock.destroy();
            },
            cancelOnError: true,
          );
          return;
        }
        res.add(bytes);
        await res.close();
        return;
      }
      if (_forbidden.any(path.startsWith)) {
        await _forbid(req);
        return;
      }
      if (path == '/version' && req.method == 'GET') {
        return await _json(res, {
          'major': '1',
          'minor':
              versionMinor ??
              RegExp(r'v\d+\.(\d+)').firstMatch(gitVersion)?[1] ??
              '0',
          'gitVersion': gitVersion,
          'platform': 'linux/amd64',
        });
      }
      if (path == '/apis/authorization.k8s.io/v1/selfsubjectaccessreviews' &&
          req.method == 'POST') {
        return await _accessReview(req);
      }
      if (const ['POST', 'PUT', 'PATCH', 'DELETE'].contains(req.method)) {
        return await _mutation(req);
      }
      if (await _podStream(req)) return;
      if (await _discovery(req)) return;
      if (req.method == 'GET') return await _get(req);
      await _notFoundResource(res);
    } catch (_) {
      try {
        await res.close();
      } catch (_) {}
    }
  }

  Future<void> _json(
    HttpResponse res,
    Object body, {
    int status = 200,
    String contentType = 'application/json',
  }) async {
    final bytes = utf8.encode(jsonEncode(body));
    res
      ..statusCode = status
      ..headers.set(HttpHeaders.contentTypeHeader, contentType)
      ..contentLength = bytes.length
      ..add(bytes);
    await res.close();
  }

  Future<void> _status(
    HttpResponse res,
    int code,
    String reason,
    String message, {
    Map<String, dynamic>? details,
  }) => _json(res, status: code, {
    'kind': 'Status',
    'apiVersion': 'v1',
    'metadata': <String, dynamic>{},
    'status': 'Failure',
    'message': message,
    'reason': reason,
    'details': ?details,
    'code': code,
  });

  Future<void> _notFoundResource(HttpResponse res) => _status(
    res,
    404,
    'NotFound',
    'the server could not find the requested resource',
  );

  Future<void> _forbid(HttpRequest req) {
    final sub = _podSub.firstMatch(_uriOf(req).path);
    if (sub != null) {
      // Seperti API server: subresource hanya ada di pesannya.
      return _status(
        req.response,
        403,
        'Forbidden',
        'pods "${sub[2]}" is forbidden: User "fake" cannot get resource '
            '"pods/${sub[3]}" in API group "" in the namespace "${sub[1]}"',
        details: {'name': sub[2], 'kind': 'pods'},
      );
    }
    final p = _parse(_uriOf(req).path);
    final watch = _isWatch(_uriOf(req));
    final verb = switch (req.method) {
      'GET' when watch => 'watch',
      'GET' => p?.name == null ? 'list' : 'get',
      'POST' => 'create',
      'PUT' => 'update',
      'PATCH' => 'patch',
      'DELETE' => p?.name == null ? 'deletecollection' : 'delete',
      _ => req.method.toLowerCase(),
    };
    final plural = p?.type.plural ?? '';
    final group = p?.type.group ?? '';
    final ns = p?.namespace;
    return _status(
      req.response,
      403,
      'Forbidden',
      '$plural is forbidden: User "fake" cannot $verb resource "$plural" in '
          'API group "$group"${ns == null ? ' at the cluster scope' : ' in the namespace "$ns"'}',
      details: {
        if (p?.name != null) 'name': p!.name,
        'group': group,
        'kind': plural,
      },
    );
  }

  Future<void> _accessReview(HttpRequest req) async {
    final body =
        jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
    final attrs =
        (body['spec']?['resourceAttributes'] as Map?)
            ?.cast<String, dynamic>() ??
        <String, dynamic>{};
    accessReviews.add(attrs);
    final allowed = accessPolicy(attrs);
    return _json(req.response, status: 201, {
      ...body,
      'status': {
        'allowed': allowed,
        if (!allowed) 'reason': 'ditolak oleh kebijakan tes',
      },
    });
  }

  // --- Discovery ---------------------------------------------------------

  List<String> _groupOrder() {
    final out = <String>[];
    for (final t in _types) {
      if (t.group.isNotEmpty && !out.contains(t.group)) out.add(t.group);
    }
    return out;
  }

  List<String> _versionsOf(String group) {
    final out = <String>[];
    for (final t in _types) {
      if (t.group == group && !out.contains(t.version)) out.add(t.version);
    }
    return out;
  }

  Map<String, dynamic> _aggregatedGroup(String group) => {
    'metadata': {if (group.isNotEmpty) 'name': group},
    'versions': [
      for (final v in _versionsOf(group))
        {
          'version': v,
          if (staleVersions.contains('$group/$v')) ...{
            'freshness': 'Stale',
            'resources': <Object>[],
          } else
            'freshness': 'Current',
          if (!staleVersions.contains('$group/$v')) 'resources': [
            for (final t in _types.where(
              (t) => t.group == group && t.version == v,
            ))
              {
                'resource': t.plural,
                'responseKind': {
                  'group': t.group,
                  'version': t.version,
                  'kind': t.kind,
                },
                'scope': t.namespaced ? 'Namespaced' : 'Cluster',
                'singularResource': t.kind.toLowerCase(),
                'verbs': t.verbs,
                if (_subresources[t.plural] case final subs?)
                  'subresources': [
                    for (final s in subs)
                      {
                        'subresource': s,
                        'verbs': ['get'],
                      },
                  ],
              },
          ],
        },
    ],
  };

  Map<String, dynamic> _resourceList(String group, String version) => {
    'kind': 'APIResourceList',
    'apiVersion': 'v1',
    'groupVersion': group.isEmpty ? version : '$group/$version',
    'resources': [
      for (final t in _types.where(
        (t) => t.group == group && t.version == version,
      )) ...[
        {
          'name': t.plural,
          'singularName': t.kind.toLowerCase(),
          'namespaced': t.namespaced,
          'kind': t.kind,
          'verbs': t.verbs,
        },
        for (final s in _subresources[t.plural] ?? const <String>[])
          {
            'name': '${t.plural}/$s',
            'singularName': '',
            'namespaced': t.namespaced,
            'kind': t.kind,
            'verbs': ['get'],
          },
      ],
    ],
  };

  static const _aggregatedType =
      'application/json;g=apidiscovery.k8s.io;v=v2;as=APIGroupDiscoveryList';

  Future<bool> _discovery(HttpRequest req) async {
    if (req.method != 'GET') return false;
    final path = _uriOf(req).path;
    final wantsAggregated =
        aggregatedDiscovery &&
        (req.headers.value(HttpHeaders.acceptHeader) ?? '').contains(
          'g=apidiscovery.k8s.io;v=v2;',
        );
    if (path == '/api') {
      if (wantsAggregated) {
        await _json(req.response, contentType: _aggregatedType, {
          'kind': 'APIGroupDiscoveryList',
          'apiVersion': 'apidiscovery.k8s.io/v2',
          'metadata': <String, dynamic>{},
          'items': [_aggregatedGroup('')],
        });
      } else {
        await _json(req.response, {
          'kind': 'APIVersions',
          'versions': ['v1'],
          'serverAddressByClientCIDRs': <Object>[],
        });
      }
      return true;
    }
    if (path == '/apis') {
      if (wantsAggregated && breakAggregatedApis) {
        await _status(req.response, 503, 'ServiceUnavailable', 'rusak (tes)');
      } else if (wantsAggregated) {
        await _json(req.response, contentType: _aggregatedType, {
          'kind': 'APIGroupDiscoveryList',
          'apiVersion': 'apidiscovery.k8s.io/v2',
          'metadata': <String, dynamic>{},
          'items': [for (final g in _groupOrder()) _aggregatedGroup(g)],
        });
      } else {
        await _json(req.response, {
          'kind': 'APIGroupList',
          'apiVersion': 'v1',
          'groups': [
            for (final g in _groupOrder())
              {
                'name': g,
                'versions': [
                  for (final v in _versionsOf(g))
                    {'groupVersion': '$g/$v', 'version': v},
                ],
                'preferredVersion': {
                  'groupVersion': '$g/${_versionsOf(g).first}',
                  'version': _versionsOf(g).first,
                },
              },
          ],
        });
      }
      return true;
    }
    if (path == '/api/v1') {
      await _json(req.response, _resourceList('', 'v1'));
      return true;
    }
    final m = RegExp(r'^/apis/([^/]+)/([^/]+)$').firstMatch(path);
    if (m != null && _versionsOf(m[1]!).contains(m[2])) {
      await _json(req.response, _resourceList(m[1]!, m[2]!));
      return true;
    }
    return false;
  }

  // --- Permintaan pengubah ----------------------------------------------

  /// Setiap permintaan pengubah (POST/PUT/PATCH/DELETE selain
  /// SelfSubjectAccessReview) yang sampai ke handler, berurutan.
  final mutations = <FakeMutation>[];

  /// Header `Warning` yang ikut setiap jawaban permintaan pengubah
  /// (nilai mentah, mis. `299 - "pesan"`).
  final mutationWarnings = <String>[];

  /// Header `Warning` tambahan untuk permintaan pengubah tertentu saja (mis.
  /// dry-run eviction satu pod), sesudah [mutationWarnings].
  List<String> Function(FakeMutation m)? warningsFor;

  /// Header tambahan untuk jawaban permintaan pengubah tertentu (mis.
  /// `Retry-After` pada 429 untuk satu pod), juga untuk [replyTo].
  Map<String, String> Function(FakeMutation m)? headersFor;

  /// DELETE dan eviction Pod tidak langsung menghapus: pod-nya diberi
  /// `deletionTimestamp` dan `deletionGracePeriodSeconds` (dari
  /// `terminationGracePeriodSeconds`, bawaan 30) seperti di cluster
  /// sungguhan, dan baru hilang lewat [finishDeletion].
  bool gracefulPods = false;

  /// Selesaikan penghapusan pod [namespace]/[name] yang sedang berhenti.
  void finishDeletion(String namespace, String name) {
    final o = object(pods, namespace, name);
    if (o != null) emit(pods, o, event: 'DELETED');
  }

  /// Permintaan pengubah berikutnya: body dibaca habis, lalu koneksi diputus
  /// tanpa jawaban, seperti API server atau proxy yang mati setelah
  /// menerima permintaan. Tidak diterapkan. Sekali pakai.
  bool dropNextMutationAfterBody = false;

  /// Seperti [dropNextMutationAfterBody], untuk tiap permintaan yang cocok.
  bool Function(FakeMutation m)? dropMutationWhen;

  ({
    int code,
    String reason,
    String message,
    Map<String, dynamic>? details,
    Map<String, String> headers,
  })?
  _rejectNext;

  /// Jawab permintaan pengubah berikutnya dengan `Status` [code]. Sekali
  /// pakai.
  void rejectNextMutation(
    int code,
    String reason,
    String message, {
    Map<String, dynamic>? details,
    Map<String, String> headers = const {},
  }) => _rejectNext = (
    code: code,
    reason: reason,
    message: message,
    details: details,
    headers: headers,
  );

  /// Jawaban khusus untuk permintaan pengubah tertentu (mis. 429 karena
  /// PodDisruptionBudget untuk eviction satu pod), diperiksa sesudah
  /// [rejectNextMutation]; null = diproses biasa.
  ({int code, String reason, String message, Map<String, dynamic>? details})?
  Function(FakeMutation m)?
  replyTo;

  /// Objek di store (salinan), atau null.
  Map<String, dynamic>? object(
    KubeResourceType type,
    String? namespace,
    String name,
  ) {
    final o = _objects[type]?['${namespace ?? ''}/$name'];
    return o == null ? null : jsonDecode(jsonEncode(o)) as Map<String, dynamic>;
  }

  static const _patchTypes = {
    'application/merge-patch+json',
    'application/json-patch+json',
    'application/strategic-merge-patch+json',
  };

  ({KubeResourceType type, String? namespace, String? name, String? sub})?
  _parseSub(String path) {
    final p = _parse(path);
    if (p != null) {
      return (type: p.type, namespace: p.namespace, name: p.name, sub: null);
    }
    // `<objek>/<subresource>`.
    final i = path.lastIndexOf('/');
    if (i <= 0) return null;
    final base = _parse(path.substring(0, i));
    if (base == null || base.name == null) return null;
    return (
      type: base.type,
      namespace: base.namespace,
      name: base.name,
      sub: Uri.decodeComponent(path.substring(i + 1)),
    );
  }

  Future<void> _mutation(HttpRequest req) async {
    final uri = _uriOf(req);
    final raw = await utf8.decoder.bind(req).join();
    final contentType = req.headers.value(HttpHeaders.contentTypeHeader);
    mutations.add(FakeMutation(req.method, uri, contentType, raw));
    final res = req.response;
    if (dropNextMutationAfterBody ||
        (dropMutationWhen?.call(mutations.last) ?? false)) {
      dropNextMutationAfterBody = false;
      final s = await res.detachSocket(writeHeaders: false);
      s.destroy();
      return;
    }
    for (final w in [
      ...mutationWarnings,
      ...?warningsFor?.call(mutations.last),
    ]) {
      res.headers.add('warning', w);
    }
    headersFor?.call(mutations.last).forEach(res.headers.set);
    final reject = _rejectNext;
    if (reject != null) {
      _rejectNext = null;
      reject.headers.forEach(res.headers.set);
      return _status(
        res,
        reject.code,
        reject.reason,
        reject.message,
        details: reject.details,
      );
    }
    if (replyTo?.call(mutations.last) case final r?) {
      return _status(res, r.code, r.reason, r.message, details: r.details);
    }
    final p = _parseSub(uri.path);
    if (p == null) return _notFoundResource(res);
    final queryDry = uri.queryParameters['dryRun'] == 'All';
    if (uri.queryParameters.containsKey('dryRun') && !queryDry) {
      return _status(res, 400, 'BadRequest', 'invalid dryRun value');
    }
    Object? body;
    try {
      body = raw.isEmpty ? null : jsonDecode(raw);
    } on FormatException {
      return _status(res, 400, 'BadRequest', 'body is not valid JSON');
    }
    // DELETE dengan body: `dryRun` hanya dari body (lihat
    // [FakeMutation.dryRun]).
    final dry = req.method == 'DELETE' && raw.isNotEmpty
        ? FakeMutation._bodyDryRun(body)
        : FakeMutation._isEviction(req.method, uri)
        ? queryDry && FakeMutation._evictionBodyDryRun(body)
        : queryDry;
    if (req.method == 'PATCH' && !_patchTypes.contains(contentType)) {
      return _status(
        res,
        415,
        'UnsupportedMediaType',
        'the body of the request was in an unknown format',
      );
    }
    if (req.method == 'POST' && p.name == null) {
      return _create(res, p.type, p.namespace, body, dry);
    }
    if (p.name == null) {
      return _status(res, 405, 'MethodNotAllowed', 'collection not allowed');
    }
    final store = _objects[p.type]!;
    final key = '${p.namespace ?? ''}/${p.name}';
    final current = store[key];
    if (current == null) {
      return _status(
        res,
        404,
        'NotFound',
        '${p.type.plural} "${p.name}" not found',
        details: {'name': p.name, 'group': p.type.group, 'kind': p.type.plural},
      );
    }
    final meta = current['metadata'] as Map;
    Future<void> conflict() => _status(
      res,
      409,
      'Conflict',
      'Operation cannot be fulfilled on ${p.type.plural} "${p.name}": the '
          'object has been modified; please apply your changes to the latest '
          'version and try again',
      details: {'name': p.name, 'group': p.type.group, 'kind': p.type.plural},
    );
    // Prasyarat yang gagal, dengan pesan persis seperti API server (lab
    // k3s v1.31.5): uid diperiksa lebih dulu.
    String? preconditionFailure(Object? options) {
      final pre = options is Map ? options['preconditions'] : null;
      if (pre is! Map) return null;
      final what = 'Operation cannot be fulfilled on ${p.type.kind} '
          '"${p.name}"';
      if (pre['uid'] != null && pre['uid'] != meta['uid']) {
        return '$what: the UID in the precondition (${pre['uid']}) does not '
            'match the UID in record (${meta['uid']}). The object might have '
            'been deleted and then recreated';
      }
      if (pre['resourceVersion'] != null &&
          pre['resourceVersion'] != meta['resourceVersion']) {
        return '$what: the ResourceVersion in the precondition '
            '(${pre['resourceVersion']}) does not match the ResourceVersion '
            'in record (${meta['resourceVersion']}). The object might have '
            'been modified';
      }
      return null;
    }

    if (req.method == 'DELETE' ||
        (req.method == 'POST' && p.sub == 'eviction')) {
      if (p.sub != null && p.sub != 'eviction') return _notFoundResource(res);
      final options = req.method == 'DELETE'
          ? body
          : (body is Map ? body['deleteOptions'] : null);
      if (preconditionFailure(options) case final message?) {
        return _status(
          res,
          409,
          'Conflict',
          message,
          details: {'name': p.name, 'kind': p.type.kind},
        );
      }
      // Finalizer: objeknya tetap ada, hanya diberi deletionTimestamp,
      // sampai semua finalizer dilepas.
      final finalizers = meta['finalizers'];
      if (req.method == 'DELETE' && finalizers is List && finalizers.isNotEmpty) {
        final marked = jsonDecode(jsonEncode(current)) as Map<String, dynamic>;
        final m = marked['metadata'] as Map;
        m['deletionTimestamp'] ??=
            '${DateTime.now().toUtc().toIso8601String().split('.').first}Z';
        m['deletionGracePeriodSeconds'] ??= 0;
        if (!dry && meta['deletionTimestamp'] == null) {
          emit(p.type, marked, event: 'MODIFIED');
          return _json(res, _withKind(p.type, _objects[p.type]![key]!));
        }
        return _json(res, _withKind(p.type, marked));
      }
      // Pod dengan masa tenggang (seperti API server sungguhan): tetap ada
      // dengan deletionTimestamp sampai [finishDeletion].
      if (gracefulPods && p.type.plural == 'pods' && p.type.group.isEmpty) {
        final marked = jsonDecode(jsonEncode(current)) as Map<String, dynamic>;
        final m = marked['metadata'] as Map;
        final grace =
            (current['spec'] as Map?)?['terminationGracePeriodSeconds'] ?? 30;
        m['deletionTimestamp'] ??=
            '${DateTime.now().toUtc().toIso8601String().split('.').first}Z';
        m['deletionGracePeriodSeconds'] ??= grace;
        if (!dry && meta['deletionTimestamp'] == null) {
          emit(p.type, marked, event: 'MODIFIED');
          marked
            ..clear()
            ..addAll(_objects[p.type]![key]!);
        }
        return req.method == 'DELETE'
            ? _json(res, _withKind(p.type, marked))
            : _json(res, status: 201, {
                'kind': 'Status',
                'apiVersion': 'v1',
                'metadata': <String, dynamic>{},
                'status': 'Success',
              });
      }
      if (!dry) emit(p.type, current, event: 'DELETED');
      return req.method == 'DELETE'
          ? _json(res, _withKind(p.type, current))
          : _json(res, status: 201, {
              'kind': 'Status',
              'apiVersion': 'v1',
              'metadata': <String, dynamic>{},
              'status': 'Success',
            });
    }
    if (req.method != 'PATCH' && req.method != 'PUT') {
      return _status(res, 405, 'MethodNotAllowed', 'method not allowed');
    }
    final scale = p.sub == 'scale';
    // Scale (autoscaling/v1) menulis spec.replicas dengan omitempty: bernilai
    // 0 tidak ada di JSON-nya (dicek di lab k3s v1.31.5, 25 Des 2026).
    Map<String, dynamic> scaleSpecOf(Object? replicas) => {
      if (replicas != 0) 'replicas': replicas,
    };
    final ephemeral =
        p.sub == 'ephemeralcontainers' &&
        p.type.plural == 'pods' &&
        req.method == 'PATCH' &&
        !noEphemeralContainers;
    if (p.sub != null && !scale && !ephemeral && p.sub != 'status') {
      return _notFoundResource(res);
    }
    final view = scale
        ? <String, dynamic>{
            'kind': 'Scale',
            'apiVersion': 'autoscaling/v1',
            'metadata': {
              'name': meta['name'],
              'namespace': ?meta['namespace'],
              'resourceVersion': meta['resourceVersion'],
              'uid': meta['uid'],
            },
            'spec': scaleSpecOf(current['spec']?['replicas'] ?? 0),
          }
        : _withKind(p.type, current);
    Object? next;
    final added = <Map<String, dynamic>>[];
    if (ephemeral) {
      // Strategic merge: daftar digabung per nama; selain container debug
      // dan metadata (untuk prasyarat uid), patch-nya diabaikan.
      final had = [
        for (final c
            in (view['spec'] as Map?)?['ephemeralContainers'] as List? ??
                const [])
          (c as Map).cast<String, dynamic>(),
      ];
      final want = body is Map
          ? ((body['spec'] as Map?)?['ephemeralContainers'] as List? ??
                const [])
          : const [];
      for (final c in want) {
        final m = (c as Map).cast<String, dynamic>();
        final old = had.where((h) => h['name'] == m['name']).firstOrNull;
        if (old == null) {
          added.add(m);
        } else if (jsonEncode(old) != jsonEncode(m)) {
          return _status(
            res,
            422,
            'Invalid',
            'Pod "${p.name}" is invalid: spec.ephemeralContainers: '
                'Forbidden: existing ephemeral containers "${m['name']}" may '
                'not be changed',
            details: {
              'name': p.name,
              'kind': 'Pod',
              'causes': [
                {
                  'reason': 'FieldValueForbidden',
                  'field': 'spec.ephemeralContainers',
                },
              ],
            },
          );
        }
      }
      next = jsonDecode(jsonEncode(view)) as Map<String, dynamic>;
      (next as Map)['metadata'] = {
        ...(view['metadata'] as Map).cast<String, dynamic>(),
        if (body is Map && body['metadata'] is Map)
          ...(body['metadata'] as Map).cast<String, dynamic>(),
      };
      ((next['spec'] ??= <String, dynamic>{}) as Map)['ephemeralContainers'] =
          [...had, ...added];
    }
    try {
      next ??= req.method == 'PUT'
          ? body
          : contentType == 'application/json-patch+json'
          ? _jsonPatch(view, body, goEscaped: !_htmlChars.hasMatch(raw))
          : _mergePatch(view, body);
    } on _PatchFailed {
      // Seperti API server sungguhan (k3s v1.31, dicek di lab 24 Des 2026):
      // JSON patch yang gagal diterapkan (mis. `test` yang tidak cocok)
      // dijawab 422 dengan pesan umum, tanpa rincian operasinya.
      return _status(
        res,
        422,
        'Invalid',
        'the server rejected our request due to an error in our request',
        details: const {},
      );
    }
    if (next is! Map) {
      return _status(res, 400, 'BadRequest', 'body must be an object');
    }
    // uid tidak bisa diubah: patch yang membawa uid lain (objeknya sudah
    // diganti objek baru bernama sama) ditolak 422 seperti API server. Hanya
    // PATCH: jawaban PUT untuk uid lain tidak ditiru di sini (app tidak
    // mengirim PUT).
    final wantedUid = (next['metadata'] as Map?)?['uid'];
    if (!scale &&
        req.method == 'PATCH' &&
        wantedUid != null &&
        wantedUid != meta['uid']) {
      final cause = {
        'reason': 'FieldValueInvalid',
        'message': 'Invalid value: "$wantedUid": field is immutable',
        'field': 'metadata.uid',
      };
      return _status(
        res,
        422,
        'Invalid',
        '${p.type.kind}.${p.type.group} "${p.name}" is invalid: metadata.uid: '
            'Invalid value: "$wantedUid": field is immutable',
        details: {
          'name': p.name,
          'group': p.type.group,
          'kind': p.type.kind,
          'causes': [cause, cause],
        },
      );
    }
    // PUT tanpa resourceVersion = tanpa syarat; patch yang tidak menyentuhnya
    // mewarisi milik objek sekarang.
    final wanted = (next['metadata'] as Map?)?['resourceVersion'];
    if (wanted != null && wanted != meta['resourceVersion']) return conflict();
    final updated = scale
        ? (jsonDecode(jsonEncode(current)) as Map<String, dynamic>
            ..['spec'] = {
              ...?(current['spec'] as Map?)?.cast<String, dynamic>(),
              'replicas': (next['spec'] as Map?)?['replicas'] ?? 0,
            })
        : (Map<String, dynamic>.from(next)
            ..remove('kind')
            ..remove('apiVersion')
            ..['metadata'] = {
              ...(next['metadata'] as Map? ?? const {}).cast<String, dynamic>(),
              'name': meta['name'],
              'namespace': ?meta['namespace'],
              'uid': meta['uid'],
              'resourceVersion': meta['resourceVersion'],
            });
    if (ephemeral && !dry) {
      final status = (updated['status'] ??= <String, dynamic>{}) as Map;
      final list = [...(status['ephemeralContainerStatuses'] as List? ?? [])];
      for (final c in added) {
        final state = ephemeralState(c);
        if (state != null) {
          list.add({
            'name': c['name'],
            'image': c['image'],
            'ready': false,
            'restartCount': 0,
            'state': state,
          });
        }
      }
      status['ephemeralContainerStatuses'] = list;
    }
    if (!dry) emit(p.type, updated);
    final stored = dry ? updated : store[key]!;
    if (!scale) return _json(res, _withKind(p.type, stored));
    final m = stored['metadata'] as Map;
    return _json(res, {
      ...view,
      'metadata': {
        ...view['metadata'] as Map,
        'resourceVersion': m['resourceVersion'],
      },
      'spec': scaleSpecOf(stored['spec']?['replicas'] ?? 0),
    });
  }

  Future<void> _create(
    HttpResponse res,
    KubeResourceType type,
    String? namespace,
    Object? body,
    bool dry,
  ) {
    if (body is! Map || body['metadata'] is! Map) {
      return _status(res, 400, 'BadRequest', 'object has no metadata');
    }
    final o = jsonDecode(jsonEncode(body)) as Map<String, dynamic>;
    final meta = o['metadata'] as Map;
    final name = meta['name'];
    if (name is! String || name.isEmpty) {
      return _status(res, 422, 'Invalid', 'metadata.name: Required value');
    }
    if (type.namespaced) meta['namespace'] = namespace;
    if (_objects[type]!.containsKey('${namespace ?? ''}/$name')) {
      return _status(
        res,
        409,
        'AlreadyExists',
        '${type.plural} "$name" already exists',
        details: {'name': name, 'group': type.group, 'kind': type.plural},
      );
    }
    o
      ..remove('kind')
      ..remove('apiVersion');
    if (dry) return _json(res, status: 201, _withKind(type, o));
    emit(type, o, event: 'ADDED');
    return _json(
      res,
      status: 201,
      _withKind(type, _objects[type]!['${namespace ?? ''}/$name']!),
    );
  }

  /// JSON merge patch (RFC 7386); strategic diperlakukan sama.
  static Object? _mergePatch(Object? target, Object? patch) {
    if (patch is! Map) return patch;
    final out = target is Map
        ? Map<String, dynamic>.from(target)
        : <String, dynamic>{};
    patch.forEach((k, v) {
      if (v == null) {
        out.remove(k);
      } else {
        out['$k'] = _mergePatch(out[k], v);
      }
    });
    return out;
  }

  /// Nilai JSON sama secara makna: urutan kunci objek tidak berpengaruh.
  static bool _jsonEqual(Object? a, Object? b) {
    if (a is Map && b is Map) {
      return a.length == b.length &&
          a.keys.every((k) => b.containsKey(k) && _jsonEqual(a[k], b[k]));
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_jsonEqual(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b;
  }

  /// Karakter yang ditulis encoding/json Go sebagai `\u0026` dst. di
  /// dalam string (escape HTML aktif). Di luar string JSON tidak memuatnya.
  static final _htmlChars = RegExp('[&<>\u2028\u2029]');

  static bool _hasHtmlChars(Object? v) => switch (v) {
    String() => _htmlChars.hasMatch(v),
    Map() => v.values.any(_hasHtmlChars),
    List() => v.any(_hasHtmlChars),
    _ => false,
  };

  /// JSON patch (RFC 6902): `add`, `replace`, `remove`, `test`.
  ///
  /// `test` seperti evanphx/json-patch v4 di API server: objek dibandingkan
  /// per kunci (urutan tidak berpengaruh) dan daftar per elemen, tetapi
  /// nilai primitif sebagai byte. Dokumennya ditulis encoding/json Go, yang
  /// menulis `&`, `<`, `>`, U+2028, dan U+2029 dalam string sebagai
  /// `\u0026` dst., jadi string berisi karakter itu hanya sama bila body
  /// yang dikirim juga menuliskannya begitu ([goEscaped]: body mentahnya
  /// tidak memuat karakter itu apa adanya). Dicek di lab k3s v1.31.5,
  /// 25 Des 2026.
  static Object? _jsonPatch(
    Object? target,
    Object? ops, {
    required bool goEscaped,
  }) {
    if (ops is! List) throw const _PatchFailed('patch must be a list');
    var doc = jsonDecode(jsonEncode(target));
    for (final op in ops) {
      if (op is! Map) throw const _PatchFailed('bad operation');
      final path = '${op['path']}'
          .split('/')
          .skip(1)
          .map((s) => s.replaceAll('~1', '/').replaceAll('~0', '~'))
          .toList();
      if (path.isEmpty) throw const _PatchFailed('empty path');
      Object? parent = doc;
      for (final seg in path.take(path.length - 1)) {
        parent = parent is Map
            ? parent[seg]
            : parent is List
            ? parent[int.parse(seg)]
            : null;
        if (parent == null) throw _PatchFailed('path ${op['path']} missing');
      }
      final last = path.last;
      switch (op['op']) {
        case 'test':
          final v = parent is Map
              ? parent[last]
              : parent is List
              ? parent[int.parse(last)]
              : null;
          if (!_jsonEqual(v, op['value']) ||
              (!goEscaped && _hasHtmlChars(op['value']))) {
            throw _PatchFailed('test failed at ${op['path']}');
          }
        case 'add' || 'replace':
          if (parent is Map) {
            if (op['op'] == 'replace' && !parent.containsKey(last)) {
              throw _PatchFailed('path ${op['path']} missing');
            }
            parent[last] = op['value'];
          } else if (parent is List) {
            final i = last == '-' ? parent.length : int.parse(last);
            if (op['op'] == 'add') {
              parent.insert(i, op['value']);
            } else {
              parent[i] = op['value'];
            }
          }
        case 'remove':
          if (parent is Map) {
            if (parent.remove(last) == null) {
              throw _PatchFailed('path ${op['path']} missing');
            }
          } else if (parent is List) {
            parent.removeAt(int.parse(last));
          }
        default:
          throw _PatchFailed('unsupported op ${op['op']}');
      }
    }
    return doc;
  }

  // --- Log, exec, port-forward --------------------------------------------

  static final _podSub = RegExp(
    r'^/api/v1/namespaces/([^/]+)/pods/([^/]+)/(log|exec|attach|portforward)$',
  );

  Future<bool> _podStream(HttpRequest req) async {
    final m = _podSub.firstMatch(_uriOf(req).path);
    if (m == null || req.method != 'GET') return false;
    final res = req.response;
    if (m[3] == 'log') {
      res
        ..statusCode = 200
        ..headers.set(HttpHeaders.contentTypeHeader, 'text/plain')
        ..headers.chunkedTransferEncoding = true
        ..persistentConnection = false;
      final log = FakeLogStream(_uriOf(req), await res.detachSocket());
      logStreams.add(log);
      onLog?.call(log);
      return true;
    }
    if (stallUpgrades) {
      channels.add(
        FakeChannel(
          _uriOf(req),
          const [],
          await res.detachSocket(writeHeaders: false),
        ),
      );
      return true;
    }
    final key = req.headers.value('sec-websocket-key');
    if (key == null ||
        req.headers.value(HttpHeaders.upgradeHeader)?.toLowerCase() !=
            'websocket') {
      await _status(res, 400, 'BadRequest', 'Upgrade request required');
      return true;
    }
    // Seperti API server asli (teruji di k3s v1.31).
    if (m[3] == 'portforward' &&
        !(req.headers.value(HttpHeaders.acceptHeader) ?? '').contains('*/*')) {
      await _status(res, 406, 'NotAcceptable', 'only the following media '
          'types are accepted');
      return true;
    }
    final offered = [
      for (final v in req.headers['sec-websocket-protocol'] ?? const <String>[])
        ...v.split(',').map((s) => s.trim()),
    ];
    final chosen = chooseProtocol(offered);
    final headers = {
      'Upgrade': 'websocket',
      'Connection': 'Upgrade',
      'Sec-WebSocket-Accept': fakeWebSocketAccept(wrongAccept ? 'lain' : key),
      'Sec-WebSocket-Protocol': ?chosen,
    };
    final sock = await res.detachSocket(writeHeaders: false);
    sock.add(
      (BytesBuilder()
            ..add(
              latin1.encode(
                'HTTP/1.1 101 Switching Protocols\r\n'
                '${[for (final MapEntry(:key, :value) in headers.entries) '$key: $value\r\n' * (key == repeatedHeader ? 2 : 1)].join()}'
                '\r\n',
              ),
            )
            ..add(afterUpgrade))
          .takeBytes(),
    );
    final c = FakeChannel(_uriOf(req), offered, sock);
    channels.add(c);
    onChannel?.call(c);
    return true;
  }

  // --- GET / LIST / WATCH -------------------------------------------------

  ({KubeResourceType type, String? namespace, String? name})? _parse(
    String path,
  ) {
    final segs = path.split('/').where((s) => s.isNotEmpty).toList();
    String group;
    String version;
    List<String> rest;
    if (segs.length >= 3 && segs[0] == 'api') {
      group = '';
      version = segs[1];
      rest = segs.sublist(2);
    } else if (segs.length >= 4 && segs[0] == 'apis') {
      group = segs[1];
      version = segs[2];
      rest = segs.sublist(3);
    } else {
      return null;
    }
    String? ns;
    if (rest.length >= 3 && rest[0] == 'namespaces') {
      ns = Uri.decodeComponent(rest[1]);
      rest = rest.sublist(2);
    }
    if (rest.isEmpty || rest.length > 2) return null;
    final type = _types.where(
      (t) => t.group == group && t.version == version && t.plural == rest[0],
    );
    if (type.isEmpty) return null;
    return (
      type: type.first,
      namespace: ns,
      name: rest.length == 2 ? Uri.decodeComponent(rest[1]) : null,
    );
  }

  static bool _isWatch(Uri uri) {
    final w = uri.queryParameters['watch'];
    return w == 'true' || w == '1';
  }

  Map<String, dynamic> _withKind(KubeResourceType t, Map<String, dynamic> o) =>
      {'kind': t.kind, 'apiVersion': t.apiVersion, ...o};

  Iterable<Map<String, dynamic>> _matching(KubeResourceType t, String? ns) =>
      _objects[t]!.values.where(
        (o) => ns == null || (o['metadata'] as Map)['namespace'] == ns,
      );

  /// Apakah [o] cocok dengan `labelSelector`/`fieldSelector` di [q].
  static bool _selected(Map<String, dynamic> o, Map<String, String> q) {
    final labels = (o['metadata'] as Map)['labels'] as Map? ?? const {};
    // Pisah di koma, kecuali di dalam kurung `in (a,b)`.
    for (final part in (q['labelSelector'] ?? '').split(RegExp(r',(?![^(]*\))'))) {
      if (part.isEmpty) continue;
      final set = RegExp(r'^(\S+) (in|notin) \((.*)\)$').firstMatch(part);
      if (set != null) {
        final hit = set[3]!.split(',').contains(labels[set[1]]);
        if (hit != (set[2] == 'in')) return false;
      } else if (part.contains('=')) {
        final i = part.indexOf('=');
        if (labels[part.substring(0, i)] != part.substring(i + 1)) return false;
      } else if (part.startsWith('!')) {
        if (labels.containsKey(part.substring(1))) return false;
      } else if (!labels.containsKey(part)) {
        return false;
      }
    }
    for (final part in (q['fieldSelector'] ?? '').split(',')) {
      if (part.isEmpty) continue;
      final i = part.indexOf('=');
      Object? v = o;
      for (final k in part.substring(0, i).split('.')) {
        v = v is Map ? v[k] : null;
      }
      if ('${v ?? ''}' != part.substring(i + 1)) return false;
    }
    return true;
  }

  Future<void> _get(HttpRequest req) async {
    final p = _parse(_uriOf(req).path);
    if (p == null) return _notFoundResource(req.response);
    if (p.name != null) {
      final o = _objects[p.type]!['${p.namespace ?? ''}/${p.name}'];
      if (o == null) {
        return _status(
          req.response,
          404,
          'NotFound',
          '${p.type.plural} "${p.name}" not found',
          details: {
            'name': p.name,
            'group': p.type.group,
            'kind': p.type.plural,
          },
        );
      }
      return _json(req.response, _withKind(p.type, o));
    }
    if (forbiddenLists.contains(p.type.plural)) return _forbid(req);
    if (_isWatch(_uriOf(req))) {
      final status = failWatches[p.type.plural];
      if (status == 403) return _forbid(req);
      if (status != null) {
        return _status(req.response, status, 'InternalError', 'galat (tes)');
      }
      if (!p.type.supports('watch') || rejectWatch.contains(p.type.plural)) {
        return _status(
          req.response,
          405,
          'MethodNotAllowed',
          'the server does not allow this method on the requested resource',
        );
      }
      return _watch(req, p.type, p.namespace);
    }
    peakLists = math.max(peakLists, ++_lists);
    try {
      await _list(req, p.type, p.namespace);
    } finally {
      _lists--;
    }
  }

  Future<void> _expired(HttpResponse res) {
    expireResourceVersion = false;
    return _status(res, 410, 'Expired', 'too old resource version: 1 ($_rv)');
  }

  /// Snapshot LIST untuk `continue`. Aman tanpa menyalin karena [emit] tidak
  /// pernah mengubah map yang sudah tersimpan: ia selalu menyimpan salinan
  /// baru, sehingga map di snapshot tetap seperti saat LIST pertama.
  final _snapshots = <int, ({List<Map<String, dynamic>> items, String rv})>{};
  int _snapshotSeq = 0;

  int _snapshot(String? cont, List<Map<String, dynamic>> items, String rv) {
    if (cont != null && cont.isNotEmpty) return _parseContinue(cont)!.$1;
    final id = ++_snapshotSeq;
    _snapshots[id] = (items: items, rv: rv);
    return id;
  }

  /// (id snapshot, offset) dari token `continue`, atau null bila rusak.
  static (int, int)? _parseContinue(String cont) {
    try {
      final parts = utf8.decode(base64.decode(cont)).split(':');
      if (parts.length != 2) return null;
      final id = int.tryParse(parts[0]);
      final offset = int.tryParse(parts[1]);
      if (id == null || offset == null || offset < 0) return null;
      return (id, offset);
    } on FormatException {
      return null;
    }
  }

  Future<void> _list(HttpRequest req, KubeResourceType type, String? ns) async {
    final q = _uriOf(req).queryParameters;
    final cont = q['continue'];
    if (expireResourceVersion && cont != null && cont.isNotEmpty) {
      return _expired(req.response);
    }
    // Seperti API server asli: halaman lanjutan dibaca dari snapshot yang
    // sama (resourceVersion sama), tidak terpengaruh perubahan di antaranya.
    List<Map<String, dynamic>> all;
    String rv;
    var offset = 0;
    if (cont != null && cont.isNotEmpty) {
      final tok = _parseContinue(cont);
      if (tok == null) {
        return _status(
          req.response,
          400,
          'BadRequest',
          'continue key is not valid',
        );
      }
      final snap = _snapshots[tok.$1];
      if (snap == null) return _expired(req.response);
      all = snap.items;
      rv = snap.rv;
      offset = tok.$2;
    } else {
      all = _matching(type, ns).where((o) => _selected(o, q)).toList();
      rv = resourceVersion;
    }
    final limit = int.tryParse(q['limit'] ?? '') ?? 0;
    listLimits.add(limit);
    final end = limit > 0 && offset + limit < all.length
        ? offset + limit
        : all.length;
    final more = end < all.length;
    final body = utf8.encode(
      jsonEncode({
        'kind': '${type.kind}List',
        'apiVersion': type.apiVersion,
        'metadata': {
          'resourceVersion': rv,
          if (more)
            'continue': base64.encode(
              utf8.encode('${_snapshot(cont, all, rv)}:$end'),
            ),
          if (more) 'remainingItemCount': all.length - end,
        },
        'items': all.sublist(offset.clamp(0, all.length), end),
      }),
    );
    final res = req.response
      ..statusCode = 200
      ..headers.set(HttpHeaders.contentTypeHeader, 'application/json')
      ..contentLength = body.length;
    if (truncateNextList) {
      truncateNextList = false;
      final sock = await res.detachSocket();
      sock.add(body.sublist(0, body.length ~/ 2));
      await sock.flush();
      sock.destroy();
      return;
    }
    final drip = dripLists;
    final stall = stallListsAbove;
    if (drip != null || (stall != null && limit > stall)) {
      final sock = await res.detachSocket();
      var open = true;
      void end([_]) {
        if (open) stalledConnectionsClosed++;
        open = false;
        sock.destroy();
      }

      sock.listen((_) {}, onDone: end, onError: end, cancelOnError: true);
      sock.done.ignore();
      if (drip == null) {
        sock.add(body.sublist(0, body.length ~/ 2));
        return;
      }
      for (var i = 0; i < body.length && open; i += drip.$1) {
        sock.add(body.sublist(i, math.min(i + drip.$1, body.length)));
        await Future<void>.delayed(drip.$2);
      }
      return;
    }
    res.add(body);
    await res.close();
  }

  Future<void> _watch(
    HttpRequest req,
    KubeResourceType type,
    String? ns,
  ) async {
    final q = _uriOf(req).queryParameters;
    final rv = q['resourceVersion'];
    final fromStart = rv == null || rv.isEmpty || rv == '0';
    if ((expireResourceVersion || expireAllWatches) && !fromStart) {
      return _expired(req.response);
    }
    final res = req.response
      ..statusCode = 200
      ..headers.set(HttpHeaders.contentTypeHeader, 'application/json')
      ..headers.chunkedTransferEncoding = true
      ..persistentConnection = false;
    // Header dikirim segera (seperti API server asli).
    final Socket socket;
    try {
      socket = await res.detachSocket();
    } catch (_) {
      return;
    }
    final w = _Watch(type, ns, socket, q);
    _watches.add(w);
    socket.listen(
      (_) {},
      onDone: () => _forget(w),
      onError: (_) => _forget(w),
      cancelOnError: true,
    );
    socket.done.then((_) => _forget(w), onError: (_) => _forget(w));

    if (fromStart) {
      for (final o in _matching(type, ns).where((o) => _selected(o, q)).toList()) {
        _write(w, {'type': 'ADDED', 'object': _withKind(type, o)});
      }
    } else {
      final since = int.tryParse(rv) ?? 0;
      for (final e in _log.where((e) => e.rv > since).toList()) {
        _deliver(w, e);
      }
    }
    if (q['allowWatchBookmarks'] == 'true') {
      w.timers.add(
        Timer.periodic(bookmarkInterval, (_) {
          _write(w, {
            'type': 'BOOKMARK',
            'object': {
              'kind': type.kind,
              'apiVersion': type.apiVersion,
              'metadata': {'resourceVersion': resourceVersion},
            },
          });
        }),
      );
    }
    final timeout = int.tryParse(q['timeoutSeconds'] ?? '');
    if (timeout != null && timeout > 0) {
      w.timers.add(Timer(Duration(seconds: timeout), () => _endWatch(w)));
    }
  }

  void _deliver(_Watch w, _Event e) {
    if (e.kind != w.type) return;
    final ns = (e.object['metadata'] as Map)['namespace'];
    if (w.namespace != null && ns != w.namespace) return;
    if (!_selected(e.object, w.query)) return;
    _write(w, {'type': e.type, 'object': _withKind(e.kind, e.object)});
  }

  void _write(_Watch w, Map<String, dynamic> event) {
    if (w.closed) return;
    final data = utf8.encode('${jsonEncode(event)}\n');
    try {
      w.socket
        ..write('${data.length.toRadixString(16)}\r\n')
        ..add(data)
        ..write('\r\n');
    } catch (_) {
      _forget(w);
    }
  }

  /// Klien pergi / galat: lepas watch dan hancurkan socket-nya.
  void _forget(_Watch w, {bool destroy = true}) {
    if (w.closed) return;
    w.closed = true;
    for (final t in w.timers) {
      t.cancel();
    }
    _watches.remove(w);
    if (destroy) w.socket.destroy();
  }

  /// Server mengakhiri watch dengan rapi (chunk penutup).
  Future<void> _endWatch(_Watch w) async {
    if (w.closed) return;
    _forget(w, destroy: false);
    try {
      w.socket.write('0\r\n\r\n');
      await w.socket.flush();
      await w.socket.close();
    } catch (_) {
      w.socket.destroy();
    }
  }
}
