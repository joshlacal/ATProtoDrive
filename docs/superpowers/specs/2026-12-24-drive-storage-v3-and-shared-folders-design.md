# Drive storage v3 and shared folders

**Status:** Direction set by Josh on 2026-12-24: build Mode 1 (§3) first. Nothing here is built yet.

ATProtoDrive keeps a person's files in a private ATProto Space on their account server. Today every small change, even a rename, uploads the whole file list again, and nothing is ever removed from the server. This design replaces that with one small encrypted record per file, larger upload pieces for big files, and syncing that fetches only what changed. It then builds shared folders on the same format: several people can edit, and their servers cannot read the contents.

It works in two modes that share one format. The first needs nothing beyond each person's own account server. The second adds an optional service later, for large groups and paid storage.

Storage and sharing ship separately. Storage comes first, because changing the format gets harder once real files are in it. The current behavior is described in [Drive and recovery](../../drive-and-recovery.md), and past choices are in the [decision log](../../DECISIONS.md).

## 1. Terms

- **Space:** a private area on an account server, with its own access rules.
- **Repo:** one account's records inside a Space. Each person can write only to their own.
- **Host:** the server holding a Space or repo. It is trusted to store data, not to read it or to be truthful about it.
- **Batch:** one `com.atproto.space.applyWrites` request. Either every write in it happens or none does.
- **Block:** 384 KiB of a file, the unit Drive already hashes and caches.
- **Part:** up to 10 consecutive blocks (3.75 MiB), encrypted and uploaded as one blob.
- **Head:** the single record naming the current state of a repo.

## 2. Goals and limits

**Storage goals**

1. A rename, move, star or trash costs the same on a drive of 10 files or 10,000.
2. A 100 MiB file uploads in 27 pieces, not 267.
3. Checking for changes takes one request when nothing changed.
4. Permanently deleting a file removes its records and lets the host reclaim its bytes.
5. Two Macs editing at once never silently overwrite each other.
6. A host that hides, alters or rolls back data is detected by any Mac that has synced before.
7. Archives (`.atdlock`) and `atd-recover` keep working unchanged.

**Sharing goals**

1. A folder can have several people, each able to view or to edit.
2. Hosts see who is in a folder, and the sizes and times of changes. They do not see names or contents.
3. Someone who is removed cannot read anything written by a Mac that has seen the removal. Every Mac checks for one immediately before it writes.
4. Moving a large file from My Drive into a shared folder does not upload it again.

**Not in scope:** public links, live co-editing, comments, per-file permissions inside a shared folder, and phone or web clients.

**This would be a failure even if it worked:** losing someone's only copy of a file in a merge, showing a folder as private when its host can read it, or needing a server of our own in Mode 1.

## 3. Two modes

| | Mode 1: no extra server | Mode 2: Drive service |
|---|---|---|
| Needs | Each person's own account server (PDS) | The same, plus a service we or someone else runs |
| Good for | One person, families, small teams | Large groups, large storage |
| Who manages people | The folder's owner, from their Mac | Several admins, at any time |
| Where files live | In the account of whoever added them | In the group's account on the service |
| Merging | Every Mac | Every Mac, starting from a snapshot |
| When | Now: stages 0 to 5 | Later, with its own design |

**Mode 1 is local-first.** Every Mac keeps the full file list and works from it, online or not. Changes save locally first and sync in the background. File contents are kept offline or fetched when opened, as the person chooses. The PDS is the always-on copy that Macs meet through, so they don't have to be awake together. Labyrinth encrypts everything before it leaves the Mac.

**Mode 2 uses the same records and keys.** It adds:

- **A managed Space.** Spaces lets a folder name a service that decides who has access. Admins sign changes and the service carries them out.
- **A group account,** so a folder doesn't depend on one person's account.
- **Snapshots** of the merged folder, encrypted and signed by an admin's Mac, so a newcomer needn't read every editor's repo.
- **Bulk storage.** The service is itself a PDS-compatible host, such as Swan, keeping blobs in R2 or other S3-compatible storage. A CDN can serve them, because parts are encrypted and never change.

The service never holds a folder key. Anyone can host one, and Mode 1 never depends on it.

**What Mode 1 must do now so Mode 2 stays possible**

