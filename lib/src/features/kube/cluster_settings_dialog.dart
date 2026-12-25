import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/host_providers.dart';
import '../../kube/cluster_session.dart' show parseHostPort;
import '../../kube/cluster_settings.dart';
import '../../kube/kube_providers.dart';
import '../../kube/kubeconfig.dart';
import '../../kube/protection.dart';
import '../../models/ssh_host.dart';
import '../../theme/app_theme.dart';
import '../../theme/form_fields.dart';
import '../../theme/ui.dart';
import 'certificate_pin_dialog.dart' show fingerprintLines, pinFailureText;

/// Penjelasan satu baris tiap tingkat perlindungan (spec 7.2).
String protectionExplanation(ProtectionLevel l) => switch (l) {
      ProtectionLevel.readOnly =>
        'Semua aksi pengubah dinonaktifkan, termasuk shell dan terminal '
            'kubectl. Log dan port-forward tetap bisa.',
      ProtectionLevel.careful =>
        'Aksi pengubah minta konfirmasi; aksi destruktif (hapus, drain, '
            'scale ke 0, rollback) minta konfirmasi tegas.',
      ProtectionLevel.production =>
        'Aksi pengubah minta mengetik nama resource/namespace; tab bertanda '
            'merah; shell, port-forward, dan terminal kubectl minta '
            'konfirmasi.',
    };

/// Warna lencana tingkat perlindungan.
Color protectionColor(ProtectionLevel l) => switch (l) {
      ProtectionLevel.readOnly => AppTheme.info,
      ProtectionLevel.careful => AppTheme.textMuted,
      ProtectionLevel.production => AppTheme.danger,
    };

/// Teks lencana tingkat, termasuk alasan bila belum ditinjau.
String protectionBadgeText(ClusterSettings s) => s.serverChanged
    ? '${s.protection.label} (server berubah)'
    : s.protection == ProtectionLevel.production && !s.protectionConfirmed
    ? '${s.protection.label} (disarankan)'
    : s.protection.label;

/// Warna lencana: server berubah menonjol juga di tingkat selain Produksi.
Color protectionBadgeColor(ClusterSettings s) =>
    s.serverChanged && s.protection != ProtectionLevel.production
    ? AppTheme.warning
    : protectionColor(s.protection);

IconData protectionIcon(ProtectionLevel l) => switch (l) {
      ProtectionLevel.readOnly => Icons.visibility_outlined,
      ProtectionLevel.careful => Icons.shield_outlined,
      ProtectionLevel.production => Icons.gpp_maybe_outlined,
    };

/// Galat alamat API server lewat bastion; null bila kosong atau valid.
String? apiAddressError(String? raw) {
  final s = raw?.trim() ?? '';
  if (s.isEmpty) return null;
  final parsed = parseHostPort(s);
  if (parsed == null || parsed.$1.isEmpty || parsed.$2 < 1 || parsed.$2 > 65535) {
    return 'Alamat tidak valid. Tulis host:port, mis. 10.0.0.5:6443.';
  }
  return null;
}

/// Pilih satu berkas kubeconfig lalu tambahkan ke daftar berkas tambahan
/// (dan baca ulang). Mengembalikan true bila ada yang ditambahkan.
Future<bool> pickAndAddKubeconfig(WidgetRef ref) async {
  final path = await ref.read(kubeconfigFilePickerProvider)();
  if (path == null || path.isEmpty) return false;
  final notifier = ref.read(kubeconfigProvider.notifier);
  final current = notifier.extraFiles;
  if (current.contains(path)) return false;
  await notifier.setExtraFiles([...current, path]);
  return true;
}

/// Dialog pengaturan satu cluster: tingkat perlindungan, host SSH perantara,
/// alamat API lewat bastion. Disimpan di pengaturan app, bukan di
/// kubeconfig.
Future<void> showClusterSettingsDialog(BuildContext context, KubeContext ctx) {
  return showDialog<void>(
    context: context,
    builder: (_) => _ClusterSettingsDialog(ctx: ctx),
  );
}

class _ClusterSettingsDialog extends ConsumerStatefulWidget {
  const _ClusterSettingsDialog({required this.ctx});
  final KubeContext ctx;

  @override
  ConsumerState<_ClusterSettingsDialog> createState() =>
      _ClusterSettingsDialogState();
}

