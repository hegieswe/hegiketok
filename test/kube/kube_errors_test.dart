import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_credentials.dart';
import 'package:nexus_term/src/kube/kube_errors.dart';
import 'package:nexus_term/src/kube/kube_transport.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';

final _ctx = KubeContext(
  sourcePath: '/cfg',
  name: 'acme-prod',
  cluster: KubeCluster(
    name: 'acme',
    server: Uri.parse('https://k8s.acme.io:6443'),
    tlsServerName: 'api.internal.acme.io',
  ),
  user: const KubeUser(name: 'dev', token: 'RAHASIA-TOKEN-123'),
);

Map<String, dynamic> _status(
  int code,
  String reason,
  String message, {
  Map<String, dynamic>? details,
}) => {
  'kind': 'Status',
  'apiVersion': 'v1',
  'status': 'Failure',
  'message': message,
  'reason': reason,
  'details': ?details,
  'code': code,
};

void main() {
  group('describeKubeError', () {
    test('SocketException → unreachable, sebut host API server', () {
      final f = describeKubeError(
        const SocketException(
          'Connection refused',
          osError: OSError('Connection refused', 61),
        ),
        context: _ctx,
      );
      expect(f.kind, KubeFailureKind.unreachable);
      expect(f.message, contains('API server k8s.acme.io tidak terjangkau'));
      expect(f.hint, isNotNull);
    });

    test('SocketException tanpa konteks tetap terbaca', () {
      final f = describeKubeError(const SocketException('Network down'));
      expect(f.kind, KubeFailureKind.unreachable);
      expect(f.message, contains('tidak terjangkau'));
    });

    test('TimeoutException → unreachable (tidak merespons)', () {
      final f = describeKubeError(TimeoutException('x'), context: _ctx);
      expect(f.kind, KubeFailureKind.unreachable);
      expect(f.message, contains('k8s.acme.io'));
    });

    test('HandshakeException → tls, sebut host yang diverifikasi', () {
      final f = describeKubeError(
        const HandshakeException('CERTIFICATE_VERIFY_FAILED'),
        context: _ctx,
      );
      expect(f.kind, KubeFailureKind.tls);
      expect(f.message, contains('api.internal.acme.io'));
      expect(f.hint, contains('tls-server-name'));
      expect(f.hint, contains('Kemungkinan'));
      expect(f.hint, contains('serverAuth'));
    });

    test('KubeTransportException dipetakan dari kind, bukan teks', () {
      KubeFailure f(String msg, KubeTransportErrorKind kind, {String? hint}) =>
          describeKubeError(
            KubeTransportException(msg, hint: hint, kind: kind),
          );

      final tls = f(
        'Sertifikat TLS proxy p:3128 tidak bisa diverifikasi.',
        KubeTransportErrorKind.tls,
      );
      expect(tls.kind, KubeFailureKind.tls);
      expect(
        tls.message,
        'Sertifikat TLS proxy p:3128 tidak bisa diverifikasi.',
      );

      final down = f(
        'Tidak bisa tersambung ke proxy p:3128 (refused).',
        KubeTransportErrorKind.unreachable,
        hint: 'Periksa alamat proxy.',
      );
      expect(down.kind, KubeFailureKind.unreachable);
      expect(down.hint, 'Periksa alamat proxy.');

      // Jabat tangan TLS proxy yang macet = tak terjangkau, bukan TLS.
      expect(
        f(
          'Proxy p tidak menyelesaikan jabat tangan TLS dalam 15 detik.',
          KubeTransportErrorKind.unreachable,
        ).kind,
        KubeFailureKind.unreachable,
      );
      // Nama buatan pengguna (mis. cluster "tls-sertifikat") tidak mengubah
      // jenisnya.
      expect(
        f(
          'Berkas CA cluster "tls-sertifikat-proxy" tidak bisa dibaca.',
          KubeTransportErrorKind.config,
        ).kind,
        KubeFailureKind.other,
      );
      expect(
        f(
          'Skema proxy "ftp" tidak didukung.',
          KubeTransportErrorKind.config,
        ).kind,
        KubeFailureKind.other,
      );
      final pa = f(
        'Proxy p:3128 meminta autentikasi (HTTP 407).',
        KubeTransportErrorKind.proxyAuth,
        hint: 'Tambahkan user:pass ke URL proxy.',
      );
      expect(pa.kind, KubeFailureKind.auth);
      expect(pa.hint, 'Tambahkan user:pass ke URL proxy.');
    });

    test('403 bukan Status (HTML proxy/WAF) → tanpa hint RBAC, tanpa HTML', () {
      final f = describeKubeError(
        KubeApiException(
          403,
          text: '<html><body><h1>Access denied by WAF</h1></body></html>',
        ),
        context: _ctx,
      );
      expect(f.kind, KubeFailureKind.forbidden);
      expect(f.full, isNot(contains('<')));
      expect(f.full, isNot(contains('RBAC')));
      expect(f.hint, contains('proxy'));
    });

    test('5xx berbody HTML → pesan tanpa HTML', () {
      final f = describeKubeError(
        KubeApiException(502, text: '<!DOCTYPE html><html>Bad gateway</html>'),
      );
      expect(f.kind, KubeFailureKind.server);
      expect(f.full, isNot(contains('<')));
    });

    test('3xx (pengalihan ke SSO) → pesan sendiri, hanya host', () {
      final f = describeKubeError(
        KubeApiException(
          302,
          location: 'https://sso.acme.io/login?state=RAHASIA',
        ),
        context: _ctx,
      );
      expect(f.kind, KubeFailureKind.auth);
      expect(f.status, 302);
      expect(f.message, contains('sso.acme.io'));
      expect(f.full, isNot(contains('RAHASIA')));
      expect(f.message, contains('login'));
    });

    test('TypeError (JSON tak sesuai bentuk) → other yang terbaca', () {
      Object? err;
      try {
        // ignore: unused_local_variable
        final s = (<String, dynamic>{'a': 1})['a'] as String;
      } catch (e) {
        err = e;
      }
      final f = describeKubeError(err!, context: _ctx);
      expect(f.kind, KubeFailureKind.other);
      expect(f.message, contains('format'));
      expect(f.message, isNot(contains('subtype')));
    });

    test('KubeAuthException → auth dengan hint aslinya', () {
      final f = describeKubeError(
        KubeAuthException(
          'Plugin login "aws" tidak ditemukan.',
          hint: 'Pasang AWS CLI.',
        ),
      );
      expect(f.kind, KubeFailureKind.auth);
      expect(f.message, 'Plugin login "aws" tidak ditemukan.');
      expect(f.hint, 'Pasang AWS CLI.');
    });

    test('401 → auth, tanpa membocorkan token', () {
      final f = describeKubeError(
        KubeApiException(
          401,
          status: _status(401, 'Unauthorized', 'Unauthorized'),
        ),
        context: _ctx,
      );
      expect(f.kind, KubeFailureKind.auth);
      expect(f.status, 401);
      expect(f.message, contains('acme'));
      expect(f.full, isNot(contains('RAHASIA')));
    });

    test('403 Forbidden → verb/resource/namespace dari Status', () {
      final f = describeKubeError(
        KubeApiException(
          403,
          status: _status(
            403,
            'Forbidden',
            'pods is forbidden: User "dev" cannot list resource "pods" in API '
                'group "" in the namespace "team-a"',
            details: {'kind': 'pods', 'group': ''},
          ),
        ),
        context: _ctx,
      );
      expect(f.kind, KubeFailureKind.forbidden);
      expect(f.status, 403);
      expect(f.message, contains('list'));
      expect(f.message, contains('pods'));
      expect(f.message, contains('team-a'));
      expect(f.hint, contains('RBAC'));
    });

    test('403 memakai details (nama, grup) + konteks permintaan', () {
      final f = describeKubeError(
        KubeApiException(
          403,
          status: _status(
            403,
            'Forbidden',
            'forbidden',
            details: {'kind': 'deployments', 'group': 'apps', 'name': 'web'},
          ),
          request: const KubeRequestInfo(
            verb: 'patch',
            group: 'apps',
            resource: 'deployments',
            namespace: 'shop',
            name: 'web',
          ),
        ),
      );
      expect(f.kind, KubeFailureKind.forbidden);
      expect(
        f.message,
        'Tidak ada izin patch deployments "web" di namespace '
        '"shop".',
      );
      expect(f.hint, contains('deployments.apps'));
    });

    test('403 metrik menyebut grupnya: "nodes" saja berarti izin lain', () {
      KubeFailure deny(String group) => describeKubeError(
        KubeApiException(
          403,
          status: {
            'kind': 'Status',
            'reason': 'Forbidden',
            'message': 'nodes is forbidden',
            'details': {'group': group, 'kind': 'nodes'},
            'code': 403,
          },
          request: KubeRequestInfo(
            verb: 'list',
            group: group,
            resource: 'nodes',
          ),
        ),
      );
      expect(
        deny('metrics.k8s.io').message,
        'Tidak ada izin list nodes.metrics.k8s.io di tingkat cluster.',
      );
      expect(deny('').message, 'Tidak ada izin list nodes di tingkat cluster.');
    });

    test('403 cluster-scoped', () {
      final f = describeKubeError(
        KubeApiException(
          403,
          status: _status(403, 'Forbidden', 'x', details: {'kind': 'nodes'}),
          request: const KubeRequestInfo(verb: 'list', resource: 'nodes'),
        ),
      );
      expect(f.message, 'Tidak ada izin list nodes di tingkat cluster.');
    });

    test('404 → notFound dengan nama objek', () {
      final f = describeKubeError(
        KubeApiException(
          404,
          status: _status(
            404,
            'NotFound',
            'pods "api-1" not found',
            details: {'name': 'api-1', 'kind': 'pods'},
          ),
          request: const KubeRequestInfo(
            verb: 'get',
            resource: 'pods',
            namespace: 'team-a',
            name: 'api-1',
          ),
        ),
      );
      expect(f.kind, KubeFailureKind.notFound);
      expect(f.message, contains('"api-1"'));
      expect(f.message, contains('team-a'));
    });

    test('404 polos (tanpa Status) → notFound', () {
      final f = describeKubeError(
        KubeApiException(404, text: '404 page not found'),
      );
      expect(f.kind, KubeFailureKind.notFound);
    });

    test('404 "could not find the requested resource" → tooOld', () {
      final f = describeKubeError(
        KubeApiException(
          404,
          status: _status(
            404,
            'NotFound',
            'the server could not find the requested resource',
          ),
          request: const KubeRequestInfo(
            verb: 'list',
            group: 'gateway.networking.k8s.io',
            resource: 'gateways',
          ),
        ),
      );
      expect(f.kind, KubeFailureKind.tooOld);
      expect(f.message, contains('gateway.networking.k8s.io'));
    });

    test('409 → conflict; 410 → gone; 5xx/429 → server', () {
      expect(
        describeKubeError(
          KubeApiException(409, status: _status(409, 'Conflict', 'c')),
        ).kind,
        KubeFailureKind.conflict,
      );
      final gone = describeKubeError(
        KubeApiException(410, status: _status(410, 'Expired', 'too old')),
      );
      expect(gone.kind, KubeFailureKind.gone);
      expect(gone.status, 410);
      expect(
        describeKubeError(KubeApiException(503, text: 'unavailable')).kind,
        KubeFailureKind.server,
      );
      expect(
        describeKubeError(
          KubeApiException(429, status: _status(429, 'TooManyRequests', 'x')),
        ).kind,
        KubeFailureKind.server,
      );
    });

    test('422 → other, pesan validasi server ikut', () {
      final f = describeKubeError(
        KubeApiException(
          422,
          status: _status(422, 'Invalid', 'spec.replicas: Invalid value: -1'),
        ),
      );
      expect(f.kind, KubeFailureKind.other);
      expect(f.message, contains('spec.replicas'));
    });

    test('422 karena JSON patch `test` resourceVersion gagal → conflict '
        '(objek berubah)', () {
      for (final msg in [
        // evanphx/json-patch v5 (API server baru) dan v4, lalu FakeKubeApi.
        'the server rejected our request due to an error in our request: '
            'testing value /metadata/resourceVersion failed: test failed',
        'Testing value /metadata/resourceVersion failed',
        'test failed at /metadata/resourceVersion',
      ]) {
        final f = describeKubeError(
          KubeApiException(422, status: _status(422, 'Invalid', msg)),
        );
        expect(f.kind, KubeFailureKind.conflict, reason: msg);
        expect(f.status, 422);
        expect(f.message, contains('sudah berubah'));
      }
      // `test` lain tetap galat validasi biasa.
      final other = describeKubeError(
        KubeApiException(
          422,
          status: _status(422, 'Invalid', 'testing value /spec/replicas failed'),
        ),
      );
      expect(other.kind, KubeFailureKind.other);
    });

    // Jawaban persis API server lab (k3s v1.31.5), dicek 24 Des 2026.
    test('lab: JSON patch `test` yang gagal → 422 pesan umum; tetap other '
        '(pemanggil yang memastikan lewat GET)', () {
      final f = describeKubeError(
        KubeApiException(
          422,
          status: jsonDecode(
            '{"kind":"Status","apiVersion":"v1","metadata":{},"status":'
            '"Failure","message":"the server rejected our request due to an '
            'error in our request","reason":"Invalid","details":{},'
            '"code":422}',
          ) as Map<String, dynamic>,
        ),
      );
      expect(f.kind, KubeFailureKind.other);
      expect(f.status, 422);
    });

    test('lab: patch dengan metadata.uid lain → 422 field is immutable → '
        'conflict (objek sudah diganti)', () {
      final f = describeKubeError(
        KubeApiException(
          422,
          status: jsonDecode(
            '{"kind":"Status","apiVersion":"v1","metadata":{},"status":'
            '"Failure","message":"Deployment.apps \\"uji\\" is invalid: '
            'metadata.uid: Invalid value: \\"00000000-0000-0000-0000-'
            '000000000000\\": field is immutable","reason":"Invalid",'
            '"details":{"name":"uji","group":"apps","kind":"Deployment",'
            '"causes":[{"reason":"FieldValueInvalid","message":"Invalid '
            'value: \\"00000000-0000-0000-0000-000000000000\\": field is '
            'immutable","field":"metadata.uid"}]},"code":422}',
          ) as Map<String, dynamic>,
        ),
      );
      expect(f.kind, KubeFailureKind.conflict);
      expect(f.status, 422);
      expect(f.message, contains('diganti'));
      // Field lain yang tidak bisa diubah tetap galat validasi biasa.
      final other = describeKubeError(
        KubeApiException(
          422,
          status: _status(
            422,
            'Invalid',
            'Deployment.apps "uji" is invalid: spec.selector: Invalid value: '
                'x: field is immutable',
            details: {
              'causes': [
                {
                  'reason': 'FieldValueInvalid',
                  'message': 'field is immutable',
                  'field': 'spec.selector',
                },
              ],
            },
          ),
        ),
      );
      expect(other.kind, KubeFailureKind.other);
    });

    test('lab: DELETE dengan prasyarat uid lama → 409 → conflict (diganti); '
        'resourceVersion lama → conflict (berubah)', () {
      final uid = describeKubeError(
        KubeApiException(
          409,
          status: jsonDecode(
            '{"kind":"Status","apiVersion":"v1","metadata":{},"status":'
            '"Failure","message":"Operation cannot be fulfilled on ConfigMap '
            '\\"c1\\": the UID in the precondition '
            '(fcf24c0c-f232-41a2-9a19-851cfa4577b3) does not match the UID in '
            'record (31e35614-64bd-4690-8d6b-1fb2f16fb0cf). The object might '
            'have been deleted and then recreated","reason":"Conflict",'
            '"details":{"name":"c1","kind":"ConfigMap"},"code":409}',
          ) as Map<String, dynamic>,
        ),
      );
      expect(uid.kind, KubeFailureKind.conflict);
      expect(uid.status, 409);
      expect(uid.message, contains('diganti'));
      final rv = describeKubeError(
        KubeApiException(
          409,
          status: jsonDecode(
            '{"kind":"Status","apiVersion":"v1","metadata":{},"status":'
            '"Failure","message":"Operation cannot be fulfilled on ConfigMap '
            '\\"c1\\": the ResourceVersion in the precondition (241409) '
            'does not match the ResourceVersion in record (241422). The '
            'object might have been modified","reason":"Conflict",'
            '"details":{"name":"c1","kind":"ConfigMap"},"code":409}',
          ) as Map<String, dynamic>,
        ),
      );
      expect(rv.kind, KubeFailureKind.conflict);
      expect(rv.message, contains('sudah berubah'));
    });

    test('HttpException (koneksi putus) → unreachable', () {
      final f = describeKubeError(
        const HttpException('Connection closed while receiving data'),
        context: _ctx,
      );
      expect(f.kind, KubeFailureKind.unreachable);
    });

    test('KubeFailure diteruskan apa adanya', () {
      final orig = KubeFailure(KubeFailureKind.gone, 'x');
      expect(identical(describeKubeError(orig), orig), isTrue);
    });

    test('galat lain → other, dipendekkan', () {
      final f = describeKubeError(Exception('a' * 500));
      expect(f.kind, KubeFailureKind.other);
      expect(f.message.length, lessThan(220));
    });

    test('galat pemrograman → hanya jenisnya; teksnya bisa memuat nilai', () {
      final f = describeKubeError(ArgumentError.value('TOKEN-PALSU', 'header'));
      expect(f.kind, KubeFailureKind.other);
      expect(f.full, contains('ArgumentError'));
      expect(f.full, isNot(contains('TOKEN-PALSU')));
    });

    test('401: perintah plugin disebut tanpa argumennya', () {
      final f = describeKubeError(
        KubeApiException(401),
        context: KubeContext(
          sourcePath: '/k',
          name: 'x',
          cluster: KubeCluster(name: 'c', server: Uri.parse('https://a:1')),
          user: const KubeUser(
            name: 'u',
            exec: KubeExecConfig(command: 'login --token TOKEN-PALSU'),
          ),
        ),
      );
      expect(f.full, contains('"login …"'));
      expect(f.full, isNot(contains('TOKEN-PALSU')));
    });
  });
}
