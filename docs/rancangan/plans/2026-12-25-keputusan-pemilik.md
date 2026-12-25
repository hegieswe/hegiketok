# Keputusan pemilik 25 Des 2026: rencana implementasi

> Dikerjakan tugas demi tugas; tiap langkah memakai kotak centang (`- [ ]`).

**Goal:** Terapkan enam keputusan pemilik dari spec §12 "Keputusan pemilik yang ditunggu".

**Spec:** `docs/rancangan/specs/2026-12-12-kubernetes-dashboard-design.md` (§7.2, §11, §12).

## Keputusan pemilik (25 Des 2026)

| Pertanyaan | Keputusan |
| --- | --- |
| Dua tekan untuk aksi pengubah di Hati-hati | Tetap dua tekan. Hanya dokumentasi |
| Scale dan rollback ditolak selama status berubah | Ganti ke prasyarat uid ditambah pemeriksaan nilai yang dilihat: replika untuk scale, revisi untuk rollback |
| Urutan cipher SSH | chacha20 lebih dulu hanya bila server mendukung strict key exchange; selain itu tetap AES-GCM |
| Sertifikat API server di atas 825 hari | Boleh disematkan sidik jarinya, dengan konfirmasi; disimpan per cluster, ditolak lagi bila sertifikatnya berganti |
| Saringan escape xterm | Saringan yang sama dipasang di terminal SSH dan terminal lokal biasa |
| Shell terminal lokal tertinggal setelah tab ditutup | Saat tab ditutup: SIGHUP, lalu SIGKILL bila masih hidup setelah tenggang waktu, seperti Terminal.app |

## Global Constraints

- Semua Global Constraints tahap 1–3 tetap berlaku: analyzer nol masalah, `material_ui` (bukan flutter/material), teks Indonesia, tidak pernah menyentuh `~/.kube` atau cluster nyata, tidak pernah menulis kubeconfig, kubectl hanya dengan kubeconfig lab serta HOME dan KUBECACHEDIR sementara di setiap panggilan.
- Jalur aksi tahap 3 tidak boleh melemah: `KubeClient.mutate` satu-satunya pintu, dry-run identik lebih dulu, izin sekali pakai, tidak ada pengulangan otomatis setelah body mungkin terkirim.
- Tidak ada dependensi baru kecuali benar-benar perlu. Bila `dartssh2` harus diubah, tuliskan alasannya dan pilih cara yang paling kecil.
- Sidik jari sertifikat bukan rahasia dan boleh disimpan di pengaturan cluster app. Sertifikat, kunci, dan token tidak pernah disimpan.
- Beban laptop: satu subagen dalam satu waktu. Selama tugas, jalankan tes berkas saja. Tes penuh `flutter test --concurrency=4 --exclude-tags lab-aksi` hanya di akhir tugas. Tes lab dijalankan satu berkas demi satu. Periksa `uptime` dan `memory_pressure` lebih dulu.
- Tes lama tetap hijau. Perilaku yang tidak disebut di tugas tidak berubah.

## Review Focus

1. Scale ke angka yang sama dengan yang sedang berjalan, atau saat HPA mengubah replika di antaranya: ditolak dengan pesan yang jelas, bukan diterapkan diam-diam.
2. Sertifikat tersemat lalu servernya berganti sertifikat (sertifikat sah baru atau serangan): ditolak, sidik jari lama dan baru ditampilkan, dan tidak pernah disematkan ulang diam-diam.
3. Server SSH lama tanpa strict kex: chacha20 tidak pernah dipakai.
4. Saringan terminal tidak merusak keluaran normal: warna, UTF-8, vim/htop, tempel teks dalam mode bracketed paste.
5. Menutup tab saat shell menjalankan program yang mengabaikan SIGHUP: shell tetap berhenti dalam tenggang waktu, dan app tidak tergantung.

---

### Task 1: Scale dan rollback: prasyarat uid plus nilai yang dilihat

**Files:** `lib/src/kube/workload_actions.dart`, `test/kube/workload_actions_test.dart`, `test/support/fake_kube_api.dart` bila perlu, lab: `test/kube/lab_actions_test.dart`.

- [ ] Scale: prasyarat `metadata.uid` objek, ditambah pemeriksaan bahwa `spec.replicas` di server masih sama dengan yang dilihat pengguna, misalnya dengan operasi `test` JSON patch pada subresource scale, atau cara lain yang dibuktikan di lab. Perubahan status saja tidak lagi menolak scale.
- [ ] Rollback: prasyarat uid, ditambah pemeriksaan bahwa revisi saat ini (anotasi `deployment.kubernetes.io/revision`) dan template masih yang dilihat. Bila tidak sama, ditolak dengan pesan "berubah sejak dilihat".
- [ ] Tolakan tetap dibuktikan dengan GET ulang, bukan dari teks 4xx (aturan tahap 3).
- [ ] Tes: perubahan status saja → aksi berhasil; replika atau revisi berubah → ditolak; uid berganti → ditolak. Tes lab yang membuktikan perilaku server sungguhan, hanya di `hegi-uji-aksi`.
- [ ] Commit.