class _ClusterSettingsDialogState
    extends ConsumerState<_ClusterSettingsDialog> {
  final _formKey = GlobalKey<FormState>();
  final _apiVia = TextEditingController();
  late ProtectionLevel _level;
  late bool _confirmed;
  String? _sshHostId;
  bool _saving = false;
  String? _saveError;

  /// Server saat pengaturan terakhir ditinjau, bila kini berbeda.
  String? _oldServer;

  /// Sidik jari sertifikat API server yang disematkan untuk server ini.
  String? _pin;
  bool _pinRemoved = false;
  bool _removingPin = false;
  String? _pinError;

  @override
  void initState() {
    super.initState();
    final s = ref.read(clusterSettingsProvider.notifier).forContext(widget.ctx);
    _level = s.protection;
    _confirmed = s.protectionConfirmed;
    _sshHostId = s.sshHostId;
    if (s.serverChanged) {
      _oldServer = kubeServerLabel(Uri.tryParse(s.server!) ?? Uri());
    }
    _apiVia.text = s.apiServerViaBastion ?? '';
    _pin = s.certificatePin;
  }

  /// Hapus sematan sekarang juga (bukan saat Simpan): sambungan berikutnya
  /// menolak sertifikat itu lagi sampai dipercayai ulang lewat dialognya.
  Future<void> _removePin() async {
    setState(() {
      _removingPin = true;
      _pinError = null;
    });
    try {
      await ref
          .read(clusterSettingsProvider.notifier)
          .removeCertificatePin(widget.ctx);
      if (mounted) {
        setState(() {
          _pin = null;
          _pinRemoved = true;
          _removingPin = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _removingPin = false;
          _pinError = 'Sematan gagal dihapus: ${pinFailureText(e)}';
        });
      }
    }
  }

  @override
  void dispose() {
    _apiVia.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!(_formKey.currentState?.validate() ?? true)) return;
    final api = _apiVia.text.trim();
    // Turunkan dari pengaturan yang ada agar kolom lain (kini atau nanti)
    // tidak hilang.
    final s = ref
        .read(clusterSettingsProvider.notifier)
        .forContext(widget.ctx)
        .copyWith(
          protection: _level,
          sshHostId: _sshHostId,
          apiServerViaBastion: _sshHostId == null || api.isEmpty ? null : api,
        )
        // Menyimpan = meninjau, untuk server yang berlaku sekarang.
        .reviewedFor(widget.ctx);
    setState(() {
      _saving = true;
      _saveError = null;
    });
    try {
      await ref.read(clusterSettingsProvider.notifier).save(s);
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _saveError = 'Pengaturan gagal disimpan: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final maxHeight = MediaQuery.sizeOf(context).height - 48;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 520, maxHeight: maxHeight),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DialogHeader(
              icon: Icons.hub_outlined,
              title: 'Pengaturan cluster',
              subtitle: widget.ctx.name,
              onClose: _saving ? null : () => Navigator.of(context).pop(),
            ),
            Divider(height: 1, color: AppTheme.border),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 18, 24, 22),
                child: Form(
                  key: _formKey,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SectionLabel('Perlindungan'),
                      const SizedBox(height: 10),
                      _levelPicker(),
                      const SizedBox(height: 10),
                      _levelExplanation(),
                      if (!_confirmed) ...[
                        const SizedBox(height: 10),
                        _suggestionNotice(),
                      ],
                      const SizedBox(height: 24),
                      const SectionLabel('Koneksi'),
                      const SizedBox(height: 10),
                      _hostPicker(),
                      if (_sshHostId != null) ...[
                        const SizedBox(height: 14),
                        LabeledField(
                          fieldKey: const Key('cluster-settings.apiVia'),
                          label: 'Alamat API server lewat bastion (opsional)',
                          controller: _apiVia,
                          hint: 'mis. 10.0.0.5:6443',
                          validator: apiAddressError,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Isi bila bastion mencapai API server di alamat '
                          'lain. Kosong = ${_hostLabel(widget.ctx.cluster.server)} '
                          '(dari kubeconfig).',
                          style:
                              TextStyle(color: AppTheme.textMuted, fontSize: 11.5),
                        ),
                        if (_oldServer != null && _apiVia.text.isNotEmpty)
                          FieldWarning(
                            'Alamat ini dipilih untuk server lama '
                            '($_oldServer) dan diabaikan sampai Anda '
                            'menyimpan. Kosongkan bila tidak berlaku untuk '
                            'server baru.',
                          ),
                      ],
                      if (_pin != null || _pinRemoved) ...[
                        const SizedBox(height: 24),
                        const SectionLabel('Sertifikat API server'),
                        const SizedBox(height: 10),
                        _pinSection(),
                      ],
                      const SizedBox(height: 24),
                      const SectionLabel('Berkas kubeconfig'),
                      const SizedBox(height: 10),
                      _filesRow(),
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

  Widget _levelPicker() {
    Widget option(ProtectionLevel l) {
      final selected = _level == l;
      final c = l == ProtectionLevel.careful ? AppTheme.accent : protectionColor(l);
      return Expanded(
        child: InkWell(
          key: Key('cluster-settings.level.${l.name}'),
          onTap: () => setState(() {
            _level = l;
            _confirmed = true;
          }),
          borderRadius: BorderRadius.circular(AppTheme.rSm),
          child: AnimatedContainer(
            duration: AppTheme.fast,
            height: kFieldHeight,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: selected ? c.withValues(alpha: 0.15) : AppTheme.surfaceInput,
              borderRadius: BorderRadius.circular(AppTheme.rSm),
              border: Border.all(color: selected ? c : AppTheme.border),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(protectionIcon(l),
                    size: 15, color: selected ? c : AppTheme.textMuted),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    l.label,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: selected ? c : AppTheme.textMuted,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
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
        Text('Tingkat perlindungan', style: appFieldLabelStyle()),
        const SizedBox(height: 6),
        Row(
          children: [
            option(ProtectionLevel.readOnly),
            const SizedBox(width: 8),
            option(ProtectionLevel.careful),
            const SizedBox(width: 8),
            option(ProtectionLevel.production),
          ],
        ),
      ],
    );
  }

  Widget _levelExplanation() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(Icons.info_outline_rounded,
              size: 14, color: AppTheme.textFaint),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            protectionExplanation(_level),
            style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
          ),
        ),
      ],
    );
  }

  Widget _suggestionNotice() {
    final c = AppTheme.warning;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(AppTheme.rSm),
        border: Border.all(color: c.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(Icons.auto_awesome_outlined, size: 15, color: c),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _oldServer != null
                  ? 'Server konteks ini berubah dari $_oldServer ke '
                        '${_serverLabel(widget.ctx)} sejak tingkatnya '
                        'dipilih. Tinjau tingkat perlindungannya, lalu '
                        'simpan.'
                  : '${_level.label} disarankan karena nama atau alamat '
                        'cluster ini mirip produksi. Tinjau lalu konfirmasi.',
              style: TextStyle(color: AppTheme.textPrimary, fontSize: 12),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            key: const Key('cluster-settings.confirm'),
            onPressed: () => setState(() => _confirmed = true),
            child: const Text('Konfirmasi'),
          ),
        ],
      ),
    );
  }

  Widget _hostPicker() {
    final hostsAsync = ref.watch(hostsProvider);
    final hosts = hostsAsync.asData?.value ?? const <SshHost>[];
    final missing = _sshHostId != null &&
        hostsAsync.hasValue &&
        !hosts.any((h) => h.id == _sshHostId);
    final textStyle =
        (Theme.of(context).textTheme.bodyMedium ?? const TextStyle()).copyWith(
      color: AppTheme.textPrimary,
      fontSize: 14,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Host SSH perantara (bastion)', style: appFieldLabelStyle()),
        const SizedBox(height: 6),
        DropdownButtonFormField<String?>(
          key: const Key('cluster-settings.sshHost'),
          initialValue: _sshHostId,
          isExpanded: true,
          dropdownColor: AppTheme.surfaceHigh,
          icon: Icon(Icons.arrow_drop_down, color: AppTheme.textMuted),
          style: textStyle,
          decoration: appFieldDecoration(vertical: 12),
          items: [
            DropdownMenuItem<String?>(
              value: null,
              child: Text(
                'Langsung (tanpa bastion)',
                style: TextStyle(color: AppTheme.textMuted),
              ),
            ),
            for (final h in hosts)
              DropdownMenuItem<String?>(
                value: h.id,
                child: Text(
                  '${h.label}  ·  ${h.subtitle}',
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            if (_sshHostId != null && !hosts.any((h) => h.id == _sshHostId))
              DropdownMenuItem<String?>(
                value: _sshHostId,
                child: Text(
                  missing ? 'Host tidak ditemukan' : 'Memuat host…',
                  style: TextStyle(color: AppTheme.textMuted),
                ),
              ),
          ],
          onChanged: (v) => setState(() => _sshHostId = v),
        ),
        if (missing)
          const FieldWarning(
            'Host bastion yang tersimpan sudah dihapus. Pilih host lain atau '
            'koneksi langsung.',
          )
        else if (hostsAsync.hasValue && hosts.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'Simpan host SSH dulu untuk dipakai sebagai bastion.',
              style: TextStyle(color: AppTheme.textMuted, fontSize: 11.5),
            ),
          ),
      ],
    );
  }

  Widget _pinSection() {
    final pin = _pin;
    if (pin == null) {
      return Text(
        'Sematan dihapus. Sertifikat yang berlaku lebih dari 825 hari ditolak '
        'lagi sampai Anda mempercayainya kembali.',
        key: const Key('cluster-settings.pinRemoved'),
        style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Dipercayai walau berlaku lebih dari 825 hari. Sertifikat dengan '
          'sidik jari lain ditolak untuk sambungan HegiKetok sendiri; hapus '
          'sematan ini dulu bila server memakai sertifikat baru. kubectl di '
          'terminal kubectl memeriksa sertifikat hanya dengan CA di '
          'kubeconfig; bila sertifikatnya berganti, kubectl di tab ini '
          'dikunci.',
          style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
          decoration: BoxDecoration(
            color: AppTheme.surfaceInput,
            borderRadius: BorderRadius.circular(AppTheme.rSm),
            border: Border.all(color: AppTheme.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(Icons.verified_user_outlined,
                        size: 15, color: AppTheme.textFaint),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: SelectableText(
                      'SHA-256\n${fingerprintLines(pin)}',
                      style: TextStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 11,
                        fontFamily: 'Menlo',
                        height: 1.45,
                      ),
                    ),
                  ),
                ],
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  key: const Key('cluster-settings.removePin'),
                  onPressed: _removingPin || _saving ? null : _removePin,
                  style:
                      TextButton.styleFrom(foregroundColor: AppTheme.danger),
                  child: const Text('Hapus sematan'),
                ),
              ),
            ],
          ),
        ),
        if (_pinError != null) FieldWarning(_pinError!),
      ],
    );
  }

  Widget _filesRow() {
    final n = ref.read(clusterSettingsRepositoryProvider).extraKubeconfigFiles().length;
    return Row(
      children: [
        Icon(Icons.description_outlined, size: 15, color: AppTheme.textFaint),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            n == 0
                ? 'Hanya kubeconfig bawaan (~/.kube/config atau \$KUBECONFIG).'
                : 'Kubeconfig bawaan + $n berkas tambahan.',
            style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
          ),
        ),
        const SizedBox(width: 8),
        TextButton(
          onPressed: () async {
            await showKubeconfigFilesDialog(context);
            if (mounted) setState(() {});
          },
          child: const Text('Kelola…'),
        ),
      ],
    );
  }

  Widget _footer() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_saveError != null) ...[
            FieldWarning(_saveError!),
            const SizedBox(height: 10),
          ],
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: _saving ? null : () => Navigator.of(context).pop(),
                child: Text('Batal', style: TextStyle(color: AppTheme.textMuted)),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _saving ? null : _save,
                style: FilledButton.styleFrom(
                  backgroundColor: AppTheme.accent,
                  foregroundColor: AppTheme.onAccent,
                ),
                child: const Text('Simpan'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Server tanpa skema; port hanya bila bukan 443, path hanya bila ada
/// (pembeda cluster yang berbagi satu host, mis. Rancher).
String _serverLabel(KubeContext ctx) => kubeServerLabel(ctx.cluster.server);

String kubeServerLabel(Uri u) =>
    u.host.isEmpty ? u.toString() : '${_hostLabel(u)}${kubeServerPath(u)}';

String _hostLabel(Uri u) {
  final host = u.host.contains(':') ? '[${u.host}]' : u.host;
  return u.port == 443 || u.port == 0 ? host : '$host:${u.port}';
}

/// Nama berkas saja dari sebuah path.
String fileNameOf(String path) {
  final i = path.lastIndexOf('/');
  return i < 0 ? path : path.substring(i + 1);
}

/// Label berkas asal tiap konteks (kunci: [KubeContext.key]): nama berkas
/// saja, ditambah folder induk secukupnya bila ada konteks bernama sama dari
/// berkas yang nama berkasnya juga sama.
Map<String, String> contextFileLabels(List<KubeContext> contexts) {
  String tail(List<String> parts, int n) =>
      parts.sublist(parts.length - n).join('/');

  // Hanya konteks bernama sama yang perlu dibedakan.
  final byName = <String, Set<String>>{};
  for (final c in contexts) {
    (byName[c.name] ??= {}).add(c.sourcePath);
  }
  final labels = <(String, String), String>{};
  byName.forEach((name, paths) {
    var open = {for (final p in paths) p: p.split('/')};
    for (var n = 1; open.isNotEmpty; n++) {
      final groups = <String, List<String>>{};
      for (final e in open.entries) {
        final label = n >= e.value.length ? e.key : tail(e.value, n);
        (groups[label] ??= []).add(e.key);
      }
      final next = <String, List<String>>{};
      groups.forEach((label, same) {
        for (final p in same) {
          if (same.length == 1 || n >= open[p]!.length) {
            labels[(name, p)] = label;
          } else {
            next[p] = open[p]!;
          }
        }
      });
      open = next;
    }
  });
  return {for (final c in contexts) c.key: labels[(c.name, c.sourcePath)]!};
}

// ─────────────────────────── Berkas kubeconfig ───────────────────────────

/// Dialog kecil daftar berkas kubeconfig tambahan: tambah (pemilih berkas)
/// dan hapus. Perubahan langsung disimpan dan kubeconfig dibaca ulang.
Future<void> showKubeconfigFilesDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (_) => const _KubeconfigFilesDialog(),
  );
}

