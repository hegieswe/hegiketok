import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/ssh_credentials.dart';
import '../../session/link_state.dart';
import '../../session/workspace_tab.dart';
import 'user_controller.dart';
import 'user_view.dart';

/// Tab workspace yang menampilkan daftar user sistem sebuah server.
class UserTab implements WorkspaceTab {
  UserTab(SshCredentials credentials, {required this.label})
      : controller = UserController(credentials) {
    controller.connect();
  }

  final UserController controller;
  final String label;

  @override
  String get title => 'Users · $label';

  @override
  IconData get icon => Icons.group_outlined;

  // Status tab mengikuti handshake koneksi panel ini.
  late final DerivedLink _link = DerivedLink(
      () => linkOfProgress(controller.progress), [controller.progress]);

  @override
  ValueListenable<LinkState> get link => _link;

  @override
  Widget build(BuildContext context) => UserView(controller: controller);

  @override
  void dispose() {
    _link.dispose(); // lepas pendengar sebelum controller dibuang
    controller.dispose();
  }
}
