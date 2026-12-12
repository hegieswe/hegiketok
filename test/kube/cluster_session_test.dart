import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/session/link_state.dart';
import 'package:nexus_term/src/ssh/connection_progress.dart';
import 'package:nexus_term/src/ssh/ssh_attempt.dart';
import 'package:nexus_term/src/ssh/ssh_connector.dart';
import 'package:nexus_term/src/ssh/ssh_errors.dart';

import '../support/fake_kube_api.dart';

/// [SSHSocket] yang tidak pernah menjawab: cukup untuk membuat [SSHClient]
/// palsu (tanpa jaringan) di dalam [SshConnection].
class _SilentSocket implements SSHSocket {
  final _in = StreamController<Uint8List>();
  final _out = StreamController<List<int>>();
  final _done = Completer<void>();
  bool closed = false;

  _SilentSocket() {
    _out.stream.listen((_) {});
  }

  @override
  Stream<Uint8List> get stream => _in.stream;
  @override
  StreamSink<List<int>> get sink => _out.sink;
  @override
  Future<void> get done => _done.future;
  @override
  Future<void> close() async => destroy();
  @override
  Future<void> flush() async {}
  @override
  void destroy() {
    if (closed) return;
    closed = true;
    _in.close();
    if (!_done.isCompleted) _done.complete();
  }
}

/// [SSHSocket] palsu untuk kanal "direct-tcpip": socket ke FakeKubeApi.
class _FakeChannel implements SSHSocket {
  _FakeChannel(this._s);

  final Socket _s;

  @override
  Stream<Uint8List> get stream => _s;
  @override
  StreamSink<List<int>> get sink => _s;
  @override
  Future<void> get done => _s.done;
  @override
  Future<void> close() async => _s.destroy();
  @override
  void destroy() => _s.destroy();
  @override
  Future<void> flush() => _s.flush();
}

class _FakeSsh {
  final opened = <String>[];
  final sockets = <_SilentSocket>[];
  Object? error;

  Future<SshConnection> open(String hostId, SshAttempt attempt) async {
    opened.add(hostId);
    final e = error;
    if (e != null) throw e;
    final s = _SilentSocket();
    sockets.add(s);
    final client = SSHClient(s, username: 'tes');
    return SshConnection(client, [client]);
  }
}

bool _opensslAvailable() {
  try {
    return Process.runSync('openssl', ['version']).exitCode == 0;
  } catch (_) {
    return false;
  }
}

/// Sertifikat klien self-signed sekali pakai (PEM sertifikat, PEM kunci).
(String, String) _selfSigned(Directory dir, String cn) {
  final r = Process.runSync('openssl', [
    'req', '-x509', '-newkey', 'ec', '-pkeyopt', //
    'ec_paramgen_curve:prime256v1', '-nodes', '-days', '1',
    '-subj', '/CN=$cn', '-keyout', '$cn.key', '-out', '$cn.crt',
  ], workingDirectory: dir.path);
  if (r.exitCode != 0) throw StateError('openssl gagal: ${r.stderr}');
  return (
    File('${dir.path}/$cn.crt').readAsStringSync(),
    File('${dir.path}/$cn.key').readAsStringSync(),
  );
}

