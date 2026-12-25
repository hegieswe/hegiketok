// Klien API Kubernetes native: permintaan JSON ber-auth, versi, discovery
// (aggregated v2 dengan jatuh ke per-group), dan pemeriksaan izin
// (SelfSubjectAccessReview), LIST bertahap (`limit` + `continue`), WATCH
// (stream JSON per baris), dan permintaan pengubah lewat satu pintu,
// [KubeClient.mutate], yang hanya mengirim dengan [AccessGrant] untuk target
// yang sama.
//
// Setiap kegagalan dilempar sebagai [KubeFailure] (lihat `kube_errors.dart`).
// Token hanya dipakai di header `Authorization`; tidak pernah dilog atau masuk
// ke pesan galat.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'kube_access.dart';
import 'kube_channel.dart';
import 'kube_credentials.dart';
import 'kube_errors.dart';
import 'kube_transport.dart';
import 'kubeconfig.dart';
import 'protection.dart';
import 'socket_bridge.dart';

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

  /// Resource yang sama, mungkin lewat versi API lain.
  bool sameResource(KubeResourceType other) =>
      other.group == group && other.plural == plural;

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

/// Satu halaman hasil LIST bertahap.
class KubeListPage {
  const KubeListPage({
    required this.items,
    required this.resourceVersion,
    required this.last,
  });

  final List<Map<String, dynamic>> items;

  /// resourceVersion daftar (sama untuk semua halaman satu LIST).
  final String resourceVersion;

  /// true pada halaman terakhir (tidak ada `continue`).
  final bool last;
}

enum KubeWatchType { added, modified, deleted, bookmark, error }

/// Satu event WATCH. Untuk [KubeWatchType.error], [object] berupa `Status`.
class KubeWatchEvent {
  const KubeWatchEvent(this.type, this.object);

  final KubeWatchType type;
  final Map<String, dynamic> object;

  static const _types = {
    'ADDED': KubeWatchType.added,
    'MODIFIED': KubeWatchType.modified,
    'DELETED': KubeWatchType.deleted,
    'BOOKMARK': KubeWatchType.bookmark,
    'ERROR': KubeWatchType.error,
  };

  /// Event dari satu baris JSON; null untuk tipe yang tidak dikenal.
  /// [FormatException] bila barisnya bukan event yang sah.
  static KubeWatchEvent? parse(String line) {
    final j = json.decode(line);
    if (j is! Map<String, dynamic>) {
      throw const FormatException('event watch bukan objek JSON');
    }
    final type = _types[j['type']];
    if (type == null) return null;
    final o = j['object'];
    if (o is! Map<String, dynamic>) {
      throw const FormatException('event watch tanpa objek');
    }
    return KubeWatchEvent(type, o);
  }
}

/// Uraikan body WATCH (JSON per baris) menjadi event. Baris boleh terbelah
/// antar-chunk dan satu chunk boleh berisi banyak baris; baris kosong dan
/// tipe yang tidak dikenal dilewati.
Stream<KubeWatchEvent> parseWatchLines(Stream<List<int>> body) => body
    .transform(utf8.decoder)
    .transform(const LineSplitter())
    .where((l) => l.trim().isNotEmpty)
    .map(KubeWatchEvent.parse)
    .where((e) => e != null)
    .cast<KubeWatchEvent>();

/// Bagian log yang diminta lewat [KubeClient.openLog].
class LogQuery {
  const LogQuery({
    this.container,
    this.follow = false,
    this.tailLines,
    this.sinceTime,
    this.previous = false,
  });

  /// null hanya sah untuk pod dengan satu container.
  final String? container;
  final bool follow;
  final int? tailLines;

  /// Baris sejak waktu ini (inklusif).
  final DateTime? sinceTime;

  /// Log container sebelum restart terakhir.
  final bool previous;

  Map<String, String> _toQuery() => {
    'timestamps': 'true',
    'container': ?container,
    if (follow) 'follow': 'true',
    'tailLines': ?tailLines?.toString(),
    'sinceTime': ?sinceTime?.toUtc().toIso8601String(),
    if (previous) 'previous': 'true',
  };
}

const _aggregatedAccept =
    'application/json;g=apidiscovery.k8s.io;v=v2;as=APIGroupDiscoveryList,'
    'application/json;g=apidiscovery.k8s.io;v=v2beta1;as=APIGroupDiscoveryList,'
    'application/json';

// --- Permintaan pengubah ---------------------------------------------------

final _lowerVerb = RegExp(r'^[a-z]+$');

/// Target izin untuk satu permintaan pengubah (aksi `mutate` atau
/// `destructive`). `KubeClient.mutate` membandingkannya byte demi byte
/// dengan target [AccessGrant], jadi keduanya harus memanggil fungsi ini
/// dengan argumen yang sama. Bentuknya:
///
///     <verb> <grup>/<versi>/<resource>/<subresource> <namespace>/<nama>
///
/// Setiap bagian di-percent-encode (`Uri.encodeComponent`), jadi garis miring
/// dan spasi di sebuah nama tidak bisa menggeser bagian lain. Grup inti,
/// tanpa subresource, dan resource tanpa namespace ditulis sebagai bagian
/// kosong; jumlah bagiannya selalu sama:
///
///     delete /v1/pods/ shop/api-0
///     patch apps/v1/deployments/scale shop/api
///     patch /v1/nodes/ /k3d-hegilab-agent-1
///
/// [verb] adalah verb HTTP/RBAC dalam huruf kecil (`patch`, `delete`,
/// `create`, `update`). [ArgumentError] bila [verb] bukan huruf kecil saja,
/// [namespace] diisi untuk resource tanpa namespace atau kosong untuk resource
/// ber-namespace, atau [name], [namespace], atau [subresource] kosong, `.`,
/// atau `..`.
///
/// Di Produksi yang harus diketik hanya [name] (lihat [KubeAccess.check]).
String mutationTarget(
  String verb,
  KubeResourceType type, {
  String? namespace,
  required String name,
  String? subresource,
}) {
  if (!_lowerVerb.hasMatch(verb)) throw ArgumentError('Verb tidak sah.');
  if (type.namespaced != (namespace != null)) {
    throw ArgumentError(
      type.namespaced
          ? '${type.kind} butuh namespace.'
          : '${type.kind} tidak ber-namespace.',
    );
  }
  final resource = [
    Uri.encodeComponent(type.group),
    kubeSegment(type.version),
    kubeSegment(type.plural),
    subresource == null ? '' : kubeSegment(subresource),
  ].join('/');
  final ns = namespace == null ? '' : kubeSegment(namespace);
  return '$verb $resource $ns/${kubeSegment(name)}';
}

/// Jenis body PATCH, menentukan `Content-Type`-nya.
enum PatchKind {
  /// JSON merge patch (RFC 7386): objek; `null` menghapus field.
  merge('application/merge-patch+json'),

  /// JSON patch (RFC 6902): daftar operasi.
  json('application/json-patch+json'),

  /// Strategic merge patch: hanya untuk tipe bawaan Kubernetes.
  strategic('application/strategic-merge-patch+json');

  const PatchKind(this.contentType);
  final String contentType;
}

/// JSON [value] seperti ditulis encoding/json Go (dan kubectl): `&`, `<`,
/// `>`, U+2028, dan U+2029 dalam string ditulis `\u0026` dst. Maknanya
/// sama dengan [jsonEncode], tetapi `test` JSON patch hanya cocok begini:
/// API server membandingkan nilai primitif sebagai byte dengan dokumen yang
/// ditulis Go, jadi template berisi `sh -c "a && b"` yang ditulis apa
/// adanya selalu ditolak (dicek di lab k3s v1.31.5, 25 Des 2026). Karakter
/// itu hanya bisa muncul di dalam string JSON, jadi menggantinya di teks
/// hasil [jsonEncode] aman. Lainnya sudah sama dengan Go ≥ 1.22 (`\b`,
/// `\f`, `\n`, `\r`, `\t`, `\u00xx`); Go lebih lama menulis `\b` dan
/// `\f` sebagai `\u0008`/`\u000c`, yang berarti `test` atas string berisi
/// karakter itu ditolak (gagal tertutup).
String goJsonEncode(Object? value) => jsonEncode(value).replaceAllMapped(
  _goEscaped,
  (m) => switch (m[0]!) {
    '&' => r'\u0026',
    '<' => r'\u003c',
    '>' => r'\u003e',
    '\u2028' => r'\u2028',
    _ => r'\u2029',
  },
);

final _goEscaped = RegExp('[&<>\u2028\u2029]');

