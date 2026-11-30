// SPDX-License-Identifier: Apache-2.0

// The launch agent's decisions without ServiceManagement: what the app does on launch for each
// agent status, and when it restarts the daemon after an update.

import LeylineProto
import XCTest

@testable import LeylineClient

final class DaemonAgentTests: XCTestCase {
    private func launch(
        _ status: DaemonAgent.Status, sourcePlist: Bool = false, bundledPlist: Bool = true,
        socket: String? = nil
    ) -> DaemonAgent.Launch {
        var env = ["HOME": "/Users/t"]
        if let socket { env["LEYLINE_SOCKET"] = socket }
        return DaemonAgent.launch(
            environment: env, status: status, sourcePlistExists: sourcePlist,
            bundledPlistExists: bundledPlist)
    }

    func testLaunchFollowsTheAgentStatus() {
        XCTAssertEqual(launch(.notRegistered), .register)
        XCTAssertEqual(
            launch(.notRegistered, sourcePlist: true), .connect,
            "a source build's job holds the label")
        XCTAssertEqual(
            launch(.notRegistered, bundledPlist: false), .connect,
            "a development bundle without the agent has nothing to register")
        XCTAssertEqual(launch(.requiresApproval), .askForApproval)
        XCTAssertEqual(launch(.requiresApproval, sourcePlist: true), .askForApproval)
        XCTAssertEqual(launch(.enabled), .connect)
        XCTAssertEqual(
            launch(.notFound), .register,
            "a fresh install has a plist even though the system has not seen its service")
        XCTAssertEqual(
            launch(.notFound, bundledPlist: false), .connect,
            "a bundle without the daemon, or a bare executable")
        XCTAssertEqual(
            launch(.notFound, sourcePlist: true), .connect,
            "a source build's job still owns the label on a fresh app install")
    }

    func testASocketFromTheEnvironmentTouchesNoAgent() {
        for status in [DaemonAgent.Status.notRegistered, .requiresApproval, .enabled, .notFound] {
            XCTAssertEqual(launch(status, socket: "/tmp/e2e.sock"), .connect)
        }
        XCTAssertEqual(launch(.notRegistered, socket: ""), .register, "an empty value is unset")
    }

    func testTheSourceBuildPlistIsInTheUsersLaunchAgents() {
        XCTAssertEqual(
            DaemonAgent.sourceBuildPlist(environment: ["HOME": "/Users/t"]),
            "/Users/t/Library/LaunchAgents/com.leysdr.daemon.plist")
        XCTAssertEqual(DaemonAgent.plistName, "com.leysdr.daemon.plist")
    }

    func testABareDaemonVersionIsComparedWithTheShortVersion() {
        XCTAssertTrue(
            DaemonAgent.sameBuild(daemon: "0.1.0-dev", version: "0.1.0-dev", build: "412"))
        XCTAssertTrue(DaemonAgent.sameBuild(daemon: "0.1.0", version: "0.1.0", build: nil))
        XCTAssertFalse(DaemonAgent.sameBuild(daemon: "0.1.0", version: "0.1.1", build: "412"))
        XCTAssertFalse(DaemonAgent.sameBuild(daemon: "", version: "", build: nil))
    }

    func testBuildMetadataIsComparedWithTheBundleVersion() {
        XCTAssertTrue(
            DaemonAgent.sameBuild(
                daemon: "0.1.2+412", version: "0.1.2", build: "412"))
        XCTAssertFalse(
            DaemonAgent.sameBuild(
                daemon: "0.1.2+411", version: "0.1.2", build: "412"))
        XCTAssertFalse(
            DaemonAgent.sameBuild(
                daemon: "0.1.1+412", version: "0.1.2", build: "412"))
        XCTAssertFalse(
            DaemonAgent.sameBuild(daemon: "0.1.0+412", version: "0.1.0", build: nil),
            "a bundle without a build cannot match a daemon that names one")
    }

    private func after(
        daemon: String = "0.1.0", version: String? = "0.1.1", build: String? = "412",
        owns: Bool = true, jobs: Int = 0, restarted: Bool = false
    ) -> DaemonAgent.AfterConnect {
        DaemonAgent.afterConnect(
            daemonVersion: daemon, bundleVersion: version, bundleBuild: build,
            appOwnsAgent: owns, runningJobs: jobs, alreadyRestarted: restarted)
    }

    func testAnUpdatedBundleRestartsItsOwnDaemon() {
        XCTAssertEqual(after(), .restartNow)
        XCTAssertEqual(after(jobs: 1), .askToRestart, "a restart would end the job")
        XCTAssertEqual(after(daemon: "0.1.1"), .nothing)
    }

    func testNothingRestartsADaemonThatIsNotTheApps() {
        XCTAssertEqual(after(owns: false), .nothing)
        XCTAssertEqual(after(owns: false, jobs: 2), .nothing)
        XCTAssertEqual(after(version: nil), .nothing, "a bare executable has no bundle version")
    }

    func testOneRestartPerLaunch() {
        XCTAssertEqual(after(restarted: true), .nothing)
        XCTAssertEqual(after(jobs: 1, restarted: true), .nothing)
    }

    func testRunningJobsCountWhatARestartWouldEnd() {
        let jobs: [Leyline_V1_Job] = [.running, .degraded, .completed, .cancelled, .failed].map {
            s in .with { $0.state = s }
        }
        XCTAssertEqual(DaemonAgent.runningJobs(jobs), 2)
        XCTAssertEqual(DaemonAgent.runningJobs([]), 0)
    }

