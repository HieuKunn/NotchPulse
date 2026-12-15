import Vision
import CoreGraphics

struct DeviceBezelObservation {
    /// Largest device-plausible rectangle found this frame, same pixel space as `DetectedFace.boundingBox`.
    let rectangle: CGRect?
    /// Fraction of the face's bounding box area that falls inside `rectangle`.
    let faceOverlapFraction: CGFloat?

    nonisolated static let none = DeviceBezelObservation(rectangle: nil, faceOverlapFraction: nil)
}

enum NotchPulseDeviceBezelDetector {
    /// Estimates matching Glance — avoids false positive detection from room furniture / monitors.
    private static func makeRequest() -> VNDetectRectanglesRequest {
        let request = VNDetectRectanglesRequest()
        request.minimumConfidence = 0.6
        // Fraction of image area, not width/height.
        request.minimumSize = 0.15
        request.maximumObservations = 3
        // Covers phone-in-portrait (0.35) through near-square tablet crop (1.0).
        request.minimumAspectRatio = 0.35
        request.maximumAspectRatio = 1.0
        // Generous so a phone held at a slight angle still registers.
        request.quadratureTolerance = 30

        return request
    }

    /// Synchronous and CPU-bound — call from a background task, same as `NotchPulseFaceDetector.detectFaces`.
    static func detect(in image: CGImage, faceBoundingBox: CGRect) -> DeviceBezelObservation {
        let request = makeRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil,
              let results = request.results, !results.isEmpty
        else { return .none }

        let imageSize = CGSize(width: image.width, height: image.height)
        let faceArea = faceBoundingBox.width * faceBoundingBox.height
        guard faceArea > 0 else { return .none }

        // Filter out room-scale background rectangles (windows, doors, wall panels, large monitors)
        // that span almost the whole frame or dwarf the face, and pick the candidate with the
        // highest face overlap (a handheld phone/tablet displaying the face).
        let candidates = results
            .map { NotchPulseFaceDetector.convertToImageSpace($0.boundingBox, imageSize: imageSize) }
            .filter { rect in
                let widthRatio = rect.width / max(imageSize.width, 1)
                let heightRatio = rect.height / max(imageSize.height, 1)
                let rectArea = rect.width * rect.height
                return widthRatio < 0.85 && heightRatio < 0.85 && rectArea <= faceArea * 12.0
            }

        guard let best = candidates.max(by: { lhs, rhs in
            let lInt = lhs.intersection(faceBoundingBox)
            let rInt = rhs.intersection(faceBoundingBox)
            return (lInt.width * lInt.height) < (rInt.width * rInt.height)
        }) else {
            return .none
        }

        let intersection = best.intersection(faceBoundingBox)
        let overlap = (intersection.width * intersection.height) / faceArea
        return DeviceBezelObservation(rectangle: best, faceOverlapFraction: overlap)
    }
}
