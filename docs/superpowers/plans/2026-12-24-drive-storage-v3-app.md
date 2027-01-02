# Drive Storage v3 in the App Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every new My Drive uses storage v3 in the app, in Finder and in the background helper, with permanent deletion, version cleanup, pausing at server limits and repair.

**Architecture:** `DriveStorage` stays the boundary between the app and any place files are kept. Two things change in it. A commit now pulls file contents from a source, where callers used to push blocks first, and block lists are read on request. `DriveV3Storage` puts the finished engine behind that boundary by comparing the catalog it last returned with the one it is given. `DriveReplica` keeps its three-way merge and gains deletions.

**Tech Stack:** Swift 6, SwiftUI, File Provider, Swift Testing, Petrel, Swan.

**Spec:** [Drive storage v3 and shared folders](../specs/2026-12-24-drive-storage-v3-and-shared-folders-design.md), sections 6.4 to 6.8 and 11. This is the rest of its stage 1.

**Builds on:** the [storage engine](2026-12-24-drive-storage-v3-engine.md), merged at `24e5b30f`.

**Followed by:** [moving existing drives](2026-12-24-drive-storage-v3-migration.md). Until that plan is done, a drive made by an earlier version keeps today's format and behaves as it does now.

## Global Constraints

- New Space: `at:space/<did>/blue.catbird.drive.library/main`. The current one ends in `/self`. This plan never writes to a `/self` Space in a new way, and never deletes one.
- New drives are always encrypted. The unencrypted option leaves the setup screen.
- These formats don't change: the local library's `catalog.json`, today's cloud records, and `.atdlock` backups. The existing `atd-recover` must restore a backup of a v3 drive byte for byte.
- `DriveStorage` stays the only thing the interface, Finder and backups know about.
- Sign-in permission, exactly: `atproto space:*?authority=*&collection=*&manage=create&manage=update&manage=delete blob:application/octet-stream`.
- **Release gate:** the app must not ask for that permission until both live metadata documents list it (Task 7). A server refuses a sign-in that asks for more than its metadata allows, so shipping in the wrong order breaks every sign-in.
- Trash is emptied only when the person asks. Permanent deletion works on trashed items only, after a confirmation. Finder's Delete still means Drive's Trash.
- A file keeps at most 500 versions. The current version can't be removed.
- Never log names, contents, keys or recovery codes.
- Storage files are used by the app, `ATProtoDriveFileProvider`, `ATProtoDriveSyncAgent`, `ATProtoDriveTests`, and `Integration/Swan/Client` via the local `Packages/DriveCore` SwiftPM library package. Add new headless storage files under `Packages/DriveCore/Sources/DriveCore/` so all targets and the Swan integration harness pick them up automatically without editing `project.pbxproj` or `script/test_swan.sh`. Test files join `ATProtoDriveTests`.
- Builds and tests run through `ctl run --slot xcode|cargo -- …`. Commit with `jj commit <paths> -m …`, never with Git.

**Test command** used below, with `<Suite>` replaced. Every task ends with the whole app suite, which is the same command without `-only-testing`.

```bash
ctl run --slot xcode -- xcodebuild test -project ATProtoDrive.xcodeproj -scheme ATProtoDrive -destination 'platform=macOS' -derivedDataPath .build/DerivedData -skipMacroValidation -only-testing:ATProtoDriveTests/<Suite>
```

## Review Focus

1. **A sync's answer is lost after some of its items were saved.** The next sync must finish the rest, with no conflict and no second copy. (Task 6)
2. **Another Mac saves halfway through a large import.** What was already saved stays, nothing is saved twice, and the person is told how much arrived. (Tasks 4 and 8)
3. **Someone deletes one of two copies made with Duplicate.** Both copies use the same stored contents, so the other must still open. (Task 4)
4. **An account connected before this version saves a large file.** Drive asks them to reconnect and keeps the edit. (Task 7)
5. **The server hides a drive this Mac has opened before.** Drive must stop. It must never show the setup screen, which would create a second drive. (Task 8)

## New files

All are under `ATProtoDrive/Drive/V3/` unless a task says otherwise.

| File | Responsibility |
|---|---|
| `DriveV3Catalog.swift` | Turns engine state into a `DriveCatalog`, and two catalogs into changes |
| `DriveV3Storage.swift` | `DriveStorage` over the engine |
| `DriveV3StateFile.swift` | Remembers the last verified server state on disk |
| `DriveV3PacedHost.swift` | Waits out server limits |
| `DriveV3Repair.swift` | Works out and commits a repair |
| `../DriveMerge.swift` | Merging with deletions |
| `../DriveLocator.swift` | Decides which drive an account has |
| `../DriveCleanup.swift` | Empties Trash, removes versions, frees local space |

---

### Task 1: Contents are pulled, and block lists are optional

Nothing a person can see changes. Existing suites must pass with edits only to call signatures.

