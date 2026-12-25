import 'dart:io';

import 'package:flutter_pty/flutter_pty.dart';

/// Memulai PTY; `Pty.start`, diganti di tes.
typedef PtyStarter = Pty Function(
  String executable, {
  List<String> arguments,
  String? workingDirectory,
  Map<String, String>? environment,
  int rows,
  int columns,
  bool ackRead,
});

/// Perintah untuk [executable] dengan environment persis [environment].
///
/// flutter_pty menjalankan anaknya di atas environment app dan hanya bisa
/// menambah atau mengganti. Yang tidak ada di [environment] (mis.
/// `HELM_KUBECONTEXT`) dihapus lewat `env -u`; nilainya tidak pernah masuk ke
/// argumen, yang bisa dibaca pengguna lain di mesin ini.
(String, List<String>) exactEnvironmentCommand(
  String executable,
  List<String> arguments,
  Map<String, String> environment, {
  Map<String, String>? inherited,
}) => (
  '/usr/bin/env',
  [
    for (final name in (inherited ?? Platform.environment).keys)
      if (!environment.containsKey(name)) ...['-u', name],
    executable,
    ...arguments,
  ],
);