/// Satu permintaan pengubah untuk [KubeClient.mutate]: satu objek, satu
/// metode. Dibuat lewat konstruktor bernamanya, yang menolak
/// ([ArgumentError]) permintaan tanpa prasyarat: hapus, eviction, dan patch
/// butuh `uid` atau `resourceVersion`, dan nama objek baru di body harus sama
/// dengan [name].
class MutationRequest {
  MutationRequest._(
    this.method,
    this.type, {
    required this.namespace,
    required this.name,
    required this.subresource,
    required Object? body,
    required this.verb,
    this.patch,
    Map<String, String> query = const {},
  }) : query = Map.unmodifiable(query),
       // Dibekukan saat dibuat, di panggilan yang sama dengan pemeriksaan
       // konstruktornya: mengubah map asal sesudahnya tidak mengubah yang
       // dikirim.
       bodyText = body == null ? null : goJsonEncode(body),
       // API server mengabaikan `?dryRun=All` pada DELETE yang membawa body
       // `DeleteOptions` dan benar-benar menghapus (dicek di lab k3s
       // v1.31): dry-run-nya ditulis juga di body, seperti kubectl. Eviction
       // juga, di `deleteOptions`-nya (seperti `kubectl drain`), walau di lab
       // k3s v1.31.5 query saja sudah cukup untuk eviction.
       _dryRunBodyText = _dryRunBody(method, subresource, body);

  static String? _dryRunBody(String method, String? sub, Object? body) {
    if (body == null) return null;
    if (method == 'DELETE' && body is Map) {
      return goJsonEncode({...body, 'dryRun': const ['All']});
    }
    if (method == 'POST' && sub == 'eviction' && body is Map) {
      final options = body['deleteOptions'];
      return goJsonEncode({
        ...body,
        'deleteOptions': {
          if (options is Map) ...options,
          'dryRun': const ['All'],
        },
      });
    }
    return goJsonEncode(body);
  }

  static bool _patchGuarded(Object body) {
    bool filled(Object? v) => v is String && v.isNotEmpty;
    if (body is List) {
      return body.any(
        (op) =>
            op is Map &&
            op['op'] == 'test' &&
            const {
              '/metadata/resourceVersion',
              '/metadata/uid',
            }.contains(op['path']) &&
            filled(op['value']),
      );
    }
    final meta = (body as Map)['metadata'];
    return meta is Map &&
        (filled(meta['uid']) || filled(meta['resourceVersion']));
  }

  /// PATCH [body] ke objek (atau [subresource]-nya, mis. `scale`). Body
  /// [PatchKind.json] berupa daftar operasi, selain itu objek.
  ///
  /// Body wajib membawa prasyarat, supaya patch hanya berlaku untuk objek
  /// yang dilihat: `metadata.uid` atau `metadata.resourceVersion` (merge,
  /// strategic), atau operasi `test` pada `/metadata/resourceVersion` atau
  /// `/metadata/uid` (JSON patch). [unconditional] melepas syarat itu secara
  /// sadar.
  factory MutationRequest.patch(
    KubeResourceType type, {
    String? namespace,
    required String name,
    String? subresource,
    required Object body,
    PatchKind patch = PatchKind.merge,
    Map<String, String> query = const {},
    bool unconditional = false,
  }) {
    if (patch == PatchKind.json ? body is! List : body is! Map) {
      throw ArgumentError('Bentuk body tidak cocok dengan jenis patch-nya.');
    }
    if (!unconditional && !_patchGuarded(body)) {
      throw ArgumentError(
        'Patch butuh prasyarat metadata.uid atau metadata.resourceVersion.',
      );
    }
    return MutationRequest._(
      'PATCH',
      type,
      namespace: namespace,
      name: name,
      subresource: subresource,
      body: body,
      patch: patch,
      query: query,
      verb: 'patch',
    );
  }

  /// POST objek baru bernama [name] ke koleksinya (tanpa [subresource]),
  /// atau POST ke [subresource] objek [name]. Objek baru wajib bernama
  /// persis [name] di `metadata.name` (tanpa `generateName`): izinnya untuk
  /// nama itu.
  factory MutationRequest.create(
    KubeResourceType type, {
    String? namespace,
    required String name,
    String? subresource,
    required Map<String, dynamic> body,
    Map<String, String> query = const {},
  }) {
    final meta = body['metadata'];
    if (subresource == null && (meta is! Map || meta['name'] != name)) {
      throw ArgumentError('Objek baru harus bernama sama dengan targetnya.');
    }
    return MutationRequest._(
      'POST',
      type,
      namespace: namespace,
      name: name,
      subresource: subresource,
      body: body,
      query: query,
      verb: 'create',
    );
  }

  /// DELETE objek, hanya bila masih objek yang sama: [uid] (objek pengganti
  /// bernama sama ditolak) dan/atau [resourceVersion] (objek yang berubah
  /// ditolak); minimal satu wajib. [propagation]: `Background`,
  /// `Foreground`, atau `Orphan`.
  factory MutationRequest.delete(
    KubeResourceType type, {
    String? namespace,
    required String name,
    String? uid,
    String? resourceVersion,
    String propagation = 'Background',
  }) {
    if (!const {'Background', 'Foreground', 'Orphan'}.contains(propagation)) {
      throw ArgumentError('Propagasi hapus tidak dikenal.');
    }
    return MutationRequest._(
      'DELETE',
      type,
      namespace: namespace,
      name: name,
      subresource: null,
      body: {
        'apiVersion': 'v1',
        'kind': 'DeleteOptions',
        'propagationPolicy': propagation,
        'preconditions': _preconditions(uid, resourceVersion),
      },
      verb: 'delete',
    );
  }

  /// Eviction pod (seperti drain): POST `pods/<name>/eviction`, menghormati
  /// PodDisruptionBudget. Prasyaratnya seperti [MutationRequest.delete].
  factory MutationRequest.evict({
    required String namespace,
    required String name,
    String? uid,
    String? resourceVersion,
  }) => MutationRequest._(
    'POST',
    _podType,
    namespace: namespace,
    name: name,
    subresource: 'eviction',
    body: {
      'apiVersion': 'policy/v1',
      'kind': 'Eviction',
      'metadata': {'name': name, 'namespace': namespace},
      'deleteOptions': {'preconditions': _preconditions(uid, resourceVersion)},
    },
    verb: 'create',
  );

  static const _podType = KubeResourceType(
    group: '',
    version: 'v1',
    kind: 'Pod',
    plural: 'pods',
    namespaced: true,
  );

  static Map<String, String> _preconditions(String? uid, String? rv) {
    if ((uid == null || uid.isEmpty) && (rv == null || rv.isEmpty)) {
      throw ArgumentError('Butuh uid atau resourceVersion sebagai prasyarat.');
    }
    return {
      if (uid != null && uid.isNotEmpty) 'uid': uid,
      if (rv != null && rv.isNotEmpty) 'resourceVersion': rv,
    };
  }

  /// Metode HTTP: `PATCH`, `PUT`, `POST`, atau `DELETE`.
  final String method;
  final KubeResourceType type;
  final String? namespace;
  final String name;
  final String? subresource;

  /// Body persis seperti yang akan dikirim (JSON), dibekukan saat
  /// permintaan dibuat; null = tanpa body.
  final String? bodyText;

  /// Body untuk dry-run: [bodyText], kecuali DELETE dan eviction yang
  /// membawa `dryRun: ["All"]` di `DeleteOptions`-nya.
  final String? _dryRunBodyText;

  /// Salinan baru [bodyText] yang sudah di-decode: mengubahnya tidak
  /// mengubah permintaan.
  Object? get body => bodyText == null ? null : jsonDecode(bodyText!);

  /// Hanya untuk PATCH.
  final PatchKind? patch;

  /// Parameter tambahan (mis. `fieldManager`). `dryRun` tidak boleh ada di
  /// sini: diatur lewat [KubeClient.mutate].
  final Map<String, String> query;

  /// Verb RBAC untuk [mutationTarget]: `patch`, `update`, `create`, `delete`.
  final String verb;

  /// Path API: koleksi untuk objek baru, selain itu objeknya (dan
  /// [subresource]-nya). [ArgumentError] untuk segmen kosong, `.`, `..`.
  String get _path {
    final ns = type.namespaced && namespace != null
        ? '/namespaces/${kubeSegment(namespace!)}'
        : '';
    final collection = '${type.apiPath}$ns/${kubeSegment(type.plural)}';
    if (method == 'POST' && subresource == null) return collection;
    final sub = subresource == null ? '' : '/${kubeSegment(subresource!)}';
    return '$collection/${kubeSegment(name)}$sub';
  }
}

/// Hasil [KubeClient.mutate] yang dijawab 2xx.
class MutationResult {
  const MutationResult({
    required this.object,
    required this.warnings,
    required this.dryRun,
  });

  /// Objek dari jawaban server (hasil dry-run: objek seandainya
  /// diterapkan); null bila body jawabannya tidak terbaca walau statusnya
  /// berhasil.
  final Map<String, dynamic>? object;

  /// Teks header `Warning` dari server (tanpa kode dan tanda kutip),
  /// berurutan.
  final List<String> warnings;
  final bool dryRun;
}

