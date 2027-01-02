# Decisions

## 2026-09-19 · ATProtoDrive · Public Files continuation

Chose: a complete public file inventory browsing increment, using the existing qualified blob index (provisional). The public browser is implemented; canonical Space services and contextual authorization are not. Anonymous public enumeration and record scans can be completed independently without changing those authorities. Payload previews/downloads, backups, durable transfers and Spaces remain separate increments.

Reversible until: integration of this continuation. Override by: redirecting the next increment to the Space service prerequisite in the v1 plan.

Reference scans are explicit, cancellable actions because large public repositories can require many paginated requests. Listing files remains immediately useful and does not imply a complete reference scan or verified payload bytes.

## 2026-09-19 · ATProtoDrive · Current Petrel compatibility

Chose: update legacy Space helper call sites to the currently required split read/write policy fields and `putMember` input. The old member policy applies to both fields; adding a legacy full member sets both read and write. This restores compilation against the sibling dependency while the root Space surface remains read-only. No permissioned requests were made to validate this compatibility mapping.

The resolved package file is refreshed from the current sibling packages: obsolete CryptoSwift, JOSESwift and swift-zlib pins disappear, and zstd 1.5.7 is added. No existing retained dependency version is upgraded. Reversible until integration; override by reverting this consumer compatibility change and pinning a compatible dependency checkout.

The existing recovery index also adopts Swan's current canonical path ordering and individual-entry consumption API. Shared CIDs remain distinct record paths, and out-of-order consumption is rejected. Current SignedCommit initializer ordering is reconciled in test consumers. Verifier and write-pipeline regressions pass; this does not qualify a live Space workflow.

## 2026-09-19 · ATProtoDrive · Inspector layout

Chose: place the existing inspector content in a fixed-width side panel beside the navigation split view (provisional). On the current macOS/Xcode 27 runtime, opening the native SwiftUI inspector repeatedly terminated the app with an AppKit constraint-update exception for both record and file details. Fixing the native inspector width did not resolve it. The ordinary side panel preserves the toolbar toggle and selection while remaining stable during the same fixture interactions.

Reversible until integration. Override by restoring the native inspector after its window constraint behavior is verified on the target runtime. This is a local runtime workaround, not a claim about all macOS versions.

## 2026-10-30 · ATProtoDrive · October 29 Spaces alpha compatibility

Chose: map the two existing create-space options onto the memberspace policy (provisional). "Member List" becomes `com.atproto.memberspace.policy` with no flags set, and "Public" becomes memberspace with `publicRead: true` and `publicWrite: true`. `allowedApps` is omitted, which matches the old open app access. This is the exact conversion the October 29 proposal gives for the old member-list and public policies, so a space created by the app grants the same access as before. Rejected: offering personalspace or managedspace creation, or exposing the new publish flags (feature work the compatibility request rules out). This supersedes the split read/write mapping in the 2026-09-19 compatibility entry.

Chose: treat `PolicyMismatch` from `com.atproto.memberspace.listMembers` as "member list not readable", like an unimplemented method (provisional). An own space governed by a personalspace or managedspace policy then still loads its repositories with no member list, instead of failing the whole detail load. Both the typed Petrel error and the generic XRPC error are recognised. Rejected: deciding from the space type before calling listMembers (the app cannot read a non-owner policy, and the server is the authority on which policy applies).

Chose: reword the compiled detail view's access-denied line to "not found, or you do not have access" (provisional). Under October 29 a refused user receives `SpaceNotFound`, which Petrel already reports as an authorization refusal described as "not found or not authorized". `UserNotAuthorized`, `AppNotAuthorized` and `NotAuthorized` are still handled. Rejected: leaving "You no longer have access", which asserts prior membership the error no longer implies.

Reversible until: integration of `claude/spaces-oct29-20261030`. Override by: reverting that bookmark's ATProtoDrive commit.

## 2026-11-20 · ATProtoDrive · Wire interactive Spaces workspace and Open Space by URI into root browser

