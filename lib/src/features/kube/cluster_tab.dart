import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/cluster_session.dart';
import '../../kube/kube_providers.dart';
import '../../session/link_state.dart';
import '../../session/workspace_tab.dart';
import 'cluster_settings_dialog.dart';
import 'cluster_view.dart';

/// Tab workspace untuk satu konteks Kubernetes. Menyambung saat dibuat (yaitu
/// saat pengguna membuka cluster), memutus semuanya saat ditutup.
class ClusterTab implements WorkspaceTab {
  ClusterTab(this.session) {
    unawaited(session.connect());
  }

  final ClusterSession session;

  @override
  String get title => session.context.name;

  @override
  IconData get icon => Icons.hub_outlined;

  // Keadaan nyata sesi, juga SETELAH tersambung: terowongan putus, server tak
  // terjangkau, atau kredensial ditolak.
  late final DerivedLink _link = DerivedLink(() => session.link, [session]);

  @override
  ValueListenable<LinkState> get link => _link;

  @override
  Widget build(BuildContext context) => Consumer(
    builder: (context, ref, _) {
      // Ditonton agar pita/bingkai ikut berubah setelah pengaturan disimpan.
      ref.watch(clusterSettingsProvider);
      final settings = ref.read(clusterSettingsProvider.notifier);
      final globalReadOnly = ref.watch(globalReadOnlyProvider);
      // Sambung ulang bisa mengganti konteks sesi (mis. server baru yang
      // disetujui): tingkat perlindungannya ikut konteks yang dipakai.
      return ListenableBuilder(
        listenable: session,
        builder: (context, _) => ClusterView(
          session: session,
          settings: settings.forContext(session.context),
          globalReadOnly: globalReadOnly,
          onOpenSettings: () =>
              showClusterSettingsDialog(context, session.context),
        ),
      );
    },
  );

  @override
  void dispose() {
    _link.dispose(); // lepas pendengar sebelum sesi (dan progresnya) dibuang
    session.dispose();
  }
}
