import AppKit
import CoreGraphics
import OMSCore
import ScreenCaptureKit

/// A window that can be captured on its own.
nonisolated public struct WindowTarget: Equatable, Sendable {
    public let id: CGWindowID
    /// The window's frame in AppKit's global space.
    public let frame: CGRect
    public let ownerName: String
    public let title: String?
    /// Original catalog geometry when `frame` has been adjusted for display or selection.
    var catalogFrame: CGRect?
    /// The process that owns the window, which window mode asks for the parts of it (`ElementChain`); nil when not
    /// known.
    public let pid: pid_t?
    // Elevated display-sized surfaces need pixel evidence before they intercept a pointer.
    var isElevatedDisplayCovering = false
    var isPopupMenu = false
    var hasPaddedPopupBounds = false
    var isFocusSensitive = false

    public var isOnScreenPopup: Bool { isPopupMenu }
    public var isFocusSensitiveWindow: Bool { isFocusSensitive }

    public init(id: CGWindowID, frame: CGRect, ownerName: String, title: String?, pid: pid_t? = nil) {
        self.id = id
        self.frame = frame
        self.ownerName = ownerName
        self.title = title
        self.pid = pid
    }

    var liveCatalogFrame: CGRect { catalogFrame ?? frame }

    func hasSameIdentity(as other: WindowTarget) -> Bool {
        id == other.id && pid == other.pid
    }

    public static func == (lhs: WindowTarget, rhs: WindowTarget) -> Bool {
        lhs.id == rhs.id && lhs.frame == rhs.frame && lhs.ownerName == rhs.ownerName
            && lhs.title == rhs.title && lhs.pid == rhs.pid
    }

    func fillsDisplay(in layout: DisplayLayout) -> Bool {
        layout.displays.contains { fitsFullscreen(on: $0, topInset: -1...1) }
    }

    func fitsFullscreen(on display: DisplayInfo, topInset: ClosedRange<CGFloat>) -> Bool {
        let bounds = display.frame
        return abs(frame.minX - bounds.minX) <= 1 && abs(frame.maxX - bounds.maxX) <= 1
            && abs(frame.minY - bounds.minY) <= 1 && topInset.contains(bounds.maxY - frame.maxY)
    }

    /// The display holding most of this window, independent of the pointer or the selector's host.
    public func display(in layout: DisplayLayout) -> DisplayInfo? {
        layout.displays.filter { frame.intersects($0.frame) }.max {
            let a = frame.intersection($0.frame), b = frame.intersection($1.frame)
            return a.width * a.height < b.width * b.height
        } ?? layout.primary
    }
}

nonisolated struct TransientWindow: Equatable, Sendable {
    let id: CGWindowID
    let ownerPID: pid_t
    let frame: CGRect
    let keepsWhenPresent: Bool
}

nonisolated struct OnScreenWindowOwner: Equatable, Sendable {
    let id: CGWindowID
    let ownerPID: pid_t
}

/// The on-screen windows, front to back, read when window selection starts.
///
/// Standard windows and eligible elevated surfaces from other apps appear here; this app's own elevated panels do not.
public enum WindowCatalog {
    nonisolated private struct ApplicationTraits {
        let policy: NSApplication.ActivationPolicy?
        let bundleIdentifier: String?

        init(policy: NSApplication.ActivationPolicy?, bundleIdentifier: String? = nil) {
            self.policy = policy
            self.bundleIdentifier = bundleIdentifier
        }

        init(pid: pid_t) {
            let app = NSRunningApplication(processIdentifier: pid)
            self.init(policy: app?.activationPolicy, bundleIdentifier: app?.bundleIdentifier)
        }
    }

    /// A shareable window from any display or Space. Kept separate from the visible hit-test catalog:
    /// windows on different Spaces may occupy exactly the same coordinates.
    struct Choice: Equatable {
        let target: WindowTarget
        let processID: pid_t
        let isOnScreen: Bool
        var layer = 0

