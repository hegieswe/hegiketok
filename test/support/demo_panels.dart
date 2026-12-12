// Panel server (Docker, Services, Info, Cron, Users, SFTP) berisi DATA CONTOH
// — tanpa koneksi. Controller aslinya dipakai apa adanya; hanya datanya yang
// diisi langsung, sehingga tampilan yang dirender sama dengan app sungguhan.
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/cron/cron_controller.dart';
import 'package:nexus_term/src/features/cron/cron_service.dart';
import 'package:nexus_term/src/features/cron/cron_view.dart';
import 'package:nexus_term/src/features/docker/docker_controller.dart';
import 'package:nexus_term/src/features/docker/docker_service.dart';
import 'package:nexus_term/src/features/docker/docker_view.dart';
import 'package:nexus_term/src/features/server_info/server_info.dart';
import 'package:nexus_term/src/features/server_info/server_info_controller.dart';
import 'package:nexus_term/src/features/server_info/server_info_view.dart';
import 'package:nexus_term/src/features/services/service_controller.dart';
import 'package:nexus_term/src/features/services/service_service.dart';
import 'package:nexus_term/src/features/services/service_view.dart';
import 'package:nexus_term/src/features/sftp/file_browser.dart';
import 'package:nexus_term/src/features/sftp/sftp_dual_view.dart';
import 'package:nexus_term/src/features/users/user_controller.dart';
import 'package:nexus_term/src/features/users/user_service.dart';
import 'package:nexus_term/src/features/users/user_view.dart';
import 'package:nexus_term/src/models/ssh_credentials.dart';
import 'package:nexus_term/src/session/link_state.dart';
import 'package:nexus_term/src/session/workspace_tab.dart';

/// Tab pratinjau: membungkus widget apa pun sebagai [WorkspaceTab].
class PreviewTab implements WorkspaceTab {
  PreviewTab({
    required this.title,
    required this.icon,
    required this.builder,
    LinkState state = LinkState.connected,
    this.onDispose,
  }) : _link = ValueNotifier(state);

  @override
  final String title;

  @override
  final IconData icon;

  final WidgetBuilder builder;
  final VoidCallback? onDispose;
  final ValueNotifier<LinkState> _link;

  @override
  ValueListenable<LinkState> get link => _link;

  @override
  Widget build(BuildContext context) => builder(context);

  @override
  void dispose() {
    onDispose?.call();
    _link.dispose();
  }
}

const _dockerSample = '''
@@VER
27.3.1
@@PS
{"ID":"a1b2c3d4e5f6","Names":"api","Image":"registry.example.com/shop/api:2.14.0","State":"running","Status":"Up 3 days (healthy)","Ports":"0.0.0.0:8080->8080/tcp"}
{"ID":"b2c3d4e5f6a1","Names":"worker","Image":"registry.example.com/shop/worker:2.14.0","State":"running","Status":"Up 3 days","Ports":""}
{"ID":"c3d4e5f6a1b2","Names":"redis","Image":"redis:7.4-alpine","State":"running","Status":"Up 12 days","Ports":"6379/tcp"}
{"ID":"d4e5f6a1b2c3","Names":"postgres","Image":"postgres:16","State":"running","Status":"Up 12 days (healthy)","Ports":"127.0.0.1:5432->5432/tcp"}
{"ID":"e5f6a1b2c3d4","Names":"migrate","Image":"registry.example.com/shop/api:2.14.0","State":"exited","Status":"Exited (0) 3 days ago","Ports":""}
{"ID":"f6a1b2c3d4e5","Names":"mailhog","Image":"mailhog/mailhog:v1.0.1","State":"exited","Status":"Exited (137) 5 weeks ago","Ports":""}
@@STATS
{"ID":"a1b2c3d4e5f6","CPUPerc":"12.40%","MemUsage":"412MiB / 7.76GiB","MemPerc":"5.18%","NetIO":"1.2GB / 3.4GB","BlockIO":"12MB / 0B"}
{"ID":"b2c3d4e5f6a1","CPUPerc":"64.75%","MemUsage":"1.31GiB / 7.76GiB","MemPerc":"16.88%","NetIO":"820MB / 95MB","BlockIO":"4MB / 210MB"}
{"ID":"c3d4e5f6a1b2","CPUPerc":"0.31%","MemUsage":"18MiB / 7.76GiB","MemPerc":"0.23%","NetIO":"88MB / 61MB","BlockIO":"0B / 12MB"}
{"ID":"d4e5f6a1b2c3","CPUPerc":"3.02%","MemUsage":"623MiB / 7.76GiB","MemPerc":"7.84%","NetIO":"410MB / 1.9GB","BlockIO":"1.1GB / 7.8GB"}
@@END
''';

