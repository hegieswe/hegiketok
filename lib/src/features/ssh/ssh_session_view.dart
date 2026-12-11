import 'package:material_ui/material_ui.dart';

import '../../ssh/handshake_stepper.dart';
import '../../ssh/port_forward.dart';
import '../../ssh/ssh_errors.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import '../snippets/snippets_dialog.dart';
import '../terminal/session_view.dart';
import '../workspace/pane_scope.dart';
import 'port_forward_dialog.dart';
import 'ssh_terminal_session.dart';

/// Tampilan sesi SSH: bar sesi (identitas, status, aksi) + panel handshake
/// (sebelum terhubung) + banner kegagalan + bar port-forward + terminal.
class SshSessionView extends StatelessWidget {
  const SshSessionView({super.key, required this.session});

  final SshTerminalSession session;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        _SessionBar(session: session),
        // Panel handshake: tampil sampai koneksi selesai. Saat gagal, pesan
        // galatnya disampaikan banner di bawah — jadi tidak diulang di sini.
        ListenableBuilder(
          listenable: Listenable.merge([session.progress, session.failure]),
          builder: (context, _) {
            if (session.progress.finished) return const SizedBox.shrink();
            if (session.progress.steps.isEmpty) return const SizedBox.shrink();
            return Container(
              width: double.infinity,
              decoration: BoxDecoration(
                color: AppTheme.surface,
                border: Border(bottom: BorderSide(color: AppTheme.border)),
              ),
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
              child: HandshakeStepper(
                progress: session.progress,
                showFailureDetail: session.failure.value == null,
              ),
            );
          },
        ),
        ValueListenableBuilder<SshFailure?>(
          valueListenable: session.failure,
          builder: (context, failure, _) => failure == null
              ? const SizedBox.shrink()
              : ConnectionFailureBanner(
                  failure: failure,
                  onRetry: session.retry,
                  onEditHost: session.onEditHost,
                ),
        ),
        _ForwardBar(session: session),
        Expanded(child: SessionView(session.terminal)),
      ],
    );
  }
}

/// Alamat ringkas sebuah sesi: `user@host`, port hanya bila bukan 22.
String sessionAddress(SshTerminalSession session) {
  final c = session.credentials;
  final host = c.port == 22 ? c.host : '${c.host}:${c.port}';
  return c.username.isEmpty ? host : '${c.username}@$host';
}

/// Bar tipis di atas terminal SSH. Kiri: status + ke mana kita tersambung
/// (termasuk lewat bastion/tmux bila ada). Kanan: aksi sesi, dan — bila sesi
/// ini adalah panel split — kontrol panel.
class _SessionBar extends StatelessWidget {
  const _SessionBar({required this.session});

  final SshTerminalSession session;

