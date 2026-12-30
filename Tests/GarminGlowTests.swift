// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import CryptoKit
import Foundation
import os
import SolstoneMobile
@testable import solstone_swift
import XCTest

/// The real disk, with every change and flush written down in order. One of them can fail, or all from one on.
nonisolated final class GarminGlowDisk: TransferFileSystem, @unchecked Sendable {
    enum Kind { case folder, remove, move, replace, rename, write, copy, flush }

    struct Step {
        let kind: Kind
        let from: URL
        let to: URL?
    }

    private struct State {
        var steps: [Step] = []
        var failing: Range<Int>?
    }

    private let base = FoundationTransferFileSystem()
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var steps: [Step] { self.state.withLockUnchecked { $0.steps } }

    /// The `n`th step from now fails. In a kill, every one after it does too.
    func fail(_ n: Int, kill: Bool) {
        self.state.withLockUnchecked {
            let at = $0.steps.count + n
            $0.failing = at..<(kill ? .max : at + 1)
        }
    }

    func work() { self.state.withLockUnchecked { $0.failing = nil } }

    private func step(_ kind: Kind, _ from: URL, to: URL? = nil) throws {
        try self.state.withLockUnchecked {
            $0.steps.append(Step(kind: kind, from: from, to: to))
            if $0.failing?.contains($0.steps.count - 1) == true { throw CocoaError(.fileWriteOutOfSpace) }
        }
    }

    func fileExists(atPath path: String) -> Bool { self.base.fileExists(atPath: path) }
    func contentsOfDirectory(at url: URL) throws -> [URL] { try self.base.contentsOfDirectory(at: url) }
    func data(contentsOf url: URL) throws -> Data { try self.base.data(contentsOf: url) }
    func byteCount(at url: URL) throws -> Int { try self.base.byteCount(at: url) }
    func readChunks(at url: URL, chunkSize: Int, _ consume: (Data) throws -> Void) throws {
        try self.base.readChunks(at: url, chunkSize: chunkSize, consume)
    }

    func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws {
        if !self.base.fileExists(atPath: url.path) { try self.step(.folder, url) }
        try self.base.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories)
    }

    func removeItem(at url: URL) throws {
        try self.step(.remove, url)
        try self.base.removeItem(at: url)
    }

    func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
        try self.step(.move, sourceURL, to: destinationURL)
        try self.base.moveItem(at: sourceURL, to: destinationURL)
    }

    func replaceItem(at originalURL: URL, withItemAt newURL: URL) throws {
        try self.step(.replace, newURL, to: originalURL)
        try self.base.replaceItem(at: originalURL, withItemAt: newURL)
    }

    func rename(at sourceURL: URL, to destinationURL: URL) throws {
        try self.step(.rename, sourceURL, to: destinationURL)
        try self.base.rename(at: sourceURL, to: destinationURL)
    }

    func copyItem(at sourceURL: URL, to destinationURL: URL) throws {
        try self.step(.copy, sourceURL, to: destinationURL)
        try self.base.copyItem(at: sourceURL, to: destinationURL)
    }

    func write(_ data: Data, to url: URL, options: Data.WritingOptions) throws {
        try self.step(.write, url)
        try self.base.write(data, to: url, options: options)
    }

    func flush(_ url: URL) throws {
        try self.step(.flush, url)
        try self.base.flush(url)
    }
}

