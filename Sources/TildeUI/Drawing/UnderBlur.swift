import AppKit
import CoreImage

/// The screen under the wireframe's components, blurred: a view under the canvas's page that
/// shows one picture of the screen under the canvas, blurred, only inside the components'
/// shapes. The page fades and fills over it. The picture is blurred once for each picture and
/// radius; a move of the shapes changes only the mask.
@MainActor
final class UnderBlurView: NSView {
    struct Shape: Equatable {
        /// In points from the top left of the view.
        let rect: CGRect
        let isEllipse: Bool
    }

    /// The blur's radius, in points; 0 shows nothing.
    var radius = 0.0 {
        didSet {
            if radius != oldValue {
                blurAgain()
            }
        }
    }
    var shapes: [Shape] = [] {
        didSet {
            if shapes != oldValue {
                updateMask()
            }
        }
    }
    /// The screen under the view, not blurred, at one pixel per point; nil before the first.
    private(set) var picture: CGImage?
    private let imageLayer = CALayer()
    private let mask = CAShapeLayer()
    private var blurTask: Task<Void, Never>?
    nonisolated private static let context = CIContext()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        imageLayer.contentsGravity = .resize
        imageLayer.mask = mask
        imageLayer.isHidden = true
        layer?.addSublayer(imageLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Clicks go to the page over it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        withoutAnimation {
            imageLayer.frame = bounds
            mask.frame = bounds
        }
        updateMask()
    }

    /// The screen under the view, as large as it, at any scale.
    func show(_ screen: CGImage) {
        blurTask?.cancel()
        picture = Self.picture(of: screen, size: bounds.size)
        blurAgain()
    }

    /// Displays a picture and its precomputed blur produced off the main actor.
    func show(picture: CGImage, blurred: CGImage?) {
        blurTask?.cancel()
        self.picture = picture
        guard radius > 0, let blurred else {
            withoutAnimation {
                imageLayer.contents = nil
                imageLayer.isHidden = true
            }
            return
        }
        withoutAnimation {
            imageLayer.contents = blurred
            imageLayer.isHidden = false
        }
    }

    /// `screen` at one pixel per point of `size`: a blur needs no more, and takes a quarter of
    /// the time at two pixels per point.
    nonisolated static func picture(of screen: CGImage, size: CGSize) -> CGImage? {
        if screen.width == Int(size.width.rounded()), screen.height == Int(size.height.rounded()) {
            return screen
        }
        let points = CIImage(cgImage: screen).transformed(by: CGAffineTransform(scaleX: size.width / CGFloat(screen.width), y: size.height / CGFloat(screen.height)))
        return context.createCGImage(points, from: points.extent)
    }

    /// Downscales `screen` to 1 px/pt and blurs in a single CoreImage pass (avoids intermediate CGImage readback).
    nonisolated static func scaledBlurred(of screen: CGImage, size: CGSize, radius: Double) -> CGImage? {
        var ci = CIImage(cgImage: screen)
        if screen.width != Int(size.width.rounded()) || screen.height != Int(size.height.rounded()) {
            ci = ci.transformed(by: CGAffineTransform(scaleX: size.width / CGFloat(screen.width), y: size.height / CGFloat(screen.height)))
        }
        let extent = ci.extent
        let blurred = ci.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: extent)
        return context.createCGImage(blurred, from: extent)
    }

    /// Lets go of the picture: the screen under the view will have changed.
    func forget() {
        blurTask?.cancel()
        picture = nil
        withoutAnimation {
            imageLayer.contents = nil
            imageLayer.isHidden = true
        }
    }

    private func blurAgain() {
        blurTask?.cancel()
        guard let picture, radius > 0 else {
            withoutAnimation {
                imageLayer.contents = nil
                imageLayer.isHidden = true
            }
            return
        }
        let currentRadius = radius
        blurTask = Task { [weak self] in
            let blurred = await Task.detached(priority: .userInitiated) {
                Self.blurred(picture, radius: currentRadius)
            }.value
            guard let self, !Task.isCancelled, self.picture === picture, self.radius == currentRadius else {
                return
            }
            self.withoutAnimation {
                self.imageLayer.contents = blurred
                self.imageLayer.isHidden = false
            }
        }
    }

    /// `picture` blurred with a Gaussian of `radius` pixels, its edges kept sharp.
    nonisolated static func blurred(_ picture: CGImage, radius: Double) -> CGImage? {
        let image = CIImage(cgImage: picture)
        let blurred = image.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: image.extent)
        return context.createCGImage(blurred, from: image.extent)
    }

    /// `app`, `size` points large, as the screen shows it under the canvas: blurred inside
    /// `shapes`. For pictures of the canvas that are not on the screen.
    static func screen(_ app: CGImage, blurredUnder shapes: [Shape], radius: Double, size: CGSize) -> CGImage {
        guard let context = CGContext(
            data: nil, width: app.width, height: app.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return app
        }
        context.draw(app, in: CGRect(x: 0, y: 0, width: app.width, height: app.height))
        if radius > 0, !shapes.isEmpty, let picture = picture(of: app, size: size), let blurred = blurred(picture, radius: radius) {
            context.scaleBy(x: CGFloat(app.width) / size.width, y: CGFloat(app.height) / size.height)
            context.addPath(path(of: shapes, height: size.height))
            context.clip()
            context.draw(blurred, in: CGRect(origin: .zero, size: size))
        }
        return context.makeImage() ?? app
    }

    /// The outline of all `shapes` in a space of this height with its origin at the bottom left,
    /// as a layer's or a bitmap's.
    static func path(of shapes: [Shape], height: CGFloat) -> CGPath {
        let path = CGMutablePath()
        for shape in shapes {
            let rect = CGRect(x: shape.rect.minX, y: height - shape.rect.maxY, width: shape.rect.width, height: shape.rect.height)
            if shape.isEllipse {
                path.addEllipse(in: rect)
            } else {
                path.addRect(rect)
            }
        }
        return path
    }

    private func updateMask() {
        withoutAnimation {
            mask.path = Self.path(of: shapes, height: bounds.height)
        }
    }

    private func withoutAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}
