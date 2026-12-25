// Transport jaringan untuk klien Kubernetes native: TLS dengan verifikasi yang
// benar (CA kustom, `tls-server-name`, sertifikat klien), proxy HTTP CONNECT
// dan SOCKS5, serta terowongan lewat jump host SSH.
//
// Semua jalur berakhir di `HttpClient.connectionFactory`: dialer membuka
// socket TCP mentah (langsung, lewat proxy, atau lewat kanal SSH), lalu TLS
// dipasang di atasnya lewat `secureBridged(host: verifyHost)`. Karena itu
// sertifikat selalu diverifikasi terhadap nama API server yang asli — bukan
// 127.0.0.1 milik jembatan loopback.
//
// Tidak ada sertifikat, kunci, token, atau sandi proxy yang ditulis ke log
// maupun ke pesan galat.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import '../ssh/ssh_connector.dart';
import 'kube_credentials.dart';
import 'kubeconfig.dart';
import 'socket_bridge.dart';
import 'socks5.dart';
import 'x509_check.dart';

export 'socks5.dart' show socks5Dialer;

/// Membuka koneksi TCP mentah (belum TLS) ke [host]:[port].
typedef RawDialer = Future<Socket> Function(String host, int port);

/// Batas waktu tegas untuk membuka koneksi / jabat tangan proxy.
const kDialTimeout = Duration(seconds: 15);

/// Jenis kegagalan transport — ditentukan di titik lempar, bukan ditebak dari
/// teks pesan (yang bisa memuat nama host/cluster buatan pengguna).
enum KubeTransportErrorKind {
  /// Tujuan/proxy/bastion tidak bisa dihubungi atau tidak menjawab.
  unreachable,

  /// Sertifikat TLS tidak bisa diverifikasi.
  tls,

  /// Proxy menolak/meminta kredensial proxy.
  proxyAuth,

  /// Konfigurasi salah (skema/alamat proxy, CA, sertifikat klien).
  config,
}

class KubeTransportException implements Exception {
  KubeTransportException(this.message, {this.hint, required this.kind});

  final KubeTransportErrorKind kind;

  /// Apa yang terjadi. Tidak pernah berisi sertifikat, kunci, atau sandi.
  final String message;

  /// Langkah perbaikan yang disarankan (opsional).
  final String? hint;

  @override
  String toString() => hint == null ? message : '$message $hint';
}

/// Koneksi TCP langsung.
RawDialer directDialer({Duration timeout = kDialTimeout}) =>
    (host, port) async =>
        enableKeepAlive(await Socket.connect(host, port, timeout: timeout));

/// (user, sandi) dari userinfo URL proxy, sudah di-decode; null bila kosong.
(String, String)? proxyUserInfo(Uri proxy) {
  final info = proxy.userInfo;
  if (info.isEmpty) return null;
  final i = info.indexOf(':');
  final user = i < 0 ? info : info.substring(0, i);
  final pass = i < 0 ? '' : info.substring(i + 1);
  try {
    return (Uri.decodeComponent(user), Uri.decodeComponent(pass));
  } on FormatException {
    // Jangan sertakan userinfo: isinya sandi.
    throw KubeTransportException(
      'Nama pengguna atau sandi di URL proxy tidak bisa dibaca '
      '(pengodean % tidak valid).',
      hint: 'Periksa proxy-url atau HTTPS_PROXY.',
      kind: KubeTransportErrorKind.config,
    );
  }
}

/// Jalankan [f] dengan batas waktu; bila waktunya habis, hasil yang datang
/// terlambat dibuang lewat [dispose] agar tidak bocor.
Future<T> _deadline<T>(
  Future<T> f,
  Duration timeout,
  void Function(T) dispose,
  KubeTransportException Function() onTimeout,
) {
  return f.timeout(
    timeout,
    onTimeout: () {
      f.then(dispose, onError: (_) {});
      throw onTimeout();
    },
  );
}

String _authority(String host, int port) =>
    host.contains(':') && !host.startsWith('[')
    ? '[$host]:$port'
    : '$host:$port';