/// What the watch app itself sends for one window: two clips, the second going on from the first, a note and the end.
/// The watch app's own tests print these.
nonisolated let garminGlowWindow: [Data] = {
    [
        "U0xHMQEAAQAiM/OJh75BI7mS5vIsHNkfHOTZLg0HT3mJvGiyZdH+ZBzk2S4NB095ibxosmXR/mUAAAGiFSbke/5cAAAAAgAAAAAAAAA8AFD60k9nZ1MAAgAAAAAAAAAABwAAAAAAAADKCXb9ARNPcHVzSGVhZAEBOAGAPgAAAAAAT2dnUwAAAAAAAAAAAAAHAAAAAQAAAPEtKLEBCE9wdXNU",
        "U0xHMQEEAQAiM/OJh75BI7mS5vIsHNkfHOTZLg0HT3mJvGiyZdH+ZBzk2S4NB095ibxosmXR/mUAAAGiFSbke/5cAAEAAgAAAAAAAAA8AEg8+WFnc09nZ1MAAIAHAAAAAAAABwAAAAIAAAB7JkcZAgQEeAECA3gBAgNPZ2dTAABACwAAAAAAAAcAAAADAAAA7MAszQEEeAECAw==",
        "U0xHMQFAAQAiM/OJh75BI7mS5vIsHNkfHOTZLg0HT3mJvGiyZdH+ZBzk2S4NB095ibxosmXR/mYAAAGiFSbke/5cAAAAAgAAADwAAAA8AFD60k9nZ1MAAgAAAAAAAAAACAAAAAAAAADS+TbtARNPcHVzSGVhZAEBOAGAPgAAAAAAT2dnUwAAAAAAAAAAAAAIAAAAAQAAANT+deABCE9wdXNU",
        "U0xHMQFEAQAiM/OJh75BI7mS5vIsHNkfHOTZLg0HT3mJvGiyZdH+ZBzk2S4NB095ibxosmXR/mYAAAGiFSbke/5cAAEAAgAAADwAAAA8AEjFWWFnc09nZ1MAAIAHAAAAAAAACAAAAAIAAADWRstnAgQEeAQFBngHCAlPZ2dTAABACwAAAAAAAAgAAAADAAAAiK7QMgEEeAoLDA==",
        "U0xHMQEAAgAiM/OJh75BI7mS5vIsHNkfHOTZLg0HT3mJvGiyZdH+ZBzk2S4NB095ibxosmXR/mcAAAGiFSbke/5cAAAAAQAAB9AAAAAAAG9IfXsidGV4dCI6InRoaW5raW5nIG9mIFpvZSIsImNhdGVnb3J5IjoibWluZCIsInBhcnRzIjpbIm1pbmQiLCJ0aGlua2luZyJdLCJ3b3JkIjp7ImtpbmQiOiJwZXJzb24iLCJ2YWx1ZSI6IlpvZSJ9fQ==",
        "U0xHMQEEAwAiM/OJh75BI7mS5vIsHNkfHOTZLg0HT3mJvGiyZdH+ZBzk2S4NB095ibxosmXR/mAAAAGiFSbke/5cAAAAAQAAB9AAAAAAAJDRo3siaXRlbXMiOlsiMWNlNGQ5MmUtMGQwNy00Zjc5LTg5YmMtNjhiMjY1ZDFmZTY1IiwiMWNlNGQ5MmUtMGQwNy00Zjc5LTg5YmMtNjhiMjY1ZDFmZTY2IiwiMWNlNGQ5MmUtMGQwNy00Zjc5LTg5YmMtNjhiMjY1ZDFmZTY3Il0sImR1cmF0aW9uIjoyMDAwfQ==",
    ].map { Data(base64Encoded: $0)! }
}()

nonisolated func garminGlowID(_ n: UInt8) -> Data {
    Data([n, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, n])
}

/// One message as the watch makes it. Kinds: 1 voice, 2 note, 3 the window's end, 4 hello, 5 words.
nonisolated func garminGlowMessage(
    kind: UInt8, item: UInt8 = 0, window: UInt8 = 2, part: UInt16 = 0, at: UInt32 = 0, payload: Data = Data(),
    asks: Bool = true, background: Bool = false
) -> Data {
    func big<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    var raw = Data("SLG1".utf8)
    raw.append(contentsOf: [1, (asks ? 4 : 0) | (background ? GarminSlv3Protocol.flagBgOrigin : 0), kind, 0])
    raw.append(garminGlowID(1) + garminGlowID(window) + garminGlowID(item))
    raw.append(big(Int64(1_795_651_200_123)) + big(Int16(-420)) + big(part) + big(UInt16(1)) + big(at) + big(UInt32(0)))
    raw.append(big(UInt16(payload.count)) + big(GarminSlv3Protocol.fastTag16(payload, offset: 0, length: payload.count)))
    return raw + payload
}

nonisolated func garminGlowNote(_ item: UInt8, window: UInt8 = 2, asks: Bool = true, background: Bool = false) -> Data {
    garminGlowMessage(
        kind: 2, item: item, window: window, at: UInt32(item) * 100,
        payload: Data(#"{"text":"i feel calm","category":"feel","parts":["feel","calm"]}"#.utf8), asks: asks, background: background
    )
}

/// A phone's glow inbox and its queue, with the folders a relaunch finds again.
nonisolated struct GarminGlowPhone {
    let root: URL
    let engine: TransferEngine
    let spool: GarminGlowSpool

    init(
        _ root: URL,
        disk: any TransferFileSystem = FoundationTransferFileSystem(),
        now: @escaping @Sendable () -> Date = Date.init,
        mirror: TransferStatusMirror? = nil,
        gate: (any TransferSourceGate)? = nil,
        takesOpus: @escaping TransferEngine.GlowCapability = { _ in true }
    ) {
        let engine = TransferEngine(
            spool: TransferSpool(rootURL: root.appendingPathComponent("transfers", isDirectory: true), fileSystem: disk),
            transport: TransferTransport(sessionConfiguration: makeTransferTestURLSessionConfiguration()),
            endpointResolver: TransferEndpointResolverStub(.available(TransferResolvedEndpoint(
                baseURL: URL(string: "http://127.0.0.1:7071")!, port: 7071,
                dispatchOwner: TransferDispatchOwner(
                    pairingGeneration: 1, ownerID: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!, credentialCID: "test"
                )
            ))),
            statusMirror: mirror,
            maxConcurrent: 1,
            sourceGate: gate,
            glowCapability: { _ in true },
            watchGlowCapability: { _ in true },
            opusGlowCapability: takesOpus
        )
        self.root = root
        self.engine = engine
        self.spool = GarminGlowSpool(root: root.appendingPathComponent("glow", isDirectory: true), now: now) { manifest, files in
            do { try await engine.initialize() } catch { return .wait("\(error)") }
            return await engine.takeGlow(manifest, files: files)
        }
    }

    func isSealed(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: self.root.appendingPathComponent("glow/sealed/\(id.uuidString.lowercased())").path)
    }

    /// What is under a folder of the inbox or of the queue, by path.
    func files(_ folder: String) -> [String] {
        let base = self.root.appendingPathComponent(folder)
        let found = FileManager.default.enumerator(atPath: base.path)?.allObjects as? [String] ?? []
        return found.filter {
            var isFolder: ObjCBool = false
            FileManager.default.fileExists(atPath: base.appendingPathComponent($0).path, isDirectory: &isFolder)
            return !isFolder.boolValue
        }.sorted()
    }
}

