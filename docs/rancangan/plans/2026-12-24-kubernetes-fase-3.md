# Kubernetes Tahap 3 (Aksi dengan pengaman) — Rencana Implementasi

> Dikerjakan tugas demi tugas; tiap langkah memakai kotak centang (`- [ ]`).

**Goal:** Dari tab cluster, pengguna bisa mengubah cluster (edit YAML, restart, scale, hapus, cordon, drain, CronJob, rollback Deployment, container debug) dengan konfirmasi sesuai tingkat perlindungan, pemeriksaan RBAC sebelum klik, dry-run server sebelum perubahan nyata, dan catatan setiap aksi.

**Architecture:** Semua perubahan lewat satu jalur: `ActionRunner` memeriksa RBAC, meminta izin ke `KubeAccess` (klik, konfirmasi tegas, atau ketik nama), mencatat ke catatan aksi, mengirim dry-run, lalu permintaan nyata. Satu-satunya pintu ke metode HTTP pengubah adalah `KubeClient.mutate`, yang menolak dipanggil tanpa `AccessGrant` untuk target yang sama, seperti `openExec` di tahap 2. Edit YAML dikirim sebagai JSON merge patch yang memuat `resourceVersion`, jadi bagian yang disembunyikan (managedFields, anotasi last-applied, nilai Secret) tidak ikut tertimpa, dan perubahan di server sejak dimuat ditolak.

**Tech Stack:** Flutter/Dart, `material_ui`, Riverpod 3, `yaml` (sudah ada). Tanpa dependensi baru; diff baris ditulis sendiri.

**Spec:** `docs/rancangan/specs/2026-12-12-kubernetes-dashboard-design.md` (§4, §7.1 API, §7.2 butir 2, 4, 5, 6, 7, §7.3 Aksi dan Shell, §10, §11, §12 "Yang harus dibangun lebih dulu di tahap 3").

## Keputusan rancangan untuk ditinjau pemilik

| Keputusan | Alasan |
| --- | --- |
| Di Produksi yang diketik adalah **nama objeknya** (pod, Deployment, node, namespace), bukan seluruh target. Dialog tetap menampilkan cluster, namespace, jenis, dan nama | Spec meminta "nama resource/namespace"; target lengkap terlalu panjang untuk diketik dan mendorong salin-tempel |
| "Konfirmasi tegas" di Hati-hati: tombol merah yang menyebut aksinya ("Hapus pod api-0"), bukan tombol bawaan; Enter tidak mengonfirmasi; ringkasan akibat selalu tampil | Membedakan aksi destruktif tanpa membuat Hati-hati serepot Produksi |
| Aksi destruktif: hapus, drain, scale ke 0, rollback. Lainnya (edit, restart, scale, cordon, suspend, jalankan Job, container debug) aksi pengubah | Mengikuti §7.2; rollback mengganti template yang sedang berjalan |
| Setiap aksi dikirim sebagai dry-run server dulu, termasuk hapus dan eviction | Webhook dan validasi menolak sebelum ada perubahan nyata |
| Permintaan pengubah tidak pernah diulang otomatis setelah body mungkin terkirim. Hasil yang tidak pasti dilaporkan "tidak bisa dipastikan", objeknya dibaca ulang, dan catatan aksi menyimpannya sebagai tidak pasti | Mengulang hapus atau scale bisa menggandakan efek |
| Catatan aksi gagal ditulis → aksi tidak dijalankan | §7.2 butir 7 berlaku untuk setiap aksi |
| Edit Secret boleh: nilainya tetap tersamar di editor sebagai penanda; penanda yang tidak diubah tidak dikirim, jadi nilai lama tetap | Nilai tidak pernah tampil tanpa "Tampilkan", dan tidak bisa tertimpa `••••••` |
| Satu objek per aksi; hapus banyak sekaligus tidak ada di tahap ini | Satu klik salah tidak boleh menghapus banyak objek (§4) |
| Container debug: image bawaan `busybox:1.36`, bisa diganti dan diingat per cluster. Dialog menyebut bahwa container debug tidak bisa dilepas lagi dari pod | Sama dengan `kubectl debug`; registry privat butuh image sendiri |
| Tes lab boleh mengubah lab: hanya namespace `hegi-uji-aksi` yang dibuat dan dihapus tes, dan drain/cordon hanya pada node `k3d-hegilab-agent-1`, yang selalu di-uncordon lagi | Aksi tidak bisa dibuktikan tanpa mengubah sesuatu; cluster nyata tetap tidak tersentuh |

