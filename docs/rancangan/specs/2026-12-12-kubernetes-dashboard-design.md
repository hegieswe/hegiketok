# Dashboard Kubernetes di HegiKetok — Rancangan

Tanggal: 12 Desember 2026 · Status: tahap 1 selesai (fondasi & jelajah, hanya-baca); tahap 2–4 belum dikerjakan

## 1. Maksud dan alasan

HegiKetok dipakai untuk pekerjaan DevOps. Saat ini ia kuat untuk server/VM
(terminal SSH, SFTP, Docker, systemd, cron). Pemiliknya juga bekerja dengan
Kubernetes — termasuk cluster **produksi on-prem dan OpenShift** — dan ingin
HegiKetok menjadi dashboard Kubernetes yang **lebih baik, aman, dan bertenaga**
daripada Headlamp, Lens, dan Freelens.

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

**Pemilik memilih A** (12 Des 2026), dengan pesan: "pastikan yang dikerjakan
ini sangat baik dan aman." Alasan: tiga keunggulan utama (lancar di cluster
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
     shell ke container ditandai merah.
   - Konteks yang nama/server-nya mengandung `prod`, `prd`, `production`, atau
     `live` otomatis disarankan sebagai Produksi saat pertama dibuka; pengguna
     bisa mengubah.
   - **Akses interaktif** (diputuskan pemilik, 12 Des 2026, "ikut usulan"):

     | | Log | Port-forward | Shell ke container | Terminal kubectl | Aksi pengubah |
     | --- | --- | --- | --- | --- | --- |
     | Hanya-baca | ✓ | ✓ | ✗ (nonaktif + alasan) | ✗ (nonaktif + alasan) | ✗ |
     | Hati-hati | ✓ | ✓ | ✓ | ✓ | konfirmasi; destruktif: konfirmasi tegas |
     | Produksi | ✓ | ✓ konfirmasi 1 klik | ✓ konfirmasi 1 klik, jendela bertanda merah | ✓ konfirmasi 1 klik, bertanda merah | ketik nama resource/namespace |

     Mengetik nama hanya untuk aksi yang mengubah objek. Mode hanya-baca
     global berlaku sama dengan tingkat Hanya-baca untuk semua cluster.
3. **Mode hanya-baca global** — satu sakelar di bilah atas yang menonaktifkan
   semua aksi pengubah di semua cluster.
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
  `--previous`, timestamp, batas baris; pengaturan diingat per workload.
- **Shell**: membuka exec di terminal HegiKetok yang sudah ada (xterm), pilih
  container, coba `bash` lalu `sh`; container debug ephemeral bila image tak
  punya shell (aksi pengubah → ikut aturan perlindungan).
- **Port-forward**: dari Pod/Service, port lokal otomatis, daftar aktif di
  tab, berhenti saat tab ditutup.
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

Tombol "Terminal" di tab cluster membuka terminal lokal (PTY) dengan
`KUBECONFIG=<berkas-konteks-app>:<berkas kubeconfig asli>`. Berkas konteks app
hanya berisi `current-context` (dan namespace bila dipilih) — **tanpa
kredensial** — sehingga kubectl/helm/oc pengguna langsung menunjuk cluster yang
benar tanpa menyalin rahasia. Bila cluster dicapai lewat bastion, terminal
memakai terowongan app (`--server` lokal tidak dipakai karena TLS; builder
menentukan cara aman, lihat §9).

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

1. **Fondasi & jelajah (hanya-baca)** — kubeconfig, auth (token, sertifikat,
   exec), transport + jump host SSH, discovery, daftar & detail semua tipe
   (termasuk CRD), watch, ringkasan, event, tingkat perlindungan + mode
   hanya-baca (sudah ada sejak awal walau belum ada aksi), lab Kubernetes.
2. **Log, shell, terminal, port-forward.**
3. **Aksi dengan pengaman** — konfirmasi bertingkat, diff, dry-run, RBAC,
   catatan aksi, edit YAML, restart/scale/hapus/cordon/drain/CronJob.
4. **Metrik, peta relasi, Helm (baca + rollback), notifikasi, perintah
   keyboard lengkap.**

## 9. Diserahkan ke builder

*(Keputusan desain)* Rencana kerja dibuat per tahap: tahap 1 rinci, tahap
2–4 garis besar, masing-masing dirinci menjelang dikerjakan.


- Struktur kelas & paket di `lib/src/kube/`; pemilihan paket pihak ketiga
  (yaml parser, diff) — utamakan sedikit dependensi, tanpa yang tak terawat.
- Detail protokol exec/port-forward WebSocket per versi API server.
  *(Keputusan desain — versi cluster pemilik belum diketahui)* Bila API server
  menolak WebSocket untuk exec atau port-forward (cluster lama), app jatuh
  otomatis ke `kubectl exec` / `kubectl port-forward` lokal bila kubectl
  terpasang, memakai berkas konteks app (7.4), tetap lewat gerbang
  perlindungan, dengan label kecil "lewat kubectl". Tanpa kubectl: pesan jelas
  versi minimum. SPDY tidak ditulis ulang.
- Cara terminal kubectl bekerja untuk cluster lewat bastion (mis. terowongan
  lokal + `tls-server-name`).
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
