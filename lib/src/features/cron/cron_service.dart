import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'cron_models.dart';
import 'crontab_edit.dart';

/// Hasil satu perintah di server.
typedef CronOutput = ({List<int> stdout, List<int> stderr});

/// Menjalankan [command] di server dengan [input] sebagai stdin-nya.
typedef CronExec = Future<CronOutput> Function(String command, List<int> input);

/// [CronExec] lewat sambungan SSH [client].
CronExec cronExecOver(SSHClient client) => (command, input) async {
      final session = await client.execute(command);
      try {
        final out = session.stdout.toList();
        final err = session.stderr.toList();
        if (input.isNotEmpty) session.stdin.add(Uint8List.fromList(input));
        await session.stdin.close();
        final result = (
          stdout: [for (final c in await out) ...c],
          stderr: [for (final c in await err) ...c],
        );
        await session.done;
        return result;
      } catch (_) {
        throw const CronUnanswered();
      }
    };

/// Perintahnya sudah dikirim, tetapi jawabannya tidak sampai: mungkin sudah
/// dijalankan, mungkin belum.
class CronUnanswered implements Exception {
  const CronUnanswered();
}

// Kedua skrip di bawah dikirim sebagai `sh -c '…'` dalam SATU baris, supaya
// sama artinya bagi shell login apa pun (bash, zsh, fish, csh). Karena itu di
// dalamnya tidak boleh ada kutip tunggal, garis miring terbalik, tanda seru,
// atau baris baru.
String _sh(String script) {
  final line = script.trim().replaceAll(RegExp(r'\s*\n\s*'), ' ');
  assert(!line.contains(RegExp(r"['\\!]")));
  return "sh -c '$line'";
}

/// Penanda acak, supaya teks dari .bashrc server atau isi crontab sendiri
/// tidak pernah terbaca sebagai jawaban skrip.
String _newMark() {
  final r = Random.secure();
  return 'HEGI_CRON_${[for (var i = 0; i < 4; i++) r.nextInt(1 << 30).toRadixString(36)].join()}';
}

/// Ambil crontab pengguna dari server. Yang menentukan adalah status keluar
/// `crontab -l`, bukan teks di dalam isinya.
Future<CronSnapshot> fetchCron(CronExec exec) async {
  final mark = _newMark();
  final res = await exec(
      _sh("""
LC_ALL=C; export LC_ALL;
echo "$mark"; echo "$mark" >&2;
crontab -l </dev/null; r=\$?;
echo; echo "$mark \$r"
"""),
      const []);
  final out = latin1.decode(res.stdout);
  final start = out.indexOf('$mark\n');
  final end = out.lastIndexOf('\n$mark ');
  final from = start + mark.length + 1;
  final status = end < from || start < 0
      ? null
      : int.tryParse(out.substring(end + mark.length + 2).trim());
  if (status == null) {
    return CronSnapshot.failed(
        'Jawaban server terpotong, jadi crontab tidak bisa dibaca. Muat ulang.');
  }
  final err = utf8.decode(res.stderr, allowMalformed: true);
  return readCronResult(
    status: status,
    stdout: latin1.encode(out.substring(from, end)),
    stderr: err.substring(
        err.contains('$mark\n') ? err.indexOf('$mark\n') + mark.length + 1 : 0),
  );
}

final _noCrontab = RegExp(r'^(?:crontab: )?no crontab for \S+\s*$',
    multiLine: true, caseSensitive: false);

// BusyBox menampilkan crontab yang belum ada sebagai berkas yang tidak ada.
// Nama tanpa garis miring: berkas pengguna di folder crontab, bukan foldernya.
final _busyBoxNoCrontab = RegExp(
    r"^crontab: can't open '[^'/]+': No such file or directory\s*$",
    multiLine: true);

/// Arti hasil `crontab -l`. Pesannya baru dibaca bila perintahnya gagal, dan
/// kegagalan yang tidak dikenal adalah kesalahan, bukan crontab kosong.
CronSnapshot readCronResult({
  required int status,
  required List<int> stdout,
  required String stderr,
}) {
  if (status == 0) return parseCron(stdout);
  if (stdout.isEmpty &&
      (_noCrontab.hasMatch(stderr) || _busyBoxNoCrontab.hasMatch(stderr))) {
    return parseCron(const []);
  }
  final low = stderr.toLowerCase();
  if (low.contains('not allowed') ||
      low.contains('permission denied') ||
      low.contains('must be suid')) {
    return CronSnapshot.failed('Akses crontab ditolak untuk user ini.');
  }
  if (status == 127) {
    return CronSnapshot.failed('cron tidak tersedia di server ini.');
  }
  final detail = _short(stderr);
  return CronSnapshot.failed(detail.isEmpty
      ? 'Crontab tidak bisa dibaca (crontab -l berakhir dengan status $status).'
      : 'Crontab tidak bisa dibaca. Kata server: $detail');
}

