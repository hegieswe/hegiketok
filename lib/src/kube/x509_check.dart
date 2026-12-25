// Pemeriksaan sertifikat server TLS di Dart sendiri, untuk satu keperluan:
// sertifikat API server yang ditolak macOS HANYA karena masa berlakunya di
// atas 825 hari, dan sidik jarinya sudah disematkan pengguna.
//
// Saat itu pemeriksaan bawaan platform dilewati (`onBadCertificate` menjawab
// true), jadi semua pemeriksaan lainnya diulang di sini dan harus lolos:
//
// - sertifikat ditandatangani langsung oleh sertifikat CA dari kubeconfig
//   (certificate-authority/-data), atau sertifikat itu sendiri ada di sana;
// - nama host atau alamat IP cocok dengan subjectAltName;
// - sertifikat dan CA-nya masih dalam masa berlaku;
// - kegunaan serverAuth tercantum, tidak ada ekstensi kritis yang tak dikenal,
//   algoritma dan panjang kunci yang lemah ditolak.
//
// Yang tidak didukung (rantai dengan perantara yang tidak ada di kubeconfig,
// RSA-PSS, Ed25519, name constraints, CA dari sistem) DITOLAK, bukan
// dilewati. Tidak ada yang ditulis ke log.
import 'dart:convert';
import 'dart:io' show InternetAddress;
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// Sidik jari SHA-256 [der], heksadesimal huruf besar dipisah titik dua.
String sha256Fingerprint(List<int> der) {
  final d = SHA256Digest().process(Uint8List.fromList(der));
  return [
    for (final b in d) b.toRadixString(16).padLeft(2, '0').toUpperCase(),
  ].join(':');
}

final _fingerprintShape = RegExp(r'^([0-9A-F]{2}:){31}[0-9A-F]{2}$');

/// [s] berbentuk keluaran [sha256Fingerprint].
bool isSha256Fingerprint(String s) => _fingerprintShape.hasMatch(s);

/// Semua sertifikat dalam [bytes] (PEM, satu atau lebih; atau satu DER).
/// Blok yang bukan CERTIFICATE diabaikan; yang rusak dilewati.
List<Uint8List> certificatesFrom(List<int> bytes) {
  if (bytes.isNotEmpty && bytes.first == 0x30) {
    return [Uint8List.fromList(bytes)];
  }
  final text = latin1.decode(bytes, allowInvalid: true);
  final out = <Uint8List>[];
  final block = RegExp(
    r'-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\s]*?)-----END CERTIFICATE-----',
  );
  for (final m in block.allMatches(text)) {
    try {
      out.add(base64.decode(m.group(1)!.replaceAll(RegExp(r'\s'), '')));
    } on FormatException {
      // dilewati
    }
  }
  return out;
}

/// Alasan [leafDer] TIDAK sah sebagai sertifikat server untuk [host] bila
/// aturan 825 hari diabaikan; null = sah. Lihat komentar di atas berkas.
///
/// [anchors]: sertifikat CA dari kubeconfig (DER). Kosong = tidak bisa
/// diperiksa (CA sistem), jadi ditolak.
String? verifyServerCertificate(
  List<int> leafDer,
  List<Uint8List> anchors, {
  required String host,
  DateTime? now,
}) {
  // Bita dari peer (bisa dari penyerang): apa pun yang dilempar pengurai
  // berakhir sebagai penolakan biasa, tidak pernah galat Dart mentah.
  try {
    return _verify(leafDer, anchors, host, now);
  } catch (_) {
    return 'sertifikat tidak terbaca';
  }
}