**Files:**
- Modify: `Drive/DriveCatalog.swift`, `DriveStorage.swift`, `DriveFiles.swift`, `DriveReplica.swift`, `SpaceDriveStorage.swift`, `DriveArchive.swift`, `DriveArchiveStorage.swift`, `DriveFinderUpdate.swift`, `DriveUsage.swift`, `DriveThumbnails.swift`, `DriveBrowser.swift`, `DriveSample.swift`; `Finder/DriveFileProviderEngine.swift`, `Finder/DriveFileProviderItem.swift`; `Integration/Swan/Client/DriveRoundTrip.swift`
- Test: `ATProtoDriveTests/DriveBlockListTests.swift`

**Interfaces, produced:**

```swift
struct DriveVersion: Codable, Hashable, Identifiable, Sendable {
    let id: UUID; let date: Date; let size: Int64
    /// Nil when the storage keeps the list. Ask it with `blocks(of:)`.
    let blocks: [String]?
    /// A version with the same contents, for storage that can reuse them. Not part of equality or hashing.
    let copyOf: UUID?
    var blockCount: Int { get }                       // from `size`
}
struct DriveBlock: Sendable { let key: String; let size: Int; let version: DriveVersion; let index: Int }

protocol DriveReadable: Sendable {
    func blocks(of version: DriveVersion) async throws -> [String]     // default: version.blocks, else .invalidBlock
    func get(_ block: DriveBlock) async throws -> Data
}
extension DriveReadable {
    func verified(_ block: DriveBlock) async throws -> Data            // checks size and digest
    func listed(_ catalog: DriveCatalog) async throws -> DriveCatalog  // every list filled in, every copyOf nil
}
protocol DriveStorage: DriveReadable {
    /// The Space address of a v3 drive, otherwise nil.
    var v3Space: String? { get }                                       // default nil
    func load() async throws -> DriveCatalog
    /// Stores the contents of versions that `before` lacks, reading them from `source`, then the catalog.
    /// Returns exactly what the next `load()` returns.
    func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                progress: @escaping DriveProgress) async throws -> DriveCatalog
}
extension DriveStorage {
    func save(_ draft: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable = DriveNoContents(),
              progress: @escaping DriveProgress = { _, _ in }) async throws -> DriveCatalog
}
extension DriveCatalog {
    func blocks() throws -> [String: DriveBlock]      // replaces blockSizes(). .invalidData if a list is missing
    func unlisted() -> DriveCatalog
}
```

- [ ] **Step 1: Write the failing tests** in suite `DriveBlockListTests`:
  - `anOldCatalogKeepsItsExactBytes`: a fixture written by today's encoder, stored as a literal string, decodes and encodes to the same bytes.
  - `aCatalogWithoutListsCannotBeWritten`: `encoded()` throws `.invalidData` for a non-empty file with `blocks == nil`. An empty file encodes `"blocks":[]`.
  - `aCommitStoresOnlyNewContents`: a recording storage sees two blocks for a changed two-block file, and none for a rename.
  - `aCommitReturnsWhatLoadReturns`: for `DiskDriveStorage` and an in-memory `SpaceDriveStorage`.
  - `aFileChangedDuringImportIsRefused`: rewriting the file between the hashing read and the upload read throws `.fileChanged`, and the catalog is unchanged.
  - `restoringAnUnlistedVersionRemembersItsSource`: `restoreVersion` sets `copyOf` when the old version has no list, and copies the list otherwise.
  - `finderItemVersionsStayTheSame`: `DriveFileProviderItem`'s content version for a listed two-block file equals the literal `<id>:<size>:2`, so Finder doesn't download existing files again.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Change the protocol and the three existing storages.** `put(_:key:)` leaves the protocol and stays as a method on `DiskDriveStorage`, `SpaceDriveStorage` and `DriveReplica`, where `commit` calls it for each new block. `DiskDriveStorage` and `DriveReplica` also keep `commit(_:replacing:waitForLock:)`, which Finder uses after storing its blocks. Limits in `validate()` use `blockCount`, and the 400,000-block total applies only when lists are present.
- [ ] **Step 4: Change the callers.**
  - `importItems` builds its catalog with `comparison`'s index of the chosen files, then saves with that index as the source. Each file is read twice, also for On My Mac.
  - `text` uses a small in-memory source. `DriveCopy.transfer`, `preserveAndRefresh`, `DriveFinderUpdate.apply` and sharing pass their existing source. `apply` rechecks its files after the commit's last read and before the catalog is written, by wrapping the source.
  - `transfer`, the archive writer and Finder comparison call `listed(_:)` first.
  - `exportToDrive` checks its upload after saving by reading every block back. On a mismatch it moves the file to Drive's Trash and throws `.invalidArchive`.
  - Thumbnails are cached by version ID. `DriveUsage.distinctBytes` becomes optional, and its row is hidden when nil.
- [ ] **Step 5: Run the whole app suite and `script/test_swan.sh`.** Expected: both pass.
- [ ] **Step 6: Commit** as `ATProtoDrive: Pull contents when saving a drive`.

---

### Task 2: Catalogs from v3 state, and changes between them

**Files:**
- Create: `DriveV3Catalog.swift`
- Test: `ATProtoDriveTests/DriveV3CatalogTests.swift`

