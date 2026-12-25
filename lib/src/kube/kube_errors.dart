// Satu tempat untuk menerjemahkan galat Kubernetes (jaringan, TLS, autentikasi,
// HTTP API) menjadi pesan yang bisa ditindaklanjuti pengguna — padanan
// `ssh_errors.dart` untuk cluster. Murni (tanpa jaringan) agar bisa diuji unit.
//
// Pesan tidak pernah berisi token, sertifikat, atau kunci: yang dipakai hanya
// nama cluster/host, verb/resource/namespace, dan pesan Status dari server.
import 'dart:async';
import 'dart:io';

import 'kube_credentials.dart';
import 'kube_transport.dart';
import 'kubeconfig.dart';

enum KubeFailureKind {
  /// API server tidak bisa dihubungi (jaringan, DNS, timeout, koneksi putus).
  unreachable,

  /// Jabat tangan TLS gagal (sertifikat server/klien).
  tls,

  /// Kredensial ditolak (401) atau tidak bisa diperoleh.
  auth,

  /// RBAC menolak (403).
  forbidden,

  /// Objek tidak ada (404).
  notFound,

  /// Objek berubah / sudah ada (409).
  conflict,

  /// `resourceVersion` sudah kedaluwarsa (410) — daftar perlu dimuat ulang.
  gone,

  /// API/versi yang diminta tidak disediakan server ini.
  tooOld,

  /// Galat di sisi server (5xx, 429).
  server,

  other,
}

class KubeFailure implements Exception {
  KubeFailure(
    this.kind,
    this.message, {
    this.hint,
    this.status,
    this.causes = const [],
    this.retryAfter,
    this.warnings = const [],
    this.certificate,
  });

  final KubeFailureKind kind;

  /// Satu kalimat: apa yang terjadi.
  final String message;

  /// Langkah perbaikan yang disarankan (opsional).
  final String? hint;

  /// Kode HTTP bila galat datang dari API server.
  final int? status;

  /// Sebab per field dari `details.causes` (mis. validasi 422), berurutan.
  final List<KubeCause> causes;

  /// Saran server kapan boleh dicoba lagi (429/503: header `Retry-After`
  /// atau `details.retryAfterSeconds`).
  final Duration? retryAfter;

  /// Header `Warning` dari jawaban yang menolak (mis. dry-run yang ditolak
  /// webhook), berurutan; teks server, tampil utuh di dialog tetapi tidak
  /// pernah masuk catatan aksi.
  final List<String> warnings;

  /// Sertifikat API server yang ditolak, bila rinciannya diketahui (dialog
  /// sematan sidik jari). Hanya data publik sertifikat, tanpa isinya.
  final KubeCertificateRefusal? certificate;

  /// Pesan + saran dalam satu baris.
  String get full => hint == null ? message : '$message $hint';

  @override
  String toString() => full;
}

/// Satu sebab penolakan dari `Status.details.causes`.
class KubeCause {
  const KubeCause({required this.message, this.field, this.reason});

  /// Pesan server untuk sebab ini.
  final String message;

  /// Mis. `spec.replicas`; null bila sebabnya tidak menyangkut satu field.
  final String? field;

  /// Mis. `FieldValueInvalid`.
  final String? reason;

  @override
  String toString() => field == null ? message : '$field: $message';
}

/// Permintaan pengubah yang mungkin sudah diterima server, tetapi jawabannya
/// tidak sampai (koneksi putus atau batas waktu habis setelah body terkirim).
/// Perubahannya bisa sudah terjadi atau belum; permintaan itu tidak pernah
/// dikirim ulang otomatis. Objeknya perlu dibaca ulang.
class MutationUncertain implements Exception {
  const MutationUncertain(this.failure);
  final KubeFailure failure;

  @override
  String toString() => failure.full;
}

/// Apa yang sedang diminta saat galat terjadi (untuk pesan 403/404).
class KubeRequestInfo {
  const KubeRequestInfo({
    required this.verb,
    this.group,
    this.resource,
    this.subresource,
    this.namespace,
    this.name,
  });

  /// Verb RBAC: get, list, watch, create, update, patch, delete, ….
  final String verb;
  final String? group;
  final String? resource;

  /// Mis. `log` atau `exec`: izinnya terpisah dari [resource]-nya.
  final String? subresource;
  final String? namespace;
  final String? name;
}

/// Respons HTTP non-2xx dari API server.
class KubeApiException implements Exception {
  KubeApiException(
    this.statusCode, {
    this.status,
    this.text,
    this.request,
    this.location,
    this.retryAfter,
    this.warnings = const [],
  });

  final int statusCode;

