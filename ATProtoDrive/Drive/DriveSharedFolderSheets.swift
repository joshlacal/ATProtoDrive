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
        let bytes: Data
        if space.spaceDID == account.id {
            let params = ComAtprotoSpaceGetBlob.Parameters(
                space: space,
                repo: try DID(didString: repo),
                cid: try CIDString(cidString: cid)
            )
            let (status, output) = try await account.client.com.atproto.space.getBlob(input: params)
            guard (200...299).contains(status), let data = output?.data else { throw DriveError.invalidBlock }
            bytes = data
        } else {
            let host = try await transport.resolvePDSURL(space.spaceDID)
            let path = host.appendingPathComponent("xrpc/com.atproto.space.getBlob")
            guard var comps = URLComponents(url: path, resolvingAgainstBaseURL: false) else {
                throw DriveError.invalidBlock
            }
            comps.queryItems = [
                URLQueryItem(name: "space", value: space.uriString()),
                URLQueryItem(name: "repo", value: repo),
                URLQueryItem(name: "cid", value: cid),
            ]
            guard let url = comps.url else { throw DriveError.invalidBlock }
            let (data, statusCode) = try await transport.getForeignSpaceBytes(url, space, space.spaceDID)
            guard (200...299).contains(statusCode) else { throw DriveError.invalidBlock }
            bytes = data
        }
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

// MARK: - Shared Role Badge

/// Distinct semantic role badge for encrypted shared folder collaborators.
struct DriveSharedRoleBadge: View {
    let role: DriveSharedRole

    private var title: String {
        switch role {
        case .admin: "Owner"
        case .edit: "Editor"
        case .view: "Viewer"
        }
    }

    private var symbolName: String {
        switch role {
        case .admin: "crown.fill"
        case .edit: "pencil"
        case .view: "eye"
        }
    }

    private var tint: Color {
        switch role {
        case .admin: .indigo
        case .edit: DriveTheme.systemAccent
        case .view: .secondary
        }
    }

