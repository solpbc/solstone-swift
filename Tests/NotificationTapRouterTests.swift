// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import UserNotifications
import XCTest

nonisolated final class NotificationTapRouterTests: XCTestCase {
    @MainActor
    func testUnknownCategoryRoutesToToday() {
        let route = NotificationTapRouter.route(
            from: .init(
                categoryIdentifier: "SOLSTONE_UNKNOWN",
                userInfo: ["data": ["action": "open_briefing"]]
            )
        )

        XCTAssertEqual(route, .today)
        XCTAssertEqual(route.logLabel, "today")
    }

    @MainActor
    func testSourcesCategoryRoutesToSources() {
        let route = NotificationTapRouter.route(
            categoryId: NotificationTapRouter.sourcesCategoryIdentifier,
            userInfo: [:]
        )

        XCTAssertEqual(route, .sources)
        XCTAssertEqual(route.logLabel, "sources")
        XCTAssertNotEqual(route.logLabel, "today")
    }

    @MainActor
    func testObserverActivityRearmCategoryRoutesToObserverActivityRearm() {
        let content = ObserverLiveActivityWarningNotification.request(for: "current").content
        let route = NotificationTapRouter.route(categoryId: content.categoryIdentifier, userInfo: content.userInfo)
        XCTAssertEqual(route, .observerActivityRearm(cardID: "current"))
        for payload: [AnyHashable: Any] in [[:], ["observerActivityID": ""], ["observerActivityID": 42]] {
            XCTAssertEqual(NoticeRecovery.interpret(
                categoryId: content.categoryIdentifier, userInfo: payload, readSeal: { _ in .rejected }
            ), .dropped)
        }
        XCTAssertEqual(route.logLabel, "observerActivityRearm")
    }

    @MainActor
    func testScreencastUnconfirmedCategoryRoutesToScreencastAndClearsPendingJournalNotice() async {
        let route = NotificationTapRouter.route(
            categoryId: NotificationTapRouter.screencastUnconfirmedCategoryIdentifier,
            userInfo: [:]
        )
        XCTAssertEqual(route, .screencast)
        XCTAssertEqual(route.logLabel, "screencast")

        // End-to-end intake with NoticeLiveRuntime.retainColdTap wired must not swallow or drop
        // the fixed screencast identifier, and acceptLocalRoute(.screencast) must clear pending notices.
        let pending = PendingNotificationRouteState()
        pending.accept(
            NoticeIntake(
                fingerprint: "existing-journal-tap",
                open: .notice(id: "0123456789abcdef0123456789abcdef"),
                heldEnvelope: nil
            ),
            pairingGeneration: 1,
            paired: true,
            pairingFingerprint: "fp-1"
        )
        XCTAssertNotNil(pending.notice)

        let routed = expectation(description: "screencast local route delivered")
        let router = NotificationTapRouter(
            onRoute: { delivered in
                pending.acceptLocalRoute(delivered)
                routed.fulfill()
            },
            retainColdTap: { identifier, userInfo in
                NoticeLiveRuntime.shared.retainColdTap(identifier: identifier, userInfo: userInfo)
            }
        )
        router.intake(
            identifier: ScreencastUnconfirmedAlertNotification.identifier,
            action: UNNotificationDefaultActionIdentifier,
            deliveredAt: 1_780_480_800,
            categoryId: ScreencastUnconfirmedAlertNotification.categoryIdentifier,
            userInfo: [:],
            title: "screen sharing unconfirmed"
        )
        await fulfillment(of: [routed], timeout: 2)
        XCTAssertEqual(pending.route, .screencast)
        XCTAssertNil(pending.notice)
    }

    @MainActor
    func testRawOpenPathWhenPairedStaysOnToday() {
        let route = NotificationTapRouter.route(
            categoryId: "",
            userInfo: ["solstone.open": "/app/health"],
            isPaired: true
        )

        XCTAssertNotEqual(route, .journal(path: "/app/health"))
        XCTAssertEqual(route, .today)
        XCTAssertEqual(NotificationRoute.journal(path: "/secret").logLabel, "journal")
    }

    @MainActor
    func testValidOpenPathWhenUnpairedRoutesToToday() {
        let route = NotificationTapRouter.route(
            categoryId: "",
            userInfo: ["solstone.open": "/app/health"],
            isPaired: false
        )

        XCTAssertEqual(route, .today)
    }

    @MainActor
    func testInvalidOpenPathRoutesToTodayEvenWhenPaired() {
        let invalidPaths = [
            "/api/push/register",
            "app/x",
            "//evil",
            "/app/../b",
            "/app/./b",
            "/app/a?x",
            "/app/a#b",
            "/app/a%20b",
            "/app/a\\b",
            "/app/a b",
        ]

        for path in invalidPaths {
            let route = NotificationTapRouter.route(
                categoryId: "",
                userInfo: ["solstone.open": path],
                isPaired: true
            )
            XCTAssertEqual(route, .today, "expected fallback for path: \(path)")
        }
    }

    @MainActor
    func testRetiredChatTokensRouteToToday() {
        XCTAssertEqual(
            NotificationTapRouter.route(categoryId: "SOLSTONE_SOL_CHAT_REQUEST", userInfo: [:]),
            .today
        )
        XCTAssertEqual(
            NotificationTapRouter.route(categoryId: "SOLSTONE_SOL_CHAT_FOLD", userInfo: [:]),
            .today
        )

#if DEBUG
        for token in ["chat", "chat-fold", "chat-fold:turn-1"] {
            var captured: NotificationRoute?
            let router = NotificationTapRouter { route in
                captured = route
            }
            router.debugSynthesizeTap(token)
            XCTAssertEqual(captured, .today, token)
        }
#endif
    }

    @MainActor
    func testDebugSynthesizeTapRoutesSourcesAndBriefing() {
#if DEBUG
        var sourcesRoute: NotificationRoute?
        let sourcesRouter = NotificationTapRouter { route in
            sourcesRoute = route
        }
        sourcesRouter.debugSynthesizeTap("sources")
        XCTAssertEqual(sourcesRoute, .sources)

        var rearmRoute: NotificationRoute?
        let rearmRouter = NotificationTapRouter { route in
            rearmRoute = route
        }
        rearmRouter.debugSynthesizeTap("observer-activity-rearm")
        XCTAssertEqual(rearmRoute, .observerActivityRearm(cardID: "debug"))

        var screencastRoute: NotificationRoute?
        let screencastRouter = NotificationTapRouter { route in
            screencastRoute = route
        }
        screencastRouter.debugSynthesizeTap("screencast-unconfirmed")
        XCTAssertEqual(screencastRoute, .screencast)

        var briefingRoute: NotificationRoute?
        let briefingRouter = NotificationTapRouter { route in
            briefingRoute = route
        }
        briefingRouter.debugSynthesizeTap("briefing")
        XCTAssertEqual(briefingRoute, .today)
#endif
    }
}
