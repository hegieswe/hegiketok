import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:yaml/yaml.dart';

/// Model dan parser kubeconfig. Hanya membaca berkas, tidak pernah menulis.

class KubeCluster {
  const KubeCluster({
    required this.name,
    required this.server,
    this.caData,
    this.caFile,
    this.insecureSkipTlsVerify = false,
    this.tlsServerName,
    this.proxyUrl,
  });

  final String name;
  final Uri server;
  final String? caData;
  final String? caFile;
  final bool insecureSkipTlsVerify;
  final String? tlsServerName;
  final Uri? proxyUrl;
}

class KubeExecConfig {
  const KubeExecConfig({
    required this.command,
    this.args = const [],
    this.env = const {},
    this.apiVersion = 'client.authentication.k8s.io/v1',
    this.interactiveMode = 'IfAvailable',
    this.writtenAs,
  });

  /// Yang dijalankan: nama di PATH, atau path yang sudah diselesaikan
  /// terhadap folder kubeconfig-nya.
  final String command;

  /// `command` seperti tertulis di kubeconfig, bila berbeda.
  final String? writtenAs;
  final List<String> args;
  final Map<String, String> env;
  final String apiVersion;
  final String interactiveMode;

  /// Untuk pesan: argumen yang salah ditulis di `command` (bisa memuat token)
  /// tidak ikut tampil.
  String get displayCommand {
    final text = writtenAs ?? command;
    final i = text.indexOf(RegExp(r'\s'));
    return i < 0 ? text : '${text.substring(0, i)} …';
  }
}

class KubeUser {
  const KubeUser({
    required this.name,
    this.token,
    this.tokenFile,
    this.clientCertData,
    this.clientCertFile,
    this.clientKeyData,
    this.clientKeyFile,
    this.exec,
    this.authProviderName,
    this.username,
    this.password,
    this.impersonates = false,
  });

  final String name;
  final String? token;
  final String? tokenFile;
  final String? clientCertData;
  final String? clientCertFile;
  final String? clientKeyData;
  final String? clientKeyFile;
  final KubeExecConfig? exec;
  final String? authProviderName;
  final String? username;
  final String? password;

  /// Ada `as`, `as-uid`, `as-groups`, atau `as-user-extra`: kubectl bertindak
  /// sebagai identitas lain, sedangkan app belum mendukungnya.
  final bool impersonates;

  /// Hanya punya nama pengguna dan sandi. Kubernetes menghapus cara login ini
  /// di 1.19. Bersama token, sertifikat, atau plugin, yang dipakai adalah cara
  /// itu.
  bool get basicAuthOnly =>
      (username != null || password != null) &&
      token == null &&
      tokenFile == null &&
      clientCertData == null &&
      clientCertFile == null &&
      exec == null &&
      authProviderName == null;
}

class KubeContext {
  const KubeContext({
    required this.sourcePath,
    required this.name,
    required this.cluster,
    required this.user,
    this.namespace,
  });

  final String sourcePath;
  final String name;
  final KubeCluster cluster;
  final KubeUser user;
  final String? namespace;

  String get key => '$sourcePath#$name';
}

/// Path server tanpa garis miring akhir; akar ("/") = kosong.
String kubeServerPath(Uri u) => u.path.replaceFirst(RegExp(r'/+$'), '');

/// Identitas server untuk mengenali konteks yang dialihkan ke server lain:
/// skema + host + port + path (Rancher melayani banyak cluster di satu host
/// dengan path berbeda). Userinfo (bisa berisi sandi), query, dan fragmen
/// tidak pernah ikut.
String kubeServerIdentity(Uri u) => Uri(
  scheme: u.scheme,
  host: u.host,
  port: u.port,
  path: kubeServerPath(u),
).toString();

