// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

nonisolated private let noticeProbeLog = Logger(subsystem: "app.solstone.swift", category: "notice")

nonisolated protocol NoticeProbeFetching: Sendable {
    func cappedSourceRequest(
        localPort: Int,
        path: String,
        timeout: Duration,
        maxBytes: Int
    ) async throws -> (data: Data?, status: Int, truncated: Bool)
}

extension AuthenticatedHomeClient: NoticeProbeFetching {}

nonisolated enum NoticeProbe {
    private static let maxBytes = 65_536
    private static let timeout: Duration = .seconds(5)

    static func classify(
        port: Int,
        client: any NoticeProbeFetching = AuthenticatedHomeClient()
    ) async -> (list: ProbeClass, ready: ProbeClass, unread: Int?, listStatus: Int?) {
        async let list = self.sample(path: "/api/notifications?limit=1", port: port, client: client)
        async let ready = self.sample(path: "/app/notifications/ready.json", port: port, client: client)
        let listSample = await list
        let listClass = NoticeRecovery.classifyProbe(listSample)
        let unread = listClass == .supported ? NoticeRecovery.unreadTotal(in: listSample.body) : nil
        let listStatus = listSample.transportFailed ? nil : listSample.status
        return (listClass, NoticeRecovery.classifyProbe(await ready), unread, listStatus)
    }

    private static func sample(
        path: String,
        port: Int,
        client: any NoticeProbeFetching
    ) async -> ProbeSample {
        do {
            let (data, status, truncated) = try await client.cappedSourceRequest(
                localPort: port,
                path: path,
                timeout: self.timeout,
                maxBytes: self.maxBytes
            )
            noticeProbeLog.info("notice probe status \(status, privacy: .public)")
            return ProbeSample(
                transportFailed: false,
                status: status,
                body: truncated ? nil : data,
                bodyTruncated: truncated
            )
        } catch {
            noticeProbeLog.error("notice probe failed")
            return ProbeSample(transportFailed: true, status: nil, body: nil)
        }
    }
}
