# ATProtoDrive in Files

DriveMobile is an iOS 18 and iPadOS 18 host for an existing encrypted personal drive. It embeds the replicated File Provider used on the Mac and lets Files handle browsing and editing. The app handles sign-in, unlock, registration, sync status and disconnect. Device signing and a two-client round trip must pass before distribution.

## Build and exercise offline

Use the four adjacent repositories at the revisions in [sibling pins](../.github/sibling-pins.json). The mobile graph links Petrel and the locked DriveLabyrinth Rust bridge. Petrel provides the client, account and Spaces types. The mobile project omits the Mac repository browser, SwanSpaces, the Swan daemon and the login agent. The Mac project still uses its original dependencies.

Use Xcode 27.2 with Swift 6.4 and the installed Rust targets for your architecture. On an ARM Mac these are `aarch64-apple-ios` and `aarch64-apple-ios-sim`. Intel simulators require `x86_64-apple-ios`. On a coordinated Mac, set CTL_AGENT and SIM_UDID to your agent and owned simulator before running the following commands from this repository.

```bash
args=(-project DriveMobile.xcodeproj -scheme DriveMobile -derivedDataPath .build/Mobile -skipMacroValidation -disableAutomaticPackageResolution)
ctl run --slot xcode -- xcodebuild "${args[@]}" CTL_AGENT="$CTL_AGENT" \
  -destination "platform=iOS Simulator,id=${SIM_UDID:?}" -parallel-testing-enabled NO test
ctl run --slot xcode -- xcodebuild "${args[@]}" CTL_AGENT="$CTL_AGENT" \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
python3 script/verify_mobile.py .build/Mobile
```

The verifier checks embedding, matching configuration, deployment target, binary platform and Rust archive platform. An unsigned device build cannot establish an entitlement grant. Simulator CI uses a synthetic shared Keychain group. Never use that override on hardware.

## Signing and account boundaries

Both targets require the same registered App Group (`DRIVE_GROUP`, default `group.blue.catbird.atprotodrive`) and Keychain group (`DRIVE_KEYCHAIN`, default `$(AppIdentifierPrefix)blue.catbird.atprotodrive.shared`). The proposed bundle identifiers are `blue.catbird.atprotodrive.mobile` and its child `.DriveFiles`. Validate both signed entitlements against approved profiles. Configuration alone does not register any identifiers. OAuth uses the existing confidential-backend and public client modes with the existing custom URL callback. Use the initiating window of the foreground scene.

An account must exist exactly once in the shared registry and be enabled before Files can read its replica. Local and team domains are excluded. Changes use the same catalogue, history anchors, remote versions, journal and cross-process locks as Finder. The extension retries from callbacks and network changes while alive. Opening the app or pulling to refresh resumes eligible mounted drives. iOS may suspend either process. There is no guarantee of continuous polling, scheduled delivery or server push.

## Locking and local copies

Vault entries are available only while unlocked and stay on the device. The app clears its cached sessions on loss of protected data. Explicit lock removes recovery codes for both personal drive formats and invalidates the cached session. New provider reads check the registry and vault. Keep the recovery code on another trusted device before locking.

The offline replica can contain plaintext blocks, filenames and pending edits. Private directories and staged files use iOS file protection. Fetches stream into protected temporary files, clean up failures and hand successful URLs to Files. [Apple's replicated provider](https://developer.apple.com/documentation/fileprovider/replicated-file-provider-extension) manages materialized copies. Locking cannot revoke a copy already open, exported or cached by Files or another app. Close editors and sync before disconnecting. The app waits for Files to deliver changes below the root while account access is still enabled. A failed delivery, missing manager, missing mounted replica, registration mismatch or pending edit prevents sign-out. It checks the replica again after locking. A lock failure or a change during locking may require another unlock, but the account stays connected.

A root delivery barrier cannot exclude later writes. The app therefore leaves the Files location registered when signing out. It disables the account in the shared registry and keeps the offline replica. New provider reads fail until the same account signs in again, unlocks and chooses Add to Files. The retained location and files previously opened elsewhere may remain visible. iOS does not support the Mac option to preserve dirty data during domain removal.

## Required device acceptance

1. Use one approved disposable account on a Mac and a signed iPhone. Create a synthetic encrypted file on the Mac. Record the revision, size and SHA-256 locally. Never collect tokens, recovery codes or document contents in logs.
2. Sign in on iPhone, enter the recovery code, choose Add to Files, then enable ATProtoDrive under Browse → More → Edit. Check the displayed account and exact bytes from another document editor.
3. Save one edit. Confirm one new Mac revision, the expected digest and no duplicate writes after a retry. Check that remotely stored records and blobs contain no plaintext marker. Repeat with rename, move, trash and restore.
4. Edit offline, close the editor, restart the extension and host, then reconnect. Check that the pending edit survives, uploads once and converges. Test simultaneous Mac changes and cancellation of a large transfer. Measure peak memory on the phone.
5. Lock the device and drive separately. Verify new fetches fail while locked, then unlock and verify access returns. Check retained system copies separately. While offline, save an in-place edit and immediately choose Disconnect before delivery. Repeat with a newly created file and with a save racing the delivery barrier. Verify refusal leaves the account and location enabled on delivery failure or pending edits. Reconnect and verify exact bytes and one write for each edit. After a clean sign-out, relaunch and confirm the retained location cannot fetch new content. Sign in to the same account, unlock and re-enable Files. Check for late edits and verify they sync exactly once.
6. Require independent review, Mac regression, Swan integration and all hosted checks on the exact proposed revision. See the [decision log](DECISIONS.md).
