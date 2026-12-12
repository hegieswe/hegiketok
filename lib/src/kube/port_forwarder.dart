// Port-forward ke pod, Service, atau workload lewat kanal WebSocket. Tanpa UI.
//
// - Satu persetujuan pengguna = satu pendengar di 127.0.0.1 = satu
//   [AccessLease]. Tiap koneksi TCP memakai kanalnya sendiri dengan izin baru
//   dari sewa itu, tanpa bertanya lagi.
// - Untuk target Pod, persetujuannya hanya untuk pod ber-uid itu: uid-nya
//   dibaca ulang SESUDAH kanal terbuka dan sebelum satu byte pun lewat. Untuk
//   Service dan workload, persetujuannya untuk pod siap mana pun yang sedang
//   melayaninya, dipilih dari data hidup ([_Backends]).
// - Kedua arah tertahan bila seberangnya lambat; yang ditampung per koneksi
//   dan arah hanya sekitar [_window].
// - Protokolnya tidak mengenal setengah-tutup. Klien yang selesai mengirim
//   tetap dilayani sampai balasannya habis atau pod diam 10 detik.
//
// Isi koneksi tidak pernah masuk ke log atau pesan galat.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'cluster_session.dart';
import 'exit_gate.dart';
import 'kube_access.dart';
import 'kube_channel.dart';
import 'kube_client.dart';
import 'kube_errors.dart';
import 'kubectl_fallback.dart';
import 'log_lines.dart' show sanitizeLogText;
import 'protection.dart';
import 'relations.dart' show labelSelectorOf;
import 'resource_store.dart';

part 'forward_target.dart';

/// Koneksi serentak paling banyak per port-forward. Yang berikutnya langsung
/// ditutup: menahannya hanya membuat aplikasi di seberang tampak macet.
const kMaxForwardConnections = 64;

/// Kanal yang dibuka serentak per port-forward; sisanya mengantre.
const _maxOpening = 6;

/// Data terbesar per pesan ke pod.
const _piece = 32 * 1024;

/// Byte yang ditampung sebelum sisi pengirimnya dijeda, per arah.
const _window = 64 * 1024;

/// Teks galat dari server yang ditampung paling banyak (byte).
const _maxErrorBytes = 1024;

/// Batas waktu satu koneksi; dipendekkan di tes.
class ForwardTiming {
  const ForwardTiming({
    this.opening = const Duration(seconds: 60),
    this.identity = const Duration(seconds: 10),
    this.backends = const Duration(seconds: 15),
    this.quiet = const Duration(seconds: 10),
    this.leftover = const Duration(seconds: 2),
    this.stuck = const Duration(seconds: 60),
    this.linger = const Duration(seconds: 5),
    this.errorGrace = const Duration(seconds: 1),
  });

  /// Dari koneksi diterima sampai data boleh mengalir, termasuk antre.
  final Duration opening;

  /// Memastikan podnya masih yang disetujui.
  final Duration identity;

  /// Menunggu daftar pod pertama.
  final Duration backends;

  /// Pod diam selama ini setelah klien selesai mengirim: selesai.
  final Duration quiet;

  /// Seperti [quiet], bila balasannya sudah ada dan tempat koneksi habis.
  final Duration leftover;

  /// Klien selesai mengirim, tetapi pod tidak membaca sisa kirimannya.
  final Duration stuck;

  /// Menunggu klien menutup setelah semua data diserahkan.
  final Duration linger;

  /// Menunggu server menutup kanal setelah melaporkan galat.
  final Duration errorGrace;
}

/// Tidak bisa diteruskan; [reason] untuk pengguna.
class ForwardRefused implements Exception {
  const ForwardRefused(this.reason);
  final String reason;

  @override
  String toString() => reason;
}

/// Port lokal yang diminta pengguna tidak bisa dipakai.
class LocalPortRefused extends ForwardRefused {
  const LocalPortRefused(super.reason);
}

// --- Port-forward -----------------------------------------------------------

enum ForwardState {
  listening,

  /// Pendengarnya masih ada, tetapi cluster sedang tidak tersambung: koneksi
  /// baru ditolak seketika, dan berfungsi lagi setelah tersambung.
  offline,

  /// Selesai; tidak bisa dihidupkan lagi.
  stopped,
}

/// Satu pendengar lokal. Perubahannya diberitahukan lewat
/// [KubeForwardManager].
class KubeForward {
  KubeForward._(
    this._manager,
    this.target,
    this._lease,
    this._server,
    this._ticket,
  )
    : localPort = _server.port {
    _accepting = _server.listen(
      _accept,
      onError: (_) => _report(
        'Port lokal $localPort gagal menerima sebuah koneksi. Coba lagi.',
      ),
      onDone: () => _halt('Port lokal $localPort ditutup oleh sistem.'),
    );
  }

  final KubeForwardManager _manager;
  final ForwardTarget target;
  final AccessLease _lease;
  final ServerSocket _server;
  final int _ticket;
  late final StreamSubscription<Socket> _accepting;
  final int localPort;

  final _gate = KubeGate(_maxOpening);
  final _connections = <_Connection>{};

  /// Kanal yang belum melepas soketnya, termasuk yang sedang ditutup.
  final _channels = <KubeChannel>{};
  KubeClient? _client;
  _Backends? _backends;
  String? _podUid;
  String? _avoid;

