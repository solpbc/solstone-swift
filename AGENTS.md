# solstone-swift

Native iOS app for solstone, the personal journal platform from sol pbc. Native SwiftUI observer, importer and control center that syncs to the owner's journal over a private loopback tunnel. Universal iphone + ipad. Bundle ID: `app.solstone.swift`.

## Principles

- **Privacy is an architecture decision.** Observations sync only to the owner's journal server, never to sol pbc. No analytics, no crash reporting, no telemetry. No phone-home.
- **Agent-native.** All builds, tests, deploys, and diagnostics happen through Makefile targets: no freeform `xcodebuild` / `simctl` / `devicectl` composition. `make sim-json` pipes through xcsift for structured JSON errors an agent can parse.
- **Swift 6 language mode, strict (complete) concurrency.** `@MainActor` by default. `nonisolated` where it belongs, including the `WKNavigationDelegate` and `WKUIDelegate` callbacks in `Sources/Portal/InAppJournalView.swift`; async callbacks hop to the main actor, while synchronous `createWebViewWith` uses `MainActor.assumeIsolated`. Never `nonisolated(unsafe)`: fix the isolation. `@Observable`, not `ObservableObject`. `NavigationStack`, not `NavigationView`. `async/await`, no completion handlers.
- **`os.Logger` only.** Use unified logging in production code. Do not use `print()` or `NSLog()`. Subsystem: `app.solstone.swift`.
- **Universal always.** Universal iphone + ipad, size-class-aware SwiftUI. No iPhone-only hardcoding.
- **KISS / YAGNI.** Build for the wave's scope; don't add speculative machinery, options, or fallbacks for cases that don't exist yet. No backwards-compatibility shims: update call sites directly when you rename or move something.
- **Verify before you claim.** Recall is a hypothesis. Verify journal/convey API + journal-web contracts and SDK shapes against the live source, and exercise the real serialization boundary in tests rather than mocking both sides.

## Architecture

Native SwiftUI observer + importer + control center. The phone observes mic audio, location, screen via a ReplayKit broadcast extension, a paired apple watch, bundles observations into 5-minute segments, and uploads to the owner's journal over the tunnel. Owner-directed imports arrive via the system share-sheet extension.

Local-first observation works unpaired. This material is held durably on-phone and drains to the journal once a pairing + tunnel exist. `AppConfig`'s `isPaired` (`Sources/Services/AppConfig.swift`) gates journal features, never observation.

The UI shell has no tab bar. `Sources/ContentView.swift` gates on `onboardingFlow.isCompleted`, then renders `RootShellView` (`Sources/RootShellView.swift`). `ShellSides` (`Sources/Home/ShellSides.swift`) decides from the window's size alone whether it has two sides. With two, Home is on the left, the paired journal rests on the right, and everything else opens on top of the journal. With one, the shell is a single `NavigationStack`. The deck selects what is on top through `ShellNavModel`, which each window has its own of. The sources control center (`SourcesView`, `Sources/SourcesView.swift`), embedded journal (`InAppJournalView`, `Sources/Portal/InAppJournalView.swift`) and shelf (`ShelfPane`, `Sources/Home/ShelfPane.swift`) are shell destinations.

Observation pipelines:
- `Sources/Observer/`: audio recorder/manager.
- `Sources/Transfer/`: durable shared transfer spool, dispatch engine, transport, retry pacing, and per-source status mirror.
- `Sources/MobileSegment/`: `Sources/MobileSegment/MobileSegmentEngine.swift`, `Sources/MobileSegment/MobileSegmentStore.swift`, and `Sources/MobileSegment/MobileSegmentUploader.swift` are the 5-minute segment core.
- `Sources/Location/`: `Sources/Location/LocationManager.swift`.
- `Sources/Screencast/`: `Sources/Screencast/ScreencastManager.swift` is the ReplayKit control side; the broadcast extension writes into the active segment through the app group.
- `Sources/WatchCapture/` + `Watch/Sources/`: apple watch companion, both halves.
- `Sources/ShareImport/` + `SolstoneShareExtension/` (`SolstoneShareExtension/ShareViewController.swift`): share-sheet staging, app adoption, and transfer handoff.

