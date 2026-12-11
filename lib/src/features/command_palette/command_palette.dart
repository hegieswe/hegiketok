import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/host_providers.dart';
import '../../models/ssh_host.dart';
import '../../session/link_state.dart';
import '../../theme/app_theme.dart';
import '../../util/search.dart';
import '../hosts/host_sidebar.dart' show hostOsColor, hostOsIcon;
import '../hosts/host_status_badge.dart';

/// Satu aksi statis di command palette (mis. "Terminal Lokal").
class PaletteCommand {
  const PaletteCommand({
    required this.icon,
    required this.label,
    required this.run,
    this.shortcut,
    this.keywords = '',
  });

  final IconData icon;
  final String label;
  final VoidCallback run;

  /// Petunjuk pintasan di sisi kanan baris (mis. `⌘T`).
  final String? shortcut;

  /// Kata tambahan yang ikut dicocokkan saat mencari (sinonim).
  final String keywords;
}

/// Aturan pencocokan palet (lihat [matchesAllTokens]).
bool paletteMatches(String haystack, String query) =>
    matchesAllTokens(haystack, query);

/// Tampilkan command palette (⌘K): cari host untuk connect + aksi cepat.
///
/// Sepenuhnya bisa dipakai dari keyboard: ketik untuk menyaring, ↑/↓ memilih,
/// Enter menjalankan, Esc menutup.
Future<void> showCommandPalette(
  BuildContext context, {
  required void Function(SshHost host) onConnectHost,
  required List<PaletteCommand> commands,
  Map<String, HostLink> hostLinks = const {},
}) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.45),
    builder: (_) => _CommandPalette(
      onConnectHost: onConnectHost,
      commands: commands,
      hostLinks: hostLinks,
    ),
  );
}

/// Satu baris yang bisa dipilih: host ATAU perintah.
class _Entry {
  const _Entry.host(SshHost this.host) : command = null;
  const _Entry.command(PaletteCommand this.command) : host = null;

  final SshHost? host;
  final PaletteCommand? command;
}

class _CommandPalette extends ConsumerStatefulWidget {
  const _CommandPalette({
    required this.onConnectHost,
    required this.commands,
    required this.hostLinks,
  });

  final void Function(SshHost host) onConnectHost;
  final List<PaletteCommand> commands;
  final Map<String, HostLink> hostLinks;

