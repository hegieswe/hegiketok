import 'dart:convert';
import 'dart:typed_data';

import 'cron_models.dart';

// Mengubah satu baris crontab tanpa menyentuh byte lain.
//
// Isi crontab diolah sebagai "teks byte": latin1 memetakan tiap byte ke satu
// karakter dan kembali tanpa kehilangan apa pun, juga bila isinya bukan UTF-8
// yang sah. Karena itu pemisahnya ditulis sebagai [ \t], bukan \s: \s juga
// cocok dengan 0xA0, yang bisa berupa potongan sebuah huruf UTF-8.

final _line = RegExp(r'[^\n]*\n|[^\n]+');

/// awal · tanda nonaktif · jadwal · pemisah · perintah · sisa di ujung.
final _job = RegExp(
    r'^([ \t]*)((?:#+[ \t]*)?)(?!#)'
    r'(@(?:reboot|yearly|annually|monthly|weekly|daily|midnight|hourly)'
    r'|[^ \t]+(?:[ \t]+[^ \t]+){4})'
    r'([ \t]+)([^ \t\r].*?)([ \t\r]*\n?)$',
    dotAll: true);
final _env = RegExp(r'^[ \t]*(?:#+[ \t]*)?[A-Za-z_][A-Za-z0-9_]*[ \t]*=');

List<String> _linesOf(Uint8List raw) =>
    [for (final m in _line.allMatches(latin1.decode(raw))) m[0]!];

String _toBytes(String text) => latin1.decode(utf8.encode(text));

String _toText(String bytes) =>
    utf8.decode(latin1.encode(bytes), allowMalformed: true);

/// Job-job di dalam isi crontab [raw].
List<CronJob> cronJobsOf(Uint8List raw) {
  final jobs = <CronJob>[];
  final lines = _linesOf(raw);
  for (var i = 0; i < lines.length; i++) {
    // Lewati variabel lingkungan (SHELL=…, PATH=…, MAILTO=…).
    if (_env.hasMatch(lines[i])) continue;
    final m = _job.firstMatch(lines[i]);
    if (m == null) continue;
    jobs.add(CronJob(
      lineIndex: i,
      schedule: _scheduleOf(m),
      command: _toText(m[5]!),
      enabled: m[2]!.isEmpty,
      raw: lines[i],
    ));
  }
  return jobs;
}

String _scheduleOf(Match m) =>
    _toText(m[3]!).replaceAll(RegExp(r'[ \t]+'), ' ');

/// [raw] dengan satu job baru di ujungnya.
Uint8List crontabWithJob(Uint8List raw, String schedule, String command) {
  final text = latin1.decode(raw);
  final gap = text.isEmpty || text.endsWith('\n') ? '' : '\n';
  return latin1.encode('$text$gap${_toBytes('$schedule $command')}\n');
}

/// [raw] tanpa baris [job]. null bila baris itu sudah tidak di tempatnya.
Uint8List? crontabWithoutJob(Uint8List raw, CronJob job) =>
    _edit(raw, job, (_) => '');

/// [raw] dengan [job] dinonaktifkan atau diaktifkan. null: lihat
/// [crontabWithoutJob].
Uint8List? crontabToggled(Uint8List raw, CronJob job) => _edit(
    raw,
    job,
    (m) => job.enabled
        ? '# ${m[0]}'
        : '${m[1]}${m[3]}${m[4]}${m[5]}${m[6]}');

/// [raw] dengan jadwal dan perintah [job] diganti. Bagian yang tidak diubah
/// tetap byte aslinya. null: lihat [crontabWithoutJob].
Uint8List? crontabWithEdit(
        Uint8List raw, CronJob job, String schedule, String command) =>
    _edit(raw, job, (m) {
      final sched = schedule == job.schedule ? m[3]! : _toBytes(schedule);
      final cmd = command == job.command ? m[5]! : _toBytes(command);
      return '${m[1]}${m[2]}$sched${m[4]}$cmd${m[6]}';
    });

Uint8List? _edit(
    Uint8List raw, CronJob job, String Function(Match line) change) {
  final lines = _linesOf(raw);
  final i = job.lineIndex;
  if (i < 0 || i >= lines.length || lines[i] != job.raw) return null;
  final m = _job.firstMatch(lines[i]);
  if (m == null) return null;
  lines[i] = change(m);
  return latin1.encode(lines.join());
}
