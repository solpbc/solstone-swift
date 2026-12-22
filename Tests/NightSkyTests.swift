// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

#if os(iOS)
import CoreGraphics
import SwiftUI
import XCTest
@testable import solstone_swift

@MainActor
final class NightSkyTests: XCTestCase {
    private static let riseMinutes: Double = 7 * 60
    private static let setMinutes: Double = 17 * 60
    private static let midnightMinute: Double = 0
    private static let nonAuroraNightMinute: Double = 20 * 60

    private static let nightFrame = NightFrame(t: -0.5, night: 1.0, weight: 0.0, glows: [])

    func testNightSkyCacheLayersSeparatesAuroraFromStarsAndCachesIdentity() {
        let size = CGSize(width: 121, height: 163)
        let cache = NightSkyCache()

        let first = cache.layers(
            size: size, scale: 2, frame: Self.nightFrame,
            rise: Self.riseMinutes, set: Self.setMinutes, minute: Self.midnightMinute,
            dark: true, still: false, watch: false
        )
        let second = cache.layers(
            size: size, scale: 2, frame: Self.nightFrame,
            rise: Self.riseMinutes, set: Self.setMinutes, minute: Self.midnightMinute,
            dark: true, still: false, watch: false
        )

        guard let aurora = first.aurora else {
            return XCTFail("expected aurora layer during solar midnight window")
        }
        XCTAssertEqual(aurora.width, Int(ceil(size.width / 4)))
        XCTAssertEqual(aurora.height, Int(ceil(size.height / 4)))
        XCTAssertEqual(aurora.colorSpace?.name, CGColorSpace.sRGB)
        XCTAssertTrue(first.stars === second.stars, "cache hit must reuse stars CGImage")
        XCTAssertTrue(first.aurora === second.aurora, "cache hit must reuse aurora CGImage")

        // Negative twin: stars layer itself must not contain aurora pixels.
        let starsPixels = Self.rgbaBytes(of: first.stars)
        let combinedCtx = NightSky.context(first.stars.width, first.stars.height)
        combinedCtx.scaleBy(x: 2, y: 2)
        cache.engine(size).paintStatic(
            combinedCtx, frame: Self.nightFrame,
            rise: Self.riseMinutes, set: Self.setMinutes, minute: Self.midnightMinute,
            dark: true, still: false, watch: false
        )
        let combinedPixels = Self.rgbaBytes(of: combinedCtx.makeImage()!)
        let greenDeltaCount = Self.auroraGreenDominantCount(starsPixels)
        let combinedGreenCount = Self.auroraGreenDominantCount(combinedPixels)
        XCTAssertEqual(greenDeltaCount, 0, "stars layer must not carry aurora green-teal pixels")
        XCTAssertGreaterThan(combinedGreenCount, 500, "reference paintStatic must carry aurora pixels")

        // Minute change invalidates cache.
        let nextMinute = cache.layers(
            size: size, scale: 2, frame: Self.nightFrame,
            rise: Self.riseMinutes, set: Self.setMinutes, minute: Self.midnightMinute + 1,
            dark: true, still: false, watch: false
        )
        XCTAssertFalse(first.stars === nextMinute.stars)
        XCTAssertFalse(first.aurora === nextMinute.aurora)

        // Size change invalidates cache.
        let resized = cache.layers(
            size: CGSize(width: 125, height: 163), scale: 2, frame: Self.nightFrame,
            rise: Self.riseMinutes, set: Self.setMinutes, minute: Self.midnightMinute + 1,
            dark: true, still: false, watch: false
        )
        XCTAssertFalse(nextMinute.stars === resized.stars)

        // Outside the aurora window, aurora layer is nil.
        let quiet = cache.layers(
            size: size, scale: 2, frame: Self.nightFrame,
            rise: Self.riseMinutes, set: Self.setMinutes, minute: Self.nonAuroraNightMinute,
            dark: true, still: false, watch: false
        )
        XCTAssertNil(quiet.aurora)
    }

    func testNightSkyCacheRespectsStillAndWatchPhaseContract() throws {
        let size = CGSize(width: 121, height: 163)
        let cacheStill = NightSkyCache()
        let stillA = try XCTUnwrap(cacheStill.layers(
            size: size, scale: 2, frame: Self.nightFrame,
            rise: Self.riseMinutes, set: Self.setMinutes, minute: Self.midnightMinute,
            dark: true, still: true, watch: false
        ).aurora)
        let stillB = try XCTUnwrap(cacheStill.layers(
            size: size, scale: 2, frame: Self.nightFrame,
            rise: Self.riseMinutes, set: Self.setMinutes, minute: Self.midnightMinute + 2,
            dark: true, still: true, watch: false
        ).aurora)
        XCTAssertEqual(
            Self.rgbaBytes(of: stillA),
            Self.rgbaBytes(of: stillB),
            "still: true, watch: false must hold aurora phase fixed across minutes"
        )

        let cacheWatch = NightSkyCache()
        let watchA = try XCTUnwrap(cacheWatch.layers(
            size: size, scale: 2, frame: Self.nightFrame,
            rise: Self.riseMinutes, set: Self.setMinutes, minute: Self.midnightMinute,
            dark: true, still: true, watch: true
        ).aurora)
        let watchB = try XCTUnwrap(cacheWatch.layers(
            size: size, scale: 2, frame: Self.nightFrame,
            rise: Self.riseMinutes, set: Self.setMinutes, minute: Self.midnightMinute + 2,
            dark: true, still: true, watch: true
        ).aurora)
        XCTAssertNotEqual(
            Self.rgbaBytes(of: watchA),
            Self.rgbaBytes(of: watchB),
            "still: true, watch: true must step aurora phase across minutes matching paintStatic"
        )
    }

