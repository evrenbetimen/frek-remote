// Command-line-tools runner for Frek Remote.
//
// The stock macOS runner is driven by `macos/Runner/MainMenu.xib` and built by
// Xcode. When a machine has only the Command Line Tools (no `xcodebuild`, no
// `ibtool`) this runner stands in: it builds the same window in code, so
// `tool/build_macos_clt.sh` can produce a real `.app` with `flutter assemble`
// and `swiftc`.

import Cocoa
import FlutterMacOS

final class AppDelegate: NSObject, NSApplicationDelegate {
  private var window: NSWindow?

  func applicationDidFinishLaunching(_ notification: Notification) {
    buildMenu()

    // Command-line switches are forwarded to Dart through the environment:
    // the macOS embedder does not hand NSProcessInfo arguments to `main`.
    let switches = CommandLine.arguments.dropFirst().joined(separator: " ")
    setenv("FREK_ARGS", switches, 1)

    let controller = FlutterViewController()
    RegisterGeneratedPlugins(registry: controller)

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    window.title = "Frek Remote"
    // The Flutter top bar draws the brand, so the native title stays hidden and
    // the content runs to the top edge under the traffic lights.
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.backgroundColor = NSColor(
      calibratedRed: 0.106, green: 0.125, blue: 0.153, alpha: 1)
    window.minSize = NSSize(width: 1100, height: 700)
    window.contentViewController = controller
    if let screen = NSScreen.main {
      let visible = screen.visibleFrame
      window.setContentSize(
        NSSize(
          width: min(1440, visible.width - 40),
          height: min(900, visible.height - 40)))
    }
    window.center()
    window.makeKeyAndOrderFront(nil)
    self.window = window

    NSApp.appearance = NSAppearance(named: .darkAqua)
    NSApp.activate(ignoringOtherApps: true)
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  /// A menu bar with the two things this window actually needs: quitting and the
  /// standard Edit actions that text fields rely on.
  private func buildMenu() {
    let mainMenu = NSMenu()

    let appItem = NSMenuItem()
    let appMenu = NSMenu()
    appMenu.addItem(
      withTitle: "Frek Remote Hakkında", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
      keyEquivalent: "")
    appMenu.addItem(.separator())
    appMenu.addItem(
      withTitle: "Gizle", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    appMenu.addItem(
      withTitle: "Diğerlerini Gizle", action: #selector(NSApplication.hideOtherApplications(_:)),
      keyEquivalent: "h"
    ).keyEquivalentModifierMask = [.command, .option]
    appMenu.addItem(.separator())
    appMenu.addItem(
      withTitle: "Frek Remote'tan Çık", action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q")
    appItem.submenu = appMenu
    mainMenu.addItem(appItem)

    let editItem = NSMenuItem()
    let editMenu = NSMenu(title: "Düzen")
    editMenu.addItem(withTitle: "Geri Al", action: Selector(("undo:")), keyEquivalent: "z")
    editMenu.addItem(withTitle: "Yinele", action: Selector(("redo:")), keyEquivalent: "Z")
    editMenu.addItem(.separator())
    editMenu.addItem(withTitle: "Kes", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    editMenu.addItem(withTitle: "Kopyala", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "Yapıştır", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(
      withTitle: "Tümünü Seç", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editItem.submenu = editMenu
    mainMenu.addItem(editItem)

    let windowItem = NSMenuItem()
    let windowMenu = NSMenu(title: "Pencere")
    windowMenu.addItem(
      withTitle: "Simge Durumuna Küçült", action: #selector(NSWindow.performMiniaturize(_:)),
      keyEquivalent: "m")
    windowMenu.addItem(
      withTitle: "Yakınlaştır", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
    windowItem.submenu = windowMenu
    mainMenu.addItem(windowItem)

    NSApp.mainMenu = mainMenu
  }
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