/// Dialer lewat proxy HTTP CONNECT (`http://` atau `https://`, opsional
/// `user:pass@` → `Proxy-Authorization: Basic`).
RawDialer httpConnectDialer(Uri proxy, {Duration timeout = kDialTimeout}) {
  if (proxy.scheme != 'http' && proxy.scheme != 'https') {
    throw KubeTransportException(
      'Skema proxy "${proxy.scheme}" bukan proxy HTTP.',
      kind: KubeTransportErrorKind.config,
    );
  }
  final creds = proxyUserInfo(proxy);
  final where = _authority(proxy.host, proxy.port);

  return (host, port) async {
    Socket s;
    try {
      s = enableKeepAlive(
        await Socket.connect(proxy.host, proxy.port, timeout: timeout),
      );
      if (proxy.scheme == 'https') {
        s = await secureBridged(
          s,
          host: proxy.host,
          timeout: timeout,
          onTimeout: () => KubeTransportException(
            'Proxy $where tidak menyelesaikan jabat tangan TLS dalam '
            '${timeout.inSeconds} detik.',
            kind: KubeTransportErrorKind.unreachable,
          ),
        );
      }
    } on HandshakeException {
      throw KubeTransportException(
        'Sertifikat TLS proxy $where tidak bisa diverifikasi.',
        kind: KubeTransportErrorKind.tls,
      );
    } on SocketException catch (e) {
      throw KubeTransportException(
        'Tidak bisa tersambung ke proxy $where (${e.message}).',
        hint: 'Periksa alamat proxy dan pastikan proxy sedang berjalan.',
        kind: KubeTransportErrorKind.unreachable,
      );
    }
    ConnectScope.current?.own(s.destroy);
    try {
      return await _deadline(
        _connectHandshake(s, creds, host, port, where),
        timeout,
        (sock) => sock.destroy(),
        () => KubeTransportException(
          'Proxy $where tidak menjawab permintaan CONNECT.',
          kind: KubeTransportErrorKind.unreachable,
        ),
      );
    } catch (e) {
      s.destroy();
      if (e is KubeTransportException) rethrow;
      throw KubeTransportException(
        'Jabat tangan dengan proxy $where gagal.',
        hint: 'Pastikan alamat itu benar-benar proxy HTTP.',
        kind: KubeTransportErrorKind.unreachable,
      );
    }
  };
}

final _statusLine = RegExp(r'^HTTP/\d\.\d (\d{3})');

Future<Socket> _connectHandshake(
  Socket s,
  (String, String)? creds,
  String host,
  int port,
  String where,
) async {
  final r = HandshakeReader(s);
  final target = _authority(host, port);
  final req = StringBuffer('CONNECT $target HTTP/1.1\r\nHost: $target\r\n');
  if (creds != null) {
    final basic = base64.encode(utf8.encode('${creds.$1}:${creds.$2}'));
    req.write('Proxy-Authorization: Basic $basic\r\n');
  }
  req.write('\r\n');
  s.add(utf8.encode(req.toString()));

  final header = latin1.decode(await r.readUntil(const [13, 10, 13, 10]));
  final m = _statusLine.firstMatch(header);
  if (m == null) {
    throw KubeTransportException(
      'Balasan proxy $where tidak dikenali.',
      kind: KubeTransportErrorKind.unreachable,
    );
  }
  final code = int.parse(m.group(1)!);
  if (code < 200 || code > 299) {
    throw switch (code) {
      407 => KubeTransportException(
        'Proxy $where meminta autentikasi (HTTP 407).',
        hint: creds == null
            ? 'Tambahkan user:pass ke URL proxy.'
            : 'Periksa nama pengguna dan sandi proxy.',
        kind: KubeTransportErrorKind.proxyAuth,
      ),
      403 => KubeTransportException(
        'Proxy $where menolak koneksi ke $target (HTTP 403).',
        hint: 'Proxy mungkin tidak mengizinkan tujuan atau port ini.',
        kind: KubeTransportErrorKind.unreachable,
      ),
      _ => KubeTransportException(
        'Proxy $where gagal membuka terowongan ke $target (HTTP $code).',
        kind: KubeTransportErrorKind.unreachable,
      ),
    };
  }
  // Byte setelah header (bila ada) adalah awal data terowongan.
  return loopbackBridge(input: r.detach(), output: s, closeRemote: s.destroy);
}

