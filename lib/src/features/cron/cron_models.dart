import 'dart:convert';
import 'dart:typed_data';

/// Satu entri cron (baris crontab yang berupa jadwal + perintah).
class CronJob {
  CronJob({
    required this.lineIndex,
    required this.schedule,
    required this.command,
    required this.enabled,
    required this.raw,
  });

  /// Indeks baris pada crontab mentah (sumber kebenaran untuk edit/hapus).
  final int lineIndex;
  final String schedule; // mis. "*/5 * * * *" atau "@reboot"
  final String command;
  final bool enabled; // false = baris di-comment ("# …")

  /// Baris aslinya sebagai teks byte (lihat `crontab_edit.dart`), termasuk
  /// akhir barisnya. Dipakai untuk memastikan barisnya belum bergeser.
  final String raw;
}

/// Snapshot crontab pengguna: daftar job + isi mentahnya.
class CronSnapshot {
  CronSnapshot({required this.jobs, required this.raw, this.error});

  /// Crontab yang tidak bisa dibaca. Tidak pernah boleh dianggap kosong.
  CronSnapshot.failed(String this.error)
      : jobs = const [],
        raw = Uint8List(0);

  final List<CronJob> jobs;

  /// Isi crontab persis seperti di server, byte demi byte: yang ditulis ulang
  /// hanya baris yang diubah pengguna.
  final Uint8List raw;

  final String? error;

  /// Baris-baris isinya, untuk dibaca (bukan untuk ditulis ulang).
  List<String> get lines =>
      const LineSplitter().convert(utf8.decode(raw, allowMalformed: true));
}
