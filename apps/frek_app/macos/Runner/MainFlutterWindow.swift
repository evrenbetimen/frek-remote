import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private let menuBar = MenuBarBridge()

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController

    // The shell is a three-column layout; the storyboard's 800x600 is too small
    // for it. Size to the screen like the CLT runner does.
    self.minSize = NSSize(width: 1100, height: 700)
    if let screen = self.screen ?? NSScreen.main {
      let visible = screen.visibleFrame
      self.setContentSize(
        NSSize(
          width: min(1440, visible.width - 40),
          height: min(900, visible.height - 40)))
    }
    self.center()
    self.title = "Frek Remote"
    self.titleVisibility = .hidden
    self.titlebarAppearsTransparent = true
    self.backgroundColor = NSColor(
      calibratedRed: 0.106, green: 0.125, blue: 0.153, alpha: 1)

    RegisterGeneratedPlugins(registry: flutterViewController)
    menuBar.attach(to: flutterViewController)

    // Come to the front on launch, including scripted runs.
    self.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)

    super.awakeFromNib()
  }
}