/// Dialer di atas kanal "direct-tcpip" apa pun: tiap dial membuka kanal lewat
/// [open] lalu menjembatani ke `Socket` lewat loopback sekali-pakai. Host:port
/// di-dial dari sisi seberang apa adanya (DNS diselesaikan di sana).
RawDialer forwardDialer(
  Future<SSHSocket> Function(String host, int port) open, {
  Duration timeout = kDialTimeout,
}) {
  return (host, port) async {
    final ch = await _deadline(
      open(host, port),
      timeout,
      (c) => c.destroy(),
      () => KubeTransportException(
        'Bastion tidak membuka kanal ke ${_authority(host, port)} '
        'dalam ${timeout.inSeconds} detik.',
        kind: KubeTransportErrorKind.unreachable,
      ),
    );
    return loopbackBridge(
      input: ch.stream,
      output: ch.sink,
      // Bukan `close()`: itu hanya menutup arah kirim, jadi server yang diam
      // tetap memegang kanal dan soketnya di bastion.
      closeRemote: () {
        try {
          ch.destroy();
        } catch (_) {
          // Sambungan SSH-nya sendiri sudah putus.
        }
      },
    );
  };
}

/// Dialer lewat jump host SSH: tiap dial membuka `forwardLocal(host, port)`
/// pada klien target [conn].
Future<RawDialer> sshTunnelDialer(SshConnection conn) async =>
    forwardDialer(conn.client.forwardLocal);

bool _isLoopback(String host) {
  if (host == 'localhost' || host.endsWith('.localhost')) return true;
  return InternetAddress.tryParse(host)?.isLoopback ?? false;
}

String? _env(Map<String, String> env, String upper) {
  for (final k in [upper, upper.toLowerCase()]) {
    final v = env[k]?.trim();
    if (v != null && v.isNotEmpty) return v;
  }
  return null;
}

bool _inCidr(InternetAddress ip, String cidr) {
  final slash = cidr.indexOf('/');
  final net = InternetAddress.tryParse(cidr.substring(0, slash));
  final bits = int.tryParse(cidr.substring(slash + 1));
  if (net == null || bits == null || net.type != ip.type) return false;
  final a = ip.rawAddress;
  final b = net.rawAddress;
  if (bits < 0 || bits > a.length * 8) return false;
  for (var i = 0; i < bits; i++) {
    final mask = 0x80 >> (i % 8);
    if ((a[i ~/ 8] & mask) != (b[i ~/ 8] & mask)) return false;
  }
  return true;
}

/// Semantik NO_PROXY seperti Go (`golang.org/x/net/http/httpproxy`):
/// `*`, CIDR, IP persis, `.domain` (hanya subdomain), `domain` (domain itu dan
/// subdomainnya), opsional `:port`.
bool _noProxyMatches(String noProxy, String host, int port) {
  final ip = InternetAddress.tryParse(host);
  for (var entry in noProxy.split(',')) {
    entry = entry.trim().toLowerCase();
    if (entry.isEmpty) continue;
    if (entry == '*') return true;
    if (entry.contains('/')) {
      if (ip != null && _inCidr(ip, entry)) return true;
      continue;
    }
    int? entryPort;
    final pm = RegExp(r'^(\[[^\]]+\]|[^:]+):(\d+)$').firstMatch(entry);
    if (pm != null) {
      entry = pm.group(1)!;
      entryPort = int.parse(pm.group(2)!);
    }
    if (entryPort != null && entryPort != port) continue;
    if (entry.startsWith('[') && entry.endsWith(']')) {
      entry = entry.substring(1, entry.length - 1);
    }
    final entryIp = InternetAddress.tryParse(entry);
    if (entryIp != null) {
      if (ip != null && ip.address == entryIp.address) return true;
      continue;
    }
    if (entry.startsWith('*.')) entry = entry.substring(1);
    if (entry.startsWith('.')) {
      if (host.endsWith(entry)) return true;
    } else if (host == entry || host.endsWith('.$entry')) {
      return true;
    }
  }
  return false;
}

/// URL proxy untuk [cluster], atau null bila koneksi langsung.
///
/// `proxy-url` kubeconfig selalu menang. Selain itu `HTTPS_PROXY` /
/// `https_proxy` (atau `HTTP_PROXY` untuk server `http://`) dari [env],
/// kecuali host cocok `NO_PROXY` / `no_proxy` atau berupa loopback.
Uri? proxyFor(KubeCluster cluster, Map<String, String> env) {
  final explicit = cluster.proxyUrl;
  if (explicit != null) return explicit;
  final server = cluster.server;
  final host = server.host.toLowerCase();
  if (_isLoopback(host)) return null;
  final raw = _env(
    env,
    server.scheme == 'https' ? 'HTTPS_PROXY' : 'HTTP_PROXY',
  );
  if (raw == null) return null;
  final noProxy = _env(env, 'NO_PROXY');
  if (noProxy != null && _noProxyMatches(noProxy, host, server.port)) {
    return null;
  }
  final uri = Uri.tryParse(raw.contains('://') ? raw : 'http://$raw');
  if (uri == null || uri.host.isEmpty) {
    throw KubeTransportException(
      'Alamat proxy di environment tidak valid.',
      hint: 'Periksa HTTPS_PROXY / HTTP_PROXY di shell Anda.',
      kind: KubeTransportErrorKind.config,
    );
  }
  return uri;
}

