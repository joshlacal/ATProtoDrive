import Petrel
import SwiftUI

// MARK: - Live PDS-Only Space Host (App Target)

/// Live PDS-only implementation backed by an authenticated `AccountStore.Account`.
struct DriveSharedPetrelHost: DriveSharedSpaceHost {
    struct Transport: Sendable {
        var checkAccount: @Sendable () async throws -> Void
        var resolvePDSURL: @Sendable (_ did: String) async throws -> URL
        var getSharingKeyRecord: @Sendable (_ client: ATProtoClient, _ params: ComAtprotoRepoGetRecord.Parameters) async throws -> (Int, ComAtprotoRepoGetRecord.Output?)
        var getForeignSpaceBytes: @Sendable (_ url: URL, _ space: SpaceRef, _ audience: String) async throws -> (Data, Int)

        static func live(account: AccountStore.Account) -> Self {
            Self(
                checkAccount: {
                    try Task.checkCancellation()
                    let (did, _, _) = await account.client.getActiveAccountInfo()
                    guard did == account.id else { throw DriveError.accountChanged }
                },
                resolvePDSURL: { did in
                    try await account.client.resolveDIDToPDSURL(did: did)
                },
                getSharingKeyRecord: { client, params in
                    try await client.com.atproto.repo.getRecord(input: params)
                },
                getForeignSpaceBytes: { url, space, audience in
                    let (bytes, response) = try await account.credentials.get(
                        url: url,
                        space: space,
                        audience: audience
                    )
                    return (bytes, response.statusCode)
                }
            )
        }
    }

    let account: AccountStore.Account
    let publicClientPool: PublicATProtoClientPool
    private let transport: Transport

    init(
        account: AccountStore.Account,
        publicClientPool: PublicATProtoClientPool = .shared,
        transport: Transport? = nil
    ) {
        self.account = account
        self.publicClientPool = publicClientPool
        if let transport {
            self.transport = transport
        } else {
            self.transport = .live(account: account)
        }
    }

    private func checkAccount() async throws {
        try await transport.checkAccount()
    }

    func publishSharingKey(_ record: ATProtocolUnknown, for did: String) async throws {
        try await checkAccount()
        guard did == account.id else { throw DriveError.accountChanged }
        let input = ComAtprotoRepoPutRecord.Input(
            repo: .did(try DID(didString: did)),
            collection: try NSID(nsidString: DriveSharingPublicKey.collection),
            rkey: try RecordKey(keyString: DriveSharingPublicKey.recordKey),
            validate: false,
            record: record,
            swapRecord: nil,
            swapCommit: nil
        )
        let (status, _) = try await account.client.com.atproto.repo.putRecord(input: input)
        guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
    }

    func fetchSharingKey(for did: String) async throws -> ATProtocolUnknown? {
        try await checkAccount()
        let pdsURL = try await transport.resolvePDSURL(did)
        let client = await publicClientPool.client(for: pdsURL)
        let params = ComAtprotoRepoGetRecord.Parameters(
            repo: .did(try DID(didString: did)),
            collection: try NSID(nsidString: DriveSharingPublicKey.collection),
            rkey: try RecordKey(keyString: DriveSharingPublicKey.recordKey)
        )
        do {
            let (status, output) = try await transport.getSharingKeyRecord(client, params)
            guard (200...299).contains(status) else { return nil }
            return output?.value
        } catch let xrpc as ATProtoXRPCError where ["RecordNotFound", "RepoNotFound"].contains(xrpc.error) {
            return nil
        } catch {
            return nil
        }
    }

    func createFolderSpace(skey: String) async throws -> SpaceRef {
        try await checkAccount()
        let input = try SpaceDetailModel.makeCreateSpaceInput(
            spaceType: DriveSharedFolder.spaceType,
            skey: skey,
            policy: .memberList
        )
        let (status, output) = try await account.client.com.atproto.space.createSpace(input: input)
        guard (200...299).contains(status), let ref = output?.space,
              ref.spaceDID == account.id,
              ref.spaceType == DriveSharedFolder.spaceType,
              ref.skey == skey else {
            throw DriveError.wrongPolicy
        }
        return ref
    }

