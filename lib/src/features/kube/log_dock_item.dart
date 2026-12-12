// Satu tab log di dock: sesi log satu pod/workload beserta keadaan
// tampilannya (saringan, sumber tersembunyi, pilihan, posisi baca). Keadaan
// ada di sini, bukan di widget, jadi bertahan saat tab dock lain ditampilkan.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../kube/cluster_session.dart';
import '../../kube/cluster_settings.dart';
import '../../kube/kube_client.dart';
import '../../kube/kube_errors.dart';
import '../../kube/log_search.dart';
import '../../kube/log_session.dart';
import 'cluster_dock.dart';
import 'log_view.dart';

Map<String, dynamic> _meta(Map<String, dynamic> o) {
  final m = o['metadata'];
  return m is Map ? m.cast<String, dynamic>() : const {};
}

/// Kunci pengaturan log: `grup/Kind|namespace/nama`. Pod (dan ReplicaSet,
/// Job) memakai pemiliknya, karena namanya sendiri berganti tiap rollout.
String logWorkloadKey(KubeResourceType type, Map<String, dynamic> object) {
  final meta = _meta(object);
  final ns = '${meta['namespace'] ?? ''}';
  var group = type.group, kind = type.kind, name = '${meta['name'] ?? ''}';
  const owned = {'Pod', 'ReplicaSet', 'ReplicationController', 'Job'};
  final refs = meta['ownerReferences'];
  if (owned.contains(kind) && refs is List) {
    final owner = refs
        .whereType<Map<Object?, Object?>>()
        .where((r) => r['controller'] == true && r['kind'] != 'Node')
        .firstOrNull;
    if (owner != null) {
      final api = '${owner['apiVersion'] ?? ''}';
      group = api.contains('/') ? api.split('/').first : '';
      kind = '${owner['kind']}';
      name = '${owner['name']}';
      final labels = meta['labels'];
      final hash = labels is Map ? labels['pod-template-hash'] : null;
      if (kind == 'ReplicaSet' && hash is String && name.endsWith('-$hash')) {
        kind = 'Deployment';
        name = name.substring(0, name.length - hash.length - 1);
      }
    }
  }
  return '$group/$kind|$ns/$name';
}

/// Yang dipakai bilah alat dan pemberitahuan; jarang berubah.
typedef LogMeta = ({
  bool loading,
  bool offline,
  bool paused,
  KubeFailure? failure,
  int omitted,
  int sources,
  int failed,
  String? filterError,
});

/// Yang dipakai baris keterangan; berubah selama log mengalir.
typedef LogCounts = ({int shown, int total, int dropped, bool scanning});

/// Hasil pencarian: banyak baris yang cocok, urutan yang sekarang (mulai 1;
/// 0 = belum ada). [scanning]: belum semua diperiksa.
typedef LogFound = ({int index, int count, bool scanning, String? error});

/// Yang terakhir dilakukan pengguna untuk memilih tempat membaca.
enum _Place { latest, selection, match }

/// Keadaan satu sumber saat terakhir digambar.
typedef LogSourceInfo = ({
  LogSource source,
  LogSourceState state,
  String? reason,
});

class LogDockItem extends ChangeNotifier implements DockItem {
  LogDockItem(
    ClusterSession cluster, {
    required KubeResourceType type,
    required Map<String, dynamic> object,
    this._settings = const LogSettings(),
    this.onSettings,
    this.suspended,
    LogTiming timing = const LogTiming(),
  }) : title = 'Log ${_meta(object)['name'] ?? ''}',
       identity = identityOf(type, object),
       log = LogSession(
         cluster,
         type: type,
         object: object,
         options: LogOptions(
           containers: _settings.containers,
           timestamps: _settings.timestamps,
           tailLines: _settings.tailLines,
         ),
         timing: timing,
       ) {
    log.addListener(_onLog);
    filter.addListener(_onFilter);
    searchText.addListener(_onSearchText);
    suspended?.addListener(_onSuspended);
    _onSuspended();
  }

  /// Objek yang sama (uid, bukan hanya nama) → tab yang sama.
  static String identityOf(KubeResourceType type, Map<String, dynamic> o) {
    final m = _meta(o);
    return '${type.group}/${type.kind}|${m['namespace']}/${m['name']}|'
        '${m['uid']}';
  }

  final String identity;
  final LogSession log;

  /// Dipanggil setiap pengaturan yang perlu diingat berubah.
  final void Function(LogSettings)? onSettings;

