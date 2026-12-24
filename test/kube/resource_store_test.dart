import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/resource_store.dart';

import '../support/fake_kube_api.dart';

Map<String, dynamic> _pod(String ns, String name, {String phase = 'Running'}) =>
    {
      'metadata': {'name': name, 'namespace': ns},
      'status': {'phase': phase},
    };

const _execUser = KubeUser(
  name: 'u',
  exec: KubeExecConfig(command: 'fake-login'),
);

/// Provider exec palsu: tiap jalan menghasilkan `tok-<n>`.
KubeCredentialProvider _rotatingExec() {
  var runs = 0;
  return KubeCredentialProvider(
    _execUser,
    env: () async => {},
    run: (exe, args, {environment}) async {
      runs++;
      return ProcessResult(
        1,
        0,
        jsonEncode({
          'kind': 'ExecCredential',
          'status': {'token': 'tok-$runs'},
        }),
        '',
      );
    },
  );
}

/// Tunggu sampai [cond] benar (polling), gagal setelah [timeout].
Future<void> until(
  bool Function() cond, {
  Duration timeout = const Duration(seconds: 5),
  String? reason,
}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > timeout) fail('Timeout menunggu: ${reason ?? cond}');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

List<String> _names(ResourceStore s) => [
  for (final o in s.items) (o['metadata'] as Map)['name'] as String,
];

