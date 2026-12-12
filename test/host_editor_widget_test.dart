// Tes TAMPILAN editor host: mengetik di kolom dan mengklik tombol sungguhan
// (tanpa jaringan — repository & penguji koneksi diganti tiruan).
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/data/host_providers.dart';
import 'package:nexus_term/src/features/hosts/host_editor.dart';
import 'package:nexus_term/src/features/hosts/key_tools.dart';
import 'package:nexus_term/src/models/ssh_credentials.dart';
import 'package:nexus_term/src/models/ssh_host.dart';
import 'package:nexus_term/src/ssh/connection_test.dart';
import 'package:nexus_term/src/ssh/ssh_errors.dart';
import 'package:nexus_term/src/ssh/ssh_keys.dart';

import 'support/fakes.dart';

// Kolom dicari lewat Key (bukan urutan), jadi tata letak form boleh berubah
// tanpa mematahkan tes.
const _label = 'label', _host = 'host', _port = 'port', _user = 'username';
const _password = 'password';

Finder _field(String name) => find.byKey(Key('host-editor.$name'));

class _Tester {
  final List<SshCredentials> calls = [];
  ConnectionTestResult Function(SshCredentials c) answer =
      (_) => const ConnectionTestResult.success('Linux 6.1.0');

  Future<ConnectionTestResult> call(SshCredentials c) async {
    calls.add(c);
    return answer(c);
  }
}

