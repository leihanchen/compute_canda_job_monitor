import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Transport that reuses an existing OpenSSH `ControlMaster` socket via the app-generated SSH config.
public struct SharedSSHTransport: ClusterTransport {
    private static let sshExecutable = "/usr/bin/ssh"
    private static let controlTimeout: TimeInterval = 5

    public let kind: ConnectionMethodKind = .sharedSSH
    public let alias: String
    public let configPath: String
    public let runner: CommandRunner

    public init(
        alias: String,
        configPath: String,
        runner: CommandRunner = ProcessCommandRunner()
    ) {
        self.alias = alias
        self.configPath = configPath
        self.runner = runner
    }

    /// Checks whether an authenticated `ControlMaster` socket is currently alive for `alias`.
    public func probe() async -> TransportState {
        let result = await checkMaster()
        if !result.timedOut && result.exitCode == 0 {
            return .usable
        }
        return .unavailable(.needsLogin)
    }

    /// Executes `script` non-interactively over the shared connection using `bash -l -s`.
    public func run(_ script: String, timeout: TimeInterval) async throws -> String {
        let result = await runner.run(
            Self.sshExecutable,
            ["-F", configPath, "-o", "BatchMode=yes", "-o", "ControlMaster=no", alias, "bash", "-l", "-s"],
            stdin: script,
            timeout: timeout
        )
        if !result.timedOut && result.exitCode == 0 {
            return result.stdout
        }
        throw ClusterErrorClassifier.classify(result)
    }

    /// Clears an orphaned socket before starting an interactive master.
    public func removeStaleControlSocket() async {
        let config = await runner.run(
            Self.sshExecutable,
            ["-F", configPath, "-G", alias],
            stdin: nil,
            timeout: Self.controlTimeout
        )
        let key = "controlpath "
        guard !Task.isCancelled, !config.timedOut, config.exitCode == 0,
              let line = config.stdout.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(key) })
        else { return }
        let path = String(line.dropFirst(key.count))
        guard path.hasPrefix("/"), let original = Self.fileStatus(path, type: mode_t(S_IFSOCK)) else {
            return
        }

        let result = await checkMaster()
        // A failed check can also mean a busy master, a config error, or denied access.
        let refused = "Control socket connect(\(path)): \(String(cString: strerror(ECONNREFUSED)))"
        guard !Task.isCancelled, !result.timedOut, result.exitCode != 0,
              result.stderr.split(whereSeparator: \.isNewline).contains(where: { $0 == refused }),
              Self.unlinkIfSameFile(path, original: original, type: mode_t(S_IFSOCK))
        else { return }

        NSLog("Removed stale SSH control socket: %@", path)
        Self.removeDeadHolder(path + ".holder")
    }

    private func checkMaster() async -> CommandResult {
        await runner.run(
            Self.sshExecutable,
            ["-F", configPath, "-O", "check", alias],
            stdin: nil,
            timeout: Self.controlTimeout
        )
    }

    private static func fileStatus(_ path: String, type: mode_t) -> stat? {
        var status = stat()
        guard lstat(path, &status) == 0, status.st_mode & mode_t(S_IFMT) == type else {
            return nil
        }
        return status
    }

    private static func unlinkIfSameFile(_ path: String, original: stat, type: mode_t) -> Bool {
        guard let current = fileStatus(path, type: type),
              current.st_dev == original.st_dev, current.st_ino == original.st_ino else {
            return false
        }
        return unlink(path) == 0
    }

    private static func removeDeadHolder(_ path: String) {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            return
        }

        var buffer = [UInt8](repeating: 0, count: 64)
        let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count > 0, count < buffer.count, count == status.st_size,
              let text = String(bytes: buffer.prefix(count), encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0,
              kill(pid, 0) == -1, errno == ESRCH,
              unlinkIfSameFile(path, original: status, type: mode_t(S_IFREG))
        else { return }
        NSLog("Removed stale SSH control socket holder: %@", path)
    }
}
