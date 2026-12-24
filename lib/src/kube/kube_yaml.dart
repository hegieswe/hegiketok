/// Tampilan YAML untuk objek Kubernetes: emitter, pembuang noise, dan
/// penyamaran nilai Secret. Dart murni, tanpa dependensi luar.
library;

import 'dart:convert';

const String kMaskedValue = '••••••';
const String _lastApplied = 'kubectl.kubernetes.io/last-applied-configuration';

/// Menulis [value] sebagai YAML (urutan kunci dipertahankan). Hasilnya dapat
/// dibaca kembali oleh `loadYaml` menjadi nilai yang sama.
String toYaml(Object? value) {
  final lines = _node(value, 0);
  return '${lines.join('\n')}\n';
}

/// Salinan [obj] tanpa `metadata.managedFields` dan anotasi
/// `kubectl.kubernetes.io/last-applied-configuration`. Input tidak diubah.
Map<String, dynamic> withoutManagedFields(Map<String, dynamic> obj) {
  final out = Map<String, dynamic>.of(obj);
  final md = obj['metadata'];
  if (md is Map) {
    final m = Map<String, dynamic>.of(md.cast<String, dynamic>());
    m.remove('managedFields');
    _dropLastApplied(m);
    out['metadata'] = m;
  }
  return out;
}

void _dropLastApplied(Map<String, dynamic> metadata) {
  final ann = metadata['annotations'];
  if (ann is Map) {
    final a = Map<String, dynamic>.of(ann.cast<String, dynamic>())
      ..remove(_lastApplied);
    if (a.isEmpty) {
      metadata.remove('annotations');
    } else {
      metadata['annotations'] = a;
    }
  }
}

/// Salinan [secret] dengan semua nilai `data`/`stringData` (apa pun tipenya)
/// dan anotasi yang memuat isinya (mis. last-applied) diganti `••••••`. Input tidak diubah.
Map<String, dynamic> maskSecret(Map<String, dynamic> secret) {
  final out = Map<String, dynamic>.of(secret);
  for (final field in const ['data', 'stringData']) {
    final v = secret[field];
    if (v is Map) {
      out[field] = {for (final k in v.keys) k: kMaskedValue};
    } else if (v != null) {
      out[field] = kMaskedValue;
    }
  }
  final md = secret['metadata'];
  if (md is Map) {
    final m = Map<String, dynamic>.of(md.cast<String, dynamic>());
    final ann = m['annotations'];
    if (ann is Map && ann.isNotEmpty) {
      final values = _secretValues(secret);
      m['annotations'] = {
        for (final e in ann.entries)
          e.key: _carriesSecret(e.key, e.value, values)
              ? kMaskedValue
              : e.value,
      };
    }
    out['metadata'] = m;
  }
  return out;
}

/// Anotasi yang menyimpan salinan objek utuh (termasuk `data`).
const _wholeObjectAnnotations = {
  _lastApplied,
  'kapp.k14s.io/original',
  'objectset.rio.cattle.io/applied',
};

/// Kunci `data:`/`stringData:` dalam JSON atau YAML, juga yang ter-escape di
/// dalam string lain.
final _dataField = RegExp(
  r"""(?:^|\\n|[\s"'{,])(?:data|stringData)\\*["']?\s*:""",
  multiLine: true,
);

/// Nilai lebih pendek dari ini hanya dicocokkan utuh: potongan pendek ada di
/// mana-mana.
const _minPartial = 4;

/// Semua bentuk nilai [secret] yang tidak boleh lolos lewat anotasi: base64
/// apa adanya, teks terdekode (dengan/tanpa baris baru di ujung), dan bentuk
/// ter-escape JSON. Hanya untuk dicocokkan; tidak pernah ditampilkan.
Set<String> _secretValues(Map<String, dynamic> secret) {
  final out = <String>{};
  void add(String v) {
    for (final t in {v, v.trim()}) {
      if (t.isEmpty) continue;
      final quoted = jsonEncode(t);
      out
        ..add(t)
        ..add(quoted.substring(1, quoted.length - 1));
    }
  }

  final data = secret['data'];
  if (data is Map) {
    for (final v in data.values.whereType<String>()) {
      add(v);
      try {
        add(utf8.decode(base64.decode(v)));
      } on FormatException {
        // Biner atau base64 rusak: cukup bentuk mentahnya.
      }
    }
  }
  final plain = secret['stringData'];
  if (plain is Map) plain.values.whereType<String>().forEach(add);
  return out;
}