  /// Koneksi yang sedang dibuka atau berjalan.
  int get active => _connections.length;

  /// Semua koneksi yang pernah dilayani, termasuk yang gagal dibuka.
  int get total => _total;
  int _total = 0;

  /// Galat koneksi terakhir; null lagi setelah koneksi yang lebih baru
  /// mendapat balasan dari pod.
  String? get lastError => _lastError;
  String? _lastError;
  int _errorAt = 0;

  /// Terakhir kali sebuah koneksi diakhiri karena pod diam setelah kliennya
  /// selesai mengirim. Hampir selalu wajar (kliennya sudah pergi), jadi bukan
  /// [lastError]; berguna bila ada balasan yang ternyata terpotong.
  String? get lastNote => _lastNote;
  String? _lastNote;

  /// Pod siap yang kini terlihat oleh pemantau target ini.
  @visibleForTesting
  List<String> get readyPods => [
    for (final p in _backends?.ready() ?? const <Map<String, dynamic>>[])
      _str(_meta(p)['name']),
  ];

  /// Pod yang terakhir dipakai, dan port-nya di sana.
  String? get pod => _pod;
  String? _pod;
  int? get podPort => _podPort;
  int? _podPort;

  ForwardState get state => _stopped
      ? ForwardState.stopped
      : _client == null
      ? ForwardState.offline
      : ForwardState.listening;
  bool _stopped = false;

  /// Kenapa berhenti sendiri; null bila dihentikan pengguna.
  String? get stopReason => _stopReason;
  String? _stopReason;

  /// Server tidak melayani WebSocket (lihat
  /// [ChannelRejected.websocketUnsupported]), jadi tidak ada koneksi yang
  /// akan berhasil lewat jalur ini. false lagi setelah ada kanal yang terbuka
  /// atau sesinya tersambung ulang.
  bool get websocketUnsupported => _websocketUnsupported;
  bool _websocketUnsupported = false;

  /// Koneksi terakhir dibuka lewat kubectl, bukan WebSocket.
  bool get viaKubectl => _viaKubectl;
  bool _viaKubectl = false;

  void _accept(Socket socket) {
    if (!_stopped && _connections.length >= kMaxForwardConnections) {
      _makeRoom();
    }
    if (_stopped || _connections.length >= kMaxForwardConnections) {
      socket.done.ignore();
      socket.destroy();
      if (!_stopped) {
        _report(
          'Sudah ada $kMaxForwardConnections koneksi serentak, jadi koneksi '
          'berikutnya ditutup. Tutup sebagian, lalu coba lagi.',
        );
      }
      return;
    }
    final c = _Connection(this, socket, ++_total);
    _connections.add(c);
    c.start();
    _manager._changed();
  }

  /// Lepaskan koneksi yang paling lama diam, bila ada yang boleh dilepas.
  void _makeRoom() {
    _Connection? oldest;
    for (final c in _connections) {
      if (c.leftover && (oldest == null || c.quietFor > oldest.quietFor)) {
        oldest = c;
      }
    }
    if (oldest == null) return;
    oldest.end();
    _report(
      'Batas $kMaxForwardConnections koneksi serentak tercapai, jadi koneksi '
      'yang paling lama diam ditutup lebih awal untuk memberi tempat. '
      'Balasannya bisa terpotong bila kliennya masih menunggu.',
      at: _total + 1, // tidak dihapus oleh koneksi yang diberi tempat
    );
  }

  /// Galat koneksi; dihapus oleh balasan untuk koneksi setelah nomor [at].
  void _report(String message, {int? at}) {
    if (_stopped) return;
    _lastError = _clean(message);
    _errorAt = at ?? _total;
    _manager._changed();
  }

  void _note(String message) {
    _lastNote = message;
    _manager._changed();
  }

  /// Koneksi nomor [connection] mendapat balasan.
  void _answered(int connection) {
    if (_lastError == null || connection <= _errorAt) return;
    _lastError = null;
    _manager._changed();
  }

  /// Keadaan sesi atau akses mungkin berubah.
  void _sync(KubeClient? client) {
    if (_stopped) return;
    if (_lease.expired) {
      _halt(
        'Tab ini sudah pindah ke server atau jalur lain, jadi port-forward '
        'dihentikan. Buka lagi bila masih diperlukan.',
      );
      return;
    }
    if (identical(client, _client)) return;
    // Kanal lama ikut tertutup bersama kliennya.
    _endAll();
    unawaited(_closeKubectls());
    _viaKubectl = false;
    _backends?.dispose();
    _backends = null;
    _client = client;
    _websocketUnsupported = false;
    final t = target;
    if (client != null && !t.isPod) {
      _backends = _Backends(
        client,
        type: t.type,
        namespace: t.namespace,
        name: t.name,
        uid: t.uid,
        port: t.port,
        object: t._object,
        onGone: _halt,
      );
    }
    _manager._changed();
  }

  void _endAll() {
    for (final c in _connections.toList()) {
      c.end(hard: true);
    }
    for (final c in _channels.toList()) {
      c.terminate(_dropped);
    }
  }

