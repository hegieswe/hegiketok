// Membaca dan menulis crontab dengan shell sungguhan dan `crontab` TIRUAN.
// PATH skripnya hanya folder sementara berisi alat yang disebut di sini, jadi
// crontab asli mesin ini tidak pernah terpanggil.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/cron/cron_controller.dart';
import 'package:nexus_term/src/features/cron/cron_service.dart';
import 'package:nexus_term/src/models/ssh_credentials.dart';

const _tools = ['cat', 'dd', 'wc', 'mktemp', 'mkdir', 'rm'];

/// `crontab` tiruan: menyimpan ke berkas $SPOOL, mencatat pemasangan.
const _fakeCrontab = r'''#!/bin/sh
[ -f "$SPOOL.fail" ] && { /bin/cat "$SPOOL.fail" >&2; exit 1; }
case "$1" in
  -l) [ -f "$SPOOL" ] || { echo "${NONE:-no crontab for hegi}" >&2; exit 1; }
      /bin/cat "$SPOOL";;
  -) /bin/cat >"$SPOOL.new"
     echo x >>"$SPOOL.log"
     if /usr/bin/grep -q TOLAK "$SPOOL.new"; then
       echo 'errors in crontab file, can not install.' >&2; exit 1
     fi
     /bin/mv "$SPOOL.new" "$SPOOL"
     echo 'crontab: installing new crontab';;
  *) exit 64;;
esac
''';

class _Server {
  _Server() {
    for (final t in _tools) {
      addTool(t);
    }
    File('${bin.path}/crontab').writeAsStringSync(_fakeCrontab);
    Process.runSync('/bin/chmod', ['755', '${bin.path}/crontab']);
  }

  final root = Directory.systemTemp.createTempSync('hegi-cron-test');
  late final bin = Directory('${root.path}/bin')..createSync();
  late final tmp = Directory('${root.path}/tmp')..createSync();
  late final spool = File('${root.path}/spool');
  final env = <String, String>{};
  String login = '/bin/sh';
  String sh = '/bin/sh';

  /// Teks yang dicetak shell login sebelum perintahnya (mis. dari .bashrc).
  String noise = '';

  /// Dijalankan tepat sebelum tiap perintah.
  void Function(String command)? before;

  void addTool(String name) {
    final real = ['/bin/$name', '/usr/bin/$name']
        .firstWhere((p) => File(p).existsSync());
    Link('${bin.path}/$name').createSync(real);
  }

  void removeTool(String name) => File('${bin.path}/$name').deleteSync();

  void replaceTool(String name, String script) {
    removeTool(name);
    File('${bin.path}/$name').writeAsStringSync('#!/bin/sh\n$script\n');
    Process.runSync('/bin/chmod', ['755', '${bin.path}/$name']);
  }

  int get installs {
    final log = File('${spool.path}.log');
    return log.existsSync() ? log.readAsLinesSync().length : 0;
  }

  Future<CronOutput> exec(String command, List<int> input) async {
    before?.call(command);
    if (!Link('${bin.path}/sh').existsSync()) {
      Link('${bin.path}/sh').createSync(sh);
    }
    final p = await Process.start(
      login,
      [if (login.endsWith('csh')) '-f', '-c', '$noise$command'],
      environment: {
        'PATH': bin.path,
        'TMPDIR': tmp.path,
        'SPOOL': spool.path,
        ...env,
      },
      includeParentEnvironment: false,
    );
    final out = p.stdout.toList(), err = p.stderr.toList();
    p.stdin.add(input);
    await p.stdin.close().catchError((_) {});
    return (
      stdout: [for (final c in await out) ...c],
      stderr: [for (final c in await err) ...c],
    );
  }

  Future<CronController> open() async {
    final c = CronController(
      const SshCredentials(host: 'contoh', username: 'hegi'),
      exec: exec,
    );
    await c.refresh();
    return c;
  }
}

