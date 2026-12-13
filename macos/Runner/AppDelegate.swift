import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  // Dibuat bersama menu dan jendela, sebelum Dart sempat membuka koneksi.
  override init() {
    raiseOpenFileLimit()
    super.init()
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}

/// App yang dibuka dari Finder hanya boleh memegang 256 berkas terbuka, dan
/// satu koneksi HTTPS ke cluster memakai tiga. Batas lunaknya dinaikkan ke
/// 4096, atau ke batas kerasnya; tidak pernah diturunkan. Bila gagal, app
/// tetap berjalan dengan batas semula.
func raiseOpenFileLimit() {
  var limit = rlimit()
  guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
  let wanted = min(limit.rlim_max, 4096)
  guard limit.rlim_cur < wanted else { return }
  limit.rlim_cur = wanted
  setrlimit(RLIMIT_NOFILE, &limit)
}
