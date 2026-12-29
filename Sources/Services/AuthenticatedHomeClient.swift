// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import SolstoneMobile
import os
import SolstoneSPL

nonisolated private let aboutReadLog = Logger(subsystem: "app.solstone.swift", category: "home-about")

nonisolated final class JournalVersionRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

nonisolated struct ClientsSelfReported: Codable, Equatable, Sendable {
    let name: String?
    let platform: String?
    let deviceType: String?
    let appID: String?
    let appVersion: String?

    enum CodingKeys: String, CodingKey {
        case name
        case platform
        case deviceType = "device_type"
        case appID = "app_id"
        case appVersion = "app_version"
    }

    init(name: String? = nil, platform: String? = nil, deviceType: String? = nil, appID: String? = nil, appVersion: String? = nil) {
        self.name = name
        self.platform = platform
        self.deviceType = deviceType
        self.appID = appID
        self.appVersion = appVersion
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.contains(.name),
              container.contains(.platform),
              container.contains(.deviceType),
              container.contains(.appID),
              container.contains(.appVersion) else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing required key in reported object"))
        }
        self.name = try container.decodeIfPresent(String.self, forKey: .name)
        self.platform = try container.decodeIfPresent(String.self, forKey: .platform)
        self.deviceType = try container.decodeIfPresent(String.self, forKey: .deviceType)
        self.appID = try container.decodeIfPresent(String.self, forKey: .appID)
        self.appVersion = try container.decodeIfPresent(String.self, forKey: .appVersion)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.name, forKey: .name)
        try container.encode(self.platform, forKey: .platform)
        try container.encode(self.deviceType, forKey: .deviceType)
        try container.encode(self.appID, forKey: .appID)
        try container.encode(self.appVersion, forKey: .appVersion)
    }
}

nonisolated struct ClientsSelfJournal: Codable, Equatable, Sendable {
    let name: String?
    let version: String

    enum CodingKeys: String, CodingKey {
        case name
        case version
    }

    init(name: String?, version: String) {
        self.name = name
        self.version = version
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.contains(.name), container.contains(.version) else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing required key in journal object"))
        }
        self.name = try container.decodeIfPresent(String.self, forKey: .name)
        self.version = try container.decode(String.self, forKey: .version)
    }
}

nonisolated struct ClientsSelfResource: Codable, Equatable, Sendable {
    let protocolVersion: Int
    let revision: UInt64
    let reported: ClientsSelfReported?
    let ownerLabel: String?
    let displayLabel: String
    let updatedAt: String?
    let journal: ClientsSelfJournal

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case revision
        case reported
        case ownerLabel = "owner_label"
        case displayLabel = "display_label"
        case updatedAt = "updated_at"
        case journal
    }

    init(
        protocolVersion: Int = 1,
        revision: UInt64,
        reported: ClientsSelfReported?,
        ownerLabel: String?,
        displayLabel: String,
        updatedAt: String?,
        journal: ClientsSelfJournal
    ) {
        self.protocolVersion = protocolVersion
        self.revision = revision
        self.reported = reported
        self.ownerLabel = ownerLabel
        self.displayLabel = displayLabel
        self.updatedAt = updatedAt
        self.journal = journal
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.contains(.protocolVersion),
              container.contains(.revision),
              container.contains(.reported),
              container.contains(.ownerLabel),
              container.contains(.displayLabel),
              container.contains(.updatedAt),
              container.contains(.journal) else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing required key in ClientsSelfResource"))
        }
        self.protocolVersion = try container.decode(Int.self, forKey: .protocolVersion)
        guard self.protocolVersion == 1 else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "protocol_version must be 1"))
        }
        self.revision = try container.decode(UInt64.self, forKey: .revision)
        self.reported = try container.decodeIfPresent(ClientsSelfReported.self, forKey: .reported)
        self.ownerLabel = try container.decodeIfPresent(String.self, forKey: .ownerLabel)
        self.displayLabel = try container.decode(String.self, forKey: .displayLabel)
        self.updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt)
        self.journal = try container.decode(ClientsSelfJournal.self, forKey: .journal)
    }
}

