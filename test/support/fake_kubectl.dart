// kubectl palsu yang benar-benar dijalankan sebagai proses: skrip perl di
// folder sementara, dipanggil dengan path lengkapnya. Argumen dan
// environment-nya dicatat; kelakuannya diatur lewat berkas di folder itu.
//
// - `exec`: menjalankan perintahnya dengan /bin/sh sungguhan, di "container"
//   yang hanya punya `sh` tiruan: mencetak `siap$ `, lalu menggemakan baris.
// - `port-forward`: mendengarkan di port acak dan menggemakan tiap koneksi,
//   didahului uid pod yang berlaku saat kubectl-nya MULAI.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_pty/flutter_pty.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/kube/kubectl_terminal.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/kubectl_fallback.dart';

import 'fake_kubectl_terminal.dart';

const _script = r'''
#!/usr/bin/perl
use strict; use warnings; use IO::Socket::INET; use JSON::PP; use POSIX;
$| = 1;
my $root = '@ROOT@';
sub slurp { my $f = "$root/$_[0]"; open(my $h, '<', $f) or return ''; local $/; my $t = <$h>; return defined $t ? $t : ''; }
sub nap { select(undef, undef, undef, 0.01); }
my $mode = slurp('mode');
my $config = (split /:/, $ENV{KUBECONFIG} || '')[0];
my $overlay = '';
if ($config && open(my $h, '<', $config)) { local $/; $overlay = <$h>; }
open(my $log, '>', "$root/calls/tmp.$$") or die;
print $log encode_json({pid => $$, args => [@ARGV], env => {%ENV}, overlay => $overlay});
close $log;
rename "$root/calls/tmp.$$", "$root/calls/$$.json";
if ($mode =~ /stubborn/) { $SIG{$_} = 'IGNORE' for qw(TERM HUP INT); }
if ($mode =~ /child/) {
  my $c = fork();
  if (!$c) {
    $SIG{$_} = 'IGNORE' for qw(HUP);
    $SIG{TERM} = 'IGNORE' if $mode =~ /stubborn/;
    open(STDOUT, '>', '/dev/null'); open(STDERR, '>', '/dev/null');
    my $end = time + 60; sleep 1 while time < $end; POSIX::_exit(0);
  }
  open(my $h, '>', "$root/child"); print $h $c; close $h;
}
if ($mode =~ /fail/) { print STDERR slurp('message'); exit(slurp('code') || 1); }
if ($mode =~ /hang/) { print STDERR "tunggu login di https://RAHASIA.example\n"; sleep 60; exit 1; }
if ($mode =~ /garbage/) { print "x" x 5000, "\n" for 1..200; print "Forwarding from 10.0.0.1:99 -> 8080\nForwarding from 127.0.0.1:99 -> 1\n\x00\xff\xfe\n"; sleep 60; exit 1; }
my $uid = slurp('uid');
if (-e "$root/gate") { nap() until -e "$root/go"; }
my $verb = shift @ARGV;
if ($verb eq 'exec') {
  my $script = $ARGV[-1];
  print STDERR "Warning: RAHASIA-server\r\n";
  $ENV{PATH} = "$root/container";
  $ENV{FLOOD} = '1' if $mode =~ /flood/;
  $ENV{QUIET} = $1 if $mode =~ /(silent|dots)/;
  my $rc = system('/bin/sh', '-c', $script);
  $rc = $rc == -1 ? 1 : $rc >> 8;
  # Dari kubectl sendiri, supaya menjedanya benar-benar menghentikannya.
  while ($mode =~ /flood/) { print "0123456789abcdef\r\n" x 500; }
  if ($mode =~ /lost/) { print STDERR "error: lost RAHASIA-server\r\n"; exit($mode =~ /lost-(\d+)/ ? $1 : 1); }
  print STDERR "command terminated with exit code $rc\r\n" if $rc;
  exit $rc;
}
die "perintah tak dikenal" unless $verb eq 'port-forward';
1 while <STDIN>; # macet bila app tidak menutup masukannya
my ($remote) = map { /^:(\d+)$/ ? $1 : () } @ARGV;
my $s = IO::Socket::INET->new(Listen => 64, LocalAddr => '127.0.0.1', LocalPort => 0) or die;
my $port = $s->sockport;
$SIG{CHLD} = 'IGNORE' unless $mode =~ /child/;
print "Forwarding from 127.0.0.1:$port -> $remote\n";
open(my $ph, '>', "$root/port"); print $ph $port; close $ph;
while (1) {
  my $c = $s->accept or next;
  print "Handling connection for $port\n";
  open(my $h, '>>', "$root/handled"); print $h "x"; close $h;
  if (-e "$root/refuse") {
    print STDERR "E1213 portforward.go:522] \"Unhandled Error\" err=\"an error occurred forwarding $port -> $remote: RAHASIA-sandbox: connect: connection refused\"\nerror: lost connection to pod\n";
    exit 1;
  }
  if (-e "$root/drop") { print STDERR "error: lost connection to pod\n"; exit 1; }
  my $pid = fork();
  next if $pid;
  close $s;
  my $hello = "$uid|"; syswrite($c, $hello);
  while (sysread($c, my $buf, 65536)) {
    my $off = 0;
    while ($off < length $buf) { my $n = syswrite($c, $buf, length($buf) - $off, $off); POSIX::_exit(0) unless $n; $off += $n; }
  }
  POSIX::_exit(0);
}
''';