Chose: replace the read-only `LegacySpacesCompatibilityView` route in `ContentBrowserView` with `SpacesBrowserView` (provisional), keeping `LegacySpacesCompatibilityProjection` compiling for existing sidebar tests, and wire `.global(.openSpace)` to `OpenSpaceDestinationView`. `SpacesBrowserView` connects the already-migrated November 12 Spaces models and views (`SpaceListModel`, `SpaceDetailView`, `RecordTableView`, `RecordInspectorView`, `CreateSpaceSheet`, `OpenSpaceSheet`, `MemberEditor`, `RecordEditorSheet`), adds `com.atproto.personalspace.policy` creation and `com.atproto.space.getSpace` policy summaries for owned Spaces, and preserves an OAuth "Browse My Records" fallback when whole-Space credential sync is refused (such as `AppNotAuthorized` on an app-restricted Space) while the account has its own `repoRev` in `listSpaces`.

Rejected: leaving the Spaces tab on the dead four-line read-only disclosure stub until the full multi-plan mutation/backup-gate coordinator from Plan 2 is written from scratch, because all November 12 Space CRUD/read/STAR-verification views were already implemented and unit-tested in the repo but unreachable from `ContentBrowserView`.

Reversible until: merge of `agy/atprotodrive-spaces-20261120` or replacement by the full Plan 2 Space coordinator. Override by: reverting the `ContentBrowserView` route back to `LegacySpacesCompatibilityView` or replacing `SpacesBrowserView` when Plan 2 lands.

## 2026-11-20 · ATProtoDrive · Complete v1 account destinations, owner public CRUD, Space policy editing, CID-verified files, verified backups, and durable transfers

Chose: wire all remaining `AccountDestination` routes (`overview`, `privateAppState`, `backups`, `activity`, `serverAndAccount`) in `ContentBrowserView`, inject app-scoped `TransferQueue` and `BackupStore` from `ATProtoDriveApp` (using in-memory/ephemeral temp isolation in fixture and XCTest runs), gate owner-only public record CRUD with CAS (`swapRecord`) strictly to connected-account public routes while keeping opened public repositories read-only, add `updateSpace` policy editing and per-member permission editing in `SpaceDetailView`, add CIDv1 SHA-256 verified anonymous blob previews/downloads, and enforce the Transfer Parking Fence in `AccountStore.removeAccountSafely(did:parkTransfers:)` before Space credential invalidation and OAuth logout (provisional).

Because: all eight sidebar destinations are now live with zero placeholder screens, public/Space/private boundaries remain strictly isolated across transport and storage, `.atprotodrivebackup` packages verify CARv1/STAR integrity directly via existing linked `Petrel` APIs without adding new package product dependencies, and `ServerAndAccountView` restricts account actions strictly to local reconnect and local removal.

Rejected: adding a new `SwanPublicRepository` package product link (absent from `../Swan/Package.swift`), allowing write controls on `.openedPublicRepository` routes even when the DID matches a connected account, or exposing remote account-management mutations (migration, email/handle/password changes, deactivation, or remote deletion).

Reversible until: merge of `agy/atprotodrive-spaces-20261120`. Override by: adjusting destination routing in `ContentBrowserView.swift` or individual subsystem modules before merge.

## 2026-12-16 · ATProtoDrive · Port v1 features to current Spaces and Petrel

Chose: use the current `at:space/` format for new Space addresses and compare parsed Space authorities when filtering backup packages. Preserve the existing conversion for saved or pasted alpha addresses. Use Petrel’s `ATProtocolUnknown` at the repository boundary and traverse `ATProtoData` when scanning nested files. The previous feature branch depends on a removed container type and earlier address format.

Rejected: reverting the main branch’s wire contract or replacing the full record with its convenience display values. Both could lose the current server’s record structure or misclassify a backup.

Reversible until: merge of `codex/drive-v1-current-spaces`. Override by: retaining the old browser and porting individual features in separate changes.

## 2026-12-23 · ATProtoDrive · File workspace and recovery

The [Drive and recovery plan](drive-and-recovery.md) adds a local library and an opt-in personal Drive to the repository browser. A new installation opens a usable local library. An account owner explicitly creates their personal Space before the first upload. Only that account's personal Space can receive a private Drive write. Sharing copies the selected data into a separate, restricted Space. It never relaxes the personal Space policy.

