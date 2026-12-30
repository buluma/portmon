import XCTest
import Foundation
import Darwin
@testable import PortmonCore
@testable import PortmonApp

private actor ProbeGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var calls = 0

    func run(_ port: Int) async -> HealthReport {
        calls += 1
        if calls == 1 {
            await withCheckedContinuation { continuation = $0 }
            return HealthReport(state: .hung)
        }
        return HealthReport(state: .healthy)
    }

    func started() -> Bool { continuation != nil }
    func release() { continuation?.resume(); continuation = nil }
    func count() -> Int { calls }
}

@MainActor
final class HealthMonitorOrderingTests: XCTestCase {
    func testLargeRefreshPublishesOnceAfterAllBatches() async {
        let monitor = HealthMonitor { ports in
            XCTAssertLessThanOrEqual(ports.count, 8)
            return Dictionary(uniqueKeysWithValues: ports.map { ($0, HealthReport(state: .healthy)) })
        }
        let entries = (3000..<3017).map {
            ServerEntry(port: $0, pids: [42], command: "node", user: "test", addresses: ["127.0.0.1"])
        }
        var publications = 0
        let task = monitor.update(entries, reason: .poll) { publications += 1 }
        await task?.value
        XCTAssertEqual(publications, 1)
        for entry in entries {
            XCTAssertEqual(monitor.report(for: entry.port)?.state, .healthy)
        }
    }

