#!/bin/sh
# Menyiapkan satu server lab: host key, user, password, public key, konfigurasi
# sshd, dan crontab contoh. Aman dijalankan berulang (idempoten).
set -eu

PASS="${LAB_PASSWORD:-hegi123}"
PASSWORD_AUTH="${LAB_PASSWORD_AUTH:-yes}"
CONF="${LAB_SSHD_CONFIG:-/etc/ssh/sshd_config_lab}"
KEYDIR=/etc/ssh/lab_keys

# Host key disimpan di volume, supaya tetap sama walau container dibuat ulang
# (HegiKetok tidak memperingatkan "host key berubah" tiap kali lab di-rebuild).
mkdir -p "$KEYDIR"
[ -f "$KEYDIR/ssh_host_ed25519_key" ] ||
  ssh-keygen -q -t ed25519 -N '' -f "$KEYDIR/ssh_host_ed25519_key"
[ -f "$KEYDIR/ssh_host_rsa_key" ] ||
  ssh-keygen -q -t rsa -b 3072 -N '' -f "$KEYDIR/ssh_host_rsa_key"
chmod 600 "$KEYDIR"/ssh_host_*_key

# Grup admin: sudo (Debian/Ubuntu) atau wheel (lainnya).
admin=""
for g in sudo wheel; do
  if getent group "$g" >/dev/null 2>&1; then admin=$g; break; fi
done
[ -n "$admin" ] || { groupadd wheel; admin=wheel; }

add_user() { # nama, keterangan
  id "$1" >/dev/null 2>&1 || useradd -m -s /bin/bash -c "$2" "$1"
  echo "$1:$PASS" | chpasswd
}
add_user hegi "Hegi (lab)"
add_user deploy "Deploy Bot"
usermod -aG "$admin" hegi
# Boleh membaca log sistem (journalctl), bila grupnya ada.
for g in systemd-journal adm; do
  if getent group "$g" >/dev/null 2>&1; then usermod -aG "$g" hegi; fi
done
for g in ${LAB_EXTRA_GROUPS:-}; do
  getent group "$g" >/dev/null 2>&1 || groupadd "$g"
  usermod -aG "$g" hegi
done
mkdir -p /etc/sudoers.d
echo 'hegi ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/lab
chmod 440 /etc/sudoers.d/lab

# Public key lab (dibuat oleh lab.sh) → login tanpa password.
if [ -f /lab-keys/hegi_lab.pub ]; then
  home=$(getent passwd hegi | cut -d: -f6)
  mkdir -p "$home/.ssh"
  cp /lab-keys/hegi_lab.pub "$home/.ssh/authorized_keys"
  chown -R "hegi:$(id -gn hegi)" "$home/.ssh"
  chmod 700 "$home/.ssh"
  chmod 600 "$home/.ssh/authorized_keys"
fi

cat > "$CONF" <<CONF
# Dibuat oleh setup.sh (lab HegiKetok).
Port 22
HostKey $KEYDIR/ssh_host_ed25519_key
HostKey $KEYDIR/ssh_host_rsa_key
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication $PASSWORD_AUTH
KbdInteractiveAuthentication no
AuthorizedKeysFile .ssh/authorized_keys
AllowTcpForwarding yes
AllowAgentForwarding yes
X11Forwarding no
PrintMotd no
Subsystem sftp internal-sftp
CONF

# Crontab contoh untuk panel Cron (hanya bila user belum punya crontab).
if ! crontab -u hegi -l >/dev/null 2>&1; then
  crontab -u hegi /usr/local/lab/crontab.hegi || true
fi