    var body: some View {
        Label(title, systemImage: symbolName)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.13), in: Capsule())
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
    @State private var copiedFingerprint = false
    @State private var copyResetToken = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                LabyrinthVaultEmblem(
                    systemImage: "key.radiowaves.forward",
                    accent: .indigo,
                    size: 42
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enable Encrypted Folder Sharing")
                        .font(.title2.bold())
                    Text("Labyrinth X25519 + ML-KEM-768 + Ed25519")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            if let identity = publishedIdentity {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Sharing identity published", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(DriveTheme.encryptedGreen)
                        .font(.headline)
                    Text("Your Labyrinth sharing keys (X25519 + ML-KEM-768 and Ed25519) are derived from your drive key and published at `blue.catbird.drive.sharingKey/self`. All of your Macs share this identity automatically.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Text("Key fingerprint")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(String(identity.publicKey.fingerprint.prefix(24)) + "…")
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        Button {
                            guard PasteboardHelper.copyString(identity.publicKey.fingerprint) else { return }
                            copiedFingerprint = true
                            copyResetToken += 1
                        } label: {
                            Image(systemName: copiedFingerprint ? "checkmark" : "doc.on.doc")
                                .font(.caption)
                                .foregroundStyle(copiedFingerprint ? DriveTheme.encryptedGreen : .secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(copiedFingerprint ? "Copied" : "Copy full key fingerprint")
                        .accessibilityLabel(copiedFingerprint ? "Copied key fingerprint" : "Copy full key fingerprint")
                        .task(id: copyResetToken) {
                            guard copyResetToken > 0 else { return }
                            try? await Task.sleep(for: .seconds(1.8))
                            if !Task.isCancelled {
                                copiedFingerprint = false
                            }
                        }
                    }
                    .padding(10)
                    .background(DriveTheme.inputSurface.opacity(0.75), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))
                }

                Divider()

                HStack {
                    Spacer()
                    Button("Done") {
                        if let onEnabled {
                            onEnabled(identity)
                        } else {
                            model.dialog = nil
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            } else {
                Text("Encrypted shared folders use a Labyrinth X25519 + ML-KEM-768 encryption key and an Ed25519 signing key derived from your personal drive key. Private decryption keys never leave your devices.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "globe")
                            .foregroundStyle(DriveTheme.conflictAmber)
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
                .background(DriveTheme.conflictAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.conflictAmber.opacity(0.35), lineWidth: 1)
                )

                if let error {
                    Text(error)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .font(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                HStack {
                    if busy { ProgressView("Publishing sharing key…").controlSize(.small) }
                    Spacer()
                    Button("Cancel") { model.dialog = nil }
                        .keyboardShortcut(.cancelAction)
                        .disabled(busy)
                    Button("Enable Sharing") { Task { await publish() } }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy || !acknowledgedPublicRecord || model.account == nil)
                }
            }
        }
        .padding(22)
        .frame(width: 500)
        .background(DriveTheme.workspaceCanvas)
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
    @State private var copiedAddress = false
    @State private var copyResetToken = 0
    @State private var safetyNumberTarget: PendingRecipient?
    @FocusState private var recipientFieldFocused: Bool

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
                .background(DriveTheme.workspaceCanvas)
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
            HStack(spacing: 12) {
                Image(systemName: "folder.badge.person.crop")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(DriveTheme.folderCyanGradient)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Share Encrypted Folder")
                        .font(.title2.bold())
                    HStack(spacing: 6) {
                        Text(folder.name)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Label("Labyrinth E2EE", systemImage: "lock.shield.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(DriveTheme.encryptedGreen)
                    }
                }
                Spacer(minLength: 0)
            }

            if let createdAddress {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Encrypted shared folder created", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(DriveTheme.encryptedGreen)
                        .font(.headline)
                    Text("Send this Space address to your collaborators so they can mount “\(folder.name)” inside their My Drive and Finder. The address alone grants no access — only authorized members can unwrap the folder key.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(createdAddress)
                        .font(.system(.callout, design: .monospaced))
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DriveTheme.inputSurface, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                        )
                        .textSelection(.enabled)
                }

                Divider()

                HStack {
                    Button(
                        copiedAddress ? "Copied Address" : "Copy Address",
                        systemImage: copiedAddress ? "checkmark" : "doc.on.doc"
                    ) {
                        copyAddress(createdAddress)
                    }
                    .foregroundStyle(copiedAddress ? DriveTheme.encryptedGreen : .primary)
                    .task(id: copyResetToken) {
                        guard copyResetToken > 0 else { return }
                        try? await Task.sleep(for: .seconds(1.8))
                        if !Task.isCancelled {
                            copiedAddress = false
                        }
                    }
                    Spacer()
                    Button("Done") { model.dialog = nil }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            } else {
                Text("People added to this folder can decrypt its existing files via its key chain. Supports up to \(DriveSharedFolder.maxMembers) members and \(DriveSharedFolder.maxEditors) editors.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    TextField("Collaborator handle or DID (e.g. bob.bsky.social)", text: $recipientInput)
                        .textFieldStyle(.roundedBorder)
                        .focused($recipientFieldFocused)
                        .disabled(busyMessage != nil)
                        .onSubmit { Task { await addRecipient() } }
                    Picker("Role", selection: $newRecipientRole) {
                        Text("Editor").tag(DriveSharedRole.edit)
                        Text("Viewer").tag(DriveSharedRole.view)
                    }
                    .labelsHidden()
                    .frame(width: 96)
                    .disabled(busyMessage != nil)
                    Button("Add") { Task { await addRecipient() } }
                        .disabled(busyMessage != nil || recipientInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if recipients.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "person.badge.plus")
                            .font(.title3)
                            .foregroundStyle(.tertiary)
                        Text("Add at least one collaborator above")
                            .font(.callout.weight(.medium))
                        Text("Each collaborator must enable Encrypted Folder Sharing on their account first.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 22)
                    .padding(.horizontal, 16)
                    .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                    )
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array($recipients.enumerated()), id: \.element.id) { index, $recipient in
                                if index > 0 {
                                    Divider()
                                }
                                recipientRow($recipient)
                            }
                        }
                    }
                    .frame(height: min(CGFloat(recipients.count) * 66 + 12, 192))
                    .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                    )

                    HStack(spacing: 10) {
                        if let account = model.account {
                            DriveSharedRoleBadge(role: .admin)
                            Text("You (\(account.handle))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Text("\(totalMemberCount)/\(DriveSharedFolder.maxMembers) members · \(editorCount)/\(DriveSharedFolder.maxEditors) editors")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(
                                (editorCount > DriveSharedFolder.maxEditors || totalMemberCount > DriveSharedFolder.maxMembers)
                                    ? DriveTheme.destructiveRed
                                    : .secondary
                            )
                    }
                }

                if let error {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.destructiveRed)
                            .padding(.top, 2)
                        Text(error)
                            .foregroundStyle(DriveTheme.destructiveRed)
                            .font(.callout)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Divider()

                HStack {
                    if let busyMessage { ProgressView(busyMessage).controlSize(.small) }
                    Spacer()
                    Button("Cancel") { model.dialog = nil }
                        .keyboardShortcut(.cancelAction)
                        .disabled(busyMessage != nil)
                    Button("Create Shared Folder") { Task { await createSharedFolder() } }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canCreate)
                }
            }
        }
        .padding(22)
        .frame(width: 560)
        .background(DriveTheme.workspaceCanvas)
        .interactiveDismissDisabled(busyMessage != nil)
        .task {
            await Task.yield()
            if createdAddress == nil {
                recipientFieldFocused = true
            }
        }
    }

    private func recipientRow(_ recipient: Binding<PendingRecipient>) -> some View {
        let value = recipient.wrappedValue
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(value.handle)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        DriveSharedRoleBadge(role: value.role)
                    }
                    Text(value.did)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Picker("Role", selection: recipient.role) {
                    Text("Editor").tag(DriveSharedRole.edit)
                    Text("Viewer").tag(DriveSharedRole.view)
                }
                .labelsHidden()
                .frame(width: 92)
                .controlSize(.small)

                Button("Safety Number…") {
                    safetyNumberTarget = value
                }
                .buttonStyle(.link)
                .font(.caption)

                Button(role: .destructive) {
                    recipients.removeAll { $0.id == value.id }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove \(value.handle) from recipient list")
                .accessibilityLabel("Remove \(value.handle)")
            }

            if value.keyChangedWarning {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(DriveTheme.conflictAmber)
                    Text("Sharing key changed since first seen.")
                        .font(.caption)
                        .foregroundStyle(DriveTheme.conflictAmber)
                    Spacer()
                    Toggle("Confirm new key", isOn: recipient.confirmedKeyChange)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(DriveTheme.conflictAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func copyAddress(_ address: String) {
        guard PasteboardHelper.copyString(address) else { return }
        copiedAddress = true
        copyResetToken += 1
    }

    @MainActor
    private func loadIdentity() async {
        checkingIdentity = true
        defer { checkingIdentity = false }
        guard let account = model.account, let v3 = model.remoteStorage as? DriveV3Storage else {
            return
        }
        do {
            pinStore = (try? await v3.loadPinStore()) ?? DrivePinStore()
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
        let raw = AccountStore.normalizeHandle(recipientInput)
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
            var workingPinStore = try await v3.loadPinStore()
            var sealedPinsToSave: [DriveV3Sealed] = []
            for recipient in recipients where recipient.keyChangedWarning && recipient.confirmedKeyChange {
                let sealed = try workingPinStore.confirmChangedKey(
                    for: recipient.did,
                    newKey: recipient.publicKey,
                    keys: keys
                )
                sealedPinsToSave.append(sealed)
            }

            busyMessage = "Collecting folder contents…"
            let subtree = try await v3.collectSubtreeForSharing(folderID: folder.id)

            busyMessage = "Sealing shared Space…"
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            let result = try await service.createSharedFolder(
                ownerDID: account.id,
                ownerHandle: account.handle,
                driveKeys: keys,
                recipients: recipients.map { ($0.did, $0.handle, $0.role) },
                pinStore: &workingPinStore,
                existingContentsToMove: subtree.contents,
                existingItemsToMove: subtree.items
            )
            sealedPinsToSave.append(contentsOf: result.newPins)

            busyMessage = "Saving mount & TOFU pins…"
            if !sealedPinsToSave.isEmpty {
                try await v3.savePins(sealedPinsToSave, updating: workingPinStore)
            }
            pinStore = workingPinStore
            _ = try await v3.convertFolderToShared(
                folderID: folder.id,
                mount: result.mount,
                removingMovedIDs: Set(subtree.items.map(\.id))
            )
            model.library.changed(account.id)
            model.onLocalChange?(account.id)
            await model.load(synchronize: true)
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
    private struct PendingInviteKeyChange: Identifiable {
        let id = UUID()
        let did: String
        let handle: String
        let role: DriveSharedRole
        let publicKey: DriveSharingPublicKey
    }

    private struct SafetyNumberTarget: Identifiable {
        let id: String
        let did: String
        let handle: String?
        let publicKey: DriveSharingPublicKey
    }

    @Bindable var model: DriveBrowser
    let folder: DriveItem

    @State private var members: [DriveSharedMember] = []
    @State private var memberKeys: [String: DriveSharingPublicKey] = [:]
    @State private var loadedMemberList: DriveSharedMemberList?
    @State private var loadedKeysByVersion: [Int: Data] = [:]
    @State private var activeKeyVersion: Int?
    @State private var loadedOwnerIdentity: DriveSharingIdentity?
    @State private var inviteInput = ""
    @State private var inviteRole: DriveSharedRole = .edit
    @State private var pendingInviteKeyChange: PendingInviteKeyChange?
    @State private var safetyNumberTarget: SafetyNumberTarget?
    @State private var removalMode: DriveMemberRemovalMode = .copyBeforeRemoval
    @State private var pendingRemoval: DriveSharedMember?
    @State private var isLoadingMembers = false
    @State private var busyMessage: String?
    @State private var copiedAddress = false
    @State private var copyResetToken = 0
    @State private var statusNotice: String?
    @State private var error: String?

    private var busy: Bool { busyMessage != nil }

    private var editorCount: Int {
        members.filter(\.role.canWrite).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "person.2.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(DriveTheme.systemAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Manage Shared Folder — \(folder.name)")
                        .font(.title3.bold())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }

            if let mount = folder.sharedMount {
                let displayKeyVersion = activeKeyVersion ?? mount.latestKeyVersion
                let memberTotal = max(members.count, mount.memberCount)
                let editorTotal = members.isEmpty ? (mount.role.canWrite ? 1 : 0) : editorCount

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Label(
                            mount.isEncrypted ? "Labyrinth E2EE · Key v\(displayKeyVersion)" : "Server-readable",
                            systemImage: mount.isEncrypted ? "lock.shield.fill" : "exclamationmark.triangle.fill"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(mount.isEncrypted ? DriveTheme.encryptedGreen : DriveTheme.conflictAmber)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            (mount.isEncrypted ? DriveTheme.encryptedGreen : DriveTheme.conflictAmber).opacity(0.13),
                            in: Capsule()
                        )

                        DriveSharedRoleBadge(role: mount.role)
                        Spacer()
                        Text("\(memberTotal)/\(DriveSharedFolder.maxMembers) members · \(editorTotal)/\(DriveSharedFolder.maxEditors) editors")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    Text(mount.spaceURI)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                .padding(11)
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )

                if mount.role == .admin {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            TextField("Collaborator handle or DID (e.g. carol.bsky.social)", text: $inviteInput)
                                .textFieldStyle(.roundedBorder)
                                .disabled(busy || isLoadingMembers)
                                .onSubmit { Task { await addCollaborator(mount: mount) } }
                            Picker("Role", selection: $inviteRole) {
                                Text("Editor").tag(DriveSharedRole.edit)
                                Text("Viewer").tag(DriveSharedRole.view)
                            }
                            .labelsHidden()
                            .frame(width: 96)
                            .disabled(busy || isLoadingMembers)
                            Button("Add") {
                                Task { await addCollaborator(mount: mount) }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(
                                busy
                                    || isLoadingMembers
                                    || loadedMemberList == nil
                                    || inviteInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            )
                        }

                        if let pending = pendingInviteKeyChange {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundStyle(DriveTheme.conflictAmber)
                                    Text("Sharing key changed for @\(pending.handle) since first seen.")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(DriveTheme.conflictAmber)
                                    Spacer()
                                    Button("Safety Number…") {
                                        safetyNumberTarget = SafetyNumberTarget(
                                            id: pending.did,
                                            did: pending.did,
                                            handle: pending.handle,
                                            publicKey: pending.publicKey
                                        )
                                    }
                                    .buttonStyle(.link)
                                    .font(.caption)
                                }
                                HStack(spacing: 8) {
                                    Button("Cancel") {
                                        pendingInviteKeyChange = nil
                                    }
                                    .controlSize(.small)
                                    Button("Confirm New Key & Add") {
                                        Task { await confirmChangedKeyAndAdd(pending, mount: mount) }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .disabled(busy)
                                }
                            }
                            .padding(9)
                            .background(DriveTheme.conflictAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
                        }
                    }
                }

                if isLoadingMembers && members.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading verified member roster…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
                } else if members.isEmpty {
                    VStack(spacing: 4) {
                        Text("Current membership: \(mount.memberCount) \(mount.memberCount == 1 ? "person" : "people").")
                            .font(.callout.weight(.medium))
                        Text("Refresh to inspect the signed folder key roster from your Space.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                    .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(members.enumerated()), id: \.element.id) { index, member in
                                if index > 0 {
                                    Divider()
                                }
                                memberRow(member, mount: mount)
                            }
                        }
                    }
                    .frame(height: min(CGFloat(members.count) * 58 + 8, 210))
                    .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                    )
                }

                if mount.role == .admin {
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("When removing or demoting an editor", selection: $removalMode) {
                            Text("Copy their unique files first (Recommended)").tag(DriveMemberRemovalMode.copyBeforeRemoval)
                            Text("Remove now (copy afterward if available)").tag(DriveMemberRemovalMode.removeNow)
                        }
                        .pickerStyle(.radioGroup)
                        .disabled(busy)

                        Text("Removing or demoting an editor rotates to folder key v\(displayKeyVersion + 1) so they cannot decrypt future writes or continue editing.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if let statusNotice {
                    Label(statusNotice, systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(DriveTheme.encryptedGreen)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let error {
                    Text(error)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .font(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                HStack(spacing: 8) {
                    Button(
                        copiedAddress ? "Copied" : "Copy Address",
                        systemImage: copiedAddress ? "checkmark" : "doc.on.doc"
                    ) {
                        guard PasteboardHelper.copyString(mount.spaceURI) else { return }
                        copiedAddress = true
                        copyResetToken += 1
                    }
                    .foregroundStyle(copiedAddress ? DriveTheme.encryptedGreen : .primary)
                    .task(id: copyResetToken) {
                        guard copyResetToken > 0 else { return }
                        try? await Task.sleep(for: .seconds(1.8))
                        if !Task.isCancelled {
                            copiedAddress = false
                        }
                    }

                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task { await loadMembership(for: mount) }
                    }
                    .disabled(busy || isLoadingMembers)

                    if let busyMessage { ProgressView(busyMessage).controlSize(.small) }
                    Spacer()
                    Button("Done") { model.dialog = nil }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy)
                }
            } else {
                Text("This folder is not mounted as a shared folder.")
                    .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Done") { model.dialog = nil }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(width: 580)
        .background(DriveTheme.workspaceCanvas)
        .interactiveDismissDisabled(busy)
        .task {
            if let mount = folder.sharedMount {
                await loadMembership(for: mount)
            }
        }
        .sheet(item: $safetyNumberTarget) { target in
            if let ownerIdentity = loadedOwnerIdentity, let account = model.account {
                DriveSafetyNumberSheet(
                    localDID: account.id,
                    localKey: ownerIdentity.publicKey,
                    remoteDID: target.did,
                    remoteHandle: target.handle,
                    remoteKey: target.publicKey
                ) {
                    Task { await markSafetyNumberVerified(for: target.did) }
                    safetyNumberTarget = nil
                }
            }
        }
        .alert(
            "Remove member from “\(folder.name)”?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { member in
            Button("Remove & Rotate Key", role: .destructive) {
                pendingRemoval = nil
                if let mount = folder.sharedMount {
                    Task { await removeMember(member, mount: mount) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { member in
            Text("ATProtoDrive will \(removalMode == .copyBeforeRemoval ? "copy unique blobs from \(member.handle ?? member.did) to your account first, " : "")rotate the folder key, sign the updated member list, and revoke their Space permissions.")
        }
    }

    private func memberInitials(for member: DriveSharedMember) -> String {
        let source = (member.handle ?? member.did).trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
        let parts = source.split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "_" || $0 == " " })
        if parts.count >= 2, let first = parts[0].first, let second = parts[1].first {
            return "\(first)\(second)".uppercased()
        }
        return String(source.prefix(2)).uppercased()
    }

    private func memberRow(_ member: DriveSharedMember, mount: DriveSharedMount) -> some View {
        let isLocalAccount = member.did == model.account?.id
        let roleBinding = Binding<DriveSharedRole>(
            get: { member.role },
            set: { newRole in
                guard newRole != member.role, newRole != .admin else { return }
                Task { await changeRole(of: member, to: newRole, mount: mount) }
            }
        )
        return HStack(spacing: 10) {
            Text(memberInitials(for: member))
                .font(.caption.weight(.semibold))
                .foregroundStyle(member.role == .admin ? Color.indigo : DriveTheme.systemAccent)
                .frame(width: 28, height: 28)
                .background(
                    (member.role == .admin ? Color.indigo : DriveTheme.systemAccent).opacity(0.14),
                    in: Circle()
                )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(member.handle.map { "@\($0)" } ?? member.did)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    if isLocalAccount {
                        Text("You")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    if member.role == .admin || mount.role != .admin {
                        DriveSharedRoleBadge(role: member.role)
                    }
                }
                if member.handle != nil {
                    Text(member.did)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }

            Spacer(minLength: 8)

            if member.role == .admin {
                Text("Owner")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            } else {
                if mount.role == .admin {
                    Picker("Role", selection: roleBinding) {
                        Text("Editor").tag(DriveSharedRole.edit)
                        Text("Viewer").tag(DriveSharedRole.view)
                    }
                    .labelsHidden()
                    .frame(width: 90)
                    .controlSize(.small)
                    .disabled(busy)
                }

                if !isLocalAccount {
                    Button("Safety Number") {
                        Task { await openSafetyNumber(for: member) }
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .disabled(busy)
                }

                if mount.role == .admin {
                    Button("Remove", role: .destructive) {
                        pendingRemoval = member
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(busy)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    @MainActor
    private func openSafetyNumber(for member: DriveSharedMember) async {
        guard let account = model.account else { return }
        if let cached = memberKeys[member.did] {
            safetyNumberTarget = SafetyNumberTarget(
                id: member.did,
                did: member.did,
                handle: member.handle,
                publicKey: cached
            )
            return
        }
        busyMessage = "Loading sharing key…"
        error = nil
        defer { busyMessage = nil }
        do {
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            guard let fetched = try await service.fetchSharingKey(for: member.did) else {
                throw DriveError.recipientSharingNotEnabled(did: member.handle ?? member.did)
            }
            memberKeys[member.did] = fetched
            safetyNumberTarget = SafetyNumberTarget(
                id: member.did,
                did: member.did,
                handle: member.handle,
                publicKey: fetched
            )
        } catch is CancellationError {
            return
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func markSafetyNumberVerified(for did: String) async {
        guard let v3 = model.remoteStorage as? DriveV3Storage else { return }
        do {
            let keys = try await v3.store.keys()
            var pinStore = try await v3.loadPinStore()
            if pinStore.pins[did] != nil {
                let sealed = try pinStore.markVerified(for: did, keys: keys)
                try await v3.savePin(sealed, updating: pinStore)
            } else if let pubKey = memberKeys[did] {
                let sealed = try pinStore.confirmChangedKey(for: did, newKey: pubKey, keys: keys, verified: true)
                try await v3.savePin(sealed, updating: pinStore)
            }
            statusNotice = "Safety number verified."
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func persistMountUpdate(
        originalMount: DriveSharedMount,
        keyVersion: Int,
        memberList: DriveSharedMemberList
    ) async throws {
        guard let account = model.account, let v3 = model.remoteStorage as? DriveV3Storage else { return }
        let updatedRole = memberList.role(for: account.id) ?? originalMount.role
        let updatedMount = DriveSharedMount(
            spaceURI: originalMount.spaceURI,
            ownerDID: originalMount.ownerDID,
            latestKeyVersion: keyVersion,
            role: updatedRole,
            memberCount: memberList.members.count,
            isEncrypted: originalMount.isEncrypted
        )
        _ = try await v3.updateSharedMount(folderID: folder.id, mount: updatedMount)
        model.library.changed(account.id)
        model.onLocalChange?(account.id)
        await model.load(synchronize: true)
    }

    @MainActor
    private func loadMembership(for mount: DriveSharedMount) async {
        guard let account = model.account, let v3 = model.remoteStorage as? DriveV3Storage else {
            return
        }
        isLoadingMembers = true
        error = nil
        defer { isLoadingMembers = false }
        do {
            let space = try SpaceRef(uriString: mount.spaceURI)
            let host = DriveSharedPetrelHost(account: account)
            let service = DriveSharedFolderService(host: host)
            let keys = try await v3.store.keys()
            let identity = try keys.sharingIdentity()
            let ownerPublicKey: DriveSharingPublicKey
            if mount.ownerDID == account.id {
                ownerPublicKey = identity.publicKey
            } else if let fetched = try await service.fetchSharingKey(for: mount.ownerDID) {
                ownerPublicKey = fetched
                memberKeys[mount.ownerDID] = fetched
            } else {
                throw DriveError.notConfigured
            }
            let listed = try await host.listRecords(in: space, repo: mount.ownerDID, kind: .folderKey)
            var records: [Int: DriveFolderKeyRecord] = [:]
            for entry in listed {
                guard let raw = entry.record else { continue }
                let (parsed, _) = try DriveFolderKeyRecord.fromRecord(raw, key: entry.key)
                records[parsed.keyVersion] = parsed
            }
            let chain = try DriveFolderKeyRecord.unwrapKeyChain(
                records: records,
                for: account.id,
                identity: identity,
                ownerPublicKey: ownerPublicKey,
                spaceURI: space.uriString()
            )
            loadedKeysByVersion = chain.keysByVersion
            loadedMemberList = chain.latestMemberList
            activeKeyVersion = chain.latestVersion
            loadedOwnerIdentity = identity
            members = chain.latestMemberList.members
        } catch is CancellationError {
            return
        } catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func addCollaborator(mount: DriveSharedMount) async {
        guard let account = model.account,
              let v3 = model.remoteStorage as? DriveV3Storage,
              mount.role == .admin,
              mount.ownerDID == account.id,
              let currentMemberList = loadedMemberList,
              let currentVersion = activeKeyVersion,
              let currentFolderKey = loadedKeysByVersion[currentVersion]
        else {
            error = "Refresh membership while unlocked as the folder owner before adding a collaborator."
            return
        }

        let raw = AccountStore.normalizeHandle(inviteInput)
        guard !raw.isEmpty else { return }

        busyMessage = "Adding collaborator…"
        error = nil
        statusNotice = nil
        pendingInviteKeyChange = nil
        defer { busyMessage = nil }

        do {
            let targetDID: String
            if raw.hasPrefix("did:") {
                targetDID = raw
            } else {
                targetDID = try await account.client.resolveHandleToDID(handle: raw)
            }
            guard !currentMemberList.members.contains(where: { $0.did == targetDID }) else {
                error = "This account is already a member of “\(folder.name)”."
                return
            }

            let keys = try await v3.store.keys()
            let host = DriveSharedPetrelHost(account: account)
            let service = DriveSharedFolderService(host: host)
            guard let targetKey = try await service.fetchSharingKey(for: targetDID) else {
                throw DriveError.recipientSharingNotEnabled(did: raw)
            }
            memberKeys[targetDID] = targetKey

            var pinStore = try await v3.loadPinStore()
            let (verification, _) = try pinStore.evaluate(did: targetDID, observedKey: targetKey, keys: keys)
            if case .keyChanged = verification {
                pendingInviteKeyChange = PendingInviteKeyChange(
                    did: targetDID,
                    handle: raw,
                    role: inviteRole,
                    publicKey: targetKey
                )
                return
            }

            let space = try SpaceRef(uriString: mount.spaceURI)
            var workingPinStore = try await v3.loadPinStore()
            let result = try await service.addMember(
                did: targetDID,
                handle: raw,
                role: inviteRole,
                to: space,
                ownerDID: account.id,
                driveKeys: keys,
                currentKeyVersion: currentVersion,
                currentFolderKey: currentFolderKey,
                currentMemberList: currentMemberList,
                pinStore: &workingPinStore
            )
            if !result.newPins.isEmpty {
                try await v3.savePins(result.newPins, updating: workingPinStore)
            }
            loadedKeysByVersion[result.newKeyVersion] = result.folderKey
            activeKeyVersion = result.newKeyVersion
            loadedMemberList = result.updatedMemberList
            members = result.updatedMemberList.members
            inviteInput = ""
            try await persistMountUpdate(
                originalMount: mount,
                keyVersion: result.newKeyVersion,
                memberList: result.updatedMemberList
            )
            statusNotice = "Added @\(raw) as \(inviteRole.label) (key v\(result.newKeyVersion))."
        } catch is CancellationError {
            return
        } catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func confirmChangedKeyAndAdd(_ pending: PendingInviteKeyChange, mount: DriveSharedMount) async {
        guard let account = model.account,
              let v3 = model.remoteStorage as? DriveV3Storage,
              let currentMemberList = loadedMemberList,
              let currentVersion = activeKeyVersion,
              let currentFolderKey = loadedKeysByVersion[currentVersion]
        else { return }

        busyMessage = "Adding collaborator…"
        error = nil
        statusNotice = nil
        defer { busyMessage = nil }

        do {
            let keys = try await v3.store.keys()
            var workingPinStore = try await v3.loadPinStore()
            let confirmedPin = try workingPinStore.confirmChangedKey(
                for: pending.did,
                newKey: pending.publicKey,
                keys: keys
            )
            let space = try SpaceRef(uriString: mount.spaceURI)
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            let result = try await service.addMember(
                did: pending.did,
                handle: pending.handle,
                role: pending.role,
                to: space,
                ownerDID: account.id,
                driveKeys: keys,
                currentKeyVersion: currentVersion,
                currentFolderKey: currentFolderKey,
                currentMemberList: currentMemberList,
                pinStore: &workingPinStore
            )
            try await v3.savePins([confirmedPin] + result.newPins, updating: workingPinStore)
            loadedKeysByVersion[result.newKeyVersion] = result.folderKey
            activeKeyVersion = result.newKeyVersion
            loadedMemberList = result.updatedMemberList
            members = result.updatedMemberList.members
            pendingInviteKeyChange = nil
            inviteInput = ""
            try await persistMountUpdate(
                originalMount: mount,
                keyVersion: result.newKeyVersion,
                memberList: result.updatedMemberList
            )
            statusNotice = "Confirmed key change and added @\(pending.handle) as \(pending.role.label)."
        } catch is CancellationError {
            return
        } catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func changeRole(of member: DriveSharedMember, to newRole: DriveSharedRole, mount: DriveSharedMount) async {
        guard let account = model.account,
              mount.role == .admin,
              mount.ownerDID == account.id,
              let currentMemberList = loadedMemberList,
              let currentVersion = activeKeyVersion,
              let currentFolderKey = loadedKeysByVersion[currentVersion],
              let ownerIdentity = loadedOwnerIdentity
        else {
            error = "Refresh membership while unlocked as the folder owner before changing roles."
            return
        }

        busyMessage = newRole == .view ? "Demoting & rotating key…" : "Updating role…"
        error = nil
        statusNotice = nil
        defer { busyMessage = nil }

        do {
            let space = try SpaceRef(uriString: mount.spaceURI)
            let host = DriveSharedPetrelHost(account: account)
            let service = DriveSharedFolderService(host: host)

            var recipientKeys: [String: DriveSharingPublicKey] = [account.id: ownerIdentity.publicKey]
            for existing in currentMemberList.members where existing.did != account.id {
                if let cached = memberKeys[existing.did] {
                    recipientKeys[existing.did] = cached
                } else if let fetched = try await service.fetchSharingKey(for: existing.did) {
                    memberKeys[existing.did] = fetched
                    recipientKeys[existing.did] = fetched
                } else {
                    throw DriveError.recipientSharingNotEnabled(did: existing.handle ?? existing.did)
                }
            }

            var demotedLastHead: Int?
            var demotedItems: [DriveV3Item] = []
            var demotedContents: [UUID: [DriveV3Content]] = [:]
            var ownerBlobCIDs: Set<String> = []

            if member.role == .edit && newRole == .view {
                let collected = try await collectEditorArtifacts(
                    editorDID: member.did,
                    in: space,
                    host: host,
                    ownerDID: account.id
                )
                demotedLastHead = collected.lastHead
                demotedItems = collected.items
                demotedContents = collected.contents
                ownerBlobCIDs = collected.ownerBlobCIDs
            }

            let result = try await service.changeMemberRole(
                did: member.did,
                to: newRole,
                in: space,
                ownerDID: account.id,
                ownerIdentity: ownerIdentity,
                currentKeyVersion: currentVersion,
                currentFolderKey: currentFolderKey,
                currentMemberList: currentMemberList,
                recipientKeys: recipientKeys,
                demotedEditorLastHead: demotedLastHead,
                demotedEditorItems: demotedItems,
                demotedEditorContents: demotedContents,
                ownerExistingBlobCIDs: ownerBlobCIDs,
                mode: removalMode
            )

            loadedKeysByVersion[result.newKeyVersion] = result.newFolderKey
            activeKeyVersion = result.newKeyVersion
            loadedMemberList = result.updatedMemberList
            members = result.updatedMemberList.members
            try await persistMountUpdate(
                originalMount: mount,
                keyVersion: result.newKeyVersion,
                memberList: result.updatedMemberList
            )

            let label = member.handle.map { "@\($0)" } ?? member.did
            if member.role == .edit && newRole == .view {
                statusNotice = "Changed \(label) to Viewer and rotated folder key to v\(result.newKeyVersion)."
            } else {
                statusNotice = "Changed \(label) to \(newRole.label) (key v\(result.newKeyVersion))."
            }
        } catch is CancellationError {
            return
        } catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    private func collectEditorArtifacts(
        editorDID: String,
        in space: SpaceRef,
        host: DriveSharedPetrelHost,
        ownerDID: String
    ) async throws -> (lastHead: Int?, items: [DriveV3Item], contents: [UUID: [DriveV3Content]], ownerBlobCIDs: Set<String>) {
        let orderedKeys = try loadedKeysByVersion
            .sorted { $0.key > $1.key }
            .map { try DriveV3Keys(drive: $0.value, space: space.uriString()) }

        var lastHead: Int?
        var items: [DriveV3Item] = []
        var contents: [UUID: [DriveV3Content]] = [:]
        var ownerBlobCIDs: Set<String> = []

        let headRecords = try await host.listRecords(in: space, repo: editorDID, kind: .head)
        for listed in headRecords {
            guard let raw = listed.record else { continue }
            for keySet in orderedKeys {
                if let head = try? DriveV3Codec.head(raw, key: listed.key, keySet) {
                    lastHead = max(lastHead ?? 0, head.sequence)
                    break
                }
            }
        }

        let itemRecords = try await host.listRecords(in: space, repo: editorDID, kind: .item)
        for listed in itemRecords {
            guard let raw = listed.record else { continue }
            for keySet in orderedKeys {
                if let (entry, _) = try? DriveV3Codec.entry(raw, key: listed.key, keySet),
                   case .item(let item) = entry {
                    items.append(item)
                    break
                }
            }
        }

        let memberContentRecords = try await host.listRecords(in: space, repo: editorDID, kind: .content)
        let memberContentByKey = Dictionary(
            memberContentRecords.compactMap { entry in
                entry.record.map { (entry.key, $0) }
            },
            uniquingKeysWith: { _, latest in latest }
        )
        for item in items {
            for version in item.versions {
                var opened: [DriveV3Content] = []
                for ref in version.content {
                    guard let raw = memberContentByKey[ref.key] else { continue }
                    for keySet in orderedKeys {
                        if let content = try? DriveV3Codec.content(raw, ref: ref, keySet) {
                            opened.append(content)
                            break
                        }
                    }
                }
                if !opened.isEmpty {
                    contents[version.id] = opened
                }
            }
        }

        if removalMode == .copyBeforeRemoval {
            let ownerContentRecords = try await host.listRecords(in: space, repo: ownerDID, kind: .content)
            for listed in ownerContentRecords {
                guard let raw = listed.record,
                      case .object(let fields) = try? raw.toData(),
                      case .array(let blobs) = fields["blobs"] else { continue }
                for blob in blobs {
                    if case .object(let dict) = blob {
                        if case .link(let refLink) = dict["ref"] {
                            ownerBlobCIDs.insert(refLink.cid.string)
                        } else if case .object(let refObj) = dict["ref"],
                                  let cid = refObj["$link"]?.stringValue {
                            ownerBlobCIDs.insert(cid)
                        }
                    }
                }
            }
        }

        return (lastHead, items, contents, ownerBlobCIDs)
    }

    @MainActor
    private func removeMember(_ member: DriveSharedMember, mount: DriveSharedMount) async {
        guard let account = model.account,
              mount.role == .admin,
              mount.ownerDID == account.id,
              let currentMemberList = loadedMemberList,
              let currentVersion = activeKeyVersion,
              let currentFolderKey = loadedKeysByVersion[currentVersion],
              let ownerIdentity = loadedOwnerIdentity
        else {
            error = "Refresh membership while unlocked as the folder owner before removing a collaborator."
            return
        }

        busyMessage = "Rotating key…"
        error = nil
        statusNotice = nil
        defer { busyMessage = nil }

        do {
            let space = try SpaceRef(uriString: mount.spaceURI)
            let host = DriveSharedPetrelHost(account: account)
            let service = DriveSharedFolderService(host: host)

            var recipientKeys: [String: DriveSharingPublicKey] = [account.id: ownerIdentity.publicKey]
            for remaining in currentMemberList.members where remaining.did != member.did && remaining.did != account.id {
                if let cached = memberKeys[remaining.did] {
                    recipientKeys[remaining.did] = cached
                } else if let pubKey = try await service.fetchSharingKey(for: remaining.did) {
                    memberKeys[remaining.did] = pubKey
                    recipientKeys[remaining.did] = pubKey
                } else {
                    throw DriveError.recipientSharingNotEnabled(did: remaining.handle ?? remaining.did)
                }
            }

            var removedLastHead: Int?
            var removedItems: [DriveV3Item] = []
            var removedContents: [UUID: [DriveV3Content]] = [:]
            var ownerBlobCIDs: Set<String> = []

            if member.role.canWrite {
                let collected = try await collectEditorArtifacts(
                    editorDID: member.did,
                    in: space,
                    host: host,
                    ownerDID: account.id
                )
                removedLastHead = collected.lastHead
                removedItems = collected.items
                removedContents = collected.contents
                ownerBlobCIDs = collected.ownerBlobCIDs
            }

            let result = try await service.removeMember(
                did: member.did,
                from: space,
                ownerDID: account.id,
                ownerIdentity: ownerIdentity,
                currentKeyVersion: currentVersion,
                currentFolderKey: currentFolderKey,
                currentMemberList: currentMemberList,
                recipientKeys: recipientKeys,
                removedEditorLastHead: removedLastHead,
                removedEditorItems: removedItems,
                removedEditorContents: removedContents,
                ownerExistingBlobCIDs: ownerBlobCIDs,
                mode: removalMode
            )

            loadedKeysByVersion[result.newKeyVersion] = result.newFolderKey
            activeKeyVersion = result.newKeyVersion
            let opened = try result.newFolderKeyRecord.openWithFolderKey(result.newFolderKey, spaceURI: space.uriString())
            loadedMemberList = opened.memberList
            members = opened.memberList.members

            try await persistMountUpdate(
                originalMount: mount,
                keyVersion: result.newKeyVersion,
                memberList: opened.memberList
            )

            let label = member.handle ?? member.did
            if !result.atRiskItemNames.isEmpty {
                statusNotice = "Removed \(label) and rotated to key v\(result.newKeyVersion). Files still needing copies: \(result.atRiskItemNames.joined(separator: ", "))."
            } else if !result.copiedBlobCIDs.isEmpty {
                statusNotice = "Copied \(result.copiedBlobCIDs.count) unique blob\(result.copiedBlobCIDs.count == 1 ? "" : "s"), removed \(label), and rotated to key v\(result.newKeyVersion)."
            } else {
                statusNotice = "Removed \(label) and rotated folder key to v\(result.newKeyVersion)."
            }
        } catch is CancellationError {
            return
        } catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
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

    @Environment(\.dismiss) private var dismiss
    @State private var copiedSafetyNumber = false
    @State private var copyResetToken = 0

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
            HStack(spacing: 12) {
                LabyrinthVaultEmblem(
                    systemImage: "checkmark.shield.fill",
                    accent: .indigo,
                    size: 42
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text("Verify Safety Number")
                        .font(.title2.bold())
                    Text(remoteHandle ?? remoteDID)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }

            Text("Compare these 60 digits with \(remoteHandle ?? remoteDID) over a separate channel (such as in person or a phone call). If every digit matches, neither hosting server substituted a sharing key.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                ForEach(Array(safetyNumber.groups.enumerated()), id: \.offset) { _, group in
                    Text(group)
                        .font(.system(.title3, design: .monospaced).weight(.medium))
                        .monospacedDigit()
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity)
                        .background(DriveTheme.inputSurface.opacity(0.9), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                        )
                }
            }
            .padding(10)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
            )
            .textSelection(.enabled)

            Divider()

            HStack(spacing: 8) {
                Button(
                    copiedSafetyNumber ? "Copied" : "Copy Safety Number",
                    systemImage: copiedSafetyNumber ? "checkmark" : "doc.on.doc"
                ) {
                    guard PasteboardHelper.copyString(safetyNumber.formatted) else { return }
                    copiedSafetyNumber = true
                    copyResetToken += 1
                }
                .foregroundStyle(copiedSafetyNumber ? DriveTheme.encryptedGreen : .primary)
                .task(id: copyResetToken) {
                    guard copyResetToken > 0 else { return }
                    try? await Task.sleep(for: .seconds(1.8))
                    if !Task.isCancelled {
                        copiedSafetyNumber = false
                    }
                }

                Spacer()

                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Mark as Verified") {
                    onConfirmVerified()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 490)
        .background(DriveTheme.workspaceCanvas)
    }
}
