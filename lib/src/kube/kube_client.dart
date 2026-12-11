// Klien API Kubernetes native: permintaan JSON ber-auth, versi, discovery
// (aggregated v2 dengan jatuh ke per-group), dan pemeriksaan izin
// (SelfSubjectAccessReview).
//
// Setiap kegagalan dilempar sebagai [KubeFailure] (lihat `kube_errors.dart`).
// Token hanya dipakai di header `Authorization`; tidak pernah dilog atau masuk
// ke pesan galat.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'kube_credentials.dart';
import 'kube_errors.dart';
import 'kube_transport.dart';
import 'kubeconfig.dart';

/// Satu tipe sumber daya hasil discovery (mis. `apps/v1 deployments`).
class KubeResourceType {
  const KubeResourceType({
    required this.group,
    required this.version,
    required this.kind,
    required this.plural,
    required this.namespaced,
    this.verbs = const [],
  });

  /// '' untuk grup inti (core).
  final String group;
  final String version;
  final String kind;
  final String plural;
  final bool namespaced;
  final List<String> verbs;

  /// `v1` atau `apps/v1`.
  String get apiVersion => group.isEmpty ? version : '$group/$version';

  /// `/api/v1` atau `/apis/<group>/<version>`.
  String get apiPath =>
      group.isEmpty ? '/api/$version' : '/apis/$group/$version';

  /// Path koleksi (atau objek bila [name] diisi), opsional ber-namespace.
  String path({String? namespace, String? name}) {
    final ns = namespaced && namespace != null && namespace.isNotEmpty
        ? '/namespaces/${Uri.encodeComponent(namespace)}'
        : '';
    final n = name == null ? '' : '/${Uri.encodeComponent(name)}';
    return '$apiPath$ns/$plural$n';
  }

  bool supports(String verb) => verbs.contains(verb);

  @override
  bool operator ==(Object other) =>
      other is KubeResourceType &&
      other.group == group &&
      other.version == version &&
      other.plural == plural;

  @override
  int get hashCode => Object.hash(group, version, plural);

  @override
  String toString() => '$apiVersion $plural';
}

class KubeDiscovery {
  KubeDiscovery({
    required this.types,
    Set<String> groups = const {},
    this.unavailable = const [],
  }) : groups = {...groups, for (final t in types) t.group};

  /// Satu entri per tipe, versi pilihan (preferred) tiap grup.
  final List<KubeResourceType> types;

  /// Semua grup API yang diumumkan server ('' = core).
  final Set<String> groups;

  /// Group-version yang gagal dimuat (mis. API agregasi yang sedang mati).
  final List<String> unavailable;

  static const _openShiftGroups = {
    'route.openshift.io',
    'apps.openshift.io',
    'project.openshift.io',
  };

  bool get isOpenShift => groups.any(_openShiftGroups.contains);

  KubeResourceType? byPlural(String group, String plural) {
    for (final t in types) {
      if (t.group == group && t.plural == plural) return t;
    }
    return null;
  }
}

class KubeVersion {
  const KubeVersion({
    required this.gitVersion,
    required this.major,
    required this.minor,
  });

  final String gitVersion;
  final int major;
  final int minor;

  @override
  String toString() => gitVersion;
}

/// Body di atas ambang ini di-decode di isolate terpisah.
const kIsolateDecodeThreshold = 256 * 1024;

/// Decode JSON (UTF-8). Body besar diproses lewat `Isolate.run` agar UI
/// tidak tersendat.
Future<dynamic> decodeKubeJson(List<int> bytes) {
  if (bytes.length > kIsolateDecodeThreshold) {
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    return Isolate.run(() => _decode(data));
  }
  return Future.value(_decode(bytes));
}

dynamic _decode(List<int> bytes) => json.fuse(utf8).decode(bytes);