  Future<void> _halt([String? reason]) {
    if (_stopped) return Future.value();
    _stopped = true;
    _stopReason = reason == null ? null : _clean(reason);
    _lease.revoke();
    _accepting.cancel().ignore();
    final closed = _server.close().then<void>((_) {}, onError: (_) {});
    _endAll();
    final kubectls = _closeKubectls();
    _backends?.dispose();
    _backends = null;
    _client = null;
    _manager._changed();
    return Future.wait([closed, kubectls]);
  }

  // --- Lewat kubectl ----------------------------------------------------------

  /// Yang dipakai koneksi berikutnya, untuk pod ber-uid dan port [_kubectlTo].
  Future<KubectlForward>? _kubectl;
  KubectlForward? _current;
  (String uid, int port)? _kubectlTo;

  /// Semua yang belum selesai dihentikan, termasuk untuk pod sebelumnya.
  final _kubectls = <KubectlForward>{};

  /// kubectl yang terhubung ke pod [to], yang sudah dipastikan sesudah ia
  /// terhubung. Satu proses dipakai bersama semua koneksi ke pod itu.
  Future<KubectlForward> _kubectlFor(
    KubectlFallback fallback,
    KubeClient client,
    _Pick to,
  ) {
    final key = (to.uid, to.port);
    final ready = _kubectl;
    if (ready != null && key == _kubectlTo && !(_current?.dead ?? true)) {
      return ready;
    }
    _current?.retire();
    final k = fallback.forward(
      namespace: target.namespace,
      pod: to.name,
      port: to.port,
      lease: _lease,
      onTrouble: _report,
      ticket: _ticket,
    );
    _kubectls.add(k);
    _current = k;
    _kubectlTo = key;
    return _kubectl = _openKubectl(k, client, to);
  }

  Future<KubectlForward> _openKubectl(
    KubectlForward k,
    KubeClient client,
    _Pick to,
  ) async {
    try {
      await _mustBe(client, to); // jangan menyambung ke yang jelas diganti
      await k.open();
      // Sejak "Forwarding from", kubectl terikat ke satu pod: yang bernama ini
      // saat itu. Masih ber-uid sama sekarang berarti pod itulah orangnya.
      await _mustBe(client, to);
      _lease.issue(); // aksesnya bisa berubah selagi menunggu
      return k;
    } catch (_) {
      if (!target.isPod) _avoid = to.uid;
      unawaited(_closeKubectl(k));
      rethrow;
    }
  }

  Future<void> _mustBe(KubeClient client, _Pick to) async {
    final problem = await _podProblem(client, to);
    if (problem == null) return;
    if (problem.gone && target.isPod) unawaited(_halt(problem.why));
    throw ForwardRefused(problem.why);
  }

  Future<void> _closeKubectl(KubectlForward k) =>
      k.close().then((_) => _kubectls.remove(k));

  Future<void> _closeKubectls() {
    _kubectl = _current = _kubectlTo = null;
    return Future.wait([for (final k in _kubectls.toList()) _closeKubectl(k)]);
  }

  // --- Pengenal pod -----------------------------------------------------------

  /// null bila pod [to] masih ber-uid yang sama; selain itu alasannya, dan
  /// apakah pod itu memang sudah tidak ada.
  Future<({bool gone, String why})?> _podProblem(
    KubeClient client,
    _Pick to, {
    Future<void>? cancel,
  }) async {
    final then = target.isPod
        ? 'jadi port-forward dihentikan.'
        : 'jadi koneksi ditutup sebelum dipakai. Coba lagi; koneksi '
              'berikutnya memilih pod yang siap.';
    final unsure =
        'Pod ${to.name} tidak bisa dipastikan masih yang disetujui, jadi '
        'koneksi ditutup sebelum dipakai.';
    final Object? now;
    try {
      final json = await client
          .getJson(
            '/api/v1/namespaces/${kubeSegment(target.namespace)}/pods/'
            '${kubeSegment(to.name)}',
            cancel: cancel,
          )
          .timeout(_manager.timing.identity);
      now = _meta(json)['uid'];
    } catch (e) {
      final f = describeKubeError(e);
      return f.kind == KubeFailureKind.notFound
          ? (gone: true, why: 'Pod ${to.name} sudah tidak ada, $then')
          : (
              gone: false,
              why:
                  '$unsure '
                  '${e is TimeoutException ? 'Server tidak menjawab.' : f.full}',
            );
    }
    if (now is! String || now.isEmpty) return (gone: false, why: unsure);
    if (now == to.uid) return null;
    return (
      gone: true,
      why:
          'Pod ${to.name} sudah diganti pod baru bernama sama, $then'
          '${target.isPod ? ' Buka lagi bila pod yang baru yang dimaksud.' : ''}',
    );
  }
}

final _dropped = KubeFailure(
  KubeFailureKind.other,
  'Port-forward ini sudah dihentikan.',
);

const _offline =
    'Cluster sedang tidak tersambung, jadi koneksi ditolak. Port-forward '
    'berfungsi lagi setelah cluster tersambung.';

/// Satu koneksi TCP lokal dan kanalnya.
class _Connection {
  _Connection(this._f, this._socket, this._number);

  final KubeForward _f;
  final Socket _socket;
  final int _number;

  late final StreamSubscription<Uint8List> _fromClient;
  StreamSubscription<(int, Uint8List)>? _fromPod;
  KubeChannel? _channel;
  KubeTicket? _ticket;
  Timer? _openTimer;
  Timer? _quietTimer;
  Timer? _stuckTimer;
  Timer? _errorTimer;
  Timer? _lingerTimer;