**Interfaces:**
- Consumes: `DriveV3State`, `DriveV3Item`, `DriveV3Version`, `DriveV3Edits`.
- Produces:

```swift
extension DriveV3State {
    /// Never fails because of a name or a parent. See the table below.
    func catalog() throws -> DriveCatalog
    var newerItems: Int { get }                       // entries this app can't read
}
extension DriveCatalog {
    static let maximumVersions = 500
    /// What a v3 drive gives back for this catalog: no lists, whole milliseconds, the newest 500 versions.
    func storedForm() -> DriveCatalog
}
struct DriveV3Changes: Sendable {
    init(from shown: DriveCatalog, to draft: DriveCatalog, state: DriveV3State) throws
    let folders: [DriveItem]                          // parents first
    let items: [DriveItem]                            // changed, needing no new contents
    let uploads: [(item: DriveItem, new: [DriveVersion])]
    let remove: Set<UUID>
    let dropContents: Set<String>
}
```

`catalog()` repairs what it shows and writes nothing back. A repair is saved only if the person edits that item.

| In the drive | Shown as |
|---|---|
| Invalid name | Slashes, colons and control characters become `-`, cut to 255 bytes. `Untitled` if nothing is left |
| Two active siblings with one name | The item with the lower ID keeps it. The next becomes `name 2`, by `uniqueName` |
| Parent missing, unreadable or not a folder | Top of My Drive |
| Folder loop | The folder with the lowest ID in the loop moves to the top, as in §8.4 |
| Deeper than 128 folders | The folder at the limit moves to the top |

- [ ] **Step 1: Write the failing tests** in suite `DriveV3CatalogTests`:
  - `itemsBecomeACatalog`: every field survives, `revision` equals `sequence`, and no version has a list.
  - `eachBadShapeStillOpens`, one case per table row. The result passes `validate()`, and two states with entries inserted in opposite orders give equal catalogs.
  - `aRepairIsNotWritten`: changes from a repaired catalog to itself are empty. Starring one repaired item writes that item only.
  - `storedFormIsStable`: applying it twice equals once. A date with microseconds rounds as `DriveV3Codec` rounds it. 501 versions become the newest 500.
  - `sharedContentsAreKept`: two items hold the same version. Removing one gives an empty `dropContents`. Removing both gives its key once.
  - `aRestoredVersionNeedsNoUpload`: a version with `copyOf` set to one in the state is in `items`, not `uploads`.
  - `itemsFromANewerAppStay`: they are counted, absent from the catalog, and never in `remove`.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Implement.** `dropContents` is every key referred to by `state` before the change, minus every key referred to after it. If `newerItems > 0`, leave it empty.
- [ ] **Step 4: Run the suite.** Expected: pass.
- [ ] **Step 5: Commit** as `ATProtoDrive: Show storage v3 state as a drive catalog`.

---

### Task 3: Deleting and merging deletions

**Files:**
- Create: `ATProtoDrive/Drive/DriveMerge.swift`
- Modify: `ATProtoDrive/Drive/DriveCatalog.swift`
- Test: `ATProtoDriveTests/DriveMergeTests.swift`

**Interfaces, produced:**

```swift
extension DriveCatalog {
    /// Only items in Trash. Takes everything inside a folder with it. Throws .missing for an active item.
    mutating func deletePermanently(_ selection: Set<UUID>) throws
    /// Throws .invalidData if the current version is included.
    mutating func removeVersions(_ versions: Set<UUID>, of id: UUID) throws
    /// Never removes a current version. Returns the number removed.
    mutating func removeVersions(before date: Date) throws -> Int
}
struct DriveMerge: Sendable {
    let catalog: DriveCatalog
    /// Edited here, deleted elsewhere, and without contents on this Mac.
    let dropped: [DriveItem]
    init(base: DriveCatalog, local: DriveCatalog, remote: DriveCatalog, hasContents: (DriveVersion) -> Bool) throws
}
```

`DriveCatalog.merge` stays as it is, and older drives keep using it.

- [ ] **Step 1: Write the failing tests** in suite `DriveMergeTests`:
  - `everyRowOfTheDeletionTable`, one case for each row of §6.5.
  - `aFileEditedHereAndDeletedThereReturns`: it has a new item ID and new version IDs, each with `copyOf` naming the old version. Versions without contents on this Mac are left out.
  - `aRenamedFolderDeletedThereStaysDeleted`: it is in `dropped`. A file added to it here is at the top of My Drive, renamed if the name is taken.
  - `anEditedFileInsideADeletedFolderSurvives`: from either side.
  - `withoutDeletionsItMatchesTheOldRules`: every case in the existing merge tests gives the same result or the same error.
  - `deletingNeedsTrash`: deleting an active item throws `.missing` and changes nothing.
  - `theCurrentVersionStays`: `removeVersions(before: .distantFuture)` leaves one version per file.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Implement** by settling the deleted IDs first, then applying the rules `merge` has today to what is left. Move those rules into one shared function.
- [ ] **Step 4: Run the suite.** Expected: pass.
- [ ] **Step 5: Commit** as `ATProtoDrive: Delete items and merge deletions`.

