// Dialog "Percayai sertifikat ini", alurnya dari panel gagal tersambung, dan
// tombol hapus sematan di pengaturan cluster.
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/data/host_providers.dart';
import 'package:nexus_term/src/features/kube/certificate_pin_dialog.dart';
import 'package:nexus_term/src/features/kube/cluster_settings_dialog.dart';
import 'package:nexus_term/src/features/kube/cluster_view.dart';
import 'package:nexus_term/src/features/settings/settings_providers.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fakes.dart';
import '../support/kube_view_fixtures.dart';

const _fp =
    '3A:9F:12:C4:7B:E0:55:8D:21:6A:F3:0C:99:B4:1E:72:'
    'D8:45:0B:EE:63:17:A2:5C:F9:80:3D:C6:4F:11:B7:2E';

final _start = DateTime.utc(2026, 1, 10);
final _end = _start.add(const Duration(days: 3650));

/// Penolakan "hanya 825 hari" seperti yang dibuat transport.
KubeCertificateRefusal _offer() => KubeCertificateRefusal(
  'Sertifikat API server berlaku 3650 hari.',
  host: 'api.lab.test',
  subject: '/CN=kube-apiserver',
  start: _start,
  end: _end,
  fingerprint: _fp,
  server: _server,
);

const _server = 'https://api.lab.test:6443';

/// Penolakan karena sidik jari berbeda dari yang tersemat.
KubeCertificateRefusal _refusal({required String pinned}) {
  final d = decideServerCertificate(
    der: const [0x30, 0x00],
    subject: '/CN=kube-apiserver',
    start: _start,
    end: _end,
    anchors: const [],
    host: 'api.lab.test',
    macOS: true,
    pinned: pinned,
    now: DateTime.utc(2026, 6, 1),
  );
  return (d as CertificateRefused).reason! as KubeCertificateRefusal;
}

