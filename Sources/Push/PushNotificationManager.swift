// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import Observation
import UIKit
import UserNotifications
import os

private let log = Logger(subsystem: "app.solstone.swift", category: "push")

nonisolated struct PushRegistrationOwner: Equatable, Sendable {
    let pairingGeneration: UInt64
    let ownerID: UUID
    let credentialCID: String
}

@MainActor
@Observable
final class PushNotificationManager {
    enum PermissionState: Equatable {
        case notDetermined
        case authorized
        case denied
        case provisional
    }

    nonisolated enum RegistrationState: Equatable, Sendable {
        case idle
        case registering
        case registered(token: String)
        case failed(reason: String)
    }

    private enum DefaultsKey {
        static let pendingRegistrationToken = "push.pendingRegistrationToken"
        static let lastRegisteredToken = "push.lastRegisteredToken"
        static let registeredEnvironment = "push.registeredEnvironment"
        static let ownerEnabled = "push.ownerEnabled"
        static let pendingUnregisterToken = "push.pendingUnregisterToken"
    }

    private(set) var permissionState: PermissionState = .notDetermined
    private(set) var registrationState: RegistrationState = .idle
    private(set) var deviceToken: String?

    // A backup can supply both deviceToken and a successful registration.
    // Only a token delivered by the system here identifies this device.
    private var systemToken: String?
    private var readPermission = false
    private var requestingPermission = false

    var localRegistrationState: RegistrationState {
        if self.requestingPermission { return .registering }
        if self.readPermission && self.permissionState == .notDetermined {
            return .failed(reason: "permission_not_requested")
        }
        let state = self.registrationState
        if let systemToken, self.defaults.string(forKey: DefaultsKey.lastRegisteredToken) == systemToken,
           self.defaults.string(forKey: DefaultsKey.registeredEnvironment) == self.environmentName {
            return .registered(token: systemToken)
        }
        if case .registered = state { return .idle }
        return state
    }

    /// The owner's own turn-on, per device. Off until they turn it on; nothing registers while off.
    private(set) var ownerEnabled = false
    /// Foreground scene activity gate for live notice polling. Cold background launches start false.
    private(set) var isForegroundActive = false
    @ObservationIgnored private var suppressNoticeLiveSync = false
    var activeLocalPort: Int? {
        didSet {
            if oldValue != self.activeLocalPort { self.registrationGeneration &+= 1 }
            self.syncNoticeLive()
        }
    }

    @ObservationIgnored private let journalSendAllowed: @Sendable () -> Bool
    @ObservationIgnored private let registrationOwner: (@Sendable () -> PushRegistrationOwner?)?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored let session: URLSession
    @ObservationIgnored private let keyStore: PushKeyStore
    @ObservationIgnored private let retryDelays: [UInt64]
    @ObservationIgnored private let sleep: @Sendable (UInt64) async -> Void
    @ObservationIgnored private let bundleIdentifierOverride: String?
    @ObservationIgnored private let environmentOverride: String?
    @ObservationIgnored private let register: @MainActor @Sendable () -> Void
    @ObservationIgnored private let isSimulator: Bool
    @ObservationIgnored private let profileBytes: @Sendable () -> Data?
    @ObservationIgnored private var tokenContinuations: [UUID: AsyncStream<String>.Continuation] = [:]
    @ObservationIgnored private var registrationGeneration: UInt64 = 0
    @ObservationIgnored private let noticeLive: (any NoticeLiveTunneling)?

