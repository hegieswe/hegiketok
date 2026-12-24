// CronJob dan Job (spec 7.3 "Aksi"): suspend/resume CronJob dan jalankan
// Job dari CronJob. Spec murni (merge patch spec.suspend berkunci uid; Job
// dari spec.jobTemplate persis, nama unik ≤ 63 karakter, anotasi manual, dan
// ownerReferences ke CronJob), jadwal berikutnya dari spec.schedule +
// spec.timeZone (atau "tidak bisa dihitung"), lalu tombol di panel detail
// lewat ActionRunner sungguhan ke FakeKubeApi: RBAC `create jobs` di
// namespace itu, dry-run lalu nyata, dan pemberitahuan yang membuka log Job
// barunya.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexus_term/src/features/kube/action_dialog.dart';
import 'package:nexus_term/src/features/kube/cluster_dock.dart';
import 'package:nexus_term/src/features/kube/cluster_view.dart';
import 'package:nexus_term/src/features/kube/log_launcher.dart';
import 'package:nexus_term/src/features/kube/resource_detail.dart';
import 'package:nexus_term/src/kube/action_log.dart';
import 'package:nexus_term/src/kube/action_runner.dart';
import 'package:nexus_term/src/kube/cluster_session.dart';
import 'package:nexus_term/src/kube/cron_schedule.dart';
import 'package:nexus_term/src/kube/cronjob_actions.dart';
import 'package:nexus_term/src/kube/kube_access.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/protection.dart';
import 'package:nexus_term/src/theme/app_theme.dart';

import '../support/fake_kube_api.dart';
import '../support/kube_view_fixtures.dart';
import '../support/temp_dir.dart';

const _cronJobs = FakeKubeApi.cronJobs;
const _jobs = FakeKubeApi.jobs;

Map<String, dynamic> _cronJob({
  String name = 'backup',
  bool? suspend,
  String schedule = '30 2 * * *',
  String? timeZone,
  List<Object>? active,
}) => {
  'apiVersion': 'batch/v1',
  'kind': 'CronJob',
  'metadata': {
    'name': name,
    'namespace': 'shop',
    'uid': 'cj-uid',
    'resourceVersion': '41',
    'labels': {'app': 'backup'},
  },
  'spec': {
    'schedule': schedule,
    'timeZone': ?timeZone,
    'suspend': ?suspend,
    'concurrencyPolicy': 'Forbid',
    'jobTemplate': {
      'metadata': {
        'labels': {'app': 'backup', 'tier': 'batch'},
        'annotations': {'team': 'data'},
      },
      'spec': {
        'backoffLimit': 2,
        'template': {
          'metadata': {
            'labels': {'app': 'backup'},
          },
          'spec': {
            'restartPolicy': 'OnFailure',
            'containers': [
              {
                'name': 'dump',
                'image': 'postgres:16',
                'args': ['pg_dump', '-Fc'],
              },
            ],
          },
        },
      },
    },
  },
  'status': {'active': ?active},
};

Map<String, dynamic> _body(MutationRequest r) =>
    jsonDecode(r.bodyText!) as Map<String, dynamic>;

DateTime _utc(int y, int mo, int d, [int h = 0, int mi = 0, int s = 0]) =>
    DateTime.utc(y, mo, d, h, mi, s);

