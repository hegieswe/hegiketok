// Cadangan lewat kubectl untuk exec dan port-forward: hanya bila WebSocket
// tidak dilayani, dengan izin, pengenal pod, dan pembersihan yang sama kuat.
// kubectl-nya palsu tetapi sungguh dijalankan; lihat support/fake_kubectl.dart.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/exec_session.dart';
import 'package:nexus_term/src/kube/exit_gate.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubectl_fallback.dart';
import 'package:nexus_term/src/kube/port_forwarder.dart';
import 'package:nexus_term/src/kube/protection.dart';

import '../support/fake_kube_api.dart';
import '../support/fake_kubectl.dart';
import '../support/fake_kubectl_terminal.dart';

const _pods = FakeKubeApi.pods;
const _podPath = '/api/v1/namespaces/shop/pods/api-0';
const _execPath = '$_podPath/exec';
const _forwardPath = '$_podPath/portforward';

Map<String, dynamic> _pod([String uid = 'uid-1', String name = 'api-0']) => {
  'metadata': {
    'name': name,
    'namespace': 'shop',
    'uid': uid,
    'labels': {'app': 'api'},
  },
  'spec': {
    'containers': [
      {
        'name': 'app',
        'ports': [
          {'name': 'http', 'containerPort': 8080},
        ],
      },
    ],
  },
  'status': {
    'phase': 'Running',
    'conditions': [
      {'type': 'Ready', 'status': 'True'},
    ],
  },
};

const _service = {
  'metadata': {'name': 'api', 'namespace': 'shop', 'uid': 'svc-1'},
  'spec': {
    'selector': {'app': 'api'},
    'ports': [
      {'name': 'web', 'port': 80, 'targetPort': 'http'},
    ],
  },
};

