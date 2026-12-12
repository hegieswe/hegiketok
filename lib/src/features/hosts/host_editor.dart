import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:uuid/uuid.dart';

import '../../data/host_credentials.dart';
import '../../data/host_providers.dart';
import '../../models/ssh_credentials.dart';
import '../../models/ssh_host.dart';
import '../../ssh/connection_test.dart';
import '../../ssh/ssh_errors.dart';
import '../../ssh/ssh_keys.dart';
import '../../ssh/ssh_target.dart';
import '../../theme/app_theme.dart';
import '../../theme/form_fields.dart';
import '../../theme/ui.dart';
import 'host_os.dart';
import 'key_tools.dart';

/// Tampilkan dialog tambah/edit host. [existing] diisi saat mengedit.
/// Mengembalikan true bila host disimpan.
Future<bool?> showHostEditor(BuildContext context, {SshHost? existing}) {
  return showDialog<bool>(
    context: context,
    builder: (_) => _HostEditorDialog(existing: existing),
  );
}

class _HostEditorDialog extends ConsumerStatefulWidget {
  const _HostEditorDialog({this.existing});

  final SshHost? existing;

  @override
  ConsumerState<_HostEditorDialog> createState() => _HostEditorDialogState();
}

class _HostEditorDialogState extends ConsumerState<_HostEditorDialog> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _label;
  late final TextEditingController _host;
  late final TextEditingController _port;
  late final TextEditingController _user;
  final _password = TextEditingController();
  final _keyPath = TextEditingController();
  final _passphrase = TextEditingController();
  final _tagInput = TextEditingController();
  late final TextEditingController _startup;

  final List<String> _tags = [];
  SshAuthMethod _method = SshAuthMethod.password;
  HostOs _os = HostOs.auto;
  String? _jumpHostId;
  bool _persistent = false;
  bool _forwardAgent = false;
  bool _obscure = true;

  // Bagian "Opsi lanjutan" terlipat secara bawaan agar form tetap ringkas;
  // terbuka sendiri bila host yang diedit memang memakai salah satunya.
  bool _advancedOpen = false;

  // Path berkas key yang terakhir berhasil dimuat (untuk tahu kapan path yang
  // diketik perlu dimuat ulang saat Simpan).
  String? _loadedPath;

  // Sebelum Simpan pertama, kolom tidak "memarahi" pengguna yang baru mulai
  // mengetik. Setelah Simpan gagal validasi, galat diperbarui sambil mengetik
  // sehingga langsung hilang begitu kolomnya diisi.
  AutovalidateMode _autovalidate = AutovalidateMode.disabled;

  // Konten private key yang sudah dimuat dari file / baru dibuat (jika ada).
  String? _loadedKey;

  // Rahasia yang sudah tersimpan untuk host ini (saat mengedit).
  HostSecret? _stored;

  // true bila Keychain sudah terbaca (sehingga "tidak ada key" itu pasti).
  bool _secretKnown = false;

  // Public key dari key yang sedang aktif (baru dimuat, atau yang tersimpan).
  SshPublicKeyInfo? _publicKey;
  String? _publicKeyError;
  String? _keyStatus;
  String? _saveError;
  bool _saving = false;

  // "Tes koneksi": sedang berjalan + hasil terakhir (dibatalkan bila data
  // koneksi diubah, supaya hasil lama tidak menyesatkan).
  bool _testing = false;
  ConnectionTestResult? _testResult;
  String? _testNote;

  // Kolom Host: saat ditinggalkan, teks tempelan seperti `user@host:port`
  // atau `ssh -p 2222 user@host` dipecah ke kolom yang semestinya.
  late final FocusNode _hostFocus = FocusNode()
    ..addListener(() {
      if (!_hostFocus.hasFocus) _normalizeHost();
    });

  bool get _isEdit => widget.existing != null;

  /// Pecah isi kolom Host bila berisi lebih dari sekadar alamat.
  void _normalizeHost() {
    if (!mounted) return;
    final raw = _host.text.trim();
    final target = parseSshTarget(raw);
    if (target == null || target.host == raw) return;
    _host.text = target.host;
    if (target.user != null) _user.text = target.user!;
    if (target.port != null) _port.text = '${target.port}';
  }

  // ID host baru dibuat SEKALI per dialog, supaya menekan Simpan lagi setelah
  // gagal tidak menghasilkan host ganda.
  late final String _newHostId = const Uuid().v4();

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _label = TextEditingController(text: e?.label ?? '');
    _host = TextEditingController(text: e?.host ?? '');
    _port = TextEditingController(text: (e?.port ?? 22).toString());
    _user = TextEditingController(text: e?.username ?? '');
    _method = e?.authMethod ?? SshAuthMethod.password;
    _jumpHostId = e?.jumpHostId;
    _os = e?.os ?? HostOs.auto;
    _persistent = e?.persistentSession ?? false;
    _forwardAgent = e?.forwardAgent ?? false;
    _tags.addAll(e?.tags ?? const []);
    _startup = TextEditingController(text: e?.startupCommand ?? '');
    _advancedOpen =
        e != null &&
        (e.jumpHostId != null ||
            (e.startupCommand?.trim().isNotEmpty ?? false) ||
            e.persistentSession ||
            e.forwardAgent);
    if (e != null) _loadStoredSecret(e.id);
    for (final c in [_host, _port, _user, _password, _passphrase]) {
      c.addListener(_onConnectionFieldChanged);
    }
  }

  // Dipanggil tiap kali data koneksi berubah: segarkan peringatan (username,
  // alamat) dan buang hasil tes yang sudah tidak berlaku.
  void _onConnectionFieldChanged() {
    if (!mounted) return;
    setState(() {
      _testResult = null;
      _testNote = null;
    });
  }

  /// Kredensial dari isi form saat ini (belum disimpan), untuk "Tes koneksi".
  /// Mengembalikan null + mengisi [_testNote] bila datanya belum lengkap.
  Future<SshCredentials?> _formCredentials() async {
    final host = _host.text.trim();
    final user = _user.text.trim();
    if (host.isEmpty || user.isEmpty) {
      _testNote = 'Isi Host dan Username dulu.';
      return null;
    }
    final repo = ref.read(hostRepositoryProvider);
    final all = ref.read(hostsProvider).asData?.value ?? const <SshHost>[];
    final jumps = await resolveJumpChain(
      _jumpHostId,
      loadSecret: repo.loadSecret,
      allHosts: all,
      visited: {if (widget.existing != null) widget.existing!.id},
    );
    final port = int.tryParse(_port.text.trim()) ?? 22;

    if (_method == SshAuthMethod.password) {
      final pw = _password.text.isNotEmpty ? _password.text : _stored?.password;
      if (pw == null || pw.isEmpty) {
        _testNote = 'Isi password dulu.';
        return null;
      }
      return SshCredentials(
        host: host,
        port: port,
        username: user,
        password: pw,
        jumpHosts: jumps,
      );
    }

    final key = _activeKey;
    if (key == null || key.trim().isEmpty) {
      _testNote = 'Muat private key atau buat key baru dulu.';
      return null;
    }
    final typed = _passphrase.text;
    final pass = typed.isNotEmpty
        ? typed
        : (_loadedKey == null ? _stored?.passphrase : null);
    return SshCredentials(
      host: host,
      port: port,
      username: user,
      privateKey: key,
      passphrase: pass,
      jumpHosts: jumps,
    );
  }

  Future<void> _testConnection() async {
    if (_testing) return;
    _normalizeHost();
    setState(() {
      _testing = true;
      _testResult = null;
      _testNote = null;
    });
    ConnectionTestResult? result;
    try {
      final creds = await _formCredentials();
      if (creds != null) {
        result = await ref.read(connectionTesterProvider)(creds);
      }
    } catch (e) {
      result = ConnectionTestResult.failed(describeSshError(e));
    }
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testResult = result;
    });
  }

  Future<void> _loadStoredSecret(String id) async {
    try {
      final secret = await ref.read(hostRepositoryProvider).loadSecret(id);
      if (!mounted) return;
      setState(() {
        _stored = secret;
        _secretKnown = true;
      });
      _refreshPublicKey();
    } catch (_) {
      // Keychain tak terbaca → panel public key cukup tidak tampil.
    }
  }

  /// Private key yang berlaku sekarang: yang baru dimuat/dibuat, atau yang
  /// sudah tersimpan untuk host ini.
  String? get _activeKey => _loadedKey ?? _stored?.privateKey;

  String get _keyComment {
    final name = _label.text.trim().isNotEmpty ? _label.text : _host.text;
    final c = sanitizeKeyComment(name);
    return c.isEmpty ? 'hegiketok' : 'hegiketok@$c';
  }

  /// Hitung ulang public key dari [_activeKey] (dan passphrase yang relevan).
  void _refreshPublicKey() {
    final pem = _activeKey;
    if (pem == null || pem.trim().isEmpty) {
      setState(() {
        _publicKey = null;
        _publicKeyError = null;
      });
      return;
    }
    final typed = _passphrase.text;
    // Passphrase tersimpan hanya berlaku untuk key yang tersimpan.
    final pass = typed.isNotEmpty
        ? typed
        : (_loadedKey == null ? _stored?.passphrase : null);
    try {
      final info = describePrivateKey(
        pem,
        passphrase: pass,
        comment: _keyComment,
      );
      setState(() {
        _publicKey = info;
        _publicKeyError = null;
      });
    } on SshKeyException catch (e) {
      setState(() {
        _publicKey = null;
        _publicKeyError = e.message;
      });
    }
  }

  Future<void> _generateKey() async {
    if (_activeKey != null) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (_) => AlertDialog(
          backgroundColor: AppTheme.surface,
          title: Text(
            'Ganti key host ini?',
            style: TextStyle(color: AppTheme.textPrimary, fontSize: 16),
          ),
          content: SizedBox(
            width: 380,
            child: Text(
              'Key baru akan menggantikan key yang sekarang saat kamu menekan '
              'Simpan. Server baru menerima key baru setelah public key-nya '
              'dipasang — pakai "Pasang ke server…" sebelum menyimpan.',
              style: TextStyle(color: AppTheme.textMuted, fontSize: 13),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text('Batal', style: TextStyle(color: AppTheme.textMuted)),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              style: FilledButton.styleFrom(
                backgroundColor: AppTheme.accent,
                foregroundColor: AppTheme.onAccent,
              ),
              child: const Text('Buat key baru'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    final key = generateEd25519Key(comment: _keyComment);
    _keyPath.clear();
    _passphrase.clear();
    setState(() {
      _loadedKey = key.privatePem;
      _loadedPath = null; // path yang sama diketik lagi: berkasnya dimuat lagi
      _publicKey = key.public;
      _publicKeyError = null;
      _keyStatus =
          '✓ Key ed25519 baru dibuat — disimpan ke Keychain saat '
          'kamu menekan Simpan';
    });
  }

  Future<void> _installKey() async {
    final info = _publicKey;
    if (info == null) return;
    if (_host.text.trim().isEmpty || _user.text.trim().isEmpty) {
      setState(
        () => _keyStatus = '✗ Isi Host dan Username dulu sebelum memasang key',
      );
      return;
    }
    final repo = ref.read(hostRepositoryProvider);
    final all = ref.read(hostsProvider).asData?.value ?? const <SshHost>[];
    final installed = await showInstallKeyDialog(
      context,
      host: _host.text.trim(),
      port: int.tryParse(_port.text.trim()) ?? 22,
      username: _user.text.trim(),
      publicKeyLine: info.line,
      initialPassword: _password.text.isNotEmpty
          ? _password.text
          : _stored?.password,
      resolveJumpChain: () => resolveJumpChain(
        _jumpHostId,
        loadSecret: repo.loadSecret,
        allHosts: all,
        visited: {if (widget.existing != null) widget.existing!.id},
      ),
    );
    if (installed == true && mounted) {
      setState(() => _keyStatus = '✓ Public key terpasang di server');
    }
  }

  void _addTag(String raw) {
    final tag = raw.trim().toLowerCase();
    if (tag.isEmpty) return;
    if (!_tags.contains(tag)) setState(() => _tags.add(tag));
    _tagInput.clear();
  }

  @override
  void dispose() {
    _label.dispose();
    _host.dispose();
    _port.dispose();
    _user.dispose();
    _password.dispose();
    _keyPath.dispose();
    _passphrase.dispose();
    _tagInput.dispose();
    _startup.dispose();
    _hostFocus.dispose();
    super.dispose();
  }

  /// Buka pemilih berkas (mulai dari ~/.ssh bila ada) lalu muat key-nya.
  Future<void> _pickKeyFile() async {
    try {
      final home = Platform.environment['HOME'];
      final sshDir = home == null ? null : '$home/.ssh';
      final file = await FilePicker.pickFile(
        dialogTitle: 'Pilih private key',
        initialDirectory: (sshDir != null && Directory(sshDir).existsSync())
            ? sshDir
            : null,
      );
      final path = file?.path;
      if (path == null || !mounted) return;
      _keyPath.text = path;
      await _loadKeyFile();
    } catch (e) {
      if (mounted) {
        setState(() => _keyStatus = '✗ Tidak bisa membuka pemilih berkas: $e');
      }
    }
  }

  /// Muat private key dari path di kolom. `~/` diperluas ke folder home.
  Future<void> _loadKeyFile() async {
    final typed = _keyPath.text.trim();
    if (typed.isEmpty) return;
    final path = expandHomePath(typed, Platform.environment['HOME']);
    final name = path.split('/').last;
    try {
      final content = await File(path).readAsString();
      if (!mounted) return;
      final problem = privateKeyFileProblem(name, content);
      if (problem != null) {
        setState(() {
          _loadedKey = null;
          _loadedPath = null;
          _keyStatus = '✗ $problem';
        });
        _refreshPublicKey();
        return;
      }
      setState(() {
        _loadedKey = content;
        _loadedPath = typed;
        _keyStatus = '✓ $name dimuat';
      });
      _refreshPublicKey();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loadedKey = null;
        _loadedPath = null;
        _keyStatus = '✗ Berkas tidak bisa dibaca — periksa path-nya';
      });
      _refreshPublicKey();
    }
  }

  Future<void> _submit() async {
    _normalizeHost();
    if (!_formKey.currentState!.validate()) {
      setState(() => _autovalidate = AutovalidateMode.onUserInteraction);
      return;
    }

    // Path key diketik tapi belum dimuat (tanpa menekan Enter) → muat dulu,
    // supaya tidak perlu langkah terpisah.
    if (_method == SshAuthMethod.key) {
      final typed = _keyPath.text.trim();
      if (typed.isNotEmpty && typed != _loadedPath) {
        await _loadKeyFile();
        if (!mounted) return;
        if (_loadedPath != typed) return; // gagal dimuat; pesannya sudah tampil
      }
    }

    // Validasi khusus metode key saat membuat host baru.
    // Saat mengedit, hanya blokir bila Keychain sudah terbaca dan memang
    // kosong — jangan menghalangi simpan gara-gara Keychain lambat/terkunci.
    if (_method == SshAuthMethod.key &&
        _activeKey == null &&
        (!_isEdit || _secretKnown)) {
      setState(
        () => _keyStatus = '✗ Muat file private key atau buat key baru dulu',
      );
      return;
    }

    setState(() {
      _saving = true;
      _saveError = null;
    });

    final host =
        (widget.existing ??
                SshHost(id: _newHostId, label: '', host: '', username: ''))
            .copyWith(
              label: _label.text.trim().isEmpty
                  ? _host.text.trim()
                  : _label.text.trim(),
              host: _host.text.trim(),
              port: int.tryParse(_port.text.trim()) ?? 22,
              username: _user.text.trim(),
              authMethod: _method,
              jumpHostId: _jumpHostId,
              clearJumpHost: _jumpHostId == null,
              tags: List<String>.unmodifiable(_tags),
              startupCommand: _startup.text.trim(),
              os: _os,
              persistentSession: _persistent,
              forwardAgent: _method == SshAuthMethod.key && _forwardAgent,
            );

    final isPassword = _method == SshAuthMethod.password;
    try {
      await ref
          .read(hostsProvider.notifier)
          .save(
            host,
            password: isPassword && _password.text.isNotEmpty
                ? _password.text
                : null,
            privateKey: !isPassword ? _loadedKey : null,
            // Key baru (dimuat/dibuat) → passphrase ikut diganti, termasuk
            // dikosongkan, agar passphrase key lama tidak terbawa.
            passphrase: isPassword
                ? null
                : (_passphrase.text.isNotEmpty
                      ? _passphrase.text
                      : (_loadedKey != null ? '' : null)),
          );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _saveError = describeSaveError(e);
        });
      }
    }
  }

  // ─────────────────────────────── Tampilan ───────────────────────────────

  @override
  Widget build(BuildContext context) {
    // Tinggi dibatasi layar: isi menggulir, sedangkan judul dan tombol aksi
    // tetap terlihat (tidak ikut tergulir keluar).
    final maxHeight = MediaQuery.sizeOf(context).height - 48;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 500, maxHeight: maxHeight),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _header(),
            Divider(height: 1, color: AppTheme.border),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 18, 24, 22),
                child: Form(
                  key: _formKey,
                  autovalidateMode: _autovalidate,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SectionLabel('Koneksi'),
                      const SizedBox(height: 10),
                      _addressRow(),
                      if (hostAddressWarning(_host.text) != null)
                        FieldWarning(hostAddressWarning(_host.text)!),
                      const SizedBox(height: 14),
                      LabeledField(
                        fieldKey: const Key('host-editor.username'),
                        label: 'Username',
                        controller: _user,
                        hint: 'mis. root',
                        validator: _required,
                      ),
                      if (usernameWarning(_user.text) != null)
                        FieldWarning(usernameWarning(_user.text)!),
                      const SizedBox(height: 16),
                      _authMethodToggle(),
                      const SizedBox(height: 14),
                      if (_method == SshAuthMethod.password)
                        _passwordFields()
                      else
                        _keyFields(),
                      const SizedBox(height: 24),
                      const SectionLabel('Tampilan'),
                      const SizedBox(height: 10),
                      LabeledField(
                        fieldKey: const Key('host-editor.label'),
                        label: 'Nama',
                        controller: _label,
                        hint: 'opsional — bawaan: alamat host',
                      ),
                      const SizedBox(height: 14),
                      _tagField(),
                      const SizedBox(height: 14),
                      _osPicker(),
                      const SizedBox(height: 20),
                      _advancedSection(),
                    ],
                  ),
                ),
              ),
            ),
            Divider(height: 1, color: AppTheme.border),
            _footer(),
          ],
        ),
      ),
    );
  }

  Widget _header() {
    return DialogHeader(
      icon: Icons.dns_outlined,
      title: _isEdit ? 'Edit Host' : 'Host Baru',
      onClose: _saving ? null : () => Navigator.of(context).pop(false),
    );
  }

  /// Aksi + hasil (tes koneksi / galat simpan). Menempel di bawah supaya
  /// selalu terlihat, sepanjang apa pun formnya.
  Widget _footer() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_saveError != null) ...[
            _messageBox(
              icon: Icons.error_outline_rounded,
              color: AppTheme.danger,
              title: _saveError!,
            ),
            const SizedBox(height: 12),
          ] else if (_testResult != null || _testNote != null) ...[
            _testResultBox(),
            const SizedBox(height: 12),
          ],
          Row(
            children: [
              // Expanded + label ber-elipsis: baris ini tetap muat pada huruf
              // besar / teks yang lebih panjang.
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(
                    onPressed: (_saving || _testing) ? null : _testConnection,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppTheme.textPrimary,
                      side: BorderSide(color: AppTheme.borderStrong),
                    ),
                    icon: _testing
                        ? SizedBox(
                            width: 13,
                            height: 13,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: AppTheme.accent,
                            ),
                          )
                        : const Icon(Icons.wifi_tethering_rounded, size: 15),
                    label: Text(
                      _testing ? 'Menguji…' : 'Tes koneksi',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: _saving
                    ? null
                    : () => Navigator.of(context).pop(false),
                child: Text(
                  'Batal',
                  style: TextStyle(color: AppTheme.textMuted),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _saving ? null : _submit,
                style: FilledButton.styleFrom(
                  backgroundColor: AppTheme.accent,
                  foregroundColor: AppTheme.onAccent,
                ),
                child: _saving
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: AppTheme.onAccent,
                        ),
                      )
                    : const Text('Simpan'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _addressRow() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          flex: 3,
          child: LabeledField(
            fieldKey: const Key('host-editor.host'),
            label: 'Host / IP',
            controller: _host,
            focusNode: _hostFocus,
            hint: 'mis. 192.168.1.10 atau user@host',
            validator: _required,
            // Host baru: langsung siap diketik.
            autofocus: !_isEdit,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          flex: 1,
          child: LabeledField(
            fieldKey: const Key('host-editor.port'),
            label: 'Port',
            controller: _port,
            keyboardType: TextInputType.number,
          ),
        ),
      ],
    );
  }

  Widget _messageBox({
    required IconData icon,
    required Color color,
    required String title,
    String? detail,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(AppTheme.rSm),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 15, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (detail != null && detail.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    detail,
                    style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _testResultBox() {
    final r = _testResult;
    if (r == null) {
      return _messageBox(
        icon: Icons.info_outline_rounded,
        color: AppTheme.warning,
        title: _testNote ?? '',
      );
    }
    if (r.ok) {
      return _messageBox(
        icon: Icons.check_circle_rounded,
        color: AppTheme.success,
        title: 'Tersambung sebagai ${_user.text.trim()}@${_host.text.trim()}',
        detail: r.detail,
      );
    }
    return _messageBox(
      icon: Icons.error_outline_rounded,
      color: AppTheme.danger,
      title: r.failure!.message,
      detail: r.failure!.hint,
    );
  }

  Widget _authMethodToggle() {
    Widget option(SshAuthMethod m, IconData icon, String text) {
      final selected = _method == m;
      return Expanded(
        child: InkWell(
          onTap: () => setState(() {
            _method = m;
            _testResult = null;
            _testNote = null;
          }),
          borderRadius: BorderRadius.circular(AppTheme.rSm),
          child: Container(
            height: kFieldHeight,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: selected
                  ? AppTheme.accent.withValues(alpha: 0.15)
                  : AppTheme.surfaceInput,
              borderRadius: BorderRadius.circular(AppTheme.rSm),
              border: Border.all(
                color: selected ? AppTheme.accent : AppTheme.border,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: 15,
                  color: selected ? AppTheme.accent : AppTheme.textMuted,
                ),
                const SizedBox(width: 6),
                Text(
                  text,
                  style: TextStyle(
                    color: selected ? AppTheme.accent : AppTheme.textMuted,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Autentikasi', style: appFieldLabelStyle()),
        const SizedBox(height: 6),
        Row(
          children: [
            option(SshAuthMethod.password, Icons.password, 'Password'),
            const SizedBox(width: 10),
            option(SshAuthMethod.key, Icons.vpn_key_outlined, 'SSH Key'),
          ],
        ),
      ],
    );
  }

  Widget _passwordFields() {
    return LabeledField(
      fieldKey: const Key('host-editor.password'),
      label: _isEdit ? 'Password (kosongkan = tak diubah)' : 'Password',
      controller: _password,
      obscure: _obscure,
      onSubmitted: (_) => _submit(),
      suffix: IconButton(
        tooltip: _obscure ? 'Tampilkan' : 'Sembunyikan',
        icon: Icon(
          _obscure ? Icons.visibility_off_outlined : Icons.visibility_outlined,
          size: 18,
          color: AppTheme.textMuted,
        ),
        onPressed: () => setState(() => _obscure = !_obscure),
      ),
    );
  }

  Widget _keyFields() {
    final status = _keyStatus;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Private key', style: appFieldLabelStyle()),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: TextFormField(
                key: const Key('host-editor.keyPath'),
                controller: _keyPath,
                onFieldSubmitted: (_) => _loadKeyFile(),
                style: appFieldTextStyle(),
                decoration: _fieldDecoration(hint: '~/.ssh/id_ed25519'),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              height: kFieldHeight,
              child: OutlinedButton.icon(
                onPressed: _pickKeyFile,
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppTheme.textPrimary,
                  side: BorderSide(color: AppTheme.borderStrong),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(AppTheme.rSm),
                  ),
                ),
                icon: const Icon(Icons.folder_open_rounded, size: 15),
                label: const Text('Pilih…'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: _generateKey,
            style: TextButton.styleFrom(
              foregroundColor: AppTheme.accent,
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 6),
            ),
            icon: const Icon(Icons.add_moderator_outlined, size: 15),
            label: const Text('Buat key baru (ed25519)'),
          ),
        ),
        if (status != null) ...[
          const SizedBox(height: 4),
          Text(
            status,
            style: TextStyle(
              color: status.startsWith('✓')
                  ? AppTheme.success
                  : AppTheme.danger,
              fontSize: 12,
            ),
          ),
        ],
        const SizedBox(height: 14),
        LabeledField(
          fieldKey: const Key('host-editor.passphrase'),
          label: 'Passphrase key (opsional)',
          controller: _passphrase,
          obscure: true,
          onChanged: (_) => _refreshPublicKey(),
        ),
        if (_publicKey != null) ...[
          const SizedBox(height: 14),
          PublicKeyPanel(info: _publicKey!, onInstall: _installKey),
        ] else if (_publicKeyError != null) ...[
          const SizedBox(height: 10),
          Text(
            _publicKeyError!,
            style: TextStyle(color: AppTheme.warning, fontSize: 12),
          ),
        ],
      ],
    );
  }

  Widget _osPicker() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Sistem operasi (ikon & warna)', style: appFieldLabelStyle()),
        const SizedBox(height: 6),
        DropdownButtonFormField<HostOs>(
          initialValue: _os,
          isExpanded: true,
          dropdownColor: AppTheme.surfaceHigh,
          icon: Icon(Icons.arrow_drop_down, color: AppTheme.textMuted),
          style: _fieldTextStyle,
          decoration: _dropdownDecoration,
          items: [
            for (final o in HostOs.values)
              DropdownMenuItem<HostOs>(
                value: o,
                child: Row(
                  children: [
                    Icon(
                      o.icon,
                      size: 16,
                      color: o == HostOs.auto ? AppTheme.textMuted : o.color,
                    ),
                    const SizedBox(width: 10),
                    Text(o.label),
                  ],
                ),
              ),
          ],
          onChanged: (v) => setState(() => _os = v ?? HostOs.auto),
        ),
      ],
    );
  }

  Widget _tagField() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Tag (opsional)', style: appFieldLabelStyle()),
        const SizedBox(height: 6),
        Container(
          width: double.infinity,
          constraints: const BoxConstraints(minHeight: kFieldHeight),
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
          decoration: BoxDecoration(
            color: AppTheme.surfaceInput,
            borderRadius: BorderRadius.circular(AppTheme.rSm),
            border: Border.all(color: AppTheme.border),
          ),
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            runAlignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final t in _tags)
                Container(
                  padding: const EdgeInsets.fromLTRB(9, 4, 5, 4),
                  decoration: BoxDecoration(
                    color: AppTheme.accent.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(AppTheme.rPill),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        t,
                        style: TextStyle(
                          color: AppTheme.accent,
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 3),
                      InkWell(
                        onTap: () => setState(() => _tags.remove(t)),
                        borderRadius: BorderRadius.circular(AppTheme.rPill),
                        child: Icon(
                          Icons.close_rounded,
                          size: 13,
                          color: AppTheme.accent,
                        ),
                      ),
                    ],
                  ),
                ),
              IntrinsicWidth(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 150),
                  child: TextField(
                    key: const Key('host-editor.tagInput'),
                    controller: _tagInput,
                    style: TextStyle(color: AppTheme.textPrimary, fontSize: 13),
                    decoration: InputDecoration(
                      isDense: true,
                      border: InputBorder.none,
                      contentPadding: const EdgeInsets.symmetric(vertical: 6),
                      hintText: _tags.isEmpty
                          ? 'ketik lalu Enter, mis. prod'
                          : '+ tag',
                      hintStyle: TextStyle(
                        color: AppTheme.textFaint,
                        fontSize: 13,
                      ),
                    ),
                    onChanged: (v) {
                      // Koma atau spasi memisah tag.
                      if (v.endsWith(',') || v.endsWith(' ')) {
                        _addTag(v.substring(0, v.length - 1));
                      }
                    },
                    onSubmitted: _addTag,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // ─────────────────────────── Opsi lanjutan ──────────────────────────────

  /// Ringkasan opsi lanjutan yang sedang aktif (tampil saat bagiannya
  /// terlipat, supaya tetap terlihat apa saja yang menyala).
  List<String> get _advancedSummary => [
    if (_jumpHostId != null) 'bastion',
    if (_startup.text.trim().isNotEmpty) 'startup',
    if (_persistent) 'tmux',
    if (_method == SshAuthMethod.key && _forwardAgent) 'agent',
  ];

  Widget _advancedSection() {
    final summary = _advancedSummary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          key: const Key('host-editor.advancedToggle'),
          onTap: () => setState(() => _advancedOpen = !_advancedOpen),
          borderRadius: BorderRadius.circular(AppTheme.rSm),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(
              children: [
                AnimatedRotation(
                  turns: _advancedOpen ? 0.25 : 0,
                  duration: AppTheme.fast,
                  child: Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: AppTheme.textMuted,
                  ),
                ),
                const SizedBox(width: 4),
                const SectionLabel('Opsi lanjutan'),
                const SizedBox(width: 10),
                if (!_advancedOpen)
                  Expanded(
                    child: summary.isEmpty
                        ? Text(
                            'bastion, perintah awal, tmux, agent',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: AppTheme.textFaint,
                              fontSize: 11.5,
                            ),
                          )
                        : Wrap(
                            spacing: 6,
                            children: [
                              for (final s in summary)
                                Pill(s, color: AppTheme.accent),
                            ],
                          ),
                  ),
              ],
            ),
          ),
        ),
        if (_advancedOpen) ...[
          const SizedBox(height: 10),
          _jumpHostPicker(),
          const SizedBox(height: 14),
          LabeledField(
            fieldKey: const Key('host-editor.startup'),
            label: 'Perintah awal (opsional)',
            controller: _startup,
            hint: 'mis. cd /var/www && ls',
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 14),
          _optionCard(
            icon: Icons.auto_mode_rounded,
            title: 'Sesi persisten (tmux)',
            description:
                'Program tetap hidup saat koneksi putus; sambung ulang '
                'melanjutkan sesi. Butuh tmux di server.',
            value: _persistent,
            onChanged: (v) => setState(() => _persistent = v),
          ),
          if (_method == SshAuthMethod.key) ...[
            const SizedBox(height: 10),
            _optionCard(
              icon: Icons.forward_rounded,
              title: 'Agent forwarding',
              description:
                  'Dari server ini kamu bisa ssh/git ke mesin lain memakai '
                  'key ini, tanpa menyalin key-nya. Aktifkan hanya untuk '
                  'server yang kamu percaya.',
              value: _forwardAgent,
              // Ada implikasi keamanan → warna peringatan saat menyala.
              activeColor: AppTheme.warning,
              onChanged: (v) => setState(() => _forwardAgent = v),
            ),
          ],
        ],
      ],
    );
  }

  /// Kartu opsi hidup/mati dengan penjelasan singkat.
  Widget _optionCard({
    required IconData icon,
    required String title,
    required String description,
    required bool value,
    required ValueChanged<bool> onChanged,
    Color? activeColor,
  }) {
    final active = activeColor ?? AppTheme.accent;
    return InkWell(
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      onTap: () => onChanged(!value),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
        decoration: BoxDecoration(
          color: AppTheme.surfaceInput,
          borderRadius: BorderRadius.circular(AppTheme.rSm),
          border: Border.all(
            color: value ? active.withValues(alpha: 0.6) : AppTheme.border,
          ),
        ),
        child: Row(
          children: [
            Icon(icon, size: 18, color: value ? active : AppTheme.textMuted),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      color: AppTheme.textPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    description,
                    style: TextStyle(color: AppTheme.textMuted, fontSize: 11.5),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 4),
            Transform.scale(
              scale: 0.8,
              child: Switch(value: value, onChanged: onChanged),
            ),
          ],
        ),
      ),
    );
  }

  Widget _jumpHostPicker() {
    final hostsAsync = ref.watch(hostsProvider);
    final all = hostsAsync.asData?.value ?? const <SshHost>[];
    // Jangan boleh pilih diri sendiri sebagai bastion.
    final options = all.where((h) => h.id != widget.existing?.id).toList();
    // Bila jump yang tersimpan sudah tak ada, reset agar tak dangling.
    if (_jumpHostId != null && !options.any((h) => h.id == _jumpHostId)) {
      _jumpHostId = null;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Jump host / bastion (opsional)', style: appFieldLabelStyle()),
        const SizedBox(height: 6),
        DropdownButtonFormField<String?>(
          // Kunci ikut berubah bila daftar/pilihan berubah dari luar.
          key: ValueKey('jump-${options.length}-$_jumpHostId'),
          initialValue: _jumpHostId,
          isExpanded: true,
          dropdownColor: AppTheme.surfaceHigh,
          icon: Icon(Icons.arrow_drop_down, color: AppTheme.textMuted),
          style: _fieldTextStyle,
          decoration: _dropdownDecoration,
          items: [
            DropdownMenuItem<String?>(
              value: null,
              child: Text(
                'Koneksi langsung (tanpa bastion)',
                style: TextStyle(color: AppTheme.textMuted),
              ),
            ),
            for (final h in options)
              DropdownMenuItem<String?>(
                value: h.id,
                child: Text(
                  '${h.label}  ·  ${h.subtitle}',
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          onChanged: (v) => setState(() {
            _jumpHostId = v;
            _testResult = null;
            _testNote = null;
          }),
        ),
        if (options.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'Simpan host lain dulu untuk dipakai sebagai bastion.',
              style: TextStyle(color: AppTheme.textMuted, fontSize: 11),
            ),
          ),
      ],
    );
  }

  // ───────────────────────────── Gaya bersama ─────────────────────────────

  /// Gaya teks pilihan dropdown — diturunkan dari tipografi tema agar
  /// font-nya sama dengan teks lain di semua platform.
  TextStyle get _fieldTextStyle =>
      (Theme.of(context).textTheme.bodyMedium ?? const TextStyle()).copyWith(
        color: AppTheme.textPrimary,
        fontSize: 14,
      );

  InputDecoration _fieldDecoration({String? hint}) =>
      appFieldDecoration(hint: hint);

  InputDecoration get _dropdownDecoration =>
      appFieldDecoration(vertical: 12);

  static String? _required(String? v) =>
      (v == null || v.trim().isEmpty) ? 'Wajib diisi' : null;
}

