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
    /// Kept by port across scans. A scan produces entries with no health, so without
    /// this the probe would run again every cycle, which is what made the list flicker.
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

    /// A database protocol is known to be non-HTTP without asking, so the row can say so
    /// and withhold Open and Share. `checkedAt` stays nil because nothing was checked.
    func report(for entry: ServerEntry) -> HealthReport? {
        if isKnownDatabase(entry) { return HealthReport(state: .nonHTTP) }
        return canProbe(entry) ? reports[entry.port] : nil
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
        "postgres", "postgresql", "postgis", "timescaledb", "timescaledb-ha", "pgvector",
        "mysql", "mysql-server", "mariadb", "percona", "percona-server",
        "mongo", "mongodb", "mongodb-community-server",
        "redis", "redis-stack-server", "valkey", "memcached"
    ]

    private static func speaksDatabaseProtocol(_ entry: ServerEntry) -> Bool {
        let product: String
        let port: Int?
        if let container = entry.container {
            guard let name = container.image.split(separator: "/").last?.prefix(while: { $0 != ":" && $0 != "@" })
            else { return false }
            product = name.lowercased()
            // The host-side port can be remapped.
            port = container.containerPort
        } else if entry.kind == .database {
            product = entry.command.lowercased()
            port = entry.port
        } else {
            return false
        }

        // These also serve HTTP, so only their own protocol's ports are excluded.
        switch product {
        case "elasticsearch": return port == 9300
        // 9004 and 9005 emulate MySQL and Postgres.
        case "clickhouse", "clickhouse-server": return [9000, 9004, 9005, 9440].contains(port ?? -1)
        case "cockroach": return port == 26257
        case "influxd", "surreal": return false
        default: return entry.container == nil || databaseImages.contains(product)
        }
    }

    private func isKnownDatabase(_ entry: ServerEntry) -> Bool {
        if entry.container == nil, entry.command.lowercased() == "com.docker.backend",
           listeners[entry.port]?.nativeDatabase == true { return true }
        return Self.speaksDatabaseProtocol(entry)
    }

    func canProbe(_ entry: ServerEntry) -> Bool {
        !isKnownDatabase(entry) && Self.eligible(entry)
    }

    private static func eligible(_ entry: ServerEntry) -> Bool {
        entry.kind != .system && !speaksDatabaseProtocol(entry)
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
            // An answer without this port is not a failure: carrying the old identity
            // over would leave a web server marked as the database it replaced.
            let missing = rows.contains { $0.containerLookupFailed == true } && ids.isEmpty
                && !backendPIDs.isEmpty && previous?.backendPIDs == backendPIDs
            current[port] = ListenerIdentity(
                port: port, pids: pids, containerIDs: missing ? previous?.containerIDs ?? [] : ids,
                backendPIDs: backendPIDs,
                nativeDatabase: missing ? previous?.nativeDatabase == true
                    : rows.contains { $0.container != nil && Self.speaksDatabaseProtocol($0) }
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
            let injected = probe
            let network = HealthProbe()
            let check: @Sendable (Int, Set<String>) async -> HealthReport = { port, addresses in
                if let injected { return await injected(port) }
                return await network.probe(port: port, addresses: addresses)
            }
            let changed = await withTaskGroup(of: Bool.self) { group in
                for port in ports.sorted() {
                    group.addTask {
                        await self.checkPort(port, request: request, probe: check) {
                            let visible = grouped[port, default: []].filter { self.canProbe($0) && !isIgnored($0) }
                            return visible.isEmpty ? nil : Set(visible.flatMap(\.addresses))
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
        probe: @Sendable (Int, Set<String>) async -> HealthReport,
        addresses: @MainActor () -> Set<String>?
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
        guard let addresses = addresses() else {
            reports[port] = nil
            return false
        }
        availableSlots -= 1
        var report = await probe(port, addresses)
        availableSlots += 1
        guard pending[port] == request, !Task.isCancelled else { return false }
        // Each run of silent closes earns one scheduled retry. A manual check in the
        // meantime leaves it owed, or refreshing during startup would make it final.
        if report.retryAfterClose == true, let owed = reports[port]?.retryAfterClose {
            report.retryAfterClose = owed && request.manual
        }
        reports[port] = report
        return true
    }
}
