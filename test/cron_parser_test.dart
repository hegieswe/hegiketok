import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/cron/cron_service.dart';

void main() {
  group('parseCron', () {
    test('parse job + env + komentar + job nonaktif', () {
      const out = '''
SHELL=/bin/bash
PATH=/usr/bin:/bin
# Ini komentar biasa
*/5 * * * * /usr/bin/backup.sh
0 2 * * * /usr/bin/cleanup
# 30 4 * * * /usr/bin/disabled.sh
@reboot /opt/startup.sh
''';
      final snap = parseCron(out);
      expect(snap.error, isNull);
      expect(snap.lines, hasLength(7)); // env + komentar dipertahankan
      expect(snap.jobs, hasLength(4));

      final first = snap.jobs.first;
      expect(first.schedule, '*/5 * * * *');
      expect(first.command, '/usr/bin/backup.sh');
      expect(first.enabled, isTrue);

      final disabled = snap.jobs.firstWhere((j) => !j.enabled);
      expect(disabled.command, '/usr/bin/disabled.sh');
      expect(disabled.lineIndex, 5);

      expect(snap.jobs.any((j) => j.schedule == '@reboot'), isTrue);
    });

    test('tidak ada crontab → kosong tanpa error', () {
      final snap = parseCron('no crontab for nexus\n');
      expect(snap.jobs, isEmpty);
      expect(snap.lines, isEmpty);
      expect(snap.error, isNull);
    });

    test('akses ditolak → error', () {
      final snap = parseCron('crontab: you are not allowed to use this program\n');
      expect(snap.error, isNotNull);
    });
  });

  group('splitCronLine', () {
    test('special @reboot', () {
      expect(splitCronLine('@reboot /opt/x'), ['@reboot', '/opt/x']);
    });
    test('5 kolom', () {
      expect(splitCronLine('*/5 * * * * echo hi'), ['*/5 * * * *', 'echo hi']);
    });
    test('tidak valid', () {
      expect(splitCronLine('cuma teks biasa'), isNull);
    });
  });

  group('describeCron', () {
    test('pola umum', () {
      expect(describeCron('* * * * *'), 'Tiap menit');
      expect(describeCron('*/5 * * * *'), 'Tiap 5 menit');
      expect(describeCron('0 * * * *'), 'Tiap jam pada menit ke-0');
      expect(describeCron('0 2 * * *'), 'Tiap hari pukul 02:00');
      expect(describeCron('@reboot'), 'Saat server boot');
    });

    test('tiap N jam', () {
      expect(describeCron('0 */6 * * *'), 'Tiap 6 jam');
      expect(describeCron('15 */2 * * *'), 'Tiap 2 jam pada menit ke-15');
    });

    test('mingguan: satu hari, rentang, daftar, nama hari', () {
      expect(describeCron('0 4 * * 0'), 'Tiap Minggu pukul 04:00');
      expect(describeCron('0 4 * * 7'), 'Tiap Minggu pukul 04:00');
      expect(describeCron('30 8 * * 1-5'), 'Tiap Senin–Jumat pukul 08:30');
      expect(describeCron('0 9 * * 1,3,5'),
          'Tiap Senin, Rabu & Jumat pukul 09:00');
      expect(describeCron('0 9 * * 6,0'), 'Tiap Sabtu & Minggu pukul 09:00');
      expect(describeCron('5 23 * * FRI'), 'Tiap Jumat pukul 23:05');
      expect(describeCron('0 7 * * mon-fri'), 'Tiap Senin–Jumat pukul 07:00');
    });

    test('bulanan & tahunan', () {
      expect(describeCron('0 3 1 * *'), 'Tiap tanggal 1 pukul 03:00');
      expect(describeCron('0 0 17 8 *'), 'Tiap 17 Agustus pukul 00:00');
      expect(describeCron('0 6 1 jan *'), 'Tiap 1 Januari pukul 06:00');
    });

    test('jadwal yang tidak dikenali dikembalikan apa adanya', () {
      for (final s in [
        '0 4 * * 9', // hari di luar jangkauan
        '0 4 1 * 1', // tanggal DAN hari sekaligus
        '0 4 1-5 * *', // rentang tanggal
        '0 9-17 * * *', // rentang jam
        '*/5 2 * * *',
        '0 4 1 13 *', // bulan di luar jangkauan
        'bukan cron',
        '1 2 3',
      ]) {
        expect(describeCron(s), s, reason: s);
      }
    });

    test('spasi berlebih diabaikan', () {
      expect(describeCron('  0   2  *  *  * '), 'Tiap hari pukul 02:00');
    });
  });
}
