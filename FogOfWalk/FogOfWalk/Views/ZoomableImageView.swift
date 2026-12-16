import SwiftUI
import UIKit

/// An image fitted to the view that pinches to zoom and pans while zoomed. Double-tap zooms in
/// or back out; a single tap zooms back out, or calls `onTapAtFit` when not zoomed. With no
/// image it shows nothing and ignores touches, so it can be in place before the image is made.
/// At fit in a portrait view, the image keeps `fitMargin` clear above and below, for controls
/// over the view; in landscape it fills the height, as there is no room to spare.
struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage?
    let accessibilityLabel: String
    var fitMargin: CGFloat = 0
    var onTapAtFit: () -> Void

    func makeUIView(context: Context) -> ZoomingImageScrollView {
        let view = ZoomingImageScrollView(image: image)
        view.imageView.accessibilityLabel = accessibilityLabel
        view.fitMargin = fitMargin
        view.onTapAtFit = onTapAtFit
        return view
    }

    func updateUIView(_ view: ZoomingImageScrollView, context: Context) {
        view.image = image
        view.fitMargin = fitMargin
        view.onTapAtFit = onTapAtFit
    }
}

final class ZoomingImageScrollView: UIScrollView, UIScrollViewDelegate {
    static let maximumZoom: CGFloat = 4
    static let doubleTapZoom: CGFloat = 2.5

    let imageView: UIImageView
    var onTapAtFit: (() -> Void)?
    /// The bounds the image was last fitted to; refitted when they change while not zoomed.
    private var fittedBoundsSize: CGSize = .zero

    var isZoomed: Bool { zoomScale > minimumZoomScale + 0.01 }

    /// Height kept clear above and below the image at fit in a portrait view. The same at both
    /// ends, so the fitted image stays centred as it zooms.
    var fitMargin: CGFloat = 0 {
        didSet {
            guard fitMargin != oldValue else { return }
            fittedBoundsSize = .zero
            setNeedsLayout()
        }
    }

    /// Setting a different image zooms back out and fits it.
    var image: UIImage? {
        get { imageView.image }
        set {
            guard newValue !== imageView.image else { return }
            imageView.image = newValue
            zoomScale = minimumZoomScale
            fittedBoundsSize = .zero
            setNeedsLayout()
            updateImagePresence()
        }
    }

    init(image: UIImage?) {
        imageView = UIImageView(image: image)
        super.init(frame: .zero)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = Self.maximumZoom
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        backgroundColor = .clear
        imageView.accessibilityTraits = .image
        imageView.accessibilityIdentifier = "atlasFullScreenImage"
        addSubview(imageView)
        updateImagePresence()
        updateAccessibilityValue()

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(singleTapped))
        singleTap.require(toFail: doubleTap)
        addGestureRecognizer(singleTap)
    }

    required init?(coder: NSCoder) { nil }

    /// The largest size with the image's aspect ratio that fits in `bounds`.
    static func fittedSize(of imageSize: CGSize, in bounds: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != fittedBoundsSize {
            fittedBoundsSize = bounds.size
            zoomScale = minimumZoomScale
            let margin = bounds.height > bounds.width ? fitMargin : 0
            let room = CGSize(width: bounds.width, height: max(0, bounds.height - 2 * margin))
            let size = Self.fittedSize(of: imageView.image?.size ?? .zero, in: room)
            imageView.frame = CGRect(origin: .zero, size: size)
            contentSize = size
        }
        centerImage()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImage()
        updateAccessibilityValue()
    }

    /// Keeps the image centred while it is smaller than the view on either axis.
    private func centerImage() {
        let horizontal = max(0, (bounds.width - contentSize.width) / 2)
        let vertical = max(0, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
    }

    private func updateImagePresence() {
        imageView.isAccessibilityElement = imageView.image != nil
        isUserInteractionEnabled = imageView.image != nil
    }

    private func updateAccessibilityValue() {
        imageView.accessibilityValue = isZoomed ? "Zoomed in" : "Fit to screen"
    }

    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        if isZoomed {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            let point = gesture.location(in: imageView)
            let size = CGSize(width: bounds.width / Self.doubleTapZoom, height: bounds.height / Self.doubleTapZoom)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                            width: size.width, height: size.height), animated: true)
        }
    }

    @objc private func singleTapped() {
        if isZoomed {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            onTapAtFit?()
        }
    }
}
