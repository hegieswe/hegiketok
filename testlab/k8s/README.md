# Lab Kubernetes (k3d)

Cluster lokal `hegilab` (1 server + 2 agent) untuk menguji klien Kubernetes HegiKetok.
Terisolasi: kubeconfig hanya ditulis ke `testlab/kube/` (tidak di-commit), `~/.kube`
tidak disentuh, dan setiap panggilan kubectl memakai `--kubeconfig` eksplisit.

```
./testlab/lab.sh k8s-up       # buat cluster + seed (butuh Docker, k3d, kubectl)
./testlab/lab.sh k8s-status   # versi server, node, pod per namespace, uji kubeconfig
./testlab/lab.sh k8s-down     # hapus cluster
```

| Berkas | Isi |
| --- | --- |
| `testlab/kube/config` | admin, `https://127.0.0.1:6550`, konteks `k3d-hegilab` |
| `testlab/kube/limited.config` | token ServiceAccount `viewer-team-a`; hanya `view` di `team-a` (list namespaces ditolak), konteks `hegilab-viewer-team-a` |
| `testlab/kube/via-bastion.config` | server `https://k3d-hegilab-server-0:6443`; hanya terjangkau dari `lab-bastion` (jalankan `ssh -L` lewat bastion, dengan `--tls-server-name k3d-hegilab-server-0`) |

Seed (`seed/*.yaml`): namespace `shop`, `team-a`, `team-b`, `batch`, `load`; di `shop` ada
workload sehat dan yang sengaja rusak (`worker` ImagePullBackOff, `crasher` CrashLoopBackOff,
`hungry` OOMKilled, `pending` Pending), ConfigMap, Secret, PVC, HPA, Ingress; `batch` berisi
Job/CronJob/StatefulSet/DaemonSet; CRD `backups.lab.hegiketok.dev`; `load` berisi 500 pod `pause`.
Token `limited.config` berlaku 1 tahun.
