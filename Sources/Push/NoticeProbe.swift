// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneMobile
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

nonisolated private final class ReusableNoticeProbeClient: NoticeProbeFetching, Sendable {
    static let shared = ReusableNoticeProbeClient()

    private let session: URLSession

    private init() {
        self.session = AuthenticatedHomeClient.makeReusableLoopbackSession()
    }

    func cappedSourceRequest(
        localPort: Int,
        path: String,
        timeout: Duration,
        maxBytes: Int
    ) async throws -> (data: Data?, status: Int, truncated: Bool) {
        try await AuthenticatedHomeClient.cappedLoopbackGET(
            in: self.session,
            localPort: localPort,
            path: path,
            timeout: timeout,
            maxBytes: maxBytes
        )
    }
}

nonisolated enum NoticeProbe {
    private static let maxBytes = 65_536
    private static let timeout: Duration = .seconds(5)

    static func classify(
        port: Int,
        client: any NoticeProbeFetching = ReusableNoticeProbeClient.shared
    ) async -> (list: ProbeClass, ready: ProbeClass, unread: Int?, listStatus: Int?) {
        let listSample = await self.sample(path: "/api/notifications?limit=1", port: port, client: client)
        let listStatus = listSample.transportFailed ? nil : listSample.status
        let listResult = NoticeEngine.classifyListProbe(
            status: listSample.transportFailed ? nil : listSample.status,
            body: listSample.body,
            bodyTruncated: listSample.bodyTruncated
        )
        switch listResult {
        case .older:
            return (.unsupported, .unsupported, nil, listStatus)
        case .locked:
            return (.locked, .locked, nil, listStatus)
        case .denied:
            return (.denied, .denied, nil, listStatus)
        case .retry:
            return (.offline, .offline, nil, listStatus)
        case .needsReady(let meta):
            let readySample = await self.sample(path: "/app/notifications/ready.json", port: port, client: client)
            let readyResult = NoticeEngine.classifyReadyProbe(
                listMeta: meta,
                status: readySample.transportFailed ? nil : readySample.status,
                body: readySample.body,
                bodyTruncated: readySample.bodyTruncated
            )
            switch readyResult {
            case .ready(let readyMeta):
                let unread: Int? = self.hasUnreadTotalKey(in: listSample.body)
                    ? Int(exactly: readyMeta.unreadTotal)
                    : nil
                return (.supported, .supported, unread, listStatus)
            case .apiOnly:
                return (.supported, .unsupported, nil, listStatus)
            case .locked:
                return (.supported, .locked, nil, listStatus)
            case .denied:
                return (.supported, .denied, nil, listStatus)
            case .retry:
                return (.supported, .offline, nil, listStatus)
            }
        }
    }

    private static func hasUnreadTotalKey(in body: Data?) -> Bool {
        guard let body, !body.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return false }
        return object["unread_total"] != nil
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
