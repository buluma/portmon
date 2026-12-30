import Foundation
import PortmonCore

enum RefreshReason {
    case poll
    case rescan
    case manual
}

/// Conflicting rows share a loopback probe. A Docker backend can keep its PID
/// while a different container takes over the same port.
private struct ListenerIdentity: Equatable {
    let port: Int
    let pids: Set<Int32>
    let containerIDs: Set<String>
    let backendPIDs: Set<Int32>
    let nativeDatabase: Bool
}

/// Reconcile and accept results on the store's actor so a scan cannot change
/// ownership between checking a result and publishing it.
@MainActor
final class HealthMonitor {
    private struct Request: Equatable {
        let token = UUID()
        let manual: Bool
    }

    private let probe: (@Sendable (Int) async -> HealthReport)?
    private var listeners: [Int: ListenerIdentity] = [:]
    private var reports: [Int: HealthReport] = [:]
    private var pending: [Int: Request] = [:]

    // Eight keeps a full list quick without opening thirty sockets to hung servers.
    // Superseded requests still occupy sockets until their network work finishes.
    private var availableSlots = 8
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(probe: (@Sendable (Int) async -> HealthReport)? = nil) {
        self.probe = probe
    }

    func report(for port: Int) -> HealthReport? {
        reports[port]
    }

    func invalidatePending() {
        pending.removeAll()
    }

    func clear() {
        invalidatePending()
        reports.removeAll()
    }

    // Match the image basename exactly so postgres-exporter and redis-commander
    // remain eligible for HTTP, even with a registry, tag or digest.
    private static let databaseImages: Set<String> = [
        "postgres", "postgresql", "postgis", "timescaledb", "pgvector", "mysql", "mariadb",
        "percona", "mongo", "mongodb", "redis", "valkey", "memcached"
    ]

    private static func isDatabaseContainer(_ entry: ServerEntry) -> Bool {
        guard let container = entry.container,
              let name = container.image.split(separator: "/").last?.prefix(while: { $0 != ":" && $0 != "@" })
        else { return false }
        // Multi-protocol images also serve HTTP. The host-side port can be remapped.
        switch name.lowercased() {
        case "elasticsearch": return container.containerPort == 9300
        case "clickhouse-server": return [9000, 9440].contains(container.containerPort ?? -1)
        case "cockroach": return container.containerPort == 26257
        default: return databaseImages.contains(name.lowercased())
        }
    }

    func canProbe(_ entry: ServerEntry) -> Bool {
        if entry.container == nil, entry.command.lowercased() == "com.docker.backend",
           listeners[entry.port]?.nativeDatabase == true { return false }
        return Self.eligible(entry)
    }

    private static func eligible(_ entry: ServerEntry) -> Bool {
        entry.kind != .system && entry.kind != .database && !isDatabaseContainer(entry)
    }

    /// A definite non-HTTP reply is final for a native process. Repeated handshakes
    /// make Gradle log errors. Docker can change what it forwards under the same PID.
    static func needsHealthCheck(_ entry: ServerEntry, report: HealthReport?, now: Date, manual: Bool = false) -> Bool {
        guard eligible(entry) else { return false }
        if manual { return true }
        if report?.state == .nonHTTP, report?.retryAfterClose != true, entry.kind != .docker, entry.command.lowercased() != "com.docker.backend" {
            return false
        }
        return now.timeIntervalSince(report?.checkedAt ?? .distantPast) >= 60
    }

    @discardableResult
    func update(
        _ entries: [ServerEntry],
        reason: RefreshReason,
        enabled: Bool = true,
        isIgnored: @escaping @MainActor (ServerEntry) -> Bool = { _ in false },
        onChange: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        let grouped = Dictionary(grouping: entries, by: \.port)
        var current: [Int: ListenerIdentity] = [:]
        for (port, rows) in grouped {
            let pids = Set(rows.flatMap(\.pids))
            let ids = Set(rows.compactMap { $0.container?.id })
            let backendPIDs = Set(rows.filter { $0.command.lowercased() == "com.docker.backend" }.flatMap(\.pids))
            let previous = listeners[port]
            // A failed docker ps leaves the backend listening. A different process
            // joining or leaving this port does not change the backend's identity.
            let missing = ids.isEmpty && !backendPIDs.isEmpty && previous?.backendPIDs == backendPIDs
            current[port] = ListenerIdentity(
                port: port, pids: pids, containerIDs: missing ? previous?.containerIDs ?? [] : ids,
                backendPIDs: backendPIDs,
                nativeDatabase: missing ? previous?.nativeDatabase == true : rows.contains(where: Self.isDatabaseContainer)
            )
        }
        for (port, identity) in listeners {
            let next = current[port]
            if next?.pids != identity.pids ||
                (!identity.containerIDs.isEmpty && next?.containerIDs != identity.containerIDs) {
                reports[port] = nil
                pending[port] = nil
            }
        }
        listeners = current
        guard enabled else {
            clear()
            return nil
        }

        let now = Date()
        let manual = reason == .manual
        let ports = grouped.compactMap { port, rows -> Int? in
            let visible = rows.filter { canProbe($0) && !isIgnored($0) }
            guard !visible.isEmpty else {
                reports[port] = nil
                pending[port] = nil
                return nil
            }
            if let request = pending[port], !manual || request.manual { return nil }
            return visible.contains {
                Self.needsHealthCheck($0, report: reports[port], now: now, manual: manual)
            } ? port : nil
        }
        guard !ports.isEmpty else { return nil }

        // Manual checks supersede polls. Repeated Refresh reuses a running manual
        // check so the slowest listener cannot starve updates to the whole list.
        let request = Request(manual: manual)
        for port in ports { pending[port] = request }
        return Task { [weak self] in
            guard let self else { return }
            let check = probe ?? HealthProbe().probe
            let changed = await withTaskGroup(of: Bool.self) { group in
                for port in ports.sorted() {
                    group.addTask {
                        await self.checkPort(port, request: request, probe: check) {
                            grouped[port]?.allSatisfy { !self.canProbe($0) || isIgnored($0) } == true
                        }
                    }
                }
                // Publish once per refresh. Each store commit also samples the CPU trace.
                var accepted = false
                for await result in group where result { accepted = true }
                return accepted
            }
            if changed && !Task.isCancelled { onChange() }
        }
    }

    private func checkPort(
        _ port: Int,
        request: Request,
        probe: @Sendable (Int) async -> HealthReport,
        isIgnored: @MainActor () -> Bool
    ) async -> Bool {
        while availableSlots == 0 {
            await withCheckedContinuation { waiting.append($0) }
        }
        defer {
            if !waiting.isEmpty { waiting.removeFirst().resume() }
        }
        guard pending[port] == request else { return false }
        defer { if pending[port] == request { pending[port] = nil } }
        guard !Task.isCancelled else { return false }
        // Ignore rules can change while a port waits behind slower listeners.
        if isIgnored() {
            reports[port] = nil
            return false
        }
        availableSlots -= 1
        var report = await probe(port)
        availableSlots += 1
        guard pending[port] == request, !Task.isCancelled else { return false }
        // Only the first observation can earn a startup retry.
        if reports[port] != nil { report.retryAfterClose = nil }
        reports[port] = report
        return true
    }
}