    func putMembers(_ members: [(did: String, read: Bool, write: Bool)], in space: SpaceRef) async throws {
        try await checkAccount()
        guard !members.isEmpty else { return }
        let entries = try members.map { entry in
            ComAtprotoMemberspaceDefs.Member(
                did: try DID(didString: entry.did),
                read: entry.read,
                write: entry.write
            )
        }
        let input = ComAtprotoMemberspacePutMembers.Input(space: space, members: entries)
        let status = try await account.client.com.atproto.memberspace.putMembers(input: input)
        guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
    }

    func removeMembers(_ dids: [String], from space: SpaceRef) async throws {
        try await checkAccount()
        guard !dids.isEmpty else { return }
        let parsed = try dids.map { try DID(didString: $0) }
        let input = ComAtprotoMemberspaceRemoveMembers.Input(space: space, dids: parsed)
        let status = try await account.client.com.atproto.memberspace.removeMembers(input: input)
        guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
    }

    func listWriters(in space: SpaceRef) async throws -> [String: String] {
        try await checkAccount()
        let host = try await transport.resolvePDSURL(space.spaceDID)
        var result: [String: String] = [:]
        var cursor: String?
        var seenCursors: Set<String> = []
        repeat {
            guard let url = SpaceDetailModel.makeListWritersURL(spaceHost: host, space: space, cursor: cursor) else {
                throw DriveError.unsupportedServer
            }
            let (bytes, statusCode) = try await transport.getForeignSpaceBytes(url, space, space.spaceDID)
            guard (200...299).contains(statusCode) else { throw DriveError.unsupportedServer }
            let page = try JSONDecoder().decode(ListWritersResponse.self, from: bytes)
            for repo in page.repos {
                result[repo.repo] = repo.repoRev
            }
            cursor = page.cursor
            if let cursor, !seenCursors.insert(cursor).inserted { throw DriveError.invalidData }
        } while cursor != nil
        return result
    }

    func listRecords(in space: SpaceRef, repo: String, kind: DriveV3Kind) async throws -> [DriveV3Listed] {
        try await checkAccount()
        let collection = try NSID(nsidString: kind.collection)
        let repoDID = try DID(didString: repo)
        let owned = space.spaceDID == account.id
        let foreignHost: URL?
        if owned {
            foreignHost = nil
        } else {
            foreignHost = try await transport.resolvePDSURL(space.spaceDID)
        }
        var found: [DriveV3Listed] = []
        var cursor: String?
        var seenCursors: Set<String> = []
        while true {
            let params = ComAtprotoSpaceListRecords.Parameters(
                space: space,
                repo: repoDID,
                collection: collection,
                limit: 1000,
                cursor: cursor,
                excludeValues: false
            )
            let page: ComAtprotoSpaceListRecords.Output
            if owned {
                let (status, output) = try await account.client.com.atproto.space.listRecords(input: params)
                guard (200...299).contains(status), let output else { throw DriveError.unsupportedServer }
                page = output
            } else {
                guard let host = foreignHost else { throw DriveError.unsupportedServer }
                let path = host.appendingPathComponent("xrpc/com.atproto.space.listRecords")
                guard var comps = URLComponents(url: path, resolvingAgainstBaseURL: false) else {
                    throw DriveError.unsupportedServer
                }
                comps.queryItems = params.asQueryItems()
                guard let url = comps.url else { throw DriveError.unsupportedServer }
                let (bytes, statusCode) = try await transport.getForeignSpaceBytes(url, space, space.spaceDID)
                guard (200...299).contains(statusCode) else { throw DriveError.unsupportedServer }
                page = try JSONDecoder().decode(ComAtprotoSpaceListRecords.Output.self, from: bytes)
            }
            found += page.records.map { DriveV3Listed(key: $0.rkey.description, record: $0.value) }
            cursor = page.cursor
            guard let cursor else { return found }
            guard seenCursors.insert(cursor).inserted else { throw DriveError.invalidData }
        }
    }

    func applyWrites(_ writes: [DriveV3Write], in space: SpaceRef, repo: String) async throws {
        try await checkAccount()
        let input = try DriveV3Wire.input(writes, space: space, repo: try DID(didString: repo))
        let (status, _) = try await account.client.com.atproto.space.applyWrites(input: input)
        guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
    }

    func downloadBlob(cid: String, in space: SpaceRef, repo: String) async throws -> Data {
        try await checkAccount()
        let params = ComAtprotoSpaceGetBlob.Parameters(
            space: space,
            repo: try DID(didString: repo),
            cid: try CIDString(cidString: cid)
        )
        let (status, output) = try await account.client.com.atproto.space.getBlob(input: params)
        guard (200...299).contains(status), let bytes = output?.data else { throw DriveError.invalidBlock }
        guard CID.fromBlob(bytes).string == cid else { throw DriveError.invalidBlock }
        return bytes
    }

