// Terminal kubectl di dock: shell pengguna di komputer ini, dengan kubectl
// yang disiapkan untuk cluster dan namespace tab ini. Izin, konfirmasi,
// pembukaan, penguncian masukan, dan penutupannya. Tampilannya di
// kubectl_view.dart.
//
// Yang boleh dikatakan ke pengguna tentang cluster yang dituju hanya berasal
// dari `ShellLaunch.state`, tidak pernah dari isi terminal. Isi masukan dan
// keluaran tidak pernah masuk ke log atau teks galat.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_pty/flutter_pty.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/cluster_session.dart';
import '../../kube/exit_gate.dart';
import '../../kube/kube_access.dart';
import '../../kube/kubectl_context.dart';
import '../../kube/protection.dart';
import '../../kube/shell_env.dart' show ProcessStarter;
import '../../kube/shell_launch.dart';
import '../terminal/local_terminal_session.dart';
import 'access_dialog.dart';
import 'cluster_dock.dart';
import 'kube_action_button.dart';
import 'kubectl_view.dart';
import 'resource_summary.dart' show kubeToast;

/// Langkah-langkah yang menyentuh komputer pengguna; diganti di tes.
class KubectlHost {
  const KubectlHost({
    this.createContext = KubectlContext.create,
    this.openShell = _openLoginShell,
    this.startPty = Pty.start,
    this.startProcess = Process.start,
  });

  final Future<KubectlContext> Function(
    ClusterSession session, {
    String? namespace,
    required AccessGrant grant,
  })
  createContext;
  final Future<ShellLaunch> Function(KubectlContext context) openShell;
  final PtyStarter startPty;

  /// Untuk kubectl tanpa terminal (port-forward lewat kubectl).
  final ProcessStarter startProcess;

  static Future<ShellLaunch> _openLoginShell(KubectlContext context) {
    final env = Platform.environment;
    return context.openShell(
      shell: env['SHELL'] ?? '/bin/zsh',
      home: env['HOME'] ?? '',
      // Sama dengan terminal lokal biasa: app yang dibuka dari Finder tidak
      // punya TERM dan LANG.
      environment: {'LANG': 'en_US.UTF-8', ...env, 'TERM': 'xterm-256color'},
    );
  }
}

final kubectlHostProvider = Provider<KubectlHost>((ref) => const KubectlHost());

enum KubectlPhase {
  /// Konteks kubectl dan shell-nya sedang disiapkan.
  opening,

  /// Shell berjalan, atau menunggu ukuran layarnya.
  open,
  ended,
}

class KubectlTerminalItem extends ChangeNotifier implements DockItem {
  /// [grant] untuk `KubeAction.kubectlTerminal`. [confirmed]: pengguna
  /// menyetujui dialog Produksi untuk terminal ini.
  KubectlTerminalItem({
    required this.launcher,
    required this._host,
    required AccessGrant grant,
    required this._confirmed,
    required this.namespace,
  }) : cluster = launcher.session.context.name {
    _live.add(this);
    access.addListener(_check);
    _opening = _open(grant);
  }

  final KubectlLauncher launcher;
  final KubectlHost _host;
  final bool _confirmed;
  final _ticket = ExitGate.ticket();

  /// Yang dipilih saat dibuka. Bukan pernyataan tentang tujuan kubectl
  /// sekarang; untuk itu lihat [guaranteed].
  final String cluster;
  final String namespace;

  KubeAccess get access => launcher.access;
  ClusterSession get session => launcher.session;

  /// Yang belum selesai ditutup, dari semua tab.
  static final _live = <KubectlTerminalItem>{};

  /// Tutup semua terminal kubectl, saat app akan berhenti. Tidak pernah
  /// melempar dan tidak menunggu lebih lama dari [limit].
  ///
  /// Tanpa [session], yang sudah dibuka pengguna juga tidak bisa memulai shell
  /// lagi sesudahnya (lihat [ExitGate]). true bila semuanya selesai ditutup.
  static Future<bool> closeAll({
    ClusterSession? session,
    Duration limit = const Duration(seconds: 4),
  }) {
    Future<void>? next() {
      final now = [
        for (final i in _live)
          if (session == null || identical(i.session, session)) i,
      ];
      if (now.isEmpty) return null;
      for (final i in now) {
        if (session == null && i.phase == KubectlPhase.opening) {
          i._fail(ExitGate.reason);
        }
      }
      return Future.wait([for (final i in now) i.close()]);
    }

    Future<bool> drain() => ExitGate.drain(limit, next);
    return session == null ? ExitGate.closing(limit, drain) : drain();
  }