  /// Body `Status` yang sudah di-decode, bila server mengirimkannya.
  final Map<String, dynamic>? status;

  /// Potongan body mentah bila bukan `Status` JSON.
  final String? text;

  final KubeRequestInfo? request;

  /// Header `Location` untuk respons 3xx (hanya host-nya yang ditampilkan).
  final String? location;

  /// Header `Retry-After` (detik), bila ada.
  final Duration? retryAfter;

  /// Teks header `Warning` jawaban ini, berurutan.
  final List<String> warnings;

  String? get reason => status?['reason'] as String?;

  /// true bila body tampak seperti halaman HTML (proxy, WAF, gerbang SSO).
  bool get isHtml {
    final t = text?.trimLeft().toLowerCase();
    return t != null && t.startsWith('<');
  }

  /// Pesan dari server: pesan `Status`, atau teks polos (bukan HTML). Untuk
  /// exec dipotong mulai dari query URL yang dipantulkan: isinya perintah
  /// pengguna, yang bisa memuat rahasia.
  String? get serverMessage {
    final m = _rawMessage;
    if (m == null || request?.subresource != 'exec') return m;
    final i = m.indexOf(_echoedQuery);
    return i < 0 ? m : '${m.substring(0, i)}…';
  }

  static final _echoedQuery = RegExp(
    r'(\?|%3f)\S*(=|%3d)|command(=|%3d)',
    caseSensitive: false,
  );

  String? get _rawMessage {
    final m = status?['message'];
    if (m is String) return m;
    if (isHtml) return null;
    final t = text?.trim();
    return t == null || t.isEmpty ? null : t;
  }

  @override
  String toString() =>
      'HTTP $statusCode${reason == null ? '' : ' $reason'}'
      '${serverMessage == null ? '' : ': ${_short(serverMessage!)}'}';
}

String _short(String s, [int max = 160]) {
  final t = s.trim();
  return t.length > max ? '${t.substring(0, max)}…' : t;
}

/// Terjemahkan [error] menjadi [KubeFailure]. [context] (bila ada) dipakai
/// untuk menyebut cluster/host yang BENAR-BENAR dipakai.
KubeFailure describeKubeError(Object error, {KubeContext? context}) {
  if (error is KubeFailure) return error;
  final cluster = context?.cluster;
  final host = cluster?.server.host;
  final where = host == null ? 'API server' : 'API server $host';

  if (error is KubeApiException) return _fromApi(error, context);

  if (error is KubeAuthException) {
    return KubeFailure(KubeFailureKind.auth, error.message, hint: error.hint);
  }

  if (error is KubeTransportException) return _fromTransport(error);

  if (error is HandshakeException || error is TlsException) {
    final name = cluster == null
        ? null
        : cluster.tlsServerName ?? cluster.server.host;
    return KubeFailure(
      KubeFailureKind.tls,
      name == null
          ? 'Sertifikat TLS API server tidak bisa diverifikasi.'
          : 'Sertifikat TLS API server tidak bisa diverifikasi untuk nama '
                '"$name".',
      hint:
          'Periksa certificate-authority(-data) dan tls-server-name di '
          'kubeconfig — nama itu harus tercantum di sertifikat server. Bila '
          'memakai sertifikat klien, pastikan masih berlaku. Kemungkinan lain: '
          'sertifikat server tidak mencantumkan kegunaan "serverAuth", yang '
          'diwajibkan macOS.',
    );
  }

  if (error is SocketException) {
    final t = '${error.message} ${error.osError?.message ?? ''}'.toLowerCase();
    final target = host ?? error.address?.host;
    final hint = t.contains('refused')
        ? 'Koneksi ditolak — pastikan cluster sedang berjalan dan port di '
              'kubeconfig benar.'
        : t.contains('host lookup') || t.contains('nodename')
        ? 'Nama host tidak ditemukan — periksa ejaan alamat server, DNS, '
              'atau VPN.'
        : 'Periksa koneksi jaringan/VPN dan alamat server di kubeconfig.';
    return KubeFailure(
      KubeFailureKind.unreachable,
      target == null
          ? 'API server tidak terjangkau.'
          : 'API server $target tidak terjangkau.',
      hint: hint,
    );
  }

  if (error is TimeoutException) {
    return KubeFailure(
      KubeFailureKind.unreachable,
      '$where tidak merespons dalam batas waktu.',
      hint: 'Periksa koneksi jaringan/VPN, lalu coba lagi.',
    );
  }

  if (error is HttpException) {
    return KubeFailure(
      KubeFailureKind.unreachable,
      'Koneksi ke $where terputus.',
      hint: 'Coba lagi; bila berulang, periksa jaringan atau proxy.',
    );
  }

  if (error is TypeError) {
    return KubeFailure(
      KubeFailureKind.other,
      'Balasan $where tidak sesuai format yang dikenali.',
      hint: 'Pastikan alamat server di kubeconfig benar-benar API Kubernetes.',
    );
  }

  if (error is FormatException) {
    return KubeFailure(
      KubeFailureKind.other,
      'Balasan $where tidak bisa dibaca (bukan JSON yang valid).',
      hint: 'Pastikan alamat server di kubeconfig benar-benar API Kubernetes.',
    );
  }

  // Teks galat pemrograman (mis. ArgumentError) mengutip nilainya, yang bisa
  // berupa token.
  if (error is Error) {
    return KubeFailure(
      KubeFailureKind.other,
      'Permintaan ke Kubernetes gagal karena galat internal '
      '(${error.runtimeType}).',
    );
  }

  return KubeFailure(
    KubeFailureKind.other,
    'Permintaan ke Kubernetes gagal: ${_short(error.toString())}',
  );
}

