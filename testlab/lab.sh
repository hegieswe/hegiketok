#!/usr/bin/env bash
# Kelola lab uji HegiKetok (10 server Linux di Docker).
#   ./lab.sh up          bangun & nyalakan semua server
#   ./lab.sh status      cek tiap server bisa di-SSH
#   ./lab.sh ssh-config  cetak blok ~/.ssh/config (untuk fitur Import)
#   ./lab.sh down        matikan (data & host key tetap)
#   ./lab.sh reset       matikan & hapus semua data lab
#   ./lab.sh k8s-up      buat lab Kubernetes (k3d) di testlab/kube/
#   ./lab.sh k8s-status  cek lab Kubernetes
#   ./lab.sh k8s-wait    tunggu sampai isi lab Kubernetes siap
#   ./lab.sh k8s-down    hapus lab Kubernetes
set -euo pipefail
cd "$(dirname "$0")"
DIR=$(pwd)
KEY="$DIR/keys/hegi_lab"

# nama|port (port kosong = hanya lewat bastion)
HOSTS=(
  "lab-bastion|2201" "lab-web-01|2202" "lab-web-02|2203" "lab-db-01|2204"
  "lab-app-01|2205" "lab-suse-01|2206" "lab-systemd-01|2207"
  "lab-docker-01|2208" "lab-keyonly-01|2209" "lab-private-01|"
)
# -F: ~/.ssh/config pengguna tidak ikut menentukan tujuan atau opsinya.
SSH_OPTS=(-F /dev/null -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)

ensure_key() {
  mkdir -p keys
  if [ ! -f "$KEY" ]; then
    ssh-keygen -q -t ed25519 -N '' -C hegiketok-lab -f "$KEY"
    echo "Key lab dibuat: $KEY"
  fi
  chmod 600 "$KEY"
}

probe() { # nama port → baris status
  local name=$1 port=$2 out
  local cmd='. /etc/os-release; printf "%s|%s|%s" "$(hostname)" "$PRETTY_NAME" "$(command -v tmux >/dev/null && echo tmux || echo -)"'
  if [ -n "$port" ]; then
    out=$(ssh "${SSH_OPTS[@]}" -p "$port" hegi@127.0.0.1 "$cmd" 2>&1) || out="GAGAL|$out|"
  else
    out=$(ssh "${SSH_OPTS[@]}" -o "ProxyCommand=ssh ${SSH_OPTS[*]} -p 2201 -W %h:%p hegi@127.0.0.1" \
      "hegi@$name" "$cmd" 2>&1) || out="GAGAL|$out|"
  fi
  IFS='|' read -r host os tmux <<<"$out"
  printf '  %-16s %-14s %-34s %s\n' "$name" "$( [ -n "$port" ] && echo "127.0.0.1:$port" || echo "via bastion" )" "$os" "$tmux"
  [ "$host" != "GAGAL" ]
}

status() {
  echo "Server           Alamat         OS                                 tmux"
  local ok=0 fail=0
  for h in "${HOSTS[@]}"; do
    if probe "${h%%|*}" "${h#*|}"; then ok=$((ok + 1)); else fail=$((fail + 1)); fi
  done
  echo "→ $ok siap, $fail gagal"
  [ "$fail" -eq 0 ]
}

wait_ready() {
  echo "Menunggu semua server siap…"
  for _ in $(seq 1 40); do
    if status >/dev/null 2>&1; then return 0; fi
    sleep 3
  done
}

case "${1:-help}" in
  up)
    ensure_key
    docker compose up -d --build
    wait_ready || true
    status
    ;;
  status) status ;;
  down) docker compose down ;;
  reset) docker compose down -v ;;
  k8s-up) k8s/cluster.sh up ;;
  k8s-status) k8s/cluster.sh status ;;
  k8s-wait) k8s/cluster.sh wait ;;
  k8s-down) k8s/cluster.sh down ;;
  ssh-config)
    echo "# ── Lab HegiKetok (127.0.0.1 saja) ──"
    for h in "${HOSTS[@]}"; do
      name=${h%%|*} port=${h#*|}
      echo "Host $name"
      if [ -n "$port" ]; then
        echo "  HostName 127.0.0.1"
        echo "  Port $port"
      else
        echo "  HostName $name"
        echo "  ProxyJump lab-bastion"
      fi
      echo "  User hegi"
      echo "  IdentityFile $KEY"
      echo
    done
    ;;
  *) sed -n '2,11p' "$DIR/lab.sh" | sed 's/^# \{0,1\}//' ;;
esac
