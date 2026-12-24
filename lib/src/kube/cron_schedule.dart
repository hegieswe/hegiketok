// Jadwal cron CronJob (`spec.schedule`) dan zona waktunya (`spec.timeZone`),
// untuk menampilkan jadwal berikutnya. Mengikuti pengurai yang dipakai
// Kubernetes (robfig/cron, `ParseStandard`): lima kolom, `*`/`?`, rentang,
// langkah, daftar, nama bulan dan hari, serta makro `@hourly` … `@yearly`.
// Yang tidak dikenali (mis. `@every`, `TZ=` di jadwal) menghasilkan null:
// lebih baik "tidak bisa dihitung" daripada waktu yang salah.
//
// Zona waktu: tanpa database zona (tidak ada dependensi baru), hanya zona
// berselisih tetap yang dikenal: UTC dan aliasnya, `Etc/GMT±N`, dan
// beberapa zona tanpa musim panas (DST) yang selisihnya sudah lama tetap.

/// Jadwal cron lima kolom yang sudah diurai.
class CronSchedule {
  CronSchedule._(
    this._minutes,
    this._hours,
    this._days,
    this._months,
    this._weekdays, {
    required bool dayStar,
    required bool weekdayStar,
  }) : _anyDayField = dayStar || weekdayStar;

  final Set<int> _minutes;
  final Set<int> _hours;
  final Set<int> _days;
  final Set<int> _months;

  /// 0 = Minggu.
  final Set<int> _weekdays;

  /// Salah satu kolom hari ditulis `*` (atau `?`, `*/1`): keduanya harus
  /// cocok. Bila keduanya dibatasi, salah satu cukup (seperti cron).
  final bool _anyDayField;

  static const _macros = {
    '@yearly': '0 0 1 1 *',
    '@annually': '0 0 1 1 *',
    '@monthly': '0 0 1 * *',
    '@weekly': '0 0 * * 0',
    '@daily': '0 0 * * *',
    '@midnight': '0 0 * * *',
    '@hourly': '0 * * * *',
  };

  static const _monthNames = {
    'jan': 1, 'feb': 2, 'mar': 3, 'apr': 4, 'may': 5, 'jun': 6, //
    'jul': 7, 'aug': 8, 'sep': 9, 'oct': 10, 'nov': 11, 'dec': 12,
  };

  static const _dayNames = {
    'sun': 0, 'mon': 1, 'tue': 2, 'wed': 3, 'thu': 4, 'fri': 5, 'sat': 6, //
  };

  /// Urai [text]; null bila tidak dikenali.
  static CronSchedule? parse(String text) {
    var t = text.trim();
    if (t.startsWith('@')) {
      final m = _macros[t.toLowerCase()];
      if (m == null) return null;
      t = m;
    }
    final f = t.split(RegExp(r'\s+'));
    if (f.length != 5) return null;
    final minutes = _field(f[0], 0, 59, const {});
    final hours = _field(f[1], 0, 23, const {});
    final days = _field(f[2], 1, 31, const {});
    final months = _field(f[3], 1, 12, _monthNames);
    final weekdays = _field(f[4], 0, 6, _dayNames);
    if (minutes == null ||
        hours == null ||
        days == null ||
        months == null ||
        weekdays == null) {
      return null;
    }
    return CronSchedule._(
      minutes.values,
      hours.values,
      days.values,
      months.values,
      weekdays.values,
      dayStar: days.star,
      weekdayStar: weekdays.star,
    );
  }

  static ({Set<int> values, bool star})? _field(
    String text,
    int min,
    int max,
    Map<String, int> names,
  ) {
    final values = <int>{};
    var star = false;
    for (final part in text.split(',')) {
      final r = _range(part, min, max, names);
      if (r == null) return null;
      values.addAll(r.values);
      star = star || r.star;
    }
    return (values: values, star: star);
  }

  static int? _number(String s, int min, int max, Map<String, int> names) {
    final named = names[s.toLowerCase()];
    final n = named ?? (RegExp(r'^\d+$').hasMatch(s) ? int.parse(s) : null);
    if (n == null || n < min || n > max) return null;
    return n;
  }