KubeFailure _fromTransport(KubeTransportException e) {
  final kind = switch (e.kind) {
    KubeTransportErrorKind.unreachable => KubeFailureKind.unreachable,
    KubeTransportErrorKind.tls => KubeFailureKind.tls,
    KubeTransportErrorKind.proxyAuth => KubeFailureKind.auth,
    KubeTransportErrorKind.config => KubeFailureKind.other,
  };
  return KubeFailure(
    kind,
    e.message,
    hint: e.hint,
    certificate: e is KubeCertificateRefusal ? e : null,
  );
}

final _cannotVerb = RegExp(r'cannot (\S+) resource');
final _inNamespace = RegExp(r'in the namespace "([^"]*)"');

/// Pesan JSON patch `test` atas `/metadata/resourceVersion` yang gagal
/// (evanphx/json-patch v4/v5 di API server).
final _staleTest = RegExp(
  r'test(ing value)? .*/metadata/resourceVersion|'
  r'/metadata/resourceVersion.*\btest failed',
  caseSensitive: false,
);

KubeFailure _fromApi(KubeApiException e, KubeContext? context) {
  final f = _describeApi(e, context);
  if (e.warnings.isEmpty) return f;
  return KubeFailure(
    f.kind,
    f.message,
    hint: f.hint,
    status: f.status,
    causes: f.causes,
    retryAfter: f.retryAfter,
    warnings: e.warnings,
  );
}

