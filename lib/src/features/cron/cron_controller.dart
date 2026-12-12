import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../models/ssh_credentials.dart';
import '../../ssh/connection_progress.dart';
import '../../ssh/ssh_connector.dart';
import 'cron_models.dart';
import 'cron_service.dart';
import 'crontab_edit.dart';
import '../../ssh/ssh_errors.dart';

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

  List<CronJob> get jobs => snapshot?.jobs ?? const [];

  Future<void> connect() async {
    connectError = null;
    loading = true;
    notifyListeners();
    try {
      progress.reset();
      final conn = await connectSsh(credentials, progress: progress);
      _conn = conn;
      _exec = cronExecOver(conn.client);
      await refresh();
    } catch (e) {
      connectError = _friendly(e);
      loading = false;
      notifyListeners();
    }
  }

  Future<void> refresh() async {
    final exec = _exec;
    if (exec == null) return;
    refreshing = true;
    notifyListeners();
    try {
      final snap = await fetchCron(exec);
      snapshot = snap;
    } catch (e) {
      connectError = _friendly(e);
    } finally {
      loading = false;
      refreshing = false;
      notifyListeners();
    }
  }

  Future<String?> addJob(String schedule, String command) =>
      _write((raw) => crontabWithJob(raw, schedule, command));

  Future<String?> updateJob(CronJob job, String schedule, String command) {
    // Byte yang bukan UTF-8 tampil sebagai U+FFFD; menyimpannya akan merusak
    // perintah aslinya.
    if (command != job.command && command.contains('�')) {
      return Future.value('Perintah ini memuat karakter yang bukan UTF-8, jadi '
          'tidak bisa diubah di sini tanpa merusaknya. Ubah lewat crontab -e.');
    }
    return _write((raw) => crontabWithEdit(raw, job, schedule, command));
  }

  Future<String?> deleteJob(CronJob job) =>
      _write((raw) => crontabWithoutJob(raw, job));

  Future<String?> toggleJob(CronJob job) =>
      _write((raw) => crontabToggled(raw, job));

  Future<String?> _write(Uint8List? Function(Uint8List raw) edit) async {
    final exec = _exec;
    if (exec == null) return 'Tidak terhubung.';
    final known = snapshot;
    // Isi yang tidak terbaca tidak pernah dianggap kosong lalu ditimpa.
    if (known == null || known.error != null) {
      return 'Crontab belum terbaca. Muat ulang dulu.';
    }
    final next = edit(known.raw);
    if (next == null) {
      return 'Baris ini sudah berubah. Muat ulang, periksa daftarnya, lalu ulangi.';
    }
    final String err;
    try {
      err = await writeCron(exec, previous: known.raw, next: next);
    } catch (e) {
      return _friendly(e);
    }
    await refresh();
    return err.isEmpty ? null : err;
  }

  String _friendly(Object e) =>
      describeSshError(e, credentials: credentials).full;

  @override
  void dispose() {
    _conn?.close();
    super.dispose();
  }
}