Embedded journal web: `Sources/Portal/InAppJournalView.swift` uses a `WKWebView` with `WKNavigationDelegate` and `WKUIDelegate` callbacks. Their callbacks are nonisolated and route to the main actor; asynchronous callbacks hop there, and synchronous `createWebViewWith` uses `MainActor.assumeIsolated`. The initialization script from the pinned host contract is installed at document start for the main frame: [solpbc/solstone-journal `05705f731e156f8ea1956d038ec60896fdd6219e` `contracts/journal-web-host/host-contract.json`](https://github.com/solpbc/solstone-journal/blob/05705f731e156f8ea1956d038ec60896fdd6219e/contracts/journal-web-host/host-contract.json). The journal's own pages talk to the app through one script message handler, `journalImport` (`Sources/Portal/JournalImportHost.swift` and `Sources/Portal/JournalAuthHost.swift`), which exposes `window.solstoneJournalHost` version 2 for file picking (pinned from [solpbc/solstone-journal `5840dc1b3a43f47a40c5f0f21c3f4ead016e6bc2` `contracts/journal-web-host/import-host-contract.json`](https://github.com/solpbc/solstone-journal/blob/5840dc1b3a43f47a40c5f0f21c3f4ead016e6bc2/contracts/journal-web-host/import-host-contract.json)) and external-service OAuth browser-callback brokerage (`Sources/Portal/auth-host-contract.json`: `auth.prepare`, `auth.authorize`, `auth.cancel` via `ASWebAuthenticationSession` with `prefersEphemeralWebBrowserSession = false` and exact scheme + host + path verification for `solstone://oauth/callback` and `app.solstone:/callback`). Its adapter is installed in the main frame only, and the handler answers a message only from the main frame whose origin is the paired journal's exact loopback origin while the web view is on that origin. For imports, the page receives queue item IDs, display names, sizes and progress, never file paths, file contents or the pairing credential. For OAuth brokerage, the app holds no PKCE `code_verifier` or tokens, never logs `callback_url`, and returns only the verified redirect URL to the live journal document so the journal performs token exchange itself. On the journal's pages, no other handler takes a message: `Sources/Portal/JournalPagePlace.swift` (the page scrolled or its search box changed; the app then reads its path, scroll position and search text) and `Sources/TileHost/WebTileView.swift` (the owner typed, clicked or scrolled in a tile, or in a journal page a tile opened) each have one in a content world of its own, and their messages carry no content. There is no URL-scheme handler there and no other JavaScript bridge, and native-to-journal transfer stays HTTP over the loopback port. Tiles have their own web view, with its own message handler and `tile:` scheme handler, in `Sources/TileHost/SolstoneTileHost.swift`. Top-level navigation stays on the journal's pages: any other web address opens in the system browser, and embedded webview isolation remains intact.

Transport / tunnel: `SolstoneSPL` is the local Swift adapter in `Rust/Sources/SolstoneSPL` wrapping shared `spl-rust` (`spl-client` + `spl-transport` + `spl-core`, statically linked inside `Rust/build/SolstoneRust.xcframework`). It provides pairing crypto, relay dial over WebSocket, inner mTLS TLS 1.3 with a client cert + CA pinning, a framed multiplexer, a loopback bridge, and on-device journal mark derivation. `TunnelManager` (`Sources/Tunnel/TunnelManager.swift`, `final class TunnelManager`) is the connection state machine over single-shot sessions: connect watchdog, liveness probe, backoff, and `PathMonitor` reactions. The tunnel exposes `http://127.0.0.1:<ephemeral port>`; everything app-side speaks plain HTTP to that loopback port. No SSH: the tunnel is mTLS with a framed multiplexer.

## Build

Uses Makefile targets only. Never invoke `xcodebuild` directly.

```
make install       # xcodegen generate + SPM resolve
make sim           # simulator build
make sim-json      # build with structured xcsift JSON errors (agent-preferred)
make sim-launch    # build + install + launch on simulator
make deploy        # build + install to iPhone
make cycle         # build + deploy + launch with console (blocks)
make test          # all tests
make test-build    # build tests only (produces .xctestrun)
make test-fast     # run tests without rebuilding
make ci            # canonical pre-ship gate: assertions + iOS lane + watchOS lane
make ci-watch      # watchOS test lane on an ephemeral watchOS simulator
make clean         # remove build artifacts
```

Do not write tests that enforce design choices such as copy, casing, punctuation or color.

`make test-fast` is an inner-loop target. Run `make test-build` immediately before it, or use `make test` for a full test pass.

**`make ci` is the canonical gate; run it before merging any branch to main.** It runs the version/accessibility/tap-target/configuration assertions (cheap, fail-fast), then the full iOS test lane followed by the watchOS test lane. A green `make ci` means both lanes passed; `make sim-json` is only the faster inner-loop build check, not a substitute for the gate.

**Local DerivedData** (`./DerivedData/`, gitignored): preserve it to retain the SPM cache.

**xcsift**: `brew install xcsift`. `make sim-json` pipes build output through it for structured errors.

## Dependencies

- `solpbc/spl-rust` (linked via `Rust/Cargo.toml` and `Rust/Cargo.lock` into `SolstoneRust.xcframework`, exposed locally through product `SolstoneSPL` in `Rust/Package.swift`): provides pairing, relay, inner mTLS, mux, loopback bridge transport, and journal mark derivation.
- `apple/swift-crypto` (product `Crypto`): used directly by `Sources/MobileSegment/MobileSegmentUploader.swift` and declared explicitly on the app and test targets.

## Swift 6 concurrency

- Types are `@MainActor`-isolated by default. Mark `nonisolated` explicitly; the `WKNavigationDelegate` and `WKUIDelegate` callbacks in `Sources/Portal/InAppJournalView.swift` are nonisolated and route to the main actor. Asynchronous callbacks hop there; synchronous `createWebViewWith` uses `MainActor.assumeIsolated`.
- Never `nonisolated(unsafe)`: fix isolation instead.
- All `Sendable` conformance explicit.

## Logging

- Always `os.Logger`. Post-hoc availability depends on the message level and logging configuration. Do not assume a collection contains earlier debug or info messages.
- Do not use `print()` or `NSLog()` in production code.
- Subsystem: `app.solstone.swift`.

## Safety rails

- **Never run `security` keychain commands without operator approval.** `make signing-check` and `make unlock` are approved read-only targets. No `set-key-partition-list`, `delete-*`, or `dump-keychain` without asking.
- **Never force-push a branch someone else might be working on.**
- **Preserve `DerivedData/`** to retain the SPM cache.
- **All product changes go through Makefile targets.** Don't compose `xcodebuild` / `devicectl` / `simctl` by hand.

## Agent skills (install on the mac)

- **xcsift**: `brew install xcsift` then `xcsift install-claude-code`
- **AXe**: `brew tap cameroncooke/axe && brew install axe` then `axe init --client claude`
- **Swift Concurrency**: `AvdLee/Swift-Concurrency-Agent-Skill`
- **SwiftUI Pro**: `twostraws/swiftui-agent-skill`

## String catalog discipline

Author new or changed owner-facing copy in `i18n/catalog/source/en-US.ftl`, with translator context in its `catalog/meta/` sidecar. Use a complete message with named arguments for composed sentences and a cardinal message for quantities. Keep protocol values, stored identities and accessibility identifiers literal; give them separate localized display values when needed.

Follow [i18n/README.md](i18n/README.md) to regenerate with the compiler pinned in `i18n/compiler.json`. Generated Swift, string tables and metadata fallbacks are outputs, never another place to author English. Every app, extension and watch bundle must receive the resources used by its compiled sources. Existing push resources remain on their shared contract.