KubeFailure _describeApi(KubeApiException e, KubeContext? context) {
  final code = e.statusCode;
  final req = e.request;
  final details = e.status?['details'];
  final d = details is Map ? details : const {};
  final serverMsg = e.serverMessage;
  final causes = [
    for (final c in d['causes'] is List ? d['causes'] as List : const [])
      if (c is Map && c['message'] is String)
        KubeCause(
          message: c['message'] as String,
          field: _nonEmpty(_string(c['field'])),
          reason: _nonEmpty(_string(c['reason'])),
        ),
  ];
  final retrySeconds = d['retryAfterSeconds'];
  final retryAfter =
      e.retryAfter ??
      (retrySeconds is int && retrySeconds > 0
          ? Duration(seconds: retrySeconds)
          : null);

  final kind = _nonEmpty(d['kind'] as String?) ?? req?.resource;
  // Hanya untuk 403: yang tidak ditemukan (404) adalah pod-nya.
  final resource = code == 403 && kind != null && req?.subresource != null
      ? '$kind/${req!.subresource}'
      : kind;
  final group = _nonEmpty(d['group'] as String?) ?? _nonEmpty(req?.group);
  final name = _nonEmpty(d['name'] as String?) ?? req?.name;
  final namespace =
      req?.namespace ??
      (serverMsg == null ? null : _inNamespace.firstMatch(serverMsg)?[1]);
  final serverVerb = serverMsg == null
      ? null
      : _cannotVerb.firstMatch(serverMsg)?[1];
  // Verb untuk exec/port-forward tidak selalu ikut metode HTTP-nya (server
  // baru juga meminta `create` untuk GET WebSocket): percayai servernya.
  final verb = req?.subresource == null
      ? req?.verb ?? serverVerb
      : serverVerb ?? req?.verb;

  // `nodes`/`pods` milik metrics-server adalah izin yang berbeda dari milik
  // grup inti; sebutkan grupnya agar admin menambahkan izin yang benar.
  final shown = resource != null && group == 'metrics.k8s.io'
      ? '$resource.$group'
      : resource;
  final what = [?shown, if (name != null) '"$name"'].join(' ');
  final scope = namespace == null || namespace.isEmpty
      ? 'di tingkat cluster'
      : 'di namespace "$namespace"';

  if (code >= 300 && code < 400) {
    final to = Uri.tryParse(e.location ?? '')?.host;
    return KubeFailure(
      KubeFailureKind.auth,
      to == null || to.isEmpty
          ? 'API server mengalihkan permintaan (HTTP $code) — biasanya ke '
                'halaman login SSO.'
          : 'API server mengalihkan permintaan ke $to (HTTP $code) — '
                'biasanya halaman login SSO.',
      hint:
          'Alamat server di kubeconfig mungkin menunjuk ke gerbang login web, '
          'bukan API Kubernetes. Pakai alamat API yang benar atau login lewat '
          'plugin `exec`.',
      status: code,
    );
  }

  switch (code) {
    case 401:
      final clusterName = context?.cluster.name;
      final exec = context?.user.exec;
      return KubeFailure(
        KubeFailureKind.auth,
        clusterName == null
            ? 'Kredensial ditolak oleh API server.'
            : 'Kredensial ditolak oleh cluster "$clusterName".',
        hint: exec != null
            ? 'Plugin login "${exec.displayCommand}" sudah dijalankan ulang tetapi '
                  'tokennya tetap ditolak. Login ulang di terminal, lalu '
                  'sambungkan ulang dari sini.'
            : 'Token mungkin kedaluwarsa atau dicabut. Login ulang di terminal '
                  '(mis. `oc login` atau perintah login penyedia cloud Anda), '
                  'lalu sambungkan ulang dari sini: kubeconfig dibaca lagi dan '
                  'token barunya dipakai.',
        status: code,
      );
    case 403 when serverMsg != null && _admissionDenial(serverMsg):
      // Webhook/kebijakan admission menolak (API server memakai 403 sebagai
      // kode bawaannya): bukan soal izin RBAC. Pesannya tampil utuh.
      return KubeFailure(
        KubeFailureKind.other,
        'Perubahan ditolak kebijakan cluster: ${_short(serverMsg, _fullMax)}',
        hint:
            'Sesuaikan perubahan dengan kebijakan itu, atau tanyakan admin '
            'cluster.',
        status: code,
        causes: causes,
      );
    case 403:
      if (e.status == null) {
        // Bukan Status Kubernetes: ditolak proxy/WAF di depan API server.
        return KubeFailure(
          KubeFailureKind.forbidden,
          'Akses ditolak (HTTP 403), bukan oleh Kubernetes.',
          hint:
              'Kemungkinan proxy, firewall, atau WAF di depan API server yang '
              'menolak. Periksa proxy/VPN atau hubungi admin jaringan.',
          status: code,
        );
      }
      final target = what.isEmpty ? 'sumber daya ini' : what;
      final full = resource == null
          ? null
          : group == null
          ? resource
          : '$resource.$group';
      return KubeFailure(
        KubeFailureKind.forbidden,
        verb == null
            ? 'Akses ke $target $scope ditolak.'
            : 'Tidak ada izin $verb $target $scope.',
        hint:
            'Minta admin cluster menambahkan izin RBAC (Role/ClusterRole + '
            'binding)${verb != null && full != null ? ' untuk $verb $full' : ''}'
            '${context == null ? '' : ' bagi akun "${context.user.name}"'}, '
            'atau pilih namespace lain.',
        status: code,
      );
    case 404:
      if (serverMsg != null &&
          serverMsg.contains('could not find the requested resource')) {
        final api = [?group, ?resource].join('/');
        return KubeFailure(
          KubeFailureKind.tooOld,
          api.isEmpty
              ? 'API yang diminta tidak tersedia di server ini.'
              : 'API $api tidak tersedia di server ini.',
          hint:
              'Versi Kubernetes atau ekstensi yang terpasang mungkin tidak '
              'mendukungnya.',
          status: code,
        );
      }
      return KubeFailure(
        KubeFailureKind.notFound,
        what.isEmpty
            ? 'Objek tidak ditemukan.'
            : '$what tidak ditemukan'
                  '${namespace == null ? '' : ' di namespace "$namespace"'}.',
        hint: 'Mungkin sudah dihapus. Muat ulang daftar.',
        status: code,
      );
    case 406:
    case 415:
      return KubeFailure(
        KubeFailureKind.tooOld,
        'API server tidak mendukung format permintaan ini (HTTP $code).',
        hint: 'Versi Kubernetes server mungkin terlalu lama.',
        status: code,
      );
    case 409:
      return e.reason == 'AlreadyExists'
          ? KubeFailure(
              KubeFailureKind.conflict,
              what.isEmpty ? 'Objek sudah ada.' : '$what sudah ada.',
              hint: 'Pakai nama lain atau ubah objek yang ada.',
              status: code,
            )
          // Prasyarat uid (hapus, eviction) gagal: nama sama, objek lain.
          // Jenisnya dari kode 409; teks hanya memilih kalimat, dan
          // pemanggil memastikan lewat GET.
          : serverMsg != null && serverMsg.contains('UID in the precondition')
          ? KubeFailure(
              KubeFailureKind.conflict,
              'Objek sudah diganti di server dengan objek baru bernama sama '
              'sejak dilihat, jadi perubahan ini tidak diterapkan.',
              hint: 'Muat ulang, lalu ulangi pada objek yang baru bila '
                  'memang itu yang dimaksud.',
              status: code,
            )
          : KubeFailure(
              KubeFailureKind.conflict,
              'Objek sudah berubah di server sejak terakhir dimuat, jadi '
              'perubahan ini tidak diterapkan.',
              hint: 'Muat ulang, lalu ulangi perubahan.',
              status: code,
            );
    case 410:
      return KubeFailure(
        KubeFailureKind.gone,
        'Data yang dipantau sudah kedaluwarsa di server.',
        hint: 'Daftar perlu dimuat ulang.',
        status: code,
      );
    case 422 when serverMsg != null && _staleTest.hasMatch(serverMsg):
      // Operasi JSON patch `test` atas resourceVersion gagal (rollback):
      // objeknya sudah berubah, sama artinya dengan 409.
      return KubeFailure(
        KubeFailureKind.conflict,
        'Objek sudah berubah di server sejak terakhir dimuat, jadi '
        'perubahan ini tidak diterapkan.',
        hint: 'Muat ulang, lalu ulangi perubahan.',
        status: code,
      );
    case 422
        when causes.isNotEmpty &&
            causes.every(
              (c) =>
                  c.field == 'metadata.uid' && c.message.contains('immutable'),
            ):
      // Patch membawa uid objek yang dilihat, tetapi objek di server sudah
      // objek lain bernama sama (dihapus lalu dibuat ulang).
      return KubeFailure(
        KubeFailureKind.conflict,
        'Objek sudah diganti di server dengan objek baru bernama sama sejak '
        'dilihat, jadi perubahan ini tidak diterapkan.',
        hint: 'Muat ulang, lalu ulangi perubahan pada objek yang baru.',
        status: code,
        causes: causes,
      );
    case 422:
    case 400:
      return KubeFailure(
        KubeFailureKind.other,
        'Server menolak permintaan'
        '${serverMsg == null ? _causeList(causes) : ': ${_short(serverMsg, _fullMax)}'}',
        status: code,
        causes: causes,
      );
    case 429:
      return KubeFailure(
        KubeFailureKind.server,
        'API server sedang sibuk (HTTP 429).',
        hint: retryAfter == null
            ? 'Tunggu sebentar, lalu coba lagi.'
            : 'Coba lagi setelah ${retryAfter.inSeconds} detik.',
        status: code,
        retryAfter: retryAfter,
        // Eviction yang ditahan PodDisruptionBudget menyebut PDB-nya di
        // sini (reason `DisruptionBudget`).
        causes: causes,
      );
  }
  if (code >= 500) {
    return KubeFailure(
      KubeFailureKind.server,
      'API server mengalami galat (HTTP $code)'
      '${serverMsg == null ? '.' : ': ${_short(serverMsg)}'}',
      hint: 'Coba lagi sebentar lagi; bila berulang, hubungi admin cluster.',
      status: code,
      retryAfter: retryAfter,
    );
  }
  return KubeFailure(
    KubeFailureKind.other,
    'Permintaan ditolak API server (HTTP $code)'
    '${serverMsg == null ? '.' : ': ${_short(serverMsg)}'}',
    status: code,
  );
}

String? _nonEmpty(String? s) => s == null || s.isEmpty ? null : s;

String? _string(Object? v) => v is String ? v : null;

/// Batas pesan penolakan server (validasi, webhook) yang ditampilkan: cukup
/// untuk pesan sungguhan secara utuh, tetapi tidak membanjiri layar.
const _fullMax = 4000;

/// Penolakan oleh webhook admission atau ValidatingAdmissionPolicy.
bool _admissionDenial(String m) =>
    (m.contains('admission webhook') && m.contains('denied')) ||
    m.contains('ValidatingAdmissionPolicy');

String _causeList(List<KubeCause> causes) =>
    causes.isEmpty ? '.' : ': ${causes.join('; ')}';
