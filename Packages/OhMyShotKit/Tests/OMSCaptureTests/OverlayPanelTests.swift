import AppKit
import CoreGraphics
import OMSCore
import Testing
@testable import OMSCapture

@MainActor
struct OverlayPanelTests {
    private func solidFrame(on display: DisplayInfo) throws -> CapturedFrame {
        let width = Int(display.pixelSize.width)
        let height = Int(display.pixelSize.height)
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return CapturedFrame(image: try #require(context.makeImage()), hdrImage: nil, displayID: display.id, frame: display.frame)
    }

    @Test func joinsTheActiveFullscreenAppSpace() {
        let panel = OverlayPanel(frame: CGRect(x: 0, y: 0, width: 100, height: 100))

        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.canJoinAllApplications))
        #expect(!panel.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    @Test func beginRefreshesEveryDisplayPanelBeforeEachSelection() throws {
        let displays = [CGPoint.zero, CGPoint(x: 800, y: 0), CGPoint(x: 0, y: 600)].enumerated().map { index, origin in
            DisplayInfo(id: CGDirectDisplayID(index + 1), name: "Display \(index + 1)",
                        frame: CGRect(origin: origin, size: CGSize(width: 800, height: 600)),
                        pixelSize: CGSize(width: 800, height: 600), backingScale: 1, maximumPotentialEDR: 1)
        }
        let controller = OverlayController(
            layoutProvider: { DisplayLayout(displays: displays) },
            capturer: ScreenCapturer(content: ShareableContentCache())
        )
        controller.presentsPanels = false
        controller.freezesScreen = false
        defer { controller.cancel() }

        controller.prepare()
        let prepared = try displays.map { try #require(controller.debugPanel(for: $0.id)) }
        let frames = try Dictionary(uniqueKeysWithValues: displays.map { ($0.id, try solidFrame(on: $0)) })
        controller.injectedFrames = frames
        controller.begin(mode: .area, purpose: .screenshot) { _ in }
        let first = try displays.map { try #require(controller.debugPanel(for: $0.id)) }

        controller.cancel()
        controller.injectedFrames = frames
        controller.begin(mode: .area, purpose: .screenshot) { _ in }
        let second = try displays.map { try #require(controller.debugPanel(for: $0.id)) }

        for index in displays.indices {
            #expect(prepared[index] !== first[index])
            #expect(first[index] !== second[index])
            #expect(second[index].frame == displays[index].frame)
        }
    }

    @Test(arguments: [CGPoint.zero, CGPoint(x: 800, y: -300)])
    func keepsFullscreenFrameWhenTheTopBandChanges(origin: CGPoint) {
        let display = DisplayInfo(id: 1, name: "Display", frame: CGRect(origin: origin, size: .init(width: 800, height: 600)),
                                  pixelSize: .init(width: 1600, height: 1200), backingScale: 2, maximumPotentialEDR: 1)
        let full = WindowTarget(id: 42, frame: display.frame, ownerName: "Chrome", title: nil, pid: 7)
        var pageFrame = full.frame
        pageFrame.size.height -= 47
        let page = WindowTarget(id: 42, frame: pageFrame, ownerName: "Chrome", title: nil, pid: 7)
        let moved = WindowTarget(id: 42, frame: pageFrame.offsetBy(dx: 4, dy: 0), ownerName: "Chrome", title: nil, pid: 7)
        let replaced = WindowTarget(id: 42, frame: pageFrame, ownerName: "Chrome", title: nil, pid: 8)

        #expect(OverlayController.remainsFullscreenAfterTopInsetChange(full, among: [page], on: display))
        #expect(OverlayController.remainsFullscreenAfterTopInsetChange(page, among: [full], on: display))
        #expect(!OverlayController.remainsFullscreenAfterTopInsetChange(full, among: [], on: display))
        #expect(!OverlayController.remainsFullscreenAfterTopInsetChange(full, among: [moved], on: display))
        #expect(!OverlayController.remainsFullscreenAfterTopInsetChange(full, among: [replaced], on: display))
    }
}
