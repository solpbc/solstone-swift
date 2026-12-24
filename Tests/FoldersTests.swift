// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreGraphics
import Foundation
import os
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import solstone_swift

private nonisolated final class StubFolderClock: FolderClock, @unchecked Sendable {
    private let lock = NSLock()
    private var _ms: Int64
    private let offset: Int
    var timeZone: TimeZone { TimeZone(secondsFromGMT: self.offset)! }

    init(ms: Int64, offsetSeconds: Int = 0) {
        self._ms = ms
        self.offset = offsetSeconds
    }

    func nowMs() -> Int64 {
        self.lock.withLock { self._ms }
    }

    func offsetSeconds(at ms: Int64) -> Int {
        self.offset
    }

    func advance(ms delta: Int64) {
        self.lock.withLock { self._ms += delta }
    }
}

private nonisolated final class StubFoldersTransport: FoldersTransport, @unchecked Sendable {
    private let lock = NSLock()
    var capability: Bool? = true
    var facets: (FolderFacetsAvailability, [FolderFacet]) = (.ready, [
        FolderFacet(name: "personal", title: "Personal", color: "#2f6fdd"),
        FolderFacet(name: "work", title: "Work", color: "#9A5B25"),
    ])
    var supported: FolderSupportedList? = .default
    var estimate: FolderBackfillEstimate? = FolderBackfillEstimate(
        segments: 2, days: 1, thoughts: 2, alreadyInJournal: 0, fromJournal: true
    )
    var nextOutcomes: [FolderDeliveryOutcome] = []
    private(set) var uploaded: [FolderSegmentDelivery] = []
    private(set) var payloads: [Data] = []
    private(set) var estimateCalls: [(String, [FolderEstimateItem])] = []

    func checkCapability() async -> Bool? {
        self.lock.withLock { self.capability }
    }

    func fetchFacets() async -> (FolderFacetsAvailability, [FolderFacet]) {
        self.lock.withLock { self.facets }
    }

    var delaySupported = false

    func fetchSupported() async -> FolderSupportedList? {
        if self.delaySupported { try? await Task.sleep(for: .milliseconds(25)) }
        return self.lock.withLock { self.supported }
    }

    var onEstimate: (@Sendable () async -> Void)?

    func fetchEstimate(folderID: String, items: [FolderEstimateItem]) async -> FolderBackfillEstimate? {
        await self.onEstimate?()
        return self.lock.withLock {
            self.estimateCalls.append((folderID, items))
            return self.estimate
        }
    }

    func uploadSegment(
        _ delivery: FolderSegmentDelivery,
        supported: FolderSupportedList,
        canSend: @escaping @Sendable () async -> Bool,
        readContent: @escaping @Sendable (FolderStagedContentFile) -> Data?
    ) async -> FolderDeliveryOutcome {
        guard await canSend() else { return .hold }
        // Exercise content reading just like the live client does.
        for staged in delivery.contentFiles {
            if let data = readContent(staged) {
                self.lock.withLock { self.payloads.append(data) }
            }
        }
        return self.lock.withLock {
            self.uploaded.append(delivery)
            if !self.nextOutcomes.isEmpty {
                return self.nextOutcomes.removeFirst()
            }
            return .delivered
        }
    }

    func recordedUploads() -> [FolderSegmentDelivery] {
        self.lock.withLock { self.uploaded }
    }
}

/// The shipping client for uploads, and the stub for the rest.
private nonisolated final class LiveUploadsTransport: FoldersTransport, @unchecked Sendable {
    let stub = StubFoldersTransport()
    let client: AuthenticatedFoldersClient
    private let state = OSAllocatedUnfairLock<[FolderDeliveryOutcome]>(initialState: [])
    /// Runs once an upload has been refused and before the engine hears of it.
    let onRefusal: @Sendable () -> Void
    var outcomes: [FolderDeliveryOutcome] { self.state.withLock { $0 } }

    init(client: AuthenticatedFoldersClient, onRefusal: @escaping @Sendable () -> Void) {
        self.client = client
        self.onRefusal = onRefusal
    }

    func checkCapability() async -> Bool? { await self.stub.checkCapability() }
    func fetchFacets() async -> (FolderFacetsAvailability, [FolderFacet]) { await self.stub.fetchFacets() }
    func fetchSupported() async -> FolderSupportedList? { await self.stub.fetchSupported() }
    func fetchEstimate(folderID: String, items: [FolderEstimateItem]) async -> FolderBackfillEstimate? {
        await self.stub.fetchEstimate(folderID: folderID, items: items)
    }

    func uploadSegment(
        _ delivery: FolderSegmentDelivery,
        supported: FolderSupportedList,
        canSend: @escaping @Sendable () async -> Bool,
        readContent: @escaping @Sendable (FolderStagedContentFile) -> Data?
    ) async -> FolderDeliveryOutcome {
        let outcome = await self.client.uploadSegment(delivery, supported: supported, canSend: canSend, readContent: readContent)
        self.state.withLock { $0.append(outcome) }
        if outcome == .timeCalled { self.onRefusal() }
        return outcome
    }

    func untilAllowedAgain() async { await self.client.untilAllowedAgain() }
}

private nonisolated final class ThreadCheckingFileSystem: FolderFileSystem, @unchecked Sendable {
    private let inner = LiveFolderFileSystem()
    private let lock = NSLock()
    private(set) var walkedOnMainThread = false
    var forceIncomplete = false
    var forceProbeError: Error? = nil
    var forceWalkError: Error? = nil
    /// Relative paths treated as iCloud-only (dataless): listed with real metadata, unreadable until fetched.
    var placeholders: Set<String> = []
    var fetchSucceeds = true
    /// Paths whose download always fails.
    var failingPaths: Set<String> = []
    private(set) var placeholderReads: [String] = []
    private(set) var fetched: [String] = []
    private(set) var released: [String] = []

    func probePickedFolder(url: URL) throws -> FolderProbeResult {
        if let err = self.lock.withLock({ self.forceProbeError }) {
            throw err
        }
        return try self.inner.probePickedFolder(url: url)
    }

    func walk(bookmarkData: Data?, fallbackPath: String, isCloudProvider: Bool) throws -> FolderWalkOutcome {
        let onMain = Thread.isMainThread
        self.lock.withLock {
            if onMain { self.walkedOnMainThread = true }
        }
        if let err = self.lock.withLock({ self.forceWalkError }) {
            throw err
        }
        var outcome = try self.inner.walk(bookmarkData: bookmarkData, fallbackPath: fallbackPath, isCloudProvider: isCloudProvider)
        if self.forceIncomplete {
            outcome.complete = false
            outcome.unreadable += 1
        }
        let cloudOnly = self.lock.withLock { self.placeholders }
        for i in outcome.files.indices where cloudOnly.contains(outcome.files[i].relPath) {
            outcome.files[i].isPlaceholder = true
            outcome.files[i].isScreenshot = false
            outcome.placeholdersSkipped += 1
        }
        return outcome
    }

    func readFile(bookmarkData: Data?, fallbackPath: String, relPath: String, maxBytes: UInt64) throws -> Data? {
        let cloudOnly = self.lock.withLock {
            let isPlaceholder = self.placeholders.contains(relPath)
            if isPlaceholder { self.placeholderReads.append(relPath) }
            return isPlaceholder
        }
        if cloudOnly { return nil }
        return try self.inner.readFile(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, maxBytes: maxBytes)
    }

    func fileExists(bookmarkData: Data?, fallbackPath: String, relPath: String, requireLocal: Bool) -> Bool {
        if requireLocal && self.lock.withLock({ self.placeholders.contains(relPath) }) { return false }
        return self.inner.fileExists(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath, requireLocal: requireLocal)
    }

    func fetchFromCloud(bookmarkData: Data?, fallbackPath: String, relPath: String, timeout: TimeInterval) -> Bool {
        self.lock.withLock {
            self.fetched.append(relPath)
            guard self.fetchSucceeds, !self.failingPaths.contains(relPath) else { return false }
            self.placeholders.remove(relPath)
            return true
        }
    }

    func releaseCloudDownload(bookmarkData: Data?, fallbackPath: String, relPath: String, sizeBytes: UInt64, mtimeMs: Int64) {
        self.lock.withLock {
            self.released.append(relPath)
            self.placeholders.insert(relPath)
        }
    }

    func markPlaceholders(_ paths: Set<String>) {
        self.lock.withLock { self.placeholders.formUnion(paths) }
    }

    func snapshot() -> (reads: [String], fetched: [String], released: [String]) {
        self.lock.withLock { (self.placeholderReads, self.fetched, self.released) }
    }

    func fileMetadata(bookmarkData: Data?, fallbackPath: String, relPath: String) -> FolderPlatformMetadata? {
        self.inner.fileMetadata(bookmarkData: bookmarkData, fallbackPath: fallbackPath, relPath: relPath)
    }
}