/// Token dan data dikirim tanpa enkripsi: `http://` ke luar mesin ini.
/// (`http://127.0.0.1`, mis. `kubectl proxy`, tidak keluar dari mesin.)
bool isUnencrypted(KubeCluster c) {
  if (!c.server.isScheme('http')) return false;
  // Lewat proxy di mesin lain, alamat loopback pun dikirim keluar dulu.
  final proxy = c.proxyUrl;
  return !_staysHere(c.server.host) ||
      (proxy != null && !_staysHere(proxy.host));
}

/// Alamat loopback sungguhan. Nama seperti `127.0.0.1.nip.io` bukan.
bool _staysHere(String host) =>
    host.toLowerCase() == 'localhost' ||
    (InternetAddress.tryParse(host)?.isLoopback ?? false);

/// Apakah [a] dan [b] menuju tempat yang sama dengan cara yang sama: alamat,
/// verifikasi TLS, dan proxy. Bila berbeda, kredensial tidak boleh dikirim
/// tanpa persetujuan pengguna.
bool sameEndpoint(KubeCluster a, KubeCluster b) =>
    kubeServerIdentity(a.server) == kubeServerIdentity(b.server) &&
    a.server.userInfo == b.server.userInfo &&
    a.server.query == b.server.query &&
    a.caData == b.caData &&
    a.caFile == b.caFile &&
    a.insecureSkipTlsVerify == b.insecureSkipTlsVerify &&
    a.tlsServerName == b.tlsServerName &&
    a.proxyUrl == b.proxyUrl;

/// Apakah [a] dan [b] login dengan cara dan rahasia yang sama. Hanya ya/tidak:
/// nilai kredensial tidak pernah keluar dari sini (pesan, log, atau galat).
bool sameLogin(KubeUser a, KubeUser b) {
  final ea = a.exec, eb = b.exec;
  return a.name == b.name &&
      a.token == b.token &&
      a.tokenFile == b.tokenFile &&
      a.clientCertData == b.clientCertData &&
      a.clientCertFile == b.clientCertFile &&
      a.clientKeyData == b.clientKeyData &&
      a.clientKeyFile == b.clientKeyFile &&
      a.authProviderName == b.authProviderName &&
      a.username == b.username &&
      a.password == b.password &&
      a.impersonates == b.impersonates &&
      (ea == null) == (eb == null) &&
      (ea == null ||
          (ea.command == eb!.command &&
              ea.apiVersion == eb.apiVersion &&
              ea.interactiveMode == eb.interactiveMode &&
              listEquals(ea.args, eb.args) &&
              mapEquals(ea.env, eb.env)));
}

/// Apakah [a] dan [b] menghasilkan koneksi yang sama. Namespace bawaan
/// diabaikan — ia tidak mengubah ke mana atau sebagai siapa tab tersambung.
bool sameConnection(KubeContext a, KubeContext b) =>
    a.cluster.name == b.cluster.name &&
    sameEndpoint(a.cluster, b.cluster) &&
    sameLogin(a.user, b.user);

class KubeconfigProblem {
  const KubeconfigProblem({required this.path, required this.message});

  final String path;
  final String message;
}

class KubeconfigLoad {
  const KubeconfigLoad({
    this.contexts = const [],
    this.currentContext,
    this.problems = const [],
  });

  final List<KubeContext> contexts;
  final String? currentContext;
  final List<KubeconfigProblem> problems;
}

// ---------------------------------------------------------------------------

/// Teks yang ditulis di lebih dari satu baris. Sah untuk data sertifikat,
/// tetapi tidak untuk nama/rujukan/alamat: biasanya itu indentasi yang salah,
/// sehingga baris berikutnya (bisa jadi token) ikut terserap.
class _MultiLine {
  const _MultiLine(this.text);
  final String text;
}

dynamic _plain(YamlNode n) {
  if (n is YamlMap) {
    return <String, dynamic>{
      for (final e in n.nodes.entries)
        (e.key as YamlNode).value.toString(): _plain(e.value),
    };
  }
  if (n is YamlList) return [for (final e in n.nodes) _plain(e)];
  final v = n.value;
  return v is String && n.span.start.line != n.span.end.line
      ? _MultiLine(v)
      : v;
}