  /// Selesai saat koneksi ini berakhir; memutus pembukaan yang berjalan.
  final _gone = Completer<void>();
  bool _ended = false;

  /// Podnya sudah dipastikan: data boleh mengalir.
  bool _ready = false;

  /// Klien selesai mengirim.
  bool _clientDone = false;

  /// Tidak ada lagi data dari pod.
  bool _podDone = false;

  String _pod = '';
  int _port = 0;

  ForwardTiming get _timing => _f._manager.timing;

  void start() {
    // Galat tulis bisa hanya muncul di sini setelah klien selesai mengirim.
    _socket.done.then((_) {}, onError: (_) => end());
    try {
      _socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {
      // Sudah putus: ketahuan lewat langganannya.
    }
    _fromClient = _socket.listen(
      _onClient,
      onError: (_) => end(),
      onDone: _onClientDone,
    );
    _openTimer = Timer(
      _timing.opening,
      () => _refuse(
        'Koneksi ke ${_f.target.name} tidak terbuka dalam '
        '${_timing.opening.inSeconds} detik. Coba lagi.',
      ),
    );
    unawaited(_open());
  }

  // --- Membuka --------------------------------------------------------------

  Future<void> _open() async {
    final client = _f._client;
    if (client == null) return _refuse(_offline);
    try {
      _f._lease.issue(); // hanya bertanya: tolak sebelum menunggu apa pun
      final turn = Completer<void>();
      _ticket = _f._gate.enter(turn.complete);
      await turn.future;
      if (_ended) return;

      final t = _f.target;
      final _Pick to;
      if (t.isPod) {
        to = (name: t.name, uid: t.uid, port: t.podPort!);
      } else {
        final backends = _f._backends!;
        await backends.settle(_timing.backends);
        if (_ended) return;
        to = backends.pick(current: _f._podUid, avoid: _f._avoid);
      }
      _pod = to.name;
      _port = to.port;

      KubeChannel channel;
      var viaKubectl = false;
      try {
        channel = await client.openPortForward(
          namespace: t.namespace,
          pod: to.name,
          port: to.port,
          targetKind: t.type.kind,
          targetName: t.name,
          grant: _f._lease.issue(),
          cancel: _gone.future,
        );
      } on ChannelRejected catch (e) {
        if (_ended) return;
        final kubectl = _f._manager._kubectl;
        if (!e.websocketUnsupported || kubectl == null) {
          if (e.websocketUnsupported) {
            _f._websocketUnsupported = true;
          } else {
            _f._avoid = to.uid;
          }
          if (t.isPod && e.failure.kind == KubeFailureKind.notFound) {
            if (!await _samePod(client) || _ended) return;
          }
          return _refuse(e.failure.full);
        }
        // Satu-satunya penolakan yang menjamin belum ada yang diteruskan, jadi
        // hanya di sini jalur lain boleh dicoba.
        _f._websocketUnsupported = viaKubectl = true;
        channel = await (await _f._kubectlFor(kubectl, client, to)).connect();
      }
      if (_ended) {
        channel.terminate(_dropped);
        return;
      }
      _f._websocketUnsupported = _f._viaKubectl = viaKubectl;
      _channel = channel;
      final channels = _f._channels..add(channel);
      unawaited(channel.done.then((_) => channels.remove(channel)));

      // Belum didengarkan: sampai podnya dipastikan, data kedua arah tertahan.
      if (t.isPod && (!await _samePod(client) || _ended)) return;
      _f._lease.issue(); // aksesnya bisa berubah selagi menunggu

      _openTimer?.cancel();
      _ticket?.release();
      _f
        .._pod = to.name
        .._podPort = to.port
        .._podUid = to.uid;
      if (_f._avoid == to.uid) _f._avoid = null;
      _ready = true;
      _fromPod = channel.frames.listen(_onFrame, onDone: _onPodDone);
      unawaited(_pump());
      _f._manager._changed();
    } on AccessDenied catch (e) {
      _refuse(e.reason);
      _f._manager._sync(); // sewanya mungkin gugur untuk seterusnya
    } on ForwardRefused catch (e) {
      _refuse(e.reason);
    } on KubectlFailed catch (e) {
      _refuse(e.reason);
    } catch (e) {
      _refuse(describeKubeError(e).full);
    }
  }

  /// Pod target masih ber-uid yang disetujui. Bila tidak, atau tidak bisa
  /// dipastikan, koneksi ini sudah diakhiri (dan port-forward-nya dihentikan
  /// bila pod itu memang sudah tidak ada).
  ///
  /// Harus dibaca SESUDAH kanal terbuka: uid yang masih sama sesudahnya
  /// berarti pod itulah yang tersambung. Sebelumnya saja tidak cukup.
  Future<bool> _samePod(KubeClient client) async {
    final t = _f.target;
    final problem = await _f._podProblem(client, (
      name: t.name,
      uid: t.uid,
      port: t.podPort!,
    ), cancel: _gone.future);
    if (_ended) return false;
    if (problem == null) return true;
    if (problem.gone) {
      unawaited(_f._halt(problem.why));
    } else {
      _refuse(problem.why);
    }
    return false;
  }

  void _refuse(String message) {
    if (_ended) return;
    _f._report(message);
    end();
  }

  // --- Klien → pod ----------------------------------------------------------

  final _up = ListQueue<Uint8List>();
  int _upBytes = 0;
  final _quietFor = Stopwatch();
  bool _gotReply = false;
  bool _pumping = false;

  void _onClient(Uint8List data) {
    if (_ended || _podDone) return; // tidak ada lagi yang menerimanya
    _up.add(data);
    _upBytes += data.length;
    if (_upBytes >= _window) _fromClient.pause();
    unawaited(_pump());
  }

  Future<void> _pump() async {
    final channel = _channel;
    if (!_ready || _pumping || channel == null) return;
    _pumping = true;
    try {
      while (true) {
        while (_up.isNotEmpty) {
          final data = _up.first;
          for (var i = 0; i < data.length; i += _piece) {
            if (_clientDone) _armStuck();
            await channel.flush();
            if (_ended || _podDone || channel.closed) return;
            channel.send(
              0,
              Uint8List.sublistView(data, i, min(i + _piece, data.length)),
            );
          }
          _up.removeFirst();
          _upBytes -= data.length;
          if (_upBytes < _window && _fromClient.isPaused) _fromClient.resume();
        }
        if (_clientDone) _armStuck();
        await channel.flush();
        if (_ended || _podDone || channel.closed) return;
        if (_up.isEmpty) break;
      }
      if (_clientDone) _armQuiet();
    } finally {
      _pumping = false;
    }
  }

  /// Klien sudah selesai, balasannya sudah diserahkan semua, dan pod diam:
  /// hampir pasti klien yang sudah pergi (soketnya tidak bisa membedakannya
  /// dari setengah-tutup). Boleh memberi tempat bagi koneksi baru, supaya
  /// klien yang menyambung berkali-kali tidak menghabiskan batasnya sendiri.
  bool get leftover =>
      _quietFor.isRunning &&
      quietFor >= _timing.leftover &&
      _gotReply &&
      _unflushed == 0 &&
      _flushing == null;

  Duration get quietFor => _quietFor.elapsed;

  void _onClientDone() {
    _clientDone = true;
    if (_ended) return;
    if (_podDone) {
      // [_finish] mungkin masih menyerahkan data terakhir.
      if (_lingerTimer != null) end();
      return;
    }
    if (_pumping) _armStuck(); // menunggu pod sejak sebelum klien selesai
    unawaited(_pump());
  }

  /// Sisa kiriman klien yang sudah selesai belum bisa diserahkan: beri batas,
  /// karena kliennya mungkin sudah pergi dan tidak akan ada yang memutusnya.
  /// Dihitung dari kemajuan terakhir, ke arah mana pun.
  void _armStuck() {
    _stuckTimer?.cancel();
    _stuckTimer = Timer(_timing.stuck, () {
      if (_flushing != null) return _armStuck(); // klien yang lambat membaca
      _refuse(
        'Pod $_pod tidak membaca kiriman di port $_port selama '
        '${_timing.stuck.inSeconds} detik, jadi koneksinya ditutup dan sisa '
        'kirimannya tidak sampai.',
      );
    });
  }

  /// Klien sudah selesai mengirim, tetapi pod tidak bisa diberi tahu: tunggu
  /// balasannya sampai habis atau diam.
  void _armQuiet() {
    _stuckTimer?.cancel();
    _stuckTimer = null;
    if (_unflushed > 0 && _flushing == null) _flush();
    _quietFor
      ..reset()
      ..start();
    _quietTimer?.cancel();
    _quietTimer = Timer(_timing.quiet, () {
      // Bukan pod yang diam, melainkan klien yang lambat membaca.
      if (_flushing != null) return _armQuiet();
      _f._note(
        'Sebuah koneksi ditutup karena kliennya sudah selesai mengirim dan '
        'pod $_pod diam selama ${_timing.quiet.inSeconds} detik. Ini wajar '
        'bila kliennya memang sudah pergi; bila balasannya terpotong, '
        'mintalah klien tetap membuka koneksinya sampai selesai.',
      );
      unawaited(_finish());
    });
  }

  // --- Pod → klien ----------------------------------------------------------

  /// Byte nomor port yang sudah dibuang, per kanal.
  final _portBytes = [0, 0];
  int _unflushed = 0;
  Future<void>? _flushing;
  final _error = BytesBuilder();

  void _onFrame((int, Uint8List) frame) {
    var (channel, data) = frame;
    if (_ended || _podDone || channel > 1) return;
    final skip = min(2 - _portBytes[channel], data.length);
    _portBytes[channel] += skip;
    if (skip == data.length) return;
    data = Uint8List.sublistView(data, skip);
    if (channel == 1) return _onPodError(data);
    _f._answered(_number);
    _gotReply = true;
    _socket.add(data);
    _unflushed += data.length;
    if (_unflushed >= _window) _flush();
    if (_quietTimer != null) {
      _armQuiet();
    } else if (_stuckTimer != null) {
      _armStuck();
    }
  }

  void _flush() {
    _unflushed = 0;
    _fromPod?.pause();
    _flushing = _socket.flush().then<void>(
      (_) {
        _flushing = null;
        if (_ended) return;
        _fromPod?.resume();
        // Diamnya dihitung sejak klien menerima, bukan sejak pod mengirim.
        if (_quietTimer != null && !_podDone) _armQuiet();
      },
      onError: (_) => end(),
    );
  }

  void _onPodError(Uint8List data) {
    final room = _maxErrorBytes - _error.length;
    if (room > 0) {
      _error.add(Uint8List.sublistView(data, 0, min(room, data.length)));
    }
    // Biasanya server langsung menutup kanalnya.
    _errorTimer ??= Timer(_timing.errorGrace, () => unawaited(_finish()));
  }

  void _onPodDone() => unawaited(_finish());

  String? _problem() {
    if (_error.isEmpty) return _channel?.failure?.full;
    final text = _clean(
      utf8.decode(_error.toBytes(), allowMalformed: true),
      _maxErrorBytes,
    );
    // Sebabnya ada di ujung, sesudah id pod dan namespace jaringannya.
    final cause = text.length <= 200
        ? text
        : '…${String.fromCharCodes(text.runes.toList().reversed.take(200).toList().reversed)}';
    return text.toLowerCase().contains('connection refused')
        ? 'Tidak ada yang mendengarkan di port $_port pod $_pod. Periksa nomor '
              'port-nya, dan apakah aplikasinya sudah berjalan.'
        : 'Koneksi ke port $_port pod $_pod gagal di server'
              '${cause.isEmpty ? '.' : ': $cause'}';
  }

  // --- Akhir ----------------------------------------------------------------

  /// Sisi pod selesai: serahkan semua yang sudah diterima ke klien, tutup
  /// arah itu, lalu tunggu klien ikut menutup. Soket yang langsung dibuang
  /// selagi klien masih mengirim bisa membuat data terakhirnya hilang.
  Future<void> _finish() async {
    if (_ended || _podDone) return;
    _podDone = true;
    _quietTimer?.cancel();
    _stuckTimer?.cancel();
    _errorTimer?.cancel();
    final problem = _problem();
    if (problem != null) _f._report(problem);
    _fromPod?.cancel().ignore(); // menutup kanalnya
    _up.clear();
    _upBytes = 0;
    if (_fromClient.isPaused) _fromClient.resume();
    try {
      await _flushing;
      if (_ended) return;
      await _socket.flush();
      if (_ended) return;
      _socket.close().ignore();
    } catch (_) {
      return end();
    }
    if (_clientDone) return end();
    _lingerTimer = Timer(_timing.linger, end);
  }

  /// Lepaskan semuanya. [hard]: tanpa menunggu server menutup kanalnya.
  void end({bool hard = false}) {
    if (_ended) return;
    _ended = true;
    for (final t in [
      _openTimer,
      _quietTimer,
      _stuckTimer,
      _errorTimer,
      _lingerTimer,
    ]) {
      t?.cancel();
    }
    _ticket?.release();
    _gone.complete();
    _up.clear();
    _fromClient.cancel().ignore();
    _socket.destroy();
    final channel = _channel;
    if (hard) channel?.terminate(_dropped);
    _fromPod?.cancel().ignore();
    channel?.close().ignore();
    _f._connections.remove(this);
    _f._manager._changed();
  }
}

// --- Pengelola --------------------------------------------------------------

/// Semua port-forward satu tab cluster. Dimiliki tab itu: buang SEBELUM
/// `KubeAccess` dan [ClusterSession]-nya.
class KubeForwardManager extends ChangeNotifier {
  KubeForwardManager({
    required this._session,
    required this._access,
    this._kubectl,
    this.timing = const ForwardTiming(),
  }) {
    _session.addListener(_sync);
    _access.addListener(_sync);
    _all.add(this);
  }

