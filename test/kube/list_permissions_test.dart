import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/list_permissions.dart';

import '../support/fake_kube_api.dart';

void main() {
  const pods = FakeKubeApi.pods, jobs = FakeKubeApi.jobs;

  test('pemeriksaan berjalan tidak diulang; antrean lama dibuang', () async {
    final calls = <String>[];
    final pending = <Completer<bool>>[];
    var changes = 0;
    final p = ListPermissions(
      (KubeResourceType t, String? ns) {
        calls.add('${t.plural}|$ns');
        pending.add(Completer());
        return pending.last.future;
      },
      onChanged: () => changes++,
      concurrency: 2,
    );
    p.request([(pods, 'a'), (jobs, 'a'), (pods, 'lama')]);
    expect(calls, ['pods|a', 'jobs|a']);

    // Pilihan berganti cepat: yang berjalan dipakai ulang, yang belum
    // dimulai dan tak dibutuhkan lagi dibuang.
    p.request([(pods, 'a'), (jobs, 'a'), (pods, 'b')]);
    p.request([(pods, 'a'), (jobs, 'a'), (pods, 'b')]);
    expect(calls, hasLength(2));

    pending[0].complete(false);
    pending[1].completeError(StateError('tak terjawab'));
    await pumpEventQueue();
    expect(calls, ['pods|a', 'jobs|a', 'pods|b']);
    pending[2].complete(true);
    await pumpEventQueue();
    expect(p.denied(pods, 'a'), isTrue);
    expect(p.denied(jobs, 'a'), isFalse); // galat = tidak tahu = boleh
    expect(p.denied(pods, 'lama'), isFalse);
    expect(changes, 1);

    p.request([(pods, 'a')]); // sudah di-cache
    expect(calls, hasLength(3));
  });

  test('dispose: hasil yang datang belakangan diabaikan', () async {
    final c = Completer<bool>();
    var changes = 0;
    final p = ListPermissions((_, _) => c.future, onChanged: () => changes++);
    p.request([(pods, null)]);
    p.dispose();
    c.complete(false);
    await pumpEventQueue();
    expect(changes, 0);
  });
}
