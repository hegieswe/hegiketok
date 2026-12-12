// Pintu ke lab Kubernetes lokal (`testlab/`, cluster k3d `hegilab`) untuk tes
// integrasi. Semua akses tes ke API sungguhan WAJIB lewat berkas ini.
//
// Pengaman: kubeconfig hanya dipakai bila jelas milik lab. Alamat server
// diperiksa SEBELUM koneksi apa pun dibuka, proxy dan plugin login ditolak
// (keduanya bisa membawa tes keluar dari mesin ini), dan sesi tes hanya bisa
// men-dial alamat lab itu. Alasan penolakan tidak pernah memuat isi berkas.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/models/ssh_credentials.dart';
import 'package:nexus_term/src/ssh/known_hosts.dart';
import 'package:nexus_term/src/ssh/ssh_connector.dart';

const labAdminConfig = 'testlab/kube/config';
const labLimitedConfig = 'testlab/kube/limited.config';
const labBastionConfig = 'testlab/kube/via-bastion.config';
const labSshKey = 'testlab/keys/hegi_lab';

/// Nama entri cluster di semua kubeconfig lab (ditulis testlab/k8s/cluster.sh).
const _labCluster = 'k3d-hegilab';

/// Satu-satunya server bukan loopback yang diterima, dan hanya lewat
/// [labBastionContext]: nama di jaringan Docker lab, tidak bisa dijangkau
/// langsung, hanya di-dial dari sisi bastion SSH lab di [labSshPort].
const labBastionServer = 'https://k3d-hegilab-server-0:6443';
const labSshHost = '127.0.0.1';
const labSshPort = 2201;

/// Alasan menolak [server] sebagai lab, atau null bila benar loopback.
///
/// Hanya `localhost` persis atau ALAMAT IP loopback. Nama yang sekadar
/// berawalan sama (`127.0.0.1.example.org`, `localhost.example.org`) bisa
/// menunjuk ke mana saja lewat DNS.
String? nonLoopbackReason(Uri server) {
  final ok =
      server.scheme == 'https' &&
      server.userInfo.isEmpty &&
      (server.host == 'localhost' ||
          (InternetAddress.tryParse(server.host)?.isLoopback ?? false));
  return ok
      ? null
      : 'Server kubeconfig "${server.host}" bukan loopback; tes hanya boleh '
            'memakai lab lokal.';
}

/// Baca kubeconfig lab di [path]. Tepat satu hasil yang terisi.
({KubeContext? context, String? reason}) _read(
  String path,
  String? Function(Uri server) serverReason,
) {
  ({KubeContext? context, String? reason}) no(String why) =>
      (context: null, reason: why);
  final String text;
  try {
    text = File(path).readAsStringSync();
  } on FileSystemException {
    return no('$path tidak ada; jalankan ./testlab/lab.sh k8s-up.');
  }
  final load = parseKubeconfig(text, sourcePath: path);
  if (load.contexts.length != 1 || load.problems.isNotEmpty) {
    return no('$path bukan kubeconfig lab (harus berisi tepat satu konteks).');
  }
  final c = load.contexts.single;
  final why = serverReason(c.cluster.server);
  if (why != null) return no(why);
  if (c.cluster.name != _labCluster) {
    return no('$path bukan milik cluster lab $_labCluster.');
  }
  if (c.cluster.proxyUrl != null) {
    return no('$path memakai proxy-url; lab tidak pernah memakainya.');
  }
  if (c.cluster.insecureSkipTlsVerify) {
    return no('$path mematikan verifikasi TLS; lab tidak pernah begitu.');
  }
  if (c.user.exec != null || c.user.authProviderName != null) {
    return no('$path memakai plugin login; lab tidak pernah memakainya.');
  }
  return (context: c, reason: null);
}

({KubeContext? context, String? reason}) _readLoopback(String path) =>
    _read(path, nonLoopbackReason);

({KubeContext? context, String? reason}) _readBastion(String path) => _read(
  path,
  (server) => server.toString() == labBastionServer
      ? null
      : 'Server "${server.host}" bukan $labBastionServer.',
);

/// Konteks lab yang sudah lolos pemeriksaan; melempar bila tidak.
KubeContext labContext([String path = labAdminConfig]) {
  final r = _readLoopback(path);
  return r.context ?? (throw StateError(r.reason!));
}

KubeContext labBastionContext([String path = labBastionConfig]) {
  final r = _readBastion(path);
  return r.context ?? (throw StateError(r.reason!));
}

/// Dialer yang hanya mau ke server milik [context].
RawDialer _onlyTo(KubeContext context, RawDialer dial) => (host, port) {
  final s = context.cluster.server;
  if (host != s.host || port != s.port) {
    throw StateError('Tes mencoba menghubungi $host:$port di luar lab.');
  }
  return dial(host, port);
};

