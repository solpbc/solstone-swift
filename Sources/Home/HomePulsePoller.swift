// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import os

private nonisolated struct HomePulseResponse: Decodable {
    let journalAgeDays: Int?
    let homeState: String?
    let welcomeFraming: String?

    enum CodingKeys: String, CodingKey {
        case journalAgeDays = "journal_age_days"
        case homeState = "home_state"
        case welcomeFraming = "welcome_framing"
    }
}

nonisolated struct HomePulsePoller {
    private let localeLanguage: @Sendable () -> String
    let session: URLSession

    init(
        localeLanguage: @escaping @Sendable () -> String = { AppStrings.language },
        session: URLSession = AuthenticatedHomeClient.sharedEphemeralLoopbackSession
    ) {
        self.localeLanguage = localeLanguage
        self.session = session
    }

    func fetch(localPort: Int) async -> String? {
        let log = Logger(subsystem: "app.solstone.swift", category: "home")
        guard let url = ConveyURL.url(localPort: localPort, path: "/app/home/api/pulse") else {
            log.debug("[solstone-swift] home pulse skipped: invalid URL")
            return nil
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        request.attachJournalLocale(language: self.localeLanguage())

        do {
            let reply = try await LoopbackGuard.shared.send(request, in: self.session)
            guard let response = reply.response as? HTTPURLResponse, 200..<300 ~= response.statusCode else {
                let status = (reply.response as? HTTPURLResponse)?.statusCode ?? 0
                log.debug("[solstone-swift] home pulse unavailable: HTTP \(status)")
                return nil
            }
            let decoded = try JSONDecoder().decode(HomePulseResponse.self, from: reply.data)
            guard let framing = decoded.welcomeFraming?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !framing.isEmpty
            else {
                return nil
            }
            return framing
        } catch {
            log.debug("[solstone-swift] home pulse unavailable: code=\((error as NSError).code, privacy: .public)")
            return nil
        }
    }
}