### Task 2: Menyematkan sidik jari sertifikat di atas 825 hari

**Files:** `lib/src/kube/kube_transport.dart`, `lib/src/kube/cluster_settings.dart`, dialog di `lib/src/features/kube/`, tes.

- [ ] Saat sertifikat ditolak hanya karena masa berlakunya di atas 825 hari (rantai lainnya sah), tampilkan dialog: cluster, server, subjek, masa berlaku, dan sidik jari SHA-256. Pilihannya "Percayai sertifikat ini" atau "Batal".
- [ ] Sidik jari disimpan per cluster (berkas kubeconfig + konteks + server) di pengaturan cluster. Sambungan berikutnya diterima tanpa dialog hanya bila sidik jarinya sama persis.
- [ ] Sidik jari berbeda: ditolak dengan pesan yang menyebut sidik jari lama dan baru. Pengguna harus menghapus sematan secara sadar (tombol di pengaturan cluster) sebelum bisa mempercayai yang baru.
- [ ] Hanya alasan "di atas 825 hari" yang bisa disematkan. Galat sertifikat lain (CA tidak dikenal, nama tidak cocok, kedaluwarsa) tetap ditolak seperti sekarang.
- [ ] Tes unit untuk keputusan terima/tolak dan tes widget untuk dialog. Render dialog di kedua tema dan di 800×520.
- [ ] Commit.

### Task 3: Urutan cipher SSH bergantung pada strict kex

**Files:** konfigurasi algoritma SSH (cari pemanggilan `SSHClient`/`SSHAlgorithm` di `lib/src/ssh/`), tes.

- [ ] Pelajari cara `dartssh2` 4.1.0 bernegosiasi: kapan KEXINIT server diterima dibanding KEXINIT klien dikirim, dan apakah urutan cipher bisa dipilih setelah tahu server mendukung `kex-strict-s-v00@openssh.com`.
- [ ] Terapkan: chacha20-poly1305 lebih dulu hanya bila server mendukung strict kex; selain itu AES-GCM lebih dulu dan chacha20 tidak dipakai sama sekali. Ini berlaku untuk SSH, SFTP, bastion, dan tunnel.
- [ ] Bila `dartssh2` tidak memungkinkan tanpa perubahan paket, laporkan pilihan yang ada beserta untung-ruginya sebelum mengubah paket. Jangan mengubah paket tanpa laporan itu.
- [ ] Tes dengan server uji `nexus-ssh-test` (OpenSSH modern, strict kex): chacha20 terpilih. Tes dengan server palsu tanpa strict kex: AES-GCM terpilih. Container dimatikan sesudahnya.
- [ ] Commit.

### Task 4: Saringan escape untuk terminal SSH dan lokal

**Files:** `lib/src/session/terminal_output_filter.dart`, `lib/src/features/terminal/`, `lib/src/features/ssh/`, tes.

- [ ] Pasang `terminal_output_filter` yang sudah dipakai shell container dan terminal kubectl di jalur keluaran terminal SSH dan terminal lokal biasa.
- [ ] Tes: urutan yang dulu membekukan atau merusak layar kini aman di kedua jenis terminal; keluaran normal (warna, UTF-8 yang terpotong di batas potongan, mode layar alternatif, bracketed paste) tetap utuh.
- [ ] Commit.

### Task 5: Shell terminal lokal berhenti saat tab ditutup

**Files:** `lib/src/features/terminal/local_terminal_session.dart`, tes.

- [ ] `dispose()` di jalur tab biasa sekarang memanggil `_pty?.kill()` (SIGTERM) yang diabaikan shell interaktif. Ganti dengan SIGHUP, lalu SIGKILL bila masih hidup setelah tenggang waktu, memakai `close()` yang sudah ada atau logika yang sama. Tidak boleh menahan UI.
- [ ] Tes dengan shell sungguhan (`/bin/sh -i` atau zsh) dan program yang mengabaikan SIGHUP (`trap '' HUP`): prosesnya hilang setelah tab ditutup.
- [ ] Commit.

### Task 6: Dokumentasi

- [ ] Spec §12: pindahkan keenam pertanyaan ke tabel keputusan (tanggal 25 Des 2026) beserta apa yang dibangun. Spec §11: hapus batas yang sudah tidak berlaku (scale/rollback ditolak saat status berubah, sertifikat 825 hari) dan tambahkan batas baru bila ada. README: perbarui bagian yang terdampak.
- [ ] Commit.