  static final _all = <KubeForwardManager>{};

  /// App akan berhenti: tutup semua pendengar di semua tab. Yang sedang
  /// dibuka menolak sendiri lewat [ExitGate].
  static Future<bool> stopAll() => Future.wait([
    for (final m in _all)
      for (final f in m._forwards) f._halt(ExitGate.reason),
  ]).then((_) => true);

  final ClusterSession _session;
  final KubeAccess _access;

  /// Pengganti bila server tidak melayani WebSocket; null = tidak ada.
  final KubectlFallback? _kubectl;
  final ForwardTiming timing;

  /// Urut dibuka. Yang berhenti sendiri tetap ada, dengan
  /// [KubeForward.stopReason], sampai [stop] dipanggil untuknya.
  List<KubeForward> get forwards => List.unmodifiable(_forwards);
  final _forwards = <KubeForward>[];
  final _resolving = <_Backends>{};

  /// Pemutus permintaan [resolve] yang sedang berjalan.
  final _requests = <Completer<void>>{};
  bool _notifying = false;
  bool _disposed = false;

  void _changed() {
    if (_notifying || _disposed) return;
    // Digabung, dan di luar tumpukan yang sedang mengubah keadaan.
    _notifying = true;
    scheduleMicrotask(() {
      _notifying = false;
      if (!_disposed) notifyListeners();
    });
  }

