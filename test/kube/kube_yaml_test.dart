import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_yaml.dart';
import 'package:yaml/yaml.dart';

Object? plain(Object? v) {
  if (v is Map) {
    return {for (final e in v.entries) plain(e.key): plain(e.value)};
  }
  if (v is List) return [for (final e in v) plain(e)];
  return v;
}

Object? roundTrip(Object? v) => plain(loadYaml(toYaml(v)));

void expectRoundTrip(Object? v) {
  final y = toYaml(v);
  final back = plain(loadYaml(y));
  expect(back, equals(v), reason: 'YAML:\n$y');
}

Map<String, dynamic> pod() => {
      'apiVersion': 'v1',
      'kind': 'Pod',
      'metadata': {
        'name': 'web-5d8f7c9b6-abcde',
        'namespace': 'default',
        'creationTimestamp': '2026-12-12T01:02:03Z',
        'labels': {'app': 'web', 'pod-template-hash': '5d8f7c9b6'},
        'annotations': {
          'kubectl.kubernetes.io/last-applied-configuration':
              '{"apiVersion":"v1","kind":"Pod"}\n',
          'note': 'yes',
        },
        'managedFields': [
          {
            'manager': 'kubectl',
            'operation': 'Update',
            'fieldsV1': {
              'f:metadata': {'f:labels': {'.': {}, 'f:app': {}}},
            },
          },
        ],
        'ownerReferences': [
          {'kind': 'ReplicaSet', 'name': 'web-5d8f7c9b6', 'controller': true},
        ],
      },
      'spec': {
        'containers': [
          {
            'name': 'web',
            'image': 'nginx:1.27',
            'args': ['--port=8080', '-v', 'a: b'],
            'env': [
              {'name': 'DEBUG', 'value': 'true'},
              {'name': 'PORT', 'value': '8080'},
              {'name': 'EMPTY', 'value': ''},
            ],
            'ports': [
              {'containerPort': 8080, 'protocol': 'TCP'},
            ],
            'resources': {
              'limits': {'cpu': '500m', 'memory': '128Mi'},
              'requests': {},
            },
            'volumeMounts': [],
          },
        ],
        'terminationGracePeriodSeconds': 30,
        'nodeSelector': null,
      },
      'status': {
        'phase': 'Running',
        'podIP': '10.42.0.5',
        'startTime': '2026-12-12T01:02:03Z',
        'conditions': [
          {'type': 'Ready', 'status': 'True'},
        ],
      },
    };

