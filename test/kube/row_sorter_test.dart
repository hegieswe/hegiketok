import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/features/kube/row_sorter.dart';
import 'package:nexus_term/src/kube/resource_columns.dart';

typedef Obj = Map<String, dynamic>;

void main() {
  int cmp(String a, String b) => naturalCompare(a, b).sign;

  test('naturalCompare: angka sebagai bilangan, huruf besar diabaikan', () {
    expect(cmp('pod-2', 'pod-10'), -1);
    expect(cmp('3', '14'), -1);
    expect(cmp('POD-a', 'pod-B'), -1);
    expect(cmp('a', 'a1'), -1);
    expect(cmp('', 'a'), -1);
    expect(cmp('x007', 'x7'), 0);
    expect(cmp('x007b', 'x7a'), 1);
    expect(cmp('0', '00'), 0);
    // Lebih panjang dari int 64-bit.
    expect(cmp('9' * 30, '1${'0' * 30}'), -1);
  });

  Obj row(int id, int restarts) => {'id': id, 'r': restarts};

  test('pembaruan hanya menghitung kunci objek baru dan sama dengan urut '
      'penuh', () {
    var computed = 0;
    final col = ResourceColumn('Restart', 70, (o) {
      computed++;
      return '${o['r']}';
    });
    final rnd = Random(1);
    var items = [for (var i = 0; i < 20000; i++) row(i, rnd.nextInt(50))];
    for (final asc in [true, false]) {
      final sorter = RowSorter(col, ascending: asc);
      computed = 0;
      sorter.sort(items);
      expect(computed, 20000);
      for (var step = 0; step < 30; step++) {
        items = [...items];
        // Ubah, hapus, sisip — masing-masing satu.
        final m = rnd.nextInt(items.length);
        items[m] = row(items[m]['id'] as int, rnd.nextInt(50));
        items.removeAt(rnd.nextInt(items.length));
        items.insert(rnd.nextInt(items.length), row(90000 + step, 25));
        computed = 0;
        final got = sorter.sort(items);
        expect(computed, lessThanOrEqualTo(2));
        final want = RowSorter(col, ascending: asc).sort(items);
        expect(got.length, want.length);
        for (var i = 0; i < got.length; i++) {
          if (!identical(got[i], want[i])) fail('beda di $i (langkah $step)');
        }
      }
    }
  });

  test('objek yang tersaring keluar lalu kembali masuk lagi', () {
    final col = ResourceColumn('R', 70, (o) => '${o['r']}');
    final a = row(1, 3), b = row(2, 1), c = row(3, 2);
    final s = RowSorter(col, ascending: true);
    expect(s.sort([a, b, c]), [b, c, a]);
    expect(s.sort([a, c]), [c, a]);
    expect(s.sort([a, b, c]), [b, c, a]);
  });

  test('kolom waktu diurut dari waktu asli, bukan teks umur', () {
    final col = ResourceColumn(
      'Umur',
      70,
      (_) => '3h',
      time: (o) => o['t'] as DateTime?,
    );
    final old = {'t': DateTime.utc(2026, 1, 1)};
    final mid = {'t': DateTime.utc(2026, 1, 2)};
    final none = <String, dynamic>{'t': null};
    expect(RowSorter(col, ascending: true).sort([none, old, mid]), [
      mid,
      old,
      none,
    ]);
  });
}
