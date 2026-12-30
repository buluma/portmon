import Foundation

/// Maps Docker's forwarded host ports back to the containers behind them.
///
/// Without this, every container shows up as `com.docker.backend` on some port,
/// which tells you nothing and offers to kill Docker Desktop itself.
public enum DockerScanner {
    /// Docker Desktop, Colima, OrbStack and Homebrew all install the CLI somewhere
    /// different. Checking one hardcoded path silently disabled the whole feature
    /// for anyone not on an Intel-era Docker Desktop install.
    private static let candidatePaths = [
        "/usr/local/bin/docker",
        "/opt/homebrew/bin/docker",
        "/Applications/Docker.app/Contents/Resources/bin/docker",
        "/Applications/OrbStack.app/Contents/MacOS/bin/docker",
        "\(NSHomeDirectory())/.docker/bin/docker",
        "\(NSHomeDirectory())/.orbstack/bin/docker",
        "\(NSHomeDirectory())/.rd/bin/docker"
    ]

    static func executablePath() -> String? {
        candidatePaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isAvailable: Bool {
        executablePath() != nil
    }

    // MARK: - Listing

    /// nil when Docker couldn't be asked. An empty answer means nothing is published,
    /// and callers must not mistake a timeout for that.
    static func containersByHostPort() -> [Int: DockerContainer]? {
        guard let docker = executablePath() else { return nil }

        let format = [
            "{{.ID}}",
            "{{.Names}}",
            "{{.Image}}",
            "{{.Ports}}",
            "{{.Label \"com.docker.compose.project\"}}",
            "{{.Label \"com.docker.compose.service\"}}",
            "{{.Label \"com.docker.compose.project.working_dir\"}}"
        ].joined(separator: "\t")

        guard let output = run(docker, ["ps", "--format", format]) else { return nil }

        return parse(output)
    }

    static func parse(_ output: String) -> [Int: DockerContainer] {
        var result: [Int: DockerContainer] = [:]

        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = rawLine.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 7 else { continue }

            let workingDirectory = fields[6].isEmpty ? nil : fields[6]

            for mapping in portMappings(from: fields[3]) {
                result[mapping.hostPort] = DockerContainer(
                    id: fields[0],
                    name: fields[1],
                    image: fields[2],
                    composeProject: fields[4].isEmpty ? nil : fields[4],
                    composeService: fields[5].isEmpty ? nil : fields[5],
                    workingDirectory: workingDirectory,
                    hostPort: mapping.hostPort,
                    containerPort: mapping.containerPort
                )
            }
        }

        return result
    }

    /// Parses the `0.0.0.0:8080->80/tcp, [::]:8080->80/tcp` shape of `docker ps`.
    ///
    /// Docker collapses consecutive ports into `0.0.0.0:9000-9001->9000-9001/tcp`, but
    /// only when host and container ports match. Remapped ports are listed one by one.
    static func portMappings(from ports: String) -> [(hostPort: Int, containerPort: Int?)] {
        let pattern = #"(?:(?:0\.0\.0\.0|127\.0\.0\.1|\[::\]|\*)\:)?(\d+)(?:-(\d+))?->(\d+)(?:-(\d+))?\/tcp"#

        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return []
        }

        let range = NSRange(ports.startIndex..<ports.endIndex, in: ports)
        var seen = Set<Int>()
        var mappings: [(hostPort: Int, containerPort: Int?)] = []

        for match in regex.matches(in: ports, range: range) {
            func number(_ group: Int) -> Int? {
                Range(match.range(at: group), in: ports).flatMap { Int(ports[$0]) }
            }

            guard let hostPort = number(1), let containerPort = number(3) else { continue }
            let lastHostPort = number(2) ?? hostPort
            let lastContainerPort = number(4) ?? containerPort

            guard
                hostPort <= lastHostPort, lastHostPort <= Int(UInt16.max),
                lastHostPort - hostPort == lastContainerPort - containerPort
            else {
                continue
            }

            for port in hostPort...lastHostPort where seen.insert(port).inserted {
                mappings.append((port, containerPort + port - hostPort))
            }
        }

        return mappings
    }

    // MARK: - Actions

    /// Docker waits out each container's stop grace period, which its owner can lengthen,
    /// before it answers. The usual limit reported a failure while the container was still
    /// shutting down.
    private static let stopTimeout: TimeInterval = 60

    public static func stop(containerIDs: [String]) -> Bool {
        guard let docker = executablePath(), !containerIDs.isEmpty else { return false }
        return run(docker, ["stop"] + containerIDs, timeout: stopTimeout) != nil
    }

    public static func restart(containerIDs: [String]) -> Bool {
        guard let docker = executablePath(), !containerIDs.isEmpty else { return false }
        return run(docker, ["restart"] + containerIDs, timeout: stopTimeout) != nil
    }

    // MARK: - Process

    private static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 10) -> String? {
        guard let result = ProcessRunner.run(executable, arguments, timeout: timeout), result.status == 0 else { return nil }
        return String(data: result.output, encoding: .utf8)
    }
}
