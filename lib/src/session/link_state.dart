import 'package:flutter/foundation.dart';

import '../ssh/connection_progress.dart';

/// Keadaan koneksi SATU tab.
enum LinkState {
  /// Sedang menyambung (atau menyambung ulang).
  connecting,

  /// Tersambung sekarang.
  connected,

  /// Gagal tersambung, atau terputus dan berhenti mencoba.
  failed,
}

/// Keadaan sebuah host di daftar: gabungan semua tab miliknya.
enum HostLink {
  /// Tidak ada tab/sesi terbuka untuk host ini. BUKAN galat — netral.
  idle,
  connecting,
  connected,
  failed,
}

/// Gabungkan dua keadaan (dipakai tab split): cukup satu panel tersambung
/// untuk dianggap tersambung; kalau tidak, selama masih ada yang mencoba
/// dianggap menyambung; gagal hanya bila keduanya gagal.
LinkState mergeLink(LinkState a, LinkState b) {
  if (a == LinkState.connected || b == LinkState.connected) {
    return LinkState.connected;
  }
  if (a == LinkState.connecting || b == LinkState.connecting) {
    return LinkState.connecting;
  }
  return LinkState.failed;
}

/// Gabungkan keadaan semua tab milik satu host. Tanpa tab → [HostLink.idle].
HostLink mergeHostLink(Iterable<LinkState> tabs) {
  LinkState? acc;
  for (final t in tabs) {
    acc = acc == null ? t : mergeLink(acc, t);
  }
  return switch (acc) {
    null => HostLink.idle,
    LinkState.connecting => HostLink.connecting,
    LinkState.connected => HostLink.connected,
    LinkState.failed => HostLink.failed,
  };
}

/// Keadaan koneksi menurut sebuah [ConnectionProgress] (dipakai panel-panel
/// server): ada galat → gagal; handshake selesai → tersambung; selain itu
/// masih menyambung.
LinkState linkOfProgress(ConnectionProgress p) {
  if (p.error != null) return LinkState.failed;
  return p.finished ? LinkState.connected : LinkState.connecting;
}

/// [LinkState] yang dihitung ulang tiap salah satu [sources] berubah.
class DerivedLink extends ValueNotifier<LinkState> {
  DerivedLink(this._compute, List<Listenable> sources)
    : _sources = List.of(sources),
      super(_compute()) {
    for (final s in _sources) {
      s.addListener(_sync);
    }
  }

  final LinkState Function() _compute;
  final List<Listenable> _sources;
  bool _detached = false;

  void _sync() {
    if (!_detached) value = _compute();
  }

  /// Berhenti mendengarkan sumber. Panggil SEBELUM sumbernya di-dispose.
  void detach() {
    if (_detached) return;
    _detached = true;
    for (final s in _sources) {
      s.removeListener(_sync);
    }
  }

  @override
  void dispose() {
    detach();
    super.dispose();
  }
}
