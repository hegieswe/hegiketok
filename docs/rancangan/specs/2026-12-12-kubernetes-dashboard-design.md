# Dashboard Kubernetes di HegiKetok — Rancangan

Tanggal: 12 Desember 2026 · Status (13 Desember 2026): tahap 1 dan 2 selesai; tahap 3 dan 4 belum dimulai.
Mulai tahap 3 dari §8, §11, dan §12.

## 1. Maksud dan alasan

HegiKetok dipakai untuk pekerjaan DevOps. Saat ini ia kuat untuk server/VM
(terminal SSH, SFTP, Docker, systemd, cron). Tujuan berikutnya: dashboard
Kubernetes yang **lebih baik, aman, dan bertenaga** daripada Headlamp, Lens, dan
Freelens. Rancangan ini mencakup cluster produksi on-prem dan OpenShift.

"Lebih baik" di sini berarti mengambil kekuatan ketiganya dan menutup
kelemahan yang paling sering dikeluhkan penggunanya (riset 11 Desember 2026,
dari dokumentasi resmi dan GitHub issues):

| Diambil dari | Yang diadopsi |
| --- | --- |
| Headlamp | Peta relasi resource; event bisa disaring ke peringatan saja; aksi mengikuti izin RBAC |
| Lens | Editor YAML dengan diff sebelum simpan; metrik dengan deteksi otomatis + alamat manual |
| Freelens | Log gabungan semua pod satu workload, berwarna per pod; container debug; Helm; semuanya gratis tanpa akun |
| k9s | Alur kerja keyboard: perintah cepat, satu tombol untuk log/shell |

| Kelemahan pesaing | Jawaban HegiKetok |
| --- | --- |
| Lens: wajib login, fitur inti berbayar, sumber tertutup | Tanpa akun, gratis, sumber terbuka, offline |
| Freelens: macet di cluster besar (daftar pod ratusan MB sekali ambil) | Daftar diambil bertahap (paginasi) + tabel virtual + watch per tampilan |
| Freelens: proxy perantara merusak akses lewat bastion/SOCKS | Klien native; cluster privat bisa dicapai lewat jump host SSH HegiKetok |
| Headlamp: login cloud/OIDC/proxy kantor sering gagal | Plugin `exec` kubeconfig dijalankan dengan environment shell login pengguna |
| Headlamp & Freelens: tak ada terminal kubectl siap pakai | Terminal lokal per cluster/namespace dengan konteks sudah terpilih |
| Headlamp: tombol tanpa izin disembunyikan (membingungkan) | Tombol dinonaktifkan dengan penjelasan izin yang kurang |
| Headlamp: pengaturan log hilang saat pindah halaman | Pengaturan log diingat |
| Freelens: metrik hanya lewat Prometheus | metrics-server lebih dulu, Prometheus opsional |
| Semua (Electron): berat | Aplikasi native Flutter |

## 2. Tujuan

1. Melihat dan menjelajah cluster dengan cepat, termasuk cluster besar
   (puluhan ribu pod) tanpa membuat aplikasi macet.
2. Pekerjaan harian dalam beberapa ketukan: log, shell ke container,
   port-forward, restart, scale, edit YAML.
3. **Aman untuk produksi**: tidak ada perubahan pada cluster tanpa niat yang
   jelas dan terlihat; cluster produksi tampil berbeda dan dijaga lebih ketat.
4. Bekerja dengan kubeconfig yang sudah dipakai pengguna (termasuk OpenShift
   dan plugin `exec`) tanpa konfigurasi ulang.
5. Mencapai cluster privat lewat bastion SSH yang sudah tersimpan di HegiKetok.

## 3. Bukan tujuan (versi ini)

- Akun, sinkronisasi cloud, telemetri, langganan.
- Asisten AI.
- Menulis manifest dari nol / IDE YAML penuh.
- Mengelola kubeconfig (membuat, mengubah, menghapus konteks).
- Instal/upgrade Helm chart (membaca release dan rollback masuk; instal tidak).
- Banyak jendela, ekstensi/plugin pihak ketiga.
- Dukungan teruji untuk Linux/Windows (macOS dulu, seperti sisa app).

## 4. Anti-tujuan — gagal walau "berfungsi"

- App menghubungi cluster yang **tidak dibuka** pengguna (mis. memindai semua
  konteks saat start). Setiap koneksi dimulai oleh tindakan pengguna.
- Perubahan pada cluster produksi **tanpa konfirmasi yang terlihat**, atau
  satu klik salah yang menghapus/merusak sesuatu.
- **Mengubah berkas kubeconfig pengguna** dengan cara apa pun.
- Isi Secret atau token muncul di log aplikasi, riwayat, atau tersalin tanpa
  disengaja.
- Membekukan antarmuka pada cluster besar atau koneksi lambat.
- Selama pembangunan: **menyentuh cluster nyata pengguna**. Semua pengembangan
  dan pengujian hanya memakai cluster lokal (lihat §10).

## 5. Batasan

- Flutter/Dart, paket `material_ui`; **nol peringatan analyzer**; Riverpod 3.
- Gaya visual mengikuti HegiKetok sekarang (aksen indigo, tema gelap/terang,
  `AppTheme` sebagai facade statis), kerangka workspace bertab yang sudah ada
  (`WorkspaceTab`, `link` → indikator status, palet ⌘K, pintasan ⌘).
- Tanpa kubectl sebagai syarat. (kubectl tetap dipakai *oleh terminal
  pengguna* bila terpasang; app tidak bergantung padanya.)
- Kredensial: app tidak menyalin isi kubeconfig ke penyimpanannya sendiri.
  Token hasil plugin `exec` hanya di memori.
- Antarmuka berbahasa Indonesia seperti bagian lain app.

## 6. Pendekatan yang dipertimbangkan

| | Cara | Untung | Rugi |
| --- | --- | --- | --- |
| **A (dipilih)** | Klien Kubernetes native di Dart: HTTP/WebSocket langsung ke API server | Cepat, hemat memori, paginasi & watch terkendali, bisa lewat terowongan SSH dengan verifikasi TLS yang benar, tanpa kubectl | Kerja awal terbanyak: auth, exec, port-forward dibangun sendiri |
| B | Membungkus `kubectl` (get/watch/exec/port-forward sebagai proses) | Paling cepat jadi; semua auth ikut kubectl | Satu proses per tampilan (berat), kontrol kasar, rumit lewat bastion (sertifikat tak cocok dengan alamat terowongan), tergantung versi kubectl |
| C | Campuran: native untuk data, kubectl untuk exec/port-forward | Versi awal lebih cepat dari A | Dua jalur koneksi berbeda perilaku; shell & port-forward tetap tak bisa lewat bastion |

**Yang dipilih: A** (12 Des 2026). Alasan: tiga keunggulan utama (lancar di cluster
besar, cluster privat lewat bastion, login yang tidak macet) hanya bisa
didapat dengan klien native.

## 7. Rancangan

### 7.1 Lapisan klien (`lib/src/kube/`)

- **Kubeconfig**: baca `~/.kube/config`, semua berkas di `KUBECONFIG`, dan
  berkas tambahan yang dipilih pengguna (mis. `~/.kube/acme-onprem-prod.yaml`).
  Hanya-baca. Konteks dengan nama sama dari berkas berbeda tetap dibedakan
  (berkas + nama). Rujukan cluster/pengguna yang tidak ada di berkas konteks
  itu sendiri dicari di berkas `KUBECONFIG` lain, urut, yang pertama menang;
  entri sendiri yang rusak tidak digantikan, dan pencarian berhenti pada
  berkas yang ada tetapi tak terbaca atau rusak. Berkas tambahan dari pengaturan
  tidak ikut. Path relatif (sertifikat, token, perintah `exec` ber-`/`)
  mengikuti folder berkas yang menuliskannya.
