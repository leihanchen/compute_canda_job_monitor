import Foundation

/// POSIX shell quoting and shell-aware command line tokenization helpers.
public enum ShellQuoting {
    /// Wraps `value` in POSIX single quotes, escaping embedded apostrophes as `'\''`.
    public static func singleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Splits a shell command line into tokens, honoring single quotes, double quotes, and backslash escapes.
    public static func tokenize(_ commandLine: String) -> [String] {
        enum QuoteMode {
            case unquoted
            case single
            case double
        }

        var tokens: [String] = []
        var current = ""
        var inToken = false
        var mode: QuoteMode = .unquoted

        var index = commandLine.startIndex
        while index < commandLine.endIndex {
            let ch = commandLine[index]
            let nextIndex = commandLine.index(after: index)

            switch mode {
            case .single:
                if ch == "'" {
                    mode = .unquoted
                } else {
                    current.append(ch)
                }
                index = nextIndex

            case .double:
                if ch == "\"" {
                    mode = .unquoted
                    index = nextIndex
                } else if ch == "\\", nextIndex < commandLine.endIndex {
                    let escaped = commandLine[nextIndex]
                    if escaped == "\"" || escaped == "\\" || escaped == "$" || escaped == "`" {
                        current.append(escaped)
                        index = commandLine.index(after: nextIndex)
                    } else if escaped == "\n" {
                        index = commandLine.index(after: nextIndex)
                    } else {
                        current.append(ch)
                        index = nextIndex
                    }
                } else {
                    current.append(ch)
                    index = nextIndex
                }

            case .unquoted:
                if ch.isWhitespace {
                    if inToken {
                        tokens.append(current)
                        current = ""
                        inToken = false
                    }
                    index = nextIndex
                } else if ch == "'" {
                    inToken = true
                    mode = .single
                    index = nextIndex
                } else if ch == "\"" {
                    inToken = true
                    mode = .double
                    index = nextIndex
                } else if ch == "\\" {
                    inToken = true
                    if nextIndex < commandLine.endIndex {
                        let escaped = commandLine[nextIndex]
                        if escaped != "\n" {
                            current.append(escaped)
                        }
                        index = commandLine.index(after: nextIndex)
                    } else {
                        current.append(ch)
                        index = nextIndex
                    }
                } else {
                    inToken = true
                    current.append(ch)
                    index = nextIndex
                }
            }
        }

        if inToken {
            tokens.append(current)
        }

        return tokens
    }
}

/// Result of extracting an editable job script and its trailing arguments from a Slurm submission command.
public enum SubmitLineExtraction: Equatable, Sendable {
    case script(scriptToken: String, scriptArgs: [String])
    case ineligible(reason: String)
}

/// A single coalesced `sbatch` resubmission command targeting one working directory.
public struct ResubmitCommand: Codable, Equatable, Sendable {
    public var workDir: String
    public var command: String
    public var sourceJobIDs: [String]
    public var taskCount: Int

    public init(workDir: String, command: String, sourceJobIDs: [String], taskCount: Int) {
        self.workDir = workDir
        self.command = command
        self.sourceJobIDs = sourceJobIDs
        self.taskCount = taskCount
    }
}

/// Deterministic resubmission plan produced from a batch of failed Slurm tasks.
public struct ResubmitPlan: Equatable, Sendable {
    public var commands: [ResubmitCommand]
    public var totalTaskCount: Int
    public var requiresManualApproval: Bool

    public init(commands: [ResubmitCommand], totalTaskCount: Int, requiresManualApproval: Bool) {
        self.commands = commands
        self.totalTaskCount = totalTaskCount
        self.requiresManualApproval = requiresManualApproval
    }
}

/// Parses `sbatch` submit lines, expands Slurm log patterns, and builds coalesced resubmission plans.
public enum SbatchCommandBuilder {
    /// Short `sbatch` options that require a following argument when not attached to the flag token.
    private static let valueTakingShortFlags: Set<String> = [
        "-A", "-a", "-B", "-b", "-C", "-c", "-D", "-d", "-e", "-F", "-G",
        "-i", "-J", "-L", "-M", "-m", "-N", "-n", "-o", "-p", "-q", "-S",
        "-t", "-w", "-x"
    ]