    init(
        journalSendAllowed: @escaping @Sendable () -> Bool,
        registrationOwner: (@Sendable () -> PushRegistrationOwner?)? = nil,
        defaults: UserDefaults = .standard,
        session: URLSession = AuthenticatedHomeClient.sharedEphemeralLoopbackSession,
        keyStore: PushKeyStore = .production(),
        retryDelays: [UInt64] = [
            2_000_000_000,
            4_000_000_000,
            8_000_000_000,
        ],
        sleep: @escaping @Sendable (UInt64) async -> Void = { delay in
            try? await Task.sleep(nanoseconds: delay)
        },
        bundleIdentifierOverride: String? = nil,
        environmentOverride: String? = nil,
        register: @escaping @MainActor @Sendable () -> Void = { UIApplication.shared.registerForRemoteNotifications() },
        isSimulator: Bool = {
#if targetEnvironment(simulator)
            true
#else
            false
#endif
        }(),
        profileBytes: @escaping @Sendable () -> Data? = {
            guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") else { return nil }
            return try? Data(contentsOf: url)
        },
        noticeLive: (any NoticeLiveTunneling)? = nil
    ) {
        self.journalSendAllowed = journalSendAllowed
        self.registrationOwner = registrationOwner
        self.defaults = defaults
        self.session = session
        self.keyStore = keyStore
        self.retryDelays = retryDelays
        self.sleep = sleep
        self.bundleIdentifierOverride = bundleIdentifierOverride
        self.environmentOverride = environmentOverride
        self.register = register
        self.isSimulator = isSimulator
        self.profileBytes = profileBytes
        self.noticeLive = noticeLive
        self.restorePersistedState()
        self.syncNoticeLive()
    }

