// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import XCTest

nonisolated final class ShareExtensionActivationRuleTests: XCTestCase {
    func testPlainTextActivationRuleIsPresentInProjectAndPlist() throws {
        let projectYML = try String(contentsOf: Self.projectYMLURL(), encoding: .utf8)
        let infoPlist = try String(contentsOf: Self.infoPlistURL(), encoding: .utf8)
        // project.yml generates the plist; the two must carry the same rule. What the rule admits is
        // tested by evaluating it (ShareImportCoordinatorTests.testShareSheetOffersAnyFileButNotABareLink).
        let plist = try XCTUnwrap(NSDictionary(contentsOf: Self.infoPlistURL()))
        let attributes = try XCTUnwrap((plist["NSExtension"] as? NSDictionary)?["NSExtensionAttributes"] as? NSDictionary)
        let rule = try XCTUnwrap(attributes["NSExtensionActivationRule"] as? String)
        let preprocessing = try XCTUnwrap(attributes["NSExtensionJavaScriptPreprocessingFile"] as? String)
        XCTAssertEqual(preprocessing, "SharePreprocessing")
        XCTAssertTrue(projectYML.contains("NSExtensionActivationRule: " + rule))
        XCTAssertTrue(projectYML.contains("NSExtensionJavaScriptPreprocessingFile: " + preprocessing))
        XCTAssertFalse(infoPlist.isEmpty)
        let targetBlock = try XCTUnwrap(Self.shareExtensionTargetBlock(in: projectYML))
        XCTAssertTrue(targetBlock.contains("- path: SolstoneShareExtension/SharePreprocessing.js\n        buildPhase: resources"))
        XCTAssertTrue(targetBlock.contains("- SharePreprocessing.js"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: Self.preprocessingJSURL().path))
        XCTAssertFalse(targetBlock.contains("Sources/ShareImport/ImporterServerURL.swift"))
        XCTAssertFalse(targetBlock.contains("Sources/Transfer/"))
        XCTAssertFalse(targetBlock.contains("ShareImportTransfer"))
    }

    private static func projectYMLURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("project.yml")
    }

    private static func infoPlistURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("SolstoneShareExtension")
            .appendingPathComponent("Info.plist")
    }

    private static func preprocessingJSURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("SolstoneShareExtension")
            .appendingPathComponent("SharePreprocessing.js")
    }

    private static func shareExtensionTargetBlock(in projectYML: String) -> String? {
        guard let start = projectYML.range(of: "  SolstoneShareExtension:"),
              let end = projectYML[start.upperBound...].range(of: "  SolstoneLiveActivityWidget:")
        else {
            return nil
        }
        return String(projectYML[start.lowerBound..<end.lowerBound])
    }
}
