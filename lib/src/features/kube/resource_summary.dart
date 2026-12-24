import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/kube_client.dart';
import '../../kube/kube_yaml.dart';
import '../../kube/overview.dart' show nodeTaints;
import '../../kube/relations.dart';
import '../../kube/resource_columns.dart';
import '../../theme/app_theme.dart';
import '../../theme/ui.dart';
import 'protection_banner.dart' show KubeInlineButton;
import 'resource_table.dart' show severityColor;

/// Anotasi yang tampil sebelum "Tampilkan semua".
const _annotationPreview = 5;

/// Potongan nilai anotasi yang tampil (isi utuh ada di YAML).
const _annotationChars = 120;

/// Potongan nilai Secret yang digambar; menyalin tetap utuh.
const _secretChars = 4000;

/// Pemberitahuan singkat di bawah layar. Menggantikan pemberitahuan
/// [kubeToast] sebelumnya saja, bukan pemberitahuan lain app.
void kubeToast(
  BuildContext context,
  String message, {
  Duration duration = const Duration(seconds: 2),
  SnackBarAction? action,
}) {
  final m = ScaffoldMessenger.maybeOf(context);
  if (m == null) return;
  _kubeToasts.show(m, message, duration, action: action);
}

final _kubeToasts = OwnSnack();

/// Pemberitahuan milik satu sumber: menampilkan yang baru hanya menutup
/// miliknya sendiri yang sedang tampil, bukan pemberitahuan lain di layar.
class OwnSnack {
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _current;
  bool _visible = false;

  void show(
    ScaffoldMessengerState m,
    String message,
    Duration duration, {
    SnackBarAction? action,
  }) {
    hide(m);
    late final ScaffoldFeatureController<SnackBar, SnackBarClosedReason> c;
    c = m.showSnackBar(
      SnackBar(
        content: Text(message),
        duration: duration,
        behavior: SnackBarBehavior.floating,
        action: action,
        // Dengan tombol aksi, SnackBar bawaannya menetap sampai disentuh;
        // pemberitahuan ini harus hilang sendiri.
        persist: action == null ? null : false,
        showCloseIcon: action != null,
        onVisible: () {
          if (identical(_current, c)) _visible = true;
        },
      ),
    );
    _current = c;
    _visible = false;
    c.closed.then((_) {
      if (identical(_current, c)) {
        _current = null;
        _visible = false;
      }
    });
  }

  /// Tutup milik sendiri bila sedang tampil (yang masih antre dibiarkan).
  void hide(ScaffoldMessengerState m) {
    if (_current != null && _visible && m.mounted) m.hideCurrentSnackBar();
    _current = null;
    _visible = false;
  }
}