- **Autentikasi** yang didukung: token bearer, sertifikat klien (data atau
  path), CA kustom/`insecure-skip-tls-verify` (ditandai jelas di UI sebagai
  tidak aman), plugin `exec` (`client.authentication.k8s.io/v1` dan
  `v1beta1`). Plugin `exec` dijalankan dengan environment **shell login
  pengguna** (PATH, proxy, AWS_PROFILE, dst. — diambil sekali dari
  `$SHELL -l -c env`), token di-cache sampai `expirationTimestamp`, diminta
  ulang saat 401. Token OpenShift (`oc login`) adalah token bearer biasa.
  `auth-provider` lama (gcp/oidc) tidak didukung → pesan jelas yang menyarankan
  plugin `exec`. Plugin yang gagal tidak dijalankan lagi sampai pengguna
  memintanya; stdin-nya ditutup dan ia dimatikan saat sesinya dibuang.
- **Sambung ulang**:

  | Pemicu | Baca ulang kubeconfig | Plugin `exec` setelah gagal | Sambung ulang |
  |---|---|---|---|
  | Membuka cluster | ya | ya | ya |
  | "Sambungkan ulang", "Coba lagi" di layar gagal | ya | ya | ya, dari awal |
  | "Coba lagi"/"Perbarui" pada daftar | hanya bila kredensial ditolak | ya | hanya bila kredensial ditolak |
  | Terowongan SSH putus (otomatis) | tidak | tidak | ya: 2, 5, 10, 20, 40, 60, 60, 60 dtk |
  | Watch, ringkasan, izin (otomatis) | tidak | tidak | tidak |

  Bila server, TLS, atau proxy di kubeconfig berubah, kredensial baru dikirim
  setelah pengguna menyetujui dialognya. Tipe, namespace, dan saringan
  bertahan selama masih berlaku. Percobaan otomatis berhenti pada kegagalan
  selain jaringan (mis. login bastion ditolak). Tiap percobaan SSH otomatis
  dibatasi 30 dtk untuk semua hop, dan tidak pernah membuka dialog: host key
  baru/berubah ditolak dan percobaan berhenti sampai pengguna menekan
  "Sambungkan ulang" (tombolnya juga ada selama percobaan berjalan). Pada
  koneksi yang dimulai pengguna, tiap tahap jaringan dibatasi 60 dtk; waktu
  menjawab dialog tidak dihitung.
- **Transport**: `HttpClient` dart:io dengan `SecurityContext` per cluster;
  timeout tegas; proxy HTTPS dari kubeconfig `proxy-url` atau environment.
  Lewat **jump host SSH**: koneksi TCP dibuat di atas `forwardLocal` dartssh2
  (`connectionFactory`), dan TLS **tetap diverifikasi terhadap nama host asli
  API server** (bukan 127.0.0.1).
  Keterbatasan macOS: sertifikat server yang berlaku > 825 hari (atau tanpa
  EKU `serverAuth`) ditolak sistem; app mengatakan sebabnya dan tidak
  menyiasatinya.
  *(Keputusan desain)* Tautan cluster→SSH disimpan di pengaturan app per
  konteks (kunci: path berkas + nama konteks), berisi id host tersimpan
  HegiKetok. Rantai jump host milik host itu ikut berlaku (`buildHostCredentials`
  yang sudah ada). Host:port API server dari kubeconfig di-dial **dari sisi
  bastion** apa adanya (DNS internal diselesaikan di bastion), dengan kolom
  "alamat API server lewat bastion" opsional untuk menimpanya.
  *(Keputusan desain)* `proxy-url` `http(s)://` dan `socks5://` didukung di
  tahap 1 (SOCKS lewat `connectionFactory` sendiri).
- **API**: GET/LIST dengan paginasi (`limit` + `continue`), WATCH dengan
  `resourceVersion` + bookmark + mulai ulang otomatis saat `410 Gone`,
  PATCH (strategic/merge/apply), DELETE, server-side **dry-run**, subresource
  `log` (streaming), `exec`/`attach` lewat WebSocket (`v5.channel.k8s.io`,
  jatuh ke `v4`), `portforward` lewat WebSocket, `scale`, `eviction`.
  Discovery (`/api`, `/apis`) untuk mengenali semua tipe termasuk CRD: semua
  versi yang dilayani digabung (versi pilihan dulu), grup basi/gagal
  dilaporkan, jalur lama paling banyak 8 permintaan serentak. Batas waktu LIST
  dihitung sejak data terakhir (paling lama 5 menit per halaman); halaman yang
  macet diperkecil. Tipe tanpa `watch` dimuat ulang tiap menit.
- **Galat** dipetakan ke pesan yang bisa dipahami, seperti `ssh_errors.dart`
  untuk SSH: tak terjangkau, sertifikat ditolak, token kedaluwarsa, izin
  ditolak (sebutkan verb/resource/namespace), versi API tidak didukung.

### 7.2 Keamanan — inti rancangan

1. **Tanpa koneksi diam-diam.** Saat start app hanya membaca kubeconfig untuk
   menampilkan daftar; tidak ada panggilan jaringan sampai pengguna membuka
   sebuah cluster. Watch berhenti saat tab ditutup, dan dijeda saat tab tidak
   tampil lebih dari beberapa menit.
2. **Tingkat perlindungan per cluster** (disimpan di pengaturan app, bukan di
   kubeconfig):
   - **Hanya-baca** — semua aksi pengubah dinonaktifkan.
   - **Hati-hati** (bawaan) — aksi pengubah minta konfirmasi; aksi destruktif
     (hapus, drain, scale ke 0, rollback) minta konfirmasi tegas.
   - **Produksi** — seperti Hati-hati, tetapi aksi pengubah minta **mengetik
     nama resource/namespace**; bingkai dan pita merah di seluruh tab;
     shell ke container dan terminal kubectl ditandai merah.
   - Konteks yang nama/server-nya mengandung `prod`, `prd`, `production`, atau
     `live` otomatis disarankan sebagai Produksi saat pertama dibuka; pengguna
     bisa mengubah.
   - **Akses interaktif** (diputuskan 12 Des 2026):

     | | Log | Port-forward | Shell ke container | Terminal kubectl | Aksi pengubah |
     | --- | --- | --- | --- | --- | --- |
     | Hanya-baca | ✓ | ✓ | ✗ (nonaktif + alasan) | ✗ (nonaktif + alasan) | ✗ |
     | Hati-hati | ✓ | ✓ | ✓ | ✓ | konfirmasi; destruktif: konfirmasi tegas |
     | Produksi | ✓ | ✓ konfirmasi 1 klik | ✓ konfirmasi 1 klik, jendela bertanda merah | ✓ konfirmasi 1 klik, bertanda merah | ketik nama resource/namespace |

     Mengetik nama hanya untuk aksi yang mengubah objek. Mode hanya-baca
     global menerapkan baris Hanya-baca pada semua cluster, tetapi tidak pernah
     melonggarkan tingkat cluster-nya: untuk tiap aksi berlaku yang lebih ketat
     dari keduanya. Port-forward ke cluster Produksi karena itu tetap minta
     konfirmasi selama mode itu menyala. Tabel ini ditegakkan di `KubeAccess`, bukan di tombol: satu
     persetujuan berlaku untuk satu shell, satu terminal, atau satu pendengar
     port-forward, di server dan jalur (bastion) yang sama. Shell dan
     port-forward ke Pod hanya untuk pod ber-uid yang disetujui.
