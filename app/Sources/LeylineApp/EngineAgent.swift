// SPDX-License-Identifier: Apache-2.0

// The calls behind `DaemonAgent`'s decisions: ServiceManagement for the launch agent the bundle
// carries (`Contents/Library/LaunchAgents/com.leysdr.daemon.plist`), and `launchctl` to restart
// the daemon onto a new build or start a source build's job (`DaemonAgent.startSteps`). Nothing here decides anything; docs/plans/distribution.md,
// "The daemon runs from the bundle", is the behaviour.

import Foundation
import LeylineClient
import ServiceManagement

@MainActor
enum EngineAgent {
    private static var service: SMAppService { .agent(plistName: DaemonAgent.plistName) }

    static func status() -> DaemonAgent.Status {
        switch service.status {
        case .notRegistered: return .notRegistered
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .notFound
        }
    }

    /// Registers the agent, which loads it and, with `RunAtLoad`, starts the daemon. macOS posts
    /// its own notification that a login item was added.
    static func register() throws { try service.register() }

    static func sourceBuildPlistExists() -> Bool {
        FileManager.default.fileExists(atPath: DaemonAgent.sourceBuildPlist())
    }

    /// `SMAppService.Status.notFound` also describes a valid service the system has never seen,
    /// so status alone cannot distinguish a fresh distributed install from `make app-run`.
    static func bundledPlistExists() -> Bool {
        let path =
            Bundle.main.bundlePath + "/Contents/Library/LaunchAgents/" + DaemonAgent.plistName
        return FileManager.default.fileExists(atPath: path)
    }

    static func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    /// Starts the daemon's job, or with `restart` restarts it (`launchctl kickstart -k`, which
    /// kills the running daemon and starts the job again from its plist's binary), through the
    /// calls `DaemonAgent.startSteps` lists: a source build's job that launchd does not have is
    /// bootstrapped from `sourcePlist` first. Nil when every call exits 0, else what went wrong.
    nonisolated static func start(restart: Bool, sourcePlist: String?) async -> String? {
        let uid = getuid()
        let loaded =
            await launchctl(["print", DaemonAgent.jobTarget(uid: uid)], quiet: true) == 0
        for step in DaemonAgent.startSteps(
            jobLoaded: loaded, restart: restart, sourcePlist: sourcePlist)
        {
            let args = DaemonAgent.launchctlArguments(step, uid: uid)
            guard let status = await launchctl(args) else { return "launchctl could not be run" }
            if status != 0 { return "launchctl \(args[0]) exited \(status)" }
        }
        return nil
    }

    /// Runs `/bin/launchctl` with `args`; its exit status, or nil when it could not be run.
    /// `quiet` drops its standard error too (`print` of a job launchd does not have).
    private nonisolated static func launchctl(_ args: [String], quiet: Bool = false) async
        -> Int32?
    {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        if quiet { process.standardError = FileHandle.nullDevice }
        return await withCheckedContinuation { done in
            process.terminationHandler = { p in done.resume(returning: p.terminationStatus) }
            do {
                try process.run()
            } catch {
                // A process that never launched never terminates, so the handler never runs.
                process.terminationHandler = nil
                done.resume(returning: nil)
            }
        }
    }
}
