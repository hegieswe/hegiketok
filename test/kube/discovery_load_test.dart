// Discovery pada cluster besar/aneh (versi ganda, grup basi, jalur lama dengan
// puluhan grup) dan beban LIST: jumlah koneksi serentak, link lambat, dan tipe
// tanpa `watch`. Semua ke FakeKubeApi di 127.0.0.1.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/resource_store.dart';

import '../support/fake_kube_api.dart';

KubeResourceType crd(
  String group,
  String plural, {
  String version = 'v1',
  List<String> verbs = const ['get', 'list', 'watch'],
}) => KubeResourceType(
  group: group,
  version: version,
  kind: plural,
  plural: plural,
  namespaced: true,
  verbs: verbs,
);

Map<String, dynamic> obj(String ns, String name, {int pad = 0}) => {
  'metadata': {'name': name, 'namespace': ns},
  if (pad > 0) 'pad': 'x' * pad,
};

Future<void> until(bool Function() cond, String reason) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > const Duration(seconds: 10)) fail('Waktu habis: $reason');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late FakeKubeApi api;
  final clients = <KubeClient>[];

  setUp(() async => api = await FakeKubeApi.start());
  tearDown(() async {
    for (final c in clients) {
      c.close();
    }
    clients.clear();
    await api.close();
  });

  KubeClient client({Duration timeout = const Duration(seconds: 30)}) {
    final ctx = KubeContext(
      sourcePath: '/tes/config',
      name: 'lab',
      cluster: KubeCluster(name: 'lab', server: api.url),
      user: const KubeUser(name: 'u', token: 't'),
    );
    final creds = KubeCredentialProvider(ctx.user, env: () async => const {});
    final c = KubeClient(
      context: ctx,
      transport: KubeTransport(
        cluster: ctx.cluster,
        dial: directDialer(),
        credential: KubeCredential(token: 't'),
      ),
      credentials: creds,
      requestTimeout: timeout,
    );
    clients.add(c);
    return c;
  }

  group('versi', () {
    for (final aggregated in [true, false]) {
      test('tipe yang hanya ada di versi bukan pilihan tetap muncul '
          '(${aggregated ? 'aggregated' : 'lama'})', () async {
        api.aggregatedDiscovery = aggregated;
        api
          ..addObjects(crd('contoh.io', 'apel', version: 'v2'), [])
          ..addObjects(crd('contoh.io', 'apel', version: 'v1'), [])
          ..addObjects(crd('contoh.io', 'jeruk', version: 'v1'), []);
        final d = await client().discover();
        expect(d.byPlural('contoh.io', 'apel')?.version, 'v2');
        expect(d.byPlural('contoh.io', 'jeruk')?.version, 'v1');
        expect(
          d.types.where((t) => t.group == 'contoh.io'),
          hasLength(2),
          reason: 'satu entri per tipe',
        );
      });
    }

    test('grup "Stale" dilaporkan tidak tersedia', () async {
      api
        ..addObjects(crd('custom.metrics.k8s.io', 'x', version: 'v1beta1'), [])
        ..staleVersions.add('custom.metrics.k8s.io/v1beta1');
      final d = await client().discover();
      expect(d.unavailable, ['custom.metrics.k8s.io/v1beta1']);
      expect(d.byPlural('custom.metrics.k8s.io', 'x'), isNull);
      expect(d.byPlural('', 'pods'), isNotNull);
    });
  });

  group('jalur lama dengan 90 grup', () {
    setUp(() {
      api.aggregatedDiscovery = false;
      for (var i = 0; i < 90; i++) {
        api.addObjects(crd('g$i.contoh.io', 'r$i'), []);
      }
    });

    test('paling banyak 8 permintaan serentak; semua grup dimuat', () async {
      api.latency = const Duration(milliseconds: 5);
      final d = await client().discover();
      expect(d.types.where((t) => t.group.endsWith('contoh.io')), hasLength(90));
      expect(d.unavailable, isEmpty);
      expect(api.peakConnections, inInclusiveRange(2, 8));
    });

    test('gagal sesaat dicoba sekali lagi; yang tetap gagal dilaporkan',
        () async {
      api.failFirst['/apis/g3.contoh.io/v1'] = 1;
      api.failFirst['/apis/g7.contoh.io/v1'] = 99;
      final d = await client().discover();
      expect(d.byPlural('g3.contoh.io', 'r3'), isNotNull);
      expect(d.byPlural('g7.contoh.io', 'r7'), isNull);
      expect(d.unavailable, ['g7.contoh.io/v1']);
      expect(api.requestCount('/apis/g7.contoh.io/v1'), 2);
      expect(d.byPlural('g89.contoh.io', 'r89'), isNotNull);
    });
  });

  test('banyak namespace: LIST awal dibatasi, semuanya tetap dimuat', () async {
    final names = {for (var i = 0; i < 40; i++) 'ns-$i'};
    api.addObjects(FakeKubeApi.pods, [for (final n in names) obj(n, 'p')]);
    api.latency = const Duration(milliseconds: 5);
    final s = ResourceStore(client(), FakeKubeApi.pods, namespaces: names);
    addTearDown(s.dispose);
    await s.start();
    expect(s.items, hasLength(40));
    expect(s.failures, isEmpty);
    expect(api.peakLists, inInclusiveRange(2, 6));
    await until(() => s.live, 'semua watch');
  });

  test('store dibuang selagi mengantre: giliran tidak bocor', () async {
    api.addObjects(FakeKubeApi.pods, [obj('a', 'p')]);
    api.latency = const Duration(milliseconds: 20);
    final c = client();
    for (var i = 0; i < 5; i++) {
      final s = ResourceStore(
        c,
        FakeKubeApi.pods,
        namespaces: {for (var n = 0; n < 20; n++) 'ns-$n'},
      );
      unawaited(s.start());
      await Future<void>.delayed(const Duration(milliseconds: 5));
      s.dispose();
    }
    final last = ResourceStore(c, FakeKubeApi.pods, namespaces: {'a'});
    addTearDown(last.dispose);
    await last.start().timeout(const Duration(seconds: 5));
    expect(last.items, hasLength(1));
  });

  group('LIST di link lambat', () {
    test('selama data mengalir tidak dianggap habis waktu', () async {
      api.addObjects(FakeKubeApi.pods, [
        for (var i = 0; i < 20; i++) obj('a', 'p$i', pad: 1000),
      ]);
      // ± 600 md untuk satu halaman; batas diam 250 md.
      api.dripLists = (700, const Duration(milliseconds: 20));
      final pages = await client(
        timeout: const Duration(milliseconds: 250),
      ).listPages(FakeKubeApi.pods).toList();
      expect(pages.expand((p) => p.items), hasLength(20));
      expect(api.listLimits, [500]);
    });

    test('macet di tengah → halaman diperkecil separuh, hasil lengkap',
        () async {
      api.addObjects(FakeKubeApi.pods, [
        for (var i = 0; i < 300; i++) obj('a', 'p$i'),
      ]);
      api.stallListsAbove = 130;
      final pages = await client(
        timeout: const Duration(milliseconds: 150),
      ).listPages(FakeKubeApi.pods).toList();
      expect(pages.expand((p) => p.items), hasLength(300));
      expect(api.listLimits, [500, 250, 125, 125, 125]);
    });

    test('tetap macet → gagal "tidak merespons", tanpa mengulang terus',
        () async {
      api.addObjects(FakeKubeApi.pods, [obj('a', 'p')]);
      api.stallListsAbove = 0;
      await expectLater(
        client(
          timeout: const Duration(milliseconds: 60),
        ).listPages(FakeKubeApi.pods).toList(),
        throwsA(
          isA<KubeFailure>().having(
            (f) => f.kind,
            'kind',
            KubeFailureKind.unreachable,
          ),
        ),
      );
      expect(api.listLimits.length, lessThanOrEqualTo(4));
    });

    test('dibatalkan di tengah body → koneksinya ditutup', () async {
      api.addObjects(FakeKubeApi.pods, [obj('a', 'p')]);
      api.stallListsAbove = 1;
      final sub = client().listPages(FakeKubeApi.pods).listen((_) {});
      await until(() => api.listLimits.isNotEmpty, 'LIST');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      unawaited(sub.cancel());
      await until(() => api.stalledConnectionsClosed == 1, 'ditutup');
    });
  });

  group('tipe tanpa watch', () {
    final noWatch = crd('contoh.io', 'diam', verbs: const ['get', 'list']);

    test('tidak di-watch; disegarkan berkala dan atas permintaan', () async {
      api.addObjects(noWatch, [obj('a', 'satu')]);
      final s = ResourceStore(
        client(),
        noWatch,
        pollInterval: const Duration(milliseconds: 80),
      );
      addTearDown(s.dispose);
      await s.start();
      expect(s.polled, isTrue);
      expect(s.live, isFalse);
      expect(s.failures, isEmpty);
      expect(s.staleSince, isNull);
      api.addObjects(noWatch, [obj('a', 'dua')]);
      await until(() => s.items.length == 2, 'berkala');
      s.pause();
      final n = api.listLimits.length;
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(api.listLimits, hasLength(n), reason: 'dijeda');
      s.resume();
      await until(() => api.listLimits.length > n, 'lanjut');
      expect(
        api.requestUris.where((u) => u.queryParameters.containsKey('watch')),
        isEmpty,
      );
    });

    test('405 saat watch → beralih ke penyegaran berkala, bukan galat',
        () async {
      final type = crd('contoh.io', 'bohong');
      api
        ..addObjects(type, [obj('a', 'satu')])
        ..rejectWatch.add('bohong');
      final s = ResourceStore(
        client(),
        type,
        pollInterval: const Duration(milliseconds: 80),
      );
      addTearDown(s.dispose);
      await s.start();
      await until(() => s.polled, '405');
      api.addObjects(type, [obj('a', 'dua')]);
      await until(() => s.items.length == 2, 'berkala');
      expect(s.failures, isEmpty);
    });

    test('verb tidak diketahui → tetap di-watch', () async {
      final type = crd('contoh.io', 'polos', verbs: const []);
      api.addObjects(crd('contoh.io', 'polos'), [obj('a', 'satu')]);
      final s = ResourceStore(client(), type);
      addTearDown(s.dispose);
      await s.start();
      await until(() => s.live, 'live');
      expect(s.polled, isFalse);
    });
  });
}
