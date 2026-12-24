// Edit YAML: dasar edit dari objek mentah (tanpa managedFields,
// last-applied, dan status; Secret tersamar), lalu pemeriksaan hasil edit
// menjadi JSON merge patch yang hanya memuat yang berubah, ditambah
// resourceVersion sebagai kunci optimis.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_yaml.dart';
import 'package:nexus_term/src/kube/line_diff.dart';
import 'package:nexus_term/src/kube/yaml_edit.dart';

const _lastApplied = 'kubectl.kubernetes.io/last-applied-configuration';

Map<String, dynamic> _deployment() => {
  'apiVersion': 'apps/v1',
  'kind': 'Deployment',
  'metadata': {
    'name': 'api',
    'namespace': 'shop',
    'uid': 'u-1',
    'resourceVersion': '41',
    'labels': {'app': 'api', 'tier': 'web'},
    'annotations': {_lastApplied: '{"spec":{}}', 'team': 'kasir'},
    'managedFields': [
      {'manager': 'kubectl', 'operation': 'Update'},
    ],
  },
  'spec': {
    'replicas': 2,
    'template': {
      'spec': {
        'containers': [
          {'name': 'app', 'image': 'nginx:1'},
          {'name': 'sidecar', 'image': 'envoy:1'},
        ],
      },
    },
  },
  'status': {'readyReplicas': 2},
};

const _pw = 'rahasia-lama-123';
final _pwB64 = base64.encode(utf8.encode(_pw));

Map<String, dynamic> _secret({String apiVersion = 'v1'}) => {
  'apiVersion': apiVersion,
  'kind': 'Secret',
  'metadata': {
    'name': 'kredensial',
    'namespace': 'shop',
    'uid': 's-1',
    'resourceVersion': '7',
    'annotations': {
      _lastApplied: jsonEncode({
        'data': {'password': _pwB64},
      }),
    },
  },
  'type': 'Opaque',
  'data': {'password': _pwB64, 'user': base64.encode(utf8.encode('admin'))},
};

EditOk _ok(EditCheck c) {
  expect(c, isA<EditOk>(), reason: '$c');
  return c as EditOk;
}

String _replace(String text, String from, String to) {
  expect(text, contains(from));
  return text.replaceFirst(from, to);
}

