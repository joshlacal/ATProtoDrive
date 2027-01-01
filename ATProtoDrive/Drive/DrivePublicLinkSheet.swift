import AppKit
import SwiftUI

/// Native macOS modal sheet for creating, copying, and revoking a zero-knowledge
/// public-read Space share link with fragment key, optional password, and expiration.
struct DrivePublicLinkSheet: View {
    @Bindable var model: DriveBrowser
    @Environment(AccountStore.self) private var accounts
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var senderAccountID = ""
    @State private var requirePassword = false
    @State private var password = DrivePublicLinkCrypto.generatePassword()
    @State private var revealPassword = false
    @State private var expirationPreset: DrivePublicLinkExpiration.Preset = .days7
    @State private var customExpirationDate = Date().addingTimeInterval(14 * 24 * 60 * 60)

    @State private var isBusy = false
    @State private var busyStatus = ""
    @State private var uploadProgress: Double?
    @State private var createdRecord: DrivePublicLinkRecord?
    @State private var errorMessage: String?

    @State private var copiedLink = false
    @State private var copiedLinkToken = 0
    @State private var copiedPassword = false
    @State private var copiedPasswordToken = 0
    @State private var confirmingRevoke = false

    private var account: AccountStore.Account? {
        model.account ?? accounts.account(id: senderAccountID) ?? accounts.activeAccount ?? accounts.accounts.first
    }

