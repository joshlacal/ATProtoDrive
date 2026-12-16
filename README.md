# ATProtoDrive

ATProtoDrive is a native macOS browser for AT Protocol repositories, records and files. Open a public repository by handle or DID without signing in, or connect an account. Public reads use the repository's resolved PDS anonymously.

## Available now

- **Account Overview:** per-account identity, DID document readiness (`#atproto_pds`, `#atproto_kem`, `#atproto_space_host`), loaded Spaces count, and quick navigation to every account destination.
- **Public Records:** anonymous collection browsing, paginated record tables, search, sorting, JSON inspector, and owner-only create/edit/delete with atomic compare-and-swap (`swapRecord`) conflict detection when browsing a connected account's own repository.
- **Public Files:** paginated anonymous blob inventory for opened repositories and connected accounts, file-type and CID search, sorting, metadata inspector, explicit cancellable reference scans, and CIDv1 SHA-256 verified file previews and downloads routed through the durable transfer queue.
- **Spaces:** list owned and shared Spaces, open a Space by `at:space/` URI, create and edit personal/member-list/public Space policies (`getSpace` / `updateSpace`), list writers (`listWriters`), add/remove/edit member read/write permissions (`memberspace`), browse/create/edit/delete records, download/QuickLook Space blobs, and verify writer STAR archives.
- **Private App State (Read Only):** capability-gated inspection of Bluesky preferences (`app.bsky.actor.getPreferences`) with structured cards, raw JSON toggle, and graceful unsupported-server reporting without public fallback.
- **Verified Local Backups (`.atprotodrivebackup`):** atomic creation and SHA-256 + CAR/STAR integrity verification for public repositories (anonymous `com.atproto.sync.getRepo`) and permissioned Space repositories (`com.atproto.space.getRepo` / Space credentials), offline collection/record browsing, Reveal in Finder, export copy, and move-to-Trash.
- **Durable Activity / Transfers:** app-scoped persistent transfer queue with relaunch normalization of in-flight jobs to `interrupted`, live progress, filter pills, cancel/retry, Reveal in Finder, and exact-account transfer parking fence on account removal.
- **Server & Account Diagnostics:** exact-DID verification, PDS and Space service checks, OAuth mode and scope summary, and deliberately limited local controls (**Reconnect Account** and **Remove from ATProtoDrive** only).
- **Browser navigation:** per-window Records / Public Files destinations, back/forward history, and qualified selection.

See the [v1 plan index](docs/superpowers/plans/2026-08-23-atprotodrive-v1.md) and [Public Files continuation](docs/superpowers/plans/2026-09-19-public-files-continuation.md) for the architecture and protocol invariants.

## Prerequisites

- **macOS 15.0+** (Sequoia)
- Xcode with a Swift toolchain that supports the `swift-tools-version` in each sibling’s `Package.swift`.
- Place the [Petrel](https://github.com/joshlacal/Petrel) and [Swan](https://github.com/joshlacal/Swan) checkouts beside `ATProtoDrive`. Xcode resolves them at `../Petrel` and `../Swan`. The offline build was tested with Petrel `bda23aaa` and Swan `c7c665bb` on Xcode 27.2.

---

## Building and Running

### Xcode
Open `ATProtoDrive.xcodeproj` in Xcode, select the `ATProtoDrive` scheme with the **My Mac** destination, and press **Cmd+R** to build and run.

### Codex Run / Command Line

The Codex Run action uses the same script as a local terminal:

```bash
./script/build_and_run.sh
./script/build_and_run.sh --verify

# Offline sample repository; no account restore or live network services
ATD_CODE_SIGNING_ALLOWED=NO ./script/build_and_run.sh --fixture --verify
```

In the sample repository, choose **Public Files**, load the next page and select **Scan References** to populate file metadata and record links. This fixture validates presentation and navigation, not a live server or payload integrity. Build output defaults to `.build/DerivedData`; override it with `ATD_DERIVED_DATA` if needed.

Direct Xcode commands:

```bash
# Build app
xcodebuild -project ATProtoDrive.xcodeproj \
  -scheme ATProtoDrive \
  -destination 'platform=macOS' build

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

The live public enumeration smoke test is opt-in: prefix the test command with `TEST_RUNNER_ATPROTODRIVE_LIVE_PUBLIC_SMOKE=1`. It only resolves `bsky.app` and lists up to five public blob identifiers. The full test suite isolates persisted accounts in temporary defaults. The live sign-in test requires a signed test host and an explicit `TEST_RUNNER_ATPROTODRIVE_RUN_LIVE_OAUTH=1` opt-in.

---

## Authentication & CAB Dependency

ATProtoDrive uses OAuth 2.0 with DPoP for all account sessions:
- **CAB Server (`https://atprotodrive.catbird.blue`):** Serves client metadata and JWKS assertions for Client Assertion Backend authentication (`AuthMode.cab`).
- **OAuth Redirect Scheme:** Uses `blue.catbird.atprotodrive:/callback` (ATProto specification requires the private-use URI scheme to match the client_id FQDN reversed).
- **Dual Client Metadata:**
  - Confidential Client Metadata: `https://atprotodrive.catbird.blue/oauth-client-metadata.json`
  - Public Client Metadata: `https://atprotodrive.catbird.blue/public-client-metadata.json`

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

- [Architecture and design specification](docs/superpowers/specs/2026-08-23-atprotodrive-v1-design.md)
- [Implementation plan index](docs/superpowers/plans/2026-08-23-atprotodrive-v1.md)
- [Manual browser smoke checks](Scripts/e2e-smoke.md)
- **ATProto Proposal 0016:** [Permissioned Data Spaces](https://github.com/bluesky-social/proposals/blob/main/0016-permissioned-data/README.md)