These choices are provisional. Drive stores content-addressed chunks and create-only numbered snapshots in scoped Space records. The current app grant covers Space records. Public blob staging would require a different grant and an additional exposure review. Creating a revision at a deterministic next key also gives two windows or computers a conflict to resolve on a server with no conditional Space update. Chunk storage costs more requests and record overhead. This is an application format, independent of generated Petrel types.

A small static Rust library links the sibling Labyrinth package. Portable backups use its offline v2 code, a Drive-specific key derivation context, and authenticated frames. The v3 chat recovery service needs a server-held share, which would make offline restoration dependent on chat infrastructure. Drive preserves the existing plaintext repository backup option and labels it separately. Personal Space access controls do not promise encryption from the host.

Reversible until the Drive feature merges. To change the design, replace the Drive storage adapter or the versioned archive codec and update the compatibility tests before shipping the format.

## 2026-12-23 · ATProtoDrive · Offline copies and conflicts

The [Drive and recovery plan](drive-and-recovery.md) also covers working without a network connection. The provisional choice is to let a user explicitly keep a complete, writable copy of their personal Drive on this Mac. The copy includes older versions and Trash. It is stored in the app's sandbox under a separate account directory. The user can continue editing after a failed upload and can export an encrypted backup before reconnecting.

Sync compares the last shared snapshot with the local and server versions. Independent edits can merge. A disagreement over an item or its location stops publication and offers to preserve the offline tree in On My Mac before adopting the cloud copy. A silent last-writer-wins policy could discard offline work. Automatically linking the entire On My Mac library would also upload unrelated files without the user selecting them.

Reversible until the Drive feature merges. To change the scope, restrict offline copies to selected folders and preserve the same per-account checks and conflict tests.

## 2026-12-23 · ATProtoDrive · Reviewed Finder updates

