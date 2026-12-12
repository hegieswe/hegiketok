import 'package:material_ui/material_ui.dart';

import '../../theme/app_theme.dart';
import '../../util/search.dart';

/// Label ringkas pilihan namespace: kosong = semua.
String namespaceSelectionLabel(Set<String> selected) {
  if (selected.isEmpty) return 'Semua namespace';
  final sorted = selected.toList()..sort();
  return sorted.length == 1
      ? sorted.first
      : '${sorted.first} +${sorted.length - 1}';
}

/// Di atas ini pemilih memperingatkan: tiap namespace memakai satu koneksi
/// pantauan sendiri.
const kManyNamespaces = 20;

final _dnsLabel = RegExp(r'^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$');

/// Tombol pemilih namespace (multi). Klik nama = pilih hanya namespace itu;
/// kotak centang = pilih beberapa lalu "Terapkan"; "Semua namespace" bila
/// pengguna boleh list lintas namespace. Pilihan kosong berarti semua.
class NamespacePicker extends StatelessWidget {
  const NamespacePicker({
    super.key,
    required this.namespaces,
    required this.selected,
    required this.canListAll,
    required this.onChanged,
    this.allDeniedReason,
  });

  /// Namespace yang diketahui boleh dilihat (dari sesi).
  final List<String> namespaces;
  final Set<String> selected;

  /// "Semua namespace" boleh dipilih.
  final bool canListAll;

  /// Alasan "Semua namespace" nonaktif (tooltip).
  final String? allDeniedReason;
  final ValueChanged<Set<String>> onChanged;