Map<String, dynamic>? _map(dynamic v) =>
    v is Map ? v.cast<String, dynamic>() : null;

/// Isian [field] yang bentuknya salah. Pesannya hanya menyebut nama isian,
/// tidak pernah nilainya: pesan ini tampil di beranda.
FormatException _badField(String field, [String must = 'teks satu baris']) =>
    FormatException('isian "$field" harus berupa $must');

/// Isian teks apa pun, termasuk kredensial. Map/daftar ditolak, tidak
/// dijadikan teks: isinya bisa token.
String? _value(Map<String, dynamic>? m, String field) {
  final v = m?[field];
  final s = switch (v) {
    null => null,
    _MultiLine(:final text) => text,
    String() || num() || bool() => v.toString(),
    _ => throw _badField(field, 'teks'),
  };
  return s == null || s.isEmpty ? null : s;
}

final _control = RegExp(r'[\x00-\x1f\x7f\u0085  ]');

/// Isian yang bisa tampil di layar (nama, rujukan, alamat, path): teks satu
/// baris.
String? _label(Map<String, dynamic>? m, String field) {
  final s = _value(m, field);
  if (s != null && (m![field] is _MultiLine || s.contains(_control))) {
    throw _badField(field);
  }
  return s;
}

/// Isian yang dianggap ada oleh kubectl: teks, daftar, dan map kosong tidak.
bool _filled(dynamic v) => switch (v) {
  null => false,
  final String s => s.isNotEmpty,
  final List<dynamic> l => l.isNotEmpty,
  final Map<dynamic, dynamic> m => m.isNotEmpty,
  _ => true,
};

/// Isian berupa blok (`exec`, `auth-provider`, …).
Map<String, dynamic>? _block(Map<String, dynamic> m, String field) {
  final v = m[field];
  return v == null ? null : _map(v) ?? (throw _badField(field, 'blok isian'));
}

/// Entri bernama (`clusters`, `users`, `contexts`) -> name => isi. Entri
/// dengan nama yang salah bentuk dilewati dan dilaporkan lewat [problem].
Map<String, Map<String, dynamic>> _named(
  Map<String, dynamic> root,
  String section,
  String inner,
  void Function(String) problem,
) {
  final out = <String, Map<String, dynamic>>{};
  final list = root[section];
  if (list is! List) return out;
  for (final (i, e) in list.indexed) {
    final m = _map(e);
    if (m == null) continue;
    try {
      final name = _label(m, 'name');
      if (name != null) out[name] = _map(m[inner]) ?? <String, dynamic>{};
    } on FormatException catch (e) {
      problem('Entri ke-${i + 1} di "$section" dilewati: ${e.message}.');
    }
  }
  return out;
}

String _dirOf(String p) {
  final i = p.lastIndexOf('/');
  if (i < 0) return '.';
  return i == 0 ? '/' : p.substring(0, i);
}

String _normalize(String p) {
  final abs = p.startsWith('/');
  final out = <String>[];
  for (final seg in p.split('/')) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      if (out.isNotEmpty && out.last != '..') {
        out.removeLast();
      } else if (!abs) {
        out.add('..');
      }
      continue;
    }
    out.add(seg);
  }
  final joined = out.join('/');
  return abs ? '/$joined' : (joined.isEmpty ? '.' : joined);
}

String? _resolvePath(
  Map<String, dynamic> m,
  String field,
  String baseDir,
  String home,
) {
  final s = _label(m, field);
  if (s == null) return null;
  if (s == '~') return home;
  if (s.startsWith('~/')) return _normalize('$home/${s.substring(2)}');
  if (s.startsWith('/')) return _normalize(s);
  return _normalize('$baseDir/$s');
}

/// Alamat server: `http(s)://host…`. Selain itu null — teks lain (mis. token
/// yang salah tempat) jangan sampai tampil sebagai "alamat" di kartu.
Uri? _serverUri(Map<String, dynamic> m) {
  final s = _label(m, 'server');
  if (s == null || s.contains(RegExp(r'\s'))) return null;
  final u = Uri.tryParse(s);
  return u != null && (u.isScheme('https') || u.isScheme('http')) &&
          u.host.isNotEmpty
      ? u
      : null;
}