  @override
  Widget build(BuildContext context) {
    final c = session.credentials;
    return Container(
      height: 36,
      decoration: BoxDecoration(
        color: AppTheme.surface,
        border: Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      padding: const EdgeInsets.only(left: 12, right: 6),
      child: LayoutBuilder(
        builder: (context, box) {
          // Panel sempit (mis. split): aksi jadi ikon saja, lencana disembunyikan.
          final compact = box.maxWidth < 600;
          return Row(
            children: [
              // Kelompok kiri mengambil seluruh ruang sisa, sehingga aksi di
              // kanan selalu menempel ke tepi dan alamat terpotong paling
              // akhir.
              Expanded(
                child: Row(
                  children: [
                    ListenableBuilder(
                      listenable: Listenable.merge([
                        session.connected,
                        session.failure,
                      ]),
                      builder: (context, _) => _StatusChip(
                        state: session.connected.value
                            ? _BarState.connected
                            : (session.failure.value != null
                                  ? _BarState.failed
                                  : _BarState.connecting),
                        showLabel: box.maxWidth >= 420,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Tooltip(
                        message: sessionAddress(session),
                        waitDuration: const Duration(milliseconds: 600),
                        child: Text(
                          sessionAddress(session),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: AppTheme.textMuted,
                            fontSize: 12,
                            fontFamily: 'Menlo',
                          ),
                        ),
                      ),
                    ),
                    if (!compact) ...[
                      if (c.jumpHosts.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        Tooltip(
                          message:
                              'Lewat bastion: '
                              '${c.jumpHosts.map((j) => j.host).join(' → ')}',
                          child: const Tag('bastion', icon: Icons.alt_route),
                        ),
                      ],
                      if (session.persistent) ...[
                        const SizedBox(width: 6),
                        const Tooltip(
                          message:
                              'Sesi persisten: program tetap hidup di server '
                              'saat koneksi putus',
                          child: Tag('tmux', icon: Icons.auto_mode_rounded),
                        ),
                      ],
                      if (c.forwardAgent) ...[
                        const SizedBox(width: 6),
                        const Tooltip(
                          message: 'Agent forwarding aktif untuk sesi ini',
                          child: Tag('agent', icon: Icons.forward_rounded),
                        ),
                      ],
                    ],
                  ],
                ),
              ),
              if (compact) ...[
                GhostIconButton(
                  icon: Icons.swap_horiz_rounded,
                  size: 16,
                  tooltip: 'Port Forward',
                  onTap: () => showPortForwardDialog(context, session.forwards),
                ),
                GhostIconButton(
                  icon: Icons.code_rounded,
                  size: 16,
                  tooltip: 'Snippets',
                  onTap: () => _openSnippets(context),
                ),
              ] else ...[
                ToolButton(
                  icon: Icons.swap_horiz_rounded,
                  label: 'Port Forward',
                  onTap: () => showPortForwardDialog(context, session.forwards),
                ),
                ToolButton(
                  icon: Icons.code_rounded,
                  label: 'Snippets',
                  onTap: () => _openSnippets(context),
                ),
              ],
              const PaneControls(),
            ],
          );
        },
      ),
    );
  }

  void _openSnippets(BuildContext context) => showSnippetsDialog(
    context,
    onType: (cmd) => session.sendCommand(cmd, run: false),
    onRun: (cmd) => session.sendCommand(cmd, run: true),
  );
}

enum _BarState { connecting, connected, failed }

/// Titik + label status koneksi sesi.
class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.state, this.showLabel = true});

  final _BarState state;
  final bool showLabel;

  @override
  Widget build(BuildContext context) {
    final (color, label) = switch (state) {
      _BarState.connected => (AppTheme.success, 'Tersambung'),
      _BarState.connecting => (AppTheme.warning, 'Menyambung…'),
      _BarState.failed => (AppTheme.danger, 'Tidak tersambung'),
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        StatusDot(color, size: 8),
        if (showLabel) ...[
          const SizedBox(width: 7),
          Text(
            label,
            style: TextStyle(
              color: AppTheme.textPrimary,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ],
    );
  }
}

class _ForwardBar extends StatelessWidget {
  const _ForwardBar({required this.session});

  final SshTerminalSession session;

  @override
  Widget build(BuildContext context) {
    final mgr = session.forwards;
    return ValueListenableBuilder<List<PortSuggestion>>(
      valueListenable: session.suggestions,
      builder: (context, suggestions, _) {
        return ListenableBuilder(
          listenable: mgr ?? _NullListenable(),
          builder: (context, child) {
            final actives = mgr?.forwards ?? const <ActiveForward>[];
            if (suggestions.isEmpty && actives.isEmpty) {
              return const SizedBox.shrink();
            }
            return Container(
              width: double.infinity,
              decoration: BoxDecoration(
                color: AppTheme.surface,
                border: Border(bottom: BorderSide(color: AppTheme.border)),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final s in suggestions)
                    _SuggestionRow(session: session, suggestion: s),
                  if (actives.isNotEmpty)
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final f in actives)
                          _ActiveChip(session: session, forward: f),
                      ],
                    ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

class _SuggestionRow extends StatelessWidget {
  const _SuggestionRow({required this.session, required this.suggestion});

  final SshTerminalSession session;
  final PortSuggestion suggestion;

  Future<void> _accept(BuildContext context) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final err = await session.acceptSuggestion(suggestion);
    if (err != null) {
      messenger?.showSnackBar(SnackBar(content: Text(err)));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          Icon(Icons.bolt_rounded, size: 16, color: AppTheme.accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Server terdeteksi di port ${suggestion.port} — teruskan ke localhost?',
              style: TextStyle(color: AppTheme.textPrimary, fontSize: 12.5),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 8),
          ToolButton(
            icon: Icons.swap_horiz_rounded,
            label: 'Forward',
            color: AppTheme.accent,
            onTap: () => _accept(context),
          ),
          GhostIconButton(
            icon: Icons.close_rounded,
            size: 15,
            tooltip: 'Abaikan',
            onTap: () => session.dismissSuggestion(suggestion),
          ),
        ],
      ),
    );
  }
}

class _ActiveChip extends StatelessWidget {
  const _ActiveChip({required this.session, required this.forward});

  final SshTerminalSession session;
  final ActiveForward forward;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 5, 4, 5),
      decoration: BoxDecoration(
        color: AppTheme.success.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppTheme.rPill),
        border: Border.all(color: AppTheme.success.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.swap_horiz_rounded, size: 14, color: AppTheme.success),
          const SizedBox(width: 6),
          Text(
            forward.label,
            style: TextStyle(color: AppTheme.textPrimary, fontSize: 12),
          ),
          if (forward.connections > 0) ...[
            const SizedBox(width: 6),
            Text(
              '(${forward.connections})',
              style: TextStyle(color: AppTheme.textMuted, fontSize: 11),
            ),
          ],
          IconButton(
            icon: Icon(
              Icons.stop_circle_outlined,
              size: 15,
              color: AppTheme.textMuted,
            ),
            tooltip: 'Hentikan forward',
            padding: const EdgeInsets.only(left: 4),
            constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
            onPressed: () => session.forwards?.stop(forward),
          ),
        ],
      ),
    );
  }
}

/// Listenable kosong untuk placeholder saat manajer forward belum siap.
class _NullListenable extends ChangeNotifier {}

/// Banner saat koneksi pertama gagal: saran perbaikan + aksi langsung, supaya
/// pengguna tidak perlu menebak dari pesan teknis.
class ConnectionFailureBanner extends StatelessWidget {
  const ConnectionFailureBanner({
    super.key,
    required this.failure,
    required this.onRetry,
    this.onEditHost,
  });

  final SshFailure failure;
  final VoidCallback onRetry;

  /// null = sesi bukan dari host tersimpan → tombol "Edit host" disembunyikan.
  final VoidCallback? onEditHost;

  @override
  Widget build(BuildContext context) {
    final showEdit = onEditHost != null && failure.fixableByEditingHost;
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: AppTheme.danger.withValues(alpha: 0.10),
        border: Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
      child: Row(
        children: [
          Icon(Icons.error_outline_rounded, size: 17, color: AppTheme.danger),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  failure.message,
                  style: TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (failure.hint != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    failure.hint!,
                    style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 10),
          if (showEdit)
            ToolButton(
              icon: Icons.edit_outlined,
              label: 'Edit host',
              color: AppTheme.accent,
              onTap: onEditHost!,
            ),
          ToolButton(
            icon: Icons.refresh_rounded,
            label: 'Coba lagi',
            onTap: onRetry,
          ),
        ],
      ),
    );
  }
}
