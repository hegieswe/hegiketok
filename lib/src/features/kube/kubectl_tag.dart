import 'package:material_ui/material_ui.dart';

import '../../theme/app_theme.dart';

/// Label kecil "lewat kubectl" untuk shell dan port-forward yang dibuka lewat
/// kubectl di komputer ini karena server tidak melayani WebSocket.
class KubectlTag extends StatelessWidget {
  const KubectlTag() : super(key: const Key('kube.viaKubectl'));

  @override
  Widget build(BuildContext context) {
    Theme.of(context); // warna AppTheme ikut tema
    return Tooltip(
      message:
          'API server, atau proxy di depannya, tidak melayani WebSocket. App '
          'memakai kubectl di komputer ini sebagai gantinya, untuk cluster '
          'dan izin yang sama.',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
          color: AppTheme.surfaceHigh,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: AppTheme.borderStrong),
        ),
        child: Text(
          'lewat kubectl',
          maxLines: 1,
          softWrap: false,
          style: TextStyle(
            color: AppTheme.textPrimary,
            fontSize: 10.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}
