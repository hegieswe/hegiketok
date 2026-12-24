// Catatan aksi lokal (§7.2 butir 7): JSON per baris, 0600, ditulis tuntas
// sebelum aksi jalan, diputar di 5 MB, baris rusak dilewati.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/action_log.dart';

import '../support/temp_dir.dart';

ActionRecord rec({
  String name = 'api-0',
  String verb = 'delete',
  String contextName = 'dev',
  String contextFile = '/x/config',
  String server = 'https://10.0.0.1:6443',
  String? namespace = 'default',
  String kind = 'Pod',
  bool dryRun = false,
  String? detail,
  DateTime? time,
}) => ActionRecord(
  time: time ?? DateTime.utc(2026, 12, 24, 10),
  contextName: contextName,
  contextFile: contextFile,
  server: server,
  namespace: namespace,
  kind: kind,
  name: name,
  verb: verb,
  dryRun: dryRun,
  detail: detail,
);

List<Map<String, dynamic>> lines(String path) =>
    File(path)
        .readAsLinesSync()
        .where((l) => l.isNotEmpty)
        .map((l) => jsonDecode(l) as Map<String, dynamic>)
        .toList();

int mode(String path) => File(path).statSync().mode & 0x1ff;

void main() {
  late Directory dir;
  late String path;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('hegi-actionlog-');
    path = '${dir.path}/data/kube-actions.jsonl';
  });
  tearDown(() {
    // Folder yang dibuat tidak bisa ditulis dipulihkan dulu agar bisa dihapus.
    Process.runSync('/bin/chmod', ['-R', 'u+rwx', dir.path]);
    deleteTemp(dir, quiet: true);
  });

  test(
    'begin menulis baris lengkap ke berkas sebelum mengembalikan id',
    () async {
      final log = ActionLog(path);
      final id = await log.begin(rec(dryRun: true));
      expect(id, isNotEmpty);
      // Dibaca lewat handle lain, tanpa menunggu apa pun lagi.
      final l = lines(path);
      expect(l, hasLength(1));
      expect(l.single['id'], id);
      expect(l.single['contextName'], 'dev');
      expect(l.single['contextFile'], '/x/config');
      expect(l.single['server'], 'https://10.0.0.1:6443');
      expect(l.single['namespace'], 'default');
      expect(l.single['kind'], 'Pod');
      expect(l.single['name'], 'api-0');
      expect(l.single['verb'], 'delete');
      expect(l.single['dryRun'], true);
      expect(l.single['outcome'], 'started');
    },
  );

  test('finish menambah baris hasil; watch menggabungkan keduanya', () async {
    final log = ActionLog(path);
    final id = await log.begin(rec());
    expect(log.isRunning(id), isTrue);
    await log.finish(id, ActionOutcome.succeeded, detail: 'pod dihapus');
    expect(log.isRunning(id), isFalse);
    final l = lines(path);
    expect(l, hasLength(2));
    expect(l[1]['id'], id);
    expect(l[1]['outcome'], 'succeeded');
    expect(l[1]['detail'], 'pod dihapus');

    final view = await log.watch().first;
    expect(view, hasLength(1));
    expect(view.single.id, id);
    expect(view.single.outcome, ActionOutcome.succeeded);
    expect(view.single.detail, 'pod dihapus');
    expect(view.single.name, 'api-0');
    expect(view.single.time, DateTime.utc(2026, 12, 24, 10));
  });

  test(
    'berkas dibuat 0600; berkas lama yang lebih longgar dirapatkan',
    () async {
      await ActionLog(path).begin(rec());
      expect(mode(path), 0x180);

      final other = '${dir.path}/lama.jsonl';
      File(other).writeAsStringSync('');
      Process.runSync('/bin/chmod', ['644', other]);
      await ActionLog(other).begin(rec());
      expect(mode(other), 0x180);
    },
  );

  test(
    'folder tidak bisa ditulis → ActionLogUnavailable, juga untuk finish',
    () async {
      final locked = Directory('${dir.path}/terkunci')..createSync();
      Process.runSync('/bin/chmod', ['500', locked.path]);
      final log = ActionLog('${locked.path}/kube-actions.jsonl');
      await expectLater(log.begin(rec()), throwsA(isA<ActionLogUnavailable>()));
      await expectLater(
        log.finish('x', ActionOutcome.failed),
        throwsA(isA<ActionLogUnavailable>()),
      );

      // Induknya berkas biasa, bukan folder.
      File('${dir.path}/bukan-folder').writeAsStringSync('x');
      final log2 = ActionLog('${dir.path}/bukan-folder/kube-actions.jsonl');
      await expectLater(
        log2.begin(rec()),
        throwsA(isA<ActionLogUnavailable>()),
      );
    },
  );

  test(
    'pesan ActionLogUnavailable berbahasa Indonesia dan menyebut path',
    () async {
      File('${dir.path}/bukan-folder').writeAsStringSync('x');
      final p = '${dir.path}/bukan-folder/kube-actions.jsonl';
      try {
        await ActionLog(p).begin(rec());
        fail('harus melempar');
      } on ActionLogUnavailable catch (e) {
        expect(e.message, contains('Catatan aksi'));
        expect(e.message, contains(p));
        expect('$e', contains('Catatan aksi'));
      }
    },
  );

  test('pesan gagal begin menyebut aksi tidak dijalankan; pesan gagal finish '
      'tidak, karena aksinya sudah dikirim', () async {
    File('${dir.path}/bukan-folder').writeAsStringSync('x');
    final log = ActionLog('${dir.path}/bukan-folder/kube-actions.jsonl');
    final ActionLogUnavailable b;
    final ActionLogUnavailable f;
    try {
      await log.begin(rec());
      fail('begin harus melempar');
    } on ActionLogUnavailable catch (e) {
      b = e;
    }
    try {
      await log.finish('x', ActionOutcome.succeeded);
      fail('finish harus melempar');
    } on ActionLogUnavailable catch (e) {
      f = e;
    }
    expect(b.message, contains('tidak dijalankan'));
    expect(f.message, isNot(contains('tidak dijalankan')));
    expect(f.message, contains('sudah dijalankan'));
    expect(f.message, contains('sebelum mencoba lagi'));
  });

  test('finish dengan sent: false (dry-run, batal) tidak menyebut aksinya '
      'sudah dijalankan', () async {
    File('${dir.path}/bukan-folder').writeAsStringSync('x');
    final log = ActionLog('${dir.path}/bukan-folder/kube-actions.jsonl');
    try {
      await log.finish('x', ActionOutcome.failed, sent: ActionSent.notSent);
      fail('finish harus melempar');
    } on ActionLogUnavailable catch (e) {
      expect(e.message, isNot(contains('sudah dijalankan')));
      expect(e.message, contains('Belum ada perubahan nyata'));
    }
  });

  test('finish setelah ditolak server atau hasil tidak pasti: kalimatnya '
      'sendiri-sendiri, tidak menyebut sudah dijalankan', () async {
    File('${dir.path}/bukan-folder').writeAsStringSync('x');
    final log = ActionLog('${dir.path}/bukan-folder/kube-actions.jsonl');
    Future<String> message(ActionSent sent) async {
      try {
        await log.finish('x', ActionOutcome.failed, sent: sent);
      } on ActionLogUnavailable catch (e) {
        return e.message;
      }
      fail('finish harus melempar');
    }

    final rejected = await message(ActionSent.rejected);
    expect(rejected, contains('menolak'));
    expect(rejected, contains('tidak ada yang berubah'));
    expect(rejected, isNot(contains('sudah dijalankan')));
    final uncertain = await message(ActionSent.uncertain);
    expect(uncertain, contains('tidak pasti'));
    expect(uncertain, contains('sebelum mencoba lagi'));
    expect(uncertain, isNot(contains('sudah dijalankan')));
  });

  test('di atas 5 MB diputar ke .1; paling banyak dua berkas', () async {
    Directory(File(path).parent.path).createSync(recursive: true);
    // Isi lama (baris rusak juga dilewati saat dibaca) sedikit di atas 5 MB.
    final filler = '${'x' * 1023}\n';
    final sink = File(path).openSync(mode: FileMode.write);
    for (var i = 0; i < 5 * 1024 + 1; i++) {
      sink.writeStringSync(filler);
    }
    sink.closeSync();
    expect(File(path).lengthSync(), greaterThan(5 * 1024 * 1024));

    final log = ActionLog(path);
    final id = await log.begin(rec());
    expect(File('$path.1').lengthSync(), greaterThan(5 * 1024 * 1024));
    expect(lines(path).single['id'], id);
    expect(mode(path), 0x180);

    final names = dir
        .listSync(recursive: true)
        .whereType<File>()
        .map((f) => f.path.split('/').last)
        .toSet();
    expect(names, {'kube-actions.jsonl', 'kube-actions.jsonl.1'});
  });

  test('putaran berikutnya mengganti .1; begin dan finish di berkas berbeda '
      'tetap tergabung', () async {
    final log = ActionLog(path, maxBytes: 600);
    final a = await log.begin(rec(name: 'a'));
    final b = await log.begin(rec(name: 'b'));
    final c = await log.begin(rec(name: 'c'));
    await log.finish(c, ActionOutcome.failed, detail: 'ditolak webhook');
    final files = Directory(File(path).parent.path)
        .listSync()
        .map((f) => f.path.split('/').last)
        .toSet();
    expect(files, {'kube-actions.jsonl', 'kube-actions.jsonl.1'});
    expect(mode('$path.1'), 0x180);

    // Baris begin c di .1, baris hasilnya di berkas utama.
    expect(lines('$path.1').map((l) => l['id']), [a, b, c]);
    expect(lines(path).single['outcome'], 'failed');
    var view = await log.watch().first;
    expect(view.map((r) => r.name).toList(), ['c', 'b', 'a']);
    expect(view.first.outcome, ActionOutcome.failed);
    expect(view.first.detail, 'ditolak webhook');

    // Putaran kedua: .1 lama (a, b, c) dibuang; hasil c tanpa begin-nya
    // tidak ditampilkan.
    await log.begin(rec(name: 'd'));
    await log.begin(rec(name: 'e'));
    await log.begin(rec(name: 'f'));
    expect(
      Directory(File(path).parent.path).listSync().map((f) => f.path).toSet(),
      {path, '$path.1'},
    );
    view = await log.watch().first;
    expect(view.map((r) => r.name).toList(), ['f', 'e', 'd']);
  });

  test(
    'baris rusak dilewati; ekor terpotong tidak menelan baris berikutnya',
    () async {
      final log0 = ActionLog(path);
      final keep = await log0.begin(rec(name: 'utuh'));
      final f = File(path);
      f.writeAsStringSync(
        'bukan json\n'
        '{"t":"begin","id":"q"}\n'
        '[1,2,3]\n'
        '{"t":"begin","id":"r","time":"2026-12-24T10:00:00.000Z","contextNa',
        mode: FileMode.append,
      );
      final log = ActionLog(path);
      final id = await log.begin(rec(name: 'baru'));
      final view = await log.watch().first;
      expect(view.map((r) => r.name).toList(), ['baru', 'utuh']);
      expect(view.first.id, id);
      expect(view.last.id, keep);
    },
  );

  test(
    'detail dipotong 500 karakter; tidak ada field selain yang dikenal',
    () async {
      const secret = 'S3CR3T-palsu-jangan-tercatat';
      final log = ActionLog(path);
      final id = await log.begin(rec(detail: '${'a' * 600}$secret'));
      await log.finish(id, ActionOutcome.uncertain, detail: 'ê' * 700 + secret);
      final raw = File(path).readAsStringSync();
      expect(raw, isNot(contains(secret)));
      final l = lines(path);
      expect((l[0]['detail'] as String).runes.length, lessThanOrEqualTo(500));
      expect((l[1]['detail'] as String).runes.length, lessThanOrEqualTo(500));
      const beginKeys = {
        't',
        'id',
        'time',
        'contextName',
        'contextFile',
        'server',
        'namespace',
        'kind',
        'name',
        'verb',
        'dryRun',
        'outcome',
        'detail',
      };
      const finishKeys = {'t', 'id', 'time', 'outcome', 'detail'};
      expect(beginKeys.containsAll(l[0].keys), isTrue, reason: '${l[0].keys}');
      expect(finishKeys.containsAll(l[1].keys), isTrue, reason: '${l[1].keys}');

      final view = await log.watch().first;
      expect(view.single.detail!.runes.length, lessThanOrEqualTo(500));
    },
  );

  test('kredensial di URL server tidak ikut dicatat', () async {
    final log = ActionLog(path);
    await log.begin(
      rec(server: 'https://admin:rahasia@10.0.0.1:6443/k8s?token=abc'),
    );
    final raw = File(path).readAsStringSync();
    expect(raw, isNot(contains('rahasia')));
    expect(raw, isNot(contains('abc')));
    expect(lines(path).single['server'], 'https://10.0.0.1:6443/k8s');
  });

  test(
    'begin/finish yang tumpang-tindih tidak pernah menyisipkan baris',
    () async {
      final log = ActionLog(path);
      final ids = await Future.wait([
        for (var i = 0; i < 40; i++)
          log.begin(rec(name: 'p$i', detail: 'd' * 400)),
      ]);
      await Future.wait([
        for (final id in ids)
          log.finish(id, ActionOutcome.succeeded, detail: 'ok'),
      ]);
      final l = lines(path); // jsonDecode gagal bila ada baris tersisip
      expect(l, hasLength(80));
      expect(ids.toSet(), hasLength(40));
      final view = await log.watch().first;
      expect(view, hasLength(40));
      expect(view.every((r) => r.outcome == ActionOutcome.succeeded), isTrue);
    },
  );

  test('watch: terbaru dulu, begin tanpa hasil tetap started, dan memancarkan '
      'ulang setelah tulis', () async {
    final first = ActionLog(path);
    final orphan = await first.begin(rec(name: 'lama'));
    // App "berhenti": instans baru tidak tahu aksi itu sedang berjalan.
    final log = ActionLog(path);
    expect(log.isRunning(orphan), isFalse);

    final events = <List<ActionRecord>>[];
    final sub = log.watch().listen(events.add);
    addTearDown(sub.cancel);
    // Pembacaan berkas memakai I/O sungguhan: tunggu sampai terpancar.
    Future<void> until(bool Function(List<ActionRecord> v) ok) async {
      for (var i = 0; i < 200; i++) {
        if (events.isNotEmpty && ok(events.last)) return;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      fail(
        'tidak terpancar; terakhir: ${events.lastOrNull?.map((r) => r.name)}',
      );
    }

    await until((v) => v.length == 1);
    expect(events.last.single.outcome, ActionOutcome.started);

    final id = await log.begin(rec(name: 'baru'));
    await until((v) => v.length == 2);
    expect(events.last.map((r) => r.name).toList(), ['baru', 'lama']);
    await log.finish(id, ActionOutcome.cancelled);
    await until((v) => v.first.outcome != ActionOutcome.started);
    expect(events.last.first.outcome, ActionOutcome.cancelled);
    expect(events.last.last.outcome, ActionOutcome.started);
  });

  test('berkas tidak terbaca (bukan belum ada) → watch memancarkan galat, '
      'bukan daftar kosong', () async {
    final log = ActionLog(path);
    await log.begin(rec());
    Process.runSync('/bin/chmod', ['000', path]);
    await expectLater(
      log.watch().first,
      throwsA(
        isA<ActionLogUnavailable>().having(
          (e) => e.message,
          'message',
          contains('tidak terbaca'),
        ),
      ),
    );
  });

  test('.1 lama yang longgar ikut dikunci 0600 saat tulis pertama', () async {
    Directory(File(path).parent.path).createSync(recursive: true);
    File('$path.1').writeAsStringSync('');
    Process.runSync('/bin/chmod', ['644', '$path.1']);
    await ActionLog(path).begin(rec());
    expect(mode('$path.1'), 0x180);
  });

  test('catatan besar diurai di isolate lain, hasilnya sama', () async {
    final log = ActionLog(path);
    final first = await log.begin(rec(name: 'pertama', detail: 'x' * 400));
    for (var i = 0; i < 800; i++) {
      await log.begin(rec(name: 'p$i', detail: 'x' * 400));
    }
    await log.finish(first, ActionOutcome.succeeded);
    expect(File(path).lengthSync(), greaterThan(256 * 1024));
    final view = await log.watch().first;
    expect(view, hasLength(801));
    expect(view.first.name, 'p799');
    expect(view.last.name, 'pertama');
    expect(view.last.outcome, ActionOutcome.succeeded);
  });

  test('berkas belum ada → watch memancarkan daftar kosong', () async {
    expect(await ActionLog(path).watch().first, isEmpty);
    expect(File(path).existsSync(), isFalse);
  });
}
