// Folder sementara milik tes tetap dihapus bila pemeriksaannya gagal, dan
// kegagalan itu yang dilaporkan.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/fake_kubectl_terminal.dart';
import 'support/temp_dir.dart';

void main() {
  test('KubectlLab: sisa berkas tetap dilaporkan, foldernya hilang', () {
    final lab = KubectlLab();
    addTearDown(lab.delete);
    Directory('${lab.work.path}/hegiketok-kubectl-x').createSync();
    expect(
      lab.dispose,
      throwsA(
        isA<TestFailure>().having(
          (f) => f.message,
          'message',
          contains('berkas sementara tertinggal'),
        ),
      ),
    );
    expect(lab.root.existsSync(), isFalse);
  });

  test('thenDelete: folder hilang, kegagalan asli diteruskan', () async {
    final dir = Directory.systemTemp.createTempSync('hegi-temp-dir');
    addTearDown(() => deleteTemp(dir));
    File('${dir.path}/isi').createSync();
    await expectLater(
      thenDelete(dir, () => throw StateError('asli')),
      throwsStateError,
    );
    expect(dir.existsSync(), isFalse);
  });

  test('penghapusan yang gagal tidak menutupi kegagalan asli, tetapi '
      'dilaporkan bila pemeriksaannya lulus', () async {
    final dir = Directory.systemTemp.createTempSync('hegi-temp-dir');
    void mode(String m) => Process.runSync('/bin/chmod', [m, dir.path]);
    addTearDown(() {
      mode('700');
      deleteTemp(dir);
    });
    File('${dir.path}/isi').createSync();
    mode('500'); // isinya tidak bisa dihapus
    await expectLater(
      thenDelete(dir, () => throw StateError('asli')),
      throwsStateError,
    );
    await expectLater(
      thenDelete(dir, () {}),
      throwsA(isA<FileSystemException>()),
    );
  }, skip: Platform.isWindows ? 'memakai chmod' : null);
}
