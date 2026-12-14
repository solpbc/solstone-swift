// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

nonisolated private let noticeProbeLog = Logger(subsystem: "app.solstone.swift", category: "notice")

nonisolated enum NoticeProbe {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    static func classify(port: Int) async -> (list: ProbeClass, ready: ProbeClass, unread: Int?) {
        async let list = self.sample(path: "/api/notifications", query: "limit=1", port: port)
        async let ready = self.sample(path: "/app/notifications/ready.json", query: nil, port: port)
        let listSample = await list
        let listClass = NoticeRecovery.classifyProbe(listSample)
        let unread = listClass == .supported ? NoticeRecovery.unreadTotal(in: listSample.body) : nil
        return (listClass, NoticeRecovery.classifyProbe(await ready), unread)
    }

    private static func sample(path: String, query: String?, port: Int) async -> ProbeSample {
        guard var url = PushServerURL.url(path: path, localPort: port) else {
            return ProbeSample(transportFailed: true, status: nil, body: nil)
        }
        if let query {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            components?.percentEncodedQuery = query
            if let composed = components?.url { url = composed }
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.attachLoopbackCapability()
        do {
            let (data, response) = try await self.session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return ProbeSample(transportFailed: true, status: nil, body: nil)
            }
            let truncated = data.count > 65_536
            noticeProbeLog.info("notice probe status \(http.statusCode, privacy: .public)")
            return ProbeSample(
                transportFailed: false,
                status: http.statusCode,
                body: truncated ? nil : data,
                bodyTruncated: truncated
            )
        } catch {
            noticeProbeLog.error("notice probe failed")
            return ProbeSample(transportFailed: true, status: nil, body: nil)
        }
    }
}
