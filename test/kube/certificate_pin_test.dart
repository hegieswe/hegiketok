// Keputusan terima/tolak sertifikat API server yang ditolak macOS karena
// berlaku di atas 825 hari, dan penyimpanan sidik jarinya. Sertifikat uji
// dibuat openssl ke folder sementara (hanya nama *.lab.test dan 127.0.0.1).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/cluster_settings.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/x509_check.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';

bool _opensslAvailable() {
  try {
    return Process.runSync('openssl', ['version']).exitCode == 0;
  } catch (_) {
    return false;
  }
}

void _openssl(String cwd, List<String> args) {
  final r = Process.runSync('openssl', args, workingDirectory: cwd);
  if (r.exitCode != 0) {
    throw StateError('openssl ${args.first} gagal: ${r.stderr}');
  }
}

const _ec = ['-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1'];
const _rsa = ['-newkey', 'rsa:2048'];
List<String> _curve(String name) =>
    ['-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:$name'];

/// Sertifikat uji sekali pakai.
class _Pki {
  _Pki(this.dir);
  final Directory dir;
  String get d => dir.path;

  void ca(String name, List<String> key) => _openssl(d, [
    'req', '-x509', ...key, '-nodes', '-days', '3', //
    '-subj', '/CN=HegiKetok Test $name',
    '-addext', 'basicConstraints=critical,CA:TRUE',
    '-addext', 'keyUsage=critical,keyCertSign,cRLSign',
    '-keyout', '$name.key', '-out', '$name.crt',
  ]);

  /// CA dengan ekstensi persis [ext] (tanpa bawaan openssl), mis. CA tanpa
  /// `cA=TRUE` atau dengan nameConstraints.
  void caWith(String name, String ext) {
    File('$d/$name.cnf').writeAsStringSync(
      '[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n'
      '[dn]\nCN=HegiKetok Test $name\n[ext]\n$ext\n',
    );
    _openssl(d, [
      'req', '-x509', ..._ec, '-nodes', '-days', '3', //
      '-config', '$name.cnf', '-keyout', '$name.key', '-out', '$name.crt',
    ]);
  }

  /// Sertifikat server [name] berlaku [days] hari, ditandatangani [ca].
  void leaf(
    String name, {
    required String ca,
    int days = 900,
    String san = 'DNS:api.lab.test,IP:127.0.0.1',
    String eku = 'serverAuth',
    String extra = '',
    List<String> key = _ec,
    String digest = '-sha256',
    List<String> sign = const [],
  }) {
    File('$d/$name.ext').writeAsStringSync(
      'subjectAltName=$san\n'
      '${eku.isEmpty ? '' : 'extendedKeyUsage=$eku\n'}'
      '$extra',
    );
    _openssl(d, [
      'req', '-new', ...key, '-nodes', '-subj', '/CN=api.lab.test', //
      '-keyout', '$name.key', '-out', '$name.csr',
    ]);
    _openssl(d, [
      'x509', '-req', '-in', '$name.csr', '-CA', '$ca.crt', //
      '-CAkey', '$ca.key', '-CAcreateserial', '-days', '$days',
      '-extfile', '$name.ext', if (digest.isNotEmpty) digest, ...sign,
      '-out', '$name.crt',
    ]);
  }

  String pem(String name) => File('$d/$name.crt').readAsStringSync();
  Uint8List der(String name) => certificatesFrom(utf8.encode(pem(name))).single;
  List<Uint8List> anchors(String name) => certificatesFrom(utf8.encode(pem(name)));

  /// Sidik jari menurut openssl, pembanding independen.
  String opensslFingerprint(String name) {
    final r = Process.runSync('openssl', [
      'x509', '-noout', '-fingerprint', '-sha256', '-in', '$d/$name.crt', //
    ]);
    return (r.stdout as String).trim().split('=').last;
  }
}

KubeContext _ctx(String server, {String path = '/k/config', String name = 'lab'}) =>
    KubeContext(
      sourcePath: path,
      name: name,
      cluster: KubeCluster(name: 'c', server: Uri.parse(server)),
      user: const KubeUser(name: 'u'),
    );

