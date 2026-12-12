// Pita tingkat perlindungan dengan nama konteks yang sangat panjang: kata
// tingkat dan nama cluster tetap terbaca, tombolnya tetap bisa dipakai.
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/protection_banner.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

void main() {
  final long = 'arn:aws:eks:ap-southeast-1:123456789012:cluster/'
      .padRight(80, 'produksi-utama-');
  const short = 'prod';

  Future<int Function()> pump(
    WidgetTester tester,
    double width,
    ProtectionBanner Function(VoidCallback onTap) banner,
  ) async {
    var taps = 0;
    tester.view
      ..physicalSize = ui.Size(width, 520)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: banner(() => taps++),
          ),
        ),
      ),
    );
    return () => taps;
  }

  for (final width in [1280.0, 800.0]) {
    for (final (what, level, suggested, changed, button) in [
      ('PRODUKSI', ProtectionLevel.production, false, false, 'Ubah'),
      ('PRODUKSI', ProtectionLevel.production, true, false, 'Tinjau'),
      ('PRODUKSI', ProtectionLevel.production, false, true, 'Tinjau'),
      ('HANYA-BACA', ProtectionLevel.readOnly, false, false, 'Ubah'),
      ('HATI-HATI', ProtectionLevel.careful, false, true, 'Tinjau'),
    ]) {
      testWidgets('$width $what, disarankan: $suggested, server berubah: '
          '$changed: nama 80 karakter tidak meluap', (tester) async {
        final taps = await pump(
          tester,
          width,
          (tap) => ProtectionBanner(
            level: level,
            contextName: long,
            suggested: suggested,
            serverChanged: changed,
            onOpenSettings: tap,
          ),
        );
        expect(tester.takeException(), isNull);
        final title = tester.getRect(find.text('$what · $long'));
        // Huruf tes selebar ukurannya (12 + 0,3): cukup untuk tingkat dan
        // paling sedikit 20 huruf nama.
        expect(title.width, greaterThan((what.length + 3 + 20) * 12.3));
        final tapped = tester.getRect(find.text(button));
        expect(tapped.right, lessThan(width));
        expect(title.right, lessThan(tapped.left));
        await tester.tap(find.text(button));
        expect(taps(), 1);
        expect(
          tester.widget<Tooltip>(find.byType(Tooltip)).message,
          contains(long),
        );
      });
    }

    testWidgets('$width nama pendek: penjelasan mendapat sisa tempat', (
      tester,
    ) async {
      await pump(
        tester,
        width,
        (tap) => ProtectionBanner(
          level: ProtectionLevel.production,
          contextName: short,
          onOpenSettings: tap,
        ),
      );
      final title = tester.getRect(find.text('PRODUKSI · $short'));
      final body = tester.getRect(find.textContaining('Perubahan harus'));
      expect(body.left, closeTo(title.right + 10, 0.1));
      expect(body.right, greaterThan(width - 100));
    });
  }
}
