# Drive Storage v3 Engine Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the encrypted v3 storage engine for a personal drive: create, unlock, sync, commit, upload and download, proven against a fake host and a real Swan server.

**Architecture:** One encrypted record per file or folder, separate content records, and one `head` record replaced on every commit. Swift owns the format and the sync logic. The Rust bridge supplies the cipher and turns the recovery code into a key. All server access goes through one small protocol, so tests can run the same engine against a fake host that misbehaves on demand.

**Tech Stack:** Swift 6, CryptoKit, Swift Testing, Petrel, Rust (`DriveLabyrinth`), Swan.

**Spec:** [Drive storage v3 and shared folders](../specs/2026-12-24-drive-storage-v3-and-shared-folders-design.md), sections 4, 6 and 11.

**Scope:** Nothing in the app uses this engine when the plan is finished. A second plan connects it: catalog and merge rules (§6.5), offline copies, Finder, archives, the extra sign-in permission, deletion and version cleanup screens (§6.6), and pausing at rate limits. That plan depends on the interfaces below, so write it once they exist. Existing drives keep today's format throughout.

## Global Constraints

- Space: `at:space/<did>/blue.catbird.drive.library/main`. The current `…/self` drive is never touched.
- Collections: `blue.catbird.drive.vault`, `.head`, `.item`, `.content`.
- Sealed record shape: `{ "$type", "v": 3, "key": 1, "sealed": bytes, "blobs"?: [blob] }`.
- Record authenticated data: `blue.catbird.drive.v3|<kind>|<Space address>|<record key>`. Part authenticated data: `blue.catbird.drive.v3|part`.
- Block size 384 KiB (`DriveFormat.blockSize`). A part holds at most 10 blocks. A file of one block or less is stored inline.
- One content record covers at most 4 GiB (10,923 blocks). Block hashes are packed bytes, never a JSON list.
- A batch holds at most 200 writes and 900,000 bytes of JSON, both including the head swap.
- Head keys are 12 digits, zero-padded, starting at `000000000001`.
- Swan returns `InvalidRequest` where the reference server returns `RecordNotFound`. Never branch on the error name of a failed commit. Read the head instead.
- Never log or store names, contents, keys or recovery codes outside the encrypted records, the Keychain and the private upload journal.
- Builds and tests run through `ctl run --slot xcode|cargo -- …`. Commit with `jj commit <paths> -m …`, never with Git.
- Every new Swift file joins the `ATProtoDrive` target. Test files join `ATProtoDriveTests`. The project lists files explicitly, so edit `ATProtoDrive.xcodeproj/project.pbxproj` for each.

**Test command** used below, with `<Suite>` replaced:

```bash
ctl run --slot xcode -- xcodebuild test -project ATProtoDrive.xcodeproj -scheme ATProtoDrive -destination 'platform=macOS' -derivedDataPath .build/DerivedData -skipMacroValidation -only-testing:ATProtoDriveTests/<Suite>
```

## Review Focus

1. **The answer to a commit is lost, and another Mac commits before this one checks.** The edit must be neither lost nor applied twice. (Task 4)
2. **The host hides the vault or the head of a drive this Mac has already opened.** Drive must stop, and never create a second vault or upload anything. (Task 3)
3. **A file changes on disk while it is being uploaded.** The upload fails with `fileChanged`, and no item refers to mixed contents. (Task 5)
4. **An empty file, a file of exactly 384 KiB, and one byte more.** Each must return its exact bytes. (Task 5)
5. **An item written by a newer app version.** It must survive a sync and a commit of other items unchanged, and refuse edits. (Task 2 and Task 4)

---

### Task 1: Keys and cipher

**Files:**
- Modify: `DriveLabyrinth/src/lib.rs`, `DriveLabyrinth/include/DriveLabyrinth.h`
- Create: `ATProtoDrive/Drive/V3/DriveV3Keys.swift`
- Test: `DriveLabyrinth/src/lib.rs` (existing test module), `ATProtoDriveTests/DriveV3KeysTests.swift`

**Interfaces:**
- Consumes: `DriveSpaceCipher.generateRecoveryCode()`, `DriveSpaceCipher.generateSalt()`, `DriveSpaceCipher.normalizeCode(_:)`.
- Produces, in C:

