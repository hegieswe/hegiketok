import 'dart:async';

/// Batas waktu satu percobaan tanpa pengguna, termasuk semua hop.
const kUnattendedSshLimit = Duration(seconds: 30);

/// Batas tiap tahap jaringan (tunnel, jabat tangan + login) pada percobaan
/// yang dimulai pengguna. Cukup longgar untuk login yang menunggu persetujuan
/// di ponsel.
const kSshPhaseLimit = Duration(seconds: 60);

/// Percobaan dibatalkan pemanggilnya (tab ditutup, atau digantikan).
class SshAttemptCancelled implements Exception {
  const SshAttemptCancelled();
  @override
  String toString() => 'Percobaan SSH dibatalkan';
}

/// Batas waktu dan pembatalan satu panggilan `connectSsh`.
///
/// Begitu waktunya habis atau [cancel] dipanggil, semua yang sedang ditunggu
/// gagal seketika, soket setengah terbuka ditutup, dan hasil yang datang
/// belakangan dibuang lewat `late` pada [guard].
class SshAttempt {
  /// Dimulai pengguna: tiap tahap jaringan dibatasi [phase]. Waktu selama
  /// dialog terbuka ([asking]) atau kredensial dibaca tidak dihitung.
  SshAttempt.interactive({Duration phase = kSshPhaseLimit})
      : unattended = false,
        _phaseLimit = phase;

  /// Berjalan sendiri: seluruhnya dibatasi [total], dan tidak boleh
  /// menampilkan dialog (host key baru/berubah langsung ditolak).
  SshAttempt.unattended({Duration total = kUnattendedSshLimit})
      : unattended = true,
        _phaseLimit = null {
    _total = Timer(total, _expire);
  }

  final bool unattended;
  final Duration? _phaseLimit;
  Timer? _total;
  Timer? _phase;
  bool _inPhase = false;
  Object? _aborted;
  final _onAbort = <void Function(Object error)>[];

  void _expire() => _abort(TimeoutException('SSH tidak merespons'));

  void cancel() => _abort(const SshAttemptCancelled());

  void _abort(Object error) {
    if (_aborted != null) return;
    _aborted = error;
    finish();
    for (final f in [..._onAbort]) {
      f(error);
    }
    _onAbort.clear();
  }

  /// Percobaan selesai: hentikan semua batas waktu.
  void finish() {
    _total?.cancel();
    _endPhase();
  }

  void _startPhase() {
    final limit = _phaseLimit;
    if (limit == null) return;
    _inPhase = true;
    _phase?.cancel();
    _phase = Timer(limit, _expire);
  }

  void _endPhase() {
    _inPhase = false;
    _phase?.cancel();
    _phase = null;
  }

  /// Lempar bila percobaan ini sudah habis waktu atau dibatalkan.
  void check() {
    final e = _aborted;
    if (e != null) throw e;
  }

  /// Tunggu [op], tetapi berhenti bila percobaan ini berakhir lebih dulu.
  /// Hasil [op] yang datang sesudah itu diserahkan ke [late] untuk ditutup.
  /// [network] = tahap jaringan, dihitung terhadap batas per tahap.
  Future<T> guard<T>(
    Future<T> Function() op, {
    void Function(T value)? late,
    bool network = true,
  }) async {
    check();
    final out = Completer<T>();
    void abort(Object e) {
      if (!out.isCompleted) out.completeError(e);
    }

    _onAbort.add(abort);
    if (network) _startPhase();
    unawaited(op().then<void>((v) {
      out.isCompleted ? late?.call(v) : out.complete(v);
    }, onError: (Object e, StackTrace s) {
      if (!out.isCompleted) out.completeError(e, s);
    }));
    try {
      return await out.future;
    } finally {
      _onAbort.remove(abort);
      if (network) _endPhase();
    }
  }

  /// Pengguna sedang ditanya lewat [op]; batas tahap dimulai lagi dari awal
  /// sesudah ia menjawab.
  Future<T> asking<T>(Future<T> Function() op) async {
    _phase?.cancel();
    try {
      return await op();
    } finally {
      if (_inPhase && _aborted == null) _startPhase();
    }
  }
}