  /// Ada terminal [session] yang belum selesai ditutup.
  static bool anyLive(ClusterSession session) =>
      _live.any((i) => identical(i.session, session));

  AccessLease? _lease;
  KubectlContext? _context;
  ShellLaunch? _launch;
  Future<void>? _opening;
  Future<void>? _closing;
  bool _disposed = false;
  bool _wasReady = false;

  /// null sampai shell-nya siap dijalankan; tetap ada setelah berakhir supaya
  /// keluarannya masih terbaca.
  LocalTerminalSession? get shell => _shell;
  LocalTerminalSession? _shell;

  KubectlPhase get phase => _closing != null
      ? KubectlPhase.ended
      : _shell == null
      ? KubectlPhase.opening
      : KubectlPhase.open;

  ShellState get state => _launch?.state.value ?? ShellState.starting;

  /// Satu-satunya keadaan yang boleh tampil sebagai "kubectl mengarah ke
  /// [cluster]/[namespace]".
  bool get guaranteed =>
      phase == KubectlPhase.open && !stale && state == ShellState.guaranteed;

  /// Server, jalur, login, atau konteks tab ini bukan lagi yang dipakai
  /// terminal ini. Final.
  bool get stale =>
      _context?.expired.value != null || (_lease?.expired ?? false);

  /// Alasan masukan sedang tidak diteruskan; null bila boleh. Dihitung saat
  /// ditanya, bukan diingat.
  String? get lockReason {
    final expired = _context?.expired.value;
    if (expired != null) return expired;
    try {
      _lease?.issue(); // hanya bertanya; izinnya tidak dipakai
      return null;
    } on AccessDenied catch (e) {
      return e.reason;
    }
  }

  /// Kenapa tidak jadi terbuka; null bila shell-nya selesai sendiri.
  String? get failure => _failure;
  String? _failure;
  int? get exitCode => _exitCode;
  int? _exitCode;

  /// kubectl tidak ada di PATH shell login.
  bool get kubectlMissing => _kubectlMissing;
  bool _kubectlMissing = false;
  void dismissMissing() {
    _kubectlMissing = false;
    _notify();
  }

  // --- Membuka ---------------------------------------------------------------

  /// Tidak pernah melempar. Yang sudah dibuat dicatat dulu sebelum diperiksa
  /// apa pun, supaya [_teardown] selalu menemukannya.
  Future<void> _open(AccessGrant grant) async {
    try {
      final lease = _lease = grant.lease(KubeAction.kubectlTerminal);
      if (!ExitGate.allows(_ticket)) throw const AccessDenied(ExitGate.reason);
      final context = _context = await _host.createContext(
        session,
        namespace: namespace,
        grant: lease.issue(),
      );
      context.expired.addListener(_check);
      if (_closing != null) return;
      final launch = _launch = await _host.openShell(context);
      launch.state.addListener(_onState);
      if (_closing != null) return;
      _shell = LocalTerminalSession(
        launch: LocalLaunch(
          executable: launch.executable,
          arguments: launch.args,
          environment: launch.env,
          start: _startPty,
          onInput: _onInput,
          onOsc: launch.onOsc,
          onExit: _onExit,
        ),
      )..start();
      unawaited(_lookForKubectl(launch));
      _notify();
    } on KubectlRefused catch (e) {
      _fail(e.reason);
    } on ShellRefused catch (e) {
      _fail(e.reason);
    } on AccessDenied catch (e) {
      _fail(e.reason);
    } catch (e) {
      _fail(
        'Terminal tidak bisa disiapkan (${e.runtimeType}). Periksa ruang disk '
        'dan izin folder sementara, lalu coba lagi.',
      );
    }
  }

  /// Alasan shell yang belum berjalan tidak boleh dimulai sekarang.
  String? get _startRefusal =>
      (ExitGate.allows(_ticket) ? null : ExitGate.reason) ??
      lockReason ??
      (!_confirmed && access.production
          ? 'Cluster ini menjadi Produksi sebelum terminal terbuka, jadi '
                'terminal dibatalkan. "Buka lagi" akan meminta konfirmasi.'
          : null);

