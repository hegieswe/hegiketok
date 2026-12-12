// Kubelet palsu di atas [FakeKubeApi]: menyimpan log tiap container per
// instans dan menjawab `pods/log` seperti aslinya — `sinceTime` dibulatkan ke
// detik, `tailLines` dihitung sebelum saringan waktu, `previous` hanya satu
// instans ke belakang, dan rotasi membuang baris lama tanpa kabar.
import 'dart:convert';
import 'dart:typed_data';

import 'fake_kube_api.dart';

class FakeInstance {
  FakeInstance(this.id);
  final String id;
  final lines = <(int nanos, List<int> text)>[];
  bool running = true;
}

class FakeContainerLog {
  final instances = <FakeInstance>[];
  final followers = <(FakeLogStream, FakeInstance)>[];
  FakeInstance get current => instances.last;
}

String fakeTime(int nanos) {
  final s = DateTime.fromMicrosecondsSinceEpoch(
    nanos ~/ 1000,
    isUtc: true,
  ).toIso8601String().substring(0, 19);
  return '$s.${(nanos % 1000000000).toString().padLeft(9, '0')}Z';
}

class FakePodLogs {
  FakePodLogs(this.api) {
    api.onLog = _serve;
  }

  final FakeKubeApi api;
  final _logs = <String, FakeContainerLog>{};
  int _ids = 0;

  /// Jam log: naik 1 ms per baris kecuali disebut lain.
  int clock = DateTime.utc(2026, 12, 12, 10).microsecondsSinceEpoch * 1000;

  /// Langsung putus setelah header untuk permintaan berikutnya sebanyak ini.
  int cutNext = 0;

  FakeContainerLog log(String pod, [String container = 'app']) =>
      _logs.putIfAbsent(
        '$pod/$container',
        () => FakeContainerLog()..instances.add(FakeInstance('cid-${++_ids}')),
      );

  /// Stream yang sedang mengikuti, di semua pod.
  int get openFollowers =>
      _logs.values.fold(0, (n, l) => n + l.followers.length);

  /// Tambah satu baris; kembalikan waktunya.
  int write(
    String pod,
    String text, {
    String container = 'app',
    int? at,
    bool live = true,
  }) => writeBytes(pod, utf8.encode(text), container: container, at: at, live: live);

  int writeBytes(
    String pod,
    List<int> text, {
    String container = 'app',
    int? at,
    bool live = true,
  }) {
    final ns = at ?? (clock += 1000000);
    final l = log(pod, container);
    l.current.lines.add((ns, text));
    if (live) {
      for (final (s, i) in List.of(l.followers)) {
        if (identical(i, l.current)) s.write(_row((ns, text)));
      }
    }
    return ns;
  }

  static List<int> _row((int, List<int>) l) => [
    ...utf8.encode('${fakeTime(l.$1)} '),
    ...l.$2,
    10,
  ];

  /// Berkas log dirotasi: hanya [keep] baris terakhir yang masih terbaca.
  void rotate(String pod, {String container = 'app', int keep = 0}) {
    final lines = log(pod, container).current.lines;
    lines.removeRange(0, lines.length - keep);
  }

  /// Koneksi semua pengikut putus kasar (tanpa akhir yang rapi).
  Future<void> cut(String pod, [String container = 'app']) async {
    final l = log(pod, container);
    for (final (s, _) in List.of(l.followers)) {
      await s.flush().catchError((_) {});
      s.destroy();
    }
    l.followers.clear();
  }

  /// Container berhenti: pengikut diakhiri dengan rapi.
  Future<void> stop(String pod, [String container = 'app']) async {
    final l = log(pod, container)..current.running = false;
    final f = List.of(l.followers);
    l.followers.clear();
    for (final (s, _) in f) {
      await s.end();
    }
  }

  /// Instans baru container yang sama (yang lama sudah [stop]).
  FakeInstance restart(String pod, [String container = 'app']) {
    final i = FakeInstance('cid-${++_ids}');
    log(pod, container).instances.add(i);
    return i;
  }

  void _serve(FakeLogStream s) {
    final q = s.uri.queryParameters;
    final pod = s.uri.pathSegments[s.uri.pathSegments.length - 2];
    final l = log(pod, q['container'] ?? 'app');
    if (cutNext > 0) {
      cutNext--;
      s.flush().then((_) => s.destroy(), onError: (_) {});
      return;
    }
    final i = q['previous'] == 'true'
        ? l.instances[l.instances.length - 2]
        : l.current;
    var lines = i.lines;
    final tail = int.tryParse(q['tailLines'] ?? '');
    if (tail != null && tail < lines.length) {
      lines = lines.sublist(lines.length - tail);
    }
    if (q['sinceTime'] case final t?) {
      final since =
          DateTime.parse(t).millisecondsSinceEpoch ~/ 1000 * 1000000000;
      lines = [
        for (final e in lines)
          if (e.$1 >= since) e,
      ];
    }
    final out = BytesBuilder();
    for (final e in lines) {
      out.add(_row(e));
    }
    if (out.isNotEmpty) s.write(out.takeBytes());
    if (q['follow'] == 'true' && i.running) {
      l.followers.add((s, i));
    } else {
      s.end();
    }
  }
}

/// Pod dengan status container dari [logs] (instans berjalan bila [running]).
Map<String, dynamic> fakePod(
  FakePodLogs logs,
  String name, {
  String uid = '',
  String ns = 'shop',
  String? owner,
  Map<String, String> labels = const {'app': 'api'},
  List<String> containers = const ['app'],
  List<String> init = const [],
  List<String> ephemeral = const [],
  Map<String, Map<String, dynamic>> states = const {},
  String phase = 'Running',
  String? restartPolicy,
}) {
  Map<String, dynamic> status(String c) {
    final l = logs.log(name, c);
    final prev = l.instances.length > 1
        ? l.instances[l.instances.length - 2]
        : null;
    Map<String, dynamic> terminated(FakeInstance i) => {
      'terminated': {'containerID': i.id, 'exitCode': 1, 'reason': 'Error'},
    };
    return {
      'name': c,
      'restartCount': l.instances.length - 1,
      'containerID': l.current.id,
      'state':
          states[c] ??
          (l.current.running
              ? {'running': <String, dynamic>{}}
              : terminated(l.current)),
      if (prev != null) 'lastState': terminated(prev),
    };
  }

  return {
    'apiVersion': 'v1',
    'kind': 'Pod',
    'metadata': {
      'name': name,
      'namespace': ns,
      'uid': uid.isEmpty ? 'uid-$name' : uid,
      'labels': labels,
      if (owner != null)
        'ownerReferences': [
          {'uid': owner, 'kind': 'X', 'name': 'x', 'apiVersion': 'apps/v1'},
        ],
    },
    'spec': {
      'restartPolicy': ?restartPolicy,
      'containers': [
        for (final c in containers) {'name': c},
      ],
      if (init.isNotEmpty)
        'initContainers': [
          for (final c in init) {'name': c},
        ],
      if (ephemeral.isNotEmpty)
        'ephemeralContainers': [
          for (final c in ephemeral) {'name': c},
        ],
    },
    'status': {
      'phase': phase,
      'containerStatuses': [for (final c in containers) status(c)],
      if (init.isNotEmpty)
        'initContainerStatuses': [for (final c in init) status(c)],
      if (ephemeral.isNotEmpty)
        'ephemeralContainerStatuses': [for (final c in ephemeral) status(c)],
    },
  };
}
