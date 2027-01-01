// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import UniformTypeIdentifiers
import WebKit
import XCTest

@MainActor
final class JournalImportHostTests: XCTestCase {
    private let entryURL = URL(string: "http://127.0.0.1:54321/")!
    private let documentID = UUID().uuidString.lowercased()

    // The conformance kit's own cases (contracts/journal-web-host/conformance/cases.json).
    private let pickCase: [String: Any] = [
        "type": "import.pick", "id": "pick-1", "area": "quick", "accept": [".txt", "text/plain"],
        "multiple": true, "future": ["ignore": true],
        "context": ["setting": "host conformance", "future": ["preserve": true]],
    ]

    func testUnknownTypeIsUnsupportedWithItsID() async throws {
        let host = try self.makeHost(FakeImportIntake())
        let reply = try await self.send(["type": "future.example", "id": "unknown-1", "future": 1], to: host)
        XCTAssertEqual(reply["type"] as? String, "unsupported")
        XCTAssertEqual(reply["id"] as? String, "unknown-1")
    }

    func testInvalidPickIsRefused() async throws {
        let host = try self.makeHost(FakeImportIntake())
        let invalid: [String: Any] = ["type": "import.pick", "id": "invalid-1", "area": "quick", "multiple": true, "accept": [], "context": []]
        let reply = try await self.send(invalid, to: host)
        XCTAssertEqual(reply["outcome"] as? String, "refused")
        XCTAssertEqual(reply["id"] as? String, "invalid-1")
        XCTAssertEqual(reply["type"] as? String, "import.reply")
    }

    func testOverlappingPickIsBusyAndADismissedPickerIsCancelled() async throws {
        var presented: UIDocumentPickerViewController?
        let host = try self.makeHost(FakeImportIntake()) { presented = $0 as? UIDocumentPickerViewController; return true }
        var cancelCase = self.pickCase
        cancelCase["id"] = "cancel-1"
        let cancelPacket = try self.packet(cancelCase)
        let pending = Task { try await host.handle(packet: cancelPacket).get() }
        while presented == nil { await Task.yield() }

        var overlap = self.pickCase
        overlap["id"] = "overlap-1"
        let busy = try await self.send(overlap, to: host)
        XCTAssertEqual(busy["outcome"] as? String, "busy")
        XCTAssertEqual(busy["id"] as? String, "overlap-1")

        host.documentPickerWasCancelled(try XCTUnwrap(presented))
        let cancelled = try self.object(try await pending.value)
        XCTAssertEqual(cancelled["outcome"] as? String, "cancelled")
        XCTAssertEqual(cancelled["id"] as? String, "cancel-1")
    }