Future<void> _pumpButton(
  WidgetTester tester,
  void Function(BuildContext context) onPressed,
) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(800, 520);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.dark,
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => onPressed(context),
            child: const Text('buka'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('buka'));
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(useRealHttpForFakeApi);

  group('panel gagal tersambung', () {
    final ctx = KubeContext(
      sourcePath: '/cfg/lab',
      name: 'lab',
      cluster: KubeCluster(
        name: 'lab',
        server: Uri.parse('https://api.lab.test:6443'),
      ),
      user: const KubeUser(name: 'u', token: 'tok'),
    );

    /// Sesi yang API server-nya menolak dengan [refusal] (tanpa jaringan).
    Future<ClusterSession> failing(
      WidgetTester tester,
      KubeCertificateRefusal refusal, {
      void Function(KubeCertificateRefusal)? onTrust,
    }) async {
      final s = ClusterSession(
        ctx,
        ClusterSettings(contextKey: ctx.key),
        openSsh: (_, _) => throw StateError('tidak ada SSH di tes'),
        environment: () async => const {},
        dialer: (_, _) => (host, port) async => throw refusal,
      );
      addTearDown(s.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 520);
      addTearDown(tester.view.reset);
      unawaited(s.connect());
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: ClusterView(
              session: s,
              settings: s.settings,
              onTrustCertificate: onTrust,
            ),
          ),
        ),
      );
      await pumpUntil(tester, () => s.failure != null, reason: 'gagal');
      await tester.pump();
      return s;
    }

    final review = find.byKey(const Key('kube.reviewCertificate'));

    testWidgets('hanya 825 hari → "Tinjau sertifikat…" membuka alurnya', (
      tester,
    ) async {
      final got = <KubeCertificateRefusal>[];
      final offer = _offer();
      final s = await failing(tester, offer, onTrust: got.add);
      expect(s.failure?.certificate, same(offer));
      expect(find.text('Tinjau sertifikat…'), findsOneWidget);
      await tester.tap(review);
      expect(got, [same(offer)]);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('sidik jari berganti → kedua sidik jari tampil, tanpa tombol '
        'percayai', (tester) async {
      final r = _refusal(pinned: _fp);
      await failing(tester, r, onTrust: (_) => fail('tidak boleh'));
      expect(review, findsNothing);
      expect(find.textContaining(_fp), findsOneWidget);
      expect(find.textContaining(r.fingerprint), findsOneWidget);
      expect(find.textContaining('hapus sematan'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  });

  test('penolakan sidik jari berbeda tidak bisa disematkan', () {
    final r = _refusal(pinned: _fp);
    expect(r.pinnable, isFalse);
    expect(describeKubeError(r).certificate?.pinnable, isFalse);
  });

  testWidgets('dialog: cluster, server, subjek, masa berlaku, SHA-256; '
      'Percayai → true', (tester) async {
    bool? result;
    await _pumpButton(tester, (context) async {
      result = await showCertificatePinDialog(
        context,
        cluster: 'lab-utama',
        server: 'api.lab.test:6443',
        certificate: _offer(),
      );
    });
    expect(find.text('Percayai sertifikat API server?'), findsOneWidget);
    expect(find.textContaining('lab-utama'), findsWidgets);
    expect(find.text('api.lab.test:6443'), findsOneWidget);
    expect(find.text('/CN=kube-apiserver'), findsOneWidget);
    expect(find.textContaining('(3650 hari)'), findsOneWidget);
    expect(find.text(fingerprintLines(_fp)), findsOneWidget);
    expect(find.textContaining('825'), findsOneWidget);
    expect(tester.takeException(), isNull, reason: 'tidak meluber di 800×520');

    await tester.tap(find.byKey(const Key('cert-pin.trust')));
    await tester.pumpAndSettle();
    expect(result, isTrue);
    expect(find.byType(CertificatePinDialog), findsNothing);
  });

  testWidgets('dialog: Batal dan tombol tutup → false', (tester) async {
    final results = <bool>[];
    Future<void> open(BuildContext context) async => results.add(
      await showCertificatePinDialog(
        context,
        cluster: 'lab',
        server: '127.0.0.1:6443',
        certificate: _offer(),
      ),
    );
    await _pumpButton(tester, open);
    // Nama yang diperiksa berbeda dari server (tls-server-name).
    expect(find.textContaining('nama diperiksa: api.lab.test'), findsOneWidget);
    await tester.tap(find.text('Batal'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('buka'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Tutup'));
    await tester.pumpAndSettle();
    expect(results, [false, false]);
  });

  group('trustCertificateFlow', () {
    testWidgets('Percayai → sidik jari disimpan, lalu sambung ulang', (
      tester,
    ) async {
      final calls = <String>[];
      await _pumpButton(
        tester,
        (context) => unawaited(
          trustCertificateFlow(
            context,
            cluster: 'lab',
            server: 'api.lab.test',
            certificate: _offer(),
            currentServer: _server,
            pin: (fp) async => calls.add('pin $fp'),
            reconnect: () => calls.add('reconnect'),
          ),
        ),
      );
      await tester.tap(find.text('Percayai sertifikat ini'));
      await tester.pumpAndSettle();
      expect(calls, ['pin $_fp', 'reconnect']);
    });

    testWidgets('Batal → tidak disimpan, tidak menyambung', (tester) async {
      final calls = <String>[];
      await _pumpButton(
        tester,
        (context) => unawaited(
          trustCertificateFlow(
            context,
            cluster: 'lab',
            server: 'api.lab.test',
            certificate: _offer(),
            currentServer: _server,
            pin: (fp) async => calls.add('pin'),
            reconnect: () => calls.add('reconnect'),
          ),
        ),
      );
      await tester.tap(find.text('Batal'));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
    });

    testWidgets('gagal disimpan → dilaporkan, tidak menyambung', (
      tester,
    ) async {
      final calls = <String>[];
      await _pumpButton(
        tester,
        (context) => unawaited(
          trustCertificateFlow(
            context,
            cluster: 'lab',
            server: 'api.lab.test',
            certificate: _offer(),
            currentServer: _server,
            pin: (fp) async => throw const KubeSettingsNotSaved(),
            reconnect: () => calls.add('reconnect'),
          ),
        ),
      );
      await tester.tap(find.text('Percayai sertifikat ini'));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      expect(find.textContaining('gagal disimpan'), findsOneWidget);
    });

    test('teks galat sematan tanpa awalan Dart', () {
      expect(
        pinFailureText(
          StateError('Cluster ini sudah menyematkan sertifikat lain.'),
        ),
        'Cluster ini sudah menyematkan sertifikat lain.',
      );
      expect(
        pinFailureText(const KubeSettingsNotSaved()),
        contains('ruang disk'),
      );
      final other = pinFailureText(Exception('secret'));
      expect(other, isNot(contains('Exception:')));
      expect(other, isNot(contains('secret')));
      expect(other, contains('coba lagi'));
    });

    testWidgets('sematan lain sudah ada (StateError) → pesannya tanpa "Bad '
        'state"', (tester) async {
      await _pumpButton(
        tester,
        (context) => unawaited(
          trustCertificateFlow(
            context,
            cluster: 'lab',
            server: 'api.lab.test',
            certificate: _offer(),
            currentServer: _server,
            pin: (fp) async => throw StateError('Cluster ini sudah X.'),
            reconnect: () {},
          ),
        ),
      );
      await tester.tap(find.text('Percayai sertifikat ini'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('gagal disimpan: Cluster ini sudah X.'),
        findsOne,
      );
      expect(find.textContaining('Bad state'), findsNothing);
    });

    testWidgets('server berubah sejak penolakan → tidak disematkan', (
      tester,
    ) async {
      final calls = <String>[];
      await _pumpButton(
        tester,
        (context) => unawaited(
          trustCertificateFlow(
            context,
            cluster: 'lab',
            server: 'lain.lab.test',
            certificate: _offer(),
            currentServer: 'https://lain.lab.test:6443',
            pin: (fp) async => calls.add('pin'),
            reconnect: () => calls.add('reconnect'),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(CertificatePinDialog), findsNothing);
      expect(find.textContaining('berubah sejak sertifikat itu ditolak'),
          findsOneWidget);
      expect(calls, isEmpty);
    });

    testWidgets('sidik jari berbeda → dialog tidak pernah dibuka', (
      tester,
    ) async {
      final calls = <String>[];
      await _pumpButton(
        tester,
        (context) => unawaited(
          trustCertificateFlow(
            context,
            cluster: 'lab',
            server: 'api.lab.test',
            certificate: _refusal(pinned: _fp),
            currentServer: _server,
            pin: (fp) async => calls.add('pin'),
            reconnect: () => calls.add('reconnect'),
          ),
        ),
      );
      expect(find.byType(CertificatePinDialog), findsNothing);
      expect(calls, isEmpty);
    });
  });

  group('pengaturan cluster: hapus sematan', () {
    final ctx = KubeContext(
      sourcePath: '/cfg/lab',
      name: 'lab',
      cluster: KubeCluster(
        name: 'lab',
        server: Uri.parse('https://api.lab.test:6443'),
      ),
      user: const KubeUser(name: 'u'),
    );

    Future<ClusterSettingsRepository> pump(
      WidgetTester tester, {
      bool pinned = true,
    }) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      late SharedPreferences p;
      await tester.runAsync(
        () async => p = await SharedPreferences.getInstance(),
      );
      final repo = ClusterSettingsRepository(p);
      if (pinned) await tester.runAsync(() => repo.pinCertificate(ctx, _fp));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sharedPrefsProvider.overrideWithValue(p),
            hostRepositoryProvider.overrideWithValue(FakeHostRepository()),
          ],
          child: MaterialApp(
            theme: AppTheme.dark,
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showClusterSettingsDialog(context, ctx),
                  child: const Text('buka'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('buka'));
      await tester.pumpAndSettle();
      return repo;
    }

    testWidgets('sematan tampil dan bisa dihapus dengan sadar', (tester) async {
      final repo = await pump(tester);
      expect(find.text('SERTIFIKAT API SERVER'), findsOneWidget);
      expect(find.text('SHA-256\n${fingerprintLines(_fp)}'), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const Key('cluster-settings.removePin')),
      );
      await tester.tap(find.byKey(const Key('cluster-settings.removePin')));
      await tester.pumpAndSettle();
      expect(repo.certificatePin(ctx), isNull);
      expect(
        find.byKey(const Key('cluster-settings.pinRemoved')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('cluster-settings.removePin')), findsNothing);
      // Batal tidak mengembalikan sematan.
      await tester.tap(find.text('Batal'));
      await tester.pumpAndSettle();
      expect(repo.certificatePin(ctx), isNull);
    });

    testWidgets('Simpan tidak menghapus sematan', (tester) async {
      final repo = await pump(tester);
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(repo.certificatePin(ctx), _fp);
    });

    testWidgets('tanpa sematan: bagiannya tidak ada', (tester) async {
      await pump(tester, pinned: false);
      expect(find.text('SERTIFIKAT API SERVER'), findsNothing);
      expect(find.byKey(const Key('cluster-settings.removePin')), findsNothing);
    });
  });
}