## Global Constraints

- Semua Global Constraints tahap 1 dan 2 tetap berlaku: analyzer nol masalah, `material_ui`, teks Indonesia, tidak pernah menyentuh `~/.kube` atau cluster nyata, tidak pernah menulis kubeconfig pengguna, kubectl hanya dengan kubeconfig lab dan HOME sementara.
- Satu-satunya pemanggil `POST` (selain `SelfSubjectAccessReview`), `PUT`, `PATCH`, dan `DELETE` adalah `KubeClient.mutate`. Ia meminta `AccessGrant` dengan aksi `mutate` atau `destructive` dan target `mutationTarget(...)` yang sama; tanpa itu tidak ada byte yang terkirim.
- Tabel §7.2 ditegakkan di `KubeAccess` saat izin dipakai, bukan di tombol. Izin dari Hati-hati tetap ditolak setelah tingkatnya naik ke Produksi; hanya izin yang mencatat nama yang diketik untuk target itu yang lolos `NeedsTypedName`.
- Dry-run (`dryRun=All`) selalu sebelum permintaan nyata; permintaan nyata hanya setelah dry-run berhasil dan pengguna melihat hasilnya.
- `resourceVersion` atau `uid` selalu dikirim sebagai prasyarat: edit, scale, rollback, dan hapus tidak pernah mengenai objek yang sudah berganti.
- Catatan aksi: waktu, cluster (berkas + nama konteks), server, namespace, jenis, nama, verb, dry-run atau nyata, hasil. Tanpa body, nilai Secret, token, atau isi YAML.
- Isi Secret tidak tampil di editor, diff, catatan, galat, atau papan klip tanpa "Tampilkan" per kunci.
- Mode hanya-baca global dan tingkat Hanya-baca menonaktifkan semua aksi dengan alasan; tombolnya tetap terlihat.
- Terminal SSH, terminal lokal, dan semua yang dibangun di tahap 1–2 tidak berubah perilakunya (tes lama tetap hijau).
- Beban laptop (10 core, RAM 16 GB, dipakai pemilik bekerja): selama tugas cukup jalankan tes berkas yang disentuh. Tes penuh `flutter test --concurrency=4` hanya di akhir tugas yang mengubah kode bersama, dan tidak pernah dua sekaligus. Hanya satu subagen jalan pada satu waktu, termasuk saat tinjauan akhir yang dijalankan bergantian. Tes lab dijalankan per berkas. Sebelum tes penuh atau tes lab, cek `uptime` dan `memory_pressure`: bila beban di atas 8 atau RAM bebas di bawah 20%, tunggu dulu. Setiap proses dan container yang dinyalakan untuk tes dimatikan sesudahnya (`nexus-ssh-test`, port-forward, berkas sementara).

## Review Focus

1. **Objek berubah di server sejak dilihat** (rollout lain, orang lain mengedit, pod diganti dengan nama sama): simpan ditolak dan diff diperbarui; hapus dan scale tidak mengenai objek baru. Tes di Tugas 5, 6, dan 7.
2. **Sambungan putus setelah permintaan terkirim**: tidak diulang, dilaporkan tidak pasti, objek dibaca ulang. Tes di Tugas 2 dan 4.
3. **Tingkat, mode global, atau server tab berubah selagi dialog terbuka atau dry-run berjalan**: permintaan nyata tidak terkirim. Tes di Tugas 1 dan 4.
4. **Secret di editor dan diff**: penanda tidak pernah dikirim sebagai nilai; kunci baru dan nilai yang diganti tetap tersamar di diff dan catatan. Tes di Tugas 5.
5. **Webhook atau validasi menolak, atau server mengirim peringatan**: pesannya tampil utuh sebelum perubahan nyata; header `Warning` ditampilkan. Tes di Tugas 4.