/// Anotasi yang memuat isi Secret: dikenal namanya, berbentuk salinan objek
/// (JSON/YAML), atau mengandung salah satu [values].
bool _carriesSecret(Object? key, Object? value, Set<String> values) {
  if (_wholeObjectAnnotations.contains(key)) return true;
  // Nilai anotasi yang sah selalu string.
  if (value is! String) return false;
  if (_dataField.hasMatch(value)) return true;
  return values.contains(value.trim()) ||
      values.any((v) => v.length >= _minPartial && value.contains(v));
}

/// Salinan [obj] yang aman ditampilkan dan disalin: `apiVersion`/`kind`
/// dilengkapi (API server tidak menyertakannya di item LIST), managedFields
/// dan anotasi last-applied dibuang, dan Secret disamarkan. Input tidak
/// diubah; peta di dalamnya masih milik input — jangan diubah.
Map<String, dynamic> displayObject(
  Map<String, dynamic> obj, {
  required String apiVersion,
  required String kind,
}) {
  final o = <String, dynamic>{
    'apiVersion': apiVersion,
    'kind': kind,
    for (final e in obj.entries)
      if (e.key != 'apiVersion' && e.key != 'kind') e.key: e.value,
  };
  return withoutManagedFields(
    isSecret(apiVersion: apiVersion, kind: kind) ? maskSecret(o) : o,
  );
}

/// Objek yang nilainya disamarkan: jenis `Secret` dari grup API mana pun.
/// CRD bernama Secret (mis. milik operator vault) hampir pasti juga berisi
/// rahasia, jadi diputuskan dari jenisnya saja.
bool isSecret({required String apiVersion, required String kind}) =>
    kind == 'Secret';

// ---------------------------------------------------------------- emitter

/// Baris-baris YAML untuk [v] pada kolom [indent] (sudah berindentasi).
List<String> _node(Object? v, int indent) {
  final pad = ' ' * indent;
  if (v is Map && v.isNotEmpty) {
    return [
      for (final e in v.entries)
        ..._entry('${_key(e.key)}:', e.value, indent),
    ];
  }
  if (v is List && v.isNotEmpty) {
    return [for (final item in v) ..._entry('-', item, indent)];
  }
  // String multi-baris di tingkat atas dikutip (blok perlu induk).
  return ['$pad${_inline(v, allowBlock: false)}'];
}

/// Satu entri (`key:` atau `-`) pada kolom [indent].
List<String> _entry(String prefix, Object? v, int indent) {
  final pad = ' ' * indent;
  if ((v is Map && v.isNotEmpty) || (v is List && v.isNotEmpty)) {
    if (prefix == '-') {
      // "- key: value" / "- - x": baris pertama anak digabung ke penanda.
      final child = _node(v, indent + 2);
      return ['$pad- ${child.first.substring(indent + 2)}', ...child.skip(1)];
    }
    return ['$pad$prefix', ..._node(v, indent + 2)];
  }
  final s = _inline(v);
  if (s != null) return ['$pad$prefix $s'];
  return _block(v as String, indent + 2, '$pad$prefix ');
}

/// Bentuk satu baris untuk skalar/koleksi kosong; null bila perlu blok.
String? _inline(Object? v, {bool allowBlock = true}) {
  if (v == null) return 'null';
  if (v is bool) return '$v';
  if (v is int) return '$v';
  if (v is double) {
    if (v.isNaN) return '.nan';
    if (v.isInfinite) return v.isNegative ? '-.inf' : '.inf';
    return '$v';
  }
  if (v is Map) return '{}';
  if (v is List) return '[]';
  final s = v is String ? v : v.toString();
  if (allowBlock && s.contains('\n') && _blockable(s)) return null;
  return _scalar(s);
}

