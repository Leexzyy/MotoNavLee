import Foundation

enum ScreenProtocol {
    struct Point: Equatable {
        let x: Int32
        let y: Int32
    }

    static func route(frame: UInt16, points: [Point]) -> Data? {
        guard let first = points.first, points.count >= 2, points.count <= 20_000 else { return nil }
        var data = Data()
        data.appendLE(frame)
        data.appendLE(first.x)
        data.appendLE(first.y)
        data.appendLE(UInt16(points.count))
        for (previous, next) in zip(points, points.dropFirst()) {
            guard let dx = Int16(exactly: Int64(next.x) - Int64(previous.x)),
                  let dy = Int16(exactly: Int64(next.y) - Int64(previous.y)) else { return nil }
            data.appendLE(dx)
            data.appendLE(dy)
        }
        return data
    }

    enum Layer: UInt8, CaseIterable {
        case route = 2
        case map = 3

        var queueKey: String { self == .route ? "route" : "basemap" }
    }

    static func raster(frame: UInt16, origin: Point, size: Int, metersPerPixel: UInt16,
                       pixels: [UInt8], palette: [UInt16]?) -> Data {
        precondition(size > 0 && size <= 1300 && pixels.count == size * size)
        precondition(palette == nil || palette?.count == 16)
        precondition((1..<0x8000).contains(metersPerPixel))
        var data = Data()
        data.appendLE(frame)
        data.appendLE(origin.x)
        data.appendLE(origin.y)
        data.appendLE(UInt16(size))
        data.appendLE(UInt16(size))
        data.appendLE(metersPerPixel | (palette == nil ? 0 : 0x8000))
        palette?.forEach { data.appendLE($0) }

        var start = 0
        while start < pixels.count {
            let color = pixels[start] & 15
            var end = start + 1
            while end < pixels.count, end - start < 271, pixels[end] == pixels[start] {
                end += 1
            }
            let count = end - start
            if count < 16 {
                data.append(UInt8((count - 1) << 4) | color)
            } else {
                data.append(0xF0 | color)
                data.append(UInt8(count - 16))
            }
            start = end
        }
        return data
    }

    static func packets(_ data: Data, layer: Layer, id: UInt8, mtu: Int) -> [Data] {
        let payload = min(mtu, 512) - 15
        guard !data.isEmpty, payload > 0 else { return [] }
        let parts = (data.count + payload - 1) / payload
        guard parts <= 4000 else { return [] }

        return (0..<parts).map { index in
            let offset = index * payload
            var packet = Data([77, layer.rawValue, id])
            packet.appendLE(UInt16(parts))
            packet.appendLE(UInt16(index))
            packet.appendLE(UInt32(data.count))
            packet.appendLE(UInt32(offset))
            packet.append(data[offset..<min(offset + payload, data.count)])
            return packet
        }
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ number: T) {
        Swift.withUnsafeBytes(of: number.littleEndian) { append(contentsOf: $0) }
    }
}
