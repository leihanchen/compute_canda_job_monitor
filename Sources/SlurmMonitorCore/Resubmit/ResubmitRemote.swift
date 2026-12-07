import Foundation

/// Resource request used for `sbatch --test-only` on a candidate cluster (copied from the pending `ActiveJob`).
public struct TestOnlyRequest: Equatable, Sendable {
    public var account: String?
    public var timeLimit: TimeInterval?
    public var nodes: Int?
    public var cpus: Int?
    public var memory: String?
    public var gpus: Int?

    public init(
        account: String? = nil,
        timeLimit: TimeInterval? = nil,
        nodes: Int? = nil,
        cpus: Int? = nil,
        memory: String? = nil,
        gpus: Int? = nil
    ) {
        self.account = account
        self.timeLimit = timeLimit
        self.nodes = nodes
        self.cpus = cpus
        self.memory = memory
        self.gpus = gpus
    }

    public init(job: ActiveJob) {
        self.init(
            account: job.account,
            timeLimit: job.timeLimit,
            nodes: job.nodes,
            cpus: job.cpus,
            memory: job.memory,
            gpus: job.gpus
        )
    }

    /// `sbatch` option tokens. Partition is deliberately omitted so each cluster picks its own.
    public var arguments: [String] {
        var args: [String] = []
        if let account, !account.isEmpty { args.append("--account=\(account)") }
        if let timeLimit { args.append("--time=\(Self.slurmDuration(timeLimit))") }
        let nodeCount = max(1, nodes ?? 1)
        args.append("--nodes=\(nodeCount)")
        args.append("--ntasks=\(nodeCount)")
        if let cpus { args.append("--cpus-per-task=\(max(1, cpus / nodeCount))") }
        if var memory, !memory.isEmpty {
            var perCPU = false
            if memory.hasSuffix("c") {
                perCPU = true
                memory.removeLast()
            } else if memory.hasSuffix("n") {
                memory.removeLast()
            }
            args.append(perCPU ? "--mem-per-cpu=\(memory)" : "--mem=\(memory)")
        }
        if let gpus, gpus > 0 { args.append("--gpus=\(gpus)") }
        return args
    }

    /// Formats seconds as Slurm `D-HH:MM:SS`.
    public static func slurmDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        let secs = total % 60
        return String(format: "%d-%02d:%02d:%02d", days, hours, minutes, secs)
    }
}

/// Result of probing the source repository folder on the source cluster.
public struct RepoProbe: Equatable, Sendable {
    public var bytes: Int64
    public var fileCount: Int
    /// Path to `editRoot` as the user sees it (for example `/project/def-pi/...`), when it could be derived.
    public var logicalRoot: String?
    public var scriptText: String
}

public enum PathState: String, Equatable, Sendable {
    case exists
    case creatable
    case blocked
}

/// Parsed output of the one-shot candidate probe (path check + `diskusage_report` + `sbatch --test-only`).
public struct CandidateProbe: Equatable, Sendable {
    public var clusterNow: Date?
    public var path: PathState
    public var disk: [DiskUsageRow]
    public var testOnly: TestOnlyResult
}

public enum SideState: Equatable, Sendable {
    case pending
    case started(Date?)
    case gone
}

public enum ScancelResult: Equatable, Sendable {
    case ok
    case error(String)
}

public enum SubmitResult: Equatable, Sendable {
    case job(String)
    case error(String)
}

/// One place a cluster keeps the user's files, with every spelling of its path.
public struct StorageRoot: Equatable, Sendable {
    /// Matches across clusters: `home`, `scratch`, or `project/<group>` (for example `project/def-pi`).
    public var key: String
    /// The path the user sees: `$HOME`, the scratch directory, or `/project/<group>`.
    public var path: String
    /// Other paths to the same directory: its `readlink -f` result and `~/projects/<group>`.
    public var aliases: [String]

    public init(key: String, path: String, aliases: [String] = []) {
        self.key = key
        self.path = path
        self.aliases = aliases
    }

    var prefixes: [String] { [path] + aliases }
}

