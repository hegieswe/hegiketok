#!/bin/sh
# Nyalakan Docker daemon, lalu (di latar) isi beberapa container contoh:
# tiga berjalan dan satu sudah berhenti.
dockerd-entrypoint.sh dockerd >/var/log/dockerd.log 2>&1 &
(
  for _ in $(seq 1 90); do docker info >/dev/null 2>&1 && break; sleep 1; done
  run() { n=$1; shift; docker inspect "$n" >/dev/null 2>&1 || docker run -d --name "$n" "$@"; }
  run web --restart unless-stopped -p 8080:80 nginx:alpine
  run cache --restart unless-stopped redis:7-alpine
  run worker --restart unless-stopped alpine:3.20 \
    sh -c 'while :; do echo "job $(date)"; sleep 5; done'
  docker inspect migrate >/dev/null 2>&1 ||
    docker run --name migrate alpine:3.20 sh -c 'echo migrasi selesai'
) >/var/log/lab-seed.log 2>&1 &