/// Satu pemanggilan kubectl palsu.
class KubectlCall {
  KubectlCall(this.pid, this.args, this.env, this.overlay);
  final int pid;
  final List<String> args;
  final Map<String, String> env;

  /// Isi berkas konteks pertama saat kubectl berjalan.
  final String overlay;

  bool get alive {
    final r = Process.runSync('/bin/ps', ['-o', 'stat=', '-p', '$pid']);
    final stat = '${r.stdout}'.trim();
    return stat.isNotEmpty && !stat.startsWith('Z');
  }
}

/// PTY yang sebenarnya pipa: cukup untuk kubectl palsu, dan bisa dipakai di
/// `flutter test` (flutter_pty butuh app yang sudah dibangun). Environment-nya
/// ditumpuk di atas milik proses ini, sama seperti flutter_pty.
class PipePty implements Pty {
  PipePty._(
    this.executable,
    this.arguments,
    this.columns,
    this.rows,
    this.exitFirst,
  );

  /// Seperti flutter_pty yang kalah cepat: kode keluar datang lebih dulu, dan
  /// keluaran yang belum diserahkan saat itu hilang.
  final bool exitFirst;

  static PipePty start(
    String executable, {
    List<String> arguments = const [],
    String? workingDirectory,
    Map<String, String>? environment,
    int rows = 25,
    int columns = 80,
    bool ackRead = false,
    bool exitFirst = false,
  }) {
    final p = PipePty._(executable, arguments, columns, rows, exitFirst);
    unawaited(p._run(workingDirectory, environment ?? const {}));
    return p;
  }

  Future<void> _run(String? cwd, Map<String, String> env) async {
    final p = _process = await Process.start(
      executable,
      arguments,
      workingDirectory: cwd,
      environment: env,
    );
    _queued.forEach(p.kill);
    _queued.clear();
    final subs = [
      for (final s in [p.stdout, p.stderr]) s.listen(_add).asFuture<void>(),
    ];
    final code = await p.exitCode;
    if (exitFirst) {
      unawaited(_out.close());
    } else {
      await Future.wait(
        subs,
      ).timeout(const Duration(milliseconds: 300), onTimeout: () => const []);
    }
    _exit.complete(code);
  }

  Future<void> _add(List<int> d) async {
    if (exitFirst) await Future<void>.delayed(const Duration(milliseconds: 50));
    if (!_out.isClosed) _out.add(Uint8List.fromList(d));
  }

  @override
  final String executable;
  @override
  final List<String> arguments;
  int columns;
  int rows;

  /// null sampai prosesnya ada: `Process.start` tidak bisa seketika. Masukan
  /// dan sinyal sebelum itu menunggu.
  Process? _process;
  final _queued = <ProcessSignal>[];
  final _out = StreamController<Uint8List>();
  final _exit = Completer<int>();
  final _written = BytesBuilder();

  /// Yang ditulis app, berurutan.
  String get input => utf8.decode(_written.toBytes(), allowMalformed: true);
  int largestWrite = 0;
  final signals = <ProcessSignal>[];

  @override
  Stream<Uint8List> get output => _out.stream;
  @override
  Future<int> get exitCode => _exit.future;
  @override
  int get pid => _process?.pid ?? -1;
  @override
  void write(Uint8List data) {
    _written.add(data);
    if (data.length > largestWrite) largestWrite = data.length;
    _process!.stdin.add(data);
  }

  @override
  void resize(int rows, int cols) {
    this.rows = rows;
    columns = cols;
  }

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    signals.add(signal);
    final p = _process;
    if (p != null) return p.kill(signal);
    _queued.add(signal);
    return true;
  }

  @override
  void ackRead() {}
}

extension FakeKubectlLab on KubectlLab {
  File _file(String name) => File('${root.path}/fake/$name');

  /// Ganti kubectl di PATH [env] dengan kubectl palsu ini.
  void installFake() {
    Directory('${root.path}/fake/calls').createSync(recursive: true);
    final box = Directory('${root.path}/fake/container')..createSync();
    final sh = File('${box.path}/sh')
      ..writeAsStringSync(
        '#!/bin/sh\n'
        r'if [ -n "$FLOOD" ]; then exit 0; fi'
        '\n'
        r'printf "%s\$ " "siap"; '
        r'[ "$QUIET" = silent ] && exec /bin/cat >/dev/null; '
        r'[ "$QUIET" = dots ] && while read -r l; do printf .; done; '
        r'while read -r l; do case "$l" in exit*) ${l};; *) echo "<$l>";; '
        'esac; done\n',
      );
    kubectl.writeAsStringSync(
      _script.trimLeft().replaceAll('@ROOT@', '${root.path}/fake'),
    );
    Process.runSync('/bin/chmod', ['755', sh.path, kubectl.path]);
    uid = 'uid-1';
  }