  /// Shell baru dimulai saat tampilannya mendapat ukuran, bisa lama setelah
  /// disiapkan: diperiksa lagi tepat sebelumnya.
  Pty _startPty(
    String executable, {
    List<String> arguments = const [],
    String? workingDirectory,
    Map<String, String>? environment,
    int rows = 25,
    int columns = 80,
    bool ackRead = false,
  }) {
    final refusal = _startRefusal;
    if (refusal != null) throw AccessDenied(refusal);
    return _host.startPty(
      executable,
      arguments: arguments,
      workingDirectory: workingDirectory,
      environment: environment,
      rows: rows,
      columns: columns,
      ackRead: ackRead,
    );
  }

  /// Hanya mencari berkasnya; kubectl tidak dijalankan.
  Future<void> _lookForKubectl(ShellLaunch launch) async {
    try {
      final paths = {
        for (final env in [await session.environment(), launch.env])
          ...?env['PATH']?.split(':'),
      }.where((p) => p.startsWith('/'));
      if (paths.isEmpty) return;
      for (final p in paths) {
        final f = await FileStat.stat('$p/kubectl');
        if (f.type == FileSystemEntityType.file && f.mode & 0x49 != 0) return;
      }
      _kubectlMissing = true;
      _notify();
    } catch (_) {
      // Tidak bisa dipastikan: jangan mengatakan apa-apa.
    }
  }

  // --- Selama terbuka --------------------------------------------------------

  /// Satu-satunya pintu ke PTY.
  bool _onInput(String data) {
    if (_closing != null || lockReason != null) {
      _notify();
      return false;
    }
    if (_held != null) return false; // pertanyaannya sedang tampil
    final size = utf8.encode(data).length;
    final paste = size > _keystroke;
    if (_mayBlock) {
      if (paste && !_trusted && _unread + size > pasteRoom) {
        _held = data;
        _heldIn = state;
        _notify();
        return false;
      }
      if (paste) _unread += size;
    } else {
      _unread = 0;
      _trusted = false;
    }
    final atPrompt = _atPrompt;
    _launch!.onInput(data);
    // Yang di belakang Enter pertama menunggu programnya, bukan prompt-nya.
    if (atPrompt && !_atPrompt && paste) {
      _unread = size - data.indexOf(RegExp('[\r\n]')) - 1;
    }
    return true;
  }

  void _onState() {
    if (_atPrompt) {
      _wasReady = true;
      _unread = 0;
      _trusted = false;
    }
    _notify();
  }

  bool get _atPrompt =>
      state == ShellState.guaranteed || state == ShellState.unconfirmed;

  // --- Tempelan ke program yang mungkin tidak membaca -------------------------
  //
  // Menulis ke PTY memblokir seluruh app begitu antrean masukan terminalnya
  // penuh (macOS: 1022 byte), sampai programnya membaca. `kubectl logs -f`
  // dan `sleep` tidak pernah membaca.

  /// Yang boleh menumpuk tanpa bertanya, dalam byte.
  static const pasteRoom = 900;

  /// Sebesar ini atau kurang: ketikan, tidak dihitung. Di shell bersarang
  /// yang lama terbuka jumlahnya pasti besar, dan itu pemakaian biasa.
  static const _keystroke = 32;

  /// Byte tempelan sejak prompt terakhir.
  int get unread => _unread;
  int _unread = 0;

  /// Pengguna mengatakan program ini membaca masukannya.
  bool _trusted = false;

  /// Yang menyalakan bracketed paste sedang menunggu ketikan: prompt shell
  /// bersarang, vim, tmux. Shell mematikannya sebelum menjalankan perintah.
  bool get _mayBlock =>
      !_atPrompt && !(_shell?.terminal.bracketedPasteMode ?? false);

  /// Tempelan yang menunggu jawaban pengguna, belum dikirim sedikit pun.
  String? get heldPaste => _held;
  String? _held;
  ShellState? _heldIn;

