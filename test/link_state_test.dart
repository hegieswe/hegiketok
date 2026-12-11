// Model status koneksi: gabungan antar-panel, antar-tab, dan turunan dari
// progres handshake.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/hosts/host_status_badge.dart';
import 'package:nexus_term/src/session/link_state.dart';
import 'package:nexus_term/src/ssh/connection_progress.dart';

void main() {
  const connecting = LinkState.connecting;
  const connected = LinkState.connected;
  const failed = LinkState.failed;

  group('mergeLink (dua panel split)', () {
    test('satu tersambung sudah cukup', () {
      expect(mergeLink(connected, failed), connected);
      expect(mergeLink(failed, connected), connected);
      expect(mergeLink(connected, connecting), connected);
      expect(mergeLink(connected, connected), connected);
    });

    test('masih ada yang mencoba → menyambung', () {
      expect(mergeLink(connecting, failed), connecting);
      expect(mergeLink(failed, connecting), connecting);
      expect(mergeLink(connecting, connecting), connecting);
    });

    test('gagal hanya bila keduanya gagal', () {
      expect(mergeLink(failed, failed), failed);
    });
  });

  group('mergeHostLink (semua tab satu host)', () {
    test('tanpa tab → menganggur (bukan gagal)', () {
      expect(mergeHostLink(const []), HostLink.idle);
    });

    test('satu tab mengikuti keadaannya', () {
      expect(mergeHostLink([connecting]), HostLink.connecting);
      expect(mergeHostLink([connected]), HostLink.connected);
      expect(mergeHostLink([failed]), HostLink.failed);
    });

    test('banyak tab: tersambung > menyambung > gagal', () {
      expect(mergeHostLink([failed, connecting, connected]), HostLink.connected);
      expect(mergeHostLink([failed, connecting, failed]), HostLink.connecting);
      expect(mergeHostLink([failed, failed, failed]), HostLink.failed);
    });
  });

  group('linkOfProgress (panel server)', () {
    test('baru mulai → menyambung; selesai → tersambung', () {
      final p = ConnectionProgress();
      expect(linkOfProgress(p), connecting);
      final step = p.begin('TCP');
      expect(linkOfProgress(p), connecting);
      p.complete(step);
      expect(linkOfProgress(p), connecting);
      p.finish();
      expect(linkOfProgress(p), connected);
    });

    test('galat → gagal; reset → menyambung lagi', () {
      final p = ConnectionProgress();
      p.fail(p.begin('Autentikasi'), 'ditolak');
      expect(linkOfProgress(p), failed);
      p.reset();
      expect(linkOfProgress(p), connecting);
    });
  });

  group('DerivedLink', () {
    test('menghitung ulang saat sumber berubah, dan memberi tahu pendengar',
        () {
      final on = ValueNotifier(false);
      final error = ValueNotifier<String?>(null);
      final link = DerivedLink(
        () => on.value
            ? connected
            : (error.value != null ? failed : connecting),
        [on, error],
      );
      final seen = <LinkState>[];
      link.addListener(() => seen.add(link.value));

      expect(link.value, connecting);
      error.value = 'x';
      on.value = true;
      on.value = false;
      expect(seen, [failed, connected, failed]);
      link.dispose();
      on.dispose();
      error.dispose();
    });

    test('setelah detach tidak lagi mengikuti sumber', () {
      final on = ValueNotifier(false);
      final link =
          DerivedLink(() => on.value ? connected : connecting, [on]);
      link.detach();
      on.value = true;
      expect(link.value, connecting);
      // detach dua kali & dispose setelah detach aman.
      link.detach();
      link.dispose();
      // Sumber boleh dibuang setelahnya tanpa galat.
      on.dispose();
    });

    test('dispose melepas pendengar dari sumber', () {
      final on = ValueNotifier(false);
      final link =
          DerivedLink(() => on.value ? connected : connecting, [on]);
      link.dispose();
      // Mengubah sumber tidak boleh menyentuh notifier yang sudah dibuang.
      expect(() => on.value = true, returnsNormally);
      on.dispose();
    });
  });

  group('HostStatusBadge', () {
    testWidgets('tiap keadaan punya keterangan sendiri', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: Row(
          children: [
            HostStatusBadge(status: HostLink.idle),
            HostStatusBadge(status: HostLink.connecting),
            HostStatusBadge(status: HostLink.connected),
            HostStatusBadge(status: HostLink.failed),
          ],
        ),
      ));
      expect(find.byTooltip('Tidak ada sesi terbuka'), findsOneWidget);
      expect(find.byTooltip('Sedang menyambung…'), findsOneWidget);
      expect(find.byTooltip('Tersambung'), findsOneWidget);
      expect(find.byTooltip('Gagal tersambung'), findsOneWidget);
    });

    test('menganggur berwarna netral, bukan merah', () {
      expect(hostLinkColor(HostLink.idle),
          isNot(hostLinkColor(HostLink.failed)));
      expect(
        {for (final s in HostLink.values) hostLinkColor(s)},
        hasLength(HostLink.values.length),
        reason: 'tiap keadaan harus bisa dibedakan dari warnanya',
      );
    });
  });
}
