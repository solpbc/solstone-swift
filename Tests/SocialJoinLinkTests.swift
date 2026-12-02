// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import XCTest

nonisolated final class SocialJoinLinkTests: XCTestCase {
    private static let plcDID = "did:plc:ewvi7nxzyoun6zhxrhs64oiz"
    private static let plcRef = "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.solstone.memory.shared/3lbkxqpbsmt2c"
    private static let plcEncoded =
        "at%3Aspace%2Fdid%3Aplc%3Aewvi7nxzyoun6zhxrhs64oiz%2Fapp.solstone.memory.shared%2F3lbkxqpbsmt2c"
    private static let webEncoded =
        "at%3Aspace%2Fdid%3Aweb%3Aspaces.example.com%253A8443%2Fapp.solstone.memory.shared%2F3lbkxqpbsmt2c"

    private static func link(_ value: String) -> String { "solstone://social/join?space=" + value }

    private static func joinPath(_ encodedRef: String) -> String { "/app/experiences/?join=" + encodedRef }

    /// Classifies the raw string and the parsed URL the app receives; both must agree.
    private func route(_ raw: String, file: StaticString = #filePath, line: UInt = #line) throws -> JournalLink.Route? {
        let url = try XCTUnwrap(URL(string: raw), file: file, line: line)
        let routed = JournalLink.route(url)
        if url.absoluteString == raw {
            XCTAssertEqual(SocialJoinLink.route(raw) ?? JournalLink.route(url), routed, raw, file: file, line: line)
        }
        return routed
    }

    func testAcceptsAValidRefInAnyPercentEncodingAndForwardsItEncoded() throws {
        let link = Self.link
        let plcEncoded = Self.plcEncoded, plcRef = Self.plcRef, webEncoded = Self.webEncoded
        let longKey = String(repeating: "k", count: 512)
        let cases: [(String, String)] = [
            (link(plcEncoded), plcEncoded),
            (link(plcRef), plcEncoded),
            (link(plcEncoded.lowercased()), plcEncoded),
            (link("at:space%2fdid:plc:ewvi7nxzyoun6zhxrhs64oiz/app.solstone.memory.shared%2F3lbkxqpbsmt2c"), plcEncoded),
            (link("%61%74:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.solstone.memory.shared/3lbkxqpbsmt2c"), plcEncoded),
            (link(webEncoded), webEncoded),
            (link("at:space/did:web:spaces.example.com%253A8443/app.solstone.memory.shared/3lbkxqpbsmt2c"), webEncoded),
            (link("at:space/did:web:pds.example/app.solstone.memory.shared/3lbkxqpbsmt2c"),
             "at%3Aspace%2Fdid%3Aweb%3Apds.example%2Fapp.solstone.memory.shared%2F3lbkxqpbsmt2c"),
            ("SOLSTONE://Social/join?space=" + plcEncoded, plcEncoded),
            (link("at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.solstone.memory.shared/a.b_c~d:e-f"),
             "at%3Aspace%2Fdid%3Aplc%3Aewvi7nxzyoun6zhxrhs64oiz%2Fapp.solstone.memory.shared%2Fa.b_c~d%3Ae-f"),
            (link("at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.solstone.memory.shared/" + longKey),
             "at%3Aspace%2Fdid%3Aplc%3Aewvi7nxzyoun6zhxrhs64oiz%2Fapp.solstone.memory.shared%2F" + longKey),
        ]
        for (raw, encodedRef) in cases {
            XCTAssertEqual(try self.route(raw), .open(path: Self.joinPath(encodedRef)), raw)
        }
    }

    func testAcceptsARefOfExactly2048BytesAndRejectsOneByteMore() throws {
        func ref(hostLength: Int) -> String {
            "at:space/did:web:" + String(repeating: "a", count: hostLength) + "/app.solstone.memory.shared/k"
        }
        XCTAssertEqual(ref(hostLength: 2002).utf8.count, 2048)
        XCTAssertEqual(
            try self.route(Self.link(ref(hostLength: 2002))),
            .open(path: Self.joinPath(SocialJoinLink.encodeURIComponent(ref(hostLength: 2002))))
        )
        XCTAssertEqual(try self.route(Self.link(ref(hostLength: 2003))), .invalid)
    }

    func testRejectsEverythingElseUnderSocial() throws {
        let did = Self.plcDID
        let plcEncoded = Self.plcEncoded
        func ref(did: String = Self.plcDID, collection: String = "app.solstone.memory.shared", key: String = "3lbkxqpbsmt2c") -> String {
            "at:space/" + did + "/" + collection + "/" + key
        }
        let link = Self.link
        let rejected: [String] = [
            // authority with userinfo or port
            "solstone://user@social/join?space=" + plcEncoded,
            "solstone://social:80/join?space=" + plcEncoded,
            // wrong path
            "solstone://social",
            "solstone://social/",
            "solstone://social?space=" + plcEncoded,
            "solstone://social/?space=" + plcEncoded,
            "solstone://social/join/?space=" + plcEncoded,
            "solstone://social/joins?space=" + plcEncoded,
            "solstone://social/Join?space=" + plcEncoded,
            "solstone://social/%6Aoin?space=" + plcEncoded,
            "solstone://social//join?space=" + plcEncoded,
            "solstone://social/join/extra?space=" + plcEncoded,
            "solstone://social/leave?space=" + plcEncoded,
            // missing, extra or duplicate parameter
            "solstone://social/join",
            "solstone://social/join?",
            "solstone://social/join?space",
            "solstone://social/join?space=",
            "solstone://social/join?Space=" + plcEncoded,
            "solstone://social/join?spaces=" + plcEncoded,
            "solstone://social/join?space=" + plcEncoded + "&x=1",
            "solstone://social/join?x=1&space=" + plcEncoded,
            "solstone://social/join?space=" + plcEncoded + "&",
            "solstone://social/join?space=" + plcEncoded + "&space=" + plcEncoded,
            "solstone://social/join?space=" + plcEncoded + "&d0id=1",
            // fragment
            "solstone://social/join?space=" + plcEncoded + "#",
            "solstone://social/join?space=" + plcEncoded + "#x",
            "solstone://social/join#space=" + plcEncoded,
            // bad DID
            link(ref(did: "did:plc:ewvi7nxzyoun6zhxrhs64oi")),
            link(ref(did: "did:plc:ewvi7nxzyoun6zhxrhs64oizz")),
            link(ref(did: "did:plc:EWVI7NXZYOUN6ZHXRHS64OIZ")),
            link(ref(did: "did:plc:ewvi1nxzyoun6zhxrhs64oiz")),
            link(ref(did: "did:plc:ewvi8nxzyoun6zhxrhs64oiz")),
            link(ref(did: "did:key:ewvi7nxzyoun6zhxrhs64oiz")),
            link(ref(did: "did:web:")),
            link(ref(did: "did:web:%253A8443")),
            link(ref(did: "did:web:spaces.example.com%253a8443")),
            link(ref(did: "did:web:spaces_example.com")),
            link(ref(did: "did:web:spaces.example.com:8443")),
            link(ref(did: "did:web:spaces.example.com%3B8443")),
            link(ref(did: "did:web:spaces.example.com%3")),
            link(ref(did: "DID:plc:ewvi7nxzyoun6zhxrhs64oiz")),
            // wrong shape around the DID
            link(ref(collection: "app.solstone.memory.experience")),
            link(ref(key: "")),
            link(ref(key: ".")),
            link(ref(key: "..")),
            link(ref(key: "a/b")),
            link(ref(key: "a%2Fb")),
            link(ref(key: "a+b")),
            link(ref(key: "a=b")),
            link(ref(key: String(repeating: "k", count: 513))),
            link("at:space/" + did + "/app.solstone.memory.shared"),
            link("at:space/" + did),
            // control bytes, whitespace, non-ASCII and broken escapes
            link(ref(key: "a%00b")),
            link(ref(key: "a%09b")),
            link(ref(key: "a%0Ab")),
            link(ref(key: "a%0Db")),
            link(ref(key: "a%20b")),
            link(ref(key: "a%7Fb")),
            link(ref(key: "%C3%A9")),
            link(ref(key: "a%E9b")),
            link(ref(key: "a%zzb")),
            link(ref(key: "a%")),
            link(ref() + "%20"),
            link("%20" + ref()),
            // at:// is not a space ref
            link("at://" + did + "/app.solstone.memory.shared/3lbkxqpbsmt2c"),
            link("at%3A%2F%2F" + did + "%2Fapp.solstone.memory.shared%2F3lbkxqpbsmt2c"),
            link("at:space//" + did + "/app.solstone.memory.shared/3lbkxqpbsmt2c"),
        ]
        for raw in rejected {
            XCTAssertEqual(SocialJoinLink.route(raw), .invalid, raw)
            XCTAssertEqual(try self.route(raw), .invalid, raw)
        }
    }

    func testOtherAuthoritiesAreNotSocialLinks() throws {
        for raw in [
            "solstone://socials/join?space=" + Self.plcEncoded,
            "solstone://social.example/join?space=" + Self.plcEncoded,
            "https://social/join?space=" + Self.plcEncoded,
            "solstone:social/join?space=" + Self.plcEncoded,
            "solstone://social@example/join?space=" + Self.plcEncoded,
        ] {
            XCTAssertNil(SocialJoinLink.route(raw), raw)
            XCTAssertNil(try self.route(raw), raw)
        }
    }

    func testForwardedJournalPathIsTheExperiencesPageWithTheEncodedRef() throws {
        let path = Self.joinPath(Self.plcEncoded)
        XCTAssertEqual(try self.route(Self.link(Self.plcRef)), .open(path: path))
        let url = try XCTUnwrap(JournalWebPresentation.resolvedURL(activeLocalPort: 8080, path: path))
        XCTAssertEqual(url.absoluteString, "http://127.0.0.1:8080" + path)
        XCTAssertEqual(
            JournalWebPresentation.resolvedURL(activeLocalPort: 8080, path: "/app/open/AbC-_~123456")?.absoluteString,
            "http://127.0.0.1:8080/app/open/AbC-_~123456"
        )
        XCTAssertNil(GarminLinkRoute.route(try XCTUnwrap(URL(string: "solstone://social/join?d0id=1"))))
    }

    func testAReconnectResumesOnlyTheSameJoin() throws {
        let joinA = try XCTUnwrap(JournalWebPresentation.resolvedURL(activeLocalPort: 8080, path: Self.joinPath(Self.plcEncoded)))
        let joinAAfterReconnect = try XCTUnwrap(JournalWebPresentation.resolvedURL(activeLocalPort: 9090, path: Self.joinPath(Self.plcEncoded)))
        let joinB = try XCTUnwrap(JournalWebPresentation.resolvedURL(activeLocalPort: 8080, path: Self.joinPath(Self.webEncoded)))
        let experiences = try XCTUnwrap(JournalWebPresentation.resolvedURL(activeLocalPort: 8080, path: "/app/experiences/"))
        XCTAssertTrue(JournalWebReconnectLocation.isSameEntry(joinAAfterReconnect, joinA))
        XCTAssertFalse(JournalWebReconnectLocation.isSameEntry(joinB, joinA))
        XCTAssertFalse(JournalWebReconnectLocation.isSameEntry(joinA, experiences))
        XCTAssertFalse(JournalWebReconnectLocation.isSameEntry(experiences, joinA))
        XCTAssertFalse(JournalWebReconnectLocation.isSameEntry(joinA, nil))
    }

    @MainActor
    func testIntakeQueuesTheJoinAndAMalformedJoinIsTheSharedNotice() throws {
        let confirmationStore = JournalSendConfirmationStore.memory()
        let appConfig = AppConfig(
            confirmationStore: confirmationStore,
            store: PairingCredentialStore(
                confirmationStore: confirmationStore,
                loadPairing: { nil },
                savePairing: { _ in },
                deletePairing: {}
            )
        )
        let pending = PendingJournalOpenState()
        let socialJoin = PendingSocialJoinState(store: MemoryHeldSocialJoinStore())
        let handoff = PairingHandoffState()
        ExternalPairLinkIntake.handle(
            url: try XCTUnwrap(URL(string: Self.link(Self.plcRef))),
            pairingHandoff: handoff,
            appConfig: appConfig,
            pendingJournalOpen: pending,
            pendingSocialJoin: socialJoin
        )
        XCTAssertNil(pending.request)
        XCTAssertEqual(socialJoin.loadHeldSpaceRef(), Self.plcRef)
        let consumed = socialJoin.consume(pairingPresented: false, isPaired: true, journalSendConfirmed: true)
        XCTAssertEqual(consumed?.spaceRef, Self.plcRef)
        XCTAssertFalse(pending.showsInvalidLinkNotice)

        for raw in ["solstone://social/join?space=" + Self.plcEncoded + "&space=" + Self.plcEncoded,
                    "solstone://social/join?space=" + Self.plcEncoded + "&d0id=1",
                    "solstone://social/leave"] {
            pending.showsInvalidLinkNotice = false
            ExternalPairLinkIntake.handle(
                url: try XCTUnwrap(URL(string: raw)),
                pairingHandoff: handoff,
                appConfig: appConfig,
                pendingJournalOpen: pending,
                pendingSocialJoin: socialJoin
            )
            XCTAssertTrue(pending.showsInvalidLinkNotice, raw)
            XCTAssertNil(pending.request, raw)
            XCTAssertNil(socialJoin.pendingOpen, raw)
            XCTAssertEqual(socialJoin.loadHeldSpaceRef(), Self.plcRef, raw)
            XCTAssertNil(handoff.stagedDraft, raw)
            XCTAssertNil(handoff.pairURLError, raw)
        }
    }
}