  /// Tab cluster lama tersembunyi: lepaskan koneksi sampai tampil lagi.
  final ValueListenable<bool>? suspended;

  // --- DockItem --------------------------------------------------------------

  @override
  final String title;
  @override
  IconData get icon => Icons.subject_rounded;
  @override
  bool get danger => false; // log boleh di semua tingkat perlindungan
  @override
  bool get needsCloseConfirm => false;
  @override
  String get closeWarning => '';
  @override
  Listenable get changes => const _Never();

  @override
  Widget build(BuildContext context) => LogView(item: this);

  bool _disposed = false;

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    suspended?.removeListener(_onSuspended);
    _searchTimer?.cancel();
    log
      ..removeListener(refresh)
      ..removeListener(_onLog)
      ..dispose();
    super.dispose();
    filter.dispose();
    searchText.dispose();
    searchFocus.dispose();
    found.dispose();
    focusNode.dispose();
    filterFocus.dispose();
    visible.dispose();
    meta.dispose();
    counts.dispose();
    sources.dispose();
  }

  // --- Untuk tampilan --------------------------------------------------------

  @override
  final focusNode = FocusNode(debugLabel: 'kube-log');
  final filterFocus = FocusNode(debugLabel: 'kube-log-filter');
  final filter = TextEditingController();

  /// Diperbarui oleh [refresh], masing-masing hanya berbunyi bila isinya
  /// berubah. Perubahan pilihan pengguna berbunyi lewat item ini sendiri.
  final visible = ValueNotifier<List<LogLine>>(const []);
  final meta = ValueNotifier<LogMeta>((
    loading: true,
    offline: false,
    paused: false,
    failure: null,
    omitted: 0,
    sources: 0,
    failed: 0,
    filterError: null,
  ));
  final counts = ValueNotifier<LogCounts>((
    shown: 0,
    total: 0,
    dropped: 0,
    scanning: false,
  ));
  final sources = ValueNotifier<List<LogSourceInfo>>(const []);

  List<LogLine> get lines => visible.value;

  /// Baris terpanjang di [lines], dalam kolom.
  int get columns => _columns;
  int _columns = 0;

  /// Ada baris dari hari lain: tanggal ikut ditampilkan.
  bool get showDate => _showDate;
  bool _showDate = false;

  /// Lebih dari satu container: namanya ikut di tiap baris.
  bool get showContainer => _showContainer;
  bool _showContainer = false;

  int _views = 0;

  /// Dipanggil [LogView] saat dipasang dan dilepas. Yang tidak tampil tidak
  /// menyaring atau mencari apa-apa.
  void show() {
    _views++;
    log.addListener(refresh);
    refresh();
  }

  void hide() {
    log.removeListener(refresh);
    if (--_views > 0) return;
    cancelStep();
    _searchTimer?.cancel();
    _searchTimer = null;
  }

  /// Samakan semua di atas dengan [log].
  void refresh() {
    if (_disposed) return;
    final b = log.buffer;
    final list = b.view(
      filter: filter.text,
      regex: _settings.regex,
      hidden: {
        for (final s in log.sources)
          if (isHidden(s)) s,
      },
    );
    _showContainer = log.containerNames.length > 1;
    if (!identical(list, visible.value)) {
      var columns = 0;
      for (final l in list) {
        final n = l.wide ? l.text.length * 2 : l.text.length;
        if (n > columns) columns = n;
      }
      _columns = columns;
      final first = list.where((l) => l.nanos != null).firstOrNull;
      final t = first?.time?.toLocal(), now = DateTime.now();
      _showDate =
          t != null &&
          (t.day != now.day || t.month != now.month || t.year != now.year);
    }
    final infos = [
      for (final s in log.sources)
        (source: s, state: s.state, reason: s.reason),
    ];
    // Keterangan dulu: pendengar [visible] ikut membacanya.
    if (!listEquals(infos, sources.value)) sources.value = infos;
    counts.value = (
      shown: list.length,
      total: b.length,
      dropped: b.dropped,
      scanning: b.scanning,
    );
    meta.value = (
      loading: log.loading,
      offline: log.offline,
      paused: log.paused,
      failure: log.failure,
      omitted: log.omitted,
      sources: infos.length,
      failed: infos.where((i) => i.state == LogSourceState.failed).length,
      filterError: b.filterError,
    );
    _updateSearch(list);
    visible.value = list;
    _tryStep();
  }

  void _onLog() {
    // Container yang diingat sudah tidak ada di workload ini.
    final picked = log.options.containers;
    final names = log.containerNames;
    if (picked != null && names.isNotEmpty && !picked.any(names.contains)) {
      update(_settings.copyWith(containers: () => null));
    }
  }

  // --- Pengaturan ------------------------------------------------------------

  LogSettings get settings => _settings;
  LogSettings _settings;

  void update(LogSettings s) {
    if (_disposed || s == _settings) return;
    final old = _settings;
    _settings = s;
    if (s.tailLines != old.tailLines) _restartView();
    log.setOptions(
      log.options.copyWith(
        containers: () => s.containers,
        timestamps: s.timestamps,
        tailLines: s.tailLines,
      ),
    );
    onSettings?.call(s);
    if (s.regex != old.regex) return _relocate();
    refresh();
    notifyListeners();
  }

  /// Baca atau berhenti membaca [name] di semua pod. Tidak bisa kosong:
  /// melepas yang terakhir berarti membaca semuanya.
  void toggleContainer(String name) {
    final all = log.containerNames;
    final now = (_settings.containers ?? all).intersection(all);
    final next = now.contains(name) ? ({...now}..remove(name)) : {...now, name};
    update(
      _settings.copyWith(
        containers: () =>
            next.isEmpty || next.length == all.length ? null : next,
      ),
    );
  }

  /// Log instans sebelum restart terakhir. Tidak diingat: membukanya lagi
  /// lain hari harus menampilkan log yang sekarang.
  bool get previous => log.options.previous;
  set previous(bool v) {
    _restartView();
    log.setOptions(log.options.copyWith(previous: v));
    refresh();
    notifyListeners();
  }

  bool _autoPaused = false;

  void _onSuspended() {
    if (suspended?.value ?? false) {
      if (log.paused) return;
      _autoPaused = true;
      log.pause();
    } else if (_autoPaused) {
      _autoPaused = false;
      log.resume();
    }
  }

  void togglePause() {
    _autoPaused = false;
    log.paused ? log.resume() : log.pause();
    refresh();
    notifyListeners();
  }

  // --- Cari ------------------------------------------------------------------

  /// Teks cari hanya di memori, seperti teks saringan.
  final searchText = TextEditingController();
  final searchFocus = FocusNode(debugLabel: 'kube-log-search');

  /// Null selama bilah cari tertutup atau kosong.
  final found = ValueNotifier<LogFound?>(null);

  bool get searching => _searching;
  bool _searching = false;

  /// Sakelar sendiri: mencari teks biasa di log yang disaring dengan ekspresi
  /// (atau sebaliknya) tetap bisa.
  bool get searchRegex => _searchRegex;
  bool _searchRegex = false;

  LogSearch? get search => _search;
  LogSearch? _search;
  String _searchedText = '';
  Timer? _searchTimer;

  /// `seq` kecocokan yang sedang dituju.
  int? get currentMatch => _searching ? _current : null;
  int? _current;

  /// Langkah yang menunggu pencarian sampai di bagian yang menentukannya.
  ({int dir, int first, int last})? _step;

  /// Pengguna berbuat lain: jangan melompat belakangan.
  void cancelStep() => _step = null;

  void openSearch() {
    if (_searching) return;
    _searching = true;
    _restartSearch();
  }

  void closeSearch() {
    if (!_searching) return;
    _searching = false;
    _current = null;
    _restartSearch();
    focusNode.requestFocus();
  }

  void toggleSearchRegex() {
    _searchRegex = !_searchRegex;
    _restartSearch();
  }

  void _onSearchText() {
    if (searchText.text == _searchedText) return;
    _searchedText = searchText.text;
    _restartSearch();
  }

  void _restartSearch() {
    cancelStep();
    _search = _searching && _searchedText.isNotEmpty
        ? LogSearch(_searchedText, regex: _searchRegex)
        : null;
    _updateSearch(lines);
    notifyListeners();
  }

  void _updateSearch(List<LogLine> list) {
    final s = _search;
    if (s == null) {
      found.value = null;
      return;
    }
    s.update(list, log.buffer.epoch);
    var at = _current;
    if (at != null && at < log.buffer.oldestSeq) {
      // Sudah terbuang (bukan hanya disaring): yang tertua yang masih ada,
      // tanpa menggulir. Selama mengikuti tidak ada yang dibaca di sana.
      at = _current = s.count > 0 && !_following ? s.seqAt(0) : null;
    }
    found.value = (
      index: at != null && s.contains(at) ? s.indexFrom(at) + 1 : 0,
      count: s.count,
      scanning: s.scanning || log.buffer.scanning,
      error: s.error,
    );
    if (s.scanning && _views > 0) {
      _searchTimer ??= Timer(const Duration(milliseconds: 16), () {
        _searchTimer = null;
        refresh();
      });
    }
  }

  /// Ke kecocokan berikutnya ([dir] 1) atau sebelumnya (-1), berputar di
  /// ujung. Yang pertama dicari dari yang terlihat ([first] sampai [last]).
  ///
  /// Pencarian berjalan dari baris tertua: selama bagian yang menentukan belum
  /// diperiksa, langkahnya menunggu, supaya tidak melompat ke kecocokan jauh
  /// di atas yang kebetulan sudah ditemukan.
  void stepSearch(int dir, {required int first, required int last}) {
    _step = (dir: dir, first: first, last: last);
    _tryStep();
  }

  void _tryStep() {
    final s = _search, step = _step;
    if (step == null) return;
    if (s == null || s.error != null) return cancelStep();
    final complete = !s.scanning && !log.buffer.scanning;
    final from = _current;
    int i;
    if (step.dir > 0) {
      i = s.indexFrom(from == null ? step.first : from + 1);
      if (i >= s.count) {
        if (!complete) return;
        i = from == null ? s.count - 1 : 0;
      }
    } else {
      final end = from == null ? step.last : from - 1;
      if (!complete && !s.reached(end)) return;
      i = s.indexFrom(end + 1) - 1;
      if (i < 0) {
        if (!complete) return;
        i = from == null ? 0 : s.count - 1;
      }
    }
    cancelStep();
    if (s.count == 0) return;
    _current = s.seqAt(i);
    _place = _Place.match;
    _updateSearch(lines);
    showLine(_current!, match: true);
  }

  // --- Sumber ----------------------------------------------------------------

  /// `pod/container` yang disembunyikan; menurut nama, jadi tetap berlaku
  /// setelah log dimulai dari awal.
  final _hidden = <String>{};

  /// Hanya ini yang tampil ("Hanya ini"), jadi pod yang dibuat sesudahnya
  /// juga tersembunyi; null = semua selain [_hidden].
  Set<String>? _only;

  static String nameOf(LogSource s) => '${s.pod}/${s.container}';

  bool isHidden(LogSource s) =>
      !(_only?.contains(nameOf(s)) ?? !_hidden.contains(nameOf(s)));
  bool get anyHidden => _only != null || log.sources.any(isHidden);

  void toggleSource(LogSource s) {
    final set = _only ?? _hidden;
    if (!set.remove(nameOf(s))) set.add(nameOf(s));
    _relocate();
  }

  void showOnly(LogSource s) {
    _hidden.clear();
    _only = {nameOf(s)};
    _relocate();
  }

  void showAllSources() {
    _hidden.clear();
    _only = null;
    _relocate();
  }

  /// Asal satu baris, lengkap.
  String labelOf(LogSource s) => _showContainer ? nameOf(s) : s.pod;

  // --- Saringan --------------------------------------------------------------

  String _filterText = '';

  void _onFilter() {
    if (filter.text == _filterText) return; // hanya kursornya yang pindah
    _filterText = filter.text;
    _relocate();
  }

  /// Isi daftar berganti seluruhnya: tetap di baris yang dipilih atau
  /// kecocokan yang dituju, mana yang terakhir, bila masih tampil (menyaring,
  /// memilih, lalu mengosongkan saringan memperlihatkan konteksnya); selain
  /// itu ke yang terbaru, juga bila pengguna sendiri yang terakhir ke sana.
  void _relocate() {
    if (_disposed) return;
    cancelStep();
    refresh();
    for (final pick in switch (_place) {
      _Place.latest => const <int?>[],
      _Place.selection => [_pivot, currentMatch],
      _Place.match => [currentMatch, _pivot],
    }) {
      final at = pick == null ? -1 : indexOfSeq(pick);
      if (at >= 0 && lines[at].seq == pick) return showLine(pick!);
    }
    _follow();
    notifyListeners();
  }

  // --- Posisi baca -----------------------------------------------------------

  /// Selalu menampilkan baris terbaru.
  bool get following => _following;
  bool _following = true;

  _Place _place = _Place.latest;

  /// `seq` baris yang menjadi titik nol gulir selama tidak [following]. Yang
  /// lebih baru ditambahkan di bawahnya dan yang lama dibuang dari atas,
  /// jadi yang sedang dibaca tidak bergeser.
  int get anchor => _anchor;
  int _anchor = -1;

  /// Pindahkan titik nol tanpa memberi tahu (dipakai daftar saat menata).
  void moveAnchor(int seq) => _anchor = seq;

  /// Baris yang harus ditampilkan daftar saat [moves] naik atau saat dipasang
  /// lagi: `seq`-nya dan letak atasnya dari atas daftar (null = daftar yang
  /// memilih, dengan konteks di atasnya).
  ({int seq, double? top, bool match})? target;

  /// Berhenti mengikuti dan tampilkan baris [seq]. [match]: kecocokan cari di
  /// baris itu yang harus terlihat, tanpa menggulir bila sudah.
  void showLine(int seq, {bool match = false}) {
    _following = false;
    _anchor = seq;
    target = (seq: seq, top: null, match: match);
    _moves++;
    notifyListeners();
  }

  /// Naik setiap kali daftar harus melompat ke [target] atau baris terbaru.
  int get moves => _moves;
  int _moves = 0;

  void stopFollowing() {
    if (!_following || lines.isEmpty) return;
    cancelStep();
    _following = false;
    _anchor = lines.last.seq;
    notifyListeners();
  }

  void _follow() {
    cancelStep();
    _following = true;
    target = null;
    _moves++;
  }

  /// Pengguna meminta baris terbaru.
  void follow() {
    _place = _Place.latest;
    _follow();
    notifyListeners();
  }

  /// Penyangga dikosongkan.
  void _restartView() {
    _selected.clear();
    _pivot = null;
    _current = null;
    _place = _Place.latest;
    _follow();
  }

  /// Indeks baris pertama di [lines] dengan seq >= [seq].
  int indexOfSeq(int seq) {
    final l = lines;
    var lo = 0, hi = l.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      l[mid].seq < seq ? lo = mid + 1 : hi = mid;
    }
    return lo < l.length ? lo : -1;
  }

  // --- Pilihan baris ---------------------------------------------------------

  final _selected = <int>{};
  int? _pivot;

  bool isSelected(LogLine l) => _selected.contains(l.seq);

  /// Yang terpilih DAN sedang tampil.
  List<LogLine> get selection => _selected.isEmpty
      ? const []
      : [
          for (final l in lines)
            if (_selected.contains(l.seq)) l,
        ];

  /// Baris terpilih yang sudah dibuang karena batas penyangga.
  int get lostSelection {
    final oldest = log.buffer.oldestSeq;
    return _selected.where((s) => s < oldest).length;
  }

  /// Klik pada [l]; [extend] = shift, [toggle] = ⌘.
  void select(LogLine l, {bool extend = false, bool toggle = false}) {
    cancelStep();
    _place = _Place.selection;
    final pivot = _pivot;
    if (extend && pivot != null) {
      final lo = math.min(pivot, l.seq), hi = math.max(pivot, l.seq);
      _selected
        ..clear()
        ..addAll([
          for (final x in lines)
            if (x.seq >= lo && x.seq <= hi) x.seq,
        ]);
    } else if (toggle) {
      if (!_selected.remove(l.seq)) _selected.add(l.seq);
      _pivot = l.seq;
    } else {
      final only = _selected.length == 1 && _selected.contains(l.seq);
      _selected.clear();
      _pivot = only ? null : l.seq;
      if (!only) _selected.add(l.seq);
    }
    notifyListeners();
  }

  void clearSelection() {
    _selected.clear();
    _pivot = null;
    notifyListeners();
  }

  // --- Teks ------------------------------------------------------------------

  static String _two(int v) => v.toString().padLeft(2, '0');

  /// Waktu setempat baris [l]; '' bila tidak ada.
  String clockOf(LogLine l) {
    final t = l.time?.toLocal();
    if (t == null) return '';
    return '${_showDate ? '${_two(t.day)}/${_two(t.month)} ' : ''}'
        '${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}.'
        '${t.millisecond.toString().padLeft(3, '0')}';
  }

  static String textOf(LogLine l) => l.isMarker ? '— ${l.text} —' : l.text;

  /// [picked] untuk papan klip: teks persis seperti yang ditampilkan; waktu
  /// ikut bila sedang ditampilkan, asalnya bila lebih dari satu sumber.
  String copyText(List<LogLine> picked) {
    final many =
        picked.isNotEmpty &&
        picked.any((l) => !identical(l.source, picked.first.source));
    return [
      for (final l in picked)
        [
          if (_settings.timestamps && l.nanos != null) clockOf(l),
          if (many) labelOf(l.source),
          textOf(l),
        ].join('  '),
    ].join('\n');
  }
}

class _Never implements Listenable {
  const _Never();
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
}