```c
size_t atd_labyrinth_v3_wrapping_key(
    const uint8_t *recovery, size_t recovery_len, const uint8_t *salt, size_t salt_len,
    const uint8_t *space_uri, size_t space_uri_len, uint8_t *output, size_t capacity);
size_t atd_labyrinth_v3_aead(
    bool open, const uint8_t *key, size_t key_len, const uint8_t *aad, size_t aad_len,
    const uint8_t *input, size_t input_len, uint8_t *output, size_t capacity);
```

- Produces, in Swift:

```swift
enum DriveV3Kind: String, Sendable { case vault, head, item, content }   // `collection: String`

struct DriveV3Keys: Sendable {
    let space: String
    init(drive: Data, space: String) throws            // 32 bytes, else DriveError.invalidData
    static func generate(space: String) -> DriveV3Keys
    func recordKey(_ kind: DriveV3Kind, id: UUID) throws -> String      // item and content only
    func seal(_ plain: Data, _ kind: DriveV3Kind, key: String) throws -> Data
    func open(_ sealed: Data, _ kind: DriveV3Kind, key: String) throws -> Data
    func vault(recoveryCode: String) throws -> DriveV3Vault
}
struct DriveV3Vault: Equatable, Sendable {
    let salt: Data, sealed: Data
    func open(space: String, recoveryCode: String) throws -> DriveV3Keys  // DriveError.invalidCode if wrong
    func toRecord() -> ATProtocolUnknown
    static func fromRecord(_ value: ATProtocolUnknown) throws -> Self
}
enum DriveV3Part {
    static func seal(_ plain: Data, key: Data) throws -> Data
    static func open(_ sealed: Data, key: Data) throws -> Data
}
```

- [ ] **Step 1: Write the failing Rust tests** in the existing module: `v3_wrapping_key_binds_code_salt_and_space` (changing any one input changes the 32-byte output, and a malformed code returns 0) and `v3_aead_round_trips_a_full_part` (seals `10 * 384 * 1024` bytes with a 32-byte key, output is input plus `OVERHEAD`, opening returns the input, and a changed AAD, key or byte returns 0).
- [ ] **Step 2: Run them.** `ctl run --slot cargo -- cargo test --locked --manifest-path DriveLabyrinth/Cargo.toml v3_` Expected: compile failure, functions not defined.
- [ ] **Step 3: Implement both functions.** The wrapping key uses `derive_space_key` with prefix `blue.catbird.drive.space.v3.wrap|`. The cipher uses `aead::seal` and `aead::decrypt_suite(Suite::DndkGcm, …)` with its own limit, `MAX_V3_INPUT = 4 << 20` bytes of plaintext. Leave `MAX_FRAME` alone, because the archive format depends on it. Follow the pointer checks, `catch_unwind` and clearing in the existing exported functions.
- [ ] **Step 4: Run the Rust tests and `cargo clippy --locked --all-targets -- -D warnings`.** Expected: all pass, no warnings.
- [ ] **Step 5: Write the failing Swift tests** in suite `DriveV3KeysTests`:

```swift
@Test func recordsOnlyOpenAtTheirOwnAddress() throws {
    let keys = DriveV3Keys.generate(space: spaceA)
    let id = UUID(), key = try keys.recordKey(.item, id: id)
    let sealed = try keys.seal(Data("x".utf8), .item, key: key)
    #expect(try keys.open(sealed, .item, key: key) == Data("x".utf8))
    #expect(throws: DriveError.invalidData) { try keys.open(sealed, .content, key: key) }
    #expect(throws: DriveError.invalidData) { try keys.open(sealed, .item, key: String(repeating: "0", count: 64)) }
    #expect(try keys.recordKey(.item, id: id) != keys.recordKey(.content, id: id))
}
@Test func vaultOpensWithItsCodeOnly() throws {
    let code = try DriveSpaceCipher.generateRecoveryCode(), keys = DriveV3Keys.generate(space: spaceA)
    let vault = try DriveV3Vault.fromRecord(keys.vault(recoveryCode: code).toRecord())
    let opened = try vault.open(space: spaceA, recoveryCode: code)
    let id = UUID()
    #expect(try opened.recordKey(.item, id: id) == keys.recordKey(.item, id: id))
    #expect(throws: DriveError.invalidCode) { try vault.open(space: spaceB, recoveryCode: code) }
    #expect(throws: DriveError.invalidCode) { try vault.open(space: spaceA, recoveryCode: DriveSpaceCipher.generateRecoveryCode()) }
}
@Test func aPartOpensAnywhereWithItsKey() throws   // seals 3,932,160 bytes with no Space in scope, opens them, and rejects another key
```

