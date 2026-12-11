import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'link_state.dart';

/// Kontrak umum untuk satu tab di workspace — bisa berupa terminal (lokal/SSH)
/// maupun browser file SFTP. Workspace menampilkan daftar [WorkspaceTab] tanpa
/// perlu tahu jenis isinya.
abstract class WorkspaceTab {
  /// Label untuk tab.
  String get title;

  /// Ikon untuk tab.
  IconData get icon;

  /// Konten yang ditampilkan saat tab aktif.
  Widget build(BuildContext context);

  /// Keadaan koneksi LANGSUNG tab ini (menyambung / tersambung / gagal).
  /// null bila tab tidak berbasis koneksi. Menggerakkan indikator status di
  /// tab, sidebar, dan kartu host — jadi harus mencerminkan koneksi NYATA,
  /// bukan sekadar "tab terbuka".
  ValueListenable<LinkState>? get link => null;

  /// Lepaskan sumber daya (koneksi, proses) saat tab ditutup.
  void dispose();
}