/// Where a cluster keeps the user's files, and which Slurm accounts the user may charge there, found once per cluster over ssh.
public struct StorageRoots: Equatable, Sendable {
    public var roots: [StorageRoot]
    /// The user's Slurm associations (`sacctmgr show assoc`), for example `def-pi_cpu` and `def-pi_gpu`; empty when unknown.
    public var accounts: [String]

    public init(_ roots: [StorageRoot] = [], accounts: [String] = []) {
        self.roots = roots
        self.accounts = accounts
    }

    public func root(forKey key: String) -> StorageRoot? {
        roots.first { $0.key == key }
    }

    /// The root containing `path`. The longest matching prefix wins, so `~/projects/def-pi/x` is project storage, not home.
    public func root(containing path: String) -> StorageRoot? {
        var best: (root: StorageRoot, length: Int)?
        for root in roots {
            for prefix in root.prefixes where ResubmitPaths.isInside(path, prefix) && prefix.count > (best?.length ?? -1) {
                best = (root, prefix.count)
            }
        }
        return best?.root
    }
}

/// Re-roots paths from a source cluster's storage root onto the matching root of the destination
/// (for example `/home/leihan` on one cluster becomes `/home/l/leihan` on another).
public struct PathMapping: Codable, Equatable, Sendable {
    public var sourcePrefixes: [String]
    public var destinationRoot: String

    public init(sourcePrefixes: [String], destinationRoot: String) {
        self.sourcePrefixes = sourcePrefixes
        self.destinationRoot = destinationRoot
    }

    /// `path` on the destination, or `nil` when it is not inside the source root.
    public func apply(_ path: String) -> String? {
        let inside = sourcePrefixes.filter { ResubmitPaths.isInside(path, $0) }
        guard let prefix = inside.max(by: { $0.count < $1.count }) else { return nil }
        return destinationRoot + path.dropFirst(prefix.count)
    }

    /// Like `apply`, but leaves paths outside the source root (and relative paths) unchanged.
    public func rewrite(_ path: String) -> String {
        apply(path) ?? path
    }
}

public enum PathMappingError: Error, Equatable, Sendable {
    case outsideKnownRoots(String)
    case missingOnDestination(String)

    public var message: String {
        switch self {
        case .outsideKnownRoots(let path):
            return "\(path) is outside the home, project and scratch storage"
        case .missingOnDestination(let key):
            return "no \(key) storage on this cluster"
        }
    }
}

/// Remembers each cluster's storage roots, so the ssh probe runs once per cluster.
public actor StorageRootsCache {
    private var byCluster: [UUID: StorageRoots] = [:]

    public init() {}

    /// Cached roots, or a fresh probe over `transport`; `nil` when the probe output was incomplete.
    public func roots(for config: ClusterConfig, transport: ClusterTransport, timeout: TimeInterval) async throws -> StorageRoots? {
        if let cached = byCluster[config.id] { return cached }
        let output = try await transport.run(ResubmitRemote.storageRootsScript(), timeout: timeout)
        guard let roots = ResubmitRemote.parseStorageRoots(output) else { return nil }
        byCluster[config.id] = roots
        return roots
    }
}

/// Remote shell script builders and parsers for the cross-cluster resubmission pipeline.
public enum ResubmitRemote {
    private static func q(_ value: String) -> String {
        ShellQuoting.singleQuote(value)
    }

    // MARK: Source repository probe

