// Beranda Kubernetes: kartu konteks, lencana perlindungan, berkas rusak,
// pencarian, dialog pengaturan cluster, dan sakelar di beranda. Kubeconfig
// palsu lewat override provider — tidak ada berkas sungguhan yang dibaca dan
// tidak ada koneksi jaringan.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/data/host_providers.dart';
import 'package:nexus_term/src/features/kube/cluster_settings_dialog.dart';
import 'package:nexus_term/src/features/kube/kube_home.dart';
import 'package:nexus_term/src/features/settings/settings_providers.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_providers.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/models/ssh_host.dart';
import 'package:nexus_term/src/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/app_harness.dart';
import '../support/fakes.dart';

KubeContext kctx(
  String name, {
  String path = '/cfg/team/config',
  String server = 'https://10.0.0.1:6443',
  String? namespace,
  bool insecure = false,
  String? authProvider,
}) =>
    KubeContext(
      sourcePath: path,
      name: name,
      namespace: namespace,
      cluster: KubeCluster(
        name: name,
        server: Uri.parse(server),
        insecureSkipTlsVerify: insecure,
      ),
      user: KubeUser(name: 'u-$name', authProviderName: authProvider),
    );

final dev = kctx('dev', namespace: 'team-a');
final prod = kctx('acme-prod',
    path: '/cfg/acme/prod.yaml', server: 'https://api.acme.example:443');
final ro = kctx('audit', server: 'https://audit.example:8443');
final legacy = kctx('legacy', authProvider: 'gcp', insecure: true);

KubeconfigLoad sampleLoad() => KubeconfigLoad(
      contexts: [dev, prod, ro, legacy],
      problems: const [
        KubeconfigProblem(
          path: '/cfg/broken/rusak.yaml',
          message: 'Berkas bukan YAML yang valid, periksa sintaksnya.',
        ),
      ],
    );

const bastionHost = SshHost(
  id: 'bastion',
  label: 'bastion-jkt',
  host: 'bastion.example.com',
  username: 'ops',
);

/// Pemantau jaringan: menghitung setiap HttpClient / soket yang dibuat.
class NetSpy extends HttpOverrides {
  int clients = 0;
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    clients++;
    return super.createHttpClient(context);
  }
}

final class SocketSpy extends IOOverrides {
  int sockets = 0;
  @override
  Future<Socket> socketConnect(
    dynamic host,
    int port, {
    dynamic sourceAddress,
    int sourcePort = 0,
    Duration? timeout,
  }) {
    sockets++;
    return super.socketConnect(host, port,
        sourceAddress: sourceAddress, sourcePort: sourcePort, timeout: timeout);
  }

  @override
  Future<ConnectionTask<Socket>> socketStartConnect(
    dynamic host,
    int port, {
    dynamic sourceAddress,
    int sourcePort = 0,
  }) {
    sockets++;
    return super.socketStartConnect(host, port,
        sourceAddress: sourceAddress, sourcePort: sourcePort);
  }
}

class Env {
  Env(this.prefs);
  final SharedPreferences prefs;
  int loads = 0;
  final loadedExtras = <List<String>>[];
  final opened = <KubeContext>[];
  String? nextPick;

  ClusterSettingsRepository get repo => ClusterSettingsRepository(prefs);

  /// [base] = false bila prefs & host sudah dipasang harness app.
  List<Override> overrides(KubeconfigLoad Function() load,
          {bool base = true}) =>
      [
        if (base) ...[
          sharedPrefsProvider.overrideWithValue(prefs),
          hostRepositoryProvider
              .overrideWithValue(FakeHostRepository(hosts: [bastionHost])),
        ],
        kubeconfigLoaderProvider.overrideWithValue((extra) async {
          loads++;
          loadedExtras.add(extra);
          return load();
        }),
        kubeconfigFilePickerProvider.overrideWithValue(() async => nextPick),
      ];
}

Future<Env> pumpKubeHome(
  WidgetTester tester, {
  Map<String, Object> prefs = const {},
  KubeconfigLoad Function()? load,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 800);
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues(prefs);
  late SharedPreferences p;
  await tester.runAsync(() async => p = await SharedPreferences.getInstance());
  final env = Env(p);
  await tester.pumpWidget(ProviderScope(
    overrides: env.overrides(load ?? sampleLoad),
    child: MaterialApp(
      theme: AppTheme.dark,
      home: Scaffold(body: KubeHome(onOpen: env.opened.add)),
    ),
  ));
  await tester.pumpAndSettle();
  return env;
}

Finder card(KubeContext c) => find.byKey(Key('kube-card.${c.key}'));

Finder inCard(KubeContext c, Finder f) =>
    find.descendant(of: card(c), matching: f);

