# Lab uji HegiKetok

Sepuluh server Linux sebagai container Docker untuk menguji HegiKetok secara
manual: SSH, SFTP, bastion, tmux, cron, systemd, dan Docker. Ada juga cluster
[Kubernetes](#kubernetes) kecil. Semua port hanya terbuka di `127.0.0.1`.

```bash
./testlab/lab.sh up          # bangun & nyalakan (pertama kali beberapa menit)
./testlab/lab.sh status      # cek tiap server bisa di-SSH
./testlab/lab.sh ssh-config  # cetak blok untuk ~/.ssh/config (fitur Import)
./testlab/lab.sh down        # matikan; data & host key tetap
./testlab/lab.sh reset       # matikan & hapus semua data lab
```

## Login

- User `hegi`, password `hegi123` (juga user `deploy`). Hanya untuk lab lokal ini.
- Key: `testlab/keys/hegi_lab`, dibuat otomatis oleh `lab.sh up` dan tidak
  di-commit. Di editor host pilih **SSH Key → Pilih…** lalu pilih berkas itu.
- `hegi` boleh `sudo` tanpa password.

## Server

| Server | Alamat | OS | Untuk menguji |
| --- | --- | --- | --- |
| lab-bastion | 127.0.0.1:2201 | Alpine 3.20 | Jump host / bastion |
| lab-web-01 | 127.0.0.1:2202 | Ubuntu 24.04 | Terminal, tmux, sesi persisten |
| lab-web-02 | 127.0.0.1:2203 | Debian 12 | **Tanpa tmux**: sesi persisten jatuh ke shell biasa |
| lab-db-01 | 127.0.0.1:2204 | Fedora 40 | Ikon & deteksi OS, cron |
| lab-app-01 | 127.0.0.1:2205 | AlmaLinux 9 | Keluarga Red Hat |
| lab-suse-01 | 127.0.0.1:2206 | openSUSE Leap 15.6 | Distro lain |
| lab-systemd-01 | 127.0.0.1:2207 | Ubuntu + systemd | Panel Services: nginx, cron, ssh aktif; `backup-nightly` gagal |
| lab-docker-01 | 127.0.0.1:2208 | Alpine + Docker | Panel Docker: 3 container jalan, 1 berhenti |
| lab-keyonly-01 | 127.0.0.1:2209 | Ubuntu 24.04 | Hanya SSH key; password ditolak |
| lab-private-01 | `lab-private-01` lewat bastion | Debian 12 | Tanpa port; hanya lewat jump host `lab-bastion` |

Semua server punya crontab contoh untuk `hegi`, SFTP, agent forwarding, dan
port forwarding. Host key disimpan di volume, jadi tetap sama walau container
dibuat ulang; `reset` menghapusnya (HegiKetok lalu akan memperingatkan host key
berubah, yang juga berguna untuk diuji).

`lab-systemd-01` dan `lab-docker-01` berjalan dengan `privileged` karena
systemd dan Docker di dalam container membutuhkannya.

## Kubernetes

Cluster k3d `hegilab` (1 server, 2 agent) untuk menguji dashboard Kubernetes.
Butuh Docker, [k3d](https://k3d.io), dan `kubectl`.

```bash
./testlab/lab.sh up          # dulu, supaya lab-bastion ada
./testlab/lab.sh k8s-up      # buat cluster + isi contoh (aman diulang)
./testlab/lab.sh k8s-wait    # tunggu sampai isi contoh siap
./testlab/lab.sh k8s-status  # cek node, pod, akun terbatas, dan jalur bastion
./testlab/lab.sh k8s-down    # hapus cluster & kubeconfig-nya
```

`down` dan `reset` hanya mengurus server SSH; hapus cluster dengan `k8s-down`.
Isi contoh butuh beberapa menit: 500 pod di namespace `load`, pod yang sengaja
gagal, dan CronJob. `k8s-wait` menyebut apa yang belum siap dan selesai begitu
semuanya siap (paling lama 15 menit; ubah dengan `K8S_WAIT=<detik>`).

### Kubeconfig

`k8s-up` menulis tiga berkas di `testlab/kube/`. Isinya token dan sertifikat,
jadi tidak di-commit. Skrip ini tidak menyentuh `~/.kube`.

| Berkas | Akses | Untuk menguji |
| --- | --- | --- |
| `config` | Admin, `https://127.0.0.1:6550` | Semua fitur |
| `limited.config` | Hanya melihat namespace `team-a` | Izin ditolak dan alasannya; semua aksi pengubah nonaktif |
| `via-bastion.config` | Admin, `https://k3d-hegilab-server-0:6443` | Server yang hanya terjangkau lewat bastion |

Di HegiKetok: beranda → **Kubernetes** → **Berkas kubeconfig…** → **Tambah
berkas…**, lalu pilih berkas itu. Untuk `via-bastion.config`, simpan dulu
`lab-bastion` sebagai host SSH, lalu pilih host itu sebagai bastion di
pengaturan cluster.

Dengan kubectl, **setiap** panggilan menyebut berkasnya dengan
`--kubeconfig testlab/kube/config` dan memakai HOME serta `KUBECACHEDIR`
sementara, juga untuk satu perintah pemeriksaan saja. kubectl tetap menulis
cache dan membaca `~/.kube` walau diberi `--kubeconfig`:

```bash
T=$(mktemp -d)
HOME=$T KUBECACHEDIR=$T/cache kubectl --kubeconfig testlab/kube/config get pods -A
rm -rf "$T"
```

### Isi contoh

| Namespace | Isi |
| --- | --- |
| `shop` | `api` dan `web` sehat; empat masalah yang disengaja: `crasher` (CrashLoopBackOff), `hungry` (OOMKilled), `worker` (ImagePullBackOff), `pending` (Pending). Juga Service, Ingress, ConfigMap, dan Secret |
| `batch` | Job sukses dan gagal, CronJob tiap menit, StatefulSet, DaemonSet |
| `load` | 500 pod untuk menguji daftar besar |
| `team-a` | Satu pod; satu-satunya namespace untuk akun terbatas |
| `team-b` | Kosong |

Ada juga custom resource `Backup` (`lab.hegiketok.dev`).

### Tes otomatis

```bash
./testlab/lab.sh k8s-wait
flutter test test/kube/lab_*_test.dart --exclude-tags lab-aksi
flutter test test/kube/lab_actions_test.dart
```

`lab_actions_test.dart` (tag `lab-aksi`) dijalankan sendiri, sesudah yang lain.
`flutter test` menjalankan beberapa berkas bersamaan, dan tes aksi men-cordon
node uji: tes "kesehatan" di `lab_integration_test.dart` menghitung node yang
di-cordon sebagai masalah, dan pod uji yang dihapus tes lain bisa terbaca
sebagai pod yang dievakuasi.

| Berkas di `test/kube/` | Yang diuji |
| --- | --- |
| `lab_integration_test.dart` | Klien API: daftar, watch, izin, jalur bastion |
| `lab_ui_integration_test.dart` | Tab cluster: ringkasan, tabel, detail, akun terbatas |
| `lab_interactive_test.dart` | Log, shell, port-forward, dan terminal kubectl (zsh dan kubectl sungguhan), langsung dan lewat bastion; tombol yang nonaktif untuk akun terbatas |
| `lab_kubectl_fallback_test.dart` | Shell dan port-forward lewat kubectl sungguhan. Server yang menolak WebSocket ditirukan di sisi app |
| `lab_actions_test.dart` | Aksi tahap 3 lewat jalur yang sama dengan tombolnya (izin, catatan aksi, dry-run, permintaan nyata): edit YAML termasuk Secret, restart, scale, rollback (juga template pod berisi `&&`, yang ditulis Go sebagai `\u0026`), hapus, cordon dan drain, CronJob, container debug, dan terakhir hapus namespace uji itu sendiri. Langsung dan lewat bastion; akun terbatas ditolak; catatan aksi tidak memuat nilai Secret. Jalankan sendiri. Lihat [Tes aksi](#tes-aksi-tahap-3) |

Satu berkas saja, atau satu kelompok tes:

```bash
flutter test test/kube/lab_interactive_test.dart
flutter test test/kube/lab_interactive_test.dart --name 'port-forward'
```

**Lab mati.** Tes dilewati (skipped) dan alasannya menyebut perintah yang perlu
dijalankan. Bila hanya bastion yang mati, hanya tes lewat bastion yang
dilewati. Bila cluster menjawab tetapi klien HegiKetok gagal memakainya, tes
gagal, bukan dilewati.

**Lab belum siap.** Dua berkas pertama gagal dengan pesan "lab masih
menyiapkan: …". Berkas lain tidak memeriksanya dan gagal dengan pesan yang
kurang jelas, jadi jalankan `k8s-wait` dulu. Beberapa tes menunggu sampai 3
menit agar pod yang sengaja gagal tidak sedang dimulai ulang.

**Yang diubah di lab.** Selain [tes aksi](#tes-aksi-tahap-3), hanya pod
`hegi-probe-…` berlabel `hegiketok-test=probe` di `team-a`. Pod itu dihapus
setelah tes yang membuatnya, juga bila tesnya gagal. Bila prosesnya dihentikan
paksa, pod dari `lab_interactive_test.dart` dan `lab_kubectl_fallback_test.dart`
berhenti sendiri setelah 30 menit, tetapi tetap ada sebagai pod yang sudah
berhenti. Sisa yang berumur lebih dari 10 menit
dihapus oleh tes lab berikutnya yang membersihkan pod ujinya.

**Pengaman.** Server selain lab ini ditolak sebelum ada koneksi. kubectl
sungguhan selalu memakai kubeconfig lab dan HOME sementara; di terminal, ia baru
diketik setelah shell itu menunjukkan keduanya. Tes dengan terminal sungguhan
hanya berjalan di macOS dan butuh `clang` (Xcode Command Line Tools).

### Tes aksi (tahap 3)

```bash
./testlab/lab.sh k8s-wait
flutter test test/kube/lab_actions_test.dart
```

Jalankan sendiri, tidak bersamaan dengan berkas lab lain (lihat [Tes
otomatis](#tes-otomatis)), dan seluruh berkas sekaligus. Tes "catatan aksi" memeriksa catatan dari
semua tes aksi, jadi bila hanya sebagian yang dipilih (`--name`,
`--plain-name`) tes itu dilewati dengan alasannya. Grup "lewat bastion" butuh
`./testlab/lab.sh up`. Satu tes boleh berjalan sampai 8 menit, karena restart,
rollback, dan drain menunggu objeknya tenang.

Tes ini **mengubah lab**, tetapi hanya:

- namespace `hegi-uji-aksi`: dibuat di awal (sisa tes lama dihapus dulu,
  hanya bila berlabel `hegiketok-test=aksi`) dan dihapus di akhir sampai
  benar-benar hilang, juga bila tesnya gagal. Tes terakhir menghapusnya lewat
  app untuk memeriksa bahwa dry-run DELETE namespace tidak memulai
  penghapusan;
- node `k3d-hegilab-agent-1`: di-cordon dan di-drain sebentar, lalu selalu
  di-uncordon lagi, juga bila tesnya gagal. Drain hanya mengevakuasi pod di
  `hegi-uji-aksi`; pod namespace lain di node itu tidak disentuh. Itu
  diperiksa dari catatan aksi (semua eviction untuk pod di rencana) dan dari
  pod namespace lain yang masih ada (tidak sedang dihapus).

Catatan aksinya ditulis ke folder sementara, bukan ke catatan app. Setiap
dry-run diperiksa: tidak boleh meninggalkan jejak di server.

Bila prosesnya dihentikan paksa, node itu bisa tertinggal dalam keadaan
cordon. Jalankan tesnya sekali lagi (ia mulai dengan uncordon dan menghapus
namespace lama), atau bersihkan sendiri:

```bash
T=$(mktemp -d)
HOME=$T KUBECACHEDIR=$T/cache kubectl --kubeconfig testlab/kube/config uncordon k3d-hegilab-agent-1
HOME=$T KUBECACHEDIR=$T/cache kubectl --kubeconfig testlab/kube/config delete namespace hegi-uji-aksi --ignore-not-found
rm -rf "$T"
```

### Tes pilihan

Dua kelompok tes dilewati kecuali diminta. Keduanya tidak memakai lab.

- **kubectl sungguhan.** Lima tes di `kubectl_context_test.dart` memeriksa
  bagaimana kubectl menggabungkan beberapa kubeconfig. Yang dijalankan adalah
  `kubectl config` dan satu `kubectl get` yang harus gagal karena konteksnya
  tidak ada, semuanya dengan kubeconfig buatan tes dan HOME sementara. Jalankan
  setelah mengubah `lib/src/kube/kubectl_context.dart` atau memperbarui kubectl:

  ```bash
  HEGI_REAL_KUBECTL="$(command -v kubectl)" \
    flutter test test/kube/kubectl_context_test.dart
  ```

- **Shell yang tidak terpasang.** `shell_launch_test.dart` memakai zsh, bash, dan
  fish yang ada di komputer ini. Untuk fish dan bash 5, isi `HEGI_SHELL_IMAGE`
  dengan image Docker buatan sendiri yang memuat zsh, bash, fish, `script`, dan
  kubectl, dan arahkan `TMPDIR` ke folder yang boleh di-mount Docker.
  Containernya berjalan tanpa jaringan. Image itu tidak disediakan di sini.
