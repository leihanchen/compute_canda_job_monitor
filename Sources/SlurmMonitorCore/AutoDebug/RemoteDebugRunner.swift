#if os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// Parsed remote execution status for a single detached auto-debug round.
public enum RemotePollStatus: Equatable, Sendable {
    case running(progress: String?)
    case fixed(summary: DebugRoundSummary, resubmittedJobIDs: [String])
    case awaitingBatchApproval(summary: DebugRoundSummary)
    case unfixable(summary: DebugRoundSummary)
    case failed(error: String)
    case cancelled
    case timedOut
    case missing
}

/// Errors thrown when parsing remote launch or `sbatch` resubmission outputs.
public enum RemoteDebugRunnerError: Error, Equatable, Sendable {
    case malformedLaunchOutput
    case batchSubmitFailed(String)
}

/// Builds remote preflight, detached agent runner, polling, cancel, approval, and rollback scripts.
public enum RemoteDebugRunner {
    /// Relative directory under `$HOME` on the cluster storing detached debug sessions and locks.
    public static let stateRootRelative = ".slurm-monitor-agent"

    /// Hard execution timeout in seconds for each remote coding agent invocation.
    public static let roundTimeoutSeconds = 900

    /// JSON Schema enforced on both Codex (`--output-schema`) and Grok (`--json-schema`) verdicts.
    public static let verdictJSONSchema = #"{"type":"object","additionalProperties":false,"required":["verdict","rootCause","summary","filesModified","verificationNotes"],"properties":{"verdict":{"type":"string","enum":["fixed","unfixable"]},"rootCause":{"type":"string"},"summary":{"type":"string"},"filesModified":{"type":"array","items":{"type":"string"}},"verificationNotes":{"type":"string"}}}"#

    // MARK: - Preflight

    /// Generates a non-failing remote `bash -l` preflight script for `agent` in `workDir`.
    public static func preflightScript(
        agent: CodingAgentKind,
        workDir: String,
        allowUnsandboxedCodex: Bool
    ) -> String {
        let quotedWorkDir = ShellQuoting.singleQuote(workDir)
        switch agent {
        case .codex:
            var lines = [
                "WORKDIR=\(quotedWorkDir)",
                "if ! command -v codex >/dev/null 2>&1; then",
                "  printf '@@PREFLIGHT_MISSING codex\\n'",
                "  exit 0",
                "fi",
                "if ! codex login status >/dev/null 2>&1 && [ -z \"${OPENAI_API_KEY:-}\" ] && [ -z \"${CODEX_API_KEY:-}\" ]; then",
                "  printf '@@PREFLIGHT_UNAUTH codex\\n'",
                "  exit 0",
                "fi"
            ]
            if !allowUnsandboxedCodex {
                lines.append(contentsOf: [
                    "[ -d \"$WORKDIR\" ] || WORKDIR=\"$HOME\"",
                    "if codex sandbox --help >/dev/null 2>&1; then",
                    "  _sb_err=\"$(codex sandbox -c 'sandbox_mode=\"workspace-write\"' -C \"$WORKDIR\" /bin/true 2>&1)\"",
                    "  if [ $? -ne 0 ]; then",
                    "    printf '@@PREFLIGHT_SANDBOX_BLOCKED codex\\n%s\\n' \"$_sb_err\"",
                    "    exit 0",
                    "  fi",
                    "fi"
                ])
            }
            lines.append("printf '@@PREFLIGHT_OK codex\\n'")
            return lines.joined(separator: "\n")

        case .grokBuild:
            return [
                "WORKDIR=\(quotedWorkDir)",
                "if ! command -v grok >/dev/null 2>&1; then",
                "  printf '@@PREFLIGHT_MISSING grok\\n'",
                "  exit 0",
                "fi",
                "if [ ! -s \"$HOME/.grok/auth.json\" ] && [ -z \"${XAI_API_KEY:-}\" ]; then",
                "  printf '@@PREFLIGHT_UNAUTH grok\\n'",
                "  exit 0",
                "fi",
                "if ! grok models >/dev/null 2>&1; then",
                "  _grok_err=\"$(grok models 2>&1 || true)\"",
                "  printf '@@PREFLIGHT_UNAUTH grok\\n%s\\n' \"$_grok_err\"",
                "  exit 0",
                "fi",
                "printf '@@PREFLIGHT_OK grok\\n'"
            ].joined(separator: "\n")
        }
    }

    /// Parses output from `preflightScript(...)` into `.success(())` or structured `AgentUnavailableInfo`.
    public static func parsePreflight(
        _ output: String,
        agent: CodingAgentKind,
        clusterName: String
    ) -> Result<Void, AgentUnavailableInfo> {
        let lines = output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { raw in
            raw.last == "\r" ? String(raw.dropLast()) : String(raw)
        }

        for (index, rawLine) in lines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let trailingDetail = lines[(index + 1)...]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")

            if trimmed == "@@PREFLIGHT_OK" || trimmed.hasPrefix("@@PREFLIGHT_OK ") {
                return .success(())
            }

            if trimmed == "@@PREFLIGHT_MISSING" || trimmed.hasPrefix("@@PREFLIGHT_MISSING ") {
                return .failure(missingAgentInfo(agent: agent, clusterName: clusterName))
            }

            if trimmed == "@@PREFLIGHT_UNAUTH" || trimmed.hasPrefix("@@PREFLIGHT_UNAUTH ") {
                return .failure(unauthenticatedAgentInfo(agent: agent, clusterName: clusterName, detail: trailingDetail))
            }

            if trimmed == "@@PREFLIGHT_SANDBOX_BLOCKED" || trimmed.hasPrefix("@@PREFLIGHT_SANDBOX_BLOCKED ") {
                return .failure(sandboxBlockedInfo(agent: agent, clusterName: clusterName, detail: trailingDetail))
            }
        }

        let trimmedAll = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if containsSandboxSignature(trimmedAll) {
            return .failure(sandboxBlockedInfo(agent: agent, clusterName: clusterName, detail: trimmedAll))
        }

