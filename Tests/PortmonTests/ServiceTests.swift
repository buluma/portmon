import XCTest
import Foundation
import Darwin
@testable import PortmonCore
@testable import PortmonApp

private actor ProbeGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private let limit: Int

    init(blocking limit: Int = 1) { self.limit = limit }
    private var calls = 0

    func run(_ port: Int) async -> HealthReport {
        calls += 1
        if calls <= limit {
            await withCheckedContinuation { continuations.append($0) }
            return HealthReport(state: .hung)
        }
        return HealthReport(state: .healthy)
    }

    func started() -> Bool { continuations.count == limit }
    func release() {
        for continuation in continuations { continuation.resume() }
        continuations.removeAll()
    }
    func count() -> Int { calls }
}

private actor Replies {
    private var queue: [HealthReport]
    init(_ queue: [HealthReport]) { self.queue = queue }
    /// Repeats the last reply once the rest are used.
    func next() -> HealthReport { queue.count > 1 ? queue.removeFirst() : queue[0] }
}

/// Answers every connection on one loopback address with fixed bytes.
private final class LoopbackFixture: @unchecked Sendable {
    let port: Int
    private let lock = NSLock()
    private var descriptor: Int32

    init(family: Int32, port requested: Int = 0, reply: String) throws {
        let listener = socket(family, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var storage = sockaddr_storage()
        let isIPv6 = family == AF_INET6
        var length = socklen_t(isIPv6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &storage) { pointer -> Bool in
            if isIPv6 {
                pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    $0.pointee.sin6_len = UInt8(length)
                    $0.pointee.sin6_family = sa_family_t(AF_INET6)
                    $0.pointee.sin6_port = in_port_t(requested).bigEndian
                    $0.pointee.sin6_addr = in6addr_loopback
                }
            } else {
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee.sin_len = UInt8(length)
                    $0.pointee.sin_family = sa_family_t(AF_INET)
                    $0.pointee.sin_port = in_port_t(requested).bigEndian
                    $0.pointee.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
                }
            }
            return pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 16) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        guard bound else {
            close(listener)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // The port sits at the same offset in both address families.
        port = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { Int(in_port_t(bigEndian: $0.pointee.sin_port)) }
        }
        descriptor = listener
        Thread.detachNewThread {
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                var enabled: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
                var buffer = [UInt8](repeating: 0, count: 2048)
                _ = recv(client, &buffer, buffer.count, 0)
                let bytes = Array(reply.utf8)
                _ = send(client, bytes, bytes.count, 0)
                close(client)
            }
        }
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard descriptor >= 0 else { return }
        shutdown(descriptor, SHUT_RDWR)
        close(descriptor)
        descriptor = -1
    }
}

