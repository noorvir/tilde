import AppKit
import ImageIO

/// A screenshot as an image, for a view that shows it. The image is made once for each
/// picture: a view body that made it would decode the picture again on each redraw. A view
/// keeps it as a `@StateObject`, so it goes with the view. Decoded bitmaps are also retained
/// in a bounded shared cache so switching between notes is an instant cache hit.
@MainActor
final class DecodedImage: ObservableObject {
    private nonisolated(unsafe) static let sharedCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 48
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()

    private var data: Data?
    private var maxPixelSize: Int?
    private var image: NSImage?

    /// The image of `data`: the same one for as long as the data is the same.
    /// Pass `maxPixelSize` for thumbnails or bounded preview slots to avoid retaining oversized bitmaps.
    func image(of data: Data?, maxPixelSize: Int? = nil) -> NSImage? {
        if maxPixelSize == self.maxPixelSize, Self.isSame(data, self.data) {
            return image
        }
        self.data = data
        self.maxPixelSize = maxPixelSize
        guard let data else {
            image = nil
            return nil
        }
        image = Self.decodeImage(of: data, maxPixelSize: maxPixelSize)
        return image
    }

    /// Returns a cached decoded image if already decoded, without performing decode work.
    nonisolated static func cachedImage(of data: Data?, maxPixelSize: Int? = nil) -> NSImage? {
        guard let data else {
            return nil
        }
        return sharedCache.object(forKey: cacheKey(for: data, maxPixelSize: maxPixelSize))
    }

    /// Eagerly decodes and caches `data` at `maxPixelSize`, safe to call from background tasks.
    nonisolated static func predecode(data: Data?, maxPixelSize: Int? = nil) {
        guard let data else {
            return
        }
        let key = cacheKey(for: data, maxPixelSize: maxPixelSize)
        if sharedCache.object(forKey: key) != nil {
            return
        }
        _ = decodeImage(of: data, maxPixelSize: maxPixelSize)
    }

    /// Clears the shared decoded-image cache.
    nonisolated static func clearCache() {
        sharedCache.removeAllObjects()
    }

    /// Decodes `data` (checking the shared cache first) with eager pixel decompression so
    /// background pre-decoding removes PNG decompression from the main thread.
    nonisolated static func decodeImage(of data: Data, maxPixelSize: Int? = nil) -> NSImage? {
        let key = cacheKey(for: data, maxPixelSize: maxPixelSize)
        if let cached = sharedCache.object(forKey: key) {
            return cached
        }
        let decoded: NSImage?
        let cost: Int
        if let maxPixelSize, let cg = thumbnailCGImage(of: data, maxPixelSize: maxPixelSize) {
            decoded = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            cost = cg.bytesPerRow * cg.height
        } else if let cg = fullCGImage(of: data) {
            decoded = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            cost = cg.bytesPerRow * cg.height
        } else if let fallback = NSImage(data: data) {
            decoded = fallback
            cost = Int(fallback.size.width * fallback.size.height * 4)
        } else {
            return nil
        }
        if let decoded {
            sharedCache.setObject(decoded, forKey: key, cost: max(1, cost))
        }
        return decoded
    }

    /// Fast sampled FNV-1a key incorporating byte count and `maxPixelSize`.
    private nonisolated static func cacheKey(for data: Data, maxPixelSize: Int?) -> NSString {
        var hash: UInt64 = 14_695_981_039_346_656_037
        let count = data.count
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), count > 0 else {
                return
            }
            @inline(__always)
            func mix(_ offset: Int, _ length: Int) {
                let end = min(count, offset + length)
                for i in offset..<end {
                    hash ^= UInt64(ptr[i])
                    hash &*= 1_099_511_628_211
                }
            }
            if count <= 320 {
                mix(0, count)
            } else {
                mix(0, 64)
                mix(count / 4, 64)
                mix(count / 2, 64)
                mix((count * 3) / 4, 64)
                mix(count - 64, 64)
            }
        }
        return "\(count):\(maxPixelSize ?? 0):\(hash)" as NSString
    }

    /// Checks cheap count and backing-buffer identity before falling back to byte equality.
    private static func isSame(_ lhs: Data?, _ rhs: Data?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (let a?, let b?):
            guard a.count == b.count else {
                return false
            }
            let sameBuffer = a.withUnsafeBytes { aBuf in
                b.withUnsafeBytes { bBuf in
                    aBuf.baseAddress == bBuf.baseAddress
                }
            }
            return sameBuffer || a == b
        default:
            return false
        }
    }

    private nonisolated static func fullCGImage(of data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }

    nonisolated static func thumbnailCGImage(of data: Data, maxPixelSize: Int) -> CGImage? {
        // Skip thumbnail downsampling when the PNG is already within maxPixelSize.
        if data.count >= 24,
           data[data.startIndex] == 0x89, data[data.startIndex + 1] == 0x50,
           data[data.startIndex + 2] == 0x4E, data[data.startIndex + 3] == 0x47
        {
            let base = data.startIndex
            let w = (Int(data[base + 16]) << 24) | (Int(data[base + 17]) << 16) | (Int(data[base + 18]) << 8) | Int(data[base + 19])
            let h = (Int(data[base + 20]) << 24) | (Int(data[base + 21]) << 16) | (Int(data[base + 22]) << 8) | Int(data[base + 23])
            if max(w, h) <= maxPixelSize {
                return nil
            }
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
