import Darwin
import Dispatch
import Foundation
import DriveCore
import DriveBackgroundSync

private enum SyncAgentCommand {
    case daemon
    case once(json: Bool)
    case status(json: Bool)
    case help
    case invalid(String)

    static func parse(_ arguments: [String]) -> SyncAgentCommand {
        let allowedFlags: Set<String> = ["--daemon", "--once", "--status", "--json", "--help", "-h"]
        for arg in arguments where !allowedFlags.contains(arg) {
            return .invalid(arg)
        }
        let flags = Set(arguments)
        if flags.contains("--help") || flags.contains("-h") {
            return .help
        }
        let json = flags.contains("--json")
        if flags.contains("--status") {
            return .status(json: json)
        }
        if flags.contains("--once") {
            return .once(json: json)
        }
        return .daemon
    }
}

private let usageText = """
Usage: ATProtoDriveSyncAgent [--daemon | --once | --status] [--json] [--help]

Options:
  --daemon   Run headless background sync loop (default when launched by launchd).
  --once     Execute one forced sync pass for all enabled cloud drives and exit.
  --status   Print current Finder & background sync configuration and domain status.
  --json     Format --status or --once output as JSON.
  --help     Show this help message.
"""

private func installTerminationHandlers(onSignal: @escaping @Sendable () -> Void) -> [any DispatchSourceSignal] {
    let queue = DispatchQueue(label: "blue.catbird.atprotodrive.syncagent.signals", qos: .utility)
    var sources: [any DispatchSourceSignal] = []
    for sig in [SIGTERM, SIGINT] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
        source.setEventHandler(handler: onSignal)
        source.resume()
        sources.append(source)
    }
    return sources
}

private let command = SyncAgentCommand.parse(Array(CommandLine.arguments.dropFirst()))

switch command {
case .help:
    print(usageText)
    exit(0)

case .invalid(let arg):
    fputs("ATProtoDriveSyncAgent: unrecognized option '\(arg)'\n\(usageText)\n", stderr)
    exit(2)

case .status(let json):
    let report = DriveBackgroundSyncRunner.diagnosticReport()
    if json {
        do {
            print(try report.formattedJSON())
        } catch {
            fputs("Failed to encode status JSON: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    } else {
        print(report.formattedText())
    }
    exit(0)

case .once(let json):
    let runner = DriveBackgroundSyncRunner()
    let syncTask = Task {
        await runner.syncAll(force: true)
    }
    let signalSources = installTerminationHandlers {
        syncTask.cancel()
        Task { await runner.stop() }
    }
    let statuses = await syncTask.value
    for source in signalSources {
        source.cancel()
    }
    await runner.stop()
    if json {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(statuses), let output = String(data: data, encoding: .utf8) {
            print(output)
        }
    }
    let failed = statuses.contains { $0.state == .error || $0.state == .authRequired }
    exit(failed ? 1 : 0)

case .daemon:
    let runner = DriveBackgroundSyncRunner()
    let daemonTask = Task {
        await runner.runDaemon()
    }
    let signalSources = installTerminationHandlers {
        daemonTask.cancel()
        Task { await runner.stop() }
    }
    await daemonTask.value
    for source in signalSources {
        source.cancel()
    }
    await runner.stop()
    exit(0)
}