    func testTheUnreachableStateFollowsWhoOwnsTheDaemon() {
        XCTAssertEqual(DaemonAgent.unreachable(agentStatus: .enabled), .restartEngine)
        XCTAssertEqual(DaemonAgent.unreachable(agentStatus: .requiresApproval), .openLoginItems)
        XCTAssertEqual(DaemonAgent.unreachable(agentStatus: .notRegistered), .startByHand)
        XCTAssertEqual(DaemonAgent.unreachable(agentStatus: .notFound), .startByHand)
        XCTAssertEqual(
            DaemonAgent.unreachable(agentStatus: nil), .startByHand, "a run with its own socket")
    }

    func testASourceBuildsJobIsStartedFromTheWindow() {
        XCTAssertEqual(
            DaemonAgent.unreachable(agentStatus: .notRegistered, sourcePlistExists: true),
            .startEngine)
        XCTAssertEqual(
            DaemonAgent.unreachable(agentStatus: .notFound, sourcePlistExists: true), .startEngine)
        XCTAssertEqual(
            DaemonAgent.unreachable(agentStatus: .enabled, sourcePlistExists: true),
            .restartEngine, "the app's own agent is restarted as before")
        XCTAssertEqual(
            DaemonAgent.unreachable(agentStatus: .requiresApproval, sourcePlistExists: true),
            .openLoginItems)
        XCTAssertEqual(
            DaemonAgent.unreachable(agentStatus: nil, sourcePlistExists: true), .startByHand,
            "a run with its own socket starts nothing")
        let words = DaemonAgent.unreachableWords(.startEngine, retryIn: .seconds(5))
        XCTAssertEqual(words.headline, "The engine is not running")
        XCTAssertEqual(words.detail, "Starting it takes a moment; retrying in 5.0 seconds.")
        XCTAssertEqual(DaemonAgent.unreachableActionTitle(.startEngine), "Start engine")
    }

    func testARestartIsOfferedOnlyWhereTheAppCanMakeOne() {
        XCTAssertTrue(DaemonAgent.canRestart(agentStatus: .enabled, sourcePlistExists: false))
        XCTAssertTrue(DaemonAgent.canRestart(agentStatus: .notRegistered, sourcePlistExists: true))
        XCTAssertTrue(DaemonAgent.canRestart(agentStatus: .notFound, sourcePlistExists: true))
        XCTAssertFalse(DaemonAgent.canRestart(agentStatus: .notFound, sourcePlistExists: false))
        XCTAssertFalse(
            DaemonAgent.canRestart(agentStatus: .requiresApproval, sourcePlistExists: false),
            "switched off in Login Items")
        XCTAssertFalse(DaemonAgent.canRestart(agentStatus: nil, sourcePlistExists: true))
    }

    func testAJobLaunchdDoesNotHaveIsBootstrappedBeforeTheKickstart() {
        let plist = "/Users/t/Library/LaunchAgents/com.leysdr.daemon.plist"
        XCTAssertEqual(
            DaemonAgent.startSteps(jobLoaded: false, restart: false, sourcePlist: plist),
            [.bootstrap(plist: plist), .kickstart(restart: false)])
        XCTAssertEqual(
            DaemonAgent.startSteps(jobLoaded: false, restart: true, sourcePlist: plist),
            [.bootstrap(plist: plist), .kickstart(restart: false)],
            "a job just loaded has no daemon to kill")
        XCTAssertEqual(
            DaemonAgent.startSteps(jobLoaded: true, restart: false, sourcePlist: plist),
            [.kickstart(restart: false)])
        XCTAssertEqual(
            DaemonAgent.startSteps(jobLoaded: true, restart: true, sourcePlist: nil),
            [.kickstart(restart: true)])
        XCTAssertEqual(
            DaemonAgent.startSteps(jobLoaded: false, restart: true, sourcePlist: nil),
            [.kickstart(restart: true)], "the app's agent is SMAppService's to load")
        XCTAssertEqual(
            DaemonAgent.launchctlArguments(.bootstrap(plist: plist), uid: 501),
            ["bootstrap", "gui/501", plist])
        XCTAssertEqual(
            DaemonAgent.launchctlArguments(.kickstart(restart: true), uid: 501),
            ["kickstart", "-k", "gui/501/com.leysdr.daemon"])
        XCTAssertEqual(
            DaemonAgent.launchctlArguments(.kickstart(restart: false), uid: 501),
            ["kickstart", "gui/501/com.leysdr.daemon"])
    }

    func testOnlyASourceBuildIsSentToLey() {
        let cases: [DaemonAgent.Unreachable] = [
            .startByHand, .startEngine, .openLoginItems, .restartEngine,
        ]
        for u in cases {
            let words = DaemonAgent.unreachableWords(u, retryIn: .seconds(3))
            XCTAssertEqual(words.detail.contains("ley daemon start"), u == .startByHand, "\(u)")
            XCTAssertTrue(words.detail.contains("retrying in"), "\(u)")
        }
        XCTAssertNil(DaemonAgent.unreachableActionTitle(.startByHand))
        XCTAssertEqual(DaemonAgent.unreachableActionTitle(.restartEngine), "Restart engine")
    }

    func testTheApprovalWordsNameLoginItems() {
        let words = DaemonAgent.unreachableWords(.openLoginItems, retryIn: .seconds(3))
        XCTAssertEqual(words.headline, "Login Items has the engine switched off")
        XCTAssertTrue(
            words.detail.hasPrefix(
                "Switch Leyline on in System Settings > General > Login Items & Extensions"))
        XCTAssertEqual(DaemonAgent.unreachableActionTitle(.openLoginItems), "Open Login Items")
    }
}
