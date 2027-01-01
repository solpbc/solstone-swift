// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import CoreGraphics
import Foundation
import ImageIO
import os
import Photos
import SolstonePhotosCore
import SwiftUI
import XCTest

/// The screenshots source: identity, the span, pause, and what reaches the journal.
nonisolated final class ScreenshotsSourceTests: XCTestCase {
    private let roots = OSAllocatedUnfairLock<[URL]>(initialState: [])

    override func tearDown() {
        let urls = self.roots.withLock { roots in
            let copy = roots
            roots.removeAll()
            return copy
        }
        for root in urls {
            try? FileManager.default.removeItem(at: root)
        }
        super.tearDown()
    }

    @MainActor
    func testScreenshotSubtypeIsThePhotosBit() {
        let raw = PHAssetMediaSubtype.photoScreenshot.rawValue
        XCTAssertNotEqual(raw, 0)
        XCTAssertTrue(ScreenshotsWire.isScreenshot(mediaSubtypeRaw: raw, screenshotRaw: raw))
        XCTAssertTrue(ScreenshotsWire.isScreenshot(mediaSubtypeRaw: raw | 1, screenshotRaw: raw))
        XCTAssertFalse(ScreenshotsWire.isScreenshot(mediaSubtypeRaw: 0, screenshotRaw: raw))
        XCTAssertFalse(ScreenshotsWire.isScreenshot(mediaSubtypeRaw: raw, screenshotRaw: 0))
        let predicate = ScreenshotsPhotoKit.predicate(onOrAfter: nil)
        XCTAssertTrue(predicate.predicateFormat.contains("mediaSubtypes"))
        XCTAssertTrue(predicate.predicateFormat.contains(String(Int(raw))))
        let dated = ScreenshotsPhotoKit.predicate(onOrAfter: Date(timeIntervalSince1970: 1))
        XCTAssertTrue(dated.predicateFormat.contains("creationDate"))
    }

    func testPlacementMatchesTheJournalGoldenLine() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/Denver"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let date = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 11, day: 3, hour: 14, minute: 32, second: 7
        )))
        let placement = ScreenshotsWire.placement(of: date, timeZone: zone)
        XCTAssertEqual(placement.capturedAt, "2026-11-03T14:32:07-07:00")
        XCTAssertEqual(placement.day, "20261103")
        XCTAssertEqual(placement.segment, "143207_1")
        XCTAssertEqual(placement.offsetSeconds, -7 * 3600)

        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let zulu = ScreenshotsWire.placement(of: date, timeZone: utc)
        XCTAssertTrue(zulu.capturedAt.hasSuffix("Z"))
        XCTAssertFalse(zulu.capturedAt.contains("."))
    }

    func testIdentityIsTheUnchangedBytes() {
        let original = Data("png-bytes-not-reencoded".utf8)
        let hash = ScreenshotsWire.sha256Hex(original)
        XCTAssertEqual(hash, ScreenshotsWire.sha256Hex(Data(original)))
        XCTAssertEqual(ScreenshotsWire.itemID(forHash: hash), ScreenshotsWire.itemID(forHash: hash))
        XCTAssertNotEqual(
            ScreenshotsWire.itemID(forHash: hash),
            ScreenshotsWire.itemID(forHash: ScreenshotsWire.sha256Hex(Data("other".utf8)))
        )
        XCTAssertEqual(ScreenshotsWire.filename(ext: "png"), "screenshot_screen.png")
        if case .accepted(let ext, let type) = ScreenshotsWire.kind(uniformTypeIdentifier: "public.png") {
            XCTAssertEqual(ext, "png")
            XCTAssertEqual(type, "image/png")
        } else {
            XCTFail("png is kept")
        }
        if case .refused = ScreenshotsWire.kind(uniformTypeIdentifier: "public.heic") {
        } else {
            XCTFail("heic is refused")
        }
        XCTAssertEqual(ScreenshotsWire.kind(uniformTypeIdentifier: "public.heif"), .refused)
        XCTAssertFalse(ScreenshotsVocabulary.refusedType.localizedCaseInsensitiveContains("heif"))
        XCTAssertFalse(ScreenshotsVocabulary.refusedType.localizedCaseInsensitiveContains("hdr"))
    }

    func testPngStaysExactAndHeicBecomesPngWithItsCaptureTime() throws {
        let png = try XCTUnwrap(Self.encodedImage(uti: "public.png", exifDate: "2026:11:03 14:32:07"))
        let kept = try XCTUnwrap(ScreenshotsWire.uploadBytes(data: png, uniformTypeIdentifier: "public.png"))
        XCTAssertEqual(kept.data, png)
        XCTAssertEqual(kept.ext, "png")
        XCTAssertEqual(kept.contentType, "image/png")

        let stamp = "2026:11:10 14:32:07"
        let heic = try XCTUnwrap(Self.encodedImage(uti: "public.heic", exifDate: stamp), "the heic encoder is unavailable")
        let converted = try XCTUnwrap(ScreenshotsWire.uploadBytes(data: heic, uniformTypeIdentifier: "public.heic"))
        XCTAssertEqual(converted.ext, "png")
        XCTAssertEqual(converted.contentType, "image/png")
        XCTAssertNotEqual(converted.data, heic)
        XCTAssertTrue(converted.data.starts(with: Data([0x89, 0x50, 0x4E, 0x47])))
        XCTAssertEqual(Self.exifDate(in: converted.data), stamp)
        XCTAssertEqual(Self.colorSpaceName(in: converted.data), CGColorSpace.displayP3 as String)
        XCTAssertNil(ScreenshotsWire.uploadBytes(data: Data("not-an-image".utf8), uniformTypeIdentifier: "public.heic"))
    }

    func testSpanLabelsMatchCalendarAndTheButtonFollowsTheChoice() {
        XCTAssertEqual(ScreenshotsVocabulary.spanHeader, CalendarVocabulary.spanHeader)
        XCTAssertEqual(
            ScreenshotsVocabulary.spanOrder.map(\.calendar),
            [.last30Days, .last6Months, .lastYear, .everything, .fromToday]
        )
        for span in ScreenshotsSpan.allCases {
            XCTAssertEqual(ScreenshotsVocabulary.spanLabel(span), CalendarVocabulary.spanLabel(span.calendar))
        }
        XCTAssertEqual(
            ScreenshotsVocabulary.confirmTitle(span: .fromToday, count: 4),
            CalendarVocabulary.startFromToday
        )
        XCTAssertEqual(
            ScreenshotsVocabulary.confirmTitle(span: .last30Days, count: 0),
            CalendarVocabulary.startFromToday
        )
        XCTAssertEqual(ScreenshotsVocabulary.confirmTitle(span: .last30Days, count: 1), "bring in 1 screenshot")
        XCTAssertEqual(ScreenshotsVocabulary.confirmTitle(span: .last30Days, count: 3), "bring in 3 screenshots")
        XCTAssertEqual(ScreenshotsVocabulary.progress(done: 1, total: 3, onPage: false), "1 of 3 done")
        XCTAssertEqual(
            ScreenshotsVocabulary.progress(done: 1, total: 3, onPage: true),
            "1 of 3 done"
        )
    }

    func testImportScreenCopy() {
        XCTAssertEqual(
            SourceVocabulary.importerWhatItAdds,
            "adds any file you choose here or send from the share sheet. your journal works out what it is."
        )
        XCTAssertEqual(SourceVocabulary.importSubline, "photos and files")
        XCTAssertFalse(ScreenshotsVocabulary.importLine.isEmpty)
        XCTAssertEqual(ScreenshotsVocabulary.importLine, AppStrings.ios_screenshots_screenshotscomeinontheir())
        XCTAssertEqual(ScreenshotsVocabulary.importAction(isOn: false), "set up screenshots")
        XCTAssertEqual(ScreenshotsVocabulary.importAction(isOn: true), "open screenshots")
        XCTAssertEqual(
            ScreenshotsVocabulary.photosUsage,
            "the solstone app reads details for the photo sources you turn on, and takes in only screenshots or small copies of the photos your journal picks, adding them to your journal. nothing in your library is changed, and hidden photos are never read."
        )
    }

    func testAccessLossAfterFullWasHeldNeedsAttention() {
        let never = ScreenshotsPresentation.viewState(Self.input(
            everOn: false, access: .limited, fullAccessWasHeld: false
        ))
        XCTAssertEqual(never.sourceState, .readyToSetUp)
        XCTAssertEqual(never.pageReason, ScreenshotsVocabulary.limitedAtPrompt)
        XCTAssertFalse(never.showsSubtext)
        XCTAssertFalse(never.showChooser)

        let lost = ScreenshotsPresentation.viewState(Self.input(
            everOn: true, enabled: true, access: .limited, fullAccessWasHeld: true
        ))
        XCTAssertEqual(lost.sourceState, .needsAttention)
        XCTAssertEqual(lost.subtextOverride, ScreenshotsVocabulary.limitedTile)
        XCTAssertEqual(lost.pageReason, ScreenshotsVocabulary.limitedPage)
        XCTAssertTrue(lost.opensSettings)

        let restricted = ScreenshotsPresentation.viewState(Self.input(
            everOn: true, enabled: true, access: .restricted, fullAccessWasHeld: true
        ))
        XCTAssertEqual(restricted.sourceState, .needsAttention)
        XCTAssertEqual(restricted.pageReason, ScreenshotsVocabulary.restricted)
        XCTAssertFalse(restricted.opensSettings)

        let turnedOff = ScreenshotsPresentation.viewState(Self.input(
            everOn: true, enabled: false, access: .denied, fullAccessWasHeld: true
        ))
        XCTAssertEqual(turnedOff.sourceState, .off)
        XCTAssertNil(turnedOff.pageReason)
        XCTAssertFalse(turnedOff.opensSettings)
        XCTAssertFalse(turnedOff.switchOn)

        // Turned on again: it asks how far back, and its switch can still turn it off.
        let askingAgain = ScreenshotsPresentation.viewState(Self.input(
            everOn: true, enabled: true, needsSpan: true, access: .full, fullAccessWasHeld: true
        ))
        XCTAssertEqual(askingAgain.sourceState, .readyToSetUp)
        XCTAssertTrue(askingAgain.switchOn)
        XCTAssertEqual(askingAgain.pageSubline, ScreenshotsVocabulary.readyToSetUpSubline)

        // The page says the pause's promise in full, under its verdict, as the tile does.
        let paused = ScreenshotsPresentation.viewState(Self.input(
            everOn: true, enabled: true, paused: true, access: .full, fullAccessWasHeld: true
        ))
        XCTAssertEqual(paused.sourceState, .paused)
        XCTAssertEqual(paused.pageSubline, ScreenshotsVocabulary.pausedSubtext)
        XCTAssertNil(ScreenshotsPresentation.viewState(Self.input(
            everOn: true, enabled: true, access: .full, fullAccessWasHeld: true
        )).pageSubline)

        let held = ScreenshotsPresentation.viewState(Self.input(
            everOn: true, enabled: true, access: .full, capabilityNotListed: true
        ))
        XCTAssertEqual(held.sourceState, .active)
        XCTAssertTrue(held.showS21)
        let unknown = ScreenshotsPresentation.viewState(Self.input(
            everOn: true, enabled: true, access: .full, capabilityNotListed: false
        ))
        XCTAssertFalse(unknown.showS21)
    }

    func testPauseWindowBounds() {
        let start = Date(timeIntervalSince1970: 1_000)
        let end = Date(timeIntervalSince1970: 2_000)
        let open = [ScreenshotsPauseWindow(start: start, end: nil)]
        XCTAssertTrue(ScreenshotsWire.takenWhilePaused(created: start, windows: open))
        XCTAssertFalse(ScreenshotsWire.takenWhilePaused(created: start.addingTimeInterval(-1), windows: open))
        let closed = [ScreenshotsPauseWindow(start: start, end: end)]
        XCTAssertTrue(ScreenshotsWire.takenWhilePaused(created: end.addingTimeInterval(-1), windows: closed))
        XCTAssertFalse(ScreenshotsWire.takenWhilePaused(created: end, windows: closed))
    }

    func testWireCarriesScreenshotMetaOnlyForThisSource() throws {
        let started = Date(timeIntervalSince1970: 1_700_000_000)
        let plain = try ObserverIngestMultipartBody.build(payload: ObserverIngestMultipartPayload(
            boundary: "Boundary-plain",
            day: "20261103",
            segment: "143207_1",
            source: "mobile-segment",
            platform: "ios",
            startedAt: started,
            durationS: 1,
            sources: ["audio"],
            parts: [ObserverIngestMultipartPart(filename: "audio.m4a", contentType: "audio/mp4", data: Data("audio".utf8))]
        ))
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("screenshot"))

        let captured = "2026-11-03T14:32:07-07:00"
        let withShot = try ObserverIngestMultipartBody.build(payload: ObserverIngestMultipartPayload(
            boundary: "Boundary-shot",
            day: "20261103",
            segment: "143207_1",
            source: "screenshots",
            platform: "ios",
            startedAt: started,
            durationS: 1,
            sources: ["screenshots"],
            parts: [ObserverIngestMultipartPart(
                filename: "screenshot_screen.png", contentType: "image/png", data: Data("png".utf8)
            )],
            screenshot: TransferScreenshotMeta(v: 1, capturedAt: captured, takenFrom: "platform")
        ))
        let text = String(decoding: withShot, as: UTF8.self)
        XCTAssertTrue(text.contains(
            "\"screenshot\":{\"captured_at\":\"\(captured)\",\"taken_from\":\"platform\",\"v\":1}"
        ))
    }

    @MainActor
    func testBuilderPutsScreenshotMetaOnTheEnvelope() throws {
        let png = Data([0x89, 0x50, 0x4e, 0x47])
        let hash = ScreenshotsWire.sha256Hex(png)
        let upload = Self.upload(bytes: png, hash: hash, utiExt: "png", contentType: "image/png")
        let spool = TransferSpool(rootURL: self.makeRoot())
        let staged = try spool.stage(
            manifest: ScreenshotsTransfer.manifest(for: upload),
            payloads: [ScreenshotsTransfer.partID: png]
        )
        guard case .inMemory(let body) = try DefaultTransferBodyBuilder.build(item: staged.item, spool: spool) else {
            return XCTFail("expected an in-memory body")
        }
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("\"screenshot\":{\"captured_at\":\"2026-11-03T14:32:07-07:00\",\"taken_from\":\"platform\",\"v\":1}"))
        XCTAssertTrue(text.contains("\"submitted\":\"screenshot_screen.png\""))
        XCTAssertFalse(text.contains(hash))
    }

    @MainActor
    func testNothingSendsUntilConfirmAndTheBytesAreTheOriginal() async throws {
        let png = Data("exact-png".utf8)
        let rig = self.rig(assets: [Self.asset("today", age: -3_600, uti: "public.png")], exports: ["today": .bytes(png, uniformTypeIdentifier: "public.png")])
        await rig.engine.turnOn()
        XCTAssertTrue(rig.sender.sent.isEmpty)
        guard case .ready(let span, let count) = rig.engine.snapshot.confirm else {
            return XCTFail("expected a counted span")
        }
        XCTAssertEqual(span, .last30Days)
        XCTAssertEqual(count, 1)
        await rig.engine.confirm()
        let sent = try XCTUnwrap(rig.sender.sent.first)
        XCTAssertEqual(rig.sender.sent.count, 1)
        XCTAssertEqual(sent.bytes, png)
        XCTAssertEqual(sent.filename, "screenshot_screen.png")
        XCTAssertEqual(sent.hash, ScreenshotsWire.sha256Hex(png))
        XCTAssertEqual(sent.itemID, ScreenshotsWire.itemID(forHash: sent.hash))
    }

    @MainActor
    func testFromTodayKeepsTodaysShotsAndSaysStartFromToday() async {
        let rig = self.rig(assets: [
            Self.asset("old", age: -40 * 86_400, uti: "public.png"),
            Self.asset("today", age: 0, uti: "public.png"),
        ])
        await rig.engine.turnOn()
        await rig.engine.chooseSpan(.everything)
        guard case .ready(_, let all) = rig.engine.snapshot.confirm else { return XCTFail("count") }
        XCTAssertEqual(all, 2)
        await rig.engine.chooseSpan(.fromToday)
        guard case .ready(let span, let today) = rig.engine.snapshot.confirm else { return XCTFail("today") }
        XCTAssertEqual(span, .fromToday)
        XCTAssertEqual(today, 1)
        XCTAssertEqual(
            ScreenshotsVocabulary.confirmTitle(span: span, count: today),
            CalendarVocabulary.startFromToday
        )
        XCTAssertTrue(rig.sender.sent.isEmpty)
    }

    @MainActor
    func testUnconvertibleBytesStayFinalAndAreNotUploaded() async {
        let rig = self.rig(
            assets: [Self.asset("heic", age: -60, uti: "public.heic")],
            exports: ["heic": .bytes(Data("not-an-image".utf8), uniformTypeIdentifier: "public.heic")]
        )
        await rig.engine.turnOn()
        await rig.engine.confirm()
        XCTAssertTrue(rig.sender.sent.isEmpty)
        XCTAssertEqual(rig.engine.snapshot.finals.map(\.phase), [.refusedType])
        XCTAssertEqual(rig.engine.snapshot.progressDone, 1)
        XCTAssertEqual(rig.engine.snapshot.progressTotal, 1)
    }

    @MainActor
    func testHeicScreenshotIsSentAsPng() async throws {
        let stamp = "2026:11:10 16:08:13"
        let heic = try XCTUnwrap(Self.encodedImage(uti: "public.heic", exifDate: stamp))
        let rig = self.rig(
            assets: [Self.asset("hdr", age: -60, uti: "public.heic")],
            exports: ["hdr": .bytes(heic, uniformTypeIdentifier: "public.heic")]
        )
        await rig.engine.turnOn()
        await rig.engine.confirm()
        let sent = try XCTUnwrap(rig.sender.sent.first)
        XCTAssertEqual(rig.sender.sent.count, 1)
        XCTAssertEqual(sent.filename, "screenshot_screen.png")
        XCTAssertEqual(sent.contentType, "image/png")
        XCTAssertNotEqual(sent.bytes, heic)
        XCTAssertEqual(sent.hash, ScreenshotsWire.sha256Hex(sent.bytes))
        XCTAssertEqual(Self.exifDate(in: sent.bytes), stamp)
        XCTAssertTrue(rig.engine.snapshot.finals.isEmpty)
    }

    @MainActor
    func testRetryDoesNotMoveTheCountBackward() async {
        let rig = self.rig(assets: [Self.asset("cloud", age: -60, uti: "public.png")], exports: ["cloud": .failed])
        await rig.engine.turnOn()
        await rig.engine.confirm()
        XCTAssertEqual(rig.engine.snapshot.finals.map(\.phase), [.unreadable])
        XCTAssertEqual(rig.engine.snapshot.progressDone, 1)
        await rig.engine.retry("cloud")
        XCTAssertEqual(rig.engine.snapshot.progressDone, 1)
        XCTAssertTrue(rig.sender.sent.isEmpty)
    }

    @MainActor
    func testPausedWindowIsSkippedAndANewSpanCanBringItIn() async throws {
        let first = Data("first-png".utf8)
        let duringBytes = Data("during-png".utf8)
        let rig = self.rig(assets: [Self.asset("first", age: -3_600, uti: "public.png")], exports: [
            "first": .bytes(first, uniformTypeIdentifier: "public.png"),
        ])
        await rig.engine.turnOn()
        await rig.engine.confirm()
        XCTAssertEqual(rig.sender.sent.count, 1)
        rig.engine.noteDelivered(localIdentifier: "first", hash: rig.sender.sent[0].hash)
        rig.engine.pause()
        let during = Date().addingTimeInterval(0.05)
        try await Task.sleep(for: .milliseconds(80))
        rig.library.assets.append(Self.asset("during", created: during, uti: "public.png"))
        rig.library.exports["during"] = .bytes(duringBytes, uniformTypeIdentifier: "public.png")
        rig.library.changeResult = .delta(inserted: ["during"], updated: [], deleted: [], token: Data("next".utf8))
        await rig.engine.libraryChanged()
        XCTAssertEqual(rig.sender.sent.count, 1)
        await rig.engine.resume()
        await rig.engine.libraryChanged()
        XCTAssertEqual(rig.sender.sent.count, 1)

        rig.engine.turnOff()
        await rig.engine.turnOn()
        await rig.engine.chooseSpan(.everything)
        guard case .ready(_, let count) = rig.engine.snapshot.confirm else { return XCTFail("recount") }
        XCTAssertEqual(count, 1)
        await rig.engine.confirm()
        XCTAssertEqual(rig.sender.sent.count, 2)
        XCTAssertEqual(rig.sender.sent.last?.bytes, duringBytes)
    }

    @MainActor
    func testAChangeToAScreenshotFromBeforeTheChosenSpanDoesNotBringItIn() async {
        let rig = self.rig(assets: [
            Self.asset("old", age: -90 * 86_400, uti: "public.png"),
            Self.asset("recent", age: -3_600, uti: "public.png"),
        ], exports: [
            "old": .bytes(Data("old-png".utf8), uniformTypeIdentifier: "public.png"),
            "recent": .bytes(Data("recent-png".utf8), uniformTypeIdentifier: "public.png"),
            "new": .bytes(Data("new-png".utf8), uniformTypeIdentifier: "public.png"),
        ])
        await rig.engine.turnOn()
        await rig.engine.confirm()
        XCTAssertEqual(rig.sender.sent.map(\.localIdentifier), ["recent"])

        // Photos reports a favourite or a new date on the old screenshot, and a new one taken now.
        rig.library.assets.append(Self.asset("new", age: 0, uti: "public.png"))
        rig.library.changeResult = .delta(inserted: ["new"], updated: ["old"], deleted: [], token: Data("next".utf8))
        await rig.engine.libraryChanged()
        XCTAssertEqual(rig.sender.sent.map(\.localIdentifier), ["recent", "new"])

        // Off, then on again from today: what was taken while it was off, before today, stays out.
        rig.engine.turnOff()
        rig.library.assets.append(Self.asset("whileOff", age: -2 * 86_400, uti: "public.png"))
        rig.library.exports["whileOff"] = .bytes(Data("while-off-png".utf8), uniformTypeIdentifier: "public.png")
        await rig.engine.turnOn()
        await rig.engine.chooseSpan(.fromToday)
        await rig.engine.confirm()
        rig.library.changeResult = .delta(inserted: ["whileOff"], updated: [], deleted: [], token: Data("later".utf8))
        await rig.engine.libraryChanged()
        XCTAssertFalse(rig.sender.sent.map(\.localIdentifier).contains("whileOff"))
        XCTAssertFalse(rig.sender.sent.map(\.localIdentifier).contains("old"))
    }

    @MainActor
    func testANewPairingAsksHowFarBackAgainAndSendsNothingUntilConfirm() async throws {
        let rig = self.rig(assets: [
            Self.asset("one", age: -3_600, uti: "public.png"),
            Self.asset("two", age: -7_200, uti: "public.png"),
        ], exports: [
            "one": .bytes(Data("one-png".utf8), uniformTypeIdentifier: "public.png"),
            "two": .bytes(Data("two-png".utf8), uniformTypeIdentifier: "public.png"),
        ])
        await rig.engine.turnOn()
        await rig.engine.confirm()
        for upload in rig.sender.sent {
            rig.engine.noteDelivered(localIdentifier: upload.localIdentifier, hash: upload.hash)
        }
        XCTAssertEqual(rig.sender.sent.count, 2)
        // Off and on again with the same pairing: nothing is left to bring in.
        rig.engine.turnOff()
        await rig.engine.turnOn()
        guard case .ready(_, let samePairing) = rig.engine.snapshot.confirm else { return XCTFail("recount") }
        XCTAssertEqual(samePairing, 0)
        await rig.engine.confirm()
        rig.engine.pause()

        rig.engine.restartFirstSetup()
        XCTAssertEqual(rig.engine.snapshot.view.sourceState, .readyToSetUp)
        XCTAssertTrue(rig.engine.snapshot.view.showChooser)
        XCTAssertTrue(rig.engine.snapshot.paused)
        XCTAssertEqual(rig.engine.snapshot.access, .full)
        try await self.waitForCount(rig.engine)
        guard case .ready(_, let newPairing) = rig.engine.snapshot.confirm else { return XCTFail("fresh count") }
        XCTAssertEqual(newPairing, 2)

        // Nothing goes before the owner confirms.
        rig.library.changeResult = .delta(inserted: [], updated: ["one"], deleted: [], token: Data("next".utf8))
        await rig.engine.libraryChanged()
        await rig.engine.foreground()
        XCTAssertEqual(rig.sender.sent.count, 2)

        await rig.engine.confirm()
        XCTAssertEqual(rig.sender.sent.map(\.localIdentifier).sorted(), ["one", "one", "two", "two"])
        XCTAssertTrue(rig.engine.snapshot.paused)
    }

    @MainActor
    func testANewPairingLeavesAnOffSourceOffAndItsTurnOnBringsEverythingAgain() async throws {
        let rig = self.rig(assets: [Self.asset("one", age: -3_600, uti: "public.png")], exports: [
            "one": .bytes(Data("one-png".utf8), uniformTypeIdentifier: "public.png"),
        ])
        await rig.engine.turnOn()
        await rig.engine.confirm()
        rig.engine.noteDelivered(localIdentifier: "one", hash: rig.sender.sent[0].hash)
        rig.engine.turnOff()

        rig.engine.restartFirstSetup()
        XCTAssertEqual(rig.engine.snapshot.view.sourceState, .off)
        XCTAssertFalse(rig.engine.snapshot.needsSpan)

        await rig.engine.turnOn()
        guard case .ready(_, let count) = rig.engine.snapshot.confirm else { return XCTFail("count") }
        XCTAssertEqual(count, 1)
        await rig.engine.confirm()
        XCTAssertEqual(rig.sender.sent.map(\.localIdentifier), ["one", "one"])
    }

    @MainActor
    func testARelaunchRestartsNothing() async throws {
        let url = self.makeRoot().appendingPathComponent("state.json")
        let library = FakeScreenshotsLibrary()
        library.status = .full
        library.assets = [Self.asset("one", age: -3_600, uti: "public.png")]
        library.exports = ["one": .bytes(Data("one-png".utf8), uniformTypeIdentifier: "public.png")]
        let sender = FakeScreenshotsSender()
        let engine = ScreenshotsSourceEngine(
            library: library, store: ScreenshotsStore(fileURL: url), sender: sender,
            timeZone: TimeZone(identifier: "America/Denver")!
        )
        engine.isPaired = { true }
        await engine.turnOn()
        await engine.confirm()
        engine.noteDelivered(localIdentifier: "one", hash: sender.sent[0].hash)

        let relaunched = ScreenshotsSourceEngine(
            library: library, store: ScreenshotsStore(fileURL: url), sender: sender,
            timeZone: TimeZone(identifier: "America/Denver")!
        )
        relaunched.isPaired = { true }
        library.changeResult = .expired
        await relaunched.launch()
        XCTAssertEqual(relaunched.snapshot.view.sourceState, .active)
        XCTAssertEqual(sender.sent.count, 1)
    }

    /// Photos reports a change for every edit, sync and new photo. A change that brings in no
    /// screenshot does not rewrite the source's record.
    @MainActor
    func testLibraryChangesWithNoNewScreenshotDoNotRewriteTheRecord() async throws {
        let url = self.makeRoot().appendingPathComponent("state.json")
        let library = FakeScreenshotsLibrary()
        library.status = .full
        library.assets = [Self.asset("one", age: -3_600, uti: "public.png")]
        library.exports = ["one": .bytes(Data("one-png".utf8), uniformTypeIdentifier: "public.png")]
        let sender = FakeScreenshotsSender()
        let engine = ScreenshotsSourceEngine(
            library: library, store: ScreenshotsStore(fileURL: url), sender: sender,
            timeZone: TimeZone(identifier: "America/Denver")!
        )
        engine.isPaired = { true }
        await engine.turnOn()
        await engine.confirm()
        engine.noteDelivered(localIdentifier: "one", hash: sender.sent[0].hash)
        func identity() throws -> Int {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int)
        }
        let written = try identity()
        let checkedBefore = try XCTUnwrap(engine.snapshot.lastChecked)
        for index in 0..<20 {
            library.changeResult = .delta(inserted: ["photo-\(index)"], updated: ["one"], deleted: [],
                                          token: Data("token-\(index)".utf8))
            await engine.libraryChanged()
        }
        XCTAssertEqual(try identity(), written)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(engine.snapshot.lastChecked), checkedBefore)

        library.assets.append(Self.asset("two", age: -60, uti: "public.png"))
        library.exports["two"] = .bytes(Data("two-png".utf8), uniformTypeIdentifier: "public.png")
        library.changeResult = .delta(inserted: ["two"], updated: [], deleted: [], token: Data("token-two".utf8))
        await engine.libraryChanged()
        XCTAssertNotEqual(try identity(), written)
        XCTAssertEqual(sender.sent.map(\.localIdentifier), ["one", "two"])
    }

    func testStatusRowsKeepTheWidestNameWholeAndStackAboveTheDefaultSize() {
        XCTAssertEqual(
            StatusPaneIntakeColumns.widestName(["audio", "location", ScreenshotsVocabulary.label, "import"]),
            ScreenshotsVocabulary.label
        )
        XCTAssertEqual(StatusPaneIntakeColumns.widestName([]), "")
        XCTAssertFalse(StatusPaneIntakeColumns.stacks(.large))
        XCTAssertFalse(StatusPaneIntakeColumns.stacks(.small))
        XCTAssertTrue(StatusPaneIntakeColumns.stacks(.xLarge))
        XCTAssertTrue(StatusPaneIntakeColumns.stacks(.accessibility5))
    }

    @MainActor
    func testHistoryExpiryDoesNotSendAScreenshotTwice() async {
        let png = Data("once".utf8)
        let rig = self.rig(assets: [Self.asset("once", age: -60, uti: "public.png")], exports: [
            "once": .bytes(png, uniformTypeIdentifier: "public.png"),
        ])
        await rig.engine.turnOn()
        await rig.engine.confirm()
        let sent = rig.sender.sent[0]
        rig.engine.noteDelivered(localIdentifier: "once", hash: sent.hash)
        rig.library.changeResult = .expired
        await rig.engine.libraryChanged()
        XCTAssertEqual(rig.sender.sent.count, 1)
    }

    @MainActor
    func testDeletingAQueuedScreenshotDropsItFromTransferEngineAndAdvancesBackfill() async throws {
        let root = self.makeRoot()
        let spool = TransferSpool(rootURL: root.appendingPathComponent("Transfers", isDirectory: true))
        let transferEngine = TransferEngine(
            spool: spool,
            transport: TransferTransport(),
            endpointResolver: TransferEndpointResolverStub(.unavailable("offline"))
        )
        try await transferEngine.initialize()
        let delivery = ScreenshotsTransferDelivery(
            engine: transferEngine,
            stagingURL: root.appendingPathComponent("staging", isDirectory: true)
        )
        let png = Data("queued-then-deleted".utf8)
        let hash = ScreenshotsWire.sha256Hex(png)
        let expectedItemID = ScreenshotsWire.itemID(forHash: hash)
        let expectedSpoolDir = spool.queuedDirectoryURL.appendingPathComponent(
            expectedItemID.uuidString,
            isDirectory: true
        )

        let library = FakeScreenshotsLibrary()
        library.status = .full
        library.assets = [Self.asset("shot-1", age: -60, uti: "public.png")]
        library.exports = ["shot-1": .bytes(png, uniformTypeIdentifier: "public.png")]
        let store = ScreenshotsStore(fileURL: root.appendingPathComponent("state.json"))
        let engine = ScreenshotsSourceEngine(
            library: library, store: store, sender: delivery, timeZone: TimeZone(identifier: "America/Denver")!
        )
        await engine.turnOn()
        await engine.confirm()

        XCTAssertEqual(engine.snapshot.waiting, 1)
        XCTAssertEqual(engine.snapshot.progressDone, 0)
        XCTAssertEqual(engine.snapshot.progressTotal, 1)
        let before = await transferEngine.snapshot()
        XCTAssertEqual(before.counters.queuedCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedSpoolDir.path))

        // Delete locally in Photos before delivery.
        library.assets = []
        library.changeResult = .delta(
            inserted: [], updated: [], deleted: ["shot-1"], token: Data("after-delete".utf8)
        )
        await engine.libraryChanged()

        XCTAssertEqual(engine.snapshot.waiting, 0)
        XCTAssertEqual(engine.snapshot.progressDone, 1)
        XCTAssertEqual(engine.snapshot.progressTotal, 1)
        XCTAssertFalse(engine.snapshot.backfillOpen)
        let after = await transferEngine.snapshot()
        XCTAssertEqual(after.counters.queuedCount, 0)
        XCTAssertEqual(after.counters.droppedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expectedSpoolDir.path))
    }

    @MainActor
    func testExpiredRescanDropsDeletedWaitingShotsWhileFailuresAndLostAccessKeepThem() async {
        let assets = (1...4).map { Self.asset("s\($0)", age: TimeInterval(-60 * $0), uti: "public.png") }
        let exports = Dictionary(uniqueKeysWithValues: (1...4).map {
            ("s\($0)", ScreenshotsExportResult.bytes(Data("shot-\($0)".utf8), uniformTypeIdentifier: "public.png"))
        })
        let rig = self.rig(assets: assets, exports: exports)
        await rig.engine.turnOn()
        await rig.engine.confirm()

        // copyWindow is 3, so s1..s3 are queued and s4 stays pending.
        XCTAssertEqual(rig.sender.sent.count, 3)
        XCTAssertEqual(rig.engine.snapshot.waiting, 4)
        let s1ItemID = rig.sender.sent[0].itemID

        // A failed rescan never drops waiting screenshots.
        rig.library.changeResult = .expired
        rig.library.screenshotsError = NSError(domain: "test", code: 1)
        await rig.engine.libraryChanged()
        XCTAssertTrue(rig.sender.dropped.isEmpty)
        XCTAssertEqual(rig.engine.snapshot.waiting, 4)
        XCTAssertEqual(rig.engine.snapshot.progressDone, 0)

        // Losing full access never drops waiting screenshots.
        rig.library.screenshotsError = nil
        rig.library.status = .limited
        rig.library.assets = []
        await rig.engine.libraryChanged()
        XCTAssertTrue(rig.sender.dropped.isEmpty)
        XCTAssertEqual(rig.engine.snapshot.waiting, 4)

        // With full access restored and s1 (queued) + s4 (pending) gone, rescan drops both.
        rig.library.status = .full
        rig.library.assets = [assets[1], assets[2]]
        rig.library.changeResult = .expired
        await rig.engine.libraryChanged()
        XCTAssertEqual(rig.sender.dropped, [s1ItemID])
        XCTAssertEqual(rig.engine.snapshot.progressDone, 2)
        XCTAssertEqual(rig.engine.snapshot.progressTotal, 4)
        XCTAssertEqual(rig.engine.snapshot.waiting, 2)
    }

    @MainActor
    func testLimitedBeforeAndAfterFullAccess() async {
        let rig = self.rig(assets: [])
        rig.library.status = .limited
        await rig.engine.turnOn()
        XCTAssertEqual(rig.engine.snapshot.view.sourceState, .readyToSetUp)
        XCTAssertEqual(rig.engine.snapshot.view.pageReason, ScreenshotsVocabulary.limitedAtPrompt)
        XCTAssertTrue(rig.sender.sent.isEmpty)

        rig.library.status = .full
        await rig.engine.turnOn()
        await rig.engine.confirm()
        rig.library.status = .limited
        rig.engine.refreshAccess()
        XCTAssertEqual(rig.engine.snapshot.view.sourceState, .needsAttention)
        XCTAssertEqual(rig.engine.snapshot.view.pageReason, ScreenshotsVocabulary.limitedPage)
    }

    @MainActor
    func testCapabilityFailureIsNotTheHoldLine() async {
        let published = OSAllocatedUnfairLock<[SourceCapabilityGate.Capability]>(initialState: [])
        let read = OSAllocatedUnfairLock(initialState: JournalStatusReport.failed)
        let gate = SourceCapabilityGate(
            sourceKey: ScreenshotsWire.sourceKey,
            capability: ScreenshotsWire.capability,
            read: { _ in read.withLock { $0 } },
            retryDelay: .seconds(3_600)
        )
        await gate.connect(wake: {}, publish: { capability in
            published.withLock { $0.append(capability) }
        })
        let endpoint = TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!, port: 9)
        let shot = ScreenshotsTransfer.manifest(for: Self.upload(
            bytes: Data("x".utf8), hash: ScreenshotsWire.sha256Hex(Data("x".utf8)), utiExt: "png", contentType: "image/png"
        ))
        let admitted = await gate.admits(manifest: shot, endpoint: endpoint)
        XCTAssertFalse(admitted)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(published.withLock { $0 }, [])

        read.withLock { $0 = .read(version: "3", capabilities: ["calendar"]) }
        let again = SourceCapabilityGate(
            sourceKey: ScreenshotsWire.sourceKey,
            capability: ScreenshotsWire.capability,
            read: { _ in .read(version: "3", capabilities: ["calendar"]) }
        )
        let held = expectation(description: "not listed")
        await again.connect(wake: {}, publish: { capability in
            if capability == .notListed { held.fulfill() }
        })
        _ = await again.admits(manifest: shot, endpoint: endpoint)
        await fulfillment(of: [held], timeout: 2)
    }

    @MainActor
    func testIntakeCountsAHashOnce() {
        let store = SourceIntakeStore(containerRoot: self.makeRoot(), timeZone: TimeZone(secondsFromGMT: 0)!)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(store.recordScreenshot(hash: "abc", now: now), .recorded)
        XCTAssertEqual(store.recordScreenshot(hash: "abc", now: now), .unchanged)
        guard case .ready(let snapshot) = store.load() else { return XCTFail("intake") }
        XCTAssertEqual(snapshot.screenshots.total, 1)
        XCTAssertEqual(
            SourceIntakeFormat.total(snapshot.screenshots, kind: .screenshots, locale: Locale(identifier: "en_US")),
            "1 screenshot"
        )
    }

    @MainActor
    private func waitForCount(_ engine: ScreenshotsSourceEngine) async throws {
        for _ in 0..<200 {
            if case .ready = engine.snapshot.confirm { return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func makeRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("screenshots-tests-\(UUID().uuidString)", isDirectory: true)
        self.roots.withLock { $0.append(root) }
        return root
    }

    @MainActor
    private func rig(
        assets: [ScreenshotsAsset],
        exports: [String: ScreenshotsExportResult] = [:]
    ) -> (library: FakeScreenshotsLibrary, sender: FakeScreenshotsSender, engine: ScreenshotsSourceEngine) {
        let library = FakeScreenshotsLibrary()
        library.status = .full
        library.assets = assets
        library.exports = exports
        let sender = FakeScreenshotsSender()
        let store = ScreenshotsStore(fileURL: self.makeRoot().appendingPathComponent("state.json"))
        let engine = ScreenshotsSourceEngine(
            library: library, store: store, sender: sender, timeZone: TimeZone(identifier: "America/Denver")!
        )
        engine.isPaired = { true }
        return (library, sender, engine)
    }

    private static func encodedImage(uti: String, exifDate: String) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
              let context = CGContext(
                data: nil,
                width: 2,
                height: 2,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let image = context.makeImage()
        else { return nil }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, uti as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: exifDate]] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return encoded as Data
    }

    private static func exifDate(in data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        else { return nil }
        return exif[kCGImagePropertyExifDateTimeOriginal] as? String
    }

    private static func colorSpaceName(in data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        return image.colorSpace?.name as String?
    }

    private static func asset(_ id: String, age: TimeInterval, uti: String) -> ScreenshotsAsset {
        self.asset(id, created: Date().addingTimeInterval(age), uti: uti)
    }

    private static func asset(_ id: String, created: Date, uti: String) -> ScreenshotsAsset {
        ScreenshotsAsset(
            localIdentifier: id, created: created, uniformTypeIdentifier: uti, pixelWidth: 100, pixelHeight: 100
        )
    }

    private static func upload(bytes: Data, hash: String, utiExt: String, contentType: String) -> ScreenshotsUpload {
        ScreenshotsUpload(
            localIdentifier: "local",
            itemID: ScreenshotsWire.itemID(forHash: hash),
            bytes: bytes,
            filename: ScreenshotsWire.filename(ext: utiExt),
            contentType: contentType,
            hash: hash,
            capturedAt: "2026-11-03T14:32:07-07:00",
            day: "20261103",
            segment: "143207_1",
            offsetSeconds: -7 * 3600,
            timeZoneIdentifier: "America/Denver",
            created: Date(timeIntervalSince1970: 1_762_000_000)
        )
    }

    private static func input(
        everOn: Bool,
        enabled: Bool = false,
        paused: Bool = false,
        needsSpan: Bool = false,
        access: ScreenshotsAccess,
        fullAccessWasHeld: Bool = false,
        capabilityNotListed: Bool = false
    ) -> ScreenshotsViewInput {
        ScreenshotsViewInput(
            everOn: everOn,
            enabled: enabled,
            paused: paused,
            needsSpan: needsSpan,
            access: access,
            fullAccessWasHeld: fullAccessWasHeld,
            paired: true,
            capabilityNotListed: capabilityNotListed,
            backfillOpen: false,
            progressDone: 0,
            progressTotal: 0
        )
    }

    // MARK: - Screenshots added while Photos is being read

    @MainActor
    func testScreenshotsAddedWhileAnExpiredLookReadsPhotosComeInOnce() async throws {
        let rig = self.rig(assets: [])
        let photos = PhotosHistory(rig.library)
        photos.take("counted")
        await rig.engine.turnOn()
        await rig.engine.confirm()
        rig.engine.noteDelivered(localIdentifier: "counted", hash: rig.sender.sent[0].hash)

        rig.engine.pause()
        try await Task.sleep(for: .milliseconds(50))
        photos.take("whilePaused")
        try await Task.sleep(for: .milliseconds(50))
        await rig.engine.resume()
        XCTAssertEqual(rig.sender.sent.map(\.localIdentifier), ["counted"])

        photos.expire(thenAfterTokenRead: "afterToken", thenAfterListRead: "afterList")
        await rig.engine.libraryChanged()
        await rig.engine.libraryChanged()
        XCTAssertEqual(
            rig.sender.sent.map(\.localIdentifier).sorted(),
            ["afterList", "afterToken", "counted"]
        )
        XCTAssertEqual(rig.engine.snapshot.progressTotal, 1)
        XCTAssertEqual(rig.engine.snapshot.progressDone, 1)
    }

    @MainActor
    func testAScreenshotTakenBetweenTheCountAndTheFirstConfirmIsFound() async {
        for tokenIsUnreadable in [false, true] {
            let rig = self.rig(assets: [])
            let photos = PhotosHistory(rig.library)
            photos.take("counted")
            if tokenIsUnreadable { rig.library.onCurrentTokenAsync = { nil } }
            await rig.engine.turnOn()
            photos.take("afterCount")
            guard case .ready(_, let count) = rig.engine.snapshot.confirm else { return XCTFail("count") }
            XCTAssertEqual(count, 1)
            await rig.engine.confirm()
            XCTAssertEqual(rig.sender.sent.map(\.localIdentifier), ["counted"])

            await rig.engine.libraryChanged()
            XCTAssertEqual(rig.sender.sent.map(\.localIdentifier), ["counted", "afterCount"])
            XCTAssertEqual(rig.engine.snapshot.progressTotal, 1)
        }
    }

    /// Something else can count again while the first confirm is asking Photos for what it counted.
    @MainActor
    func testACountDuringTheFirstConfirmDoesNotHideAScreenshot() async {
        let rig = self.rig(assets: [])
        let photos = PhotosHistory(rig.library)
        photos.take("counted")
        await rig.engine.turnOn()

        let asked = AsyncGate()
        let release = AsyncGate()
        let library = rig.library
        library.onAssetsBatch = { ids in
            asked.open()
            await release.wait()
            return library.assets.filter { ids.contains($0.localIdentifier) }
        }
        let confirming = Task { await rig.engine.confirm() }
        await asked.wait()
        photos.take("afterCount")
        await rig.engine.requestFullAccess()
        release.open()
        await confirming.value
        library.onAssetsBatch = nil
        XCTAssertEqual(rig.sender.sent.map(\.localIdentifier), ["counted"])

        await rig.engine.libraryChanged()
        XCTAssertEqual(rig.sender.sent.map(\.localIdentifier), ["counted", "afterCount"])
    }

    @MainActor
    func testAScreenshotTakenBeforeAPauseAndSeenDuringItGoesOnResume() async throws {
        let rig = self.rig(assets: [])
        let photos = PhotosHistory(rig.library)
        photos.take("counted")
        await rig.engine.turnOn()
        await rig.engine.confirm()

        photos.take("beforePause")
        try await Task.sleep(for: .milliseconds(50))
        rig.engine.pause()
        await rig.engine.libraryChanged()
        try await Task.sleep(for: .milliseconds(50))
        photos.take("whilePaused")
        await rig.engine.libraryChanged()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rig.sender.sent.map(\.localIdentifier), ["counted"])

        await rig.engine.resume()
        await rig.engine.libraryChanged()
        XCTAssertEqual(rig.sender.sent.map(\.localIdentifier), ["counted", "beforePause"])
    }

    // MARK: - Screenshots the journal turned away

    @MainActor
    func testRetryingARefusedScreenshotSendsTheHeldCopy() async throws {
        let rig = try await self.journalRig([("one", "one-png")])
        rig.journal.refuse(["one-png"])
        await rig.source.turnOn()
        await rig.source.confirm()
        try await self.waitUntil("refused") { rig.source.snapshot.finals.map(\.phase) == [.journalRefused] }

        await rig.source.retry("one")
        try await self.waitUntil("refused again") {
            TransferURLProtocol.requests.count == 2 && rig.source.snapshot.finals.map(\.phase) == [.journalRefused]
        }
        XCTAssertEqual(rig.source.snapshot.waiting, 0)
        let held = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertEqual(held.map(\.state), [.attention])

        rig.journal.refuse([])
        await rig.source.retry("one")
        try await self.waitUntil("delivered") {
            rig.source.snapshot.finals.isEmpty && rig.source.snapshot.waiting == 0
        }
        XCTAssertEqual(
            TransferURLProtocol.requests.compactMap(transferTestBoundaryItemID(from:)),
            Array(repeating: Self.itemID("one-png"), count: 3)
        )
        let left = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertTrue(left.isEmpty)
    }

    @MainActor
    func testARetryInAnotherTimeZoneSendsTheSameCopy() async throws {
        let rig = try await self.journalRig([("one", "one-png")])
        rig.journal.refuse(["one-png"])
        await rig.source.turnOn()
        await rig.source.confirm()
        try await self.waitUntil("refused") { rig.source.snapshot.finals.map(\.phase) == [.journalRefused] }

        rig.journal.refuse([])
        let abroad = await self.source(rig.library, rig.transfer, root: rig.root, zone: "Asia/Tokyo")
        await abroad.launch()
        await abroad.retry("one")
        await abroad.foreground()
        await abroad.foreground()
        try await self.waitUntil("delivered") {
            abroad.snapshot.finals.isEmpty && abroad.snapshot.waiting == 0
        }
        XCTAssertEqual(TransferURLProtocol.bodies.count, 2)
        XCTAssertEqual(TransferURLProtocol.bodies.first, TransferURLProtocol.bodies.last)
    }

    @MainActor
    func testTwoScreenshotsWithTheSameBytesShareOneCopyAndItsAnswer() async throws {
        let rig = try await self.journalRig([("first", "same-png"), ("second", "same-png")], online: false)
        await rig.source.turnOn()
        await rig.source.confirm()
        await rig.source.foreground()
        await rig.source.foreground()
        XCTAssertTrue(rig.source.snapshot.finals.isEmpty)
        XCTAssertEqual(rig.source.snapshot.waiting, 2)
        let copies = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertEqual(copies.count, 1)

        rig.journal.refuse(["same-png"])
        await rig.connect()
        try await self.waitUntil("both refused") {
            rig.source.snapshot.finals.map(\.phase) == [.journalRefused, .journalRefused]
        }
        XCTAssertEqual(TransferURLProtocol.requests.count, 1)

        rig.journal.refuse([])
        await rig.source.retry("second")
        try await self.waitUntil("both delivered") {
            rig.source.snapshot.finals.isEmpty && rig.source.snapshot.waiting == 0
        }
        XCTAssertEqual(TransferURLProtocol.requests.count, 2)
        XCTAssertEqual(rig.source.snapshot.progressDone, 2)
    }

    @MainActor
    func testDeletingARefusedScreenshotInPhotosDropsItsCopy() async throws {
        let rig = try await self.journalRig([("one", "same-png"), ("twin", "same-png")], online: false)
        await rig.source.turnOn()
        await rig.source.confirm()
        rig.journal.refuse(["same-png"])
        await rig.connect()
        try await self.waitUntil("both refused") { rig.source.snapshot.finals.count == 2 }

        // The other one can still be tried again, so the copy they share stays.
        rig.library.assets.removeAll { $0.localIdentifier == "one" }
        rig.library.changeResult = .delta(inserted: [], updated: [], deleted: ["one"], token: Data("next".utf8))
        await rig.source.foreground()
        XCTAssertEqual(rig.source.snapshot.finals.map(\.localIdentifier), ["twin"])
        let shared = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertEqual(shared.count, 1)

        // This time Photos can't say what changed.
        rig.library.assets = []
        rig.library.changeResult = .expired
        await rig.source.foreground()
        XCTAssertTrue(rig.source.snapshot.finals.isEmpty)
        let left = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertTrue(left.isEmpty)
        XCTAssertEqual(TransferURLProtocol.requests.count, 1)
    }

    /// Whether or not a row here still needs the copy.
    @MainActor
    func testARefusedScreenshotDeletedBeforeAnUpdateIsNotOfferedAfterIt() async throws {
        for rowLeft in [ScreenshotsPhase.journalRefused, .deleted] {
            let rig = try await self.journalRig([("gone", "gone-png"), ("kept", "kept-png")])
            rig.journal.refuse(["gone-png", "kept-png"])
            await rig.source.turnOn()
            await rig.source.confirm()
            try await self.waitUntil("both refused") { rig.source.snapshot.finals.count == 2 }
            rig.library.assets.removeAll { $0.localIdentifier == "gone" }
            let record = ScreenshotsStore(fileURL: rig.root.appendingPathComponent("state.json"))
            let row = try XCTUnwrap(record.document.items.firstIndex { $0.localIdentifier == "gone" })
            record.document.items[row].phase = rowLeft
            record.save()

            rig.journal.refuse([])
            let updated = try await self.launchAfterAnUpdate(rig)
            XCTAssertEqual(updated.copies, [Self.itemID("kept-png")])
            // The one still in Photos is offered again, so the other could have been.
            try await self.waitUntil("nothing left to send") {
                await updated.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey).isEmpty
            }
            let sent = TransferURLProtocol.requests.compactMap(transferTestBoundaryItemID(from:))
            XCTAssertEqual(sent.filter { $0 == Self.itemID("gone-png") }.count, 1)
            XCTAssertEqual(sent.filter { $0 == Self.itemID("kept-png") }.count, 2)
            try await self.waitUntil("nothing refused") { updated.source.snapshot.finals.isEmpty }
        }
    }

    /// Photos then answers as if nothing were there.
    @MainActor
    func testARefusedScreenshotKeepsItsCopyWhenPhotosCannotBeRead() async throws {
        for problem in ["limited", "unavailable", "lost during the read"] {
            let rig = try await self.journalRig([("one", "one-png")])
            rig.journal.refuse(["one-png"])
            await rig.source.turnOn()
            await rig.source.confirm()
            try await self.waitUntil("refused") { rig.source.snapshot.finals.count == 1 }

            let library = rig.library
            library.assets = []
            library.changeResult = .expired
            switch problem {
            case "limited": library.status = .limited
            case "unavailable": library.availability = .unavailable(code: 1)
            default:
                library.onAssetsBatch = { _ in
                    library.availability = .unavailable(code: 1)
                    return []
                }
            }
            let updated = try await self.launchAfterAnUpdate(rig)
            XCTAssertEqual(updated.copies, [Self.itemID("one-png")], problem)
            XCTAssertEqual(updated.source.snapshot.finals.map(\.phase), [.journalRefused], problem)
            library.onAssetsBatch = nil
        }
    }

    @MainActor
    func testARefusedScreenshotDeletedWhileOffLosesItsCopyWhenTurnedOn() async throws {
        let rig = try await self.journalRig([("one", "one-png")])
        rig.journal.refuse(["one-png"])
        await rig.source.turnOn()
        await rig.source.confirm()
        try await self.waitUntil("refused") { rig.source.snapshot.finals.count == 1 }

        rig.source.turnOff()
        rig.library.assets = []
        await rig.source.turnOn()
        XCTAssertTrue(rig.source.snapshot.finals.isEmpty)
        let left = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertTrue(left.isEmpty)
        XCTAssertEqual(TransferURLProtocol.requests.count, 1)
    }

    @MainActor
    func testRetryingARefusedScreenshotThatIsGoneDropsItsCopy() async throws {
        for goneFromTheList in [true, false] {
            let rig = try await self.journalRig([("one", "one-png")])
            rig.journal.refuse(["one-png"])
            await rig.source.turnOn()
            await rig.source.confirm()
            try await self.waitUntil("refused") { rig.source.snapshot.finals.map(\.phase) == [.journalRefused] }

            if goneFromTheList { rig.library.assets = [] } else { rig.library.exports = [:] }
            await rig.source.retry("one")
            try await self.waitUntil("gone") {
                rig.source.snapshot.finals.isEmpty && rig.source.snapshot.waiting == 0
            }
            try await self.waitUntil("no copy left") {
                await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey).isEmpty
            }
            XCTAssertEqual(TransferURLProtocol.requests.count, 1)
        }
    }

    /// Edited into something new, or into what the journal already has from another screenshot.
    @MainActor
    func testReconnectionBeforePhotosNotificationChecksTheWaitingBytes() async throws {
        let rig = try await self.journalRig([("one", "private-png")], online: false)
        await rig.source.turnOn()
        await rig.source.confirm()
        rig.library.exports["one"] = .bytes(Data("covered-png".utf8), uniformTypeIdentifier: "public.png")
        await rig.connect()
        try await self.waitUntil("edited copy delivered") { rig.source.snapshot.progressDone == 1 }
        XCTAssertEqual(TransferURLProtocol.bodies.count, 1)
        let body = try XCTUnwrap(TransferURLProtocol.bodies.first)
        XCTAssertNotNil(body.range(of: Data("covered-png".utf8)))
        XCTAssertNil(body.range(of: Data("private-png".utf8)))
    }

    @MainActor
    func testUnreadableCopyWaitsWithoutBlockingALaterScreenshot() async throws {
        let rig = try await self.journalRig([("one", "private-png"), ("two", "other-png")], online: false)
        await rig.source.turnOn()
        await rig.source.confirm()
        rig.library.exports["one"] = .failed
        await rig.connect()
        try await self.waitUntil("unreadable and delivered") { rig.source.snapshot.progressDone == 2 }
        XCTAssertEqual(TransferURLProtocol.requests.compactMap(transferTestBoundaryItemID(from:)), [Self.itemID("other-png")])
        let held = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertEqual(held.map(\.state), [.attention])
        rig.library.exports["one"] = .bytes(Data("covered-png".utf8), uniformTypeIdentifier: "public.png")
        await rig.source.retry("one")
        try await self.waitUntil("retry delivered") {
            rig.source.snapshot.finals.isEmpty && rig.source.snapshot.waiting == 0
        }
        XCTAssertEqual(TransferURLProtocol.requests.compactMap(transferTestBoundaryItemID(from:)),
                       [Self.itemID("other-png"), Self.itemID("covered-png")])
    }

    @MainActor
    func testDamagedListCannotEraseOrApproveAWaitingCopy() async throws {
        let rig = try await self.journalRig([("one", "private-png")], online: false)
        await rig.source.turnOn()
        await rig.source.confirm()
        let url = rig.root.appendingPathComponent("state.json")
        let original = try Data(contentsOf: url)
        try Data("damaged".utf8).write(to: url)
        _ = await self.source(rig.library, rig.transfer, root: rig.root)
        await rig.connect()
        try await self.waitUntil("copy held") {
            await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey).map(\.state) == [.attention]
        }
        XCTAssertTrue(TransferURLProtocol.requests.isEmpty)
        try original.write(to: url)
        let restored = await self.source(rig.library, rig.transfer, root: rig.root)
        await restored.launch()
        await restored.retry("one")
        try await self.waitUntil("recovered") { TransferURLProtocol.requests.count == 1 }
        XCTAssertEqual(TransferURLProtocol.requests.compactMap(transferTestBoundaryItemID(from:)), [Self.itemID("private-png")])
    }

    @MainActor
    func testFailedConversionHoldsTheCopyUntilPhotosCanBeReadAgain() async throws {
        let rig = try await self.journalRig([("one", "private-png")], online: false)
        await rig.source.turnOn()
        await rig.source.confirm()
        rig.library.exports["one"] = .bytes(Data("bad".utf8), uniformTypeIdentifier: "public.data")
        await rig.connect()
        try await self.waitUntil("held") { rig.source.snapshot.finals.count == 1 }
        let held = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertEqual(held.map(\.itemID), [Self.itemID("private-png")])
        XCTAssertTrue(TransferURLProtocol.requests.isEmpty)
        rig.library.exports["one"] = .bytes(Data("edited-png".utf8), uniformTypeIdentifier: "public.png")
        await rig.source.retry("one")
        try await self.waitUntil("delivered") { rig.source.snapshot.finals.isEmpty && rig.source.snapshot.waiting == 0 }
        XCTAssertEqual(TransferURLProtocol.requests.compactMap(transferTestBoundaryItemID(from:)), [Self.itemID("edited-png")])
    }

    @MainActor
    func testPhotosChangeWhileWaitingForRequestAdmissionCancelsTheOldUpload() async throws {
        let ready = AsyncGate()
        let release = AsyncGate()
        let rig = try await self.journalRig([("one", "private-png")]) {
            ready.open()
            await release.wait()
        }
        defer { release.open() }
        await rig.source.turnOn()
        await rig.source.confirm()
        try await self.waitUntil("request admission") { ready.isOpen }
        rig.library.exports["one"] = .failed
        rig.library.changeResult = .delta(inserted: [], updated: ["one"], deleted: [], token: Data("edit".utf8))
        // Only the synchronous part of the Photos callback has run. The main
        // actor has not yet reconciled the change.
        rig.source.invalidateScreenshotChecks()
        release.open()
        try await self.waitUntil("old transfer cancelled") { await rig.transfer.snapshot().counters.inFlightCount == 0 }
        XCTAssertTrue(TransferURLProtocol.requests.isEmpty)
        let held = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertEqual(held.map(\.itemID), [Self.itemID("private-png")])
        rig.library.exports["one"] = .bytes(Data("covered-png".utf8), uniformTypeIdentifier: "public.png")
        await rig.source.libraryChanged()
        try await self.waitUntil("current image delivered") { TransferURLProtocol.requests.count == 1 }
        XCTAssertEqual(TransferURLProtocol.requests.compactMap(transferTestBoundaryItemID(from:)), [Self.itemID("covered-png")])
    }

    @MainActor
    func testPhotosChangeInvalidatesAnEarlierAdmissionRead() async throws {
        let rig = try await self.journalRig([("one", "private-png")], online: false)
        await rig.source.turnOn()
        await rig.source.confirm()
        let exporting = AsyncGate()
        let release = AsyncGate()
        rig.library.onExport = { _ in
            if exporting.isOpen { return .failed }
            exporting.open()
            await release.wait()
            return .bytes(Data("private-png".utf8), uniformTypeIdentifier: "public.png")
        }
        let connecting = Task { await rig.connect() }
        defer { release.open() }
        try await self.waitUntil("admission read") { exporting.isOpen }
        rig.library.changeResult = .delta(inserted: [], updated: ["one"], deleted: [], token: Data("edit".utf8))
        await rig.source.libraryChanged()
        release.open()
        await connecting.value
        try await self.waitUntil("old read rejected") {
            await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey).map(\.state) == [.attention]
        }
        XCTAssertTrue(TransferURLProtocol.requests.isEmpty)
    }

    @MainActor
    func testVerifiedTwinDisappearsDuringTheOtherRead() async throws {
        let rig = try await self.journalRig([("one", "same-png"), ("two", "same-png")], online: false)
        await rig.source.turnOn()
        await rig.source.confirm()
        let first = OSAllocatedUnfairLock(initialState: "")
        let exporting = AsyncGate()
        let release = AsyncGate()
        rig.library.onExport = { id in
            if first.withLock({ owner in
                if owner.isEmpty { owner = id }
                return owner == id
            }) { return .bytes(Data("same-png".utf8), uniformTypeIdentifier: "public.png") }
            exporting.open()
            await release.wait()
            return .failed
        }
        let connecting = Task { await rig.connect() }
        defer { release.open() }
        try await self.waitUntil("twin export") { exporting.isOpen }
        let gone = first.withLock { $0 }
        rig.library.assets.removeAll { $0.localIdentifier == gone }
        rig.library.changeResult = .delta(inserted: [], updated: [], deleted: [gone], token: Data("next".utf8))
        await rig.source.libraryChanged()
        release.open()
        await connecting.value
        try await self.waitUntil("unverified twin held") {
            await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey).map(\.state) == [.attention]
        }
        XCTAssertTrue(TransferURLProtocol.requests.isEmpty)
    }

    @MainActor
    func testUnreadableTwinDoesNotInheritAReceiptForTheOriginal() async throws {
        let rig = try await self.journalRig([("one", "same-png"), ("two", "same-png")], online: false)
        await rig.source.turnOn()
        await rig.source.confirm()
        rig.library.exports["two"] = .failed
        await rig.connect()
        try await self.waitUntil("shared copy held") { rig.source.snapshot.finals.count == 2 }
        XCTAssertTrue(TransferURLProtocol.requests.isEmpty)
        rig.library.exports["two"] = .bytes(Data("edited-png".utf8), uniformTypeIdentifier: "public.png")
        await rig.source.retry("one")
        try await self.waitUntil("both delivered") {
            rig.source.snapshot.finals.isEmpty && rig.source.snapshot.waiting == 0
        }
        XCTAssertEqual(Set(TransferURLProtocol.requests.compactMap(transferTestBoundaryItemID(from:))),
                       [Self.itemID("same-png"), Self.itemID("edited-png")])
    }

    @MainActor
    func testAnOldAnswerDuringReplacementCannotSettleTheDetachedRow() async throws {
        let rig = self.rig(assets: [Self.asset("one", age: -60, uti: "public.png")], exports: [
            "one": .bytes(Data("one-png".utf8), uniformTypeIdentifier: "public.png"),
        ])
        await rig.engine.turnOn()
        await rig.engine.confirm()
        let old = try XCTUnwrap(rig.sender.sent.first).hash
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let exporting = AsyncGate()
        let release = AsyncGate()
        rig.library.onExport = { _ in
            if reads.withLock({ $0 += 1; return $0 }) == 2 {
                exporting.open()
                await release.wait()
            }
            return .bytes(Data("edited-png".utf8), uniformTypeIdentifier: "public.png")
        }
        rig.library.changeResult = .delta(inserted: [], updated: ["one"], deleted: [], token: Data("edit".utf8))
        let changing = Task { await rig.engine.libraryChanged() }
        defer { release.open() }
        try await self.waitUntil("replacement export") { exporting.isOpen }
        rig.engine.noteDelivered(localIdentifier: "one", hash: old)
        release.open()
        await changing.value
        XCTAssertEqual(rig.sender.sent.last?.hash, ScreenshotsWire.sha256Hex(Data("edited-png".utf8)))
    }

    @MainActor
    func testEditingFirstOwnerOfASharedCopyLeavesTheTwinAndIgnoresAnOldAnswer() async throws {
        let rig = try await self.journalRig([("one", "same-png"), ("two", "same-png")], online: false)
        await rig.source.turnOn()
        await rig.source.confirm()
        rig.library.exports["one"] = .bytes(Data("edited-png".utf8), uniformTypeIdentifier: "public.png")
        rig.library.changeResult = .delta(inserted: [], updated: ["one"], deleted: [], token: Data("edit".utf8))
        await rig.source.libraryChanged()
        let copies = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertEqual(Set(copies.map(\.itemID)), [Self.itemID("same-png"), Self.itemID("edited-png")])
        await rig.connect()
        try await self.waitUntil("both sent") { rig.source.snapshot.progressDone == 2 }
        XCTAssertEqual(Set(TransferURLProtocol.requests.compactMap(transferTestBoundaryItemID(from:))),
                       [Self.itemID("same-png"), Self.itemID("edited-png")])
    }

    @MainActor
    func testPhotosEditReplacesRefusedCopyOnChange() async throws {
        try await self.checkEdit(.delta(inserted: [], updated: ["one"], deleted: [], token: Data("next".utf8)))
    }

    @MainActor
    func testPhotosEditReplacesRefusedCopyOnRescan() async throws {
        try await self.checkEdit(.expired)
    }

    @MainActor
    private func checkEdit(_ changes: ScreenshotsChanges) async throws {
        let rig = try await self.journalRig([("one", "private-png"), ("two", "other-png")])
        await rig.transfer.noteJournalVersion("2.0.1")
        rig.journal.refuse(["private-png", "other-png"])
        await rig.source.turnOn()
        await rig.source.confirm()
        try await self.waitUntil("both refused") { rig.source.snapshot.finals.count == 2 }
        await rig.transfer.pause()
        rig.library.exports["one"] = .bytes(Data("covered-png".utf8), uniformTypeIdentifier: "public.png")
        rig.library.changeResult = changes
        await rig.source.libraryChanged()

        let items = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertEqual(items.filter { $0.state == .attention }.map(\.itemID), [Self.itemID("other-png")])
        XCTAssertEqual(items.filter { $0.state == .queued }.map(\.itemID), [Self.itemID("covered-png")])
        XCTAssertEqual(rig.source.snapshot.progressDone, 2)
        rig.journal.refuse([])
        await rig.transfer.noteJournalVersion("2.0.2")
        await rig.transfer.resume()
        try await self.waitUntil("both delivered") {
            rig.source.snapshot.finals.isEmpty && rig.source.snapshot.waiting == 0
        }
        let bodies = TransferURLProtocol.bodies.dropFirst(2)
        XCTAssertEqual(bodies.count, 2)
        XCTAssertTrue(bodies.contains { $0.range(of: Data("covered-png".utf8)) != nil })
        XCTAssertFalse(bodies.contains { $0.range(of: Data("private-png".utf8)) != nil })
    }

    @MainActor
    func testARefusedScreenshotEditedBeforeTheRetryLeavesNoEarlierCopy() async throws {
        for (edited, requests) in [("one-edited", 3), ("two-png", 2)] {
            let rig = try await self.journalRig([("one", "one-png"), ("two", "two-png")])
            rig.journal.refuse(["one-png"])
            await rig.source.turnOn()
            await rig.source.confirm()
            try await self.waitUntil("one refused, two delivered") {
                rig.source.snapshot.finals.map(\.localIdentifier) == ["one"] && rig.source.snapshot.waiting == 0
            }

            rig.library.exports["one"] = .bytes(Data(edited.utf8), uniformTypeIdentifier: "public.png")
            await rig.source.retry("one")
            try await self.waitUntil("delivered") {
                rig.source.snapshot.finals.isEmpty && rig.source.snapshot.waiting == 0
            }
            try await self.waitUntil("no copy left") {
                await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey).isEmpty
            }
            XCTAssertEqual(TransferURLProtocol.requests.count, requests)
        }
    }

    @MainActor
    func testACopyBelongsToAScreenshotThatCouldNotBeReadAgain() async throws {
        let rig = try await self.journalRig([("one", "same-png"), ("twin", "same-png")], online: false)
        await rig.source.turnOn()
        await rig.source.confirm()
        rig.journal.refuse(["same-png"])
        await rig.connect()
        try await self.waitUntil("both refused") { rig.source.snapshot.finals.count == 2 }
        let record = ScreenshotsStore(fileURL: rig.root.appendingPathComponent("state.json"))
        for index in record.document.items.indices { record.document.items[index].phase = .unreadable }
        record.save()

        rig.library.assets.removeAll { $0.localIdentifier == "one" }
        let source = await self.source(rig.library, rig.transfer, root: rig.root)
        await source.launch()
        XCTAssertEqual(source.snapshot.finals.map(\.localIdentifier), ["twin"])
        let shared = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertEqual(shared.count, 1)

        rig.library.assets = []
        rig.library.changeResult = .delta(inserted: [], updated: [], deleted: ["twin"], token: Data("next".utf8))
        await source.foreground()
        XCTAssertTrue(source.snapshot.finals.isEmpty)
        let left = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertTrue(left.isEmpty)
    }

    @MainActor
    func testARetryThatCannotReadTheScreenshotLeavesItRefused() async throws {
        let rig = try await self.journalRig([("one", "one-png")])
        rig.journal.refuse(["one-png"])
        await rig.source.turnOn()
        await rig.source.confirm()
        try await self.waitUntil("refused") { rig.source.snapshot.finals.count == 1 }

        rig.library.exports["one"] = .failed
        await rig.source.retry("one")
        try await self.waitUntil("tried") { rig.source.snapshot.waiting == 0 && !rig.source.snapshot.finals.isEmpty }
        XCTAssertEqual(rig.source.snapshot.finals.map(\.phase), [.journalRefused])

        rig.library.assets = []
        rig.library.changeResult = .delta(inserted: [], updated: [], deleted: ["one"], token: Data("next".utf8))
        await rig.source.libraryChanged()
        let left = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertTrue(left.isEmpty)
    }

    @MainActor
    func testARetryTheSourceCannotHandOverLeavesTheScreenshotRefused() async {
        for reason in ["off", "asking how far back", "limited access", "paused"] {
            let rig = self.rig(assets: [])
            let photos = PhotosHistory(rig.library)
            await rig.engine.turnOn()
            await rig.engine.confirm()
            photos.take("one")
            await rig.engine.libraryChanged()
            guard let sent = rig.sender.sent.first else { return XCTFail("not sent") }
            rig.engine.noteRefused(hash: sent.hash)
            switch reason {
            case "off": rig.engine.turnOff()
            case "asking how far back":
                rig.engine.turnOff()
                await rig.engine.turnOn()
            case "limited access": rig.library.status = .limited
            default: rig.engine.pause()
            }

            await rig.engine.retry("one")
            XCTAssertEqual(rig.engine.snapshot.finals.map(\.phase), [.journalRefused], reason)
            XCTAssertEqual(rig.engine.snapshot.waiting, 0, reason)
            XCTAssertEqual(rig.sender.sent.count, 1, reason)
        }
    }

    @MainActor
    func testTurningOffDuringARetryLeavesTheScreenshotRefused() async throws {
        let rig = try await self.journalRig([("one", "one-png")])
        rig.journal.refuse(["one-png"])
        await rig.source.turnOn()
        await rig.source.confirm()
        try await self.waitUntil("refused") { rig.source.snapshot.finals.count == 1 }

        let exporting = AsyncGate()
        let release = AsyncGate()
        rig.library.onExport = { _ in
            exporting.open()
            await release.wait()
            return .bytes(Data("one-png".utf8), uniformTypeIdentifier: "public.png")
        }
        let retrying = Task { await rig.source.retry("one") }
        await exporting.wait()
        rig.source.turnOff()
        try await self.waitUntil("refused at once") { rig.source.snapshot.finals.map(\.phase) == [.journalRefused] }
        release.open()
        await retrying.value
        try await self.waitUntil("refused still") { rig.source.snapshot.finals.map(\.phase) == [.journalRefused] }
        XCTAssertEqual(TransferURLProtocol.requests.count, 1)
    }

    @MainActor
    func testAPauseDuringAnExportHoldsTheScreenshotUntilResume() async throws {
        let rig = self.rig(assets: [])
        let photos = PhotosHistory(rig.library)
        await rig.engine.turnOn()
        await rig.engine.confirm()
        let exporting = AsyncGate()
        let release = AsyncGate()
        rig.library.onExport = { id in
            exporting.open()
            await release.wait()
            return .bytes(Data(id.utf8), uniformTypeIdentifier: "public.png")
        }
        photos.take("one")
        let look = Task { await rig.engine.libraryChanged() }
        await exporting.wait()
        try await Task.sleep(for: .milliseconds(20))
        rig.engine.pause()
        release.open()
        await look.value
        XCTAssertEqual(rig.sender.sent.count, 0)
        XCTAssertEqual(rig.engine.snapshot.waiting, 1)

        try await Task.sleep(for: .milliseconds(20))
        await rig.engine.resume()
        try await self.waitUntil("sent on resume") { rig.sender.sent.count == 1 }
    }

    @MainActor
    func testADeletionIsNoticedWhileOffOrAskingHowFarBack() async throws {
        for asking in [false, true] {
            let rig = try await self.journalRig([("one", "one-png")])
            rig.journal.refuse(["one-png"])
            await rig.source.turnOn()
            await rig.source.confirm()
            try await self.waitUntil("refused") { rig.source.snapshot.finals.count == 1 }
            rig.source.turnOff()
            if asking { await rig.source.turnOn() }

            rig.library.assets = []
            if asking { await rig.source.foreground() } else { await rig.source.libraryChanged() }
            XCTAssertTrue(rig.source.snapshot.finals.isEmpty)
            let left = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
            XCTAssertTrue(left.isEmpty)
        }
    }

    @MainActor
    func testAnAnswerForTheEarlierBytesLeavesTheEditedScreenshotOnItsWay() async throws {
        let rig = self.rig(assets: [Self.asset("one", age: -60, uti: "public.png")], exports: [
            "one": .bytes(Data("one-png".utf8), uniformTypeIdentifier: "public.png"),
        ])
        await rig.engine.turnOn()
        await rig.engine.confirm()
        let earlier = try XCTUnwrap(rig.sender.sent.first).hash
        rig.engine.noteRefused(hash: earlier)
        rig.library.exports["one"] = .bytes(Data("one-edited".utf8), uniformTypeIdentifier: "public.png")
        await rig.engine.retry("one")
        try await self.waitUntil("sent as edited") { rig.sender.sent.count == 2 }

        rig.engine.noteDelivered(localIdentifier: "one", hash: earlier)
        XCTAssertEqual(rig.engine.snapshot.waiting, 1)
        rig.engine.noteDelivered(localIdentifier: "one", hash: rig.sender.sent[1].hash)
        XCTAssertEqual(rig.engine.snapshot.waiting, 0)
    }

    /// The app stopped after the journal took them and before the rows were saved.
    @MainActor
    func testAWaitingScreenshotWithNoCopyIsSettledAtLaunch() async throws {
        let rig = try await self.journalRig(
            [("kept", "same-png"), ("twin", "same-png"), ("alone", "alone-png")], online: false
        )
        await rig.source.turnOn()
        await rig.source.confirm()
        await rig.connect()
        try await self.waitUntil("all delivered") { rig.source.snapshot.waiting == 0 }
        XCTAssertEqual(TransferURLProtocol.requests.count, 2)
        let record = ScreenshotsStore(fileURL: rig.root.appendingPathComponent("state.json"))
        for index in record.document.items.indices where record.document.items[index].localIdentifier != "kept" {
            record.document.items[index].phase = .queued
        }
        record.save()

        let source = await self.source(rig.library, rig.transfer, root: rig.root)
        XCTAssertEqual(source.snapshot.waiting, 2)
        await source.launch()
        try await self.waitUntil("nothing waiting") { source.snapshot.waiting == 0 }
        XCTAssertTrue(source.snapshot.finals.isEmpty)
        // Bytes this app knows are in don't go again. The others go under the same name as before.
        let sent = TransferURLProtocol.requests.compactMap(transferTestBoundaryItemID(from:))
        XCTAssertEqual(sent.filter { $0 == Self.itemID("same-png") }.count, 1)
        XCTAssertEqual(sent.filter { $0 == Self.itemID("alone-png") }.count, 2)
    }

    @MainActor
    func testAScreenshotRecoveredInPhotosComesInAtTheNextConfirm() async {
        let shot = Self.asset("one", age: -60, uti: "public.png")
        let rig = self.rig(assets: [shot], exports: [
            "one": .bytes(Data("one-png".utf8), uniformTypeIdentifier: "public.png"),
        ])
        await rig.engine.turnOn()
        await rig.engine.confirm()
        rig.library.assets = []
        rig.library.changeResult = .delta(inserted: [], updated: [], deleted: ["one"], token: Data("next".utf8))
        await rig.engine.libraryChanged()
        XCTAssertEqual(rig.engine.snapshot.waiting, 0)

        rig.library.assets = [shot]
        rig.library.changeResult = .delta(inserted: [], updated: [], deleted: [], token: Data("later".utf8))
        rig.engine.turnOff()
        await rig.engine.turnOn()
        await rig.engine.confirm()
        XCTAssertEqual(rig.sender.sent.map(\.localIdentifier), ["one", "one"])
        XCTAssertEqual(rig.engine.snapshot.progressTotal, 1)
        XCTAssertEqual(rig.engine.snapshot.progressDone, 0)
    }

    @MainActor
    func testAScreenshotTakenBeforeMidnightComesInWhenConfirmedAfterIt() async throws {
        let zone = TimeZone(identifier: "America/Denver")!
        let url = self.makeRoot().appendingPathComponent("state.json")
        let library = FakeScreenshotsLibrary()
        library.status = .full
        let photos = PhotosHistory(library)
        let sender = FakeScreenshotsSender()
        let counting = ScreenshotsSourceEngine(
            library: library, store: ScreenshotsStore(fileURL: url), sender: sender, timeZone: zone
        )
        await counting.turnOn()
        await counting.chooseSpan(.fromToday)

        // The same count, as if it had been made yesterday.
        let today = ScreenshotsSpan.fromToday.start(now: Date(), timeZone: zone)
        try Self.setCountedStart(
            ScreenshotsSpan.fromToday.start(now: today.addingTimeInterval(-60), timeZone: zone), in: url
        )
        photos.take("beforeMidnight", created: today.addingTimeInterval(-60))

        let source = ScreenshotsSourceEngine(
            library: library, store: ScreenshotsStore(fileURL: url), sender: sender, timeZone: zone
        )
        await source.confirm()
        await source.libraryChanged()
        XCTAssertEqual(sender.sent.map(\.localIdentifier), ["beforeMidnight"])
    }

    private static func setCountedStart(_ start: Date, in url: URL) throws {
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        record["countedStart"] = start.timeIntervalSinceReferenceDate
        try JSONSerialization.data(withJSONObject: record).write(to: url)
    }

    /// Whether the app is looked at again first, or the tap comes before that.
    @MainActor
    func testACountFromDaysAgoIsMadeAgainBeforeItIsConfirmed() async throws {
        let zone = TimeZone(identifier: "America/Denver")!
        for lookedAtFirst in [true, false] {
            let url = self.makeRoot().appendingPathComponent("state.json")
            let library = FakeScreenshotsLibrary()
            library.status = .full
            let photos = PhotosHistory(library)
            let sender = FakeScreenshotsSender()
            let counting = ScreenshotsSourceEngine(
                library: library, store: ScreenshotsStore(fileURL: url), sender: sender, timeZone: zone
            )
            await counting.turnOn()
            await counting.chooseSpan(.fromToday)
            let today = ScreenshotsSpan.fromToday.start(now: Date(), timeZone: zone)
            try Self.setCountedStart(today.addingTimeInterval(-4 * 86_400), in: url)
            photos.take("daysAgo", created: today.addingTimeInterval(-2 * 86_400))
            photos.take("today")

            let source = ScreenshotsSourceEngine(
                library: library, store: ScreenshotsStore(fileURL: url), sender: sender, timeZone: zone
            )
            if lookedAtFirst { await source.foreground() } else { await source.confirm() }
            XCTAssertEqual(sender.sent.count, 0)
            guard case .ready(_, let count) = source.snapshot.confirm else { return XCTFail("count") }
            XCTAssertEqual(count, 1)
            await source.confirm()
            await source.libraryChanged()
            XCTAssertEqual(sender.sent.map(\.localIdentifier), ["today"])
        }
    }

    @MainActor
    func testARefusedScreenshotCountsAsDoneAtTheNextConfirm() async {
        let rig = self.rig(assets: [])
        let photos = PhotosHistory(rig.library)
        await rig.engine.turnOn()
        await rig.engine.confirm()
        photos.take("one")
        await rig.engine.libraryChanged()
        guard let sent = rig.sender.sent.first else { return XCTFail("not sent") }
        rig.engine.noteRefused(hash: sent.hash)

        rig.engine.turnOff()
        await rig.engine.turnOn()
        await rig.engine.confirm()
        XCTAssertEqual(rig.engine.snapshot.progressTotal, 1)
        XCTAssertEqual(rig.engine.snapshot.progressDone, 1)
        XCTAssertFalse(rig.engine.snapshot.backfillOpen)
    }

    @MainActor
    func testTheBytesBeingSentAreSavedBeforeTheyGo() async {
        let url = self.makeRoot().appendingPathComponent("state.json")
        let library = FakeScreenshotsLibrary()
        library.status = .full
        library.assets = [Self.asset("one", age: -60, uti: "public.png")]
        library.exports = ["one": .bytes(Data("one-png".utf8), uniformTypeIdentifier: "public.png")]
        let sender = FakeScreenshotsSender()
        let saved = OSAllocatedUnfairLock<String?>(initialState: nil)
        sender.onSend = { _ in
            let data = try? Data(contentsOf: url)
            let record = data.flatMap { try? JSONDecoder().decode(ScreenshotsDocument.self, from: $0) }
            saved.withLock { $0 = record?.items.first?.hash }
        }
        let engine = ScreenshotsSourceEngine(
            library: library, store: ScreenshotsStore(fileURL: url), sender: sender,
            timeZone: TimeZone(identifier: "America/Denver")!
        )
        await engine.turnOn()
        await engine.confirm()
        XCTAssertEqual(sender.sent.count, 1)
        XCTAssertEqual(saved.withLock { $0 }, sender.sent.first?.hash)
    }

    // MARK: - A new choice after turning the source off and on

    private static let twoMonths: TimeInterval = 60 * 86_400

    @MainActor
    private func turnOffAndOn(_ source: ScreenshotsSourceEngine, choosing span: ScreenshotsSpan) async {
        source.turnOff()
        await source.turnOn()
        await source.chooseSpan(span)
        await source.confirm()
    }

    /// The same record both times: one screenshot outside the new choice, and one still in it.
    @MainActor
    func testWhatWasWaitingFollowsANewChoiceAfterOffAndOnAndStillGoesAfterANewPairing() async throws {
        for newPairing in [false, true] {
            let rig = try await self.journalRig([("old", "old-png"), ("recent", "recent-png")], online: false)
            rig.library.assets[0] = Self.asset("old", age: -Self.twoMonths, uti: "public.png")
            await rig.source.turnOn()
            await rig.source.chooseSpan(.everything)
            await rig.source.confirm()
            let source = await self.source(rig.library, rig.transfer, root: rig.root)
            await source.launch()
            XCTAssertEqual(source.snapshot.waiting, 2)

            if newPairing {
                source.restartFirstSetup()
                try await self.waitForCount(source)
                await source.chooseSpan(.last30Days)
                await source.confirm()
            } else {
                await self.turnOffAndOn(source, choosing: .last30Days)
            }
            XCTAssertEqual(source.snapshot.waiting, newPairing ? 2 : 1)
            await rig.connect()
            try await self.waitUntil("nothing waiting") { source.snapshot.waiting == 0 }
            let both = [Self.itemID("old-png"), Self.itemID("recent-png")]
            XCTAssertEqual(
                Set(TransferURLProtocol.requests.compactMap(transferTestBoundaryItemID(from:))),
                Set(newPairing ? both : [both[1]])
            )
            let left = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
            XCTAssertTrue(left.isEmpty)

            // A wider choice brings in the one left out, and nothing the journal has already.
            await self.turnOffAndOn(source, choosing: .everything)
            try await self.waitUntil("nothing waiting") { source.snapshot.waiting == 0 }
            let sent = TransferURLProtocol.requests.compactMap(transferTestBoundaryItemID(from:))
            XCTAssertEqual(sent.count, 2)
            XCTAssertEqual(Set(sent), Set(both))
        }
    }

    @MainActor
    func testARefusedScreenshotOutsideTheNewChoiceGivesUpItsCopy() async throws {
        let rig = try await self.journalRig([("old", "old-png"), ("recent", "recent-png")])
        rig.library.assets[0] = Self.asset("old", age: -Self.twoMonths, uti: "public.png")
        rig.journal.refuse(["old-png"])
        await rig.source.turnOn()
        await rig.source.chooseSpan(.everything)
        await rig.source.confirm()
        try await self.waitUntil("one refused, one delivered") {
            rig.source.snapshot.finals.count == 1 && rig.source.snapshot.waiting == 0
        }
        rig.journal.refuse([])
        rig.source.turnOff()
        XCTAssertEqual(rig.source.snapshot.finals.map(\.localIdentifier), ["old"])
        let whileOff = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertEqual(whileOff.map(\.itemID), [Self.itemID("old-png")])

        await self.turnOffAndOn(rig.source, choosing: .last30Days)
        let left = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertTrue(left.isEmpty)
        await rig.source.retry("old")
        try await self.waitUntil("nothing waiting") { rig.source.snapshot.waiting == 0 }
        XCTAssertTrue(rig.source.snapshot.finals.isEmpty)
        XCTAssertEqual(TransferURLProtocol.requests.count, 2)

        await self.turnOffAndOn(rig.source, choosing: .everything)
        try await self.waitUntil("sent after a wider choice") { TransferURLProtocol.requests.count == 3 }
        try await self.waitUntil("delivered") {
            rig.source.snapshot.waiting == 0 && rig.source.snapshot.finals.isEmpty
        }
    }

    @MainActor
    func testADownloadStillRunningOutsideTheNewChoiceIsNotSent() async {
        let rig = self.rig(assets: [Self.asset("old", age: -Self.twoMonths, uti: "public.png")])
        let exporting = AsyncGate()
        let release = AsyncGate()
        rig.library.onExport = { id in
            exporting.open()
            await release.wait()
            return .bytes(Data(id.utf8), uniformTypeIdentifier: "public.png")
        }
        await rig.engine.turnOn()
        await rig.engine.chooseSpan(.everything)
        let confirming = Task { await rig.engine.confirm() }
        await exporting.wait()
        await self.turnOffAndOn(rig.engine, choosing: .last30Days)
        release.open()
        await confirming.value
        XCTAssertEqual(rig.sender.sent.count, 0)
        XCTAssertEqual(rig.engine.snapshot.waiting, 0)
    }

    @MainActor
    func testAScreenshotFirstSeenDuringAPauseFollowsTheNewChoice() async {
        let rig = self.rig(assets: [])
        let photos = PhotosHistory(rig.library)
        await rig.engine.turnOn()
        await rig.engine.chooseSpan(.everything)
        await rig.engine.confirm()
        rig.engine.pause()
        photos.take("old", created: Date().addingTimeInterval(-Self.twoMonths))
        await rig.engine.libraryChanged()
        XCTAssertEqual(rig.engine.snapshot.waiting, 1)

        await self.turnOffAndOn(rig.engine, choosing: .last30Days)
        XCTAssertEqual(rig.sender.sent.count, 0)
        XCTAssertEqual(rig.engine.snapshot.waiting, 0)
    }

    @MainActor
    func testAScreenshotGoesUnderItsOwnTimeWhenTheOneItSharedACopyWithIsLeftOut() async throws {
        let rig = try await self.journalRig([("old", "same-png"), ("recent", "same-png")], online: false)
        rig.library.assets[0] = Self.asset("old", age: -Self.twoMonths, uti: "public.png")
        await rig.source.turnOn()
        await rig.source.chooseSpan(.everything)
        await rig.source.confirm()
        let shared = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey).map(\.manifest)
        XCTAssertEqual(shared.compactMap(ScreenshotsTransfer.localIdentifier), ["old"])

        await self.turnOffAndOn(rig.source, choosing: .last30Days)
        let own = ScreenshotsWire.placement(
            of: rig.library.assets[1].created, timeZone: TimeZone(identifier: "America/Denver")!
        )
        let copies = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey).map(\.manifest)
        XCTAssertEqual(copies.compactMap(ScreenshotsTransfer.localIdentifier), ["recent"])
        XCTAssertEqual(copies.map(\.observerIngest?.day), [own.day])
        XCTAssertEqual(copies.map(\.observerIngest?.segment), [own.segment])

        await rig.connect()
        try await self.waitUntil("delivered") { rig.source.snapshot.waiting == 0 }
        XCTAssertEqual(TransferURLProtocol.requests.count, 1)
    }

    @MainActor
    func testAnEditedScreenshotsEarlierCopyIsGoneAfterANewChoice() async throws {
        let rig = try await self.journalRig([("one", "one-png")], online: false)
        await rig.source.turnOn()
        await rig.source.confirm()
        let edited = Data("one-edited".utf8)
        rig.library.exports["one"] = .bytes(edited, uniformTypeIdentifier: "public.png")
        let record = ScreenshotsStore(fileURL: rig.root.appendingPathComponent("state.json"))
        record.document.items[0].hash = ScreenshotsWire.sha256Hex(edited)
        record.document.items[0].phase = .pending
        record.save()

        let source = await self.source(rig.library, rig.transfer, root: rig.root)
        await self.turnOffAndOn(source, choosing: .last30Days)
        let copies = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertEqual(copies.map(\.itemID), [Self.itemID("one-edited")])
    }

    /// The app stopped after the new choice was saved and before the copy it leaves out was gone.
    @MainActor
    func testACopyLeftOutOfTheNewChoiceIsGoneAfterARelaunch() async throws {
        let rig = try await self.journalRig([("old", "old-png"), ("recent", "recent-png")], online: false)
        await rig.source.turnOn()
        await rig.source.confirm()
        let url = rig.root.appendingPathComponent("state.json")
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let rows = try XCTUnwrap(record["items"] as? [[String: Any]])
        record["items"] = rows.filter { $0["localIdentifier"] as? String != "old" }
        record["turnedOnAgain"] = true
        try JSONSerialization.data(withJSONObject: record).write(to: url)

        let source = await self.source(rig.library, rig.transfer, root: rig.root)
        await source.launch()
        let left = await rig.transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        XCTAssertEqual(left.map(\.itemID), [Self.itemID("recent-png")])
    }

    // MARK: - A list that can't be saved or read

    /// A folder with something in it where the list is, so it can be neither read nor replaced.
    private struct BlockedList {
        let url: URL
        let aside: URL

        init(_ url: URL) throws {
            self.url = url
            self.aside = url.deletingLastPathComponent().appendingPathComponent("moved.json")
            try FileManager.default.moveItem(at: url, to: self.aside)
            try FileManager.default.createDirectory(
                at: url.appendingPathComponent("in-the-way", isDirectory: true), withIntermediateDirectories: true
            )
        }

        func clear() throws {
            try FileManager.default.removeItem(at: self.url)
            try FileManager.default.moveItem(at: self.aside, to: self.url)
        }
    }

    private static func savedList(_ url: URL) throws -> ScreenshotsDocument {
        try JSONDecoder().decode(ScreenshotsDocument.self, from: Data(contentsOf: url))
    }

    @MainActor
    private func open(
        _ url: URL, _ library: FakeScreenshotsLibrary, _ sender: FakeScreenshotsSender
    ) -> ScreenshotsSourceEngine {
        library.status = .full
        let engine = ScreenshotsSourceEngine(
            library: library, store: ScreenshotsStore(fileURL: url), sender: sender,
            timeZone: TimeZone(identifier: "America/Denver")!
        )
        engine.isPaired = { true }
        return engine
    }

    @MainActor
    func testAnOffThatCannotBeSavedCountsAtOnceAndIsSavedAtALaterLook() async throws {
        let url = self.makeRoot().appendingPathComponent("state.json")
        let library = FakeScreenshotsLibrary()
        let photos = PhotosHistory(library)
        let sender = FakeScreenshotsSender()
        let engine = self.open(url, library, sender)
        await engine.turnOn()
        await engine.confirm()

        let blocked = try BlockedList(url)
        engine.turnOff()
        XCTAssertFalse(engine.snapshot.enabled)
        XCTAssertTrue(engine.snapshot.choiceUnsaved)
        photos.take("late")
        await engine.libraryChanged()
        XCTAssertEqual(sender.sent.count, 0)
        XCTAssertTrue(engine.snapshot.choiceUnsaved)

        try blocked.clear()
        XCTAssertTrue(try Self.savedList(url).enabled)
        await engine.libraryChanged()
        XCTAssertFalse(engine.snapshot.choiceUnsaved)
        let nextStart = self.open(url, library, sender)
        XCTAssertTrue(nextStart.snapshot.everOn)
        XCTAssertFalse(nextStart.snapshot.enabled)
    }

    @MainActor
    func testAPauseThatCannotBeSavedCountsAtOnceAndIsSavedAtALaterLook() async throws {
        let url = self.makeRoot().appendingPathComponent("state.json")
        let library = FakeScreenshotsLibrary()
        let photos = PhotosHistory(library)
        let sender = FakeScreenshotsSender()
        let engine = self.open(url, library, sender)
        await engine.turnOn()
        await engine.confirm()

        let blocked = try BlockedList(url)
        engine.pause()
        photos.take("late")
        await engine.libraryChanged()
        XCTAssertTrue(engine.snapshot.choiceUnsaved)
        XCTAssertEqual(sender.sent.count, 0)

        try blocked.clear()
        await engine.foreground()
        XCTAssertFalse(engine.snapshot.choiceUnsaved)
        XCTAssertTrue(try Self.savedList(url).paused)
    }

    @MainActor
    func testUnsavedChoiceRetriesInForegroundAndRequestsBackgroundRefresh() async throws {
        let url = self.makeRoot().appendingPathComponent("state.json")
        let library = FakeScreenshotsLibrary()
        library.status = .full
        let sender = FakeScreenshotsSender()
        let engine = ScreenshotsSourceEngine(
            library: library,
            store: ScreenshotsStore(fileURL: url),
            sender: sender,
            timeZone: TimeZone(identifier: "America/Denver")!,
            saveRetryInterval: 0.05
        )
        engine.isPaired = { true }
        await engine.launch()
        await engine.turnOn()
        await engine.confirm()

        let blocked = try BlockedList(url)
        engine.turnOff()
        XCTAssertTrue(engine.snapshot.choiceUnsaved)
        XCTAssertTrue(engine.wantsBackgroundRefresh)

        try blocked.clear()
        try await self.waitUntil("foreground retry saves choice") { !engine.snapshot.choiceUnsaved }
        XCTAssertFalse(engine.wantsBackgroundRefresh)
        XCTAssertFalse(try Self.savedList(url).enabled)
        engine.background()
    }

    @MainActor
    func testANarrowerChoiceThatCannotBeSavedCountsAtOnceAndIsSavedAtALaterLook() async throws {
        let rig = try await self.journalRig([("old", "old-png"), ("recent", "recent-png")], online: false)
        rig.library.assets[0] = Self.asset("old", age: -Self.twoMonths, uti: "public.png")
        await rig.source.turnOn()
        await rig.source.chooseSpan(.everything)
        await rig.source.confirm()
        rig.source.turnOff()
        await rig.source.turnOn()

        let url = rig.root.appendingPathComponent("state.json")
        let blocked = try BlockedList(url)
        await rig.source.chooseSpan(.last30Days)
        XCTAssertFalse(rig.source.snapshot.choiceUnsaved)
        await rig.source.confirm()
        XCTAssertTrue(rig.source.snapshot.choiceUnsaved)
        await rig.connect()
        try await self.waitUntil("nothing waiting") { rig.source.snapshot.waiting == 0 }
        XCTAssertEqual(
            TransferURLProtocol.requests.compactMap(transferTestBoundaryItemID(from:)), [Self.itemID("recent-png")]
        )

        try blocked.clear()
        XCTAssertEqual(try Self.savedList(url).items.count, 2)
        await rig.source.libraryChanged()
        XCTAssertFalse(rig.source.snapshot.choiceUnsaved)
        XCTAssertEqual(try Self.savedList(url).items.map(\.localIdentifier), ["recent"])
    }

    /// It arrives while the source is off, and it isn't a choice.
    @MainActor
    func testAnAnswerThatCannotBeSavedIsTriedAgainWithoutANotice() async throws {
        let url = self.makeRoot().appendingPathComponent("state.json")
        let library = FakeScreenshotsLibrary()
        let photos = PhotosHistory(library)
        let sender = FakeScreenshotsSender()
        let engine = self.open(url, library, sender)
        photos.take("one")
        await engine.turnOn()
        await engine.confirm()
        engine.turnOff()

        let blocked = try BlockedList(url)
        engine.noteDelivered(localIdentifier: "one", hash: try XCTUnwrap(sender.sent.first).hash)
        XCTAssertFalse(engine.snapshot.choiceUnsaved)
        try blocked.clear()
        XCTAssertEqual(try Self.savedList(url).items.map(\.phase), [.queued])
        await engine.libraryChanged()
        XCTAssertEqual(try Self.savedList(url).items.map(\.phase), [.delivered])
    }

    @MainActor
    func testAnOffDuringASendThatDoesNotEndIsSavedWhenTheAppIsPutAway() async throws {
        let url = self.makeRoot().appendingPathComponent("state.json")
        let library = FakeScreenshotsLibrary()
        let photos = PhotosHistory(library)
        let sender = FakeScreenshotsSender()
        let sending = AsyncGate()
        let release = AsyncGate()
        sender.onSend = { _ in
            sending.open()
            await release.wait()
        }
        let engine = self.open(url, library, sender)
        photos.take("one")
        await engine.turnOn()
        let confirming = Task { await engine.confirm() }
        await sending.wait()

        let blocked = try BlockedList(url)
        engine.turnOff()
        try blocked.clear()
        XCTAssertTrue(try Self.savedList(url).enabled)
        engine.background()
        XCTAssertFalse(try Self.savedList(url).enabled)
        release.open()
        await confirming.value
    }

    /// Also when the phone is paired again before the list can be read.
    @MainActor
    func testAListThatCannotBeReadComesBackAtTheNextLook() async throws {
        for newPairing in [false, true] {
            let url = self.makeRoot().appendingPathComponent("state.json")
            let library = FakeScreenshotsLibrary()
            let photos = PhotosHistory(library)
            let sender = FakeScreenshotsSender()
            let before = self.open(url, library, sender)
            await before.turnOn()
            await before.confirm()
            let saved = try Data(contentsOf: url)

            let blocked = try BlockedList(url)
            let engine = self.open(url, library, sender)
            await engine.launch()
            XCTAssertEqual(engine.snapshot.view.sourceState, .checking)
            XCTAssertFalse(engine.snapshot.view.showChooser)
            XCTAssertFalse(engine.snapshot.view.showTurnOn)
            XCTAssertTrue(engine.wantsBackgroundRefresh)
            if newPairing { engine.restartFirstSetup() }
            photos.take("late")
            await engine.libraryChanged()
            engine.background()
            XCTAssertEqual(sender.sent.count, 0)

            try blocked.clear()
            // This saves, and the list still counts as unread.
            engine.refreshAccess()
            XCTAssertEqual(try Data(contentsOf: url), saved)
            await engine.foreground()
            XCTAssertTrue(engine.snapshot.enabled)
            XCTAssertEqual(engine.snapshot.view.showChooser, newPairing)
            XCTAssertEqual(sender.sent.map(\.localIdentifier), newPairing ? [] : ["late"])
        }
    }

    /// One that isn't a list at all, and one from a newer app.
    @MainActor
    func testADamagedListStaysUntilTheOwnerMakesANewChoice() async throws {
        var newer = ScreenshotsDocument()
        newer.schema = 2
        newer.everOn = true
        newer.enabled = true
        for bytes in [Data("not a list".utf8), try JSONEncoder().encode(newer)] {
            let root = self.makeRoot()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let url = root.appendingPathComponent("state.json")
            try bytes.write(to: url)
            let library = FakeScreenshotsLibrary()
            let engine = self.open(url, library, FakeScreenshotsSender())
            await engine.launch()
            await engine.chooseSpan(.fromToday)
            engine.background()
            XCTAssertEqual(try Data(contentsOf: url), bytes)

            await engine.confirm()
            XCTAssertTrue(try Self.savedList(url).enabled)
            let kept = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent != "state.json" }
            XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [bytes])
        }
    }

    @MainActor
    func testRefusedScreenshotsLeaveRoomForTheOnesBehindThem() async throws {
        let rig = try await self.journalRig([("a", "a"), ("b", "b"), ("c", "c"), ("d", "d"), ("e", "e")])
        rig.journal.refuse(["a", "b", "c"])
        await rig.source.turnOn()
        await rig.source.confirm()
        try await self.waitUntil("the last two delivered") { rig.source.snapshot.waiting == 0 }
        XCTAssertEqual(rig.source.snapshot.finals.map(\.localIdentifier), ["a", "b", "c"])
        XCTAssertEqual(TransferURLProtocol.requests.count, 5)
    }

    /// The app stopped after the journal answered and before the row was saved.
    @MainActor
    func testAScreenshotFoundHeldAtLaunchIsShownAndLeavesRoom() async throws {
        let rig = try await self.journalRig([("a", "a"), ("b", "b"), ("c", "c"), ("d", "d")])
        await rig.transfer.registerAttentionHook(sourceKey: ScreenshotsWire.sourceKey) { _ in }
        rig.journal.refuse(["a", "b", "c"])
        await rig.source.turnOn()
        await rig.source.confirm()
        try await self.waitUntil("held") { await rig.transfer.snapshot().counters.attentionCount == 3 }
        XCTAssertEqual(rig.source.snapshot.waiting, 4)

        let relaunched = await self.source(rig.library, rig.transfer, root: rig.root)
        await relaunched.launch()
        try await self.waitUntil("the last one delivered") { relaunched.snapshot.waiting == 0 }
        XCTAssertEqual(relaunched.snapshot.finals.map(\.localIdentifier), ["a", "b", "c"])
        XCTAssertEqual(TransferURLProtocol.requests.count, 4)
    }

    @MainActor
    func testARefusalBeforeTheSendReturnsKeepsTheHeldCopy() async {
        let rig = self.rig(assets: [Self.asset("one", age: -60, uti: "public.png")], exports: [
            "one": .bytes(Data("one-png".utf8), uniformTypeIdentifier: "public.png"),
        ])
        let source = rig.engine
        rig.sender.onSend = { upload in await source.noteRefused(hash: upload.hash) }
        await rig.engine.turnOn()
        await rig.engine.confirm()
        XCTAssertEqual(rig.engine.snapshot.finals.map(\.phase), [.journalRefused])
        XCTAssertEqual(rig.sender.dropped, [])
    }

    @MainActor
    func testARetryDuringAnotherScreenshotsExportStillGoes() async {
        let rig = self.rig(assets: [Self.asset("one", age: -60, uti: "public.png")], exports: [
            "one": .bytes(Data("one-png".utf8), uniformTypeIdentifier: "public.png"),
        ])
        await rig.engine.turnOn()
        await rig.engine.confirm()
        rig.engine.noteRefused(hash: rig.sender.sent[0].hash)

        rig.library.assets.append(Self.asset("slow", age: 0, uti: "public.png"))
        rig.library.changeResult = .delta(inserted: ["slow"], updated: [], deleted: [], token: Data("next".utf8))
        let exporting = AsyncGate()
        let release = AsyncGate()
        rig.library.onExport = { id in
            if id == "slow" {
                exporting.open()
                await release.wait()
            }
            return .bytes(Data("\(id)-png".utf8), uniformTypeIdentifier: "public.png")
        }
        let look = Task { await rig.engine.libraryChanged() }
        await exporting.wait()
        await rig.engine.retry("one")
        release.open()
        await look.value
        XCTAssertEqual(rig.sender.sent.map(\.localIdentifier), ["one", "slow", "one"])
    }

    /// The source on the real transfer engine, answered by a stand-in journal.
    private struct JournalRig {
        var root: URL
        var library: FakeScreenshotsLibrary
        var journal: StandInJournal
        var endpoint: TransferEndpointResolverStub
        var transfer: TransferEngine
        var source: ScreenshotsSourceEngine

        static let online = TransferEndpointResolution.available(
            TransferResolvedEndpoint(baseURL: URL(string: "http://127.0.0.1:7071")!)
        )

        func connect() async {
            self.endpoint.setResolution(Self.online)
            await self.transfer.endpointAvailabilityChanged()
        }
    }

    @MainActor
    private func journalRig(
        _ shots: [(id: String, bytes: String)],
        online: Bool = true,
        beforeAdmission: @escaping @Sendable () async -> Void = {}
    ) async throws -> JournalRig {
        let root = self.makeRoot()
        let library = FakeScreenshotsLibrary()
        library.status = .full
        library.assets = shots.enumerated().map { index, shot in
            Self.asset(shot.id, age: TimeInterval(-600 + index), uti: "public.png")
        }
        library.exports = Dictionary(uniqueKeysWithValues: shots.map {
            ($0.id, ScreenshotsExportResult.bytes(Data($0.bytes.utf8), uniformTypeIdentifier: "public.png"))
        })
        let journal = StandInJournal()
        self.addTeardownBlock { TransferURLProtocol.reset() }
        let endpoint = TransferEndpointResolverStub(online ? JournalRig.online : .unavailable("offline"))
        let transfer = self.makeTransferCutoverHarness(
            rootURL: root.appendingPathComponent("Transfers", isDirectory: true),
            sessionConfiguration: makeTransferTestURLSessionConfiguration(),
            endpointResolver: endpoint,
            beforeAdmission: beforeAdmission,
            appBuild: "1"
        ).engine
        try await transfer.start()
        let source = await self.source(library, transfer, root: root)
        return JournalRig(
            root: root, library: library, journal: journal, endpoint: endpoint, transfer: transfer, source: source
        )
    }

    /// The app started again after an update, in its own order, with the journal connected already.
    /// `copies` is what the queue had when it was first allowed to send.
    @MainActor
    private func launchAfterAnUpdate(
        _ rig: JournalRig
    ) async throws -> (source: ScreenshotsSourceEngine, transfer: TransferEngine, copies: [UUID]) {
        await rig.transfer.pause()
        let transfer = self.makeTransferCutoverHarness(
            rootURL: rig.root.appendingPathComponent("Transfers", isDirectory: true),
            sessionConfiguration: makeTransferTestURLSessionConfiguration(),
            endpointResolver: rig.endpoint,
            appBuild: "2"
        ).engine
        try await transfer.initialize()
        let source = await self.source(rig.library, transfer, root: rig.root)
        await transfer.noteNewConnectionEstablished()
        await source.launch()
        let copies = await transfer.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey).map(\.itemID)
        await transfer.enableDispatch()
        return (source, transfer, copies)
    }

    /// The source as the app puts it together, on the record and the queue that are there.
    @MainActor
    private func source(
        _ library: FakeScreenshotsLibrary,
        _ transfer: TransferEngine,
        root: URL,
        zone: String = "America/Denver"
    ) async -> ScreenshotsSourceEngine {
        let source = ScreenshotsSourceEngine(
            library: library,
            store: ScreenshotsStore(fileURL: root.appendingPathComponent("state.json")),
            sender: ScreenshotsTransferDelivery(
                engine: transfer,
                stagingURL: root.appendingPathComponent("staging", isDirectory: true)
            ),
            timeZone: TimeZone(identifier: zone)!
        )
        source.isPaired = { true }
        await transfer.registerScreenshotCheck { manifest in
            await source.admitsCopy(manifest)
        }
        await transfer.registerDeliveredHook(sourceKey: ScreenshotsWire.sourceKey) { manifest, _ in
            guard let localIdentifier = ScreenshotsTransfer.localIdentifier(manifest),
                  let hash = ScreenshotsTransfer.hash(manifest) else { return }
            await source.noteDelivered(localIdentifier: localIdentifier, hash: hash)
        }
        await transfer.registerAttentionHook(sourceKey: ScreenshotsWire.sourceKey) { manifest in
            guard let hash = ScreenshotsTransfer.hash(manifest) else { return }
            await source.noteRefused(hash: hash)
        }
        return source
    }

    @MainActor
    private func waitUntil(
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () async -> Bool
    ) async throws {
        for _ in 0..<250 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for \(label)", file: file, line: line)
    }

    fileprivate static func itemID(_ bytes: String) -> UUID {
        ScreenshotsWire.itemID(forHash: ScreenshotsWire.sha256Hex(Data(bytes.utf8)))
    }

    // MARK: - Phase 1 Startup & Foreground Unblock Tests

    @MainActor
    func testCatchUpConfirmAndRescanUseBatchedAssetFetchAndAsyncToken() async throws {
        let url = self.makeRoot().appendingPathComponent("state.json")
        let library = FakeScreenshotsLibrary()
        library.status = .full
        let initial = Self.asset("init-1", age: -3_600, uti: "public.png")
        let newA = Self.asset("new-a", age: -60, uti: "public.png")
        let newB = Self.asset("new-b", age: -30, uti: "public.png")
        library.assets = [initial]
        library.exports = [
            "init-1": .bytes(Data("init-1".utf8), uniformTypeIdentifier: "public.png"),
            "new-a": .bytes(Data("new-a".utf8), uniformTypeIdentifier: "public.png"),
            "new-b": .bytes(Data("new-b".utf8), uniformTypeIdentifier: "public.png"),
        ]
        library.token = Data("tok-confirm".utf8)
        let sender = FakeScreenshotsSender()
        let engine = ScreenshotsSourceEngine(
            library: library, store: ScreenshotsStore(fileURL: url), sender: sender,
            timeZone: TimeZone(identifier: "America/Denver")!
        )
        // Keep isPaired == true so confirm/catchUp + pump both run; verify confirm/catchUp use batched assets(localIdentifiers:)
        // and never call asset(localIdentifier:) for non-screenshots or already-known items (only pump's export calls asset for real screenshots).
        engine.isPaired = { true }

        await engine.turnOn()
        await engine.confirm()
        XCTAssertGreaterThanOrEqual(library.currentTokenAsyncCalls, 1)
        XCTAssertEqual(library.assetsBatchCalls, [["init-1"]])
        XCTAssertEqual(library.singleAssetCalls, ["init-1"])

        // Delta with known ID ("init-1") plus two new screenshots and two non-screenshots fetches only unknown IDs in one batch call.
        library.resetCallTracking()
        library.assets = [initial, newA, newB]
        library.changeResult = .delta(
            inserted: ["new-a", "new-b", "non-shot-1", "non-shot-2"],
            updated: ["init-1"],
            deleted: [],
            token: Data("tok-delta".utf8)
        )
        await engine.libraryChanged()
        XCTAssertEqual(library.assetsBatchCalls.count, 1)
        XCTAssertEqual(Set(library.assetsBatchCalls[0]), Set(["new-a", "new-b", "non-shot-1", "non-shot-2"]))
        XCTAssertFalse(library.assetsBatchCalls[0].contains("init-1"))
        XCTAssertEqual(Set(library.singleAssetCalls), Set(["new-a", "new-b"]))
        XCTAssertFalse(library.singleAssetCalls.contains("non-shot-1"))
        XCTAssertFalse(library.singleAssetCalls.contains("non-shot-2"))
        XCTAssertFalse(library.singleAssetCalls.contains("init-1"))

        // Expired token rescan uses currentTokenAsync().
        library.resetCallTracking()
        library.token = Data("tok-rescan".utf8)
        library.changeResult = .expired
        await engine.libraryChanged()
        XCTAssertEqual(library.currentTokenAsyncCalls, 1)
        XCTAssertEqual(library.singleAssetCalls, [])
    }

    @MainActor
    func testScreenshotsPhotoKitOffMainRunnerFilterHelperAndHardwareIsolationGuard() async throws {
        // Positive: runOffMain executes off the main thread.
        let ranOffMain = await ScreenshotsPhotoKit.runOffMain { !Thread.isMainThread }
        XCTAssertTrue(ranOffMain)
        let ranOffMainThrowing = try await ScreenshotsPhotoKit.runOffMainThrowing { !Thread.isMainThread }
        XCTAssertTrue(ranOffMainThrowing)
        // Negative twin: @MainActor body executes on the main thread.
        XCTAssertTrue(Thread.isMainThread)

        // Pure filter-before-resource helper skips non-screenshots before invoking map.
        var mappedIDs: [String] = []
        let filtered = ScreenshotsPhotoKit.filterAndMapAssets(
            [("cam-1", false), ("shot-1", true), ("cam-2", false), ("shot-2", true)],
            isScreenshot: { $0.1 },
            map: { item in
                mappedIDs.append(item.0)
                return Self.asset(item.0, age: -10, uti: "public.png")
            }
        )
        XCTAssertEqual(mappedIDs, ["shot-1", "shot-2"])
        XCTAssertEqual(filtered.map(\.localIdentifier), ["shot-1", "shot-2"])

        // Structural guard: all 6 async methods route off-main and the hardware isolation stays intact.
        let photoKitURL = StringLiteralGrepSupport.worktreeRoot()
            .appendingPathComponent("Sources/Screenshots/ScreenshotsPhotoKit.swift")
        let source = try String(contentsOf: photoKitURL, encoding: .utf8)
        XCTAssertTrue(source.contains("nonisolated final class ScreenshotsPhotoKit:"))
        let methodOffMainMarkers: [(String, String)] = [
            ("func screenshots(onOrAfter", "Self.runOffMainThrowing"),
            ("func asset(localIdentifier", "Self.runOffMain"),
            ("func assets(localIdentifiers", "Self.runOffMain"),
            ("func existing(among", "Self.runOffMain"),
            ("func changes(since", "self.photoKit.changes(since:"),
            ("func currentTokenAsync()", "self.photoKit.currentTokenAsync()"),
            ("func export(localIdentifier", "Task.detached(priority: .utility)"),
        ]
        for (signature, marker) in methodOffMainMarkers {
            let start = try XCTUnwrap(source.range(of: signature), "missing \(signature)")
            let window = source[start.lowerBound..<source.index(start.lowerBound, offsetBy: min(400, source.distance(from: start.lowerBound, to: source.endIndex)))]
            XCTAssertTrue(window.contains(marker), "\(signature) must route off-main via \(marker)")
        }
    }

    @MainActor
    func testCatchUpCoalescesLaunchAndForegroundAndWaitsForFollowUpOnChangeResumeAndBackgroundRefresh() async throws {
        let url = self.makeRoot().appendingPathComponent("state.json")
        let library = FakeScreenshotsLibrary()
        library.status = .full
        let first = Self.asset("first", age: -3_600, uti: "public.png")
        library.assets = [first]
        library.exports = ["first": .bytes(Data("first".utf8), uniformTypeIdentifier: "public.png")]
        let sender = FakeScreenshotsSender()
        let engine = ScreenshotsSourceEngine(
            library: library, store: ScreenshotsStore(fileURL: url), sender: sender,
            timeZone: TimeZone(identifier: "America/Denver")!
        )
        engine.isPaired = { true }
        await engine.turnOn()
        await engine.confirm()
        library.resetCallTracking()

        // 1. Overlapping launch() + foreground() coalesce into a single changes() pass.
        let gate = AsyncGate()
        let entered = AsyncGate()
        library.onChanges = { _ in
            entered.open()
            await gate.wait()
            return .delta(inserted: [], updated: [], deleted: [], token: Data("tok-1".utf8))
        }
        let launchTask = Task { await engine.launch() }
        await entered.wait()
        let foregroundTask = Task { await engine.foreground() }
        await Task.yield()
        gate.open()
        await launchTask.value
        await foregroundTask.value
        XCTAssertEqual(library.changesCallCount, 1)

        // 2. libraryChanged(), resume(), and backgroundRefresh() arriving mid-catchUp schedule
        //    one follow-up pass and DO NOT return until that follow-up pass completes.
        for label in ["libraryChanged", "resume", "backgroundRefresh"] {
            library.resetCallTracking()
            let pass1Entered = AsyncGate()
            let pass1Release = AsyncGate()
            let pass2Entered = AsyncGate()
            let pass2Release = AsyncGate()
            let passCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
            let pass2Completed = OSAllocatedUnfairLock<Bool>(initialState: false)
            library.onChanges = { _ in
                let pass = passCounter.withLock { n -> Int in n += 1; return n }
                if pass == 1 {
                    pass1Entered.open()
                    await pass1Release.wait()
                    return .delta(inserted: [], updated: [], deleted: [], token: Data("p1".utf8))
                } else {
                    pass2Entered.open()
                    await pass2Release.wait()
                    pass2Completed.withLock { $0 = true }
                    return .delta(inserted: [], updated: [], deleted: [], token: Data("p2".utf8))
                }
            }

            let inFlight = Task { await engine.foreground() }
            await pass1Entered.wait()
            if label == "resume" {
                engine.pause()
            }
            let follower = Task {
                switch label {
                case "libraryChanged":
                    await engine.libraryChanged()
                case "resume":
                    await engine.resume()
                default:
                    _ = await engine.backgroundRefresh()
                }
            }
            await Task.yield()
            pass1Release.open()
            await pass2Entered.wait()
            XCTAssertFalse(pass2Completed.withLock { $0 }, "\(label) must not return before pass 2 completes")
            pass2Release.open()
            await inFlight.value
            await follower.value
            XCTAssertTrue(pass2Completed.withLock { $0 }, "\(label) must finish pass 2 before returning")
            XCTAssertEqual(library.changesCallCount, 2, "\(label) should run exactly 2 passes")
        }
    }

    @MainActor
    func testMidAwaitInterruptionsLeaveStoreUnmutatedAndPreservePendingItemsOnRestart() async throws {
        // 1. turnOff(), restartFirstSetup(), and chooseSpan(_:) mid-confirm() discard partial state,
        //    and foreground() mid-confirm() does not launch .expired rescan.
        for interrupt in ["turnOff", "restartFirstSetup", "chooseSpan"] {
            let url = self.makeRoot().appendingPathComponent("confirm-\(interrupt).json")
            let library = FakeScreenshotsLibrary()
            library.status = .full
            library.assets = [Self.asset("c-1", age: -100, uti: "public.png")]
            library.exports = ["c-1": .bytes(Data("c-1".utf8), uniformTypeIdentifier: "public.png")]
            let sender = FakeScreenshotsSender()
            let store = ScreenshotsStore(fileURL: url)
            let engine = ScreenshotsSourceEngine(
                library: library, store: store, sender: sender,
                timeZone: TimeZone(identifier: "America/Denver")!
            )
            engine.isPaired = { true }
            await engine.turnOn()

            let entered = AsyncGate()
            let release = AsyncGate()
            library.onAssetsBatch = { ids in
                entered.open()
                await release.wait()
                return ids.compactMap { id in library.assets.first { $0.localIdentifier == id } }
            }
            library.changeResult = .expired
            let confirmTask = Task { await engine.confirm() }
            await entered.wait()
            // Foreground mid-confirm() must NOT run catchUp / .expired rescan!
            await engine.foreground()
            XCTAssertEqual(library.changesCallCount, 0)

            let docBeforeInterrupt = store.document
            switch interrupt {
            case "turnOff":
                engine.turnOff()
            case "restartFirstSetup":
                engine.restartFirstSetup()
            default:
                await engine.chooseSpan(.last30Days)
            }
            release.open()
            await confirmTask.value

            XCTAssertEqual(store.document.everOn, interrupt == "turnOff" ? false : docBeforeInterrupt.everOn)
            XCTAssertFalse(store.document.enabled, "\(interrupt) mid-confirm must not leave source enabled")
            XCTAssertNil(store.document.liveFloor, "\(interrupt) mid-confirm must not persist liveFloor")
            XCTAssertEqual(store.document.progressTotal, 0, "\(interrupt) mid-confirm must not persist progressTotal")
            XCTAssertEqual(sender.sent.count, 0)
        }

        // 2. turnOff() mid-catchUp .delta, and a new pairing while rescan reads the token it takes
        //    before screenshots(), leave store.document unmutated.
        do {
            let url = self.makeRoot().appendingPathComponent("delta-interrupt.json")
            let library = FakeScreenshotsLibrary()
            library.status = .full
            let first = Self.asset("d-1", age: -3_600, uti: "public.png")
            let second = Self.asset("d-2", age: -10, uti: "public.png")
            library.assets = [first]
            library.exports = [
                "d-1": .bytes(Data("d-1".utf8), uniformTypeIdentifier: "public.png"),
                "d-2": .bytes(Data("d-2".utf8), uniformTypeIdentifier: "public.png"),
            ]
            let sender = FakeScreenshotsSender()
            let store = ScreenshotsStore(fileURL: url)
            let engine = ScreenshotsSourceEngine(
                library: library, store: store, sender: sender,
                timeZone: TimeZone(identifier: "America/Denver")!
            )
            engine.isPaired = { true }
            await engine.turnOn()
            await engine.confirm()
            let savedToken = store.document.changeToken

            library.assets = [first, second]
            library.changeResult = .delta(inserted: ["d-2"], updated: [], deleted: ["d-1"], token: Data("new-tok".utf8))
            let entered = AsyncGate()
            let release = AsyncGate()
            library.onAssetsBatch = { ids in
                entered.open()
                await release.wait()
                return ids.compactMap { id in library.assets.first { $0.localIdentifier == id } }
            }
            let catchUpTask = Task { await engine.libraryChanged() }
            await entered.wait()
            engine.turnOff()
            release.open()
            await catchUpTask.value

            XCTAssertFalse(store.document.enabled)
            XCTAssertEqual(store.document.changeToken, savedToken, "interrupted delta must not advance token")
            XCTAssertNotNil(store.document.items.first { $0.localIdentifier == "d-1" }, "interrupted delta must not apply pre-await deletions")
            XCTAssertNil(store.document.items.first { $0.localIdentifier == "d-2" }, "interrupted delta must not insert new items")
        }

        do {
            let url = self.makeRoot().appendingPathComponent("rescan-interrupt.json")
            let library = FakeScreenshotsLibrary()
            library.status = .full
            let first = Self.asset("r-1", age: -3_600, uti: "public.png")
            let second = Self.asset("r-2", age: -10, uti: "public.png")
            library.assets = [first]
            library.exports = [
                "r-1": .bytes(Data("r-1".utf8), uniformTypeIdentifier: "public.png"),
                "r-2": .bytes(Data("r-2".utf8), uniformTypeIdentifier: "public.png"),
            ]
            let sender = FakeScreenshotsSender()
            let store = ScreenshotsStore(fileURL: url)
            let engine = ScreenshotsSourceEngine(
                library: library, store: store, sender: sender,
                timeZone: TimeZone(identifier: "America/Denver")!
            )
            engine.isPaired = { true }
            await engine.turnOn()
            await engine.confirm()
            let savedToken = store.document.changeToken

            library.assets = [first, second]
            library.changeResult = .expired
            let enteredToken = AsyncGate()
            let releaseToken = AsyncGate()
            library.onCurrentTokenAsync = {
                enteredToken.open()
                await releaseToken.wait()
                return Data("post-rescan-tok".utf8)
            }
            let rescanTask = Task { await engine.libraryChanged() }
            await enteredToken.wait()
            engine.restartFirstSetup()
            releaseToken.open()
            await rescanTask.value

            XCTAssertEqual(store.document.changeToken, savedToken)
            XCTAssertNil(store.document.items.first { $0.localIdentifier == "r-2" }, "interrupted rescan must not commit items")
        }

        // 3. Pending items survive restartFirstSetup() across an in-flight accept().
        do {
            let url = self.makeRoot().appendingPathComponent("accept-restart.json")
            let library = FakeScreenshotsLibrary()
            library.status = .full
            let item = Self.asset("p-1", age: -60, uti: "public.png")
            library.assets = [item]
            let png = Self.pngBytes(width: 4, height: 4)
            library.exports = ["p-1": .bytes(png, uniformTypeIdentifier: "public.png")]
            let sender = FakeScreenshotsSender()
            let store = ScreenshotsStore(fileURL: url)
            let engine = ScreenshotsSourceEngine(
                library: library, store: store, sender: sender,
                timeZone: TimeZone(identifier: "America/Denver")!
            )
            engine.isPaired = { true }
            await engine.turnOn()
            let exportEntered = AsyncGate()
            let exportRelease = AsyncGate()
            library.onExport = { _ in
                exportEntered.open()
                await exportRelease.wait()
                return .bytes(png, uniformTypeIdentifier: "public.png")
            }
            let confirmTask = Task { await engine.confirm() }
            await exportEntered.wait()
            engine.restartFirstSetup()
            exportRelease.open()
            await confirmTask.value
            // Like the others waiting, it goes once the owner says how far back again.
            XCTAssertEqual(sender.sent.count, 0)
            XCTAssertEqual(store.document.items.first { $0.localIdentifier == "p-1" }?.phase, .pending)
            try await self.waitForCount(engine)
            await engine.confirm()
            XCTAssertEqual(sender.sent.map(\.localIdentifier), ["p-1"])
            XCTAssertEqual(store.document.items.first { $0.localIdentifier == "p-1" }?.phase, .queued)
        }
    }

    @MainActor
    func testBoundedChangeTokenPersistenceForExpiredRescanLargeDeltaAndBackground() async throws {
        enum SampleError: Error { case photoKitFailed }
        let url = self.makeRoot().appendingPathComponent("persist-token.json")
        let library = FakeScreenshotsLibrary()
        library.status = .full
        let seed = Self.asset("seed", age: -3_600, uti: "public.png")
        library.assets = [seed]
        library.exports = ["seed": .bytes(Data("seed".utf8), uniformTypeIdentifier: "public.png")]
        library.token = Data("tok-0".utf8)
        let sender = FakeScreenshotsSender()
        let store = ScreenshotsStore(fileURL: url)
        let engine = ScreenshotsSourceEngine(
            library: library, store: store, sender: sender,
            timeZone: TimeZone(identifier: "America/Denver")!
        )
        engine.isPaired = { true }
        await engine.turnOn()
        await engine.confirm()

        func persistedToken() throws -> Data? {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(ScreenshotsDocument.self, from: data).changeToken
        }

        XCTAssertEqual(try persistedToken(), Data("tok-0".utf8))

        // 1. Failed .expired rescan does NOT persist a new changeToken.
        library.screenshotsError = SampleError.photoKitFailed
        library.token = Data("tok-failed-rescan".utf8)
        library.changeResult = .expired
        await engine.libraryChanged()
        XCTAssertEqual(try persistedToken(), Data("tok-0".utf8))

        // 2. Successful .expired rescan DOES persist changeToken.
        library.screenshotsError = nil
        library.token = Data("tok-rescan-ok".utf8)
        library.changeResult = .expired
        await engine.libraryChanged()
        XCTAssertEqual(try persistedToken(), Data("tok-rescan-ok".utf8))

        // 3. Large delta (>=50 IDs) DOES persist changeToken even with zero new screenshots.
        let nonScreenshots = (0..<50).map { "camera-photo-\($0)" }
        library.changeResult = .delta(
            inserted: nonScreenshots,
            updated: [],
            deleted: [],
            token: Data("tok-large-delta".utf8)
        )
        await engine.libraryChanged()
        XCTAssertEqual(try persistedToken(), Data("tok-large-delta".utf8))

        // 4. Small delta does NOT rewrite disk, then background() DOES persist the advanced token.
        library.changeResult = .delta(
            inserted: ["camera-small-1"],
            updated: [],
            deleted: [],
            token: Data("tok-bg".utf8)
        )
        await engine.libraryChanged()
        XCTAssertEqual(try persistedToken(), Data("tok-large-delta".utf8))
        engine.background()
        XCTAssertEqual(try persistedToken(), Data("tok-bg".utf8))

        // 5. PhotoKit .failed read leaves distinct prior changeToken and lastChecked untouched (positive twin: .delta advances both).
        let beforeFailureChecked = engine.snapshot.lastChecked
        let beforeFailureToken = try persistedToken()
        library.changeResult = .failed(PhotoKitChangeReadError(domain: "PHPhotosErrorDomain", code: 3301, summary: "busy"))
        try? await Task.sleep(for: .milliseconds(20))
        await engine.libraryChanged()
        engine.background()
        XCTAssertEqual(try persistedToken(), beforeFailureToken)
        XCTAssertEqual(engine.snapshot.lastChecked, beforeFailureChecked)

        library.changeResult = .delta(inserted: [], updated: [], deleted: [], token: Data("tok-after-recover".utf8))
        await engine.libraryChanged()
        engine.background()
        XCTAssertEqual(try persistedToken(), Data("tok-after-recover".utf8))
        XCTAssertNotEqual(engine.snapshot.lastChecked, beforeFailureChecked)
    }

    @MainActor
    func testRefusedScreenshotsDeletionReconciliationPairingResetAndHoldsUncounted() async throws {
        // 1. First setup and off never set holdsUncounted; returning setup and unread store do.
        let url = self.makeRoot().appendingPathComponent("state.json")
        let library = FakeScreenshotsLibrary()
        library.status = .full
        let tooBig = ScreenshotsAsset(
            localIdentifier: "too-big",
            created: Date().addingTimeInterval(-3_600),
            uniformTypeIdentifier: "public.png",
            pixelWidth: 20_000,
            pixelHeight: 20_000
        )
        let badType = Self.asset("bad-type", age: -3_500, uti: "public.heic")
        library.assets = [tooBig, badType]
        library.exports = [
            "too-big": .bytes(Data("giant".utf8), uniformTypeIdentifier: "public.png"),
            "bad-type": .bytes(Data("not-an-image".utf8), uniformTypeIdentifier: "public.heic"),
        ]
        let sender = FakeScreenshotsSender()
        let engine = ScreenshotsSourceEngine(
            library: library,
            store: ScreenshotsStore(fileURL: url),
            sender: sender,
            timeZone: TimeZone(identifier: "America/Denver")!
        )
        engine.isPaired = { true }
        XCTAssertFalse(engine.snapshot.holdsUncounted)
        XCTAssertFalse(engine.snapshot.hasRefused)

        await engine.turnOn()
        XCTAssertFalse(engine.snapshot.holdsUncounted, "first setup never holds")
        await engine.confirm()
        XCTAssertFalse(engine.snapshot.holdsUncounted)
        XCTAssertTrue(engine.snapshot.hasRefused)
        XCTAssertEqual(Set(engine.snapshot.finals.map(\.phase)), [.tooBig, .refusedType])

        // 2. Deleting .tooBig via delta (apply(deleted:)) transitions to .deleted.
        library.assets.removeAll { $0.localIdentifier == "too-big" }
        library.changeResult = .delta(inserted: [], updated: [], deleted: ["too-big"], token: Data("tok-del-1".utf8))
        await engine.libraryChanged()
        XCTAssertEqual(engine.snapshot.finals.map(\.localIdentifier), ["bad-type"])
        XCTAssertTrue(engine.snapshot.hasRefused)

        // 3. Deleting .refusedType via expired-token rescan transitions to .deleted and clears hasRefused.
        library.assets.removeAll { $0.localIdentifier == "bad-type" }
        library.changeResult = .expired
        await engine.libraryChanged()
        XCTAssertTrue(engine.snapshot.finals.isEmpty)
        XCTAssertFalse(engine.snapshot.hasRefused)

        // 4. Returning setup (turnOff -> turnOn, and restartFirstSetup) sets holdsUncounted until confirm or turnOff.
        engine.turnOff()
        XCTAssertFalse(engine.snapshot.holdsUncounted)
        await engine.turnOn()
        XCTAssertTrue(engine.snapshot.holdsUncounted)
        await engine.confirm()
        XCTAssertFalse(engine.snapshot.holdsUncounted)

        // 5. Unreadable store (listUnread) sets published holdsUncounted until store opens.
        let blocked = try BlockedList(url)
        let unreadable = self.open(url, library, FakeScreenshotsSender())
        XCTAssertTrue(unreadable.snapshot.holdsUncounted)
        try blocked.clear()
        await unreadable.launch()
        XCTAssertFalse(unreadable.snapshot.holdsUncounted)

        // 6. Pairing switch clears prior journalRefused finals AND drops held TransferEngine attention copies while keeping queued copies.
        TransferURLProtocol.reset()
        defer { TransferURLProtocol.reset() }
        let transferRoot = self.makeRoot()
        let cutover = self.makeTransferCutoverHarness(
            rootURL: transferRoot.appendingPathComponent("Transfers", isDirectory: true),
            sessionConfiguration: makeTransferTestURLSessionConfiguration(),
            endpointResolver: TransferEndpointResolverStub(JournalRig.online)
        )
        let transfer = cutover.engine
        let mirror = cutover.mirror
        self.addTeardownBlock { await transfer.pause() }
        TransferURLProtocol.handler = { request, _ in
            (
                transferTestResponse(for: request, statusCode: 400),
                Data(#"{"error":"Ingest request refused","reason_code":"segment_invalid","detail":""}"#.utf8)
            )
        }
        try await transfer.start()

        let lib2 = FakeScreenshotsLibrary()
        lib2.status = .full
        let shot = Self.asset("refused-shot", age: -1_800, uti: "public.png")
        lib2.assets = [shot]
        lib2.exports = ["refused-shot": .bytes(Self.pngBytes(width: 4, height: 4), uniformTypeIdentifier: "public.png")]
        let wired = await self.source(lib2, transfer, root: transferRoot)
        await wired.turnOn()
        await wired.confirm()
        try await self.waitUntil("screenshot refused into attention and finals") {
            wired.snapshot.hasRefused && (mirror.sources[ScreenshotsWire.sourceKey]?.attentionCount ?? 0) == 1
        }

        // Enqueue a second queued screenshot while engine is paused to verify restartFirstSetup keeps queued copies.
        await transfer.pause()
        let queuedShot = Self.asset("queued-shot", age: -900, uti: "public.png")
        lib2.assets.append(queuedShot)
        lib2.exports["queued-shot"] = .bytes(Self.pngBytes(width: 6, height: 6), uniformTypeIdentifier: "public.png")
        lib2.changeResult = .delta(inserted: ["queued-shot"], updated: [], deleted: [], token: Data("tok-q".utf8))
        await wired.libraryChanged()
        try await self.waitUntil("queued screenshot present") {
            (mirror.sources[ScreenshotsWire.sourceKey]?.queuedCount ?? 0) == 1
        }

        wired.restartFirstSetup()
        XCTAssertTrue(wired.snapshot.holdsUncounted)
        XCTAssertFalse(wired.snapshot.hasRefused)
        XCTAssertTrue(wired.snapshot.finals.isEmpty)
        try await self.waitUntil("attention copy dropped while queued copy remains") {
            (mirror.sources[ScreenshotsWire.sourceKey]?.attentionCount ?? 0) == 0
                && (mirror.sources[ScreenshotsWire.sourceKey]?.queuedCount ?? 0) == 1
        }
    }

    @MainActor
    func testOrphanHeldAndRequeuedCopiesSelfHealAcrossRelaunchAndPairedWhileUnread() async throws {
        TransferURLProtocol.reset()
        defer { TransferURLProtocol.reset() }

        // 1. Pre-existing orphan .attention copy self-heals on launch() while keeping owned .queued copies.
        let rootA = self.makeRoot()
        let cutoverA = self.makeTransferCutoverHarness(
            rootURL: rootA.appendingPathComponent("Transfers", isDirectory: true),
            sessionConfiguration: makeTransferTestURLSessionConfiguration(),
            endpointResolver: TransferEndpointResolverStub(JournalRig.online)
        )
        self.addTeardownBlock { await cutoverA.engine.pause() }
        TransferURLProtocol.handler = { request, _ in
            (
                transferTestResponse(for: request, statusCode: 400),
                Data(#"{"error":"Ingest request refused","reason_code":"segment_invalid","detail":""}"#.utf8)
            )
        }
        try await cutoverA.engine.start()

        let libA = FakeScreenshotsLibrary()
        libA.status = .full
        let refusedShot = Self.asset("orphan-refused", age: -1_800, uti: "public.png")
        libA.assets = [refusedShot]
        libA.exports = ["orphan-refused": .bytes(Self.pngBytes(width: 4, height: 4), uniformTypeIdentifier: "public.png")]
        let engineA = await self.source(libA, cutoverA.engine, root: rootA)
        await engineA.turnOn()
        await engineA.confirm()
        try await self.waitUntil("refused screenshot settles in attention") {
            engineA.snapshot.hasRefused && (cutoverA.mirror.sources[ScreenshotsWire.sourceKey]?.attentionCount ?? 0) == 1
        }

        await cutoverA.engine.pause()
        let ownedQueued = Self.asset("owned-queued", age: -900, uti: "public.png")
        libA.assets.append(ownedQueued)
        libA.exports["owned-queued"] = .bytes(Self.pngBytes(width: 6, height: 6), uniformTypeIdentifier: "public.png")
        libA.changeResult = .delta(inserted: ["owned-queued"], updated: [], deleted: [], token: Data("tok-orphan-a".utf8))
        await engineA.libraryChanged()
        try await self.waitUntil("owned queued screenshot staged") {
            (cutoverA.mirror.sources[ScreenshotsWire.sourceKey]?.queuedCount ?? 0) == 1
        }

        // Strip the refused item from state.json without setting dropHeldCopiesOwed to simulate a pre-existing orphan.
        let stateURLA = rootA.appendingPathComponent("state.json")
        var docA = try Self.savedList(stateURLA)
        docA.items.removeAll { $0.localIdentifier == "orphan-refused" }
        docA.dropHeldCopiesOwed = nil
        try JSONEncoder().encode(docA).write(to: stateURLA)

        let reopenedA = await self.source(libA, cutoverA.engine, root: rootA)
        await reopenedA.launch()
        try await self.waitUntil("orphan attention copy dropped on launch while owned queued copy stays") {
            (cutoverA.mirror.sources[ScreenshotsWire.sourceKey]?.attentionCount ?? 0) == 0
                && (cutoverA.mirror.sources[ScreenshotsWire.sourceKey]?.queuedCount ?? 0) == 1
        }

        // 2. pairedWhileUnread + TransferEngine requeue (attention -> queued) before openList() drops the orphaned requeued copy.
        let rootB = self.makeRoot()
        let cutoverB = self.makeTransferCutoverHarness(
            rootURL: rootB.appendingPathComponent("Transfers", isDirectory: true),
            sessionConfiguration: makeTransferTestURLSessionConfiguration(),
            endpointResolver: TransferEndpointResolverStub(JournalRig.online)
        )
        self.addTeardownBlock { await cutoverB.engine.pause() }
        try await cutoverB.engine.start()

        let libB = FakeScreenshotsLibrary()
        libB.status = .full
        let shotB = Self.asset("unread-refused", age: -1_800, uti: "public.png")
        libB.assets = [shotB]
        libB.exports = ["unread-refused": .bytes(Self.pngBytes(width: 5, height: 5), uniformTypeIdentifier: "public.png")]
        let engineB = await self.source(libB, cutoverB.engine, root: rootB)
        await engineB.turnOn()
        await engineB.confirm()
        try await self.waitUntil("shotB refused into attention") {
            engineB.snapshot.hasRefused && (cutoverB.mirror.sources[ScreenshotsWire.sourceKey]?.attentionCount ?? 0) == 1
        }

        await cutoverB.engine.pause()
        let queuedB = Self.asset("unread-queued", age: -900, uti: "public.png")
        libB.assets.append(queuedB)
        libB.exports["unread-queued"] = .bytes(Self.pngBytes(width: 7, height: 7), uniformTypeIdentifier: "public.png")
        libB.changeResult = .delta(inserted: ["unread-queued"], updated: [], deleted: [], token: Data("tok-unread-b".utf8))
        await engineB.libraryChanged()
        try await self.waitUntil("queuedB present") {
            (cutoverB.mirror.sources[ScreenshotsWire.sourceKey]?.queuedCount ?? 0) == 1
        }

        // Block state.json while pairing switches, and move Journal A's attention item back to queued (as followPairingIfChanged does).
        let stateURLB = rootB.appendingPathComponent("state.json")
        let blockedB = try BlockedList(stateURLB)
        let unreadB = await self.source(libB, cutoverB.engine, root: rootB)
        XCTAssertTrue(unreadB.snapshot.holdsUncounted)
        unreadB.restartFirstSetup()
        let refusedSnapshotsB = await cutoverB.engine.itemSnapshots(sourceKey: ScreenshotsWire.sourceKey)
        let refusedItemIDB = try XCTUnwrap(refusedSnapshotsB.first(where: { $0.state == .attention })?.itemID)
        let movedB = try await cutoverB.engine.retryAttention(itemID: refusedItemIDB)
        XCTAssertTrue(movedB)
        try await self.waitUntil("requeued attention copy sits in queued") {
            (cutoverB.mirror.sources[ScreenshotsWire.sourceKey]?.attentionCount ?? 0) == 0
                && (cutoverB.mirror.sources[ScreenshotsWire.sourceKey]?.queuedCount ?? 0) == 2
        }

        try blockedB.clear()
        await unreadB.launch()
        try await self.waitUntil("orphaned requeued copy dropped on launch while owned queued copy stays") {
            (cutoverB.mirror.sources[ScreenshotsWire.sourceKey]?.attentionCount ?? 0) == 0
                && (cutoverB.mirror.sources[ScreenshotsWire.sourceKey]?.queuedCount ?? 0) == 1
        }
        XCTAssertNil(try Self.savedList(stateURLB).dropHeldCopiesOwed)

        // 3. initializedCopies() failure keeps dropHeldCopiesOwed persisted and retries on foreground().
        let urlC = self.makeRoot().appendingPathComponent("state.json")
        let libC = FakeScreenshotsLibrary()
        libC.status = .full
        let senderC = FakeScreenshotsSender()
        let orphanHash = ScreenshotsWire.sha256Hex(Data("orphan-bytes".utf8))
        senderC.copiesResult = [ScreenshotsCopy(localIdentifier: "gone", hash: orphanHash, held: true)]
        let engineC = self.open(urlC, libC, senderC)
        await engineC.turnOn()
        await engineC.confirm()

        senderC.initCopiesError = URLError(.cannotOpenFile)
        engineC.restartFirstSetup()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(try Self.savedList(urlC).dropHeldCopiesOwed, true)
        XCTAssertTrue(senderC.dropped.isEmpty)

        senderC.initCopiesError = nil
        await engineC.foreground()
        XCTAssertEqual(senderC.dropped, [ScreenshotsWire.itemID(forHash: orphanHash)])
        XCTAssertNil(try Self.savedList(urlC).dropHeldCopiesOwed)
    }

    private static func pngBytes(width: Int, height: Int) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bytesPerRow = width * 4
        var raw = Data(count: bytesPerRow * height)
        let image: CGImage = raw.withUnsafeMutableBytes { ptr in
            let context = CGContext(
                data: ptr.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            return context.makeImage()!
        }
        let mutable = NSMutableData()
        let dest = CGImageDestinationCreateWithData(mutable, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
        return mutable as Data
    }
}

private nonisolated final class AsyncGate: @unchecked Sendable {
    var isOpen: Bool { self.state.withLock { $0.opened } }
    private struct State {
        var opened = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func open() {
        let waiters = self.state.withLock { s -> [CheckedContinuation<Void, Never>] in
            guard !s.opened else { return [] }
            s.opened = true
            let copy = s.waiters
            s.waiters.removeAll()
            return copy
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = self.state.withLock { s -> Bool in
                if s.opened { return true }
                s.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}

/// Takes every upload except the ones named here, which it turns away.
private nonisolated final class StandInJournal: Sendable {
    private let refused = OSAllocatedUnfairLock<Set<UUID>>(initialState: [])

    init() {
        TransferURLProtocol.reset()
        TransferURLProtocol.handler = { [refused] request, body in
            if let itemID = transferTestBoundaryItemID(from: request), refused.withLock({ $0.contains(itemID) }) {
                let answer = #"{"error":"Ingest request refused","reason_code":"segment_invalid","detail":""}"#
                return (transferTestResponse(for: request, statusCode: 400), Data(answer.utf8))
            }
            return (
                transferTestResponse(for: request, statusCode: 200),
                transferTestMatchingReceipt(body: body, contentType: request.value(forHTTPHeaderField: "Content-Type"))
            )
        }
    }

    func refuse(_ bytes: [String]) {
        let itemIDs = Set(bytes.map(ScreenshotsSourceTests.itemID))
        self.refused.withLock { $0 = itemIDs }
    }
}

/// Photos as it keeps its changes: a token is a place in the order screenshots were added, and
/// the changes since it are the ones after that place.
private nonisolated final class PhotosHistory: Sendable {
    private struct State {
        var added: [String] = []
        var expired = false
        var afterTokenRead: String?
        var afterListRead: String?
    }

    private let library: FakeScreenshotsLibrary
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(_ library: FakeScreenshotsLibrary) {
        self.library = library
        library.onCurrentTokenAsync = {
            let token = self.token()
            if let id = self.state.withLock({ $0.afterTokenRead.take() }) { self.take(id) }
            return token
        }
        library.onListed = {
            if let id = self.state.withLock({ $0.afterListRead.take() }) { self.take(id) }
        }
        library.onChanges = { token in
            let expired = self.state.withLock { state in
                defer { state.expired = false }
                return state.expired
            }
            guard !expired, let token, let place = Int(String(decoding: token, as: UTF8.self)) else { return .expired }
            let added = self.state.withLock { Array($0.added.dropFirst(place)) }
            return .delta(inserted: added, updated: [], deleted: [], token: self.token())
        }
    }

    func take(_ id: String, created: Date = Date()) {
        self.library.exports[id] = .bytes(Data(id.utf8), uniformTypeIdentifier: "public.png")
        self.library.assets.append(ScreenshotsAsset(
            localIdentifier: id, created: created, uniformTypeIdentifier: "public.png", pixelWidth: 100, pixelHeight: 100
        ))
        self.state.withLock { $0.added.append(id) }
    }

    /// The next look can't read the changes. One screenshot arrives just after that look reads the
    /// current token, and one just after it reads the list.
    func expire(thenAfterTokenRead tokenShot: String, thenAfterListRead listShot: String) {
        self.state.withLock {
            $0.expired = true
            $0.afterTokenRead = tokenShot
            $0.afterListRead = listShot
        }
    }

    private func token() -> Data {
        Data(String(self.state.withLock { $0.added.count }).utf8)
    }
}

private nonisolated final class FakeScreenshotsLibrary: ScreenshotsLibrary, @unchecked Sendable {
    private struct State {
        var status: ScreenshotsAccess = .notDetermined
        var availability: PhotosLibraryAvailabilityState = .available
        var assets: [ScreenshotsAsset] = []
        var exports: [String: ScreenshotsExportResult] = [:]
        var changeResult: ScreenshotsChanges = .delta(inserted: [], updated: [], deleted: [], token: Data("token".utf8))
        var token = Data("token".utf8)
        var screenshotsError: (any Error)?
        var assetsBatchCalls: [[String]] = []
        var singleAssetCalls: [String] = []
        var currentTokenAsyncCalls = 0
        var changesCallCount = 0
        var onChanges: (@Sendable (Data?) async -> ScreenshotsChanges)?
        var onAssetsBatch: (@Sendable ([String]) async -> [ScreenshotsAsset])?
        var onCurrentTokenAsync: (@Sendable () async -> Data?)?
        var onListed: (@Sendable () -> Void)?
        var onExport: (@Sendable (String) async -> ScreenshotsExportResult)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var status: ScreenshotsAccess {
        get { self.state.withLock { $0.status } }
        set { self.state.withLock { $0.status = newValue } }
    }
    var availability: PhotosLibraryAvailabilityState {
        get { self.state.withLock { $0.availability } }
        set { self.state.withLock { $0.availability = newValue } }
    }
    var assets: [ScreenshotsAsset] {
        get { self.state.withLock { $0.assets } }
        set { self.state.withLock { $0.assets = newValue } }
    }
    var exports: [String: ScreenshotsExportResult] {
        get { self.state.withLock { $0.exports } }
        set { self.state.withLock { $0.exports = newValue } }
    }
    var changeResult: ScreenshotsChanges {
        get { self.state.withLock { $0.changeResult } }
        set { self.state.withLock { $0.changeResult = newValue } }
    }
    var token: Data {
        get { self.state.withLock { $0.token } }
        set { self.state.withLock { $0.token = newValue } }
    }
    var screenshotsError: (any Error)? {
        get { self.state.withLock { $0.screenshotsError } }
        set { self.state.withLock { $0.screenshotsError = newValue } }
    }
    var assetsBatchCalls: [[String]] { self.state.withLock { $0.assetsBatchCalls } }
    var singleAssetCalls: [String] { self.state.withLock { $0.singleAssetCalls } }
    var currentTokenAsyncCalls: Int { self.state.withLock { $0.currentTokenAsyncCalls } }
    var changesCallCount: Int { self.state.withLock { $0.changesCallCount } }
    var onChanges: (@Sendable (Data?) async -> ScreenshotsChanges)? {
        get { self.state.withLock { $0.onChanges } }
        set { self.state.withLock { $0.onChanges = newValue } }
    }
    var onAssetsBatch: (@Sendable ([String]) async -> [ScreenshotsAsset])? {
        get { self.state.withLock { $0.onAssetsBatch } }
        set { self.state.withLock { $0.onAssetsBatch = newValue } }
    }
    var onCurrentTokenAsync: (@Sendable () async -> Data?)? {
        get { self.state.withLock { $0.onCurrentTokenAsync } }
        set { self.state.withLock { $0.onCurrentTokenAsync = newValue } }
    }
    var onListed: (@Sendable () -> Void)? {
        get { self.state.withLock { $0.onListed } }
        set { self.state.withLock { $0.onListed = newValue } }
    }
    var onExport: (@Sendable (String) async -> ScreenshotsExportResult)? {
        get { self.state.withLock { $0.onExport } }
        set { self.state.withLock { $0.onExport = newValue } }
    }

    func resetCallTracking() {
        self.state.withLock {
            $0.assetsBatchCalls = []
            $0.singleAssetCalls = []
            $0.currentTokenAsyncCalls = 0
            $0.changesCallCount = 0
        }
    }

    func access() -> ScreenshotsAccess { self.status }
    func libraryAvailability() -> PhotosLibraryAvailabilityState { self.availability }
    func requestAccess() async -> ScreenshotsAccess {
        self.state.withLock { state in
            if state.status == .notDetermined { state.status = .full }
            return state.status
        }
    }
    func screenshots(onOrAfter start: Date) async throws -> [ScreenshotsAsset] {
        let (error, assets, onListed) = self.state.withLock { ($0.screenshotsError, $0.assets, $0.onListed) }
        if let error { throw error }
        onListed?()
        return assets.filter { $0.created >= start }
    }
    func asset(localIdentifier: String) async -> ScreenshotsAsset? {
        self.state.withLock { state in
            state.singleAssetCalls.append(localIdentifier)
            return state.assets.first { $0.localIdentifier == localIdentifier }
        }
    }
    func assets(localIdentifiers: [String]) async -> [ScreenshotsAsset] {
        guard !localIdentifiers.isEmpty else { return [] }
        let hook = self.state.withLock { state -> (@Sendable ([String]) async -> [ScreenshotsAsset])? in
            state.assetsBatchCalls.append(localIdentifiers)
            return state.onAssetsBatch
        }
        if let hook {
            return await hook(localIdentifiers)
        }
        let wanted = Set(localIdentifiers)
        return self.state.withLock { state in
            state.assets.filter { wanted.contains($0.localIdentifier) }
        }
    }
    func changes(since token: Data?) async -> ScreenshotsChanges {
        let (hook, fallback) = self.state.withLock { state -> ((@Sendable (Data?) async -> ScreenshotsChanges)?, ScreenshotsChanges) in
            state.changesCallCount += 1
            return (state.onChanges, state.changeResult)
        }
        if let hook {
            return await hook(token)
        }
        return fallback
    }
    func currentToken() -> Data? { self.token }
    func currentTokenAsync() async -> Data? {
        let (hook, fallback) = self.state.withLock { state -> ((@Sendable () async -> Data?)?, Data) in
            state.currentTokenAsyncCalls += 1
            return (state.onCurrentTokenAsync, state.token)
        }
        if let hook {
            return await hook()
        }
        return fallback
    }
    func export(localIdentifier: String) async -> ScreenshotsExportResult {
        let (hook, fallback) = self.state.withLock { ($0.onExport, $0.exports[localIdentifier] ?? .missing) }
        if let hook {
            return await hook(localIdentifier)
        }
        return fallback
    }
    func setObserving(_ on: Bool) {}
}

private nonisolated final class FakeScreenshotsSender: ScreenshotsSending, @unchecked Sendable {
    private let storage = OSAllocatedUnfairLock<([ScreenshotsUpload], [UUID], [ScreenshotsCopy], (any Error)?)>(initialState: ([], [], [], nil))
    private let sendHook = OSAllocatedUnfairLock<(@Sendable (ScreenshotsUpload) async -> Void)?>(initialState: nil)

    var onSend: (@Sendable (ScreenshotsUpload) async -> Void)? {
        get { self.sendHook.withLock { $0 } }
        set { self.sendHook.withLock { $0 = newValue } }
    }

    var sent: [ScreenshotsUpload] {
        get { self.storage.withLock { $0.0 } }
        set { self.storage.withLock { $0.0 = newValue } }
    }

    var dropped: [UUID] {
        get { self.storage.withLock { $0.1 } }
        set { self.storage.withLock { $0.1 = newValue } }
    }

    var copiesResult: [ScreenshotsCopy] {
        get { self.storage.withLock { $0.2 } }
        set { self.storage.withLock { $0.2 = newValue } }
    }

    var initCopiesError: (any Error)? {
        get { self.storage.withLock { $0.3 } }
        set { self.storage.withLock { $0.3 = newValue } }
    }

    func send(_ upload: ScreenshotsUpload) async throws {
        self.storage.withLock { $0.0.append(upload) }
        await self.onSend?(upload)
    }

    func drop(itemID: UUID) async {
        self.storage.withLock {
            $0.1.append(itemID)
            $0.2.removeAll { ScreenshotsWire.itemID(forHash: $0.hash) == itemID }
        }
    }

    func copies() async -> [ScreenshotsCopy] {
        self.storage.withLock { $0.2 }
    }

    func initializedCopies() async throws -> [ScreenshotsCopy] {
        if let error = self.storage.withLock({ $0.3 }) {
            throw error
        }
        return self.storage.withLock { $0.2 }
    }
}