/// Teks peringatan dari header `Warning` (`299 - "teks"`; satu nilai bisa
/// memuat beberapa, dipisah koma). Nilai yang tidak berbentuk begitu dipakai
/// apa adanya.
List<String> _warningsOf(HttpHeaders headers) {
  final out = <String>[];
  for (final v in headers['warning'] ?? const <String>[]) {
    final found = _warningValue.allMatches(v).toList();
    if (found.isEmpty) {
      final t = v.trim();
      if (t.isNotEmpty) out.add(t);
      continue;
    }
    for (final m in found) {
      out.add(m[1]!.replaceAllMapped(_escaped, (e) => e[1]!));
    }
  }
  return out;
}

final _warningValue = RegExp(r'\d{3}\s+\S+\s+"((?:[^"\\]|\\.)*)"');
final _escaped = RegExp(r'\\(.)');

/// Pemakaian satu [AccessGrant] di [KubeClient.mutate].
class _MutationUse {
  /// Sidik permintaan yang dry-run-nya terakhir berhasil.
  String? checked;

  /// Permintaan nyata sudah dicoba: izin habis.
  bool spent = false;
}

final _mutationUses = Expando<_MutationUse>('mutasi');

class KubeClient {
  KubeClient({
    required this.context,
    required this.transport,
    required this.credentials,
    this.requestTimeout = const Duration(seconds: 30),
    this.watchIdleTimeout = const Duration(seconds: 150),
    this.channelPingInterval = const Duration(seconds: 30),
  });

  final KubeContext context;
  final KubeTransport transport;
  final KubeCredentialProvider credentials;

  /// Batas waktu satu permintaan biasa (bukan watch/stream). Tidak termasuk
  /// waktu memperoleh kredensial (plugin exec punya batasnya sendiri).
  final Duration requestTimeout;

  /// Watch yang tidak menerima satu byte pun selama ini dianggap mati
  /// (koneksi putus diam-diam). Watch selalu meminta BOOKMARK, yang dikirim
  /// API server kira-kira tiap menit, jadi watch sehat tidak pernah diam
  /// selama ini.
  final Duration watchIdleTimeout;

  /// Selang ping kanal exec/port-forward; kanal yang tidak menjawab selama
  /// selang berikutnya dianggap putus.
  final Duration channelPingInterval;

  /// Batas waktu per group-version saat discovery jalur lama.
  static const groupDiscoveryTimeout = Duration(seconds: 10);

  /// Permintaan discovery jalur lama yang berjalan serentak, dan batas waktu
  /// seluruhnya (sisanya dilaporkan tidak tersedia).
  static const discoveryConcurrency = 8;
  static const discoveryBudget = Duration(seconds: 60);

  /// Batas waktu satu halaman LIST yang datanya masih terus mengalir.
  static const listPageCap = Duration(minutes: 5);

  /// Halaman LIST tidak diperkecil di bawah ini.
  static const _minPageSize = 50;

  /// Giliran LIST awal untuk store (satu per namespace): memilih puluhan
  /// namespace tidak membuka puluhan LIST sekaligus.
  final listGate = KubeGate(6);

  /// Giliran membuka log: workload berpuluh pod tidak membuka semuanya
  /// sekaligus. Dilepas begitu [openLog] memanggil `onOpen` atau gagal.
  final logGate = KubeGate(6);

  /// Batas waktu memperoleh kredensial (plugin exec 120 dtk + cadangan).
  static const credentialTimeout = Duration(seconds: 130);

  /// Hasil tiap permintaan bagi keadaan koneksi: null = server menjawab (juga
  /// bila jawabannya 403/404/5xx), selain itu kegagalan jaringan, TLS, atau
  /// kredensial. Tidak dipanggil lagi setelah [close].
  void Function(KubeFailure? failure)? onOutcome;
  bool _closed = false;

  /// Pemutus tiap log dan kanal yang terbuka atau sedang dibuka. Kanal sudah
  /// lepas dari HttpClient, jadi menutup transport saja tidak memutusnya.
  final _streams = <void Function()>{};

  /// Permintaan yang batas waktunya masih berjalan. [close] mengakhirinya
  /// sendiri: yang koneksinya masih dibuka tidak ikut putus bersama HttpClient
  /// dan akan bertahan sampai batas waktunya habis.
  final _pending = <_Deadline>{};

  static KubeFailure get _closedFailure => KubeFailure(
    KubeFailureKind.other,
    'Sambungan ke cluster ini sudah ditutup.',
    hint: 'Buka lagi setelah cluster tersambung.',
  );

  /// [KubeFailure] untuk [e], sekaligus melaporkannya ke [onOutcome].
  KubeFailure _fail(Object e) {
    final f = describeKubeError(e, context: context);
    switch (f.kind) {
      case KubeFailureKind.unreachable ||
          KubeFailureKind.tls ||
          KubeFailureKind.auth:
        if (!_closed) onOutcome?.call(f);
      default:
    }
    return f;
  }

  /// Seperti [_fail], untuk membuka log, exec, atau port-forward pod [pod].
  /// API server meneruskan ketiganya ke kubelet, jadi setelah permintaannya
  /// terkirim ([sent]) diam atau putus bisa berarti node-nya yang mati: itu
  /// bukan kabar tentang cluster, dan tidak dilaporkan ke [onOutcome].
  KubeFailure _failStream(Object e, String pod, {required bool sent}) {
    final f = describeKubeError(e, context: context);
    if (!sent || f.kind != KubeFailureKind.unreachable) return _fail(f);
    if (e is! TimeoutException) return f;
    return KubeFailure(
      KubeFailureKind.unreachable,
      'Node tempat pod "$pod" berjalan tidak menjawab dalam batas waktu.',
      hint:
          'Kubelet di node itu mungkin mati atau terputus dari API server. '
          'Periksa keadaan node-nya, lalu coba lagi.',
    );
  }

  void _answered() {
    if (!_closed) onOutcome?.call(null);
  }

  /// Jam lokal; diganti di tes.
  DateTime Function() localClock = DateTime.now;

  /// Selisih jam server terhadap jam lokal (server − lokal), dari header
  /// `Date` respons terakhir; null bila server tidak mengirimnya.
  Duration? get clockOffset => _clockOffset;
  Duration? _clockOffset;

  HttpClient get _http => transport.httpClient;

  /// GET [path] (mis. `/api/v1/namespaces`) lalu decode JSON-nya. Begitu
  /// [cancel] selesai, permintaannya diputus dan galat dilempar.
  Future<Map<String, dynamic>> getJson(
    String path, {
    Map<String, String>? query,
    Future<void>? cancel,
  }) {
    if (cancel == null) return _json('GET', path, query: query);
    final abort = _Abort();
    var done = false;
    unawaited(
      cancel.then((_) {
        if (!done) abort.fire();
      }),
    );
    return abort
        .guard(_json('GET', path, query: query, abort: abort))
        .whenComplete(() => done = true);
  }

  Future<KubeVersion> version() => _parsing(() async {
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
  });

  /// Jalankan [f]; galat bentuk JSON (TypeError dsb.) menjadi [KubeFailure].
  Future<T> _parsing<T>(Future<T> Function() f) async {
    try {
      return await f();
    } on KubeFailure {
      rethrow;
    } catch (e) {
      throw describeKubeError(e, context: context);
    }
  }

  /// Jenis resource server ini: satu entri per (grup, plural). Grup yang
  /// melayani beberapa versi digabung — versi pilihan server didahulukan,
  /// versi lain hanya untuk tipe yang tidak ada di sana.
  Future<KubeDiscovery> discover() => _parsing(() async {
    final core = await _json('GET', '/api', accept: _aggregatedAccept);
    if (core['kind'] == 'APIGroupDiscoveryList') {
      Map<String, dynamic>? groups;
      try {
        groups = await _json('GET', '/apis', accept: _aggregatedAccept);
      } on KubeFailure catch (e) {
        // Mis. proxy yang tersandung header Accept aggregated: coba jalur
        // lama. Kredensial yang ditolak tetap dilempar.
        if (e.kind == KubeFailureKind.auth) rethrow;
      }
      if (groups?['kind'] == 'APIGroupDiscoveryList') {
        final types = <KubeResourceType>[];
        final names = <String>{};
        final unavailable = <String>[];
        for (final list in [core, groups!]) {
          for (final g in (list['items'] as List? ?? const [])) {
            _parseAggregated(
              g as Map<String, dynamic>,
              types,
              names,
              unavailable,
            );
          }
        }
        return KubeDiscovery(
          types: types,
          groups: names,
          unavailable: unavailable,
        );
      }
    }
    return _discoverLegacy();
  });