---

### Task 1: Izin untuk aksi pengubah

**Files:**
- Modify: `lib/src/kube/protection.dart`, `lib/src/kube/kube_access.dart`, `lib/src/kube/cluster_settings.dart`, `lib/src/features/kube/cluster_tab.dart`
- Test: `test/kube/protection_test.dart`, `test/kube/kube_access_test.dart`, `test/kube/cluster_settings_test.dart`

**Interfaces:**
- Produces:
  - `NeedsClick({required String message, bool strict = false})` — `strict` untuk aksi destruktif di Hati-hati.
  - `String mutationTarget(String verb, KubeResourceType type, {String? namespace, required String name, String? subresource})` — teks target yang dicatat izin dan dicocokkan `KubeClient.mutate`.
  - `sealed class Confirmation`, `Clicked()`, `TypedName(String text)`; `KubeAccess.request(KubeAction a, {required String target, String? typedName, required Future<Confirmation?> Function(AccessDecision) confirm})`.
  - `AccessGrant.typedName` — null bila tidak diketik; `_ensure` meloloskan `NeedsTypedName` hanya bila `typedName == expected`.
  - `ClusterSettingsRepository.recordFirstSeen(KubeContext ctx)` — mencatat server saat cluster pertama dibuka bila belum ada catatan.

- [ ] **Step 1: Tes gagal** — `decideAccess` untuk `mutate`/`destructive` di ketiga tingkat dan mode global (tabel §7.2, `strict` hanya untuk destructive di Hati-hati). `request` di Produksi: `confirm` mengembalikan `TypedName('api-0')` untuk target `api-0` → izin dengan `typedName`; teks berbeda, spasi di ujung, atau huruf besar berbeda → null. Izin dari Hati-hati lalu tingkat naik ke Produksi → `consume` melempar. Izin ketik nama untuk `api-0` dipakai untuk target `api-1` → melempar. Mode global menyala setelah izin keluar → melempar. Server tab berganti selagi dialog → null. Cluster yang dibuka pertama kali tanpa pengaturan tersimpan → server tercatat; konteks lalu menunjuk server lain → `serverChanged` dan saran ditinjau ulang, tanpa pernah menurunkan tingkat.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi. `shell`, `portForward`, dan `kubectlTerminal` tetap seperti sekarang (tes lama hijau).
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Commit.

### Task 2: Pintu tunggal untuk permintaan pengubah

**Files:**
- Modify: `lib/src/kube/kube_client.dart`, `lib/src/kube/kube_errors.dart`, `test/support/fake_kube_api.dart` (PATCH, PUT, DELETE, POST, dry-run, 409, 422, 429, header `Warning`, putus setelah body diterima)
- Test: `test/kube/kube_mutate_test.dart`

**Interfaces:**
- Consumes: `mutationTarget`, `AccessGrant`.
- Produces:
  - `enum PatchKind { merge, json, strategic }`
  - `class MutationRequest { String method; KubeResourceType type; String? namespace; String name; String? subresource; Object? body; PatchKind? patch; Map<String, String> query; String verb; }` dengan konstruktor `MutationRequest.patch`, `.create`, `.delete({String? uid, String? resourceVersion, String propagation = 'Background'})`, `.evict`.
  - `class MutationResult { Map<String, dynamic>? object; List<String> warnings; bool dryRun; }`
  - `Future<MutationResult> KubeClient.mutate(MutationRequest r, {required AccessGrant grant, required bool dryRun})`
  - `class MutationUncertain implements Exception { KubeFailure failure; }` — body mungkin sudah diterima server.

