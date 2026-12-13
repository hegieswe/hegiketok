// Menjalankan shell pengguna sehingga `kubectl` di dalamnya memakai
// KUBECONFIG dari app, walau rc pengguna menyetel yang lain.
//
// rc pengguna tetap dibaca, dari berkas pembungkus di folder sementara.
// Sesudahnya KUBECONFIG dan berkas konteksnya dipastikan lagi, dan penjaga di
// hook prompt membedakan dua hal:
// - diubah hook (mis. direnv, kerangka prompt): dikembalikan;
// - diubah perintah yang diketik (`export KUBECONFIG=…`): dihormati dan
//   diberitahukan. Mengembalikannya diam-diam justru berbahaya: pengguna
//   mengira sudah pindah cluster.
//
// Jaminannya berlaku per prompt ([ShellLaunch.state]): penjaga melapor di
// setiap prompt, sesudah memeriksa. Shell lain (`exec zsh`, tmux, shell
// bersarang) tidak punya penjaga, jadi tidak pernah kembali "dijamin".
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'private_temp_dir.dart';

/// Shell tidak bisa dibuka dengan jaminan; [reason] untuk pengguna.
class ShellRefused implements Exception {
  const ShellRefused(this.reason);
  final String reason;

  @override
  String toString() => reason;
}

/// Kode OSC privat yang dipakai penjaga untuk melapor ke app.
const kShellSignalOsc = '7717';

/// Yang boleh dikatakan app tentang terminal ini.
enum ShellState {
  /// rc masih berjalan, atau mengganti shell-nya: belum ada jaminan.
  starting,

  /// Prompt shell kita aktif dan sudah diperiksa: `kubectl` yang diketik di
  /// sini memakai konteks app.
  guaranteed,

  /// Prompt shell kita aktif dan sudah diperiksa, tetapi masukan yang datang
  /// lebih dulu mungkin sedang membuka shell lain tanpa dilaporkan. Hanya di
  /// bash di bawah 4.4; satu Enter di prompt yang sepi memastikannya.
  unconfirmed,

  /// Sebuah program berjalan (bisa juga shell lain): netral.
  running,

  /// Kubeconfig, konteks, atau alias kubectl diubah: tidak ada jaminan lagi.
  /// Final.
  changed,
}

/// Variabel yang mengalihkan kubectl atau helm dari kubeconfig-nya.
const _redirects = [
  'KUBERNETES_MASTER',
  'KUBECTL_COMMAND', // kubectl yang dijalankan kubecolor
  'HELM_KUBECONTEXT',
  'HELM_KUBEAPISERVER',
  'HELM_KUBETOKEN',
  'HELM_KUBEASUSER',
  'HELM_KUBEASGROUPS',
  'HELM_KUBECAFILE',
  'HELM_KUBETLS_SERVER_NAME',
  'HELM_KUBEINSECURE_SKIP_TLS_VERIFY',
  'HELM_NAMESPACE',
];

/// Milik terminal tempat app dijalankan, bukan terminal ini. rc memakainya
/// untuk integrasi; `Apple_Terminal` misalnya memindahkan berkas riwayat.
final _terminalOwned = RegExp(
  r'^(TERM_PROGRAM.*|TERM_SESSION_ID|LC_TERMINAL.*|SHELL_SESSION.*|ITERM_.*'
  r'|VSCODE_.*|KITTY_.*|WEZTERM_.*|GHOSTTY_.*|ALACRITTY_.*|KONSOLE_.*'
  r'|WT_SESSION|VTE_VERSION|WINDOWID|TMUX|TMUX_PANE|STY)$',
);

/// [base] dengan kubeconfig kita dan tanpa variabel yang mengalihkannya.
///
/// `KUBERC=off`: berkas `kuberc` bisa memberi perintah kubectl nilai bawaan
/// `--context` atau `--server`, yang mengalahkan KUBECONFIG.
Map<String, String> kubectlEnvironment(
  Map<String, String> base,
  String kubeconfigEnv,
) => {
  for (final e in base.entries)
    if (!_redirects.contains(e.key)) e.key: e.value,
  'KUBECONFIG': kubeconfigEnv,
  'KUBERC': 'off',
};

/// Cara menjalankan shell. [env] lengkap: jangan digabung dengan environment
/// lain.
class ShellLaunch {
  ShellLaunch._(this.executable, this.args, this.env, this._dir, this._nonce);

  final String executable;
  final List<String> args;
  final Map<String, String> env;
  final PrivateTempDir _dir;

  /// Membuat keluaran program lain tidak bisa mengaku sebagai penjaga.
  final String _nonce;

  /// Nomor laporan terakhir. Laporan lama yang diputar ulang (mis. `cat`
  /// rekaman sesi ini) diabaikan.
  int _seq = 0;

  /// Satu-satunya sumber untuk tampilan: hanya [ShellState.guaranteed] yang
  /// boleh tampil sebagai "menunjuk ke cluster ini".
  ValueListenable<ShellState> get state => _state;
  final _state = ValueNotifier(ShellState.starting);

  /// Yang dihapus [dispose].
  List<String> get cleanup => [_dir.path];

  void _set(ShellState s) {
    if (_state.value != ShellState.changed) _state.value = s;
  }

  /// Sambungkan ke `Terminal.onPrivateOSC`. OSC lain diabaikan.
  void onOsc(String code, List<String> args) {
    if (code != kShellSignalOsc ||
        args.length != 4 ||
        args[0] != 'hegiketok' ||
        args[1] != _nonce) {
      return;
    }
    final seq = int.tryParse(args[3]);
    if (seq == null || seq <= _seq) return;
    _seq = seq;
    switch (args[2]) {
      case 'prompt':
        _set(ShellState.guaranteed);
      case 'oldprompt':
        _old = _atPrompt = true;
        _set(_ahead ? ShellState.unconfirmed : ShellState.guaranteed);
      case 'run':
        _atPrompt = false;
        _set(ShellState.running);
      case 'changed':
        _set(ShellState.changed);
    }
  }

  static final _pasted = RegExp('\x1b\\[200~.*?\x1b\\[201~', dotAll: true);
  static final _enter = RegExp('[\r\n\x0f]');
  static final _endsInEnter = RegExp('[\r\n\x0f](?:\x1b\\[201~)?\$');

  // bash di bawah 4.4 tidak melaporkan `( … )`, jadi `(zsh)` yang sudah
  // diketik sebelum prompt muncul membuka shell lain tanpa diketahui. Yang
  // bisa diketahui app: apakah ada Enter yang dikirim saat prompt belum
  // tampil. Enter di sini termasuk yang di dalam tempelan, karena bash lama
  // menjalankannya juga.
  bool _old = false, _atPrompt = false;

  /// Mungkin ada baris yang belum dijalankan sejak prompt terakhir. Prompt
  /// yang tampil bukan buktinya: sesudahnya `(sleep 3)` yang diketik lebih
  /// dulu bisa sedang berjalan tanpa dilaporkan. Karena itu hanya dihapus oleh
  /// Enter di baris kosong, yang tidak bisa membuka shell lain.
  bool _ahead = false;

  /// Ada yang diketik sesudah Enter terakhir.
  bool _partial = false;

  /// Panggil untuk setiap masukan pengguna, sebelum dikirim ke PTY. Enter
  /// mengakhiri jaminan sampai prompt berikutnya, tanpa menunggu laporan
  /// shell.
  void onInput(String data) {
    final enters = _enter.allMatches(data).length;
    if (enters > 0) {
      final bare = !_partial && data.length == 1;
      _ahead = !_atPrompt || enters > 1 || (_ahead && !bare);
      _atPrompt = false;
      _partial = !_endsInEnter.hasMatch(data);
    } else if (data.isNotEmpty) {
      _partial = true;
    }
    final state = _state.value;
    if ((state == ShellState.guaranteed || state == ShellState.unconfirmed) &&
        (_old ? data : data.replaceAll(_pasted, '')).contains(_enter)) {
      _set(ShellState.running);
    }
  }

  /// Jaminan gugur karena hal di luar shell (mis. sesinya pindah server).
  void invalidate() => _set(ShellState.changed);

  /// Panggil setelah shell berhenti.
  Future<void> dispose() {
    invalidate();
    return _dir.dispose();
  }
}