void main() {
  group('toYaml basics', () {
    test('map keeps insertion order', () {
      expect(toYaml({'b': 1, 'a': 2, 'c': 3}), 'b: 1\na: 2\nc: 3\n');
    });

    test('list of maps uses "- key: value" form', () {
      expect(
        toYaml({
          'items': [
            {'name': 'a', 'v': 1},
            {'name': 'b'},
          ],
        }),
        'items:\n  - name: a\n    v: 1\n  - name: b\n',
      );
    });

    test('empty map and list inline', () {
      expect(toYaml({'a': {}, 'b': []}), 'a: {}\nb: []\n');
      expect(toYaml({}), '{}\n');
      expect(toYaml([]), '[]\n');
    });

    test('scalars plain', () {
      expect(toYaml({'a': 1, 'b': 1.5, 'c': true, 'd': null}),
          'a: 1\nb: 1.5\nc: true\nd: null\n');
    });

    test('yes is quoted', () {
      expect(toYaml({'a': 'yes'}), 'a: "yes"\n');
    });

    test('multi-line is block literal', () {
      expect(toYaml({'a': 'x\ny\n'}), 'a: |\n  x\n  y\n');
      expect(toYaml({'a': 'x\ny'}), 'a: |-\n  x\n  y\n');
      expect(toYaml({'a': 'x\n\n'}), 'a: |+\n  x\n\n');
    });
  });

  group('round trip table', () {
    final strings = <String>[
      '', ' ', 'a', 'hello world', 'yes', 'no', 'on', 'off', 'y', 'n',
      'Yes', 'NO', 'On', 'OFF', 'Y', 'N', 'YES', 'true', 'false', 'True',
      'FALSE', 'null', 'Null', 'NULL', '~', '0123', '0', '12', '-5', '+5',
      '1.5', '1e3', '1E+3', '0x1F', '0o17', '0b101', '1_000', '1,000',
      '.inf', '-.inf', '.Inf', '.nan', '.NaN', '1:30', '2026-12-12',
      '2026-12-12T01:02:03Z', '2026-12-12 01:02:03', ' lead', 'trail ',
      '-', '- a', '-a', '?', '? a', ':', ': a', ':a', ',', '[a]', '{a}',
      '[', ']', '{', '}', '#', '# c', '&a', '*a', '!a', '|', '>', '|x', '>x',
      "'a'", '"a"', '%a', '@a', '`a', 'a: b', 'a:', 'a:b', 'a #b', 'a#b',
      'a\tb', '\ta', 'a\u0000b', 'a\u0001b', 'a\u007fb', 'a\rb', 'a\r\nb',
      'a\\b', 'say "hi"', "it's", 'a\nb', 'a\nb\n', 'a\nb\n\n', 'a\nb\n\n\n',
      '\n', '\n\n', '\nabc', 'a\n\nb', '  a\nb', 'a\n  b', ' a\n b\n',
      'a\n \nb', 'a \nb', 'a\n\tb', 'ünï 日本語 😀', 'é', '日本', '<<', '=',
      'a b', 'a\u0085b', '﻿a', 'x\n  \n', 'tab\there\nnext',
      'v1.2.3', '100m', '3d', 'nginx:1.27', 'a/b', '/a/b', '.hidden',
      '1.', '.5', '0.', '--port=8080', 'a, b', 'a [b]', 'key=value',
      '-----BEGIN CERT-----\nMIIB\n-----END CERT-----\n',
    ];
    for (final s in strings) {
      test('string ${jsonEncode(s)} as value', () {
        expectRoundTrip({'k': s});
      });
      test('string ${jsonEncode(s)} in list', () {
        expectRoundTrip({
          'l': [s, s],
        });
      });
      test('string ${jsonEncode(s)} as key', () {
        expectRoundTrip({s: 'v'});
      });
      test('string ${jsonEncode(s)} nested list-in-list/top level', () {
        expectRoundTrip(s);
        expectRoundTrip([
          [s],
          {s: s},
        ]);
      });
    }

    test('numbers, bools, null', () {
      expectRoundTrip({
        'i': 0,
        'neg': -42,
        'big': 9007199254740991,
        'd': 3.14,
        'neg_d': -0.5,
        'sci': 1e21,
        'small': 1e-7,
        't': true,
        'f': false,
        'n': null,
      });
      expectRoundTrip([1, 'a', null, true, 2.5]);
      final inf = roundTrip({'a': double.infinity, 'b': double.negativeInfinity});
      expect(inf, {'a': double.infinity, 'b': double.negativeInfinity});
      expect((roundTrip({'a': double.nan}) as Map)['a'], isNaN);
    });

    test('nesting shapes', () {
      expectRoundTrip({
        'a': [
          [1, 2],
          [],
          {},
          {'x': []},
          {'x': {}, 'y': [null]},
          [
            [
              {'deep': 'yes'},
            ],
          ],
        ],
        'b': {
          'c': {
            'd': {'e': 'multi\nline\n', 'f': ' x\ny'},
          },
        },
        'multi': [
          'a\nb',
          {'k': 'a\nb\n', 'k2': 'z'},
        ],
      });
      expectRoundTrip([]);
      expectRoundTrip({});
      expectRoundTrip(null);
      expectRoundTrip(5);
    });

    test('real pod fixture', () {
      expectRoundTrip(pod());
    });

    test('key order preserved', () {
      final m = {'z': 1, 'a': 2, 'm': 3};
      final back = loadYaml(toYaml(m)) as Map;
      expect(back.keys.toList(), ['z', 'a', 'm']);
    });
  });

  group('withoutManagedFields', () {
    test('drops managedFields and last-applied, keeps rest', () {
      final r = withoutManagedFields(pod());
      final md = r['metadata'] as Map;
      expect(md.containsKey('managedFields'), isFalse);
      final ann = md['annotations'] as Map;
      expect(ann.containsKey('kubectl.kubernetes.io/last-applied-configuration'),
          isFalse);
      expect(ann['note'], 'yes');
      expect(md['name'], 'web-5d8f7c9b6-abcde');
      expect(r['spec'], pod()['spec']);
    });

    test('removes empty annotations map', () {
      final o = {
        'metadata': {
          'annotations': {
            'kubectl.kubernetes.io/last-applied-configuration': 'x',
          },
        },
      };
      expect((withoutManagedFields(o)['metadata'] as Map)
          .containsKey('annotations'), isFalse);
    });

    test('does not mutate input', () {
      final o = pod();
      withoutManagedFields(o);
      expect(o, equals(pod()));
    });

    test('works without metadata', () {
      expect(withoutManagedFields({'kind': 'X'}), {'kind': 'X'});
    });
  });

  group('maskSecret', () {
    const pw = 'sup3r-s3cret-passw0rd';
    const tok = 'tok-ABC123xyz';
    final b64pw = base64.encode(utf8.encode(pw));
    final b64tok = base64.encode(utf8.encode(tok));

    Map<String, dynamic> secret() => {
          'apiVersion': 'v1',
          'kind': 'Secret',
          'type': 'Opaque',
          'metadata': {
            'name': 's',
            'namespace': 'default',
            'annotations': {
              'kubectl.kubernetes.io/last-applied-configuration':
                  '{"data":{"password":"$b64pw"},"stringData":{"t":"$tok"}}',
              'other': 'keep',
            },
          },
          'data': {'password': b64pw, 'token': b64tok, 'n': 5},
          'stringData': {'plain': pw, 'list': [tok]},
        };

    test('masks data and stringData values, keeps keys', () {
      final m = maskSecret(secret());
      expect(m['data'], {'password': '••••••', 'token': '••••••', 'n': '••••••'});
      expect(m['stringData'], {'plain': '••••••', 'list': '••••••'});
      expect(m['type'], 'Opaque');
      final md = m['metadata'] as Map;
      expect(md['name'], 's');
      expect((md['annotations'] as Map)['other'], 'keep');
    });

    test('does not mutate input', () {
      final s = secret();
      maskSecret(s);
      expect(s, equals(secret()));
    });

    test('toYaml of masked secret leaks nothing', () {
      final y = toYaml(maskSecret(secret()));
      for (final leak in [b64pw, b64tok, pw, tok]) {
        expect(y, isNot(contains(leak)));
      }
      expect(y, contains('••••••'));
      expect(plain(loadYaml(y)), equals(plain(maskSecret(secret()))));
    });

    test('also safe after withoutManagedFields and without annotation', () {
      final s = secret();
      (s['metadata'] as Map).remove('annotations');
      final y = toYaml(maskSecret(withoutManagedFields(s)));
      expect(y, isNot(contains(b64pw)));
    });

    test('masks any annotation that carries the whole object', () {
      final s = secret();
      (s['metadata'] as Map)['annotations'] = {
        'kapp.k14s.io/original': '{"data":{"x":"abc"}}',
        'tool/copy': 'prefix $b64pw suffix',
        'tool/escaped': r'{\"stringData\":{\"t\":\"zzz\"}}',
        'other': 'keep',
      };
      expect((maskSecret(s)['metadata'] as Map)['annotations'], {
        'kapp.k14s.io/original': kMaskedValue,
        'tool/copy': kMaskedValue,
        'tool/escaped': kMaskedValue,
        'other': 'keep',
      });
    });

    test('masks YAML manifests and decoded values in annotations', () {
      final s = secret();
      (s['metadata'] as Map)['annotations'] = {
        'tool/yaml': 'kind: Secret\nstringData:\n  k: nilai-palsu-lain\n',
        'tool/yaml-data': 'kind: Secret\n  data:\n    k: bmlsYWk=\n',
        'tool/flow': '{kind: Secret, data: {k: x}}',
        'tool/escaped-yaml': r'"kind: Secret\ndata:\n  k: x"',
        'tool/decoded': 'sandi lama: $pw.',
        'tool/plain-token': tok,
        'other': 'metadata: aman',
      };
      final ann = (maskSecret(s)['metadata'] as Map)['annotations'] as Map;
      expect(ann.remove('other'), 'metadata: aman');
      expect(ann, hasLength(6));
      expect(ann.values.toSet(), {kMaskedValue});
    });

    test('decoded values: trailing newline and JSON-escaped forms', () {
      const value = 'palsu"kutip';
      final m = maskSecret({
        'metadata': {
          'annotations': {
            'a': r'{"x":"palsu\"kutip"}',
            'b': 'ya',
            'c': 'bagaimana', // nilai pendek hanya dicocokkan utuh
          },
        },
        'data': {
          'k': base64.encode(utf8.encode('$value\n')),
          'pendek': base64.encode(utf8.encode('ya')),
          'rusak': '%%%',
          'biner': base64.encode([255, 254, 0]),
        },
      });
      expect((m['metadata'] as Map)['annotations'], {
        'a': kMaskedValue,
        'b': kMaskedValue,
        'c': 'bagaimana',
      });
    });

    test('displayObject: adds type meta, masks Secret even without kind', () {
      final s = secret()
        ..remove('kind')
        ..remove('apiVersion');
      final before = jsonEncode(s);
      final o = displayObject(s, apiVersion: 'v1', kind: 'Secret');
      expect(o.keys.take(2), ['apiVersion', 'kind']);
      final y = toYaml(o);
      expect(y, startsWith('apiVersion: v1\nkind: Secret\n'));
      expect(y, isNot(contains('last-applied')));
      for (final leak in [b64pw, b64tok, pw, tok]) {
        expect(y, isNot(contains(leak)));
      }
      expect(jsonEncode(s), before);
    });

    test('displayObject: ConfigMap keeps its data', () {
      final o = displayObject(
        {'data': {'a': 'b'}},
        apiVersion: 'v1',
        kind: 'ConfigMap',
      );
      expect(o['data'], {'a': 'b'});
    });

    test('displayObject: a CRD of kind Secret is masked too', () {
      final o = displayObject(
        {'data': {'a': 'b'}, 'stringData': {'c': 'd'}},
        apiVersion: 'x.io/v1',
        kind: 'Secret',
      );
      expect(o['data'], {'a': kMaskedValue});
      expect(o['stringData'], {'c': kMaskedValue});
    });

    test('secret without data', () {
      expect(maskSecret({'kind': 'Secret', 'type': 'x'}),
          {'kind': 'Secret', 'type': 'x'});
    });
  });
}
