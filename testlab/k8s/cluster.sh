#!/usr/bin/env bash
# Lab Kubernetes lokal (k3d) untuk HegiKetok. Terisolasi: tidak menyentuh ~/.kube.
#   ./cluster.sh up      buat cluster, seed, tulis kubeconfig ke ../kube/
#   ./cluster.sh status  cek cluster, limited.config, via-bastion.config
#   ./cluster.sh wait    tunggu sampai semua isi contoh siap
#   ./cluster.sh down    hapus cluster & kubeconfig
set -euo pipefail
cd "$(dirname "$0")"
HERE=$(pwd)
LAB=$(cd .. && pwd)
KUBE="$LAB/kube"
CLUSTER=hegilab
APISERVER_PORT=6550
BASTION=hegiketok-lab-lab-bastion-1
NET="k3d-$CLUSTER"
CFG="$KUBE/config"
LIMITED="$KUBE/limited.config"
VIA="$KUBE/via-bastion.config"
KEY="$LAB/keys/hegi_lab"
SSH_OPTS=(-i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)

# Akses implisit ke kubeconfig bawaan (mis. k3d cluster delete) diarahkan ke
# berkas di dalam lab, bukan ~/.kube. k3d v5.8.3 tidak punya flag untuk melewatinya.
mkdir -p "$KUBE"
export KUBECONFIG="$KUBE/.k3d-sink"
# kubectl juga menyimpan cache dan membaca kuberc di ~/.kube walau diberi
# --kubeconfig; keduanya dialihkan ke folder lab.
export KUBECACHEDIR="$KUBE/.cache"
export KUBERC=off

# Semua panggilan kubectl WAJIB lewat sini (kubeconfig eksplisit).
kc() { kubectl --kubeconfig "$CFG" "$@"; }
kcl() { kubectl --kubeconfig "$LIMITED" "$@"; }

die() { echo "ERROR: $*" >&2; exit 1; }

guard_server() { # berhenti bila server kubeconfig bukan loopback
  local file=$1 server
  server=$(kubectl --kubeconfig "$file" config view --minify -o jsonpath='{.clusters[0].cluster.server}')
  case "$server" in
    https://127.0.0.1:*|https://localhost:*) ;;
    *) die "server kubeconfig '$server' bukan 127.0.0.1/localhost; dibatalkan." ;;
  esac
}

connect_bastion() {
  if ! docker inspect "$BASTION" >/dev/null 2>&1; then
    echo "  PERINGATAN: container $BASTION tidak ditemukan; via-bastion.config tidak akan berfungsi." >&2
    echo "  Jalankan ./lab.sh up lalu ./lab.sh k8s-up lagi." >&2
    return 0
  fi
  if docker inspect -f '{{json .NetworkSettings.Networks}}' "$BASTION" | grep -q "\"$NET\""; then
    echo "  bastion sudah terhubung ke $NET"
  else
    docker network connect "$NET" "$BASTION"
    echo "  bastion dihubungkan ke $NET"
  fi
}

make_via_bastion() {
  kc config view --raw --minify >"$VIA"
  kubectl --kubeconfig "$VIA" config set-cluster "k3d-$CLUSTER" \
    --server "https://k3d-$CLUSTER-server-0:6443" >/dev/null
  chmod 600 "$VIA"
}