const _aggregatedAccept =
    'application/json;g=apidiscovery.k8s.io;v=v2;as=APIGroupDiscoveryList,'
    'application/json;g=apidiscovery.k8s.io;v=v2beta1;as=APIGroupDiscoveryList,'
    'application/json';

class KubeClient {
  KubeClient({
    required this.context,
    required this.transport,
    required this.credentials,
    this.requestTimeout = const Duration(seconds: 30),
  });

  final KubeContext context;
  final KubeTransport transport;
  final KubeCredentialProvider credentials;

  /// Batas waktu satu permintaan biasa (bukan watch/stream).
  final Duration requestTimeout;

  /// Kredensial terakhir yang sudah di-invalidate karena 401, agar beberapa
  /// permintaan paralel yang sama-sama kena 401 tidak memicu login berulang.
  KubeCredential? _rejected;

  HttpClient get _http => transport.httpClient;

  /// GET [path] (mis. `/api/v1/namespaces`) lalu decode JSON-nya.
  Future<Map<String, dynamic>> getJson(
    String path, {
    Map<String, String>? query,
  }) => _json('GET', path, query: query);

  Future<KubeVersion> version() async {
    final j = await _json('GET', '/version');
    final git = (j['gitVersion'] as String?) ?? '';
    int num(Object? v) =>
        int.tryParse(RegExp(r'\d+').stringMatch('${v ?? ''}') ?? '') ?? 0;
    var major = num(j['major']);
    var minor = num(j['minor']);
    if (major == 0) {
      // Beberapa distribusi mengosongkan major/minor; ambil dari gitVersion.
      final m = RegExp(r'v?(\d+)\.(\d+)').firstMatch(git);
      if (m != null) {
        major = int.parse(m[1]!);
        minor = int.parse(m[2]!);
      }
    }
    return KubeVersion(gitVersion: git, major: major, minor: minor);
  }

  Future<KubeDiscovery> discover() async {
    final core = await _json('GET', '/api', accept: _aggregatedAccept);
    if (core['kind'] == 'APIGroupDiscoveryList') {
      final groups = await _json('GET', '/apis', accept: _aggregatedAccept);
      if (groups['kind'] == 'APIGroupDiscoveryList') {
        final types = <KubeResourceType>[];
        final names = <String>{};
        for (final list in [core, groups]) {
          for (final g in (list['items'] as List? ?? const [])) {
            _parseAggregated(g as Map<String, dynamic>, types, names);
          }
        }
        return KubeDiscovery(types: types, groups: names);
      }
    }
    return _discoverLegacy();
  }

  void _parseAggregated(
    Map<String, dynamic> g,
    List<KubeResourceType> out,
    Set<String> names,
  ) {
    final group = (g['metadata']?['name'] as String?) ?? '';
    names.add(group);
    final versions = g['versions'] as List? ?? const [];
    if (versions.isEmpty) return;
    // Versi pertama adalah versi pilihan (preferred).
    final v = versions.first as Map<String, dynamic>;
    final version = v['version'] as String? ?? '';
    for (final r in (v['resources'] as List? ?? const [])) {
      final m = r as Map<String, dynamic>;
      final plural = m['resource'] as String? ?? '';
      if (plural.isEmpty || plural.contains('/')) continue;
      out.add(
        KubeResourceType(
          group: group,
          version: version,
          kind: (m['responseKind']?['kind'] as String?) ?? '',
          plural: plural,
          namespaced: m['scope'] == 'Namespaced',
          verbs: [...?(m['verbs'] as List?)?.cast<String>()],
        ),
      );
    }
  }

