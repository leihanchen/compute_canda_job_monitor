import Foundation

public enum GlobusError: Error, Equatable, Sendable {
    case cliMissing
    case notSignedIn
    /// The CLI needs consent for a collection; the payload is the `globus session consent ...` command it printed.
    case consentRequired(String)
    /// The CLI needs a fresh login session; the payload is the `globus session update ...` command it printed.
    case sessionRequired(String)
    case noCollection(String)
    case commandFailed(String)
    case malformedOutput(String)

    public var message: String {
        switch self {
        case .cliMissing:
            return "The globus CLI was not found. Install globus-cli and run globus login."
        case .notSignedIn:
            return "Not signed in to Globus. Use Sign in to Globus in Settings."
        case .consentRequired(let command):
            return "Globus needs your consent for a collection. Run this in Terminal, then try again: \(command)"
        case .sessionRequired(let command):
            return "Globus needs you to sign in again. Run this in Terminal, then try again: \(command)"
        case .noCollection(let cluster):
            return "No Globus collection is configured for \(cluster)."
        case .commandFailed(let text):
            return "globus failed: \(text)"
        case .malformedOutput(let text):
            return "Unexpected globus output: \(text)"
        }
    }
}

/// Whether the local `globus` CLI is installed and signed in.
public enum GlobusSessionStatus: Equatable, Sendable {
    case signedIn
    case signedOut
    case cliMissing
}

/// Progress of a Globus transfer task.
public enum GlobusTaskStatus: Equatable, Sendable {
    case active(progress: Int64)
    case inactive(reason: String, progress: Int64)
    case succeeded
    case failed(String)
}

/// A `<collection-id>:<absolute-path>` Globus endpoint path.
public struct GlobusEndpointPath: Equatable, Sendable {
    public var collectionID: String
    public var path: String

    public init(collectionID: String, path: String) {
        self.collectionID = collectionID
        self.path = path
    }

    var argument: String { "\(collectionID):\(path)" }
}

/// Cluster name → Globus collection ID, filled by the user in `~/.slurm-monitor/globus-collections.json`.
public struct GlobusCollections: Equatable, Sendable {
    public let byCluster: [String: String]

    public init(_ byCluster: [String: String] = [:]) {
        // Prefer an explicitly lowercase key; for other case collisions use the first sorted spelling.
        var normalized: [String: String] = [:]
        for (name, value) in byCluster.sorted(by: { $0.key < $1.key }) {
            let key = name.lowercased()
            if normalized[key] == nil || name == key { normalized[key] = value }
        }
        self.byCluster = normalized
    }

    public func collectionID(forCluster name: String) -> String? {
        byCluster[name.lowercased()].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Loads `{"collections": {"nibi": "<uuid>", ...}}`; a missing or unreadable file yields an empty mapping.
    public static func load(from fileURL: URL) -> GlobusCollections {
        struct File: Decodable { var collections: [String: String] }
        guard let data = try? Data(contentsOf: fileURL),
              let file = try? JSONDecoder().decode(File.self, from: data)
        else {
            return GlobusCollections()
        }
        return GlobusCollections(file.collections)
    }
}

/// Parses `globus ... --format json` documents.
public enum GlobusOutputParser {
    public static func parseSubmit(_ json: String) -> Result<String, GlobusError> {
        guard let object = jsonObject(json) else {
            return .failure(.malformedOutput(String(json.prefix(200))))
        }
        guard let taskID = object["task_id"] as? String, !taskID.isEmpty else {
            let message = (object["message"] as? String) ?? (object["code"] as? String) ?? "no task_id"
            return .failure(.commandFailed(message))
        }
        if let code = object["code"] as? String, code != "Accepted" {
            return .failure(.commandFailed(code))
        }
        return .success(taskID)
    }

    public static func parseTask(_ json: String) -> Result<GlobusTaskStatus, GlobusError> {
        guard let object = jsonObject(json), let status = object["status"] as? String else {
            return .failure(.malformedOutput(String(json.prefix(200))))
        }
        let bytes = (object["bytes_transferred"] as? NSNumber)?.int64Value ?? 0
        let files = (object["files_transferred"] as? NSNumber)?.int64Value ?? 0
        let progress = bytes + files
        let nice = (object["nice_status"] as? String) ?? ""
        let fatal = (object["fatal_error"] as? [String: Any])?["description"] as? String

        switch status.uppercased() {
        case "SUCCEEDED":
            return .success(.succeeded)
        case "FAILED":
            return .success(.failed(fatal ?? (nice.isEmpty ? "Globus task failed" : nice)))
        case "INACTIVE":
            return .success(.inactive(reason: nice.isEmpty ? "Globus task is inactive" : nice, progress: progress))
        case "ACTIVE":
            return .success(.active(progress: progress))
        default:
            return .failure(.malformedOutput("unknown task status \(status)"))
        }
    }

    /// `Installed version:  3.44.0` from `globus version` (this CLI has no `--version` flag).
    public static func parseVersion(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("Installed version:") {
            let version = line.dropFirst("Installed version:".count).trimmingCharacters(in: .whitespaces)
            return version.isEmpty ? nil : version
        }
        return nil
    }

    /// Recognises the CLI's login, session and consent messages. The CLI prints them on stdout (exit 4), so both streams are read.
    static func authFailure(_ result: CommandResult) -> GlobusError? {
        let text = result.stdout + "\n" + result.stderr
        let command = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix("globus session ") } ?? ""

