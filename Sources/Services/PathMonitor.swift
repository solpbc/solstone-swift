// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Network

public struct NetworkPathStatus: Equatable, Sendable {
    public let isSatisfied: Bool
    public let isWiFi: Bool
    public let isCellular: Bool
    public let isExpensive: Bool
    public let isConstrained: Bool

    public nonisolated init(
        isSatisfied: Bool,
        isWiFi: Bool,
        isCellular: Bool,
        isExpensive: Bool,
        isConstrained: Bool
    ) {
        self.isSatisfied = isSatisfied
        self.isWiFi = isWiFi
        self.isCellular = isCellular
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }
}

nonisolated func networkStatusText(_ status: NetworkPathStatus?) -> String {
    guard let status else { return AppStrings.ios_tunnel_diagnosticlabel2() }
    let iface: String
    if status.isWiFi {
        iface = AppStrings.ios_presentation_diagnosticlog_n18()
    } else if status.isCellular {
        iface = AppStrings.ios_presentation_diagnosticlog_n19()
    } else {
        iface = AppStrings.ios_tunnel_exportlabel2()
    }
    if status.isSatisfied {
        return iface
    }
    if status.isWiFi {
        return AppStrings.ios_services_networkstatustext2()
    }
    if status.isCellular {
        return AppStrings.ios_services_networkstatustext()
    }
    return AppStrings.ios_connection_statusofflinelabel()
}

private extension NetworkPathStatus {
    nonisolated init(path: NWPath) {
        self.init(
            isSatisfied: path.status == .satisfied,
            isWiFi: path.usesInterfaceType(.wifi),
            isCellular: path.usesInterfaceType(.cellular),
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained
        )
    }
}

protocol PathMonitoringSource: AnyObject, Sendable {
    func start(onPathChange: @Sendable @escaping (NetworkPathStatus) -> Void)
    func stop()
}

private final class NWPathMonitoringSource: PathMonitoringSource, @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.solstone.swift.path-monitor")
    private var monitor: NWPathMonitor?

    func start(onPathChange: @Sendable @escaping (NetworkPathStatus) -> Void) {
        stop()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            onPathChange(NetworkPathStatus(path: path))
        }
        self.monitor = monitor
        monitor.start(queue: queue)
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
    }
}

@MainActor
public final class PathMonitor: Sendable {
    private let source: PathMonitoringSource
    private var debounceTask: Task<Void, Never>?
    private var generation = 0
    public private(set) var isMonitoring = false

    public init() {
        self.source = NWPathMonitoringSource()
    }

    init(source: PathMonitoringSource) {
        self.source = source
    }

    public func start(onPathChange: @Sendable @escaping (NetworkPathStatus) -> Void) {
        stop()
        self.isMonitoring = true
        let generation = self.generation
        source.start { [weak self] status in
            Task { @MainActor in
                guard let self, self.generation == generation else {
                    return
                }
                self.schedulePathChange(status, onPathChange)
            }
        }
    }

    public func stop() {
        generation += 1
        debounceTask?.cancel()
        debounceTask = nil
        self.isMonitoring = false
        source.stop()
    }

    private func schedulePathChange(
        _ status: NetworkPathStatus,
        _ onPathChange: @Sendable @escaping (NetworkPathStatus) -> Void
    ) {
        debounceTask?.cancel()
        let generation = self.generation
        debounceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, self.generation == generation else {
                return
            }
            onPathChange(status)
        }
    }
}