  /// Satu bagian daftar: `*`, `?`, `N`, `N-M`, masing-masing boleh
  /// `/langkah`; `N/langkah` berarti `N-max/langkah`.
  static ({Set<int> values, bool star})? _range(
    String expr,
    int min,
    int max,
    Map<String, int> names,
  ) {
    final slash = expr.split('/');
    if (slash.length > 2) return null;
    final lowHigh = slash[0].split('-');
    if (lowHigh.length > 2) return null;
    int start, end;
    var star = false;
    if (lowHigh[0] == '*' || lowHigh[0] == '?') {
      if (lowHigh.length != 1) return null;
      start = min;
      end = max;
      star = true;
    } else {
      final a = _number(lowHigh[0], min, max, names);
      if (a == null) return null;
      start = a;
      if (lowHigh.length == 2) {
        final b = _number(lowHigh[1], min, max, names);
        if (b == null) return null;
        end = b;
      } else {
        end = a;
      }
    }
    var step = 1;
    if (slash.length == 2) {
      if (!RegExp(r'^\d+$').hasMatch(slash[1])) return null;
      step = int.parse(slash[1]);
      if (step <= 0) return null;
      if (lowHigh.length == 1 && !star) end = max;
      if (step > 1) star = false;
    }
    if (start > end) return null;
    return (
      values: {for (var v = start; v <= end; v += step) v},
      star: star,
    );
  }

  bool _dayMatches(DateTime d) {
    final dom = _days.contains(d.day);
    final dow = _weekdays.contains(d.weekday % 7);
    return _anyDayField ? dom && dow : dom || dow;
  }

  /// Waktu jadwal pertama sesudah [after] (tidak sama dengan), dalam jam
  /// dinding yang sama dengan [after] (bidang tahun…menit dibaca apa adanya;
  /// hasilnya UTC). null bila tidak ada dalam 5 tahun (mis. 30 Februari).
  DateTime? next(DateTime after) {
    final a = DateTime.utc(
      after.year,
      after.month,
      after.day,
      after.hour,
      after.minute,
    ).add(const Duration(minutes: 1));
    final hours = _hours.toList()..sort();
    final minutes = _minutes.toList()..sort();
    var day = DateTime.utc(a.year, a.month, a.day);
    final limit = DateTime.utc(a.year + 5, a.month, a.day);
    var first = true;
    while (!day.isAfter(limit)) {
      if (_months.contains(day.month) && _dayMatches(day)) {
        for (final h in hours) {
          if (first && h < a.hour) continue;
          for (final m in minutes) {
            if (first && h == a.hour && m < a.minute) continue;
            return DateTime.utc(day.year, day.month, day.day, h, m);
          }
        }
      }
      first = false;
      day = DateTime.utc(day.year, day.month, day.day + 1);
    }
    return null;
  }
}

const _utcAliases = {
  'UTC',
  'Etc/UTC',
  'UCT',
  'Etc/UCT',
  'Universal',
  'Etc/Universal',
  'Zulu',
  'Etc/Zulu',
  'GMT',
  'Etc/GMT',
  'Etc/GMT0',
  'Etc/GMT+0',
  'Etc/GMT-0',
  'GMT0',
  'Greenwich',
  'Etc/Greenwich',
};

/// Zona tanpa musim panas yang selisihnya tetap, dalam menit.
const _fixedZones = {
  'Asia/Jakarta': 7 * 60,
  'Asia/Pontianak': 7 * 60,
  'Asia/Makassar': 8 * 60,
  'Asia/Jayapura': 9 * 60,
  'Asia/Singapore': 8 * 60,
  'Asia/Kuala_Lumpur': 8 * 60,
  'Asia/Manila': 8 * 60,
  'Asia/Shanghai': 8 * 60,
  'Asia/Hong_Kong': 8 * 60,
  'Asia/Taipei': 8 * 60,
  'Asia/Tokyo': 9 * 60,
  'Asia/Seoul': 9 * 60,
  'Asia/Bangkok': 7 * 60,
  'Asia/Ho_Chi_Minh': 7 * 60,
  'Asia/Kolkata': 5 * 60 + 30,
  'Asia/Calcutta': 5 * 60 + 30,
  'Asia/Dubai': 4 * 60,
};

/// Selisih zona [timeZone] dari UTC bila tetap dan dikenal; null = tidak
/// bisa dihitung di sini.
Duration? fixedZoneOffset(String timeZone) {
  if (_utcAliases.contains(timeZone)) return Duration.zero;
  if (_fixedZones[timeZone] case final m?) return Duration(minutes: m);
  final etc = RegExp(r'^Etc/GMT([+-])(\d{1,2})$').firstMatch(timeZone);
  if (etc != null) {
    final h = int.parse(etc.group(2)!);
    // Etc/GMT-14 … Etc/GMT+12; tandanya terbalik (POSIX).
    final sign = etc.group(1) == '+' ? -1 : 1;
    if (sign < 0 ? h > 12 : h > 14) return null;
    return Duration(hours: sign * h);
  }
  return null;
}
