// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

nonisolated final class ScreencastManagerLifecycleTests: XCTestCase {
    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        self.tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreencastManagerLifecycleTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.tempDirectory, withIntermediateDirectories: true)
        self.suiteName = "ScreencastManagerLifecycleTests.\(UUID().uuidString)"
        self.defaults = UserDefaults(suiteName: self.suiteName)
        self.defaults.removePersistentDomain(forName: self.suiteName)
    }

    override func tearDown() {
        self.defaults.removePersistentDomain(forName: self.suiteName)
        self.defaults = nil
        self.suiteName = nil
        try? FileManager.default.removeItem(at: self.tempDirectory)
        self.tempDirectory = nil
        super.tearDown()
    }

    @MainActor
    func testLaunchForegroundDarwinAndResumeAllCallReconcile() async throws {
        for (index, reason) in [ScreencastReconcileReason.launch, .foreground, .mobileSegmentResume].enumerated() {
            self.defaults.removePersistentDomain(forName: self.suiteName)
            try self.write(
                ScreencastFixtures.runtime(revision: Int64(index + 1)),
                relativePath: MobileSegmentScreencastPaths.runtimeRelativePath()
            )
            let log = ScreencastCallLog()
            let manager = self.makeManager(callLog: log)

            await manager.reconcileScreencast(reason: reason)

            XCTAssertEqual(log.entries, ["reconcileActiveSegments", "startBoundary"], "reason \(reason.rawValue)")
        }

        self.defaults.removePersistentDomain(forName: self.suiteName)
        try self.write(ScreencastFixtures.runtime(revision: 10), relativePath: MobileSegmentScreencastPaths.runtimeRelativePath())
        let log = ScreencastCallLog()
        let darwin = StubScreencastDarwin()
        let manager = self.makeManager(callLog: log, darwin: darwin)
        manager.startObservingDarwin()

        darwin.fire()
        await self.yieldToMainActor()

        XCTAssertEqual(log.entries, ["reconcileActiveSegments", "startBoundary"])
    }

    @MainActor
    func testReceiptsSurviveRelaunchWithoutSharedStorageOrAnAttempt() async {
        let clock = MockObserverClock(now: ScreencastFixtures.start)
        let darwin = StubScreencastDarwin()
        let calls = ScreencastCallLog()
        func make() -> ScreencastManager {
            ScreencastManager(
                engine: FakeScreencastEngine(callLog: calls),
                uploader: FakeScreencastUploader(callLog: calls),
                clock: clock, defaults: nil, localDefaults: self.defaults,
                rootURLProvider: { throw CocoaError(.fileNoSuchFile) }, darwin: darwin
            )
        }
        let manager = make()
        XCTAssertTrue(manager.diagnosticLines(captured: nil).isEmpty)
        manager.startObservingDarwin()
        var dates: [String] = []
        for _ in 0..<6 {
            dates.append(clock.now().ISO8601Format())
            darwin.fire(.handlerInitialized)
            clock.advance(by: 1)
        }
        manager.stopObservingDarwin()
        darwin.fire(.handlerInitialized)
        await self.yieldToMainActor()
        XCTAssertTrue(calls.entries.isEmpty)
        let restored = make()
        XCTAssertEqual(restored.state, .off)
        XCTAssertFalse(restored.isEnrolled)
        let log = DiagnosticLog()
        log.sourceDiagnostics = [{ restored.diagnosticLines(captured: nil) }]
        let report = await log.report(tunnel: TunnelManager(), syncState: [], now: clock.now())
        XCTAssertTrue(report.contains("handlerSignalReceived=" + dates.suffix(5).joined(separator: ",")))
        XCTAssertFalse(report.contains("screen attempt:"))
        XCTAssertFalse(report.contains(" launch="))
    }

    @MainActor
    func testSignalIsIndependentOfChangesAndCannotExtendStart() async {
        let calls = ScreencastCallLog()
        let clock = MockObserverClock(now: ScreencastFixtures.start)
        let darwin = StubScreencastDarwin()
        let manager = ScreencastManager(
            engine: FakeScreencastEngine(callLog: calls),
            uploader: FakeScreencastUploader(callLog: calls),
            clock: clock, defaults: nil, localDefaults: self.defaults,
            rootURLProvider: { self.tempDirectory }, darwin: darwin
        )
        manager.startObservingDarwin()
        manager.notePickerButtonMissing()
        XCTAssertEqual(manager.state, .off)
        XCTAssertTrue(manager.diagnosticLines(captured: nil).first?.contains("pickerButtonMissing=") == true)
        darwin.fire(.changed)
        await self.yieldToMainActor()
        XCTAssertFalse(manager.diagnosticLines(captured: nil).joined().contains("handlerSignalReceived="))
        manager.notePickerWillOpen()
        let pending = manager.state
        guard case .starting = pending else { return XCTFail("expected a pending start") }
        let before = calls.entries
        clock.advance(by: 3)
        darwin.fire(.handlerInitialized)
        await self.yieldToMainActor()
        XCTAssertEqual(calls.entries, before)
        XCTAssertEqual(manager.state, pending)
        XCTAssertTrue(manager.diagnosticLines(captured: nil).first?.contains("handlerSignalReceived=") == true)
    }

    @MainActor
    func testDarwinCenterKeepsBothObserversAcrossRestart() async {
        let center = ScreencastDarwinNotificationCenter()
        var received: [ScreencastDarwinEvent] = []
        let signal = expectation(description: "handler receipt")
        let changed = expectation(description: "change wake")
        center.start { _ in XCTFail("old observer still registered") }
        center.start { event in
            received.append(event)
            switch event {
            case .changed: changed.fulfill()
            case .handlerInitialized: signal.fulfill()
            }
        }
        ScreencastDarwinEvent.handlerInitialized.post()
        await fulfillment(of: [signal], timeout: 3)
        XCTAssertEqual(received, [.handlerInitialized])
        center.postChanged()
        await fulfillment(of: [changed], timeout: 3)
        XCTAssertEqual(received, [.handlerInitialized, .changed])
        center.stop()

        let control = ScreencastDarwinNotificationCenter()
        let nextSignal = expectation(description: "new handler receipt")
        let nextChange = expectation(description: "new change wake")
        control.start { event in
            switch event {
            case .changed: nextChange.fulfill()
            case .handlerInitialized: nextSignal.fulfill()
            }
        }
        ScreencastDarwinEvent.handlerInitialized.post()
        control.postChanged()
        await fulfillment(of: [nextSignal, nextChange], timeout: 3)
        control.stop()
        XCTAssertEqual(received, [.handlerInitialized, .changed])
    }
}

private extension ScreencastManagerLifecycleTests {
    @MainActor
    func makeManager(
        callLog: ScreencastCallLog,
        darwin: StubScreencastDarwin = StubScreencastDarwin()
    ) -> ScreencastManager {
        ScreencastManager(
            engine: FakeScreencastEngine(callLog: callLog),
            uploader: FakeScreencastUploader(callLog: callLog),
            clock: MockObserverClock(now: ScreencastFixtures.start),
            defaults: self.defaults,
            rootURLProvider: { self.tempDirectory },
            darwin: darwin
        )
    }

    func write<T: Encodable>(_ value: T, relativePath: String) throws {
        let url = MobileSegmentScreencastPaths.url(root: self.tempDirectory, relativePath: relativePath)
        try MobileSegmentScreencastJSONStore.write(value, to: url)
    }

    @MainActor
    func yieldToMainActor() async {
        await Task.yield()
        await Task.yield()
    }
}
