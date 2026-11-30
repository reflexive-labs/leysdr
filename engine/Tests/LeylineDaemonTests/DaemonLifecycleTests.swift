// SPDX-License-Identifier: GPL-3.0-or-later

// The daemon's stop path: what runs after a signal, and in which task; and the one-daemon-per-socket
// lock.

import EngineCore
import Foundation
@testable import LeylineServer
import XCTest

/// Records that a piece of teardown reached its end.
private actor Completion {
    private(set) var finished = false
    func markFinished() { finished = true }
}

final class DaemonLifecycleTests: XCTestCase {
    /// Teardown stops the listener before it hands back captures and devices, so serving ends while
    /// the rest of teardown is still running. The stop path has to let that work finish: cancelling
    /// it when serving returns leaves a sweep holding a capture lease that is never released.
    func testTeardownFinishesAfterServingReturns() async throws {
        let listener = AsyncStream<Void>.makeStream()
        let stop = AsyncStream<Void>.makeStream()
        let teardown = Completion()
        stop.continuation.yield(())
        try await serveUntilStopped(
            serve: { for await _ in listener.stream {} },
            stopRequested: { for await _ in stop.stream { break } },
            teardown: {
                listener.continuation.finish()
                // The shape of the daemon's own teardown: bounded waits that give up as soon as
                // their task is cancelled.
                for _ in 0 ..< 10 {
                    if Task.isCancelled { return }
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                await teardown.markFinished()
            }
        )
        let finished = await teardown.finished
        XCTAssertTrue(finished, "teardown was cut short when serving returned")
    }

    /// A listener that dies on its own reports why, and the signal watcher parked beside it does not
    /// keep the process alive.
    func testServingFailureIsReportedWithoutTeardown() async {
        struct ListenerDied: Error {}
        do {
            try await serveUntilStopped(
                serve: { throw ListenerDied() },
                stopRequested: { try? await Task.sleep(nanoseconds: 60_000_000_000) },
                teardown: { XCTFail("teardown ran without a stop request") }
            )
            XCTFail("expected the serve failure to propagate")
        } catch is ListenerDied {
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    /// A hermetic daemon in `dir` (no hardware, its own store, keys in a file), the way the harness
    /// builds one.
    private func hermeticDaemon(in dir: String) -> Daemon {
        var config = Daemon.Config(socketPath: dir + "/d.sock", pidfile: dir + "/leylined.pid", pollMs: 100_000,
                                   enumerateHardware: false, decoderSearchPath: [dir + "/decoders"],
                                   storePath: dir + "/store", recordingsPath: dir + "/recordings",
                                   dataPath: dir + "/data", version: testDaemonVersion)
        config.secretStore = FileSecrets(inData: dir + "/data")
        config.leyPath = nil
        config.programLocator = ProgramLocator(directories: [], searchPath: [])
        return Daemon(config: config)
    }

    /// Two daemons on one socket: the second is refused by the lock beside the socket, names the
    /// first one's pid, and leaves the first serving. Once the first has gone, a third starts.
    func testSecondDaemonOnOneSocketIsRefused() async throws {
        let dir = try makeTempDir("lock")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let first = hermeticDaemon(in: dir)
        let firstTask = Task { try await first.run() }
        let listening = await first.waitUntilListening()
        XCTAssertTrue(listening, "first daemon did not start listening")

        do {
            try await hermeticDaemon(in: dir).run()
            XCTFail("a second daemon served the same socket")
        } catch let e as EngineError {
            XCTAssertEqual(e.code, EngineError.Code.socketInUse)
            XCTAssertEqual(e.message, "another leylined (pid \(getpid())) is serving \(dir)/d.sock")
        }
        XCTAssertTrue(Daemon.socketIsLive(path: dir + "/d.sock"), "the refused daemon disturbed the first one's socket")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "/leylined.pid"), "the refused daemon removed the pidfile")

        await first.shutdown()
        _ = try? await firstTask.value

        let third = hermeticDaemon(in: dir)
        let thirdTask = Task { try await third.run() }
        let thirdListening = await third.waitUntilListening()
        XCTAssertTrue(thirdListening, "a daemon could not start after the first one shut down")
        await third.shutdown()
        _ = try? await thirdTask.value
    }

    /// Two daemons started at once: exactly one is refused, and the other serves.
    func testDaemonsStartedTogetherServeOnce() async throws {
        let dir = try makeTempDir("lock-race")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let pair = [hermeticDaemon(in: dir), hermeticDaemon(in: dir)]
        // The loser's run() returns at once; the winner's only after its shutdown.
        let (ended, endedContinuation) = AsyncStream<Int>.makeStream()
        let runs = pair.enumerated().map { index, daemon in
            Task { () -> Bool in
                defer { endedContinuation.yield(index) }
                do { try await daemon.run() } catch let e as EngineError where e.code == EngineError.Code.socketInUse {
                    return true
                } catch {}
                return false
            }
        }
        var first: Int?
        for await index in ended { first = index; break }
        guard let loser = first else { return XCTFail("neither daemon ended") }
        let refusedLoser = await runs[loser].value
        XCTAssertTrue(refusedLoser, "the daemon that ended first was not refused with SOCKET_IN_USE")
        let winner = pair[1 - loser]
        let listening = await winner.waitUntilListening()
        XCTAssertTrue(listening, "the daemon that won the lock is not listening")
        await winner.shutdown()
        let refusedWinner = await runs[1 - loser].value
        XCTAssertFalse(refusedWinner, "both daemons were refused")
    }
}
