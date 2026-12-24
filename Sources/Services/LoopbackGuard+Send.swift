// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneSPL
import os

nonisolated extension LoopbackGuard {
    struct Reply: Sendable {
        let data: Data
        let response: URLResponse
        /// The body was longer than asked for. `data` is then what had arrived.
        let isTruncated: Bool
    }

    /// Sends one request to the bridge and waits for its reply. Redirects aren't followed: one
    /// could name a port that isn't ours.
    func send(_ request: URLRequest, in session: URLSession, maxBytes: Int = .max) async throws -> Reply {
        let pass = try await self.pass(for: request.url)
        let receiver = LoopbackReceiver(maxBytes: maxBytes)
        do {
            let reply = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    receiver.install(continuation)
                    let task = self.start(request, with: pass) { request in
                        let task = session.dataTask(with: request)
                        task.delegate = receiver
                        return task
                    }
                    if task == nil { receiver.finish(.failure(pass.refusal)) }
                }
            } onCancel: {
                // A started task then reports its own end, so the caller never hears before it is
                // gone. One that hasn't started never does.
                pass.cancel()
            }
            pass.end()
            return reply
        } catch {
            throw pass.outcome(of: error)
        }
    }
}

/// Collects one reply.
private nonisolated final class LoopbackReceiver: NSObject, URLSessionDataDelegate, Sendable {
    private struct State {
        var continuation: CheckedContinuation<LoopbackGuard.Reply, any Error>?
        var isTruncated = false
        var response: URLResponse?
        var data = Data()
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let maxBytes: Int

    init(maxBytes: Int) { self.maxBytes = maxBytes }

    func install(_ continuation: CheckedContinuation<LoopbackGuard.Reply, any Error>) {
        self.state.withLockUnchecked { $0.continuation = continuation }
    }

    func finish(_ result: Result<LoopbackGuard.Reply, any Error>) {
        let continuation = self.state.withLockUnchecked { state in
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        self.state.withLockUnchecked { $0.response = response }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let isTooLong = self.state.withLockUnchecked { state in
            guard !state.isTruncated else { return false }
            state.data.append(data)
            state.isTruncated = state.data.count > self.maxBytes
            return state.isTruncated
        }
        if isTooLong { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (response, data, isTruncated) = self.state.withLockUnchecked { ($0.response, $0.data, $0.isTruncated) }
        if let http = response as? HTTPURLResponse, LoopbackCapability.isRefused(http) {
            // No caller may take it for the journal's answer.
            self.finish(.failure(LoopbackGuard.refusal))
        } else if let response, error == nil || isTruncated {
            self.finish(.success(LoopbackGuard.Reply(data: data, response: response, isTruncated: isTruncated)))
        } else {
            self.finish(.failure(error ?? URLError(.badServerResponse)))
        }
    }
}