const _servicesSample = '''
@@HAS
yes
@@UNITS
nginx.service loaded active running A high performance web server and a reverse proxy server
postgresql.service loaded active exited PostgreSQL RDBMS
docker.service loaded active running Docker Application Container Engine
ssh.service loaded active running OpenBSD Secure Shell server
cron.service loaded active running Regular background program processing daemon
fail2ban.service loaded active running Fail2Ban Service
certbot.service loaded failed failed Certbot renewal
backup-nightly.service loaded failed failed Nightly database backup
systemd-timesyncd.service loaded active running Network Time Synchronization
@@FILES
nginx.service enabled enabled
postgresql.service enabled enabled
docker.service enabled enabled
ssh.service enabled enabled
cron.service enabled enabled
fail2ban.service enabled enabled
certbot.service static -
backup-nightly.service disabled disabled
systemd-timesyncd.service enabled enabled
bluetooth.service disabled disabled
@@END
''';

const _cronSample = r'''
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin
# Cadangan basis data tiap malam
30 2 * * * /opt/scripts/backup-db.sh >> /var/log/backup.log 2>&1
*/5 * * * * /usr/bin/curl -fsS https://status.example.com/ping/api > /dev/null
0 4 * * 0 /usr/bin/docker system prune -af
# 15 3 * * * /opt/scripts/rotate-logs.sh
@reboot /opt/scripts/warm-cache.sh
''';

const _usersSample = '''
@@PASSWD
root:x:0:0:root:/root:/bin/bash
daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin
www-data:x:33:33:www-data:/var/www:/usr/sbin/nologin
postgres:x:112:118:PostgreSQL administrator,,,:/var/lib/postgresql:/bin/bash
deploy:x:1000:1000:Deploy Bot,,,:/home/deploy:/bin/bash
sari:x:1001:1001:Sari Wulandari,,,:/home/sari:/bin/zsh
budi:x:1002:1002:Budi Santoso,,,:/home/budi:/bin/bash
@@WHO
deploy pts/0 2026-11-23 09:12
sari pts/1 2026-11-23 08:47
@@SUDO
sudo:x:27:deploy,sari
@@END
''';

SshCredentials _creds() => const SshCredentials(
    host: '10.0.1.11', username: 'deploy', password: 'x');

PreviewTab demoDockerTab() {
  final c = DockerController(_creds())
    ..snapshot = parseDockerOutput(_dockerSample)
    ..loading = false;
  c.progress.finish();
  return PreviewTab(
    title: 'Docker · web-01',
    icon: Icons.directions_boat_filled_outlined,
    builder: (_) => DockerView(controller: c),
    onDispose: c.dispose,
  );
}

PreviewTab demoServicesTab() {
  final c = ServiceController(_creds())
    ..snapshot = parseServicesOutput(_servicesSample)
    ..loading = false;
  c.progress.finish();
  return PreviewTab(
    title: 'Services · web-01',
    icon: Icons.settings_suggest_outlined,
    builder: (_) => ServiceView(controller: c),
    onDispose: c.dispose,
  );
}

PreviewTab demoCronTab() {
  final c = CronController(_creds())
    ..snapshot = parseCron(utf8.encode(_cronSample))
    ..loading = false;
  c.progress.finish();
  return PreviewTab(
    title: 'Cron · web-01',
    icon: Icons.schedule_rounded,
    builder: (_) => CronView(controller: c),
    onDispose: c.dispose,
  );
}