nonisolated final class GarminGlowTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        self.root = try self.scratch()
        TransferURLProtocol.reset()
    }

    override func tearDown() {
        TransferURLProtocol.reset()
        super.tearDown()
    }

    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("garmin-glow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// A glow as the shared inbox leaves it when it is ready.
    @discardableResult
    private func seal(_ root: URL, id: UUID = UUID(), parts count: Int = 2, text: String = "a", isOpus: Bool = true) throws -> UUID {
        let name = id.uuidString.lowercased()
        let folder = root.appendingPathComponent("glow/sealed/\(name)/parts", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var hash = SHA256()
        for index in 0..<count {
            let part = Data(#"{"id":"\#(name)","index":\#(index),"items":["\#(text)"]}"#.utf8)
            hash.update(data: Data(SHA256.hash(data: part)))
            try part.write(to: folder.appendingPathComponent(String(index)))
        }
        let sum = hash.finalize().map { String(format: "%02x", $0) }.joined()
        let finish = #"{"id":"\#(name)","opened_at":"2026-11-25T17:00:00.123-07:00","duration_ms":2000,"parts":\#(count),"parts_sha256":"\#(sum)"}"#
        try Data(finish.utf8).write(to: folder.appendingPathComponent("finish"))
        try Data("22222222-2222-4222-8222-222222222222".utf8).write(to: folder.appendingPathComponent("session"))
        for mark in ["watch"] + (isOpus ? ["opus"] : []) { try Data().write(to: folder.appendingPathComponent(mark)) }
        return id
    }

    /// A glow of this phone, or of an Apple Watch.
    private func glow(of device: GlowWire.Device?) throws -> (TransferManifest, [String: URL]) {
        var glow = GlowWire.Builder(id: UUID(), directory: try self.scratch())
        if device == .watch {
            try glow.appendNotes(Data(#"{"at_ms":0,"category":"feel","id":"22222222-2222-4222-8222-222222222222","parts":["feel","calm"],"text":"i feel calm","via_recent":false}"#.utf8))
        } else {
            try glow.append(GlowWire.Writing(typing_ms: [[0, 1000]], text: "hello"))
        }
        let manifest = try glow.finish(opened: Date(), timestamp: "2026-12-20T10:00:00.000-07:00", duration: 1000, device: device)
        return (manifest, glow.files)
    }

    /// A journal that takes everything. `before` sees each request first, and answers instead when it returns a status.
    private func journal(_ before: @escaping @Sendable (URLRequest, [String: Any]) -> Int? = { _, _ in nil }) {
        TransferURLProtocol.handler = { request, body in
            let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            if let status = before(request, sent) {
                return (transferTestResponse(for: request, statusCode: status), Data("{}".utf8))
            }
            var receipt: [String: Any] = ["sha256": GlowWire.digest(body)]
            for key in ["id", "index"] { receipt[key] = sent[key] }
            return (transferTestResponse(for: request, statusCode: 201), try JSONSerialization.data(withJSONObject: receipt))
        }
    }

    /// Before a glow's manifest takes its name it is on disk, and it takes the name in one step.
    private func assertManifestsAreFlushedFirst(_ disk: GarminGlowDisk, atLeast count: Int, line: UInt = #line) {
        let steps = disk.steps
        var seen = 0
        for (index, step) in steps.enumerated() where step.to?.lastPathComponent == "manifest.json" {
            seen += 1
            XCTAssertEqual(step.kind, .rename, line: line)
            guard index > 0 else { return XCTFail("no flush", line: line) }
            XCTAssertEqual(steps[index - 1].kind, .flush, line: line)
            XCTAssertEqual(steps[index - 1].from, step.from, line: line)
        }
        XCTAssertGreaterThanOrEqual(seen, count, line: line)
    }

    // MARK: - From the watch to the journal

    /// The requests are the ones the shared inbox made, and the watch is told that all of it is safe.
    @MainActor
    func testTheWatchsOwnMessagesBecomeOneGlow() async throws {
        self.journal()
        let disk = GarminGlowDisk()
        let phone = GarminGlowPhone(self.root, disk: disk)
        let link = GarminGlowLink(self.root, spool: phone.spool)
        try await phone.engine.start()

        // The same messages through the inbox alone say what has to be sent.
        let alone = GarminGlowSpool(root: self.root.appendingPathComponent("alone")) { _, _ in .wait("not here") }
        for message in garminGlowWindow { _ = await alone.receive(message) }
        let sealed = self.root.appendingPathComponent("alone/sealed")
        let name = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: sealed.path).first)
        let expected = try ["0", "1", "2", "finish"].map { try Data(contentsOf: sealed.appendingPathComponent("\(name)/parts/\($0)")) }

        for message in garminGlowWindow { await link.hear(message) }
        let standings = await phone.spool.standings(of: garminGlowWindow)
        XCTAssertEqual(standings.map(\.done), Array(repeating: true, count: garminGlowWindow.count))
        try await transferTestWaitFor("the glow is delivered", timeout: .seconds(10)) {
            await phone.engine.queuedItems.isEmpty && TransferURLProtocol.bodies.count == expected.count
        }
        await phone.engine.pause()
        XCTAssertEqual(TransferURLProtocol.bodies, expected)
        XCTAssertEqual(TransferURLProtocol.requests.map { $0.url?.lastPathComponent }, ["part", "part", "part", "finish"])
        XCTAssertEqual(
            TransferURLProtocol.requests.last?.value(forHTTPHeaderField: "X-Solstone-Glow-Session"),
            "2233f389-87be-4123-b992-e6f22c1cd91f"
        )
        XCTAssertEqual(phone.files("glow/sealed") + phone.files("glow/aside") + phone.files("glow/gone"), [])
        // Staged, committed, and once after each part.
        self.assertManifestsAreFlushedFirst(disk, atLeast: 4)

        // It arrives again from the watch, because an answer was lost. It is called safe again, and nothing is sent twice.
        for message in garminGlowWindow { await link.hear(message) }
        await link.manager.leaveGlow()
        try await link.wait("nothing is kept, and iOS's time is given back") { $0.manager.keptGlow.isEmpty && $0.tasks.isEmpty }
        let again = await phone.spool.standings(of: garminGlowWindow)
        XCTAssertEqual(again.map(\.done), Array(repeating: true, count: garminGlowWindow.count))
        XCTAssertEqual(TransferURLProtocol.bodies.count, expected.count)
    }

    func testTwelvePartsGoInOrder() async throws {
        self.journal()
        let phone = GarminGlowPhone(self.root)
        try await phone.engine.start()
        try self.seal(self.root, parts: 12)
        await phone.spool.handOn()
        try await transferTestWaitFor("the glow is delivered", timeout: .seconds(10)) {
            await phone.engine.queuedItems.isEmpty && TransferURLProtocol.bodies.count == 13
        }
        await phone.engine.pause()
        let indexes = TransferURLProtocol.bodies.map { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["index"] as? Int }
        XCTAssertEqual(indexes, (0..<12).map { $0 } + [nil])
        XCTAssertEqual(phone.files("glow"), [])
    }

    // MARK: - The hand-over

    /// Every step on disk fails once with the app still running, or is the last one before the app is killed.
    func testTheHandOverMayStopAtAnyStep() async throws {
        let disk = GarminGlowDisk()
        let whole = GarminGlowPhone(self.root, disk: disk)
        try await whole.engine.initialize()
        try self.seal(self.root)
        let before = disk.steps.count
        await whole.spool.handOn()
        let count = disk.steps.count - before
        XCTAssertEqual(whole.files("glow/sealed"), [])
        XCTAssertGreaterThan(count, 20)
        self.assertManifestsAreFlushedFirst(disk, atLeast: 2)

        var neededALaunch = 0
        for kill in [false, true] {
            for n in 0..<count {
                let what = "step \(n) \(disk.steps[before + n]), kill \(kill)"
                let root = try self.scratch()
                let disk = GarminGlowDisk()
                let first = GarminGlowPhone(root, disk: disk)
                try await first.engine.initialize()
                let id = try self.seal(root)
                disk.fail(n, kill: kill)
                await first.spool.handOn()
                XCTAssertTrue(first.isSealed(id), what)
                var queued: [UUID: TransferStoredItem] = [:]
                if !kill {
                    disk.work()
                    await first.spool.handOn()
                    queued = await first.engine.queuedItems
                    XCTAssertEqual(first.isSealed(id), queued[id] == nil, what)
                    if queued[id] == nil { neededALaunch += 1 }
                }

                let next = GarminGlowPhone(root)
                try await next.engine.initialize()
                await next.spool.handOn()
                queued = await next.engine.queuedItems
                XCTAssertEqual(queued.keys.map { $0 }, [id], what)
                XCTAssertFalse(next.isSealed(id), what)
                XCTAssertEqual(next.files("glow"), [], what)
                XCTAssertEqual(next.files("transfers").filter { $0.contains("part-") }.count, 2, what)
                if let item = queued[id] {
                    for part in item.manifest.payloadParts {
                        let bytes = try Data(contentsOf: item.directoryURL.appendingPathComponent(part.relativePath))
                        XCTAssertEqual(GlowWire.digest(bytes), part.contentHash, what)
                    }
                }
            }
        }
        // Only when the copy is in the queue's folder and its manifest there fails: the write, the flush or the rename.
        XCTAssertEqual(neededALaunch, 3)
    }

    /// The inbox's copy goes only once the queue's is on disk: its files, its folder, and the two above that.
    func testNothingIsLetGoBeforeTheQueuesCopyIsOnDisk() async throws {
        let disk = GarminGlowDisk()
        let phone = GarminGlowPhone(self.root, disk: disk)
        try await phone.engine.initialize()
        let id = try self.seal(self.root)
        await phone.spool.handOn()
        let queued = await phone.engine.queuedItems
        let item = try XCTUnwrap(queued[id]?.directoryURL)

        try self.seal(self.root, id: id)
        let before = disk.steps.count
        await phone.spool.handOn()
        XCTAssertFalse(phone.isSealed(id))
        let steps = disk.steps[before...]
        XCTAssertTrue(steps.allSatisfy { $0.kind == .flush })
        let queue = item.deletingLastPathComponent()
        let expected = ["part-0.json", "part-1.json", "finish.json", "manifest.json"].map { item.appendingPathComponent($0).path }
            + [item.path, queue.path, queue.deletingLastPathComponent().path]
        XCTAssertEqual(steps.map(\.from.path).sorted(), expected.sorted())

        for n in 0..<steps.count {
            try self.seal(self.root, id: id)
            disk.fail(n, kill: false)
            await phone.spool.handOn()
            XCTAssertTrue(phone.isSealed(id), "without flush \(n)")
        }
        disk.work()
        await phone.spool.handOn()
        XCTAssertFalse(phone.isSealed(id))
    }

    /// The disk is full for the last file of the first glow. The one behind it goes meanwhile.
    func testAGlowThatCannotBeCopiedHoldsUpNoOther() async throws {
        let disk = GarminGlowDisk()
        let phone = GarminGlowPhone(self.root, disk: disk)
        try await phone.engine.initialize()
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        for id in ids { try self.seal(self.root, id: id) }
        let trial = GarminGlowDisk()
        let other = GarminGlowPhone(try self.scratch(), disk: trial)
        try await other.engine.initialize()
        try self.seal(other.root)
        let before = trial.steps.count
        await other.spool.handOn()
        let last = try XCTUnwrap(trial.steps[before...].lastIndex { $0.kind == .copy }) - before

        disk.fail(last, kill: false)
        await phone.spool.handOn()
        XCTAssertEqual(ids.map(phone.isSealed), [true, false])
        var queued = await phone.engine.queuedItems
        XCTAssertEqual(queued.keys.map { $0 }, [ids[1]])
        XCTAssertFalse(phone.files("transfers").contains { $0.contains(ids[0].uuidString) })
        await phone.spool.handOn()
        queued = await phone.engine.queuedItems
        XCTAssertEqual(Set(queued.keys), Set(ids))
        XCTAssertEqual(phone.files("glow"), [])
    }

    /// The app was killed after it let the queue have a glow and before its own folder was gone. By the next
    /// launch some of the glow has been sent, or all of it.
    @MainActor
    func testAFolderThatIsStillThereIsTheSameGlow() async throws {
        let isDown = OSAllocatedUnfairLock(initialState: true)
        self.journal { _, sent in sent["index"] as? Int != 0 && isDown.withLock { $0 } ? 503 : nil }
        let disk = GarminGlowDisk()
        let mirror = TransferStatusMirror()
        let phone = GarminGlowPhone(self.root, disk: disk, mirror: mirror)
        try await phone.engine.start()
        let id = try self.seal(self.root)
        await phone.spool.handOn()
        try await transferTestWaitFor("its first part has arrived") {
            guard case .object(let meta)? = await phone.engine.queuedItems[id]?.manifest.meta else { return false }
            return meta["next"] == .int(1)
        }
        try self.seal(self.root, id: id)
        await phone.spool.handOn()
        XCTAssertEqual(phone.files("glow"), [])
        let queued = await phone.engine.queuedItems
        XCTAssertEqual(queued.keys.map { $0 }, [id])

        isDown.withLock { $0 = false }
        try await transferTestWaitFor("it is delivered", timeout: .seconds(20)) { await phone.engine.queuedItems.isEmpty }
        let parts: @Sendable () -> [Int] = { TransferURLProtocol.bodies.compactMap { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["index"] as? Int } }
        XCTAssertEqual(parts().filter { $0 == 0 }.count, 1)

        // The journal knows it by its id, and answers with the same receipts.
        let sent = Set(TransferURLProtocol.bodies)
        try self.seal(self.root, id: id)
        await phone.spool.handOn()
        try await transferTestWaitFor("it is delivered again", timeout: .seconds(20)) {
            await phone.engine.queuedItems.isEmpty && parts().filter { $0 == 0 }.count == 2
        }
        await phone.engine.pause()
        XCTAssertEqual(Set(TransferURLProtocol.bodies), sent)
        XCTAssertEqual(phone.files("glow"), [])
        self.assertManifestsAreFlushedFirst(disk, atLeast: 8)
    }

    /// A manifest that can't be made safe leaves the one before it, and the glow is counted once. It goes after that.
    @MainActor
    func testAManifestThatCannotBeFlushedLeavesTheOldOne() async throws {
        let disk = GarminGlowDisk()
        let state = OSAllocatedUnfairLock(initialState: 0)
        self.journal { _, sent in
            // The write that follows the first part's receipt has its flush as the second step.
            if sent["index"] as? Int == 0, state.withLock({ $0 += 1; return $0 }) == 1 { disk.fail(1, kill: false) }
            return state.withLock { $0 } < 100 && sent["index"] as? Int != 0 ? 503 : nil
        }
        let phone = GarminGlowPhone(self.root, disk: disk)
        try await phone.engine.start()
        let id = try self.seal(self.root)
        await phone.spool.handOn()
        try await transferTestWaitFor("the first part is sent again", timeout: .seconds(20)) {
            await phone.engine.kick()
            return state.withLock { $0 } == 2
        }
        let failed = try XCTUnwrap(disk.steps.indices.first { n in
            disk.steps[n].kind == .flush && disk.steps[n].from.lastPathComponent.hasPrefix(".manifest-")
                && disk.steps.indices.contains(n + 1) && disk.steps[n + 1].kind == .remove
        })
        XCTAssertEqual(disk.steps[failed + 1].from, disk.steps[failed].from)
        let queued = await phone.engine.queuedItems
        XCTAssertEqual(queued.keys.map { $0 }, [id])
        XCTAssertEqual(phone.files("transfers").filter { $0.hasSuffix("manifest.json") }.count, 1)
        state.withLock { $0 = 100 }
        try await transferTestWaitFor("it is delivered", timeout: .seconds(20)) { await phone.engine.queuedItems.isEmpty }
        await phone.engine.pause()
    }

    /// A journal that refuses a glow, and takes it when the owner sends it again.
    @MainActor
    func testARefusedGlowKeepsAWholeManifest() async throws {
        let refuses = OSAllocatedUnfairLock(initialState: true)
        self.journal { _, _ in refuses.withLock { $0 } ? 409 : nil }
        let disk = GarminGlowDisk()
        let mirror = TransferStatusMirror()
        let phone = GarminGlowPhone(self.root, disk: disk, mirror: mirror)
        let session = GlowSession(engine: phone.engine, mirror: mirror)
        try await phone.engine.start()
        let id = try self.seal(self.root)
        await phone.spool.handOn()
        try await transferTestWaitFor("it is refused") { await session.attentionIDs() == [id] }
        // Its folder is still there: it is the same one, and stays where it is.
        try self.seal(self.root, id: id)
        await phone.spool.handOn()
        XCTAssertEqual(phone.files("glow"), [])
        let stuck = await session.attentionIDs()
        XCTAssertEqual(stuck, [id])
        refuses.withLock { $0 = false }
        await session.retryAttention()
        try await transferTestWaitFor("it is delivered", timeout: .seconds(20)) { await phone.engine.itemSnapshots(sourceKey: "glow").isEmpty }
        await phone.engine.pause()
        // Staged, committed, into attention, back, and after each part.
        self.assertManifestsAreFlushedFirst(disk, atLeast: 6)
    }

    func testAFileThatCannotBeReadWaits() async throws {
        let phone = GarminGlowPhone(self.root)
        let id = try self.seal(self.root)
        let part = self.root.appendingPathComponent("glow/sealed/\(id.uuidString.lowercased())/parts/1")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: part.path)
        await phone.spool.handOn()
        var queued = await phone.engine.queuedItems
        XCTAssertTrue(queued.isEmpty)
        XCTAssertTrue(phone.isSealed(id))
        let kept = await phone.spool.kept()
        XCTAssertEqual(kept.pieces.map(\.isDamaged), [false])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: part.path)
        await phone.spool.handOn()
        queued = await phone.engine.queuedItems
        XCTAssertNotNil(queued[id])
        let after = await phone.spool.kept()
        XCTAssertTrue(after.isEmpty)
    }

    func testWhatIsNotTheGlowItNamesIsSetAside() async throws {
        let phone = GarminGlowPhone(self.root)
        let changed = try self.seal(self.root)
        let short = try self.seal(self.root)
        let sealed = self.root.appendingPathComponent("glow/sealed")
        try Data("{}".utf8).write(to: sealed.appendingPathComponent("\(changed.uuidString.lowercased())/parts/0"))
        try FileManager.default.removeItem(at: sealed.appendingPathComponent("\(short.uuidString.lowercased())/parts/1"))
        await phone.spool.handOn()
        let queued = await phone.engine.queuedItems
        XCTAssertTrue(queued.isEmpty)
        XCTAssertEqual(phone.files("glow/sealed"), [])
        let kept = await phone.spool.kept()
        XCTAssertEqual(kept.pieces.map(\.isDamaged), [true, true])
        XCTAssertGreaterThan(kept.pieces[0].bytes, 100)

        await phone.spool.delete(kept.pieces[0])
        var left = await phone.spool.kept()
        XCTAssertEqual(left.pieces, [kept.pieces[1]])
        await phone.spool.delete(kept.pieces[1])
        left = await phone.spool.kept()
        XCTAssertTrue(left.isEmpty)
    }

    func testAnotherGlowWithTheSameIDLeavesTheFirstAlone() async throws {
        let phone = GarminGlowPhone(self.root)
        let id = try self.seal(self.root)
        await phone.spool.handOn()
        let first = await phone.engine.queuedItems[id]
        // The queue orders by when it was opened, to the second: 2026-11-25T17:00:00.123-07:00.
        XCTAssertEqual(try XCTUnwrap(first).manifest.createdAt.timeIntervalSince1970, 1_795_651_200)
        for _ in 0..<2 { // the second time it is there already
            try self.seal(self.root, id: id, text: "b")
            await phone.spool.handOn()
            XCTAssertFalse(phone.isSealed(id))
            let kept = await phone.spool.kept()
            XCTAssertEqual(kept.pieces.count, 1)
        }
        let queued = await phone.engine.queuedItems
        XCTAssertEqual(queued[id], first)
        XCTAssertEqual(phone.files("glow/aside").count, 6)
    }

    func testAGlowTheOwnerRemovedStaysRemoved() async throws {
        let phone = GarminGlowPhone(self.root)
        let id = try self.seal(self.root)
        await phone.spool.handOn()
        let isDropped = await phone.engine.drop(itemID: id)
        XCTAssertTrue(isDropped)
        try self.seal(self.root, id: id)
        await phone.spool.handOn()
        let queued = await phone.engine.queuedItems
        XCTAssertNil(queued[id])
        XCTAssertEqual(phone.files("glow"), [])
    }

    /// Its last word never came. With the first message a day later it goes, on a phone nobody has opened.
    func testAWindowWithoutItsEndLeavesADayLater() async throws {
        let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_795_660_000))
        let phone = GarminGlowPhone(self.root, now: { now.withLock { $0 } })
        _ = await phone.spool.receive(garminGlowNote(1))
        await phone.spool.leave()
        var kept = await phone.spool.kept()
        XCTAssertTrue(kept.isUnfinished && kept.pieces.isEmpty)
        var isDue = await phone.spool.isLeaveDue
        XCTAssertFalse(isDue)

        now.withLock { $0 += 25 * 3600 }
        isDue = await phone.spool.isLeaveDue
        XCTAssertTrue(isDue)
        await phone.spool.leave()
        let queued = await phone.engine.queuedItems
        XCTAssertEqual(queued.count, 1)
        kept = await phone.spool.kept()
        XCTAssertTrue(kept.isEmpty)
    }

    // MARK: - Sending

    /// A journal that doesn't take a Garmin watch's sound holds that glow, and only that one.
    @MainActor
    func testAGlowWithSoundWaitsForAJournalThatTakesIt() async throws {
        let takesOpus = OSAllocatedUnfairLock(initialState: false)
        let stopsAfterAPart = OSAllocatedUnfairLock(initialState: true)
        let garmin = try self.seal(self.root)
        let name = garmin.uuidString.lowercased()
        self.journal { _, sent in
            guard sent["id"] as? String == name, sent["index"] as? Int == 0 else { return nil }
            if stopsAfterAPart.withLock({ $0 }) { takesOpus.withLock { $0 = false } }
            return nil
        }
        let read: @Sendable (TransferResolvedEndpoint) async -> JournalStatusReport = { _ in
            .read(version: "2.1.0", capabilities: ["glow", "glow_watch"] + (takesOpus.withLock { $0 } ? ["glow_opus"] : []))
        }
        func start() async throws -> (GarminGlowPhone, GlowSession, SourceCapabilityGate) {
            let mirror = TransferStatusMirror()
            let opus = SourceCapabilityGate(sourceKey: "glow", capability: "glow_opus", read: read, retryDelay: .milliseconds(100))
            let watch = SourceCapabilityGate(sourceKey: "glow", capability: "glow_watch", read: read)
            let calendar = CalendarTransfer.makeGate(read: { _ in .read(version: "2.1.0", capabilities: ["glow"]) })
            let phone = GarminGlowPhone(
                self.root, mirror: mirror,
                gate: SafariBrowserSourceGate(calendar: calendar, watchGlow: watch, opusGlow: opus),
                takesOpus: { _ in takesOpus.withLock { $0 } }
            )
            let session = GlowSession(engine: phone.engine, mirror: mirror)
            await opus.connect(
                wake: { await phone.engine.kick() },
                publish: { capability in Task { @MainActor in session.noteOpusGlowCapability(capability) } }
            )
            await watch.connect(
                wake: { await phone.engine.kick() },
                publish: { capability in Task { @MainActor in session.noteWatchGlowCapability(capability) } }
            )
            try await phone.engine.start()
            return (phone, session, opus)
        }

        // Before its first part. An Apple Watch's glow and a phone's behind it go.
        let (phone, session, gate) = try await start()
        await phone.spool.handOn()
        for device in [GlowWire.Device.watch, nil] {
            let (manifest, files) = try self.glow(of: device)
            _ = try await phone.engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: files)
        }
        try await transferTestWaitFor("the others are delivered", timeout: .seconds(10)) {
            await phone.engine.queuedItems.keys.map { $0 } == [garmin]
        }
        try await transferTestWaitFor("one waits for a newer journal") { await MainActor.run { session.unsendableCount == 1 } }
        XCTAssertFalse(TransferURLProtocol.bodies.contains { String(decoding: $0, as: UTF8.self).contains(name) })

        // The journal is updated, and between two parts it is an older one again.
        takesOpus.withLock { $0 = true }
        await gate.journalChanged(identity: "journal", version: "2.2.0")
        try await transferTestWaitFor("the first part is taken, and the next one waits", timeout: .seconds(10)) {
            guard case .object(let meta)? = await phone.engine.queuedItems[garmin]?.manifest.meta else { return false }
            return meta["next"] == .int(1) && meta["codec"] == .string("opus")
        }
        try await Task.sleep(for: .milliseconds(300))
        await phone.engine.pause()
        let sent = { TransferURLProtocol.bodies.filter { String(decoding: $0, as: UTF8.self).contains(name) }.count }
        XCTAssertEqual(sent(), 1)

        // After a restart too, until the journal takes it. Then it goes without another one.
        let (again, counted, second) = try await start()
        try await transferTestWaitFor("it still waits") { await MainActor.run { counted.unsendableCount == 1 } }
        XCTAssertEqual(sent(), 1)
        stopsAfterAPart.withLock { $0 = false }
        takesOpus.withLock { $0 = true }
        await second.journalChanged(identity: "journal", version: "2.2.1")
        try await transferTestWaitFor("it is delivered", timeout: .seconds(20)) { await again.engine.queuedItems.isEmpty }
        await again.engine.pause()
        XCTAssertEqual(sent(), 3)
    }

    /// What a journal can't take yet is counted as held: a Garmin's sound, or all that comes from a watch.
    @MainActor
    func testWhatTheJournalCannotTakeIsHeld() async throws {
        let mirror = TransferStatusMirror()
        let phone = GarminGlowPhone(self.root, mirror: mirror)
        let session = GlowSession(engine: phone.engine, mirror: mirror)
        try self.seal(self.root)
        await phone.spool.handOn()
        for device in [GlowWire.Device.watch, nil] {
            let (manifest, files) = try self.glow(of: device)
            _ = try await phone.engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: files)
        }
        try await transferTestWaitFor("all three wait") { await MainActor.run { session.pendingCount == 3 } }
        XCTAssertEqual(session.unsendableCount, 0)
        session.noteOpusGlowCapability(.notListed)
        XCTAssertEqual(session.unsendableCount, 1)
        session.noteWatchGlowCapability(.notListed)
        XCTAssertEqual(session.unsendableCount, 2)
    }

    /// A glow from the phone is staged and committed the same way, so it may stop at any step as well.
    func testAPhoneGlowMayStopAtAnyStep() async throws {
        let (manifest, files) = try self.glow(of: nil)
        for n in 0..<60 {
            let root = try self.scratch()
            let disk = GarminGlowDisk()
            let phone = GarminGlowPhone(root, disk: disk)
            try await phone.engine.initialize()
            disk.fail(n, kill: false)
            let first = try? await phone.engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: files)
            disk.work()
            if first == nil {
                let again = try? await phone.engine.enqueueIfAbsent(manifest: manifest, payloadFileURLs: files)
                XCTAssertNotNil(again, "after step \(n)")
            }
            self.assertManifestsAreFlushedFirst(disk, atLeast: 1)
            let next = GarminGlowPhone(root)
            try await next.engine.initialize()
            let queued = await next.engine.queuedItems
            XCTAssertEqual(queued.keys.map { $0 }, [manifest.itemID], "after step \(n)")
            XCTAssertEqual(next.files("transfers").filter { $0.contains("part-") }.count, 1, "after step \(n)")
            if first != nil {
                XCTAssertGreaterThan(n, 10)
                return
            }
        }
        XCTFail("never taken")
    }

    /// The flush the app ships runs on a real file and a real folder, and says so when it can't.
    func testTheFlushIsReal() throws {
        let file = self.root.appendingPathComponent("file")
        try Data("a".utf8).write(to: file)
        try FoundationTransferFileSystem().flush(file)
        try FoundationTransferFileSystem().flush(self.root)
        XCTAssertThrowsError(try FoundationTransferFileSystem().flush(self.root.appendingPathComponent("nothing")))
    }
}
