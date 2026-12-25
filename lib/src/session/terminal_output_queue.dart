import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:xterm/xterm.dart';

import 'terminal_output_filter.dart';

/// Menggambar paling lama sekian sebelum memberi UI giliran.
const _drawSlice = Duration(milliseconds: 6);
const _drawGap = Duration(milliseconds: 2);

/// OSC yang tidak kunjung ditutup ditampilkan sebagai teks: setelah keluaran
/// diam selama [_holdLimit], atau paling lama [_holdTotal].
const _holdLimit = Duration(seconds: 2);
const _holdTotal = Duration(seconds: 6);

/// Sumber dijeda selama yang belum digambar melebihi [_highWater], dan
/// dilanjutkan di bawah [_lowWater], supaya `cat` berkas besar tidak menumpuk
/// di memori. Kanal SSH berhenti mengirim selama dijeda; PTY hanya bila
/// sumbernya memberi `ackRead` (lihat [TerminalOutputQueue.pipe]).
const _highWater = 512 * 1024;
const _lowWater = 128 * 1024;

/// Pesan app ([TerminalOutputQueue.addAfterSources]) ditulis paling lambat
/// sesudah keluaran diam selama ini, walaupun sumbernya belum selesai.
const _afterSourcesLimit = Duration(seconds: 1);

/// Lama izin baca terus diberikan sesudah aliran PTY selesai, satu per
/// milidetik (lihat `_releaseReader`).
const _readerDrain = Duration(seconds: 1);

/// Satu aliran keluaran yang digambar lewat antrean.
class _Source {
  _Source(this.ack);

  late final StreamSubscription<List<int>> subscription;
  late final ByteConversionSink decoder;

  /// Izin membaca potongan berikutnya, atau null (aliran biasa).
  final void Function()? ack;

  /// Potongan yang sudah diterima tetapi izinnya ditahan selama dijeda.
  int owed = 0;

  void payOwed() {
    for (; owed > 0; owed--) {
      ack!();
    }
  }
}

class _TextSink implements Sink<String> {
  _TextSink(this.onText);
  final void Function(String text) onText;

  @override
  void add(String text) => onText(text);

  @override
  void close() {}
}

/// Keluaran yang tidak dipercaya menuju [terminal]: disaring
/// [TerminalOutputFilter], lalu digambar sepotong-sepotong supaya satu baris
/// log pun tidak bisa membekukan app. Urutannya tetap.
class TerminalOutputQueue {
  TerminalOutputQueue(this.terminal);

  final Terminal terminal;

  final _filter = TerminalOutputFilter();
  /// Teks yang aman ([String]) dan langkah [then] (`void Function()`).
  final _pending = ListQueue<Object>();
  int _drawn = 0;
  Timer? _drawTimer;
  bool _drawing = false;
  bool _disposed = false;

  Timer? _holdTimer;
  final _heldFor = Stopwatch();
  int? _heldSequence;

  /// Karakter yang sudah diterima tetapi belum digambar.
  int get backlog => _backlog;
  int _backlog = 0;

  final _sources = <_Source>[];
  bool _paused = false;

  final _afterSources = <String>[];
  Timer? _afterSourcesTimer;

