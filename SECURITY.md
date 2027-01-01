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

ATProtoDrive builds against local sibling checkouts of its core AT Protocol, Spaces, OAuth, and Labyrinth encryption repositories alongside locked transitive manifests (`Package.resolved` and `DriveLabyrinth/Cargo.lock`):

- **SwiftPM (`ATProtoDrive.xcodeproj/project.pbxproj`, `Package.resolved`, `Integration/Swan/**/Package.swift`):** `../Petrel` and `../Swan`, pinned to exact 40-character commit SHAs in `.github/sibling-pins.json` for CI checkouts via `.github/scripts/checkout-siblings.sh`, with exact version pins for remote transitive dependencies in `Integration/Swan/Package.swift`.
- **Cargo (`DriveLabyrinth/Cargo.toml`, `DriveLabyrinth/Cargo.lock`, `DriveLabyrinth/deny.toml`):** `../../labyrinth`, `../../catbird-atproto/atproto-spaces`, and `../../Petrel/rust/*`, pinned in `.github/sibling-pins.json` for CI checkouts and guarded by `DriveLabyrinth/deny.toml` (`wildcards = "warn"`, `allow-wildcard-paths = true`, `unknown-git = "deny"`, `unknown-registry = "deny"`).

### Automated CI Security Gates

GitHub Actions (`.github/workflows/ci.yml`) runs on every pull request targeting `main`, on every push to `main`, and on a daily schedule (`0 6 * * *`) with `permissions: { contents: read }` and commit-SHA-pinned actions:

- **Dependency provenance & sibling pin check (`script/verify_dependency_pins.py`, `.github/scripts/check-sibling-pins.py`):** validates `.github/sibling-pins.json`, ensures local sibling references in `project.pbxproj`, `Integration/Swan/**/Package.swift`, and `DriveLabyrinth/Cargo.toml` point only to pinned siblings, rejects Cargo wildcard versions and floating SwiftPM ranges, checks `Cargo.lock` integrity and `deny.toml` policy, and rejects hardcoded sibling SHAs or inline sibling checkouts in workflows.
- **Rust policy & advisory checks:** enforces `cargo deny --manifest-path DriveLabyrinth/Cargo.toml check bans sources` as a hard gate and reports RustSec advisories (`cargo audit --file DriveLabyrinth/Cargo.lock` and `cargo deny check advisories`) without committed advisory suppressions.
- **Release `XCTest` safety gate (`script/verify_release_no_xctest.sh`):** verifies production Swift sources on every PR and verifies compiled Release binaries (`ATProtoDrive`, `ATProtoDriveFileProvider`, `ATProtoDriveSyncAgent`) on macOS CI builds.

### Auditing and Updating Dependencies

When updating any cryptographic or protocol dependency:

1. **Review upstream changes:** Inspect the exact diff in `Petrel`, `Swan`, `labyrinth`, or `catbird-atproto`, paying particular attention to key derivation, AEAD/DNDK-GCM framing, OAuth/DPoP token handling, and `.atdlock` recovery parsing.
2. **Run provenance, advisory, and policy checks:**
   ```bash
   python3 script/verify_dependency_pins.py
   cargo audit --file DriveLabyrinth/Cargo.lock
   cargo deny --manifest-path DriveLabyrinth/Cargo.toml check advisories bans sources
   ```
3. **Verify locked builds, clippy, release safety, Swan integration, and recovery interoperability:**
   ```bash
   cargo test --locked --all-features --manifest-path DriveLabyrinth/Cargo.toml
   cargo clippy --locked --all-targets --all-features --manifest-path DriveLabyrinth/Cargo.toml -- -D warnings
   ./script/verify_release_no_xctest.sh
   bash script/test_swan.sh
   python3 script/test_recovery.py DriveLabyrinth/target/debug/atd-recover <exported-xcresult-attachments-dir>
   ```
4. **Verify deterministic recovery kits (for releases):** Re-run `script/package_recovery.py` with the newly built `atd-recover` binaries and confirm deterministic `SHA256SUMS` output before publishing.
