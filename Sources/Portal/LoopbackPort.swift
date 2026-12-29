// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Darwin
import Foundation

/// Tells whether a loopback port is still served by this app.
///
/// iOS can take a suspended app's listener, and another app can then hold the same port. An
/// answer from the port proves nothing, since anyone can answer. So this connects to the port and
/// looks for the other end of that connection among the app's own sockets. Nothing is sent.
nonisolated enum LoopbackPort {
    static func isServedByThisApp(_ port: Int, within limit: Duration = .milliseconds(250)) async -> Bool {
        guard let port = UInt16(exactly: port), port != 0 else { return false }
        return await Task.detached(priority: .userInitiated) {
            await self.connectionArrivesHere(port: port, limit: limit)
        }.value
    }

    private static func connectionArrivesHere(port: UInt16, limit: Duration) async -> Bool {
        let client = socket(AF_INET, SOCK_STREAM, 0)
        guard client >= 0 else { return false }
        defer { close(client) }
        guard fcntl(client, F_SETFL, O_NONBLOCK) == 0 else { return false }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let started = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard started == 0 || errno == EINPROGRESS else { return false }
        guard let clientPort = self.port(of: client, using: getsockname) else { return false }

        let deadline = ContinuousClock.now + limit
        repeat {
            var failure: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(client, SOL_SOCKET, SO_ERROR, &failure, &length) == 0, failure == 0 else { return false }
            if self.holdsSocket(localPort: port, peerPort: clientPort, besides: client) { return true }
            try? await Task.sleep(for: .milliseconds(3))
        } while ContinuousClock.now < deadline
        return false
    }

    /// Counts the connections to the port that came from another process, as WebKit's do. It only
    /// looks. A number may be another socket's by the time it is used, so nothing is done to one.
    @concurrent
    static func connectionsFromElsewhere(to port: Int) async -> Int { self.countFromElsewhere(to: port) }

    static func countFromElsewhere(to port: Int) -> Int {
        guard let port = UInt16(exactly: port), port != 0 else { return 0 }
        var incomingPeerPorts: [UInt16] = []
        var pairCounts: [UInt32: Int] = [:]
        for descriptor in 0..<min(getdtablesize(), 10_240) {
            guard let localPort = self.port(of: descriptor, using: getsockname),
                  let peerPort = self.port(of: descriptor, using: getpeername) else { continue }
            pairCounts[Self.pairKey(localPort: localPort, peerPort: peerPort), default: 0] += 1
            if localPort == port { incomingPeerPorts.append(peerPort) }
        }
        return Self.countUnmatched(to: port, incomingPeerPorts: incomingPeerPorts, pairCounts: pairCounts)
    }

    static func countFromElsewhere(to port: UInt16, pairs: [(localPort: UInt16, peerPort: UInt16)]) -> Int {
        guard port != 0 else { return 0 }
        var incomingPeerPorts: [UInt16] = []
        var pairCounts: [UInt32: Int] = [:]
        for pair in pairs {
            pairCounts[Self.pairKey(localPort: pair.localPort, peerPort: pair.peerPort), default: 0] += 1
            if pair.localPort == port { incomingPeerPorts.append(pair.peerPort) }
        }
        return Self.countUnmatched(to: port, incomingPeerPorts: incomingPeerPorts, pairCounts: pairCounts)
    }

    private static func pairKey(localPort: UInt16, peerPort: UInt16) -> UInt32 {
        (UInt32(localPort) << 16) | UInt32(peerPort)
    }

    private static func countUnmatched(
        to port: UInt16,
        incomingPeerPorts: [UInt16],
        pairCounts: [UInt32: Int]
    ) -> Int {
        var count = 0
        for peerPort in incomingPeerPorts {
            let reverseCount = pairCounts[Self.pairKey(localPort: peerPort, peerPort: port), default: 0]
            if peerPort == port ? reverseCount <= 1 : reverseCount == 0 {
                count += 1
            }
        }
        return count
    }

    private static func holdsSocket(localPort: UInt16, peerPort: UInt16, besides client: Int32) -> Bool {
        for descriptor in 0..<min(getdtablesize(), 10_240) where descriptor != client {
            guard self.port(of: descriptor, using: getpeername) == peerPort,
                  self.port(of: descriptor, using: getsockname) == localPort else { continue }
            return true
        }
        return false
    }

    private static func port(
        of descriptor: Int32,
        using read: (Int32, UnsafeMutablePointer<sockaddr>?, UnsafeMutablePointer<socklen_t>?) -> Int32
    ) -> UInt16? {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { read(descriptor, $0, &length) }
        }
        guard status == 0, address.sin_family == sa_family_t(AF_INET),
              address.sin_addr.s_addr == INADDR_LOOPBACK.bigEndian else { return nil }
        return UInt16(bigEndian: address.sin_port)
    }
}