---

### Task 4: DriveV3Storage

**Files:**
- Create: `DriveV3Storage.swift`, `DriveV3StateFile.swift`
- Modify: `DriveV3Journal.swift`, `DriveV3Contents.swift` (`prepare`, `save`), `DriveV3Records.swift` and `DriveV3Store.swift` (add `Codable` to the state types)
- Test: `ATProtoDriveTests/DriveV3StorageTests.swift`

**Interfaces:**
- Consumes: Tasks 1 to 3, `DriveV3Store`.
- Produces:

```swift
/// What the interface needs from either kind of cloud drive. SpaceDriveStorage adopts it too.
protocol DriveCloudStorage: DriveStorage {
    var spaceURI: String { get }
    func isEncrypted() async throws -> Bool
    func unlock(with recoveryCode: String) async throws
    func lockLocally() async throws
    func storedRecoveryCode() async -> String?
    /// The server's current revision, without reading file lists when it matches what is known.
    func latestRevision() async throws -> Int
}
actor DriveV3Storage: DriveCloudStorage {
    init(store: DriveV3Store, vaultStore: any DriveVaultKeyStore, journal: DriveV3Journal, known: DriveV3StateFile?)
    func create(recoveryCode: String) async throws -> DriveCatalog
    func newerItems() async throws -> Int
}
struct DriveV3StateFile: Sendable {                   // mode 0600, written atomically
    init(url: URL, space: String)
    func read() -> DriveV3State?                      // nil if missing, damaged or for another Space
    func write(_ state: DriveV3State) throws
}
actor DriveV3Journal {                                // changed
    func recent(now: Date) -> [DriveV3Upload]         // younger than 24 hours, for any version
    func finish(keys: Set<Data>) throws               // also drops entries older than 24 hours
}
```

- [ ] **Step 1: Write the failing tests** in suite `DriveV3StorageTests`, against `DriveV3FakeHost`:
  - `aDriveRoundTrips`: import a folder with files of 0, 1, 393,216 and 5,000,000 bytes, load it in a second storage, and export it. The bytes match.
  - `aRenameSendsOneSmallBatch`: in a 10,000-item drive, one `apply` under 10,000 bytes.
  - `anUnchangedDriveMakesOneRequest`: also from a new storage that has only the state file.
  - `aLargeImportKeepsWhatLanded`: import 300 small files. Another client commits after the first batch. The save throws `.conflict`, a load shows the first batch's files once each, and every file's parent exists.
  - `aLargeImportStaysSmallInMemory`: with 2,000 files of 300 KB, contents that are sealed but not committed never exceed 2 MB. Measure at the fake host and the block source.
  - `duplicatesShareContents`: Duplicate uploads nothing. Permanently deleting either copy leaves the other readable. Deleting both removes the contents record.
  - `twoNewItemsMayShareAVersion`: restoring a backup that holds a duplicated file uploads its contents once and stores both items.
  - `restoringAVersionReadsNothing`: the block source is never asked, and no blob is uploaded.
  - `importingAgainResumes`: a 100 MiB import fails after 10 parts. Importing the same file as a new item uploads 17.
  - `aBackupOfAV3DriveUsesTheSameFormat`: export with `DriveArchive`, then restore into a `DiskDriveStorage`. The index holds every block list and no `copyOf`.
  - `aStaleDraftIsRefused`: a commit from an older revision throws `.conflict` before any upload.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Change the journal.** `prepare` offers every recent upload, because the layout already matches parts by their hashes. `save` finishes the part keys it used. Keep the engine's existing journal tests passing.
- [ ] **Step 4: Implement reading.** `blocks(of:)` and `get(_:)` fetch the version's content records and keep those of the last four versions. `DriveV3Store.block` already checks each block.
- [ ] **Step 5: Implement `commit`.** Compare revisions, take `storedForm()` of the draft, then commit in this order: folders, changed items, uploads, removals with dropped contents. Commit uploads whenever 100 items or 600,000 bytes of sealed contents are waiting, so an interruption leaves whole files. A new contents record belongs to the first item that uses it, and other new items sharing it go in the next commit. Pass earlier versions of the same file as `reusing`. Update the state in memory and in the file after each commit, and return `state.catalog()`.
- [ ] **Step 6: Run the suite, then all `DriveV3…` suites.** Expected: pass.
- [ ] **Step 7: Commit** as `ATProtoDrive: Use storage v3 as a drive`.

---

### Task 5: Pausing at server limits

**Files:**
- Create: `DriveV3PacedHost.swift`
- Modify: `DriveCatalog.swift` (`DriveError`), `DriveV3Host.swift`, `DriveV3PetrelHost.swift`
- Test: `ATProtoDriveTests/DriveV3LimitTests.swift`

**Interfaces, produced:**

```swift
case paused(until: Date)   // in DriveError
// "Your account server's limit was reached. Drive will continue at <time>."

struct DriveV3PacedHost: DriveV3Host {
    enum Policy: Sendable { case wait(@Sendable (Date?) async -> Void), stop }   // nil means it resumed
    init(_ host: any DriveV3Host, policy: Policy, clock: any Clock<Duration> = ContinuousClock(), now: @escaping @Sendable () -> Date = Date.init)
}
```

