import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  // A remote desktop is something you leave running: closing the window hides
  // it to the menu bar, and quitting is an explicit act (status menu or Cmd-Q).
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