A second import of an exported folder can create many duplicates. [Update from Finder](drive-and-recovery.md#bring-in-a-later-export-or-edits-made-in-other-mac-apps) compares local bytes with the selected Drive folder before transferring any changes. The provisional choice is an explicit one-way update with new files checked and new versions unchecked. A missing file is ambiguous after an export or a rename, so it cannot trigger a deletion.

The ordinary import still creates independent copies. A continuously linked Finder folder would require long-lived filesystem access and a policy for reconciling deletions and renames. This choice is reversible until the Drive feature merges. Override it by changing which rows start selected or removing the additional menu action. The stored file format and cloud permissions are unchanged.

## 2026-12-24 · ATProtoDrive · Readers of a shared copy

[Sharing a copy](drive-and-recovery.md#share-and-withdraw-a-copy) lets an owner share one set of current files with multiple readers. The provisional choice is a fresh restricted Space and one read-only membership update for up to 100 distinct accounts, the protocol limit for a single update. A sender can review every resolved identifier before granting access. The app verifies the published catalog, the absence of previous members and the exact permissions returned after the update.

Reusing a Space with previous content could expose earlier records to a new reader. Separate copies per reader would repeat the upload and make it harder to see who has the same copy. The recipient may explicitly save the address in the existing per-account Space list on this Mac. The address does not convey permission. These choices are reversible before the Drive feature merges by restricting the recipient field to one account or removing the address shortcut. The server permissions and archive format require no changes.

## 2026-12-24 · ATProtoDrive · Standalone file recovery

The [offline recovery tool](drive-and-recovery.md#recover-files-without-the-mac-app) gives owners a second way to recover current Drive and Finder files if the original Mac or account is gone. The provisional choice is an optional Rust executable for macOS and Linux. It reuses the exact Labyrinth frame implementation already linked into the app. Its own reader verifies all file data, then publishes current files to a new directory. Previous versions, Trash and repository packages stay in the native recovery workflow.

An app-only reader would require a working Mac. A second encryption implementation could drift away from the app. The tool adds optional dependencies for terminal input, typed JSON, SHA-256, UUID parsing and private staging with an exclusive rename. The app builds with the default feature set. These choices are reversible until merge by dropping the recovery-cli feature, binary and interoperation tests. The version 1 archive needs no change.

## 2026-12-24 · ATProtoDrive · Offline practice restore

[Practice Restore](drive-and-recovery.md#restore-drill) lets someone check the recovery path before trusting it with personal files. The provisional choice is to bundle one small synthetic archive and a five-page guide with the app. The automatic practice code applies exclusively to the resource inside the signed app. Opening another file, even an identical copy, requires an explicit recovery code. The public sample exercises the same verification and restore paths as personal data.

A hosted example would require connectivity during recovery. Automatically seeding the local library would add files before the owner requested a restore. The choice remains reversible until merge by removing the bundled example and its entry in Backups. It changes neither the recovery format nor the generation of unique codes for personal backups.

## 2026-12-24 · ATProtoDrive · Native Finder File Provider and closed-app background sync

Chose: add a replicated File Provider extension (`ATProtoDriveFileProvider.appex`) and an embedded headless `LSUIElement` helper app (`Contents/Helpers/ATProtoDriveSyncAgent.app`) registered via `SMAppService.agent`, backed by a shared App Group container (`$(TeamIdentifierPrefix)blue.catbird.atprotodrive`), shared Keychain access group, and advisory `flock(2)` locks (`DriveCrossProcessLock`) (provisional).

- **Storage and migration:** One-time atomic migration copies an existing pre-App-Group local library into the shared App Group container without overwriting existing shared data or running during XCTest/fixture sessions. `DriveCatalog` v1 and `DriveArchive` v1 / `atd-recover` formats are unchanged.
- **Finder integration:** `My Drive` accounts use per-account on-demand `DriveReplica` synchronization (`SyncMode.onDemand`), hydrating file blocks when opened in Finder while keeping `On My Mac` (`local-drive`) optionally mountable as its own local domain. Deleting from Finder performs a non-destructive move into ATProtoDrive Trash (`finderHiddenTrash` hides permanently trashed items from Finder without destroying recoverability in-app).
- **OS consent gate:** Newly registered third-party macOS File Provider domains start with `userEnabled == false` (`NSFileProviderErrorDomain` `-2011`) until the user enables ATProtoDrive under **System Settings → General → Login Items & Extensions → File Providers**. The app observes `NSFileProviderDomainDidChange`, surfaces amber guidance in the status bar, sync sheet, and menu bar, and never attempts to bypass OS consent.
- **Background sync helper:** Packaged `ATProtoDriveSyncAgent` as an `LSUIElement` `.app` bundle rather than a bare Mach-O executable because macOS AMFI terminates bare tools claiming `keychain-access-groups` without an embedded provisioning profile (exit 137 / `-413`). Added a Menu Bar status extra for quick health checks, manual sync, pause/resume, and Finder shortcuts.

Reversible until: merge of `agy/drive-finder-sync`. Override by: removing the two new targets and shared container entitlements before merging.

## 2026-12-24 · ATProtoDrive · Transparent Labyrinth end-to-end encryption for live My Drive Spaces

Chose: add an opt-in (default-on for new Spaces) Labyrinth v1.1 (`AES-256-DNDK-GCM`) end-to-end encryption layer directly inside `SpaceDriveStorage` (`format: 2`) backed by `blue.catbird.drive.vault/self` and HMAC-SHA256 keyed record identifiers, with zero changes to `DriveCatalog` v1 JSON, `DriveArchive` v1 `.atdlock`, `atd-recover`, or sibling repositories (provisional).

- **Key hierarchy:** Derives two independent 32-byte subkeys via Labyrinth `encoding::kdf` (HKDF-SHA256) from the Drive’s 40-character Labyrinth v2 offline recovery code and a per-Space 16-byte random salt: `enc_key` (`blue.catbird.drive.space.v2.enc|<spaceURI>`) seals payloads with DNDK-GCM and exact AAD; `rkey_mac_key` (`blue.catbird.drive.space.v2.rkey|<spaceURI>`) computes opaque 64-character lowercase hex HMAC-SHA256 record keys for blocks and index chunks so plaintext SHA-256 digests never leak to the Space host.
- **Strict zero-downgrade:** Only an empty `listRecords(collection: "blue.catbird.drive.vault")` means a plaintext (`format: 1`) Space; network/auth errors propagate. Once `vault/self` exists, `format: 1` revisions and plaintext blocks are rejected (`DriveError.invalidData`). Without a valid key in the shared Keychain, reads/writes fail closed with `DriveError.vaultLocked` (mapped to `DriveSyncHealthState.vaultLocked` and `NSFileProviderError.notAuthenticated` for Finder).
- **The host cannot declare a drive unencrypted:** Each Mac records in its Keychain that it has seen a Space encrypted. The record holds no secret and survives **Lock on This Mac** and account removal. If the host later omits `vault/self`, reads and writes stop with `DriveError.vaultMissing`. Trusting an empty listing alone would let the host obtain plaintext from the next upload. A Mac opening the drive for the first time has no such record and still depends on the host's answer. A host can also present an older encrypted revision to a Mac with no local copy.
- **Interrupted upgrades resume:** The same record marks an upgrade in progress. If the connection drops between `vault/self` and the first encrypted revision, the next load on that Mac encrypts the remaining blocks and publishes it. Without that local marker, a plaintext revision beside a vault is still rejected.
- **Shared Keychain & build wiring:** Recovery codes are stored in the shared Keychain access group (`blue.catbird.atprotodrive.vault.v2`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) so `ATProtoDrive.app`, `ATProtoDriveFileProvider.appex`, and `ATProtoDriveSyncAgent.app` all unlock transparently. Extracted `BuildDriveLabyrinth` into a `PBXAggregateTarget` so all three targets link `libdrive_labyrinth.a` after a single Rust build.
- **Upgrade semantics:** Upgrading an existing plaintext Space uploads all encrypted `format: 2` blocks before writing `vault/self` and immediately commits `revision + 1` as an encrypted snapshot. Earlier plaintext records already written to the server may remain on disk until deleted/garbage-collected server-side; the UI discloses this explicitly. Shared copies created via **Share a Copy** remain separate server-readable Spaces.

Reversible until: merge of `agy/drive-finder-sync`. Override by: reverting the second commit on `agy/drive-finder-sync` while keeping Finder integration (`04bcc43b`).

## 2026-12-24 · ATProtoDrive · Storage v3, shared folders and two modes

Chose: the [storage v3 and shared folders design](superpowers/specs/2026-12-24-drive-storage-v3-and-shared-folders-design.md). Each file or folder becomes its own encrypted record, contents go in separate records and blobs, and one `head` record is replaced on every commit. It works in two modes that share one format. Mode 1 needs only each person's account server and is built first. Mode 2 adds an optional service, which anyone can host, for large groups and bulk storage.

- **Confirmed by Josh:** new drives are always encrypted, sharing publishes a record that shows an account uses it (after a notice), and the two modes.
- **Provisional:** the other decisions, D1 to D13, are listed in the design. iroh is one of them: an optional shortcut for downloads between Macs on one network, never a replacement for the server.
- **Tested first:** the commit rule works on Swan and on the reference server. Swan does not free a blob's bytes after the last record using it is deleted, so it needs a fix before deletion saves space there.

Because: today every rename rewrites the whole file list, deleted files never free space, and shared folders can't be edited by more than one person. Rejected: a server of our own for Mode 1, and iroh as the only transport, because two Macs are rarely awake together.

Reversible until: a build that creates v3 drives ships. Existing drives keep today's format until migration, which is a later stage. Override by: changing the design before the [storage engine plan](superpowers/plans/2026-12-24-drive-storage-v3-engine.md) is merged.

## 2026-12-24 · ATProtoDrive · Storage v3 engine: rules the design left open

Chose: the engine described in the [storage engine plan](superpowers/plans/2026-12-24-drive-storage-v3-engine.md), with these additions (provisional). No app screen uses the engine yet.

- **Deleting contents replaces `head`, as every other commit does.** An item may refer only to contents the drive already lists or that arrive in the same change. Otherwise one Mac could restore a file while another deletes its contents.
- **A failed attempt to create a drive can be repeated.** The recovery code is saved before the request. If the request was stored after all, the same code opens that drive.
- **After an unexplained refusal, Drive compares the contents records once and retries.** An interrupted upload may have stored some of them.
- **A busy server gets fewer uploads at once.** Drive starts four. Swan accepts two per account and answers 503 to the rest, so Drive puts those parts back in line and continues with fewer.
- **A contents record lists at most 1,093 blobs.** On a server that accepts only small blobs, a full record would not fit in one batch.
- **Every block of a larger file is read twice, even when its upload is reused.** Otherwise a file rewritten during a save could be stored half old and half new. A large file with one small change takes longer to check, but no longer to upload.
- **Drive checks the policy and the current `head` before it uploads or stores any contents.** This adds a few small requests to each save.
- **Contents never change under their record key.** Saving a version that already landed returns the stored one.
- **While a drive holds items from a newer app version, Drive won't delete contents it can't account for.** Those items may use them. Unused contents stay until the app is updated.

Because: the server gives no usable reason when it refuses a batch, so Drive has to work it out from what is stored. Rejected: deleting contents without a new `head`, which saves one small write but allows the race above.

Reversible until: a build that creates v3 drives ships. Override by: changing `DriveV3Commit.swift`, `DriveV3Store.swift` or `DriveV3Contents.swift` before then.

## 2026-12-24 · ATProtoDrive · Storage v3 in the app, and moving existing drives

Chose: two plans, [storage v3 in the app](superpowers/plans/2026-12-24-drive-storage-v3-app.md) and then [moving existing drives](superpowers/plans/2026-12-24-drive-storage-v3-migration.md) (provisional). The first gives new drives the new format. The second is the only one that touches files people already have, so it starts after the first has been used on two Macs.

- **A save pulls file contents from a source.** Callers used to push blocks first and save the file list afterwards. With v3 that would have needed a second, unencrypted copy of every upload on disk, and progress would have finished before the upload began. The cost is that imports read each file twice.
- **Block lists become optional in the file list.** A v3 drive keeps them in its contents records. The local library, today's cloud drives and backups still store them, with unchanged formats.
- **A large import is saved in groups of whole files.** If it stops, what arrived stays and Drive says how much. Today it is all or nothing.
- **Damaged names, parents and folder loops are repaired for display only.** One bad item can't lock someone out of a drive.
- **If an account has both an old and a new drive, the old one opens** until it says it has moved. During a move the new one is incomplete.
- **Only v3 drives get permanent deletion.** Today's cloud format can't delete, and On My Mac is left for later.

Needs Josh: the live sign-in metadata must list `blob:application/octet-stream` before the app asks for it. That is a production change. Shipping the app first would break every sign-in.

Because: the interface, Finder and backups already share one storage boundary, so changing it once is safer than teaching each of them about v3. Rejected: a staging folder for pushed blocks, for the reasons above. Also rejected: one plan for both stages, because a mistake in moving can cost people files and deserves its own review.

Reversible until: a build that creates v3 drives ships. Override by: changing either plan before it is carried out.

## 2026-12-24 · ATProtoDrive · How the app picks and creates a drive

Chose (provisional):

- **New drives are always encrypted.** The setup screen no longer offers an unencrypted Space. Older drives keep working and can still be encrypted in place.
- **An offline copy of an older drive opens without asking the server which format the account uses.** This keeps it usable offline. The plan for moving existing drives must handle one that was moved on another Mac.
- **Creating a drive checks again for an older one first** and stops if it finds one.
- **An import that stops partway keeps what arrived** and shows how many of the items were saved.

Because: the storage format is encrypted by design, and nobody should end up with two drives by accident. Rejected: a separate record of which drive each account uses, because the shared Keychain already holds that.

Reversible until: a build that creates v3 drives ships. Override by: changing `DriveLocator.swift`, `DriveSpaces.swift` or the setup view in `DriveWorkspace.swift` before then.

## 2026-12-24 · Drive storage v3 app · How a repair after a server restore is ordered
Chose: record everything this Mac has as pending edits to the server's older copy, then move the server's head past
anything this Mac has seen, then sync normally (provisional). Because: an interrupted repair then finishes with the next
sync. Rejected: moving the head and uploading in one operation, because an interruption would make the missing files look
like files deleted on another Mac, and the next sync would remove them here too. A second Mac that still has
a file the repair couldn't recover adds it at its next sync. See the entry on head history below.
Reversible until: the app branch is merged. Override by: changing `DriveV3Storage.repair` in `DriveV3Repair.swift`.

## 2026-12-24 · Drive storage v3 app · How the recovery tool is checked against v3 drives
Chose: the app tests back up a v3 drive held by the test host, and `script/test_recovery.py` restores it with `atd-recover`
and compares every byte (provisional). Because: the backup code needs the whole app, and the Swan client compiles only the
storage files. The Swan test separately checks that every byte survives the server. Rejected: compiling the backup
service into the Swan client. Reversible until: the app branch is merged. Override by: extending `Integration/Swan/Client`.

## 2026-12-24 · Drive storage v3 app · The head records where it came from
Chose: each head carries the start of the last 64 state digests and up to 16 gaps left by repairs, about 1 KB in all
(provisional). Because: the review showed that after a server restore, one Mac's repair made another Mac treat files the
server had lost as deleted, and remove what could be the only copies. A higher number doesn't prove that a head includes
everything before it. A Mac whose last synced state is missing from the history now adds its files instead of applying
deletions. Cost: a file deleted after the restore can come back. Rejected: asking when unusually many files disappear,
because it would also ask after ordinary cleanups and still miss a few lost files. Rejected: a full list of digests,
because it grows forever. Known limit: without a repair, a Mac that was away for more than 64 commits can't tell.
Reversible until: a build that creates v3 drives ships. Afterwards older builds couldn't open newer heads. Override by:
changing `DriveV3History` in `DriveV3Records.swift`.

## 2026-12-24 · Drive storage v3 app · A sync writes down its merge before sending it
Chose: the offline copy stores the merged result and what is about to be sent, then sends it (provisional). Because: a
sync that was cut short could otherwise see its own half-finished work as someone else's edit and report a conflict.
Rejected: ordering the commits so that no step looks odd, because it can't cover a file saved again after the
interruption. Consequence: after a failed sync the offline copy may already show other Macs' changes.
Reversible until: the app branch is merged. Override by: changing `exchange` in `DriveReplica.swift`.

## 2026-12-30 · ATProtoDrive · Personal Files on iOS 18

Chose: A separate DriveMobile Xcode project compiles the existing account, replica, storage and File Provider sources against Petrel. Only an enabled personal account with a matching hashed identifier and an unlocked encrypted drive can serve files. The existing iOS Data Protection Keychain has no macOS file-based store to migrate. Device and simulator builds select separate Rust targets. Hosted Apple jobs use Xcode 27.2 because the pinned Petrel manifest requires Swift 6.4.

Rejected: Copying sync logic, depending on Swan server products, trusting domain metadata on iOS, opening an unencrypted drive, starting a desktop login agent, or falling back to app-private storage when sharing fails.

Reversible until: Registering production identifiers and distributing a signed build. The mobile project does not change the server protocol or migrate Mac data.

Override by: Reviewing [mobile setup and acceptance](mobile-files.md) before changing domain scope, storage, or signing. Keep the existing Mac project and its entitlements independent.

## 2026-12-30 · ATProtoDrive · Preserve the Files location on sign-out

Chose: Wait for Files to acknowledge changes under the root, check the replica before and after locking, then disable access and sign out while retaining the registered location.

Rejected: Removing the domain based on an empty replica pending set. Files may still hold undelivered writes. The iOS SDK lacks the macOS removal mode that preserves dirty data.

Reversible until: A future explicit location removal feature is qualified with concurrent edits and recovery on a signed device.

Override by: Independent storage review and the [offline disconnect acceptance cases](mobile-files.md).

## 2026-12-31 · ATProtoDrive · Retire LegacySpaceURI alpha compatibility shim

Chose: delete `LegacySpaceURI` and require the canonical `at:space/{authorityDID}/{spaceType}/{skey}` URI format across Spaces, identifier resolution, Drive share links, Team Drives, Backups, and archive verification. This supersedes the temporary alpha URI conversion note in the 2026-12-16 decision entry.

- Saved custom Space URIs in `UserDefaults` that fail `SpaceRef(uriString:)` (including unmigrated alpha `at://{spaceDid}/space/...` entries) are pruned on load and the cleaned list is written back.
- Pasted alpha `at://.../space/...` URIs are rejected locally with an error message directing users to `at:space/`, without making network requests.
- Unmigrated alpha backup manifests fail `SpaceRef(uriString:)` during archive verification rather than being rewritten, while account matching in `BackupStore` continues to match on `manifest.did` and `writerDID`.

Rejected: keeping the temporary alpha rewrite shim into beta, which added silent normalization across unrelated subsystems and obscured invalid Space URIs.
