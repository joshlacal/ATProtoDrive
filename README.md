# ATProtoDrive

ATProtoDrive is a native macOS browser for AT Protocol repositories, records and files. Open a public repository by handle or DID without signing in, or connect an account. Public reads use the repository's resolved PDS anonymously.

## Available now

- **Public Records:** collection browsing, paginated record tables, search, sorting and a JSON inspector.
- **Public Files:** paginated blob inventory for opened repositories and connected accounts, file-type and CID search, sorting and a metadata inspector.
- **Reference scans:** an explicit, cancellable scan of every public collection and record page, showing each reference's record URI and JSON Pointer. File enumeration and reference-scan completion are reported separately. File type and size come from record declarations; listed files have not been downloaded or hash-verified.
- **Browser navigation:** per-window Records / Public Files destinations, back/forward history and qualified selection.
- **Spaces:** legacy read-only Space metadata browsing. The new Space authorization and content browsing architecture is still pending.

File previews/downloads, verified backup packages, durable transfer jobs, and the new Space mutation workflows remain planned work. See the [v1 plan index](docs/superpowers/plans/2026-08-23-atprotodrive-v1.md) and [Public Files continuation](docs/superpowers/plans/2026-09-19-public-files-continuation.md).

## Prerequisites

- **macOS 15.0+** (Sequoia)
- Xcode with a Swift toolchain that supports the `swift-tools-version` in each sibling’s `Package.swift`.
- Place the [Petrel](https://github.com/joshlacal/Petrel) and [Swan](https://github.com/joshlacal/Swan) checkouts beside `ATProtoDrive`. Xcode resolves them at `../Petrel` and `../Swan`.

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

The live public enumeration smoke test is opt-in: prefix the test command with `TEST_RUNNER_ATPROTODRIVE_LIVE_PUBLIC_SMOKE=1`. It only resolves `bsky.app` and lists up to five public blob identifiers. The legacy `AccountStoreTests` suite contains interactive OAuth and account-persistence tests; it is deliberately excluded from the offline command.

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
