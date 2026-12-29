# AGENTS.md (`ATProtoDrive`)

Canonical instructions for coding agents working in `ATProtoDrive` (`CLAUDE.md` imports this file). Global operating rules: `~/Developer/AGENTS.md`.

## Overview

`ATProtoDrive` is a native macOS 15.0+ (SwiftUI/AppKit + Rust FFI) file manager and repository browser for local files (**On My Mac**), public AT Protocol repositories (**Public Records** & **Public Files**), and permissioned AT Protocol Spaces (**My Drive**), with transparent end-to-end encryption (`format: 2` DNDK-GCM), Finder File Provider integration + `SMAppService` background sync, portable `.atdlock` / `.atprotodrivebackup` verified backups, and the standalone `atd-recover` offline recovery CLI.

## Dependencies & Local Overrides

Clean checkouts resolve all Swift and Rust dependencies from commit-pinned GitHub revisions without sibling directories:
- `Petrel` (`https://github.com/joshlacal/Petrel.git`, Swift ATProto SDK + `PetrelGroups` for the app, plus `rust/` crates used by the Rust bridge)
- `Swan` (`https://github.com/joshlacal/Swan.git`, used in the separate `Integration/Swan` server integration graph)
- `labyrinth` (`https://github.com/joshlacal/labyrinth.git`, Rust Partridge/Labyrinth encryption engine, built via `script/build_labyrinth.sh` with `--locked`)
- `catbird-atproto` (`https://github.com/joshlacal/catbird-atproto.git`, `atproto-spaces`)

For simultaneous multi-repository edits, use opt-in untracked local overrides (`DriveLabyrinth/.cargo/config.toml` copied from `DriveLabyrinth/.cargo/config.toml.local.example`, or a local untracked `*.local.xcworkspace` / Xcode package override) as documented in `README.md` and `SECURITY.md`.

## Build, Verify & Test Commands

Export `CTL_AGENT` first and wrap Xcode/Swift builds in `ctl run --slot xcode -- <cmd>` (pass `CTL_AGENT="$CTL_AGENT"` to direct `xcodebuild` invocations so `script/build_labyrinth.sh` also coordinates its Cargo slot):

```bash
export CTL_AGENT="${CTL_AGENT:-agent-atprotodrive}"

# Scripted build & verification (live, drive-fixture, or offline sample-repo fixture)
~/.cargo/bin/ctl run --slot xcode -- ./script/build_and_run.sh --verify
~/.cargo/bin/ctl run --slot xcode -- ./script/build_and_run.sh --drive-fixture --verify
ATD_CODE_SIGNING_ALLOWED=NO ~/.cargo/bin/ctl run --slot xcode -- ./script/build_and_run.sh --fixture --verify

# Direct macOS build (-skipMacroValidation avoids interactive macro prompts)
~/.cargo/bin/ctl run --slot xcode -- xcodebuild -project ATProtoDrive.xcodeproj \
  -scheme ATProtoDrive -destination 'platform=macOS' -skipMacroValidation \
  CTL_AGENT="$CTL_AGENT" build

# Offline unit & Public Files regression tests
~/.cargo/bin/ctl run --slot xcode -- xcodebuild test -project ATProtoDrive.xcodeproj \
  -scheme ATProtoDrive -destination 'platform=macOS' -skipMacroValidation \
  CTL_AGENT="$CTL_AGENT"
```

Opt-in live tests: `TEST_RUNNER_ATPROTODRIVE_LIVE_PUBLIC_SMOKE=1` (read-only `bsky.app` enumeration) and `TEST_RUNNER_ATPROTODRIVE_RUN_LIVE_OAUTH=1` (requires signed test host).

## Key Architectural & Safety Invariants

- **Dual OAuth metadata negotiation (`AccountStore`):** Attempts `AuthMode.cab` (`https://atprotodrive.catbird.blue/oauth-client-metadata.json`, redirect `blue.catbird.atprotodrive:/callback`) first and falls back to `AuthMode.publicOAuth` (`public-client-metadata.json`) for PDSes requiring native `token_endpoint_auth_method: "none"`, persisting the negotiated mode per account.
- **Public Files & Transfers integrity:** Every downloaded blob verifies CIDv1 SHA-256 digests before delivery; account removal fences and parks in-flight transfers for that exact DID; relaunch normalizes unfinished transfers to `interrupted`.
- **Spaces schema ownership:** Vendored Spaces Lexicons and generated Swift bindings live in `Petrel` — never hand-edit generated types.
- **VCS & file safety:** `jj` is the sole history writer (`jj new` immediately after committing); move superseded files to `_trash/` rather than deleting; log provisional design decisions in [docs/DECISIONS.md](docs/DECISIONS.md).
