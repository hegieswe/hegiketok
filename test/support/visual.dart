// Alat tinjauan visual: me-render layar app ke PNG dengan FONT ASLI (bukan
// font kotak-kotak bawaan pengujian), di luar layar, tanpa butuh izin rekam
// layar. Dipakai oleh test/visual/render_screens.dart.
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Folder keluaran PNG (bisa diganti lewat env `HEGI_SHOTS_DIR`).
String get shotsDir =>
    Platform.environment['HEGI_SHOTS_DIR'] ?? 'build/visual';

bool _fontsLoaded = false;

/// Muat font sistem macOS + ikon Material ke mesin pengujian, dengan nama
/// keluarga yang sama dengan yang dipakai app. Panggil dari `setUpAll`.
///
/// Mengembalikan false bila font sistem tidak ditemukan (mis. bukan macOS).
Future<bool> loadRealFonts() async {
  if (_fontsLoaded) return true;

  Future<bool> load(String family, List<String> candidates) async {
    final loader = FontLoader(family);
    var any = false;
    for (final path in candidates) {
      final f = File(path);
      if (!f.existsSync()) continue;
      loader.addFont(
          Future.value(ByteData.sublistView(f.readAsBytesSync())));
      any = true;
    }
    if (any) await loader.load();
    return any;
  }

  const sf = ['/System/Library/Fonts/SFNS.ttf'];
  const mono = ['/System/Library/Fonts/Menlo.ttc'];
  final flutterRoot = Platform.environment['FLUTTER_ROOT'] ?? '';
  final icons = [
    '$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  ];

  final okText = await load('.AppleSystemUIFont', sf);
  // Beberapa gaya jatuh ke keluarga bawaan platform lain saat pengujian.
  await load('Roboto', sf);
  // Teks TANPA fontFamily (gaya yang tidak mewarisi tipografi tema) di app
  // asli memakai font sistem; di mesin uji ia jatuh ke font kotak bawaan
  // ("FlutterTest", dulu "Ahem"). Font yang dimuat dinamis didahulukan, jadi
  // mendaftarkan SF dengan nama itu membuat teks semacam itu tampil seperti
  // di app asli.
  await load('FlutterTest', sf);
  await load('Ahem', sf);
  await load('Menlo', mono);
  await load('monospace', mono);
  final okIcons = await load('MaterialIcons', icons);

  _fontsLoaded = okText && okIcons;
  return _fontsLoaded;
}

/// Kunci untuk [RepaintBoundary] terluar yang akan dipotret.
final GlobalKey shotBoundaryKey = GlobalKey(debugLabel: 'shot');

/// Potret isi [shotBoundaryKey] ke `<shotsDir>/<name>.png`.
Future<File> shoot(WidgetTester tester, String name) async {
  final boundary = shotBoundaryKey.currentContext!.findRenderObject()!
      as RenderRepaintBoundary;
  late File out;
  // toImage/toByteData adalah async NYATA → harus lewat runAsync, kalau tidak
  // menggantung di zona fake-async milik testWidgets.
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2.0);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    out = File('$shotsDir/$name.png');
    out.parent.createSync(recursive: true);
    out.writeAsBytesSync(data!.buffer.asUint8List());
  });
  return out;
}
