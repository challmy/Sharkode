import SwiftUI
import ApplicationServices

// Only these two privacy panes accept an application file. Audio and speech
// use the system's own permission prompts.
enum HostPermission: String {
    case screen = "ScreenCapture"
    case accessibility = "Accessibility"

    var granted: Bool {
        switch self {
        case .screen: CGPreflightScreenCaptureAccess()
        case .accessibility: AXIsProcessTrusted()
        }
    }

    @MainActor func request(openPane: Bool = true) {
        guard !granted else { return }
        switch self {
        case .screen: _ = CGRequestScreenCaptureAccess()
        case .accessibility:
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        if openPane {
            openSettings()
        } else if !granted {
            // Pilot also offers a system prompt. Follow its own “Open Settings”
            // action without opening another pane if the user dismisses it.
            PermissionGuide.follow(self)
        }
    }

    @MainActor func openSettings() {
        guard !granted,
              let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + rawValue),
              NSWorkspace.shared.open(pane) else { return }
        PermissionGuide.follow(self)
    }
}

// Window services use top-left coordinates relative to the primary screen.
// AppKit uses bottom-left coordinates, including on screens above or left of it.
enum PermissionPlacement {
    static func frame(window: CGRect, primaryTop: CGFloat, visibleFrames: [CGRect], size: CGSize) -> CGRect? {
        let target = CGRect(x: window.minX, y: primaryTop - window.maxY, width: window.width, height: window.height)
        func area(_ display: CGRect) -> CGFloat {
            let overlap = display.intersection(target)
            return overlap.width * overlap.height
        }
        guard let display = visibleFrames.max(by: { area($0) < area($1) }), area(display) > 0 else { return nil }
        let safe = display.insetBy(dx: 6, dy: 6)
        guard safe.width >= size.width, safe.height >= size.height else { return nil }
        let x = min(max(target.midX - size.width / 2, safe.minX), safe.maxX - size.width)
        let below = target.minY - size.height - 10
        let above = target.maxY + 10
        let y: CGFloat
        if target.minY - safe.minY >= size.height {
            y = max(below, safe.minY)
        } else if above + size.height <= safe.maxY {
            y = above
        } else {
            // Keep the bottom row of controls (+/−) free in a maximized pane.
            y = min(max(target.minY, safe.minY) + 52, safe.maxY - size.height)
        }
        return CGRect(origin: CGPoint(x: x.rounded(), y: y.rounded()), size: size)
    }
}

@MainActor enum PermissionGuide {
    private static var tracking: Task<Void, Never>?

    static func follow(_ permission: HostPermission) {
        tracking?.cancel()
        tracking = Task { @MainActor in
            let language = UserDefaults.standard.string(forKey: InterfaceLanguage.preference)
            let locale = Locale(identifier: language ?? InterfaceLanguage.simplified.rawValue)
            let panel = makePanel(permission, locale: locale) { tracking?.cancel() }
            defer { panel.orderOut(nil) }
            let start = ContinuousClock.now
            var attached = false
            var nextCheck = start
            while !Task.isCancelled, start.duration(to: .now) < .seconds(180) {
                if ContinuousClock.now >= nextCheck {
                    if permission.granted { return }
                    nextCheck = .now.advanced(by: .milliseconds(800))
                }
                if let app = NSWorkspace.shared.frontmostApplication,
                   app.bundleIdentifier == "com.apple.systempreferences",
                   let frame = settingsFrame(pid: app.processIdentifier, size: panel.frame.size) {
                    if frame != panel.frame { panel.setFrame(frame, display: true) }
                    if !panel.isVisible { panel.orderFrontRegardless() }
                    attached = true
                } else {
                    // Allow Settings to launch, but never follow the user into another app.
                    if attached || start.duration(to: .now) > .seconds(10) { return }
                }
                try? await Task.sleep(for: .milliseconds(160))
            }
        }
    }

    static func settingsFrame(pid: pid_t, size: CGSize) -> CGRect? {
        // No AX access, screen content or window titles needed during onboarding.
        let screens = NSScreen.screens
        guard let top = screens.first?.frame.maxY,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        for row in windows {
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  row[kCGWindowLayer as String] as? Int == 0,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width >= 500, rect.height >= 350 else { continue }
            return PermissionPlacement.frame(window: rect, primaryTop: top, visibleFrames: screens.map(\.visibleFrame), size: size)
        }
        return nil
    }

    static func makePanel(_ permission: HostPermission, locale: Locale, close: @escaping () -> Void) -> NSPanel {
        let url = Bundle.main.bundleURL
        let content = PermissionCard(url: url, icon: NSWorkspace.shared.icon(forFile: url.path),
                                     permission: permission, locale: locale, close: close)
        let view = NSHostingView(rootView: content)
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: view.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentView = view
        return panel
    }
}

private struct PermissionCard: View {
    let url: URL
    let icon: NSImage
    let permission: HostPermission
    let locale: Locale
    let close: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let title = url.deletingPathExtension().lastPathComponent
        let pane = locale.interfaceText(permission == .screen ? "屏幕录制" : "辅助功能")
        let hint = locale.interfaceText("拖入「%@」列表并打开开关", pane)
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(nsImage: icon).resizable().interpolation(.high).frame(width: 46, height: 46)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text(verbatim: hint).font(.system(size: 12)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(minWidth: 248, maxWidth: 310, alignment: .leading)
            .overlay { ApplicationDragArea(url: url, icon: icon) }
            .accessibilityElement(children: .combine)
            .help(url.path)
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                    .frame(width: 24, height: 24).background(.quaternary, in: Circle())
            }
            .buttonStyle(.plain).accessibilityLabel(locale.interfaceText("关闭"))
        }
        .padding(12)
        .background(.regularMaterial, in: shape)
        .overlay { shape.strokeBorder(.primary.opacity(0.10), lineWidth: 0.75) }
        .fixedSize()
    }
}

// A real file URL lets System Settings identify the exact running bundle even
// when multiple builds have the same name. Never offer a move or delete.
private struct ApplicationDragArea: NSViewRepresentable {
    let url: URL
    let icon: NSImage
    func makeNSView(context: Context) -> ApplicationDragView { ApplicationDragView(url: url, icon: icon) }
    func updateNSView(_ nsView: ApplicationDragView, context: Context) {}
}

final class ApplicationDragView: NSView, NSDraggingSource {
    let url: URL
    private let icon: NSImage
    private var down: CGPoint?

    init(url: URL, icon: NSImage) {
        self.url = url
        self.icon = icon
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func mouseDown(with event: NSEvent) { down = event.locationInWindow }
    override func mouseUp(with event: NSEvent) { down = nil }
    override func mouseDragged(with event: NSEvent) {
        let point = event.locationInWindow
        guard let down, hypot(point.x - down.x, point.y - down.y) >= 3 else { return }
        self.down = nil
        let item = draggingItem(at: convert(point, from: nil))
        beginDraggingSession(with: [item], event: event, source: self)
    }
    func draggingItem(at center: CGPoint) -> NSDraggingItem {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(CGRect(x: center.x - 23, y: center.y - 23, width: 46, height: 46), contents: icon)
        return item
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        [.copy, .link, .generic]
    }
}
