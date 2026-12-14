// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SolstoneRust

public enum NoticeDecision: Sendable {
    public enum Revision: Int32, Sendable {
        case absent = 0
        case older = 1
        case same = 2
        case newer = 3
    }

    public enum Arrival: Int32, Sendable {
        case live = 0
        case catchUp = 1
        case `repeat` = 2
        case sealed = 3
    }

    public enum Disposition: Int32, Sendable {
        case none = 0
        case event = 1
        case active = 2
        case resolved = 3
        case withdrawn = 4
    }

    public enum Effect: Int32, Sendable {
        case ignore = 0
        case reset = 1
        case clear = 2
        case inline = 3
        case local = 4
        case sealed = 5
    }

    public struct Fact: Sendable {
        public var scopeChanged: Bool
        public var sameScope: Bool
        public var revision: Revision
        public var arrival: Arrival
        public var disposition: Disposition
        public var alert: Bool
        public var read: Bool
        public var explicitUnread: Bool
        public var settled: Bool
        public var outstanding: Bool
        public var permission: Bool
        public var preference: Bool
        public var foreground: Bool

        public init(
            scopeChanged: Bool,
            sameScope: Bool,
            revision: Revision,
            arrival: Arrival,
            disposition: Disposition,
            alert: Bool,
            read: Bool,
            explicitUnread: Bool,
            settled: Bool,
            outstanding: Bool,
            permission: Bool,
            preference: Bool,
            foreground: Bool
        ) {
            self.scopeChanged = scopeChanged
            self.sameScope = sameScope
            self.revision = revision
            self.arrival = arrival
            self.disposition = disposition
            self.alert = alert
            self.read = read
            self.explicitUnread = explicitUnread
            self.settled = settled
            self.outstanding = outstanding
            self.permission = permission
            self.preference = preference
            self.foreground = foreground
        }
    }

    public struct Result: Equatable, Sendable {
        public var effect: Effect
        public var accept: Bool
        public var remember: Bool

        public init(effect: Effect, accept: Bool, remember: Bool) {
            self.effect = effect
            self.accept = accept
            self.remember = remember
        }
    }

    public static func decide(_ fact: Fact) -> Result {
        let raw = SolstoneNoticeFact(
            scope_changed: fact.scopeChanged,
            same_scope: fact.sameScope,
            revision: fact.revision.rawValue,
            arrival: fact.arrival.rawValue,
            disposition: fact.disposition.rawValue,
            alert: fact.alert,
            read: fact.read,
            explicit_unread: fact.explicitUnread,
            settled: fact.settled,
            outstanding: fact.outstanding,
            permission: fact.permission,
            preference: fact.preference,
            foreground: fact.foreground
        )
        let decision = solstone_notice_decide(raw)
        return Result(
            effect: Effect(rawValue: decision.effect) ?? .ignore,
            accept: decision.accept,
            remember: decision.remember
        )
    }
}