        func matches(_ query: String) -> Bool {
            query.split(whereSeparator: \.isWhitespace).allSatisfy {
                "\(target.ownerName) \(target.title ?? "")".localizedStandardContains(String($0))
            }
        }
    }

    static func choices(from windows: [SCWindow], layout: DisplayLayout) -> [Choice] {
        let ownPID = getpid()
        let order = Dictionary(uniqueKeysWithValues: snapshot(layout: layout, excludingPID: ownPID).enumerated().map { ($0.element.id, $0.offset) })
        var applications: [pid_t: ApplicationTraits] = [:]
        return windows.compactMap { window -> Choice? in
            guard let app = window.owningApplication, app.processID != ownPID, window.windowLayer >= 0 else { return nil }
            let traits = applications[app.processID] ?? ApplicationTraits(pid: app.processID)
            applications[app.processID] = traits
            return choice(from: window, app: app, policy: traits.policy, layout: layout)
        }.sorted {
            let lhs = order[$0.target.id] ?? Int.max, rhs = order[$1.target.id] ?? Int.max
            if lhs != rhs { return lhs < rhs }
            return $0.target.frame.width * $0.target.frame.height > $1.target.frame.width * $1.target.frame.height
        }
    }

    private static func choice(
        from window: SCWindow, app: SCRunningApplication, policy: NSApplication.ActivationPolicy?, layout: DisplayLayout
    ) -> Choice? {
        guard let isMenu = pickerChoiceKind(
            layer: window.windowLayer, frame: window.frame, isOnScreen: window.isOnScreen,
            policy: policy, ownerName: app.applicationName, bundleIdentifier: app.bundleIdentifier,
            fillsDisplay: fillsDisplay(window.frame, in: layout)
        ) else { return nil }

        var target = WindowTarget(
            id: window.windowID, frame: layout.flipped(window.frame),
            ownerName: app.applicationName, title: window.title, pid: app.processID
        )
        target.isPopupMenu = isMenu
        target.isFocusSensitive = isFocusSensitiveTarget(
            layer: window.windowLayer, policy: policy, isPopup: isMenu
        )
        target.hasPaddedPopupBounds = isMenu && window.windowLayer == Int(CGWindowLevelForKey(.popUpMenuWindow))
        return Choice(target: target, processID: app.processID, isOnScreen: window.isOnScreen, layer: window.windowLayer)
    }

    nonisolated static func pickerChoiceKind(
        layer: Int, frame: CGRect, isOnScreen: Bool, policy: NSApplication.ActivationPolicy?, ownerName: String,
        bundleIdentifier: String? = nil, fillsDisplay: Bool = false
    ) -> Bool? {
        guard !isSystemChromeOwner(ownerName, bundleIdentifier: bundleIdentifier) else { return nil }
        if isOnScreen && isMenuLevel(layer, width: frame.width, height: frame.height) { return true }

        // ScreenCaptureKit already enumerated the window. An application panel on another Space can be a
        // standalone choice, but a hidden helper surface or elevated full-screen placeholder cannot use this rule.
        let isPanel = !fillsDisplay && isPanelLevel(layer) && (policy == .regular || policy == .accessory)
        if isOnScreen || isPanel {
            guard frame.width >= 20, frame.height >= 20 else { return nil }
        } else {
            guard frame.width >= 100, frame.height >= 80 else { return nil }
        }
        if isPanel { return false }
        return isSelectableWindow(
            layer: layer,
            isOnScreen: isOnScreen,
            isRegularApplication: policy == .regular,
            ownerName: ownerName,
            bundleIdentifier: bundleIdentifier,
            fillsDisplay: fillsDisplay,
            allowsVisibleHelperWindows: true,
            pickerAllowsHighLayerFullscreenRegularApplication: true
        ) ? false : nil
    }

    private static func fillsDisplay(_ frame: CGRect, in layout: DisplayLayout) -> Bool {
        layout.displays.contains { display in
            let screen = layout.flipped(display.frame)
            return frame.insetBy(dx: -1, dy: -1).contains(screen)
        }
    }

