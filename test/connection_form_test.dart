// Widget test untuk form koneksi SSH cepat: validasi, hasil, dan pemecahan
// otomatis teks tempelan. Berjalan headless (tanpa koneksi jaringan nyata).

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/ssh/connection_form.dart';
import 'package:nexus_term/src/models/ssh_credentials.dart';

/// Menampung hasil dialog (null selama belum ditutup / dibatalkan).
class _Result {
  SshCredentials? value;
  bool closed = false;
}

Finder _field(String name) => find.byKey(Key('quick-connect.$name'));

void main() {
  // Pembungkus: tombol yang membuka form & menyimpan hasilnya.
  Future<_Result> pumpAndOpen(WidgetTester tester) async {
    final result = _Result();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                result.value = await showSshConnectionForm(context);
                result.closed = true;
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return result;
  }

  testWidgets('menampilkan error validasi saat field wajib kosong',
      (tester) async {
    final result = await pumpAndOpen(tester);

    // Langsung tekan Sambungkan tanpa mengisi apa pun.
    await tester.tap(find.text('Sambungkan'));
    await tester.pumpAndSettle();

    expect(find.text('Host wajib diisi'), findsOneWidget);
    expect(find.text('Username wajib diisi'), findsOneWidget);
    expect(result.closed, isFalse);

    // Galat hilang begitu kolomnya diisi.
    await tester.enterText(_field('host'), '10.0.0.5');
    await tester.pump();
    expect(find.text('Host wajib diisi'), findsNothing);
    expect(find.text('Username wajib diisi'), findsOneWidget);
  });

  testWidgets('mengembalikan kredensial yang benar saat diisi valid',
      (tester) async {
    final result = await pumpAndOpen(tester);

    await tester.enterText(_field('host'), '192.168.1.50');
    await tester.enterText(_field('port'), '2022');
    await tester.enterText(_field('username'), ' deploy ');
    await tester.enterText(_field('password'), 'rahasia');

    await tester.tap(find.text('Sambungkan'));
    await tester.pumpAndSettle();

    // Dialog tertutup dengan hasil yang diketik.
    expect(find.text('Sambungkan'), findsNothing);
    final c = result.value!;
    expect((c.host, c.port, c.username, c.password),
        ('192.168.1.50', 2022, 'deploy', 'rahasia'));
  });

  testWidgets('port kosong / bukan angka → 22', (tester) async {
    final result = await pumpAndOpen(tester);
    await tester.enterText(_field('host'), '10.0.0.5');
    await tester.enterText(_field('port'), '');
    await tester.enterText(_field('username'), 'root');
    await tester.tap(find.text('Sambungkan'));
    await tester.pumpAndSettle();
    expect(result.value!.port, 22);
  });

  testWidgets('Enter di kolom password langsung menyambung', (tester) async {
    final result = await pumpAndOpen(tester);
    await tester.enterText(_field('host'), '10.0.0.5');
    await tester.enterText(_field('username'), 'root');
    await tester.enterText(_field('password'), 'pw');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(result.value!.username, 'root');
  });

  testWidgets('tombol Batal menutup dialog tanpa hasil', (tester) async {
    final result = await pumpAndOpen(tester);
    expect(find.text('Koneksi SSH Cepat'), findsOneWidget);

    await tester.tap(find.text('Batal'));
    await tester.pumpAndSettle();

    expect(find.text('Koneksi SSH Cepat'), findsNothing);
    expect(result.closed, isTrue);
    expect(result.value, isNull);
  });

  testWidgets('Esc dan tombol tutup juga membatalkan', (tester) async {
    var result = await pumpAndOpen(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(result.closed, isTrue);
    expect(result.value, isNull);

    result = await pumpAndOpen(tester);
    await tester.tap(find.byTooltip('Tutup'));
    await tester.pumpAndSettle();
    expect(result.closed, isTrue);
    expect(result.value, isNull);
  });

  group('teks tempelan di kolom Host', () {
    testWidgets('user@host:port dipecah saat pindah kolom', (tester) async {
      await pumpAndOpen(tester);
      await tester.enterText(_field('host'), 'deploy@10.0.0.5:2200');
      await tester.pump();
      // Selagi masih di kolom Host: diberi tahu, belum diubah.
      expect(find.textContaining('kolom Username'), findsOneWidget);

      await tester.tap(_field('password'));
      await tester.pumpAndSettle();
      String text(String name) =>
          tester.widget<TextFormField>(_field(name)).controller!.text;
      expect(text('host'), '10.0.0.5');
      expect(text('username'), 'deploy');
      expect(text('port'), '2200');
      expect(find.textContaining('kolom Username'), findsNothing);
    });

    testWidgets('perintah ssh utuh dipecah saat Sambungkan ditekan',
        (tester) async {
      final result = await pumpAndOpen(tester);
      await tester.enterText(_field('host'), 'ssh -p 2222 root@10.0.0.5');
      await tester.enterText(_field('password'), 'pw');
      // Username sengaja tidak diisi — diambil dari teks tempelan.
      await tester.tap(find.text('Sambungkan'));
      await tester.pumpAndSettle();
      final c = result.value!;
      expect((c.host, c.port, c.username), ('10.0.0.5', 2222, 'root'));
    });

    testWidgets('alamat biasa tidak diutak-atik', (tester) async {
      final result = await pumpAndOpen(tester);
      await tester.enterText(_field('host'), 'web.example.com');
      await tester.enterText(_field('username'), 'deploy');
      await tester.enterText(_field('port'), '2200');
      await tester.tap(find.text('Sambungkan'));
      await tester.pumpAndSettle();
      final c = result.value!;
      expect((c.host, c.port, c.username), ('web.example.com', 2200, 'deploy'));
    });
  });

  testWidgets('username berisi karakter password → peringatan', (tester) async {
    await pumpAndOpen(tester);
    await tester.enterText(_field('username'), 'deploy!Rahasia1');
    await tester.pump();
    expect(find.textContaining('karakter tak lazim'), findsOneWidget);
    await tester.enterText(_field('username'), 'deploy');
    await tester.pump();
    expect(find.textContaining('karakter tak lazim'), findsNothing);
  });
}