void main() {
  final skip = _opensslAvailable()
      ? false
      : 'openssl tidak ditemukan di PATH; tes ini membuat sertifikat uji';

  test('hostMatches: SAN DNS, wildcard satu label, IP; tanpa CN', () {
    final ip4 = Uint8List.fromList([127, 0, 0, 1]);
    final ip6 = InternetAddress('::1').rawAddress;
    bool m(List<String> dns, String host, [List<Uint8List> ips = const []]) =>
        hostMatches(dns, ips, host);
    expect(m(['api.lab.test'], 'api.lab.test'), isTrue);
    expect(m(['API.Lab.Test.'], 'api.lab.test'), isTrue);
    expect(m(['api.lab.test'], 'api.lab.test.'), isTrue);
    expect(m(['api.lab.test'], 'evil.lab.test'), isFalse);
    expect(m(['*.lab.test'], 'api.lab.test'), isTrue);
    expect(m(['*.lab.test'], 'a.api.lab.test'), isFalse);
    expect(m(['*.lab.test'], 'lab.test'), isFalse);
    expect(m(['*.test'], 'lab.test'), isFalse);
    expect(m(['a*.lab.test'], 'ab.lab.test'), isFalse);
    expect(m([], '127.0.0.1', [ip4]), isTrue);
    expect(m(['127.0.0.1'], '127.0.0.1'), isFalse, reason: 'IP bukan nama DNS');
    expect(m([], '127.0.0.2', [ip4]), isFalse);
    expect(m([], '[::1]', [ip6]), isTrue);
    expect(m([], '::1', [ip4]), isFalse);
  });

  group('dengan sertifikat uji', skip: skip, () {
    late _Pki pki;
    late bool sha1Made;
    late bool edMade;
    final now = DateTime.now().add(const Duration(hours: 1));

    setUpAll(() async {
      pki = _Pki(await Directory.systemTemp.createTemp('kube_pin_'));
      pki
        ..ca('ca', _ec)
        ..ca('other', _ec)
        ..ca('rsaca', _rsa)
        ..leaf('long', ca: 'ca')
        ..leaf('short', ca: 'ca', days: 30)
        ..leaf('longrsa', ca: 'rsaca', key: _rsa)
        ..leaf('noeku', ca: 'ca', eku: '')
        ..leaf('client', ca: 'ca', eku: 'clientAuth')
        ..leaf('wild', ca: 'ca', san: 'DNS:*.lab.test')
        ..leaf('long2', ca: 'ca')
        ..caWith('notca', 'basicConstraints=critical,CA:FALSE')
        ..caWith('nosign',
            'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,digitalSignature')
        ..caWith('nc',
            'basicConstraints=critical,CA:TRUE\n'
            'keyUsage=critical,keyCertSign\n'
            'nameConstraints=critical,permitted;DNS:lab.test')
        ..leaf('bynotca', ca: 'notca')
        ..leaf('bynosign', ca: 'nosign')
        ..leaf('bync', ca: 'nc')
        ..leaf('cleaf', ca: 'ca', extra: 'basicConstraints=critical,CA:TRUE\n')
        ..leaf('rsa1024', ca: 'rsaca', key: const ['-newkey', 'rsa:1024'])
        ..ca('ca384', _curve('secp384r1'))
        ..ca('ca521', _curve('secp521r1'))
        ..leaf('ec384', ca: 'ca384', digest: '-sha384')
        ..leaf('ec521', ca: 'ca521', digest: '-sha512')
        ..leaf('ec256sha512', ca: 'ca', digest: '-sha512')
        ..leaf('rsa512', ca: 'rsaca', key: _rsa, digest: '-sha512')
        ..leaf('rsapss', ca: 'rsaca', key: _rsa, sign: const [
          '-sigopt', 'rsa_padding_mode:pss', '-sigopt', 'rsa_pss_saltlen:32',
        ]);
      try {
        pki
          ..ca('caed', const ['-newkey', 'ed25519'])
          ..leaf('byed', ca: 'caed', digest: '');
        edMade = true;
      } on StateError {
        edMade = false; // openssl ini tak punya Ed25519
      }
      try {
        pki.leaf('sha1', ca: 'ca', digest: '-sha1');
        sha1Made = true;
      } on StateError {
        sha1Made = false; // openssl ini menolak SHA-1
      }
    });

    tearDownAll(() => pki.dir.delete(recursive: true));

    CertificateDecision decide(
      String leaf, {
      String anchors = 'ca',
      String host = 'api.lab.test',
      String? pinned,
      bool macOS = true,
      DateTime? at,
    }) {
      final der = pki.der(leaf);
      final c = _parsedDates(der);
      return decideServerCertificate(
        der: der,
        subject: '/CN=api.lab.test',
        start: c.$1,
        end: c.$2,
        anchors: anchors.isEmpty ? const [] : pki.anchors(anchors),
        host: host,
        macOS: macOS,
        pinned: pinned,
        now: at ?? now,
      );
    }

    KubeCertificateRefusal refusalOf(CertificateDecision d) {
      expect(d, isA<CertificateRefused>());
      final r = (d as CertificateRefused).reason;
      expect(r, isA<KubeCertificateRefusal>());
      return r as KubeCertificateRefusal;
    }

    test('sidik jari sama dengan openssl', () {
      expect(sha256Fingerprint(pki.der('long')), pki.opensslFingerprint('long'));
      expect(isSha256Fingerprint(sha256Fingerprint(pki.der('long'))), isTrue);
    });

    test('hanya 825 hari, rantai dan nama sah, belum disematkan → tawarkan', () {
      final r = refusalOf(decide('long'));
      expect(r.pinnable, isTrue);
      expect(r.pinned, isNull);
      expect(r.fingerprint, pki.opensslFingerprint('long'));
      expect(r.host, 'api.lab.test');
      expect(r.days, 900);
      expect(r.kind, KubeTransportErrorKind.tls);
      expect(r.message, contains('900 hari'));
      expect(r.hint, contains('mempercayainya'));
      // Sampai ke UI lewat KubeFailure.
      final f = describeKubeError(r);
      expect(f.kind, KubeFailureKind.tls);
      expect(identical(f.certificate, r), isTrue);
    });

    test('alasan gagal pemeriksaan lain disebut (tanpa isi sertifikat)', () {
      final d = decide('long', anchors: 'other') as CertificateRefused;
      expect(d.reason!.message, contains('825 hari'));
      expect(d.reason!.hint, contains('tidak ditandatangani CA di kubeconfig'));
      expect(d.reason!.hint, isNot(contains('menerbitkan ulang')));
      final h = decide('long', host: 'evil.lab.test') as CertificateRefused;
      expect(h.reason!.hint, contains('"evil.lab.test" tidak tercantum'));
      // Tanpa CA di kubeconfig: pesan lama apa adanya.
      final sys = decide('long', anchors: '') as CertificateRefused;
      expect(sys.reason!.hint, contains('menerbitkan ulang'));
    });

    test('penolakan mencatat server yang menolaknya', () {
      final der = pki.der('long');
      final c = _parsedDates(der);
      final d = decideServerCertificate(
        der: der,
        subject: '/CN=api.lab.test',
        start: c.$1,
        end: c.$2,
        anchors: pki.anchors('ca'),
        host: 'api.lab.test',
        macOS: true,
        server: 'https://api.lab.test:6443',
        now: now,
      );
      expect(refusalOf(d).server, 'https://api.lab.test:6443');
    });

    test('kunci RSA dan CA RSA juga diperiksa', () {
      expect(refusalOf(decide('longrsa', anchors: 'rsaca')).pinnable, isTrue);
      expect(
        decide('longrsa', anchors: 'rsaca', pinned: sha256Fingerprint(pki.der('longrsa'))),
        isA<CertificateAccepted>(),
      );
    });

    test('IP di SAN cocok untuk server 127.0.0.1', () {
      expect(refusalOf(decide('long', host: '127.0.0.1')).pinnable, isTrue);
    });

    test('sematan cocok persis → diterima tanpa dialog', () {
      final fp = sha256Fingerprint(pki.der('long'));
      expect(decide('long', pinned: fp), isA<CertificateAccepted>());
    });

    test('sidik jari berbeda → ditolak, kedua sidik jari disebut, tidak bisa disematkan', () {
      final old = sha256Fingerprint(pki.der('long'));
      final r = refusalOf(decide('long2', pinned: old));
      final fresh = sha256Fingerprint(pki.der('long2'));
      expect(r.pinnable, isFalse);
      expect(r.pinned, old);
      expect(r.fingerprint, fresh);
      expect(r.message, contains(old));
      expect(r.message, contains(fresh));
      expect(r.hint, contains('hapus sematan'));
      // Juga untuk sertifikat yang gagal karena alasan lain (mis. CA asing):
      // pengguna tetap diberi tahu bahwa sertifikatnya berganti.
      final other = refusalOf(decide('long2', anchors: 'other', pinned: old));
      expect(other.pinnable, isFalse);
      expect(other.pinned, old);
      // ...tetapi tidak diajak menghapus sematan: sertifikat baru yang tidak
      // sah untuk CA kubeconfig hampir pasti bukan dari admin.
      expect(other.hint, isNot(contains('hapus sematan di')));
      expect(other.hint, contains('Jangan hapus sematan'));
      expect(other.hint, contains('menyadap'));
    });

    group('galat sertifikat lain tetap ditolak seperti sekarang', () {
      void plain(CertificateDecision d, {String? contains_}) {
        expect(d, isA<CertificateRefused>());
        final r = (d as CertificateRefused).reason;
        expect(r, isNot(isA<KubeCertificateRefusal>()));
        if (contains_ != null) expect(r?.message, contains(contains_));
      }

      for (final pinned in [false, true]) {
        final label = pinned ? ' (walau sematannya cocok)' : '';
        String? pin(String leaf) =>
            pinned ? sha256Fingerprint(pki.der(leaf)) : null;

        test('CA tidak dikenal$label', () {
          plain(decide('long', anchors: 'other', pinned: pin('long')),
              contains_: '825 hari');
        });
        test('nama tidak cocok$label', () {
          plain(decide('long', host: 'evil.lab.test', pinned: pin('long')));
          plain(decide('long', host: '127.0.0.2', pinned: pin('long')));
        });
        test('kedaluwarsa$label', () {
          plain(
            decide('long', pinned: pin('long'),
                at: now.add(const Duration(days: 1000))),
            contains_: 'kedaluwarsa',
          );
        });
        test('belum berlaku$label', () {
          plain(
            decide('long', pinned: pin('long'),
                at: now.subtract(const Duration(days: 2))),
            contains_: 'mulai',
          );
        });
        test('tanpa serverAuth$label', () {
          plain(decide('noeku', pinned: pin('noeku')));
          plain(decide('client', pinned: pin('client')));
        });
        test('tanpa CA di kubeconfig (CA sistem)$label', () {
          plain(decide('long', anchors: '', pinned: pin('long')));
        });
      }

      test('masa berlaku pendek: penolakan bukan soal 825 hari', () {
        final d = decide('short');
        expect((d as CertificateRefused).reason, isNull);
      });

      test('di luar macOS aturan 825 hari tidak ada', () {
        final d = decide('long', macOS: false);
        expect((d as CertificateRefused).reason, isNull);
      });
    });

    group('verifyServerCertificate', () {
      String? v(String leaf, {String anchors = 'ca', String host = 'api.lab.test'}) =>
          verifyServerCertificate(pki.der(leaf), pki.anchors(anchors),
              host: host, now: now);

      test('sah', () {
        expect(v('long'), isNull);
        expect(v('wild'), isNull);
        expect(v('longrsa', anchors: 'rsaca'), isNull);
      });
      test('CA lain, salah jenis kunci CA', () {
        expect(v('long', anchors: 'other'), contains('CA'));
        expect(v('long', anchors: 'rsaca'), contains('CA'));
      });
      test('bundel berisi CA lain dan CA yang benar', () {
        final bundle = utf8.encode(pki.pem('other') + pki.pem('ca'));
        expect(
          verifyServerCertificate(pki.der('long'), certificatesFrom(bundle),
              host: 'api.lab.test', now: now),
          isNull,
        );
      });
      test('sertifikat yang sendirinya ada di kubeconfig dipercaya', () {
        expect(v('long', anchors: 'long'), isNull);
      });
      test('tanda tangan dirusak → ditolak', () {
        final der = Uint8List.fromList(pki.der('long'));
        der[der.length - 5] ^= 0x01;
        expect(
          verifyServerCertificate(der, pki.anchors('ca'),
              host: 'api.lab.test', now: now),
          isNotNull,
        );
      });
      test('isi sertifikat diubah → ditolak', () {
        final der = Uint8List.fromList(pki.der('long'));
        final i = _indexOf(der, utf8.encode('api.lab.test'));
        der[i] = 'b'.codeUnitAt(0); // "bpi.lab.test" di subjek
        expect(
          verifyServerCertificate(der, pki.anchors('ca'),
              host: 'api.lab.test', now: now),
          isNotNull,
        );
      });
      test('algoritma tanda tangan dalam dan luar berbeda → ditolak', () {
        final der = Uint8List.fromList(pki.der('long'));
        // ecdsa-with-SHA256; kemunculan terakhir = AlgorithmIdentifier luar.
        const oid = [0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02];
        final i = _lastIndexOf(der, oid);
        expect(i, greaterThan(_indexOf(der, oid)));
        der[i + oid.length - 1] = 0x03; // ecdsa-with-SHA384
        expect(
          verifyServerCertificate(der, pki.anchors('ca'),
              host: 'api.lab.test', now: now),
          'sertifikat tidak terbaca',
        );
      });
      test('CA kedaluwarsa → ditolak', () {
        expect(
          verifyServerCertificate(pki.der('long'), pki.anchors('ca'),
              host: 'api.lab.test', now: now.add(const Duration(days: 10))),
          isNotNull,
        );
      });
      test('CA tanpa cA=TRUE, tanpa keyCertSign, atau dengan nameConstraints', () {
        expect(v('bynotca', anchors: 'notca'), contains('CA'));
        expect(v('bynosign', anchors: 'nosign'), contains('CA'));
        expect(v('bync', anchors: 'nc'), contains('CA'));
      });
      test('leaf ber-cA=TRUE ditolak, kecuali ia sendiri di kubeconfig', () {
        expect(v('cleaf'), contains('sertifikat CA'));
        expect(v('cleaf', anchors: 'cleaf'), isNull);
      });
      test('P-384/SHA-384, P-521/SHA-512, SHA-512 pada EC dan RSA → sah', () {
        expect(v('ec384', anchors: 'ca384'), isNull);
        expect(v('ec521', anchors: 'ca521'), isNull);
        expect(v('ec256sha512'), isNull);
        expect(v('rsa512', anchors: 'rsaca'), isNull);
      });
      test('RSA-PSS dan Ed25519 → ditolak', () {
        expect(v('rsapss', anchors: 'rsaca'), isNotNull);
        if (!edMade) {
          markTestSkipped('openssl ini tidak bisa membuat sertifikat Ed25519');
          return;
        }
        expect(v('byed', anchors: 'caed'), isNotNull);
      });
      test('RSA di bawah 2048 bit → ditolak', () {
        expect(v('rsa1024', anchors: 'rsaca'), contains('2048'));
      });
      test('tanda tangan SHA-1 → ditolak', () {
        if (!sha1Made) {
          markTestSkipped('openssl menolak membuat sertifikat SHA-1');
          return;
        }
        expect(v('sha1'), isNotNull);
      });
      test('bita ekstensi rusak → penolakan biasa, bukan galat Dart', () {
        final good = pki.der('long');
        // EKU: OID 2.5.29.37 lalu OCTET STRING berisi SEQUENCE.
        final eku = _indexOf(good, const [0x06, 0x03, 0x55, 0x1d, 0x25]);
        final san = _indexOf(good, utf8.encode('api.lab.test'), from: eku - 60);
        final variants = <String, Uint8List>{
          'SEQUENCE EKU jadi SET': Uint8List.fromList(good)
            ..[eku + 7] = 0x31,
          'tag OID EKU rusak': Uint8List.fromList(good)
            ..[eku + 9] = 0x7f,
          'dNSName bukan ASCII': Uint8List.fromList(good)..[san] = 0xff,
          'terpotong': Uint8List.sublistView(good, 0, good.length - 40),
          'panjang DER tidak minimal': Uint8List.fromList(
            [0x30, 0x81, 0x03, 0x02, 0x01, 0x00],
          ),
        };
        for (final e in variants.entries) {
          String? r;
          expect(
            () => r = verifyServerCertificate(e.value, pki.anchors('ca'),
                host: 'api.lab.test', now: now),
            returnsNormally,
            reason: e.key,
          );
          expect(r, isNotNull, reason: e.key);
          final c = _parsedDates(good);
          final d = decideServerCertificate(
            der: e.value,
            subject: '/CN=api.lab.test',
            start: c.$1,
            end: c.$2,
            anchors: pki.anchors('ca'),
            host: 'api.lab.test',
            macOS: true,
            now: now,
          );
          expect(d, isA<CertificateRefused>(), reason: e.key);
          expect((d as CertificateRefused).reason,
              isNot(isA<KubeCertificateRefusal>()), reason: e.key);
        }
      });
      test('bukan sertifikat', () {
        expect(
          verifyServerCertificate([0x30, 0x03, 1, 2, 3], pki.anchors('ca'),
              host: 'api.lab.test'),
          isNotNull,
        );
      });
    });
  });

  test('sesi meneruskan sematan dari pengaturan ke transport', () async {
    final api = await FakeKubeApi.start();
    addTearDown(api.close);
    seedLab(api);
    const fp =
        'AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:'
        'AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99';
    SharedPreferences.setMockInitialValues({});
    final repo = ClusterSettingsRepository(await SharedPreferences.getInstance());
    final ctx = fakeContext(api);
    for (final pinned in [false, true]) {
      if (pinned) await repo.pinCertificate(ctx, fp);
      final s = fakeSession(api, settings: repo.forContext(ctx));
      await s.connect();
      expect(s.client!.transport.pinnedCertificate, pinned ? fp : null);
      s.dispose();
    }
  });

  group('sematan di pengaturan cluster', () {
    const fpA =
        'AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:'
        'AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99';
    const fpB =
        '11:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:'
        'AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99';

    Future<(ClusterSettingsRepository, SharedPreferences)> repo() async {
      SharedPreferences.setMockInitialValues({});
      final p = await SharedPreferences.getInstance();
      return (ClusterSettingsRepository(p), p);
    }

    test('disimpan per berkas + konteks + server; hanya sidik jari', () async {
      final (r, prefs) = await repo();
      final a = _ctx('https://api.lab.test:6443');
      await r.pinCertificate(a, fpA);
      expect(r.certificatePin(a), fpA);
      expect(r.forContext(a).certificatePin, fpA);
      // Pengaturan lain yang disimpan tidak menghapus sematannya.
      await r.save(r.forContext(a).reviewedFor(a));
      expect(r.forContext(a).certificatePin, fpA);
      expect(r.forContext(a).toJson().containsKey('certificatePin'), isFalse);

      final stored = prefs.getKeys().where((k) => k.startsWith('kube.certPin.'));
      expect(stored, hasLength(1));
      final j = jsonDecode(prefs.getString(stored.single)!) as Map;
      expect(j.keys.toSet(), {'server', 'sha256'});

      // Konteks lain, berkas lain: tidak ikut.
      expect(r.certificatePin(_ctx('https://api.lab.test:6443', name: 'b')), isNull);
      expect(r.certificatePin(_ctx('https://api.lab.test:6443', path: '/x')), isNull);
    });

    test('server lain tidak mewarisi sematan', () async {
      final (r, _) = await repo();
      await r.pinCertificate(_ctx('https://api.lab.test:6443'), fpA);
      for (final server in [
        'https://evil.lab.test:6443',
        'https://api.lab.test:6444',
        'https://api.lab.test:6443/cluster-b',
      ]) {
        final moved = _ctx(server);
        expect(r.certificatePin(moved), isNull, reason: server);
        expect(r.forContext(moved).certificatePin, isNull, reason: server);
      }
      // Sertifikat yang sah 825-hari-saja di server itu kembali ditawarkan,
      // bukan diterima.
    });

    test('sematan lain tidak pernah ditimpa diam-diam; hapus dulu', () async {
      final (r, _) = await repo();
      final a = _ctx('https://api.lab.test:6443');
      await r.pinCertificate(a, fpA);
      await r.pinCertificate(a, fpA); // sama: tidak apa-apa
      expect(() => r.pinCertificate(a, fpB), throwsStateError);
      expect(r.certificatePin(a), fpA);
      await r.removeCertificatePin(a);
      expect(r.certificatePin(a), isNull);
      await r.pinCertificate(a, fpB);
      expect(r.certificatePin(a), fpB);
    });

    test('sematan untuk server lama diganti saat menyematkan server baru', () async {
      final (r, _) = await repo();
      await r.pinCertificate(_ctx('https://api.lab.test:6443'), fpA);
      final moved = _ctx('https://baru.lab.test:6443');
      await r.pinCertificate(moved, fpB);
      expect(r.certificatePin(moved), fpB);
      expect(r.certificatePin(_ctx('https://api.lab.test:6443')), isNull);
    });

    test('bentuk sidik jari salah ditolak; simpanan rusak diabaikan', () async {
      final (r, prefs) = await repo();
      final a = _ctx('https://api.lab.test:6443');
      expect(() => r.pinCertificate(a, 'aa:bb'), throwsArgumentError);
      await prefs.setString('kube.certPin.${Uri.encodeComponent(a.key)}', '{rusak');
      expect(r.certificatePin(a), isNull);
      await prefs.setString(
        'kube.certPin.${Uri.encodeComponent(a.key)}',
        jsonEncode({'server': 'https://api.lab.test:6443', 'sha256': 'x'}),
      );
      expect(r.certificatePin(a), isNull);
    });
  });
}

