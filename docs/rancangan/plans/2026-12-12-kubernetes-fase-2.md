# Kubernetes Tahap 2 (Log, shell, port-forward, terminal kubectl) — Rencana Implementasi

> Dikerjakan tugas demi tugas; tiap langkah memakai kotak centang (`- [ ]`).

**Goal:** Dari tab cluster, pengguna bisa membaca log banyak pod sekaligus, masuk ke shell container, membuka port-forward, dan membuka terminal kubectl yang sudah menunjuk cluster yang benar, dengan aturan perlindungan yang benar-benar ditegakkan.

**Architecture:** Semua akses interaktif lewat satu gerbang (`KubeAccess`) yang mengeluarkan izin sekali pakai; metode klien untuk exec, port-forward, dan terminal menolak dipanggil tanpa izin itu. Log memakai respons HTTP streaming; exec dan port-forward memakai WebSocket di atas `HttpClient` yang sama (TLS, bastion, proxy, dan kredensial ikut jalur tahap 1). Semuanya tampil di satu dock bawah pada tab cluster dan mati bersama tab itu.

**Tech Stack:** Flutter/Dart, `material_ui`, Riverpod 3, `xterm`, `flutter_pty`, `dartssh2`. Tanpa dependensi baru.

**Spec:** `docs/rancangan/specs/2026-12-12-kubernetes-dashboard-design.md` (§7.1, §7.2, §7.3 Log/Shell/Port-forward, §7.4, §9, §10).

## Fakta yang sudah diuji di lab (12 Des 2026, k3s v1.31.5)

- Exec lewat WebSocket `GET` jalan dengan `v5.channel.k8s.io` dan `v4.channel.k8s.io`. Kanal: 0 stdin, 1 stdout, 2 stderr, 3 status (JSON `Status`), 4 ukuran (`{"Width":w,"Height":h}`). Kode keluar ada di `details.causes[reason=ExitCode].message`. Perintah yang tidak ada: upgrade tetap 101, lalu kanal 3 berisi `InternalError`.
- Port-forward lewat WebSocket jalan dengan `v4.channel.k8s.io` dan `?ports=N`: kanal 0 data, 1 galat; bingkai pertama tiap kanal berisi nomor port (2 byte, little-endian) dan harus dibuang. Satu WebSocket untuk satu koneksi TCP. Port yang tertutup: pesan di kanal 1, lalu ditutup. Protokol ini tidak mengenal setengah-tutup.
- Terminal: `KUBECONFIG=<overlay>:<asli>` berjalan tanpa kredensial di overlay, termasuk cluster lewat terowongan lokal dengan `tls-server-name`.
- **Jebakan:** `~/.zshrc` yang berisi `export KUBECONFIG=…` menimpa nilai dari app, sehingga kubectl diam-diam menunjuk cluster lain.

## Global Constraints

- Semua Global Constraints rencana tahap 1 tetap berlaku, terutama: analyzer nol masalah, `material_ui`, teks Indonesia, tidak pernah menyentuh `~/.kube`, hanya cluster lab, tidak pernah menulis kubeconfig pengguna.
- Tabel "Akses interaktif" spec §7.2 ditegakkan di `KubeAccess`, bukan di tombol. Izin dihitung ulang saat dipakai, bukan saat tombol digambar.
- Isi log, masukan dan keluaran shell, dan lalu lintas port-forward tidak pernah ditulis ke disk, log aplikasi, atau pesan galat.
- Port-forward dan terowongan terminal hanya mendengarkan di `127.0.0.1`.
- Berkas overlay: mode 0600, di direktori sementara milik app, tanpa token, kunci, sertifikat klien, atau `exec`; dihapus saat terminal ditutup dan disapu saat start.
- Tidak ada metode HTTP pengubah baru. Container debug ephemeral **ditunda ke tahap 3** karena mengubah pod dan butuh konfirmasi ketik nama serta catatan aksi yang dibangun di sana.
- Menutup tab cluster menutup semua stream, WebSocket, listener, PTY, dan berkas overlay-nya.
- Terminal SSH dan terminal lokal biasa tidak berubah perilakunya.

## Review Focus

