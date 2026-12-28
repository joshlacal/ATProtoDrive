// Compiled after Swan's own SimpleSpaceLifecycleHTTPTests in a disposable test package.
extension SimpleSpaceLifecycleHTTPTests {
    func testATProtoDrive() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        do {
            let scope = try XCTUnwrap(ProcessInfo.processInfo.environment["ATD_TEST_SCOPE"])
            // Storage v3 uploads blobs. The app asks for this once it uses v3.
            let scopes = Set(scope.split(separator: " ").map(String.init) + ["blob:application/octet-stream"])
            let owner = try await issueToken(fixture.runtime, subject: Self.alice, scopes: scopes)
            let authorityKey = P256.Signing.PrivateKey(), memberKey = P256.Signing.PrivateKey()
            let profile = try ProtocolProfile.load(from: packageRoot().appending(path: "Profiles/permissioned-data-0016-2026-11-12.json"))
            let app = try SwanHTTPServer(
                profile: profile,
                configuration: .init(host: "127.0.0.1", port: 3_000, publicURL: Self.publicURL),
                oauthRuntime: fixture.runtime,
                authenticatedGetSpaceDirectory: fixture.directory,
                accountControlStore: fixture.control,
                spaceCredentialConfiguration: .init(
                    authoritySigningKeys: StaticSigningKeyResolver(authority: Self.alice, key: authorityKey),
                    delegationPublicKeys: PinnedSpaceDelegationPublicKeyResolver(pins: [
                        .init(issuer: Self.bob, generation: 1, publicKey: memberKey.publicKey)
                    ]),
                    credentialPublicKeys: PinnedSpaceCredentialPublicKeyResolver(pins: [
                        .init(authority: Self.alice, generation: 1, publicKey: authorityKey.publicKey)
                    ])
                ),
                spaceRepositorySyncConfiguration: .init(commitSigner: November12MACProvider()),
                publicRepositoryMutationDirectory: UploadDirectory(directory: fixture.directory, controls: fixture.control),
                publicRepositoryMutationSignerProvider: NoPublicCommits(),
                publicBlobSpoolAdmission: PublicRepositorySpoolAdmission()
            ).buildApplication(logger: Logger(label: "ATProtoDrive.SpaceIntegration"))
            try await app.test(.router) { client in
                let child = Process()
                let executable = try XCTUnwrap(ProcessInfo.processInfo.environment["ATD_TEST_CLIENT"])
                child.executableURL = URL(filePath: executable)
                child.arguments = [Self.alice, Self.bob, fixture.root.path]
                let input = Pipe(), output = Pipe()
                child.standardOutput = output
                child.standardInput = input
                try child.run()
                defer {
                    try? input.fileHandleForWriting.close()
                    if child.isRunning { child.terminate() }
                }
                var count = 0
                var received: [DriveReceived] = []
                while let request = try DrivePipe.read(DriveRequest.self, from: output.fileHandleForReading) {
                    if request.uri == DriveReceived.uri {
                        let answer = try DriveResponse(status: 200, body: JSONEncoder().encode(received))
                        received = []
                        try DrivePipe.write(answer, to: input.fileHandleForWriting)
                        continue
                    }
                    let path = String(request.uri.prefix(while: { $0 != "?" }))
                    received.append(.init(method: String(path.dropFirst("/xrpc/com.atproto.".count)), bytes: request.body?.count ?? 0))
                    var headers: HTTPFields
                    var recordMAC: (SpaceMACHeaders.Request, Data)?
                    if request.owner {
                        headers = try self.signedHeaders(owner, fixture: fixture, path: path,
                                                         jti: UUID().uuidString, method: request.body == nil ? "GET" : "POST")
                    } else {
                        // A foreign repo needs a Space credential, even for a local
                        // member. Obtain one on each read to exercise revocation.
                        let query = URLComponents(string: request.uri)?.queryItems
                        let uri = try XCTUnwrap(query?.first(where: { $0.name == "space" })?.value)
                        let space = try SpaceURI(uri)
                        let delegation = try PermissionedDataJWT.createDelegationToken(
                            issuer: Self.bob, audience: "\(space.authority)#atproto_pds", space: space, key: memberKey
                        )
                        let body = try JSONSerialization.data(withJSONObject: [
                            "space": uri, "credentialKey": SpaceCredentialSignatureTestSupport.keyID, "delegationToken": delegation
                        ])
                        let exchange = try await client.executeRequest(
                            uri: "/xrpc/com.atproto.space.authorizeSpaceSync", method: .post,
                            headers: SpaceCredentialSignatureTestSupport.exchangeHeaders(), body: ByteBuffer(data: body)
                        )
                        count += 1
                        guard exchange.status == .ok else {
                            let failure = DriveResponse(status: Int(exchange.status.code), body: Data(buffer: exchange.body))
                            try DrivePipe.write(failure, to: input.fileHandleForWriting)
                            continue
                        }
                        let credential = try XCTUnwrap(self.jsonObject(exchange.body)["credential"] as? String)
                        headers = try SpaceCredentialSignatureTestSupport.headers(token: credential, uri: request.uri)
                        if path == "/xrpc/com.atproto.space.getRecord" {
                            let key = try SpaceMACKeyAgreement.send(authorKeyID: November12MACProvider.publicKey)
                            let mac = try SpaceMACHeaders.makeRequest(keyID: key.keyID, profile: .record)
                            headers[HTTPField.Name(SpaceMACHeaders.requestHeader)!] = mac.headerValue
                            recordMAC = (mac, key.sharedSecret)
                        }
                    }
                    if let type = request.contentType {
                        headers[.contentType] = type
                    } else if request.body != nil {
                        headers = self.withJSON(headers)
                    }
                    let response = try await client.executeRequest(
                        uri: request.uri, method: request.body == nil ? .get : .post, headers: headers, body: request.body.map { ByteBuffer(bytes: $0) }
                    )
                    count += 1
                    if let (mac, secret) = recordMAC, response.status == .ok {
                        let output = try JSONDecoder().decode(ComAtprotoSpaceGetRecord.Output.self, from: Data(buffer: response.body))
                        let record = try DAGCBOR.encodeValue(output.value.toCBORValue())
                        XCTAssertEqual(output.cid.cid, CID.fromDAGCBOR(record))
                        try SpaceMACHeaders.verifyRecord(
                            uri: output.uri.uriString(), cid: output.cid.string, request: mac, sharedSecret: secret,
                            coveredHeader: response.headers[HTTPField.Name(SpaceMACHeaders.recordHeader)!],
                            signatureInput: response.headers[HTTPField.Name(SpaceMACHeaders.signatureInputHeader)!],
                            signature: response.headers[HTTPField.Name(SpaceMACHeaders.signatureHeader)!]
                        )
                    }
                    let result = DriveResponse(status: Int(response.status.code), body: Data(buffer: response.body))
                    try DrivePipe.write(result, to: input.fileHandleForWriting)
                }
                child.waitUntilExit()
                XCTAssertEqual(child.terminationStatus, 0, "Drive client failed after \(count) requests")
                XCTAssertGreaterThan(count, 20)
                print("Drive ↔ Swan · \(count) signed requests")
            }
            try await close(fixture)
        } catch {
            try? await close(fixture)
            throw error
        }
    }
}

/// Turns on blob uploads, which Swan ties to public repository writes.
private struct UploadDirectory: PublicRepositoryMutationDirectory {
    let directory: SQLitePreMigratedAccountDirectory
    let controls: SQLiteControlDatabase

    func publicRepositoryMutationTarget(selector: String) async throws -> PublicRepositoryMutationTarget? {
        guard let account = try await controls.account(did: selector),
              let store = await directory.generationRefreshingPublicMutationStore(did: account.did) else { return nil }
        return try .init(did: account.did, status: account.status, store: store)
    }
}

private struct NoPublicCommits: PublicRepositoryMutationSignerProvider {
    func signer(for did: String) async throws -> PublicRepositoryMutationSigner {
        throw PublicRepositoryMutationCapabilityError.unavailable
    }
}