  void _sync() {
    if (_disposed) return;
    for (final f in _forwards.toList()) {
      f._sync(_session.client);
    }
  }

  static const _closed = ForwardRefused('Tab cluster ini sudah ditutup.');

  /// Periksa [object] (seperti yang tampil di tabel) dan [port]-nya di
  /// server, sebelum pengguna diminta menyetujui apa pun. Belum ada yang
  /// dibuka. Melempar [ForwardRefused] bila tidak bisa diteruskan; belum ada
  /// pod siap hanya menjadi [ForwardTarget.warning].
  Future<ForwardTarget> resolve(
    KubeResourceType type,
    Map<String, dynamic> object,
    ForwardPort port,
  ) async {
    if (_disposed) throw _closed;
    if (!ForwardTarget.supports(type)) {
      throw ForwardRefused('Port-forward tidak tersedia untuk ${type.kind}.');
    }
    if (port.number case final n? when n < 1 || n > 65535) {
      throw const ForwardRefused('Port tujuan harus antara 1 dan 65535.');
    }
    final client = _session.client;
    if (client == null) {
      throw const ForwardRefused(
        'Cluster ini sedang tidak tersambung. Tunggu sampai tersambung, lalu '
        'ulangi.',
      );
    }
    final route = _session.routeIdentity;
    final namespace = _str(_meta(object)['namespace']);
    final name = _str(_meta(object)['name']);
    final what = '${type.kind} $name';

    final Map<String, dynamic> now;
    final cancel = Completer<void>();
    _requests.add(cancel);
    try {
      now = await client.getJson(
        type.path(namespace: namespace, name: name),
        cancel: cancel.future,
      );
    } catch (e) {
      if (_disposed) throw _closed;
      final f = describeKubeError(e);
      throw ForwardRefused(
        f.kind == KubeFailureKind.notFound
            ? '$what sudah tidak ada.'
            : '$what tidak bisa diperiksa. ${_clean(f.full)}',
      );
    } finally {
      _requests.remove(cancel);
    }
    if (_disposed) throw _closed;
    final uid = _str(_meta(now)['uid']);
    final shown = _str(_meta(object)['uid']);
    if (uid.isEmpty || (shown.isNotEmpty && shown != uid)) {
      throw ForwardRefused(
        uid.isEmpty
            ? '$what tidak bisa dikenali: server tidak mengirim uid-nya.'
            : '$what sudah diganti yang baru bernama sama. Pilih lagi dari '
                  'tabel bila yang baru yang dimaksud.',
      );
    }

    ForwardTarget target(
      int local, {
      _Pick? pick,
      int ready = 0,
      String? warning,
    }) => ForwardTarget._(
      type: type,
      namespace: namespace,
      name: name,
      uid: uid,
      port: port,
      object: now,
      route: route,
      preferredLocalPort: local,
      pod: pick?.name,
      podPort: pick?.port,
      readyPods: ready,
      warning: warning,
    );

    final spec = _map(now['spec']);
    if (type.kind == 'Pod') {
      final number = _podPort(spec, port, what);
      if (_meta(now)['deletionTimestamp'] != null ||
          _map(now['status'])['phase'] != 'Running') {
        throw ForwardRefused('$what tidak sedang berjalan.');
      }
      return target(
        number,
        pick: (name: name, uid: uid, port: number),
        ready: _Backends._ready(now) ? 1 : 0,
      );
    }
    final local = type.kind == _services
        ? _servicePort(now, port).$1
        : _podPort(_map(_map(spec['template'])['spec']), port, what);

    final backends = _Backends(
      client,
      type: type,
      namespace: namespace,
      name: name,
      uid: uid,
      port: port,
      object: now,
    );
    _resolving.add(backends);
    try {
      await backends.settle(timing.backends);
      if (_disposed) throw _closed;
      final pick = backends.pick();
      return target(local, pick: pick, ready: backends.ready().length);
    } on _NoReadyPod catch (e) {
      return target(local, warning: e.reason);
    } on ForwardRefused catch (e) {
      throw ForwardRefused(_clean(e.reason));
    } finally {
      _resolving.remove(backends);
      backends.dispose();
    }
  }

