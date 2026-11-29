import AppKit
import Combine
import SwiftUI

// MARK: - C Entrypoints from tray.mm / settings_bridge.mm

@_cdecl("vibepollo_macos_toggle_menubar_popover")
public func vibepollo_macos_toggle_menubar_popover(_ statusButtonPtr: UnsafeMutableRawPointer?) {
  guard Thread.isMainThread, let statusButtonPtr else { return }
  let button = Unmanaged<NSStatusBarButton>.fromOpaque(statusButtonPtr).takeUnretainedValue()
  MainActor.assumeIsolated {
    MenuBarPopoverManager.shared.toggle(relativeTo: button)
  }
}

@_cdecl("vibepollo_macos_close_menubar_popover")
public func vibepollo_macos_close_menubar_popover() {
  if Thread.isMainThread {
    MainActor.assumeIsolated {
      MenuBarPopoverManager.shared.close()
    }
    return
  }
  DispatchQueue.main.async {
    MainActor.assumeIsolated {
      MenuBarPopoverManager.shared.close()
    }
  }
}

// MARK: - Lightweight Popover Snapshot (Zero JSON Overhead, Rounded Tenths Prevent Redundant Redraws)

struct MenuBarPopoverSnapshot: Equatable {
  var locale: String = "ko"
  var appRunning: Bool = false
  var streaming: Bool = false

  // Streaming state
  var deviceName: String = ""
  var width: Int = 0
  var height: Int = 0
  var liveFpsTenths: Int = 0
  var liveBitrateTenthsMbps: Int = 0
  var encodeMsTenths: Int = 0
  var codec: String = ""
  var bitDepth: Int = 8
  var yuv444: Bool = false
  var hdr: Bool = false
  var directUsb: Bool = false
  var pipelineActive: Bool = false
  var zeroCopy: Bool = false
  var captureFormat: String = ""
  var encoderFormat: String = ""

  // Idle state
  var hostName: String = ""
  var pairedCount: Int = 0
  var backend: String = "videotoolbox"
  var hevc10BitHdr: Bool = false
  var hevc8Bit: Bool = false
  var hevc444: Bool = false

  static let empty = MenuBarPopoverSnapshot()

  init() {}

  init(dictionary dict: [String: Any]) {
    self.locale = (dict["locale"] as? String) ?? "ko"
    self.appRunning = (dict["appRunning"] as? NSNumber)?.boolValue ?? false
    self.streaming = (dict["streaming"] as? NSNumber)?.boolValue ?? false

    if self.streaming {
      self.deviceName = (dict["deviceName"] as? String) ?? "Client"
      self.width = (dict["width"] as? NSNumber)?.intValue ?? 0
      self.height = (dict["height"] as? NSNumber)?.intValue ?? 0
      self.liveFpsTenths = (dict["liveFpsTenths"] as? NSNumber)?.intValue ?? 0
      self.liveBitrateTenthsMbps = (dict["liveBitrateTenthsMbps"] as? NSNumber)?.intValue ?? 0
      self.encodeMsTenths = (dict["encodeMsTenths"] as? NSNumber)?.intValue ?? 0
      self.codec = (dict["codec"] as? String) ?? ""
      self.bitDepth = (dict["bitDepth"] as? NSNumber)?.intValue ?? 8
      self.yuv444 = (dict["yuv444"] as? NSNumber)?.boolValue ?? false
      self.hdr = (dict["hdr"] as? NSNumber)?.boolValue ?? false
      self.directUsb = (dict["directUsb"] as? NSNumber)?.boolValue ?? false
      self.pipelineActive = (dict["pipelineActive"] as? NSNumber)?.boolValue ?? false
      self.zeroCopy = (dict["zeroCopy"] as? NSNumber)?.boolValue ?? false
      self.captureFormat = (dict["captureFormat"] as? String) ?? ""
      self.encoderFormat = (dict["encoderFormat"] as? String) ?? ""
    } else {
      self.hostName = (dict["hostName"] as? String) ?? ""
      self.pairedCount = (dict["pairedCount"] as? NSNumber)?.intValue ?? 0
      self.backend = (dict["backend"] as? String) ?? "videotoolbox"
      self.hevc10BitHdr = (dict["hevc10BitHdr"] as? NSNumber)?.boolValue ?? false
      self.hevc8Bit = (dict["hevc8Bit"] as? NSNumber)?.boolValue ?? false
      self.hevc444 = (dict["hevc444"] as? NSNumber)?.boolValue ?? false
    }
  }
}

