# ATProtoDrive

ATProtoDrive is a native macOS file manager for local files and permissioned AT Protocol Spaces. Open **On My Mac** to work without an account, or connect a compatible account and create **My Drive** for cloud storage. **Backups** encrypts a Drive library, a Finder selection or an existing repository package with Labyrinth. A backup and its separate recovery code are enough to recover files offline on another Mac.

Open **Backups → Practice Restore** to try a verified eight-item sample without an account or personal file. **Help → Files and Recovery Guide** opens a local PDF. The [file and recovery guide](docs/drive-and-recovery.md) has more detail. It covers moving files from another service, sharing, offline conflicts, encryption, restore drills and the limits of this implementation.

## Available now

- **Files** supports Finder import and export, reviewed updates from a later export, drag and drop, folders, list and grid views, Finder-grade keyboard shortcuts (**⌘↑**, **⌘↓**, **Space**, **⇧⌘N**, **⌘⌫**, **⌘I**, **⌘F**, **⌘K**, **⌘,**), Unicode/diacritic-insensitive search, type filters, sorting, stars, recent files, storage details, Trash, Quick Look, a UTF-8 text editor and version history.
- **My Drive** stores content in a personal Space on a compatible server, end-to-end encrypted with Labyrinth. Files, names, folders and versions are encrypted before upload, and only your recovery code opens the drive on another Mac. Keep an offline copy to edit on this Mac and sync later. You can delete files, empty the Trash and remove old versions for good, and repair the drive after its server is restored from a backup. On My Mac stays separate. Drives created before storage v3 keep working as they are, and an unencrypted one stays readable by its server. So do shared copies.
- **Sharing** copies selected current files to a separate restricted Space for one or more readers. Review resolved accounts before sharing, save addresses in Shared with Me and remove individual readers in Shared by Me.
- **Encrypted backups** use the sibling Labyrinth library. Back up a whole library, selected files, a Finder folder or an existing repository package. Save a portable `.atdlock` file to a folder, the app’s local backups or a personal Drive. Verify before restoring, pick individual files and folders, or recover the entire library with versions and Trash.
- **Offline recovery tool** verifies encrypted Drive backups and extracts current files to a new directory on macOS or Linux. [Build and use atd-recover](docs/drive-and-recovery.md#recover-files-without-the-mac-app) or [assemble an offline kit](docs/drive-and-recovery.md#package-a-recovery-kit).
- **Finder integration & background sync** mounts **On My Mac** and **My Drive** in Finder’s sidebar through a replicated File Provider extension with on-demand downloads, native Finder thumbnails (images, PDFs, QuickLook for hydrated items), Finder badges, expanded context-menu actions (**Reveal in ATProtoDrive**, **Resolve Conflict**, **Copy ATProtoDrive Link**, **Keep Downloaded**, **Remove Download**, **Sync Now**, **Star / Unstar**), `atprotodrive://` deep links, non-destructive Trash, a native macOS **Settings** window (**⌘,**) with live approval polling and Storage & Diagnostics (local cache footprint, **Re-index Finder**, **Evict Downloaded Copies**), a calm menu bar status popover, and an embedded `SMAppService` background sync helper (`ATProtoDriveSyncAgent`, with `--daemon`, `--once`, `--status`, `--json`, and `--help` CLI diagnostics) that keeps syncing when the main app is closed. See [native Finder integration and background sync](docs/drive-and-recovery.md#native-finder-integration-and-background-sync) for the one-time System Settings activation steps.
- **Repository browser** resolves a handle or decentralized identifier (DID) and reads public data anonymously from the account’s personal data server (PDS). Account tools remain available alongside Drive.
- **Account Overview:** per-account identity, DID document readiness (`#atproto_pds`, `#atproto_kem`, `#atproto_space_host`), loaded Spaces count, and quick navigation to every account destination.
- **Public Records:** anonymous collection browsing, paginated record tables, search, sorting, JSON inspector, and owner-only create/edit/delete with atomic compare-and-swap (`swapRecord`) conflict detection when browsing a connected account's own repository.
- **Public Files:** paginated anonymous blob inventory for opened repositories and connected accounts, file-type and CID search, sorting, metadata inspector, explicit cancellable reference scans, and CIDv1 SHA-256 verified file previews and downloads routed through the durable transfer queue.
  - Select a file in the table and press **Space** for Quick Look. The app checks the file against its content identifier before showing it. Press **Space** again to dismiss a preview, even while the transfer is still running. You can follow the transfer in Activity.
  - Choose **Preview** in the inspector to view supported images there. Other previewable files open in Quick Look. **Open in Default App** is a separate action. Some formats are download only.
- **Spaces:** list owned and shared Spaces, open a Space by `at:space/` URI, create and edit personal/member-list/public Space policies (`getSpace` / `updateSpace`), list writers (`listWriters`), add/remove/edit member read/write permissions (`memberspace`), browse/create/edit/delete records, download/QuickLook Space blobs, and verify writer STAR archives.
- **Private App State (Read Only):** capability-gated inspection of Bluesky preferences (`app.bsky.actor.getPreferences`) with structured cards, raw JSON toggle, and graceful unsupported-server reporting without public fallback.
- **Verified Local Backups (`.atprotodrivebackup`):** atomic creation and SHA-256 + CAR/STAR integrity verification for public repositories (anonymous `com.atproto.sync.getRepo`) and permissioned Space repositories (`com.atproto.space.getRepo` / Space credentials), offline collection/record browsing, Reveal in Finder, export copy, and move-to-Trash.
- **Durable Activity / Transfers:** app-scoped persistent transfer queue with relaunch normalization of in-flight jobs to `interrupted`, live progress, filter pills, cancel/retry, Reveal in Finder, and exact-account transfer parking fence on account removal.
- **Server & Account Diagnostics:** exact-DID verification, concurrent live PDS, KEM key, and Space Host probes, OAuth mode and scope diff summary, plain-language readiness guidance, and deliberately limited local controls (**Reconnect Account** and **Remove from ATProtoDrive** only).
- **Browser navigation:** per-window Records / Public Files destinations, back/forward history, and qualified selection.

See the [v1 plan index](docs/superpowers/plans/2026-08-23-atprotodrive-v1.md) and [Public Files continuation](docs/superpowers/plans/2026-09-19-public-files-continuation.md) for the architecture and protocol invariants.

## Prerequisites

- **macOS 15.0+** (Sequoia)
- Xcode with a Swift toolchain that supports the `swift-tools-version` of the sibling `Petrel` and `Swan` Swift packages.
- Local Xcode builds use adjacent sibling checkouts (`../Petrel` and `../Swan`, pinned to exact 40-character commit SHAs in `.github/sibling-pins.json`; run `./.github/scripts/checkout-siblings.sh Petrel Swan` from a clean clone to check them out automatically). Cargo (`DriveLabyrinth/Cargo.toml`, `DriveLabyrinth/Cargo.lock`) and the standalone Swan integration harness (`Integration/Swan/**/Package.swift`) fetch commit-pinned remote GitHub revisions directly without requiring local `labyrinth` or `catbird-atproto` sibling directories.
- Rust and Cargo supporting edition 2024 and Rust 1.89 or newer. Install the macOS targets needed by Xcode. For a universal build use `rustup target add aarch64-apple-darwin x86_64-apple-darwin`. Xcode runs [the bridge build](script/build_labyrinth.sh) with `--locked` against the checked-in Cargo lockfile.

### Local Multi-Repository Development Overrides

- **Swift / Xcode (`../Petrel`, `../Swan`):** `ATProtoDrive.xcodeproj` keeps the tested local sibling layout (`../Petrel` and `../Swan`) while `.github/sibling-pins.json` pins their exact commit SHAs for CI and reproducible checkouts (`./.github/scripts/checkout-siblings.sh Petrel Swan`). When updating `Petrel` or `Swan`, update `.github/sibling-pins.json` (and `Integration/Swan/**/Package.swift` / `Package.resolved` as applicable) on the pull request.
- **Rust / Cargo (`DriveLabyrinth`):** When iterating on uncommitted changes in local `../labyrinth`, `../catbird-atproto`, or `../Petrel` checkouts, copy `DriveLabyrinth/.cargo/config.toml.local.example` to `DriveLabyrinth/.cargo/config.toml` (gitignored) and uncomment the `[patch]` entries pointing to your local checkouts. Omit `--locked` while iterating locally. Before opening a pull request, remove `DriveLabyrinth/.cargo/config.toml`, push your upstream commits, update the 40-character `rev` SHAs in `DriveLabyrinth/Cargo.toml` and `.github/sibling-pins.json`, and regenerate `DriveLabyrinth/Cargo.lock`.

---

## Building and Running

For this shared workspace, set `CTL_AGENT` to your registered identity and run Xcode and Swift commands through `ctl run --slot xcode --`. Include the `CTL_AGENT="$CTL_AGENT"` build setting with direct `xcodebuild` commands so the Rust build phase also acquires its Cargo slot. The launch script passes this through. See [verification commands](docs/drive-and-recovery.md#verification) for examples.

### Xcode

Open `ATProtoDrive.xcodeproj` in Xcode, select the `ATProtoDrive` scheme with the **My Mac** destination, and press **Cmd+R** to build and run.

### Codex Run / Command Line

The Codex Run action uses the same script as a local terminal:

```bash
./script/build_and_run.sh
./script/build_and_run.sh --verify

# Temporary local library with sample files, version history and Trash
./script/build_and_run.sh --drive-fixture --verify

# Offline sample repository with no account restore or live network services
ATD_CODE_SIGNING_ALLOWED=NO ./script/build_and_run.sh --fixture --verify
```

In the sample repository, choose **Public Files**, load the next page and select **Scan References** to populate file metadata and record links. This fixture validates presentation and navigation, not a live server or payload integrity. Build output defaults to `.build/DerivedData`; override it with `ATD_DERIVED_DATA` if needed.

On the first build, approve the `SIMDSerializationMacros` macro from `swift-serialization-simd` once in Xcode. `script/build_and_run.sh` no longer passes `-skipMacroValidation` by default; for headless local `Debug` runs you may explicitly opt in with `ATD_SKIP_MACRO_VALIDATION=1` (rejected on `Release` builds).

Direct Xcode commands:

```bash
# Build app (approve SIMDSerializationMacros once in Xcode)
xcodebuild -project ATProtoDrive.xcodeproj \
  -scheme ATProtoDrive \
  -destination 'platform=macOS' \
  build

# Run the offline Public Files regression suites
xcodebuild test -project ATProtoDrive.xcodeproj \
  -scheme ATProtoDrive \
  -destination 'platform=macOS' \
  -only-testing:ATProtoDriveTests/BlobServiceTests \
  -only-testing:ATProtoDriveTests/BlobInventoryStoreTests \
  -only-testing:ATProtoDriveTests/BlobReferenceIndexTests \
  -only-testing:ATProtoDriveTests/RecordInventoryScannerTests \
  -only-testing:ATProtoDriveTests/PublicBrowserPresentationTests \
  -only-testing:ATProtoDriveTests/PublicFilesNavigationTests \
  -only-testing:ATProtoDriveTests/PublicFilesNavigationRaceTests
```

### Release Archive and Signing Verification

`Release` builds enable Hardened Runtime (`ENABLE_HARDENED_RUNTIME = YES`), disable SwiftUI previews (`ENABLE_PREVIEWS = NO`), and sign `ATProtoDrive`, `ATProtoDriveFileProvider`, and `ATProtoDriveSyncAgent` with `Developer ID Application` and secure timestamps (`--timestamp`). Archive and export using the checked-in `ExportOptions.plist` template:

```bash
# Archive Release build
xcodebuild archive \
  -project ATProtoDrive.xcodeproj \
  -scheme ATProtoDrive \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath .build/ATProtoDrive.xcarchive \
  CTL_AGENT="$CTL_AGENT"

# Export Developer ID signed .app bundle
xcodebuild -exportArchive \
  -archivePath .build/ATProtoDrive.xcarchive \
  -exportOptionsPlist ExportOptions.plist \
  -exportPath .build/export

# Verify deep signature, Developer ID authority, secure timestamp, and Hardened Runtime (0x10000(runtime))
codesign --verify --deep --strict --verbose=2 .build/export/ATProtoDrive.app
codesign -dvv .build/export/ATProtoDrive.app
codesign -dvv .build/export/ATProtoDrive.app/Contents/PlugIns/ATProtoDriveFileProvider.appex
codesign -dvv .build/export/ATProtoDrive.app/Contents/Helpers/ATProtoDriveSyncAgent.app
```

The live public enumeration smoke test is opt-in: prefix the test command with `TEST_RUNNER_ATPROTODRIVE_LIVE_PUBLIC_SMOKE=1`. It only resolves `bsky.app` and lists up to five public blob identifiers. The full test suite isolates persisted accounts in temporary defaults. The live sign-in test requires a signed test host and an explicit `TEST_RUNNER_ATPROTODRIVE_RUN_LIVE_OAUTH=1` opt-in.

### Continuous Integration and Security Gates

GitHub Actions enforces automated supply-chain, security, and regression gates on `ATProtoDrive`:

- **`.github/workflows/ci.yml`** runs on every pull request targeting `main`, on every push to `main`, and daily on a schedule (for newly published RustSec advisories), alongside the pre-commit lint workflow (`.github/workflows/lint.yml`):
  - **`Linux Rust & Script Checks` (`ubuntu-latest`)**: runs `.github/scripts/check-sibling-pins.py`, `script/verify_dependency_pins.py`, `script/test_verify_dependency_pins.py`, and `.github/scripts/test-sibling-helpers.py`, lints shell/Python scripts, runs `script/verify_release_no_xctest.sh`, enforces `cargo deny --manifest-path DriveLabyrinth/Cargo.toml check bans sources`, reports RustSec advisories (`cargo audit` / `cargo deny check advisories` without committed suppressions), runs `cargo fmt --check`, `cargo clippy --locked --all-targets --all-features -- -D warnings`, `cargo test --locked --all-features`, and runs a Linux `atd-recover` smoke test against `Practice.atdlock`.
  - **`macOS Build, Tests & Recovery` (`macos-15`)**: checks out the exact pinned Xcode siblings (`Petrel`, `Swan`) from `.github/sibling-pins.json` via `.github/scripts/checkout-siblings.sh Petrel Swan`, resolves the Xcode SwiftPM graph (`xcodebuild -resolvePackageDependencies`), runs the full `xcodebuild test` suite with `-skipMacroValidation` and `CODE_SIGNING_ALLOWED=NO`, builds a `Release` app bundle and verifies compiled binaries with `script/verify_release_no_xctest.sh --products-dir ...`, and verifies release `atd-recover` against exported recovery fixtures.
- **`.github/workflows/swan-integration.yml`** (`macOS Swan Integration` on `macos-15`) runs `./script/test_swan.sh` on pull requests touching `ATProtoDrive/Drive/`, `ATProtoDrive/Spaces/`, `Integration/Swan/`, `DriveLabyrinth/Cargo.*`, `script/test_swan.sh`, or `.github/sibling-pins.json`, as well as on pushes to `main` and nightly schedules.
- See [SECURITY.md](SECURITY.md) and [Continuous integration](docs/drive-and-recovery.md#continuous-integration) for dependency update, CI, and branch protection ruleset details.

### Linting, Formatting, and Pre-Commit Hooks

ATProtoDrive uses [pre-commit](https://pre-commit.com/) (`.pre-commit-config.yaml`) and matching GitHub Actions checks (`.github/workflows/lint.yml`) to enforce lint and formatting rules across Swift, Rust, Shell, and Python:

```bash
# One-time hook installation (pre-commit + pre-push)
pre-commit install --install-hooks

# Run all configured lint and format checks locally
pre-commit run --all-files

# Run pre-push hooks (including cargo clippy when sibling ../labyrinth is present)
pre-commit run --hook-stage pre-push --all-files
```

- **Python (`script/`):** `ruff check` and `ruff format --check` configured via `ruff.toml`.
- **Shell (`script/*.sh`):** `shellcheck` configured via `.shellcheckrc`.
- **Rust (`DriveLabyrinth/`):** `rustfmt --edition 2024 --check` (`DriveLabyrinth/rustfmt.toml`) on commit, and `cargo clippy --locked --all-targets -- -D warnings` (`[lints]` in `DriveLabyrinth/Cargo.toml`, honoring `CTL_AGENT`) on `pre-push` when `../labyrinth` is present.
- **Swift (macOS):** `swiftlint` (`.swiftlint.yml` with checked-in baseline `.swiftlint-baseline.json`, regenerated via `./script/update_swiftlint_baseline.sh`) and `swift-format` (`.swift-format`) run on staged Swift files on macOS and skip cleanly on Linux CI.

---

## Authentication & CAB Dependency

ATProtoDrive uses OAuth 2.0 with DPoP for all account sessions:
- **CAB Server (`https://atprotodrive.catbird.blue`):** Serves client metadata and JWKS assertions for Client Assertion Backend authentication (`AuthMode.cab`).
- **OAuth Redirect Scheme:** Uses `blue.catbird.atprotodrive:/callback` (ATProto specification requires the private-use URI scheme to match the client_id FQDN reversed).
- **Dual Client Metadata:**
  - Confidential Client Metadata: `https://atprotodrive.catbird.blue/oauth-client-metadata.json`
  - Public Client Metadata: `https://atprotodrive.catbird.blue/public-client-metadata.json`

- **Permissions:** The app asks for Space access and `blob:application/octet-stream`, which lets My Drive upload large files. Both metadata documents must list the full scope from `DriveSharedAuthClient.scope` before a build that asks for it ships. Accounts connected earlier need **Reconnect Account** once.

### Why Two Metadata Documents Exist
Some personal data servers require native apps to use client authentication method `none`. The two metadata documents let ATProtoDrive negotiate that choice with each account’s server.

`AccountStore` automatically manages this interoperability:
1. Attempts `AuthMode.cab` first via `https://atprotodrive.catbird.blue/oauth-client-metadata.json`.
2. If the PDS rejects native client metadata, automatically falls back to `AuthMode.publicOAuth` with `https://atprotodrive.catbird.blue/public-client-metadata.json`.
3. Persists the negotiated auth mode per account for seamless token refresh.

---

## Update the Spaces schemas

Petrel owns the vendored Spaces schemas and the generated Swift client. When you adopt a new upstream contract, follow the vendoring and regeneration instructions for your Petrel revision. Record the reviewed upstream revision there, then build ATProtoDrive against that checkout and run the tests for the affected Spaces models. A live interoperability result also needs the server revision and the account’s granted permissions.

## Documentation & References

- [Drive and recovery](docs/drive-and-recovery.md)
- [Storage, recovery and offline sync decisions](docs/DECISIONS.md#2026-12-23--atprotodrive--file-workspace-and-recovery)
- [Architecture and design specification](docs/superpowers/specs/2026-08-23-atprotodrive-v1-design.md)
- [Implementation plan index](docs/superpowers/plans/2026-08-23-atprotodrive-v1.md)
- [Manual browser smoke checks](Scripts/e2e-smoke.md)
- **ATProto Proposal 0016:** [Permissioned Data Spaces](https://github.com/bluesky-social/proposals/blob/main/0016-permissioned-data/README.md)
