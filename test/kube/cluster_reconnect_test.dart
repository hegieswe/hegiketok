// Sambung ulang: terowongan SSH yang mati, jeda antar-percobaan, tindakan
// "Sambungkan ulang" (baca ulang kubeconfig), dan siapa yang boleh memicu
// plugin login. Semua ke FakeKubeApi di 127.0.0.1; SSH palsu tanpa jaringan.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/list_permissions.dart';
import 'package:nexus_term/src/kube/overview.dart';
import 'package:nexus_term/src/session/link_state.dart';
import 'package:nexus_term/src/ssh/ssh_connector.dart';

import '../support/fake_kube_api.dart';

/// [SSHSocket] yang diam; [destroy] = koneksi putus.
class _SilentSocket implements SSHSocket {
  _SilentSocket() {
    _out.stream.listen((_) {});
  }
  final _in = StreamController<Uint8List>();
  final _out = StreamController<List<int>>();
  final _done = Completer<void>();
  bool closed = false;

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
    _done.complete();
  }
}

class _Ssh {
  final opened = <String>[];
  final sockets = <_SilentSocket>[];
  Object? error;
  Completer<void>? gate;

  Future<SshConnection> open(String hostId) async {
    opened.add(hostId);
    await gate?.future;
    final e = error;
    if (e != null) throw e;
    final s = _SilentSocket();
    sockets.add(s);
    final client = SSHClient(s, username: 'tes');
    return SshConnection(client, [client]);
  }

  int get alive => sockets.where((s) => !s.closed).length;
}

class _Plugin {
  int runs = 0;
  bool fail = false;
  Future<ProcessResult> run(
    String exe,
    List<String> args, {
    Map<String, String>? environment,
  }) async {
    runs++;
    if (fail) return ProcessResult(1, 1, '', 'SSO habis');
    return ProcessResult(
      1,
      0,
      jsonEncode({
        'kind': 'ExecCredential',
        'status': {'token': 'tok-$runs'},
      }),
      '',
    );
  }

  KubeCredentialProvider provider(KubeUser u) =>
      KubeCredentialProvider(u, env: () async => const {}, run: run);
}

const _execUser = KubeUser(name: 'u', exec: KubeExecConfig(command: 'login'));

