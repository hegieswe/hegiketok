// Pengaman tes integrasi: hanya lab lokal yang boleh dihubungi, dan lab yang
// mati menjadi alasan "dilewati". Tidak membutuhkan lab menyala.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../support/kube_lab.dart';

void main() {
  late Directory dir;
  var dials = <String>[];

  setUp(() {
    dir = Directory.systemTemp.createTempSync('hegi-lab-guard');
    dials = [];
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<Socket> recording(String host, int port) {
    dials.add('$host:$port');
    throw const SocketException('tes: tidak boleh tersambung');
  }

  String config(
    String server, {
    String cluster = 'k3d-hegilab',
    String extra = '',
    String user = 'token: palsu',
    String more = '',
  }) =>
      (File('${dir.path}/config')..writeAsStringSync('''
apiVersion: v1
kind: Config
clusters:
- name: $cluster
  cluster:
    server: $server
$extra
users:
- name: u
  user:
    $user
contexts:
- name: c
  context: {cluster: $cluster, user: u}
$more
'''))
          .path;

  test('hanya localhost persis atau IP loopback yang dianggap loopback', () {
    for (final ok in [
      'https://127.0.0.1:6550',
      'https://127.0.0.2:6550',
      'https://localhost:6550',
      'https://LOCALHOST:6550',
      'https://[::1]:6550',
    ]) {
      expect(nonLoopbackReason(Uri.parse(ok)), isNull, reason: ok);
    }
    for (final bad in [
      'https://127.0.0.1.example.com:6550',
      'https://127.example.com',
      'https://127.0.0.1x:6550',
      'https://localhost.example.com:6550',
      'https://localhost-prod:6550',
      'https://localhost@api.example.com',
      'https://127.0.0.1:6550@api.example.com',
      'https://x@127.0.0.1:6550',
      'https://0.0.0.0:6550',
      'https://10.0.0.1:6443',
      'https://[2001:db8::1]:6443',
      'https://[::ffff:10.0.0.1]:6443',
      'https://k3d-hegilab-server-0:6443',
      'http://127.0.0.1:6550',
      '127.0.0.1:6550',
      '',
    ]) {
      final uri = Uri.tryParse(bad);
      if (uri == null) continue;
      expect(nonLoopbackReason(uri), isNotNull, reason: bad);
    }
  });

  test('server bukan loopback ditolak sebelum ada koneksi', () async {
    for (final server in [
      'https://api.example.com:6443',
      'https://127.0.0.1.example.com:6550',
      'https://localhost.example.com:6550',
      labBastionServer,
    ]) {
      final why = await kubeLabSkipReason(
        path: config(server),
        dial: recording,
      );
      expect(why, contains('bukan loopback'), reason: server);
      expect(() => labSession(config(server)), throwsStateError);
    }
    expect(dials, isEmpty);
  });

  test('cluster lain, proxy, plugin login, TLS mati, atau banyak konteks '
      'ditolak sebelum ada koneksi', () async {
    const lab = 'https://127.0.0.1:6550';
    for (final (name, path) in [
      ('cluster lain', () => config(lab, cluster: 'produksi')),
      (
        'proxy',
        () => config(lab, extra: '    proxy-url: http://proxy.example.com:3128'),
      ),
      (
        'insecure',
        () => config(lab, extra: '    insecure-skip-tls-verify: true'),
      ),
      ('exec', () => config(lab, user: 'exec: {command: login}')),
      ('auth-provider', () => config(lab, user: 'auth-provider: {name: gcp}')),
      (
        'dua konteks',
        () => config(
          lab,
          more: '- name: lain\n  context: {cluster: k3d-hegilab, user: u}',
        ),
      ),
    ]) {
      final p = path();
      expect(
        await kubeLabSkipReason(path: p, dial: recording),
        isNotNull,
        reason: name,
      );
      expect(() => labSession(p), throwsStateError, reason: name);
    }
    expect(dials, isEmpty);
  });

  test('lab mati atau belum dibuat → alasan, hanya loopback yang di-dial',
      () async {
    expect(
      await kubeLabSkipReason(path: '${dir.path}/hilang', dial: recording),
      contains('k8s-up'),
    );
    expect(dials, isEmpty);
    expect(
      await kubeLabSkipReason(
        path: config('https://127.0.0.1:6550'),
        dial: recording,
      ),
      contains('tidak menjawab'),
    );
    expect(dials, isNotEmpty);
    expect(dials.toSet(), {'127.0.0.1:6550'});

    // Port yang sungguh tertutup, dengan dialer asli.
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = s.port;
    await s.close();
    expect(
      await kubeLabSkipReason(path: config('https://127.0.0.1:$port')),
      contains('tidak menjawab'),
    );
  });

  test('server yang diam dilewati setelah batas waktu', () async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(s.close);
    final held = <Socket>[];
    s.listen(held.add);
    final sw = Stopwatch()..start();
    final why = await kubeLabSkipReason(
      path: config('https://127.0.0.1:${s.port}'),
      timeout: const Duration(milliseconds: 300),
    );
    expect(why, contains('tidak menjawab'));
    expect(held, isNotEmpty);
    expect(sw.elapsed, lessThan(const Duration(seconds: 3)));
    for (final h in held) {
      h.destroy();
    }
  });

  test('alasan tidak memuat isi kubeconfig', () async {
    for (final path in [
      config('https://api.example.com', user: 'token: RAHASIA-PALSU'),
      config('https://127.0.0.1:6550', user: 'token: RAHASIA-PALSU: x'),
    ]) {
      final why = await kubeLabSkipReason(path: path, dial: recording);
      expect(why, isNot(contains('RAHASIA')));
    }
  });

  group('via bastion', () {
    late String key;
    setUp(() {
      key = (File('${dir.path}/key')..writeAsStringSync('palsu')).path;
    });

    test('hanya nama server lab persis, dan hanya bastion loopback yang '
        'di-dial', () async {
      for (final server in [
        'https://127.0.0.1:6550',
        'https://api.example.com:6443',
        'https://k3d-hegilab-server-0.example.com:6443',
        'https://k3d-hegilab-server-0:443',
        'https://k3d-hegilab-server-01:6443',
        'https://x@k3d-hegilab-server-0:6443',
        'https://k3d-hegilab-server-0:6443/lain',
        'http://k3d-hegilab-server-0:6443',
      ]) {
        expect(
          await kubeLabBastionSkipReason(
            path: config(server),
            keyPath: key,
            dial: recording,
          ),
          contains('bukan $labBastionServer'),
          reason: server,
        );
        expect(
          () => labBastionContext(config(server)),
          throwsStateError,
          reason: server,
        );
      }
      expect(dials, isEmpty);

      expect(
        await kubeLabBastionSkipReason(
          path: config(labBastionServer),
          keyPath: key,
          dial: recording,
        ),
        contains('tidak menjawab'),
      );
      expect(dials, ['127.0.0.1:2201']);
    });

    test('proxy ditolak dan key yang hilang menjadi alasan', () async {
      expect(
        await kubeLabBastionSkipReason(
          path: config(
            labBastionServer,
            extra: '    proxy-url: socks5://proxy.example.com:1080',
          ),
          keyPath: key,
          dial: recording,
        ),
        contains('proxy-url'),
      );
      expect(
        await kubeLabBastionSkipReason(
          path: config(labBastionServer),
          keyPath: '${dir.path}/tanpa-key',
          dial: recording,
        ),
        contains('Key SSH'),
      );
      expect(dials, isEmpty);
    });
  });
}
