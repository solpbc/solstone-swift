# Updating shared Rust code

The app owns the build. Rustup reads `Rust/rust-toolchain.toml` when the build script enters that directory. The first build needs network access to install missing tools and fetch locked crates. The generated libraries live under ignored build directories.

## Refresh the transcript reader

Make parser changes and run the reader tests in solpbc/solstone-journal. From this app's root, set `JOURNAL` to that checkout and `REV` to the reviewed journal commit. Use the same revision across clients.

```sh
python3 "$JOURNAL/scripts/vendor-structured-exports.py" --rev "$REV" .
python3 "$JOURNAL/scripts/vendor-structured-exports.py" --rev "$REV" --check .
git diff -- vendor/solstone-core-structured-exports*
```

Review the generated manifest alongside upstream dependencies. CI verifies checksums locally. A pin change requires reviewing the files and the checksum list together.

Keep Cargo.lock unless a dependency needs to change. For a dependency change, update only the relevant package from `Rust/`, check the lock diff, then run these from the app root. Regenerating notices requires Python 3.11 or later. Review the licenses of new crates before adding them. The generator currently handles MIT and supplemental Unicode notices.

```sh
(cd Rust && cargo fetch --locked)
python3 Rust/notices.py
cargo deny --manifest-path Rust/Cargo.toml --locked --offline check licenses bans sources
```

Use cargo-deny 0.20.2. Commit the lock and notices together.

## Refresh the import rules

Set `LINUX` to your solpbc/solstone-linux checkout and `REV` to the reviewed commit. Run these commands from the app root.

```sh
python3 "$LINUX/scripts/vendor-import-transfer.py" --rev "$REV" .
python3 "$LINUX/scripts/vendor-import-transfer.py" --rev "$REV" --check .
git diff -- vendor/solstone-import-transfer*
```

The app checks identifiers and field types. Rust checks the reply against the request and calculates the next chunk size. Keep files, clocks and queue updates in the app.

## Refresh the Garmin glow inbox

Change the rules and run their tests in solpbc/solstone-journal. Set `JOURNAL` and `REV` as for the transcript reader. Take both crates from the same commit.

```sh
for CRATE in solstone-core-ogg-opus solstone-core-garmin-glow; do
  python3 "$JOURNAL/scripts/vendor-structured-exports.py" --rev "$REV" --crate "$CRATE" .
  python3 "$JOURNAL/scripts/vendor-structured-exports.py" --rev "$REV" --crate "$CRATE" --check .
done
git diff -- vendor/solstone-core-ogg-opus* vendor/solstone-core-garmin-glow*
```

This is the one call that writes files. The app passes the folder and the time, and the crate keeps its messages there. `GarminGlowSpool` takes finished glows out of `sealed`. It moves one it can't use into `aside`. The queue, the settings and the link to the watch stay in the app.

## Add a call

Add a reviewed path dependency to `Rust/Cargo.toml`. Reuse the static library. Keep the format rules and examples upstream. Declare the entry point in `Rust/include/SolstoneRust.h`, validate lengths before borrowing memory and contain panics. The bridge receives bytes for one call. File access, settings and delivery stay in native code, apart from the Garmin glow inbox above.

For structured exports, keep no match, transcript, unreadable and bridge failure distinct. Only no match can fall through to document handling. The parser runs serially. A mobile guard checks JSON structural density before the shared parser builds a tree. A refusal withholds contents even for an otherwise valid export. The budget estimates expansion and does not measure process memory.

Wrap the function in `Rust/Sources/SolstoneMobile`. Use `make rust-test rust` for a quick rebuild. Run `make install` if the Xcode project needs regeneration. Run `make build-architectures` for unsigned Release builds of the device app and the universal simulator app. The iPhone and iPad tests run with `make ci` and `make ci-ipad`.

## Release evidence

Use a fresh checkout of the release commit on a Mac. Install uv, XcodeGen, minisign, cargo-deny and the toolchain in `rust-toolchain.toml`. See `release.py` for the exact compiler, SDK and signing tool versions. Run `make prepare-rust-tools` once with network access to cache the validator and locked crates. Run `make ci` in a separate checkout.

| Rust target | Command | Evidence |
| --- | --- | --- |
| Mac host (`solstone-mobile`, `solstone-watch-smile`, `solstone-notice-presentation`) | `make rust-test` | Formatting, lint and host tests |
| `aarch64-apple-ios-sim`, `x86_64-apple-ios`, `aarch64-apple-watchos-sim`, `x86_64-apple-watchos-sim` | `make build-architectures` | Universal iOS + watchOS simulator build and unsigned device build |
| `aarch64-apple-ios`, `aarch64-apple-watchos`, `arm64_32-apple-watchos` | `make ipa-appstore` | Release builds with no root/watch features, signed export, embedded Watch Mach-O check, and companion manifest |

Both the main iOS app (`SolstoneRust.xcframework`, `solstone-mobile`) and the embedded Apple Watch app (`SmileCore.xcframework`, `solstone-watch-smile` wrapping MIT `solpbc/SMILe`) link Rust static libraries.

**Documented standard deviation (`watchos-arm64_32-pinned-nightly-build-std`):** Stable Rust `1.97.1` ships Tier 2 prebuilt standard libraries for `aarch64-apple-watchos` and `aarch64-apple-watchos-sim`, while `arm64_32-apple-watchos` (required for `watchOS 26.0` universal device binaries alongside `arm64`) and `x86_64-apple-watchos-sim` remain Tier 3 targets without prebuilt `std`. `Rust/build.sh` builds those two slices with pinned `nightly-2026-11-15` (`rustc 1.102.0-nightly (5f4effd57 2026-11-13)`) and `-Zbuild-std=std,panic_abort` using the toolchain's vendored `rust-src` sources for 100% offline builds. `Rust/release.py` verifies the exact nightly compiler and vendored `rust-src`, checks `solstone-watch-smile` features across both watch device targets, records the exception and `watch_rust` metadata in the companion manifest, and validates both `arm64` and `arm64_32` slices in `Watch/SolstoneWatch.app/SolstoneWatch`.

The manifest identifies the IPA supplied to Apple. It makes no claim about bytes Apple later delivers. The development export from the same archive is an install and launch fixture. Run `make device-gate` separately and keep the parity (covering both main iOS and embedded Watch executables) and launch results.

For distribution, provide the signing configuration in `config/testflight.env`. Set `RELEASE_COMMIT` to the full commit you selected. Set `ADVISORY_PACKET` to a directory containing `advisory-db.bundle`, `freshness.json`, `freshness.json.minisig` and `solpbc-transparency-1.pub`. Set `ADVISORY_LOCATOR` to the mirror URL ending in `/rustsec-advisory-db.git`. The audit verifies the signed revision and uses the URL as an offline cache key. The receipt expires after 24 hours.

`make ipa-appstore` checks the inputs before compiling and validates the exported IPA. Keep the two files in `build/rust-release/` together. Run `make verify-rust-export` to compare them with the upload input. After the device check, an authorized upload uses `make -o ipa-appstore testflight` to check that same IPA again without rebuilding.

Run `make check-rust-release-manifest` for offline fixture tests. To check a retained pair, use a clean checkout of its release tag (`v<version>-<build>`) and run `make check-rust-release-manifest RELEASE_DIR=/path/to/pair` with the validator cached. The check verifies the tag, inputs recorded at that revision and the IPA digest. It does not repeat the original advisory audit.