1. **Log deras** (ribuan baris per detik, baris 1 MB): UI tetap responsif, memori terbatas, baris tertua dibuang dengan keterangan. Tes di Tugas 3.
2. **Pod diganti saat log atau forward aktif** (rollout, crash): log menyambung ke pod baru; forward ke Service memilih pod siap lain; tidak ada baris hilang atau ganda saat sambung ulang. Tes di Tugas 3 dan 7.
3. **Perlindungan berubah saat shell masih terbuka** (hanya-baca global dinyalakan): masukan langsung terkunci, tidak menunggu shell ditutup. Tes di Tugas 1, 6, dan 10.
4. **rc shell pengguna menimpa `KUBECONFIG`**: terminal tetap menunjuk cluster di judulnya, atau menolak dibuka. Tidak pernah menunjuk cluster lain diam-diam. Tes di Tugas 9.
5. **Keluaran container tidak dipercaya** (urutan escape di log, UTF-8 terpotong antarbingkai, biner): tampil aman dan utuh. Tes di Tugas 2, 3, dan 5.

---

### Task 1: Gerbang akses

**Files:**
- Create: `lib/src/kube/kube_access.dart`
- Test: `test/kube/kube_access_test.dart`

**Interfaces:**
- Consumes: `decideAccess`, `KubeAction`, `ClusterSettings`, `globalReadOnlyProvider`.
- Produces:
  - `class AccessGrant` — konstruktor privat; `KubeAction action`, `String target`; `void consume(KubeAction expected)` melempar `AccessDenied` bila aksi berbeda, sudah dipakai, berumur > 30 dtk, atau keputusan saat ini sudah `Denied`.
  - `class KubeAccess extends ChangeNotifier { KubeAccess({required ProtectionLevel Function() level, required bool Function() globalReadOnly}); AccessDecision check(KubeAction a, {String? target}); Future<AccessGrant?> request(KubeAction a, {required String target, required Future<bool> Function(AccessDecision) confirm}); bool inputAllowed(KubeAction a); void refresh(); }`
  - `inputAllowed` = keputusan bukan `Denied`; pendengar diberi tahu saat tingkat atau mode global berubah.

- [ ] **Step 1: Tes gagal** — seluruh tabel §7.2 lewat `request`: Hati-hati → izin tanpa dialog; Produksi → `confirm` dipanggil sekali, `false` → `null`; Hanya-baca dan global → `null` tanpa dialog untuk shell/terminal, izin untuk log/port-forward. Izin dipakai dua kali, untuk aksi lain, setelah 31 dtk (jam suntikan), atau setelah mode global menyala → `AccessDenied`. `inputAllowed(shell)` berubah dan memberi tahu saat mode global menyala lalu mati.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi; pasang satu `KubeAccess` per `ClusterTab`, `refresh()` saat pengaturan atau mode global berubah.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Commit.

### Task 2: Klien streaming dan WebSocket

**Files:**
- Create: `lib/src/kube/kube_channel.dart`
- Modify: `lib/src/kube/kube_client.dart` (`openLog`, `openChannel`, `can(..., subresource:)`), `test/support/fake_kube_api.dart` (log, exec, portforward, kontrol bingkai)
- Test: `test/kube/kube_channel_test.dart`, `test/kube/kube_log_test.dart`

**Interfaces:**
- Produces:
  - `class LogQuery { String? container; bool follow; int? tailLines; DateTime? sinceTime; bool previous; }`
  - `Stream<List<int>> KubeClient.openLog(String namespace, String pod, LogQuery q)` — selalu `timestamps=true`; galat sebagai `KubeFailure`.
  - `Future<KubeChannel> KubeClient.openChannel(String path, {required Map<String, List<String>> query, required List<String> protocols, required AccessGrant grant, required KubeAction action})` — memanggil `grant.consume(action)` tepat sebelum mengirim.
  - `class KubeChannel { String protocol; Stream<(int channel, Uint8List data)> frames; void send(int channel, List<int> data); Future<void> close(); }`
  - `class ChannelRejected implements Exception { KubeFailure failure; bool websocketUnsupported; }`
  - `Future<bool> can(String verb, KubeResourceType type, {String? subresource, String? namespace, String? name})`

