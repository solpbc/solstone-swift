// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import XCTest

nonisolated final class LocationProjectConfigTests: XCTestCase {
    func testProjectYMLIncludesNetworkAndLocationUsageStringsAndBackgroundMode() throws {
        let projectYML = try String(contentsOf: Self.projectYMLURL(), encoding: .utf8) + String(contentsOf: Self.projectYMLURL().deletingLastPathComponent().appendingPathComponent("i18n/generated/project.yml"), encoding: .utf8)

        for key in ["NSMicrophoneUsageDescription", "NSCameraUsageDescription"] {
            let purpose = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: key) as? String)
            XCTAssertFalse(purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, key)
        }
        XCTAssertTrue(projectYML.contains(#"INFOPLIST_KEY_NSLocalNetworkUsageDescription: "connect this iphone or ipad directly to your journal when they're on the same network.""#))
        XCTAssertTrue(projectYML.contains(#"INFOPLIST_KEY_NSLocationWhenInUseUsageDescription: "the solstone app takes in where you are, as part of what you share with it. what you share stays on this device until you connect a journal for it to land in. you choose how much, and you can change that any time.""#))
        XCTAssertTrue(projectYML.contains(#"INFOPLIST_KEY_NSLocationAlwaysAndWhenInUseUsageDescription: "the solstone app takes in where you are, as part of what you share with it, including in the background. what you share stays on this device until you connect a journal for it to land in. you choose how much, and you can change that any time.""#))
        XCTAssertTrue(projectYML.contains("          - audio"))
        XCTAssertTrue(projectYML.contains("          - fetch"))
        XCTAssertTrue(projectYML.contains("          - location"))
        XCTAssertTrue(projectYML.contains("          - remote-notification"))
    }

    func testWidgetTargetIncludesOnlyLiveActivitySafeLocationSources() throws {
        let projectYML = try String(contentsOf: Self.projectYMLURL(), encoding: .utf8) + String(contentsOf: Self.projectYMLURL().deletingLastPathComponent().appendingPathComponent("i18n/generated/project.yml"), encoding: .utf8)
        let widgetBlock = try XCTUnwrap(Self.widgetTargetBlock(in: projectYML))

        for required in [
            "      - SolstoneLiveActivityWidget",
            "      - Sources/Observer/ObserverMode.swift",
            "      - Sources/Observer/ObserverLiveActivity.swift",
            "      - Sources/Design/Colors.swift",
        ] {
            XCTAssertTrue(widgetBlock.contains(required), required)
        }

        for forbidden in [
            "Sources/Location/LocationManager.swift",
            "Sources/Location/LocationProviding.swift",
            "Sources/Location/LocationUploader.swift",
            "Sources/Location/LocationTier.swift",
        ] {
            XCTAssertFalse(widgetBlock.contains(forbidden), forbidden)
        }
    }

    func testProjectYMLRegistersSolstoneURLScheme() throws {
        let projectYML = try String(contentsOf: Self.projectYMLURL(), encoding: .utf8) + String(contentsOf: Self.projectYMLURL().deletingLastPathComponent().appendingPathComponent("i18n/generated/project.yml"), encoding: .utf8)
        let appBlock = try XCTUnwrap(Self.appTargetBlock(in: projectYML))

        for required in [
            "        CFBundleURLTypes:",
            "          - CFBundleURLName: app.solstone.swift",
            "            CFBundleURLSchemes:",
            "              - solstone",
        ] {
            XCTAssertTrue(appBlock.contains(required), required)
        }
        XCTAssertFalse(appBlock.contains("Sources/Location/LocationUploader.swift"))
    }

    private static func projectYMLURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("project.yml")
    }

    private static func widgetTargetBlock(in projectYML: String) -> String? {
        guard let start = projectYML.range(of: "  SolstoneLiveActivityWidget:"),
              let end = projectYML[start.upperBound...].range(of: "  solstone-swiftTests:")
        else {
            return nil
        }
        return String(projectYML[start.lowerBound..<end.lowerBound])
    }

    private static func appTargetBlock(in projectYML: String) -> String? {
        guard let start = projectYML.range(of: "  solstone-swift:"),
              let end = projectYML[start.upperBound...].range(of: "  SolstoneNotificationService:")
        else {
            return nil
        }
        return String(projectYML[start.lowerBound..<end.lowerBound])
    }
}