- [ ] **Step 1: Write the failing tests** in suite `DriveV3LimitTests`:
  - `theServersTimeIsUsed`: 429 with `retry-after: 90` pauses for 90 seconds. With `ratelimit-reset`, until that time. With both, the later one. With neither, 5 minutes, then 15, then 60.
  - `anUploadContinuesAfterWaiting`: a 429 on the sixth part, with `.wait`, reports the time and then nil. The file arrives, with no part sent twice.
  - `aCommitContinuesAfterWaiting`: a 429 on `apply` is sent again once and stored once. If another Mac commits during the wait, the result is `.conflict`.
  - `stoppingThrowsAtOnce`: with `.stop`, `.paused(until:)` is thrown and nothing sleeps.
  - `waitingCanBeCancelled`: cancelling during the wait throws `CancellationError`.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Implement.** Read the headers through `ATProtoXRPCError` and `ATProtoError`, which already expose `rateLimit` and the retry delay. A 429 means the server did nothing, so the same call can be repeated. Never repeat after any other error here. Concurrent uploads share one wait.
- [ ] **Step 4: Run the suite.** Expected: pass.
- [ ] **Step 5: Commit** as `ATProtoDrive: Wait when a server's limit is reached`.

---

### Task 6: Offline copies of v3 drives

**Files:**
- Modify: `ATProtoDrive/Drive/DriveReplica.swift`
- Test: `ATProtoDriveTests/DriveReplicaV3Tests.swift`

**Interfaces, produced:**

```swift
actor DriveReplica {
    struct Snapshot { let catalog: DriveCatalog; let status: Status; let dropped: [String] }   // names, from the last sync
    var stateFile: URL { get }      // <replica>/server.json, for DriveV3StateFile
    var journalFile: URL { get }    // <replica>/uploads.json
    func contains(_ version: DriveVersion) async -> Bool
    func remember(_ blocks: [String], of version: DriveVersion) async throws
}
```

Decisions:
- `state.json` gains `space: String?`. A v3 replica writes schema 2, which older apps refuse to open. Schema 1 files keep working.
- A v3 replica's catalogs are always in `storedForm()`. Its block lists live in `Lists/<version ID>.json`. A list is written only after all its blocks are on disk, so having the list means having the contents.
- `blocks(of:)` tries the version's list, then the list of its `copyOf`, then throws `.offline`.
- The sync lock covers `server.json` and `uploads.json`, so one process uses them at a time.

- [ ] **Step 1: Write the failing tests** in suite `DriveReplicaV3Tests`:
  - `offlineEditsReachTheServer`: rename, add, new version, restore version and permanent delete, all made offline, then one sync. A second Mac sees the same drive.
  - `aLostAnswerIsNotAConflict`: the sync saves 100 of 250 files, then the connection drops. The next sync succeeds, and the server holds 250 items. File dates have microseconds.
  - `aDeletionOnAnotherMacArrives`: the item disappears here. For a drive in today's format the same situation still throws `.offlineConflict`.
  - `aDroppedEditIsNamed`: rename a file whose contents aren't here while another Mac deletes it. `dropped` holds its name.
  - `aRaceIsRetried`: another Mac commits between the load and the save, twice. The sync still succeeds. A third time throws `.conflict` and keeps the local edits.
  - `aFullCopyOpensWithoutAServer`: every version opens. Interrupting the first download leaves no list without its blocks.
  - `anotherDrivesCopyIsNotMerged`: syncing a replica whose `space` differs from the storage's throws `.offlineConflict`, and the existing "preserve in On My Mac" action resolves it.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Implement.** With a v3 storage, `sync` uses `DriveMerge` and saves with itself as the source, up to three times. Download by version, so each contents record is read once. Until everything is saved, `state.json` keeps the old base and the edits, so the next sync repeats the merge and finds the saved items already equal.
- [ ] **Step 4: Run the suite and `DriveReplicaTests`.** Expected: pass.
- [ ] **Step 5: Commit** as `ATProtoDrive: Keep offline copies of storage v3 drives`.

---

### Task 7: The upload permission

**Files:**
- Modify: `ATProtoDrive/Accounts/AccountStore.swift:84`, `ATProtoDrive/Finder/DriveSharedAuthClient.swift` (`scope`, `isAuthError`), `ATProtoDrive/AccountViews/AccountStatusModel.swift`, `README.md`
- Test: `ATProtoDriveTests/AccountStoreTests.swift`, `ATProtoDriveTests/DriveBackgroundSyncTests.swift`

**Interfaces, produced:** `case uploadPermissionMissing` in `DriveError`: "Reconnect this account so Drive can upload files. Your changes are safe on this Mac." and `AccountStore.canUpload(_ did: String) async -> Bool`.