String? _verify(
  List<int> leafDer,
  List<Uint8List> anchors,
  String host,
  DateTime? now,
) {
  final t = (now ?? DateTime.now()).toUtc();
  final _Cert leaf;
  try {
    leaf = _Cert.parse(Uint8List.fromList(leafDer));
  } on FormatException {
    return 'sertifikat tidak terbaca';
  }
  if (t.isBefore(leaf.notBefore) || t.isAfter(leaf.notAfter)) {
    return 'di luar masa berlaku';
  }
  if (leaf.version != 3) return 'bukan sertifikat X.509 v3';
  final unknown = leaf.unknownCritical(_leafCritical);
  if (unknown != null) return 'ekstensi kritis tak dikenal $unknown';
  final eku = leaf.extendedKeyUsage;
  if (eku == null || !(eku.contains(_serverAuth) || eku.contains(_anyEku))) {
    return 'tanpa kegunaan serverAuth';
  }
  final ku = leaf.keyUsage;
  if (ku != null && !ku.digitalSignature && !ku.keyEncipherment) {
    return 'kegunaan kunci tidak mengizinkan TLS';
  }
  final weak = leaf.weakKey();
  if (weak != null) return weak;
  if (!hostMatches(leaf.dnsNames, leaf.ipAddresses, host)) {
    return 'nama "$host" tidak tercantum di sertifikat';
  }
  if (anchors.isEmpty) return 'tidak ada CA di kubeconfig';

  for (final a in anchors) {
    if (_bytesEqual(a, leaf.der)) return null; // sertifikat itu sendiri dipercaya
  }
  // Sertifikat CA bukan sertifikat server (kecuali ia sendiri di kubeconfig).
  if (leaf.isCA == true) return 'sertifikat CA, bukan sertifikat server';
  for (final a in anchors) {
    final _Cert ca;
    try {
      ca = _Cert.parse(a);
      if (!_bytesEqual(ca.subjectRaw, leaf.issuerRaw)) continue;
      if (t.isBefore(ca.notBefore) || t.isAfter(ca.notAfter)) continue;
      if (ca.isCA != true) continue;
      if (ca.keyUsage case final k? when !k.keyCertSign) continue;
      if (ca.hasExtension(_nameConstraints)) continue;
      if (ca.unknownCritical(_caCritical) != null) continue;
      if (ca.weakKey() != null) continue;
    } catch (_) {
      continue;
    }
    if (_signatureValid(leaf, ca)) return null;
  }
  return 'tidak ditandatangani CA di kubeconfig';
}

/// [host] (nama DNS atau alamat IP) tercantum di subjectAltName. Tanpa
/// cadangan ke CN, seperti macOS dan Go. Wildcard hanya sebagai label paling
/// kiri yang utuh, dan hanya mewakili satu label.
bool hostMatches(List<String> dnsNames, List<Uint8List> ips, String host) {
  var h = host.trim().toLowerCase();
  if (h.startsWith('[') && h.endsWith(']')) h = h.substring(1, h.length - 1);
  final ip = InternetAddress.tryParse(h);
  if (ip != null) {
    return ips.any((a) => _bytesEqual(a, ip.rawAddress));
  }
  if (h.endsWith('.')) h = h.substring(0, h.length - 1);
  if (h.isEmpty) return false;
  for (var n in dnsNames) {
    n = n.toLowerCase();
    if (n.endsWith('.')) n = n.substring(0, n.length - 1);
    if (n.startsWith('*.')) {
      final rest = n.substring(1); // ".example.com"
      final dot = h.indexOf('.');
      if (dot <= 0) continue;
      if ('.'.allMatches(rest).length < 2) continue; // bukan "*.com"
      if (h.substring(dot) == rest) return true;
    } else if (n == h) {
      return true;
    }
  }
  return false;
}

// ─────────────────────────────── X.509 ───────────────────────────────

const _serverAuth = '1.3.6.1.5.5.7.3.1';
const _anyEku = '2.5.29.37.0';
const _keyUsage = '2.5.29.15';
const _subjectAltName = '2.5.29.17';
const _basicConstraints = '2.5.29.19';
const _nameConstraints = '2.5.29.30';
const _extKeyUsage = '2.5.29.37';
const _leafCritical = {
  _keyUsage,
  _subjectAltName,
  _basicConstraints,
  _extKeyUsage,
};
const _caCritical = {
  _keyUsage,
  _basicConstraints,
  _extKeyUsage,
  '2.5.29.14', // subjectKeyIdentifier
  '2.5.29.35', // authorityKeyIdentifier
};

