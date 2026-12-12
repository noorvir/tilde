import AppKit
import ImageIO

/// A screenshot as an image, for a view that shows it. The image is made once for each
/// picture: a view body that made it would decode the picture again on each redraw. A view
/// keeps it as a `@StateObject`, so it goes with the view.
@MainActor
final class DecodedImage: ObservableObject {
    private var data: Data?
    private var maxPixelSize: Int?
    private var image: NSImage?

    /// The image of `data`: the same one for as long as the data is the same.
    /// Pass `maxPixelSize` for small thumbnails to avoid retaining full-resolution bitmaps.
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
        if let maxPixelSize, let thumb = Self.thumbnail(of: data, maxPixelSize: maxPixelSize) {
            image = thumb
        } else {
            image = NSImage(data: data)
        }
        return image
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

    private static func thumbnail(of data: Data, maxPixelSize: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}