- [ ] **Step 1: Tes gagal** — header upgrade dan `Sec-WebSocket-Accept` diverifikasi; subprotokol di luar yang diminta ditolak; token hanya di header, tidak di URL atau subprotokol. 401 → login ulang sekali lalu berhasil; 403 → pesan izin `pods/exec`; 400/405/426 atau balasan 200 → `websocketUnsupported`. Batas 30 dtk untuk upgrade, tanpa batas setelahnya. `close()` menutup socket; klien ditutup → kanal berakhir. Tanpa izin atau izin salah → tidak ada permintaan terkirim (hitung di fake). Penerusan TLS + bastion memakai transport yang sama. `openLog`: batal langganan menutup socket; diam 10 menit tidak dianggap putus.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi dengan `openUrl('GET')` + `detachSocket()` + `WebSocket.fromUpgradedSocket`; `pingInterval` 30 dtk.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Commit.

### Task 3: Mesin log

**Files:**
- Create: `lib/src/kube/log_session.dart`, `lib/src/kube/log_buffer.dart`
- Test: `test/kube/log_session_test.dart`, `test/kube/log_buffer_test.dart`

**Interfaces:**
- Consumes: `KubeClient.openLog`, `ResourceStore`, relasi berbasis uid dari `relations.dart`.
- Produces:
  - `class LogLine { DateTime? time; LogSource source; String text; }`, `class LogSource { String namespace; String pod; String container; int colorIndex; LogSourceState state; String? reason; }`
  - `class LogBuffer { LogBuffer({int maxLines = 5000}); int dropped; void addAll(Iterable<LogLine>); List<LogLine> view({String? filter, Set<LogSource>? hidden}); }`
  - `class LogSession extends ChangeNotifier { LogSession(ClusterSession s, {required KubeResourceType type, required Map<String,dynamic> object}); LogOptions options; List<LogSource> sources; LogBuffer buffer; void setOptions(LogOptions o); void dispose(); }`
  - `class LogOptions { Set<String>? containers; bool follow; bool previous; bool timestamps; int tailLines; int maxLines; }`

- [ ] **Step 1: Tes gagal** — satu pod banyak container (init dan ephemeral ikut terdaftar); Deployment, StatefulSet, DaemonSet, ReplicaSet, Job, CronJob → pod miliknya lewat uid. Pod baru bergabung, pod hilang ditandai selesai dengan barisnya tetap ada. Putus → sambung lagi dengan `sinceTime` dan backoff 1–30 dtk tanpa baris ganda atau hilang, termasuk beberapa baris berwaktu sama. Container `ContainerCreating` (400) → menunggu, bukan galat. `previous` tanpa container lama → pesan jelas. Paling banyak 50 sumber, sisanya disebut jumlahnya. Baris dipotong di 16 KB dengan tanda; UTF-8 yang terbelah antarpotongan utuh; karakter kontrol dan escape ANSI dibuang. 200.000 baris: buffer tetap `maxLines`, `dropped` benar, pemberitahuan digabung tiap 50 ms. Kredensial ditolak → berhenti mencoba.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Commit.

### Task 4: Dock bawah dan tampilan log

**Files:**
- Create: `lib/src/features/kube/cluster_dock.dart`, `lib/src/features/kube/log_view.dart`
- Modify: `lib/src/features/kube/cluster_view.dart`, `resource_detail.dart`, `resource_table.dart` (tombol dan pintasan `l`), `lib/src/kube/cluster_settings.dart` (pengaturan log per workload)
- Test: `test/kube/cluster_dock_test.dart`, `test/kube/log_view_test.dart`

**Interfaces:**
- Produces:
  - `abstract class DockItem { String get title; IconData get icon; bool get danger; Listenable get changes; bool get needsCloseConfirm; Widget build(BuildContext c); void dispose(); }`
  - `class DockController extends ChangeNotifier { List<DockItem> items; DockItem? active; bool maximized; void open(DockItem i); void close(DockItem i); void dispose(); }`

- [ ] **Step 1: Tes gagal** — tombol "Log" di detail dan `l` pada baris membuka dock untuk pod dan workload; tipe tanpa pod tidak punya tombol; tanpa izin `get pods/log` tombol nonaktif dengan alasan. Dock bisa diubah tinggi, dimaksimalkan, ditutup, dan muat di 800×520. Ikuti berhenti saat pengguna menggulir ke atas dan ada tombol "Ke terbaru". Saring, sembunyikan sumber, waktu, `previous`, salin baris terpilih dan semua yang tampil. Pengaturan diingat per workload setelah dibuka ulang (tanpa isi log). Warna sumber berbeda dan terbaca di kedua tema, nama pod selalu ikut tampil. Menutup tab → 0 koneksi di fake.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi; daftar virtual; `Esc` di dock tidak menutup panel detail.
- [ ] **Step 4:** Tes → PASS; analyze bersih; render dan lihat kedua tema.
- [ ] **Step 5:** Commit.

