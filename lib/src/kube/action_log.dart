// Catatan aksi lokal (§7.2 butir 7): setiap aksi pengubah dicatat ke berkas
// app sebelum dijalankan, lalu hasilnya ditambahkan setelah selesai.
//
// Format: satu objek JSON per baris (JSONL). Baris `begin` memuat siapa dan
// apa; baris `finish` hanya id, waktu, hasil, dan keterangan. Keduanya
// digabung per id saat dibaca. Tidak pernah memuat body permintaan, isi
// YAML, nilai Secret, atau token: field-nya tetap, dan keterangannya
// dipotong.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'private_temp_dir.dart' show setMode;

/// Nama berkas catatan di folder data app; putaran lama berakhiran `.1`.
const kActionLogFileName = 'kube-actions.jsonl';

/// Batas ukuran berkas sebelum diputar ke `.1`.
const kActionLogMaxBytes = 5 * 1024 * 1024;

/// Panjang maksimum keterangan (dalam karakter Unicode).
const kActionDetailMax = 500;

enum ActionOutcome { started, succeeded, failed, uncertain, cancelled }

/// Satu aksi. Dari [ActionLog.watch], [outcome] sudah hasil akhirnya;
/// [ActionOutcome.started] berarti hasilnya tidak pernah dicatat.
class ActionRecord {
  const ActionRecord({
    this.id,
    required this.time,
    required this.contextName,
    required this.contextFile,
    required this.server,
    this.namespace,
    required this.kind,
    required this.name,
    required this.verb,
    required this.dryRun,
    this.outcome = ActionOutcome.started,
    this.detail,
  });

  /// Diisi [ActionLog] saat dibaca; diabaikan oleh [ActionLog.begin].
  final String? id;
  final DateTime time;
  final String contextName;
  final String contextFile;
  final String server;
  final String? namespace;
  final String kind;
  final String name;
  final String verb;
  final bool dryRun;
  final ActionOutcome outcome;
  final String? detail;

  ActionRecord _finished(ActionOutcome o, String? d) => ActionRecord(
    id: id,
    time: time,
    contextName: contextName,
    contextFile: contextFile,
    server: server,
    namespace: namespace,
    kind: kind,
    name: name,
    verb: verb,
    dryRun: dryRun,
    outcome: o,
    detail: d ?? detail,
  );
}

/// Sejauh mana permintaan nyata sebuah aksi sampai ke cluster, untuk pesan
/// [ActionLog.finish] yang gagal.
enum ActionSent {
  /// Dry-run, atau batal sebelum permintaan nyata dikirim.
  notSent,

  /// Terkirim dan ditolak server: tidak ada yang berubah.
  rejected,

  /// Terkirim, hasilnya tidak diketahui.
  uncertain,

  /// Terkirim dan diterapkan.
  applied,
}

