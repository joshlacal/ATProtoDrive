# Files and encrypted recovery on Mac

ATProtoDrive manages files on a Mac and in private AT Protocol Spaces. A Space is a collection of records with an access policy enforced by an account server. The app keeps local and cloud libraries separate so you can choose which files leave your Mac. A portable Labyrinth backup can recover file contents when the original Mac and account server are unavailable.

The [storage and backup decision](DECISIONS.md#2026-12-23--atprotodrive--file-workspace-and-recovery), the [offline sync decision](DECISIONS.md#2026-12-23--atprotodrive--offline-copies-and-conflicts) and the [Finder update decision](DECISIONS.md#2026-12-23--atprotodrive--reviewed-finder-updates) explain why the app works this way.

## Choose where to work

| Location | What it contains | Who can read it |
| --- | --- | --- |
| **On My Mac** | An app-managed library in this Mac’s Application Support directory | Anyone with access to its local files |
| **My Drive** | One personal Space per account, with optional offline storage | The account and its server. The local offline copy is also readable on disk |
| **Shared with Me** | Someone else’s selected files at the time they shared them | The sender, authorized readers and the hosting server |
| **Backups** | Encrypted `.atdlock` files explicitly saved here, plus a separate list of repository packages | A backup needs its own recovery code. Repository packages remain readable on disk |
| **Activity** | File operations, progress, errors and completed destinations | The Mac user. Destination paths can include filenames |

You can use local files and recovery without signing in. A connected account needs a server with personal Spaces, member-list Spaces and the corresponding record and credential operations. The app does not publish a private file to a public repository when one of these requests fails.

### Bring files from another service

1. Download or export actual files to a folder on the Mac. Convert cloud-native documents, spreadsheets and slides to portable files. A shortcut or web link only preserves the link. Expand downloaded archives first if you want to browse their contents individually.
2. Open **On My Mac → Files** and choose **Import** (⌘U), or drag the files and folders onto the file area. You can import nested and empty folders. A folder includes hidden files except `.DS_Store`. Review it before uploading or sharing. Links, aliases, macOS document packages and special files need to be removed from the selection or packaged into an ordinary archive first.
3. Search for a known filename, open a text document, use Space for Quick Look, and save representative files back to a separate folder in Finder. Compare their contents with the originals. The app copies data and modification dates. It does not preserve Finder tags, ACLs, extended attributes, resource forks, executable bits or another provider’s revision history.
4. To move chosen files online, connect the intended account, open **My Drive**, save the recovery code it shows and choose **Create My Drive**. Select files locally and use **Copy to My Drive**, or **Upload** from Finder in My Drive. Copying between your libraries preserves included versions. Sharing has a narrower scope.
5. Keep the original export until you have verified the copy and completed a restore drill. There is no Google account connection, collaborative document editor or mobile client in this Mac app. For live Finder access and closed-app background sync, see [Native Finder integration and background sync](#native-finder-integration-and-background-sync).

### Bring in a later export or edits made in other Mac apps

1. Return to the same destination folder in **On My Mac** or **My Drive**. Use the arrow next to **Import** or **Upload** and choose **Update from Finder** (⌥⌘U). Select the same files or folders in Finder. For example, if Drive already contains a folder named `Projects`, open its parent in Drive and select `Projects` in Finder. The ordinary Import button still adds separate copies.
2. Review the changes before sending anything. The comparison reads local content and matches names within each folder, ignoring case and Unicode normalization. It skips files with identical bytes, even if their dates changed. It includes hidden files except `.DS_Store`. A file and folder with the same name block that path and its children. Duplicate input names that would match one Drive item require a separate comparison.
3. New files and empty folders start checked. Existing files with different bytes start unchecked. Check a changed file to keep its current contents in history and make the Finder copy current. An **Older copy** label means the Finder date precedes the Drive version. **All**, **Only New** and **None** affect the whole comparison, including rows hidden by a filter.
4. Choose **Apply Changes**. Only selected changes and their required folders go into Drive. The originals in Finder stay in place. Missing files are left alone. A renamed file can appear as a new file. Nothing revives a previously trashed item. If either side changes during review, refresh and compare again.

This one-way update is useful after editing an exported copy in a Mac app. There is no permanent Finder link or silent deletion of files. To take new changes the other way, use **Save to Finder** and choose a separate location.

### Organize and restore

Choose **Go → Enclosing Folder** (⌘↑) to go up one level with the folder you just left selected. In search results, Recent or Starred, select one item first to reveal it in its own folder. Clicking an ancestor in the path also selects the next folder down.

- Use the toolbar to switch list and grid views, choose a type filter or sort. A column heading changes the list order. Search in Files looks across folders. Recent lists modified files. Search in Starred, Recent and Trash stays within that section.
- Finder-grade keyboard shortcuts work across the file browser: **⌘↑** opens the enclosing folder, **⌘↓** (or double-click) opens the selected folder or item, **Return** starts inline rename on a writable item (or opens it when read-only), **Space** opens Quick Look, **⇧⌘N** creates a folder, **⌘⌫** moves selected items to Trash, **⌘I** shows Get Info, **⌘F** focuses search, **⌘K** opens the Omni Location Palette, and **⌘,** opens the native **Settings** window.
- Select one item or multiple items, then use the shortcut menu or selection actions. Drag files onto a folder or choose **Move to…**. Search by folder name or path (for example, Design/Sketches), then click a destination or use ↑ and ↓ to select it. Return confirms the move. Editing the search clears your choice. The picker skips the current folder when all selected items already live there. **Show in Folder** opens a result’s parent and selects the item. **Get Info** shows location and version metadata.
- Open an editable UTF-8 file, or choose **New → Text Document**. The editor accepts up to 4 MiB. Saving creates a version. **Add Version** accepts replacement content from Finder. **Version History** can save an older version to Finder or make it current while preserving the previous one.
- In the editor, press **⌘F** to count matches in your draft. Press **Return** or **⌘G** to select the next one, or **⇧⌘G** for the previous one. The editor scrolls to each match and keeps the search field active. Navigation wraps at either end. Dense documents show **1,000+ matches** and you can still reach every occurrence. Press **Escape** to resume editing.
- Choose **Storage** at the bottom of a library to see the sizes of current files, earlier versions of active files, and all data in Trash. The unique content total counts identical file parts once across those groups. The figures exclude catalog records, unreferenced data and other libraries. Your server may measure usage differently. Use the arrow beside a large file to select it in its folder.
- **Move to Trash** hides an entire subtree. Restoring keeps the parent when available. If the parent is still in Trash, the item returns at the top level. A conflicting name gets a number. Nothing leaves the Trash on its own. See [Delete for good](#delete-for-good).
- **Save to Finder** writes to a new destination and checks every file block. A selection with multiple roots is grouped into a new folder. Existing files keep their contents. Quick Look uses a private temporary copy, removed on dismissal during normal operation.

### Delete for good

This works in a My Drive created with storage v3. On My Mac and older drives keep everything.

- In **Trash**, choose **Delete Permanently…** for selected items or **Empty Trash…** for all of them. **Version History** has **Delete Version…** for one earlier version, and **Storage → Remove Old Versions** removes all those past an age you choose. The current version of a file always stays.
- Every Mac loses these files at its next sync. Neither Trash nor the server can bring them back. An encrypted backup you made earlier still has them.
- If another Mac edited a file you deleted, the edit wins and the file comes back. That Mac needs to have the file’s contents. Otherwise it lists the file under what couldn’t be kept.
- Deleting removes the drive’s records at once. Freeing the space is up to the server. **Swan doesn’t free a deleted file’s encrypted bytes yet**, so its storage use can stay the same. The bytes stay encrypted.

### When the server asks Drive to wait

A server can limit how much an account sends. Drive then shows when it will continue and carries on by itself. Nothing already uploaded is sent again. You can cancel, and a later attempt picks up where this one stopped. An offline copy stays usable in Drive and Finder meanwhile.

### Repair after a server restore

If your server is restored from a backup, it has an older copy than this Mac has seen. Drive stops syncing and says so instead of treating newer files as deleted. Choose **Repair…** to see what this Mac can put back and what it can’t. **Repair from This Mac** sends those files again and removes nothing the server has. Without an offline copy Drive can’t tell what is missing, and **Open the Server’s Copy** continues with what the server has. If the newest version of a file is gone but an earlier one is left, the file comes back with the earlier one.

Other Macs with an offline copy add what only they still have when they next sync, so the order doesn’t matter. A file you deleted after the restore can come back that way. One case can’t be recognized: nobody repaired the drive, another Mac kept saving to the older copy, and yours was away for more than 64 of those saves. Files the server lost then look deleted. An encrypted backup protects you from that.

### Work offline

In My Drive choose **Keep Offline** to download the whole account library, including previous versions and Trash. The first download must finish before the offline catalog becomes available. Keep a separate encrypted backup if you need to protect against disk loss. **The offline copy stays on this Mac after sign-out.** To remove it, sync pending changes, open **Available offline**, then move the copy to Finder Trash before signing out.

Edits are saved to the offline library first. Opening, editing or refreshing My Drive attempts a sync. **Changes pending** means this Mac still has work to publish. Use **Sync Now** when connectivity returns. While `ATProtoDrive.app` is open it runs sync jobs directly; when you turn on **Sync when ATProtoDrive is closed** in Finder Sync settings, the embedded `ATProtoDriveSyncAgent` helper continues syncing in the background (see [Native Finder integration and background sync](#native-finder-integration-and-background-sync)).

When two Macs edit different items the app can merge them. An incompatible change to the same item, colliding names, a missing item or hiding someone’s work in Trash can stop the sync. Use **Resolve Changes → Keep Both Copies** to preserve this Mac’s complete version in **On My Mac → Offline copy**, then load the server version. Compare the files and copy back the changes you want. **Save as Copy** protects an open text draft from a stale window.

Choose **Check and Repair Offline Files** to verify the local contents, including old versions. The app downloads a replacement only when the same block is available on the server. This operation leaves the sync point and pending edits unchanged. If a damaged block existed only on this Mac, recover the affected file from a separate backup.

### Share and withdraw a copy

1. Select files and folders and choose **Share a Copy**. Pick the sending account. Enter one to 100 handles or decentralized identifiers (DIDs) separated by commas. Use **Find Accounts** and check each identifier. Each account must be distinct from the sender and the other readers. Editing the list or changing the sender clears the confirmation.
2. Choose **Grant Read Access**. Drive writes the selected current files to a fresh restricted Space. It excludes previous versions, trashed descendants, stars, unselected parents and siblings. All the readers get the same copy. Subsequent changes to the originals stay separate.
3. Drive checks that the copy opens and the Space has no other readers. It grants the reviewed accounts read-only access in one update and checks the resulting member list. If a response is lost, check **Shared by Me → Manage Access** before trying again. An interrupted share can leave a Space, stored file parts or a completed grant on the server.
4. Use **Copy Address** and send the `at:space/…` address through a channel you choose. The app sends no invitation messages. The recipient can paste it under **Shared with Me** and open the copy. **Save Address** checks access again, then stores the address in Shared with Me and Spaces for this account on this Mac. It stores no offline file contents. To keep the files, use **Copy to On My Mac** or **Save to Finder**.
5. To stop listing a saved address, use **Forget Address**. The server can still list the Space. Forgetting an address leaves server permissions alone. To change access as a sender, open **Shared with Me → Shared by Me → Manage Access**. Select **Remove** for a specific reader. Drive checks the updated member list. Previously issued credentials can remain valid until they expire. Readers keep anything they downloaded.

The [sharing decision](DECISIONS.md#2026-12-24--atprotodrive--readers-of-a-shared-copy) explains the choice of a fresh copy and the permission checks.

## Make an encrypted backup

| Choose | Included | Important boundary |
| --- | --- | --- |
| **Backups → Back Up Local Files** | Local files, folders, prior versions, stars and Trash | Excludes other accounts and the separate local backup list |
| **Select files or folders → Back Up Selection** | The selected items, active descendants, stars and earlier file versions | The selection starts at the top level of the backup. It excludes Trash, unselected parents and siblings |
| **My Drive → Backups → Create Encrypted Backup** | The visible account’s complete current catalog, including history and Trash | An offline copy can contain local changes the server has never seen |
| **Backups → Back Up from Finder** | The selected files and folder trees at the time of the scan | Reads source files directly without importing a plaintext library. Hidden files are included except `.DS_Store` |
| **Local Repository Backups → Encrypt Copy** | The verified repository records in a public CAR or a permissioned Space STAR archive | The original `.atprotodrivebackup` package stays unencrypted. Referenced blob payloads may be absent |

1. Choose a source and note the filename. Reveal or copy the freshly generated, 40-character Labyrinth code. Save the code separately under that filename, such as in a password manager. Confirm that you saved it. **Losing the code can make the backup unrecoverable.** Signing in again cannot replace it. Each backup gets a new code. Match each code to its filename.
2. Choose **Save to Folder** for a removable drive or another destination you control. **Other Locations** can keep a copy under **Backups on This Mac** or upload encrypted bytes to a configured My Drive when the source is local. A cloud Drive backup can go to a folder or local backups. The app never creates a new Space implicitly for an upload.
3. Wait for **Saved and verified**. The progress bar restarts for each named step. Drive reads the entire encrypted file back before publishing it. A My Drive upload also reads each unique uploaded block back before publishing its file entry. Files in an unencrypted drive and their metadata remain visible to the host. For an encrypted upload the host still sees the generated filename, size, timing and encrypted bytes.
4. Keep a second copy off the original device. A shelf on the same Mac cannot protect against hardware loss. Backups run on demand. There is no scheduled backup or automatic deletion of old snapshots.

The app does not save a recovery code to its catalog, transfer history or Keychain. The Copy button marks its pasteboard entry as concealed and transient and clears it after a minute if unchanged. Clipboard managers and screen capture may still retain displayed or copied text. Rust clears temporary buffers. Swift strings and operating-system copies have no guaranteed erasure.

## Restore drill

To practice without using your files, open **Backups → Practice Restore**. The bundled sample contains eight items and a public code. Choose **Verify Backup** to check it without saving anything. **Save to Finder** extracts four files and two folders, including a note that reads “Updated”. A full restore also adds sample history and Trash to On My Mac. Only the built-in sample uses an automatic code. An external file named `Practice.atdlock` still asks for its own code.

The [illustrated offline guide](../ATProtoDrive/Support/Recovery/ATProtoDrive%20guide.pdf) is available in **Help → Files and Recovery Guide** and in Backups. The practice code on page 1 works with the public example in the separate offline kit. Keep your own codes away from your backup files.

Use a different folder, a fresh Mac user or the temporary Drive sample. The original library, a network connection and a new sign-in are unnecessary once you have the app, archive and matching code.

1. Open an `.atdlock` file in Finder or choose **Backups → Verify or Restore**. You can also open it in My Drive or the local backup list. Enter its code and choose **Verify Backup**. The whole archive must authenticate before the app presents a recovery choice. Verification leaves the library unchanged.
2. For Drive data, enable **Choose files and folders** to narrow the restore. Search and select files or folders. Folder selections include their descendants. The app recreates parent folders for a nested selection.
3. **Restore to This Mac** or **Restore Selected** adds a new copy to On My Mac with its history and Trash state. Existing names get numbered siblings. A previously deleted item can be found in Trash. Nothing is uploaded during recovery.
4. **Save to Finder** writes current files to the destination you choose, skipping Trash and earlier versions. No copy is added to the app’s library. Choose a new folder and compare recovered bytes with known originals.
5. For repository data, restoring creates a new plaintext local package. ATProtoDrive validates the archive and rebuilds the record index. Open it under Local Repository Backups. This does not write the recovered records to a server.

A wrong code, changed backup, failed authentication, missing block or truncated file stops recovery. Preserve the original archive and try the matching code or another independent copy. If permissions expire or a source changes during a transfer, reselect it and start again. Activity shows interrupted jobs. File and recovery jobs require a fresh choice of access, account or recovery code after interruption.

## Recover files without the Mac app

Keep a trusted copy of **atd-recover** with your backup media. It is a small command-line reader for macOS and Linux. The same 40-character recovery code works here. Keep that code in a different place. The tool needs no account, network, local library or Mac app. Use ATProtoDrive for an earlier version, Trash, selective recovery or a repository package.

Run the executable for your operating system and processor. Substitute your own paths. The second command requires a new directory in an existing, writable parent. Use a private destination with enough room for the unpacked files, which can be larger than the encrypted backup if several files repeat data.

```sh
./atd-recover verify "/path/to/Backup.atdlock"
./atd-recover extract "/path/to/Backup.atdlock" "/path/to/New folder"
```

Enter the code at the hidden prompt. Do not put it in a command, environment variable or script. A password manager that can send the code directly through a pipe may use `--code-stdin` before the command. This option refuses an interactive terminal. The tool prints counts and sizes. It never needs your account password.

The [reader](../DriveLabyrinth/src/recovery.rs) authenticates the complete Drive archive including history and Trash before extracting anything. It checks file blocks again as it writes. It preserves active folder names, empty files and modification dates. The new folder contains **plaintext**. Check the recovered files before discarding any other copy. Existing destinations are refused, as are filesystem operations without exclusive rename support. An abrupt system shutdown during extraction may leave a private partial directory beginning with `.atd-recover-`. Keep the original backup and retry with a fresh destination.

### Build and check the standalone reader

From the ATProtoDrive checkout with the Rust prerequisites installed, enable the optional `recovery-cli` feature. Build on the machine that will run it or use the appropriate target toolchain. Packaging the binary before an emergency lets you recover without fetching dependencies.

```sh
cd DriveLabyrinth
ctl run --slot cargo -- cargo build --locked --release --features recovery-cli --bin atd-recover
./target/release/atd-recover --help
ctl run --slot cargo -- cargo test --locked --all-features
ctl run --slot cargo -- cargo clippy --locked --all-features --all-targets -- -D warnings
```

On macOS, the signed test suite writes a small synthetic archive into the test result. Its code is a public fixture, never a user's code. From the checkout root, provide the path to the result bundle and export into a new directory. The [interoperability test](../script/test_recovery.py) compares all output bytes and checks rejection of damaged archives and existing destinations.

```sh
xcrun xcresulttool export attachments --path "$RESULT_BUNDLE" --output-path "$NEW_ATTACHMENTS_DIRECTORY"
python3 script/test_recovery.py DriveLabyrinth/target/release/atd-recover "$NEW_ATTACHMENTS_DIRECTORY"
```

### Package a recovery kit

Use [`script/build_recovery_kit.sh`](../script/build_recovery_kit.sh) to automate building `atd-recover` (`--locked --release --features recovery-cli`) for `aarch64-apple-darwin`, `x86_64-apple-darwin`, `aarch64-unknown-linux-musl`, and `x86_64-unknown-linux-musl`, merging and Developer ID signing/notarizing the universal macOS binary with `xcrun lipo` and `codesign --options runtime --timestamp`, assembling `RecoveryKit.zip` via [`script/package_recovery.py`](../script/package_recovery.py), verifying internal `SHA256SUMS`, and running [`script/test_recovery.py`](../script/test_recovery.py) against `Practice.atdlock`:

```sh
# Full four-architecture build, sign, notarize, package, and verify
ATD_NOTARY_PROFILE=ATProtoDriveNotary ./script/build_recovery_kit.sh \
  --output .build/release/RecoveryKit.zip

# Reuse prebuilt Linux musl binaries (e.g. from Linux CI runners) while building/notarizing macOS locally
ATD_NOTARY_PROFILE=ATProtoDriveNotary ./script/build_recovery_kit.sh \
  --readers-dir ./readers \
  --output .build/release/RecoveryKit.zip

# Build and natively verify a single Linux musl target on a Linux host
./script/build_recovery_kit.sh \
  --target x86_64-unknown-linux-musl \
  --output-binary ./readers/Linux-x86_64/atd-recover
```

The underlying [kit builder](../script/package_recovery.py) can still be invoked directly when assembling pre-verified binaries under a `readers` directory (`macOS/atd-recover`, `Linux-arm64/atd-recover`, `Linux-x86_64/atd-recover`):

```sh
python3 script/package_recovery.py readers RecoveryKit.zip
ditto -x -k RecoveryKit.zip checked-kit
(cd checked-kit/RecoveryKit && shasum -a 256 -c SHA256SUMS)
python3 script/test_recovery.py checked-kit/RecoveryKit/macOS/atd-recover \
    checked-kit/RecoveryKit/Practice.atdlock
```

Keep the newly created archive on a separate device. Use trusted inputs and keep a trusted copy of the outer checksum elsewhere.

The [standalone recovery decision](DECISIONS.md#2026-12-24--atprotodrive--standalone-file-recovery) explains the scope and optional dependencies.

## Native Finder integration and background sync

ATProtoDrive includes a replicated macOS File Provider extension (`ATProtoDriveFileProvider.appex`) and an embedded headless background sync helper (`Contents/Helpers/ATProtoDriveSyncAgent.app`) registered through `SMAppService.agent`. All three processes share the App Group container (`44U2ZPNQPK.blue.catbird.atprotodrive`), a shared Keychain access group for pinned account credentials, and advisory `flock(2)` locks (`DriveCrossProcessLock`). On first launch outside test/fixture sessions, an existing pre-App-Group local library at `Application Support/ATProtoDrive/Library` is migrated atomically once without overwriting any existing shared library data.

### Mount in Finder and complete macOS activation

1. In **On My Mac** or an account’s **My Drive**, open **Settings** (**⌘,**) or click **Show in Finder…** in the bottom status bar and turn on **Show in Finder**.
2. macOS keeps newly registered third-party File Provider domains disabled (`userEnabled == false`, returning `NSFileProviderErrorDomain` `-2011`) until you approve them once. When ATProtoDrive shows **Enable in Settings…** in the status bar, menu bar popover, or Finder sync settings, open **System Settings → General → Login Items & Extensions → File Providers**, click the info button, and toggle **ATProtoDrive** on. ATProtoDrive polls live while approval is pending and flips the status banner to **Active** automatically as soon as you enable the extension.
3. For **My Drive** cloud accounts, turn on **Sync when ATProtoDrive is closed**. If macOS reports that Login Item approval is needed, click **Open Login Items Settings…** and allow the **ATProtoDrive** background item; the live approval watcher clears the banner automatically once approved.

### Everyday behavior

- **On-demand downloads & Finder thumbnails:** Mounted cloud accounts use `DriveReplica` in on-demand mode (`SyncMode.onDemand`). Opening a file hydrates its chunks from the personal Space and caches them locally. The File Provider supplies native Finder thumbnails for hydrated images, PDFs, and QuickLook-compatible files without forcing full cloud downloads for unhydrated items. Right-click any item in Finder to use macOS’s **Keep Downloaded** and **Remove Download** controls.
- **Badges, context menu actions & deep links:** Items display **Waiting to upload**, **Sync conflict — open ATProtoDrive to resolve**, and **Starred in ATProtoDrive** badges. Right-clicking in Finder exposes **Reveal in ATProtoDrive**, **Resolve Conflict in ATProtoDrive**, **Copy ATProtoDrive Link**, **Sync Now with ATProtoDrive**, **Star in ATProtoDrive**, and **Remove Star in ATProtoDrive**. Deep links use the `atprotodrive://` URL scheme to jump directly from Finder or the menu bar to a specific drive, item, conflict resolver, or Finder Sync settings.
- **Storage & Diagnostics:** The Finder status popover and **Settings** (**⌘,**) show each mounted drive’s exact `~/Library/CloudStorage/…` path (with one-click copy and **Open in Finder**), local hydrated cache footprint, **Re-index Finder**, **Evict Downloaded Copies**, and automatic stale-domain cleanup.
- **Non-destructive Trash:** Deleting an item in Finder moves it to ATProtoDrive’s Trash. Emptying Finder’s Trash records the item in `finderHiddenTrash` so it stays hidden from Finder while remaining recoverable in ATProtoDrive’s Trash view.
- **Background sync agent & menu bar extra:** `ATProtoDriveSyncAgent.app` runs independently when `ATProtoDrive.app` is closed, polling on your configured interval (30 s, 1 min, 5 min, or 15 min), reacting to `NWPathMonitor` network restoration, wake from sleep, and cross-process Darwin notifications, throttling idle background polling in Low Data Mode / Low Power Mode while staying responsive for pending local uploads, applying exponential backoff on transient failures, and shutting down cleanly on `SIGTERM`/`SIGINT`. Its CLI supports `--daemon`, `--once`, `--status`, `--json`, and `--help` for scripted diagnostics. The optional menu bar icon shows aggregate health (Syncing, Up to date, Paused, Needs Approval, Vault Locked, Conflict, Offline), per-drive rows with **Open in Finder**, **Sync All Now**, **Pause / Resume**, and direct System Settings links.
- **Offline edits and conflicts:** Concurrent local and remote changes merge when they touch different items. Conflicts pause publication, mark the item with the conflict badge in Finder, and prompt you to resolve them in ATProtoDrive’s offline sheet.

See the [Finder integration and background sync decision](DECISIONS.md#2026-12-24--atprotodrive--native-finder-file-provider-and-closed-app-background-sync) for packaging and consent-gate rationale.

## How My Drive is encrypted

A new My Drive is always end-to-end encrypted. **Set up My Drive** shows a 40-character recovery code. Save it before you choose **Create My Drive**. Another Mac needs it to open the drive, and nobody can replace a lost one. The code stays in the shared Keychain so that the app, Finder and background sync open the drive together. **Lock on This Mac…** removes it.

New drives use storage v3, in the Space `blue.catbird.drive.library/main`. The server stores sealed records under keys that say nothing about their contents. It can see how many items there are, roughly how large they are and when they change. It can’t see names, folders, contents or which version is current. Each save names the state it replaces, so of two Macs saving at once only one succeeds and the other merges. Drive also remembers the newest state each Mac has seen and refuses anything older. The [design](superpowers/specs/2026-12-24-drive-storage-v3-and-shared-folders-design.md) has the details.

A Mac that already uses an older drive keeps using it. Nothing is moved or deleted.

## Encryption in drives created before storage v3

Older personal Spaces can use **Labyrinth v1.1** (`AES-256-DNDK-GCM`) end-to-end encryption (`format: 2`).

- **Encrypted from the start:** ATProtoDrive generated a 40-character Labyrinth v2 offline recovery code, asked you to save it separately, and created `blue.catbird.drive.vault/self` with a random 16-byte salt and DNDK-GCM verifier.
- **Existing Spaces:** Click **Encrypt…** in the bottom status bar to generate a recovery code and upgrade your personal Space in-place. Upgrading encrypts and uploads all current blocks first, publishes `vault/self`, and commits `revision + 1` as an encrypted snapshot. Earlier plaintext records previously stored on the server may remain there; the upgrade sheet calls this out explicitly.
- **What the server sees:** For an encrypted Space, every catalog index chunk, filename, folder name, version history entry, and file block is sealed with DNDK-GCM before upload. Remote record keys are opaque 64-character lowercase hex HMAC-SHA256 tags derived from a separate subkey (`rkey_mac_key`), hiding plaintext SHA-256 digests while preserving intra-Space deduplication. Only overall record sizes and timing remain observable.
- **Strict zero-downgrade & locking:** Once `blue.catbird.drive.vault/self` exists, ATProtoDrive refuses plaintext (`format: 1`) revisions or blocks. Recovery codes are stored in the shared Keychain (`blue.catbird.atprotodrive.vault.v2`, `AfterFirstUnlockThisDeviceOnly`) so the app, Finder File Provider extension, and background sync agent all stay unlocked together. Choosing **Lock on This Mac…** removes the key from the Keychain and pauses Finder sync with **Unlock required** until you re-enter the 40-character code. Removing an account also removes its stored vault key from the Keychain.
- **Scope boundary:** Local offline caches inside the app sandbox remain protected by macOS FileVault/sandbox permissions (and stay on disk after sign-out). **Share a Copy** creates a separate restricted Space that remains readable by its hosting server.

See the [Labyrinth live Spaces decision](DECISIONS.md#2026-12-24--atprotodrive--transparent-labyrinth-end-to-end-encryption-for-live-my-drive-spaces) for the full cryptographic contract.

## Storage and compatibility

- The shared library container lives under `Group Containers/44U2ZPNQPK.blue.catbird.atprotodrive/ATProtoDrive/Library` (with a one-time non-destructive migration from `Application Support/ATProtoDrive/Library`). `catalog.json` records a versioned hierarchy of UUIDs. `Objects` contains SHA-256-addressed blocks. `Offline/<hash-of-account-DID>` stores per-account copies, and `Encrypted Backups` is the optional local shelf. `SyncState` and `Locks` hold non-secret domain configuration, sync anchors, status files, and advisory `flock(2)` lock files.
- This describes On My Mac and cloud drives created before storage v3. An import stages immutable blocks and publishes one catalog revision under a file lock. Cloud writes use `at:space/<owner-DID>/blue.catbird.drive.library/self`. A share uses `blue.catbird.drive.share` with a fresh key. `blue.catbird.drive.block` contains at most 384 KiB of plaintext (plus 73 bytes of DNDK-GCM overhead when encrypted with `format: 2`). `blue.catbird.drive.revision` uses a 12-digit create-only sequence key and points to the catalog blocks (`format: 1` for plaintext Spaces, `format: 2` when `blue.catbird.drive.vault/self` is present). The reader scans paginated revision keys and verifies the selected record and every requested block. Another writer winning the same revision produces a conflict. A lost response can be accepted only for matching content.
- The format allows at most 100,000 items, 128 levels, 400,000 block references including history and a 32 MiB catalog. Names allow up to 255 UTF-8 bytes and exclude slash, colon, control characters, empty names and dot path components. The repository package reader has a separate 512 MiB payload limit. Server quotas, filesystem constraints, metadata growth and repeated requests can impose lower practical limits. These limits bound the file format. Practical capacity needs separate measurement.
- Withdrawn and interrupted data can leave unreferenced objects. Keeping revision history and Trash also consumes space. In an older drive nothing removes them. A storage v3 drive removes its own unused contents after a week, without a guarantee that the server erases the bytes. Use a backup before moving the only copy of important files.
- Swan, the server used in the integration test, received one request for an unchanged v3 drive, two requests with under 3 KB for a rename, and 31 requests for a 100 MiB file, 27 of them uploads. The test fails if a rename needs 10 KB or the file needs more than 33 requests. Bluesky’s hosted servers haven’t been tried.
- The [Rust bridge](../DriveLabyrinth/src/lib.rs) links the sibling Labyrinth crate without its default features. The [Swift framing code](../ATProtoDrive/Drive/LabyrinthFrames.swift) and [archive reader](../ATProtoDrive/Drive/DriveArchive.swift) implement an application-specific portable format. This file is independent of Labyrinth’s server-assisted chat backup service.

### Encrypted file version 1

The 24-byte header contains seven ASCII bytes `ATDLOCK`, version byte `1` and 16 random salt bytes. The bridge uses the entropy characters from a Labyrinth v2 offline recovery code with Labyrinth’s key derivation function, the salt and context `blue.catbird.drive.archive.v1`. It rejects a server-backed recovery code. Each frame has a four-byte big-endian encrypted length and a Labyrinth-sealed payload. The associated data binds the header, zero-based 64-bit big-endian ordinal, one-byte kind and 32-bit big-endian plaintext length. Version 1 opens the DNDK-GCM suite and limits plaintext frames to 1 MiB.

The authenticated descriptor gives the kind and index length. The encrypted index holds the validated Drive catalog or repository manifest. Drive content follows once per distinct block in sorted digest order. Repository content follows in bounded frames. An authenticated `complete` frame and immediate end of file are mandatory. Names, contents, history and record metadata are inside encrypted frames. File lengths and framing remain observable.

The app verifies the full archive before writing recoverable files, binds the restore to the verified header and index, and checks content again on extraction. A Finder extraction uses the authenticated frame numbers to read file parts in their original order. A full Drive recovery writes blocks and publishes the merged catalog last. Each restore creates new item identifiers. The [independent version 1 fixture](../ATProtoDriveTests/DriveArchiveTests.swift) protects read compatibility when changing the writer or Labyrinth dependency.

## Verification

Automated lint and format checks are defined in [`.pre-commit-config.yaml`](../.pre-commit-config.yaml) and enforced on every pull request and push to `main` by [`.github/workflows/lint.yml`](../.github/workflows/lint.yml). Install the hooks once locally to run the same checks before committing and pushing:

```sh
pre-commit install --install-hooks
pre-commit run --all-files
pre-commit run --hook-stage pre-push --all-files
```

Direct per-language lint and format checks (matching the hooks):

```sh
ruff check script/ .github/scripts/
ruff format --check script/ .github/scripts/
shellcheck script/*.sh .github/scripts/*.sh
rustfmt --edition 2024 --config-path DriveLabyrinth/rustfmt.toml --check DriveLabyrinth/src/lib.rs DriveLabyrinth/src/recovery.rs DriveLabyrinth/src/recovery/tests.rs DriveLabyrinth/src/bin/atd-recover.rs
```

On macOS, the `swiftlint` (`.swiftlint.yml` with checked-in baseline `.swiftlint-baseline.json` so pre-existing findings are tracked while new violations fail strictly; regenerate with `./script/update_swiftlint_baseline.sh`) and `swift-format` (`.swift-format`) hooks run on staged Swift files locally (and fail closed when `CI=true` on macOS if a required binary is missing). In GitHub Actions, the dedicated **`Swift Lint & Format`** macOS job in [`.github/workflows/lint.yml`](../.github/workflows/lint.yml) enforces both `swiftlint` and `xcrun swift-format` across all Swift targets on every pull request and push to `main` and is required by branch protection. The `pre-push` `cargo-clippy` hook honors `CTL_AGENT` (`ctl run --slot cargo --`) and skips cleanly when the sibling `../labyrinth` checkout is absent.

Run full app, test, and Rust crate verification from the ATProtoDrive repository with the [sibling checkouts and toolchains](../README.md#prerequisites). The examples use the shared workspace’s registered `CTL_AGENT` and build slots. A standalone checkout without this control plane can run the underlying commands directly.

```sh
ctl run --slot xcode -- ./script/build_and_run.sh --drive-fixture --verify
ctl run --slot xcode -- xcodebuild test -project ATProtoDrive.xcodeproj \
  -scheme ATProtoDrive -destination 'platform=macOS' -derivedDataPath .build/DerivedData \
  CTL_AGENT="$CTL_AGENT"
ctl run --slot xcode -- ./script/test_swan.sh --jobs 6
codesign --verify --deep --strict --verbose=2 \
  .build/DerivedData/Build/Products/Debug/ATProtoDrive.app
.build/DerivedData/Build/Products/Debug/ATProtoDrive.app/Contents/Helpers/ATProtoDriveSyncAgent.app/Contents/MacOS/ATProtoDriveSyncAgent --status --json
.build/DerivedData/Build/Products/Debug/ATProtoDrive.app/Contents/Helpers/ATProtoDriveSyncAgent.app/Contents/MacOS/ATProtoDriveSyncAgent --once --json
(
  cd DriveLabyrinth
  cargo fmt --check
  ctl run --slot cargo -- cargo clippy --locked --all-targets -- -D warnings
  ctl run --slot cargo -- cargo test --locked
)
```

To run the full notarized, stapled release pipeline locally (dry run without creating a tag or GitHub Release):

```sh
# Bump MARKETING_VERSION and increment CURRENT_PROJECT_VERSION in Version.xcconfig first.
ATD_NOTARY_PROFILE=ATProtoDriveNotary ./script/release.sh --dry-run
```

`script/release.sh` verifies that `ATProtoDrive`, `ATProtoDriveFileProvider`, `ATProtoDriveSyncAgent`, and `ATProtoDriveTests` all inherit matching `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` values from [`Version.xcconfig`](../Version.xcconfig), archives and exports using [`ExportOptions.plist`](../ExportOptions.plist), runs `script/verify_release_no_xctest.sh`, verifies deep signatures, Hardened Runtime, and secure timestamps on all three bundles, notarizes and staples both `ATProtoDrive.app` and the packaged `.dmg` (verified via `spctl --assess`), builds and tests `RecoveryKit.zip`, and writes `SHA256SUMS` and `RELEASE_NOTES.md` with source commit SHAs.

For clean-room CI releases, update the pinned 40-character commit SHAs in the shared [`.github/sibling-pins.json`](../.github/sibling-pins.json) manifest (consumed via [`.github/scripts/checkout-siblings.sh`](../.github/scripts/checkout-siblings.sh), verified locally with `./script/test_release_validation.sh`, and verified in the `prepare` job via `.github/scripts/check-sibling-pins.py` and `script/verify_sibling_pins.sh --verify-remote` before any release job runs), bump `Version.xcconfig`, and push a matching `v*` tag to trigger [`.github/workflows/release.yml`](../.github/workflows/release.yml) (or dispatch the workflow manually with `dry_run: true`). Configure the repository secrets `DEVELOPER_ID_CERTIFICATE_P12_BASE64`, `DEVELOPER_ID_CERTIFICATE_PASSWORD`, `NOTARY_API_KEY_P8_BASE64`, `NOTARY_API_KEY_ID`, `NOTARY_API_ISSUER_ID`, and (if sibling repos are private) `SIBLING_REPOS_TOKEN`.

To manually inspect a Release archive without notarization or packaging:

```sh
ctl run --slot xcode -- xcodebuild archive \
  -project ATProtoDrive.xcodeproj \
  -scheme ATProtoDrive \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath .build/ATProtoDrive.xcarchive \
  CTL_AGENT="$CTL_AGENT"
ctl run --slot xcode -- xcodebuild -exportArchive \
  -archivePath .build/ATProtoDrive.xcarchive \
  -exportOptionsPlist ExportOptions.plist \
  -exportPath .build/export
codesign --verify --deep --strict --verbose=2 .build/export/ATProtoDrive.app
codesign -dvv .build/export/ATProtoDrive.app
codesign -dvv .build/export/ATProtoDrive.app/Contents/PlugIns/ATProtoDriveFileProvider.appex
codesign -dvv .build/export/ATProtoDrive.app/Contents/Helpers/ATProtoDriveSyncAgent.app
```

- **Manual closed-app Finder round trip:** After enabling **ATProtoDrive** once under **System Settings → General → Login Items & Extensions → File Providers**, mount **On My Mac** (`ATProtoDrive-OnMyMac` under `~/Library/CloudStorage/`), quit `ATProtoDrive.app` completely, create a folder and file in `~/Library/CloudStorage/ATProtoDrive-OnMyMac`, edit and rename the file, confirm `Group Containers/44U2ZPNQPK.blue.catbird.atprotodrive/ATProtoDrive/Library/catalog.json` records the folder, renamed file, and both versions while the app remains closed, then relaunch `ATProtoDrive.app` to confirm everything appears in-app.
- **Swift macro approval:** Approve the `SIMDSerializationMacros` macro from `swift-serialization-simd` once in Xcode so compiler macro trust checks remain enforced. `script/build_and_run.sh` no longer passes `-skipMacroValidation` unconditionally; headless local `Debug` runs can explicitly opt in with `ATD_SKIP_MACRO_VALIDATION=1`, which the script rejects on `Release` builds.
- **Note on test-host cleanup:** Running `xcodebuild test` drops `ATProtoDriveTests.xctest` inside `ATProtoDrive.app/Contents/PlugIns/`. Delete `.build/DerivedData/Build/Products/Debug/ATProtoDrive.app` and run a clean `xcodebuild build` before verifying `codesign --verify --deep --strict` or launching the app for Finder tests.

- The temporary Drive sample uses disposable data. Try a nested restore, export a previous version and compare a Finder folder before and after an encrypted round trip. It skips account restoration. Avoid storing personal files or backups in its temporary library.
- Set `TEST_RUNNER_ATPROTODRIVE_CAPTURE_SAMPLE=1` for the signed Debug test host to capture just its sample windows into the test result. Set `TEST_RUNNER_ATPROTODRIVE_LIVE_PUBLIC_SMOKE=1` separately for anonymous public enumeration. The interactive OAuth test requires its own explicit opt-in.
- Set `TEST_RUNNER_ATPROTODRIVE_SCALE=smoke` to compare all bytes in a 65-file local import and Finder restore. Use `full` for 2,049 files, including one that spans 173 blocks. The test result includes counts and phase timings. The test exercises local storage without a network service.
- [The local Swan harness](../script/test_swan.sh) builds the actual Drive storage, file and offline replica sources with the current Petrel client. A separate process runs Swan’s HTTP router with temporary SQLite data and Swan’s pinned Petrel graph. Local test identities sign requests. It checks chunked files, a repeated file comparison, a selected version update, an encrypted fixture upload with a byte-for-byte readback, a stale write, two offline replicas, concurrent edits, preserving both changes, a shared copy with two readers, read-only membership checks, signed reads, individual removal and denied access with a fresh credential. It creates no hosted account or listening service.
- For hosted qualification, use two designated test accounts on a compatible host. Record server and client revisions and the granted scope. Create a personal Drive, upload a multi-block file, open it on another Mac, edit offline, reconnect, then share a copy with the second account and check removal after credential expiry. Compare a separate offline restore with the originals. The local server and public read checks cannot establish hosted OAuth, cross-host credential behavior, large-library performance or production readiness.

### Continuous integration

GitHub Actions automates the offline verification gates on every pull request targeting `main` while keeping local sibling-path checkouts intact:

- **PR gate workflow ([`.github/workflows/ci.yml`](../.github/workflows/ci.yml)):** runs on pull requests, pushes to `main`, and a daily RustSec schedule (`0 6 * * *`) alongside [`.github/workflows/lint.yml`](../.github/workflows/lint.yml), which executes **`Pre-commit checks`** (`ubuntu-latest`, enforcing `pre-commit` formatting, `script/` and `.github/scripts/` `ruff`/`shellcheck`, and `DriveLabyrinth/` `rustfmt` while skipping Swift hooks via `SKIP=swiftlint,swift-format`) and **`Swift Lint & Format`** (macOS, enforcing `swiftlint` with `.swiftlint.yml`/`.swiftlint-baseline.json` and `xcrun swift-format` with `.swift-format` across all five Swift directories):
  - **`Linux Rust & Script Checks`** (`ubuntu-latest`): validates [`.github/sibling-pins.json`](../.github/sibling-pins.json), runs `script/verify_dependency_pins.py` and `script/test_verify_dependency_pins.py`, tests and lints `.github/scripts/`, runs `script/verify_release_no_xctest.sh`, checks out the pinned Rust siblings (`labyrinth`, `Petrel`, `catbird-atproto`), enforces `cargo deny --manifest-path DriveLabyrinth/Cargo.toml check bans sources`, reports RustSec advisories (`cargo audit` / `cargo deny check advisories` without committed suppressions), and executes `cargo fmt --check`, `cargo clippy --locked --all-features --all-targets -- -D warnings`, `cargo test --locked --all-features`, and `script/test_recovery.py` against `Practice.atdlock`.
  - **`macOS Build, Tests & Recovery`** (`macos-15`): checks out all four pinned siblings beside `ATProtoDrive`, resolves Xcode packages (`xcodebuild -resolvePackageDependencies`), runs `xcodebuild test -project ATProtoDrive.xcodeproj -scheme ATProtoDrive -destination 'platform=macOS' -skipMacroValidation -derivedDataPath .build/DerivedData CODE_SIGNING_ALLOWED=NO`, builds a `Release` bundle and verifies compiled binaries with `script/verify_release_no_xctest.sh --products-dir ...`, builds release `atd-recover`, exports the standalone recovery attachments via `xcrun xcresulttool`, and verifies them with `script/test_recovery.py`. Code-signing verification (`codesign --verify --deep --strict`) and opt-in live OAuth / public smoke tests remain manual because GitHub-hosted runners build unsigned.
- **Swan integration workflow ([`.github/workflows/swan-integration.yml`](../.github/workflows/swan-integration.yml)):** runs `./script/test_swan.sh` on `macos-15` when a pull request modifies `ATProtoDrive/Drive/`, `ATProtoDrive/Spaces/`, `Integration/Swan/`, `script/test_swan.sh`, or `.github/sibling-pins.json`, as well as on pushes to `main` and nightly schedules.
- **Updating pinned sibling revisions:** edit the 40-character lowercase hex commit SHA for `Petrel`, `Swan`, `labyrinth`, or `catbird-atproto` in [`.github/sibling-pins.json`](../.github/sibling-pins.json) on a pull request. If the new sibling revision changes Rust or Swift dependencies, update `DriveLabyrinth/Cargo.lock` or `ATProtoDrive.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` in the same pull request so `--locked` builds succeed.
- **Branch protection ruleset:** [`.github/rulesets/main-protection.json`](../.github/rulesets/main-protection.json) defines the `main` branch ruleset requiring `Linux Rust & Script Checks`, `macOS Build, Tests & Recovery`, `Pre-commit checks`, and `Swift Lint & Format` before merge. Apply or update it with repository admin credentials via:

```sh
gh api repos/joshlacal/ATProtoDrive/rulesets --method POST --input .github/rulesets/main-protection.json
```