  /// Jawaban untuk [heldPaste]. [trust]: jangan bertanya lagi untuk program
  /// ini. false bila keadaannya sudah lain dari yang ditanyakan, jadi tidak
  /// dikirim: baris-barisnya bisa dijalankan prompt yang baru muncul.
  bool answerPaste({required bool send, bool trust = false}) {
    final data = _held;
    _held = null;
    if (data == null || !send || _closing != null) return true;
    // `changed` bisa berarti prompt: sejak itu shell tidak melapor lagi.
    if (!_mayBlock || state != _heldIn) return false;
    _trusted = true;
    _shell!.writeInput(data);
    _trusted = trust;
    _unread = 0;
    return true;
  }

  /// Aturan akses, atau konteks kubectl-nya, berubah.
  void _check() {
    if (_closing == null) {
      if (stale) _launch?.invalidate();
      if (!(_shell?.started ?? false)) {
        final refusal = _startRefusal;
        if (refusal != null) return _fail(refusal);
      }
    }
    _notify();
  }

  // --- Berakhir --------------------------------------------------------------

  void _onExit(int? code, Object? error) {
    if (_closing != null) return;
    if (error != null) {
      return _fail(
        error is AccessDenied
            ? error.reason
            : 'Shell tidak bisa dijalankan (${error.runtimeType}). Coba buka '
                  'lagi; bila tetap gagal, mulai ulang app.',
      );
    }
    _exitCode = code;
    if (!_wasReady && code != 0) {
      return _fail(
        'Shell berhenti sebelum siap dipakai (kode keluar $code). Bila '
        'sebabnya diketahui, keterangannya tertulis di terminal.',
      );
    }
    unawaited(close());
    _notify();
  }

  void _fail(String reason) {
    if (_closing != null) return;
    _failure = reason;
    unawaited(close());
    _notify();
  }

  /// Hentikan shell-nya, lalu hapus berkas dan terowongannya, berurutan.
  /// Selesai setelah semuanya hilang; tidak pernah melempar. Boleh berulang.
  Future<void> close() => _closing ??= _teardown();

  Future<void> _teardown() async {
    _lease?.revoke(); // pembukaan yang sedang berjalan berhenti sendiri
    await null; // [_opening] dan [_closing] terisi dulu
    await _opening;
    for (final step in [
      () async => _shell?.close(),
      () async => _launch?.dispose(),
      () async => _context?.dispose(),
    ]) {
      try {
        await step();
      } catch (_) {
        // Langkah berikutnya tetap harus jalan; sisa berkas disapu saat start.
      }
    }
    _live.remove(this);
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // --- DockItem --------------------------------------------------------------

  String get target => '$cluster/$namespace';

  /// Penandanya di depan: dock memotong judul yang panjang di belakang.
  @override
  String get title => phase != KubectlPhase.open
      ? 'Terminal $target'
      : stale
      ? 'Konfigurasi lama · $target'
      : state == ShellState.changed
      ? 'Tidak dijamin · $target'
      : 'Terminal $target';
  @override
  IconData get icon => Icons.laptop_mac_rounded;
  @override
  bool get danger => access.production;
  @override
  bool get needsCloseConfirm =>
      phase == KubectlPhase.open &&
      (_shell?.started ?? false) &&
      state != ShellState.guaranteed;
  @override
  String get closeWarning =>
      'Shell ini dihentikan, termasuk program yang masih berjalan di '
      'dalamnya.';

  /// Pengganti [closeWarning] bila tabnya pindah ke server atau jalur lain.
  String get leaveWarning =>
      'Terminal kubectl tidak ikut pindah: ketikan ke dalamnya dikunci, '
      'termasuk ke program yang masih berjalan. Selesaikan dulu bila perlu.';
  @override
  Listenable get changes => this;
  @override
  final focusNode = FocusNode(debugLabel: 'kube-kubectl');

  @override
  Widget build(BuildContext context) => KubectlView(item: this);

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    access.removeListener(_check);
    unawaited(close());
    focusNode.dispose();
    super.dispose();
  }
}

/// Membuka terminal kubectl tab ini. Pendengar diberi tahu saat [denied] atau
/// keadaan sesi mungkin berubah.
class KubectlLauncher extends ChangeNotifier {
  KubectlLauncher({
    required this.session,
    required this.access,
    required this.dock,
    required this._host,
  }) {
    access.addListener(notifyListeners);
    session.addListener(notifyListeners);
  }

  final ClusterSession session;
  final KubeAccess access;
  final DockController dock;
  final KubectlHost Function() _host;