### Task 5: Sesi exec

**Files:**
- Create: `lib/src/kube/exec_session.dart`
- Test: `test/kube/exec_session_test.dart`

**Interfaces:**
- Consumes: `KubeChannel`, `KubeAccess`, `TerminalSession`.
- Produces: `class ExecSession implements TerminalSession { ExecSession({required KubeClient client, required KubeAccess access, required AccessGrant grant, required String namespace, required String pod, required String container}); ValueListenable<ExecEnd?> ended; ValueListenable<bool> inputLocked; }`, `class ExecEnd { int? exitCode; String? reason; bool noShell; }`
- Perintah: `/bin/sh -c 'TERM=xterm-256color; export TERM; if command -v bash >/dev/null 2>&1; then exec bash; else exec sh; fi'` dengan `stdin`, `stdout`, `tty`; protokol `v5` lalu `v4`.

- [ ] **Step 1: Tes gagal** — ukuran dikirim sebelum masukan pertama dan setiap berubah; shell baru dibuka setelah ukuran nyata diketahui. UTF-8 terbelah antarbingkai utuh. Kode keluar dibaca dari kanal 3. Tidak ada `sh` → `noShell` dengan penjelasan. Koneksi putus → berakhir dengan alasan, tidak membuka shell baru sendiri. `inputAllowed(shell)` false → `inputLocked`, ketikan, tempel, dan `writeInput` tidak terkirim; terbuka lagi saat diizinkan. Tempelan besar dikirim bertahap. `dispose` menutup socket.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Commit.

### Task 6: Shell di dock

**Files:**
- Create: `lib/src/features/kube/exec_view.dart`, `lib/src/features/kube/access_dialog.dart`, `lib/src/features/kube/container_picker.dart`
- Modify: `resource_detail.dart`, `resource_table.dart` (pintasan `s`), `cluster_view.dart`
- Test: `test/kube/exec_view_test.dart`

**Interfaces:**
- Consumes: `ExecSession`, `DockController`, `KubeAccess`.
- Produces: `Future<bool> confirmAccess(BuildContext c, AccessDecision d, {required String cluster, required String target})`.

- [ ] **Step 1: Tes gagal** — satu container langsung dibuka; lebih dari satu → pemilih (container berjalan saja, bawaan dari anotasi `kubectl.kubernetes.io/default-container`). Produksi → konfirmasi menyebut cluster, namespace, pod, container; batal → 0 permintaan exec; setelah dibuka, bingkai dan judul merah. Hanya-baca → nonaktif dengan alasan. Tanpa izin `pods/exec` → nonaktif dengan alasan; verb yang diperiksa `create` **atau** `get` (server memetakan WebSocket `GET` ke `get` pada versi lama dan `create` pada versi baru). Mode global dinyalakan saat terbuka → pita "Masukan dikunci". Selesai → kode keluar dan "Buka lagi" (meminta izin baru). Menutup shell yang masih hidup minta konfirmasi. `/`, `l`, `s`, `Esc`, dan panah masuk ke shell saat terminal fokus, bukan ke tabel.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi dengan `SessionView` yang ada.
- [ ] **Step 4:** Tes → PASS; analyze bersih; render dan lihat kedua tema.
- [ ] **Step 5:** Commit.

### Task 7: Mesin port-forward

**Files:**
- Create: `lib/src/kube/port_forwarder.dart`
- Test: `test/kube/port_forwarder_test.dart`

**Interfaces:**
- Produces:
  - `class ForwardTarget` — pod + port, atau Service + port yang diselesaikan ke pod siap (termasuk `targetPort` bernama dan Service tanpa selector → ditolak dengan alasan).
  - `class KubeForward { int localPort; ForwardTarget target; int active; int total; String? lastError; ForwardState state; }`
  - `class KubeForwardManager extends ChangeNotifier { Future<KubeForward> open(ForwardTarget t, {int? localPort, required AccessGrant grant}); Future<void> stop(KubeForward f); List<KubeForward> forwards; }`
