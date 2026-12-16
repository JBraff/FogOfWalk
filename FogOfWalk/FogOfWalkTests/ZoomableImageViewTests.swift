import XCTest
import UIKit
@testable import FogOfWalk

@MainActor
final class ZoomableImageViewTests: XCTestCase {

    private func image(width: CGFloat, height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    func testFittedSizeKeepsTheAspectRatioInsideTheBounds() {
        let tall = ZoomingImageScrollView.fittedSize(of: CGSize(width: 1080, height: 1350),
                                                     in: CGSize(width: 400, height: 900))
        XCTAssertEqual(tall.width, 400, accuracy: 0.001)
        XCTAssertEqual(tall.height, 500, accuracy: 0.001)

        let wide = ZoomingImageScrollView.fittedSize(of: CGSize(width: 1080, height: 1350),
                                                     in: CGSize(width: 900, height: 400))
        XCTAssertEqual(wide.width, 320, accuracy: 0.001)
        XCTAssertEqual(wide.height, 400, accuracy: 0.001)

        XCTAssertEqual(ZoomingImageScrollView.fittedSize(of: .zero, in: CGSize(width: 400, height: 900)), .zero)
    }

    func testImageIsFittedAndCentredThenRefitsWhenTheViewResizes() {
        let view = ZoomingImageScrollView(image: image(width: 1080, height: 1350))
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 900)
        view.layoutIfNeeded()

        XCTAssertEqual(view.imageView.frame.size, CGSize(width: 400, height: 500))
        XCTAssertEqual(view.contentInset.top, 200, accuracy: 0.001)
        XCTAssertEqual(view.contentInset.left, 0, accuracy: 0.001)
        XCTAssertFalse(view.isZoomed)
        XCTAssertEqual(view.imageView.accessibilityValue, "Fit to screen")

        view.frame = CGRect(x: 0, y: 0, width: 900, height: 400)
        view.layoutIfNeeded()
        XCTAssertEqual(view.imageView.frame.size, CGSize(width: 320, height: 400))
        XCTAssertEqual(view.contentInset.left, 290, accuracy: 0.001)
        XCTAssertEqual(view.contentInset.top, 0, accuracy: 0.001)
    }

    func testAFitMarginKeepsATallImageClearOfTheControls() {
        let view = ZoomingImageScrollView(image: image(width: 1080, height: 1920))
        view.fitMargin = 120
        view.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
        view.layoutIfNeeded()
        XCTAssertEqual(view.imageView.frame.height, 692, accuracy: 0.001)
        XCTAssertEqual(view.contentInset.top, 120, accuracy: 0.001)

        view.image = image(width: 1080, height: 1350)
        view.layoutIfNeeded()
        XCTAssertEqual(view.imageView.frame.width, 430, accuracy: 0.001, "A 4:5 image still fills the width")

        view.frame = CGRect(x: 0, y: 0, width: 932, height: 430)
        view.layoutIfNeeded()
        XCTAssertEqual(view.imageView.frame.height, 430, accuracy: 0.001, "In landscape the image fills the height")
    }

    func testZoomingIsLimitedAndReported() {
        let view = ZoomingImageScrollView(image: image(width: 1080, height: 1350))
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 900)
        view.layoutIfNeeded()

        view.setZoomScale(10, animated: false)
        XCTAssertEqual(view.zoomScale, ZoomingImageScrollView.maximumZoom, accuracy: 0.001)
        XCTAssertTrue(view.isZoomed)
        XCTAssertEqual(view.imageView.accessibilityValue, "Zoomed in")
        // Zoomed past the view's width, the image is no longer inset sideways.
        XCTAssertEqual(view.contentInset.left, 0, accuracy: 0.001)
    }

    func testWithoutAnImageItIsHiddenFromAccessibilityAndTouches() {
        let view = ZoomingImageScrollView(image: nil)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 900)
        view.layoutIfNeeded()

        XCTAssertFalse(view.imageView.isAccessibilityElement)
        XCTAssertFalse(view.isUserInteractionEnabled)

        view.image = image(width: 1080, height: 1350)
        view.layoutIfNeeded()
        XCTAssertTrue(view.imageView.isAccessibilityElement)
        XCTAssertTrue(view.isUserInteractionEnabled)
        XCTAssertEqual(view.imageView.frame.size, CGSize(width: 400, height: 500))
    }

    func testANewImageZoomsOutAndIsFitted() {
        let view = ZoomingImageScrollView(image: image(width: 1080, height: 1350))
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 900)
        view.layoutIfNeeded()
        view.setZoomScale(3, animated: false)

        view.image = image(width: 1000, height: 1000)
        view.layoutIfNeeded()
        XCTAssertFalse(view.isZoomed)
        XCTAssertEqual(view.imageView.frame.size, CGSize(width: 400, height: 400))
        XCTAssertEqual(view.contentInset.top, 250, accuracy: 0.001)
    }
}
