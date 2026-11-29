import MapKit
import UIKit

@MainActor
struct ScreenBasemap {
    enum Style: Equatable { case roads, satellite }

    nonisolated private static let size = 320
    nonisolated private static let pixelMeters = 6

    static func make(center: CLLocationCoordinate2D, frame: UInt16, origin: ScreenProtocol.Point,
                     style: Style) async throws -> Data {
        let pixels = Double(size)
        let extent = pixels * Double(pixelMeters) / MKMetersPerMapPointAtLatitude(center.latitude)
        let point = MKMapPoint(center)
        let options = MKMapSnapshotter.Options()
        options.mapRect = MKMapRect(x: point.x - extent / 2, y: point.y - extent / 2, width: extent, height: extent)
        options.size = CGSize(width: pixels, height: pixels)
        options.scale = 1
        options.traitCollection = UITraitCollection(userInterfaceStyle: .light)
        if style == .satellite {
            options.preferredConfiguration = MKImageryMapConfiguration(elevationStyle: .flat)
        } else {
            let config = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .default)
            config.pointOfInterestFilter = .excludingAll
            config.showsTraffic = false
            options.preferredConfiguration = config
        }

        let snapshotter = MKMapSnapshotter(options: options)
        let snapshot = try await withTaskCancellationHandler {
            try await snapshotter.start()
        } onCancel: {
            snapshotter.cancel()
        }
        try Task.checkCancellation()
        guard let image = snapshot.image.cgImage else { throw CocoaError(.fileReadCorruptFile) }
        return try await Task.detached(priority: .utility) {
            let rgba = try rgbaPixels(image)
            let mapped = style == .satellite ? satellitePixels(rgba) : (roadPixels(rgba), nil)
            return ScreenProtocol.raster(frame: frame, origin: origin, size: size,
                                         metersPerPixel: UInt16(pixelMeters * 1000), pixels: mapped.0, palette: mapped.1)
        }.value
    }

    static var halfWidth: Int { size * pixelMeters / 2 }

    nonisolated private static func rgbaPixels(_ image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: size * size * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: size, height: size,
                                          bitsPerComponent: 8, bytesPerRow: size * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        }
        return bytes
    }

    nonisolated private static func roadPixels(_ bytes: [UInt8]) -> [UInt8] {
        var histogram = [Int](repeating: 0, count: 256)
        func luminance(_ r: Int, _ g: Int, _ b: Int) -> Int { (54 * r + 183 * g + 19 * b) / 256 }
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let r = Int(bytes[i]), g = Int(bytes[i + 1]), b = Int(bytes[i + 2])
            if max(r, g, b) - min(r, g, b) < 17 { histogram[luminance(r, g, b)] += 1 }
        }
        let ground = (195...247).max { histogram[$0] < histogram[$1] } ?? 236
        return stride(from: 0, to: bytes.count, by: 4).map { i in
            let r = Int(bytes[i]), g = Int(bytes[i + 1]), b = Int(bytes[i + 2])
            if b > r + 16 && g > r + 12 { return 3 }
            if g > r + 12 && g > b + 13 { return 2 }
            if (r > b + 35 && g > b + 20) || luminance(r, g, b) >= ground + 6 { return 1 }
            return 0
        }
    }

    nonisolated private static func satellitePixels(_ bytes: [UInt8]) -> ([UInt8], [UInt16]?) {
        func bucket(_ r: Int, _ g: Int, _ b: Int) -> Int { (r >> 4) << 8 | (g >> 4) << 4 | (b >> 4) }
        var counts = [Int](repeating: 0, count: 4096)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            counts[bucket(Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))] += 1
        }
        let colors = counts.indices.sorted { counts[$0] > counts[$1] }.prefix(16).map {
            (r: (($0 >> 8) & 15) * 16 + 8, g: (($0 >> 4) & 15) * 16 + 8, b: ($0 & 15) * 16 + 8)
        }
        var lookup = [UInt8](repeating: 0, count: counts.count)
        for code in counts.indices where counts[code] > 0 {
            let r = ((code >> 8) & 15) * 16 + 8, g = ((code >> 4) & 15) * 16 + 8, b = (code & 15) * 16 + 8
            var least = Int.max
            for (index, color) in colors.enumerated() {
                let dr = r - color.r, dg = g - color.g, db = b - color.b
                let score = dr * dr + dg * dg + db * db
                if score < least {
                    least = score
                    lookup[code] = UInt8(index)
                }
            }
        }
        let pixels = stride(from: 0, to: bytes.count, by: 4).map {
            lookup[bucket(Int(bytes[$0]), Int(bytes[$0 + 1]), Int(bytes[$0 + 2]))]
        }
        let palette = colors.map { UInt16(($0.r >> 3) << 11 | ($0.g >> 2) << 5 | ($0.b >> 3)) }
        return (pixels, palette)
    }
}