/// Dialer yang sesuai untuk [cluster]: proxy HTTP(S), SOCKS5, atau langsung.
RawDialer dialerFor(KubeCluster cluster, Map<String, String> env) {
  final proxy = proxyFor(cluster, env);
  if (proxy == null) return directDialer();
  return switch (proxy.scheme) {
    'http' || 'https' => httpConnectDialer(proxy),
    'socks5' || 'socks5h' => socks5Dialer(proxy),
    _ => throw KubeTransportException(
      'Skema proxy "${proxy.scheme}" tidak didukung.',
      hint: 'Gunakan http://, https://, atau socks5://.',
      kind: KubeTransportErrorKind.config,
    ),
  };
}

/// Masa berlaku terlama sertifikat server yang diterima macOS, untuk
/// sertifikat yang terbit sejak 1 Juli 2019.
const kMacMaxCertificateDays = 825;

/// Alasan pasti dari masa berlaku sertifikat server yang DITOLAK; null bila
/// masa berlakunya bukan penyebabnya.
KubeTransportException? certificateProblem(
  DateTime start,
  DateTime end, {
  required bool macOS,
  DateTime? now,
}) {
  final t = now ?? DateTime.now();
  const day = certificateDay;
  if (t.isAfter(end)) {
    return KubeTransportException(
      'Sertifikat API server sudah kedaluwarsa sejak ${day(end)}.',
      hint: 'Minta admin cluster memperbaruinya.',
      kind: KubeTransportErrorKind.tls,
    );
  }
  if (t.isBefore(start)) {
    return KubeTransportException(
      'Sertifikat API server baru berlaku mulai ${day(start)}.',
      hint: 'Periksa tanggal dan jam di Mac ini.',
      kind: KubeTransportErrorKind.tls,
    );
  }
  final life = end.difference(start);
  if (macOS &&
      life > const Duration(days: kMacMaxCertificateDays) &&
      !start.isBefore(DateTime.utc(2019, 7))) {
    return KubeTransportException(
      'Sertifikat API server berlaku ${life.inDays} hari, sedangkan macOS '
      'menolak sertifikat server yang berlaku lebih dari '
      '$kMacMaxCertificateDays hari.',
      hint:
          'Ini batas dari macOS, bukan dari cluster atau kubeconfig Anda '
          '(kubectl biasanya tidak terkena). Minta admin cluster menerbitkan ulang '
          'sertifikat API server dengan masa berlaku paling lama '
          '$kMacMaxCertificateDays hari.',
      kind: KubeTransportErrorKind.tls,
    );
  }
  return null;
}

/// Tanggal (zona lokal) untuk pesan dan dialog sertifikat.
String certificateDay(DateTime d) {
  final l = d.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${l.year}-${two(l.month)}-${two(l.day)}';
}

/// Sertifikat API server yang ditolak, dengan rincian untuk dialog sematan.
///
/// [pinned] null: ditolak HANYA karena masa berlakunya di atas
/// [kMacMaxCertificateDays] hari (rantai ke CA kubeconfig, nama, dan
/// tanggalnya sudah diperiksa sendiri), jadi pengguna boleh menyematkan
/// [fingerprint]. [pinned] berisi: cluster ini sudah menyematkan sidik jari
/// lain, jadi sertifikatnya berganti dan TIDAK bisa disematkan dari sini.
class KubeCertificateRefusal extends KubeTransportException {
  KubeCertificateRefusal(
    super.message, {
    super.hint,
    required this.host,
    required this.subject,
    required this.start,
    required this.end,
    required this.fingerprint,
    this.pinned,
    this.server,
  }) : super(kind: KubeTransportErrorKind.tls);

  /// [kubeServerIdentity] server cluster yang menolak sertifikat ini; sematan
  /// hanya boleh disimpan untuk server itu.
  final String? server;

