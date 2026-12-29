// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import os
import SolstoneSPL
import XCTest

final class LoopbackGuardTests: XCTestCase {
    /// Stands in for iOS.
    nonisolated private final class FakeTime: Sendable {
        private struct State {
            var isGranted = true
            var began = 0
            var ended: [Int] = []
            var timeCalled: (@MainActor @Sendable () -> Void)?
            var onBegin: (@Sendable () -> Void)?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        var began: Int { self.state.withLock { $0.began } }
        var ended: [Int] { self.state.withLock { $0.ended } }

        /// Runs while a request is being given its time.
        func onBegin(_ run: @escaping @Sendable () -> Void) { self.state.withLock { $0.onBegin = run } }
        func refuse() { self.state.withLock { $0.isGranted = false } }
        var lastCall: (@MainActor @Sendable () -> Void)? { self.state.withLock { $0.timeCalled } }
        @MainActor func call() { self.lastCall?() }

        var time: LoopbackBackgroundTime {
            LoopbackBackgroundTime(system: .init(
                begin: { timeCalled in
                    self.state.withLock { $0.onBegin }?()
                    return self.state.withLock { state in
                        guard state.isGranted else { return nil }
                        state.began += 1
                        state.timeCalled = timeCalled
                        return state.began
                    }
                },
                end: { id in self.state.withLock { $0.ended.append(id) } }
            ))
        }
    }

    /// Answers whether the port is ours, counts how often it is asked, and can hold each answer
    /// back until it is let go.
    nonisolated private final class FakePort: Sendable {
        private struct State {
            var isOurs = true
            var misses = 0
            var looks = 0
            var isHolding = false
            var held: [Int: CheckedContinuation<Void, Never>] = [:]
        }

        private let state = OSAllocatedUnfairLock(uncheckedState: State())
        var looks: Int { self.state.withLockUnchecked { $0.looks } }
        var held: Int { self.state.withLockUnchecked { $0.held.count } }
        func isOurs(_ isOurs: Bool) { self.state.withLockUnchecked { $0.isOurs = isOurs } }
        /// The next look doesn't find it, though it is there.
        func missOnce() { self.state.withLockUnchecked { $0.misses = 1 } }
        func hold(_ isHolding: Bool) { self.state.withLockUnchecked { $0.isHolding = isHolding } }
        func letGo(_ look: Int) { self.state.withLockUnchecked { $0.held.removeValue(forKey: look) }?.resume() }

        func look() async -> Bool {
            let (isHolding, number) = self.state.withLockUnchecked { state in
                state.looks += 1
                return (state.isHolding, state.looks)
            }
            if isHolding {
                await withCheckedContinuation { continuation in self.state.withLockUnchecked { $0.held[number] = continuation } }
            }
            return self.state.withLockUnchecked { state in
                guard state.misses == 0 else {
                    state.misses -= 1
                    return false
                }
                return state.isOurs
            }
        }
    }

    private let time = FakeTime()
    private let port = FakePort()
    private var sut: LoopbackGuard!
    private var session: URLSession!

    override func setUp() async throws {
        try await super.setUp()
        let port = self.port
        self.sut = LoopbackGuard(isOurs: { _ in await port.look() }, time: self.time.time, allowsAnyPort: false)
        self.sut.appMoved(toBackground: false)
        self.session = URLSession(configuration: .ephemeral)
    }

    override func tearDown() async throws {
        self.session.invalidateAndCancel()
        try await super.tearDown()
    }

    private static func request(port: Int) -> URLRequest {
        URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/system/status")!)
    }

    private func assertRefused(_ request: URLRequest, _ message: String, line: UInt = #line) async {
        do {
            _ = try await self.sut.send(request, in: self.session)
            XCTFail("sent: \(message)", line: line)
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost, message, line: line)
        }
    }

    func testTheKeyIsAttachedAsTheTaskIsMade() async throws {
        _ = self.sut.bound(port: 50123)
        let pass = try await self.sut.pass(for: Self.request(port: 50123).url)
        var made: URLRequest?
        let task = self.sut.start(Self.request(port: 50123), with: pass) { request in
            made = request
            return self.session.dataTask(with: request)
        }
        XCTAssertNotNil(task)
        XCTAssertEqual(made?.value(forHTTPHeaderField: "Cookie"), LoopbackCapability.process.cookieHeaderValue)
        XCTAssertEqual(made?.httpShouldHandleCookies, false)
        task?.cancel()
    }

    /// The key is the one of the bridge the request was let through for.
    func testEachBridgesRequestsCarryItsOwnKey() async throws {
        let keys = [LoopbackCapability.fresh(), .fresh()]
        for key in keys {
            let link = self.sut.bound(port: 50123, key: key)
            let pass = try await self.sut.pass(for: Self.request(port: 50123).url)
            var made: String?
            let task = self.sut.start(Self.request(port: 50123), with: pass) { request in
                made = request.value(forHTTPHeaderField: "Cookie")
                return self.session.dataTask(with: request)
            }
            task?.cancel()
            XCTAssertEqual(made, key.cookieHeaderValue)
            await self.sut.close(link)
        }
    }

