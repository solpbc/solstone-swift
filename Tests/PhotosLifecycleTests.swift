// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import XCTest
@testable import solstone_swift

@MainActor
final class PhotosLifecycleTests: XCTestCase {
    func testFreshGrantConnectsOnceAndReleasesAfterWork() async {
        var events: [String] = []
        let refresh = PhotosRefreshOpportunity(
            wantsRefresh: { true },
            connect: { events.append("connect"); return true },
            deliver: { events.append("deliver"); return true },
            release: { events.append("release") }
        )
        let grant = UUID()
        let succeeded = await refresh.run(grant: grant)
        XCTAssertTrue(succeeded)
        XCTAssertTrue(refresh.isUsingTunnel, "sibling sources can finish using this connection")
        XCTAssertEqual(events, ["connect", "deliver"])
        await refresh.end(grant: grant)
        XCTAssertFalse(refresh.isUsingTunnel)
        XCTAssertEqual(events, ["connect", "deliver", "release"])
    }

    func testExpirationWhileConnectingReleasesWithoutSending() async {
        var dial: CheckedContinuation<Bool, Never>?
        var deliveries = 0
        var releases = 0
        let refresh = PhotosRefreshOpportunity(
            wantsRefresh: { true },
            connect: { await withCheckedContinuation { dial = $0 } },
            deliver: { deliveries += 1; return true },
            release: { releases += 1 }
        )
        let grant = UUID()
        let work = Task { await refresh.run(grant: grant) }
        while dial == nil { await Task.yield() }
        XCTAssertTrue(refresh.isUsingTunnel)
        work.cancel()
        await refresh.end(grant: grant)
        dial?.resume(returning: true)
        let succeeded = await work.value
        XCTAssertFalse(succeeded)
        XCTAssertFalse(refresh.isUsingTunnel)
        XCTAssertEqual(deliveries, 0)
        XCTAssertEqual(releases, 1)
    }

    func testResolvesOnScanningDeviceAndOnAnotherDeviceWithoutGuessing() {
        let assets = ["local": 1, "mapped": 2]
        func resolve(local: String, cloud: String?) -> Int? {
            ScreenshotsPhotoKit.resolveWantedAsset(localIdentifier: local, cloudID: cloud) { assets[$0] } mapCloudID: {
                ["known-cloud-id": "mapped"][$0]
            }
        }
        XCTAssertEqual(resolve(local: "local", cloud: nil), 1)
        XCTAssertEqual(resolve(local: "foreign", cloud: "known-cloud-id"), 2)
        XCTAssertNil(resolve(local: "foreign", cloud: "unmapped"))
        XCTAssertNil(resolve(local: "foreign", cloud: nil))
    }
}