    static func mergingVisible(_ visible: [WindowTarget], with choices: [Choice]) -> [Choice] {
        let onScreen = visible.compactMap { target -> Choice? in
            guard target.isFocusSensitive, let pid = target.pid else { return nil }
            return Choice(target: target, processID: pid, isOnScreen: true)
        }
        let ids = Set(onScreen.map(\.target.id))
        return onScreen + choices.filter { !ids.contains($0.target.id) }
    }

    nonisolated struct CaptureScene: Sendable {
        let targets: [WindowTarget]
        let unobscured: [WindowTarget]

        func retainingTransientTargets(_ captured: [WindowTarget]) -> Self {
            let currentIDs = Set(targets.map(\.id))
            let dismissed = captured.filter { !currentIDs.contains($0.id) }
            return Self(targets: dismissed + targets, unobscured: unobscured)
        }
    }

    nonisolated private struct SceneBuilder {
        let layout: DisplayLayout
        let ownPID: pid_t
        let excludingPID: pid_t?
        let excludingOccluders: Set<CGWindowID>
        let collectsFallback: Bool
        var targets: [WindowTarget] = []
        var unobscured: [WindowTarget] = []
        private var foreground: [CGRect] = []
        private var seen: Set<CGWindowID> = []
        private var applications: [pid_t: ApplicationTraits] = [:]

        init(
            layout: DisplayLayout, ownPID: pid_t, excludingPID: pid_t?,
            excludingOccluders: Set<CGWindowID>, collectsFallback: Bool
        ) {
            self.layout = layout
            self.ownPID = ownPID
            self.excludingPID = excludingPID
            self.excludingOccluders = excludingOccluders
            self.collectsFallback = collectsFallback
        }

        mutating func append(_ info: [String: Any], application: (pid_t) -> ApplicationTraits) {
            guard let window = SceneWindow(info: info, layout: layout), seen.insert(window.id).inserted,
                  window.alpha > 0 else { return }
            let traits = applications[window.pid] ?? application(window.pid)
            applications[window.pid] = traits
            appendTarget(from: window, traits: traits)
            appendOccluder(from: window)
        }

        private mutating func appendTarget(from window: SceneWindow, traits: ApplicationTraits) {
            guard let target = window.target(ownPID: ownPID, excludingPID: excludingPID, traits: traits, layout: layout) else { return }
            targets.append(target)
            guard collectsFallback, !target.hasPaddedPopupBounds, !target.isElevatedDisplayCovering,
                  window.canUseFrozenFallback(ownPID: ownPID, behind: foreground, layout: layout) else { return }
            unobscured.append(target)
        }

        private mutating func appendOccluder(from window: SceneWindow) {
            guard collectsFallback, !excludingOccluders.contains(window.id) else { return }
            foreground.append(window.frame.insetBy(dx: -80, dy: -80))
        }

        func finish() -> CaptureScene {
            CaptureScene(targets: targets, unobscured: unobscured)
        }
    }