- [ ] **Step 1: Tes gagal** — tanpa izin, izin untuk target atau aksi lain, atau izin kedaluwarsa → 0 permintaan di fake. `dryRun: true` → `?dryRun=All`. Content-Type per `PatchKind`. 401 sebelum body dibaca → login ulang dan kirim sekali lagi; putus setelah body terkirim → `MutationUncertain`, tidak diulang. 409 → `KubeFailure` konflik dengan pesan "objek sudah berubah"; 422 → daftar `details.causes` (field + pesan); 403 → verb, resource, namespace disebut; 429 → `retryAfter`. Header `Warning` masuk `warnings`. Izin dicek ulang (`recheck`) tepat sebelum header dikirim. Token tidak pernah ada di URL atau pesan. Grep di tes: tidak ada `'POST'`, `'PUT'`, `'PATCH'`, `'DELETE'` di `lib/` di luar `mutate` dan `can`.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi di atas `_send`; `_requestInfo` sudah memetakan verb untuk pesan izin.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Commit.

### Task 3: Catatan aksi lokal

**Files:**
- Create: `lib/src/kube/action_log.dart`, `lib/src/features/kube/action_log_view.dart`
- Modify: `lib/src/features/settings/settings_panel.dart`, `lib/src/kube/kube_providers.dart`
- Test: `test/kube/action_log_test.dart`, `test/kube/action_log_view_test.dart`

**Interfaces:**
- Produces:
  - `enum ActionOutcome { started, succeeded, failed, uncertain, cancelled }`
  - `class ActionRecord { DateTime time; String contextName; String contextFile; String server; String? namespace; String kind; String name; String verb; bool dryRun; ActionOutcome outcome; String? detail; }`
  - `class ActionLog { ActionLog(String path); Future<String> begin(ActionRecord r); Future<void> finish(String id, ActionOutcome o, {String? detail}); Stream<List<ActionRecord>> watch(); }` — JSON per baris di folder data app, mode 0600, diputar di 5 MB, dua berkas.
  - `class ActionLogUnavailable implements Exception`

- [ ] **Step 1: Tes gagal** — `begin` ditulis dan di-`flush` sebelum mengembalikan id; `finish` menambah baris hasil. Berkas dibuat 0600; folder tidak bisa ditulis → `ActionLogUnavailable`. Berkas di atas 5 MB → diputar, paling banyak dua berkas. Baris rusak (app mati di tengah tulis) dilewati saat dibaca. `detail` dipotong 500 karakter dan tidak pernah memuat body atau nilai Secret (tes dengan nilai palsu). Tampilan di Pengaturan: daftar terbaru dulu, saring per cluster dan hasil, aksi yang `started` tanpa hasil tampil "tidak diketahui (app berhenti?)".
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih; render tampilan di kedua tema.
- [ ] **Step 5:** Commit.

### Task 4: Alur aksi dan dialog konfirmasi bertingkat

**Files:**
- Create: `lib/src/kube/action_runner.dart`, `lib/src/features/kube/action_dialog.dart`
- Modify: `lib/src/features/kube/access_dialog.dart`, `lib/src/features/kube/kube_action_button.dart`
- Test: `test/kube/action_runner_test.dart`, `test/kube/action_dialog_test.dart`

**Interfaces:**
- Consumes: `KubeAccess.request`, `KubeClient.mutate`, `KubeClient.can`, `ActionLog`.
- Produces:
  - `class KubeActionSpec { KubeAction action; String verb; KubeResourceType type; String? namespace; String name; String title; String summary; List<String> details; MutationRequest Function() build; String? rbacVerb; String? rbacSubresource; }`
  - `sealed class ActionResult` — `ActionDone(MutationResult)`, `ActionDenied(String reason)`, `ActionCancelled()`, `ActionFailed(KubeFailure)`, `ActionUncertain(KubeFailure)`.
  - `class ActionRunner { ActionRunner(ClusterSession s, KubeAccess a, ActionLog log); Future<String?> deniedReason(KubeActionSpec spec); Future<ActionResult> run(BuildContext c, KubeActionSpec spec); }`
  - `Future<Confirmation?> confirmAction(BuildContext c, AccessDecision d, KubeActionSpec spec, {MutationResult? dryRun})`