make_limited() {
  local ca token
  token=$(kc create token viewer-team-a -n team-a --duration=8760h)
  ca=$(kc config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
  local tmpca="$KUBE/.ca.tmp"
  trap "rm -f '$tmpca'" RETURN
  printf '%s' "$ca" | base64 -d >"$tmpca"
  rm -f "$LIMITED"
  local K=(kubectl --kubeconfig "$LIMITED" config)
  "${K[@]}" set-cluster "k3d-$CLUSTER" --server "https://127.0.0.1:$APISERVER_PORT" \
    --certificate-authority "$tmpca" --embed-certs=true >/dev/null
  "${K[@]}" set-credentials viewer-team-a --token "$token" >/dev/null
  "${K[@]}" set-context hegilab-viewer-team-a --cluster "k3d-$CLUSTER" \
    --user viewer-team-a --namespace team-a >/dev/null
  "${K[@]}" use-context hegilab-viewer-team-a >/dev/null
  chmod 600 "$LIMITED"
}

up() {
  mkdir -p "$KUBE"; chmod 700 "$KUBE"
  if k3d cluster list "$CLUSTER" >/dev/null 2>&1; then
    echo "Cluster $CLUSTER sudah ada; memakai yang ada."
    k3d cluster start "$CLUSTER" >/dev/null 2>&1 || true
  else
    echo "Membuat cluster ${CLUSTER}..."
    k3d cluster create "$CLUSTER" \
      --api-port "127.0.0.1:$APISERVER_PORT" --servers 1 --agents 2 \
      --kubeconfig-update-default=false --kubeconfig-switch-context=false \
      --k3s-arg "--tls-san=k3d-$CLUSTER-server-0@server:*" \
      --k3s-arg "--kubelet-arg=max-pods=250@all" \
      --wait
  fi
  k3d kubeconfig get "$CLUSTER" >"$CFG"
  chmod 600 "$CFG"
  guard_server "$CFG"

  echo "Menunggu node Ready..."
  kc wait --for=condition=Ready node --all --timeout=180s

  echo "Menghubungkan bastion..."
  connect_bastion

  echo "Menerapkan seed..."
  for f in "$HERE"/seed/*.yaml; do
    echo "  $(basename "$f")"
    kc apply -f "$f" >/dev/null
    if [ "$(basename "$f")" = 30-crd.yaml ]; then
      kc wait --for=condition=Established crd/backups.lab.hegiketok.dev --timeout=60s >/dev/null
    fi
  done
  kc wait --for=create serviceaccount/viewer-team-a -n team-a --timeout=60s >/dev/null 2>&1 || true

  make_limited
  make_via_bastion
  guard_server "$LIMITED"
  echo "Kubeconfig: $CFG, $LIMITED, $VIA"
  echo "Isi contoh (mis. 500 pod 'load') butuh beberapa menit; tunggu dengan ./lab.sh k8s-wait."
}

free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }

status() {
  [ -f "$CFG" ] || die "belum ada $CFG; jalankan k8s-up dulu."
  guard_server "$CFG"
  echo "== Cluster ($CFG)"
  kc version -o json 2>/dev/null | python3 -c 'import json,sys; print("  server:", json.load(sys.stdin)["serverVersion"]["gitVersion"])'
  local total ready
  total=$(kc get nodes --no-headers | wc -l | tr -d ' ')
  ready=$(kc get nodes --no-headers | awk '$2=="Ready"' | wc -l | tr -d ' ')
  echo "  node siap: $ready/$total"
  echo "== Pod per namespace (Running/total)"
  kc get pods -A --no-headers | awk '{t[$1]++; if($4=="Running")r[$1]++} END{for(n in t) printf "  %-16s %d/%d\n", n, r[n], t[n]}' | sort
  echo "== shop (masalah yang disengaja)"
  kc get pods -n shop --no-headers | awk '$3!="Running"{print "  " $1 "  " $3}'
  echo "== limited.config (viewer-team-a)"
  if [ -f "$LIMITED" ]; then
    guard_server "$LIMITED"
    if kcl get pods -n team-a >/dev/null 2>&1; then echo "  list pods team-a: OK"; else echo "  list pods team-a: GAGAL"; fi
    if out=$(kcl get namespaces 2>&1); then echo "  list namespaces: DIIZINKAN (tidak diharapkan)"
    elif echo "$out" | grep -q Forbidden; then echo "  list namespaces: Forbidden (sesuai harapan)"
    else echo "  list namespaces: error lain: $out"; fi
  else echo "  tidak ada $LIMITED"; fi
  echo "== via-bastion.config (ssh -L lewat lab-bastion)"
  if [ -f "$VIA" ]; then
    local port pid ver
    port=$(free_port)
    ssh -F /dev/null "${SSH_OPTS[@]}" -N -L "$port:k3d-$CLUSTER-server-0:6443" -p 2201 hegi@127.0.0.1 &
    pid=$!
    trap 'kill $pid 2>/dev/null || true' RETURN
    sleep 2
    if ver=$(kubectl --kubeconfig "$VIA" --server "https://127.0.0.1:$port" \
        --tls-server-name "k3d-$CLUSTER-server-0" version -o json 2>/dev/null); then
      echo "$ver" | python3 -c 'import json,sys; print("  server:", json.load(sys.stdin)["serverVersion"]["gitVersion"])'
    else
      echo "  GAGAL: tidak bisa terhubung lewat bastion"
    fi
    kill $pid 2>/dev/null || true
    trap - RETURN
  else echo "  tidak ada $VIA"; fi
}

# Cetak isi contoh yang belum siap, dipisah "; " (kosong = siap). Padanan
# labPending() di test/support/kube_lab.dart; ubah keduanya.
pending() {
  local metrics
  metrics=$(kc --request-timeout=10s get --raw /apis/metrics.k8s.io/v1beta1/nodes 2>/dev/null \
    | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["items"]))' 2>/dev/null) || metrics=0
  kc --request-timeout=20s get pods,jobs,events -A -o json | python3 -c '
import json, sys
metrics = int(sys.argv[1])
items = json.load(sys.stdin)["items"]
pods = lambda ns, app: [o for o in items if o["kind"] == "Pod"
    and o["metadata"]["namespace"] == ns
    and o["metadata"].get("labels", {}).get("app") == app]
cs = lambda pod: pod["status"].get("containerStatuses") or []
ready = lambda pod: bool(cs(pod)) and all(c["ready"] for c in cs(pod))
shop = lambda app: [c for p in pods("shop", app) for c in cs(p)]
oom = lambda s: (s or {}).get("terminated", {}).get("reason") == "OOMKilled"
out = []
for ns, app, want in [("shop", "api", 3), ("shop", "web", 2), ("batch", "db", 2),
                      ("batch", "node-agent", 3), ("team-a", "sample", 1),
                      ("load", "pause", 500)]:
    n = sum(map(ready, pods(ns, app)))
    if n < want:
        out.append(f"pod {ns}/{app} siap {n}/{want}")
backoff = any(o["kind"] == "Event" and o.get("reason") == "BackOff"
              and o["involvedObject"]["name"].startswith("crasher-")
              and (o.get("count") or 0) > 1 for o in items)
if not (backoff and any(c["restartCount"] > 0 for c in shop("crasher"))):
    out.append("crasher belum CrashLoopBackOff")
if not any(oom(c.get("state")) or oom(c.get("lastState")) for c in shop("hungry")):
    out.append("hungry belum OOMKilled")
if not any(c["state"].get("waiting", {}).get("reason") in ("ImagePullBackOff", "ErrImagePull")
           for c in shop("worker")):
    out.append("worker belum ImagePullBackOff")
if not pods("shop", "pending"):
    out.append("pod shop/pending belum ada")
if not any(o["kind"] == "Job" and o["metadata"]["name"].startswith("tick-")
           and any(c["type"] == "Complete" and c["status"] == "True"
                   for c in o["status"].get("conditions") or []) for o in items):
    out.append("CronJob batch/tick belum selesai sekali")
if metrics < 3:
    out.append(f"metrik node {metrics}/3")
print("; ".join(out))
' "$metrics"
}

wait_ready() { # batas waktu dalam detik: K8S_WAIT (bawaan 900)
  [ -f "$CFG" ] || die "belum ada $CFG; jalankan k8s-up dulu."
  guard_server "$CFG"
  local limit=$((SECONDS + ${K8S_WAIT:-900})) now last=""
  while :; do
    now=$(pending 2>/dev/null) || now="API server belum menjawab"
    if [ -z "$now" ]; then echo "Lab siap."; return 0; fi
    if [ "$now" != "$last" ]; then echo "Lab masih menyiapkan: $now"; last=$now; fi
    [ "$SECONDS" -lt "$limit" ] || die "lab belum siap setelah ${K8S_WAIT:-900} detik."
    sleep 5
  done
}

down() {
  if docker inspect "$BASTION" >/dev/null 2>&1; then
    docker network disconnect "$NET" "$BASTION" >/dev/null 2>&1 || true
  fi
  k3d cluster delete "$CLUSTER" || true
  rm -f "$CFG" "$LIMITED" "$VIA" "$KUBE/.k3d-sink"
  rm -rf "$KUBE/.cache"
}

case "${1:-help}" in
  up) up ;;
  status) status ;;
  wait) wait_ready ;;
  down) down ;;
  *) sed -n '2,6p' "$HERE/cluster.sh" | sed 's/^# \{0,1\}//' ;;
esac
