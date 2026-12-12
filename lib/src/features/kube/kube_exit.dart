import '../../kube/exit_gate.dart';
import '../../kube/kubectl_fallback.dart';
import '../../kube/port_forwarder.dart';
import 'kubectl_terminal.dart';

/// App akan berhenti; tabnya tidak di-dispose. Tolak yang baru, hentikan
/// pendengar port-forward, lalu tutup terminal dan kubectl sampai tidak ada
/// yang tersisa atau [limit] habis. Tidak pernah melempar.
Future<void> closeKubeForExit({Duration limit = const Duration(seconds: 4)}) =>
    ExitGate.closing(limit, () async {
      final stopped = await Future.wait([
        KubeForwardManager.stopAll(),
        KubectlTerminalItem.closeAll(limit: limit),
        KubectlFallback.closeAll(limit: limit),
      ]);
      return stopped.every((ok) => ok);
    });