// MARK: - Visible-Only Adaptive Store (0 Hz Closed · 1.5s Idle · 4 Hz Streaming)

@MainActor
final class MenuBarPopoverStore: ObservableObject {
  @Published var snapshot: MenuBarPopoverSnapshot = .empty
  @Published var isExpanded: Bool = false

  var onSnapshotChanged: (() -> Void)?

  private var pollTimer: Timer?
  private var currentInterval: TimeInterval = 0
  private var active = false

  private static let streamingPollInterval: TimeInterval = 0.25
  private static let idlePollInterval: TimeInterval = 1.5

  var l10n: L10n {
    let locale = HostStore.shared.settings.locale.isEmpty
      ? snapshot.locale
      : HostStore.shared.settings.locale
    return L10n(locale: locale)
  }

  func start() {
    active = true
    refresh()
    rescheduleTimerIfNeeded()
  }

  func stop() {
    active = false
    pollTimer?.invalidate()
    pollTimer = nil
    currentInterval = 0
  }

  func refresh() {
    let dict = VibepolloHostBridge.shared().fetchMenuBarPopoverSnapshot()
    let next = MenuBarPopoverSnapshot(dictionary: dict)
    if snapshot != next {
      snapshot = next
      onSnapshotChanged?()
    }
    if active {
      rescheduleTimerIfNeeded()
    }
  }

  private func rescheduleTimerIfNeeded() {
    let targetInterval = snapshot.streaming ? Self.streamingPollInterval : Self.idlePollInterval
    guard pollTimer == nil || currentInterval != targetInterval else { return }
    pollTimer?.invalidate()
    currentInterval = targetInterval
    let timer = Timer(timeInterval: targetInterval, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.refresh()
      }
    }
    timer.tolerance = snapshot.streaming ? 0.03 : 0.25
    RunLoop.main.add(timer, forMode: .common)
    pollTimer = timer
  }
}

// MARK: - Native AppKit NSMenu Manager (Swallows Outside Clicks, Zero Jitter)

@MainActor
final class MenuBarPopoverManager: NSObject, NSMenuDelegate {
  static let shared = MenuBarPopoverManager()

  private static let menuWidth: CGFloat = 252

  let store = MenuBarPopoverStore()
  private var menu: NSMenu?
  private var headerHostingView: NSHostingView<MenuBarMinimalPopoverView>?

  // Expandable native menu items (toggled via isHidden below the disclosure chevron)
  private var topSeparatorItem: NSMenuItem?
  private var pairItem: NSMenuItem?
  private var settingsItem: NSMenuItem?
  private var stopAppItem: NSMenuItem?
  private var bottomSeparatorItem: NSMenuItem?
  private var restartItem: NSMenuItem?
  private var quitItem: NSMenuItem?

  private weak var activeAnchorButton: NSStatusBarButton?
  private var menuOpen = false

  override private init() {
    super.init()
    store.onSnapshotChanged = { [weak self] in
      self?.syncDynamicMenuState()
    }
  }

  var isShown: Bool {
    menuOpen
  }

  func toggle(relativeTo button: NSStatusBarButton) {
    if VibepolloHostBridge.shared().isLoginWindowSession() {
      return
    }
    if menuOpen {
      close()
      return
    }
    show(relativeTo: button)
  }

