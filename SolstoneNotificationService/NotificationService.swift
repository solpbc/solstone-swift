// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import Foundation
import UserNotifications
import os

nonisolated private let log = Logger(subsystem: "app.solstone.swift", category: "notification-service")

nonisolated final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private struct State {
        var contentHandler: ((UNNotificationContent) -> Void)?
        var request: UNNotificationRequest?
    }

    private let lock = NSLock()
    private var state = State()

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        self.lock.withLock {
            self.state.contentHandler = contentHandler
            self.state.request = request
        }

        let store = PushKeyStore.production()
        do {
            let mutated = try PushEnvelope.mutateContent(
                request: request,
                keyStore: store,
                locale: Locale.current,
                bundle: Bundle(for: NotificationService.self)
            )
            self.finish(with: mutated)
        } catch let error as PushEnvelopeError {
            log.error("notification unseal failed: \(error.reasonCode, privacy: .public)")
            self.finishFallback()
        } catch {
            log.error("notification unseal failed: unexpected")
            self.finishFallback()
        }
    }

    override func serviceExtensionTimeWillExpire() {
        self.finishFallback()
    }

    private func finish(with content: UNNotificationContent) {
        guard let pending = self.takePending() else { return }
        pending.handler(content)
    }

    private func finishFallback() {
        guard let pending = self.takePending() else { return }
        if let request = pending.request {
            pending.handler(PushEnvelope.fallbackContent(preserving: request))
        } else {
            pending.handler(PushEnvelope.fallbackContent())
        }
    }

    private func takePending() -> (handler: (UNNotificationContent) -> Void, request: UNNotificationRequest?)? {
        self.lock.withLock {
            guard let handler = self.state.contentHandler else { return nil }
            let request = self.state.request
            self.state.contentHandler = nil
            self.state.request = nil
            return (handler, request)
        }
    }
}