void main() {
  late _Server server;
  setUp(() => server = _Server());
  tearDown(() => server.root.deleteSync(recursive: true));

  String stored() => utf8.decode(server.spool.readAsBytesSync());

  // Isi yang mudah rusak: komentar berisi pesan kesalahan, env, %, non-ASCII,
  // kutip, garis miring terbalik, baris kosong di tengah dan di ujung.
  const tricky = '# skip: no crontab for them\n'
      'MAILTO="ops@example.com"\n'
      '\n'
      '0  1 * * *\t/usr/bin/backup  "a b" \'c\' \\n \$HOME `id` !x \n'
      '5 1 * * * date +\\%F | grep -v "permission denied"\n'
      '# 6 1 * * * echo "cadangan à é — 日本"\n'
      '\n\n';

  group('menulis', () {
    for (final (login, sh) in [
      ('/bin/sh', '/bin/sh'),
      ('/bin/bash', '/bin/dash'),
      ('/bin/zsh', '/bin/ksh'),
      ('/bin/tcsh', '/bin/dash'),
      ('/bin/csh', '/bin/bash'),
    ].where((s) => File(s.$1).existsSync() && File(s.$2).existsSync())) {
      test('menambah tidak mengubah byte lain (login $login, sh $sh)',
          () async {
        server
          ..login = login
          ..sh = sh
          ..spool.writeAsStringSync(tricky);
        final c = await server.open();
        expect(c.snapshot!.error, isNull);
        expect(c.jobs.map((j) => j.enabled), [true, true, false]);

        expect(await c.addJob('@daily', 'echo "50\\%" é'), isNull);

        expect(stored(), '$tricky@daily echo "50\\%" é\n');
        expect(c.jobs, hasLength(4));
        expect(server.tmp.listSync(), isEmpty);
      });
    }

    test('nonaktif lalu aktif lagi mengembalikan byte yang sama', () async {
      server.spool.writeAsStringSync(tricky);
      final c = await server.open();
      expect(await c.toggleJob(c.jobs.first), isNull);
      expect(stored(), tricky.replaceFirst('0  1', '# 0  1'));
      expect(await c.toggleJob(c.jobs.first), isNull);
      expect(stored(), tricky);
    });

    test('mengubah jadwal saja tidak menyentuh perintahnya', () async {
      server.spool.writeAsStringSync(tricky);
      final c = await server.open();
      final job = c.jobs.first;
      expect(await c.updateJob(job, '9 9 * * *', job.command), isNull);
      expect(stored(), tricky.replaceFirst('0  1 * * *', '9 9 * * *'));
    });

    test('CRLF, byte bukan UTF-8, dan akhir tanpa baris baru', () async {
      final before = [
        ...utf8.encode('A=1\r\n0 1 * * * satu\r\n'),
        ...latin1.encode('0 2 * * * café \n'),
        ...utf8.encode('0 3 * * * tiga'),
      ];
      server.spool.writeAsBytesSync(before);
      final c = await server.open();
      expect(c.jobs, hasLength(3));
      expect(c.jobs.first.command, 'satu');

      expect(await c.updateJob(c.jobs.first, '0 1 * * *', 'uno'), isNull);
      expect(latin1.decode(server.spool.readAsBytesSync()),
          latin1.decode(before).replaceFirst('satu', 'uno'));

      // Mengubah perintah yang tidak terbaca utuh ditolak, jadwalnya boleh.
      final odd = c.jobs[1];
      expect(await c.updateJob(odd, '0 2 * * *', '${odd.command}x'),
          contains('UTF-8'));
      expect(await c.updateJob(odd, '7 2 * * *', odd.command), isNull);
      expect(await c.addJob('@daily', 'x'), isNull);
      expect(
          latin1.decode(server.spool.readAsBytesSync()),
          '${latin1.decode(before).replaceFirst('satu', 'uno').replaceFirst('0 2 *', '7 2 *')}'
          '\n@daily x\n');
    });

    test('crontab yang belum ada, juga pada BusyBox', () async {
      for (final none in [
        'no crontab for hegi',
        "crontab: can't open 'hegi': No such file or directory",
      ]) {
        server.env['NONE'] = none;
        if (server.spool.existsSync()) server.spool.deleteSync();
        final c = await server.open();
        expect(c.snapshot!.error, isNull, reason: none);
        expect(c.jobs, isEmpty, reason: none);
        expect(await c.addJob('@daily', 'x'), isNull, reason: none);
        expect(stored(), '@daily x\n');
      }
    });

    test('job terakhir boleh dihapus', () async {
      server.spool.writeAsStringSync('@daily x\n');
      final c = await server.open();
      expect(await c.deleteJob(c.jobs.single), isNull);
      expect(stored(), '');
      expect(await c.addJob('@hourly', 'y'), isNull);
      expect(stored(), '@hourly y\n');
    });

    test('crontab besar', () async {
      final big = [for (var i = 0; i < 6000; i++) '${i % 60} 1 * * * kerja $i\n']
          .join();
      server.spool.writeAsStringSync(big);
      final c = await server.open();
      expect(await c.deleteJob(c.jobs[3000]), isNull);
      expect(stored(), big.replaceFirst('0 1 * * * kerja 3000\n', ''));
    });
  });

  group('tidak menulis apa pun', () {
    Future<void> refused(CronController c, Matcher message,
        {String? keeps}) async {
      final before = server.spool.existsSync() ? stored() : null;
      expect(await c.addJob('@daily', 'baru'), message);
      expect(server.installs, 0);
      expect(server.spool.existsSync() ? stored() : null, keeps ?? before);
      expect(server.tmp.listSync(), isEmpty);
    }

    test('bila crontab berubah sejak terakhir dimuat', () async {
      server.spool.writeAsStringSync('0 1 * * * a\n');
      final c = await server.open();
      final stale = c.jobs.single;
      server.spool.writeAsStringSync('0 2 * * * b\n'); // sama panjang
      await refused(c, contains('Muat ulang'));
      // Daftarnya sudah dimuat ulang; job lama dari dialog tidak menimpa
      // baris baru yang kebetulan di tempat yang sama.
      expect(c.jobs.single.command, 'b');
      expect(await c.updateJob(stale, '@daily', 'a'), contains('Muat ulang'));
      expect(stored(), '0 2 * * * b\n');
      expect(await c.addJob('@daily', 'x'), isNull);
    });

    test('bila crontab baru dibuat, atau dihapus, di tempat lain', () async {
      final c = await server.open();
      server.spool.writeAsStringSync('0 1 * * * a\n');
      await refused(c, contains('Muat ulang'));
      server.spool.deleteSync();
      await refused(c, contains('Muat ulang'));
    });

    for (final tool in ['cat', 'dd', 'wc']) {
      test('bila $tool tidak ada, gagal, atau menghasilkan kosong', () async {
        server.spool.writeAsStringSync(tricky);
        final c = await server.open();
        server.replaceTool(tool, 'exit 0');
        await refused(c, isNotNull);
        await c.refresh();
        server.replaceTool(tool, 'exit 1');
        await refused(c, isNotNull);
        server.removeTool(tool);
        await refused(c, isNotNull);
      });
    }

    test('bila sambungan putus di tengah pengiriman', () async {
      server.spool.writeAsStringSync(tricky);
      final known = parseCron(server.spool.readAsBytesSync()).raw;
      final err = await writeCron(
          (cmd, input) => server.exec(cmd, input.sublist(0, input.length - 4)),
          previous: known,
          next: [...known, ...utf8.encode('@daily x\n')]);
      expect(err, contains('tidak sampai utuh'));
      expect(server.installs, 0);
      expect(stored(), tricky);
    });

    test('bila crontab -l menyamarkan CRLF (Debian, Ubuntu)', () async {
      server.spool.writeAsStringSync('A=1\\r\n0 1 * * * a\\r\n');
      await refused(await server.open(), contains('CRLF'));
      // Di tengah perintah, \\r hanyalah teks.
      server.spool.writeAsStringSync('0 1 * * * printf "a\\r\\n"\n');
      expect(await (await server.open()).addJob('@daily', 'x'), isNull);
    });

    test('bila crontab -l gagal dengan alasan yang tidak dikenal', () async {
      server.spool.writeAsStringSync(tricky);
      final c = await server.open();
      File('${server.spool.path}.fail').writeAsStringSync('disk rusak\n');
      await refused(c, contains('disk rusak'));
      expect(c.snapshot!.error, contains('disk rusak'));
      await refused(c, contains('Muat ulang'));
    });
  });

  test('mktemp tidak ada: folder sementara sendiri, tetap dibersihkan',
      () async {
    server
      ..spool.writeAsStringSync(tricky)
      ..removeTool('mktemp');
    final c = await server.open();
    expect(await c.addJob('@daily', 'x'), isNull);
    expect(stored(), '$tricky@daily x\n');
    expect(server.tmp.listSync(), isEmpty);
  });

  test('folder dan berkas sementara hanya bisa dibuka pemiliknya', () async {
    server.spool.writeAsStringSync(tricky);
    final c = await server.open();
    server.removeTool('wc');
    File('${server.bin.path}/wc').writeAsStringSync('#!/bin/sh\n'
        '/bin/ls -lR "\$TMPDIR" >>"\$SPOOL.modes"\nexec /usr/bin/wc "\$@"\n');
    Process.runSync('/bin/chmod', ['755', '${server.bin.path}/wc']);
    expect(await c.addJob('@daily', 'x'), isNull);
    final modes = File('${server.spool.path}.modes').readAsLinesSync();
    final entries = modes.where((l) => RegExp(r'^[d-][rwx-]{9}').hasMatch(l));
    expect(entries, isNotEmpty);
    for (final l in entries) {
      expect(l, matches(RegExp(r'^(drwx------|-rw-------)')));
    }
  });

  test('crontab yang ditolak server: pesannya tampil, isi lama tetap',
      () async {
    server.spool.writeAsStringSync(tricky);
    final c = await server.open();
    expect(await c.addJob('@daily', 'TOLAK'),
        contains('errors in crontab file'));
    expect(stored(), tricky);
  });

  test('teks dari berkas awal shell server tidak ikut terbaca', () async {
    server
      ..noise = 'echo "0 0 * * * selamat datang"; echo awas >&2; '
      ..spool.writeAsStringSync(tricky);
    final c = await server.open();
    expect(c.jobs, hasLength(3));
    expect(await c.addJob('@daily', 'x'), isNull);
    expect(stored(), '$tricky@daily x\n');
  });

  test('crontab tidak terpasang di server', () async {
    server.removeTool('crontab');
    final c = await server.open();
    expect(c.snapshot!.error, contains('tidak tersedia'));
  });
}
