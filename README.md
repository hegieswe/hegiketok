<div align="center">

# HegiKetok

**A local-first, open-source SSH & terminal client for the desktop.**

Built with Flutter. No subscription. No account. No mandatory cloud.

![status](https://img.shields.io/badge/status-active%20development-orange)
![platform](https://img.shields.io/badge/platform-macOS-blue)
![license](https://img.shields.io/badge/license-MIT-green)

<sub>The name blends the maker's name <i>Hegi</i> with the Sundanese word <i>ketok</i> ("to knock"), as in knocking on a server's door to be let in.</sub>

</div>

---

## Why HegiKetok?

Many polished SSH clients put essential features behind a subscription, keep
your connection data on their servers, and make it hard to leave. HegiKetok
takes the opposite approach:

| Common pain point | HegiKetok's answer |
| --- | --- |
| Core features behind a paywall | Everything is free and open-source |
| Connection data lives in a vendor cloud | Data stays on your device |
| Heavyweight Electron shell | Native-compiled Flutter app |
| Hard to migrate away | Plain JSON metadata, standard key formats, encrypted export |

## Features

### Terminal and sessions

- **Local terminal** running your real shell, with thirteen built-in color
  themes (nine dark, four light) and adjustable font size. The terminal theme
  follows the app's light or dark mode, and each mode remembers its own choice.
- **Tabbed workspace** for local shells, SSH sessions, and server panels.
  Keyboard focus follows the active tab, and each tab remembers where it was.
- **Split panes**, side by side or stacked, with a draggable divider, a marker
  on the pane that receives your typing, and **synchronized input** to type
  into both panes at once.
- **Command palette** (`⌘K`, or the search box in the title bar): find a host
  or an action and run it without leaving the keyboard.
- **Search in scrollback** (`⌘F`), and a **right-click menu** in the terminal
  for copy, paste, select all, search, and clear.
- **Snippets**: saved commands you can run in the active session.
- **Guarded terminal output**: SSH sessions, local shells, and tmux panes
  filter escape sequences that could freeze the terminal or exhaust memory.
  SSH sessions and local shells also pause a fast source until the screen
  catches up. tmux panes share one connection, so a single pane cannot be
  paused; when a pane is more than 16 MB behind, the whole control-mode stream
  waits until it is drawn. Normal output, colors, UTF-8, and full-screen
  programs are unaffected.
- **Closing a local tab ends its shell**: HegiKetok sends `SIGHUP`, and
  `SIGKILL` if the shell is still running a second later. Quitting the app
  does the same for every local shell. As in Terminal.app, only the shell is
  signalled, so a program that ignores `SIGHUP` (for example one started
  with `nohup`) keeps running.
- **Keyboard shortcuts** for tabs, splits, and navigation; see
  [Keyboard shortcuts](#keyboard-shortcuts).

### SSH

- **Saved hosts** with tags, search, and a per-host OS icon.
- **Quick connect** for a one-off session without saving a host.
- **Paste-friendly address field**: paste `user@host:2222` or a whole
  `ssh -p 2222 user@host` command and it is split into host, username, and
  port.
- **Connection test** in the host editor, plus warnings for usernames and
  addresses that look mistyped, so mistakes surface before you save.
- **Actionable connection errors**: a failed login names the username that was
  used and offers "Edit host" and "Retry"; a server that is temporarily
  blocking you after repeated failures is reported as such, not as a wrong
  password.
- **Password and key authentication**, with secrets stored in the OS keychain.
- **SSH key management**: generate an ed25519 key pair in the host editor,
  view and copy its public key and fingerprint, and install it on the server
  (the equivalent of `ssh-copy-id`).
- **Agent forwarding**, opt-in per host and applied to the target host only.
- **Jump hosts** (bastions), including multi-hop chains.
- **Terrapin-safe cipher choice**: the fast `chacha20-poly1305` cipher, and
  encrypt-then-MAC modes, are only offered when the server supports strict key
  exchange. Other servers get AES-GCM first. This applies to every hop,
  including bastions. Without strict key exchange, HegiKetok never falls back
  to those modes, following OpenSSH's Terrapin guidance: a server that offers
  nothing else is refused with a message that suggests OpenSSH 9.6 or later,
  or enabling AES-GCM on the server. A server that waits for the client to
  start the key exchange costs 3 seconds on the first connection; HegiKetok
  remembers it until the app quits.
- **Host key verification** on first use, with a manageable known-hosts list.
- **Local port forwarding.**
- **Import from `~/.ssh/config`.**
- **Live connection status**: tabs, the sidebar, and host cards show whether a
  host is connecting, connected, or failed. A host with no open session is
  shown as idle, not as an error.

### tmux

- **Persistent sessions**: per host, wrap the shell in
  `tmux new-session -A` so programs keep running through disconnects and a
  reconnect resumes the same session. Falls back to a plain shell when tmux is
  not installed.
- **Control mode** (`tmux -CC`, experimental): tmux windows appear as tabs and
  panes as native splits, with resize and existing pane content on attach.
  Pane output is filtered like any terminal, but not paused: all panes share
  one SSH stream, so very fast output in one pane is buffered in memory until
  it is drawn.

### Server panels

Opened per host over the same SSH connection:

- **SFTP** dual-pane file manager (local and remote).
- **Server info** dashboard with CPU, memory, and disk alerts.
- **Docker** containers, **systemd services**, **cron** jobs, and **users**.

### Kubernetes

Open a cluster from your kubeconfig in its own tab, next to your SSH sessions.
See [Kubernetes clusters](#kubernetes-clusters) for access levels and limits.

- **Uses your existing kubeconfig**: `~/.kube/config` or `$KUBECONFIG`, plus
  any files you add. These files are only read, never changed.
- **Login** with a token, a client certificate, or an `exec` plugin, directly,
  through a proxy (HTTP, HTTPS, or SOCKS5), or through one of your saved SSH
  hosts as a bastion.
- **Overview**: node health and usage, pods with problems, and warning events
  from the last hour.
- **Every resource type** the cluster offers, including custom resources, in
  tables that update live, with a namespace picker and a filter.
- **Reconnects** when an SSH tunnel drops, for example after sleep, and keeps
  the resource type, namespaces, and filter you had.
- **Details** for each object: summary, related objects (for example
  Deployment → ReplicaSet → Pod), events, and YAML.
- **Secret values stay hidden** until you reveal them one by one, and are
  always masked in the YAML view.
- **Logs** of one pod or of every pod in a workload together, followed live,
  with filtering (plain text or a regular expression) and search.
- **Shell** in a container.
- **Port forwarding** to a pod, a Service, or a workload.
- **kubectl terminal**: your own shell, with `kubectl` already pointing at the
  cluster and namespace of the tab.
- **Guarded changes**: edit YAML, restart, scale, roll back a Deployment,
  delete, cordon, uncordon, and drain a node, suspend or resume a CronJob or
  run it now, and add a debug container to a pod whose image has no shell.
  Each one checks your permissions first, asks for confirmation according to
  the cluster's access level, is sent as a server dry run before the real
  change, and is written to a local action log. See
  [Changing the cluster](#changing-the-cluster).
- All of these also work through an SSH bastion.

### Data and updates

- **Encrypted backup and restore** of hosts, snippets, and known hosts
  (AES-256-GCM, key derived from your password).
- **Automatic host-list history**: every change keeps the previous version
  (the last 15), restorable from Settings. Secrets stay in the keychain.
- **Update check** against this repository's GitHub Releases, with in-app
  download and checksum verification.
- **Light, dark, and system themes.**

## Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘K` | Command palette (search hosts and actions) |
| `⌘T` | New local terminal tab |
| `⌘N` | New host |
| `⌘W` | Close the active tab, or the focused pane of a split |
| `⌘1` … `⌘8`, `⌘9` | Go to tab 1 … 8, or the last tab |
| `⌃Tab`, `⌃⇧Tab` | Next tab, previous tab (also `⇧⌘]` and `⇧⌘[`) |
| `⌘D`, `⇧⌘D` | Split right, split down |
| `⌘B` | Show or hide the host sidebar |
| `⌘F` | Search hosts on the home screen, or text in a terminal |
| `⌘,` | Settings |

In the command palette, `↑` and `↓` move the selection, `Enter` runs it, and
`Esc` closes it. Shortcuts use `⌘`, which shells do not use, so they never
take keystrokes away from the terminal. They are inactive while a dialog is
open.

## Kubernetes clusters

Switch the home screen to **Kubernetes** to see the clusters in your
kubeconfig, or find one in the command palette. HegiKetok does not contact a
cluster until you open it. Until you have used Kubernetes once, the palette
does not read your kubeconfig; it only offers *Tampilkan cluster Kubernetes…*
(show Kubernetes clusters).

**What works today:** browsing, logs, a shell in a container, port forwarding,
a kubectl terminal, and guarded changes (see
[Changing the cluster](#changing-the-cluster)). **Not available yet:** usage
history, a relation map, and Helm.

`kubectl` is only needed for the kubectl terminal, and for shells and port
forwards on servers that do not accept WebSocket connections. The old
`auth-provider` logins are not supported; use an `exec` plugin instead. Contexts
that use impersonation (`as`) or only a username and password are refused with a
reason.

### Kubeconfig files

When `$KUBECONFIG` lists several files, a context may use a cluster or user
defined in another of those files. The context's own file is checked first,
then the others in order. The search stops at a file that cannot be read, so
that a same-named user from a later file is never used by mistake. Files you add in the app stand on their own. A
relative path, including a relative `exec` command, starts from the folder of
the file it is written in.

### Connection and login

- **Reconnect** (*Sambungkan ulang*), at the bottom of the cluster tab, reads
  the kubeconfig again and connects from the start. Use it after you log in
  again in a terminal. If the kubeconfig now points to a different server,
  HegiKetok asks before it sends anything there.
- A dropped SSH tunnel is reopened automatically, up to 8 times with growing
  pauses. After that the tab waits for you. Each attempt is limited to 30
  seconds and never asks questions: if the jump host's key is new or has
  changed, HegiKetok stops and asks only after you press *Sambungkan ulang*.
- An `exec` login plugin that fails is not started again until you press
  *Coba lagi* (try again), *Sambungkan ulang*, or refresh. It cannot ask for
  input, so log in from a terminal first if it needs a password or a code.

### Logs, shell, and port forwarding

These open in a dock at the bottom of the cluster tab and end when the tab is
closed. Select a row and press `l` for logs, `s` for a shell, or `f` for a port
forward, or use the buttons in the detail panel. `⌘J` moves between the table
and the dock.

- **Logs** are shown, not stored. The view keeps the last 5,000 lines (at most
  32 MB) and follows up to 50 containers at once. For older logs, use your log
  system. Filters do not support lookaround or backreferences.
- **Shell**: leave with `exit`. If you only close the tab, the shell and
  whatever runs in it can stay alive in the container, as with
  `kubectl exec`. An image without `sh` cannot be opened.
- **Port forwards** listen on `127.0.0.1` only, so programs on your computer
  can use them but other computers cannot. Each carries up to 64 connections
  at a time, TCP only. If a connection breaks midway, the program using it sees
  a normal end; the reason is shown in the dock. Large transfers through an SSH
  bastion without strict key exchange can be slow (about 1.6 MB per second in
  our lab, with AES-GCM). A bastion with strict key exchange uses
  `chacha20-poly1305`, which was about ten times faster in earlier tests.
- **Older servers**: when the API server, or a proxy in front of it, refuses
  WebSocket, HegiKetok uses your installed `kubectl` for the shell or the port
  forward and labels it *lewat kubectl* (via kubectl).

### kubectl terminal

The **Terminal** button opens your login shell (zsh, bash, or fish) on your
own computer. Your shell startup files still run, and HegiKetok then sets
`KUBECONFIG` again, so a line such as `export KUBECONFIG=…` in `.zshrc` does not
send you to another cluster. Other shells are refused. HegiKetok does not change
your kubeconfig and copies no credentials. `kubectl config` commands that you
type here can still write to your own file, as they do in any terminal.

The line above the terminal tells you what you can rely on:

| Shown | Meaning |
| --- | --- |
| *kubectl mengarah ke cluster/namespace* (guaranteed, *dijamin*) | The shell has just checked this prompt: `kubectl` and `helm` commands typed here go to that cluster and namespace. Your kubeconfig files are compared right after that |
| *Tujuan kubectl belum dipastikan* | The shell is still starting, so nothing is promised yet |
| *Tujuan belum dipastikan, tekan Enter di prompt kosong* | Only in bash older than 4.4, see below |
| *Program berjalan* | A command is running. The check is repeated at the next prompt |
| *Tidak dijamin lagi* | The guarantee is gone for good in this terminal. Open a new one |
| *Konfigurasi lama* | The tab or the kubeconfig now points elsewhere. Typing is locked; open a new terminal |

The guarantee is lost when you change the kubeconfig, context, or namespace in
the terminal (`export KUBECONFIG=…`, `kubectl config use-context`), or redefine
`kubectl`. Some shell setups, such as a `DEBUG` trap in zsh, never get it; the
terminal then says so or explains why.

It does **not** cover:

- commands that name their own target (`--context`, `--kubeconfig`), your own
  aliases such as `kprod`, scripts that set `KUBECONFIG`, and a `kubectl` in
  your `PATH` that is itself a script;
- another shell, `tmux`, or `ssh` started inside the terminal;
- a kubeconfig file or login that changes while a prompt is open. The next
  command can already use the new target; HegiKetok notices only at the prompt
  after it.

**bash older than 4.4**, including the 3.2 that comes with macOS, does not report
a nested shell such as `(zsh)`. If you press Enter before the prompt appears, or
paste several lines, HegiKetok withholds the guarantee until you press Enter at
an empty prompt; other commands do not bring it back. After a pager, a second
Enter can be needed. One rare gap remains: several lines in parentheses typed
ahead, followed by Enter on an empty line while the first one runs.

**Large pastes**: a program that does not read its input, such as
`kubectl logs -f`, leaves room for only about 1 KB. More than that would freeze
the app until the program ends, so the kubectl terminal asks first. The ordinary
local terminal has the same limit but does not ask.

### Changing the cluster

Actions sit in the detail panel of an object. In the table, `e` opens the YAML
editor and `Ctrl+D` the delete dialog for the selected row.

| Action | For | Kind |
| --- | --- | --- |
| *Edit* (YAML) | any object you may `patch` | change |
| *Restart* (rollout restart) | Deployment, StatefulSet, DaemonSet | change |
| *Scale* | Deployment, StatefulSet, ReplicaSet, OpenShift DeploymentConfig | change; to 0 is destructive |
| *Rollback* to an earlier revision | Deployment | destructive |
| *Hapus* (delete) | any object you may `delete` | destructive |
| *Cordon* / *Uncordon* | Node | change |
| *Drain* | Node | destructive |
| *Suspend* / *Resume*, *Jalankan sekarang* (run now) | CronJob | change |
| *Debug* (ephemeral debug container) | Pod | change |

Every action goes the same way:

1. Your Kubernetes permissions (RBAC) are checked before you click. A button
   that is not allowed stays visible and says why.
2. You confirm according to the access level (below), in a dialog that shows
   what will happen.
3. The action is written to the action log. If the log cannot be written, the
   action does not run.
4. The change is sent as a server dry run. Validation errors, webhook
   rejections, and server warnings are shown in full (for a drain, also the
   warnings for each pod's eviction); nothing has changed yet.
5. A second dialog shows the dry-run result, and you apply it from there. The
   real change is only sent if the access level and the global read-only
   switch still allow it and the tab still points at the same server.
   Warnings that come back with the real change are shown in a dialog.
   This holds for every change, so even a non-destructive change in Careful
   takes two presses: approve, then apply after you have seen the dry run.

| Level | Change | Destructive (delete, drain, scale to 0, rollback) |
| --- | --- | --- |
| Read-only (*Hanya-baca*) | not allowed | not allowed |
| Careful (*Hati-hati*) | confirm in a dialog | firm confirmation: a red button that names the action, such as "Hapus pod api-0"; Enter does not confirm |
| Production (*Produksi*) | type the object's name | type the object's name |

In Production you type the name of the object itself (for example the pod,
Deployment, node, or namespace), exactly, with matching case. The one exception
is *Jalankan sekarang*: the new Job gets a random suffix, so you type the
CronJob's name instead (the field says *Ketik nama CronJob*). Pasting is
allowed; the field is never filled in for you. The dialog also shows the
cluster, namespace, kind, and name. `Esc` always cancels.

**Every change refers to the object you saw.** Edits and delete send the
object's `resourceVersion` (delete also its `uid`). If the object changed on
the server in the meantime, even only its status, the server refuses and
nothing is changed; reload and try again. Scale checks the `uid` and the
replica count you saw, and rollback checks the `uid`, the revision, and the
pod template you saw, so a running rollout no longer gets in their way; they
are refused only when one of those values changed, for example when an HPA
changed the replica count, or when the object was replaced by a new one with
the same name. Restart, cordon, suspend, debug containers, and the evictions
of a drain only check that it is still the same object (its `uid`).
*Jalankan sekarang* reads the CronJob again just before it creates the
Job, and refuses if the CronJob was replaced or its spec changed.

**Nothing is sent twice.** If the connection drops after a change was sent, or
the server or a proxy answers with an error that leaves this open (any 5xx,
including 520 or 524 from a proxy, except 501, 505, and a 503 with a retry
hint), HegiKetok does not retry. It says the
result is *tidak bisa dipastikan* (cannot be confirmed), reads the object
again, and logs the action as uncertain. Check before you try again.

- **Edit**: the editor starts from the object without `status`,
  `managedFields`, and the `last-applied` annotation, and you see a diff before
  saving. Only what you changed is sent, as a merge patch, so hidden parts are
  never overwritten. Secret values stay masked; a masked value you leave alone
  keeps its old value. New and changed values are masked in the diff and the
  log too. An unquoted number with a leading zero, such as `0400`, is
  refused, because kubectl reads it as octal; write the decimal number or
  quote it. Objects over 1 MB cannot be edited here.
- **Scale** warns when an HPA controls the workload; the HPA will change the
  number again. If the replica count changes between opening the dialog and
  applying, the scale is refused, even when the new count equals the one you
  asked for. At 0 replicas the HPA stops working, and the workload stays at 0
  until you scale it by hand.
- **Delete** removes one object, in the background like `kubectl delete`.
  There is no force delete and no bulk delete. An object waiting for a
  finalizer is shown as *sedang dihapus* (being deleted).
- **Drain** shows which pods will be evicted and which are skipped (DaemonSet
  and static pods). Pods without a controller and pods with `emptyDir` data
  need a tick first. One confirmation covers the node and the pods in that
  plan. A pod held by a PodDisruptionBudget is tried again every 5 seconds;
  the drain stops after 10 minutes with a list of what is left. Pods that
  land on the node after the plan was made are not evicted; the drain lists
  them at the end. Cancelling leaves the node cordoned.
- **CronJob**: the tooltip of *Suspend* / *Resume* shows the next run.
  *Jalankan sekarang* creates a Job `<cronjob>-manual-…` from the CronJob's
  template, like `kubectl create job --from=cronjob/…`.
- **Debug container**: offered when an image has no shell, and as a button on
  a pod. The default image is `busybox:1.36`; you can change it, and it is
  remembered per cluster. Opening the shell inside it is a separate shell
  permission (one more click in Production). A debug container cannot be
  removed from the pod again; it stays until the pod is deleted.

### Action log

The dry run and the real change are logged as separate entries, each with
time, cluster (kubeconfig file and context
name), server address, namespace, kind, name, verb, the result (succeeded,
failed, uncertain, or cancelled), and a short description without values (for
example which keys changed, replica counts, or the debug image). The log never contains request bodies, YAML,
Secret values, tokens, or the server's error messages, which can echo what was
sent; only an error category is kept.

Open it in **Settings → Catatan aksi** (action log), with filters per cluster
and per result. The file is `kube-actions.jsonl` (one JSON object per line) in
the app support folder, `~/Library/Application Support/app.nexusterm.nexusTerm/`
on macOS, readable only by you. At 5 MB it is renamed to
`kube-actions.jsonl.1`, so at most two files are kept. Commands you type in a
shell or a kubectl terminal are not logged.

### Known limits

- **Server certificates valid for more than 825 days** are rejected by macOS,
  even when the CA is in your kubeconfig. If that is the only problem, the
  failed connection offers *Tinjau sertifikat…* (review certificate): after
  you confirm, HegiKetok trusts that one certificate for that cluster and
  stores only its SHA-256 fingerprint. HegiKetok still checks everything else
  itself: the certificate must be signed directly by a CA in your kubeconfig
  (intermediates that are not in the kubeconfig are not supported), match the
  server name in its subjectAltName, be within its validity dates, and allow
  `serverAuth` (or any extended key usage). Without a CA in the kubeconfig it cannot be pinned. A shorter
  certificate from the cluster administrator is still the better fix.
- **A pinned certificate is the only one HegiKetok accepts** for that cluster.
  Any other certificate is refused with both fingerprints, even a valid one
  from the same CA, until you remove the pin in the cluster settings (*Hapus
  sematan*). A routine certificate renewal therefore needs that step. If the
  new certificate is not valid for the cluster either, the message says not to
  remove the pin. The pin covers HegiKetok's own connections only: `kubectl`
  knows nothing about it and checks the server against the CA in your
  kubeconfig. So when HegiKetok sees a certificate that differs from the pin,
  it locks the kubectl terminals and the shells that run through kubectl in
  that cluster tab, and stops the port forwards that run through kubectl;
  open a new kubectl terminal once the tab has reconnected. The pin is checked
  right after the TLS handshake, so a substitute certificate from the same CA
  still receives your client certificate during the handshake, if you log in
  with one; no request or token is sent.
- macOS also rejects server certificates without the `serverAuth` usage.
- Each selected namespace uses its own connection. If you select many,
  *Semua namespace* (all namespaces) is lighter, when you are allowed to use it.
- Types that the cluster cannot watch are reloaded every minute instead of
  live. APIs that the server lists but cannot serve are shown under *API tidak
  tersedia* (unavailable APIs).
- **Actions**: one object per action and one action at a time per tab; no
  force delete and no bulk delete. Because edits and delete refer to the
  exact version you saw, a very busy object (a pod that keeps restarting) can
  be refused until it is quiet for a moment. Scale and rollback are not
  affected by status changes. Rollback is not offered for a paused Deployment.
- **Drain** treats a pod whose controller was deleted as managed and evicts
  it without a tick (kubectl refuses it without `--force`); the plan says that
  controllers are not checked.
- **Quitting the app** while an action or a drain is running asks first. If
  you quit anyway, the log shows the result as unknown, and a node that was
  being drained stays cordoned.
- **Debug containers** cannot be removed from a pod. A debug shell closed
  without `exit` keeps running, but cannot be reopened from HegiKetok
  (`kubectl attach` still can); each *Debug* adds a new container. They need
  Kubernetes 1.23 or later.
- The next run of a CronJob whose time zone uses daylight saving time shows
  *tidak bisa dihitung* (cannot be calculated). Without `spec.timeZone` it is
  calculated in UTC.

### Access levels

Each cluster has an access level, set in its settings. The interface shows
these names in Indonesian:

| Level | Logs | Port forward | Shell and kubectl terminal | Changes |
| --- | --- | --- | --- | --- |
| Read-only (*Hanya-baca*) | yes | yes | no | no |
| Careful (*Hati-hati*), the default | yes | yes | yes | after confirmation; destructive ones after a firm confirmation |
| Production (*Produksi*) | yes | after one confirmation | after one confirmation, marked in red | after typing the object's name |

A button that is not allowed stays visible and says why. If a cluster becomes
read-only while a shell or kubectl terminal is open, typing into it is locked at
once; what already runs there goes on. Logs and port forwards stay open.

A cluster whose name or server contains `prod`, `prd`, `production`, or `live`
as a separate word is suggested as Production until you decide. HegiKetok
remembers a cluster's server the first time you open it, and asks you to
review the settings if the context later points to a different server.
Settings saved by an older version without a server get the current server
without a question.

A **global read-only** switch in the title bar blocks shells, kubectl terminals,
and all actions that change a cluster, on all clusters at once. A cluster's own
level still applies where it is stricter: a port forward to a Production
cluster asks for confirmation either way.

The levels limit what you can open in HegiKetok. They do not check the commands
you type in a shell or a kubectl terminal. They are a guard against mistakes,
not a replacement for Kubernetes permissions (RBAC).

## Platform support

| Platform | Status |
| --- | --- |
| macOS 12+ | Developed and tested here |
| Linux, Windows | Built by CI, not yet tested |
| Android, iOS | Project scaffolding only, never built |

## Install

Prebuilt macOS packages are attached to
[Releases](https://github.com/hegieswe/hegiketok/releases) once a version has
been published. Until then, build from source as described below.

Release builds are ad-hoc signed, not notarized. On a Mac other than the one
that built the app, macOS blocks the first launch; allow it once under
**System Settings → Privacy & Security → Open Anyway**. See
[DISTRIBUTION.md](DISTRIBUTION.md) (in Indonesian) for details.

## Build from source

Requirements: the [Flutter SDK](https://docs.flutter.dev/get-started/install)
(stable channel) and, for macOS, Xcode with CocoaPods.

```bash
git clone https://github.com/hegieswe/hegiketok.git
cd hegiketok
flutter pub get
flutter run -d macos
```

To produce a signed `.dmg` and `.zip` in `dist/`:

```bash
./scripts/release_macos.sh
```

> If you rebuild while the app is open, quit and relaunch it. macOS treats a
> running app whose bundle was re-signed as invalid, and the keychain then
> refuses to store secrets.

## Tests

```bash
flutter analyze
flutter test
```

Most tests are self-contained, including widget tests that drive the whole
app (keyboard shortcuts, tab focus, the host editor, dialogs, and the server
panels with sample data). The integration tests (SSH, SFTP, key install,
agent forwarding, tmux) expect an OpenSSH server on `127.0.0.1:2222` with user
`nexus` and password `nexus123`, and tmux installed for the tmux tests. When
that server is not running they are reported as skipped. These are throwaway
credentials for a local test container only. The tests do not start that
server themselves. The SSH key test runs only when the private key
`~/.ssh/hegiketok_test_ed25519` exists, and then needs its public key in the
server's `authorized_keys`. The cipher test through a bastion is skipped
unless the server allows TCP forwarding and can reach the host through
`host.docker.internal` (Docker Desktop provides it; the test checks first).

`test/pty_reader_thread_test.dart` is a slow regression probe for the local
terminal's PTY reader threads (macOS only). It is tagged `probe` and skipped
by default; run it with
`flutter test --run-skipped -t probe test/pty_reader_thread_test.dart`.

### Kubernetes lab

`flutter test` needs no cluster: the Kubernetes tests use a fake API server,
and the ones that need the lab are reported as skipped. To run those too, start
a small local cluster. It needs Docker, [k3d](https://k3d.io), and `kubectl`:

```bash
./testlab/lab.sh up          # SSH lab; provides the bastion
./testlab/lab.sh k8s-up      # create the cluster and its sample data
./testlab/lab.sh k8s-wait    # wait until the sample data is ready (a few minutes)
flutter test test/kube/lab_*_test.dart --exclude-tags lab-aksi
flutter test test/kube/lab_actions_test.dart   # on its own, afterwards
./testlab/lab.sh k8s-down    # remove the cluster
```

Run `k8s-wait` first: while the lab is still starting, these tests fail. They
only accept the lab's own kubeconfig in `testlab/kube/` and refuse any server
that is not the local lab, so they never touch your other clusters.
`lab_actions_test.dart` (tag `lab-aksi`) changes the lab: it creates and
deletes the namespace `hegi-uji-aksi`, and briefly cordons and drains the node
`k3d-hegilab-agent-1`, which it always uncordons again. Run it on its own:
`flutter test` runs several files at once, and a cordoned node makes the
health check in `lab_integration_test.dart` fail. While the lab is running, a
plain `flutter test` also runs the lab tests; add `--exclude-tags lab-aksi`
and run `lab_actions_test.dart` separately. To try the lab in the
app, add `testlab/kube/config` as an extra kubeconfig file. See
[testlab/README.md](testlab/README.md) (in Indonesian) for details.

### Visual review

To check a UI change without launching the app, render the main screens to
PNG files in both themes. This uses the real macOS system fonts and sample
data only, and is not part of the normal test run:

```bash
flutter test test/visual/render_screens.dart   # writes build/visual/*.png
```

## Security and privacy

- Passwords, private keys, and passphrases are stored in the **OS keychain**,
  never in plain-text files.
- Host metadata (label, address, port, username, tags) is stored as plain JSON
  in the app support directory, so it is easy to inspect and back up.
- Keys generated in the app are stored unencrypted inside the keychain, which
  is what protects them.
- The app runs without the macOS App Sandbox, because a terminal must spawn
  shells. This also means it cannot be distributed through the Mac App Store.
- Kubeconfig files are only read. Tokens and certificates from them, and
  Secret values from a cluster, are kept in memory and never saved by the app.
- Log contents, what you type and see in a shell, and forwarded traffic are
  never written to disk by the app. Your own shell still keeps its normal
  command history, also in the kubectl terminal, and `kubectl` keeps its usual
  cache in your home folder.
- The kubectl terminal, and shells or port forwards that go through `kubectl`,
  use small temporary files without credentials. They are removed when you close
  them, or at the next start after a crash. One small file without credentials
  (`kubectl-terminal-ditutup.yaml`) stays in the app support folder.
- Kubernetes settings are stored on your device: the access level, server
  address, and bastion of each cluster you opened or saved, the debug
  container image per cluster, the SHA-256 fingerprint of a server
  certificate you chose to trust, the paths of the extra kubeconfig files you
  added, and log view choices per workload (not the filter text).
- The action log (`kube-actions.jsonl`) stays on your device, readable only
  by you, and contains no request bodies, YAML, Secret values, or tokens. See
  [Action log](#action-log).
- Network traffic is limited to the servers and clusters you connect to and
  the update check. The automatic check sends one public request to `api.github.com` at
  most once a day, carries no user data, and can be turned off in Settings.
- There is no telemetry and no account.

To report a vulnerability, please open a private security advisory on GitHub
rather than a public issue.

## Project structure

```
lib/
├── main.dart
└── src/
    ├── app.dart            # root widget and theme wiring
    ├── theme/              # palette, shared UI kit, brand mark
    ├── models/             # SshHost, SshCredentials
    ├── session/            # terminal session and workspace tab interfaces
    ├── data/               # host/snippet repositories, credentials, encrypted vault
    ├── ssh/                # connector, known hosts, key tools, tmux protocol
    ├── kube/               # kubeconfig, Kubernetes API client, logs, exec, port forwards, actions, action log
    └── features/
        ├── workspace/      # tabs, splits, title bar, keyboard shortcuts
        ├── hosts/          # host list, editor, key tools, ssh config import
        ├── terminal/       # local shell and terminal view
        ├── ssh/            # SSH sessions, port forwarding, tmux control mode
        ├── sftp/           # dual-pane file manager
        ├── kube/           # cluster list, tables, object details, actions, dock (logs, shell, forwards)
        ├── server_info/ docker/ services/ cron/ users/
        ├── snippets/ command_palette/
        ├── settings/       # themes, backup, known hosts
        └── updates/        # GitHub Releases updater
```

## Tech stack

- [Flutter](https://flutter.dev/) and Dart
- [xterm](https://pub.dev/packages/xterm) for terminal emulation
- [dartssh2](https://pub.dev/packages/dartssh2) for SSH and SFTP in pure Dart
- [flutter_pty](https://pub.dev/packages/flutter_pty) for the local shell
- [flutter_riverpod](https://pub.dev/packages/flutter_riverpod) for state
- [flutter_secure_storage](https://pub.dev/packages/flutter_secure_storage) for the OS keychain
- [pointycastle](https://pub.dev/packages/pointycastle) and
  [pinenacl](https://pub.dev/packages/pinenacl) for backup encryption and
  ed25519 keys

The interface is currently in Indonesian.

## Roadmap

- Kubernetes: metrics, a relation map, and Helm
- Run one command across a group of hosts
- Session recording to a file
- Dynamic (SOCKS) and remote port forwarding
- Optional sync through a folder or Git repository you control
- English interface
- Tested Linux and Windows releases

## Contributing

Issues and pull requests are welcome. For larger changes, please open an issue
first to discuss the approach. Run `flutter analyze` and `flutter test` before
submitting; the project is kept free of analyzer warnings.

## License

[MIT](LICENSE)