KubeExecConfig? _parseExec(Map<String, dynamic>? m, String base, String home) {
  if (m == null) return null;
  final command = _label(m, 'command');
  if (command == null) throw const FormatException('exec tanpa command');
  // Seperti kubectl: path relatif mengikuti folder kubeconfig, nama tanpa
  // pemisah dicari di PATH.
  final resolved = command.contains('/')
      ? _resolvePath(m, 'command', base, home)!
      : command;
  final env = <String, String>{};
  final rawEnv = m['env'];
  if (rawEnv is List) {
    for (final e in rawEnv) {
      final em = _map(e);
      final n = _label(em, 'name');
      if (n != null) env[n] = _value(em, 'value') ?? '';
    }
  }
  return KubeExecConfig(
    command: resolved,
    writtenAs: resolved == command ? null : command,
    args: [
      if (m['args'] is List)
        for (final a in m['args'] as List) _value({'args': a}, 'args') ?? '',
    ],
    env: env,
    apiVersion:
        _label(m, 'apiVersion') ?? 'client.authentication.k8s.io/v1',
    interactiveMode: _label(m, 'interactiveMode') ?? 'IfAvailable',
  );
}

/// Parse satu kubeconfig. Tidak pernah melempar: error menjadi
/// [KubeconfigProblem]. Path relatif diselesaikan terhadap folder
/// [sourcePath]; `~` diperluas dengan [home] (default `$HOME`).
KubeconfigLoad parseKubeconfig(
  String yamlText, {
  required String sourcePath,
  String? home,
}) => _resolve(_parseFile(yamlText, sourcePath, home));

/// Isi satu berkas sebelum konteksnya dihubungkan ke cluster & pengguna.
class _ParsedFile {
  _ParsedFile(this.path);

  final String path;

  /// null = entrinya ada tetapi tidak valid.
  final clusters = <String, KubeCluster?>{};
  final users = <String, KubeUser?>{};
  final contexts = <({String name, String? cluster, String? user, String? namespace})>[];
  String? current;

  /// Berkasnya ada tetapi isinya tidak diketahui (tak terbaca atau bukan
  /// kubeconfig yang sah), jadi entri di dalamnya juga tidak diketahui.
  bool unknown = false;
  final problems = <KubeconfigProblem>[];

  void problem(String m) =>
      problems.add(KubeconfigProblem(path: path, message: m));
}

/// Hubungkan konteks di [file] ke cluster dan penggunanya. Rujukan yang tidak
/// ada di berkas itu sendiri dicari di [others], urut, yang pertama menang
/// (seperti kubectl dengan beberapa berkas `KUBECONFIG`). Entri yang ada
/// tetapi tidak valid tidak digantikan berkas lain: server atau identitas
/// lain tidak boleh terpakai diam-diam. Karena alasan yang sama, pencarian
/// berhenti pada berkas yang isinya tidak diketahui: entri yang dicari bisa
/// saja ada di situ.
KubeconfigLoad _resolve(
  _ParsedFile file, [
  List<_ParsedFile> others = const [],
]) {
  (T?, _ParsedFile?) find<T>(
    String? name,
    Map<String, T?> Function(_ParsedFile) of,
  ) {
    for (final f in [file, ...others]) {
      if (of(f).containsKey(name)) return (of(f)[name], null);
      if (f.unknown) return (null, f);
    }
    return (null, null);
  }

  String why(_ParsedFile? blocked) => blocked == null
      ? 'yang tidak ada atau tidak valid.'
      : 'yang tidak ada di berkas ini, dan berkas KUBECONFIG '
            '"${blocked.path}" yang diperiksa lebih dulu tidak bisa dibaca. '
            'Perbaiki berkas itu dulu.';

  final contexts = <KubeContext>[];
  final problems = [...file.problems];
  void problem(String m) =>
      problems.add(KubeconfigProblem(path: file.path, message: m));
  for (final c in file.contexts) {
    final (cluster, noCluster) = find(c.cluster, (f) => f.clusters);
    final (user, noUser) = find(c.user, (f) => f.users);
    if (cluster == null) {
      problem(
        'Konteks "${c.name}" merujuk cluster "${c.cluster ?? ''}" '
        '${why(noCluster)}',
      );
    } else if (user == null) {
      problem(
        'Konteks "${c.name}" merujuk pengguna "${c.user ?? ''}" '
        '${why(noUser)}',
      );
    } else {
      contexts.add(
        KubeContext(
          sourcePath: file.path,
          name: c.name,
          cluster: cluster,
          user: user,
          namespace: c.namespace,
        ),
      );
    }
  }
  return KubeconfigLoad(
    contexts: contexts,
    currentContext: file.current,
    problems: problems,
  );
}

