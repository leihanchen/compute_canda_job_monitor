import Foundation

/// Errors thrown when parsing remote `SlurmJobInspector` script output.
public enum SlurmJobInspectorError: Error, Equatable, Sendable {
    case malformed
}

/// Result of inspecting a single ended Slurm job for auto-debug eligibility.
public enum InspectedJobResult: Equatable, Sendable {
    case eligible(FailedTaskSpec)
    case ineligible(jobID: String, reason: String)
}

/// Parsed Slurm job metadata combined from `scontrol show job -o` and `sacct`.
public struct SlurmJobMetadata: Equatable, Sendable {
    public var jobID: String
    public var submitTime: Date?
    public var startTime: Date?
    public var workDir: String?
    public var submitLine: String?
    public var scontrolCommand: String?
    public var scontrolStdOut: String?
    public var scontrolStdErr: String?

    public init(
        jobID: String,
        submitTime: Date? = nil,
        startTime: Date? = nil,
        workDir: String? = nil,
        submitLine: String? = nil,
        scontrolCommand: String? = nil,
        scontrolStdOut: String? = nil,
        scontrolStdErr: String? = nil
    ) {
        self.jobID = jobID
        self.submitTime = submitTime
        self.startTime = startTime
        self.workDir = workDir
        self.submitLine = submitLine
        self.scontrolCommand = scontrolCommand
        self.scontrolStdOut = scontrolStdOut
        self.scontrolStdErr = scontrolStdErr
    }
}

/// Input target for resolving canonical script paths, git roots, and log tails on the cluster.
public struct SlurmContextTarget: Equatable, Sendable {
    public var jobID: String
    public var jobName: String
    public var workDir: String
    public var scriptToken: String
    public var scontrolStdOut: String?
    public var scontrolStdErr: String?
    public var submitLineStdOutPattern: String?
    public var submitLineStdErrPattern: String?

    public init(
        jobID: String,
        jobName: String,
        workDir: String,
        scriptToken: String,
        scontrolStdOut: String? = nil,
        scontrolStdErr: String? = nil,
        submitLineStdOutPattern: String? = nil,
        submitLineStdErrPattern: String? = nil
    ) {
        self.jobID = jobID
        self.jobName = jobName
        self.workDir = workDir
        self.scriptToken = scriptToken
        self.scontrolStdOut = scontrolStdOut
        self.scontrolStdErr = scontrolStdErr
        self.submitLineStdOutPattern = submitLineStdOutPattern
        self.submitLineStdErrPattern = submitLineStdErrPattern
    }
}

/// Resolved remote filesystem context and bounded log tail for one inspected Slurm job.
public struct ResolvedJobContext: Equatable, Sendable {
    public var jobID: String
    public var canonicalScriptPath: String
    public var exists: Bool
    public var editRoot: String
    public var logPaths: [String]
    public var logTail: String

    public init(
        jobID: String,
        canonicalScriptPath: String,
        exists: Bool,
        editRoot: String,
        logPaths: [String] = [],
        logTail: String = ""
    ) {
        self.jobID = jobID
        self.canonicalScriptPath = canonicalScriptPath
        self.exists = exists
        self.editRoot = editRoot
        self.logPaths = logPaths
        self.logTail = logTail
    }
}

/// On-demand inspector that resolves `SubmitLine`, canonical script paths, git edit roots, and log tails.
public enum SlurmJobInspector {
    private enum MetadataSection {
        case preamble
        case scontrol
        case sacctMeta
        case submitLine
        case end
    }

    private struct ContextBlockBuilder {
        var jobID: String
        var canonicalScriptPath = ""
        var exists = false
        var editRoot = ""
        var logPaths: [String] = []
        var logTail = ""

        mutating func addLogPath(_ path: String) {
            guard !path.isEmpty, !logPaths.contains(path) else { return }
            logPaths.append(path)
        }

        func build() -> ResolvedJobContext {
            ResolvedJobContext(
                jobID: jobID,
                canonicalScriptPath: canonicalScriptPath,
                exists: exists,
                editRoot: editRoot,
                logPaths: logPaths,
                logTail: logTail
            )
        }
    }

    private struct PreparedTarget {
        let job: EndedJob
        let metadata: SlurmJobMetadata?
        let workDir: String
        let scriptToken: String
        let scriptArgs: [String]
    }