    nonisolated private struct SceneWindow {
        let id: CGWindowID
        let pid: pid_t
        let frame: CGRect
        let layer: Int
        let alpha: CGFloat
        let reportedAlpha: CGFloat?
        let ownerName: String
        let title: String?

        init?(info: [String: Any], layout: DisplayLayout) {
            guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"], let width = bounds["Width"], let height = bounds["Height"],
                  x.isFinite, y.isFinite, width.isFinite, height.isFinite, width > 0, height > 0,
                  let layer = info[kCGWindowLayer as String] as? Int else { return nil }
            self.id = id
            self.pid = pid
            frame = layout.flipped(CGRect(x: x, y: y, width: width, height: height))
            self.layer = layer
            reportedAlpha = info[kCGWindowAlpha as String] as? CGFloat
            alpha = reportedAlpha ?? 1
            ownerName = info[kCGWindowOwnerName as String] as? String ?? ""
            title = info[kCGWindowName as String] as? String
        }

        func target(ownPID: pid_t, excludingPID: pid_t?, traits: ApplicationTraits,
                    layout: DisplayLayout) -> WindowTarget? {
            guard alpha > 0.01, pid != excludingPID else { return nil }
            let popup = pid != ownPID && WindowCatalog.isMenuLevel(layer, width: frame.width, height: frame.height)
            if popup {
                guard !WindowCatalog.isSystemChromeOwner(ownerName, bundleIdentifier: traits.bundleIdentifier)
                else { return nil }
            } else {
                guard frame.width >= 20, frame.height >= 20, WindowCatalog.isSelectableWindow(
                    layer: layer, isOnScreen: true, isRegularApplication: traits.policy == .regular, ownerName: ownerName,
                    bundleIdentifier: traits.bundleIdentifier, isOwnApplication: pid == ownPID, allowsVisibleHelperWindows: true
                ) else { return nil }
            }

            return makeTarget(popup: popup, ownPID: ownPID, policy: traits.policy, layout: layout)
        }

        private func makeTarget(
            popup: Bool, ownPID: pid_t, policy: NSApplication.ActivationPolicy?, layout: DisplayLayout
        ) -> WindowTarget {
            var target = WindowTarget(id: id, frame: frame, ownerName: ownerName, title: title, pid: pid)
            target.isPopupMenu = popup
            target.isFocusSensitive = pid != ownPID && WindowCatalog.isFocusSensitiveTarget(
                layer: layer, policy: policy, isPopup: popup
            )
            target.hasPaddedPopupBounds = popup && layer == Int(CGWindowLevelForKey(.popUpMenuWindow))
            target.isElevatedDisplayCovering = layer > 0 && layout.displays.contains {
                frame.insetBy(dx: -1, dy: -1).contains($0.frame)
            }
            return target
        }

        func canUseFrozenFallback(ownPID: pid_t, behind foreground: [CGRect], layout: DisplayLayout) -> Bool {
            guard pid != ownPID, reportedAlpha == 1,
                  !foreground.contains(where: { $0.intersects(frame) }),
                  layout.displays.contains(where: { $0.frame.contains(frame) }) else { return false }
            return true
        }
    }

    /// One WindowServer list preserves the stacking of ordinary windows, panels, and menus.
    nonisolated public static func snapshot(layout: DisplayLayout, excludingPID: pid_t? = nil) -> [WindowTarget] {
        captureScene(layout: layout, excludingPID: excludingPID, collectsFallback: false).targets
    }

    nonisolated static func captureScene(
        layout: DisplayLayout, excludingPID: pid_t? = nil, excludingOccluders: Set<CGWindowID> = [],
        collectsFallback: Bool = true
    ) -> CaptureScene {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        return captureScene(in: list, layout: layout, ownPID: getpid(), excludingPID: excludingPID,
                            excludingOccluders: excludingOccluders, collectsFallback: collectsFallback) {
            ApplicationTraits(pid: $0)
        }
    }

    nonisolated static func captureScene(
        in list: [[String: Any]], layout: DisplayLayout, ownPID: pid_t, excludingPID: pid_t? = nil,
        excludingOccluders: Set<CGWindowID> = [], collectsFallback: Bool = true,
        bundleIdentifier: (pid_t) -> String? = { _ in nil },
        activationPolicy: (pid_t) -> NSApplication.ActivationPolicy?
    ) -> CaptureScene {
        captureScene(in: list, layout: layout, ownPID: ownPID, excludingPID: excludingPID,
                     excludingOccluders: excludingOccluders, collectsFallback: collectsFallback) {
            ApplicationTraits(policy: activationPolicy($0), bundleIdentifier: bundleIdentifier($0))
        }
    }

