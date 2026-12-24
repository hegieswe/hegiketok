/// Edit YAML satu objek (spec 7.2, bagian 12): dasar edit dari objek mentah,
/// pemeriksaan hasil edit, dan JSON merge patch yang dikirim.
///
/// Patch dihitung dari [EditBase.shown] (yang dilihat pengguna) ke hasil
/// edit, jadi bagian yang disembunyikan (managedFields, anotasi
/// last-applied, `status`, nilai Secret yang tidak diubah) tidak pernah ikut
/// terkirim dan tidak tertimpa. `metadata.resourceVersion` yang dimuat selalu
/// ikut sebagai kunci optimis: objek yang berubah di server sejak dimuat
/// ditolak (409).
library;

import 'dart:convert';

import 'package:yaml/yaml.dart';

import 'action_runner.dart';
import 'kube_client.dart';
import 'kube_yaml.dart';
import 'line_diff.dart';
import 'protection.dart';

/// Batas ukuran YAML yang bisa diedit di app.
const int kEditMaxBytes = 1024 * 1024;

/// Pengganti nilai Secret yang diubah atau baru di diff dan tampilan.
const String kSecretChanged = '‹nilai diubah›';

const _lastApplied = 'kubectl.kubernetes.io/last-applied-configuration';

/// Titik awal edit: objek mentah tanpa managedFields, anotasi last-applied,
/// dan `status`; nilai Secret (jenis `Secret` dari grup mana pun) diganti
/// [kMaskedValue].
class EditBase {
  EditBase.fromRaw(
    Map<String, dynamic> raw, {
    String? apiVersion,
    String? kind,
  }) : this._(
         _shownOf(raw, apiVersion, kind),
         hiddenAnnotations: _hasLastApplied(raw),
       );

  EditBase._(this.shown, {required this.hiddenAnnotations})
    : text = toYaml(shown),
      resourceVersion = _meta(shown, 'resourceVersion') ?? '',
      secret = isSecret(
        apiVersion: '${shown['apiVersion'] ?? ''}',
        kind: '${shown['kind'] ?? ''}',
      );

  /// Objek yang dilihat dan diedit pengguna. Jangan diubah.
  final Map<String, dynamic> shown;

  /// `metadata.annotations` di server memuat anotasi yang tidak tampil
  /// (last-applied). Menghapus seluruh blok anotasi lalu tidak boleh menjadi
  /// `annotations: null`, yang ikut menghapus anotasi tersembunyi itu.
  final bool hiddenAnnotations;

  static bool _hasLastApplied(Map<String, dynamic> raw) {
    final m = raw['metadata'];
    final a = m is Map ? m['annotations'] : null;
    return a is Map && a.containsKey(_lastApplied);
  }

  /// [shown] sebagai YAML: isi awal editor.
  final String text;

  /// `metadata.resourceVersion` saat dimuat; ikut di setiap patch.
  final String resourceVersion;

  /// Objeknya Secret: nilai `data`/`stringData` tersamar.
  final bool secret;

  /// Secret bawaan Kubernetes: nilai `data` wajib base64.
  bool get coreSecret => secret && shown['apiVersion'] == 'v1';

  String get name => _meta(shown, 'name') ?? '';
  String? get namespace => _meta(shown, 'namespace');

  /// Alasan objek ini tidak bisa diedit di app; null = bisa. Tanpa
  /// resourceVersion, patch tidak bisa dikunci ke versi yang dilihat.
  late final String? refusal = utf8.encode(text).length > kEditMaxBytes
      ? _tooLarge
      : resourceVersion.isEmpty
      ? _noVersion
      : null;

  /// Kunci anotasi yang nilainya tersamar (memuat salinan isi Secret).
  late final Set<String> maskedAnnotations = {
    if ((shown['metadata'] as Map?)?['annotations'] case final Map a)
      for (final e in a.entries)
        if (e.value == kMaskedValue) '${e.key}',
  };