  /// Nama yang diverifikasi (tls-server-name atau host server).
  final String host;

  /// Subjek sertifikat, mis. `/CN=kube-apiserver`.
  final String subject;
  final DateTime start;
  final DateTime end;

  /// SHA-256 sertifikat yang ditolak (lihat [sha256Fingerprint]).
  final String fingerprint;

  /// Sidik jari yang tersemat untuk cluster ini, bila berbeda.
  final String? pinned;

  /// Boleh disematkan dari dialog.
  bool get pinnable => pinned == null;

  int get days => end.difference(start).inDays;
}

/// Keputusan atas sertifikat server yang ditolak platform.
sealed class CertificateDecision {
  const CertificateDecision();
}

/// Diterima: sidik jari tersemat cocok persis, dan sertifikatnya sah bila
/// aturan 825 hari diabaikan.
class CertificateAccepted extends CertificateDecision {
  const CertificateAccepted();
}

/// Ditolak. [reason] null = pakai galat platform apa adanya.
class CertificateRefused extends CertificateDecision {
  const CertificateRefused(this.reason);
  final KubeTransportException? reason;
}

/// Putuskan sertifikat server yang DITOLAK platform. Sematan hanya bisa
/// mengabaikan aturan [kMacMaxCertificateDays] hari: rantai ke CA kubeconfig
/// ([anchors]), nama [host], dan masa berlaku tetap diperiksa lewat
/// [verifyServerCertificate].
///
/// [pinned]: sidik jari yang tersemat untuk server cluster ini (null = belum
/// ada). Sidik jari lain selalu ditolak dan tidak pernah ditawarkan untuk
/// disematkan.
CertificateDecision decideServerCertificate({
  required List<int> der,
  required String subject,
  required DateTime start,
  required DateTime end,
  required List<Uint8List> anchors,
  required String host,
  required bool macOS,
  String? pinned,
  String? server,
  DateTime? now,
}) {
  final t = now ?? DateTime.now();
  final fingerprint = sha256Fingerprint(der);
  if (pinned != null && pinned != fingerprint) {
    // Diperiksa juga, hanya untuk sarannya: sertifikat baru yang bahkan tidak
    // sah untuk CA kubeconfig dan nama ini hampir pasti bukan dari admin.
    final problem = anchors.isEmpty
        ? null
        : verifyServerCertificate(der, anchors, host: host, now: t);
    return CertificateRefused(
      certificateChanged(
        host: host,
        subject: subject,
        start: start,
        end: end,
        fingerprint: fingerprint,
        pinned: pinned,
        server: server,
        problem: problem,
      ),
    );
  }
  final reason = certificateProblem(start, end, macOS: macOS, now: t);
  // Hanya masa berlaku yang terlalu panjang: kedaluwarsa dan belum berlaku
  // punya pesannya sendiri dan tidak pernah bisa disematkan.
  final lifetimeOnly = reason != null && !t.isAfter(end) && !t.isBefore(start);
  if (!lifetimeOnly) return CertificateRefused(reason);
  final problem = verifyServerCertificate(der, anchors, host: host, now: t);
  if (problem != null) {
    // Tanpa CA di kubeconfig: tidak bisa diperiksa sendiri, pesan lama.
    if (anchors.isEmpty) return CertificateRefused(reason);
    return CertificateRefused(
      KubeTransportException(
        reason.message,
        hint:
            'Sertifikat ini juga gagal pemeriksaan lain ($problem), jadi tidak '
            'bisa dipercayai dari HegiKetok. Periksa certificate-authority'
            '(-data) dan tls-server-name di kubeconfig. Bila keduanya benar, '
            'mungkin ada yang menyadap koneksi; tanyakan admin cluster.',
        kind: KubeTransportErrorKind.tls,
      ),
    );
  }
  if (pinned == fingerprint) return const CertificateAccepted();
  return CertificateRefused(
    KubeCertificateRefusal(
      reason.message,
      hint:
          'Selain masa berlakunya, sertifikat ini sah: ditandatangani CA di '
          'kubeconfig dan cocok untuk nama $host. Anda bisa mempercayainya '
          'untuk cluster ini saja, atau meminta admin cluster menerbitkan '
          'ulang sertifikat API server dengan masa berlaku paling lama '
          '$kMacMaxCertificateDays hari.',
      host: host,
      subject: subject,
      start: start,
      end: end,
      fingerprint: fingerprint,
      server: server,
    ),
  );
}