    public static func repoProbeScript(editRoot: String, workDir: String, scriptPath: String) -> String {
        #"""
        ROOT=\#(q(editRoot))
        WORK=\#(q(workDir))
        SCRIPT=\#(q(scriptPath))
        echo '@@REPO'
        echo "BYTES=$(du -sb "$ROOT" 2>/dev/null | cut -f1)"
        echo "FILES=$(find "$ROOT" 2>/dev/null | wc -l | tr -d ' ')"
        LOGICAL=""
        a="$WORK"
        while [ -n "$a" ] && [ "$a" != "/" ]; do
          if [ "$(readlink -f "$a" 2>/dev/null)" = "$ROOT" ]; then LOGICAL="$a"; break; fi
          a=$(dirname "$a")
        done
        echo "LOGICAL_ROOT=$LOGICAL"
        echo '@@SCRIPT_B64'
        base64 < "$SCRIPT" 2>/dev/null | tr -d '\n'
        echo
        echo '@@END'
        """#
    }

    public static func parseRepoProbe(_ output: String) -> RepoProbe? {
        var bytes: Int64?
        var files: Int?
        var logical: String?
        var scriptB64 = ""
        var section = ""
        var sawEnd = false

        for raw in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            switch line {
            case "@@REPO", "@@SCRIPT_B64":
                section = line
                continue
            case "@@END":
                sawEnd = true
                continue
            default:
                break
            }
            if section == "@@REPO" {
                if line.hasPrefix("BYTES=") { bytes = Int64(line.dropFirst("BYTES=".count)) }
                if line.hasPrefix("FILES=") { files = Int(line.dropFirst("FILES=".count)) }
                if line.hasPrefix("LOGICAL_ROOT=") {
                    let value = String(line.dropFirst("LOGICAL_ROOT=".count))
                    logical = value.isEmpty ? nil : value
                }
            } else if section == "@@SCRIPT_B64", !line.isEmpty {
                scriptB64 += line
            }
        }

        guard sawEnd, let bytes, let files else { return nil }
        let text = Data(base64Encoded: scriptB64).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return RepoProbe(bytes: bytes, fileCount: files, logicalRoot: logical, scriptText: text)
    }

    // MARK: Storage roots

    /// Lists `key|path|readlink -f path` for home, scratch and the user's own project groups, then the user's Slurm accounts.
    /// Never lists `/project/*`: that holds every group on the cluster (17,935 directories, about a minute, on nibi).
    public static func storageRootsScript() -> String {
        #"""
        echo '@@ROOTS'
        emit() { [ -d "$2" ] && echo "$1|$2|$(readlink -f "$2" 2>/dev/null)"; return 0; }
        emit home "$HOME"
        emit scratch "$SCRATCH"
        emit scratch "$HOME/scratch"
        emit scratch "/scratch/$USER"
        for g in $(id -Gn); do emit "project/$g" "/project/$g"; done
        for d in "$HOME"/projects/*; do
          case "${d##*/}" in *[!0-9]*) emit "project/${d##*/}" "$d" ;; esac
        done
        echo '@@ACCOUNTS'
        sacctmgr -n -P show assoc user="$USER" format=account 2>/dev/null
        echo '@@END'
        """#
    }

    /// The first line for a key sets its path; later lines (and every physical path) become aliases.
    public static func parseStorageRoots(_ output: String) -> StorageRoots? {
        var order: [String] = []
        var byKey: [String: StorageRoot] = [:]
        var accounts: [String] = []
        var inRoots = false
        var inAccounts = false
        var sawEnd = false

        for raw in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "@@ROOTS" { inRoots = true; continue }
            if line == "@@ACCOUNTS" { inRoots = false; inAccounts = true; continue }
            if line == "@@END" { sawEnd = true; inAccounts = false; continue }
            if inAccounts {
                if !line.isEmpty, !line.contains(where: \.isWhitespace), !accounts.contains(line) { accounts.append(line) }
                continue
            }
            let fields = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard inRoots, fields.count == 3, fields[1].hasPrefix("/") else { continue }
            let key = fields[0]
            if byKey[key] == nil {
                order.append(key)
                byKey[key] = StorageRoot(key: key, path: fields[1])
            }
            for path in fields[1...] where path.hasPrefix("/") && path != byKey[key]?.path && byKey[key]?.aliases.contains(path) == false {
                byKey[key]?.aliases.append(path)
            }
        }

        guard sawEnd, byKey["home"] != nil else { return nil }
        return StorageRoots(order.compactMap { byKey[$0] }, accounts: accounts)
    }

    // MARK: Candidate probe

    public static func candidateProbeScript(destinationPath: String, request: TestOnlyRequest) -> String {
        let sbatch = (["sbatch", "--test-only"] + request.arguments + ["--wrap=true"]).map(q).joined(separator: " ")
        return #"""
        DEST=\#(q(destinationPath))
        echo '@@NOW'
        date +%Y-%m-%dT%H:%M:%S
        echo '@@PATH'
        if [ -d "$DEST" ]; then
          if [ -w "$DEST" ]; then echo EXISTS; else echo BLOCKED; fi
        else
          a=$(dirname "$DEST")
          while [ ! -d "$a" ] && [ "$a" != "/" ]; do a=$(dirname "$a"); done
          if [ -w "$a" ]; then echo CREATABLE; else echo BLOCKED; fi
        fi
        echo '@@DISK'
        diskusage_report 2>&1
        echo '@@TESTONLY'
        \#(sbatch) 2>&1
        echo '@@END'
        """#
    }

    public static func parseCandidateProbe(_ output: String) -> CandidateProbe? {
        let sections = splitSections(output, markers: ["@@NOW", "@@PATH", "@@DISK", "@@TESTONLY"])
        guard sections.sawEnd else { return nil }
        let now = sections.bodies["@@NOW"].flatMap { SlurmTime.date($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let pathText = (sections.bodies["@@PATH"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let path = PathState(rawValue: pathText.lowercased()) ?? .blocked
        let disk = DiskUsageReportParser.parse(sections.bodies["@@DISK"] ?? "")
        let testOnly = SbatchTestOnlyParser.parse(sections.bodies["@@TESTONLY"] ?? "")
        return CandidateProbe(clusterNow: now, path: path, disk: disk, testOnly: testOnly)
    }

    // MARK: Destination actions

    public static func mkdirScript(path: String) -> String {
        #"""
        if mkdir -p \#(q(path)) 2>/dev/null; then echo '@@OK'; else echo '@@ERR mkdir failed'; fi
        echo '@@END'
        """#
    }

    public static func parseOK(_ output: String) -> Result<Void, GlobusError> {
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "@@OK" { return .success(()) }
            if line.hasPrefix("@@ERR") {
                return .failure(.commandFailed(String(line.dropFirst("@@ERR".count)).trimmingCharacters(in: .whitespaces)))
            }
        }
        return .failure(.malformedOutput("no @@OK or @@ERR marker"))
    }

    /// Idempotent submit: reuses an already-tagged job if a previous attempt was accepted but not saved.
    public static func submitScript(workDir: String, command: String, commentTag: String) -> String {
        #"""
        cd \#(q(workDir)) || { echo '@@ERR cd failed'; echo '@@END'; exit 0; }
        EXISTING=$(squeue -u "$USER" -h -o '%i|%k' 2>/dev/null | awk -F'|' -v t=\#(q(commentTag)) '$2==t {print $1; exit}')
        if [ -n "$EXISTING" ]; then echo "@@JOB $EXISTING"; echo '@@END'; exit 0; fi
        OUT=$(\#(command) 2>&1)
        RC=$?
        ID=$(printf '%s\n' "$OUT" | awk '
          /Submitted batch job / { for (i = 1; i <= NF; i++) if ($(i) ~ /^[0-9]+$/) id = $(i) }
          /^[0-9]+([;].*)?$/ { id = $1; sub(/;.*/, "", id) }
          END { print id }
        ')
        if [ $RC -eq 0 ] && [ -n "$ID" ]; then echo "@@JOB $ID"
        elif [ $RC -eq 0 ]; then echo "@@ERR unparseable job id: $(echo "$OUT" | tr '\n' ' ')"
        else echo "@@ERR $(echo "$OUT" | tr '\n' ' ')"; fi
        echo '@@END'
        """#
    }

    public static func parseSubmit(_ output: String) -> SubmitResult? {
        var sawEnd = false
        var result: SubmitResult?
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "@@END" { sawEnd = true; continue }
            if line.hasPrefix("@@JOB ") {
                let rest = String(line.dropFirst("@@JOB ".count))
                result = jobID(in: rest).map(SubmitResult.job) ?? .error("unparseable job id: \(line)")
            } else if line.hasPrefix("@@ERR") {
                result = .error(String(line.dropFirst("@@ERR".count)).trimmingCharacters(in: .whitespaces))
            } else if case .error(let message) = result, message.hasPrefix("unparseable job id:"), let id = jobID(in: line) {
                result = .job(id)
            }
        }
        return sawEnd ? result : nil
    }

    /// The numeric id from `Submitted batch job N` or a bare `sbatch --parsable` token (`N` or `N;cluster`).
    /// Ignores advisory `sbatch: NOTE:` text (which can mention values like 1024M).
    static func jobID(in text: String) -> String? {
        if let match = text.range(of: #"Submitted batch job [0-9]+"#, options: .regularExpression),
           let id = text[match].split(separator: " ").last, id.allSatisfy(\.isNumber) {
            return String(id)
        }
        for token in text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).reversed() {
            let core = token.split(separator: ";").first.map(String.init) ?? ""
            if !core.isEmpty, core.allSatisfy(\.isNumber) { return core }
        }
        return nil
    }

    /// Looks up a copy already accepted under `commentTag` without submitting again.
    public static func lookupTaggedJobScript(commentTag: String) -> String {
        #"""
        EXISTING=$(squeue -u "$USER" -h -o '%i|%k' 2>/dev/null | awk -F'|' -v t=\#(q(commentTag)) '$2==t {print $1; exit}')
        if [ -n "$EXISTING" ]; then echo "@@JOB $EXISTING"; else echo '@@ERR no tagged job'; fi
        echo '@@END'
        """#
    }

    public static func scancelScript(jobID: String) -> String {
        #"""
        OUT=$(scancel \#(q(jobID)) 2>&1)
        RC=$?
        if [ $RC -eq 0 ]; then echo '@@OK'; else echo "@@ERR $(echo "$OUT" | tr '\n' ' ')"; fi
        echo '@@END'
        """#
    }

    public static func parseScancel(_ output: String) -> ScancelResult? {
        var sawEnd = false
        var result: ScancelResult?
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "@@END" { sawEnd = true }
            if line == "@@OK" { result = .ok }
            if line.hasPrefix("@@ERR") {
                result = .error(String(line.dropFirst("@@ERR".count)).trimmingCharacters(in: .whitespaces))
            }
        }
        return sawEnd ? result : nil
    }

    // MARK: Race status

    public static func sideStateScript(jobID: String) -> String {
        #"""
        echo '@@SQUEUE'
        squeue -h -j \#(q(jobID)) -o '%i|%T|%S' 2>&1 || true
        echo '@@SACCT'
        sacct -j \#(q(jobID)) -X -n -P -o JobID,State,Start 2>&1 || true
        echo '@@END'
        """#
    }

    public static func parseSideState(_ output: String) -> SideState? {
        let sections = splitSections(output, markers: ["@@SQUEUE", "@@SACCT"])
        guard sections.sawEnd else { return nil }

        var startedDates: [Date] = []
        var anyStarted = false
        var anyPending = false
        var sawError = false

        for line in (sections.bodies["@@SQUEUE"] ?? "").split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3 else {
                // `squeue -j` prints this for a job that already left the queue; anything else means "don't know".
                if !line.lowercased().contains("invalid job id") { sawError = true }
                continue
            }
            if JobState(slurm: fields[1]) == .pending {
                anyPending = true
            } else {
                anyStarted = true
                if let date = SlurmTime.date(fields[2]) { startedDates.append(date) }
            }
        }

        for line in (sections.bodies["@@SACCT"] ?? "").split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3 else {
                sawError = true
                continue
            }
            let state = JobState(slurm: fields[1])
            let start = SlurmTime.date(fields[2])
            if state == .pending { continue }
            if state == .cancelled, start == nil { continue }
            anyStarted = true
            if let start { startedDates.append(start) }
        }

        if anyStarted { return .started(startedDates.min()) }
        if anyPending { return .pending }
        return sawError ? nil : .gone
    }

    // MARK: Helpers

    private static func splitSections(
        _ output: String,
        markers: [String]
    ) -> (bodies: [String: String], sawEnd: Bool) {
        var bodies: [String: String] = [:]
        var current: String?
        var sawEnd = false
        for raw in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : String(raw)
            let marker = line.trimmingCharacters(in: .whitespaces)
            if marker == "@@END" {
                sawEnd = true
                current = nil
            } else if markers.contains(marker) {
                current = marker
                bodies[marker] = ""
            } else if let current {
                bodies[current, default: ""] += line + "\n"
            }
        }
        return (bodies, sawEnd)
    }
}

/// Path-mapping and submit-command helpers.
public enum ResubmitPaths {
    /// `true` when `path` is `prefix` or sits below it.
    static func isInside(_ path: String, _ prefix: String) -> Bool {
        path == prefix || path.hasPrefix(prefix + "/")
    }

    /// Re-roots `canonicalScript` from the physical repo root onto the logical one.
    public static func logicalScriptPath(canonicalScript: String, physicalRoot: String, logicalRoot: String) -> String {
        guard canonicalScript.hasPrefix(physicalRoot + "/") else { return canonicalScript }
        return logicalRoot + canonicalScript.dropFirst(physicalRoot.count)
    }

    /// Maps `path` from the source cluster's storage root onto the same root of the destination.
    /// A project group the destination lacks falls back to the group a pairing names for that cluster.
    public static func mapping(
        for path: String,
        from source: StorageRoots,
        to destination: StorageRoots,
        pairings: [ProjectGroupPairing] = [],
        sourceCluster: String = "",
        destinationCluster: String = ""
    ) -> Result<PathMapping, PathMappingError> {
        guard let root = source.root(containing: path) else { return .failure(.outsideKnownRoots(path)) }
        let groupPrefix = "project/"
        let paired = root.key.hasPrefix(groupPrefix)
            ? pairings.lazy
                .compactMap { $0.pairedGroup(for: String(root.key.dropFirst(groupPrefix.count)), from: sourceCluster, to: destinationCluster) }
                .compactMap { destination.root(forKey: groupPrefix + $0) }
                .first
            : nil
        guard let target = destination.root(forKey: root.key) ?? paired else { return .failure(.missingOnDestination(root.key)) }
        return .success(PathMapping(sourcePrefixes: root.prefixes, destinationRoot: target.path))
    }

    /// Re-roots the path options of a submit line (`--chdir`/`-D`, `--output`/`-o`, `--error`/`-e`) that sit before the script.
    public static func rewriteSubmitLine(_ submitLine: String, using mapping: PathMapping) -> String {
        guard case .script(_, let scriptArgs) = SbatchCommandBuilder.extractScript(submitLine: submitLine, scontrolCommand: nil) else {
            return submitLine
        }
        var tokens = ShellQuoting.tokenize(submitLine)
        let scriptIndex = tokens.count - scriptArgs.count - 1
        let longFlags = ["--chdir=", "--output=", "--error="]
        let separateFlags: Set<String> = ["--chdir", "-D", "--output", "-o", "--error", "-e"]

        var index = 0
        while index < scriptIndex {
            if let prefix = longFlags.first(where: { tokens[index].hasPrefix($0) }) {
                tokens[index] = prefix + mapping.rewrite(String(tokens[index].dropFirst(prefix.count)))
            } else if separateFlags.contains(tokens[index]), index + 1 < scriptIndex {
                tokens[index + 1] = mapping.rewrite(tokens[index + 1])
                index += 1
            }
            index += 1
        }
        // Partition names are cluster-local; the destination's default/router must choose.
        tokens = stripClusterLocalFlags(tokens, scriptIndex: scriptIndex)
        return tokens.map(ShellQuoting.singleQuote).joined(separator: " ")
    }

    /// Drops `--partition`/`-p` (and a following value) that appear before the script token.
    public static func stripClusterLocalFlags(_ tokens: [String], scriptIndex: Int) -> [String] {
        var result: [String] = []
        var index = 0
        while index < tokens.count {
            if index < scriptIndex {
                let token = tokens[index]
                if token.hasPrefix("--partition=") || token.hasPrefix("-p=") {
                    index += 1
                    continue
                }
                if token == "--partition" || token == "-p" {
                    index += 1
                    if index < scriptIndex {
                        index += 1
                    }
                    continue
                }
            }
            result.append(tokens[index])
            index += 1
        }
        return result
    }

    /// Extracts the value of `-a`, `--array`, or `--array=` from a submit line.
    public static func arrayRange(fromSubmitLine submitLine: String?) -> String? {
        guard let submitLine else { return nil }
        let tokens = ShellQuoting.tokenize(submitLine)
        for (index, token) in tokens.enumerated() {
            if token.hasPrefix("--array=") { return String(token.dropFirst("--array=".count)) }
            if (token == "--array" || token == "-a"), index + 1 < tokens.count { return tokens[index + 1] }
        }
        return nil
    }

    /// Absolute paths in `scriptText` (including `#SBATCH` lines) that are outside every root and not system paths.
    public static func outsidePaths(inScript scriptText: String, roots: [String]) -> [String] {
        let systemPrefixes = ["/usr", "/bin", "/sbin", "/lib", "/lib64", "/etc", "/dev", "/proc", "/sys", "/tmp", "/opt", "/var", "/run", "/cvmfs"]
        guard let regex = try? NSRegularExpression(pattern: #"(?:^|[\s"'=:(])(/[^\s"'$;|&)<>`]+)"#) else { return [] }
        var found = Set<String>()

        for rawLine in scriptText.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#"), !line.hasPrefix("#SBATCH") { continue }
            let range = NSRange(line.startIndex..., in: line)
            for match in regex.matches(in: line, range: range) {
                guard let pathRange = Range(match.range(at: 1), in: line) else { continue }
                var path = String(line[pathRange])
                while let last = path.last, ".,".contains(last) { path.removeLast() }
                let isSystem = systemPrefixes.contains { path == $0 || path.hasPrefix($0 + "/") }
                let isInside = roots.contains { path == $0 || path.hasPrefix($0 + "/") }
                if !isSystem, !isInside { found.insert(path) }
            }
        }
        return found.sorted()
    }

    /// Builds the quoted `sbatch --parsable ...` command for the copy on the destination, tagged with the move's comment.
    /// The work directory, script and path options are re-rooted with the move's `pathMapping`.
    public static func submitCommand(for move: ResubmitMove) -> String? {
        guard let source = move.scriptPath, let workDir = move.workDir, let editRoot = move.editRoot,
              let mapping = move.pathMapping
        else {
            return nil
        }
        let scriptPath = mapping.rewrite(source)
        let task = FailedTaskSpec(
            jobID: move.originalJobID,
            jobName: move.jobName,
            rawState: "PENDING",
            exitCode: "0:0",
            workDir: mapping.rewrite(workDir),
            canonicalScriptPath: scriptPath,
            editRoot: mapping.rewrite(editRoot),
            submitLine: move.submitLine.map { rewriteSubmitLine($0, using: mapping) },
            scriptArgs: move.scriptArgs,
            arrayMasterID: move.arrayRange == nil ? nil : move.originalJobID,
            arrayTaskIndex: move.arrayRange
        )
        guard let command = SbatchCommandBuilder.buildResubmitPlan(for: [task]).commands.first?.command else {
            return nil
        }
        // Insert the tag (and the destination account) just before the script so they override the submit line's own.
        let scriptToken = " " + ShellQuoting.singleQuote(scriptPath)
        guard command.hasPrefix("'sbatch' '--parsable'"),
              let scriptRange = command.range(of: scriptToken)
        else {
            return nil
        }
        let account = move.destinationAccount.map { " " + ShellQuoting.singleQuote("--account=\($0)") } ?? ""
        let comment = " " + ShellQuoting.singleQuote("--comment=\(move.commentTag)")
        return String(command[..<scriptRange.lowerBound]) + account + comment + String(command[scriptRange.lowerBound...])
    }
}
