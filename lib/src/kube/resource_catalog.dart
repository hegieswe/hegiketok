// Katalog navigasi cluster: bagian & entri dibangun dari hasil discovery
// (spec §7.3), termasuk CRD dan tipe OpenShift. Murni data, tanpa widget.
import 'kube_client.dart';

class NavEntry {
  const NavEntry({required this.type, required this.label, this.group});

  final KubeResourceType type;
  final String label;

  /// Grup API untuk pengelompokan di "Custom Resources", atau grup/versi di
  /// "Lainnya"; null untuk entri lain.
  final String? group;
}

class NavSection {
  const NavSection({required this.title, required this.entries});

  final String title;
  final List<NavEntry> entries;
}

typedef _Spec = (String group, String plural, String label);

const _workloads = <_Spec>[
  ('', 'pods', 'Pods'),
  ('apps', 'deployments', 'Deployments'),
  ('apps', 'statefulsets', 'StatefulSets'),
  ('apps', 'daemonsets', 'DaemonSets'),
  ('apps', 'replicasets', 'ReplicaSets'),
  ('batch', 'jobs', 'Jobs'),
  ('batch', 'cronjobs', 'CronJobs'),
];

const _network = <_Spec>[
  ('', 'services', 'Services'),
  ('networking.k8s.io', 'ingresses', 'Ingresses'),
  ('networking.k8s.io', 'networkpolicies', 'NetworkPolicies'),
  ('gateway.networking.k8s.io', 'gateways', 'Gateways'),
  ('gateway.networking.k8s.io', 'httproutes', 'HTTPRoutes'),
  ('', 'endpoints', 'Endpoints'),
  ('discovery.k8s.io', 'endpointslices', 'EndpointSlices'),
  ('networking.k8s.io', 'ingressclasses', 'IngressClasses'),
  ('gateway.networking.k8s.io', 'gatewayclasses', 'GatewayClasses'),
];

const _config = <_Spec>[
  ('', 'configmaps', 'ConfigMaps'),
  ('', 'secrets', 'Secrets'),
  ('autoscaling', 'horizontalpodautoscalers', 'HorizontalPodAutoscalers'),
  ('policy', 'poddisruptionbudgets', 'PodDisruptionBudgets'),
  ('', 'resourcequotas', 'ResourceQuotas'),
  ('', 'limitranges', 'LimitRanges'),
  ('scheduling.k8s.io', 'priorityclasses', 'PriorityClasses'),
  ('node.k8s.io', 'runtimeclasses', 'RuntimeClasses'),
];

const _storage = <_Spec>[
  ('', 'persistentvolumeclaims', 'PersistentVolumeClaims'),
  ('', 'persistentvolumes', 'PersistentVolumes'),
  ('storage.k8s.io', 'storageclasses', 'StorageClasses'),
];

const _cluster = <_Spec>[
  ('', 'nodes', 'Nodes'),
  ('', 'namespaces', 'Namespaces'),
  // Events ditangani khusus: events.k8s.io didahulukan, lalu core.
];

const _clusterExtra = <_Spec>[
  (
    'apiextensions.k8s.io',
    'customresourcedefinitions',
    'CustomResourceDefinitions',
  ),
  ('coordination.k8s.io', 'leases', 'Leases'),
  (
    'certificates.k8s.io',
    'certificatesigningrequests',
    'CertificateSigningRequests',
  ),
  ('apiregistration.k8s.io', 'apiservices', 'APIServices'),
];

const _access = <_Spec>[
  ('', 'serviceaccounts', 'ServiceAccounts'),
  ('rbac.authorization.k8s.io', 'roles', 'Roles'),
  ('rbac.authorization.k8s.io', 'rolebindings', 'RoleBindings'),
  ('rbac.authorization.k8s.io', 'clusterroles', 'ClusterRoles'),
  ('rbac.authorization.k8s.io', 'clusterrolebindings', 'ClusterRoleBindings'),
];