@MainActor
final class HealthMonitorOrderingTests: XCTestCase {
    func testLargeRefreshPublishesOnceAfterAllBatches() async {
        let gate = ProbeGate(blocking: 8)
        let monitor = HealthMonitor { port in
            _ = await gate.run(port)
            return HealthReport(state: .healthy)
        }
        let entries = (3000..<3017).map {
            ServerEntry(port: $0, pids: [42], command: "node", user: "test", addresses: ["127.0.0.1"])
        }
        var publications = 0
        let task = monitor.update(entries, reason: .poll) { publications += 1 }
        for _ in 0..<1000 {
            if await gate.started() { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let active = await gate.count()
        XCTAssertEqual(active, 8)
        await gate.release()
        await task?.value
        XCTAssertEqual(publications, 1)
        for entry in entries {
            XCTAssertEqual(monitor.report(for: entry.port)?.state, .healthy)
        }
    }

    func testOverlappingRefreshesShareEightProbeSlots() async throws {
        let gate = ProbeGate(blocking: 8)
        let monitor = HealthMonitor { await gate.run($0) }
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
        let manual = monitor.update(entries, reason: .manual) {}
        XCTAssertNil(monitor.update(entries, reason: .manual) {})
        try await Task.sleep(for: .milliseconds(50))
        let blocked = await gate.count()
        XCTAssertEqual(blocked, 8)
        await gate.release()
        await first?.value
        await manual?.value
        let calls = await gate.count()
        XCTAssertEqual(calls, 16)
        for entry in entries {
            XCTAssertEqual(monitor.report(for: entry.port)?.state, .healthy)
        }
    }

    func testSlowPortDoesNotBlockNinthPortOrRestartManualRefresh() async throws {
        let gate = ProbeGate()
        let monitor = HealthMonitor { port in
            port == 3000 ? await gate.run(port) : HealthReport(state: .healthy, checkedAt: Date())
        }
        let entries = (3000...3008).map {
            ServerEntry(port: $0, pids: [42], command: "node", user: "test", addresses: ["127.0.0.1"])
        }
        var publications = 0
        let first = monitor.update(entries, reason: .manual) { publications += 1 }
        for _ in 0..<500 {
            if await gate.started(), monitor.report(for: 3008) != nil { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(monitor.report(for: 3008)?.state, .healthy)
        XCTAssertEqual(publications, 0)
        let before = monitor.report(for: 3008)?.checkedAt
        let second = monitor.update(entries, reason: .manual) { publications += 1 }
        XCTAssertNotNil(second)
        await second?.value
        XCTAssertNotEqual(monitor.report(for: 3008)?.checkedAt, before)
        XCTAssertEqual(publications, 1)
        let slowCalls = await gate.count()
        XCTAssertEqual(slowCalls, 1)
        await gate.release()
        await first?.value
        XCTAssertEqual(publications, 2)
        XCTAssertEqual(monitor.report(for: 3000)?.state, .hung)
    }

    func testInvalidationWhileProbeIsRunningDoesNotRestoreStaleCache() async {
        let gate = ProbeGate()
        let monitor = HealthMonitor { await gate.run($0) }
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
        let monitor = HealthMonitor { _ in HealthReport(state: .nonHTTP, checkedAt: Date()) }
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
        let monitor = HealthMonitor { _ in HealthReport(state: .hung, checkedAt: Date()) }
        await monitor.update([entry()], reason: .poll) {}?.value
        XCTAssertEqual(monitor.report(for: 55418)?.state, .hung)
        XCTAssertNil(monitor.update([entry()], reason: .manual, enabled: false) {})
        XCTAssertNil(monitor.report(for: 55418))
        let resumed = monitor.update([entry()], reason: .poll) {}
        XCTAssertNotNil(resumed)
        await resumed?.value
    }

    func testRemovedListenerCannotPublishAnOutstandingResult() async {
        let monitor = HealthMonitor { _ in HealthReport(state: .hung, checkedAt: Date()) }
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
        let monitor = HealthMonitor { port in
            XCTAssertEqual(port, 55418)
            return HealthReport(state: .nonHTTP, checkedAt: Date())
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

    private func dockerEntry(_ image: String, port: Int) -> ServerEntry {
        let container = DockerContainer(
            id: "service", name: "service", image: image, composeProject: nil, composeService: nil,
            workingDirectory: nil, hostPort: 55418, containerPort: port
        )
        return ServerEntry(port: 55418, pids: [84], command: "com.docker.backend", user: "test", addresses: ["*"], container: container)
    }

    func testDatabaseHTTPAndNativePortsUseContainerMapping() {
        for (image, port) in [("elasticsearch:8", 9200), ("clickhouse/clickhouse-server", 8123),
                              ("clickhouse:24", 8123), ("influxdb", 8086), ("cockroachdb/cockroach", 8080), ("surrealdb", 8000),
                              ("postgres-exporter", 5432)] {
            let row = dockerEntry(image, port: port)
            XCTAssertTrue(HealthMonitor.needsHealthCheck(row, report: nil, now: now), image)
            XCTAssertTrue(HealthMonitor.needsHealthCheck(row, report: report(.healthy, age: 1), now: now, manual: true), image)
        }
        for (image, port) in [("elasticsearch:8", 9300), ("clickhouse-server", 9000), ("cockroach", 26257),
                              ("bitnami/postgresql:16", 5432), ("bitnami/mongodb", 27017), ("postgis/postgis", 5432),
                              ("timescale/timescaledb", 5432), ("pgvector/pgvector:pg16", 5432),
                              ("percona", 3306), ("valkey/valkey", 6379), ("mysql/mysql-server:8.0", 3306),
                              ("mongodb/mongodb-community-server", 27017), ("timescale/timescaledb-ha:pg16", 5432),
                              ("percona/percona-server", 3306), ("redis/redis-stack-server", 6379), ("clickhouse:24", 9000)] {
            let row = dockerEntry(image, port: port)
            XCTAssertFalse(HealthMonitor.needsHealthCheck(row, report: nil, now: now), image)
            XCTAssertFalse(HealthMonitor.needsHealthCheck(row, report: nil, now: now, manual: true), image)
        }
    }

    func testDatabaseExclusionDoesNotSuppressSharedDevServer() async {
        let db = dockerEntry("postgres", port: 5432)
        let node = entry(command: "node")
        var missing = ServerEntry(port: db.port, pids: db.pids, command: db.command, user: "test", addresses: ["*"])
        missing.containerLookupFailed = true
        let monitor = HealthMonitor { _ in HealthReport(state: .healthy, checkedAt: Date()) }
        await monitor.update([db, node], reason: .poll) {}?.value
        XCTAssertEqual(monitor.report(for: db.port)?.state, .healthy)
        XCTAssertNil(monitor.update([db, node], reason: .poll) {})
        let explicit = monitor.update([db, node], reason: .manual, isIgnored: { $0.container != nil }) {}
        XCTAssertNotNil(explicit)
        await explicit?.value
        XCTAssertNil(monitor.update([missing, node], reason: .manual, isIgnored: { $0.command == "node" }) {})
        XCTAssertNil(monitor.update([missing], reason: .manual) {})
    }

    func testUnignoreDoesNotRepublishCachedHungReport() async {
        let listener = entry(command: "node")
        let monitor = HealthMonitor { _ in HealthReport(state: .hung, checkedAt: Date()) }
        await monitor.update([listener], reason: .poll) {}?.value
        XCTAssertEqual(monitor.report(for: listener.port)?.state, .hung)
        XCTAssertNil(monitor.update([listener], reason: .rescan, isIgnored: { _ in true }) {})
        XCTAssertNil(monitor.report(for: listener.port))
        let resumed = monitor.update([listener], reason: .rescan) {}
        XCTAssertNotNil(resumed)
        XCTAssertNil(monitor.report(for: listener.port))
        await resumed?.value
    }

    func testDatabaseImagesAreExcludedEvenOnManualRefresh() {
        for image in ["postgres:16", "registry:5000/library/mysql@sha256:abc", "redis:alpine", "mongo"] {
            let database = entry(command: "com.docker.backend", container: DockerContainer(
                id: "db", name: "db", image: image, composeProject: nil, composeService: nil,
                workingDirectory: nil, hostPort: 55418, containerPort: nil
            ))
            XCTAssertFalse(HealthMonitor.needsHealthCheck(database, report: nil, now: now), image)
            XCTAssertFalse(HealthMonitor.needsHealthCheck(database, report: report(.nonHTTP, age: 60), now: now, manual: true), image)
        }
    }

    func testDatabaseExclusionSurvivesMissingMetadataUntilReplacement() async {
        let monitor = HealthMonitor { _ in HealthReport(state: .healthy) }
        func container(_ id: String, image: String) -> ServerEntry {
            entry(command: "com.docker.backend", container: DockerContainer(
                id: id, name: "service", image: image, composeProject: nil, composeService: nil,
                workingDirectory: nil, hostPort: 55418, containerPort: nil
            ))
        }
        XCTAssertNil(monitor.update([container("db", image: "postgres:16")], reason: .poll) {})
        var missing = entry(command: "com.docker.backend")
        missing.containerLookupFailed = true
        XCTAssertNil(monitor.update([missing], reason: .manual) {})
        let replacement = monitor.update([container("metrics", image: "postgres-exporter:1")], reason: .poll) {}
        XCTAssertNotNil(replacement)
        await replacement?.value
        XCTAssertEqual(monitor.report(for: 55418)?.state, .healthy)
    }

    func testDockerReplacementInvalidatesHealthWithSameBackendPID() async {
        func docker(_ id: String) -> ServerEntry {
            entry(command: "com.docker.backend", container: DockerContainer(
                id: id, name: "api", image: "api:dev", composeProject: nil, composeService: nil,
                workingDirectory: nil, hostPort: 55418, containerPort: 80
            ))
        }
        let monitor = HealthMonitor { _ in HealthReport(state: .healthy, pageTitle: "API", checkedAt: Date()) }
        await monitor.update([docker("a")], reason: .poll) {}?.value
        XCTAssertEqual(monitor.report(for: 55418)?.pageTitle, "API")
        XCTAssertNil(monitor.update([docker("a")], reason: .poll) {})
        var missing = entry(command: "com.docker.backend")
        missing.containerLookupFailed = true
        XCTAssertNil(monitor.update([missing], reason: .poll) {})
        XCTAssertEqual(monitor.report(for: 55418)?.pageTitle, "API")
        XCTAssertNil(monitor.update([docker("a")], reason: .poll) {})
        XCTAssertNil(monitor.update([missing], reason: .poll) {})
        let replacement = monitor.update([docker("b")], reason: .poll) {}
        XCTAssertNil(monitor.report(for: 55418))
        XCTAssertNotNil(replacement)
        await replacement?.value
        XCTAssertTrue(HealthMonitor.needsHealthCheck(entry(command: "com.docker.backend"), report: report(.nonHTTP, age: 60), now: now))
    }

    func testSilentCloseGetsOnlyOneRetryAfterAMinute() async {
        let listener = entry(command: "node")
        let monitor = HealthMonitor { _ in
            var report = HealthReport(state: .nonHTTP, checkedAt: Date().addingTimeInterval(-61))
            report.retryAfterClose = true
            return report
        }
        var recent = report(.nonHTTP, age: 59)
        recent.retryAfterClose = true
        XCTAssertFalse(HealthMonitor.needsHealthCheck(listener, report: recent, now: now))
        await monitor.update([listener], reason: .poll) {}?.value
        let retry = monitor.update([listener], reason: .poll) {}
        XCTAssertNotNil(retry)
        await retry?.value
        XCTAssertNil(monitor.update([listener], reason: .poll) {})
        XCTAssertNotNil(monitor.report(for: listener.port))
    }

    private func silentClose() -> HealthReport {
        var report = HealthReport(state: .nonHTTP, checkedAt: Date().addingTimeInterval(-61))
        report.retryAfterClose = true
        return report
    }

    func testManualRefreshDoesNotUseUpTheStartupRetry() async {
        let listener = entry(command: "node")
        let closed = silentClose()
        let monitor = HealthMonitor { _ in closed }
        await monitor.update([listener], reason: .poll) {}?.value
        await monitor.update([listener], reason: .manual) {}?.value
        let retry = monitor.update([listener], reason: .poll) {}
        XCTAssertNotNil(retry)
        await retry?.value
        XCTAssertNil(monitor.update([listener], reason: .poll) {})
        await monitor.update([listener], reason: .manual) {}?.value
        XCTAssertNil(monitor.update([listener], reason: .poll) {}, "A used retry must stay used")
    }

    func testSilentCloseAfterAnotherReadingIsRetried() async {
        for state in [HealthState.healthy, .hung, .refused] {
            let listener = entry(command: "node")
            let replies = Replies([HealthReport(state: state, checkedAt: Date().addingTimeInterval(-61)), silentClose()])
            let monitor = HealthMonitor { _ in await replies.next() }
            await monitor.update([listener], reason: .poll) {}?.value
            await monitor.update([listener], reason: .poll) {}?.value
            XCTAssertEqual(monitor.report(for: listener.port)?.state, .nonHTTP)
            let retry = monitor.update([listener], reason: .poll) {}
            XCTAssertNotNil(retry, "\(state)")
            await retry?.value
            XCTAssertNil(monitor.update([listener], reason: .poll) {}, "\(state)")
        }
    }

    func testUnmappedContainerDoesNotInheritDatabaseStatus() async {
        let monitor = HealthMonitor { _ in HealthReport(state: .healthy, checkedAt: Date()) }
        XCTAssertNil(monitor.update([dockerEntry("clickhouse/clickhouse-server", port: 9000)], reason: .poll) {})
        // docker ps answered, but gave no mapping for this port.
        let unmapped = ServerEntry(port: 55418, pids: [84], command: "com.docker.backend", user: "test", addresses: ["*"])
        let check = monitor.update([unmapped], reason: .poll) {}
        XCTAssertNotNil(check)
        await check?.value
        XCTAssertEqual(monitor.report(for: unmapped)?.state, .healthy)
    }

    func testDatabaseRowsReportNonHTTPWithoutBeingProbed() async {
        let monitor = HealthMonitor { _ in HealthReport(state: .healthy, checkedAt: Date()) }
        let database = dockerEntry("postgres:16", port: 5432)
        let node = entry(command: "node")
        XCTAssertNil(monitor.update([database], reason: .manual) {})
        XCTAssertEqual(monitor.report(for: database)?.state, .nonHTTP)
        XCTAssertNil(monitor.report(for: database)?.checkedAt, "Nothing was checked")
        XCTAssertEqual(monitor.report(for: entry(command: "postgres"))?.state, .nonHTTP)
        XCTAssertNil(monitor.report(for: entry(command: "rapportd")))

        await monitor.update([database, node], reason: .poll) {}?.value
        XCTAssertEqual(monitor.report(for: database)?.state, .nonHTTP)
        XCTAssertEqual(monitor.report(for: node)?.state, .healthy)

        var missing = ServerEntry(port: 55418, pids: [84], command: "com.docker.backend", user: "test", addresses: ["*"])
        missing.containerLookupFailed = true
        XCTAssertNil(monitor.update([missing], reason: .poll) {})
        XCTAssertEqual(monitor.report(for: missing)?.state, .nonHTTP)
    }

    func testNativeDatabasesAreCheckedOnTheirHTTPPorts() {
        func native(_ command: String, _ port: Int) -> ServerEntry {
            ServerEntry(port: port, pids: [42], command: command, user: "test", addresses: ["127.0.0.1"])
        }
        for (command, port) in [("influxd", 8086), ("clickhouse", 8123), ("cockroach", 8080), ("surreal", 8000), ("elasticsearch", 9200)] {
            XCTAssertTrue(HealthMonitor.needsHealthCheck(native(command, port), report: nil, now: now), command)
        }
        for (command, port) in [("clickhouse", 9000), ("cockroach", 26257), ("elasticsearch", 9300), ("mysqld", 3306), ("redis-server", 6379)] {
            XCTAssertFalse(HealthMonitor.needsHealthCheck(native(command, port), report: nil, now: now, manual: true), command)
        }
    }

    func testProbeUsesTheEligibleRowsOwnLoopback() async throws {
        let database = try LoopbackFixture(family: AF_INET, reply: "E not http")
        defer { database.stop() }
        let web = try LoopbackFixture(family: AF_INET6, port: database.port, reply: "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
        defer { web.stop() }
        let container = DockerContainer(
            id: "db", name: "db", image: "postgres:16", composeProject: nil, composeService: nil,
            workingDirectory: nil, hostPort: database.port, containerPort: 5432
        )
        let postgres = ServerEntry(port: database.port, pids: [84], command: "com.docker.backend", user: "test", addresses: ["*"], container: container)
        let vite = ServerEntry(port: database.port, pids: [42], command: "node", user: "test", addresses: ["[::1]"])
        let monitor = HealthMonitor()
        await monitor.update([postgres, vite], reason: .poll) {}?.value
        XCTAssertEqual(monitor.report(for: vite)?.state, .healthy)
        XCTAssertEqual(monitor.report(for: vite)?.statusCode, 204)

        // The reverse: a server on 127.0.0.1 must not borrow the answer on ::1.
        let v4Only = await HealthProbe().probe(port: database.port, addresses: ["127.0.0.1"])
        XCTAssertEqual(v4Only.state, .nonHTTP)
        database.stop()
        let refused = await HealthProbe().probe(port: database.port, addresses: ["127.0.0.1"])
        XCTAssertEqual(refused.state, .refused)
        let wildcard = await HealthProbe().probe(port: database.port, addresses: ["*"])
        XCTAssertEqual(wildcard.state, .healthy)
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

@MainActor
final class DockerBackendKillTests: XCTestCase {
    private func startProcess() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        return process
    }

    private func entry(_ port: Int, _ process: Process, command: String) -> ServerEntry {
        ServerEntry(port: port, pids: [process.processIdentifier], command: command, user: "test", addresses: ["*"])
    }

    private func stops(_ process: Process) async throws -> Bool {
        for _ in 0..<100 where process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        return !process.isRunning
    }

    func testUnidentifiedContainerNeverSignalsDocker() async throws {
        let docker = try startProcess()
        defer { docker.terminate() }
        let store = ServerStore(scan: { [] }, useSnapshots: false, observeSystem: false)
        let row = ServerRowModel(entry: entry(9000, docker, command: "com.docker.backend"), related: [])

        store.kill(row)
        XCTAssertEqual(store.actionMessage, "Couldn't identify the container on this port.")
        store.actionMessage = nil
        store.kill(rows: [row])
        XCTAssertNotNil(store.actionMessage)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(docker.isRunning)
    }

    func testRestartingAContainerAsksDockerAndNeverSignalsIt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try #"{"scripts":{"dev":"vite"}}"#.write(to: dir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        let docker = try startProcess()
        defer { docker.terminate() }
        let container = DockerContainer(
            // Matches nothing, so the real docker CLI refuses it wherever this runs.
            id: "portmon-test-no-such-container", name: "web", image: "node:22", composeProject: "shop", composeService: "web",
            workingDirectory: dir.path, hostPort: 3000, containerPort: 3000
        )
        let row = ServerRowModel(entry: ServerEntry(
            port: 3000, pids: [docker.processIdentifier], command: "com.docker.backend", user: "test",
            addresses: ["*"], container: container
        ), related: [])
        let store = ServerStore(scan: { [] }, useSnapshots: false, observeSystem: false)

        XCTAssertNotNil(AppLauncher.devCommand(for: dir.path))
        XCTAssertEqual(row.killablePIDs, [])
        XCTAssertTrue(store.canRestart(row))
        // Going further with a live pid would stop it and open a terminal.
        guard row.killablePIDs.isEmpty else { return }
        store.restart(row)
        for _ in 0..<500 where store.actionMessage == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.actionMessage, "Could not restart the container.")
        XCTAssertTrue(docker.isRunning)
    }

    func testBulkKillSkipsDockerAndStopsTheRest() async throws {
        let docker = try startProcess()
        let node = try startProcess()
        let sibling = try startProcess()
        defer { for process in [docker, node, sibling] { process.terminate() } }
        let store = ServerStore(scan: { [] }, useSnapshots: false, observeSystem: false)

        // Rows fold by project, so Docker can also sit behind another row's primary port.
        store.kill(rows: [
            ServerRowModel(entry: entry(3000, node, command: "node"), related: []),
            ServerRowModel(entry: entry(3001, sibling, command: "node"), related: [entry(9000, docker, command: "com.docker.backend")])
        ])

        let nodeStopped = try await stops(node)
        let siblingStopped = try await stops(sibling)
        XCTAssertTrue(nodeStopped)
        XCTAssertTrue(siblingStopped)
        XCTAssertTrue(docker.isRunning)
        XCTAssertNotNil(store.actionMessage)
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
    func testIgnoringAPortWhileQueuedPreventsTheRequest() async throws {
        let gate = ProbeGate(blocking: 8)
        let monitor = HealthMonitor { await gate.run($0) }
        let busy = (51000..<51008).map {
            ServerEntry(port: $0, pids: [], command: "node", user: "test", addresses: ["127.0.0.1"])
        }
        let listener = ServerEntry(port: 59103, pids: [], command: "node", user: "test", addresses: ["127.0.0.1"])
        let previous = UserDefaults.standard.object(forKey: "ignoredPorts")
        defer { UserDefaults.standard.set(previous, forKey: "ignoredPorts") }
        let first = monitor.update(busy, reason: .poll) {}
        for _ in 0..<1000 {
            if await gate.started() { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let store = ServerStore(scan: { busy + [listener] }, healthMonitor: monitor, useSnapshots: false, observeSystem: false)
        store.refresh()
        for _ in 0..<1000 {
            if store.lastScan != nil { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(store.entries.count, 9)
        store.ignorePort(listener)
        await gate.release()
        await first?.value
        try await Task.sleep(for: .milliseconds(50))
        let calls = await gate.count()
        XCTAssertEqual(calls, 8)
        XCTAssertNil(monitor.report(for: listener.port))
    }

    func testIgnoredListenerIsTrackedWithoutProbingOnRefresh() async throws {
        let listener = ServerEntry(port: 59103, pids: [], command: "node", user: "test", addresses: ["127.0.0.1"])
        let previous = UserDefaults.standard.object(forKey: "ignoredPorts")
        defer { UserDefaults.standard.set(previous, forKey: "ignoredPorts") }
        let monitor = HealthMonitor { _ in
            XCTFail("Ignored listener was probed")
            return HealthReport(state: .unknown)
        }
        let store = ServerStore(scan: { [listener] }, healthMonitor: monitor, useSnapshots: false, observeSystem: false)
        store.ignorePort(listener)
        store.refresh(.manual)
        for _ in 0..<1000 {
            if store.lastScan != nil { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(store.entries.first?.port, listener.port)
        XCTAssertTrue(store.candidateEntries.isEmpty)
        try await Task.sleep(for: .milliseconds(50))
    }

    func testRescanRetainsManualCheckAndDisablingClearsVisibleIssues() async throws {
        let race = ScanRace()
        defer { race.releaseFirst.signal() }
        let listener = ServerEntry(port: 3000, pids: [], command: "node", user: "test", addresses: ["127.0.0.1"])
        let monitor = HealthMonitor { _ in HealthReport(state: .hung, checkedAt: Date()) }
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