    /// Long `sbatch` options that require a following argument when written `--flag value` (rather than `--flag=value`).
    private static let valueTakingLongFlags: Set<String> = [
        "--account", "--acctg-freq", "--array", "--batch", "--bb", "--bbf",
        "--begin", "--chdir", "--cluster-constraint", "--clusters", "--comment",
        "--constraint", "--container", "--container-id", "--core-spec",
        "--cores-per-socket", "--cpu-freq", "--cpus-per-gpu", "--cpus-per-task",
        "--deadline", "--delay-boot", "--dependency", "--distribution", "--error",
        "--exclude", "--export", "--export-file", "--extra-node-info", "--gid",
        "--gpu-bind", "--gpu-freq", "--gpus", "--gpus-per-node",
        "--gpus-per-socket", "--gpus-per-task", "--gres", "--gres-flags",
        "--hint", "--input", "--job-name", "--kill-on-invalid-dep", "--licenses",
        "--mail-type", "--mail-user", "--mcs-label", "--mem", "--mem-bind",
        "--mem-per-cpu", "--mem-per-gpu", "--network", "--nodefile",
        "--nodelist", "--nodes", "--ntasks", "--ntasks-per-core",
        "--ntasks-per-gpu", "--ntasks-per-node", "--ntasks-per-socket",
        "--open-mode", "--output", "--partition", "--power", "--priority",
        "--profile", "--qos", "--reservation", "--segment", "--signal",
        "--sockets-per-node", "--switches", "--threads-per-core", "--time",
        "--time-min", "--tmp", "--tres-bind", "--tres-per-task", "--uid",
        "--wckey", "--wrap"
    ]

    private enum ParsedSubmission {
        case parsed(sbatchFlags: [String], scriptToken: String, scriptArgs: [String])
        case ineligible(reason: String)
    }

    private enum GroupKey: Hashable {
        case array(
            workDir: String,
            arrayMasterID: String,
            sbatchFlags: [String],
            canonicalScriptPath: String,
            scriptArgs: [String]
        )
        case single(
            workDir: String,
            sbatchFlags: [String],
            canonicalScriptPath: String,
            scriptArgs: [String]
        )
    }

    private struct GroupValue {
        var arrayIndices: Set<String> = []
        var sourceJobIDs: Set<String> = []
    }

    private struct SortableCommand {
        var workDir: String
        var isArray: Bool
        var arrayMasterID: String?
        var command: ResubmitCommand
    }

    /// Extracts the script token and trailing script arguments from a Slurm `SubmitLine` or `scontrol Command=` fallback.
    public static func extractScript(submitLine: String?, scontrolCommand: String?) -> SubmitLineExtraction {
        switch parseSubmission(submitLine: submitLine, scontrolCommand: scontrolCommand) {
        case .parsed(_, let scriptToken, let scriptArgs):
            return .script(scriptToken: scriptToken, scriptArgs: scriptArgs)
        case .ineligible(let reason):
            return .ineligible(reason: reason)
        }
    }

    /// Expands Slurm filename tokens (`%%`, `%j`, `%J`, `%A`, `%a`, `%x`, `%u`) and resolves relative paths against `workDir`.
    public static func expandLogPath(
        pattern: String?,
        jobID: String,
        jobName: String,
        username: String,
        workDir: String
    ) -> String {
        let arrayParts = splitArrayJobID(jobID)
        let trimmedPattern = pattern?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePattern: String
        if let trimmedPattern, !trimmedPattern.isEmpty {
            effectivePattern = trimmedPattern
        } else if arrayParts != nil {
            effectivePattern = "slurm-%A_%a.out"
        } else {
            effectivePattern = "slurm-%j.out"
        }

        let masterID = arrayParts?.master ?? jobID
        let arrayIndex = arrayParts?.index ?? "4294967294"

        var expanded = ""
        var index = effectivePattern.startIndex
        while index < effectivePattern.endIndex {
            let ch = effectivePattern[index]
            let nextIndex = effectivePattern.index(after: index)
            if ch == "%", nextIndex < effectivePattern.endIndex {
                let specifier = effectivePattern[nextIndex]
                switch specifier {
                case "%":
                    expanded.append("%")
                case "j", "J":
                    expanded.append(jobID)
                case "A":
                    expanded.append(masterID)
                case "a":
                    expanded.append(arrayIndex)
                case "x":
                    expanded.append(jobName)
                case "u":
                    expanded.append(username)
                default:
                    expanded.append("%")
                    expanded.append(specifier)
                }
                index = effectivePattern.index(after: nextIndex)
            } else {
                expanded.append(ch)
                index = nextIndex
            }
        }

        guard !expanded.hasPrefix("/"), !workDir.isEmpty else {
            return expanded
        }

        let cleanWorkDir = workDir.hasSuffix("/") ? String(workDir.dropLast()) : workDir
        return "\(cleanWorkDir)/\(expanded)"
    }

