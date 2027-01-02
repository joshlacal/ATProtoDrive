#!/bin/bash
# Both halves run locally, without listening sockets or access to an existing account.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 script/verify_swan_manifest_compat.py

if [[ -n "${CTL_AGENT:-}" && -x "$HOME/.cargo/bin/ctl" ]]; then
    "$HOME/.cargo/bin/ctl" run --slot cargo -- cargo build --locked --manifest-path DriveLabyrinth/Cargo.toml
else
    cargo build --locked --manifest-path DriveLabyrinth/Cargo.toml
fi

LAB_LIB="$PWD/DriveLabyrinth/target/debug"
swift build --package-path Integration/Swan/Client --product DriveRoundTrip \
    -Xlinker -L"$LAB_LIB" -Xlinker -ldrive_labyrinth "$@"

ATD_TEST_CLIENT="$(swift build --package-path Integration/Swan/Client --show-bin-path)/DriveRoundTrip"
export ATD_TEST_CLIENT
test -x "$ATD_TEST_CLIENT"
SWAN_LOCAL_INTEGRATION=0 swift test --package-path Integration/Swan --filter DriveRoundTripTests.testATProtoDrive "$@"