/// Penolakan karena sertifikat [fingerprint] berbeda dari sematan [pinned].
/// Tidak pernah bisa disematkan dari sini. [problem]: sertifikat baru itu
/// juga gagal pemeriksaan rantai ke CA kubeconfig atau nama [host] (null =
/// lolos atau tidak diperiksa); sarannya lalu tidak mengajak menghapus
/// sematan.
KubeCertificateRefusal certificateChanged({
  required String host,
  required String subject,
  required DateTime start,
  required DateTime end,
  required String fingerprint,
  required String pinned,
  String? server,
  String? problem,
}) => KubeCertificateRefusal(
  'Sertifikat API server berbeda dari yang Anda percayai untuk cluster '
  'ini. Sidik jari tersemat: $pinned. Sidik jari sekarang: $fingerprint.',
  hint: problem != null
      ? 'Sertifikat baru ini juga tidak sah untuk cluster ini ($problem): '
            'tidak ditandatangani CA di kubeconfig atau tidak cocok untuk '
            'nama $host. Kemungkinan besar ada yang menyadap koneksi. Jangan '
            'hapus sematan; tanyakan admin cluster.'
      : 'Bisa jadi admin cluster menerbitkan sertifikat baru, bisa juga ada '
            'yang menyadap koneksi. Tanyakan admin cluster. Bila sertifikat '
            'baru itu memang benar, hapus sematan di Pengaturan cluster, lalu '
            'sambungkan lagi.',
  host: host,
  subject: subject,
  start: start,
  end: end,
  fingerprint: fingerprint,
  pinned: pinned,
  server: server,
);

/// `HttpClient` untuk satu cluster. Proxy ditangani dialer ([findProxy]
/// selalu DIRECT); TLS dipasang di `connectionFactory` dengan
/// `SecurityContext` milik cluster ini.
class KubeTransport {
  KubeTransport({
    required this.cluster,
    required this.dial,
    KubeCredential? credential,
    this.handshakeTimeout = kDialTimeout,
    this.pinnedCertificate,
  }) : _credential = credential {
    _httpClient = _newClient(_buildContext(credential));
  }

  final KubeCluster cluster;
  KubeCredential? _credential;

  /// Kredensial yang sertifikat kliennya (bila ada) dipakai untuk TLS.
  KubeCredential? get credential => _credential;

  /// Pembuka koneksi TCP mentah (langsung, proxy, atau terowongan SSH).
  final RawDialer dial;

  /// Batas waktu tegas jabat tangan TLS dengan API server.
  final Duration handshakeTimeout;

  /// Sidik jari SHA-256 yang disematkan pengguna untuk server cluster ini
  /// (lihat [decideServerCertificate]); null = tidak ada.
  final String? pinnedCertificate;

  /// Sertifikat CA dari kubeconfig (DER), untuk memeriksa sendiri rantai
  /// sertifikat yang tersemat. Kosong = CA sistem: sematan tidak berlaku.
  List<Uint8List> _anchors = const [];
  late HttpClient _httpClient;

  /// HttpClient yang berlaku. Bisa berganti lewat [useCredential] (sertifikat
  /// klien dirotasi), jadi jangan disimpan — ambil lagi tiap permintaan.
  HttpClient get httpClient => _httpClient;

  /// HttpClient lama (sertifikat klien lama), sudah `close()` biasa: ia
  /// menutup sendiri begitu koneksinya (mis. watch) selesai. Referensinya
  /// disimpan hanya agar [close] bisa memutus paksa koneksi yang masih
  /// tersisa; dibatasi [_maxRetired] — yang tertua diputus paksa.
  final _retired = <HttpClient>[];
  static const _maxRetired = 4;
  bool _closed = false;

  HttpClient _newClient(SecurityContext context) => HttpClient()
    ..findProxy = ((_) => 'DIRECT')
    ..connectionFactory = (uri, proxyHost, proxyPort) =>
        _connect(uri, proxyHost, proxyPort, context);