        if text.contains("requires you to re-authenticate") {
            return .sessionRequired(command.isEmpty ? "globus session update" : command)
        }
        if text.contains("grant consent for the Globus CLI") || text.contains("consent to additional access for the Globus CLI") {
            return .consentRequired(command.isEmpty ? "globus session consent" : command)
        }
        if text.contains("MissingLoginError") || text.contains("Missing login") || text.contains("No Authentication provided") {
            return .notSignedIn
        }
        return nil
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return object
    }
}

/// Starts, polls, and cancels Globus transfers on the Mac.
public protocol GlobusTransferring: Sendable {
    func sessionStatus() async -> GlobusSessionStatus
    func login() async -> Result<Void, GlobusError>
    func startTransfer(
        source: GlobusEndpointPath,
        destination: GlobusEndpointPath,
        label: String
    ) async -> Result<String, GlobusError>
    func taskStatus(_ taskID: String) async -> Result<GlobusTaskStatus, GlobusError>
    func cancel(_ taskID: String) async -> Result<Void, GlobusError>
}

/// `globus` CLI wrapper; runs through `CommandRunner` and never touches SSH.
public struct GlobusTransfer: GlobusTransferring {
    #if os(Linux)
    public static let candidatePaths: [String] = {
        let searchPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let directories = searchPath.split(separator: ":")
            .filter { $0.hasPrefix("/") }
            .map(String.init) + ["\(NSHomeDirectory())/.local/bin", "/usr/local/bin", "/usr/bin"]
        var seen = Set<String>()
        return directories
            .map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("globus").path }
            .filter { seen.insert($0).inserted }
    }()
    #else
    public static let candidatePaths = [
        "/opt/homebrew/bin/globus",
        "/usr/local/bin/globus",
        "\(NSHomeDirectory())/.local/bin/globus"
    ]
    #endif
    public static let commandTimeout: TimeInterval = 30
    public static let loginTimeout: TimeInterval = 300

    private let runner: any CommandRunner
    private let executablePath: String?

    public init(
        runner: CommandRunner = ProcessCommandRunner(),
        candidatePaths: [String] = GlobusTransfer.candidatePaths,
        fileExists: @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) {
        self.runner = runner
        self.executablePath = candidatePaths.first(where: fileExists)
    }

    public func sessionStatus() async -> GlobusSessionStatus {
        guard let executablePath else { return .cliMissing }
        let result = await runner.run(executablePath, ["whoami"], stdin: nil, timeout: Self.commandTimeout)
        return (!result.timedOut && result.exitCode == 0) ? .signedIn : .signedOut
    }

    /// The installed CLI version (`globus version`), for diagnostics.
    public func version() async -> String? {
        guard let executablePath else { return nil }
        let result = await runner.run(executablePath, ["version"], stdin: nil, timeout: Self.commandTimeout)
        return result.exitCode == 0 ? GlobusOutputParser.parseVersion(result.stdout) : nil
    }

    public func login() async -> Result<Void, GlobusError> {
        guard let executablePath else { return .failure(.cliMissing) }
        let result = await runner.run(executablePath, ["login"], stdin: nil, timeout: Self.loginTimeout)
        if !result.timedOut && result.exitCode == 0 {
            return .success(())
        }
        return .failure(Self.failure(result))
    }

    public func startTransfer(
        source: GlobusEndpointPath,
        destination: GlobusEndpointPath,
        label: String
    ) async -> Result<String, GlobusError> {
        guard let executablePath else { return .failure(.cliMissing) }
        let args = [
            "transfer",
            "--recursive",
            "--sync-level", "checksum",
            "--label", label,
            "--format", "json",
            source.argument,
            destination.argument
        ]
        let result = await runner.run(executablePath, args, stdin: nil, timeout: Self.commandTimeout)
        guard !result.timedOut, result.exitCode == 0 else {
            return .failure(Self.failure(result))
        }
        return GlobusOutputParser.parseSubmit(result.stdout)
    }

    public func taskStatus(_ taskID: String) async -> Result<GlobusTaskStatus, GlobusError> {
        guard let executablePath else { return .failure(.cliMissing) }
        let result = await runner.run(
            executablePath,
            ["task", "show", "--format", "json", taskID],
            stdin: nil,
            timeout: Self.commandTimeout
        )
        guard !result.timedOut, result.exitCode == 0 else {
            return .failure(Self.failure(result))
        }
        return GlobusOutputParser.parseTask(result.stdout)
    }

    public func cancel(_ taskID: String) async -> Result<Void, GlobusError> {
        guard let executablePath else { return .failure(.cliMissing) }
        let result = await runner.run(
            executablePath,
            ["task", "cancel", taskID],
            stdin: nil,
            timeout: Self.commandTimeout
        )
        if !result.timedOut && result.exitCode == 0 {
            return .success(())
        }
        return .failure(Self.failure(result))
    }

    private static func failure(_ result: CommandResult) -> GlobusError {
        GlobusOutputParser.authFailure(result) ?? .commandFailed(failureText(result))
    }

    private static func failureText(_ result: CommandResult) -> String {
        if result.timedOut { return "timed out" }
        let text = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "exit \(result.exitCode)" : String(text.prefix(300))
    }
}