Color pillColor(WidgetTester tester, KubeContext c, String text) => tester
    .widget<KubeBadge>(inCard(c, find.widgetWithText(KubeBadge, text)))
    .color;

void main() {
  testWidgets('kartu per konteks: nama, host server, berkas asal, namespace',
      (tester) async {
    await pumpKubeHome(tester);
    for (final c in [dev, prod, ro, legacy]) {
      expect(card(c), findsOneWidget, reason: c.name);
      expect(inCard(c, find.text(c.name)), findsOneWidget);
    }
    // Tanpa skema; port hanya bila bukan 443.
    expect(inCard(dev, find.textContaining('10.0.0.1:6443')), findsOneWidget);
    expect(inCard(prod, find.textContaining('api.acme.example')),
        findsOneWidget);
    expect(find.textContaining('https://'), findsNothing);
    expect(find.textContaining(':443'), findsNothing);
    // Nama berkas saja, bukan path penuh.
    expect(inCard(prod, find.textContaining('prod.yaml')), findsOneWidget);
    expect(find.textContaining('/cfg/acme'), findsNothing);
    expect(inCard(dev, find.textContaining('team-a')), findsOneWidget);
  });

  testWidgets('lencana tingkat: Produksi merah (disarankan), Hati-hati netral, '
      'Hanya-baca biru', (tester) async {
    await pumpKubeHome(tester, prefs: {
      'kube.cluster.${Uri.encodeComponent(ro.key)}':
          '{"protection":"readOnly","protectionConfirmed":true}',
    });
    expect(pillColor(tester, prod, 'Produksi (disarankan)'), AppTheme.danger);
    expect(pillColor(tester, dev, 'Hati-hati'), AppTheme.textMuted);
    expect(pillColor(tester, ro, 'Hanya-baca'), AppTheme.info);
  });

  testWidgets('Produksi tanpa "(disarankan)" setelah dikonfirmasi',
      (tester) async {
    await pumpKubeHome(tester, prefs: {
      'kube.cluster.${Uri.encodeComponent(prod.key)}':
          '{"protection":"production","protectionConfirmed":true}',
    });
    expect(inCard(prod, find.text('Produksi')), findsOneWidget);
    expect(find.text('Produksi (disarankan)'), findsNothing);
  });

  testWidgets('berkas rusak tampil sebagai baris peringatan; kartu lain tetap',
      (tester) async {
    await pumpKubeHome(tester);
    expect(find.textContaining('rusak.yaml'), findsOneWidget);
    expect(find.textContaining('YAML yang valid'), findsOneWidget);
    expect(card(dev), findsOneWidget);
    expect(card(prod), findsOneWidget);
  });

  testWidgets('peringatan TLS tak diverifikasi & auth-provider lama',
      (tester) async {
    await pumpKubeHome(tester);
    expect(inCard(legacy, find.text('tidak aman: TLS tidak diverifikasi')),
        findsOneWidget);
    expect(inCard(legacy, find.text('auth-provider lama tidak didukung')),
        findsOneWidget);
    expect(inCard(dev, find.textContaining('tidak aman')), findsNothing);
  });

  testWidgets('chip bastion menampilkan label host SSH', (tester) async {
    await pumpKubeHome(tester, prefs: {
      'kube.cluster.${Uri.encodeComponent(dev.key)}':
          '{"protection":"careful","sshHostId":"bastion"}',
    });
    expect(inCard(dev, find.textContaining('bastion-jkt')), findsOneWidget);
    expect(inCard(prod, find.textContaining('bastion-jkt')), findsNothing);
  });

  testWidgets('cari menyaring kartu', (tester) async {
    await pumpKubeHome(tester);
    final search = find.byType(TextField).first;
    await tester.enterText(search, 'acme');
    await tester.pumpAndSettle();
    expect(card(prod), findsOneWidget);
    expect(card(dev), findsNothing);
    expect(card(ro), findsNothing);

    await tester.enterText(search, 'team-a');
    await tester.pumpAndSettle();
    expect(card(dev), findsOneWidget);
    expect(card(prod), findsNothing);

    await tester.enterText(search, 'zzz-tidak-ada');
    await tester.pumpAndSettle();
    expect(find.text('Tak ada konteks yang cocok dengan pencarian.'),
        findsOneWidget);
  });

  testWidgets('mengklik kartu memanggil onOpen', (tester) async {
    final env = await pumpKubeHome(tester);
    await tester.tap(inCard(ro, find.text('audit')));
    await tester.pumpAndSettle();
    expect(env.opened.map((c) => c.key), [ro.key]);
  });

  testWidgets('tidak ada koneksi jaringan selama beranda tampil',
      (tester) async {
    final http = NetSpy();
    final io = SocketSpy();
    final oldHttp = HttpOverrides.current;
    HttpOverrides.global = http;
    IOOverrides.global = io;
    addTearDown(() {
      HttpOverrides.global = oldHttp;
      IOOverrides.global = null;
    });
    final env = await pumpKubeHome(tester);
    await tester.enterText(find.byType(TextField).first, 'a');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Pengaturan cluster').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Batal'));
    await tester.pumpAndSettle();
    expect(http.clients, 0, reason: 'tidak ada HttpClient (KubeClient)');
    expect(io.sockets, 0, reason: 'tidak ada soket');
    expect(env.loads, 1);
  });

  testWidgets('tanpa konteks: penjelasan sumber kubeconfig + tombol tambah '
      'berkas', (tester) async {
    final env = await pumpKubeHome(tester,
        load: () => const KubeconfigLoad());
    expect(find.textContaining('~/.kube/config'), findsOneWidget);
    expect(find.textContaining('KUBECONFIG'), findsOneWidget);
    env.nextPick = '/somewhere/other.yaml';
    await tester.tap(find.text('Tambah berkas kubeconfig'));
    await tester.pumpAndSettle();
    expect(env.repo.extraKubeconfigFiles(), ['/somewhere/other.yaml']);
    expect(env.loadedExtras.last, ['/somewhere/other.yaml']);
  });

  group('dialog pengaturan cluster', () {
    Future<void> openSettings(WidgetTester tester, KubeContext c) async {
      await tester.tap(inCard(c, find.byTooltip('Pengaturan cluster')));
      await tester.pumpAndSettle();
    }

    testWidgets('menyimpan tingkat & host SSH & alamat API', (tester) async {
      final env = await pumpKubeHome(tester);
      await openSettings(tester, dev);
      expect(find.byKey(const Key('cluster-settings.level.readOnly')),
          findsOneWidget);
      await tester.tap(find.byKey(const Key('cluster-settings.level.readOnly')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('cluster-settings.sshHost')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('bastion-jkt').last);
      await tester.pumpAndSettle();

      await tester.enterText(
          find.byKey(const Key('cluster-settings.apiVia')), 'nonsense:abc');
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(find.textContaining('tidak valid'), findsOneWidget);
      expect(env.repo.forContext(dev).protection, ProtectionLevel.careful,
          reason: 'belum tersimpan karena alamat salah');

      await tester.enterText(
          find.byKey(const Key('cluster-settings.apiVia')), '10.0.0.5:6443');
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('cluster-settings.apiVia')), findsNothing,
          reason: 'dialog tertutup');

      final s = env.repo.forContext(dev);
      expect(s.protection, ProtectionLevel.readOnly);
      expect(s.sshHostId, 'bastion');
      expect(s.apiServerViaBastion, '10.0.0.5:6443');
      // Kartu ikut diperbarui.
      expect(pillColor(tester, dev, 'Hanya-baca'), AppTheme.info);
      expect(inCard(dev, find.textContaining('bastion-jkt')), findsOneWidget);
    });

    testWidgets('kembali ke koneksi langsung menghapus bastion & alamat API',
        (tester) async {
      final env = await pumpKubeHome(tester, prefs: {
        'kube.cluster.${Uri.encodeComponent(dev.key)}':
            '{"protection":"careful","sshHostId":"bastion",'
                '"apiServerViaBastion":"10.0.0.5:6443"}',
      });
      await openSettings(tester, dev);
      expect(find.byKey(const Key('cluster-settings.apiVia')), findsOneWidget);
      await tester.tap(find.byKey(const Key('cluster-settings.sshHost')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Langsung (tanpa bastion)').last);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('cluster-settings.apiVia')), findsNothing);
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      final s = env.repo.forContext(dev);
      expect(s.sshHostId, isNull);
      expect(s.apiServerViaBastion, isNull);
      expect(inCard(dev, find.textContaining('bastion-jkt')), findsNothing);
    });

    testWidgets('Konfirmasi menghapus "(disarankan)"', (tester) async {
      final env = await pumpKubeHome(tester);
      await openSettings(tester, prod);
      expect(find.textContaining('disarankan'), findsWidgets);
      await tester.tap(find.byKey(const Key('cluster-settings.confirm')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      final s = env.repo.forContext(prod);
      expect(s.protection, ProtectionLevel.production);
      expect(s.protectionConfirmed, isTrue);
      expect(find.text('Produksi (disarankan)'), findsNothing);
      expect(inCard(prod, find.text('Produksi')), findsOneWidget);
    });

    testWidgets('Batal tidak menyimpan apa pun', (tester) async {
      final env = await pumpKubeHome(tester);
      await openSettings(tester, dev);
      await tester.tap(find.byKey(const Key('cluster-settings.level.production')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Batal'));
      await tester.pumpAndSettle();
      expect(env.prefs.getKeys().where((k) => k.startsWith('kube.cluster.')),
          isEmpty);
    });
  });

  testWidgets('dialog berkas kubeconfig: tambah & hapus lalu muat ulang',
      (tester) async {
    final env = await pumpKubeHome(tester);
    final ctx = tester.element(find.byType(KubeHome));
    // ignore: unawaited_futures
    showKubeconfigFilesDialog(ctx);
    await tester.pumpAndSettle();
    env.nextPick = '/x/extra-a.yaml';
    await tester.tap(find.text('Tambah berkas…'));
    await tester.pumpAndSettle();
    env.nextPick = '/x/extra-b.yaml';
    await tester.tap(find.text('Tambah berkas…'));
    await tester.pumpAndSettle();
    expect(find.text('extra-a.yaml'), findsOneWidget);
    expect(env.repo.extraKubeconfigFiles(),
        ['/x/extra-a.yaml', '/x/extra-b.yaml']);
    await tester.tap(find.byTooltip('Hapus dari daftar').first);
    await tester.pumpAndSettle();
    expect(env.repo.extraKubeconfigFiles(), ['/x/extra-b.yaml']);
    expect(env.loadedExtras.last, ['/x/extra-b.yaml']);
  });

  group('sakelar beranda', () {
    Future<Env> pumpApp(WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      late SharedPreferences p;
      await tester
          .runAsync(() async => p = await SharedPreferences.getInstance());
      final env = Env(p);
      await pumpWorkspace(tester,
          overrides: env.overrides(sampleLoad, base: false));
      return env;
    }

    testWidgets('kubeconfig baru dibaca saat tampilan Kubernetes dibuka',
        (tester) async {
      final env = await pumpApp(tester);
      expect(env.loads, 0, reason: 'tidak dibaca saat app mulai');
      expect(find.text('Host baru'), findsOneWidget);

      await tester.tap(find.byKey(const Key('home.view.kube')));
      await tester.pumpAndSettle();
      expect(env.loads, 1);
      expect(card(dev), findsOneWidget);
      // Aksi kepala berganti.
      expect(find.text('Host baru'), findsNothing);
      expect(find.text('Muat ulang'), findsOneWidget);
      expect(find.text('Berkas kubeconfig…'), findsOneWidget);

      await tester.tap(find.text('Muat ulang'));
      await tester.pumpAndSettle();
      expect(env.loads, 2);

      // Kembali ke SSH lalu ke Kubernetes lagi: tidak dibaca ulang.
      await tester.tap(find.byKey(const Key('home.view.ssh')));
      await tester.pumpAndSettle();
      expect(find.text('Host baru'), findsOneWidget);
      expect(find.text('web-01'), findsOneWidget);
      await tester.tap(find.byKey(const Key('home.view.kube')));
      await tester.pumpAndSettle();
      expect(env.loads, 2);
    });

    testWidgets('"Berkas kubeconfig…" membuka dialog berkas', (tester) async {
      await pumpApp(tester);
      await tester.tap(find.byKey(const Key('home.view.kube')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Berkas kubeconfig…'));
      await tester.pumpAndSettle();
      expect(find.text('Tambah berkas…'), findsOneWidget);
    });

    testWidgets('jendela terkecil: tidak meluber di kedua tampilan',
        (tester) async {
      await pumpApp(tester);
      tester.view.physicalSize = const Size(800, 520);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const Key('home.view.kube')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  group('withoutMissingDefault', () {
    const missing = KubeconfigProblem(
        path: '/h/.kube/config', message: 'Berkas kubeconfig tidak ditemukan.');
    const other = KubeconfigProblem(path: '/x/extra.yaml', message: 'rusak');
    const load = KubeconfigLoad(problems: [missing, other]);

    test('~/.kube/config yang tidak ada tanpa KUBECONFIG bukan masalah', () {
      final r = withoutMissingDefault(load, home: '/h', exists: (_) => false);
      expect(r.problems, [other]);
    });

    test('KUBECONFIG diset → semua problem tetap', () {
      final r = withoutMissingDefault(load,
          home: '/h', kubeconfigEnv: '/h/.kube/config', exists: (_) => false);
      expect(r.problems, [missing, other]);
    });

    test('berkas bawaan ada tapi rusak → tetap dilaporkan', () {
      final r = withoutMissingDefault(load, home: '/h', exists: (_) => true);
      expect(r.problems, [missing, other]);
    });
  });
}