void main() {
  group('jadwal cron', () {
    DateTime? next(String text, DateTime after) =>
        CronSchedule.parse(text)!.next(after);

    test(
      'menit dan jam tetap: hari ini bila belum lewat, besok bila sudah',
      () {
        expect(
          next('30 2 * * *', _utc(2026, 12, 25, 1, 0)),
          _utc(2026, 12, 25, 2, 30),
        );
        expect(
          next('30 2 * * *', _utc(2026, 12, 25, 2, 30)),
          _utc(2026, 12, 26, 2, 30),
        );
        expect(
          next('30 2 * * *', _utc(2026, 12, 25, 2, 29, 59)),
          _utc(2026, 12, 25, 2, 30),
        );
      },
    );

    test('langkah, rentang, daftar, dan N/langkah', () {
      expect(
        next('*/15 * * * *', _utc(2026, 12, 25, 10, 16)),
        _utc(2026, 12, 25, 10, 30),
      );
      expect(
        next('0 9-17/4 * * *', _utc(2026, 12, 25, 13, 1)),
        _utc(2026, 12, 25, 17, 0),
      );
      expect(
        next('5,35 * * * *', _utc(2026, 12, 25, 10, 6)),
        _utc(2026, 12, 25, 10, 35),
      );
      // "10/20" = 10-59/20: 10, 30, 50.
      expect(
        next('10/20 * * * *', _utc(2026, 12, 25, 10, 31)),
        _utc(2026, 12, 25, 10, 50),
      );
    });

    test('nama bulan dan hari, tanpa membedakan huruf besar', () {
      // 25 Des 2026 hari Jumat.
      expect(
        next('0 8 * * mon-fri', _utc(2026, 12, 25, 9, 0)),
        _utc(2026, 12, 28, 8, 0),
      );
      expect(next('0 0 1 JAN *', _utc(2026, 12, 25)), _utc(2027, 1, 1));
      expect(next('0 0 * * SUN', _utc(2026, 12, 25)), _utc(2026, 12, 27));
    });

    test('hari-bulan DAN hari-minggu dibatasi keduanya: salah satu cukup '
        '(seperti cron dan robfig/cron)', () {
      // Tanggal 1 atau hari Senin, mana yang lebih dulu.
      expect(next('0 0 1 * 1', _utc(2026, 12, 25)), _utc(2026, 12, 28));
      // Salah satu '*': keduanya harus cocok.
      expect(next('0 0 * * 1', _utc(2026, 12, 25)), _utc(2026, 12, 28));
      // "*/1" tetap dianggap '*'; "*/2" tidak.
      expect(next('0 0 13 * */1', _utc(2026, 12, 25)), _utc(2027, 1, 13));
    });

    test('makro @hourly, @daily, @midnight, @weekly, @monthly, @yearly', () {
      final at = _utc(2026, 12, 25, 10, 20);
      expect(next('@hourly', at), _utc(2026, 12, 25, 11));
      expect(next('@daily', at), _utc(2026, 12, 26));
      expect(next('@midnight', at), _utc(2026, 12, 26));
      expect(next('@weekly', at), _utc(2026, 12, 27));
      expect(next('@monthly', at), _utc(2027, 1, 1));
      expect(next('@yearly', at), _utc(2027, 1, 1));
      expect(next('@annually', at), _utc(2027, 1, 1));
    });

    test('29 Februari: tahun kabisat berikutnya; 30 Februari: tidak ada', () {
      expect(next('0 0 29 2 *', _utc(2026, 12, 25)), _utc(2028, 2, 29));
      expect(next('0 0 30 2 *', _utc(2026, 12, 25)), isNull);
    });

    test('yang tidak dikenali: null, bukan waktu yang salah', () {
      for (final bad in [
        '',
        '* * * *',
        '* * * * * *',
        '60 * * * *',
        '* 24 * * *',
        '* * 0 * *',
        '* * * 13 *',
        '* * * * 7',
        '5-1 * * * *',
        '*/0 * * * *',
        'abc * * * *',
        '@every 5m',
        '@reboot',
        'TZ=Asia/Jakarta 0 0 * * *',
        'CRON_TZ=UTC 0 0 * * *',
      ]) {
        expect(CronSchedule.parse(bad), isNull, reason: bad);
      }
    });

    test('zona waktu: UTC dan alias, Etc/GMT±N, zona tanpa DST yang dikenal; '
        'zona lain tidak dikenal', () {
      expect(fixedZoneOffset('UTC'), Duration.zero);
      expect(fixedZoneOffset('Etc/UTC'), Duration.zero);
      expect(fixedZoneOffset('Asia/Jakarta'), const Duration(hours: 7));
      expect(fixedZoneOffset('Asia/Makassar'), const Duration(hours: 8));
      expect(fixedZoneOffset('Asia/Jayapura'), const Duration(hours: 9));
      expect(
        fixedZoneOffset('Asia/Kolkata'),
        const Duration(hours: 5, minutes: 30),
      );
      // Tanda Etc/GMT terbalik: Etc/GMT+5 = UTC-5.
      expect(fixedZoneOffset('Etc/GMT+5'), const Duration(hours: -5));
      expect(fixedZoneOffset('Etc/GMT-7'), const Duration(hours: 7));
      expect(fixedZoneOffset('Europe/Berlin'), isNull);
      expect(fixedZoneOffset('America/New_York'), isNull);
      expect(fixedZoneOffset('Etc/GMT+15'), isNull);
    });
  });

  group('jadwal berikutnya CronJob', () {
    final now = _utc(2026, 12, 25, 1, 0);

    test('tanpa timeZone: dihitung sebagai UTC, dan itu disebut', () {
      final r = nextRunOf(_cronJob(), now) as NextRunAt;
      expect(r.at, _utc(2026, 12, 25, 2, 30));
      final text = describeNextRun(r, now);
      expect(text, contains('2026-12-25 02:30 UTC'));
      expect(text, contains('dalam 1 jam 30 menit'));
      expect(text, contains('spec.timeZone'));
    });

    test('timeZone Asia/Jakarta: jam dinding zona itu, waktu UTC benar', () {
      final r = nextRunOf(_cronJob(timeZone: 'Asia/Jakarta'), now) as NextRunAt;
      // 01:00 UTC = 08:00 WIB; 02:30 WIB berikutnya = besok 26 Des 19:30 UTC.
      expect(r.at, _utc(2026, 12, 25, 19, 30));
      expect(
        describeNextRun(r, now),
        contains('2026-12-26 02:30 Asia/Jakarta'),
      );
    });

    test('zona tidak dikenal atau jadwal tak terbaca: teks jadwal + '
        '"tidak bisa dihitung"', () {
      final tz = nextRunOf(_cronJob(timeZone: 'Europe/Berlin'), now);
      expect(tz, isA<NextRunUnknown>());
      final a = describeNextRun(tz, now);
      expect(a, contains('30 2 * * *'));
      expect(a, contains('jadwal berikutnya tidak bisa dihitung'));
      expect(a, contains('Europe/Berlin'));

      final bad = nextRunOf(_cronJob(schedule: '@every 1h'), now);
      final b = describeNextRun(bad, now);
      expect(b, contains('@every 1h'));
      expect(b, contains('jadwal berikutnya tidak bisa dihitung'));
    });
  });

  group('suspend / resume', () {
    final now = _utc(2026, 12, 25, 1, 0);

    test('merge patch spec.suspend dengan uid sebagai prasyarat; aksi '
        'pengubah', () {
      final s = suspendSpec(_cronJob(), suspend: true, now: now);
      expect(s.action, KubeAction.mutate);
      expect(s.verb, 'patch');
      expect(s.type, _cronJobs);
      expect(s.namespace, 'shop');
      expect(s.name, 'backup');
      final r = s.build();
      expect(r.method, 'PATCH');
      expect(r.patch, PatchKind.merge);
      expect(_body(r), {
        'metadata': {'uid': 'cj-uid'},
        'spec': {'suspend': true},
      });
      expect(
        _body(
          suspendSpec(
            _cronJob(suspend: true),
            suspend: false,
            now: now,
          ).build(),
        ),
        {
          'metadata': {'uid': 'cj-uid'},
          'spec': {'suspend': false},
        },
      );
    });

    test('tanpa resourceVersion tetap bisa (statusnya berubah tiap jadwal); '
        'tanpa uid tidak', () {
      final noRv = _cronJob()..['metadata'].remove('resourceVersion');
      expect(suspendSpec(noRv, suspend: true, now: now).build, returnsNormally);
      final noUid = _cronJob()..['metadata'].remove('uid');
      expect(
        suspendSpec(noUid, suspend: true, now: now).build,
        throwsArgumentError,
      );
    });

    test('suspend: keadaan sekarang dan jadwal berikutnya tampil', () {
      final s = suspendSpec(_cronJob(), suspend: true, now: now);
      expect(s.title, 'Suspend CronJob backup');
      final all = [s.summary, ...s.details].join('\n');
      expect(all, contains('Sekarang: aktif'));
      expect(all, contains('2026-12-25 02:30 UTC'));
      expect(all, contains('tidak dihentikan'));
      expect(s.logNote, 'spec.suspend=true');
    });

    test('resume: keadaan di-suspend, jadwal berikutnya bila dilanjutkan, '
        'dan jadwal terlewat yang bisa langsung jalan', () {
      final s = suspendSpec(_cronJob(suspend: true), suspend: false, now: now);
      expect(s.title, 'Resume CronJob backup');
      final all = [s.summary, ...s.details].join('\n');
      expect(all, contains('Sekarang: di-suspend'));
      expect(all, contains('2026-12-25 02:30 UTC'));
      expect(all, contains('terlewat'));
      expect(s.logNote, 'spec.suspend=false');
    });

    test('zona tidak dikenal: teks jadwal + tidak bisa dihitung, bukan '
        'waktu yang salah', () {
      final s = suspendSpec(
        _cronJob(timeZone: 'Europe/Berlin'),
        suspend: true,
        now: now,
      );
      final all = [s.summary, ...s.details].join('\n');
      expect(all, contains('jadwal berikutnya tidak bisa dihitung'));
      expect(all, isNot(contains('02:30')));
    });

    test('isSuspended: spec.suspend true saja', () {
      expect(isSuspended(_cronJob()), isFalse);
      expect(isSuspended(_cronJob(suspend: false)), isFalse);
      expect(isSuspended(_cronJob(suspend: true)), isTrue);
    });
  });

  group('jalankan Job dari CronJob', () {
    test('POST Job ke namespace CronJob, verb create, aksi pengubah', () {
      final s = runNowSpec(_cronJob(), 'x7k2p');
      expect(s.action, KubeAction.mutate);
      expect(s.verb, 'create');
      expect(s.type, _jobs);
      expect(s.namespace, 'shop');
      expect(s.name, 'backup-manual-x7k2p');
      final r = s.build();
      expect(r.method, 'POST');
      expect(r.name, 'backup-manual-x7k2p');
      expect(r.namespace, 'shop');
    });

    test('label, anotasi, dan template persis dari spec.jobTemplate, plus '
        'anotasi manual dan owner CronJob (seperti kubectl create job '
        '--from)', () {
      final cj = _cronJob();
      final body = _body(runNowSpec(cj, 'x7k2p').build());
      final tpl = cj['spec']['jobTemplate'] as Map<String, dynamic>;
      expect(body['apiVersion'], 'batch/v1');
      expect(body['kind'], 'Job');
      expect(body['spec'], tpl['spec']);
      final meta = body['metadata'] as Map<String, dynamic>;
      expect(meta['name'], 'backup-manual-x7k2p');
      expect(meta['namespace'], 'shop');
      expect(meta['labels'], {'app': 'backup', 'tier': 'batch'});
      expect(meta['annotations'], {
        'team': 'data',
        'cronjob.kubernetes.io/instantiate': 'manual',
      });
      expect(meta['ownerReferences'], [
        {
          'apiVersion': 'batch/v1',
          'kind': 'CronJob',
          'name': 'backup',
          'uid': 'cj-uid',
          'controller': true,
          'blockOwnerDeletion': true,
        },
      ]);
      // Hanya label dan anotasi template yang ikut, seperti kubectl.
      expect(meta.keys.toSet(), {
        'name',
        'namespace',
        'labels',
        'annotations',
        'ownerReferences',
      });
    });

    test('anotasi manual menang atas anotasi template yang sama', () {
      final cj = _cronJob();
      cj['spec']['jobTemplate']['metadata']['annotations']['cronjob.kubernetes.io/instantiate'] =
          'cronjob';
      final meta = _body(runNowSpec(cj, 'abcde').build())['metadata'];
      expect(
        meta['annotations']['cronjob.kubernetes.io/instantiate'],
        'manual',
      );
    });

    test('jobTemplate tanpa metadata: hanya anotasi manual, tanpa label', () {
      final cj = _cronJob();
      (cj['spec']['jobTemplate'] as Map).remove('metadata');
      final meta = _body(runNowSpec(cj, 'abcde').build())['metadata'] as Map;
      expect(meta.containsKey('labels'), isFalse);
      expect(meta['annotations'], {
        'cronjob.kubernetes.io/instantiate': 'manual',
      });
    });

    test('body dibekukan: mengubah CronJob sesudahnya tidak mengubah Job', () {
      final cj = _cronJob();
      final r = runNowSpec(cj, 'abcde').build();
      final before = r.bodyText;
      cj['spec']['jobTemplate']['spec']['backoffLimit'] = 9;
      expect(r.bodyText, before);
    });

    test('nama dipotong agar ≤ 63 karakter dan tetap label DNS (tanpa "-" '
        'atau "." di ujung potongan)', () {
      final long = 'a' * 52;
      final n = manualJobName(long, 'x7k2p');
      expect(n.length, lessThanOrEqualTo(63));
      expect(n, endsWith('-manual-x7k2p'));
      expect(n, '${'a' * 50}-manual-x7k2p');
      // Potongan yang berakhir "-" dibuang ujungnya.
      final dashed = '${'b' * 49}-cc';
      final d = manualJobName(dashed, 'x7k2p');
      expect(d, '${'b' * 49}-manual-x7k2p');
      expect(d.length, lessThanOrEqualTo(63));
      expect(manualJobName('backup', 'x7k2p'), 'backup-manual-x7k2p');
      final label = RegExp(r'^[a-z0-9]([-a-z0-9]*[a-z0-9])?$');
      for (final cj in [long, dashed, 'a.b-c.d' * 8]) {
        final name = manualJobName(cj, 'q1w2e');
        expect(name.length, lessThanOrEqualTo(63), reason: cj);
        expect(label.hasMatch(name.replaceAll('.', 'a')), isTrue, reason: cj);
        expect(name, isNot(contains('.-')), reason: cj);
      }
    });

    test(
      'akhiran tidak sah atau CronJob tanpa uid: permintaan tidak dibuat',
      () {
        for (final bad in ['', 'ABC', 'a_b', '-ab', 'ab-', 'a' * 21]) {
          expect(
            runNowSpec(_cronJob(), bad).build,
            throwsArgumentError,
            reason: bad,
          );
        }
        final noUid = _cronJob()..['metadata'].remove('uid');
        expect(runNowSpec(noUid, 'abcde').build, throwsArgumentError);
      },
    );

    test('akhiran acak: 5 huruf kecil/angka, berbeda tiap panggilan', () {
      final r = Random(1);
      final a = manualJobSuffix(r), b = manualJobSuffix(r);
      expect(a, matches(RegExp(r'^[a-z0-9]{5}$')));
      expect(b, matches(RegExp(r'^[a-z0-9]{5}$')));
      expect(a, isNot(b));
    });

    test('keterangan: jadwal tidak berubah, owner, di-suspend, dan Job yang '
        'masih berjalan', () {
      final plain = runNowSpec(_cronJob(), 'abcde');
      expect(plain.title, 'Jalankan Job dari CronJob backup');
      final p = [plain.summary, ...plain.details].join('\n');
      expect(p, contains('backup-manual-abcde'));
      expect(p, contains('kubectl create job --from=cronjob/backup'));
      expect(p, contains('ownerReferences'));
      expect(p, isNot(contains('di-suspend')));
      expect(plain.logNote, 'job=backup-manual-abcde');

      final busy = runNowSpec(
        _cronJob(
          suspend: true,
          active: [
            {'name': 'backup-29012345'},
          ],
        ),
        'abcde',
      );
      final b = [busy.summary, ...busy.details].join('\n');
      expect(b, contains('di-suspend'));
      expect(b, contains('1 Job'));
      expect(b, contains('concurrencyPolicy'));
    });
  });

  group('tombol di panel detail', () {
    late FakeKubeApi api;
    late ClusterSession session;
    late KubeAccess access;
    late ActionRunner runner;
    late Directory dir;
    late String logPath;
    var level = ProtectionLevel.careful;
    final opened = <(KubeResourceType, Map<String, dynamic>)>[];

    setUpAll(useRealHttpForFakeApi);

    Future<void> start(WidgetTester tester, {bool? suspend}) async {
      level = ProtectionLevel.careful;
      opened.clear();
      await tester.runAsync(() async {
        api = await FakeKubeApi.start();
        api.addObjects(_cronJobs, [_cronJob(suspend: suspend)]);
        api.addObjects(_jobs, []);
        session = fakeSession(api);
        await session.connect();
        dir = await Directory.systemTemp.createTemp('hegi-cronjob-');
      });
      logPath = '${dir.path}/kube-actions.jsonl';
      access = KubeAccess(
        level: () => level,
        globalReadOnly: () => false,
        routeIdentity: () => session.routeIdentity,
      );
      final log = ActionLog(logPath);
      runner = ActionRunner(
        session,
        access,
        () async => log,
        ui: const DialogActionUi(),
      );
    }

    Future<void> stop(WidgetTester tester) async {
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpWidget(const SizedBox());
      runner.dispose();
      access.dispose();
      session.dispose();
      await tester.runAsync(() async {
        await api.close();
        deleteTemp(dir, quiet: true);
      });
    }

    Future<void> pumpDetail(WidgetTester tester, Map<String, dynamic> o) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: ResourceDetail(
              session: session,
              type: _cronJobs,
              object: o,
              onNavigate: (_) {},
              runner: runner,
              onOpenLogs: (t, job) => opened.add((t, job)),
            ),
          ),
        ),
      );
      await pumpReal(tester);
    }

    Future<void> waitFor(WidgetTester tester, Key key, String reason) =>
        pumpUntil(
          tester,
          () => find.byKey(key).evaluate().isNotEmpty,
          reason: reason,
        );

    Future<void> confirmBothSteps(WidgetTester tester) async {
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.action.dryRunOk'), 'dry-run');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await pumpUntil(tester, () => !runner.busy, reason: 'aksi selesai');
    }

    String tipOf(WidgetTester tester, Key key) => tester
        .widget<Tooltip>(
          find.descendant(of: find.byKey(key), matching: find.byType(Tooltip)),
        )
        .message!;

    List<FakeMutation> real() => api.mutations.where((m) => !m.dryRun).toList();
    List<FakeMutation> dry() => api.mutations.where((m) => m.dryRun).toList();

    testWidgets('CronJob aktif: tombol Suspend dan Jalankan sekarang', (
      tester,
    ) async {
      await start(tester);
      await pumpDetail(tester, api.object(_cronJobs, 'shop', 'backup')!);
      expect(find.byKey(const Key('kube.cronjob.suspend')), findsOneWidget);
      expect(find.text('Suspend'), findsOneWidget);
      expect(find.byKey(const Key('kube.cronjob.run')), findsOneWidget);
      expect(find.byIcon(Icons.lock_outline_rounded), findsNothing);
      await stop(tester);
    });

    testWidgets('CronJob di-suspend: tombolnya "Resume", tooltip tidak '
        'menyebut jadwal berikutnya seolah aktif', (tester) async {
      await start(tester, suspend: true);
      await pumpDetail(tester, api.object(_cronJobs, 'shop', 'backup')!);
      expect(find.text('Resume'), findsOneWidget);
      final tip = tipOf(tester, const Key('kube.cronjob.suspend'));
      expect(tip, contains('Bila di-resume, jadwal berikutnya'));
      expect(tip, isNot(contains('\nJadwal berikutnya')));
      await stop(tester);
    });

    testWidgets('Hanya-baca: keduanya nonaktif dengan alasan, tetap terlihat', (
      tester,
    ) async {
      await start(tester);
      level = ProtectionLevel.readOnly;
      await pumpDetail(tester, api.object(_cronJobs, 'shop', 'backup')!);
      for (final k in ['suspend', 'run']) {
        expect(
          tipOf(tester, Key('kube.cronjob.$k')),
          contains('Hanya-baca'),
          reason: k,
        );
      }
      await stop(tester);
    });

    testWidgets('tanpa izin create jobs di namespace itu: Jalankan sekarang '
        'menyebutnya; izin ditanyakan untuk jobs di namespace shop', (
      tester,
    ) async {
      await start(tester);
      final asked = <Map<String, dynamic>>[];
      api.accessPolicy = (a) {
        asked.add(a);
        return !(a['verb'] == 'create' && a['resource'] == 'jobs');
      };
      await pumpDetail(tester, api.object(_cronJobs, 'shop', 'backup')!);
      await pumpUntil(
        tester,
        () => tipOf(
          tester,
          const Key('kube.cronjob.run'),
        ).contains('create jobs'),
        reason: 'alasan RBAC',
      );
      expect(
        tipOf(tester, const Key('kube.cronjob.run')),
        contains('namespace shop'),
      );
      final create = asked.firstWhere((a) => a['verb'] == 'create');
      expect(create['resource'], 'jobs');
      expect(create['group'], 'batch');
      expect(create['namespace'], 'shop');
      // Suspend tetap boleh (patch cronjobs).
      expect(
        tipOf(tester, const Key('kube.cronjob.suspend')),
        isNot(contains('Butuh izin')),
      );
      await stop(tester);
    });

    testWidgets('Suspend: dialog menyebut keadaan dan jadwal berikutnya; '
        'dry-run lalu nyata; tersimpan dan tercatat', (tester) async {
      await start(tester);
      await pumpDetail(tester, api.object(_cronJobs, 'shop', 'backup')!);
      await tester.tap(find.byKey(const Key('kube.cronjob.suspend')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      expect(find.textContaining('Sekarang: aktif'), findsWidgets);
      expect(find.textContaining('Jadwal berikutnya'), findsWidgets);
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.action.dryRunOk'), 'dry-run');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await pumpUntil(tester, () => !runner.busy, reason: 'aksi selesai');
      expect(dry(), hasLength(1));
      expect(real(), hasLength(1));
      expect(jsonDecode(real().single.body), {
        'metadata': {'uid': 'cj-uid'},
        'spec': {'suspend': true},
      });
      expect(
        api.object(_cronJobs, 'shop', 'backup')!['spec']['suspend'],
        isTrue,
      );
      final log = File(logPath).readAsStringSync();
      expect(log, contains('Suspend CronJob backup'));
      expect(log, contains('spec.suspend=true'));
      await stop(tester);
    });

    testWidgets('Jalankan sekarang: Job dibuat dari template, dry-run dulu, '
        'pemberitahuan membuka log Job barunya', (tester) async {
      await start(tester);
      await pumpDetail(tester, api.object(_cronJobs, 'shop', 'backup')!);
      await tester.tap(find.byKey(const Key('kube.cronjob.run')));
      await confirmBothSteps(tester);
      expect(dry(), hasLength(1));
      expect(real(), hasLength(1));
      final m = real().single;
      expect(m.method, 'POST');
      expect(m.uri.path, '/apis/batch/v1/namespaces/shop/jobs');
      final sent = jsonDecode(m.body) as Map<String, dynamic>;
      final name = sent['metadata']['name'] as String;
      expect(name, matches(RegExp(r'^backup-manual-[a-z0-9]{5}$')));
      expect(dry().single.body, m.body);
      final job = api.object(_jobs, 'shop', name)!;
      expect(job['metadata']['ownerReferences'][0]['uid'], 'cj-uid');
      expect(job['spec']['backoffLimit'], 2);

      // Pemberitahuan dengan tombol "Buka log".
      await pumpUntil(
        tester,
        () => find
            .byKey(const Key('kube.cronjob.openLogs'))
            .evaluate()
            .isNotEmpty,
        reason: 'pemberitahuan Job dibuat',
      );
      expect(find.textContaining(name), findsWidgets);
      // Animasi masuk pemberitahuan selesai dulu.
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.byKey(const Key('kube.cronjob.openLogs')));
      await tester.pump();
      expect(opened, hasLength(1));
      expect(opened.single.$1, _jobs);
      expect(opened.single.$2['metadata']['name'], name);
      expect(opened.single.$2['metadata']['namespace'], 'shop');
      await stop(tester);
    });

    testWidgets('Produksi: yang diketik nama CronJob-nya, labelnya "Ketik '
        'nama CronJob"; dialog tetap menyebut nama Job', (tester) async {
      await start(tester);
      level = ProtectionLevel.production;
      access.refresh();
      await pumpDetail(tester, api.object(_cronJobs, 'shop', 'backup')!);
      await tester.tap(find.byKey(const Key('kube.cronjob.run')));
      await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
      expect(
        find.textContaining('Ketik nama CronJob untuk melanjutkan: backup'),
        findsOneWidget,
      );
      expect(find.textContaining('Ketik nama Job'), findsNothing);
      expect(
        find.textContaining(RegExp(r'backup-manual-[a-z0-9]{5}')),
        findsWidgets,
      );
      await tester.enterText(
        find.byKey(const Key('kube.action.typedName')),
        'backup',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await waitFor(tester, const Key('kube.action.dryRunOk'), 'dry-run');
      await tester.tap(find.byKey(const Key('kube.action.confirm')));
      await pumpUntil(tester, () => !runner.busy, reason: 'aksi selesai');
      expect(real(), hasLength(1));
      await stop(tester);
    });

    for (final (what, change) in <(String, void Function(FakeKubeApi))>[
      (
        'spec-nya diubah',
        (api) {
          final o = api.object(_cronJobs, 'shop', 'backup')!;
          (o['metadata'] as Map)['generation'] = 2;
          api.emit(_cronJobs, o);
        },
      ),
      (
        'diganti objek baru bernama sama',
        (api) {
          final o = api.object(_cronJobs, 'shop', 'backup')!;
          api.emit(_cronJobs, o, event: 'DELETED');
          (o['metadata'] as Map)['uid'] = 'cj-uid-baru';
          api.emit(_cronJobs, o, event: 'ADDED');
        },
      ),
      (
        'sudah dihapus',
        (api) => api.emit(
          _cronJobs,
          api.object(_cronJobs, 'shop', 'backup')!,
          event: 'DELETED',
        ),
      ),
    ]) {
      testWidgets('CronJob $what selagi dialog terbuka: Job tidak dibuat, '
          'alasannya tampil', (tester) async {
        await start(tester);
        await pumpDetail(tester, api.object(_cronJobs, 'shop', 'backup')!);
        await tester.tap(find.byKey(const Key('kube.cronjob.run')));
        await waitFor(tester, const Key('kube.action.dialog'), 'dialog izin');
        await tester.tap(find.byKey(const Key('kube.action.confirm')));
        await waitFor(tester, const Key('kube.action.dryRunOk'), 'dry-run');
        change(api);
        await tester.tap(find.byKey(const Key('kube.action.confirm')));
        await pumpUntil(
          tester,
          () =>
              find.textContaining('Job-nya tidak dibuat').evaluate().isNotEmpty,
          reason: 'penolakan tampil',
        );
        expect(dry(), hasLength(1));
        expect(real(), isEmpty);
        await tester.tap(find.byKey(const Key('kube.action.resultClose')));
        await pumpUntil(tester, () => !runner.busy, reason: 'aksi selesai');
        await stop(tester);
      });
    }

    Future<void> runNow(WidgetTester tester) async {
      await tester.tap(find.byKey(const Key('kube.cronjob.run')));
      await confirmBothSteps(tester);
      await pumpUntil(
        tester,
        () => find
            .byKey(const Key('kube.cronjob.openLogs'))
            .evaluate()
            .isNotEmpty,
        reason: 'pemberitahuan Job dibuat',
      );
      await tester.pump(const Duration(milliseconds: 500));
    }

    testWidgets('pemberitahuan "Buka log" hilang sendiri setelah 8 detik '
        '(tidak menetap walau bertombol aksi)', (tester) async {
      await start(tester);
      await pumpDetail(tester, api.object(_cronJobs, 'shop', 'backup')!);
      await runNow(tester);
      expect(find.byKey(const Key('kube.cronjob.openLogs')), findsOneWidget);
      await tester.pump(const Duration(seconds: 9));
      await tester.pump(const Duration(seconds: 1)); // animasi keluar
      expect(find.byKey(const Key('kube.cronjob.openLogs')), findsNothing);
      expect(opened, isEmpty);
      await stop(tester);
    });

    testWidgets('tab cluster: "Buka log" ditekan setelah tampilannya dilepas '
        'tidak melempar galat dan tidak membuka apa-apa', (tester) async {
      await start(tester);
      final dock = DockController();
      final logs = LogLauncher(
        session: session,
        access: access,
        dock: dock,
        settings: () => null,
      );
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final show = ValueNotifier(true);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: show,
              builder: (_, on, _) => on
                  ? ClusterView(
                      session: session,
                      settings: session.settings,
                      runner: runner,
                      dock: dock,
                      logs: logs,
                    )
                  : const SizedBox(),
            ),
          ),
        ),
      );
      await waitFor(tester, const Key('kube.nav.batch/cronjobs'), 'navigasi');
      await tester.tap(find.byKey(const Key('kube.nav.batch/cronjobs')));
      await pumpUntil(
        tester,
        () => find.text('backup').evaluate().isNotEmpty,
        reason: 'baris cronjob',
      );
      await tester.tap(find.text('backup'));
      await waitFor(tester, const Key('kube.cronjob.run'), 'panel detail');
      await runNow(tester);
      show.value = false;
      await tester.pump();
      expect(find.byType(ClusterView), findsNothing);
      await tester.tap(find.byKey(const Key('kube.cronjob.openLogs')));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(dock.items, isEmpty);
      await stop(tester);
      logs.dispose();
      dock.dispose();
      show.dispose();
    });

    testWidgets('Jalankan dua kali: nama Job berbeda', (tester) async {
      await start(tester);
      await pumpDetail(tester, api.object(_cronJobs, 'shop', 'backup')!);
      for (var i = 0; i < 2; i++) {
        await tester.tap(find.byKey(const Key('kube.cronjob.run')));
        await confirmBothSteps(tester);
      }
      final names = {
        for (final m in real()) (jsonDecode(m.body) as Map)['metadata']['name'],
      };
      expect(names, hasLength(2));
      await stop(tester);
    });
  });
}