Map<String, dynamic> _map(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : const {};

List<Map<String, dynamic>> _maps(Object? v) => [
  if (v is List)
    for (final e in v)
      if (e is Map) e.cast<String, dynamic>(),
];

String _text(Object? v) => v == null ? '' : '$v';

DateTime? _time(Object? v) => v is String ? DateTime.tryParse(v) : null;

String _ago(Object? v) {
  final t = _time(v);
  return t == null ? '' : formatAge(t, columnsClock());
}

/// Ukuran asli dari panjang base64, tanpa mendekode.
int _base64Size(Object? v) {
  if (v is! String) return 0;
  final s = v.trimRight();
  final pad = s.endsWith('==')
      ? 2
      : s.endsWith('=')
      ? 1
      : 0;
  final n = s.length * 3 ~/ 4 - pad;
  return n < 0 ? 0 : n;
}

/// Tab Ringkasan: fakta, isi Secret/ConfigMap, container, kondisi, label,
/// anotasi.
class ResourceSummary extends StatefulWidget {
  const ResourceSummary({
    super.key,
    required this.type,
    required this.object,
    required this.secretData,
    required this.version,
  });

  final KubeResourceType type;

  /// Objek yang SUDAH aman ditampilkan (lihat `displayObject`).
  final Map<String, dynamic> object;

  /// `data` mentah milik Secret; null untuk tipe lain. Hanya [_SecretData]
  /// yang menyentuhnya.
  final Map<String, dynamic>? secretData;

  /// Penanda versi objek (uid + resourceVersion): berganti → semua nilai
  /// Secret tertutup lagi.
  final String version;

  @override
  State<ResourceSummary> createState() => _ResourceSummaryState();
}

class _ResourceSummaryState extends State<ResourceSummary> {
  bool _allAnnotations = false;

  @override
  Widget build(BuildContext context) {
    final o = widget.object;
    final meta = _map(o['metadata']);
    final labels = _map(meta['labels']);
    final annotations = _map(meta['annotations']);
    final conditions = [
      for (final c in _maps(_map(o['status'])['conditions']))
        if (c['type'] != null) c,
    ];
    final containers = _containers(o);
    final data = widget.secretData;
    final core = widget.type.group.isEmpty;
    final configData = core && widget.type.plural == 'configmaps'
        ? {
            for (final e in _map(o['data']).entries)
              e.key: '${_text(e.value).length} karakter',
            for (final e in _map(o['binaryData']).entries)
              e.key: '${_base64Size(e.value)} byte',
          }
        : const <String, String>{};
    return SelectionArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (k, v) in _facts(o))
              if (v.isNotEmpty) _fact(k, v),
            if (data != null)
              _section('Data', [
                if (data.isEmpty)
                  _muted('Secret ini tidak berisi data.')
                else
                  _SecretData(key: ValueKey(widget.version), data: data),
              ]),
            if (configData.isNotEmpty)
              _section('Data', [
                for (final e in configData.entries) _fact(e.key, e.value),
                _muted('Isi lengkapnya ada di tab YAML.'),
              ]),
            if (containers.isNotEmpty) _section('Container', containers),
            if (widget.type.group.isEmpty && widget.type.plural == 'nodes')
              _section('Taint', [
                if (nodeTaints(o) case final taints when taints.isNotEmpty)
                  Wrap(
                    key: const Key('kube.summary.taints'),
                    spacing: 6,
                    runSpacing: 6,
                    children: [for (final t in taints) _chip(t)],
                  )
                else
                  _muted('Node ini tidak punya taint.'),
              ]),
            if (conditions.isNotEmpty)
              _section('Kondisi', [for (final c in conditions) _condition(c)]),
            if (labels.isNotEmpty)
              _section('Label', [
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final e in labels.entries)
                      _chip('${e.key}=${e.value}'),
                  ],
                ),
              ]),
            if (annotations.isNotEmpty)
              _section('Anotasi', _annotations(annotations)),
          ],
        ),
      ),
    );
  }

  // --- Fakta ---------------------------------------------------------------

  List<(String, String)> _facts(Map<String, dynamic> o) {
    final t = widget.type;
    final meta = _map(o['metadata']);
    final spec = _map(o['spec']);
    final status = _map(o['status']);
    final created = _time(meta['creationTimestamp'])?.toLocal();
    String two(int n) => '$n'.padLeft(2, '0');
    return [
      ('Namespace', _text(meta['namespace'])),
      if (created != null)
        (
          'Dibuat',
          '${_ago(meta['creationTimestamp'])} lalu  '
              '(${created.year}-${two(created.month)}-${two(created.day)} '
              '${two(created.hour)}:${two(created.minute)})',
        ),
      for (final c in columnsFor(t))
        if (!const {'Nama', 'Namespace', 'Status', 'Umur'}.contains(c.title))
          (c.title, c.cell(o)),
      if (t.group.isEmpty && t.plural == 'pods') ...[
        ('IP', _text(status['podIP'])),
        ('Service account', _text(spec['serviceAccountName'])),
        ('Pesan', _text(status['message'])),
      ],
      if (t.group.isEmpty && t.plural == 'services') ...[
        ('Tipe', _text(spec['type'])),
        ('Cluster IP', _text(spec['clusterIP'])),
        ('Tujuan luar', _text(spec['externalName'])),
        (
          'Port',
          [
            for (final p in _maps(spec['ports']))
              '${p['port']} → ${p['targetPort'] ?? p['port']}'
                  '/${p['protocol'] ?? 'TCP'}',
          ].join(', '),
        ),
        (
          'Selector',
          labelSelectorOf({'matchLabels': _map(spec['selector'])}) ?? '',
        ),
      ],
      if (t.group == 'apps')
        ('Selector', labelSelectorOf(spec['selector']) ?? ''),
      if (widget.secretData != null) ('Tipe', _text(o['type'])),
    ];
  }

  // --- Container -----------------------------------------------------------

  List<Widget> _containers(Map<String, dynamic> o) {
    final spec = _map(o['spec']);
    final status = _map(o['status']);
    final isPod = widget.type.group.isEmpty && widget.type.plural == 'pods';
    final job = _map(_map(spec['jobTemplate'])['spec']);
    final podSpec = isPod
        ? spec
        : _map(_map((job.isEmpty ? spec : job)['template'])['spec']);
    Widget one(Map<String, dynamic> c, String statuses, {bool init = false}) {
      final st = isPod
          ? _maps(status[statuses])
                .where((s) => s['name'] == c['name'])
                .firstOrNull
          : null;
      return _container(c, st, init: init);
    }

    return [
      for (final c in _maps(podSpec['initContainers']))
        one(c, 'initContainerStatuses', init: true),
      for (final c in _maps(podSpec['containers'])) one(c, 'containerStatuses'),
    ];
  }

  Widget _container(
    Map<String, dynamic> c,
    Map<String, dynamic>? st, {
    required bool init,
  }) {
    final state = _map(st?['state']);
    final waiting = _map(state['waiting']);
    final term = _map(state['terminated']);
    final last = _map(_map(st?['lastState'])['terminated']);
    final restarts = st?['restartCount'];
    final ready = init || st?['ready'] == true;
    final exitOk = term['exitCode'] == 0;
    final (String label, RowSeverity sev) = state.containsKey('running')
        ? ready
              ? ('Berjalan', RowSeverity.ok)
              : ('Berjalan, belum siap', RowSeverity.warning)
        : state.containsKey('terminated')
        ? (
            '${term['reason'] ?? 'Berhenti'} (kode ${term['exitCode'] ?? '?'})',
            exitOk ? RowSeverity.neutral : RowSeverity.error,
          )
        : state.containsKey('waiting')
        ? (
            _text(waiting['reason'] ?? 'Menunggu'),
            const {
                  'ContainerCreating',
                  'PodInitializing',
                }.contains(waiting['reason'])
                ? RowSeverity.warning
                : RowSeverity.error,
          )
        : ('', RowSeverity.neutral);
    final message = _text(waiting['message'] ?? term['message']);
    return _box(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  init ? '${c['name']} (init)' : _text(c['name']),
                  overflow: TextOverflow.ellipsis,
                  style: _strong,
                ),
              ),
              if (label.isNotEmpty) ...[
                const SizedBox(width: 8),
                Text(label, style: _strong.copyWith(color: severityColor(sev))),
              ],
            ],
          ),
          const SizedBox(height: 3),
          Text(_text(c['image']), style: _mono),
          if (restarts is num && restarts > 0 || last.isNotEmpty)
            _muted(
              [
                if (restarts is num && restarts > 0) 'Restart $restarts kali',
                if (last.isNotEmpty)
                  'terakhir berhenti: ${last['reason'] ?? 'Error'} '
                      '(kode ${last['exitCode'] ?? '?'})'
                      '${_ago(last['finishedAt']).isEmpty ? '' : ', ${_ago(last['finishedAt'])} lalu'}',
              ].join(' · '),
            ),
          if (message.isNotEmpty) _muted(message),
        ],
      ),
    );
  }

  // --- Kondisi -------------------------------------------------------------

  /// Kondisi yang buruk bila `True` (selain itu `True` berarti baik).
  static bool _negative(String type) =>
      type.endsWith('Pressure') ||
      type.endsWith('Failure') ||
      const {
        'Failed',
        'NetworkUnavailable',
        'Degraded',
        'Stalled',
        'DisruptionTarget',
        'FailureTarget',
      }.contains(type);

  Widget _condition(Map<String, dynamic> c) {
    final type = _text(c['type']);
    final status = _text(c['status']);
    final reason = _text(c['reason']);
    final message = _text(c['message']);
    final good = status == (_negative(type) ? 'False' : 'True');
    // Pod yang sudah selesai memang tidak "Ready".
    final color = reason == 'PodCompleted'
        ? AppTheme.textMuted
        : good
        ? AppTheme.success
        : AppTheme.warning;
    final age = _ago(c['lastTransitionTime']);
    return _box(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              StatusDot(color, size: 7),
              const SizedBox(width: 8),
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        type,
                        overflow: TextOverflow.ellipsis,
                        style: _strong,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(status, style: _strong.copyWith(color: color)),
                  ],
                ),
              ),
              if (age.isNotEmpty) Text(age, style: _faint),
            ],
          ),
          if (reason.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 15, top: 2),
              child: Text(reason, style: _body),
            ),
          if (message.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 15),
              child: _muted(message),
            ),
        ],
      ),
    );
  }

  // --- Anotasi -------------------------------------------------------------

  List<Widget> _annotations(Map<String, dynamic> all) {
    final shown = _allAnnotations
        ? all.entries
        : all.entries.take(_annotationPreview);
    String brief(Object? v) {
      final s = _text(v).replaceAll(RegExp(r'\s+'), ' ');
      return s.length <= _annotationChars
          ? s
          : '${s.substring(0, _annotationChars)}…';
    }

    return [
      for (final e in shown)
        Padding(
          padding: const EdgeInsets.only(bottom: 7),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(e.key, style: _faint),
              Text(
                brief(e.value),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: _body,
              ),
            ],
          ),
        ),
      if (all.length > _annotationPreview)
        Align(
          alignment: Alignment.centerLeft,
          child: KubeInlineButton(
            key: const Key('kube.detail.ann.all'),
            label: _allAnnotations
                ? 'Ringkas'
                : 'Tampilkan semua (${all.length})',
            color: AppTheme.textMuted,
            onTap: () => setState(() => _allAnnotations = !_allAnnotations),
          ),
        ),
    ];
  }

  // --- Potongan tampilan ---------------------------------------------------

  Widget _section(String title, List<Widget> children) => Padding(
    padding: const EdgeInsets.only(top: 18),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [SectionLabel(title), const SizedBox(height: 8), ...children],
    ),
  );

  Widget _fact(String label, String value) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 116,
          child: Text(
            label,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: _body.copyWith(color: AppTheme.textMuted),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(child: Text(value, style: _body)),
      ],
    ),
  );

  Widget _chip(String text) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    decoration: BoxDecoration(
      color: AppTheme.surfaceInput,
      borderRadius: BorderRadius.circular(AppTheme.rSm),
      border: Border.all(color: AppTheme.border),
    ),
    child: Text(text, style: _mono),
  );
}

