# Lab uji HegiKetok

Sepuluh server Linux sebagai container Docker untuk menguji HegiKetok secara
manual: SSH, SFTP, bastion, tmux, cron, systemd, dan Docker. Semua port hanya
terbuka di `127.0.0.1`.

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