    /// The page is kept when its view goes, and what was open over the view goes without a word.
    func testAPickerOpenAsThePageIsPutAwayIsOverAndTheNextOneOpens() async throws {
        var presented: [UIDocumentPickerViewController] = []
        let host = try self.makeHost(FakeImportIntake()) { ($0 as? UIDocumentPickerViewController).map { presented.append($0) } != nil }
        for turn in 1...2 {
            var pick = self.pickCase
            pick["id"] = "pick-\(turn)"
            let packet = try self.packet(pick)
            let pending = Task { try await host.handle(packet: packet).get() }
            for _ in 0..<200 where presented.count < turn { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(presented.count, turn, "the page could ask for no more files")
            host.presentationEnded()
            let reply = try self.object(try await pending.value)
            XCTAssertEqual(reply["outcome"] as? String, "cancelled")
            XCTAssertEqual(reply["id"] as? String, "pick-\(turn)")
        }
        // With nothing open there is nothing to end.
        host.presentationEnded()
    }

    /// Nobody has asked for the page yet.
    func testAPageBeingPreparedCanOpenNothing() async throws {
        var presented = 0
        let host = try self.makeHost(FakeImportIntake()) { _ in presented += 1; return true }
        let continuity = JournalContinuity(visibility: .preparing, availability: .available)
        host.continuity = continuity
        for type in ["import.pick", "tile.open"] {
            var message = self.pickCase
            message["type"] = type
            message["tileId"] = "sample"
            let answer = await host.handle(packet: try self.packet(message))
            XCTAssertEqual(answer, .failure(.init(message: "unavailable")), type)
        }
        XCTAssertEqual(presented, 0)
    }

    /// The owner has closed it, or left the app. What it was doing can still be followed and ended.
    func testAPageThatIsPutAwayCanOpenNothing() async throws {
        var presented = 0
        let host = try XCTUnwrap(JournalImportHost(
            entryURL: self.entryURL, intake: FakeImportIntake(), presentPicker: { _ in presented += 1; return false },
            exportTransferManager: JournalExportTransferManager(platformName: "ios")
        ))
        let continuity = JournalContinuity(visibility: .visible, availability: .available)
        host.continuity = continuity
        var tiles = 0
        host.openTileAction = { _, _ in tiles += 1; return .opened }
        let auth = try XCTUnwrap(host.authHost).contract
        let export = try XCTUnwrap(host.exportHost).contract
        let refused = Result<String, JournalImportHost.Refusal>.failure(.init(message: "unavailable"))
        func ask(_ type: String) async throws -> Result<String, JournalImportHost.Refusal> {
            var message = self.pickCase
            message["type"] = type
            message["tileId"] = "sample"
            message["item"] = UUID().uuidString.lowercased()
            return await host.handle(packet: try self.packet(message))
        }
        continuity.show(as: .hidden)
        for type in [
            "import.pick", "tile.open", auth.prepare,
            export.start, export.resume, export.pause, export.reveal,
        ] {
            let answer = try await ask(type)
            XCTAssertEqual(answer, refused, type)
        }
        XCTAssertEqual(presented, 0)
        XCTAssertEqual(tiles, 0)
        for type in ["host.ready", "host.status", "tile.covered", auth.cancel, export.status, export.cancel, export.deviceSpace] {
            let answer = try await ask(type)
            XCTAssertNotEqual(answer, refused, type)
        }

        // A sign-in begun in the open journal gets the answer its page knows for one that isn't opened.
        func begin(_ id: String) async throws -> [String: Any] {
            try await self.send([
                "type": auth.prepare, "id": id,
                "preferences": [["mode": "custom_scheme", "uri": "solstone://oauth/callback"]],
            ], to: host)
        }
        continuity.show(as: .visible)
        let prepared = try await begin("sign-in")
        XCTAssertEqual(prepared["outcome"] as? String, "ready", "it can't open anything in the open journal either")
        continuity.show(as: .hidden)
        let answer = await host.handle(packet: try self.packet([
            "type": auth.authorize, "id": "sign-in-2", "session_id": prepared["session_id"] as? String ?? "",
            "authorize_url": "https://example.test/authorize", "expected_state": "made_up_state",
        ]))
        guard case .success(let json) = answer else { return XCTFail("the page got an error and no answer") }
        let reply = try self.object(json)
        XCTAssertEqual(reply["type"] as? String, auth.result)
        XCTAssertEqual(reply["id"] as? String, "sign-in-2")
        XCTAssertEqual(reply["outcome"] as? String, "refused")
    }

    func testPickerAndDropAccountForEveryExcessName() async throws {
        let names = (1...365).map { "\(String(repeating: "n", count: 190))-\($0).txt" }
        for dropping in [false, true] {
            let intake = FakeImportIntake()
            var presented: UIDocumentPickerViewController?
            let reply: [String: Any]
            if dropping {
                intake.readDeliveredBytes = true
                let (view, host) = try self.makeWebView(intake: intake)
                defer { host.teardown(controller: view.configuration.userContentController) }
                _ = try await self.send(["type": "host.ready"], to: host)
                let providers = names.map { name in
                    let provider = NSItemProvider()
                    provider.suggestedName = "private/" + name
                    return provider
                }
                let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
                let bytes = Data("test".utf8)
                try bytes.write(to: source)
                defer { try? FileManager.default.removeItem(at: source) }
                let overLimit = SyncFlag()
                for index in [0, 64] {
                    providers[index].registerFileRepresentation(
                        forTypeIdentifier: UTType.plainText.identifier, fileOptions: [], visibility: .all
                    ) { completion in
                        if index == 64 { overLimit.set() }
                        completion(source, false, nil)
                        return nil
                    }
                }
                var pick = self.pickCase
                pick["drop"] = try XCTUnwrap(host.offerDrop(providers))
                reply = try await self.send(pick, to: host)
                XCTAssertEqual(intake.deliveredPayloads, [bytes])
                XCTAssertEqual(try Data(contentsOf: source), bytes)
                XCTAssertFalse(overLimit.isSet)
            } else {
                let host = try self.makeHost(intake) { presented = $0 as? UIDocumentPickerViewController; return true }
                let packet = try self.packet(self.pickCase)
                let pending = Task { try await host.handle(packet: packet).get() }
                for _ in 0..<100 where presented == nil { await Task.yield() }
                let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                host.documentPicker(try XCTUnwrap(presented), didPickDocumentsAt: names.map { root.appendingPathComponent($0) })
                reply = try self.object(try await pending.value)
                XCTAssertEqual(intake.issued.count, 64)
            }
            let refused = try XCTUnwrap(reply["refused"] as? [[String: String]])
            XCTAssertEqual(refused.count, dropping ? names.count - 1 : names.count - 64)
            XCTAssertEqual(refused.last?["name"], names.last)
            let overflow = refused.suffix(301)
            XCTAssertEqual(overflow.compactMap { $0["name"] }, Array(names.dropFirst(64)))
            XCTAssertTrue(overflow.allSatisfy { $0["reason"] == AppStrings.ios_share_toomanyfiles("64") })
            XCTAssertTrue(refused.allSatisfy { $0["reason"]?.isEmpty == false && $0["name"]?.contains("/") == false })
        }
    }

    func testPickedFilesQueueWithTheirNamesAreaAndWholeContext() async throws {
        let intake = FakeImportIntake()
        var presented: UIDocumentPickerViewController?
        let host = try self.makeHost(intake) { presented = $0 as? UIDocumentPickerViewController; return true }
        let pickPacket = try self.packet(self.pickCase)
        let pending = Task { try await host.handle(packet: pickPacket).get() }
        while presented == nil { await Task.yield() }
        let picker = try XCTUnwrap(presented)
        XCTAssertTrue(picker.allowsMultipleSelection)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sample = directory.appendingPathComponent("sample.txt")
        try Data("sample \(UUID())".utf8).write(to: sample)
        host.documentPicker(picker, didPickDocumentsAt: [sample])

        let reply = try self.object(try await pending.value)
        XCTAssertEqual(reply["outcome"] as? String, "queued")
        let items = try XCTUnwrap(reply["items"] as? [[String: Any]])
        XCTAssertEqual(items.first?["name"] as? String, "sample.txt")
        XCTAssertEqual(items.first?["item"] as? String, ShareImportStore.itemIDString(intake.issued[0]))
        XCTAssertEqual(intake.names, [["sample.txt"]])
        let handoff = try XCTUnwrap(intake.handoffs.first)
        XCTAssertEqual(handoff.area, "quick")
        let context = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(handoff.context.utf8)) as? NSDictionary)
        XCTAssertEqual(context, ["setting": "host conformance", "future": ["preserve": true]] as NSDictionary)
        // The picker's copy is released once the queue holds its own.
        XCTAssertFalse(FileManager.default.fileExists(atPath: sample.path))
    }

    func testStatusReportsTheQueueItemsStateAndRow() async throws {
        let intake = FakeImportIntake()
        let item = UUID()
        intake.states[item] = .delivered(importID: "20261120_190754")
        let host = try self.makeHost(intake)
        let reply = try await self.send(["type": "host.status", "item": item.uuidString.lowercased()], to: host)
        XCTAssertEqual(reply["state"] as? String, "delivered")
        XCTAssertEqual(reply["import_id"] as? String, "20261120_190754")
        let unknown = try await self.send(["type": "host.status", "item": UUID().uuidString], to: host)
        XCTAssertEqual(unknown["state"] as? String, "gone")
    }

    func testADropTokenTheAppNeverIssuedIsRefused() async throws {
        var presented = false
        let host = try self.makeHost(FakeImportIntake()) { _ in presented = true; return true }
        var drop = self.pickCase
        drop["drop"] = "not-issued"
        let reply = try await self.send(drop, to: host)
        XCTAssertEqual(reply["outcome"] as? String, "refused")
        XCTAssertFalse(presented)
    }

    /// UIKit only guarantees cross-process item-provider grants while `performDrop` is running, so
    /// `offerDrop` must request file representations immediately and keep its staged copy until
    /// `pick` finishes intake, then remove the temporary staging directory.
    func testOfferDropStagesImmediatelyAndCleansUpAfterPick() async throws {
        let intake = FakeImportIntake()
        intake.readDeliveredBytes = true
        let (webView, host) = try self.makeWebView(intake: intake)
        defer { host.teardown(controller: webView.configuration.userContentController) }
        _ = try await self.send(["type": "host.ready"], to: host)

        let sourceDir = FileManager.default.temporaryDirectory.appendingPathComponent("drop-src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let sourceFile = sourceDir.appendingPathComponent("notes.txt")
        let payload = Data("dropped payload \(UUID())".utf8)
        try payload.write(to: sourceFile)

        let requestedBox = SyncFlag()
        let provider = NSItemProvider()
        provider.suggestedName = "notes"
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.plainText.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            requestedBox.set()
            completion(sourceFile, false, nil)
            return nil
        }

        let token = try XCTUnwrap(host.offerDrop([provider]))
        XCTAssertTrue(requestedBox.isSet, "drop provider must be requested synchronously inside performDrop")

        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent("journal-drop-\(token)", isDirectory: true)
        var dropPick = self.pickCase
        dropPick["drop"] = token
        let reply = try await self.send(dropPick, to: host)
        XCTAssertEqual(reply["outcome"] as? String, "queued")
        let items = try XCTUnwrap(reply["items"] as? [[String: Any]])
        XCTAssertEqual(items.first?["name"] as? String, "notes.txt")
        XCTAssertEqual(intake.names, [["notes.txt"]])
        XCTAssertEqual(intake.deliveredPayloads, [payload])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path), "staging directory must be removed after intake")
    }

    func testOfferDropRefusesOverFourGiBFileBeforeStagingCopy() async throws {
        let intake = FakeImportIntake()
        let (webView, host) = try self.makeWebView(intake: intake)
        defer { host.teardown(controller: webView.configuration.userContentController) }
        _ = try await self.send(["type": "host.ready"], to: host)

        let sourceDir = FileManager.default.temporaryDirectory.appendingPathComponent("drop-oversized-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let sourceFile = sourceDir.appendingPathComponent("huge.zip")
        _ = FileManager.default.createFile(atPath: sourceFile.path, contents: Data())
        let handle = try FileHandle(forWritingTo: sourceFile)
        try handle.truncate(atOffset: UInt64(ShareImportFileSink.maxFileBytes + 1))
        try handle.close()

        let provider = NSItemProvider()
        provider.suggestedName = "huge.zip"
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.zip.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(sourceFile, false, nil)
            return nil
        }

        let token = try XCTUnwrap(host.offerDrop([provider]))
        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent("journal-drop-\(token)", isDirectory: true)
        var dropPick = self.pickCase
        dropPick["drop"] = token
        let reply = try await self.send(dropPick, to: host)

        XCTAssertEqual(reply["outcome"] as? String, "refused")
        let refused = try XCTUnwrap(reply["refused"] as? [[String: Any]])
        XCTAssertEqual(refused.count, 1)
        XCTAssertEqual(refused.first?["name"] as? String, "huge.zip")
        XCTAssertEqual(refused.first?["reason"] as? String, ShareImportFailure.tooLarge.message)
        XCTAssertTrue(intake.names.isEmpty, "oversized drop must be refused before staging or queue intake")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
    }

    func testAbandonedDropCleansUpStagedDirectoryOnDocumentChange() async throws {
        let intake = FakeImportIntake()
        let (webView, host) = try self.makeWebView(intake: intake)
        defer { host.teardown(controller: webView.configuration.userContentController) }
        _ = try await self.send(["type": "host.ready"], to: host)

        let sourceDir = FileManager.default.temporaryDirectory.appendingPathComponent("drop-abandon-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let sourceFile = sourceDir.appendingPathComponent("abandoned.txt")
        try Data("temporary".utf8).write(to: sourceFile)

        let provider = try XCTUnwrap(NSItemProvider(contentsOf: sourceFile))
        let token = try XCTUnwrap(host.offerDrop([provider]))
        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent("journal-drop-\(token)", isDirectory: true)

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !FileManager.default.fileExists(atPath: stagingDir.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingDir.path))

        // Navigating to a new document abandons the pending drop and deletes its staged copy.
        let nextDocPacket = try JSONSerialization.data(withJSONObject: [
            "documentId": UUID().uuidString.lowercased(),
            "message": ["type": "host.ready"],
        ])
        _ = try await host.handle(packet: String(decoding: nextDocPacket, as: UTF8.self)).get()
        // The folder is there before the copy is. A copy still being made is deleted once it is done.
        let gone = Date().addingTimeInterval(5)
        while Date() < gone, FileManager.default.fileExists(atPath: stagingDir.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
    }

    func testDropInteractionMovesAfterWebKitDropInteractionOnReady() async throws {
        let intake = FakeImportIntake()
        let (webView, host) = try self.makeWebView(intake: intake)
        defer { host.teardown(controller: webView.configuration.userContentController) }

        let target = webView.scrollView.subviews.first {
            String(describing: type(of: $0)).contains("WKContentView")
        } ?? webView
        let siblingDelegate = DummyDropDelegate()
        let sibling = UIDropInteraction(delegate: siblingDelegate)
        target.addInteraction(sibling)
        defer { target.removeInteraction(sibling) }

        // Before host.ready, the sibling drop interaction sits after the host's interaction.
        let beforeHostIdx = try XCTUnwrap(target.interactions.firstIndex { ($0 as? UIDropInteraction)?.delegate === host })
        let beforeSiblingIdx = try XCTUnwrap(target.interactions.firstIndex { $0 === sibling })
        XCTAssertLessThan(beforeHostIdx, beforeSiblingIdx)

        _ = try await self.send(["type": "host.ready"], to: host)

        let afterHostIdx = try XCTUnwrap(target.interactions.firstIndex { ($0 as? UIDropInteraction)?.delegate === host })
        let afterSiblingIdx = try XCTUnwrap(target.interactions.firstIndex { $0 === sibling })
        XCTAssertGreaterThan(afterHostIdx, afterSiblingIdx)
    }

    func testStagedDropFilenamePreservesExtensionAndStripsTraversal() {
        let pdfURL = URL(fileURLWithPath: "/tmp/source/quarterly.pdf")
        XCTAssertEqual(JournalDropStaging.stagedFilename(suggestedName: "quarterly", sourceURL: pdfURL, fallbackIndex: 0), "quarterly.pdf")
        XCTAssertEqual(JournalDropStaging.stagedFilename(suggestedName: "custom.zip", sourceURL: pdfURL, fallbackIndex: 0), "custom.zip")
        XCTAssertEqual(JournalDropStaging.stagedFilename(suggestedName: "../escape.txt", sourceURL: pdfURL, fallbackIndex: 0), "escape.txt")
        XCTAssertEqual(JournalDropStaging.stagedFilename(suggestedName: nil, sourceURL: pdfURL, fallbackIndex: 2), "quarterly.pdf")
    }

    func testPickerTypesFollowThePagesFilters() {
        XCTAssertEqual(JournalImportHost.contentTypes(accept: [".txt", "text/plain"]), [.plainText])
        XCTAssertEqual(JournalImportHost.contentTypes(accept: [".zip", "application/zip", "image/*"]), [.zip, .image])
        XCTAssertEqual(JournalImportHost.contentTypes(accept: []), [.item])
        XCTAssertEqual(JournalImportHost.contentTypes(accept: ["nonsense"]), [.item])
    }

    /// Run in a real web view: the journal's top document gets the capability, an embedded
    /// document gets none and is refused if it calls the handler itself, and a page on another
    /// origin gets nothing.
    func testTheCapabilityLivesOnlyInTheJournalsTopDocument() async throws {
        let intake = FakeImportIntake()
        let (webView, host) = try self.makeWebView(intake: intake)
        defer { host.teardown(controller: webView.configuration.userContentController) }
        try await self.load(
            #"<!doctype html><title>journal</title><iframe srcdoc="<p>frame</p>"></iframe>"#,
            baseURL: self.entryURL,
            in: webView
        )

        let version = try await webView.evaluateJavaScript("window.solstoneJournalHost.version") as? Int
        XCTAssertEqual(version, 2)
        let types = try await webView.evaluateJavaScript("window.solstoneJournalHost.types.join()") as? String
        XCTAssertEqual(types, "import.pick,auth.prepare,auth.authorize,auth.cancel")
        let unsupported = try await webView.callAsyncJavaScript(
            "return JSON.stringify(await window.solstoneJournalHost.send({type:'future.example', id:'unknown-1'}))",
            contentWorld: .page
        ) as? String
        XCTAssertEqual(unsupported, #"{"type":"unsupported","id":"unknown-1"}"#)
        let mainFrame = try await webView.callAsyncJavaScript(
            "return await window.webkit.messageHandlers.journalImport.postMessage(JSON.stringify({documentId: crypto.randomUUID(), message: {type: 'host.status', item: 'x'}}))",
            contentWorld: .page
        ) as? String
        XCTAssertEqual(mainFrame, #"{"state":"gone"}"#)

        let inFrame = try await webView.evaluateJavaScript("typeof document.querySelector('iframe').contentWindow.solstoneJournalHost") as? String
        XCTAssertEqual(inFrame, "undefined")
        let frameCall = try await webView.callAsyncJavaScript(
            """
            const frame = document.querySelector('iframe').contentWindow;
            try {
              await frame.webkit.messageHandlers.journalImport.postMessage(JSON.stringify({documentId: frame.crypto.randomUUID(), message: {type: 'host.status', item: 'x'}}));
              return 'answered';
            } catch (error) { return 'refused'; }
            """,
            contentWorld: .page
        ) as? String
        XCTAssertEqual(frameCall, "refused")

        let (other, otherHost) = try self.makeWebView(intake: intake)
        defer { otherHost.teardown(controller: other.configuration.userContentController) }
        try await self.load("<!doctype html><title>elsewhere</title>", baseURL: URL(string: "http://127.0.0.1:54322/")!, in: other)
        let otherOrigin = try await other.evaluateJavaScript("typeof window.solstoneJournalHost") as? String
        XCTAssertEqual(otherOrigin, "undefined")
        let elsewhere = try await other.callAsyncJavaScript(
            """
            try {
              await window.webkit.messageHandlers.journalImport.postMessage(JSON.stringify({documentId: crypto.randomUUID(), message: {type: 'host.status', item: 'x'}}));
              return 'answered';
            } catch (error) { return 'refused'; }
            """,
            contentWorld: .page
        ) as? String
        XCTAssertEqual(elsewhere, "refused")
    }

    /// A journal page as a tile sees it: it counts how often it is told that it is in use.
    private func pageUnderATile(_ dashboard: DashboardAdmission) async throws -> (WKWebView, JournalImportHost) {
        let (web, host) = try makeWebView(intake: FakeImportIntake(), dashboard: dashboard)
        try await load("<title>journal</title><script>window.used=0;window.solDashboardLock = {deviceUnlockVersion:1,deviceState: () => {},deviceScreenLocked: () => {},deviceActivity: () => window.used++}</script>",
                       baseURL: entryURL, in: web)
        _ = try await web.callAsyncJavaScript("""
            await solstoneJournalHost.send({type:'dashboardLock.policy', id:'p', version:1, pinEnabled:false, timeoutSeconds:300});
            """, contentWorld: .page)
        return (web, host)
    }

    private func used(_ web: WKWebView) async throws -> Int? { try await web.evaluateJavaScript("window.used") as? Int }

    func testUsingTheTileOnTopCountsAsUsingAnUnlockedPage() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pref = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await pref.setEnabled(true)
        let dashboard = DashboardAdmission(preference: pref)
        let (web, host) = try await self.pageUnderATile(dashboard)
        defer { host.teardown(controller: web.configuration.userContentController) }

        let start = ContinuousClock.now
        host.tileUsed(at: start)
        let locked = try await used(web)
        XCTAssertEqual(locked, 0, "a locked page was told of a tile")

        await dashboard.unlock()
        for later in [0, 200, 499, 500, 900] { host.tileUsed(at: start + .milliseconds(later)) }
        let open = try await used(web)
        XCTAssertEqual(open, 2, "twice a second at most")

        dashboard.revoke()
        host.tileUsed(at: start + .seconds(5))
        let lockedAgain = try await used(web)
        XCTAssertEqual(lockedAgain, 2)
    }

    func testATileTellsOnlyTheJournalInItsOwnWindow() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pref = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await pref.setEnabled(true)
        let opener = WebTileOpener.shared
        let config = opener.config
        opener.config = nil
        let navs = [ShellNavModel(), ShellNavModel()], keepers = [JournalPageKeeper(), JournalPageKeeper()]
        var pages: [(WKWebView, JournalImportHost)] = []
        for (nav, keeper) in zip(navs, keepers) {
            nav.sceneID = UUID().uuidString
            nav.arrange(twoSides: true, isPaired: true)
            opener.add(.init(navigation: nav, journal: keeper, openJournal: { _ in }, showRecord: { _ in }))
            keeper.admission.preference = pref
            pages.append(try await self.pageUnderATile(keeper.admission))
            await keeper.admission.unlock()
        }
        defer {
            for (page, nav) in zip(pages, navs) {
                page.1.teardown(controller: page.0.configuration.userContentController)
                opener.windowClosed(nav.sceneID)
            }
            opener.config = config
        }
        // With no journal to ask, this shows one line in the tile's place, and no tile is open.
        await opener.open(tileId: "tl_0123456789abcdef01234567", title: "", entry: .card, in: navs[0])
        XCTAssertTrue(opener.isShowing(in: navs[0]))
        XCTAssertNil(opener.session)
        let watching = Task { await opener.watchIdle() }
        try await Task.sleep(for: .milliseconds(200))
        watching.cancel()
        let untouched = try await used(pages[0].0)
        XCTAssertEqual(untouched, 0, "a tile that is gone counted as used")

        opener.noteActivity()
        let own = try await used(pages[0].0), other = try await used(pages[1].0)
        XCTAssertEqual(own, 1)
        XCTAssertEqual(other, 0, "the other window's journal was told")
    }

    func testDashboardPolicyAndCommandsOnTheCurrentDocument() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pref = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await pref.setEnabled(true)
        let dashboard = DashboardAdmission(preference: pref)
        let (web, host) = try makeWebView(intake: FakeImportIntake(), dashboard: dashboard)
        defer { host.teardown(controller: web.configuration.userContentController) }
        try await load("<title>journal</title><script>window.solDashboardLock = {deviceUnlockVersion:1,deviceState: state => window.state = state,deviceScreenLocked: () => window.screenLocks++};window.screenLocks=0</script>",
                       baseURL: entryURL, in: web)
        dashboard.deviceLocked() // The page has not announced its policy yet.
        // A page nobody has asked for yet may do that, and nothing else.
        host.continuity = JournalContinuity(visibility: .preparing, availability: .available)
        _ = try await web.callAsyncJavaScript("""
            await solstoneJournalHost.send({type:'dashboardLock.policy', id:'p', version:1, pinEnabled:true, timeoutSeconds:60});
            """, contentWorld: .page)
        XCTAssertEqual(dashboard.interval, 60)
        let screenLocks = try await web.evaluateJavaScript("window.screenLocks") as? Int
        XCTAssertEqual(screenLocks, 1)
        host.dashboardNavigationStarted()
        host.dashboardNavigationFinished() // The provisional navigation was cancelled.
        for _ in 0..<100 where dashboard.waitingForPage { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(dashboard.waitingForPage)
        let before = try await web.evaluateJavaScript("state.enabled && !state.unlocked") as? Bool
        XCTAssertEqual(before, true)
        await dashboard.unlock()
        let after = try await web.evaluateJavaScript("state.unlocked") as? Bool
        XCTAssertEqual(after, true)
        for type in ["dashboardLock.openSettings", "dashboardLock.lock"] {
            let answer = try await web.callAsyncJavaScript(
                "try { await solstoneJournalHost.send({type, id: 'early', version: 1}); return 'answered'; } catch { return 'refused'; }",
                arguments: ["type": type], contentWorld: .page
            ) as? String
            XCTAssertEqual(answer, "refused", type)
        }
        XCTAssertFalse(dashboard.settingsPresented, "a page nobody has seen opened settings")
        XCTAssertFalse(dashboard.covered, "a page nobody has seen locked the dashboard")
        // One the owner has closed may still lock, and opens nothing. That holds as well if they
        // close it while the app is making sure that the page is the one that asks.
        let continuity = JournalContinuity(visibility: .visible, availability: .available)
        host.continuity = continuity
        for closesMeanwhile in [false, true] {
            continuity.show(as: closesMeanwhile ? .visible : .hidden)
            // The page is busy once it has asked, so the app has to wait for it.
            let answer = Task { try await web.callAsyncJavaScript(
                """
                const answer = solstoneJournalHost.send({type: 'dashboardLock.openSettings', id: 'late', version: 1});
                const end = Date.now() + 800;
                while (Date.now() < end) {}
                return answer.then(() => 'answered', () => 'refused');
                """,
                contentWorld: .page
            ) as? String }
            try await Task.sleep(for: .milliseconds(300))
            continuity.show(as: .hidden)
            let said = try await answer.value
            XCTAssertEqual(said, "refused", "closed meanwhile: \(closesMeanwhile)")
            XCTAssertFalse(dashboard.settingsPresented, "a closed page opened settings, closed meanwhile: \(closesMeanwhile)")
            dashboard.settingsPresented = false
        }
        host.continuity = nil
        _ = try await web.callAsyncJavaScript("""
            await solstoneJournalHost.send({type:'dashboardLock.openSettings', id:'s', version:1});
            await solstoneJournalHost.send({type:'dashboardLock.lock', id:'l', version:1});
            """, contentWorld: .page)
        XCTAssertTrue(dashboard.settingsPresented)
        XCTAssertTrue(dashboard.covered)
        let locked = try await web.evaluateJavaScript("state.unlocked") as? Bool
        XCTAssertEqual(locked, false)
        host.dashboardNavigationStarted()
        try await load("<title>older journal</title>", baseURL: entryURL, in: web)
        host.dashboardNavigationFinished()
        let deadline = Date().addingTimeInterval(5)
        while dashboard.waitingForPage && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(dashboard.waitingForPage)
        XCTAssertTrue(dashboard.covered)
    }

    func testLostPasscodePublishesSupportedPausedStateAndHandsOffPinJournal() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var configured = true
        let pref = DashboardLockPreference(directory: directory, capability: { (configured, nil) }) { _ in true }
        await pref.setEnabled(true)
        let dashboard = DashboardAdmission(preference: pref)
        let (web, host) = try makeWebView(intake: FakeImportIntake(), dashboard: dashboard)
        defer { host.teardown(controller: web.configuration.userContentController) }
        try await load("<title>journal</title><script>window.solDashboardLock = {deviceUnlockVersion:1,deviceState: state => window.state = state,deviceScreenLocked: () => window.screenLocks++};window.screenLocks=0</script>",
                       baseURL: entryURL, in: web)
        _ = try await web.callAsyncJavaScript("""
            await solstoneJournalHost.send({type:'dashboardLock.policy', id:'p', version:1, pinEnabled:true, timeoutSeconds:60});
            """, contentWorld: .page)
        await dashboard.unlock()
        XCTAssertFalse(dashboard.covered)

        configured = false
        dashboard.handleScenePhase(.active)
        XCTAssertTrue(dashboard.pinHandoffPending)
        let deadline = Date().addingTimeInterval(5)
        while dashboard.pinHandoffPending && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(dashboard.pinHandoffPending)
        XCTAssertFalse(dashboard.covered)
        let supported = try await web.evaluateJavaScript("state.supported") as? Bool
        let enabled = try await web.evaluateJavaScript("state.enabled") as? Bool
        let unlocked = try await web.evaluateJavaScript("state.unlocked") as? Bool
        let screenLocks = try await web.evaluateJavaScript("window.screenLocks") as? Int
        XCTAssertEqual(supported, true)
        XCTAssertEqual(enabled, false)
        XCTAssertEqual(unlocked, false)
        XCTAssertEqual(screenLocks, 1)
    }

    func testLostPasscodeOnAnOlderJournalPageEndsTheHandoffAtOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var configured = true
        let pref = DashboardLockPreference(directory: directory, capability: { (configured, nil) }) { _ in true }
        await pref.setEnabled(true)
        let dashboard = DashboardAdmission(preference: pref)
        let (web, host) = try makeWebView(intake: FakeImportIntake(), dashboard: dashboard)
        defer { host.teardown(controller: web.configuration.userContentController) }
        let lockAwarePage = "<title>journal</title><script>window.solDashboardLock = {deviceUnlockVersion:1,deviceState: state => window.state = state,deviceScreenLocked: () => window.screenLocks++};window.screenLocks=0</script>"
        try await load(lockAwarePage, baseURL: entryURL, in: web)
        _ = try await web.callAsyncJavaScript("""
            await solstoneJournalHost.send({type:'dashboardLock.policy', id:'p', version:1, pinEnabled:true, timeoutSeconds:60});
            """, contentWorld: .page)
        await dashboard.unlock()
        host.dashboardNavigationStarted()
        try await load("<title>older journal</title>", baseURL: entryURL, in: web)
        host.dashboardNavigationFinished()
        let deadline = Date().addingTimeInterval(5)
        while dashboard.waitingForPage && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(dashboard.waitingForPage)

        configured = false
        dashboard.handleScenePhase(.active)
        XCTAssertFalse(dashboard.pinHandoffPending)
        XCTAssertFalse(dashboard.covered)

        // The screen lock still reaches the next lock-aware page.
        host.dashboardNavigationStarted()
        try await load(lockAwarePage, baseURL: entryURL, in: web)
        host.dashboardNavigationFinished()
        _ = try await web.callAsyncJavaScript("""
            await solstoneJournalHost.send({type:'dashboardLock.policy', id:'q', version:1, pinEnabled:true, timeoutSeconds:60});
            """, contentWorld: .page)
        var screenLocks = 0
        let delivered = Date().addingTimeInterval(5)
        while screenLocks == 0 && Date() < delivered {
            screenLocks = try await web.evaluateJavaScript("window.screenLocks") as? Int ?? 0
            if screenLocks == 0 { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertEqual(screenLocks, 1)
    }

    func testHandoffStartedBeforeAnOlderJournalPageFinishesEnds() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var configured = true
        let pref = DashboardLockPreference(directory: directory, capability: { (configured, nil) }) { _ in true }
        await pref.setEnabled(true)
        let dashboard = DashboardAdmission(preference: pref)
        let (web, host) = try makeWebView(intake: FakeImportIntake(), dashboard: dashboard)
        defer { host.teardown(controller: web.configuration.userContentController) }
        try await load("<title>journal</title><script>window.solDashboardLock = {deviceUnlockVersion:1,deviceState: state => window.state = state,deviceScreenLocked: () => window.screenLocks++};window.screenLocks=0</script>",
                       baseURL: entryURL, in: web)
        _ = try await web.callAsyncJavaScript("""
            await solstoneJournalHost.send({type:'dashboardLock.policy', id:'p', version:1, pinEnabled:true, timeoutSeconds:60});
            """, contentWorld: .page)
        await dashboard.unlock()
        host.dashboardNavigationStarted()
        try await load("<title>older journal</title>", baseURL: entryURL, in: web)
        // Committed, but the host has not heard that it finished.

        configured = false
        dashboard.handleScenePhase(.active)
        XCTAssertTrue(dashboard.pinHandoffPending)
        let deadline = Date().addingTimeInterval(5)
        while dashboard.pinHandoffPending && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(dashboard.pinHandoffPending)
        XCTAssertFalse(dashboard.covered)
    }

    func testHandoffStartedBeforeALockAwarePageFinishesEndsAndStillLocksIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var configured = true
        let pref = DashboardLockPreference(directory: directory, capability: { (configured, nil) }) { _ in true }
        await pref.setEnabled(true)
        let dashboard = DashboardAdmission(preference: pref)
        let (web, host) = try makeWebView(intake: FakeImportIntake(), dashboard: dashboard)
        defer { host.teardown(controller: web.configuration.userContentController) }
        let lockAwarePage = "<title>journal</title><script>window.calls=[];window.solDashboardLock = {deviceUnlockVersion:1,deviceState: state => window.calls.push('state'),deviceScreenLocked: () => window.calls.push('locked')}</script>"
        try await load(lockAwarePage, baseURL: entryURL, in: web)
        _ = try await web.callAsyncJavaScript("""
            await solstoneJournalHost.send({type:'dashboardLock.policy', id:'p', version:1, pinEnabled:true, timeoutSeconds:60});
            """, contentWorld: .page)
        await dashboard.unlock()
        host.dashboardNavigationStarted()
        try await load(lockAwarePage, baseURL: entryURL, in: web)
        // Committed, but the host has not heard that it finished.

        configured = false
        dashboard.handleScenePhase(.active)
        XCTAssertTrue(dashboard.pinHandoffPending)
        let deadline = Date().addingTimeInterval(5)
        while dashboard.pinHandoffPending && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(dashboard.pinHandoffPending)
        let before = try await web.evaluateJavaScript("window.calls.join()") as? String
        XCTAssertEqual(before, "")

        host.dashboardNavigationFinished()
        _ = try await web.callAsyncJavaScript("""
            await solstoneJournalHost.send({type:'dashboardLock.policy', id:'q', version:1, pinEnabled:true, timeoutSeconds:60});
            """, contentWorld: .page)
        var calls = ""
        let delivered = Date().addingTimeInterval(5)
        while calls.isEmpty && Date() < delivered {
            calls = try await web.evaluateJavaScript("window.calls.join()") as? String ?? ""
            if calls.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertEqual(calls, "locked,state")
    }

    func testWebContentProcessEndEndsThePinHandoff() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var configured = true
        let pref = DashboardLockPreference(directory: directory, capability: { (configured, nil) }) { _ in true }
        await pref.setEnabled(true)
        let dashboard = DashboardAdmission(preference: pref)
        let (web, host) = try makeWebView(intake: FakeImportIntake(), dashboard: dashboard)
        defer { host.teardown(controller: web.configuration.userContentController) }
        // A delivery that fails, as it does once the page's process is gone.
        try await load("<title>journal</title><script>window.solDashboardLock = {deviceUnlockVersion:1,deviceState: state => window.state = state,deviceScreenLocked: () => { throw new Error('gone') }}</script>",
                       baseURL: entryURL, in: web)
        _ = try await web.callAsyncJavaScript("""
            await solstoneJournalHost.send({type:'dashboardLock.policy', id:'p', version:1, pinEnabled:true, timeoutSeconds:60});
            """, contentWorld: .page)
        await dashboard.unlock()

        configured = false
        dashboard.handleScenePhase(.active)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(dashboard.pinHandoffPending)
        XCTAssertTrue(dashboard.covered)
        host.dashboardProcessTerminated()
        XCTAssertFalse(dashboard.pinHandoffPending)
        XCTAssertFalse(dashboard.covered)
    }

    func testAJournalPinOutlastsAFailedProvisionalNavigation() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pref = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        let dashboard = DashboardAdmission(preference: pref)
        let (web, host) = try makeWebView(intake: FakeImportIntake(), dashboard: dashboard)
        defer { host.teardown(controller: web.configuration.userContentController) }
        try await load("<title>journal</title><script>window.solDashboardLock = {deviceUnlockVersion:1,deviceState: state => window.state = state,deviceScreenLocked: () => {}}</script>",
                       baseURL: entryURL, in: web)
        _ = try await web.callAsyncJavaScript("""
            await solstoneJournalHost.send({type:'dashboardLock.policy', id:'p', version:1, pinEnabled:true, timeoutSeconds:60});
            """, contentWorld: .page)
        XCTAssertTrue(SolstoneSceneDelegate.shouldCoverBackgroundSnapshot(for: pref))
        host.dashboardNavigationStarted()
        host.dashboardNavigationFinished() // The provisional navigation failed; the PIN page stays.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(SolstoneSceneDelegate.shouldCoverSnapshot(for: pref))
        XCTAssertTrue(SolstoneSceneDelegate.shouldCoverBackgroundSnapshot(for: pref))
    }

    func testJournalPanelSurvivesBehindNativeLock() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pref = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await pref.setEnabled(true)
        let dashboard = DashboardAdmission(preference: pref)
        let (web, host) = try makeWebView(intake: FakeImportIntake(), dashboard: dashboard)
        defer { host.teardown(controller: web.configuration.userContentController) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        root.view.addSubview(web)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; original?.makeKey() }
        for panel in [UIAlertController(title: "Test", message: "Sample memory", preferredStyle: .alert),
                      UIDocumentPickerViewController(forOpeningContentTypes: [.plainText])] as [UIViewController] {
            await dashboard.unlock()
            await withCheckedContinuation { continuation in
                root.present(panel, animated: false) { continuation.resume() }
            }
            dashboard.deviceLocked()
            XCTAssertFalse(window.isKeyWindow)
            XCTAssertTrue(root.presentedViewController === panel)
            await dashboard.unlock()
            XCTAssertTrue(window.isKeyWindow)
            XCTAssertTrue(root.presentedViewController === panel)
            await withCheckedContinuation { continuation in
                panel.dismiss(animated: false) { continuation.resume() }
            }
        }
    }

    // MARK: - Helpers

    func testCoveredDashboardRefusesDropOfferAndClearsPendingDropOnLock() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pref = DashboardLockPreference(directory: directory, capability: { (true, nil) }) { _ in true }
        await pref.setEnabled(true)
        let dashboard = DashboardAdmission(preference: pref)
        let (web, host) = try self.makeWebView(intake: FakeImportIntake(), dashboard: dashboard)
        defer { host.teardown(controller: web.configuration.userContentController) }
        _ = try await self.send(["type": "host.ready"], to: host)
        XCTAssertTrue(dashboard.covered)

        let sourceDir = FileManager.default.temporaryDirectory.appendingPathComponent("drop-lock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let sourceFile = sourceDir.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: sourceFile)
        let provider = try XCTUnwrap(NSItemProvider(contentsOf: sourceFile))

        XCTAssertNil(host.offerDrop([provider]))
        XCTAssertFalse(host.hasPendingDrop)

        // Positive twin: once unlocked, drops are accepted and staged.
        await dashboard.unlock()
        XCTAssertFalse(dashboard.covered)
        let token = try XCTUnwrap(host.offerDrop([provider]))
        XCTAssertTrue(host.hasPendingDrop)
        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent("journal-drop-\(token)", isDirectory: true)
        let stagedDeadline = Date().addingTimeInterval(5)
        while Date() < stagedDeadline, !FileManager.default.fileExists(atPath: stagingDir.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingDir.path))

        // Locking while a drop is pending clears the staged copy and refuses a late pick.
        dashboard.revoke()
        XCTAssertTrue(dashboard.covered)
        XCTAssertFalse(host.hasPendingDrop)
        let goneDeadline = Date().addingTimeInterval(5)
        while Date() < goneDeadline, FileManager.default.fileExists(atPath: stagingDir.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
        var pick = self.pickCase
        pick["id"] = "locked-drop"
        pick["drop"] = token
        let reply = try await self.send(pick, to: host)
        XCTAssertEqual(reply["outcome"] as? String, "refused")
    }

    func testUnclaimedPendingDropExpiresAndCleansUpStagedDirectory() async throws {
        let (web, host) = try self.makeWebView(intake: FakeImportIntake())
        defer { host.teardown(controller: web.configuration.userContentController) }
        host.dropLifetime = .seconds(1)
        _ = try await self.send(["type": "host.ready"], to: host)

        let sourceDir = FileManager.default.temporaryDirectory.appendingPathComponent("drop-expire-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let sourceFile = sourceDir.appendingPathComponent("note.txt")
        try Data("ephemeral".utf8).write(to: sourceFile)

        let provider = NSItemProvider()
        provider.suggestedName = "note.txt"
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.plainText.identifier, fileOptions: [], visibility: .all
        ) { completion in
            completion(sourceFile, false, nil)
            return nil
        }
        let token = try XCTUnwrap(host.offerDrop([provider]))
        XCTAssertTrue(host.hasPendingDrop)
        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent("journal-drop-\(token)", isDirectory: true)
        let stagedDeadline = Date().addingTimeInterval(5)
        while Date() < stagedDeadline, !FileManager.default.fileExists(atPath: stagingDir.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingDir.path))

        let goneDeadline = Date().addingTimeInterval(5)
        while Date() < goneDeadline, (host.hasPendingDrop || FileManager.default.fileExists(atPath: stagingDir.path)) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(host.hasPendingDrop)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))

        var pick = self.pickCase
        pick["id"] = "expired-drop"
        pick["drop"] = token
        let reply = try await self.send(pick, to: host)
        XCTAssertEqual(reply["outcome"] as? String, "refused")
    }

    private func makeHost(
        _ intake: FakeImportIntake,
        presentPicker: (@MainActor (UIViewController) -> Bool)? = nil
    ) throws -> JournalImportHost {
        try XCTUnwrap(JournalImportHost(entryURL: self.entryURL, intake: intake, presentPicker: presentPicker))
    }

    private func makeWebView(intake: FakeImportIntake, dashboard: DashboardAdmission? = nil) throws -> (WKWebView, JournalImportHost) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let host = try self.makeHost(intake)
        host.dashboard = dashboard
        host.install(in: configuration.userContentController)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: configuration)
        host.attach(to: webView)
        return (webView, host)
    }

    private func load(_ html: String, baseURL: URL, in webView: WKWebView) async throws {
        webView.loadHTMLString(html, baseURL: baseURL)
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            if !webView.isLoading,
               (try? await webView.evaluateJavaScript("document.readyState")) as? String == "complete" {
                return
            }
        }
        XCTFail("page did not load")
    }

    private func send(_ message: [String: Any], to host: JournalImportHost) async throws -> [String: Any] {
        try self.object(try await host.handle(packet: try self.packet(message)).get())
    }

    private func packet(_ message: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["documentId": self.documentID, "message": message])
        return String(decoding: data, as: UTF8.self)
    }

    private func object(_ reply: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
    }
}