nonisolated struct ClientsSelfPutPayload: Encodable, Sendable {
    let protocolVersion: Int = 1
    let expectedRevision: UInt64
    let reported: ClientsSelfReported

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case expectedRevision = "expected_revision"
        case reported
    }
}

nonisolated enum ClientsSelfFetchResult: Sendable, Equatable {
    case success(ClientsSelfResource)
    case notFound
    case unsupported
    case conflict(UInt64?)
    case malformedOrFailed
}

nonisolated enum ClientsSelfPutResult: Sendable, Equatable {
    case success(ClientsSelfResource)
    case conflict
    case notFound
    case failed
}

nonisolated enum RelayAccessFetchResult: Sendable, Equatable {
    case ready(ReadyRelayAccess)
    case notConfigured
    case unavailable(Int)
    case notFound
    case malformedOrFailed
}

nonisolated struct JournalAboutFacts: Sendable, Equatable {
    let version: String
    let os: String
    let osVersion: String
    let arch: String
    let build: String?
}

nonisolated enum JournalAboutFetchResult: Sendable, Equatable {
    case success(JournalAboutFacts)
    case notFound
    case failed
}

/// What a journal's `/api/system/status` said, or that it could not be read.
nonisolated enum JournalStatusReport: Equatable, Sendable {
    case read(version: String?, capabilities: [String]?)
    case failed

    /// Whether this response lists `capability`. A missing or malformed list lists nothing.
    func lists(_ capability: String) -> Bool {
        guard case .read(_, let capabilities?) = self else { return false }
        return capabilities.contains(capability)
    }
}