String _short(String text) {
  final t = text.trim();
  return t.length > 300 ? '${t.substring(0, 300)}…' : t;
}

/// Parser murni isi crontab (dapat diuji tanpa server).
CronSnapshot parseCron(List<int> content) {
  final raw = Uint8List.fromList(content);
  return CronSnapshot(jobs: cronJobsOf(raw), raw: raw);
}

final _special = RegExp(
    r'^(@(?:reboot|yearly|annually|monthly|weekly|daily|midnight|hourly))\s+(.+)$');
final _fiveField = RegExp(r'^(\S+\s+\S+\s+\S+\s+\S+\s+\S+)\s+(.+)$');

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

/// `crontab -l` di Debian dan Ubuntu menampilkan karakter CR sebagai dua huruf:
/// garis miring terbalik dan `r`. Di ujung baris itu berarti berkasnya CRLF.
bool _hasEscapedCr(List<int> content) =>
    RegExp(r'\\r$', multiLine: true).hasMatch(latin1.decode(content));

/// Penulisan yang tidak berhasil, atau tidak bisa dipastikan.
class CronWriteError {
  const CronWriteError(this.message, {this.oldText});

  final String message;

  /// Crontab sebelum ditulis, bila isi di server sekarang tidak diketahui:
  /// mungkin hanya ini salinannya yang utuh.
  final Uint8List? oldText;
}

/// Isi `crontab -l` sesudah memasang sama artinya dengan [wanted]?
///
/// Yang boleh berbeda hanya yang memang ditambahkan atau disamarkan program
/// crontab saat menampilkan: kepala buatan vixie-cron, CR yang tampil sebagai
/// dua huruf (Debian), dan baris baru di ujung. [before]: tampilan crontab
/// sebelumnya di server yang sama.
bool _shows(List<int> listed, List<int> wanted, {required List<int> before}) {
  final a = _shown(listed), b = _shown(wanted);
  if (a == b || (!b.endsWith('\n') && a == '$b\n')) return true;
  // Baris baru terakhir yang hilang membuat cron melewati baris itu. Dimaklumi
  // hanya bila server ini memang tidak menampilkannya.
  return b == '$a\n' && (before.isEmpty || before.last != 0x0a);
}

final _crontabHeader = RegExp(
    r'# (?:DO NOT EDIT THIS FILE|\([^\n]* installed on |\(Cron version )'
    r'[^\n]*\n');

String _escaped(List<int> bytes) =>
    latin1.decode(bytes).replaceAll('\r', r'\r');

/// [text] tanpa satu baris kepala di awalnya; null bila tidak ada.
String? _headerless(String text) {
  final m = _crontabHeader.matchAsPrefix(text);
  return m == null ? null : text.substring(m.end);
}

String _shown(List<int> bytes) {
  var text = _escaped(bytes);
  for (String? a = text; a != null; a = _headerless(a)) {
    text = a;
  }
  return text;
}

/// [listed] jelas [wanted] yang rusak: kosong, atau terpotong di ujungnya.
///
/// Hanya dipakai bila [_shows] sudah mengatakan tidak sama. Baris baru yang
/// mungkin ditambahkan server di ujung potongan sengaja tidak dimaklumi: baris
/// terakhir yang dipendekkan orang lain tampak persis seperti itu.
bool _damaged(List<int> listed, List<int> wanted) {
  final whole = _escaped(wanted), bare = _shown(wanted);
  // Kepala yang ikut terpasang bisa terpotong juga, di bawah kepala yang
  // ditambahkan server saat menampilkan.
  for (String? a = _escaped(listed); a != null; a = _headerless(a)) {
    if (whole.startsWith(a) || bare.startsWith(a)) return true;
  }
  return false;
}