const _rsaEncryption = '1.2.840.113549.1.1.1';
const _ecPublicKey = '1.2.840.10045.2.1';

/// Kurva yang diterima → nama domain pointycastle.
const _curves = {
  '1.2.840.10045.3.1.7': 'secp256r1',
  '1.3.132.0.34': 'secp384r1',
  '1.3.132.0.35': 'secp521r1',
};

/// Algoritma tanda tangan → (kunci, digest, prefiks DigestInfo RSA).
const _signatures = {
  '1.2.840.113549.1.1.11': ('rsa', 'SHA-256', '0609608648016503040201'),
  '1.2.840.113549.1.1.12': ('rsa', 'SHA-384', '0609608648016503040202'),
  '1.2.840.113549.1.1.13': ('rsa', 'SHA-512', '0609608648016503040203'),
  '1.2.840.10045.4.3.2': ('ec', 'SHA-256', ''),
  '1.2.840.10045.4.3.3': ('ec', 'SHA-384', ''),
  '1.2.840.10045.4.3.4': ('ec', 'SHA-512', ''),
};

bool _signatureValid(_Cert leaf, _Cert ca) {
  final alg = _signatures[leaf.signatureOid];
  if (alg == null) return false;
  final (keyType, digest, prefix) = alg;
  try {
    if (keyType == 'rsa') {
      if (ca.keyOid != _rsaEncryption) return false;
      final key = ca.rsaKey();
      final signer = RSASigner(Digest(digest), prefix)
        ..init(false, PublicKeyParameter<RSAPublicKey>(key));
      return signer.verifySignature(leaf.tbs, RSASignature(leaf.signature));
    }
    if (ca.keyOid != _ecPublicKey) return false;
    final curve = _curves[ca.curveOid];
    if (curve == null) return false;
    final params = ECDomainParameters(curve);
    final q = params.curve.decodePoint(ca.keyBits);
    if (q == null || q.isInfinity) return false;
    final rs = _Der.whole(leaf.signature, 0x30).sequence();
    if (rs.length != 2) return false;
    final signer = ECDSASigner(Digest(digest))
      ..init(false, PublicKeyParameter<ECPublicKey>(ECPublicKey(q, params)));
    return signer.verifySignature(
      leaf.tbs,
      ECSignature(rs[0].integer(), rs[1].integer()),
    );
  } catch (_) {
    return false;
  }
}

class _KeyUsage {
  _KeyUsage(this.bits);
  final Uint8List bits;
  bool _bit(int i) =>
      bits.length > i ~/ 8 && bits[i ~/ 8] & (0x80 >> (i % 8)) != 0;
  bool get digitalSignature => _bit(0);
  bool get keyEncipherment => _bit(2);
  bool get keyCertSign => _bit(5);
}

class _Cert {
  _Cert._(this.der);

  final Uint8List der;
  late final Uint8List tbs;
  late final String signatureOid;
  late final Uint8List signature;
  late final int version;
  late final Uint8List issuerRaw;
  late final Uint8List subjectRaw;
  late final DateTime notBefore;
  late final DateTime notAfter;
  late final String keyOid;
  String? curveOid;
  late final Uint8List keyBits;
  final _ext = <String, (bool, Uint8List)>{};

