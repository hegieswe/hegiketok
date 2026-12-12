// Sambung ulang otomatis lewat `connectSsh` yang sebenarnya: bastion yang
// menerima TCP lalu diam, pembatalan, dan host key yang belum disetujui.
// Bastion diam = soket loopback; yang butuh jabat tangan SSH sungguhan memakai
// bastion lab di loopback lewat perantara yang bisa dibekukan.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/models/ssh_credentials.dart';
import 'package:nexus_term/src/session/link_state.dart';
import 'package:nexus_term/src/ssh/connection_progress.dart';
import 'package:nexus_term/src/ssh/known_hosts.dart';
import 'package:nexus_term/src/ssh/ssh_attempt.dart';
import 'package:nexus_term/src/ssh/ssh_connector.dart';
import 'package:dartssh2/dartssh2.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_lab.dart';
import '../support/silent_ssh.dart';

Future<void> until(bool Function() cond, String reason) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > const Duration(seconds: 10)) fail('Waktu habis: $reason');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Server TCP loopback: diam, atau meneruskan ke [upstream] sampai [frozen].
class _Bastion {
  _Bastion._(this._server, this.upstream);
  final ServerSocket _server;
  final int? upstream;
  bool frozen = false;

  /// Koneksi yang pernah diterima dan yang masih dibuka klien.
  int accepted = 0;
  int open = 0;
  final _sockets = <Socket>[];

  int get port => _server.port;

  static Future<_Bastion> start({int? upstream}) async {
    final b = _Bastion._(await ServerSocket.bind('127.0.0.1', 0), upstream);
    b._server.listen(b._accept);
    return b;
  }

  Future<void> _accept(Socket s) async {
    accepted++;
    open++;
    _sockets.add(s);
    s.done.ignore();
    Socket? up;
    final early = <List<int>>[];
    s.listen(
      (d) {
        if (frozen) return;
        up == null ? early.add(d) : up.add(d);
      },
      onError: (_) {},
      onDone: () {
        open--;
        up?.destroy();
      },
    );
    if (upstream == null) return;
    final u = up = await Socket.connect('127.0.0.1', upstream!);
    _sockets.add(u);
    u.done.ignore();
    early.forEach(u.add);
    u.listen((d) {
      if (!frozen) s.add(d);
    }, onError: (_) {}, onDone: s.destroy);
  }

  Future<void> close() async {
    for (final s in _sockets) {
      s.destroy();
    }
    await _server.close();
  }
}

