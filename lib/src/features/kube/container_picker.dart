// Container sebuah pod yang bisa dibuka shell-nya, dan pemilihnya.
import 'package:material_ui/material_ui.dart';

import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import 'pod_permission.dart' show metaOf;

class PodContainer {
  const PodContainer({
    required this.name,
    required this.image,
    required this.init,
    required this.running,
    required this.state,
  });

  final String name;
  final String image;
  final bool init;
  final bool running;

  /// Alasan tidak berjalan, mis. `CrashLoopBackOff`; '' bila berjalan.
  final String state;
}

/// Container biasa, lalu container init, menurut urutan di spec [pod].
List<PodContainer> podContainers(Map<String, dynamic> pod) {
  Map<Object?, Object?> map(Object? v) => v is Map ? v : const {};
  List<Object?> list(Object? v) => v is List ? v : const [];
  final spec = map(pod['spec']), status = map(pod['status']);

  PodContainer read(Map<Object?, Object?> c, {required bool init}) {
    final name = '${c['name'] ?? ''}';
    final found = list(status[init ? 'initContainerStatuses' : 'containerStatuses'])
        .map(map)
        .where((s) => s['name'] == name)
        .firstOrNull;
    final state = map(found?['state']);
    final running = state['running'] != null;
    final waiting = map(state['waiting']), ended = map(state['terminated']);
    return PodContainer(
      name: name,
      image: '${c['image'] ?? ''}',
      init: init,
      running: running,
      state: running
          ? ''
          : found == null
          ? 'belum dibuat'
          : '${waiting['reason'] ?? ended['reason'] ?? 'tidak berjalan'}',
    );
  }

  return [
    for (final c in list(spec['containers'])) read(map(c), init: false),
    for (final c in list(spec['initContainers'])) read(map(c), init: true),
  ];
}

/// Yang dipilihkan: dari anotasi yang juga dipakai kubectl, bila berjalan;
/// selain itu yang pertama berjalan.
PodContainer? defaultContainer(
  Map<String, dynamic> pod,
  List<PodContainer> all,
) {
  final notes = metaOf(pod)['annotations'];
  final preferred = notes is Map
      ? notes['kubectl.kubernetes.io/default-container']
      : null;
  final running = all.where((c) => c.running);
  return running.where((c) => c.name == preferred).firstOrNull ??
      running.firstOrNull;
}

String _states(List<PodContainer> all) {
  final down = [for (final c in all) if (!c.running) c];
  const max = 4;
  return [
    for (final c in down.take(max)) '${c.name} (${c.state})',
    if (down.length > max) '+${down.length - max} lainnya',
  ].join(', ');
}

/// Penjelasan bila tidak satu pun container [pod] berjalan; null bila ada.
String? nothingRunning(Map<String, dynamic> pod) {
  final all = podContainers(pod);
  if (all.any((c) => c.running)) return null;
  return 'Tidak ada container yang berjalan di pod ini'
      '${all.isEmpty ? '' : ': ${_states(all)}'}. '
      'Shell baru bisa dibuka setelah container-nya berjalan.';
}

/// Pilih container [pod] yang berjalan; null = batal.
Future<String?> pickContainer(BuildContext context, Map<String, dynamic> pod) =>
    showDialog<String>(
      context: context,
      builder: (_) => _PickerDialog(pod),
    );

class _PickerDialog extends StatelessWidget {
  const _PickerDialog(this.pod);

  final Map<String, dynamic> pod;

  @override
  Widget build(BuildContext context) {
    void pick(String? name) {
      if (ModalRoute.of(context)?.isCurrent ?? false) {
        Navigator.pop(context, name);
      }
    }

    final all = podContainers(pod);
    final first = defaultContainer(pod, all);
    final down = _states(all);
    return AlertDialog(
      scrollable: true,
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Buka shell di container mana?',
            style: TextStyle(color: AppTheme.textPrimary, fontSize: 16),
          ),
          const SizedBox(height: 4),
          Text(
            'Pod ${metaOf(pod)['name']}',
            style: TextStyle(color: AppTheme.textMuted, fontSize: 12.5),
          ),
        ],
      ),
      contentPadding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
      content: SizedBox(
        width: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final c in all)
              if (c.running)
                _Row(
                  key: Key('kube.container.${c.name}'),
                  container: c,
                  initial: identical(c, first),
                  onTap: () => pick(c.name),
                ),
            if (down.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
                child: Text(
                  'Tidak berjalan: $down',
                  style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
                ),
              ),
          ],
        ),
      ),
      actions: [
        Padding(
          padding: const EdgeInsets.only(right: 8),
          child: Text(
            '↑ ↓ pilih   ⏎ buka',
            style: TextStyle(color: AppTheme.textMuted, fontSize: 11.5),
          ),
        ),
        TextButton(
          onPressed: () => pick(null),
          child: Text('Batal', style: TextStyle(color: AppTheme.textMuted)),
        ),
      ],
    );
  }
}

class _Row extends StatefulWidget {
  const _Row({
    super.key,
    required this.container,
    required this.initial,
    required this.onTap,
  });

  final PodContainer container;
  final bool initial;
  final VoidCallback onTap;

  @override
  State<_Row> createState() => _RowState();
}

class _RowState extends State<_Row> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.container;
    return Material(
      color: _focused ? AppTheme.accentSoft : Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppTheme.rSm),
        side: BorderSide(color: _focused ? AppTheme.accent : Colors.transparent),
      ),
      child: InkWell(
        autofocus: widget.initial,
        onFocusChange: (v) => setState(() => _focused = v),
        onTap: widget.onTap,
        borderRadius: BorderRadius.circular(AppTheme.rSm),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      c.name,
                      style: TextStyle(
                        color: AppTheme.textPrimary,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (c.image.isNotEmpty)
                      Text(
                        c.image,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppTheme.textMuted,
                          fontSize: 11.5,
                        ),
                      ),
                  ],
                ),
              ),
              if (c.init) const Tag('init'),
              if (widget.initial) ...[
                const SizedBox(width: 6),
                const Tag('bawaan'),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
