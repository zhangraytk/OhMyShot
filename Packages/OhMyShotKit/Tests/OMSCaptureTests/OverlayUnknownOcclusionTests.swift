import AppKit
import CoreGraphics
import OMSCore
import Testing
@testable import OMSCapture

#if DEBUG
@MainActor
struct OverlayUnknownOcclusionTests: OverlayControllerTestSupport {
    @Test func uncachedFrontWindowKeepsTheFrozenDesktopAndCaptureEligibility() async throws {
        let controller = try makeController()
        defer { controller.cancel() }
        controller.freezesScreen = true
        controller.disablesStartupWatchdogForTesting = true
        let (frames, presented) = AsyncStream<CGDirectDisplayID>.makeStream()
        defer { presented.finish() }
        controller.injectedFramePresented = { presented.yield($0) }
        var outcome: OverlayController.Outcome?
        controller.begin(options: .init(allInOne: .init())) { outcome = $0 }
        var frameIterator = frames.makeAsyncIterator()
        #expect(await frameIterator.next() == Self.displayA.id)

        let original = try Self.solidFrame(on: Self.displayA, red: 0, green: 0, blue: 1)
        let replacement = try Self.solidFrame(on: Self.displayA, red: 0, green: 1, blue: 0)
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
        let point = CGPoint(x: 100_220, y: 300)
        let frame = CGRect(x: 100_200, y: 220, width: 250, height: 180)
        let target = WindowTarget(id: 71, frame: frame, ownerName: "App", title: nil)
        let front = WindowTarget(id: 72, frame: frame.offsetBy(dx: 125, dy: 0), ownerName: "Front", title: nil)
        controller.injectHoverWindows([front, target])
        controller.overlayView(view, didMovePointerTo: point)
        #expect(view.highlightedWindow?.window == target)
        try await waitUntil(120, interval: .milliseconds(5)) { view.debugWindowPreviewCount > 0 }
        #expect(view.debugBlurredWindowPreviewIDs.isEmpty)
        #expect(view.debugWindowPreviewOcclusion[target.id] == nil)
        #expect(view.debugWindowPreviewUncertainOcclusion[target.id] == [front.frame.intersection(frame.insetBy(dx: -24, dy: -24))])
        #expect(view.debugWindowPreviewAlpha(at: CGPoint(x: 100_400, y: 300)) == 0)
        #expect(view.debugWindowPreviewAlpha(at: CGPoint(x: 100_250, y: 300)) == 1)

        controller.overlayView(view, didPressAt: point)
        controller.overlayView(view, didReleaseWith: [])
        let setup = try #require(controller.allInOneSetup)
        #expect(view.debugWindowPreviewIsAboveDimming)
        #expect(view.debugWindowPreviewOcclusion.isEmpty)
        #expect(view.debugWindowPreviewUncertainOcclusion.isEmpty)
        #expect(view.debugBlurredWindowPreviewIDs.isEmpty)
        #expect(setup.area == frame.intersection(Self.displayA.frame))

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
}
#endif