    func refreshPermissionState() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        self.readPermission = true
        self.permissionState = switch settings.authorizationStatus {
        case .authorized, .ephemeral:
            .authorized
        case .provisional:
            .provisional
        case .denied:
            .denied
        case .notDetermined:
            .notDetermined
        @unknown default:
            .notDetermined
        }
        self.syncNoticeLive()
    }

    func reregisterIfAuthorized() {
        guard self.ownerEnabled else { return }
        switch self.permissionState {
        case .authorized, .provisional:
            self.register()
        case .denied, .notDetermined:
            break
        }
    }

    func turnOn() async {
        self.setOwnerEnabled(true)
        self.defaults.removeObject(forKey: DefaultsKey.pendingUnregisterToken)
        log.info("push turned on by owner")
        switch self.permissionState {
        case .notDetermined:
            await self.requestAuthorization()
        case .authorized, .provisional:
            self.register()
        case .denied:
            break
        }
    }

    func setForegroundActive(_ active: Bool) {
        guard self.isForegroundActive != active else { return }
        self.isForegroundActive = active
        self.syncNoticeLive()
    }

    /// The paired journal is gone: forgotten, or replaced by a different one. The owner's turn-on
    /// belonged to that journal, so it ends here, and the next journal starts off until the owner
    /// turns it on there. No journal call: forgetting a device removes its push rows journal-side.
    func forgetJournal() {
        self.suppressNoticeLiveSync = true
        self.setOwnerEnabled(false)
        self.activeLocalPort = nil
        self.suppressNoticeLiveSync = false
        for key in [
            DefaultsKey.pendingRegistrationToken,
            DefaultsKey.lastRegisteredToken,
            DefaultsKey.registeredEnvironment,
            DefaultsKey.pendingUnregisterToken,
        ] {
            self.defaults.removeObject(forKey: key)
        }
        self.registrationState = .idle
        self.noticeLive?.forgetJournal()
        log.info("push reset: the paired journal changed")
    }

    func turnOff() async {
        self.setOwnerEnabled(false)
        self.defaults.removeObject(forKey: DefaultsKey.pendingRegistrationToken)
        let held = self.defaults.string(forKey: DefaultsKey.lastRegisteredToken) ?? self.deviceToken
        if let held, !held.isEmpty {
            self.defaults.set(held, forKey: DefaultsKey.pendingUnregisterToken)
        }
        self.registrationState = .idle
        log.info("push turned off by owner")
        if let localPort = self.activeLocalPort {
            await self.unregisterPending(localPort: localPort)
        }
    }

    func requestAuthorization() async {
        self.requestingPermission = true
        defer { self.requestingPermission = false }
#if DEBUG
        if let granted = self.integrationTestAuthorizationDecision {
            self.permissionState = granted ? .authorized : .denied
            if granted {
                if self.activeLocalPort == nil,
                   let localPort = Self.integrationTestPairingPort
                {
                    self.activeLocalPort = localPort
                }
                log.info("push authorization granted (integration)")
                await self.submitToken(Self.integrationTestToken())
            } else {
                log.info("push authorization denied (integration)")
            }
            return
        }
#endif
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(
                options: [.alert, .sound, .badge]
            )
            await self.refreshPermissionState()
            if granted {
                self.register()
                log.info("push authorization granted")
            } else {
                log.info("push authorization denied")
            }
        } catch {
            let detail = error.localizedDescription
            self.registrationState = .failed(reason: detail)
            log.error("push authorization failed: \(detail, privacy: .public)")
        }
    }

    func submitToken(_ token: Data) async {
        let hexToken = Self.hexEncode(token)
        self.deviceToken = hexToken
        if !hexToken.isEmpty {
            self.systemToken = hexToken
            self.yieldDeviceToken(hexToken)
        }

        guard self.ownerEnabled else {
            log.debug("push token received; not registering, owner has not turned push on")
            return
        }

        guard !hexToken.isEmpty else {
            self.registrationState = .failed(reason: "empty device token")
            log.error("push registration failed: empty device token")
            return
        }

        guard let localPort = self.activeLocalPort else {
            self.defaults.set(hexToken, forKey: DefaultsKey.pendingRegistrationToken)
            self.registrationState = .idle
            log.debug("push registration deferred: awaiting tunnel connection")
            return
        }

        await self.register(token: hexToken, localPort: localPort)
    }

    func handleTunnelConnected(localPort: Int) async {
        if self.activeLocalPort == localPort { self.registrationGeneration &+= 1 }
        self.activeLocalPort = localPort

        guard self.ownerEnabled else {
            // An install that registered before the owner turn-on existed is removed from the journal here, once.
            if self.defaults.string(forKey: DefaultsKey.pendingUnregisterToken) == nil,
               let lastToken = self.defaults.string(forKey: DefaultsKey.lastRegisteredToken),
               !lastToken.isEmpty
            {
                self.defaults.set(lastToken, forKey: DefaultsKey.pendingUnregisterToken)
            }
            await self.unregisterPending(localPort: localPort)
            return
        }

        if let pendingToken = self.defaults.string(forKey: DefaultsKey.pendingRegistrationToken),
           !pendingToken.isEmpty
        {
            await self.register(token: pendingToken, localPort: localPort)
        } else if let token = self.deviceToken, !token.isEmpty {
            await self.register(token: token, localPort: localPort)
        } else if let lastToken = self.defaults.string(forKey: DefaultsKey.lastRegisteredToken),
                  !lastToken.isEmpty
        {
            await self.register(token: lastToken, localPort: localPort)
        }
    }

    func kickAfterConfirmation() async {
        guard let localPort = self.activeLocalPort else { return }
        guard self.journalSendAllowed() else { return }

        if self.ownerEnabled {
            if let pendingToken = self.defaults.string(forKey: DefaultsKey.pendingRegistrationToken),
               !pendingToken.isEmpty
            {
                await self.register(token: pendingToken, localPort: localPort)
            } else if let token = self.deviceToken, !token.isEmpty {
                await self.register(token: token, localPort: localPort)
            } else if let lastToken = self.defaults.string(forKey: DefaultsKey.lastRegisteredToken),
                      !lastToken.isEmpty
            {
                await self.register(token: lastToken, localPort: localPort)
            }
        } else if let unregisterToken = self.defaults.string(forKey: DefaultsKey.pendingUnregisterToken),
                  !unregisterToken.isEmpty
        {
            await self.unregisterPending(localPort: localPort)
        }
        self.syncNoticeLive()
    }

    func credentialDidRotate() {
        self.registrationGeneration &+= 1
        let token = self.deviceToken
            ?? self.defaults.string(forKey: DefaultsKey.pendingRegistrationToken)
            ?? self.defaults.string(forKey: DefaultsKey.lastRegisteredToken)
        self.defaults.removeObject(forKey: DefaultsKey.pendingRegistrationToken)
        self.defaults.removeObject(forKey: DefaultsKey.lastRegisteredToken)
        self.defaults.removeObject(forKey: DefaultsKey.registeredEnvironment)
        self.defaults.removeObject(forKey: DefaultsKey.pendingUnregisterToken)
        if let token, !token.isEmpty {
            self.defaults.set(token, forKey: DefaultsKey.pendingRegistrationToken)
            self.deviceToken = token
        }
        self.activeLocalPort = nil
        self.registrationState = .idle
    }

    func sendTestNotification() async -> Bool {
        await self.postTestNotification(
            path: "/api/notifications/test",
            body: Data(#"{"delivery":"paired"}"#.utf8),
            contentType: "application/json",
            label: "paired test"
        ) { statusCode, data in
            statusCode == 200 && Self.pairedTestWasRequested(data)
        }
    }

    /// Legacy all-device push test for journals confirmed to lack `/api/notifications` (HTTP 404/501).
    /// Never called as a fallback after `/api/notifications/test` fails.
    func sendLegacyBroadcastTestNotification() async -> Bool {
        await self.postTestNotification(
            path: "/api/push/test",
            body: nil,
            contentType: nil,
            label: "legacy push test"
        ) { statusCode, data in
            guard 200..<300 ~= statusCode else { return false }
            // The journal answers 200 once any device is registered, listing an outcome per
            // device. Only this device's own "sent" means the owner should expect it here.
            let ownToken = self.defaults.string(forKey: DefaultsKey.lastRegisteredToken) ?? self.deviceToken
            return Self.testWasSentToThisDevice(data, token: ownToken)
        }
    }

    private func postTestNotification(
        path: String,
        body: Data?,
        contentType: String?,
        label: String,
        accept: (Int, Data) -> Bool
    ) async -> Bool {
        guard self.journalSendAllowed() else {
            log.error("\(label, privacy: .public) failed: journal send not allowed")
            return false
        }

        guard let localPort = self.activeLocalPort,
              let url = PushServerURL.url(path: path, localPort: localPort)
        else {
            log.error("\(label, privacy: .public) failed: missing active local port")
            return false
        }
        let generation = self.registrationGeneration
        let owner = self.registrationOwner?()
        guard self.registrationOwner == nil || owner != nil,
              self.registrationIsCurrent(generation, owner: owner, port: localPort) else { return false }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        request.httpBody = body

        do {
            let reply = try await LoopbackGuard.shared.send(request, in: self.session)
            let (data, response) = (reply.data, reply.response)
            guard self.registrationIsCurrent(generation, owner: owner, port: localPort) else { return false }
            guard let http = response as? HTTPURLResponse else {
                log.error("\(label, privacy: .public) failed: invalid response")
                return false
            }
            guard accept(http.statusCode, data) else {
                log.error("\(label, privacy: .public) failed: HTTP \(http.statusCode)")
                return false
            }
            log.info("\(label, privacy: .public) answered on port \(localPort)")
            return true
        } catch {
            log.error("\(label, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Success is only the paired-test response. The old all-device body is not success.
    nonisolated static func pairedTestWasRequested(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["v"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(),
              Int(exactly: version) == 1,
              let requested = object["requested"] as? NSNumber,
              CFGetTypeID(requested) == CFBooleanGetTypeID(),
              requested.boolValue,
              let id = object["id"] as? String
        else { return false }
        return NoticeRecovery.isNoticeID(id)
    }

    nonisolated private struct TestResponse: Decodable {
        struct Item: Decodable {
            let platform: String
            let target: String
            let outcome: String
        }

        let items: [Item]
    }

    /// The journal masks each token to its last four characters (`...abcd`).
    nonisolated static func testWasSentToThisDevice(_ data: Data, token: String?) -> Bool {
        guard let token, token.count >= 4,
              let response = try? JSONDecoder().decode(TestResponse.self, from: data)
        else { return false }
        let target = "..." + token.suffix(4)
        return response.items.contains { $0.platform == "ios" && $0.target == target && $0.outcome == "sent" }
    }

    func handleRemoteRegistrationFailure(_ error: any Error) {
        let detail = error.localizedDescription
        self.registrationState = .failed(reason: detail)
        log.error("remote registration failed: \(detail, privacy: .public)")
    }

    func deviceTokenStream() -> AsyncStream<String> {
        AsyncStream { continuation in
            let id = UUID()
            self.tokenContinuations[id] = continuation
            if let deviceToken = self.deviceToken, !deviceToken.isEmpty {
                continuation.yield(deviceToken)
            }
            continuation.onTermination = { @Sendable _ in
                Task { @MainActor [weak self] in
                    self?.tokenContinuations.removeValue(forKey: id)
                }
            }
        }
    }

    nonisolated static func apsEnvironment(fromProfile profile: Data) -> String? {
        let openTag = Data("<plist".utf8)
        let closeTag = Data("</plist>".utf8)
        guard let start = profile.range(of: openTag)?.lowerBound else { return nil }
        guard let closeRange = profile.range(of: closeTag, in: start..<profile.endIndex) else { return nil }

        let plistData = Data(profile[start..<closeRange.upperBound])
        let entitlementsKey = "entitlements".capitalized
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil),
               let dict = plist as? [String: Any],
               let entitlements = dict[entitlementsKey] as? [String: Any],
               let environment = entitlements["aps-environment"] as? String,
               !environment.isEmpty
        else {
            return nil
        }
        return environment
    }

#if DEBUG
    func setPermissionStateForTesting(_ permissionState: PermissionState) {
        self.readPermission = true
        self.permissionState = permissionState
        self.syncNoticeLive()
    }

    func setOwnerEnabledForTesting(_ enabled: Bool) {
        self.setOwnerEnabled(enabled)
    }
#endif
}

private extension PushNotificationManager {
    var bundleIdentifier: String {
        self.bundleIdentifierOverride
            ?? Bundle.main.bundleIdentifier
            ?? "app.solstone.swift"
    }

    var environmentName: String {
        if let environmentOverride = self.environmentOverride {
            return environmentOverride
        }
        if self.isSimulator {
            return "development"
        }
        if let profile = self.profileBytes(),
           let environment = Self.apsEnvironment(fromProfile: profile)
        {
            return environment
        }
        return "production"
    }

    func setOwnerEnabled(_ enabled: Bool) {
        if self.ownerEnabled != enabled { self.registrationGeneration &+= 1 }
        self.ownerEnabled = enabled
        self.defaults.set(enabled, forKey: DefaultsKey.ownerEnabled)
        if !enabled { self.registrationState = .idle }
        self.syncNoticeLive()
    }

    func syncNoticeLive() {
        guard !self.suppressNoticeLiveSync, let noticeLive = self.noticeLive else { return }
        let authorization: NoticeLiveAuthorization = switch self.permissionState {
        case .notDetermined: .notDetermined
        case .authorized: .authorized
        case .denied: .denied
        case .provisional: .provisional
        }
        let pairingScope = self.registrationOwner?().map {
            NoticeLiveID.pairingScope(ownerID: $0.ownerID, credentialCID: $0.credentialCID)
        } ?? ""
        noticeLive.noteTunnel(
            port: self.activeLocalPort,
            pairingScope: pairingScope,
            consent: NoticeLiveConsent(ownerEnabled: self.ownerEnabled, authorization: authorization),
            foregroundActive: self.isForegroundActive
        )
    }

    func registrationIsCurrent(
        _ generation: UInt64,
        owner: PushRegistrationOwner?,
        port: Int
    ) -> Bool {
        generation == self.registrationGeneration
            && self.registrationOwnerIsCurrent(owner, port: port)
    }

    func registrationOwnerIsCurrent(_ owner: PushRegistrationOwner?, port: Int) -> Bool {
        self.activeLocalPort == port
            && self.journalSendAllowed()
            && (self.registrationOwner == nil || self.registrationOwner?() == owner)
    }

    func abandonStaleRegistration(_ generation: UInt64) {
        if generation == self.registrationGeneration { self.registrationState = .idle }
    }

    func restorePersistedState() {
        self.ownerEnabled = self.defaults.bool(forKey: DefaultsKey.ownerEnabled)
        guard self.ownerEnabled else {
            self.registrationState = .idle
            return
        }

        if let pendingToken = self.defaults.string(forKey: DefaultsKey.pendingRegistrationToken),
           !pendingToken.isEmpty
        {
            self.deviceToken = pendingToken
            self.registrationState = .idle
            return
        }

        if let lastToken = self.defaults.string(forKey: DefaultsKey.lastRegisteredToken),
           !lastToken.isEmpty
        {
            let registeredEnvironment = self.defaults.string(forKey: DefaultsKey.registeredEnvironment)
            if registeredEnvironment == self.environmentName {
                self.deviceToken = lastToken
                self.registrationState = .registered(token: lastToken)
            }
        }
    }

    func register(token: String, localPort: Int) async {
        guard self.journalSendAllowed() else {
            self.defaults.set(token, forKey: DefaultsKey.pendingRegistrationToken)
            self.registrationState = .idle
            log.debug("push registration deferred: journal send not allowed")
            return
        }

        if self.activeLocalPort == nil { self.activeLocalPort = localPort }
        let generation = self.registrationGeneration
        let owner = self.registrationOwner?()
        guard self.registrationOwner == nil || owner != nil else {
            self.defaults.set(token, forKey: DefaultsKey.pendingRegistrationToken)
            self.registrationState = .idle
            return
        }

        let pushKey: Data
        do {
            pushKey = try self.keyStore.loadOrCreate()
        } catch PushKeyStoreError.badPrefix {
            self.defaults.set(token, forKey: DefaultsKey.pendingRegistrationToken)
            self.registrationState = .failed(reason: "no_key")
            log.error("push registration failed: bad prefix (no_key)")
            return
        } catch PushKeyStoreError.interactionNotAllowed {
            self.defaults.set(token, forKey: DefaultsKey.pendingRegistrationToken)
            self.registrationState = .failed(reason: "key_unavailable")
            log.error("push registration failed: keychain locked (key_unavailable)")
            return
        } catch {
            self.defaults.set(token, forKey: DefaultsKey.pendingRegistrationToken)
            self.registrationState = .failed(reason: "push_key_failed")
            log.error("push registration failed: push key error (\(error.localizedDescription, privacy: .public))")
            return
        }

        guard let url = PushServerURL.url(path: "/api/push/register", localPort: localPort) else {
            self.defaults.set(token, forKey: DefaultsKey.pendingRegistrationToken)
            self.registrationState = .failed(reason: "invalid registration url")
            log.error("push registration failed: invalid URL")
            return
        }

        var lastFailure = "push registration failed"
        for (index, delay) in self.retryDelays.enumerated() {
            guard self.registrationIsCurrent(generation, owner: owner, port: localPort), self.ownerEnabled else {
                self.abandonStaleRegistration(generation)
                return
            }
            self.registrationState = .registering

            do {
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("1", forHTTPHeaderField: "X-Solstone-Push-Presentation")
                request.httpBody = self.registrationBody(token: token, pushKey: pushKey)

                let response = try await LoopbackGuard.shared.send(request, in: self.session).response
                guard self.registrationOwnerIsCurrent(owner, port: localPort) else {
                    self.abandonStaleRegistration(generation)
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    lastFailure = "invalid response"
                    throw PushRegistrationError.invalidResponse
                }

                guard 200..<300 ~= http.statusCode else {
                    lastFailure = "HTTP \(http.statusCode)"
                    throw PushRegistrationError.http(http.statusCode)
                }

                guard self.ownerEnabled else {
                    // Turned off while this registration was in flight: the journal now holds the row, so remove it.
                    self.defaults.set(token, forKey: DefaultsKey.pendingUnregisterToken)
                    self.registrationState = .idle
                    await self.unregisterPending(localPort: localPort)
                    return
                }
                guard self.registrationIsCurrent(generation, owner: owner, port: localPort) else {
                    self.abandonStaleRegistration(generation)
                    return
                }
                self.defaults.removeObject(forKey: DefaultsKey.pendingRegistrationToken)
                self.defaults.set(token, forKey: DefaultsKey.lastRegisteredToken)
                self.defaults.set(self.environmentName, forKey: DefaultsKey.registeredEnvironment)
                self.deviceToken = token
                self.registrationState = .registered(token: token)
                log.info("push registered on port \(localPort)")
                return
            } catch {
                if index == self.retryDelays.count - 1 {
                    break
                }
                log.debug("push registration retry \(index + 1) on port \(localPort)")
                await self.sleep(delay)
                guard self.registrationIsCurrent(generation, owner: owner, port: localPort) else {
                    self.abandonStaleRegistration(generation)
                    return
                }
            }
        }

        guard self.registrationIsCurrent(generation, owner: owner, port: localPort), self.ownerEnabled else {
            self.abandonStaleRegistration(generation)
            return
        }
        self.defaults.set(token, forKey: DefaultsKey.pendingRegistrationToken)
        self.registrationState = .failed(reason: lastFailure)
        log.error("push registration failed on port \(localPort): \(lastFailure, privacy: .public)")
    }

    func unregisterPending(localPort: Int) async {
        guard self.journalSendAllowed() else { return }

        guard let token = self.defaults.string(forKey: DefaultsKey.pendingUnregisterToken),
              !token.isEmpty,
              let url = PushServerURL.url(path: "/api/push/register", localPort: localPort)
        else {
            return
        }

        let generation = self.registrationGeneration
        let owner = self.registrationOwner?()
        guard self.registrationOwner == nil || owner != nil,
              !self.ownerEnabled,
              self.registrationIsCurrent(generation, owner: owner, port: localPort) else { return }

        for (index, delay) in self.retryDelays.enumerated() {
            guard !self.ownerEnabled,
                  self.registrationIsCurrent(generation, owner: owner, port: localPort) else { return }
            do {
                var request = URLRequest(url: url)
                request.httpMethod = "DELETE"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try? JSONSerialization.data(withJSONObject: [
                    "platform": "ios",
                    "device_token": token,
                ])

                let response = try await LoopbackGuard.shared.send(request, in: self.session).response
                guard !self.ownerEnabled,
                      self.registrationIsCurrent(generation, owner: owner, port: localPort) else { return }
                guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
                    throw PushRegistrationError.invalidResponse
                }
                guard !self.ownerEnabled else { return }
                self.defaults.removeObject(forKey: DefaultsKey.pendingUnregisterToken)
                if self.defaults.string(forKey: DefaultsKey.lastRegisteredToken) == token {
                    self.defaults.removeObject(forKey: DefaultsKey.lastRegisteredToken)
                    self.defaults.removeObject(forKey: DefaultsKey.registeredEnvironment)
                }
                log.info("push unregistered on port \(localPort)")
                return
            } catch {
                if index == self.retryDelays.count - 1 {
                    break
                }
                await self.sleep(delay)
                guard !self.ownerEnabled,
                      self.registrationIsCurrent(generation, owner: owner, port: localPort) else { return }
            }
        }
        log.error("push unregister failed on port \(localPort); will retry on the next connection")
    }

    func registrationBody(token: String, pushKey: Data) -> Data? {
        let payload: [String: String] = [
            "device_token": token,
            "bundle_id": self.bundleIdentifier,
            "environment": self.environmentName,
            "platform": "ios",
            "push_key": pushKey.base64URLEncodedString(),
        ]
        return try? JSONSerialization.data(withJSONObject: payload)
    }

    var integrationTestAuthorizationDecision: Bool? {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--integration-test-onboarding-grant-notifications") {
            return true
        }
        if arguments.contains("--integration-test-onboarding-deny-notifications") {
            return false
        }
        return nil
    }

    static var integrationTestPairingPort: Int? {
        Int(ProcessInfo.processInfo.environment["MOCK_PAIRING_PORT"] ?? "")
    }

    static func integrationTestToken() -> Data {
        Data("integration-push-token".utf8)
    }

    static func hexEncode(_ token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }

    func yieldDeviceToken(_ token: String) {
        for continuation in self.tokenContinuations.values {
            continuation.yield(token)
        }
    }
}

private enum PushRegistrationError: Error {
    case invalidResponse
    case http(Int)
}
