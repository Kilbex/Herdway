// LaunchServices returns the exact instance it launched, even with the installed
// Herdway already running. The caller owns this PID for capture and cleanup.
import AppKit
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 2 else { exit(2) }
let target = URL(fileURLWithPath: arguments[0]).resolvingSymlinksInPath().standardizedFileURL
if arguments[1] == "quit" {
    let matches = NSWorkspace.shared.runningApplications.filter {
        $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == target.path
    }
    let accepted = matches.map { $0.terminate() }
    exit(accepted.contains(false) ? 1 : 0)
}
let configuration = NSWorkspace.OpenConfiguration()
configuration.createsNewApplicationInstance = true
configuration.activates = arguments[1] != "background"
configuration.arguments = Array(arguments.dropFirst(2))
let app: NSRunningApplication = try await withCheckedThrowingContinuation { continuation in
    NSWorkspace.shared.openApplication(at: target, configuration: configuration) { launched, error in
        if let launched { continuation.resume(returning: launched) }
        else { continuation.resume(throwing: error ?? CocoaError(.executableNotLoadable)) }
    }
}
print(app.processIdentifier)