    /// The bridge's own refusal looks like a journal that has removed this device.
    func testTheBridgesOwnRefusalIsNeverTheJournalsAnswer() async throws {
        let (server, sut) = try await self.server()
        defer { server.stop() }
        server.refusesKeys = true
        do {
            _ = try await sut.send(Self.request(port: server.port, path: "/ping"), in: self.session)
            XCTFail("it was handed on as an answer")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost)
        }
        XCTAssertEqual(server.total, 1)
    }

    func testNoOtherHostGetsTheKey() async {
        _ = self.sut.bound(port: 50123)
        for address in ["http://192.168.1.20:50123/", "https://example.com/", "http://localhost:50123/"] {
            let url = URL(string: address)
            let pass = try? await self.sut.pass(for: url)
            XCTAssertNil(pass, address)
        }
    }

    func testAPortThatIsNotOursIsRefused() async {
        await self.assertRefused(Self.request(port: 50123), "nothing is bound")
        _ = self.sut.bound(port: 50123)
        self.port.isOurs(false)
        await self.assertRefused(Self.request(port: 50123), "someone else has it")
        self.port.isOurs(true)
        await self.assertRefused(Self.request(port: 50124), "another port")
    }

    /// A busy device can miss a listener that is still there.
    func testAPortMissedOnceIsLookedAtAgain() async throws {
        let (server, sut) = try await self.server()
        defer { server.stop() }
        self.port.missOnce()
        _ = try await sut.send(Self.request(port: server.port, path: "/made-up"), in: self.session)
        XCTAssertEqual(server.paths, ["/made-up"])
        XCTAssertEqual(self.port.looks, 2)
    }

    func testARequestMadeForAnEarlierConnectionIsRefused() async throws {
        for next in [50124, 50123] {
            let first = self.sut.bound(port: 50123)
            let pass = try await self.sut.pass(for: Self.request(port: 50123).url)
            await self.sut.close(first)
            _ = self.sut.bound(port: next)
            _ = try await self.sut.pass(for: Self.request(port: next).url)
            let task = self.sut.start(Self.request(port: 50123), with: pass) { self.session.dataTask(with: $0) }
            XCTAssertNil(task, "sent after the bridge moved to \(next)")
        }
    }

    func testALateCloseLeavesTheNextBridgeOpen() async throws {
        let first = self.sut.bound(port: 50123)
        _ = self.sut.bound(port: 50123)
        await self.sut.close(first)
        _ = try await self.sut.pass(for: Self.request(port: 50123).url)
    }

    func testThePortIsLookedAtAgainAfterATripToTheBackground() async throws {
        _ = self.sut.bound(port: 50123)
        let url = Self.request(port: 50123).url
        _ = try await self.sut.pass(for: url)
        _ = try await self.sut.pass(for: url)
        XCTAssertEqual(self.port.looks, 1)
        self.sut.appMoved(toBackground: true)
        _ = try await self.sut.pass(for: url)
        XCTAssertEqual(self.port.looks, 2)
        try await Task.sleep(for: .milliseconds(1_050))
        _ = try await self.sut.pass(for: url)
        XCTAssertEqual(self.port.looks, 3, "an old answer was used in the background")
        self.sut.appMoved(toBackground: false)
        _ = try await self.sut.pass(for: url)
        XCTAssertEqual(self.port.looks, 4)
    }

    func testBackgroundTimeIsHeldOnlyWhileSomethingRuns() async throws {
        _ = self.sut.bound(port: 50123)
        XCTAssertEqual(self.time.began, 0)
        var first: LoopbackGuard.Pass? = try await self.sut.pass(for: Self.request(port: 50123).url)
        let second = try await self.sut.pass(for: Self.request(port: 50123).url)
        XCTAssertEqual(self.time.began, 1)
        first?.end()
        first = nil
        await self.settle()
        XCTAssertEqual(self.time.ended, [])
        second.end()
        second.end()
        await self.settle()
        XCTAssertEqual(self.time.ended, [1])
    }

    func testNothingIsSentWithoutBackgroundTime() async {
        _ = self.sut.bound(port: 50123)
        self.time.refuse()
        await self.assertRefused(Self.request(port: 50123), "no time was given")
        XCTAssertEqual(self.port.looks, 0)
    }

    func testARefusedStartKeepsNoBackgroundTime() async {
        _ = self.sut.bound(port: 50123)
        self.port.isOurs(false)
        await self.assertRefused(Self.request(port: 50123), "someone else has it")
        await self.settle()
        XCTAssertEqual(self.time.ended, [1])
    }

    // MARK: Between the pass and the start

    /// The next bridge often gets the same port back. It is still another bridge.
    func testARequestNeverMovesToALaterBridge() async throws {
        let sut = try XCTUnwrap(self.sut)
        for moment in ["while it is given its time", "while the port is looked at"] {
            let first = sut.bound(port: 50123)
            self.port.hold(moment == "while the port is looked at")
            if moment == "while it is given its time" { self.time.onBegin { _ = sut.bound(port: 50123) } }
            let looks = self.port.looks
            let asked = Task { try await sut.pass(for: Self.request(port: 50123).url) }
            if moment == "while the port is looked at" {
                try await self.waitUntil { self.port.held == 1 }
                await sut.close(first)
                _ = sut.bound(port: 50123)
                self.port.hold(false)
                self.port.letGo(looks + 1)
            }
            let pass = try? await asked.value
            XCTAssertNil(pass, moment)
            self.time.onBegin {}
            await self.settle()
        }
        // The new one gets its own.
        _ = try await sut.pass(for: Self.request(port: 50123).url)
    }

    @MainActor
    func testNothingStartsOnceTimeIsCalled() async throws {
        let sut = try XCTUnwrap(self.sut)
        _ = sut.bound(port: 50123)
        // Between the pass and the start, before anything has had a chance to run.
        let pass = try await sut.pass(for: Self.request(port: 50123).url)
        self.time.call()
        XCTAssertNil(sut.start(Self.request(port: 50123), with: pass) { self.session.dataTask(with: $0) })
        pass.end()
        await self.settle()

        // While the port is looked at.
        self.port.hold(true)
        sut.appMoved(toBackground: true)
        let looks = self.port.looks
        let asked = Task { try await sut.pass(for: Self.request(port: 50123).url) }
        try await self.waitUntil { self.port.held == 1 }
        self.time.call()
        await self.settle()
        self.port.hold(false)
        self.port.letGo(looks + 1)
        let late = try? await asked.value
        XCTAssertNil(late, "it was let through after time was called")
        await self.settle()
        XCTAssertEqual(self.time.ended, [1, 2])

        // What was seen before is of no use after, so it looked again.
        XCTAssertEqual(self.port.looks, looks + 2)

        // iOS is asked again only once the app is in front, and the port is looked at once more.
        sut.appMoved(toBackground: false)
        _ = try await sut.pass(for: Self.request(port: 50123).url)
        XCTAssertEqual(self.port.looks, looks + 3)
    }

    /// iOS suspends the app as soon as its call returns, so nothing may be left for a task to do.
    @MainActor
    func testAllOfItIsDoneBeforeIOSsCallReturns() async throws {
        let sut = LoopbackGuard(time: self.time.time, allowsAnyPort: false)
        sut.appMoved(toBackground: false)
        let server = try FenceServer(page: "ok")
        let port = Int(try await server.start())
        _ = sut.bound(port: port)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        func start(_ path: String) async throws -> URLSessionTask? {
            let request = Self.request(port: port, path: path)
            let pass = try await sut.pass(for: request.url)
            return sut.start(request, with: pass) { session.dataTask(with: $0) }
        }
        var tasks: [URLSessionTask] = []
        for number in 0..<14 {
            let task = try await start("/hang\(number)")
            tasks.append(try XCTUnwrap(task))
        }
        try await self.waitUntil { server.saves("/hang") >= 6 }

        let call = try XCTUnwrap(self.time.lastCall)
        let began = ContinuousClock.now
        call()
        let took = began.duration(to: .now)
        XCTAssertEqual(tasks.count { $0.state != .completed }, 0, "some were still running")
        XCTAssertEqual(sut.running, 0)
        XCTAssertEqual(self.time.ended, [1], "the time wasn't given back")
        XCTAssertLessThan(took, .milliseconds(700))
        print("guard-time: \(Int(took / .milliseconds(1))) ms")

        // The next request has time of its own. A call about the first says nothing about it.
        let next = try await start("/hang-next")
        XCTAssertEqual(self.time.began, 2)
        call()
        await self.settle()
        XCTAssertNotEqual(next?.state, .completed, "an old call cut a new request")
        XCTAssertEqual(self.time.ended, [1])
        self.time.call()
        XCTAssertEqual(next?.state, .completed)
        XCTAssertEqual(self.time.ended, [1, 2])

        server.stop()
        let standIn = try await self.takeOver(port)
        server.dropConnections()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(standIn.paths, [])
        standIn.stop()
    }

    /// Whoever stops the bridge may have been cancelled. It still waits until nothing is sending.
    func testACancelledCloseStillWaitsForTheLastRequest() async throws {
        let (server, sut) = try await self.server()
        defer { server.stop() }
        let link = sut.bound(port: server.port)
        let request = Self.request(port: server.port, path: "/hang")
        let pass = try await sut.pass(for: request.url)
        let session = try XCTUnwrap(self.session)
        let task = try XCTUnwrap(sut.start(request, with: pass) { session.dataTask(with: $0) })
        try await self.waitUntil { server.saves("/hang") == 1 }
        let closing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await sut.close(link)
            return task.state
        }
        let state = await closing.value
        XCTAssertEqual(state, .completed)
    }

    func testAnOldLookNeitherAnswersForTheNextNorHidesIt() async throws {
        let sut = try XCTUnwrap(self.sut)
        _ = sut.bound(port: 50123)
        let url = Self.request(port: 50123).url
        self.port.hold(true)
        let first = Task { try await sut.pass(for: url) }
        try await self.waitUntil { self.port.held == 1 }
        sut.appMoved(toBackground: true)
        let second = Task { try await sut.pass(for: url) }
        try await self.waitUntil { self.port.held == 2 }
        XCTAssertEqual(self.port.looks, 2, "it took the answer of a look from before the trip")

        self.port.letGo(1)
        await self.settle()
        let third = Task { try await sut.pass(for: url) }
        await self.settle()
        XCTAssertEqual(self.port.looks, 2, "the old look hid the one still running")
        self.port.isOurs(false)
        self.port.hold(false)
        self.port.letGo(2)
        for asked in [first, second, third] {
            let pass = try? await asked.value
            XCTAssertNil(pass, "the old look answered for it")
        }
    }

    // MARK: Cancelling

    func testCancellingBeforeTheStartMeansItNeverStarts() async throws {
        let (server, sut) = try await self.server()
        defer { server.stop() }
        let request = Self.request(port: server.port, path: "/ping")
        let pass = try await sut.pass(for: request.url)
        pass.cancel()
        XCTAssertNil(sut.start(request, with: pass) { self.session.dataTask(with: $0) })
        XCTAssertEqual(pass.refusal.code, .cancelled)
        XCTAssertEqual(sut.count, 0)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.paths, [])
    }

    /// The cancel arrives when the task has been made and has not been started.
    func testCancellingAsItStartsIsAccountedForUntilTheTaskHasEnded() async throws {
        let (server, sut) = try await self.server()
        defer { server.stop() }
        for _ in 1...20 {
            let request = Self.request(port: server.port, path: "/hang")
            let pass = try await sut.pass(for: request.url)
            let isCancelled = expectation(description: "cancelled")
            let task = sut.start(request, with: pass) { request in
                let task = self.session.dataTask(with: request)
                DispatchQueue.global().async {
                    pass.cancel()
                    isCancelled.fulfill()
                }
                Thread.sleep(forTimeInterval: 0.02)
                return task
            }
            await fulfillment(of: [isCancelled], timeout: 5)
            let isForgotten = sut.count == 0
            XCTAssertTrue(!isForgotten || task?.state == .completed, "it was forgotten while its task was running")
            try await self.waitUntil { sut.count == 0 }
            XCTAssertEqual(sut.count, 0)
            XCTAssertEqual(task?.state, .completed)
        }
        await self.settle()
        XCTAssertEqual(self.time.began, self.time.ended.count, "background time was kept")
    }

    func testEveryCallerIsAnsweredOnceHoweverItCancels() async throws {
        let (server, sut) = try await self.server()
        defer { server.stop() }
        let session = try XCTUnwrap(self.session)
        for turn in 1...150 {
            let request = Self.request(port: server.port, path: turn.isMultiple(of: 2) ? "/ping" : "/hang", method: "POST")
            let sending = Task { try await sut.send(request, in: session) }
            if turn % 3 > 0 { try await Task.sleep(for: .microseconds(turn * 20)) }
            sending.cancel()
            do {
                _ = try await sending.value
            } catch {
                XCTAssertEqual((error as? URLError)?.code, .cancelled, "turn \(turn)")
            }
        }
        try await self.waitUntil { sut.count == 0 }
        XCTAssertEqual(sut.count, 0)
    }

    // MARK: What a session without a delegate reports

    func testASessionWithoutADelegateReportsEveryEnd() async throws {
        let (server, sut) = try await self.server(page: String(repeating: "x", count: 200_000))
        defer { server.stop() }
        let session = try XCTUnwrap(self.session)
        XCTAssertNil(session.delegate)

        let whole = try await sut.send(Self.request(port: server.port, path: "/"), in: session)
        XCTAssertEqual(whole.data.count, 200_000)
        XCTAssertFalse(whole.isTruncated)
        let part = try await sut.send(Self.request(port: server.port, path: "/"), in: session, maxBytes: 1_000)
        XCTAssertTrue(part.isTruncated)
        XCTAssertGreaterThan(part.data.count, 1_000)

        let redirected = try await sut.send(Self.request(port: server.port, path: "/redirect"), in: session)
        XCTAssertEqual((redirected.response as? HTTPURLResponse)?.statusCode, 302)
        XCTAssertEqual(server.count(of: "/ping"), 0, "a redirect was followed")

        let link = try XCTUnwrap(self.link)
        let request = Self.request(port: server.port, path: "/hang")
        let waiting = Task { try await sut.send(request, in: session) }
        try await self.waitUntil { server.count(of: "/hang") == 1 }
        await sut.close(link)
        XCTAssertEqual(sut.running, 0, "the bridge would have stopped with it still running")
        do {
            _ = try await waiting.value
            XCTFail("answered")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
        }

        // Its server goes away under it.
        _ = sut.bound(port: server.port)
        let lost = Task { try await sut.send(request, in: session) }
        try await self.waitUntil { server.count(of: "/hang") == 2 }
        server.stop()
        server.dropConnections()
        let reply = try? await lost.value
        XCTAssertNil(reply)
        try await self.waitUntil { sut.count == 0 }
        XCTAssertEqual(sut.count, 0)
    }

    // MARK: The port goes, and somebody else gets it

    /// Each way the app sends something, with the app's own look at the port. What is running,
    /// waiting for a connection, or paused when the bridge stops has ended by then.
    func testNothingReachesWhoeverHasThePortNext() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("made-up-\(UUID().uuidString)")
        try Data(repeating: 0x61, count: 300_000).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let kinds: [(name: String, make: @Sendable (URLSession, URLRequest) -> URLSessionTask)] = [
            ("read", { $0.dataTask(with: $1) }),
            ("body", { session, request in
                var request = request
                request.httpMethod = "PUT"
                request.httpBody = Data("made up".utf8)
                return session.dataTask(with: request)
            }),
            ("file", { session, request in
                var request = request
                request.httpMethod = "PUT"
                return session.uploadTask(with: request, fromFile: file)
            }),
            ("stream", { session, request in
                var request = request
                request.httpMethod = "PUT"
                request.httpBodyStream = InputStream(url: file)
                return session.dataTask(with: request)
            }),
        ]
        for kind in kinds {
            let sut = LoopbackGuard(time: self.time.time, allowsAnyPort: false)
            let server = try FenceServer(page: "ok")
            let port = Int(try await server.start())
            let link = sut.bound(port: port)
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            func start(_ path: String) async throws -> URLSessionTask? {
                let request = Self.request(port: port, path: path)
                let pass = try await sut.pass(for: request.url)
                return sut.start(request, with: pass) { kind.make(session, $0) }
            }

            let first = try await start("/ping")
            try await self.waitUntil { first?.state == .completed }
            XCTAssertEqual(server.paths, ["/ping"], kind.name)
            XCTAssertEqual(server.cookies, [true], kind.name)

            var tasks: [URLSessionTask] = []
            for number in 0..<14 {
                let task = try await start("/hang\(number)")
                tasks.append(try XCTUnwrap(task))
            }
            tasks[13].suspend()
            try await self.waitUntil { server.saves("/hang") >= 6 }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertLessThan(server.saves("/hang"), 13, "\(kind.name): none of them had to wait")
            let request = Self.request(port: port, path: "/late")
            let late = try await sut.pass(for: request.url)

            await sut.close(link)
            XCTAssertTrue(tasks.allSatisfy { $0.state == .completed }, kind.name)
            server.stop()
            server.dropConnections()
            let standIn = try await self.takeOver(port)
            XCTAssertNil(sut.start(request, with: late) { kind.make(session, $0) }, kind.name)
            tasks[13].resume()
            do {
                _ = try await start("/later")
                XCTFail("\(kind.name): it was let through")
            } catch {
                XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost)
            }
            // The next bridge, on another port, doesn't bring them back either.
            let next = try FenceServer(page: "ok")
            _ = sut.bound(port: Int(try await next.start()))
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertEqual(standIn.paths, [], "\(kind.name): it reached whoever has the port now")
            XCTAssertEqual(next.paths, [], "\(kind.name): it moved to the next connection")
            standIn.stop()
            next.stop()
        }
    }

    /// The control for the test above: without the guard's cut, iOS sends a lost read again.
    func testARequestNobodyCutsComesAgain() async throws {
        let server = try FenceServer(page: "ok")
        let port = Int(try await server.start())
        let session = try XCTUnwrap(self.session)
        for number in 0..<14 { session.dataTask(with: Self.request(port: port, path: "/hang\(number)")).resume() }
        try await self.waitUntil { server.saves("/hang") >= 6 }
        server.stop()
        let standIn = try await self.takeOver(port)
        server.dropConnections()
        try await self.waitUntil { standIn.total > 0 }
        XCTAssertGreaterThan(standIn.total, 0)
        standIn.stop()
    }

    // MARK: With a real connection manager

    /// The first request goes out the moment the app says it is connected. None of them is refused
    /// for coming early, and none goes twice, also after a trip to the background and on the next
    /// connection.
    @MainActor
    func testEachRequestOverAnOrdinaryConnectionGoesOnce() async throws {
        let sut = LoopbackGuard(time: self.time.time, allowsAnyPort: false)
        let servers = OSAllocatedUnfairLock<[FenceServer]>(initialState: [])
        let tunnel = try self.tunnel(over: sut, servers: servers)
        for connection in 1...2 {
            await tunnel.connect()
            let port = try XCTUnwrap(tunnel.activeConnection?.port)
            let server = try XCTUnwrap(servers.withLock { $0.last })
            XCTAssertEqual(server.port, port)
            for (number, method) in ["GET", "PUT", "POST", "DELETE"].enumerated() {
                if number == 2 {
                    tunnel.receiveScenePhase(.background)
                    tunnel.receiveScenePhase(.active)
                }
                let request = Self.request(port: port, path: "/once-\(number)", method: method)
                let reply = try await sut.send(request, in: self.session)
                XCTAssertEqual((reply.response as? HTTPURLResponse)?.statusCode, 200)
            }
            let probe = await tunnel.probeConnection()
            XCTAssertEqual(probe?.alive, true)
            try await Task.sleep(for: .milliseconds(300))
            for number in 0..<4 { XCTAssertEqual(server.count(of: "/once-\(number)"), 1, "\(connection), \(number)") }
            // The address list is read through the app's one guard, which in a test isn't this one.
            let keyless = zip(server.paths, server.cookies)
                .filter { !$0.1 && $0.0 != "/app/network/local-endpoints" }.map(\.0)
            XCTAssertEqual(keyless, [], "these hadn't this link's key")

            await tunnel.disconnect(reason: .backgroundDrain)
            let sent = server.total
            let late = try? await sut.send(Self.request(port: port, path: "/late"), in: self.session)
            XCTAssertNil(late)
            XCTAssertEqual(server.total, sent)
        }
        XCTAssertEqual(servers.withLock { $0.count }, 2)
        XCTAssertEqual(Set(servers.withLock { $0.map(\.key.cookieHeaderValue) }).count, 2, "two links had the same key")
        servers.withLock { $0 }.forEach { $0.stop() }
    }

    /// iOS can start the app in the background without a window, and then nobody says where it is.
    /// What was seen of the port is soon old there too, and once more when a window comes to the
    /// front. After that it stands.
    @MainActor
    func testAnAppStartedWithoutAWindowLooksAtItsPortAgain() async throws {
        let port = self.port
        let sut = LoopbackGuard(isOurs: { _ in await port.look() }, time: self.time.time, allowsAnyPort: false)
        let servers = OSAllocatedUnfairLock<[FenceServer]>(initialState: [])
        let tunnel = try self.tunnel(over: sut, servers: servers)
        await tunnel.connect()
        let bound = try XCTUnwrap(tunnel.activeConnection?.port)
        func looksForOneRequest() async throws -> Int {
            let before = self.port.looks
            let reply = try await sut.send(Self.request(port: bound, path: "/made-up"), in: self.session)
            XCTAssertEqual((reply.response as? HTTPURLResponse)?.statusCode, 200)
            return self.port.looks - before
        }
        _ = try await looksForOneRequest()
        try await Task.sleep(for: .milliseconds(1_100))
        let whenOld = try await looksForOneRequest()
        XCTAssertGreaterThan(whenOld, 0, "it took the app to be in front")
        tunnel.receiveScenePhase(.active)
        let inFront = try await looksForOneRequest()
        XCTAssertGreaterThan(inFront, 0, "it used what was seen before the window came")
        try await Task.sleep(for: .milliseconds(1_100))
        let later = try await looksForOneRequest()
        XCTAssertEqual(later, 0, "it keeps looking in front")
        await tunnel.disconnect(reason: .backgroundDrain)
        servers.withLock { $0 }.forEach { $0.stop() }
    }

    /// A connection manager as the app has it. Each bridge it starts is a server of these tests.
    @MainActor
    private func tunnel(over sut: LoopbackGuard, servers: OSAllocatedUnfairLock<[FenceServer]>) throws -> TunnelManager {
        try self.tunnelAndTransport(over: sut, servers: servers).0
    }

    @MainActor
    private func tunnelAndTransport(
        over sut: LoopbackGuard,
        servers: OSAllocatedUnfairLock<[FenceServer]>
    ) throws -> (TunnelManager, CFTunnelTransport) {
        let pairing = StoredPairing(
            instanceID: "made-up", homeLabel: "sol", relayEndpoint: "wss://relay.example.com",
            fingerprint: "sha256:\(String(repeating: "a", count: 64))", clientCertPEM: "cert", clientKeyPEM: "key", caChainPEM: "ca",
            relayEnrollment: .enrolled(deviceToken: "device-token", expiresAt: nil),
            localEndpoints: [LocalEndpoint(host: "127.0.0.1", port: 8676, scope: "")], pairedAt: Date(timeIntervalSince1970: 1_776_144_000)
        )
        let suite = "loopback-guard-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        self.addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let fence = JournalPageFence()
        let transport = CFTunnelTransport(
            loadPairing: { pairing },
            makeSession: { _ in
                FakeTunnelSession(ownBridge: { key in
                    let server = try FenceServer(page: "ok")
                    server.key = key
                    servers.withLock { $0.append(server) }
                    return try await server.start()
                })
            },
            origins: JournalWebOriginStore(defaults: defaults),
            giveUpPort: { await fence.giveUp($0) },
            portBound: { fence.bound($0) },
            loopback: sut
        )
        let manager = TunnelManager(
            transport: transport,
            endpointCache: EndpointCache(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(suite)),
            loadPairing: { pairing }, savePairing: { _ in }, deletePairing: {},
            loopback: sut
        )
        return (manager, transport)
    }

    // MARK: Transfers

    /// The bridge stops with a transfer unanswered. Whether it arrived isn't known, so it counts
    /// as a lost connection, which is what makes an import ask the journal and send smaller parts.
    /// One the app gave up itself is that, and one that never started is neither.
    func testATransferIsToldWhatBecameOfIt() async throws {
        let sut = try XCTUnwrap(self.sut)
        for path in ["/hang/part", GlowWire.root + "/hang"] {
            for body in [Data(repeating: 0x61, count: 300_000), nil] {
                let what = "\(path) \(body == nil ? "without" : "with") a body"
                let server = try FenceServer(page: "ok")
                server.delay = 30
                let port = Int(try await server.start())
                defer { server.stop() }
                let link = sut.bound(port: port)
                let transport = TransferTransport(loopback: sut)
                let endpoint = TransferResolvedEndpoint(baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)")))
                func send() -> Task<TransferHTTPResult, Never> {
                    Task { await transport.sendRawRequest(method: "PUT", path: path, body: body, endpoint: endpoint) }
                }

                let givenUp = send()
                try await self.waitUntil { server.total == 1 }
                givenUp.cancel()
                let first = await givenUp.value
                XCTAssertEqual(first.issue, .cancelled, what)

                let cut = send()
                try await self.waitUntil { server.total == 2 }
                await sut.close(link)
                let second = await cut.value
                XCTAssertEqual(second.issue?.mayHaveInterruptedUpload, true, "\(what): \(String(describing: second.issue))")
                XCTAssertNil(second.statusCode, what)

                let refused = await send().value
                XCTAssertEqual(refused.issue, .notSent, what)
                XCTAssertEqual(server.total, 2, what)
            }
        }
        try await self.waitUntil { sut.count == 0 }
        XCTAssertEqual(sut.count, 0)
    }

    /// One could name a port that isn't ours.
    func testNoTransferFollowsARedirect() async throws {
        let sut = try XCTUnwrap(self.sut)
        let server = try FenceServer(page: "ok")
        server.redirects = true
        let port = Int(try await server.start())
        defer { server.stop() }
        _ = sut.bound(port: port)
        let transport = TransferTransport(loopback: sut)
        let endpoint = TransferResolvedEndpoint(baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)")))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("made-up-\(UUID().uuidString)")
        try Data(repeating: 0x61, count: 3_000).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let item = TransferStoredItem(
            manifest: TransferManifest(
                itemID: UUID(), source: "alpha", createdAt: Date(timeIntervalSince1970: 1_776_144_000),
                priority: TransferPriorityInputs(basePriority: .normal, sourceKey: "alpha"),
                payloadParts: [TransferPayloadPartDescriptor(
                    partID: "audio", kind: .audio, relativePath: "audio.m4a", filename: "audio.m4a", contentType: "audio/mp4"
                )],
                endpoint: TransferEndpointDescriptor(destinationKind: .observerIngest, path: "/app/devices/ingest"),
                meta: .object(["kind": .string("test")])
            ),
            directoryURL: file.deletingLastPathComponent()
        )

        var answers = [await transport.send(item: item, bodyURL: file, endpoint: endpoint, phase: .observerIngest)]
        for path in ["/part", GlowWire.root + "/part"] {
            answers.append(await transport.sendRawRequest(method: "PUT", path: path, body: Data("made up".utf8), endpoint: endpoint))
        }
        XCTAssertEqual(answers.map(\.statusCode), [302, 302, 302])
        XCTAssertEqual(server.total, 3)
        XCTAssertEqual(server.count(of: "/ping"), 0, "a redirect was followed")
    }

    /// A connection made while the app is in the background, with the port ours all along. A
    /// pause with nothing running makes the last look too old, and holds nothing.
    func testTransfersInTheBackgroundEachArriveOnce() async throws {
        let sut = try XCTUnwrap(self.sut)
        sut.appMoved(toBackground: true)
        let server = try FenceServer(page: "ok")
        let port = Int(try await server.start())
        defer { server.stop() }
        _ = sut.bound(port: port)
        let transport = TransferTransport(loopback: sut)
        let endpoint = TransferResolvedEndpoint(baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)")))
        func send(_ numbers: Range<Int>) async -> [TransferHTTPResult] {
            await withTaskGroup(of: TransferHTTPResult.self) { group in
                for number in numbers {
                    group.addTask {
                        await transport.sendRawRequest(method: "PUT", path: "/item\(number)", body: Data("made up".utf8), endpoint: endpoint)
                    }
                }
                return await group.reduce(into: []) { $0.append($1) }
            }
        }

        var results = await send(0..<8)
        try await self.waitUntil { self.time.ended.count == self.time.began }
        XCTAssertEqual(self.time.ended.count, self.time.began, "it holds time with nothing running")
        try await Task.sleep(for: .milliseconds(1_100))
        results += await send(8..<16)
        sut.appMoved(toBackground: false)
        results += await send(16..<18)
        XCTAssertEqual(results.map(\.statusCode), Array(repeating: 200, count: 18))
        XCTAssertEqual(server.paths.sorted(), (0..<18).map { "/item\($0)" }.sorted())
        try await self.waitUntil { self.time.ended.count == self.time.began }
        XCTAssertEqual(self.time.ended.count, self.time.began)
    }

    func testUnpairingSendsOneDeleteAndNoneOnAPortThatIsNotOurs() async throws {
        let server = try FenceServer(page: "ok")
        let port = Int(try await server.start())
        defer { server.stop() }
        let sut = try XCTUnwrap(self.sut)
        _ = sut.bound(port: port)
        let send = OwnerUnpairTransport.through(sut)
        let request = Self.request(port: port, path: "/made-up", method: "DELETE")
        _ = try await send(request)
        XCTAssertEqual(server.paths, ["/made-up"])
        XCTAssertEqual(server.cookies, [true])

        self.port.isOurs(false)
        sut.appMoved(toBackground: true)
        do {
            _ = try await send(request)
            XCTFail("it was sent")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost)
        }
        XCTAssertEqual(server.total, 1, "it went to a port that isn't ours")
    }

    @MainActor
    func testConfirmPortHeldSharesVerificationAcrossStillHoldsPortAndSendAndInvalidates() async throws {
        let port = self.port
        let sut = LoopbackGuard(isOurs: { _ in await port.look() }, time: self.time.time, allowsAnyPort: false)
        let servers = OSAllocatedUnfairLock<[FenceServer]>(initialState: [])
        let (tunnel, transport) = try self.tunnelAndTransport(over: sut, servers: servers)
        defer { servers.withLock { $0 }.forEach { $0.stop() } }

        await tunnel.connect()
        let boundPort = try XCTUnwrap(tunnel.activeConnection?.port)

        // Directly verify CFTunnelTransport.servesLoopbackPort routes through sut.confirmPortHeld
        // and warms the cache for a subsequent sut.send(...) (fails if servesLoopbackPort bypasses LoopbackGuard).
        tunnel.receiveScenePhase(.background)
        let beforeDirectServeCheck = self.port.looks
        let served = await transport.servesLoopbackPort(boundPort)
        XCTAssertTrue(served)
        XCTAssertEqual(self.port.looks - beforeDirectServeCheck, 1, "CFTunnelTransport.servesLoopbackPort must invoke LoopbackGuard.isOurs")
        let session = try XCTUnwrap(self.session)
        let directReply = try await sut.send(Self.request(port: boundPort, path: "/warm"), in: session)
        XCTAssertEqual((directReply.response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(self.port.looks - beforeDirectServeCheck, 1, "servesLoopbackPort must warm the cache for loopback.send")

        // Background probe within backgroundLife reuses the cached verification from above.
        let cachedProbe = await tunnel.probeConnection()
        XCTAssertEqual(cachedProbe?.alive, true)
        XCTAssertEqual(self.port.looks - beforeDirectServeCheck, 1, "stillHoldsPort + send must reuse cached verification")

        // Past backgroundLife (> 1s) in background, the cached verification expires and re-scans once.
        try await Task.sleep(for: .milliseconds(1_050))
        let beforeExpired = self.port.looks
        let afterExpiry = await tunnel.probeConnection()
        XCTAssertEqual(afterExpiry?.alive, true)
        XCTAssertEqual(self.port.looks - beforeExpired, 1)

        // timeCalled invalidates the verification even within backgroundLife.
        let heldPass = try await sut.pass(for: Self.request(port: boundPort).url)
        self.time.call()
        heldPass.end()
        await self.settle()
        let beforeAfterTimeCalled = self.port.looks
        let afterTimeCalled = await sut.confirmPortHeld(boundPort)
        XCTAssertTrue(afterTimeCalled)
        XCTAssertEqual(self.port.looks - beforeAfterTimeCalled, 1, "timeCalled must invalidate confirmPortHeld")

        // appMoved to foreground invalidates background verification, then caches across foreground probes.
        tunnel.receiveScenePhase(.active)
        let beforeForeground = self.port.looks
        let fgProbe = await tunnel.probeConnection()
        XCTAssertEqual(fgProbe?.alive, true)
        XCTAssertEqual(self.port.looks - beforeForeground, 1)
        let fgProbeSecond = await tunnel.probeConnection()
        XCTAssertEqual(fgProbeSecond?.alive, true)
        XCTAssertEqual(self.port.looks - beforeForeground, 1)

        // appMoved back to background invalidates foreground verification.
        tunnel.receiveScenePhase(.background)
        let beforeBackToBg = self.port.looks
        let bgConfirm = await sut.confirmPortHeld(boundPort)
        XCTAssertTrue(bgConfirm)
        XCTAssertEqual(self.port.looks - beforeBackToBg, 1)

        await tunnel.disconnect(reason: .backgroundDrain)
    }

    @MainActor
    func testMissingPortViaCFTunnelTransportScansAtMostTwice() async throws {
        let port = self.port
        let sut = LoopbackGuard(isOurs: { _ in await port.look() }, time: self.time.time, allowsAnyPort: false)
        let servers = OSAllocatedUnfairLock<[FenceServer]>(initialState: [])
        let (tunnel, transport) = try self.tunnelAndTransport(over: sut, servers: servers)
        defer { servers.withLock { $0 }.forEach { $0.stop() } }

        await tunnel.connect()
        let boundPort = try XCTUnwrap(tunnel.activeConnection?.port)
        tunnel.receiveScenePhase(.background)

        // Directly verify CFTunnelTransport.servesLoopbackPort fails closed through LoopbackGuard with 2 looks.
        self.port.isOurs(false)
        let beforeDirectMissing = self.port.looks
        let directMissing = await transport.servesLoopbackPort(boundPort)
        XCTAssertFalse(directMissing, "servesLoopbackPort must fail closed when LoopbackGuard reports port is not ours")
        XCTAssertEqual(self.port.looks - beforeDirectMissing, 2, "missing port via servesLoopbackPort must scan at most twice")

        // Missing port on probeConnection must stop in stillHoldsPort without issuing a loopback HTTP request,
        // and scan at most twice (no 2x2 retry stacking between TunnelManager and LoopbackGuard).
        let requestsBeforeMissing = servers.withLock { $0.reduce(0) { $0 + $1.total } }
        let beforeMissing = self.port.looks
        let missingProbe = await tunnel.probeConnection()
        XCTAssertEqual(missingProbe?.alive, false)
        XCTAssertEqual(self.port.looks - beforeMissing, 2, "missing port must invoke isOurs at most twice")
        let requestsAfterMissing = servers.withLock { $0.reduce(0) { $0 + $1.total } }
        XCTAssertEqual(requestsAfterMissing, requestsBeforeMissing, "stillHoldsPort must stop probe before loopback.send")

        // Single transient miss still recovers on the second scan and shares that result with send.
        self.port.isOurs(true)
        self.port.missOnce()
        let beforeTransientMiss = self.port.looks
        let recoveredProbe = await tunnel.probeConnection()
        XCTAssertEqual(recoveredProbe?.alive, true)
        XCTAssertEqual(self.port.looks - beforeTransientMiss, 2)

        await tunnel.disconnect(reason: .backgroundDrain)
    }

    private func takeOver(_ port: Int) async throws -> FenceServer {
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            do {
                let server = try FenceServer(port: UInt16(port))
                _ = try await server.start()
                return server
            } catch where ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    private var link: LoopbackGuard.Link?

    private func server(page: String = "ok") async throws -> (FenceServer, LoopbackGuard) {
        let server = try FenceServer(page: page)
        let port = try await server.start()
        let sut = try XCTUnwrap(self.sut)
        self.link = sut.bound(port: Int(port))
        return (server, sut)
    }

    private static func request(port: Int, path: String, method: String = "GET") -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        return request
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
    }
}
