import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../session/link_state.dart';
import '../../session/terminal_session.dart';
import '../../session/workspace_tab.dart';
import '../ssh/ssh_session_view.dart';
import '../ssh/ssh_terminal_session.dart';
import 'session_view.dart';

/// Membungkus sebuah [TerminalSession] (lokal atau SSH) sebagai [WorkspaceTab].
class TerminalTab implements WorkspaceTab {
  TerminalTab(this.session) {
    final s = session;
    _link = DerivedLink(_compute, [
      s.connected,
      if (s is SshTerminalSession) s.failure,
    ]);
  }

  final TerminalSession session;
  late final DerivedLink _link;

  // Tersambung → tersambung; ada kegagalan tercatat → gagal; selain itu
  // (baru dibuka, atau sedang menyambung ulang) → menyambung.
  LinkState _compute() {
    final s = session;
    if (s.connected.value) return LinkState.connected;
    if (s is SshTerminalSession && s.failure.value != null) {
      return LinkState.failed;
    }
    return LinkState.connecting;
  }

  @override
  String get title => session.title;

  @override
  IconData get icon =>
      session.isLocal ? Icons.terminal_rounded : Icons.cloud_outlined;

  @override
  ValueListenable<LinkState> get link => _link;

  @override
  Widget build(BuildContext context) {
    final s = session;
    if (s is SshTerminalSession) return SshSessionView(session: s);
    return SessionView(session.terminal);
  }

  @override
  void dispose() {
    _link.dispose(); // lepas pendengar sebelum sesi dibuang
    session.dispose();
  }
}
