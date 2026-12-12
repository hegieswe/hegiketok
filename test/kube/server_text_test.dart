import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/server_text.dart';

void main() {
  Future<String> shown(WidgetTester tester, String text, double width) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: width,
            // Seperti kartu beranda: tidak boleh gagal di IntrinsicHeight.
            child: IntrinsicHeight(
              child: ServerText(text, style: const TextStyle(fontSize: 10)),
            ),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    return tester.widget<Text>(find.byType(Text)).data!;
  }

  const a = 'rancher.example.com/k8s/clusters/c-aaaa';
  const b = 'rancher.example.com/k8s/clusters/c-bbbb';

  testWidgets('sempit: bagian tengah dipotong, pembeda cluster tetap tampil', (
    tester,
  ) async {
    final sa = await shown(tester, a, 200);
    final sb = await shown(tester, b, 200);
    expect(sa, allOf(startsWith('rancher'), endsWith('…/c-aaaa')));
    expect(sb, endsWith('…/c-bbbb'));
    expect(
      tester.getSemantics(find.byType(Text)).label,
      b,
      reason: 'pembaca layar mendapat alamat utuh',
    );
  });

  testWidgets('muat, tanpa path, atau terlalu sempit → teks apa adanya', (
    tester,
  ) async {
    expect(await shown(tester, a, 700), a);
    expect(await shown(tester, 'api.example.com:6443', 60), 'api.example.com:6443');
    expect(await shown(tester, a, 30), a);
  });
}
