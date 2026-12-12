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
| `limited.config` | Hanya melihat namespace `team-a` | Izin ditolak dan alasannya |
| `via-bastion.config` | Admin, `https://k3d-hegilab-server-0:6443` | Server yang hanya terjangkau lewat bastion |

Di HegiKetok: beranda → **Kubernetes** → **Berkas kubeconfig…** → **Tambah
berkas…**, lalu pilih berkas itu. Untuk `via-bastion.config`, simpan dulu
`lab-bastion` sebagai host SSH, lalu pilih host itu sebagai bastion di
pengaturan cluster.

Dengan kubectl, selalu sebut berkasnya:

```bash
kubectl --kubeconfig testlab/kube/config get pods -A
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
flutter test test/kube/lab_integration_test.dart test/kube/lab_ui_integration_test.dart
```

Tes dilewati (skipped) bila cluster mati. Bila isinya belum siap, tes gagal
dengan pesan "lab masih menyiapkan: …". Bila cluster menjawab tetapi klien
HegiKetok gagal memakainya, tes juga gagal, bukan dilewati. Server selain lab
ini ditolak sebelum ada koneksi. Satu-satunya yang dibuat tes adalah pod
`hegi-probe-…` (label `hegiketok-test=probe`) di `team-a`, yang dihapus lagi
setelah tes.