3. **Mode hanya-baca global** — satu sakelar di bilah atas yang menonaktifkan
   semua aksi pengubah, shell, dan terminal kubectl di semua cluster.
4. **Diff dan dry-run sebelum menyimpan.** Setiap edit YAML / perubahan
   menampilkan diff terhadap versi yang sedang dilihat, lalu dikirim sebagai
   dry-run server dulu; galat validasi tampil sebelum ada perubahan nyata.
   Jika objek sudah berubah di server sejak dimuat (`resourceVersion`
   berbeda), simpan ditolak dan diff diperbarui — tidak ada timpa diam-diam.
5. **RBAC dihormati sebelum klik.** Izin dicek dengan
   `SelfSubjectAccessReview`/`SelfSubjectRulesReview`; aksi tanpa izin tampil
   **nonaktif dengan alasan** ("butuh izin delete pods di namespace X").
   Namespace yang boleh dilihat dideteksi otomatis (pengguna yang tidak boleh
   list namespace tidak melihat layar "Access Denied").
6. **Secret** disembunyikan: nilai tidak didekode atau ditampilkan sampai
   pengguna menekan "tampilkan" per kunci; tidak pernah masuk log aplikasi;
   menyalin nilai menampilkan pemberitahuan.
7. **Catatan aksi lokal**: setiap aksi pengubah dicatat (waktu, cluster,
   namespace, verb, resource, hasil) di berkas app, bisa dilihat di
   Pengaturan. Tanpa isi Secret.
8. **Tanpa perubahan kubeconfig** dan tanpa menyalin kredensial; terminal
   kubectl memakai berkas konteks kecil tanpa kredensial (lihat 7.4).

### 7.3 Layar dan alur

- **Beranda**: bagian "Kubernetes" di samping host SSH — daftar konteks dari
  kubeconfig (nama, server, berkas asal, tingkat perlindungan, status
  terakhir). Tidak ada yang tersambung sampai dibuka. Palet ⌘K baru membaca
  kubeconfig sendiri setelah Kubernetes pernah dipakai (beranda dibuka, cluster
  dibuka, atau ada berkas tambahan); sebelumnya hanya ada satu perintah untuk
  menampilkannya.
- **Tab cluster** (satu `WorkspaceTab` per cluster, ikut indikator 4 keadaan):
  - Kiri: navigasi kategori — Ringkasan, Workloads (Pods, Deployments,
    StatefulSets, DaemonSets, ReplicaSets, Jobs, CronJobs), Jaringan
    (Services, Ingresses, NetworkPolicies, Gateway bila ada), Konfigurasi
    (ConfigMaps, Secrets, HPA, PDB), Penyimpanan (PVC, PV, StorageClass),
    Cluster (Nodes, Namespaces, Events), Akses (ServiceAccount, Role,
    Binding), Custom Resources (dari discovery), Helm, Lainnya (tipe bawaan
    tanpa tempat), dan daftar API yang tidak tersedia. "Sambungkan ulang" di
    bawahnya.
  - Atas: pemilih namespace (multi), kotak saring, tombol perintah.
  - Tengah: tabel virtual, kolom per tipe (status berwarna, restart, umur,
    CPU/memori bila metrik ada), urut & saring, pembaruan langsung.
  - Kanan/bawah: panel detail — ringkasan, kondisi, event terkait, label,
    relasi (pemilik → turunan, Service → Pod), YAML hanya-baca dengan tombol
    Edit.
- **Ringkasan cluster**: kesehatan node, pod bermasalah (CrashLoopBackOff,
  Pending, Error, OOMKilled), event peringatan terbaru, pemakaian sumber daya.
- **Log**: dock bawah, banyak sumber sekaligus (satu pod, semua pod sebuah
  workload, satu/semua container), warna per pod, ikuti, cari, filter teks,
  `--previous`, timestamp, batas baris; pengaturan diingat per workload, kecuali
  teks saringan (bisa memuat token), `--previous`, dan "Ikuti".
- **Shell**: membuka exec di terminal HegiKetok yang sudah ada (xterm), pilih
  container, coba `bash` lalu `sh`. Container debug ephemeral bila image tak
  punya shell masuk **tahap 3**: ia mengubah pod, jadi butuh konfirmasi dan
  catatan aksi yang dibangun di sana.
- **Port-forward**: dari Pod, Service, atau workload, port lokal otomatis atau
  dipilih, daftar aktif di tab, berhenti saat tab ditutup.
- **Dock**: log, shell, port-forward, dan terminal kubectl tampil di satu dock
  bawah pada tab cluster dan berakhir bersama tab itu. `⌘J` berpindah antara
  tabel dan dock.
- **Aksi**: restart rollout, scale, hapus, cordon/uncordon, drain (dengan
  penjelasan pod yang akan dievakuasi), suspend/resume CronJob, jalankan Job
  dari CronJob, rollback Deployment/Helm — semua lewat 7.2.
- **Peta relasi**: tampilan grafik sebuah namespace/aplikasi
  (Ingress → Service → Deployment → ReplicaSet → Pod) dengan status berwarna.
- **OpenShift** *(keputusan desain)*: bila API `route.openshift.io` /
  `apps.openshift.io` / `project.openshift.io` ada di discovery, Routes,
  DeploymentConfigs, dan Projects tampil sebagai tipe utama di navigasi, dan
  Projects dipakai untuk mendeteksi namespace yang boleh dilihat.
- **Helm** *(keputusan desain)*: daftar & detail release dibaca native dari
  Secret `helm.sh/release.v1` (butuh izin get secrets; nilai `values` tetap
  disamarkan seperti Secret sampai ditampilkan). Rollback **memakai CLI `helm`**
  bila terpasang, dijalankan dengan berkas konteks app (7.4) dan lewat gerbang
  perlindungan; tanpa `helm` tombolnya nonaktif dengan penjelasan. Logika
  rollback Helm tidak ditulis ulang.
- **Metrik**: metrics-server (`metrics.k8s.io`) bila ada; Prometheus opsional
  (deteksi otomatis lewat service proxy, atau URL manual) untuk grafik
  riwayat. Tanpa keduanya, kolom metrik disembunyikan dengan keterangan.
- **Keyboard** (gaya k9s, lewat palet ⌘K dan pintasan saat tabel fokus):
  `:pods`, `:deploy ns`, `/` saring, `l` log, `s` shell, `f` port-forward,
  `e` edit, `y` YAML, `d` jelaskan, `Ctrl+D` hapus (tetap lewat konfirmasi).
- **Notifikasi** (opsional per tab): pod jatuh ke CrashLoopBackOff, rollout
  selesai/gagal.

### 7.4 Terminal kubectl siap pakai

Tombol "Terminal" di tab cluster membuka shell login pengguna (zsh, bash, atau
fish; shell lain ditolak) di PTY lokal, dengan `KUBECONFIG` berisi, berurutan:

1. berkas konteks app: `current-context`, konteks bernama sama, dan namespace,
   **tanpa kredensial**, satu per terminal, dihapus saat terminal ditutup;
2. berkas penutup app: hanya `current-context` yang tidak ada. Bila berkas 1
   hilang, kubectl gagal dan tidak diam-diam memakai konteks milik pengguna;
3. berkas asal konteksnya, lalu, hanya bila berkas itu sendiri termasuk
   `KUBECONFIG` pengguna, berkas `KUBECONFIG` yang lain.

kubectl, helm, dan oc langsung menunjuk cluster yang benar tanpa rahasia yang
disalin. Bila cluster dicapai lewat bastion, berkas konteks memuat entri cluster
yang menunjuk ke terowongan app di `127.0.0.1` dengan `tls-server-name`, jadi
TLS tetap diverifikasi terhadap nama server aslinya.

