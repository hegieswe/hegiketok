// flutter_pty sungguhan di `flutter test`. Pustaka C-nya biasanya dibangun
// bersama app; di sini kode yang sama dikompilasi ke folder sementara.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_pty/flutter_pty.dart';

/// Siapkan `Pty.start`. Alasan bila tidak bisa di mesin ini; null bila siap.
Future<String?> loadRealPty() async {
  if (!Platform.isMacOS) return 'flutter_pty sungguhan hanya diuji di macOS.';
  final config = jsonDecode(
    File('.dart_tool/package_config.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final package = (config['packages'] as List)
      .cast<Map<String, dynamic>>()
      .firstWhere((p) => p['name'] == 'flutter_pty');
  final src = '${Uri.parse('${package['rootUri']}').toFilePath()}/src';
  final dir = Directory.systemTemp.createTempSync('hegi-pty');
  final cwd = Directory.current;
  try {
    Directory('${dir.path}/flutter_pty.framework').createSync();
    final ProcessResult r;
    try {
      r = await Process.run('/usr/bin/clang', [
        '-dynamiclib', '-w', '-I$src', //
        '-o', '${dir.path}/flutter_pty.framework/flutter_pty',
        '$src/flutter_pty.c',
      ]);
    } on ProcessException {
      return 'clang tidak ada, jadi flutter_pty tidak bisa dikompilasi.';
    }
    if (r.exitCode != 0) return 'flutter_pty tidak bisa dikompilasi.';
    // Dibuka dengan path relatif, sekali per proses.
    Directory.current = dir;
    final p = Pty.start('/usr/bin/true');
    await p.exitCode;
    return null;
  } finally {
    Directory.current = cwd;
    dir.deleteSync(recursive: true);
  }
}
