// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

#if os(watchOS)
import CoreGraphics
import XCTest

@MainActor
final class WatchNightSkyTests: XCTestCase {
    func testWatchNightSkyCacheLayersBakesAuroraIntoStarsImage() {
        let size = CGSize(width: 198, height: 242)
        let frame = NightFrame(t: -0.5, night: 1.0, weight: 0.0, glows: [])
        let cache = NightSkyCache()

        let layers = cache.layers(
            size: size,
            scale: 2,
            frame: frame,
            rise: 7 * 60,
            set: 17 * 60,
            minute: 0,
            dark: true,
            still: false,
            watch: true
        )

        XCTAssertNil(layers.aurora, "watchOS must keep aurora baked into the single static bitmap")
        XCTAssertEqual(layers.stars.width, Int(ceil(size.width * 2)))
        XCTAssertEqual(layers.stars.height, Int(ceil(size.height * 2)))

        let refCtx = NightSky.context(layers.stars.width, layers.stars.height)
        refCtx.scaleBy(x: 2, y: 2)
        cache.engine(size).paintStatic(
            refCtx,
            frame: frame,
            rise: 7 * 60,
            set: 17 * 60,
            minute: 0,
            dark: true,
            still: false,
            watch: true
        )
        let actualBytes = Self.rgbaBytes(of: layers.stars)
        let refBytes = Self.rgbaBytes(of: refCtx.makeImage()!)
        XCTAssertEqual(actualBytes, refBytes, "watchOS layers.stars must be byte-identical to paintStatic")

        // Verify the aurora band actually rendered non-zero green-dominant pixels.
        var greenCount = 0
        for i in stride(from: 0, to: actualBytes.count, by: 4) {
            if Int(actualBytes[i + 3]) > 4 && Int(actualBytes[i + 1]) > Int(actualBytes[i]) + 4 {
                greenCount += 1
            }
        }
        XCTAssertGreaterThan(greenCount, 100)
    }

    private static func rgbaBytes(of image: CGImage) -> [UInt8] {
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { ptr in
            let ctx = CGContext(
                data: ptr.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: NightSky.sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return bytes
    }
}
#endif
