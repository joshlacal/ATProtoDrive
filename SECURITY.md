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

ATProtoDrive builds by default against commit-pinned remote GitHub revisions of its core AT Protocol, Spaces, OAuth, and Labyrinth encryption repositories alongside locked transitive manifests (`Package.resolved` and `DriveLabyrinth/Cargo.lock`), so clean standalone checkouts resolve deterministically without sibling directories on disk:

- **SwiftPM (`ATProtoDrive.xcodeproj/project.pbxproj`, `Package.resolved`, `Integration/Swan/**/Package.swift`):** `ATProtoDrive.xcodeproj` pins `joshlacal/Petrel` by 40-character Git commit revision (standalone without `Swan`), while `Integration/Swan/Package.swift` preserves the separate `joshlacal/Swan` integration graph with exact version pins for transitive dependencies such as `apple/swift-log`.
- **Cargo (`DriveLabyrinth/Cargo.toml`, `DriveLabyrinth/Cargo.lock`, `DriveLabyrinth/deny.toml`):** `joshlacal/labyrinth`, `joshlacal/catbird-atproto`, and `joshlacal/Petrel` pinned by 40-character Git commit revision, with `wildcards = "deny"` and explicit `allow-git` source allowlisting in `DriveLabyrinth/deny.toml`.

### Opt-In Local Multi-Repository Overrides

For simultaneous local development across sibling checkouts (`../Petrel`, `../Swan`, `../labyrinth`, `../catbird-atproto`), use untracked, gitignored local overrides rather than editing committed manifests:

- **Cargo:** copy `DriveLabyrinth/.cargo/config.toml.local.example` to `DriveLabyrinth/.cargo/config.toml` (gitignored) and uncomment the `[patch]` entries for the local sibling repositories you are editing. Remove `DriveLabyrinth/.cargo/config.toml` before opening a pull request; CI rejects committed local override files.
- **Xcode / SwiftPM:** use a local untracked `*.local.xcworkspace` or temporary Xcode package override during iteration, and revert before committing so `project.pbxproj` and `Package.resolved` stay pinned to upstream Git revisions.

### Automated CI Security Gates

GitHub Actions (`.github/workflows/ci.yml`) runs on every pull request targeting `main`, on every push to `main`, and on a daily schedule (for newly published RustSec advisories) with least-privilege `contents: read` permissions and commit-SHA-pinned actions:

- **Dependency provenance & manifest pin check (`script/verify_dependency_pins.py`):** rejects relative sibling path dependencies, floating SwiftPM version ranges, wildcard Cargo dependencies, unpinned Git references, missing `source` entries in `DriveLabyrinth/Cargo.lock`, weakened `deny.toml` policies, conflicting `Swan` references in the app's Xcode graph, and tracked local override files.
- **Rust policy & advisory checks:** enforces `cargo deny --manifest-path DriveLabyrinth/Cargo.toml check bans sources` (with `wildcards = "deny"`) and reports RustSec advisories via `cargo audit --file DriveLabyrinth/Cargo.lock` and `cargo deny check advisories` without committed advisory suppressions.
- **Locked Rust verification:** runs `cargo fmt --check`, `cargo clippy --locked --all-targets --all-features -- -D warnings`, `cargo test --locked --all-features`, and verifies `atd-recover` against `Practice.atdlock`.
- **Release `XCTest` safety gate (`script/verify_release_no_xctest.sh`):** verifies production Swift sources on every PR and verifies compiled Release binaries (`ATProtoDrive`, `ATProtoDriveFileProvider`, `ATProtoDriveSyncAgent`) on macOS CI builds.

### Auditing and Updating Dependencies

When updating any cryptographic or protocol dependency:

1. **Review upstream changes:** Inspect the exact diff in `Petrel`, `Swan`, `labyrinth`, or `catbird-atproto`, paying particular attention to key derivation, AEAD/DNDK-GCM framing, OAuth/DPoP token handling, and `.atdlock` recovery parsing.
2. **Update pinned revisions and lockfiles:** Push the reviewed upstream commit, update the 40-character commit SHA in `DriveLabyrinth/Cargo.toml`, `ATProtoDrive.xcodeproj/project.pbxproj`, and `Integration/Swan/**/Package.swift` as applicable, and regenerate `DriveLabyrinth/Cargo.lock` / `Package.resolved`.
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
