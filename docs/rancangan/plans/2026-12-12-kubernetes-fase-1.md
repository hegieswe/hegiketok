# Kubernetes Tahap 1 (Fondasi & Jelajah, hanya-baca) — Rencana Implementasi

> Dikerjakan tugas demi tugas; tiap langkah memakai kotak centang (`- [ ]`).

**Goal:** HegiKetok bisa membuka cluster dari kubeconfig pengguna (langsung, lewat proxy, atau lewat bastion SSH), lalu menjelajah semua resource — termasuk CRD dan tipe OpenShift — secara langsung (live), cepat di cluster besar, dengan pengaman produksi yang sudah aktif.

**Architecture:** Klien Kubernetes native di `lib/src/kube/` (dart:io `HttpClient` dengan `connectionFactory` sendiri yang membuat koneksi TCP — langsung, HTTP CONNECT, SOCKS5, atau kanal SSH — lalu membungkusnya dengan `SecureSocket` yang diverifikasi terhadap nama host asli). Di atasnya: `ResourceStore` (LIST bertahap + WATCH) per tipe/namespace, dan UI `features/kube/` yang mengikuti pola `WorkspaceTab`, `AppTheme`, dan komponen `theme/ui.dart` yang sudah ada.

**Tech Stack:** Flutter/Dart, `material_ui`, Riverpod 3, `dartssh2` (terowongan), paket `yaml` (^3.1.4, parsing kubeconfig), `shared_preferences` (pengaturan cluster).

**Spec:** `docs/rancangan/specs/2026-12-12-kubernetes-dashboard-design.md` (baca §4 anti-tujuan, §7.1, §7.2, §7.3, §7.5, §10 sebelum mulai).

## Global Constraints

- `flutter analyze` harus "No issues found!" di akhir setiap tugas. Impor UI selalu `package:material_ui/material_ui.dart`, jangan `package:flutter/material.dart`.
- **Tidak ada kode, tes, atau perintah yang membaca `~/.kube`** selama pembangunan. Perintah kubectl/k3d hanya dengan `KUBECONFIG=testlab/kube/config` (atau berkas lain di `testlab/kube/`).
- App tidak pernah menulis ke berkas kubeconfig mana pun; tidak menyalin token/sertifikat ke penyimpanannya; token plugin `exec` hanya di memori.
- Tanpa koneksi jaringan ke cluster sebelum pengguna membuka cluster itu.
- Isi Secret tidak didekode/ditampilkan sampai pengguna menekan "Tampilkan" per kunci; tidak pernah ditulis ke log aplikasi (`debugPrint`/`print`).
- Teks UI berbahasa Indonesia, mengikuti nada app (lihat `lib/src/ssh/ssh_errors.dart`).
- Tingkat perlindungan & tabel akses persis seperti spec §7.2 (termasuk tabel "Akses interaktif").
- Kata kunci saran Produksi: `prod`, `prd`, `production`, `live` (tidak peka huruf besar, dicocokkan sebagai kata/segmen pada nama konteks, nama cluster, dan host server).
- Paginasi LIST: `limit=500`. Target performa: 20.000 pod tampil < 3 dtk di server tiruan; UI tetap merespons selama memuat.
- Jangan `dart format` berkas lama yang hanya diubah sedikit; format hanya berkas baru.
- Commit hanya bila pemilik meminta; langkah "Commit" di rencana ini = siapkan perubahan (`git add`), commit dijalankan setelah pemilik setuju.

## Review Focus

1. **Token plugin `exec` kedaluwarsa di tengah watch** (sesi berjam-jam, OIDC/EKS): harapan — watch tersambung ulang diam-diam dengan token baru, bukan galat permanen. Tes di Tugas 3 & 6.
2. **Kubeconfig dengan path relatif & berkas yang hilang/rusak** (mis. `certificate-authority: ../ca.crt`, satu berkas `KUBECONFIG` tidak ada): harapan — path relatif terhadap berkas kubeconfig-nya; berkas rusak tidak menjatuhkan daftar konteks lain, hanya ditandai. Tes di Tugas 2.
3. **Pengguna tanpa izin list namespace / list tipe tertentu** (umum di OpenShift & prod): harapan — tidak ada layar "Access Denied" kosong; namespace terdeteksi dari Projects/konteks, tipe tanpa izin tampil nonaktif dengan alasan. Tes di Tugas 8 & 12.
4. **Koneksi putus/lambat saat LIST besar** (respons terpotong, server lambat): harapan — tidak membeku; galat jelas + tombol coba lagi; data yang sudah tampil tetap. Tes di Tugas 6.
5. **Nama host di sertifikat tidak cocok saat lewat bastion/proxy**: harapan — verifikasi TLS memakai host asli (atau `tls-server-name`), bukan 127.0.0.1; sertifikat salah ditolak dengan pesan jelas, tidak pernah diterima diam-diam. Tes di Tugas 4.

---

### Task 1: Lab Kubernetes lokal (k3d) yang terisolasi

**Files:**
- Create: `testlab/k8s/cluster.sh`, `testlab/k8s/seed/*.yaml`, `testlab/k8s/README.md`
- Modify: `testlab/lab.sh` (perintah `k8s-up`, `k8s-status`, `k8s-down`), `.gitignore` (`testlab/kube/`)

