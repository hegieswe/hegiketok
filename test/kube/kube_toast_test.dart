// Pemberitahuan kube hanya menggantikan miliknya sendiri, bukan pemberitahuan
// lain app yang sedang tampil.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/resource_summary.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

void main() {
  Future<BuildContext> host(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: const Scaffold(body: SizedBox.expand()),
      ),
    );
    return tester.element(find.byType(Scaffold));
  }

  testWidgets('kubeToast tidak menutup pemberitahuan lain yang sedang tampil', (
    tester,
  ) async {
    final c = await host(tester);
    ScaffoldMessenger.of(c).showSnackBar(
      const SnackBar(
        content: Text('pembaruan tersedia'),
        duration: Duration(seconds: 30),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('pembaruan tersedia'), findsOneWidget);
    kubeToast(c, 'aksi selesai');
    await tester.pumpAndSettle();
    expect(find.text('pembaruan tersedia'), findsOneWidget);
    ScaffoldMessenger.of(c).hideCurrentSnackBar();
    await tester.pumpAndSettle();
    expect(find.text('aksi selesai'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  });

  testWidgets('kubeToast berikutnya menggantikan yang sebelumnya', (
    tester,
  ) async {
    final c = await host(tester);
    kubeToast(c, 'pertama', duration: const Duration(seconds: 30));
    await tester.pumpAndSettle();
    expect(find.text('pertama'), findsOneWidget);
    kubeToast(c, 'kedua');
    await tester.pumpAndSettle();
    expect(find.text('pertama'), findsNothing);
    expect(find.text('kedua'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  });

  testWidgets('OwnSnack.hide hanya menutup miliknya', (tester) async {
    final c = await host(tester);
    final m = ScaffoldMessenger.of(c);
    final own = OwnSnack();
    m.showSnackBar(
      const SnackBar(content: Text('lain'), duration: Duration(seconds: 30)),
    );
    await tester.pumpAndSettle();
    own.hide(m);
    await tester.pumpAndSettle();
    expect(find.text('lain'), findsOneWidget);
    m.hideCurrentSnackBar();
    await tester.pumpAndSettle();
  });
}