  static Map<String, dynamic> _shownOf(
    Map<String, dynamic> raw,
    String? apiVersion,
    String? kind,
  ) {
    final api = raw['apiVersion'] ?? apiVersion;
    final k = raw['kind'] ?? kind;
    final o = <String, dynamic>{
      'apiVersion': ?api,
      'kind': ?k,
      for (final e in raw.entries)
        if (!const {'apiVersion', 'kind', 'status'}.contains(e.key))
          e.key: e.value,
    };
    final masked = isSecret(apiVersion: '${api ?? ''}', kind: '${k ?? ''}')
        ? maskSecret(o)
        : o;
    // Salinan dalam: tidak ada peta yang dipakai bersama input.
    return jsonDecode(jsonEncode(withoutManagedFields(masked)))
        as Map<String, dynamic>;
  }
}

const _noVersion =
    'Objek ini tidak membawa metadata.resourceVersion, jadi perubahan tidak '
    'bisa dikunci ke versi yang Anda lihat. Pakai kubectl edit dari '
    'terminal.';

const _tooLarge =
    'YAML objek ini lebih dari 1 MB, terlalu besar untuk diedit di sini. '
    'Pakai kubectl edit dari terminal.';

String? _meta(Map<String, dynamic> o, String field) {
  final m = o['metadata'];
  final v = m is Map ? m[field] : null;
  return v is String ? v : null;
}

/// Hasil [checkEdit].
sealed class EditCheck {
  const EditCheck();
}

/// Siap dikirim.
class EditOk extends EditCheck {
  EditOk(
    this.patch, {
    this.display = '',
    this.secretChanges = const [],
    this.replacesLists = false,
    this._sent = const [],
  });

  /// JSON merge patch, termasuk `metadata.resourceVersion`.
  final Map<String, dynamic> patch;

  /// Hasil edit sebagai YAML yang aman ditampilkan: nilai Secret yang baru
  /// atau diubah diganti [kSecretChanged]. Untuk diff terhadap
  /// [EditBase.text].
  final String display;

  /// Perubahan Secret per kunci tanpa nilainya, mis.
  /// `data.password: nilai diubah`.
  final List<String> secretChanges;

  /// Patch memuat daftar, yang menggantikan daftar di server utuh.
  final bool replacesLists;

  /// Nilai Secret yang dikirim, hanya untuk [redact].
  final List<String> _sent;

  /// [text] (mis. pesan server atau webhook) dengan nilai Secret yang
  /// dikirim, dan bentuk terdekodenya, diganti [kMaskedValue].
  ///
  /// Nilai pendek (kurang dari 4 karakter) hanya diganti bila berdiri
  /// sendiri, bukan potongan kata, supaya pesannya tetap terbaca.
  String redact(String text) {
    var out = text;
    for (final v in _sent) {
      out = v.length >= 4
          ? out.replaceAll(v, kMaskedValue)
          : out.replaceAll(
              RegExp(
                '(?<![A-Za-z0-9])${RegExp.escape(v)}(?![A-Za-z0-9])',
              ),
              kMaskedValue,
            );
    }
    return out;
  }

  @override
  String toString() => 'EditOk(${patch.keys.toList()})';
}

/// Teks tidak bisa dikirim; [line] (mulai 1) bila diketahui.
class EditInvalid extends EditCheck {
  const EditInvalid(this.message, [this.line]);
  final String message;
  final int? line;

  @override
  String toString() => 'EditInvalid($line: $message)';
}

/// [field] tidak boleh diubah lewat edit.
class EditForbidden extends EditCheck {
  const EditForbidden(this.field);
  final String field;

  String get message => switch (field) {
    'status' =>
      'Field status diatur oleh controller dan tidak bisa diubah lewat '
          'edit. Hapus bagian status, lalu simpan lagi.',
    'metadata.managedFields' =>
      'Field metadata.managedFields diatur server dan tidak bisa diubah. '
          'Hapus bagian itu, lalu simpan lagi.',
    _ when field.startsWith('metadata.annotations') =>
      'Anotasi $_lastApplied milik kubectl apply dan tidak bisa diubah di '
          'sini. Hapus baris itu, lalu simpan lagi.',
    _ =>
      'Field $field tidak bisa diubah lewat edit: ganti berarti objek lain. '
          'Kembalikan seperti semula.',
  };

  @override
  String toString() => 'EditForbidden($field)';
}

/// Tidak ada yang berubah.
class EditUnchanged extends EditCheck {
  const EditUnchanged();
}

