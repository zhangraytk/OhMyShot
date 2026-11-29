import CoreGraphics
import Foundation
import Testing
@testable import OMSCapture

@MainActor
struct PopupWindowPixelsTests {
    @Test(arguments: [1, 2], [UInt8(255), UInt8(120)])
    func smallMenuWithWideShadow(scale: Int, menuAlpha: UInt8) throws {
        let pictureFrame = CGRect(x: -300, y: 50, width: 166, height: 168)
        let image = try makeImage(width: 166 * scale, height: 168 * scale, usesBGRA: scale == 2) { x, y in
            let menu = (74 * scale..<85 * scale).contains(x) && (77 * scale..<86 * scale).contains(y)
            // A rounded corner inside the crop keeps its original low alpha.
            if menu && x == 74 * scale && y == 77 * scale { return 39 }
            if menu { return menuAlpha }
            // A stray high-alpha pixel and a thin streak cannot pull out the bounds.
            if (x == 1 && y == 3) || (x == 3 && y > 10 && y < 22) { return 255 }
            return x < 10 || y < 10 ? 0 : 119
        }

        let expected = CGRect(x: -226, y: 132, width: 11, height: 9)
        #expect(PopupWindowPixels.contentFrame(in: image, pictureFrame: pictureFrame) == expected)

        let target = WindowTarget(id: 20, frame: pictureFrame, ownerName: "Menu", title: nil, pid: 10)
        let snapshot = WindowSnapshot(
            sessionID: UUID(), target: target,
            frame: CapturedFrame(image: image, hdrImage: image, displayID: 3, frame: pictureFrame.insetBy(dx: 5, dy: 5)),
            pictureFrame: pictureFrame, pixelsPerPoint: CGFloat(scale), capturedAt: Date()
        )
        let cropped = try #require(PopupWindowPixels.croppedSnapshot(snapshot))
        #expect(cropped.pictureFrame == expected)
        #expect(cropped.frame.frame == expected)
        #expect(cropped.frame.image.width == 11 * scale)
        #expect(cropped.frame.image.height == 9 * scale)
        #expect(cropped.frame.hdrImage?.width == 11 * scale)
        #expect(cropped.frame.hdrImage?.height == 9 * scale)
        #expect(cropped.frame.displayID == snapshot.frame.displayID)
        #expect(cropped.sessionID == snapshot.sessionID)
        #expect(cropped.target == target)
        #expect(cropped.capturedAt == snapshot.capturedAt)
        #expect(cropped.pixelsPerPoint == snapshot.pixelsPerPoint)
        #expect(try alpha(atX: 0, y: 0, in: cropped.frame.image) == 39)
        #expect(try alpha(atX: 1, y: 0, in: cropped.frame.image) == menuAlpha)
    }

    @Test func rejectsImagesWithoutReliableCropBounds() throws {
        let frame = CGRect(x: 0, y: 0, width: 20, height: 20)
        let opaque = try makeImage(hasAlpha: false) { _, _ in 255 }
        let belowThreshold = try makeImage { _, _ in 119 }
        let fullFrame = try makeImage { _, _ in 255 }
        let sparse = try makeImage { x, y in
            let first = (2..<5).contains(x) && (2..<5).contains(y)
            let second = (15..<18).contains(x) && (15..<18).contains(y)
            return first || second ? 255 : 0
        }
        for image in [opaque, belowThreshold, fullFrame, sparse] {
            #expect(PopupWindowPixels.contentFrame(in: image, pictureFrame: frame) == nil)
        }
    }

    @Test func selectionProcessesNativeRetryAndKeepsFallbackMapping() async throws {
        let image = try makeImage { x, y in (5..<15).contains(x) && (5..<15).contains(y) ? 180 : 10 }
        let frame = CGRect(x: -40, y: 60, width: 20, height: 20)
        var menu = WindowTarget(id: 31, frame: frame, ownerName: "Menu", title: nil, pid: 10)
        menu.isPopupMenu = true
        menu.hasPaddedPopupBounds = true
        let sessionID = UUID()
        let capture = WindowSnapshot(
            sessionID: sessionID, target: menu,
            frame: CapturedFrame(image: image, hdrImage: nil, displayID: 3, frame: frame),
            pictureFrame: frame, pixelsPerPoint: 1, capturedAt: Date()
        )
        let native = try await OverlayController.captureSelectionSnapshot(
            menu, sessionID: sessionID, native: { _ in capture }, pregrab: { nil },
            fallback: { Issue.record("Native success must take precedence"); return nil }
        )
        #expect(native.pictureFrame == CGRect(x: -35, y: 65, width: 10, height: 10))

        let crop = WindowSnapshot(
            sessionID: native.sessionID, target: native.target, frame: native.frame, pictureFrame: native.pictureFrame,
            pixelsPerPoint: native.pixelsPerPoint, capturedAt: native.capturedAt, isFrozenDisplayCrop: true
        )
        let nextID = UUID()
        let recovered = try await OverlayController.captureSelectionSnapshot(
            menu, sessionID: nextID, native: { _ in throw CaptureError.emptyResult }, pregrab: { nil },
            fallback: { crop }
        )
        #expect(recovered.sessionID == nextID)
        #expect(recovered.isFrozenDisplayCrop)
        #expect(recovered.frame.image === native.frame.image)
        #expect(recovered.pictureFrame == native.pictureFrame)
        #expect(recovered.capturedAt == native.capturedAt)
    }

    private func makeImage(
        width: Int = 20, height: Int = 20, hasAlpha: Bool = true, usesBGRA: Bool = false,
        alpha: (Int, Int) -> UInt8
    ) throws -> CGImage {
        var bytes = Data(count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                bytes[(y * width + x) * 4 + 3] = alpha(x, y)
            }
        }
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let alphaInfo: CGImageAlphaInfo = hasAlpha ? (usesBGRA ? .premultipliedFirst : .premultipliedLast) : .noneSkipLast
        let byteOrder: CGBitmapInfo = usesBGRA ? .byteOrder32Little : .byteOrder32Big
        return try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: alphaInfo.rawValue | byteOrder.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    private func alpha(atX x: Int, y: Int, in image: CGImage) throws -> UInt8 {
        let pixel = try #require(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        let context = try #require(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let data = try #require(context.data)
        return data.assumingMemoryBound(to: UInt8.self)[3]
    }
}
