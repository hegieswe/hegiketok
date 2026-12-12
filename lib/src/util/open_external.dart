import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

Future<void> _openExternally(String target) async {
  assert(
    !Platform.environment.containsKey('FLUTTER_TEST'),
    'Ganti externalOpenerProvider di tes ini.',
  );
  if (target.isEmpty) return;
  if (Platform.isMacOS) {
    await Process.run('open', [target]);
  } else if (Platform.isLinux) {
    await Process.run('xdg-open', [target]);
  } else if (Platform.isWindows) {
    await Process.run('cmd', ['/c', 'start', '', target]);
  }
}

/// Buka alamat atau berkas dengan program bawaan sistem. Satu-satunya jalan ke
/// sana, supaya tes bisa menggantinya dan tidak pernah membuka peramban
/// sungguhan.
final externalOpenerProvider = Provider<Future<void> Function(String target)>(
  (_) => _openExternally,
);
