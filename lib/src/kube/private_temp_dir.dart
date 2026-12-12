// Folder sementara milik app untuk berkas konteks dan pembungkus rc: mode
// 0700, berkas 0600, dihapus saat selesai, dan sisa proses yang mati disapu.
import 'dart:io';

/// Awalan nama folder; sisanya acak (`mkdtemp`).
const kPrivateDirPrefix = 'hegiketok-kubectl-';
const kPrivateDirMarkerName = '.hegiketok';
const kPrivateDirMarker = 'hegiketok kubectl v1\n';

/// Folder milik proses ini, selama proses ini hidup.
///
/// Penandanya dikunci (`fcntl`) selama foldernya dipakai. Kernel melepas
/// kuncinya begitu proses mati, jadi [sweep] tidak perlu menebak dari nomor
/// proses yang bisa dipakai ulang.
class PrivateTempDir {
  PrivateTempDir._(this.path);

  final String path;
  RandomAccessFile? _marker;
  Future<void>? _disposing;

  /// Nama folder yang dipakai proses ini. Kunci `fcntl` tidak menolak proses
  /// yang sama, jadi [sweep] melewatinya lewat daftar ini.
  static final _live = <String>{};

  static String _name(String path) => path.split('/').last;

  static Future<PrivateTempDir> create({Directory? base}) async {
    // mkdtemp: nama acak, 0700, dan gagal bila namanya sudah ada (juga
    // sebagai tautan), jadi tidak bisa disiapkan orang lain lebih dulu.
    final dir = await (base ?? Directory.systemTemp).absolute.createTemp(
      kPrivateDirPrefix,
    );
    final d = PrivateTempDir._(dir.path);
    _live.add(_name(d.path));
    try {
      if ((await dir.stat()).mode & 0x1ff != 0x1c0) {
        throw FileSystemException('Folder sementara tidak privat', d.path);
      }
      final marker = await d.write(kPrivateDirMarkerName, kPrivateDirMarker);
      d._marker = await File(marker).open(mode: FileMode.append);
      await d._marker!.lock(FileLock.exclusive);
      return d;
    } catch (_) {
      await d.dispose();
      rethrow;
    }
  }

  /// Berkas baru [name], 0600 sebelum isinya ditulis. Mengembalikan path-nya.
  Future<String> write(String name, String content) async {
    final f = File('$path/$name');
    await f.create(exclusive: true);
    await setMode(f.path, '600');
    await f.writeAsString(content, flush: true);
    return f.path;
  }

  /// Hapus foldernya. Tautan di dalamnya dihapus sebagai tautan.
  Future<void> dispose() => _disposing ??= () async {
    try {
      await Directory(path).delete(recursive: true);
    } on FileSystemException {
      // Sisanya disapu saat app mulai lagi.
    }
    try {
      await _marker?.close();
    } on FileSystemException {
      // Kuncinya lepas paling lambat saat proses selesai.
    }
    _live.remove(_name(path));
  }();

  /// Hapus folder buatan app yang prosesnya sudah mati. Yang bukan folder,
  /// bukan milik pengguna ini, modenya lain, atau tanpa penanda dan kunci
  /// yang bisa diambil, dibiarkan. Tidak pernah melempar.
  static Future<void> sweep({Directory? base}) async {
    final root = (base ?? Directory.systemTemp).absolute.path;
    final List<String> found;
    try {
      final uid = await Process.run('/usr/bin/id', ['-u']);
      // Pemilik tidak bisa ditanyakan lewat dart:io; `find` tidak mengikuti
      // tautan di bawah [root].
      final r = await Process.run('/usr/bin/find', [
        '-H', root, '-mindepth', '1', '-maxdepth', '1', '-type', 'd', //
        '-name', '$kPrivateDirPrefix*', '-user', '${uid.stdout}'.trim(),
        '-perm', '0700', '-print0',
      ]);
      found = '${r.stdout}'.split('\x00').where((s) => s.isNotEmpty).toList();
    } on ProcessException {
      return;
    }
    for (final path in found) {
      if (_live.contains(_name(path))) continue;
      try {
        await _sweepOne(Directory(path));
      } on FileSystemException {
        // Masih dipakai atau tidak bisa dihapus: biarkan.
      }
    }
  }

  static Future<void> _sweepOne(Directory dir) async {
    final marker = '${dir.path}/$kPrivateDirMarkerName';
    if (await FileSystemEntity.type(marker, followLinks: false) !=
            FileSystemEntityType.file ||
        await File(marker).readAsString() != kPrivateDirMarker) {
      return;
    }
    final lock = await File(marker).open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive); // melempar bila prosesnya hidup
      // App tidak pernah membuat subfolder, jadi tidak menghapus rekursif.
      var empty = true;
      await for (final e in dir.list(followLinks: false)) {
        if (e.path == marker || _name(e.path) == kPrivateDirMarkerName) {
          continue;
        }
        if (e is Directory) {
          empty = false;
        } else {
          await e.delete();
        }
      }
      if (!empty) return;
      await File(marker).delete();
      await dir.delete();
    } finally {
      await lock.close();
    }
  }
}

/// dart:io tidak punya chmod.
Future<void> setMode(String path, String mode) async {
  final r = await Process.run('/bin/chmod', [mode, path]);
  if (r.exitCode != 0) {
    throw FileSystemException('Izin berkas tidak bisa diatur', path);
  }
}
