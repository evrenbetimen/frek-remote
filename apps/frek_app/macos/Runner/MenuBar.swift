import Cocoa
import FlutterMacOS
import ServiceManagement

/// The menu-bar face of the app: a status item that says what the machine is
/// doing (idle, hosting, session live), a menu to open/close access and copy the
/// one-time password, and the launch-at-login switch.
///
/// The shell owns the state; this file renders whatever the last `update` said
/// and forwards clicks back over `frek/menubar`. The only thing it decides on
/// its own is the pasteboard write, which it reports back so the shell can log
/// that the copy really happened.
final class MenuBarBridge: NSObject {
  private static let channelName = "frek/menubar"

  private var channel: FlutterMethodChannel?
  private var statusItem: NSStatusItem?
  private var latestUpdate: [String: Any] = [:]

  func attach(to controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: Self.channelName, binaryMessenger: controller.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    self.channel = channel
    installStatusItem()
  }

  // MARK: - status item

  private func installStatusItem() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let button = item.button {
      button.target = self
      button.action = #selector(handleClick(_:))
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
      button.imagePosition = .imageLeading
      button.image = NSImage(
        systemSymbolName: "dot.radiowaves.left.and.right", accessibilityDescription: "Frek Remote")
      button.image?.isTemplate = true
    }
    statusItem = item
    applyStatus()
  }

  @objc private func handleClick(_ sender: Any?) {
    let event = NSApp.currentEvent
    let wantsMenu = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
    if wantsMenu {
      showMenu()
    } else {
      openWindow()
    }
  }

  /// A menu only while it is open: otherwise the click would be swallowed by the
  /// menu and could never open the window.
  private func showMenu() {
    guard let item = statusItem else { return }
    item.menu = buildMenu()
    item.button?.performClick(nil)
    item.menu = nil
  }

  private func applyStatus() {
    guard let button = statusItem?.button else { return }
    let hosting = latestUpdate["hosting"] as? Bool ?? false
    let sessionLive = latestUpdate["sessionLive"] as? Bool ?? false
    let color: NSColor = sessionLive || hosting ? .systemGreen : .secondaryLabelColor
    let title = NSMutableAttributedString(string: "Frek ")
    title.append(
      NSAttributedString(
        string: "●",
        attributes: [
          .foregroundColor: color,
          .baselineOffset: 1.5,
        ]))
    button.attributedTitle = title
    if let tooltip = latestUpdate["tooltip"] as? String, !tooltip.isEmpty {
      button.toolTip = tooltip
    } else {
      button.toolTip = "Frek Remote"
    }
  }

  private func buildMenu() -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false

    let stateLine = NSMenuItem(title: stateText(), action: nil, keyEquivalent: "")
    stateLine.isEnabled = false
    menu.addItem(stateLine)

    menu.addItem(.separator())

    let hosting = latestUpdate["hosting"] as? Bool ?? false
    let toggle = NSMenuItem(
      title: hosting ? "Erişimi kapat" : "Erişime aç",
      action: #selector(toggleHost), keyEquivalent: "")
    toggle.target = self
    toggle.isEnabled = latestUpdate["agentReady"] as? Bool ?? true
    menu.addItem(toggle)

    let password = latestUpdate["password"] as? String
    let copy = NSMenuItem(title: "Şifreyi kopyala", action: #selector(copyPassword), keyEquivalent: "")
    copy.target = self
    copy.isEnabled = (password?.isEmpty == false)
    menu.addItem(copy)

    if let activity = latestUpdate["lastActivity"] as? String, !activity.isEmpty {
      let line = NSMenuItem(title: "Son etkinlik: \(shorten(activity, 64))", action: nil, keyEquivalent: "")
      line.isEnabled = false
      menu.addItem(line)
    }

    menu.addItem(.separator())

    let open = NSMenuItem(title: "Pencereyi aç", action: #selector(openWindow), keyEquivalent: "o")
    open.target = self
    menu.addItem(open)

    let quit = NSMenuItem(title: "Çıkış", action: #selector(quit), keyEquivalent: "q")
    quit.target = self
    menu.addItem(quit)
    return menu
  }

  private func stateText() -> String {
    let hosting = latestUpdate["hosting"] as? Bool ?? false
    let sessionLive = latestUpdate["sessionLive"] as? Bool ?? false
    let password = latestUpdate["password"] as? String
    if sessionLive {
      if let peer = latestUpdate["sessionPeer"] as? String, !peer.isEmpty {
        return "Oturum canlı · \(peer)"
      }
      return "Oturum canlı"
    }
    if hosting {
      if let password, !password.isEmpty { return "Erişim açık · şifre \(password)" }
      return "Erişim açılıyor…"
    }
    return "Hazır · erişim kapalı"
  }

  private func shorten(_ text: String, _ limit: Int) -> String {
    let flat = text.replacingOccurrences(of: "\n", with: " · ")
    if flat.count <= limit { return flat }
    return String(flat.prefix(limit - 1)) + "…"
  }

  @objc private func toggleHost() {
    channel?.invokeMethod("toggleHost", arguments: nil)
  }

  @objc private func copyPassword() {
    guard let password = latestUpdate["password"] as? String, !password.isEmpty else { return }
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(password, forType: .string)
    channel?.invokeMethod("passwordCopied", arguments: password)
  }

  @objc private func openWindow() {
    NSApp.activate(ignoringOtherApps: true)
    let window = NSApp.windows.first { $0.canBecomeKey && $0.contentViewController != nil }
    window?.makeKeyAndOrderFront(nil)
  }

  @objc private func quit() {
    // The shell owns the agent; give it the chance to close the child process.
    channel?.invokeMethod("quit", arguments: nil)
  }

  // MARK: - channel

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "update":
      latestUpdate = call.arguments as? [String: Any] ?? [:]
      applyStatus()
      result(nil)
    case "loginItemStatus":
      result(loginItemStatus())
    case "setLoginItem":
      let args = call.arguments as? [String: Any] ?? [:]
      result(setLoginItem(enabled: args["enabled"] as? Bool ?? false))
    case "terminate":
      NSApp.terminate(nil)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - launch at login

  private func loginItemStatus() -> [String: Any] {
    guard #available(macOS 13.0, *) else {
      return [
        "available": false,
        "enabled": false,
        "detail":
          "Bu macOS sürümünde (13 öncesi) kayıt API'si yok. Uygulamayı Sistem Ayarları › "
          + "Genel › Açılış Öğeleri bölümünden elle eklemeniz gerekir.",
      ]
    }
    let status = SMAppService.mainApp.status
    return describe(status: status, error: nil)
  }

  private func setLoginItem(enabled: Bool) -> [String: Any] {
    guard #available(macOS 13.0, *) else {
      return [
        "available": false,
        "enabled": false,
        "detail":
          "Bu macOS sürümünde (13 öncesi) kayıt API'si yok. Uygulamayı Sistem Ayarları › "
          + "Genel › Açılış Öğeleri bölümünden elle eklemeniz gerekir.",
      ]
    }
    var failure: String?
    do {
      if enabled {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
    } catch {
      failure = error.localizedDescription
    }
    // Whatever happened, the OS is the source of truth for the answer.
    return describe(status: SMAppService.mainApp.status, error: failure)
  }

  @available(macOS 13.0, *)
  private func describe(status: SMAppService.Status, error: String?) -> [String: Any] {
    let enabled = status == .enabled
    var detail: String
    switch status {
    case .enabled:
      detail = "Oturum açtığınızda Frek Remote başlar."
    case .requiresApproval:
      detail =
        "Kayıt yapıldı ama macOS onay bekliyor: Sistem Ayarları › Genel › Açılış Öğeleri "
        + "bölümünde Frek Remote'u açın."
    case .notRegistered:
      detail = "Açılışta başlatma kapalı."
    case .notFound:
      detail = "macOS uygulama paketini bulamadı; uygulamayı Applications klasöründen çalıştırın."
    @unknown default:
      detail = "macOS bilinmeyen bir açılış öğesi durumu bildirdi."
    }
    if let error { detail += " · istek başarısız: \(error)" }
    return ["available": true, "enabled": enabled, "detail": detail]
  }
}