/// null bila lab siap dipakai; selain itu alasan untuk melewati tes.
/// [dial] dan [path] bisa diganti agar alasan-alasannya bisa diuji tanpa
/// mematikan lab.
Future<String?> kubeLabSkipReason({
  String path = labAdminConfig,
  RawDialer? dial,
  Duration timeout = const Duration(seconds: 3),
}) async {
  final r = _readLoopback(path);
  final context = r.context;
  if (context == null) return r.reason;
  final server = context.cluster.server;
  final where = '${server.host}:${server.port}';
  KubeClient? client;
  try {
    final credentials = KubeCredentialProvider(
      context.user,
      env: () async => const {},
    );
    client = KubeClient(
      context: context,
      credentials: credentials,
      requestTimeout: timeout,
      transport: KubeTransport(
        cluster: context.cluster,
        dial: _onlyTo(context, dial ?? directDialer(timeout: timeout)),
        credential: await credentials.get(),
      ),
    );
    await client.version().timeout(timeout);
    return null;
  } catch (_) {
    return 'Lab Kubernetes ($where) tidak menjawab; jalankan '
        './testlab/lab.sh k8s-up.';
  } finally {
    client?.close();
  }
}

/// Seperti [kubeLabSkipReason], untuk jalur lewat bastion SSH lab. Yang
/// dihubungi di sini hanya port SSH bastion di loopback.
Future<String?> kubeLabBastionSkipReason({
  String path = labBastionConfig,
  String keyPath = labSshKey,
  RawDialer? dial,
  Duration timeout = const Duration(seconds: 3),
}) async {
  final reason = _readBastion(path).reason;
  if (reason != null) return reason;
  if (!File(keyPath).existsSync()) {
    return 'Key SSH lab tidak ada; jalankan ./testlab/lab.sh up.';
  }
  try {
    final s = await (dial ?? directDialer(timeout: timeout))(
      labSshHost,
      labSshPort,
    ).timeout(timeout);
    s.destroy();
    return null;
  } catch (_) {
    return 'Bastion SSH lab ($labSshHost:$labSshPort) tidak menjawab; '
        'jalankan ./testlab/lab.sh up.';
  }
}

/// Sesi langsung ke lab; ditutup di akhir tes. Tanpa shell, tanpa proxy.
ClusterSession labSession([String path = labAdminConfig]) {
  final ctx = labContext(path);
  return _tracked(
    ClusterSession(
      ctx,
      ClusterSettings(contextKey: ctx.key),
      openSsh: (_) => throw StateError('tes ini tidak memakai SSH'),
      environment: () async => const {},
      dialer: (_, _) => _onlyTo(ctx, directDialer()),
    ),
  );
}

/// Sesi lewat bastion SSH lab. Kegagalan terowongan tidak pernah jatuh ke
/// koneksi langsung: dialer langsungnya melempar. [tlsServerName] mengganti
/// nama yang dicocokkan dengan sertifikat.
ClusterSession labBastionSession({String? tlsServerName}) {
  final ctx = labBastionContext();
  final c = ctx.cluster;
  final known = Directory.systemTemp.createTempSync('hegi-lab-known');
  addTearDown(() => known.deleteSync(recursive: true));
  return _tracked(
    ClusterSession(
      KubeContext(
        sourcePath: ctx.sourcePath,
        name: ctx.name,
        user: ctx.user,
        namespace: ctx.namespace,
        cluster: KubeCluster(
          name: c.name,
          server: c.server,
          caData: c.caData,
          caFile: c.caFile,
          tlsServerName: tlsServerName ?? c.tlsServerName,
        ),
      ),
      ClusterSettings(contextKey: ctx.key, sshHostId: 'lab-bastion'),
      environment: () async => const {},
      dialer: (_, _) =>
          (host, port) => throw StateError('harus lewat bastion'),
      openSsh: (_) => connectSsh(
        SshCredentials(
          host: labSshHost,
          port: labSshPort,
          username: 'hegi',
          privateKey: File(labSshKey).readAsStringSync(),
        ),
        knownHosts: KnownHostsStore(directory: known),
        verifyHostKey: (p) async =>
            p.host == labSshHost && p.port == labSshPort,
      ),
    ),
  );
}

ClusterSession _tracked(ClusterSession s) {
  addTearDown(() {
    if (!s.disposed) s.dispose();
  });
  return s;
}

/// Jalankan kubectl terhadap lab (admin). kubeconfig selalu eksplisit, dan
/// HOME diarahkan ke folder sementara karena kubectl menulis cache dan
/// membaca `kuberc` di `~/.kube` walau diberi --kubeconfig.
Future<String> labKubectl(List<String> args) async {
  labContext(); // melempar bila bukan lab
  final home = Directory.systemTemp.createTempSync('hegi-lab-home');
  try {
    final r = await Process.run(
      'kubectl',
      ['--kubeconfig', File(labAdminConfig).absolute.path, ...args],
      includeParentEnvironment: false,
      environment: {
        'PATH': Platform.environment['PATH'] ?? '',
        'HOME': home.path,
      },
    ).timeout(const Duration(seconds: 60));
    if (r.exitCode != 0) {
      throw StateError('kubectl ${args.first} gagal: ${r.stderr}');
    }
    return r.stdout as String;
  } finally {
    home.deleteSync(recursive: true);
  }
}