PreviewTab demoUsersTab() {
  final c = UserController(_creds())
    ..snapshot = parseUsers(_usersSample)
    ..loading = false;
  c.progress.finish();
  return PreviewTab(
    title: 'Users · web-01',
    icon: Icons.group_outlined,
    builder: (_) => UserView(controller: c),
    onDispose: c.dispose,
  );
}

/// Info server dengan beban sedang; [stressed] = CPU/RAM/disk melewati ambang
/// (memunculkan banner peringatan).
PreviewTab demoServerInfoTab({bool stressed = false}) {
  const gb = 1024 * 1024;
  final info = ServerInfo(
    hostname: 'web-01',
    os: 'Ubuntu 24.04.1 LTS',
    kernel: '6.8.0-48-generic',
    uptime: '37 hari, 4 jam',
    cpuModel: 'AMD EPYC 7543P 32-Core Processor',
    cpuCores: 8,
    loadAvg: stressed ? const [7.92, 6.41, 4.03] : const [1.24, 0.98, 0.87],
    cpuUsage: stressed ? 94.2 : 31.6,
    perCore: stressed
        ? const [98, 97, 91, 99, 88, 95, 93, 92]
        : const [42, 18, 55, 12, 31, 27, 49, 19],
    cpuBreakdown: stressed
        ? const CpuBreakdown(
            user: 71.4, system: 18.9, iowait: 3.9, steal: 0, idle: 5.8)
        : const CpuBreakdown(
            user: 22.1, system: 7.8, iowait: 1.7, steal: 0, idle: 68.4),
    cpuTemp: stressed ? 81 : 54,
    memTotalKb: 16 * gb,
    memUsedKb: stressed ? (15.1 * gb).round() : (6.9 * gb).round(),
    memCacheKb: stressed ? (0.5 * gb).round() : (5.2 * gb).round(),
    memFreeKb: stressed ? (0.4 * gb).round() : (3.9 * gb).round(),
    swapTotalKb: 4 * gb,
    swapUsedKb: stressed ? (3.1 * gb).round() : (0.2 * gb).round(),
    disks: [
      DiskInfo(
          filesystem: '/dev/nvme0n1p2',
          mount: '/',
          sizeKb: 78 * gb,
          usedKb: stressed ? 73 * gb : 32 * gb,
          availKb: stressed ? 5 * gb : 46 * gb,
          usePercent: stressed ? 94 : 41),
      const DiskInfo(
          filesystem: '/dev/nvme1n1',
          mount: '/var/lib/docker',
          sizeKb: 200 * gb,
          usedKb: 118 * gb,
          availKb: 82 * gb,
          usePercent: 59),
      const DiskInfo(
          filesystem: '/dev/nvme0n1p1',
          mount: '/boot/efi',
          sizeKb: 1 * gb,
          usedKb: 6 * 1024,
          availKb: 1018 * 1024,
          usePercent: 1),
    ],
    networks: const [
      NetInterface('eth0', '10.0.1.11'),
      NetInterface('docker0', '172.17.0.1'),
      NetInterface('wg0', '10.8.0.3'),
    ],
    usersLoggedIn: 2,
    processes: 187,
    topProcesses: const [
      ProcessInfo(
          pid: 20417,
          user: 'deploy',
          cpu: 64.7,
          mem: 16.9,
          command: 'node /app/worker.js --queue=orders'),
      ProcessInfo(
          pid: 1893,
          user: 'postgres',
          cpu: 12.4,
          mem: 7.8,
          command: 'postgres: shop shop 10.0.1.11(48122) SELECT'),
      ProcessInfo(
          pid: 20388,
          user: 'deploy',
          cpu: 9.1,
          mem: 5.2,
          command: 'node /app/server.js'),
      ProcessInfo(
          pid: 912,
          user: 'root',
          cpu: 2.3,
          mem: 1.1,
          command: '/usr/bin/dockerd -H fd:// --containerd=/run/containerd/'
              'containerd.sock'),
      ProcessInfo(
          pid: 1502,
          user: 'www-data',
          cpu: 1.8,
          mem: 0.6,
          command: 'nginx: worker process'),
      ProcessInfo(
          pid: 1711,
          user: 'redis',
          cpu: 0.3,
          mem: 0.2,
          command: 'redis-server *:6379'),
      ProcessInfo(
          pid: 1, user: 'root', cpu: 0.0, mem: 0.1, command: '/sbin/init'),
    ],
    collectedAt: DateTime(2026, 11, 23, 9, 41, 12),
  );
  final c = ServerInfoController(_creds())
    ..info = info
    ..loading = false;
  c.progress.finish();
  return PreviewTab(
    title: 'Info · web-01',
    icon: Icons.monitor_heart_outlined,
    builder: (_) => ServerInfoView(controller: c),
    onDispose: c.dispose,
  );
}

