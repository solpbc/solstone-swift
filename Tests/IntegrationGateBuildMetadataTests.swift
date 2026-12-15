// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

// criterion 10: build metadata uses real generated values.
@MainActor
final class IntegrationGateBuildMetadataTests: XCTestCase {
    func testAppVersionReportsResolvedSPLMetadata() throws {
        let resolved = try Self.resolvedSPLRust()
        let head = try Self.gitHead()
        XCTAssertEqual(AppVersion.splIdentity, "spl-rust")
        XCTAssertEqual(AppVersion.splVersion, resolved.version)
        XCTAssertEqual(AppVersion.splRevision, resolved.revision)
        XCTAssertEqual(AppVersion.sourceCommit, head)
        XCTAssertFalse(AppVersion.buildConfiguration.isEmpty)
        XCTAssertNotEqual(AppVersion.sourceCommit, "unknown", "source commit metadata must be generated from git rev-parse HEAD")
        XCTAssertNotEqual(AppVersion.buildConfiguration, "unknown", "build configuration metadata must come from the generated xcconfig")
        XCTAssertNotEqual(AppVersion.splVersion, "unknown", "spl-rust version metadata must come from Rust/Cargo.lock")
        XCTAssertNotEqual(AppVersion.splRevision, "unknown", "spl-rust revision metadata must come from Rust/Cargo.lock")
    }

    private static func resolvedSPLRust() throws -> (version: String, revision: String) {
        let url = StringLiteralGrepSupport.worktreeRoot()
            .appendingPathComponent("Rust/Cargo.lock")
        let text = try String(contentsOf: url, encoding: .utf8)
        let blocks = text.components(separatedBy: "\n[[package]]\n")
        for block in blocks {
            guard block.contains("name = \"spl-client\"") else { continue }
            var version: String?
            var revision: String?
            for line in block.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("version = \""), trimmed.hasSuffix("\"") {
                    version = String(trimmed.dropFirst("version = \"".count).dropLast())
                } else if trimmed.hasPrefix("source = \"git+https://github.com/solpbc/spl-rust"),
                          let hashIndex = trimmed.lastIndex(of: "#") {
                    let tail = String(trimmed[trimmed.index(after: hashIndex)...])
                    if tail.hasSuffix("\"") {
                        revision = String(tail.dropLast()).lowercased()
                    }
                }
            }
            if let version, let revision {
                return (version, revision)
            }
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    private static func gitHead() throws -> String {
        let root = StringLiteralGrepSupport.worktreeRoot()
        let gitURL = try Self.gitDirectoryURL(root: root)
        let head = try Self.trimmedContents(of: gitURL.appendingPathComponent("HEAD"))
        guard head.hasPrefix("ref: ") else {
            return head
        }
        let refPath = String(head.dropFirst("ref: ".count))
        let localRef = gitURL.appendingPathComponent(refPath)
        if let commit = try? Self.trimmedContents(of: localRef) {
            return commit
        }
        let commonURL = try Self.commonGitDirectoryURL(gitURL: gitURL)
        return try Self.trimmedContents(of: commonURL.appendingPathComponent(refPath))
    }

    private static func gitDirectoryURL(root: URL) throws -> URL {
        let dotGit = root.appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return dotGit
        }
        let content = try Self.trimmedContents(of: dotGit)
        let prefix = "gitdir: "
        guard content.hasPrefix(prefix) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let path = String(content.dropFirst(prefix.count))
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return root.appendingPathComponent(path, isDirectory: true)
    }

    private static func commonGitDirectoryURL(gitURL: URL) throws -> URL {
        let commonDirURL = gitURL.appendingPathComponent("commondir")
        guard let value = try? Self.trimmedContents(of: commonDirURL) else {
            return gitURL
        }
        if value.hasPrefix("/") {
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        return gitURL.appendingPathComponent(value, isDirectory: true)
    }

    private static func trimmedContents(of url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
