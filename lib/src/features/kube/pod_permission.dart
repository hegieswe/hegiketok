// Izin RBAC atas satu subresource pod (log, exec, portforward), ditanyakan
// sekali per koneksi dan per tempat; penolakan bisa ditanyakan lagi. Dipakai
// pembuka log dan shell.
import 'package:flutter/foundation.dart';

import '../../kube/cluster_session.dart';
import '../../kube/kube_client.dart';

const kPodType = KubeResourceType(
  group: '',
  version: 'v1',
  kind: 'Pod',
  plural: 'pods',
  namespaced: true,
);

bool isPodType(KubeResourceType t) => t.group.isEmpty && t.kind == 'Pod';

/// `metadata` dari [object]; kosong bila tidak ada.
Map<String, dynamic> metaOf(Map<String, dynamic> object) {
  final m = object['metadata'];
  return m is Map ? m.cast<String, dynamic>() : const {};
}

/// Pendengar diberi tahu saat sebuah penolakan diketahui atau dicabut.
class PodPermission extends ChangeNotifier {
  PodPermission(this._session, {required this.subresource, required this.verbs});

  final ClusterSession _session;
  final String subresource;

  /// Salah satu saja sudah cukup.
  final List<String> verbs;

  bool _disposed = false;

  /// Jawaban untuk koneksi [_client], per namespace atau pod.
  final _answers = <String, Future<bool>>{};
  final _denied = <String>{};
  KubeClient? _client;

  static String _key(KubeResourceType type, Map<String, dynamic> o) {
    final m = metaOf(o);
    final ns = '${m['namespace'] ?? ''}';
    return isPodType(type) ? '$ns/${m['name'] ?? ''}' : ns;
  }

  /// Sudah diketahui tidak boleh. Panggil [check] dulu agar diperiksa.
  bool denied(KubeResourceType type, Map<String, dynamic> object) =>
      identical(_client, _session.client) &&
      _denied.contains(_key(type, object));

  String reason(Map<String, dynamic> object) =>
      'Butuh izin ${verbs.join(' atau ')} pods/$subresource di namespace '
      '${metaOf(object)['namespace'] ?? ''}.';

  /// Boleh untuk [object] (pod, atau pemilik pod)? Tanpa jawaban → dianggap
  /// boleh; galat sebenarnya tampil saat dibuka.
  ///
  /// [again]: penolakan yang sudah diketahui ditanyakan lagi, karena izinnya
  /// mungkin baru diberikan. Hanya untuk tindakan pengguna (menekan tombol,
  /// membuka detail). Satu pertanyaan pada satu waktu per tempat.
  Future<bool> check(
    KubeResourceType type,
    Map<String, dynamic> object, {
    bool again = false,
  }) {
    final client = _session.client;
    if (client == null) return Future.value(true);
    if (!identical(client, _client)) {
      _client = client;
      _answers.clear();
      _denied.clear();
    }
    final meta = metaOf(object);
    final key = _key(type, object);
    if (_denied.contains(key) && !again && !_answers.containsKey(key)) {
      return Future.value(false);
    }
    return _answers[key] ??= () async {
      try {
        // RBAC juga bisa memberi izin hanya untuk pod bernama tertentu.
        for (final name in [null, if (isPodType(type)) '${meta['name']}']) {
          for (final verb in verbs) {
            final ok = await client.can(
              verb,
              kPodType,
              subresource: subresource,
              namespace: '${meta['namespace'] ?? ''}',
              name: name,
            );
            if (ok) {
              _set(client, key, denied: false);
              return true;
            }
          }
        }
      } catch (_) {
        if (identical(client, _client)) _answers.remove(key);
        return true;
      }
      if (identical(client, _client)) _answers.remove(key);
      _set(client, key, denied: true);
      return false;
    }();
  }

  void _set(KubeClient client, String key, {required bool denied}) {
    if (_disposed || !identical(client, _client)) return;
    if (denied ? _denied.add(key) : _denied.remove(key)) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
