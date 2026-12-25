import 'dart:async';
import 'dart:collection';
import 'dart:convert';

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
/// dilanjutkan di bawah [_lowWater]: `cat` berkas besar tidak menumpuk di
/// memori, dan datanya tertahan di soket atau PTY seperti biasa.
const _highWater = 512 * 1024;
const _lowWater = 128 * 1024;

/// Keluaran yang tidak dipercaya menuju [terminal]: disaring
/// [TerminalOutputFilter], lalu digambar sepotong-sepotong supaya satu baris
/// log pun tidak bisa membekukan app. Urutannya tetap.
class TerminalOutputQueue {
  TerminalOutputQueue(this.terminal);

  final Terminal terminal;

  final _filter = TerminalOutputFilter();
  final _pending = ListQueue<String>();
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

  final _sources = <StreamSubscription<String>>[];
  bool _paused = false;

  /// Keluaran mentah [bytes] (UTF-8) digambar lewat antrean ini. [bytes]
  /// dijeda selama terlalu banyak yang belum digambar. [onText] melihat
  /// setiap teks yang datang; [onDone] dipanggil saat [bytes] habis.
  void pipe(
    Stream<List<int>> bytes, {
    void Function(String text)? onText,
    void Function()? onDone,
  }) {
    late final StreamSubscription<String> source;
    source = bytes
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(
          (text) {
            add(text);
            onText?.call(text);
          },
          onDone: () {
            _sources.remove(source);
            onDone?.call();
          },
        );
    _sources.add(source);
    if (_paused) source.pause();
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
    _resume();
    _sources.clear();
  }

  void _release() => _queue(_filter.release());

  void _queue(String safe) {
    if (safe.isEmpty || _disposed) return;
    _pending.add(safe);
    _backlog += safe.length;
    if (_backlog > _highWater && !_paused) {
      _paused = true;
      for (final s in [..._sources]) {
        s.pause();
      }
    }
    if (_drawTimer == null && !_drawing) _draw();
  }

  void _resume() {
    if (!_paused) return;
    _paused = false;
    for (final s in [..._sources]) {
      s.resume();
    }
  }

  void _draw() {
    final watch = Stopwatch()..start();
    _drawing = true;
    while (_pending.isNotEmpty && watch.elapsed < _drawSlice) {
      final text = _pending.first;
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