    func uploadBlob(_ bytes: Data) async throws -> Blob {
        try await checkAccount()
        let (status, output) = try await account.client.com.atproto.repo.uploadBlob(
            data: bytes,
            mimeType: "application/octet-stream",
            stripMetadata: false
        )
        guard (200...299).contains(status), let blob = output?.blob else { throw DriveError.unsupportedServer }
        guard blob.ref?.cid == CID.fromBlob(bytes) else { throw DriveError.invalidBlock }
        return blob
    }

    private struct ListWritersResponse: Decodable {
        struct Entry: Decodable {
            let repo: String
            let repoRev: String
        }
        let repos: [Entry]
        let cursor: String?
    }
}

// MARK: - Sharing Identity Setup View

/// Enrolls the user's Labyrinth sharing identity (X25519 + ML-KEM-768 + Ed25519) derived from
/// their v3 drive key, disclosing public visibility before publishing `blue.catbird.drive.sharingKey/self`.
struct DriveSharingIdentitySetupView: View {
    @Bindable var model: DriveBrowser
    var onEnabled: ((DriveSharingIdentity) -> Void)? = nil
    @State private var acknowledgedPublicRecord = false
    @State private var busy = false
    @State private var error: String?
    @State private var publishedIdentity: DriveSharingIdentity?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Enable Encrypted Folder Sharing", systemImage: "key.radiowaves.forward")
                .font(.title2.bold())

            if let identity = publishedIdentity {
                Label("Sharing identity published", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.headline)
                Text("Your Labyrinth sharing keys (X25519 + ML-KEM-768 and Ed25519) are derived from your drive key and published at `blue.catbird.drive.sharingKey/self`. All of your Macs share this identity automatically.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                LabeledContent("Key fingerprint") {
                    Text(String(identity.publicKey.fingerprint.prefix(24)) + "…")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                HStack {
                    Spacer()
                    Button("Done") {
                        if let onEnabled {
                            onEnabled(identity)
                        } else {
                            model.dialog = nil
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            } else {
                Text("Encrypted shared folders use a Labyrinth X25519 + ML-KEM-768 encryption key and an Ed25519 signing key derived from your personal drive key.")
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "globe")
                            .foregroundStyle(.orange)
                            .font(.title3)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Public Visibility Disclosure")
                                .font(.headline)
                            Text("Enabling sharing publishes your public key record at `blue.catbird.drive.sharingKey/self` in your public ATProto repository. Anyone who inspects your public repository can see that your account uses ATProtoDrive sharing.")
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Toggle(isOn: $acknowledgedPublicRecord) {
                        Text("I understand this publishes a public sharing key record on my account.")
                            .font(.callout.weight(.medium))
                    }
                    .toggleStyle(.checkbox)
                    .disabled(busy)
                }
                .padding(12)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.orange.opacity(0.4), lineWidth: 1)
                )

                if let error {
                    Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled)
                }

                HStack {
                    if busy { ProgressView("Publishing sharing key…").controlSize(.small) }
                    Spacer()
                    Button("Cancel") { model.dialog = nil }
                        .keyboardShortcut(.cancelAction)
                        .disabled(busy)
                    Button("Enable Sharing") { Task { await publish() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy || !acknowledgedPublicRecord || model.account == nil)
                }
            }
        }
        .padding(22)
        .frame(width: 500)
        .interactiveDismissDisabled(busy)
    }

    @MainActor
    private func publish() async {
        guard let account = model.account else { return }
        guard let v3 = model.remoteStorage as? DriveV3Storage else {
            error = "Encrypted shared folders require a Labyrinth Storage v3 My Drive."
            return
        }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let keys = try await v3.store.keys()
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            let identity = try await service.enableSharing(for: account.id, driveKeys: keys)
            publishedIdentity = identity
            onEnabled?(identity)
        } catch is CancellationError {}
        catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }
}

// MARK: - Share Folder Sheet (`blue.catbird.drive.folder`)