  Future<KubeDiscovery> _discoverLegacy() async {
    final core = await _json('GET', '/api/v1');
    final apis = await _json('GET', '/apis');
    final types = <KubeResourceType>[..._parseResourceList('', 'v1', core)];
    final names = <String>{''};
    final preferred = <(String, String)>[];
    for (final g in (apis['groups'] as List? ?? const [])) {
      final m = g as Map<String, dynamic>;
      final name = m['name'] as String? ?? '';
      names.add(name);
      final pv =
          m['preferredVersion']?['version'] as String? ??
          ((m['versions'] as List?)?.firstOrNull?['version'] as String?);
      if (pv != null) preferred.add((name, pv));
    }
    final unavailable = <String>[];
    final lists = await Future.wait([
      for (final (g, v) in preferred)
        _json('GET', '/apis/$g/$v').then<Map<String, dynamic>?>(
          (j) => j,
          onError: (Object e) {
            // API agregasi yang mati (mis. metrics-server) tidak boleh
            // menggagalkan seluruh discovery; galat auth tetap dilempar.
            if (e is KubeFailure && e.kind == KubeFailureKind.auth) throw e;
            unavailable.add('$g/$v');
            return null;
          },
        ),
    ]);
    for (var i = 0; i < preferred.length; i++) {
      final j = lists[i];
      if (j == null) continue;
      types.addAll(_parseResourceList(preferred[i].$1, preferred[i].$2, j));
    }
    return KubeDiscovery(types: types, groups: names, unavailable: unavailable);
  }

  Iterable<KubeResourceType> _parseResourceList(
    String group,
    String version,
    Map<String, dynamic> j,
  ) sync* {
    for (final r in (j['resources'] as List? ?? const [])) {
      final m = r as Map<String, dynamic>;
      final plural = m['name'] as String? ?? '';
      if (plural.isEmpty || plural.contains('/')) continue;
      yield KubeResourceType(
        group: group,
        version: version,
        kind: m['kind'] as String? ?? '',
        plural: plural,
        namespaced: m['namespaced'] == true,
        verbs: [...?(m['verbs'] as List?)?.cast<String>()],
      );
    }
  }

  /// Apakah pengguna boleh melakukan [verb] pada [type] (opsional di
  /// [namespace] / objek [name]) — lewat `SelfSubjectAccessReview`.
  Future<bool> can(
    String verb,
    KubeResourceType type, {
    String? namespace,
    String? name,
  }) async {
    final body = {
      'apiVersion': 'authorization.k8s.io/v1',
      'kind': 'SelfSubjectAccessReview',
      'spec': {
        'resourceAttributes': {
          'verb': verb,
          'group': type.group,
          'version': type.version,
          'resource': type.plural,
          'namespace': ?namespace,
          'name': ?name,
        },
      },
    };
    final j = await _json(
      'POST',
      '/apis/authorization.k8s.io/v1/selfsubjectaccessreviews',
      body: utf8.encode(jsonEncode(body)),
    );
    return j['status']?['allowed'] == true;
  }

  void close() => transport.close();

  // --- Inti permintaan ---------------------------------------------------

  Future<Map<String, dynamic>> _json(
    String method,
    String path, {
    Map<String, String>? query,
    List<int>? body,
    String accept = 'application/json',
  }) async {
    final open = <HttpClientRequest>[];
    try {
      final res = await _send(
        method,
        path,
        query: query,
        body: body,
        accept: accept,
        track: open.add,
      ).timeout(requestTimeout);
      final bytes = await _readAll(res).timeout(requestTimeout);
      final j = await decodeKubeJson(bytes);
      if (j is! Map<String, dynamic>) {
        throw const FormatException('bukan objek JSON');
      }
      return j;
    } catch (e) {
      // Batas waktu habis: putuskan permintaan yang masih menggantung.
      if (e is TimeoutException) {
        for (final r in open) {
          r.abort(e);
        }
      }
      throw describeKubeError(e, context: context);
    }
  }

  Uri _uri(String path, Map<String, String>? query) {
    final server = context.cluster.server;
    var base = server.path;
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    return server.replace(
      path: '$base$path',
      queryParameters: query == null || query.isEmpty ? null : query,
    );
  }

