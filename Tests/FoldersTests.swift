// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CoreGraphics
import Foundation
import os
import ImageIO
import Observation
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
    /// Runs once an upload is prepared, before the last check that it can go.
    var onPrepared: (@Sendable () async -> Void)?
    /// Runs while an upload is out: its bytes are read and its reply hasn't come.
    var onUpload: (@Sendable () async -> Void)?
    /// Prepare each upload as the live client does, so a change that could never be sent isn't taken.
    var buildsBodies = false
    var bodies: [Data] = []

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
        if self.buildsBodies {
            do {
                let prepared = try FoldersWire.buildMultipartBody(
                    delivery: delivery, supported: supported, boundary: "BOUNDARY", readContent: readContent
                )
                self.lock.withLock { self.bodies.append(prepared.body) }
            } catch FoldersWire.BuildError.refusedContent(let paths) {
                return .allFilesRefused(paths)
            } catch {
                return .hold
            }
        }
        await self.onPrepared?()
        guard await canSend() else { return .hold }
        // Exercise content reading just like the live client does.
        for staged in delivery.contentFiles {
            if let data = readContent(staged) {
                self.lock.withLock { self.payloads.append(data) }
            }
        }
        await self.onUpload?()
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
    /// Paths whose bytes can't be read for now.
    var unreadable: Set<String> = []
    private(set) var reads: [String] = []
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
            self.reads.append(relPath)
            let isPlaceholder = self.placeholders.contains(relPath)
            if isPlaceholder { self.placeholderReads.append(relPath) }
            return isPlaceholder || self.unreadable.contains(relPath)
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

/// A folder that is on, with `text` in `a.md` already in the journal.
@MainActor
private final class NoteFolder {
    let dir: URL
    let clock: StubFolderClock
    let transport = StubFoldersTransport()
    let fs = ThreadCheckingFileSystem()
    private let ledgerURL: URL
    private(set) var engine: FoldersEngine
    private(set) var id = ""
    private var taken = 0