  static _Cert parse(Uint8List der) {
    final c = _Cert._(der);
    final parts = _Der.whole(der, 0x30).sequence();
    if (parts.length != 3) throw const FormatException('sertifikat');
    final tbs = parts[0].expect(0x30);
    c.tbs = tbs.raw;
    final outerAlg = parts[1].expect(0x30);
    c.signatureOid = outerAlg.sequence().first.oid();
    c.signature = parts[2].bitString();

    final f = tbs.sequence();
    var i = 0;
    c.version = f[i].tag == 0xa0 ? f[i++].sequence().single.integer().toInt() + 1 : 1;
    i++; // serialNumber
    final innerAlg = f[i++];
    if (!_bytesEqual(innerAlg.raw, outerAlg.raw)) {
      throw const FormatException('algoritma tanda tangan tidak sama');
    }
    c.issuerRaw = f[i++].expect(0x30).raw;
    final validity = f[i++].expect(0x30).sequence();
    if (validity.length != 2) throw const FormatException('validity');
    c.notBefore = validity[0].time();
    c.notAfter = validity[1].time();
    c.subjectRaw = f[i++].expect(0x30).raw;
    final spki = f[i++].expect(0x30).sequence();
    final alg = spki[0].expect(0x30).sequence();
    c.keyOid = alg[0].oid();
    if (c.keyOid == _ecPublicKey && alg.length > 1 && alg[1].tag == 0x06) {
      c.curveOid = alg[1].oid();
    }
    c.keyBits = spki[1].bitString();
    for (; i < f.length; i++) {
      if (f[i].tag != 0xa3) continue;
      for (final e in f[i].sequence().single.expect(0x30).sequence()) {
        final p = e.expect(0x30).sequence();
        if (p.length < 2 || p.length > 3) {
          throw const FormatException('ekstensi');
        }
        final oid = p[0].oid();
        final critical = p.length == 3 && p[1].boolean();
        if (c._ext.containsKey(oid)) {
          throw const FormatException('ekstensi ganda');
        }
        c._ext[oid] = (critical, p.last.expect(0x04).value);
      }
    }
    return c;
  }

  bool hasExtension(String oid) => _ext.containsKey(oid);

  String? unknownCritical(Set<String> known) {
    for (final e in _ext.entries) {
      if (e.value.$1 && !known.contains(e.key)) return e.key;
    }
    return null;
  }

  Uint8List? _extValue(String oid) => _ext[oid]?.$2;

  List<String>? get extendedKeyUsage {
    final v = _extValue(_extKeyUsage);
    if (v == null) return null;
    return [for (final o in _Der.whole(v, 0x30).sequence()) o.oid()];
  }

  _KeyUsage? get keyUsage {
    final v = _extValue(_keyUsage);
    return v == null
        ? null
        : _KeyUsage(_Der.whole(v, 0x03).bitString(allowUnused: true));
  }

  bool? get isCA {
    final v = _extValue(_basicConstraints);
    if (v == null) return null;
    final s = _Der.whole(v, 0x30).sequence();
    return s.isNotEmpty && s[0].tag == 0x01 && s[0].boolean();
  }

  List<_Der> get _altNames {
    final v = _extValue(_subjectAltName);
    return v == null ? const [] : _Der.whole(v, 0x30).sequence();
  }

  List<String> get dnsNames => [
    for (final n in _altNames)
      if (n.tag == 0x82) ascii.decode(n.value, allowInvalid: false),
  ];

  List<Uint8List> get ipAddresses => [
    for (final n in _altNames)
      if (n.tag == 0x87) n.value,
  ];

  RSAPublicKey rsaKey() {
    final s = _Der.whole(keyBits, 0x30).sequence();
    if (s.length != 2) throw const FormatException('kunci RSA');
    return RSAPublicKey(s[0].integer(), s[1].integer());
  }

  /// Alasan kunci ini terlalu lemah (aturan macOS), atau null.
  String? weakKey() {
    if (keyOid == _rsaEncryption) {
      return rsaKey().modulus!.bitLength < 2048 ? 'kunci RSA < 2048 bit' : null;
    }
    if (keyOid == _ecPublicKey) {
      return _curves.containsKey(curveOid) ? null : 'kurva tidak didukung';
    }
    return 'jenis kunci tidak didukung';
  }
}

