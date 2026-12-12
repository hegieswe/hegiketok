import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';

const _two = '''
apiVersion: v1
kind: Config
current-context: dev
clusters:
- name: c1
  cluster:
    server: https://10.0.0.1:6443
    certificate-authority-data: Q0E=
    certificate-authority: ca.crt
    tls-server-name: api.internal
    proxy-url: http://proxy:3128
- name: c2
  cluster:
    server: https://10.0.0.2:6443
    insecure-skip-tls-verify: true
users:
- name: u1
  user:
    token: tok1
    tokenFile: tok.txt
    client-certificate: ../certs/c.crt
    client-key: ~/k/key.pem
- name: u2
  user:
    username: admin
    password: pw
contexts:
- name: dev
  context: {cluster: c1, user: u1, namespace: apps}
- name: prod
  context: {cluster: c2, user: u2}
- name: brokenCluster
  context: {cluster: nope, user: u1}
- name: brokenUser
  context: {cluster: c1, user: nope}
''';

const _exec = '''
clusters:
- name: c
  cluster: {server: "https://x:1"}
users:
- name: v1
  user:
    exec:
      apiVersion: client.authentication.k8s.io/v1
      command: aws
      args: [eks, get-token]
      env:
      - {name: AWS_PROFILE, value: prod}
      interactiveMode: Never
- name: beta
  user:
    exec:
      apiVersion: client.authentication.k8s.io/v1beta1
      command: gke-gcloud-auth-plugin
- name: legacy
  user:
    auth-provider: {name: gcp, config: {}}
contexts:
- {name: a, context: {cluster: c, user: v1}}
- {name: b, context: {cluster: c, user: beta}}
- {name: c, context: {cluster: c, user: legacy}}
''';

String _cfg(String ctx, String server) =>
    '''
current-context: $ctx
clusters: [{name: c, cluster: {server: "$server"}}]
users: [{name: u, user: {token: t}}]
contexts: [{name: $ctx, context: {cluster: c, user: u}}]
''';

