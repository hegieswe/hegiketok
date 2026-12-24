// Pintu ke lab Kubernetes lokal (`testlab/`, cluster k3d `hegilab`) untuk tes
// integrasi. Semua akses tes ke API sungguhan WAJIB lewat berkas ini.
//
// Pengaman: kubeconfig hanya dipakai bila jelas milik lab. Alamat server
// diperiksa SEBELUM koneksi apa pun dibuka, proxy dan plugin login ditolak
// (keduanya bisa membawa tes keluar dari mesin ini), dan sesi tes hanya bisa
// men-dial alamat lab itu. Alasan penolakan tidak pernah memuat isi berkas.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/shell_env.dart' show runKilling;
import 'package:nexus_term/src/models/ssh_credentials.dart';
import 'package:nexus_term/src/ssh/known_hosts.dart';
import 'package:nexus_term/src/ssh/ssh_connector.dart';
import 'package:yaml/yaml.dart';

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

/// Lab ada dan menjawab, tetapi klien kita gagal memakainya. Ini BUKAN "lab
/// mati": tes harus gagal, bukan dilewati.
class LabClientBroken implements Exception {
  LabClientBroken(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Baca kubeconfig lab di [path]. Tepat satu hasil yang terisi. Berkas yang
/// ada tetapi tidak terbaca parser kita → [LabClientBroken].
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
  if (load.contexts.isEmpty || load.problems.isNotEmpty) {
    throw LabClientBroken(
      '$path ada tetapi tidak terbaca: '
      '${load.problems.map((p) => p.message).join(' ')}',
    );
  }
  if (load.contexts.length != 1) {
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

/// Catat apakah kegagalan terjadi saat membuka TCP (= tidak terjangkau).
class _Reach {
  _Reach(this._dial);
  final RawDialer _dial;
  bool unreachable = false;

  Future<Socket> call(String host, int port) async {
    try {
      return await _dial(host, port);
    } on SocketException {
      unreachable = true;
      rethrow;
    } on TimeoutException {
      unreachable = true;
      rethrow;
    }
  }
}

/// null bila lab menjawab; alasan untuk melewati tes bila lab tidak ada,
/// tidak terjangkau, atau diam. Server yang menjawab tetapi TLS, kredensial,
/// atau balasannya gagal kita olah → melempar [LabClientBroken].
/// [dial] dan [path] bisa diganti agar semuanya bisa diuji tanpa mematikan
/// lab.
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
  final off =
      'Lab Kubernetes ($where) tidak menjawab; jalankan '
      './testlab/lab.sh k8s-up.';
  final rawDial = _onlyTo(context, dial ?? directDialer(timeout: timeout));
  final reach = _Reach(rawDial);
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
        dial: reach.call,
        credential: await credentials.get(),
      ),
    );
    await client.version().timeout(timeout);
    return null;
  } catch (e) {
    if (reach.unreachable) return off;
    final f = describeKubeError(e, context: context);
    // Batas waktu: server yang diam, atau klien kita yang macet? Tanyakan
    // lewat jalur yang tidak memakai klien.
    final timedOut =
        e is TimeoutException || f.kind == KubeFailureKind.unreachable;
    if (timedOut && !await _answersTls(rawDial, server, timeout)) return off;
    throw LabClientBroken(
      'Lab Kubernetes ($where) menjawab, tetapi klien gagal: ${f.full}',
    );
  } finally {
    client?.close();
  }
}