/// Periksa [edited] terhadap [base]: YAML sah, field identitas tidak
/// berubah, nilai Secret sah dan penandanya tidak dikirim. Hasilnya JSON
/// merge patch dari [EditBase.shown] ke hasil edit, ditambah
/// `metadata.resourceVersion` dari [base].
EditCheck checkEdit(EditBase base, String edited) {
  if (utf8.encode(edited).length > kEditMaxBytes) {
    return const EditInvalid(
      'Isinya lebih dari 1 MB, terlalu besar untuk disimpan dari sini. '
      'Pakai kubectl edit dari terminal.',
    );
  }
  final YamlNode root;
  try {
    root = loadYamlNode(edited);
  } on YamlException catch (e) {
    final at = e.span?.start;
    return EditInvalid(
      'YAML tidak sah: ${e.message}',
      at == null ? null : at.line + 1,
    );
  } on FormatException catch (e) {
    return EditInvalid('YAML tidak sah: ${e.message}');
  }
  if (root is! YamlMap) {
    return EditInvalid(
      'Isinya harus satu objek YAML (kunci: nilai), seperti semula.',
      _line(root) ?? 1,
    );
  }
  final Map<String, dynamic> obj;
  try {
    obj = _plain(root) as Map<String, dynamic>;
  } on EditInvalid catch (e) {
    return e;
  }

  // Field identitas.
  final shown = base.shown;
  for (final path in const [
    ['apiVersion'],
    ['kind'],
    ['metadata', 'name'],
    ['metadata', 'namespace'],
    ['metadata', 'uid'],
  ]) {
    if (!_eq(_at(shown, path), _at(obj, path))) {
      return EditForbidden(path.join('.'));
    }
  }
  final meta = obj['metadata'];
  if (meta is! Map<String, dynamic>) {
    return const EditForbidden('metadata.name');
  }
  // resourceVersion di teks diabaikan: yang dikirim selalu milik [base],
  // versi yang dipakai menghitung diff yang dilihat pengguna. Teks yang
  // dibandingkan ulang setelah konflik masih memuat versi lama.
  if (base.resourceVersion.isEmpty) {
    meta.remove('resourceVersion');
  } else {
    meta['resourceVersion'] = base.resourceVersion;
  }
  // generation juga milik server: yang lama di teks (setelah dibandingkan
  // ulang) tidak boleh menjadi selisih atau ikut terkirim.
  final generation = (shown['metadata'] as Map?)?['generation'];
  if (generation == null) {
    meta.remove('generation');
  } else {
    meta['generation'] = generation;
  }
  if (obj.containsKey('status')) return const EditForbidden('status');
  if (meta.containsKey('managedFields')) {
    return const EditForbidden('metadata.managedFields');
  }
  final ann = meta['annotations'];
  if (ann is Map && ann.containsKey(_lastApplied)) {
    return const EditForbidden('metadata.annotations.$_lastApplied');
  }

  if (base.secret) {
    if (_checkSecret(base, obj, root) case final problem?) return problem;
  }

  final patch = _mergeDiff(shown, obj);
  // Peta yang anaknya disembunyikan tidak pernah dihapus utuh: hanya kunci
  // yang dilihat pengguna yang jadi null. Satu-satunya peta seperti itu yang
  // bisa dihapus adalah metadata.annotations (status dan managedFields ada
  // di akar dan di metadata, yang tidak bisa dihapus: metadata.name wajib).
  if (base.hiddenAnnotations && patch['metadata'] is Map) {
    final pm = patch['metadata'] as Map<String, dynamic>;
    if (pm.containsKey('annotations')) {
      final a = pm['annotations'];
      if (a == null) {
        final seen = (shown['metadata'] as Map?)?['annotations'];
        pm['annotations'] = {
          if (seen is Map)
            for (final k in seen.keys) '$k': null,
        };
        if ((pm['annotations'] as Map).isEmpty) pm.remove('annotations');
        if (pm.isEmpty) patch.remove('metadata');
      } else if (a is! Map) {
        return EditInvalid(
          'metadata.annotations harus berupa daftar kunci: nilai. Hapus '
          'kuncinya satu per satu untuk menghapus anotasi.',
          _lineOfPath(root, 'metadata.annotations'),
        );
      }
    }
  }
  if (patch.isEmpty) return const EditUnchanged();
  if (_markerAt(patch, '') case final path?) {
    return EditInvalid(
      'Penanda $kMaskedValue tidak bisa disimpan sebagai nilai ($path). '
      'Ketik nilai yang sebenarnya, atau kembalikan seperti semula.',
      _lineOfPath(root, path),
    );
  }
  patch['metadata'] = {
    ...?(patch['metadata'] as Map?)?.cast<String, dynamic>(),
    'resourceVersion': base.resourceVersion,
  };

  final secretChanges = base.secret ? _secretChanges(shown, obj) : <String>[];
  return EditOk(
    patch,
    display: toYaml(
      base.secret ? _redacted(shown, obj, base.maskedAnnotations) : obj,
    ),
    secretChanges: secretChanges,
    replacesLists: _hasList(patch),
    sent: base.secret ? _sentValues(patch, base.maskedAnnotations) : const [],
  );
}