/// Pasang [next] sebagai crontab, asalkan isinya di server masih [previous],
/// lalu baca kembali. null bila crontab di server terbukti seperti [next].
///
/// Status keluar `crontab -` saja tidak cukup: BusyBox dan vixie-cron lama
/// memberi 0 juga saat gagal, dan BusyBox bisa memasang isi yang terpotong.
/// Isi lama dikembalikan, sekali, hanya bila yang terbaca jelas [next] yang
/// rusak. Isi lain mungkin simpanan orang lain, jadi tidak ditimpa.
Future<CronWriteError?> writeCron(
  CronExec exec, {
  required List<int> previous,
  required List<int> next,
}) async {
  if (_hasEscapedCr(previous)) {
    return const CronWriteError(
        'Crontab ini tampaknya memakai akhir baris Windows (CRLF), atau '
        r'perintahnya berakhir dengan \r. `crontab -l` di server ini '
        'menampilkan keduanya sama, dan menulisnya ulang bisa mengubah baris '
        'lain, jadi tidak ada yang ditulis. Ubah lewat crontab -e.');
  }
  final old = Uint8List.fromList(previous);
  final first = await _install(exec, previous: previous, next: next);
  if (first.refused case final why?) return CronWriteError(why);
  final said = first.said.isEmpty ? '' : ' Kata server: ${first.said}';
  final listed = first.listed;
  if (listed == null) {
    return CronWriteError(
      'Penyimpanan tidak bisa dipastikan: ${first.unknown} Muat ulang, lalu '
      'periksa daftarnya.$said',
      oldText: old,
    );
  }
  if (_shows(listed, next, before: previous)) {
    return first.status == 0
        ? null
        : CronWriteError('Crontab tersimpan, tetapi server melaporkan '
            'kegagalan (status ${first.status}).$said');
  }
  if (_shows(listed, previous, before: previous)) {
    final low = first.said.toLowerCase();
    return CronWriteError(low.contains('not allowed')
        ? 'Akses ditolak: user ini tidak boleh mengubah crontab.'
        : 'Server tidak menyimpan crontab ini. Yang lama masih utuh.'
            '${said.isEmpty ? ' Server tidak memberi alasan.' : said}');
  }
  if (!_damaged(listed, next)) {
    return CronWriteError(
      'Isi crontab di server belum pasti: yang terbaca sesudah menyimpan bukan '
      'yang dikirim dan bukan yang lama. Mungkin orang lain menyimpan pada '
      'saat yang sama, atau server menampilkannya dengan cara lain. Karena itu '
      'tidak ada lagi yang ditulis. Periksa daftarnya, dan di server dengan '
      'crontab -l.$said',
      oldText: old,
    );
  }

  Uint8List? now;
  try {
    now = (await _install(exec, previous: listed, next: previous)).listed;
  } catch (_) {
    // Sambungannya putus: tidak bisa dipastikan.
  }
  if (now != null && _shows(now, previous, before: previous)) {
    return CronWriteError('Server tidak menyimpan crontab ini dengan utuh, '
        'jadi crontab lama dikembalikan dan sudah diperiksa.$said');
  }
  return CronWriteError(
    'Crontab di server mungkin rusak sekarang: yang terpasang tidak sama '
    'dengan yang dikirim, dan kembalinya crontab lama tidak bisa dipastikan. '
    'Periksa sekarang juga di server dengan crontab -l.$said',
    oldText: old,
  );
}

/// Yang terjadi pada satu pemasangan.
class _Installed {
  const _Installed({
    this.refused,
    this.unknown,
    this.status,
    this.listed,
    this.said = '',
  });

  /// Alasan tidak ada yang ditulis; null bila `crontab -` dijalankan, atau
  /// mungkin dijalankan.
  final String? refused;

  /// Kenapa [listed] tidak ada.
  final String? unknown;

  /// Status keluar `crontab -`, dan keluarannya.
  final int? status;
  final String said;

  /// `crontab -l` sesudahnya.
  final Uint8List? listed;
}

