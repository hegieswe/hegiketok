// Dijalankan otomatis untuk setiap berkas tes: memasang pengaman yang membuat
// ~/.kube milik pengguna mustahil dibaca dari pengujian.
import 'dart:async';

import 'support/kube_guard.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  installKubeGuard();
  await testMain();
}