- [ ] **Step 1: Ask Josh to update the live metadata.** This is a production change, so stop here for a yes. Both `https://atprotodrive.catbird.blue/oauth-client-metadata.json` and `/public-client-metadata.json` must list the scope from Global Constraints. The code that serves them isn't in any repository found while writing this plan, so ask where it lives too. Tasks 1 to 6 and 8 to 12 don't wait for this. Merging does.
- [ ] **Step 2: Write the failing tests:**
  - `bothSignInPathsAskForTheSameScope`: the two constants are equal and match the literal in Global Constraints.
  - `aMissingPermissionAsksToReconnect`: a 403 on a blob upload becomes `.uploadPermissionMissing`. A 403 on anything else keeps its current meaning.
  - `theHelperKeepsTheEdit`: with that error, the status is `.authRequired`, the edit is still pending, and reconnecting sends it.
  - `olderDrivesNeedNothing`: an account without the permission still opens and syncs a drive in today's format with no prompt.
- [ ] **Step 3: Run both suites.** Expected: compile failure.
- [ ] **Step 4: Implement.** `canUpload` reads Petrel's granted scopes. Define the scope once, in `DriveSharedAuthClient`, and refer to it from `AccountStore`.
- [ ] **Step 5: Run both suites.** Expected: pass.
- [ ] **Step 6: Check the live documents** once Josh says they are updated. Expected: `2`.

```bash
for f in oauth public; do curl -s "https://atprotodrive.catbird.blue/$f-client-metadata.json"; echo; done | grep -c 'blob:application/octet-stream'
```

- [ ] **Step 7: Commit** as `ATProtoDrive: Ask for permission to upload files`.

---

### Task 8: Finding, creating and opening the drive

**Files:**
- Create: `ATProtoDrive/Drive/DriveLocator.swift`
- Modify: `DriveSpaces.swift`, `DriveLibrary.swift`, `DriveAccountView.swift`, `DriveArchiveSheet.swift`, `DriveBrowser.swift`, `DriveWorkspace.swift` (setup), `../Finder/DriveFinderController.swift:213,353`, `DriveEncryptionSheet.swift`, `DriveItemsView.swift`, `AccountStore.swift` (account removal), `DriveV3PetrelHost.swift`
- Test: `ATProtoDriveTests/DriveLocatorTests.swift`, `ATProtoDriveTests/DriveExperienceTests.swift`

**Interfaces, produced:**

```swift
enum DriveLocation: Equatable, Sendable { case v3, current, none }
struct DriveLocator: Sendable {
    init(did: String, vaultStore: any DriveVaultKeyStore, choices: any DriveChoiceStore, server: any DriveLocatorServer)
    func locate() async throws -> DriveLocation
}
/// In the shared Keychain. Set once this Mac has created or opened a v3 drive. Outlives account removal.
protocol DriveChoiceStore: Sendable { func usesV3(_ did: String) throws -> Bool; func setUsesV3(_ did: String) throws }
extension DriveLibrary { func cloudDrive(for account: AccountStore.Account) async throws -> any DriveCloudStorage }  // one per account, kept
extension DriveSpaces { func createPersonal(recoveryCode: String) async throws -> DriveV3Storage }
struct DriveV3ClientCalls: DriveV3Calls { init(client: ATProtoClient, did: String) }   // replaces DriveV3AccountCalls, which only the app can use
```

| This Mac remembers v3 | `/self` | `/main` | Opens |
|---|---|---|---|
| Yes | Not asked | Not asked | v3 |
| No | Says `format: 3` | Any | v3 |
| No | Has a revision | Any | The current drive |
| No | Missing or never written, but this Mac knows it as encrypted | Any | Nothing. Throws `.vaultMissing` |
| No | Missing or never written | Has a vault | v3 |
| No | Missing or never written | No vault | Setup |

The third row matters during a move, when `/main` is only partly filled.

- [ ] **Step 1: Write the failing tests** in suite `DriveLocatorTests`:
  - `eachRowOfTheTable`, one case per row. The first makes no request.
  - `aServerErrorIsNotAnAnswer`: a timeout or 500 on either question is thrown, never read as "missing".
  - `aHiddenDriveNeverOffersSetup`: after opening a v3 drive, the server hides both Spaces. The browser shows an error and `setupRequired` is false.
  - `anInterruptedCreationCanBeRepeated`: the Space exists without a vault. Creating again with the same code succeeds.
  - `creatingNeedsTheUploadPermission`: without it, creation throws `.uploadPermissionMissing` before creating a Space.
  - `removingAnAccountRemovesBothCodes`: the codes for `/self` and `/main` go. The memory of v3 stays.
- [ ] **Step 2: Add to `DriveExperienceTests`:**
  - `aFailedImportShowsWhatArrived`: after a partial import the browser reloads and says "Saved 100 of 300 items. <reason>".
  - `itemsFromANewerAppAreMentioned`: "2 items were made with a newer version of ATProtoDrive. Update the app to see them."