void main() {
  group('EditBase.fromRaw', () {
    test('tanpa managedFields, last-applied, dan status', () {
      final b = EditBase.fromRaw(_deployment());
      expect(b.text, isNot(contains('managedFields')));
      expect(b.text, isNot(contains(_lastApplied)));
      expect(b.text, isNot(contains('readyReplicas')));
      expect(b.text, contains('team: kasir'));
      expect(b.resourceVersion, '41');
      expect(b.shown.containsKey('status'), isFalse);
      expect(b.secret, isFalse);
    });

    test('apiVersion/kind dilengkapi untuk item LIST', () {
      final raw = _deployment()
        ..remove('apiVersion')
        ..remove('kind');
      final b = EditBase.fromRaw(
        raw,
        apiVersion: 'apps/v1',
        kind: 'Deployment',
      );
      expect(b.text, startsWith('apiVersion: apps/v1\nkind: Deployment\n'));
    });

    test('input tidak diubah', () {
      final raw = _deployment();
      final before = jsonEncode(raw);
      EditBase.fromRaw(raw);
      expect(jsonEncode(raw), before);
    });

    test('Secret: nilai jadi penanda, tidak ada bentuk aslinya', () {
      final b = EditBase.fromRaw(_secret());
      expect(b.secret, isTrue);
      expect(b.text, contains('password: $kMaskedValue'));
      for (final leak in [_pw, _pwB64]) {
        expect(b.text, isNot(contains(leak)));
        expect(jsonEncode(b.shown), isNot(contains(leak)));
      }
    });

    test('jenis Secret di grup API lain ikut disamarkan (bagian 12)', () {
      final b = EditBase.fromRaw(_secret(apiVersion: 'vault.example.com/v1'));
      expect(b.secret, isTrue);
      expect(b.text, isNot(contains(_pwB64)));
    });

    test('lebih dari 1 MB: edit ditolak dengan alasan', () {
      final big = {
        'apiVersion': 'v1',
        'kind': 'ConfigMap',
        'metadata': {'name': 'besar', 'resourceVersion': '1'},
        'data': {'isi': 'x' * (1024 * 1024 + 10)},
      };
      final b = EditBase.fromRaw(big);
      expect(b.refusal, isNotNull);
      expect(b.refusal, contains('1 MB'));
      expect(EditBase.fromRaw(_deployment()).refusal, isNull);
    });
  });

  group('displayObject dan isSecret', () {
    test('Secret di grup lain disamarkan berdasarkan jenis', () {
      expect(isSecret(apiVersion: 'x.io/v1', kind: 'Secret'), isTrue);
      final o = displayObject(
        {
          'data': {'a': 'b'},
        },
        apiVersion: 'x.io/v1',
        kind: 'Secret',
      );
      expect(o['data'], {'a': kMaskedValue});
      expect(isSecret(apiVersion: 'v1', kind: 'ConfigMap'), isFalse);
    });
  });

  group('checkEdit', () {
    final base = EditBase.fromRaw(_deployment());

    test('YAML tidak sah → pesan dan nomor baris', () {
      final edited = _replace(base.text, 'replicas: 2', 'replicas: [2');
      final c = checkEdit(base, edited);
      expect(c, isA<EditInvalid>());
      final line = (c as EditInvalid).line;
      expect(line, isNotNull);
      final lines = edited.split('\n');
      final at = lines.indexWhere((l) => l.contains('replicas: [2')) + 1;
      // Parser melaporkan baris tempat ia sadar ada yang salah: di baris
      // itu atau sesudahnya.
      expect(line, greaterThanOrEqualTo(at));
      expect(c.message, isNotEmpty);
    });

    test('bukan peta di tingkat atas → tidak sah', () {
      expect(checkEdit(base, '- a\n- b\n'), isA<EditInvalid>());
      expect(checkEdit(base, ''), isA<EditInvalid>());
    });

    test('tanpa perubahan → EditUnchanged', () {
      expect(checkEdit(base, base.text), isA<EditUnchanged>());
      // Format lain, isi sama.
      expect(checkEdit(base, jsonEncode(base.shown)), isA<EditUnchanged>());
    });

    for (final (field, from, to) in [
      ('apiVersion', 'apiVersion: apps/v1', 'apiVersion: apps/v2'),
      ('kind', 'kind: Deployment', 'kind: StatefulSet'),
      ('metadata.name', 'name: api\n', 'name: api2\n'),
      ('metadata.namespace', 'namespace: shop', 'namespace: other'),
      ('metadata.uid', 'uid: u-1', 'uid: u-2'),
    ]) {
      test('mengubah $field → EditForbidden', () {
        final c = checkEdit(base, _replace(base.text, from, to));
        expect(c, isA<EditForbidden>());
        expect((c as EditForbidden).field, field);
        expect(c.message, contains(field));
      });
    }

    test('menghapus metadata.name → EditForbidden', () {
      final c = checkEdit(base, _replace(base.text, '  name: api\n', ''));
      expect(c, isA<EditForbidden>());
    });

    test(
      'menambah status, managedFields, atau last-applied → EditForbidden',
      () {
        expect(
          checkEdit(base, '${base.text}status:\n  readyReplicas: 9\n'),
          isA<EditForbidden>(),
        );
        expect(
          checkEdit(
            base,
            _replace(
              base.text,
              'metadata:\n',
              'metadata:\n  managedFields:\n  - manager: x\n',
            ),
          ),
          isA<EditForbidden>(),
        );
        expect(
          checkEdit(
            base,
            _replace(
              base.text,
              '    team: kasir',
              '    team: kasir\n    $_lastApplied: "{}"',
            ),
          ),
          isA<EditForbidden>(),
        );
      },
    );

    test('patch hanya memuat yang berubah, plus resourceVersion', () {
      final ok = _ok(
        checkEdit(base, _replace(base.text, 'replicas: 2', 'replicas: 3')),
      );
      expect(ok.patch, {
        'metadata': {'resourceVersion': '41'},
        'spec': {'replicas': 3},
      });
    });

    test(
      'resourceVersion di teks diabaikan: yang dikirim milik dasar edit',
      () {
        final edited = _replace(
          _replace(base.text, 'replicas: 2', 'replicas: 3'),
          'resourceVersion: "41"',
          'resourceVersion: "40"',
        );
        final ok = _ok(checkEdit(base, edited));
        expect((ok.patch['metadata'] as Map)['resourceVersion'], '41');
        expect(ok.display, contains('resourceVersion: "41"'));
        // Hanya resourceVersion yang beda: tidak ada perubahan.
        expect(
          checkEdit(
            base,
            _replace(
              base.text,
              'resourceVersion: "41"',
              'resourceVersion: "40"',
            ),
          ),
          isA<EditUnchanged>(),
        );
      },
    );

    test('generation lama di teks (sesudah dibandingkan ulang) tidak '
        'terkirim dan bukan selisih', () {
      final raw = _deployment()..['metadata']['generation'] = 4;
      final old = EditBase.fromRaw(raw);
      raw['metadata']
        ..['generation'] = 5
        ..['resourceVersion'] = '42';
      final latest = EditBase.fromRaw(raw);
      // Teks pengguna masih dari versi lama (generation 4).
      final ok = _ok(
        checkEdit(latest, _replace(old.text, 'replicas: 2', 'replicas: 3')),
      );
      expect((ok.patch['metadata'] as Map).containsKey('generation'), isFalse);
      expect(checkEdit(latest, old.text), isA<EditUnchanged>());
    });

    test('resourceVersion dihapus dari teks: tetap dikirim', () {
      final ok = _ok(
        checkEdit(
          base,
          _replace(
            _replace(base.text, 'replicas: 2', 'replicas: 3'),
            '  resourceVersion: "41"\n',
            '',
          ),
        ),
      );
      expect((ok.patch['metadata'] as Map)['resourceVersion'], '41');
    });

    test('kunci dihapus → null', () {
      final ok = _ok(
        checkEdit(base, _replace(base.text, '    tier: web\n', '')),
      );
      expect(ok.patch, {
        'metadata': {
          'labels': {'tier': null},
          'resourceVersion': '41',
        },
      });
    });

    test('daftar diganti utuh', () {
      final ok = _ok(
        checkEdit(base, _replace(base.text, 'envoy:1', 'envoy:2')),
      );
      final containers =
          ((ok.patch['spec'] as Map)['template'] as Map)['spec'] as Map;
      expect(containers['containers'], [
        {'name': 'app', 'image': 'nginx:1'},
        {'name': 'sidecar', 'image': 'envoy:2'},
      ]);
      expect(ok.replacesLists, isTrue);
    });

    test('blok annotations dihapus: last-applied yang tersembunyi tetap, '
        'hanya kunci yang terlihat jadi null', () {
      final ok = _ok(
        checkEdit(
          base,
          _replace(base.text, '  annotations:\n    team: kasir\n', ''),
        ),
      );
      expect(ok.patch, {
        'metadata': {
          'annotations': {'team': null},
          'resourceVersion': '41',
        },
      });
    });

    test('annotations dikosongkan (null) juga per kunci', () {
      final ok = _ok(
        checkEdit(
          base,
          _replace(
            base.text,
            '  annotations:\n    team: kasir\n',
            '  annotations:\n',
          ),
        ),
      );
      expect((ok.patch['metadata'] as Map)['annotations'], {'team': null});
    });

    test('annotations diganti bukan peta → tidak sah', () {
      final c = checkEdit(
        base,
        _replace(
          base.text,
          '  annotations:\n    team: kasir\n',
          '  annotations: teks\n',
        ),
      );
      expect(c, isA<EditInvalid>());
    });

    test('tanpa anotasi tersembunyi: menghapus blok tetap null utuh', () {
      final raw = _deployment();
      (raw['metadata'] as Map)['annotations'] = {'team': 'kasir'};
      final b = EditBase.fromRaw(raw);
      final ok = _ok(
        checkEdit(b, _replace(b.text, '  annotations:\n    team: kasir\n', '')),
      );
      expect((ok.patch['metadata'] as Map)['annotations'], isNull);
      expect((ok.patch['metadata'] as Map).containsKey('annotations'), isTrue);
    });

    test('Secret: blok annotations dihapus tidak menghapus last-applied', () {
      final b = EditBase.fromRaw(_secret());
      // Satu-satunya anotasi Secret contoh adalah last-applied: blok tidak
      // tampil, jadi menambah anotasi baru tidak menyentuhnya.
      expect(b.text, isNot(contains('annotations')));
      final raw = _secret();
      ((raw['metadata'] as Map)['annotations'] as Map)['team'] = 'kasir';
      final b2 = EditBase.fromRaw(raw);
      final ok = _ok(
        checkEdit(
          b2,
          _replace(b2.text, '  annotations:\n    team: kasir\n', ''),
        ),
      );
      expect((ok.patch['metadata'] as Map)['annotations'], {'team': null});
    });

    test('managedFields dan last-applied tidak ikut patch', () {
      final ok = _ok(
        checkEdit(base, _replace(base.text, 'team: kasir', 'team: gudang')),
      );
      final s = jsonEncode(ok.patch);
      expect(s, isNot(contains('managedFields')));
      expect(s, isNot(contains(_lastApplied)));
      expect(ok.patch, {
        'metadata': {
          'annotations': {'team': 'gudang'},
          'resourceVersion': '41',
        },
      });
    });

    test('lebih dari 1 MB → tidak sah dengan alasan', () {
      final c = checkEdit(base, '${base.text}# ${'x' * (1024 * 1024)}\n');
      expect(c, isA<EditInvalid>());
      expect((c as EditInvalid).message, contains('1 MB'));
    });

    test('diff dari hasil edit menampilkan perubahan baris', () {
      final ok = _ok(
        checkEdit(base, _replace(base.text, 'replicas: 2', 'replicas: 3')),
      );
      final d = diffLines(base.text, ok.display);
      expect(
        [
          for (final l in d)
            if (l.kind != DiffKind.same) (l.kind, l.text.trim()),
        ],
        [(DiffKind.removed, 'replicas: 2'), (DiffKind.added, 'replicas: 3')],
      );
    });
  });

  group('checkEdit angka dan versi', () {
    final base = EditBase.fromRaw(_deployment());

    test('angka berawalan 0 (mode berkas seperti 0400) ditolak dengan baris, '
        'karena kubectl membacanya oktal', () {
      for (final v in ['0400', '0444', '-0644', '09']) {
        final edited = _replace(
          base.text,
          'replicas: 2',
          'replicas: 2\n  minReadySeconds: $v',
        );
        final c = checkEdit(base, edited);
        expect(c, isA<EditInvalid>(), reason: v);
        c as EditInvalid;
        expect(c.message, contains('berawalan 0'));
        expect(c.message, contains('oktal'));
        final at = edited.split('\n').indexWhere((l) => l.contains(v)) + 1;
        expect(c.line, at);
      }
      for (final v in ['0', '256', '"0400"', '0o400', '0x1F']) {
        final edited = _replace(
          base.text,
          'replicas: 2',
          'replicas: 2\n  minReadySeconds: $v',
        );
        expect(checkEdit(base, edited), isA<EditOk>(), reason: v);
      }
    });

    test('objek tanpa resourceVersion tidak bisa diedit', () {
      final raw = _deployment();
      (raw['metadata'] as Map).remove('resourceVersion');
      final b = EditBase.fromRaw(raw);
      expect(b.refusal, contains('resourceVersion'));
      expect(EditBase.fromRaw(_deployment()).refusal, isNull);
    });

    test('CRLF tanpa perubahan isi → EditUnchanged', () {
      expect(
        checkEdit(base, base.text.replaceAll('\n', '\r\n')),
        isA<EditUnchanged>(),
      );
    });
  });

  group('checkEdit Secret', () {
    final base = EditBase.fromRaw(_secret());
    const newPw = 'kata-sandi-baru-789';
    final newB64 = base64.encode(utf8.encode(newPw));

    test('penanda yang tidak diubah tidak ada di patch', () {
      final ok = _ok(
        checkEdit(
          base,
          _replace(base.text, 'type: Opaque', 'type: Opaque\nimmutable: false'),
        ),
      );
      expect(ok.patch.containsKey('data'), isFalse);
      expect(jsonEncode(ok.patch), isNot(contains(kMaskedValue)));
    });

    test('nilai baru dikirim apa adanya; diff dan display tanpa nilainya', () {
      final edited = _replace(
        base.text,
        'password: $kMaskedValue',
        'password: $newB64',
      );
      final ok = _ok(checkEdit(base, edited));
      expect(ok.patch, {
        'metadata': {'resourceVersion': '7'},
        'data': {'password': newB64},
      });
      final d = diffLines(base.text, ok.display);
      final shown = d.map((l) => l.text).join('\n');
      expect(shown, contains(kSecretChanged));
      expect(shown, contains('nilai diubah'));
      for (final leak in [newB64, newPw, _pw, _pwB64]) {
        expect(ok.display, isNot(contains(leak)));
        expect(shown, isNot(contains(leak)));
      }
      expect(ok.secretChanges, ['data.password: nilai diubah']);
    });

    test('kunci baru tetap tersamar di diff', () {
      final edited = _replace(
        base.text,
        'password: $kMaskedValue',
        'password: $kMaskedValue\n  token: $newB64',
      );
      final ok = _ok(checkEdit(base, edited));
      expect((ok.patch['data'] as Map)['token'], newB64);
      expect(ok.display, isNot(contains(newB64)));
      expect(ok.display, contains('token: $kSecretChanged'));
      expect(ok.secretChanges, ['data.token: kunci baru']);
    });

    test('penanda dihapus = kuncinya dihapus (null), terlihat di diff', () {
      final edited = _replace(base.text, '  password: $kMaskedValue\n', '');
      final ok = _ok(checkEdit(base, edited));
      expect(ok.patch['data'], {'password': null});
      expect(ok.secretChanges, ['data.password: kunci dihapus']);
      final d = diffLines(base.text, ok.display);
      expect(
        d.where((l) => l.kind == DiffKind.removed).map((l) => l.text.trim()),
        ['password: $kMaskedValue'],
      );
    });

    test('data bukan base64 → tidak sah, pesan tanpa nilainya, ada baris', () {
      final edited = _replace(
        base.text,
        'password: $kMaskedValue',
        'password: bukan base64!',
      );
      final c = checkEdit(base, edited);
      expect(c, isA<EditInvalid>());
      final inv = c as EditInvalid;
      expect(inv.message, contains('base64'));
      expect(inv.message, isNot(contains('bukan base64!')));
      final at = edited.split('\n').indexWhere((l) => l.contains('password:'));
      expect(inv.line, at + 1);
    });

    test('stringData teks biasa diterima apa adanya', () {
      final edited = '${base.text}stringData:\n  catatan: halo dunia\n';
      final ok = _ok(checkEdit(base, edited));
      expect(ok.patch['stringData'], {'catatan': 'halo dunia'});
      expect(ok.display, isNot(contains('halo dunia')));
      expect(ok.secretChanges, ['stringData.catatan: kunci baru']);
    });

    test('penanda disalin ke kunci lain tidak pernah dikirim', () {
      final edited = '${base.text}stringData:\n  lain: $kMaskedValue\n';
      final c = checkEdit(base, edited);
      expect(c, isA<EditInvalid>());
      expect((c as EditInvalid).message, contains(kMaskedValue));
    });

    test('penanda di mana pun dalam patch ditolak', () {
      final b = EditBase.fromRaw(_deployment());
      final c = checkEdit(
        b,
        _replace(b.text, 'team: kasir', 'team: $kMaskedValue'),
      );
      expect(c, isA<EditInvalid>());
    });

    test('penanda di ConfigMap (bukan Secret) ditolak, tidak dikirim', () {
      final b = EditBase.fromRaw({
        'apiVersion': 'v1',
        'kind': 'ConfigMap',
        'metadata': {
          'name': 'pengaturan',
          'namespace': 'shop',
          'uid': 'c-1',
          'resourceVersion': '3',
        },
        'data': {'mode': 'cepat'},
      });
      expect(b.text, isNot(contains(kMaskedValue)));
      final c = checkEdit(
        b,
        _replace(b.text, 'mode: cepat', 'mode: $kMaskedValue'),
      );
      expect(c, isA<EditInvalid>());
      expect((c as EditInvalid).message, contains(kMaskedValue));
    });

    test('nilai bukan teks → tidak sah', () {
      final edited = _replace(
        base.text,
        'password: $kMaskedValue',
        'password: 12',
      );
      expect(checkEdit(base, edited), isA<EditInvalid>());
    });

    test('redact menyamarkan nilai yang dikirim di pesan server', () {
      final ok = _ok(
        checkEdit(
          base,
          _replace(base.text, 'password: $kMaskedValue', 'password: $newB64'),
        ),
      );
      final msg = 'webhook menolak $newB64 dan "$newPw"';
      final r = ok.redact(msg);
      expect(r, isNot(contains(newB64)));
      expect(r, isNot(contains(newPw)));
      expect(r, contains(kMaskedValue));
      expect(EditBase.fromRaw(_deployment()).secret, isFalse);
    });

    test('nilai Secret pendek yang dipantulkan server ikut disamarkan, tetapi '
        'bukan potongan kata', () {
      final ok = _ok(
        checkEdit(
          base,
          _replace(base.text, 'password: $kMaskedValue', 'password: YWI='),
        ),
      );
      // "YWI=" = base64 dari "ab".
      final r = ok.redact('nilai "ab" ditolak; abc tetap; YWI= juga');
      expect(r, isNot(contains('"ab"')));
      expect(r, contains('abc tetap'));
      expect(r, isNot(contains('YWI=')));
    });

    test('penanda di stringData ditolak', () {
      final b = EditBase.fromRaw({
        ..._secret(),
        'stringData': {'token': 'x'},
      });
      final edited = _replace(
        b.text,
        'stringData:\n  token: $kMaskedValue',
        'stringData:\n  token: $kMaskedValue\n  baru: $kMaskedValue',
      );
      final c = checkEdit(b, edited);
      expect(c, isA<EditInvalid>());
      expect((c as EditInvalid).message, contains('stringData.baru'));
    });

    test('anotasi yang tersamar lalu diketik ulang: tidak tampil di diff, '
        'dan disamarkan di pesan server', () {
      final raw = _secret();
      (raw['metadata'] as Map)['annotations'] = {
        'salinan': 'data: {password: $_pwB64}',
      };
      final b = EditBase.fromRaw(raw);
      expect(b.maskedAnnotations, {'salinan'});
      const typed = 'salinan-baru-rahasia';
      final ok = _ok(
        checkEdit(
          b,
          _replace(b.text, 'salinan: $kMaskedValue', 'salinan: $typed'),
        ),
      );
      expect(ok.patch['metadata']['annotations'], {'salinan': typed});
      expect(ok.display, isNot(contains(typed)));
      expect(ok.display, contains(kSecretChanged));
      expect(ok.redact('ditolak: $typed'), isNot(contains(typed)));
    });

    test('CRD kind Secret: penanda tetap dijaga, data tidak wajib base64', () {
      final b = EditBase.fromRaw(_secret(apiVersion: 'vault.example.com/v1'));
      final ok = _ok(
        checkEdit(
          b,
          _replace(b.text, 'password: $kMaskedValue', 'password: teks biasa'),
        ),
      );
      expect(ok.patch['data'], {'password': 'teks biasa'});
      expect(ok.display, isNot(contains('teks biasa')));
    });
  });
}
