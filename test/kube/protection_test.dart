import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kubeconfig.dart';
import 'package:nexus_term/src/kube/protection.dart';

KubeContext ctx(String name, {String cluster = 'c', String server = 'https://10.0.0.1:6443'}) =>
    KubeContext(
      sourcePath: '/k/config',
      name: name,
      cluster: KubeCluster(name: cluster, server: Uri.parse(server)),
      user: const KubeUser(name: 'u'),
    );

void main() {
  const ro = ProtectionLevel.readOnly;
  const ca = ProtectionLevel.careful;
  const pr = ProtectionLevel.production;

  String kind(AccessDecision d) => switch (d) {
        Allowed() => 'allowed',
        NeedsClick(strict: true) => 'strict',
        NeedsClick() => 'click',
        NeedsTypedName() => 'typed',
        Denied() => 'denied',
      };

  group('decideAccess tabel spec 7.2', () {
    final table = <(ProtectionLevel, KubeAction, String)>[
      (ro, KubeAction.viewLogs, 'allowed'),
      (ro, KubeAction.portForward, 'allowed'),
      (ro, KubeAction.shell, 'denied'),
      (ro, KubeAction.kubectlTerminal, 'denied'),
      (ro, KubeAction.mutate, 'denied'),
      (ro, KubeAction.destructive, 'denied'),
      (ca, KubeAction.viewLogs, 'allowed'),
      (ca, KubeAction.portForward, 'allowed'),
      (ca, KubeAction.shell, 'allowed'),
      (ca, KubeAction.kubectlTerminal, 'allowed'),
      (ca, KubeAction.mutate, 'click'),
      (ca, KubeAction.destructive, 'strict'),
      (pr, KubeAction.viewLogs, 'allowed'),
      (pr, KubeAction.portForward, 'click'),
      (pr, KubeAction.shell, 'click'),
      (pr, KubeAction.kubectlTerminal, 'click'),
      (pr, KubeAction.mutate, 'typed'),
      (pr, KubeAction.destructive, 'typed'),
    ];
    for (final (level, action, expected) in table) {
      test('$level / $action -> $expected', () {
        final d = decideAccess(level, action,
            globalReadOnly: false, targetName: 'web');
        expect(kind(d), expected);
      });
    }
  });

  group('global read-only', () {
    for (final level in ProtectionLevel.values) {
      for (final action in KubeAction.values) {
        final want = switch (action) {
          KubeAction.viewLogs => 'allowed',
          KubeAction.portForward => level == pr ? 'click' : 'allowed',
          _ => 'denied',
        };
        test('$level / $action -> $want, tidak pernah lebih longgar', () {
          final g = decideAccess(level, action,
              globalReadOnly: true, targetName: 'web');
          expect(kind(g), want);
          const order = ['allowed', 'click', 'strict', 'typed', 'denied'];
          final off = decideAccess(level, action,
              globalReadOnly: false, targetName: 'web');
          expect(order.indexOf(kind(g)),
              greaterThanOrEqualTo(order.indexOf(kind(off))));
          if (g is Denied) {
            expect(g.reason, contains('Mode hanya-baca global'));
          }
        });
      }
    }
  });

  test('alasan Denied menyebut tingkat dan yang diblokir', () {
    final d = decideAccess(ro, KubeAction.shell, globalReadOnly: false)
        as Denied;
    expect(d.reason, 'Cluster ini Hanya-baca: shell ke container dinonaktifkan.');
  });

  test('destruktif Hati-hati pesannya lebih tegas', () {
    final m = decideAccess(ca, KubeAction.mutate, globalReadOnly: false)
        as NeedsClick;
    final d = decideAccess(ca, KubeAction.destructive, globalReadOnly: false)
        as NeedsClick;
    expect(d.message, isNot(m.message));
    expect(d.message, isNotEmpty);
  });

  test('konfirmasi tegas hanya untuk aksi destruktif di Hati-hati', () {
    for (final level in ProtectionLevel.values) {
      for (final global in [false, true]) {
        for (final action in KubeAction.values) {
          final d = decideAccess(level, action,
              globalReadOnly: global, targetName: 'web');
          final strict = d is NeedsClick && d.strict;
          expect(strict,
              level == ca && !global && action == KubeAction.destructive,
              reason: '$level / $action / global $global');
        }
      }
    }
  });

  test('aksi pengubah di Hati-hati: konfirmasi biasa, bukan tegas', () {
    final m = decideAccess(ca, KubeAction.mutate, globalReadOnly: false)
        as NeedsClick;
    expect(m.strict, isFalse);
    expect(const NeedsClick(message: 'x').strict, isFalse);
  });

  test('mode global: aksi pengubah dan destruktif ditolak di semua tingkat, '
      'dengan alasan mode global', () {
    for (final level in ProtectionLevel.values) {
      for (final a in [KubeAction.mutate, KubeAction.destructive]) {
        final d = decideAccess(level, a,
            globalReadOnly: true, targetName: 'web') as Denied;
        expect(d.reason, startsWith('Mode hanya-baca global aktif'));
      }
    }
  });

  test('Produksi: nama diminta sama dengan targetName', () {
    final d = decideAccess(pr, KubeAction.destructive,
        globalReadOnly: false, targetName: 'payments') as NeedsTypedName;
    expect(d.expected, 'payments');
  });

  test('Produksi tanpa targetName -> Denied, tidak pernah diizinkan', () {
    for (final name in [null, '']) {
      for (final a in [KubeAction.mutate, KubeAction.destructive]) {
        expect(
            decideAccess(pr, a, globalReadOnly: false, targetName: name),
            isA<Denied>());
      }
    }
  });

  group('looksLikeProduction', () {
    test('positif', () {
      expect(looksLikeProduction(ctx('acme-onprem-prod')), isTrue);
      expect(looksLikeProduction(ctx('prd-cluster')), isTrue);
      expect(looksLikeProduction(ctx('x', server: 'https://api.live.example.com')), isTrue);
      expect(looksLikeProduction(ctx('production')), isTrue);
      expect(looksLikeProduction(ctx('x', cluster: 'eks/PROD')), isTrue);
      expect(looksLikeProduction(ctx('arn:aws:eks:us-east-1:1:cluster/Prod')), isTrue);
      expect(looksLikeProduction(ctx('my prod cluster')), isTrue);
    });
    test('negatif', () {
      expect(looksLikeProduction(ctx('productivity')), isFalse);
      expect(looksLikeProduction(ctx('staging')), isFalse);
      expect(looksLikeProduction(ctx('k3d-hegilab', server: 'https://127.0.0.1:6550')), isFalse);
      expect(looksLikeProduction(ctx('liver')), isFalse);
    });
  });

  test('keketatan: hanya-baca > produksi > hati-hati', () {
    const r = ProtectionLevel.readOnly,
        p = ProtectionLevel.production,
        c = ProtectionLevel.careful;
    for (final (a, b, want) in [
      (c, c, c), (c, p, p), (p, c, p), (p, p, p), //
      (r, c, r), (c, r, r), (r, p, r), (p, r, r), (r, r, r),
    ]) {
      expect(stricterProtection(a, b), want, reason: '$a vs $b');
    }
  });
}
