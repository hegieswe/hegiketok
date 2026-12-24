// Sesi shell container: ukuran, masukan bertahap, penguncian, keluaran deras,
// dan satu alasan berakhir yang jelas.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/exec_session.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:xterm/xterm.dart';

import '../support/fake_kube_api.dart';

const _execPath = '/api/v1/namespaces/shop/pods/api-0/exec';
const _podPath = '/api/v1/namespaces/shop/pods/api-0';
const _secret = 'ISI-RAHASIA';

Map<String, dynamic> _pod([String uid = 'uid-1']) => {
  'metadata': {'name': 'api-0', 'namespace': 'shop', 'uid': uid},
};

Future<void> _until(bool Function() cond, String what) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > const Duration(seconds: 10)) fail('Menunggu $what');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _settle([int ms = 150]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

Map<String, Object> _exit(int code) => {
  'status': 'Failure',
  'message': 'command terminated with non-zero exit code: exit status $code',
  'reason': 'NonZeroExitCode',
  'details': {
    'causes': [
      {'reason': 'ExitCode', 'message': '$code'},
    ],
  },
};

Map<String, Object> _internal(String message) => {
  'status': 'Failure',
  'message': message,
  'reason': 'InternalError',
  'code': 500,
};

extension on FakeChannel {
  void out(String s) => send(1, utf8.encode(s));
  void status(Object json) => send(3, utf8.encode(jsonEncode(json)));

  List<(int, int)> get sizes => [
    for (final (n, d) in received)
      if (n == 4)
        switch (jsonDecode(utf8.decode(d))) {
          {'Width': final int w, 'Height': final int h} => (w, h),
          _ => (-1, -1),
        },
  ];
  List<Uint8List> get inputs => [
    for (final (n, d) in received)
      if (n == 0) d,
  ];
  int get inputBytes => inputs.fold(0, (a, d) => a + d.length);
  String get input => utf8.decode([for (final d in inputs) ...d]);
}

void main() {
  late FakeKubeApi api;
  late KubeClient client;
  late KubeAccess access;
  var level = ProtectionLevel.careful;
  var readOnly = false;
  var route = 'a';
  var confirms = 0;
  var late = Duration.zero; // jam izin dimajukan
  final sessions = <ExecSession>[];

  KubeClient newClient({RawDialer? dial}) {
    const user = KubeUser(name: 'u', token: 'tok-1');
    final ctx = KubeContext(
      sourcePath: '/tes/config',
      name: 'fake',
      cluster: KubeCluster(name: 'fake', server: api.url),
      user: user,
    );
    final c = KubeClient(
      context: ctx,
      transport: KubeTransport(
        cluster: ctx.cluster,
        dial: dial ?? directDialer(),
      ),
      credentials: KubeCredentialProvider(user),
    );
    addTearDown(c.close);
    return c;
  }

  setUp(() async {
    api = await FakeKubeApi.start();
    level = ProtectionLevel.careful;
    readOnly = false;
    route = 'a';
    confirms = 0;
    late = Duration.zero;
    final watch = Stopwatch()..start();
    api.emit(FakeKubeApi.pods, _pod());
    access = KubeAccess(
      clock: () => watch.elapsed + late,
      level: () => level,
      globalReadOnly: () => readOnly,
      routeIdentity: () => route,
    );
    client = newClient();
  });
  tearDown(() async {
    for (final s in sessions) {
      s.dispose();
    }
    sessions.clear();
    await api.close();
  });

  Future<ExecSession> create({
    KubeClient? c,
    String target = 'shop/api-0/app',
  }) async {
    final grant = await access.request(
      KubeAction.shell,
      target: target,
      confirm: (_) async {
        confirms++;
        return const Clicked();
      },
    );
    final s = ExecSession(
      client: c ?? client,
      access: access,
      grant: grant!,
      namespace: 'shop',
      pod: 'api-0',
      container: 'app',
      uid: 'uid-1',
    );
    sessions.add(s);
    return s;
  }

  Future<(ExecSession, FakeChannel)> open() async {
    final s = await create();
    s
      ..start()
      ..terminal.resize(100, 30);
    await _until(() => s.connected.value, 'shell terbuka');
    final ch = api.channels.last;
    await _until(() => ch.sizes.isNotEmpty, 'ukuran pertama');
    return (s, ch);
  }

  Future<ExecEnd> end(ExecSession s) async {
    await _until(() => s.ended.value != null, 'shell berakhir');
    expect(s.connected.value, isFalse);
    return s.ended.value!;
  }

  String screen(ExecSession s) => s.terminal.buffer.getText();

  group('membuka', () {
    test('menunggu ukuran nyata, lalu satu permintaan exec', () async {
      final s = await create();
      s.start();
      await _settle();
      expect(api.requestCount(''), 0);
      expect(s.connected.value, isFalse);

      s.terminal.resize(101, 31);
      await _until(() => s.connected.value, 'terbuka');
      expect(api.requestCount(_execPath), 1);
      final q = api.channels.single.uri.queryParametersAll;
      expect(q['container'], ['app']);
      expect(q['tty'], ['true']);
      expect(q['stdin'], ['true']);
      expect(q['command'], [
        '/bin/sh',
        '-c',
        'TERM=xterm-256color; export TERM; '
            'if command -v bash >/dev/null 2>&1; then exec bash; '
            'else exec sh; fi',
      ]);
    });

    test('ukuran yang datang sebelum start() ikut dipakai', () async {
      final s = await create();
      s.terminal.resize(90, 20);
      s.start();
      await _until(() => s.connected.value, 'terbuka');
      final ch = api.channels.single;
      await _until(() => ch.sizes.isNotEmpty, 'ukuran');
      expect(ch.sizes, [(90, 20)]);
    });

    test('ukuran terbaru mendahului masukan pertama', () async {
      final s = await create();
      s.start();
      s.connected.addListener(() {
        if (s.connected.value) s.terminal.textInput('ls\r');
      });
      s.terminal
        ..resize(80, 24)
        ..resize(120, 40);
      await _until(
        () => api.channels.isNotEmpty && api.channels.single.input == 'ls\r',
        'masukan',
      );
      expect(api.channels.single.received.first.$1, 4);
      expect(api.channels.single.sizes, [(120, 40)]);
    });

    test('ketikan sebelum terbuka tidak dikirim belakangan', () async {
      final s = await create();
      s
        ..start()
        ..writeInput('awal')
        ..terminal.textInput('awal')
        ..terminal.resize(80, 24)
        ..writeInput('awal');
      await _until(() => s.connected.value, 'terbuka');
      s.writeInput('x');
      await _until(() => api.channels.single.input.isNotEmpty, 'x');
      expect(api.channels.single.input, 'x');
    });

    test('start() dua kali tetap satu shell', () async {
      final (s, _) = await open();
      s
        ..start()
        ..terminal.resize(70, 20);
      await _settle();
      expect(api.channels, hasLength(1));
    });

    test('izin untuk container lain ditolak tanpa permintaan', () async {
      final s = await create(target: 'shop/api-0/lain');
      s
        ..start()
        ..terminal.resize(80, 24);
      expect((await end(s)).reason, contains('tujuan lain'));
      expect(api.requestCount(''), 0);
    });

    test('hanya-baca menyala sebelum ukuran diketahui: tidak dibuka', () async {
      final s = await create();
      s.start();
      readOnly = true;
      s.terminal.resize(80, 24);
      expect((await end(s)).reason, contains('hanya-baca'));
      expect(api.requestCount(''), 0);
    });

    test('websocket tidak dilayani: ditandai, tidak diulang sendiri', () async {
      api.override(_execPath, '', status: 426);
      final s = await create();
      s
        ..start()
        ..terminal.resize(80, 24);
      final e = await end(s);
      expect(e.websocketUnsupported, isTrue);
      expect(e.noShell, isFalse);
      expect(api.requestCount(''), 1);
    });

    test('404: alasan jelas, bukan websocketUnsupported', () async {
      api.override(
        _execPath,
        jsonEncode({
          'kind': 'Status',
          'message': 'pods "api-0" not found',
          'reason': 'NotFound',
        }),
        status: 404,
      );
      final s = await create();
      s
        ..start()
        ..terminal.resize(80, 24);
      final e = await end(s);
      expect(e.reason, contains('tidak ditemukan'));
      expect(e.websocketUnsupported, isFalse);
    });
  });

  group('pod yang disetujui', () {
    Future<ExecSession> starting() async {
      final s = await create();
      s
        ..start()
        ..terminal.resize(80, 24);
      return s;
    }

    /// Berakhir dengan [reason]; tidak ada yang tampil, terkirim, atau
    /// tertinggal terbuka.
    Future<void> refused(ExecSession s, Matcher reason) async {
      var opened = false;
      s.connected.addListener(() => opened |= s.connected.value);
      final e = await end(s);
      expect(e.reason, reason);
      expect(opened, isFalse);
      expect(screen(s), isNot(contains(_secret)));
      expect(api.requestCount(_execPath), 1);
      final ch = api.channels.single;
      await _until(() => ch.closed, 'kanal tertutup');
      expect(ch.received, isEmpty);
    }

    test('wajar: satu exec, lalu satu pemeriksaan sesudahnya', () async {
      await open();
      expect([for (final u in api.requestUris) u.path], [_execPath, _podPath]);
    });

    test('diganti pod bernama sama: ditutup tanpa menampilkan apa pun', () async {
      api.onChannel = (c) {
        c.out(_secret);
        api.emit(FakeKubeApi.pods, _pod('uid-BARU'));
      };
      await refused(await starting(), contains('sudah diganti'));
    });

    test('dihapus', () async {
      api.onChannel = (c) {
        c.out(_secret);
        api.emit(FakeKubeApi.pods, _pod(), event: 'DELETED');
      };
      await refused(await starting(), contains('sudah tidak ada'));
    });

    for (final (what, status, body) in [
      ('galat server', 500, 'rusak'),
      ('tidak diizinkan', 403, '{"kind":"Status","reason":"Forbidden"}'),
      ('tanpa uid', 200, '{"metadata":{"name":"api-0"}}'),
    ]) {
      test('pemeriksaan gagal ($what): ditutup', () async {
        api.override(_podPath, body, status: status);
        api.onChannel = (c) => c.out(_secret);
        await refused(await starting(), contains('tidak bisa dipastikan'));
      });
    }

    test('pemeriksaan tidak dijawab: dibatasi waktu', () async {
      api.override(_podPath, '{', stall: true);
      final s = await create();
      s
        ..identityTimeout = const Duration(milliseconds: 150)
        ..start()
        ..terminal.resize(80, 24);
      await refused(s, contains('tidak bisa dipastikan'));
    });

    test('belum ada yang terkirim atau tampil selama pemeriksaan', () async {
      api.onChannel = (c) {
        c.out(_secret);
        api.latency = const Duration(milliseconds: 300);
      };
      final s = await starting();
      await _until(() => api.requestUris.length == 2, 'pemeriksaan dimulai');
      s
        ..writeInput('rm')
        ..terminal.textInput('rm')
        ..terminal.resize(90, 25);
      await _settle(100);
      final ch = api.channels.single;
      expect(s.connected.value, isFalse);
      expect(screen(s), isNot(contains(_secret)));
      expect(ch.received, isEmpty);
      await _until(() => screen(s).contains(_secret), 'keluaran');
      s.writeInput('x');
      await _until(() => ch.input.isNotEmpty, 'x');
      expect(ch.input, 'x');
      expect(ch.sizes, [(90, 25)]);
    });

    test('ditutup selama pemeriksaan: kanalnya ikut tertutup', () async {
      api.override(_podPath, '{', stall: true);
      final s = await starting();
      await _until(() => api.requestUris.length == 2, 'pemeriksaan dimulai');
      s.dispose();
      final ch = api.channels.single;
      await _until(() => ch.closed, 'kanal tertutup');
      expect(ch.received, isEmpty);
    });

    for (final (what, change, reason) in [
      ('hanya-baca menyala', () => readOnly = true, 'hanya-baca'),
      ('jalur berganti', () => route = 'b', 'jalur lain'),
    ]) {
      test('$what selama pemeriksaan: ditutup', () async {
        api.onChannel = (c) {
          c.out(_secret);
          api.latency = const Duration(milliseconds: 200);
        };
        final s = await starting();
        await _until(() => api.requestUris.length == 2, 'pemeriksaan dimulai');
        change();
        access.refresh();
        await refused(s, contains(reason));
      });
    }

    test('shell selesai selama pemeriksaan: alasannya tetap sampai', () async {
      api.onChannel = (c) {
        api.latency = const Duration(milliseconds: 200);
        c.status(_internal('exec: "/bin/sh": no such file or directory'));
        unawaited(c.close());
      };
      expect((await end(await starting())).noShell, isTrue);
    });

    test('ukuran baru ada setelah izin kedaluwarsa: 0 permintaan', () async {
      final s = await create();
      s.start();
      late = const Duration(seconds: 31);
      s.terminal.resize(80, 24);
      expect((await end(s)).reason, contains('tidak berlaku'));
      expect(api.requestCount(''), 0);
    });
  });

  group('ukuran', () {
    test('perubahan beruntun digabung, yang terakhir selalu sampai', () async {
      final (s, ch) = await open();
      for (var i = 0; i < 60; i++) {
        s.terminal.resize(100 + i, 30);
        await Future<void>.delayed(const Duration(milliseconds: 4));
      }
      await _until(() => ch.sizes.last == (159, 30), 'ukuran terakhir');
      expect(ch.sizes.length, lessThan(12));
    });

    test('ukuran yang sama tidak dikirim ulang', () async {
      final (s, ch) = await open();
      s.terminal.resize(100, 30);
      await _settle();
      expect(ch.sizes, [(100, 30)]);
    });
  });

  group('keluaran', () {
    test('UTF-8 terbelah utuh, stdout dan stderr terpisah', () async {
      final (s, ch) = await open();
      final a = utf8.encode('é漢😀');
      final b = utf8.encode('ü');
      ch.send(1, const []);
      ch.send(1, a.sublist(0, 1));
      ch.send(2, b.sublist(0, 1));
      ch.send(1, a.sublist(1, 4));
      ch.send(2, b.sublist(1));
      for (final x in a.sublist(4)) {
        ch.send(1, [x]);
      }
      await _until(() => screen(s).contains('😀'), 'keluaran');
      final text = screen(s);
      expect(text, contains('é'));
      expect(text, contains('漢'));
      expect(text, contains('ü'));
      expect(text, isNot(contains('�')));
    });

    test('keluaran deras: server tertahan, event loop tetap jalan', () async {
      final (s, ch) = await open();
      // Giliran event loop selagi masih ada yang harus digambar.
      var turns = 0;
      final t = Timer.periodic(Duration.zero, (_) {
        if (s.outputBacklog > 0) turns++;
      });
      final line = utf8.encode('${'x' * 98}\r\n' * 320);
      var sent = 0;
      for (var i = 0; i < 400; i++) {
        ch.send(1, line);
        sent += line.length;
      }
      ch
        ..out('SELESAI')
        ..status(_exit(0));
      await ch.close();
      final sw = Stopwatch()..start();
      while (s.ended.value == null) {
        expect(s.outputBacklog, lessThan(2 * 1024 * 1024));
        if (sw.elapsed > const Duration(seconds: 60)) fail('tak selesai');
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      t.cancel();
      expect(sent, greaterThan(12 * 1000 * 1000));
      expect(screen(s), contains('SELESAI'));
      expect(turns, greaterThan(20));
    }, timeout: const Timeout(Duration(seconds: 90)));

    test('urutan escape tanpa akhir tidak menahan seterusnya', () async {
      final (s, ch) = await open();
      ch.out('\x1b]0;');
      for (var i = 0; i < 100; i++) {
        ch.send(1, List.filled(32 * 1024, 65));
      }
      ch
        ..out('\x07\x1b[')
        ..send(1, List.filled(256 * 1024, 49))
        ..out('mx\x1b[999999999b\r\nAKHIR');
      await _until(() => screen(s).contains('AKHIR'), 'keluaran');
    });

    test('angka yang dipecah tidak mengulang lebih banyak', () async {
      final (s, ch) = await open();
      for (final n in ['9999 999', '9999:999', '99\x0099<999', '00009999999']) {
        ch.out('x\x1b[${n}b\r\n');
      }
      ch.out('AKHIR');
      await _until(() => screen(s).contains('AKHIR'), 'keluaran');
      expect('x'.allMatches(screen(s)).length, lessThan(4 * 1024));
    });

    test('container tidak bisa mengubah ukuran terminal', () async {
      final (s, ch) = await open();
      for (final q in ['8;50;90', '0008;50;90', ':8 ;5:0;9 0', '8;50;3000']) {
        ch.out('\x1b[${q}t');
      }
      ch.out('AKHIR');
      await _until(() => screen(s).contains('AKHIR'), 'keluaran');
      await _settle();
      expect((s.terminal.viewWidth, s.terminal.viewHeight), (100, 30));
      expect(ch.sizes, [(100, 30)]);
    });

    test('prompt sesudah OSC yang tidak ditutup tetap tampil', () async {
      final (s, ch) = await open();
      ch.out('\x1b]/ # \x1b[6n');
      await _until(() => screen(s).contains('/ #'), 'prompt ash');
      ch.out('\r\n\x1b]\$ ');
      await _until(() => screen(s).contains('\$'), 'prompt sh');
    });

    test('OSC yang tidak ditutup tidak menyembunyikan keluaran yang terus '
        'menetes', () async {
      final (s, ch) = await open();
      ch.out('\x1b]mulai');
      final drip = Timer.periodic(
        const Duration(milliseconds: 400),
        (_) => ch.out('.'),
      );
      addTearDown(drip.cancel);
      await _until(() => screen(s).contains('mulai..'), 'titik');
      // Sesudah itu langsung tampil, tidak tertahan lagi.
      final before = '.'.allMatches(screen(s)).length;
      await _settle(1000);
      expect('.'.allMatches(screen(s)).length, greaterThan(before));
    });

    test('OSC yang datang pelan-pelan tetap utuh; tiap OSC punya batas '
        'sendiri', () async {
      final (s, ch) = await open();
      final got = <String>[];
      s.terminal.onPrivateOSC = (code, args) => got.add('$code ${args.last}');
      const part = 'QUJD';
      ch.out('\x1b]52;c;');
      // Tiap pesan menutup OSC sebelumnya dan langsung membuka yang baru, jadi
      // selalu ada yang tertahan, lebih lama dari batas satu OSC.
      for (var i = 0; i < 3; i++) {
        for (var n = 0; n < 5; n++) {
          await _settle(500);
          ch.out(part);
        }
        ch.out('\x07\x1b]52;c;');
      }
      ch.out('\x07AKHIR');
      await _until(() => screen(s).contains('AKHIR'), 'keluaran');
      expect(got.take(3), List.filled(3, '52 ${part * 5}'));
      expect(screen(s), isNot(contains(part)));
    });

    test('teks yang tertahan tampil saat shell berakhir', () async {
      final (s, ch) = await open();
      ch
        ..out('\x1b]pesan terakhir')
        ..status(_exit(1));
      await ch.close();
      await end(s);
      expect(screen(s), contains('pesan terakhir'));
    });

    test(
      'sesudah urutan yang membuat xterm melempar, sisanya tampil',
      () async {
        final (s, ch) = await open();
        var seen = false;
        s.terminal.addListener(() => seen = screen(s).contains('SISA'));
        ch.out('\x1b[1;38m\x1b[48;2;1mSISA');
        await _until(() => seen, 'sisa tergambar');
      },
    );

    test('urutan escape yang terbelah tetap dikenali', () async {
      final (s, ch) = await open();
      String? title;
      s.terminal.onTitleChange = (t) => title = t;
      for (final c in '\x1b]2;judul\x1b\\\x1b[31mmerah\x1b(B.'.split('')) {
        ch.out(c);
      }
      await _until(() => screen(s).contains('merah.'), 'keluaran');
      expect(title, 'judul');
      expect(screen(s).trim(), 'merah.');
    });

    test('balasan terminal terkirim, tidak masuk keran, dibatasi', () async {
      final (s, ch) = await open();
      final tapped = <String>[];
      s.onUserInput = tapped.add;
      ch.out('\x1b[c');
      await _until(() => ch.inputs.isNotEmpty, 'balasan');
      ch.pauseReading();
      ch.out('\x1b[c' * 200000);
      await _until(() => s.outputBacklog > 0, 'mulai');
      await _until(() => s.outputBacklog == 0, 'habis');
      expect(s.queuedInputBytes, lessThan(8 * 1024));
      expect(tapped, isEmpty);
    });
  });

  group('masukan', () {
    test('ketikan dan writeInput urut; keran hanya untuk ketikan', () async {
      final (s, ch) = await open();
      final tapped = <String>[];
      s.onUserInput = tapped.add;
      s.terminal.textInput('a');
      s.writeInput('b');
      s.terminal.paste('cé');
      await _until(() => ch.inputBytes == 5, 'masukan');
      expect(ch.input, 'abcé');
      expect(tapped, ['a', 'cé']);
    });

    test('tempelan 1 MB utuh, bertahap, lalu ketikan sesudahnya', () async {
      final (s, ch) = await open();
      final text = '${'漢é' * 30}\n' * 7200;
      s.terminal.paste(text);
      s.terminal.textInput('Z');
      final want = utf8.encode(text).length + 1;
      await _until(() => ch.inputBytes == want, 'semua');
      expect(want, greaterThan(1024 * 1024));
      expect(ch.input, '${text}Z');
      for (final p in ch.inputs) {
        expect(p.length, lessThanOrEqualTo(32 * 1024));
        utf8.decode(p); // tidak ada karakter terbelah
      }
    });

    test('tempelan besar mengikuti gema, jadi Ctrl+C cepat sampai', () async {
      final (s, ch) = await open();
      // Proses lambat: tty menggemakan 2 KB tiap 20 ms.
      final text = '${'x' * 63}\n' * 16384;
      s.terminal.paste(text);
      for (var i = 0; i < 40; i++) {
        await _settle(20);
        ch.send(1, List.filled(2048, 46));
      }
      // Tanpa mengikuti gema, seluruhnya sudah terkirim di sini.
      expect(ch.inputBytes, lessThan(text.length ~/ 2));
      expect(ch.inputBytes, greaterThan(32 * 1024));
      s.terminal.textInput('\x03');
      expect(s.queuedInputBytes, 1);
      await _until(() => ch.inputs.last.last == 3, 'ctrl+c');
      // Yang terpotong berakhir di akhir baris.
      expect(ch.input, endsWith('x\n\x03'));
    });

    test('proses yang tidak menggemakan tetap menerima semuanya', () async {
      final (s, ch) = await open();
      s.terminal.paste('x' * (512 * 1024));
      await _until(() => ch.inputBytes == 512 * 1024, 'semua');
    });

    test('dijeda di antara tiap potong, juga yang berakhir di akhir baris',
        () async {
      var waits = 0;
      await runZoned(
        () async {
          final (s, ch) = await open();
          final text = 'baris tiga puluh karakter ini\n' * 11000;
          s.terminal.paste(text);
          await _until(() => ch.inputBytes == text.length, 'semua');
          expect(ch.inputs.length, greaterThan(10));
          expect(waits, ch.inputs.length - 1);
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, d, f) =>
              parent.createTimer(zone, d, () {
                if (d == const Duration(milliseconds: 50)) waits++;
                f();
              }),
        ),
      );
    });

    test('proses yang menggemakan menerima 1 MB', () async {
      final (s, ch) = await open();
      var echoed = 0;
      final echo = Timer.periodic(const Duration(milliseconds: 1), (_) {
        final n = ch.inputBytes - echoed;
        if (n > 0) ch.send(1, List.filled(n, 46));
        echoed += n;
      });
      s.terminal.paste('x' * (1024 * 1024));
      await _until(() => ch.inputBytes == 1024 * 1024, 'semua');
      echo.cancel();
    });

    test('Ctrl+C membuang sisa tempelan yang belum terkirim', () async {
      final (s, ch) = await open();
      ch.pauseReading();
      s.terminal.paste('x' * (20 * 1024 * 1024));
      await _settle(300);
      expect(s.queuedInputBytes, greaterThan(1024 * 1024));
      s.terminal.textInput('\x03');
      expect(s.queuedInputBytes, 1);
      s.terminal.textInput('y');
      ch.resumeReading();
      await _until(
        () => ch.inputs.isNotEmpty && ch.inputs.last.last == 121,
        'y',
      );
      expect(ch.inputBytes, lessThan(19 * 1024 * 1024));
      expect(ch.input, endsWith('x\x03y'));
    });

    test('Ctrl+C menutup dulu tempelan berkurung yang terpotong', () async {
      final (s, ch) = await open();
      ch.out('\x1b[?2004h');
      await _until(() => s.terminal.bracketedPasteMode, 'mode');
      ch.pauseReading();
      s.terminal.paste('x' * (20 * 1024 * 1024));
      await _settle(300);
      s.terminal.textInput('\x03');
      ch.resumeReading();
      await _until(
        () => ch.inputs.isNotEmpty && ch.inputs.last.last == 3,
        'ctrl+c',
      );
      expect(ch.input, startsWith('\x1b[200~x'));
      expect(ch.input, endsWith('x\x1b[201~\x03'));
    });

    test('Ctrl+C biasa tidak membuang ketikan sebelumnya', () async {
      final (s, ch) = await open();
      s.terminal
        ..textInput('\x18')
        ..textInput('\x03');
      await _until(() => ch.inputBytes == 2, 'masukan');
      expect(ch.input, '\x18\x03');
    });
  });

  group('terkunci', () {
    test('hanya-baca global: tidak ada yang terkirim, lalu terbuka', () async {
      final (s, ch) = await open();
      final tapped = <String>[];
      s.onUserInput = tapped.add;
      readOnly = true;
      access.refresh();
      expect(s.inputLocked.value, isTrue);
      expect(s.lockReason.value, contains('hanya-baca'));
      s.terminal
        ..textInput('rm\r')
        ..paste('rm\r');
      s.writeInput('rm\r');
      ch.out('tetap mengalir');
      await _until(() => screen(s).contains('tetap mengalir'), 'keluaran');
      ch.out('\x1b[c');
      s.terminal.resize(60, 20);
      await _until(() => ch.sizes.last == (60, 20), 'ukuran');
      expect(ch.inputs, isEmpty);
      expect(tapped, isEmpty);
      expect(s.connected.value, isTrue);

      readOnly = false;
      access.refresh();
      expect(s.inputLocked.value, isFalse);
      expect(s.lockReason.value, isNull);
      s.writeInput('ok');
      await _until(() => ch.inputs.isNotEmpty, 'ok');
      expect(ch.input, 'ok');
    });

    test('berlaku walau gerbang belum sempat memberi tahu', () async {
      final (s, ch) = await open();
      level = ProtectionLevel.readOnly;
      s.writeInput('rm');
      expect(s.inputLocked.value, isTrue);
      await _settle();
      expect(ch.inputs, isEmpty);
    });

    test('antrean yang belum terkirim dibuang, tidak menyusul', () async {
      final (s, ch) = await open();
      ch.out('\x1b[?2004h');
      await _until(() => s.terminal.bracketedPasteMode, 'mode');
      ch.pauseReading();
      s.terminal.paste('x' * (20 * 1024 * 1024));
      s.writeInput('ekor');
      await _settle(300);
      readOnly = true;
      access.refresh();
      expect(s.queuedInputBytes, 0);
      ch.resumeReading();
      await _settle(500);
      final before = ch.inputBytes;
      expect(before, lessThan(19 * 1024 * 1024));
      readOnly = false;
      access.refresh();
      await _settle();
      expect(ch.inputBytes, before);
      s.writeInput('k');
      await _until(() => ch.inputs.last.last == 107, 'k');
      expect(ch.input, endsWith('x\x1b[201~k'));
      expect(ch.input, isNot(contains('ekor')));
    });

    test('satu potong yang masih menunggu giliran ikut dibuang', () async {
      final (s, ch) = await open();
      s.writeInput('rm\r');
      readOnly = true;
      access.refresh();
      await _settle();
      expect(ch.inputs, isEmpty);
    });

    test('pindah server atau jalur: terkunci untuk seterusnya', () async {
      final (s, ch) = await open();
      route = 'b';
      access.refresh();
      expect(s.inputLocked.value, isTrue);
      route = 'a';
      access.refresh();
      expect(s.inputLocked.value, isTrue);
      s.writeInput('rm');
      await _settle();
      expect(ch.inputs, isEmpty);
      expect(s.lockReason.value, contains('jalur lain'));
    });

    test('alasan ikut berubah walau tetap terkunci', () async {
      final (s, _) = await open();
      final reasons = <String?>[];
      s.lockReason.addListener(() => reasons.add(s.lockReason.value));
      readOnly = true;
      access.refresh();
      route = 'b';
      access.refresh();
      readOnly = false;
      access.refresh();
      expect(s.inputLocked.value, isTrue);
      expect(reasons, [contains('hanya-baca'), contains('jalur lain')]);
    });

    test('pendengar alasan yang langsung menutup sesi tidak memakai '
        'pemberitahu yang sudah dibuang', () async {
      final (s, ch) = await open();
      sessions.remove(s);
      final errors = <String>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) => errors.add('${d.exception}');
      addTearDown(() => FlutterError.onError = old);
      var told = 0;
      s.inputLocked.addListener(() => told++);
      s.lockReason.addListener(s.dispose);
      readOnly = true;
      s.writeInput('rm');
      await _until(() => ch.closed, 'soket tertutup');
      expect(errors.where((e) => e.contains('after being disposed')), isEmpty);
      expect((told, ch.inputs.length), (0, 0));
    });

    test(
      'menjadi Produksi: shell masih diizinkan tabel, tetap terbuka',
      () async {
        final (s, ch) = await open();
        level = ProtectionLevel.production;
        access.refresh();
        expect(s.inputLocked.value, isFalse);
        s.writeInput('a');
        await _until(() => ch.inputs.isNotEmpty, 'a');
        expect(confirms, 0);
      },
    );
  });

  group('tempelan terpotong', () {
    /// Tempelan yang sebagiannya sudah sampai, lalu dikunci dan dibuka lagi.
    Future<(ExecSession, FakeChannel, int)> cut({
      bool bracketed = false,
      bool unlock = true,
    }) async {
      final (s, ch) = await open();
      if (bracketed) {
        ch.out('\x1b[?2004h');
        await _until(() => s.terminal.bracketedPasteMode, 'mode');
      }
      s.terminal.paste('rm -rf /data/a ' * (128 * 1024));
      await _until(() => ch.inputs.isNotEmpty, 'potongan pertama');
      readOnly = true;
      access.refresh();
      expect(s.queuedInputBytes, 0);
      expect(s.inputCut.value, isTrue);
      if (unlock) {
        readOnly = false;
        access.refresh();
      }
      await _settle(150);
      return (s, ch, ch.inputBytes);
    }

    String since(FakeChannel ch, int n) => ch.input.substring(n);

    for (final bracketed in [false, true]) {
      final end = bracketed ? '\x1b[201~' : '';
      final what = bracketed ? 'berkurung' : 'biasa';

      test('$what: yang menjalankan ditahan dan tidak menyusul; baris tetap '
          'bisa disunting; Ctrl+C melepasnya', () async {
        final (s, ch, n) = await cut(bracketed: bracketed);
        expect(s.inputLocked.value, isFalse);
        expect(s.inputCut.value, isTrue);
        final tapped = <String>[];
        s.onUserInput = tapped.add;
        s.terminal.keyInput(TerminalKey.enter);
        for (final c in ['j', 'm', 'o', 'd', 'x']) {
          s.terminal.charInput(c.codeUnitAt(0), ctrl: true);
        }
        s.terminal
          ..textInput('\n')
          ..textInput('\x1b\r')
          ..paste('ls\n')
          ..paste('a\rb');
        s
          ..writeInput('\r')
          ..writeInput('ls\n');
        expect(s.queuedInputBytes, 0, reason: 'tidak diantrekan');
        await _settle();
        // Juga tidak ada yang dikirim atas kemauan app.
        expect(since(ch, n), '');
        expect(tapped, isEmpty);

        s.terminal
          ..textInput('k')
          ..keyInput(TerminalKey.backspace)
          ..keyInput(TerminalKey.arrowLeft)
          ..charInput('u'.codeUnitAt(0), ctrl: true)
          ..paste('lanjut');
        final kept = bracketed ? '\x1b[200~lanjut\x1b[201~' : 'lanjut';
        final edits = '${end}k\x7f\x1b[D\x15$kept';
        await _until(() => since(ch, n) == edits, 'suntingan');
        expect(s.inputCut.value, isTrue);

        s.terminal
          ..charInput('c'.codeUnitAt(0), ctrl: true)
          ..textInput('ls')
          ..keyInput(TerminalKey.enter);
        expect(s.inputCut.value, isFalse);
        await _until(() => since(ch, n) == '$edits\x03ls\r', 'perintah baru');
        expect(s.inputCut.value, isFalse);
        // Sudah selesai: penguncian berikutnya tidak memunculkannya lagi.
        readOnly = true;
        access.refresh();
        readOnly = false;
        access.refresh();
        expect(s.inputCut.value, isFalse);
      });

      test('$what: penutupnya mendahului Ctrl+C', () async {
        final (s, ch, n) = await cut(bracketed: bracketed);
        s.terminal.textInput('\x03');
        await _until(() => since(ch, n).endsWith('\x03'), 'ctrl+c');
        expect(since(ch, n), '$end\x03');
      });

      test('$what: dilepas pengguna tanpa Ctrl+C', () async {
        final (s, ch, n) = await cut(bracketed: bracketed);
        s.allowEnter();
        expect(s.inputCut.value, isFalse);
        await _settle();
        expect(since(ch, n), '', reason: 'melepas tidak mengirim apa pun');
        s.terminal.textInput('\r');
        await _until(() => since(ch, n).endsWith('\r'), 'enter');
        expect(since(ch, n), '$end\r');
      });
    }

    test('Ctrl+C yang terbuang oleh penguncian tidak melepas', () async {
      final (s, ch, n) = await cut();
      s.writeInput('\x03');
      expect(s.inputCut.value, isFalse);
      readOnly = true;
      access.refresh();
      readOnly = false;
      access.refresh();
      expect(s.inputCut.value, isTrue);
      s.writeInput('\r');
      await _settle();
      expect(since(ch, n), '');
    });

    test('Ctrl+C selagi terkunci tidak melepas', () async {
      final (s, ch, n) = await cut(unlock: false);
      s.writeInput('\x03');
      readOnly = false;
      access.refresh();
      expect(s.inputCut.value, isTrue);
      s.writeInput('\r');
      await _settle();
      expect(since(ch, n), '');
    });

    test('tempelan yang memuat Ctrl+C bukan Ctrl+C', () async {
      final (s, _, _) = await cut();
      s.writeInput('a\x03b');
      await _settle();
      expect(s.inputCut.value, isTrue);
    });

    test('Ctrl+\\ di tengah tempelan: baris di prompt tetap ada', () async {
      final (s, ch) = await open();
      s.terminal.paste('x' * (1024 * 1024));
      await _until(() => ch.inputs.isNotEmpty, 'berjalan');
      s.terminal.textInput('\x1c');
      expect(s.inputCut.value, isTrue);
      s.terminal.textInput('\r');
      await _until(() => ch.inputs.last.last == 0x1c, 'sinyal');
      await _settle();
      expect(ch.input, endsWith('x\x1c'));
    });

    test('Ctrl+C di tengah tempelan: tidak ada yang ditahan', () async {
      final (s, ch) = await open();
      final seen = <bool>[];
      s.inputCut.addListener(() => seen.add(s.inputCut.value));
      s.terminal.paste('x' * (1024 * 1024));
      await _until(() => ch.inputs.isNotEmpty, 'berjalan');
      s.terminal
        ..textInput('\x03')
        ..textInput('\r');
      await _until(() => ch.input.endsWith('\x03\r'), 'enter');
      expect(seen, isEmpty);
    });

    test('tidak ada yang terpotong, atau belum terkirim: tidak ditahan',
        () async {
      final (s, ch) = await open();
      Future<void> relock() async {
        readOnly = true;
        access.refresh();
        readOnly = false;
        access.refresh();
        expect(s.inputCut.value, isFalse);
      }

      await relock();
      s.terminal.paste('utuh');
      await _until(() => ch.input == 'utuh', 'utuh');
      await relock();
      // Belum sepotong pun diserahkan ke kanal.
      s.terminal.paste('x' * (1024 * 1024));
      await relock();
      s.writeInput('\r');
      await _until(() => ch.input.endsWith('\r'), 'enter');
      expect(ch.input, 'utuh\r');
    });
  });

  group('berakhir', () {
    test('kode keluar 0 dan bukan 0 dari kanal 3', () async {
      var (s, ch) = await open();
      ch
        ..out('dadah')
        ..status({'status': 'Success'});
      await ch.close();
      var e = await end(s);
      expect((e.exitCode, e.reason, e.noShell), (0, null, false));
      expect(screen(s), contains('dadah'));

      (s, ch) = await open();
      ch.status(_exit(3));
      await ch.close();
      e = await end(s);
      expect((e.exitCode, e.reason, e.noShell), (3, null, false));
    });

    test('status datang tetapi server tidak menutup: tetap berakhir', () async {
      final (s, ch) = await open();
      ch.status(_exit(7));
      expect((await end(s)).exitCode, 7);
      await _until(() => ch.closed, 'soket tertutup');
    });

    for (final m in [
      'error executing command in container: failed to exec in container: '
          'failed to start exec "abc": OCI runtime exec failed: exec failed: '
          'unable to start container process: exec: "/bin/sh": stat /bin/sh: '
          'no such file or directory: unknown',
      'error executing command in container: executable file `/bin/sh` not '
          'found: No such file or directory',
      'exec: "/bin/sh": executable file not found in \$PATH: unknown',
    ]) {
      test('tanpa shell: ${m.substring(m.length - 40)}', () async {
        final (s, ch) = await open();
        ch
          ..send(1, const [])
          ..status(_internal(m));
        await ch.close();
        final e = await end(s);
        expect(e.noShell, isTrue);
        expect(e.exitCode, isNull);
        expect(e.reason, contains('tidak punya shell'));
        expect(e.reason, contains('"app"'));
      });
    }

    test(
      'keluar 127 sebelum ada masukan = tanpa shell; sesudahnya bukan',
      () async {
        var (s, ch) = await open();
        ch.status(_exit(127));
        expect((await end(s)).noShell, isTrue);
        (s, ch) = await open();
        s.writeInput('salahketik\rexit\r');
        await _until(() => ch.inputs.isNotEmpty, 'masukan');
        ch.status(_exit(127));
        final e = await end(s);
        expect((e.exitCode, e.noShell, e.reason), (127, false, null));
      },
    );

    test('container belum berjalan', () async {
      final (s, ch) = await open();
      ch.status(
        _internal('unable to upgrade connection: container not found ("app")'),
      );
      await ch.close();
      final e = await end(s);
      expect(e.noShell, isFalse);
      expect(e.reason, contains('belum berjalan'));
    });

    test('keluaran yang mirip galat tidak dianggap tanpa shell', () async {
      final (s, ch) = await open();
      ch
        ..out('exec: "/bin/sh": no such file or directory $_secret')
        ..status(_internal('runtime mati'));
      await ch.close();
      final e = await end(s);
      expect(e.noShell, isFalse);
      expect(e.reason, contains('runtime mati'));
      expect(e.reason, isNot(contains(_secret)));
    });

    test(
      'status yang tidak terbaca: ada alasan, isinya tidak dikutip',
      () async {
        final (s, ch) = await open();
        ch.send(3, utf8.encode('{$_secret'));
        await ch.close();
        final e = await end(s);
        expect(e.exitCode, isNull);
        expect(e.reason, isNotNull);
        expect(e.reason, isNot(contains(_secret)));
      },
    );

    test('koneksi putus: alasan, satu laporan, tidak membuka lagi', () async {
      final (s, ch) = await open();
      var reports = 0;
      s.ended.addListener(() => reports++);
      ch
        ..out('baris terakhir')
        ..destroy();
      final e = await end(s);
      expect(e.exitCode, isNull);
      expect(e.reason, contains('terputus'));
      s
        ..writeInput('x')
        ..terminal.resize(50, 20);
      await _settle(300);
      expect(api.channels, hasLength(1));
      expect(reports, 1);
    });

    test('ditutup rapi tanpa status: ada alasan', () async {
      final (s, ch) = await open();
      await ch.close();
      final e = await end(s);
      expect(e.exitCode, isNull);
      expect(e.reason, contains('tanpa'));
    });

    test('klien ditutup (tab atau sesi berganti)', () async {
      final (s, _) = await open();
      client.close();
      expect((await end(s)).reason, isNotNull);
    });
  });

  group('dispose', () {
    test('menutup soket, sewa, dan pendengar', () async {
      final (s, ch) = await open();
      sessions.remove(s);
      s
        ..dispose()
        ..dispose()
        ..writeInput('x');
      s.terminal
        ..textInput('x')
        ..resize(40, 10);
      // ignore: invalid_use_of_protected_member
      expect(access.hasListeners, isFalse);
      await _until(() => ch.closed, 'soket tertutup');
      expect(ch.inputs, isEmpty);
    });

    test('langsung walau proses tidak membaca masukan', () async {
      final (s, ch) = await open();
      ch.pauseReading();
      s.terminal.paste('x' * (20 * 1024 * 1024));
      await _settle(300);
      sessions.remove(s);
      s.dispose();
      expect(s.queuedInputBytes, 0);
      ch.resumeReading();
      await _until(() => ch.closed, 'soket tertutup');
      expect(ch.inputBytes, lessThan(19 * 1024 * 1024));
    });

    test('saat masih menyambung: perintahnya tidak pernah dikirim', () async {
      final gate = Completer<void>();
      final s = await create(
        c: newClient(
          dial: (h, p) async {
            await gate.future;
            return Socket.connect(h, p);
          },
        ),
      );
      s
        ..start()
        ..terminal.resize(80, 24);
      await _settle(50);
      sessions.remove(s);
      s.dispose();
      gate.complete();
      await _settle(300);
      expect(api.requestCount(''), 0);
      expect(api.channels, isEmpty);
    });

    test('tepat setelah permintaan terkirim: kanalnya ikut ditutup', () async {
      final s = await create();
      sessions.remove(s);
      // Server sudah menjawab 101, klien belum membacanya.
      api.onChannel = (_) => s.dispose();
      s
        ..start()
        ..terminal.resize(80, 24);
      await _until(() => api.channels.isNotEmpty, 'permintaan');
      await _until(() => api.channels.single.closed, 'soket tertutup');
      expect(api.channels.single.inputs, isEmpty);
    });

    test('selagi keluaran masih banyak', () async {
      final (s, ch) = await open();
      for (var i = 0; i < 100; i++) {
        ch.send(1, List.filled(32 * 1024, 65));
      }
      await _until(() => s.outputBacklog > 0, 'keluaran');
      sessions.remove(s);
      s.dispose();
      final height = s.terminal.buffer.height;
      await _until(() => ch.closed, 'soket tertutup');
      expect(s.terminal.buffer.height, height);
      expect(s.outputBacklog, 0);
    });
  });
}
