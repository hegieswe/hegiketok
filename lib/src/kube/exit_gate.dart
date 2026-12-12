// Larangan memulai kubectl atau pendengar baru sejak app diminta berhenti.
//
// Bukan bendera yang harus dimatikan lagi: tiap shell, port-forward, dan
// terminal mengambil karcis saat pengguna membukanya, dan menutup app
// membatalkan semua karcis yang sudah diambil, selamanya. Bila app ternyata
// tidak jadi berhenti, yang dibuka sesudahnya mendapat karcis baru.
abstract final class ExitGate {
  static const reason =
      'App sedang ditutup, jadi ini dihentikan. Bila app tidak jadi ditutup, '
      'buka lagi.';

  static int _round = 0;

  /// Penutupan yang berjalan, dan sampai kapan paling lama.
  static final _closing = <Object, Duration>{};
  static final _clock = Stopwatch()..start();

  /// Diambil saat pengguna membuka sesuatu, sebelum menunggu apa pun. Selama
  /// app sedang ditutup, karcisnya tidak pernah berlaku.
  static int ticket() =>
      _closing.values.any((until) => until > _clock.elapsed) ? -1 : _round;

  /// Tanyakan tepat sebelum memulai, tanpa `await` di antaranya.
  static bool allows(int ticket) => ticket == _round;

  /// Batalkan semua karcis, lalu jalankan [close]. Tidak menunggu lebih lama
  /// dari [limit]; false bila itu terlampaui.
  static Future<bool> closing(
    Duration limit,
    Future<bool> Function() close,
  ) async {
    _round++;
    final key = Object();
    _closing[key] = _clock.elapsed + limit;
    try {
      return await close().timeout(limit, onTimeout: () => false);
    } finally {
      _closing.remove(key);
    }
  }

  /// Panggil [next] berulang, menunggu yang dikembalikannya, sampai ia
  /// mengembalikan null: yang muncul selagi menutup ikut ditutup.
  ///
  /// false bila [limit] terlampaui; sejak itu [next] tidak dipanggil lagi,
  /// supaya yang dibuka pengguna sesudahnya tidak ikut ditutup. Yang sudah
  /// ditunggu tetap diselesaikan.
  static Future<bool> drain(Duration limit, Future<void>? Function() next) {
    var late = false;
    Future<bool> run() async {
      while (!late) {
        final batch = next();
        if (batch == null) return true;
        await batch;
      }
      return false;
    }

    return run().timeout(
      limit,
      onTimeout: () {
        late = true;
        return false;
      },
    );
  }
}
