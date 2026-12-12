import 'package:material_ui/material_ui.dart';

import '../../kube/log_lines.dart' show sanitizeLogText;

/// [value] dari server sebagai satu baris teks biasa, paling panjang [max].
String plainServerText(Object? value, [int max = 80]) {
  final t = sanitizeLogText('${value ?? ''}'.replaceAll(RegExp(r'\s+'), ' '))
      .trim();
  return t.length <= max
      ? t
      : '${String.fromCharCodes(t.runes.take(max - 1))}…';
}

/// Alamat server satu baris. Bila tidak muat, yang dipotong bagian tengahnya:
/// segmen path terakhir tetap terlihat, karena hanya itu pembeda cluster yang
/// berbagi satu host (mis. Rancher, `…/k8s/clusters/<id>`).
class ServerText extends StatelessWidget {
  const ServerText(this.text, {super.key, required this.style});

  final String text;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final slash = text.lastIndexOf('/');
    final plain = Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
    if (slash <= 0) return plain;

    final head = text.substring(0, slash).characters;
    final tail = text.substring(slash);
    final full = DefaultTextStyle.of(context).style.merge(style);
    final direction = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    Size measure(String s) {
      final painter = TextPainter(
        text: TextSpan(text: s, style: full),
        maxLines: 1,
        textDirection: direction,
        textScaler: scaler,
      )..layout();
      final size = painter.size;
      painter.dispose();
      return size;
    }

    final size = measure(text);
    // Tinggi tetap: kartu beranda memakai IntrinsicHeight, yang tidak bisa
    // menanyai LayoutBuilder.
    return SizedBox(
      height: size.height,
      child: LayoutBuilder(
        builder: (context, box) {
          if (size.width <= box.maxWidth) return plain;
          String cut(int n) => '${head.take(n)}…$tail';
          if (measure(cut(1)).width > box.maxWidth) return plain;
          var lo = 1, hi = head.length;
          while (lo < hi) {
            final mid = (lo + hi + 1) >> 1;
            if (measure(cut(mid)).width <= box.maxWidth) {
              lo = mid;
            } else {
              hi = mid - 1;
            }
          }
          return Text(
            cut(lo),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            semanticsLabel: text,
            style: style,
          );
        },
      ),
    );
  }
}
