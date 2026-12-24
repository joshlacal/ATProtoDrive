# Moving Existing Drives to Storage v3 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Move a drive in today's format to storage v3 without losing a file, a version or an unsynced edit, and with the old drive usable until the new one is proven complete.

**Architecture:** A move is a series of ordinary `DriveV3Storage` commits whose source is the old drive. The new drive's own contents record how far the copy has got, so a restart continues by comparing the two. One new revision in the old drive switches every Mac over. Deleting the old Space is a separate, confirmed step.

**Tech Stack:** Swift 6, SwiftUI, Swift Testing, Petrel, Swan.

**Spec:** [Drive storage v3 and shared folders](../specs/2026-12-24-drive-storage-v3-and-shared-folders-design.md), section 7. This is its stage 2.

**Builds on:** [storage v3 in the app](2026-12-24-drive-storage-v3-app.md), all tasks. Start this only after that plan has merged and a new v3 drive has been used on two Macs.

## Global Constraints

- Everything in the app plan's Global Constraints still applies.
- The old Space, `…/self`, gets exactly one new kind of write: a revision with `format: 3`. Nothing in it is changed or deleted before Task 6, and Task 6 always asks.
- A move starts only when the person asks for it. It stops at the first mismatch, and the old drive stays in use.
- Item and version IDs are preserved. A file keeps its newest 500 versions. If any file has more, say how many versions will be left behind before starting.
- An encrypted drive keeps its recovery code. For an unencrypted drive Drive makes one, and shows it as final only after the server has confirmed this Mac's vault.
- Until the switch, this Mac must not record that the account uses v3 (`DriveChoiceStore`).

Use the test command from the app plan.

## Review Focus

1. **Someone keeps working in the old drive during a move that takes days.** Every edit made before the switch must be in the new drive. (Task 2)
2. **Two Macs start moving the same drive.** One set of files results, with one recovery code. (Task 3)
3. **A Mac that was offline for the whole move has unsynced edits.** They reach the new drive even if the old Space is gone. (Task 5)
4. **The answer to the switch is lost.** Drive must find out what happened before it says anything. (Task 4)
5. **An old app version is still running on another Mac after the switch.** It must stop with an error and not write to the old drive. (Task 4)

---

### Task 1: The switch record

**Files:**
- Modify: `ATProtoDrive/Drive/SpaceDriveStorage.swift`, `ATProtoDrive/Drive/DriveLocator.swift`
- Test: `ATProtoDriveTests/DriveMoveRecordTests.swift`

**Interfaces, produced:**

```swift
extension SpaceDriveStorage {
    /// The new drive's address, once this drive has moved.
    func movedTo() async throws -> String?
    /// Writes revision + 1. Throws .conflict if another Mac wrote that revision first.
    func markMoved(to space: String, after catalog: DriveCatalog) async throws
}
```

The record is `{ "$type": "blue.catbird.drive.revision", "format": 3, "space": "at:space/<did>/blue.catbird.drive.library/main" }`. An encrypted drive has the same record. The address isn't secret, and `DriveLocator` must read it without a recovery code.

- [ ] **Step 1: Write the failing tests** in suite `DriveMoveRecordTests`:
  - `theRecordRoundTrips`: for an encrypted and an unencrypted drive.
  - `anotherAccountsAddressIsRefused`: any address other than this account's `/main` throws `.invalidData`, so a server can't send someone to a different drive.
  - `aMovedDriveRefusesWrites`: `load()` and `commit` throw a new `DriveError.moved`.
  - `todaysAppRefusesTheRecord`: run the record through the decoder as it is at `24e5b30f`, copied into the test. It throws.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Implement, and run the suite.** Expected: pass.
- [ ] **Step 4: Commit** as `ATProtoDrive: Record where a drive has moved`.

---

### Task 2: Copying and checking

**Files:**
- Create: `ATProtoDrive/Drive/DriveMove.swift`
- Test: `ATProtoDriveTests/DriveMoveTests.swift`

**Interfaces, produced:**

```swift
actor DriveMove {
    struct Progress: Codable, Equatable, Sendable { var verified: Set<UUID>; var recoveryCodeShown: Bool }  // version IDs
    init(old: SpaceDriveStorage, new: DriveV3Storage, progressFile: URL)
    /// Copies until the new drive matches the old one's newest revision. Safe to call again at any time.
    func copy(progress: @escaping DriveProgress) async throws -> DriveCatalog       // the old catalog it matched
    /// Reads the new drive from scratch and compares it. Throws .moveIncomplete(names) on any difference.
    func check(against catalog: DriveCatalog) async throws
}
```

