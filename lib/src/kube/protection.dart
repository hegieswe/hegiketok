import 'kubeconfig.dart';

/// Tingkat perlindungan per cluster (spec 7.2).
enum ProtectionLevel { readOnly, careful, production }

extension ProtectionLevelLabel on ProtectionLevel {
  String get label => switch (this) {
        ProtectionLevel.readOnly => 'Hanya-baca',
        ProtectionLevel.careful => 'Hati-hati',
        ProtectionLevel.production => 'Produksi',
      };
}

/// Urutan keketatan: Hanya-baca > Produksi > Hati-hati. Produksi masih
/// mengizinkan perubahan (setelah mengetik nama), Hanya-baca tidak sama
/// sekali. Eksplisit — jangan bergantung pada urutan enum.
int protectionStrictness(ProtectionLevel l) => switch (l) {
      ProtectionLevel.careful => 0,
      ProtectionLevel.production => 1,
      ProtectionLevel.readOnly => 2,
    };

ProtectionLevel stricterProtection(ProtectionLevel a, ProtectionLevel b) =>
    protectionStrictness(a) >= protectionStrictness(b) ? a : b;

/// Aksi yang dijaga gerbang perlindungan.
enum KubeAction {
  viewLogs,
  portForward,
  shell,
  kubectlTerminal,
  mutate,
  destructive,
}

sealed class AccessDecision {
  const AccessDecision();
}

/// Boleh langsung.
class Allowed extends AccessDecision {
  const Allowed();
}

/// Perlu konfirmasi satu klik; [message] ditampilkan di dialog.
class NeedsClick extends AccessDecision {
  const NeedsClick({required this.message, this.strict = false});
  final String message;

  /// Konfirmasi tegas (spec 7.2): aksi destruktif di Hati-hati. Dialognya
  /// menyebut aksinya di tombol merah, dan Enter tidak mengonfirmasi.
  final bool strict;
}

/// Pengguna harus mengetik [expected] persis: tanpa merapikan spasi, huruf
/// besar dan kecil dibedakan.
class NeedsTypedName extends AccessDecision {
  const NeedsTypedName({required this.expected});
  final String expected;
}

/// Jawaban pengguna atas dialog izin (`confirm` di `KubeAccess.request`).
/// null = batal.
sealed class Confirmation {
  const Confirmation();
}

/// Pengguna menekan tombol konfirmasi.
class Clicked extends Confirmation {
  const Clicked();
}

/// Pengguna mengetik [text] untuk [NeedsTypedName]; dicocokkan persis.
class TypedName extends Confirmation {
  const TypedName(this.text);
  final String text;
}

/// Ditolak; [reason] ditampilkan sebagai alasan tombol nonaktif.
class Denied extends AccessDecision {
  const Denied({required this.reason});
  final String reason;
}

String _blocked(KubeAction a) => switch (a) {
      KubeAction.shell => 'shell ke container',
      KubeAction.kubectlTerminal => 'terminal kubectl',
      KubeAction.mutate => 'aksi pengubah',
      KubeAction.destructive => 'aksi destruktif',
      KubeAction.viewLogs => 'log',
      KubeAction.portForward => 'port-forward',
    };

const _productionForward =
    NeedsClick(message: 'Ini cluster Produksi. Buka port-forward?');

/// Keputusan akses sesuai tabel spec 7.2. [globalReadOnly] hanya memperketat:
/// yang ditolak tingkat Hanya-baca ikut ditolak, dan port-forward di cluster
/// Produksi tetap butuh konfirmasinya. Aksi yang butuh ketik nama tanpa [targetName]
/// ditolak (tidak pernah diizinkan secara bawaan).
AccessDecision decideAccess(
  ProtectionLevel level,
  KubeAction action, {
  required bool globalReadOnly,
  String? targetName,
}) {
  if (globalReadOnly || level == ProtectionLevel.readOnly) {
    switch (action) {
      case KubeAction.viewLogs:
        return const Allowed();
      case KubeAction.portForward:
        return level == ProtectionLevel.production
            ? _productionForward
            : const Allowed();
      case KubeAction.shell:
      case KubeAction.kubectlTerminal:
      case KubeAction.mutate:
      case KubeAction.destructive:
        final who = globalReadOnly
            ? 'Mode hanya-baca global aktif'
            : 'Cluster ini ${ProtectionLevel.readOnly.label}';
        return Denied(reason: '$who: ${_blocked(action)} dinonaktifkan.');
    }
  }
  if (level == ProtectionLevel.careful) {
    switch (action) {
      case KubeAction.viewLogs:
      case KubeAction.portForward:
      case KubeAction.shell:
      case KubeAction.kubectlTerminal:
        return const Allowed();
      case KubeAction.mutate:
        return const NeedsClick(message: 'Terapkan perubahan ini ke cluster?');
      case KubeAction.destructive:
        return const NeedsClick(
            strict: true,
            message: 'Tindakan ini menghapus atau menghentikan workload dan '
                'tidak bisa dibatalkan. Yakin ingin melanjutkan?');
    }
  }
  switch (action) {
    case KubeAction.viewLogs:
      return const Allowed();
    case KubeAction.portForward:
      return _productionForward;
    case KubeAction.shell:
      return const NeedsClick(
          message: 'Ini cluster Produksi. Buka shell ke container?');
    case KubeAction.kubectlTerminal:
      return const NeedsClick(
          message: 'Ini cluster Produksi. Buka terminal kubectl?');
    case KubeAction.mutate:
    case KubeAction.destructive:
      if (targetName == null || targetName.isEmpty) {
        return Denied(
            reason: 'Cluster ini ${ProtectionLevel.production.label}: '
                '${_blocked(action)} butuh nama resource, tetapi tidak ada '
                'target yang jelas, jadi dinonaktifkan.');
      }
      return NeedsTypedName(expected: targetName);
  }
}

const _prodKeywords = {'prod', 'prd', 'production', 'live'};
final _separators = RegExp(r'[-_./:\s]+');

bool _hasKeyword(String s) => s
    .toLowerCase()
    .split(_separators)
    .any(_prodKeywords.contains);

/// Nama/server konteks terlihat seperti cluster produksi? Dicocokkan per
/// segmen supaya `productivity` tidak cocok.
bool looksLikeProduction(KubeContext ctx) =>
    _hasKeyword(ctx.name) ||
    _hasKeyword(ctx.cluster.name) ||
    _hasKeyword(ctx.cluster.server.host);