/// Apakah [server] menyelesaikan jabat tangan TLS? Tanpa kredensial dan tanpa
/// memeriksa sertifikat: hanya untuk membedakan server diam dari klien rusak.
Future<bool> _answersTls(RawDialer dial, Uri server, Duration timeout) async {
  Socket? raw;
  try {
    raw = await dial(server.host, server.port).timeout(timeout);
    final tls = await SecureSocket.secure(
      raw,
      onBadCertificate: (_) => true,
    ).timeout(timeout);
    tls.destroy();
    return true;
  } on Exception {
    return false;
  } finally {
    raw?.destroy();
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
  const off =
      'Bastion SSH lab ($labSshHost:$labSshPort) tidak menjawab; '
      'jalankan ./testlab/lab.sh up.';
  try {
    final s = await (dial ?? directDialer(timeout: timeout))(
      labSshHost,
      labSshPort,
    ).timeout(timeout);
    s.destroy();
    return null;
  } on SocketException {
    return off;
  } on TimeoutException {
    return off;
  }
}

// ───────────────────────────── Kesiapan isi lab ─────────────────────────────

/// Bagian isi contoh lab yang belum siap, dari keluaran
/// `kubectl get pods,jobs,events -A -o json` ([items]) dan jumlah node yang
/// sudah punya metrik. Kosong = siap. Padanan `pending` di
/// testlab/k8s/cluster.sh (dipakai `lab.sh k8s-wait`); ubah keduanya.
List<String> labPending(List<Object?> items, {required int nodesWithMetrics}) {
  final objects = items.cast<Map<String, dynamic>>();
  Map<String, dynamic> meta(Map<String, dynamic> o) =>
      o['metadata'] as Map<String, dynamic>;
  Iterable<Map<String, dynamic>> pods(String ns, String app) => objects.where(
    (o) =>
        o['kind'] == 'Pod' &&
        meta(o)['namespace'] == ns &&
        (meta(o)['labels'] as Map?)?['app'] == app,
  );
  List<dynamic> containers(Map<String, dynamic> pod) =>
      (pod['status'] as Map)['containerStatuses'] as List? ?? const [];
  bool ready(Map<String, dynamic> pod) =>
      containers(pod).isNotEmpty &&
      containers(pod).every((c) => (c as Map)['ready'] == true);
  bool container(String app, bool Function(Map<dynamic, dynamic>) test) =>
      pods('shop', app).expand(containers).any((c) => test(c as Map));
  bool oom(Object? state) =>
      ((state as Map?)?['terminated'] as Map?)?['reason'] == 'OOMKilled';
  bool backOff(String app) => objects.any(
    (o) =>
        o['kind'] == 'Event' &&
        o['reason'] == 'BackOff' &&
        '${(o['involvedObject'] as Map)['name']}'.startsWith('$app-') &&
        (o['count'] as int? ?? 0) > 1,
  );

  final out = <String>[];
  for (final (ns, app, want) in [
    ('shop', 'api', 3),
    ('shop', 'web', 2),
    ('batch', 'db', 2),
    ('batch', 'node-agent', 3),
    ('team-a', 'sample', 1),
    ('load', 'pause', 500),
  ]) {
    final n = pods(ns, app).where(ready).length;
    if (n < want) out.add('pod $ns/$app siap $n/$want');
  }
  if (!container('crasher', (c) => (c['restartCount'] as int) > 0) ||
      !backOff('crasher')) {
    out.add('crasher belum CrashLoopBackOff');
  }
  if (!container('hungry', (c) => oom(c['state']) || oom(c['lastState']))) {
    out.add('hungry belum OOMKilled');
  }
  if (!container(
    'worker',
    (c) => const {
      'ImagePullBackOff',
      'ErrImagePull',
    }.contains(((c['state'] as Map)['waiting'] as Map?)?['reason']),
  )) {
    out.add('worker belum ImagePullBackOff');
  }
  if (pods('shop', 'pending').isEmpty) out.add('pod shop/pending belum ada');
  if (!objects.any(
    (o) =>
        o['kind'] == 'Job' &&
        '${meta(o)['name']}'.startsWith('tick-') &&
        ((o['status'] as Map)['conditions'] as List? ?? const []).any(
          (c) => (c as Map)['type'] == 'Complete' && c['status'] == 'True',
        ),
  )) {
    out.add('CronJob batch/tick belum selesai sekali');
  }
  if (nodesWithMetrics < 3) out.add('metrik node $nodesWithMetrics/3');
  return out;
}

/// Gagalkan tes dengan pesan yang jelas bila isi lab belum siap (baru saja
/// `k8s-up`). Diperiksa lewat kubectl, bukan klien yang sedang diuji. Dipakai
/// sebagai `setUpAll`.
Future<void> expectLabReady() async {
  final String objects;
  try {
    objects = await labKubectl(['get', 'pods,jobs,events', '-A', '-o', 'json']);
  } on ProcessException {
    return; // kubectl tidak terpasang: tidak bisa diperiksa.
  }
  var nodes = 0;
  try {
    final m = await labKubectl([
      'get',
      '--raw',
      '/apis/metrics.k8s.io/v1beta1/nodes',
    ]);
    nodes = ((jsonDecode(m) as Map)['items'] as List).length;
  } on StateError {
    // metrics-server belum melayani.
  }
  final pending = labPending(
    (jsonDecode(objects) as Map)['items'] as List,
    nodesWithMetrics: nodes,
  );
  if (pending.isNotEmpty) {
    fail(
      'lab masih menyiapkan: ${pending.join('; ')}. Jalankan '
      './testlab/lab.sh k8s-wait, lalu ulangi tes.',
    );
  }
}

/// Berapa lama lagi [pod] (container tunggal yang terus gagal) dimulai ulang
/// oleh kubelet; null bila ia sedang berjalan atau baru saja berhenti.
Duration? labRestartsIn(Map<String, dynamic> pod, DateTime now) {
  final status = pod['status'] as Map?;
  final c = (status?['containerStatuses'] as List?)?.firstOrNull as Map?;
  final waiting = ((c?['state'] as Map?)?['waiting'] as Map?)?['reason'];
  final finished =
      ((c?['lastState'] as Map?)?['terminated'] as Map?)?['finishedAt'];
  if (waiting != 'CrashLoopBackOff' || finished is! String) return null;
  // Jeda kubelet: 10 dtk, berlipat dua tiap restart, paling lama 5 menit.
  final n = (c!['restartCount'] as int).clamp(1, 6);
  final backOff = Duration(seconds: n == 6 ? 300 : 10 << (n - 1));
  return DateTime.parse(finished).add(backOff).difference(now);
}

/// Tunggu sampai pod [apps] di `shop` yang sengaja gagal tidak akan dimulai
/// ulang selama [calm]. Sesaat setelah dimulai ulang, pod itu sungguh
/// `Running` dan siap, jadi tidak termasuk "pod bermasalah": tes yang
/// mengharapkannya di satu pembacaan harus dimulai di luar saat itu.
Future<void> awaitCalmLab(
  Set<String> apps, {
  Duration calm = const Duration(seconds: 45),
}) async {
  final sw = Stopwatch()..start();
  while (true) {
    final out = await labKubectl([
      'get', 'pods', '-n', 'shop', '-l', 'app in (${apps.join(',')})', //
      '-o', 'json',
    ]);
    final pods = ((jsonDecode(out) as Map)['items'] as List)
        .cast<Map<String, dynamic>>();
    final now = DateTime.now();
    if (pods.length >= apps.length &&
        pods.every((p) => (labRestartsIn(p, now) ?? Duration.zero) > calm)) {
      return;
    }
    if (sw.elapsed > const Duration(minutes: 3)) {
      fail('Pod ${apps.join(' dan ')} tidak kunjung tenang; periksa lab.');
    }
    await Future<void>.delayed(const Duration(seconds: 1));
  }
}

// ─────────────────────────────── Sesi & kubectl ──────────────────────────────

/// Sesi langsung ke lab; ditutup di akhir tes. Tanpa shell, tanpa proxy.
/// [namespace] mengganti yang dipilih saat tab dibuka; [environment] untuk
/// kubectl yang dijalankan app (HOME-nya wajib folder sementara).
ClusterSession labSession([
  String path = labAdminConfig,
  String? namespace,
  Map<String, String> environment = const {},
]) {
  final lab = labContext(path);
  final ctx = KubeContext(
    sourcePath: lab.sourcePath,
    name: lab.name,
    cluster: lab.cluster,
    user: lab.user,
    namespace: namespace ?? lab.namespace,
  );
  return trackedLabSession(
    ClusterSession(
      ctx,
      ClusterSettings(contextKey: ctx.key),
      openSsh: (_, _) => throw StateError('tes ini tidak memakai SSH'),
      environment: () async => environment,
      dialer: (_, _) => _onlyTo(ctx, directDialer()),
    ),
  );
}

/// Sesi lewat bastion SSH lab. Kegagalan terowongan tidak pernah jatuh ke
/// koneksi langsung: dialer langsungnya melempar. [tlsServerName] mengganti
/// nama yang dicocokkan dengan sertifikat; [environment] untuk kubectl yang
/// dijalankan app (HOME-nya wajib folder sementara).
ClusterSession labBastionSession({
  String? tlsServerName,
  String? namespace,
  Map<String, String> environment = const {},
}) {
  final ctx = labBastionContext();
  final c = ctx.cluster;
  final known = Directory.systemTemp.createTempSync('hegi-lab-known');
  addTearDown(() => known.deleteSync(recursive: true));
  return trackedLabSession(
    ClusterSession(
      KubeContext(
        sourcePath: ctx.sourcePath,
        name: ctx.name,
        user: ctx.user,
        namespace: namespace ?? ctx.namespace,
        cluster: KubeCluster(
          name: c.name,
          server: c.server,
          caData: c.caData,
          caFile: c.caFile,
          tlsServerName: tlsServerName ?? c.tlsServerName,
        ),
      ),
      ClusterSettings(contextKey: ctx.key, sshHostId: 'lab-bastion'),
      environment: () async => environment,
      dialer: (_, _) =>
          (host, port) => throw StateError('harus lewat bastion'),
      openSsh: (_, attempt) => connectSsh(
        SshCredentials(
          host: labSshHost,
          port: labSshPort,
          username: 'hegi',
          privateKey: File(labSshKey).readAsStringSync(),
        ),
        knownHosts: KnownHostsStore(directory: known),
        verifyHostKey: (p) async =>
            p.host == labSshHost && p.port == labSshPort,
        attempt: attempt,
      ),
    ),
  );
}

ClusterSession trackedLabSession(ClusterSession s) {
  addTearDown(() {
    if (!s.disposed) s.dispose();
  });
  return s;
}

/// Jalankan kubectl terhadap lab (admin). kubeconfig selalu eksplisit, dan
/// HOME diarahkan ke folder sementara karena kubectl menulis cache dan
/// membaca `kuberc` di `~/.kube` walau diberi --kubeconfig. Bila [timeout]
/// habis, prosesnya dihentikan dulu (tidak bisa menyusul bekerja nanti).
Future<String> labKubectl(
  List<String> args, {
  Duration timeout = const Duration(seconds: 60),
}) async {
  final config = labContext().sourcePath; // melempar bila bukan lab
  final home = Directory.systemTemp.createTempSync('hegi-lab-home');
  try {
    final r = await runKilling(
      'kubectl',
      ['--kubeconfig', File(config).absolute.path, ...args],
      includeParentEnvironment: false,
      environment: {
        'PATH': Platform.environment['PATH'] ?? '',
        'HOME': home.path,
        // Cache kubectl juga di folder sementara, tidak bergantung pada
        // bawaan di bawah HOME.
        'KUBECACHEDIR': '${home.path}/cache',
      },
      timeout: timeout,
    );
    if (r.exitCode != 0) {
      throw StateError('kubectl ${args.first} gagal: ${r.stderr}');
    }
    return r.stdout as String;
  } finally {
    home.deleteSync(recursive: true);
  }
}

const labProbeNamespace = 'team-a';
const labProbePrefix = 'hegi-probe-';
const labProbeLabel = 'hegiketok-test=probe';

/// Untuk `kubectl run`: pod uji berhenti sendiri bila tesnya dihentikan
/// paksa. Jauh lebih lama daripada batas waktu tes mana pun.
const labProbeDeadline =
    '--overrides={"spec":{"activeDeadlineSeconds":1800}}';

/// Nama pod uji yang unik; memuat waktu pembuatannya (lihat
/// [staleLabProbes]).
String newLabProbeName([DateTime? now]) =>
    '$labProbePrefix$pid-${(now ?? DateTime.now()).millisecondsSinceEpoch}';

/// Dari [names] (pod berlabel [labProbeLabel]), yang boleh dihapus: [own] dan
/// sisa tes lama. Pod tes lain yang mungkin sedang berjalan dibiarkan.
List<String> staleLabProbes(
  Iterable<String> names, {
  required String own,
  DateTime? now,
}) {
  final pattern = RegExp('^$labProbePrefix\\d+-(\\d{13})\$');
  final limit = (now ?? DateTime.now())
      .subtract(const Duration(minutes: 10))
      .millisecondsSinceEpoch;
  return [
    for (final n in names)
      if (pattern.firstMatch(n) case final m?)
        if (n == own || int.parse(m[1]!) < limit) n,
  ];
}

/// Hapus pod uji [own] dan sisa tes lama. Hanya menyentuh pod yang punya
/// label DAN awalan nama milik tes ini.
Future<void> deleteLabProbes(String own) async {
  final out = await labKubectl([
    'get', 'pods', '-n', labProbeNamespace, '-l', labProbeLabel, //
    '-o', 'jsonpath={.items[*].metadata.name}',
  ]);
  final names = staleLabProbes(
    out.split(RegExp(r'\s+')).where((s) => s.isNotEmpty),
    own: own,
  );
  if (names.isEmpty) return;
  await labKubectl([
    'delete', 'pod', ...names, '-n', labProbeNamespace, //
    '--ignore-not-found', '--grace-period=1',
  ]);
}

// ───────────────────────── Tes aksi (tahap 3) ─────────────────────────

/// Satu-satunya namespace yang boleh diubah tes aksi; dibuat dan dihapus
/// oleh tesnya sendiri.
const labActionNamespace = 'hegi-uji-aksi';

/// Satu-satunya node yang boleh di-cordon atau di-drain tes aksi. Selalu
/// di-uncordon lagi di akhir tes, juga bila tesnya gagal.
const labActionNode = 'k3d-hegilab-agent-1';

const _actionLabel = 'hegiketok-test=aksi';

/// Tunggu sampai [labActionNamespace] benar-benar tidak ada (penghapusan
/// namespace menunggu isinya habis).
Future<void> awaitActionNamespaceGone({
  Duration timeout = const Duration(minutes: 3),
}) async {
  final sw = Stopwatch()..start();
  while (true) {
    final out = await labKubectl([
      'get', 'namespace', labActionNamespace, '--ignore-not-found', //
      '-o', 'name',
    ]);
    if (out.trim().isEmpty) return;
    if (sw.elapsed > timeout) {
      fail('Namespace $labActionNamespace tidak kunjung terhapus.');
    }
    await Future<void>.delayed(const Duration(seconds: 1));
  }
}

/// Hapus [labActionNamespace] (sisa tes yang terhenti, atau di akhir tes)
/// dan tunggu sampai tidak ada.
Future<void> deleteActionNamespace() async {
  await labKubectl([
    'delete', 'namespace', labActionNamespace, '--ignore-not-found', //
    '--wait=false',
  ]);
  await awaitActionNamespaceGone();
}

/// Mulai dari namespace kosong: sisa tes lama dihapus dulu, node uji
/// di-uncordon, lalu namespace dibuat dengan label milik tes ini.
Future<void> freshActionNamespace() async {
  await uncordonActionNode();
  // Namespace bernama sama yang bukan buatan tes ini tidak dihapus.
  final label = (await labKubectl([
    'get', 'namespace', labActionNamespace, '--ignore-not-found', //
    '-o', 'jsonpath={.metadata.labels.hegiketok-test}',
  ])).trim();
  final exists = (await labKubectl([
    'get', 'namespace', labActionNamespace, '--ignore-not-found', '-o', 'name',
  ])).trim().isNotEmpty;
  if (exists && label != _actionLabel.split('=').last) {
    fail(
      'Namespace $labActionNamespace sudah ada tanpa label $_actionLabel: '
      'bukan sisa tes ini, jadi tidak dihapus. Periksa lalu hapus sendiri.',
    );
  }
  await deleteActionNamespace();
  await labKubectl(['create', 'namespace', labActionNamespace]);
  await labKubectl([
    'label', 'namespace', labActionNamespace, _actionLabel, '--overwrite',
  ]);
  // Akun default namespace baru dibuat controller sesaat kemudian; pod
  // ditolak sebelum itu.
  final sw = Stopwatch()..start();
  while ((await labKubectl([
    'get', 'serviceaccount', 'default', '-n', labActionNamespace, //
    '--ignore-not-found', '-o', 'name',
  ])).trim().isEmpty) {
    if (sw.elapsed > const Duration(seconds: 30)) {
      fail('Akun default di $labActionNamespace tidak kunjung dibuat.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }
}

/// Node uji sedang di-cordon.
Future<bool> actionNodeCordoned() async =>
    (await labKubectl([
      'get', 'node', labActionNode, //
      '-o', 'jsonpath={.spec.unschedulable}',
    ])).trim() ==
    'true';

/// Uncordon [labActionNode] (lewat kubectl, bukan app): pembersihan.
Future<void> uncordonActionNode() async {
  await labKubectl(['uncordon', labActionNode]);
}

/// Terapkan [yaml] (satu atau beberapa objek) ke [labActionNamespace].
Future<void> labApply(String yaml) async {
  // Hanya objek yang menyebut namespace uji: `-n` tidak menjaga objek
  // cluster-scoped.
  for (final doc in loadYamlStream(yaml)) {
    if (doc == null) continue;
    final ns = doc is YamlMap && doc['metadata'] is YamlMap
        ? (doc['metadata'] as YamlMap)['namespace']
        : null;
    if (ns != labActionNamespace) {
      throw StateError(
        'labApply hanya untuk objek di namespace $labActionNamespace.',
      );
    }
  }
  final dir = Directory.systemTemp.createTempSync('hegi-lab-apply');
  try {
    final f = File('${dir.path}/obj.yaml')..writeAsStringSync(yaml);
    await labKubectl(['apply', '-n', labActionNamespace, '-f', f.path]);
  } finally {
    dir.deleteSync(recursive: true);
  }
}
