import Foundation
import CoreGraphics

/// Dock edge position on the active macOS display.
public enum DockOrientation: String, Codable, Sendable {
    case bottom
    case left
    case right
}

/// Screen-space bounding rect of a single macOS Dock item (in Cocoa coordinates: origin bottom-left, +Y up).
public struct DockIconTarget: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let frame: CGRect

    public init(id: String, title: String, frame: CGRect) {
        self.id = id
        self.title = title
        self.frame = frame.standardized
    }
}

/// Desktop & Dock geometry snapshot supplied to `CatStateMachine` for `.cornerRest` Dock play.
public struct CornerEnvironment: Equatable, Sendable {
    public let screenVisibleFrame: CGRect
    public let screenFrame: CGRect
    public let dockOrientation: DockOrientation
    public let dockRect: CGRect?
    public let dockIcons: [DockIconTarget]

    public var isDockVisible: Bool {
        dockRect != nil && !dockIcons.isEmpty
    }

    public init(
        screenVisibleFrame: CGRect,
        screenFrame: CGRect? = nil,
        dockOrientation: DockOrientation = .bottom,
        dockRect: CGRect? = nil,
        dockIcons: [DockIconTarget] = []
    ) {
        let vis = screenVisibleFrame.standardized
        self.screenVisibleFrame = vis
        self.screenFrame = (screenFrame ?? vis).standardized
        self.dockOrientation = dockOrientation
        self.dockRect = dockRect?.standardized
        self.dockIcons = dockIcons
    }
}

/// Active autonomous play episode while the cat is in `.cornerRest` mode.
public enum CornerActivityKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case resting
    case dockHopping

    public var id: String { rawValue }
}

// MARK: - Pure Dock Geometry & Sequence Planning

public enum CornerPlayGeometry {
    /// Computes the cat's body-center coordinate so its standing paws (`y = position.y - ppu * 0.56`)
    /// land squarely on the top edge of `icon` while keeping the cat safely inside `screenFrame`.
    public static func dockIconPerchCenter(
        for icon: DockIconTarget,
        orientation: DockOrientation,
        screenFrame: CGRect,
        pixelsPerUnit: Double
    ) -> CGPoint {
        let ppu = max(16.0, pixelsPerUnit)
        let pawAnchorOffset = CGFloat(ppu * CatProjection.renderAnchorYFactor)
        // Seat paws ~3pt onto the icon's upper bevel so the cat visually rests ON the app icon.
        let seatOverlap: CGFloat = min(4.0, max(1.5, icon.frame.height * 0.06))

        let rawX: CGFloat
        let rawY: CGFloat
        switch orientation {
        case .bottom:
            rawX = icon.frame.midX
            rawY = (icon.frame.maxY - seatOverlap) + pawAnchorOffset
        case .left:
            rawX = max(icon.frame.midX + 4.0, screenFrame.minX + CGFloat(ppu * 0.68))
            rawY = (icon.frame.maxY - seatOverlap) + pawAnchorOffset
        case .right:
            rawX = min(icon.frame.midX - 4.0, screenFrame.maxX - CGFloat(ppu * 0.68))
            rawY = (icon.frame.maxY - seatOverlap) + pawAnchorOffset
        }

        let minX = screenFrame.minX + CGFloat(ppu * 0.62)
        let maxX = screenFrame.maxX - CGFloat(ppu * 0.62)
        let minY = screenFrame.minY + pawAnchorOffset
        let maxY = screenFrame.maxY - CGFloat(ppu * 1.10)

        let clampedX = minX <= maxX ? min(max(rawX, minX), maxX) : screenFrame.midX
        let clampedY = minY <= maxY ? min(max(rawY, minY), maxY) : screenFrame.midY
        return CGPoint(x: clampedX.rounded(), y: clampedY.rounded())
    }

    /// Computes a grounded takeoff spot inside `visibleFrame` near the target Dock icon so the cat
    /// trots up to the Dock edge, aims cleanly, and leaps onto the icon.
    public static func dockLaunchPosition(
        toward icon: DockIconTarget,
        orientation: DockOrientation,
        visibleFrame: CGRect,
        from currentPosition: CGPoint,
        pixelsPerUnit: Double
    ) -> CGPoint {
        let safe = TypingAvoidanceGeometry.safeScreenBounds(in: visibleFrame, pixelsPerUnit: pixelsPerUnit)
        let rawX: CGFloat
        let rawY: CGFloat

        switch orientation {
        case .bottom:
            let sideSign: CGFloat = currentPosition.x >= icon.frame.midX ? 1.0 : -1.0
            rawX = icon.frame.midX + sideSign * min(85.0, max(42.0, icon.frame.width * 1.15))
            rawY = safe.minY + 10.0
        case .left:
            rawX = safe.minX + 14.0
            rawY = icon.frame.midY
        case .right:
            rawX = safe.maxX - 14.0
            rawY = icon.frame.midY
        }

        let clampedX = min(max(rawX, safe.minX), safe.maxX)
        let clampedY = min(max(rawY, safe.minY), safe.maxY)
        return CGPoint(x: clampedX.rounded(), y: clampedY.rounded())
    }