- [ ] **Step 3: Run both suites.** Expected: compile failure.
- [ ] **Step 4: Implement the locator and creation.** The current drive's format is in its newest revision record. If `createSpace` fails, look for the Space and carry on if it exists with the personal policy.
- [ ] **Step 5: Change the screens.** `DriveAccountView` loads its drive in a task and shows "Opening My Drive…". Setup loses the encryption switch and keeps the code and its "I saved this" switch. Casts to `SpaceDriveStorage` become `DriveCloudStorage`, except the encryption upgrade, which stays for current drives. Direct saves use `DriveV3PacedHost` with `.wait`, and the busy label becomes "Waiting for your server until 14:05".
- [ ] **Step 6: Run both suites, then build and open the app** with `./script/build_and_run.sh --drive-fixture --verify`. Expected: pass, and the local library still opens. Take a screenshot of the setup screen from a preview or fixture account.
- [ ] **Step 7: Commit** as `ATProtoDrive: Create new drives with storage v3`.

---

### Task 9: Finder and the background helper

**Files:**
- Modify: `ATProtoDrive/Finder/DriveFileProviderEngine.swift`, `DriveSharedAuthClient.swift`, `DriveBackgroundSyncRunner.swift`, `DriveSharedConfig.swift` (status), `DriveFinderController.swift`, `ATProtoDriveFileProvider/ATProtoDriveFileProviderExtension.swift`
- Test: `ATProtoDriveTests/DriveFileProviderEngineTests.swift`, `ATProtoDriveTests/DriveBackgroundSyncTests.swift`

**Interfaces:**
- Consumes: Tasks 4 to 8.
- Produces: `DriveSharedAuthClient.makePersonalStorage(for:replica:configStore:) async throws -> any DriveCloudStorage`, `DriveSyncHealthState.limited` ("Waiting for server"), `DriveDomainSyncStatus.resumesAt: Date?`.

- [ ] **Step 1: Write the failing tests:**
  - `openingAFileOnDemand`: a v3 file whose contents aren't here is fetched, its bytes match, and its list is remembered. Opening it again makes no request.
  - `savingTheSameBytesAddsNoVersion`: in Finder, on a v3 drive.
  - `aPermanentDeletionLeavesFinder`: deleted on another Mac, the item is in `ChangeSet.deleted`, including one that was hidden from Finder's Trash.
  - `finderDeleteStillMeansTrash`: the server still has the item, with `trashedAt` set.
  - `anIdleCheckIsOneRequest`: with an unchanged drive, using a new storage as the extension does.
  - `aLimitStopsRequestsUntilItEnds`: after `.paused(until:)`, the status is `.limited` with that time, unforced syncs make no request before it, and the helper wakes at that time rather than after its usual interval. A manual Sync Now tries at once.
  - `anOldStatusFileStillLoads`: status JSON without `resumesAt` decodes.
- [ ] **Step 2: Run both suites.** Expected: compile failure.
- [ ] **Step 3: Implement.** `fetchContents` walks `blocks(of:)`, from the replica first and then the server, and calls `remember` after the last block. The check for unchanged bytes uses only the replica's list, and treats a missing list as changed. The engine replaces its cast to `SpaceDriveStorage` with `latestRevision()`. Finder and the helper use `DriveV3PacedHost` with `.stop`, because waiting would hold the lock.
- [ ] **Step 4: Run both suites.** Expected: pass.
- [ ] **Step 5: Commit** as `ATProtoDrive: Sync storage v3 drives in Finder and the background`.

---

### Task 10: Emptying Trash and cleaning up versions

**Files:**
- Create: `ATProtoDrive/Drive/DriveCleanup.swift`
- Modify: `DriveBrowser.swift`, `DriveItemsView.swift`, `DriveDialogs.swift`, `DriveUsage.swift`, `DriveReplica.swift`, `DriveV3Store.swift`
- Test: `ATProtoDriveTests/DriveCleanupTests.swift`

**Interfaces, produced:**

```swift
extension DriveBrowser {
    var canDelete: Bool { get }                       // v3 drives only
    func deletePermanently(_ ids: Set<UUID>); func emptyTrash()
    func removeVersions(_ versions: Set<UUID>, of id: UUID); func removeVersions(olderThan days: Int)
}
extension DriveReplica { func freeSpace(now: Date) async throws -> Int64 }
extension DriveV3Store { func removeUnused(on state: DriveV3State, seen: inout [String: Date], now: Date) async throws -> DriveV3State }
```

Wording:
- Delete: "Delete 3 items permanently? This also deletes their earlier versions, on this server and on your other Macs. You can't undo this."
- Empty: "Empty Trash? 12 items will be deleted permanently, on this server and on your other Macs. You can't undo this."
- Versions, in Storage: "Remove versions older than 30 days, 90 days or 1 year", with the count and size shown before confirming.

- [ ] **Step 1: Write the failing tests** in suite `DriveCleanupTests`:
  - `emptyingTrashRemovesItemsAndContents`: item and contents records go, in one commit when they fit.
  - `currentDrivesOfferNoDeletion`: `canDelete` is false for On My Mac and for drives in today's format.
  - `anotherMacStillEditingWins`: Trash is emptied here while another Mac restores and edits a file. The file stays.
  - `freeingSpaceKeepsWhatIsNeeded`: blocks used by any version in the base or the edits stay. So does any block written in the last 24 hours, because Finder stores blocks before it saves the catalog. Storing an existing block again resets its age.
  - `unusedContentsGoAfterAWeek`: a contents record no item uses is deleted only by a check at least 7 days after this Mac first saw it unused. One that becomes used in between stays. Nothing is deleted while `newerItems > 0`.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Implement.** `freeSpace` runs under the replica lock after a sync that removed something. `removeUnused` runs after a successful sync, at most once a day, and keeps its dates in `<replica>/unused.json`.
