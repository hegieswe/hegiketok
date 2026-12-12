// Folder sementara yang tetap dihapus bila pemeriksaan sesudah tes gagal.
import 'dart:async';
import 'dart:io';

/// Jalankan [checks], lalu hapus [dir] apa pun hasilnya. Yang dilaporkan
/// selalu kegagalan pertama: penghapusan yang gagal hanya melempar bila
/// [checks] lulus.
Future<void> thenDelete(
  Directory dir,
  FutureOr<void> Function() checks,
) async {
  var passed = false;
  try {
    await checks();
    passed = true;
  } finally {
    deleteTemp(dir, quiet: !passed);
  }
}

/// Hapus [dir] bila ada; [quiet]: kegagalannya tidak dilempar.
void deleteTemp(Directory dir, {bool quiet = false}) {
  try {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  } on FileSystemException {
    if (!quiet) rethrow;
  }
}