  /// Gabungan dari: fail, hang, garbage, stubborn, child, flood, lost, silent
  /// (shell-nya tidak mencetak apa pun), dots (satu titik per baris).
  set mode(String m) => _file('mode').writeAsStringSync(m);
  set uid(String v) => _file('uid').writeAsStringSync(v);
  void failWith(String message, [int code = 1]) {
    mode = 'fail';
    _file('message').writeAsStringSync(message);
    _file('code').writeAsStringSync('$code');
  }

  /// Tahan kubectl tepat sebelum terhubung, sampai [release].
  void hold() => _file('gate').writeAsStringSync('');
  void release() => _file('go').writeAsStringSync('');

  /// Koneksi berikutnya gagal dengan galat, dan kubectl berhenti.
  set refuse(bool on) => _flag('refuse', on);
  set drop(bool on) => _flag('drop', on);
  void _flag(String name, bool on) {
    if (on) {
      _file(name).writeAsStringSync('');
    } else if (_file(name).existsSync()) {
      _file(name).deleteSync();
    }
  }

  /// Koneksi yang diterima kubectl.
  int get handled =>
      _file('handled').existsSync() ? _file('handled').lengthSync() : 0;
  int get kubectlPort => int.parse(_file('port').readAsStringSync());
  int? get childPid => _file('child').existsSync()
      ? int.tryParse(_file('child').readAsStringSync())
      : null;

  List<KubectlCall> get calls {
    final files = [
      for (final f in Directory('${root.path}/fake/calls').listSync())
        if (f is File && f.path.endsWith('.json')) f,
    ]..sort((a, b) => a.statSync().modified.compareTo(b.statSync().modified));
    return [
      for (final f in files)
        if (jsonDecode(f.readAsStringSync()) case final Map<String, dynamic> j)
          KubectlCall(
            j['pid'] as int,
            (j['args'] as List).cast(),
            (j['env'] as Map).cast(),
            j['overlay'] as String,
          ),
    ];
  }

  /// Tidak ada proses, berkas konteks, atau pembukaan yang tertinggal.
  Future<void> expectClean() async {
    final sw = Stopwatch()..start();
    bool dirty() =>
        leftovers.isNotEmpty ||
        calls.any((c) => c.alive) ||
        (childPid != null && KubectlCall(childPid!, [], {}, '').alive);
    // Kembali begitu bersih; batasnya longgar untuk mesin yang sibuk
    // (SIGTERM, tenggang 1 dtk, lalu SIGKILL induk dan anak yang bandel).
    while (dirty() && sw.elapsed < const Duration(seconds: 15)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(leftovers, isEmpty, reason: 'berkas sementara tertinggal');
    expect(calls.where((c) => c.alive), isEmpty, reason: 'kubectl tertinggal');
    if (childPid case final c?) {
      expect(KubectlCall(c, [], {}, '').alive, isFalse, reason: 'anak proses');
    }
  }

  /// Hentikan paksa kubectl palsu milik lab ini yang masih berjalan, untuk tes
  /// yang gagal sebelum menutupnya.
  void killFakes() {
    for (final pid in [for (final c in calls) c.pid, ?childPid]) {
      final r = Process.runSync('/bin/ps', ['-o', 'command=', '-p', '$pid']);
      if ('${r.stdout}'.contains(root.path)) {
        Process.killPid(pid, ProcessSignal.sigkill);
      }
    }
  }

  /// Untuk `kubectlHostProvider`: kubectl palsu ini dijalankan dari app.
  KubectlHost get fakeHost => KubectlHost(
    createContext: host.createContext,
    openShell: (_) => throw StateError('tes ini tidak memakai terminal'),
    startPty: PipePty.start,
  );

  KubectlFallback fallback(
    ClusterSession session, {
    Duration opening = const Duration(seconds: 10),
    Duration grace = const Duration(milliseconds: 300),
    List<PipePty>? ptys,
    void Function()? beforeStart,
    bool exitFirst = false,
    String ps = '/bin/ps',
  }) => KubectlFallback(
    session,
    createContext: host.createContext,
    startPty:
        (
          exe, {
          arguments = const [],
          workingDirectory,
          environment,
          rows = 25,
          columns = 80,
          ackRead = false,
        }) {
          beforeStart?.call();
          final p = PipePty.start(
            exe,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment,
            rows: rows,
            columns: columns,
            exitFirst: exitFirst,
          );
          ptys?.add(p);
          return p;
        },
    startProcess: (exe, args, {environment, includeParentEnvironment = true}) {
      beforeStart?.call();
      return Process.start(
        exe,
        args,
        environment: environment,
        includeParentEnvironment: includeParentEnvironment,
      );
    },
    timing: KubectlTiming(opening: opening, grace: grace),
    ps: ps,
  );
}
