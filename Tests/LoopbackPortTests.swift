// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Darwin
import Foundation
import XCTest

nonisolated final class LoopbackPortTests: XCTestCase {
    func testCountFromElsewhereWithRealLoopbackSockets() throws {
        XCTAssertEqual(LoopbackPort.countFromElsewhere(to: 0), 0)
        XCTAssertEqual(LoopbackPort.countFromElsewhere(to: -1), 0)
        XCTAssertEqual(LoopbackPort.countFromElsewhere(to: 70_000), 0)

        let (listener, port) = try Self.makeLoopbackListener()
        defer { close(listener) }

        // A listening socket with no connected peers counts as zero.
        XCTAssertEqual(LoopbackPort.countFromElsewhere(to: Int(port)), 0)

        // In-process connected pair (both client and accepted sockets owned by this process) -> 0.
        let pair1 = try Self.openLoopbackPair(listener: listener, port: port)
        var openDescriptors: [Int32] = [pair1.client, pair1.accepted]
        defer {
            for fd in openDescriptors where fd >= 0 { close(fd) }
        }
        XCTAssertEqual(LoopbackPort.countFromElsewhere(to: Int(port)), 0)

        // Closing the local client leaves the accepted socket open with no matching local peer FD
        // (same FD-table shape as a peer in another process) -> 1.
        close(pair1.client)
        openDescriptors[0] = -1
        XCTAssertEqual(LoopbackPort.countFromElsewhere(to: Int(port)), 1)

        // Multiple connections: mix of external-like (client closed) and in-process (both open).
        let pair2 = try Self.openLoopbackPair(listener: listener, port: port)
        let pair3 = try Self.openLoopbackPair(listener: listener, port: port)
        let pair4 = try Self.openLoopbackPair(listener: listener, port: port)
        openDescriptors.append(contentsOf: [pair2.client, pair2.accepted, pair3.client, pair3.accepted, pair4.client, pair4.accepted])

        // pair2, pair3, pair4 are still in-process, so count stays 1 (only pair1.accepted).
        XCTAssertEqual(LoopbackPort.countFromElsewhere(to: Int(port)), 1)

        close(pair2.client)
        close(pair3.client)
        openDescriptors[2] = -1
        openDescriptors[4] = -1

        // Now pair1, pair2, pair3 have no local client FD (3), while pair4 stays in-process (0).
        XCTAssertEqual(LoopbackPort.countFromElsewhere(to: Int(port)), 3)

        close(pair1.accepted)
        close(pair2.accepted)
        close(pair3.accepted)
        openDescriptors[1] = -1
        openDescriptors[3] = -1
        openDescriptors[5] = -1
        XCTAssertEqual(LoopbackPort.countFromElsewhere(to: Int(port)), 0)
    }

    func testCountFromElsewhereExactParityIncludingSelfPortMultiplicity() {
        func referenceCount(to port: UInt16, pairs: [(localPort: UInt16, peerPort: UInt16)]) -> Int {
            guard port != 0 else { return 0 }
            var count = 0
            for (index, entry) in pairs.enumerated() where entry.localPort == port {
                let hasReverseElsewhere = pairs.enumerated().contains { otherIndex, other in
                    otherIndex != index && other.localPort == entry.peerPort && other.peerPort == port
                }
                if !hasReverseElsewhere { count += 1 }
            }
            return count
        }

        let cases: [(name: String, port: UInt16, pairs: [(localPort: UInt16, peerPort: UInt16)], expected: Int)] = [
            ("empty", 8080, [], 0),
            ("zero port", 0, [(0, 50001)], 0),
            ("single external socket", 8080, [(8080, 50001)], 1),
            ("single in-process pair", 8080, [(8080, 50001), (50001, 8080)], 0),
            ("single self-connected (port, port) socket", 8080, [(8080, 8080)], 1),
            ("duplicated self-connected (port, port) sockets", 8080, [(8080, 8080), (8080, 8080)], 0),
            ("duplicated external server socket", 8080, [(8080, 50001), (8080, 50001)], 2),
            ("duplicated server socket with local client", 8080, [(8080, 50001), (8080, 50001), (50001, 8080)], 0),
            (
                "mixed multiple connections and unrelated ports",
                8080,
                [
                    (9090, 50001),
                    (8080, 50002),
                    (8080, 50003),
                    (50003, 8080),
                    (8080, 50004),
                    (8080, 8080),
                    (50005, 9090),
                ],
                3
            ),
        ]

        for testCase in cases {
            let actual = LoopbackPort.countFromElsewhere(to: testCase.port, pairs: testCase.pairs)
            let reference = referenceCount(to: testCase.port, pairs: testCase.pairs)
            XCTAssertEqual(actual, testCase.expected, testCase.name)
            XCTAssertEqual(actual, reference, "\(testCase.name): drifted from reference semantics")
        }
    }

    private static func makeLoopbackListener() throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian

        let bindStatus = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindStatus == 0, listen(fd, 16) == 0 else {
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameStatus = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard nameStatus == 0 else {
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return (fd, UInt16(bigEndian: bound.sin_port))
    }

    private static func openLoopbackPair(listener: Int32, port: UInt16) throws -> (client: Int32, accepted: Int32) {
        let client = socket(AF_INET, SOCK_STREAM, 0)
        guard client >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian

        let connectStatus = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connectStatus == 0 else {
            close(client)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        let accepted = accept(listener, nil, nil)
        guard accepted >= 0 else {
            close(client)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return (client, accepted)
    }
}