- [ ] **Step 4: Add the screens** and take screenshots of the Trash toolbar, the confirmation and the Storage sheet.
- [ ] **Step 5: Run the suite.** Expected: pass.
- [ ] **Step 6: Commit** as `ATProtoDrive: Delete files and old versions permanently`.

---

### Task 11: Repair from This Mac

**Files:**
- Create: `DriveV3Repair.swift`
- Modify: `DriveV3Store.swift`, `DriveV3Commit.swift`, `DriveV3Storage.swift`, `DriveBrowser.swift`, `DriveWorkspace.swift`
- Test: `ATProtoDriveTests/DriveV3RepairTests.swift`

**Interfaces, produced:**

```swift
struct DriveRepair: Sendable {
    let missing: [DriveItem]        // will be put back
    let lost: [DriveItem]           // on neither the server nor this Mac
    let catalog: DriveCatalog       // the drive after the repair
}
extension DriveV3Store { func olderState() async throws -> DriveV3State }   // checked against its own head, ignoring the mark
extension DriveV3Storage {
    func planRepair(from replica: DriveReplica?) async throws -> DriveRepair
    func repair(_ plan: DriveRepair, from replica: DriveReplica?, progress: @escaping DriveProgress) async throws -> DriveCatalog
}
```

- [ ] **Step 1: Write the failing tests** in suite `DriveV3RepairTests`:
  - `aRestoredServerIsRepaired`: roll the fake host back past an added file, a rename and a new version. After the repair all three are there, the head is above the highest this Mac had seen, and a third Mac that had seen it syncs normally.
  - `whatThisMacLacksIsListed`: a file never downloaded here is in `lost`, and the rest is repaired.
  - `withoutAnOfflineCopyTheDriveStillOpens`: the plan is empty, the screen says Drive can't tell what is missing, and confirming commits a head above the mark.
  - `nothingHappensWithoutConfirming`: planning makes no writes and doesn't change the mark.
  - `aDamagedCopyIsNotRepaired`: if the server's items don't match its own head, planning throws `.invalidData`.
  - `repairNeverDeletes`: items only the server has stay.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Implement.** Where both sides have an item, use this Mac's copy. The first commit writes its head one above the mark, even when nothing else changes. Later commits number normally.
- [ ] **Step 4: Add the screen,** shown for `.rolledBack`: "Your server has an older copy of this drive. This can happen after a server is restored from a backup. Repair from This Mac puts back 14 items. 1 item can't be recovered." with the names and a **Repair from This Mac** button.
- [ ] **Step 5: Run the suite.** Expected: pass.
- [ ] **Step 6: Commit** as `ATProtoDrive: Repair a drive after a server is restored`.

---

### Task 12: Prove it, and write it down

**Files:**
- Modify: `Integration/Swan/Client/DriveV3RoundTrip.swift`, `Integration/Swan/DriveRoundTrip.swift`, `script/test_swan.sh`, `README.md`, `docs/drive-and-recovery.md`, `docs/DECISIONS.md`

- [ ] **Step 1: Extend the Swan round trip** with `DriveV3Storage` and two `DriveReplica`s: create, import a folder including a 10 MiB file, sync the second Mac, edit both offline, sync both, delete permanently, and compare the two catalogs.
- [ ] **Step 2: Restore with the real recovery tool.** Export the v3 drive as a backup, run the existing `atd-recover` on it, and compare every file with `cmp`.
- [ ] **Step 3: Check the numbers in §11:** a rename under 10 KB in one batch, a 100 MiB upload with 27 blob uploads, one batch and at most five other requests, and one request for an unchanged drive. Count them in the Swan log, not the fake host.
- [ ] **Step 4: Update the guides.** New drives are always encrypted, what permanent deletion does, what a pause means, and that Swan doesn't free a deleted file's bytes yet.
- [ ] **Step 5: Run everything:** the app suite, `script/test_swan.sh`, `cargo test` and `cargo clippy --all-targets -- -D warnings` in `DriveLabyrinth`. Expected: all pass.
- [ ] **Step 6: Commit** as `ATProtoDrive: Verify storage v3 end to end`.

## Known limits after this plan

- Finder can't open a file that isn't on this Mac while a long upload holds the account lock. That is true today as well.
- Backing up a v3 drive without an offline copy asks for each contents record twice, because the backup lists its blocks before its contents.
- A drive over about 157 GB, counting every version, is too large for one backup file, whose index holds 400,000 blocks.
- Repair compares lists of files. It doesn't notice contents that a restored server lost while keeping the item.
- On My Mac still has no permanent deletion.
- Not tested until someone tries it: Bluesky's hosted servers.