final class FoldersTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in self.tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        self.tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folders-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.tempDirs.append(dir)
        return dir
    }

    private func writeFile(_ url: URL, data: Data, mtimeMs: Int64) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        let date = Date(timeIntervalSince1970: Double(mtimeMs) / 1_000.0)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func makeTinyGIF() -> Data {
        // Minimal 1x1 GIF89a image.
        Data([
            0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00, 0x00,
            0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x2C, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00,
            0x01, 0x00, 0x00, 0x02, 0x02, 0x44, 0x01, 0x00, 0x3B,
        ])
    }

    // MARK: - Classification & Triage Ruleset 8

    func testPartialsJunkAndICloudStubsFilteredDeterministically() {
        XCTAssertTrue(FoldersClassifier.isPartialDownload("installer.dmg.crdownload"))
        XCTAssertTrue(FoldersClassifier.isPartialDownload("archive.tar.part"))
        XCTAssertTrue(FoldersClassifier.isPartialDownload("movie.mp4.download"))
        XCTAssertTrue(FoldersClassifier.isPartialDownload("doc.pdf.filepart"))
        XCTAssertTrue(FoldersClassifier.isPartialDownload("draft.tmp"))
        XCTAssertFalse(FoldersClassifier.isPartialDownload("report.pdf"))

        XCTAssertTrue(FoldersClassifier.isJunkEntry(".DS_Store"))
        XCTAssertTrue(FoldersClassifier.isJunkEntry(".git"))
        XCTAssertTrue(FoldersClassifier.isJunkEntry("Thumbs.db"))
        XCTAssertTrue(FoldersClassifier.isJunkEntry("~$contract.docx"))
        XCTAssertTrue(FoldersClassifier.isJunkEntry("notes.md~"))
        XCTAssertFalse(FoldersClassifier.isJunkEntry("todo.md"))

        XCTAssertTrue(FoldersClassifier.isICloudStubName(".report.pdf.icloud"))
        XCTAssertFalse(FoldersClassifier.isICloudStubName(".icloud"))
        XCTAssertFalse(FoldersClassifier.isICloudStubName("report.pdf"))
    }

    func testSortingTableRoutesKindsRespects64MiBCapAndSwitches() {
        let supported = FolderSupportedList.default
        let allOn = FolderKinds.allOn

        func assertClass(
            _ ext: String?,
            _ size: UInt64,
            screenshot: Bool = false,
            bytes: Data? = nil,
            kinds: FolderKinds = allOn,
            expectedKind: FolderFileKind,
            expectedDelivery: FolderDeliveryMode
        ) {
            let (kind, delivery) = FoldersClassifier.classifyFile(
                extensionLower: ext,
                sizeBytes: size,
                isScreenshot: screenshot,
                noteBytes: bytes,
                kinds: kinds,
                supported: supported
            )!
            XCTAssertEqual(kind, expectedKind)
            XCTAssertEqual(delivery, expectedDelivery)
        }

        assertClass("md", 120, bytes: Data("short note".utf8), expectedKind: .note, expectedDelivery: .content)
        assertClass("pdf", 400_000, expectedKind: .document, expectedDelivery: .content)
        assertClass("vtt", 8_000, expectedKind: .transcript, expectedDelivery: .content)
        assertClass("png", 50_000, screenshot: true, expectedKind: .screenshot, expectedDelivery: .content)
        assertClass("png", 50_000, screenshot: false, expectedKind: .photo, expectedDelivery: .content)
        // Unsupported binary / office files -> metadataOnly when `other` is on.
        assertClass("docx", 120_000, expectedKind: .other, expectedDelivery: .metadataOnly)
        assertClass("bin", 10_000, expectedKind: .other, expectedDelivery: .metadataOnly)
        // Over 64 MiB -> metadataOnly even for PDF.
        assertClass("pdf", supported.maxContentBytes + 1, kinds: FolderKinds(other: false), expectedKind: .document, expectedDelivery: .metadataOnly)
        // Turning off documents with `other` on falls back to metadataOnly; both off ignores.
        var noDocs = allOn
        noDocs.documents = false
        assertClass("pdf", 10_000, kinds: noDocs, expectedKind: .document, expectedDelivery: .metadataOnly)
        noDocs.other = false
        assertClass("pdf", 10_000, kinds: noDocs, expectedKind: .document, expectedDelivery: .ignore)
    }

    @MainActor
    func testAnOnlineJournalWithoutFoldersReadsAsNeedingAnUpdateNotOffline() async throws {
        let root = try self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = StubFoldersTransport()
        let engine = FoldersEngine(store: FoldersStore(fileURL: root.appendingPathComponent("ledger.json")),
                                   transport: transport, clock: StubFolderClock(ms: 1_795_700_000_000))
        engine.isPairedProvider = { true }

        transport.capability = nil
        await engine.refreshJournalMetadata()
        XCTAssertEqual(engine.facetsAvailability, .offline)

        transport.capability = false
        await engine.refreshJournalMetadata()
        XCTAssertEqual(engine.capabilityListed, false)
        XCTAssertEqual(engine.facetsAvailability, .needsJournalUpdate)

        transport.capability = true
        await engine.refreshJournalMetadata()
        XCTAssertEqual(engine.facetsAvailability, .ready)
    }

    /// Row 18, folders: the same as for transfers.
    @MainActor
    func testAFolderUploadRefusedAfterTheCallWaitsWithoutADelay() async throws {
        for what in ["a reason", "the front", "before it waits"] {
            let root = try self.makeTempDir()
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = root.appendingPathComponent("Notes", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let now: Int64 = 1_795_700_000_000
            try self.writeFile(folder.appendingPathComponent("made-up.md"), data: Data("made up".utf8), mtimeMs: now - 600_000)

            let server = try FenceServer(page: "ok")
            let port = Int(try await server.start())
            defer { server.stop() }
            let time = LoopbackFakeTime()
            let loopback = LoopbackGuard(isOurs: { _ in true }, time: time.time, allowsAnyPort: false)
            _ = loopback.bound(port: port)
            let pass = try await loopback.pass(for: URL(string: "http://127.0.0.1:\(port)/made-up"))
            time.call()
            pass.end()
            let reason = loopback.reason(.backgroundGrant)
            let transport = LiveUploadsTransport(
                client: AuthenticatedFoldersClient(
                    localPortProvider: { port },
                    isPairedProvider: { true },
                    admitSend: { true },
                    pairingGeneration: { 1 },
                    loopback: loopback
                ),
                onRefusal: { if what == "before it waits" { reason.begin() } }
            )
            let engine = FoldersEngine(
                store: FoldersStore(fileURL: root.appendingPathComponent("ledger.json")),
                transport: transport,
                clock: StubFolderClock(ms: now)
            )
            engine.isPairedProvider = { true }
            let picked = await engine.handlePickedFolder(url: folder)
            let id = try XCTUnwrap(picked)
            await engine.refreshJournalMetadata()
            _ = await engine.confirmFolder(folderID: id, range: .everything)

            func waitUntil(_ condition: () -> Bool) async throws {
                let deadline = ContinuousClock.now + .seconds(5)
                while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            }
            try await waitUntil { !transport.outcomes.isEmpty }
            XCTAssertEqual(transport.outcomes.first, .timeCalled, what)
            if what != "before it waits" {
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(transport.outcomes, [.timeCalled], "\(what): it kept asking")
                XCTAssertEqual(server.total, 0, what)
                let waiting = try XCTUnwrap(engine.folder(id: id)?.pending.first)
                XCTAssertEqual(waiting.tries, 0, what)
                XCTAssertNil(waiting.retryAtMs, "\(what): a delay was saved")
            }
            if what == "a reason" { reason.begin() }
            if what == "the front" { loopback.appMoved(toBackground: false) }
            try await waitUntil { server.total == 1 }
            XCTAssertEqual(server.paths, ["/app/devices/ingest"], what)
            reason.end()
        }
    }

    @MainActor
    func testStructuredExportLargerThanANoteKeepsItsTranscriptBytes() async throws {
        let root = try self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sentence = String(repeating: "conversation ", count: 512)
        let rows = (0..<640).map { "\($0 * 1000)\t\($0 * 1000 + 999)\t\(sentence)" }
        let data = Data(("start\tend\ttext\n" + rows.joined(separator: "\n")).utf8)
        var rules = FolderSupportedList.default
        rules.transcriptExtensions.insert("tsv")
        XCTAssertGreaterThan(UInt64(data.count), rules.maxNoteBytes)
        let now: Int64 = 1_795_700_000_000
        try self.writeFile(folder.appendingPathComponent("interview.tsv"), data: data, mtimeMs: now - 600_000)
        let transport = StubFoldersTransport()
        transport.supported = rules
        let engine = FoldersEngine(store: FoldersStore(fileURL: root.appendingPathComponent("ledger.json")),
                                   transport: transport, clock: StubFolderClock(ms: now))
        engine.isPairedProvider = { true }
        let selected = await engine.handlePickedFolder(url: folder)
        let id = try XCTUnwrap(selected)
        await engine.refreshJournalMetadata()
        engine.setKinds(folderID: id, kinds: FolderKinds(notes: false, other: false))
        let confirmed = await engine.confirmFolder(folderID: id, range: .everything)
        XCTAssertTrue(confirmed)
        XCTAssertEqual(transport.recordedUploads().flatMap(\.contentFiles).map(\.relPath), ["interview.tsv"])
        XCTAssertEqual(engine.folder(id: id)?.files["interview.tsv"]?.kind, .transcript)
    }

    @MainActor
    func testOnlyOrdinaryDocumentLeavesFolderWhenTranscriptsAreOff() async throws {
        let root = try self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = Data("id\tname\n0\tHi".utf8)
        var rules = FolderSupportedList.default
        rules.transcriptExtensions.insert("tsv")
        rules.documentExtensions.insert("tsv")
        let now: Int64 = 1_795_700_000_000
        try self.writeFile(folder.appendingPathComponent("table.tsv"), data: data, mtimeMs: now - 600_000)
        for (name, start) in [("valid", "0"), ("damaged", "x")] {
            try self.writeFile(folder.appendingPathComponent("\(name).tsv"),
                               data: Data(" start\tend\ttext \n\(start)\t1\tHi".utf8), mtimeMs: now - 600_000)
        }
        let transport = StubFoldersTransport()
        transport.supported = rules
        let engine = FoldersEngine(store: FoldersStore(fileURL: root.appendingPathComponent("ledger.json")),
                                   transport: transport, clock: StubFolderClock(ms: now))
        engine.isPairedProvider = { true }
        let selected = await engine.handlePickedFolder(url: folder)
        let id = try XCTUnwrap(selected)
        await engine.refreshJournalMetadata()
        engine.setKinds(folderID: id, kinds: FolderKinds(notes: false, transcripts: false, other: false))
        let preview = await engine.computePreview(folderID: id, range: .everything)
        XCTAssertEqual(preview?.contentItems, 1)
        let items = try XCTUnwrap(transport.estimateCalls.last?.1)
        XCTAssertEqual(items.map(\.path), ["table.tsv"])
        let item = try XCTUnwrap(items.first)
        XCTAssertTrue(item.hasContent)
        XCTAssertEqual(item.kindHint, "documents")
        XCTAssertEqual(preview?.estimate?.fromJournal, true)
        transport.estimate = nil
        let local = await engine.computePreview(folderID: id, range: .everything)
        XCTAssertEqual(local?.estimate?.fromJournal, false)
        XCTAssertEqual(local?.contentItems, 1)
        XCTAssertEqual(item.contentHash, folderSHA256Hex(data))
        XCTAssertTrue(transport.recordedUploads().isEmpty)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await engine.confirmFolder(folderID: id, range: .everything)
        }.value
        XCTAssertFalse(cancelled)
        XCTAssertTrue(transport.recordedUploads().isEmpty)
        XCTAssertTrue(engine.folder(id: id)?.files.isEmpty == true)

        let confirmed = await engine.confirmFolder(folderID: id, range: .everything)
        XCTAssertTrue(confirmed)
        let files = transport.recordedUploads().flatMap(\.contentFiles)
        XCTAssertEqual(files.map(\.relPath), ["table.tsv"])
        XCTAssertEqual(files.first?.contentHash, folderSHA256Hex(data))
        await engine.scanAll()
        XCTAssertEqual(transport.payloads, [data])
    }

    func testStructuredAndLongMarkdownPromoteToDocument() {
        let supported = FolderSupportedList.default
        var structured = "# Chapter One\n\n## Section A\n\n"
        for _ in 0..<1_500 {
            structured += "prose "
        }
        XCTAssertEqual(FoldersClassifier.classifyTextFile(Data(structured.utf8), supported: supported), .document)

        let shortNote = Data("# Todo\n\n- check build\n- ship\n".utf8)
        XCTAssertEqual(FoldersClassifier.classifyTextFile(shortNote, supported: supported), .note)
    }

    func testNoteNetLineDiffDetectsRealChangesAndSuppressesReverts() {
        XCTAssertNil(FoldersClassifier.netLineDiff(before: "a\nb\n", after: "a\nb\n"))
        let diff = FoldersClassifier.netLineDiff(
            before: "first\nsecond\nthird\n",
            after: "first\nsecond revised\nthird\nfourth\n"
        )
        XCTAssertNotNil(diff)
        XCTAssertTrue(diff!.contains("- second\n"))
        XCTAssertTrue(diff!.contains("+ second revised\n"))
        XCTAssertTrue(diff!.contains("+ fourth\n"))
    }

    func testOverlapLinesAreChosenByTargetAndCarryItsName() {
        let folder = FolderOverlapTarget.folder(id: "downloads-12345678", name: "Downloads")
        let vault = FolderOverlapTarget.obsidian(name: "field notes")
        XCTAssertEqual(FoldersVocabulary.overlapHeading(folder), AppStrings.ios_folders_overlapheading_folder("Downloads"))
        XCTAssertEqual(FoldersVocabulary.overlapHeading(vault), AppStrings.ios_folders_overlapheading_obsidian("field notes"))
        XCTAssertEqual(FoldersVocabulary.overlapFact(folder), AppStrings.ios_folders_overlapfact_folder("Downloads"))
        XCTAssertEqual(FoldersVocabulary.overlapFact(vault), AppStrings.ios_folders_overlapfact_obsidian("field notes"))
    }

    func testOverlapDetectionAndFolderIDFormat() {
        let outcomeObsidian = FoldersClassifier.detectOverlap(
            candidateCanonicalPath: "/var/mobile/Vault/sub",
            obsidianVault: (canonicalPath: "/var/mobile/Vault", name: "field notes"),
            existingFolders: []
        )
        XCTAssertEqual(outcomeObsidian, .overlap(.obsidian(name: "field notes")))

        let outcomeDup = FoldersClassifier.detectOverlap(
            candidateCanonicalPath: "/var/mobile/Downloads",
            obsidianVault: nil,
            existingFolders: [(id: "downloads-12345678", canonicalPath: "/var/mobile/Downloads", name: "Downloads")]
        )
        XCTAssertEqual(outcomeDup, .alreadyAdded(id: "downloads-12345678", name: "Downloads"))

        let outcomeChild = FoldersClassifier.detectOverlap(
            candidateCanonicalPath: "/var/mobile/Downloads/Receipts",
            obsidianVault: nil,
            existingFolders: [(id: "downloads-12345678", canonicalPath: "/var/mobile/Downloads", name: "Downloads")]
        )
        XCTAssertEqual(outcomeChild, .overlap(.folder(id: "downloads-12345678", name: "Downloads")))

        let id = FoldersClassifier.makeFolderID(name: "My Work Docs!", canonicalPath: "/tmp/My Work Docs!")
        XCTAssertLessThanOrEqual(id.count, 64)
        XCTAssertNotNil(id.range(of: "^[a-z0-9][a-z0-9_-]{0,63}$", options: .regularExpression))
    }

    func testRangeUsesCivilMidnightAcrossDSTAndMonthEnds() throws {
        let tz = try XCTUnwrap(TimeZone(identifier: "America/Denver"))
        let iso = ISO8601DateFormatter()
        func ms(_ s: String) throws -> Int64 {
            Int64(try XCTUnwrap(iso.date(from: s)).timeIntervalSince1970 * 1_000)
        }
        let now = try ms("2024-08-31T17:45:00Z")
        XCTAssertEqual(FolderBackfillRange.fromToday.startMs(nowMs: now, timeZone: tz), try ms("2024-08-31T06:00:00Z"))
        XCTAssertEqual(FolderBackfillRange.last30Days.startMs(nowMs: now, timeZone: tz), try ms("2024-08-01T06:00:00Z"))
        XCTAssertEqual(FolderBackfillRange.last6Months.startMs(nowMs: now, timeZone: tz), try ms("2024-02-29T07:00:00Z"))
        let leap = try ms("2024-02-29T18:00:00Z")
        XCTAssertEqual(FolderBackfillRange.lastYear.startMs(nowMs: leap, timeZone: tz), try ms("2023-02-28T07:00:00Z"))
    }

    private func checkStructuredDelivery(_ list: FolderSupportedList) throws {
        let header = "start\tend\ttext\n0\t1\t"
        let html = #"<div class="page_body chat_page"><div class="history"><div class="message default"><div class="text">"#
        let csv = "Speaker,Start Time,End Time,Sentence\nA,00:01,00:03,"
        let examples: [(String, String, FolderFileKind)] = [
            ("tsv", " start\tend\ttext \n0\t1\tHi", .transcript),
            ("tsv", header + String(repeating: "a", count: 8168), .transcript),
            ("tsv", header + String(repeating: "a", count: 8169), .other),
            ("tsv", header + "   ", .other),
            ("tsv", "start\tend\ttext\nx\t1\tHi", .other),
            ("tsv", "start\tend\ttext\n0\t2592001000\tHi", .other),
            ("tsv", "id\tname\n0\tHi", .document),
            ("csv", csv + "Hi", .transcript),
            ("csv", csv + "\"open", .other),
            ("csv", "a,b\n1,2", .document),
            ("html", html + "Hi</div></div></div></div>", .transcript),
            ("html", html, .other),
            ("html", "<p>Hi</p>", .document)
        ]
        for (ext, text, expected) in examples {
            for transcripts in [false, true] {
                for other in [false, true] {
                    let kinds = FolderKinds(documents: !transcripts, transcripts: transcripts, other: other)
                    let (kind, delivery) = try XCTUnwrap(FoldersClassifier.classifyFile(
                        extensionLower: ext, sizeBytes: UInt64(text.utf8.count), isScreenshot: false,
                        noteBytes: Data(text.utf8), kinds: kinds, supported: list
                    ))
                    XCTAssertEqual(kind, expected, ext)
                    let enabled = expected == .transcript ? transcripts : expected == .document && !transcripts
                    XCTAssertEqual(delivery, enabled ? .content : (other ? .metadataOnly : .ignore), ext)
                }
            }
        }
    }

    // MARK: - Protocol-v3 Wire Conformance

    func testParsesSupportedFacetsAndEstimatePayloads() throws {
        let supportedRaw = Data("""
        {
          "version": 1,
          "ruleset_version": 8,
          "window_seconds": 300,
          "max_file_bytes": 67108864,
          "max_note_bytes": 4194304,
          "max_image_pixels": 67108864,
          "document_revision_cooldown_seconds": 3600,
          "kinds": {
            "notes": { "extensions": ["md", "markdown", "txt", "log"], "mode": "first_sight_and_net_change" },
            "documents": {
              "extensions": ["pdf", "md", "markdown", "txt", "log", "csv", "tsv", "html"],
              "mode": "each_revision",
              "thresholds": {
                "structured_prose_min_words": 1500,
                "structured_prose_min_heading_levels": 2,
                "long_prose_min_words": 5000
              }
            },
            "transcripts": { "extensions": ["vtt", "srt", "txt", "csv", "tsv", "html", "json"], "mode": "each_revision" },
            "screenshots": { "extensions": ["png", "jpg", "jpeg", "webp"], "convert_to_png_on_device": ["heic", "gif"], "mode": "once" },
            "photos": { "extensions": ["png", "jpg", "jpeg", "webp"], "convert_to_png_on_device": ["heic", "gif"], "mode": "once" },
            "other": { "extensions": [], "mode": "metadata_only" }
          }
        }
        """.utf8)
        let parsed = try XCTUnwrap(FoldersWire.parseSupportedList(supportedRaw))
        XCTAssertTrue(parsed.fromJournal)
        try checkStructuredDelivery(parsed)
        XCTAssertEqual(parsed.rulesetVersion, 8)
        XCTAssertEqual(parsed.maxContentBytes, 67_108_864)
        XCTAssertEqual(parsed.maxNoteBytes, 4_194_304)
        XCTAssertEqual(parsed.maxImagePixels, 67_108_864)
        XCTAssertEqual(parsed.documentRevisionCooldownMs, 3_600_000)
        XCTAssertTrue(parsed.documentExtensions.contains("pdf"))
        XCTAssertFalse(parsed.documentExtensions.contains("docx"))
        XCTAssertTrue(parsed.transcriptExtensions.contains("vtt"))
        XCTAssertTrue(parsed.convertibleImageExtensions.contains("heic"))

        let border = String(repeating: "=", count: 62)
        let examples: [(String, String)] = [
            ("log", "--- Log opened Tue Sep 3 00:00:00 2024\n00:00 -!- lio has joined\n00:01 <@lio> Ready.\n00:01 < val> Over here.\n00:02 <@lio> Coming."),
            ("txt", "\(border)\nGuild: Potters\nChannel: firing\n\(border)\n[4/7/2025 10:02 AM] lio\nReady.\n[4/7/2025 10:03 AM] val\nComing.\n\(border)\nExported 2 message(s)\n\(border)"),
            ("txt", "Unknown Speaker  0:04\nThe wind is picking up.\nUnknown Speaker  2:13\nThe smaller boats have tied up.\nTranscribed by https://otter.ai"),
            ("txt", "\u{200e}[17/08/2025, 09:01:01] Pia: Where is the shelf?\n[17/08/2025, 09:01:03] Ivo: Around the corner."),
            ("txt", "8/17/25, 9:01 AM - Pia: Where is it?\n8/17/25, 9:02\u{202f}AM - Ivo: At the shop."),
            ("json", #"{"language":"en","text":"hi","segments":[{"start":0,"end":1,"text":"hi"}]}"#),
            ("json", #"{"text":"hi","segments":[{"speaker":"A","start":0,"end":2,"text":"hi"}]}"#),
            ("json", #"{"version":"1.0","segments":[{"startTime":0,"endTime":1,"body":"hi"}]}"#),
            ("json", #"[{"type":"message","ts":"1730000000.000123","user":"A","text":"hi"}]"#),
            ("json", #"{"type":"personal_chat","messages":[{"type":"message","date_unixtime":"1730000000","from":"A","text":"hi"}]}"#),
            ("tsv", "start\tend\ttext\n0\t120\tReady."),
            ("csv", "Speaker,Start Time,End Time,Sentence\nA,00:01,00:03,\"Hello, there\""),
            ("html", #"<div class="page_body chat_page"><div class="history"><div class="message default"><div class="text">Hi</div></div></div></div>"#),
            ("md", "**User:** Hello\n**Assistant:** Here I am."),
            ("txt", "10:07:10 From Ivo : Hold it.\n10:07:12 From Pia to Everyone : Holding.")
        ]
        for (ext, item) in examples {
            XCTAssertEqual(FolderTranscriptLayout.recognize(ext, data: Data(item.utf8)), .transcript, ext)
        }
        for (ext, item) in [("json", #"{"type":"personal_chat","messages":[{"type":"message","date_unixtime":"1730000000","text":"hi"}]}"#),
                            ("json", #"{"rows":[{"text":"hi"}]}"#), ("csv", "name,items\nA,2"),
                            ("tsv", "start\tend\ttext\nabc\t123\tbroken"), ("html", "<p>message history text</p>"),
                            ("txt", "Unknown Speaker  0:04\nWind.\nUnknown Speaker  2:13\nBoats."),
                            ("txt", "I meant to find this later.\nTranscribed by https://otter.ai"),
                            ("txt", "Guild: Potters\nChannel: firing\n[4/7/2025 10:02 AM] lio\nReady."),
                            ("log", "Kiln maintenance notes\n00:01 <@lio> Ready.\n00:02 < val> Over here.\n00:03 <@lio> Coming."),
                            ("txt", "Groceries:\nBread\nMilk")] {
            XCTAssertNotEqual(FolderTranscriptLayout.recognize(ext, data: Data(item.utf8)), .transcript, ext)
        }
        let facetsRaw = Data("""
        {
          "facets": [
            { "name": "work", "title": "Work", "color": "#2f6fdd" },
            { "name": "muted_one", "title": "Muted", "muted": true },
            { "name": "personal", "title": "Personal" }
          ]
        }
        """.utf8)
        let facets = try XCTUnwrap(FoldersWire.parseFacets(facetsRaw))
        XCTAssertEqual(facets.map(\.name), ["personal", "work"])

        let estimateRaw = Data("""
        {
          "items": 4,
          "segments": 2,
          "days": 1,
          "thoughts": 3,
          "already_in_journal": 1
        }
        """.utf8)
        let est = try XCTUnwrap(FoldersWire.parseEstimate(estimateRaw))
        XCTAssertEqual(est, FolderBackfillEstimate(segments: 2, days: 1, thoughts: 3, alreadyInJournal: 1, fromJournal: true))
    }

    func testMultipartBuilderConformsToProtocolV3AndConvertsGIFToPNG() throws {
        let t0: Int64 = 1_795_702_000_000 // 2026-11-27T14:06:40Z
        let stamp = FolderStamp(ms: t0, offsetSeconds: 0)
        let win = stamp.window()
        let gifBytes = self.makeTinyGIF()

        let evNote = FolderPendingEvent(
            id: "ev-note",
            relPath: "notes/plan.md",
            verb: .added,
            kind: .note,
            delivery: .content,
            eventMs: t0,
            observedMs: t0 + 1_000,
            offsetSeconds: 0,
            window: win,
            windowEndMs: stamp.windowEndMs(),
            metadata: FolderPlatformMetadata(
                sizeBytes: 12,
                modifiedMs: t0,
                extensionLower: "md",
                originURL: "https://example.org/plan.md",
                downloadedBy: "Safari"
            ),
            contentHash: folderSHA256Hex(Data("hello world\n".utf8)),
            notePayload: "hello world\n"
        )
        let evGif = FolderPendingEvent(
            id: "ev-gif",
            relPath: "images/tiny.gif",
            verb: .added,
            kind: .photo,
            delivery: .content,
            eventMs: t0 + 1_000,
            observedMs: t0 + 2_000,
            offsetSeconds: 0,
            window: win,
            windowEndMs: stamp.windowEndMs(),
            metadata: FolderPlatformMetadata(sizeBytes: UInt64(gifBytes.count), modifiedMs: t0 + 1_000, extensionLower: "gif"),
            contentHash: folderSHA256Hex(gifBytes)
        )
        let evRemoved = FolderPendingEvent(
            id: "ev-rem",
            relPath: "old/gone.pdf",
            verb: .removed,
            kind: .document,
            delivery: .metadataOnly,
            eventMs: t0 + 2_000,
            observedMs: t0 + 2_000,
            offsetSeconds: 0,
            window: win,
            windowEndMs: stamp.windowEndMs(),
            metadata: FolderPlatformMetadata(sizeBytes: 100, modifiedMs: t0 + 2_000, extensionLower: "pdf")
        )
        let evRenamed = FolderPendingEvent(
            id: "ev-ren",
            relPath: "docs/final.pdf",
            previousPath: "docs/draft.pdf",
            verb: .renamed,
            kind: .document,
            delivery: .metadataOnly,
            eventMs: t0 + 3_000,
            observedMs: t0 + 3_000,
            offsetSeconds: 0,
            window: win,
            windowEndMs: stamp.windowEndMs(),
            metadata: FolderPlatformMetadata(sizeBytes: 100, modifiedMs: t0 + 3_000, extensionLower: "pdf")
        )

        let delivery = FolderSegmentDelivery(
            folderID: "desktop-b2c3d4e5",
            folderName: "Desktop",
            facet: "work",
            kinds: .allOn,
            window: win,
            events: [evNote, evGif, evRemoved, evRenamed],
            contentFiles: [
                FolderStagedContentFile(
                    eventID: "ev-note",
                    relPath: "notes/plan.md",
                    kind: .note,
                    extensionLower: "md",
                    contentHash: evNote.contentHash,
                    notePayload: "hello world\n",
                    isRevision: false,
                    needsImageConvert: false
                ),
                FolderStagedContentFile(
                    eventID: "ev-gif",
                    relPath: "images/tiny.gif",
                    kind: .photo,
                    extensionLower: "gif",
                    contentHash: evGif.contentHash,
                    notePayload: nil,
                    isRevision: false,
                    needsImageConvert: true
                ),
            ]
        )

        XCTAssertThrowsError(try FoldersWire.buildMultipartBody(
            delivery: delivery, supported: .default, boundary: "BOUNDARY",
            readContent: { _ in nil }
        ), "a cached note cannot be sent once its file has disappeared")

        let built = try FoldersWire.buildMultipartBody(
            delivery: delivery,
            supported: .default,
            boundary: "BOUNDARY",
            readContent: { staged in
                staged.eventID == "ev-gif" ? gifBytes : Data("hello world\n".utf8)
            }
        )

        XCTAssertTrue(built.activityFileName.hasPrefix("folder_"))
        XCTAssertTrue(built.activityFileName.hasSuffix(".jsonl"))
        XCTAssertEqual(built.partNames, [built.activityFileName, "c_01.md", "c_02.jpg"])

        let bodyStr = String(decoding: built.body, as: UTF8.self)
        XCTAssertTrue(bodyStr.contains("\"source\":\"folder\""))
        XCTAssertTrue(bodyStr.contains("\"id\":\"desktop-b2c3d4e5\""))
        XCTAssertTrue(bodyStr.contains("\"facet\":\"work\""))
        XCTAssertTrue(bodyStr.contains("\"previous_path\":\"docs/draft.pdf\""))
        XCTAssertTrue(bodyStr.contains("\"origin_url\":\"https:\\/\\/example.org\\/plan.md\"") || bodyStr.contains("\"origin_url\":\"https://example.org/plan.md\""))
        XCTAssertTrue(bodyStr.contains("\"part\":\"c_01.md\""))
        XCTAssertTrue(bodyStr.contains("\"part\":\"c_02.jpg\""))
    }

    func testUploadReplyClassificationCoversContractAnswersTable() {
        XCTAssertEqual(
            FoldersWire.classifyUploadReply(statusCode: 200, body: Data(#"{"status":"ok"}"#.utf8)),
            .delivered
        )
        XCTAssertEqual(
            FoldersWire.classifyUploadReply(statusCode: 200, body: Data(#"{"status":"duplicate"}"#.utf8)),
            .delivered
        )
        XCTAssertEqual(
            FoldersWire.classifyUploadReply(
                statusCode: 200,
                body: Data(#"{"status":"ok","refused_files":[{"path":"bad.pdf","part":"c_01.pdf","reason_code":"folder_file_invalid"}]}"#.utf8)
            ),
            .deliveredWithRefusedContent(["bad.pdf"])
        )
        XCTAssertEqual(
            FoldersWire.classifyUploadReply(
                statusCode: 400,
                body: Data(#"{"reason_code":"folder_file_invalid","refused_files":[{"path":"corrupt.pdf"}]}"#.utf8)
            ),
            .allFilesRefused(["corrupt.pdf"])
        )
        XCTAssertEqual(
            FoldersWire.classifyUploadReply(statusCode: 400, body: Data(#"{"reason_code":"folder_invalid"}"#.utf8)),
            .invalidPermanent
        )
        XCTAssertEqual(
            FoldersWire.classifyUploadReply(statusCode: 400, body: Data(#"{"reason_code":"folder_ahead"}"#.utf8)),
            .hold
        )
        XCTAssertEqual(
            FoldersWire.classifyUploadReply(statusCode: 503, body: Data(#"{"reason_code":"journal_read_failed"}"#.utf8)),
            .hold
        )
    }

    // MARK: - End-to-End Engine Scenarios (Real Temp Directories)

    @MainActor
    func testOlderEstimateCannotReplaceANewerPreview() async throws {
        try await self.overlapPreviews(sameFolder: true)
    }

    @MainActor
    func testSeparateFoldersKeepBothPreviewsAcrossMetadataChanges() async throws {
        try await self.overlapPreviews(sameFolder: false)
    }

    @MainActor
    private func overlapPreviews(sameFolder: Bool) async throws {
        let root = try self.makeTempDir()
        let dir = root.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let transport = StubFoldersTransport()
        let engine = FoldersEngine(
            store: FoldersStore(fileURL: root.appendingPathComponent("ledger.json")),
            fileSystem: ThreadCheckingFileSystem(), transport: transport,
            clock: StubFolderClock(ms: 1_795_689_600_000),
            intake: SourceIntakeStore(directoryURL: root.appendingPathComponent("intake", isDirectory: true))
        )
        engine.isPairedProvider = { true }
        let picked = await engine.handlePickedFolder(url: dir)
        let id = try XCTUnwrap(picked)
        let secondID: String
        if sameFolder {
            secondID = id
        } else {
            try self.writeFile(dir.appendingPathComponent("file.docx"), data: Data("fixture".utf8), mtimeMs: 1_795_689_599_000)
            let other = root.appendingPathComponent("Work", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            let second = await engine.handlePickedFolder(url: other)
            secondID = try XCTUnwrap(second)
            XCTAssertNotEqual(id, secondID)
        }
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        transport.onEstimate = {
            signal.yield(())
            for await _ in resume { break }
        }
        let older = Task {
            defer { signal.finish() }
            return await engine.computePreview(folderID: id, range: .last30Days)
        }
        defer { release.finish() }
        for await _ in entered { break }
        transport.onEstimate = nil
        if !sameFolder { transport.supported?.documentExtensions.insert("docx") }
        let newer = await engine.computePreview(folderID: secondID, range: .fromToday)
        XCTAssertEqual(engine.isLoadingPreview(for: id), !sameFolder)
        release.finish()
        let first = await older.value
        if sameFolder {
            XCTAssertNil(first)
        } else {
            XCTAssertEqual(first?.documents, 1)
            XCTAssertEqual(engine.previewsByFolderID[id]?.range, .last30Days)
        }
        XCTAssertNotNil(newer)
        XCTAssertEqual(engine.previewsByFolderID[secondID]?.range, .fromToday)
        XCTAssertFalse(engine.isLoadingPreview(for: id))
        XCTAssertFalse(engine.isLoadingPreview(for: secondID))
    }

    @MainActor
    func testPreviewSendsNothingConfirmDeliversAndSkipsPartialsJunkAndICloudStubs() async throws {
        let root = try self.makeTempDir()
        let folderDir = root.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)

        let tBase: Int64 = 1_795_689_600_000 // 2026-11-27T10:40:00Z
        let clock = StubFolderClock(ms: tBase + 360_000) // 10:46:00Z (window closed)

        try self.writeFile(folderDir.appendingPathComponent("todo.md"), data: Data("# todo\n- test\n".utf8), mtimeMs: tBase + 60_000)
        try self.writeFile(folderDir.appendingPathComponent("contract.pdf"), data: Data("%PDF-1.4 ok".utf8), mtimeMs: tBase + 120_000)
        try self.writeFile(folderDir.appendingPathComponent("app.docx"), data: Data("PK\u{03}\u{04}".utf8), mtimeMs: tBase + 180_000)
        try self.writeFile(folderDir.appendingPathComponent("inprogress.iso.crdownload"), data: Data("part".utf8), mtimeMs: tBase + 190_000)
        try self.writeFile(folderDir.appendingPathComponent(".DS_Store"), data: Data("junk".utf8), mtimeMs: tBase + 190_000)
        try self.writeFile(folderDir.appendingPathComponent(".evicted.pdf.icloud"), data: Data("stub".utf8), mtimeMs: tBase + 190_000)

        let store = FoldersStore(fileURL: root.appendingPathComponent("ledger.json"))
        let intake = SourceIntakeStore(directoryURL: root.appendingPathComponent("intake", isDirectory: true))
        let transport = StubFoldersTransport()
        let fs = ThreadCheckingFileSystem()
        let engine = FoldersEngine(store: store, fileSystem: fs, transport: transport, clock: clock, intake: intake)
        engine.isPairedProvider = { true }

        let pickedID = await engine.handlePickedFolder(url: folderDir)
        let id = try XCTUnwrap(pickedID)
        transport.supported?.fromJournal = true
        transport.supported?.documentExtensions.insert("docx")
        transport.delaySupported = true
        let rawPreview = await engine.computePreview(folderID: id, range: .last30Days)
        let preview = try XCTUnwrap(rawPreview)
        XCTAssertTrue(engine.supported.fromJournal)
        XCTAssertEqual(preview.confirmationRange(for: .last30Days), .last30Days)
        XCTAssertNil(preview.confirmationRange(for: .fromToday))
        var empty = FolderPreviewSummary(range: .last30Days)
        XCTAssertEqual(empty.confirmationRange(for: .last30Days), .fromToday)
        empty.failed = true
        XCTAssertNil(empty.confirmationRange(for: .last30Days))
        XCTAssertEqual(preview.totalItems, 3)
        XCTAssertEqual(preview.notes, 1)
        XCTAssertEqual(preview.documents, 2)
        XCTAssertEqual(preview.other, 0)
        XCTAssertEqual(preview.contentItems, 3)
        XCTAssertEqual(preview.metadataOnlyItems, 0)
        XCTAssertEqual(preview.placeholdersSkipped, 1)
        // Nothing sent before confirm.
        XCTAssertTrue(transport.recordedUploads().isEmpty)
        XCTAssertFalse(fs.walkedOnMainThread, "Folder walk must execute off MainActor")

        let confirmed = await engine.confirmFolder(folderID: id, range: .last30Days)
        XCTAssertTrue(confirmed)
        let uploads = transport.recordedUploads()
        XCTAssertEqual(uploads.count, 1)
        XCTAssertEqual(uploads[0].events.count, 3)
        XCTAssertEqual(uploads[0].contentFiles.count, 3)
        XCTAssertEqual(uploads[0].window.segment, "104000_300")
        XCTAssertEqual(engine.folder(id: id)?.itemsTakenIn, 3)

        if case .ready(let snap) = intake.load() {
            XCTAssertEqual(snap.folders.total, 3)
        } else {
            XCTFail("expected ready intake snapshot")
        }
    }

    @MainActor
    func testNoteEditCoalescingRevertSuppressionAndOneHourDocumentRevisionCooldown() async throws {
        let root = try self.makeTempDir()
        let folderDir = root.appendingPathComponent("Work", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)

        let t0: Int64 = 1_795_689_600_000
        let clock = StubFolderClock(ms: t0 + 60_000)
        let store = FoldersStore(fileURL: root.appendingPathComponent("ledger.json"))
        let transport = StubFoldersTransport()
        let engine = FoldersEngine(store: store, transport: transport, clock: clock)
        engine.isPairedProvider = { true }

        let pickedID = await engine.handlePickedFolder(url: folderDir)
        let id = try XCTUnwrap(pickedID)
        _ = await engine.confirmFolder(folderID: id, range: .fromToday)

        let noteURL = folderDir.appendingPathComponent("todo.md")
        let pdfURL = folderDir.appendingPathComponent("spec.pdf")
        try self.writeFile(noteURL, data: Data("line 1\nline 2\n".utf8), mtimeMs: t0 + 10_000)
        try self.writeFile(pdfURL, data: Data("%PDF-1.4 v1".utf8), mtimeMs: t0 + 20_000)

        await engine.scanAll()
        await engine.drainPending()
        XCTAssertTrue(transport.recordedUploads().isEmpty, "open 5-minute window must not send yet")

        // Close window -> first sight delivers both.
        clock.advance(ms: 250_000)
        await engine.drainPending()
        XCTAssertEqual(transport.recordedUploads().count, 1)
        XCTAssertEqual(transport.recordedUploads()[0].events.count, 2)

        // Edit note twice in next window, and save a new PDF version.
        let edit1Ms = clock.nowMs()
        try self.writeFile(noteURL, data: Data("line 1\nline 2\ntemp\n".utf8), mtimeMs: edit1Ms)
        try self.writeFile(pdfURL, data: Data("%PDF-1.4 v2".utf8), mtimeMs: edit1Ms)
        clock.advance(ms: 10_000)
        await engine.scanAll()

        let edit2Ms = clock.nowMs()
        try self.writeFile(noteURL, data: Data("line 1\nline 2\nfinal\n".utf8), mtimeMs: edit2Ms)
        clock.advance(ms: 10_000)
        await engine.scanAll()

        // Close 5-minute window: note sends coalesced final text; PDF still waits 1h.
        clock.advance(ms: 300_000)
        await engine.drainPending()
        XCTAssertEqual(transport.recordedUploads().count, 2)
        let noteUpload = transport.recordedUploads()[1]
        XCTAssertEqual(noteUpload.events.count, 1)
        XCTAssertEqual(noteUpload.events[0].relPath, "todo.md")
        XCTAssertEqual(noteUpload.events[0].verb, .edited)
        XCTAssertTrue(noteUpload.events[0].notePayload?.contains("final") == true)
        XCTAssertFalse(noteUpload.events[0].notePayload?.contains("temp") == true)

        // +45m: PDF still in 1-hour cool-down.
        clock.advance(ms: 45 * 60 * 1_000)
        await engine.scanAll()
        await engine.drainPending()
        XCTAssertEqual(transport.recordedUploads().count, 2)

        // +65m: PDF cool-down elapsed -> sends revised document!
        clock.advance(ms: 20 * 60 * 1_000)
        await engine.scanAll()
        await engine.drainPending()
        XCTAssertEqual(transport.recordedUploads().count, 3)
        let revUpload = transport.recordedUploads()[2]
        XCTAssertEqual(revUpload.events[0].relPath, "spec.pdf")
        XCTAssertEqual(revUpload.events[0].verb, .revised)
        XCTAssertTrue(revUpload.events[0].isRevision)
    }

    @MainActor
    func testDeleteBeforeSendRenamePauseOffRestartSetupAndRefusedFilesFallback() async throws {
        let root = try self.makeTempDir()
        let folderDir = root.appendingPathComponent("Drop", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)

        let t0: Int64 = 1_795_689_600_000
        let clock = StubFolderClock(ms: t0 + 10_000)
        let store = FoldersStore(fileURL: root.appendingPathComponent("ledger.json"))
        let transport = StubFoldersTransport()
        let engine = FoldersEngine(store: store, transport: transport, clock: clock)
        engine.isPairedProvider = { true }

        let pickedID = await engine.handlePickedFolder(url: folderDir)
        let id = try XCTUnwrap(pickedID)
        _ = await engine.confirmFolder(folderID: id, range: .fromToday)

        // Delete-before-send: `temp.md` disappears before window closes; `kept.md` stays.
        let keptURL = folderDir.appendingPathComponent("kept.md")
        let tempURL = folderDir.appendingPathComponent("temp.md")
        try self.writeFile(keptURL, data: Data("keep me".utf8), mtimeMs: t0 + 1_000)
        try self.writeFile(tempURL, data: Data("ephemeral".utf8), mtimeMs: t0 + 2_000)
        await engine.scanAll()
        let metadataOnly = folderDir.appendingPathComponent("download.bin")
        try self.writeFile(metadataOnly, data: Data([1]), mtimeMs: t0 + 3_000)
        await engine.scanAll()
        try FileManager.default.removeItem(at: tempURL)
        try FileManager.default.removeItem(at: metadataOnly)
        clock.advance(ms: 310_000)
        // Select the upload before another directory listing has had a chance to reconcile.
        let beforeRescan = await engine.nextDelivery()
        XCTAssertEqual(beforeRescan?.events.map(\.relPath), ["kept.md"])
        await engine.scanAll()
        await engine.drainPending()

        XCTAssertEqual(transport.recordedUploads().count, 1)
        XCTAssertEqual(transport.recordedUploads()[0].events.map(\.relPath), ["kept.md"])

        // Rename after delivery -> single `renamed` metadata-only event.
        let renamedURL = folderDir.appendingPathComponent("renamed.md")
        try FileManager.default.moveItem(at: keptURL, to: renamedURL)
        clock.advance(ms: 10_000)
        await engine.scanAll()
        clock.advance(ms: 310_000)
        await engine.drainPending()

        XCTAssertEqual(transport.recordedUploads().count, 2)
        XCTAssertEqual(transport.recordedUploads()[1].events[0].verb, .renamed)
        XCTAssertEqual(transport.recordedUploads()[1].events[0].previousPath, "kept.md")
        XCTAssertEqual(transport.recordedUploads()[1].events[0].relPath, "renamed.md")

        // Delete after delivery -> `removed` event.
        try FileManager.default.removeItem(at: renamedURL)
        clock.advance(ms: 10_000)
        await engine.scanAll()
        clock.advance(ms: 310_000)
        await engine.drainPending()
        XCTAssertEqual(transport.recordedUploads().count, 3)
        XCTAssertEqual(transport.recordedUploads()[2].events[0].verb, .removed)

        // Pause holds sync without skipping changes; resume delivers them.
        engine.pause(folderID: id)
        let pausedURL = folderDir.appendingPathComponent("while-paused.md")
        try self.writeFile(pausedURL, data: Data("written while paused".utf8), mtimeMs: clock.nowMs())
        clock.advance(ms: 310_000)
        await engine.scanAll()
        await engine.drainPending()
        XCTAssertEqual(transport.recordedUploads().count, 3, "paused folder must not send")
        XCTAssertEqual(engine.folder(id: id)?.pending.count, 1, "paused folder must still track changes")

        engine.setKinds(folderID: id, kinds: FolderKinds(notes: false))
        await engine.resume(folderID: id)
        XCTAssertTrue(transport.recordedUploads().last?.contentFiles.isEmpty == true)
        XCTAssertEqual(transport.recordedUploads().count, 4, "resuming must immediately deliver held changes")

        // Refused corrupt PDF falls back to details-only (`E4`).
        engine.setKinds(folderID: id, kinds: FolderKinds(other: false))
        let corruptURL = folderDir.appendingPathComponent("corrupt.pdf")
        try self.writeFile(corruptURL, data: Data("not a pdf".utf8), mtimeMs: clock.nowMs())
        clock.advance(ms: 310_000)
        await engine.scanAll()
        transport.nextOutcomes = [.allFilesRefused(["corrupt.pdf"]), .delivered]
        await engine.drainPending()
        XCTAssertEqual(engine.folder(id: id)?.fallbackToDetails, 1)
        XCTAssertEqual(transport.recordedUploads().count, 6)
        XCTAssertEqual(transport.recordedUploads()[5].events[0].delivery, .metadataOnly)
        XCTAssertTrue(transport.recordedUploads()[5].contentFiles.isEmpty)

        // Waiting material follows the new pairing. A separate setup is still required for history.
        let held = folderDir.appendingPathComponent("waiting.md")
        try self.writeFile(held, data: Data("held for pairing".utf8), mtimeMs: clock.nowMs())
        clock.advance(ms: 310_000)
        await engine.scanAll()
        engine.setFacet(folderID: id, facet: FolderFacet(name: "work", title: "Work"))
        engine.restartFirstSetup()
        let reset = try XCTUnwrap(engine.folder(id: id))
        XCTAssertEqual(reset.mode, .settingUp)
        XCTAssertTrue(reset.returning)
        XCTAssertEqual(reset.facet?.name, "work")
        XCTAssertEqual(reset.pending.map(\.relPath), ["waiting.md"])
        XCTAssertEqual(engine.waitingCount, 1)
        let refreshed = await engine.backgroundRefresh()
        XCTAssertTrue(refreshed)
        XCTAssertEqual(transport.recordedUploads().last?.events.map(\.relPath), ["waiting.md"])
        XCTAssertEqual(engine.folder(id: id)?.mode, .settingUp)
        XCTAssertTrue(reset.files.values.allSatisfy { !$0.deliveredToJournal })

        // Pairing principle 8: ledger JSON stores zero journal identity.
        let ledgerRaw = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(ledgerRaw.contains("deviceID"))
        XCTAssertFalse(ledgerRaw.contains("pairingIdentity"))
        XCTAssertFalse(ledgerRaw.contains("journalHost"))
    }

    @MainActor
    func testIncompleteWalkNeverDeletesTrackedFilesAndChangeWhileAppOffIsPickedUp() async throws {
        let root = try self.makeTempDir()
        let folderDir = root.appendingPathComponent("Shared", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)

        let t0: Int64 = 1_795_689_600_000
        let clock = StubFolderClock(ms: t0 + 10_000)
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transport = StubFoldersTransport()
        let fs = ThreadCheckingFileSystem()

        let store1 = FoldersStore(fileURL: ledgerURL)
        let engine1 = FoldersEngine(store: store1, fileSystem: fs, transport: transport, clock: clock)
        engine1.isPairedProvider = { true }

        let pickedID = await engine1.handlePickedFolder(url: folderDir)
        let id = try XCTUnwrap(pickedID)
        _ = await engine1.confirmFolder(folderID: id, range: .fromToday)

        let oneURL = folderDir.appendingPathComponent("one.md")
        try self.writeFile(oneURL, data: Data("first".utf8), mtimeMs: t0 + 1_000)
        await engine1.scanAll()
        clock.advance(ms: 310_000)
        await engine1.drainPending()
        XCTAssertEqual(transport.recordedUploads().count, 1)

        // Incomplete walk while file is gone must NOT emit `removed`.
        try FileManager.default.removeItem(at: oneURL)
        fs.forceIncomplete = true
        clock.advance(ms: 10_000)
        await engine1.scanAll()
        clock.advance(ms: 310_000)
        await engine1.drainPending()
        XCTAssertEqual(transport.recordedUploads().count, 1)
        XCTAssertGreaterThan(engine1.folder(id: id)?.cantRead ?? 0, 0)

        // Scenario 8: app closed; file created while app is off; reopen picks it up.
        fs.forceIncomplete = false
        let twoURL = folderDir.appendingPathComponent("two.md")
        try self.writeFile(twoURL, data: Data("created while off".utf8), mtimeMs: clock.nowMs() + 5_000)
        clock.advance(ms: 320_000)

        let store2 = FoldersStore(fileURL: ledgerURL)
        let engine2 = FoldersEngine(store: store2, fileSystem: fs, transport: transport, clock: clock)
        engine2.isPairedProvider = { true }
        await engine2.scanAll()
        await engine2.drainPending()
        XCTAssertTrue(transport.recordedUploads().flatMap(\.events).contains { $0.relPath == "two.md" && $0.verb == .added })
    }

    // MARK: - Worst-Signal-Wins Rollup & Source Declarations

    func testWorstSignalWinsTileRollupOrdering() {
        let empty = FoldersEngine.computeTileRollup(folders: [], isPaired: true, capabilityListed: true)
        XCTAssertEqual(empty.state, .readyToSetUp)
        XCTAssertFalse(empty.showsSubtext)

        let fOff = FolderRecord(id: "a", name: "A", displayLabel: "A", bookmarkData: nil, canonicalPath: "/a", mode: .off)
        let fPaused = FolderRecord(id: "b", name: "B", displayLabel: "B", bookmarkData: nil, canonicalPath: "/b", mode: .paused)
        let fOn = FolderRecord(id: "c", name: "C", displayLabel: "C", bookmarkData: nil, canonicalPath: "/c", mode: .on)
        let fSetup = FolderRecord(id: "d", name: "D", displayLabel: "D", bookmarkData: nil, canonicalPath: "/d", mode: .settingUp)
        let fAttn = FolderRecord(id: "e", name: "E", displayLabel: "E", bookmarkData: nil, canonicalPath: "/e", mode: .on, attention: .bookmarkInvalid)

        XCTAssertEqual(FoldersEngine.computeTileRollup(folders: [fOff], isPaired: true, capabilityListed: true).state, .off)
        XCTAssertEqual(FoldersEngine.computeTileRollup(folders: [fOff, fPaused], isPaired: true, capabilityListed: true).state, .paused)
        XCTAssertEqual(FoldersEngine.computeTileRollup(folders: [fPaused, fOn], isPaired: true, capabilityListed: true).state, .active)
        XCTAssertEqual(FoldersEngine.computeTileRollup(folders: [fOn, fSetup], isPaired: true, capabilityListed: true).state, .enrolling)
        XCTAssertEqual(FoldersEngine.computeTileRollup(folders: [fSetup, fAttn], isPaired: true, capabilityListed: true).state, .needsAttention)
    }

    func testPerFolderSourceDeclarationsHonorWireCapSeverityOrderingAndCapabilityGate() {
        var folders: [FolderRecord] = [
            FolderRecord(id: "off-1", name: "Off", displayLabel: "Off", bookmarkData: nil, canonicalPath: "/off", mode: .off),
            FolderRecord(id: "setup-1", name: "Setup", displayLabel: "Setup", bookmarkData: nil, canonicalPath: "/setup", mode: .settingUp),
            FolderRecord(id: "z-on", name: "Z", displayLabel: "Z", bookmarkData: nil, canonicalPath: "/z", mode: .on),
            FolderRecord(id: "a-on", name: "A", displayLabel: "A", bookmarkData: nil, canonicalPath: "/a", mode: .on),
            FolderRecord(id: "p-paused", name: "P", displayLabel: "P", bookmarkData: nil, canonicalPath: "/p", mode: .paused),
            FolderRecord(id: "b-attn", name: "B", displayLabel: "B", bookmarkData: nil, canonicalPath: "/b", mode: .paused, attention: .bookmarkInvalid),
        ]

        // Capability explicitly not listed -> omit all folder declarations.
        XCTAssertTrue(FoldersEngine.buildSourceDeclarations(folders: folders, capabilityListed: false, nonFolderCount: 4).isEmpty)

        // Normal ordering: needs_attention > paused > on, UTF-8 ID ascending tie-breaker; off/settingUp omitted.
        let normal = FoldersEngine.buildSourceDeclarations(folders: folders, capabilityListed: true, nonFolderCount: 4)
        XCTAssertEqual(normal, [
            SourceDeclaration(source: "folder", state: "needs_attention", detail: "b-attn"),
            SourceDeclaration(source: "folder", state: "paused", detail: "p-paused"),
            SourceDeclaration(source: "folder", state: "on", detail: "a-on"),
            SourceDeclaration(source: "folder", state: "on", detail: "z-on"),
        ])

        // Wire cap 64: folders never displace non-folder sources, and severity-first fills remaining slots.
        for i in 0..<70 {
            folders.append(FolderRecord(
                id: String(format: "extra-%02d", i),
                name: "Extra",
                displayLabel: "Extra",
                bookmarkData: nil,
                canonicalPath: "/extra/\(i)",
                mode: .on
            ))
        }
        let capped = FoldersEngine.buildSourceDeclarations(folders: folders, capabilityListed: true, nonFolderCount: 10)
        XCTAssertEqual(capped.count, 54)
        XCTAssertEqual(capped[0], SourceDeclaration(source: "folder", state: "needs_attention", detail: "b-attn"))
        XCTAssertEqual(capped[1], SourceDeclaration(source: "folder", state: "paused", detail: "p-paused"))
    }

    @MainActor
    func testActiveForegroundPollLoopPicksUpChangesWhileAppStaysOpen() async throws {
        let root = try self.makeTempDir()
        let folderDir = root.appendingPathComponent("LiveOpen", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)

        let t0: Int64 = 1_795_689_600_000
        let clock = StubFolderClock(ms: t0 + 360_000)
        let store = FoldersStore(fileURL: root.appendingPathComponent("ledger.json"))
        let transport = StubFoldersTransport()
        let engine = FoldersEngine(store: store, transport: transport, clock: clock)
        engine.isPairedProvider = { true }
        engine.activePollIntervalSeconds = 0.05

        let picked = await engine.handlePickedFolder(url: folderDir)
        let id = try XCTUnwrap(picked)
        _ = await engine.confirmFolder(folderID: id, range: .fromToday)

        engine.setAppActive(true)
        defer { engine.setAppActive(false) }

        try self.writeFile(
            folderDir.appendingPathComponent("while-open.md"),
            data: Data("saved while open".utf8),
            mtimeMs: t0 + 60_000
        )

        // Wait up to 3 seconds for the active poll loop to pick up and deliver without a manual checkNow.
        for _ in 0..<30 {
            if !transport.recordedUploads().isEmpty { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(transport.recordedUploads().count, 1)
        XCTAssertEqual(transport.recordedUploads()[0].events.first?.relPath, "while-open.md")
    }

    @MainActor
    func testDocumentRevisionRevertDuringCooldownCancelsRevision() async throws {
        let root = try self.makeTempDir()
        let folderDir = root.appendingPathComponent("DocsRevert", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)

        let t0: Int64 = 1_795_689_600_000
        let clock = StubFolderClock(ms: t0 + 10_000)
        let store = FoldersStore(fileURL: root.appendingPathComponent("ledger.json"))
        let transport = StubFoldersTransport()
        let engine = FoldersEngine(store: store, transport: transport, clock: clock)
        engine.isPairedProvider = { true }

        let picked = await engine.handlePickedFolder(url: folderDir)
        let id = try XCTUnwrap(picked)
        _ = await engine.confirmFolder(folderID: id, range: .fromToday)

        let pdfURL = folderDir.appendingPathComponent("brief.pdf")
        let v1 = Data("%PDF-1.4\noriginal version\n".utf8)
        let v2 = Data("%PDF-1.4\ntemporary edit\n".utf8)
        try self.writeFile(pdfURL, data: v1, mtimeMs: t0 + 1_000)
        await engine.scanAll()
        clock.advance(ms: 310_000)
        await engine.drainPending()
        XCTAssertEqual(transport.recordedUploads().count, 1)

        // Edit during cooldown, then revert to original bytes before 1 hour elapses.
        try self.writeFile(pdfURL, data: v2, mtimeMs: clock.nowMs())
        clock.advance(ms: 5_000)
        await engine.scanAll()
        XCTAssertNotNil(engine.folder(id: id)?.files["brief.pdf"]?.pendingRevisionSaveMs)

        try self.writeFile(pdfURL, data: v1, mtimeMs: clock.nowMs())
        clock.advance(ms: 5_000)
        await engine.scanAll()
        XCTAssertNil(engine.folder(id: id)?.files["brief.pdf"]?.pendingRevisionSaveMs)

        clock.advance(ms: 3_700_000)
        await engine.scanAll()
        await engine.drainPending()
        XCTAssertEqual(transport.recordedUploads().count, 1, "reverted document must not emit a revision")
    }

    func testSymlinkOutsideRootIsExcludedFromWalkAndRead() throws {
        let root = try self.makeTempDir()
        let outsideDir = root.appendingPathComponent("Outside", isDirectory: true)
        let folderDir = root.appendingPathComponent("Inside", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)

        let secretURL = outsideDir.appendingPathComponent("secret.txt")
        try Data("do not read".utf8).write(to: secretURL)
        try FileManager.default.createSymbolicLink(
            at: folderDir.appendingPathComponent("escape.txt"),
            withDestinationURL: secretURL
        )
        try FileManager.default.createSymbolicLink(
            at: folderDir.appendingPathComponent("escape-dir"),
            withDestinationURL: outsideDir
        )
        try Data("local ok".utf8).write(to: folderDir.appendingPathComponent("ok.txt"))

        let fs = LiveFolderFileSystem()
        let walk = try fs.walk(bookmarkData: nil, fallbackPath: folderDir.path, isCloudProvider: false)
        XCTAssertEqual(walk.files.map(\.relPath), ["ok.txt"])
        XCTAssertNil(try fs.readFile(bookmarkData: nil, fallbackPath: folderDir.path, relPath: "escape.txt", maxBytes: 1024))
        XCTAssertNil(try fs.readFile(bookmarkData: nil, fallbackPath: folderDir.path, relPath: "escape-dir/secret.txt", maxBytes: 1024))
    }

    // MARK: - iCloud-only files

    func testCouldBeContentDecidesFromNameAndSizeAlone() {
        let supported = FolderSupportedList.default
        var kinds = FolderKinds.allOn
        XCTAssertTrue(FoldersClassifier.couldBeContent(extensionLower: "pdf", sizeBytes: 10, kinds: kinds, supported: supported))
        XCTAssertTrue(FoldersClassifier.couldBeContent(extensionLower: "heic", sizeBytes: 10, kinds: kinds, supported: supported))
        XCTAssertFalse(FoldersClassifier.couldBeContent(extensionLower: "zip", sizeBytes: 10, kinds: kinds, supported: supported))
        XCTAssertFalse(FoldersClassifier.couldBeContent(extensionLower: nil, sizeBytes: 10, kinds: kinds, supported: supported))
        XCTAssertFalse(FoldersClassifier.couldBeContent(
            extensionLower: "pdf", sizeBytes: supported.maxContentBytes + 1, kinds: kinds, supported: supported
        ))
        kinds.documents = false
        XCTAssertFalse(FoldersClassifier.couldBeContent(extensionLower: "pdf", sizeBytes: 10, kinds: kinds, supported: supported))
        // A long .md may turn out to be a document; with notes on it can still come in.
        XCTAssertTrue(FoldersClassifier.couldBeContent(extensionLower: "md", sizeBytes: 10, kinds: kinds, supported: supported))
        kinds.notes = false
        XCTAssertFalse(FoldersClassifier.couldBeContent(extensionLower: "md", sizeBytes: 10, kinds: kinds, supported: supported))
    }

    @MainActor
    func testICloudOnlyFilesDownloadOnlyWhenChosenAndOnlyWhatCanComeIn() async throws {
        let root = try self.makeTempDir()
        let folderDir = root.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)

        let tBase: Int64 = 1_795_689_600_000 // 2026-11-27T10:40:00Z
        let clock = StubFolderClock(ms: tBase + 360_000)
        let oldMs = tBase - 400 * 86_400_000

        try self.writeFile(folderDir.appendingPathComponent("local.md"), data: Data("# local\n- here\n".utf8), mtimeMs: tBase + 60_000)
        try self.writeFile(folderDir.appendingPathComponent("Work/contract.pdf"), data: Data("%PDF-1.4 cloud".utf8), mtimeMs: tBase + 120_000)
        try self.writeFile(folderDir.appendingPathComponent("Work/archive.zip"), data: Data("PK\u{03}\u{04}".utf8), mtimeMs: tBase + 150_000)
        try self.writeFile(folderDir.appendingPathComponent("old.pdf"), data: Data("%PDF-1.4 old".utf8), mtimeMs: oldMs)

        let store = FoldersStore(fileURL: root.appendingPathComponent("ledger.json"))
        let transport = StubFoldersTransport()
        let fs = ThreadCheckingFileSystem()
        fs.markPlaceholders(["Work/contract.pdf", "Work/archive.zip", "old.pdf"])
        let engine = FoldersEngine(store: store, fileSystem: fs, transport: transport, clock: clock)
        engine.isPairedProvider = { true }

        let picked = await engine.handlePickedFolder(url: folderDir)
        let id = try XCTUnwrap(picked)

        // Off (the default): the iCloud-only document is counted apart and nothing is downloaded.
        let offPreview = await engine.computePreview(folderID: id, range: .last30Days)
        let off = try XCTUnwrap(offPreview)
        XCTAssertEqual(off.cloudItems, 1)
        XCTAssertEqual(off.totalItems, 2, "local note + the zip's details; the iCloud-only document is not counted")
        XCTAssertEqual(off.metadataOnlyItems, 1)

        // On: the same document counts toward what comes in.
        await engine.setDownloadsFromCloud(folderID: id, on: true)
        let onPreview = await engine.computePreview(folderID: id, range: .last30Days)
        let on = try XCTUnwrap(onPreview)
        XCTAssertEqual(on.cloudItems, 1)
        XCTAssertEqual(on.totalItems, 3)
        XCTAssertEqual(on.documents, 1)
        XCTAssertTrue(fs.snapshot().fetched.isEmpty, "a preview never downloads")

        // Confirm records the old file as before the range, then starts the first download right away.
        let confirmed = await engine.confirmFolder(folderID: id, range: .last30Days)
        XCTAssertTrue(confirmed)
        XCTAssertEqual(engine.folder(id: id)?.files["old.pdf"]?.excludedBeforeSpan, true)
        let detailsSent = transport.recordedUploads().flatMap(\.events).map(\.relPath)
        XCTAssertTrue(detailsSent.contains("Work/archive.zip"), "a details-only file goes even while it is only in iCloud")

        // That check downloads exactly the one file that can come in.
        await engine.cloudKickTask?.value
        XCTAssertEqual(fs.snapshot().fetched, ["Work/contract.pdf"])
        XCTAssertEqual(engine.folder(id: id)?.cloudRequested, ["Work/contract.pdf"])
        XCTAssertEqual(engine.folder(id: id)?.cloudWaiting, 0)

        // The check after reads it like any local file, sends it, then removes the download.
        await engine.scanFolder(folderID: id)
        XCTAssertEqual(engine.folder(id: id)?.files["Work/contract.pdf"]?.fetchedFromCloud, true)
        XCTAssertNil(engine.folder(id: id)?.cloudRequested)
        XCTAssertEqual(engine.folder(id: id)?.backfillTotal, 1, "a file that waited on its download counts toward bringing in older files")
        clock.advance(ms: 600_000)
        await engine.drainPending()
        await engine.cloudReleaseTask?.value
        let delivered = transport.recordedUploads().flatMap(\.contentFiles).map(\.relPath)
        XCTAssertTrue(delivered.contains("Work/contract.pdf"))
        XCTAssertEqual(fs.snapshot().released, ["Work/contract.pdf"])
        XCTAssertNil(engine.folder(id: id)?.files["Work/contract.pdf"]?.fetchedFromCloud)

        // Back to iCloud-only and unchanged: nothing more to download.
        await engine.scanFolder(folderID: id)
        XCTAssertEqual(fs.snapshot().fetched, ["Work/contract.pdf"])
        XCTAssertFalse(fs.snapshot().reads.contains("Work/archive.zip"), "a details-only file is never read")
        XCTAssertFalse(fs.snapshot().fetched.contains("old.pdf"))
    }

    @MainActor
    func testICloudDownloadsWaitWhilePausedInBackgroundAndAfterAFailure() async throws {
        let root = try self.makeTempDir()
        let folderDir = root.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)
        let tBase: Int64 = 1_795_689_600_000
        let clock = StubFolderClock(ms: tBase + 360_000)
        try self.writeFile(folderDir.appendingPathComponent("a.pdf"), data: Data("%PDF-1.4 a".utf8), mtimeMs: tBase + 60_000)

        let store = FoldersStore(fileURL: root.appendingPathComponent("ledger.json"))
        let fs = ThreadCheckingFileSystem()
        fs.markPlaceholders(["a.pdf"])
        let engine = FoldersEngine(store: store, fileSystem: fs, transport: StubFoldersTransport(), clock: clock)
        engine.isPairedProvider = { true }
        let picked = await engine.handlePickedFolder(url: folderDir)
        let id = try XCTUnwrap(picked)
        let confirmed = await engine.confirmFolder(folderID: id, range: .everything)
        XCTAssertTrue(confirmed)
        XCTAssertEqual(engine.folder(id: id)?.cloudWaiting, 1)
        // On, but not yet checked by the app itself.
        let idx = try XCTUnwrap(engine.store.ledger.folders.firstIndex { $0.id == id })
        engine.store.ledger.folders[idx].downloadsFromCloud = true

        _ = await engine.backgroundRefresh()
        XCTAssertTrue(fs.snapshot().fetched.isEmpty, "a background refresh never downloads")

        engine.pause(folderID: id)
        await engine.scanFolder(folderID: id)
        XCTAssertTrue(fs.snapshot().fetched.isEmpty, "a paused folder never downloads")

        fs.fetchSucceeds = false
        await engine.resume(folderID: id)
        XCTAssertEqual(fs.snapshot().fetched, ["a.pdf"], "resuming checks the folder and tries the download")
        await engine.scanFolder(folderID: id)
        XCTAssertEqual(fs.snapshot().fetched, ["a.pdf"], "after a failed download, iCloud gets a rest")
        XCTAssertEqual(engine.folder(id: id)?.cloudWaiting, 1)
    }

    @MainActor
    func testAFileThatWontDownloadIsSetAsideAndTheRestStillCome() async throws {
        let root = try self.makeTempDir()
        let folderDir = root.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)
        let tBase: Int64 = 1_795_689_600_000
        let clock = StubFolderClock(ms: tBase + 360_000)
        try self.writeFile(folderDir.appendingPathComponent("older.pdf"), data: Data("%PDF-1.4 a".utf8), mtimeMs: tBase + 60_000)
        try self.writeFile(folderDir.appendingPathComponent("newer.pdf"), data: Data("%PDF-1.4 b".utf8), mtimeMs: tBase + 90_000)

        let store = FoldersStore(fileURL: root.appendingPathComponent("ledger.json"))
        let fs = ThreadCheckingFileSystem()
        fs.markPlaceholders(["older.pdf", "newer.pdf"])
        fs.failingPaths = ["newer.pdf"]
        let engine = FoldersEngine(store: store, fileSystem: fs, transport: StubFoldersTransport(), clock: clock)
        engine.isPairedProvider = { true }
        engine.cloudFetchBackoffSeconds = 0
        let picked = await engine.handlePickedFolder(url: folderDir)
        let id = try XCTUnwrap(picked)
        let confirmed = await engine.confirmFolder(folderID: id, range: .everything)
        XCTAssertTrue(confirmed)
        await engine.setDownloadsFromCloud(folderID: id, on: true)
        XCTAssertEqual(fs.snapshot().fetched, ["newer.pdf"], "newest first, and it fails")

        await engine.scanFolder(folderID: id)
        XCTAssertEqual(fs.snapshot().fetched, ["newer.pdf", "older.pdf"], "the failing file is set aside, the next one comes")
        XCTAssertEqual(engine.folder(id: id)?.cloudWaiting, 1)
    }

    func testFolderSyncConvertsHEICPhotosToJPEGAndHEICScreenshotsToPNG() throws {
        func makeHEIC(exif: [CFString: Any], orientation: Int?) throws -> Data {
            let cs = CGColorSpaceCreateDeviceRGB()
            let ctx = try XCTUnwrap(CGContext(
                data: nil,
                width: 32,
                height: 24,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.85, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
            let cgImage = try XCTUnwrap(ctx.makeImage())
            let out = NSMutableData()
            let dst = try XCTUnwrap(CGImageDestinationCreateWithData(out as CFMutableData, UTType.heic.identifier as CFString, 1, nil))
            var props: [CFString: Any] = [kCGImagePropertyExifDictionary: exif]
            if let orientation { props[kCGImagePropertyOrientation] = orientation }
            CGImageDestinationAddImage(dst, cgImage, props as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(dst))
            return out as Data
        }

        let photoHEIC = try makeHEIC(
            exif: [kCGImagePropertyExifDateTimeOriginal: "2026:12:01 09:45:00"],
            orientation: 6
        )
        let shotHEIC = try makeHEIC(
            exif: [kCGImagePropertyExifUserComment: "Screenshot"],
            orientation: nil
        )

        XCTAssertFalse(FoldersImageSupport.isScreenshotImage(data: photoHEIC))
        XCTAssertTrue(FoldersImageSupport.isScreenshotImage(data: shotHEIC))

        let jpegBytes = try XCTUnwrap(FoldersImageSupport.convertToJPEG(photoHEIC))
        XCTAssertEqual(Array(jpegBytes.prefix(3)), [0xFF, 0xD8, 0xFF])
        let jpegSrc = try XCTUnwrap(CGImageSourceCreateWithData(jpegBytes as CFData, nil))
        let jpegProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(jpegSrc, 0, nil) as? [CFString: Any])
        let jpegExif = try XCTUnwrap(jpegProps[kCGImagePropertyExifDictionary] as? [CFString: Any])
        XCTAssertEqual(jpegExif[kCGImagePropertyExifDateTimeOriginal] as? String, "2026:12:01 09:45:00")
        XCTAssertEqual((jpegProps[kCGImagePropertyOrientation] as? NSNumber)?.intValue, 6)

        // Over-pixel limit and PDF-as-photo must both be rejected cleanly.
        XCTAssertNil(FoldersImageSupport.convertToJPEG(photoHEIC, maxPixels: 100))
        XCTAssertNil(FoldersImageSupport.convertToJPEG(Data("%PDF-1.7\n%fake\n".utf8)))

        let pngBytes = try XCTUnwrap(FoldersImageSupport.convertToPNG(shotHEIC))
        XCTAssertEqual(Array(pngBytes.prefix(4)), [0x89, 0x50, 0x4E, 0x47])

        // Verify multipart upload builds c_01.jpg (image/jpeg) for the photo and c_02.png (image/png) for the screenshot.
        let t0: Int64 = 1_795_689_600_000
        let stamp = FolderStamp(ms: t0, offsetSeconds: 0)
        let win = stamp.window()
        let evPhoto = FolderPendingEvent(
            id: "ev-photo",
            relPath: "vacation.heic",
            previousPath: nil,
            verb: .added,
            kind: .photo,
            delivery: .content,
            eventMs: t0 + 1_000,
            observedMs: t0 + 1_000,
            offsetSeconds: 0,
            window: win,
            windowEndMs: stamp.windowEndMs(),
            metadata: FolderPlatformMetadata(sizeBytes: UInt64(photoHEIC.count), modifiedMs: t0 + 1_000, extensionLower: "heic"),
            contentHash: folderSHA256Hex(photoHEIC)
        )
        let evShot = FolderPendingEvent(
            id: "ev-shot",
            relPath: "capture.heic",
            previousPath: nil,
            verb: .added,
            kind: .screenshot,
            delivery: .content,
            eventMs: t0 + 2_000,
            observedMs: t0 + 2_000,
            offsetSeconds: 0,
            window: win,
            windowEndMs: stamp.windowEndMs(),
            metadata: FolderPlatformMetadata(sizeBytes: UInt64(shotHEIC.count), modifiedMs: t0 + 2_000, extensionLower: "heic"),
            contentHash: folderSHA256Hex(shotHEIC)
        )
        let delivery = FolderSegmentDelivery(
            folderID: "mixed-12345678",
            folderName: "Mixed",
            facet: nil,
            kinds: .allOn,
            window: win,
            events: [evPhoto, evShot],
            contentFiles: [
                FolderStagedContentFile(
                    eventID: "ev-photo",
                    relPath: "vacation.heic",
                    kind: .photo,
                    extensionLower: "heic",
                    contentHash: evPhoto.contentHash,
                    notePayload: nil,
                    isRevision: false,
                    needsImageConvert: true
                ),
                FolderStagedContentFile(
                    eventID: "ev-shot",
                    relPath: "capture.heic",
                    kind: .screenshot,
                    extensionLower: "heic",
                    contentHash: evShot.contentHash,
                    notePayload: nil,
                    isRevision: false,
                    needsImageConvert: true
                ),
            ]
        )

        let built = try FoldersWire.buildMultipartBody(
            delivery: delivery,
            supported: .default,
            boundary: "BOUNDARY",
            readContent: { staged in
                staged.eventID == "ev-photo" ? photoHEIC : shotHEIC
            }
        )
        XCTAssertEqual(built.partNames, [built.activityFileName, "c_01.jpg", "c_02.png"])
        let bodyStr = String(decoding: built.body, as: UTF8.self)
        XCTAssertTrue(bodyStr.contains("\"part\":\"c_01.jpg\""))
        XCTAssertTrue(bodyStr.contains("\"part\":\"c_02.png\""))
        XCTAssertTrue(bodyStr.contains("Content-Type: image/jpeg"))
        XCTAssertTrue(bodyStr.contains("Content-Type: image/png"))
    }

    @MainActor
    func testRechooseFolderResultReturnsScopedRefusalsWithoutPopulatingListNotice() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FoldersRechooseTests-\(UUID().uuidString)", isDirectory: true)
        let folderA = root.appendingPathComponent("FolderA", isDirectory: true)
        let folderB = root.appendingPathComponent("FolderB", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fs = ThreadCheckingFileSystem()
        let transport = StubFoldersTransport()
        let engine = FoldersEngine(
            store: FoldersStore(fileURL: root.appendingPathComponent("ledger.json")),
            fileSystem: fs,
            transport: transport,
            clock: StubFolderClock(ms: 1_795_700_000_000)
        )
        engine.isPairedProvider = { true }
        let selected = await engine.handlePickedFolder(url: folderA)
        let id = try XCTUnwrap(selected)

        // Provider refusal returns .refused(.refusedProvider) and keeps list-level pickerNotice nil.
        fs.forceProbeError = FolderWalkError.refusedProvider
        let providerResult = await engine.rechooseFolderResult(folderID: id, url: folderB)
        XCTAssertEqual(providerResult, .refused(.refusedProvider))
        XCTAssertNil(engine.pickerNotice)

        // Local refusal returns .refused(.refusedLocal) and keeps list-level pickerNotice nil.
        fs.forceProbeError = FolderWalkError.refusedLocal
        let localResult = await engine.rechooseFolderResult(folderID: id, url: folderB)
        XCTAssertEqual(localResult, .refused(.refusedLocal))
        XCTAssertNil(engine.pickerNotice)

        // Legacy rechooseFolder populates pickerNotice on failure and clears it on success.
        let failedBool = await engine.rechooseFolder(folderID: id, url: folderB)
        XCTAssertFalse(failedBool)
        XCTAssertEqual(engine.pickerNotice, .refusedLocal)

        fs.forceProbeError = nil
        let succeeded = await engine.rechooseFolderResult(folderID: id, url: folderB)
        XCTAssertEqual(succeeded, .succeeded)
        XCTAssertNil(engine.pickerNotice)
        XCTAssertEqual(engine.folder(id: id)?.name, "FolderB")
    }

    @MainActor
    func testTransientWalkFailuresRequireTwoConsecutiveStrikesAndResetOnRecovery() async throws {
        let root = try self.makeTempDir()
        let folderA = root.appendingPathComponent("WalkFolderA", isDirectory: true)
        let folderB = root.appendingPathComponent("WalkFolderB", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: folderA.appendingPathComponent("note.md"))

        let fs = ThreadCheckingFileSystem()
        let storeFile = root.appendingPathComponent("folders-walk-strikes.json")
        let store = FoldersStore(fileURL: storeFile)
        let transport = StubFoldersTransport()
        let engine = FoldersEngine(
            store: store,
            fileSystem: fs,
            transport: transport,
            clock: StubFolderClock(ms: 1_795_700_000_000)
        )
        engine.isPairedProvider = { true }
        await engine.refreshJournalMetadata()
        let pickedID = await engine.handlePickedFolder(url: folderA)
        let id = try XCTUnwrap(pickedID)
        engine.setKinds(folderID: id, kinds: FolderKinds(notes: true, other: false))
        let confirmed = await engine.confirmFolder(folderID: id, range: .everything)
        XCTAssertTrue(confirmed)
        XCTAssertNil(engine.folder(id: id)?.attention)

        // Strike 1 of .refusedProvider stays calm both in memory and on disk.
        fs.forceWalkError = FolderWalkError.refusedProvider
        await engine.scanAll()
        XCTAssertNil(engine.folder(id: id)?.attention)
        XCTAssertNil(FoldersStore(fileURL: storeFile).ledger.folders.first(where: { $0.id == id })?.attention)

        // Strike 2 escalates to .providerRefused.
        await engine.scanAll()
        XCTAssertEqual(engine.folder(id: id)?.attention, .providerRefused)
        XCTAssertEqual(FoldersStore(fileURL: storeFile).ledger.folders.first(where: { $0.id == id })?.attention, .providerRefused)

        // A successful walk clears attention AND resets streak so the next single failure stays calm.
        fs.forceWalkError = nil
        await engine.scanAll()
        XCTAssertNil(engine.folder(id: id)?.attention)

        fs.forceWalkError = FolderWalkError.refusedLocal
        await engine.scanAll()
        XCTAssertNil(engine.folder(id: id)?.attention)
        await engine.scanAll()
        XCTAssertEqual(engine.folder(id: id)?.attention, .unreadable)

        // rechooseFolderResult resets the streak even while walk failures persist (non-vacuous:
        // internal scanAll inside rechooseFolderResult is strike 1, so attention stays nil until strike 2).
        fs.forceWalkError = FolderWalkError.refusedProvider
        let rechosen = await engine.rechooseFolderResult(folderID: id, url: folderB)
        XCTAssertEqual(rechosen, .succeeded)
        XCTAssertNil(engine.folder(id: id)?.attention)
        await engine.scanAll()
        XCTAssertEqual(engine.folder(id: id)?.attention, .providerRefused)

        engine.turnOff(folderID: id)
        fs.forceWalkError = nil
        engine.turnOn(folderID: id)
        engine.setKinds(folderID: id, kinds: FolderKinds(notes: true, other: false))
        let reconfirmed = await engine.confirmFolder(folderID: id, range: .everything)
        XCTAssertTrue(reconfirmed)
        fs.forceWalkError = FolderWalkError.refusedProvider
        await engine.scanAll()
        XCTAssertNil(engine.folder(id: id)?.attention)

        // Deterministic root loss (.bookmarkInvalid / .missing) still escalates on strike 1.
        fs.forceWalkError = FolderWalkError.bookmarkInvalid
        await engine.scanAll()
        XCTAssertEqual(engine.folder(id: id)?.attention, .bookmarkInvalid)
    }
}