Future<void> _open(
  WidgetTester tester,
  FakeHostRepository repo, {
  SshHost? existing,
  _Tester? conn,
}) async {
  // Layar tinggi supaya seluruh dialog terlihat tanpa menggulir.
  tester.view.physicalSize = const ui.Size(1000, 2800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(ProviderScope(
    overrides: [
      hostRepositoryProvider.overrideWithValue(repo),
      connectionTesterProvider.overrideWithValue((conn ?? _Tester()).call),
    ],
    child: MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () => showHostEditor(context, existing: existing),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  ));
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

Future<void> _type(WidgetTester tester, String field, String text) async {
  await tester.enterText(_field(field), text);
  await tester.pump();
}

/// Buka bagian "Opsi lanjutan" (terlipat secara bawaan).
Future<void> _openAdvanced(WidgetTester tester) async {
  await tester.tap(_field('advancedToggle'));
  await tester.pumpAndSettle();
}

Future<void> _fillBasics(WidgetTester tester,
    {String user = 'deploy', String password = 'rahasia'}) async {
  await _type(tester, _label, 'web-01');
  await _type(tester, _host, '10.0.0.5');
  await _type(tester, _port, '2200');
  await _type(tester, _user, user);
  if (password.isNotEmpty) await _type(tester, _password, password);
}

bool _dialogOpen() => find.text('Host Baru').evaluate().isNotEmpty ||
    find.text('Edit Host').evaluate().isNotEmpty;

void main() {
  group('peringatan saat mengetik', () {
    testWidgets('username berisi karakter password → peringatan muncul & hilang',
        (tester) async {
      await _open(tester, FakeHostRepository());
      await _type(tester, _user, 'deploy!Rahasia1');
      expect(find.textContaining('karakter tak lazim'), findsOneWidget);
      expect(find.textContaining('password'), findsWidgets);

      await _type(tester, _user, 'deploy');
      expect(find.textContaining('karakter tak lazim'), findsNothing);
    });

    testWidgets('alamat berisi user@ → diarahkan ke kolom Username',
        (tester) async {
      await _open(tester, FakeHostRepository());
      await _type(tester, _host, 'root@10.0.0.5');
      expect(find.textContaining('kolom Username'), findsOneWidget);
      await _type(tester, _host, '10.0.0.5');
      expect(find.textContaining('kolom Username'), findsNothing);
    });

    testWidgets('peringatan tidak menghalangi simpan', (tester) async {
      final repo = FakeHostRepository();
      await _open(tester, repo);
      await _fillBasics(tester, user: r'CORP\alice#1');
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(repo.hosts.single.username, r'CORP\alice#1');
    });
  });

  group('simpan', () {
    testWidgets('host baru tersimpan dengan data & password yang diketik',
        (tester) async {
      final repo = FakeHostRepository();
      await _open(tester, repo);
      await _fillBasics(tester);
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();

      expect(_dialogOpen(), isFalse);
      final h = repo.hosts.single;
      expect(h.label, 'web-01');
      expect(h.host, '10.0.0.5');
      expect(h.port, 2200);
      expect(h.username, 'deploy');
      expect(h.authMethod, SshAuthMethod.password);
      expect(repo.secrets[h.id]!.password, 'rahasia');
    });

    testWidgets('kolom wajib kosong → tidak disimpan', (tester) async {
      final repo = FakeHostRepository();
      await _open(tester, repo);
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(find.text('Wajib diisi'), findsNWidgets(2));
      expect(repo.saveAttempts, 0);
      expect(_dialogOpen(), isTrue);
    });

    testWidgets(
        'Keychain menolak → pesan yang bisa dipahami; Simpan ulang tidak '
        'menggandakan host', (tester) async {
      final repo = FakeHostRepository()..failSaves = true;
      await _open(tester, repo);
      await _fillBasics(tester);

      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Keychain macOS menolak akses'),
          findsOneWidget);
      expect(find.textContaining('PlatformException'), findsNothing);
      expect(_dialogOpen(), isTrue);

      // Gagal lagi, lalu berhasil.
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      repo.failSaves = false;
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();

      expect(repo.saveAttempts, 3);
      expect(repo.hosts, hasLength(1));
      expect(_dialogOpen(), isFalse);
    });

    testWidgets('edit: password dikosongkan → password lama dipertahankan',
        (tester) async {
      const host = SshHost(
          id: 'a', label: 'lama', host: '10.0.0.5', username: 'deploy');
      final repo = FakeHostRepository(
          hosts: [host], secrets: {'a': const HostSecret(password: 'pw-lama')});
      await _open(tester, repo, existing: host);
      await _type(tester, _label, 'baru');
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(repo.hosts.single.label, 'baru');
      expect(repo.secrets['a']!.password, 'pw-lama');
    });
  });

  group('tes koneksi', () {
    testWidgets('berhasil → menampilkan user@host dan info server',
        (tester) async {
      final conn = _Tester();
      await _open(tester, FakeHostRepository(), conn: conn);
      await _fillBasics(tester);
      await tester.tap(find.text('Tes koneksi'));
      await tester.pumpAndSettle();

      expect(find.text('Tersambung sebagai deploy@10.0.0.5'), findsOneWidget);
      expect(find.text('Linux 6.1.0'), findsOneWidget);
      final c = conn.calls.single;
      expect((c.host, c.port, c.username, c.password),
          ('10.0.0.5', 2200, 'deploy', 'rahasia'));
    });

    testWidgets('gagal login → pesan menyebut username yang diketik',
        (tester) async {
      final conn = _Tester()
        ..answer = (c) => ConnectionTestResult.failed(describeSshError(
            Exception('SSHAuthFailError'),
            credentials: c));
      await _open(tester, FakeHostRepository(), conn: conn);
      await _fillBasics(tester, user: 'deploy!Rahasia1');
      await tester.tap(find.text('Tes koneksi'));
      await tester.pumpAndSettle();
      expect(find.text('Login ditolak untuk user "deploy!Rahasia1".'),
          findsOneWidget);
      expect(find.text('Periksa username dan password.'), findsOneWidget);
    });

    testWidgets('hasil lama dibuang begitu data koneksi diubah',
        (tester) async {
      await _open(tester, FakeHostRepository());
      await _fillBasics(tester);
      await tester.tap(find.text('Tes koneksi'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Tersambung sebagai'), findsOneWidget);

      await _type(tester, _user, 'orang-lain');
      expect(find.textContaining('Tersambung sebagai'), findsNothing);
    });

    testWidgets('password belum diisi → diberi tahu, tanpa mencoba konek',
        (tester) async {
      final conn = _Tester();
      await _open(tester, FakeHostRepository(), conn: conn);
      await _fillBasics(tester, password: '');
      await tester.tap(find.text('Tes koneksi'));
      await tester.pumpAndSettle();
      expect(find.text('Isi password dulu.'), findsOneWidget);
      expect(conn.calls, isEmpty);
    });

    testWidgets('host/username kosong → diberi tahu', (tester) async {
      final conn = _Tester();
      await _open(tester, FakeHostRepository(), conn: conn);
      await tester.tap(find.text('Tes koneksi'));
      await tester.pumpAndSettle();
      expect(find.text('Isi Host dan Username dulu.'), findsOneWidget);
      expect(conn.calls, isEmpty);
    });

    testWidgets('edit: kolom password kosong → memakai password tersimpan',
        (tester) async {
      const host = SshHost(
          id: 'a', label: 'srv', host: '10.0.0.5', username: 'deploy');
      final conn = _Tester();
      await _open(
        tester,
        FakeHostRepository(
            hosts: [host],
            secrets: {'a': const HostSecret(password: 'pw-tersimpan')}),
        existing: host,
        conn: conn,
      );
      await tester.tap(find.text('Tes koneksi'));
      await tester.pumpAndSettle();
      expect(conn.calls.single.password, 'pw-tersimpan');
    });

    testWidgets('tidak menyimpan apa pun', (tester) async {
      final repo = FakeHostRepository();
      await _open(tester, repo);
      await _fillBasics(tester);
      await tester.tap(find.text('Tes koneksi'));
      await tester.pumpAndSettle();
      expect(repo.saveAttempts, 0);
      expect(_dialogOpen(), isTrue);
    });
  });

  group('SSH key', () {
    testWidgets('buat key baru → kartu public key tampil; simpan menaruh key',
        (tester) async {
      final repo = FakeHostRepository();
      await _open(tester, repo);
      await _fillBasics(tester, password: '');
      await tester.tap(find.text('SSH Key'));
      await tester.pumpAndSettle();
      expect(find.byType(PublicKeyPanel), findsNothing);

      await tester.tap(find.text('Buat key baru (ed25519)'));
      await tester.pumpAndSettle();
      expect(find.byType(PublicKeyPanel), findsOneWidget);
      expect(find.text('ssh-ed25519'), findsOneWidget);
      expect(find.textContaining('SHA256:'), findsOneWidget);

      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      final h = repo.hosts.single;
      expect(h.authMethod, SshAuthMethod.key);
      final secret = repo.secrets[h.id]!;
      expect(secret.privateKey, contains('BEGIN OPENSSH PRIVATE KEY'));
      // Key yang tersimpan cocok dengan public key yang tadi ditampilkan.
      expect(describePrivateKey(secret.privateKey!).type, 'ssh-ed25519');
      expect(secret.passphrase, '');
    });

    testWidgets('metode key tanpa key → simpan ditolak dengan petunjuk',
        (tester) async {
      final repo = FakeHostRepository();
      await _open(tester, repo);
      await _fillBasics(tester, password: '');
      await tester.tap(find.text('SSH Key'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(find.textContaining('buat key baru dulu'), findsOneWidget);
      expect(repo.saveAttempts, 0);
    });

    testWidgets('edit host ber-key → public key tampil otomatis & bisa disalin',
        (tester) async {
      final key = generateEd25519Key(comment: 'x');
      const host = SshHost(
          id: 'a',
          label: 'srv',
          host: '10.0.0.5',
          username: 'deploy',
          authMethod: SshAuthMethod.key);
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));

      await _open(
        tester,
        FakeHostRepository(
            hosts: [host],
            secrets: {'a': HostSecret(privateKey: key.privatePem)}),
        existing: host,
      );
      expect(find.byType(PublicKeyPanel), findsOneWidget);
      expect(find.text(key.public.fingerprint), findsOneWidget);

      await tester.tap(find.text('Salin public key'));
      await tester.pump();
      expect(copied, startsWith('ssh-ed25519 '));
      expect(copied!.split(' ')[1], key.public.line.split(' ')[1]);
      expect(find.text('Tersalin'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3)); // label kembali
      expect(find.text('Salin public key'), findsOneWidget);
    });

    testWidgets('agent forwarding mati secara bawaan dan ikut tersimpan',
        (tester) async {
      final repo = FakeHostRepository();
      await _open(tester, repo);
      await _fillBasics(tester, password: '');
      await tester.tap(find.text('SSH Key'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Buat key baru (ed25519)'));
      await tester.pumpAndSettle();
      await _openAdvanced(tester);
      await tester.tap(find.text('Agent forwarding'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(repo.hosts.single.forwardAgent, isTrue);
    });

    testWidgets('path key yang diketik dimuat otomatis saat Simpan',
        (tester) async {
      final dir = Directory.systemTemp.createTempSync('hegi-editor-key');
      addTearDown(() => dir.deleteSync(recursive: true));
      final key = generateEd25519Key(comment: 'uji');
      final file = File('${dir.path}/id_ed25519')
        ..writeAsStringSync(key.privatePem);

      final repo = FakeHostRepository();
      await _open(tester, repo);
      await _fillBasics(tester, password: '');
      await tester.tap(find.text('SSH Key'));
      await tester.pumpAndSettle();
      await _type(tester, 'keyPath', file.path);

      // Membaca berkas adalah I/O nyata → jalankan di luar zona waktu-palsu.
      await tester.runAsync(() async {
        await tester.tap(find.text('Simpan'));
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pumpAndSettle();

      final h = repo.hosts.single;
      expect(h.authMethod, SshAuthMethod.key);
      expect(repo.secrets[h.id]!.privateKey, key.privatePem);
    });

    testWidgets('path yang sama diketik lagi setelah membuat key baru → isi '
        'berkasnya yang disimpan', (tester) async {
      final dir = Directory.systemTemp.createTempSync('nexus_key');
      addTearDown(() => dir.deleteSync(recursive: true));
      final key = generateEd25519Key(comment: 'uji');
      final path = '${dir.path}/id_lama';
      File(path).writeAsStringSync(key.privatePem);
      final repo = FakeHostRepository();
      await _open(tester, repo);
      await _fillBasics(tester, password: '');
      await tester.tap(find.text('SSH Key'));
      await tester.pumpAndSettle();

      Future<void> tapReal(Finder f) => tester.runAsync(() async {
            await tester.tap(f);
            await Future<void>.delayed(const Duration(milliseconds: 300));
          });

      await _type(tester, 'keyPath', path);
      await tester.runAsync(() async {
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('id_lama dimuat'), findsOneWidget);

      await tester.tap(find.text('Buat key baru (ed25519)'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Buat key baru'));
      await tester.pumpAndSettle();
      expect(find.textContaining('baru dibuat'), findsOneWidget);

      await _type(tester, 'keyPath', path);
      await tapReal(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(repo.secrets[repo.hosts.single.id]?.privateKey, key.privatePem);
    });

    testWidgets('memilih berkas .pub → dijelaskan, tidak disimpan',
        (tester) async {
      final dir = Directory.systemTemp.createTempSync('hegi-editor-pub');
      addTearDown(() => dir.deleteSync(recursive: true));
      final key = generateEd25519Key(comment: 'uji');
      final file = File('${dir.path}/id_ed25519.pub')
        ..writeAsStringSync(key.public.line);

      final repo = FakeHostRepository();
      await _open(tester, repo);
      await _fillBasics(tester, password: '');
      await tester.tap(find.text('SSH Key'));
      await tester.pumpAndSettle();
      await _type(tester, 'keyPath', file.path);
      await tester.runAsync(() async {
        await tester.tap(find.text('Simpan'));
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pumpAndSettle();

      expect(find.textContaining('Itu public key'), findsOneWidget);
      expect(repo.saveAttempts, 0);
      expect(_dialogOpen(), isTrue);
    });

    testWidgets('path yang tidak ada → pesan jelas, tidak disimpan',
        (tester) async {
      final repo = FakeHostRepository();
      await _open(tester, repo);
      await _fillBasics(tester, password: '');
      await tester.tap(find.text('SSH Key'));
      await tester.pumpAndSettle();
      await _type(tester, 'keyPath', '/tidak/ada/id_ed25519');
      await tester.runAsync(() async {
        await tester.tap(find.text('Simpan'));
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pumpAndSettle();

      expect(find.textContaining('tidak bisa dibaca'), findsOneWidget);
      expect(repo.saveAttempts, 0);
    });
  });

  group('tata letak form', () {
    testWidgets('host baru: opsi lanjutan terlipat, bisa dibuka',
        (tester) async {
      await _open(tester, FakeHostRepository());
      expect(find.text('Sesi persisten (tmux)'), findsNothing);
      expect(_field('startup'), findsNothing);

      await _openAdvanced(tester);
      expect(find.text('Sesi persisten (tmux)'), findsOneWidget);
      expect(_field('startup'), findsOneWidget);
      // Agent forwarding hanya relevan untuk metode SSH Key.
      expect(find.text('Agent forwarding'), findsNothing);
    });

    testWidgets('edit host yang memakai opsi lanjutan → langsung terbuka',
        (tester) async {
      const host = SshHost(
          id: 'a',
          label: 'srv',
          host: '10.0.0.5',
          username: 'deploy',
          persistentSession: true);
      await _open(
          tester,
          FakeHostRepository(
              hosts: [host],
              secrets: {'a': const HostSecret(password: 'x')}),
          existing: host);
      expect(find.text('Sesi persisten (tmux)'), findsOneWidget);
    });

    testWidgets('terlipat: opsi yang menyala tetap terlihat sebagai lencana',
        (tester) async {
      final repo = FakeHostRepository();
      await _open(tester, repo);
      await _fillBasics(tester);
      await _openAdvanced(tester);
      await tester.tap(find.text('Sesi persisten (tmux)'));
      await tester.pumpAndSettle();
      await _type(tester, 'startup', 'htop');
      await _openAdvanced(tester); // lipat lagi
      expect(find.text('Sesi persisten (tmux)'), findsNothing);
      expect(find.text('tmux'), findsOneWidget);
      expect(find.text('startup'), findsOneWidget);

      // Nilainya tetap ikut tersimpan walau bagiannya terlipat.
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(repo.hosts.single.persistentSession, isTrue);
      expect(repo.hosts.single.startupCommand, 'htop');
    });

    testWidgets('nama dikosongkan → memakai alamat host', (tester) async {
      final repo = FakeHostRepository();
      await _open(tester, repo);
      await _type(tester, _host, '10.0.0.5');
      await _type(tester, _user, 'deploy');
      await _type(tester, _password, 'rahasia');
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(repo.hosts.single.label, '10.0.0.5');
    });

    testWidgets('galat "Wajib diisi" hilang begitu kolomnya diisi',
        (tester) async {
      await _open(tester, FakeHostRepository());
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(find.text('Wajib diisi'), findsNWidgets(2));

      await _type(tester, _host, '10.0.0.5');
      await tester.pump();
      expect(find.text('Wajib diisi'), findsOneWidget);
      await _type(tester, _user, 'deploy');
      await tester.pump();
      expect(find.text('Wajib diisi'), findsNothing);
    });

    testWidgets('Enter di kolom password langsung menyimpan', (tester) async {
      final repo = FakeHostRepository();
      await _open(tester, repo);
      await _fillBasics(tester);
      await tester.showKeyboard(_field(_password));
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(repo.hosts, hasLength(1));
      expect(_dialogOpen(), isFalse);
    });

    testWidgets('tombol aksi tetap terlihat di jendela pendek', (tester) async {
      await _open(tester, FakeHostRepository());
      // Perkecil jendela setelah dialog terbuka.
      tester.view.physicalSize = const ui.Size(900, 520);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      // Simpan & Tes koneksi ada di kaki dialog yang tidak ikut tergulir.
      final save = tester.getRect(find.text('Simpan'));
      expect(save.bottom, lessThan(520));
      expect(tester.getRect(find.text('Tes koneksi')).bottom, lessThan(520));
      expect(tester.getRect(find.text('Host Baru')).top, greaterThan(0));
    });
  });

  group('teks tempelan di kolom Host', () {
    String text(WidgetTester tester, String name) =>
        tester.widget<TextFormField>(_field(name)).controller!.text;

    testWidgets('ssh -p … user@host dipecah saat pindah kolom', (tester) async {
      await _open(tester, FakeHostRepository());
      await _type(tester, _host, 'ssh -p 2222 root@10.0.0.5');
      await tester.tap(_field(_password));
      await tester.pumpAndSettle();
      expect(text(tester, _host), '10.0.0.5');
      expect(text(tester, _user), 'root');
      expect(text(tester, _port), '2222');
      expect(find.textContaining('kolom Username'), findsNothing);
    });

    testWidgets('user@host:port dipecah saat Simpan ditekan', (tester) async {
      final repo = FakeHostRepository();
      await _open(tester, repo);
      await _type(tester, _host, 'deploy@web.example.com:2200');
      await _type(tester, _password, 'rahasia');
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      final h = repo.hosts.single;
      expect((h.host, h.port, h.username), ('web.example.com', 2200, 'deploy'));
      expect(h.label, 'web.example.com');
    });

    testWidgets('Tes koneksi memakai hasil pemecahan', (tester) async {
      final conn = _Tester();
      await _open(tester, FakeHostRepository(), conn: conn);
      await _type(tester, _host, 'root@10.0.0.5');
      await _type(tester, _password, 'pw');
      await tester.tap(find.text('Tes koneksi'));
      await tester.pumpAndSettle();
      final c = conn.calls.single;
      expect((c.host, c.username), ('10.0.0.5', 'root'));
    });

    testWidgets('alamat biasa (termasuk IPv6) tidak diubah', (tester) async {
      await _open(tester, FakeHostRepository());
      await _type(tester, _host, '2001:db8::1');
      await _type(tester, _user, 'deploy');
      await tester.tap(_field(_password));
      await tester.pumpAndSettle();
      expect(text(tester, _host), '2001:db8::1');
      expect(text(tester, _user), 'deploy');
      expect(text(tester, _port), '22');
    });
  });

  group('expandHomePath', () {
    test('memperluas ~ dan ~/', () {
      expect(expandHomePath('~/.ssh/id', '/Users/u'), '/Users/u/.ssh/id');
      expect(expandHomePath('~', '/Users/u'), '/Users/u');
    });

    test('path lain tidak diubah', () {
      expect(expandHomePath('/etc/key', '/Users/u'), '/etc/key');
      expect(expandHomePath('~lain/key', '/Users/u'), '~lain/key');
      expect(expandHomePath('rel/key', '/Users/u'), 'rel/key');
    });

    test('tanpa HOME → apa adanya', () {
      expect(expandHomePath('~/.ssh/id', null), '~/.ssh/id');
      expect(expandHomePath('~/.ssh/id', ''), '~/.ssh/id');
    });
  });

  group('privateKeyFileProblem', () {
    final key = generateEd25519Key(comment: 'uji');

    test('private key yang sah → tidak ada masalah', () {
      expect(privateKeyFileProblem('id_ed25519', key.privatePem), isNull);
      expect(
          privateKeyFileProblem('id_rsa',
              '-----BEGIN RSA PRIVATE KEY-----\nabc\n-----END RSA PRIVATE KEY-----'),
          isNull);
    });

    test('public key dikenali dari isi maupun akhiran .pub', () {
      expect(privateKeyFileProblem('kunci', key.public.line),
          contains('public key'));
      expect(privateKeyFileProblem('id_ed25519.pub', 'apa saja'),
          contains('public key'));
      expect(privateKeyFileProblem('k', 'ecdsa-sha2-nistp256 AAAA'),
          contains('public key'));
    });

    test('berkas kosong / bukan key', () {
      expect(privateKeyFileProblem('k', '   \n'), contains('kosong'));
      expect(privateKeyFileProblem('catatan.txt', 'halo dunia'),
          contains('bukan private key'));
    });
  });
}