**Interfaces:**
- Produces: `testlab/kube/config` (konteks `k3d-hegilab`, server `https://127.0.0.1:6550`), `testlab/kube/limited.config` (ServiceAccount `viewer-team-a`: hanya `view` di namespace `team-a`, tanpa izin list namespace), `testlab/kube/via-bastion.config` (server `https://k3d-hegilab-server-0:6443`, hanya terjangkau dari container `lab-bastion`).

- [ ] **Step 1:** `cluster.sh up` membuat cluster `k3d cluster create hegilab --api-port 127.0.0.1:6550 --servers 1 --agents 2 --kubeconfig-update-default=false --kubeconfig-switch-context=false --k3s-arg "--tls-san=k3d-hegilab-server-0@server:*" --k3s-arg "--kubelet-arg=max-pods=250@all"` lalu menulis kubeconfig hanya ke `testlab/kube/config` (`k3d kubeconfig get hegilab > testlab/kube/config`, chmod 600). Skrip **berhenti** bila server kubeconfig hasilnya bukan `127.0.0.1`/`localhost`, dan tidak pernah memanggil kubectl tanpa `--kubeconfig testlab/kube/config`. Sambungkan container `lab-bastion` ke jaringan `k3d-hegilab` (`docker network connect`).
- [ ] **Step 2:** Seed (`seed/*.yaml`, diterapkan berurutan): namespace `shop`, `team-a`, `team-b`, `batch`, `load`; di `shop`: deployment `api` (3 replika nginx, sehat), `web` + Service + Ingress, `worker` dengan image tak ada (ImagePullBackOff), `crasher` (busybox `exit 1` → CrashLoopBackOff), `hungry` (limit memori 8Mi + alokasi besar → OOMKilled), `pending` (request CPU 64 → Pending), ConfigMap, Secret `db-credentials` (dua kunci), PVC, HPA; di `batch`: Job selesai, Job gagal, CronJob tiap menit; StatefulSet & DaemonSet; CRD `backups.lab.hegiketok.dev` + 2 objek; di `load`: deployment `pause` 500 replika `registry.k8s.io/pause:3.9`; RBAC: ServiceAccount `viewer-team-a` + RoleBinding `view` di `team-a`; token SA dibuat (`kubectl create token --duration=8760h`) ke `limited.config`. metrics-server bawaan k3s dibiarkan aktif.
- [ ] **Step 3:** `lab.sh k8s-status` mencetak versi server, jumlah node siap, jumlah pod per namespace, dan uji `limited.config` (boleh list pods `team-a`, ditolak list namespaces) serta `via-bastion.config` lewat `ssh -L` ke bastion.
- [ ] **Step 4:** Verifikasi: `./testlab/lab.sh k8s-up && ./testlab/lab.sh k8s-status` → server versi tampil, 3 node Ready, `load` 500 pod Running, `shop/crasher` CrashLoopBackOff, `limited` → list pods OK & list namespaces Forbidden, `via-bastion` → versi tampil. `git check-ignore testlab/kube/config` → diabaikan.
- [ ] **Step 5:** Siapkan commit (`git add testlab .gitignore`).

### Task 2: Kubeconfig — penemuan dan parsing

**Files:**
- Create: `lib/src/kube/kubeconfig.dart`
- Modify: `pubspec.yaml` (dependensi langsung `yaml: ^3.1.4`)
- Test: `test/kube/kubeconfig_test.dart` (fixture YAML di dalam tes; berkas sementara di `Directory.systemTemp`)

**Interfaces:**
- Produces:
  - `class KubeCluster { String name; Uri server; String? caData; String? caFile; bool insecureSkipTlsVerify; String? tlsServerName; Uri? proxyUrl; }`
  - `class KubeExecConfig { String command; List<String> args; Map<String,String> env; String apiVersion; String interactiveMode; }`
  - `class KubeUser { String name; String? token; String? tokenFile; String? clientCertData; String? clientCertFile; String? clientKeyData; String? clientKeyFile; KubeExecConfig? exec; String? authProviderName; String? username; String? password; }`
  - `class KubeContext { String sourcePath; String name; KubeCluster cluster; KubeUser user; String? namespace; String get key => '$sourcePath#$name'; }`
  - `class KubeconfigLoad { List<KubeContext> contexts; String? currentContext; List<KubeconfigProblem> problems; }`, `class KubeconfigProblem { String path; String message; }`
  - `KubeconfigLoad parseKubeconfig(String yamlText, {required String sourcePath})`
  - `Future<KubeconfigLoad> loadKubeconfigs({required String home, String? kubeconfigEnv, List<String> extraFiles = const []})`
  - `List<String> kubeconfigPaths({required String home, String? kubeconfigEnv, List<String> extraFiles})` — urutan: isi `KUBECONFIG` (dipisah `:`) atau `~/.kube/config` bila kosong, lalu `extraFiles`; tanpa duplikat.