    private static let scontrolFieldNames: Set<String> = [
        "JobId", "JobName", "UserId", "GroupId", "MCS_label", "Priority", "Nice",
        "Account", "QOS", "JobState", "Reason", "Dependency", "Requeue", "Restarts",
        "BatchFlag", "Reboot", "ExitCode", "RunTime", "TimeLimit", "TimeMin",
        "SubmitTime", "EligibleTime", "AccrueTime", "StartTime", "EndTime",
        "Deadline", "SuspendTime", "SecsPreSuspend", "LastSchedEval", "Scheduler",
        "Partition", "AllocNode:Sid", "ReqNodeList", "ExcNodeList", "NodeList",
        "BatchHost", "NumNodes", "NumCPUs", "NumTasks", "CPUs/Task", "ReqB:S:C:T",
        "ReqTRES", "AllocTRES", "Socks/Node", "NtasksPerN:B:S:C", "CoreSpec",
        "MinCPUsNode", "MinMemoryNode", "MinMemoryCPU", "MinTmpDiskNode",
        "Features", "DelayBoot", "OverSubscribe", "Contiguous", "Licenses",
        "Network", "Command", "WorkDir", "StdErr", "StdIn", "StdOut", "Comment",
        "AdminComment", "SystemComment", "Power", "TresPerNode", "TresPerJob",
        "TresPerSocket", "TresPerTask", "ArrayJobId", "ArrayTaskId",
        "ArrayTaskThrottle", "BatchScript", "SubmitLine", "Container",
        "ContainerId", "MailUser", "MailType", "Gres", "ReqS:C:T",
        "BurstBuffer", "ExcNodes", "ReqNodes", "PreemptTime",
        "PreemptEligibleTime", "WCKey", "SegmentSize", "OOMKillStep", "Reserved"
    ]

    /// Builds the remote shell script querying `scontrol` and `sacct` metadata for `jobs`.
    public static func buildMetadataScript(jobs: [EndedJob]) -> String {
        var lines: [String] = ["echo '@@SCONTROL'"]
        for job in jobs {
            lines.append("scontrol show job -o \(ShellQuoting.singleQuote(job.id)) 2>/dev/null || true")
        }
        lines.append("echo '@@SACCT_META'")
        if !jobs.isEmpty {
            let csv = ShellQuoting.singleQuote(jobs.map(\.id).joined(separator: ","))
            lines.append("sacct -j \(csv) -X -n -P -o JobID,Submit,Start,WorkDir 2>/dev/null || true")
            lines.append("echo '@@SUBMITLINE'")
            lines.append("sacct -j \(csv) -X -n -P -o JobID,SubmitLine 2>/dev/null || true")
        } else {
            lines.append("echo '@@SUBMITLINE'")
        }
        lines.append("echo '@@END'")
        return lines.joined(separator: "\n")
    }

    /// Parses output from `buildMetadataScript(jobs:)` into per-job metadata keyed by `jobID`.
    public static func parseMetadataOutput(_ output: String) throws -> [String: SlurmJobMetadata] {
        var section: MetadataSection = .preamble
        var sawEnd = false
        var results: [String: SlurmJobMetadata] = [:]

        for rawLine in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = rawLine.last == "\r" ? String(rawLine.dropLast()) : String(rawLine)
            let marker = line.trimmingCharacters(in: .whitespaces)
            if marker.isEmpty { continue }

            switch marker {
            case "@@SCONTROL":
                section = .scontrol
                continue
            case "@@SACCT_META":
                section = .sacctMeta
                continue
            case "@@SUBMITLINE":
                section = .submitLine
                continue
            case "@@END":
                sawEnd = true
                section = .end
                continue
            default:
                break
            }

            switch section {
            case .preamble, .end:
                continue
            case .scontrol:
                mergeScontrolRow(line, into: &results)
            case .sacctMeta:
                mergeSacctMetaRow(line, into: &results)
            case .submitLine:
                mergeSubmitLineRow(line, into: &results)
            }
        }

        guard sawEnd else {
            throw SlurmJobInspectorError.malformed
        }