- [ ] **Step 1: Tes gagal** — urutan: RBAC (`can` dengan verb dan subresource) → izin → catatan `begin` → dry-run → dialog menampilkan hasil dry-run dan peringatan → permintaan nyata → `finish`. Tanpa izin RBAC → `deniedReason` menyebut verb, resource, dan namespace. Dry-run ditolak (422, webhook) → pesannya tampil, permintaan nyata tidak dikirim, catatan `failed` dengan `dryRun: true`. Hati-hati `mutate` → satu klik; `destructive` → tombol merah bernama aksinya, Enter tidak mengonfirmasi, Esc membatalkan. Produksi → kolom ketik nama; tombol aktif hanya bila teks sama persis; tempel diperbolehkan tetapi tidak diisi otomatis. Mode global menyala atau server berganti selagi dialog terbuka → tidak ada permintaan nyata. Klik ganda → satu permintaan. `MutationUncertain` → `ActionUncertain`, objek dibaca ulang, catatan `uncertain`. Catatan tidak bisa ditulis → aksi tidak dijalankan dengan alasan. Dialog selalu menyebut cluster (dengan tanda Produksi), namespace, jenis, dan nama.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi. `ActionRunner` dibuat satu per `ClusterTab`; aksi yang sedang berjalan membuat tab minta konfirmasi saat ditutup.
- [ ] **Step 4:** Tes → PASS; analyze bersih; render dialog tiga tingkat di kedua tema dan di 800×520.
- [ ] **Step 5:** Commit.

### Task 5: Edit YAML dengan diff

**Files:**
- Create: `lib/src/kube/yaml_edit.dart`, `lib/src/kube/line_diff.dart`, `lib/src/features/kube/yaml_editor.dart`
- Modify: `lib/src/kube/kube_yaml.dart`, `lib/src/features/kube/resource_detail.dart` (tombol "Edit" di tab YAML), `lib/src/features/kube/resource_table.dart` (pintasan `e`)
- Test: `test/kube/yaml_edit_test.dart`, `test/kube/line_diff_test.dart`, `test/kube/yaml_editor_test.dart`

**Interfaces:**
- Consumes: `ActionRunner`, `KubeActionSpec`, `toYaml`, `loadYaml`.
- Produces:
  - `class EditBase { EditBase.fromRaw(Map<String, dynamic> raw); String text; Map<String, dynamic> shown; String resourceVersion; }` — objek mentah tanpa managedFields, anotasi last-applied, dan `status`; nilai Secret diganti penanda `kMaskedValue`.
  - `sealed class EditCheck` — `EditOk(Map<String, dynamic> patch)`, `EditInvalid(String message, int? line)`, `EditForbidden(String field)`, `EditUnchanged()`.
  - `EditCheck checkEdit(EditBase base, String edited)` — JSON merge patch `shown` → hasil edit, ditambah `metadata.resourceVersion`.
  - `List<DiffLine> diffLines(String a, String b)` dengan `class DiffLine { DiffKind kind; String text; int? oldLine; int? newLine; }`.

- [ ] **Step 1: Tes gagal** — YAML tidak sah → baris dan pesan. Mengubah `apiVersion`, `kind`, `metadata.name`, `metadata.namespace`, atau `metadata.uid` → `EditForbidden`. Tanpa perubahan → `EditUnchanged`. Patch hanya memuat yang berubah; kunci yang dihapus → `null`; daftar diganti utuh. Anotasi last-applied dan managedFields tidak ikut patch. Secret: penanda yang tidak diubah tidak ada di patch; nilai baru dikirim apa adanya (base64 diperiksa untuk `data`); diff menampilkan "nilai diubah" tanpa nilainya. Objek jenis `Secret` di grup API lain ikut disamarkan (titipan §12). Server menjawab 409 → editor tetap berisi teks pengguna, diff diperbarui terhadap versi server terbaru dengan keterangan "objek berubah di server". Diff 5.000 baris < 200 ms; isi > 1 MB → edit ditolak dengan alasan. Editor: nomor baris, monospace, Esc dengan perubahan belum tersimpan → tanya dulu.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi; diff Myers baris; dikirim dengan `PatchKind.merge` lewat `ActionRunner` (aksi `mutate`, dialog menampilkan diff).
- [ ] **Step 4:** Tes → PASS; analyze bersih; render editor, diff, dan konflik di kedua tema.
- [ ] **Step 5:** Commit.