/// Isi lama dan baru dikirim mentah lewat stdin ke folder sementara yang hanya
/// bisa dibuka user ini. Jumlah byte-nya diperiksa di tiap langkah, jadi alat
/// yang tidak ada, disk penuh, atau sambungan yang putus di tengah menghentikan
/// skrip sebelum `crontab -`, bukan memasang crontab yang kosong atau terpotong.
Future<_Installed> _install(
  CronExec exec, {
  required List<int> previous,
  required List<int> next,
}) async {
  final mark = _newMark();
  final was = previous.length, now = next.length;
  final CronOutput res;
  try {
    res = await exec(
        _sh("""
LC_ALL=C; export LC_ALL; umask 077;
echo "$mark";
d=; e() { echo; echo "$mark \$*"; exit 0; };
c() { if [ -n "\$d" ]; then rm -rf "\$d"; fi; };
n() { [ \$(wc -c <"\$1") -eq \$2 ] 2>/dev/null; };
trap c EXIT; trap "exit 1" HUP INT TERM PIPE;
t="\${TMPDIR:-/tmp}";
d=\$(mktemp -d "\$t/hegiketok.XXXXXX" 2>/dev/null);
if [ -z "\$d" ]; then
  if mkdir "\$t/hegiketok.\$\$"; then d="\$t/hegiketok.\$\$"; else e siap; fi;
fi;
cat >"\$d/in"; n "\$d/in" ${was + now} || e siap;
if [ $was -gt 0 ]; then
  dd if="\$d/in" of="\$d/old" bs=$was count=1 2>/dev/null;
  if [ $now -gt 0 ]; then
    dd if="\$d/in" of="\$d/new" bs=$was skip=1 2>/dev/null;
  else : >"\$d/new"; fi;
else : >"\$d/old"; cat "\$d/in" >"\$d/new"; fi;
n "\$d/old" $was || e siap; n "\$d/new" $now || e siap;
crontab -l >"\$d/cur" 2>"\$d/err" </dev/null; r=\$?;
if [ \$r -ne 0 ]; then
  case "\$(cat "\$d/err")" in
    *"no crontab for "*|*"t open "*": No such file or directory"*) : >"\$d/cur";;
    *) cat "\$d/err"; e baca;;
  esac;
fi;
n "\$d/cur" $was || e beda;
[ "\$(cat "\$d/old"; echo x)" = "\$(cat "\$d/cur"; echo x)" ] || e beda;
crontab - <"\$d/new" 2>&1; r=\$?;
echo; echo "$mark isi"; echo "$mark" >&2;
crontab -l </dev/null; l=\$?; e pasang \$r \$l
"""),
        [...previous, ...next]);
  } on CronUnanswered {
    return const _Installed(
        unknown: 'sambungan terputus sesudah isinya dikirim.');
  }

  const unanswered =
      _Installed(unknown: 'jawaban server tidak sampai utuh.');
  // latin1: posisi byte tetap sama dengan posisi huruf.
  final out = latin1.decode(res.stdout);
  final start = out.indexOf('$mark\n');
  final end = out.lastIndexOf('\n$mark ');
  if (start < 0 || end < start) return unanswered;
  String text(int from, int to) => to <= from
      ? ''
      : _short(utf8.decode(latin1.encode(out.substring(from, to)),
          allowMalformed: true));
  final from = start + mark.length + 1;
  switch (out.substring(end + mark.length + 2).trim().split(' ')) {
    case ['beda']:
      return const _Installed(
          refused: 'Crontab di server sudah berubah sejak terakhir dimuat, '
              'jadi tidak ada yang ditulis. Muat ulang, periksa daftarnya, '
              'lalu ulangi.');
    case ['siap']:
      return const _Installed(
          refused: 'Isi crontab tidak sampai utuh di server, jadi tidak ada '
              'yang ditulis. Periksa ruang dan izin tulis folder sementaranya '
              '(/tmp).');
    case ['baca']:
      return _Installed(
          refused: 'Crontab yang sekarang tidak bisa dibaca, jadi tidak ada '
              'yang ditulis. Kata server: ${text(from, end)}');
    case ['pasang', final r, final l]:
      final frame = '\n$mark isi\n';
      final at = out.indexOf(frame, from - 1);
      final status = int.tryParse(r), read = int.tryParse(l);
      if (at < 0 || status == null || read == null) return unanswered;
      final err = utf8.decode(res.stderr, allowMalformed: true);
      final body = at + frame.length;
      final now = readCronResult(
        status: read,
        stdout: latin1.encode(body > end ? '' : out.substring(body, end)),
        stderr: err.substring(err.contains('$mark\n')
            ? err.lastIndexOf('$mark\n') + mark.length + 1
            : 0),
      );
      return _Installed(
        status: status,
        said: text(from, at),
        listed: now.error == null ? now.raw : null,
        unknown: 'crontab tidak bisa dibaca kembali.',
      );
  }
  return unanswered;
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
