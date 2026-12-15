// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

@testable import solstone_swift
import Foundation
import SolstoneSPL
import XCTest

private nonisolated final class CatalogStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            self.client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(self.request)
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        } catch {
            self.client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

nonisolated final class SourcesCatalogTests: XCTestCase {
    private static func makeStubbedClient(
        handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    ) -> AuthenticatedHomeClient {
        CatalogStubURLProtocol.handler = handler
        return AuthenticatedHomeClient(sessionFactory: { _ in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [CatalogStubURLProtocol.self]
            return URLSession(configuration: config)
        })
    }

    override func tearDown() {
        CatalogStubURLProtocol.handler = nil
        super.tearDown()
    }

    func testDecodeFullCatalogAndNullableFields() throws {
        let json = """
        {
          "version": 1,
          "waiting": {
            "repairs_count": 1,
            "staged_reviews": [
              {
                "id": "20261204_140500",
                "source": "day_one",
                "display_name": "Day One",
                "file_name": "dayone.zip",
                "days": 42,
                "thoughts": 118,
                "href": "/app/import/20261204_140500"
              },
              {
                "id": "20261204_150000",
                "source": "google_takeout",
                "display_name": "Google Takeout",
                "file_name": "takeout.zip",
                "days": null,
                "thoughts": null,
                "href": "/app/import/20261204_150000"
              }
            ],
            "active_uploads_count": 2
          },
          "syncs": [
            {
              "slug": "email",
              "name": "email",
              "description": "IMAP mail",
              "icon": "mail",
              "status": "connected",
              "status_label": "connected",
              "href": "/app/sources/email",
              "synonyms": ["gmail", "imap"]
            }
          ],
          "categories": [{"slug": "popular", "label": "popular"}],
          "importers": [
            {
              "slug": "old_blogs",
              "name": "old blogs",
              "description": "blog exports",
              "icon": "rss",
              "scope_label": "blogs",
              "categories": ["notes"],
              "synonyms": ["blog", "posts"],
              "family": ["wordpress", "ghost"],
              "popular": false,
              "heavy_desktop": false,
              "has_guide": true,
              "accept": ".xml,.zip",
              "href": "/app/import/#guide/old_blogs"
            }
          ],
          "devices": [
            {
              "client_id": "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
              "label": "this iphone",
              "platform": "ios",
              "kind": "iphone",
              "last_seen_at": null,
              "active_sources": ["audio"]
            }
          ],
          "devices_unavailable": false,
          "device_sources": [
            {
              "slug": "terminal",
              "name": "terminal",
              "description": "shell sessions",
              "icon": "terminal",
              "platforms": ["macos", "linux"],
              "scope_label": "mac & linux",
              "synonyms": ["shell", "cli"],
              "active_on": []
            }
          ]
        }
        """

        let payload = try JSONDecoder().decode(SourcesCatalogPayload.self, from: Data(json.utf8))
        XCTAssertEqual(payload.version, 1)
        XCTAssertEqual(payload.waiting.repairsCount, 1)
        XCTAssertEqual(payload.waiting.activeUploadsCount, 2)
        XCTAssertEqual(payload.waiting.stagedReviews.count, 2)
        XCTAssertEqual(payload.waiting.stagedReviews[0].days, 42)
        XCTAssertEqual(payload.waiting.stagedReviews[0].thoughts, 118)
        XCTAssertNil(payload.waiting.stagedReviews[1].days)
        XCTAssertNil(payload.waiting.stagedReviews[1].thoughts)
        XCTAssertEqual(payload.importers.first?.family, ["wordpress", "ghost"])
        XCTAssertNil(payload.devices.first?.lastSeenAt)
        XCTAssertFalse(payload.devicesUnavailable)
    }

    func testDecodeRejectsUnsupportedCatalogVersion() {
        let json = #"{"version": 2}"#
        XCTAssertThrowsError(try JSONDecoder().decode(SourcesCatalogPayload.self, from: Data(json.utf8)))
    }

    func testFetchSourcesCatalogSendsLocaleHeaderOnlyForNonEnglishAndHandlesStatusCodes() async throws {
        let lock = NSLock()
        nonisolated(unsafe) var capturedHeaders: [[String: String]] = []
        let validPayload = try JSONEncoder().encode(SourcesCatalogPayload(version: 1))

        let client = Self.makeStubbedClient { request in
            lock.withLock {
                capturedHeaders.append(request.allHTTPHeaderFields ?? [:])
            }
            let status: Int = switch request.url?.port {
            case 8081: 200
            case 8082: 200
            case 8083: 404
            case 8084: 403
            default: 500
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (response, status == 200 ? validPayload : Data())
        }

        let enResult = await client.fetchSourcesCatalog(localPort: 8081, localeLanguage: "en-US")
        let esResult = await client.fetchSourcesCatalog(localPort: 8082, localeLanguage: "es-419")
        let notFoundResult = await client.fetchSourcesCatalog(localPort: 8083, localeLanguage: "en-US")
        let forbiddenResult = await client.fetchSourcesCatalog(localPort: 8084, localeLanguage: "en-US")
        let errorResult = await client.fetchSourcesCatalog(localPort: 8085, localeLanguage: "en-US")

        if case .loaded(let decoded) = enResult {
            XCTAssertEqual(decoded.version, 1)
        } else {
            XCTFail("expected loaded result for 200 en-US")
        }
        if case .loaded = esResult {} else { XCTFail("expected loaded result for 200 es-419") }
        XCTAssertEqual(notFoundResult, .unsupported)
        XCTAssertEqual(forbiddenResult, .unauthorized)
        XCTAssertEqual(errorResult, .unavailable)

        let headers = lock.withLock { capturedHeaders }
        XCTAssertEqual(headers.count, 5)
        XCTAssertNil(headers[0]["X-Solstone-Locale"])
        XCTAssertNil(headers[0]["Accept-Language"])
        XCTAssertEqual(headers[1]["X-Solstone-Locale"], "es-419")
        XCTAssertNil(headers[1]["Accept-Language"])
    }

    func testSelfCIDExclusionNormalizesPrefixCaseAndFailsClosedWhenUnknown() {
        let selfHex = String(repeating: "a", count: 64)
        let macCID = "sha256:" + String(repeating: "b", count: 64)
        let catalog = SourcesCatalogPayload(
            version: 1,
            devices: [
                .init(clientID: "SHA256:\(selfHex.uppercased())", label: "My iPhone", platform: "ios", kind: "iphone", activeSources: ["audio", "obsidian"]),
                .init(clientID: macCID, label: "Studio Mac", platform: "macos", kind: "mac", activeSources: ["terminal", "obsidian"]),
            ],
            deviceSources: [
                .init(slug: "audio", name: "audio", description: "", icon: "mic", platforms: ["ios", "ipados", "macos"], scopeLabel: "all apps", activeOn: ["sha256:\(selfHex)"]),
                .init(slug: "obsidian", name: "Obsidian", description: "", icon: "book-open", platforms: ["ios", "ipados", "macos"], scopeLabel: "all apps", activeOn: ["sha256:\(selfHex)", macCID]),
                .init(slug: "terminal", name: "terminal", description: "", icon: "terminal", platforms: ["macos", "linux"], scopeLabel: "mac & linux", activeOn: [macCID]),
                .init(slug: "watch", name: "watch", description: "", icon: "watch", platforms: ["ios", "android"], scopeLabel: "iphone & android", activeOn: []),
            ]
        )

        let selfIDs = SourcesCatalogHelpers.selfClientIDSet(sharedSelfCID: nil, localFingerprintHex: selfHex)
        let phoneRows = SourcesCatalogHelpers.otherDeviceRows(
            catalog: catalog,
            currentPlatform: SourcesCatalogHelpers.platformSlug(isPad: false),
            selfClientIDs: selfIDs
        )
        // `audio` is only active on self and available on iOS -> excluded.
        XCTAssertFalse(phoneRows.contains { $0.source.slug == "audio" })
        // `obsidian` is active on Studio Mac -> included with ONLY Studio Mac (never My iPhone).
        let obsidian = phoneRows.first { $0.source.slug == "obsidian" }
        XCTAssertEqual(obsidian?.otherDeviceLabels, ["Studio Mac"])
        // `terminal` is unavailable on iOS -> included with Studio Mac.
        let terminal = phoneRows.first { $0.source.slug == "terminal" }
        XCTAssertEqual(terminal?.otherDeviceLabels, ["Studio Mac"])
        // `watch` is available on iPhone -> excluded on iPhone, INCLUDED on iPad!
        XCTAssertFalse(phoneRows.contains { $0.source.slug == "watch" })

        let padRows = SourcesCatalogHelpers.otherDeviceRows(
            catalog: catalog,
            currentPlatform: SourcesCatalogHelpers.platformSlug(isPad: true),
            selfClientIDs: selfIDs
        )
        XCTAssertTrue(padRows.contains { $0.source.slug == "watch" })

        // Fail-closed when both selfClientID and localFingerprintHex are empty:
        // must suppress all "used on ..." labels AND exclude local-platform sources (`audio`, `obsidian`).
        let failClosedRows = SourcesCatalogHelpers.otherDeviceRows(
            catalog: catalog,
            currentPlatform: SourcesCatalogHelpers.platformSlug(isPad: false),
            selfClientIDs: []
        )
        XCTAssertEqual(failClosedRows.map(\.source.slug), ["terminal"])
        XCTAssertEqual(failClosedRows.first?.otherDeviceLabels, [])
    }

    func testSearchMatchesSynonymsAndFamiliesAcrossAllSections() {
        let catalog = SourcesCatalogDebugFixtures.populated()
        let wordpressTerms = SourcesCatalogHelpers.searchTerms(for: "wordpress")
        let matchedBlogs = catalog.importers.filter { SourcesCatalogHelpers.matchesImporter($0, terms: wordpressTerms) }
        XCTAssertEqual(matchedBlogs.map(\.slug), ["old_blogs"])

        let diaryTerms = SourcesCatalogHelpers.searchTerms(for: "diary")
        let matchedDiary = catalog.importers.filter { SourcesCatalogHelpers.matchesImporter($0, terms: diaryTerms) }
        XCTAssertEqual(matchedDiary.map(\.slug), ["day_one"])

        let imapTerms = SourcesCatalogHelpers.searchTerms(for: "imap")
        let matchedSyncs = catalog.syncs.filter { SourcesCatalogHelpers.matchesSync($0, terms: imapTerms) }
        XCTAssertEqual(matchedSyncs.map(\.slug), ["email"])

        // Offline local fallback synonyms match even with empty catalog deviceSources.
        let locationRow = SourcesViewRow(
            route: .location,
            source: makeLocationSource(state: .off, attention: nil, isJournalPaired: false, subtextOverride: nil)
        )
        XCTAssertTrue(SourcesCatalogHelpers.matchesLocalRow(
            locationRow,
            terms: SourcesCatalogHelpers.searchTerms(for: "gps"),
            catalogDeviceSources: []
        ))
    }

    func testValidatedJournalPathPreservesFragmentsAndRejectsInjection() {
        XCTAssertEqual(
            SourcesCatalogHelpers.validatedJournalPath("/app/sources/email", allowedPrefix: "/app/sources/"),
            "/app/sources/email"
        )
        XCTAssertEqual(
            SourcesCatalogHelpers.validatedJournalPath("/app/sources/#add", allowedPrefix: "/app/sources/"),
            "/app/sources/#add"
        )
        XCTAssertEqual(
            SourcesCatalogHelpers.validatedJournalPath("/app/import/#guide/old_blogs", allowedPrefix: "/app/import/"),
            "/app/import/#guide/old_blogs"
        )
        XCTAssertEqual(
            SourcesCatalogHelpers.validatedJournalPath("/app/sources/?add=day_one#add", allowedPrefix: "/app/sources/"),
            "/app/sources/?add=day_one#add"
        )

        for bad in [
            "//evil.com/app/sources/email",
            "https://evil.com/app/sources/email",
            "javascript:alert(1)",
            "user@host/app/sources/email",
            "/app/sources/email\r\nX-Injected: 1",
            "/app/import/../sources/email",
            "app/sources/email",
            "/other/path",
        ] {
            XCTAssertNil(SourcesCatalogHelpers.validatedJournalPath(bad, allowedPrefix: "/app/sources/"), "must reject \(bad)")
        }
    }

    @MainActor
    func testStoreAdmissionGateAndCredentialLifecycleAndTransientRetention() async throws {
        let validJSON = try JSONEncoder().encode(SourcesCatalogDebugFixtures.populated(devicesUnavailable: true))
        let lock = NSLock()
        nonisolated(unsafe) var nextStatus = 200
        nonisolated(unsafe) var requestCount = 0

        let client = Self.makeStubbedClient { request in
            let status = lock.withLock {
                requestCount += 1
                return nextStatus
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (response, status == 200 ? validJSON : Data())
        }

        let pairing = StoredPairing(
            instanceID: "inst-1",
            homeLabel: "home",
            relayEndpoint: "wss://127.0.0.1:8080",
            fingerprint: String(repeating: "a", count: 64),
            clientCertPEM: CertlessTrustConstants.leafPEM,
            clientKeyPEM: "key",
            caChainPEM: CertlessTrustConstants.caPEM,
            relayEnrollment: .enrolled(deviceToken: "tok", expiresAt: nil),
            localEndpoints: [LocalEndpoint(host: "127.0.0.1", port: 8080, scope: "")],
            pairedAt: Date()
        )
        let confirmationStore = JournalSendConfirmationStore(
            loadRecord: { nil },
            saveRecord: { _ in },
            deleteRecord: {},
            loadMarker: { false },
            saveMarker: {},
            deleteMarker: {}
        )
        let credStore = PairingCredentialStore(
            confirmationStore: confirmationStore,
            loadPairing: { pairing },
            savePairing: { _ in },
            deletePairing: {}
        )
        let config = AppConfig(confirmationStore: confirmationStore, store: credStore)
        // Fresh unconfirmed pairing: admission must refuse!
        XCTAssertFalse(config.journalSendConfirmed)
        let identity = try XCTUnwrap(config.sourcesCatalog.currentIdentity)
        let link = SharedSources.Connection(identity: identity, port: 8080, epoch: 1)

        let store = SourcesCatalogStore(credentials: credStore, client: client, localeProvider: { "en-US" })
        store.admitted = { [weak config] in config?.journalSendConfirmed == true }
        store.update(identity: identity, connection: link)
        await store.waitForInFlightForTesting()
        XCTAssertEqual(lock.withLock { requestCount }, 0)
        XCTAssertNil(store.catalog)

        // Confirm send -> fetch succeeds and surfaces devicesUnavailable == true.
        config.journalSendConfirmed = true
        store.refresh(force: true)
        await store.waitForInFlightForTesting()
        XCTAssertEqual(lock.withLock { requestCount }, 1)
        XCTAssertEqual(store.catalog?.devicesUnavailable, true)

        // Transient 500 after a prior good fetch retains last valid snapshot.
        lock.withLock { nextStatus = 500 }
        store.refresh(force: true)
        await store.waitForInFlightForTesting()
        XCTAssertEqual(store.catalog?.devicesUnavailable, true)

        // 404 clears snapshot and transitions to .unsupported.
        lock.withLock { nextStatus = 404 }
        store.refresh(force: true)
        await store.waitForInFlightForTesting()
        XCTAssertNil(store.catalog)
        XCTAssertEqual(store.effectiveLoadState, .unsupported)

        // 403 revokes and clears state.
        lock.withLock { nextStatus = 200 }
        store.refresh(force: true)
        await store.waitForInFlightForTesting()
        XCTAssertNotNil(store.catalog)

        lock.withLock { nextStatus = 403 }
        store.refresh(force: true)
        await store.waitForInFlightForTesting()
        XCTAssertNil(store.catalog)
        XCTAssertEqual(store.effectiveLoadState, .idle)
    }
}