  func show(relativeTo button: NSStatusBarButton) {
    ensureMenu()
    guard let menu else { return }

    activeAnchorButton = button
    store.isExpanded = false
    store.start()
    syncDynamicMenuState()

    menuOpen = true
    button.highlight(true)
    menu.popUp(
      positioning: nil,
      at: NSPoint(x: 0, y: button.bounds.height + 6),
      in: button
    )
    finishMenuSession()
  }

  func close() {
    menu?.cancelTracking()
  }

  func menuDidClose(_ menu: NSMenu) {
    finishMenuSession()
  }

  private func finishMenuSession() {
    guard menuOpen || activeAnchorButton != nil else { return }
    menuOpen = false
    activeAnchorButton?.highlight(false)
    activeAnchorButton = nil
    store.stop()
    // Keep current expanded items intact while macOS finishes fading out the closing NSMenu;
    // show(relativeTo:) resets to collapsed cleanly before the next open.
  }

  private func toggleExpanded() {
    let nextExpanded = !store.isExpanded
    withAnimation(.easeInOut(duration: 0.16)) {
      store.isExpanded = nextExpanded
    }
    syncExpandableItemsVisibility()
  }

  private func ensureMenu() {
    if menu != nil {
      return
    }

    let builtMenu = NSMenu()
    builtMenu.autoenablesItems = false
    builtMenu.minimumWidth = Self.menuWidth
    builtMenu.delegate = self

    let rootView = MenuBarMinimalPopoverView(
      store: store,
      onToggleExpanded: { [weak self] in
        self?.toggleExpanded()
      }
    )
    let hosting = NSHostingView(rootView: rootView)
    hosting.frame = NSRect(x: 0, y: 0, width: Self.menuWidth, height: 150)

    let topItem = NSMenuItem()
    topItem.view = hosting
    builtMenu.addItem(topItem)

    let sep1 = NSMenuItem.separator()
    let pair = makeActionItem(
      title: "",
      symbol: "key.horizontal",
      keyEquivalent: "",
      action: #selector(pairDeviceAction(_:))
    )
    let settings = makeActionItem(
      title: "",
      symbol: "gearshape",
      keyEquivalent: ",",
      action: #selector(openSettingsAction(_:))
    )
    let stopApp = makeActionItem(
      title: "",
      symbol: "stop.circle",
      keyEquivalent: "",
      action: #selector(stopRunningAppAction(_:))
    )
    let sep2 = NSMenuItem.separator()
    let restart = makeActionItem(
      title: "",
      symbol: "arrow.clockwise",
      keyEquivalent: "",
      action: #selector(restartHostAction(_:))
    )
    let quit = makeActionItem(
      title: "",
      symbol: "power",
      keyEquivalent: "q",
      action: #selector(quitHostAction(_:))
    )

    for item in [sep1, pair, settings, stopApp, sep2, restart, quit] {
      item.isHidden = true
      builtMenu.addItem(item)
    }

    self.menu = builtMenu
    self.headerHostingView = hosting
    self.topSeparatorItem = sep1
    self.pairItem = pair
    self.settingsItem = settings
    self.stopAppItem = stopApp
    self.bottomSeparatorItem = sep2
    self.restartItem = restart
    self.quitItem = quit

    syncDynamicMenuState()
  }

