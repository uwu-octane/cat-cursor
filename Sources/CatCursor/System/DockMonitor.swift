import AppKit
import ApplicationServices
import CatCursorCore

/// Asynchronous macOS Dock geometry monitor that resolves exact per-icon rects via Accessibility
/// when trusted, with a graceful `NSScreen` + `com.apple.dock` fallback when Accessibility is off.
/// Runs strictly off the main thread and only polls while `.cornerRest` mode is active.
@MainActor
public final class DockMonitor {
    public var onEnvironmentUpdate: ((CornerEnvironment) -> Void)?
    public private(set) var latestEnvironment: CornerEnvironment

    private let probeQueue = DispatchQueue(label: "com.catcursor.dock-monitor", qos: .utility)
    private let worker = AXDockWorker()

    private var isActive = false
    private var refreshTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var probeGeneration: UInt64 = 0

    public init() {
        let screens = Self.captureScreenSnapshots()
        let fallback = screens.first ?? ScreenSnapshot(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 70, width: 1440, height: 805)
        )
        self.latestEnvironment = CornerEnvironment(
            screenVisibleFrame: fallback.visibleFrame,
            screenFrame: fallback.frame,
            dockOrientation: .bottom,
            dockRect: nil,
            dockIcons: []
        )
    }

    public func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if active {
            installObserversIfNeeded()
            startPollingTimer()
            refreshNow()
        } else {
            stopPollingTimer()
            removeObservers()
            probeGeneration &+= 1
        }
    }

    public func stop() {
        setActive(false)
    }

    public func refreshNow() {
        let screens = Self.captureScreenSnapshots()
        let primaryHeight = screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height
        let dockPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
        let runningRegularCount = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.count
        let trusted = AXIsProcessTrusted()
        let generation = probeGeneration

        let context = DockProbeContext(
            screens: screens,
            primaryScreenHeight: primaryHeight,
            dockPID: dockPID,
            runningRegularAppCount: runningRegularCount,
            isAccessibilityTrusted: trusted
        )

        let worker = self.worker
        probeQueue.async { [weak self] in
            let env = worker.probe(context: context)
            Task { @MainActor [weak self] in
                guard let self, self.probeGeneration == generation else { return }
                if env != self.latestEnvironment {
                    self.latestEnvironment = env
                    self.onEnvironmentUpdate?(env)
                }
            }
        }
    }

    // MARK: - Polling & System Observers

    private func startPollingTimer() {
        stopPollingTimer()
        let timer = Timer(timeInterval: 2.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.refreshNow()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    private func stopPollingTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    private func installObserversIfNeeded() {
        guard observers.isEmpty else { return }
        let screenObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
        let launchObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
        let termObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
        observers = [screenObs, launchObs, termObs]
    }

    private func removeObservers() {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        observers.removeAll(keepingCapacity: true)
    }

    private static func captureScreenSnapshots() -> [ScreenSnapshot] {
        NSScreen.screens.map { ScreenSnapshot(frame: $0.frame, visibleFrame: $0.visibleFrame) }
    }
}

// MARK: - Background Worker

private struct ScreenSnapshot: Sendable {
    let frame: CGRect
    let visibleFrame: CGRect
}

private struct DockProbeContext: Sendable {
    let screens: [ScreenSnapshot]
    let primaryScreenHeight: CGFloat
    let dockPID: pid_t?
    let runningRegularAppCount: Int
    let isAccessibilityTrusted: Bool
}

/// Accessed strictly on `DockMonitor.probeQueue`.
private final class AXDockWorker: @unchecked Sendable {
    private static let messagingTimeoutSeconds: Float = 0.15

    func probe(context: DockProbeContext) -> CornerEnvironment {
        let fallbackScreen = context.screens.first ?? ScreenSnapshot(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 70, width: 1440, height: 805)
        )

        // 1. Primary path: exact per-icon rects from com.apple.dock AXList when Accessibility is trusted
        if context.isAccessibilityTrusted, let pid = context.dockPID {
            if let axEnv = probeAXDock(pid: pid, context: context) {
                return axEnv
            }
        }

        // 2. Fallback path: visible Dock strip inset + com.apple.dock layout defaults
        let dockDefaults = UserDefaults(suiteName: "com.apple.dock")
        let prefOrientation = parseOrientation(dockDefaults?.string(forKey: "orientation"))
        let tileSize = CGFloat(dockDefaults?.double(forKey: "tilesize") ?? 52.0)
        let persistentApps = (dockDefaults?.array(forKey: "persistent-apps") as? [[String: Any]])?.count ?? 0
        let persistentOthers = (dockDefaults?.array(forKey: "persistent-others") as? [[String: Any]])?.count ?? 0
        let showRecents = dockDefaults?.object(forKey: "show-recents") as? Bool ?? true
        let recentApps = showRecents ? ((dockDefaults?.array(forKey: "recent-apps") as? [[String: Any]])?.count ?? 0) : 0
        let estimatedCount = max(
            4,
            1 /* Finder */ + persistentApps + persistentOthers + 1 /* Trash */ + recentApps + max(0, context.runningRegularAppCount - persistentApps / 2)
        )

        // Check every display for an actual visible Dock inset (works across multi-display setups)
        for screen in context.screens {
            let detected = detectInsetOrientation(screen: screen, preferred: prefOrientation)
            if let orient = detected,
               let estimated = CornerPlayGeometry.buildEstimatedDockLayout(
                   screenFrame: screen.frame,
                   visibleFrame: screen.visibleFrame,
                   orientation: orient,
                   tileSize: tileSize,
                   iconCount: estimatedCount
               ) {
                return CornerEnvironment(
                    screenVisibleFrame: screen.visibleFrame,
                    screenFrame: screen.frame,
                    dockOrientation: orient,
                    dockRect: estimated.dockRect,
                    dockIcons: estimated.icons
                )
            }
        }

        // Dock appears auto-hidden or no visible Dock strip found -> still expose screenVisibleFrame for corner rest
        return CornerEnvironment(
            screenVisibleFrame: fallbackScreen.visibleFrame,
            screenFrame: fallbackScreen.frame,
            dockOrientation: prefOrientation,
            dockRect: nil,
            dockIcons: []
        )
    }

    private func probeAXDock(pid: pid_t, context: DockProbeContext) -> CornerEnvironment? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, Self.messagingTimeoutSeconds)

        guard let topChildren = copyAXElementArray(appEl, kAXChildrenAttribute as String) else {
            return nil
        }

        var dockList: AXUIElement?
        for child in topChildren {
            AXUIElementSetMessagingTimeout(child, Self.messagingTimeoutSeconds)
            if copyString(child, kAXRoleAttribute as String) == (kAXListRole as String) {
                dockList = child
                break
            }
        }
        guard let list = dockList,
              let items = copyAXElementArray(list, kAXChildrenAttribute as String) else {
            return nil
        }

        var targets: [DockIconTarget] = []
        targets.reserveCapacity(items.count)

        for (idx, item) in items.enumerated() {
            AXUIElementSetMessagingTimeout(item, Self.messagingTimeoutSeconds)
            let subrole = copyString(item, kAXSubroleAttribute as String) ?? ""
            if subrole == "AXSeparatorDockItem" || subrole == "AXProcessSwitcherList" {
                continue
            }
            guard let axRect = readElementFrame(item),
                  axRect.width >= 16.0, axRect.height >= 16.0 else {
                continue
            }
            let cocoaRect = TypingAvoidanceGeometry.axRectToCocoa(
                axRect,
                primaryScreenHeight: context.primaryScreenHeight
            )
            // Keep only icons visibly on-screen (automatically filters out auto-hidden Dock icons parked off-screen)
            let isOnAnyScreen = context.screens.contains { screen in
                let inter = screen.frame.intersection(cocoaRect)
                return !inter.isNull && inter.width >= 12.0 && inter.height >= 12.0
            }
            guard isOnAnyScreen else { continue }

            let title = copyString(item, kAXTitleAttribute as String) ?? "App \(idx + 1)"
            targets.append(DockIconTarget(id: "ax-\(idx)-\(title)", title: title, frame: cocoaRect))
        }

        guard !targets.isEmpty else { return nil }

        // Compute union rect & locate the display hosting the Dock
        var unionRect = targets[0].frame
        for t in targets.dropFirst() {
            unionRect = unionRect.union(t.frame)
        }
        let centerPt = CGPoint(x: unionRect.midX, y: unionRect.midY)
        let hostScreen = context.screens.first(where: { $0.frame.contains(centerPt) })
            ?? context.screens.min(by: { a, b in
                hypot(Double(a.frame.midX - centerPt.x), Double(a.frame.midY - centerPt.y))
                    < hypot(Double(b.frame.midX - centerPt.x), Double(b.frame.midY - centerPt.y))
            })
            ?? ScreenSnapshot(
                frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                visibleFrame: CGRect(x: 0, y: 70, width: 1440, height: 805)
            )

        let orientation: DockOrientation
        if unionRect.width >= unionRect.height {
            orientation = .bottom
        } else if unionRect.midX < hostScreen.frame.midX {
            orientation = .left
        } else {
            orientation = .right
        }

        let orderedTargets: [DockIconTarget]
        switch orientation {
        case .bottom:
            orderedTargets = targets.sorted { $0.frame.midX < $1.frame.midX }
        case .left, .right:
            orderedTargets = targets.sorted { $0.frame.midY > $1.frame.midY }
        }

        return CornerEnvironment(
            screenVisibleFrame: hostScreen.visibleFrame,
            screenFrame: hostScreen.frame,
            dockOrientation: orientation,
            dockRect: unionRect.insetBy(dx: -8.0, dy: -6.0),
            dockIcons: orderedTargets
        )
    }

    private func parseOrientation(_ raw: String?) -> DockOrientation {
        switch raw?.lowercased() {
        case "left": return .left
        case "right": return .right
        default: return .bottom
        }
    }

    private func detectInsetOrientation(screen: ScreenSnapshot, preferred: DockOrientation) -> DockOrientation? {
        let bottomInset = screen.visibleFrame.minY - screen.frame.minY
        let leftInset = screen.visibleFrame.minX - screen.frame.minX
        let rightInset = screen.frame.maxX - screen.visibleFrame.maxX

        switch preferred {
        case .bottom where bottomInset >= 24.0: return .bottom
        case .left where leftInset >= 24.0: return .left
        case .right where rightInset >= 24.0: return .right
        default: break
        }
        if bottomInset >= 24.0 { return .bottom }
        if leftInset >= 24.0 { return .left }
        if rightInset >= 24.0 { return .right }
        return nil
    }

    // MARK: - Low-Level Safe AX Helpers

    private func copyAttribute(_ element: AXUIElement, _ attr: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
        guard err == .success else { return nil }
        return value
    }

    private func copyAXElementArray(_ element: AXUIElement, _ attr: String) -> [AXUIElement]? {
        copyAttribute(element, attr) as? [AXUIElement]
    }

    private func copyAXValue(_ element: AXUIElement, _ attr: String) -> AXValue? {
        guard let ref = copyAttribute(element, attr),
              CFGetTypeID(ref) == AXValueGetTypeID() else {
            return nil
        }
        return (ref as! AXValue)
    }

    private func copyString(_ element: AXUIElement, _ attr: String) -> String? {
        copyAttribute(element, attr) as? String
    }

    private func readElementFrame(_ element: AXUIElement) -> CGRect? {
        guard let posVal = copyAXValue(element, kAXPositionAttribute as String),
              let sizeVal = copyAXValue(element, kAXSizeAttribute as String),
              AXValueGetType(posVal) == .cgPoint,
              AXValueGetType(sizeVal) == .cgSize else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal, .cgPoint, &pt),
              AXValueGetValue(sizeVal, .cgSize, &sz),
              pt.x.isFinite, pt.y.isFinite,
              sz.width.isFinite, sz.height.isFinite else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }
}
