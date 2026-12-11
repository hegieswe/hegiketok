// Sesi tiruan untuk tinjauan visual: tampil seperti sesi nyata tanpa jaringan.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:nexus_term/src/features/ssh/ssh_terminal_session.dart';
import 'package:nexus_term/src/models/ssh_credentials.dart';
import 'package:nexus_term/src/session/terminal_session.dart';
import 'package:nexus_term/src/ssh/ssh_connector.dart';
import 'package:nexus_term/src/ssh/ssh_errors.dart';
import 'package:xterm/xterm.dart';

/// Sesi SSH yang "sudah tersambung" dengan isi terminal contoh.
class DemoConnectedSsh extends SshTerminalSession {
  DemoConnectedSsh(super.credentials,
      {super.label, super.persistent, String? screen}) {
    progress.finish();
    terminal.write(screen ?? demoShell(credentials.username, label ?? 'host'));
  }

  final ValueNotifier<bool> _on = ValueNotifier(true);

  @override
  ValueListenable<bool> get connected => _on;

  @override
  void start() {}
}

/// Sesi SSH yang gagal login (penolakan disimulasikan, alurnya asli).
SshTerminalSession demoFailedSsh(SshCredentials c, {String? label}) =>
    SshTerminalSession(c, label: label, connect: (creds, progress) async {
      final t = progress.begin('Menghubungkan ke ${creds.host}:${creds.port}');
      progress.complete(t);
      final a = progress.begin('Autentikasi ${creds.username}@${creds.host}');
      final e = Exception('SSHAuthFailError(All authentication methods failed)');
      progress.fail(a, describeSshError(e, credentials: creds).message);
      throw e;
    })
      ..start();

/// Sesi SSH yang masih menyambung (tak pernah selesai).
SshTerminalSession demoConnectingSsh(SshCredentials c, {String? label}) =>
    SshTerminalSession(c, label: label, connect: (creds, progress) {
      progress.begin('Menghubungkan ke ${creds.host}:${creds.port}');
      return Completer<SshConnection>().future;
    })
      ..start();

/// Terminal lokal tiruan.
class DemoLocalSession implements TerminalSession {
  DemoLocalSession() {
    terminal.write('\x1b[1;32m➜\x1b[0m  \x1b[1;36m~/proyek/hegiketok\x1b[0m '
        '\x1b[34mgit:(\x1b[31mmain\x1b[34m)\x1b[0m flutter test\r\n'
        '00:07 +285: All tests passed!\r\n'
        '\x1b[1;32m➜\x1b[0m  \x1b[1;36m~/proyek/hegiketok\x1b[0m '
        '\x1b[34mgit:(\x1b[31mmain\x1b[34m)\x1b[0m ');
  }

  @override
  final Terminal terminal = Terminal(maxLines: 1000);

  final ValueNotifier<bool> _on = ValueNotifier(true);

  @override
  ValueListenable<bool> get connected => _on;

  @override
  bool get isLocal => true;

  @override
  String get title => 'Local';

  @override
  set onUserInput(void Function(String data)? cb) {}

  @override
  void start() {}

  @override
  void writeInput(String data) {}

  @override
  void dispose() => _on.dispose();
}

/// Isi layar contoh: prompt + beberapa perintah dengan warna ANSI.
String demoShell(String user, String host) {
  final p = '\x1b[1;32m$user@$host\x1b[0m:\x1b[1;34m~\x1b[0m\$ ';
  return [
    'Welcome to Ubuntu 24.04.1 LTS (GNU/Linux 6.8.0-48-generic x86_64)',
    '',
    ' System load:  0.42               Processes:             187',
    ' Usage of /:   41.3% of 77.35GB   Users logged in:       1',
    ' Memory usage: 58%                IPv4 address for eth0: 10.0.1.11',
    '',
    'Last login: Mon Nov 23 09:12:44 2026 from 10.0.0.4',
    '${p}docker ps --format "table {{.Names}}\\t{{.Status}}\\t{{.Ports}}"',
    'NAMES     STATUS        PORTS',
    'api       Up 3 days     0.0.0.0:8080->8080/tcp',
    'worker    Up 3 days',
    'redis     Up 12 days    6379/tcp',
    '${p}systemctl is-active nginx postgresql',
    '\x1b[32mactive\x1b[0m',
    '\x1b[31minactive\x1b[0m',
    '${p}tail -n 3 /var/log/nginx/access.log',
    '10.0.0.4 - - [23/Nov/2026:09:41:07 +0700] "GET /healthz HTTP/1.1" \x1b[32m200\x1b[0m 2',
    '10.0.0.9 - - [23/Nov/2026:09:41:09 +0700] "POST /api/v1/orders HTTP/1.1" \x1b[32m201\x1b[0m 512',
    '10.0.0.9 - - [23/Nov/2026:09:41:12 +0700] "GET /api/v1/orders/42 HTTP/1.1" \x1b[33m404\x1b[0m 87',
    p,
  ].join('\r\n');
}