  /// Keluaran mentah [bytes] (UTF-8) digambar lewat antrean ini. [bytes]
  /// dijeda selama terlalu banyak yang belum digambar. [onText] melihat
  /// setiap teks yang datang; [onDone] dipanggil saat [bytes] habis.
  ///
  /// [ackRead]: sumbernya baru membaca potongan berikutnya sesudah dipanggil
  /// sekali untuk tiap potongan (`Pty.start(ackRead: true)`). Dipanggil
  /// sesudah potongannya masuk antrean, dan ditahan selama dijeda, supaya
  /// PTY benar-benar berhenti dibaca.
  void pipe(
    Stream<List<int>> bytes, {
    void Function(String text)? onText,
    void Function()? onDone,
    void Function()? ackRead,
  }) {
    final source = _Source(ackRead);
    source.decoder = const Utf8Decoder(
      allowMalformed: true,
    ).startChunkedConversion(
      _TextSink((text) {
        if (_disposed) return;
        add(text);
        onText?.call(text);
      }),
    );
    source.subscription = bytes.listen(
      (chunk) {
        source.decoder.add(chunk);
        if (ackRead == null) return;
        // Sesudah dispose sisanya tetap dibaca dan dibuang, supaya pembaca
        // PTY tidak tertahan selamanya.
        if (_paused && !_disposed) {
          source.owed++;
        } else {
          ackRead();
        }
      },
      onDone: () {
        if (!_disposed) source.decoder.close();
        if (source.ack != null) _releaseReader(source);
        _sources.remove(source);
        // [onDone] (biasanya [finish]) lebih dulu: teks OSC yang tertahan
        // tampil sebelum pesan app yang menunggu sumbernya selesai.
        onDone?.call();
        if (_sources.isEmpty) _flushAfterSources();
      },
    );
    _sources.add(source);
    if (_paused) source.subscription.pause();
  }

  /// flutter_pty 0.4.2 menutup port keluaran begitu prosesnya keluar, lalu
  /// tidak ada potongan lagi yang sampai ke sini. Pembaca C-nya mungkin masih
  /// menunggu izin untuk potongan yang dibuang port itu, atau buffer PTY masih
  /// berisi (mis. dari proses latar): ia diberi izin terus selama
  /// [_readerDrain] supaya bisa membaca sampai habis. Di macOS keluarnya
  /// pemimpin sesi mencabut tty-nya, jadi pembacanya mendapat EIO dan keluar
  /// dari loopnya. Di Linux tidak: flutter_pty membuka slave di proses app
  /// dan tidak pernah menutupnya, jadi sesudah buffernya habis pembacanya
  /// menunggu di `read()` selamanya (satu thread dan dua fd per tab yang
  /// ditutup; sama dengan sebelum ackRead). Perbaikan sebenarnya ada di
  /// flutter_pty (lihat spec §11/§12).
  ///
  /// Izin lebih hanya membuka mutex yang sudah terbuka. Itu tidak berpengaruh
  /// pada mutex bawaan macOS dan glibc, kecuali glibc dengan lock elision
  /// (TSX) aktif, yang bisa membatalkan unlock atas mutex yang tidak terkunci;
  /// POSIX menyebutnya perilaku tak terdefinisi. Handle PTY tidak pernah
  /// dibebaskan flutter_pty. Di Windows semaphore-nya ditutup flutter_pty saat
  /// proses keluar (handle-nya bisa dipakai ulang), dan pembacanya berhenti
  /// sendiri karena menunggu handle yang ditutup langsung gagal.
  static void _releaseReader(_Source source) {
    if (Platform.isWindows) return;
    source.payOwed();
    final ack = source.ack!;
    var left = _readerDrain.inMilliseconds;
    // Zona akar: bukan timer milik kode yang sedang diuji dengan waktu palsu.
    Zone.root.createPeriodicTimer(const Duration(milliseconds: 1), (timer) {
      ack();
      if (--left <= 0) timer.cancel();
    });
  }

  /// Pesan app sesudah semua yang sudah dikirim sumber yang sedang berjalan:
  /// saat sumbernya selesai, atau paling lambat sesudah keluaran diam
  /// [_afterSourcesLimit].
  void addAfterSources(String text) {
    if (_disposed) return;
    if (_sources.isEmpty) return add(text);
    _afterSources.add(text);
    _afterSourcesTimer ??= Timer(_afterSourcesLimit, _afterSourcesTimeout);
  }

  void _afterSourcesTimeout() {
    _afterSourcesTimer = null;
    if (_paused || _backlog > 0) {
      _afterSourcesTimer = Timer(_afterSourcesLimit, _afterSourcesTimeout);
    } else {
      _flushAfterSources();
    }
  }