_ParsedFile _parseFile(String yamlText, String sourcePath, String? home) {
  final out = _ParsedFile(sourcePath);
  final problem = out.problem;
  final homeDir = home ?? Platform.environment['HOME'] ?? '';
  final base = _dirOf(sourcePath);
  final Map<String, dynamic> root;
  try {
    final content = _plain(loadYamlNode(yamlText));
    final doc = _map(content);
    if (doc == null) {
      out.unknown = content != null; // berkas kosong: memang tanpa entri
      problem('Isi berkas bukan kubeconfig yang valid.');
      return out;
    }
    root = doc;
  } catch (e) {
    // Teks YamlException mengutip baris yang rusak, yang bisa memuat token
    // atau sertifikat: sebutkan letaknya saja.
    out.unknown = true;
    final at = e is YamlException ? e.span?.start : null;
    problem(
      'Berkas bukan YAML yang valid, periksa sintaksnya'
      '${at == null ? '' : ' di sekitar baris ${at.line + 1}'}.',
    );
    return out;
  }

  _named(root, 'clusters', 'cluster', problem).forEach((name, c) {
    out.clusters[name] = null;
    try {
      final server = _serverUri(c);
      if (server == null) {
        problem('Cluster "$name" tidak punya alamat server yang valid.');
        return;
      }
      // Jangan diabaikan bila rusak: tanpa proxy, koneksi akan langsung.
      final proxy = _label(c, 'proxy-url');
      final proxyUrl = proxy == null ? null : Uri.tryParse(proxy);
      if (proxy != null && (proxyUrl == null || proxyUrl.host.isEmpty)) {
        throw _badField('proxy-url', 'alamat yang valid');
      }
      out.clusters[name] = KubeCluster(
        name: name,
        server: server,
        caData: _value(c, 'certificate-authority-data'),
        caFile: _resolvePath(c, 'certificate-authority', base, homeDir),
        insecureSkipTlsVerify: c['insecure-skip-tls-verify'] == true,
        tlsServerName: _label(c, 'tls-server-name'),
        proxyUrl: proxyUrl,
      );
    } on FormatException catch (e) {
      problem('Cluster "$name" dilewati: ${e.message}.');
    }
  });

  _named(root, 'users', 'user', problem).forEach((name, u) {
    out.users[name] = null;
    try {
      out.users[name] = KubeUser(
        name: name,
        token: _value(u, 'token'),
        tokenFile: _resolvePath(u, 'tokenFile', base, homeDir),
        clientCertData: _value(u, 'client-certificate-data'),
        clientCertFile: _resolvePath(u, 'client-certificate', base, homeDir),
        clientKeyData: _value(u, 'client-key-data'),
        clientKeyFile: _resolvePath(u, 'client-key', base, homeDir),
        exec: _parseExec(_block(u, 'exec'), base, homeDir),
        authProviderName: _label(_block(u, 'auth-provider'), 'name'),
        username: _value(u, 'username'),
        password: _value(u, 'password'),
        impersonates: const [
          'as',
          'as-uid',
          'as-groups',
          'as-user-extra',
        ].any((k) => _filled(u[k])),
      );
    } on FormatException catch (e) {
      problem('Pengguna "$name" dilewati: ${e.message}.');
    }
  });

  _named(root, 'contexts', 'context', problem).forEach((name, c) {
    try {
      out.contexts.add((
        name: name,
        cluster: _label(c, 'cluster'),
        user: _label(c, 'user'),
        namespace: _label(c, 'namespace'),
      ));
    } on FormatException catch (e) {
      problem('Konteks "$name" dilewati: ${e.message}.');
    }
  });

  try {
    out.current = _label(root, 'current-context');
  } on FormatException catch (e) {
    problem('${e.message}.');
  }
  return out;
}

