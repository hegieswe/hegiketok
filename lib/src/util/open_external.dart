import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Buka alamat atau berkas [target] dengan program bawaan sistem.
Future<void> openExternally(String target) async {
  if (target.isEmpty) return;
  if (Platform.isMacOS) {
    await Process.run('open', [target]);
  } else if (Platform.isLinux) {
    await Process.run('xdg-open', [target]);
  } else if (Platform.isWindows) {
    await Process.run('cmd', ['/c', 'start', '', target]);
  }
}

/// [openExternally], bisa diganti di pengujian supaya tidak ada peramban
/// sungguhan yang terbuka.
final externalOpenerProvider = Provider<Future<void> Function(String target)>(
  (_) => openExternally,
);