- [ ] **Step 1: Tes gagal** — `parseKubeconfig` atas fixture dua konteks: server, `certificate-authority-data`, token, `namespace`; konteks yang `cluster`/`user`-nya tak ada → masuk `problems`, konteks lain tetap. Path relatif (`certificate-authority: ca.crt`, `client-certificate: ../certs/c.crt`, `tokenFile`) diselesaikan terhadap folder `sourcePath`; `~` diperluas dengan `home`. `exec` (apiVersion `client.authentication.k8s.io/v1` dan `v1beta1`, args, env sebagai daftar `name/value`). `auth-provider` lama → `authProviderName` terisi. `proxy-url` & `tls-server-name` terbaca. YAML rusak → `KubeconfigLoad` kosong + satu problem berisi path, tanpa exception. `loadKubeconfigs` dengan `KUBECONFIG=a:b:hilang` → konteks a dan b, problem untuk `hilang`; nama konteks sama dari dua berkas → dua `KubeContext` dengan `key` berbeda.
- [ ] **Step 2:** `flutter test test/kube/kubeconfig_test.dart` → FAIL (berkas belum ada).
- [ ] **Step 3:** Implementasi dengan `loadYaml`; konversi `YamlMap`→`Map<String,dynamic>`; jangan pernah menulis berkas.
- [ ] **Step 4:** Tes → PASS; `flutter analyze` bersih.
- [ ] **Step 5:** Siapkan commit.

### Task 3: Environment shell login & kredensial plugin `exec`

**Files:**
- Create: `lib/src/kube/shell_env.dart`, `lib/src/kube/kube_credentials.dart`
- Test: `test/kube/kube_credentials_test.dart`

**Interfaces:**
- Consumes: `KubeUser`, `KubeExecConfig` (Tugas 2).
- Produces:
  - `Future<Map<String,String>> loginShellEnvironment({String? shell, Duration timeout = const Duration(seconds: 5)})` — sekali per proses (memo); jalankan `$SHELL -l -i -c 'env -0'`, gagal/timeout → `Platform.environment`.
  - `typedef ProcessRunner = Future<ProcessResult> Function(String exe, List<String> args, {Map<String,String>? environment});`
  - `class KubeCredential { String? token; String? clientCertPem; String? clientKeyPem; DateTime? expiresAt; }`
  - `class KubeCredentialProvider { KubeCredentialProvider(KubeUser user, {ProcessRunner? run, Future<Map<String,String>> Function()? env, DateTime Function()? now}); Future<KubeCredential> get(); void invalidate(); }`
  - `class KubeAuthException implements Exception { String message; String? hint; }`

- [ ] **Step 1: Tes gagal** — token statis & `tokenFile` (dibaca tiap `get`, karena bisa dirotasi); `exec` dengan runner palsu: argumen & env (env kubeconfig di atas env shell, plus `KUBERNETES_EXEC_INFO` berisi `{"apiVersion":...,"kind":"ExecCredential","spec":{"interactive":false}}`); hasil di-cache sampai `expiresAt` dikurangi 30 dtk (pakai `now` palsu); `invalidate()` memaksa eksekusi ulang; status berisi sertifikat klien → `clientCertPem/KeyPem`; exit≠0 → `KubeAuthException` berisi stderr ringkas (maks 400 karakter) dan petunjuk ("perintah `aws` tidak ditemukan di PATH shell login" bila stderr/exit 127); `authProviderName` → `KubeAuthException` yang menyarankan beralih ke plugin `exec`; dua `get()` bersamaan → satu eksekusi saja.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi. Plugin dijalankan tanpa TTY (`interactiveMode: Always` → galat jelas "butuh login interaktif; jalankan sekali di terminal").
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Siapkan commit.

### Task 4: Transport — TLS, proxy, dan terowongan SSH

**Files:**
- Create: `lib/src/kube/kube_transport.dart`, `lib/src/kube/socks5.dart`
- Test: `test/kube/kube_transport_test.dart` (server TLS lokal dengan sertifikat uji yang dibuat sekali di `setUpAll` via `openssl` ke folder sementara; tes dilewati dengan alasan jelas bila `openssl` tak ada)

**Interfaces:**
- Consumes: `KubeCluster`, `KubeCredential`.
- Produces:
  - `typedef RawDialer = Future<Socket> Function(String host, int port);`
  - `RawDialer directDialer()`, `RawDialer httpConnectDialer(Uri proxy)`, `RawDialer socks5Dialer(Uri proxy)`
  - `Future<RawDialer> sshTunnelDialer(SshConnection conn)` — tiap dial membuka `conn.client.forwardLocal(host, port)` dan menjembatani ke `Socket` lewat `ServerSocket` loopback sekali-pakai (pola `lib/src/ssh/port_forward.dart`).
  - `class KubeTransport { KubeTransport({required KubeCluster cluster, required RawDialer dial, KubeCredential? credential, Map<String,String> environment}); HttpClient get httpClient; String get verifyHost; void close(); }` — `connectionFactory` = `dial` lalu `SecureSocket.secure(socket, host: verifyHost, context: ctx, onBadCertificate: insecure ? (_) => true : null)`; `findProxy` selalu `DIRECT` (proxy ditangani dialer). `verifyHost` = `tlsServerName ?? cluster.server.host`. Server berskema `http://` (hanya dipakai `FakeKubeApi` di tes) → socket mentah tanpa TLS.
  - `RawDialer dialerFor(KubeCluster cluster, Map<String,String> env)` — `proxyUrl` (http/https/socks5) atau `HTTPS_PROXY`/`https_proxy` dengan `NO_PROXY`, selain itu langsung.