    private var selectedItems: [DriveItem] {
        model.selection.compactMap { model.catalog.items[$0] }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var selectionSubtitle: String {
        let items = selectedItems
        let totalBytes = (try? model.catalog.projection(of: model.selection).byteCount) ?? 0
        let formattedSize = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        if items.count == 1, let single = items.first {
            return single.isFolder
                ? "\(single.name) · \(formattedSize)"
                : "\(single.name) · \(formattedSize)"
        }
        return "\(items.count) items · \(formattedSize)"
    }

    private var activeExpiration: DrivePublicLinkExpiration {
        switch expirationPreset {
        case .hours24: return .hours24
        case .days7: return .days7
        case .days30: return .days30
        case .never: return .never
        case .custom: return .custom(customExpirationDate)
        }
    }

    private var expirationSubtitle: String {
        if let createdRecord {
            if let expiresAt = createdRecord.expiresAt {
                return "Expires \(DrivePublicLinkExpiration.formatDate(expiresAt))"
            }
            return "Link does not expire"
        }
        return activeExpiration.subtitle()
    }

    private var canCreate: Bool {
        guard !isBusy, account != nil, !model.selection.isEmpty else { return false }
        if requirePassword && password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        if expirationPreset == .custom && customExpirationDate <= Date().addingTimeInterval(60) {
            return false
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            DriveHairline(.horizontal)
            linkSection
            DriveHairline(.horizontal)
            controlsSection
            if let errorMessage {
                DriveHairline(.horizontal)
                errorBanner(errorMessage)
            }
            DriveHairline(.horizontal)
            footerSection
        }
        .frame(width: 520)
        .background(DriveTheme.workspaceCanvas)
        .onAppear {
            if senderAccountID.isEmpty {
                senderAccountID = model.account?.id ?? accounts.activeAccount?.id ?? accounts.accounts.first?.id ?? ""
            }
        }
        .task(id: copiedLinkToken) {
            guard copiedLinkToken > 0 else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled {
                copiedLink = false
            }
        }
        .task(id: copiedPasswordToken) {
            guard copiedPasswordToken > 0 else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled {
                copiedPassword = false
            }
        }
        .alert("Revoke this share link?", isPresented: $confirmingRevoke) {
            Button("Revoke Link", role: .destructive) {
                Task { await revokeCreatedLink() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This immediately deletes the encrypted link Space from your server. Anyone with this link will lose access right away.")
        }
    }

    // MARK: - 1. Top Header

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .fill(Color.indigo.opacity(colorScheme == .dark ? 0.18 : 0.12))
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .strokeBorder(Color.indigo.opacity(0.28), lineWidth: 1)
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(DriveTheme.vaultIndigoGradient)
            }
            .frame(width: 36, height: 36)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("Share Link")
                    .font(.system(size: 17, weight: .semibold))
                Text(selectionSubtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            Button {
                model.dialog = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Close")
            .accessibilityLabel("Close")
            .disabled(isBusy)
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 16)
    }

    // MARK: - 2. Primary Link Block

    private var linkSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let record = createdRecord {
                HStack(spacing: 8) {
                    Text(record.shareURL)
                        .font(DriveTheme.Typography.monoCallout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        .background(
                            DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                                .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                        )

                    Button(copiedLink ? "Copied" : "Copy Link") {
                        guard PasteboardHelper.copyString(record.shareURL) else { return }
                        copiedLink = true
                        copiedLinkToken &+= 1
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .frame(minWidth: 96)
                }
            } else if isBusy {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(busyStatus.isEmpty ? "Encrypting and uploading snapshot…" : busyStatus)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if let uploadProgress {
                        ProgressView(value: uploadProgress)
                            .progressViewStyle(.linear)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                )
            } else {
                HStack(spacing: 8) {
                    Text("https://share.atprotodrive.app/#s=…")
                        .font(DriveTheme.Typography.monoCallout)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        .background(
                            DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                                .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                        )

                    Button("Create Link") {
                        Task { await createLink() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!canCreate)
                }
            }

            if model.account == nil, createdRecord == nil, accounts.accounts.count > 1 {
                Picker("Host on account", selection: $senderAccountID) {
                    ForEach(accounts.accounts) { acc in
                        Text(acc.handle).tag(acc.id)
                    }
                }
                .disabled(isBusy)
            }

            Text("Encrypted on this Mac before upload. The decryption key stays in the link fragment.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    // MARK: - 3. Access Controls

    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Require password row
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Require password")
                        .font(.body)
                    Spacer()
                    Toggle("Require password", isOn: $requirePassword)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(createdRecord != nil || isBusy)
                }

                if requirePassword {
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Group {
                                if revealPassword {
                                    TextField("Enter password", text: $password)
                                } else {
                                    SecureField("Enter password", text: $password)
                                }
                            }
                            .textFieldStyle(.plain)
                            .font(DriveTheme.Typography.monoCallout)
                            .disabled(createdRecord != nil || isBusy)

                            Button {
                                revealPassword.toggle()
                            } label: {
                                Image(systemName: revealPassword ? "eye.slash" : "eye")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help(revealPassword ? "Hide password" : "Reveal password")
                            .accessibilityLabel(revealPassword ? "Hide password" : "Reveal password")

                            if createdRecord == nil {
                                Button {
                                    password = DrivePublicLinkCrypto.generatePassword()
                                } label: {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Generate new password")
                                .accessibilityLabel("Generate new password")
                                .disabled(isBusy)
                            }
                        }
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background(
                            DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                                .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                        )

                        Button(copiedPassword ? "Copied" : "Copy Password") {
                            guard !password.isEmpty, PasteboardHelper.copyString(password) else { return }
                            copiedPassword = true
                            copiedPasswordToken &+= 1
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .disabled(password.isEmpty)
                    }
                }
            }

            DriveHairline(.horizontal)

            // Link expires row
            VStack(alignment: .trailing, spacing: 10) {
                HStack(spacing: 12) {
                    Text("Link expires")
                        .font(.body)
                    Spacer()
                    Picker("Link expires", selection: $expirationPreset) {
                        ForEach(DrivePublicLinkExpiration.Preset.allCases) { preset in
                            Text(preset.rawValue).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .disabled(createdRecord != nil || isBusy)
                }

                if expirationPreset == .custom, createdRecord == nil {
                    DatePicker(
                        "Expiration date",
                        selection: $customExpirationDate,
                        in: Date().addingTimeInterval(300)...,
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    .datePickerStyle(.compact)
                    .font(.callout)
                    .disabled(isBusy)
                }

                Text(expirationSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                if expirationPreset != .never {
                    Text("Expired links are automatically deleted on the next app launch; Revoke Link removes access immediately.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DriveTheme.destructiveRed)
                .font(.callout)
            Text(message)
                .font(.callout)
                .foregroundStyle(DriveTheme.destructiveRed)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(
            DriveTheme.bannerFill(
                for: DriveTheme.destructiveRed,
                colorScheme: colorScheme,
                contrast: contrast,
                reduceTransparency: reduceTransparency
            )
        )
    }

    // MARK: - 4. Footer Row

    private var footerSection: some View {
        HStack {
            if createdRecord != nil {
                Button("Revoke Link", role: .destructive) {
                    confirmingRevoke = true
                }
                .buttonStyle(.plain)
                .font(.body.weight(.semibold))
                .foregroundStyle(DriveTheme.destructiveRed)
                .disabled(isBusy)
            } else {
                Button("Cancel") {
                    model.dialog = nil
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .keyboardShortcut(.cancelAction)
                .disabled(isBusy)
            }

            Spacer()

            if createdRecord != nil {
                Button("Done") {
                    model.dialog = nil
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isBusy)
            } else {
                Button("Create Link") {
                    Task { await createLink() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canCreate)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .background(DriveTheme.footerFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
    }

    // MARK: - Actions

    @MainActor
    private func createLink() async {
        guard let account else {
            errorMessage = "Connect an ATProto account to create a share link."
            return
        }
        isBusy = true
        busyStatus = "Encrypting and uploading snapshot…"
        uploadProgress = 0
        errorMessage = nil
        defer {
            isBusy = false
            busyStatus = ""
            uploadProgress = nil
        }

        let selectedIDs = model.selection
        let catalogSnapshot = model.catalog
        let storageSource = model.storage
        let pwd = requirePassword ? password : nil
        let exp = activeExpiration

        do {
            let service = DrivePublicLinkService(account: account)
            let record = try await service.createLink(
                selection: selectedIDs,
                catalog: catalogSnapshot,
                from: storageSource,
                password: pwd,
                expiration: exp,
                progress: { completed, total in
                    Task { @MainActor in
                        if let total, total > 0 {
                            uploadProgress = min(1.0, Double(completed) / Double(total))
                        }
                    }
                }
            )
            createdRecord = record
            if PasteboardHelper.copyString(record.shareURL) {
                copiedLink = true
                copiedLinkToken &+= 1
            }
            model.notice = "Share link created and copied to clipboard."
        } catch is CancellationError {
            return
        } catch {
            errorMessage = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func revokeCreatedLink() async {
        guard let account, let record = createdRecord, let ref = try? SpaceRef(uriString: record.spaceURI) else {
            return
        }
        isBusy = true
        busyStatus = "Revoking link on server…"
        errorMessage = nil
        defer {
            isBusy = false
            busyStatus = ""
        }

        do {
            let service = DrivePublicLinkService(account: account)
            try await service.revokeLink(spaceRef: ref)
            createdRecord = nil
            model.notice = "Share link revoked and removed from your server."
            model.dialog = nil
        } catch {
            errorMessage = DriveBrowser.describe(error)
        }
    }
}
