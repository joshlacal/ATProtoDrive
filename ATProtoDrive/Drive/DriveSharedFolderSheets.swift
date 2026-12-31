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
    @State private var createdSpace: SpaceRef?
    @State private var copiedAddress = false
    @State private var copyResetToken = 0
    @State private var copiedLink = false
    @State private var copyLinkResetToken = 0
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

                HStack(spacing: 8) {
                    if let createdSpace {
                        Button(
                            copiedLink ? "Copied Link" : "Copy Share Link",
                            systemImage: copiedLink ? "checkmark" : "link"
                        ) {
                            let link = DriveShareLink.url(for: createdSpace)?.absoluteString ?? createdAddress
                            copyLink(link)
                        }
                        .foregroundStyle(copiedLink ? DriveTheme.encryptedGreen : .primary)
                        .task(id: copyLinkResetToken) {
                            guard copyLinkResetToken > 0 else { return }
                            try? await Task.sleep(for: .seconds(1.8))
                            if !Task.isCancelled {
                                copiedLink = false
                            }
                        }
                    }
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

    private func copyLink(_ link: String) {
        guard PasteboardHelper.copyString(link) else { return }
        copiedLink = true
        copyLinkResetToken += 1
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
            if let persistedPins = try? await v3.loadPinStore() {
                pinStore = persistedPins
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
        busyMessage = "Preparing existing encrypted files…"
        error = nil
        defer { busyMessage = nil }
        do {
            let keys = try await v3.store.keys()
            var workingPinStore = pinStore
            var confirmedPinRecords: [DriveV3Sealed] = []
            for recipient in recipients where recipient.keyChangedWarning && recipient.confirmedKeyChange {
                let sealed = try workingPinStore.confirmChangedKey(
                    for: recipient.did,
                    newKey: recipient.publicKey,
                    keys: keys
                )
                confirmedPinRecords.append(sealed)
            }
            pinStore = workingPinStore

            let existingContents = try await v3.contentRecordsForFolder(folder.id)

            busyMessage = "Creating encrypted shared folder…"
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            let result = try await service.createSharedFolder(
                ownerDID: account.id,
                ownerHandle: account.handle,
                driveKeys: keys,
                recipients: recipients.map { ($0.did, $0.handle, $0.role) },
                pinStore: &workingPinStore,
                existingContentsToMove: existingContents
            )
            pinStore = workingPinStore

            busyMessage = "Saving shared folder mount…"
            let pinsToPersist = confirmedPinRecords + result.sealedPinRecords
            if !pinsToPersist.isEmpty {
                try await v3.persistPinRecords(pinsToPersist)
            }

            let before = try await v3.load()
            var draft = before
            try draft.markShared(folder.id, mount: result.mount)
            _ = try await v3.save(draft, replacing: before)
            await model.load(synchronize: true)

            createdSpace = result.space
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
    private struct PendingAddKeyChange: Identifiable {
        let id = UUID()
        let did: String
        let handle: String
        let role: DriveSharedRole
        let publicKey: DriveSharingPublicKey
    }

    private struct PendingDecodeWarningRemoval: Identifiable {
        let id = UUID()
        let member: DriveSharedMember
        let mount: DriveSharedMount
        let scan: DriveMemberRemovalRecordScan
    }

    @Bindable var model: DriveBrowser
    let folder: DriveItem

    @State private var currentMount: DriveSharedMount?
    @State private var members: [DriveSharedMember] = []
    @State private var hasLoadedRoster = false
    @State private var loadedMemberList: DriveSharedMemberList?
    @State private var loadedKeysByVersion: [Int: Data] = [:]
    @State private var activeKeyVersion: Int?
    @State private var loadedOwnerIdentity: DriveSharingIdentity?
    @State private var pinStore = DrivePinStore()
    @State private var newMemberInput = ""
    @State private var newMemberRole: DriveSharedRole = .edit
    @State private var pendingAddKeyChange: PendingAddKeyChange?
    @State private var safetyNumberTarget: PendingAddKeyChange?
    @State private var removalMode: DriveMemberRemovalMode = .copyBeforeRemoval
    @State private var pendingRemoval: DriveSharedMember?
    @State private var pendingWarningRemoval: PendingDecodeWarningRemoval?
    @State private var isLoadingMembers = false
    @State private var isUpdatingMembership = false
    @State private var removalStage: DriveMemberRemovalStage?
    @State private var removalTask: Task<Void, Never>?
    @State private var copiedAddress = false
    @State private var copyResetToken = 0
    @State private var copiedLink = false
    @State private var copyLinkResetToken = 0
    @State private var statusNotice: String?
    @State private var error: String?

    private var effectiveMount: DriveSharedMount? {
        currentMount ?? folder.sharedMount
    }

    private var isRemovalActive: Bool {
        removalStage != nil
    }

    private var isBusy: Bool {
        isUpdatingMembership || isRemovalActive
    }

    private var isNonCancellableBusy: Bool {
        isUpdatingMembership || removalStage == .finalizing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Manage Shared Folder")
                        .font(.title2.bold())
                    Text(folder.name)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "folder.badge.person.crop")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(DriveTheme.folderCyanGradient)
            }

            if let mount = effectiveMount {
                let displayKeyVersion = activeKeyVersion ?? mount.latestKeyVersion
                let displayMemberCount = hasLoadedRoster ? members.count : mount.memberCount

                // Quiet Summary Strip
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Label(
                            mount.isEncrypted ? "Labyrinth E2EE · Key v\(displayKeyVersion)" : "Server-readable",
                            systemImage: mount.isEncrypted ? "lock.shield.fill" : "exclamationmark.triangle.fill"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(mount.isEncrypted ? DriveTheme.encryptedGreen : DriveTheme.conflictAmber)

                        Text("•")
                            .foregroundStyle(.tertiary)

                        Text(mount.role.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Spacer()

                        Text("\(displayMemberCount) \(displayMemberCount == 1 ? "member" : "members")")
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    Text(mount.spaceURI)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(11)
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )

                // Inline Collaborator Bar (Owner only)
                if mount.role == .admin {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            TextField("Collaborator handle or DID", text: $newMemberInput)
                                .textFieldStyle(.roundedBorder)
                                .disabled(isBusy)
                                .onSubmit { Task { await addCollaborator(mount: mount) } }

                            Picker("Role", selection: $newMemberRole) {
                                Text("Editor").tag(DriveSharedRole.edit)
                                Text("Viewer").tag(DriveSharedRole.view)
                            }
                            .labelsHidden()
                            .frame(width: 96)
                            .disabled(isBusy)

                            Button("Add") {
                                Task { await addCollaborator(mount: mount) }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isBusy || newMemberInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        if let pending = pendingAddKeyChange {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(DriveTheme.conflictAmber)
                                Text("Sharing key changed for \(pending.handle). Verify before adding.")
                                    .font(.caption)
                                    .foregroundStyle(DriveTheme.conflictAmber)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                Button("Safety Number…") {
                                    safetyNumberTarget = pending
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                                Button("Confirm & Add") {
                                    Task { await confirmChangedKeyAndAdd(pending, mount: mount) }
                                }
                                .controlSize(.small)
                                .disabled(isBusy)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(DriveTheme.conflictAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
                        }
                    }
                }

                // Member Roster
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
                    .frame(height: min(CGFloat(members.count) * 58 + 8, 220))
                    .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                    )
                }

                if mount.role == .admin {
                    HStack(spacing: 8) {
                        Text("When removing an editor:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("When removing an editor", selection: $removalMode) {
                            Text("Copy unique files first (Recommended)").tag(DriveMemberRemovalMode.copyBeforeRemoval)
                            Text("Remove now (copy afterward if available)").tag(DriveMemberRemovalMode.removeNow)
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .disabled(isBusy)
                        Spacer(minLength: 0)
                    }
                }

                // Active Cancellable Progress Strip
                if let stage = removalStage {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(stage.label)
                                .font(.callout)
                                .monospacedDigit()
                            if case .copyingBlobs(let completed, let total) = stage, total > 0 {
                                ProgressView(value: Double(completed), total: Double(total))
                                    .progressViewStyle(.linear)
                            } else {
                                ProgressView()
                                    .progressViewStyle(.linear)
                            }
                        }
                        Button("Cancel") {
                            cancelRemoval()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!stage.isCancellable)
                    }
                    .padding(11)
                    .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                    )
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

                // Sheet Footer
                HStack(spacing: 8) {
                    Button(
                        copiedLink ? "Copied Link" : "Copy Share Link",
                        systemImage: copiedLink ? "checkmark" : "link"
                    ) {
                        let link = (try? SpaceRef(uriString: mount.spaceURI))
                            .flatMap { DriveShareLink.url(for: $0)?.absoluteString }
                            ?? mount.spaceURI
                        guard PasteboardHelper.copyString(link) else { return }
                        copiedLink = true
                        copyLinkResetToken += 1
                    }
                    .foregroundStyle(copiedLink ? DriveTheme.encryptedGreen : .primary)
                    .task(id: copyLinkResetToken) {
                        guard copyLinkResetToken > 0 else { return }
                        try? await Task.sleep(for: .seconds(1.8))
                        if !Task.isCancelled {
                            copiedLink = false
                        }
                    }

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
                    .disabled(isBusy || isLoadingMembers)

                    if isUpdatingMembership {
                        ProgressView().controlSize(.small)
                    }

                    Spacer()

                    Button("Done") { model.dialog = nil }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(isNonCancellableBusy)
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
        .frame(width: 600)
        .background(DriveTheme.workspaceCanvas)
        .interactiveDismissDisabled(isNonCancellableBusy)
        .onDisappear {
            if removalStage?.isCancellable == true {
                removalTask?.cancel()
            }
        }
        .task {
            currentMount = folder.sharedMount
            if let mount = effectiveMount {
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
                    safetyNumberTarget = nil
                    if let mount = effectiveMount {
                        Task { await confirmChangedKeyAndAdd(target, mount: mount) }
                    }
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
                if let mount = effectiveMount {
                    startRemoval(member, mount: mount, confirmedScan: nil)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { member in
            Text("ATProtoDrive will \(removalMode == .copyBeforeRemoval ? "copy unique blobs from \(member.handle ?? member.did) to your account first, " : "")rotate the folder key, sign the updated member list, and revoke their Space permissions.")
        }
        .alert(
            "Undecodable records found",
            isPresented: Binding(get: { pendingWarningRemoval != nil }, set: { if !$0 { pendingWarningRemoval = nil } }),
            presenting: pendingWarningRemoval
        ) { warningState in
            Button("Remove Anyway", role: .destructive) {
                pendingWarningRemoval = nil
                startRemoval(warningState.member, mount: warningState.mount, confirmedScan: warningState.scan)
            }
            Button("Cancel", role: .cancel) {
                pendingWarningRemoval = nil
            }
        } message: { warningState in
            let count = warningState.scan.warnings.count
            let sample = warningState.scan.warnings.prefix(3).map { "\($0.key): \($0.detail)" }.joined(separator: "\n")
            Text("\(count) record\(count == 1 ? "" : "s") could not be decoded before removing \(warningState.member.handle ?? warningState.member.did). Proceeding may leave unreadable files uncopied.\n\n\(sample)")
        }
    }

    private func memberInitial(for member: DriveSharedMember) -> String {
        let source = (member.handle ?? member.did).trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        return String(source.prefix(1)).uppercased()
    }

    private func displayHandle(for member: DriveSharedMember) -> String {
        guard let handle = member.handle, !handle.isEmpty else { return member.did }
        return handle.hasPrefix("@") ? handle : "@\(handle)"
    }

    @ViewBuilder
    private func memberRow(_ member: DriveSharedMember, mount: DriveSharedMount) -> some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(DriveTheme.inputSurface)
                    .overlay(Circle().strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))
                Text(memberInitial(for: member))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
            }
            .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(displayHandle(for: member))
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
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
                Text("Owner (Admin)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if mount.role == .admin {
                let roleBinding = Binding<DriveSharedRole>(
                    get: { member.role },
                    set: { newRole in
                        guard newRole != member.role else { return }
                        Task { await changeRole(of: member, to: newRole, mount: mount) }
                    }
                )
                Picker("Role", selection: roleBinding) {
                    Text("Editor").tag(DriveSharedRole.edit)
                    Text("Viewer").tag(DriveSharedRole.view)
                }
                .labelsHidden()
                .frame(width: 92)
                .controlSize(.small)
                .disabled(isBusy)

                Button("Remove…", role: .destructive) {
                    pendingRemoval = member
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)
            } else {
                DriveSharedRoleBadge(role: member.role)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func cancelRemoval() {
        guard removalStage?.isCancellable == true else { return }
        removalTask?.cancel()
    }

    @MainActor
    private func persistCatalogMount(_ updatedMount: DriveSharedMount) async throws {
        guard let v3 = model.remoteStorage as? DriveV3Storage else { return }
        currentMount = updatedMount
        let before = try await v3.load()
        var draft = before
        if draft.items[folder.id]?.isSharedFolder == true {
            try draft.updateSharedMount(folder.id, mount: updatedMount)
        } else if draft.items[folder.id]?.isFolder == true {
            try draft.markShared(folder.id, mount: updatedMount)
        }
        _ = try await v3.save(draft, replacing: before)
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
            if let persistedPins = try? await v3.loadPinStore() {
                pinStore = persistedPins
            }
            let ownerPublicKey: DriveSharingPublicKey
            if mount.ownerDID == account.id {
                ownerPublicKey = identity.publicKey
            } else if let fetched = try await service.fetchSharingKey(for: mount.ownerDID) {
                ownerPublicKey = fetched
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
            hasLoadedRoster = true
            let resolvedRole = chain.latestMemberList.role(for: account.id) ?? mount.role
            currentMount = DriveSharedMount(
                spaceURI: mount.spaceURI,
                ownerDID: mount.ownerDID,
                latestKeyVersion: chain.latestVersion,
                role: resolvedRole,
                memberCount: chain.latestMemberList.members.count,
                isEncrypted: mount.isEncrypted
            )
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

        let raw = AccountStore.normalizeHandle(newMemberInput)
        guard !raw.isEmpty else { return }

        isUpdatingMembership = true
        error = nil
        statusNotice = nil
        pendingAddKeyChange = nil
        defer { isUpdatingMembership = false }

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
            guard !currentMemberList.members.contains(where: { $0.did == did }) else {
                error = "This account is already a member of this shared folder."
                return
            }

            let keys = try await v3.store.keys()
            let space = try SpaceRef(uriString: mount.spaceURI)
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            guard let pubKey = try await service.fetchSharingKey(for: did) else {
                throw DriveError.recipientSharingNotEnabled(did: raw)
            }

            var probePins = pinStore
            let (verification, _) = try probePins.evaluate(did: did, observedKey: pubKey, keys: keys)
            if case .keyChanged = verification {
                pendingAddKeyChange = PendingAddKeyChange(
                    did: did,
                    handle: raw,
                    role: newMemberRole,
                    publicKey: pubKey
                )
                return
            }

            var workingPins = pinStore
            let result = try await service.addMembers(
                [(did: did, handle: raw, role: newMemberRole)],
                to: space,
                ownerDID: account.id,
                driveKeys: keys,
                currentKeyVersion: currentVersion,
                currentFolderKey: currentFolderKey,
                currentMemberList: currentMemberList,
                pinStore: &workingPins
            )
            pinStore = workingPins
            if !result.sealedPinRecords.isEmpty {
                try await v3.persistPinRecords(result.sealedPinRecords)
            }

            loadedKeysByVersion[result.keyVersion] = result.folderKey
            activeKeyVersion = result.keyVersion
            loadedMemberList = result.memberList
            members = result.memberList.members
            hasLoadedRoster = true
            newMemberInput = ""

            try await persistCatalogMount(result.mount)
            statusNotice = "Added \(raw) as \(newMemberRole == .edit ? "Editor" : "Viewer") (key v\(result.keyVersion))."
        } catch is CancellationError {
            return
        } catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func confirmChangedKeyAndAdd(_ pending: PendingAddKeyChange, mount: DriveSharedMount) async {
        guard let account = model.account,
              let v3 = model.remoteStorage as? DriveV3Storage,
              let currentMemberList = loadedMemberList,
              let currentVersion = activeKeyVersion,
              let currentFolderKey = loadedKeysByVersion[currentVersion]
        else {
            return
        }

        isUpdatingMembership = true
        error = nil
        statusNotice = nil
        defer { isUpdatingMembership = false }

        do {
            let keys = try await v3.store.keys()
            var workingPins = pinStore
            let confirmedPin = try workingPins.confirmChangedKey(
                for: pending.did,
                newKey: pending.publicKey,
                keys: keys,
                verified: true
            )
            let space = try SpaceRef(uriString: mount.spaceURI)
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            let result = try await service.addMembers(
                [(did: pending.did, handle: pending.handle, role: pending.role)],
                to: space,
                ownerDID: account.id,
                driveKeys: keys,
                currentKeyVersion: currentVersion,
                currentFolderKey: currentFolderKey,
                currentMemberList: currentMemberList,
                pinStore: &workingPins
            )
            pinStore = workingPins
            try await v3.persistPinRecords([confirmedPin] + result.sealedPinRecords)

            loadedKeysByVersion[result.keyVersion] = result.folderKey
            activeKeyVersion = result.keyVersion
            loadedMemberList = result.memberList
            members = result.memberList.members
            hasLoadedRoster = true
            pendingAddKeyChange = nil
            newMemberInput = ""

            try await persistCatalogMount(result.mount)
            statusNotice = "Confirmed new key and added \(pending.handle) (key v\(result.keyVersion))."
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
              let v3 = model.remoteStorage as? DriveV3Storage,
              mount.role == .admin,
              mount.ownerDID == account.id,
              let currentMemberList = loadedMemberList,
              let currentVersion = activeKeyVersion,
              let currentFolderKey = loadedKeysByVersion[currentVersion]
        else {
            error = "Refresh membership while unlocked as the folder owner before changing roles."
            return
        }

        isUpdatingMembership = true
        error = nil
        statusNotice = nil
        defer { isUpdatingMembership = false }

        do {
            let keys = try await v3.store.keys()
            let space = try SpaceRef(uriString: mount.spaceURI)
            let host = DriveSharedPetrelHost(account: account)
            let service = DriveSharedFolderService(host: host)

            var demotedLastHead: Int?
            if member.role.canWrite && !newRole.canWrite {
                let orderedKeys = try loadedKeysByVersion
                    .sorted { $0.key > $1.key }
                    .map { try DriveV3Keys(drive: $0.value, space: space.uriString()) }
                let scan = try await service.scanRecordsForRemoval(
                    member: member,
                    in: space,
                    ownerDID: account.id,
                    orderedKeys: orderedKeys,
                    includeOwnerBlobs: false
                )
                demotedLastHead = scan.removedLastHead
            }

            let result = try await service.updateMemberRole(
                did: member.did,
                to: newRole,
                in: space,
                ownerDID: account.id,
                driveKeys: keys,
                currentKeyVersion: currentVersion,
                currentFolderKey: currentFolderKey,
                currentMemberList: currentMemberList,
                demotedEditorLastHead: demotedLastHead
            )

            loadedKeysByVersion[result.keyVersion] = result.folderKey
            activeKeyVersion = result.keyVersion
            loadedMemberList = result.memberList
            members = result.memberList.members
            hasLoadedRoster = true

            try await persistCatalogMount(result.mount)
            let label = member.handle ?? member.did
            statusNotice = "Updated \(label) to \(newRole == .edit ? "Editor" : "Viewer") (key v\(result.keyVersion))."
        } catch is CancellationError {
            return
        } catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func startRemoval(
        _ member: DriveSharedMember,
        mount: DriveSharedMount,
        confirmedScan: DriveMemberRemovalRecordScan?
    ) {
        removalTask?.cancel()
        removalTask = Task { @MainActor in
            await removeMember(member, mount: mount, confirmedScan: confirmedScan)
            removalTask = nil
        }
    }

    @MainActor
    private func removeMember(
        _ member: DriveSharedMember,
        mount: DriveSharedMount,
        confirmedScan: DriveMemberRemovalRecordScan?
    ) async {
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

        removalStage = .fetchingKeys
        error = nil
        statusNotice = nil
        defer { removalStage = nil }

        do {
            let space = try SpaceRef(uriString: mount.spaceURI)
            let host = DriveSharedPetrelHost(account: account)
            let service = DriveSharedFolderService(host: host)

            var recipientKeys: [String: DriveSharingPublicKey] = [account.id: ownerIdentity.publicKey]
            for remaining in currentMemberList.members where remaining.did != member.did && remaining.did != account.id {
                try Task.checkCancellation()
                guard let pubKey = try await service.fetchSharingKey(for: remaining.did) else {
                    throw DriveError.recipientSharingNotEnabled(did: remaining.handle ?? remaining.did)
                }
                recipientKeys[remaining.did] = pubKey
            }

            let scan: DriveMemberRemovalRecordScan
            if let confirmedScan {
                scan = confirmedScan
            } else {
                try Task.checkCancellation()
                removalStage = .inspectingRecords
                let orderedKeys = try loadedKeysByVersion
                    .sorted { $0.key > $1.key }
                    .map { try DriveV3Keys(drive: $0.value, space: space.uriString()) }
                let scanned = try await service.scanRecordsForRemoval(
                    member: member,
                    in: space,
                    ownerDID: account.id,
                    orderedKeys: orderedKeys,
                    includeOwnerBlobs: removalMode == .copyBeforeRemoval
                )
                if !scanned.warnings.isEmpty {
                    pendingWarningRemoval = PendingDecodeWarningRemoval(
                        member: member,
                        mount: mount,
                        scan: scanned
                    )
                    return
                }
                scan = scanned
            }

            try Task.checkCancellation()
            let result = try await service.removeMember(
                did: member.did,
                from: space,
                ownerDID: account.id,
                ownerIdentity: ownerIdentity,
                currentKeyVersion: currentVersion,
                currentFolderKey: currentFolderKey,
                currentMemberList: currentMemberList,
                recipientKeys: recipientKeys,
                removedEditorLastHead: scan.removedLastHead,
                removedEditorItems: scan.removedItems,
                removedEditorContents: scan.removedContents,
                ownerExistingBlobCIDs: scan.ownerBlobCIDs,
                mode: removalMode,
                onProgress: { stage in
                    Task { @MainActor in
                        removalStage = stage
                    }
                }
            )

            loadedKeysByVersion[result.newKeyVersion] = result.newFolderKey
            activeKeyVersion = result.newKeyVersion
            let opened = try result.newFolderKeyRecord.openWithFolderKey(result.newFolderKey, spaceURI: space.uriString())
            loadedMemberList = opened.memberList
            members = opened.memberList.members
            hasLoadedRoster = true

            let updatedMount = DriveSharedMount(
                spaceURI: mount.spaceURI,
                ownerDID: mount.ownerDID,
                latestKeyVersion: result.newKeyVersion,
                role: mount.role,
                memberCount: opened.memberList.members.count,
                isEncrypted: mount.isEncrypted
            )
            try await persistCatalogMount(updatedMount)

            let label = member.handle ?? member.did
            if !result.atRiskItemNames.isEmpty {
                statusNotice = "Removed \(label) and rotated to key v\(result.newKeyVersion). Files still needing copies: \(result.atRiskItemNames.joined(separator: ", "))."
            } else if !result.copiedBlobCIDs.isEmpty {
                statusNotice = "Copied \(result.copiedBlobCIDs.count) unique blob\(result.copiedBlobCIDs.count == 1 ? "" : "s"), removed \(label), and rotated to key v\(result.newKeyVersion)."
            } else {
                statusNotice = "Removed \(label) and rotated folder key to v\(result.newKeyVersion)."
            }
        } catch is CancellationError {
            statusNotice = "Member removal cancelled before committing changes."
        } catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }
}

// MARK: - Mount Shared Folder Sheet (Recipient Flow)

/// Inspects a `blue.catbird.drive.folder` Space URI or share link, verifies the owner's sharing key,
/// unwraps the signed `DriveFolderKeyRecord` chain, and mounts the folder into My Drive and Finder.
struct DriveMountSharedFolderSheet: View {
    let account: AccountStore.Account
    let space: SpaceRef
    let library: DriveLibrary
    let onMounted: @MainActor (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var v3Storage: DriveV3Storage?
    @State private var pinStore = DrivePinStore()
    @State private var localIdentity: DriveSharingIdentity?
    @State private var needsSharingIdentity = false
    @State private var acknowledgedPublicRecord = false
    @State private var preview: DriveSharedFolderMountPreview?
    @State private var ownerHandle: String?
    @State private var folderName = ""
    @State private var confirmedOwnerKeyChange = false
    @State private var showingSafetyNumber = false
    @State private var busyMessage: String?
    @State private var error: String?

    private var canMount: Bool {
        busyMessage == nil
            && preview != nil
            && !folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (preview?.keyChangedWarning != true || confirmedOwnerKeyChange)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "folder.badge.person.crop")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(DriveTheme.folderCyanGradient)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mount Encrypted Shared Folder")
                        .font(.title2.bold())
                    Text(space.uriString())
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }

            if needsSharingIdentity {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Enable your Labyrinth sharing identity before mounting encrypted shared folders. This publishes your public key record at `blue.catbird.drive.sharingKey/self`.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle(isOn: $acknowledgedPublicRecord) {
                        Text("I understand this publishes a public sharing key record on my account.")
                            .font(.callout.weight(.medium))
                    }
                    .toggleStyle(.checkbox)
                    .disabled(busyMessage != nil)
                }
                .padding(12)
                .background(DriveTheme.conflictAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.conflictAmber.opacity(0.35), lineWidth: 1)
                )
            } else if let preview {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Label("Labyrinth E2EE · Key v\(preview.latestKeyVersion)", systemImage: "lock.shield.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(DriveTheme.encryptedGreen)
                        Text("•")
                            .foregroundStyle(.tertiary)
                        DriveSharedRoleBadge(role: preview.role)
                        Spacer()
                        Text("\(preview.mount.memberCount) \(preview.mount.memberCount == 1 ? "member" : "members")")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 6) {
                        Text("Owner:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(ownerHandle.map { "@\($0)" } ?? preview.ownerDID)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(11)
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )

                VStack(alignment: .leading, spacing: 6) {
                    Text("Folder name in My Drive")
                        .font(.callout.weight(.medium))
                    TextField("Shared Folder", text: $folderName)
                        .textFieldStyle(.roundedBorder)
                        .disabled(busyMessage != nil)
                }

                if preview.keyChangedWarning {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(DriveTheme.conflictAmber)
                            Text("The folder owner's sharing key changed since you last verified them.")
                                .font(.callout)
                                .foregroundStyle(DriveTheme.conflictAmber)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack {
                            Toggle("Confirm owner's new sharing key", isOn: $confirmedOwnerKeyChange)
                                .toggleStyle(.checkbox)
                                .font(.callout)
                            Spacer()
                            Button("Safety Number…") {
                                showingSafetyNumber = true
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                    .padding(10)
                    .background(DriveTheme.conflictAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                }
            } else if let busyMessage {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(busyMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 24)
            }

            if let error {
                Text(error)
                    .foregroundStyle(DriveTheme.destructiveRed)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack {
                if let busyMessage, preview != nil || needsSharingIdentity {
                    ProgressView(busyMessage).controlSize(.small)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(busyMessage != nil)
                if needsSharingIdentity {
                    Button("Enable Sharing & Continue") {
                        Task { await enableSharingAndInspect() }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busyMessage != nil || !acknowledgedPublicRecord)
                } else {
                    Button("Mount in My Drive") {
                        Task { await mountFolder() }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canMount)
                }
            }
        }
        .padding(22)
        .frame(width: 520)
        .background(DriveTheme.workspaceCanvas)
        .interactiveDismissDisabled(busyMessage != nil)
        .task {
            await inspectSpace()
        }
        .sheet(isPresented: $showingSafetyNumber) {
            if let localIdentity, let preview {
                DriveSafetyNumberSheet(
                    localDID: account.id,
                    localKey: localIdentity.publicKey,
                    remoteDID: preview.ownerDID,
                    remoteHandle: ownerHandle,
                    remoteKey: preview.ownerPublicKey
                ) {
                    confirmedOwnerKeyChange = true
                    showingSafetyNumber = false
                }
            }
        }
    }

    @MainActor
    private func inspectSpace() async {
        busyMessage = "Verifying owner key and unwrapping folder key chain…"
        error = nil
        defer { busyMessage = nil }

        do {
            let drive = try await library.cloudDrive(for: account)
            guard let v3 = drive as? DriveV3Storage else {
                error = "Mounting encrypted shared folders requires a Labyrinth Storage v3 My Drive."
                return
            }
            v3Storage = v3
            let keys = try await v3.store.keys()
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            if try await service.fetchSharingKey(for: account.id) == nil {
                needsSharingIdentity = true
                return
            }
            localIdentity = try keys.sharingIdentity()

            var workingPins = (try? await v3.loadPinStore()) ?? DrivePinStore()
            let inspected = try await service.inspectFolderForMount(
                space: space,
                recipientDID: account.id,
                driveKeys: keys,
                pinStore: &workingPins
            )
            pinStore = workingPins
            preview = inspected
            folderName = inspected.suggestedName
            if let resolved = await DriveHandleResolver.shared.resolveHandle(for: inspected.ownerDID) {
                ownerHandle = resolved
            }
        } catch is CancellationError {
            return
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func enableSharingAndInspect() async {
        guard let v3 = v3Storage else { return }
        busyMessage = "Publishing sharing identity…"
        error = nil
        do {
            let keys = try await v3.store.keys()
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            localIdentity = try await service.enableSharing(for: account.id, driveKeys: keys)
            needsSharingIdentity = false
            busyMessage = nil
            await inspectSpace()
        } catch is CancellationError {
            busyMessage = nil
        } catch {
            busyMessage = nil
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func mountFolder() async {
        guard let v3 = v3Storage, let preview else { return }
        let trimmed = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        busyMessage = "Mounting shared folder in My Drive…"
        error = nil
        defer { busyMessage = nil }

        do {
            let keys = try await v3.store.keys()
            var pinsToPersist: [DriveV3Sealed] = []
            if preview.keyChangedWarning {
                var workingPins = pinStore
                let confirmed = try workingPins.confirmChangedKey(
                    for: preview.ownerDID,
                    newKey: preview.ownerPublicKey,
                    keys: keys,
                    verified: true
                )
                pinStore = workingPins
                pinsToPersist.append(confirmed)
            } else if let sealedPin = preview.sealedPinRecord {
                pinsToPersist.append(sealedPin)
            }
            if !pinsToPersist.isEmpty {
                try await v3.persistPinRecords(pinsToPersist)
            }

            let before = try await v3.load()
            var draft = before
            _ = try draft.mountSharedFolder(named: trimmed, mount: preview.mount)
            _ = try await v3.save(draft, replacing: before)
            onMounted(trimmed)
        } catch is CancellationError {
            return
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
