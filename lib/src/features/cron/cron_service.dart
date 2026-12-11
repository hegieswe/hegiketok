import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';

import 'cron_models.dart';

/// Ambil crontab pengguna dari server lewat [client].
Future<CronSnapshot> fetchCron(SSHClient client) async {
  final res = await client.run('crontab -l 2>&1');
  return parseCron(utf8.decode(res, allowMalformed: true));
}

/// Parser murni crontab (dapat diuji tanpa server).
CronSnapshot parseCron(String text) {
  final low = text.toLowerCase();
  if (low.contains('no crontab for')) {
    return const CronSnapshot(jobs: [], lines: []);
  }
  if (low.contains('not allowed') || low.contains('permission denied')) {
    return const CronSnapshot(
        jobs: [], lines: [], error: 'Akses crontab ditolak untuk user ini.');
  }
  if (low.contains('command not found')) {
    return const CronSnapshot(
        jobs: [], lines: [], error: 'cron tidak tersedia di server ini.');
  }

  final lines = const LineSplitter().convert(text);
  // Buang baris kosong di ujung agar tidak menumpuk saat ditulis ulang.
  while (lines.isNotEmpty && lines.last.trim().isEmpty) {
    lines.removeLast();
  }

  final jobs = <CronJob>[];
  for (var i = 0; i < lines.length; i++) {
    final job = _parseLine(lines[i], i);
    if (job != null) jobs.add(job);
  }
  return CronSnapshot(jobs: jobs, lines: lines);
}

final _special = RegExp(
    r'^(@(?:reboot|yearly|annually|monthly|weekly|daily|midnight|hourly))\s+(.+)$');
final _fiveField = RegExp(r'^(\S+\s+\S+\s+\S+\s+\S+\s+\S+)\s+(.+)$');
final _envAssign = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*\s*=');

/// Pecah sebuah baris jadwal menjadi [schedule, command], atau null.
List<String>? splitCronLine(String line) {
  final l = line.trim();
  if (l.isEmpty) return null;
  final sp = _special.firstMatch(l);
  if (sp != null) return [sp.group(1)!, sp.group(2)!.trim()];
  final m = _fiveField.firstMatch(l);
  if (m == null) return null;
  return [m.group(1)!.replaceAll(RegExp(r'\s+'), ' '), m.group(2)!.trim()];
}

CronJob? _parseLine(String line, int index) {
  var l = line.trim();
  if (l.isEmpty) return null;

  var enabled = true;
  if (l.startsWith('#')) {
    // Mungkin job yang di-disable (di-comment). Kupas tanda pagar.
    final body = l.replaceFirst(RegExp(r'^#+\s*'), '');
    if (splitCronLine(body) == null) return null; // komentar biasa
    l = body;
    enabled = false;
  }

  // Lewati variabel lingkungan (SHELL=…, PATH=…, MAILTO=…).
  if (_envAssign.hasMatch(l)) return null;

  final parts = splitCronLine(l);
  if (parts == null) return null;
  return CronJob(
    lineIndex: index,
    schedule: parts[0],
    command: parts[1],
    enabled: enabled,
    raw: line,
  );
}

/// Tulis ulang crontab dari [lines]. Memakai base64 agar aman dari masalah
/// kutip/escape shell. Mengembalikan pesan error, atau '' bila sukses.
Future<String> writeCron(SSHClient client, List<String> lines) async {
  final content = '${lines.join('\n')}\n';
  final b64 = base64.encode(utf8.encode(content));
  final res = await client.run('echo $b64 | base64 -d | crontab - 2>&1');
  final msg = utf8.decode(res, allowMalformed: true).trim();
  if (msg.isEmpty) return '';
  final low = msg.toLowerCase();
  if (low.contains('errors in crontab') || low.contains('error')) return msg;
  if (low.contains('not allowed') || low.contains('permission')) {
    return 'Akses ditolak — tidak boleh mengubah crontab.';
  }
  return msg;
}

const _dayNames = [
  'Minggu',
  'Senin',
  'Selasa',
  'Rabu',
  'Kamis',
  'Jumat',
  'Sabtu',
];
const _dayAbbrev = {
  'sun': 0,
  'mon': 1,
  'tue': 2,
  'wed': 3,
  'thu': 4,
  'fri': 5,
  'sat': 6,
};
const _monthNames = [
  'Januari',
  'Februari',
  'Maret',
  'April',
  'Mei',
  'Juni',
  'Juli',
  'Agustus',
  'September',
  'Oktober',
  'November',
  'Desember',
];
const _monthAbbrev = [
  'jan',
  'feb',
  'mar',
  'apr',
  'may',
  'jun',
  'jul',
  'aug',
  'sep',
  'oct',
  'nov',
  'dec',
];