/// Siapkan [shell] (path lengkap ke zsh, bash, atau fish) sebagai shell
/// interaktif dengan rc di [home]. Melempar [ShellRefused] untuk shell lain.
///
/// [contextText] adalah isi berkas konteks (yang pertama di
/// [kubeconfigEnv]) seperti ditulis app. Tidak dibaca dari berkasnya: rc atau
/// terminal lain bisa sudah mengubahnya. Untuk konteks tab cluster, pakai
/// `KubectlContext.openShell`.
///
/// [environment] adalah environment dasarnya (bawaan: milik app). `ZDOTDIR`
/// pengguna dibaca dari sana.
Future<ShellLaunch> kubectlShell({
  required String shell,
  required String kubeconfigEnv,
  required String home,
  required String contextText,
  Map<String, String>? environment,
  Directory? base,
}) async {
  final kind = shell.split('/').last;
  if (!const {'zsh', 'bash', 'fish'}.contains(kind)) {
    throw ShellRefused(
      'Shell "$shell" belum didukung untuk terminal kubectl, karena app tidak '
      'bisa memastikan kubectl di dalamnya menunjuk ke cluster ini. Pakai '
      'zsh, bash, atau fish sebagai shell login.',
    );
  }
  if (!shell.startsWith('/') || !File(shell).existsSync()) {
    throw ShellRefused(
      'Shell "$shell" tidak ditemukan. Periksa shell login Anda (\$SHELL).',
    );
  }
  for (final v in [shell, kubeconfigEnv, home, contextText]) {
    if (v.isEmpty || v.contains('\x00')) {
      throw const ShellRefused('Path untuk terminal kubectl tidak valid.');
    }
  }
  final env = kubectlEnvironment(
    environment ?? Platform.environment,
    kubeconfigEnv,
  )..removeWhere((k, _) => _terminalOwned.hasMatch(k));
  env['HOME'] = home;
  final random = Random.secure();
  final nonce = [
    for (var i = 0; i < 16; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();

  final dir = await PrivateTempDir.create(base: base);
  try {
    final zdotdir = env['ZDOTDIR'];
    final quote = kind == 'fish' ? _fishQuote : _quote;
    final values = {
      'KUBECONFIG': quote(kubeconfigEnv),
      'OVERLAY': quote(kubeconfigEnv.split(':').first),
      // fish membandingkan tanpa baris baru di akhir.
      'TEXT': quote(kind == 'fish' ? contextText.trimRight() : contextText),
      'DIR': quote(dir.path),
      'ZSET': zdotdir == null ? '0' : '1',
      'ZDIR': quote(zdotdir ?? ''),
      'OSC': kShellSignalOsc,
      'NONCE': nonce,
      'REDIRECTS': _redirects.join(' '),
      'REDIRECTED': '"${_redirects.map((n) => '\${$n-}').join()}"',
      for (final e in _notes.entries) e.key: quote('HegiKetok: ${e.value}'),
    };
    String fill(String script) => script.replaceAllMapped(
      RegExp('@@([A-Z]+)@@'),
      (m) => values[m[1]] ?? (throw StateError('@@${m[1]}@@')),
    );
    final List<String> args;
    switch (kind) {
      case 'zsh':
        await dir.write('.zshenv', '${fill(_zsh)}\n${_zshFile('.zshenv')}');
        for (final name in ['.zprofile', '.zshrc', '.zlogin']) {
          await dir.write(name, _zshFile(name));
        }
        env['ZDOTDIR'] = dir.path;
        // Login dan interaktif, sama seperti environment yang dibaca app.
        args = ['-l', '-i'];
      case 'bash':
        args = ['--init-file', await dir.write('bashrc', fill(_bash)), '-i'];
      default:
        final f = await dir.write('init.fish', fill(_fish));
        args = ['-l', '-i', '--init-command', 'source ${_fishQuote(f)}'];
    }
    return ShellLaunch._(shell, args, env, dir, nonce);
  } catch (_) {
    await dir.dispose();
    rethrow;
  }
}

/// Kutip untuk zsh dan bash.
String _quote(String s) => "'${s.replaceAll("'", r"'\''")}'";

String _fishQuote(String s) =>
    "'${s.replaceAll(r'\', r'\\').replaceAll("'", r"\'")}'";

const _notes = {
  'NRC':
      'berkas rc Anda menyetel KUBECONFIG. Di terminal ini yang berlaku tetap '
      'cluster di judulnya, tetapi shell baru yang dibuka dari sini (zsh, '
      'bash, tmux) membaca rc lagi dan memakai KUBECONFIG dari rc.',
  'NRESTORED':
      'berkas rc Anda mengubah konteks atau namespace kubectl (kubectl '
      'config). Di terminal ini dikembalikan ke cluster di judulnya.',
  'NHOOK':
      'sebuah hook shell mengubah KUBECONFIG atau variabel kubectl/helm. '
      'Nilainya dikembalikan ke cluster di judul terminal ini.',
  'NCHANGED':
      'KUBECONFIG atau variabel kubectl/helm diubah. kubectl di terminal ini '
      'tidak lagi dijamin menunjuk ke cluster di judulnya. Buka terminal '
      'baru untuk jaminan itu.',
  'NCONTEXT':
      'berkas konteks terminal ini berubah atau hilang (mis. karena kubectl '
      'config use-context). kubectl di sini tidak lagi dijamin menunjuk ke '
      'cluster di judulnya. Buka terminal baru untuk jaminan itu.',
  'NREMOVED':
      'alias atau fungsi ini tidak bisa dipastikan menjalankan kubectl pada '
      'cluster di judul terminal, jadi tidak dipakai di sini:',
  'NOTHERS':
      'alias ini memilih cluster atau namespace sendiri, bukan yang di judul '
      'terminal ini:',
  'NLATE':
      'alias atau fungsi ini berubah dan tidak bisa dipastikan menjalankan '
      'kubectl pada cluster di judul terminal. Tidak ada jaminan lagi di '
      'terminal ini:',
  'NSCRIPT':
      'kubectl di PATH adalah skrip, bukan program kubectl. App tidak bisa '
      'memastikan cluster yang dipilihnya:',
  'NAFTER':
      'sebuah trap DEBUG atau hook Anda berjalan sesudah app memeriksa dan '
      'sebelum perintah, jadi kubectl di terminal ini tidak dijamin menunjuk '
      'ke cluster di judulnya. Hapus trap atau hook itu, lalu buka terminal '
      'baru.',
  'NFUNCTION':
      'trap DEBUG Anda berjalan sebelum setiap perintah dan bisa mengubah '
      'fungsi kubectl, k, oc, atau helm Anda, jadi kubectl di terminal ini '
      'tidak dijamin menunjuk ke cluster di judulnya. Hapus trap atau fungsi '
      'itu, lalu buka terminal baru.',
  'NREFUSED':
      'berkas rc Anda mengunci (readonly) KUBECONFIG, variabel kubectl/helm, '
      'atau fungsi kubectl, jadi app tidak bisa memastikan kubectl menunjuk '
      'ke cluster ini. Terminal ditutup. Hapus kunci itu dari rc, lalu buka '
      'lagi.',
};

// Alias dan fungsi bernama kubectl, k, oc, dan helm memakai daftar yang
// DIIZINKAN: hanya yang berujung di alat aslinya (atau kubecolor) tanpa
// pilihan cluster/namespace. Argumen lain boleh asal polos; opsi pendek
// hanya -o dan -v, karena -s, -n, dan -A bisa digabung dengan yang lain.

// --- zsh --------------------------------------------------------------------

/// Dibaca paling awal: fungsinya di-parse sebelum alias dan opsi pengguna ada.
const _zsh = r'''
# Dibuat HegiKetok, dihapus saat terminal ditutup.
typeset -g _hegiketok_state=start _hegiketok_rc=0 _hegiketok_hooked=0 _hegiketok_seq=0
typeset -g _hegiketok_text= _hegiketok_word= _hegiketok_path= _hegiketok_script=
typeset -g _hegiketok_zset=@@ZSET@@ _hegiketok_zdir=@@ZDIR@@

# Opsi pengguna tidak berlaku di fungsi-fungsi ini dan yang dipanggilnya.
# Trap DEBUG-nya juga tidak: zsh menjalankannya di dalam fungsi, jadi nilai
# yang baru diperiksa bisa langsung diubah lagi. `emulate -L` membuat
# `trap - DEBUG` berlaku sampai fungsinya selesai saja.
# Ditulis di tiap pintu masuk, bukan lewat eval: eval memakai alias pengguna.
_hegiketok_user_dir() {
  builtin emulate -L zsh; builtin setopt no_err_exit no_err_return unset no_xtrace no_all_export no_warn_create_global no_warn_nested_var
  if [[ $_hegiketok_zset == 1 ]]; then ZDOTDIR="$_hegiketok_zdir"; else builtin unset ZDOTDIR; fi
  _hegiketok_home
}
_hegiketok_our_dir() {
  builtin emulate -L zsh; builtin setopt no_err_exit no_err_return unset no_xtrace no_all_export no_warn_create_global no_warn_nested_var
  if [[ -n "${ZDOTDIR+x}" ]]; then
    _hegiketok_zset=1; _hegiketok_zdir="$ZDOTDIR"
  else
    _hegiketok_zset=0; _hegiketok_zdir=
  fi
  ZDOTDIR=@@DIR@@
}
# /etc/zshrc menaruh riwayat di ZDOTDIR, yang saat itu masih folder ini.
_hegiketok_home() {
  local n d=@@DIR@@
  for n in HISTFILE SHELL_SESSION_DIR SHELL_SESSION_FILE SHELL_SESSION_HISTFILE \
      SHELL_SESSION_HISTFILE_NEW SHELL_SESSION_HISTFILE_SHARED SHELL_SESSION_TIMESTAMP_FILE; do
    if [[ "${(P)n-}" == "$d"/* ]]; then
      : "${(P)n::=${ZDOTDIR:-$HOME}${${(P)n}#"$d"}}"
    fi
  done
}
# Hanya jenis yang kita pasang: teks biasa yang diekspor, boleh dikunci atau
# terikat ke daftar (typeset -T). Daftar terbaca sama di sini, tetapi tidak
# sampai ke kubectl; pemformat (typeset -L) menyembunyikan sisa nilainya.
_hegiketok_ours() {
  [[ "${KUBECONFIG-}" == @@KUBECONFIG@@ && "${KUBERC-}" == off && -z @@REDIRECTED@@ \
    && "${(t)KUBECONFIG}" == scalar(|-readonly)(|-tied)-export \
    && "${(t)KUBERC}" == scalar(|-readonly)(|-tied)-export ]]
}
_hegiketok_set() {
  local n
  for n in KUBECONFIG KUBERC @@REDIRECTS@@; do
    [[ "${(Pt)n}" == *readonly* ]] && return 1
    builtin unset "$n"
  done
  builtin typeset -gx KUBECONFIG=@@KUBECONFIG@@ KUBERC=off
  _hegiketok_ours
}
_hegiketok_note() { builtin print -ru2 -- "$1"; }
_hegiketok_signal() {
  (( _hegiketok_seq += 1 ))
  builtin printf '\e]@@OSC@@;hegiketok;@@NONCE@@;%s;%s\a' "$1" "$_hegiketok_seq"
}
_hegiketok_changed() {
  _hegiketok_state=changed
  _hegiketok_signal changed
  _hegiketok_note "$1"
}
_hegiketok_refuse() { _hegiketok_note @@NREFUSED@@; builtin exit 1; }
_hegiketok_intact() {
  _hegiketok_text=
  { IFS= builtin read -rd '' _hegiketok_text < @@OVERLAY@@ } 2>/dev/null
  [[ "$_hegiketok_text" == @@TEXT@@ && ! -L @@OVERLAY@@ ]]
}
# Berkas baru 0600 yang menggantikan yang lama sekaligus, tanpa pernah menulis
# lewat path lama (bisa berupa tautan). -h (BSD) dan -T (GNU): tautan ke
# folder pun diganti, bukan diisi.
_hegiketok_restore() {
  (
    builtin umask 077
    builtin set -C
    builtin printf '%s' @@TEXT@@ > @@OVERLAY@@.baru || builtin exit 1
    command mv -fh @@OVERLAY@@.baru @@OVERLAY@@ || command mv -fT @@OVERLAY@@.baru @@OVERLAY@@
  ) 2>/dev/null
  _hegiketok_intact
}
# Kata pertama dari perintah polos $1 ke _hegiketok_word; gagal bila memuat
# pilihan cluster atau apa pun selain kata dan opsi polos.
_hegiketok_plain() {
  local -a w
  local a
  [[ "$1" == *[^[:alnum:][:space:]./:=_,@%+\\-]* ]] && return 1
  w=(${=1})
  while [[ "${w[1]-}" == (command|noglob|nocorrect) ]]; do shift w; done
  _hegiketok_word="${${w[1]-}#\\}"
  [[ -n "$_hegiketok_word" && "$_hegiketok_word" != *[=/\\]* ]] || return 1
  shift w
  for a in "${w[@]}"; do
    case "$a" in
      *\\*) return 1 ;;
      --(context|kubeconfig|cluster|server|user|username|password|token|as|as-*|namespace|all-namespaces|kube-*|certificate-authority|client-*|insecure-*|tls-*)(|=*)) return 1 ;;
      --*|-[ov]*) ;;
      -*) return 1 ;;
    esac
  done
  return 0
}
_hegiketok_bad() {
  local n="$1" v seen=' '
  while :; do
    if [[ "$seen" != *" $n "* ]] && (( ${+aliases[$n]} || ${+galiases[$n]} )); then
      seen+="$n "
      v="${aliases[$n]-${galiases[$n]-}}"
    elif (( ${+functions[$n]} )); then
      [[ "$seen" == *" $n() "* ]] && return 0
      seen+="$n() "
      v="${functions[$n]}"
      [[ "$v" == *'"$@"' && "$v" != *$'\n'* ]] || return 0
      v="${v%\"\$@\"}"
      if [[ "${v##[[:space:]]#}" == command[[:space:]]* ]]; then
        _hegiketok_plain "$v" || return 0
        [[ "$_hegiketok_word" == (kubectl|oc|helm|kubecolor) ]] && return 1
        return 0
      fi
    elif [[ "$n" == (kubectl|oc|helm|kubecolor) || ( "$n" == k && "$1" == k && "$seen" == ' ' ) ]]; then
      return 1
    else
      return 0
    fi
    _hegiketok_plain "$v" || return 0
    n="$_hegiketok_word"
  done
}
_hegiketok_check_path() {
  [[ "$PATH" == "$_hegiketok_path" ]] && return
  _hegiketok_path="$PATH"
  local f="${commands[kubectl]-}" b=
  [[ -n "$f" && "$f" != "$_hegiketok_script" ]] || return
  { builtin read -u 0 -k 2 b < "$f" } 2>/dev/null
  if [[ "$b" == '#!' ]]; then
    _hegiketok_script="$f"
    _hegiketok_note @@NSCRIPT@@" $f"
  fi
}
_hegiketok_check() {
  [[ $_hegiketok_state == ok ]] || return 0
  if ! _hegiketok_intact; then _hegiketok_changed @@NCONTEXT@@; return; fi
  local n; local -a bad
  for n in kubectl k oc helm; do _hegiketok_bad "$n" && bad+=("\"$n\""); done
  (( $#bad )) && _hegiketok_changed @@NLATE@@" $bad"
  return 0
}
# Trap DEBUG berjalan sesudah semua hook, tepat sebelum tiap perintah, jadi
# isinya tidak bisa diperiksa; begitu juga hook di belakang penjaga.
# $1: daftar trap, lewat $( ) dan bukan berkas: isinya milik pengguna. Tanpa
# "ok" di akhir, daftarnya tidak terbaca: anggap ada.
_hegiketok_after() {
  [[ $_hegiketok_state == ok ]] || return 0
  if [[ "$1" != *ok || "$1" == *' DEBUG'$'\n'* || "$1" == *TRAPDEBUG* || "${2:-_hegiketok_last_preexec}" != _hegiketok_last_preexec ]]; then
    _hegiketok_changed @@NAFTER@@
  fi
  return 0
}
# Yang berbeda di sini diubah oleh hook, bukan oleh perintah pengguna.
_hegiketok_enforce() {
  [[ $_hegiketok_state != changed ]] || return 0
  _hegiketok_ours && return 0
  _hegiketok_set || _hegiketok_refuse
  if [[ $_hegiketok_hooked == 0 ]]; then
    _hegiketok_hooked=1
    _hegiketok_note @@NHOOK@@
  fi
}
_hegiketok_arrange() {
  local h
  for h in precmd preexec chpwd; do
    # Fungsi polos berjalan sebelum daftar hook: jadikan bagian daftarnya.
    if (( ${+functions[$h]} )); then
      [[ "${functions[$h]}" == "builtin autoload"* ]] && builtin autoload +X "$h"
      functions[_hegiketok_user_$h]="${functions[$h]}"
      builtin unfunction "$h"
      set -A ${h}_functions _hegiketok_user_$h "${(@)${(P)${:-${h}_functions}}:#_hegiketok_user_*}"
    fi
    set -A ${h}_functions _hegiketok_first_$h \
      "${(@)${(P)${:-${h}_functions}}:#(_hegiketok_first_*|_hegiketok_last_*|)}" _hegiketok_last_$h
  done
}
_hegiketok_begin() {
  local n; local -a bad
  if ! _hegiketok_intact; then
    if ! _hegiketok_restore; then _hegiketok_changed @@NCONTEXT@@; return 0; fi
    _hegiketok_note @@NRESTORED@@
  fi
  for n in kubectl k oc helm; do _hegiketok_bad "$n" && bad+=("$n"); done
  for n in $bad; do
    builtin unalias -- "$n"
    builtin unfunction -- "$n"
  done 2>/dev/null
  for n in $bad; do _hegiketok_bad "$n" && _hegiketok_refuse; done
  (( $#bad )) && _hegiketok_note @@NREMOVED@@" ${(j:, :)bad}"
  bad=()
  for n in "${(@k)aliases}"; do
    [[ "${aliases[$n]}" == (|*[^[:alnum:]])(kubectl|helm|oc)(|[^[:alnum:]]*) ]] || continue
    _hegiketok_plain "${aliases[$n]}" || [[ "${aliases[$n]}" != *(--(context|kubeconfig|cluster|server|namespace|kube-context|user)|KUBECONFIG=|[[:space:]]-[ns])* ]] || bad+=("$n")
  done
  (( $#bad )) && _hegiketok_note @@NOTHERS@@" ${(j:, :)bad}"
  [[ $_hegiketok_rc == 1 ]] && _hegiketok_note @@NRC@@
  _hegiketok_state=ok
}
_hegiketok_first_precmd() {
  builtin emulate -L zsh; builtin setopt no_err_exit no_err_return unset no_xtrace no_all_export no_warn_create_global no_warn_nested_var extended_glob; builtin trap - DEBUG
  [[ $_hegiketok_state == ok ]] && ! _hegiketok_ours && _hegiketok_changed @@NCHANGED@@
  return 0
}
_hegiketok_first_chpwd() { _hegiketok_first_precmd; }
# Antara prompt dan perintah tidak ada perintah pengguna: itu hook yang baru
# dipasang di belakang penjaga, atau widget.
_hegiketok_first_preexec() {
  builtin emulate -L zsh; builtin setopt no_err_exit no_err_return unset no_xtrace no_all_export no_warn_create_global no_warn_nested_var extended_glob; builtin trap - DEBUG
  [[ $_hegiketok_state == ok ]] && ! _hegiketok_ours && _hegiketok_hooked=0
  _hegiketok_enforce
}
_hegiketok_last_chpwd() {
  builtin emulate -L zsh; builtin setopt no_err_exit no_err_return unset no_xtrace no_all_export no_warn_create_global no_warn_nested_var extended_glob; builtin trap - DEBUG
  _hegiketok_enforce
}
_hegiketok_last_preexec() {
  builtin emulate -L zsh; builtin setopt no_err_exit no_err_return unset no_xtrace no_all_export no_warn_create_global no_warn_nested_var extended_glob
  local traps="$(\builtin \trap && \builtin \print -r -- \ok)"
  builtin trap - DEBUG
  _hegiketok_enforce
  _hegiketok_check
  _hegiketok_after "$traps" "${preexec_functions[-1]}"
  _hegiketok_signal run
}
_hegiketok_last_precmd() {
  builtin emulate -L zsh; builtin setopt no_err_exit no_err_return unset no_xtrace no_all_export no_warn_create_global no_warn_nested_var extended_glob
  local traps="$(\builtin \trap && \builtin \print -r -- \ok)"
  builtin trap - DEBUG
  _hegiketok_enforce
  _hegiketok_arrange
  if [[ $_hegiketok_state == start ]]; then _hegiketok_begin; else _hegiketok_check; fi
  _hegiketok_after "$traps"
  _hegiketok_check_path
  [[ $_hegiketok_state == ok ]] && _hegiketok_signal prompt
  return 0
}
_hegiketok_finish() {
  builtin emulate -L zsh; builtin setopt no_err_exit no_err_return unset no_xtrace no_all_export no_warn_create_global no_warn_nested_var extended_glob; builtin trap - DEBUG
  [[ "${KUBECONFIG-}" == @@KUBECONFIG@@ ]] || _hegiketok_rc=1
  _hegiketok_set || _hegiketok_refuse
  _hegiketok_home
  _hegiketok_arrange
}
''';

/// Baca berkas pengguna [name] di tingkat teratas (bukan di dalam fungsi,
/// supaya `typeset` di sana tetap global) dengan `ZDOTDIR`-nya sendiri.
/// `always`: galat di rc tidak boleh melewati bagian kita.
String _zshFile(String name) =>
    '''
\\_hegiketok_user_dir
{
  if [[ -r "\${ZDOTDIR:-\$HOME}/$name" ]]; then
    \\. "\${ZDOTDIR:-\$HOME}/$name"
  fi
} always {
  TRY_BLOCK_ERROR=0
  ${name == '.zlogin' ? '\\_hegiketok_finish' : '\\_hegiketok_our_dir'}
}
''';

// --- bash -------------------------------------------------------------------

/// bash 3.2 (bawaan macOS) ke atas. `--init-file` tidak dibaca shell login,
/// jadi berkas loginnya dibaca dari sini; `shopt login_shell` tetap mati dan
/// `.bash_logout` tidak dijalankan.
///
/// Perintah yang mulai berjalan diketahui dari trap DEBUG. Bash tidak
/// menjalankannya untuk `( … )`; PS0 (bash 4.4+) melaporkan itu juga.
///
/// Yang dipanggil dari trap DEBUG tidak boleh membuat proses (`$( )`, pipa,
/// program lain): di bash 3.2 itu memecah pipa pengguna ke beberapa grup
/// proses, sehingga Ctrl-C dan Ctrl-Z hanya mengenai sebagian dan /dev/tty
/// tidak bisa dibaca. Jadi isi alias dan fungsi hanya diperiksa di prompt.
/// Alias cukup di sana, karena bash menggantinya saat baris dibaca.
///
/// Trap DEBUG pengguna selalu dibungkus supaya tidak melihat perintah
/// kita: banyak kerangka "preexec" bersiap di akhir PROMPT_COMMAND dan
/// menganggap perintah berikutnya diketik pengguna. Selama PROMPT_COMMAND
/// berjalan, `trap` adalah fungsi kita, supaya trap yang dipasang di sana
/// juga dibungkus sebelum perintah kita berikutnya.
///
/// Di `$( )`, bash 3.2 memakai alias pengguna saat dijalankan: perintah di
/// sana selalu diawali `\`.
const _bash = r'''
# Dibuat HegiKetok, dihapus saat terminal ditutup.
_hegiketok_state=start _hegiketok_rc=0 _hegiketok_hooked=0 _hegiketok_seq=0
_hegiketok_text= _hegiketok_word= _hegiketok_path= _hegiketok_script= _hegiketok_at=0 _hegiketok_trap=
_hegiketok_version=$(( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] ))
_hegiketok_s=0 _hegiketok_a= _hegiketok_user= _hegiketok_dirty=0 _hegiketok_own=0
_hegiketok_odd=0 _hegiketok_tty= _hegiketok_f=0
# Dari pemeriksaan di prompt: nama yang saat itu bukan fungsi, bukan alias,
# dan apakah ada yang berupa fungsi.
_hegiketok_nofunc= _hegiketok_noalias= _hegiketok_func=0 _hegiketok_pipe=0
_hegiketok_ps0='\e]@@OSC@@;hegiketok;@@NONCE@@;run;$(( _hegiketok_seq += 1 ))\a'
# Di tingkat teratas, bukan di fungsi: di dalam fungsi trap DEBUG tidak
# terlihat dan dikembalikan lagi saat fungsinya selesai. Hook pengguna di
# antaranya melihat $? dan $_ dari perintah yang diketik.
# `&&` menjaga $? pengguna tanpa memicu `set -e`.
_hegiketok_head='_hegiketok_s=$? _hegiketok_a=$_; _hegiketok_mute; if _hegiketok_first "$(\builtin trap -p DEBUG)"; then \builtin trap -- "$_hegiketok_trap" DEBUG; fi; _hegiketok_unmute; _hegiketok_status "$_hegiketok_a" && : "$_hegiketok_a"'
_hegiketok_tail='if _hegiketok_last; then \builtin trap -- "$_hegiketok_trap" DEBUG; fi; _hegiketok_at=1'

# $1 teks biasa yang diekspor? Daftar terbaca sama di sini (unsur pertamanya),
# tetapi bash tidak mengekspornya; nameref (-n) menunjukkan sifat tujuannya.
# Sifat lain yang boleh (r, t, i, l, u, c) tidak mengubah yang diterima
# program: nilainya dibandingkan tersendiri, setiap kali. Tanpa proses baru:
# sebelum 4.4, compgen menjawab lewat statusnya, dan hanya daftar asosiatif
# yang tidak punya unsur "0+0" (selain itu indeksnya dihitung: 0).
_hegiketok_exported() {
  if (( _hegiketok_version >= 404 )); then
    local _hk_a
    if [[ $1 == KUBERC ]]; then _hk_a="${KUBERC@a}"; else _hk_a="${KUBECONFIG@a}"; fi
    [[ "$_hk_a" == *x* && "$_hk_a" != *[!xrtiluc]* ]] && ! builtin test -R "$1"
  else
    builtin compgen -e -X "!$1" >/dev/null && ! builtin compgen -A arrayvar -X "!$1" >/dev/null \
      && [[ "${KUBECONFIG[0+0]-}" == "${KUBECONFIG-}" && "${KUBERC[0+0]-}" == "${KUBERC-}" ]]
  fi
}
_hegiketok_ours() {
  [[ "${KUBECONFIG-}" == @@KUBECONFIG@@ && "${KUBERC-}" == off && -z @@REDIRECTED@@ ]] \
    && _hegiketok_exported KUBECONFIG && _hegiketok_exported KUBERC
}
_hegiketok_set() {
  # Tanpa -n, unset menghapus tujuan sebuah nameref, bukan nameref-nya.
  if (( _hegiketok_version >= 403 )); then
    builtin unset -n KUBECONFIG KUBERC @@REDIRECTS@@ || return 1
  fi
  builtin unset -v KUBECONFIG KUBERC @@REDIRECTS@@ || return 1
  builtin export KUBECONFIG=@@KUBECONFIG@@ KUBERC=off || return 1
  _hegiketok_ours
}
# Dari trap DEBUG, stdout dan stderr bisa sudah dialihkan ke berkas atau
# variabel pengguna: { cmd; } > berkas.
_hegiketok_put() {
  if [[ -n "$_hegiketok_tty" ]]; then
    { builtin printf "$@" > /dev/tty; } 2>/dev/null && return 0
    builtin printf "$@" >&2
    return 0
  fi
  builtin printf "$@"
}
_hegiketok_note() { _hegiketok_put '%s\n' "$1" >&2; }
_hegiketok_signal() {
  _hegiketok_seq=$(( _hegiketok_seq + 1 ))
  _hegiketok_put '\033]@@OSC@@;hegiketok;@@NONCE@@;%s;%s\007' "$1" "$_hegiketok_seq"
}
_hegiketok_changed() {
  _hegiketok_state=changed
  _hegiketok_signal changed
  _hegiketok_note "$1"
}
_hegiketok_refuse() { _hegiketok_note @@NREFUSED@@; builtin exit 1; }
_hegiketok_intact() {
  _hegiketok_text=
  { IFS= builtin read -r -d '' _hegiketok_text < @@OVERLAY@@; } 2>/dev/null
  [[ "$_hegiketok_text" == @@TEXT@@ && ! -L @@OVERLAY@@ ]]
}
# Berkas baru 0600 yang menggantikan yang lama sekaligus, tanpa pernah menulis
# lewat path lama (bisa berupa tautan). -h (BSD) dan -T (GNU): tautan ke
# folder pun diganti, bukan diisi.
_hegiketok_restore() {
  (
    builtin umask 077
    builtin set -C
    builtin printf '%s' @@TEXT@@ > @@OVERLAY@@.baru || builtin exit 1
    command mv -fh @@OVERLAY@@.baru @@OVERLAY@@ || command mv -fT @@OVERLAY@@.baru @@OVERLAY@@
  ) 2>/dev/null
  _hegiketok_intact
}
# Kata pertama dari perintah polos $1 ke _hegiketok_word; gagal bila memuat
# pilihan cluster atau apa pun selain kata dan opsi polos.
_hegiketok_plain() {
  local IFS=$' \t\n' _hk_a _hk_first=1 _hk_re='[^[:alnum:][:space:]./:=_,@%+\-]'
  local _hk_deny='^--(context|kubeconfig|cluster|server|user|username|password|token|as|as-.*|namespace|all-namespaces|kube-.*|certificate-authority|client-.*|insecure-.*|tls-.*)(=.*)?$'
  _hk_a="${1//\\/}"
  [[ "$_hk_a" =~ $_hk_re ]] && return 1
  _hegiketok_word=
  # Tanpa karakter glob, jadi pemecahan kata ini aman.
  for _hk_a in $1; do
    if [[ $_hk_first == 1 ]]; then
      [[ "$_hk_a" == command ]] && continue
      _hk_first=0
      _hegiketok_word="${_hk_a#\\}"
      [[ "$_hegiketok_word" == *[=/\\]* ]] && return 1
      continue
    fi
    [[ "$_hk_a" == *\\* || "$_hk_a" =~ $_hk_deny ]] && return 1
    case "$_hk_a" in --*|-o*|-v*) ;; -*) return 1 ;; esac
  done
  [[ -n "$_hegiketok_word" ]]
}
_hegiketok_alias() {
  if (( _hegiketok_version >= 400 )); then
    _hegiketok_text="${BASH_ALIASES[$1]-}"
  else
    local _hk_d
    _hk_d="$(\builtin alias "$1" 2>/dev/null)"
    builtin eval "_hegiketok_text=${_hk_d#*=}" # dikutip oleh bash sendiri
  fi
}
_hegiketok_bad() {
  local _hk_n="$1" _hk_v _hk_seen=' ' _hk_lead='^[[:space:]]*command[[:space:]]' _hk_nl=$'\n'
  local _hk_open="{ $_hk_nl" _hk_close="$_hk_nl}"
  while :; do
    if [[ "$_hk_seen" != *" $_hk_n "* ]] && builtin alias "$_hk_n" >/dev/null 2>&1; then
      _hk_seen="$_hk_seen$_hk_n "
      _hegiketok_alias "$_hk_n"
      _hk_v="$_hegiketok_text"
    elif builtin declare -F "$_hk_n" >/dev/null 2>&1; then
      [[ "$_hk_seen" == *" $_hk_n() "* ]] && return 0
      _hk_seen="$_hk_seen$_hk_n() "
      _hegiketok_func=1
      _hk_v="$(\builtin declare -f "$_hk_n")"
      _hk_v="${_hk_v#*"$_hk_open"}"; _hk_v="${_hk_v%"$_hk_close"}"
      [[ "$_hk_v" == *'"$@"' && "$_hk_v" != *$'\n'* ]] || return 0
      _hk_v="${_hk_v%\"\$@\"}"
      if [[ "$_hk_v" =~ $_hk_lead ]]; then
        _hegiketok_plain "$_hk_v" || return 0
        case "$_hegiketok_word" in kubectl|oc|helm|kubecolor) return 1 ;; esac
        return 0
      fi
    else
      _hegiketok_nofunc="$_hegiketok_nofunc $_hk_n"
      [[ "$_hk_seen" == *" $_hk_n "* ]] || _hegiketok_noalias="$_hegiketok_noalias $_hk_n"
      case "$_hk_n" in kubectl|oc|helm|kubecolor) return 1 ;; esac
      [[ "$_hk_n" == k && "$1" == k && "$_hk_seen" == ' ' ]] && return 1
      return 0
    fi
    _hegiketok_plain "$_hk_v" || return 0
    _hk_n="$_hegiketok_word"
  done
}
_hegiketok_check_path() {
  [[ "$PATH" == "$_hegiketok_path" ]] && return 0
  _hegiketok_path="$PATH"
  local _hk_f _hk_b=
  _hk_f="$(\builtin type -P kubectl)"
  [[ -n "$_hk_f" && "$_hk_f" != "$_hegiketok_script" ]] || return 0
  { IFS= LC_ALL=C builtin read -r -n 2 _hk_b < "$_hk_f"; } 2>/dev/null
  if [[ "$_hk_b" == '#!' ]]; then
    _hegiketok_script="$_hk_f"
    _hegiketok_note @@NSCRIPT@@" $_hk_f"
  fi
}
# Nama alat yang tidak aman, ke _hegiketok_text.
_hegiketok_tools() {
  local _hk_n _hk_bad=
  _hegiketok_nofunc= _hegiketok_noalias= _hegiketok_func=0
  for _hk_n in kubectl k oc helm; do
    if _hegiketok_bad "$_hk_n"; then _hk_bad="$_hk_bad $_hk_n"; fi
  done
  _hegiketok_text="$_hk_bad"
}
# Di prompt. Fungsi pengguna tidak bisa diperiksa lagi sebelum perintah
# (lihat _hegiketok_verify), padahal trap DEBUG-nya bisa mengubahnya.
_hegiketok_check() {
  [[ $_hegiketok_state == ok ]] || return 0
  if ! _hegiketok_intact; then _hegiketok_changed @@NCONTEXT@@; return 0; fi
  _hegiketok_tools
  if [[ -n "$_hegiketok_text" ]]; then
    _hegiketok_changed @@NLATE@@"$_hegiketok_text"
  elif [[ $_hegiketok_odd == 1 ]]; then
    _hegiketok_changed @@NAFTER@@
  elif [[ -n "$_hegiketok_user" && $_hegiketok_func == 1 ]]; then
    _hegiketok_changed @@NFUNCTION@@
  fi
}
# Yang berbeda di sini diubah oleh hook, bukan oleh perintah pengguna.
_hegiketok_enforce() {
  [[ $_hegiketok_state != changed ]] || return 0
  if _hegiketok_ours; then return 0; fi
  _hegiketok_set 2>/dev/null || _hegiketok_refuse
  if [[ $_hegiketok_hooked == 0 ]]; then
    _hegiketok_hooked=1
    _hegiketok_note @@NHOOK@@
  fi
}
_hegiketok_arrange() {
  local _hk_nl=$'\n' _hk_p
  if (( _hegiketok_version >= 501 )) && [[ -n "${PROMPT_COMMAND+x}" ]] && [[ "${PROMPT_COMMAND@a}" == *a* ]]; then
    local -a _hk_keep
    _hk_keep=()
    for _hk_p in "${PROMPT_COMMAND[@]}"; do
      [[ -z "$_hk_p" || "$_hk_p" == "$_hegiketok_head" || "$_hk_p" == "$_hegiketok_tail" ]] || _hk_keep+=("$_hk_p")
    done
    PROMPT_COMMAND=("$_hegiketok_head" "${_hk_keep[@]}" "$_hegiketok_tail")
  else
    _hk_p="${PROMPT_COMMAND-}"
    if [[ "$_hk_p" != "$_hegiketok_head$_hk_nl"*"$_hk_nl$_hegiketok_tail" ]]; then
      _hk_p="${_hk_p//"$_hegiketok_tail"/:}"
      _hk_p="${_hk_p//"$_hegiketok_head"/:}"
      PROMPT_COMMAND="$_hegiketok_head$_hk_nl$_hk_p$_hk_nl$_hegiketok_tail"
    fi
  fi
  # Shell bersarang tidak punya fungsi-fungsi ini.
  builtin export -n PROMPT_COMMAND
  if (( _hegiketok_version >= 404 )); then
    [[ "${PS0-}" == "$_hegiketok_ps0"* ]] || PS0="$_hegiketok_ps0${PS0-}"
    builtin export -n PS0
  fi
}
# Periksa yang akan diterima perintah berikutnya, tanpa proses baru. Yang
# berbeda tidak dikembalikan: di sini tidak bisa dibedakan dari perintah yang
# diketik (`export KUBECONFIG=x; kubectl …`).
_hegiketok_verify() {
  [[ $_hegiketok_state == ok ]] || return 0
  if ! _hegiketok_ours; then _hegiketok_changed @@NCHANGED@@; return 0; fi
  if ! _hegiketok_intact; then _hegiketok_changed @@NCONTEXT@@; return 0; fi
  local _hk_n
  for _hk_n in $_hegiketok_nofunc; do
    if builtin declare -F "$_hk_n" >/dev/null; then _hegiketok_changed @@NLATE@@" $_hk_n"; return 0; fi
  done
  # Hanya sebelum perintah pertama: sesudahnya bisa alias yang diketik, dan
  # itu diperiksa di prompt berikutnya, sebelum bisa dipakai.
  [[ $1 == first ]] || return 0
  for _hk_n in $_hegiketok_noalias; do
    if builtin alias "$_hk_n" >/dev/null 2>&1; then _hegiketok_changed @@NLATE@@" $_hk_n"; return 0; fi
  done
}
# Sesudah trap pengguna, sebelum perintahnya. Tanpa trap pengguna cukup
# sekali per baris; trap pengguna bisa mengubah sesuatu sebelum tiap perintah.
# Argumen: isi PIPESTATUS, lalu $_. bash 3.2 tidak mengembalikan PIPESTATUS
# sesudah trap; _hegiketok_pipe mengembalikannya (lihat _hegiketok_build).
_hegiketok_debug() {
  local _hk_s=$? _hk_i=0 IFS=$' \t\n'
  _hegiketok_pipe=0
  while [[ $# -gt 1 ]]; do
    _hegiketok_pipe="$_hegiketok_pipe,PIPESTATUS[$_hk_i]=${1:-0}"
    _hk_i=$(( _hk_i + 1 ))
    shift
  done
  if [[ -z "${COMP_LINE+x}${READLINE_LINE+x}" ]]; then
    _hegiketok_tty=1
    if [[ $_hegiketok_at == 1 ]]; then
      _hegiketok_at=0
      _hegiketok_verify first
      _hegiketok_signal run
    else
      _hegiketok_verify next
    fi
    _hegiketok_tty=
  fi
  if [[ -z "$_hegiketok_user" ]]; then return 0; fi
  return $_hk_s
}
_hegiketok_status() { return $_hegiketok_s; }
# Dengan functrace atau extdebug, trap DEBUG juga berjalan di dalam $( ):
# keluarannya akan tercampur dengan keluaran `trap -p`.
_hegiketok_mute() {
  _hegiketok_f=0
  if [[ $- == *T* ]]; then
    _hegiketok_f=1
    builtin set +T
  fi
}
_hegiketok_unmute() {
  if [[ $_hegiketok_f == 1 ]]; then builtin set -T; fi
}
# Trap DEBUG yang dipasang: milik pengguna, kecuali untuk perintah kita, lalu
# pemeriksaan kita. $_, $?, dan status trap (extdebug: bukan 0 = lewati
# perintahnya) tetap seperti tanpa kita. Tanpa trap pengguna, perintah kedua
# dan seterusnya di satu baris hanya melewati `case` ini. PIPESTATUS diisi di
# dalam `case`, karena setiap perintah biasa menimpanya lagi.
_hegiketok_build() {
  local _hk_nl=$'\n'
  _hegiketok_trap='case "${_hegiketok_user:+1}$_hegiketok_at ${FUNCNAME-} $BASH_COMMAND" in 0*|*_hegiketok_*) ;; *) '"$_hegiketok_user$_hk_nl"'_hegiketok_debug "${PIPESTATUS[@]-}" "$_" && : "$_" && case $(( $_hegiketok_pipe )) in *) ;; esac ;; esac'
  _hegiketok_dirty=1
}
# $1: keluaran `trap -p DEBUG` di tingkat teratas. Berhasil bila
# _hegiketok_trap harus dipasang. Isinya tidak pernah dijalankan: hanya tepat
# satu `trap -- '…' DEBUG` yang diterima, dan kutipnya dibuka di sini.
_hegiketok_adopt() {
  local IFS=$' \t\n' _hk_q="'" _hk_r="'\\''" _hk_v="$1" _hk_rest
  _hegiketok_odd=0
  if [[ -z "$_hk_v" ]]; then
    _hegiketok_user=
    _hegiketok_build
  else
    _hk_rest="${_hk_v#trap -- ?}"
    _hk_rest="${_hk_rest%??DEBUG}"
    if [[ "$_hk_v" == "trap -- $_hk_q$_hk_rest$_hk_q DEBUG" ]]; then
      _hk_v="$_hk_rest"
      _hk_rest=${_hk_v//"$_hk_r"/}
      if [[ "$_hk_rest" == *"$_hk_q"* ]]; then
        _hegiketok_odd=1
      else
        _hk_v=${_hk_v//"$_hk_r"/"$_hk_q"}
        # Kosong (trap '' DEBUG) sama dengan _hegiketok_trap yang belum ada.
        if [[ -z "$_hk_v" || "$_hk_v" != "$_hegiketok_trap" ]]; then
          _hegiketok_user="$_hk_v"
          _hegiketok_build
        fi
      fi
    else
      _hegiketok_odd=1
    fi
  fi
  _hegiketok_stale
}
_hegiketok_stale() {
  if [[ $_hegiketok_dirty == 0 ]]; then return 1; fi
  _hegiketok_dirty=0
}
_hegiketok_show() {
  local _hk_q="'" _hk_r="'\\''"
  if [[ -n "$_hegiketok_user" ]]; then
    builtin printf '%s\n' "trap -- '${_hegiketok_user//$_hk_q/$_hk_r}' DEBUG"
  fi
}
# Pengganti `trap` selama PROMPT_COMMAND; selain DEBUG diteruskan.
_hegiketok_trapped() {
  local _hk_a _hk_cmd=-
  case "${1-}" in
    ''|-p)
      if [[ $# -le 1 && -z "${1+x}" || $# == 1 && "${1-}" == -p ]]; then
        builtin trap
        _hegiketok_show
        return
      fi
      if [[ "$1" == -p ]]; then
        shift
        for _hk_a in "$@"; do
          case "$_hk_a" in [Dd][Ee][Bb][Uu][Gg]) _hegiketok_show ;; *) builtin trap -p "$_hk_a" ;; esac
        done
        return
      fi ;;
    -l) builtin trap -l; return ;;
    --) shift ;;
  esac
  if [[ $# -gt 1 ]]; then _hk_cmd="$1"; shift; fi
  for _hk_a in "$@"; do
    case "$_hk_a" in
      [Dd][Ee][Bb][Uu][Gg])
        _hegiketok_user="$_hk_cmd"
        if [[ "$_hk_cmd" == - ]]; then _hegiketok_user=; fi
        _hegiketok_build
        builtin trap -- "$_hegiketok_trap" DEBUG ;;
      *) builtin trap -- "$_hk_cmd" "$_hk_a" ;;
    esac
  done
}
_hegiketok_begin() {
  local _hk_n _hk_all _hk_bad= _hk_list= _hk_glob=0 _hk_nl=$'\n' _hk_re='(^|[^[:alnum:]])(kubectl|helm|oc)([^[:alnum:]]|$)'
  local _hk_pick='--(context|kubeconfig|cluster|server|namespace|kube-context|user)|KUBECONFIG=|[[:space:]]-[ns]'
  if ! _hegiketok_intact; then
    if ! _hegiketok_restore; then _hegiketok_changed @@NCONTEXT@@; return 0; fi
    _hegiketok_note @@NRESTORED@@
  fi
  _hegiketok_tools
  _hk_bad="$_hegiketok_text"
  for _hk_n in $_hk_bad; do
    builtin unalias "$_hk_n"
    builtin unset -f "$_hk_n"
  done 2>/dev/null
  _hegiketok_tools
  if [[ -n "$_hegiketok_text" ]]; then _hegiketok_refuse; fi
  if [[ -n "$_hk_bad" ]]; then _hk_bad="${_hk_bad# }"; _hegiketok_note @@NREMOVED@@" ${_hk_bad// /, }"; fi
  # Bukan here-string: bash menulisnya ke berkas sementara.
  _hk_all="$(\builtin alias)"
  if [[ $- != *f* ]]; then _hk_glob=1; builtin set -f; fi
  local IFS="$_hk_nl"
  for _hk_n in $_hk_all; do
    [[ "$_hk_n" =~ $_hk_re && "$_hk_n" =~ $_hk_pick ]] || continue
    _hk_n="${_hk_n#alias }"
    _hk_list="$_hk_list ${_hk_n%%=*}"
  done
  IFS=$' \t\n'
  if [[ $_hk_glob == 1 ]]; then builtin set +f; fi
  if [[ -n "$_hk_list" ]]; then _hk_list="${_hk_list# }"; _hegiketok_note @@NOTHERS@@" ${_hk_list// /, }"; fi
  if [[ $_hegiketok_rc == 1 ]]; then _hegiketok_note @@NRC@@; fi
  _hegiketok_state=ok
}
# Keduanya berhasil bila _hegiketok_trap harus dipasang (lihat head dan tail).
_hegiketok_first() {
  _hegiketok_at=0
  # Dengan functrace, ( … ) melapor dari subshell; nomornya tidak kembali.
  _hegiketok_seq=$(( _hegiketok_seq + 5 ))
  if [[ $_hegiketok_state == ok ]] && ! _hegiketok_ours; then
    _hegiketok_changed @@NCHANGED@@
  fi
  # Mode posix tidak mengizinkan fungsi bernama `trap`.
  if [[ $_hegiketok_own == 0 && ":$SHELLOPTS:" != *:posix:* ]] && ! builtin declare -F trap >/dev/null; then
    _hegiketok_own=1
    trap() { _hegiketok_trapped "$@"; }
  fi
  _hegiketok_adopt "$1"
}
_hegiketok_last() {
  local IFS=$' \t\n'
  if [[ $_hegiketok_own == 1 ]]; then
    _hegiketok_own=0
    builtin unset -f trap
  fi
  _hegiketok_enforce
  _hegiketok_arrange
  if [[ $_hegiketok_state == start ]]; then _hegiketok_begin; fi
  _hegiketok_check
  _hegiketok_check_path
  if [[ $_hegiketok_state == ok ]]; then
    # Tanpa PS0, `( … )` tidak dilaporkan: app memakai aturan lain.
    if (( _hegiketok_version >= 404 )); then _hegiketok_signal prompt; else _hegiketok_signal oldprompt; fi
  fi
  _hegiketok_stale
}
_hegiketok_finish() {
  [[ "${KUBECONFIG-}" == @@KUBECONFIG@@ ]] || _hegiketok_rc=1
  _hegiketok_set 2>/dev/null || _hegiketok_refuse
  _hegiketok_arrange
  _hegiketok_adopt "$1"
}

if [[ -r /etc/profile ]]; then \. /etc/profile; fi
_hegiketok_profile=
for _hegiketok_n in .bash_profile .bash_login .profile; do
  if [[ -r "$HOME/$_hegiketok_n" ]]; then
    _hegiketok_profile="$HOME/$_hegiketok_n"
    break
  fi
done
if [[ -n "$_hegiketok_profile" ]]; then \. "$_hegiketok_profile"; fi
# Berkas login biasanya membaca .bashrc sendiri; jangan dua kali.
if [[ -r "$HOME/.bashrc" ]] && { [[ -z "$_hegiketok_profile" ]] || ! \command grep -Eq '^[^#]*bashrc' "$_hegiketok_profile"; }; then
  \. "$HOME/.bashrc"
fi
\_hegiketok_mute
if \_hegiketok_finish "$(\builtin trap -p DEBUG)"; then \builtin trap -- "$_hegiketok_trap" DEBUG; fi
\_hegiketok_unmute
\_hegiketok_status '' # $_ kosong, seperti di awal bash biasa
''';

// --- fish -------------------------------------------------------------------

/// Dijalankan lewat `--init-command`, sesudah conf.d dan config.fish. Alias
/// fish adalah fungsi.
const _fish = r'''
# Dibuat HegiKetok, dihapus saat terminal ditutup.
set -g _hegiketok_state start
set -g _hegiketok_rc 0
set -g _hegiketok_hooked 0
set -g _hegiketok_seq 0
set -g _hegiketok_path
set -g _hegiketok_script
set -g _hegiketok_word

# Dengan -S, di sini dan di semua pemanggilnya, fungsi ini melihat variabel
# lokal yang dibuat `set -l` di prompt: menutupi yang global, dan tetap ada
# untuk perintah berikutnya.
function _hegiketok_ours -S
    for _hegiketok_n in KUBECONFIG KUBERC @@REDIRECTS@@
        set -ql $_hegiketok_n; and return 1
        set -qf $_hegiketok_n; and return 1
    end
    test "$KUBECONFIG" = @@KUBECONFIG@@ -a "$KUBERC" = off; or return 1
    set -qgx KUBECONFIG; and set -qgx KUBERC; or return 1
    for _hegiketok_n in @@REDIRECTS@@
        if set -qgx $_hegiketok_n
            test -z "$$_hegiketok_n"; or return 1
        else
            set -qUx $_hegiketok_n; and return 1
        end
    end
    return 0
end
# fish meneruskan variabel universal ke program lain, juga bila ada variabel
# global bernama sama yang tidak diekspor. Yang diekspor menutupinya, juga
# bila universalnya baru disetel nanti atau dari sesi lain. Milik pengguna
# tidak dihapus; kubectl, helm, dan kubecolor menganggap kosong = tidak ada.
function _hegiketok_mask
    for n in @@REDIRECTS@@
        set -qgx $n; or set -gx $n ''
    end
end
function _hegiketok_set -S
    set -e -g KUBECONFIG
    set -e -g KUBERC
    set -gx --unpath KUBECONFIG @@KUBECONFIG@@
    set -gx KUBERC off
    for _hegiketok_n in @@REDIRECTS@@
        set -e -g $_hegiketok_n
    end
    _hegiketok_mask
    _hegiketok_ours
end
function _hegiketok_note
    printf '%s\n' "$argv" >&2
end
function _hegiketok_signal
    set -g _hegiketok_seq (math $_hegiketok_seq + 1)
    printf '\e]@@OSC@@;hegiketok;@@NONCE@@;%s;%s\a' $argv[1] $_hegiketok_seq
end
function _hegiketok_changed
    set -g _hegiketok_state changed
    _hegiketok_signal changed
    _hegiketok_note $argv
end
function _hegiketok_refuse
    _hegiketok_note @@NREFUSED@@
    command kill -HUP $fish_pid
end
function _hegiketok_intact
    test -r @@OVERLAY@@; or return 1
    set -l text (string collect < @@OVERLAY@@)
    test "$text" = @@TEXT@@; and not test -L @@OVERLAY@@
end
# Berkas baru 0600 yang menggantikan yang lama sekaligus, tanpa pernah menulis
# lewat path lama. -h (BSD) dan -T (GNU): tautan ke folder diganti.
function _hegiketok_restore
    set -l mask $umask
    set -g umask 077
    printf '%s\n' @@TEXT@@ 2>/dev/null >?@@OVERLAY@@.baru
    and begin
        command mv -fh @@OVERLAY@@.baru @@OVERLAY@@ 2>/dev/null
        or command mv -fT @@OVERLAY@@.baru @@OVERLAY@@ 2>/dev/null
    end
    set -g umask $mask
    _hegiketok_intact
end
function _hegiketok_plain
    string match -qr '^[\w\s./:=,@%+-]+$' -- "$argv[1]"; or return 1
    set -l w (string split -n ' ' -- (string replace -a \t ' ' -- "$argv[1]"))
    test "$w[1]" = command; and set -e w[1]
    set -q w[1]; or return 1
    string match -qr '[=/]' -- $w[1]; and return 1
    set -g _hegiketok_word $w[1]
    for a in $w[2..]
        string match -qr -- '^--(context|kubeconfig|cluster|server|user|username|password|token|as|as-.*|namespace|all-namespaces|kube-.*|certificate-authority|client-.*|insecure-.*|tls-.*)(=.*)?$' $a; and return 1
        string match -qr -- '^-[^-ov]' $a; and return 1
    end
    return 0
end
function _hegiketok_bad
    set -l n $argv[1]
    set -l seen
    while true
        if functions -q -- $n
            contains -- $n $seen; and return 0
            set -a seen $n
            set -l body (functions --no-details -- $n | string match -rv '^\s*(#|function\s|end\s*$|$)')
            test (count $body) -eq 1; or return 0
            string match -qr '\s\$argv;?\s*$' -- $body[1]; or return 0
            set -l v (string replace -r '\s\$argv;?\s*$' '' -- $body[1])
            _hegiketok_plain $v; or return 0
            if string match -qr '^\s*command\s' -- $v
                contains -- $_hegiketok_word kubectl oc helm kubecolor; and return 1
                return 0
            end
            set n $_hegiketok_word
        else
            contains -- $n kubectl oc helm kubecolor; and return 1
            test $n = k -a -z "$seen"; and return 1
            return 0
        end
    end
end
function _hegiketok_tools
    for n in kubectl k oc helm
        _hegiketok_bad $n; and echo $n
    end
end
function _hegiketok_check_path
    test "$PATH" = "$_hegiketok_path"; and return
    set -g _hegiketok_path "$PATH"
    set -l f (type -fP kubectl 2>/dev/null)
    test -n "$f" -a "$f" != "$_hegiketok_script"; or return
    read -n 2 -l b < $f 2>/dev/null
    if test "$b" = '#!'
        set -g _hegiketok_script $f
        _hegiketok_note @@NSCRIPT@@ $f
    end
end
function _hegiketok_enforce -S
    test $_hegiketok_state = changed; and return 0
    if _hegiketok_ours
        _hegiketok_mask
        return 0
    end
    if not _hegiketok_set
        _hegiketok_refuse
        return 1
    end
    if test $_hegiketok_hooked = 0
        set -g _hegiketok_hooked 1
        _hegiketok_note @@NHOOK@@
    end
end
function _hegiketok_check
    test $_hegiketok_state = ok; or return 0
    if not _hegiketok_intact
        _hegiketok_changed @@NCONTEXT@@
        return
    end
    set -l bad (_hegiketok_tools)
    test (count $bad) -gt 0; and _hegiketok_changed @@NLATE@@ $bad
    return 0
end
function _hegiketok_begin
    if not _hegiketok_intact
        if not _hegiketok_restore
            _hegiketok_changed @@NCONTEXT@@
            return
        end
        _hegiketok_note @@NRESTORED@@
    end
    set -l bad (_hegiketok_tools)
    if test (count $bad) -gt 0
        functions -e $bad
        if test (count (_hegiketok_tools)) -gt 0
            _hegiketok_refuse
            return
        end
        _hegiketok_note @@NREMOVED@@ $bad
    end
    # `alias` mencatat perintahnya sebagai --wraps; membaca isi semua fungsi
    # akan memuat semuanya.
    set -l others (complete | string match -r -- '^complete \S+ --wraps .*\b(?:kubectl|helm|oc)\b.*' | string match -r -- '.*(?:--(?:context|kubeconfig|cluster|server|namespace|kube-context|user)|KUBECONFIG=|\s-[ns]).*' | string split -f 2 ' ')
    set -l rest
    for n in $others
        contains -- $n $bad; or set -a rest $n
    end
    test (count $rest) -gt 0; and _hegiketok_note @@NOTHERS@@ $rest
    test $_hegiketok_rc = 1; and _hegiketok_note @@NRC@@
    set -g _hegiketok_state ok
end
# Tepat sesudah perintah pengguna, sebelum hook prompt.
function _hegiketok_post -S --on-event fish_postexec
    test $_hegiketok_state = ok; or return
    _hegiketok_ours; or _hegiketok_changed @@NCHANGED@@
end
# Penangan berjalan menurut urutan didefinisikan. Didefinisikan lagi di
# setiap prompt, supaya yang ini sesudah semua milik pengguna.
function _hegiketok_arrange
    function _hegiketok_pre -S --on-event fish_preexec
        _hegiketok_enforce
        _hegiketok_check
        _hegiketok_signal run
    end
end
function _hegiketok_prompt -S --on-event fish_prompt
    _hegiketok_enforce; or return
    if test $_hegiketok_state = start
        _hegiketok_begin
    else
        _hegiketok_check
    end
    _hegiketok_check_path
    _hegiketok_arrange
    test $_hegiketok_state = ok; and _hegiketok_signal prompt
end

test "$KUBECONFIG" = @@KUBECONFIG@@; or set -g _hegiketok_rc 1
if not _hegiketok_set
    _hegiketok_note @@NREFUSED@@
    exit 1
end
''';
