// Panel kanan tampilan log: container yang dibaca, lalu setiap pod dengan
// keadaan dan alasannya, yang bisa disembunyikan.
import 'package:material_ui/material_ui.dart';

import '../../kube/log_session.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import 'log_dock_item.dart';
import 'log_list.dart';

String _stateLabel(LogSourceState s) => switch (s) {
  LogSourceState.connecting => 'menyambung',
  LogSourceState.waiting => 'menunggu',
  LogSourceState.streaming => 'langsung',
  LogSourceState.reconnecting => 'menyambung lagi',
  LogSourceState.paused => 'dijeda',
  LogSourceState.ended => 'selesai',
  LogSourceState.failed => 'gagal',
};

/// Warna teks keadaan [s], terbaca (>= 4,5) di atas panel.
Color logStateColor(LogSourceState s, Palette p) =>
    readableColor(switch (s) {
      LogSourceState.streaming => p.success,
      LogSourceState.waiting || LogSourceState.reconnecting => p.warning,
      LogSourceState.failed => p.danger,
      _ => p.textMuted,
    }, [p.surface], p);

class LogSourcesPanel extends StatelessWidget {
  const LogSourcesPanel({super.key, required this.item});

  final LogDockItem item;

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    return Container(
      key: const Key('kube.log.panel'),
      decoration: BoxDecoration(
        color: AppTheme.surface,
        border: Border(left: BorderSide(color: AppTheme.border)),
      ),
      child: ListenableBuilder(
        listenable: Listenable.merge([item, item.sources, item.meta]),
        builder: (context, _) {
          final infos = item.sources.value;
          final names = item.log.containerNames.toList()..sort();
          final read = item.settings.containers;
          final omitted = item.meta.value.omitted;
          final head = [
            if (names.length > 1) ...[
              _label('Container yang dibaca'),
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
                child: Wrap(
                  spacing: 5,
                  runSpacing: 5,
                  children: [
                    for (final n in names)
                      FilterTab(
                        key: Key('kube.log.container.$n'),
                        label: n,
                        active: read?.contains(n) ?? true,
                        onTap: () => item.toggleContainer(n),
                      ),
                  ],
                ),
              ),
            ],
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Row(
                children: [
                  Expanded(child: _label('Sumber')),
                  if (item.anyHidden)
                    _Link(
                      key: const Key('kube.log.showAll'),
                      label: 'Tampilkan semua',
                      onTap: item.showAllSources,
                    ),
                ],
              ),
            ),
          ];
          return ListView.builder(
            padding: const EdgeInsets.only(bottom: 10),
            itemCount: head.length + infos.length + (omitted > 0 ? 1 : 0),
            itemBuilder: (_, i) {
              if (i < head.length) return head[i];
              final at = i - head.length;
              if (at < infos.length) {
                return _SourceTile(
                  item: item,
                  info: infos[at],
                  kindShown: names.length > 1,
                );
              }
              return Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                child: Text(
                  '${logCount(omitted)} sumber lain tidak ditampilkan. Paling '
                  'banyak $kMaxLogSources container dibaca sekaligus; yang '
                  'masih berjalan dan terbaru didahulukan.',
                  style: TextStyle(color: AppTheme.textMuted, fontSize: 11.5),
                ),
              );
            },
          );
        },
      ),
    );
  }

  Widget _label(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 10, 8, 6),
    child: SectionLabel(text),
  );
}

class _SourceTile extends StatelessWidget {
  const _SourceTile({
    required this.item,
    required this.info,
    required this.kindShown,
  });

  final LogDockItem item;
  final LogSourceInfo info;
  final bool kindShown;

  @override
  Widget build(BuildContext context) {
    final s = info.source;
    final hidden = item.isHidden(s);
    final reason = info.reason;
    final name = LogDockItem.nameOf(s);
    final kind = switch (s.kind) {
      LogContainerKind.init => ' (init)',
      LogContainerKind.ephemeral => ' (debug)',
      LogContainerKind.main => '',
    };
    final tile = InkWell(
      key: Key('kube.log.source.$name'),
      canRequestFocus: false,
      onTap: () => item.toggleSource(s),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 5, 6, 5),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(
                hidden
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined,
                size: 14,
                color: hidden
                    ? AppTheme.textFaint
                    : logSourceColor(s.colorIndex, AppTheme.current),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    s.pod,
                    style: TextStyle(
                      color: hidden ? AppTheme.textFaint : AppTheme.textPrimary,
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  Text.rich(
                    TextSpan(
                      children: [
                        if (kindShown) TextSpan(text: '${s.container}$kind · '),
                        TextSpan(
                          text: _stateLabel(info.state),
                          style: TextStyle(color: logStateColor(info.state, AppTheme.current)),
                        ),
                      ],
                    ),
                    style: TextStyle(color: AppTheme.textMuted, fontSize: 11.5),
                  ),
                  if (reason != null && reason.isNotEmpty)
                    Text(
                      reason,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: AppTheme.textMuted,
                        fontSize: 11.5,
                      ),
                    ),
                ],
              ),
            ),
            _Link(
              key: Key('kube.log.only.$name'),
              label: 'Hanya ini',
              onTap: () => item.showOnly(s),
            ),
          ],
        ),
      ),
    );
    return Material(
      color: Colors.transparent,
      child: reason == null || reason.isEmpty
          ? tile
          : Tooltip(message: reason, child: tile),
    );
  }
}

class _Link extends StatelessWidget {
  const _Link({super.key, required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.transparent,
    child: InkWell(
      canRequestFocus: false,
      borderRadius: BorderRadius.circular(5),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        child: Text(
          label,
          style: TextStyle(color: AppTheme.accent, fontSize: 11.5),
        ),
      ),
    ),
  );
}