final _number = RegExp(r'^\d+$');

/// Indeks hari (0 = Minggu) dari sebuah token hari cron, atau null.
int? _dayIndex(String token) {
  final named = _dayAbbrev[token.toLowerCase()];
  if (named != null) return named;
  if (!_number.hasMatch(token)) return null;
  final n = int.parse(token);
  if (n < 0 || n > 7) return null;
  return n % 7; // 7 juga berarti Minggu
}

/// Nama hari untuk kolom hari-dalam-minggu: satu hari (`1`), rentang
/// (`1-5`), atau daftar (`1,3,5`). null bila tidak dikenali.
String? _describeDays(String dow) {
  if (dow.contains('-') && !dow.contains(',')) {
    final ends = dow.split('-');
    if (ends.length != 2) return null;
    final a = _dayIndex(ends[0]), b = _dayIndex(ends[1]);
    if (a == null || b == null) return null;
    return '${_dayNames[a]}–${_dayNames[b]}';
  }
  final days = <String>[];
  for (final part in dow.split(',')) {
    final d = _dayIndex(part);
    if (d == null) return null;
    days.add(_dayNames[d]);
  }
  if (days.isEmpty) return null;
  if (days.length == 1) return days.single;
  return '${days.sublist(0, days.length - 1).join(', ')} & ${days.last}';
}

/// Nama bulan dari token bulan cron (`1`–`12` atau `jan`–`dec`), atau null.
String? _monthName(String token) {
  final named = _monthAbbrev.indexOf(token.toLowerCase());
  if (named >= 0) return _monthNames[named];
  if (!_number.hasMatch(token)) return null;
  final n = int.parse(token);
  return (n >= 1 && n <= 12) ? _monthNames[n - 1] : null;
}

/// Deskripsi ramah untuk jadwal cron umum (best-effort). Jadwal yang tidak
/// dikenali dikembalikan apa adanya.
String describeCron(String schedule) {
  switch (schedule) {
    case '@reboot':
      return 'Saat server boot';
    case '@hourly':
      return 'Tiap jam';
    case '@daily':
    case '@midnight':
      return 'Tiap hari (00:00)';
    case '@weekly':
      return 'Tiap minggu';
    case '@monthly':
      return 'Tiap bulan';
    case '@yearly':
    case '@annually':
      return 'Tiap tahun';
  }
  final f = schedule.trim().split(RegExp(r'\s+'));
  if (f.length != 5) return schedule;
  final min = f[0], hour = f[1], dom = f[2], mon = f[3], dow = f[4];
  final anyDate = dom == '*' && mon == '*';

  if (min == '*' && hour == '*' && anyDate && dow == '*') return 'Tiap menit';
  if (min.startsWith('*/') && hour == '*' && anyDate && dow == '*') {
    return 'Tiap ${min.substring(2)} menit';
  }
  if (!_number.hasMatch(min)) return schedule;

  if (hour == '*' && anyDate && dow == '*') {
    return 'Tiap jam pada menit ke-$min';
  }
  // Tiap N jam: `0 */6 * * *`.
  if (hour.startsWith('*/') &&
      _number.hasMatch(hour.substring(2)) &&
      anyDate &&
      dow == '*') {
    final every = 'Tiap ${hour.substring(2)} jam';
    return min == '0' || min == '00' ? every : '$every pada menit ke-$min';
  }
  if (!_number.hasMatch(hour)) return schedule;
  final at = 'pukul ${hour.padLeft(2, '0')}:${min.padLeft(2, '0')}';

  if (anyDate && dow == '*') return 'Tiap hari $at';
  // Mingguan: `0 4 * * 0`, `30 8 * * 1-5`, `0 9 * * mon,thu`.
  if (anyDate) {
    final days = _describeDays(dow);
    return days == null ? schedule : 'Tiap $days $at';
  }
  if (dow != '*' || !_number.hasMatch(dom)) return schedule;
  // Bulanan: `0 3 1 * *`.
  if (mon == '*') return 'Tiap tanggal $dom $at';
  // Tahunan: `0 0 17 8 *`.
  final month = _monthName(mon);
  return month == null ? schedule : 'Tiap $dom $month $at';
}