    nonisolated private static func captureScene(
        in list: [[String: Any]], layout: DisplayLayout, ownPID: pid_t, excludingPID: pid_t?,
        excludingOccluders: Set<CGWindowID>, collectsFallback: Bool, application: (pid_t) -> ApplicationTraits
    ) -> CaptureScene {
        var scene = SceneBuilder(
            layout: layout, ownPID: ownPID, excludingPID: excludingPID,
            excludingOccluders: excludingOccluders, collectsFallback: collectsFallback
        )
        for info in list {
            scene.append(info, application: application)
        }
        return scene.finish()
    }

    nonisolated static func isMenuLevel(_ layer: Int, width: CGFloat, height: CGFloat) -> Bool {
        if layer == Int(CGWindowLevelForKey(.popUpMenuWindow)) { return width >= 20 && height >= 20 }
        return layer == Int(CGWindowLevelForKey(.statusWindow)) && width >= 80 && height >= 56
    }

    nonisolated static func isFocusSensitiveTarget(
        layer: Int, policy: NSApplication.ActivationPolicy?, isPopup: Bool
    ) -> Bool {
        isPopup || (layer > 0 && isPanelLevel(layer)) || (layer == 0 && policy == .accessory)
    }

    nonisolated private static func isPanelLevel(_ layer: Int) -> Bool {
        [CGWindowLevelKey.floatingWindow, .modalPanelWindow, .utilityWindow].contains {
            layer == Int(CGWindowLevelForKey($0))
        }
    }

