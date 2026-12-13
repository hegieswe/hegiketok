// Membaca dan menulis crontab dengan shell sungguhan dan `crontab` TIRUAN.
// PATH skripnya hanya folder sementara berisi alat yang disebut di sini, jadi
// crontab asli mesin ini tidak pernah terpanggil.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/cron/cron_controller.dart';
import 'package:nexus_term/src/features/cron/cron_models.dart';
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
      expect(await c.updateJob(stale, '@daily', 'a'),
          contains('tidak ada yang ditulis'));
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
      expect(err?.message, contains('tidak sampai utuh'));
      expect(err?.oldText, isNull);
      expect(server.installs, 0);
      expect(stored(), tricky);
    });

    test('bila crontab -l menyamarkan CRLF (Debian, Ubuntu)', () async {
      server.spool.writeAsStringSync('A=1\\r\n0 1 * * * a\\r\n');
      await refused(await server.open(), 
          allOf(contains('tampaknya'), contains('CRLF')));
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

  group('dibaca kembali sesudah memasang', () {
    const before = '0 1 * * * a\n0 2 * * * b\n';

    /// `crontab -` yang selalu memberi status 0. [install] menerima berkasnya
    /// di \$new; `crontab -l` memakai [list].
    Future<CronController> open(String install,
        {String list = r'/bin/cat "$SPOOL"', String text = before}) async {
      server.spool.writeAsStringSync(text);
      server.replaceTool('crontab', '''
if [ "\$1" = -l ]; then
  if [ -f "\$SPOOL" ]; then $list; exit 0; fi
  echo "no crontab for hegi" >&2; exit 1
fi
new="\$SPOOL.new"; /bin/cat >"\$new"; echo x >>"\$SPOOL.log"
$install
exit 0''');
      return server.open();
    }

    const good = r'/bin/mv "$new" "$SPOOL"';
    const full = r'/usr/bin/head -c 15 "$new" >"$SPOOL"; '
        r'echo "crontab: write error: No space left on device"';
    const once = '[ \$(/usr/bin/wc -l <"\$SPOOL.log") -gt 1 ]';

    test('tidak bisa membuat berkasnya: dikatakan, yang lama utuh', () async {
      final c = await open(
          '''echo "crontab: can't create 'hegi.new': Permission denied" >&2''');
      expect(
          await c.addJob('@daily', 'x'),
          allOf(contains('tidak menyimpan'), contains('masih utuh'),
              contains("can't create")));
      expect(stored(), before);
      expect(server.installs, 1, reason: 'tidak perlu dikembalikan');
      expect(c.oldTexts, isEmpty);
      expect(c.jobs, hasLength(2));
    });

    test('terpotong: yang lama dikembalikan sekali', () async {
      final c = await open('if ${once.replaceAll(r'\$', r'$')}; '
          'then $good; else $full; fi');
      expect(
          await c.addJob('@daily', 'x'),
          allOf(contains('crontab lama dikembalikan'),
              contains('No space left')));
      expect(stored(), before);
      expect(server.installs, 2);
      expect(c.oldTexts, isEmpty);
      expect(server.tmp.listSync(), isEmpty);
    });

    test('terpotong dan gagal dikembalikan: dikatakan, yang lama disimpan app',
        () async {
      final c = await open(full);
      expect(
          await c.addJob('@daily', 'x'),
          allOf(contains('Periksa sekarang juga'), contains('No space left')));
      expect(server.installs, 2);
      expect(c.oldTexts.single.text, before);
      // Kegagalan berikutnya tidak menggantikan salinan yang masih utuh.
      expect(await c.addJob('@daily', 'x'), isNotNull);
      expect(c.oldTexts.single.text, before);
      expect(c.uncertain, isTrue);
      c.dropOldTexts();
      expect(c.oldTexts, isEmpty);
    });

    test('kosong sesudah memasang: yang lama dikembalikan', () async {
      final c = await open('if ${once.replaceAll(r'\$', r'$')}; '
          r'then /bin/mv "$new" "$SPOOL"; else : >"$SPOOL"; fi');
      expect(await c.addJob('@daily', 'x'), contains('dikembalikan'));
      expect(stored(), before);
    });

    const header = r'echo "# DO NOT EDIT THIS FILE - edit the master."; '
        r'echo "# (- installed on Sun Dec 13 07:00:00 2026)"; '
        r'/bin/cat "$SPOOL"';
    for (final bytes in [15, 60, 110]) {
      test('terpotong di $bytes byte, dengan kepala vixie-cron', () async {
        final c = await open(
            'if ${once.replaceAll(r'\$', r'$')}; then $good; '
            'else /usr/bin/head -c $bytes "\$new" >"\$SPOOL"; fi',
            list: header);
        expect(await c.addJob('@daily', 'x'), contains('dikembalikan'));
        expect(server.installs, 2);
        expect(stored(), endsWith(before));
        expect(stored(), isNot(contains('@daily')));
      });
    }

    for (final (name, other) in [
      ('baris tambahan', '$before@daily x\n0 9 * * * orang lain\n'),
      ('tanpa job kita', '${before}0 9 * * * orang lain\n'),
      ('baris terakhir dipendekkan', '$before@daily kerja\n'),
    ]) {
      test('simpanan orang lain sesudah simpanan kita tetap utuh: $name',
          () async {
        final c = await open(good + r'; /bin/cat "$SPOOL.lain" >"$SPOOL"');
        File('${server.spool.path}.lain').writeAsStringSync(other);
        expect(
            await c.addJob('@daily', name.contains('pendek') ? 'kerja y' : 'x'),
            allOf(contains('belum pasti'), contains('orang lain'),
                isNot(contains('rusak')), contains('crontab -l')));
        expect(stored(), other);
        expect(server.installs, 1);
        expect(c.oldTexts.single.text, before);
        expect(c.snapshot!.raw, utf8.encode(other), reason: 'dimuat ulang');
      });
    }

    test('orang lain menyimpan selagi job terakhir dihapus', () async {
      final c = await open(
          '$good; echo "0 9 * * * orang lain" >"\$SPOOL"', text: '@daily x\n');
      expect(await c.deleteJob(c.jobs.single), contains('belum pasti'));
      expect(stored(), '0 9 * * * orang lain\n');
      expect(server.installs, 1);
    });

    test('kepala yang tidak dikenal: tidak ada tulisan kedua', () async {
      final c = await open(good,
          list: r'echo "# Crontab milik hegi"; /bin/cat "$SPOOL"');
      expect(await c.addJob('@daily', 'x'), contains('belum pasti'));
      expect(server.installs, 1);
      expect(stored(), endsWith('$before@daily x\n'));
      expect(c.oldTexts, hasLength(1));
    });

    test('simpanan yang berhasil sesudah itu: tidak lagi disebut belum pasti, '
        'dan kegagalan berikutnya menyimpan isi dari sebelumnya', () async {
      final c = await open(
          r'if [ -f "$SPOOL.lain" ]; then /bin/cat "$SPOOL.lain" >"$SPOOL"; '
          'else $good; fi');
      final other = File('${server.spool.path}.lain')
        ..writeAsStringSync('0 9 * * * lain\n');
      expect(await c.addJob('@daily', 'x'), isNotNull);
      expect(c.uncertain, isTrue);

      other.deleteSync();
      expect(await c.addJob('@daily', 'y'), isNull);
      expect(c.uncertain, isFalse);
      expect(c.oldTexts.single.text, before, reason: 'belum sempat disalin');

      final kept = stored();
      other.writeAsStringSync('0 8 * * * lain lagi\n');
      expect(await c.addJob('@daily', 'z'), isNotNull);
      expect(c.uncertain, isTrue);
      expect(c.oldTexts.map((o) => o.text), [before, kept]);
    });

    test('pemasangan pertama yang terpotong kembali ke kosong', () async {
      final c = await open(
          'if ${once.replaceAll(r'\$', r'$')}; then $good; '
          r'else /usr/bin/head -c 4 "$new" >"$SPOOL"; fi',
          text: '');
      server.spool.deleteSync();
      await c.refresh();
      expect(await c.addJob('@daily', 'x'), contains('dikembalikan'));
      expect(stored(), '');
    });

    test('tidak bisa dibaca kembali: belum pasti, yang lama disimpan app',
        () async {
      final c = await open('$good; echo "rusak" >"\$SPOOL.bad"',
          list: r'if [ -f "$SPOOL.bad" ]; then echo rusak >&2; exit 1; fi; '
              r'/bin/cat "$SPOOL"');
      expect(await c.addJob('@daily', 'x'), contains('tidak bisa dipastikan'));
      expect(server.installs, 1);
      expect(c.oldTexts.single.text, before);
    });

    test('status gagal tetapi terpasang: dikatakan apa adanya', () async {
      final c = await open('$good; echo "cron tidak berjalan"; exit 1');
      expect(await c.addJob('@daily', 'x'),
          allOf(contains('tersimpan'), contains('cron tidak berjalan')));
      expect(stored(), '$before@daily x\n');
    });

    // Kepala vixie-cron sendiri terbaca sebagai job nonaktif.
    Iterable<CronJob> real(CronController c) =>
        c.jobs.where((j) => j.enabled || j.raw.startsWith(RegExp(r'# \d')));

    for (final (name, list) in [
      (
        'kepala vixie-cron',
        r'echo "# DO NOT EDIT THIS FILE - edit the master and reinstall."; '
            r'echo "# (- installed on Sun Dec 13 07:00:00 2026)"; '
            r'echo "# (Cron version V5.0 -- x)"; /bin/cat "$SPOOL"'
      ),
      (
        'tanpa baris baru di ujung',
        r'x=$(/bin/cat "$SPOOL"); printf %s "$x"',
      ),
      ('CR tampil sebagai dua huruf', r'/usr/bin/sed "s/$(printf "\r")/\\r/g" "$SPOOL"'),
    ]) {
      test('tampilan yang berbeda bukan kegagalan: $name', () async {
        final c = await open(good,
            list: list,
            text: name.startsWith('CR') ? '0 1 * * * a\rb\n' : before);
        for (final edit in [
          () => c.addJob('@daily', 'x'),
          () => c.toggleJob(real(c).first),
          () => c.deleteJob(real(c).last),
        ]) {
          final n = server.installs;
          expect(await edit(), isNull);
          expect(server.installs, n + 1, reason: 'tidak dikembalikan');
        }
        while (real(c).isNotEmpty) {
          expect(await c.deleteJob(real(c).last), isNull);
        }
      });
    }

    test('baris baru terakhir yang hilang adalah kegagalan', () async {
      final c = await open('if ${once.replaceAll(r'\$', r'$')}; then $good; '
          r'else x=$(/bin/cat "$new"); printf %s "$x" >"$SPOOL"; fi');
      expect(await c.addJob('@daily', 'x'), contains('dikembalikan'));
      expect(stored(), before);
    });

    test('job terakhir dihapus: kosong, atau crontab-nya hilang', () async {
      for (final install in [good, r'/bin/rm -f "$new" "$SPOOL"']) {
        final c = await open(install, text: '@daily x\n');
        expect(await c.deleteJob(c.jobs.single), isNull);
        expect(c.jobs, isEmpty);
      }
    });

    test('sambungan putus sesudah dikirim: belum pasti', () async {
      server.spool.writeAsStringSync(before);
      var cut = false;
      final c = CronController(
        const SshCredentials(host: 'contoh', username: 'hegi'),
        exec: (cmd, input) async {
          if (cut) throw const CronUnanswered();
          return server.exec(cmd, input);
        },
      );
      await c.refresh();
      cut = true;
      expect(await c.addJob('@daily', 'x'),
          allOf(contains('tidak bisa dipastikan'), contains('Muat ulang')));
      expect(c.oldTexts.single.text, before);
      expect(c.connectError, contains('terputus'));
      expect(c.snapshot, isNull, reason: 'daftar lama bukan keadaan sekarang');
    });
  });

  group('beberapa tulisan sekaligus', () {
    const three = '0 1 * * * a\n0 2 * * * b\n0 3 * * * c\n';

    test('dua job: keduanya tersimpan', () async {
      server.spool.writeAsStringSync(three);
      final c = await server.open();
      final [a, b, d] = c.jobs;
      expect(
          await Future.wait([
            c.toggleJob(a),
            c.deleteJob(b),
            c.refresh().then((_) => null),
            c.toggleJob(d), // barisnya bergeser oleh penghapusan
            c.addJob('@daily', 'x'),
          ]),
          everyElement(isNull));
      expect(stored(), '# 0 1 * * * a\n# 0 3 * * * c\n@daily x\n');
    });

    test('job yang sama ditekan dua kali: sekali saja', () async {
      server.spool.writeAsStringSync(three);
      final c = await server.open();
      final [a, b, _] = c.jobs;
      expect(
          await Future.wait([
            c.toggleJob(a), c.toggleJob(a), //
            c.deleteJob(b), c.deleteJob(b),
          ]),
          everyElement(isNull));
      expect(stored(), '# 0 1 * * * a\n0 3 * * * c\n');
      expect(server.installs, 2);
    });

    test('baris kembar yang bergeser tidak ditebak', () async {
      server.spool.writeAsStringSync('0 1 * * * a\n0 2 * * * b\n0 2 * * * b\n');
      final c = await server.open();
      final [a, _, last] = c.jobs;
      final r = await Future.wait([c.deleteJob(a), c.updateJob(last, '@daily', 'z')]);
      expect(r, [isNull, contains('tidak ada yang ditulis')]);
      expect(stored(), '0 2 * * * b\n0 2 * * * b\n');
    });

    test('tab ditutup: yang masih mengantre tidak dijalankan', () async {
      server.spool.writeAsStringSync(three);
      final c = await server.open();
      final first = c.toggleJob(c.jobs[0]), second = c.toggleJob(c.jobs[1]);
      await Future<void>.delayed(Duration.zero);
      c.dispose();
      await first;
      expect(await second, isNotNull);
      expect(stored(), '# $three');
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