    /// Coalesces failed tasks into deterministic, shell-quoted `sbatch --parsable` resubmission commands.
    public static func buildResubmitPlan(for tasks: [FailedTaskSpec], maxTasksPerRound: Int = 50) -> ResubmitPlan {
        var groups: [GroupKey: GroupValue] = [:]

        for task in tasks {
            let sbatchFlags: [String]
            let effectiveScriptArgs: [String]

            if let submitLine = task.submitLine,
               !submitLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                switch parseSubmission(submitLine: submitLine, scontrolCommand: nil) {
                case .parsed(let rawFlags, _, let parsedArgs):
                    sbatchFlags = stripResubmitFlags(rawFlags)
                    effectiveScriptArgs = task.scriptArgs.isEmpty ? parsedArgs : task.scriptArgs
                case .ineligible:
                    continue
                }
            } else {
                sbatchFlags = []
                effectiveScriptArgs = task.scriptArgs
            }

            guard !task.canonicalScriptPath.isEmpty else { continue }

            let key: GroupKey
            if let masterID = task.arrayMasterID, !masterID.isEmpty,
               let taskIndex = task.arrayTaskIndex, !taskIndex.isEmpty
            {
                key = .array(
                    workDir: task.workDir,
                    arrayMasterID: masterID,
                    sbatchFlags: sbatchFlags,
                    canonicalScriptPath: task.canonicalScriptPath,
                    scriptArgs: effectiveScriptArgs
                )
                var value = groups[key, default: GroupValue()]
                value.arrayIndices.insert(taskIndex)
                value.sourceJobIDs.insert(task.jobID)
                groups[key] = value
            } else {
                key = .single(
                    workDir: task.workDir,
                    sbatchFlags: sbatchFlags,
                    canonicalScriptPath: task.canonicalScriptPath,
                    scriptArgs: effectiveScriptArgs
                )
                var value = groups[key, default: GroupValue()]
                value.sourceJobIDs.insert(task.jobID)
                groups[key] = value
            }
        }

        var sortableCommands: [SortableCommand] = []
        sortableCommands.reserveCapacity(groups.count)

        for (key, value) in groups {
            switch key {
            case .array(let workDir, let arrayMasterID, let sbatchFlags, let canonicalScriptPath, let scriptArgs):
                let sortedIndices = value.arrayIndices.sorted(by: compareNumericAware)
                let sortedJobIDs = value.sourceJobIDs.sorted(by: compareNumericAware)
                let arrayFlag = "--array=" + sortedIndices.joined(separator: ",")
                let tokens = ["sbatch", "--parsable", arrayFlag] + sbatchFlags + [canonicalScriptPath] + scriptArgs
                let command = tokens.map(ShellQuoting.singleQuote).joined(separator: " ")
                sortableCommands.append(
                    SortableCommand(
                        workDir: workDir,
                        isArray: true,
                        arrayMasterID: arrayMasterID,
                        command: ResubmitCommand(
                            workDir: workDir,
                            command: command,
                            sourceJobIDs: sortedJobIDs,
                            taskCount: sortedIndices.count
                        )
                    )
                )

            case .single(let workDir, let sbatchFlags, let canonicalScriptPath, let scriptArgs):
                let sortedJobIDs = value.sourceJobIDs.sorted(by: compareNumericAware)
                let tokens = ["sbatch", "--parsable"] + sbatchFlags + [canonicalScriptPath] + scriptArgs
                let command = tokens.map(ShellQuoting.singleQuote).joined(separator: " ")
                sortableCommands.append(
                    SortableCommand(
                        workDir: workDir,
                        isArray: false,
                        arrayMasterID: nil,
                        command: ResubmitCommand(
                            workDir: workDir,
                            command: command,
                            sourceJobIDs: sortedJobIDs,
                            taskCount: 1
                        )
                    )
                )
            }
        }

        sortableCommands.sort { lhs, rhs in
            if lhs.workDir != rhs.workDir {
                return lhs.workDir < rhs.workDir
            }
            if lhs.isArray != rhs.isArray {
                return lhs.isArray && !rhs.isArray
            }
            if let lMaster = lhs.arrayMasterID, let rMaster = rhs.arrayMasterID, lMaster != rMaster {
                return compareNumericAware(lMaster, rMaster)
            }
            let lFirstJob = lhs.command.sourceJobIDs.first ?? ""
            let rFirstJob = rhs.command.sourceJobIDs.first ?? ""
            if lFirstJob != rFirstJob {
                return compareNumericAware(lFirstJob, rFirstJob)
            }
            return lhs.command.command < rhs.command.command
        }