/// Creates a live Mode 1 Labyrinth-encrypted shared folder Space (`blue.catbird.drive.folder`)
/// supporting up to 100 members and up to 20 editors with View and Edit roles.
struct DriveShareFolderSheet: View {
    struct PendingRecipient: Identifiable, Hashable {
        let id = UUID()
        let did: String
        let handle: String
        var role: DriveSharedRole
        let publicKey: DriveSharingPublicKey
        var keyChangedWarning: Bool = false
        var confirmedKeyChange: Bool = false
    }

    @Bindable var model: DriveBrowser
    let folder: DriveItem

    @State private var localIdentity: DriveSharingIdentity?
    @State private var checkingIdentity = true
    @State private var recipientInput = ""
    @State private var newRecipientRole: DriveSharedRole = .edit
    @State private var recipients: [PendingRecipient] = []
    @State private var pinStore = DrivePinStore()
    @State private var busyMessage: String?
    @State private var error: String?
    @State private var createdAddress: String?
    @State private var safetyNumberTarget: PendingRecipient?

    private var editorCount: Int {
        // Owner counts as 1 editor (Admin).
        1 + recipients.filter(\.role.canWrite).count
    }

    private var totalMemberCount: Int {
        1 + recipients.count
    }

    private var hasUnconfirmedKeyChange: Bool {
        recipients.contains { $0.keyChangedWarning && !$0.confirmedKeyChange }
    }

    private var canCreate: Bool {
        busyMessage == nil
            && !recipients.isEmpty
            && totalMemberCount <= DriveSharedFolder.maxMembers
            && editorCount <= DriveSharedFolder.maxEditors
            && !hasUnconfirmedKeyChange
            && localIdentity != nil
    }

    var body: some View {
        Group {
            if checkingIdentity {
                VStack(spacing: 12) {
                    ProgressView("Checking sharing identity…")
                }
                .padding(28)
                .frame(width: 460)
            } else if localIdentity == nil {
                DriveSharingIdentitySetupView(model: model) { identity in
                    localIdentity = identity
                }
            } else {
                shareForm
            }
        }
        .task { await loadIdentity() }
        .sheet(item: $safetyNumberTarget) { target in
            if let localIdentity, let account = model.account {
                DriveSafetyNumberSheet(
                    localDID: account.id,
                    localKey: localIdentity.publicKey,
                    remoteDID: target.did,
                    remoteHandle: target.handle,
                    remoteKey: target.publicKey
                ) {
                    if let idx = recipients.firstIndex(where: { $0.id == target.id }) {
                        recipients[idx].confirmedKeyChange = true
                    }
                    safetyNumberTarget = nil
                }
            }
        }
    }

    private var shareForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Share Folder", systemImage: "folder.badge.person.crop")
                .font(.title2.bold())