- [ ] **Step 1: Tes gagal** — CA kustom: server bersertifikat CA uji untuk `api.lab.test` → sukses saat `tlsServerName: api.lab.test` dan dial ke 127.0.0.1; tanpa `tlsServerName` (host 127.0.0.1) → `HandshakeException`; `insecureSkipTlsVerify` → sukses. Sertifikat klien (mTLS) dikirim (server memeriksa `request.certificate`). HTTP CONNECT: proxy uji lokal menerima `CONNECT api.lab.test:443` lalu meneruskan; SOCKS5: server SOCKS uji (dengan resolve nama di sisi proxy, ATYP domain) → sukses; `NO_PROXY=.lab.test` → langsung. `dialerFor` memilih dialer sesuai tabel kasus.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi; SOCKS5 tanpa auth + user/pass (RFC 1929) bila ada di URL.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Siapkan commit.

### Task 5: KubeClient — permintaan, discovery, galat

**Files:**
- Create: `lib/src/kube/kube_client.dart`, `lib/src/kube/kube_errors.dart`, `test/support/fake_kube_api.dart`
- Test: `test/kube/kube_client_test.dart`, `test/kube/kube_errors_test.dart`

**Interfaces:**
- Consumes: `KubeTransport`, `KubeCredentialProvider`.
- Produces:
  - `class KubeClient { KubeClient({required KubeContext context, required KubeTransport transport, required KubeCredentialProvider credentials}); Future<Map<String,dynamic>> getJson(String path, {Map<String,String>? query}); Future<KubeVersion> version(); Future<KubeDiscovery> discover(); Future<bool> can(String verb, KubeResourceType type, {String? namespace, String? name}); void close(); }` — setiap permintaan menambah `Authorization: Bearer` bila ada token; 401 → `credentials.invalidate()` lalu ulang sekali.
  - `class KubeResourceType { String group; String version; String kind; String plural; bool namespaced; List<String> verbs; String get apiPath; }` (apiPath `/api/v1` atau `/apis/<group>/<version>`)
  - `class KubeDiscovery { List<KubeResourceType> types; bool get isOpenShift; KubeResourceType? byPlural(String group, String plural); }` — dari `/api/v1` + `/apis` (aggregated discovery `application/json;g=apidiscovery.k8s.io;v=v2` bila didukung, jatuh ke per-group); subresource (`pods/log`) dibuang.
  - `class KubeVersion { String gitVersion; int major; int minor; }`
  - `class KubeFailure implements Exception { KubeFailureKind kind; String message; String? hint; int? status; }`, `enum KubeFailureKind { unreachable, tls, auth, forbidden, notFound, conflict, gone, tooOld, server, other }`, `KubeFailure describeKubeError(Object error, {KubeContext? context})`
  - `test/support/fake_kube_api.dart`: `class FakeKubeApi { static Future<FakeKubeApi> start(); Uri get url; void addObjects(KubeResourceType type, List<Map<String,dynamic>> objects); void emit(String type, Map<String,dynamic> obj); int requestCount(String pathPrefix); bool truncateNextList; bool expireResourceVersion; Duration latency; Future<void> close(); }` — HttpServer HTTP biasa (tanpa TLS; tes memakai dialer langsung ke http), mendukung LIST ber-`limit/continue`, WATCH (chunked, BOOKMARK tiap 2 dtk), 410 saat `expireResourceVersion`, discovery tetap.

- [ ] **Step 1: Tes gagal** — `version()` & `discover()` terhadap `FakeKubeApi` (termasuk grup `route.openshift.io` → `isOpenShift`); 401 sekali lalu sukses setelah `invalidate` (token palsu berganti); `can()` mengirim `SelfSubjectAccessReview` dan membaca `status.allowed`. `describeKubeError`: `SocketException` → unreachable ("API server <host> tidak terjangkau"); `HandshakeException` → tls (sebut host yang diverifikasi); 401 → auth; 403 (body Status `reason: Forbidden`) → forbidden dengan verb/resource/namespace dari `details`; 410 → gone; 404 → notFound; `KubeAuthException` → auth dengan hint aslinya.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi; respons JSON di-decode di isolate (`Isolate.run`) bila body > 256 KB.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Siapkan commit.

### Task 6: LIST bertahap, WATCH, dan ResourceStore

**Files:**
- Create: `lib/src/kube/resource_store.dart`
- Modify: `lib/src/kube/kube_client.dart` (tambah `listPages`, `watch`)
- Test: `test/kube/resource_store_test.dart`