  void _flushAfterSources() {
    _afterSourcesTimer?.cancel();
    _afterSourcesTimer = null;
    final texts = [..._afterSources];
    _afterSources.clear();
    texts.forEach(add);
  }

  void add(String text) {
    if (_disposed) return;
    _queue(_filter.add(text));
    _holdTimer?.cancel();
    _holdTimer = null;
    if (_disposed || !_filter.holdsText) return;
    if (_heldSequence != _filter.sequence) {
      _heldSequence = _filter.sequence;
      _heldFor
        ..reset()
        ..start();
    }
    final left = _holdTotal - _heldFor.elapsed;
    _holdTimer = Timer(left < _holdLimit ? left : _holdLimit, _release);
  }

  /// Tidak ada keluaran lagi; yang tertahan dan yang mengantre tetap digambar.
  void finish() {
    _holdTimer?.cancel();
    if (!_disposed) _release();
  }

  void dispose() {
    _disposed = true;
    _holdTimer?.cancel();
    _drawTimer?.cancel();
    _pending.clear();
    _backlog = 0;
    _afterSourcesTimer?.cancel();
    _afterSources.clear();
    _paused = false;
    for (final source in [..._sources]) {
      if (source.ack == null) {
        // Aliran biasa (kanal SSH): tidak perlu dibaca lagi.
        _sources.remove(source);
        unawaited(source.subscription.cancel());
      } else {
        // PTY: dibaca sampai habis dan dibuang, lihat [pipe].
        source.subscription.resume();
        source.payOwed();
      }
    }
  }

  /// Jalankan [action] sesudah semua yang sudah diantrekan tergambar:
  /// seketika bila tidak ada yang menunggu. Untuk perubahan terminal yang
  /// harus berurutan dengan keluarannya, mis. ukuran panel tmux.
  void then(void Function() action) {
    if (_disposed) return;
    if (_pending.isEmpty) return action();
    _pending.add(action);
  }

  void _release() => _queue(_filter.release());

  void _queue(String safe) {
    if (safe.isEmpty || _disposed) return;
    _pending.add(safe);
    _backlog += safe.length;
    if (_backlog > _highWater && !_paused) {
      _paused = true;
      for (final s in [..._sources]) {
        s.subscription.pause();
      }
    }
    if (_drawTimer == null && !_drawing) _draw();
  }

  void _resume() {
    if (!_paused) return;
    _paused = false;
    for (final s in [..._sources]) {
      s.subscription.resume();
      if (s.ack != null) s.payOwed();
    }
  }

  void _draw() {
    final watch = Stopwatch()..start();
    _drawing = true;
    while (_pending.isNotEmpty && watch.elapsed < _drawSlice) {
      final next = _pending.first;
      if (next is! String) {
        _pending.removeFirst();
        // Seperti [writeTerminalPiece]: galat di sini (mis. reflow xterm saat
        // resize) tidak boleh meninggalkan `_drawing` terpasang tanpa timer,
        // yang menghentikan antrean ini selamanya.
        try {
          (next as void Function())();
        } catch (_) {}
        if (_disposed) return;
        continue;
      }
      final text = next;
      final end = terminalPieceEnd(text, _drawn);
      final piece = text.substring(_drawn, end);
      _backlog -= piece.length;
      if (end == text.length) {
        _pending.removeFirst();
        _drawn = 0;
      } else {
        _drawn = end;
      }
      writeTerminalPiece(terminal, piece);
      if (_disposed) return; // oleh pendengar OSC
    }
    _drawing = false;
    if (_backlog < _lowWater) _resume();
    // Dipasang juga saat sudah habis, supaya keluaran berikutnya yang datang
    // seketika tetap memberi UI giliran.
    _drawTimer = Timer(_drawGap, () {
      _drawTimer = null;
      if (_pending.isNotEmpty) _draw();
    });
  }
}