  static String _taken(int port) =>
      'Port lokal $port sudah dipakai program lain. Pilih port lain, atau '
      'kosongkan agar dipilihkan.';

  /// Kenapa [port], yang diketik pengguna, tidak bisa dipakai sebagai port
  /// lokal; null bila bisa.
  Future<String?> localPortProblem(int port) => _portProblem(port, typed: true);

  Future<String?> _portProblem(int port, {required bool typed}) async {
    if (port < 1 || port > 65535) {
      return 'Port lokal harus antara 1024 dan 65535.';
    }
    if (port < 1024) {
      return 'Port lokal $port butuh hak root karena di bawah 1024. Pakai '
          'port 1024 ke atas.';
    }
    if (_forwards.any((f) => !f._stopped && f.localPort == port)) {
      return 'Port lokal $port sudah dipakai port-forward lain di tab ini.';
    }
    // `localhost` bisa berarti 127.0.0.1 maupun ::1, jadi keduanya harus
    // bebas, juga dari program yang mendengarkan di semua alamat.
    final families = <InternetAddress>[];
    for (final address in [
      InternetAddress.loopbackIPv4,
      InternetAddress.loopbackIPv6,
    ]) {
      try {
        await (await ServerSocket.bind(address, port)).close();
        families.add(address);
      } on SocketException catch (e) {
        if (address.type == InternetAddressType.IPv4 ||
            !_noAddress.contains(e.osError?.errorCode)) {
          return _taken(port);
        }
      }
    }
    for (final address in families) {
      if (!await _wildcardFree(address, port)) return _taken(port);
    }
    // Port yang tidak diketik pengguna tidak pernah disambung: pendengar
    // sekali pakai milik program lain (`nc -l`) akan habis karenanya.
    if (!typed) return null;
    for (final address in families) {
      try {
        final s = await Socket.connect(
          address,
          port,
          timeout: const Duration(milliseconds: 300),
        );
        s.destroy();
        return _taken(port);
      } on SocketException catch (e) {
        if (!_connectionRefused.contains(e.osError?.errorCode)) {
          return 'Port lokal $port tidak bisa dipastikan bebas. Pilih port '
              'lain, atau kosongkan agar dipilihkan.';
        }
      }
    }
    return null;
  }

