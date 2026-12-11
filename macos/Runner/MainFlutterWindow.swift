import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    // Ukuran isi terkecil: di bawah ini bilah atas, sidebar, dan panel tidak
    // lagi muat (tata letak akan terpotong).
    self.contentMinSize = NSSize(width: 800, height: 520)

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }
}