nonisolated final class AuthenticatedHomeClient: Sendable {
    private static let maxBodyBytes = 65_536
    private static let maxCatalogBodyBytes = 524_288

    private static func timeInterval(for duration: Duration) -> TimeInterval {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) * 1e-18
        return max(0.05, seconds)
    }

    public static let defaultSessionFactory: @Sendable (Duration) -> URLSession = { timeout in
        let configuration = URLSessionConfiguration.ephemeral
        let interval = AuthenticatedHomeClient.timeInterval(for: timeout)
        configuration.timeoutIntervalForRequest = interval
        configuration.timeoutIntervalForResource = interval
        configuration.connectionProxyDictionary = [:]
        return URLSession(
            configuration: configuration,
            delegate: JournalVersionRedirectDelegate(),
            delegateQueue: nil
        )
    }

    private let customSessionFactory: (@Sendable (Duration) -> URLSession)?

    private let statusReads = InFlightStatusReads()
    private let pairingGeneration: @Sendable () -> UInt64

    init(pairingGeneration: @escaping @Sendable () -> UInt64 = { 0 }, sessionFactory: (@Sendable (Duration) -> URLSession)? = nil) {
        self.pairingGeneration = pairingGeneration
        self.customSessionFactory = sessionFactory
    }

    func acquireSession(timeout: Duration) -> (session: URLSession, ownsSession: Bool) {
        if let customSessionFactory = self.customSessionFactory {
            return (customSessionFactory(timeout), true)
        }
        return (Self.sharedRedirectRefusingLoopbackSession, false)
    }

    private func fetchCappedData(
        for request: URLRequest,
        timeout: Duration,
        maxBytes: Int = AuthenticatedHomeClient.maxBodyBytes
    ) async throws -> (Data, HTTPURLResponse) {
        let (session, ownsSession) = self.acquireSession(timeout: timeout)
        defer {
            if ownsSession { session.invalidateAndCancel() }
        }
        let outbound = request
        return try await withThrowingTaskGroup(of: (Data, HTTPURLResponse).self) { group in
            group.addTask {
                let reply = try await LoopbackGuard.shared.send(outbound, in: session, maxBytes: maxBytes)
                guard let response = reply.response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                guard !reply.isTruncated else { throw URLError(.dataLengthExceedsMaximum) }
                return (reply.data, response)
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw CancellationError()
            }
            return result
        }
    }

    func sourceRequest(localPort: Int, path: String, timeout: Duration = .seconds(5)) async throws -> (Data, Int) {
        guard (1...65535).contains(localPort),
              let url = URL(string: "http://127.0.0.1:\(localPort)\(path)") else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeInterval(for: timeout))
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await self.fetchCappedData(for: request, timeout: timeout)
        return (data, response.statusCode)
    }

    /// Process-wide ephemeral `URLSession` for internal `127.0.0.1` loopback callers that do not
    /// require a custom delegate. Avoids disk-backed `URLCache`, cookie storage, and system proxy
    /// lookups on frequent local requests while keeping `URLSession.shared` request semantics.
    static let sharedEphemeralLoopbackSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()

    /// Process-wide ephemeral `URLSession` for internal `127.0.0.1` loopback callers that refuse
    /// HTTP redirects via `JournalVersionRedirectDelegate`. Reused by default across
    /// `AuthenticatedHomeClient` requests to avoid per-request session creation and teardown.
    /// Does not impose a tighter session-wide `timeoutIntervalForResource` / `timeoutIntervalForRequest`
    /// ceiling than Darwin defaults (60 s / 7 d) so callers such as `WebTileClient.blob(cid:)`
    /// (`timeout: .seconds(60)`) are bounded solely by their explicit per-request deadline.
    static let sharedRedirectRefusingLoopbackSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = [:]
        return URLSession(
            configuration: configuration,
            delegate: JournalVersionRedirectDelegate(),
            delegateQueue: nil
        )
    }()

    public static func makeReusableLoopbackSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 35
        configuration.timeoutIntervalForResource = 45
        return URLSession(
            configuration: configuration,
            delegate: JournalVersionRedirectDelegate(),
            delegateQueue: nil
        )
    }

    /// Bounded loopback GET over a caller-owned reusable `URLSession`.
    /// Carries loopback capability, disables proxies, refuses redirects via `session`'s delegate,
    /// bounds total transfer duration with a task-level timeout, and preserves HTTP status on overflow.
    static func cappedLoopbackGET(
        in session: URLSession,
        localPort: Int,
        path: String,
        timeout: Duration = .seconds(5),
        maxBytes: Int = AuthenticatedHomeClient.maxBodyBytes
    ) async throws -> (data: Data?, status: Int, truncated: Bool) {
        guard (1...65535).contains(localPort),
              let url = URL(string: "http://127.0.0.1:\(localPort)\(path)") else { throw URLError(.badURL) }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: Self.timeInterval(for: timeout)
        )
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let outbound = request
        return try await withThrowingTaskGroup(of: (data: Data?, status: Int, truncated: Bool).self) { group in
            group.addTask {
                let reply = try await LoopbackGuard.shared.send(outbound, in: session, maxBytes: maxBytes)
                guard let response = reply.response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                return (reply.isTruncated ? nil : reply.data, response.statusCode, reply.isTruncated)
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw CancellationError()
            }
            return result
        }
    }

    /// Bounded GET that preserves the HTTP status code when the body exceeds `maxBytes`.
    func cappedSourceRequest(
        localPort: Int,
        path: String,
        timeout: Duration = .seconds(5),
        maxBytes: Int = AuthenticatedHomeClient.maxBodyBytes
    ) async throws -> (data: Data?, status: Int, truncated: Bool) {
        let (session, ownsSession) = self.acquireSession(timeout: timeout)
        defer {
            if ownsSession { session.invalidateAndCancel() }
        }
        return try await Self.cappedLoopbackGET(
            in: session, localPort: localPort, path: path, timeout: timeout, maxBytes: maxBytes
        )
    }

    private static func startDeclareSourcesTimeout(
        _ timeout: Duration,
        state: DeclareSourcesTransferState,
        pass: LoopbackGuard.Pass
    ) -> Task<Void, Never> {
        Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            state.cancel(pass: pass, timedOut: true)
            state.finish(.failure(URLError(.timedOut)))
        }
    }

    /// Resume the PUT inside the same ownership lock that admits the other paired uploads.
    @MainActor
    func declareSources(
        localPort: Int,
        body: Data,
        timeout: Duration = .seconds(5),
        admit: (@Sendable () -> Void) -> Bool
    ) async throws -> Int {
        guard (1...65535).contains(localPort),
              let url = URL(string: "http://127.0.0.1:\(localPort)/app/network/api/clients/self/sources") else { throw URLError(.badURL) }
        let (session, ownsSession) = self.acquireSession(timeout: timeout)
        defer {
            if ownsSession { session.invalidateAndCancel() }
        }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: Self.timeInterval(for: timeout)
        )
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let outbound = request
        let pass = try await LoopbackGuard.shared.pass(for: url)
        let transferState = DeclareSourcesTransferState()
        let timeoutTask = Self.startDeclareSourcesTimeout(timeout, state: transferState, pass: pass)
        defer { timeoutTask.cancel() }
        do {
            let status = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    guard transferState.install(continuation) else { return }
                    let isAdmitted = admit {
                        let task = LoopbackGuard.shared.start(outbound, with: pass) { request in
                            session.dataTask(with: request) { _, response, error in
                                if let http = response as? HTTPURLResponse, !LoopbackCapability.isRefused(http) {
                                    transferState.finish(.success(http.statusCode))
                                } else if response is HTTPURLResponse {
                                    transferState.finish(.failure(LoopbackGuard.refusal))
                                } else {
                                    let didTimeout = transferState.didTimeout
                                    transferState.finish(.failure(didTimeout ? URLError(.timedOut) : (error ?? URLError(.badServerResponse))))
                                }
                            }
                        }
                        if let task {
                            transferState.attach(task)
                        } else {
                            let didTimeout = transferState.didTimeout
                            transferState.finish(.failure(didTimeout ? URLError(.timedOut) : pass.refusal))
                        }
                    }
                    if !isAdmitted { transferState.finish(.failure(CancellationError())) }
                }
            } onCancel: {
                timeoutTask.cancel()
                transferState.cancel(pass: pass, timedOut: false)
            }
            pass.end()
            return status
        } catch {
            throw pass.outcome(of: error)
        }
    }

    /// A tiles route: the status code is the caller's to read, and none of them is a revoked pairing.
    func tilesRequest(_ request: URLRequest, timeout: Duration, maxBytes: Int) async throws -> (Data, Int) {
        var request = request
        request.timeoutInterval = Self.timeInterval(for: timeout)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await self.fetchCappedData(for: request, timeout: timeout, maxBytes: maxBytes)
        return (data, response.statusCode)
    }

    func statusResponse(localPort: Int, timeout: Duration = .seconds(5)) async throws -> (Data, Int) {
        let generation = self.pairingGeneration()
        return try await self.statusReads.read(port: localPort, generation: generation) {
            try await self.sourceRequest(localPort: localPort, path: "/api/system/status", timeout: timeout)
        }
    }

    /// Whether the journal's pages ask for a PIN.
    enum DashboardPIN: Equatable {
        case off
        case on
        /// The journal knows no such address, which by itself doesn't say why.
        case notThere
    }

    /// Nil if the journal didn't say, or said something else than it should.
    func fetchDashboardPIN(localPort: Int, timeout: Duration = .seconds(5)) async -> DashboardPIN? {
        struct Lock: Decodable {
            let enabled: Bool
            let revision: String
        }
        guard let (data, code) = try? await self.sourceRequest(localPort: localPort, path: "/api/dashboard-lock", timeout: timeout)
        else { return nil }
        if code == 404 { return .notThere }
        guard code == 200, let lock = try? JSONDecoder().decode(Lock.self, from: data), !lock.revision.isEmpty else { return nil }
        return lock.enabled ? .on : .off
    }

    func fetchStatus(localPort: Int, timeout: Duration = .seconds(5)) async -> String? {
        guard case let .read(version, _) = await self.fetchStatusReport(localPort: localPort, timeout: timeout) else { return nil }
        return version
    }

    func fetchStatusReport(localPort: Int, timeout: Duration = .seconds(5), strictGlow: Bool = false) async -> JournalStatusReport {
        do {
            let (data, code) = try await self.statusResponse(localPort: localPort, timeout: timeout)
            guard code == 200,
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else {
                return .failed
            }
            let version = ((object["version"] as? [String: Any])?["current"] as? String).flatMap(sanitizedJournalVersion)
            if strictGlow {
                guard let list = GlowOwner.capabilities(object) else { return .failed }
                return .read(version: version, capabilities: list)
            }
            var capabilities: [String]?
            if let values = object["capabilities"] as? [Any] {
                let strings = values.compactMap { $0 as? String }
                capabilities = strings.count == values.count ? strings : nil
            }
            return .read(version: version, capabilities: capabilities)
        } catch {
            return .failed
        }
    }

    func fetchObsidianVaults(localPort: Int, timeout: Duration = .seconds(5)) async -> [ObsidianSameNameAdvisory]? {
        guard (1...65535).contains(localPort),
              let url = URL(string: "http://127.0.0.1:\(localPort)/app/devices/ingest/obsidian/vaults") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeInterval(for: timeout))
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue(ObserverServerURL.ingestProtocolVersion, forHTTPHeaderField: ObserverServerURL.protocolVersionHeaderName)
        do {
            let (data, httpResponse) = try await self.fetchCappedData(for: request, timeout: timeout)
            if httpResponse.statusCode == 404 {
                return []
            }
            guard httpResponse.statusCode == 200,
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let vaultsArray = object["vaults"] as? [[String: Any]]
            else {
                return nil
            }
            var advisories: [ObsidianSameNameAdvisory] = []
            for dict in vaultsArray {
                guard let vault = dict["vault"] as? String, !vault.isEmpty,
                      let date = dict["last_synced_at"] as? String, !date.isEmpty,
                      let rawDevice = dict["device"], rawDevice is String || rawDevice is NSNull else { return nil }
                advisories.append(ObsidianSameNameAdvisory(vault: vault, device: rawDevice as? String, lastSyncedAt: date))
            }
            return advisories
        } catch {
            return nil
        }
    }

    func fetchAbout(localPort: Int, timeout: Duration = .seconds(5)) async -> JournalAboutFetchResult {
        guard (1...65535).contains(localPort),
              let url = URL(string: "http://127.0.0.1:\(localPort)/api/system/about") else { return .failed }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeInterval(for: timeout))
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        do {
            let (data, httpResponse) = try await self.fetchCappedData(for: request, timeout: timeout)
            guard httpResponse.statusCode != 404 else { return .notFound }
            guard httpResponse.statusCode == 200 else { return .failed }
            guard let resource = try? JSONDecoder().decode(JournalAboutResource.self, from: data),
                  resource.protocolVersion == 1 else {
                aboutReadLog.error("about read failed")
                return .failed
            }
            let version = AboutBlock.trimLeadingV(resource.version)
            // The wire's empty-version sentinel is fixed; display copy localizes separately.
            let rendered = version.isEmpty ? "journal unknown" : AboutBlock.line(
                name: "journal",
                version: version,
                build: resource.build ?? "",
                os: resource.os,
                osVersion: resource.osVersion,
                arch: resource.arch
            )
            guard rendered == resource.about else { return .failed }
            return .success(JournalAboutFacts(
                version: version,
                os: resource.os,
                osVersion: resource.osVersion,
                arch: resource.arch,
                build: resource.build
            ))
        } catch {
            if !Task.isCancelled {
                aboutReadLog.error("about read failed")
            }
            return .failed
        }
    }

    func fetchClientsSelf(localPort: Int, timeout: Duration = .seconds(5)) async -> ClientsSelfFetchResult {
        guard (1...65535).contains(localPort),
              let url = URL(string: "http://127.0.0.1:\(localPort)/app/network/api/clients/self") else {
            return .malformedOrFailed
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeInterval(for: timeout))
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        do {
            let (data, httpResponse) = try await self.fetchCappedData(for: request, timeout: timeout)
            if httpResponse.statusCode == 200 {
                guard let resource = try? JSONDecoder().decode(ClientsSelfResource.self, from: data) else {
                    return .malformedOrFailed
                }
                return .success(resource)
            } else if httpResponse.statusCode == 404 {
                return .notFound
            } else if httpResponse.statusCode == 409 {
                let revision = (try? JSONDecoder().decode(RevisionContainer.self, from: data))?.revision
                return .conflict(revision)
            } else if httpResponse.statusCode == 501 || httpResponse.statusCode == 400 {
                return .unsupported
            } else {
                return .malformedOrFailed
            }
        } catch {
            return .malformedOrFailed
        }
    }

    func putClientsSelf(localPort: Int, payload: ClientsSelfPutPayload, timeout: Duration = .seconds(5)) async -> ClientsSelfPutResult {
        guard (1...65535).contains(localPort),
              let url = URL(string: "http://127.0.0.1:\(localPort)/app/network/api/clients/self") else {
            return .failed
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeInterval(for: timeout))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        guard let encoded = try? JSONEncoder().encode(payload) else {
            return .failed
        }
        request.httpBody = encoded
        do {
            let (data, httpResponse) = try await self.fetchCappedData(for: request, timeout: timeout)
            if httpResponse.statusCode == 200 || httpResponse.statusCode == 204 {
                guard let resource = try? JSONDecoder().decode(ClientsSelfResource.self, from: data) else {
                    return .failed
                }
                return .success(resource)
            } else if httpResponse.statusCode == 409 {
                return .conflict
            } else if httpResponse.statusCode == 404 {
                return .notFound
            } else {
                return .failed
            }
        } catch {
            return .failed
        }
    }

    func fetchRelayAccess(
        localPort: Int,
        expectedInstanceID: String,
        now: Date = Date(),
        timeout: Duration = .seconds(5)
    ) async -> RelayAccessFetchResult {
        guard (1...65535).contains(localPort),
              let url = URL(string: "http://127.0.0.1:\(localPort)/app/network/api/relay/access") else {
            return .malformedOrFailed
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeInterval(for: timeout))
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        do {
            let (data, httpResponse) = try await self.fetchCappedData(for: request, timeout: timeout)
            if httpResponse.statusCode == 200 {
                do {
                    let status = try RelayAccessValidation.decode(data, expectedInstanceID: expectedInstanceID, now: now)
                    switch status {
                    case .ready(let ready):
                        return .ready(ready)
                    case .notConfigured:
                        return .notConfigured
                    }
                } catch {
                    return .malformedOrFailed
                }
            } else if httpResponse.statusCode == 503 {
                return .unavailable(503)
            } else if httpResponse.statusCode == 404 {
                return .notFound
            } else {
                return .malformedOrFailed
            }
        } catch {
            return .malformedOrFailed
        }
    }

    private struct JournalAboutResource: Decodable {
        let protocolVersion: Int
        let version: String
        let os: String
        let osVersion: String
        let arch: String
        let about: String
        let build: String?

        enum CodingKeys: String, CodingKey {
            case protocolVersion = "protocol_version"
            case version
            case build
            case os
            case osVersion = "os_version"
            case arch
            case about
        }
    }

    private struct RevisionContainer: Decodable {
        let revision: UInt64?
    }
}