**Interfaces:**
- Consumes: `KubeClient`, `KubeResourceType`, `FakeKubeApi`.
- Produces:
  - `Stream<KubeListPage> KubeClient.listPages(KubeResourceType type, {String? namespace, int limit = 500, String? labelSelector, String? fieldSelector})`; `class KubeListPage { List<Map<String,dynamic>> items; String resourceVersion; bool last; }`
  - `Stream<KubeWatchEvent> KubeClient.watch(KubeResourceType type, {String? namespace, required String resourceVersion, String? fieldSelector})`; `class KubeWatchEvent { KubeWatchType type; Map<String,dynamic> object; }`, `enum KubeWatchType { added, modified, deleted, bookmark, error }`
  - `class ResourceStore extends ChangeNotifier { ResourceStore(KubeClient client, KubeResourceType type, {Set<String> namespaces = const {}}); List<Map<String,dynamic>> get items; bool get loading; bool get complete; KubeFailure? get failure; Future<void> start(); Future<void> retry(); void pause(); void resume(); @override void dispose(); }` — `namespaces` kosong = semua; lebih dari satu namespace = satu LIST+WATCH per namespace; kunci objek `namespace/name`.

- [ ] **Step 1: Tes gagal** — 20.000 pod di fake: `items.length` naik bertahap (listener dipanggil sebelum halaman terakhir), selesai < 3 dtk, `requestCount('/api/v1/pods')` = 40 LIST + 1 WATCH; event watch ADDED/MODIFIED/DELETED mengubah `items`; BOOKMARK memperbarui resourceVersion tanpa notifikasi; 410 → LIST ulang otomatis tanpa `failure`; watch putus (server menutup) → sambung ulang dengan backoff (maks 30 dtk) memakai resourceVersion terakhir; respons LIST terpotong → `failure` terisi, `items` yang sudah ada tetap, `retry()` memulihkan; token berganti di tengah (401 pada watch) → watch lanjut setelah invalidate; `dispose()` menutup semua stream (fake: koneksi watch aktif = 0); `pause()` menghentikan watch, `resume()` LIST ulang.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi; pembaruan ke listener dikelompokkan (maks satu `notifyListeners` per frame/50 ms).
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Siapkan commit.

### Task 7: Pengaturan cluster, tingkat perlindungan, dan tabel akses

**Files:**
- Create: `lib/src/kube/cluster_settings.dart`, `lib/src/kube/protection.dart`
- Test: `test/kube/protection_test.dart`, `test/kube/cluster_settings_test.dart`

**Interfaces:**
- Produces:
  - `enum ProtectionLevel { readOnly, careful, production }`
  - `enum KubeAction { viewLogs, portForward, shell, kubectlTerminal, mutate, destructive }`
  - `sealed class AccessDecision` dengan `Allowed`, `NeedsClick({String message})`, `NeedsTypedName({String expected})`, `Denied({String reason})`
  - `AccessDecision decideAccess(ProtectionLevel level, KubeAction action, {required bool globalReadOnly, String? targetName})` — persis tabel spec §7.2 + baris Hati-hati: `mutate` → `NeedsClick`, `destructive` → `NeedsClick` dengan pesan tegas; Produksi: `mutate`/`destructive` → `NeedsTypedName(targetName)`; `globalReadOnly` = perilaku Hanya-baca.
  - `bool looksLikeProduction(KubeContext ctx)` — kata kunci Global Constraints, dicocokkan per segmen (dipisah `-`, `_`, `.`, `/`, `:`), jadi `productivity` tidak cocok, `acme-onprem-prod` cocok.
  - `class ClusterSettings { String contextKey; ProtectionLevel protection; String? sshHostId; String? apiServerViaBastion; bool protectionConfirmed; }`
  - `class ClusterSettingsRepository { ClusterSettingsRepository(SharedPreferences prefs); ClusterSettings forContext(KubeContext ctx); Future<void> save(ClusterSettings s); List<String> extraKubeconfigFiles(); Future<void> setExtraKubeconfigFiles(List<String> paths); bool get globalReadOnly; Future<void> setGlobalReadOnly(bool v); }` — bawaan untuk konteks baru: `careful`, atau `production` bila `looksLikeProduction` (dengan `protectionConfirmed: false`).
  - Riverpod: `clusterSettingsProvider`, `globalReadOnlyProvider` (di `lib/src/kube/kube_providers.dart`, dibuat di tugas ini).

- [ ] **Step 1: Tes gagal** — seluruh tabel spec §7.2 sebagai tes tabel (3 tingkat × 6 aksi + global read-only); `looksLikeProduction` untuk `acme-onprem-prod`, `prd-cluster`, `api.live.example.com`, `production`, negatif: `productivity`, `staging`, `k3d-hegilab`; repository: simpan/muat bolak-balik, konteks berbeda berkas dengan nama sama tidak saling timpa.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Siapkan commit.

### Task 8: Sesi cluster — koneksi & deteksi namespace

**Files:**
- Create: `lib/src/kube/cluster_session.dart`
- Test: `test/kube/cluster_session_test.dart`

