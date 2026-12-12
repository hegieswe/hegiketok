// Pengaman: pengujian tidak boleh menyentuh ~/.kube sungguhan. Aksesnya
// ditolak, dan tes yang mencobanya GAGAL walau galatnya ditelan kode app
// (pembaca kubeconfig mengubah galat berkas menjadi "berkas bermasalah").
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/shell_env.dart';

/// Pelanggaran pada tes yang sedang berjalan.
final kubeViolations = <String>[];

String get realKubeDir => '${Platform.environment['HOME']}/.kube';

/// Catat lalu lempar.
Never kubeViolation(String what) {
  kubeViolations.add(what);
  throw StateError(what);
}

void _check(String path) {
  if (path == realKubeDir || path.startsWith('$realKubeDir/')) {
    kubeViolation('Pengujian mencoba mengakses ~/.kube sungguhan.');
  }
}

base class KubeGuard extends IOOverrides {
  @override
  File createFile(String path) {
    _check(path);
    return super.createFile(path);
  }

  @override
  Directory createDirectory(String path) {
    _check(path);
    return super.createDirectory(path);
  }
}

void installKubeGuard() {
  IOOverrides.global = KubeGuard();
  onLoginShellStart = () => kubeViolation(
    'Pengujian mencoba menjalankan shell login sungguhan.',
  );
  setUp(kubeViolations.clear);
  tearDown(() {
    final found = [...kubeViolations];
    kubeViolations.clear();
    if (found.isNotEmpty) fail(found.join('\n'));
  });
}
