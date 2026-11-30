import AppKit
import CoreGraphics
import OMSCore
import Testing
@testable import OMSCapture

#if DEBUG
/// Multi-display overlay focus migration (`F-02`), All-In-One setup exits (`F-01`), and All-In-One Record
/// multi-window selection (`U-02`).
@MainActor
struct OverlayMultiDisplayAndAllInOneTests {
    /// Two synthetic displays placed far from real screen coordinates so `NSEvent.mouseLocation` never
    /// interferes with deterministic startup on `displayA` (`layout.primary`).
    private static let displayA = DisplayInfo(
        id: 101, name: "Left", frame: CGRect(x: 100_000, y: 0, width: 800, height: 600),
        pixelSize: CGSize(width: 1600, height: 1200), backingScale: 2, maximumPotentialEDR: 1
    )
    private static let displayB = DisplayInfo(
        id: 102, name: "Right", frame: CGRect(x: 100_800, y: 0, width: 800, height: 600),
        pixelSize: CGSize(width: 1600, height: 1200), backingScale: 2, maximumPotentialEDR: 1
    )
    private static let layout = DisplayLayout(displays: [displayA, displayB])

    private static func solidFrame(on display: DisplayInfo, red: CGFloat, green: CGFloat, blue: CGFloat) throws -> CapturedFrame {
        let width = Int(display.pixelSize.width)
        let height = Int(display.pixelSize.height)
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return CapturedFrame(image: try #require(context.makeImage()), hdrImage: nil, displayID: display.id, frame: display.frame)
    }

    private func makeController() throws -> OverlayController {
        let controller = OverlayController(layoutProvider: { Self.layout }, capturer: ScreenCapturer(content: ShareableContentCache()))
        controller.presentsPanels = false
        controller.injectedFrames = [
            Self.displayA.id: try Self.solidFrame(on: Self.displayA, red: 1, green: 0, blue: 0),
            Self.displayB.id: try Self.solidFrame(on: Self.displayB, red: 0, green: 0, blue: 1),
        ]
        return controller
    }

    @Test func startupPrefetchPrioritizesUnobscuredWindowsWithinThePointerDisplaysBudget() {
        let display = Self.displayA
        func window(_ id: CGWindowID, _ x: CGFloat, _ y: CGFloat, width: CGFloat = 100, height: CGFloat = 100) -> WindowTarget {
            WindowTarget(id: id, frame: CGRect(x: x, y: y, width: width, height: height), ownerName: "App", title: nil)
        }
        let front = window(1, 100_100, 100)
        let covered = window(2, 100_150, 150)
        let underPointer = window(3, 100_400, 100)
        let otherDisplay = window(4, 100_900, 100)
        let third = window(5, 100_600, 100)
        let fourth = window(6, 100_100, 400)
        let tooLarge = window(7, 100_000, 500, width: 4_000, height: 4_000)
        let pointer = CGPoint(x: 100_450, y: 150)
        #expect(OverlayController.startupWindowTargets(
            [front, covered, underPointer, otherDisplay, tooLarge, third, fourth], on: display, near: pointer, shadow: true
        ) == [underPointer, front, third])
    }

    @Test func pregrabPrioritizesFocusSensitiveCandidatesNearThePointer() {
        let point = CGPoint(x: 100_200, y: 200)
        func window(_ id: CGWindowID, x: CGFloat, focusSensitive: Bool = true) -> WindowTarget {
            var target = WindowTarget(
                id: id, frame: CGRect(x: x, y: 150, width: 100, height: 100), ownerName: "App", title: nil
            )
            target.isFocusSensitive = focusSensitive
            return target
        }
        let ordinary = window(1, x: 100_150, focusSensitive: false)
        let elsewhere = window(2, x: 100_900)
        let nearby = window(3, x: 100_350)
        let atPointer = window(4, x: 100_150)
        let alsoAtPointer = window(5, x: 100_160)
        #expect(OverlayController.transientPregrabTargets(
            [ordinary, elsewhere, nearby, atPointer, alsoAtPointer], near: point, on: Self.displayA
        ) == [atPointer, alsoAtPointer, nearby])
    }

    @Test func thePickerWaitsForTransientCaptureBeforeTakingFocus() async {
        var captureCompleted = false
        await OverlayController.beforeTakingFocus {
            try? await Task.sleep(for: .milliseconds(10))
            captureCompleted = !Task.isCancelled
        }
        #expect(captureCompleted)
    }

    @Test func theFocusDeadlineReleasesInputWhileAMenuRequestIsStillPending() async {
        let (release, signal) = AsyncStream<Void>.makeStream()
        let (done, completion) = AsyncStream<Bool>.makeStream()
        await OverlayController.beforeTakingFocus(timeout: .milliseconds(35)) {
            for await _ in release {}
            completion.yield(Task.isCancelled)
            completion.finish()
        }
        signal.finish()
        var iterator = done.makeAsyncIterator()
        #expect(await iterator.next() == true)
    }

    @Test func confirmingAWindowReusesTheStartupRequestAlreadyInFlight() async throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        var outcome: OverlayController.Outcome?
        controller.begin(options: .init(allInOne: .init())) { outcome = $0 }
        let pixels = try Self.solidFrame(on: Self.displayA, red: 1, green: 0, blue: 0)
        let target = WindowTarget(id: 71, frame: CGRect(x: 100_150, y: 220, width: 250, height: 180), ownerName: "App", title: nil)
        let point = CGPoint(x: target.frame.midX, y: target.frame.midY)
        let updatedFrame = target.frame.offsetBy(dx: 30, dy: 15)
        var captureCount = 0
        var finishStartup: CheckedContinuation<Void, Never>?
        controller.injectWindowSnapshots { sessionID, target in
            captureCount += 1
            if captureCount == 1 {
                await withCheckedContinuation { finishStartup = $0 }
            }
            let capture = CapturedFrame(image: pixels.image, hdrImage: nil, displayID: pixels.displayID, frame: updatedFrame)
            return WindowSnapshot(sessionID: sessionID, target: target, frame: capture, pictureFrame: updatedFrame,
                                  pixelsPerPoint: 2, capturedAt: Date())
        }
        defer { finishStartup?.resume() }
        controller.injectHoverWindows([target])
        controller.startWindowPrefetch([target], on: Self.displayA, near: point)
        for _ in 0..<100 where finishStartup == nil { try await Task.sleep(for: .milliseconds(2)) }
        let resume = try #require(finishStartup)
        let view = try #require(controller.overlayView(for: Self.displayA.id))
        controller.overlayView(view, didMovePointerTo: point)
        #expect(view.highlightedWindow?.window == target)
        controller.overlayView(view, didPressAt: point)
        controller.overlayView(view, didReleaseWith: [])
        let setup = try #require(controller.allInOneSetup)
        _ = setup.debugAct("return")
        #expect(outcome == nil)
        finishStartup = nil
        resume.resume()
        for _ in 0..<100 where outcome == nil { try await Task.sleep(for: .milliseconds(2)) }
        guard case .allInOneWindowSnapshots(let snapshots, _, let area, _, _, _) = outcome else {
            Issue.record("Expected the startup window snapshot")
            return
        }
        #expect(captureCount == 1)
        #expect(snapshots.first?.frame.image === pixels.image)
        #expect(area == updatedFrame)
    }

    @Test func selectingSeveralWindowsRequestsTheCursorOnlyForTheTopmostTarget() async throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        var outcome: OverlayController.Outcome?
        controller.begin(options: .init(allInOne: .init())) { outcome = $0 }

        let frame = CGRect(x: 100_150, y: 220, width: 250, height: 180)
        let front = WindowTarget(id: 71, frame: frame, ownerName: "Front", title: nil)
        let back = WindowTarget(id: 72, frame: frame.offsetBy(dx: 40, dy: 40), ownerName: "Back", title: nil)
        let clean = try Self.solidFrame(on: Self.displayA, red: 1, green: 0, blue: 0)
        let cursor = try Self.solidFrame(on: Self.displayA, red: 0, green: 0, blue: 1)
        var cleanRequests: [CGWindowID] = []
        var cursorRequests: [CGWindowID] = []
        func snapshot(_ sessionID: UUID, target: WindowTarget, image: CGImage) -> WindowSnapshot {
            let pixels = CapturedFrame(image: image, hdrImage: nil, displayID: Self.displayA.id, frame: target.frame)
            return WindowSnapshot(sessionID: sessionID, target: target, frame: pixels, pictureFrame: target.frame,
                                  pixelsPerPoint: 2, capturedAt: Date())
        }
        controller.injectWindowSnapshots { sessionID, target in
            cleanRequests.append(target.id)
            return snapshot(sessionID, target: target, image: clean.image)
        }
        controller.injectWindowSnapshots(includesCursor: true) { sessionID, target in
            cursorRequests.append(target.id)
            return snapshot(sessionID, target: target, image: cursor.image)
        }
        let view = try #require(controller.overlayView(for: Self.displayA.id))
        let point = CGPoint(x: frame.midX, y: frame.midY)
        controller.injectHoverWindows([front, back])
        controller.startWindowPrefetch([front], on: Self.displayA, near: point)
        for _ in 0..<100 where cleanRequests.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(cleanRequests == [front.id])
        #expect(cursorRequests.isEmpty)

        controller.overlayView(view, didMovePointerTo: point)
        controller.overlayView(view, didSelectWindows: [front, back], modifiers: [])
        let setup = try #require(controller.allInOneSetup)
        _ = setup.debugAct("return")
        for _ in 0..<100 where outcome == nil { try await Task.sleep(for: .milliseconds(2)) }
        guard case .allInOneWindowSnapshots(let captures, _, _, _, _, _) = outcome else {
            Issue.record("Expected native window snapshots")
            return
        }
        #expect(cursorRequests == [front.id])
        #expect(cleanRequests == [front.id, back.id])
        #expect(captures.map(\.target.id) == [back.id, front.id])
        #expect(captures.first?.frame.image === clean.image)
        #expect(captures.last?.frame.image === cursor.image)
    }

    private func key(
        _ character: String, code: UInt16, type: NSEvent.EventType = .keyDown, repeating: Bool = false,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: character, charactersIgnoringModifiers: character, isARepeat: repeating, keyCode: code
        ))
    }

    @Test(arguments: ["o", "s"], [false, true])
    func textAndScrollingConfirmAnOnScreenWindow(character: String, clicksChip: Bool) throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        var result: OverlayController.Outcome?
        controller.begin(options: .init(allInOne: .init())) { result = $0 }
        let view = try #require(controller.overlayView(for: Self.displayA.id))
        let isText = character == "o"
        view.keyDown(with: try key(character, code: isText ? 31 : 1))
        #expect(view.debugToolbarChoices.contains(isText ? .text : .scroll))
        if clicksChip {
            view.debugClickToolbar(.window)
        } else {
            view.keyDown(with: try key("w", code: 13))
        }
        #expect(controller.activeWindowPicker == nil)
        try #require(view.mode == .window)

        let frame = Self.displayA.frame.insetBy(dx: 100, dy: 100)
        view.setHoveredWindow(WindowTarget(id: 81, frame: frame, ownerName: "Example", title: nil))
        view.keyDown(with: try key("\r", code: 36))
        guard case .allInOne(let choice, let area, let display, _) = result else {
            Issue.record("Expected a visible-region All-In-One outcome")
            return
        }
        #expect(choice == (isText ? .text : .scroll))
        #expect(area == frame)
        #expect(display.id == Self.displayA.id)
    }

    @Test func toolbarDoesNotBlockKeyboardWindowSelection() throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        controller.begin(options: .init(allInOne: .init())) { _ in }
        let display = Self.displayA
        let view = try #require(controller.overlayView(for: display.id))
        let toolbar = view.debugToolbarFrame
        let point = CGPoint(x: display.frame.minX + toolbar.midX, y: display.frame.minY + toolbar.midY)
        try #require(view.wantsSystemCursor(at: point))
        let front = WindowTarget(id: 81, frame: display.frame, ownerName: "Front", title: nil)
        let back = WindowTarget(id: 82, frame: display.frame.insetBy(dx: 1, dy: 1), ownerName: "Back", title: nil)
        try #require(back.frame.contains(point))
        controller.injectHoverWindows([front, back])

        controller.overlayView(view, didMovePointerTo: point)
        #expect(view.highlightedWindow == nil)
        view.keyDown(with: try key("\t", code: 48))
        #expect(view.highlightedWindow?.window == front)
        view.keyDown(with: try key("\t", code: 48, modifiers: .shift))
        #expect(view.highlightedWindow?.window == back)
        view.keyDown(with: try key("\r", code: 36))
        #expect(controller.allInOneSetup?.area == back.frame)
    }

    @Test func clickingAtTheInitialPointerKeepsTheKeyboardHighlight() throws {
        let point = NSEvent.mouseLocation
        let origin = CGPoint(x: point.x - 400, y: point.y - 300)
        let display = DisplayInfo(
            id: Self.displayA.id, name: "Test", frame: CGRect(origin: origin, size: Self.displayA.frame.size),
            pixelSize: Self.displayA.pixelSize, backingScale: 2, maximumPotentialEDR: 1
        )
        let controller = OverlayController(
            layoutProvider: { DisplayLayout(displays: [display]) },
            capturer: ScreenCapturer(content: ShareableContentCache())
        )
        defer { controller.cancel() }
        controller.presentsPanels = false
        controller.freezesScreen = false
        controller.begin(options: .init(allInOne: .init())) { _ in }
        let view = try #require(controller.overlayView(for: display.id))
        let front = WindowTarget(id: 81, frame: display.frame.insetBy(dx: 100, dy: 100), ownerName: "Front", title: nil)
        let back = WindowTarget(id: 82, frame: display.frame.insetBy(dx: 140, dy: 140), ownerName: "Back", title: nil)
        controller.injectHoverWindows([front, back])
        view.keyDown(with: try key("\t", code: 48))
        view.keyDown(with: try key("\t", code: 48))
        #expect(view.highlightedWindow?.window == back)

        controller.overlayView(view, didPressAt: point)
        controller.overlayView(view, didReleaseWith: [])
        #expect(controller.allInOneSetup?.area == back.frame)
    }

    @Test func autoAndAreaOnlyStayInSyncAcrossDisplays() throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        controller.begin(options: .init(allInOne: .init())) { _ in }
        let left = try #require(controller.overlayView(for: Self.displayA.id))
        let right = try #require(controller.overlayView(for: Self.displayB.id))
        let point = CGPoint(x: 100_200, y: 300)
        let window = WindowTarget(id: 71, frame: CGRect(x: 100_150, y: 220, width: 250, height: 180), ownerName: "App", title: nil)
        controller.injectHoverWindows([window])

        controller.overlayView(left, didMovePointerTo: point)
        #expect(left.debugToolbarChoices == [.auto, .window])
        #expect(right.debugToolbarChoices == [.auto, .window])
        controller.overlayView(right, didMovePointerTo: CGPoint(x: 101_100, y: 450))
        #expect(left.debugToolbarChoices == [.auto])
        #expect(right.debugToolbarChoices == [.auto])
        controller.overlayView(left, didMovePointerTo: point)

        left.keyDown(with: try key(" ", code: 49))
        left.keyDown(with: try key(" ", code: 49, repeating: true))
        #expect(left.mode == .area)
        #expect(right.mode == .area)
        #expect(left.debugAreaOnly)
        #expect(right.debugAreaOnly)
        #expect(left.debugToolbarChoices == [.area])
        #expect(right.debugToolbarChoices == [.area])
        #expect(left.accessibilityHelp()?.contains("Press Space or click Auto") == true)
        controller.overlayView(left, didPressAt: point)
        controller.overlayView(left, didReleaseWith: [])
        #expect(controller.allInOneSetup == nil)

        left.keyDown(with: try key(" ", code: 49))
        #expect(!left.debugAreaOnly)
        #expect(!right.debugAreaOnly)
        #expect(left.debugToolbarChoices == [.auto, .window])
    }

    @Test func automaticWindowIntentLocksToAreaAndNeverReturnsWithinTheSameDrag() throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        controller.begin(options: .init(allInOne: .init())) { _ in }
        let left = try #require(controller.overlayView(for: Self.displayA.id))
        let right = try #require(controller.overlayView(for: Self.displayB.id))
        let point = CGPoint(x: 100_200, y: 300)
        let window = WindowTarget(id: 71, frame: CGRect(x: 100_150, y: 220, width: 250, height: 180), ownerName: "App", title: nil)
        controller.injectHoverWindows([window])

        controller.overlayView(left, didMovePointerTo: point)
        controller.overlayView(left, didPressAt: point)
        controller.overlayView(left, didReleaseWith: [.shift])
        controller.overlayView(left, didPressAt: point)
        controller.overlayView(left, didDragTo: CGPoint(x: 100_320, y: 260), modifiers: [])
        #expect(left.debugToolbarChoices == [.auto] && right.debugToolbarChoices == [.auto])
        controller.overlayView(left, didDragTo: point, modifiers: [])
        #expect(left.selectedWindows.isEmpty && right.selectedWindows.isEmpty)
        #expect(left.debugToolbarChoices == [.auto] && right.debugToolbarChoices == [.auto])
        controller.overlayView(left, didReleaseWith: [])
        #expect(controller.allInOneSetup == nil)
        #expect(left.debugToolbarChoices == [.auto, .window])
    }

    @Test func areaShortcutClearsPurposeAndAutoButtonRestoresAutomaticSelection() throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        controller.begin(options: .init(allInOne: .init())) { _ in }
        let view = try #require(controller.overlayView(for: Self.displayA.id))
        controller.injectHoverWindows([])
        let a = try key("a", code: 0)
        view.keyDown(with: a)
        view.keyDown(with: try key("o", code: 31))
        #expect(view.debugToolbarChoices == [.area, .text])
        view.keyDown(with: a)
        view.keyDown(with: a)
        #expect(view.debugToolbarChoices == [.area])

        let o = try key("o", code: 31)
        view.keyDown(with: o)
        view.debugClickToolbar(.auto)
        #expect(view.debugToolbarChoices == [.auto, .text])
        view.keyDown(with: try key(" ", code: 49))
        #expect(view.debugToolbarChoices == [.area, .text])
        view.debugClickToolbar(.area)
        #expect(view.debugToolbarChoices == [.area])
    }

    @Test func spaceStillSwitchesBetweenAreaAndWindowOutsideAllInOne() throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        controller.begin { _ in }
        let view = try #require(controller.overlayView(for: Self.displayA.id))
        let space = try key(" ", code: 49)
        view.keyDown(with: space)
        #expect(view.mode == .window && view.debugToolbarChoices == [.window])
        view.keyDown(with: space)
        #expect(view.mode == .area && view.debugToolbarChoices == [.area])
    }

    @Test func holdingSpaceMovesAnAllInOneDragAndReleasingSpaceResumesResizing() throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        controller.begin(options: .init(allInOne: .init())) { _ in }
        let view = try #require(controller.overlayView(for: Self.displayA.id))
        controller.injectHoverWindows([])
        controller.overlayView(view, didPressAt: CGPoint(x: 100_200, y: 200))
        controller.overlayView(view, didDragTo: CGPoint(x: 100_300, y: 280), modifiers: [])
        view.keyDown(with: try key(" ", code: 49))
        controller.overlayView(view, didDragTo: CGPoint(x: 100_340, y: 300), modifiers: [])
        view.keyUp(with: try key(" ", code: 49, type: .keyUp))
        controller.overlayView(view, didDragTo: CGPoint(x: 100_360, y: 320), modifiers: [])
        controller.overlayView(view, didReleaseWith: [])
        #expect(!view.debugAreaOnly)
        let setup = try #require(controller.allInOneSetup)
        #expect(setup.area == CGRect(x: 100_240, y: 220, width: 120, height: 100))
    }

    @Test(arguments: [false, true])
    func windowShortcutAndChipOpenTheRecordingChooser(clicksChip: Bool) throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        controller.begin(options: .init(allInOne: .init())) { _ in }
        let view = try #require(controller.overlayView(for: Self.displayA.id))
        view.keyDown(with: try key("r", code: 15))
        #expect(view.debugToolbarChoices.contains(.record))
        if clicksChip {
            view.debugClickToolbar(.window)
        } else {
            view.keyDown(with: try key("w", code: 13))
        }
        let picker = try #require(controller.activeWindowPicker)
        let back = try #require(picker.onBack)
        back()
        let restored = try #require(controller.overlayView(for: Self.displayA.id))
        #expect(restored.debugToolbarChoices.contains(.record))
    }

    @Test(arguments: [false, true])
    func leavingWindowPickerRestoresTheLockedAreaPolicy(selectsOnScreen: Bool) throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        controller.begin(options: .init(allInOne: .init())) { _ in }
        let left = try #require(controller.overlayView(for: Self.displayA.id))
        controller.overlayView(left, didChooseMode: .screenshot(nil))
        controller.overlayViewDidRequestWindowPicker(left)
        let picker = try #require(controller.activeWindowPicker)
        if selectsOnScreen {
            let selectOnScreen = try #require(picker.onSelectOnScreen)
            selectOnScreen()
            let refreshed = try #require(controller.overlayView(for: Self.displayA.id))
            #expect(refreshed.mode == .window)
            controller.overlayView(refreshed, didPressSpace: false)
        } else {
            let back = try #require(picker.onBack)
            back()
        }
        #expect(controller.activeWindowPicker == nil)
        let restored = try #require(controller.overlayView(for: Self.displayA.id))
        #expect(restored.mode == .area && restored.debugAreaOnly)
    }

    @Test func anOffPointerKeyboardHighlightCanBeConfirmedByReturnButNotAnEmptyClick() throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        controller.begin(options: .init(allInOne: .init())) { _ in }
        let view = try #require(controller.overlayView(for: Self.displayA.id))
        let empty = CGPoint(x: 100_500, y: 450)
        let frame = CGRect(x: 100_150, y: 220, width: 250, height: 180)
        controller.injectHoverWindows([WindowTarget(id: 71, frame: frame, ownerName: "App", title: nil)])
        controller.overlayView(view, didMovePointerTo: empty)
        #expect(controller.overlayView(view, cycleAutomaticWindowBackward: false))
        controller.overlayView(view, didPressAt: empty)
        controller.overlayView(view, didReleaseWith: [])
        #expect(controller.allInOneSetup == nil)
        #expect(controller.overlayView(view, cycleAutomaticWindowBackward: false))
        let enter = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        view.keyDown(with: enter)
        #expect(controller.allInOneSetup?.area == frame)
    }

    @Test func allInOneRecordingSkipsPopupMenusAndStillHighlightsOrdinaryWindows() throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        controller.begin(options: .init(allInOne: .init())) { _ in }
        let view = try #require(controller.overlayView(for: Self.displayA.id))
        let frame = CGRect(x: 100_150, y: 220, width: 250, height: 180)
        var popup = WindowTarget(id: 80, frame: frame, ownerName: "App", title: "Menu")
        popup.isPopupMenu = true
        let regular = WindowTarget(id: 81, frame: frame, ownerName: "App", title: "Window")
        controller.injectHoverWindows([popup, regular])
        controller.overlayView(view, didChooseMode: .record)

        controller.overlayView(view, didMovePointerTo: CGPoint(x: frame.midX, y: frame.midY))

        #expect(view.highlightedWindow?.window == regular)
    }

    @Test(arguments: [false, true])
    func automaticWindowSetupPassesAnExplicitTargetAndEditsConvertItToRegion(adjustsArea: Bool) throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        var outcome: OverlayController.Outcome?
        controller.begin(options: .init(allInOne: .init())) { outcome = $0 }
        let view = try #require(controller.overlayView(for: Self.displayA.id))
        let point = CGPoint(x: 100_200, y: 300)
        let frame = CGRect(x: 100_150, y: 220, width: 250, height: 180)
        let front = WindowTarget(id: 71, frame: frame, ownerName: "Front", title: nil)
        let back = WindowTarget(id: 72, frame: frame, ownerName: "Back", title: nil)
        controller.injectHoverWindows([front, back])
        controller.overlayView(view, didMovePointerTo: point)
        #expect(controller.overlayView(view, cycleAutomaticWindowBackward: false))

        controller.overlayView(view, didPressAt: point)
        controller.overlayView(view, didReleaseWith: [])
        let setup = try #require(controller.allInOneSetup)
        #expect(setup.area == frame)
        #expect(setup.setArea(AreaFrame.local(frame, on: Self.displayA)))
        if adjustsArea {
            _ = setup.debugAct("right")
            _ = setup.debugAct("left")
            #expect(setup.area == frame)
        }
        _ = setup.debugAct("return")

        switch outcome {
        case .allInOneWindows(_, let targets, let area, _, _) where !adjustsArea:
            #expect(targets == [back])
            #expect(area == frame)
        case .allInOne(_, let area, _, _) where adjustsArea:
            #expect(area == frame)
        default:
            Issue.record("Unexpected capture target")
        }
    }

    @Test func setupHandsOffTheConfirmedWindowSnapshotEvenWhenSourcePixelsChange() async throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = false
        var outcome: OverlayController.Outcome?
        controller.begin(options: .init(allInOne: .init())) { outcome = $0 }
        let original = try Self.solidFrame(on: Self.displayA, red: 1, green: 0, blue: 0)
        #expect(OverlayController.blurOccludedPreview(original.image, pixelsPerPoint: 2) != nil)
        let replacement = try Self.solidFrame(on: Self.displayA, red: 0, green: 0, blue: 1)
        var captureCount = 0
        controller.injectWindowSnapshots { sessionID, target in
            captureCount += 1
            let pixels = captureCount == 1 ? original : replacement
            let windowPixels = CapturedFrame(image: pixels.image, hdrImage: nil, displayID: pixels.displayID, frame: target.frame)
            return WindowSnapshot(
                sessionID: sessionID, target: target, frame: windowPixels,
                pictureFrame: target.frame.insetBy(dx: -24, dy: -24), pixelsPerPoint: 2, capturedAt: Date()
            )
        }
        let view = try #require(controller.overlayView(for: Self.displayA.id))
        let point = CGPoint(x: 100_720, y: 300)
        let frame = CGRect(x: 100_700, y: 220, width: 250, height: 180)
        let target = WindowTarget(id: 71, frame: frame, ownerName: "App", title: nil)
        let front = WindowTarget(id: 72, frame: frame.offsetBy(dx: 125, dy: 0), ownerName: "Front", title: nil)
        controller.injectHoverWindows([front, target])
        controller.overlayView(view, didMovePointerTo: point)
        #expect(view.highlightedWindow?.window == target)
        for _ in 0..<120 where !view.debugBlurredWindowPreviewIDs.contains(target.id) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(view.debugBlurredWindowPreviewIDs == [target.id])
        #expect(view.debugWindowPreviewOcclusion[target.id] == [front.frame.intersection(frame.insetBy(dx: -24, dy: -24))])
        controller.overlayView(view, didPressAt: point)
        controller.overlayView(view, didReleaseWith: [])
        let setup = try #require(controller.allInOneSetup)
        for _ in 0..<100 where !view.debugWindowPreviewUses(original.image) {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(view.debugWindowPreviewUses(original.image))
        #expect(view.debugWindowPreviewIsAboveDimming)
        #expect(view.debugWindowPreviewOcclusion.isEmpty)
        #expect(view.debugBlurredWindowPreviewIDs.isEmpty)
        #expect(setup.area == frame.intersection(Self.displayA.frame))
        #expect(setup.barSummary.contains("1600") && setup.barSummary.contains("1200"))
        _ = setup.debugAct("return")
        for _ in 0..<100 where outcome == nil { try await Task.sleep(for: .milliseconds(2)) }

        guard case .allInOneWindowSnapshots(let snapshots, _, let area, _, let attribution, _) = outcome else {
            Issue.record("Expected one native window snapshot")
            return
        }
        #expect(snapshots.count == 1 && snapshots.first?.frame.image === original.image)
        #expect(snapshots.first?.pictureFrame == frame.insetBy(dx: -24, dy: -24))
        #expect(captureCount == 1)
        #expect(area == frame.intersection(Self.displayA.frame))
        #expect(snapshots.first?.frame.frame == frame)
        #expect(attribution == target)
    }

    @Test func occludedWindowPreviewUsesARealBlur() throws {
        let context = try #require(CGContext(
            data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 20, y: 0, width: 20, height: 20))
        let source = try #require(context.makeImage())

        let blurred = try #require(OverlayController.blurOccludedPreview(source, pixelsPerPoint: 1))
        let frame = CapturedFrame(image: blurred, hdrImage: nil, displayID: Self.displayA.id, frame: .zero)
        let edgePixel = try #require(frame.color(atPixel: 19, 10))
        #expect(edgePixel.red > 0.1 && edgePixel.red < 0.9)
    }

    @Test func textModeReadsTheWindowPreviewThatWasShowingWhenOWasChosen() async throws {
        let controller = try makeController()
        defer { controller.cancel() }
        var outcomes: [OverlayController.Outcome] = []
        controller.begin(options: .init(allInOne: .init())) { outcomes.append($0) }
        let preview = try Self.solidFrame(on: Self.displayA, red: 0, green: 1, blue: 0)
        let target = WindowTarget(id: 81, frame: Self.displayA.frame, ownerName: "App", title: "Window")
        controller.injectWindowSnapshots { sessionID, target in
            WindowSnapshot(
                sessionID: sessionID, target: target,
                frame: CapturedFrame(image: preview.image, hdrImage: nil, displayID: Self.displayA.id, frame: target.frame),
                pictureFrame: target.frame, pixelsPerPoint: 2, capturedAt: Date()
            )
        }
        controller.injectHoverWindows([target])
        let view = try #require(controller.overlayView(for: Self.displayA.id))
        controller.overlayView(view, didMovePointerTo: CGPoint(x: 100_400, y: 300))
        for _ in 0..<120 where !view.debugWindowPreviewUses(preview.image) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(view.debugWindowPreviewUses(preview.image))

        controller.debugChooseAllInOneMode("text")
        let selection = CGRect(x: 100_100, y: 100, width: 300, height: 200)
        controller.simulateSelection(selection)

        guard case .allInOne(.text, selection, _, let frozen) = outcomes.first,
              let frozen,
              let pixel = frozen.color(atPixel: frozen.image.width / 2, frozen.image.height / 2) else {
            Issue.record("Expected the selected window preview to be handed to text recognition")
            return
        }
        #expect(pixel.green > 0.9)
        #expect(pixel.red < 0.1)
    }

    @Test(arguments: [false, true], [CGFloat(47), 80])
    func displaySizedFullscreenSnapshotStaysAtTheDisplayOrigin(freezesScreen: Bool, topInset: CGFloat) async throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = freezesScreen
        controller.begin(options: .init(allInOne: .init())) { _ in }
        let display = topInset == 47 ? Self.displayA : Self.displayB
        let view = try #require(controller.overlayView(for: display.id))
        let pixels = try Self.solidFrame(on: display, red: 1, green: 0, blue: 0)
        var frame = display.frame
        frame.size.height -= topInset
        let target = WindowTarget(id: 74, frame: frame, ownerName: "App", title: nil)
        let point = CGPoint(x: frame.midX, y: frame.midY)
        let oldPictureFrame = display.frame.offsetBy(dx: 0, dy: -topInset / 2)
        controller.injectWindowSnapshots { sessionID, target in
            let captured = CapturedFrame(image: pixels.image, hdrImage: nil, displayID: display.id, frame: target.frame)
            return WindowSnapshot(
                sessionID: sessionID, target: target, frame: captured, pictureFrame: oldPictureFrame,
                pixelsPerPoint: display.pixelsPerPoint, capturedAt: Date()
            )
        }
        controller.injectHoverWindows([target])
        for _ in 0..<100 where !controller.hasFrames { try await Task.sleep(for: .milliseconds(2)) }
        controller.overlayView(view, didMovePointerTo: point)
        #expect(view.highlightedWindow?.area == frame)
        for _ in 0..<120 where !view.debugWindowPreviewUses(pixels.image) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(view.debugWindowPreviewUses(pixels.image))
        #expect(view.debugWindowPreviewFrames == [CGRect(origin: .zero, size: display.frame.size)])
        #expect(view.highlightedWindow?.area == frame)
    }

    @Test func fullscreenPreviewKeepsTheCatalogTopEdgeWithoutChangingTheSnapshot() throws {
        let display = Self.displayA
        let pixels = try Self.solidFrame(on: display, red: 1, green: 0, blue: 0)
        let screen = display.frame
        let moved = screen.offsetBy(dx: 0, dy: -28)
        let target = WindowTarget(id: 73, frame: screen, ownerName: "App", title: nil)
        let live = CapturedFrame(image: pixels.image, hdrImage: nil, displayID: display.id, frame: moved)
        let snapshot = WindowSnapshot(
            sessionID: UUID(), target: target, frame: live, pictureFrame: moved, pixelsPerPoint: 2, capturedAt: Date()
        )
        let layout = DisplayLayout(displays: [display])
        #expect(snapshot.selectionFrame(in: layout) == screen)
        #expect(snapshot.selectionPictureFrame(in: layout) == screen)
        #expect(snapshot.pictureFrame == moved)
        #expect(snapshot.frame.frame == moved)

        let otherFrame = CGRect(x: screen.maxX, y: screen.minY, width: 100, height: 100)
        let otherTarget = WindowTarget(id: 75, frame: otherFrame, ownerName: "Other", title: nil)
        let other = WindowSnapshot(sessionID: snapshot.sessionID, target: otherTarget, frame: live,
                                   pictureFrame: otherFrame, pixelsPerPoint: 1, capturedAt: Date())
        let compositionBounds = WindowSnapshot.outputPictureFrame([other, snapshot], in: layout)
        #expect(compositionBounds == screen.union(otherFrame))
        #expect(WindowSnapshot.outputPixelSize([other, snapshot], in: layout) == CGSize(width: 1800, height: 1200))
    }

    /// `U-02`: Choosing multiple windows while All-In-One is in Record mode enters recording setup for their
    /// union area instead of ending and dropping the session.
    @Test func allInOneRecordWithMultipleWindowsEntersRecordingSetup() throws {
        let controller = try makeController()
        defer { controller.cancel() }

        var outcomes: [OverlayController.Outcome] = []
        var willSetUpCount = 0
        controller.onWillSetUpRecording = { willSetUpCount += 1 }
        controller.begin(mode: .area, purpose: .screenshot, options: .init(allInOne: .init())) { outcomes.append($0) }

        let viewA = try #require(controller.overlayView(for: Self.displayA.id))
        controller.overlayView(viewA, didChooseMode: .record)

        let first = WindowTarget(id: 1, frame: CGRect(x: 100_100, y: 100, width: 200, height: 150), ownerName: "AppA", title: "One")
        let second = WindowTarget(id: 2, frame: CGRect(x: 100_250, y: 200, width: 200, height: 150), ownerName: "AppB", title: "Two")
        let expectedUnion = first.frame.union(second.frame)

        controller.overlayView(viewA, didSelectWindows: [first, second], modifiers: [])

        #expect(controller.isActive)
        #expect(outcomes.isEmpty)
        #expect(willSetUpCount == 1)
        #expect(controller.didSetUpRecording)
        let setup = try #require(controller.recordingSetup)
        #expect(setup.target == .area(expectedUnion))

        // Confirming Record completes with `.record(.area(expectedUnion), ...)`.
        setup.debugRecord()
        #expect(!controller.isActive)
        #expect(outcomes.count == 1)
        if case .record(let target, let display, _) = outcomes.first {
            #expect(target == .area(expectedUnion))
            #expect(display == Self.displayA)
        } else {
            Issue.record("Expected .record outcome, got \(String(describing: outcomes.first))")
        }
    }

    /// `F-01`: Pressing Delete/Backspace, Space, or W in All-In-One's framed setup exits back into area
    /// selection, direct window selection, or the window picker without ending the session.
    @Test func allInOneSetupBackspaceSpaceAndWReturnToSelectionModes() async throws {
        let controller = try makeController()
        defer { controller.cancel() }

        let initialArea = CGRect(x: 100_100, y: 120, width: 320, height: 200)
        var outcomes: [OverlayController.Outcome] = []
        controller.freezesScreen = false
        controller.begin(mode: .area, purpose: .screenshot, options: .init(allInOne: .init()), choosing: initialArea) { outcomes.append($0) }

        let setup1 = try #require(controller.allInOneSetup)
        #expect(controller.isActive && outcomes.isEmpty)

        // Backspace clears the framed area and returns to free area selection across both displays.
        _ = setup1.debugAct("backspace")
        #expect(controller.isActive)
        #expect(outcomes.isEmpty)
        #expect(controller.allInOneSetup == nil)
        let viewA = try #require(controller.overlayView(for: Self.displayA.id))
        let viewB = try #require(controller.overlayView(for: Self.displayB.id))
        #expect(viewA.mode == .area && !viewA.isAnnotating)
        #expect(viewB.mode == .area && !viewB.isAnnotating)
        #expect(controller.keyDisplayID == Self.displayA.id)
        #expect(controller.firstResponder(on: Self.displayA.id) === viewA)

        // Frame an area again, then press Space to enter direct window selection mode.
        controller.simulateSelection(initialArea)
        let setup2 = try #require(controller.allInOneSetup)
        _ = setup2.debugAct("space")
        #expect(controller.isActive && outcomes.isEmpty)
        #expect(controller.allInOneSetup == nil)
        #expect(viewA.mode == .window && !viewA.isAnnotating)
        #expect(viewB.mode == .window && !viewB.isAnnotating)

        // Switch back to area, frame again, then press W to open the Window Picker.
        controller.overlayView(viewA, didSwitchTo: .area)
        controller.simulateSelection(initialArea)
        let setup3 = try #require(controller.allInOneSetup)
        _ = setup3.debugAct("w")
        #expect(controller.isActive && outcomes.isEmpty)
        #expect(controller.allInOneSetup == nil)
        #expect(controller.activeWindowPicker != nil)
    }

    /// `F-02`: Moving the pointer across displays migrates keyboard focus so display-scoped keys operate
    /// on the pointer's display, while drags and hosted setup views keep focus locked.
    @Test func movingPointerAcrossDisplaysMigratesKeyboardFocusAndRoutesKeys() async throws {
        let controller = try makeController()
        defer { controller.cancel() }

        var outcomes: [OverlayController.Outcome] = []
        controller.freezesScreen = false
        controller.begin(mode: .area, purpose: .screenshot, options: .init(allInOne: .init())) { outcomes.append($0) }

        // Wait briefly for injected frames to load onto both displays.
        for _ in 0..<50 where !controller.hasFrames {
            try await Task.sleep(for: .milliseconds(5))
        }

        let viewA = try #require(controller.overlayView(for: Self.displayA.id))
        let viewB = try #require(controller.overlayView(for: Self.displayB.id))
        #expect(controller.keyDisplayID == Self.displayA.id)
        #expect(controller.firstResponder(on: Self.displayA.id) === viewA)

        // Move pointer onto Display B: focus migrates to Display B and Display A clears its stale pointer.
        let pointOnB = CGPoint(x: 101_100, y: 250)
        controller.overlayView(viewA, didMovePointerTo: pointOnB)
        #expect(controller.keyDisplayID == Self.displayB.id)
        #expect(controller.firstResponder(on: Self.displayB.id) === viewB)
        #expect(viewA.currentPointer == nil)
        #expect(viewB.currentPointer != nil)

        // While dragging on Display B, moving onto Display A does NOT steal key focus.
        controller.overlayView(viewB, didPressAt: pointOnB)
        controller.overlayView(viewB, didMovePointerTo: CGPoint(x: 100_300, y: 250))
        #expect(controller.keyDisplayID == Self.displayB.id)
        controller.overlayViewDidResetDrag(viewB)

        // Move back onto Display B and press F: captures Display B's whole screen, not Display A's.
        controller.overlayView(viewA, didMovePointerTo: pointOnB)
        #expect(controller.keyDisplayID == Self.displayB.id)
        let pressF = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3
        ))
        viewB.keyDown(with: pressF)

        if case .allInOne(.screenshot(nil), let rect, let display, _) = outcomes.first {
            #expect(display == Self.displayB)
            #expect(rect == Self.displayB.frame)
        } else {
            Issue.record("Expected fullscreen All-In-One capture on Display B, got \(String(describing: outcomes.first))")
        }
    }

    /// `F-02`: In window mode, moving the pointer onto another display clears stale `pointer` and non-spanning
    /// `hoveredWindow` on the old display, while keeping a spanning window highlighted without late-exit flicker.
    @Test func windowModeClearsNonSpanningHoverAndPreservesSpanningWindowAcrossDisplays() throws {
        let viewA = OverlayView(display: Self.displayA)
        let viewB = OverlayView(display: Self.displayB)
        let onlyOnA = WindowTarget(id: 10, frame: CGRect(x: 100_100, y: 100, width: 300, height: 250), ownerName: "AppA", title: "Left")
        let onlyOnB = WindowTarget(id: 20, frame: CGRect(x: 101_000, y: 100, width: 300, height: 250), ownerName: "AppB", title: "Right")
        let spanning = WindowTarget(id: 30, frame: CGRect(x: 100_650, y: 350, width: 300, height: 150), ownerName: "Span", title: "Across")
        let windows = [onlyOnA, onlyOnB, spanning]

        let pointOnA = CGPoint(x: 100_200, y: 200)
        viewA.reset(pointer: pointOnA, mode: .window, windows: windows, showsToolbar: false)
        viewB.reset(pointer: pointOnA, mode: .window, windows: windows, showsToolbar: false)
        #expect(viewA.hoveredWindow == onlyOnA && viewA.currentPointer != nil)
        #expect(viewB.hoveredWindow == nil && viewB.currentPointer == nil)

        // Move onto a window exclusively on Display B: Display A clears both pointer and hoveredWindow.
        let pointOnB = CGPoint(x: 101_100, y: 200)
        viewA.movePointer(to: pointOnB)
        viewB.movePointer(to: pointOnB)
        #expect(viewA.currentPointer == nil && viewA.hoveredWindow == nil)
        #expect(viewB.currentPointer != nil && viewB.hoveredWindow == onlyOnB)

        // Move onto the spanning window on Display B: Display A keeps the spanning highlight with nil pointer.
        let pointOnSpanInB = CGPoint(x: 100_850, y: 400)
        viewA.movePointer(to: pointOnSpanInB)
        viewB.movePointer(to: pointOnSpanInB)
        #expect(viewA.currentPointer == nil && viewA.hoveredWindow == spanning)
        #expect(viewB.currentPointer != nil && viewB.hoveredWindow == spanning)

        // A late mouseExited on Display A after the pointer already moved onto Display B must not wipe the spanning hover.
        let exitEvent = try #require(NSEvent.enterExitEvent(
            with: .mouseExited, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, trackingNumber: 0, userData: nil
        ))
        viewA.mouseExited(with: exitEvent)
        #expect(viewA.hoveredWindow == spanning)
    }

    /// `F-02`: When a hosted setup view is open on Display A, pointer movement onto Display B does not steal focus.
    @Test func hostedSetupViewKeepsFocusWhenPointerMovesToAnotherDisplay() throws {
        let controller = try makeController()
        defer { controller.cancel() }

        let initialArea = CGRect(x: 100_100, y: 120, width: 320, height: 200)
        controller.freezesScreen = false
        controller.begin(mode: .area, purpose: .screenshot, options: .init(allInOne: .init()), choosing: initialArea) { _ in }

        let viewA = try #require(controller.overlayView(for: Self.displayA.id))
        let setup = try #require(controller.allInOneSetup)
        #expect(controller.keyDisplayID == Self.displayA.id)
        #expect(controller.firstResponder(on: Self.displayA.id) === setup)

        controller.overlayView(viewA, didMovePointerTo: CGPoint(x: 101_100, y: 250))
        #expect(controller.keyDisplayID == Self.displayA.id)
        #expect(controller.firstResponder(on: Self.displayA.id) === setup)
    }

    /// `U-03`: Picking an Accessibility element of a window in All-In-One mode routes into All-In-One's
    /// area setup bar instead of skipping the bar and capturing immediately.
    @Test func pickedElementInAllInOneRoutesIntoAreaSetupBar() throws {
        let controller = try makeController()
        defer { controller.cancel() }

        var outcomes: [OverlayController.Outcome] = []
        controller.freezesScreen = false
        controller.begin(mode: .area, purpose: .screenshot, options: .init(allInOne: .init())) { outcomes.append($0) }

        let viewA = try #require(controller.overlayView(for: Self.displayA.id))
        let elementFrame = CGRect(x: 100_120, y: 140, width: 240, height: 180)
        controller.overlayView(viewA, didSelectElement: elementFrame, modifiers: [])

        #expect(controller.isActive && outcomes.isEmpty)
        let setup = try #require(controller.allInOneSetup)
        #expect(setup.area == elementFrame)
    }

    /// `U-03`: Clicking "Select on Screen" in the modal Window Picker seamlessly transitions to direct
    /// on-screen window hover/click mode across all displays.
    @Test func windowPickerSelectOnScreenTransitionsToDirectWindowMode() throws {
        let controller = try makeController()
        defer { controller.cancel() }

        var outcomes: [OverlayController.Outcome] = []
        controller.freezesScreen = false
        controller.begin(mode: .windowPicker, purpose: .screenshot) { outcomes.append($0) }

        let picker = try #require(controller.activeWindowPicker)
        let switchAction = try #require(picker.onSelectOnScreen)
        switchAction()

        #expect(controller.isActive && outcomes.isEmpty)
        #expect(controller.activeWindowPicker == nil)
        let viewA = try #require(controller.overlayView(for: Self.displayA.id))
        let viewB = try #require(controller.overlayView(for: Self.displayB.id))
        #expect(viewA.mode == .window && viewB.mode == .window)
    }

    /// `F-03`: Shift-clicking windows on Display A and Display B combines both in a shared multi-window
    /// selection with consistent order badges ("1" on Display A, "2" on Display B).
    @Test func shiftClickingWindowsAcrossDisplaysCombinesBoth() throws {
        let controller = try makeController()
        defer { controller.cancel() }

        var outcomes: [OverlayController.Outcome] = []
        controller.freezesScreen = false
        controller.begin(mode: .area, purpose: .screenshot) { outcomes.append($0) }

        let winA = WindowTarget(id: 11, frame: CGRect(x: 100_100, y: 100, width: 300, height: 240), ownerName: "AppA", title: "Left")
        let winB = WindowTarget(id: 22, frame: CGRect(x: 100_950, y: 120, width: 300, height: 240), ownerName: "AppB", title: "Right")
        let viewA = try #require(controller.overlayView(for: Self.displayA.id))
        let viewB = try #require(controller.overlayView(for: Self.displayB.id))
        viewA.switchMode(to: .window, windows: [winA, winB])
        viewB.switchMode(to: .window, windows: [winA, winB])

        // Hover and Shift-click Window A on Display A.
        controller.overlayView(viewA, didMovePointerTo: CGPoint(x: 100_200, y: 200))
        #expect(viewA.hoveredWindow == winA)
        let shiftClick = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: CGPoint(x: 200, y: 200), modifierFlags: .shift, timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        viewA.mouseUp(with: shiftClick)
        #expect(viewA.selectedWindows == [winA] && viewB.selectedWindows == [winA])
        #expect(viewA.debugSelectedWindowBadges == ["1"] && viewB.debugSelectedWindowBadges.isEmpty)

        // Move onto Display B and Shift-click Window B.
        controller.overlayView(viewA, didMovePointerTo: CGPoint(x: 101_050, y: 200))
        #expect(viewB.hoveredWindow == winB)
        viewB.mouseUp(with: shiftClick)
        #expect(viewA.selectedWindows == [winA, winB] && viewB.selectedWindows == [winA, winB])
        #expect(viewA.debugSelectedWindowBadges == ["1"] && viewB.debugSelectedWindowBadges == ["2"])

        // Confirm with an unshifted click on Display B -> ends with both windows.
        let confirmClick = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: CGPoint(x: 250, y: 200), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        viewB.mouseUp(with: confirmClick)
        #expect(!controller.isActive && outcomes.count == 1)
        if case .windows(let targets, _) = outcomes.first {
            #expect(targets == [winA, winB])
        } else {
            Issue.record("Expected .windows([winA, winB]), got \(String(describing: outcomes.first))")
        }
    }

    /// `M-04`: `L` recalls the last area in `.record` and `.scroll` sessions, and Annotate Area's
    /// Tab sizing bar labels its primary action "Annotate".
    @Test func lastAreaWorksInRecordAndScrollAndAnnotateSizingUsesAnnotateLabel() async throws {
        let recalled = CGRect(x: 100_120, y: 120, width: 320, height: 200)

        // Record session recalls last area into RecordingSetupView.
        do {
            let controller = try makeController()
            defer { controller.cancel() }
            controller.freezesScreen = false
            controller.lastArea = recalled
            controller.begin(mode: .area, purpose: .record) { _ in }
            let viewA = try #require(controller.overlayView(for: Self.displayA.id))
            controller.overlayViewDidRequestLastArea(viewA)
            let setup = try #require(controller.recordingSetup)
            #expect(setup.target == .area(recalled))
        }

        // Scroll session recalls last area into ScrollingSetupView.
        do {
            let controller = try makeController()
            defer { controller.cancel() }
            controller.freezesScreen = false
            controller.lastArea = recalled
            controller.begin(mode: .area, purpose: .scroll) { _ in }
            let viewA = try #require(controller.overlayView(for: Self.displayA.id))
            controller.overlayViewDidRequestLastArea(viewA)
            let setup = try #require(controller.scrollingSetup)
            #expect(setup.area == recalled)
        }

        // Annotate Area always freezes the screen (hasInput becomes true once the first frame loads)
        // and labels its sizing bar's primary action "Annotate" instead of "Capture".
        do {
            let controller = try makeController()
            defer { controller.cancel() }
            controller.lastArea = recalled
            controller.begin(mode: .area, purpose: .annotate) { _ in }
            for _ in 0..<50 where !controller.hasFrames {
                try await Task.sleep(for: .milliseconds(5))
            }
            let viewA = try #require(controller.overlayView(for: Self.displayA.id))
            controller.overlayViewDidRequestLastArea(viewA)
            let setup = try #require(controller.allInOneSetup)
            #expect(setup.primaryActionTitle == "Annotate")
        }
    }
}
#endif