  private func makeActionItem(
    title: String,
    symbol: String,
    keyEquivalent: String,
    action: Selector
  ) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
    item.target = self
    item.isEnabled = true
    if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
      let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
      item.image = img.withSymbolConfiguration(config) ?? img
    }
    return item
  }

  private func syncDynamicMenuState() {
    let l10n = store.l10n
    pairItem?.title = l10n.pick("기기 페어링 (PIN)...", "Pair Device (PIN)...")
    settingsItem?.title = l10n.pick("설정...", "Settings...")
    stopAppItem?.title = l10n.pick("원격 세션 종료", "End Remote Session")
    restartItem?.title = l10n.pick("Vibepollo 재시작", "Restart Vibepollo")
    quitItem?.title = l10n.pick("Vibepollo 종료", "Quit Vibepollo")
    syncExpandableItemsVisibility()
    syncHeaderViewSize()
  }

  private func syncExpandableItemsVisibility() {
    let expanded = store.isExpanded
    topSeparatorItem?.isHidden = !expanded
    pairItem?.isHidden = !expanded
    settingsItem?.isHidden = !expanded
    stopAppItem?.isHidden = !expanded || !store.snapshot.appRunning
    bottomSeparatorItem?.isHidden = !expanded
    restartItem?.isHidden = !expanded
    quitItem?.isHidden = !expanded
  }

  private func syncHeaderViewSize() {
    guard let hosting = headerHostingView else { return }
    hosting.frame.size.width = Self.menuWidth
    hosting.layoutSubtreeIfNeeded()
    let targetHeight = max(ceil(hosting.fittingSize.height), 120)
    if abs(hosting.frame.size.height - targetHeight) > 0.5
      || abs(hosting.frame.size.width - Self.menuWidth) > 0.5
    {
      hosting.frame = NSRect(x: 0, y: 0, width: Self.menuWidth, height: targetHeight)
    }
  }

  // MARK: - Native Menu Actions

  @objc private func pairDeviceAction(_ sender: Any?) {
    DispatchQueue.main.async {
      SettingsWindowManager.shared.openWindow(route: "/pin")
    }
  }

  @objc private func openSettingsAction(_ sender: Any?) {
    DispatchQueue.main.async {
      SettingsWindowManager.shared.openWindow(route: nil)
    }
  }

  @objc private func stopRunningAppAction(_ sender: Any?) {
    VibepolloHostBridge.shared().terminateRunningApp()
    store.refresh()
  }

  @objc private func restartHostAction(_ sender: Any?) {
    VibepolloHostBridge.shared().restartHost()
  }

  @objc private func quitHostAction(_ sender: Any?) {
    VibepolloHostBridge.shared().quitHost()
  }
}

// MARK: - Minimalist Monochrome Row (RunCat Neo Anatomy)

private struct MinimalMetricRow: View {
  let symbol: String
  let summary: String
  let details: [String]

