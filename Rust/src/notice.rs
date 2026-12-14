// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

use solstone_notice_presentation::{Arrival, Disposition, Effect, Fact, Revision, decide};

#[repr(C)]
#[derive(Clone, Copy)]
pub struct SolstoneNoticeFact {
    scope_changed: bool,
    same_scope: bool,
    revision: i32,
    arrival: i32,
    disposition: i32,
    alert: bool,
    read: bool,
    explicit_unread: bool,
    settled: bool,
    outstanding: bool,
    permission: bool,
    preference: bool,
    foreground: bool,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct SolstoneNoticeDecision {
    effect: i32,
    accept: bool,
    remember: bool,
}

fn ignore() -> SolstoneNoticeDecision {
    SolstoneNoticeDecision {
        effect: 0,
        accept: false,
        remember: false,
    }
}

fn revision(code: i32) -> Option<Revision> {
    match code {
        0 => Some(Revision::Absent),
        1 => Some(Revision::Older),
        2 => Some(Revision::Same),
        3 => Some(Revision::Newer),
        _ => None,
    }
}

fn arrival(code: i32) -> Option<Arrival> {
    match code {
        0 => Some(Arrival::Live),
        1 => Some(Arrival::CatchUp),
        2 => Some(Arrival::Repeat),
        3 => Some(Arrival::Sealed),
        _ => None,
    }
}

fn disposition(code: i32) -> Option<Option<Disposition>> {
    match code {
        0 => Some(None),
        1 => Some(Some(Disposition::Event)),
        2 => Some(Some(Disposition::Active)),
        3 => Some(Some(Disposition::Resolved)),
        4 => Some(Some(Disposition::Withdrawn)),
        _ => None,
    }
}

fn effect_code(effect: Effect) -> i32 {
    match effect {
        Effect::Ignore => 0,
        Effect::Reset => 1,
        Effect::Clear => 2,
        Effect::Inline => 3,
        Effect::Local => 4,
        Effect::Sealed => 5,
    }
}

/// An unknown code returns ignore, accept false, and remember false.
#[unsafe(no_mangle)]
pub extern "C" fn solstone_notice_decide(fact: SolstoneNoticeFact) -> SolstoneNoticeDecision {
    let Some(revision) = revision(fact.revision) else {
        return ignore();
    };
    let Some(arrival) = arrival(fact.arrival) else {
        return ignore();
    };
    let Some(disposition) = disposition(fact.disposition) else {
        return ignore();
    };
    let decision = decide(Fact {
        scope_changed: fact.scope_changed,
        same_scope: fact.same_scope,
        revision,
        arrival,
        disposition,
        alert: fact.alert,
        read: fact.read,
        explicit_unread: fact.explicit_unread,
        settled: fact.settled,
        outstanding: fact.outstanding,
        permission: fact.permission,
        preference: fact.preference,
        foreground: fact.foreground,
    });
    SolstoneNoticeDecision {
        effect: effect_code(decision.effect),
        accept: decision.accept,
        remember: decision.remember,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn flag(token: &str) -> bool {
        match token {
            "0" => false,
            "1" => true,
            other => panic!("bad flag {other}"),
        }
    }

    fn revision_code(token: &str) -> i32 {
        match token {
            "absent" => 0,
            "older" => 1,
            "same" => 2,
            "newer" => 3,
            other => panic!("bad revision {other}"),
        }
    }

    fn arrival_code(token: &str) -> i32 {
        match token {
            "live" => 0,
            "catch_up" => 1,
            "repeat" => 2,
            "sealed" => 3,
            other => panic!("bad arrival {other}"),
        }
    }

    fn disposition_code(token: &str) -> i32 {
        match token {
            "none" => 0,
            "event" => 1,
            "active" => 2,
            "resolved" => 3,
            "withdrawn" => 4,
            other => panic!("bad disposition {other}"),
        }
    }

    fn effect_token(token: &str) -> i32 {
        match token {
            "ignore" => 0,
            "reset" => 1,
            "clear" => 2,
            "inline" => 3,
            "local" => 4,
            "sealed" => 5,
            other => panic!("bad effect {other}"),
        }
    }

    #[test]
    fn bridge_matches_decide_for_every_vector() {
        let text =
            include_str!("../../vendor/solstone-notice-presentation/vectors/presentation.tsv");
        let mut rows = 0;
        let mut saw_header = false;
        for raw in text.lines() {
            let line = raw.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let fields: Vec<&str> = line.split_whitespace().collect();
            if !saw_header {
                assert_eq!(
                    fields.join(" "),
                    "case scope_changed same_scope revision arrival disposition alert read explicit_unread settled outstanding permission preference foreground effect accept remember"
                );
                saw_header = true;
                continue;
            }
            assert_eq!(fields.len(), 17, "{}", fields[0]);
            let raw_fact = SolstoneNoticeFact {
                scope_changed: flag(fields[1]),
                same_scope: flag(fields[2]),
                revision: revision_code(fields[3]),
                arrival: arrival_code(fields[4]),
                disposition: disposition_code(fields[5]),
                alert: flag(fields[6]),
                read: flag(fields[7]),
                explicit_unread: flag(fields[8]),
                settled: flag(fields[9]),
                outstanding: flag(fields[10]),
                permission: flag(fields[11]),
                preference: flag(fields[12]),
                foreground: flag(fields[13]),
            };
            let got = solstone_notice_decide(raw_fact);
            let revision = revision(raw_fact.revision).unwrap();
            let arrival = arrival(raw_fact.arrival).unwrap();
            let disposition = disposition(raw_fact.disposition).unwrap();
            let expected = decide(Fact {
                scope_changed: raw_fact.scope_changed,
                same_scope: raw_fact.same_scope,
                revision,
                arrival,
                disposition,
                alert: raw_fact.alert,
                read: raw_fact.read,
                explicit_unread: raw_fact.explicit_unread,
                settled: raw_fact.settled,
                outstanding: raw_fact.outstanding,
                permission: raw_fact.permission,
                preference: raw_fact.preference,
                foreground: raw_fact.foreground,
            });
            assert_eq!(got.effect, effect_code(expected.effect), "{}", fields[0]);
            assert_eq!(got.accept, expected.accept, "{}", fields[0]);
            assert_eq!(got.remember, expected.remember, "{}", fields[0]);
            assert_eq!(got.effect, effect_token(fields[14]), "{}", fields[0]);
            assert_eq!(got.accept, flag(fields[15]), "{}", fields[0]);
            assert_eq!(got.remember, flag(fields[16]), "{}", fields[0]);
            rows += 1;
        }
        assert!(saw_header);
        assert_eq!(rows, 44);
    }

    #[test]
    fn unknown_code_ignores_without_storing() {
        let mut fact = SolstoneNoticeFact {
            scope_changed: false,
            same_scope: true,
            revision: 3,
            arrival: 0,
            disposition: 1,
            alert: true,
            read: false,
            explicit_unread: false,
            settled: false,
            outstanding: false,
            permission: true,
            preference: true,
            foreground: false,
        };
        fact.revision = 9;
        let got = solstone_notice_decide(fact);
        assert_eq!(got.effect, 0);
        assert!(!got.accept);
        assert!(!got.remember);
        fact.revision = 3;
        fact.arrival = -1;
        let got = solstone_notice_decide(fact);
        assert_eq!(got.effect, 0);
        assert!(!got.accept);
        assert!(!got.remember);
        fact.arrival = 0;
        fact.disposition = 8;
        let got = solstone_notice_decide(fact);
        assert_eq!(got.effect, 0);
        assert!(!got.accept);
        assert!(!got.remember);
    }
}