### Task 6: Restart, scale, dan rollback workload

**Files:**
- Create: `lib/src/kube/workload_actions.dart`, `lib/src/features/kube/scale_dialog.dart`, `lib/src/features/kube/rollback_dialog.dart`
- Modify: `lib/src/features/kube/resource_detail.dart`
- Test: `test/kube/workload_actions_test.dart`, `test/kube/workload_dialogs_test.dart`

**Interfaces:**
- Consumes: `KubeActionSpec`, `ActionRunner`, `relations.dart` (ReplicaSet milik Deployment lewat uid).
- Produces:
  - `KubeActionSpec restartSpec(KubeResourceType t, Map<String, dynamic> obj, DateTime now)` — Deployment, StatefulSet, DaemonSet; merge patch `spec.template.metadata.annotations["kubectl.kubernetes.io/restartedAt"]`.
  - `KubeActionSpec scaleSpec(KubeResourceType t, Map<String, dynamic> obj, int replicas)` — subresource `scale`, merge patch berisi `spec.replicas` dan `metadata.resourceVersion`; 0 → `destructive`.
  - `List<Revision> revisionsOf(Map<String, dynamic> deployment, List<Map<String, dynamic>> replicaSets)`, `KubeActionSpec rollbackSpec(Map<String, dynamic> deployment, Revision to)` — JSON patch `test` `/metadata/resourceVersion` lalu `replace` `/spec/template` dari ReplicaSet tanpa label `pod-template-hash`; `destructive`.

- [ ] **Step 1: Tes gagal** — restart tidak tersedia untuk Pod, ReplicaSet, Job (alasan tertulis) dan Deployment yang di-pause (alasan). Scale: Deployment, StatefulSet, ReplicaSet, DeploymentConfig; bila ada HPA yang menunjuknya → peringatan bahwa HPA akan mengubahnya lagi; nilai < 0 atau bukan angka ditolak; sama dengan sekarang → tombol nonaktif. Rollback: daftar revisi dari anotasi `deployment.kubernetes.io/revision`, revisi aktif ditandai, dialog menampilkan diff template; Deployment berubah sejak dialog dibuka → 409 dan daftar dimuat ulang. Semua lewat dry-run dan catatan.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi; tombol di panel detail memakai `KubeActionButton` dengan alasan dari `deniedReason`.
- [ ] **Step 4:** Tes → PASS; analyze bersih; render di kedua tema.
- [ ] **Step 5:** Commit.

### Task 7: Hapus objek

**Files:**
- Create: `lib/src/kube/delete_action.dart`
- Modify: `lib/src/features/kube/resource_detail.dart`, `lib/src/features/kube/resource_table.dart` (Ctrl+D), `lib/src/features/kube/cluster_view.dart`
- Test: `test/kube/delete_action_test.dart`

**Interfaces:**
- Consumes: `MutationRequest.delete`, `ActionRunner`.
- Produces: `KubeActionSpec deleteSpec(KubeResourceType t, Map<String, dynamic> obj, {List<String> consequences = const []})` — selalu `destructive`, prasyarat `uid` dan `resourceVersion`, `propagationPolicy=Background`.

- [ ] **Step 1: Tes gagal** — semua tipe yang mendukung `delete` (dari discovery) punya tombol; yang tidak → tidak ada tombol. Pod yang dimiliki ReplicaSet/StatefulSet/Job → keterangan "akan dibuat ulang oleh …"; Namespace → keterangan bahwa semua isinya ikut terhapus, dan yang diketik di Produksi adalah nama namespace; PV/PVC → keterangan data. Objek dengan nama sama tetapi uid lain di server → 409 prasyarat, tidak terhapus. Finalizer → objek tampil "sedang dihapus" dengan finalizer yang ditunggu, tanpa tombol paksa. Ctrl+D hanya membuka dialog; Enter tidak mengonfirmasi. Setelah terhapus, panel detail menampilkan "sudah dihapus" seperti tahap 1.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih; render di kedua tema.
- [ ] **Step 5:** Commit.

