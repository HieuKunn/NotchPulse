import CoreGraphics

enum NotchPulseGlareCueExtractor {
    /// Near-white, near-gray pixel — signature of a direct specular highlight vs. a bright colored surface.
    /// Tuned to 242 / ±8 so clipped glass/screen glare registers strongly while normally lit forehead skin
    /// under a bright Mac display doesn't falsely trip when looking straight ahead.
    private static let specularLumaFloor: Float = 242
    private static let specularChromaTolerance: Float = 8

    /// Coarse on purpose — just distinguishes "one blob" from "many scattered points".
    private static let clusterGridSize = 8

    /// `NotchPulseCamera.renderCrop` expands the face box by 15% on each side for bezel context.
    /// Inset back to the inner face region so white walls, windows, or lamps behind the head
    /// aren't miscounted as screen glare on the face.
    private static let innerInsetFraction: Double = 0.14

    /// Returns `nil` only if the crop couldn't be rasterized; a too-small crop still
    /// yields a sample, discounted elsewhere via `cropPixelWidth`.
    static func extract(faceCrop: CGImage) -> GlareSample? {
        let width = faceCrop.width
        let height = faceCrop.height
        guard width > 0, height > 0 else { return nil }

        var data = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = data.withUnsafeMutableBytes({ buffer -> CGContext? in
            CGContext(
                data: buffer.baseAddress,
                width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        }) else { return nil }
        context.draw(faceCrop, in: CGRect(x: 0, y: 0, width: width, height: height))

        let marginX = Int(Double(width) * innerInsetFraction)
        let marginY = Int(Double(height) * innerInsetFraction)
        let minX = min(marginX, width / 4)
        let maxX = max(minX + 1, width - minX)
        let minY = min(marginY, height / 4)
        let maxY = max(minY + 1, height - minY)
        let innerWidth = maxX - minX
        let innerHeight = maxY - minY

        var gridCounts = [Int](repeating: 0, count: clusterGridSize * clusterGridSize)
        var specularTotal = 0

        data.withUnsafeBufferPointer { bytes in
            for y in minY..<maxY {
                let rowBase = y * width * 4
                let gy = min(clusterGridSize - 1, (y - minY) * clusterGridSize / innerHeight)
                for x in minX..<maxX {
                    let offset = rowBase + x * 4
                    let r = Float(bytes[offset])
                    let g = Float(bytes[offset + 1])
                    let b = Float(bytes[offset + 2])

                    let luma = 0.299 * r + 0.587 * g + 0.114 * b
                    guard luma >= specularLumaFloor else { continue }
                    let cb = -0.168736 * r - 0.331264 * g + 0.5 * b + 128
                    let cr = 0.5 * r - 0.418688 * g - 0.081312 * b + 128
                    guard abs(cb - 128) <= specularChromaTolerance,
                          abs(cr - 128) <= specularChromaTolerance
                    else { continue }

                    specularTotal += 1
                    let gx = min(clusterGridSize - 1, (x - minX) * clusterGridSize / innerWidth)
                    gridCounts[gy * clusterGridSize + gx] += 1
                }
            }
        }

        let pixelCount = max(1, innerWidth * innerHeight)
        let specularFraction = Float(specularTotal) / Float(pixelCount)
        let largestCluster = gridCounts.max() ?? 0
        let clusterRatio = specularTotal > 0 ? Float(largestCluster) / Float(specularTotal) : 0

        return GlareSample(
            cropPixelWidth: CGFloat(innerWidth),
            specularFraction: specularFraction,
            specularClusterRatio: clusterRatio
        )
    }
}

typealias NotchPulseNotchPulseGlareCueExtractor = NotchPulseGlareCueExtractor