1. The signed member list has an Admin role from the start. Until Mode 2, only the owner holds it.
2. Folder keys and the member list may span several records. One holds roughly 600 people.
3. A part's encryption doesn't name its Space or account. A folder can then move to a group account by copying encrypted parts between hosts and sealing only the small records again.
4. Clients refuse to write to a folder whose rules they don't know, so an old app can't damage a managed one.

### Direct Mac-to-Mac transfer

[iroh](https://github.com/n0-computer/iroh) connects two devices directly by public key. It is a good fit as a shortcut: a Mac that needs a part asks another Mac in the same folder first, then falls back to the PDS. It can't replace the PDS, because two Macs are rarely awake at the same time.

- **Nothing depends on it.** The records always come from the PDS, and each part is checked against them whoever sent it.
- **It speeds up downloads only.** A part must still reach the PDS before its file is saved, so upload limits stay.
- **Local network first, with relays off.** When a direct connection fails, iroh by default uses public relay servers run by others. They can't read the data, but they see network addresses and timing. Using them would be a setting that explains this.
- **Checked on 2026-12-24:** iroh is at 1.7.0. Its file-transfer library, iroh-blobs, says its current version is not yet production quality, so Drive would use its own small request format over iroh.

## 4. What the servers do

Read from the source of the reference server (`bluesky-social/atproto`, `main`) and Swan on 2026-12-24. Bluesky's hosted limits may differ from the reference defaults.

| Fact | Consequence |
|---|---|
| A batch is one transaction. Creating a record that exists, or updating or deleting one that doesn't, fails the whole batch. Both servers do this. | A safe "only if unchanged" commit is possible (§6.3). |
| The reference server names these errors. Swan returns a plain `InvalidRequest`. | Drive must re-read the head to learn why a batch failed. |
| A batch holds at most 200 writes and about 1,000,000 bytes of JSON. | Large imports take several commits. |
| Writes cost points: create 3, update 2, delete 1. The defaults are 5,000 an hour and 35,000 a day. | Fewer, smaller writes matter more than bytes. |
| Blobs are 5 MiB at most by default, with 1,000 uploads a day. | Small files must not use blobs. |
| The reference server deletes a blob once no record refers to it. A blob kept by another record in the same batch survives. | Deleting records is enough to reclaim space there. Swan keeps the bytes and needs a fix (§10). |
| `listRepoOps(since)` lists changes by record, but can't filter by collection. | Ask for it without values, then fetch the items needed. |
| Importing a repo clears its change log. | The change log is a shortcut, never proof (§6.4). |
| `listWriters` returns every writer's latest revision in one call. | One request shows which members of a shared folder changed something. |

## 5. Approaches considered

### Storage

| Approach | For | Against |
|---|---|---|
| **A. One record per file (chosen)** | Edits cost the same at any size. The server's change log maps directly to files. Merging already works per file. | Needs its own check that the host returned everything. Large imports use more points. |
| B. Full snapshot plus a log of changes | Smallest change from today. | Snapshots still grow with the drive. Replaying and compacting logs is new work, and concurrent compaction is hard to make safe. |
| C. A tree of folder records, like Git | One root hash proves the whole state. | Every edit rewrites each folder above it. A folder with many files is again one large record. |

### Sharing

| Approach | For | Against |
|---|---|---|
| **A. Each person writes to their own repo; every Mac merges (chosen)** | Fits how Spaces work. Needs no server of ours. | Needs merge rules, and files live in the account of whoever added them. |
| B. Only the owner writes | Simple, no merging. | Not a shared folder. Close to today's Share a Copy. |
| C. A shared account everyone signs in to | One repo and one head. | Shared credentials, no record of who did what, and removal means changing them for everyone. |

## 6. Storage v3

### 6.1 Records

A v3 drive is a new personal Space, `at:space/<did>/blue.catbird.drive.library/main`. The current drive stays at `…/self` until migration finishes (§7).

| Collection | Key | Contents |
|---|---|---|
| `blue.catbird.drive.vault` | `self` | The drive key, encrypted with a key derived from the recovery code |
| `blue.catbird.drive.head` | 12-digit sequence number | The current state. Exactly one exists. |
| `blue.catbird.drive.item` | keyed hash of the item's ID | Name, parent, dates, star, trash state and version list |
| `blue.catbird.drive.content` | keyed hash of the version's ID | How to rebuild one version of one file |

Every record except the vault has this shape. `blobs` appears only on content records, and stays readable so the host knows which blobs to keep:

```json
{ "$type": "blue.catbird.drive.content", "v": 3, "key": 1, "sealed": "<bytes>", "blobs": ["<blob refs>"] }
```

`key` is the version of the Space key that sealed the record. It is always 1 in a personal drive.

**Item, once decrypted.** Today's `DriveItem`, except that each version lists `id`, `date`, `size` and one or more content pointers: `{ repo?, key, digest }`. One content record describes up to 4 GiB, and larger files use several in order. `digest` is the SHA-256 of the content record's `sealed` bytes. `repo` is absent in a personal drive.

**Content, once decrypted.** The ordered SHA-256 of every block, plus one of:

- `inline`: the bytes themselves, for a file of one block (384 KiB or less).
- `parts`: for each blob in order, a random 32-byte key and its block count.

The block hashes are packed as bytes. At 4 GiB that gives a batch of about 881 KB. A JSON list of hashes would be about 1.24 MB, which the server refuses.

Renaming or moving a file rewrites only its item. An item never holds block lists, so listing a drive stays small.

**Unknown data is kept.** A client that meets an item kind or field it doesn't know preserves it, shows the item as needing an update, and refuses to edit it. Shared folders depend on this.

### 6.2 Keys

```text
recovery code + salt + Space address → wrapping key → opens the drive key (random, 32 bytes)
drive key → item, content and head encryption keys
          → record-name key
          → sharing identity seeds (§8.2)
each part → its own random key, stored in its content record
```

- Encryption stays Labyrinth's AES-256-DNDK-GCM. Each record's authenticated data is `blue.catbird.drive.v3|<kind>|<Space address>|<record key>`, so a host can't swap one record for another.
- Today's keys come directly from the recovery code. A random drive key lets the code change later without encrypting every file again.
- Part keys let a file move between Spaces without re-encrypting it (§8.5). A part's authenticated data is only `blue.catbird.drive.v3|part`, with no Space or account (§3).
- The Rust bridge accepts at most 1 MiB per call. It needs a larger limit for parts.
- **v3 drives are always encrypted.** The unencrypted option goes away, and with it the need to trust a host about whether a drive is encrypted.

### 6.3 Saving a change

Every commit is one batch:

1. Create or update the items, and create any new content records.
2. Delete `head/<N>`.
3. Create `head/<N+1>`.

If another Mac committed first, `head/<N>` is gone and the whole batch fails. A Mac that has been offline for months fails the same way. Keeping old numbered records and deleting them later would not be safe, because an old number could then be reused.

The head, once decrypted, holds the sequence number, the item count and a **state digest**: the SHA-256 of a fixed prefix followed by every item's record key and the SHA-256 of its `sealed` bytes, sorted by key. It also covers `pin` and `folderKey` records (§8) wherever a repo has them. Sequence numbers always rise but may skip.

The head also holds a short **history**: the first 6 bytes of the last 64 state digests, and up to 16 *rewinds*. A rewind is a pair of numbers left by a repair (§6.4). It says that the states between them were lost when a server was restored.

**Order of work for a file**

1. Check the Space's access policy once.
2. Upload its parts, up to four at a time.
3. Check the policy again.
4. Commit the batch.

Uploaded parts are listed in a local journal, so an interrupted upload resumes. The server may have discarded parts from an old upload, and won't always say so. If it refuses a commit that used resumed parts, Drive uploads that file's parts again, once.

**After any failed or unanswered commit,** Drive reads the head and syncs:

- **Head is still N:** the write didn't happen. Retry, or report the error.
- **Head has moved:** merge the pending edits with the new state. An edit that did land already matches the server, so nothing is applied twice.

**Large operations** are split into batches that are each valid alone: folders before their contents, and an item with its content. When the content is too big to share a batch with its item, it is written first, without moving the head. The state digest doesn't cover content records, so other Macs notice nothing until the item arrives. If the item never does, Drive deletes the unused content. An interrupted import leaves whole files, never broken ones.

### 6.4 Syncing

1. List the head collection. If the head is unchanged, stop. This is the single request in goal 3.
2. Otherwise call `listRepoOps(since: last revision, excludeValues: true)`.
3. Fetch the items that changed. Above 50, list the whole item collection instead, 1,000 per page.
4. Recompute the state digest and compare it with the head.
5. On a mismatch, start again, since another Mac may have written meanwhile. After three tries, list everything. If that still fails, stop with an integrity error and keep the last good copy.

Content records are fetched only when a file is opened, kept offline or exported.

**Rollback check.** Each Mac stores the highest sequence number and digest it has accepted, in the Keychain beside its encryption marker. A lower number, or the same number with another digest, stops the sync. This also covers Macs without an offline copy, which today's format doesn't.

**When the rollback is legitimate,** such as a host restored from a backup, Drive must not lock the person out. It shows what the server's copy is missing and offers **Repair from This Mac**. After confirmation, Drive uploads the missing items it has contents for, lists those it doesn't, and commits a head numbered above the highest it has seen. That head records the rewind.

**Other Macs after a restore.** A higher number alone doesn't show that a head includes everything a Mac has seen. Before merging, a Mac with an offline copy looks up its last synced state in the head's history. If that state was lost, whatever the server lacks was lost too, not deleted. The Mac then adds its own files instead of removing them. Where both have a file, the newer contents count, all versions stay, and the server's name and place count unless this Mac has unsent changes. A file deleted after the restore can come back this way.

The digests also cover a Mac that never noticed the restore and carried on from the older copy, so no repair took place. They reach back 64 commits. A Mac that was away for longer than that, with no repair in between, can't tell and treats missing files as deleted.

### 6.5 Merging

The current rules in `DriveCatalog.merge` stay: edits to different items combine, and edits to the same item ask the person. v3 adds permanent deletion:

| This Mac | Server | Result |
|---|---|---|
| Unchanged | Deleted | Deleted |
| Deleted | Unchanged | Deleted |
| Deleted | Edited | The edit wins and the file stays |
| Edited, contents on this Mac | Deleted | The file is uploaded again as a new item |
| Edited, contents not on this Mac | Deleted | Deletion stands, and Drive says which edit was dropped |
| Added or moved an item into a folder | Folder deleted | The item goes to the top of My Drive |

### 6.6 Cleaning up

- **Old file lists** no longer exist, so there is nothing to clean up.
- **Trash** is emptied only when the person does it. Permanent deletion works on trashed items only, and asks first.
- **Previous versions** can be removed per file, or for the whole drive by age.
- **Automatic limit:** a file keeps at most 500 versions. The oldest goes when the next is saved.
- **Finder's Delete** keeps its current meaning and moves the item to Drive's Trash.

A new version of a large file reuses unchanged parts from earlier versions of that file. The content records share the blob, and the host keeps it while either exists.

### 6.7 Costs

Calculated from the reference limits in §4, not measured.

| Action | Today | v3 |
|---|---|---|
| Rename in a 10,000-file drive | About 7.5 MB, 21 records | Under 3 KB, 6 points |
| Renames per hour, same drive | About 80 | About 830 |
| Save a small file | Contents plus the whole list | Contents plus 9 points |
| Upload 100 MiB | 267 records, about 530 requests | 27 blobs and one commit |
| Large-file uploads per day | About 4.3 GiB, 0.6 GiB an hour | About 3.7 GiB, no hourly blob cap |
| Import small files | Limited by blocks | About 830 an hour, 5,800 a day |
| Check for changes | All revision keys, 100 per page | One request |

**Two honest weak spots.** The daily ceiling for large files is slightly lower than today. Importing 10,000 small files would take about two days on a host with these limits. Packing several small files into one content record would help, but complicates deletion, so it is left out until someone needs it. When a limit is hit, Drive pauses, says when it will resume, and continues by itself.

### 6.8 Changes in the app

- `SpaceDriveStorage` gets a v3 sibling. The `DriveStorage` protocol stays the boundary, and v3 works out which items changed by comparing catalogs.
- `DriveVersion` stops carrying block lists in memory. Storage returns them on request.
- The archive writer asks for the block lists before it writes. The archive format does not change.
- `DriveReplica` also stores the last server revision and each item's sealed hash.
- Sign-in requests one more permission, `blob:application/octet-stream`. Existing accounts must reconnect once.
- If a host refuses a part as too large, Drive retries with 5, 2 and then 1 block per part.

## 7. Moving an existing drive

Migration copies into the new Space, and the old drive stays usable throughout. Item and version IDs are preserved.

1. Create `…/main` and its vault, using the same recovery code. For an unencrypted drive, Drive generates a code, but shows it as final only after the server confirms this Mac's vault. If another Mac created the vault first, this Mac discards its own code and asks for the other one.
2. Copy every file and version. After each commit, read the new records and blobs back and check them against the original hashes. Large drives may take days because of upload limits, and progress survives a restart.
3. Copy whatever changed in the old drive meanwhile. Repeat until nothing has.
4. Sync the new drive from scratch on this Mac. Check its digest, and that every item and version in the old drive has a verified copy. Stop here on any mismatch.
5. Write the old drive's next revision with `format: 3` and the new address. If another Mac wrote that revision first, return to step 3.
6. Offer to delete the old Space.

Step 5 is what switches everyone over. Older app versions reject an unknown format, so they stop and cannot write to the abandoned drive. Before that revision exists, v3 clients keep using the old drive. After it, they use the new one. Until step 6 the old Space is intact, so anything found wrong later can be copied again.

**Edits waiting on another Mac.** A Mac with unsynced changes keeps its last synced catalog, its edits and the contents of those edits locally. After updating, it merges them into the new drive by item ID, using §6.5. It needs nothing from the old Space, so step 6 is safe while such a Mac is offline.

Step 6 is permanent, so it needs explicit confirmation. It also removes unencrypted records left from before a drive was encrypted, which today's upgrade can't do.

## 8. Shared folders

### 8.1 What people see

```text
My Drive
├── Documents
├── Lake house            shared · 3 people
│   ├── Budget.xlsx       changed by Dana, 10:42
│   └── Keys.pdf
└── Photos
```

- **Share Folder…** picks people and gives each View or Edit. In Mode 1, only the owner manages people.
- A folder is limited to 100 people, of whom 20 can edit. These are starting limits, to be raised if testing allows.
- The owner sends the folder's address by any means. It grants nothing by itself.
- The recipient opens it, sees who owns it, and chooses where it appears in their My Drive.
- It shows up in Finder inside My Drive like any other folder.

### 8.2 Knowing who you're sharing with

Each person who turns on sharing gets a **sharing identity**: a Labyrinth encryption key (X25519 with ML-KEM-768) and a signing key. Both derive from their drive key, so all their Macs share them. The public halves go in `blue.catbird.drive.sharingKey/self` in their public repo. **That record publicly shows the account uses ATProtoDrive sharing,** and the app says so before creating it.

- Someone who hasn't turned on sharing can't be added yet. The app says what they need to do.
- The first key seen for a person is remembered in the owner's drive, in a `blue.catbird.drive.pin` record that the state digest also covers.
- A changed key blocks sharing with that person until the owner accepts it.
- Two people can compare a safety number. This is the only defense against a host that lies about a key the first time.

**Alternatives rejected.** Reusing chat encryption identities would limit sharing to people enrolled in a chat service. A secret inside an invite link avoids the public record, but anyone who obtains the link gets in.

### 8.3 Folder records

A shared folder is a Space, `at:space/<owner>/blue.catbird.drive.folder/<id>`, with a member list. Each editor's repo there has its own head, items and content, as in §6. The owner's repo also holds:

- `blue.catbird.drive.folderKey/<n>`: folder key *n*, encrypted once for each person, plus the encrypted previous key and the encrypted list of people and roles. The owner signs it. The list also names former editors, with the last head accepted from each (§8.6).

Someone added later opens the newest key and follows the chain back, so they can read what is already there. The invite screen says this.

Each person's My Drive holds an item of kind `shared`, with the folder's address and newest key. Their other Macs open the folder from that.

Heads in a shared folder are signed by their writer. A reader accepts a repo only if the signature matches that person's remembered key, and the owner's signed list either gives them Edit or accepts them up to that head.

The owner's state digest covers the folder keys, so a host can't quietly omit a new one. Each editor's head also names the newest folder key that editor has seen. A Mac that sees a higher number than the owner's repo offers stops writing to the folder.

### 8.4 Merging several people's changes

There is no atomic commit across repos, so every Mac computes the same result from the same records.

Each shared item carries a **version vector**: how many edits by each person it includes. For each item, a Mac:

1. Collects every accepted record for it.
2. Discards each record whose vector is included in another's. This must finish before any winner is chosen, or Macs could disagree.
3. If several remain, the edits were concurrent. The record with the highest single count wins, then the lowest account ID.
4. Shows each remaining record with different contents as its own item, such as "Budget (Dana's copy).xlsx".

**Contents are never dropped by a merge.** The copy in step 4 has an ID computed from the original item and the version, so every Mac shows the same one. The next edit to the original must save every such copy as a real item in the same batch, before its vector may include the records they came from. If two Macs save the same copy, they write the same item.

**Other conflicts**

- Two items with the same name both show. The one with the higher item ID gets a number.
- Concurrent moves can put folders inside each other in a loop of any length, such as A in B, B in C and C in A. In each loop, the folder with the highest ID moves to the top of the shared folder, and the others stay where they were put. A folder has one parent, so it can be in only one loop, and every Mac gets the same result.
- An item whose folder was deleted moves to the top of the shared folder.

**Deletion**

- Deleting leaves a marker, since other people's repos still hold older records.
- A concurrent edit survives a deletion only if it saved new contents, because those are in the editor's own repo. A concurrent rename or move does not bring a file back.
- Saving a copy again after it was deleted does not bring it back either.
- Contents are removed seven days after the marker, by the Mac of whoever uploaded them, and only if no current item uses them.

Changes are found with one `listWriters` call per folder, then §6.4 for each repo that moved. If one person's server is down, the folder still opens and marks their files as unavailable.

### 8.5 Moving files in and out

Hosts store blobs per account. Moving a file from My Drive to a shared folder creates a new content record there, pointing at the same blobs with the same part keys. Nothing large is uploaded. Only those files' keys are exposed to the folder.

Moving your own file back out works the same way. Taking a file someone else uploaded uploads it to your account.

### 8.6 Adding, changing and removing people

**Adding** encrypts the current folder key for the new person, then adds them to the Space.

**Removing an editor, or changing them to View,** must not undo their work. Their files, renames and deletions live in their own repo, which others would otherwise stop accepting. So the owner's Mac takes that work over:

1. Sync their repo and list the files stored only in their account. For a removal, the default is to copy those contents to the owner's account first. "Remove now" copies them afterward, if their server still allows it, and the app says which files are at risk.
2. For a removal, create folder key *n+1* for everyone who stays. For a change to View, keep the key.
3. In the same batch, write the new signed list. It names the last head accepted from that person, so their earlier work still counts and later writes do not.
4. Update the Space's member permissions.
5. Rewrite each of their current items and deletion markers in the owner's repo, with vectors that include theirs. Copy any remaining contents.

If the batch in steps 2 and 3 fails, nothing has changed. If step 4 or 5 fails, Drive retries at each launch. Someone whose key can't be confirmed doesn't block a removal: they are left waiting, and the owner sees who.

**Writing during a removal.** Each Mac reads the owner's newest folder key immediately before it commits, and again afterward. If the key changed in between, it seals those records again with the new key. A removed person who still has access to the Space could read a file written in that gap.

Removal can't take back what someone already read or saved, and the app says so.

### 8.7 Existing shared copies

Share a Copy publishes files their host can read. Once shared folders ship, new shares use folders with View access. Existing copies still open and can be withdrawn.

### 8.8 Backups and offline copies

- **Archives** include shared folders as ordinary folders, with contents from every editor. Restoring one creates private folders and shares nothing. If some contents can't be fetched, the archive fails and names them.
- **Offline copies** include shared folders by default, and each can be left out.

## 9. What a host can still do

| Host can | Protected? |
|---|---|
| Read names or contents | No, it can't. It sees sizes, times, item counts, and which records share a blob |
| Change, swap or omit a record | Detected by the encryption and the state digest |
| Return an older state | Detected by a Mac that has synced before. **A new Mac can't tell** |
| Show different people different states | **Not reliably detected.** A hidden folder key is noticed once another editor has used it |
| Withhold everything | Nothing can prevent it. Offline copies and archives are the remedy |
| Lie about a new contact's key | **Only a compared safety number catches it** |
| Honor access a removed person already holds | On the reference server a credential lasts 10 minutes. Until it expires they can still read the folder's records, but not anything sealed with the new key |
| Work with a removed person | They can read items written under keys that person already had, including any written before a Mac saw the removal |

## 10. Order of work

Each stage is useful alone and gets its own plan.

**Stage 0: checks against running servers.** Done on 2026-12-24 with throwaway tests against Swan (`b2f95239`) and the current reference server, both run locally.

| Check | Reference server | Swan |
|---|---|---|
| Eight clients commit from one head | One wins, the rest write nothing | Same |
| A client several commits behind | Refused, nothing written | Same |
| One blob used from two Spaces | Survives deleting either record | Same |
| Deleting the last record that uses a blob | Bytes freed | **Bytes kept, and still served to people with access to the Space** |
| A removed editor's files | Still readable by members, so "Remove now" can copy them | Not tested |
| A removed editor's access | No new credential. One they already held still worked | Not tested |
| A removed editor writing to their own repo | Allowed, so only the signed list cuts them off (§8.6) | Not tested |
| Uploading a blob | Refused with today's sign-in, allowed with the permission in §6.8 | Not tested |

The design holds. Swan needs a fix before deleting files frees any space there. Blobs were tested in Swan's storage layer, not over HTTP. Bluesky's hosted limits are still unknown.

**Stage 1: storage v3** for new drives, including sync, deletion and version cleanup.

**Stage 2: migration** of existing drives.

**Stage 3: shared folders with View access,** which replaces Share a Copy.

**Stage 4: Edit access** and merging.

**Stage 5: direct transfer** between Macs on the same network (§3).

**Later: Mode 2,** designed separately once people are using Mode 1.

## 11. How we'll know it works

- Renaming one file in a 10,000-item drive sends under 10 KB in one batch.
- A 100 MiB upload makes 27 blob uploads, one batch and at most five other requests.
- An unchanged drive makes one request per check.
- Tests cover a lost response at every step of §6.3, and an interruption after every step of §7.
- Tests merge folder loops made by two and by three people, in every order. Each Mac shows the same folders, and all of them can be reached from the top.
- A mock host that omits, swaps, replays or rolls back any record is refused, and nothing is uploaded in response.
- For any order of the same edits by three people, every Mac computes an identical folder and no contents are lost.
- After removal, a test client holding every old key can't open anything written by a Mac that has seen the new key. A write that races the removal is sealed again.
- Demoting or removing an editor changes nothing visible in the folder once their contents are copied: no file, rename or deletion is lost.
- A host that omits the newest folder key from the owner's repo is detected.
- A v3 drive exports an archive that the current `atd-recover` restores byte for byte.

## 12. Decisions

Any can be changed before its stage merges.

- **D1** One encrypted record per item, with contents in separate records.
- **D2** A commit deletes the current head and creates the next in one batch.
- **D3** v3 lives in a new Space, which gives a clean switch and a complete cleanup.
- **D4** v3 drives are always encrypted.
- **D5** Files up to 384 KiB are stored in records, and larger ones in parts of up to 3.75 MiB.
- **D6** One content record describes up to 4 GiB, close to the most that fits. Larger files use several, and take more than a day to upload under the default limits.
- **D7** Trash never empties itself. Version history stops at 500 per file.
- **D8** Drive has its own sharing identity, separate from chat.
- **D9** People added to a folder can read what is already in it.
- **D10** Concurrent edits to one file in a shared folder keep both versions. A concurrent rename does not undo a deletion.
- **D11** The owner's account takes over the work of an editor who is removed or changed to View, and uses the owner's storage for it.
- **D12** Two modes share one format. Mode 1 needs no server beyond each person's PDS, and is built first.
- **D13** iroh is an optional shortcut for downloads, limited to the local network at first.

**Confirmed by Josh on 2026-12-24:** D4, D8 and D12.

## 13. Left to the builder

Exact field names and lexicon files, the record encoding inside `sealed`, retry timing, upload journal format, interface wording beyond what is quoted here, and how tests are organized.