### Task 8: Node: taint, cordon, dan drain

**Files:**
- Create: `lib/src/kube/drain.dart`, `lib/src/features/kube/drain_view.dart`
- Modify: `lib/src/kube/overview.dart`, `lib/src/features/kube/resource_summary.dart` (taint), `lib/src/features/kube/resource_detail.dart`, `lib/src/features/kube/cluster_dock.dart` (kemajuan drain di dock)
- Test: `test/kube/drain_test.dart`, `test/kube/drain_view_test.dart`

**Interfaces:**
- Consumes: `MutationRequest.patch`, `MutationRequest.evict`, `ActionRunner`, `ResourceStore` pod.
- Produces:
  - `KubeActionSpec cordonSpec(Map<String, dynamic> node, {required bool on})` — merge patch `spec.unschedulable`; `mutate`.
  - `class DrainPlan { List<PodRef> evict; List<PodRef> skippedDaemonSet; List<PodRef> skippedMirror; List<PodRef> blockedUnmanaged; List<PodRef> withEmptyDir; }`, `DrainPlan planDrain(String node, List<Map<String, dynamic>> pods)`
  - `class DrainRun extends ChangeNotifier { DrainRun(ActionRunner r, DrainPlan p, {required bool includeUnmanaged, required bool allowEmptyDir}); Future<void> start(); void cancel(); Map<PodRef, PodDrainState> states; }` — satu izin `destructive` untuk node itu dipakai sebagai sewa untuk semua eviction.

- [ ] **Step 1: Tes gagal** — taint tampil di ringkasan dan detail node. Rencana drain: pod DaemonSet dan mirror dilewati, pod tanpa pengendali memblokir kecuali dicentang, pod dengan `emptyDir` disebut kehilangan data dan butuh centang. Drain = cordon dulu, lalu eviction (`policy/v1`) per pod dengan dry-run; 429 karena PDB → ditunggu dengan jeda 5 dtk dan disebut PDB-nya; batas 10 menit lalu berhenti dengan daftar sisa; tidak pernah hapus paksa. Batal → eviction yang belum dikirim tidak dikirim, node tetap cordon dengan keterangan dan tombol uncordon. Tiap eviction tercatat. Tingkat berubah ke Hanya-baca di tengah drain → berhenti.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih; render rencana, kemajuan, dan hasil di kedua tema.
- [ ] **Step 5:** Commit.

### Task 9: CronJob dan Job

**Files:**
- Create: `lib/src/kube/cronjob_actions.dart`
- Modify: `lib/src/features/kube/resource_detail.dart`
- Test: `test/kube/cronjob_actions_test.dart`

**Interfaces:**
- Produces:
  - `KubeActionSpec suspendSpec(Map<String, dynamic> cronJob, {required bool suspend})` — merge patch `spec.suspend`; `mutate`.
  - `KubeActionSpec runNowSpec(Map<String, dynamic> cronJob, String suffix)` — create Job `<cronjob>-manual-<suffix>` (nama dipotong ke 63 karakter) dari `spec.jobTemplate`, anotasi `cronjob.kubernetes.io/instantiate: manual`, `ownerReferences` ke CronJob; `mutate`.

- [ ] **Step 1: Tes gagal** — suspend/resume menampilkan keadaan sekarang dan jadwal berikutnya; Job dari CronJob memakai label dan template persis, nama unik, owner benar; izin RBAC `create jobs` diperiksa di namespace itu; Job yang terbentuk langsung bisa dibuka log-nya dari pemberitahuan.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Commit.

### Task 10: Container debug ephemeral

**Files:**
- Create: `lib/src/kube/debug_container.dart`, `lib/src/features/kube/debug_dialog.dart`
- Modify: `lib/src/kube/kube_client.dart` (`openAttach`), `lib/src/kube/exec_session.dart`, `lib/src/features/kube/exec_launcher.dart` (tawaran saat `noShell`), `lib/src/kube/cluster_settings.dart` (image debug per cluster)
- Test: `test/kube/debug_container_test.dart`, `test/kube/debug_dialog_test.dart`