/// Spec aksi untuk menyimpan [ok]: merge patch lewat `ActionRunner` (aksi
/// pengubah, verb `patch`), dengan diff baris untuk dialognya. [refreshed]:
/// diff-nya dihitung ulang terhadap versi server terbaru setelah konflik.
KubeActionSpec editSpec(
  KubeResourceType type,
  EditBase base,
  EditOk ok, {
  bool refreshed = false,
}) {
  final what = '${type.kind} ${base.name}';
  return KubeActionSpec(
    action: KubeAction.mutate,
    verb: 'patch',
    type: type,
    namespace: base.namespace,
    name: base.name,
    title: 'Simpan YAML $what',
    summary:
        'Hanya bagian yang berubah yang dikirim (merge patch). Bila $what '
        'sudah berubah di server sejak dimuat, server menolaknya dan tidak '
        'ada yang diubah.',
    details: [
      if (refreshed)
        'Objek berubah di server: diff di bawah dibandingkan dengan versi '
            'terbarunya.',
      if (ok.replacesLists)
        'Daftar yang diubah (mis. containers, ports) dikirim utuh dan '
            'menggantikan daftar di server.',
      ...ok.secretChanges,
    ],
    diff: diffLines(base.text, ok.display),
    logNote: ok.secretChanges.isEmpty ? null : ok.secretChanges.join('; '),
    redact: base.secret ? ok.redact : null,
    build: () => MutationRequest.patch(
      type,
      namespace: base.namespace,
      name: base.name,
      body: ok.patch,
    ),
  );
}

/// Spec untuk memeriksa apakah objek boleh diedit (tingkat, mode global,
/// RBAC `patch`) tanpa isi patch yang sebenarnya. Tidak pernah dijalankan.
KubeActionSpec editProbeSpec(
  KubeResourceType type, {
  String? namespace,
  required String name,
}) => KubeActionSpec(
  action: KubeAction.mutate,
  verb: 'patch',
  type: type,
  namespace: namespace,
  name: name,
  title: 'Edit YAML ${type.kind} $name',
  summary: '',
  build: () => MutationRequest.patch(
    type,
    namespace: namespace,
    name: name,
    body: const <String, dynamic>{},
    // Tidak pernah dikirim: hanya untuk tingkat dan RBAC.
    unconditional: true,
  ),
);

// ------------------------------------------------------------------ bantuan

/// YAML → nilai JSON biasa. Kunci skalar jadi teks (seperti kubectl);
/// kunci null atau koleksi ditolak.
Object? _plain(YamlNode n) {
  if (n is YamlMap) {
    final out = <String, dynamic>{};
    for (final e in n.nodes.entries) {
      final keyNode = e.key as YamlNode;
      final k = keyNode.value;
      if (k == null || k is Map || k is List) {
        throw EditInvalid(
          'Kunci harus berupa teks.',
          keyNode.span.start.line + 1,
        );
      }
      out['$k'] = _plain(e.value);
    }
    return out;
  }
  if (n is YamlList) return [for (final c in n.nodes) _plain(c)];
  // `0400` dibaca 400 di sini (YAML 1.2) tetapi 256 oleh kubectl (YAML
  // 1.1): mode berkas seperti defaultMode akan berubah diam-diam.
  if (n is YamlScalar &&
      n.style == ScalarStyle.PLAIN &&
      n.value is int &&
      _leadingZero.hasMatch(n.span.text)) {
    throw EditInvalid(
      'Angka berawalan 0 (${n.span.text}) ambigu: kubectl membacanya sebagai '
      'oktal, di sini desimal. Tulis angka desimalnya (mis. 256 untuk 0400) '
      'atau beri tanda kutip bila memang teks.',
      n.span.start.line + 1,
    );
  }
  return n.value;
}

