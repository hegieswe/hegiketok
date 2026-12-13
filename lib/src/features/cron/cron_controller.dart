import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../models/ssh_credentials.dart';
import '../../ssh/connection_progress.dart';
import '../../ssh/ssh_connector.dart';
import 'cron_models.dart';
import 'cron_service.dart';
import 'crontab_edit.dart';
import '../../ssh/ssh_errors.dart';

/// Isi crontab [bytes] dari sebelum simpanan pada waktu [at].
class OldCrontab {
  const OldCrontab(this.bytes, this.at);

  final Uint8List bytes;
  final DateTime at;

  /// Byte yang bukan UTF-8 dibaca sebagai latin1, supaya tidak ada yang hilang.
  String get text {
    try {
      return utf8.decode(bytes);
    } on FormatException {
      return latin1.decode(bytes);
    }
  }
}

/// Mengelola crontab satu server (via SSH): list + tambah/edit/hapus/toggle.
class CronController extends ChangeNotifier {
  CronController(this.credentials, {this._exec});

  final SshCredentials credentials;

  /// Jalan ke server; terisi setelah tersambung (atau dari tes).
  CronExec? _exec;

  final ConnectionProgress progress = ConnectionProgress();

  SshConnection? _conn;
  CronSnapshot? snapshot;
  bool loading = true;
  bool refreshing = false;
  String? connectError;

  /// Crontab dari sebelum tiap simpanan yang hasilnya tidak bisa dipastikan,
  /// yang terbaru di ujung. Semuanya ada sampai pengguna menutupnya: yang
  /// terbaru bisa saja sudah rusak oleh kegagalan sebelumnya.
  List<OldCrontab> get oldTexts => List.unmodifiable(_oldTexts);
  final _oldTexts = <OldCrontab>[];

  /// Belum ada simpanan yang terbukti berhasil sesudah [oldTexts] yang terbaru.
  bool get uncertain => _uncertain;
  bool _uncertain = false;

  void dropOldTexts() {
    _oldTexts.clear();
    _uncertain = false;
    _notify();
  }

  bool _disposed = false;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// Membaca dan menulis bergiliran: tiap tulisan memakai isi sesudah tulisan
  /// sebelumnya, bukan yang tampil saat tombolnya ditekan.
  Future<void> _last = Future.value();

  Future<T> _inTurn<T>(Future<T> Function() run) {
    final r = _last.then((_) => run());
    _last = r.then((_) {}, onError: (_) {});
    return r;
  }

  List<CronJob> get jobs => snapshot?.jobs ?? const [];

  Future<void> connect() async {
    connectError = null;
    loading = true;
    _notify();
    try {
      progress.reset();
      final conn = await connectSsh(credentials, progress: progress);
      if (_disposed) return conn.close();
      _conn?.close();
      _conn = conn;
      _exec = cronExecOver(conn.client);
      await refresh();
    } catch (e) {
      connectError = _friendly(e);
      loading = false;
      _notify();
    }
  }

  Future<void> refresh() => _inTurn(_load);

  /// false bila isinya yang sekarang tidak diketahui.
  bool _fresh = false;

  Future<void> _load() async {
    final exec = _exec;
    if (exec == null || _disposed) return;
    _fresh = false;
    refreshing = true;
    _notify();
    try {
      final snap = await fetchCron(exec);
      snapshot = snap;
      _fresh = true;
    } catch (e) {
      // Daftar lama tidak boleh tampil seolah baru dimuat; yang ditawarkan
      // menyambung lagi.
      snapshot = null;
      connectError = e is CronUnanswered
          ? 'Sambungan ke server terputus.'
          : _friendly(e);
    } finally {
      loading = false;
      refreshing = false;
      _notify();
    }
  }

  Future<String?> addJob(String schedule, String command) =>
      _write((raw) => crontabWithJob(raw, schedule, command));

  Future<String?> updateJob(CronJob job, String schedule, String command) {
    // Byte yang bukan UTF-8 tampil sebagai U+FFFD; menyimpannya akan merusak
    // perintah aslinya.
    if (command != job.command && command.contains('\uFFFD')) {
      return Future.value('Perintah ini memuat karakter yang bukan UTF-8, jadi '
          'tidak bisa diubah di sini tanpa merusaknya. Ubah lewat crontab -e.');
    }
    return _write((raw) {
      final now = _find(job);
      return now == null ? null : crontabWithEdit(raw, now, schedule, command);
    });
  }

  /// Yang sudah dihapus dari sini; klik kedua untuknya tidak perlu apa-apa.
  final _deleted = <CronJob>{};

  Future<String?> deleteJob(CronJob job) => _write(
        (raw) {
          if (_deleted.contains(job)) return raw;
          final now = _find(job);
          return now == null ? null : crontabWithoutJob(raw, now);
        },
        saved: () => _deleted.add(job),
      );

  Future<String?> toggleJob(CronJob job) => _write((raw) {
        final now = _find(job);
        if (now != null) return crontabToggled(raw, now);
        // Klik kedua sebelum daftarnya digambar ulang: sudah seperti diminta.
        return _find(_toggled(job)) == null ? null : raw;
      });

  static CronJob _toggled(CronJob job) {
    final line = latin1.encode(job.raw);
    final alone = cronJobsOf(line).firstOrNull;
    final after = alone == null ? null : crontabToggled(line, alone);
    return (after == null ? null : cronJobsOf(after).firstOrNull) ?? job;
  }

  /// [job] di isi yang sekarang. Barisnya bisa bergeser oleh tulisan
  /// sebelumnya; baris yang sama persis di tempat lain diterima hanya bila
  /// satu-satunya.
  CronJob? _find(CronJob job) {
    final same = jobs.where((j) => j.raw == job.raw).toList();
    return same.where((j) => j.lineIndex == job.lineIndex).firstOrNull ??
        (same.length == 1 ? same.single : null);
  }

  /// [edit] mengembalikan isi yang sama untuk tidak menulis apa pun, dan null
  /// bila barisnya tidak ada.
  Future<String?> _write(Uint8List? Function(Uint8List raw) edit,
          {void Function()? saved}) =>
      _inTurn(() async {
        final exec = _exec;
        if (exec == null || _disposed) return 'Tidak terhubung.';
        final known = snapshot;
        // Isi yang tidak terbaca tidak pernah dianggap kosong lalu ditimpa.
        if (known == null || known.error != null || !_fresh) {
          return 'Crontab belum terbaca. Muat ulang dulu.';
        }
        final next = edit(known.raw);
        if (next == null) {
          return 'Baris ini sudah dihapus atau tidak lagi seperti saat tombolnya '
              'ditekan, jadi tidak ada yang ditulis. Periksa daftarnya, lalu '
              'ulangi.';
        }
        if (identical(next, known.raw)) return null;
        final CronWriteError? err;
        try {
          err = await writeCron(exec, previous: known.raw, next: next);
        } catch (e) {
          return _friendly(e); // perintahnya tidak sempat dikirim
        }
        if (err?.oldText case final old?) {
          _oldTexts
            ..removeWhere((o) => listEquals(o.bytes, old))
            ..add(OldCrontab(old, DateTime.now()));
          _uncertain = true;
        }
        if (err == null) {
          _uncertain = false;
          saved?.call();
        }
        await _load();
        return err?.message;
      });

  String _friendly(Object e) =>
      describeSshError(e, credentials: credentials).full;

  @override
  void dispose() {
    _disposed = true;
    _conn?.close();
    super.dispose();
  }
}
