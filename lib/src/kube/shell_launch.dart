// Menjalankan shell pengguna sehingga `kubectl` di dalamnya memakai
// KUBECONFIG dari app, walau rc pengguna menyetel yang lain.
//
// rc pengguna tetap dibaca, dari berkas pembungkus yang dibuat di folder
// sementara. Sesudahnya KUBECONFIG dipasang lagi, dan penjaga di hook prompt
// membedakan dua hal:
// - diubah hook (mis. direnv, kerangka prompt): dikembalikan;
// - diubah perintah yang diketik (`export KUBECONFIG=…`): dihormati dan
//   diberitahukan. Mengembalikannya diam-diam justru berbahaya: pengguna
//   mengira sudah pindah cluster.
//
// Jaminan baru berlaku setelah [ShellSignal.ready]: rc yang menjalankan
// `exec` ke shell lain atau tmux tidak pernah sampai ke penjaga.
import 'dart:io';
import 'dart:math';

import 'private_temp_dir.dart';

/// Shell tidak bisa dibuka dengan jaminan; [reason] untuk pengguna.
class ShellRefused implements Exception {
  const ShellRefused(this.reason);
  final String reason;

  @override
  String toString() => reason;
}

/// Kode OSC privat yang dipakai penjaga untuk memberi tahu app.
const kShellSignalOsc = '7717';

enum ShellSignal {
  /// rc selesai dan KUBECONFIG sudah dipastikan. Sebelum ini, app tidak boleh
  /// mengatakan terminalnya menunjuk ke cluster mana pun.
  ready,

  /// Pengguna mengubah KUBECONFIG atau berkas konteksnya (`use-context`):
  /// tidak ada jaminan lagi.
  changed,
}

/// Variabel yang mengalihkan kubectl atau helm dari kubeconfig-nya.
const _redirects = [
  'KUBERNETES_MASTER',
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
  ShellLaunch._(
    this.executable,
    this.args,
    this.env,
    this._dir,
    this._nonce,
  );

  final String executable;
  final List<String> args;
  final Map<String, String> env;
  final PrivateTempDir _dir;

  /// Membuat keluaran program lain tidak bisa mengaku [ShellSignal.ready].
  final String _nonce;

  /// Yang dihapus [dispose].
  List<String> get cleanup => [_dir.path];

  /// Arti OSC [code] dengan [args] (`Terminal.onPrivateOSC`); null bila bukan
  /// dari penjaga shell ini.
  ShellSignal? signal(String code, List<String> args) =>
      code == kShellSignalOsc &&
          args.length == 3 &&
          args[0] == 'hegiketok' &&
          args[1] == _nonce
      ? ShellSignal.values.asNameMap()[args[2]]
      : null;

  /// Panggil setelah shell berhenti.
  Future<void> dispose() => _dir.dispose();
}

