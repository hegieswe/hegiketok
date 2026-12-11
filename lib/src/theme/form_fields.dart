import 'package:material_ui/material_ui.dart';

import 'app_theme.dart';

/// Tinggi seragam kontrol satu baris di form (kolom teks, dropdown, tombol
/// di sebelah kolom) pada kerapatan desktop.
const double kFieldHeight = 40;

/// Dekorasi seragam untuk kolom isian di dialog/form.
///
/// [vertical] diatur supaya setiap kontrol satu baris tingginya sama
/// ([kFieldHeight]): kolom teks berisi baris 20 px → 14; dropdown berisi
/// 24 px → 12.
InputDecoration appFieldDecoration({
  String? hint,
  Widget? suffix,
  double vertical = 14,
}) {
  OutlineInputBorder border(Color c) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(AppTheme.rSm),
    borderSide: BorderSide(color: c),
  );
  return InputDecoration(
    hintText: hint,
    hintStyle: TextStyle(color: AppTheme.textFaint, fontSize: 13),
    isDense: true,
    filled: true,
    fillColor: AppTheme.surfaceInput,
    suffixIcon: suffix,
    contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: vertical),
    enabledBorder: border(AppTheme.border),
    focusedBorder: border(AppTheme.accent),
    errorBorder: border(AppTheme.danger),
    focusedErrorBorder: border(AppTheme.danger),
  );
}

/// Gaya teks isi kolom: tinggi baris dikunci 20 px supaya tinggi kolom tidak
/// bergantung pada metrik font tiap platform.
TextStyle appFieldTextStyle() =>
    TextStyle(color: AppTheme.textPrimary, fontSize: 14, height: 20 / 14);

/// Gaya label kecil di atas kolom.
TextStyle appFieldLabelStyle() =>
    TextStyle(color: AppTheme.textMuted, fontSize: 12);

/// Kolom isian berlabel dengan gaya seragam.
class LabeledField extends StatelessWidget {
  const LabeledField({
    super.key,
    required this.label,
    required this.controller,
    this.fieldKey,
    this.focusNode,
    this.hint,
    this.obscure = false,
    this.autofocus = false,
    this.keyboardType,
    this.validator,
    this.suffix,
    this.onChanged,
    this.onSubmitted,
  });

  final String label;
  final TextEditingController controller;

  /// Kunci untuk [TextFormField]-nya (dipakai pengujian tampilan).
  final Key? fieldKey;
  final FocusNode? focusNode;
  final String? hint;
  final bool obscure;
  final bool autofocus;
  final TextInputType? keyboardType;
  final String? Function(String?)? validator;
  final Widget? suffix;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: appFieldLabelStyle()),
        const SizedBox(height: 6),
        TextFormField(
          key: fieldKey,
          controller: controller,
          focusNode: focusNode,
          obscureText: obscure,
          autofocus: autofocus,
          keyboardType: keyboardType,
          validator: validator,
          onChanged: onChanged,
          onFieldSubmitted: onSubmitted,
          style: appFieldTextStyle(),
          decoration: appFieldDecoration(hint: hint, suffix: suffix),
        ),
      ],
    );
  }
}

/// Peringatan kecil di bawah sebuah kolom (tidak menghalangi simpan).
class FieldWarning extends StatelessWidget {
  const FieldWarning(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber_rounded, size: 14, color: AppTheme.warning),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              style: TextStyle(color: AppTheme.warning, fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }
}

/// Kepala dialog seragam: ubin ikon aksen + judul (+ keterangan) + tutup.
class DialogHeader extends StatelessWidget {
  const DialogHeader({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.onClose,
  });

  final IconData icon;
  final String title;
  final String? subtitle;

  /// null = tombol tutup dinonaktifkan (mis. sedang menyimpan).
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 14, 10, 12),
      child: Row(
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: AppTheme.accentSoft,
              borderRadius: BorderRadius.circular(AppTheme.rSm),
            ),
            child: Icon(icon, color: AppTheme.accent, size: 16),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (subtitle != null)
                  Text(
                    subtitle!,
                    style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
                  ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Tutup',
            visualDensity: VisualDensity.compact,
            icon: Icon(Icons.close_rounded, size: 18, color: AppTheme.textMuted),
            onPressed: onClose,
          ),
        ],
      ),
    );
  }
}