- [ ] **Step 1: Write the failing tests** in suite `DriveMoveTests`:
  - `everythingArrives`: folders, versions, stars, Trash, an empty file and a 5,000,000-byte file. IDs and dates match, and every version's bytes match.
  - `stoppingAnywhereIsSafe`: fail each request of a small move in turn, one run per request. After each failure the old drive loads unchanged, and running again completes with no duplicate items.
  - `editsDuringTheCopyAreIncluded`: rename, add, trash and add a version in the old drive between batches.
  - `aDamagedCopyIsCaught`: change one stored byte in the new drive after it is written. `check` throws `.moveIncomplete` with that file's name.
  - `aDamagedOriginalIsNamed`: a missing block in the old drive stops the move and names the file.
  - `aRestartDoesNotReadEverythingAgain`: versions already in `verified` aren't downloaded a second time by `copy`.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Implement.** Copy folders first, then files in slices of 50 files or 1 GiB. Each slice is one `commit` with the old drive as the source, followed by reading its versions back and comparing them with the old block lists. Load the old drive again after the last slice, and repeat until its revision hasn't changed. `check` uses a new `DriveV3Storage` with no state file. It compares both catalogs in `storedForm()` and requires every version to be in `verified`.
- [ ] **Step 4: Run the suite.** Expected: pass.
- [ ] **Step 5: Commit** as `ATProtoDrive: Copy a drive to storage v3 and check it`.

---

### Task 3: Starting a move, and its recovery code

**Files:**
- Modify: `ATProtoDrive/Drive/DriveMove.swift`, `ATProtoDrive/Drive/DriveSpaces.swift`
- Test: `ATProtoDriveTests/DriveMoveTests.swift`

**Interfaces, produced:**

```swift
extension DriveSpaces {
    enum MoveStart: Sendable { case ready(DriveMove, newCode: String?), needsOtherMacsCode }
    func startMove() async throws -> MoveStart
}
```

- [ ] **Step 1: Write the failing tests:**
  - `anEncryptedDriveKeepsItsCode`: `newCode` is nil, and the old code opens the new drive.
  - `anUnencryptedDriveGetsACodeOnce`: stopping before the vault is confirmed shows no code. Afterwards the same code is returned until the person confirms they saved it, including after a restart.
  - `twoMacsShareOneMove`: both start at once. One wins. The other gets `.needsOtherMacsCode`, keeps no code of its own, and after unlocking helps finish the same copy.
  - `aLockedDriveMustBeUnlockedFirst`: throws `.vaultLocked` and creates no Space.
  - `theUploadPermissionIsCheckedFirst`: throws `.uploadPermissionMissing` and creates no Space.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Implement** with `createPersonal(recoveryCode:)`, without recording v3 as this account's drive.
- [ ] **Step 4: Run the suite.** Expected: pass.
- [ ] **Step 5: Commit** as `ATProtoDrive: Start moving a drive`.

---

### Task 4: Switching over

**Files:**
- Modify: `ATProtoDrive/Drive/DriveMove.swift`, `ATProtoDrive/Drive/DriveLibrary.swift`, `ATProtoDrive/Finder/DriveFileProviderEngine.swift`
- Test: `ATProtoDriveTests/DriveMoveTests.swift`, `ATProtoDriveTests/DriveFileProviderEngineTests.swift`

**Interfaces, produced:** `DriveMove.finish(progress:) async throws -> DriveV3Storage`, which copies, checks, writes the switch record, then records v3 for this Mac.

- [ ] **Step 1: Write the failing tests:**
  - `aLateEditDelaysTheSwitch`: the old drive changes between the check and the record. `finish` copies again and then switches. The edit is in the new drive.
  - `aLostAnswerIsResolved`: the record was stored but the answer was lost. `finish` reads the old drive and succeeds. If it wasn't stored, the old drive stays in use.
  - `otherMacsFollow`: a second Mac with the old drive open gets `.moved`, looks again, and opens the new drive. In Finder no item is deleted and downloaded again, because IDs are the same.
  - `aMacWithoutTheCodeIsAsked`: a second Mac that used an unencrypted drive shows the unlock screen.
- [ ] **Step 2: Run both suites.** Expected: failures in the new tests.
- [ ] **Step 3: Implement.** On `.moved`, the app, Finder and the helper forget their cached drive for the account and call `DriveLocator` once.
- [ ] **Step 4: Run both suites.** Expected: pass.
- [ ] **Step 5: Commit** as `ATProtoDrive: Switch a drive to storage v3`.

---

### Task 5: Unsynced edits on other Macs