    init(in root: URL, _ text: String, startMs: Int64 = 1_795_689_610_000, empty: Bool = false) async throws {
        self.dir = root.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: self.dir, withIntermediateDirectories: true)
        self.clock = StubFolderClock(ms: startMs)
        self.ledgerURL = root.appendingPathComponent("ledger.json")
        self.transport.buildsBodies = true
        self.engine = Self.open(self.ledgerURL, self.fs, self.transport, self.clock)
        let picked = await self.engine.handlePickedFolder(url: self.dir)
        self.id = try XCTUnwrap(picked)
        let confirmed = await self.engine.confirmFolder(folderID: self.id, range: .fromToday)
        XCTAssertTrue(confirmed)
        if empty { return }
        try await self.save("a.md", text)
        let first = await self.take()
        XCTAssertEqual(first, ["added a.md = \(text)"])
    }

    private static func open(
        _ ledgerURL: URL, _ fs: ThreadCheckingFileSystem, _ transport: StubFoldersTransport, _ clock: StubFolderClock
    ) -> FoldersEngine {
        let engine = FoldersEngine(store: FoldersStore(fileURL: ledgerURL), fileSystem: fs, transport: transport, clock: clock)
        engine.isPairedProvider = { true }
        return engine
    }

    /// Start the app again from its saved list, with `edit` made to that file first.
    func reopen(_ edit: ((String) -> String)? = nil) throws {
        if let edit {
            let saved = try String(contentsOf: self.ledgerURL, encoding: .utf8)
            let edited = edit(saved)
            XCTAssertNotEqual(edited, saved)
            try edited.write(to: self.ledgerURL, atomically: true, encoding: .utf8)
        }
        self.engine = Self.open(self.ledgerURL, self.fs, self.transport, self.clock)
    }

    /// Save a file in place, now or with the time given, then look once it has settled.
    func save(_ name: String, _ text: String, atMs ms: Int64? = nil) async throws {
        try self.write(name, text, atMs: ms)
        await self.look()
    }

    func write(_ name: String, _ text: String, atMs ms: Int64? = nil) throws {
        try self.write(name, Data(text.utf8), atMs: ms)
    }

    func write(_ name: String, _ bytes: Data, atMs ms: Int64? = nil) throws {
        let url = self.dir.appendingPathComponent(name)
        try bytes.write(to: url)
        let date = Date(timeIntervalSince1970: Double(ms ?? self.clock.nowMs()) / 1_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    func rename(_ from: String, _ to: String) throws {
        try FileManager.default.moveItem(at: self.dir.appendingPathComponent(from), to: self.dir.appendingPathComponent(to))
    }

    func delete(_ name: String) throws {
        try FileManager.default.removeItem(at: self.dir.appendingPathComponent(name))
    }

    func look() async {
        self.clock.advance(ms: 5_000)
        await self.engine.scanAll()
    }

    func nextWindow() { self.clock.advance(ms: 310_000) }

    /// Do something once, while the next upload is out.
    func duringTheNextUpload(_ change: @escaping @MainActor () async -> Void) {
        let transport = self.transport
        transport.onUpload = {
            transport.onUpload = nil
            await change()
        }
    }

    /// Do something once, when the next upload is prepared but hasn't left.
    func beforeTheNextUploadLeaves(_ change: @escaping @MainActor () async -> Void) {
        let transport = self.transport
        transport.onPrepared = {
            transport.onPrepared = nil
            await change()
        }
    }

    /// What is offered to the journal now, one list per upload, each line in order.
    func drain() async -> [[String]] {
        await self.engine.drainPending()
        let uploads = self.transport.recordedUploads()
        defer { self.taken = uploads.count }
        return uploads.dropFirst(self.taken).map { $0.events.map(Self.line) }
    }

    /// Everything that goes once the current window closes, in order.
    func take() async -> [String] {
        self.nextWindow()
        return await self.drain().flatMap { $0 }
    }

    /// The same, with the kind each goes as and whether that is details only.
    func takeWithKinds() async -> [String] {
        let before = self.transport.recordedUploads().count
        _ = await self.take()
        return self.transport.recordedUploads().dropFirst(before).flatMap(\.events).map {
            "\($0.kind.rawValue)\($0.delivery == .content ? "" : " details") \(Self.line($0))"
        }
    }

    /// Enough prose to count as a document once it has two levels of heading.
    static func longNote(headings: Int) -> String {
        "# Part one\n"
            + (0..<180).map { "This is an ordinary sentence of prose, number \($0), in a long note.\n" }.joined()
            + (headings > 1 ? "## Part two\n" : "")
    }

    /// Bytes that are no kind of text.
    static let notText = Data([0xC3, 0x28]) + Data(" not text".utf8)

    /// Change the saved list to what an earlier version would have left, and start the app again.
    func reopenAsLeft(_ change: (inout FolderRecord) throws -> Void) throws {
        try change(&self.engine.store.ledger.folders[0])
        self.engine.store.save()
        try self.reopen()
    }

    /// Let a document's one-hour wait run out.
    func finishTheHour() async {
        self.clock.advance(ms: 3_700_000)
        await self.look()
    }

    nonisolated static func line(_ event: FolderPendingEvent) -> String {
        let name = event.previousPath.map { "\($0) -> \(event.relPath)" } ?? event.relPath
        return "\(event.verb.rawValue) \(name)" + (event.notePayload.map { " = \($0)" } ?? "")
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
            alreadyThere: false,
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
            alreadyThere: true,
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
        XCTAssertTrue(bodyStr.contains("\"already_there\":false"))
        XCTAssertTrue(bodyStr.contains("\"already_there\":true"))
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
        XCTAssertEqual(
            FoldersWire.classifyUploadReply(statusCode: 500, body: Data(#"{"status":"failed","reason_code":"segment_removed"}"#.utf8)),
            .removedInJournal
        )
    }

    // MARK: - What a folder says of its journal

    @MainActor
    func testAFolderCountsForItsJournalOnlyWhatItTookIn() async throws {
        for (outcome, tookIn, left) in [
            (.delivered, true, 0),
            (.deliveredWithRefusedContent(["other.md"]), true, 0),
            (.removedInJournal, false, 0),
            (.hold, false, 1),
            (.timeCalled, false, 1),
        ] as [(FolderDeliveryOutcome, Bool, Int)] {
            let f = try await NoteFolder(in: self.makeTempDir(), "first")
            let journal = JournalDeliveryFixture(self)
            f.engine.journalDeliveries = journal.record
            try await f.save("a.md", "second")
            f.nextWindow()
            f.transport.nextOutcomes = [outcome]
            await f.engine.drainPending()
            XCTAssertEqual(journal.hasTakenIn, tookIn, "\(outcome)")
            XCTAssertEqual(f.engine.waitingCount, left, "\(outcome)")
        }
    }

    @MainActor
    func testAFolderReplyAfterAnotherJournalIsPairedCountsForNeither() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "first")
        let journal = JournalDeliveryFixture(self)
        f.engine.journalDeliveries = journal.record
        try await f.save("a.md", "second")
        f.nextWindow()
        f.duringTheNextUpload { journal.paired = "journal-b" }
        await f.engine.drainPending()
        XCTAssertFalse(journal.hasTakenIn)
        journal.paired = "journal-a"
        XCTAssertFalse(journal.hasTakenIn)
    }

    @MainActor
    func testAPausedFolderKeepsBackWhatItFinds() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "first")
        XCTAssertFalse(f.engine.holdsUncounted)
        f.engine.pause(folderID: f.id)
        XCTAssertFalse(f.engine.holdsUncounted, "it has found nothing yet")
        try await f.save("a.md", "second")
        f.nextWindow()
        XCTAssertEqual(f.engine.displayWaitingCount, 0)
        XCTAssertEqual(f.engine.waitingCount, 0)
        XCTAssertTrue(f.engine.holdsUncounted)

        await f.engine.resume(folderID: f.id)
        XCTAssertFalse(f.engine.holdsUncounted)
        f.engine.pause(folderID: f.id)
        try await f.save("a.md", "third")
        XCTAssertTrue(f.engine.holdsUncounted)
        f.engine.turnOff(folderID: f.id)
        XCTAssertFalse(f.engine.holdsUncounted, "a folder that is off sends nothing later")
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
    func testEmptyConfirmationSettlingAndWidening() async throws {
        let partial = FolderInventory().recording(["held"], deferred: [], files: [String: Int](), now: 10, complete: false)
        XCTAssertNil(partial.sight("unknown", modified: 1, now: 20).alreadyThere)
        XCTAssertEqual(partial.sight("held", modified: 1, now: 20).alreadyThere, true)
        let f = try await NoteFolder(in: self.makeTempDir(), "", empty: true)
        try f.reopen()
        let start = f.clock.nowMs()
        try f.write("fresh.md", "fresh")
        await f.engine.scanAll()
        try f.reopen()
        f.nextWindow()
        await f.look()
        let first = try XCTUnwrap(f.engine.folder(id: f.id)?.pending.first)
        XCTAssertEqual(first.alreadyThere, false)
        XCTAssertEqual(first.eventMs, start)
        XCTAssertEqual(first.window, f.clock.stamp(at: start).window())

        let root = try self.makeTempDir()
        let old = start - 864_000_000
        try self.writeFile(root.appendingPathComponent("Notes/there.md"), data: Data("there".utf8), mtimeMs: old)
        let g = try await NoteFolder(in: root, "", empty: true)
        g.engine.isPairedProvider = { false }
        try g.write("copy.md", "copy", atMs: old)
        _ = await g.engine.confirmFolder(folderID: g.id, range: .everything)
        let events = try XCTUnwrap(g.engine.folder(id: g.id)?.pending)
        XCTAssertEqual(events.first { $0.relPath == "there.md" }?.alreadyThere, true)
        XCTAssertEqual(events.first { $0.relPath == "there.md" }?.eventMs, old)
        XCTAssertEqual(events.first { $0.relPath == "copy.md" }?.alreadyThere, false)
        XCTAssertEqual(events.first { $0.relPath == "copy.md" }?.eventMs, start)
    }

    @MainActor
    func testAStaleDocumentReceiptStillAcknowledgesItsSibling() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try f.write("wait.pdf", "%PDF-1.4")
        try f.write("other.md", "other")
        await f.look()
        f.nextWindow()
        let prepared = await f.engine.nextDelivery()
        let delivery = try XCTUnwrap(prepared)
        XCTAssertEqual(delivery.events.count, 2)
        f.engine.setKinds(folderID: f.id, kinds: FolderKinds(documents: false, other: true))
        f.engine.recordOutcome(delivery: delivery, outcome: .allFilesRefused(["wait.pdf"]))
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 2)
        f.engine.recordOutcome(delivery: delivery, outcome: .delivered)
        let pending = try XCTUnwrap(f.engine.folder(id: f.id)?.pending)
        XCTAssertEqual(pending.map(\.relPath), ["wait.pdf"])
        XCTAssertEqual(pending.first?.delivery, .metadataOnly)
    }

    @MainActor
    func testArrivalFollowsAWaitingNoteAndDocument() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "a")
        let old = f.clock.nowMs() - 864_000_000
        try f.write("copy.md", "text", atMs: old)
        try f.write("copy.pdf", "%PDF-1.4 one", atMs: old)
        await f.look()
        let first = f.clock.nowMs()
        try f.rename("copy.md", "moved.md")
        try await f.save("copy.pdf", "%PDF-1.4 second", atMs: old + 5000)
        _ = await f.take()
        for name in ["moved.md", "copy.pdf"] {
            let event = try XCTUnwrap(f.transport.recordedUploads().flatMap(\.events).first { $0.relPath == name })
            XCTAssertEqual(event.alreadyThere, false)
            XCTAssertEqual(event.eventMs, first)
            XCTAssertEqual(event.window, f.clock.stamp(at: first).window())
        }
    }

    @MainActor
    func testOnlyFilesAbsentAtAnEarlierLookArrived() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        let old = f.clock.nowMs() - 864_000_000
        try f.write(".cloud.md.icloud", "stub", atMs: old)
        await f.look()
        try f.reopen()
        try f.delete(".cloud.md.icloud")
        try f.write("cloud.md", "cloud", atMs: old)
        try f.write("copy.md", "copy", atMs: old)
        f.clock.advance(ms: 10_000)
        let fresh = f.clock.nowMs()
        try f.write("fresh.md", "fresh", atMs: fresh)
        f.clock.advance(ms: 86_400_000)
        await f.look()
        let seen = f.clock.nowMs()
        _ = await f.take()
        func event(_ path: String) throws -> FolderPendingEvent {
            try XCTUnwrap(f.transport.recordedUploads().flatMap(\.events).first { $0.relPath == path })
        }
        XCTAssertEqual(try event("cloud.md").alreadyThere, true)
        XCTAssertEqual(try event("cloud.md").eventMs, old)
        XCTAssertEqual(try event("copy.md").alreadyThere, false)
        XCTAssertEqual(try event("copy.md").eventMs, seen)
        let lines = f.transport.bodies.flatMap { String(decoding: $0, as: UTF8.self).components(separatedBy: "\n") }
        let copy = try XCTUnwrap(lines.first { $0.contains("\"path\":\"copy.md\"") })
        XCTAssertTrue(copy.contains("\"already_there\":false"))
        let cloud = try XCTUnwrap(lines.first { $0.contains("\"path\":\"cloud.md\"") })
        XCTAssertTrue(cloud.contains("\"already_there\":true"))
        XCTAssertEqual(try event("copy.md").metadata.modifiedMs, old)
        XCTAssertEqual(try event("fresh.md").alreadyThere, false)
        XCTAssertEqual(try event("fresh.md").eventMs, fresh)

        try f.reopenAsLeft { $0.inventory = nil }
        try await f.save("unknown.md", "unknown", atMs: old)
        _ = await f.take()
        XCTAssertNil(try event("unknown.md").alreadyThere)
        XCTAssertEqual(try event("unknown.md").eventMs, old)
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
        // Nothing sent or inventoried before confirm.
        XCTAssertNil(engine.folder(id: id)?.inventory)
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
        XCTAssertEqual(engine.folder(id: id)?.fallbackToDetails, 1)
        engine.restartFirstSetup()
        let reset = try XCTUnwrap(engine.folder(id: id))
        XCTAssertEqual(reset.fallbackToDetails, 0, "a new journal has taken none of these files as details only")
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

    @MainActor
    func testPairedFolderCountFollowsWindowThroughRetryAndSetup() async throws {
        let root = try self.makeTempDir()
        let dir = root.appendingPathComponent("Notes", isDirectory: true)
        let start: Int64 = 1_795_689_600_000
        let clock = StubFolderClock(ms: start + 299_999)
        let transport = StubFoldersTransport()
        let store = FoldersStore(fileURL: root.appendingPathComponent("ledger.json"))
        let engine = FoldersEngine(store: store, transport: transport, clock: clock)
        try self.writeFile(dir.appendingPathComponent("now.md"), data: Data("today".utf8), mtimeMs: start + 1_000)
        let picked = await engine.handlePickedFolder(url: dir)
        let id = try XCTUnwrap(picked)
        let confirmed = await engine.confirmFolder(folderID: id, range: .fromToday)
        XCTAssertTrue(confirmed)
        XCTAssertEqual(engine.folder(id: id)?.backfillTotal, 0)
        XCTAssertEqual(engine.displayWaitingCount, 1)
        engine.isPairedProvider = { true }
        XCTAssertEqual(engine.displayWaitingCount, 0)
        XCTAssertEqual(engine.tileRollup().subtext, "Notes")
        XCTAssertEqual(engine.waitingCount, 1)
        clock.advance(ms: 1)
        XCTAssertEqual(engine.displayWaitingCount, 1)
        XCTAssertEqual(engine.tileRollup().subtext, FoldersVocabulary.waitingFolder("Notes", count: 1))
        let offered = await engine.nextDelivery()
        engine.recordOutcome(delivery: try XCTUnwrap(offered), outcome: .hold)
        let retry = await engine.nextDelivery()
        XCTAssertNil(retry)
        XCTAssertEqual(engine.displayWaitingCount, 1)

        store.ledger.folders[0].attention = .unreadable
        engine.isPairedProvider = { false }
        XCTAssertEqual(engine.displayWaitingCount, 1)
        engine.isPairedProvider = { true }
        XCTAssertEqual(engine.displayWaitingCount, 0)
        XCTAssertEqual(engine.unsendableCount, 1)
        XCTAssertEqual(engine.waitingCount, 1)
        store.ledger.folders[0].attention = nil
        transport.capability = false
        await engine.refreshJournalMetadata()
        XCTAssertEqual(engine.displayWaitingCount, 0)
        XCTAssertEqual(engine.unsendableCount, 1)
        engine.restartFirstSetup()
        XCTAssertEqual(engine.displayWaitingCount, 1)
        engine.isPairedProvider = { false }
        _ = await engine.confirmFolder(folderID: id, range: .fromToday)
        engine.pause(folderID: id)
        engine.isPairedProvider = { true }
        engine.restartFirstSetup()
        XCTAssertEqual(engine.displayWaitingCount, 0)
        XCTAssertEqual(engine.folder(id: id)?.pending.count, 1)
    }

    @MainActor
    func testReturningFolderRefreshesWhenAnotherWindowClosesOffline() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "first")
        try await f.save("a.md", "second")
        f.nextWindow()
        try await f.save("b.md", "new")
        f.engine.isConnectedProvider = { false }
        f.engine.restartFirstSetup()
        XCTAssertEqual(f.engine.waitingCount, 2)
        XCTAssertEqual(f.engine.displayWaitingCount, 1)
        let refreshed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = f.engine.displayWaitingCount
        } onChange: {
            refreshed.withLock { $0 = true }
        }
        f.nextWindow()
        await f.engine.scanAll()
        XCTAssertTrue(refreshed.withLock { $0 })
        XCTAssertEqual(f.engine.displayWaitingCount, 2)
    }

    @MainActor
    func testOlderProgressUsesAllMarkedFilesAcrossRangesRestartAndRefusals() async throws {
        let root = try self.makeTempDir()
        let dir = root.appendingPathComponent("Notes", isDirectory: true)
        let start: Int64 = 1_795_689_600_000
        let clock = StubFolderClock(ms: start + 10_000)
        let url = root.appendingPathComponent("ledger.json")
        let store = FoldersStore(fileURL: url)
        var engine = FoldersEngine(store: store, transport: StubFoldersTransport(), clock: clock)
        for (name, delta) in [("now", 1_000), ("first", -300_000), ("second", -600_000), ("yesterday", -86_400_000)] {
            try self.writeFile(dir.appendingPathComponent(name + ".md"), data: Data(name.utf8), mtimeMs: start + Int64(delta))
        }
        let picked = await engine.handlePickedFolder(url: dir)
        let id = try XCTUnwrap(picked)
        _ = await engine.confirmFolder(folderID: id, range: .fromToday)
        XCTAssertEqual(engine.folder(id: id)?.pending.count, 3)
        XCTAssertEqual(engine.folder(id: id)?.backfillTotal, 2)
        _ = await engine.confirmFolder(folderID: id, range: .last30Days)
        XCTAssertEqual(engine.folder(id: id)?.pending.count, 4)
        XCTAssertEqual(engine.folder(id: id)?.backfillTotal, 3)
        let first = await engine.nextDelivery()
        engine.recordOutcome(delivery: try XCTUnwrap(first), outcome: .delivered)
        XCTAssertEqual(engine.folder(id: id)?.backfillDone, 1)
        let ids = store.ledger.folders[0].pending.map(\.id)
        store.ledger.folders[0].backfillTotal = 99
        XCTAssertTrue(store.save())
        engine = FoldersEngine(store: FoldersStore(fileURL: url), transport: StubFoldersTransport(), clock: clock)
        XCTAssertEqual(engine.folder(id: id)?.pending.map(\.id), ids)
        XCTAssertEqual(engine.folder(id: id)?.backfillTotal, 3)
        XCTAssertEqual(engine.folder(id: id)?.backfillDone, 1)
        let second = await engine.nextDelivery()
        engine.recordOutcome(delivery: try XCTUnwrap(second), outcome: .deliveredWithRefusedContent(["second.md"]))
        XCTAssertEqual(engine.folder(id: id)?.backfillTotal, 3)
        XCTAssertEqual(engine.folder(id: id)?.backfillDone, 1)
        let details = await engine.nextDelivery()
        XCTAssertEqual(details?.events.first?.delivery, .metadataOnly)
        engine.recordOutcome(delivery: try XCTUnwrap(details), outcome: .allFilesRefused(["second.md"]))
        XCTAssertEqual(engine.folder(id: id)?.backfillTotal, 2)
        XCTAssertEqual(engine.folder(id: id)?.backfillDone, 1)
        let last = await engine.nextDelivery()
        engine.recordOutcome(delivery: try XCTUnwrap(last), outcome: .delivered)
        XCTAssertEqual(engine.folder(id: id)?.backfillTotal, 0)
        XCTAssertEqual(engine.folder(id: id)?.backfillDone, 0)
        XCTAssertEqual(engine.folder(id: id)?.pending.map(\.relPath), ["now.md"])
    }

    @MainActor
    func testOlderFilesLeaveProgressOnRemovalKindChangeAndFinalRejection() async throws {
        let root = try self.makeTempDir()
        let old: Int64 = 1_795_689_610_000 - 86_400_000
        for name in ["gone.md", "skip.md", "doc.pdf"] {
            try self.writeFile(root.appendingPathComponent("Notes/\(name)"), data: Data(name.utf8), mtimeMs: old)
        }
        let f = try await NoteFolder(in: root, "one")
        f.engine.isPairedProvider = { false }
        _ = await f.engine.confirmFolder(folderID: f.id, range: .everything)
        XCTAssertEqual(f.engine.folder(id: f.id)?.backfillTotal, 3)
        try FileManager.default.removeItem(at: f.dir.appendingPathComponent("gone.md"))
        await f.look()
        XCTAssertEqual(f.engine.folder(id: f.id)?.backfillTotal, 2)
        f.engine.setKinds(folderID: f.id, kinds: FolderKinds(notes: false, other: false))
        XCTAssertEqual(f.engine.folder(id: f.id)?.backfillTotal, 1)
        let last = await f.engine.nextDelivery()
        f.engine.recordOutcome(delivery: try XCTUnwrap(last), outcome: .invalidPermanent)
        XCTAssertEqual(f.engine.folder(id: f.id)?.backfillTotal, 0)
    }

    func testWorstSignalWinsTileRollupOrdering() {
        let empty = FoldersEngine.computeTileRollup(folders: [], isPaired: true, capabilityListed: true, waitingCount: 0)
        XCTAssertEqual(empty.state, .readyToSetUp)
        XCTAssertFalse(empty.showsSubtext)

        let fOff = FolderRecord(id: "a", name: "A", displayLabel: "A", bookmarkData: nil, canonicalPath: "/a", mode: .off)
        let fPaused = FolderRecord(id: "b", name: "B", displayLabel: "B", bookmarkData: nil, canonicalPath: "/b", mode: .paused)
        let fOn = FolderRecord(id: "c", name: "C", displayLabel: "C", bookmarkData: nil, canonicalPath: "/c", mode: .on)
        let fSetup = FolderRecord(id: "d", name: "D", displayLabel: "D", bookmarkData: nil, canonicalPath: "/d", mode: .settingUp)
        let fAttn = FolderRecord(id: "e", name: "E", displayLabel: "E", bookmarkData: nil, canonicalPath: "/e", mode: .on, attention: .bookmarkInvalid)

        XCTAssertEqual(FoldersEngine.computeTileRollup(folders: [fOff], isPaired: true, capabilityListed: true, waitingCount: 0).state, .off)
        XCTAssertEqual(FoldersEngine.computeTileRollup(folders: [fOff, fPaused], isPaired: true, capabilityListed: true, waitingCount: 0).state, .paused)
        XCTAssertEqual(FoldersEngine.computeTileRollup(folders: [fPaused, fOn], isPaired: true, capabilityListed: true, waitingCount: 0).state, .active)
        XCTAssertEqual(FoldersEngine.computeTileRollup(folders: [fOn, fSetup], isPaired: true, capabilityListed: true, waitingCount: 0).state, .enrolling)
        XCTAssertEqual(FoldersEngine.computeTileRollup(folders: [fSetup, fAttn], isPaired: true, capabilityListed: true, waitingCount: 0).state, .needsAttention)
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

        // Close the window that saw the old file arrive.
        for _ in 0..<30 {
            if engine.folder(id: id)?.pending.isEmpty == false { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        clock.advance(ms: 310_000)
        // Wait up to 3 seconds for the active poll loop to pick up and deliver without a manual checkNow.
        for _ in 0..<30 {
            if !transport.recordedUploads().isEmpty { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(transport.recordedUploads().count, 1)
        XCTAssertEqual(transport.recordedUploads().first?.events.first?.relPath, "while-open.md")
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
        XCTAssertEqual(engine.folder(id: id)?.backfillTotal, 0)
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
    func testOlderFilesOnlyInICloudComeInOnlyWithinTheRangeChosenLater() async throws {
        for isPaused in [false, true] {
            let root = try self.makeTempDir()
            let folderDir = root.appendingPathComponent("Documents", isDirectory: true)
            let tBase: Int64 = 1_795_689_600_000
            let clock = StubFolderClock(ms: tBase + 360_000)
            let fromMs = FolderBackfillRange.last6Months.startMs(nowMs: clock.nowMs(), timeZone: clock.timeZone)
            try self.writeFile(folderDir.appendingPathComponent("today.pdf"), data: Data("%PDF-1.4 a".utf8), mtimeMs: tBase + 60_000)
            try self.writeFile(folderDir.appendingPathComponent("first.pdf"), data: Data("%PDF-1.4 b".utf8), mtimeMs: fromMs)
            try self.writeFile(folderDir.appendingPathComponent("before.pdf"), data: Data("%PDF-1.4 c".utf8), mtimeMs: fromMs - 1_000)
            try self.writeFile(folderDir.appendingPathComponent("talk.vtt"), data: Data("WEBVTT".utf8), mtimeMs: fromMs + 60_000)

            let transport = StubFoldersTransport()
            let fs = ThreadCheckingFileSystem()
            fs.markPlaceholders(["first.pdf", "before.pdf", "talk.vtt"])
            let engine = FoldersEngine(
                store: FoldersStore(fileURL: root.appendingPathComponent("ledger.json")),
                fileSystem: fs, transport: transport, clock: clock
            )
            engine.isPairedProvider = { true }
            let picked = await engine.handlePickedFolder(url: folderDir)
            let id = try XCTUnwrap(picked)
            let kinds = FolderKinds(transcripts: false, other: false)
            engine.setKinds(folderID: id, kinds: kinds)
            await engine.setDownloadsFromCloud(folderID: id, on: true)
            let confirmed = await engine.confirmFolder(folderID: id, range: .fromToday)
            XCTAssertTrue(confirmed)
            clock.advance(ms: 600_000)
            await engine.drainPending()
            XCTAssertEqual(transport.recordedUploads().flatMap(\.events).map(\.relPath), ["today.pdf"])
            XCTAssertEqual(fs.snapshot().fetched, [], "they are from before the folder was added")

            // iCloud takes back the one that has gone, and the owner brings in older files.
            fs.markPlaceholders(["today.pdf"])
            let sent = try XCTUnwrap(engine.folder(id: id)?.files["today.pdf"])
            if isPaused { engine.pause(folderID: id) }
            let widened = await engine.confirmFolder(folderID: id, range: .last6Months)
            XCTAssertTrue(widened)
            await engine.cloudKickTask?.value
            if isPaused {
                XCTAssertEqual(engine.folder(id: id)?.mode, .paused)
                XCTAssertEqual(engine.folder(id: id)?.cloudWaiting, 1)
                XCTAssertEqual(fs.snapshot().fetched, [], "a paused folder never downloads")
                await engine.resume(folderID: id)
            }
            XCTAssertEqual(fs.snapshot().fetched, ["first.pdf"])

            await engine.scanFolder(folderID: id)
            clock.advance(ms: 600_000)
            await engine.drainPending()
            await engine.cloudReleaseTask?.value
            await engine.scanFolder(folderID: id)
            XCTAssertEqual(transport.recordedUploads().flatMap(\.contentFiles).map(\.relPath), ["today.pdf", "first.pdf"])
            XCTAssertEqual(transport.recordedUploads().flatMap(\.events).map(\.relPath), ["today.pdf", "first.pdf"])
            XCTAssertEqual(fs.snapshot().fetched, ["first.pdf"])
            XCTAssertEqual(engine.folder(id: id)?.files["before.pdf"]?.excludedBeforeSpan, true)
            XCTAssertEqual(engine.folder(id: id)?.files["today.pdf"], sent, "a file the journal has is left as it was")
            XCTAssertEqual(engine.folder(id: id)?.kinds, kinds)
        }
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

    // MARK: - One Note's Changes, In Order

    @MainActor
    func testANoteRenamedAndEditedBeforeTheNextLookSendsItsNewText() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("plain.md", "same")
        _ = await f.take()

        let before = f.fs.reads.count
        try f.rename("a.md", "b.md")
        try f.rename("plain.md", "moved.md")
        try await f.save("b.md", "one and two")
        XCTAssertEqual(f.fs.reads.dropFirst(before), ["b.md"], "only the edited note is read")

        try f.reopen()
        await f.look()
        f.nextWindow()
        let next = await f.engine.nextDelivery()
        let delivery = try XCTUnwrap(next)
        let built = try FoldersWire.buildMultipartBody(
            delivery: delivery, supported: .default, boundary: "BOUNDARY",
            readContent: { try? Data(contentsOf: f.dir.appendingPathComponent($0.relPath)) }
        )
        XCTAssertEqual(built.partNames.count, 2, "a plain rename carries no text")
        let lines = String(decoding: built.body, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            .filter { $0["event"] != nil }
        XCTAssertEqual(lines.map { $0["event"] as? String }, ["renamed", "renamed"])
        let edited = try XCTUnwrap(lines.first { $0["path"] as? String == "b.md" })
        XCTAssertEqual(edited["previous_path"] as? String, "a.md")
        XCTAssertEqual(edited["content_hash"] as? String, folderSHA256Hex(Data("one and two".utf8)))
        let plain = try XCTUnwrap(lines.first { $0["path"] as? String == "moved.md" })
        XCTAssertEqual(plain["previous_path"] as? String, "plain.md")
        XCTAssertNil(plain["part"])

        let sent = await f.take()
        XCTAssertEqual(Set(sent), ["renamed a.md -> b.md = one and two", "renamed plain.md -> moved.md"])
        try f.reopen()
        await f.look()
        let after = await f.take()
        XCTAssertEqual(after, [])
        try await f.save("b.md", "three")
        let later = await f.take()
        XCTAssertEqual(later, ["edited b.md = three"])
    }

    @MainActor
    func testAWaitingEditGoesWithTheNoteWhenItIsRenamed() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("a.md", "two")
        let before = f.fs.reads.count
        f.nextWindow()
        try f.rename("a.md", "b.md")
        await f.look()
        XCTAssertEqual(f.fs.reads.count, before, "its text is already held")
        let first = await f.take()
        XCTAssertEqual(first, ["renamed a.md -> b.md = two"])
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)

        // The same when the rename comes after the look and before the send.
        try await f.save("b.md", "three")
        f.nextWindow()
        try f.rename("b.md", "c.md")
        let missing = await f.drain()
        XCTAssertEqual(missing, [])
        await f.look()
        let second = await f.take()
        XCTAssertEqual(second, ["renamed b.md -> c.md = three"])
    }

    @MainActor
    func testARenameAndALaterEditBothReachTheJournal() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try f.rename("a.md", "b.md")
        await f.look()
        try await f.save("b.md", "two")
        let sameWindow = await f.take()
        XCTAssertEqual(sameWindow, ["renamed a.md -> b.md = two"])

        // Something new at the old name, then an edit at the new one in a later window.
        try f.rename("b.md", "c.md")
        await f.look()
        try await f.save("b.md", "new")
        f.nextWindow()
        try await f.save("c.md", "three")
        let laterWindow = await f.take()
        XCTAssertEqual(laterWindow, ["renamed b.md -> c.md", "added b.md = new", "edited c.md = three"])

        // Taking the edit back leaves the rename.
        try f.rename("c.md", "d.md")
        await f.look()
        try await f.save("d.md", "four")
        try await f.save("d.md", "three")
        let undone = await f.take()
        XCTAssertEqual(undone, ["renamed c.md -> d.md"])
    }

    @MainActor
    func testRenamesThatEndAtAKnownNameSayOnlyWhatChanged() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        // Renamed away and back.
        try f.rename("a.md", "b.md")
        await f.look()
        try f.rename("b.md", "a.md")
        await f.look()
        let back = await f.take()
        XCTAssertEqual(back, [])

        // Renamed, then gone before that went: the journal knows the old name.
        try f.rename("a.md", "b.md")
        await f.look()
        try f.delete("b.md")
        await f.look()
        let gone = await f.take()
        XCTAssertEqual(gone, ["removed a.md"])

        // The same, with another file at the old name.
        try await f.save("c.md", "two")
        _ = await f.take()
        try f.rename("c.md", "d.md")
        await f.look()
        try f.delete("d.md")
        try await f.save("c.md", "new")
        let taken = await f.take()
        XCTAssertEqual(taken, ["removed c.md", "added c.md = new"])

        // Gone, back and renamed before any of it went.
        try f.delete("c.md")
        await f.look()
        try await f.save("c.md", "back")
        try f.rename("c.md", "e.md")
        await f.look()
        let moved = await f.take()
        XCTAssertEqual(moved, ["removed c.md", "added e.md = back"])
    }

    @MainActor
    func testTwoNotesThatSwapNamesKeepTheirOwnText() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("b.md", "other")
        _ = await f.take()
        for (from, to) in [("a.md", "aside.md"), ("b.md", "a.md"), ("aside.md", "b.md")] {
            try f.rename(from, to)
            await f.look()
        }
        try await f.save("a.md", "other, edited")
        try await f.save("b.md", "one, edited")
        let sent = await f.take()
        XCTAssertEqual(sent, [
            "renamed a.md -> b.md", "renamed b.md -> a.md = other, edited", "edited b.md = one, edited",
        ])
    }

    @MainActor
    func testANoteRenamedOntoADeletedOneKeepsItsText() async throws {
        for editFirst in [true, false] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try await f.save("b.md", "other")
            _ = await f.take()
            if editFirst { try await f.save("a.md", "two") }
            try f.delete("b.md")
            await f.look()
            try f.rename("a.md", "b.md")
            await f.look()
            if !editFirst { try await f.save("b.md", "two") }
            let sent = await f.take()
            XCTAssertEqual(sent, ["removed b.md", "renamed a.md -> b.md = two"])
        }

        // Renamed first, so the rename is older than the removal.
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("b.md", "other")
        _ = await f.take()
        try f.rename("a.md", "aside.md")
        await f.look()
        try f.delete("b.md")
        await f.look()
        try f.rename("aside.md", "b.md")
        await f.look()
        try await f.save("b.md", "two")
        let sent = await f.take()
        XCTAssertEqual(sent, ["renamed a.md -> b.md", "removed b.md", "edited b.md = two"])
    }

    @MainActor
    func testANewNoteRenamedOntoANameJustLeftEndsThere() async throws {
        for inALaterWindow in [false, true] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try await f.save("n.md", "new")
            if inALaterWindow { f.nextWindow() }
            try f.delete("a.md")
            await f.look()
            try f.rename("n.md", "a.md")
            await f.look()
            let sent = await f.take()
            XCTAssertEqual(sent, ["removed a.md", "added a.md = new"])
        }

        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("n.md", "new")
        try await f.save("a.md", "one, edited")
        try f.rename("a.md", "aside.md")
        await f.look()
        try f.rename("n.md", "a.md")
        await f.look()
        let sent = await f.take()
        XCTAssertEqual(sent, ["renamed a.md -> aside.md = one, edited", "added a.md = new"])
    }

    @MainActor
    func testADeletedNoteStaysDeletedWhateverHadItsNameSince() async throws {
        var f = try await NoteFolder(in: self.makeTempDir(), "one")
        try f.delete("a.md")
        await f.look()
        try await f.save("a.md", "new")
        try await f.save("a.md", "new, edited")
        try f.delete("a.md")
        await f.look()
        let deletedTwice = await f.take()
        XCTAssertEqual(deletedTwice, ["removed a.md"])

        // Another note's edit and undo at that name.
        f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("c.md", "three")
        _ = await f.take()
        try f.delete("c.md")
        await f.look()
        try f.rename("a.md", "c.md")
        await f.look()
        try await f.save("c.md", "one, edited")
        try await f.save("c.md", "one")
        let undone = await f.take()
        XCTAssertEqual(undone, ["removed c.md", "renamed a.md -> c.md"])

        // Renamed, then deleted while something else is at the old name.
        for olderCopy in [false, true] {
            f = try await NoteFolder(in: self.makeTempDir(), "one")
            let saved = f.clock.nowMs()
            try f.rename("a.md", "b.md")
            await f.look()
            try f.delete("b.md")
            try await f.save("a.md", "other", atMs: olderCopy ? saved : nil)
            if !olderCopy {
                try f.delete("a.md")
                await f.look()
            }
            let sent = await f.take()
            XCTAssertEqual(sent, ["removed a.md"] + (olderCopy ? ["added a.md = other"] : []))
        }

        // Put back while the folder is being set up again, then deleted before it goes.
        f = try await NoteFolder(in: self.makeTempDir(), "one")
        try f.delete("a.md")
        await f.look()
        f.engine.restartFirstSetup()
        try f.write("a.md", "one")
        f.clock.advance(ms: 5_000)
        _ = await f.engine.confirmFolder(folderID: f.id, range: .fromToday)
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.map(NoteFolder.line), ["removed a.md", "added a.md = one"])
        try f.delete("a.md")
        await f.look()
        let putBack = await f.take()
        XCTAssertEqual(putBack, ["removed a.md"])
    }

    @MainActor
    func testAWaitingNoteThatMovesJustBeforeASendEndsWhereItIs() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("n.md", "new")
        f.nextWindow()
        try await f.save("n.md", "new, edited")
        f.nextWindow()
        try f.rename("n.md", "moved.md")
        let missing = await f.drain()
        XCTAssertEqual(missing, [])
        await f.look()
        try f.rename("a.md", "n.md")
        await f.look()
        let sent = await f.take()
        XCTAssertEqual(sent, ["renamed a.md -> n.md", "added moved.md = new, edited"])
    }

    @MainActor
    func testANewNoteWaitsForTheRenameThatLeftItsName() async throws {
        for listingIsComplete in [true, false] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try f.rename("a.md", "b.md")
            await f.look()
            try await f.save("a.md", "new")
            f.nextWindow()
            // Moved again since the look, so the rename is left out of this upload.
            try f.rename("b.md", "c.md")
            if listingIsComplete {
                let early = await f.drain()
                XCTAssertEqual(early, [])
                await f.look()
                let sent = await f.take()
                XCTAssertEqual(sent, ["renamed a.md -> c.md", "added a.md = new"])
            } else {
                // Nothing will say where it went, so the new note doesn't wait.
                try f.delete("c.md")
                f.fs.forceIncomplete = true
                await f.look()
                let sent = await f.drain()
                XCTAssertEqual(sent, [["added a.md = new"]])
            }
        }
    }

    @MainActor
    func testADetailsOnlyFileRenamedAndEditedKeepsItsRename() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("a.zip", "zip")
        _ = await f.take()
        try f.rename("a.zip", "b.zip")
        try await f.save("b.zip", "zip, longer")
        let sent = await f.take()
        XCTAssertEqual(Set(sent), ["renamed a.zip -> b.zip", "edited b.zip"])
        try f.rename("b.zip", "c.zip")
        await f.look()
        try await f.save("c.zip", "zip, longer still")
        let later = await f.take()
        XCTAssertEqual(Set(later), ["renamed b.zip -> c.zip", "edited c.zip"])
    }

    @MainActor
    func testARenamedNoteStillBeingWrittenIsNotARemoval() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try f.rename("a.md", "b.md")
        try f.write("b.md", "two")
        await f.engine.scanAll()
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
        await f.look()
        let sent = await f.take()
        XCTAssertEqual(sent, ["renamed a.md -> b.md = two"])
    }

    @MainActor
    func testANoteRenamedInICloudAloneIsNotReadAndNotARemoval() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try f.rename("a.md", "b.md")
        f.fs.markPlaceholders(["b.md"])
        try await f.save("b.md", "one and two")
        XCTAssertEqual(f.fs.snapshot().reads, [])
        let renamed = await f.take()
        XCTAssertEqual(renamed, ["renamed a.md -> b.md"])

        // Its text comes once the owner has it on this device.
        f.fs.placeholders = []
        await f.look()
        let edited = await f.take()
        XCTAssertEqual(edited, ["edited b.md = one and two"])
    }

    @MainActor
    func testADeliveredDocumentRenamedAndEditedKeepsItsOneHourWait() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("draft.pdf", "%PDF-1.4 v1")
        _ = await f.take()
        try f.rename("draft.pdf", "final.pdf")
        try await f.save("final.pdf", "%PDF-1.4 v2")
        let renamed = await f.take()
        XCTAssertEqual(renamed, ["renamed draft.pdf -> final.pdf"])
        f.clock.advance(ms: 60 * 60 * 1_000)
        await f.look()
        let revised = await f.take()
        XCTAssertEqual(revised, ["revised final.pdf"])

        // A revision already waiting follows its document.
        try await f.save("final.pdf", "%PDF-1.4 v3")
        f.clock.advance(ms: 65 * 60 * 1_000)
        await f.look()
        try f.rename("final.pdf", "sent.pdf")
        await f.look()
        let followed = await f.take()
        XCTAssertEqual(followed, ["renamed final.pdf -> sent.pdf", "revised sent.pdf"])

        // A newer save takes its place, because its bytes are gone.
        try await f.save("sent.pdf", "%PDF-1.4 v4")
        f.clock.advance(ms: 65 * 60 * 1_000)
        await f.look()
        try await f.save("sent.pdf", "%PDF-1.4 v5")
        let replaced = await f.take()
        XCTAssertEqual(replaced, [])
        f.clock.advance(ms: 60 * 60 * 1_000)
        await f.look()
        let newest = await f.take()
        XCTAssertEqual(newest, ["revised sent.pdf"])
        XCTAssertEqual(f.transport.payloads.last, Data("%PDF-1.4 v5".utf8))
    }

    @MainActor
    func testNoteEditsCompareLinesAndKeepTheFullText() async throws {
        let cases = [
            ("", "\n", true),
            ("a", "", true),
            ("a", "a\n", false),
            ("a\n", "a\n\n", true),
            ("a\nb\n", "a\r\nb\r\n", false),
            ("a\n", "a\r", false),
            ("café\n", "cafe\u{301}\r\n", false),
            ("café\n", "cafe\u{301}!\r\n", true),
            (String(repeating: "x\n", count: 501), String(repeating: "y\n", count: 501), true)
        ]
        for (before, after, changed) in cases {
            let f = try await NoteFolder(in: self.makeTempDir(), before)
            try await f.save("a.md", after)
            let sent = await f.take()
            XCTAssertEqual(sent, changed ? ["edited a.md = \(after)"] : [])
            let edits = f.transport.recordedUploads().dropFirst().flatMap(\.events)
            XCTAssertEqual(edits.compactMap { $0.notePayload.map { Data($0.utf8) } }, changed ? [Data(after.utf8)] : [])
        }
    }

    @MainActor
    func testOnlyASameWindowUndoCanDropEquivalentLines() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "café\n")
        let restored = "cafe\u{301}\r\n"
        try await f.save("a.md", "B")
        try await f.save("a.md", restored)
        let nothing = await f.take()
        XCTAssertEqual(nothing, [])

        try await f.save("a.md", "B")
        f.nextWindow()
        try await f.save("a.md", restored)
        try f.reopen()
        let both = await f.take()
        XCTAssertEqual(both, ["edited a.md = B", "edited a.md = \(restored)"])
        let edits = f.transport.recordedUploads().dropFirst().flatMap(\.events)
        XCTAssertEqual(edits.compactMap { $0.notePayload.map { Data($0.utf8) } }, [Data("B".utf8), Data(restored.utf8)])
    }

    @MainActor
    func testAnEditUndoneInALaterWindowEndsOnTheRestoredText() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "A")
        // Undone in the same window: nothing to say.
        try await f.save("a.md", "B")
        try await f.save("a.md", "A")
        let nothing = await f.take()
        XCTAssertEqual(nothing, [])

        try await f.save("a.md", "B")
        f.nextWindow()
        try await f.save("a.md", "A")
        try await f.save("other.md", "newest")
        try f.reopen()
        f.nextWindow()
        // The edit has to try again: its undo waits with it, others go on.
        f.transport.nextOutcomes = [.delivered, .hold]
        let first = await f.drain()
        XCTAssertEqual(first, [["added other.md = newest"], ["edited a.md = B"]])
        let waiting = await f.drain()
        XCTAssertEqual(waiting, [])
        let both = await f.take()
        XCTAssertEqual(both, ["edited a.md = B", "edited a.md = A"])
        try f.reopen()
        await f.look()
        let after = await f.take()
        XCTAssertEqual(after, [])
    }

    @MainActor
    func testAChangeBehindAnotherIsNotDueOnItsOwn() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "A")
        try await f.save("a.md", "B")
        f.nextWindow()
        try await f.save("a.md", "C")
        f.nextWindow()
        f.transport.nextOutcomes = [.hold]
        _ = await f.drain()
        let pending = try XCTUnwrap(f.engine.folder(id: f.id)).pending
        XCTAssertEqual(pending.count, 2)
        let order = FolderSendOrder(pending, nowMs: f.clock.nowMs())
        XCTAssertEqual(order.ready, [])
        XCTAssertEqual(order.nextDueMs, f.clock.nowMs() + FolderConstants.retryMs[0])
    }

    @MainActor
    func testANoteInAWindowThatKeepsFailingGoesOnItsOwnInOrder() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "A")
        try await f.save("a.md", "B")
        try await f.save("bad.pdf", "%PDF-1.4")
        f.nextWindow()
        try await f.save("a.md", "A")
        f.nextWindow()
        for step in FolderConstants.retryMs {
            f.transport.nextOutcomes = [.hold]
            let together = await f.drain()
            XCTAssertEqual(together, [["edited a.md = B", "added bad.pdf"]])
            f.clock.advance(ms: step)
        }
        let sent = await f.drain()
        XCTAssertEqual(sent, [["edited a.md = B"], ["edited a.md = A"], ["added bad.pdf"]])
    }

    @MainActor
    func testANewNoteIsNotHeldByAFailingWindowTwoChangesBack() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("c.md", "three")
        _ = await f.take()
        try await f.save("bad.pdf", "%PDF-1.4")
        try f.delete("c.md")
        await f.look()
        try f.rename("a.md", "c.md")
        await f.look()
        f.nextWindow()
        try await f.save("a.md", "new")
        f.nextWindow()
        for step in FolderConstants.retryMs {
            f.transport.nextOutcomes = [.hold]
            let together = await f.drain()
            XCTAssertEqual(together, [["added bad.pdf", "removed c.md", "renamed a.md -> c.md"]])
            f.clock.advance(ms: step)
        }
        f.transport.nextOutcomes = [.delivered, .delivered, .delivered, .hold]
        let sent = await f.drain()
        XCTAssertEqual(sent, [["removed c.md"], ["renamed a.md -> c.md"], ["added a.md = new"], ["added bad.pdf"]])
    }

    @MainActor
    func testAnOlderCopyPutBackIsNewerThanWhatTheJournalHas() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "A")
        let first = f.clock.nowMs() - 60_000
        try await f.save("a.md", "B")
        _ = await f.take()
        let second = f.clock.nowMs() - 300_000
        for (text, ms) in [("A", first), ("B", second)] {
            let held = try XCTUnwrap(f.transport.recordedUploads().last?.events.last).eventMs
            // A list saved by an earlier version has no time for the last change.
            if text == "A", try String(contentsOf: f.engine.store.fileURL, encoding: .utf8).contains("lastNoteMs") {
                try f.reopen { $0.replacingOccurrences(of: "\"lastNoteMs\":[0-9]+,", with: "", options: .regularExpression) }
            }
            try await f.save("a.md", text, atMs: ms)
            let sent = await f.take()
            XCTAssertEqual(sent, ["edited a.md = \(text)"])
            let upload = try XCTUnwrap(f.transport.recordedUploads().last)
            XCTAssertGreaterThan(upload.events[0].eventMs, held)
            XCTAssertEqual(f.clock.stamp(at: upload.events[0].eventMs).window(), upload.window)
        }

        // Moved out and back with its own time, before its removal has gone.
        let aside = f.dir.deletingLastPathComponent().appendingPathComponent("aside.md")
        try FileManager.default.moveItem(at: f.dir.appendingPathComponent("a.md"), to: aside)
        await f.look()
        try FileManager.default.moveItem(at: aside, to: f.dir.appendingPathComponent("a.md"))
        await f.look()
        let back = await f.take()
        XCTAssertEqual(back, ["removed a.md", "added a.md = B"])
    }

    @MainActor
    func testARestoredCopyWithAnOlderFileTimeGoesAfterTheEditItUndoes() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "A")
        let saved = f.clock.nowMs()
        f.nextWindow()
        try await f.save("a.md", "B")
        f.nextWindow()
        try await f.save("a.md", "A", atMs: saved)
        let sent = await f.take()
        XCTAssertEqual(sent, ["edited a.md = B", "edited a.md = A"])
        let times = f.transport.recordedUploads().suffix(2).map { $0.events[0].eventMs }
        XCTAssertLessThan(times[0], times[1])
    }

    @MainActor
    func testANoteDeletedAndPutBackEndsInTheJournal() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "A")
        try f.delete("a.md")
        await f.look()
        f.nextWindow()
        try await f.save("a.md", "A")
        let sent = await f.take()
        XCTAssertEqual(sent, ["removed a.md", "added a.md = A"])

        // The reply to a removal says nothing about a new file at that name.
        try f.delete("a.md")
        await f.look()
        f.nextWindow()
        try await f.save("a.md", "never sent")
        let removal = await f.drain()
        XCTAssertEqual(removal, [["removed a.md"]])
        try f.delete("a.md")
        await f.look()
        let nothing = await f.take()
        XCTAssertEqual(nothing, [])
    }

    @MainActor
    func testAWaitingEditWithoutItsTextGivesWayToANewerOne() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        /// An earlier version queued an edit it couldn't read.
        func leaveWithoutItsText() throws {
            try f.reopenAsLeft { folder in
                folder.pending[0].contentHash = nil
                folder.pending[0].notePayload = nil
                folder.files["a.md"]?.contentHash = nil
            }
        }
        try await f.save("a.md", "two")
        try leaveWithoutItsText()
        f.nextWindow()
        try await f.save("a.md", "three")
        let sent = await f.take()
        XCTAssertEqual(sent, ["edited a.md = three"])

        // Without a newer one, it is held until the next look reads it.
        try await f.save("a.md", "four")
        try leaveWithoutItsText()
        let held = await f.take()
        XCTAssertEqual(held, [])
        await f.look()
        let read = await f.take()
        XCTAssertEqual(read, ["edited a.md = four"])
    }

    @MainActor
    func testAnEditAnEarlierVersionTriedWithoutItsTextIsUndoneInTheJournal() async throws {
        for isRenamed in [false, true] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            let name = isRenamed ? "b.md" : "a.md"
            if isRenamed { try f.rename("a.md", name) }
            try await f.save(name, "two")
            // It was sent and no answer came back, so the journal may have it.
            try f.reopenAsLeft { folder in
                folder.pending[0].contentHash = nil
                folder.pending[0].notePayload = nil
                folder.pending[0].tries = 1
                folder.files[name]?.contentHash = nil
            }
            try await f.save(name, "one")
            let sent = await f.take()
            XCTAssertEqual(sent, (isRenamed ? ["renamed a.md -> b.md"] : []) + ["edited \(name) = one"])
        }
    }

    @MainActor
    func testAnEditAnEarlierVersionLeftWithoutItsTextSurvivesANewPairing() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("a.md", "two")
        let savedMs = try XCTUnwrap(f.engine.folder(id: f.id)?.files["a.md"]?.mtimeMs)
        f.engine.restartFirstSetup()
        try f.reopenAsLeft { folder in
            folder.pending[0].contentHash = nil
            folder.pending[0].notePayload = nil
            folder.files["a.md"]?.contentHash = nil
        }
        // Its folder is confirmed another day, from that day on.
        f.clock.advance(ms: 2 * 86_400_000)
        let confirmed = await f.engine.confirmFolder(folderID: f.id, range: .fromToday)
        XCTAssertTrue(confirmed)
        await f.look()
        let sent = await f.take()
        XCTAssertEqual(sent, ["added a.md = two"])
        XCTAssertEqual(f.transport.recordedUploads().last?.events.last?.eventMs, savedMs)
    }

    @MainActor
    func testAChatAnEarlierVersionCouldNotReadGoesAsAChat() async throws {
        let chat = "User: when is high tide?\nAssistant: at four.\n"
        for (isRenamed, hasHash) in [(false, false), (true, false), (false, true), (true, true)] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try await f.save("was.txt", "a note")
            _ = await f.take()
            f.transport.capability = nil
            try f.reopen()
            if isRenamed { try f.rename("was.txt", "talk.txt") }
            try await f.save("talk.txt", chat)
            XCTAssertEqual(f.engine.folder(id: f.id)?.pending.map(\.verb), [isRenamed ? FolderActivityVerb.renamed : .added])
            // It was queued as a note, with nothing or only its hash to say what it held.
            try f.reopenAsLeft { folder in
                folder.pending[0].notePayload = nil
                guard !hasHash else { return }
                folder.pending[0].contentHash = nil
                folder.files["talk.txt"]?.contentHash = nil
            }
            f.transport.capability = true
            f.transport.supported = Self.takesTextChats
            await f.engine.refreshJournalMetadata()
            await f.look()
            let sent = await f.takeWithKinds()
            XCTAssertEqual(sent, [isRenamed ? "note details renamed was.txt -> talk.txt" : "transcript added talk.txt"])
            await f.finishTheHour()
            let later = await f.takeWithKinds()
            XCTAssertEqual(later, isRenamed ? ["transcript revised talk.txt"] : [])
        }
    }

    @MainActor
    func testAChatEditUndoneBeforeItGoesIsNotSent() async throws {
        let chat = "User: when is high tide?\nAssistant: at four.\n"
        for isUndoneOffline in [false, true] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            f.transport.supported = Self.takesTextChats
            await f.engine.refreshJournalMetadata()
            try await f.save("talk.txt", chat)
            let known = await f.takeWithKinds()
            XCTAssertEqual(known, ["transcript added talk.txt"])

            f.engine.pause(folderID: f.id)
            f.transport.capability = nil
            try f.reopen()
            try await f.save("talk.txt", chat + "User: thank you.\n")
            XCTAssertEqual(f.engine.folder(id: f.id)?.pending.map(\.kind), [.note])
            if isUndoneOffline { try await f.save("talk.txt", chat) }
            f.transport.capability = true
            await f.engine.refreshJournalMetadata()
            if !isUndoneOffline {
                XCTAssertEqual(f.engine.folder(id: f.id)?.pending.map(\.kind), [.transcript])
                try await f.save("talk.txt", chat)
            }
            XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
            await f.engine.resume(folderID: f.id)
            await f.finishTheHour()
            let sent = await f.take()
            XCTAssertEqual(sent, [])
        }
    }

    @MainActor
    func testAChatMadePlainTextAndBackEndsAsItWas() async throws {
        let chat = "User: when is high tide?\nAssistant: at four.\n"
        for isOffline in [true, false] {
            for isRenamed in [false, true] {
                for wasTried in [false, true] {
                    let f = try await NoteFolder(in: self.makeTempDir(), "one")
                    f.transport.supported = Self.takesTextChats
                    await f.engine.refreshJournalMetadata()
                    try await f.save("talk.txt", chat)
                    let known = await f.takeWithKinds()
                    XCTAssertEqual(known, ["transcript added talk.txt"])

                    // Without the journal's list, the chat put back waits as a note beside the text.
                    if isOffline {
                        f.transport.capability = nil
                        try f.reopen()
                    } else {
                        f.engine.pause(folderID: f.id)
                    }
                    let name = isRenamed ? "kept.txt" : "talk.txt"
                    if isRenamed { try f.rename("talk.txt", name) }
                    try await f.save(name, "at four")
                    if wasTried { f.engine.store.ledger.folders[0].pending[0].tries = 1 }
                    f.nextWindow()
                    try await f.save(name, chat)
                    if isOffline {
                        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.map(\.kind), [.note, .note])
                        f.transport.capability = true
                        await f.engine.refreshJournalMetadata()
                    } else {
                        await f.engine.resume(folderID: f.id)
                    }

                    await f.finishTheHour()
                    let sent = await f.take()
                    var expected: [String] = isRenamed ? ["renamed talk.txt -> kept.txt"] : []
                    if wasTried {
                        let text = isRenamed ? "renamed talk.txt -> kept.txt" : "added talk.txt"
                        let putBack = isOffline ? "added \(name) = \(chat)" : "revised \(name)"
                        expected = ["\(text) = at four", putBack]
                    }
                    XCTAssertEqual(sent, expected, "offline \(isOffline), renamed \(isRenamed), tried \(wasTried)")
                    XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
                }
            }
        }
    }

    @MainActor
    func testAFileThatCantBeReadIsLeftForTheNextLook() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        let files = f.engine.folder(id: f.id)?.files
        f.fs.unreadable = ["a.md", "b.md", "c.pdf"]
        try f.write("b.md", "new")
        try f.write("c.pdf", "%PDF-1.4")
        try await f.save("a.md", "two")
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
        XCTAssertEqual(f.engine.folder(id: f.id)?.files, files)
        XCTAssertEqual(f.engine.folder(id: f.id)?.cantRead, 3)

        f.fs.unreadable = []
        await f.look()
        XCTAssertEqual(f.engine.folder(id: f.id)?.cantRead, 0)
        let sent = await f.take()
        XCTAssertEqual(sent.sorted(), ["added b.md = new", "added c.pdf", "edited a.md = two"])

        // The same when a folder is set up.
        f.engine.restartFirstSetup()
        f.fs.unreadable = ["b.md", "c.pdf"]
        _ = await f.engine.confirmFolder(folderID: f.id, range: .everything)
        XCTAssertEqual(f.engine.folder(id: f.id)?.files.keys.sorted(), ["a.md"])
        XCTAssertEqual(f.engine.folder(id: f.id)?.cantRead, 2)
        f.fs.unreadable = []
        await f.look()
        let later = await f.take()
        XCTAssertEqual(later.sorted(), ["added a.md = two", "added b.md = new", "added c.pdf"])
    }

    @MainActor
    func testTextAChangeHoldsGoesWhenOnlyICloudHasItsFile() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("a.md", "two")
        f.fs.markPlaceholders(["a.md"])
        try await f.save("b.md", "beside")
        let sent = await f.take()
        XCTAssertEqual(sent, ["edited a.md = two", "added b.md = beside"])
    }

    @MainActor
    func testWaitingChangesNeverShareAnID() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        let saved = f.clock.nowMs()
        try await f.save("a.pdf", "%PDF-1.4 v1")
        try f.rename("a.pdf", "b.pdf")
        await f.look()
        // A copy put back at the old name with the same file time.
        try await f.save("a.pdf", "%PDF-1.4 v1", atMs: saved)
        let ids = try XCTUnwrap(f.engine.folder(id: f.id)).pending.map(\.id)
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids).count, 2)
    }

    @MainActor
    func testANoteThatWasADocumentForAWhileHoldsNothing() async throws {
        // Sent before, and a document until that is undone.
        let short = NoteFolder.longNote(headings: 1), long = NoteFolder.longNote(headings: 2)
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("a.md", short)
        _ = await f.take()
        try await f.save("a.md", long)
        XCTAssertEqual(f.engine.folder(id: f.id)?.files["a.md"]?.kind, .document)
        let inItsHour = await f.take()
        XCTAssertEqual(inItsHour, [])
        try await f.save("a.md", short)
        await f.finishTheHour()
        try await f.save("other.md", "other")
        let undone = await f.take()
        XCTAssertEqual(undone, ["added other.md = other"])
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)

        // Never sent, and cut short in a later window.
        try await f.save("draft.md", long)
        try await f.save("beside.md", "beside")
        f.nextWindow()
        try await f.save("draft.md", "short")
        let cut = await f.take()
        XCTAssertEqual(cut, ["added draft.md = short", "added beside.md = beside"])
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)

        // Once the journal has it as a document, or may have, going back to the note is news.
        try await f.save("a.md", long)
        await f.finishTheHour()
        let revised = await f.take()
        XCTAssertEqual(revised, ["revised a.md"])
        try await f.save("a.md", short)
        let back = await f.take()
        XCTAssertEqual(back, ["added a.md = \(short)"])
        try await f.save("a.md", long)
        await f.finishTheHour()
        f.nextWindow()
        f.transport.nextOutcomes = [.hold]
        let tried = await f.drain()
        XCTAssertEqual(tried, [["revised a.md"]])
        try await f.save("a.md", short)
        let again = await f.take()
        XCTAssertEqual(again, ["edited a.md = \(short)"])

        // An earlier version left the document's change and its wait behind. Once the wait had run
        // out, it marked the change as the note the file was by then.
        for (name, kind) in [("c.md", FolderFileKind.document), ("d.md", .note)] {
            try await f.save(name, long)
            try await f.save("beside.md", "beside \(name)")
            var left = try XCTUnwrap(f.engine.folder(id: f.id)).pending
            for index in left.indices where left[index].relPath == name { left[index].kind = kind }
            f.nextWindow()
            try await f.save(name, "short")
            let note = try XCTUnwrap(f.engine.folder(id: f.id)).pending.filter { $0.relPath == name }
            let nowMs = f.clock.nowMs()
            try f.reopenAsLeft { folder in
                folder.pending = note + left
                folder.files[name]?.pendingRevisionSaveMs = nowMs
            }
            XCTAssertNil(f.engine.folder(id: f.id)?.files[name]?.pendingRevisionSaveMs)
            let freed = await f.take()
            XCTAssertEqual(freed, ["added \(name) = short", "edited beside.md = beside \(name)"])
        }
    }

    @MainActor
    func testANoteThatBecameADocumentAndBackEndsInTheJournal() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("a.md", NoteFolder.longNote(headings: 2))
        await f.finishTheHour()
        let became = await f.take()
        XCTAssertEqual(became, ["revised a.md"])
        try await f.save("a.md", "one")
        let back = await f.take()
        XCTAssertEqual(back, ["added a.md = one"])
    }

    @MainActor
    func testADocumentGoesAfterTheNoteItWas() async throws {
        // In one window, in a later one, and under a new name.
        for how in ["together", "later", "renamed"] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try await f.save("a.md", "two")
            if how == "later" { f.nextWindow() }
            try await f.save("a.md", NoteFolder.longNote(headings: 2))
            if how == "renamed" {
                try f.rename("a.md", "b.md")
                await f.look()
            }
            await f.finishTheHour()
            let sent = await f.take()
            XCTAssertEqual(
                sent,
                how == "renamed" ? ["renamed a.md -> b.md = two", "revised b.md"] : ["edited a.md = two", "revised a.md"],
                how
            )
        }
    }

    @MainActor
    func testTextThatGoesWithARenameIsANotesWhateverTheFileWas() async throws {
        let long = NoteFolder.longNote(headings: 2)
        for next in ["a document again", "renamed again"] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try await f.save("a.md", long)
            try f.rename("a.md", "b.md")
            try await f.save("b.md", "two")
            if next == "renamed again" {
                try f.rename("b.md", "c.md")
                await f.look()
            } else {
                try await f.save("b.md", long)
                await f.finishTheHour()
            }
            let sent = await f.take()
            XCTAssertEqual(
                sent,
                next == "renamed again" ? ["renamed a.md -> c.md = two"] : ["renamed a.md -> b.md = two", "revised b.md"],
                next
            )
        }
    }

    @MainActor
    func testANoteDeletedWhileItIsADocumentLeavesTheJournal() async throws {
        for newOneStays in [true, false] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try f.rename("a.md", "b.md")
            await f.look()
            try await f.save("b.md", NoteFolder.longNote(headings: 2))
            try f.delete("b.md")
            try await f.save("a.md", "new")
            if !newOneStays {
                try f.delete("a.md")
                await f.look()
            }
            let sent = await f.take()
            XCTAssertEqual(sent, ["removed a.md"] + (newOneStays ? ["added a.md = new"] : []))
        }
    }

    @MainActor
    func testANotePutBackWithItsOldTimeIsANewChange() async throws {
        for (gone, backOn) in [
            ("removed", false), ("removed", true), ("renamed", false), ("renamed", true), ("a document", false),
        ] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            if gone == "a document" {
                try await f.save("a.md", NoteFolder.longNote(headings: 2))
                await f.finishTheHour()
                _ = await f.take()
            }
            let first = try XCTUnwrap(f.engine.folder(id: f.id)?.files["a.md"]?.mtimeMs)
            if gone == "renamed" {
                try f.rename("a.md", "b.md")
                try await f.save("b.md", "one and two")
            } else {
                try f.delete("a.md")
                await f.look()
            }
            let left = await f.take()
            XCTAssertEqual(left.count, 1)
            if backOn {
                f.engine.turnOff(folderID: f.id)
                f.engine.turnOn(folderID: f.id)
            }
            try f.reopen()
            try f.write("a.md", "one", atMs: first)
            let now = f.clock.nowMs()
            if backOn { _ = await f.engine.confirmFolder(folderID: f.id, range: .everything) }
            await f.look()
            let sent = await f.take()
            XCTAssertEqual(sent, ["added a.md = one"], "\(gone), back on \(backOn)")
            let time = try XCTUnwrap(f.transport.recordedUploads().last?.events.last).eventMs
            XCTAssertGreaterThanOrEqual(time, now, "\(gone), back on \(backOn)")
            let saved = try String(contentsOf: f.engine.store.fileURL, encoding: .utf8)
            XCTAssertFalse(saved.contains("\"leftNames\":{\"a.md\""), "something is there again")
        }

        // Another journal has had none of it.
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        let first = try XCTUnwrap(f.engine.folder(id: f.id)?.files["a.md"]?.mtimeMs)
        try f.delete("a.md")
        await f.look()
        _ = await f.take()
        f.engine.restartFirstSetup()
        try f.write("a.md", "one", atMs: first)
        _ = await f.engine.confirmFolder(folderID: f.id, range: .everything)
        _ = await f.take()
        XCTAssertEqual(f.transport.recordedUploads().last?.events.map(\.eventMs), [first])
    }

    @MainActor
    func testAFolderRemembersTheNewestNamesLeft() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        var record = try XCTUnwrap(f.engine.folder(id: f.id))
        var removal = try XCTUnwrap(f.transport.recordedUploads().first?.events.first)
        removal.verb = .removed
        record.rememberLeftNames((0...FolderConstants.maxLeftNames).map { n in
            removal.relPath = "\(n).md"
            removal.eventMs = Int64(n)
            return removal
        }, noteExtensions: ["md"])
        XCTAssertEqual(record.leftNames?.count, FolderConstants.maxLeftNames)
        XCTAssertNil(record.leftNames?["0.md"])
        let saved = try JSONDecoder().decode(FolderRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(saved.leftNames, record.leftNames)
    }

    @MainActor
    func testANewNoteGoesAfterTheRemovalOfADocumentWithItsName() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("a.md", NoteFolder.longNote(headings: 2))
        await f.finishTheHour()
        _ = await f.take()
        try f.delete("a.md")
        await f.look()
        f.nextWindow()
        try await f.save("a.md", "new")
        let sent = await f.take()
        XCTAssertEqual(sent, ["removed a.md", "added a.md = new"])
    }

    @MainActor
    func testAWaitingFileThatCanOnlyGoAsDetailsHoldsNothing() async throws {
        for (wasSent, takesOther) in [(false, true), (true, true), (false, false)] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            f.engine.store.ledger.folders[0].kinds.other = takesOther
            try await f.save("essay.md", NoteFolder.longNote(headings: 2))
            if wasSent {
                _ = await f.take()
                try await f.save("essay.md", NoteFolder.longNote(headings: 2) + "more\n")
                await f.finishTheHour()
                XCTAssertEqual(f.engine.folder(id: f.id)?.pending.first?.isRevision, true)
            }
            // It is part of the first import, which has to finish.
            f.engine.store.ledger.folders[0].pending[0].backfill = true
            f.engine.store.ledger.folders[0].backfillTotal = 1
            try await f.save("beside.md", "beside")
            f.nextWindow()
            try f.write("essay.md", NoteFolder.notText)
            await f.look()
            let sent = await f.take()
            XCTAssertEqual(sent, (takesOther ? ["edited essay.md"] : []) + ["added beside.md = beside"])
            XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
            XCTAssertEqual(f.engine.folder(id: f.id)?.backfillTotal, 0)

            // The same bytes are news when they come back, unless the journal has them.
            try await f.save("essay.md", NoteFolder.longNote(headings: 2))
            await f.finishTheHour()
            let back = await f.take()
            XCTAssertEqual(back, wasSent ? [] : [takesOther ? "revised essay.md" : "added essay.md"])
        }
    }

    @MainActor
    func testALongNoteCutShortAndUndoneStillGoesWhenNotesAreOff() async throws {
        for wasSent in [false, true] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            f.engine.store.ledger.folders[0].kinds.notes = false
            f.engine.store.ledger.folders[0].kinds.other = false
            var essay = NoteFolder.longNote(headings: 2)
            var savedMs = f.clock.nowMs()
            try await f.save("essay.md", essay)
            if wasSent {
                _ = await f.take()
                essay += "more\n"
                savedMs = f.clock.nowMs()
                try await f.save("essay.md", essay)
                await f.finishTheHour()
            }
            try await f.save("essay.md", "short")
            XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
            // The undo gives it its old time back too.
            try await f.save("essay.md", essay, atMs: savedMs)
            await f.finishTheHour()
            let sent = await f.take()
            XCTAssertEqual(sent, [wasSent ? "revised essay.md" : "added essay.md"])
        }
    }

    @MainActor
    func testAWaitAnEarlierVersionLeftOnAFileThatGoesAsDetailsHoldsNothing() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("essay.md", NoteFolder.longNote(headings: 2))
        _ = await f.take()
        try f.write("essay.md", NoteFolder.notText)
        await f.look()
        let details = await f.take()
        XCTAssertEqual(details, ["edited essay.md"])
        XCTAssertEqual(f.engine.folder(id: f.id)?.files["essay.md"]?.delivery, .metadataOnly)
        let savedMs = f.clock.nowMs()
        try f.reopenAsLeft { folder in
            folder.files["essay.md"]?.pendingRevisionSaveMs = savedMs
            folder.files["essay.md"]?.pendingRevisionHash = folderSHA256Hex(Data("gone".utf8))
        }
        await f.finishTheHour()
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
        try await f.save("beside.md", "beside")
        let sent = await f.take()
        XCTAssertEqual(sent, ["added beside.md = beside"])
    }

    @MainActor
    func testAPictureEditedBeforeItGoesIsSentAsItIsNow() async throws {
        for how in ["edited", "replaced", "left by an earlier version"] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try await f.save("photo.png", "first")
            let first = try XCTUnwrap(f.engine.folder(id: f.id)).pending
            try await f.save("beside.md", "beside")
            if how == "replaced" { try f.delete("photo.png") }
            try await f.save("photo.png", "second, cropped")
            if how == "left by an earlier version" {
                try f.reopenAsLeft { folder in
                    folder.pending.removeAll { $0.relPath == "photo.png" }
                    folder.pending += first
                }
                // One try fails before the app checks what the file has now.
                let stuck = await f.take()
                XCTAssertEqual(stuck, [])
                let freed = await f.take()
                XCTAssertEqual(freed, ["added beside.md = beside"])
                await f.look()
            }
            let sent = await f.take()
            XCTAssertTrue(sent.contains("added photo.png"), how)
            XCTAssertTrue(f.transport.payloads.contains(Data("second, cropped".utf8)), how)
            XCTAssertFalse(f.transport.payloads.contains(Data("first".utf8)), how)
            XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0, how)

            // Once sent, a later edit to it isn't.
            try await f.save("photo.png", "third")
            let later = await f.take()
            XCTAssertEqual(later, [], how)
        }
    }

    @MainActor
    func testADocumentAnEarlierVersionRenamedAndEditedAtOnceStillGoes() async throws {
        for now in [NoteFolder.longNote(headings: 2) + "more\n", "short"] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try await f.save("draft.md", NoteFolder.longNote(headings: 2))
            try await f.save("beside.md", "beside")
            try f.rename("draft.md", "final.md")
            await f.look()
            try f.write("final.md", now)
            let savedMs = f.clock.nowMs()
            // It kept the first bytes' hash with the new size and time.
            try f.reopenAsLeft { folder in
                folder.files["final.md"]?.sizeBytes = UInt64(now.utf8.count)
                folder.files["final.md"]?.mtimeMs = savedMs
            }
            await f.look()
            let stuck = await f.take()
            XCTAssertEqual(stuck, [])
            let freed = await f.take()
            XCTAssertEqual(freed, ["added beside.md = beside"])
            await f.look()
            let sent = await f.take()
            XCTAssertEqual(sent, [now == "short" ? "added final.md = short" : "added final.md"])
            XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
        }
    }

    @MainActor
    func testChangesAnEarlierVersionLeftAtADocumentsOldNamesHoldNothing() async throws {
        // Renamed twice before the first rename went.
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("a.md", NoteFolder.longNote(headings: 2))
        await f.finishTheHour()
        _ = await f.take()
        try f.rename("a.md", "b.md")
        await f.look()
        let left = try XCTUnwrap(f.engine.folder(id: f.id)?.pending.first)
        try f.rename("b.md", "c.md")
        await f.look()
        var second = try XCTUnwrap(f.engine.folder(id: f.id)?.pending.last)
        second.previousPath = "b.md"
        try f.reopenAsLeft { $0.pending = [left, second] }
        await f.look()
        let sent = await f.take()
        XCTAssertEqual(sent, ["renamed b.md -> c.md"])
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)

        // Its newest bytes were waiting at the old name when the rename went.
        try await f.save("c.md", NoteFolder.longNote(headings: 2) + "more\n")
        await f.finishTheHour()
        let revised = try XCTUnwrap(f.engine.folder(id: f.id)).pending
        try f.rename("c.md", "d.md")
        await f.look()
        try f.reopenAsLeft { folder in
            folder.pending = revised
            let newest = folder.files["d.md"]?.contentHash
            folder.files["d.md"]?.lastSentHash = newest
        }
        await f.look()
        let moved = await f.take()
        XCTAssertEqual(moved, ["revised d.md"])
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
    }

    @MainActor
    func testANewNoteGoesAfterTheRemovalOfAnyFileWithItsName() async throws {
        for isOlderCopy in [false, true] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try f.write("b.md", NoteFolder.notText)
            await f.look()
            let details = await f.take()
            XCTAssertEqual(details, ["added b.md"])
            let savedMs = f.clock.nowMs()
            try f.delete("b.md")
            await f.look()
            f.nextWindow()
            try await f.save("b.md", "new", atMs: isOlderCopy ? savedMs : nil)
            let sent = await f.take()
            XCTAssertEqual(sent, ["removed b.md", "added b.md = new"])
        }
    }

    @MainActor
    func testARenamedDocumentCutDownToANoteGoesAfterItsRename() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("draft.md", NoteFolder.longNote(headings: 2))
        _ = await f.take()
        try f.rename("draft.md", "final.md")
        await f.look()
        f.nextWindow()
        try await f.save("final.md", "short")
        f.nextWindow()
        // Only the first upload goes before the note is deleted.
        let next = await f.engine.nextDelivery()
        let first = try XCTUnwrap(next)
        XCTAssertEqual(first.events.map(NoteFolder.line), ["renamed draft.md -> final.md"])
        f.engine.recordOutcome(delivery: first, outcome: .delivered)
        try f.delete("final.md")
        await f.look()
        let sent = await f.take()
        XCTAssertEqual(sent, ["removed final.md"])
    }

    @MainActor
    func testOnlyNamesANoteCanHaveAreRemembered() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("report.pdf", "%PDF-1.4")
        try await f.save("b.TXT", "two")
        _ = await f.take()
        for name in ["a.md", "b.TXT", "report.pdf"] { try f.delete(name) }
        await f.look()
        _ = await f.take()
        let saved = try String(contentsOf: f.engine.store.fileURL, encoding: .utf8)
        XCTAssertNotNil(saved.range(of: #""leftNames":\{"a.md":[0-9]+,"b.TXT":[0-9]+\}"#, options: .regularExpression))
    }

    @MainActor
    func testANoteAnEarlierVersionPutBackGoesAfterItsRemoval() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        let savedMs = f.clock.nowMs()
        try f.delete("a.md")
        f.nextWindow()
        await f.look()
        try await f.save("a.md", "older copy", atMs: savedMs)
        f.nextWindow()
        try await f.save("a.md", "edited since")
        // It gave the note its own old time.
        let stamp = f.clock.stamp(at: savedMs)
        try f.reopenAsLeft { folder in
            let at = try XCTUnwrap(folder.pending.firstIndex { $0.notePayload == "older copy" })
            folder.pending[at].eventMs = savedMs
            folder.pending[at].window = stamp.window()
            folder.pending[at].windowEndMs = stamp.windowEndMs()
        }
        let sent = await f.take()
        XCTAssertEqual(sent, ["removed a.md", "added a.md = older copy", "added a.md = edited since"])
    }

    @MainActor
    func testADocumentAnEarlierVersionSentCanBeCutBackToTheNoteItWas() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("a.md", NoteFolder.longNote(headings: 2))
        await f.finishTheHour()
        let sent = await f.take()
        XCTAssertEqual(sent, ["revised a.md"])
        try f.reopenAsLeft { $0.files["a.md"]?.lastNoteText = "one" }
        try await f.save("a.md", "one")
        let back = await f.take()
        XCTAssertEqual(back, ["added a.md = one"])
    }

    @MainActor
    func testAFileReplacedUnderItsNameStillHasItsWaitingChange() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("a.md", "two")
        try await f.save("report.pdf", "%PDF-1.4")
        f.nextWindow()
        for (name, text) in [("a.md", "three"), ("report.pdf", "%PDF-1.7")] {
            try f.delete(name)
            try f.write(name, text)
        }
        await f.look()
        let sent = await f.take()
        XCTAssertEqual(sent, ["edited a.md = two", "added report.pdf", "edited a.md = three"])
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
    }

    @MainActor
    func testTextAnEarlierVersionLeftWaitingGoesWithItsNote() async throws {
        for renameHasGone in [false, true] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try await f.save("a.md", "two")
            let edit = try XCTUnwrap(f.engine.folder(id: f.id)?.pending.first)
            try f.rename("a.md", "b.md")
            await f.look()
            // It left the edit at the old name and queued a plain rename.
            var rename = try XCTUnwrap(f.engine.folder(id: f.id)?.pending.last)
            rename.delivery = .metadataOnly
            rename.notePayload = nil
            f.engine.store.ledger.folders[0].pending = renameHasGone ? [edit] : [edit, rename]
            if renameHasGone { f.engine.store.ledger.folders[0].files["b.md"]?.lastSentHash = edit.contentHash }
            f.engine.store.save()
            try f.reopen()

            f.nextWindow()
            await f.look()
            let sent = await f.take()
            XCTAssertEqual(sent, (renameHasGone ? [] : ["renamed a.md -> b.md"]) + ["edited b.md = two"])
            XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
        }
    }

    @MainActor
    func testARenameAnEarlierVersionLeftBehindHoldsNothing() async throws {
        for renamedBack in [true, false] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try f.rename("a.md", "b.md")
            await f.look()
            let left = try XCTUnwrap(f.engine.folder(id: f.id)?.pending.first)
            let name = renamedBack ? "a.md" : "c.md"
            try f.rename("b.md", name)
            await f.look()
            // It queued each rename by itself, so the first stayed at a name with no file.
            var second = left
            second.relPath = name
            second.previousPath = "b.md"
            second.eventMs = f.clock.nowMs()
            second.observedMs = second.eventMs
            second.id = folderEventID(folderID: f.id, relPath: name, verb: .renamed, eventMs: second.eventMs)
            f.engine.store.ledger.folders[0].pending = [left, second]
            f.engine.store.save()
            try f.reopen()
            XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 2)

            f.nextWindow()
            try await f.save("a.md", "two")
            let sent = await f.take()
            XCTAssertEqual(sent, renamedBack
                ? ["renamed b.md -> a.md", "edited a.md = two"]
                : ["added a.md = two", "renamed b.md -> c.md"])
            try f.delete("a.md")
            await f.look()
            let removed = await f.take()
            XCTAssertEqual(removed, ["removed a.md"])
            XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
        }
    }

    @MainActor
    func testAChangeSentWithoutAnAnswerIsFollowedNotRewritten() async throws {
        // An undone edit: the journal may have it, so the text goes again.
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("a.md", "two")
        var later = f.clock.nowMs() + 1_000
        f.nextWindow()
        f.transport.nextOutcomes = [.hold]
        let edited = await f.drain()
        XCTAssertEqual(edited, [["edited a.md = two"]])
        try await f.save("a.md", "one", atMs: later)
        let undone = await f.take()
        XCTAssertEqual(undone, ["edited a.md = one"])

        // A rename with its text: a later edit gets its own line.
        try f.rename("a.md", "b.md")
        try await f.save("b.md", "two")
        try await f.save("a.md", "new")
        later = f.clock.nowMs() + 1_000
        f.nextWindow()
        f.transport.nextOutcomes = [.hold]
        let renamed = await f.drain()
        XCTAssertEqual(renamed, [["renamed a.md -> b.md = two", "added a.md = new"]])
        try await f.save("b.md", "three", atMs: later)
        let sent = await f.take()
        XCTAssertEqual(sent, ["renamed a.md -> b.md = two", "added a.md = new", "edited b.md = three"])
    }

    @MainActor
    func testAnUnansweredChangeIsUndoneAfterARenameOrAnotherEdit() async throws {
        // The journal may have "two", so what replaces it has to go even when it undoes it.
        for isRenamed in [true, false] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try await f.save("a.md", "two")
            let later = f.clock.nowMs() + 1_000
            f.nextWindow()
            f.transport.nextOutcomes = [.hold]
            let unanswered = await f.drain()
            XCTAssertEqual(unanswered, [["edited a.md = two"]])
            if isRenamed {
                try f.rename("a.md", "b.md")
                await f.look()
                try await f.save("b.md", "one")
            } else {
                try await f.save("a.md", "three", atMs: later)
                try await f.save("a.md", "one", atMs: later + 1_000)
            }
            let sent = await f.take()
            XCTAssertEqual(sent.last, "edited \(isRenamed ? "b.md" : "a.md") = one")
        }
    }

    @MainActor
    func testImportProgressFinishesWhenAWaitingEditIsUndone() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("a.md", "two")
        f.engine.store.ledger.folders[0].pending[0].backfill = true
        f.engine.store.ledger.folders[0].backfillTotal = 1
        try await f.save("a.md", "one")
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
        XCTAssertEqual(f.engine.folder(id: f.id)?.backfillTotal, 0)
    }

    @MainActor
    func testImportProgressFinishesWhenAWaitingNoteIsRenamed() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try f.write("old.md", "old", atMs: f.clock.nowMs() - 86_400_000)
        // Paused, so nothing goes before the note is renamed.
        f.engine.pause(folderID: f.id)
        f.engine.restartFirstSetup()
        _ = await f.engine.confirmFolder(folderID: f.id, range: .everything)
        XCTAssertEqual(f.engine.folder(id: f.id)?.backfillTotal, 2)
        try f.rename("old.md", "new.md")
        await f.look()
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.filter(\.backfill).count, 2)
        await f.engine.resume(folderID: f.id)
        let sent = await f.take()
        XCTAssertEqual(Set(sent), ["added a.md = one", "added new.md = old"])
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
        XCTAssertEqual(f.engine.folder(id: f.id)?.backfillTotal, 0)
    }

    @MainActor
    func testANewerNoteAnEarlierVersionSentFirstSurvivesTheOldOnesRemoval() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try f.rename("a.md", "b.md")
        await f.look()
        f.nextWindow()
        try await f.save("a.md", "new")
        f.engine.store.ledger.folders[0].pending.removeAll { $0.verb != .renamed }
        f.engine.store.ledger.folders[0].files["a.md"]?.deliveredToJournal = true
        try f.delete("b.md")
        await f.look()
        let sent = await f.take()
        XCTAssertEqual(sent, [])
    }

    @MainActor
    func testANewJournalGetsANoteWhoseRenameWasWaiting() async throws {
        for sentDuringSetup in [false, true] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try f.rename("a.md", "b.md")
            await f.look()
            f.engine.restartFirstSetup()
            if sentDuringSetup {
                let renamed = await f.take()
                XCTAssertEqual(renamed, ["renamed a.md -> b.md"])
            }
            _ = await f.engine.confirmFolder(folderID: f.id, range: .everything)
            let sent = await f.take()
            XCTAssertEqual(sent, ["added b.md = one"])
        }
    }

    @MainActor
    func testAChangeMadeWhileAnUploadIsOutIsStillSent() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "A")
        // Undone before its window closed, and seen only once the edit was on its way.
        try await f.save("a.md", "B")
        let undone = f.clock.nowMs()
        f.duringTheNextUpload {
            try? f.write("a.md", "A", atMs: undone)
            await f.engine.checkNow(folderID: f.id)
        }
        let undo = await f.take()
        XCTAssertEqual(undo, ["edited a.md = B", "edited a.md = A"])

        // A new note renamed, and another deleted, while the journal is taking them.
        try await f.save("b.md", "new")
        f.duringTheNextUpload {
            try? f.rename("b.md", "c.md")
            await f.engine.checkNow(folderID: f.id)
        }
        let added = await f.take()
        let renamed = await f.take()
        XCTAssertEqual(added + renamed, ["added b.md = new", "renamed b.md -> c.md"])
        try await f.save("d.md", "new")
        f.duringTheNextUpload {
            try? f.delete("d.md")
            await f.engine.checkNow(folderID: f.id)
        }
        let sent = await f.take()
        let removed = await f.take()
        XCTAssertEqual(sent + removed, ["added d.md = new", "removed d.md"])
    }

    // MARK: - Waiting Text Goes By The Journal's List

    @MainActor
    func testWaitingTextGoesByTheJournalsListOnceItArrives() async throws {
        let chat = "User: when is high tide?\nAssistant: at four.\n"
        let longerChat = chat + "User: thank you.\n"
        let list: FolderSupportedList = {
            var rules = FolderSupportedList.default
            rules.transcriptExtensions.insert("txt")
            rules.fromJournal = true
            return rules
        }()

        /// A folder whose journal has plan.txt but can't be reached, so only the built-in list is known.
        func folder(_ kinds: FolderKinds) async throws -> NoteFolder {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            try await f.save("plan.txt", "plan")
            _ = await f.take()
            f.engine.setKinds(folderID: f.id, kinds: kinds)
            f.transport.capability = nil
            try f.reopen()
            XCTAssertEqual(f.engine.supported, .default)
            return f
        }
        func takeOnceTheListArrives(_ f: NoteFolder) async -> [String] {
            XCTAssertEqual(Set(f.engine.folder(id: f.id)?.pending.map(\.kind) ?? []), [.note])
            f.transport.capability = true
            f.transport.supported = list
            return await f.takeWithKinds()
        }

        // A chat doesn't go with transcripts off. Its name and size do when other files are on.
        for takesOther in [false, true] {
            let f = try await folder(FolderKinds(transcripts: false, other: takesOther))
            try await f.save("talk.txt", chat)
            let sent = await takeOnceTheListArrives(f)
            XCTAssertEqual(sent, takesOther ? ["transcript details added talk.txt"] : [])
            await f.look()
            let again = await f.takeWithKinds()
            XCTAssertEqual(again, [])
            guard !takesOther else { continue }
            f.engine.setKinds(folderID: f.id, kinds: .allOn)
            await f.look()
            let turnedOn = await f.takeWithKinds()
            XCTAssertEqual(turnedOn, ["transcript added talk.txt"])
        }

        // With transcripts on, each waiting version goes as one, oldest first, and none goes twice.
        let on = try await folder(.allOn)
        try await on.save("talk.txt", chat)
        on.nextWindow()
        try await on.save("talk.txt", longerChat)
        let versions = await takeOnceTheListArrives(on)
        XCTAssertEqual(versions, ["transcript added talk.txt = \(chat)", "transcript added talk.txt = \(longerChat)"])
        XCTAssertEqual(on.engine.folder(id: on.id)?.files["talk.txt"]?.kind, .transcript)
        await on.look()
        let again = await on.takeWithKinds()
        XCTAssertEqual(again, [])

        // A note is still a note.
        let note = try await folder(FolderKinds(transcripts: false, other: false))
        try await note.save("shop.txt", "milk")
        note.nextWindow()
        try await note.save("shop.txt", "milk\neggs")
        let notes = await takeOnceTheListArrives(note)
        XCTAssertEqual(notes, ["note added shop.txt = milk", "note added shop.txt = milk\neggs"])

        // Each is judged by the text it holds, whatever its file has become.
        let cases: [(waiting: String, inTheFile: String, first: [String], next: [String])] = [
            (chat, "plain", [], ["note added talk.txt = plain"]),
            ("plain", chat, ["note added talk.txt = plain"], []),
        ]
        for (waiting, inTheFile, first, next) in cases {
            let f = try await folder(FolderKinds(transcripts: false, other: false))
            try await f.save("talk.txt", waiting)
            f.nextWindow()
            try f.write("talk.txt", inTheFile)
            let sent = await takeOnceTheListArrives(f)
            XCTAssertEqual(sent, first)
            await f.look()
            let later = await f.takeWithKinds()
            XCTAssertEqual(later, next)
        }

        // A rename that carries a chat still goes.
        for isOn in [false, true] {
            let f = try await folder(FolderKinds(transcripts: isOn, other: false))
            try f.rename("plan.txt", "talk.txt")
            try await f.save("talk.txt", chat)
            XCTAssertEqual(f.engine.folder(id: f.id)?.pending.map(\.notePayload), [chat])
            let sent = await takeOnceTheListArrives(f)
            XCTAssertEqual(sent, ["note details renamed plan.txt -> talk.txt"] + (isOn ? ["transcript edited talk.txt = \(chat)"] : []))
        }

        // A journal that learns about chats can say so while one is being prepared as a note.
        let late = try await folder(.allOn)
        try await late.save("talk.txt", chat)
        late.transport.capability = true
        late.beforeTheNextUploadLeaves {
            late.transport.supported = list
            await late.engine.refreshJournalMetadata()
        }
        let stopped = await late.takeWithKinds()
        let sent = await late.takeWithKinds()
        XCTAssertEqual(stopped + sent, ["transcript added talk.txt = \(chat)"])
    }

    @MainActor
    func testAWaitingChatRenamedAfterTheListArrivesStaysAChat() async throws {
        let chat = "User: when is high tide?\nAssistant: at four.\n"
        let longerChat = chat + "User: thank you.\n"
        for staysOn in [true, false] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            f.engine.setKinds(folderID: f.id, kinds: FolderKinds(transcripts: true, other: false))
            try await f.save("was.txt", "a note")
            try await f.save("kept.txt", chat)
            _ = await f.take()
            // Found before the journal's list is here: a new chat, one in a renamed note, and a longer one.
            f.transport.capability = nil
            try f.reopen()
            try await f.save("chat.txt", chat)
            try f.rename("was.txt", "now.txt")
            try await f.save("now.txt", chat)
            try await f.save("kept.txt", longerChat)
            // An earlier version left the longer one's text at a name the file no longer has.
            try f.reopenAsLeft { folder in
                let at = try XCTUnwrap(folder.pending.firstIndex { $0.relPath == "kept.txt" })
                folder.pending[at].relPath = "old.txt"
            }
            f.transport.capability = true
            f.transport.supported?.transcriptExtensions.insert("txt")
            await f.engine.refreshJournalMetadata()
            XCTAssertEqual(f.engine.folder(id: f.id)?.pending.filter { $0.notePayload != nil }.map(\.kind), [.transcript, .transcript, .transcript])

            try f.rename("chat.txt", "talk.txt")
            try f.rename("now.txt", "end.txt")
            await f.look()
            f.engine.setKinds(folderID: f.id, kinds: FolderKinds(transcripts: staysOn, other: false))
            let sent = await f.takeWithKinds().filter { !$0.contains(" details ") }
            XCTAssertEqual(sent.sorted(), staysOn ? [
                "transcript added talk.txt = \(chat)",
                "transcript edited end.txt = \(chat)",
                "transcript edited kept.txt = \(longerChat)",
            ] : [])
        }
    }

    /// A list that takes chats kept as plain text.
    @MainActor private static let takesTextChats: FolderSupportedList = {
        var rules = FolderSupportedList.default
        rules.transcriptExtensions.insert("txt")
        rules.fromJournal = true
        return rules
    }()

    /// A chat long enough to be a document to the built-in list.
    @MainActor private static let longChat = "User: when is high tide?\nAssistant: at four.\n" + NoteFolder.longNote(headings: 2)

    @MainActor
    func testALongChatFoundBeforeTheListArrivesIsNotADocument() async throws {
        for (takesChats, takesOther) in [(true, false), (false, false), (false, true)] {
            for hourIsUp in [false, true] {
                let f = try await NoteFolder(in: self.makeTempDir(), "one")
                f.transport.supported = Self.takesTextChats
                await f.engine.refreshJournalMetadata()
                try await f.save("kept.txt", Self.longChat)
                let known = await f.takeWithKinds()
                XCTAssertEqual(known, ["transcript added kept.txt"])
                f.engine.setKinds(folderID: f.id, kinds: FolderKinds(transcripts: takesChats, other: takesOther))

                // Offline after a restart, long texts are all documents.
                f.transport.capability = nil
                try f.reopen()
                try await f.save("kept.txt", Self.longChat + "User: thank you.\n")
                f.clock.advance(ms: 40 * 60 * 1_000)
                if hourIsUp { await f.finishTheHour() }
                try await f.save("new.txt", Self.longChat)
                try await f.save("essay.txt", NoteFolder.longNote(headings: 2))
                let waiting = f.engine.folder(id: f.id)?.pending ?? []
                XCTAssertEqual(waiting.map(\.kind), [FolderFileKind](repeating: .document, count: hourIsUp ? 3 : 2))
                XCTAssertEqual(waiting.contains(where: \.isRevision), hourIsUp)

                f.transport.capability = true
                let sent = await f.takeWithKinds()
                let details = takesOther ? ["transcript details added new.txt", "transcript details edited kept.txt"] : []
                let chats = ["transcript added new.txt"] + (hourIsUp ? ["transcript revised kept.txt"] : [])
                XCTAssertEqual(sent.sorted(), ["document added essay.txt"] + (takesChats ? chats : details))

                // The hour is counted from the save, and nothing goes twice.
                f.clock.advance(ms: 15 * 60 * 1_000)
                await f.look()
                let later = await f.takeWithKinds()
                XCTAssertEqual(later, takesChats && !hourIsUp ? ["transcript revised kept.txt"] : [])
                try f.reopen()
                await f.finishTheHour()
                let again = await f.takeWithKinds()
                XCTAssertEqual(again, [])
            }
        }
    }

    @MainActor
    func testALongTextWaitsUntilItIsKnownNotToBeAChat() async throws {
        for isNewJournal in [false, true] {
            let f = try await NoteFolder(in: self.makeTempDir(), "one")
            f.transport.capability = nil
            try f.reopen()
            try await f.save("new.txt", Self.longChat)
            XCTAssertEqual(f.engine.folder(id: f.id)?.pending.map(\.kind), [.document])

            // It can't be read when the list arrives, or its folder isn't set up for this journal yet.
            if isNewJournal { f.engine.restartFirstSetup() } else { f.fs.unreadable = ["new.txt"] }
            f.transport.capability = true
            f.transport.supported = Self.takesTextChats
            let early = await f.takeWithKinds()
            XCTAssertEqual(early, [])

            if isNewJournal {
                let confirmed = await f.engine.confirmFolder(folderID: f.id, range: .fromToday)
                XCTAssertTrue(confirmed)
            }
            f.fs.unreadable = []
            try f.rename("new.txt", "talk.txt")
            await f.look()
            let sent = await f.takeWithKinds()
            XCTAssertEqual(sent.filter { $0.contains(".txt") }, ["transcript added talk.txt"])
        }

        // One dated later than now comes in when its folder is set up, and is read all the same.
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        f.engine.restartFirstSetup()
        f.transport.capability = nil
        try f.write("ahead.txt", Self.longChat, atMs: f.clock.nowMs() + 86_400_000)
        let confirmed = await f.engine.confirmFolder(folderID: f.id, range: .fromToday)
        XCTAssertTrue(confirmed)
        f.transport.capability = true
        f.transport.supported = Self.takesTextChats
        let sent = await f.takeWithKinds()
        XCTAssertEqual(sent.filter { $0.contains(".txt") }, ["transcript added ahead.txt"])
    }

    @MainActor
    func testNothingInAFolderGoesUntilTheJournalSaysWhatItTakes() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        // Asking again without an answer doesn't undo the last one.
        f.transport.supported = nil
        await f.engine.refreshJournalMetadata()
        try await f.save("a.md", "two")
        let stillGoes = await f.take()
        XCTAssertEqual(stillGoes, ["edited a.md = two"])

        // The app starts again, and the first time it asks there is no answer.
        try f.reopen()
        try await f.save("a.md", "three")
        await f.engine.refreshJournalMetadata()
        let held = await f.take()
        XCTAssertEqual(held, [])
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.map(\.tries), [0])
        f.transport.supported = .default
        let answered = await f.drain()
        XCTAssertEqual(answered, [["edited a.md = three"]])

        // Another journal has to say for itself.
        f.transport.supported = nil
        f.engine.restartFirstSetup()
        _ = await f.engine.confirmFolder(folderID: f.id, range: .everything)
        let heldAgain = await f.take()
        XCTAssertEqual(heldAgain, [])
        f.transport.supported = .default
        let toTheNewOne = await f.drain()
        XCTAssertEqual(toTheNewOne, [["added a.md = three"]])
    }

    @MainActor
    func testAFileOfAKindOnlyTheJournalKnowsGoesWithItsContent() async throws {
        let root = try self.makeTempDir()
        let startMs: Int64 = 1_795_689_610_000
        // Older than the folder's start from today, so it never comes in.
        try self.writeFile(root.appendingPathComponent("Notes/old.docx"), data: Data("old".utf8), mtimeMs: startMs - 3 * 86_400_000)
        let f = try await NoteFolder(in: root, "one", startMs: startMs)
        f.transport.supported = {
            var rules = FolderSupportedList.default
            rules.documentExtensions.insert("docx")
            rules.transcriptExtensions.insert("json")
            rules.acceptedImageExtensions.insert("avif")
            rules.fromJournal = true
            return rules
        }()
        await f.engine.refreshJournalMetadata()
        try await f.save("plan.docx", "v1")
        let known = await f.takeWithKinds()
        XCTAssertEqual(known, ["document added plan.docx"])

        // Offline after a restart, the app doesn't know what these are.
        f.transport.capability = nil
        try f.reopen()
        try await f.save("plan.docx", "v2")
        try await f.save("new.docx", "new")
        try await f.save("table.json", "{}", atMs: startMs - 864_000_000)
        try await f.save("tide.avif", "a picture")
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.map(\.isOfUnknownKind), [true, true, true, true])
        f.transport.capability = true
        let sent = await f.takeWithKinds()
        XCTAssertEqual(sent.sorted(), ["document added new.docx", "other details added table.json", "photo added tide.avif"])
        let table = try XCTUnwrap(f.transport.recordedUploads().flatMap(\.events).first { $0.relPath == "table.json" })
        XCTAssertEqual(table.alreadyThere, false)
        XCTAssertGreaterThan(table.eventMs, startMs)
        // A document the journal has still waits its hour.
        await f.finishTheHour()
        let revised = await f.takeWithKinds()
        XCTAssertEqual(revised, ["document revised plan.docx"])

        // What has gone as details stays as it is when the app starts again.
        try f.reopen()
        await f.look()
        let nothing = await f.takeWithKinds()
        XCTAssertEqual(nothing, [])
        await f.look()
        XCTAssertEqual(f.engine.folder(id: f.id)?.pending.count, 0)
        XCTAssertEqual(f.engine.folder(id: f.id)?.files["old.docx"]?.excludedBeforeSpan, true)
    }

    @MainActor
    func testWhatWaitsWhenItsKindIsTurnedOffGoesWhenItIsTurnedOnAgain() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("plan.pdf", "%PDF-1.4 v1")
        _ = await f.take()
        try await f.save("plan.pdf", "%PDF-1.4 v2")
        try await f.save("b.md", "new")
        f.engine.setKinds(folderID: f.id, kinds: FolderKinds(notes: false, documents: false, other: false))
        await f.finishTheHour()
        let off = await f.take()
        XCTAssertEqual(off, [])
        f.engine.setKinds(folderID: f.id, kinds: .allOn)
        await f.look()
        let on = await f.take()
        XCTAssertEqual(on.sorted(), ["added b.md = new", "revised plan.pdf"])
    }

    @MainActor
    func testAnUnansweredEditIsUndoneAfterNotesAreTurnedOffAndOn() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        try await f.save("a.md", "two")
        f.nextWindow()
        f.transport.nextOutcomes = [.hold]
        let unanswered = await f.drain()
        XCTAssertEqual(unanswered, [["edited a.md = two"]])
        f.engine.setKinds(folderID: f.id, kinds: FolderKinds(notes: false, other: false))
        try await f.save("a.md", "one")
        f.engine.setKinds(folderID: f.id, kinds: .allOn)
        await f.look()
        let sent = await f.take()
        XCTAssertEqual(sent, ["added a.md = one"])
    }

    // MARK: - A Document Edit In Its Wait Survives A New Pairing

    private static let lateEveningMs: Int64 = 1_795_735_210_000 // 2026-11-26T23:20:10Z

    /// A document edited at 23:30 and paired again within the hour.
    @MainActor
    private func documentEditedBeforeANewPairing() async throws -> NoteFolder {
        let f = try await NoteFolder(in: self.makeTempDir(), "one", startMs: Self.lateEveningMs)
        try await f.save("plan.pdf", "%PDF-1.4 v1")
        _ = await f.take()
        try await f.save("plan.pdf", "%PDF-1.4 v2")
        return f
    }

    @MainActor
    func testADocumentEditInItsWaitSurvivesANewPairing() async throws {
        for hourIsUp in [false, true] {
            let f = try await self.documentEditedBeforeANewPairing()
            f.engine.restartFirstSetup()
            f.clock.advance(ms: (hourIsUp ? 70 : 40) * 60 * 1_000)
            try await f.save("new.md", "new")
            let early = await f.drain()
            XCTAssertEqual(early, [], "a new file waits for the owner to confirm")
            let shown = await f.engine.computePreview(folderID: f.id, range: .fromToday)
            XCTAssertEqual(shown?.totalItems, 1)
            XCTAssertEqual(shown?.documents, 0)

            let confirmed = await f.engine.confirmFolder(folderID: f.id, range: .fromToday)
            XCTAssertTrue(confirmed)
            try f.reopen()
            await f.look()
            let first = await f.take()
            XCTAssertEqual(first, hourIsUp ? ["added new.md = new", "revised plan.pdf"] : ["added new.md = new"])
            f.clock.advance(ms: 30 * 60 * 1_000)
            await f.look()
            let second = await f.take()
            XCTAssertEqual(second, hourIsUp ? [] : ["revised plan.pdf"])
            XCTAssertEqual(f.transport.payloads.last, Data("%PDF-1.4 v2".utf8))
            XCTAssertEqual(f.engine.folder(id: f.id)?.files["plan.pdf"]?.deliveredToJournal, true)
        }
    }

    @MainActor
    func testADocumentEditedAgainDuringSetupGoesOnceWithItsNewestBytes() async throws {
        // Edited again before midnight, or on the day that is chosen.
        for minutes: Int64 in [10, 45] {
            let f = try await self.documentEditedBeforeANewPairing()
            f.engine.restartFirstSetup()
            f.clock.advance(ms: minutes * 60 * 1_000)
            try f.write("plan.pdf", "%PDF-1.4 v3")
            f.clock.advance(ms: 40 * 60 * 1_000)
            _ = await f.engine.confirmFolder(folderID: f.id, range: .fromToday)
            await f.look()
            let early = await f.take()
            XCTAssertEqual(early, [], "an hour from the newest save")
            f.clock.advance(ms: 20 * 60 * 1_000)
            await f.look()
            let sent = await f.take()
            XCTAssertEqual(sent, ["revised plan.pdf"])
            XCTAssertEqual(f.transport.payloads.last, Data("%PDF-1.4 v3".utf8))
            f.clock.advance(ms: 70 * 60 * 1_000)
            await f.look()
            let after = await f.take()
            XCTAssertEqual(after, [])
        }
    }

    @MainActor
    func testADocumentEditInAFolderThatWasOffStaysBehind() async throws {
        for isOnAgain in [false, true] {
            let f = try await self.documentEditedBeforeANewPairing()
            f.engine.turnOff(folderID: f.id)
            // Turned on again, it still has to be confirmed.
            if isOnAgain { f.engine.turnOn(folderID: f.id) }
            f.engine.restartFirstSetup()
            if !isOnAgain { f.engine.turnOn(folderID: f.id) }
            f.clock.advance(ms: 70 * 60 * 1_000)
            _ = await f.engine.confirmFolder(folderID: f.id, range: .fromToday)
            await f.look()
            let sent = await f.take()
            XCTAssertEqual(sent, [])
        }
    }

    @MainActor
    func testAKeptDocumentEditStillFollowsPauseKindsAndOff() async throws {
        let paused = try await self.documentEditedBeforeANewPairing()
        paused.engine.pause(folderID: paused.id)
        paused.engine.restartFirstSetup()
        paused.clock.advance(ms: 70 * 60 * 1_000)
        _ = await paused.engine.confirmFolder(folderID: paused.id, range: .fromToday)
        await paused.look()
        let held = await paused.take()
        XCTAssertEqual(held, [])
        await paused.engine.resume(folderID: paused.id)
        let resumed = await paused.drain()
        XCTAssertEqual(resumed, [["revised plan.pdf"]])

        let unticked = try await self.documentEditedBeforeANewPairing()
        unticked.engine.restartFirstSetup()
        unticked.engine.setKinds(folderID: unticked.id, kinds: FolderKinds(documents: false, other: false))
        unticked.clock.advance(ms: 70 * 60 * 1_000)
        _ = await unticked.engine.confirmFolder(folderID: unticked.id, range: .fromToday)
        await unticked.look()
        let none = await unticked.take()
        XCTAssertEqual(none, [])

        // Off lets go of what was waiting, so choosing today later brings nothing older.
        let off = try await self.documentEditedBeforeANewPairing()
        off.engine.restartFirstSetup()
        off.engine.turnOff(folderID: off.id)
        off.engine.turnOn(folderID: off.id)
        off.clock.advance(ms: 70 * 60 * 1_000)
        _ = await off.engine.confirmFolder(folderID: off.id, range: .fromToday)
        await off.look()
        let nothing = await off.take()
        XCTAssertEqual(nothing, [])
    }

    // MARK: - Inventory-Through Sidecar & Transcript Layout Parity

    @MainActor
    func testCleanScanUpdatesInventoryThroughSidecarWithoutRewritingLedger() async throws {
        let f = try await NoteFolder(in: self.makeTempDir(), "hello")
        let ledgerURL = f.engine.store.fileURL
        let sidecarURL = f.engine.store.inventoryThroughURL
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL.path))

        let t0 = try XCTUnwrap(f.engine.folder(id: f.id)?.inventory?.through)
        let ledgerBefore = try Data(contentsOf: ledgerURL)
        let inodeBefore = (try FileManager.default.attributesOfItem(atPath: ledgerURL.path)[.systemFileNumber] as? NSNumber)?.uint64Value

        f.clock.advance(ms: 60_000)
        await f.engine.scanAll()
        let t1 = f.clock.nowMs()
        XCTAssertEqual(f.engine.folder(id: f.id)?.inventory?.through, t1)
        XCTAssertEqual(try Data(contentsOf: ledgerURL), ledgerBefore)
        let inodeAfter1 = (try FileManager.default.attributesOfItem(atPath: ledgerURL.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        XCTAssertEqual(inodeAfter1, inodeBefore)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))

        let sidecarValues = try sidecarURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(sidecarValues.isExcludedFromBackup, true)
        let dirValues = try sidecarURL.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(dirValues.isExcludedFromBackup, true)
        let sidecarAttrs = try FileManager.default.attributesOfItem(atPath: sidecarURL.path)
        if let protection = sidecarAttrs[.protectionKey] as? FileProtectionType {
            XCTAssertTrue(
                protection == .completeUntilFirstUserAuthentication || protection == .none,
                "unexpected file protection: \(protection)"
            )
        }

        // A second clean scan advances the sidecar again without touching ledger.json.
        f.clock.advance(ms: 60_000)
        await f.engine.scanAll()
        let t2 = f.clock.nowMs()
        XCTAssertEqual(try Data(contentsOf: ledgerURL), ledgerBefore)
        let inodeAfter2 = (try FileManager.default.attributesOfItem(atPath: ledgerURL.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        XCTAssertEqual(inodeAfter2, inodeBefore)

        // Fresh reload preserves the advanced inventory.through from the sidecar.
        let reloadedStore = FoldersStore(fileURL: ledgerURL)
        XCTAssertTrue(reloadedStore.isLoaded)
        XCTAssertEqual(reloadedStore.ledger.folders.first?.inventory?.through, t2)

        try f.reopen()
        XCTAssertEqual(f.engine.folder(id: f.id)?.inventory?.through, t2)

        // A file backdated between ledger.json's t0 and sidecar's t2 still arrives with alreadyThere == false
        // and eventMs == nowMs, and that structural scan rewrites ledger.json and deletes the sidecar.
        let backdatedMs = t0 + 10_000
        try f.write("copy.md", "backdated", atMs: backdatedMs)
        f.clock.advance(ms: 5_000)
        await f.engine.scanAll()
        let t3 = f.clock.nowMs()

        let arrival = try XCTUnwrap(f.engine.folder(id: f.id)?.pending.first { $0.relPath == "copy.md" })
        XCTAssertEqual(arrival.alreadyThere, false)
        XCTAssertEqual(arrival.eventMs, t3)
        XCTAssertEqual(arrival.metadata.modifiedMs, backdatedMs)
        XCTAssertNotEqual(try Data(contentsOf: ledgerURL), ledgerBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL.path))
        let persisted = try JSONDecoder().decode(FolderLedger.self, from: Data(contentsOf: ledgerURL))
        XCTAssertEqual(persisted.folders.first?.inventory?.through, t3)
    }

    @MainActor
    func testUpgradedNilInventoryAndNilThroughTriggerOneTimeFullSave() async throws {
        // Upgraded ledger with inventory == nil rewrites ledger.json once, then uses the sidecar.
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        let ledgerURL = f.engine.store.fileURL
        let sidecarURL = f.engine.store.inventoryThroughURL
        try f.reopenAsLeft { $0.inventory = nil }
        XCTAssertNil(f.engine.folder(id: f.id)?.inventory)

        await f.look()
        let t1 = f.clock.nowMs()
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL.path))
        let persisted1 = try JSONDecoder().decode(FolderLedger.self, from: Data(contentsOf: ledgerURL))
        XCTAssertEqual(persisted1.folders.first?.inventory?.through, t1)

        try f.reopen()
        XCTAssertEqual(f.engine.folder(id: f.id)?.inventory?.through, t1)

        // Subsequent clean scan now takes the sidecar fast path.
        let ledgerAfterUpgrade = try Data(contentsOf: ledgerURL)
        await f.look()
        XCTAssertEqual(try Data(contentsOf: ledgerURL), ledgerAfterUpgrade)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))

        // Inventory with through == nil also performs a one-time full ledger.json save when through advances.
        let g = try await NoteFolder(in: self.makeTempDir(), "two")
        let gLedgerURL = g.engine.store.fileURL
        let gSidecarURL = g.engine.store.inventoryThroughURL
        try g.reopenAsLeft { $0.inventory = FolderInventory(through: nil, skipped: [], settling: [:]) }
        XCTAssertNil(g.engine.folder(id: g.id)?.inventory?.through)

        await g.look()
        let gt1 = g.clock.nowMs()
        XCTAssertFalse(FileManager.default.fileExists(atPath: gSidecarURL.path))
        let gPersisted = try JSONDecoder().decode(FolderLedger.self, from: Data(contentsOf: gLedgerURL))
        XCTAssertEqual(gPersisted.folders.first?.inventory?.through, gt1)

        try g.reopen()
        XCTAssertEqual(g.engine.folder(id: g.id)?.inventory?.through, gt1)
    }

    @MainActor
    func testStaleSidecarNeverResurrectsNilInventoryOrNilThroughAndIgnoresMalformedSidecar() throws {
        let root = try self.makeTempDir()
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let store = FoldersStore(fileURL: ledgerURL)

        var fNil = FolderRecord(id: "f-nil", name: "Nil", displayLabel: "Nil", bookmarkData: nil, canonicalPath: "/tmp/nil")
        fNil.inventory = nil

        var fNilThrough = FolderRecord(
            id: "f-nil-through", name: "NilThrough", displayLabel: "NilThrough", bookmarkData: nil, canonicalPath: "/tmp/nil-through"
        )
        fNilThrough.inventory = FolderInventory(through: nil, skipped: ["sub"])

        var fAdvance = FolderRecord(
            id: "f-advance", name: "Advance", displayLabel: "Advance", bookmarkData: nil, canonicalPath: "/tmp/advance"
        )
        fAdvance.inventory = FolderInventory(through: 1_000, skipped: ["keep"])

        var fNoRegress = FolderRecord(
            id: "f-no-regress", name: "NoRegress", displayLabel: "NoRegress", bookmarkData: nil, canonicalPath: "/tmp/no-regress"
        )
        fNoRegress.inventory = FolderInventory(through: 5_000)

        store.ledger.folders = [fNil, fNilThrough, fAdvance, fNoRegress]
        XCTAssertTrue(store.save())

        // Simulate a stale crash-window sidecar left beside ledger.json.
        let sidecarURL = store.inventoryThroughURL
        let staleJSON = """
        {"v":1,"throughByFolderID":{"f-nil":9999,"f-nil-through":9999,"f-advance":2000,"f-no-regress":4000,"f-deleted":9999}}
        """
        try Data(staleJSON.utf8).write(to: sidecarURL, options: .atomic)

        let reloaded = FoldersStore(fileURL: ledgerURL)
        XCTAssertTrue(reloaded.isLoaded)
        XCTAssertNil(reloaded.fault)
        let byID = Dictionary(uniqueKeysWithValues: reloaded.ledger.folders.map { ($0.id, $0) })
        XCTAssertNil(byID["f-nil"]?.inventory)
        XCTAssertEqual(byID["f-nil-through"]?.inventory, FolderInventory(through: nil, skipped: ["sub"]))
        XCTAssertEqual(byID["f-advance"]?.inventory, FolderInventory(through: 2_000, skipped: ["keep"]))
        XCTAssertEqual(byID["f-no-regress"]?.inventory, FolderInventory(through: 5_000))

        // Corrupt JSON, unsupported version, and unreadable sidecar are ignored without faulting the ledger.
        for bad in ["{", #"{"v":99,"throughByFolderID":{"f-advance":9999}}"#] {
            try Data(bad.utf8).write(to: sidecarURL, options: .atomic)
            let fresh = FoldersStore(fileURL: ledgerURL)
            XCTAssertTrue(fresh.isLoaded)
            XCTAssertNil(fresh.fault)
            XCTAssertEqual(fresh.ledger.folders.first { $0.id == "f-advance" }?.inventory?.through, 1_000)
        }

        try FileManager.default.removeItem(at: sidecarURL)
        try FileManager.default.createDirectory(at: sidecarURL.appendingPathComponent("in-the-way"), withIntermediateDirectories: true)
        let withUnreadableSidecar = FoldersStore(fileURL: ledgerURL)
        XCTAssertTrue(withUnreadableSidecar.isLoaded)
        XCTAssertNil(withUnreadableSidecar.fault)
        XCTAssertEqual(withUnreadableSidecar.ledger.folders.first { $0.id == "f-advance" }?.inventory?.through, 1_000)
    }

    func testFolderTranscriptLayoutParityAndEdgeCases() {
        let border = String(repeating: "=", count: 62)
        let otterFooter = "Transcribed by https://otter.ai"

        // IRC messages containing Discord border or Otter footer must still fall through to IRC.
        let ircWithBorder = """
        00:01 <@lio> \(border)
        00:02 < val> Nice divider line.
        00:03 <@lio> Thanks.
        """
        XCTAssertEqual(FolderTranscriptLayout.recognize("log", data: Data(ircWithBorder.utf8)), .transcript)

        let ircWithOtterFooter = """
        00:01 <@lio> \(otterFooter)
        00:02 < val> Got the link.
        00:03 <@lio> Same here.
        """
        XCTAssertEqual(FolderTranscriptLayout.recognize("txt", data: Data(ircWithOtterFooter.utf8)), .transcript)

        let ircWithBoth = """
        00:01 <@lio> \(border)
        00:02 < val> \(otterFooter)
        00:03 <@lio> Both markers in chat.
        """
        XCTAssertEqual(FolderTranscriptLayout.recognize("log", data: Data(ircWithBoth.utf8)), .transcript)

        // Multi-byte UTF-8 IRC speakers and content, plus system lines and HH:MM:SS timestamps.
        let ircUnicode = """
        --- Log opened Tue Sep 3 00:00:00 2024
        00:00 -!- ピア has joined
        00:01:05 <@café🔥> Héllo world
        00:02:10 < ピア> こんにちは
        00:03 <@café🔥> 👋
        """
        XCTAssertEqual(FolderTranscriptLayout.recognize("log", data: Data(ircUnicode.utf8)), .transcript)

        // IRC negatives: bad line, single speaker, fewer than 3 turns, > 200,000 non-empty lines.
        let ircBadTail = "00:01 <@lio> One\n00:02 < val> Two\n00:03 <@lio> Three\nNot an IRC line"
        XCTAssertEqual(FolderTranscriptLayout.recognize("log", data: Data(ircBadTail.utf8)), .noMatch)
        let ircOneSpeaker = "00:01 <@lio> One\n00:02 <@lio> Two\n00:03 <@lio> Three"
        XCTAssertEqual(FolderTranscriptLayout.recognize("log", data: Data(ircOneSpeaker.utf8)), .noMatch)
        let ircTwoTurns = "00:01 <@lio> One\n00:02 < val> Two"
        XCTAssertEqual(FolderTranscriptLayout.recognize("log", data: Data(ircTwoTurns.utf8)), .noMatch)

        let hugeIRC = String(repeating: "00:01 <@a> x\n00:02 <@b> y\n", count: 100_000) + "00:01 <@a> x\n"
        XCTAssertEqual(FolderTranscriptLayout.recognize("log", data: Data(hugeIRC.utf8)), .noMatch)

        // Role-prefix boundary: 255 whitespace-only lines consume 255 of the 256 non-empty line budget
        // (leaving only User: inside the 256-line window), whereas 255 empty lines are skipped.
        let spaces255 = String(repeating: "   \n", count: 255) + "User: Hello\nAssistant: Hi there.\n"
        XCTAssertEqual(FolderTranscriptLayout.recognize("md", data: Data(spaces255.utf8)), .noMatch)

        let spaces254 = String(repeating: "   \n", count: 254) + "User: Hello\nAssistant: Hi there.\n"
        XCTAssertEqual(FolderTranscriptLayout.recognize("md", data: Data(spaces254.utf8)), .transcript)

        let empty255 = String(repeating: "\n", count: 255) + "User: Hello\nAssistant: Hi there.\n"
        XCTAssertEqual(FolderTranscriptLayout.recognize("md", data: Data(empty255.utf8)), .transcript)

        let roleEmptyBody = "User:\nAssistant: Hi there."
        XCTAssertEqual(FolderTranscriptLayout.recognize("md", data: Data(roleEmptyBody.utf8)), .noMatch)

        // Multi-byte UTF-8 and directional-mark-prefixed timestamped transcripts (including past line 256).
        let directionalWhatsApp = "\u{200e}[17/08/2025, 09:01:01] ピア🔥: こんにちは\n\u{200f}[17/08/2025, 09:01:03] café: Salut!"
        XCTAssertEqual(FolderTranscriptLayout.recognize("txt", data: Data(directionalWhatsApp.utf8)), .transcript)

        let bomAndDash = "\u{feff}\u{200e}8/17/25, 9:01 AM - ピア: First\n8/17/25, 9:02\u{202f}AM - イヴォ: Second"
        XCTAssertEqual(FolderTranscriptLayout.recognize("txt", data: Data(bomAndDash.utf8)), .transcript)

        let lateTimestamps = String(repeating: "Ordinary paragraph line.\n", count: 260)
            + "10:07:10 From ピア : Hold it.\n10:07:12 From café : Holding.\n"
        XCTAssertEqual(FolderTranscriptLayout.recognize("txt", data: Data(lateTimestamps.utf8)), .transcript)

        let isoChat = "2025-08-17 09:01 ピア: Hello\n2025-08-17 09:02 café: Hi"
        XCTAssertEqual(FolderTranscriptLayout.recognize("txt", data: Data(isoChat.utf8)), .transcript)

        let whisperRange = "[00:00:01.000 --> 00:00:02.500] Hello\n[00:00:02.500 --> 00:00:04.000] World"
        XCTAssertEqual(FolderTranscriptLayout.recognize("txt", data: Data(whisperRange.utf8)), .transcript)

        let singleTimestamp = "\u{200e}[17/08/2025, 09:01:01] ピア: Just one line"
        XCTAssertEqual(FolderTranscriptLayout.recognize("txt", data: Data(singleTimestamp.utf8)), .noMatch)

        let doubleDirectional = "\u{200e}\u{200e}[17/08/2025, 09:01:01] Pia: One\n\u{200e}\u{200e}[17/08/2025, 09:01:02] Ivo: Two"
        XCTAssertEqual(FolderTranscriptLayout.recognize("txt", data: Data(doubleDirectional.utf8)), .noMatch)

        // Discord positive and negatives.
        let discordValid = "\(border)\nGuild: Potters\nChannel: firing\n\(border)\n[4/7/2025 10:02 AM] lio\nReady.\n\(border)\nExported 1 message(s)\n\(border)"
        XCTAssertEqual(FolderTranscriptLayout.recognize("txt", data: Data(discordValid.utf8)), .transcript)

        let discordNoBracketBody = "\(border)\nGuild: Potters\nChannel: firing\n\(border)\nlio\nReady.\n\(border)\nExported 1 message(s)\n\(border)"
        XCTAssertEqual(FolderTranscriptLayout.recognize("txt", data: Data(discordNoBracketBody.utf8)), .noMatch)

        // Otter positive and negatives.
        let otterValid = "0:04\nFirst line.\nSpeaker 2  1:02:03\nSecond line.\n\(otterFooter)"
        XCTAssertEqual(FolderTranscriptLayout.recognize("txt", data: Data(otterValid.utf8)), .transcript)

        let otterConsecutiveClocks = "Speaker 1  0:04\nSpeaker 2  0:10\nOnly one body.\n\(otterFooter)"
        XCTAssertEqual(FolderTranscriptLayout.recognize("txt", data: Data(otterConsecutiveClocks.utf8)), .noMatch)

        let otterOneTurn = "Speaker 1  0:04\nOnly one turn.\n\(otterFooter)"
        XCTAssertEqual(FolderTranscriptLayout.recognize("txt", data: Data(otterOneTurn.utf8)), .noMatch)

        // Non-transcript markdown negatives, NUL rejection, unsupported extension, and subtitle fast paths.
        let ordinaryMarkdown = """
        # Field Notes — café

        1. First item with comparison `if a < b && c < d`
        2. Second item with [link]: https://example.com

        Note: remember to check kiln temperature.
        Summary: glaze batch looked steady.
        """
        XCTAssertEqual(FolderTranscriptLayout.recognize("md", data: Data(ordinaryMarkdown.utf8)), .noMatch)
        XCTAssertEqual(FolderTranscriptLayout.recognize("markdown", data: Data(ordinaryMarkdown.utf8)), .noMatch)
        XCTAssertEqual(FolderTranscriptLayout.recognize("swift", data: Data("User: hi\nAssistant: hello".utf8)), .noMatch)
        XCTAssertEqual(FolderTranscriptLayout.recognize("txt", data: Data("User: hi\0\nAssistant: hello".utf8)), .noMatch)
        XCTAssertEqual(FolderTranscriptLayout.recognize("vtt", data: nil), .transcript)
        XCTAssertEqual(FolderTranscriptLayout.recognize("srt", data: nil), .transcript)
    }

    @MainActor
    func testSameHashTouchEditedDeliveredPhotoAndCantReadRewriteLedgerAndSurviveReopen() async throws {
        // 1. Same-hash mtime touch on a tracked note must rewrite ledger.json (not sidecar-only)
        //    so relaunch preserves the refreshed mtimeMs instead of re-reading and re-hashing.
        let f = try await NoteFolder(in: self.makeTempDir(), "one")
        await f.look() // settle inventory so subsequent clean scans are through-only
        let beforeTouchLedgerData = try Data(contentsOf: f.engine.store.fileURL)
        let touchedMs = f.clock.nowMs()
        try f.write("a.md", "one", atMs: touchedMs)
        await f.look()
        XCTAssertEqual(f.engine.folder(id: f.id)?.files["a.md"]?.mtimeMs, touchedMs)
        let afterTouchLedgerData = try Data(contentsOf: f.engine.store.fileURL)
        XCTAssertNotEqual(afterTouchLedgerData, beforeTouchLedgerData, "same-hash metadata refresh must rewrite ledger.json")
        try f.reopen()
        XCTAssertEqual(f.engine.folder(id: f.id)?.files["a.md"]?.mtimeMs, touchedMs)

        // 2. In-place edit to an already-delivered non-shared photo (`default:` branch in modifiedCandidates)
        //    must rewrite ledger.json so updated sizeBytes/contentHash survive reopen.
        let p = try await NoteFolder(in: self.makeTempDir(), "seed", empty: true)
        p.engine.store.ledger.folders[0].photoPathOptedIn = false
        p.engine.store.save()
        let photoV1 = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x01, 0x02])
        let photoV2 = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x03, 0x04, 0x05, 0x06])
        try p.write("pic.jpg", photoV1)
        await p.look()
        _ = await p.take()
        await p.look()
        XCTAssertEqual(p.engine.folder(id: p.id)?.files["pic.jpg"]?.deliveredToJournal, true)
        let hashV1 = try XCTUnwrap(p.engine.folder(id: p.id)?.files["pic.jpg"]?.contentHash)

        let beforePhotoEditLedger = try Data(contentsOf: p.engine.store.fileURL)
        let photoEditMs = p.clock.nowMs()
        try p.write("pic.jpg", photoV2, atMs: photoEditMs)
        await p.look()
        let hashV2 = try XCTUnwrap(p.engine.folder(id: p.id)?.files["pic.jpg"]?.contentHash)
        XCTAssertNotEqual(hashV2, hashV1)
        let afterPhotoEditLedger = try Data(contentsOf: p.engine.store.fileURL)
        XCTAssertNotEqual(afterPhotoEditLedger, beforePhotoEditLedger, "delivered photo edit must rewrite ledger.json")
        try p.reopen()
        XCTAssertEqual(p.engine.folder(id: p.id)?.files["pic.jpg"]?.contentHash, hashV2)
        XCTAssertEqual(p.engine.folder(id: p.id)?.files["pic.jpg"]?.sizeBytes, UInt64(photoV2.count))

        // 3. cantRead transitions (0 -> 1 and 1 -> 0) on an unreadable modified file must rewrite ledger.json.
        let u = try await NoteFolder(in: self.makeTempDir(), "readable")
        await u.look()
        let origMtimeMs = try XCTUnwrap(u.engine.folder(id: u.id)?.files["a.md"]?.mtimeMs)
        let fileURL = u.dir.appendingPathComponent("a.md")
        try u.write("a.md", "changed-but-unreadable", atMs: u.clock.nowMs())
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path) }
        await u.look()
        XCTAssertEqual(u.engine.folder(id: u.id)?.cantRead, 1)
        try u.reopen()
        XCTAssertEqual(u.engine.folder(id: u.id)?.cantRead, 1)

        // Restore original bytes and original mtimeMs so modifiedCandidates is empty and ONLY
        // cantRead (1 -> 0) distinguishes this scan from a through-only check.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path)
        try u.write("a.md", "readable", atMs: origMtimeMs)
        let beforeRecoveryLedger = try Data(contentsOf: u.engine.store.fileURL)
        await u.look()
        XCTAssertEqual(u.engine.folder(id: u.id)?.cantRead, 0)
        XCTAssertNotEqual(try Data(contentsOf: u.engine.store.fileURL), beforeRecoveryLedger, "cantRead recovery must rewrite ledger.json")
        try u.reopen()
        XCTAssertEqual(u.engine.folder(id: u.id)?.cantRead, 0)
    }

    // MARK: - Batched Folder Intake Accounting

    @MainActor
    func testMultiEventDeliveryBatchesFolderIntakeIntoOneWrite() async throws {
        let root = try self.makeTempDir()
        let folderDir = root.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)

        let tBase: Int64 = 1_795_689_600_000
        let clock = StubFolderClock(ms: tBase + 360_000)
        try self.writeFile(folderDir.appendingPathComponent("a.md"), data: Data("alpha".utf8), mtimeMs: tBase + 10_000)
        try self.writeFile(folderDir.appendingPathComponent("b.md"), data: Data("beta".utf8), mtimeMs: tBase + 20_000)
        try self.writeFile(folderDir.appendingPathComponent("c.pdf"), data: Data("%PDF-1.4 ok".utf8), mtimeMs: tBase + 30_000)
        try self.writeFile(folderDir.appendingPathComponent("d.md"), data: Data("delta".utf8), mtimeMs: tBase + 40_000)

        let intake = SourceIntakeStore(
            containerRoot: root.appendingPathComponent("intake-root", isDirectory: true),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        let transport = StubFoldersTransport()
        let engine = FoldersEngine(
            store: FoldersStore(fileURL: root.appendingPathComponent("ledger.json")),
            fileSystem: ThreadCheckingFileSystem(),
            transport: transport,
            clock: clock,
            intake: intake
        )
        engine.isPairedProvider = { true }

        let picked = await engine.handlePickedFolder(url: folderDir)
        let id = try XCTUnwrap(picked)
        let confirmed = await engine.confirmFolder(folderID: id, range: .last30Days)
        XCTAssertTrue(confirmed)

        let uploads = transport.recordedUploads()
        XCTAssertEqual(uploads.count, 1)
        XCTAssertEqual(uploads[0].events.count, 4)
        XCTAssertEqual(engine.folder(id: id)?.itemsTakenIn, 4)
        XCTAssertEqual(intake.writeCount, 1)
        if case .ready(let snap) = intake.load() {
            XCTAssertEqual(snap.folders.total, 4)
            XCTAssertEqual(snap.folders.last, Date(timeIntervalSince1970: Double(clock.nowMs()) / 1_000.0))
        } else {
            XCTFail("expected ready intake snapshot")
        }
    }

    @MainActor
    func testRefusedFolderDeliveryIntakePartialAndFullRefusal() async throws {
        let tBase: Int64 = 1_795_689_600_000

        // Full refusal: all content files refused -> zero intake writes and no SourceIntake directory created.
        let fullRoot = try self.makeTempDir()
        let fullDir = fullRoot.appendingPathComponent("FullRefusal", isDirectory: true)
        try FileManager.default.createDirectory(at: fullDir, withIntermediateDirectories: true)
        try self.writeFile(fullDir.appendingPathComponent("bad1.pdf"), data: Data("%PDF-1.4 one".utf8), mtimeMs: tBase + 10_000)
        try self.writeFile(fullDir.appendingPathComponent("bad2.pdf"), data: Data("%PDF-1.4 two".utf8), mtimeMs: tBase + 20_000)

        let fullClock = StubFolderClock(ms: tBase + 360_000)
        let fullIntake = SourceIntakeStore(
            containerRoot: fullRoot.appendingPathComponent("intake-root", isDirectory: true),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        let fullEngine = FoldersEngine(
            store: FoldersStore(fileURL: fullRoot.appendingPathComponent("ledger.json")),
            fileSystem: ThreadCheckingFileSystem(),
            transport: StubFoldersTransport(),
            clock: fullClock,
            intake: fullIntake
        )
        let fullPicked = await fullEngine.handlePickedFolder(url: fullDir)
        let fullID = try XCTUnwrap(fullPicked)
        let fullConfirmed = await fullEngine.confirmFolder(folderID: fullID, range: .last30Days)
        XCTAssertTrue(fullConfirmed)

        let rawFullDelivery = await fullEngine.nextDelivery()
        let fullDelivery = try XCTUnwrap(rawFullDelivery)
        XCTAssertEqual(fullDelivery.events.count, 2)
        fullEngine.recordOutcome(
            delivery: fullDelivery,
            outcome: .deliveredWithRefusedContent(["bad1.pdf", "bad2.pdf"])
        )
        XCTAssertEqual(fullIntake.writeCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fullIntake.directoryURL.path))
        XCTAssertEqual(fullEngine.folder(id: fullID)?.itemsTakenIn, 0)
        let fullPending = try XCTUnwrap(fullEngine.folder(id: fullID)?.pending)
        XCTAssertEqual(fullPending.count, 2)
        XCTAssertTrue(fullPending.allSatisfy { $0.delivery == .metadataOnly && $0.fallbackDetails == true })

        // Partial refusal: accepted siblings count in one write; refused file falls back and counts once delivered.
        let partialRoot = try self.makeTempDir()
        let partialDir = partialRoot.appendingPathComponent("PartialRefusal", isDirectory: true)
        try FileManager.default.createDirectory(at: partialDir, withIntermediateDirectories: true)
        try self.writeFile(partialDir.appendingPathComponent("good1.md"), data: Data("first".utf8), mtimeMs: tBase + 10_000)
        try self.writeFile(partialDir.appendingPathComponent("bad.pdf"), data: Data("%PDF-1.4 bad".utf8), mtimeMs: tBase + 20_000)
        try self.writeFile(partialDir.appendingPathComponent("good2.md"), data: Data("second".utf8), mtimeMs: tBase + 30_000)

        let partialClock = StubFolderClock(ms: tBase + 360_000)
        let partialIntake = SourceIntakeStore(
            containerRoot: partialRoot.appendingPathComponent("intake-root", isDirectory: true),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        let partialEngine = FoldersEngine(
            store: FoldersStore(fileURL: partialRoot.appendingPathComponent("ledger.json")),
            fileSystem: ThreadCheckingFileSystem(),
            transport: StubFoldersTransport(),
            clock: partialClock,
            intake: partialIntake
        )
        let partialPicked = await partialEngine.handlePickedFolder(url: partialDir)
        let partialID = try XCTUnwrap(partialPicked)
        let partialConfirmed = await partialEngine.confirmFolder(folderID: partialID, range: .last30Days)
        XCTAssertTrue(partialConfirmed)

        let rawPartialDelivery = await partialEngine.nextDelivery()
        let partialDelivery = try XCTUnwrap(rawPartialDelivery)
        XCTAssertEqual(partialDelivery.events.count, 3)
        partialEngine.recordOutcome(
            delivery: partialDelivery,
            outcome: .deliveredWithRefusedContent(["bad.pdf"])
        )
        XCTAssertEqual(partialIntake.writeCount, 1)
        XCTAssertEqual(partialEngine.folder(id: partialID)?.itemsTakenIn, 2)
        if case .ready(let snap) = partialIntake.load() {
            XCTAssertEqual(snap.folders.total, 2)
        } else {
            XCTFail("expected ready intake snapshot after partial refusal")
        }

        let rawFallbackDelivery = await partialEngine.nextDelivery()
        let fallbackDelivery = try XCTUnwrap(rawFallbackDelivery)
        XCTAssertEqual(fallbackDelivery.events.map(\.relPath), ["bad.pdf"])
        XCTAssertEqual(fallbackDelivery.events.first?.delivery, .metadataOnly)

        partialEngine.recordOutcome(delivery: fallbackDelivery, outcome: .delivered)
        XCTAssertEqual(partialIntake.writeCount, 2)
        XCTAssertEqual(partialEngine.folder(id: partialID)?.itemsTakenIn, 3)
        XCTAssertEqual(partialEngine.folder(id: partialID)?.fallbackToDetails, 1)
        if case .ready(let snap) = partialIntake.load() {
            XCTAssertEqual(snap.folders.total, 3)
        } else {
            XCTFail("expected ready intake snapshot after fallback delivery")
        }
    }

    @MainActor
    func testRefusedFilesLifecycleMetadataFallbackProtectionAndClearing() async throws {
        let tBase: Int64 = 1_795_689_600_000
        let root = try self.makeTempDir()
        let dir = root.appendingPathComponent("RefusedLifecycle", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let badPDF = dir.appendingPathComponent("bad.pdf")
        let goodMD = dir.appendingPathComponent("good.md")
        try self.writeFile(badPDF, data: Data("%PDF-1.4 bad".utf8), mtimeMs: tBase + 10_000)
        try self.writeFile(goodMD, data: Data("hello".utf8), mtimeMs: tBase + 20_000)

        let clock = StubFolderClock(ms: tBase + 360_000)
        let engine = FoldersEngine(
            store: FoldersStore(fileURL: root.appendingPathComponent("ledger.json")),
            fileSystem: ThreadCheckingFileSystem(),
            transport: StubFoldersTransport(),
            clock: clock
        )
        let pickedID = await engine.handlePickedFolder(url: dir)
        let folderID = try XCTUnwrap(pickedID)
        let confirmed1 = await engine.confirmFolder(folderID: folderID, range: .last30Days)
        XCTAssertTrue(confirmed1)
        XCTAssertFalse(engine.hasRefusedItem)

        // 1. deliveredWithRefusedContent sets hasRefusedItem; automatic metadata-only fallback acceptance keeps it true.
        let nextD1 = await engine.nextDelivery()
        let d1 = try XCTUnwrap(nextD1)
        engine.recordOutcome(delivery: d1, outcome: .deliveredWithRefusedContent(["bad.pdf"]))
        XCTAssertTrue(engine.hasRefusedItem)
        XCTAssertEqual(engine.folder(id: folderID)?.refusedFiles, ["bad.pdf"])

        let nextFallback = await engine.nextDelivery()
        let fallback = try XCTUnwrap(nextFallback)
        XCTAssertEqual(fallback.events.map(\.relPath), ["bad.pdf"])
        XCTAssertEqual(fallback.events.first?.delivery, .metadataOnly)
        engine.recordOutcome(delivery: fallback, outcome: .delivered)
        XCTAssertTrue(engine.hasRefusedItem, "metadata-only fallback acceptance must never clear refusedFiles")
        XCTAssertEqual(engine.folder(id: folderID)?.refusedFiles, ["bad.pdf"])

        // 2. Editing the refused file clears refusal and re-sends; clean content delivery keeps it cleared.
        clock.advance(ms: 400_000)
        try self.writeFile(badPDF, data: Data("%PDF-1.4 fixed content".utf8), mtimeMs: clock.nowMs() - 10_000)
        await engine.scanAll()
        XCTAssertFalse(engine.hasRefusedItem)
        // Advance past document revision cooldown so revised content delivery is emitted.
        clock.advance(ms: FolderConstants.documentRevisionCooldownMs + 360_000)
        await engine.scanAll()
        let nextRevised = await engine.nextDelivery()
        let revised = try XCTUnwrap(nextRevised)
        XCTAssertEqual(revised.events.first?.delivery, .content)
        // Directly verify that a .content .delivered outcome clears a pre-existing refusedFiles entry.
        engine.store.ledger.folders[0].refusedFiles = ["bad.pdf"]
        XCTAssertTrue(engine.hasRefusedItem)
        engine.recordOutcome(delivery: revised, outcome: .delivered)
        XCTAssertFalse(engine.hasRefusedItem)
        XCTAssertNil(engine.folder(id: folderID)?.refusedFiles)

        // 3. allFilesRefused(paths) and allFilesRefused([]) (empty paths) both mark refusedFiles.
        let secondPDF = dir.appendingPathComponent("second.pdf")
        try self.writeFile(secondPDF, data: Data("%PDF-1.4 second".utf8), mtimeMs: clock.nowMs() - 10_000)
        await engine.scanAll()
        clock.advance(ms: 360_000)
        let nextD2 = await engine.nextDelivery()
        let d2 = try XCTUnwrap(nextD2)
        engine.recordOutcome(delivery: d2, outcome: .allFilesRefused(["second.pdf"]))
        XCTAssertTrue(engine.hasRefusedItem)
        XCTAssertEqual(engine.folder(id: folderID)?.refusedFiles, ["second.pdf"])
        // Metadata-only fallback delivery keeps refusal.
        let nextD2Fallback = await engine.nextDelivery()
        let d2Fallback = try XCTUnwrap(nextD2Fallback)
        engine.recordOutcome(delivery: d2Fallback, outcome: .delivered)
        XCTAssertTrue(engine.hasRefusedItem)

        // Rename carries refusal oldRel -> newRel, then deleting newRel clears it.
        let renamedPDF = dir.appendingPathComponent("renamed.pdf")
        try FileManager.default.moveItem(at: secondPDF, to: renamedPDF)
        await engine.scanAll()
        XCTAssertTrue(engine.hasRefusedItem)
        XCTAssertEqual(engine.folder(id: folderID)?.refusedFiles, ["renamed.pdf"])
        try FileManager.default.removeItem(at: renamedPDF)
        await engine.scanAll()
        XCTAssertFalse(engine.hasRefusedItem)
        XCTAssertNil(engine.folder(id: folderID)?.refusedFiles)

        // Drain pending removal event before testing allFilesRefused([]) with empty paths.
        clock.advance(ms: 360_000)
        while let pending = await engine.nextDelivery() {
            engine.recordOutcome(delivery: pending, outcome: .delivered)
        }

        let emptyRefusalPDF = dir.appendingPathComponent("empty-paths.pdf")
        try self.writeFile(emptyRefusalPDF, data: Data("%PDF-1.4 empty-paths".utf8), mtimeMs: clock.nowMs() - 10_000)
        await engine.scanAll()
        clock.advance(ms: 360_000)
        let nextD3 = await engine.nextDelivery()
        let d3 = try XCTUnwrap(nextD3)
        engine.recordOutcome(delivery: d3, outcome: .allFilesRefused([]))
        XCTAssertTrue(engine.hasRefusedItem)
        XCTAssertEqual(engine.folder(id: folderID)?.refusedFiles, ["empty-paths.pdf"])

        // Disabling that kind via setKinds clears refusedFiles for that kind.
        var noDocs = FolderKinds.allOn
        noDocs.documents = false
        engine.setKinds(folderID: folderID, kinds: noDocs)
        XCTAssertFalse(engine.hasRefusedItem)
        XCTAssertNil(engine.folder(id: folderID)?.refusedFiles)
        engine.setKinds(folderID: folderID, kinds: .allOn)

        // 4. invalidPermanent records non-removed paths, NEVER .removed events (no unremovable ghost paths).
        try FileManager.default.removeItem(at: goodMD)
        await engine.scanAll()
        clock.advance(ms: 360_000)
        let nextRemovedDelivery = await engine.nextDelivery()
        let removedDelivery = try XCTUnwrap(nextRemovedDelivery)
        XCTAssertTrue(removedDelivery.events.allSatisfy { $0.verb == .removed })
        engine.recordOutcome(delivery: removedDelivery, outcome: .invalidPermanent)
        XCTAssertFalse(engine.hasRefusedItem, "invalidPermanent on .removed must never add a ghost path")
        XCTAssertNil(engine.folder(id: folderID)?.refusedFiles)

        let permBad = dir.appendingPathComponent("perm.md")
        try self.writeFile(permBad, data: Data("perm bad".utf8), mtimeMs: clock.nowMs() - 10_000)
        await engine.scanAll()
        clock.advance(ms: 360_000)
        let nextPermDelivery = await engine.nextDelivery()
        let permDelivery = try XCTUnwrap(nextPermDelivery)
        engine.recordOutcome(delivery: permDelivery, outcome: .invalidPermanent)
        XCTAssertTrue(engine.hasRefusedItem)
        XCTAssertEqual(engine.folder(id: folderID)?.refusedFiles, ["perm.md"])

        // 5. turnOff clears both refusedFiles and cantRead.
        engine.store.ledger.folders[0].cantRead = 2
        engine.turnOff(folderID: folderID)
        XCTAssertFalse(engine.hasRefusedItem)
        XCTAssertEqual(engine.folder(id: folderID)?.cantRead, 0)
        XCTAssertNil(engine.folder(id: folderID)?.refusedFiles)

        // 6. restartFirstSetup clears both refusedFiles and cantRead.
        engine.turnOn(folderID: folderID)
        let confirmed2 = await engine.confirmFolder(folderID: folderID, range: .last30Days)
        XCTAssertTrue(confirmed2)
        engine.store.ledger.folders[0].cantRead = 3
        engine.store.ledger.folders[0].refusedFiles = ["perm.md"]
        XCTAssertTrue(engine.hasRefusedItem)
        engine.restartFirstSetup()
        XCTAssertFalse(engine.hasRefusedItem)
        XCTAssertEqual(engine.folder(id: folderID)?.cantRead, 0)
        XCTAssertNil(engine.folder(id: folderID)?.refusedFiles)
    }

    @MainActor
    func testFoldersHoldsUncountedForReturningSetupAndOptedInCloudWithNegativeTwins() async throws {
        let root = try self.makeTempDir()
        let dir = root.appendingPathComponent("HoldsUncounted", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let engine = FoldersEngine(
            store: FoldersStore(fileURL: root.appendingPathComponent("ledger.json")),
            fileSystem: ThreadCheckingFileSystem(),
            transport: StubFoldersTransport(),
            clock: StubFolderClock(ms: 1_795_689_600_000)
        )
        let pickedID = await engine.handlePickedFolder(url: dir)
        let folderID = try XCTUnwrap(pickedID)

        // First-time setup (!returning) never holds, even if cloud fields are set.
        XCTAssertEqual(engine.folder(id: folderID)?.mode, .settingUp)
        XCTAssertEqual(engine.folder(id: folderID)?.returning, false)
        engine.store.ledger.folders[0].downloadsFromCloud = true
        engine.store.ledger.folders[0].cloudWaiting = 2
        XCTAssertFalse(engine.holdsUncounted)

        // Confirm -> active with opted-in cloudWaiting > 0 holds.
        let confirmed = await engine.confirmFolder(folderID: folderID, range: .last30Days)
        XCTAssertTrue(confirmed)
        engine.store.ledger.folders[0].downloadsFromCloud = true
        engine.store.ledger.folders[0].cloudWaiting = 2
        engine.store.ledger.folders[0].cloudRequested = nil
        XCTAssertTrue(engine.holdsUncounted)

        // cloudWaiting == 0 with non-empty cloudRequested also holds.
        engine.store.ledger.folders[0].cloudWaiting = 0
        engine.store.ledger.folders[0].cloudRequested = ["cloud.pdf"]
        XCTAssertTrue(engine.holdsUncounted)

        // Negative twin: cloudWaiting == 0 and cloudRequested == nil clears hold.
        engine.store.ledger.folders[0].cloudRequested = nil
        XCTAssertFalse(engine.holdsUncounted)

        // Negative twin: downloadsFromCloud == false never holds on cloudWaiting / cloudRequested.
        engine.store.ledger.folders[0].downloadsFromCloud = false
        engine.store.ledger.folders[0].cloudWaiting = 4
        engine.store.ledger.folders[0].cloudRequested = ["cloud.pdf"]
        XCTAssertFalse(engine.holdsUncounted)

        // Returning setup after restartFirstSetup() holds unconditionally until confirmed or turned off.
        engine.restartFirstSetup()
        XCTAssertEqual(engine.folder(id: folderID)?.mode, .settingUp)
        XCTAssertEqual(engine.folder(id: folderID)?.returning, true)
        XCTAssertTrue(engine.holdsUncounted)

        // Turning off clears returning hold.
        engine.turnOff(folderID: folderID)
        XCTAssertFalse(engine.holdsUncounted)

        // Turning on again enters returning setup -> holds until confirmed.
        engine.turnOn(folderID: folderID)
        XCTAssertEqual(engine.folder(id: folderID)?.mode, .settingUp)
        XCTAssertEqual(engine.folder(id: folderID)?.returning, true)
        XCTAssertTrue(engine.holdsUncounted)
    }

    func testPreChangeFolderRecordJSONWithoutRefusedFilesDecodesCleanly() throws {
        let legacyJSON = """
        {
          "id": "folder-legacy",
          "name": "Notes",
          "displayLabel": "Notes",
          "canonicalPath": "/tmp/Notes",
          "isCloudProvider": false,
          "mode": "on",
          "returning": true,
          "kinds": {"notes":true,"documents":true,"transcripts":true,"screenshots":true,"photos":true,"other":true},
          "files": {},
          "pending": [],
          "backfillTotal": 0,
          "backfillDone": 0,
          "itemsTakenIn": 1,
          "fallbackToDetails": 0,
          "cantRead": 0,
          "photoPathOptedIn": false,
          "photoHistoryOptedIn": false,
          "keepOriginals": false,
          "photoInterpretation": "mixed"
        }
        """
        let decoded = try JSONDecoder().decode(FolderRecord.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.id, "folder-legacy")
        XCTAssertNil(decoded.refusedFiles)
    }
}