    /// Returns `true` when the user's pointer enters the Dock zone so the cat politely yields space.
    public static func isPointerOverDock(
        _ pointer: CGPoint,
        dockRect: CGRect?,
        margin: CGFloat = 22.0
    ) -> Bool {
        guard let dockRect else { return false }
        return dockRect.insetBy(dx: -margin, dy: -margin).contains(pointer)
    }

    /// Fallback estimated Dock icon rects when Accessibility permission is not yet granted.
    /// Returns `nil` when the Dock appears hidden/auto-hidden (`visibleFrame` has no Dock inset).
    public static func buildEstimatedDockLayout(
        screenFrame: CGRect,
        visibleFrame: CGRect,
        orientation: DockOrientation,
        tileSize rawTileSize: CGFloat,
        iconCount rawIconCount: Int
    ) -> (dockRect: CGRect, icons: [DockIconTarget])? {
        let screen = screenFrame.standardized
        let visible = visibleFrame.standardized
        let count = max(3, min(28, rawIconCount))
        let baseTile = min(max(rawTileSize, 28.0), 86.0)
        let gap: CGFloat = 6.0

        switch orientation {
        case .bottom:
            let inset = visible.minY - screen.minY
            guard inset >= 24.0 else { return nil }
            let maxAvailWidth = max(120.0, screen.width - 48.0)
            let tile = min(baseTile, max(24.0, inset - 14.0), (maxAvailWidth - CGFloat(count - 1) * gap) / CGFloat(count))
            let totalWidth = CGFloat(count) * tile + CGFloat(count - 1) * gap
            let startX = screen.midX - totalWidth * 0.5
            let iconY = screen.minY + max(6.0, (inset - tile) * 0.42)
            let dockRect = CGRect(
                x: max(screen.minX, startX - 14.0),
                y: screen.minY,
                width: min(screen.width, totalWidth + 28.0),
                height: inset
            )
            let icons = (0..<count).map { idx in
                let rect = CGRect(x: startX + CGFloat(idx) * (tile + gap), y: iconY, width: tile, height: tile)
                return DockIconTarget(id: "est-bottom-\(idx)", title: "App \(idx + 1)", frame: rect)
            }
            return (dockRect, icons)

        case .left:
            let inset = visible.minX - screen.minX
            guard inset >= 24.0 else { return nil }
            let maxAvailHeight = max(120.0, screen.height - 80.0)
            let tile = min(baseTile, max(24.0, inset - 14.0), (maxAvailHeight - CGFloat(count - 1) * gap) / CGFloat(count))
            let totalHeight = CGFloat(count) * tile + CGFloat(count - 1) * gap
            let topY = screen.midY + totalHeight * 0.5
            let iconX = screen.minX + max(6.0, (inset - tile) * 0.42)
            let dockRect = CGRect(
                x: screen.minX,
                y: max(screen.minY, topY - totalHeight - 14.0),
                width: inset,
                height: min(screen.height, totalHeight + 28.0)
            )
            let icons = (0..<count).map { idx in
                let y = topY - CGFloat(idx + 1) * tile - CGFloat(idx) * gap
                let rect = CGRect(x: iconX, y: y, width: tile, height: tile)
                return DockIconTarget(id: "est-left-\(idx)", title: "App \(idx + 1)", frame: rect)
            }
            return (dockRect, icons)

        case .right:
            let inset = screen.maxX - visible.maxX
            guard inset >= 24.0 else { return nil }
            let maxAvailHeight = max(120.0, screen.height - 80.0)
            let tile = min(baseTile, max(24.0, inset - 14.0), (maxAvailHeight - CGFloat(count - 1) * gap) / CGFloat(count))
            let totalHeight = CGFloat(count) * tile + CGFloat(count - 1) * gap
            let topY = screen.midY + totalHeight * 0.5
            let iconX = visible.maxX + max(6.0, (inset - tile) * 0.42)
            let dockRect = CGRect(
                x: visible.maxX,
                y: max(screen.minY, topY - totalHeight - 14.0),
                width: inset,
                height: min(screen.height, totalHeight + 28.0)
            )
            let icons = (0..<count).map { idx in
                let y = topY - CGFloat(idx + 1) * tile - CGFloat(idx) * gap
                let rect = CGRect(x: iconX, y: y, width: tile, height: tile)
                return DockIconTarget(id: "est-right-\(idx)", title: "App \(idx + 1)", frame: rect)
            }
            return (dockRect, icons)
        }
    }