**Files:**
- Modify: `ATProtoDrive/Drive/DriveReplica.swift`
- Test: `ATProtoDriveTests/DriveReplicaV3Tests.swift`

The app plan makes a replica refuse a drive with another address. This task adds one exception: from an account's old drive to the same account's `/main`.

- [ ] **Step 1: Write the failing tests:**
  - `editsMadeBeforeTheMoveArrive`: a replica in today's format holds a rename, a new file and a new version. After the move it syncs with the new drive and all three are there. The old Space has already been deleted.
  - `aConflictStillAsks`: the same file was edited in the new drive. It throws `.offlineConflict`, and both copies survive "preserve in On My Mac".
  - `anInterruptedChangeoverKeepsTheEdits`: stop after each write. The next sync still sees them.
  - `downloadedFilesStayDownloaded`: no block already on this Mac is downloaded again.
  - `aSharedOrForeignDriveIsStillRefused`: any other address throws as before.
- [ ] **Step 2: Run the suite.** Expected: failures in the new tests.
- [ ] **Step 3: Implement.** Under the lock, write a list file for each version whose blocks are all on disk. Then rewrite `state.json` as schema 2 in one atomic step, with base and edits in `storedForm()`. The base keeps its old revision only for display. Merging by ID needs no common revision here, because every base item is either in the new drive or was deleted from it after the move.
- [ ] **Step 4: Run the suite.** Expected: pass.
- [ ] **Step 5: Commit** as `ATProtoDrive: Carry unsynced edits into a moved drive`.

---

### Task 6: The screens, and deleting the old copy

**Files:**
- Create: `ATProtoDrive/Drive/DriveMoveSheet.swift`
- Modify: `ATProtoDrive/Drive/DriveBrowser.swift`, `DriveItemsView.swift`, `DriveEncryptionSheet.swift`, `DriveSpaces.swift`
- Test: `ATProtoDriveTests/DriveMoveTests.swift`

**Interfaces, produced:** `DriveSpaces.deleteOldDrive() async throws`, allowed only when `DriveLocator` answers v3 from the switch record.

Wording:
- Offer, as a dismissible banner: "Move My Drive to the new format to save changes faster, delete files permanently and encrypt everything."
- Before starting: "Drive copies everything to a new space on your server and checks it. You can keep working. Large drives can take days, because servers limit uploads. Your server needs room for both copies until you delete the old one."
- Finished: "My Drive has moved. The old copy is still on your server."
- Deleting: "Delete the old copy of My Drive? 4,812 files in the new drive have been checked against it. The old copy can't be restored." The confirming button says **Delete Old Copy**.

- [ ] **Step 1: Write the failing tests:**
  - `onlyAMovedDriveCanBeDeleted`: before the switch, or when the record is missing, it throws and sends nothing.
  - `deletingIsCheckedAgain`: `check` runs again first, against the last catalog in the old drive. New edits in the new drive don't count as differences.
  - `aHiddenOldDriveIsHarmless`: after deletion the app never asks about the old Space again on this Mac. A new Mac opens v3.
- [ ] **Step 2: Run the suite.** Expected: failures in the new tests.
- [ ] **Step 3: Implement.** The encryption upgrade for current drives is replaced by the move, which encrypts everything and can remove the readable originals. Keep its code for finishing an upgrade that was interrupted.
- [ ] **Step 4: Run the suite, and take screenshots** of each state in the sheet.
- [ ] **Step 5: Commit** as `ATProtoDrive: Offer to move existing drives`.

---

### Task 7: Prove it against Swan

**Files:**
- Modify: `Integration/Swan/Client/DriveV3RoundTrip.swift`, `Integration/Swan/DriveRoundTrip.swift`, `docs/drive-and-recovery.md`, `docs/DECISIONS.md`

- [ ] **Step 1: Move one encrypted and one unencrypted drive on a real Swan,** stopping the client after each step of §7 and starting a new process each time. Compare every file and version.
- [ ] **Step 2: Restore a backup of the moved drive** with the existing `atd-recover` and compare it with a backup made before the move.
- [ ] **Step 3: Delete the old Space** and sync a Mac that was offline throughout, with edits waiting.
- [ ] **Step 4: Run everything:** the app suite, `script/test_swan.sh`, `cargo test` and clippy. Expected: all pass.
- [ ] **Step 5: Commit** as `ATProtoDrive: Verify moving a drive end to end`.
- [ ] **Step 6: Try it with a copy first.** Before anyone moves a drive they care about, make an encrypted backup of it and restore that backup once. Ask Josh before moving his own drive.