/// Browser berkas di memori (pengganti SFTP).
class DemoFileBrowser extends FileBrowser {
  DemoFileBrowser() {
    cwd = '/var/www/shop';
    connected = true;
    loading = false;
    entries = _entries;
    progress.finish();
  }

  static const _day = 86400;
  static const _now = 1795398072; // 2026-11-23
  static const List<FileEntry> _entries = [
    FileEntry(
        name: '.git',
        kind: FileKind.directory,
        modifyEpoch: _now - 2 * _day,
        mode: 0x1ED),
    FileEntry(
        name: 'config',
        kind: FileKind.directory,
        modifyEpoch: _now - 9 * _day,
        mode: 0x1ED),
    FileEntry(
        name: 'public',
        kind: FileKind.directory,
        modifyEpoch: _now - 3 * _day,
        mode: 0x1ED),
    FileEntry(
        name: 'releases',
        kind: FileKind.directory,
        modifyEpoch: _now - 3 * _day,
        mode: 0x1ED),
    FileEntry(
        name: 'storage',
        kind: FileKind.directory,
        modifyEpoch: _now - 3600,
        mode: 0x1FD),
    FileEntry(
        name: 'current',
        kind: FileKind.link,
        modifyEpoch: _now - 3 * _day,
        mode: 0x1FF),
    FileEntry(
        name: '.env',
        kind: FileKind.file,
        size: 1284,
        modifyEpoch: _now - 21 * _day,
        mode: 0x180),
    FileEntry(
        name: 'docker-compose.yml',
        kind: FileKind.file,
        size: 2913,
        modifyEpoch: _now - 3 * _day,
        mode: 0x1A4),
    FileEntry(
        name: 'deploy.sh',
        kind: FileKind.file,
        size: 1877,
        modifyEpoch: _now - 40 * _day,
        mode: 0x1ED),
    FileEntry(
        name: 'README.md',
        kind: FileKind.file,
        size: 5120,
        modifyEpoch: _now - 120 * _day,
        mode: 0x1A4),
    FileEntry(
        name: 'backup-2026-11-22.sql.gz',
        kind: FileKind.file,
        size: 418381824,
        modifyEpoch: _now - _day,
        mode: 0x1A0),
    FileEntry(
        name: 'access.log',
        kind: FileKind.file,
        size: 73400320,
        modifyEpoch: _now - 60,
        mode: 0x1A4),
  ];

  @override
  String get rootLabel => 'web-01';

  @override
  bool get isLocal => false;

  @override
  Future<String> openConnection() async => cwd;

  @override
  Future<List<FileEntry>> listAt(String absPath) async => List.of(_entries);

  @override
  Future<Uint8List> readFileAt(String absPath) async => Uint8List(0);

  @override
  Future<void> writeFileAt(String absPath, Uint8List data) async {}

  @override
  Future<void> mkdirAt(String absPath) async {}

  @override
  Future<void> removeAt(String absPath, FileKind kind) async {}

  @override
  Future<void> renameAt(String srcAbs, String dstAbs) async {}

  @override
  Future<void> chmodAt(String absPath, int octal) async {}
}

PreviewTab demoSftpTab() {
  final browser = DemoFileBrowser();
  return PreviewTab(
    title: 'SFTP · web-01',
    icon: Icons.folder_outlined,
    builder: (_) => SftpDualView(
      left: browser,
      leftLabel: 'web-01',
      resolveCreds: (_) async => _creds(),
    ),
    onDispose: browser.dispose,
  );
}
