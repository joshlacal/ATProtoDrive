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

ATProtoDrive pins its core AT Protocol, Spaces, OAuth, and Labyrinth encryption dependencies to immutable 40-character git commit SHAs across both SwiftPM and Cargo:

- **SwiftPM (`ATProtoDrive.xcodeproj/project.pbxproj`, `Package.resolved`, `Integration/Swan/**/Package.swift`):** `Petrel` and `Swan`.
- **Cargo (`DriveLabyrinth/Cargo.toml`, `DriveLabyrinth/Cargo.lock`, `DriveLabyrinth/deny.toml`):** `labyrinth`, `labyrinth-protocol`, `atproto-spaces`, `petrel-core`, `petrel-api`, `petrel-atproto`, `petrel-crypto`, `petrel-oauth-scopes`, and `petrel-spaces`.

### Auditing and Bumping Pinned Dependencies

When updating any pinned cryptographic or protocol dependency:

1. **Review upstream changes:** Inspect the exact git diff between the currently pinned commit SHA and the target upstream commit in `Petrel`, `Swan`, `labyrinth`, or `catbird-atproto`, paying particular attention to key derivation, AEAD/DNDK-GCM framing, OAuth/DPoP token handling, and `.atdlock` recovery parsing.
2. **Update pinned SHAs:**
   - Update the 40-character `revision` in `ATProtoDrive.xcodeproj/project.pbxproj` (and `Integration/Swan/Package.swift` / `Integration/Swan/Client/Package.swift` as applicable), then refresh `ATProtoDrive.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`.
   - Update the 40-character `rev` in `DriveLabyrinth/Cargo.toml`, then regenerate `DriveLabyrinth/Cargo.lock`.
3. **Run automated supply-chain and advisory gates:**
   ```bash
   python3 script/check_supply_chain.py
   cargo audit --file DriveLabyrinth/Cargo.lock
   cargo deny --manifest-path DriveLabyrinth/Cargo.toml check advisories bans sources
   ```
4. **Verify locked builds and recovery interoperability:**
   ```bash
   cargo build --locked --manifest-path DriveLabyrinth/Cargo.toml
   cargo build --locked --features recovery-cli --manifest-path DriveLabyrinth/Cargo.toml
   cargo test --locked --features recovery-cli --manifest-path DriveLabyrinth/Cargo.toml
   python3 script/test_recovery.py DriveLabyrinth/target/debug/atd-recover ATProtoDrive/Support/Recovery/Practice.atdlock
   ```
5. **Verify deterministic recovery kits (for releases):** Re-run `script/package_recovery.py` with the newly built `atd-recover` binaries and confirm deterministic `SHA256SUMS` output before publishing.