        let commands = sortableCommands.map(\.command)
        let totalTaskCount = commands.reduce(0) { $0 + $1.taskCount }
        return ResubmitPlan(
            commands: commands,
            totalTaskCount: totalTaskCount,
            requiresManualApproval: totalTaskCount > maxTasksPerRound
        )
    }

    private static func parseSubmission(submitLine: String?, scontrolCommand: String?) -> ParsedSubmission {
        var flags: [String] = []

        if let submitLine, !submitLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let rawTokens = ShellQuoting.tokenize(submitLine)
            let tokens: [String]
            if let first = rawTokens.first, (first as NSString).lastPathComponent == "sbatch" {
                tokens = Array(rawTokens.dropFirst())
            } else {
                tokens = rawTokens
            }

            var index = 0
            while index < tokens.count {
                let token = tokens[index]

                if token == "--" {
                    guard index + 1 < tokens.count else {
                        return .ineligible(reason: "Job submitted without a script after '--'")
                    }
                    let script = tokens[index + 1]
                    if script == "-" {
                        return .ineligible(reason: "Job submitted via stdin ('-') has no editable script")
                    }
                    return .parsed(
                        sbatchFlags: flags,
                        scriptToken: script,
                        scriptArgs: Array(tokens[(index + 2)...])
                    )
                }

                if token == "--wrap" || token.hasPrefix("--wrap=") {
                    return .ineligible(reason: "Job used --wrap and has no editable script")
                }

                if token.hasPrefix("--") {
                    flags.append(token)
                    if !token.contains("="), valueTakingLongFlags.contains(token), index + 1 < tokens.count {
                        flags.append(tokens[index + 1])
                        index += 2
                    } else {
                        index += 1
                    }
                    continue
                }

                if token.hasPrefix("-"), token != "-" {
                    flags.append(token)
                    if token.count == 2, valueTakingShortFlags.contains(token), index + 1 < tokens.count {
                        flags.append(tokens[index + 1])
                        index += 2
                    } else {
                        index += 1
                    }
                    continue
                }

                if token == "-" {
                    return .ineligible(reason: "Job submitted via stdin ('-') has no editable script")
                }

                return .parsed(
                    sbatchFlags: flags,
                    scriptToken: token,
                    scriptArgs: Array(tokens[(index + 1)...])
                )
            }
        }

        if let scontrolCommand {
            let trimmed = scontrolCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed != "(null)" {
                let scontrolTokens = ShellQuoting.tokenize(trimmed)
                if let script = scontrolTokens.first, script != "(null)", script != "-" {
                    return .parsed(
                        sbatchFlags: flags,
                        scriptToken: script,
                        scriptArgs: Array(scontrolTokens.dropFirst())
                    )
                }
            }
        }

        return .ineligible(reason: "No editable script path found in SubmitLine or scontrol Command")
    }

    /// Removes `-d`/`--dependency`, `-H`/`--hold`, `-a`/`--array`, and `--parsable` before resubmission.
    private static func stripResubmitFlags(_ flags: [String]) -> [String] {
        var result: [String] = []
        var index = 0

        while index < flags.count {
            let token = flags[index]

            if token == "--dependency" || token == "--array" || token == "-d" || token == "-a" {
                index += (index + 1 < flags.count) ? 2 : 1
                continue
            }

            if token.hasPrefix("--dependency=") ||
                token.hasPrefix("--array=") ||
                token == "--hold" ||
                token.hasPrefix("--hold=") ||
                token == "--parsable" ||
                token.hasPrefix("--parsable=") ||
                token == "-H"
            {
                index += 1
                continue
            }

            if token.count > 2, token.hasPrefix("-d") || token.hasPrefix("-a") {
                index += 1
                continue
            }

            if token.hasPrefix("-"), !token.hasPrefix("--"), token.count > 2 {
                let shortHead = String(token.prefix(2))
                if !valueTakingShortFlags.contains(shortHead) {
                    let filtered = token.dropFirst().filter { $0 != "H" }
                    if !filtered.isEmpty {
                        result.append("-" + String(filtered))
                    }
                    index += 1
                    continue
                }
            }

            result.append(token)
            index += 1
        }

        return result
    }

    private static func splitArrayJobID(_ jobID: String) -> (master: String, index: String)? {
        let parts = jobID.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let master = String(parts[0])
        let index = String(parts[1])
        guard !master.isEmpty, !index.isEmpty,
              master.allSatisfy(\.isNumber),
              index.allSatisfy(\.isNumber)
        else {
            return nil
        }
        return (master, index)
    }

    /// Compares strings numerically when integer-valued (or `master_index` array IDs), falling back to lexicographic order.
    private static func compareNumericAware(_ lhs: String, _ rhs: String) -> Bool {
        if let lArr = splitArrayJobID(lhs), let rArr = splitArrayJobID(rhs) {
            if lArr.master != rArr.master {
                return compareNumericAware(lArr.master, rArr.master)
            }
            return compareNumericAware(lArr.index, rArr.index)
        }
        if let lInt = Int(lhs), let rInt = Int(rhs), lInt != rInt {
            return lInt < rInt
        }
        return lhs < rhs
    }
}
