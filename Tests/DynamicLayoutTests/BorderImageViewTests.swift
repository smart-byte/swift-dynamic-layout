import AppKit
import Testing
@testable import DynamicLayout

@MainActor
struct BorderImageViewTests {
    @Test func aCollapsedFrameClearsThePhotoAndRestoresItsShadowOnResize() throws {
        let view = BorderImageView(frame: .zero)
        let photo = try #require(view.subviews.compactMap { $0 as? NSImageView }.first)
        let matte = try #require(view.layer?.sublayers?.first { $0 !== photo.layer })
        let full = CGSize(width: 230, height: 190)
        let expected = CGRect(x: 10, y: 63.5, width: 210, height: 63)
        view.image = NSImage(size: CGSize(width: 400, height: 120))
        for size in [CGSize.zero, CGSize(width: 0, height: 70), CGSize(width: 120, height: 0)] {
            view.setFrameSize(size)
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            #expect(photo.frame == .zero)
            #expect(matte.frame == .zero)
            #expect(matte.shadowPath == nil)

            view.setFrameSize(full)
            view.layoutSubtreeIfNeeded()
            #expect(photo.frame == expected)
            #expect(matte.frame == expected.insetBy(dx: -10, dy: -10))
            #expect(matte.shadowPath?.boundingBox == matte.bounds)
        }
    }

    @Test func theMatteStillTracksZoomWhenSpacePermits() throws {
        let view = BorderImageView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        let photo = try #require(view.subviews.compactMap { $0 as? NSImageView }.first)
        view.image = NSImage(size: CGSize(width: 100, height: 100))
        for (reference, inset) in [(50, 4), (500, 20), (2000, 50), (250, 10)] {
            view.scaleReference = CGFloat(reference)
            view.layoutSubtreeIfNeeded()
            #expect(photo.frame == view.bounds.insetBy(dx: CGFloat(inset), dy: CGFloat(inset)))
        }
    }

    @Test func narrowFramesKeepSpaceForBothTheImageAndItsMatte() throws {
        let view = BorderImageView(frame: .zero)
        let photo = try #require(view.subviews.compactMap { $0 as? NSImageView }.first)
        let matte = try #require(view.layer?.sublayers?.first { $0 !== photo.layer })
        let sizes = [
            CGSize(width: 136, height: 14), CGSize(width: 8, height: 92),
            CGSize(width: 20, height: 20), CGSize(width: 1, height: 1)
        ]
        for size in sizes {
            view.setFrameSize(size)
            for image in [nil, NSImage(size: CGSize(width: 30, height: 60))] {
                view.image = image
                view.layoutSubtreeIfNeeded()
                #expect(!photo.frame.isEmpty)
                #expect(matte.frame.contains(photo.frame))
                #expect(view.bounds.contains(matte.frame))
                #expect(matte.frame.width > photo.frame.width)
                if image != nil {
                    #expect(photo.frame.width * 2 == photo.frame.height)
                }
            }
        }
    }
}