final _leadingZero = RegExp(r'^[-+]?0[0-9]+$');

int? _line(YamlNode n) => n.span.start.line + 1;

/// Baris nilai di [path] (`a.b.c`; kunci bertitik tidak dipisah benar, cukup
/// untuk penunjuk).
int? _lineOfPath(YamlNode root, String path) {
  YamlNode? n = root;
  int? line;
  for (final part in path.split('.')) {
    if (n is! YamlMap) break;
    YamlNode? next;
    for (final e in n.nodes.entries) {
      if ('${(e.key as YamlNode).value}' == part) {
        next = e.value;
        line = (e.key as YamlNode).span.start.line + 1;
      }
    }
    if (next == null) break;
    n = next;
  }
  return line;
}

Object? _at(Map<String, dynamic> o, List<String> path) {
  Object? v = o;
  for (final p in path) {
    if (v is! Map) return null;
    v = v[p];
  }
  return v;
}

bool _eq(Object? a, Object? b) {
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final k in a.keys) {
      if (!b.containsKey(k) || !_eq(a[k], b[k])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_eq(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is num && b is num) return a == b;
  return a == b;
}

/// JSON merge patch (RFC 7386) dari [a] ke [b]: kunci yang hilang → null,
/// peta dibandingkan per kunci, selain itu (termasuk daftar) diganti utuh.
Map<String, dynamic> _mergeDiff(Map a, Map b) {
  final out = <String, dynamic>{};
  for (final k in a.keys) {
    if (!b.containsKey(k)) out['$k'] = null;
  }
  for (final e in b.entries) {
    final k = '${e.key}';
    final v = e.value;
    if (!a.containsKey(k)) {
      if (v != null) out[k] = v;
      continue;
    }
    final old = a[k];
    if (_eq(old, v)) continue;
    if (old is Map && v is Map) {
      final sub = _mergeDiff(old, v);
      if (sub.isNotEmpty) out[k] = sub;
    } else {
      out[k] = v;
    }
  }
  return out;
}

/// Jalur pertama dalam [v] yang berisi [kMaskedValue] persis.
String? _markerAt(Object? v, String path) {
  if (v == kMaskedValue) return path.isEmpty ? '(akar)' : path;
  if (v is Map) {
    for (final e in v.entries) {
      final p = path.isEmpty ? '${e.key}' : '$path.${e.key}';
      if (_markerAt(e.value, p) case final hit?) return hit;
    }
  }
  if (v is List) {
    for (var i = 0; i < v.length; i++) {
      if (_markerAt(v[i], '$path[$i]') case final hit?) return hit;
    }
  }
  return null;
}

bool _hasList(Object? v) =>
    v is List || (v is Map && v.values.any(_hasList));

final _base64 = RegExp(
  r'^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$',
);

const _secretFields = ['data', 'stringData'];

/// Nilai Secret yang diubah: wajib teks, `data` Secret bawaan wajib base64,
/// dan penanda hanya boleh tetap di kunci yang memang tersamar. Pesannya
/// tidak pernah memuat nilainya.
EditInvalid? _checkSecret(
  EditBase base,
  Map<String, dynamic> obj,
  YamlMap root,
) {
  for (final field in _secretFields) {
    final v = obj[field];
    final old = base.shown[field];
    if (v == null || _eq(v, old)) continue;
    if (v is! Map) {
      if (!base.coreSecret) continue;
      return EditInvalid(
        '$field harus berupa daftar kunci: nilai.',
        _lineOfPath(root, field),
      );
    }
    for (final e in v.entries) {
      final k = e.key;
      final val = e.value;
      final line = _lineOfPath(root, '$field.$k');
      final untouched =
          old is Map && old[k] == kMaskedValue && val == kMaskedValue;
      if (untouched) continue;
      if (val == kMaskedValue) {
        return EditInvalid(
          '$field.$k berisi penanda $kMaskedValue, bukan nilai. Ketik nilai '
          'yang sebenarnya, atau hapus kuncinya.',
          line,
        );
      }
      if (!base.coreSecret) continue;
      if (val is! String) {
        return EditInvalid(
          'Nilai $field.$k harus teks. Beri tanda kutip, mis. "123".',
          line,
        );
      }
      if (field == 'data' &&
          !_base64.hasMatch(val.replaceAll(RegExp(r'[\r\n]'), ''))) {
        return EditInvalid(
          'Nilai data.$k bukan base64 yang sah. Isi data harus base64; '
          'untuk teks biasa pakai stringData.',
          line,
        );
      }
    }
  }
  return null;
}

/// Perubahan Secret per kunci, tanpa nilai.
List<String> _secretChanges(Map<String, dynamic> shown, Map obj) {
  final out = <String>[];
  for (final field in _secretFields) {
    final old = shown[field];
    final v = obj[field];
    if (_eq(old, v)) continue;
    if (old is Map && v is Map) {
      for (final k in old.keys) {
        if (!v.containsKey(k)) out.add('$field.$k: kunci dihapus');
      }
      for (final e in v.entries) {
        if (!old.containsKey(e.key)) {
          out.add('$field.${e.key}: kunci baru');
        } else if (!_eq(old[e.key], e.value)) {
          out.add('$field.${e.key}: nilai diubah');
        }
      }
    } else if (v == null) {
      out.add('$field: semua kunci dihapus');
    } else if (old == null && v is Map) {
      for (final k in v.keys) {
        out.add('$field.$k: kunci baru');
      }
    } else {
      out.add('$field: nilai diubah');
    }
  }
  return out;
}

/// [obj] dengan nilai Secret yang baru atau diubah diganti [kSecretChanged],
/// juga anotasi [masked] (tersamar di dasar) yang diketik ulang.
Map<String, dynamic> _redacted(
  Map<String, dynamic> shown,
  Map obj,
  Set<String> masked,
) {
  final out = Map<String, dynamic>.of(obj.cast<String, dynamic>());
  final meta = obj['metadata'];
  if (masked.isNotEmpty && meta is Map) {
    if (meta['annotations'] case final Map ann) {
      out['metadata'] = {
        ...meta.cast<String, dynamic>(),
        'annotations': {
          for (final e in ann.entries)
            e.key: masked.contains('${e.key}') && e.value != kMaskedValue
                ? kSecretChanged
                : e.value,
        },
      };
    }
  }
  for (final field in _secretFields) {
    final v = obj[field];
    final old = shown[field];
    if (v is Map) {
      out[field] = {
        for (final e in v.entries)
          e.key: old is Map && old[e.key] == kMaskedValue &&
                  e.value == kMaskedValue
              ? kMaskedValue
              : kSecretChanged,
      };
    } else if (v != null && !_eq(v, old)) {
      out[field] = kSecretChanged;
    }
  }
  return out;
}

/// Nilai Secret di [patch] (juga anotasi [masked] yang diketik ulang) dan
/// bentuk terdekodenya, untuk [EditOk.redact]. Yang terpanjang dulu, supaya
/// potongan tidak menyisakan sebagian nilai.
List<String> _sentValues(Map<String, dynamic> patch, Set<String> masked) {
  final out = <String>{};
  void add(String s) {
    for (final t in {s, s.trim()}) {
      if (t.isEmpty) continue;
      out.add(t);
      final quoted = jsonEncode(t);
      out.add(quoted.substring(1, quoted.length - 1));
    }
  }

  void walk(Object? v) {
    if (v is String) {
      add(v);
      try {
        add(utf8.decode(base64.decode(v.replaceAll(RegExp(r'[\r\n]'), ''))));
      } on FormatException {
        // Bukan base64: cukup bentuk aslinya.
      }
    } else if (v is Map) {
      v.values.forEach(walk);
    } else if (v is List) {
      v.forEach(walk);
    }
  }

  for (final field in _secretFields) {
    walk(patch[field]);
  }
  if ((patch['metadata'] as Map?)?['annotations'] case final Map ann) {
    for (final e in ann.entries) {
      if (masked.contains('${e.key}')) walk(e.value);
    }
  }
  return out.toList()..sort((a, b) => b.length.compareTo(a.length));
}
