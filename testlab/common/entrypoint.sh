#!/bin/sh
# Titik masuk container (non-systemd): siapkan, nyalakan cron, lalu sshd.
set -eu
/usr/local/lab/setup.sh

if command -v cron >/dev/null 2>&1; then cron || true
elif command -v crond >/dev/null 2>&1; then crond || true
fi

# Kait opsional per image (mis. menyalakan Docker daemon).
if [ -x /usr/local/lab/pre-sshd.sh ]; then /usr/local/lab/pre-sshd.sh; fi

mkdir -p /run/sshd /var/run/sshd 2>/dev/null || true
echo "lab: $(hostname) siap"
exec /usr/sbin/sshd -D -e -f /etc/ssh/sshd_config_lab