**Interfaces:**
- Consumes: `ActionRunner`, `ExecSession`, `KubeAccess`.
- Produces:
  - `KubeActionSpec debugSpec(Map<String, dynamic> pod, {required String image, String? targetContainer, required String name})` — strategic merge patch ke subresource `ephemeralcontainers`; `mutate`, yang diketik di Produksi nama pod.
  - `Future<KubeChannel> KubeClient.openAttach({required String namespace, required String pod, required String container, required AccessGrant grant})` — WebSocket seperti `openExec`, aksi `shell`.

- [ ] **Step 1: Tes gagal** — tawaran muncul saat `noShell` dan sebagai tombol di detail pod; dialog: image (bawaan `busybox:1.36`, diingat per cluster), container sasaran untuk berbagi proses, keterangan bahwa container debug tetap ada di pod sampai pod dihapus. RBAC `patch pods/ephemeralcontainers` dan `create`/`get pods/attach`. Setelah patch, menunggu container `running` (batas 2 menit, image gagal ditarik → pesan dari status), lalu attach di dock dengan tanda debug. Dua izin terpisah: aksi pengubah untuk patch, shell untuk attach (Produksi: ketik nama, lalu satu klik). Server tanpa ephemeral containers → nonaktif dengan alasan.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih; render di kedua tema.
- [ ] **Step 5:** Commit.

### Task 11: Integrasi lab dan visual

**Files:**
- Create: `test/kube/lab_actions_test.dart`
- Modify: `test/support/kube_lab.dart` (namespace `hegi-uji-aksi`, pembersihan), `testlab/k8s/seed/50-rbac.yaml` (izin `limited` tetap tanpa aksi), `test/visual/render_screens.dart`

**Interfaces:**
- Consumes: `kubeLabSkipReason`, `labKubectl`, semua aksi di atas.

- [ ] **Step 1: Tes integrasi** (hanya di `hegi-uji-aksi` dan node `k3d-hegilab-agent-1`; namespace dibuat dan dihapus tes, node selalu di-uncordon di `tearDown`) — edit Deployment lewat merge patch, 409 saat diubah di antaranya; restart memicu rollout baru; scale 3 → 1 → 0 → 2; rollback ke revisi 1; hapus Pod dengan prasyarat uid; drain node agent dengan PDB yang menahan satu pod lalu dilepas; suspend dan jalankan Job dari CronJob; container debug di image `pause`, lalu attach dan `echo`. Ketiganya juga lewat `via-bastion`. Pengguna `limited` → semua tombol nonaktif dengan alasan, dan server sendiri menolak (403). Dry-run tidak meninggalkan jejak di server. Catatan aksi memuat semua aksi itu dan tidak memuat nilai Secret.
- [ ] **Step 2:** Semua tes lab → PASS; lab mati → dilewati dengan alasan.
- [ ] **Step 3:** Render semua layar baru di kedua tema dan 800×520, lihat, perbaiki.
- [ ] **Step 4:** `flutter analyze` bersih; `flutter test` penuh → PASS.
- [ ] **Step 5:** Commit.

### Task 12: Dokumentasi dan pemeriksaan akhir

**Files:**
- Modify: `README.md`, `testlab/README.md`, spec (§8 status tahap 3, keputusan tahap 3, §11 batas baru, §12 titipan yang sudah selesai dicoret dan yang baru)

- [ ] **Step 1:** Dokumentasi sesuai kode: aksi yang ada, konfirmasi per tingkat, catatan aksi dan letaknya, batas (tanpa hapus paksa, satu objek per aksi, container debug tidak bisa dilepas).
- [ ] **Step 2:** Tinjauan akhir seluruh perubahan tahap 3 dalam beberapa bagian, satu gelombang perbaikan, tes penuh termasuk lab.
- [ ] **Step 3:** Pemeriksaan rahasia dan data pribadi di setiap commit; minta izin pemilik sebelum push atau merge.