Future<void> _until(
  FutureOr<bool> Function() cond,
  String what, [
  int seconds = 10,
]) async {
  final sw = Stopwatch()..start();
  while (!await cond()) {
    if (sw.elapsed > Duration(seconds: seconds)) fail('Menunggu $what');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _settle([int ms = 200]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

/// Penolakan yang BUKAN "WebSocket tidak dilayani".
const _otherFailures = <String, (int, String)>{
  '401': (401, '{"kind":"Status","reason":"Unauthorized"}'),
  '403': (403, '{"kind":"Status","reason":"Forbidden","message":"tidak"}'),
  '404': (404, '{"kind":"Status","reason":"NotFound","message":"pods"}'),
  '400 yang lain': (400, '{"kind":"Status","message":"container salah"}'),
  '500': (500, '{"kind":"Status","message":"rusak"}'),
  '503': (503, 'sibuk'),
};

void main() {
  late KubectlLab lab;
  late FakeKubeApi api;
  late ClusterSession cluster;
  late KubeAccess access;
  late KubectlFallback fallback;
  late KubeForwardManager manager;
  final ptys = <PipePty>[];
  final shells = <ExecSession>[];
  final sockets = <Socket>[];
  ProtectionLevel? level;
  var readOnly = false;
  var confirms = 0;
  void Function()? beforeStart;

  KubectlFallback use(KubectlFallback f) {
    manager.dispose();
    fallback = f;
    manager = KubeForwardManager(session: cluster, access: access, kubectl: f);
    return f;
  }

  setUp(() async {
    lab = KubectlLab()..installFake();
    api = await FakeKubeApi.start();
    level = ProtectionLevel.careful;
    readOnly = false;
    confirms = 0;
    beforeStart = null;
    api
      ..emit(_pods, _pod())
      ..emit(FakeKubeApi.services, _service)
      ..override(_execPath, '', status: 426)
      ..override(_forwardPath, '', status: 426);
    cluster = await lab.sessionFor(api, namespace: 'shop');
    access = KubeAccess(
      level: () => level,
      globalReadOnly: () => readOnly,
      routeIdentity: () => cluster.routeIdentity,
    );
    cluster.addListener(access.refresh);
    await cluster.connect();
    expect(cluster.connected, isTrue);
    manager = KubeForwardManager(session: cluster, access: access);
    use(
      lab.fallback(cluster, ptys: ptys, beforeStart: () => beforeStart?.call()),
    );
  });

  // Terakhir, juga bila yang di bawah ini gagal lebih dulu.
  tearDown(() {
    if (!lab.root.existsSync()) return;
    lab.killFakes();
    lab.delete();
  });
  tearDown(() async {
    for (final s in shells) {
      s.dispose();
    }
    for (final s in sockets) {
      s.destroy();
    }
    manager.dispose();
    shells.clear();
    sockets.clear();
    ptys.clear();
    await KubectlFallback.closeAll();
    expect(KubectlFallback.anyLive(cluster), isFalse);
    await lab.expectClean();
    cluster.removeListener(access.refresh);
    access.dispose();
    cluster.dispose();
    await api.close();
    lab.dispose();
  });

  Future<AccessGrant> grantFor(KubeAction a, String target) async =>
      (await access.request(
        a,
        target: target,
        confirm: (_) async {
          confirms++;
          return const Clicked();
        },
      ))!;

  Future<ExecSession> shell({bool kubectl = true, bool start = true}) async {
    final s = ExecSession(
      client: cluster.client!,
      access: access,
      grant: await grantFor(KubeAction.shell, 'shop/api-0/app'),
      namespace: 'shop',
      pod: 'api-0',
      container: 'app',
      uid: 'uid-1',
      kubectl: kubectl ? fallback : null,
    );
    shells.add(s);
    if (start) {
      s
        ..start()
        ..terminal.resize(101, 31);
    }
    return s;
  }

  String screen(ExecSession s) => s.terminal.buffer.getText();
  Future<ExecEnd> end(ExecSession s) async {
    await _until(() => s.ended.value != null, 'shell berakhir');
    expect(s.connected.value, isFalse);
    return s.ended.value!;
  }

  Future<ExecSession> opened() async {
    final s = await shell();
    await _until(
      () => s.connected.value && screen(s).contains(r'siap$'),
      'shell terbuka (${s.ended.value?.reason})',
    );
    return s;
  }

  Future<KubeForward> forward({bool service = false}) async {
    final t = await manager.resolve(
      service ? FakeKubeApi.services : _pods,
      service ? _service : _pod(),
      ForwardPort(service ? 80 : 8080),
    );
    return manager.open(
      t,
      grant: await grantFor(KubeAction.portForward, t.grantTarget),
    );
  }

  /// Sambungkan klien dan catat yang diterimanya.
  Future<(Socket, BytesBuilder, Future<void>)> dial(KubeForward f) async {
    final s = await Socket.connect('127.0.0.1', f.localPort);
    sockets.add(s);
    s.done.ignore();
    final got = BytesBuilder();
    final ended = Completer<void>();
    s.listen(
      got.add,
      onDone: ended.complete,
      onError: (_) {},
      cancelOnError: false,
    );
    return (s, got, ended.future);
  }

  Future<(Socket, BytesBuilder, Future<void>)> flowing(
    KubeForward f, [
    String uid = 'uid-1',
  ]) async {
    final c = await dial(f);
    c.$1.write('halo');
    await _until(
      () => utf8.decode(c.$2.toBytes()) == '$uid|halo',
      'balasan (${f.lastError})',
    );
    return c;
  }

  Future<String> refusedWith(KubeForward f) async {
    final (s, got, ended) = await dial(f);
    s.write('RAHASIA');
    await ended.timeout(const Duration(seconds: 10));
    expect(got.length, 0, reason: 'tidak ada data dari pod');
    return f.lastError ?? f.stopReason ?? '';
  }

  group('findKubectl', () {
    test('urutan PATH, hanya berkas yang bisa dijalankan', () async {
      final root = lab.root.path;
      Directory('$root/a/kubectl').createSync(recursive: true);
      Directory('$root/b').createSync();
      File('$root/b/kubectl').writeAsStringSync('bukan program');
      expect(
        await findKubectl({'PATH': '::relatif:$root/a:$root/b:$root/bin:/x'}),
        '$root/bin/kubectl',
      );
      expect(await findKubectl({'PATH': '$root/a:$root/b'}), isNull);
      expect(await findKubectl(const {}), isNull);
      expect(lab.calls, isEmpty, reason: 'tidak dijalankan');
    });
  });

  group('exec', () {
    test(
      'berbagai balasan: kubectl hanya bila WebSocket tidak dilayani',
      () async {
        for (final MapEntry(:key, :value) in _otherFailures.entries) {
          api.override(_execPath, value.$2, status: value.$1);
          final s = await shell();
          expect((await end(s)).websocketUnsupported, isFalse, reason: key);
          expect(s.viaKubectl.value, isFalse, reason: key);
          expect(lab.calls, isEmpty, reason: key);
        }
        // Balasan 101 yang cacat, dan koneksi yang putus.
        api.restore(_execPath);
        api.wrongAccept = true;
        await end(await shell());
        api.wrongAccept = false;
        api.onChannel = (c) => c.destroy();
        await end(await shell());
        expect(lab.calls, isEmpty);
      },
    );

    test('jaringan putus: kubectl tidak dipakai', () async {
      final s = await shell(start: false);
      await api.close();
      s
        ..start()
        ..terminal.resize(80, 24);
      await end(s);
      expect(lab.calls, isEmpty);
      api = await FakeKubeApi.start(); // untuk tearDown
    });

    test('WebSocket yang dilayani tidak menyentuh kubectl', () async {
      api.restore(_execPath);
      final s = await shell();
      await _until(() => s.connected.value, 'terbuka');
      expect(s.viaKubectl.value, isFalse);
      expect(lab.calls, isEmpty);
    });

    test(
      'terbuka: argumen, environment, ukuran, masukan, kode keluar',
      () async {
        final s = await opened();
        expect(s.viaKubectl.value, isTrue);
        expect(confirms, 0);
        final call = lab.calls.single;
        final args = [...call.args];
        final script = args.removeLast();
        expect(args, [
          'exec',
          '--context=lab',
          '--namespace=shop',
          '--container=app',
          '--stdin',
          '--tty',
          'pod/api-0',
          '--',
          '/bin/sh',
          '-c',
        ]);
        expect(script, contains('exec bash; else exec sh'));
        // Tanpa shell lokal: env(1) menjadi kubectl, dan tidak ada nilai
        // environment di argumennya.
        final pty = ptys.single;
        expect(pty.executable, '/usr/bin/env');
        expect(pty.arguments, contains(lab.kubectl.path));
        expect('${pty.arguments}', isNot(contains('RAHASIA')));
        expect('${pty.arguments}', isNot(contains(lab.work.path)));
        expect(call.env['KUBECONFIG'], startsWith(lab.work.path));
        expect(call.env['KUBECONFIG'], endsWith('${lab.root.path}/config'));
        expect(call.env['KUBERC'], 'off');
        expect(call.env['HOME'], lab.home);
        expect(
          call.env.keys.toSet().difference({
            ...lab.env.keys, 'KUBERC', 'TERM', //
            '__CF_USER_TEXT_ENCODING', 'VERSIONER_PERL_VERSION',
          }),
          isEmpty,
          reason: 'environment app ikut',
        );
        expect(call.overlay, contains('current-context: "lab"'));
        expect(call.overlay, isNot(contains('RAHASIA')));
        expect((pty.columns, pty.rows), (101, 31));

        s.terminal.resize(120, 40);
        await _until(() => pty.columns == 120 && pty.rows == 40, 'ukuran baru');
        s.terminal.textInput('halo\n');
        await _until(() => screen(s).contains('<halo>'), 'gema');
        s.writeInput('exit 7\n');
        final e = await end(s);
        expect(e.exitCode, 7);
        expect(e.reason, isNull);
      },
    );

    test('penanda dan pesan kubectl tidak pernah tampil', () async {
      final s = await opened();
      expect(screen(s).trim(), r'siap$');
    });

    test('keluar wajar: kode 0', () async {
      final s = await opened();
      s.writeInput('exit 0\n');
      final e = await end(s);
      expect((e.exitCode, e.reason), (0, null));
    });

    test('tanpa kubectl: sebab dan jalan keluarnya', () async {
      lab.kubectl.deleteSync();
      final s = await shell();
      final e = await end(s);
      expect(e.reason, allOf(contains('Server lama'), contains('kubectl')));
      expect(e.reason, contains('tidak ada di PATH'));
      expect(e.reason, contains('Pasang kubectl'));
      expect(lab.contexts, isEmpty);
    });

    test('kubectl gagal: sebabnya dikenali, pesannya tidak dikutip', () async {
      for (final (message, want) in [
        (
          'error: ... OCI runtime exec failed: exec: "/bin/sh": stat /bin/sh: '
              'no such file or directory: unknown',
          'tidak punya shell',
        ),
        ('error: container app is not valid for pod RAHASIA', 'belum berjalan'),
        ('Error from server (Forbidden): RAHASIA is forbidden', 'izin'),
        ('Error from server (NotFound): pods "RAHASIA" not found', 'tidak ada'),
        (
          'Unable to connect to the server: getting credentials: exec: RAHASIA',
          'Login',
        ),
        ('Unable to connect to the server: x509: RAHASIA', 'sertifikat'),
        ('Unable to connect to the server: dial tcp RAHASIA', 'menjangkau'),
        ('error: unable to upgrade connection: RAHASIA', 'juga menolak'),
        ('error: unknown flag: --RAHASIA', 'Perbarui kubectl'),
        ('RAHASIA', 'kode 1'),
      ]) {
        lab.failWith(message);
        final e = await end(await shell());
        expect(e.reason, contains(want), reason: message);
        expect(e.reason, isNot(contains('RAHASIA')));
        expect(e.noShell, want == 'tidak punya shell');
      }
    });

    test('kubectl menggantung: dibatasi waktu dan dihentikan', () async {
      use(lab.fallback(cluster, opening: const Duration(milliseconds: 600)));
      lab.mode = 'hang child stubborn';
      final s = await shell();
      final e = await end(s);
      expect(e.reason, contains('tidak terhubung'));
      expect(e.reason, isNot(contains('RAHASIA')));
      await lab.expectClean();
    });

    test('keluaran sampah tanpa penanda tidak dianggap terhubung', () async {
      use(lab.fallback(cluster, opening: const Duration(milliseconds: 800)));
      lab.mode = 'garbage';
      final s = await shell();
      expect((await end(s)).reason, contains('tidak terhubung'));
      expect(screen(s).trim(), isEmpty);
    });

    test('kubectl putus di tengah: alasan, bukan kode keluar', () async {
      lab.mode = 'lost';
      final s = await opened();
      s.writeInput('exit 5\n');
      final e = await end(s);
      expect(e.exitCode, isNull);
      expect(e.reason, contains('sambungannya putus'));
      expect(e.reason, isNot(contains('RAHASIA')));
    });

    test('keluaran deras: kubectl dijeda, lalu tetap bisa ditutup', () async {
      lab.mode = 'flood';
      final s = await shell();
      await _until(() => s.connected.value, 'terbuka');
      var peak = 0;
      await _until(() {
        peak = max(peak, s.outputBacklog);
        return ptys.single.signals.contains(ProcessSignal.sigstop);
      }, 'dijeda');
      await _until(
        () =>
            ptys.single.signals
                .where((x) => x == ProcessSignal.sigcont)
                .length >
            2,
        'dilanjutkan',
      );
      expect(peak, lessThan(4 * 1024 * 1024));
      expect(screen(s), contains('0123456789abcdef'));
      s.dispose();
      await lab.expectClean();
    });

    test('tempelan besar: sepotong-sepotong dan utuh', () async {
      final s = await opened();
      final text = [for (var i = 0; i < 4000; i++) 'baris ke-$i dari tempelan']
          .join('\n');
      s.writeInput('$text\n');
      await _until(
        () => screen(s).contains('<baris ke-3999 dari tempelan>'),
        'semuanya bergema',
        30,
      );
      expect(ptys.single.input, '$text\n');
      expect(ptys.single.largestWrite, lessThanOrEqualTo(512));
    });

    for (final mode in ['silent', 'dots']) {
      test('tempelan 100 KB ke program yang ${mode == 'silent' ? 'diam' : ''
          'mencetak satu titik per baris'}: menunggu per 32 KB', () async {
        lab.mode = mode;
        // Yang dihitung jumlah tunggunya, bukan lamanya: tunggu yang sampai
        // habis adalah timer 50-500 ms yang berbunyi.
        final waits = <int>[];
        var counting = false;
        final text = '\x1b[200~${'baris tiga puluh karakter ini\n' * 3400}'
            '\x1b[201~';
        await runZoned(
          () async {
            final s = await opened();
            await _settle(150); // timer ukuran selesai dulu
            counting = true;
            s.writeInput(text);
            await _until(
              () => ptys.single.input.length == text.length,
              'semua',
              30,
            );
            counting = false;
          },
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, d, f) =>
                parent.createTimer(zone, d, () {
                  final ms = d.inMilliseconds;
                  if (counting && ms >= 50 && ms <= 500) waits.add(ms);
                  f();
                }),
          ),
        );
        expect(ptys.single.input, text);
        expect(ptys.single.largestWrite, lessThanOrEqualTo(512));
        // Tetap dijeda, supaya Ctrl+C tidak mengantre di belakang semuanya.
        expect(waits.length, 3);
      });
    }
  });

  group('exec: pod yang disetujui', () {
    test('diganti sebelum kubectl dijalankan: tidak dijalankan', () async {
      api.emit(_pods, _pod('uid-2'));
      final s = await shell();
      expect((await end(s)).reason, contains('diganti pod baru'));
      expect(lab.calls, isEmpty);
    });

    test('diganti selagi kubectl menyambung: tidak ada masukan', () async {
      lab.hold();
      final s = await shell();
      await _until(() => lab.calls.isNotEmpty, 'kubectl berjalan');
      api.emit(_pods, _pod('uid-2'));
      s.writeInput('RAHASIA\n');
      s.terminal.textInput('RAHASIA\n');
      lab.release();
      expect((await end(s)).reason, contains('diganti pod baru'));
      expect(ptys.single.input, isEmpty);
      expect(screen(s).trim(), isEmpty, reason: 'keluaran pod lain');
    });

    test('tidak bisa dipastikan sesudahnya: ditutup', () async {
      lab.hold();
      final s = await shell();
      await _until(() => lab.calls.isNotEmpty, 'kubectl berjalan');
      api.override(_podPath, 'rusak', status: 500);
      lab.release();
      expect((await end(s)).reason, contains('tidak bisa dipastikan'));
      expect(ptys.single.input, isEmpty);
    });

    test(
      'belum dipastikan: tidak terbuka dan tidak menerima ketikan',
      () async {
        lab.hold();
        final s = await shell();
        await _until(() => lab.calls.isNotEmpty, 'kubectl berjalan');
        api.latency = const Duration(seconds: 1);
        lab.release();
        await _settle(500);
        expect(s.connected.value, isFalse);
        s.writeInput('RAHASIA\n');
        expect(screen(s).trim(), isEmpty);
        await _until(() => s.connected.value, 'terbuka');
        await _until(() => screen(s).contains(r'siap$'), 'keluaran ditahan');
        expect(ptys.single.input, isEmpty);
      },
    );

    test('kubeconfig berubah selagi kubectl dimulai: ditutup', () async {
      lab.hold();
      final s = await shell();
      await _until(() => lab.calls.isNotEmpty, 'kubectl berjalan');
      lab.writeConfig({'lab': Uri.parse('https://lain.example')});
      lab.release();
      expect((await end(s)).reason, contains('Kubeconfig'));
      expect(ptys.single.input, isEmpty);
    });

    test('nama yang bisa salah dibaca kubectl ditolak', () async {
      for (final name in ['-n', 'a b', 'a/b', '../x', '', r'$(id)']) {
        final lease = (await grantFor(
          KubeAction.shell,
          'x',
        )).lease(KubeAction.shell);
        final k = fallback.exec(
          namespace: 'shop',
          pod: name,
          container: 'app',
          shell: '/bin/sh',
          script: 'exec sh',
          size: (80, 24),
          lease: lease,
        );
        await expectLater(k.open(), throwsA(isA<KubectlFailed>()));
      }
      expect(lab.calls, isEmpty);
    });

    test('nama konteks aneh tetap satu argumen', () async {
      const odd = r'--server=x $(id) "a" b';
      File('${lab.root.path}/config').writeAsStringSync(
        jsonEncode({
          'contexts': [
            {
              'name': odd,
              'context': {'cluster': 'c', 'user': 'u'},
            },
          ],
          'clusters': [
            {
              'name': 'c',
              'cluster': {'server': '${api.url}'},
            },
          ],
          'users': [
            {
              'name': 'u',
              'user': {'token': 'RAHASIA-token'},
            },
          ],
        }),
      );
      final other = await lab.session(odd);
      addTearDown(other.dispose);
      await other.connect();
      final lease = (await grantFor(
        KubeAction.shell,
        'x',
      )).lease(KubeAction.shell);
      final k = lab
          .fallback(other)
          .exec(
            namespace: 'shop',
            pod: 'api-0',
            container: 'app',
            shell: '/bin/sh',
            script: 'exec sh',
            size: (80, 24),
            lease: lease,
          );
      await k.open();
      expect(lab.calls.single.args, contains('--context=$odd'));
      await k.close();
    });
  });

  group('exec: izin', () {
    test('dicabut selagi kubectl disiapkan: tidak dijalankan', () async {
      lab.afterContext = () async => readOnly = true;
      final s = await shell();
      expect((await end(s)).reason, contains('hanya-baca'));
      expect(lab.calls, isEmpty);
    });

    test('dicabut selagi menyambung: ditutup tanpa masukan', () async {
      lab.hold();
      final s = await shell();
      await _until(() => lab.calls.isNotEmpty, 'kubectl berjalan');
      readOnly = true;
      lab.release();
      expect((await end(s)).reason, contains('hanya-baca'));
      expect(ptys.single.input, isEmpty);
    });

    test('dicabut selagi podnya dipastikan: ditutup tanpa masukan', () async {
      lab.hold();
      final s = await shell();
      await _until(() => lab.calls.isNotEmpty, 'kubectl berjalan');
      final before = api.requestCount(_podPath);
      api.latency = const Duration(milliseconds: 600);
      lab.release();
      await _until(
        () => api.requestCount(_podPath) > before,
        'pemeriksaan uid',
      );
      readOnly = true; // sengaja tanpa access.refresh()
      expect((await end(s)).reason, contains('hanya-baca'));
      expect(ptys.single.input, isEmpty);
      expect(screen(s).trim(), isEmpty);
    });

    test('Produksi: satu konfirmasi untuk kedua jalur', () async {
      level = ProtectionLevel.production;
      await opened();
      expect(confirms, 1);
    });

    test('hanya-baca saat terbuka: masukan terkunci, lalu pulih', () async {
      final s = await opened();
      readOnly = true;
      access.refresh();
      expect(s.inputLocked.value, isTrue);
      s.writeInput('RAHASIA\n');
      await _settle();
      expect(ptys.single.input, isEmpty);
      readOnly = false;
      access.refresh();
      s.writeInput('boleh\n');
      await _until(() => screen(s).contains('<boleh>'), 'pulih');
    });
  });

  group('exec: menutup', () {
    test('di tiap langkah tidak ada yang tertinggal', () async {
      // Sebelum dan sesudah konteksnya dibuat.
      for (final set in <void Function(Future<void> Function()?)>[
        (f) => lab.beforeContext = f,
        (f) => lab.afterContext = f,
      ]) {
        final reached = Completer<void>(), go = Completer<void>();
        set(() {
          reached.complete();
          return go.future;
        });
        final s = await shell();
        await reached.future;
        s.dispose();
        go.complete();
        await KubectlFallback.closeAll();
        set(null);
        expect(lab.calls, isEmpty);
        await lab.expectClean();
      }
      // Tepat saat dijalankan.
      late ExecSession s;
      beforeStart = () => scheduleMicrotask(() => s.dispose());
      s = await shell(start: false);
      s
        ..start()
        ..terminal.resize(80, 24);
      await _until(() => ptys.isNotEmpty, 'dijalankan');
      await KubectlFallback.closeAll();
      beforeStart = null;
      await lab.expectClean();
      // Selagi menyambung.
      lab.hold();
      final before = lab.calls.length;
      s = await shell();
      await _until(() => lab.calls.length > before, 'kubectl berjalan');
      s.dispose();
      await KubectlFallback.closeAll();
      await lab.expectClean();
    });

    test('kubectl yang mengabaikan sinyal, dan anaknya, dipaksa', () async {
      lab.mode = 'child stubborn';
      final s = await opened();
      expect(lab.childPid, isNotNull);
      s.dispose();
      await KubectlFallback.closeAll();
      expect(ptys.single.signals, contains(ProcessSignal.sigkill));
      expect(lab.calls.single.alive, isFalse);
      await lab.expectClean();
    });

    test('daftar proses tidak terbaca: kubectl tetap dihentikan', () async {
      final slow = File('${lab.root.path}/ps')
        ..writeAsStringSync('#!/bin/sh\nexec /bin/sleep 30\n');
      Process.runSync('/bin/chmod', ['755', slow.path]);
      for (final ps in [
        '/usr/bin/false',
        '/usr/bin/true',
        '/tidak/ada',
        slow.path,
      ]) {
        lab.mode = 'stubborn';
        use(lab.fallback(cluster, ptys: ptys, ps: ps));
        final s = await opened();
        s.dispose();
        expect(await KubectlFallback.closeAll(), isFalse, reason: ps);
        expect(lab.calls.where((c) => c.alive), isEmpty, reason: ps);
        await lab.expectClean();
      }
      use(lab.fallback(cluster, ptys: ptys));
      (await opened()).dispose();
      expect(await KubectlFallback.closeAll(), isTrue);
    });

    test('berkas konteks dihapus setelah kubectl berhenti', () async {
      lab.mode = 'stubborn';
      final s = await opened();
      s.dispose();
      await _settle(100);
      expect(lab.calls.single.alive, isTrue);
      expect(lab.leftovers, isNotEmpty);
      await KubectlFallback.closeAll();
      expect(lab.leftovers, isEmpty);
    });
  });

  group('exec: yang belum tertulis saat akses hilang', () {
    final lines = [for (var i = 0; i < 1200; i++) 'baris nomor $i tempelan\n']
        .join();
    final cuts = <String, (Future<void> Function(), Future<void> Function()?)>{
      'hanya-baca global': (
        () async {
          readOnly = true;
          access.refresh();
        },
        () async {
          readOnly = false;
          access.refresh();
        },
      ),
      'tingkat cluster': (
        () async {
          level = ProtectionLevel.readOnly;
          access.refresh();
        },
        () async {
          level = ProtectionLevel.careful;
          access.refresh();
        },
      ),
      'belum diberitahukan': (
        () async => readOnly = true,
        () async => readOnly = false,
      ),
      'konteks kubectl gugur': (
        () async {
          final f = File('${lab.root.path}/config');
          f.writeAsStringSync(
            f.readAsStringSync().replaceAll('RAHASIA-token', 'RAHASIA-lain'),
          );
          await lab.contexts.last.verify();
        },
        null,
      ),
    };
    for (final MapEntry(key: name, value: (cut, restore)) in cuts.entries) {
      for (final bracketed in [false, true]) {
        test('$name${bracketed ? ', tempelan berkurung' : ''}', () async {
          final s = await opened();
          final pty = ptys.single;
          s.writeInput(bracketed ? '\x1b[200~$lines\x1b[201~' : lines);
          await _until(() => pty.input.length > 1500, 'tempelan berjalan');
          await cut();
          // Yang masih di app tidak pernah ditulis: tidak sepotong pun.
          final n = pty.input.length;
          expect(n, lessThan(lines.length ~/ 2));
          await _settle(300);
          expect(pty.input.length, n);
          expect(s.inputLocked.value, isTrue);
          expect(s.inputCut.value, isTrue);
          expect(s.lockReason.value, isNotNull);
          expect(pty.input, isNot(contains('\x1b[201~')));
          if (restore == null) {
            expect(s.lockedForGood, isTrue);
            s.writeInput('RAHASIA\n');
            await _settle();
            expect(pty.input.length, n);
            return;
          }
          await restore();
          access.refresh();
          await _settle(100);
          expect(pty.input.length, n, reason: 'sisanya tidak menyusul');
          s
            ..writeInput('\r')
            ..writeInput('k');
          await _until(() => pty.input.length > n, 'ketikan baru');
          await _settle(50);
          expect(
            pty.input.substring(n),
            bracketed ? '\x1b[201~k' : 'k',
            reason: 'penutup tempelan lebih dulu',
          );
          // Berakhir di akhir baris: tidak ada perintah sepotong.
          expect(pty.input.substring(0, n), endsWith('tempelan\n'));
          s
            ..writeInput('\x03')
            ..writeInput('ls\r');
          await _until(() => pty.input.endsWith('k\x03ls\r'), 'perintah baru');
          expect(s.inputCut.value, isFalse);
        });
      }
    }

    test('konteks gugur selagi diam: langsung terkunci', () async {
      final s = await opened();
      await cuts['konteks kubectl gugur']!.$1();
      expect(s.inputLocked.value, isTrue);
      expect(s.lockReason.value, contains('Kubeconfig'));
    });

    test('sesi ditutup', () async {
      final s = await opened();
      s.writeInput(lines);
      await _until(() => ptys.single.input.length > 1500, 'berjalan');
      s.dispose();
      final n = ptys.single.input.length;
      await _settle(300);
      expect(ptys.single.input.length, n);
    });

    test('selagi keluaran dijeda, lalu dilanjutkan', () async {
      lab.mode = 'flood';
      final s = await shell();
      await _until(() => s.connected.value, 'terbuka');
      final pty = ptys.single;
      int resumed() =>
          pty.signals.where((x) => x == ProcessSignal.sigcont).length;
      await _until(() => pty.signals.contains(ProcessSignal.sigstop), 'jeda');
      s.writeInput(lines);
      await _until(() => pty.input.length > 1000, 'berjalan');
      readOnly = true;
      access.refresh();
      final n = pty.input.length, before = resumed();
      expect(n, lessThan(lines.length));
      await _until(() => resumed() > before + 2, 'dilanjutkan');
      await _settle(100);
      expect(pty.input.length, n);
    });

    test('sewa dicabut: kanalnya sendiri juga menolak', () async {
      final lease = (await grantFor(
        KubeAction.shell,
        'x',
      )).lease(KubeAction.shell);
      final k = fallback.exec(
        namespace: 'shop',
        pod: 'api-0',
        container: 'app',
        shell: '/bin/sh',
        script: 'exec sh',
        size: (80, 24),
        lease: lease,
      );
      await k.open();
      final sub = k.frames.listen((_) {});
      await k.flush();
      k.send(0, utf8.encode('satu\n'));
      await k.flush();
      expect(ptys.single.input, 'satu\n');
      // Dijeda, lalu dicabut, lalu dilanjutkan.
      sub.pause();
      final waiting = k.flush().then((_) => k.send(0, utf8.encode('dua\n')));
      await _settle(50);
      lease.revoke();
      sub.resume();
      await waiting.timeout(const Duration(seconds: 2));
      k.send(0, utf8.encode('tiga\n'));
      await _settle();
      expect(ptys.single.input, 'satu\n');
      await k.close();
    });
  });

  group('app ditutup', () {
    /// Tidak ada yang berjalan, tertinggal, atau menyusul.
    Future<void> quiet(int calls) async {
      await _settle(900);
      expect(lab.calls.length, calls);
      expect(KubectlFallback.anyLive(cluster), isFalse);
      await lab.expectClean();
    }

    test('klien yang terus menyambung tidak memulai kubectl baru', () async {
      lab.mode = 'stubborn';
      final f = await forward();
      await flowing(f);
      var dialing = true;
      unawaited(() async {
        while (dialing) {
          try {
            (await dial(f)).$1.write('halo');
          } on SocketException {
            // Pendengarnya sudah ditutup.
          }
          await _settle(10);
        }
      }());
      await KubectlFallback.closeAll();
      expect(lab.calls.where((c) => c.alive), isEmpty);
      expect(lab.leftovers, isEmpty);
      await _settle(300);
      dialing = false;
      await quiet(1);
    });

    test('shell dan forward yang WebSocket-nya masih dicoba', () async {
      final f = await forward();
      api.latency = const Duration(milliseconds: 500);
      final s = await shell();
      final (_, got, ended) = await dial(f);
      await _until(
        () =>
            api.requestCount(_execPath) == 1 &&
            api.requestCount(_forwardPath) == 1,
        'dicoba',
      );
      await KubectlFallback.closeAll();
      api.latency = Duration.zero;
      expect((await end(s)).reason, contains('App sedang ditutup'));
      await ended;
      expect(got.length, 0);
      await quiet(0);
    });

    test('satu tab ditutup: tab itu tidak memulai kubectl lagi', () async {
      final s = await opened();
      expect(await fallback.close(), isTrue);
      await end(s);
      expect((await end(await shell())).reason, contains('dihentikan'));
      await quiet(1);
      // Tab lain tidak terpengaruh.
      use(lab.fallback(cluster, ptys: ptys));
      await opened();
    });

    test(
      'port-forward yang dibuka selagi ditutup: tidak mendengarkan',
      () async {
        final rest = Completer<bool>();
        final closing = ExitGate.closing(
          const Duration(seconds: 4),
          () => rest.future,
        );
        await expectLater(
          forward(),
          throwsA(
            isA<ForwardRefused>().having(
              (e) => e.reason,
              'alasan',
              contains('App sedang ditutup'),
            ),
          ),
        );
        expect(manager.forwards, isEmpty);
        rest.complete(true);
        await closing;
        await flowing(await forward());
      },
    );

    test('tepat sebelum prosesnya dimulai', () async {
      final reached = Completer<void>(), go = Completer<void>();
      lab.afterContext = () {
        reached.complete();
        return go.future;
      };
      final s = await shell();
      await reached.future;
      final closing = KubectlFallback.closeAll();
      go.complete();
      await closing;
      expect((await end(s)).reason, contains('App sedang ditutup'));
      await quiet(0);
    });

    test('tidak jadi ditutup: yang dibuka sesudahnya berfungsi', () async {
      final old = await opened();
      await KubectlFallback.closeAll();
      expect((await end(old)).reason, contains('App sedang ditutup'));
      await opened();
      await flowing(await forward());
      expect(lab.calls.where((c) => c.alive).length, 2);
    });

    test('dibuka selagi ditutup: ditolak; batas waktu tidak menyisakan '
        'larangan', () async {
      lab.mode = 'stubborn';
      use(lab.fallback(cluster, ptys: ptys, grace: const Duration(seconds: 1)));
      await opened();
      final closing = KubectlFallback.closeAll(
        limit: const Duration(milliseconds: 400),
      );
      await _settle(50);
      expect((await end(await shell())).reason, contains('App sedang ditutup'));
      expect(await closing, isFalse);
      lab.mode = '';
      final next = await opened();
      // Penutupan yang lama selesai sesudah batasnya; yang baru bukan urusannya.
      await _until(
        () => lab.calls.where((c) => c.alive).length == 1,
        'yang lama berhenti',
      );
      await _settle(500);
      expect(next.ended.value, isNull);
      expect(next.connected.value, isTrue);
    });

    test('satu tab, batas waktu lewat: yang dibuka lagi tetap hidup', () async {
      lab.mode = 'stubborn';
      use(lab.fallback(cluster, ptys: ptys, grace: const Duration(seconds: 1)));
      final old = await opened();
      expect(
        await KubectlFallback.closeAll(
          session: cluster,
          limit: const Duration(milliseconds: 200),
        ),
        isFalse,
      );
      await end(old);
      lab.mode = '';
      final next = await opened();
      await _until(
        () => lab.calls.where((c) => c.alive).length == 1,
        'yang lama berhenti',
      );
      await _settle(500);
      expect(next.ended.value, isNull);
    });
  });

  group('exec: sebab dan kode yang benar', () {
    test('plugin login yang tidak ada bukan "tanpa shell"', () async {
      for (final message in [
        '/bin/sh: aws: command not found\n'
            'Unable to connect to the server: getting credentials: exec: '
            'executable /bin/sh failed with exit code 127',
        '/bin/sh: RAHASIA: command not found',
      ]) {
        lab.failWith(message);
        final e = await end(await shell());
        expect(e.noShell, isFalse, reason: message);
        expect(e.reason, isNot(contains('RAHASIA')));
      }
      for (final message in [
        'exec failed: exec: "/bin/sh": stat /bin/sh: no such file or directory',
        'exec: "/bin/sh": executable file not found in \$PATH: unknown',
        'crun: executable file `/bin/sh` not found: No such file or directory',
      ]) {
        lab.failWith(message);
        expect((await end(await shell())).noShell, isTrue, reason: message);
      }
    });

    test('kode di atas 1 tanpa laporan kubectl bukan kode shell', () async {
      lab.mode = 'lost-3';
      final s = await opened();
      s.writeInput('exit 5\n');
      final e = await end(s);
      expect(e.exitCode, isNull);
      expect(e.reason, contains('kode 3'));
      expect(e.reason, isNot(contains('RAHASIA')));
    });

    test('variabel container tidak tersentuh', () async {
      final s = await opened();
      expect(lab.calls.single.args.last, isNot(matches(r'\bm=|unset')));
      expect(screen(s).trim(), r'siap$');
    });

    test('kode keluar datang sebelum keluaran terakhir', () async {
      use(lab.fallback(cluster, ptys: ptys, exitFirst: true));
      var s = await opened();
      s.writeInput('exit 0\n');
      expect((await end(s)).exitCode, 0);
      // Laporan kubectl hilang: kodenya disebut, tidak dinyatakan pasti.
      s = await opened();
      s.writeInput('exit 7\n');
      final e = await end(s);
      expect(e.exitCode, isNull);
      expect(e.reason, contains('kode 7'));
      lab.failWith('RAHASIA');
      final failed = await end(await shell());
      expect(failed.reason, contains('kode 1'));
      await lab.expectClean();
    });
  });

  group('port-forward', () {
    test(
      'berbagai balasan: kubectl hanya bila WebSocket tidak dilayani',
      () async {
        final f = await forward();
        for (final MapEntry(:key, :value) in _otherFailures.entries) {
          if (key == '404') continue; // menghentikan; diuji sendiri
          api.override(_forwardPath, value.$2, status: value.$1);
          await refusedWith(f);
          expect(f.viaKubectl, isFalse, reason: key);
          expect(lab.calls, isEmpty, reason: key);
        }
        api.restore(_forwardPath);
        api.onChannel = (c) => c.send(0, [0x90, 0x1f, ...utf8.encode('ws')]);
        final (_, got, _) = await dial(f);
        await _until(() => got.length == 2, 'lewat WebSocket');
        expect(lab.calls, isEmpty);
      },
    );

    test('404: tidak lewat kubectl', () async {
      final f = await forward();
      api.override(_forwardPath, _otherFailures['404']!.$2, status: 404);
      await refusedWith(f);
      expect(lab.calls, isEmpty);
    });

    test('terbuka: argumen, environment, hitungan, satu proses', () async {
      final f = await forward();
      expect(lab.calls, isEmpty, reason: 'baru dijalankan saat diperlukan');
      final a = await flowing(f);
      await flowing(f);
      expect(f.viaKubectl, isTrue);
      expect(f.lastError, isNull);
      expect((f.active, f.total, f.pod, f.podPort), (2, 2, 'api-0', 8080));
      final call = lab.calls.single;
      expect(call.args, [
        'port-forward',
        '--context=lab',
        '--namespace=shop',
        '--address=127.0.0.1',
        'pod/api-0',
        ':8080',
      ]);
      expect(
        call.env.keys.toSet().difference({
          ...lab.env.keys, 'KUBERC', '__CF_USER_TEXT_ENCODING', //
          'VERSIONER_PERL_VERSION',
        }),
        isEmpty,
        reason: 'environment app ikut',
      );
      expect(call.overlay, isNot(contains('RAHASIA')));
      expect(f.localPort, isNot(lab.kubectlPort));
      a.$1.destroy();
      await _until(() => f.active == 1 || f.active == 2, 'berkurang');
      await manager.stop(f);
      await lab.expectClean();
      await expectLater(
        Socket.connect('127.0.0.1', lab.kubectlPort),
        throwsA(isA<SocketException>()),
      );
    });

    test('20 MB dua arah utuh', () async {
      final f = await forward();
      final (s, got, _) = await flowing(f);
      final r = Random(1);
      final data = Uint8List.fromList([
        for (var i = 0; i < 1 << 20; i++) r.nextInt(256),
      ]);
      final before = got.length;
      for (var i = 0; i < 20; i++) {
        s.add(data);
      }
      await s.flush();
      await _until(() => got.length - before == 20 << 20, 'semua kembali', 60);
      final back = got.toBytes();
      for (var i = 0; i < 20; i++) {
        final from = before + (i << 20);
        expect(
          const ListEqualsCheck().same(back, from, data),
          isTrue,
          reason: 'potongan $i',
        );
      }
    });

    test('tanpa kubectl: sebab dan jalan keluarnya, pendengar tetap', () async {
      final f = await forward();
      lab.kubectl.deleteSync();
      final why = await refusedWith(f);
      expect(
        why,
        allOf(contains('Server lama'), contains('tidak ada di PATH')),
      );
      expect(f.viaKubectl, isFalse);
      expect(f.state, ForwardState.listening);
      lab.installFake();
      await flowing(f);
      expect(f.lastError, isNull, reason: 'pulih sendiri');
    });

    test('gagal, menggantung, dan sampah: pesan aman, lalu pulih', () async {
      // Gagal: batas buka bawaan (selesai saat kubectl keluar). Batas 700 ms
      // hanya untuk yang menggantung dan sampah: di bawah beban, kubectl
      // palsu (Perl) bisa butuh lebih dari 700 ms untuk mulai, dan pesannya
      // lalu "tidak terhubung", bukan soal izin.
      lab.failWith('Error from server (Forbidden): RAHASIA is forbidden');
      expect(
        await refusedWith(await forward()),
        allOf(contains('izin'), isNot(contains('RAHASIA'))),
      );
      use(lab.fallback(cluster, opening: const Duration(milliseconds: 700)));
      final f = await forward();
      for (final m in ['hang child stubborn', 'garbage']) {
        lab.mode = m;
        expect(await refusedWith(f), contains('tidak terhubung'), reason: m);
        await lab.expectClean();
      }
      lab.mode = '';
      use(lab.fallback(cluster));
      await flowing(await forward());
    });

    test('port tertutup di pod: pesan jelas, proses baru berikutnya', () async {
      final f = await forward();
      lab.refuse = true;
      final (s, got, ended) = await dial(f);
      s.write('x');
      await ended;
      expect(got.length, 0);
      await _until(() => f.lastError != null, 'galat');
      expect(f.lastError, contains('Tidak ada yang mendengarkan di port 8080'));
      expect(f.lastError, isNot(contains('RAHASIA')));
      lab.refuse = false;
      await _until(() => !lab.calls.single.alive, 'kubectl berhenti');
      await flowing(f);
      expect(lab.calls.length, 2);
      expect(f.lastError, isNull);
    });

    test('kubectl mati di tengah: koneksi putus dengan alasan', () async {
      final f = await forward();
      final (_, _, ended) = await flowing(f);
      Process.killPid(lab.calls.single.pid, ProcessSignal.sigkill);
      await ended;
      await _until(() => f.lastError != null, 'galat');
      expect(f.lastError, contains('kehilangan sambungan'));
      await flowing(f);
      expect(lab.calls.length, 2);
    });
  });

  group('sertifikat berbeda dari sematan', () {
    // kubectl memeriksa sertifikat hanya dengan CA di kubeconfig, tanpa
    // sematan: begitu koneksi app sendiri menolak sertifikat yang berganti,
    // kubectl tab ini ikut dikunci.
    void refuseCertificate() => cluster.client!.onOutcome!(
      KubeFailure(
        KubeFailureKind.tls,
        'ditolak',
        certificate: certificateChanged(
          host: '127.0.0.1',
          subject: '/CN=kube-apiserver',
          start: DateTime.utc(2026),
          end: DateTime.utc(2030),
          fingerprint: 'BB',
          pinned: 'AA',
        ),
      ),
    );

    test('shell lewat kubectl terkunci, forward lewat kubectl ditutup, '
        'kubectl baru tidak dijalankan', () async {
      final s = await opened();
      final f = await forward();
      final (_, _, ended) = await flowing(f);
      expect(lab.calls.length, 2);
      refuseCertificate();
      expect(cluster.certificateChanged, isNotNull);
      await _until(() => s.inputLocked.value, 'shell terkunci');
      expect(s.lockReason.value, contains('sematan'));
      await ended.timeout(const Duration(seconds: 10));
      await _until(() => f.lastError != null, 'galat forward');
      expect(f.lastError, contains('sematan'));
      expect(await refusedWith(f), contains('sematan'));
      expect(lab.calls.length, 2, reason: 'tidak ada kubectl baru');
    });
  });

  group('port-forward: pod yang disetujui', () {
    test('diganti sebelum kubectl dijalankan: berhenti', () async {
      final f = await forward();
      api.emit(_pods, _pod('uid-2'));
      expect(await refusedWith(f), contains('diganti pod baru'));
      expect(f.state, ForwardState.stopped);
      expect(lab.calls, isEmpty);
    });

    test('diganti selagi menyambung: tidak satu koneksi pun', () async {
      final f = await forward();
      lab.hold();
      final (s, got, ended) = await dial(f);
      s.write('RAHASIA');
      await _until(() => lab.calls.isNotEmpty, 'kubectl berjalan');
      api.emit(_pods, _pod('uid-2'));
      lab
        ..uid = 'uid-2'
        ..release();
      await ended;
      expect(got.length, 0);
      expect(lab.handled, 0, reason: 'kubectl tidak pernah disambung');
      expect(f.stopReason, contains('diganti pod baru'));
    });

    test('diganti sesudahnya: koneksi berikutnya ditolak, berhenti', () async {
      final f = await forward();
      await flowing(f);
      api.emit(_pods, _pod('uid-2'));
      final (s, got, ended) = await dial(f);
      s.write('RAHASIA');
      await ended;
      expect(got.length, 0);
      expect(f.stopReason, contains('diganti pod baru'));
      await lab.expectClean();
    });

    test('Service: pod diganti → kubectl baru, bukan yang lama', () async {
      final f = await forward(service: true);
      final (old, _, oldEnded) = await flowing(f);
      expect(lab.calls.single.args, contains('pod/api-0'));
      api.emit(_pods, _pod('uid-2'));
      lab.uid = 'uid-2';
      await _until(() async {
        final (s, got, ended) = await dial(f);
        s.write('halo');
        await Future.any([ended, _settle(2000)]);
        final ok = utf8.decode(got.toBytes()).startsWith('uid-2|');
        s.destroy();
        return ok;
      }, 'pod baru');
      expect(lab.calls.length, 2);
      old.destroy();
      await oldEnded.timeout(const Duration(seconds: 1), onTimeout: () {});
      await _until(() => !lab.calls.first.alive, 'kubectl lama berhenti', 15);
    });

    test(
      'Service: pod diganti selagi menyambung: kubectl tidak dipakai',
      () async {
        final f = await forward(service: true);
        lab.hold();
        final (s, got, ended) = await dial(f);
        s.write('RAHASIA');
        await _until(() => lab.calls.isNotEmpty, 'kubectl berjalan');
        api.emit(_pods, _pod('uid-2'));
        lab.release();
        await ended;
        expect(got.length, 0);
        expect(lab.handled, 0);
        expect(f.state, ForwardState.listening);
        expect(f.lastError, contains('diganti'));
      },
    );

    test('kubeconfig berubah selagi kubectl dimulai: ditolak', () async {
      final f = await forward();
      lab.hold();
      final (_, got, ended) = await dial(f);
      await _until(() => lab.calls.isNotEmpty, 'kubectl berjalan');
      lab.writeConfig({'lab': Uri.parse('https://lain.example')});
      lab.release();
      await ended;
      expect((got.length, lab.handled), (0, 0));
      expect(f.lastError, contains('Kubeconfig'));
    });
  });

  group('port-forward: izin dan menutup', () {
    test('Produksi: satu konfirmasi; hanya-baca tetap boleh', () async {
      level = ProtectionLevel.production;
      final f = await forward();
      await flowing(f);
      expect(confirms, 1);
      readOnly = true;
      access.refresh();
      await flowing(f);
      expect(confirms, 1);
    });

    test('ditolak selagi disiapkan atau menyambung: tidak dipakai', () async {
      final f = await forward();
      lab.afterContext = () async => level = null;
      await refusedWith(f);
      expect(lab.calls, isEmpty);
      lab.afterContext = null;
      level = ProtectionLevel.careful;
      lab.hold();
      final (_, got, ended) = await dial(f);
      await _until(() => lab.calls.isNotEmpty, 'kubectl berjalan');
      level = null;
      lab.release();
      await ended;
      expect((got.length, lab.handled), (0, 0));
    });

    test('ditolak selagi podnya dipastikan: tidak dipakai', () async {
      final f = await forward();
      lab.hold();
      final (_, got, ended) = await dial(f);
      await _until(() => lab.calls.isNotEmpty, 'kubectl berjalan');
      final before = api.requestCount(_podPath);
      api.latency = const Duration(milliseconds: 600);
      lab.release();
      await _until(
        () => api.requestCount(_podPath) > before,
        'pemeriksaan uid',
      );
      level = null;
      await ended;
      expect((got.length, lab.handled), (0, 0));
    });

    test('dihentikan di tiap langkah: tidak ada yang tertinggal', () async {
      final reached = Completer<void>(), go = Completer<void>();
      lab.afterContext = () {
        reached.complete();
        return go.future;
      };
      var f = await forward();
      await dial(f);
      await reached.future;
      unawaited(manager.stop(f));
      go.complete();
      await KubectlFallback.closeAll();
      lab.afterContext = null;
      expect(lab.calls, isEmpty);
      await lab.expectClean();

      beforeStart = () => scheduleMicrotask(() => manager.stop(f));
      f = await forward();
      final (_, _, ended) = await dial(f);
      await ended;
      beforeStart = null;
      await KubectlFallback.closeAll();
      await lab.expectClean();

      lab.hold();
      f = await forward();
      final before = lab.calls.length;
      await dial(f);
      await _until(() => lab.calls.length > before, 'kubectl berjalan');
      await manager.stop(f);
      await lab.expectClean();
    });

    test(
      'tersambung ulang: kubectl lama berhenti, yang baru dipakai',
      () async {
        final f = await forward();
        await flowing(f);
        await cluster.reconnect();
        await _until(() => !lab.calls.single.alive, 'kubectl lama berhenti');
        expect(f.viaKubectl, isFalse);
        await flowing(f);
        expect(lab.calls.length, 2);
      },
    );

    test(
      'pengelola dibuang: anak proses yang keras kepala pun hilang',
      () async {
        lab.mode = 'child stubborn';
        final f = await forward();
        await flowing(f);
        manager.dispose();
        await KubectlFallback.closeAll(session: cluster);
        await lab.expectClean();
        manager = KubeForwardManager(session: cluster, access: access);
      },
    );
  });
}

class ListEqualsCheck {
  const ListEqualsCheck();
  bool same(Uint8List all, int from, Uint8List part) {
    for (var i = 0; i < part.length; i++) {
      if (all[from + i] != part[i]) return false;
    }
    return true;
  }
}
