import 'package:flutter_test/flutter_test.dart';
import 'package:nexus_term/src/kube/kube_client.dart';
import 'package:nexus_term/src/kube/resource_catalog.dart';

KubeResourceType _t(
  String group,
  String plural, {
  String? kind,
  bool namespaced = true,
  List<String> verbs = const ['get', 'list', 'watch'],
}) => KubeResourceType(
  group: group,
  version: 'v1',
  kind: kind ?? plural,
  plural: plural,
  namespaced: namespaced,
  verbs: verbs,
);

KubeDiscovery _core() => KubeDiscovery(
  types: [
    _t('', 'pods'),
    _t('', 'services'),
    _t('', 'events'),
    _t('events.k8s.io', 'events'),
    _t('', 'nodes', namespaced: false),
    _t('apps', 'deployments'),
    _t('metrics.k8s.io', 'pods'),
    _t('authorization.k8s.io', 'subjectaccessreviews', verbs: ['create']),
    _t('', 'bindings', verbs: ['create']),
    _t('lab.hegiketok.dev', 'backups', kind: 'Backup'),
    _t('lab.hegiketok.dev', 'restores', kind: 'Restore'),
    _t('a.example.com', 'widgets', kind: 'Widget'),
  ],
);

NavSection _sec(List<NavSection> s, String title) =>
    s.firstWhere((e) => e.title == title);