  void _parseAggregated(
    Map<String, dynamic> g,
    List<KubeResourceType> out,
    Set<String> names,
    List<String> unavailable,
  ) {
    final group = (g['metadata']?['name'] as String?) ?? '';
    names.add(group);
    final seen = <String>{};
    // Urutan versi dari server = urutan pilihan (preferred dulu).
    for (final x in (g['versions'] as List? ?? const [])) {
      final v = x as Map<String, dynamic>;
      final version = v['version'] as String? ?? '';
      if (v['freshness'] == 'Stale') {
        // Server agregasinya tidak menjawab: isinya (bila ada) sudah basi.
        unavailable.add(group.isEmpty ? version : '$group/$version');
        continue;
      }
      for (final r in (v['resources'] as List? ?? const [])) {
        final m = r as Map<String, dynamic>;
        final plural = m['resource'] as String? ?? '';
        if (plural.isEmpty || plural.contains('/') || !seen.add(plural)) {
          continue;
        }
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
  }

  /// Discovery satu permintaan per group-version (server lama, atau proxy yang
  /// menghalangi bentuk aggregated). Cluster OpenShift bisa punya ±90 grup:
  /// permintaannya dibatasi [discoveryConcurrency] agar tidak membuka puluhan
  /// koneksi sekaligus.
  Future<KubeDiscovery> _discoverLegacy() async {
    final core = await _json('GET', '/api/v1');
    final apis = await _json('GET', '/apis');
    final names = <String>{''};
    // (grup, versi) per grup, versi pilihan dulu.
    final wanted = <List<(String, String)>>[];
    for (final g in (apis['groups'] as List? ?? const [])) {
      final m = g as Map<String, dynamic>;
      final name = m['name'] as String? ?? '';
      names.add(name);
      final preferred = m['preferredVersion']?['version'] as String?;
      wanted.add([
        for (final v in {
          ?preferred,
          for (final v in (m['versions'] as List? ?? const []))
            ?(v as Map<String, dynamic>)['version'] as String?,
        })
          (name, v),
      ]);
    }

    final results = <(String, String), Map<String, dynamic>>{};
    final clock = Stopwatch()..start();
    Future<List<(String, String)>> load(List<(String, String)> jobs) async {
      final again = <(String, String)>[];
      var next = 0;
      Future<void> worker() async {
        while (next < jobs.length && clock.elapsed < discoveryBudget) {
          final job = jobs[next++];
          try {
            results[job] = await _json(
              'GET',
              '/apis/${job.$1}/${job.$2}',
              timeout: groupDiscoveryTimeout,
            );
          } on KubeFailure catch (e) {
            // API agregasi yang mati (mis. metrics-server) tidak boleh
            // menggagalkan seluruh discovery; galat auth tetap dilempar.
            if (e.kind == KubeFailureKind.auth) {
              next = jobs.length;
              rethrow;
            }
            if (e.kind != KubeFailureKind.forbidden &&
                e.kind != KubeFailureKind.notFound) {
              again.add(job);
            }
          }
        }
      }

      await Future.wait([
        for (var i = 0; i < discoveryConcurrency; i++) worker(),
      ]);
      return again;
    }

    // Versi pilihan semua grup dulu: bila waktunya habis, yang terlewat
    // hanyalah versi tambahan.
    final again = await load([
      for (final g in wanted) ...g.take(1),
      for (final g in wanted) ...g.skip(1),
    ]);
    if (again.isNotEmpty) await load(again);

    final types = <KubeResourceType>[..._parseResourceList('', 'v1', core)];
    final unavailable = <String>[];
    for (final g in wanted) {
      final seen = <String>{};
      for (final job in g) {
        final j = results[job];
        if (j == null) {
          unavailable.add('${job.$1}/${job.$2}');
          continue;
        }
        for (final t in _parseResourceList(job.$1, job.$2, j)) {
          if (seen.add(t.plural)) types.add(t);
        }
      }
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

  /// Apakah pengguna boleh melakukan [verb] pada [type] (opsional
  /// [subresource]-nya, di [namespace] / objek [name]) — lewat
  /// `SelfSubjectAccessReview`.
  Future<bool> can(
    String verb,
    KubeResourceType type, {
    String? subresource,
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
          'subresource': ?subresource,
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

  /// Satu-satunya pintu untuk POST (selain [can]), PUT, PATCH, dan DELETE.
  ///
  /// [grant] harus izin `mutate` atau `destructive` untuk
  /// `mutationTarget(r.verb, r.type, namespace: r.namespace, name: r.name,
  /// subresource: r.subresource)`; selain itu [AccessDenied] dilempar
  /// sebelum ada byte yang terkirim.
  ///
  /// Satu izin untuk satu perubahan, dalam dua langkah:
  /// 1. `dryRun: true` (`?dryRun=All`, pada DELETE juga di body): yang
  ///    pertama memakai izinnya ([AccessGrant.consume], jadi harus dalam
  ///    30 detik sejak izin keluar); berikutnya hanya memeriksa ulang
  ///    ([AccessGrant.recheck]).
  /// 2. `dryRun: false`: hanya setelah dry-run yang berhasil untuk
  ///    permintaan yang persis sama (metode, path, query, body) dengan izin
  ///    ini. Sekali saja, apa pun hasilnya: sesudahnya izin ini tidak bisa
  ///    dipakai lagi, juga untuk dry-run. Jeda untuk pengguna melihat hasil
  ///    dry-run tidak dibatasi umur izin, tetapi tingkat, mode hanya-baca
  ///    global, dan server/jalur diperiksa lagi.
  ///
  /// Tepat sebelum header tiap percobaan dikirim (login bisa lama) izinnya
  /// diperiksa ulang. 401 berarti server belum memproses body: login ulang
  /// dan kirim sekali lagi. Putus atau batas waktu habis setelah permintaan
  /// nyata terkirim tetapi sebelum status diterima → [MutationUncertain];
  /// permintaan itu tidak pernah diulang. Jawaban non-2xx → [KubeFailure]
  /// (409 konflik, 422 dengan [KubeFailure.causes], 429 dengan
  /// [KubeFailure.retryAfter]).
  Future<MutationResult> mutate(
    MutationRequest r, {
    required AccessGrant grant,
    required bool dryRun,
  }) async {
    if (grant.action != KubeAction.mutate &&
        grant.action != KubeAction.destructive) {
      throw _wrongAction;
    }
    final target = mutationTarget(
      r.verb,
      r.type,
      namespace: r.namespace,
      name: r.name,
      subresource: r.subresource,
    );
    if (target != grant.target) throw _wrongTarget;
    if (r.query.containsKey('dryRun')) {
      throw ArgumentError('dryRun diatur lewat parameter dryRun.');
    }
    final path = r._path;
    final contentType = r.patch?.contentType ?? 'application/json';
    final text = r.bodyText;
    final sorted = r.query.keys.toList()..sort();
    final fingerprint = jsonEncode([
      r.method,
      path,
      [for (final k in sorted) '$k=${r.query[k]}'],
      contentType,
      text,
    ]);

    // Sambungan yang sudah ditutup: tidak ada yang dikirim, dan izinnya
    // tidak terpakai.
    if (_closed) throw _closedDenied;
    final use = _mutationUses[grant];
    if (dryRun) {
      if (use == null) {
        grant.consume(grant.action);
        _mutationUses[grant] = _MutationUse();
      } else if (use.spent) {
        throw _grantSpent;
      } else {
        // Dry-run yang terakhir yang berlaku: bila yang ini gagal, permintaan
        // nyata tidak boleh bersandar pada dry-run lama yang berhasil.
        use.checked = null;
        grant.recheck();
      }
    } else {
      if (use == null || use.spent) {
        throw use == null ? _noDryRun : _grantSpent;
      }
      if (use.checked != fingerprint) throw _noDryRun;
      use.spent = true;
      grant.recheck();
    }

    var sent = false;
    try {
      final (res, d) = await _send(
        r.method,
        path,
        query: {...r.query, if (dryRun) 'dryRun': 'All'},
        body: switch (dryRun ? r._dryRunBodyText : text) {
          final t? => utf8.encode(t),
          null => null,
        },
        contentType: contentType,
        timeout: requestTimeout,
        // Tiap percobaan (juga setelah 401) mulai dari "belum terkirim".
        onDeadline: (_) => sent = false,
        beforeSend: () {
          grant.recheck();
          sent = true;
        },
      );
      final warnings = _warningsOf(res.headers);
      Map<String, dynamic>? object;
      try {
        final j = await decodeKubeJson(await d.readBody(res));
        if (j is Map<String, dynamic>) object = j;
      } catch (_) {
        // Status 2xx sudah diterima: perubahannya pasti, hanya objeknya yang
        // tidak terbaca.
      } finally {
        d.cancel();
      }
      if (dryRun) _mutationUses[grant]?.checked = fingerprint;
      return MutationResult(object: object, warnings: warnings, dryRun: dryRun);
    } on AccessDenied {
      rethrow;
    } catch (e) {
      final f = _fail(e);
      // Status diterima, atau gagal sebelum terkirim (login): pasti. Dry-run
      // tidak mengubah apa-apa, jadi tidak pernah "tidak pasti".
      if (dryRun || !sent || e is KubeAuthException) throw f;
      if (e is KubeApiException && !_mayBeApplied(e)) throw f;
      throw MutationUncertain(
        KubeFailure(
          f.kind,
          '${f.message} Permintaannya sudah terkirim, jadi tidak bisa '
          'dipastikan apakah perubahan sudah diterapkan.',
          hint:
              'Perubahan tidak dikirim ulang. Muat ulang objeknya untuk '
              'melihat keadaannya sekarang sebelum mencoba lagi.',
          status: f.status,
          warnings: f.warnings,
        ),
      );
    }
  }

  /// Jawaban yang tidak memastikan apa-apa: API server menjawab 504
  /// `Timeout` ("may still be processing") atau 500 (mis. `etcdserver:
  /// request timed out`) saat tulisannya mungkin sudah tersimpan, dan proxy
  /// atau load balancer (502/504, Cloudflare 520-524, 598/599) menjawab
  /// setelah meneruskan body. Karena itu setiap 5xx dianggap mungkin sudah
  /// diterapkan, kecuali 501/505 (permintaannya tidak dipahami) dan 503
  /// dengan `Retry-After` (penolakan sebelum diproses).
  static bool _mayBeApplied(KubeApiException e) => switch (e.statusCode) {
    501 || 505 => false,
    503 => e.retryAfter == null && !_retryHinted(e),
    >= 500 => true,
    _ => false,
  };

  static bool _retryHinted(KubeApiException e) {
    final d = e.status?['details'];
    return d is Map && d['retryAfterSeconds'] != null;
  }

  static const _closedDenied = AccessDenied(
    'Sambungan ke cluster ini sudah ditutup, jadi tidak ada yang dikirim. '
    'Buka lagi setelah cluster tersambung, lalu ulangi dari awal.',
  );
  static const _wrongAction = AccessDenied(
    'Izin ini untuk aksi lain. Ulangi dari awal.',
  );
  static const _noDryRun = AccessDenied(
    'Perubahan ini belum dicoba sebagai dry-run dengan izin ini. Ulangi dari '
    'awal.',
  );
  static const _grantSpent = AccessDenied(
    'Izin ini sudah dipakai untuk satu perubahan. Ulangi dari awal.',
  );

  /// LIST bertahap: satu [KubeListPage] per halaman ([limit] objek), hingga
  /// halaman terakhir. Body besar di-decode di isolate. Galat dilempar ke
  /// stream sebagai [KubeFailure] (410 = token `continue` kedaluwarsa →
  /// mulai LIST dari awal).
  ///
  /// Batas waktunya [requestTimeout] TANPA DATA, bukan untuk seluruh body:
  /// halaman besar di link lambat boleh lama selama terus mengalir (paling
  /// lama [listPageCap]). Halaman yang macet diminta lagi dengan [limit]
  /// separuhnya. Membatalkan langganan memutus permintaan yang berjalan.
  Stream<KubeListPage> listPages(
    KubeResourceType type, {
    String? namespace,
    int limit = 500,
    String? labelSelector,
    String? fieldSelector,
  }) {
    final abort = _Abort();
    late StreamSubscription<KubeListPage> sub;
    late final StreamController<KubeListPage> c;
    c = StreamController(
      onListen: () => sub = _listPages(
        type,
        abort,
        namespace: namespace,
        limit: limit,
        labelSelector: labelSelector,
        fieldSelector: fieldSelector,
      ).listen(c.add, onError: c.addError, onDone: c.close),
      onPause: () => sub.pause(),
      onResume: () => sub.resume(),
      onCancel: () {
        abort.fire();
        return sub.cancel().then((_) {}, onError: (_) {});
      },
    );
    return c.stream;
  }

  Stream<KubeListPage> _listPages(
    KubeResourceType type,
    _Abort abort, {
    required String? namespace,
    required int limit,
    required String? labelSelector,
    required String? fieldSelector,
  }) async* {
    var size = limit;
    String? cont;
    do {
      Map<String, dynamic>? j;
      for (var stalls = 0; j == null;) {
        try {
          j = await _json(
            'GET',
            type.path(namespace: namespace),
            query: {
              'limit': '$size',
              'continue': ?cont,
              'labelSelector': ?labelSelector,
              'fieldSelector': ?fieldSelector,
            },
            cap: listPageCap,
            abort: abort,
          );
        } on _Stalled catch (e) {
          // Server yang diam sama sekali cukup dicoba sekali lagi; yang macet
          // di tengah body biasanya terbantu halaman lebih kecil.
          final smaller = max(size ~/ 2, _minPageSize);
          if (smaller >= size || stalls >= (e.partial ? 3 : 1)) {
            throw _fail(e.error);
          }
          stalls++;
          size = smaller;
        }
      }
      final list = j;
      final page = await _parsing(() async {
        final meta = list['metadata'] as Map<String, dynamic>? ?? const {};
        final next = meta['continue'] as String?;
        cont = next == null || next.isEmpty ? null : next;
        return KubeListPage(
          items: [
            for (final o in (list['items'] as List? ?? const []))
              o as Map<String, dynamic>,
          ],
          resourceVersion: meta['resourceVersion'] as String? ?? '',
          last: cont == null,
        );
      });
      yield page;
    } while (cont != null);
  }

  /// Untuk jitter `timeoutSeconds` watch.
  final _random = Random();

  /// WATCH mulai dari [resourceVersion]
  /// (`watch=1&allowWatchBookmarks=true&timeoutSeconds=…`). Tanpa
  /// [timeoutSeconds], server diminta mengakhiri watch setelah 300–600 dtk
  /// (acak, agar banyak watch tidak berputar bersamaan).
  ///
  /// Stream selesai (done) saat server mengakhiri watch dengan rapi —
  /// pemanggil melanjutkan dari resourceVersion terakhir. Galat permintaan
  /// (mis. 410) dan putusnya koneksi menjadi galat [KubeFailure] lalu stream
  /// ditutup. Event `ERROR` diteruskan apa adanya. Bila server tidak menutup
  /// watch dalam `timeoutSeconds` + 30 dtk (koneksi mati diam-diam), stream
  /// diputus dengan galat batas waktu; begitu pula bila tidak ada byte sama
  /// sekali selama [watchIdleTimeout]. [onOpen] dipanggil saat server
  /// menerima watch (header 200). Membatalkan langganan menutup koneksinya.
  Stream<KubeWatchEvent> watch(
    KubeResourceType type, {
    String? namespace,
    required String resourceVersion,
    String? labelSelector,
    String? fieldSelector,
    int? timeoutSeconds,
    void Function()? onOpen,
  }) {
    final seconds = timeoutSeconds ?? 300 + _random.nextInt(301);
    late final StreamController<KubeWatchEvent> c;
    StreamSubscription<KubeWatchEvent>? sub;
    Timer? watchdog;
    Timer? idle;
    void Function()? kickIdle;
    var cancelled = false;

    void stopTimers() {
      watchdog?.cancel();
      idle?.cancel();
    }

    void fail(Object e, [StackTrace? st]) {
      stopTimers();
      if (c.isClosed) return;
      c.addError(_fail(e), st);
      c.close();
    }

    Future<void> open() async {
      final HttpClientResponse res;
      try {
        final (r, d) = await _send(
          'GET',
          type.path(namespace: namespace),
          query: {
            'watch': '1',
            'allowWatchBookmarks': 'true',
            'resourceVersion': resourceVersion,
            'timeoutSeconds': '$seconds',
            'labelSelector': ?labelSelector,
            'fieldSelector': ?fieldSelector,
          },
          timeout: requestTimeout,
        );
        // Header sudah datang: stream tidak lagi dibatasi requestTimeout.
        d.cancel();
        res = r;
      } catch (e, st) {
        if (!cancelled) fail(e, st);
        return;
      }
      if (cancelled) {
        // Pemanggil sudah pergi: tutup socket-nya.
        res.listen(null).cancel().ignore();
        return;
      }
      void kick() {
        idle?.cancel();
        idle = Timer(watchIdleTimeout, () {
          sub?.cancel().ignore();
          fail(
            TimeoutException(
              'Watch tidak menerima data (termasuk BOOKMARK) terlalu lama',
              watchIdleTimeout,
            ),
          );
        });
      }

      kickIdle = kick;
      kick();
      watchdog = Timer(Duration(seconds: seconds + 30), () {
        sub?.cancel().ignore();
        fail(
          TimeoutException(
            'Watch tidak diakhiri server pada waktunya',
            Duration(seconds: seconds + 30),
          ),
        );
      });
      sub = parseWatchLines(
        res.map<List<int>>((chunk) {
          kick();
          _answered();
          return chunk;
        }),
      ).listen(
        c.add,
        onError: fail,
        onDone: () {
          stopTimers();
          if (!c.isClosed) c.close();
        },
        cancelOnError: true,
      );
      if (c.isPaused) {
        idle?.cancel();
        sub!.pause();
      }
      onOpen?.call();
    }

    c = StreamController<KubeWatchEvent>(
      onListen: () => unawaited(open()),
      // Selama dijeda pemanggil, diam bukan tanda koneksi mati.
      onPause: () {
        idle?.cancel();
        sub?.pause();
      },
      onResume: () {
        if (sub != null) kickIdle?.call();
        sub?.resume();
      },
      onCancel: () {
        cancelled = true;
        stopTimers();
        return sub?.cancel();
      },
    );
    return c.stream;
  }

  /// Log pod [pod], selalu dengan stempel waktu di awal tiap baris. Byte
  /// diteruskan apa adanya: satu potongan bisa memuat banyak baris atau
  /// terpotong di tengah baris maupun karakter.
  ///
  /// Hanya menunggu header yang dibatasi [requestTimeout]. Sesudahnya log
  /// yang diam bukan kegagalan; koneksi yang mati diam-diam dikenali
  /// keepalive TCP (lihat `enableKeepAlive`).
  ///
  /// Stream selesai saat server mengakhirinya (container berhenti, atau
  /// tanpa `follow` semua baris sudah terkirim). Kegagalan menjadi satu galat
  /// [KubeFailure], tanpa isi log, lalu stream selesai. Menjeda langganan
  /// menahan server; membatalkannya menutup koneksi. [onOpen] dipanggil saat
  /// server menerima permintaannya (header 200), walau log-nya masih sepi.
  Stream<List<int>> openLog(
    String namespace,
    String pod,
    LogQuery q, {
    void Function()? onOpen,
  }) {
    final abort = _Abort();
    late final StreamController<List<int>> c;
    StreamSubscription<List<int>>? sub;
    late final void Function() stop;

    void finish([KubeFailure? f]) {
      _streams.remove(stop);
      if (c.isClosed) return;
      if (f != null) c.addError(f);
      c.close();
    }

    void cut() {
      abort.fire();
      sub?.cancel().ignore();
    }

    stop = () {
      cut();
      finish(_closedFailure);
    };

    Future<void> open() async {
      if (_closed) return finish(_closedFailure);
      _streams.add(stop);
      var sent = false;
      final HttpClientResponse res;
      try {
        final (r, d) = await _send(
          'GET',
          '${_podPath(namespace, pod)}/log',
          query: q._toQuery(),
          accept: 'application/json, */*',
          timeout: requestTimeout,
          abort: abort,
          beforeSend: () => sent = true,
        );
        d.cancel();
        res = r;
      } catch (e) {
        if (!abort.fired) finish(_failStream(e, pod, sent: sent));
        return;
      }
      if (abort.fired) {
        res.listen(null).cancel().ignore();
        return;
      }
      sub = res.listen(
        c.add,
        // Tidak dilaporkan ke onOutcome: log putus juga bila kubelet di satu
        // node mati, sedangkan API-nya sehat.
        onError: (Object e) => finish(describeKubeError(e, context: context)),
        onDone: finish,
        cancelOnError: true,
      );
      if (c.isPaused) sub!.pause();
      onOpen?.call();
    }

    c = StreamController(
      onListen: () => unawaited(open()),
      onPause: () => sub?.pause(),
      onResume: () => sub?.resume(),
      onCancel: () {
        _streams.remove(stop);
        cut();
      },
    );
    return c.stream;
  }

  /// Jalankan [command] di [container] lewat satu WebSocket. Kanal: 0 stdin,
  /// 1 stdout, 2 stderr (tanpa [tty]), 3 status akhir (JSON `Status`), 4
  /// ukuran terminal; di `v5` kanal 255 berisi nomor kanal yang ditutup.
  ///
  /// [grant] harus izin `shell` untuk [execTarget] yang sama. Izin itu habis
  /// terpakai begitu metode ini dipanggil, apa pun hasilnya, jadi login yang
  /// lama tidak membuatnya kedaluwarsa; tepat sebelum permintaan dikirim
  /// diperiksa lagi bahwa aksesnya masih boleh. Melempar [AccessDenied], atau
  /// [ChannelRejected] untuk kegagalan lain.
  Future<KubeChannel> openExec({
    required String namespace,
    required String pod,
    required String container,
    required List<String> command,
    bool tty = true,
    bool stdin = true,
    required AccessGrant grant,
  }) async {
    if (command.isEmpty) throw ArgumentError('Perintah kosong.');
    if (execTarget(namespace, pod, container) != grant.target) {
      throw _wrongTarget;
    }
    return _openChannel(
      namespace,
      pod,
      'exec',
      query: {
        'container': container,
        'command': command,
        if (stdin) 'stdin': 'true',
        'stdout': 'true',
        // Dengan tty keduanya satu aliran; sama seperti kubectl.
        'stderr': '${!tty}',
        if (tty) 'tty': 'true',
      },
      protocols: const ['v5.channel.k8s.io', 'v4.channel.k8s.io'],
      grant: grant,
      action: KubeAction.shell,
    );
  }

  /// Sambungkan ke proses utama [container] yang sudah berjalan (`pods/attach`)
  /// lewat satu WebSocket, dengan stdin dan tty: untuk container debug
  /// ephemeral, yang prosesnya sendiri shell. Kanal seperti [openExec].
  ///
  /// [grant] harus izin `shell` untuk [execTarget] container itu; izin
  /// pengubah (mis. yang dipakai menambah container debug) ditolak. Izin dan
  /// galat seperti [openExec].
  Future<KubeChannel> openAttach({
    required String namespace,
    required String pod,
    required String container,
    required AccessGrant grant,
  }) async {
    if (execTarget(namespace, pod, container) != grant.target) {
      throw _wrongTarget;
    }
    return _openChannel(
      namespace,
      pod,
      'attach',
      query: {
        'container': container,
        'stdin': 'true',
        'stdout': 'true',
        'stderr': 'false',
        'tty': 'true',
      },
      protocols: const ['v5.channel.k8s.io', 'v4.channel.k8s.io'],
      grant: grant,
      action: KubeAction.shell,
    );
  }

  /// Teruskan satu koneksi TCP ke [port] di [pod]. Kanal: 0 data, 1 galat;
  /// pesan pertama tiap kanal hanya berisi nomor port (2 byte).
  ///
  /// [targetKind] dan [targetName] adalah [forwardTarget] yang disetujui
  /// pengguna. Untuk service dan workload, pemanggil yang memilih [pod] dan
  /// wajib memastikan pod itu miliknya. Izin dan galat seperti [openExec].
  /// Begitu [cancel] selesai, pembukaan yang masih berjalan diputus dan
  /// [ChannelRejected] dilempar; kanal yang sudah terbuka tidak terpengaruh.
  Future<KubeChannel> openPortForward({
    required String namespace,
    required String pod,
    required int port,
    required String targetKind,
    required String targetName,
    required AccessGrant grant,
    Future<void>? cancel,
  }) async {
    RangeError.checkValueInInterval(port, 1, 65535, 'port');
    final target = forwardTarget(namespace, targetKind, targetName);
    if (target != grant.target ||
        (targetKind.toLowerCase() == 'pod' && targetName != pod)) {
      throw _wrongTarget;
    }
    return _openChannel(
      namespace,
      pod,
      'portforward',
      query: {'ports': '$port'},
      protocols: const ['v4.channel.k8s.io'],
      grant: grant,
      action: KubeAction.portForward,
      cancel: cancel,
    );
  }

  static const _wrongTarget = AccessDenied(
    'Izin ini untuk tujuan lain. Ulangi dari awal.',
  );

  static String _podPath(String namespace, String pod) =>
      '/api/v1/namespaces/${kubeSegment(namespace)}/pods/${kubeSegment(pod)}';

  Future<KubeChannel> _openChannel(
    String namespace,
    String pod,
    String subresource, {
    required Map<String, Object> query,
    required List<String> protocols,
    required AccessGrant grant,
    required KubeAction action,
    Future<void>? cancel,
  }) async {
    if (_closed) throw ChannelRejected(_closedFailure);
    final path = '${_podPath(namespace, pod)}/$subresource';
    grant.consume(action);
    var sent = false;
    final abort = _Abort();
    final stop = abort.fire;
    _streams.add(stop);
    if (cancel != null) {
      unawaited(
        cancel.then((_) {
          if (_streams.contains(stop)) stop(); // masih dibuka
        }),
      );
    }
    try {
      // Menunggu login (paling lama [credentialTimeout]) tidak menahan
      // penutupan klien.
      return await abort.guard(
        _upgrade(path, query, protocols, abort, () {
          // Login bisa lama: keadaannya mungkin sudah berubah.
          grant.recheck();
          sent = true;
        }),
      );
    } on AccessDenied {
      rethrow;
    } catch (e) {
      if (abort.fired) throw ChannelRejected(_closedFailure);
      if (e is KubeApiException && _websocketUnsupported(e)) {
        throw ChannelRejected(
          KubeFailure(
            KubeFailureKind.tooOld,
            'API server, atau proxy di depannya, tidak melayani WebSocket '
            '(HTTP ${e.statusCode}).',
            hint: 'Pakai kubectl, atau periksa proxy di depan API server.',
            status: e.statusCode,
          ),
          websocketUnsupported: true,
        );
      }
      throw ChannelRejected(_failStream(e, pod, sent: sent));
    } finally {
      _streams.remove(stop);
    }
  }

  Future<KubeChannel> _upgrade(
    String path,
    Map<String, Object> query,
    List<String> protocols,
    _Abort abort,
    void Function() beforeSend,
  ) async {
    final key = newWebSocketKey();
    final (res, d) = await _send(
      'GET',
      path,
      query: query,
      // Tanpa `*/*`, port-forward dijawab 406.
      accept: 'application/json, */*',
      timeout: requestTimeout,
      abort: abort,
      upgrade: {
        HttpHeaders.connectionHeader: 'Upgrade',
        HttpHeaders.upgradeHeader: 'websocket',
        HttpHeaders.cacheControlHeader: 'no-cache',
        'Sec-WebSocket-Version': '13',
        'Sec-WebSocket-Key': key,
        'Sec-WebSocket-Protocol': protocols.join(', '),
      },
      beforeSend: beforeSend,
    );
    d.cancel();
    // Sejak dilepas, soket ini tidak lagi ikut tertutup bersama HttpClient.
    final socket = await res.detachSocket();
    try {
      // `value` melempar bila header-nya ganda.
      final protocol = res.headers.value('sec-websocket-protocol');
      if (abort.fired ||
          protocol == null ||
          !protocols.contains(protocol) ||
          res.headers.value(HttpHeaders.upgradeHeader)?.toLowerCase() !=
              'websocket' ||
          res.headers.value('sec-websocket-accept') != webSocketAccept(key)) {
        throw const FormatException();
      }
      late final KubeChannel channel;
      void stop() => channel.terminate(_closedFailure);
      channel = KubeChannel(
        socket,
        protocol: protocol,
        pingInterval: channelPingInterval,
        where: 'API server ${context.cluster.server.host}',
        onClosed: () => _streams.remove(stop),
      );
      _streams.add(stop);
      return channel;
    } catch (_) {
      socket.destroy();
      // Bukan "tidak didukung": perintahnya mungkin sudah berjalan.
      throw KubeFailure(
        KubeFailureKind.other,
        'Balasan WebSocket dari API server ${context.cluster.server.host} '
        'tidak sesuai protokol.',
        hint: 'Mungkin ada proxy yang mengubah lalu lintas WebSocket.',
      );
    }
  }

  /// Lihat [ChannelRejected.websocketUnsupported]. Sengaja sempit: 400 juga
  /// dipakai untuk container yang salah, jadi `Status` 400 hanya dihitung
  /// bila menyebut header upgrade-nya.
  static bool _websocketUnsupported(KubeApiException e) =>
      switch (e.statusCode) {
        >= 200 && < 300 || 405 || 426 => true,
        400 =>
          e.status == null ||
              (e.serverMessage ?? '').toLowerCase().startsWith(
                'upgrade request required',
              ),
        _ => false,
      };

  void close() {
    _closed = true;
    for (final stop in _streams.toList()) {
      stop();
    }
    _streams.clear();
    for (final d in _pending.toList()) {
      d._expire(const HttpException('Connection closed'));
    }
    transport.close();
  }

  // --- Inti permintaan ---------------------------------------------------

  Future<Map<String, dynamic>> _json(
    String method,
    String path, {
    Map<String, String>? query,
    List<int>? body,
    String accept = 'application/json',
    Duration? timeout,
    Duration? cap,
    _Abort? abort,
  }) async {
    _Deadline? deadline;
    try {
      final (res, d) = await _send(
        method,
        path,
        query: query,
        body: body,
        accept: accept,
        timeout: timeout ?? requestTimeout,
        cap: cap,
        abort: abort,
        onDeadline: (d) => deadline = d,
      );
      final bytes = await d.readBody(res);
      d.cancel();
      final j = await decodeKubeJson(bytes);
      if (j is! Map<String, dynamic>) {
        throw const FormatException('bukan objek JSON');
      }
      return j;
    } catch (e) {
      final d = deadline;
      d?.cancel();
      // Pembatalan bukan gangguan jaringan: tidak dilaporkan.
      if (abort?.fired ?? false) throw describeKubeError(e, context: context);
      if (cap != null && d != null && e is TimeoutException) {
        throw _Stalled(e, partial: d.received);
      }
      throw _fail(e);
    }
  }

  Uri _uri(String path, Map<String, Object>? query) {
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

  /// Kredensial dengan batas waktunya sendiri — di luar batas waktu
  /// permintaan, agar login lewat browser tidak dianggap "server diam".
  Future<KubeCredential> _credential() => credentials.get().timeout(
    credentialTimeout,
    onTimeout: () => throw KubeAuthException(
      'Plugin login tidak selesai dalam '
      '${credentialTimeout.inSeconds} detik.',
      hint: 'Selesaikan login (mis. di browser), lalu coba lagi.',
    ),
  );

  /// Kirim permintaan; 401 → ulang sekali dengan kredensial baru (lihat
  /// [KubeCredentialProvider.rejected]).
  /// Status non-2xx dilempar sebagai [KubeApiException] (body sudah dibaca).
  ///
  /// Setiap percobaan punya [_Deadline] sendiri (dimulai SETELAH kredensial
  /// didapat). Bila waktunya habis, permintaan diputus dan semua kelanjutan
  /// yang datang terlambat (koneksi, respons, 401) diabaikan/diputus — tidak
  /// ada yang terkirim atau diulang setelah batas waktu. Pemanggil memakai
  /// deadline yang dikembalikan untuk membaca body: [_Deadline.readBody]
  /// memutus socket bila batas waktu habis di tengah body.
  ///
  /// Pemanggil streaming (watch, log — Task 6 dst.) WAJIB memanggil
  /// `d.cancel()` begitu header diterima, agar batas waktu permintaan tidak
  /// memutus stream yang sah; dan untuk menghentikan stream, WAJIB
  /// membatalkan langganan respons (`subscription.cancel()` menutup
  /// socket-nya). HttpClient tidak punya batas waktu baca sendiri.
  ///
  /// Dengan [upgrade] (header tambahan), yang berhasil hanya 101.
  /// [beforeSend] dipanggil tepat sebelum header tiap percobaan dikirim;
  /// bila melempar, tidak ada yang terkirim.
  Future<(HttpClientResponse, _Deadline)> _send(
    String method,
    String path, {
    Map<String, Object>? query,
    List<int>? body,
    String accept = 'application/json',
    String contentType = 'application/json',
    required Duration timeout,
    Duration? cap,
    _Abort? abort,
    void Function(_Deadline d)? onDeadline,
    Map<String, String>? upgrade,
    void Function()? beforeSend,
  }) async {
    final uri = _uri(path, query);
    for (var attempt = 0; ; attempt++) {
      final cred = await _credential();
      // Sertifikat klien dari plugin exec bisa dirotasi (terdeteksi lewat 401
      // → invalidate → kredensial baru): transport membangun ulang TLS-nya.
      transport.useCredential(cred);
      final d = _Deadline(timeout, _pending, cap: cap);
      onDeadline?.call(d);
      abort?.attach(d);
      // Dibatalkan selagi menunggu kredensial: jangan membuka koneksi.
      if (d.expired) throw d.error;
      final HttpClientResponse res;
      try {
        res = await d.guard(
          _attempt(
            d,
            method,
            uri,
            cred,
            accept,
            body,
            contentType,
            upgrade,
            beforeSend,
          ),
        );
      } catch (_) {
        d.cancel();
        rethrow;
      }
      _readClock(res);
      if (res.statusCode == 401) {
        // Dengan batas waktu yang habis saat membuang body, jangan login
        // ulang.
        if (attempt > 0) {
          credentials.rejected(cred, afterLogin: true);
        } else if (!d.expired && credentials.rejected(cred)) {
          await d.readBody(res).then((_) {}, onError: (_) {});
          d.cancel();
          if (d.expired) throw d.error;
          continue;
        }
      } else if (res.statusCode < 300 ||
          (res.statusCode >= 400 && res.statusCode < 500)) {
        credentials.accepted(cred);
        _answered();
      } else if (res.statusCode >= 500) {
        _answered();
      }
      if (upgrade != null) {
        if (res.statusCode == 101) return (res, d);
        if (res.statusCode >= 200 && res.statusCode < 300) {
          // Isinya bukan galat (bisa apa saja, tanpa akhir): jangan dibaca.
          d.cancel();
          res.listen(null).cancel().ignore();
          throw KubeApiException(res.statusCode);
        }
      }
      if (res.statusCode < 200 || res.statusCode > 299) {
        final err = await _apiError(res, d, _requestInfo(method, path, query));
        d.cancel();
        throw err;
      }
      return (res, d);
    }
  }

  void _readClock(HttpClientResponse res) {
    try {
      final date = res.headers.date;
      if (date != null) _clockOffset = date.difference(localClock());
    } on HttpException {
      // Header `Date` rusak: pakai selisih terakhir yang diketahui.
    }
  }

  Future<HttpClientResponse> _attempt(
    _Deadline d,
    String method,
    Uri uri,
    KubeCredential cred,
    String accept,
    List<int>? body,
    String contentType,
    Map<String, String>? upgrade,
    void Function()? beforeSend,
  ) async {
    final req = await d.connecting.run(() => _http.openUrl(method, uri));
    if (!d.attach(req)) throw d.error;
    req.followRedirects = false;
    req.headers.set(HttpHeaders.acceptHeader, accept);
    req.headers.set(HttpHeaders.userAgentHeader, 'HegiKetok');
    final token = cred.token;
    if (token != null && token.isNotEmpty) {
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    }
    // Diperiksa sebelum body ditulis ke permintaan, tidak bersandar pada
    // `add` yang baru mengirim belakangan.
    try {
      beforeSend?.call();
    } catch (_) {
      req.done.ignore();
      req.abort();
      rethrow;
    }
    if (body != null) {
      req.headers.set(HttpHeaders.contentTypeHeader, contentType);
      req.contentLength = body.length;
      req.add(body);
    }
    if (upgrade != null) {
      // Koneksi bekas upgrade yang gagal tidak boleh dipakai lagi; header
      // `Connection: close` yang ikut terpasang diganti oleh [upgrade].
      req.persistentConnection = false;
      upgrade.forEach(req.headers.set);
    }
    final res = await req.close();
    if (d.expired) throw d.error;
    return res;
  }

  Future<KubeApiException> _apiError(
    HttpClientResponse res,
    _Deadline d,
    KubeRequestInfo info,
  ) async {
    List<int> bytes;
    try {
      bytes = await d.readBody(res);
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
      location: res.headers.value(HttpHeaders.locationHeader),
      retryAfter: _retryAfter(res.headers),
      warnings: _warningsOf(res.headers),
    );
  }
}

/// Header `Retry-After` dalam detik (bentuk tanggal tidak dipakai API
/// server); null bila tidak ada atau tidak sah.
Duration? _retryAfter(HttpHeaders headers) {
  final String? v;
  try {
    v = headers.value('retry-after');
  } on HttpException {
    return null; // header ganda
  }
  final s = int.tryParse(v?.trim() ?? '');
  return s == null || s <= 0 ? null : Duration(seconds: s);
}

/// Permintaan LIST yang macet (tidak ada data selama batas waktu).
class _Stalled implements Exception {
  _Stalled(this.error, {required this.partial});
  final TimeoutException error;

  /// Sebagian body sempat diterima.
  final bool partial;
}

/// Pembatalan dari luar untuk satu rangkaian permintaan.
class _Abort {
  bool fired = false;
  _Deadline? _current;

  void attach(_Deadline d) {
    _current = d;
    if (fired) d._expire();
  }

  final _fired = Completer<void>();

  void fire() {
    fired = true;
    _current?._expire();
    if (!_fired.isCompleted) _fired.complete();
  }

  /// [f], atau galat begitu dibatalkan.
  Future<T> guard<T>(Future<T> f) => Future.any([
    f,
    _fired.future.then((_) => throw TimeoutException('Dibatalkan')),
  ]);
}

/// Pembatas sederhana: paling banyak [limit] pemegang giliran sekaligus,
/// urut kedatangan.
class KubeGate {
  KubeGate(this.limit);

  final int limit;
  int _held = 0;
  final _waiting = <KubeTicket>[];

  /// Minta giliran; [onTurn] dipanggil (bisa langsung) saat tiba.
  KubeTicket enter(void Function() onTurn) {
    final t = KubeTicket._(this, onTurn);
    _waiting.add(t);
    _next();
    return t;
  }

  void _next() {
    while (_held < limit && _waiting.isNotEmpty) {
      _held++;
      (_waiting.removeAt(0).._has = true)._onTurn();
    }
  }
}

class KubeTicket {
  KubeTicket._(this._gate, this._onTurn);

  final KubeGate _gate;
  final void Function() _onTurn;
  bool _has = false;

  /// Selesai, atau batal selagi menunggu. Boleh dipanggil berulang.
  void release() {
    if (!_has) {
      _gate._waiting.remove(this);
      return;
    }
    _has = false;
    _gate
      .._held -= 1
      .._next();
  }
}

/// Batas waktu satu percobaan permintaan. Saat habis: permintaan yang
/// terpasang di-abort, dan permintaan yang baru terbuka sesudahnya langsung
/// di-abort ([attach] → false) sehingga tidak ada yang terkirim terlambat.
///
/// Dengan [cap], [limit] dihitung ulang tiap kali data body datang, dan
/// [cap] membatasi seluruhnya.
class _Deadline {
  _Deadline(this.limit, this._running, {this.cap}) {
    _timer = Timer(limit, _expire);
    _running.add(this);
  }

  /// Semua yang pengatur waktunya masih berjalan, termasuk ini.
  final Set<_Deadline> _running;

  final Duration limit;
  final Duration? cap;
  late Timer _timer;
  final _age = Stopwatch()..start();

  /// Sebagian body sudah diterima.
  bool received = false;

  void _progress() {
    received = true;
    final cap = this.cap;
    if (cap == null || expired || !_timer.isActive) return;
    final left = cap - _age.elapsed;
    _timer.cancel();
    _timer = Timer(left < limit ? left : limit, _expire);
  }

  /// Koneksi yang dibuka untuk percobaan ini, selama belum tersambung.
  final connecting = ConnectScope();

  HttpClientRequest? _req;
  final _waiters = <void Function()>{};
  bool expired = false;

  Exception get error =>
      _reason ?? TimeoutException('Permintaan melewati batas waktu', limit);
  Exception? _reason;

  /// Waktu habis, atau diakhiri lebih awal karena [reason].
  void _expire([Exception? reason]) {
    cancel();
    _reason ??= reason;
    expired = true;
    _req?.abort(error);
    for (final w in List.of(_waiters)) {
      w();
    }
    _waiters.clear();
    connecting.cancel();
  }

  /// Pasang [req]; false (dan langsung di-abort) bila waktu sudah habis.
  bool attach(HttpClientRequest req) {
    if (expired) {
      req.abort(error);
      return false;
    }
    _req = req;
    return true;
  }

  /// Tunggu [f] paling lama sampai batas waktu, lalu [TimeoutException].
  /// Kelanjutan [f] yang terlambat dibereskan lewat [expired]/abort.
  Future<T> guard<T>(Future<T> f) {
    if (expired) {
      f.ignore();
      return Future.error(error);
    }
    final c = Completer<T>();
    void fire() {
      if (!c.isCompleted) c.completeError(error);
    }

    _waiters.add(fire);
    f.then(
      (v) {
        _waiters.remove(fire);
        if (!c.isCompleted) c.complete(v);
      },
      onError: (Object e, StackTrace st) {
        _waiters.remove(fire);
        if (!c.isCompleted) c.completeError(e, st);
      },
    );
    return c.future;
  }

  /// Baca seluruh body [res]. Bila batas waktu habis di tengah jalan,
  /// langganan dibatalkan — itu menutup socket (`abort()` tidak lagi
  /// berpengaruh setelah header diterima) — lalu [TimeoutException].
  Future<Uint8List> readBody(HttpClientResponse res) {
    final b = BytesBuilder(copy: false);
    final c = Completer<Uint8List>();
    late final StreamSubscription<List<int>> sub;
    void stop() {
      sub.cancel();
      if (!c.isCompleted) c.completeError(error);
    }

    sub = res.listen(
      (chunk) {
        b.add(chunk);
        _progress();
      },
      onDone: () {
        _waiters.remove(stop);
        if (!c.isCompleted) c.complete(b.takeBytes());
      },
      onError: (Object e, StackTrace st) {
        _waiters.remove(stop);
        if (!c.isCompleted) c.completeError(e, st);
      },
      cancelOnError: true,
    );
    if (expired) {
      stop();
    } else {
      _waiters.add(stop);
    }
    return c.future;
  }

  /// Selesai (atau diserahkan ke pengelola stream): hentikan pengatur waktu.
  void cancel() {
    _timer.cancel();
    _running.remove(this);
  }
}

/// Turunkan verb RBAC + resource/namespace/nama dari permintaan, untuk pesan
/// galat 403/404 yang jelas.
KubeRequestInfo _requestInfo(
  String method,
  String path,
  Map<String, Object>? query,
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
  final subresource = rest.length == 3 ? rest[2] : null;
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
    subresource: subresource,
    namespace: namespace,
    name: name,
  );
}