void main() {
  late FakeKubeApi api;
  late Directory dir;
  late KnownHostsStore known;
  final closers = <FutureOr<void> Function()>[];

  setUp(() async {
    api = await FakeKubeApi.start();
    dir = Directory.systemTemp.createTempSync('unattended_');
    known = KnownHostsStore(directory: dir);
  });
  tearDown(() async {
    for (final c in closers.reversed) {
      await c();
    }
    closers.clear();
    await api.close();
    dir.deleteSync(recursive: true);
  });

  Future<_Bastion> bastion({int? upstream}) async {
    final b = await _Bastion.start(upstream: upstream);
    closers.add(b.close);
    return b;
  }

  /// Sesi yang koneksi pertamanya palsu (langsung jadi); sesudahnya [open].
  ({ClusterSession session, SilentSocket first}) make(
    OpenSsh open, {
    int limitMs = 150,
    List<int> delays = const [10, 10],
  }) {
    final first = SilentSocket();
    var opened = 0;
    final c = KubeContext(
      sourcePath: '/tes/config',
      name: 'lab',
      namespace: 'default',
      cluster: KubeCluster(name: 'lab', server: api.url),
      user: const KubeUser(name: 'u', token: 'tok-1'),
    );
    final s = ClusterSession(
      c,
      ClusterSettings(contextKey: c.key, sshHostId: 'h'),
      environment: () async => const {},
      tunnelDialer: (_) async => directDialer(),
      pingTunnel: (_) async {},
      reconnectDelays: [for (final d in delays) Duration(milliseconds: d)],
      unattendedSshLimit: Duration(milliseconds: limitMs),
      openSsh: (id, attempt) async {
        if (opened++ > 0) return open(id, attempt);
        final client = SSHClient(first, username: 'tes');
        return SshConnection(client, [client]);
      },
    );
    closers.add(s.dispose);
    return (session: s, first: first);
  }

  OpenSsh silent(_Bastion b) =>
      (_, attempt) => connectSsh(
        SshCredentials(
          host: '127.0.0.1',
          port: b.port,
          username: 'x',
          password: 'y',
        ),
        knownHosts: known,
        attempt: attempt,
      );

  group('bastion menerima TCP lalu diam', () {
    test('percobaan otomatis dibatasi, jeda berlanjut, soket ditutup',
        () async {
      final b = await bastion();
      final (session: s, :first) = make(silent(b));
      await s.connect();
      first.destroy();
      await until(() => b.accepted == 1, 'percobaan 1');
      expect(s.autoConnecting, isTrue);
      await until(() => b.accepted == 2, 'percobaan 2');
      await until(() => s.link == LinkState.failed, 'jatah habis');
      expect(s.failure?.kind, KubeFailureKind.unreachable);
      expect(s.reconnectAttempt, 2);
      expect(s.connecting, isFalse);
      await until(() => b.open == 0, 'soket ditutup');
    });

    test('tab ditutup di tengah percobaan → soket ditutup saat itu juga',
        () async {
      final b = await bastion();
      final (session: s, :first) = make(silent(b), limitMs: 60000);
      await s.connect();
      first.destroy();
      await until(() => b.accepted == 1, 'percobaan');
      s.dispose();
      await until(() => b.open == 0, 'soket ditutup');
    });

    test('"Sambungkan ulang" menggantikan percobaan otomatis', () async {
      final b = await bastion();
      final fresh = SilentSocket();
      var manual = false;
      final (session: s, :first) = make((id, attempt) async {
        if (!manual) return silent(b)(id, attempt);
        expect(attempt.unattended, isFalse);
        final client = SSHClient(fresh, username: 'tes');
        return SshConnection(client, [client]);
      }, limitMs: 60000);
      await s.connect();
      first.destroy();
      await until(() => b.accepted == 1, 'percobaan');
      manual = true;
      await s.reconnect();
      expect(s.connected, isTrue);
      await until(() => b.open == 0, 'soket percobaan lama ditutup');
      expect(fresh.closed, isFalse);
    });

    test('percobaan pengguna: tahap jaringan juga dibatasi', () async {
      final b = await bastion();
      final attempt = SshAttempt.interactive(
        phase: const Duration(milliseconds: 100),
      );
      await expectLater(
        silent(b)('h', attempt),
        throwsA(isA<TimeoutException>()),
      );
      await until(() => b.open == 0, 'soket ditutup');
    });

    test('membaca kredensial yang macet pun dibatasi; hasil yang datang '
        'belakangan ditutup', () async {
      final gate = Completer<void>();
      final late = SilentSocket();
      final (session: s, :first) = make((_, _) async {
        await gate.future;
        final client = SSHClient(late, username: 'tes');
        return SshConnection(client, [client]);
      }, delays: [10]);
      await s.connect();
      first.destroy();
      await until(() => s.link == LinkState.failed, 'dibatasi');
      gate.complete();
      await until(() => late.closed, 'ditutup');
    });
  });

  group('lewat bastion lab', () {
    String? skip;
    setUpAll(() async => skip = await kubeLabBastionSkipReason());

    SshCredentials creds(int port, {List<SshCredentials> jumps = const []}) =>
        SshCredentials(
          host: '127.0.0.1',
          port: port,
          username: 'hegi',
          privateKey: File(labSshKey).readAsStringSync(),
          jumpHosts: jumps,
        );

    for (final stage in ['Tunnel bastion', 'Autentikasi']) {
      test('hop kedua diam pada tahap "$stage" → habis waktu, semua hop '
          'ditutup', () async {
        if (skip != null) return markTestSkipped(skip!);
        final b = await bastion(upstream: labSshPort);
        final progress = ConnectionProgress();
        closers.add(progress.dispose);
        progress.addListener(() {
          if (progress.steps.length > 2 &&
              progress.steps.last.label.startsWith(stage)) {
            b.frozen = true;
          }
        });
        final attempt = SshAttempt.interactive(
          phase: const Duration(seconds: 2),
        );
        await expectLater(
          connectSsh(
            // Dari sisi bastion, port 22 = bastion itu sendiri.
            creds(22, jumps: [creds(b.port)]),
            progress: progress,
            knownHosts: known,
            verifyHostKey: (_) async => true,
            attempt: attempt,
          ),
          throwsA(isA<TimeoutException>()),
        );
        expect(b.frozen, isTrue);
        await until(() => b.open == 0, 'bastion ditutup');
      });
    }

    test('dialog host key yang lama dijawab tidak dihitung', () async {
      if (skip != null) return markTestSkipped(skip!);
      final attempt = SshAttempt.interactive(
        phase: const Duration(seconds: 2),
      );
      final conn = await connectSsh(
        creds(labSshPort),
        knownHosts: known,
        verifyHostKey: (_) async {
          await Future<void>.delayed(const Duration(milliseconds: 2500));
          return true;
        },
        attempt: attempt,
      );
      expect(conn.client.isClosed, isFalse);
      conn.close();
    });

    for (final changed in [false, true]) {
      test('host key ${changed ? 'berubah' : 'belum dikenal'}: percobaan '
          'otomatis berhenti tanpa dialog; dialog baru muncul setelah '
          '"Sambungkan ulang"', () async {
        if (skip != null) return markTestSkipped(skip!);
        if (changed) {
          await known.trust(
            KnownHost(
              hostPort: '127.0.0.1:$labSshPort',
              type: 'ssh-ed25519',
              fingerprint: 'SHA256:lama',
              firstSeen: DateTime(2026),
            ),
          );
        }
        final asked = <HostKeyPrompt>[];
        final (session: s, :first) = make(
          (_, attempt) => connectSsh(
            creds(labSshPort),
            knownHosts: known,
            verifyHostKey: (p) async {
              asked.add(p);
              return true;
            },
            attempt: attempt,
          ),
          limitMs: 10000,
        );
        await s.connect();
        first.destroy();
        await until(() => s.link == LinkState.failed, 'berhenti');
        expect(asked, isEmpty);
        expect(s.reconnectAt, isNull);
        expect(s.reconnectAttempt, 1);
        expect(s.failure?.kind, KubeFailureKind.tls);
        expect(
          s.failure?.message,
          contains(changed ? 'BERUBAH' : 'belum pernah disetujui'),
        );
        expect(s.failure?.hint, contains('"Sambungkan ulang"'));

        await s.reconnect();
        expect(s.connected, isTrue, reason: '${s.failure?.full}');
        expect(
          asked.single.status,
          changed ? HostKeyStatus.changed : HostKeyStatus.fresh,
        );
      });
    }
  });
}