- [ ] **Step 6: Implement `DriveV3Keys.swift`.** Derive each purpose key (`head`, `item`, `content`, `name`) with CryptoKit `HKDF<SHA256>`, empty salt, info `blue.catbird.drive.v3|key|<purpose>`. A record key is lowercase hex HMAC-SHA256 under the `name` key of `<kind>|<lowercase UUID>`. The vault seals the 32-byte drive key under the wrapping key, with record key `self`.
- [ ] **Step 7: Run suite `DriveV3KeysTests`.** Expected: pass.
- [ ] **Step 8: Commit** as `ATProtoDrive: Add storage v3 keys and cipher`.

---

### Task 2: Record formats

**Files:**
- Create: `ATProtoDrive/Drive/V3/DriveV3Records.swift`
- Test: `ATProtoDriveTests/DriveV3RecordsTests.swift`

**Interfaces:**
- Consumes: `DriveV3Keys`, `DriveItem.Kind`, `DriveFormat`.
- Produces:

```swift
struct DriveV3ContentRef: Codable, Hashable, Sendable { let repo: String?; let key: String; let digest: Data }
struct DriveV3Version: Codable, Hashable, Identifiable, Sendable { let id: UUID; let date: Date; let size: Int64; let content: [DriveV3ContentRef] }
struct DriveV3Item: Hashable, Identifiable, Sendable {
    let id: UUID; var parent: UUID?; var name: String; let kind: DriveItem.Kind
    let created: Date; var modified: Date; var starred: Bool; var trashedAt: Date?; var versions: [DriveV3Version]
}
enum DriveV3Entry: Equatable, Sendable { case item(DriveV3Item), unknown(id: UUID, plain: Data) }  // `id: UUID`
struct DriveV3Content: Equatable, Sendable {
    struct Part: Equatable, Sendable { let key: Data; let blocks: Int; let blob: Blob }
    enum Body: Equatable, Sendable { case inline(Data), parts([Part]) }
    let version: UUID; let hashes: Data; let body: Body      // hashes: 32 bytes per block, in order
}
struct DriveV3Head: Codable, Equatable, Sendable { let sequence: Int; let count: Int; let digest: Data; let commit: UUID }
struct DriveV3Sealed: Equatable, Sendable { let key: String; let record: ATProtocolUnknown; let hash: Data }  // SHA-256 of `sealed`

enum DriveV3Codec {
    static func seal(_ entry: DriveV3Entry, _ keys: DriveV3Keys) throws -> DriveV3Sealed
    static func seal(_ content: DriveV3Content, index: Int, _ keys: DriveV3Keys) throws -> DriveV3Sealed
    static func seal(_ head: DriveV3Head, _ keys: DriveV3Keys) throws -> DriveV3Sealed
    static func entry(_ record: ATProtocolUnknown, key: String, _ keys: DriveV3Keys) throws -> (DriveV3Entry, hash: Data)
    static func content(_ record: ATProtocolUnknown, ref: DriveV3ContentRef, _ keys: DriveV3Keys) throws -> DriveV3Content
    static func head(_ record: ATProtocolUnknown, key: String, _ keys: DriveV3Keys) throws -> DriveV3Head
    static func headKey(_ sequence: Int) -> String
    static func stateDigest(_ hashes: [String: Data]) -> Data
}
```

