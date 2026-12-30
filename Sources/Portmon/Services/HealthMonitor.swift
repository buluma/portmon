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
}

/// Reconcile and accept results on the store's actor so a scan cannot change
/// ownership between checking a result and publishing it.
@MainActor
final class HealthMonitor {
    private let probe: @Sendable ([Int]) async -> [Int: HealthReport]
    private var listeners: [Int: ListenerIdentity] = [:]
    private var reports: [Int: HealthReport] = [:]
    private var pending: [Int: UUID] = [:]

    // Superseded requests still occupy sockets until their network work finishes.
    private var availableSlots = 8
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(probe: @escaping @Sendable ([Int]) async -> [Int: HealthReport] = { await HealthProbe.probe(ports: $0) }) {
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

    /// A non-HTTP answer is final for the lifetime of the listener. Asking again
    /// makes Gradle log failed handshakes. Docker can change what it forwards
    /// even when container metadata is unavailable.
    static func needsHealthCheck(_ entry: ServerEntry, report: HealthReport?, now: Date, manual: Bool = false) -> Bool {
        guard entry.kind != .system, entry.kind != .database else { return false }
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
        onChange: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        let grouped = Dictionary(grouping: entries, by: \.port)
        var current: [Int: ListenerIdentity] = [:]
        for (port, rows) in grouped {
            current[port] = ListenerIdentity(
                port: port,
                pids: Set(rows.flatMap(\.pids)),
                containerIDs: Set(rows.compactMap { $0.container?.id })
            )
        }
        for (port, identity) in listeners where current[port] != identity {
            reports[port] = nil
            pending[port] = nil
        }
        listeners = current
        guard enabled else {
            clear()
            return nil
        }

        let now = Date()
        let manual = reason == .manual
        let ports = grouped.compactMap { port, rows -> Int? in
            guard manual || pending[port] == nil else { return nil }
            return rows.contains {
                Self.needsHealthCheck($0, report: reports[port], now: now, manual: manual)
            } ? port : nil
        }
        guard !ports.isEmpty else { return nil }

        // A manual refresh can supersede an older request for the same listener.
        // Removing a port also retires its token, even if it comes back unchanged.
        let token = UUID()
        for port in ports { pending[port] = token }
        return Task { [weak self] in
            guard let self else { return }
            var results: [Int: HealthReport] = [:]
            var remaining = ports.sorted()[...]
            while !remaining.isEmpty {
                while availableSlots == 0 {
                    await withCheckedContinuation { waiting.append($0) }
                }

                // Recheck ownership after waiting so superseded work never hits the wire.
                let batch = remaining.prefix(availableSlots)
                remaining = remaining.dropFirst(batch.count)
                let active = batch.filter { pending[$0] == token }
                guard !active.isEmpty else { continue }

                availableSlots -= active.count
                let batchResults = await probe(active)
                results.merge(batchResults) { _, report in report }
                availableSlots += active.count
                for waiter in waiting { waiter.resume() }
                waiting.removeAll()
            }

            // Publish once per refresh. Each store commit also samples the CPU trace.
            var changed = false
            for port in ports where pending[port] == token {
                pending[port] = nil
                if let report = results[port], !Task.isCancelled {
                    reports[port] = report
                    changed = true
                }
            }
            if changed { onChange() }
        }
    }
}