// --- Gaya teks bersama ------------------------------------------------------

TextStyle get _body => TextStyle(color: AppTheme.textPrimary, fontSize: 12.5);
TextStyle get _strong => _body.copyWith(fontWeight: FontWeight.w600);
TextStyle get _faint => TextStyle(color: AppTheme.textFaint, fontSize: 11.5);
TextStyle get _mono =>
    TextStyle(color: AppTheme.textMuted, fontSize: 11.5, fontFamily: 'Menlo');

Widget _muted(String text) => Padding(
  padding: const EdgeInsets.only(top: 3),
  child: Text(text, style: TextStyle(color: AppTheme.textMuted, fontSize: 12)),
);

Widget _box(Widget child) => Container(
  margin: const EdgeInsets.only(bottom: 6),
  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
  decoration: BoxDecoration(
    color: AppTheme.surface,
    borderRadius: BorderRadius.circular(AppTheme.rSm),
    border: Border.all(color: AppTheme.border),
  ),
  child: child,
);

// --- Secret -----------------------------------------------------------------

/// Nilai Secret yang dibuka. Tanpa `toString` berisi nilai, agar tidak pernah
/// ikut tercetak.
class _Revealed {
  const _Revealed(this.key, {this.text, this.note});

  final String key;

  /// Teks terdekode; null bila biner / rusak (lihat [note]).
  final String? text;
  final String? note;
}