@MainActor
private final class DummyDropDelegate: NSObject, UIDropInteractionDelegate {}

private nonisolated final class SyncFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() {
        self.lock.lock()
        self.flag = true
        self.lock.unlock()
    }

    var isSet: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.flag
    }
}

private nonisolated final class MemoryFileSink: ShareFileSink, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?

    func consume(sourceURL: URL, isInPlace: Bool) throws -> ShareFileDelivery {
        let data = try Data(contentsOf: sourceURL)
        self.lock.lock()
        self.bytes = data
        self.lock.unlock()
        return ShareFileDelivery(
            byteCount: Int64(data.count),
            itemTime: Date(),
            basis: "file",
            contentType: UTType.data.identifier,
            filename: sourceURL.lastPathComponent
        )
    }

    var captured: Data? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.bytes
    }
}

@MainActor
private final class FakeImportIntake: JournalImportIntake {
    var handoffs: [ShareImportHandoff] = []
    var names: [[String]] = []
    var issued: [UUID] = []
    var states: [UUID: JournalImportItemState] = [:]
    var readDeliveredBytes = false
    var deliveredPayloads: [Data] = []

    func take(_ providers: [any ShareItemProvider], names: [String], handoff: ShareImportHandoff) async -> JournalImportIntakeResult {
        self.handoffs.append(handoff)
        self.names.append(names)
        var result = JournalImportIntakeResult()
        for (provider, name) in zip(providers, names) {
            if self.readDeliveredBytes {
                let sink = MemoryFileSink()
                if (try? await provider.deliverFile(to: sink)) != nil, let data = sink.captured {
                    self.deliveredPayloads.append(data)
                }
            }
            let item = UUID()
            self.issued.append(item)
            result.accepted.append(.init(item: item, name: name, size: nil))
        }
        return result
    }

    func state(of item: UUID) async -> JournalImportItemState {
        self.states[item] ?? .gone
    }
}
