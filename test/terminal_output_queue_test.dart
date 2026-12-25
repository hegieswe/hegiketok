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

  test('dispose melepas jeda sumbernya', () async {
    final t = Terminal()..resize(80, 24);
    final q = TerminalOutputQueue(t);
    final source = StreamController<Uint8List>();
    q.pipe(source.stream);
    source.add(Uint8List.fromList(List.filled(600 * 1024, 0x61)));
    await Future<void>.delayed(Duration.zero);
    expect(source.isPaused, isTrue);
    q.dispose();
    expect(source.isPaused, isFalse);
    await source.close();
  });
}