/// Perluas awalan `~/` (atau `~` saja) ke folder home. Path lain dikembalikan
/// apa adanya.
String expandHomePath(String path, String? home) {
  if (home == null || home.isEmpty) return path;
  if (path == '~') return home;
  if (path.startsWith('~/')) return '$home${path.substring(1)}';
  return path;
}

/// Kenali kesalahan umum saat memilih berkas key. Mengembalikan penjelasan,
/// atau null bila isinya tampak seperti private key.
String? privateKeyFileProblem(String fileName, String content) {
  final text = content.trimLeft();
  if (text.isEmpty) return 'Berkas ini kosong.';
  final looksPublic = RegExp(
    r'^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-|sk-(ssh|ecdsa)-)',
  ).hasMatch(text);
  if (looksPublic || fileName.toLowerCase().endsWith('.pub')) {
    return 'Itu public key. Pilih berkas private key-nya — biasanya bernama '
        'sama tanpa akhiran .pub.';
  }
  if (!text.contains('PRIVATE KEY')) {
    return 'Berkas ini bukan private key yang dikenali.';
  }
  return null;
}

/// Pesan galat penyimpanan yang bisa dipahami pengguna.
String describeSaveError(Object e) {
  final text = e.toString();
  // -25293 errSecAuthFailed, -25308 errSecInteractionNotAllowed,
  // -128 userCanceled, -25300 errSecItemNotFound, -34018 missing entitlement.
  if (text.contains('-25293')) {
    return 'Keychain macOS menolak akses, jadi host belum disimpan. Biasanya '
        'ini terjadi bila app diperbarui/dibangun ulang saat masih terbuka. '
        'Tutup HegiKetok sepenuhnya lalu buka lagi, kemudian simpan ulang.';
  }
  if (text.contains('-25308')) {
    return 'Keychain sedang terkunci, jadi host belum disimpan. Buka kunci '
        'Mac/Keychain lalu coba lagi.';
  }
  if (text.contains('-128')) {
    return 'Akses Keychain dibatalkan, jadi host belum disimpan. Pilih '
        '"Always Allow" saat macOS meminta izin.';
  }
  if (text.contains('security result code') ||
      text.contains('PlatformException')) {
    return 'Keychain macOS gagal menyimpan rahasia, jadi host belum disimpan. '
        'Coba tutup dan buka ulang HegiKetok.\n($text)';
  }
  if (e is FormatException) {
    return 'Berkas daftar host (hosts.json) rusak, jadi tidak ditimpa. '
        'Pulihkan dari backup lewat Settings → Restore.';
  }
  return 'Gagal menyimpan: $text';
}
