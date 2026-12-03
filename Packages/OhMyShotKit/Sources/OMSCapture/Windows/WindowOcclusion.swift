import CoreGraphics
import Foundation
import OMSCore
import OSLog

enum WindowOcclusionAssessment: String, Sendable {
    case occluding
    case nonOccluding
    case unknown
}

enum WindowOcclusionClassifier {
    static func geometryMatches(_ snapshot: WindowSnapshot, target: WindowTarget, in layout: DisplayLayout) -> Bool {
        guard snapshot.target.id == target.id, snapshot.target.pid == target.pid,
              snapshot.target.frame == target.frame else { return false }

        let picture = snapshot.selectionPictureFrame(in: layout)
        let image = snapshot.frame.image
        let scale = snapshot.pixelsPerPoint
        return abs(picture.minX - target.frame.minX) <= 1
            && abs(picture.minY - target.frame.minY) <= 1
            && abs(picture.width - target.frame.width) <= 1
            && abs(picture.height - target.frame.height) <= 1
            && scale.isFinite && scale > 0
            && abs(CGFloat(image.width) - target.frame.width * scale) <= 1
            && abs(CGFloat(image.height) - target.frame.height * scale) <= 1
    }

    static func assess(_ mask: WindowAlphaMask?) -> WindowOcclusionAssessment {
        guard let mask else { return .unknown }
        return mask.hasVisiblePixels ? .occluding : .nonOccluding
    }
}

@MainActor
final class WindowOcclusionResolver {
    private struct CacheEntry {
        let pid: pid_t?
        let source: ObjectIdentifier
        let assessment: WindowOcclusionAssessment
    }

    private struct Job {
        let id: UUID
        let source: ObjectIdentifier
        let task: Task<Void, Never>
    }

    private let snapshotFor: (WindowTarget) -> WindowSnapshot?
    private let isCurrentTarget: (WindowTarget) -> Bool
    private let didResolve: () -> Void
    private var cache: [CGWindowID: CacheEntry] = [:]
    private var jobs: [CGWindowID: Job] = [:]
    private var loggedUnknown: Set<CGWindowID> = []

    init(
        snapshot: @escaping (WindowTarget) -> WindowSnapshot?,
        isCurrentTarget: @escaping (WindowTarget) -> Bool,
        didResolve: @escaping () -> Void
    ) {
        snapshotFor = snapshot
        self.isCurrentTarget = isCurrentTarget
        self.didResolve = didResolve
    }

    func assessment(for target: WindowTarget, in layout: DisplayLayout) -> WindowOcclusionAssessment {
        guard let cachedSnapshot = snapshotFor(target) else {
            logUnknown(target, reason: "cache-miss")
            return .unknown
        }
        let source = ObjectIdentifier(cachedSnapshot.frame.image)
        guard WindowOcclusionClassifier.geometryMatches(cachedSnapshot, target: target, in: layout) else {
            jobs.removeValue(forKey: target.id)?.task.cancel()
            cache.removeValue(forKey: target.id)
            let reason = "geometry-mismatch window=\(NSStringFromRect(target.frame)) picture=\(NSStringFromRect(cachedSnapshot.selectionPictureFrame(in: layout))) pixels=\(cachedSnapshot.frame.image.width)x\(cachedSnapshot.frame.image.height) scale=\(cachedSnapshot.pixelsPerPoint)"
            logUnknown(target, reason: reason)
            return .unknown
        }
        if let entry = cache[target.id], entry.pid == target.pid, entry.source == source {
            return entry.assessment
        }
        guard jobs[target.id]?.source != source else { return .unknown }

        jobs.removeValue(forKey: target.id)?.task.cancel()
        let jobID = UUID()
        let image = cachedSnapshot.frame.image
        let frame = cachedSnapshot.selectionPictureFrame(in: layout)
        let scale = cachedSnapshot.pixelsPerPoint
        let task = Task { [weak self] in
            let mask = await Task.detached(priority: .utility) {
                WindowAlphaMask(image: image, frame: frame, scale: scale)
            }.value
            guard let self else { return }
            guard jobs[target.id]?.id == jobID else {
                Log.capture.debug("Capture-flow occlusion async target=\(target.id, privacy: .public) result=stale action=discard")
                return
            }
            jobs[target.id] = nil
            guard isCurrentTarget(target), let current = snapshotFor(target), current.frame.image === image else {
                Log.capture.debug("Capture-flow occlusion async target=\(target.id, privacy: .public) result=stale action=discard reason=target-or-snapshot-changed")
                didResolve()
                return
            }
            let result = WindowOcclusionClassifier.assess(mask)
            loggedUnknown.remove(target.id)
            cache[target.id] = CacheEntry(pid: target.pid, source: source, assessment: result)
            Log.capture.info(
                "Capture-flow occlusion async target=\(target.id, privacy: .public) source=\(String(describing: source), privacy: .public) result=\(result.rawValue, privacy: .public) maskBytes=\(mask?.byteCount ?? 0, privacy: .public)"
            )
            didResolve()
        }
        jobs[target.id] = Job(id: jobID, source: source, task: task)
        loggedUnknown.remove(target.id)
        Log.capture.debug("Capture-flow occlusion async target=\(target.id, privacy: .public) source=\(String(describing: source), privacy: .public) action=start")
        return .unknown
    }

    func assess(_ targets: [WindowTarget], in layout: DisplayLayout) -> (occluding: [WindowTarget], unknown: [String]) {
        var occluding: [WindowTarget] = []
        var unknown: [String] = []
        for target in targets {
            switch assessment(for: target, in: layout) {
            case .occluding:
                occluding.append(target)
            case .nonOccluding:
                continue
            case .unknown:
                unknown.append("id=\(target.id),pid=\(target.pid ?? 0),frame=\(NSStringFromRect(target.frame))")
            }
        }
        return (occluding, unknown)
    }

    func cancelJobs(except windowIDs: Set<CGWindowID>) {
        for id in Array(jobs.keys) where !windowIDs.contains(id) {
            jobs.removeValue(forKey: id)?.task.cancel()
        }
    }

    func reset() {
        for job in jobs.values { job.task.cancel() }
        jobs.removeAll()
        cache.removeAll()
        loggedUnknown.removeAll()
    }

    private func logUnknown(_ target: WindowTarget, reason: String) {
        guard loggedUnknown.insert(target.id).inserted else { return }
        Log.capture.debug("Capture-flow occlusion target=\(target.id, privacy: .public) result=unknown reason=\(reason, privacy: .public)")
    }
}