  /// Pakai [cred] untuk permintaan berikutnya. Bila sertifikat/kunci kliennya
  /// berbeda dari yang sedang dipakai (mis. plugin exec merotasi sertifikat),
  /// `SecurityContext` dan HttpClient dibangun ulang; koneksi lama tidak
  /// dipakai lagi. Bila PEM baru rusak, [KubeTransportException] dilempar dan
  /// transport tetap memakai kredensial lama.
  ///
  /// Kredensial yang lebih tua ([KubeCredential.serial] lebih kecil) dari
  /// yang sedang dipakai diabaikan: permintaan paralel yang masih membawa
  /// kredensial pra-rotasi tidak membangun ulang ke sertifikat lama.
  /// Setelah [close], tidak melakukan apa-apa.
  void useCredential(KubeCredential? cred) {
    if (_closed || cred == null) return;
    final cur = _credential;
    if (cur != null && cred.serial < cur.serial) return;
    if (cur?.clientCertPem == cred.clientCertPem &&
        cur?.clientKeyPem == cred.clientKeyPem) {
      _credential = cred;
      return;
    }
    final context = _buildContext(cred);
    final old = _httpClient;
    _httpClient = _newClient(context);
    _credential = cred;
    old.close();
    _retired.add(old);
    while (_retired.length > _maxRetired) {
      _retired.removeAt(0).close(force: true);
    }
  }

  /// Nama yang dipakai untuk SNI dan verifikasi sertifikat.
  String get verifyHost => cluster.tlsServerName ?? cluster.server.host;

  SecurityContext _buildContext(KubeCredential? credential) {
    final caData = cluster.caData;
    final caFile = cluster.caFile;
    if (cluster.insecureSkipTlsVerify && (caData != null || caFile != null)) {
      // Sama seperti kubectl: CA kustom dan lewati-verifikasi bertentangan.
      throw KubeTransportException(
        'Cluster "${cluster.name}" memakai insecure-skip-tls-verify sekaligus '
        'CA kustom; kombinasi ini ditolak (kubectl pun menolaknya).',
        hint: 'Hapus salah satunya dari kubeconfig.',
        kind: KubeTransportErrorKind.config,
      );
    }
    final ctx = SecurityContext(
      withTrustedRoots: caData == null && caFile == null,
    );
    if (caData != null || caFile != null) {
      final List<int> bytes;
      if (caData != null) {
        try {
          bytes = base64.decode(caData.replaceAll(RegExp(r'\s'), ''));
        } on FormatException {
          throw KubeTransportException(
            'certificate-authority-data cluster "${cluster.name}" bukan '
            'base64 yang valid.',
            hint: 'Periksa kubeconfig untuk cluster ini.',
            kind: KubeTransportErrorKind.config,
          );
        }
      } else {
        try {
          bytes = File(caFile!).readAsBytesSync();
        } on FileSystemException {
          throw KubeTransportException(
            'Berkas CA cluster "${cluster.name}" tidak bisa dibaca: $caFile.',
            hint: 'Pastikan berkas itu ada dan bisa dibaca.',
            kind: KubeTransportErrorKind.config,
          );
        }
      }
      try {
        ctx.setTrustedCertificatesBytes(bytes);
        _anchors = certificatesFrom(bytes);
      } on TlsException {
        throw KubeTransportException(
          'Sertifikat CA cluster "${cluster.name}" tidak bisa dibaca.',
          hint: 'Pastikan isinya sertifikat PEM yang valid.',
          kind: KubeTransportErrorKind.config,
        );
      }
    }
    final cert = credential?.clientCertPem;
    final key = credential?.clientKeyPem;
    if ((cert == null) != (key == null)) {
      throw KubeTransportException(
        'Sertifikat klien dan kuncinya harus ada berpasangan.',
        hint: 'Periksa client-certificate dan client-key di kubeconfig.',
        kind: KubeTransportErrorKind.config,
      );
    }
    if (cert != null && key != null) {
      try {
        ctx
          ..useCertificateChainBytes(utf8.encode(cert))
          ..usePrivateKeyBytes(utf8.encode(key));
      } on TlsException {
        throw KubeTransportException(
          'Sertifikat atau kunci klien tidak bisa dibaca.',
          hint: 'Pastikan keduanya PEM yang valid dan saling cocok.',
          kind: KubeTransportErrorKind.config,
        );
      }
    }
    return ctx;
  }