**`KUBECONFIG` dikunci setelah rc shell dibaca**, karena `export KUBECONFIG=…`
di `.zshrc` akan memindahkan kubectl ke cluster lain. rc tetap dijalankan. Yang
diubah oleh rc atau hook dikembalikan; yang diubah pengguna dengan sengaja
dihormati dan diberitahukan.

Jaminannya berlaku per prompt. Hanya `dijamin` yang boleh tampil sebagai
"kubectl mengarah ke …":

| Keadaan (`ShellState`) | Arti |
| --- | --- |
| belum dipastikan (`starting`) | rc masih berjalan, atau shell-nya diganti |
| dijamin (`guaranteed`) | Shell baru memeriksa prompt ini: kubectl dan helm yang diketik langsung memakai cluster dan namespace tab. App membandingkan berkas kubeconfig segera sesudahnya |
| berjalan (`running`) | Sebuah perintah berjalan, bisa juga shell lain |
| berubah (`changed`) | Kubeconfig, konteks, atau perintah kubectl berubah. Final; buka terminal baru |

Yang tidak dicakup jaminan ini ada di §11.

### 7.5 Performa

- LIST bertahap (mis. 500 per halaman) ditampilkan begitu halaman pertama
  datang; watch hanya untuk tipe & namespace yang sedang tampil. LIST awal
  paling banyak 6 serentak; pemilih memperingatkan di atas 20 namespace.
- Penyimpanan objek per tipe dengan pembaruan inkremental; tabel virtual.
- Parsing JSON besar di isolate terpisah agar UI tidak tersendat.
- Target: daftar 20.000 pod tampil < 3 dtk di lab, UI tetap responsif selama
  pemuatan; memori app tidak naik tanpa batas saat watch berjalan lama.

## 8. Tahapan

Setiap tahap bisa dipakai sendiri dan lolos uji sebelum tahap berikut.

1. **[Selesai, 13 Des 2026] Fondasi & jelajah (hanya-baca)** — kubeconfig,
   auth (token, sertifikat,
   exec), transport + jump host SSH, discovery, daftar & detail semua tipe
   (termasuk CRD), watch, ringkasan, event, tingkat perlindungan + mode
   hanya-baca (sudah ada sejak awal walau belum ada aksi), lab Kubernetes.
2. **[Selesai, 13 Des 2026] Log, shell, terminal, port-forward** — termasuk
   lewat bastion, dan cadangan lewat kubectl untuk server yang menolak
   WebSocket.
3. **[Belum dimulai] Aksi dengan pengaman** — konfirmasi bertingkat, diff,
   dry-run, RBAC, catatan aksi, edit YAML,
   restart/scale/hapus/cordon/drain/CronJob, rollback Deployment, container
   debug ephemeral.
4. **[Belum dimulai] Metrik, peta relasi, Helm (baca + rollback), notifikasi,
   perintah
   keyboard lengkap.**

### Keputusan selama tahap 2

| Keputusan | Alasan |
| --- | --- |
| Container debug ephemeral pindah ke tahap 3 | Mengubah pod; konfirmasi ketik nama dan catatan aksi baru ada di sana |
| `KUBECONFIG` dikunci setelah rc; jaminan per prompt, bukan sekali di awal | rc bisa memindahkan cluster, dan shell bersarang tidak bisa dijamin |
| Shell yang tidak bisa dijamin tidak pernah tampil seolah dijamin | Salah cluster adalah akibat terburuk fitur ini |
| Izin berlaku untuk server **dan** jalurnya | Alamat privat yang sama lewat bastion lain bisa berarti cluster lain |
| Persetujuan port-forward ke Service atau workload mencakup pod siap mana pun di belakangnya; ke Pod hanya pod ber-uid itu | Sesuai yang dilihat pengguna saat menyetujui |
| Menutup shell tidak mengirim Ctrl+D; dialognya menyarankan `exit` | Ctrl+D bisa menjalankan ketikan yang setengah jadi |
| Setelah tempelan terpotong, Enter ditahan sampai Ctrl+C atau "Izinkan Enter" | Separuh perintah bisa lebih merusak daripada perintah utuhnya |
| Saringan log memakai mesin ekspresi sendiri (`log_filter.dart`) | `RegExp` Dart tidak bisa dihentikan di tengah jalan dan bisa membekukan app |
| Menutup tab cluster atau item dock yang masih dipakai minta konfirmasi; keluar dari app tidak | Sama dengan terminal SSH yang sudah ada |
| Cadangan lewat kubectl hanya bila server menolak WebSocket, tidak untuk 401, 403, 404, atau jaringan putus | Galat lain tidak sembuh dengan kubectl |

## 9. Diserahkan ke builder

*(Keputusan desain)* Rencana kerja dibuat per tahap: tahap 1 rinci, tahap
2–4 garis besar, masing-masing dirinci menjelang dikerjakan.


- Struktur kelas & paket di `lib/src/kube/`; pemilihan paket pihak ketiga
  (yaml parser, diff) — utamakan sedikit dependensi, tanpa yang tak terawat.
- Detail protokol exec/port-forward WebSocket per versi API server.
  *(Keputusan desain — versi server yang harus didukung belum diketahui)* Bila API server
  menolak WebSocket untuk exec atau port-forward (cluster lama), app jatuh
  otomatis ke `kubectl exec` / `kubectl port-forward` lokal bila kubectl
  terpasang, memakai berkas konteks app (7.4), tetap lewat gerbang
  perlindungan, dengan label kecil "lewat kubectl". Tanpa kubectl: pesan yang
  menyebut **sebab dan jalan keluarnya** (server atau proxy menolak WebSocket;
  pasang kubectl). Versi minimum server tidak disebut karena tidak diketahui.
  SPDY tidak ditulis ulang.
- Cara terminal kubectl bekerja untuk cluster lewat bastion: terowongan lokal +
  `tls-server-name` (§7.4).
- Tata letak rinci layar, mengikuti gaya & pola komponen HegiKetok yang ada.

## 10. Pengujian dan keselamatan selama pembangunan

- **Lab Kubernetes lokal** di `testlab/`: cluster `k3d` (Docker) dengan
  kubeconfig terpisah `testlab/kube/config` (diabaikan git). Isi contoh:
  beberapa namespace, deployment sehat, pod CrashLoopBackOff/Pending/OOM, Job &
  CronJob, Service/Ingress, ConfigMap & Secret, PVC, HPA, CRD + objeknya, Helm
  release, metrics-server; plus namespace "besar" (ribuan pod ringan) untuk uji
  performa; user ServiceAccount dengan izin terbatas untuk uji RBAC; satu
  cluster lab di balik container bastion untuk uji jalur SSH.
- **Pengaman uji**: tes integrasi menolak berjalan bila server kubeconfig-nya
  bukan `127.0.0.1`/`localhost`/alamat lab. Tidak ada kode uji yang membaca
  `~/.kube/config`. Pengembang hanya menjalankan perintah dengan
  `KUBECONFIG=testlab/kube/config`.
- Uji unit untuk parser kubeconfig, auth exec, pemetaan galat, paginasi/watch
  (server tiruan), aturan perlindungan; uji widget untuk konfirmasi bertingkat
  dan tombol nonaktif-dengan-alasan; uji integrasi ke lab; tinjauan visual
  lewat harness render (`test/visual/`).

## 11. Batas yang diketahui

Berlaku per 13 Desember 2026 dan diterima untuk tahap 1 dan 2. Yang masih ingin
diperbaiki ada di §12.

### Koneksi dan jelajah

- macOS menolak sertifikat server yang berlaku lebih dari 825 hari. Cluster
  seperti itu belum bisa dibuka; app hanya menjelaskan sebabnya.