nonisolated struct ImportStatusPollPayload: Equatable, Sendable {
    let status: String?
    let savedStartActive: Bool?
    let savedStartState: String?
    let bodyState: String?
    let timestamp: String?
    let importID: String?

    init(
        status: String?,
        savedStartActive: Bool? = nil,
        savedStartState: String? = nil,
        bodyState: String? = nil,
        timestamp: String? = nil,
        importID: String? = nil
    ) {
        self.status = status
        self.savedStartActive = savedStartActive
        self.savedStartState = savedStartState
        self.bodyState = bodyState
        self.timestamp = timestamp
        self.importID = importID
    }
}

nonisolated enum ImportStatusFetchResult: Equatable, Sendable {
    case ok(ImportStatusPollPayload)
    case notFound
    case pairingRefused(Int)
    case transientOrUnexpected(Int?)
}

nonisolated enum ImportReconciliationAction: Equatable, Sendable {
    case confirmed
    case keepReadyToReview
    case expired
    case pairingRefused(Int)
    case unchanged
}

nonisolated enum ImportReconciliationClassifier {
    static func parsePayload(data: Data, expected: String) -> ImportStatusPollPayload? {
        guard let parsed = ImportReply.object(data),
              let timestamp = parsed["timestamp"] as? String,
              timestamp == expected,
              let status = parsed["status"] as? String,
              !status.isEmpty
        else {
            return nil
        }

        let importID: String?
        if let rawImportID = parsed["import_id"], !(rawImportID is NSNull) {
            guard let idString = rawImportID as? String, idString == expected else { return nil }
            importID = idString
        } else {
            importID = nil
        }

        let bodyState: String?
        if let rawBodyState = parsed["body_state"], !(rawBodyState is NSNull) {
            guard let bodyStateString = rawBodyState as? String else { return nil }
            bodyState = bodyStateString
        } else {
            bodyState = nil
        }

        let savedStart: [String: Any]?
        if let rawSavedStart = parsed["saved_start"], !(rawSavedStart is NSNull) {
            guard let dict = rawSavedStart as? [String: Any] else { return nil }
            savedStart = dict
        } else {
            savedStart = nil
        }

        let savedStartActive: Bool?
        if let rawActive = savedStart?["active"], !(rawActive is NSNull) {
            guard let active = ImportReply.boolean(rawActive) else { return nil }
            savedStartActive = active
        } else {
            savedStartActive = nil
        }

        let savedStartState: String?
        if let rawState = savedStart?["state"], !(rawState is NSNull) {
            guard let state = rawState as? String else { return nil }
            savedStartState = state
        } else {
            savedStartState = nil
        }

        return ImportStatusPollPayload(
            status: status,
            savedStartActive: savedStartActive,
            savedStartState: savedStartState,
            bodyState: bodyState,
            timestamp: timestamp,
            importID: importID
        )
    }

    static func classify(_ result: ImportStatusFetchResult) -> ImportReconciliationAction {
        switch result {
        case .ok(let payload):
            if ImportRules.answer(.inspect, http: 200, id: .matching, status: payload.status ?? "",
                                  reason: payload.savedStartActive == true ? "true" : "",
                                  kind: payload.savedStartState ?? "") == .started {
                return .confirmed
            }
            if payload.status == "pending",
               payload.savedStartState == nil
                || payload.savedStartState == "eligible"
                || payload.savedStartState == "unknown"
            {
                return .keepReadyToReview
            }
            return .unchanged
        case .notFound:
            return .expired
        case .pairingRefused(let code):
            return .pairingRefused(code)
        case .transientOrUnexpected:
            return .unchanged
        }
    }
}