/// Siapkan [shell] (path lengkap ke zsh, bash, atau fish) sebagai shell
/// interaktif dengan rc di [home]. Melempar [ShellRefused] untuk shell lain.
///
/// [environment] adalah environment dasarnya (bawaan: milik app). `ZDOTDIR`
/// pengguna dibaca dari sana.
Future<ShellLaunch> kubectlShell({
  required String shell,
  required String kubeconfigEnv,
  required String home,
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
  for (final v in [shell, kubeconfigEnv, home]) {
    if (v.isEmpty || v.contains('\x00')) {
      throw const ShellRefused('Path untuk terminal kubectl tidak valid.');
    }
  }
  final env = kubectlEnvironment(
    environment ?? Platform.environment,
    kubeconfigEnv,
  )..['HOME'] = home;
  final random = Random.secure();
  final nonce = [
    for (var i = 0; i < 16; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();

  final dir = await PrivateTempDir.create(base: base);
  try {
    final List<String> args;
    switch (kind) {
      case 'zsh':
        final zdotdir = env['ZDOTDIR'];
        await dir.write(
          '.zshenv',
          _zshenv(kubeconfigEnv, nonce, dir.path, zdotdir),
        );
        for (final name in ['.zprofile', '.zshrc', '.zlogin']) {
          await dir.write(name, _zshFile(name));
        }
        env['ZDOTDIR'] = dir.path;
        // Login dan interaktif, sama seperti environment yang dibaca app.
        args = ['-l', '-i'];
      case 'bash':
        final f = await dir.write('bashrc', _bash(kubeconfigEnv, nonce));
        args = ['--init-file', f, '-i'];
      default:
        final f = await dir.write('init.fish', _fish(kubeconfigEnv, nonce));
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

String _overlayOf(String kubeconfigEnv) => kubeconfigEnv.split(':').first;

// Teks untuk pengguna; tanpa kutip tunggal agar aman di ketiga shell.
const _noteRc =
    'HegiKetok: berkas rc Anda menyetel KUBECONFIG. Di terminal ini yang '
    'berlaku tetap cluster di judulnya, tetapi shell baru yang dibuka dari '
    'sini (zsh, bash, tmux) membaca rc lagi dan memakai KUBECONFIG dari rc.';
const _noteHook =
    'HegiKetok: sebuah hook shell mengubah KUBECONFIG. Nilainya '
    'dikembalikan ke cluster di judul terminal ini.';
const _noteChanged =
    'HegiKetok: KUBECONFIG diubah. kubectl di terminal ini tidak lagi dijamin '
    'menunjuk ke cluster di judulnya.';
const _noteBack = 'HegiKetok: KUBECONFIG kembali ke cluster di judul terminal.';
const _noteContext =
    'HegiKetok: berkas konteks terminal ini berubah atau hilang (mis. karena '
    'kubectl config use-context). kubectl di sini tidak lagi dijamin menunjuk '
    'ke cluster di judulnya.';
const _noteRemoved =
    'HegiKetok: alias atau fungsi ini memilih cluster atau namespace sendiri, '
    'jadi tidak dipakai di terminal ini:';
const _noteOthers =
    'HegiKetok: alias ini memilih cluster atau namespace sendiri, bukan yang '
    'di judul terminal ini:';
const _noteLate =
    'HegiKetok: alias atau fungsi ini kini memilih cluster atau namespace '
    'sendiri, bukan yang di judul terminal ini:';
const _noteRefused =
    'HegiKetok: KUBECONFIG dikunci (readonly) oleh berkas rc Anda, jadi app '
    'tidak bisa memastikan kubectl menunjuk ke cluster ini. Terminal ditutup. '
    'Hapus readonly/typeset -r untuk KUBECONFIG dari rc, lalu buka lagi.';

const _tools = 'kubectl oc helm k';

/// Awal tiap fungsi zsh: opsi pengguna tidak berlaku di dalamnya. Ditulis
/// langsung, bukan lewat `eval`, yang akan memakai alias pengguna.
const _zshSafe =
    'builtin emulate -L zsh; builtin setopt no_err_exit no_err_return unset '
    'no_xtrace no_all_export extended_glob';

// --- zsh --------------------------------------------------------------------

/// Dibaca paling awal: fungsinya di-parse sebelum alias dan opsi pengguna ada.
String _zshenv(
  String kubeconfigEnv,
  String nonce,
  String dir,
  String? zdotdir,
) =>
    '''
# Dibuat HegiKetok, dihapus saat terminal ditutup.
typeset -g _hegiketok_bound=1 _hegiketok_ready=0 _hegiketok_rc=0
typeset -g _hegiketok_hooked=0 _hegiketok_edited=0 _hegiketok_seen= _hegiketok_text=
typeset -g _hegiketok_zset=${zdotdir == null ? 0 : 1} _hegiketok_zdir=${_quote(zdotdir ?? '')}

_hegiketok_user_dir() {
  if [[ \$_hegiketok_zset == 1 ]]; then ZDOTDIR="\$_hegiketok_zdir"; else builtin unset ZDOTDIR; fi
}
_hegiketok_our_dir() {
  if [[ -n "\${ZDOTDIR+x}" ]]; then
    _hegiketok_zset=1; _hegiketok_zdir="\$ZDOTDIR"
  else
    _hegiketok_zset=0; _hegiketok_zdir=
  fi
  ZDOTDIR=${_quote(dir)}
}
# /etc/zshrc menaruh riwayat di ZDOTDIR, yang saat itu masih folder ini.
_hegiketok_history() {
  if [[ "\${HISTFILE-}" == ${_quote('$dir/.zsh_history')} ]]; then
    HISTFILE="\${ZDOTDIR:-\$HOME}/.zsh_history"
  fi
}
_hegiketok_ours() {
  [[ "\${KUBECONFIG-}" == ${_quote(kubeconfigEnv)} && "\${KUBERC-}" == off \\
    && "\${(t)KUBECONFIG}" == *export* && "\${(t)KUBERC}" == *export* ]]
}
_hegiketok_set() {
  [[ "\${(t)KUBECONFIG}\${(t)KUBERC}" == *readonly* ]] && return 1
  builtin unset KUBECONFIG KUBERC
  builtin typeset -gx KUBECONFIG=${_quote(kubeconfigEnv)} KUBERC=off
  _hegiketok_ours
}
_hegiketok_note() { builtin print -ru2 -- "\$1"; }
_hegiketok_signal() { builtin printf '\\e]$kShellSignalOsc;hegiketok;$nonce;%s\\a' "\$1"; }
_hegiketok_file() { _hegiketok_text="\$(<${_quote(_overlayOf(kubeconfigEnv))})" 2>/dev/null; }
_hegiketok_redirects() {
  [[ "\$1" == *--(context|kubeconfig|cluster|server|user|token|as|namespace|kube-context|kube-apiserver|kube-token)([[:space:]=]*|) \\
    || "\$1" == *KUBECONFIG=* ]]
}
_hegiketok_tool() {
  _hegiketok_redirects "\${aliases[\$1]-}" || _hegiketok_redirects "\${galiases[\$1]-}" \\
    || _hegiketok_redirects "\${functions[\$1]-}" \\
    || [[ "\${aliases[\$1]-}" == *[[:space:]]-[ns][[:space:]=]* ]]
}
_hegiketok_arrange() {
  local h
  for h in precmd preexec chpwd; do
    # Fungsi polos berjalan sebelum daftar hook: jadikan bagian daftarnya.
    if (( \${+functions[\$h]} )); then
      [[ "\${functions[\$h]}" == "builtin autoload"* ]] && builtin autoload +X "\$h"
      functions[_hegiketok_user_\$h]="\${functions[\$h]}"
      builtin unfunction "\$h"
      set -A \${h}_functions _hegiketok_user_\$h "\${(@)\${(P)\${:-\${h}_functions}}:#_hegiketok_user_*}"
    fi
    set -A \${h}_functions _hegiketok_first_\$h \\
      "\${(@)\${(P)\${:-\${h}_functions}}:#(_hegiketok_first*|_hegiketok_last_*|)}" _hegiketok_last_\$h
  done
}
# Sebelum hook lain: yang berbeda di sini diubah oleh perintah pengguna.
_hegiketok_first() {
  $_zshSafe
  # Antara prompt dan perintah tidak ada perintah pengguna: itu hook yang baru
  # dipasang di belakang penjaga, atau widget.
  if [[ \$1 == preexec ]]; then
    _hegiketok_ours || _hegiketok_hooked=0
    _hegiketok_enforce
    return
  fi
  if [[ \$_hegiketok_bound == 1 ]]; then
    _hegiketok_ours && return
    _hegiketok_bound=0
    _hegiketok_note ${_quote(_noteChanged)}
    _hegiketok_signal changed
  elif _hegiketok_ours; then
    _hegiketok_bound=1
    _hegiketok_note ${_quote(_noteBack)}
  fi
}
# Sesudah hook lain: yang berbeda di sini diubah oleh hook.
_hegiketok_enforce() {
  [[ \$_hegiketok_bound == 1 ]] || return 0
  _hegiketok_ours && return 0
  if ! _hegiketok_set; then
    _hegiketok_note ${_quote(_noteRefused)}
    builtin exit 1
  fi
  if [[ \$_hegiketok_hooked == 0 ]]; then
    _hegiketok_hooked=1
    _hegiketok_note ${_quote(_noteHook)}
  fi
}
_hegiketok_context() {
  _hegiketok_file
  if [[ "\$_hegiketok_text" == "\$_hegiketok_seen" ]]; then
    _hegiketok_edited=0
  elif [[ \$_hegiketok_edited == 0 ]]; then
    _hegiketok_edited=1
    _hegiketok_note ${_quote(_noteContext)}
    _hegiketok_signal changed
  fi
}
_hegiketok_first_precmd() { _hegiketok_first precmd; }
_hegiketok_first_chpwd() { _hegiketok_first chpwd; }
_hegiketok_first_preexec() { _hegiketok_first preexec; }
_hegiketok_last_chpwd() { $_zshSafe; _hegiketok_enforce; }
_hegiketok_last_preexec() { $_zshSafe; _hegiketok_enforce; _hegiketok_context; }
_hegiketok_last_precmd() {
  $_zshSafe
  _hegiketok_enforce
  _hegiketok_arrange
  local n; local -a bad
  for n in $_tools; do
    _hegiketok_tool "\$n" && bad+=("\\"\$n\\"")
  done
  if [[ \$_hegiketok_ready == 0 ]]; then
    for n in \${bad//\\"/}; do
      builtin unalias -- "\$n" 2>/dev/null
      builtin unfunction -- "\$n" 2>/dev/null
    done
    (( \$#bad )) && _hegiketok_note ${_quote(_noteRemoved)}" \$bad"
    bad=()
    for n in "\${(@k)aliases}"; do
      [[ "\${aliases[\$n]}" == (|*[^[:alnum:]])(kubectl|helm|oc)(|[^[:alnum:]]*) ]] && _hegiketok_redirects "\${aliases[\$n]}" && bad+=("\\"\$n\\"")
    done
    (( \$#bad )) && _hegiketok_note ${_quote(_noteOthers)}" \$bad"
    [[ \$_hegiketok_rc == 1 ]] && _hegiketok_note ${_quote(_noteRc)}
    _hegiketok_ready=1
    _hegiketok_signal ready
  elif (( \$#bad )) && [[ \$_hegiketok_ready == 1 ]]; then
    _hegiketok_ready=2
    _hegiketok_note ${_quote(_noteLate)}" \$bad"
  fi
  _hegiketok_context
}
_hegiketok_finish() {
  $_zshSafe
  local n
  for n in ${_redirects.join(' ')}; do
    [[ "\${(Pt)n}" == *readonly* ]] || builtin unset "\$n"
  done
  if [[ "\${KUBECONFIG-}" != ${_quote(kubeconfigEnv)} ]]; then _hegiketok_rc=1; fi
  if ! _hegiketok_set; then
    _hegiketok_note ${_quote(_noteRefused)}
    builtin exit 1
  fi
  _hegiketok_file
  _hegiketok_seen="\$_hegiketok_text"
  _hegiketok_arrange
}

${_zshFile('.zshenv')}''';

/// Baca berkas pengguna [name] di tingkat teratas (bukan di dalam fungsi,
/// supaya `typeset` di sana tetap global) dengan `ZDOTDIR`-nya sendiri.
/// `always`: galat di rc tidak boleh melewati bagian kita.
String _zshFile(String name) =>
    '''
\\_hegiketok_user_dir
${name == '.zshrc' ? '\\_hegiketok_history\n' : ''}{
  if [[ -r "\${ZDOTDIR:-\$HOME}/$name" ]]; then
    \\. "\${ZDOTDIR:-\$HOME}/$name"
  fi
} always {
  (( TRY_BLOCK_ERROR = 0 ))
  ${name == '.zlogin' ? '\\_hegiketok_finish' : '\\_hegiketok_our_dir'}
}
''';

// --- bash -------------------------------------------------------------------

/// bash 3.2 (bawaan macOS) ke atas. `--init-file` tidak dibaca shell login,
/// jadi berkas loginnya dibaca dari sini.
String _bash(String kubeconfigEnv, String nonce) =>
    '''
# Dibuat HegiKetok, dihapus saat terminal ditutup.
_hegiketok_bound=1 _hegiketok_ready=0 _hegiketok_rc=0
_hegiketok_hooked=0 _hegiketok_edited=0 _hegiketok_seen= _hegiketok_text=

_hegiketok_flags() {
  local d
  d="\$(\\builtin declare -p "\$1" 2>/dev/null)" || return 0
  d="\${d#declare -}"
  builtin printf '%s' "\${d%% *}"
}
_hegiketok_ours() {
  [[ "\${KUBECONFIG-}" == ${_quote(kubeconfigEnv)} && "\${KUBERC-}" == off ]] || return 1
  [[ "\$(_hegiketok_flags KUBECONFIG)" == *x* && "\$(_hegiketok_flags KUBERC)" == *x* ]]
}
_hegiketok_set() {
  [[ "\$(_hegiketok_flags KUBECONFIG)\$(_hegiketok_flags KUBERC)" == *r* ]] && return 1
  builtin unset -v KUBECONFIG KUBERC
  builtin export KUBECONFIG=${_quote(kubeconfigEnv)} KUBERC=off
  _hegiketok_ours
}
_hegiketok_note() { builtin printf '%s\\n' "\$1" >&2; }
_hegiketok_signal() { builtin printf '\\033]$kShellSignalOsc;hegiketok;$nonce;%s\\007' "\$1"; }
_hegiketok_file() { _hegiketok_text="\$(\\command cat ${_quote(_overlayOf(kubeconfigEnv))} 2>/dev/null)"; }
_hegiketok_redirects() {
  local re='--(context|kubeconfig|cluster|server|user|token|as|namespace|kube-context|kube-apiserver|kube-token)([[:space:]=]|\$)|KUBECONFIG='
  [[ "\$1" =~ \$re ]]
}
_hegiketok_tool() {
  local a short='[[:space:]]-[ns][[:space:]=]'
  a="\$(\\builtin alias "\$1" 2>/dev/null)"
  _hegiketok_redirects "\$a" || [[ "\$a" =~ \$short ]] \\
    || _hegiketok_redirects "\$(\\builtin declare -f "\$1" 2>/dev/null)"
}
_hegiketok_arrange() {
  local nl=\$'\\n' p
  if [[ "\$(_hegiketok_flags PROMPT_COMMAND)" == *a* ]] \\
      && (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )); then
    local -a keep
    keep=()
    for p in "\${PROMPT_COMMAND[@]}"; do
      case "\$p" in _hegiketok_first|_hegiketok_last|'') ;; *) keep+=("\$p") ;; esac
    done
    PROMPT_COMMAND=(_hegiketok_first "\${keep[@]+"\${keep[@]}"}" _hegiketok_last)
  else
    p="\${PROMPT_COMMAND-}"
    if [[ "\$p" != "_hegiketok_first\$nl"*"\${nl}_hegiketok_last" ]]; then
      p="\${p//_hegiketok_first/:}"
      p="\${p//_hegiketok_last/:}"
      PROMPT_COMMAND="_hegiketok_first\$nl\$p\${nl}_hegiketok_last"
    fi
  fi
  # Shell bersarang tidak punya fungsi-fungsi ini.
  builtin export -n PROMPT_COMMAND
}

# Sebelum hook lain: yang berbeda di sini diubah oleh perintah pengguna.
_hegiketok_first() {
  local s=\$?
  if [[ \$_hegiketok_bound == 1 ]]; then
    if ! _hegiketok_ours; then
      _hegiketok_bound=0
      _hegiketok_note ${_quote(_noteChanged)}
      _hegiketok_signal changed
    fi
  elif _hegiketok_ours; then
    _hegiketok_bound=1
    _hegiketok_note ${_quote(_noteBack)}
  fi
  return \$s
}
# Sesudah hook lain: yang berbeda di sini diubah oleh hook.
_hegiketok_last() {
  local s=\$? n bad= re
  if [[ \$_hegiketok_bound == 1 ]] && ! _hegiketok_ours; then
    if ! _hegiketok_set 2>/dev/null; then
      _hegiketok_note ${_quote(_noteRefused)}
      builtin exit 1
    fi
    if [[ \$_hegiketok_hooked == 0 ]]; then
      _hegiketok_hooked=1
      _hegiketok_note ${_quote(_noteHook)}
    fi
  fi
  _hegiketok_arrange
  for n in $_tools; do
    if _hegiketok_tool "\$n"; then
      bad="\$bad \\"\$n\\""
      if [[ \$_hegiketok_ready == 0 ]]; then
        builtin unalias "\$n" 2>/dev/null
        builtin unset -f "\$n" 2>/dev/null
      fi
    fi
  done
  if [[ \$_hegiketok_ready == 0 ]]; then
    [[ -n "\$bad" ]] && _hegiketok_note ${_quote(_noteRemoved)}"\$bad"
    bad=
    while IFS= builtin read -r n; do
      re='(^|[^[:alnum:]])(kubectl|helm|oc)([^[:alnum:]]|\$)'
      [[ "\$n" =~ \$re ]] || continue
      _hegiketok_redirects "\$n" || continue
      n="\${n#alias }"
      bad="\$bad \\"\${n%%=*}\\""
    done <<< "\$(\\builtin alias)"
    [[ -n "\$bad" ]] && _hegiketok_note ${_quote(_noteOthers)}"\$bad"
    [[ \$_hegiketok_rc == 1 ]] && _hegiketok_note ${_quote(_noteRc)}
    _hegiketok_ready=1
    _hegiketok_signal ready
  elif [[ -n "\$bad" && \$_hegiketok_ready == 1 ]]; then
    _hegiketok_ready=2
    _hegiketok_note ${_quote(_noteLate)}"\$bad"
  fi
  _hegiketok_file
  if [[ "\$_hegiketok_text" == "\$_hegiketok_seen" ]]; then
    _hegiketok_edited=0
  elif [[ \$_hegiketok_edited == 0 ]]; then
    _hegiketok_edited=1
    _hegiketok_note ${_quote(_noteContext)}
    _hegiketok_signal changed
  fi
  return \$s
}
_hegiketok_finish() {
  local n
  for n in ${_redirects.join(' ')}; do builtin unset -v "\$n" 2>/dev/null; done
  if [[ "\${KUBECONFIG-}" != ${_quote(kubeconfigEnv)} ]]; then _hegiketok_rc=1; fi
  if ! _hegiketok_set 2>/dev/null; then
    _hegiketok_note ${_quote(_noteRefused)}
    builtin exit 1
  fi
  _hegiketok_file
  _hegiketok_seen="\$_hegiketok_text"
  _hegiketok_arrange
}

if [[ -r /etc/profile ]]; then \\. /etc/profile; fi
_hegiketok_profile=
for _hegiketok_n in .bash_profile .bash_login .profile; do
  if [[ -r "\$HOME/\$_hegiketok_n" ]]; then
    _hegiketok_profile="\$HOME/\$_hegiketok_n"
    break
  fi
done
if [[ -n "\$_hegiketok_profile" ]]; then \\. "\$_hegiketok_profile"; fi
# Berkas login biasanya membaca .bashrc sendiri; jangan dua kali.
if [[ -r "\$HOME/.bashrc" ]] && { [[ -z "\$_hegiketok_profile" ]] || ! \\command grep -q bashrc "\$_hegiketok_profile"; }; then
  \\. "\$HOME/.bashrc"
fi
\\_hegiketok_finish
''';

// --- fish -------------------------------------------------------------------

/// Dijalankan lewat `--init-command`, sesudah conf.d dan config.fish.
String _fish(String kubeconfigEnv, String nonce) =>
    '''
# Dibuat HegiKetok, dihapus saat terminal ditutup.
set -g _hegiketok_bound 1
set -g _hegiketok_ready 0
set -g _hegiketok_rc 0
set -g _hegiketok_hooked 0
set -g _hegiketok_edited 0

function _hegiketok_ours
    test "\$KUBECONFIG" = ${_fishQuote(kubeconfigEnv)} -a "\$KUBERC" = off
    and set -qgx KUBECONFIG
    and set -qgx KUBERC
end
function _hegiketok_set
    set -e -g KUBECONFIG
    set -e -g KUBERC
    set -gx --unpath KUBECONFIG ${_fishQuote(kubeconfigEnv)}
    set -gx KUBERC off
    _hegiketok_ours
end
function _hegiketok_note
    printf '%s\\n' "\$argv" >&2
end
function _hegiketok_signal
    printf '\\e]$kShellSignalOsc;hegiketok;$nonce;%s\\a' \$argv[1]
end
function _hegiketok_file
    cat ${_fishQuote(_overlayOf(kubeconfigEnv))} 2>/dev/null | string collect
end
function _hegiketok_enforce
    test \$_hegiketok_bound = 1; or return 0
    _hegiketok_ours; and return 0
    if not _hegiketok_set
        _hegiketok_note ${_fishQuote(_noteRefused)}
        kill -HUP \$fish_pid
        return 1
    end
    if test \$_hegiketok_hooked = 0
        set -g _hegiketok_hooked 1
        _hegiketok_note ${_fishQuote(_noteHook)}
    end
end
function _hegiketok_context
    set -l text (_hegiketok_file)
    if test "\$text" = "\$_hegiketok_seen"
        set -g _hegiketok_edited 0
    else if test \$_hegiketok_edited = 0
        set -g _hegiketok_edited 1
        _hegiketok_note ${_fishQuote(_noteContext)}
        _hegiketok_signal changed
    end
end
function _hegiketok_tools
    for n in $_tools
        if functions -q \$n
            functions \$n | string match -qr -- '--(context|kubeconfig|cluster|server|user|token|as|namespace|kube-context|kube-apiserver|kube-token)([\\s=]|\$)|KUBECONFIG='
            and echo \$n
        end
    end
end
# Tepat sesudah perintah pengguna, sebelum hook prompt.
function _hegiketok_post --on-event fish_postexec
    if test \$_hegiketok_bound = 1
        if not _hegiketok_ours
            set -g _hegiketok_bound 0
            _hegiketok_note ${_fishQuote(_noteChanged)}
            _hegiketok_signal changed
        end
    else if _hegiketok_ours
        set -g _hegiketok_bound 1
        _hegiketok_note ${_fishQuote(_noteBack)}
    end
end
function _hegiketok_pre --on-event fish_preexec
    _hegiketok_enforce
    _hegiketok_context
end
function _hegiketok_prompt --on-event fish_prompt
    _hegiketok_enforce; or return
    set -l bad (_hegiketok_tools)
    if test \$_hegiketok_ready = 0
        if test (count \$bad) -gt 0
            functions -e \$bad
            _hegiketok_note ${_fishQuote(_noteRemoved)} \\"\$bad\\"
        end
        test \$_hegiketok_rc = 1; and _hegiketok_note ${_fishQuote(_noteRc)}
        set -g _hegiketok_ready 1
        _hegiketok_signal ready
    else if test (count \$bad) -gt 0 -a \$_hegiketok_ready = 1
        set -g _hegiketok_ready 2
        _hegiketok_note ${_fishQuote(_noteLate)} \\"\$bad\\"
    end
    _hegiketok_context
end

for n in ${_redirects.join(' ')}
    set -e \$n
end
test "\$KUBECONFIG" = ${_fishQuote(kubeconfigEnv)}; or set -g _hegiketok_rc 1
if not _hegiketok_set
    _hegiketok_note ${_fishQuote(_noteRefused)}
    exit 1
end
set -g _hegiketok_seen (_hegiketok_file)
''';