- Tiap namespace yang dipilih memakai satu koneksi watch. Pilihan yang sangat
  banyak bisa mencapai batas berkas terbuka; pemilih hanya memperingatkan.
  Koneksi HTTPS langsung memakai tiga berkas, bukan satu, supaya soketnya selalu
  bisa dilepas. Di macOS app menaikkan batas lunaknya dari 256 ke 4.096 (atau ke
  batas kerasnya) saat mulai, jadi ada tempat untuk lebih dari seribu koneksi.
  Shell dan program yang dibuka app mewarisi batas itu. Bila tidak bisa
  dinaikkan, koneksi HTTPS sekitar ke-80 gagal, dan sesi SSH baru ikut gagal.
- Konteks yang login-nya hanya nama dan sandi (basic auth), atau yang memakai
  impersonation (`as`, `as-uid`, `as-groups`, `as-user-extra`), ditolak sebelum
  permintaan pertama, dengan alasannya. Kubernetes sudah membuang basic auth
  sejak 1.19.
- Jendela yang disembunyikan dengan tab cluster terpilih tetap memegang watch
  tabelnya. Yang dijeda hanya tab yang tidak tampil.
- Ringkasan memeriksa paling banyak 5.000 pod, 2.000 event, dan 2.000 node, dan
  mengatakannya bila terpotong. Selama terbuka, ia membaca ulang tiap menit.
- Kolom khusus CRD tidak ditampilkan: tabelnya hanya Nama, Namespace, dan Umur.
- Menyambung ulang menutup panel detail yang terbuka.
- Berkas token atau sertifikat yang isinya berubah di path yang sama tidak
  dianggap sebagai perubahan konteks.
- Potongan teks galat plugin `exec` ditampilkan apa adanya. Plugin yang mencetak
  rahasia ke stderr akan terlihat di sana.

### Izin dan perlindungan

- Tingkat perlindungan membatasi yang dibuka lewat app, bukan perintah yang
  diketik di shell atau terminal kubectl.
- Izin RBAC yang sudah diberikan diingat sampai tersambung ulang. Bila dicabut di
  tengah jalan, yang tampil adalah galat server. Penolakan log, shell, dan
  port-forward bisa ditanyakan lagi dengan menekan tombolnya.
- Masukan yang sudah diserahkan ke jaringan atau ke kubectl tidak bisa ditarik
  saat izin dicabut: paling banyak satu potongan (32 KB lewat WebSocket, 512 byte
  lewat kubectl) ditambah yang masih di jalan.
- Login lewat browser bisa memakan waktu lebih dari 30 detik umur izin. Umurnya
  dihitung saat mulai membuka; aturan dan jalurnya diperiksa lagi sebelum
  permintaan dikirim.

### Log

- Paling banyak 50 container sekaligus, 5.000 baris atau 32 MB; yang tertua
  dibuang dan jumlahnya disebut. Baris di atas 16 KB dipotong.
- Saringan tidak mengenal lookaround dan backreference. Ekspresi yang sangat
  berat pada log deras bisa tertinggal; app tetap responsif dan mengatakan bahwa
  ia masih mencari.
- Pod yang dihapus selagi log-nya terputus kehilangan baris terakhirnya, dan
  satu baris penanda menyebutkannya. Baris yang dilewati kubelet sendiri selagi
  mengikuti tidak bisa diketahui.
- Jam node yang mundur selagi terputus bisa menyembunyikan beberapa baris.
- Koneksi mati yang tidak bersuara baru ketahuan setelah sekitar 90 detik. Di
  belakang proxy, hanya bagian sampai proxy itu yang diperiksa.
- Di jendela terkecil hanya beberapa baris yang tampak; maksimalkan dock-nya.

### Shell ke container

- Menutup tanpa `exit` bisa meninggalkan shell dan programnya di container, sama
  dengan `kubectl exec`.
- Bila pod diganti tepat saat dibuka, shell sempat dimulai di pod pengganti
  sebelum uid-nya diperiksa. Ia tidak menerima masukan apa pun dan koneksinya
  ditutup, tetapi proses diamnya bisa tertinggal.
- Butuh izin `get pods`, untuk memeriksa uid dan container. Akun yang hanya
  punya `pods/exec` ditolak dengan alasan.
- Shell yang sudah terbuka tetap terbuka bila tingkatnya naik ke Produksi; ia
  hanya menjadi merah.
- Ketikan selama menyambung dibuang, supaya tidak masuk ke tempat yang salah.
- Shell atau log yang baru jadi setelah fokus atau isi dock berganti hanya
  ditambahkan ke dock, dengan pemberitahuan. Ia tidak ditampilkan sendiri.
- Program yang tidak membaca masukannya tidak bisa dihentikan dengan Ctrl+C bila
  sudah banyak masukan yang menunggu. Menutup shell selalu bisa.
- Setelah Ctrl+C pada keluaran yang deras, sisa yang sudah di jalan tetap tampil
  (sampai sekitar 10 detik di lab).
- Tempelan besar ke program yang tidak menggemakan masukannya dilambatkan.
- Setelah tempelan terpotong, Enter, Ctrl+J/M/O/D/X, dan tempelan berisi baris
  baru ditahan. Tombol lain tidak, jadi pelengkapan (Tab di zsh, Esc Ctrl+E di
  bash) masih bisa menjalankan `$(…)` di baris sisa itu, dan `v` di mode vi masih
  membuka editor.

### Port-forward

- Pendengarnya hanya di `127.0.0.1`, tetapi semua program dan pengguna di
  komputer ini bisa memakainya.
- Paling banyak 64 koneksi per forward, dan hanya TCP. Saat penuh, koneksi yang
  kliennya sudah selesai mengirim dan paling lama diam (2 detik atau lebih)
  ditutup lebih awal.
- Koneksi yang putus di tengah jalan tampak seperti akhir biasa bagi program
  lokal; sebabnya hanya tampil di dock.
- Protokolnya tidak mengenal setengah-tutup. Bila sisi pod berhenti mengirim,
  seluruh koneksi berakhir sekitar satu detik kemudian. Bila klien sudah selesai
  mengirim dan masih menunggu balasan, koneksinya ditutup setelah pod diam 10
  detik, jadi balasan yang lambat bisa terpotong. Dock mencatatnya sebagai
  keterangan, bukan galat.
- Bila klien sudah selesai mengirim dan pod tidak membaca sisanya selama 60
  detik, koneksinya ditutup; dock menampilkannya sebagai galat.
- Bila lebih dari 64 KB masih menunggu dibaca pod, klien yang sudah pergi baru
  ketahuan setelah pod membaca lagi.
- Forward ke Service atau workload memegang dua sampai tiga watch, juga saat
  diam. Pod yang baru keluar dari Service masih bisa mendapat satu koneksi.
- Forward ke Pod menambah satu permintaan per koneksi untuk memeriksa uid.
- Lewat bastion sekitar 1,6 MB/dtk (§12).

### Cadangan lewat kubectl

- Port acak milik kubectl di `127.0.0.1` terbuka untuk program lain di komputer
  ini, juga sebelum uid pod-nya diperiksa. Hanya koneksi dari app yang menunggu.
- kubectl berhenti setelah satu koneksi gagal, sehingga koneksi lain di proses
  itu ikut putus. Koneksi berikutnya memulai kubectl baru.
- Kubeconfig yang diubah lalu dikembalikan selagi kubectl mulai tidak ketahuan.
- Setelah shell terbuka, pesan galat kubectl muncul di dalam terminalnya.
- Keluaran terakhir saat berakhir bisa hilang. Bila kubectl tidak menjelaskan
  kode keluarnya, app menyebut dua kemungkinan: sambungan putus, atau kode dari
  shell-nya sendiri.