    /// Selects a playful sequence of 4–7 Dock icon indices that bounds back and forth across
    /// app icons (mixing snappy adjacent hops, longer cross-Dock leaps, and direction reversals).
    public static func buildDockHopSequence(
        iconCount: Int,
        startIndex: Int,
        hopCount: Int,
        rng: inout CornerPRNG
    ) -> [Int] {
        guard iconCount > 0 else { return [] }
        let clampedStart = min(max(0, startIndex), iconCount - 1)
        var seq: [Int] = [clampedStart]
        guard iconCount >= 2 else { return seq }

        let targetHops = max(2, min(7, hopCount))
        var current = clampedStart
        var direction = (clampedStart > iconCount / 2) ? -1 : 1
        var sameDirStreak = 0

        for hopIdx in 0..<targetHops {
            let maxJump = min(3, iconCount - 1)
            let stepMag: Int
            if hopIdx % 3 == 2 && maxJump >= 2 {
                // Occasional energetic longer leap across 2–3 icons
                stepMag = rng.nextInt(in: 2...maxJump)
            } else {
                // Crisp adjacent or 2-icon playful bound
                stepMag = rng.nextInt(in: 1...min(2, maxJump))
            }

            // Guarantee back-and-forth play across the Dock by reversing every 2–3 hops
            if sameDirStreak >= 2 && (sameDirStreak >= 3 || rng.nextDouble() < 0.58) {
                direction = -direction
                sameDirStreak = 0
            }

            var candidate = current + direction * stepMag
            if candidate < 0 || candidate >= iconCount {
                direction = -direction
                sameDirStreak = 0
                candidate = min(max(0, current + direction * stepMag), iconCount - 1)
            }
            if candidate == current {
                candidate = (current + 1 < iconCount) ? (current + 1) : max(0, current - 1)
            }
            seq.append(candidate)
            current = candidate
            sameDirStreak += 1
        }
        return seq
    }
}

// MARK: - Lightweight Deterministic PRNG

/// SplitMix64-inspired PRNG keeping Dock play organic at runtime and 100% deterministic in tests.
public struct CornerPRNG: Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    public mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    public mutating func nextDouble() -> Double {
        Double(nextUInt64() >> 11) / Double(1 << 53)
    }

    public mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        range.lowerBound + (range.upperBound - range.lowerBound) * nextDouble()
    }

    public mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = range.upperBound - range.lowerBound + 1
        guard span > 1 else { return range.lowerBound }
        return range.lowerBound + Int(nextUInt64() % UInt64(span))
    }
}

// MARK: - Autonomous Corner Activity Scheduler

public struct CornerActivityScheduler: Sendable {
    private var playsSinceRest: Int = 0

    public init() {}

    public mutating func reset() {
        playsSinceRest = 0
    }

    public mutating func recordPlayed(_ activity: CornerActivityKind) {
        if activity == .resting {
            playsSinceRest = 0
        } else {
            playsSinceRest += 1
        }
    }

    /// Alternates Dock icon hopping sessions with cozy corner rest/nap beats.
    /// Gracefully returns `.resting` when the Dock is hidden or occupied by the user's pointer.
    public mutating func nextActivity(
        environment: CornerEnvironment,
        pointerPosition: CGPoint,
        idleSleepEnabled: Bool
    ) -> CornerActivityKind {
        let dockEligible = environment.isDockVisible
            && environment.dockIcons.count >= 2
            && !CornerPlayGeometry.isPointerOverDock(pointerPosition, dockRect: environment.dockRect)

        guard dockEligible else {
            return .resting
        }

        // After 2 Dock hopping sessions, enjoy a cozy rest/nap in the corner before hopping again
        if idleSleepEnabled && playsSinceRest >= 2 {
            playsSinceRest = 0
            return .resting
        }

        return .dockHopping
    }
}
