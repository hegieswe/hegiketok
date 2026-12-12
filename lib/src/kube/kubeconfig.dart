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

/// Apakah [a] dan [b] menghasilkan koneksi yang sama: server, TLS, proxy, dan
/// semua isian pengguna/kredensial. Namespace bawaan diabaikan — ia tidak
/// mengubah ke mana atau sebagai siapa tab tersambung.
///
/// Hanya mengembalikan ya/tidak: nilai kredensial tidak pernah keluar dari
/// sini (pesan, log, atau galat).
bool sameConnection(KubeContext a, KubeContext b) {
  final ca = a.cluster, cb = b.cluster;
  final ua = a.user, ub = b.user;
  final ea = ua.exec, eb = ub.exec;
  return ca.name == cb.name &&
      kubeServerIdentity(ca.server) == kubeServerIdentity(cb.server) &&
      ca.server.userInfo == cb.server.userInfo &&
      ca.server.query == cb.server.query &&
      ca.caData == cb.caData &&
      ca.caFile == cb.caFile &&
      ca.insecureSkipTlsVerify == cb.insecureSkipTlsVerify &&
      ca.tlsServerName == cb.tlsServerName &&
      ca.proxyUrl == cb.proxyUrl &&
      ua.name == ub.name &&
      ua.token == ub.token &&
      ua.tokenFile == ub.tokenFile &&
      ua.clientCertData == ub.clientCertData &&
      ua.clientCertFile == ub.clientCertFile &&
      ua.clientKeyData == ub.clientKeyData &&
      ua.clientKeyFile == ub.clientKeyFile &&
      ua.authProviderName == ub.authProviderName &&
      ua.username == ub.username &&
      ua.password == ub.password &&
      (ea == null) == (eb == null) &&
      (ea == null ||
          (ea.command == eb!.command &&
              ea.apiVersion == eb.apiVersion &&
              ea.interactiveMode == eb.interactiveMode &&
              listEquals(ea.args, eb.args) &&
              mapEquals(ea.env, eb.env)));
}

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

dynamic _plain(dynamic v) {
  if (v is YamlMap) {
    return {for (final e in v.entries) e.key.toString(): _plain(e.value)};
  }
  if (v is YamlList) return [for (final e in v) _plain(e)];
  return v;
}

Map<String, dynamic>? _map(dynamic v) =>
    v is Map ? v.cast<String, dynamic>() : null;

String? _str(dynamic v) {
  if (v == null) return null;
  final s = v.toString();
  return s.isEmpty ? null : s;
}

/// Entri bernama (`clusters`, `users`, `contexts`) -> name => isi.
Map<String, Map<String, dynamic>> _named(dynamic list, String inner) {
  final out = <String, Map<String, dynamic>>{};
  if (list is! List) return out;
  for (final e in list) {
    final m = _map(e);
    final name = _str(m?['name']);
    if (m == null || name == null) continue;
    out[name] = _map(m[inner]) ?? <String, dynamic>{};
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

String? _resolvePath(dynamic v, String baseDir, String home) {
  final s = _str(v);
  if (s == null) return null;
  if (s == '~') return home;
  if (s.startsWith('~/')) return _normalize('$home/${s.substring(2)}');
  if (s.startsWith('/')) return _normalize(s);
  return _normalize('$baseDir/$s');
}

Uri? _uri(dynamic v) {
  final s = _str(v);
  return s == null ? null : Uri.tryParse(s);
}

KubeExecConfig? _parseExec(Map<String, dynamic>? m, String user) {
  if (m == null) return null;
  final command = _str(m['command']);
  if (command == null) {
    throw FormatException('pengguna "$user": exec tanpa command');
  }
  final env = <String, String>{};
  final rawEnv = m['env'];
  if (rawEnv is List) {
    for (final e in rawEnv) {
      final em = _map(e);
      final n = _str(em?['name']);
      if (n != null) env[n] = em!['value']?.toString() ?? '';
    }
  }
  return KubeExecConfig(
    command: command,
    args: [
      if (m['args'] is List)
        for (final a in m['args'] as List) a.toString(),
    ],
    env: env,
    apiVersion: _str(m['apiVersion']) ?? 'client.authentication.k8s.io/v1',
    interactiveMode: _str(m['interactiveMode']) ?? 'IfAvailable',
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
    final doc = _map(_plain(loadYaml(yamlText)));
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
  _named(root['clusters'], 'cluster').forEach((name, c) {
    final server = _uri(c['server']);
    if (server == null) {
      problem('Cluster "$name" tidak punya alamat server yang valid.');
      return;
    }
    clusters[name] = KubeCluster(
      name: name,
      server: server,
      caData: _str(c['certificate-authority-data']),
      caFile: _resolvePath(c['certificate-authority'], base, homeDir),
      insecureSkipTlsVerify: c['insecure-skip-tls-verify'] == true,
      tlsServerName: _str(c['tls-server-name']),
      proxyUrl: _uri(c['proxy-url']),
    );
  });

  final users = <String, KubeUser>{};
  _named(root['users'], 'user').forEach((name, u) {
    try {
      users[name] = KubeUser(
        name: name,
        token: _str(u['token']),
        tokenFile: _resolvePath(u['tokenFile'], base, homeDir),
        clientCertData: _str(u['client-certificate-data']),
        clientCertFile: _resolvePath(u['client-certificate'], base, homeDir),
        clientKeyData: _str(u['client-key-data']),
        clientKeyFile: _resolvePath(u['client-key'], base, homeDir),
        exec: _parseExec(_map(u['exec']), name),
        authProviderName: _str(_map(u['auth-provider'])?['name']),
        username: _str(u['username']),
        password: _str(u['password']),
      );
    } on FormatException catch (e) {
      problem(e.message);
    }
  });

  final contexts = <KubeContext>[];
  _named(root['contexts'], 'context').forEach((name, c) {
    final cn = _str(c['cluster']);
    final un = _str(c['user']);
    final cluster = cn == null ? null : clusters[cn];
    final user = un == null ? null : users[un];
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
          namespace: _str(c['namespace']),
        ),
      );
    }
  });

  return KubeconfigLoad(
    contexts: contexts,
    currentContext: _str(root['current-context']),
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