  bool _disposed = false;
  bool _asking = false;

  /// Namespace yang dipilih di tab (kosong = semua); null = belum diketahui.
  Set<String>? selected;

  /// Namespace untuk terminal baru. Terminal hanya punya satu: milik konteks
  /// bila termasuk pilihan, selain itu yang pertama dari pilihan.
  String get namespace {
    final own = session.context.namespace ?? '';
    final base = own.isEmpty ? 'default' : own;
    final picked = selected ?? const {};
    return picked.isEmpty || picked.contains(base)
        ? base
        : (picked.toList()..sort()).first;
  }

  /// Alasan terminal tidak bisa dibuka sekarang; null bila bisa.
  String? get denied => switch (access.check(KubeAction.kubectlTerminal)) {
    Denied(:final reason) => reason,
    _ when !session.connected =>
      'Cluster ini belum tersambung. Sambungkan dulu, lalu coba lagi.',
    _ => null,
  };

  /// Buka terminal baru, setelah konfirmasi di cluster Produksi. Bila tidak
  /// bisa, alasannya ditampilkan. Dengan [from], cluster yang sama dan
  /// namespace terminal itu; yang sudah berakhir digantikan.
  Future<void> open(BuildContext context, {KubectlTerminalItem? from}) async {
    if (_disposed || _asking) return;
    void refuse(String why) {
      if (context.mounted) {
        kubeToast(context, why, duration: const Duration(seconds: 5));
      }
    }

    if (denied case final why?) return refuse(why);
    final cluster = session.context.name;
    final ns = from?.namespace ?? namespace;
    // Ditekan berkali-kali selagi menyiapkan: cukup satu.
    final pending = dock.items
        .whereType<KubectlTerminalItem>()
        .where((i) => i.phase == KubectlPhase.opening && i.namespace == ns)
        .firstOrNull;
    if (pending != null) return dock.open(pending);

    var confirmed = false, cancelled = false;
    _asking = true;
    final AccessGrant? grant;
    try {
      grant = await access.request(
        KubeAction.kubectlTerminal,
        target: cluster,
        confirm: (d) async {
          confirmed =
              context.mounted &&
              (await confirmAccess(
                context,
                d,
                cluster: cluster,
                target: 'Namespace: $ns',
                note:
                    'Perintah yang diketik di terminal ini langsung '
                    'dijalankan dengan login kubeconfig Anda, tanpa '
                    'konfirmasi lagi dari app.',
              )) !=
                  null;
          cancelled = !confirmed;
          return confirmed ? const Clicked() : null;
        },
      );
    } finally {
      _asking = false;
    }
    if (cancelled || _disposed) return;
    if (denied case final why?) return refuse(why);
    if (grant == null) {
      return refuse(
        'Server atau jalur cluster ini berganti selagi dialog terbuka, jadi '
        'terminal tidak dibuka. Periksa tujuannya, lalu ulangi.',
      );
    }
    dock.open(
      KubectlTerminalItem(
        launcher: this,
        host: _host(),
        grant: grant,
        confirmed: confirmed,
        namespace: ns,
      ),
    );
    if (from != null && from.phase == KubectlPhase.ended) dock.close(from);
  }

  @override
  void dispose() {
    _disposed = true;
    access.removeListener(notifyListeners);
    session.removeListener(notifyListeners);
    super.dispose();
  }
}

/// Tombol "Terminal" di bilah atas tab cluster.
class KubectlButton extends StatelessWidget {
  const KubectlButton({super.key, required this.launcher});

  final KubectlLauncher launcher;

  static const label = 'Terminal';

  /// Gaya label [KubeActionButton].
  static const labelStyle = TextStyle(fontSize: 12);

  /// Lebar tetap [KubeActionButton] selain labelnya: bantalan 2 x 10, ikon
  /// 14 dan jarak 6.
  static const chromeWidth = 10.0 + 14 + 6 + 10;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: launcher,
    builder: (context, _) => KubeActionButton(
      key: const Key('kube.kubectl'),
      icon: Icons.laptop_mac_rounded,
      label: label,
      tooltip:
          'Buka terminal di komputer ini dengan kubectl untuk '
          '${launcher.session.context.name}/${launcher.namespace}',
      deniedReason: launcher.denied,
      onTap: () => unawaited(launcher.open(context)),
    ),
  );
}