- Tempelan dikirim per 512 byte. Baris yang lebih panjang bisa terpotong di
  tengah bila izinnya dicabut.
- 4 MB masukan tanpa keluaran apa pun menutup shell dengan alasan.
- kubectl menulis cache biasanya di folder home pengguna.
- App yang dimatikan paksa bisa meninggalkan kubectl port-forward sampai ia
  menulis lagi. Bila `ps` gagal, anak proses kubectl bisa tertinggal.
- Folder PATH yang relatif atau memuat `=` tidak dicari.

### Terminal kubectl

Jaminannya hanya untuk `kubectl` dan `helm` yang diketik langsung di prompt.

- **Semua shell.** Tidak dicakup: `--context`, `--kubeconfig`, skrip yang
  menyetel `KUBECONFIG`, alias lain seperti `kprod`, dan `kubectl` di PATH yang
  berupa skrip. Dua yang terakhir hanya diberitahukan saat terminal dibuka.
  Program kubectl yang berbeda tidak dikenali. Shell bersarang, `exec zsh`, tmux,
  dan ssh tidak pernah dijamin.
- Saat perintah dimulai, shell hanya memeriksa variabelnya dan berkas konteks
  app. Kubeconfig pengguna di disk baru dibandingkan app di prompt. Bila server
  atau login di sana berubah selagi prompt terbuka, perintah berikutnya sudah
  bisa memakai tujuan yang baru, dan pemberitahuannya datang di prompt
  sesudahnya. Proses latar yang mengubah sesuatu di antara pemeriksaan dan perintah tidak bisa
  dicegah.
- rc yang mengunci `KUBECONFIG` (readonly) membuat terminal ditutup dengan
  alasannya.
- `oc login` di terminal mengakhiri jaminannya bila konteks atau login konteks
  ini berubah. Bila hanya loginnya yang berubah, terminalnya terkunci di prompt
  berikutnya. Bila konteksnya ikut berganti, terminalnya tidak terkunci dan hanya
  tampil "Tidak dijamin lagi". Tekan "Sambungkan ulang", lalu buka terminal baru.
- Perintah `kubectl config` yang mengubah entri milik pengguna menulis ke
  kubeconfig pengguna, seperti kubectl biasa. App sendiri tidak pernah
  menulisnya.
- Lewat bastion, terowongan app mendengarkan di port acak `127.0.0.1` selama
  terminal (atau kubectl cadangan) terbuka. Program dan pengguna lain di komputer
  ini bisa menyambung ke API server lewat sana, tetapi tidak mendapat kredensial.
  kubectl lewat jalur ini mengirim `Host: 127.0.0.1:<port>`, yang bisa ditolak
  proxy di depan API server.
- macOS bisa membersihkan folder sementara, termasuk berkas konteks terminal yang
  dibiarkan berhari-hari. kubectl di sana lalu gagal, tidak pindah cluster.
- Konteks ditolak bila penggunanya memakai impersonation atau lebih dari satu
  cara login, atau bila path kubeconfig memuat titik dua.
- **bash di bawah 4.4, termasuk 3.2 bawaan macOS.** Bash ini tidak melaporkan
  `( … )`, jadi `(zsh)` yang diketik sebelum prompt muncul membuka shell
  bersarang tanpa diketahui. Karena itu Enter yang dikirim sebelum prompt, atau
  beberapa sekaligus (tempelan beberapa baris, atau jawaban di pager), menahan
  jaminannya: tampil "Tujuan belum dipastikan, tekan Enter di prompt kosong".
  Hanya Enter di baris kosong yang memulihkannya; sesudah perintah lain jaminannya
  tetap ditahan. Bila ada yang diketik tanpa Enter sebelumnya (mis. `q` di pager),
  Enter kedua diperlukan. Sisa celahnya: beberapa baris `( … )` yang diketik
  lebih dulu, lalu Enter di baris kosong selagi yang pertama berjalan, masih bisa
  tampil "dijamin" di shell bersarang yang terakhir.
- **Tempelan ke program yang tidak membaca masukan**, seperti `kubectl logs -f`
  atau `sleep`. Antrean terminal macOS menampung 1.022 byte; lebih dari itu
  seluruh app macet sampai programnya membaca atau berhenti. Di terminal kubectl,
  app bertanya dulu bila tempelan sejak prompt terakhir melebihi 900 byte.
  Program yang meminta bracketed paste (prompt zsh, fish, dan bash 5.1, atau vim)
  tidak ditanya. Yang tidak tertangani: tombol yang ditahan lama, dan di bash
  lama, tempelan beberapa baris di prompt yang salah satu perintahnya lama.
  Setelah "Tidak dijamin lagi", app tidak bisa melihat bahwa programnya selesai,
  jadi pertanyaannya juga muncul di prompt bash lama, dan "Jangan tanya lagi"
  berlaku sampai terminalnya ditutup (di shell dengan bracketed paste: sampai
  prompt berikutnya).
  **Terminal lokal biasa punya batas yang sama, tanpa pertanyaan.**
- **bash.** Trap DEBUG pengguna bersama fungsi bernama kubectl, k, oc, atau helm:
  tanpa jaminan. Baris `( … )` baru diperiksa di prompt berikutnya. Pada
  `trap '…' DEBUG; kubectl …` di satu baris, kubectl berjalan sebelum trap itu
  diketahui. Fungsi untuk nama-nama itu yang ditulis sebaris dengan perintah lain
  mengakhiri jaminan walau aman. Hook yang dipasang di belakang milik app tidak
  dikembalikan: perintah berikutnya memakai nilainya, lalu jaminan berakhir.
- bash, yang terlihat pengguna: `trap -p DEBUG` menampilkan trap app;
  `kill %1; wait %1` dengan trap DEBUG bisa memberi 127; `builtin trap` di
  `PROMPT_COMMAND` bisa menghilangkan satu panggilan preexec; hook teks di
  `PROMPT_COMMAND` hanya melihat `PIPESTATUS` terakhir; dengan `set -e`, hook
  melihat `$?` bernilai 0 setelah `! true`.
- **zsh.** Trap DEBUG atau `TRAPDEBUG` apa pun, atau hook preexec yang berada di
  belakang milik app: tanpa jaminan. Fungsi `precmd` biasa milik pengguna
  diganti namanya, jadi memanggilnya sendiri gagal.
- **fish.** Abbreviation tidak diperiksa. Pemberitahuan alias hanya untuk yang
  dibuat dengan `alias`. Hook `cd` yang mengubah `KUBECONFIG` dianggap perubahan
  pengguna. `set -Ux HELM_…` tidak berpengaruh di terminal ini, tanpa
  pemberitahuan. Memindahkan `KUBECONFIG` ke variabel universal atau lokal
  mengakhiri jaminan.
- Nama yang diawali `_hegiketok_` milik app. rc yang sengaja mengubahnya bisa
  membatalkan pemeriksaan tanpa ketahuan.
- Satu berkas kecil hanya-baca tanpa kredensial (berkas penutup, §7.4) tetap ada
  di folder data app.

### Menutup app

- Keluar dari app tidak minta konfirmasi. Port-forward, terminal kubectl, dan
  kubectl cadangan dihentikan dulu, paling lama 4 detik.

## 12. Titipan untuk tahap 3 dan 4

Semua masih terbuka per 13 Desember 2026. Path tanpa awalan ada di `lib/src/`.

### Yang harus dibangun lebih dulu di tahap 3