        return results
    }

    /// Builds the remote shell script that resolves script paths, git edit roots, `#SBATCH` log paths, and base64 log tails.
    public static func buildContextScript(targets: [SlurmContextTarget], username: String) -> String {
        var lines: [String] = [contextScriptHelpers]

        for target in targets {
            let arrayParts = splitArrayJobID(target.jobID)
            let arrayMaster = arrayParts?.master ?? target.jobID
            let arrayIndex = arrayParts?.index ?? "4294967294"

            let cliErr = target.submitLineStdErrPattern.map {
                SbatchCommandBuilder.expandLogPath(
                    pattern: $0,
                    jobID: target.jobID,
                    jobName: target.jobName,
                    username: username,
                    workDir: target.workDir
                )
            } ?? ""

            let cliOut = target.submitLineStdOutPattern.map {
                SbatchCommandBuilder.expandLogPath(
                    pattern: $0,
                    jobID: target.jobID,
                    jobName: target.jobName,
                    username: username,
                    workDir: target.workDir
                )
            } ?? ""

            let defaultLog = SbatchCommandBuilder.expandLogPath(
                pattern: nil,
                jobID: target.jobID,
                jobName: target.jobName,
                username: username,
                workDir: target.workDir
            )

            let scErr = normalizeOptionalPath(target.scontrolStdErr, workDir: target.workDir)
            let scOut = normalizeOptionalPath(target.scontrolStdOut, workDir: target.workDir)

            lines.append("""
            _slurm_inspect_target \
            \(ShellQuoting.singleQuote(target.jobID)) \
            \(ShellQuoting.singleQuote(target.jobName)) \
            \(ShellQuoting.singleQuote(target.workDir)) \
            \(ShellQuoting.singleQuote(target.scriptToken)) \
            \(ShellQuoting.singleQuote(arrayMaster)) \
            \(ShellQuoting.singleQuote(arrayIndex)) \
            \(ShellQuoting.singleQuote(username)) \
            \(ShellQuoting.singleQuote(scErr)) \
            \(ShellQuoting.singleQuote(scOut)) \
            \(ShellQuoting.singleQuote(cliErr)) \
            \(ShellQuoting.singleQuote(cliOut)) \
            \(ShellQuoting.singleQuote(defaultLog))
            """)
        }

        lines.append("printf '@@END\\n'")
        return lines.joined(separator: "\n")
    }

    /// Parses output from `buildContextScript(targets:username:)` into per-job context keyed by `jobID`.
    public static func parseContextOutput(_ output: String) throws -> [String: ResolvedJobContext] {
        var sawEnd = false
        var current: ContextBlockBuilder?
        var results: [String: ResolvedJobContext] = [:]

        for rawLine in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = rawLine.last == "\r" ? String(rawLine.dropLast()) : String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            if trimmed == "@@END" {
                if let active = current {
                    results[active.jobID] = active.build()
                    current = nil
                }
                sawEnd = true
                break
            }

            if trimmed.hasPrefix("@@CTX_START ") {
                let jobID = String(trimmed.dropFirst("@@CTX_START ".count)).trimmingCharacters(in: .whitespaces)
                if !jobID.isEmpty {
                    current = ContextBlockBuilder(jobID: jobID)
                }
                continue
            }

            if trimmed == "@@CTX_END" {
                if let active = current {
                    results[active.jobID] = active.build()
                    current = nil
                }
                continue
            }

            guard var active = current else { continue }
            let kv = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2 else { continue }
            let key = String(kv[0])
            let value = String(kv[1])

            switch key {
            case "SCRIPT":
                active.canonicalScriptPath = value
            case "EXISTS":
                active.exists = value.trimmingCharacters(in: .whitespaces) == "1"
            case "EDIT_ROOT":
                active.editRoot = value
            case "LOG_PATH":
                active.addLogPath(value)
            case "TAIL_B64":
                active.logTail = decodeBase64UTF8(value)
            default:
                break
            }
            current = active
        }

        guard sawEnd else {
            throw SlurmJobInspectorError.malformed
        }

        return results
    }

    /// Inspects `jobs` on demand over `transport`, filtering out `--wrap`/stdin/missing scripts and resolving logs.
    public static func inspect(
        jobs: [EndedJob],
        username: String,
        transport: ClusterTransport,
        timeout: TimeInterval = 20
    ) async throws -> [InspectedJobResult] {
        guard !jobs.isEmpty else { return [] }

        let metaScript = buildMetadataScript(jobs: jobs)
        let metaOutput = try await transport.run(metaScript, timeout: timeout)
        let metadataByID = try parseMetadataOutput(metaOutput)

        var immediateIneligible: [Int: InspectedJobResult] = [:]
        var preparedTargets: [Int: PreparedTarget] = [:]
        var targets: [SlurmContextTarget] = []

        for (index, job) in jobs.enumerated() {
            let meta = metadataByID[job.id]
            switch SbatchCommandBuilder.extractScript(
                submitLine: meta?.submitLine,
                scontrolCommand: meta?.scontrolCommand
            ) {
            case .ineligible(let reason):
                immediateIneligible[index] = .ineligible(jobID: job.id, reason: reason)

            case .script(let scriptToken, let scriptArgs):
                let workDir = meta?.workDir ?? ""
                let cliLogs = extractOutputAndErrorPatterns(
                    from: meta?.submitLine,
                    scriptArgsCount: scriptArgs.count
                )
                targets.append(
                    SlurmContextTarget(
                        jobID: job.id,
                        jobName: job.name,
                        workDir: workDir,
                        scriptToken: scriptToken,
                        scontrolStdOut: meta?.scontrolStdOut,
                        scontrolStdErr: meta?.scontrolStdErr,
                        submitLineStdOutPattern: cliLogs.stdOut,
                        submitLineStdErrPattern: cliLogs.stdErr
                    )
                )
                preparedTargets[index] = PreparedTarget(
                    job: job,
                    metadata: meta,
                    workDir: workDir,
                    scriptToken: scriptToken,
                    scriptArgs: scriptArgs
                )
            }
        }

        let contextsByID: [String: ResolvedJobContext]
        if targets.isEmpty {
            contextsByID = [:]
        } else {
            let contextScript = buildContextScript(targets: targets, username: username)
            let contextOutput = try await transport.run(contextScript, timeout: timeout)
            contextsByID = try parseContextOutput(contextOutput)
        }

        return jobs.indices.map { index in
            if let ineligible = immediateIneligible[index] {
                return ineligible
            }
            guard let prepared = preparedTargets[index] else {
                return .ineligible(jobID: jobs[index].id, reason: "Missing prepared inspection target")
            }
            guard let context = contextsByID[prepared.job.id] else {
                return .ineligible(jobID: prepared.job.id, reason: "Failed to resolve script context on cluster")
            }
            guard context.exists, !context.canonicalScriptPath.isEmpty else {
                let displayPath = context.canonicalScriptPath.isEmpty ? prepared.scriptToken : context.canonicalScriptPath
                return .ineligible(jobID: prepared.job.id, reason: "Job script not found at \(displayPath)")
            }

            let resolvedWorkDir = prepared.workDir.isEmpty ? context.editRoot : prepared.workDir
            let resolvedEditRoot = context.editRoot.isEmpty
                ? (context.canonicalScriptPath as NSString).deletingLastPathComponent
                : context.editRoot

            return .eligible(
                FailedTaskSpec(
                    jobID: prepared.job.id,
                    jobName: prepared.job.name,
                    rawState: fallbackRawState(for: prepared.job),
                    exitCode: prepared.job.exitCode,
                    submitTime: prepared.metadata?.submitTime,
                    startTime: prepared.metadata?.startTime,
                    endTime: prepared.job.endTime,
                    workDir: resolvedWorkDir,
                    canonicalScriptPath: context.canonicalScriptPath,
                    editRoot: resolvedEditRoot,
                    submitLine: prepared.metadata?.submitLine,
                    scriptArgs: prepared.scriptArgs,
                    logPaths: context.logPaths,
                    logTail: context.logTail,
                    arrayMasterID: prepared.job.arrayMasterID,
                    arrayTaskIndex: prepared.job.arrayTaskIndex
                )
            )
        }
    }

    // MARK: - Metadata Parsing Helpers

    private static func mergeScontrolRow(_ line: String, into results: inout [String: SlurmJobMetadata]) {
        let fields = parseScontrolFields(line)
        guard let rawJobID = fields["JobId"],
              let jobID = SlurmTime.nonNullToken(rawJobID)
        else {
            return
        }

        var meta = results[jobID] ?? SlurmJobMetadata(jobID: jobID)
        if let rawSubmit = fields["SubmitTime"], let submitTime = SlurmTime.date(rawSubmit) {
            meta.submitTime = meta.submitTime ?? submitTime
        }
        if let rawStart = fields["StartTime"], let startTime = SlurmTime.date(rawStart) {
            meta.startTime = meta.startTime ?? startTime
        }
        if let rawWorkDir = fields["WorkDir"], let workDir = SlurmTime.nonNullToken(rawWorkDir) {
            meta.workDir = meta.workDir ?? workDir
        }
        if let rawCommand = fields["Command"], let command = SlurmTime.nonNullToken(rawCommand) {
            meta.scontrolCommand = meta.scontrolCommand ?? command
        }
        if let rawStdOut = fields["StdOut"], let stdOut = SlurmTime.nonNullToken(rawStdOut) {
            meta.scontrolStdOut = meta.scontrolStdOut ?? stdOut
        }
        if let rawStdErr = fields["StdErr"], let stdErr = SlurmTime.nonNullToken(rawStdErr) {
            meta.scontrolStdErr = meta.scontrolStdErr ?? stdErr
        }
        if let rawSubmitLine = fields["SubmitLine"], let submitLine = SlurmTime.nonNullToken(rawSubmitLine) {
            meta.submitLine = meta.submitLine ?? submitLine
        }
        results[jobID] = meta
    }

    private static func parseScontrolFields(_ line: String) -> [String: String] {
        var boundaries: [(key: String, keyStart: String.Index, valueStart: String.Index)] = []
        var index = line.startIndex

        while index < line.endIndex {
            let atBoundary = index == line.startIndex || line[line.index(before: index)] == " "
            if atBoundary, let eqIndex = line[index...].firstIndex(of: "=") {
                let candidateKey = String(line[index..<eqIndex])
                if !candidateKey.contains(" "), scontrolFieldNames.contains(candidateKey) {
                    let valueStart = line.index(after: eqIndex)
                    boundaries.append((key: candidateKey, keyStart: index, valueStart: valueStart))
                    index = valueStart
                    continue
                }
            }
            index = line.index(after: index)
        }

        var parsed: [String: String] = [:]
        parsed.reserveCapacity(boundaries.count)
        for idx in boundaries.indices {
            let current = boundaries[idx]
            let rawEnd = (idx + 1 < boundaries.count) ? boundaries[idx + 1].keyStart : line.endIndex
            let rawValue = String(line[current.valueStart..<rawEnd]).trimmingCharacters(in: .whitespaces)
            parsed[current.key] = rawValue
        }
        return parsed
    }

    private static func mergeSacctMetaRow(_ line: String, into results: inout [String: SlurmJobMetadata]) {
        let fields = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 4 else { return }
        let jobID = fields[0].trimmingCharacters(in: .whitespaces)
        guard !jobID.isEmpty else { return }

        var meta = results[jobID] ?? SlurmJobMetadata(jobID: jobID)
        if let submitTime = SlurmTime.date(fields[1]) {
            meta.submitTime = submitTime
        }
        if let startTime = SlurmTime.date(fields[2]) {
            meta.startTime = startTime
        }
        if let workDir = SlurmTime.nonNullToken(fields[3]) {
            meta.workDir = workDir
        }
        results[jobID] = meta
    }

    private static func mergeSubmitLineRow(_ line: String, into results: inout [String: SlurmJobMetadata]) {
        let parts = line.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return }
        let jobID = String(parts[0]).trimmingCharacters(in: .whitespaces)
        guard !jobID.isEmpty else { return }

        var meta = results[jobID] ?? SlurmJobMetadata(jobID: jobID)
        if let submitLine = SlurmTime.nonNullToken(String(parts[1])) {
            meta.submitLine = submitLine
        }
        results[jobID] = meta
    }

    // MARK: - Context & Target Helpers

    private static func extractOutputAndErrorPatterns(
        from submitLine: String?,
        scriptArgsCount: Int
    ) -> (stdOut: String?, stdErr: String?) {
        guard let submitLine, !submitLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (nil, nil)
        }
        let tokens = ShellQuoting.tokenize(submitLine)
        let trailingCount = scriptArgsCount + 1
        guard tokens.count >= trailingCount else { return (nil, nil) }

        var flagTokens = Array(tokens.dropLast(trailingCount))
        if flagTokens.last == "--" {
            flagTokens.removeLast()
        }

        var stdOut: String?
        var stdErr: String?
        var index = 0

        while index < flagTokens.count {
            let token = flagTokens[index]
            if token == "-o" || token == "--output" {
                if index + 1 < flagTokens.count {
                    stdOut = flagTokens[index + 1]
                    index += 2
                    continue
                }
            } else if token.hasPrefix("--output=") {
                stdOut = String(token.dropFirst("--output=".count))
            } else if token.hasPrefix("-o"), token.count > 2 {
                stdOut = String(token.dropFirst(2))
            } else if token == "-e" || token == "--error" {
                if index + 1 < flagTokens.count {
                    stdErr = flagTokens[index + 1]
                    index += 2
                    continue
                }
            } else if token.hasPrefix("--error=") {
                stdErr = String(token.dropFirst("--error=".count))
            } else if token.hasPrefix("-e"), token.count > 2 {
                stdErr = String(token.dropFirst(2))
            }
            index += 1
        }

        return (stdOut, stdErr)
    }

    private static func normalizeOptionalPath(_ path: String?, workDir: String) -> String {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return ""
        }
        if raw.hasPrefix("/") || workDir.isEmpty {
            return raw
        }
        let cleanWorkDir = workDir.hasSuffix("/") ? String(workDir.dropLast()) : workDir
        return "\(cleanWorkDir)/\(raw)"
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

    private static func decodeBase64UTF8(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              let data = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters)
        else {
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func fallbackRawState(for job: EndedJob) -> String {
        if let rawState = job.rawState, !rawState.isEmpty {
            return rawState
        }
        switch job.state {
        case .outOfMemory:
            return "OUT_OF_MEMORY"
        default:
            return job.state.rawValue.uppercased()
        }
    }

    // MARK: - Remote Bash Helpers

    private static let contextScriptHelpers = #"""
    _slurm_b64() {
      if base64 -w 0 </dev/null >/dev/null 2>&1; then
        base64 -w 0
      else
        base64 | tr -d '\r\n'
      fi
    }

    _slurm_expand_pattern() {
      _pat="$1"; _jid="$2"; _am="$3"; _ai="$4"; _jn="$5"; _un="$6"; _wd="$7"
      _out=""
      _i=0
      _len=${#_pat}
      while [ "$_i" -lt "$_len" ]; do
        _ch="${_pat:_i:1}"
        if [ "$_ch" = "%" ] && [ $((_i + 1)) -lt "$_len" ]; then
          _sp="${_pat:$((_i + 1)):1}"
          case "$_sp" in
            %) _out="${_out}%" ;;
            j|J) _out="${_out}${_jid}" ;;
            A) _out="${_out}${_am}" ;;
            a) _out="${_out}${_ai}" ;;
            x) _out="${_out}${_jn}" ;;
            u) _out="${_out}${_un}" ;;
            *) _out="${_out}%${_sp}" ;;
          esac
          _i=$((_i + 2))
        else
          _out="${_out}${_ch}"
          _i=$((_i + 1))
        fi
      done
      case "$_out" in
        /*) printf '%s' "$_out" ;;
        *)
          if [ -n "$_wd" ]; then
            printf '%s/%s' "${_wd%/}" "$_out"
          else
            printf '%s' "$_out"
          fi
          ;;
      esac
    }

    _slurm_tokenize_sbatch_line() {
      _s="$1"
      _toks=()
      _cur=""
      _in=0
      _mode="u"
      _idx=0
      _slen=${#_s}
      while [ "$_idx" -lt "$_slen" ]; do
        _c="${_s:_idx:1}"
        if [ "$_mode" = "s" ]; then
          if [ "$_c" = "'" ]; then
            _mode="u"
          else
            _cur="${_cur}${_c}"
          fi
          _idx=$((_idx + 1))
        elif [ "$_mode" = "d" ]; then
          if [ "$_c" = '"' ]; then
            _mode="u"
            _idx=$((_idx + 1))
          elif [ "$_c" = '\' ] && [ $((_idx + 1)) -lt "$_slen" ]; then
            _n="${_s:$((_idx + 1)):1}"
            case "$_n" in
              '"'|'\'|'$'|'`') _cur="${_cur}${_n}"; _idx=$((_idx + 2)) ;;
              *) _cur="${_cur}${_c}"; _idx=$((_idx + 1)) ;;
            esac
          else
            _cur="${_cur}${_c}"
            _idx=$((_idx + 1))
          fi
        else
          case "$_c" in
            ' '|$'\t')
              if [ "$_in" -eq 1 ]; then
                _toks+=("$_cur")
                _cur=""
                _in=0
              fi
              _idx=$((_idx + 1))
              ;;
            '#')
              break
              ;;
            "'")
              _in=1; _mode="s"; _idx=$((_idx + 1))
              ;;
            '"')
              _in=1; _mode="d"; _idx=$((_idx + 1))
              ;;
            '\')
              _in=1
              if [ $((_idx + 1)) -lt "$_slen" ]; then
                _cur="${_cur}${_s:$((_idx + 1)):1}"
                _idx=$((_idx + 2))
              else
                _cur="${_cur}${_c}"
                _idx=$((_idx + 1))
              fi
              ;;
            *)
              _in=1; _cur="${_cur}${_c}"; _idx=$((_idx + 1))
              ;;
          esac
        fi
      done
      if [ "$_in" -eq 1 ]; then
        _toks+=("$_cur")
      fi
    }

    _slurm_parse_sbatch_logs() {
      _script_file="$1"
      _SB_OUT=""
      _SB_ERR=""
      _sb_hdr='#SBATCH'
      while IFS= read -r _raw_line || [ -n "$_raw_line" ]; do
        _line="${_raw_line%$'\r'}"
        _trimmed="${_line#"${_line%%[![:space:]]*}"}"
        if [ -z "$_trimmed" ]; then
          continue
        fi
        case "$_trimmed" in
          "$_sb_hdr"*)
            _rest="${_trimmed#$_sb_hdr}"
            case "$_rest" in
              ' '*|$'\t'*)
                _slurm_tokenize_sbatch_line "$_rest"
                _ti=0
                _tc=${#_toks[@]}
                while [ "$_ti" -lt "$_tc" ]; do
                  _t="${_toks[$_ti]}"
                  case "$_t" in
                    -o|--output)
                      if [ $((_ti + 1)) -lt "$_tc" ]; then
                        _SB_OUT="${_toks[$((_ti + 1))]}"
                        _ti=$((_ti + 2))
                        continue
                      fi
                      ;;
                    --output=*)
                      _SB_OUT="${_t#--output=}"
                      ;;
                    -o?*)
                      _SB_OUT="${_t#-o}"
                      ;;
                    -e|--error)
                      if [ $((_ti + 1)) -lt "$_tc" ]; then
                        _SB_ERR="${_toks[$((_ti + 1))]}"
                        _ti=$((_ti + 2))
                        continue
                      fi
                      ;;
                    --error=*)
                      _SB_ERR="${_t#--error=}"
                      ;;
                    -e?*)
                      _SB_ERR="${_t#-e}"
                      ;;
                  esac
                  _ti=$((_ti + 1))
                done
                ;;
            esac
            ;;
          '#'*)
            continue
            ;;
          *)
            break
            ;;
        esac
      done < "$_script_file"
    }

    _slurm_inspect_target() {
      _JOB_ID="$1"; _JOB_NAME="$2"; _WORK_DIR="$3"; _RAW_SCRIPT="$4"
      _ARR_MASTER="$5"; _ARR_INDEX="$6"; _USER_NAME="$7"
      _SC_ERR="$8"; _SC_OUT="$9"; _CLI_ERR="${10}"; _CLI_OUT="${11}"; _DEF_LOG="${12}"

      case "$_RAW_SCRIPT" in
        /*) _SCRIPT_CAND="$_RAW_SCRIPT" ;;
        *)
          if [ -n "$_WORK_DIR" ]; then
            _SCRIPT_CAND="${_WORK_DIR%/}/$_RAW_SCRIPT"
          else
            _SCRIPT_CAND="$_RAW_SCRIPT"
          fi
          ;;
      esac

      _CANON_SCRIPT=$(realpath -m "$_SCRIPT_CAND" 2>/dev/null || readlink -f "$_SCRIPT_CAND" 2>/dev/null || printf '%s' "$_SCRIPT_CAND")
      _SCRIPT_DIR=$(dirname "$_CANON_SCRIPT")

      _SB_OUT=""
      _SB_ERR=""
      if [ -f "$_CANON_SCRIPT" ]; then
        _EXISTS=1
        _EDIT_ROOT=$(git -C "$_SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$_SCRIPT_DIR")
        if [ -z "$_SC_ERR" ] || [ -z "$_SC_OUT" ]; then
          _slurm_parse_sbatch_logs "$_CANON_SCRIPT"
        fi
      else
        _EXISTS=0
        _EDIT_ROOT="$_SCRIPT_DIR"
      fi

      _ERR_PATH="$_SC_ERR"
      if [ -z "$_ERR_PATH" ]; then
        if [ -n "$_CLI_ERR" ]; then
          _ERR_PATH="$_CLI_ERR"
        elif [ -n "$_SB_ERR" ]; then
          _ERR_PATH=$(_slurm_expand_pattern "$_SB_ERR" "$_JOB_ID" "$_ARR_MASTER" "$_ARR_INDEX" "$_JOB_NAME" "$_USER_NAME" "$_WORK_DIR")
        fi
      fi

      _OUT_PATH="$_SC_OUT"
      if [ -z "$_OUT_PATH" ]; then
        if [ -n "$_CLI_OUT" ]; then
          _OUT_PATH="$_CLI_OUT"
        elif [ -n "$_SB_OUT" ]; then
          _OUT_PATH=$(_slurm_expand_pattern "$_SB_OUT" "$_JOB_ID" "$_ARR_MASTER" "$_ARR_INDEX" "$_JOB_NAME" "$_USER_NAME" "$_WORK_DIR")
        else
          _OUT_PATH="$_DEF_LOG"
        fi
      fi

      _FOUND_LOGS=()
      for _cand in "$_ERR_PATH" "$_OUT_PATH" "$_DEF_LOG"; do
        if [ -n "$_cand" ] && [ -f "$_cand" ]; then
          _dup=0
          if [ "${#_FOUND_LOGS[@]}" -gt 0 ]; then
            for _seen in "${_FOUND_LOGS[@]}"; do
              if [ "$_seen" = "$_cand" ]; then
                _dup=1
                break
              fi
            done
          fi
          if [ "$_dup" -eq 0 ]; then
            _FOUND_LOGS+=("$_cand")
          fi
        fi
      done

      _NONEMPTY_LOGS=()
      if [ "${#_FOUND_LOGS[@]}" -gt 0 ]; then
        for _lf in "${_FOUND_LOGS[@]}"; do
          if [ -s "$_lf" ]; then
            _NONEMPTY_LOGS+=("$_lf")
          fi
        done
      fi

      _TAIL_B64=""
      _N=${#_NONEMPTY_LOGS[@]}
      if [ "$_N" -eq 1 ]; then
        _TAIL_B64=$(tail -n 200 "${_NONEMPTY_LOGS[0]}" 2>/dev/null | tail -c 32768 | _slurm_b64)
      elif [ "$_N" -gt 1 ]; then
        _LINES_PER=$(( (200 - 2 * _N) / _N ))
        if [ "$_LINES_PER" -lt 1 ]; then
          _LINES_PER=1
        fi
        _BYTES_PER=$(( (32768 - 512 * _N) / _N ))
        if [ "$_BYTES_PER" -lt 512 ]; then
          _BYTES_PER=$((32768 / _N))
        fi
        _TAIL_B64=$({
          _ri=$((_N - 1))
          while [ "$_ri" -ge 0 ]; do
            _lf="${_NONEMPTY_LOGS[$_ri]}"
            printf '=== %s ===\n' "$_lf"
            tail -n "$_LINES_PER" "$_lf" 2>/dev/null | tail -c "$_BYTES_PER"
            printf '\n'
            _ri=$((_ri - 1))
          done
        } | tail -c 32768 | _slurm_b64)
      fi

      printf '@@CTX_START %s\n' "$_JOB_ID"
      printf 'SCRIPT=%s\n' "$_CANON_SCRIPT"
      printf 'EXISTS=%s\n' "$_EXISTS"
      printf 'EDIT_ROOT=%s\n' "$_EDIT_ROOT"
      if [ "${#_FOUND_LOGS[@]}" -gt 0 ]; then
        for _lf in "${_FOUND_LOGS[@]}"; do
          printf 'LOG_PATH=%s\n' "$_lf"
        done
      fi
      printf 'TAIL_B64=%s\n' "$_TAIL_B64"
      printf '@@CTX_END\n'
    }
    """#
}