nonisolated enum SocialJoinCapabilityStatus: Equatable, Sendable {
    case supported
    case needsUpdate
    case notReady
    case unreachable
}

extension AuthenticatedHomeClient {
    static func classifySocialStatus(statusCode: Int, body: Data) -> SocialJoinCapabilityStatus {
        switch statusCode {
        case 200:
            guard (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] != nil else {
                return .unreachable
            }
            return .supported
        case 404, 501:
            return .needsUpdate
        case 302:
            return .notReady
        default:
            return .unreachable
        }
    }

    func fetchSocialStatus(
        localPort: Int,
        timeout: Duration = .seconds(5)
    ) async -> SocialJoinCapabilityStatus {
        guard (1...65535).contains(localPort),
              let url = URL(string: "http://127.0.0.1:\(localPort)/app/experiences/api/social/status")
        else {
            return .unreachable
        }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: Self.timeInterval(for: timeout)
        )
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, httpResponse) = try await self.fetchCappedData(for: request, timeout: timeout)
            return Self.classifySocialStatus(statusCode: httpResponse.statusCode, body: data)
        } catch {
            return .unreachable
        }
    }

    func fetchSourcesCatalog(
        localPort: Int,
        localeLanguage: String = AppStrings.language,
        timeout: Duration = .seconds(5)
    ) async -> SourcesCatalogFetchResult {
        guard (1...65535).contains(localPort),
              let url = URL(string: "http://127.0.0.1:\(localPort)/app/sources/api/catalog")
        else {
            return .unavailable
        }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: Self.timeInterval(for: timeout)
        )
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.attachJournalLocale(language: localeLanguage)
        do {
            let (data, httpResponse) = try await self.fetchCappedData(
                for: request,
                timeout: timeout,
                maxBytes: Self.maxCatalogBodyBytes
            )
            switch httpResponse.statusCode {
            case 200:
                guard let payload = try? JSONDecoder().decode(SourcesCatalogPayload.self, from: data) else {
                    return .unavailable
                }
                return .loaded(payload)
            case 404:
                return .unsupported
            case 401, 403:
                return .unauthorized
            default:
                return .unavailable
            }
        } catch {
            return .unavailable
        }
    }

    nonisolated static func parseImportStatusResponse(
        statusCode: Int,
        body: Data,
        expectedImportID: String,
        loopbackRefused: Bool = false
    ) -> ImportStatusFetchResult {
        switch statusCode {
        case 200:
            guard let validID = ShareImportID.validated(expectedImportID),
                  let payload = ImportReconciliationClassifier.parsePayload(data: body, expected: validID)
            else {
                return .transientOrUnexpected(200)
            }
            return .ok(payload)
        case 404:
            return .notFound
        case 401, 403:
            if statusCode == 403 && loopbackRefused {
                return .transientOrUnexpected(statusCode)
            }
            return .pairingRefused(statusCode)
        default:
            return .transientOrUnexpected(statusCode)
        }
    }

    func fetchImportStatus(
        localPort: Int,
        importID: String,
        timeout: Duration = .seconds(5)
    ) async -> ImportStatusFetchResult {
        guard (1...65535).contains(localPort),
              let validID = ShareImportID.validated(importID),
              let url = URL(string: "http://127.0.0.1:\(localPort)/app/import/api/\(validID)")
        else {
            return .transientOrUnexpected(nil)
        }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: Self.timeInterval(for: timeout)
        )
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        do {
            let (data, httpResponse) = try await self.fetchCappedData(for: request, timeout: timeout)
            let loopbackRefused = httpResponse.value(forHTTPHeaderField: "X-SPL-Loopback-Refused") != nil
            return Self.parseImportStatusResponse(
                statusCode: httpResponse.statusCode,
                body: data,
                expectedImportID: validID,
                loopbackRefused: loopbackRefused
            )
        } catch {
            return .transientOrUnexpected(nil)
        }
    }
}