void main() {
  group('parseKubeconfig', () {
    test('dua konteks, field dasar, dan konteks rusak masuk problems', () {
      final l = parseKubeconfig(_two, sourcePath: '/h/.kube/config');
      expect(l.currentContext, 'dev');
      expect(l.contexts.map((c) => c.name), ['dev', 'prod']);
      final dev = l.contexts[0];
      expect(dev.cluster.server, Uri.parse('https://10.0.0.1:6443'));
      expect(dev.cluster.caData, 'Q0E=');
      expect(dev.user.token, 'tok1');
      expect(dev.namespace, 'apps');
      expect(l.contexts[1].namespace, isNull);
      expect(l.contexts[1].cluster.insecureSkipTlsVerify, isTrue);
      expect(l.contexts[1].user.username, 'admin');
      expect(l.contexts[1].user.password, 'pw');
      expect(l.problems, hasLength(2));
      expect(l.problems.every((p) => p.path == '/h/.kube/config'), isTrue);
    });

    test('path relatif diselesaikan ke folder sourcePath, ~ dengan home', () {
      final l = parseKubeconfig(
        _two,
        sourcePath: '/h/.kube/config',
        home: '/Users/me',
      );
      final dev = l.contexts[0];
      expect(dev.cluster.caFile, '/h/.kube/ca.crt');
      expect(dev.user.tokenFile, '/h/.kube/tok.txt');
      expect(dev.user.clientCertFile, '/h/certs/c.crt');
      expect(dev.user.clientKeyFile, '/Users/me/k/key.pem');
    });

    test('exec v1, v1beta1, env list, auth-provider lama', () {
      final l = parseKubeconfig(_exec, sourcePath: '/x/config');
      final a = l.contexts[0].user.exec!;
      expect(a.apiVersion, 'client.authentication.k8s.io/v1');
      expect(a.command, 'aws');
      expect(a.args, ['eks', 'get-token']);
      expect(a.env, {'AWS_PROFILE': 'prod'});
      expect(a.interactiveMode, 'Never');
      final b = l.contexts[1].user.exec!;
      expect(b.apiVersion, 'client.authentication.k8s.io/v1beta1');
      expect(b.args, isEmpty);
      expect(b.env, isEmpty);
      expect(l.contexts[2].user.authProviderName, 'gcp');
      expect(l.contexts[2].user.exec, isNull);
    });

    test('proxy-url dan tls-server-name terbaca', () {
      final c = parseKubeconfig(_two, sourcePath: '/h/config').contexts[0];
      expect(c.cluster.proxyUrl, Uri.parse('http://proxy:3128'));
      expect(c.cluster.tlsServerName, 'api.internal');
    });

    test('YAML rusak -> pesan menyebut baris, tidak mengutip isi berkas', () {
      // Baris yang rusak bisa memuat token; pesan ini tampil di beranda.
      for (final text in [
        'users:\n- name: a\n  user:\n    token: RAHASIA-PALSU: x\n',
        'users: [a\ntoken: RAHASIA-PALSU',
      ]) {
        final p = parseKubeconfig(text, sourcePath: '/k/config').problems.single;
        expect(p.message, isNot(contains('RAHASIA')));
        expect(p.message, contains(RegExp(r'baris \d+')));
      }
    });

    group('isi berkas tidak bocor ke pesan', () {
      const secret = 'TOKEN-PALSU';
      // Kubeconfig sah; tiap isian bisa diganti nilai yang salah bentuk.
      String file({
        String clusterName = 'c',
        String userName = 'u',
        String contextName = 'x',
        String server = 'https://a:6443',
        String clusterMore = '',
        String user = '{token: t}',
        String cluster = 'c',
        String ref = 'u',
        String namespace = 'ns',
      }) =>
          '''
clusters:
- name: $clusterName
  cluster:
    server: $server
    $clusterMore
users:
- name: $userName
  user: $user
contexts:
- name: $contextName
  context:
    cluster: $cluster
    user: $ref
    namespace: $namespace
''';
      const shapes = {
        'map': '{token: $secret}',
        'daftar': '[$secret]',
        'blok beberapa baris': '|\n      a\n      token $secret',
        'teks beberapa baris': 'a\n      $secret',
        'kutip dengan baris baru': '"a\\ntoken $secret"',
      };

      void clean(KubeconfigLoad l, String why) {
        expect(l.problems, isNotEmpty, reason: why);
        for (final p in l.problems) {
          expect(p.message, isNot(contains(secret)), reason: why);
          expect(p.message, isNot(contains('\n')), reason: why);
        }
        expect(l.contexts, isEmpty, reason: why);
        expect('${l.currentContext}', isNot(contains(secret)), reason: why);
      }

      test('file() sendiri sah', () {
        final l = parseKubeconfig(file(), sourcePath: '/k');
        expect(l.problems, isEmpty);
        expect(l.contexts.single.name, 'x');
      });

      shapes.forEach((shape, v) {
        test('nama, rujukan, dan isian lain berupa $shape', () {
          ({
            'nama cluster': file(clusterName: v),
            'nama pengguna': file(userName: v),
            'nama konteks': file(contextName: v),
            'rujukan cluster': file(cluster: v),
            'rujukan pengguna': file(ref: v),
            'namespace': file(namespace: v),
            'server': file(server: v),
            'tls-server-name': file(clusterMore: 'tls-server-name: $v'),
            'proxy-url': file(clusterMore: 'proxy-url: $v'),
            'certificate-authority':
                file(clusterMore: 'certificate-authority: $v'),
            'tokenFile': file(user: '\n    tokenFile: $v'),
            'client-certificate': file(user: '\n    client-certificate: $v'),
            'client-key': file(user: '\n    client-key: $v'),
            'exec.command': file(user: '\n    exec:\n      command: $v'),
            'auth-provider': file(user: '\n    auth-provider:\n      name: $v'),
          }).forEach((field, text) {
            clean(parseKubeconfig(text, sourcePath: '/k'), '$field: $shape');
          });
        });
      });

      test('kredensial bukan teks ditolak, bukan dijadikan teks', () {
        for (final v in ['{a: $secret}', '[$secret]']) {
          for (final field in [
            'token',
            'username',
            'password',
            'client-certificate-data',
            'client-key-data',
          ]) {
            clean(
              parseKubeconfig(
                file(user: '\n    $field: $v'),
                sourcePath: '/k',
              ),
              field,
            );
          }
          for (final user in [
            '{exec: {command: a, args: [$v]}}',
            '{exec: {command: a, env: [{name: A, value: $v}]}}',
            '{exec: $v}',
            '{exec: $secret}',
            '{auth-provider: $secret}',
          ]) {
            clean(parseKubeconfig(file(user: user), sourcePath: '/k'), user);
          }
        }
      });

      test('server tanpa skema http(s)/host ditolak tanpa dikutip', () {
        for (final v in [secret, 'token:$secret', '"https://a/$secret b"']) {
          clean(parseKubeconfig(file(server: v), sourcePath: '/k'), v);
        }
      });

      test('proxy-url tanpa host ditolak, bukan diabaikan atau dikutip', () {
        for (final v in [secret, '$secret:8080', 'http://']) {
          clean(
            parseKubeconfig(
              file(clusterMore: 'proxy-url: "$v"'),
              sourcePath: '/k',
            ),
            v,
          );
        }
      });

      test('perintah exec ditampilkan tanpa argumen yang ikut tertulis', () {
        expect(
          const KubeExecConfig(command: 'login --token $secret').displayCommand,
          'login …',
        );
        expect(
          const KubeExecConfig(command: '/opt/bin/aws').displayCommand,
          '/opt/bin/aws',
        );
      });

      test('kredensial beberapa baris (data sertifikat) tetap diterima', () {
        final l = parseKubeconfig(
          file(user: '\n    client-key-data: |\n      QUJD\n      REVG'),
          sourcePath: '/k',
        );
        expect(l.problems, isEmpty);
        expect(l.contexts.single.user.clientKeyData, 'QUJD\nREVG\n');
      });
    });

    test('YAML rusak -> kosong + satu problem, tanpa exception', () {
      final l = parseKubeconfig('a: [unclosed\n  - : x', sourcePath: '/bad');
      expect(l.contexts, isEmpty);
      expect(l.problems, hasLength(1));
      expect(l.problems.single.path, '/bad');
      expect(l.problems.single.message, isNotEmpty);
    });
  });

  group('kubeconfigPaths', () {
    test('KUBECONFIG dipisah ":" lalu extraFiles, tanpa duplikat', () {
      expect(
        kubeconfigPaths(
          home: '/h',
          kubeconfigEnv: '/a:/b:/a',
          extraFiles: ['/b', '/c'],
        ),
        ['/a', '/b', '/c'],
      );
    });
    test('kosong -> ~/.kube/config', () {
      expect(kubeconfigPaths(home: '/h', kubeconfigEnv: ''), [
        '/h/.kube/config',
      ]);
      expect(kubeconfigPaths(home: '/h'), ['/h/.kube/config']);
    });
  });

  group('loadKubeconfigs', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('kubecfg'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('KUBECONFIG=a:b:hilang', () async {
      final a = File('${dir.path}/a')
        ..writeAsStringSync(_cfg('x', 'https://a:1'));
      final b = File('${dir.path}/b')
        ..writeAsStringSync(_cfg('y', 'https://b:1'));
      final missing = '${dir.path}/hilang';
      final l = await loadKubeconfigs(
        home: dir.path,
        kubeconfigEnv: '${a.path}:${b.path}:$missing',
      );
      expect(l.contexts.map((c) => c.name), ['x', 'y']);
      expect(l.problems, hasLength(1));
      expect(l.problems.single.path, missing);
    });

    test('nama konteks sama dari dua berkas -> key berbeda', () async {
      final a = File('${dir.path}/a')
        ..writeAsStringSync(_cfg('same', 'https://a:1'));
      final b = File('${dir.path}/b')
        ..writeAsStringSync(_cfg('same', 'https://b:1'));
      final l = await loadKubeconfigs(
        home: dir.path,
        kubeconfigEnv: a.path,
        extraFiles: [b.path],
      );
      expect(l.contexts, hasLength(2));
      expect(l.contexts[0].key, '${a.path}#same');
      expect(l.contexts[1].key, '${b.path}#same');
      expect(l.currentContext, 'same');
    });
  });

  group('rujukan antar-berkas KUBECONFIG', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('kube_merge_'));
    tearDown(() => dir.deleteSync(recursive: true));

    String write(String name, String yaml) {
      final f = File('${dir.path}/$name');
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(yaml);
      return f.path;
    }

    String cluster(String name, String server, [String more = '']) =>
        'clusters:\n- name: $name\n  cluster: {server: "$server"$more}\n';
    String user(String name, String token) =>
        'users:\n- name: $name\n  user: {token: $token}\n';
    String ctx(String name, String cluster, String user) =>
        'contexts:\n- name: $name\n  context: {cluster: $cluster, user: $user}\n';

    Future<KubeconfigLoad> load(List<String> env, [List<String> extra = const []]) =>
        loadKubeconfigs(
          home: dir.path,
          kubeconfigEnv: env.join(':'),
          extraFiles: extra,
        );

    test('cluster dan pengguna dicari di berkas lain, urut, yang pertama '
        'menang', () async {
      final a = write('a', ctx('c', 'k', 'u'));
      final b = write('b/config', cluster('k', 'https://b:6443', ', certificate-authority: ca.crt'));
      final c = write('c', cluster('k', 'https://c:6443') + user('u', 'tok-c'));
      final r = await load([a, b, c]);
      expect(r.problems, isEmpty);
      final x = r.contexts.single;
      expect(x.sourcePath, a);
      expect(x.cluster.server.host, 'b');
      expect(x.user.token, 'tok-c');
      // Path relatif mengikuti berkas yang mendefinisikannya.
      expect(x.cluster.caFile, '${dir.path}/b/ca.crt');
    });

    test('berkas konteks sendiri didahulukan walau bukan yang pertama',
        () async {
      final a = write('a', cluster('k', 'https://a:6443') + user('u', 'tok-a'));
      final b = write(
        'b',
        cluster('k', 'https://b:6443') + user('u', 'tok-b') + ctx('c', 'k', 'u'),
      );
      final x = (await load([a, b])).contexts.single;
      expect(x.cluster.server.host, 'b');
      expect(x.user.token, 'tok-b');
    });

    test('entri sendiri yang rusak tidak diganti diam-diam dari berkas lain',
        () async {
      final a = write(
        'a',
        cluster('k', 'bukan alamat') + user('u', 'tok-a') + ctx('c', 'k', 'u'),
      );
      final b = write('b', cluster('k', 'https://b:6443'));
      final r = await load([a, b]);
      expect(r.contexts, isEmpty);
      expect(r.problems.map((p) => p.message).join(), contains('"c"'));
    });

    test('berkas rusak di antaranya menghentikan pencarian: pengguna bernama '
        'sama dari berkas sesudahnya tidak dipakai', () async {
      const broken = 'users:\n- name: admin\n  user: {token: A\n';
      final b = write('b', cluster('b', 'https://b:6443') + ctx('b', 'b', 'admin'));
      final c = write('c', user('admin', 'tok-c'));
      for (final content in [broken, 'bukan kubeconfig']) {
        final a = write('a', content);
        for (final order in [[a, b, c], [b, a, c]]) {
          final r = await load(order);
          expect(r.contexts, isEmpty, reason: '$order');
          final p = r.problems.singleWhere((p) => p.path == b).message;
          expect(p, allOf(contains('"admin"'), contains(a)));
          expect(p, isNot(contains('token')));
        }
        // Sesudah entri yang dicari ketemu, berkas rusak tidak berpengaruh.
        expect((await load([b, c, a])).contexts.single.user.token, 'tok-c');
      }
    });

    test('berkas tak terbaca menghentikan pencarian; yang tidak ada atau '
        'kosong tidak', () async {
      final b = write('b', cluster('b', 'https://b:6443') + ctx('b', 'b', 'admin'));
      final c = write('c', user('admin', 'tok-c'));
      final folder = (Directory('${dir.path}/a')..createSync()).path;
      final r = await load([folder, b, c]);
      expect(r.contexts, isEmpty);
      expect(r.problems.singleWhere((p) => p.path == b).message, contains(folder));

      final empty = write('kosong', '# belum ada isi\n');
      for (final harmless in ['${dir.path}/tidak-ada', empty]) {
        final ok = await load([harmless, b, c]);
        expect(ok.contexts.single.user.token, 'tok-c', reason: harmless);
      }
    });

    test('berkas tambahan dari pengaturan tidak ikut, dua arah', () async {
      final a = write('a', ctx('c', 'k', 'u') + user('u', 'tok-a'));
      final extra = write('x', cluster('k', 'https://x:6443') + ctx('d', 'k', 'u'));
      final r = await load([a], [extra]);
      expect(r.contexts, isEmpty);
      expect(r.problems, hasLength(2));
    });
  });

  test('nama yang tidak lazim tetapi sah diterima apa adanya', () {
    const names = {
      '12345': '12345', // angka tanpa kutip di YAML
      'default/api-lab-example-com:6443/kube:admin':
          'default/api-lab-example-com:6443/kube:admin',
      'tim/api-host:6443/user@contoh.id': 'tim/api-host:6443/user@contoh.id',
      'arn:aws:eks:ap-southeast-3:000000000000:cluster/uji':
          'arn:aws:eks:ap-southeast-3:000000000000:cluster/uji',
    };
    for (final MapEntry(key: raw, value: name) in names.entries) {
      final r = parseKubeconfig('''
clusters:
- name: $raw
  cluster: {server: "https://10.0.0.1:6443"}
users:
- name: $raw
  user: {token: t}
contexts:
- name: $raw
  context:
    cluster: $raw
    user: $raw
    namespace: $raw
current-context: $raw
''', sourcePath: '/cfg/config', home: '/h');
      expect(r.problems, isEmpty, reason: raw);
      expect(r.contexts.single.name, name);
      expect(r.contexts.single.cluster.name, name);
      expect(r.contexts.single.user.name, name);
      expect(r.contexts.single.key, '/cfg/config#$name');
      expect(r.currentContext, name);
    }
  });

  group('perintah plugin exec', () {
    KubeExecConfig exec(String command) => parseKubeconfig('''
clusters:
- name: k
  cluster: {server: "https://10.0.0.1:6443"}
users:
- name: u
  user:
    exec: {command: "$command"}
contexts:
- name: c
  context: {cluster: k, user: u}
''', sourcePath: '/cfg/tim/config', home: '/h').contexts.single.user.exec!;

    test('relatif dengan pemisah path → terhadap folder kubeconfig', () {
      expect(exec('./bin/login').command, '/cfg/tim/bin/login');
      expect(exec('../login.sh').command, '/cfg/login.sh');
      expect(exec('bin/login').command, '/cfg/tim/bin/login');
      expect(exec('/usr/bin/login').command, '/usr/bin/login');
      // Tanpa pemisah: dicari di PATH.
      expect(exec('aws').command, 'aws');
    });

    test('pesan tetap menyebut perintah seperti yang ditulis', () {
      expect(exec('./bin/login').displayCommand, './bin/login');
      expect(exec('./bin/login --token rahasia').displayCommand, './bin/login …');
    });
  });

  group('sameConnection', () {
    KubeContext make({
      String server = 'https://a:6443',
      String? ca,
      String? caFile,
      bool insecure = false,
      String? tlsName,
      String? proxy,
      String? token,
      String? tokenFile,
      String? cert,
      String? certFile,
      String? key,
      String? keyFile,
      String? username,
      String? password,
      String? authProvider,
      KubeExecConfig? exec,
      String? ns,
    }) => KubeContext(
      sourcePath: '/c',
      name: 'x',
      namespace: ns,
      cluster: KubeCluster(
        name: 'c',
        server: Uri.parse(server),
        caData: ca,
        caFile: caFile,
        insecureSkipTlsVerify: insecure,
        tlsServerName: tlsName,
        proxyUrl: proxy == null ? null : Uri.parse(proxy),
      ),
      user: KubeUser(
        name: 'u',
        token: token,
        tokenFile: tokenFile,
        clientCertData: cert,
        clientCertFile: certFile,
        clientKeyData: key,
        clientKeyFile: keyFile,
        username: username,
        password: password,
        authProviderName: authProvider,
        exec: exec,
      ),
    );
    KubeExecConfig exec(List<String> args, Map<String, String> env) =>
        KubeExecConfig(command: 'aws', args: args, env: env);

    test('isi sama (objek berbeda) atau hanya namespace berbeda → sama', () {
      expect(sameConnection(make(), make(ns: 'lain')), isTrue);
      expect(
        sameConnection(
          make(exec: exec(['a'], {'K': 'v'})),
          make(exec: exec(['a'], {'K': 'v'})),
        ),
        isTrue,
      );
    });

    test('path server ikut dibandingkan; garis miring akhir tidak', () {
      const abc = 'https://r/k8s/clusters/c-abc';
      expect(
        sameConnection(
          make(server: abc),
          make(server: 'https://r/k8s/clusters/c-xyz'),
        ),
        isFalse,
      );
      expect(
        sameConnection(make(server: abc), make(server: '$abc/')),
        isTrue,
      );
      expect(sameConnection(make(), make(server: 'https://a:6443/')), isTrue);
      // Userinfo adalah kredensial: tetap dibandingkan.
      expect(
        sameConnection(make(), make(server: 'https://u:p@a:6443')),
        isFalse,
      );
    });

    test('tiap isian koneksi/kredensial yang berubah terdeteksi', () {
      for (final other in [
        make(server: 'https://b:6443'),
        make(ca: 'x'),
        make(caFile: 'x'),
        make(insecure: true),
        make(tlsName: 'x'),
        make(proxy: 'http://p'),
        make(token: 'x'),
        make(tokenFile: 'x'),
        make(cert: 'x'),
        make(certFile: 'x'),
        make(key: 'x'),
        make(keyFile: 'x'),
        make(username: 'x'),
        make(password: 'x'),
        make(authProvider: 'x'),
        make(exec: exec(const [], const {})),
      ]) {
        expect(sameConnection(make(), other), isFalse);
      }
      expect(
        sameConnection(
          make(exec: exec(['a'], {})),
          make(exec: exec(['b'], {})),
        ),
        isFalse,
      );
      expect(
        sameConnection(
          make(exec: exec([], {'K': '1'})),
          make(exec: exec([], {'K': '2'})),
        ),
        isFalse,
      );
    });
  });

  test('impersonation dikenali; isian kosong diabaikan seperti kubectl', () {
    bool reads(String fields) => parseKubeconfig('''
clusters: [{name: c, cluster: {server: "https://a"}}]
users: [{name: u, user: {token: t, $fields}}]
contexts: [{name: x, context: {cluster: c, user: u}}]
''', sourcePath: '/x/config', home: '/x').contexts.single.user.impersonates;

    for (final f in [
      'as: viewer',
      'as-uid: "7"',
      'as-groups: [a]',
      'as-user-extra: {k: [v]}',
    ]) {
      expect(reads(f), isTrue, reason: f);
    }
    expect(
      reads('as: "", as-uid: null, as-groups: [], as-user-extra: {}'),
      isFalse,
    );
  });

  test('isUnencrypted: hanya alamat loopback sungguhan yang tidak keluar', () {
    bool leaves(String server, {String? proxy}) => isUnencrypted(
      KubeCluster(
        name: 'c',
        server: Uri.parse(server),
        proxyUrl: proxy == null ? null : Uri.parse(proxy),
      ),
    );

    for (final u in [
      'http://localhost:8001',
      'http://127.0.0.1:8001',
      'http://127.9.8.7',
      'http://[::1]:8001',
    ]) {
      expect(leaves(u), isFalse, reason: u);
      expect(leaves(u, proxy: 'http://127.0.0.1:3128'), isFalse, reason: u);
      expect(leaves(u, proxy: 'http://proxy.contoh.id'), isTrue, reason: u);
      expect(leaves(u, proxy: 'socks5://127.0.0.1.nip.io:1'), isTrue);
    }
    for (final u in [
      'http://127.corp.example',
      'http://127.0.0.1.nip.io:8080',
      'http://localhost.contoh.id',
      'http://10.0.0.1',
    ]) {
      expect(leaves(u), isTrue, reason: u);
    }
    expect(leaves('https://10.0.0.1', proxy: 'http://p.contoh.id'), isFalse);
  });
}