const _openshift = <_Spec>[
  ('route.openshift.io', 'routes', 'Routes'),
  ('apps.openshift.io', 'deploymentconfigs', 'DeploymentConfigs'),
  ('project.openshift.io', 'projects', 'Projects'),
  ('build.openshift.io', 'buildconfigs', 'BuildConfigs'),
];

/// Grup bawaan Kubernetes/OpenShift: bukan Custom Resources. Tipenya yang
/// tidak punya tempat di bagian lain tampil di "Lainnya".
const _builtinGroups = <String>{
  '',
  'apps',
  'batch',
  'networking.k8s.io',
  'gateway.networking.k8s.io',
  'autoscaling',
  'policy',
  'storage.k8s.io',
  'events.k8s.io',
  'rbac.authorization.k8s.io',
  'metrics.k8s.io',
  'authentication.k8s.io',
  'authorization.k8s.io',
  'admissionregistration.k8s.io',
  'apiextensions.k8s.io',
  'apiregistration.k8s.io',
  'certificates.k8s.io',
  'coordination.k8s.io',
  'discovery.k8s.io',
  'flowcontrol.apiserver.k8s.io',
  'node.k8s.io',
  'scheduling.k8s.io',
  'internal.apiserver.k8s.io',
  'resource.k8s.io',
  'route.openshift.io',
  'apps.openshift.io',
  'project.openshift.io',
  'build.openshift.io',
};

List<NavSection> buildNavigation(KubeDiscovery d) {
  final listable = [
    for (final t in d.types)
      if (t.supports('list') && !t.plural.contains('/')) t,
  ];

  KubeResourceType? find(String group, String plural) {
    for (final t in listable) {
      if (t.group == group && t.plural == plural) return t;
    }
    return null;
  }

  List<NavEntry> entries(List<_Spec> specs) => [
    for (final s in specs)
      if (find(s.$1, s.$2) case final t?) NavEntry(type: t, label: s.$3),
  ];

  final cluster = entries(_cluster);
  final events = find('events.k8s.io', 'events') ?? find('', 'events');
  if (events != null) {
    cluster.add(NavEntry(type: events, label: 'Events'));
  }
  cluster.addAll(entries(_clusterExtra));

  final custom =
      [
        for (final t in listable)
          if (!_builtinGroups.contains(t.group))
            NavEntry(type: t, label: t.kind, group: t.group),
      ]..sort((a, b) {
        final g = a.group!.compareTo(b.group!);
        return g != 0 ? g : a.label.compareTo(b.label);
      });

  final sections = <NavSection>[
    NavSection(title: 'Workloads', entries: entries(_workloads)),
    NavSection(title: 'Jaringan', entries: entries(_network)),
    NavSection(title: 'Konfigurasi', entries: entries(_config)),
    NavSection(title: 'Penyimpanan', entries: entries(_storage)),
    NavSection(title: 'Cluster', entries: cluster),
    NavSection(title: 'Akses', entries: entries(_access)),
    NavSection(title: 'Custom Resources', entries: custom),
    if (d.isOpenShift)
      NavSection(title: 'OpenShift', entries: entries(_openshift)),
  ];
  // Tidak ada tipe yang hilang diam-diam: sisanya di bagian sendiri.
  final placed = {
    for (final s in sections)
      for (final e in s.entries) e.type,
  };
  final rest =
      [
        for (final t in listable)
          if (!placed.contains(t) && t.plural != 'events')
            NavEntry(type: t, label: t.kind, group: t.apiVersion),
      ]..sort((a, b) {
        final l = a.label.compareTo(b.label);
        return l != 0 ? l : a.group!.compareTo(b.group!);
      });
  sections.add(NavSection(title: 'Lainnya', entries: rest));
  return [
    for (final s in sections)
      if (s.entries.isNotEmpty) s,
  ];
}