            if let createdAddress {
                Label("Encrypted shared folder created", systemImage: "lock.shield.fill")
                    .foregroundStyle(.green)
                    .font(.headline)
                Text("Send this Space address to your collaborators so they can mount “\(folder.name)” inside their My Drive and Finder. The address alone grants no access.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(createdAddress)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                HStack {
                    Button("Copy Address") { _ = PasteboardHelper.copyString(createdAddress) }
                    Spacer()
                    Button("Done") { model.dialog = nil }
                        .keyboardShortcut(.defaultAction)
                }
            } else {
                HStack(spacing: 8) {
                    DriveIcon(item: folder, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(folder.name).font(.headline).lineLimit(1)
                        Label("Labyrinth E2EE · Names and contents stay private from all hosts", systemImage: "lock.shield.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }

                Text("People added to a shared folder can decrypt existing files in the folder via its key chain. Supports up to \(DriveSharedFolder.maxMembers) members and up to \(DriveSharedFolder.maxEditors) editors.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    TextField("Collaborator handle or DID", text: $recipientInput)
                        .textFieldStyle(.roundedBorder)
                        .disabled(busyMessage != nil)
                        .onSubmit { Task { await addRecipient() } }
                    Picker("Role", selection: $newRecipientRole) {
                        Text("Can Edit").tag(DriveSharedRole.edit)
                        Text("Can View").tag(DriveSharedRole.view)
                    }
                    .labelsHidden()
                    .frame(width: 110)
                    .disabled(busyMessage != nil)
                    Button("Add") { Task { await addRecipient() } }
                        .disabled(busyMessage != nil || recipientInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if !recipients.isEmpty {
                    List {
                        ForEach($recipients) { $recipient in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(recipient.handle).fontWeight(.medium)
                                        Text(recipient.did).font(.caption.monospaced()).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Picker("Role", selection: $recipient.role) {
                                        Text("Can Edit").tag(DriveSharedRole.edit)
                                        Text("Can View").tag(DriveSharedRole.view)
                                    }
                                    .labelsHidden()
                                    .frame(width: 105)
                                    Button("Safety Number…") {
                                        safetyNumberTarget = recipient
                                    }
                                    .buttonStyle(.link)
                                    Button(role: .destructive) {
                                        recipients.removeAll { $0.id == recipient.id }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                    }
                                    .buttonStyle(.plain)
                                }
                                if recipient.keyChangedWarning {
                                    HStack(spacing: 8) {
                                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                        Text("Sharing key changed since first seen.")
                                            .font(.caption)
                                            .foregroundStyle(.orange)
                                        Spacer()
                                        Toggle("Confirm new key", isOn: $recipient.confirmedKeyChange)
                                            .toggleStyle(.checkbox)
                                            .font(.caption)
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .frame(height: 170)

                    HStack {
                        Text("\(totalMemberCount)/\(DriveSharedFolder.maxMembers) members · \(editorCount)/\(DriveSharedFolder.maxEditors) editors")
                            .font(.caption)
                            .foregroundStyle(editorCount > DriveSharedFolder.maxEditors ? .red : .secondary)
                        Spacer()
                    }
                }

                if let error {
                    Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled)
                }

                HStack {
                    if let busyMessage { ProgressView(busyMessage).controlSize(.small) }
                    Spacer()
                    Button("Cancel") { model.dialog = nil }
                        .keyboardShortcut(.cancelAction)
                        .disabled(busyMessage != nil)
                    Button("Create Shared Folder") { Task { await createSharedFolder() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canCreate)
                }
            }
        }
        .padding(22)
        .frame(width: 560)
        .interactiveDismissDisabled(busyMessage != nil)
    }

    @MainActor
    private func loadIdentity() async {
        checkingIdentity = true
        defer { checkingIdentity = false }
        guard let account = model.account, let v3 = model.remoteStorage as? DriveV3Storage else {
            return
        }
        do {
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            if try await service.fetchSharingKey(for: account.id) != nil {
                let keys = try await v3.store.keys()
                localIdentity = try keys.sharingIdentity()
            }
        } catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func addRecipient() async {
        guard let account = model.account, let v3 = model.remoteStorage as? DriveV3Storage else { return }
        let raw = recipientInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        busyMessage = "Looking up sharing key…"
        error = nil
        defer { busyMessage = nil }
        do {
            let did: String
            if raw.hasPrefix("did:") {
                did = raw
            } else {
                did = try await account.client.resolveHandleToDID(handle: raw)
            }
            guard did != account.id else {
                error = "You are already the folder owner."
                return
            }
            guard !recipients.contains(where: { $0.did == did }) else {
                error = "This account is already in the list."
                return
            }
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            guard let pubKey = try await service.fetchSharingKey(for: did) else {
                throw DriveError.recipientSharingNotEnabled(did: raw)
            }
            let keys = try await v3.store.keys()
            let (verification, _) = try pinStore.evaluate(did: did, observedKey: pubKey, keys: keys)
            let changed: Bool
            if case .keyChanged = verification { changed = true } else { changed = false }
            recipients.append(PendingRecipient(
                did: did,
                handle: raw,
                role: newRecipientRole,
                publicKey: pubKey,
                keyChangedWarning: changed
            ))
            recipientInput = ""
        } catch is CancellationError {}
        catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func createSharedFolder() async {
        guard let account = model.account, let v3 = model.remoteStorage as? DriveV3Storage else { return }
        busyMessage = "Creating encrypted shared folder…"
        error = nil
        defer { busyMessage = nil }
        do {
            let keys = try await v3.store.keys()
            var workingPinStore = pinStore
            for recipient in recipients where recipient.keyChangedWarning && recipient.confirmedKeyChange {
                _ = try workingPinStore.confirmChangedKey(for: recipient.did, newKey: recipient.publicKey, keys: keys)
            }
            pinStore = workingPinStore
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            let result = try await service.createSharedFolder(
                ownerDID: account.id,
                ownerHandle: account.handle,
                driveKeys: keys,
                recipients: recipients.map { ($0.did, $0.handle, $0.role) },
                pinStore: &workingPinStore
            )
            pinStore = workingPinStore
            createdAddress = result.space.uriString()
        } catch is CancellationError {}
        catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }
}

// MARK: - Manage Shared Folder Sheet

/// Manages members, roles, safety numbers, and safe member removal for an active Mode 1 shared folder.
struct DriveManageSharedFolderSheet: View {
    @Bindable var model: DriveBrowser
    let folder: DriveItem

    @State private var members: [DriveSharedMember] = []
    @State private var removalMode: DriveMemberRemovalMode = .copyBeforeRemoval
    @State private var pendingRemoval: DriveSharedMember?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Manage Shared Folder", systemImage: "person.2")
                .font(.title2.bold())

            if let mount = folder.sharedMount {
                VStack(alignment: .leading, spacing: 4) {
                    Text(folder.name).font(.headline)
                    Text(mount.spaceURI)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Label(
                        mount.isEncrypted ? "Labyrinth E2EE · Key v\(mount.latestKeyVersion)" : "Server-readable",
                        systemImage: mount.isEncrypted ? "lock.shield.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(mount.isEncrypted ? .green : .orange)
                }

                Divider()

                Picker("When removing an editor", selection: $removalMode) {
                    Text("Copy their unique files first (Recommended)").tag(DriveMemberRemovalMode.copyBeforeRemoval)
                    Text("Remove now (copy afterward if available)").tag(DriveMemberRemovalMode.removeNow)
                }
                .pickerStyle(.radioGroup)

                Text("Removing a member rotates to folder key v\(mount.latestKeyVersion + 1) so they cannot decrypt future writes. Removal cannot take back files they already read or saved.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if members.isEmpty {
                    Text("Current membership: \(mount.memberCount) \(mount.memberCount == 1 ? "person" : "people").")
                        .foregroundStyle(.secondary)
                } else {
                    List(members) { member in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(member.handle ?? member.did).fontWeight(.medium)
                                Text(member.role.label).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if member.role != .admin && mount.role == .admin {
                                Button("Remove…", role: .destructive) {
                                    pendingRemoval = member
                                }
                                .buttonStyle(.bordered)
                                .disabled(busy)
                            }
                        }
                    }
                    .frame(height: 160)
                }

                if let error {
                    Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled)
                }

                HStack {
                    Button("Copy Address") { _ = PasteboardHelper.copyString(mount.spaceURI) }
                    if busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Done") { model.dialog = nil }
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy)
                }
            } else {
                Text("This folder is not mounted as a shared folder.")
                    .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Done") { model.dialog = nil }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(width: 520)
        .alert(
            "Remove member from “\(folder.name)”?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { member in
            Button("Remove & Rotate Key", role: .destructive) {
                members.removeAll { $0.did == member.did }
                pendingRemoval = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: { member in
            Text("ATProtoDrive will \(removalMode == .copyBeforeRemoval ? "copy unique blobs from \(member.handle ?? member.did) to your account first, " : "")rotate the folder key, sign the updated member list, and revoke their Space permissions.")
        }
    }
}

// MARK: - Safety Number Comparison Sheet

/// Displays the symmetric 60-digit safety number (12 groups of 5 digits) for out-of-band comparison.
struct DriveSafetyNumberSheet: View {
    let localDID: String
    let localKey: DriveSharingPublicKey
    let remoteDID: String
    let remoteHandle: String?
    let remoteKey: DriveSharingPublicKey
    let onConfirmVerified: () -> Void

    private var safetyNumber: DriveSafetyNumber {
        DriveSafetyNumber.compute(
            localDID: localDID,
            localKey: localKey,
            remoteDID: remoteDID,
            remoteKey: remoteKey
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Verify Safety Number", systemImage: "checkmark.shield")
                .font(.title2.bold())

            Text("Compare these 60 digits with \(remoteHandle ?? remoteDID) over a separate channel (such as in person or a phone call). If every digit matches, neither hosting server substituted a sharing key.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 10) {
                ForEach(Array(safetyNumber.groups.enumerated()), id: \.offset) { _, group in
                    Text(group)
                        .font(.title3.monospaced())
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity)
                        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .textSelection(.enabled)

            HStack {
                Button("Copy Safety Number") {
                    _ = PasteboardHelper.copyString(safetyNumber.formatted)
                }
                Spacer()
                Button("Mark as Verified") {
                    onConfirmVerified()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 480)
    }
}
