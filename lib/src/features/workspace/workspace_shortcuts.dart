import 'package:flutter/services.dart';

/// Perintah workspace yang bisa dipicu dari keyboard.
enum WorkspaceCommand {
  palette,
  newLocalTab,
  newHost,
  closeTab,
  nextTab,
  previousTab,
  selectTab,
  splitRight,
  splitDown,
  toggleSidebar,
  settings,
  find,
}

/// Hasil pencocokan sebuah tombol dengan pintasan workspace.
class WorkspaceShortcut {
  const WorkspaceShortcut(this.command, {this.tabIndex});

  final WorkspaceCommand command;

  /// Hanya untuk [WorkspaceCommand.selectTab]: indeks tab (mulai 0), atau
  /// [lastTab] untuk tab paling kanan.
  final int? tabIndex;

  /// Penanda "tab paling kanan" (⌘9, seperti di browser).
  static const int lastTab = -1;

  @override
  bool operator ==(Object other) =>
      other is WorkspaceShortcut &&
      other.command == command &&
      other.tabIndex == tabIndex;

  @override
  int get hashCode => Object.hash(command, tabIndex);

  @override
  String toString() => tabIndex == null
      ? 'WorkspaceShortcut(${command.name})'
      : 'WorkspaceShortcut(${command.name}, $tabIndex)';
}

/// Teks pintasan untuk ditampilkan di tooltip dan palet perintah.
const Map<WorkspaceCommand, String> kShortcutLabels = {
  WorkspaceCommand.palette: '⌘K',
  WorkspaceCommand.newLocalTab: '⌘T',
  WorkspaceCommand.newHost: '⌘N',
  WorkspaceCommand.closeTab: '⌘W',
  WorkspaceCommand.nextTab: '⌃Tab',
  WorkspaceCommand.previousTab: '⌃⇧Tab',
  WorkspaceCommand.selectTab: '⌘1–9',
  WorkspaceCommand.splitRight: '⌘D',
  WorkspaceCommand.splitDown: '⇧⌘D',
  WorkspaceCommand.toggleSidebar: '⌘B',
  WorkspaceCommand.settings: '⌘,',
  WorkspaceCommand.find: '⌘F',
};

/// Berpindah antara dock dan tabel di tab cluster. Ditangani dock-nya sendiri,
/// bukan [matchWorkspaceShortcut].
const kDockSwitchShortcut = '⌘J';

/// Tempelkan petunjuk pintasan ke sebuah label, mis. `Pengaturan (⌘,)`.
String withShortcut(String label, WorkspaceCommand command) {
  final hint = kShortcutLabels[command];
  return hint == null ? label : '$label ($hint)';
}

const List<PhysicalKeyboardKey> _digitKeys = [
  PhysicalKeyboardKey.digit1,
  PhysicalKeyboardKey.digit2,
  PhysicalKeyboardKey.digit3,
  PhysicalKeyboardKey.digit4,
  PhysicalKeyboardKey.digit5,
  PhysicalKeyboardKey.digit6,
  PhysicalKeyboardKey.digit7,
  PhysicalKeyboardKey.digit8,
  PhysicalKeyboardKey.digit9,
];

/// Cocokkan sebuah tombol (beserta pengubah yang sedang ditekan) dengan
/// pintasan workspace. Mengembalikan null bila bukan pintasan.
///
/// Semua pintasan memakai ⌘ — tombol yang tidak dipakai shell (yang memakai
/// ⌃ dan ⌥) — sehingga tidak merebut ketikan terminal. Pengecualian: ⌃Tab
/// untuk berpindah tab, kebiasaan umum di terminal & browser.
///
/// Huruf dicocokkan lewat tombol LOGIS (mengikuti tata letak keyboard);
/// angka dan kurung siku lewat tombol FISIK, karena pada sebagian tata letak
/// karakter itu butuh Shift.
WorkspaceShortcut? matchWorkspaceShortcut({
  required LogicalKeyboardKey logical,
  required PhysicalKeyboardKey physical,
  required bool meta,
  required bool control,
  required bool shift,
  required bool alt,
}) {
  if (alt) return null;

  // ⌃Tab / ⌃⇧Tab → tab berikut / sebelumnya.
  if (control && !meta && logical == LogicalKeyboardKey.tab) {
    return WorkspaceShortcut(
      shift ? WorkspaceCommand.previousTab : WorkspaceCommand.nextTab,
    );
  }

  if (!meta || control) return null;

  // ⇧⌘] / ⇧⌘[ → tab berikut / sebelumnya (baku di macOS).
  if (shift && physical == PhysicalKeyboardKey.bracketRight) {
    return const WorkspaceShortcut(WorkspaceCommand.nextTab);
  }
  if (shift && physical == PhysicalKeyboardKey.bracketLeft) {
    return const WorkspaceShortcut(WorkspaceCommand.previousTab);
  }

  // ⇧⌘D → split bawah.
  if (shift) {
    return logical == LogicalKeyboardKey.keyD
        ? const WorkspaceShortcut(WorkspaceCommand.splitDown)
        : null;
  }

  // ⌘1…⌘8 → tab ke-n; ⌘9 → tab terakhir.
  final digit = _digitKeys.indexOf(physical);
  if (digit >= 0) {
    return WorkspaceShortcut(
      WorkspaceCommand.selectTab,
      tabIndex: digit == 8 ? WorkspaceShortcut.lastTab : digit,
    );
  }

  final command = _metaLetters[logical];
  return command == null ? null : WorkspaceShortcut(command);
}

final Map<LogicalKeyboardKey, WorkspaceCommand> _metaLetters = {
  LogicalKeyboardKey.keyK: WorkspaceCommand.palette,
  LogicalKeyboardKey.keyT: WorkspaceCommand.newLocalTab,
  LogicalKeyboardKey.keyN: WorkspaceCommand.newHost,
  LogicalKeyboardKey.keyW: WorkspaceCommand.closeTab,
  LogicalKeyboardKey.keyD: WorkspaceCommand.splitRight,
  LogicalKeyboardKey.keyB: WorkspaceCommand.toggleSidebar,
  LogicalKeyboardKey.comma: WorkspaceCommand.settings,
  LogicalKeyboardKey.keyF: WorkspaceCommand.find,
};
