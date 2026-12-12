import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/stale_cluster_dialog.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

KubeContext _ctx(String server, {bool insecure = false, String? proxy}) =>
    KubeContext(
      sourcePath: '/cfg/x',
      name: 'toko',
      cluster: KubeCluster(
        name: 'toko',
        server: Uri.parse(server),
        insecureSkipTlsVerify: insecure,
        proxyUrl: proxy == null ? null : Uri.parse(proxy),
      ),
      user: const KubeUser(name: 'u', token: 't'),
    );

void main() {
  final http = find.textContaining('tanpa enkripsi (http)');
  final tls = find.textContaining('insecure-skip-tls-verify');

  testWidgets('perlindungan koneksi yang melemah disebut tersendiri', (
    tester,
  ) async {
    Future<void> show(KubeContext old, KubeContext current, bool tab) async {
      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          theme: AppTheme.dark,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showStaleClusterDialog(
                context,
                old: old,
                current: current,
                protection: ProtectionLevel.careful,
                connectedTab: tab,
              ),
              child: const Text('buka'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('buka'));
      await tester.pumpAndSettle();
    }

    final good = _ctx('https://a.example');
    for (final tab in [true, false]) {
      await show(good, _ctx('http://a.example'), tab);
      expect(http, findsOneWidget);
      expect(tls, findsNothing);

      await show(good, _ctx('https://a.example', insecure: true), tab);
      expect(http, findsNothing);
      expect(tls, findsOneWidget);

      // Sudah begitu sebelumnya, atau malah membaik: tidak ada baris baru.
      await show(
        _ctx('http://a.example', insecure: true),
        _ctx('http://b.example', insecure: true),
        tab,
      );
      expect(http, findsNothing);
      expect(tls, findsNothing);
      await show(_ctx('https://a.example', insecure: true), good, tab);
      expect(tls, findsNothing);
    }
  });
}