/// Tracks an in-flight `declareSources` task so cancellation or timeout cancels only the
/// individual `URLSessionDataTask` without invalidating a shared `URLSession`.
private nonisolated final class DeclareSourcesTransferState: @unchecked Sendable {
    private struct State {
        var task: URLSessionDataTask?
        var continuation: CheckedContinuation<Int, any Error>?
        var cancelled = false
        var timedOut = false
        var finished = false
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func install(_ continuation: CheckedContinuation<Int, any Error>) -> Bool {
        let outcome: (installed: Bool, error: (any Error)?) = self.state.withLockUnchecked { s in
            if s.timedOut { return (false, URLError(.timedOut)) }
            if s.cancelled { return (false, URLError(.cancelled)) }
            s.continuation = continuation
            return (true, nil)
        }
        if let error = outcome.error {
            continuation.resume(throwing: error)
        }
        return outcome.installed
    }

    func attach(_ task: URLSessionDataTask) {
        let shouldCancel = self.state.withLockUnchecked { s -> Bool in
            guard !s.finished else { return false }
            s.task = task
            return s.cancelled || s.timedOut
        }
        if shouldCancel { task.cancel() }
    }

    var didTimeout: Bool {
        self.state.withLockUnchecked { $0.timedOut }
    }

    func cancel(pass: LoopbackGuard.Pass, timedOut: Bool) {
        let action: (shouldCancel: Bool, task: URLSessionDataTask?) = self.state.withLockUnchecked { s in
            if timedOut { s.timedOut = true } else { s.cancelled = true }
            guard !s.finished else { return (false, nil) }
            return (true, s.task)
        }
        guard action.shouldCancel else { return }
        pass.cancel()
        action.task?.cancel()
    }

    func finish(_ result: Result<Int, any Error>) {
        let continuation = self.state.withLockUnchecked { s -> CheckedContinuation<Int, any Error>? in
            s.finished = true
            let current = s.continuation
            s.continuation = nil
            s.task = nil
            return current
        }
        continuation?.resume(with: result)
    }
}

/// Only concurrent readers on the same pairing and port share a response.
private actor InFlightStatusReads {
    private struct Key: Hashable { let port: Int; let generation: UInt64 }
    private var reads: [Key: Task<(Data, Int), Error>] = [:]

    func read(port: Int, generation: UInt64, fetch: @escaping @Sendable () async throws -> (Data, Int)) async throws -> (Data, Int) {
        let key = Key(port: port, generation: generation)
        if let flight = reads[key] { return try await flight.value }
        let flight = Task { try await fetch() }
        reads[key] = flight
        defer { reads[key] = nil }
        return try await flight.value
    }
}