**Interfaces:**
- Consumes: Tugas 2–7; `buildHostCredentials`, `connectSsh` (`lib/src/data/host_credentials.dart`, `lib/src/ssh/ssh_connector.dart`).
- Produces:
  - `class ClusterSession extends ChangeNotifier { ClusterSession(KubeContext ctx, ClusterSettings settings, {required Future<SshConnection> Function(String hostId) openSsh}); final ConnectionProgress progress; KubeClient? get client; KubeDiscovery? get discovery; KubeVersion? get version; List<String> get namespaces; bool get namespacesFromFallback; KubeFailure? get failure; Future<void> connect(); ResourceStore store(KubeResourceType type, Set<String> namespaces); void dispose(); }` — `progress` memakai langkah yang sama dengan SSH (`HandshakeStepper`): "Terowongan SSH lewat <host>" (bila ada), "Kredensial", "Menghubungi API server", "Membaca jenis resource". Store di-cache per (tipe, namespaces) dan dibuang saat sesi dibuang.
  - Deteksi namespace: list `namespaces` → bila 403 dan OpenShift, list `projects.project.openshift.io` → bila tetap 403, `[ctx.namespace ?? 'default']` + `namespacesFromFallback = true`.

- [ ] **Step 1: Tes gagal** — dengan `FakeKubeApi`: connect sukses mengisi version/discovery/namespaces; 403 namespaces + OpenShift → dari projects; 403 keduanya → fallback ke namespace konteks; jalur SSH memakai `openSsh` palsu yang mencatat host id, dan dial ke host:port API server (atau `apiServerViaBastion` bila diisi); kegagalan di langkah mana pun → `failure` + langkah ditandai gagal; tidak ada permintaan jaringan sebelum `connect()`.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Siapkan commit.

### Task 9: Katalog tipe & kolom tabel

**Files:**
- Create: `lib/src/kube/resource_catalog.dart`, `lib/src/kube/resource_columns.dart`
- Test: `test/kube/resource_catalog_test.dart`, `test/kube/resource_columns_test.dart`

**Interfaces:**
- Consumes: `KubeDiscovery`, `KubeResourceType`.
- Produces:
  - `class NavSection { String title; List<NavEntry> entries; }`, `class NavEntry { KubeResourceType type; String label; }`
  - `List<NavSection> buildNavigation(KubeDiscovery d)` — bagian persis spec §7.3 (Workloads, Jaringan, Konfigurasi, Penyimpanan, Cluster, Akses, Custom Resources, OpenShift bila `isOpenShift`: Routes, DeploymentConfigs, Projects, BuildConfigs bila ada). Tipe yang tak ada di discovery dilewati; CRD dikelompokkan per grup.
  - `enum RowSeverity { ok, warning, error, neutral }`
  - `class ResourceColumn { String title; double width; String Function(Map<String,dynamic>) cell; }`, `List<ResourceColumn> columnsFor(KubeResourceType t)` (Pods: Nama, Namespace, Siap, Status, Restart, Node, Umur; Deployments: Siap, Terbaru, Tersedia, Umur; Nodes: Status, Peran, Versi, Umur; Events: Tipe, Alasan, Objek, Pesan, Terakhir; tipe lain/CRD: Nama, Namespace, Umur + kolom `additionalPrinterColumns` CRD bila ada di discovery)
  - `({String text, RowSeverity severity}) statusOf(KubeResourceType t, Map<String,dynamic> obj)`
  - `String formatAge(DateTime created, DateTime now)` (`45d`, `3h12m`, `5m`, `20s`)

- [ ] **Step 1: Tes gagal** — `statusOf` pod: Running siap → ok; `CrashLoopBackOff` (dari `containerStatuses[].state.waiting.reason`) → error dengan teks itu; `OOMKilled` (lastState) → error; `ImagePullBackOff` → error; Pending → warning; Succeeded → neutral "Completed"; sedang dihapus (`deletionTimestamp`) → warning "Terminating"; deployment 2/3 → warning; node NotReady → error, `SchedulingDisabled` saat cordon; event Warning → warning. `buildNavigation` tanpa OpenShift tidak punya bagian OpenShift; dengan CRD `backups.lab.hegiketok.dev` → muncul di Custom Resources grup `lab.hegiketok.dev`. `formatAge` kasus batas.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Siapkan commit.

### Task 10: Tampilan YAML & penyamaran Secret

**Files:**
- Create: `lib/src/kube/kube_yaml.dart`
- Test: `test/kube/kube_yaml_test.dart`

**Interfaces:**
- Produces:
  - `String toYaml(Object? value)` — urutan kunci dipertahankan; string multi-baris sebagai `|`; string yang perlu dikutip (`yes`, `no`, `on`, `off`, `null`, `~`, angka, diawali `-`/`:`/`#`, mengandung `: ` atau ` #`) dikutip ganda.
  - `Map<String,dynamic> withoutManagedFields(Map<String,dynamic> obj)` — buang `metadata.managedFields` dan anotasi `kubectl.kubernetes.io/last-applied-configuration` untuk tampilan.
  - `Map<String,dynamic> maskSecret(Map<String,dynamic> secret)` — nilai `data`/`stringData` diganti `'••••••'`; objek asli tidak diubah.

- [ ] **Step 1: Tes gagal** — round-trip: `loadYaml(toYaml(x))` sama dengan `x` untuk objek pod nyata (fixture) dan kasus sulit (string "yes", "0123", "a: b", multi-baris, list kosong, map kosong, null, unicode); `maskSecret` tidak menyisakan satu pun nilai base64 asli di hasil `toYaml`.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Siapkan commit.

### Task 11: Beranda — daftar cluster Kubernetes