        let summary = trimmedAll.isEmpty ? "No preflight status received." : String(trimmedAll.prefix(400))
        return .failure(
            AgentUnavailableInfo(
                agent: agent,
                clusterName: clusterName,
                reason: "\(agent.displayName) preflight returned an unexpected response on \(clusterName): \(summary)",
                remediation: defaultRemediation(for: agent, clusterName: clusterName),
                isSandboxRestriction: false
            )
        )
    }

    // MARK: - Prompt Building

    /// Builds the cluster login-node debugging prompt for `round`, including bounded log tails and strict safety rules.
    public static func buildPrompt(
        session: DebugSession,
        round: Int,
        previousSummary: DebugRoundSummary?
    ) -> String {
        var sections: [String] = []
        sections.append("""
        You are debugging a failed Slurm batch job on cluster '\(session.clusterName)'.
        Round: \(round) of \(session.maxRounds)
        Canonical script path: \(session.key.canonicalScriptPath)
        Primary project folder (cwd / EDIT_ROOT): \(session.editRoot)
        Job execution directory (WorkDir): \(session.workDir)
        """)

        sections.append("""
        STRICT EXECUTION RULES (Cluster Login Node):
        1. NEVER run training, evaluation, or heavy CPU/GPU workloads on the login node (including `python train.py`, `torchrun`, `srun`, or long-running simulations).
        2. NEVER run `sbatch` or `scancel` directly — the runner handles Slurm resubmission automatically after your verdict.
        3. NEVER run `git reset --hard`, `git clean -fd`, or `git push`.
        4. Keep all file edits inside EDIT_ROOT (`\(session.editRoot)`) and/or WorkDir (`\(session.workDir)`).
        5. Restrict local verification to inspecting files and lightweight syntax/compile or <10s unit checks (e.g., `bash -n`, `python3 -m py_compile`).
        6. Inspect `\(session.key.canonicalScriptPath)` and the referenced source files, diagnose the root cause, fix the bug if safely fixable in code/script, and output ONLY JSON matching the required schema. If the failure is due to missing external data/credentials, hardware problems, or cannot be fixed safely without user intervention, set `"verdict": "unfixable"` and explain why.
        """)

        if let previousSummary, round > 1 {
            let modified = previousSummary.filesModified.isEmpty
                ? "(none)"
                : previousSummary.filesModified.joined(separator: ", ")
            sections.append("""
            PREVIOUS ROUND SUMMARY (Round \(previousSummary.round)):
            Verdict: \(previousSummary.verdict)
            Root cause: \(previousSummary.rootCause)
            Summary: \(previousSummary.summary)
            Files modified: \(modified)
            Verification notes: \(previousSummary.verificationNotes)
            The resubmitted job failed again. Re-examine the latest logs and fix the remaining or newly exposed issue.
            """)
        }

        if !session.attachedTasks.isEmpty {
            var taskLines: [String] = ["FAILED TASKS (\(session.attachedTasks.count)):"]
            var seenTails: [String: [String]] = [:]
            var orderedUniqueTails: [String] = []

            for task in session.attachedTasks.prefix(25) {
                let argsDesc = task.scriptArgs.isEmpty ? "(none)" : task.scriptArgs.joined(separator: " ")
                let logsDesc = task.logPaths.isEmpty ? "(none)" : task.logPaths.joined(separator: ", ")
                let submitDesc = task.submitLine ?? "(unknown)"
                taskLines.append("- Job \(task.jobID) (\(task.jobName)) state=\(task.rawState) exitCode=\(task.exitCode) workDir=`\(task.workDir)` submitLine=`\(submitDesc)` args=[\(argsDesc)] logs=[\(logsDesc)]")
                let trimmedTail = task.logTail.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedTail.isEmpty {
                    if seenTails[trimmedTail] == nil {
                        orderedUniqueTails.append(trimmedTail)
                    }
                    seenTails[trimmedTail, default: []].append(task.jobID)
                }
            }
            if session.attachedTasks.count > 25 {
                taskLines.append("... and \(session.attachedTasks.count - 25) additional failed tasks sharing this script.")
            }
            sections.append(taskLines.joined(separator: "\n"))

            var remainingBudget = 48_000
            var tailSections: [String] = []
            for tail in orderedUniqueTails {
                guard remainingBudget > 0 else { break }
                let jobList = (seenTails[tail] ?? []).joined(separator: ", ")
                let clipped = tail.count > remainingBudget ? String(tail.suffix(remainingBudget)) : tail
                remainingBudget -= clipped.count
                tailSections.append("--- LOG TAIL (Job(s): \(jobList)) ---\n\(clipped)\n--- END LOG TAIL ---")
            }
            if !tailSections.isEmpty {
                sections.append(tailSections.joined(separator: "\n\n"))
            }
        }

        return sections.joined(separator: "\n\n") + "\n"
    }

    // MARK: - Launch, Poll, Cancel, Approval, Revert

    /// Generates the remote shell script that prepares the round workspace, writes `runner.sh`, and launches it detached.
    public static func launchRoundScript(
        session: DebugSession,
        agent: CodingAgentKind,
        round: Int,
        plan: ResubmitPlan,
        allowUnsandboxedCodex: Bool,
        previousSummary: DebugRoundSummary?,
        shareSessionPerScript: Bool = false,
        mailConfig: RemoteSMTPDeliveryConfig? = nil
    ) -> String {
        let effectiveWorkDir = session.workDir.isEmpty ? (session.editRoot.isEmpty ? "." : session.editRoot) : session.workDir
        let effectiveEditRoot = session.editRoot.isEmpty ? effectiveWorkDir : session.editRoot
        let scriptPath = session.key.canonicalScriptPath
        let scriptHash = session.key.scriptHash
        let prompt = buildPrompt(session: session, round: round, previousSummary: previousSummary)
        let lockNames = lockFileNames(editRoot: effectiveEditRoot, workDir: effectiveWorkDir, fallbackHash: scriptHash)
        let normalizedEditRoot = normalizeDirectoryString(effectiveEditRoot)
        let normalizedWorkDir = normalizeDirectoryString(effectiveWorkDir)
        var seenTaskDirs: Set<String> = []
        var additionalTaskWorkDirs: [String] = []
        for task in session.attachedTasks {
            let dir = normalizeDirectoryString(task.workDir)
            guard !dir.isEmpty,
                  dir != normalizedEditRoot,
                  dir != normalizedWorkDir,
                  !seenTaskDirs.contains(dir)
            else {
                continue
            }
            seenTaskDirs.insert(dir)
            additionalTaskWorkDirs.append(dir)
            if additionalTaskWorkDirs.count >= 10 {
                break
            }
        }
        additionalTaskWorkDirs.sort()
        let autoResubmitFlag = plan.requiresManualApproval ? "0" : "1"
        let explicitAgentSessionID = session.agentSessionID(for: agent)
        let fallbackGrokID = shareSessionPerScript
            ? "smon-\(scriptHash)"
            : "smon-\(scriptHash)-\(session.id.uuidString.prefix(8).lowercased())"
        let grokSessionID = (agent == .grokBuild ? explicitAgentSessionID : nil) ?? fallbackGrokID

        let sessionRel = "\(stateRootRelative)/sessions/\(scriptHash)"
        let roundRel = "\(sessionRel)/round-\(round)"

        let sessionJSON = encodeSessionMetadataJSON(
            session: session,
            agent: agent,
            round: round,
            workDir: effectiveWorkDir,
            editRoot: effectiveEditRoot,
            explicitAgentSessionID: explicitAgentSessionID
        )
        let mailJSON = mailConfig.flatMap {
            encodeRoundMailJSON(session: session, scriptPath: scriptPath, mailConfig: $0)
        }
        let tasksTSV = buildTasksTSV(tasks: session.attachedTasks)
        let tasksSH = buildTasksScript(commands: plan.commands)
        let initialStatusJSON = encodeInitialStatusJSON(
            round: round,
            agent: agent,
            remoteRoundDirPlaceholder: "__ROUND_DIR__"
        )
        let allowServerSessionFallback = session.rounds.isEmpty
            || session.rounds.contains(where: { $0.agent == agent })
        let runnerSH = buildRunnerScript(
            agent: agent,
            round: round,
            scriptPath: scriptPath,
            workDir: effectiveWorkDir,
            editRoot: effectiveEditRoot,
            lockNames: lockNames,
            autoResubmitFlag: autoResubmitFlag,
            allowUnsandboxedCodex: allowUnsandboxedCodex,
            explicitThreadID: explicitAgentSessionID,
            allowServerSessionFallback: allowServerSessionFallback,
            shareSessionPerScript: shareSessionPerScript,
            additionalTaskWorkDirs: additionalTaskWorkDirs,
            grokSessionID: grokSessionID
        )

        var lines: [String] = [
            "set -e",
            "STATE_ROOT=\"$HOME/\(stateRootRelative)\"",
            "SESSION_DIR=\"$HOME/\(sessionRel)\"",
            "ROUND_DIR=\"$HOME/\(roundRel)\"",
            "mkdir -p \"$STATE_ROOT/workdir-locks\" \"$SESSION_DIR\" \"$ROUND_DIR/backup\"",
            "chmod 700 \"$STATE_ROOT\" \"$STATE_ROOT/workdir-locks\" \"$SESSION_DIR\" \"$ROUND_DIR\" \"$ROUND_DIR/backup\"",
            "rm -f \"$ROUND_DIR/status.json\" \"$ROUND_DIR/stage.txt\" \"$ROUND_DIR/agent-result.json\" \"$ROUND_DIR/agent-raw.json\" \"$ROUND_DIR/agent-events.jsonl\" \"$ROUND_DIR/agent-stderr.log\" \"$ROUND_DIR/attempted.patch\" \"$ROUND_DIR/diff.patch\" \"$ROUND_DIR/diff.stat\" \"$ROUND_DIR/runner.log\" \"$ROUND_DIR/runner.pid\" \"$ROUND_DIR/runner.host\" \"$ROUND_DIR/heartbeat\" \"$ROUND_DIR/cancel.requested\" \"$ROUND_DIR/sbatch.out\" \"$ROUND_DIR/sbatch.err\" \"$ROUND_DIR/mail.json\" \"$ROUND_DIR/email-status.json\"",
            "rm -rf \"$ROUND_DIR/backup\" && mkdir -p \"$ROUND_DIR/backup\" && chmod 700 \"$ROUND_DIR/backup\""
        ]

        lines.append(heredocWrite(content: prompt, target: "\"$ROUND_DIR/prompt.txt\"", label: "PROMPT"))
        lines.append(heredocWrite(content: verdictJSONSchema + "\n", target: "\"$ROUND_DIR/schema.json\"", label: "SCHEMA"))
        lines.append(heredocWrite(content: tasksTSV, target: "\"$ROUND_DIR/tasks.tsv\"", label: "TASKS_TSV"))
        lines.append(heredocWrite(content: tasksSH, target: "\"$ROUND_DIR/tasks.sh\"", label: "TASKS_SH"))
        lines.append(heredocWrite(content: pythonHelperScript, target: "\"$ROUND_DIR/helper.py\"", label: "HELPER"))
        lines.append(heredocWrite(content: runnerSH, target: "\"$ROUND_DIR/runner.sh\"", label: "RUNNER"))
        if let mailJSON {
            lines.append("(\n  umask 077\n  \(heredocWrite(content: mailJSON, target: "\"$ROUND_DIR/mail.json\"", label: "MAIL"))\n)")
            lines.append("chmod 600 \"$ROUND_DIR/mail.json\"")
        }

        lines.append(heredocWrite(content: sessionJSON, target: "\"$SESSION_DIR/session.json.new\"", label: "SESSION"))
        if round > 1 || shareSessionPerScript {
            // Preserve prior per-agent session IDs in session.json across rounds or shared script runs.
            lines.append("python3 \"$ROUND_DIR/helper.py\" merge_session \"$SESSION_DIR/session.json\" \"$SESSION_DIR/session.json.new\"")
            lines.append("rm -f \"$SESSION_DIR/session.json.new\"")
        } else {
            lines.append("mv -f \"$SESSION_DIR/session.json.new\" \"$SESSION_DIR/session.json\"")
        }

        // Write initial running status.json synchronously so immediate polls never observe `.missing`.
        lines.append(heredocWrite(content: initialStatusJSON, target: "\"$ROUND_DIR/status.json.init\"", label: "STATUS_INIT"))
        lines.append("python3 \"$ROUND_DIR/helper.py\" init_status \"$ROUND_DIR/status.json.init\" \"$ROUND_DIR/status.json\" \"$ROUND_DIR\"")
        lines.append("rm -f \"$ROUND_DIR/status.json.init\"")

        lines.append("chmod 700 \"$ROUND_DIR/tasks.sh\" \"$ROUND_DIR/helper.py\" \"$ROUND_DIR/runner.sh\"")
        lines.append("nohup bash \"$ROUND_DIR/runner.sh\" >/dev/null 2>&1 </dev/null &")
        lines.append("LAUNCH_PID=$!")
        lines.append("printf '%s\\n' \"$LAUNCH_PID\" > \"$ROUND_DIR/runner.pid\"")
        lines.append("printf '%s\\n' \"$(hostname -s 2>/dev/null || uname -n 2>/dev/null || true)\" > \"$ROUND_DIR/runner.host\"")
        lines.append("touch \"$ROUND_DIR/heartbeat\" 2>/dev/null || true")
        lines.append("printf 'PID=%s\\nDIR=%s\\n' \"$LAUNCH_PID\" \"$ROUND_DIR\"")
        return lines.joined(separator: "\n")
    }

    /// Parses the `PID=` and `DIR=` lines emitted by `launchRoundScript`.
    public static func parseLaunchOutput(_ output: String) throws -> (pid: Int, remoteRoundDir: String) {
        var pid: Int?
        var dir: String?

        for rawLine in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = (rawLine.last == "\r" ? String(rawLine.dropLast()) : String(rawLine))
                .trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("PID=") {
                let rawPid = String(line.dropFirst("PID=".count)).trimmingCharacters(in: .whitespaces)
                if let parsed = Int(rawPid), parsed > 0 {
                    pid = parsed
                }
            } else if line.hasPrefix("DIR=") {
                let rawDir = String(line.dropFirst("DIR=".count)).trimmingCharacters(in: .whitespaces)
                if !rawDir.isEmpty {
                    dir = rawDir
                }
            }
        }

        guard let pid, let dir else {
            throw RemoteDebugRunnerError.malformedLaunchOutput
        }
        return (pid, dir)
    }

    /// Generates a lightweight remote script polling `status.json` and liveness across active sessions.
    public static func pollScript(roundDirsBySessionID: [UUID: String]) -> String {
        guard !roundDirsBySessionID.isEmpty else {
            return "printf '@@POLL_END\\n'"
        }

        var lines: [String] = [
            base64EncodeHelper,
            "_CUR_HOST=\"$(hostname -s 2>/dev/null || uname -n 2>/dev/null || true)\""
        ]
        let sortedIDs = roundDirsBySessionID.keys.sorted { $0.uuidString < $1.uuidString }
        let crossHostStaleThresholdSeconds = roundTimeoutSeconds + 180

        for sessionID in sortedIDs {
            guard let roundDir = roundDirsBySessionID[sessionID] else { continue }
            let quotedDir = ShellQuoting.singleQuote(roundDir)
            lines.append("""
            _rdir=\(quotedDir)
            printf '@@POLL_ITEM \(sessionID.uuidString)\\n'
            if [ ! -d "$_rdir" ] || { [ ! -f "$_rdir/status.json" ] && [ ! -f "$_rdir/runner.pid" ]; }; then
              printf 'MISSING=1\\n'
            else
              _st=""
              _state_val=""
              if [ -f "$_rdir/status.json" ]; then
                _st="$(_smon_b64 < "$_rdir/status.json")"
                if command -v python3 >/dev/null 2>&1; then
                  _state_val="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("state",""))' "$_rdir/status.json" 2>/dev/null || true)"
                fi
              fi
              if [ -z "$_state_val" ] || [ "$_state_val" = "running" ]; then
                _rhost="$(cat "$_rdir/runner.host" 2>/dev/null || true)"
                if [ -z "$_rhost" ] || [ -z "$_CUR_HOST" ] || [ "$_rhost" = "$_CUR_HOST" ]; then
                  if [ -f "$_rdir/runner.pid" ]; then
                    _rpid="$(cat "$_rdir/runner.pid" 2>/dev/null || true)"
                    if [ -n "$_rpid" ] && ! kill -0 "$_rpid" 2>/dev/null; then
                      if [ -f "$_rdir/status.json" ]; then
                        _st="$(_smon_b64 < "$_rdir/status.json")"
                        if command -v python3 >/dev/null 2>&1; then
                          _state_val="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("state",""))' "$_rdir/status.json" 2>/dev/null || true)"
                        fi
                      fi
                      if [ -z "$_state_val" ] || [ "$_state_val" = "running" ]; then
                        _st="$(printf '{"state":"failed","error":"Detached runner process exited unexpectedly"}' | _smon_b64)"
                        _state_val="failed"
                      fi
                    elif [ -z "$_st" ]; then
                      _st="$(printf '{"state":"running"}' | _smon_b64)"
                      _state_val="running"
                    fi
                  fi
                else
                  _is_stale_remote="0"
                  if command -v python3 >/dev/null 2>&1; then
                    _is_stale_remote="$(python3 -c 'import os,sys,time; d=sys.argv[1]; lim=float(sys.argv[2]); ts=[os.path.getmtime(os.path.join(d,n)) for n in ("heartbeat","status.json","runner.pid") if os.path.exists(os.path.join(d,n))]; print("1" if ts and (time.time()-max(ts))>lim else "0")' "$_rdir" "\(crossHostStaleThresholdSeconds)" 2>/dev/null || printf '0')"
                  fi
                  if [ "$_is_stale_remote" = "1" ]; then
                    if [ -f "$_rdir/status.json" ]; then
                      _st="$(_smon_b64 < "$_rdir/status.json")"
                      if command -v python3 >/dev/null 2>&1; then
                        _state_val="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("state",""))' "$_rdir/status.json" 2>/dev/null || true)"
                      fi
                    fi
                    if [ -z "$_state_val" ] || [ "$_state_val" = "running" ]; then
                      _st="$(printf '{"state":"failed","error":"Detached runner process exited unexpectedly"}' | _smon_b64)"
                      _state_val="failed"
                    fi
                  elif [ -z "$_st" ]; then
                    _st="$(printf '{"state":"running"}' | _smon_b64)"
                    _state_val="running"
                  fi
                fi
              fi
              printf 'STATUS_B64=%s\\n' "$_st"
              if [ "$_state_val" = "running" ] || [ -z "$_state_val" ]; then
                _prog=""
                if [ -f "$_rdir/helper.py" ] && command -v python3 >/dev/null 2>&1; then
                  _prog="$(python3 "$_rdir/helper.py" progress "$_rdir" 2>/dev/null || true)"
                elif [ -f "$_rdir/runner.log" ]; then
                  _prog="$(tail -n 1 "$_rdir/runner.log" 2>/dev/null || true)"
                fi
                if [ -n "$_prog" ]; then
                  printf 'PROGRESS_B64=%s\\n' "$(printf '%s' "$_prog" | _smon_b64)"
                fi
              fi
            fi
            printf '@@POLL_ITEM_END\\n'
            """)
        }

        lines.append("printf '@@POLL_END\\n'")
        return lines.joined(separator: "\n")
    }

    /// Parses output from `pollScript(roundDirsBySessionID:)` keyed by session UUID.
    public static func parsePollOutput(_ output: String) -> [UUID: RemotePollStatus] {
        var results: [UUID: RemotePollStatus] = [:]
        var activeID: UUID?
        var statusB64 = ""
        var progressB64 = ""
        var isMissing = false

        func resetCurrent() {
            activeID = nil
            statusB64 = ""
            progressB64 = ""
            isMissing = false
        }

        func flushCurrent() {
            guard let id = activeID else { return }
            if isMissing {
                results[id] = .missing
            } else {
                results[id] = decodePollStatus(statusB64: statusB64, progressB64: progressB64)
            }
            resetCurrent()
        }

        for rawLine in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = rawLine.last == "\r" ? String(rawLine.dropLast()) : String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            if trimmed == "@@POLL_END" {
                resetCurrent()
                break
            }

            if trimmed.hasPrefix("@@POLL_ITEM ") {
                resetCurrent()
                let rawID = String(trimmed.dropFirst("@@POLL_ITEM ".count)).trimmingCharacters(in: .whitespaces)
                activeID = UUID(uuidString: rawID)
                continue
            }

            if trimmed == "@@POLL_ITEM_END" {
                flushCurrent()
                continue
            }

            guard activeID != nil else { continue }
            if trimmed == "MISSING=1" {
                isMissing = true
            } else if trimmed.hasPrefix("STATUS_B64=") {
                statusB64 = String(trimmed.dropFirst("STATUS_B64=".count))
            } else if trimmed.hasPrefix("PROGRESS_B64=") {
                progressB64 = String(trimmed.dropFirst("PROGRESS_B64=".count))
            }
        }

        return results
    }

    /// Generates a remote script that requests cancellation, terminates the detached runner, and ensures rollback.
    public static func cancelScript(remoteRoundDir: String) -> String {
        let quotedDir = ShellQuoting.singleQuote(remoteRoundDir)
        return """
        ROUND_DIR=\(quotedDir)
        if [ -d "$ROUND_DIR" ]; then
          touch "$ROUND_DIR/cancel.requested"
          rm -f "$ROUND_DIR/mail.json" 2>/dev/null || true
          if [ -f "$ROUND_DIR/runner.pid" ]; then
            _PID="$(cat "$ROUND_DIR/runner.pid" 2>/dev/null || true)"
            if [ -n "$_PID" ] && kill -0 "$_PID" 2>/dev/null; then
              kill -TERM "$_PID" 2>/dev/null || true
              _waited=0
              while [ "$_waited" -lt 30 ]; do
                if ! kill -0 "$_PID" 2>/dev/null; then
                  break
                fi
                sleep 0.1
                _waited=$((_waited + 1))
              done
              if kill -0 "$_PID" 2>/dev/null; then
                if [ -f "$ROUND_DIR/helper.py" ] && command -v python3 >/dev/null 2>&1; then
                  python3 "$ROUND_DIR/helper.py" kill_tree "$_PID" 2>/dev/null || true
                fi
                kill -KILL "$_PID" 2>/dev/null || true
              fi
            fi
          fi
          if [ -f "$ROUND_DIR/helper.py" ] && command -v python3 >/dev/null 2>&1; then
            python3 "$ROUND_DIR/helper.py" ensure_cancelled "$ROUND_DIR"
          fi
          rm -f "$ROUND_DIR/mail.json" 2>/dev/null || true
        fi
        printf '@@CANCEL_OK\\n'
        """
    }

    /// Generates a remote script executing queued `tasks.sh` after manual batch approval and updating `status.json`.
    public static func approveBatchScript(remoteRoundDir: String) -> String {
        let quotedDir = ShellQuoting.singleQuote(remoteRoundDir)
        return """
        set -e
        ROUND_DIR=\(quotedDir)
        if [ ! -f "$ROUND_DIR/tasks.sh" ]; then
          printf 'Missing tasks.sh in %s\\n' "$ROUND_DIR" >&2
          exit 1
        fi
        _OUT="$(bash "$ROUND_DIR/tasks.sh")"
        _IDS="$(python3 "$ROUND_DIR/helper.py" mark_approved "$ROUND_DIR" "$_OUT")"
        printf '@@BATCH_SUBMIT_START\\n'
        if [ -n "$_IDS" ]; then
          printf '%s\\n' "$_IDS"
        fi
        printf '@@BATCH_SUBMIT_END\\n'
        """
    }

    /// Generates a remote script running `commands` sequentially inside each command's `workDir`.
    public static func submitCommandsScript(_ commands: [ResubmitCommand]) -> String {
        var lines: [String] = [
            "set -e",
            "printf '@@BATCH_SUBMIT_START\\n'"
        ]
        for command in commands {
            if command.workDir.isEmpty {
                lines.append("( \(command.command) )")
            } else {
                lines.append("( cd \(ShellQuoting.singleQuote(command.workDir)) && \(command.command) )")
            }
        }
        lines.append("printf '@@BATCH_SUBMIT_END\\n'")
        return lines.joined(separator: "\n")
    }

    /// Parses Slurm job IDs emitted by `submitCommandsScript` or `approveBatchScript`.
    public static func parseBatchSubmitOutput(_ output: String) throws -> [String] {
        let lines = output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { raw in
            (raw.last == "\r" ? String(raw.dropLast()) : String(raw))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let hasStartMarker = lines.contains("@@BATCH_SUBMIT_START")
        var jobIDs: [String] = []

        if hasStartMarker {
            var inBlock = false
            var sawEnd = false
            for line in lines {
                if line == "@@BATCH_SUBMIT_START" {
                    inBlock = true
                    continue
                }
                if line == "@@BATCH_SUBMIT_END" {
                    sawEnd = true
                    break
                }
                guard inBlock, !line.isEmpty else { continue }
                if let jobID = parseParsableJobID(line) {
                    jobIDs.append(jobID)
                }
            }
            guard sawEnd else {
                throw RemoteDebugRunnerError.batchSubmitFailed("Incomplete batch submission output")
            }
            return jobIDs
        }

        for line in lines where !line.isEmpty {
            guard let jobID = parseParsableJobID(line) else {
                throw RemoteDebugRunnerError.batchSubmitFailed("Unexpected sbatch output: \(line)")
            }
            jobIDs.append(jobID)
        }
        return jobIDs
    }

    /// Generates a remote script restoring `backup/` files and removing newly created files for a previously completed round.
    public static func revertFixScript(remoteRoundDir: String) -> String {
        let quotedDir = ShellQuoting.singleQuote(remoteRoundDir)
        return """
        set -e
        ROUND_DIR=\(quotedDir)
        if [ ! -f "$ROUND_DIR/helper.py" ] || [ ! -d "$ROUND_DIR/backup" ]; then
          printf 'Missing backup metadata in %s\\n' "$ROUND_DIR" >&2
          exit 1
        fi
        python3 "$ROUND_DIR/helper.py" revert_fix "$ROUND_DIR"
        printf '@@REVERT_OK\\n'
        """
    }

    /// Generates an ephemeral remote Python SMTP test script leaving zero files or argv secrets on the cluster.
    public static func remoteTestEmailScript(
        config: RemoteSMTPDeliveryConfig,
        subject: String,
        body: String
    ) -> String {
        let payload = RemoteTestEmailPayload(
            host: config.host,
            port: config.port,
            security: config.security.rawValue,
            username: config.username,
            password: config.password,
            sender: config.sender,
            recipient: config.recipient,
            subject: subject,
            body: body
        )
        let jsonText = encodeCompactJSON(payload) ?? "{}"
        let b64 = Data(jsonText.utf8).base64EncodedString()
        var sentinel = "__SMON_TEST_MAIL_EOF__"
        while b64.contains(sentinel) {
            sentinel += "_X"
        }
        return """
        if ! command -v python3 >/dev/null 2>&1; then
          printf '@@EMAIL_ERR python3 not found on cluster\\n'
          exit 0
        fi
        python3 - <<'\(sentinel)'
        import base64
        import json
        import os
        import smtplib
        import ssl
        from email.message import EmailMessage
        from email.utils import formatdate, make_msgid

        def clean_header(value):
            return str(value).replace("\\r", "").replace("\\n", "")

        cfg = None
        try:
            cfg = json.loads(base64.b64decode("\(b64)").decode("utf-8"))
            msg = EmailMessage()
            msg["From"] = clean_header(cfg["sender"])
            msg["To"] = clean_header(cfg["recipient"])
            msg["Subject"] = clean_header(cfg["subject"])
            msg["Date"] = formatdate(localtime=False)
            msg["Message-ID"] = make_msgid(domain="slurm-monitor")
            msg.set_content(cfg["body"])

            cafile = os.environ.get("SSL_CERT_FILE") or None
            context = ssl.create_default_context(cafile=cafile if (cafile and os.path.isfile(cafile)) else None)
            if cfg.get("security") == "sslTLS":
                with smtplib.SMTP_SSL(cfg["host"], int(cfg["port"]), timeout=15, context=context, local_hostname="localhost") as server:
                    server.login(cfg["username"], cfg["password"])
                    server.send_message(msg)
            else:
                with smtplib.SMTP(cfg["host"], int(cfg["port"]), timeout=15, local_hostname="localhost") as server:
                    server.ehlo()
                    server.starttls(context=context)
                    server.ehlo()
                    server.login(cfg["username"], cfg["password"])
                    server.send_message(msg)
            print("@@EMAIL_OK")
        except Exception as exc:
            err = str(exc).replace("\\r", " ").replace("\\n", " ").strip()
            if isinstance(cfg, dict):
                pw = cfg.get("password") or ""
                if pw:
                    err = err.replace(pw, "<redacted>")
            if not err:
                err = exc.__class__.__name__
            print(f"@@EMAIL_ERR {err[:300]}")
        \(sentinel)
        """
    }

    /// Parses output markers emitted by `remoteTestEmailScript(...)`.
    public static func parseRemoteTestEmailOutput(_ output: String) -> Result<Void, MailerError> {
        let lines = output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { raw in
            (raw.last == "\r" ? String(raw.dropLast()) : String(raw))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        for line in lines {
            if line == "@@EMAIL_OK" {
                return .success(())
            }
            if line == "@@EMAIL_ERR" {
                return .failure(.commandFailed("Remote SMTP delivery failed"))
            }
            if line.hasPrefix("@@EMAIL_ERR ") {
                let reason = String(line.dropFirst("@@EMAIL_ERR ".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return .failure(.commandFailed(reason.isEmpty ? "Remote SMTP delivery failed" : reason))
            }
        }

        let summary = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return .failure(.commandFailed(summary.isEmpty ? "No remote email response received." : String(summary.prefix(300))))
    }

    // MARK: - Private Swift Helpers

    private static func missingAgentInfo(agent: CodingAgentKind, clusterName: String) -> AgentUnavailableInfo {
        switch agent {
        case .codex:
            return AgentUnavailableInfo(
                agent: .codex,
                clusterName: clusterName,
                reason: "Codex CLI ('codex') was not found on \(clusterName).",
                remediation: "Install Codex CLI on \(clusterName) (e.g. 'npm install -g @openai/codex') and authenticate with 'codex login --device-auth' or set OPENAI_API_KEY.",
                isSandboxRestriction: false
            )
        case .grokBuild:
            return AgentUnavailableInfo(
                agent: .grokBuild,
                clusterName: clusterName,
                reason: "Grok CLI ('grok') was not found on \(clusterName).",
                remediation: "Install Grok CLI on \(clusterName): curl -fsSL https://x.ai/cli/install.sh | bash\nThen run: grok login --device-auth (or export XAI_API_KEY=\"xai-...\").",
                isSandboxRestriction: false
            )
        }
    }

    private static func unauthenticatedAgentInfo(
        agent: CodingAgentKind,
        clusterName: String,
        detail: String
    ) -> AgentUnavailableInfo {
        let suffix = detail.isEmpty ? "" : " (\(detail))"
        switch agent {
        case .codex:
            return AgentUnavailableInfo(
                agent: .codex,
                clusterName: clusterName,
                reason: "Codex CLI is not authenticated on \(clusterName)\(suffix).",
                remediation: "On \(clusterName), run 'codex login --device-auth' or export OPENAI_API_KEY in your login shell (~/.bash_profile).",
                isSandboxRestriction: false
            )
        case .grokBuild:
            return AgentUnavailableInfo(
                agent: .grokBuild,
                clusterName: clusterName,
                reason: "Grok CLI is not authenticated on \(clusterName)\(suffix).",
                remediation: "On \(clusterName), run 'grok login --device-auth' or export XAI_API_KEY=\"xai-...\" in your login shell (~/.bash_profile).",
                isSandboxRestriction: false
            )
        }
    }

    private static func sandboxBlockedInfo(
        agent: CodingAgentKind,
        clusterName: String,
        detail: String
    ) -> AgentUnavailableInfo {
        let suffix = detail.isEmpty ? "" : " (\(detail))"
        return AgentUnavailableInfo(
            agent: agent,
            clusterName: clusterName,
            reason: "Codex workspace-write sandbox is blocked on \(clusterName)\(suffix).",
            remediation: "Switch to Grok Build for this session, or enable 'Allow unsandboxed Codex on restricted clusters' in Settings.",
            isSandboxRestriction: true
        )
    }

    private static func defaultRemediation(for agent: CodingAgentKind, clusterName: String) -> String {
        switch agent {
        case .codex:
            return "Verify 'codex --version' and 'codex login status' in an interactive SSH session on \(clusterName)."
        case .grokBuild:
            return "Verify 'grok models' and 'grok login --device-auth' in an interactive SSH session on \(clusterName)."
        }
    }

    private static func containsSandboxSignature(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("landlock")
            || lowered.contains("userns")
            || lowered.contains("bwrap")
            || lowered.contains("bubblewrap")
    }

    private static func lockFileNames(editRoot: String, workDir: String, fallbackHash: String) -> [String] {
        let rawPaths = [editRoot, workDir]
            .map { normalizeDirectoryString($0) }
            .filter { !$0.isEmpty }
        let uniquePaths = Set(rawPaths)
        if uniquePaths.isEmpty {
            return ["workdir-locks/\(fallbackHash).lock"]
        }
        return uniquePaths
            .map { "workdir-locks/\(sha256Hex($0)).lock" }
            .sorted()
    }

    private static func normalizeDirectoryString(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 1, trimmed.hasSuffix("/") else { return trimmed }
        return String(trimmed.dropLast())
    }

    private static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { byte in
            let str = String(byte, radix: 16, uppercase: false)
            return str.count == 1 ? "0" + str : str
        }.joined()
    }

    private static func parseParsableJobID(_ line: String) -> String? {
        let primary = line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        guard !primary.isEmpty,
              primary.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "_" || $0 == "+") }),
              primary.contains(where: \.isNumber)
        else {
            return nil
        }
        return primary
    }

    private static func decodePollStatus(statusB64: String, progressB64: String) -> RemotePollStatus {
        let cleanedStatus = statusB64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedStatus.isEmpty,
              let data = Data(base64Encoded: cleanedStatus, options: .ignoreUnknownCharacters),
              let status = try? JSONDecoder().decode(RemoteStatusPayload.self, from: data)
        else {
            return .failed(error: "Malformed remote status payload")
        }

        let liveProgress = decodeBase64String(progressB64) ?? status.progress
        let normalizedProgress = liveProgress?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveProgress = (normalizedProgress?.isEmpty == false) ? normalizedProgress : nil

        switch status.state {
        case "running":
            return .running(progress: effectiveProgress)

        case "fixed":
            return .fixed(
                summary: status.toSummary(),
                resubmittedJobIDs: status.resubmittedJobIDs ?? []
            )

        case "awaiting_batch_approval":
            return .awaitingBatchApproval(summary: status.toSummary())

        case "unfixable":
            return .unfixable(summary: status.toSummary())

        case "cancelled":
            return .cancelled

        case "timed_out":
            return .timedOut

        case "failed":
            let message = status.error?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(error: (message?.isEmpty == false) ? message! : "Remote debug round failed")

        default:
            return .failed(error: "Unknown remote debug state '\(status.state)'")
        }
    }

    private static func decodeBase64String(_ raw: String) -> String? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              let data = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters)
        else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func heredocWrite(content: String, target: String, label: String) -> String {
        var sentinel = "__SMON_\(label)_EOF__"
        while content.contains(sentinel) {
            sentinel += "_X"
        }
        let body = content.hasSuffix("\n") ? content : content + "\n"
        return "cat <<'\(sentinel)' > \(target)\n\(body)\(sentinel)"
    }

    private static func buildTasksTSV(tasks: [FailedTaskSpec]) -> String {
        tasks.map { task in
            let cleanSubmit = (task.submitLine ?? "")
                .replacingOccurrences(of: "\t", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
            let cleanWorkDir = task.workDir
                .replacingOccurrences(of: "\t", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
            return "\(task.jobID)\t\(cleanWorkDir)\t\(cleanSubmit)"
        }.joined(separator: "\n")
    }

    private static func buildTasksScript(commands: [ResubmitCommand]) -> String {
        var lines = [
            "#!/usr/bin/env bash",
            "set -euo pipefail"
        ]
        for command in commands {
            if !command.workDir.isEmpty {
                lines.append("cd \(ShellQuoting.singleQuote(command.workDir))")
            }
            lines.append(command.command)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func encodeSessionMetadataJSON(
        session: DebugSession,
        agent: CodingAgentKind,
        round: Int,
        workDir: String,
        editRoot: String,
        explicitAgentSessionID: String?
    ) -> String {
        var sessionIDsByAgent = Dictionary(
            uniqueKeysWithValues: session.agentSessionIDsByAgent.compactMap { kind, id -> (String, String)? in
                let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : (kind.rawValue, trimmed)
            }
        )
        if let explicitAgentSessionID,
           !explicitAgentSessionID.isEmpty,
           sessionIDsByAgent[agent.rawValue] == nil {
            sessionIDsByAgent[agent.rawValue] = explicitAgentSessionID
        }
        let payload = SessionMetadataPayload(
            canonicalScriptPath: session.key.canonicalScriptPath,
            workDir: workDir,
            editRoot: editRoot,
            agent: agent.rawValue,
            agentSessionID: explicitAgentSessionID,
            agentSessionIds: sessionIDsByAgent.isEmpty ? nil : sessionIDsByAgent,
            currentRound: round
        )
        return encodeCompactJSON(payload) ?? "{}"
    }

    private static func encodeRoundMailJSON(
        session: DebugSession,
        scriptPath: String,
        mailConfig: RemoteSMTPDeliveryConfig
    ) -> String? {
        let tasks = session.attachedTasks.map { task in
            RemoteRoundMailTaskPayload(
                jobID: task.jobID,
                jobName: task.jobName,
                rawState: task.rawState,
                exitCode: task.exitCode
            )
        }
        let payload = RemoteRoundMailPayload(
            recipient: mailConfig.recipient,
            sender: mailConfig.sender,
            host: mailConfig.host,
            port: mailConfig.port,
            security: mailConfig.security.rawValue,
            username: mailConfig.username,
            password: mailConfig.password,
            clusterName: session.clusterName,
            canonicalScriptPath: scriptPath,
            scriptDisplayName: session.key.scriptDisplayName,
            maxRounds: session.maxRounds,
            attachedTasks: tasks
        )
        return encodeCompactJSON(payload)
    }

    private static func encodeInitialStatusJSON(
        round: Int,
        agent: CodingAgentKind,
        remoteRoundDirPlaceholder: String
    ) -> String {
        let payload = RemoteStatusPayload(
            state: "running",
            round: round,
            agent: agent.rawValue,
            verdict: nil,
            rootCause: "",
            summary: "",
            filesModified: [],
            verificationNotes: "",
            diffStat: nil,
            diffExcerpt: nil,
            remoteRoundDir: remoteRoundDirPlaceholder,
            scriptModified: false,
            resubmittedJobIDs: [],
            agentSessionID: nil,
            error: nil,
            progress: "Starting detached runner",
            completedAt: nil,
            emailSent: nil,
            emailSentAt: nil,
            emailError: nil
        )
        return encodeCompactJSON(payload) ?? #"{"state":"running"}"#
    }

    private static func encodeCompactJSON<T: Encodable>(_ value: T) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func tomlQuotedString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func buildRunnerScript(
        agent: CodingAgentKind,
        round: Int,
        scriptPath: String,
        workDir: String,
        editRoot: String,
        lockNames: [String],
        autoResubmitFlag: String,
        allowUnsandboxedCodex: Bool,
        explicitThreadID: String?,
        allowServerSessionFallback: Bool,
        shareSessionPerScript: Bool,
        additionalTaskWorkDirs: [String],
        grokSessionID: String
    ) -> String {
        let lockArrayLiteral = lockNames.map(ShellQuoting.singleQuote).joined(separator: " ")
        let agentInvocationBlock = buildAgentInvocationBlock(
            agent: agent,
            round: round,
            workDir: workDir,
            editRoot: editRoot,
            allowUnsandboxedCodex: allowUnsandboxedCodex,
            explicitThreadID: explicitThreadID,
            allowServerSessionFallback: allowServerSessionFallback,
            shareSessionPerScript: shareSessionPerScript,
            additionalTaskWorkDirs: additionalTaskWorkDirs,
            grokSessionID: grokSessionID
        )

        return """
        #!/usr/bin/env bash
        ROUND_DIR="$(cd "$(dirname "$0")" && pwd)"
        SESSION_DIR="$(dirname "$ROUND_DIR")"
        STATE_ROOT="$(dirname "$(dirname "$SESSION_DIR")")"
        BACKUP_DIR="$ROUND_DIR/backup"
        PROMPT_FILE="$ROUND_DIR/prompt.txt"
        SCHEMA_FILE="$ROUND_DIR/schema.json"
        RESULT_FILE="$ROUND_DIR/agent-result.json"
        RAW_FILE="$ROUND_DIR/agent-raw.json"
        EVENTS_FILE="$ROUND_DIR/agent-events.jsonl"
        STDERR_FILE="$ROUND_DIR/agent-stderr.log"

        exec >>"$ROUND_DIR/runner.log" 2>&1
        printf '%s\\n' "$$" > "$ROUND_DIR/runner.pid"
        RUNNER_HOST="$(hostname -s 2>/dev/null || uname -n 2>/dev/null || true)"
        printf '%s\\n' "$RUNNER_HOST" > "$ROUND_DIR/runner.host"
        touch "$ROUND_DIR/heartbeat" 2>/dev/null || true

        SCRIPT_PATH=\(ShellQuoting.singleQuote(scriptPath))
        WORKDIR=\(ShellQuoting.singleQuote(workDir))
        EDIT_ROOT=\(ShellQuoting.singleQuote(editRoot))
        AGENT_KIND=\(ShellQuoting.singleQuote(agent.rawValue))
        ROUND_NUM=\(round)
        AUTO_RESUBMIT=\(autoResubmitFlag)
        ALLOW_UNSANDBOXED=\(allowUnsandboxedCodex ? "1" : "0")
        LOCK_NAMES=(\(lockArrayLiteral))
        ACQUIRED_LOCKS=()
        FINAL_STATE="failed"
        EXIT_REASON=""
        AGENT_CHILD_PID=""
        HEARTBEAT_PID=""
        CLEANUP_DONE=0
        BACKUP_READY=0
        RESUBMIT_IDS_CSV=""
        SCRIPT_MODIFIED=0
        DISCOVERED_SESSION_ID=""
        SANDBOX_BLOCKED=0

        set_stage() {
          printf '%s\\n' "$1" > "$ROUND_DIR/stage.txt" 2>/dev/null || true
        }

        start_heartbeat() {
          local main_pid="$$"
          (
            trap 'kill $(jobs -p) 2>/dev/null || true; exit 0' TERM INT
            while kill -0 "$main_pid" 2>/dev/null; do
              touch "$ROUND_DIR/heartbeat" 2>/dev/null || true
              for _hb_lock in "${ACQUIRED_LOCKS[@]}"; do
                [ -d "$_hb_lock" ] && touch "$_hb_lock/heartbeat" 2>/dev/null || true
              done
              sleep 30 &
              wait $! 2>/dev/null || true
            done
          ) >/dev/null 2>&1 </dev/null &
          HEARTBEAT_PID=$!
        }

        run_agent_with_timeout() {
          if command -v timeout >/dev/null 2>&1; then
            timeout -k 10 900 "$@"
            return $?
          elif command -v perl >/dev/null 2>&1; then
            perl -e '
              my $limit = shift @ARGV;
              my $pid = fork();
              die "fork failed: $!" unless defined $pid;
              if ($pid == 0) {
                setpgrp(0, 0);
                exec @ARGV;
                exit 127;
              }
              my $timed_out = 0;
              $SIG{ALRM} = sub {
                $timed_out = 1;
                kill "TERM", -$pid;
                select(undef, undef, undef, 2);
                kill "KILL", -$pid;
              };
              $SIG{TERM} = sub { kill "TERM", -$pid; exit 143; };
              $SIG{INT} = sub { kill "INT", -$pid; exit 130; };
              alarm($limit);
              waitpid($pid, 0);
              my $status = $?;
              alarm(0);
              exit 124 if $timed_out;
              if ($status & 127) {
                exit(128 + ($status & 127));
              }
              exit($status >> 8);
            ' \(roundTimeoutSeconds) "$@"
            return $?
          else
            "$@"
            return $?
          fi
        }

        release_locks() {
          local i
          for (( i=${#ACQUIRED_LOCKS[@]}-1; i>=0; i-- )); do
            rm -rf "${ACQUIRED_LOCKS[$i]}" 2>/dev/null || true
          done
          ACQUIRED_LOCKS=()
          rm -f "$ROUND_DIR/locks.list" 2>/dev/null || true
        }

        acquire_locks() {
          local lock_root="$STATE_ROOT/workdir-locks"
          mkdir -p "$lock_root"
          : > "$ROUND_DIR/locks.list"
          local lock_name lock_dir waited holder_pid holder_host
          for lock_name in "${LOCK_NAMES[@]}"; do
            lock_dir="$STATE_ROOT/$lock_name"
            waited=0
            while true; do
              if mkdir "$lock_dir" 2>/dev/null; then
                printf '%s\\n' "$$" > "$lock_dir/pid"
                printf '%s\\n' "$RUNNER_HOST" > "$lock_dir/host"
                touch "$lock_dir/heartbeat" 2>/dev/null || true
                ACQUIRED_LOCKS+=("$lock_dir")
                printf '%s\\n' "$lock_dir" >> "$ROUND_DIR/locks.list"
                break
              fi
              holder_host="$(cat "$lock_dir/host" 2>/dev/null || true)"
              if [ -z "$holder_host" ] || [ -z "$RUNNER_HOST" ] || [ "$holder_host" = "$RUNNER_HOST" ]; then
                if [ -f "$lock_dir/pid" ]; then
                  holder_pid="$(cat "$lock_dir/pid" 2>/dev/null || true)"
                  if [ -n "$holder_pid" ] && ! kill -0 "$holder_pid" 2>/dev/null; then
                    rm -rf "$lock_dir" 2>/dev/null || true
                    continue
                  fi
                else
                  if python3 "$ROUND_DIR/helper.py" is_stale_lock "$lock_dir" 2>/dev/null; then
                    rm -rf "$lock_dir" 2>/dev/null || true
                    continue
                  fi
                fi
              else
                if python3 "$ROUND_DIR/helper.py" is_stale_remote_lock "$lock_dir" 2>/dev/null; then
                  rm -rf "$lock_dir" 2>/dev/null || true
                  continue
                fi
              fi
              if [ "$waited" -ge 960 ]; then
                EXIT_REASON="Timed out waiting for workdir lock $lock_name"
                return 1
              fi
              if [ $((waited % 15)) -eq 0 ]; then
                touch "$ROUND_DIR/heartbeat" 2>/dev/null || true
              fi
              sleep 1
              waited=$((waited + 1))
            done
          done
          return 0
        }

        cleanup() {
          local rc=$?
          if [ "$CLEANUP_DONE" -eq 1 ]; then
            return
          fi
          CLEANUP_DONE=1
          trap '' TERM INT

          if [ -n "$HEARTBEAT_PID" ]; then
            python3 "$ROUND_DIR/helper.py" kill_tree "$HEARTBEAT_PID" 2>/dev/null || true
            kill -TERM "$HEARTBEAT_PID" 2>/dev/null || true
            wait "$HEARTBEAT_PID" 2>/dev/null || true
            HEARTBEAT_PID=""
          fi

          if [ -n "$AGENT_CHILD_PID" ]; then
            python3 "$ROUND_DIR/helper.py" kill_tree "$AGENT_CHILD_PID" 2>/dev/null || true
            kill -TERM "$AGENT_CHILD_PID" 2>/dev/null || true
            wait "$AGENT_CHILD_PID" 2>/dev/null || true
            AGENT_CHILD_PID=""
          fi

          if [ "$FINAL_STATE" = "running" ]; then
            FINAL_STATE="failed"
            [ -n "$EXIT_REASON" ] || EXIT_REASON="Runner exited unexpectedly (status $rc)"
          fi

          if [ -f "$ROUND_DIR/cancel.requested" ] && [ "$FINAL_STATE" != "fixed" ] && [ "$FINAL_STATE" != "awaiting_batch_approval" ]; then
            FINAL_STATE="cancelled"
            [ -n "$EXIT_REASON" ] || EXIT_REASON="Cancelled by user"
          fi

          if [ "$FINAL_STATE" != "fixed" ] && [ "$FINAL_STATE" != "awaiting_batch_approval" ] && [ "$BACKUP_READY" -eq 1 ]; then
            set_stage "Restoring workspace backup…"
            python3 "$ROUND_DIR/helper.py" rollback "$ROUND_DIR" "$SCRIPT_PATH" || true
          fi

          release_locks

          local completed_ts
          completed_ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
          if [ -f "$ROUND_DIR/mail.json" ] && [ "$SANDBOX_BLOCKED" -eq 0 ] && [ ! -f "$ROUND_DIR/cancel.requested" ]; then
            case "$FINAL_STATE" in
              fixed|awaiting_batch_approval|unfixable|timed_out|failed)
                set_stage "Sending summary email…"
                python3 "$ROUND_DIR/helper.py" send_round_email \\
                  "$ROUND_DIR" \\
                  "$FINAL_STATE" \\
                  "$ROUND_NUM" \\
                  "$AGENT_KIND" \\
                  "$SCRIPT_MODIFIED" \\
                  "$RESUBMIT_IDS_CSV" \\
                  "$EXIT_REASON" \\
                  "$completed_ts" || true
                ;;
            esac
          fi
          rm -f "$ROUND_DIR/mail.json" 2>/dev/null || true

          python3 "$ROUND_DIR/helper.py" write_status \\
            "$ROUND_DIR" \\
            "$FINAL_STATE" \\
            "$ROUND_NUM" \\
            "$AGENT_KIND" \\
            "$SCRIPT_MODIFIED" \\
            "$RESUBMIT_IDS_CSV" \\
            "$DISCOVERED_SESSION_ID" \\
            "$EXIT_REASON" \\
            "$completed_ts" || true
        }

        on_term() {
          if [ "$CLEANUP_DONE" -eq 1 ]; then
            return
          fi
          FINAL_STATE="cancelled"
          EXIT_REASON="Cancelled by user"
          if [ -n "$AGENT_CHILD_PID" ]; then
            python3 "$ROUND_DIR/helper.py" kill_tree "$AGENT_CHILD_PID" 2>/dev/null || true
            kill -TERM "$AGENT_CHILD_PID" 2>/dev/null || true
          fi
          exit 143
        }

        on_int() {
          if [ "$CLEANUP_DONE" -eq 1 ]; then
            return
          fi
          FINAL_STATE="cancelled"
          EXIT_REASON="Interrupted"
          if [ -n "$AGENT_CHILD_PID" ]; then
            python3 "$ROUND_DIR/helper.py" kill_tree "$AGENT_CHILD_PID" 2>/dev/null || true
            kill -TERM "$AGENT_CHILD_PID" 2>/dev/null || true
          fi
          exit 130
        }

        trap cleanup EXIT
        trap on_term TERM
        trap on_int INT

        set_stage "Acquiring workspace lock…"
        if ! acquire_locks; then
          FINAL_STATE="failed"
          exit 1
        fi

        start_heartbeat

        set_stage "Creating pre-edit backup…"
        if ! python3 "$ROUND_DIR/helper.py" backup "$BACKUP_DIR" "$SCRIPT_PATH" "$EDIT_ROOT" "$WORKDIR"; then
          FINAL_STATE="failed"
          EXIT_REASON="Failed to create pre-edit backup snapshot"
          exit 1
        fi
        BACKUP_READY=1

        set_stage "Running \(agent.displayName) (Round \(round))…"
        START_EPOCH="$(date +%s)"
        \(agentInvocationBlock)
        END_EPOCH="$(date +%s)"
        AGENT_ELAPSED=$((END_EPOCH - START_EPOCH))

        if [ "$AGENT_RC" -eq 124 ] || { [ "$AGENT_RC" -eq 137 ] && [ "$AGENT_ELAPSED" -ge 890 ]; }; then
          FINAL_STATE="timed_out"
          EXIT_REASON="Debugging round timed out after \(roundTimeoutSeconds)s"
          exit 124
        fi

        if ! python3 "$ROUND_DIR/helper.py" extract_result "$AGENT_KIND" "$ROUND_DIR" "$SESSION_DIR"; then
          if [ "$AGENT_KIND" = "codex" ] && [ "$ALLOW_UNSANDBOXED" -eq 0 ] && python3 "$ROUND_DIR/helper.py" has_sandbox_error "$STDERR_FILE" "$EVENTS_FILE"; then
            SANDBOX_BLOCKED=1
            FINAL_STATE="failed"
            EXIT_REASON="Codex workspace-write sandbox was blocked on cluster. Switch to Grok Build or enable unsandboxed Codex in Settings."
          else
            _err_snip="$(python3 "$ROUND_DIR/helper.py" error_snippet "$STDERR_FILE" "$EVENTS_FILE" 2>/dev/null || true)"
            FINAL_STATE="failed"
            if [ -n "$_err_snip" ]; then
              EXIT_REASON="Coding agent exited ($AGENT_RC): $_err_snip"
            else
              EXIT_REASON="Coding agent exited ($AGENT_RC) without a valid verdict"
            fi
          fi
          exit 1
        fi

        DISCOVERED_SESSION_ID="$(python3 "$ROUND_DIR/helper.py" read_field "$RESULT_FILE" "agentSessionID" 2>/dev/null || true)"
        VERDICT="$(python3 "$ROUND_DIR/helper.py" read_field "$RESULT_FILE" "verdict" 2>/dev/null || true)"

        if [ "$VERDICT" = "unfixable" ]; then
          FINAL_STATE="unfixable"
          exit 0
        fi

        if [ "$VERDICT" != "fixed" ]; then
          FINAL_STATE="failed"
          EXIT_REASON="Unexpected agent verdict: $VERDICT"
          exit 1
        fi

        if [ -f "$BACKUP_DIR/script.orig" ] && [ -f "$SCRIPT_PATH" ]; then
          if ! cmp -s "$BACKUP_DIR/script.orig" "$SCRIPT_PATH"; then
            SCRIPT_MODIFIED=1
          fi
        fi

        set_stage "Computing workspace diff…"
        python3 "$ROUND_DIR/helper.py" write_diff "$ROUND_DIR" "$SCRIPT_PATH" || true

        if [ "$AUTO_RESUBMIT" -eq 1 ]; then
          set_stage "Resubmitting fixed Slurm job(s)…"
          if ! bash "$ROUND_DIR/tasks.sh" >"$ROUND_DIR/sbatch.out" 2>"$ROUND_DIR/sbatch.err"; then
            _sb_err="$(cat "$ROUND_DIR/sbatch.err" 2>/dev/null | tr '\\n' ' ' | head -c 400)"
            FINAL_STATE="failed"
            EXIT_REASON="sbatch resubmission failed: $_sb_err"
            exit 1
          fi
          RESUBMIT_IDS_CSV="$(python3 "$ROUND_DIR/helper.py" parse_sbatch_ids "$ROUND_DIR/sbatch.out" 2>/dev/null || true)"
          FINAL_STATE="fixed"
        else
          FINAL_STATE="awaiting_batch_approval"
        fi
        exit 0
        """
    }

    private static func buildAgentInvocationBlock(
        agent: CodingAgentKind,
        round: Int,
        workDir: String,
        editRoot: String,
        allowUnsandboxedCodex: Bool,
        explicitThreadID: String?,
        allowServerSessionFallback: Bool,
        shareSessionPerScript: Bool,
        additionalTaskWorkDirs: [String],
        grokSessionID: String
    ) -> String {
        let addDirArgs = (["\"$WORKDIR\""] + additionalTaskWorkDirs.map(ShellQuoting.singleQuote))
            .map { "--add-dir \($0)" }
            .joined(separator: " ")

        switch agent {
        case .codex:
            let sandboxName = allowUnsandboxedCodex ? "danger-full-access" : "workspace-write"
            let writableList = Array(Set(([editRoot, workDir] + additionalTaskWorkDirs).filter { !$0.isEmpty })).sorted()
            let tomlRoots = writableList.map(tomlQuotedString).joined(separator: ",")
            let sandboxModeArg = ShellQuoting.singleQuote("sandbox_mode=\"\(sandboxName)\"")
            let writableRootsArg = ShellQuoting.singleQuote("writable_roots=[\(tomlRoots)]")
            let approvalArg = ShellQuoting.singleQuote("approval_policy=\"never\"")
            let freshExecBlock = """
            run_agent_with_timeout codex exec -C "$EDIT_ROOT" \(addDirArgs) --skip-git-repo-check -s \(sandboxName) -c \(approvalArg) --json --output-schema "$SCHEMA_FILE" -o "$RESULT_FILE" - < "$PROMPT_FILE" > "$EVENTS_FILE" 2> "$STDERR_FILE" &
            AGENT_CHILD_PID=$!
            wait "$AGENT_CHILD_PID"
            AGENT_RC=$?
            AGENT_CHILD_PID=""
            """

            let trimmedExplicit = explicitThreadID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if round > 1 && !trimmedExplicit.isEmpty {
                return codexResumeInvocationBlock(
                    threadRef: ShellQuoting.singleQuote(trimmedExplicit),
                    sandboxModeArg: sandboxModeArg,
                    writableRootsArg: writableRootsArg,
                    approvalArg: approvalArg,
                    fallbackBlock: nil
                )
            }

            if round > 1 && allowServerSessionFallback {
                let resumeBlock = codexResumeInvocationBlock(
                    threadRef: "\"$THREAD_ID\"",
                    sandboxModeArg: sandboxModeArg,
                    writableRootsArg: writableRootsArg,
                    approvalArg: approvalArg,
                    fallbackBlock: nil
                )
                return """
                THREAD_ID="$(python3 "$ROUND_DIR/helper.py" read_session_id "$SESSION_DIR/session.json" "codex" 2>/dev/null || true)"
                if [ -n "$THREAD_ID" ]; then
                \(indentedLines(resumeBlock, by: 2))
                else
                \(indentedLines(freshExecBlock, by: 2))
                fi
                """
            }

            if round == 1 && shareSessionPerScript {
                if !trimmedExplicit.isEmpty {
                    return codexResumeInvocationBlock(
                        threadRef: ShellQuoting.singleQuote(trimmedExplicit),
                        sandboxModeArg: sandboxModeArg,
                        writableRootsArg: writableRootsArg,
                        approvalArg: approvalArg,
                        fallbackBlock: freshExecBlock
                    )
                }
                if allowServerSessionFallback {
                    let resumeBlock = codexResumeInvocationBlock(
                        threadRef: "\"$THREAD_ID\"",
                        sandboxModeArg: sandboxModeArg,
                        writableRootsArg: writableRootsArg,
                        approvalArg: approvalArg,
                        fallbackBlock: freshExecBlock
                    )
                    return """
                    THREAD_ID="$(python3 "$ROUND_DIR/helper.py" read_session_id "$SESSION_DIR/session.json" "codex" 2>/dev/null || true)"
                    if [ -n "$THREAD_ID" ]; then
                    \(indentedLines(resumeBlock, by: 2))
                    else
                    \(indentedLines(freshExecBlock, by: 2))
                    fi
                    """
                }
            }

            return freshExecBlock

        case .grokBuild:
            let quotedSession = ShellQuoting.singleQuote(grokSessionID)
            let quotedSchema = ShellQuoting.singleQuote(verdictJSONSchema)
            return """
            run_agent_with_timeout grok -p --cwd "$EDIT_ROOT" \(addDirArgs) -s \(quotedSession) --permission-mode acceptEdits --always-approve --no-plan --output-format json --json-schema \(quotedSchema) --prompt-file "$PROMPT_FILE" > "$RAW_FILE" 2> "$STDERR_FILE" &
            AGENT_CHILD_PID=$!
            wait "$AGENT_CHILD_PID"
            AGENT_RC=$?
            AGENT_CHILD_PID=""
            """
        }
    }

    private static func codexResumeInvocationBlock(
        threadRef: String,
        sandboxModeArg: String,
        writableRootsArg: String,
        approvalArg: String,
        fallbackBlock: String?
    ) -> String {
        var lines: [String] = [
            "cd \"$EDIT_ROOT\" || true",
            "run_agent_with_timeout codex exec resume \(threadRef) --skip-git-repo-check -c \(sandboxModeArg) -c \(writableRootsArg) -c \(approvalArg) --json --output-schema \"$SCHEMA_FILE\" -o \"$RESULT_FILE\" - < \"$PROMPT_FILE\" > \"$EVENTS_FILE\" 2> \"$STDERR_FILE\" &",
            "AGENT_CHILD_PID=$!",
            "wait \"$AGENT_CHILD_PID\"",
            "AGENT_RC=$?",
            "AGENT_CHILD_PID=\"\""
        ]
        if let fallbackBlock {
            lines.append("""
            if [ "$AGENT_RC" -ne 0 ] && [ "$AGENT_RC" -ne 124 ] && [ "$AGENT_RC" -ne 137 ] && [ "$AGENT_RC" -ne 143 ] && [ "$AGENT_RC" -ne 130 ] && [ ! -s "$RESULT_FILE" ] && [ ! -f "$ROUND_DIR/cancel.requested" ]; then
              if [ "$ALLOW_UNSANDBOXED" -ne 0 ] || ! python3 "$ROUND_DIR/helper.py" has_sandbox_error "$STDERR_FILE" "$EVENTS_FILE"; then
                rm -f "$RESULT_FILE" "$EVENTS_FILE" "$STDERR_FILE"
            \(indentedLines(fallbackBlock, by: 4))
              fi
            fi
            """)
        }
        return lines.joined(separator: "\n")
    }

    private static func indentedLines(_ block: String, by spaces: Int) -> String {
        let prefix = String(repeating: " ", count: spaces)
        return block
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { prefix + $0 }
            .joined(separator: "\n")
    }

    private static let base64EncodeHelper = """
    _smon_b64() {
      if base64 -w 0 </dev/null >/dev/null 2>&1; then
        base64 -w 0
      else
        base64 | tr -d '\\r\\n'
      fi
    }
    """

    // MARK: - Embedded Python Helper

    private static let pythonHelperScript = #"""
    #!/usr/bin/env python3
    import difflib
    import fnmatch
    import json
    import os
    import shutil
    import signal
    import smtplib
    import ssl
    import subprocess
    import sys
    import tarfile
    import time
    from email.message import EmailMessage
    from email.utils import formatdate, make_msgid

    EXCLUDED_DIR_NAMES = {
        ".git", ".slurm-monitor-agent", ".codegraph",
        ".venv", "venv", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache",
        "node_modules", "wandb", "hf_cache", ".cache", "local_datasets",
        "checkpoints", "tensorboard", "triton_cache", "inductor_cache", "torch_compile_cache",
    }
    EXCLUDED_GLOBS = (
        "*.pt", "*.pth", "*.ckpt", "*.safetensors", "*.bin", "*.onnx", "*.gguf", "*.sif",
        "*.h5", "*.hdf5", "*.parquet", "*.arrow", "*.npy", "*.npz",
        "*.tar*", "*.zip", "*.gz", "*.bz2", "*.xz", "*.zst",
        "slurm-*.out", "slurm-*.err", "*.out", "*.err",
    )
    MAX_SCAN_FILES = 25000
    MAX_FILE_BYTES = 20 * 1024 * 1024
    MAX_TOTAL_BYTES = 100 * 1024 * 1024
    MAX_PATCH_BYTES = 262_144
    MAX_DIFF_EXCERPT_BYTES = 8_192


    def write_atomic(path, text):
        tmp = f"{path}.tmp.{os.getpid()}"
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write(text)
        os.replace(tmp, path)


    def read_json(path, default=None):
        try:
            with open(path, "r", encoding="utf-8") as fh:
                return json.load(fh)
        except Exception:
            return default


    def is_excluded(name):
        lowered = name.lower()
        return any(fnmatch.fnmatch(name, pat) or fnmatch.fnmatch(lowered, pat) for pat in EXCLUDED_GLOBS)


    def canonical_roots(edit_root, work_dir):
        candidates = []
        for raw in (edit_root, work_dir):
            if raw and os.path.isdir(raw):
                candidates.append(os.path.realpath(raw))
        unique = sorted(set(candidates))
        minimal = []
        for path in unique:
            covered = False
            for existing in minimal:
                try:
                    if os.path.commonpath([existing, path]) == existing:
                        covered = True
                        break
                except ValueError:
                    pass
            if not covered:
                minimal.append(path)
        return minimal


    def scan_root_entries(root, allow_git=True):
        if not root or not os.path.isdir(root):
            return [], set(), "walk", False

        if allow_git:
            try:
                inside = subprocess.run(
                    ["git", "-C", root, "rev-parse", "--is-inside-work-tree"],
                    capture_output=True, text=True, check=False, timeout=5,
                )
                if inside.returncode == 0 and inside.stdout.strip() == "true":
                    ls_cmd = [
                        "git", "-C", root, "ls-files", "-z",
                        "--cached", "--others", "--exclude-standard",
                    ]
                    for ex_d in sorted(EXCLUDED_DIR_NAMES - {".git"}):
                        ls_cmd.extend(["-x", ex_d])
                    ls_cmd.extend(["--", "."])
                    ls_res = subprocess.run(
                        ls_cmd, capture_output=True, check=False, timeout=15,
                    )
                    if ls_res.returncode == 0:
                        files_set = set()
                        dirs_set = {root}
                        truncated = False
                        for entry in ls_res.stdout.split(b"\x00"):
                            if not entry:
                                continue
                            raw_rel = entry.decode("utf-8", errors="surrogateescape")
                            rel = os.path.normpath(raw_rel)
                            if rel in ("", ".") or rel.startswith("..") or os.path.isabs(rel):
                                continue
                            parts = rel.split(os.sep)
                            if any(p in EXCLUDED_DIR_NAMES for p in parts[:-1]):
                                continue
                            fname = parts[-1]
                            if fname in EXCLUDED_DIR_NAMES or is_excluded(fname):
                                continue
                            full = os.path.join(root, rel)
                            if not os.path.lexists(full):
                                continue
                            if os.path.isdir(full) and not os.path.islink(full):
                                continue
                            if len(files_set) >= MAX_SCAN_FILES:
                                truncated = True
                                break
                            files_set.add(full)
                            cur_d = os.path.dirname(full)
                            while cur_d and len(cur_d) >= len(root) and cur_d not in dirs_set:
                                dirs_set.add(cur_d)
                                if cur_d == root:
                                    break
                                parent_d = os.path.dirname(cur_d)
                                if parent_d == cur_d:
                                    break
                                cur_d = parent_d
                        return sorted(files_set), dirs_set, "git", truncated
            except Exception:
                pass

        dirs_set = {root}
        files_set = set()
        truncated = False
        for dirpath, dirnames, filenames in os.walk(root, topdown=True, followlinks=False):
            dirnames[:] = sorted(d for d in dirnames if d not in EXCLUDED_DIR_NAMES)
            for d in dirnames:
                dirs_set.add(os.path.join(dirpath, d))
            for fname in sorted(filenames):
                if fname in EXCLUDED_DIR_NAMES or is_excluded(fname):
                    continue
                full = os.path.join(dirpath, fname)
                if len(files_set) >= MAX_SCAN_FILES:
                    truncated = True
                    break
                files_set.add(full)
            if truncated:
                break
        return sorted(files_set), dirs_set, "walk", truncated


    def cmd_merge_session(old_path, new_path):
        old_data = read_json(old_path, {}) or {}
        new_data = read_json(new_path, {}) or {}
        merged_ids = {}
        old_ids = old_data.get("agentSessionIds")
        if isinstance(old_ids, dict):
            for k, v in old_ids.items():
                if v:
                    merged_ids[str(k)] = str(v)
        elif old_data.get("agentSessionID") and old_data.get("agent"):
            merged_ids[str(old_data["agent"])] = str(old_data["agentSessionID"])
        new_ids = new_data.get("agentSessionIds")
        if isinstance(new_ids, dict):
            for k, v in new_ids.items():
                if v:
                    merged_ids[str(k)] = str(v)
        if merged_ids:
            new_data["agentSessionIds"] = merged_ids
        agent = new_data.get("agent")
        if not new_data.get("agentSessionID") and agent and merged_ids.get(agent):
            new_data["agentSessionID"] = merged_ids[agent]
        write_atomic(old_path, json.dumps(new_data, sort_keys=True))


    def cmd_init_status(init_path, status_path, round_dir):
        data = read_json(init_path, {"state": "running"}) or {"state": "running"}
        data["remoteRoundDir"] = round_dir
        write_atomic(status_path, json.dumps(data, sort_keys=True))


    def cmd_is_stale_lock(lock_dir):
        try:
            age = time.time() - os.path.getmtime(lock_dir)
            sys.exit(0 if age > 5.0 else 1)
        except Exception:
            sys.exit(1)


    def cmd_is_stale_remote_lock(lock_dir):
        mtimes = []
        for path in (os.path.join(lock_dir, "heartbeat"), os.path.join(lock_dir, "pid"), lock_dir):
            if os.path.exists(path):
                try:
                    mtimes.append(os.path.getmtime(path))
                except OSError:
                    pass
        if not mtimes:
            sys.exit(1)
        age = time.time() - max(mtimes)
        sys.exit(0 if age > 1080.0 else 1)


    def cmd_backup(backup_dir, script_path, edit_root, work_dir):
        os.makedirs(backup_dir, exist_ok=True)
        if script_path and os.path.isfile(script_path):
            shutil.copy2(script_path, os.path.join(backup_dir, "script.orig"))

        roots = canonical_roots(edit_root, work_dir)
        write_atomic(os.path.join(backup_dir, "roots.json"), json.dumps(roots))

        manifest_files = []
        manifest_dirs = []
        roots_meta = {}
        total_bytes = 0
        tar_path = os.path.join(backup_dir, "pre-tree.tar.gz")
        tar_tmp = tar_path + f".tmp.{os.getpid()}"

        with tarfile.open(tar_tmp, "w:gz") as tar:
            for idx, root in enumerate(roots):
                files_list, dirs_set, scan_mode, scan_truncated = scan_root_entries(root)
                roots_meta[root] = {"mode": scan_mode, "truncated": scan_truncated}
                manifest_dirs.extend(dirs_set)

                for full in files_list:
                    rel = os.path.relpath(full, root)
                    manifest_files.append(full)
                    arcname = f"root_{idx}/{rel}"
                    try:
                        st = os.lstat(full)
                    except OSError:
                        continue
                    if os.path.islink(full):
                        try:
                            tar.add(full, arcname=arcname, recursive=False)
                        except OSError:
                            pass
                        continue
                    if not os.path.isfile(full):
                        continue
                    if st.st_size >= MAX_FILE_BYTES:
                        continue
                    if total_bytes + st.st_size > MAX_TOTAL_BYTES:
                        continue
                    try:
                        tar.add(full, arcname=arcname, recursive=False)
                        total_bytes += st.st_size
                    except OSError:
                        pass

        os.replace(tar_tmp, tar_path)
        write_atomic(os.path.join(backup_dir, "meta.json"), json.dumps(roots_meta, sort_keys=True))
        write_atomic(os.path.join(backup_dir, "pre-manifest.txt"), "\n".join(sorted(set(manifest_files))) + "\n")
        write_atomic(os.path.join(backup_dir, "pre-dirs.txt"), "\n".join(sorted(set(manifest_dirs))) + "\n")

        if edit_root and os.path.isdir(edit_root):
            try:
                inside = subprocess.run(
                    ["git", "-C", edit_root, "rev-parse", "--is-inside-work-tree"],
                    capture_output=True, text=True, check=False, timeout=5,
                )
                if inside.returncode == 0 and inside.stdout.strip() == "true":
                    st_res = subprocess.run(
                        ["git", "-C", edit_root, "status", "--porcelain", "-uno"],
                        capture_output=True, text=True, check=False, timeout=5,
                    )
                    diff_res = subprocess.run(
                        ["git", "-C", edit_root, "diff", "HEAD"],
                        capture_output=True, text=True, check=False, timeout=5,
                    )
                    write_atomic(os.path.join(backup_dir, "git-status.txt"), st_res.stdout or "")
                    write_atomic(os.path.join(backup_dir, "git-diff.patch"), (diff_res.stdout or "")[:MAX_PATCH_BYTES])
            except Exception:
                pass


    def load_manifest_set(path):
        try:
            with open(path, "r", encoding="utf-8") as fh:
                return {line.rstrip("\n") for line in fh if line.rstrip("\n")}
        except OSError:
            return set()


    def read_text_bytes(raw):
        if b"\x00" in raw:
            return None
        return raw.decode("utf-8", errors="replace").splitlines(keepends=True)


    def compute_diff_artifacts(round_dir, script_path):
        backup_dir = os.path.join(round_dir, "backup")
        roots = read_json(os.path.join(backup_dir, "roots.json"), []) or []
        pre_manifest = load_manifest_set(os.path.join(backup_dir, "pre-manifest.txt"))
        tar_path = os.path.join(backup_dir, "pre-tree.tar.gz")

        stat_lines = []
        patch_chunks = []
        total_ins = 0
        total_del = 0
        seen_paths = set()

        if os.path.isfile(tar_path):
            with tarfile.open(tar_path, "r:gz") as tar:
                for member in tar.getmembers():
                    if not member.isfile():
                        continue
                    parts = member.name.split("/", 1)
                    if len(parts) != 2 or not parts[0].startswith("root_"):
                        continue
                    try:
                        idx = int(parts[0][5:])
                        root = roots[idx]
                    except (ValueError, IndexError):
                        continue
                    rel = parts[1]
                    target = os.path.join(root, rel)
                    seen_paths.add(os.path.realpath(target) if os.path.exists(target) else target)
                    old_fh = tar.extractfile(member)
                    old_bytes = old_fh.read() if old_fh else b""
                    if os.path.isfile(target) and not os.path.islink(target):
                        with open(target, "rb") as cur_fh:
                            new_bytes = cur_fh.read()
                    else:
                        new_bytes = b""

                    if old_bytes == new_bytes:
                        continue

                    old_lines = read_text_bytes(old_bytes)
                    new_lines = read_text_bytes(new_bytes)
                    display_name = rel if len(roots) == 1 else target
                    if old_lines is None or new_lines is None:
                        stat_lines.append(f" {display_name} | Bin")
                        patch_chunks.append(f"Binary files a/{display_name} and b/{display_name} differ\n")
                        continue
                    udiff = list(difflib.unified_diff(old_lines, new_lines, fromfile=f"a/{display_name}", tofile=f"b/{display_name}"))
                    if udiff:
                        ins = sum(1 for ln in udiff if ln.startswith("+") and not ln.startswith("+++"))
                        dels = sum(1 for ln in udiff if ln.startswith("-") and not ln.startswith("---"))
                        total_ins += ins
                        total_del += dels
                        stat_lines.append(f" {display_name} | {ins + dels} {'+' * min(ins, 20)}{'-' * min(dels, 20)}")
                        patch_chunks.append("".join(udiff))

        # Check canonical script outside roots if applicable
        if script_path:
            orig_script = os.path.join(backup_dir, "script.orig")
            real_script = os.path.realpath(script_path) if os.path.exists(script_path) else script_path
            if real_script not in seen_paths and os.path.isfile(orig_script):
                with open(orig_script, "rb") as fh1:
                    old_b = fh1.read()
                new_b = b""
                if os.path.isfile(script_path):
                    with open(script_path, "rb") as fh2:
                        new_b = fh2.read()
                if old_b != new_b:
                    old_l = read_text_bytes(old_b) or []
                    new_l = read_text_bytes(new_b) or []
                    udiff = list(difflib.unified_diff(old_l, new_l, fromfile=f"a/{script_path}", tofile=f"b/{script_path}"))
                    if udiff:
                        ins = sum(1 for ln in udiff if ln.startswith("+") and not ln.startswith("+++"))
                        dels = sum(1 for ln in udiff if ln.startswith("-") and not ln.startswith("---"))
                        total_ins += ins
                        total_del += dels
                        stat_lines.append(f" {os.path.basename(script_path)} | {ins + dels}")
                        patch_chunks.append("".join(udiff))

        # Include newly created files in patch & stat
        roots_meta = read_json(os.path.join(backup_dir, "meta.json"), {}) or {}
        for idx, root in enumerate(roots):
            if not os.path.isdir(root):
                continue
            meta = roots_meta.get(root) if isinstance(roots_meta, dict) else None
            prev_mode = meta.get("mode") if isinstance(meta, dict) else None
            prev_truncated = bool(meta.get("truncated")) if isinstance(meta, dict) else False
            if prev_truncated:
                continue
            cur_files, _, cur_mode, _ = scan_root_entries(root, allow_git=(prev_mode != "walk"))
            if prev_mode == "git" and cur_mode != "git":
                continue
            for full in cur_files:
                if full in pre_manifest:
                    continue
                rel = os.path.relpath(full, root)
                display_name = rel if len(roots) == 1 else full
                if os.path.islink(full) or not os.path.isfile(full):
                    stat_lines.append(f" {display_name} | new")
                    continue
                try:
                    if os.path.getsize(full) > 512 * 1024:
                        stat_lines.append(f" {display_name} | new (large)")
                        continue
                    with open(full, "rb") as fh:
                        new_bytes = fh.read()
                except OSError:
                    continue
                new_lines = read_text_bytes(new_bytes)
                if new_lines is None:
                    stat_lines.append(f" {display_name} | Bin (new)")
                    continue
                udiff = list(difflib.unified_diff([], new_lines, fromfile="/dev/null", tofile=f"b/{display_name}"))
                ins = len(new_lines)
                total_ins += ins
                stat_lines.append(f" {display_name} | {ins} {'+' * min(ins, 20)}")
                patch_chunks.append("".join(udiff))

        if stat_lines:
            summary_line = f" {len(stat_lines)} file(s) changed, {total_ins} insertion(s)(+), {total_del} deletion(s)(-)"
            stat_text = "\n".join(stat_lines + [summary_line]) + "\n"
        else:
            stat_text = ""
        patch_text = "".join(patch_chunks)[:MAX_PATCH_BYTES]
        return stat_text, patch_text


    def cmd_write_diff(round_dir, script_path):
        stat_text, patch_text = compute_diff_artifacts(round_dir, script_path)
        if stat_text:
            write_atomic(os.path.join(round_dir, "diff.stat"), stat_text)
        if patch_text:
            write_atomic(os.path.join(round_dir, "diff.patch"), patch_text)


    def restore_from_backup(round_dir, script_path):
        backup_dir = os.path.join(round_dir, "backup")
        roots = read_json(os.path.join(backup_dir, "roots.json"), []) or []
        roots_meta = read_json(os.path.join(backup_dir, "meta.json"), {}) or {}
        pre_manifest = load_manifest_set(os.path.join(backup_dir, "pre-manifest.txt"))
        pre_dirs = load_manifest_set(os.path.join(backup_dir, "pre-dirs.txt"))
        tar_path = os.path.join(backup_dir, "pre-tree.tar.gz")

        for root in roots:
            if not os.path.isdir(root):
                continue
            meta = roots_meta.get(root) if isinstance(roots_meta, dict) else None
            prev_mode = meta.get("mode") if isinstance(meta, dict) else None
            prev_truncated = bool(meta.get("truncated")) if isinstance(meta, dict) else False
            if prev_truncated:
                continue
            cur_files, cur_dirs, cur_mode, cur_truncated = scan_root_entries(root, allow_git=(prev_mode != "walk"))
            if prev_mode == "git" and cur_mode != "git":
                continue
            candidate_dirs = set()
            for full in cur_files:
                if full not in pre_manifest:
                    try:
                        os.unlink(full)
                    except OSError:
                        pass
                    cur_d = os.path.dirname(full)
                    while cur_d and len(cur_d) > len(root):
                        if cur_d not in pre_dirs:
                            candidate_dirs.add(cur_d)
                        parent_d = os.path.dirname(cur_d)
                        if parent_d == cur_d:
                            break
                        cur_d = parent_d
            if cur_mode == "walk" and not cur_truncated:
                for d in cur_dirs:
                    if d != root and d not in pre_dirs:
                        candidate_dirs.add(d)
            for d in sorted(candidate_dirs, key=len, reverse=True):
                try:
                    os.rmdir(d)
                except OSError:
                    pass

        if os.path.isfile(tar_path):
            with tarfile.open(tar_path, "r:gz") as tar:
                for member in tar.getmembers():
                    parts = member.name.split("/", 1)
                    if len(parts) != 2 or not parts[0].startswith("root_"):
                        continue
                    try:
                        idx = int(parts[0][5:])
                        root = roots[idx]
                    except (ValueError, IndexError):
                        continue
                    rel = os.path.normpath(parts[1])
                    if rel.startswith("..") or os.path.isabs(rel):
                        continue
                    target = os.path.join(root, rel)
                    os.makedirs(os.path.dirname(target), exist_ok=True)
                    if os.path.islink(target):
                        os.unlink(target)
                    if member.issym():
                        os.symlink(member.linkname, target)
                    elif member.isfile():
                        src = tar.extractfile(member)
                        if src is not None:
                            with open(target, "wb") as dst:
                                shutil.copyfileobj(src, dst)
                            try:
                                os.chmod(target, member.mode & 0o777)
                            except OSError:
                                pass

        orig_script = os.path.join(backup_dir, "script.orig")
        if script_path and os.path.isfile(orig_script):
            os.makedirs(os.path.dirname(script_path) or ".", exist_ok=True)
            shutil.copy2(orig_script, script_path)


    def cmd_rollback(round_dir, script_path):
        attempted_path = os.path.join(round_dir, "attempted.patch")
        if not os.path.exists(attempted_path):
            _, patch_text = compute_diff_artifacts(round_dir, script_path)
            write_atomic(attempted_path, patch_text)
        restore_from_backup(round_dir, script_path)


    def cmd_revert_fix(round_dir):
        session_dir = os.path.dirname(round_dir)
        sess = read_json(os.path.join(session_dir, "session.json"), {}) or {}
        script_path = sess.get("canonicalScriptPath", "")
        attempted = os.path.join(round_dir, "attempted.patch")
        if not os.path.exists(attempted):
            _, patch_text = compute_diff_artifacts(round_dir, script_path)
            write_atomic(attempted, patch_text)
        restore_from_backup(round_dir, script_path)
        status_path = os.path.join(round_dir, "status.json")
        st = read_json(status_path)
        if isinstance(st, dict):
            st["reverted"] = True
            write_atomic(status_path, json.dumps(st, sort_keys=True))


    def strip_code_fences(text):
        stripped = text.strip()
        if stripped.startswith("```"):
            lines = stripped.splitlines()
            if lines and lines[0].startswith("```"):
                lines = lines[1:]
            if lines and lines[-1].strip() == "```":
                lines = lines[:-1]
            stripped = "\n".join(lines).strip()
        return stripped


    def validate_verdict(obj):
        if not isinstance(obj, dict):
            return None
        verdict = obj.get("verdict")
        if verdict not in ("fixed", "unfixable"):
            return None
        return {
            "verdict": verdict,
            "rootCause": str(obj.get("rootCause", "")),
            "summary": str(obj.get("summary", "")),
            "filesModified": [str(x) for x in (obj.get("filesModified") or [])],
            "verificationNotes": str(obj.get("verificationNotes", "")),
        }


    def extract_codex_thread(events_path):
        if not os.path.isfile(events_path):
            return ""
        try:
            with open(events_path, "r", encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        obj = json.loads(line)
                    except Exception:
                        continue
                    if isinstance(obj, dict) and obj.get("type") == "thread.started" and obj.get("thread_id"):
                        return str(obj["thread_id"])
        except OSError:
            pass
        return ""


    def cmd_extract_result(agent_kind, round_dir, session_dir):
        result_path = os.path.join(round_dir, "agent-result.json")
        session_path = os.path.join(session_dir, "session.json")
        sess = read_json(session_path, {}) or {}
        discovered_id = ""

        if agent_kind == "codex":
            discovered_id = extract_codex_thread(os.path.join(round_dir, "agent-events.jsonl"))
            raw_verdict = read_json(result_path)
            verdict_obj = validate_verdict(raw_verdict)
            if verdict_obj is None:
                sys.exit(1)
        else:
            raw_path = os.path.join(round_dir, "agent-raw.json")
            raw_obj = read_json(raw_path)
            if raw_obj is None and os.path.isfile(raw_path):
                with open(raw_path, "r", encoding="utf-8", errors="replace") as fh:
                    for line in reversed(fh.read().splitlines()):
                        line = line.strip()
                        if not line:
                            continue
                        try:
                            raw_obj = json.loads(line)
                            break
                        except Exception:
                            continue
            if not isinstance(raw_obj, dict):
                sys.exit(1)
            if raw_obj.get("sessionId"):
                discovered_id = str(raw_obj["sessionId"])
            verdict_obj = validate_verdict(raw_obj)
            if verdict_obj is None:
                inner = raw_obj.get("text")
                if isinstance(inner, dict):
                    verdict_obj = validate_verdict(inner)
                elif isinstance(inner, str):
                    try:
                        parsed_inner = json.loads(strip_code_fences(inner))
                        verdict_obj = validate_verdict(parsed_inner)
                    except Exception:
                        verdict_obj = None
            if verdict_obj is None:
                sys.exit(1)

        if discovered_id:
            verdict_obj["agentSessionID"] = discovered_id
            sess["agentSessionID"] = discovered_id
            ids_map = sess.get("agentSessionIds")
            if not isinstance(ids_map, dict):
                ids_map = {}
            ids_map[agent_kind] = discovered_id
            sess["agentSessionIds"] = ids_map
            write_atomic(session_path, json.dumps(sess, sort_keys=True))

        write_atomic(result_path, json.dumps(verdict_obj, sort_keys=True))


    def cmd_read_field(json_path, field):
        obj = read_json(json_path, {}) or {}
        val = obj.get(field, "")
        if val is None:
            val = ""
        print(val)


    def cmd_read_session_id(session_path, agent_kind=None):
        obj = read_json(session_path, {}) or {}
        ids_map = obj.get("agentSessionIds")
        if agent_kind:
            if isinstance(ids_map, dict) and ids_map.get(agent_kind):
                print(ids_map[agent_kind])
                return
            if obj.get("agent") == agent_kind and obj.get("agentSessionID"):
                print(obj["agentSessionID"])
                return
            print("")
            return
        print(obj.get("agentSessionID") or "")


    def cmd_has_sandbox_error(*paths):
        keywords = ("landlock", "userns", "bwrap", "bubblewrap", "sandbox", "operation not permitted")
        for p in paths:
            if not os.path.isfile(p):
                continue
            try:
                with open(p, "r", encoding="utf-8", errors="replace") as fh:
                    content = fh.read().lower()
                if any(k in content for k in keywords):
                    sys.exit(0)
            except OSError:
                pass
        sys.exit(1)


    def cmd_error_snippet(*paths):
        for p in paths:
            if not os.path.isfile(p):
                continue
            try:
                with open(p, "r", encoding="utf-8", errors="replace") as fh:
                    lines = [ln.strip() for ln in fh.read().splitlines() if ln.strip()]
                if lines:
                    print(" | ".join(lines[-3:])[:400])
                    return
            except OSError:
                pass


    def cmd_parse_sbatch_ids(sbatch_out):
        if not os.path.isfile(sbatch_out):
            return
        ids = []
        with open(sbatch_out, "r", encoding="utf-8", errors="replace") as fh:
            for raw in fh:
                line = raw.strip()
                if not line:
                    continue
                job_id = line.split(";", 1)[0].strip()
                if job_id:
                    ids.append(job_id)
        print(",".join(ids))


    def load_round_artifacts(round_dir, script_mod):
        result_obj = read_json(os.path.join(round_dir, "agent-result.json"), {}) or {}
        diff_stat = None
        diff_excerpt = None
        diff_stat_path = os.path.join(round_dir, "diff.stat")
        diff_patch_path = os.path.join(round_dir, "diff.patch")
        if os.path.isfile(diff_stat_path):
            with open(diff_stat_path, "r", encoding="utf-8", errors="replace") as fh:
                diff_stat = fh.read().strip() or None
        if os.path.isfile(diff_patch_path):
            with open(diff_patch_path, "r", encoding="utf-8", errors="replace") as fh:
                txt = fh.read()
                diff_excerpt = txt[:MAX_DIFF_EXCERPT_BYTES] if txt else None

        files_modified = list(result_obj.get("filesModified", []))
        if script_mod == "1":
            session_dir = os.path.dirname(round_dir)
            sess = read_json(os.path.join(session_dir, "session.json"), {}) or {}
            script_path = sess.get("canonicalScriptPath", "")
            script_name = os.path.basename(script_path) if script_path else ""
            if script_name and not any(
                f == script_path or os.path.basename(f) == script_name for f in files_modified
            ):
                files_modified.append(script_name)
        return result_obj, diff_stat, diff_excerpt, files_modified


    def clean_header(value):
        return str(value).replace("\r", "").replace("\n", "")


    def send_smtp_message(cfg, subject, body):
        msg = EmailMessage()
        msg["From"] = clean_header(cfg["sender"])
        msg["To"] = clean_header(cfg["recipient"])
        msg["Subject"] = clean_header(subject)
        msg["Date"] = formatdate(localtime=False)
        msg["Message-ID"] = make_msgid(domain="slurm-monitor")
        msg.set_content(body)

        cafile = os.environ.get("SSL_CERT_FILE") or None
        context = ssl.create_default_context(cafile=cafile if (cafile and os.path.isfile(cafile)) else None)
        host = str(cfg["host"]).strip()
        port = int(cfg["port"])
        username = str(cfg["username"])
        password = str(cfg["password"])
        if cfg.get("security") == "sslTLS":
            with smtplib.SMTP_SSL(host, port, timeout=15, context=context, local_hostname="localhost") as server:
                server.login(username, password)
                server.send_message(msg)
        else:
            with smtplib.SMTP(host, port, timeout=15, local_hostname="localhost") as server:
                server.ehlo()
                server.starttls(context=context)
                server.ehlo()
                server.login(username, password)
                server.send_message(msg)


    def format_round_email(cfg, round_dir, state, round_num, agent_kind, script_mod, ids_csv, error_msg, completed_ts):
        result_obj, diff_stat, diff_excerpt, files_modified = load_round_artifacts(round_dir, script_mod)
        outcome_labels = {
            "fixed": "fixed",
            "awaiting_batch_approval": "awaiting approval",
            "unfixable": "unfixable",
            "timed_out": "timed out",
            "failed": "failed",
        }
        outcome_label = outcome_labels.get(state, state)
        agent_display = "Codex" if agent_kind == "codex" else ("Grok Build" if agent_kind == "grokBuild" else agent_kind)
        script_path = str(cfg.get("canonicalScriptPath", ""))
        script_display = str(cfg.get("scriptDisplayName") or (os.path.basename(script_path) if script_path else ""))
        cluster_name = str(cfg.get("clusterName", ""))
        max_rounds = int(cfg.get("maxRounds", 2) or 2)

        subject = f"[Slurm Monitor] {clean_header(outcome_label)}: {clean_header(script_display)} ({clean_header(cluster_name)})"

        tasks = cfg.get("attachedTasks") or []
        if tasks:
            failed_jobs_block = "\n".join(
                f"- {t.get('jobID', '')} ({t.get('jobName', '')}, state: {t.get('rawState', '')}, exit: {t.get('exitCode', '')})"
                for t in tasks
            )
        else:
            failed_jobs_block = "- None"

        modified_files_block = "\n".join(f"- {f}" for f in files_modified) if files_modified else "- None"
        resubmitted = [x for x in ids_csv.split(",") if x] if ids_csv else []
        resubmitted_display = ", ".join(resubmitted) if resubmitted else "None"

        verdict = result_obj.get("verdict") or (state if state in ("timed_out", "failed") else outcome_label)
        root_cause = result_obj.get("rootCause") or error_msg or "N/A"
        summary_text = result_obj.get("summary") or (
            error_msg if (state in ("timed_out", "failed") and error_msg) else "No round summary recorded."
        )

        lines = [
            f"Cluster: {cluster_name}",
            f"Script: {script_path}",
            f"Outcome: {outcome_label}",
            f"Verdict: {verdict}",
            f"Agent: {agent_display}",
            f"Round: {int(round_num)}/{max_rounds}",
            f"Timestamp: {completed_ts}",
            f"Resubmitted Slurm Jobs: {resubmitted_display}",
            "",
            "Failed Jobs:",
            failed_jobs_block,
            "",
            "Root Cause:",
            str(root_cause),
            "",
            "Summary:",
            str(summary_text),
            "",
            "Modified Files:",
            modified_files_block,
        ]

        verification_notes = str(result_obj.get("verificationNotes") or "").strip()
        if verification_notes:
            lines.extend(["", "Verification Notes:", verification_notes])
        if diff_stat:
            lines.extend(["", "Diff Stat:", diff_stat])
        if diff_excerpt:
            lines.extend(["", "Diff Excerpt:", diff_excerpt.strip()])

        return subject, "\n".join(lines)


    def cmd_send_round_email(round_dir, state, round_num, agent_kind, script_mod, ids_csv, error_msg, completed_ts):
        mail_path = os.path.join(round_dir, "mail.json")
        if not os.path.isfile(mail_path):
            return
        cfg = None
        try:
            cfg = read_json(mail_path)
        finally:
            try:
                os.unlink(mail_path)
            except OSError:
                pass
        if not isinstance(cfg, dict):
            return

        email_status_path = os.path.join(round_dir, "email-status.json")
        try:
            host = str(cfg.get("host", "")).strip()
            username = str(cfg.get("username", "")).strip()
            password = str(cfg.get("password", ""))
            sender = str(cfg.get("sender", "")).strip()
            recipient = str(cfg.get("recipient", "")).strip()
            port = int(cfg.get("port", 587))
            if not (host and username and password and sender and recipient and 1 <= port <= 65535):
                raise ValueError("Incomplete SMTP configuration")
            subject, body = format_round_email(
                cfg, round_dir, state, round_num, agent_kind, script_mod, ids_csv, error_msg, completed_ts
            )
            send_smtp_message(cfg, subject, body)
            write_atomic(
                email_status_path,
                json.dumps({"emailSent": True, "emailSentAt": completed_ts, "emailError": None}, sort_keys=True),
            )
        except Exception as exc:
            err = str(exc).replace("\r", " ").replace("\n", " ").strip()
            pw = str(cfg.get("password", "")) if isinstance(cfg, dict) else ""
            if pw:
                err = err.replace(pw, "<redacted>")
            if not err:
                err = exc.__class__.__name__
            write_atomic(
                email_status_path,
                json.dumps({"emailSent": False, "emailSentAt": None, "emailError": err[:300]}, sort_keys=True),
            )


    def cmd_write_status(round_dir, state, round_num, agent_kind, script_mod, ids_csv, sess_id, error_msg, completed_ts):
        result_obj, diff_stat, diff_excerpt, files_modified = load_round_artifacts(round_dir, script_mod)
        email_status = read_json(os.path.join(round_dir, "email-status.json"), {}) or {}
        resubmitted = [x for x in ids_csv.split(",") if x] if ids_csv else []
        payload = {
            "state": state,
            "round": int(round_num),
            "agent": agent_kind,
            "verdict": result_obj.get("verdict"),
            "rootCause": result_obj.get("rootCause", ""),
            "summary": result_obj.get("summary", ""),
            "filesModified": files_modified,
            "verificationNotes": result_obj.get("verificationNotes", ""),
            "diffStat": diff_stat,
            "diffExcerpt": diff_excerpt,
            "remoteRoundDir": round_dir,
            "scriptModified": script_mod == "1",
            "resubmittedJobIDs": resubmitted,
            "agentSessionID": sess_id or result_obj.get("agentSessionID") or None,
            "error": error_msg or None,
            "progress": None,
            "completedAt": completed_ts,
            "emailSent": bool(email_status.get("emailSent", False)),
            "emailSentAt": email_status.get("emailSentAt"),
            "emailError": email_status.get("emailError"),
        }
        write_atomic(os.path.join(round_dir, "status.json"), json.dumps(payload, sort_keys=True))


    def cmd_mark_approved(round_dir, raw_stdout):
        ids = []
        for raw in raw_stdout.splitlines():
            line = raw.strip()
            if not line:
                continue
            job_id = line.split(";", 1)[0].strip()
            if job_id:
                ids.append(job_id)

        status_path = os.path.join(round_dir, "status.json")
        st = read_json(status_path, {}) or {}
        st["state"] = "fixed"
        st["resubmittedJobIDs"] = ids
        st["error"] = None
        write_atomic(status_path, json.dumps(st, sort_keys=True))
        for jid in ids:
            print(jid)


    def cmd_progress(round_dir):
        stage_text = ""
        stage_path = os.path.join(round_dir, "stage.txt")
        if os.path.isfile(stage_path):
            try:
                with open(stage_path, "r", encoding="utf-8", errors="replace") as fh:
                    stage_text = fh.read().strip().replace("\n", " ")
            except OSError:
                pass

        if stage_text.startswith(("Computing workspace diff", "Resubmitting", "Restoring workspace", "Sending")):
            print(stage_text[:160])
            return

        events_path = os.path.join(round_dir, "agent-events.jsonl")
        if os.path.isfile(events_path):
            try:
                with open(events_path, "r", encoding="utf-8", errors="replace") as fh:
                    lines = fh.read().splitlines()
                for line in reversed(lines[-25:]):
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        obj = json.loads(line)
                    except Exception:
                        continue
                    if not isinstance(obj, dict):
                        continue
                    ev_type = str(obj.get("type") or "")
                    item = obj.get("item") if isinstance(obj.get("item"), dict) else {}
                    text = item.get("text") or obj.get("message")
                    if not text and item.get("type") == "command_execution" and item.get("command"):
                        text = f"Running: {item.get('command')}"
                    if not text and ev_type and ev_type not in (
                        "thread.started",
                        "turn.started",
                        "item.started",
                        "item.completed",
                        "turn.completed",
                    ):
                        text = ev_type
                    if text:
                        print(str(text).replace("\n", " ")[:160])
                        return
            except OSError:
                pass

        if stage_text:
            print(stage_text[:160])
            return

        log_path = os.path.join(round_dir, "runner.log")
        if os.path.isfile(log_path):
            try:
                with open(log_path, "r", encoding="utf-8", errors="replace") as fh:
                    lines = [ln.strip() for ln in fh.read().splitlines() if ln.strip()]
                if lines:
                    print(lines[-1][:160])
            except OSError:
                pass


    def cmd_kill_tree(root_pid_str):
        try:
            root_pid = int(root_pid_str)
        except ValueError:
            return
        try:
            ps_out = subprocess.check_output(["ps", "-eo", "pid=,ppid="], text=True)
        except Exception:
            return
        children = {}
        for line in ps_out.splitlines():
            parts = line.split()
            if len(parts) != 2:
                continue
            try:
                p, pp = int(parts[0]), int(parts[1])
                children.setdefault(pp, []).append(p)
            except ValueError:
                continue

        descendants = []
        stack = list(children.get(root_pid, []))
        while stack:
            cur = stack.pop()
            descendants.append(cur)
            stack.extend(children.get(cur, []))

        for pid in reversed(descendants):
            try:
                os.kill(pid, signal.SIGTERM)
            except OSError:
                pass
        try:
            os.kill(root_pid, signal.SIGTERM)
        except OSError:
            pass


    def cmd_ensure_cancelled(round_dir):
        try:
            os.unlink(os.path.join(round_dir, "mail.json"))
        except OSError:
            pass
        locks_file = os.path.join(round_dir, "locks.list")
        runner_pid = ""
        pid_path = os.path.join(round_dir, "runner.pid")
        if os.path.isfile(pid_path):
            try:
                with open(pid_path, "r", encoding="utf-8") as pfh:
                    runner_pid = pfh.read().strip()
            except OSError:
                pass
        if os.path.isfile(locks_file):
            try:
                with open(locks_file, "r", encoding="utf-8") as fh:
                    for raw in fh:
                        lock_dir = raw.strip()
                        if not lock_dir or not os.path.isdir(lock_dir):
                            continue
                        lock_pid_file = os.path.join(lock_dir, "pid")
                        holder = ""
                        if os.path.isfile(lock_pid_file):
                            try:
                                with open(lock_pid_file, "r", encoding="utf-8") as lfh:
                                    holder = lfh.read().strip()
                            except OSError:
                                pass
                        if not holder or holder == runner_pid:
                            shutil.rmtree(lock_dir, ignore_errors=True)
                os.unlink(locks_file)
            except OSError:
                pass
        status_path = os.path.join(round_dir, "status.json")
        st = read_json(status_path, {}) or {}
        if st.get("state") in ("fixed", "awaiting_batch_approval", "unfixable", "cancelled", "timed_out", "failed"):
            return
        session_dir = os.path.dirname(round_dir)
        sess = read_json(os.path.join(session_dir, "session.json"), {}) or {}
        script_path = sess.get("canonicalScriptPath", "")
        if os.path.isfile(os.path.join(round_dir, "backup", "pre-manifest.txt")):
            cmd_rollback(round_dir, script_path)
        st["state"] = "cancelled"
        st["error"] = "Cancelled by user"
        write_atomic(status_path, json.dumps(st, sort_keys=True))


    def main():
        cmd = sys.argv[1]
        args = sys.argv[2:]
        dispatch = {
            "merge_session": cmd_merge_session,
            "init_status": cmd_init_status,
            "is_stale_lock": cmd_is_stale_lock,
            "is_stale_remote_lock": cmd_is_stale_remote_lock,
            "backup": cmd_backup,
            "write_diff": cmd_write_diff,
            "rollback": cmd_rollback,
            "revert_fix": cmd_revert_fix,
            "extract_result": cmd_extract_result,
            "read_field": cmd_read_field,
            "read_session_id": cmd_read_session_id,
            "has_sandbox_error": cmd_has_sandbox_error,
            "error_snippet": cmd_error_snippet,
            "parse_sbatch_ids": cmd_parse_sbatch_ids,
            "send_round_email": cmd_send_round_email,
            "write_status": cmd_write_status,
            "mark_approved": cmd_mark_approved,
            "progress": cmd_progress,
            "kill_tree": cmd_kill_tree,
            "ensure_cancelled": cmd_ensure_cancelled,
        }
        fn = dispatch.get(cmd)
        if fn is None:
            sys.stderr.write(f"Unknown helper command: {cmd}\n")
            sys.exit(2)
        fn(*args)


    if __name__ == "__main__":
        main()
    """#
}

private struct SessionMetadataPayload: Codable {
    let canonicalScriptPath: String
    let workDir: String
    let editRoot: String
    let agent: String
    let agentSessionID: String?
    let agentSessionIds: [String: String]?
    let currentRound: Int
}

private struct RemoteRoundMailTaskPayload: Codable {
    let jobID: String
    let jobName: String
    let rawState: String
    let exitCode: String
}

private struct RemoteRoundMailPayload: Codable {
    let recipient: String
    let sender: String
    let host: String
    let port: Int
    let security: String
    let username: String
    let password: String
    let clusterName: String
    let canonicalScriptPath: String
    let scriptDisplayName: String
    let maxRounds: Int
    let attachedTasks: [RemoteRoundMailTaskPayload]
}

private struct RemoteTestEmailPayload: Codable {
    let host: String
    let port: Int
    let security: String
    let username: String
    let password: String
    let sender: String
    let recipient: String
    let subject: String
    let body: String
}

private struct RemoteStatusPayload: Codable {
    let state: String
    let round: Int?
    let agent: String?
    let verdict: String?
    let rootCause: String?
    let summary: String?
    let filesModified: [String]?
    let verificationNotes: String?
    let diffStat: String?
    let diffExcerpt: String?
    let remoteRoundDir: String?
    let scriptModified: Bool?
    let resubmittedJobIDs: [String]?
    let agentSessionID: String?
    let error: String?
    let progress: String?
    let completedAt: String?
    let emailSent: Bool?
    let emailSentAt: String?
    let emailError: String?

    func toSummary() -> DebugRoundSummary {
        let parsedAgent = agent.flatMap(CodingAgentKind.init(rawValue:)) ?? .codex
        let parsedDate: Date
        if let completedAt, !completedAt.isEmpty {
            parsedDate = (try? Date(completedAt, strategy: .iso8601)) ?? Date()
        } else {
            parsedDate = Date()
        }
        return DebugRoundSummary(
            round: round ?? 1,
            agent: parsedAgent,
            verdict: verdict ?? state,
            rootCause: rootCause ?? "",
            summary: summary ?? "",
            filesModified: filesModified ?? [],
            verificationNotes: verificationNotes ?? "",
            diffStat: diffStat,
            diffExcerpt: diffExcerpt,
            remoteRoundDir: remoteRoundDir,
            completedAt: parsedDate
        )
    }
}
