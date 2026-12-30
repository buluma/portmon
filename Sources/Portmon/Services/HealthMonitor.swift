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
    let database: Bool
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
        "postgres", "mysql", "mariadb", "mongo", "redis", "memcached",
        "elasticsearch", "clickhouse-server", "influxdb", "cockroach", "surrealdb"
    ]

    private static func isDatabaseContainer(_ entry: ServerEntry) -> Bool {
        guard let image = entry.container?.image,
              let name = image.split(separator: "/").last?.prefix(while: { $0 != ":" && $0 != "@" })
        else { return false }
        return databaseImages.contains(name.lowercased())
    }

    /// A non-HTTP answer is final for the lifetime of the listener. Asking again
    /// makes Gradle log failed handshakes. Docker can change what it forwards
    /// even when container metadata is unavailable.
    static func needsHealthCheck(_ entry: ServerEntry, report: HealthReport?, now: Date, manual: Bool = false) -> Bool {
        guard entry.kind != .system, entry.kind != .database, !isDatabaseContainer(entry) else { return false }
        if manual { return true }
        if report?.state == .nonHTTP, entry.kind != .docker, entry.command.lowercased() != "com.docker.backend" {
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
            let previous = listeners[port]
            // A failed docker ps leaves the backend listening with no metadata.
            // Keep its last known identity until Docker confirms a replacement.
            if let previous, previous.pids == pids, ids.isEmpty,
               rows.contains(where: { $0.command.lowercased() == "com.docker.backend" }) {
                current[port] = previous
            } else {
                current[port] = ListenerIdentity(
                    port: port, pids: pids, containerIDs: ids,
                    database: rows.contains(where: Self.isDatabaseContainer)
                )
            }
        }
        for (port, identity) in listeners {
            let next = current[port]
            if next?.pids != identity.pids || next?.database == true ||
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
            let visible = rows.filter { !isIgnored($0) }
            guard !visible.isEmpty, current[port]?.database != true else {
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
            await withTaskGroup(of: Void.self) { group in
                for port in ports.sorted() {
                    group.addTask {
                        await self.checkPort(port, request: request, probe: check) {
                            grouped[port]?.allSatisfy { isIgnored($0) } == true
                        }
                    }
                }
            }

            // Publish once per refresh. Each store commit also samples the CPU trace.
            var changed = false
            for port in ports where pending[port] == request {
                pending[port] = nil
                changed = true
            }
            if changed && !Task.isCancelled { onChange() }
        }
    }

    private func checkPort(
        _ port: Int,
        request: Request,
        probe: @Sendable (Int) async -> HealthReport,
        isIgnored: @MainActor () -> Bool
    ) async {
        while availableSlots == 0 {
            await withCheckedContinuation { waiting.append($0) }
        }
        defer {
            if !waiting.isEmpty { waiting.removeFirst().resume() }
        }
        guard pending[port] == request, !Task.isCancelled else { return }
        // Ignore rules can change while a port waits behind slower listeners.
        if isIgnored() {
            pending[port] = nil
            return
        }
        availableSlots -= 1
        let report = await probe(port)
        availableSlots += 1
        guard pending[port] == request, !Task.isCancelled else { return }
        reports[port] = report
    }
}