void main() {
  test('bagian berurutan dan tipe yang tak ada dilewati', () {
    final nav = buildNavigation(_core());
    expect(nav.map((s) => s.title).toList(), [
      'Workloads',
      'Jaringan',
      'Cluster',
      'Custom Resources',
      'Lainnya',
    ]);
    expect(_sec(nav, 'Workloads').entries.map((e) => e.label).toList(), [
      'Pods',
      'Deployments',
    ]);
  });

  test('Events: pilih events.k8s.io bila ada, bukan keduanya', () {
    final cluster = _sec(buildNavigation(_core()), 'Cluster');
    final events = cluster.entries.where((e) => e.label == 'Events').toList();
    expect(events, hasLength(1));
    expect(events.single.type.group, 'events.k8s.io');
    final d = KubeDiscovery(types: [_t('', 'events')]);
    expect(_sec(buildNavigation(d), 'Cluster').entries.single.type.group, '');
  });

  test('tanpa verb list tidak muncul di mana pun', () {
    final all = buildNavigation(_core())
        .expand((s) => s.entries)
        .map((e) => e.type.plural);
    expect(all, isNot(contains('subjectaccessreviews')));
    expect(all, isNot(contains('bindings')));
  });

  test('tipe bawaan tanpa tempat tampil di "Lainnya", tidak ada yang hilang '
      'atau ganda', () {
    final d = KubeDiscovery(
      types: [
        ..._core().types,
        _t('storage.k8s.io', 'csidrivers', kind: 'CSIDriver'),
        _t('', 'replicationcontrollers', kind: 'ReplicationController'),
        _t('', 'events', kind: 'Event'),
        _t('events.k8s.io', 'events', kind: 'Event'),
        _t('flowcontrol.apiserver.k8s.io', 'flowschemas', kind: 'FlowSchema'),
      ],
    );
    final nav = buildNavigation(d);
    expect(
      _sec(nav, 'Lainnya').entries.map((e) => e.label),
      containsAllInOrder(['CSIDriver', 'FlowSchema', 'ReplicationController']),
    );
    expect(nav.last.title, 'Lainnya');
    final shown = [for (final s in nav) ...s.entries.map((e) => e.type)];
    expect(shown.toSet(), hasLength(shown.length), reason: 'tidak ganda');
    expect(shown.where((t) => t.plural == 'events'), hasLength(1));
    final missing = d.types.where(
      (t) =>
          t.supports('list') && t.plural != 'events' && !shown.contains(t),
    );
    expect(missing, isEmpty);
  });

  test('metrik bukan Custom Resource; CRD dikelompokkan per grup terurut', () {
    final cr = _sec(buildNavigation(_core()), 'Custom Resources');
    expect(cr.entries.map((e) => e.type.group).toList(), [
      'a.example.com',
      'lab.hegiketok.dev',
      'lab.hegiketok.dev',
    ]);
    expect(cr.entries.map((e) => e.label).toList(), [
      'Widget',
      'Backup',
      'Restore',
    ]);
    expect(cr.entries.every((e) => e.group != null), isTrue);
    expect(cr.entries[1].group, 'lab.hegiketok.dev');
  });

  test('OpenShift hanya bila isOpenShift, dan tidak ganda di CR', () {
    expect(
      buildNavigation(_core()).any((s) => s.title == 'OpenShift'),
      isFalse,
    );
    final d = KubeDiscovery(
      types: [
        _t('route.openshift.io', 'routes', kind: 'Route'),
        _t('apps.openshift.io', 'deploymentconfigs', kind: 'DeploymentConfig'),
        _t('project.openshift.io', 'projects', namespaced: false),
        _t('build.openshift.io', 'buildconfigs', kind: 'BuildConfig'),
        _t('x.io', 'foos', kind: 'Foo'),
      ],
    );
    final nav = buildNavigation(d);
    expect(_sec(nav, 'OpenShift').entries.map((e) => e.label).toList(), [
      'Routes',
      'DeploymentConfigs',
      'Projects',
      'BuildConfigs',
    ]);
    expect(
      _sec(nav, 'Custom Resources').entries.map((e) => e.type.group).toList(),
      ['x.io'],
    );
  });

  test('Gateway hanya bila grupnya ada; bagian lain lengkap', () {
    final d = KubeDiscovery(
      types: [
        _t('', 'services'),
        _t('networking.k8s.io', 'ingresses'),
        _t('gateway.networking.k8s.io', 'gateways'),
        _t('gateway.networking.k8s.io', 'httproutes'),
        _t('gateway.networking.k8s.io', 'gatewayclasses', namespaced: false),
        _t('rbac.authorization.k8s.io', 'clusterroles', namespaced: false),
        _t('storage.k8s.io', 'storageclasses', namespaced: false),
      ],
    );
    final nav = buildNavigation(d);
    expect(_sec(nav, 'Jaringan').entries.map((e) => e.label).toList(), [
      'Services',
      'Ingresses',
      'Gateways',
      'HTTPRoutes',
      'GatewayClasses',
    ]);
    expect(_sec(nav, 'Akses').entries.single.label, 'ClusterRoles');
    expect(_sec(nav, 'Penyimpanan').entries.single.label, 'StorageClasses');
    expect(nav.any((s) => s.title == 'Custom Resources'), isFalse);
  });

  test('tipe bawaan tambahan muncul setelah entri utama', () {
    final d = KubeDiscovery(
      types: [
        _t('', 'services'),
        _t('', 'endpoints'),
        _t('discovery.k8s.io', 'endpointslices'),
        _t('networking.k8s.io', 'ingressclasses', namespaced: false),
        _t('', 'configmaps'),
        _t('', 'resourcequotas'),
        _t('scheduling.k8s.io', 'priorityclasses', namespaced: false),
        _t('node.k8s.io', 'runtimeclasses', namespaced: false),
        _t('', 'nodes', namespaced: false),
        _t(
          'apiextensions.k8s.io',
          'customresourcedefinitions',
          namespaced: false,
        ),
        _t('coordination.k8s.io', 'leases'),
        _t('apiregistration.k8s.io', 'apiservices', namespaced: false),
      ],
    );
    final nav = buildNavigation(d);
    List<String> labels(String t) =>
        _sec(nav, t).entries.map((e) => e.label).toList();
    expect(labels('Jaringan'), [
      'Services',
      'Endpoints',
      'EndpointSlices',
      'IngressClasses',
    ]);
    expect(labels('Konfigurasi'), [
      'ConfigMaps',
      'ResourceQuotas',
      'PriorityClasses',
      'RuntimeClasses',
    ]);
    expect(labels('Cluster'), [
      'Nodes',
      'CustomResourceDefinitions',
      'Leases',
      'APIServices',
    ]);
    expect(nav.any((s) => s.title == 'Custom Resources'), isFalse);
  });

  test('pencocokan grup tepat: autoscaling.k8s.io & myapps.example.com', () {
    final d = KubeDiscovery(
      types: [
        _t('autoscaling.k8s.io', 'verticalpodautoscalers', kind: 'VPA'),
        _t('myapps.example.com', 'things', kind: 'Thing'),
      ],
    );
    final cr = _sec(buildNavigation(d), 'Custom Resources');
    expect(cr.entries.map((e) => e.label).toSet(), {'VPA', 'Thing'});
  });
}
