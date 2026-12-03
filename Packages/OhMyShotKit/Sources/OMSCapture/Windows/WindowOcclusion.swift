import CoreGraphics
import OMSCore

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