  /// Kirim permintaan; 401 → invalidate kredensial lalu ulang sekali.
  /// Status non-2xx dilempar sebagai [KubeApiException] (body sudah dibaca).
  Future<HttpClientResponse> _send(
    String method,
    String path, {
    Map<String, String>? query,
    List<int>? body,
    String accept = 'application/json',
    String contentType = 'application/json',
    void Function(HttpClientRequest)? track,
  }) async {
    final uri = _uri(path, query);
    for (var attempt = 0; ; attempt++) {
      final cred = await credentials.get();
      final req = await _http.openUrl(method, uri);
      track?.call(req);
      req.followRedirects = false;
      req.headers.set(HttpHeaders.acceptHeader, accept);
      req.headers.set(HttpHeaders.userAgentHeader, 'HegiKetok');
      final token = cred.token;
      if (token != null && token.isNotEmpty) {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      if (body != null) {
        req.headers.set(HttpHeaders.contentTypeHeader, contentType);
        req.contentLength = body.length;
        req.add(body);
      }
      final res = await req.close();
      if (res.statusCode == 401 && attempt == 0) {
        await res.drain<void>().catchError((_) {});
        if (!identical(cred, _rejected)) {
          _rejected = cred;
          credentials.invalidate();
        }
        continue;
      }
      if (res.statusCode < 200 || res.statusCode > 299) {
        throw await _apiError(res, _requestInfo(method, path, query));
      }
      return res;
    }
  }

  Future<KubeApiException> _apiError(
    HttpClientResponse res,
    KubeRequestInfo info,
  ) async {
    List<int> bytes;
    try {
      bytes = await _readAll(res).timeout(requestTimeout);
    } catch (_) {
      bytes = const [];
    }
    Map<String, dynamic>? status;
    String? text;
    try {
      final j = _decode(bytes);
      if (j is Map<String, dynamic> && j['kind'] == 'Status') status = j;
    } catch (_) {
      // Bukan JSON; simpan potongan teks saja.
    }
    if (status == null && bytes.isNotEmpty) {
      final s = utf8.decode(bytes, allowMalformed: true).trim();
      text = s.length > 300 ? s.substring(0, 300) : s;
    }
    return KubeApiException(
      res.statusCode,
      status: status,
      text: text,
      request: info,
    );
  }

  Future<Uint8List> _readAll(HttpClientResponse res) async {
    final b = BytesBuilder(copy: false);
    await for (final chunk in res) {
      b.add(chunk);
    }
    return b.takeBytes();
  }
}

/// Turunkan verb RBAC + resource/namespace/nama dari permintaan, untuk pesan
/// galat 403/404 yang jelas.
KubeRequestInfo _requestInfo(
  String method,
  String path,
  Map<String, String>? query,
) {
  final segs = path.split('/').where((s) => s.isNotEmpty).toList();
  String? group;
  var rest = const <String>[];
  if (segs.length >= 2 && segs[0] == 'api') {
    group = '';
    rest = segs.sublist(2);
  } else if (segs.length >= 3 && segs[0] == 'apis') {
    group = segs[1];
    rest = segs.sublist(3);
  }
  String? namespace;
  if (rest.length >= 3 && rest[0] == 'namespaces') {
    namespace = Uri.decodeComponent(rest[1]);
    rest = rest.sublist(2);
  }
  final resource = rest.isEmpty ? null : rest[0];
  final name = rest.length >= 2 ? Uri.decodeComponent(rest[1]) : null;
  final watch = query?['watch'] == 'true' || query?['watch'] == '1';
  final verb = switch (method) {
    'GET' when watch => 'watch',
    'GET' => name == null ? 'list' : 'get',
    'POST' => 'create',
    'PUT' => 'update',
    'PATCH' => 'patch',
    'DELETE' => name == null ? 'deletecollection' : 'delete',
    _ => method.toLowerCase(),
  };
  return KubeRequestInfo(
    verb: verb,
    group: group,
    resource: resource,
    namespace: namespace,
    name: name,
  );
}