Future<void> until(bool Function() cond, [String reason = '']) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > const Duration(seconds: 10)) fail('Waktu habis: $reason');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  late FakeKubeApi api;
  late _Ssh ssh;
  late _Plugin plugin;
  final sessions = <ClusterSession>[];

  setUp(() async {
    api = await FakeKubeApi.start();
    ssh = _Ssh();
    plugin = _Plugin();
  });
  tearDown(() async {
    for (final s in sessions) {
      s.dispose();
    }
    sessions.clear();
    expect(ssh.alive, 0, reason: 'SSH bocor');
    await api.close();
  });

  KubeContext ctx({KubeUser? user, Uri? server}) => KubeContext(
    sourcePath: '/tes/config',
    name: 'lab',
    namespace: 'default',
    cluster: KubeCluster(name: 'lab', server: server ?? api.url),
    user: user ?? const KubeUser(name: 'u', token: 'tok-1'),
  );

  ClusterSession make({
    KubeContext? context,
    ClusterSettings Function(KubeContext)? settings,
    bool bastion = true,
    Future<KubeContext?> Function(KubeContext old)? refresh,
    List<int> delays = const [20, 40, 80],
    Duration stableAfter = const Duration(minutes: 1),
    Future<void> Function(SshConnection)? ping,
    Duration pingInterval = const Duration(seconds: 30),
  }) {
    final c = context ?? ctx();
    ClusterSettings fixed(KubeContext c) => ClusterSettings(
      contextKey: c.key,
      sshHostId: bastion ? 'h1' : null,
    );
    final s = ClusterSession(
      c,
      (settings ?? fixed)(c),
      currentSettings: settings ?? fixed,
      refreshContext: refresh,
      createCredentials: plugin.provider,
      openSsh: ssh.open,
      hostLabel: (_) => 'bastion-lab',
      environment: () async => const {},
      dialer: (_, _) => directDialer(),
      tunnelDialer: (_) async => directDialer(),
      reconnectDelays: [for (final d in delays) Duration(milliseconds: d)],
      stableAfter: stableAfter,
      pingTunnel: ping ?? (_) async {},
      tunnelPingInterval: pingInterval,
      tunnelPingTimeout: const Duration(milliseconds: 50),
    );
    sessions.add(s);
    return s;
  }

  group('terowongan SSH mati', () {
    test('ditandai putus, sumber daya lama ditutup, lalu tersambung lagi '
        'sendiri', () async {
      final s = make();
      await s.connect();
      expect(s.link, LinkState.connected);
      final oldClient = s.client;
      final store = s.store(FakeKubeApi.pods, {'default'});
      await until(() => api.activeWatches == 1, 'watch');

      final states = <LinkState>[];
      KubeFailure? reason;
      s.addListener(() {
        states.add(s.link);
        reason ??= s.lost;
      });
      ssh.sockets.single.destroy();
      await until(() => !s.connected, 'putus');
      expect(reason?.kind, KubeFailureKind.unreachable);
      expect(reason?.message, contains('bastion-lab'));
      expect(s.link, LinkState.connecting, reason: 'sedang menyambung ulang');
      expect(s.reconnectAt, isNotNull);
      expect(store.disposed, isTrue);
      expect(s.client, isNull);

      await until(() => s.connected, 'tersambung lagi');
      expect(states, isNot(contains(LinkState.failed)));
      expect(s.client, isNot(same(oldClient)));
      expect(s.lost, isNull);
      expect(ssh.opened, ['h1', 'h1']);
      expect(ssh.alive, 1);
      await until(() => api.activeWatches == 0, 'watch lama ditutup');
    });

    test('percobaan berjeda dan terbatas; sesudahnya menunggu pengguna',
        () async {
      final s = make();
      await s.connect();
      ssh.error = const SocketException('tidur');
      final sw = Stopwatch()..start();
      ssh.sockets.single.destroy();
      await until(() => s.link == LinkState.failed, 'berhenti');
      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(20 + 40 + 80));
      expect(ssh.opened, hasLength(4));
      expect(s.reconnectAt, isNull);
      expect(s.lost, isNotNull);
      await wait(200);
      expect(ssh.opened, hasLength(4));

      ssh.error = null;
      await s.reconnect();
      expect(s.connected, isTrue);
      expect(ssh.opened, hasLength(5));
    });

    test('konteks hilang selagi percobaan otomatis berjalan: semua '
        'percobaan berhenti', () async {
      final answer = Completer<KubeContext?>();
      final s = make(refresh: (_) => answer.future);
      await s.connect();
      ssh.error = const SocketException('Connection timed out');
      ssh.sockets.single.destroy();
      await until(() => s.reconnectAt != null, 'menunggu');
      ssh.gate = Completer();
      await until(() => ssh.opened.length == 2, 'percobaan otomatis');
      final pressed = s.reconnect();
      ssh.gate!.complete();
      await until(() => s.reconnectAt != null, 'terjadwal lagi');
      answer.completeError(
        KubeFailure(KubeFailureKind.other, 'Konteks tidak ada lagi.'),
      );
      await pressed;
      expect(s.failure?.message, 'Konteks tidak ada lagi.');
      expect(s.link, LinkState.failed);
      final n = ssh.opened.length;
      await wait(200);
      expect(ssh.opened, hasLength(n));
    });

    test('koneksi yang putus-sambung terus tetap dibatasi', () async {
      final s = make();
      var lost = 0;
      await s.connect();
      for (var i = 0; i < 4; i++) {
        ssh.sockets.last.destroy();
        await until(() => !s.connected, 'putus $i');
        lost++;
        if (s.reconnectAt == null) break;
        await until(() => s.connected, 'sambung $i');
      }
      expect(lost, 4, reason: '3 sambungan otomatis, lalu berhenti');
      expect(s.link, LinkState.failed);
    });

    test('koneksi yang sempat stabil mengembalikan jatah percobaan', () async {
      final s = make(delays: [10], stableAfter: Duration.zero);
      await s.connect();
      for (var i = 0; i < 3; i++) {
        ssh.sockets.last.destroy();
        await until(() => !s.connected, 'putus $i');
        await until(() => s.connected, 'sambung $i');
      }
    });

    test('gagal selain "tak terjangkau" menghentikan percobaan otomatis '
        '(sandi SSH tidak dicoba berulang)', () async {
      final s = make();
      await s.connect();
      ssh.error = SSHAuthFailError('ditolak');
      ssh.sockets.single.destroy();
      await until(() => s.link == LinkState.failed, 'berhenti');
      expect(ssh.opened, hasLength(2));
      await wait(200);
      expect(ssh.opened, hasLength(2));
    });

    test('terowongan yang diam-diam mati terdeteksi lewat ping', () async {
      final s = make(
        ping: (_) => Completer<void>().future,
        pingInterval: const Duration(milliseconds: 30),
        delays: [100000],
      );
      await s.connect();
      await until(() => s.lost != null, 'ping habis waktu');
      expect(ssh.alive, 0);
    });

    test('tab ditutup saat menunggu atau di tengah sambung ulang', () async {
      final s = make();
      await s.connect();
      ssh.sockets.single.destroy();
      await until(() => s.reconnectAt != null, 'menunggu');
      s.dispose();
      await wait(100);
      expect(ssh.opened, hasLength(1));

      final s2 = make();
      await s2.connect();
      ssh.gate = Completer();
      ssh.sockets.last.destroy();
      await until(() => ssh.opened.length == 3, 'membuka SSH');
      s2.dispose();
      ssh.gate!.complete();
      await wait(50);
      expect(ssh.alive, 0);
    });

    test('percobaan otomatis: konteks tidak dibaca ulang, pengaturan terbaru '
        'dipakai, plugin yang gagal tidak diulang', () async {
      var refreshed = 0;
      var host = 'h1';
      final s = make(
        context: ctx(user: _execUser),
        refresh: (c) async {
          refreshed++;
          return c;
        },
        settings: (c) => ClusterSettings(contextKey: c.key, sshHostId: host),
      );
      await s.connect();
      expect(plugin.runs, 1);
      host = 'h2';
      ssh.sockets.single.destroy();
      await until(() => !s.connected, 'putus');
      await until(() => s.connected, 'sambung');
      expect(refreshed, 0);
      expect(ssh.opened, ['h1', 'h2']);
      expect(plugin.runs, 1, reason: 'token masih berlaku');

      // Token ditolak selagi putus dan login ulangnya gagal.
      api.requiredToken = 'lain';
      plugin.fail = true;
      ssh.sockets.last.destroy();
      await until(() => s.link == LinkState.failed, 'berhenti');
      expect(s.failure?.kind, KubeFailureKind.auth);
      expect(plugin.runs, 2);
      await wait(200);
      expect(plugin.runs, 2);
    });
  });

  group('reconnect() oleh pengguna', () {
    test('membaca ulang konteks: token baru dipakai, koneksi lama ditutup',
        () async {
      var token = 'tok-1';
      api.requiredToken = 'tok-1';
      final s = make(
        bastion: false,
        refresh: (_) async => ctx(user: KubeUser(name: 'u', token: token)),
      );
      await s.connect();
      final old = s.client;
      final store = s.store(FakeKubeApi.pods, {'default'});
      await until(() => api.activeWatches == 1, 'watch');
      token = 'tok-2';
      api.requiredToken = 'tok-2';
      api.addObjects(FakeKubeApi.namespaces, [
        {
          'metadata': {'name': 'baru'},
        },
      ]);
      await s.reconnect();
      expect(s.connected, isTrue, reason: '${s.failure}');
      expect(s.client, isNot(same(old)));
      expect(store.disposed, isTrue);
      expect(s.namespaces, contains('baru'));
      expect(s.context.user.token, 'tok-2');
      expect(api.authorizations.last, 'Bearer tok-2');
      await until(() => api.activeWatches == 0, 'watch lama');
    });

    test('ditekan dua kali → satu pembacaan, satu koneksi', () async {
      var refreshed = 0;
      final s = make(
        refresh: (c) async {
          refreshed++;
          await wait(20);
          return c;
        },
      );
      await s.connect();
      await Future.wait([s.reconnect(), s.reconnect()]);
      final during = s.reconnect();
      expect(identical(during, s.reconnect()), isTrue);
      await during;
      expect(refreshed, 2);
      expect(ssh.opened, hasLength(3));
      expect(ssh.alive, 1);
    });

    test('dibatalkan (server berubah, tidak disetujui): koneksi lama tetap, '
        'tidak ada permintaan ke mana pun', () async {
      final s = make(bastion: false, refresh: (_) async => null);
      await s.connect();
      final client = s.client;
      final n = api.requestUris.length;
      await s.reconnect();
      expect(s.client, same(client));
      expect(s.connected, isTrue);
      expect(api.requestUris, hasLength(n));
    });

    test('konteks hilang: dikatakan; koneksi yang hidup tidak diputus, yang '
        'gagal menampilkan alasannya', () async {
      final gone = KubeFailure(KubeFailureKind.other, 'Konteks tidak ada.');
      final s = make(bastion: false, refresh: (_) async => throw gone);
      await s.connect();
      await s.reconnect();
      expect(s.connected, isTrue);
      expect(s.notice, same(gone));

      final s2 = make(refresh: (_) async => throw gone);
      ssh.error = const SocketException('mati');
      await s2.connect();
      await s2.reconnect();
      expect(s2.failure, same(gone));
      expect(s2.link, LinkState.failed);
      expect(ssh.opened, hasLength(1));
    });

    test('menggantikan percobaan otomatis yang sedang berjalan', () async {
      final s = make(refresh: (c) async => c);
      await s.connect();
      final gate = ssh.gate = Completer();
      ssh.sockets.single.destroy();
      await until(() => ssh.opened.length == 2, 'percobaan otomatis');
      ssh.gate = null;
      await s.reconnect();
      expect(s.connected, isTrue);
      final client = s.client;
      gate.complete();
      await wait(30);
      expect(s.client, same(client));
      expect(ssh.alive, 1);
    });

    test('tab ditutup selagi kubeconfig dibaca ulang', () async {
      final gate = Completer<KubeContext?>();
      final s = make(bastion: false, refresh: (_) => gate.future);
      await s.connect();
      final n = api.requestUris.length;
      final f = s.reconnect();
      s.dispose();
      gate.complete(ctx());
      await f;
      expect(api.requestUris, hasLength(n));
    });
  });

  group('plugin login', () {
    test('gagal sekali → watch, ringkasan, izin, dan terowongan tidak '
        'menjalankannya lagi; "coba lagi" menjalankannya sekali', () async {
      final s = make(
        bastion: false,
        context: ctx(user: _execUser),
        refresh: (c) async => c,
      );
      await s.connect();
      final store = s.store(FakeKubeApi.pods, {'default'});
      await until(() => store.live, 'watch');
      final overview = OverviewController(
        s,
        interval: const Duration(milliseconds: 20),
      );
      addTearDown(overview.dispose);
      overview.configure(namespaces: const {}, active: true);
      await until(() => !overview.loading, 'ringkasan');
      expect(plugin.runs, 1);

      plugin.fail = true;
      api.requiredToken = 'lain';
      await api.dropWatches();
      await until(() => s.trouble?.kind == KubeFailureKind.auth, 'ditolak');
      final perm = ListPermissions(
        (t, ns) => s.client!.can('list', t, namespace: ns),
        onChanged: () {},
      );
      addTearDown(perm.dispose);
      perm.request([for (final t in s.discovery!.types) (t, null)]);
      await until(() => store.failure != null, 'store berhenti');
      await wait(300);
      expect(plugin.runs, 2, reason: 'satu login ulang, gagal, selesai');
      expect(s.link, LinkState.failed);
      final n = api.requestUris.length;
      await wait(200);
      expect(api.requestUris, hasLength(n), reason: 'penyegaran berhenti');

      plugin.fail = false;
      api.requiredToken = 'tok-3';
      expect(s.userRetry(), isTrue, reason: 'disambungkan ulang');
      await until(() => s.connected && s.trouble == null, 'pulih');
      expect(plugin.runs, 3);
    });

    test('ringkasan: pembaruan otomatis tidak mengulang permintaan yang '
      'kredensialnya ditolak; "Perbarui" mengulang', () async {
    final s = make(bastion: false);
    await s.connect();
    api.requiredToken = 'lain';
    final o = OverviewController(s, interval: const Duration(milliseconds: 30));
    addTearDown(o.dispose);
    int asked() => api.requestCount('/api/v1/nodes');
    o.configure(namespaces: {'default'}, active: true);
    await until(() => !o.loading && o.nodes.value != null, 'selesai');
    final before = asked();
    await wait(250);
    expect(asked(), before);
    o.refresh();
    await until(() => asked() > before, 'diminta pengguna');
    await until(() => !o.loading, 'selesai lagi');
  });

  test('dimatikan saat sesi dibuang', () async {
      final dir = await Directory.systemTemp.createTemp('kube_kill_');
      addTearDown(() => dir.delete(recursive: true));
      final pidFile = File('${dir.path}/pid');
      final s = ClusterSession(
        ctx(
          user: KubeUser(
            name: 'u',
            exec: KubeExecConfig(
              command: '/bin/sh',
              args: ['-c', 'echo \$\$ > ${pidFile.path}; exec sleep 30'],
            ),
          ),
        ),
        const ClusterSettings(contextKey: 'k'),
        openSsh: ssh.open,
        environment: () async => {'PATH': '/bin:/usr/bin'},
      );
      unawaited(s.connect());
      await until(
        () => pidFile.existsSync() && pidFile.readAsStringSync().isNotEmpty,
        'plugin jalan',
      );
      final pid = int.parse(pidFile.readAsStringSync().trim());
      s.dispose();
      bool alive() => Process.runSync('/bin/kill', ['-0', '$pid']).exitCode == 0;
      final sw = Stopwatch()..start();
      while (alive() && sw.elapsed < const Duration(seconds: 5)) {
        await wait(20);
      }
      expect(alive(), isFalse);
    });
  });

  test('API server tak terjangkau setelah tersambung: titik tab tidak lagi '
      'hijau, dan hijau lagi setelah pulih', () async {
    final s = make(bastion: false);
    await s.connect();
    s.store(FakeKubeApi.pods, {'default'});
    await until(() => api.activeWatches == 1, 'watch');
    final port = api.url.port;
    await api.close();
    await until(() => s.link != LinkState.connected, 'tidak hijau');
    expect(s.link, LinkState.connecting);
    expect(s.trouble?.kind, KubeFailureKind.unreachable);
    api = await FakeKubeApi.start(port: port);
    await until(() => s.link == LinkState.connected, 'hijau');
  });

  test('KubeClient: pembatalan & penutupan bukan gangguan', () async {
    final s = make(bastion: false);
    await s.connect();
    final KubeClient c = s.client!;
    final f = c.getJson('/api/v1/pods');
    unawaited(f.then((_) {}, onError: (_) {}));
    s.dispose();
    await wait(50);
    expect(s.trouble, isNull);
  });
}
