import Foundation
import DriveCore
import DriveBackgroundSync

let args = Set(CommandLine.arguments.dropFirst())
let runner = DriveBackgroundSyncRunner()
if args.contains("--once") {
    let statuses = await runner.syncAll(force: true)
    let failed = statuses.contains { $0.state == .error || $0.state == .authRequired }
    exit(failed ? 1 : 0)
} else {
    await runner.runDaemon()
}