/// Satu elemen DER (tag satu bita, panjang pasti).
class _Der {
  _Der._(this._src, this.tag, this.start, this.offset, this.length);

  final Uint8List _src;
  final int tag;
  final int start;
  final int offset;
  final int length;
  int get end => offset + length;

  Uint8List get value => Uint8List.sublistView(_src, offset, end);
  Uint8List get raw => Uint8List.sublistView(_src, start, end);

  static _Der read(Uint8List src, [int pos = 0, int? limit]) {
    final max = limit ?? src.length;
    if (pos + 2 > max) throw const FormatException('DER terpotong');
    final tag = src[pos];
    if (tag & 0x1f == 0x1f) throw const FormatException('tag DER panjang');
    var p = pos + 1;
    var len = src[p++];
    if (len & 0x80 != 0) {
      final n = len & 0x7f;
      if (n == 0 || n > 4 || p + n > max || src[p] == 0) {
        throw const FormatException('panjang DER');
      }
      len = 0;
      for (var k = 0; k < n; k++) {
        len = (len << 8) | src[p++];
      }
      // DER: bentuk panjang hanya untuk panjang >= 128, tanpa nol di depan.
      if (len < 0x80) throw const FormatException('panjang DER');
    }
    if (p + len > max) throw const FormatException('DER terpotong');
    return _Der._(src, tag, pos, p, len);
  }

  /// Satu elemen bertag [tag] yang mengisi seluruh [src], tanpa sisa.
  static _Der whole(Uint8List src, int tag) {
    final d = read(src);
    if (d.end != src.length) throw const FormatException('sisa DER');
    return d.expect(tag);
  }

  _Der expect(int t) {
    if (tag != t) throw const FormatException('tag DER');
    return this;
  }

  bool boolean() {
    if (tag != 0x01 || length != 1) throw const FormatException('BOOLEAN');
    return value[0] != 0;
  }

  List<_Der> sequence() {
    if (tag & 0x20 == 0) throw const FormatException('bukan SEQUENCE');
    final out = <_Der>[];
    var p = offset;
    while (p < end) {
      final d = read(_src, p, end);
      out.add(d);
      p = d.end;
    }
    return out;
  }

  BigInt integer() {
    if (tag != 0x02 || length == 0) throw const FormatException('INTEGER');
    var r = BigInt.zero;
    for (final b in value) {
      r = (r << 8) | BigInt.from(b);
    }
    if (value[0] & 0x80 != 0) r -= BigInt.one << (8 * length);
    return r;
  }

  Uint8List bitString({bool allowUnused = false}) {
    if (tag != 0x03 || length == 0) throw const FormatException('BIT STRING');
    if (!allowUnused && _src[offset] != 0) {
      throw const FormatException('BIT STRING');
    }
    return Uint8List.sublistView(_src, offset + 1, end);
  }

  String oid() {
    if (tag != 0x06 || length == 0) throw const FormatException('OID');
    final v = value;
    final parts = <int>[];
    var n = 0;
    for (final b in v) {
      n = (n << 7) | (b & 0x7f);
      if (b & 0x80 == 0) {
        parts.add(n);
        n = 0;
      }
    }
    if (parts.isEmpty) throw const FormatException('OID');
    final first = parts.first;
    final head = first < 80 ? [first ~/ 40, first % 40] : [2, first - 80];
    return [...head, ...parts.skip(1)].join('.');
  }

  DateTime time() {
    final s = ascii.decode(value);
    final m = (tag == 0x17
            ? RegExp(r'^(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$')
            : tag == 0x18
            ? RegExp(r'^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$')
            : throw const FormatException('waktu'))
        .firstMatch(s);
    if (m == null) throw const FormatException('waktu');
    var year = int.parse(m.group(1)!);
    if (tag == 0x17) year += year < 50 ? 2000 : 1900;
    int g(int i) => int.parse(m.group(i)!);
    return DateTime.utc(year, g(2), g(3), g(4), g(5), g(6));
  }
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
