// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
// Reaches SPLTunnel package internals; relies on Xcode compiling SPM products with testability in Debug.
@testable import SPLTunnel
import XCTest

private struct StubNetworkReader: OwnNetworkReading {
    let value: [IPv4Interface]

    func interfaces() -> [IPv4Interface] {
        value
    }
}

private struct DummyError: Error, Sendable {}

// Fails at dial, before any request bytes are committed, so the candidate loop
// stays free to advance — the behavior the pre-prepare/send transport had.
private final class ThrowingLANPairTransport: LANPairTransport, @unchecked Sendable {
    private let error: any Error & Sendable

    init(error: any Error & Sendable) {
        self.error = error
    }

    func prepare(
        host _: String,
        port _: Int,
        caFingerprintBytes _: [UInt8],
        unpinnedInterface _: Bool
    ) async throws -> any LANPairAttempt {
        throw error
    }
}

nonisolated final class PairFailureReasonTests: XCTestCase {
    func testPairErrorMappingCases() {
        XCTAssertEqual(self.classify(PairError.nonceExpired), .codeExpired)
        XCTAssertEqual(self.classify(PairError.pairingWindowClosed), .codeExpired)
        XCTAssertEqual(self.classify(PairError.lanCAFingerprintMismatch), .wrongSolstone)
        XCTAssertEqual(self.classify(PairError.directInstanceMismatch), .wrongSolstone)
        XCTAssertEqual(self.classify(PairError.relayInstanceMismatch), .relayInstanceMismatch)
        XCTAssertEqual(self.classify(PairError.directAddressNotLocal), .directAddressNotLocal)
        XCTAssertEqual(self.classify(PairURLError.disallowedDirectAddress("0.0.0.0")), .directAddressNotLocal)
        XCTAssertEqual(self.classify(PairError.localNetworkDenied), .localNetworkDenied)
        XCTAssertEqual(self.classify(PairError.lanResponseInvalid(status: 400)), .generic)
        XCTAssertEqual(self.classify(PairError.lanResponseInvalid(status: nil)), .generic)
        XCTAssertEqual(self.classify(PairError.lanRequestFailed(underlying: nil)), .generic)

        let expectedDifferentNetwork = PairFailureReason.differentNetwork(
            phoneAddress: "192.168.1.20",
            targetAddress: "10.0.0.5"
        )
        XCTAssertEqual(
            self.classify(PairError.lanRequestFailed(underlying: URLError(.cannotConnectToHost))),
            expectedDifferentNetwork
        )
        XCTAssertEqual(
            self.classify(PairError.lanRequestFailed(underlying: URLError(.timedOut))),
            expectedDifferentNetwork
        )
        XCTAssertEqual(
            self.classify(PairError.lanRequestFailed(underlying: URLError(.networkConnectionLost))),
            expectedDifferentNetwork
        )
        XCTAssertEqual(
            self.classify(PairError.lanRequestFailed(underlying: URLError(.cannotFindHost))),
            expectedDifferentNetwork
        )
        XCTAssertEqual(
            self.classify(PairError.lanRequestFailed(underlying: DummyError())),
            expectedDifferentNetwork
        )

        XCTAssertEqual(self.classify(PairError.csrBuildFailed), .generic)
        XCTAssertEqual(self.classify(PairError.attestationRejected(status: 403)), .generic)
        XCTAssertEqual(self.classify(PairError.relayRequestFailed(underlying: URLError(.timedOut))), .generic)
    }

    func testLanClosedBeforeResponseMapsToConnectionDropped() {
        XCTAssertEqual(self.classify(PairError.lanClosedBeforeResponse), .connectionDropped)
    }

    func testOnlyConnectionNeverEstablishedUsesCrossNetworkDecision() {
        let target = "10.0.0.5"
        let interfaces = [IPv4Interface(address: "192.168.1.20", netmask: "255.255.255.0")]

        XCTAssertEqual(
            PairFailureReason.classify(
                error: PairError.pairingWindowClosed,
                targetAddress: target,
                interfaces: interfaces
            ),
            .codeExpired
        )
        XCTAssertEqual(
            PairFailureReason.classify(
                error: PairError.lanResponseInvalid(status: nil),
                targetAddress: target,
                interfaces: interfaces
            ),
            .generic
        )
        XCTAssertEqual(
            PairFailureReason.classify(
                error: PairError.lanCAFingerprintMismatch,
                targetAddress: target,
                interfaces: interfaces
            ),
            .wrongSolstone
        )
    }

    func testCrossNetworkDecisionSubnetCases() {
        XCTAssertEqual(
            self.classifyConnectionFailure(
                targetAddress: "10.0.0.5",
                interfaces: [IPv4Interface(address: "192.168.1.20", netmask: "255.255.255.0")]
            ),
            .differentNetwork(phoneAddress: "192.168.1.20", targetAddress: "10.0.0.5")
        )
        XCTAssertEqual(
            self.classifyConnectionFailure(
                targetAddress: "192.168.1.99",
                interfaces: [IPv4Interface(address: "192.168.1.20", netmask: "255.255.255.0")]
            ),
            .hostUnreachable(targetAddress: "192.168.1.99")
        )
        XCTAssertEqual(
            self.classifyConnectionFailure(
                targetAddress: "10.0.250.9",
                interfaces: [IPv4Interface(address: "10.0.5.4", netmask: "255.255.0.0")]
            ),
            .hostUnreachable(targetAddress: "10.0.250.9")
        )
        XCTAssertEqual(
            self.classifyConnectionFailure(
                targetAddress: "10.1.0.9",
                interfaces: [IPv4Interface(address: "10.0.5.4", netmask: "255.255.0.0")]
            ),
            .differentNetwork(phoneAddress: "10.0.5.4", targetAddress: "10.1.0.9")
        )
        XCTAssertEqual(
            self.classifyConnectionFailure(
                targetAddress: "192.168.1.5",
                interfaces: [
                    IPv4Interface(address: "10.8.0.2", netmask: "255.255.255.0"),
                    IPv4Interface(address: "192.168.1.20", netmask: "255.255.255.0")
                ]
            ),
            .hostUnreachable(targetAddress: "192.168.1.5")
        )
        XCTAssertEqual(
            self.classifyConnectionFailure(
                targetAddress: "192.168.1.5",
                interfaces: [IPv4Interface(address: "100.64.10.2", netmask: "255.192.0.0")]
            ),
            .differentNetwork(phoneAddress: "100.64.10.2", targetAddress: "192.168.1.5")
        )
        XCTAssertEqual(
            self.classifyConnectionFailure(targetAddress: "192.168.1.5", interfaces: []),
            .hostUnreachable(targetAddress: "192.168.1.5")
        )
        XCTAssertEqual(
            self.classifyConnectionFailure(
                targetAddress: "198.51.100.10",
                interfaces: [IPv4Interface(address: "192.168.1.20", netmask: "255.255.255.0")]
            ),
            .publicJournalUnreachable(targetAddress: "198.51.100.10")
        )
        XCTAssertEqual(
            self.classifyConnectionFailure(targetAddress: "198.51.100.10", interfaces: []),
            .publicJournalUnreachable(targetAddress: "198.51.100.10")
        )
        XCTAssertEqual(
            self.classifyConnectionFailure(
                targetAddress: "198.51.100.10",
                interfaces: [IPv4Interface(address: "198.51.100.20", netmask: "255.255.255.0")]
            ),
            .hostUnreachable(targetAddress: "198.51.100.10")
        )
    }

    func testMalformedTargetsNeverClassifyAsDifferentNetwork() {
        let interfaces = [IPv4Interface(address: "192.168.1.20", netmask: "255.255.255.0")]

        XCTAssertEqual(
            self.classifyConnectionFailure(targetAddress: "mymac.local", interfaces: interfaces),
            .hostUnreachable(targetAddress: "mymac.local")
        )
        XCTAssertEqual(
            self.classifyConnectionFailure(targetAddress: "192.168.1.999", interfaces: interfaces),
            .hostUnreachable(targetAddress: "192.168.1.999")
        )
        XCTAssertEqual(
            self.classifyConnectionFailure(targetAddress: nil, interfaces: interfaces),
            .hostUnreachable(targetAddress: nil)
        )
        XCTAssertEqual(
            self.classifyConnectionFailure(targetAddress: "192.168.1.5", interfaces: []),
            .hostUnreachable(targetAddress: "192.168.1.5")
        )
    }

    func testIPv4ParsingSubnetMathAndReaderAddressFilters() {
        XCTAssertEqual(parseIPv4("192.168.1.5"), [192, 168, 1, 5])
        XCTAssertEqual(parseIPv4("001.002.003.004"), [1, 2, 3, 4])
        XCTAssertNil(parseIPv4(nil))
        XCTAssertNil(parseIPv4("192.168.1"))
        XCTAssertNil(parseIPv4("192.168.1.999"))
        XCTAssertNil(parseIPv4("192.168.1.5:8443"))
        XCTAssertNil(parseIPv4("::ffff:192.168.1.5"))
        XCTAssertNil(parseIPv4("mymac.local"))
        XCTAssertNil(parseIPv4("192.168..1"))

        let mask24 = packIPv4([255, 255, 255, 0])
        XCTAssertEqual(
            packIPv4([192, 168, 1, 44]) & mask24,
            packIPv4([192, 168, 1, 20]) & mask24
        )
        XCTAssertNotEqual(
            packIPv4([192, 168, 2, 44]) & mask24,
            packIPv4([192, 168, 1, 20]) & mask24
        )

        XCTAssertFalse(GetifaddrsNetworkReader.isUsableAddress("127.0.0.1"))
        XCTAssertFalse(GetifaddrsNetworkReader.isUsableAddress("169.254.1.2"))
        XCTAssertTrue(GetifaddrsNetworkReader.isUsableAddress("192.168.1.20"))
        _ = GetifaddrsNetworkReader().interfaces()
    }

    func testLoopbackHostDetection() {
        XCTAssertTrue(isLoopbackHost("localhost"))
        XCTAssertTrue(isLoopbackHost("LOCALHOST"))
        XCTAssertTrue(isLoopbackHost("127.0.0.1"))
        XCTAssertTrue(isLoopbackHost("127.0.0.2"))
        XCTAssertTrue(isLoopbackHost("127.1.2.3"))
        XCTAssertTrue(isLoopbackHost("localhost:5015"))
        XCTAssertTrue(isLoopbackHost("::1"))

        XCTAssertFalse(isLoopbackHost("192.168.1.5"))
        XCTAssertFalse(isLoopbackHost("mymac.local"))
        XCTAssertFalse(isLoopbackHost("10.0.0.1"))
    }

    func testOrderCandidatesBySubnetStablePartitionKeepsOffSubnet() {
        let candidates = [
            PairCandidate(address: "198.51.100.10", port: 7657),
            PairCandidate(address: "192.168.1.90", port: 7657),
            PairCandidate(address: "203.0.113.8", port: 7657),
            PairCandidate(address: "10.0.250.9", port: 7657),
            PairCandidate(address: "journal.local", port: 7657)
        ]
        let interfaces = [
            IPv4Interface(address: "192.168.1.20", netmask: "255.255.255.0"),
            IPv4Interface(address: "10.0.5.4", netmask: "255.255.0.0")
        ]

        XCTAssertEqual(
            orderCandidatesBySubnet(candidates, interfaces: interfaces),
            [
                PairCandidate(address: "192.168.1.90", port: 7657),
                PairCandidate(address: "10.0.250.9", port: 7657),
                PairCandidate(address: "198.51.100.10", port: 7657),
                PairCandidate(address: "203.0.113.8", port: 7657),
                PairCandidate(address: "journal.local", port: 7657)
            ]
        )
    }

    func testOrderCandidatesBySubnetWithEmptyInterfacesKeepsOriginalOrder() {
        let candidates = [
            PairCandidate(address: "198.51.100.10", port: 7657),
            PairCandidate(address: "192.168.1.90", port: 7657)
        ]

        XCTAssertEqual(orderCandidatesBySubnet(candidates, interfaces: []), candidates)
    }

    func testClassifyExhaustedPrecedence() {
        let interfaces = [IPv4Interface(address: "192.168.1.20", netmask: "255.255.255.0")]

        XCTAssertEqual(
            PairFailureReason.classifyExhausted(
                sawCAFingerprintMismatch: true,
                candidateAddresses: ["192.168.1.90"],
                interfaces: interfaces
            ),
            .wrongSolstone
        )
        XCTAssertEqual(
            PairFailureReason.classifyExhausted(
                sawCAFingerprintMismatch: false,
                candidateAddresses: ["10.0.0.5", "192.168.1.90"],
                interfaces: interfaces
            ),
            .hostUnreachable(targetAddress: "192.168.1.90")
        )
        XCTAssertEqual(
            PairFailureReason.classifyExhausted(
                sawCAFingerprintMismatch: false,
                candidateAddresses: ["10.0.0.5", "198.51.100.10"],
                interfaces: interfaces
            ),
            .differentNetwork(phoneAddress: "192.168.1.20", targetAddress: "10.0.0.5")
        )
        XCTAssertEqual(
            PairFailureReason.classifyExhausted(
                sawCAFingerprintMismatch: false,
                candidateAddresses: ["198.51.100.10", "10.0.0.5"],
                interfaces: interfaces
            ),
            .differentNetwork(phoneAddress: "192.168.1.20", targetAddress: "10.0.0.5")
        )
        XCTAssertEqual(
            PairFailureReason.classifyExhausted(
                sawCAFingerprintMismatch: false,
                candidateAddresses: ["198.51.100.10", "203.0.113.8"],
                interfaces: interfaces
            ),
            .publicJournalUnreachable(targetAddress: "198.51.100.10")
        )
        XCTAssertEqual(
            PairFailureReason.classifyExhausted(
                sawCAFingerprintMismatch: false,
                candidateAddresses: ["10.0.0.5"],
                interfaces: []
            ),
            .journalUnreachableOffLAN
        )
        XCTAssertEqual(
            PairFailureReason.classifyExhausted(
                sawCAFingerprintMismatch: false,
                candidateAddresses: ["journal.local"],
                interfaces: []
            ),
            .journalUnreachableOffLAN
        )
        XCTAssertEqual(
            PairFailureReason.classifyExhausted(
                sawCAFingerprintMismatch: false,
                candidateAddresses: [],
                interfaces: []
            ),
            .journalUnreachableOffLAN
        )
        XCTAssertEqual(
            PairFailureReason.classifyExhausted(
                sawCAFingerprintMismatch: false,
                candidateAddresses: ["198.51.100.10"],
                interfaces: []
            ),
            .publicJournalUnreachable(targetAddress: "198.51.100.10")
        )
        XCTAssertEqual(
            PairFailureReason.classifyExhausted(
                sawCAFingerprintMismatch: false,
                candidateAddresses: ["198.51.100.10", "203.0.113.8"],
                interfaces: []
            ),
            .publicJournalUnreachable(targetAddress: "198.51.100.10")
        )
    }

    func testPairFailureMessageCopyIsLocked() {
        XCTAssertEqual(
            PairFailureReason.publicJournalUnreachable(targetAddress: "198.51.100.10").message,
            "couldn't reach your journal at 198.51.100.10. make sure it's running, then try again."
        )
        XCTAssertEqual(
            PairFailureReason.publicJournalUnreachable(targetAddress: nil).message,
            "couldn't reach your journal. make sure it's running, then try again."
        )
        XCTAssertFalse(
            PairFailureReason.publicJournalUnreachable(targetAddress: "198.51.100.10").message
                .contains("cellular")
        )
        XCTAssertFalse(
            PairFailureReason.publicJournalUnreachable(targetAddress: "198.51.100.10").message
                .contains("wi-fi")
        )
        XCTAssertFalse(
            PairFailureReason.publicJournalUnreachable(targetAddress: "198.51.100.10").message
                .contains("private network")
        )
        XCTAssertEqual(
            PairFailureReason.differentNetwork(phoneAddress: "192.168.1.20", targetAddress: "10.0.0.5").message,
            """
            this device and your journal are on different networks.
            this device: 192.168.1.20
            your journal: 10.0.0.5
            connect both to the same wi-fi, then try again.
            turning on private network on your journal lets your devices reach it from anywhere.
            """
        )
        XCTAssertEqual(
            PairFailureReason.hostUnreachable(targetAddress: "192.168.1.99").message,
            "couldn't reach your journal at 192.168.1.99. make sure it's running and on the same wi-fi, then try again. some networks block devices from connecting directly. turning on private network on your journal lets your devices reach it from anywhere."
        )
        XCTAssertEqual(
            PairFailureReason.hostUnreachable(targetAddress: nil).message,
            "couldn't reach your journal. make sure it's running and on the same wi-fi, then try again. turning on private network on your journal lets your devices reach it from anywhere."
        )
        XCTAssertEqual(
            PairFailureReason.journalUnreachableOffLAN.message,
            "your journal isn't reachable from here. you're on cellular, and pairing needs to reach your journal directly. join the same wi-fi as your journal, or try again when you're home. everything the solstone app has taken in is on this device and syncs once you reconnect."
        )
        XCTAssertFalse(
            PairFailureReason.journalUnreachableOffLAN.message
                .contains("you can also switch your journal to private network to pair from anywhere")
        )
        XCTAssertFalse(
            PairFailureReason.journalUnreachableOffLAN.message
                .contains("private network")
        )
        XCTAssertEqual(
            PairFailureReason.directAddressNotLocal.message,
            "that pairing link points to an address that can't be opened. copy the link from your journal again and try again."
        )
        XCTAssertEqual(
            PairFailureReason.wrongSolstone.message,
            "this journal's identity doesn't match the pairing code. double-check which journal you're pairing, then try again with a new code."
        )
    }

    func testPublicIPv4ClassificationAndRangeEdges() {
        XCTAssertTrue(isPublicIPv4Literal("172.15.255.255"))
        XCTAssertFalse(isPublicIPv4Literal("172.16.0.1"))
        XCTAssertFalse(isPublicIPv4Literal("172.31.255.255"))
        XCTAssertTrue(isPublicIPv4Literal("172.32.0.1"))
        XCTAssertFalse(isPublicIPv4Literal("10.2.3.4"))
        XCTAssertFalse(isPublicIPv4Literal("192.168.4.20"))
        XCTAssertTrue(isPublicIPv4Literal("100.63.255.255"))
        XCTAssertFalse(isPublicIPv4Literal("100.64.0.0"))
        XCTAssertFalse(isPublicIPv4Literal("100.64.0.1"))
        XCTAssertFalse(isPublicIPv4Literal("100.127.255.255"))
        XCTAssertTrue(isPublicIPv4Literal("100.128.0.0"))
        XCTAssertFalse(isPublicIPv4Literal("127.0.0.1"))
        XCTAssertFalse(isPublicIPv4Literal("169.254.1.10"))
        XCTAssertTrue(isPublicIPv4Literal("198.51.100.10"))
        XCTAssertTrue(isPublicIPv4Literal("203.0.113.8"))
        XCTAssertTrue(isPublicIPv4Literal("8.8.8.8"))
        XCTAssertFalse(isPublicIPv4Literal("mymac.local"))
        XCTAssertFalse(isPublicIPv4Literal("fd12:3456::1"))
        XCTAssertFalse(isPublicIPv4Literal("192.168.1.999"))
        XCTAssertFalse(isPublicIPv4Literal("10.0.0.1."))
    }

    @MainActor
    func testCoordinatorPassesPairURLAddressToClassifier() async throws {
        let client = PairClient(
            session: .shared,
            lanTransport: ThrowingLANPairTransport(error: DummyError()),
            clientInfo: SPLRuntime.clientInfo
        )
        let coordinator = PairFlowCoordinator(
            store: Self.isolatedCredentials(),
            pairClient: client,
            networkReader: StubNetworkReader(value: [
                IPv4Interface(address: "192.168.1.20", netmask: "255.255.255.0")
            ])
        )

        let pairURL = try PairURL.parse(Self.differentNetworkDirectURL())
        let port = try XCTUnwrap(pairURL.candidates.first?.port)
        do {
            try await coordinator.handlePairURL(pairURL)
            XCTFail("expected direct pairing to fail")
        } catch {}

        XCTAssertEqual(
            coordinator.state,
            .failed(error: PairFailureReason.differentNetwork(
                phoneAddress: "192.168.1.20",
                targetAddress: "10.0.2.42:\(port)"
            ).message)
        )
    }

    @MainActor
    func testPairFailureAddressesCarryThePairingLinkPort() {
        let candidates = [
            PairCandidate(address: "192.168.1.99", port: 7657),
            PairCandidate(address: "198.51.100.10", port: 8443),
        ]
        XCTAssertEqual(
            PairFailureReason.hostUnreachable(targetAddress: "192.168.1.99").showingPorts(of: candidates).message,
            "couldn't reach your journal at 192.168.1.99:7657. make sure it's running and on the same wi-fi, then try again. some networks block devices from connecting directly. turning on private network on your journal lets your devices reach it from anywhere."
        )
        XCTAssertEqual(
            PairFailureReason.publicJournalUnreachable(targetAddress: "198.51.100.10").showingPorts(of: candidates),
            .publicJournalUnreachable(targetAddress: "198.51.100.10:8443")
        )
        XCTAssertEqual(
            PairFailureReason.differentNetwork(phoneAddress: "10.0.0.2", targetAddress: "192.168.1.99").showingPorts(of: candidates),
            .differentNetwork(phoneAddress: "10.0.0.2", targetAddress: "192.168.1.99:7657")
        )
        XCTAssertEqual(PairFailureReason.hostUnreachable(targetAddress: nil).showingPorts(of: candidates), .hostUnreachable(targetAddress: nil))
        XCTAssertEqual(PairFailureReason.codeExpired.showingPorts(of: candidates), .codeExpired)
        XCTAssertEqual(
            PairFlowCoordinator.message(
                for: PairError.lanRequestFailed(underlying: DummyError()),
                targetAddress: "192.168.1.99",
                targetPort: 7657,
                interfaces: [IPv4Interface(address: "192.168.1.20", netmask: "255.255.255.0")]
            ),
            PairFailureReason.hostUnreachable(targetAddress: "192.168.1.99:7657").message
        )
    }

    @MainActor
    func testCoordinatorRendersDirectAddressNotLocalCopy() async throws {
        let coordinator = PairFlowCoordinator(
            store: Self.isolatedCredentials(),
            networkReader: StubNetworkReader(value: []),
            pairOperation: { _, _, _, _ in
                throw PairError.directAddressNotLocal
            }
        )

        do {
            try await coordinator.handlePairURL(try PairURL.parse(Self.differentNetworkDirectURL()))
            XCTFail("expected direct address admission to fail")
        } catch let error as PairError {
            XCTAssertEqual(error, .directAddressNotLocal)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertEqual(
            coordinator.state,
            .failed(
                error: "that pairing link points to an address that can't be opened. copy the link from your journal again and try again."
            )
        )
    }

    private static func isolatedCredentials() -> PairingCredentialStore {
        PairingCredentialStore(
            confirmationStore: .memory(),
            loadPairing: { nil },
            savePairing: { _ in },
            deletePairing: {}
        )
    }

    private func classify(
        _ error: Error,
        targetAddress: String? = "10.0.0.5",
        interfaces: [IPv4Interface] = [IPv4Interface(address: "192.168.1.20", netmask: "255.255.255.0")]
    ) -> PairFailureReason {
        PairFailureReason.classify(error: error, targetAddress: targetAddress, interfaces: interfaces)
    }

    private func classifyConnectionFailure(
        targetAddress: String?,
        interfaces: [IPv4Interface]
    ) -> PairFailureReason {
        self.classify(PairError.lanRequestFailed(underlying: DummyError()), targetAddress: targetAddress, interfaces: interfaces)
    }

    private static func differentNetworkDirectURL() -> URL {
        URL(string: "https://go.solstone.app/p#0G0GM00258DSX8DJRFAEBXG7308J4CT4ANK7F26YNPZEZJQYQAZ028T5CY4TQKFF")!
    }
}
