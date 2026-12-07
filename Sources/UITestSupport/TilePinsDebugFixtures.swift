// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UIKit

#if DEBUG
/// Synthetic tiles for UI tests and screenshots. Made up: no journal ever held them.
enum TilePinsDebugFixtures {
    static let iconCID = "bafkreigh2akiscaildcqabsyg3dfr6chu3fgpregiymsck7e7aqa4s52zy"

    static var pins: [TilePin] {
        [
            TilePin(
                tileID: "tl_0a1b2c3d4e5f60718293a4b5",
                manifestCID: "bafyreiei43iqqdbyvllk4uwt72k3lippamhgodlnlxuyapttkouvx4umq4",
                name: "who i talked with this month",
                icons: [TilePinIcon(src: "icon.png", cid: Self.iconCID, contentType: "image/png", sizes: "128x128", purpose: nil)],
                origin: .agent(label: "Claude"),
                pinnedAtMs: 1_765_000_000_000
            ),
            TilePin(
                tileID: "tl_1b2c3d4e5f60718293a4b5c6",
                manifestCID: "bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku",
                name: "gib the cat",
                themeColor: "#F2C14E",
                backgroundColor: "#1F3A5F",
                origin: .ownerFile,
                pinnedAtMs: 1_765_000_100_000
            ),
            TilePin(
                tileID: "tl_2c3d4e5f60718293a4b5c6d7",
                manifestCID: "bafyreibvjvcv745gig4mvqs4hctx4zfkono4rjejm2ta6gtyzkqxfjeily",
                name: "minesweeper",
                themeColor: "#CCCCCC",
                backgroundColor: "#DDDDDD",
                origin: .atprotoRecord(handleHint: "alice.example.com"),
                pinnedAtMs: 1_765_000_200_000
            ),
        ]
    }

    /// A drawn PNG, so the icon path runs through the real decoder.
    static var icons: [String: Data] {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 128, height: 128), format: {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return format
        }())
        let data = renderer.pngData { context in
            UIColor(red: 0.97, green: 0.55, blue: 0.20, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
            UIColor(red: 1, green: 0.93, blue: 0.82, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 18, y: 30, width: 52, height: 52))
            UIColor(red: 0.45, green: 0.22, blue: 0.08, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 58, y: 50, width: 52, height: 52))
        }
        return [Self.iconCID: data]
    }
}
#endif