**Files:**
- Create: `lib/src/features/kube/kube_home.dart`, `lib/src/features/kube/cluster_settings_dialog.dart`
- Modify: `lib/src/features/hosts/hosts_home.dart` (sakelar "Server SSH | Kubernetes" di kepala beranda), `lib/src/kube/kube_providers.dart` (`kubeconfigProvider`: hasil `loadKubeconfigs` — dibaca saat beranda Kubernetes pertama kali tampil, tombol muat ulang)
- Test: `test/kube/kube_home_test.dart`

**Interfaces:**
- Consumes: `KubeconfigLoad`, `ClusterSettingsRepository`, `looksLikeProduction`, `hostsProvider`.
- Produces: `KubeHome({required void Function(KubeContext ctx) onOpen})`; `Future<void> showClusterSettingsDialog(BuildContext context, KubeContext ctx)` (tingkat perlindungan, host SSH perantara dari daftar host tersimpan, alamat API lewat bastion, berkas kubeconfig tambahan lewat `FilePicker`).

- [ ] **Step 1: Tes gagal** (widget, kubeconfig palsu via override provider, tanpa jaringan) — kartu per konteks: nama, host server (tanpa skema), berkas asal (nama berkas saja), lencana tingkat (Produksi merah, Hati-hati netral, Hanya-baca biru); konteks bernama `*-prod` tampil "Produksi (disarankan)" sampai dikonfirmasi; berkas rusak tampil sebagai baris peringatan tanpa menghilangkan kartu lain; cari menyaring kartu; mengklik kartu memanggil `onOpen`; **tidak ada `KubeClient` dibuat** selama beranda tampil (fake factory menghitung 0); dialog pengaturan menyimpan tingkat & host SSH.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi mengikuti gaya `HostsHome` (kartu, chip, `SearchField`, `ToolButton`).
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Siapkan commit.

### Task 12: Tab cluster — navigasi, namespace, tabel langsung

**Files:**
- Create: `lib/src/features/kube/cluster_tab.dart`, `lib/src/features/kube/cluster_view.dart`, `lib/src/features/kube/resource_table.dart`, `lib/src/features/kube/namespace_picker.dart`, `lib/src/features/kube/protection_banner.dart`
- Modify: `lib/src/features/workspace/workspace_screen.dart` (`_openCluster(KubeContext)` → `_addTab(ClusterTab(...))`; `HostsHome`/`KubeHome` diberi `onOpenCluster`)
- Test: `test/kube/cluster_view_test.dart`

**Interfaces:**
- Consumes: `ClusterSession`, `buildNavigation`, `columnsFor`, `statusOf`, `ResourceStore`, `ProtectionLevel`.
- Produces: `class ClusterTab implements WorkspaceTab` (`title` = nama konteks, `icon` = `Icons.hub_outlined`, `link` dari `linkOfProgress(session.progress)`, `dispose` membuang sesi), `ClusterView({required ClusterSession session, required ClusterSettings settings})`.

- [ ] **Step 1: Tes gagal** (widget + `FakeKubeApi`) — saat menyambung tampil `HandshakeStepper`; setelah itu navigasi kiri sesuai `buildNavigation`, Pods terpilih, tabel berisi baris dengan status berwarna; event watch baru muncul tanpa interaksi; saring teks mempersempit baris; pemilih namespace multi mengganti store (store lama dibuang — fake: watch aktif kembali ke 1); tipe yang `can('list')`-nya false tampil nonaktif dengan tooltip alasan ("Tidak ada izin list deployments di team-a"); 20.000 baris: tab terbuka tanpa luberan dan menggulir ke baris terakhir < 1 dtk; tingkat Produksi → `ProtectionBanner` merah + bingkai merah; galat LIST → pesan + "Coba lagi"; menutup tab → semua koneksi fake 0.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi; tabel `ListView.builder` ber-`itemExtent` tetap, kepala kolom bisa diurut; pintasan `/` fokus ke saring.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Siapkan commit.

### Task 13: Panel detail resource

**Files:**
- Create: `lib/src/features/kube/resource_detail.dart`, `lib/src/kube/relations.dart`
- Test: `test/kube/relations_test.dart`, `test/kube/resource_detail_test.dart`

**Interfaces:**
- Consumes: `KubeClient`, `toYaml`, `withoutManagedFields`, `maskSecret`, `statusOf`.
- Produces:
  - `class RelatedRef { KubeResourceType type; String namespace; String name; String relation; }`
  - `List<RelatedRef> ownersOf(Map<String,dynamic> obj, KubeDiscovery d)`; `Future<List<RelatedRef>> childrenOf(KubeClient c, KubeDiscovery d, Map<String,dynamic> obj)` (Deployment→ReplicaSet→Pod via `ownerReferences`; Service→Pod via `spec.selector`; Ingress/Route→Service)
  - `ResourceDetail({required ClusterSession session, required KubeResourceType type, required Map<String,dynamic> object, required void Function(RelatedRef) onNavigate})`

- [ ] **Step 1: Tes gagal** — `ownersOf`/`childrenOf` dengan fixture; widget: tab Ringkasan (status, label, anotasi diringkas, kondisi), Event (fieldSelector `involvedObject.uid=<uid>`, hanya peringatan bisa disaring), Relasi (klik → `onNavigate`), YAML (hanya-baca, tanpa managedFields, salin). Secret: nilai tertutup; "Tampilkan" per kunci menampilkan nilai terdekode untuk kunci itu saja; YAML Secret selalu tersamar; tidak ada nilai rahasia di keluaran `debugPrint` (tangkap `debugPrint` dalam tes).
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Siapkan commit.