void main() {
  late FakeKubeApi api;
  final clients = <KubeClient>[];
  final stores = <ResourceStore>[];

  KubeClient client({
    KubeCredentialProvider? credentials,
    Duration watchIdleTimeout = const Duration(seconds: 150),
  }) {
    const user = KubeUser(name: 'u', token: 'tok-1');
    final ctx = KubeContext(
      sourcePath: '/tes/config',
      name: 'fake',
      cluster: KubeCluster(name: 'fake', server: api.url),
      user: user,
    );
    final c = KubeClient(
      context: ctx,
      transport: KubeTransport(cluster: ctx.cluster, dial: directDialer()),
      credentials: credentials ?? KubeCredentialProvider(user),
      watchIdleTimeout: watchIdleTimeout,
    );
    clients.add(c);
    return c;
  }

  final backoffs = <int>[];

  ResourceStore store({
    KubeResourceType type = FakeKubeApi.pods,
    Set<String> namespaces = const {},
    KubeCredentialProvider? credentials,
    int pageSize = 500,
    Duration backoffDelay = const Duration(milliseconds: 20),
    KubeClient? using,
  }) {
    final s = ResourceStore(
      using ?? client(credentials: credentials),
      type,
      namespaces: namespaces,
      pageSize: pageSize,
      backoff: (attempt) {
        backoffs.add(attempt);
        return backoffDelay;
      },
    );
    stores.add(s);
    return s;
  }

  setUp(() async {
    api = await FakeKubeApi.start();
    backoffs.clear();
  });

  tearDown(() async {
    for (final s in stores) {
      if (!s.disposed) s.dispose();
    }
    stores.clear();
    for (final c in clients) {
      c.close();
    }
    clients.clear();
    await api.close();
  });

  group('KubeClient.listPages', () {
    test('halaman bertahap dengan satu resourceVersion', () async {
      api.addObjects(FakeKubeApi.pods, [
        for (var i = 0; i < 7; i++) _pod('default', 'p$i'),
      ]);
      final pages = await client()
          .listPages(FakeKubeApi.pods, limit: 3)
          .toList();
      expect(pages.map((p) => p.items.length), [3, 3, 1]);
      expect(pages.map((p) => p.last), [false, false, true]);
      expect(pages.map((p) => p.resourceVersion).toSet(), hasLength(1));
      expect(api.requestCount('/api/v1/pods'), 3);
    });

    test('namespace masuk ke path', () async {
      api.addObjects(FakeKubeApi.pods, [_pod('a', 'x'), _pod('b', 'y')]);
      final pages = await client()
          .listPages(FakeKubeApi.pods, namespace: 'a')
          .toList();
      expect(pages.single.items.single['metadata']['name'], 'x');
      expect(api.requestCount('/api/v1/namespaces/a/pods'), 1);
    });
  });

  group('KubeClient.watch', () {
    test(
      'mengirim watch=1, bookmark, resourceVersion, timeoutSeconds',
      () async {
        final c = client();
        final events = <KubeWatchEvent>[];
        final sub = c
            .watch(FakeKubeApi.pods, resourceVersion: api.resourceVersion)
            .listen(events.add);
        await until(() => api.activeWatches == 1);
        api.emit(FakeKubeApi.pods, _pod('default', 'w'));
        await until(() => events.isNotEmpty);
        expect(events.single.type, KubeWatchType.added);
        expect(events.single.object['metadata']['name'], 'w');
        final q = api.requestUris.last.queryParameters;
        expect(q['watch'], '1');
        expect(q['allowWatchBookmarks'], 'true');
        expect(q['resourceVersion'], isNotEmpty);
        final t = int.parse(q['timeoutSeconds']!);
        expect(t, inInclusiveRange(300, 600));
        await sub.cancel();
        await until(() => api.activeWatches == 0);
      },
    );

    test('410 pada permintaan watch → galat gone', () async {
      api.expireResourceVersion = true;
      final err = Completer<Object>();
      client()
          .watch(FakeKubeApi.pods, resourceVersion: '5')
          .listen((_) {}, onError: err.complete);
      final e = await err.future;
      expect(e, isA<KubeFailure>());
      expect((e as KubeFailure).kind, KubeFailureKind.gone);
    });

    test('baris terpecah antar-chunk dan banyak baris per chunk', () async {
      final events = await parseWatchLines(
        Stream.fromIterable([
          utf8.encode('{"type":"ADDED","object":{"metadata":{"name":"a'),
          utf8.encode('"}}}\n{"type":"DELETED","object":{"metadata":'),
          utf8.encode('{"name":"b"}}}\n\n{"type":"BOOKMARK","object":{}}\n'),
          // Karakter multi-byte terbelah di batas chunk.
          utf8
              .encode('{"type":"MODIFIED","object":{"metadata":{"name":"é')
              .sublist(0, 51),
          [
            ...utf8
                .encode('{"type":"MODIFIED","object":{"metadata":{"name":"é')
                .sublist(51),
            ...utf8.encode('"}}}\n'),
          ],
        ]),
      ).toList();
      expect(events.map((e) => e.type), [
        KubeWatchType.added,
        KubeWatchType.deleted,
        KubeWatchType.bookmark,
        KubeWatchType.modified,
      ]);
      expect(events.first.object['metadata']['name'], 'a');
      expect(events.last.object['metadata']['name'], 'é');
    });
  });

  group('ResourceStore', () {
    test('20.000 pod: bertahap, < 3 dtk, 40 LIST + 1 WATCH', () async {
      api.addObjects(FakeKubeApi.pods, [
        for (var i = 0; i < 20000; i++) _pod('ns${i % 50}', 'pod-$i'),
      ]);
      final s = store();
      final seen = <int>[];
      s.addListener(() => seen.add(s.items.length));
      final sw = Stopwatch()..start();
      await s.start();
      sw.stop();
      expect(s.items, hasLength(20000));
      expect(sw.elapsed, lessThan(const Duration(seconds: 3)));
      expect(s.complete, isTrue);
      expect(s.loading, isFalse);
      expect(s.failure, isNull);
      expect(
        seen.where((n) => n > 0 && n < 20000),
        isNotEmpty,
        reason: 'listener harus dipanggil sebelum halaman terakhir',
      );
      await until(() => api.activeWatches == 1);
      expect(api.requestCount('/api/v1/pods'), 41);
      // Urut nama lalu namespace.
      final names = _names(s);
      final sorted = [...names]..sort();
      expect(names, sorted);
    });

    test('ADDED/MODIFIED/DELETED mengubah items', () async {
      api.addObjects(FakeKubeApi.pods, [_pod('default', 'b')]);
      final s = store();
      await s.start();
      await until(() => api.activeWatches == 1);
      api.emit(FakeKubeApi.pods, _pod('default', 'a'));
      api.emit(FakeKubeApi.pods, _pod('default', 'c'));
      await until(() => s.items.length == 3);
      expect(_names(s), ['a', 'b', 'c']);
      api.emit(FakeKubeApi.pods, _pod('default', 'b', phase: 'Failed'));
      await until(() => s.items[1]['status']['phase'] == 'Failed');
      api.emit(FakeKubeApi.pods, _pod('default', 'a'), event: 'DELETED');
      await until(() => s.items.length == 2);
      expect(_names(s), ['b', 'c']);
    });

    test('kunci namespace/name: nama sama di namespace berbeda', () async {
      api.addObjects(FakeKubeApi.pods, [_pod('b', 'x'), _pod('a', 'x')]);
      final s = store();
      await s.start();
      expect(s.items.map((o) => o['metadata']['namespace']), ['a', 'b']);
    });

    test('pembaruan dikelompokkan', () async {
      final s = store();
      await s.start();
      await until(() => api.activeWatches == 1);
      var notes = 0;
      s.addListener(() => notes++);
      for (var i = 0; i < 200; i++) {
        api.emit(FakeKubeApi.pods, _pod('default', 'p$i'));
      }
      await until(() => s.items.length == 200);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(notes, lessThan(10));
    });

    test('BOOKMARK memperbarui resourceVersion tanpa notifikasi', () async {
      api.bookmarkInterval = const Duration(milliseconds: 30);
      final s = store();
      await s.start();
      await until(() => api.activeWatches == 1);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      var notes = 0;
      s.addListener(() => notes++);
      final before = s.resourceVersions[null];
      // Ubah tipe lain: rv server naik, pod tidak berubah.
      api.emit(FakeKubeApi.configMaps, {
        'metadata': {'name': 'cm', 'namespace': 'default'},
      });
      await until(() => s.resourceVersions[null] == api.resourceVersion);
      expect(s.resourceVersions[null], isNot(before));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(notes, 0);
    });

    test('410 pada watch → LIST ulang otomatis tanpa failure', () async {
      api.addObjects(FakeKubeApi.pods, [_pod('default', 'a')]);
      final s = store();
      await s.start();
      await until(() => api.activeWatches == 1);
      api.expireResourceVersion = true;
      await api.dropWatches();
      api.emit(FakeKubeApi.pods, _pod('default', 'b'));
      await until(
        () => api.requestCount('/api/v1/pods') >= 4 && api.activeWatches == 1,
      );
      await until(() => s.items.length == 2);
      expect(s.failure, isNull);
      // LIST kedua terjadi.
      expect(
        api.requestUris.where((u) => u.queryParameters['watch'] == null),
        hasLength(2),
      );
    });

    test('ERROR 410 di tengah stream → LIST ulang tanpa failure', () async {
      api.addObjects(FakeKubeApi.pods, [_pod('default', 'a')]);
      final s = store();
      await s.start();
      await until(() => api.activeWatches == 1);
      final mark = api.requestUris.length;
      await api.sendWatchError(410);
      await until(
        () => api.requestUris.length > mark && api.activeWatches == 1,
      );
      expect(s.failure, isNull);
      expect(
        api.requestUris[mark].queryParameters['watch'],
        isNull,
        reason: 'langsung LIST, bukan watch',
      );
      expect(_names(s), ['a']);
    });

    test(
      'ERROR lain di tengah stream → sambung ulang dengan backoff',
      () async {
        final s = store();
        await s.start();
        await until(() => api.activeWatches == 1);
        final mark = api.requestUris.length;
        await api.sendWatchError(500, reason: 'InternalError');
        await until(
          () => api.requestUris.length > mark && api.activeWatches == 1,
        );
        expect(api.requestUris[mark].queryParameters['watch'], '1');
        expect(backoffs, isNotEmpty);
        expect(s.failure, isNull);
      },
    );

    test(
      'watch putus → sambung ulang dengan backoff dari rv terakhir',
      () async {
        final s = store();
        await s.start();
        await until(() => api.activeWatches == 1);
        api.emit(FakeKubeApi.pods, _pod('default', 'a'));
        await until(() => s.items.length == 1);
        final lastRv = api.resourceVersion;
        await api.dropWatches();
        // Perubahan selama terputus tetap sampai lewat resourceVersion.
        api.emit(FakeKubeApi.pods, _pod('default', 'late'));
        await until(() => s.items.length == 2);
        await until(() => api.activeWatches == 1);
        final watches = api.requestUris
            .where((u) => u.queryParameters['watch'] == '1')
            .toList();
        expect(watches, hasLength(2));
        expect(watches.last.queryParameters['resourceVersion'], lastRv);
        expect(backoffs, isNotEmpty);
        expect(s.failure, isNull);
        // LIST hanya sekali.
        expect(
          api.requestUris.where((u) => u.queryParameters['watch'] == null),
          hasLength(1),
        );
      },
    );

    test('backoff bawaan: naik eksponensial, maks 30 dtk', () {
      final r = Random(1);
      final first = defaultWatchBackoff(0, r);
      expect(first, greaterThanOrEqualTo(const Duration(milliseconds: 500)));
      expect(first, lessThanOrEqualTo(const Duration(milliseconds: 1500)));
      expect(defaultWatchBackoff(3, r), greaterThan(defaultWatchBackoff(0, r)));
      for (var a = 0; a < 40; a++) {
        expect(
          defaultWatchBackoff(a, r),
          lessThanOrEqualTo(const Duration(seconds: 30)),
        );
      }
      expect(
        defaultWatchBackoff(20, r),
        greaterThan(const Duration(seconds: 15)),
      );
    });

    test('LIST terpotong → failure, items tetap; retry() memulihkan', () async {
      api.addObjects(FakeKubeApi.pods, [
        _pod('default', 'a'),
        _pod('default', 'b'),
      ]);
      final s = store();
      await s.start();
      await until(() => api.activeWatches == 1);
      // Paksa LIST ulang (410) yang terpotong.
      api.expireResourceVersion = true;
      api.truncateNextList = true;
      await api.dropWatches();
      await until(() => s.failure != null);
      expect(_names(s), ['a', 'b']);
      expect(s.complete, isFalse);
      api.emit(FakeKubeApi.pods, _pod('default', 'c'));
      await s.retry();
      expect(s.failure, isNull);
      expect(s.complete, isTrue);
      expect(_names(s), ['a', 'b', 'c']);
      await until(() => api.activeWatches == 1);
    });

    test('LIST pertama terpotong → failure; retry() memuat', () async {
      api.addObjects(FakeKubeApi.pods, [_pod('default', 'a')]);
      api.truncateNextList = true;
      final s = store();
      await s.start();
      expect(s.failure, isNotNull);
      expect(s.failure!.kind, KubeFailureKind.unreachable);
      expect(s.items, isEmpty);
      expect(api.activeWatches, 0);
      await s.retry();
      expect(_names(s), ['a']);
      expect(s.failure, isNull);
    });

    test(
      'token berganti (401 pada watch) → watch lanjut setelah invalidate',
      () async {
        api.requiredToken = 'tok-1';
        final s = store(credentials: _rotatingExec());
        await s.start();
        expect(s.failure, isNull);
        await until(() => api.activeWatches == 1);
        api.requiredToken = 'tok-2';
        await api.dropWatches();
        await until(() => api.activeWatches == 1);
        api.emit(FakeKubeApi.pods, _pod('default', 'baru'));
        await until(() => s.items.length == 1);
        expect(s.failure, isNull);
        expect(api.authorizations.last, 'Bearer tok-2');
        expect(api.authorizations, contains('Bearer tok-1'));
      },
    );

    test('beberapa namespace: satu LIST+WATCH per namespace', () async {
      api.addObjects(FakeKubeApi.pods, [
        _pod('a', 'p1'),
        _pod('b', 'p2'),
        _pod('c', 'p3'),
      ]);
      final s = store(namespaces: {'a', 'b'});
      await s.start();
      expect(_names(s), ['p1', 'p2']);
      await until(() => api.activeWatches == 2);
      expect(api.requestCount('/api/v1/namespaces/a/pods'), 2);
      expect(api.requestCount('/api/v1/namespaces/b/pods'), 2);
      expect(api.requestCount('/api/v1/pods'), 0);
      api.emit(FakeKubeApi.pods, _pod('c', 'p4'));
      api.emit(FakeKubeApi.pods, _pod('b', 'p5'));
      await until(() => s.items.length == 3);
      expect(_names(s), ['p1', 'p2', 'p5']);
    });

    test('tipe cluster-scoped mengabaikan namespaces', () async {
      final s = store(type: FakeKubeApi.namespaces, namespaces: {'a'});
      await s.start();
      expect(s.items, hasLength(2));
      expect(api.requestCount('/api/v1/namespaces'), 1);
    });

    test('dispose() menutup semua stream', () async {
      final s = store(namespaces: {'a', 'b'});
      await s.start();
      await until(() => api.activeWatches == 2);
      var notes = 0;
      s.addListener(() => notes++);
      api.emit(FakeKubeApi.pods, _pod('a', 'x'));
      s.dispose();
      await until(() => api.activeWatches == 0);
      api.emit(FakeKubeApi.pods, _pod('a', 'y'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(notes, 0);
    });

    test('dispose() saat LIST berjalan tidak melempar', () async {
      api.latency = const Duration(milliseconds: 50);
      final s = store();
      final f = s.start();
      s.dispose();
      await f;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(api.activeWatches, 0);
    });

    test('pause() menghentikan watch, resume() LIST ulang', () async {
      api.addObjects(FakeKubeApi.pods, [_pod('default', 'a')]);
      final s = store();
      await s.start();
      await until(() => api.activeWatches == 1);
      s.pause();
      await until(() => api.activeWatches == 0);
      api.emit(FakeKubeApi.pods, _pod('default', 'b'));
      api.emit(FakeKubeApi.pods, _pod('default', 'a'), event: 'DELETED');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(_names(s), ['a']);
      expect(api.activeWatches, 0);
      s.resume();
      await until(() => s.complete && api.activeWatches == 1);
      expect(_names(s), ['b']);
      expect(
        api.requestUris.where((u) => u.queryParameters['watch'] == null),
        hasLength(2),
      );
    });
    test('LIST ulang mulai: pendengar diberi tahu selagi loading (T11)',
        () async {
      api.addObjects(FakeKubeApi.pods, [_pod('default', 'a')]);
      final s = store();
      await s.start();
      await until(() => api.activeWatches == 1);
      s.pause();
      await until(() => api.activeWatches == 0);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final seen = <bool>[];
      s.addListener(() => seen.add(s.loading));
      api.dripLists = (20, const Duration(milliseconds: 40));
      s.resume();
      await until(() => seen.contains(true), reason: 'notifikasi loading');
      api.dripLists = null;
      await until(() => s.complete, reason: 'LIST selesai');
    });

    test('live/staleSince mengikuti kesehatan watch', () async {
      final s = store(backoffDelay: const Duration(milliseconds: 200));
      expect(s.live, isFalse);
      expect(s.staleSince, isNull);
      await s.start();
      await until(() => s.live);
      expect(s.staleSince, isNull);
      var notes = 0;
      s.addListener(() => notes++);
      await api.dropWatches();
      await until(() => !s.live);
      expect(s.staleSince, isNotNull);
      expect(s.failure, isNull);
      expect(s.complete, isTrue);
      await until(() => notes > 0, reason: 'perubahan live dinotifikasi');
      await until(() => s.live);
      expect(s.staleSince, isNull);
      s.pause();
      expect(s.live, isFalse);
      expect(s.staleSince, isNotNull);
    });

    test(
      'watch diam tanpa BOOKMARK → dianggap mati dan disambung ulang',
      () async {
        api.bookmarkInterval = const Duration(seconds: 30);
        final c = client(watchIdleTimeout: const Duration(milliseconds: 150));
        final s = store(using: c);
        await s.start();
        await until(() => api.activeWatches == 1);
        await until(
          () =>
              api.requestUris
                  .where((u) => u.queryParameters['watch'] == '1')
                  .length >=
              2,
          reason: 'watch kedua setelah batas diam',
        );
        expect(s.failure, isNull);
        expect(backoffs, isNotEmpty);
      },
    );

    test('BOOKMARK menjaga watch tetap hidup melewati batas diam', () async {
      api.bookmarkInterval = const Duration(milliseconds: 50);
      final c = client(watchIdleTimeout: const Duration(milliseconds: 200));
      final s = store(using: c);
      await s.start();
      await until(() => api.activeWatches == 1);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(
        api.requestUris.where((u) => u.queryParameters['watch'] == '1'),
        hasLength(1),
      );
      expect(s.live, isTrue);
    });

    test(
      '410 berulang tepat setelah LIST → LIST ulang dengan backoff',
      () async {
        api.expireAllWatches = true;
        final s = store(backoffDelay: const Duration(milliseconds: 50));
        await s.start();
        await Future<void>.delayed(const Duration(milliseconds: 400));
        final lists = api.requestUris
            .where((u) => u.queryParameters['watch'] == null)
            .length;
        expect(lists, lessThanOrEqualTo(10), reason: 'tanpa loop LIST rapat');
        expect(lists, greaterThanOrEqualTo(2));
        expect(backoffs.take(3), [0, 1, 2], reason: 'backoff naik');
        expect(s.live, isFalse);
      },
    );

    test(
      'dispose/pause saat halaman LIST berjalan lalu klien ditutup',
      () async {
        api.addObjects(FakeKubeApi.pods, [
          for (var i = 0; i < 5; i++) _pod('default', 'p$i'),
        ]);
        api.latency = const Duration(milliseconds: 100);
        final c1 = client();
        final a = store(using: c1, pageSize: 2);
        unawaited(a.start());
        await until(() => api.requestCount('/api/v1/pods') >= 1);
        a.dispose();
        c1.close();
        final c2 = client();
        final b = store(using: c2, pageSize: 2);
        unawaited(b.start());
        await until(() => api.requestCount('/api/v1/pods') >= 2);
        b.pause();
        c2.close();
        await Future<void>.delayed(const Duration(milliseconds: 300));
      },
    );

    test('satu namespace ditolak (403): lainnya tetap hidup', () async {
      api.addObjects(FakeKubeApi.pods, [_pod('a', 'p1'), _pod('b', 'p2')]);
      api.forbid('/api/v1/namespaces/b/pods');
      final s = store(namespaces: {'a', 'b'});
      await s.start();
      expect(_names(s), ['p1']);
      expect(s.failure?.kind, KubeFailureKind.forbidden);
      expect(s.failures.keys, ['b']);
      await until(() => api.activeWatches == 1);
      final aBefore = api.requestCount('/api/v1/namespaces/a/pods');
      await s.retry();
      expect(api.requestCount('/api/v1/namespaces/a/pods'), aBefore);
      expect(api.requestCount('/api/v1/namespaces/b/pods'), 2);
      expect(api.activeWatches, 1);
      expect(s.failures.keys, ['b']);
    });

    test('LIST tanpa resourceVersion → failure, tidak WATCH', () async {
      api.override('/api/v1/pods', {
        'kind': 'PodList',
        'apiVersion': 'v1',
        'metadata': <String, dynamic>{},
        'items': [_pod('default', 'a')],
      });
      final s = store();
      await s.start();
      expect(_names(s), ['a']);
      expect(s.failure, isNotNull);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(api.requestCount('/api/v1/pods'), 1);
    });
  });
}