/// Kunci-kunci Secret. Nilai baru didekode saat "Tampilkan" ditekan, paling
/// banyak satu kunci terbuka, dan tertutup lagi begitu State ini diganti
/// (objek/versi lain, pindah tab, panel ditutup).
class _SecretData extends StatefulWidget {
  const _SecretData({super.key, required this.data});

  final Map<String, dynamic> data;

  @override
  State<_SecretData> createState() => _SecretDataState();
}

class _SecretDataState extends State<_SecretData> {
  _Revealed? _open;

  void _toggle(String key) {
    setState(() => _open = _open?.key == key ? null : _decode(key));
  }

  _Revealed _decode(String key) {
    final List<int> bytes;
    try {
      bytes = base64.decode(widget.data[key] as String);
    } catch (_) {
      // Galatnya memuat nilai; jangan diteruskan ke mana pun.
      return _Revealed(
        key,
        note: 'Nilai ini tidak bisa dibaca (base64 rusak).',
      );
    }
    if (bytes.isEmpty) return _Revealed(key, note: 'Nilainya kosong.');
    final binary = _Revealed(
      key,
      note: 'Data biner (${bytes.length} byte), tidak ditampilkan.',
    );
    try {
      final text = utf8.decode(bytes);
      final control = text.codeUnits.any(
        (c) => c < 0x20 && c != 0x09 && c != 0x0a && c != 0x0d,
      );
      return control ? binary : _Revealed(key, text: text);
    } catch (_) {
      return binary;
    }
  }