void main() {
  late FakeKubeApi api;
  final sessions = <ClusterSession>[];
  late List<String> dials;
  var refuse = false;

  setUp(() async {
    api = await FakeKubeApi.start();
    dials = [];
    refuse = false;
  });

  tearDown(() async {
    for (final s in sessions) {
      s.dispose();
    }
    sessions.clear();
    await api.close();
  });

  KubeContext ctx({String? namespace, Uri? server, KubeUser? user}) =>
      KubeContext(
        sourcePath: '/tes/config',
        name: 'fake',
        cluster: KubeCluster(name: 'fake', server: server ?? api.url),
        user: user ?? const KubeUser(name: 'u', token: 'tok-1'),
        namespace: namespace,
      );

  /// Dialer langsung yang mencatat tiap dial.
  RawDialer counting(KubeCluster cluster, Map<String, String> env) =>
      (host, port) {
        dials.add('$host:$port');
        if (refuse) {
          throw const SocketException('Connection refused');
        }
        return Socket.connect(host, port);
      };

  ClusterSession make(
    KubeContext c, {
    ClusterSettings? settings,
    _FakeSsh? ssh,
    List<String>? forwarded,
    KubeCredentialProvider? credentials,
  }) {
    final fake = ssh ?? _FakeSsh();
    final s = ClusterSession(
      c,
      settings ?? ClusterSettings(contextKey: c.key),
      openSsh: fake.open,
      hostLabel: (_) => 'bastion-prod',
      environment: () async => const {},
      credentials: credentials,
      dialer: counting,
      tunnelDialer: (conn) async => forwardDialer((host, port) async {
        forwarded?.add('$host:$port');
        return _FakeChannel(
          await Socket.connect(InternetAddress.loopbackIPv4, api.url.port),
        );
      }),
    );
    sessions.add(s);
    return s;
  }

  List<String> labels(ConnectionProgress p) => [
    for (final s in p.steps) s.label,
  ];

  test('parseHostPort', () {
    expect(parseHostPort('10.0.0.5:6443'), ('10.0.0.5', 6443));
    expect(parseHostPort(' api.internal '), ('api.internal', 443));
    expect(parseHostPort('api.internal:6443/'), ('api.internal', 6443));
    expect(parseHostPort('https://h.test:8443/x'), ('h.test', 8443));
    expect(parseHostPort('https://h.test'), ('h.test', 443));
    expect(parseHostPort('[fd00::1]:6443'), ('fd00::1', 6443));
    expect(parseHostPort('[fd00::1]'), ('fd00::1', 443));
    expect(parseHostPort('fd00::1'), ('fd00::1', 443));
    for (final bad in [
      '',
      'h:abc',
      'h:0',
      'h:70000',
      ':6443',
      '[fd00::1',
      'a b:1',
    ]) {
      expect(parseHostPort(bad), isNull, reason: bad);
    }
  });

  test('tidak ada aktivitas jaringan sebelum connect()', () async {
    final ssh = _FakeSsh();
    final s = make(
      ctx(),
      ssh: ssh,
      settings: ClusterSettings(contextKey: 'k', sshHostId: 'h1'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(dials, isEmpty);
    expect(ssh.opened, isEmpty);
    expect(api.requestUris, isEmpty);
    expect(s.client, isNull);
    expect(s.progress.steps, isEmpty);
  });

  test('impersonation dan basic auth: gagal sebelum permintaan apa pun',
      () async {
    for (final user in const [
      KubeUser(name: 'u', token: 't', impersonates: true),
      KubeUser(name: 'u', username: 'a', password: 'b'),
    ]) {
      final s = make(ctx(user: user));
      await s.connect();
      expect(s.connected, isFalse);
      expect(s.failure?.kind, KubeFailureKind.auth);
      expect(dials, isEmpty);
      expect(api.requestUris, isEmpty);
    }
  });

  test('connect sukses: version, discovery, namespaces terurut', () async {
    api.addObjects(FakeKubeApi.namespaces, [
      {
        'metadata': {'name': 'apps'},
      },
    ]);
    final s = make(ctx());
    var notified = 0;
    s.addListener(() => notified++);
    await s.connect();

    expect(s.failure, isNull);
    expect(s.version?.gitVersion, 'v1.31.4');
    expect(s.discovery?.byPlural('', 'pods'), isNotNull);
    expect(s.namespaces, ['apps', 'default', 'kube-system']);
    expect(s.namespacesFromFallback, isFalse);
    expect(s.client, isNotNull);
    expect(labels(s.progress), [
      'Kredensial',
      'Menghubungi API server',
      'Membaca jenis resource',
    ]);
    expect(
      s.progress.steps.every((st) => st.status == StepStatus.done),
      isTrue,
    );
    expect(linkOfProgress(s.progress), LinkState.connected);
    expect(dials, isNotEmpty);
    expect(dials.toSet(), {'127.0.0.1:${api.url.port}'});
    expect(notified, greaterThan(0));
  });

  test('403 namespaces + OpenShift → dari projects', () async {
    await api.close();
    api = await FakeKubeApi.start(openShift: true);
    api.addObjects(FakeKubeApi.projects, [
      {
        'metadata': {'name': 'tim-b'},
      },
      {
        'metadata': {'name': 'tim-a'},
      },
    ]);
    api.forbid('/api/v1/namespaces');
    final s = make(ctx());
    await s.connect();
    expect(s.failure, isNull);
    expect(s.namespaces, ['tim-a', 'tim-b']);
    expect(s.namespacesFromFallback, isFalse);
  });

  test('403 keduanya (OpenShift) → fallback ke namespace konteks', () async {
    await api.close();
    api = await FakeKubeApi.start(openShift: true);
    api.forbid('/api/v1/namespaces');
    api.forbid('/apis/project.openshift.io/v1/projects');
    final s = make(ctx(namespace: 'tim-saya'));
    await s.connect();
    expect(s.failure, isNull);
    expect(s.namespaces, ['tim-saya']);
    expect(s.namespacesFromFallback, isTrue);
    expect(linkOfProgress(s.progress), LinkState.connected);
  });

  test('403 namespaces, bukan OpenShift, tanpa namespace konteks → '
      '"default"', () async {
    api.forbid('/api/v1/namespaces');
    final s = make(ctx());
    await s.connect();
    expect(s.namespaces, ['default']);
    expect(s.namespacesFromFallback, isTrue);
    expect(api.requestUris.where((u) => u.path.contains('projects')), isEmpty);
  });

  test('jalur SSH: openSsh dipanggil dengan host id, dial ke host:port '
      'API server dari sisi bastion', () async {
    final ssh = _FakeSsh();
    final forwarded = <String>[];
    final s = make(
      ctx(server: Uri.parse('http://api.internal.test:6443')),
      ssh: ssh,
      forwarded: forwarded,
      settings: ClusterSettings(contextKey: 'k', sshHostId: 'host-42'),
    );
    await s.connect();
    expect(s.failure, isNull, reason: '${s.failure}');
    expect(ssh.opened, ['host-42']);
    expect(forwarded.toSet(), {'api.internal.test:6443'});
    expect(dials, isEmpty, reason: 'dialer langsung/proxy tidak dipakai');
    expect(labels(s.progress), [
      'Terowongan SSH lewat bastion-prod',
      'Kredensial',
      'Menghubungi API server',
      'Membaca jenis resource',
    ]);
    expect(s.namespaces, ['default', 'kube-system']);

    s.dispose();
    sessions.remove(s);
    expect(ssh.sockets.single.closed, isTrue, reason: 'SSH ditutup');
  });

  test('jalur SSH + apiServerViaBastion menimpa tujuan dial', () async {
    for (final (via, want) in [
      ('10.0.0.5:6443', '10.0.0.5:6443'),
      ('10.0.0.5', '10.0.0.5:443'),
      ('https://10.0.0.6:8443/', '10.0.0.6:8443'),
    ]) {
      final forwarded = <String>[];
      final s = make(
        ctx(server: Uri.parse('http://api.internal.test:6443')),
        forwarded: forwarded,
        settings: ClusterSettings(
          contextKey: 'k',
          sshHostId: 'h',
          apiServerViaBastion: via,
        ),
      );
      await s.connect();
      expect(s.failure, isNull, reason: '$via: ${s.failure}');
      expect(forwarded.toSet(), {want}, reason: via);
    }
  });

  test('alamat API milik server lama diabaikan: bastion men-dial server '
      'konteks', () async {
    final forwarded = <String>[];
    final s = make(
      ctx(server: Uri.parse('http://api.baru.test:6443')),
      forwarded: forwarded,
      settings: ClusterSettings(
        contextKey: 'k',
        sshHostId: 'h',
        apiServerViaBastion: '10.0.0.5:6443',
        server: 'http://api.lama.test:6443',
        serverChanged: true,
      ),
    );
    await s.connect();
    expect(s.failure, isNull, reason: '${s.failure}');
    expect(forwarded.toSet(), {'api.baru.test:6443'});
  });

  test(
    'apiServerViaBastion tidak valid → gagal di langkah terowongan',
    () async {
      final ssh = _FakeSsh();
      final s = make(
        ctx(),
        ssh: ssh,
        settings: ClusterSettings(
          contextKey: 'k',
          sshHostId: 'h',
          apiServerViaBastion: 'host:abc',
        ),
      );
      await s.connect();
      expect(s.failure, isNotNull);
      expect(s.progress.steps.single.status, StepStatus.failed);
      expect(ssh.opened, isEmpty);
    },
  );

  test('openSsh gagal → langkah terowongan gagal, failure terisi', () async {
    final ssh = _FakeSsh()..error = const SocketException('Connection refused');
    final s = make(
      ctx(),
      ssh: ssh,
      settings: ClusterSettings(contextKey: 'k', sshHostId: 'h'),
    );
    await s.connect();
    expect(s.failure, isNotNull);
    expect(s.progress.steps.single.label, 'Terowongan SSH lewat bastion-prod');
    expect(s.progress.steps.single.status, StepStatus.failed);
    expect(s.progress.steps.single.detail, s.failure!.message);
    expect(linkOfProgress(s.progress), LinkState.failed);
    expect(s.client, isNull);
  });

  test('kredensial gagal → langkah Kredensial gagal', () async {
    final s = make(
      ctx(),
      credentials: KubeCredentialProvider(
        const KubeUser(
          name: 'u',
          exec: KubeExecConfig(command: 'x'),
        ),
        env: () async => {},
        run: (exe, args, {environment}) async =>
            ProcessResult(1, 1, '', 'sesi login habis'),
      ),
    );
    await s.connect();
    expect(s.failure?.kind, KubeFailureKind.auth);
    expect(s.progress.steps.last.label, 'Kredensial');
    expect(s.progress.steps.last.status, StepStatus.failed);
    expect(dials, isEmpty);
  });

  test('API server tak terjangkau → langkah "Menghubungi API server" gagal; '
      'connect() lagi mengulang dari awal', () async {
    refuse = true;
    final s = make(ctx());
    await s.connect();
    expect(s.failure?.kind, KubeFailureKind.unreachable);
    expect(labels(s.progress), ['Kredensial', 'Menghubungi API server']);
    expect(s.progress.steps.last.status, StepStatus.failed);
    expect(s.progress.steps.last.detail, s.failure!.message);
    expect(linkOfProgress(s.progress), LinkState.failed);

    refuse = false;
    await s.connect();
    expect(s.failure, isNull);
    expect(labels(s.progress), [
      'Kredensial',
      'Menghubungi API server',
      'Membaca jenis resource',
    ]);
    expect(linkOfProgress(s.progress), LinkState.connected);
    expect(s.namespaces, isNotEmpty);
  });

  test('discovery gagal → langkah "Membaca jenis resource" gagal', () async {
    api.override('/apis', 'rusak', status: 500, contentType: 'text/plain');
    api.override('/api', 'rusak', status: 500, contentType: 'text/plain');
    final s = make(ctx());
    await s.connect();
    expect(s.failure, isNotNull);
    expect(s.progress.steps.last.label, 'Membaca jenis resource');
    expect(s.progress.steps.last.status, StepStatus.failed);
  });

  test('kegagalan proxyAuth mempertahankan pesannya sendiri', () async {
    final s = ClusterSession(
      ctx(),
      ClusterSettings(contextKey: 'k'),
      openSsh: _FakeSsh().open,
      environment: () async => const {},
      dialer: (cluster, env) =>
          (host, port) async => throw KubeTransportException(
            'Proxy p:3128 meminta autentikasi (HTTP 407).',
            hint: 'Tambahkan user:pass ke URL proxy.',
            kind: KubeTransportErrorKind.proxyAuth,
          ),
    );
    sessions.add(s);
    await s.connect();
    expect(s.failure?.kind, KubeFailureKind.auth);
    expect(s.failure?.message, contains('407'));
    expect(s.failure?.hint, 'Tambahkan user:pass ke URL proxy.');
    expect(s.progress.steps.last.detail, contains('407'));
  });

  test('store() di-cache per (tipe, namespaces) dan sudah berjalan', () async {
    final s = make(ctx());
    await s.connect();
    final a = s.store(FakeKubeApi.pods, {'b', 'a'});
    final b = s.store(FakeKubeApi.pods, {'a', 'b'});
    final c = s.store(FakeKubeApi.pods, {'a'});
    expect(identical(a, b), isTrue);
    expect(identical(a, c), isFalse);
    // Tipe cluster-scoped: namespaces diabaikan.
    expect(
      identical(
        s.store(FakeKubeApi.nodes, {'x'}),
        s.store(FakeKubeApi.nodes, const {}),
      ),
      isTrue,
    );
    await a.start();
    expect(a.complete, isTrue);
    s.dispose();
    sessions.remove(s);
    expect(a.disposed, isTrue);
    expect(c.disposed, isTrue);
  });

  test('connect() ulang memakai pengaturan & label bastion terkini', () async {
    final ssh = _FakeSsh()..error = const SocketException('mati');
    final c = ctx();
    var settings = ClusterSettings(contextKey: c.key, sshHostId: 'lama');
    final s = ClusterSession(
      c,
      settings,
      currentSettings: (_) => settings,
      hostLabel: (id) => 'label-$id',
      openSsh: ssh.open,
      environment: () async => const {},
      dialer: counting,
    );
    sessions.add(s);
    await s.connect();
    expect(s.failure, isNotNull);
    expect(s.progress.steps.first.label, stepTunnel('label-lama'));

    settings = settings.copyWith(sshHostId: 'baru');
    await s.connect();
    expect(ssh.opened, ['lama', 'baru']);
    expect(s.progress.steps.first.label, stepTunnel('label-baru'));

    settings = settings.copyWith(sshHostId: null);
    await s.connect();
    expect(s.connected, isTrue);
    expect(s.settings.sshHostId, isNull);
    expect(ssh.opened, hasLength(2));
  });

  test('release() membuang store dan menghentikan watch-nya', () async {
    final s = make(ctx());
    await s.connect();
    final a = s.store(FakeKubeApi.pods, {'default'});
    await a.start();
    for (var i = 0; i < 100 && api.activeWatches < 1; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(api.activeWatches, 1);
    s.release(a);
    expect(a.disposed, isTrue);
    for (var i = 0; i < 100 && api.activeWatches > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(api.activeWatches, 0);
    // Kunci yang sama → instans baru yang berjalan.
    final b = s.store(FakeKubeApi.pods, {'default'});
    expect(identical(a, b), isFalse);
    expect(b.disposed, isFalse);
    // Store asing diabaikan (tidak dibuang).
    final other = make(ctx());
    await other.connect();
    final foreign = other.store(FakeKubeApi.pods, const {});
    s.release(foreign);
    expect(foreign.disposed, isFalse);
  });

  test('store() sebelum tersambung → StateError', () {
    final s = make(ctx());
    expect(() => s.store(FakeKubeApi.pods, const {}), throwsStateError);
  });

  test('dispose saat connect berjalan: tanpa notifikasi, sumber daya '
      'ditutup', () async {
    final ssh = _FakeSsh();
    api.latency = const Duration(milliseconds: 200);
    final s = make(
      ctx(server: Uri.parse('http://api.internal.test:6443')),
      ssh: ssh,
      settings: ClusterSettings(contextKey: 'k', sshHostId: 'h'),
    );
    var notified = 0;
    final f = s.connect();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    s.addListener(() => notified++);
    s.dispose();
    sessions.remove(s);
    await f;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(notified, 0);
    expect(ssh.sockets.single.closed, isTrue);
  });

  test('dispose selagi openSsh masih tertunda → koneksi SSH yang datang '
      'belakangan langsung ditutup', () async {
    final gate = Completer<void>();
    final ssh = _FakeSsh();
    final s = ClusterSession(
      ctx(),
      ClusterSettings(contextKey: 'k', sshHostId: 'h'),
      openSsh: (id, attempt) async {
        await gate.future;
        return ssh.open(id, attempt);
      },
      environment: () async => const {},
      dialer: counting,
    );
    final f = s.connect();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(s.progress.steps.single.label, startsWith('Terowongan SSH'));
    s.dispose();
    await f; // tidak menunggu SSH yang belum datang
    gate.complete();
    await pumpEventQueue();
    expect(ssh.sockets.single.closed, isTrue);
    expect(dials, isEmpty);
  });

  test('connecting sudah true pada notifikasi pertama; connect() re-entran '
      'dari pendengar mendapat future yang sama', () async {
    final s = make(ctx());
    final seen = <bool>[];
    Future<void>? inner;
    s.addListener(() {
      seen.add(s.connecting);
      inner ??= s.connect();
    });
    final outer = s.connect();
    expect(identical(inner, outer), isTrue);
    await outer;
    expect(seen.first, isTrue);
    expect(seen.last, isFalse, reason: 'notifikasi akhir: sudah selesai');
    expect(s.connecting, isFalse);
    expect(api.requestUris.where((u) => u.path == '/version').length, 1);
  });

  test('kegagalan SSH: host key ditolak bukan "tak terjangkau"', () async {
    final ssh = _FakeSsh()
      ..error = const HostKeyRejectedException('bastion:22', changed: true);
    final s = make(
      ctx(),
      ssh: ssh,
      settings: ClusterSettings(contextKey: 'k', sshHostId: 'h'),
    );
    await s.connect();
    expect(s.failure?.kind, KubeFailureKind.tls);
    expect(s.failure?.message, contains('BERUBAH'));
  });

  test('connect() saat sedang berjalan → future yang sama; '
      'sesudah sukses → tanpa koneksi ulang', () async {
    final s = make(ctx());
    final f1 = s.connect();
    final f2 = s.connect();
    await Future.wait([f1, f2]);
    final versions = api.requestUris.where((u) => u.path == '/version').length;
    expect(versions, 1);
    final client = s.client;
    await s.connect();
    expect(identical(s.client, client), isTrue);
  });

  final haveOpenssl = _opensslAvailable();
  test(
    'sertifikat klien dirotasi plugin exec (401 → kredensial baru) → '
    'transport dibangun ulang dengan sertifikat baru',
    skip: haveOpenssl ? false : 'butuh openssl',
    () async {
      final dir = await Directory.systemTemp.createTemp('kube_rot_');
      addTearDown(() => dir.delete(recursive: true));
      final certs = [_selfSigned(dir, 'lama'), _selfSigned(dir, 'baru')];
      var runs = 0;
      final provider = KubeCredentialProvider(
        const KubeUser(
          name: 'u',
          exec: KubeExecConfig(command: 'login'),
        ),
        env: () async => {},
        run: (exe, args, {environment}) async {
          final (cert, key) = certs[runs.clamp(0, 1)];
          runs++;
          return ProcessResult(
            1,
            0,
            jsonEncode({
              'kind': 'ExecCredential',
              'status': {
                'token': 'tok-$runs',
                'clientCertificateData': cert,
                'clientKeyData': key,
              },
            }),
            '',
          );
        },
      );
      // Token pertama ditolak → klien invalidate → plugin jalan lagi.
      api.requiredToken = 'tok-2';
      final s = make(ctx(), credentials: provider);
      await s.connect();
      expect(s.failure, isNull, reason: '${s.failure}');
      expect(runs, 2);
      expect(s.client!.transport.credential?.clientCertPem, certs[1].$1);
    },
  );
}
