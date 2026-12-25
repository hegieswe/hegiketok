// Penutupan sebelum app keluar (⌘Q): tab cluster dan shell terminal lokal
// ditutup bersamaan, dan galat salah satunya tidak menahan app.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/workspace/workspace_screen.dart';

void main() {
  test(
    'keduanya dimulai bersamaan, selesai sesudah keduanya selesai',
    () async {
      final kube = Completer<void>();
      final local = Completer<void>();
      final started = <String>[];
      var done = false;
      final closing = closeForQuit(
        () {
          started.add('kube');
          return kube.future;
        },
        () {
          started.add('lokal');
          return local.future;
        },
      ).then((_) => done = true);
      expect(started, ['kube', 'lokal']);
      kube.complete();
      await pumpEventQueue();
      expect(done, isFalse, reason: 'shell lokal belum berhenti');
      local.complete();
      await closing;
      expect(done, isTrue);
    },
  );

  test('galat salah satunya tidak menahan app keluar', () async {
    var localDone = false;
    await closeForQuit(
      () async => throw StateError('tab cluster'),
      () async => localDone = true,
    );
    expect(localDone, isTrue);
    await closeForQuit(
      () async {},
      () => Future<void>.error(Exception('shell')),
    );
  });
}
