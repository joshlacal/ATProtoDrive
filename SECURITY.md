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

ATProtoDrive builds against commit-pinned remote GitHub revisions of its core AT Protocol, Spaces, OAuth, and Labyrinth encryption repositories alongside locked transitive manifests (`Package.resolved` and `DriveLabyrinth/Cargo.lock`):

- **SwiftPM (`ATProtoDrive.xcodeproj/project.pbxproj`, `Package.resolved`, `Integration/Swan/**/Package.swift`):** `joshlacal/Petrel` and `joshlacal/Swan`.
- **Cargo (`DriveLabyrinth/Cargo.toml`, `DriveLabyrinth/Cargo.lock`, `DriveLabyrinth/deny.toml`):** `joshlacal/labyrinth`, `joshlacal/catbird-atproto`, and `joshlacal/Petrel`.

### Auditing and Updating Dependencies

When updating any cryptographic or protocol dependency:

1. **Review upstream changes:** Inspect the exact diff in `Petrel`, `Swan`, `labyrinth`, or `catbird-atproto`, paying particular attention to key derivation, AEAD/DNDK-GCM framing, OAuth/DPoP token handling, and `.atdlock` recovery parsing.
2. **Run advisory and policy checks:**
   ```bash
   cargo audit --file DriveLabyrinth/Cargo.lock
   cargo deny --manifest-path DriveLabyrinth/Cargo.toml check advisories bans sources
   ```
3. **Verify locked builds, clippy, Swan integration, and recovery interoperability:**
   ```bash
   cargo test --locked --all-features --manifest-path DriveLabyrinth/Cargo.toml
   cargo clippy --locked --all-targets --all-features --manifest-path DriveLabyrinth/Cargo.toml -- -D warnings
   bash script/test_swan.sh
   python3 script/test_recovery.py DriveLabyrinth/target/debug/atd-recover <exported-xcresult-attachments-dir>
   ```
4. **Verify deterministic recovery kits (for releases):** Re-run `script/package_recovery.py` with the newly built `atd-recover` binaries and confirm deterministic `SHA256SUMS` output before publishing.