### Task 14: Ringkasan cluster

**Files:**
- Create: `lib/src/features/kube/cluster_overview.dart`, `lib/src/kube/overview.dart`
- Test: `test/kube/overview_test.dart`

**Interfaces:**
- Consumes: `ClusterSession`, `statusOf`.
- Produces: `class ClusterHealth { int nodesReady; int nodesTotal; List<Map<String,dynamic>> problemPods; List<Map<String,dynamic>> warningEvents; Map<String,({double cpuMilli, double memBytes})>? nodeUsage; }`, `Future<ClusterHealth> computeHealth(ClusterSession s)` (pod bermasalah = severity error/warning dari `statusOf`, maks 50 terbaru; event Warning 1 jam terakhir; `metrics.k8s.io/v1beta1/nodes` bila ada di discovery, selain itu `null`), `ClusterOverview({required ClusterSession session})`.

- [ ] **Step 1: Tes gagal** — fixture: 3 node (1 NotReady), pod crash/OOM/pending tercantum dengan alasan, event Warning terfilter waktu; tanpa metrics API → bagian pemakaian menampilkan "metrics-server tidak terpasang" alih-alih galat; tanpa izin list nodes → kartu node nonaktif dengan alasan.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi; Ringkasan jadi entri pertama navigasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Siapkan commit.

### Task 15: Palet, mode hanya-baca global, pengaturan

**Files:**
- Modify: `lib/src/features/workspace/workspace_screen.dart` (perintah palet "Buka cluster: <konteks>"; sakelar mode hanya-baca global di bilah atas — ikon gembok dengan tooltip, aktif = pita kuning "Mode hanya-baca" di bilah atas), `lib/src/features/settings/settings_panel.dart` (bagian "Kubernetes": berkas kubeconfig tambahan, mode hanya-baca global)
- Test: `test/kube/kube_workspace_test.dart`

**Interfaces:**
- Consumes: `globalReadOnlyProvider`, `kubeconfigProvider`, `ClusterTab`.

- [ ] **Step 1: Tes gagal** — palet menyaring konteks ("hegilab") dan Enter membuka `ClusterTab`; sakelar global tersimpan antar-restart (SharedPreferences mock) dan `decideAccess` menerima `globalReadOnly: true`; pita kuning tampil; pengaturan menambah/menghapus berkas kubeconfig tambahan dan beranda memuat ulang.
- [ ] **Step 2:** Tes → FAIL.
- [ ] **Step 3:** Implementasi.
- [ ] **Step 4:** Tes → PASS; analyze bersih.
- [ ] **Step 5:** Siapkan commit.

### Task 16: Integrasi ke lab, tinjauan visual, dokumentasi

**Files:**
- Create: `test/support/kube_lab.dart`, `test/kube/lab_integration_test.dart`
- Modify: `test/visual/render_screens.dart` (skenario: beranda Kubernetes, tab cluster Pods, detail pod crash, Secret tertutup, ringkasan, Produksi), `README.md` (fitur Kubernetes & cara uji), `testlab/README.md`, `docs/rancangan/specs/...` (status: tahap 1 selesai)

**Interfaces:**
- Produces: `Future<String?> kubeLabSkipReason()` — null bila `testlab/kube/config` ada, servernya `127.0.0.1`/`localhost`, dan `/version` menjawab dalam 3 dtk; selain itu alasan. **Juga menolak** (alasan, bukan jalan) bila host server bukan loopback.

- [ ] **Step 1: Tes integrasi** (dilewati dengan alasan bila lab mati): langsung — connect, discovery punya CRD lab, namespaces 5+, Pods `shop` berisi `crasher` dengan status CrashLoopBackOff, `load` 500 pod tampil lengkap, watch menangkap pod baru (`kubectl --kubeconfig testlab/kube/config run probe ...` dari tes, lalu dihapus); `limited.config` — namespaces fallback ke `team-a`, list Deployments di `team-b` → forbidden dengan alasan; `via-bastion.config` + host SSH lab `lab-bastion` (127.0.0.1:2201, key `testlab/keys/hegi_lab`) — connect & list Pods sukses, TLS diverifikasi terhadap `k3d-hegilab-server-0`; ResourceStore pada `load` < 3 dtk.
- [ ] **Step 2:** `./testlab/lab.sh k8s-up` lalu `flutter test test/kube/lab_integration_test.dart` → PASS; dengan lab mati → semua "skipped" dengan alasan.
- [ ] **Step 3:** Render `HEGI_SHOTS_DIR=… flutter test test/visual/render_screens.dart --name kube` dan periksa kedua tema; perbaiki temuan.
- [ ] **Step 4:** `flutter analyze` bersih; `flutter test` seluruhnya PASS (container `nexus-ssh-test` dan lab menyala).
- [ ] **Step 5:** Perbarui README & spec; siapkan commit; laporkan ke pemilik dan minta izin commit/push.
