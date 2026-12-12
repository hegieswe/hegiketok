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
  });

  final String command;
  final List<String> args;
  final Map<String, String> env;
  final String apiVersion;
  final String interactiveMode;

  /// Untuk pesan: argumen yang salah ditulis di `command` (bisa memuat token)
  /// tidak ikut tampil.
  String get displayCommand {
    final i = command.indexOf(RegExp(r'\s'));
    return i < 0 ? command : '${command.substring(0, i)} …';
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

KubeExecConfig? _parseExec(Map<String, dynamic>? m) {
  if (m == null) return null;
  final command = _label(m, 'command');
  if (command == null) throw const FormatException('exec tanpa command');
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
    command: command,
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
}) {
  final homeDir = home ?? Platform.environment['HOME'] ?? '';
  final base = _dirOf(sourcePath);
  final Map<String, dynamic> root;
  try {
    final doc = _map(_plain(loadYamlNode(yamlText)));
    if (doc == null) {
      return KubeconfigLoad(
        problems: [
          KubeconfigProblem(
            path: sourcePath,
            message: 'Isi berkas bukan kubeconfig yang valid.',
          ),
        ],
      );
    }
    root = doc;
  } catch (e) {
    // Teks YamlException mengutip baris yang rusak, yang bisa memuat token
    // atau sertifikat: sebutkan letaknya saja.
    final at = e is YamlException ? e.span?.start : null;
    return KubeconfigLoad(
      problems: [
        KubeconfigProblem(
          path: sourcePath,
          message:
              'Berkas bukan YAML yang valid, periksa sintaksnya'
              '${at == null ? '' : ' di sekitar baris ${at.line + 1}'}.',
        ),
      ],
    );
  }

  final problems = <KubeconfigProblem>[];
  void problem(String m) =>
      problems.add(KubeconfigProblem(path: sourcePath, message: m));

  final clusters = <String, KubeCluster>{};
  _named(root, 'clusters', 'cluster', problem).forEach((name, c) {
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
      clusters[name] = KubeCluster(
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

  final users = <String, KubeUser>{};
  _named(root, 'users', 'user', problem).forEach((name, u) {
    try {
      users[name] = KubeUser(
        name: name,
        token: _value(u, 'token'),
        tokenFile: _resolvePath(u, 'tokenFile', base, homeDir),
        clientCertData: _value(u, 'client-certificate-data'),
        clientCertFile: _resolvePath(u, 'client-certificate', base, homeDir),
        clientKeyData: _value(u, 'client-key-data'),
        clientKeyFile: _resolvePath(u, 'client-key', base, homeDir),
        exec: _parseExec(_block(u, 'exec')),
        authProviderName: _label(_block(u, 'auth-provider'), 'name'),
        username: _value(u, 'username'),
        password: _value(u, 'password'),
      );
    } on FormatException catch (e) {
      problem('Pengguna "$name" dilewati: ${e.message}.');
    }
  });

  final contexts = <KubeContext>[];
  _named(root, 'contexts', 'context', problem).forEach((name, c) {
    try {
      final cn = _label(c, 'cluster');
      final un = _label(c, 'user');
      final namespace = _label(c, 'namespace');
      final cluster = clusters[cn];
      final user = users[un];
      if (cluster == null) {
        problem(
          'Konteks "$name" merujuk cluster "${cn ?? ''}" yang tidak '
          'ada atau tidak valid.',
        );
      } else if (user == null) {
        problem(
          'Konteks "$name" merujuk pengguna "${un ?? ''}" yang tidak '
          'ada atau tidak valid.',
        );
      } else {
        contexts.add(
          KubeContext(
            sourcePath: sourcePath,
            name: name,
            cluster: cluster,
            user: user,
            namespace: namespace,
          ),
        );
      }
    } on FormatException catch (e) {
      problem('Konteks "$name" dilewati: ${e.message}.');
    }
  });

  String? current;
  try {
    current = _label(root, 'current-context');
  } on FormatException catch (e) {
    problem('${e.message}.');
  }

  return KubeconfigLoad(
    contexts: contexts,
    currentContext: current,
    problems: problems,
  );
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

/// Baca semua kubeconfig. Berkas hilang/tak terbaca/rusak menjadi problem.
Future<KubeconfigLoad> loadKubeconfigs({
  required String home,
  String? kubeconfigEnv,
  List<String> extraFiles = const [],
}) async {
  final contexts = <KubeContext>[];
  final problems = <KubeconfigProblem>[];
  String? current;
  for (final path in kubeconfigPaths(
    home: home,
    kubeconfigEnv: kubeconfigEnv,
    extraFiles: extraFiles,
  )) {
    final String text;
    try {
      text = await File(path).readAsString();
    } on FileSystemException catch (e) {
      final missing = !File(path).existsSync();
      problems.add(
        KubeconfigProblem(
          path: path,
          message: missing
              ? 'Berkas kubeconfig tidak ditemukan. Periksa path-nya.'
              : 'Berkas kubeconfig tidak bisa dibaca: ${e.message}. '
                    'Periksa izin aksesnya.',
        ),
      );
      continue;
    } catch (e) {
      problems.add(
        KubeconfigProblem(
          path: path,
          message: 'Berkas kubeconfig tidak bisa dibaca. ($e)',
        ),
      );
      continue;
    }
    final r = parseKubeconfig(text, sourcePath: path, home: home);
    contexts.addAll(r.contexts);
    problems.addAll(r.problems);
    current ??= r.currentContext;
  }
  return KubeconfigLoad(
    contexts: contexts,
    currentContext: current,
    problems: problems,
  );
}