  @override
  ConsumerState<_CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends ConsumerState<_CommandPalette> {
  final _ctrl = TextEditingController();
  final _scroll = ScrollController();

  /// Menempel pada baris terpilih supaya bisa digulir agar terlihat.
  final _selectedKey = GlobalKey();

  String _q = '';
  int _selected = 0;

  @override
  void dispose() {
    _ctrl.dispose();
    _scroll.dispose();
    super.dispose();
  }

  List<_Entry> _entries(List<SshHost> hosts) {
    final q = _q.trim();
    return [
      for (final h in hosts)
        if (paletteMatches(
          '${h.label} ${h.host} ${h.username} ${h.tags.join(' ')}',
          q,
        ))
          _Entry.host(h),
      for (final c in widget.commands)
        if (paletteMatches('${c.label} ${c.keywords}', q)) _Entry.command(c),
    ];
  }

  void _run(_Entry entry) {
    Navigator.of(context).pop();
    final host = entry.host;
    if (host != null) {
      widget.onConnectHost(host);
    } else {
      entry.command!.run();
    }
  }

  /// Geser pilihan (melingkar) lalu gulir agar baris terpilih terlihat.
  void _move(int delta, int count) {
    if (count == 0) return;
    final previous = _selected;
    setState(() => _selected = (_selected + delta) % count);
    final forward = _selected > previous;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_selected == 0 && _scroll.hasClients) {
        // Baris pertama: gulir sampai puncak supaya judul bagian ikut tampil.
        _scroll.jumpTo(0);
        return;
      }
      final ctx = _selectedKey.currentContext;
      if (ctx == null) return;
      Scrollable.ensureVisible(
        ctx,
        alignmentPolicy: forward
            ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
            : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final hosts = ref.watch(hostsProvider).asData?.value ?? const <SshHost>[];
    final entries = _entries(hosts);
    final count = entries.length;
    final selected = count == 0 ? -1 : _selected.clamp(0, count - 1);
    final hostCount = entries.where((e) => e.host != null).length;

    return Align(
      alignment: const Alignment(0, -0.45),
      child: Material(
        color: Colors.transparent,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 580, maxHeight: 480),
          child: Container(
            decoration: BoxDecoration(
              color: AppTheme.surfaceHigh,
              borderRadius: BorderRadius.circular(AppTheme.rLg),
              border: Border.all(color: AppTheme.border),
              boxShadow: AppTheme.softShadow(AppTheme.current),
            ),
            clipBehavior: Clip.antiAlias,
            // Panah ditangkap di sini — sebelum kolom teks memakainya untuk
            // memindahkan kursor.
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                    _move(1, count),
                const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                    _move(-1, count),
                const SingleActivator(
                  LogicalKeyboardKey.keyN,
                  control: true,
                ): () =>
                    _move(1, count),
                const SingleActivator(
                  LogicalKeyboardKey.keyP,
                  control: true,
                ): () =>
                    _move(-1, count),
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _searchRow(
                    onSubmit: () {
                      if (selected >= 0) _run(entries[selected]);
                    },
                  ),
                  Divider(height: 1, color: AppTheme.border),
                  Flexible(
                    child: count == 0
                        ? _empty()
                        : SingleChildScrollView(
                            controller: _scroll,
                            padding: const EdgeInsets.symmetric(vertical: 6),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (var i = 0; i < count; i++) ...[
                                  if (i == 0 && hostCount > 0)
                                    _sectionLabel('HOST'),
                                  if (i == hostCount) _sectionLabel('AKSI'),
                                  _row(entries[i], i, i == selected),
                                ],
                              ],
                            ),
                          ),
                  ),
                  Divider(height: 1, color: AppTheme.border),
                  _footer(count),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _searchRow({required VoidCallback onSubmit}) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 14, 10),
      child: Row(
        children: [
          Icon(Icons.search_rounded, size: 18, color: AppTheme.textMuted),
          const SizedBox(width: 10),
          Expanded(
            child: TextField(
              key: const Key('palette.search'),
              controller: _ctrl,
              autofocus: true,
              style: TextStyle(color: AppTheme.textPrimary, fontSize: 15),
              decoration: InputDecoration(
                border: InputBorder.none,
                isDense: true,
                hintText: 'Cari host atau perintah…',
                hintStyle: TextStyle(color: AppTheme.textFaint, fontSize: 15),
              ),
              onChanged: (v) => setState(() {
                _q = v;
                _selected = 0;
                if (_scroll.hasClients) _scroll.jumpTo(0);
              }),
              onSubmitted: (_) => onSubmit(),
            ),
          ),
          const _Kbd('esc'),
        ],
      ),
    );
  }

  Widget _empty() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.search_off_rounded, size: 26, color: AppTheme.textFaint),
        const SizedBox(height: 10),
        Text(
          'Tidak ada hasil untuk "${_q.trim()}"',
          textAlign: TextAlign.center,
          style: TextStyle(color: AppTheme.textMuted, fontSize: 13),
        ),
      ],
    ),
  );

  Widget _footer(int count) {
    Widget hint(String key, String label) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _Kbd(key),
        const SizedBox(width: 6),
        Text(label, style: TextStyle(color: AppTheme.textFaint, fontSize: 11)),
      ],
    );
    return Container(
      color: AppTheme.surface,
      padding: const EdgeInsets.fromLTRB(14, 7, 14, 7),
      child: Row(
        children: [
          hint('↑↓', 'pilih'),
          const SizedBox(width: 14),
          hint('⏎', 'buka'),
          const Spacer(),
          Text(
            count == 0 ? '' : '$count hasil',
            style: TextStyle(color: AppTheme.textFaint, fontSize: 11),
          ),
        ],
      ),
    );
  }

  Widget _sectionLabel(String t) => Padding(
    padding: const EdgeInsets.fromLTRB(18, 8, 16, 4),
    child: Text(
      t,
      style: TextStyle(
        color: AppTheme.textFaint,
        fontSize: 10.5,
        fontWeight: FontWeight.w700,
        letterSpacing: 0.6,
      ),
    ),
  );

  Widget _row(_Entry entry, int index, bool selected) {
    final host = entry.host;
    final command = entry.command;
    return Padding(
      key: selected ? _selectedKey : null,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      child: MouseRegion(
        // onHover (bukan onEnter): pilihan hanya ikut bila mouse BENAR-BENAR
        // digerakkan, tidak saat daftar bergulir di bawah kursor yang diam.
        onHover: (_) {
          if (_selected != index) setState(() => _selected = index);
        },
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _run(entry),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: selected ? AppTheme.accentSoft : Colors.transparent,
              borderRadius: BorderRadius.circular(AppTheme.rSm),
            ),
            child: Row(
              children: [
                if (host != null)
                  _hostIcon(host)
                else
                  SizedBox(
                    width: 28,
                    height: 28,
                    child: Icon(
                      command!.icon,
                      size: 17,
                      color: selected ? AppTheme.accent : AppTheme.textMuted,
                    ),
                  ),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        host?.label ?? command!.label,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppTheme.textPrimary,
                          fontSize: 13.5,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                        ),
                      ),
                      if (host != null)
                        Text(
                          host.subtitle,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: AppTheme.textMuted,
                            fontSize: 11.5,
                          ),
                        ),
                    ],
                  ),
                ),
                if (host != null && selected) ...[
                  const SizedBox(width: 8),
                  Text(
                    'Sambungkan',
                    style: TextStyle(color: AppTheme.textFaint, fontSize: 11),
                  ),
                  const SizedBox(width: 6),
                  const _Kbd('⏎'),
                ] else if (command?.shortcut != null) ...[
                  const SizedBox(width: 8),
                  _Kbd(command!.shortcut!),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Ikon OS berwarna + lencana status koneksi (sama seperti di sidebar).
  Widget _hostIcon(SshHost host) {
    final color = hostOsColor(host);
    return SizedBox(
      width: 28,
      height: 28,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(7),
            ),
            child: Icon(hostOsIcon(host), size: 15, color: color),
          ),
          Positioned(
            right: -3,
            bottom: -3,
            child: HostStatusBadge(
              status: widget.hostLinks[host.id] ?? HostLink.idle,
              size: 9,
            ),
          ),
        ],
      ),
    );
  }
}

/// "Tombol keyboard" kecil untuk petunjuk pintasan.
class _Kbd extends StatelessWidget {
  const _Kbd(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: AppTheme.surfaceInput,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: AppTheme.border),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: AppTheme.textMuted,
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          height: 1.25,
        ),
      ),
    );
  }
}