- [ ] **Step 1: Write the failing tests** in suite `DriveV3RecordsTests`:
  - `anItemRoundTripsAndHidesItsName`: every field survives, and the encoded record contains neither the name nor the item UUID.
  - `stateDigestIgnoresOrderAndSeesEveryChange`: equal for two insertion orders, different after changing a hash, a key, or removing an entry. Pin one literal hex digest for a fixed two-entry input, computed independently with `shasum`.
  - `unknownKindsAndFieldsAreKept`: a sealed item with `"kind": "link"`, and one with an extra field `"color"`, both decode to `.unknown`. Sealing that entry again yields the same plaintext bytes.
  - `aRecordKeyMustMatchItsItem`: an item sealed correctly but whose inner ID derives another record key throws `invalidData`.
  - `aContentRecordMustMatchItsReference`: a different valid content record under the same key throws `invalidData`, because `ref.digest` differs.
  - `theLargestContentRecordFitsOneBatch`: 10,923 random hashes and 1,093 parts. The record inside a full `applyWrites` body with a head swap encodes to under 900,000 bytes.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Implement the codec.** Inner plaintext is JSON with sorted keys, dates as milliseconds since 1970 in an integer, and `Data` as base64. The record key for content uses the version ID, and the second and later records of a large version append `-1`, `-2` and so on to the HMAC input. An item decodes to `.unknown` when its kind or any field isn't one listed above. Blob references appear only in the outer `blobs` array, and the inner parts pair with them by position. The digest is SHA-256 of `blue.catbird.drive.v3|state` followed by each record key's ASCII bytes and its 32-byte hash, sorted by key.
- [ ] **Step 4: Run the suite.** Expected: pass. If the size test exceeds the limit, stop and lower the 4 GiB limit in the spec. Do not raise the batch limit.
- [ ] **Step 5: Commit** as `ATProtoDrive: Add storage v3 record formats`.

---

### Task 3: Host access, creating and opening a drive

**Files:**
- Create: `ATProtoDrive/Drive/V3/DriveV3Host.swift`, `ATProtoDrive/Drive/V3/DriveV3Store.swift`
- Test: `ATProtoDriveTests/DriveV3FakeHost.swift`, `ATProtoDriveTests/DriveV3OpenTests.swift`

**Interfaces:**
- Consumes: Tasks 1 and 2, `DriveVaultKeyStore`, `AccountStore.Account`, `SpacePolicySummary`.
- Produces:

```swift
enum DriveV3Write: Sendable { case create(DriveV3Kind, key: String, ATProtocolUnknown), update(DriveV3Kind, key: String, ATProtocolUnknown), delete(DriveV3Kind, key: String) }
struct DriveV3Listed: Sendable { let key: String; let record: ATProtocolUnknown? }
struct DriveV3Changes: Sendable { let itemKeys: Set<String>; let rev: String }

protocol DriveV3Host: Sendable {
    func checkPolicy() async throws                                    // DriveError.wrongPolicy unless personal
    func list(_ kind: DriveV3Kind, values: Bool) async throws -> [DriveV3Listed]     // every page
    func read(_ kind: DriveV3Kind, key: String) async throws -> ATProtocolUnknown?   // nil when absent
    func changes(since rev: String) async throws -> DriveV3Changes?    // nil when the log can't answer
    func latestRev() async throws -> String?
    func apply(_ writes: [DriveV3Write]) async throws
    func upload(_ bytes: Data) async throws -> Blob                    // DriveError.tooLarge on 413 or BlobTooLarge
    func download(_ cid: String) async throws -> Data
}
struct DriveV3PetrelHost: DriveV3Host { init(account: AccountStore.Account, space: SpaceRef) }

struct DriveV3Mark: Codable, Equatable, Sendable { let sequence: Int; let digest: Data }
protocol DriveV3MarkStore: Sendable { func mark(for space: String) throws -> DriveV3Mark?; func setMark(_ mark: DriveV3Mark?, for space: String) throws }
struct KeychainDriveV3MarkStore: DriveV3MarkStore; final class InMemoryDriveV3MarkStore: DriveV3MarkStore

struct DriveV3State: Equatable, Sendable { var sequence: Int; var rev: String?; var entries: [UUID: DriveV3Entry]; var hashes: [String: Data] }

actor DriveV3Store {
    init(space: String, host: any DriveV3Host, vaultStore: any DriveVaultKeyStore, marks: any DriveV3MarkStore)
    func create(recoveryCode: String) async throws -> DriveV3State
    func unlock(recoveryCode: String) async throws
    func sync(from cached: DriveV3State?) async throws -> DriveV3State
}
```

- Add `case rolledBack` to `DriveError`: "Your server returned an older copy of this drive than this Mac has already seen. Nothing was changed."

