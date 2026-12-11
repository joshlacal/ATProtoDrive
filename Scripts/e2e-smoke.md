# Check the ATProtoDrive browser

Use the fixture to check record navigation, file pagination and reference scanning offline. Use the live checks separately to exercise public repository resolution or account sign-in. Run the commands from the repository root after setting up the [Xcode project and sibling packages](../README.md#prerequisites).

## Browse the offline fixture

1. Run the command below. Wait for the script to report the fixture is running. The window opens the `fixture.test` repository and selects a record in `app.bsky.feed.post`.

   ```sh
   ATD_CODE_SIGNING_ALLOWED=NO ./script/build_and_run.sh --fixture --verify
   ```

2. Select **Public Files** for the opened repository. Select **Load More**. The fixture’s two pages contain three distinct content identifiers (CIDs) with one overlapping entry. Check that you see three files after the second page.
3. Select **Scan References** and let the scan finish. Select the JPEG. In the inspector, check **MIME Type**, **Declared Size** and **Record References**. The records declare `image/jpeg` and 245760 bytes. The inspector explains that these values come from record metadata.
4. Open a referenced record. Check the record URI and JSON, then use back navigation to return to the files. The fixture source defines the expected records and identifiers. [Fixture data](../ATProtoDrive/Debug/PublicBrowserFixture.swift)

## Open a live public repository

1. Launch the app normally. Choose **Open Public Repository…**, select **Open Repository…**, supply a public handle or DID, and choose **Open**.
2. Choose a collection and select a record. Check its identifier and JSON in the inspector. Open **Public Files** and select a file to see its CID and the personal data server (PDS) serving the inventory. A repository can have an empty file inventory.
3. To exercise the live enumeration test, run the following command from the repository root. The test resolves `bsky.app`, requests up to five identifiers and checks that the response contains one to five items.

   ```sh
   TEST_RUNNER_ATPROTODRIVE_LIVE_PUBLIC_SMOKE=1 xcodebuild test \
     -project ATProtoDrive.xcodeproj -scheme ATProtoDrive \
     -destination 'platform=macOS' \
     -only-testing:ATProtoDriveTests/PublicFilesNavigationTests
   ```

## Check sign-in and Spaces metadata

1. Choose **Add Account…**, enter the handle for your test account and choose **Log In**. Complete the browser authorization and let the callback reopen ATProtoDrive. The app tries its client assertion backend first. A server response requiring public native-client authentication triggers the public OAuth fallback.
2. Quit and reopen the app. Confirm the account appears in the sidebar after session restoration.
3. For an account whose PDS supports Spaces, select its **Spaces** destination. The **Spaces — Experimental (Read Only)** view lists available Space metadata. Expand a Space and inspect its type and identifier. Record the PDS and app revision when reporting a result.

The August prototype checklist covers historical Space mutation and cross-server scenarios. [Archived checklist](../docs/history/2026-08-spaces-interop-checklist.md)