| Titipan | Berkas |
| --- | --- |
| Konfirmasi ketik nama belum ada: `request` selalu mengembalikan null dan dialognya selalu menolak untuk `NeedsTypedName` | `kube/kube_access.dart`, `features/kube/access_dialog.dart` |
| Mengubah `request` dan dialognya saja tidak cukup: `consume`, `recheck`, dan `issue` lewat `_ensure`, yang selalu menolak `NeedsTypedName`. Jangan melonggarkan `_ensure` begitu saja. Izin harus mencatat bahwa nama sudah diketik untuk target itu, dan hanya izin dengan catatan itu yang boleh lolos | `kube/kube_access.dart` |
| Yang harus diketik kini sama dengan seluruh target izin. Putuskan apakah cukup nama objeknya | `kube/kube_access.dart`, `kube/protection.dart` |
| Aksi pengubah dan destruktif di Hati-hati sama-sama satu klik; "konfirmasi tegas" (§7.2) belum dibedakan | `kube/protection.dart` |
| Klien belum punya PATCH, PUT, DELETE, dan dry-run. Setiap metode baru harus meminta `AccessGrant` dan mencocokkan targetnya, seperti `openExec` | `kube/kube_client.dart` |
| Izin yang diambil di Hati-hati, tanpa catatan nama yang diketik, harus tetap ditolak setelah tingkatnya naik ke Produksi, seperti sekarang | `kube/kube_access.dart` |
| Konteks yang berganti server hanya diketahui bila pengaturannya pernah disimpan; selain itu tingkat bawaan atau saran dipakai tanpa pemberitahuan. Catat server saat cluster pertama dibuka, sebelum ada aksi pengubah | `kube/cluster_settings.dart` |
| Catatan aksi lokal (§7.2 butir 7) belum ada | baru |
| Editor YAML harus mulai dari objek mentah. Tampilan YAML berasal dari `displayObject`, yang menyamarkan Secret dan membuang `managedFields` serta anotasi last-applied; menyimpannya kembali bisa menimpa nilai Secret dengan `••••••` | `kube/kube_yaml.dart`, `features/kube/resource_detail.dart` |
| Yang bisa dipakai lagi: `KubeClient.can` untuk izin RBAC, `confirmAccess` untuk dialog, `KubeActionButton` untuk tombol nonaktif dengan alasan. `PodPermission` hanya untuk subresource pod | `kube/kube_client.dart`, `features/kube/access_dialog.dart`, `features/kube/kube_action_button.dart`, `features/kube/pod_permission.dart` |
| Container debug ephemeral, termasuk tawaran saat image tidak punya shell | `features/kube/exec_launcher.dart`, `kube/exec_session.dart` |

### Keputusan pemilik yang ditunggu

| Pertanyaan | Berkas |
| --- | --- |
| Paket `xterm` 4.0.0 bisa membeku atau merusak layarnya sendiri karena urutan escape tertentu. Shell ke container dan terminal kubectl disaring, tetapi terminal SSH dan terminal lokal biasa tidak. Pasang saringan yang sama, atau perbaiki paketnya? | `session/terminal_output_filter.dart`, `features/terminal/`, `features/ssh/` |
| Urutan cipher SSH: AES-GCM di `dartssh2` sekitar 1,6 MB/dtk, juga untuk SSH dan SFTP biasa; chacha20 sekitar sepuluh kali lebih cepat. Dengan bastion tanpa strict key exchange, chacha20 rentan terhadap Terrapin | `ssh/ssh_connector.dart` |
| Menutup tab terminal lokal biasa kemungkinan besar meninggalkan shell-nya sampai app ditutup, karena shell interaktif mengabaikan SIGTERM | `features/terminal/local_terminal_session.dart` |
| Sertifikat di atas 825 hari: izinkan pengguna menyematkan sidik jari sertifikat? | `kube/kube_transport.dart` |

### Izin, sesi, dan klien

| Titipan | Berkas |
| --- | --- |
| Mengubah alamat atau jump host milik bastion tersimpan tidak dianggap sebagai jalur baru; yang dibandingkan hanya id host-nya | `kube/cluster_session.dart` |
| Umur izin memakai `Stopwatch`, yang mungkin berhenti selama Mac tidur | `kube/kube_access.dart` |
| `KubeAccess` yang dipakai tanpa pendengar dari tab bisa melewatkan perpindahan server A→B→A | `kube/kube_access.dart` |
| Pengulangan setelah 401 yang gagal menyambung tidak dilaporkan sebagai gangguan koneksi; penanda terkirim tidak disetel ulang per percobaan | `kube/kube_client.dart` |
| Perintah exec disembunyikan dari pesan server dengan tebakan; server yang menggemakannya dalam bentuk lain tidak tertangani | `kube/kube_client.dart` |
| API server yang diam setelah permintaan terkirim dilaporkan sebagai masalah node | `kube/kube_client.dart` |
| Satu pemeriksaan izin per tipe per namespace. `SelfSubjectRulesReview` lebih ringan untuk banyak namespace | `kube/list_permissions.dart` |
| Pemeriksaan izin yang gagal diingat sebagai "boleh" sampai tersambung ulang | `kube/list_permissions.dart` |
| Transport lama ditutup paksa setelah empat kali pergantian sertifikat, walau masih ada stream di atasnya | `kube/kube_transport.dart` |
| Membatalkan jabat tangan TLS yang diam memakai jembatan loopback, jadi tiap koneksi memegang 3 descriptor. Lebih murah: adapter `RawSocket` + `RawSecureSocket`, 1 descriptor | `kube/socket_bridge.dart`, `kube/kube_transport.dart` |
| Kode batas berkas terbuka di macOS (§11) belum pernah dikompilasi ke dalam app; baru diperiksa tipenya dan dicoba sebagai program terpisah. Periksa di build berikutnya | `macos/Runner/AppDelegate.swift` (dari akar repo) |
| `SshConnection.close()` tidak memutus soket yang sudah login tetapi diam | `ssh/ssh_connector.dart` |

### Kubeconfig dan plugin login

| Titipan | Berkas |
| --- | --- |
| Nama ganda dalam satu berkas: app memakai yang terakhir, kubectl yang pertama | `kube/kubeconfig.dart` |
| Bagian `users` atau `clusters` yang YAML-nya sah tetapi bentuknya salah dianggap kosong, jadi berkas berikutnya dipakai | `kube/kubeconfig.dart` |
| Satu endpoint yang selalu menjawab 401 bisa menghentikan semua permintaan pengguna plugin `exec` sampai "Coba lagi" | `kube/kube_credentials.dart` |
| `~` menjadi `/` bila HOME tidak ada | `kube/kubeconfig.dart` |
| Impersonation belum didukung: header `Impersonate-User`, `-Uid`, `-Group`, dan `-Extra-*` di setiap permintaan, termasuk WebSocket; terminal kubectl harus memakai identitas yang sama | `kube/kube_credentials.dart`, `kube/kube_client.dart` |
| `KUBERNETES_EXEC_INFO` tidak memuat `spec.cluster` (`provideClusterInfo`) | `kube/kube_credentials.dart` |

### Tabel, detail, dan ringkasan

| Titipan | Berkas |
| --- | --- |
| Kolom `additionalPrinterColumns` untuk CRD (tahap 4) | `kube/resource_columns.dart` |
| metrics-server yang dipasang belakangan baru dikenali setelah tersambung ulang (tahap 4) | `kube/overview.dart` |
| Taint node tidak ditampilkan; perlu sebelum cordon dan drain | `kube/overview.dart`, `features/kube/resource_summary.dart` |
| Umur di tabel dan detail memakai jam Mac, bukan jam server | `kube/resource_columns.dart` |
| Relasi Service → Pod basi sampai disegarkan (penting untuk peta relasi) | `kube/relations.dart`, `features/kube/resource_detail.dart` |
| Objek CRD bernama `Secret` di grup API lain tidak disamarkan; perlu sebelum edit YAML | `kube/kube_yaml.dart` |
| Jumlah di atas tabel tetap jumlah semua objek walau disaring | `features/kube/cluster_view.dart` |
| Saringan teks mencocokkan ulang semua baris di setiap pembaruan; belum diukur di daftar besar | `features/kube/resource_table.dart` |
| Hanya server yang terakhir ditinjau yang diingat per konteks | `kube/cluster_settings.dart` |