String _key(Object? k) {
  if (k is String) return _scalar(k);
  if (k == null) return 'null';
  if (k is num || k is bool) return '$k';
  return _quote(k.toString());
}

bool _blockable(String s) {
  if (s.startsWith('\n')) return false;
  if (s.trim().isEmpty) return false;
  for (final r in s.runes) {
    if (r == 0x0A) continue;
    if (r == 0x09) continue;
    if (_isSpecial(r)) return false;
  }
  for (final line in s.split('\n')) {
    // baris berisi spasi saja membingungkan penentuan indentasi
    if (line.isNotEmpty && line.trim().isEmpty) return false;
  }
  return true;
}

List<String> _block(String s, int contentIndent, String head) {
  final chomp = !s.endsWith('\n')
      ? '-'
      : (s.endsWith('\n\n') ? '+' : '');
  final body = s.endsWith('\n') ? s.substring(0, s.length - 1) : s;
  final lines = body.split('\n');
  final firstNonEmpty = lines.firstWhere((l) => l.isNotEmpty, orElse: () => '');
  final indicator = firstNonEmpty.startsWith(' ') ? '2' : '';
  final pad = ' ' * contentIndent;
  return [
    '$head|$indicator$chomp',
    for (final l in lines) l.isEmpty ? '' : '$pad$l',
  ];
}

bool _isSpecial(int r) =>
    r < 0x20 ||
    r == 0x7F ||
    (r >= 0x80 && r < 0xA0) ||
    r == 0x2028 ||
    r == 0x2029 ||
    r == 0xFEFF ||
    r == 0xFFFE ||
    r == 0xFFFF ||
    (r >= 0xD800 && r <= 0xDFFF);

String _scalar(String s) => _needsQuote(s) ? _quote(s) : s;

const _reserved = {
  'y', 'n', 'yes', 'no', 'on', 'off', 'true', 'false', 'null', '~', '=', '<<',
};

final _numberLike = [
  RegExp(r'^[-+]?(\d[\d_,]*)?\.?\d*([eE][-+]?\d+)?$'),
  RegExp(r'^[-+]?0[xX][0-9a-fA-F_]+$'),
  RegExp(r'^[-+]?0[oObB][0-9a-fA-F_]+$'),
  RegExp(r'^[-+]?\d+(:[0-5]?\d)+(\.\d*)?$'),
  RegExp(r'^[-+]?\.(inf|nan)$', caseSensitive: false),
  RegExp(r'^\d{4}-\d{1,2}-\d{1,2}'),
];

final _safeFirst = RegExp(r'^[A-Za-z0-9_/]|^[ -￿]');
final _safeRest = RegExp(r'^[A-Za-z0-9_ ./=+@(),:\- -￿]*$');

bool _needsQuote(String s) {
  if (s.isEmpty) return true;
  if (s != s.trim()) return true;
  if (_reserved.contains(s.toLowerCase())) return true;
  for (final r in s.runes) {
    // karakter kontrol/khusus dan di luar BMP selalu dikutip
    if (_isSpecial(r) || r > 0xFFFF) return true;
  }
  if (!_safeFirst.hasMatch(s)) return true;
  if (!_safeRest.hasMatch(s)) return true;
  if (s.endsWith(':') || s.contains(': ') || s.contains(' #')) return true;
  for (final re in _numberLike) {
    if (re.hasMatch(s)) return true;
  }
  return false;
}

String _quote(String s) {
  final b = StringBuffer('"');
  for (final r in s.runes) {
    switch (r) {
      case 0x22:
        b.write(r'\"');
      case 0x5C:
        b.write(r'\\');
      case 0x0A:
        b.write(r'\n');
      case 0x09:
        b.write(r'\t');
      case 0x0D:
        b.write(r'\r');
      case 0x00:
        b.write(r'\0');
      default:
        if (r < 0x20 || r == 0x7F) {
          b.write('\\x${r.toRadixString(16).padLeft(2, '0')}');
        } else if (_isSpecial(r)) {
          b.write('\\u${r.toRadixString(16).padLeft(4, '0')}');
        } else {
          b.writeCharCode(r);
        }
    }
  }
  return (b..write('"')).toString();
}