`DriveV3FakeHost` is an actor with the server's real rules: a batch is applied whole or not at all, creating an existing key or deleting a missing one fails it, and at most 200 writes are accepted. It throws a bare `ATProtoXRPCError(error: "InvalidRequest", …)`, as Swan does. Test switches: `hide(kind)`, `rollBack(to: Snapshot)`, `omitItem(key)`, `loseNextResponse()` (applies, then throws `URLError(.networkConnectionLost)`), `beforeNextApply(_:)` (runs a closure first, to race another client), `forgetLog()`, `maximumBlobBytes`, `forgetBlob(cid)`, and `requests`, a list of every call made.

- [ ] **Step 1: Write the fake host, then the failing tests** in suite `DriveV3OpenTests`:
  - `creatingWritesTheVaultAndFirstHeadTogether`: exactly one `apply`, containing the vault at `self` and the head at `000000000001`. The state is empty with sequence 1.
  - `losingTheCreationRaceKeepsNoCode`: another client creates first. `create` throws `.conflict`, and the vault store holds no recovery code for this Space.
  - `aLostCreationResponseStillSucceeds`: with `loseNextResponse()`, `create` returns sequence 1 and keeps its code.
  - `aSecondMacNeedsTheCode`: `sync` throws `.vaultLocked`, a wrong code throws `.invalidCode`, and the right one syncs.
  - `hidingTheVaultOrHeadStops`: after one sync, hiding the vault throws `.vaultMissing`, and hiding the head throws `.rolledBack`. `create` throws `.conflict` in both cases. No `apply` is recorded.
  - `anUnchangedDriveMakesOneRequest`: `sync(from: state)` records exactly one request, a head list.
  - `anOlderStateIsRefused`: `rollBack` to an earlier snapshot throws `.rolledBack`, with and without a cached state. So does the same sequence with another digest.
  - `anOmittedItemIsRefused`: `omitItem` throws `.invalidData` after three attempts and one full listing. The mark is unchanged.
  - `aForgottenLogFallsBackToListing`: `forgetLog()` still syncs correctly.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Implement `sync` as in spec §6.4.** Fetch changed items singly up to 50, otherwise list all with values. List the head first and stop if it matches the cached state. Otherwise call `latestRev()`, list the head again and then read the changes. The saved `rev` is then never newer than the state it belongs to. Exactly one head must exist, and zero or several count as changed underneath, so retry. Save the mark only after the digest and count match.
- [ ] **Step 4: Implement `create`.** Refuse with `.conflict` if a mark or vault state already exists for this Space. Store the code and vault state before the batch, as `SpaceDriveStorage.publishVault` does. On failure, read the vault: if it equals ours, continue; if it is another, remove our code and throw `.conflict`; if it is absent, keep the code and rethrow.
- [ ] **Step 5: Implement `DriveV3PetrelHost`** over `applyWrites`, `listRecords` (limit 1,000), `getRecord`, `listRepoOps` (`excludeValues: true`), `getLatestCommit`, `repo.uploadBlob` and `space.getBlob`. Copy the account check in `DriveSpaces.checkAccount()` into every call, and pass `validate: false`. Check that a downloaded blob matches its CID.
- [ ] **Step 6: Run the suite.** Expected: pass.
- [ ] **Step 7: Commit** as `ATProtoDrive: Create, open and sync storage v3 drives`.

---

### Task 4: Committing changes

**Files:**
- Create: `ATProtoDrive/Drive/V3/DriveV3Commit.swift` (an extension of `DriveV3Store`, plus the batch planner)
- Test: `ATProtoDriveTests/DriveV3CommitTests.swift`

**Interfaces:**
- Consumes: Task 3.
- Produces:

```swift
struct DriveV3Edits: Sendable {
    var put: [DriveV3Item]; var remove: Set<UUID>
    var contents: [DriveV3Sealed]          // new content records, already sealed
    var dropContents: Set<String>          // keys of content records no version needs any more
}
enum DriveV3Batches { static func plan(_ edits: DriveV3Edits, on state: DriveV3State, _ keys: DriveV3Keys) throws -> [DriveV3Batch] }
struct DriveV3Batch: Sendable { let contents: [DriveV3Sealed]; let put: [DriveV3Item]; let remove: Set<UUID>; let dropContents: Set<String>; var movesHead: Bool { get } }

extension DriveV3Store {
    /// Throws `DriveError.conflict` when another Mac committed first. The caller syncs, merges and tries again.
    func commit(_ edits: DriveV3Edits, on state: DriveV3State) async throws -> DriveV3State
}
```