  // Nomor galat di macOS, Linux, Windows.

  /// Komputer ini tidak punya alamat, atau keluarga alamat, itu.
  static const _noAddress = {49, 47, 99, 97, 10049, 10047};
  static const _connectionRefused = {61, 111, 10061};

  /// Tidak ada program yang mendengarkan [port] di semua alamat. Pendengar
  /// seperti itu tidak menghalangi bind ke [loopback], tetapi menghalangi bind
  /// ke alamat wildcard yang sama.
  ///
  /// Yang di-bind soket KLIEN yang menyambung ke pendengar kita sendiri:
  /// tidak ada yang sempat terbuka ke jaringan, dan program lain tidak
  /// tersentuh.
  static Future<bool> _wildcardFree(InternetAddress loopback, int port) async {
    ServerSocket? own;
    try {
      own = await ServerSocket.bind(loopback, 0);
      // Sisi ini menutup lebih dulu, supaya [port] tidak tertinggal TIME_WAIT.
      own.listen((s) {
        s.done.ignore();
        s.destroy();
      });
      final s = await Socket.connect(
        loopback,
        own.port,
        sourceAddress: loopback.type == InternetAddressType.IPv4
            ? InternetAddress.anyIPv4
            : InternetAddress.anyIPv6,
        sourcePort: port,
        timeout: const Duration(seconds: 1),
      );
      s.done.ignore();
      await s.drain<void>().then((_) {}, onError: (_) {});
      s.destroy();
      return true;
    } on SocketException {
      return false;
    } finally {
      unawaited(own?.close());
    }
  }

  /// Buka pendengar di 127.0.0.1 untuk [t]. [grant] dari `access.request`
  /// dengan target [ForwardTarget.grantTarget].
  ///
  /// Tanpa [localPort]: port yang sama dengan tujuannya bila bebas dan bukan
  /// di bawah 1024, selain itu port bebas mana pun. Dengan [localPort]: port
  /// itu, atau [LocalPortRefused] (izinnya belum terpakai bila sudah jelas
  /// tidak bisa). Selain itu melempar [ForwardRefused] atau [AccessDenied].
  Future<KubeForward> open(
    ForwardTarget t, {
    int? localPort,
    required AccessGrant grant,
  }) async {
    if (_disposed) throw _closed;
    final ticket = ExitGate.ticket();
    if (grant.target != t.grantTarget) {
      throw const AccessDenied('Izin ini untuk tujuan lain. Ulangi dari awal.');
    }
    if (t._route != _session.routeIdentity) {
      throw const ForwardRefused(
        'Tab ini sudah pindah ke server atau jalur lain. Pilih tujuannya lagi.',
      );
    }
    var port = localPort ?? t.preferredLocalPort;
    final problem = await _portProblem(port, typed: localPort != null);
    if (_disposed) throw _closed;
    if (problem != null) {
      if (localPort != null) throw LocalPortRefused(problem);
      port = 0;
    }
    final lease = grant.lease(KubeAction.portForward);
    ServerSocket? server;
    try {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
    } on SocketException {
      // Diserobot sejak diperiksa.
      if (localPort == null && port != 0 && !_disposed) {
        try {
          server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        } on SocketException {
          // Dilaporkan di bawah.
        }
      }
    }
    final leaving = !ExitGate.allows(ticket);
    if (server == null || _disposed || lease.expired || leaving) {
      lease.revoke();
      unawaited(server?.close());
      if (_disposed) throw _closed;
      if (leaving) throw const ForwardRefused(ExitGate.reason);
      if (server == null && localPort != null) {
        throw LocalPortRefused(_taken(localPort));
      }
      throw ForwardRefused(
        server != null
            ? 'Tab ini sudah pindah ke server atau jalur lain. Pilih tujuannya '
                  'lagi.'
            : 'Tidak ada port lokal yang bisa dibuka di 127.0.0.1.',
      );
    }
    final f = KubeForward._(this, t, lease, server, ticket);
    _forwards.add(f);
    f._sync(_session.client);
    _changed();
    return f;
  }

  /// Hentikan [f] dan hapus dari [forwards]. Semua koneksinya diputus; selesai
  /// setelah port lokalnya dilepas.
  Future<void> stop(KubeForward f) {
    final closed = f._halt();
    if (_forwards.remove(f)) _changed();
    return closed;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _all.remove(this);
    for (final c in _requests) {
      c.complete();
    }
    _session.removeListener(_sync);
    _access.removeListener(_sync);
    for (final b in _resolving.toList()) {
      b.dispose();
    }
    for (final f in _forwards) {
      unawaited(f._halt());
    }
    _forwards.clear();
    super.dispose();
  }
}
