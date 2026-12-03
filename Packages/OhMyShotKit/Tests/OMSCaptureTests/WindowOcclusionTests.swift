import CoreGraphics
import Foundation
import OMSCore
import Testing
@testable import OMSCapture

struct WindowOcclusionTests {
    private func image(width: Int, height: Int, alpha: (Int, Int) -> UInt8) -> CGImage {
        let bytes: [UInt8] = (0..<height).flatMap { y in
            (0..<width).flatMap { x -> [UInt8] in [0, 0, 0, alpha(x, y)] }
        }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4 * width,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    @Test func completelyTransparentSnapshotIsNonOccluding() throws {
        let frame = CGRect(x: 10, y: 20, width: 8, height: 8)
        let mask = try #require(WindowAlphaMask(image: image(width: 8, height: 8) { _, _ in 0 }, frame: frame, scale: 1))
        #expect(WindowOcclusionClassifier.assess(mask) == .nonOccluding)
    }

    @Test func roundedTransparentCornersDoNotHideVisibleWindow() throws {
        let frame = CGRect(x: 10, y: 20, width: 8, height: 8)
        let mask = try #require(WindowAlphaMask(image: image(width: 8, height: 8) { x, y in
            (x == 0 && y == 0) || (x == 7 && y == 0) || (x == 0 && y == 7) || (x == 7 && y == 7) ? 0 : 255
        }, frame: frame, scale: 1))
        #expect(WindowOcclusionClassifier.assess(mask) == .occluding)
    }

    @Test(arguments: [UInt8(1), 64, 255])
    func anyNonzeroAlphaKeepsPartiallyTransparentWindowOccluding(alpha: UInt8) throws {
        let frame = CGRect(x: 10, y: 20, width: 8, height: 8)
        let mask = try #require(WindowAlphaMask(image: image(width: 8, height: 8) { _, _ in alpha }, frame: frame, scale: 1))
        #expect(WindowOcclusionClassifier.assess(mask) == .occluding)
    }

    @Test func mostlyTransparentWindowWithSmallVisibleControlStillOccludes() throws {
        let frame = CGRect(x: 10, y: 20, width: 100, height: 80)
        let mask = try #require(WindowAlphaMask(image: image(width: 100, height: 80) { x, y in
            x < 4 && y < 4 ? 255 : 0
        }, frame: frame, scale: 1))
        #expect(WindowOcclusionClassifier.assess(mask) == .occluding)
    }

    @Test func cacheMissOrUnmappableMaskIsUnknown() {
        #expect(WindowOcclusionClassifier.assess(nil) == .unknown)
        let frame = CGRect(x: 0, y: 0, width: 5120, height: 230)
        let target = WindowTarget(id: 521, frame: frame, ownerName: "Any app", title: nil, pid: 712)
        let snapshotFrame = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let image = self.image(width: 5120, height: 2880) { _, _ in 0 }
        let snapshot = WindowSnapshot(
            sessionID: UUID(), target: target,
            frame: CapturedFrame(image: image, hdrImage: nil, displayID: 1, frame: snapshotFrame),
            pictureFrame: snapshotFrame, pixelsPerPoint: 2, capturedAt: Date()
        )
        #expect(!WindowOcclusionClassifier.geometryMatches(snapshot, target: target, in: DisplayLayout(displays: [])))
        let moved = WindowTarget(id: target.id, frame: frame.offsetBy(dx: 0, dy: 10), ownerName: "Any app", title: nil, pid: 712)
        #expect(!WindowOcclusionClassifier.geometryMatches(snapshot, target: moved, in: DisplayLayout(displays: [])))
    }

    @Test func rapidSwitchCannotReuseThePreviousWindowsSnapshot() {
        let frame = CGRect(x: 40, y: 50, width: 80, height: 60)
        let first = WindowTarget(id: 41, frame: frame, ownerName: "Window A", title: nil, pid: 501)
        let second = WindowTarget(id: 42, frame: frame, ownerName: "Window B", title: nil, pid: 502)
        let image = self.image(width: 80, height: 60) { _, _ in 255 }
        let snapshot = WindowSnapshot(
            sessionID: UUID(), target: first,
            frame: CapturedFrame(image: image, hdrImage: nil, displayID: 1, frame: frame),
            pictureFrame: frame, pixelsPerPoint: 1, capturedAt: Date()
        )
        #expect(WindowOcclusionClassifier.geometryMatches(snapshot, target: first, in: DisplayLayout(displays: [])))
        #expect(!WindowOcclusionClassifier.geometryMatches(snapshot, target: second, in: DisplayLayout(displays: [])))
    }
}