  Future<void> _copy(_Revealed r) async {
    await Clipboard.setData(ClipboardData(text: r.text!));
    if (mounted) {
      kubeToast(context, 'Nilai "${r.key}" disalin ke papan klip.');
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [for (final k in widget.data.keys) _row(k)],
  );

  Widget _row(String key) {
    final open = _open?.key == key ? _open : null;
    final text = open?.text;
    return _box(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  key,
                  overflow: TextOverflow.ellipsis,
                  style: _strong,
                ),
              ),
              const SizedBox(width: 8),
              Text('${_base64Size(widget.data[key])} byte', style: _faint),
              const SizedBox(width: 10),
              if (text != null) ...[
                KubeInlineButton(
                  key: Key('kube.secret.copy.$key'),
                  label: 'Salin',
                  color: AppTheme.textMuted,
                  onTap: () => _copy(open!),
                ),
                const SizedBox(width: 6),
              ],
              KubeInlineButton(
                key: Key('kube.secret.show.$key'),
                label: open == null ? 'Tampilkan' : 'Sembunyikan',
                color: open == null ? AppTheme.accent : AppTheme.warning,
                onTap: () => _toggle(key),
              ),
            ],
          ),
          const SizedBox(height: 5),
          // Di luar SelectionArea: pilih-semua + salin tidak membawa nilainya.
          SelectionContainer.disabled(child: _value(open)),
        ],
      ),
    );
  }

  Widget _value(_Revealed? open) {
    if (open == null) return Text(kMaskedValue, style: _mono);
    final text = open.text;
    if (text == null) return Text(open.note!, style: _faint);
    final long = text.length > _secretChars;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 220),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              long ? text.substring(0, _secretChars) : text,
              style: _mono.copyWith(color: AppTheme.textPrimary),
            ),
            if (long)
              _muted('… dipotong di tampilan; "Salin" membawa isi lengkapnya.'),
          ],
        ),
      ),
    );
  }
}
