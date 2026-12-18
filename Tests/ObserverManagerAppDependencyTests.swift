// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import AppIntents
import XCTest

@MainActor
final class ObserverManagerAppDependencyTests: XCTestCase {
    func testAppDependencyResolvesTheSingleRegisteredObserverManager() async throws {
        let registeredIdentifier = try XCTUnwrap(ObserverManagerDependencyRegistrationWitness.registeredIdentifier)
        XCTAssertEqual(ObserverManagerDependencyRegistrationWitness.registrationCount, 1)

        try await ObserverManagerDependencyResolutionIntent()(donate: false)

        XCTAssertEqual(ObserverManagerDependencyRegistrationWitness.resolvedIdentifier, registeredIdentifier)
    }

    func testAppDependencyResolvesTheRegisteredObserverSessionController() async throws {
        let registeredIdentifier = try XCTUnwrap(ObserverManagerDependencyRegistrationWitness.registeredIdentifier)

        try await ObserverSessionControllingDependencyResolutionIntent()(donate: false)

        XCTAssertEqual(ObserverManagerDependencyRegistrationWitness.resolvedIdentifier, registeredIdentifier)
    }

    func testToggleObserverCaptureIntentDeclaresDynamicForegroundSupport() {
        XCTAssertEqual(ToggleObserverCaptureIntent.supportedModes, [.background, .foreground(.dynamic)])
        XCTAssertEqual(ObserverCaptureIntent.supportedModes, [.background, .foreground(.dynamic)])
        XCTAssertEqual(StartAudioIntent.supportedModes, [.background, .foreground(.dynamic)])
        XCTAssertEqual(StopAudioIntent.supportedModes, [.background])
        XCTAssertEqual(OpenGlowIntent.supportedModes, [.foreground(.immediate)])
        XCTAssertEqual(OpenGlowKeyboardIntent.supportedModes, [.foreground(.immediate)])
        // Verify OpenJournalIntent is compiled into the main app target (not widget-only).
        _ = OpenJournalIntent()
    }

    func testAppDependencyResolvesTheSingleRegisteredGlowShortcutOpener() async throws {
        let registeredIdentifier = try XCTUnwrap(GlowShortcutDependencyRegistrationWitness.registeredIdentifier)
        XCTAssertEqual(GlowShortcutDependencyRegistrationWitness.registrationCount, 1)

        try await GlowShortcutOpeningDependencyResolutionIntent()(donate: false)

        XCTAssertEqual(GlowShortcutDependencyRegistrationWitness.resolvedIdentifier, registeredIdentifier)
    }
}

private struct ObserverManagerDependencyResolutionIntent: AppIntent {
    static var title: LocalizedStringResource { "observer manager dependency resolution" }

    @Dependency private var observerManager: ObserverManager

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let observerManager = self.observerManager
        await MainActor.run {
            ObserverManagerDependencyRegistrationWitness.recordResolution(of: observerManager)
        }
        return .result(value: "resolved")
    }
}

private struct ObserverSessionControllingDependencyResolutionIntent: AppIntent {
    static var title: LocalizedStringResource { "observer session controller dependency resolution" }

    @Dependency private var observerManager: any ObserverSessionControlling

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let observerManager = self.observerManager
        guard let concreteObserverManager = observerManager as? ObserverManager else {
            return .result(value: "wrong dependency")
        }
        await MainActor.run {
            ObserverManagerDependencyRegistrationWitness.recordResolution(of: concreteObserverManager)
        }
        return .result(value: "resolved")
    }
}

private struct GlowShortcutOpeningDependencyResolutionIntent: AppIntent {
    static var title: LocalizedStringResource { "glow shortcut opener dependency resolution" }

    @Dependency private var glowOpener: any GlowShortcutOpening

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let opener = self.glowOpener
        await MainActor.run {
            GlowShortcutDependencyRegistrationWitness.recordResolution(of: opener)
        }
        return .result(value: "resolved")
    }
}
