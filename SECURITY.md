# Security Policy

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities in ATProtoDrive, its File Provider extension, its Sync Agent, or `atd-recover`.

Instead, report vulnerabilities privately through **GitHub Private Vulnerability Reporting** (Security Advisories) on this repository:

- <https://github.com/joshlacal/ATProtoDrive/security/advisories/new>

If you cannot access GitHub Security Advisories, contact the repository maintainer directly via the profile contact details listed on <https://github.com/joshlacal> and reference `ATProtoDrive Security`.

### What to Include

- Affected component (`ATProtoDrive`, `ATProtoDriveFileProvider`, `ATProtoDriveSyncAgent`, `DriveLabyrinth`, or `atd-recover`) and commit SHA or release version.
- Steps to reproduce or a minimal proof of concept (without including private user data or real recovery codes).
- Impact assessment (for example, confidentiality of encrypted `.atdlock` backups or Space vaults, OAuth/DPoP session handling, or supply-chain integrity).

### Response Timelines

- **Acknowledgment:** within 48 hours of receipt.
- **Initial triage and severity assessment:** within 5 business days.
- **Remediation and coordinated disclosure:** critical and high-severity issues are prioritized for immediate patching; we coordinate disclosure timelines with the reporter once a fix is verified and released.

## Supported Versions

| Component / Platform | Supported |
| --- | --- |
| `ATProtoDrive` (`main` / latest release) | Yes |
| `atd-recover` (`main` / latest release) | Yes |
| macOS 15.0+ (Sequoia) | Yes |
| Earlier macOS releases or unpinned forks | No |

## Cryptographic & Supply-Chain Dependency Updates

ATProtoDrive pins its core AT Protocol, Spaces, OAuth, and Labyrinth encryption dependencies to immutable 40-character Git commit SHAs alongside locked transitive manifests (`Package.resolved` and `DriveLabyrinth/Cargo.lock`):

- **Xcode SwiftPM siblings (`.github/sibling-pins.json`, `ATProtoDrive.xcodeproj/project.pbxproj`, `Package.resolved`):** `ATProtoDrive.xcodeproj` retains the tested local sibling references (`../Petrel` and `../Swan`) while `.github/sibling-pins.json` pins their exact 40-character commit SHAs for reproducible checkouts via `.github/scripts/checkout-siblings.sh` (used by macOS CI).
- **Swan integration SwiftPM (`Integration/Swan/**/Package.swift`):** `Integration/Swan/Package.swift` and `Integration/Swan/Client/Package.swift` pin `joshlacal/Swan` and `joshlacal/Petrel` by 40-character Git commit revision with exact version pins for transitive dependencies such as `apple/swift-log`.
- **Cargo (`DriveLabyrinth/Cargo.toml`, `DriveLabyrinth/Cargo.lock`, `DriveLabyrinth/deny.toml`):** `joshlacal/labyrinth`, `joshlacal/catbird-atproto`, and `joshlacal/Petrel` are pinned by 40-character Git commit revision so Linux and macOS Rust builds resolve standalone without sibling directories, with `wildcards = "deny"` and explicit `allow-git` source allowlisting in `DriveLabyrinth/deny.toml`.

### Opt-In Local Multi-Repository Overrides

- **Cargo:** copy `DriveLabyrinth/.cargo/config.toml.local.example` to `DriveLabyrinth/.cargo/config.toml` (gitignored) and uncomment the `[patch]` entries for the local sibling repositories (`../labyrinth`, `../catbird-atproto`, `../Petrel`) you are editing. Remove `DriveLabyrinth/.cargo/config.toml` before opening a pull request; CI rejects committed local override files.
- **Xcode / SwiftPM:** edit local `../Petrel` or `../Swan` checkouts directly during iteration, then push reviewed commits and update `.github/sibling-pins.json` (and `Package.resolved` / `Integration/Swan/**/Package.swift` as applicable) on the pull request.

### Automated CI Security Gates

GitHub Actions (`.github/workflows/ci.yml`) runs on every pull request targeting `main`, on every push to `main`, and on a daily schedule (for newly published RustSec advisories) with least-privilege `contents: read` permissions and commit-SHA-pinned actions:

- **Dependency provenance & sibling pin check (`script/verify_dependency_pins.py`):** validates `.github/sibling-pins.json` against every `XCLocalSwiftPackageReference` in `ATProtoDrive.xcodeproj/project.pbxproj`, checks cross-manifest SHA consistency, rejects hardcoded sibling SHAs or inline sibling checkouts in workflows, rejects relative path dependencies and wildcard versions in `DriveLabyrinth/Cargo.toml`, rejects floating SwiftPM ranges in `Integration/Swan/**/Package.swift`, requires explicit `source` entries in `DriveLabyrinth/Cargo.lock`, verifies `deny.toml` policies, and rejects tracked local override files.
- **Rust policy & advisory checks:** enforces `cargo deny --manifest-path DriveLabyrinth/Cargo.toml check bans sources` (with `wildcards = "deny"`) and reports RustSec advisories via `cargo audit --file DriveLabyrinth/Cargo.lock` and `cargo deny check advisories` without committed advisory suppressions.
- **Locked Rust verification:** runs `cargo fmt --check`, `cargo clippy --locked --all-targets --all-features -- -D warnings`, `cargo test --locked --all-features`, and verifies `atd-recover` against `Practice.atdlock`.
- **Release `XCTest` safety gate (`script/verify_release_no_xctest.sh`):** verifies production Swift sources on every PR and verifies compiled Release binaries (`ATProtoDrive`, `ATProtoDriveFileProvider`, `ATProtoDriveSyncAgent`) on macOS CI builds.

### Auditing and Updating Dependencies

When updating any cryptographic or protocol dependency:

1. **Review upstream changes:** Inspect the exact diff in `Petrel`, `Swan`, `labyrinth`, or `catbird-atproto`, paying particular attention to key derivation, AEAD/DNDK-GCM framing, OAuth/DPoP token handling, and `.atdlock` recovery parsing.
2. **Update pinned revisions and lockfiles:** Push the reviewed upstream commit, update the 40-character commit SHA in `.github/sibling-pins.json`, `DriveLabyrinth/Cargo.toml`, and `Integration/Swan/**/Package.swift` as applicable, and regenerate `DriveLabyrinth/Cargo.lock` / `Package.resolved`.
3. **Run provenance, advisory, and policy checks:**
   ```bash
   python3 script/verify_dependency_pins.py
   cargo audit --file DriveLabyrinth/Cargo.lock
   cargo deny --manifest-path DriveLabyrinth/Cargo.toml check advisories bans sources
   ```
4. **Verify locked builds, clippy, release safety, Swan integration, and recovery interoperability:**
   ```bash
   cargo test --locked --all-features --manifest-path DriveLabyrinth/Cargo.toml
   cargo clippy --locked --all-targets --all-features --manifest-path DriveLabyrinth/Cargo.toml -- -D warnings
   ./script/verify_release_no_xctest.sh
   bash script/test_swan.sh
   python3 script/test_recovery.py DriveLabyrinth/target/debug/atd-recover <exported-xcresult-attachments-dir>
   ```
5. **Verify deterministic recovery kits (for releases):** Re-run `script/package_recovery.py` with the newly built `atd-recover` binaries and confirm deterministic `SHA256SUMS` output before publishing.