- Satu izin membuka satu listener; tiap koneksi TCP di listener itu memakai WebSocket sendiri tanpa dialog baru, selama keputusan akses belum `Denied`.

- [ ] **Step 1: Tes gagal** — listener hanya di `127.0.0.1`; port lokal sama dengan port tujuan bila bebas dan ≥ 1024, selain itu acak; port terpakai → pesan jelas. Bingkai nomor port dibuang. Data biner 20 MB dua arah utuh, dengan batas memori saat salah satu sisi lambat. Banyak koneksi serentak, paling banyak 64. Galat kanal 1 → `lastError`, koneksi itu saja yang putus. Klien menutup lebih dulu → WebSocket ditutup setelah balasan habis atau 10 dtk diam. Pod diganti → koneksi berikutnya ke pod siap lain. Sesi cluster tersambung ulang → listener bertahan dan memakai klien baru; konteks berganti server → forward dihentikan. `dispose` → 0 listener dan 0 socket.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Commit.

### Task 8: Tampilan port-forward

**Files:**
- Create: `lib/src/features/kube/forward_view.dart`, `lib/src/features/kube/forward_dialog.dart`
- Modify: `resource_detail.dart`, `resource_table.dart` (pintasan `f`), `cluster_view.dart`
- Test: `test/kube/forward_view_test.dart`

**Interfaces:**
- Consumes: `KubeForwardManager`, `KubeAccess`, `confirmAccess`, `DockController`.

- [ ] **Step 1: Tes gagal** — dialog menawarkan port yang dideklarasikan (nama dan nomor) dan isian manual 1–65535; port lokal opsional. Produksi → konfirmasi satu klik; Hanya-baca → boleh. Tanpa izin `pods/portforward` (`create` atau `get`) → nonaktif dengan alasan. Daftar aktif menampilkan `localhost:PORT → pod:port`, jumlah koneksi, galat terakhir, "Salin", "Buka di browser" (hanya setelah diklik), "Hentikan". Jumlah forward aktif terlihat di bilah tab cluster. Menutup tab cluster dengan forward atau shell aktif minta konfirmasi.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih; render dan lihat kedua tema.
- [ ] **Step 5:** Commit.

### Task 9: Konteks kubectl tanpa kredensial

**Files:**
- Create: `lib/src/kube/kubectl_context.dart`, `lib/src/kube/shell_launch.dart`
- Test: `test/kube/kubectl_context_test.dart`, `test/kube/shell_launch_test.dart`

**Interfaces:**
- Produces:
  - `String buildOverlay(KubeContext ctx, {String? namespace, Uri? tunnel})` — YAML dengan `current-context`, konteks bernama sama, dan (hanya bila lewat bastion) cluster `hegiketok-tunnel` dengan `server`, `tls-server-name`, CA, dan `insecure-skip-tls-verify`.
  - `class KubectlContext { static Future<KubectlContext> create(ClusterSession s, {String? namespace, required AccessGrant grant}); String kubeconfigEnv; Future<void> dispose(); static Future<void> sweep(); }`
  - `class ShellLaunch { String executable; List<String> args; Map<String,String> env; List<String> cleanup; }`, `Future<ShellLaunch> kubectlShell({required String shell, required String kubeconfigEnv, required String home})`

- [ ] **Step 1: Tes gagal** — overlay tidak memuat token, kunci, sertifikat klien, `exec`, atau password dari konteks beruji nilai palsu. Urutan `KUBECONFIG`: overlay, berkas konteks itu sendiri, lalu berkas `KUBECONFIG` lain (pengguna bernama sama → yang dipakai app dan kubectl sama; diuji dengan `kubectl config view` bila terpasang). Bastion: listener `127.0.0.1` yang meneruskan ke API server lewat `SshConnection` sesi, mati saat `dispose`, ikut pindah saat sesi tersambung ulang; `serverViaBastion` dihormati. Nama konteks dan path dengan spasi, titik dua, kutip, dan `$` aman; path yang memuat `:` ditolak dengan pesan. zsh (`ZDOTDIR` pembungkus), bash (`--init-file`), fish (`--init-command`): rc pengguna tetap dibaca, rc yang menyetel `KUBECONFIG` **tidak** menang, `ZDOTDIR` pengguna dipulihkan. Shell lain → ditolak dengan pesan, bukan dibuka tanpa jaminan. Mode berkas 0600; `sweep` hanya menghapus sisa buatan app yang prosesnya sudah mati. Tes memakai HOME sementara dan shell dengan rc palsu.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Commit.