/// Catatan tidak bisa ditulis atau dibuka. Aksi yang belum tercatat tidak
/// boleh dijalankan.
class ActionLogUnavailable implements Exception {
  const ActionLogUnavailable(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Catatan aksi di berkas [path] (mode 0600), diputar ke `path.1` saat
/// ukurannya mencapai [maxBytes]; paling banyak dua berkas.
///
/// Semua tulis lewat satu antrean, jadi baris dari pemanggil yang
/// tumpang-tindih tidak pernah tersisip. Satu berkas sebaiknya dipegang satu
/// instans (lewat provider).
class ActionLog {
  ActionLog(this.path, {this.maxBytes = kActionLogMaxBytes});

  final String path;
  final int maxBytes;

  String get _rotated => '$path.1';

  Future<void> _queue = Future.value();
  final _changes = StreamController<void>.broadcast(sync: true);
  final _running = <String>{};
  final _random = Random.secure();
  int _seq = 0;

  /// Berkas sudah dipastikan 0600 dan berakhir dengan baris utuh.
  bool _ready = false;

  /// Aksi [id] dimulai lewat instans ini dan hasilnya belum dicatat.
  bool isRunning(String id) => _running.contains(id);

  /// Catat bahwa aksi [r] akan dijalankan. Selesai setelah barisnya
  /// di-`flush` ke berkas; melempar [ActionLogUnavailable] bila gagal.
  Future<String> begin(ActionRecord r) async {
    final id = _newId();
    final line = <String, Object?>{
      't': 'begin',
      'id': id,
      'time': r.time.toUtc().toIso8601String(),
      'contextName': r.contextName,
      'contextFile': r.contextFile,
      'server': _safeServer(r.server),
      'namespace': ?r.namespace,
      'kind': r.kind,
      'name': r.name,
      'verb': r.verb,
      'dryRun': r.dryRun,
      'outcome': ActionOutcome.started.name,
      if (r.detail != null) 'detail': _cap(r.detail!),
    };
    await _append(
      line,
      failure: (where) =>
          'Catatan aksi tidak bisa ditulis ke $where, jadi aksinya tidak '
          'dijalankan. Periksa ruang disk dan izin folder itu, lalu coba lagi.',
    );
    _running.add(id);
    _changes.add(null);
    return id;
  }

  /// Catat hasil aksi [id]. Melempar [ActionLogUnavailable] bila gagal.
  ///
  /// [sent]: sejauh mana permintaan nyatanya sampai ke cluster, supaya pesan
  /// gagalnya tidak menyebut aksinya sudah dijalankan padahal belum, atau
  /// sebaliknya.
  Future<void> finish(
    String id,
    ActionOutcome o, {
    String? detail,
    ActionSent sent = ActionSent.applied,
  }) async {
    final line = <String, Object?>{
      't': 'finish',
      'id': id,
      'time': DateTime.now().toUtc().toIso8601String(),
      'outcome': o.name,
      if (detail != null) 'detail': _cap(detail),
    };
    try {
      // Setelah aksinya dikirim, pesannya tidak boleh menyiratkan aksinya
      // batal, agar pengguna tidak mengulangnya.
      await _append(
        line,
        failure: (where) => switch (sent) {
          ActionSent.applied =>
            'Aksinya sudah dijalankan, tetapi hasilnya tidak bisa dicatat ke '
                '$where. Periksa keadaan objeknya di cluster sebelum mencoba '
                'lagi, lalu periksa ruang disk dan izin folder itu.',
          ActionSent.uncertain =>
            'Permintaannya sudah terkirim tetapi hasilnya tidak pasti, dan '
                'itu tidak bisa dicatat ke $where. Periksa keadaan objeknya '
                'di cluster sebelum mencoba lagi, lalu periksa ruang disk dan '
                'izin folder itu.',
          ActionSent.rejected =>
            'Server menolak permintaannya, jadi tidak ada yang berubah, '
                'tetapi penolakan itu tidak bisa dicatat ke $where. Periksa '
                'ruang disk dan izin folder itu.',
          ActionSent.notSent =>
            'Hasilnya tidak bisa dicatat ke $where. Belum ada perubahan '
                'nyata yang dikirim ke cluster, dan aksinya tidak '
                'dilanjutkan. Periksa ruang disk dan izin folder itu, lalu '
                'coba lagi.',
        },
      );
    } finally {
      _running.remove(id);
      _changes.add(null);
    }
  }

  /// Semua aksi yang tercatat (dua berkas), terbaru dulu; dipancarkan saat
  /// didengar dan lagi setiap kali instans ini menulis.
  Stream<List<ActionRecord>> watch() {
    late final StreamController<List<ActionRecord>> out;
    StreamSubscription<void>? sub;
    var reading = false, dirty = false, closed = false;
    // Satu pembacaan pada satu waktu; perubahan selagi membaca memicu satu
    // pembacaan lagi sesudahnya, jadi yang terakhir selalu terpancar.
    Future<void> refresh() async {
      if (reading) {
        dirty = true;
        return;
      }
      reading = true;
      try {
        do {
          dirty = false;
          try {
            final list = await _read();
            if (closed) return;
            out.add(list);
          } on ActionLogUnavailable catch (e) {
            if (closed) return;
            out.addError(e);
          }
        } while (dirty);
      } finally {
        reading = false;
      }
    }

    out = StreamController<List<ActionRecord>>(
      onListen: () {
        sub = _changes.stream.listen((_) => refresh());
        refresh();
      },
      onCancel: () {
        closed = true;
        return sub?.cancel();
      },
    );
    return out.stream;
  }

  String _newId() {
    final t = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final n = (_seq++).toRadixString(36);
    final rnd = _random.nextInt(1 << 32).toRadixString(36);
    return '$t-$n-$rnd';
  }

  /// [failure] menyusun pesan galat dari "path (sebab)".
  Future<void> _append(
    Map<String, Object?> line, {
    required String Function(String where) failure,
  }) {
    final text = '${jsonEncode(line)}\n';
    final done = _queue.then((_) => _write(text, failure));
    // Antrean jalan terus walau satu tulis gagal.
    _queue = done.then((_) {}, onError: (_) {});
    return done;
  }

  Future<void> _write(
    String text,
    String Function(String where) failure,
  ) async {
    try {
      final file = File(path);
      var size = await file.exists() ? await file.length() : -1;
      if (size >= maxBytes) {
        await file.rename(_rotated);
        await _restrict(_rotated);
        size = -1;
      }
      if (size < 0) {
        await file.parent.create(recursive: true);
        await file.create(exclusive: true);
        _ready = false;
      }
      if (!_ready) {
        await _restrict(path);
        // `.1` lama yang longgar (mis. dari cadangan) ikut dikunci.
        if (await File(_rotated).exists()) await _restrict(_rotated);
        // Ekor terpotong (app mati di tengah tulis) ditutup dulu, supaya
        // baris baru tidak ikut rusak.
        if (size > 0 && !await _endsWithNewline(file)) text = '\n$text';
      }
      final raf = await file.open(mode: FileMode.append);
      try {
        await raf.writeString(text);
        await raf.flush();
      } finally {
        await raf.close();
      }
      _ready = true;
    } on Object catch (e) {
      _ready = false;
      throw ActionLogUnavailable(failure('$path (${_reason(e)})'));
    }
  }

  static Future<void> _restrict(String p) async {
    if ((await File(p).stat()).mode & 0x1ff != 0x180) await setMode(p, '600');
  }

  static Future<bool> _endsWithNewline(File f) async {
    final raf = await f.open();
    try {
      final len = await raf.length();
      if (len == 0) return true;
      await raf.setPosition(len - 1);
      return (await raf.read(1)).first == 0x0a;
    } finally {
      await raf.close();
    }
  }

  static String _reason(Object e) => switch (e) {
    FileSystemException(:final osError?) => osError.message,
    FileSystemException(:final message) => message,
    _ => '$e',
  };

  /// Di atas ukuran ini, catatan diurai di isolate lain supaya tampilan
  /// tidak tersendat (drain menulis ratusan baris selagi dialognya terbuka).
  static const _isolateParseBytes = 256 * 1024;

  Future<List<ActionRecord>> _read() async {
    final files = <Uint8List>[];
    for (final p in [_rotated, path]) {
      try {
        files.add(await File(p).readAsBytes());
      } on PathNotFoundException {
        continue; // belum ada
      } on FileSystemException catch (e) {
        throw ActionLogUnavailable(
          'Catatan aksi tidak terbaca: $p (${_reason(e)}). Periksa izin '
          'berkas itu.',
        );
      }
    }
    final size = files.fold(0, (n, b) => n + b.length);
    if (size < _isolateParseBytes) return _parse(files);
    return Isolate.run(() => _parse(files));
  }

  static List<ActionRecord> _parse(List<Uint8List> files) {
    final begins = <String, ActionRecord>{};
    final order = <String>[];
    for (final bytes in files) {
      final text = utf8.decode(bytes, allowMalformed: true);
      for (final raw in const LineSplitter().convert(text)) {
        final Object? m;
        try {
          m = jsonDecode(raw);
        } on FormatException {
          continue;
        }
        if (m is! Map<String, dynamic>) continue;
        final id = m['id'];
        if (id is! String) continue;
        switch (m['t']) {
          case 'begin':
            final r = _parseBegin(id, m);
            if (r != null && !begins.containsKey(id)) {
              begins[id] = r;
              order.add(id);
            }
          case 'finish':
            final o = _outcome(m['outcome']);
            final b = begins[id];
            final d = m['detail'];
            if (o != null && b != null) {
              begins[id] = b._finished(o, d is String ? d : null);
            }
        }
      }
    }
    return [for (final id in order.reversed) begins[id]!];
  }

  static ActionRecord? _parseBegin(String id, Map<String, dynamic> m) {
    String? s(String k) => m[k] is String ? m[k] as String : null;
    final time = DateTime.tryParse(s('time') ?? '');
    final contextName = s('contextName');
    final contextFile = s('contextFile');
    final server = s('server');
    final kind = s('kind');
    final name = s('name');
    final verb = s('verb');
    final dryRun = m['dryRun'];
    if (time == null ||
        contextName == null ||
        contextFile == null ||
        server == null ||
        kind == null ||
        name == null ||
        verb == null ||
        dryRun is! bool) {
      return null;
    }
    return ActionRecord(
      id: id,
      time: time,
      contextName: contextName,
      contextFile: contextFile,
      server: server,
      namespace: s('namespace'),
      kind: kind,
      name: name,
      verb: verb,
      dryRun: dryRun,
      detail: s('detail'),
    );
  }

  static ActionOutcome? _outcome(Object? v) =>
      ActionOutcome.values.where((o) => o.name == v).firstOrNull;
}

/// Keterangan dipotong ke [kActionDetailMax] karakter (termasuk elipsis).
String _cap(String s) {
  final runes = s.runes;
  if (runes.length <= kActionDetailMax) return s;
  return '${String.fromCharCodes(runes.take(kActionDetailMax - 1))}…';
}

/// URL server tanpa kredensial, query, atau fragmen.
String _safeServer(String server) {
  final u = Uri.tryParse(server);
  if (u == null || !u.hasScheme) {
    return server.split(RegExp('[?#]')).first.split('@').last;
  }
  return Uri(
    scheme: u.scheme,
    host: u.host,
    port: u.hasPort ? u.port : null,
    path: u.path,
  ).toString();
}
