// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation

/// One connection to the journal, from the moment it was ready to the moment its end was noticed.
/// Holds no address and nothing that identifies the journal.
nonisolated struct RecentConnection: Codable, Equatable, Sendable {
    /// The end reason of a connection whose end nothing recorded: the app was suspended or killed.
    static let notRecorded = "notRecorded"

    let connectedAt: Date
    /// When the journal was last heard from on this connection.
    var lastAliveAt: Date?
    /// When the app noticed the end, which can be long after it happened.
    var endNoticedAt: Date?
    /// `relay`, `direct` or `direct(<scope>)`.
    let route: String
    let network: AttemptNetwork
    /// A `ReconnectReasonBucket` or `DisconnectReason` raw value, or `notRecorded`. Nil while open.
    var endReason: String?

    var isOpen: Bool { self.endReason == nil }

    /// The scope comes from the journal, so only the ones it is known to use are written down.
    static func directRoute(scope: String?) -> String {
        guard let scope, ["lan", "ula", "vpn"].contains(scope) else { return "direct" }
        return "direct(\(scope))"
    }

    /// `heardAt` is the live connection's last sign of life, newer than the stored one.
    func reportLine(formatter: DateFormatter, heardAt: Date?) -> String {
        func time(_ date: Date?) -> String {
            date.map(formatter.string(from:)) ?? AppStrings.ios_tunnel_recent_notrecorded()
        }
        guard let endReason else {
            return AppStrings.ios_tunnel_recent_openrow(
                time(self.connectedAt), time(heardAt ?? self.lastAliveAt), self.route, self.network.rawValue
            )
        }
        return AppStrings.ios_tunnel_recent_row(
            time(self.connectedAt), time(self.lastAliveAt), time(self.endNoticedAt),
            self.route, self.network.rawValue, endReason
        )
    }
}

/// The last few connections, kept across launches so a drop the app slept through still shows.
/// Stored only when given defaults, as the diagnostic log's journal link events are.
final class RecentConnectionLog {
    static let capacity = 10
    static let storageKey = "diagnostics.recentConnections"
    private static let version = 1

    nonisolated private struct Stored: Codable {
        let version: Int
        let rows: [RecentConnection]
    }

    private let defaults: UserDefaults?
    /// Oldest first. At most the last row is open.
    private(set) var rows: [RecentConnection]

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        let stored = defaults?.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        self.rows = stored.map { $0.version == Self.version ? $0.rows : [] } ?? []
        // A row still open now belongs to a process that ended without closing it.
        if self.closeUnrecorded() {
            self.save()
        }
    }

    func open(route: String, network: AttemptNetwork, at date: Date) {
        self.closeUnrecorded()
        self.rows.append(RecentConnection(connectedAt: date, route: route, network: network))
        self.rows = Array(self.rows.suffix(Self.capacity))
        self.save()
    }

    /// Writes the last sign of life while the connection is still open, so it survives a
    /// suspension the app never comes back from.
    func noteAlive(_ heardAt: Date?) {
        guard let heardAt, let index = self.rows.lastIndex(where: \.isOpen) else { return }
        self.rows[index].lastAliveAt = heardAt
        self.save()
    }

    func close(reason: String, lastHeardAt: Date?, at date: Date) {
        guard let index = self.rows.lastIndex(where: \.isOpen) else { return }
        self.rows[index].lastAliveAt = lastHeardAt ?? self.rows[index].lastAliveAt
        self.rows[index].endNoticedAt = date
        self.rows[index].endReason = reason
        self.save()
    }

    func clear() {
        self.rows = []
        self.defaults?.removeObject(forKey: Self.storageKey)
    }

    @discardableResult
    private func closeUnrecorded() -> Bool {
        guard let index = self.rows.lastIndex(where: \.isOpen) else { return false }
        self.rows[index].endReason = RecentConnection.notRecorded
        return true
    }

    private func save() {
        guard let defaults, let data = try? JSONEncoder().encode(Stored(version: Self.version, rows: self.rows)) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}
