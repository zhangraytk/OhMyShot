import CoreGraphics

/// A bit per source pixel. Keep partial opacity hittable, including translucent panels and antialiased edges.
nonisolated struct WindowAlphaMask: Sendable {
    private let width: Int
    private let height: Int
    private let pixels: [UInt8]

    init?(image: CGImage, frame: CGRect, scale: CGFloat) {
        width = image.width
        height = image.height
        // A shadow, letterbox, or stale resize cannot be mapped over the bare window bounds.
        guard scale.isFinite, scale > 0, frame.width > 0, frame.height > 0,
              abs(CGFloat(width) - frame.width * scale) <= 1,
              abs(CGFloat(height) - frame.height * scale) <= 1 else { return nil }
        let (count, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, count > 0, count <= 32 * 1024 * 1024,
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
              ), let data = context.data else { return nil }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let alpha = data.assumingMemoryBound(to: UInt8.self)
        let rowBytes = context.bytesPerRow
        var bits = [UInt8](repeating: 0, count: (count + 7) / 8)
        for y in 0..<height {
            for x in 0..<width where alpha[y * rowBytes + 4 * x + 3] != 0 {
                let index = y * width + x
                bits[index / 8] |= 1 << (index % 8)
            }
        }
        pixels = bits
    }

    var byteCount: Int { pixels.count }

    func contains(_ point: CGPoint, in frame: CGRect) -> Bool {
        guard frame.contains(point) else { return false }
        let x = min(width - 1, Int((point.x - frame.minX) / frame.width * CGFloat(width)))
        // AppKit coordinates start at the bottom, bitmap rows at the top.
        let y = height - 1 - min(height - 1, Int((point.y - frame.minY) / frame.height * CGFloat(height)))
        let index = y * width + x
        return pixels[index / 8] & (1 << (index % 8)) != 0
    }
}

@MainActor
final class WindowPointerHitTester {
    private nonisolated struct Key: Hashable {
        let id: CGWindowID
        let pid: pid_t?
        let frame: CGRect

        init(_ target: WindowTarget) {
            id = target.id
            pid = target.pid
            frame = target.frame
        }
    }

    private let store: WindowSnapshotStore
    private let cachedSnapshot: (WindowTarget) -> WindowSnapshot?
    private let didResolve: () -> Void
    private var masks: [Key: WindowAlphaMask] = [:]
    private var unavailable: Set<Key> = []
    private var remainingBytes = 32 * 1024 * 1024
    private var pending: Task<Void, Never>?

    init(
        store: WindowSnapshotStore, cachedSnapshot: @escaping (WindowTarget) -> WindowSnapshot? = { _ in nil },
        didResolve: @escaping () -> Void
    ) {
        self.store = store
        self.cachedSnapshot = cachedSnapshot
        self.didResolve = didResolve
    }

    func hits(_ target: WindowTarget, at point: CGPoint) -> Bool {
        guard target.frame.contains(point) else { return false }
        let key = Key(target)
        if let mask = masks[key] { return mask.contains(point, in: target.frame) }
        if pending == nil, remainingBytes > 0, !unavailable.contains(key) {
            pending = Task { [weak self, store] in
                let snapshot: WindowSnapshot?
                if let cached = self?.cachedSnapshot(target), cached.frame.frame == target.frame {
                    snapshot = cached
                } else if target.hasPaddedPopupBounds {
                    snapshot = nil
                } else {
                    snapshot = try? await store.snapshot(for: target, priority: .prefetch)
                }
                let mask: WindowAlphaMask?
                if let snapshot, snapshot.frame.frame == target.frame, !Task.isCancelled {
                    mask = await Task.detached(priority: .userInitiated) {
                        WindowAlphaMask(image: snapshot.frame.image, frame: snapshot.frame.frame, scale: snapshot.pixelsPerPoint)
                    }.value
                } else {
                    mask = nil
                }
                guard let self, !Task.isCancelled else { return }
                pending = nil
                store.discardUnpinned()
                if let mask, mask.byteCount <= remainingBytes {
                    masks[key] = mask
                    remainingBytes -= mask.byteCount
                } else {
                    unavailable.insert(key)
                }
                didResolve()
            }
        }
        // A padded menu's WindowServer rectangle also contains its shadow. Only a resolved
        // menu body can take pointer hits; keyboard cycling and the chooser still list the menu.
        return !target.isElevatedDisplayCovering && !target.hasPaddedPopupBounds
    }

    func close() {
        pending?.cancel()
        store.close()
    }
}