  Future<ConnectionTask<Socket>> _connect(
    Uri uri,
    String? proxyHost,
    int? proxyPort,
    SecurityContext context,
  ) async {
    final secure = uri.scheme == 'https';
    final name = uri.host == cluster.server.host ? verifyHost : uri.host;
    final scope = ConnectScope();
    // Permintaan yang meminta koneksi ini ikut membatalkannya bila waktunya
    // habis sebelum tersambung.
    ConnectScope.current?.own(scope.cancel);

    Future<Socket> open() async {
      final raw = await dial(uri.host, uri.port);
      scope.own(() {
        raw.destroy();
        BridgeLink.of(raw)?.cut();
      });
      if (scope.cancelled) throw const SocketException('Koneksi dibatalkan.');
      if (!secure) return raw;
      KubeTransportException? refusal;
      Uint8List? accepted;
      // Sematan hanya untuk server cluster itu sendiri.
      final own = uri.host == cluster.server.host;
      try {
        final tls = await secureBridged(
          raw,
          host: name,
          context: context,
          timeout: handshakeTimeout,
          onTimeout: () => KubeTransportException(
            'API server $name menerima koneksi, tetapi tidak menyelesaikan '
            'jabat tangan TLS dalam ${handshakeTimeout.inSeconds} detik.',
            hint:
                'Servernya mungkin kelebihan beban, atau ada firewall atau '
                'load balancer yang menahan koneksinya.',
            kind: KubeTransportErrorKind.unreachable,
          ),
          onBadCertificate: (cert) {
            if (cluster.insecureSkipTlsVerify) return true;
            if (!own) {
              refusal = certificateProblem(
                cert.startValidity,
                cert.endValidity,
                macOS: Platform.isMacOS,
              );
              return false;
            }
            final decision = decideServerCertificate(
              der: cert.der,
              subject: cert.subject,
              start: cert.startValidity,
              end: cert.endValidity,
              anchors: _anchors,
              host: name,
              macOS: Platform.isMacOS,
              pinned: pinnedCertificate,
              server: kubeServerIdentity(cluster.server),
            );
            switch (decision) {
              case CertificateAccepted():
                accepted = cert.der;
                return true;
              case CertificateRefused(:final reason):
                refusal = reason; // hanya untuk menjelaskan penolakannya
                return false;
            }
          },
        );
        final ok = accepted;
        final peer = tls.peerCertificate;
        // Diterima lewat sematan: sertifikat yang diperiksa harus sertifikat
        // yang benar-benar dipakai server di jabat tangan ini.
        if (ok != null && !_sameBytes(peer?.der, ok)) {
          tls.destroy();
          throw KubeTransportException(
            'Sertifikat API server $name tidak bisa diverifikasi.',
            kind: KubeTransportErrorKind.tls,
          );
        }
        // Ada sematan: sertifikat lain DITOLAK, juga yang sah menurut
        // platform (mis. sertifikat baru dari CA yang sama), sebelum satu
        // bita permintaan pun terkirim.
        final pin = own ? pinnedCertificate : null;
        if (pin != null) {
          final fp = peer == null ? null : sha256Fingerprint(peer.der);
          if (fp != pin) {
            tls.destroy();
            if (peer == null) {
              throw KubeTransportException(
                'Sertifikat API server $name tidak bisa diverifikasi.',
                kind: KubeTransportErrorKind.tls,
              );
            }
            throw certificateChanged(
              host: name,
              subject: peer.subject,
              start: peer.startValidity,
              end: peer.endValidity,
              fingerprint: fp!,
              pinned: pin,
              server: kubeServerIdentity(cluster.server),
            );
          }
        }
        return tls;
      } on HandshakeException {
        final reason = refusal;
        if (reason != null) throw reason;
        rethrow;
      }
    }

    final opened = scope.run(open).then((s) {
      if (scope.cancelled) {
        s.destroy();
        throw const SocketException('Koneksi dibatalkan.');
      }
      scope.finish();
      return s;
    });
    // HttpClient baru memasang pendengar pada future ini setelah beberapa
    // langkah async; dialer yang gagal sangat cepat (mis. kanal SSH ditolak
    // seketika) akan tercatat sebagai galat tak tertangani. `ignore()` hanya
    // menandainya tertangani — HttpClient tetap menerima galatnya.
    final socket = Future.any([
      opened,
      scope.whenCancelled.then<Socket>(
        (_) => throw const SocketException('Koneksi dibatalkan.'),
      ),
    ])..ignore();
    return ConnectionTask.fromSocket(socket, scope.cancel);
  }

  void close() {
    _closed = true;
    _httpClient.close(force: true);
    for (final c in _retired) {
      c.close(force: true);
    }
    _retired.clear();
  }
}

bool _sameBytes(List<int>? a, List<int> b) {
  if (a == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