/// (notBefore, notAfter) lewat openssl tidak perlu: X509Certificate di app
/// memberi tanggal yang sama; di sini dibaca dari DER yang sama.
(DateTime, DateTime) _parsedDates(Uint8List der) {
  // Cari dua UTCTime pertama (validity) di TBS.
  final out = <DateTime>[];
  for (var i = 0; i + 15 <= der.length && out.length < 2; i++) {
    if (der[i] == 0x17 && der[i + 1] == 13) {
      final s = ascii.decode(der.sublist(i + 2, i + 15), allowInvalid: true);
      final m = RegExp(r'^(\d\d)(\d\d)(\d\d)(\d\d)(\d\d)(\d\d)Z$').firstMatch(s);
      if (m == null) continue;
      int g(int k) => int.parse(m.group(k)!);
      out.add(DateTime.utc(2000 + g(1), g(2), g(3), g(4), g(5), g(6)));
      i += 14;
    }
  }
  return (out[0], out[1]);
}

int _lastIndexOf(List<int> hay, List<int> needle) {
  for (var i = hay.length - needle.length; i >= 0; i--) {
    var ok = true;
    for (var j = 0; j < needle.length && ok; j++) {
      ok = hay[i + j] == needle[j];
    }
    if (ok) return i;
  }
  throw StateError('tidak ketemu');
}

int _indexOf(List<int> hay, List<int> needle, {int from = 0}) {
  outer:
  for (var i = from < 0 ? 0 : from; i + needle.length <= hay.length; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (hay[i + j] != needle[j]) continue outer;
    }
    return i;
  }
  throw StateError('tidak ketemu');
}