### Log

| Titipan | Berkas |
| --- | --- |
| Berkasnya sudah di atas 1.600 baris; pisahkan status sumber dan penggabungan barisnya | `kube/log_session.dart` |
| Jeda sambung ulang naik sampai 30 detik setelah beberapa kali putus karena diam | `kube/log_session.dart` |
| Daftar warna dan uid pemilik tidak pernah dibersihkan selama log terbuka | `kube/log_session.dart` |
| Log tidak dibuka lagi setelah putus bila proxy tidak pernah meloloskan WATCH | `kube/log_session.dart` |
| Penanda "mungkin hilang" bisa muncul setelah jeda lalu pod dihapus, walau semua baris sudah terbaca | `kube/log_session.dart` |
| Huruf CJK dan emoji lebih lebar daripada perkiraan, jadi hasil cari bisa berada di luar tepi kanan | `features/kube/log_list.dart` |
| Beberapa pasangan huruf langka menyorot seluruh baris, bukan kata yang cocok | `kube/log_filter.dart` |
| Guliran oleh app membatalkan Enter yang menunggu di pencarian; menghapus saringan lama kemudian bisa kembali ke hasil lama | `features/kube/log_list.dart`, `features/kube/log_view.dart` |

### Shell dan port-forward

| Titipan | Berkas |
| --- | --- |
| Penyangga terminal yang rusak dicoba ulang berdasarkan jumlah, bukan waktu: tersendat sekitar 20 ms | `kube/exec_session.dart` |
| OSC 52 yang macet di tengah tampil sebagai teks base64 | `session/terminal_output_filter.dart` |
| zsh bisa menyisakan `~` di prompt setelah tempelan terpotong | `kube/exec_session.dart` |
| Kode keluar `open` diabaikan, jadi "Browser tidak bisa dibuka" jarang muncul | `util/open_external.dart` |
| Membuang daftar forward bisa memberi tahu pendengarnya selagi layar dilepas (assert di debug, jarang) | `features/kube/forward_view.dart` |
| Tab yang ditutup tepat saat forward sedang terbuka tidak bertanya; forward-nya tetap dihentikan | `features/kube/forward_launcher.dart` |

### Terminal kubectl dan palet

| Titipan | Berkas |
| --- | --- |
| Menulis ke PTY memblokir seluruh app bila programnya tidak membaca (§11). Perbaikan sebenarnya: utas penulis atau antrean di `flutter_pty`, juga untuk terminal lokal biasa; pertanyaan di terminal kubectl lalu bisa dihapus | `flutter_pty`, `features/terminal/local_terminal_session.dart`, `features/kube/kubectl_terminal.dart` |
| Sisa celah `( … )` yang diketik lebih dulu di bash di bawah 4.4 (§11) | `kube/shell_launch.dart` |
| bash di bawah 4.4: jawaban otomatis terminal, seperti `ESC[…R`, terhitung sebagai teks yang diketik, jadi jaminan bisa tidak kembali. Hanya tertahan, tidak pernah keliru menjamin | `kube/shell_launch.dart` |
| fish di bawah 3.4 tidak mengenal `set -qf`: pesan galat di tiap pemeriksaan, tanpa jaminan | `kube/shell_launch.dart` |
| `shopt -s nocasematch` membuat perbandingan di bash mengabaikan huruf besar-kecil, jadi `KUBECONFIG` atau berkas konteks yang hanya berbeda besar-kecil hurufnya bisa lolos sebagai "dijamin"; nameref yang diekspor pada nama `HELM_*` belum diperiksa | `kube/shell_launch.dart` |
| `readonly IFS` atau daftar hook yang readonly menghilangkan jaminan dengan penjelasan yang keliru (bash dan zsh) | `kube/shell_launch.dart` |
| Alias global zsh pada subperintah tidak diperiksa | `kube/shell_launch.dart` |
| Baris kubectl di palet bergeser di bawah mouse yang diam saat daftar cluster datang | `features/command_palette/command_palette.dart` |
| Enter di palet tidak menyelesaikan dulu teks yang sedang disusun (IME) | `features/command_palette/command_palette.dart` |
| Pita di dock bisa meluber di bawah sekitar 112 px; tinggi dock terendah 160 px | `features/kube/exec_view.dart` |

### Cron, layanan, dan Docker

| Titipan | Berkas |
| --- | --- |
| Crontab yang terpotong dikembalikan oleh app, dengan perintah kedua. Tab yang ditutup atau sambungan yang putus di antaranya meninggalkan crontab terpotong. Pindahkan pengembaliannya ke dalam skrip di server | `features/cron/cron_service.dart` |
| Komentar biasa di crontab yang kebetulan berbentuk jadwal (enam kata atau lebih) tampil sebagai job nonaktif | `features/cron/crontab_edit.dart` |
| Berhasil atau tidaknya aksi layanan, Docker, dan penghentian proses dinilai dari teks keluarannya, bukan dari status keluar. "docker: command not found" terhitung berhasil; menghentikan proses terhitung berhasil bila tidak ada keluaran | `features/services/service_service.dart`, `features/docker/docker_service.dart`, `features/server_info/server_info_controller.dart` |

### Tahap 4: Helm

| Titipan | Berkas |
| --- | --- |
| `KubectlContext.create` hanya menerima izin terminal, shell, dan port-forward. Rollback lewat CLI `helm` butuh izin aksi pengubah di sana | `kube/kubectl_context.dart` |

### Kombinasi yang belum diuji

| Yang belum | Catatan |
| --- | --- |
| App sungguhan dengan `flutter_pty` | Rantai terminal kubectl dan shell lewat kubectl diuji di `flutter test` dengan pustaka PTY yang sama. Periksa di app: buka terminal kubectl, lalu ⌘Q selagi terbuka, dan ⌘J (macOS memakainya untuk "Jump to Selection") |
| Linux | `env -u`, keluar app saat jendela ditutup, dan pemeriksaan port lokal. Periksa sebelum merilis versi Linux |
| Windows | Terminal kubectl dan cadangan kubectl bergantung pada shell Unix, `/usr/bin/env`, dan `ps` |
| Shell | fish di macOS, fish 3, bash 4.3, 5.0, dan 5.1. Sudah diuji: zsh 5.9, bash 3.2, 4.2, 4.4, 5.2, 5.3, dan fish 4 (di container) |
| bash-preexec | Pustaka aslinya belum dicoba; yang diuji hanya tiruannya |
| fish, hook terlambat | Handler yang dipasang dari `fish_prompt` yang datang belakangan bisa berjalan setelah pemeriksaan |
| Nilai kosong `HELM_*` dan kubecolor di fish | Dianggap sama dengan tidak diisi, menurut kode sumber helm dan kubecolor saja |
| Server yang benar-benar menolak WebSocket | Di lab hanya ditirukan di sisi app |
| Pod di belakang Service diganti selagi forward terbuka | Hanya dengan server tiruan; tes lab memakai target Pod |
| Sertifikat klien berganti selagi log terbuka | Belum ada tes |
| `KubectlContext.sweep()` di `main()` | Fungsinya diuji, pemanggilannya tidak (`lib/main.dart`) |
