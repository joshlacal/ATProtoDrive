#!/bin/bash
# Both halves run locally, without listening sockets or access to an existing account.
set -euo pipefail
cd "$(dirname "$0")/.."
client=.build/DriveClient
sources="$client/Sources/DriveRoundTrip"
server=.build/DriveSwan
tests="$server/Tests/DriveSwanTests"
mkdir -p "$sources" "$tests" "$server/Profiles"
if [[ -n "${CTL_AGENT:-}" && -x "$HOME/.cargo/bin/ctl" ]]; then
    "$HOME/.cargo/bin/ctl" run --slot cargo -- cargo build --locked --manifest-path DriveLabyrinth/Cargo.toml
else
    cargo build --locked --manifest-path DriveLabyrinth/Cargo.toml
fi
cp Integration/Swan/Client/Package.swift "$client"
cp Integration/Swan/Client/{DriveRoundTrip,DriveV3RoundTrip}.swift Integration/Swan/Channel.swift ATProtoDriveTests/DriveArchiveFixture.swift "$sources"
cp ATProtoDrive/Drive/{DriveCatalog,DriveStorage,DriveFiles,DriveTrustPolicy,DriveFinderUpdate,DriveMerge,DriveReplica,DriveSpaceVault,SpaceDriveStorage}.swift "$sources"
cp ATProtoDrive/Drive/V3/{DriveV3Keys,DriveV3Records,DriveV3Host,DriveV3PetrelHost,DriveV3Store,DriveV3Commit,DriveV3Journal,DriveV3Contents,DriveV3Catalog,DriveV3StateFile,DriveV3Storage,DriveV3Repair,DriveV3PacedHost}.swift "$sources"
# DriveCatalog and DriveReplica also decode shared mounts and reference team storage.
cp ATProtoDrive/Drive/V3/{DriveSharedCrypto,DriveSharedFolder,DriveSharedMerge,DriveSharedFolderService,DriveV3GroupHost,TeamDriveStorage}.swift "$sources"
cp ATProtoDrive/Drive/DriveStartOver.swift "$sources"
cp ATProtoDrive/Accounts/DriveOAuthConfiguration.swift "$sources"
cp ATProtoDrive/Finder/{DriveCrossProcessLock,DriveSharedContainer}.swift "$sources"
rm -f "$sources/SpacePolicySummary.swift"
cp ATProtoDrive/Spaces/SpacePolicyTypes.swift "$sources/SpacePolicyTypes.swift"
test -s "$sources/SpacePolicyTypes.swift"
LAB_INC="$PWD/DriveLabyrinth/include"
LAB_LIB="$PWD/DriveLabyrinth/target/debug"
swift build --package-path "$client" --product DriveRoundTrip \
    -Xcc -I"$LAB_INC" -Xswiftc -I"$LAB_INC" \
    -Xlinker -L"$LAB_LIB" -Xlinker -ldrive_labyrinth "$@"
ATD_TEST_CLIENT="$(swift build --package-path "$client" --show-bin-path)/DriveRoundTrip"
export ATD_TEST_CLIENT
test -x "$ATD_TEST_CLIENT"
cp Integration/Swan/Package.swift "$server"
cp Integration/Swan/Channel.swift ../Swan/Tests/SwanHTTPTests/SpaceCredentialSignatureTestSupport.swift "$tests"
cp ../Swan/Profiles/permissioned-data-0016-2026-11-12.json "$server/Profiles"
# The extension uses the fixture's private SQLite, OAuth and DPoP helpers.
{
    awk '/^    func test/ { skip = 1 } /^    private func makeFixture/ { skip = 0 }
         !skip { print } /^private struct SimpleSpaceFixture:/ { exit }' \
        ../Swan/Tests/SwanHTTPTests/SimpleSpaceLifecycleHTTPTests.swift
    sed -n '/^private struct November12MACProvider:/,/^}/p; /^private struct StaticSigningKeyResolver:/,/^}/p' \
        ../Swan/Tests/SwanHTTPTests/SpaceCredentialHTTPTests.swift
    cat Integration/Swan/DriveRoundTrip.swift
} > "$tests/DriveRoundTrip.swift"
ATD_TEST_SCOPE="$(sed -n 's/.*static let scope = "\(.*\)"/\1/p' ATProtoDrive/Accounts/DriveOAuthConfiguration.swift)"
export ATD_TEST_SCOPE
test -n "$ATD_TEST_SCOPE"
SWAN_LOCAL_INTEGRATION=0 swift test --package-path "$server" --filter SimpleSpaceLifecycleHTTPTests.testATProtoDrive "$@"
