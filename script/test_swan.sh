#!/bin/bash
# Both halves run locally, without listening sockets or access to an existing account.
set -euo pipefail
cd "$(dirname "$0")/.."
client=.build/DriveClient
sources="$client/Sources/DriveRoundTrip"
server=.build/DriveSwan
tests="$server/Tests/DriveSwanTests"
mkdir -p "$sources" "$tests" "$server/Profiles"
cp Integration/Swan/Client/Package.swift "$client"
cp Integration/Swan/Client/DriveRoundTrip.swift Integration/Swan/Channel.swift ATProtoDriveTests/DriveArchiveFixture.swift "$sources"
cp ATProtoDrive/Drive/{DriveCatalog,DriveStorage,DriveFiles,DriveFinderUpdate,DriveReplica,SpaceDriveStorage}.swift "$sources"
cp ATProtoDrive/Finder/DriveSharedContainer.swift "$sources"
rm -f "$sources/SpacePolicySummary.swift"
cp ATProtoDrive/Spaces/SpacePolicyTypes.swift "$sources/SpacePolicyTypes.swift"
test -s "$sources/SpacePolicyTypes.swift"
swift build --package-path "$client" --product DriveRoundTrip "$@"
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
export ATD_TEST_SCOPE="$(sed -n 's/.*static let scope = "\(.*\)"/\1/p' ATProtoDrive/Accounts/AccountStore.swift)"
test -n "$ATD_TEST_SCOPE"
SWAN_LOCAL_INTEGRATION=0 swift test --package-path "$server" --filter SimpleSpaceLifecycleHTTPTests.testATProtoDrive "$@"