  Future<void> _open(BuildContext context) async {
    final box = context.findRenderObject() as RenderBox?;
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (box == null || overlay == null) return;
    final origin = box.localToGlobal(Offset.zero, ancestor: overlay);
    final result = await showGeneralDialog<Set<String>>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Tutup pemilih namespace',
      barrierColor: Colors.transparent,
      transitionDuration: AppTheme.fast,
      pageBuilder: (ctx, _, _) {
        final size = overlay.size;
        const width = 300.0;
        final left = origin.dx.clamp(8.0, size.width - width - 8);
        final top = origin.dy + box.size.height + 6;
        final maxH = (size.height - top - 12).clamp(160.0, 440.0);
        return Stack(
          children: [
            Positioned(
              left: left,
              top: top,
              width: width,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxH),
                child: _NamespacePopover(
                  namespaces: namespaces,
                  selected: selected,
                  canListAll: canListAll,
                  allDeniedReason: allDeniedReason,
                ),
              ),
            ),
          ],
        );
      },
      transitionBuilder: (ctx, anim, _, child) =>
          FadeTransition(opacity: anim, child: child),
    );
    if (result != null) onChanged(result);
  }

  @override
  Widget build(BuildContext context) {
    final all = selected.isEmpty;
    return Tooltip(
      message: 'Pilih namespace',
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: const Key('kube.ns-picker'),
          onTap: () => _open(context),
          borderRadius: BorderRadius.circular(AppTheme.rSm),
          child: Container(
            height: 32,
            constraints: const BoxConstraints(maxWidth: 220),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: AppTheme.surfaceInput,
              borderRadius: BorderRadius.circular(AppTheme.rSm),
              border: Border.all(color: AppTheme.border),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  all ? Icons.layers_outlined : Icons.folder_outlined,
                  size: 15,
                  color: AppTheme.textMuted,
                ),
                const SizedBox(width: 7),
                Flexible(
                  child: Text(
                    namespaceSelectionLabel(selected),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: AppTheme.textPrimary,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  Icons.expand_more_rounded,
                  size: 16,
                  color: AppTheme.textFaint,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NamespacePopover extends StatefulWidget {
  const _NamespacePopover({
    required this.namespaces,
    required this.selected,
    required this.canListAll,
    required this.allDeniedReason,
  });

  final List<String> namespaces;
  final Set<String> selected;
  final bool canListAll;
  final String? allDeniedReason;

  @override
  State<_NamespacePopover> createState() => _NamespacePopoverState();
}

class _NamespacePopoverState extends State<_NamespacePopover> {
  late final Set<String> _draft = {...widget.selected};
  String _query = '';

  List<String> get _all {
    // Namespace terpilih yang tidak ada di daftar (diketik manual) tetap
    // tampil agar bisa dilepas.
    final set = {...widget.namespaces, ...widget.selected};
    return set.toList()..sort();
  }

  void _pop(Set<String> result) => Navigator.of(context).pop(result);

  @override
  Widget build(BuildContext context) {
    final items = [
      for (final n in _all)
        if (matchesAllTokens(n, _query)) n,
    ];
    final typed = _query.trim();
    final custom =
        typed.isNotEmpty && !_all.contains(typed) && _dnsLabel.hasMatch(typed)
        ? typed
        : null;
    // Bayangan di LUAR Material: di dalamnya ia tergambar di atas warna latar
    // dan mengotori isi popover.
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppTheme.rMd),
        boxShadow: AppTheme.softShadow(AppTheme.current),
      ),
      child: Material(
        color: AppTheme.surfaceHigh,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppTheme.rMd),
          side: BorderSide(color: AppTheme.borderStrong),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
              child: SizedBox(
                height: 32,
                child: TextField(
                  key: const Key('kube.ns.search'),
                  autofocus: true,
                  onChanged: (v) => setState(() => _query = v),
                  onSubmitted: (_) {
                    if (custom != null) {
                      _pop({custom});
                    } else if (items.length == 1) {
                      _pop({items.first});
                    }
                  },
                  style: TextStyle(color: AppTheme.textPrimary, fontSize: 12.5),
                  decoration: InputDecoration(
                    isDense: true,
                    filled: true,
                    fillColor: AppTheme.surfaceInput,
                    hintText: 'Cari atau ketik namespace…',
                    hintStyle: TextStyle(
                      color: AppTheme.textFaint,
                      fontSize: 12.5,
                    ),
                    prefixIcon: Icon(
                      Icons.search_rounded,
                      size: 16,
                      color: AppTheme.textFaint,
                    ),
                    prefixIconConstraints: const BoxConstraints(minWidth: 30),
                    contentPadding: const EdgeInsets.symmetric(vertical: 8),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(AppTheme.rSm),
                      borderSide: BorderSide(color: AppTheme.border),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(AppTheme.rSm),
                      borderSide: BorderSide(color: AppTheme.accent),
                    ),
                  ),
                ),
              ),
            ),
            _allRow(),
            Divider(height: 1, color: AppTheme.border),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.symmetric(vertical: 4),
                children: [
                  if (custom != null)
                    _row(
                      key: const Key('kube.ns.custom'),
                      icon: Icons.add_rounded,
                      label: 'Pakai namespace "$custom"',
                      onTap: () => _pop({custom}),
                    ),
                  for (final n in items) _nsRow(n),
                  if (items.isEmpty && custom == null)
                    Padding(
                      padding: const EdgeInsets.all(14),
                      child: Text(
                        'Tidak ada namespace yang cocok.',
                        style: TextStyle(
                          color: AppTheme.textMuted,
                          fontSize: 12,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Divider(height: 1, color: AppTheme.border),
            if (_draft.length > kManyNamespaces)
              Padding(
                key: const Key('kube.ns.many'),
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
                child: Text(
                  '${_draft.length} namespace dicentang. Masing-masing dipantau '
                  'lewat koneksi sendiri, jadi memuatnya lebih lama.'
                  '${widget.canListAll ? ' "Semua namespace" lebih ringan.' : ''}',
                  style: TextStyle(color: AppTheme.warning, fontSize: 11.5),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
              child: Row(
                children: [
                  Expanded(
                    child: Tooltip(
                      message:
                          'Klik nama = hanya namespace itu. Centang beberapa '
                          'lalu Terapkan untuk melihat sekaligus.',
                      child: Icon(
                        Icons.info_outline_rounded,
                        size: 15,
                        color: AppTheme.textFaint,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    style: TextButton.styleFrom(
                      foregroundColor: AppTheme.textMuted,
                      minimumSize: const Size(0, 30),
                    ),
                    child: const Text('Batal'),
                  ),
                  const SizedBox(width: 4),
                  FilledButton(
                    key: const Key('kube.ns.apply'),
                    // Tanpa centang = semua namespace; hanya bila boleh.
                    onPressed: _draft.isEmpty && !widget.canListAll
                        ? null
                        : () => _pop({..._draft}),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppTheme.accent,
                      foregroundColor: AppTheme.onAccent,
                      minimumSize: const Size(0, 30),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                    ),
                    child: const Text('Terapkan'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _allRow() {
    final row = _row(
      key: const Key('kube.ns.all'),
      icon: Icons.layers_outlined,
      label: 'Semua namespace',
      selected: widget.selected.isEmpty,
      onTap: widget.canListAll ? () => _pop(const {}) : null,
    );
    final reason = widget.allDeniedReason;
    if (widget.canListAll || reason == null) return row;
    return Tooltip(message: reason, child: row);
  }

  Widget _row({
    required Key key,
    required IconData icon,
    required String label,
    bool selected = false,
    VoidCallback? onTap,
  }) {
    final enabled = onTap != null;
    return InkWell(
      key: key,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        child: Row(
          children: [
            Icon(
              icon,
              size: 15,
              color: enabled ? AppTheme.textMuted : AppTheme.textFaint,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                label,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: enabled ? AppTheme.textPrimary : AppTheme.textFaint,
                  fontSize: 12.5,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ),
            if (selected)
              Icon(Icons.check_rounded, size: 15, color: AppTheme.accent),
          ],
        ),
      ),
    );
  }

  Widget _nsRow(String n) {
    final checked = _draft.contains(n);
    return SizedBox(
      height: 34,
      child: Row(
        children: [
          const SizedBox(width: 4),
          SizedBox(
            width: 34,
            child: Checkbox(
              key: Key('kube.ns.check.$n'),
              value: checked,
              visualDensity: VisualDensity.compact,
              activeColor: AppTheme.accent,
              side: BorderSide(color: AppTheme.borderStrong, width: 1.5),
              onChanged: (v) => setState(() {
                if (v == true) {
                  _draft.add(n);
                } else {
                  _draft.remove(n);
                }
              }),
            ),
          ),
          Expanded(
            child: InkWell(
              key: Key('kube.ns.only.$n'),
              onTap: () => _pop({n}),
              child: Container(
                height: 34,
                alignment: Alignment.centerLeft,
                padding: const EdgeInsets.only(left: 4, right: 12),
                child: Text(
                  n,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 12.5,
                    fontWeight: widget.selected.contains(n)
                        ? FontWeight.w700
                        : FontWeight.w400,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