  var body: some View {
    HStack(alignment: .center, spacing: 14) {
      Image(systemName: symbol)
        .font(.system(size: 19, weight: .regular))
        .foregroundStyle(.primary)
        .frame(width: 24, height: 24, alignment: .center)

      VStack(alignment: .leading, spacing: 2) {
        Text(summary)
          .font(.system(size: 12.5, weight: .medium))
          .monospacedDigit()
          .foregroundStyle(.primary)
          .lineLimit(1)

        VStack(alignment: .leading, spacing: 1.5) {
          ForEach(Array(details.enumerated()), id: \.offset) { _, line in
            Text(line)
              .font(.system(size: 11))
              .monospacedDigit()
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
        .padding(.leading, 8)
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 4)
  }
}

// MARK: - Disclosure Bar (BetterDisplay Style)

private struct PopoverDisclosureBar: View {
  let isExpanded: Bool
  let accessibilityLabel: String
  let onToggle: () -> Void

  @ViewState private var hovered = false

  var body: some View {
    Button(action: onToggle) {
      Image(systemName: "chevron.down")
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(hovered ? .primary : .secondary)
        .rotationEffect(.degrees(isExpanded ? 180 : 0))
        .frame(maxWidth: .infinity)
        .frame(height: 20)
        .background(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(hovered ? Color.primary.opacity(0.07) : Color.clear)
        )
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(accessibilityLabel)
    .onHover { isHovering in
      hovered = isHovering
    }
  }
}

// MARK: - Main Minimalist Menu Header View (Streaming & Encoder + Disclosure Toggle)

struct MenuBarMinimalPopoverView: View {
  @ObservedObject var store: MenuBarPopoverStore
  let onToggleExpanded: () -> Void

  private var l10n: L10n { store.l10n }
  private var snap: MenuBarPopoverSnapshot { store.snapshot }

  var body: some View {
    VStack(spacing: 6) {
      headerRow

      VStack(alignment: .leading, spacing: 9) {
        streamRow
        Divider()
        encoderRow
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(10)
      .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

      PopoverDisclosureBar(
        isExpanded: store.isExpanded,
        accessibilityLabel: store.isExpanded
          ? l10n.pick("메뉴 접기", "Collapse Menu")
          : l10n.pick("메뉴 펼치기", "Expand Menu"),
        onToggle: onToggleExpanded
      )
    }
    .padding(.horizontal, 10)
    .padding(.top, 6)
    .padding(.bottom, 2)
    .frame(width: 252, alignment: .top)
  }

  // MARK: Header

  private var headerRow: some View {
    HStack {
      Text("Vibepollo")
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.leading, 4)

      Spacer()
    }
  }

  // MARK: 2 Essential Rows (Stream + Encoder)

  private var streamRow: some View {
    if snap.streaming {
      let liveFps = Double(snap.liveFpsTenths) / 10.0
      let liveMbps = Double(snap.liveBitrateTenthsMbps) / 10.0
      let encMs = Double(snap.encodeMsTenths) / 10.0
      let secondLine: String = {
        let res = String(format: "%d×%d", snap.width, snap.height)
        var parts = [res]
        if snap.encodeMsTenths > 0 {
          parts.append(String(format: "%.1f ms", encMs))
        }
        if snap.directUsb {
          parts.append("USB")
        }
        return parts.joined(separator: " · ")
      }()
      return MinimalMetricRow(
        symbol: "airplayvideo",
        summary: l10n.pick(
          String(format: "스트리밍: %.1f fps", liveFps),
          String(format: "Stream: %.1f fps", liveFps)
        ),
        details: [
          String(format: "%@ · %.1f Mbps", snap.deviceName, liveMbps),
          secondLine,
        ]
      )
    } else {
      let host = snap.hostName.isEmpty ? "Mac" : snap.hostName
      let detail = snap.pairedCount > 0
        ? l10n.pick("\(host) · 기기 \(snap.pairedCount)대", "\(host) · \(snap.pairedCount) paired")
        : host
      return MinimalMetricRow(
        symbol: "airplayvideo",
        summary: l10n.pick("대기 중", "Ready"),
        details: [detail]
      )
    }
  }

  private var encoderRow: some View {
    if snap.streaming {
      let summary = l10n.pick(
        "인코더: \(snap.codec) \(snap.bitDepth)-bit",
        "Encoder: \(snap.codec) \(snap.bitDepth)-bit"
      )
      var tags: [String] = []
      if snap.pipelineActive {
        tags.append(snap.zeroCopy ? "Zero-Copy" : "\(snap.captureFormat)→\(snap.encoderFormat)")
      }
      tags.append(snap.yuv444 ? "4:4:4" : "4:2:0")
      if snap.hdr {
        tags.append("HDR")
      }
      return MinimalMetricRow(
        symbol: "film",
        summary: summary,
        details: [tags.joined(separator: " · ")]
      )
    } else {
      let backend = snap.backend == "videotoolbox"
        ? "VideoToolbox"
        : (snap.backend == "software" ? l10n.pick("소프트웨어", "Software") : snap.backend)
      var codecs: [String] = []
      if snap.hevc10BitHdr {
        codecs.append("HEVC 10-bit")
      } else if snap.hevc8Bit {
        codecs.append("HEVC")
      }
      if snap.hevc444 {
        codecs.append("4:4:4")
      }
      if codecs.isEmpty {
        codecs.append("H.264")
      }
      return MinimalMetricRow(
        symbol: "film",
        summary: l10n.pick("인코더: \(backend)", "Encoder: \(backend)"),
        details: [codecs.joined(separator: " · ")]
      )
    }
  }
}
