// Antrean keluaran: yang sampai ke xterm sama persis dengan keluaran normal,
// dibelah di mana pun, dan sumbernya dijeda selama penggambaran tertinggal.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/session/terminal_output_queue.dart';
import 'package:xterm/xterm.dart';

import 'support/terminal_output_cases.dart';

class _Recording extends Terminal {
  _Recording() : super(maxLines: 10000);
  final written = StringBuffer();

  @override
  void write(String data) {
    written.write(data);
    super.write(data);
  }
}

Future<void> _drained(TerminalOutputQueue q) async {
  await Future<void>.delayed(Duration.zero);
  while (q.backlog > 0) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

void main() {
  group('sampai ke xterm byte demi byte', () {
    for (final MapEntry(:key, :value) in normalTerminalOutput.entries) {
      test(key, () async {
        final bytes = utf8.encode(value);
        for (final size in [1, 3, 7, 4096, bytes.length]) {
          final t = _Recording()..resize(80, 24);
          final q = TerminalOutputQueue(t);
          final source = StreamController<Uint8List>();
          q.pipe(source.stream);
          for (var i = 0; i < bytes.length; i += size) {
            final end = i + size > bytes.length ? bytes.length : i + size;
            source.add(Uint8List.fromList(bytes.sublist(i, end)));
          }
          await source.close();
          await _drained(q);
          expect(t.written.toString(), value, reason: 'potongan $size byte');
          q.dispose();
        }
      });
    }
  });

  test('sumber dijeda selama tertinggal, lalu dilanjutkan', () async {
    final t = Terminal(maxLines: 1000)..resize(80, 24);
    final q = TerminalOutputQueue(t);
    var pauses = 0;
    final source = StreamController<Uint8List>(onPause: () => pauses++);
    var done = false;
    q.pipe(source.stream, onDone: () => done = true);
    final chunk = Uint8List.fromList(utf8.encode('${'y' * 1000}\r\n' * 100));
    for (var i = 0; i < 20; i++) {
      source.add(chunk);
    }
    await source.close();
    while (!done) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
      expect(q.backlog, lessThan(1024 * 1024));
    }
    await _drained(q);
    expect(pauses, greaterThan(0));
    q.dispose();
  });

  test('dispose berhenti mendengarkan aliran biasa', () async {
    final t = Terminal()..resize(80, 24);
    final q = TerminalOutputQueue(t);
    final source = StreamController<Uint8List>();
    var seen = 0;
    q.pipe(source.stream, onText: (_) => seen++);
    source.add(Uint8List.fromList(List.filled(600 * 1024, 0x61)));
    await Future<void>.delayed(Duration.zero);
    expect(source.isPaused, isTrue);
    q.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(source.hasListener, isFalse);
    source.add(Uint8List.fromList([0x62]));
    await Future<void>.delayed(Duration.zero);
    expect(seen, 1);
    await source.close();
  });

  group('ackRead', () {
    test('izin baca ditahan selama dijeda dan dibayar saat lanjut', () async {
      final t = Terminal(maxLines: 1000)..resize(80, 24);
      final q = TerminalOutputQueue(t);
      final source = StreamController<Uint8List>();
      var chunks = 0;
      var acks = 0;
      var maxOwed = 0;
      var heldWhilePaused = false;
      q.pipe(source.stream, ackRead: () => acks++);
      // Seperti pembaca PTY: potongan berikutnya baru dikirim sesudah izin.
      final chunk = Uint8List.fromList(List.filled(64 * 1024, 0x61));
      final w = Stopwatch()..start();
      while (chunks < 64) {
        if (acks == chunks) {
          chunks++;
          source.add(chunk);
        }
        await Future<void>.delayed(Duration.zero);
        final owed = chunks - acks;
        if (owed > maxOwed) maxOwed = owed;
        if (owed == 1 && q.backlog > 512 * 1024) heldWhilePaused = true;
        expect(q.backlog, lessThanOrEqualTo(512 * 1024 + 64 * 1024));
        if (w.elapsed.inSeconds > 20) fail('macet');
      }
      await _drained(q);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(acks, chunks);
      expect(maxOwed, 1);
      expect(heldWhilePaused, isTrue);
      q.dispose();
      await source.close();
    });

    test('sesudah dispose sisanya tetap dibaca dan dibuang', () async {
      final t = Terminal()..resize(80, 24);
      final q = TerminalOutputQueue(t);
      final source = StreamController<Uint8List>();
      var acks = 0;
      var done = false;
      q.pipe(source.stream, ackRead: () => acks++, onDone: () => done = true);
      source.add(Uint8List.fromList(List.filled(600 * 1024, 0x61)));
      await Future<void>.delayed(Duration.zero);
      expect(acks, 0, reason: 'antrean penuh: izin ditahan');
      q.dispose();
      expect(acks, 1);
      source.add(Uint8List.fromList([0x62]));
      await Future<void>.delayed(Duration.zero);
      expect(acks, 2);
      expect(t.buffer.getText(), isNot(contains('b')));
      await source.close();
      expect(done, isTrue);
    });
  });

  test('pesan app sesudah sisa keluaran sumber yang sedang berjalan', () async {
    final t = Terminal(maxLines: 1000)..resize(80, 24);
    final q = TerminalOutputQueue(t);
    final source = StreamController<Uint8List>();
    q.pipe(source.stream);
    source.add(Uint8List.fromList(utf8.encode('awal\r\n')));
    await Future<void>.delayed(Duration.zero);
    q.addAfterSources('PESAN\r\n');
    source.add(Uint8List.fromList(utf8.encode('ekor\r\n')));
    await source.close();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(t.buffer.getText(), contains('awal\nekor\nPESAN'));
    // Tanpa sumber: tidak menunggu.
    q.addAfterSources('LAGI');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(t.buffer.getText(), contains('PESAN\nLAGI'));
    q.dispose();
  });

  test('pesan app tetap tampil bila sumbernya tidak kunjung selesai', () async {
    final t = Terminal(maxLines: 1000)..resize(80, 24);
    final q = TerminalOutputQueue(t);
    final source = StreamController<Uint8List>();
    q.pipe(source.stream);
    q.addAfterSources('PESAN');
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    expect(t.buffer.getText(), contains('PESAN'));
    q.dispose();
    await source.close();
  });

  test('then berjalan sesudah yang sudah diantrekan', () async {
    final t = Terminal(maxLines: 10000)..resize(80, 24);
    final q = TerminalOutputQueue(t);
    final order = <String>[];
    q.then(() => order.add('seketika'));
    // Banyak baris baru: digambar dalam banyak giliran.
    q.add([for (var i = 0; i < 20000; i++) 'baris $i'].join('\r\n'));
    q.then(
      () => order.add('sesudah ${t.buffer.getText().contains('baris 19999')}'),
    );
    expect(order, ['seketika']);
    final w = Stopwatch()..start();
    while (order.length < 2 && w.elapsed.inSeconds < 10) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(order, ['seketika', 'sesudah true']);
    q.dispose();
  });

  test('then yang melempar tidak menghentikan antrean', () async {
    final t = Terminal(maxLines: 10000)..resize(80, 24);
    final q = TerminalOutputQueue(t);
    // Banyak baris: digambar dalam banyak giliran, jadi langkahnya mengantre.
    q.add([for (var i = 0; i < 20000; i++) 'baris $i'].join('\r\n'));
    q.add('\r\nawal ');
    q.then(() => throw RangeError('reflow'));
    q.add('lanjut');
    await _drained(q);
    await settleTerminal(t);
    q.add(' dan terus');
    await _drained(q);
    await settleTerminal(t);
    expect(t.buffer.getText(), contains('awal lanjut dan terus'));
    q.dispose();
  });
}
