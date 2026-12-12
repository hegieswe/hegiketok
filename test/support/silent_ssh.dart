// Koneksi SSH palsu tanpa jaringan: cukup untuk menguji apa yang terjadi saat
// bastion putus.
import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

/// [SSHSocket] yang diam; [destroy] = koneksi putus.
class SilentSocket implements SSHSocket {
  SilentSocket() {
    _out.stream.listen((_) {});
  }
  final _in = StreamController<Uint8List>();
  final _out = StreamController<List<int>>();
  final _done = Completer<void>();
  bool closed = false;

  @override
  Stream<Uint8List> get stream => _in.stream;
  @override
  StreamSink<List<int>> get sink => _out.sink;
  @override
  Future<void> get done => _done.future;
  @override
  Future<void> close() async => destroy();
  @override
  Future<void> flush() async {}
  @override
  void destroy() {
    if (closed) return;
    closed = true;
    _in.close();
    _done.complete();
  }
}