/// Urutan: isi `KUBECONFIG` (dipisah `:`) atau `~/.kube/config` bila kosong,
/// lalu [extraFiles]; tanpa duplikat.
List<String> kubeconfigPaths({
  required String home,
  String? kubeconfigEnv,
  List<String> extraFiles = const [],
}) {
  final fromEnv = (kubeconfigEnv ?? '').split(':').where((s) => s.isNotEmpty);
  final base = fromEnv.isEmpty ? ['$home/.kube/config'] : fromEnv.toList();
  final seen = <String>{};
  return [
    for (final p in [...base, ...extraFiles])
      if (seen.add(p)) p,
  ];
}

/// Folder rumah dan isi `KUBECONFIG` yang berlaku: dari shell login
/// ([shellEnv]), atau environment app bila di sana kosong.
({String home, String? kubeconfig}) kubeconfigLocation(
  Map<String, String> shellEnv,
) {
  String? pick(String k) {
    final v = shellEnv[k];
    return (v != null && v.isNotEmpty) ? v : Platform.environment[k];
  }

  return (home: pick('HOME') ?? '', kubeconfig: pick('KUBECONFIG'));
}

/// Baca semua kubeconfig. Berkas hilang/tak terbaca/rusak menjadi problem.
///
/// Rujukan antar-berkas (cluster atau pengguna di berkas lain) berlaku di
/// antara berkas `KUBECONFIG`; [extraFiles] berdiri sendiri-sendiri.
Future<KubeconfigLoad> loadKubeconfigs({
  required String home,
  String? kubeconfigEnv,
  List<String> extraFiles = const [],
}) async {
  final merged = kubeconfigPaths(home: home, kubeconfigEnv: kubeconfigEnv);
  final files = <_ParsedFile>[];
  for (final path in kubeconfigPaths(
    home: home,
    kubeconfigEnv: kubeconfigEnv,
    extraFiles: extraFiles,
  )) {
    try {
      files.add(_parseFile(await File(path).readAsString(), path, home));
    } on FileSystemException catch (e) {
      // ENOENT; `existsSync()` juga false bila foldernya tidak boleh dibuka.
      final missing = e.osError?.errorCode == 2;
      files.add(
        _ParsedFile(path)
          ..unknown = !missing
          ..problem(
            missing
                ? 'Berkas kubeconfig tidak ditemukan. Periksa path-nya.'
                : 'Berkas kubeconfig tidak bisa dibaca: ${e.message}. '
                      'Periksa izin aksesnya.',
          ),
      );
    } catch (e) {
      files.add(
        _ParsedFile(path)
          ..unknown = true
          ..problem('Berkas kubeconfig tidak bisa dibaca. ($e)'),
      );
    }
  }
  final shared = [
    for (final f in files)
      if (merged.contains(f.path)) f,
  ];
  final loads = [
    for (final f in files)
      _resolve(
        f,
        merged.contains(f.path)
            ? [
                for (final o in shared)
                  if (!identical(o, f)) o,
              ]
            : const [],
      ),
  ];
  return KubeconfigLoad(
    contexts: [for (final l in loads) ...l.contexts],
    currentContext: loads.map((l) => l.currentContext).nonNulls.firstOrNull,
    problems: [for (final l in loads) ...l.problems],
  );
}
