import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import zlib

/// Validate complete screenshot bytes before handing them to the compiled ImageIO decoder.
enum Screenshot {
    static let invalid = ServerError(
        "invalidImage", "Use complete, unchanged RGB PNG/JPEG screenshot bytes without alpha or orientation transforms."
    )
    static let sizes = [[1280, 800], [1440, 900], [2560, 1600], [2880, 1800]]
    /// Decode one supported Mac image and bind its local and Apple checksums.
    static func validate(_ bytes: Data, _ path: String) throws -> Payload {
        guard !bytes.isEmpty, bytes.count <= 33_554_432 else {
            throw ServerError("imageSize", "Each image must contain between 1 byte and 32 MiB.")
        }
        if bytes.starts(with: "version https://git-lfs.github.com/spec/v1".utf8) {
            throw ServerError("gitLfsPointer", "Materialize original image bytes before upload.")
        }
        let png = bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
        if png {
            guard path.lowercased().hasSuffix(".png") else { throw invalid }
            try checkPNG(bytes)
        } else {
            guard path.matches(#"(?i)\.jpe?g$"#), bytes.starts(with: [255, 216]), bytes.suffix(2) == Data([255, 217])
            else { throw invalid }
        }
        guard
            let source = CGImageSourceCreateWithData(
                bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
            CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
            CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
            CGImageSourceGetType(source) as String? == (png ? "public.png" : "public.jpeg"),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            sizes.contains([width, height]), properties[kCGImagePropertyColorModel] as? String == "RGB",
            properties[kCGImagePropertyHasAlpha] as? Bool != true,
            (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
            let image = CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
            image.width == width, image.height == height,
            [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo),
            let color = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: color,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw invalid }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete, context.makeImage() != nil else {
            throw invalid
        }
        return [
            "width": Payload(width), "height": Payload(height), "colorModel": "RGB", "alpha": false,
            "format": png ? "png" : "jpeg", "size": Payload(bytes.count), "sha256": Payload(bytes.sha256),
            "md5": Payload(Data(Insecure.MD5.hash(data: bytes)).hex),
        ]
    }
    /// Check every chunk's declared length, order and CRC, including the final marker.
    private static func checkPNG(_ data: Data) throws {
        func uint(_ start: Int) -> Int { data[start..<(start + 4)].reduce(0) { $0 * 256 + Int($1) } }
        var offset = 8
        var started = false
        var finished = false
        var chunks = 0
        while offset + 12 <= data.count && chunks < 10000 {
            chunks += 1
            let length = uint(offset)
            let end = offset + 12 + length
            guard end <= data.count else { throw invalid }
            let name = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
            let crc = data.withUnsafeBytes {
                crc32(0, $0.bindMemory(to: Bytef.self).baseAddress?.advanced(by: offset + 4), uInt(length + 4))
            }
            guard name.matches("^[A-Za-z]{4}$"), crc == uint(end - 4) else { throw invalid }
            if chunks == 1 {
                guard name == "IHDR", length == 13 else { throw invalid }
                guard sizes.contains([uint(offset + 8), uint(offset + 12)]) else {
                    throw ServerError("imageDimensions", "APP_DESKTOP requires a documented 16:10 Mac screenshot size.")
                }
            } else if name == "IDAT" {
                guard !finished else { throw invalid }
                started = true
            } else {
                if started { finished = true }
                if name == "IEND" && length == 0 && started && end == data.count { return }
                guard name != "acTL", name == "PLTE" || name.first?.isLowercase == true else { throw invalid }
            }
            offset = end
        }
        throw invalid
    }
}