- [ ] **Step 1: Write the failing tests** in suite `DriveV3CommitTests`:
  - `aRenameIsOneSmallBatch`: in a 10,000-item drive, one `apply` with one update, one head delete and one head create, under 10,000 bytes encoded.
  - `ofTwoMacsExactlyOneWins`: two stores commit from the same state. One throws `.conflict`, and the host holds one new item and one head.
  - `aMacFarBehindIsRefused`: a commit from sequence 1 when the host is at 4 throws `.conflict` and writes nothing.
  - `aLostResponseIsNotAppliedTwice`: with `loseNextResponse()`, `commit` returns sequence N+1 after exactly one successful `apply`.
  - `aLostResponseFollowedByAnotherCommit`: the response is lost, then another client commits N+2. `commit` throws `.conflict`, a sync shows both edits, and committing the same edit again changes nothing visible.
  - `aFailedCommitWithAnUnchangedHeadKeepsItsError`: the original error is rethrown, not `.conflict`.
  - `foldersComeBeforeTheirContents`: 500 new items under nested folders give batches of at most 200 writes and 900,000 bytes. After every prefix of batches, each item's parent exists.
  - `aVeryLargeVersionWritesItsContentFirst`: an item whose three content records can't share a batch gives content-only batches with `movesHead == false`, then one batch with the item.
  - `itemsFromANewerVersionSurvive`: an `.unknown` entry keeps its hash through a commit of another item, and `put` or `remove` on its ID throws `.readOnly`.
  - `aPolicyChangeStopsTheCommit`: `checkPolicy` failing means no `apply`.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Implement the planner.** Sort new folders by depth, then files, then removals with children before parents. Keep an item in the same batch as its content records when they fit together. Drop contents only in or after the batch that stops referring to them.
- [ ] **Step 4: Implement `commit`.** Check the policy before every batch. Each head carries a fresh `commit` UUID. After any error, list the head: our UUID means success, an unchanged sequence means rethrow, and anything else means `.conflict`. Update the mark after each batch that moves the head.
- [ ] **Step 5: Run the suite.** Expected: pass.
- [ ] **Step 6: Commit** as `ATProtoDrive: Commit storage v3 changes atomically`.

---

### Task 5: File contents

**Files:**
- Create: `ATProtoDrive/Drive/V3/DriveV3Contents.swift`, `ATProtoDrive/Drive/V3/DriveV3Journal.swift`
- Test: `ATProtoDriveTests/DriveV3ContentsTests.swift`

**Interfaces:**
- Consumes: Tasks 1 to 4.
- Produces:

```swift
struct DriveV3Upload: Codable, Equatable, Sendable { let version: UUID; let firstBlock: Int; let hashes: Data; let key: Data; let blob: Blob; let date: Date }
actor DriveV3Journal {
    init(file: URL)                                   // private file, mode 0600, written atomically
    func uploads(for version: UUID) throws -> [DriveV3Upload]
    func add(_ upload: DriveV3Upload) throws
    func finish(_ version: UUID) throws
}
struct DriveV3Prepared: Sendable { let version: DriveV3Version; let contents: [DriveV3Sealed]; let resumed: Bool }  // true if journaled parts were used

extension DriveV3Store {
    func prepare(version: UUID, date: Date, size: Int64, reusing earlier: [DriveV3Content], journal: DriveV3Journal,
                 progress: DriveProgress, block: @Sendable (Int) async throws -> Data) async throws -> DriveV3Prepared
    /// Prepares and commits. `edits` receives what `prepare` returned and builds the change.
    func save(version: UUID, date: Date, size: Int64, reusing earlier: [DriveV3Content], journal: DriveV3Journal,
              on state: DriveV3State, progress: DriveProgress, block: @Sendable (Int) async throws -> Data,
              edits: @Sendable (DriveV3Prepared) throws -> DriveV3Edits) async throws -> DriveV3State
    func content(of version: DriveV3Version) async throws -> [DriveV3Content]
    func block(_ index: Int, of contents: [DriveV3Content], size: Int64) async throws -> Data
}
```

