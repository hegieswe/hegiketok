import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'src/app.dart';
import 'src/features/settings/settings_providers.dart';
import 'src/kube/kubectl_context.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final prefs = await SharedPreferences.getInstance();

  runApp(
    ProviderScope(
      overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
      child: const HegiKetokApp(),
    ),
  );
  // Sisa berkas terminal kubectl dari app yang mati mendadak. Di latar
  // belakang; kegagalannya tidak penting bagi yang lain.
  unawaited(KubectlContext.sweep().catchError((_) {}));
}