    func testOverlappingRefreshesShareEightProbeSlots() async throws {
        let gate = ProbeGate()
        let monitor = HealthMonitor { ports in
            let report = await gate.run(ports[0])
            return Dictionary(uniqueKeysWithValues: ports.map { ($0, report) })
        }
        let entries = (3000..<3008).map {
            ServerEntry(port: $0, pids: [42], command: "node", user: "test", addresses: ["127.0.0.1"])
        }
        let first = monitor.update(entries, reason: .poll) {}
        for _ in 0..<1000 {
            if await gate.started() { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let started = await gate.started()
        XCTAssertTrue(started)
        let superseded = monitor.update(entries, reason: .manual) {}
        let last = monitor.update(entries, reason: .manual) {}
        try await Task.sleep(for: .milliseconds(50))
        let blocked = await gate.count()
        XCTAssertEqual(blocked, 1)
        await gate.release()
        await first?.value
        await superseded?.value
        await last?.value
        let calls = await gate.count()
        XCTAssertEqual(calls, 2)
        for entry in entries {
            XCTAssertEqual(monitor.report(for: entry.port)?.state, .healthy)
        }
    }

    func testInvalidationWhileProbeIsRunningDoesNotRestoreStaleCache() async {
        let gate = ProbeGate()
        let monitor = HealthMonitor { ports in
            [3000: await gate.run(ports[0])]
        }
        let entries = [ServerEntry(port: 3000, pids: [42], command: "node", user: "test", addresses: ["127.0.0.1"])]
        let first = monitor.update(entries, reason: .poll) {}
        for _ in 0..<1000 {
            if await gate.started() { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let started = await gate.started()
        XCTAssertTrue(started)
        guard started else { first?.cancel(); return }
        XCTAssertNil(monitor.update(entries, reason: .rescan) {})
        await monitor.update(entries, reason: .manual) {}?.value
        XCTAssertEqual(monitor.report(for: 3000)?.state, .healthy)
        await gate.release()
        await first?.value
        XCTAssertEqual(monitor.report(for: 3000)?.state, .healthy)
        let calls = await gate.count()
        XCTAssertEqual(calls, 2)
    }
}

@MainActor
final class HealthCheckScheduleTests: XCTestCase {
    private let now = Date()

    private func entry(command: String = "java", container: DockerContainer? = nil) -> ServerEntry {
        ServerEntry(port: 55418, pids: [42], command: command, user: "test", addresses: ["127.0.0.1"], container: container)
    }

    private func report(_ state: HealthState, age: TimeInterval) -> HealthReport {
        HealthReport(state: state, checkedAt: now.addingTimeInterval(-age))
    }

    func testRescanPreservesNonHTTPAndManualRefreshBypassesCache() async {
        let listener = entry()
        let monitor = HealthMonitor { ports in
            [ports[0]: HealthReport(state: .nonHTTP, checkedAt: Date())]
        }
        await monitor.update([listener], reason: .poll) {}?.value
        XCTAssertNil(monitor.update([listener], reason: .rescan) {})
        XCTAssertEqual(monitor.report(for: listener.port)?.state, .nonHTTP)
        let manual = monitor.update([listener], reason: .manual) {}
        XCTAssertNotNil(manual)
        await manual?.value
        for command in ["postgres", "rapportd"] {
            XCTAssertNil(monitor.update([entry(command: command)], reason: .manual) {})
        }
    }

    func testDisablingChecksClearsReportsAndForcesFreshReadingOnEnable() async {
        let monitor = HealthMonitor { ports in
            [ports[0]: HealthReport(state: .hung, checkedAt: Date())]
        }
        await monitor.update([entry()], reason: .poll) {}?.value
        XCTAssertEqual(monitor.report(for: 55418)?.state, .hung)
        XCTAssertNil(monitor.update([entry()], reason: .manual, enabled: false) {})
        XCTAssertNil(monitor.report(for: 55418))
        let resumed = monitor.update([entry()], reason: .poll) {}
        XCTAssertNotNil(resumed)
        await resumed?.value
    }

    func testRemovedListenerCannotPublishAnOutstandingResult() async {
        let monitor = HealthMonitor { ports in
            [ports[0]: HealthReport(state: .hung, checkedAt: Date())]
        }
        let pending = monitor.update([entry()], reason: .poll) {
            XCTFail("Removed listener published a result")
        }
        XCTAssertNotNil(pending)
        XCTAssertNil(monitor.update([], reason: .rescan) {})
        await pending?.value
        XCTAssertNil(monitor.report(for: 55418))
    }

    func testSharedPortTracksTheWholePIDSetAcrossScans() async {
        let first = entry()
        let second = ServerEntry(port: first.port, pids: [43], command: "java", user: "test", addresses: ["::1"])
        let monitor = HealthMonitor { ports in
            XCTAssertEqual(ports, [55418])
            return [55418: HealthReport(state: .nonHTTP, checkedAt: Date())]
        }
        await monitor.update([first, second], reason: .poll) {}?.value
        XCTAssertNil(monitor.update([second, first], reason: .rescan) {})
        let changed = monitor.update([second], reason: .rescan) {}
        XCTAssertNotNil(changed)
        XCTAssertNil(monitor.report(for: first.port))
        await changed?.value
        XCTAssertEqual(monitor.report(for: first.port)?.state, .nonHTTP)
        XCTAssertNil(monitor.update([], reason: .poll) {})
        XCTAssertNil(monitor.report(for: first.port))
        XCTAssertNil(monitor.update([second], reason: .manual, enabled: false) {})
        let returned = monitor.update([second], reason: .poll) {}
        XCTAssertNotNil(returned)
        await returned?.value
    }

    func testDockerReplacementInvalidatesHealthWithSameBackendPID() async {
        func docker(_ id: String) -> ServerEntry {
            entry(command: "com.docker.backend", container: DockerContainer(
                id: id, name: "api", image: "api:dev", composeProject: nil, composeService: nil,
                workingDirectory: nil, hostPort: 55418, containerPort: 80
            ))
        }
        let monitor = HealthMonitor { ports in
            [ports[0]: HealthReport(state: .healthy, pageTitle: "API", checkedAt: Date())]
        }
        await monitor.update([docker("a")], reason: .poll) {}?.value
        XCTAssertEqual(monitor.report(for: 55418)?.pageTitle, "API")
        XCTAssertNil(monitor.update([docker("a")], reason: .poll) {})
        let replacement = monitor.update([docker("b")], reason: .poll) {}
        XCTAssertNil(monitor.report(for: 55418))
        XCTAssertNotNil(replacement)
        await replacement?.value
        XCTAssertTrue(HealthMonitor.needsHealthCheck(entry(command: "com.docker.backend"), report: report(.nonHTTP, age: 60), now: now))
    }

    func testPortWithoutAReportIsChecked() {
        XCTAssertTrue(HealthMonitor.needsHealthCheck(entry(), report: nil, now: now))
    }

    func testNonHTTPPortIsNotCheckedAgain() {
        XCTAssertFalse(HealthMonitor.needsHealthCheck(entry(), report: report(.nonHTTP, age: 3600), now: now))
    }

    func testOtherResultsAreCheckedAgainOnceStale() {
        for state in [HealthState.healthy, .hung, .refused] {
            XCTAssertFalse(HealthMonitor.needsHealthCheck(entry(), report: report(state, age: 59), now: now), "\(state)")
            XCTAssertTrue(HealthMonitor.needsHealthCheck(entry(), report: report(state, age: 60), now: now), "\(state)")
        }
    }

    func testNonHTTPContainerIsCheckedAgainOnceStale() {
        let docker = entry(command: "com.docker.backend", container: DockerContainer(
            id: "abc", name: "api", image: "api:dev", composeProject: nil, composeService: nil,
            workingDirectory: nil, hostPort: 55418, containerPort: 80
        ))
        XCTAssertFalse(HealthMonitor.needsHealthCheck(docker, report: report(.nonHTTP, age: 59), now: now))
        XCTAssertTrue(HealthMonitor.needsHealthCheck(docker, report: report(.nonHTTP, age: 60), now: now))
    }

    func testSystemAndDatabasePortsAreNeverChecked() {
        XCTAssertFalse(HealthMonitor.needsHealthCheck(entry(command: "rapportd"), report: nil, now: now))
        XCTAssertFalse(HealthMonitor.needsHealthCheck(entry(command: "postgres"), report: nil, now: now))
    }
}

@MainActor
final class TunnelServiceTests: XCTestCase {
    func testStartAndStopWithLocalFixture() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("cloudflared")
        try "#!/bin/sh\necho 'https://fixture-test.trycloudflare.com'\nexec /bin/sleep 60\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let service = TunnelService(executablePath: script.path, recordsOwnership: false)
        let url = try await service.start(port: 12345, timeout: 3)
        XCTAssertEqual(url, "https://fixture-test.trycloudflare.com")
        await service.stop(port: 12345)
        let stopped = await service.url(for: 12345)
        XCTAssertNil(stopped)
    }

    func testOldTimeoutDoesNotCancelReplacement() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("cloudflared")
        func writeScript(_ text: String) throws {
            try text.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        }
        try writeScript("#!/bin/sh\necho 'https://first-test.trycloudflare.com'\nexec /bin/sleep 60\n")
        let service = TunnelService(executablePath: script.path, recordsOwnership: false)
        _ = try await service.start(port: 12347, timeout: 1.5)
        await service.stop(port: 12347)
        try writeScript("#!/bin/sh\n/bin/sleep 2\necho 'https://second-test.trycloudflare.com'\nexec /bin/sleep 60\n")
        do {
            let url = try await service.start(port: 12347, timeout: 5)
            XCTAssertEqual(url, "https://second-test.trycloudflare.com")
            await service.stop(port: 12347)
        } catch {
            await service.stop(port: 12347)
            throw error
        }
    }

    func testReportsCloudflaredFailure() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("cloudflared")
        try "#!/bin/sh\necho 'failed to start fixture'\nexit 1\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let service = TunnelService(executablePath: script.path, recordsOwnership: false)
        do {
            _ = try await service.start(port: 12346, timeout: 3)
            XCTFail("Expected failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("failed to start fixture"))
        }
        await service.stop(port: 12346)
    }
}

@MainActor
final class TunnelOwnershipTests: XCTestCase {
    func testCleanupOnlySignalsMatchingTunnelOfGoneOwner() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        defer { if process.isRunning { process.terminate() }; process.waitUntilExit() }
        let owner = try XCTUnwrap(TunnelOwnership.identity(getpid()))
        let tunnel = try XCTUnwrap(TunnelOwnership.identity(process.processIdentifier))
        let file = dir.appendingPathComponent("record.json")
        func write(_ record: TunnelOwnership.Record) throws {
            try JSONEncoder().encode(record).write(to: file)
        }
        try write(.init(owner: owner, tunnel: tunnel))
        TunnelOwnership.cleanOrphans(in: dir)
        XCTAssertTrue(process.isRunning)
        let goneOwner = TunnelOwnership.Identity(pid: owner.pid, seconds: owner.seconds, microseconds: owner.microseconds &+ 1)
        let otherTunnel = TunnelOwnership.Identity(pid: tunnel.pid, seconds: tunnel.seconds, microseconds: tunnel.microseconds &+ 1)
        try write(.init(owner: goneOwner, tunnel: otherTunnel))
        TunnelOwnership.cleanOrphans(in: dir)
        XCTAssertTrue(process.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try write(.init(owner: goneOwner, tunnel: tunnel))
        TunnelOwnership.cleanOrphans(in: dir)
        for _ in 0..<100 where process.isRunning { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertFalse(process.isRunning)
        if !process.isRunning {
            XCTAssertEqual(process.terminationReason, .uncaughtSignal)
            XCTAssertEqual(process.terminationStatus, SIGTERM)
        }
    }
}

private final class ScanRace: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    let releaseFirst = DispatchSemaphore(value: 0)

    func hasStarted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return count > 0
    }

    func scan() -> [ServerEntry] {
        lock.lock()
        count += 1
        let invocation = count
        lock.unlock()
        if invocation == 1 {
            _ = releaseFirst.wait(timeout: .now() + 5)
        }
        return [ServerEntry(port: invocation == 1 ? 1111 : 2222, pids: [], command: "launchd", user: "test", addresses: ["127.0.0.1"])]
    }
}

@MainActor
final class RefreshOrderingTests: XCTestCase {
    func testRescanRetainsManualCheckAndDisablingClearsVisibleIssues() async throws {
        let race = ScanRace()
        defer { race.releaseFirst.signal() }
        let listener = ServerEntry(port: 3000, pids: [], command: "node", user: "test", addresses: ["127.0.0.1"])
        let monitor = HealthMonitor { ports in
            [ports[0]: HealthReport(state: .hung, checkedAt: Date())]
        }
        await monitor.update([listener], reason: .poll) {}?.value
        let original = monitor.report(for: listener.port)?.checkedAt
        let store = ServerStore(scan: {
            _ = race.scan()
            return [listener]
        }, healthMonitor: monitor, useSnapshots: false, observeSystem: false)
        let previous = UserDefaults.standard.object(forKey: "healthProbeEnabled")
        defer { UserDefaults.standard.set(previous, forKey: "healthProbeEnabled") }
        store.healthProbeEnabled = true
        store.refresh(.manual)
        for _ in 0..<2000 {
            if race.hasStarted() { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(race.hasStarted())
        store.refresh(.rescan)
        for _ in 0..<1000 {
            if let date = store.entries.first?.health?.checkedAt, date != original { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertNotEqual(store.entries.first?.health?.checkedAt, original)
        XCTAssertEqual(store.entries.first?.health?.state, .hung)
        XCTAssertFalse(store.issues.isEmpty)
        store.healthProbeEnabled = false
        XCTAssertNil(store.entries.first?.health)
        XCTAssertTrue(store.issues.isEmpty)
        XCTAssertNil(monitor.report(for: listener.port))
    }

    func testCancelledSlowScanCannotOverwriteNewerRefresh() async throws {
        let race = ScanRace()
        let store = ServerStore(scan: { race.scan() }, useSnapshots: false, observeSystem: false)
        defer { race.releaseFirst.signal() }
        store.refresh()
        var started = false
        for _ in 0..<2000 {
            if race.hasStarted() { started = true; break }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(started)
        guard started else { return }
        store.refresh(.manual)
        for _ in 0..<2000 {
            if store.entries.first?.port == 2222 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(store.entries.first?.port, 2222)
        race.releaseFirst.signal()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(store.entries.first?.port, 2222)
    }
}
