import 'package:material_ui/material_ui.dart';

import '../../models/ssh_credentials.dart';
import '../../ssh/ssh_errors.dart';
import '../../ssh/ssh_target.dart';
import '../../theme/app_theme.dart';
import '../../theme/form_fields.dart';

/// Tampilkan dialog koneksi SSH cepat (sekali pakai, host tidak disimpan).
/// Mengembalikan [SshCredentials] bila pengguna menekan "Sambungkan", atau
/// null bila dibatalkan.
Future<SshCredentials?> showSshConnectionForm(BuildContext context) {
  return showDialog<SshCredentials>(
    context: context,
    builder: (_) => const _SshConnectionDialog(),
  );
}

class _SshConnectionDialog extends StatefulWidget {
  const _SshConnectionDialog();

  @override
  State<_SshConnectionDialog> createState() => _SshConnectionDialogState();
}

class _SshConnectionDialogState extends State<_SshConnectionDialog> {
  final _formKey = GlobalKey<FormState>();
  final _host = TextEditingController();
  final _port = TextEditingController(text: '22');
  final _user = TextEditingController();
  final _password = TextEditingController();
  bool _obscure = true;
  AutovalidateMode _autovalidate = AutovalidateMode.disabled;

  // Saat kolom Host ditinggalkan, teks tempelan seperti `user@host:port`
  // atau `ssh -p 2222 user@host` dipecah ke kolom yang semestinya.
  late final FocusNode _hostFocus = FocusNode()
    ..addListener(() {
      if (!_hostFocus.hasFocus) _normalizeHost();
    });

  @override
  void initState() {
    super.initState();
    // Segarkan peringatan (alamat/username) sambil mengetik.
    for (final c in [_host, _user]) {
      c.addListener(_refresh);
    }
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _user.dispose();
    _password.dispose();
    _hostFocus.dispose();
    super.dispose();
  }

  void _normalizeHost() {
    if (!mounted) return;
    final raw = _host.text.trim();
    final target = parseSshTarget(raw);
    if (target == null || target.host == raw) return;
    _host.text = target.host;
    if (target.user != null) _user.text = target.user!;
    if (target.port != null) _port.text = '${target.port}';
  }

  void _submit() {
    _normalizeHost();
    if (!_formKey.currentState!.validate()) {
      setState(() => _autovalidate = AutovalidateMode.onUserInteraction);
      return;
    }
    Navigator.of(context).pop(
      SshCredentials(
        host: _host.text.trim(),
        port: int.tryParse(_port.text.trim()) ?? 22,
        username: _user.text.trim(),
        password: _password.text,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final hostWarning = hostAddressWarning(_host.text);
    final userWarning = usernameWarning(_user.text);
    return Dialog(
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DialogHeader(
              icon: Icons.cloud_outlined,
              title: 'Koneksi SSH Cepat',
              subtitle: 'Sambung sekali — host tidak disimpan.',
              onClose: () => Navigator.of(context).pop(),
            ),
            Divider(height: 1, color: AppTheme.border),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 18, 24, 20),
                child: Form(
                  key: _formKey,
                  autovalidateMode: _autovalidate,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            flex: 3,
                            child: LabeledField(
                              fieldKey: const Key('quick-connect.host'),
                              controller: _host,
                              focusNode: _hostFocus,
                              label: 'Host / IP',
                              hint: 'mis. 192.168.1.10 atau user@host',
                              autofocus: true,
                              validator: (v) =>
                                  (v == null || v.trim().isEmpty)
                                  ? 'Host wajib diisi'
                                  : null,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            flex: 1,
                            child: LabeledField(
                              fieldKey: const Key('quick-connect.port'),
                              controller: _port,
                              label: 'Port',
                              keyboardType: TextInputType.number,
                            ),
                          ),
                        ],
                      ),
                      if (hostWarning != null) FieldWarning(hostWarning),
                      const SizedBox(height: 14),
                      LabeledField(
                        fieldKey: const Key('quick-connect.username'),
                        controller: _user,
                        label: 'Username',
                        hint: 'mis. root',
                        validator: (v) => (v == null || v.trim().isEmpty)
                            ? 'Username wajib diisi'
                            : null,
                      ),
                      if (userWarning != null) FieldWarning(userWarning),
                      const SizedBox(height: 14),
                      LabeledField(
                        fieldKey: const Key('quick-connect.password'),
                        controller: _password,
                        label: 'Password',
                        obscure: _obscure,
                        onSubmitted: (_) => _submit(),
                        suffix: IconButton(
                          tooltip: _obscure ? 'Tampilkan' : 'Sembunyikan',
                          icon: Icon(
                            _obscure
                                ? Icons.visibility_off_outlined
                                : Icons.visibility_outlined,
                            size: 18,
                            color: AppTheme.textMuted,
                          ),
                          onPressed: () => setState(() => _obscure = !_obscure),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Divider(height: 1, color: AppTheme.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
              child: Row(
                children: [
                  // Petunjuk singkat: untuk SSH key / bastion, simpan sebagai
                  // host.
                  Expanded(
                    child: Text(
                      'Butuh SSH key atau bastion? Simpan sebagai host.',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: AppTheme.textFaint, fontSize: 11),
                    ),
                  ),
                  const SizedBox(width: 12),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(
                      'Batal',
                      style: TextStyle(color: AppTheme.textMuted),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _submit,
                    style: FilledButton.styleFrom(
                      backgroundColor: AppTheme.accent,
                      foregroundColor: AppTheme.onAccent,
                    ),
                    child: const Text('Sambungkan'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