class _KubeconfigFilesDialog extends ConsumerStatefulWidget {
  const _KubeconfigFilesDialog();

  @override
  ConsumerState<_KubeconfigFilesDialog> createState() =>
      _KubeconfigFilesDialogState();
}

class _KubeconfigFilesDialogState
    extends ConsumerState<_KubeconfigFilesDialog> {
  bool _busy = false;
  String? _error;

  List<String> get _files =>
      ref.read(clusterSettingsRepositoryProvider).extraKubeconfigFiles();

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (e) {
      _error = 'Tidak bisa mengubah daftar berkas: $e';
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _add() => _run(() => pickAndAddKubeconfig(ref));

  Future<void> _remove(String path) => _run(() => ref
      .read(kubeconfigProvider.notifier)
      .setExtraFiles([for (final f in _files) if (f != path) f]));

  @override
  Widget build(BuildContext context) {
    final files = _files;
    final maxHeight = MediaQuery.sizeOf(context).height - 48;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 520, maxHeight: maxHeight),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DialogHeader(
              icon: Icons.description_outlined,
              title: 'Berkas kubeconfig',
              onClose: () => Navigator.of(context).pop(),
            ),
            Divider(height: 1, color: AppTheme.border),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 16, 24, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Selalu dibaca: ~/.kube/config, atau berkas-berkas di '
                      '\$KUBECONFIG (dari shell login) bila variabel itu '
                      'diset. Berkas di bawah ini dibaca sebagai tambahan. '
                      'HegiKetok tidak pernah mengubah berkas kubeconfig.',
                      style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Folder tersembunyi seperti ~/.kube tidak terlihat di '
                      'pemilih berkas — tekan ⌘⇧. untuk menampilkannya.',
                      style: TextStyle(color: AppTheme.textFaint, fontSize: 11.5),
                    ),
                    const SizedBox(height: 16),
                    const SectionLabel('Berkas tambahan'),
                    const SizedBox(height: 8),
                    if (files.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Text(
                          'Belum ada berkas tambahan.',
                          style:
                              TextStyle(color: AppTheme.textFaint, fontSize: 12.5),
                        ),
                      ),
                    for (final f in files) _fileRow(f),
                    const SizedBox(height: 10),
                    OutlinedButton.icon(
                      onPressed: _busy ? null : _add,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppTheme.textPrimary,
                        side: BorderSide(color: AppTheme.borderStrong),
                      ),
                      icon: const Icon(Icons.add_rounded, size: 16),
                      label: const Text('Tambah berkas…'),
                    ),
                    if (_error != null) FieldWarning(_error!),
                  ],
                ),
              ),
            ),
            Divider(height: 1, color: AppTheme.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  FilledButton(
                    onPressed: () => Navigator.of(context).pop(),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppTheme.accent,
                      foregroundColor: AppTheme.onAccent,
                    ),
                    child: const Text('Selesai'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _fileRow(String path) {
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
      decoration: BoxDecoration(
        color: AppTheme.surfaceInput,
        borderRadius: BorderRadius.circular(AppTheme.rSm),
        border: Border.all(color: AppTheme.border),
      ),
      child: Row(
        children: [
          Icon(Icons.description_outlined, size: 15, color: AppTheme.textFaint),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  fileNameOf(path),
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  path,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: AppTheme.textFaint, fontSize: 11),
                ),
              ],
            ),
          ),
          GhostIconButton(
            icon: Icons.close_rounded,
            size: 16,
            tooltip: 'Hapus dari daftar',
            onTap: _busy ? null : () => _remove(path),
          ),
        ],
      ),
    );
  }
}