### Task 10: Terminal kubectl di dock

**Files:**
- Create: `lib/src/features/kube/kubectl_terminal.dart`
- Modify: `lib/src/features/terminal/local_terminal_session.dart` (parameter peluncuran opsional), `cluster_view.dart`, `command_palette.dart` (perintah "Terminal kubectl: <cluster>")
- Test: `test/kube/kubectl_terminal_test.dart`

**Interfaces:**
- Consumes: `KubectlContext`, `ShellLaunch`, `KubeAccess`, `DockController`.

- [ ] **Step 1: Tes gagal** — tombol "Terminal" memakai namespace terpilih; Produksi → konfirmasi dan tanda merah; Hanya-baca dan global → nonaktif dengan alasan; mode global menyala saat terbuka → masukan terkunci. kubectl tidak terpasang → terminal tetap terbuka dengan keterangan. Judul menyebut cluster dan namespace. Konteks sesi berganti server → terminal lama ditandai "konfigurasi lama" dan masukannya dikunci. Menutup → PTY mati, overlay terhapus, terowongan tertutup. Terminal lokal biasa tetap sama (tes lama hijau).
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih; render dan lihat kedua tema.
- [ ] **Step 5:** Commit.

### Task 11: Cadangan lewat kubectl untuk server lama

**Files:**
- Create: `lib/src/kube/kubectl_fallback.dart`
- Modify: `exec_session.dart`, `port_forwarder.dart`, tampilan (label "lewat kubectl")
- Test: `test/kube/kubectl_fallback_test.dart`

**Interfaces:**
- Consumes: `ChannelRejected.websocketUnsupported`, `KubectlContext`, `runKilling`.
- Produces: `Future<String?> findKubectl()` (dari environment shell login); exec lewat PTY `kubectl exec -it`, port-forward lewat `kubectl port-forward --address 127.0.0.1`.

- [ ] **Step 1: Tes gagal** — cadangan dipakai hanya saat `websocketUnsupported`, tidak pada 401, 403, 404, atau putus jaringan. Argumen dikirim sebagai daftar, tanpa shell, dengan `--context` dan `--namespace` eksplisit. Izin yang sama berlaku; tidak ada dialog kedua. Tanpa kubectl → pesan yang menyebut sebabnya. Proses dimatikan saat ditutup. Diuji dengan kubectl palsu.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Commit.

### Task 12: Integrasi lab, visual, dokumentasi

**Files:**
- Create: `test/kube/lab_interactive_test.dart`
- Modify: `test/visual/render_screens.dart`, `README.md`, `testlab/README.md`, spec (status tahap 2; keputusan: dock, container debug ke tahap 3, `KUBECONFIG` dikunci setelah rc)

**Interfaces:**
- Consumes: `kubeLabSkipReason`, `expectLabReady`, label pod uji dari tahap 1.

- [ ] **Step 1: Tes integrasi** (hanya pod uji berlabel, selalu dihapus) — log pod yang menulis tiap 100 ms diikuti 5 dtk tanpa celah; log `crasher` dengan `previous`; log gabungan `api` 3 pod; exec: `stty size`, kode keluar, shell diam 90 dtk tetap hidup; image tanpa shell (`pause`) → `noShell`; port-forward Service `web` → halaman nginx; 20 MB lewat forward dengan checksum cocok; terminal: `kubectl config current-context` dan `kubectl get pods` benar, walau rc palsu menyetel `KUBECONFIG` lain. Ketiganya diulang lewat `via-bastion`. Pengguna `limited` → alasan izin untuk exec dan port-forward.
- [ ] **Step 2:** Semua tes lab → PASS; lab mati → dilewati dengan alasan.
- [ ] **Step 3:** Render semua layar baru di kedua tema, lihat, perbaiki.
- [ ] **Step 4:** `flutter analyze` bersih; `flutter test` penuh → PASS.
- [ ] **Step 5:** Dokumentasi; commit; tinjauan akhir seluruh perubahan tahap 2; minta izin pemilik sebelum merge atau push.