    nonisolated static func cornerDetectionSnapshot(
        layout: DisplayLayout, excludingPID: pid_t? = nil, area: CGRect? = nil,
        displayBounds: CGRect? = nil, windowID: CGWindowID? = nil
    ) -> [WindowTarget] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return cornerDetectionTargets(
            from: list, layout: layout, excludingPID: excludingPID, area: area,
            displayBounds: displayBounds, windowID: windowID
        )
    }

    nonisolated static func cornerDetectionTargets(
        from list: [[String: Any]], layout: DisplayLayout, excludingPID: pid_t? = nil,
        area: CGRect? = nil, displayBounds: CGRect? = nil, windowID: CGWindowID? = nil
    ) -> [WindowTarget] {
        list.compactMap { info in
            guard
                let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                excludingPID.map({ pid != $0 }) ?? true,
                let id = info[kCGWindowNumber as String] as? CGWindowID,
                let bounds = info[kCGWindowBounds as String] as? [String: CGFloat]
            else { return nil }
            let cgFrame = CGRect(x: bounds["X"] ?? 0, y: bounds["Y"] ?? 0, width: bounds["Width"] ?? 0, height: bounds["Height"] ?? 0)
            let frame = layout.flipped(cgFrame)
            let matchesArea = area.map { Self.matchesCornerArea(frame, $0, on: displayBounds) } ?? false
            let isExplicitlySelected = windowID.map { $0 == id } ?? false
            guard isStandard(info) || (
                (matchesArea || isExplicitlySelected)
                    && isSelectableWindow(
                        info: info,
                        isRegularApplication: NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular,
                        isOwnApplication: pid == getpid(), allowsVisibleHelperWindows: true,
                        bundleIdentifier: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                    )
            ) else { return nil }
            return WindowTarget(
                id: id,
                frame: frame,
                ownerName: info[kCGWindowOwnerName as String] as? String ?? "",
                title: info[kCGWindowName as String] as? String,
                pid: pid
            )
        }
    }

    nonisolated private static func matchesCornerFrame(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= 1 && abs(lhs.minY - rhs.minY) <= 1
            && abs(lhs.maxX - rhs.maxX) <= 1 && abs(lhs.maxY - rhs.maxY) <= 1
    }

    nonisolated private static func matchesCornerArea(_ frame: CGRect, _ area: CGRect, on displayBounds: CGRect?) -> Bool {
        if matchesCornerFrame(frame, area) { return true }
        guard let displayBounds else { return false }
        let visibleFrame = frame.intersection(displayBounds)
        return !visibleFrame.isNull && !visibleFrame.isEmpty && matchesCornerFrame(visibleFrame, area)
    }

    nonisolated static func transientWindows(
        layout: DisplayLayout, frontmostPID: pid_t? = nil, includingOwnWindowID: CGWindowID? = nil
    ) -> [TransientWindow] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        return transientWindows(
            in: list, layout: layout, ownPID: getpid(), frontmostPID: frontmostPID,
            includingOwnWindowID: includingOwnWindowID
        )
    }

    nonisolated static func transientWindows(
        in list: [[String: Any]], layout: DisplayLayout, ownPID: pid_t, frontmostPID: pid_t? = nil,
        includingOwnWindowID: CGWindowID? = nil
    ) -> [TransientWindow] {
        let popupMenuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let normalWindowLevel = Int(CGWindowLevelForKey(.normalWindow))
        let screenSaverLevel = Int(CGWindowLevelForKey(.screenSaverWindow))
        let systemChromeLevels = Set([
            .desktopWindow, .desktopIconWindow, .dockWindow, .mainMenuWindow, .statusWindow,
        ].map { Int(CGWindowLevelForKey($0)) })
        return list.compactMap { info in
            guard
                let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                let id = info[kCGWindowNumber as String] as? CGWindowID,
                let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                (info[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0.01
            else { return nil }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            let isRequestedOwnWindow = id == includingOwnWindowID && pid == ownPID
            let isExternalPopupMenu = pid != ownPID && layer == popupMenuLevel && !systemChromeLevels.contains(layer)
            let isFrontmostAppWindow = pid == frontmostPID && pid != ownPID
                && layer >= normalWindowLevel && layer < screenSaverLevel && !systemChromeLevels.contains(layer)
            guard isRequestedOwnWindow || isExternalPopupMenu || isFrontmostAppWindow else { return nil }
            let cgFrame = CGRect(x: bounds["X"] ?? 0, y: bounds["Y"] ?? 0, width: bounds["Width"] ?? 0, height: bounds["Height"] ?? 0)
            guard cgFrame.width >= 1, cgFrame.height >= 1 else { return nil }
            return TransientWindow(
                id: id, ownerPID: pid, frame: layout.flipped(cgFrame),
                keepsWhenPresent: isRequestedOwnWindow || isExternalPopupMenu
            )
        }
    }

    nonisolated static func onScreenWindowOwners() -> [OnScreenWindowOwner] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        return onScreenWindowOwners(in: list)
    }

    nonisolated static func onScreenWindowOwners(in list: [[String: Any]]) -> [OnScreenWindowOwner] {
        list.compactMap { info in
            guard
                let id = info[kCGWindowNumber as String] as? CGWindowID,
                let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                (info[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0.01
            else { return nil }
            return OnScreenWindowOwner(id: id, ownerPID: ownerPID)
        }
    }

    nonisolated static func transientWindowsToRestore(
        _ candidates: [TransientWindow], onScreenOwners: [OnScreenWindowOwner]
    ) -> [TransientWindow] {
        let ownersByID = Dictionary(onScreenOwners.map { ($0.id, $0.ownerPID) }, uniquingKeysWith: { first, _ in first })
        return candidates.filter { candidate in
            guard let ownerPID = ownersByID[candidate.id] else { return true }
            return ownerPID == candidate.ownerPID && candidate.keepsWhenPresent
        }
    }

    /// The title of the front window of the app with process `pid`, read from the window list now: what an area
    /// taken in that app is named after. Nil when it has none on screen, or no title.
    public static func frontWindowTitle(ofProcess pid: pid_t) -> String? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        return frontWindowTitle(ofProcess: pid, in: CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? [])
    }

    /// The same from a window list, front to back: the first standard window of the process that has a title.
    static func frontWindowTitle(ofProcess pid: pid_t, in list: [[String: Any]]) -> String? {
        for info in list {
            guard
                isStandard(info), (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                let title = info[kCGWindowName as String] as? String, !title.isEmpty
            else { continue }
            return title
        }
        return nil
    }

    /// Whether a window-list entry is standard: on layer 0, not see-through, and more than a sliver.
    nonisolated static func isStandard(_ info: [String: Any]) -> Bool {
        guard
            (info[kCGWindowLayer as String] as? Int) == 0,
            (info[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0.01,
            let bounds = info[kCGWindowBounds as String] as? [String: CGFloat]
        else { return false }
        return (bounds["Width"] ?? 0) >= 20 && (bounds["Height"] ?? 0) >= 20
    }

    /// A window that can be selected from the live overlay or the window picker. Visible helper-owned windows remain
    /// eligible at application and panel levels while system chrome and transient menu levels stay excluded.
    nonisolated static func isSelectableWindow(
        layer: Int,
        isOnScreen: Bool,
        isRegularApplication: Bool,
        ownerName: String,
        bundleIdentifier: String? = nil,
        fillsDisplay: Bool = false,
        isOwnApplication: Bool = false,
        allowsVisibleHelperWindows: Bool = false,
        pickerAllowsHighLayerFullscreenRegularApplication: Bool = false
    ) -> Bool {
        guard layer >= 0 else { return false }
        guard !isSystemChromeLevel(layer),
              !isSystemChromeOwner(ownerName, bundleIdentifier: bundleIdentifier) else { return false }
        return isSelectableApplicationWindow(
            layer: layer, isOnScreen: isOnScreen, isRegularApplication: isRegularApplication,
            ownerName: ownerName, fillsDisplay: fillsDisplay, isOwnApplication: isOwnApplication,
            allowsVisibleHelperWindows: allowsVisibleHelperWindows,
            pickerAllowsHighLayerFullscreenRegularApplication: pickerAllowsHighLayerFullscreenRegularApplication
        )
    }

    nonisolated private static func isSelectableApplicationWindow(
        layer: Int, isOnScreen: Bool, isRegularApplication: Bool, ownerName: String,
        fillsDisplay: Bool, isOwnApplication: Bool, allowsVisibleHelperWindows: Bool,
        pickerAllowsHighLayerFullscreenRegularApplication: Bool
    ) -> Bool {
        let pickerFullscreen = pickerAllowsHighLayerFullscreenRegularApplication
            && fillsDisplay && isRegularApplication
        guard layer < Int(CGWindowLevelForKey(.screenSaverWindow)) || pickerFullscreen else { return false }
        if layer == 0 {
            return isSelectableBaseLayerWindow(
                isOnScreen: isOnScreen, isRegularApplication: isRegularApplication,
                fillsDisplay: fillsDisplay, ownerName: ownerName
            )
        }
        guard !isOwnApplication else { return false }
        guard isOnScreen || fillsDisplay else { return false }
        return isRegularApplication || isQuickLookOwner(ownerName) || (allowsVisibleHelperWindows && isOnScreen)
    }

    nonisolated private static func isSystemChromeLevel(_ layer: Int) -> Bool {
        let excludedLevels: [CGWindowLevelKey] = [
            .desktopWindow, .desktopIconWindow, .dockWindow, .mainMenuWindow, .statusWindow,
            .popUpMenuWindow, .helpWindow,
        ]
        return excludedLevels.contains { layer == Int(CGWindowLevelForKey($0)) }
    }

    nonisolated private static let systemChromeBundleIdentifiers: Set<String> = [
        "com.apple.controlcenter", "com.apple.dock", "com.apple.notificationcenterui", "com.apple.systemuiserver",
    ]
    nonisolated private static let systemChromeOwnerNames: Set<String> = [
        "Control Center", "ControlCenter", "Dock", "Notification Center", "NotificationCenter", "SystemUIServer",
    ]
    nonisolated private static let captureOverlayBundleIdentifiers: Set<String> = [
        "com.apple.screenshot.launcher", "com.apple.screencaptureui",
    ]
    nonisolated private static let captureOverlayOwnerNames: Set<String> = [
        "Screenshot", "screencaptureui", "Window Server", "WindowServer",
    ]

    nonisolated private static func isSystemChromeOwner(_ name: String, bundleIdentifier: String?) -> Bool {
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            if captureOverlayBundleIdentifiers.contains(bundleIdentifier) { return true }
            return systemChromeBundleIdentifiers.contains(bundleIdentifier)
        }
        if captureOverlayOwnerNames.contains(name) { return true }
        return systemChromeOwnerNames.contains(name)
    }

    nonisolated private static func isSelectableBaseLayerWindow(
        isOnScreen: Bool, isRegularApplication: Bool, fillsDisplay: Bool, ownerName: String
    ) -> Bool {
        isOnScreen || isRegularApplication || (fillsDisplay && isQuickLookOwner(ownerName))
    }

    nonisolated static func isSelectableWindow(
        info: [String: Any], isRegularApplication: Bool, isOwnApplication: Bool,
        allowsVisibleHelperWindows: Bool = false, bundleIdentifier: String? = nil
    ) -> Bool {
        guard
            let layer = info[kCGWindowLayer as String] as? Int,
            let ownerName = info[kCGWindowOwnerName as String] as? String,
            let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
            (info[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0.01,
            (bounds["Width"] ?? 0) >= 20,
            (bounds["Height"] ?? 0) >= 20
        else { return false }
        return isSelectableWindow(
            layer: layer,
            isOnScreen: true,
            isRegularApplication: isRegularApplication,
            ownerName: ownerName,
            bundleIdentifier: bundleIdentifier,
            isOwnApplication: isOwnApplication,
            allowsVisibleHelperWindows: allowsVisibleHelperWindows
        )
    }

    nonisolated private static func isQuickLookOwner(_ ownerName: String) -> Bool {
        ownerName.replacingOccurrences(of: " ", with: "").localizedLowercase.contains("quicklook")
    }

    /// The process a window belongs to, read from the window list now; nil once the window is gone.
    public static func owner(of window: CGWindowID) -> pid_t? {
        let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, window) as? [[String: Any]]
        return list?.first?[kCGWindowOwnerPID as String] as? pid_t
    }

    /// The frontmost window under a point in AppKit's global space.
    public static func target(at point: CGPoint, in windows: [WindowTarget]) -> WindowTarget? {
        windows.first { $0.frame.contains(point) }
    }

    static func cornerDetectionTarget(
        for area: CGRect, windowID: CGWindowID? = nil, in windows: [WindowTarget]
    ) -> WindowTarget? {
        if let windowID { return windows.first { $0.id == windowID } }
        return target(at: CGPoint(x: area.midX, y: area.midY), in: windows)
    }

    /// All windows under a point in AppKit's global space, front to back.
    public static func targets(at point: CGPoint, in windows: [WindowTarget]) -> [WindowTarget] {
        windows.filter { $0.frame.contains(point) }
    }

    /// Cycles to the next (or previous) window: among the overlapping windows under `point` when there are two or more,
    /// otherwise across all `windows` on screen.
    public static func cycledTarget(
        from current: WindowTarget?, at point: CGPoint?, in windows: [WindowTarget], backward: Bool = false
    ) -> WindowTarget? {
        cycledTarget(from: current, at: point, in: windows, backward: backward) { $0.frame.contains($1) }
    }

    static func cycledTarget(
        from current: WindowTarget?, at point: CGPoint?, in windows: [WindowTarget], backward: Bool,
        hits: (WindowTarget, CGPoint) -> Bool
    ) -> WindowTarget? {
        let under = point.map { point in windows.filter { hits($0, point) } } ?? []
        let pool = under.count > 1 ? under : windows
        guard !pool.isEmpty else { return nil }
        if let current, let index = pool.firstIndex(of: current) {
            let step = backward ? -1 : 1
            return pool[(index + step + pool.count) % pool.count]
        }
        return backward ? pool.last : pool.first
    }
}