    func testNightSkyViewRendersAuroraWithOrientationAndPixelParityAtNonMultipleOfFourSize() throws {
        let size = CGSize(width: 121, height: 163)
        let scale: Double = 2

        for dark in [true, false] {
            let cache = NightSkyCache()
            let view = NightSkyView(
                cache: cache,
                size: size,
                frame: Self.nightFrame,
                rise: Self.riseMinutes,
                set: Self.setMinutes,
                minute: Self.midnightMinute,
                dark: dark,
                watch: false,
                visible: true,
                ownsClock: false
            )
            .environment(\.displayScale, scale)

            let renderer = ImageRenderer(content: view)
            renderer.scale = scale
            let rendered = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(rendered.width, Int(ceil(size.width * scale)))
            XCTAssertEqual(rendered.height, Int(ceil(size.height * scale)))

            let refCtx = NightSky.context(rendered.width, rendered.height)
            refCtx.scaleBy(x: scale, y: scale)
            cache.engine(size).paintStatic(
                refCtx, frame: Self.nightFrame,
                rise: Self.riseMinutes, set: Self.setMinutes, minute: Self.midnightMinute,
                dark: dark, still: false, watch: false
            )
            let reference = try XCTUnwrap(refCtx.makeImage())

            let actualBytes = Self.rgbaBytes(of: rendered)
            let refBytes = Self.rgbaBytes(of: reference)
            XCTAssertEqual(actualBytes.count, refBytes.count)

            let actualCentroidY = Self.auroraCentroidY(actualBytes, width: rendered.width, height: rendered.height)
            let refCentroidY = Self.auroraCentroidY(refBytes, width: rendered.width, height: rendered.height)
            XCTAssertNotNil(actualCentroidY, "rendered NightSkyView must contain aurora pixels (dark=\(dark))")
            XCTAssertNotNil(refCentroidY)
            if let aY = actualCentroidY, let rY = refCentroidY {
                XCTAssertEqual(aY, rY, accuracy: 2.0, "aurora vertical centroid must match without flip or shift (dark=\(dark))")
            }

            // Mean absolute channel delta stays tiny (only bilinear vs bicubic interpolation rounding on the soft 4x aurora).
            var totalDiff: Int = 0
            var maxDiff: Int = 0
            for i in 0..<actualBytes.count {
                let d = abs(Int(actualBytes[i]) - Int(refBytes[i]))
                totalDiff += d
                if d > maxDiff { maxDiff = d }
            }
            let meanDiff = Double(totalDiff) / Double(actualBytes.count)
            XCTAssertLessThan(meanDiff, 1.5, "mean channel delta must stay near zero (dark=\(dark), mean=\(meanDiff), max=\(maxDiff))")
            XCTAssertLessThanOrEqual(maxDiff, 24, "max channel delta must stay bounded (dark=\(dark), max=\(maxDiff))")
        }

        // Negative twin: outside the aurora window, rendered view has zero aurora pixels and matches stars-only paint.
        let quietCache = NightSkyCache()
        let quietView = NightSkyView(
            cache: quietCache,
            size: size,
            frame: Self.nightFrame,
            rise: Self.riseMinutes,
            set: Self.setMinutes,
            minute: Self.nonAuroraNightMinute,
            dark: true,
            watch: false,
            visible: true,
            ownsClock: false
        )
        .environment(\.displayScale, scale)
        let quietRenderer = ImageRenderer(content: quietView)
        quietRenderer.scale = scale
        let quietRendered = try XCTUnwrap(quietRenderer.cgImage)
        XCTAssertEqual(Self.auroraGreenDominantCount(Self.rgbaBytes(of: quietRendered)), 0)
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

    /// Counts pixels where green exceeds red (aurora tint 0x6CF0A8 vs warm yellow stars 0xFFCC33).
    private static func auroraGreenDominantCount(_ rgba: [UInt8]) -> Int {
        var count = 0
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let r = Int(rgba[i]), g = Int(rgba[i + 1]), a = Int(rgba[i + 3])
            if a > 4 && g > r + 4 { count += 1 }
        }
        return count
    }

    private static func auroraCentroidY(_ rgba: [UInt8], width: Int, height: Int) -> Double? {
        var weightedY = 0.0
        var totalWeight = 0.0
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let r = Int(rgba[i]), g = Int(rgba[i + 1]), a = Int(rgba[i + 3])
                if a > 4 && g > r + 4 {
                    let w = Double(g - r)
                    weightedY += Double(y) * w
                    totalWeight += w
                }
            }
        }
        guard totalWeight > 0 else { return nil }
        return weightedY / totalWeight
    }
}
#endif