`prepare` reads each block twice, once to hash it and once to upload it, so it never holds more than four parts in memory.

- [ ] **Step 1: Write the failing tests** in suite `DriveV3ContentsTests`:
  - `sizesAroundTheBlockLimitRoundTrip`, parameterised over 0, 1, 393,215, 393,216, 393,217, 3,932,160 and 3,932,161 bytes. The first four use no blobs, the next two use one, and the last uses two.
  - `aHundredMiBUploadUsesTwentySevenBlobs`: 27 uploads and one `apply`, at most five other requests, and never more than four uploads at once.
  - `anInterruptedUploadResumes`: fail after 10 parts, reopen the journal from disk and call `prepare` again. Only 17 more uploads happen.
  - `aChangedFileIsRefused`: `block` returns different bytes the second time. `prepare` throws `.fileChanged`.
  - `anUnchangedPartIsReused`: changing the last block of a 100 MiB file uploads one part.
  - `aSmallerBlobLimitIsRespected`: with `maximumBlobBytes = 2_000_000`, parts of 5 blocks work. With 1,000,000, parts of 2 work.
  - `aDiscardedUploadIsSentAgain`: resume an upload of 3 parts after `forgetBlob` on one of them. The first `apply` fails, `save` uploads all 3 again and succeeds. With nothing resumed, the same refusal is rethrown after one attempt.
  - `aDamagedPartIsRefused`: a changed byte in a stored blob throws `.invalidBlock`.
- [ ] **Step 2: Run the suite.** Expected: compile failure.
- [ ] **Step 3: Implement.** Try part sizes of 10, 5, 2 and 1 blocks, moving down on `.tooLarge`, and keep the size that worked for the rest of the session. Reuse an earlier part when the same run of block hashes exists in one earlier part. In `save`, if the server refuses the commit, the head hasn't moved and `resumed` is true, clear this version's journal, prepare again and commit once more. A network error or `.conflict` is rethrown. Don't look for missing parts by downloading them, because `space.getBlob` serves only blobs a record already refers to. Clear the journal entry after a successful commit. An empty version has no blocks and no content records.
- [ ] **Step 4: Run the suite.** Expected: pass.
- [ ] **Step 5: Commit** as `ATProtoDrive: Store file contents as encrypted parts`.

---

### Task 6: Prove it against Swan

**Files:**
- Modify: `Integration/Swan/Client/DriveRoundTrip.swift`, `Integration/Swan/Channel.swift`, `Integration/Swan/DriveRoundTrip.swift`, `script/test_swan.sh`
- Modify: `docs/DECISIONS.md`

**Interfaces:**
- Consumes: everything above. `DriveV3PetrelHost` needs an app account, so the test client supplies its own `DriveV3Host` that sends the same Petrel request types through the existing pipe.

- [ ] **Step 1: Extend the pipe.** Add an optional `contentType` to `DriveRequest`, so blob uploads are sent as `application/octet-stream`. The server half sends JSON when it is absent.
- [ ] **Step 2: Add the v3 round trip to the client:** create a drive, save a 5-byte file, a 1 MiB file and a nested folder, sync a second store from nothing, compare every byte, rename, race eight commits and require exactly one winner, delete a file, and sync again. Copy the `Drive/V3` sources in `script/test_swan.sh`.
- [ ] **Step 3: Grant the test token** `blob:application/octet-stream` beside the scope read from `AccountStore.swift`. The app's own scope changes in the second plan.
- [ ] **Step 4: Run it.** `ctl run --slot xcode -- ./script/test_swan.sh --jobs 6` Expected: the existing round trip and the v3 one both pass.
- [ ] **Step 5: Run the full app tests** with the test command, without `-only-testing`. Expected: no failures, and today's storage tests are unchanged.
- [ ] **Step 6: Record any decision that departed from the spec** in `docs/DECISIONS.md`, and correct the spec where a test proved it wrong.
- [ ] **Step 7: Commit** as `ATProtoDrive: Test storage v3 against Swan`.
