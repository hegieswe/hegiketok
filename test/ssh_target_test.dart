import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/ssh/ssh_target.dart';

void main() {
  SshTarget t(String host, {String? user, int? port}) =>
      SshTarget(host: host, user: user, port: port);

  group('parseSshTarget', () {
    test('host polos', () {
      expect(parseSshTarget('10.0.0.5'), t('10.0.0.5'));
      expect(parseSshTarget('  web.example.com  '), t('web.example.com'));
    });

    test('user@host dan host:port', () {
      expect(parseSshTarget('root@10.0.0.5'), t('10.0.0.5', user: 'root'));
      expect(parseSshTarget('10.0.0.5:2222'), t('10.0.0.5', port: 2222));
      expect(parseSshTarget('deploy@web.example.com:2200'),
          t('web.example.com', user: 'deploy', port: 2200));
    });

    test('perintah ssh utuh', () {
      expect(parseSshTarget('ssh root@10.0.0.5'), t('10.0.0.5', user: 'root'));
      expect(parseSshTarget('ssh -p 2222 root@10.0.0.5'),
          t('10.0.0.5', user: 'root', port: 2222));
      expect(parseSshTarget('ssh root@10.0.0.5 -p 2222'),
          t('10.0.0.5', user: 'root', port: 2222));
      expect(parseSshTarget('ssh -p2222 root@10.0.0.5'),
          t('10.0.0.5', user: 'root', port: 2222));
      expect(parseSshTarget('SSH -l deploy web.example.com'),
          t('web.example.com', user: 'deploy'));
      expect(parseSshTarget('ssh web.example.com -l deploy'),
          t('web.example.com', user: 'deploy'));
    });

    test('opsi lain dilewati beserta nilainya', () {
      expect(
          parseSshTarget(
              'ssh -i ~/.ssh/id_ed25519 -o StrictHostKeyChecking=no -A '
              '-J bastion.example.com deploy@10.0.3.10'),
          t('10.0.3.10', user: 'deploy'));
      expect(parseSshTarget('ssh -v -4 host.example.com'),
          t('host.example.com'));
    });

    test('perintah jarak jauh setelah tujuan diabaikan', () {
      expect(parseSshTarget('ssh deploy@10.0.0.5 uptime'),
          t('10.0.0.5', user: 'deploy'));
      expect(parseSshTarget('ssh deploy@10.0.0.5 ls -la /var'),
          t('10.0.0.5', user: 'deploy'));
      // Opsi milik perintah jarak jauh tidak ditafsirkan sebagai opsi ssh.
      expect(parseSshTarget('ssh 10.0.0.5 grep -l root /etc/passwd'),
          t('10.0.0.5'));
      expect(parseSshTarget('ssh 10.0.0.5 nc -p 9000 localhost'),
          t('10.0.0.5'));
    });

    test('URL ssh://', () {
      expect(parseSshTarget('ssh://deploy@web.example.com:2200'),
          t('web.example.com', user: 'deploy', port: 2200));
      expect(parseSshTarget('ssh://web.example.com/'), t('web.example.com'));
      expect(parseSshTarget('ssh://git@example.com:22/repo.git'),
          t('example.com', user: 'git', port: 22));
    });

    test('IPv6', () {
      expect(parseSshTarget('[2001:db8::1]:2222'),
          t('2001:db8::1', port: 2222));
      expect(parseSshTarget('root@[::1]'), t('::1', user: 'root'));
      // Alamat IPv6 polos: titik dua terakhir bukan port.
      expect(parseSshTarget('2001:db8::1'), t('2001:db8::1'));
      expect(parseSshTarget('fe80::1'), t('fe80::1'));
    });

    test('port tidak sah diabaikan (bagian itu tetap dianggap host)', () {
      expect(parseSshTarget('host:abc'), t('host:abc'));
      expect(parseSshTarget('host:0'), t('host:0'));
      expect(parseSshTarget('host:70000'), t('host:70000'));
      expect(parseSshTarget('ssh -p abc host'), t('host'));
    });

    test('yang tidak bisa diurai → null', () {
      expect(parseSshTarget(''), isNull);
      expect(parseSshTarget('   '), isNull);
      expect(parseSshTarget('ssh'), isNull);
      expect(parseSshTarget('ssh -p 22'), isNull);
      expect(parseSshTarget('root@'), isNull);
      expect(parseSshTarget('[::1'), isNull);
    });

    test('user yang mengandung @ dipisah di @ terakhir', () {
      expect(parseSshTarget('alice@corp@10.0.0.5'),
          t('10.0.0.5', user: 'alice@corp'));
    });
  });
}
