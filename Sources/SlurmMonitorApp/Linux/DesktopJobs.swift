import Foundation
import SlurmMonitorCore

extension Desktop {
  func jobs() {
    var count = 0
    for view in env.model.clusters where view.config.enabled {
      let c = view.config
      let freshness = view.status == .live ? "live" : "cached"
      for job in view.snapshot?.active ?? [] {
        count += 1
        let id = "\(c.id)/\(job.id)"
        let badge =
          env.resubmit.move(forClusterID: c.id, jobID: job.id).map {
            " · " + $0.move.badgeText(side: $0.side)
          } ?? ""
        row(
          2, "\(job.id) · \(job.name)",
          "\(c.name) · \(freshness) · \(job.state.rawValue)\(badge) · \(duration(job.elapsed))\n\(job.reasonOrNodes)"
        )
        if env.canCancelJob(job, on: view) {
          button(2, "Cancel job", "cancel/" + id) {
            self.confirm("Cancel job", "Cancel job \(job.id) on \(c.name)?") {
              guard let current = self.env.model.clusters.first(where: { $0.config.id == c.id && $0.config.enabled && $0.status == .live }),
                let active = current.snapshot?.active.first(where: { $0.id == job.id }),
                self.env.canCancelJob(active, on: current)
              else { throw DesktopError("This job is no longer active on a live cluster. Refresh and select it again.") }
              if let error = await self.env.cancelJob(active, on: current.config) { throw DesktopError(error) }
              self.feedback = "Cancelled \(active.id) on \(current.config.name)"
            }
          }
        }
        if env.canOfferManualMove(job, on: view) {
          if let hint = env.manualMoveWaitHint(job, on: view) {
            row(2, "Move availability", hint)
          } else {
            for dest in env.manualMoveDestinations(from: c) {
              if let why = dest.unavailableReason {
                row(2, "\(dest.cluster.name) unavailable", why)
                continue
              }
              button(
                2, "Move to \(dest.cluster.name)", "move/" + id + "/" + dest.cluster.id.uuidString
              ) {
                self.confirm(
                  "Move and submit",
                  "Copy job \(job.id)'s repository to \(dest.cluster.name) with Globus and submit a job there? The original stays queued. Whichever starts first wins and the other is cancelled."
                ) {
                  if let error = await self.env.startManualResubmit(
                    job: job, source: c, destination: dest.cluster)
                  {
                    throw DesktopError(error)
                  }
                  self.feedback = "Started move for job \(job.id)"
                }
              }
            }
          }
        }
      }
      for job in view.snapshot?.ended ?? [] {
        count += 1
        let badge =
          env.resubmit.move(forClusterID: c.id, jobID: job.id).map {
            " · " + $0.move.badgeText(side: $0.side)
          } ?? ""
        row(
          2, "\(job.id) · \(job.name)",
          "\(c.name) · \(freshness) · Ended · \(job.rawState ?? job.state.rawValue)\(badge) · \(duration(job.elapsed)) · Exit \(job.exitCode)"
        )
      }
    }
    if count == 0 { row(2, "No jobs", "Job records appear after a cluster refresh.") }
    for m in env.resubmit.moves {
      row(
        2, "Move \(m.originalJobID) · \(m.step.displayName)",
        [
          m.sourceClusterName + " → " + (m.destinationClusterName ?? "Selecting destination"),
          m.copyJobID.map { "Copy job " + $0 }, m.lastError, m.warning, m.emailStatus,
        ].compactMap { $0 }.joined(separator: "\n"))
      if m.step.isCancellable {
        button(2, "Cancel move", "cancelMove/" + m.id.uuidString) {
          self.confirm("Cancel move", "Stop this move and clean up any queued copy?") {
            self.env.cancelResubmitMove(m.id)
          }
        }
      }
      if env.canDismissFailedResubmitMove(m.id) {
        button(2, "Dismiss failed move", "dismissMove/" + m.id.uuidString) {
          self.env.dismissFailedResubmitMove(m.id)
        }
      }
    }
    if env.hasFinishedResubmitMoves {
      button(2, "Clear finished move history", "clearMoves") {
        self.env.clearFinishedResubmitMoves()
      }
    }
  }
  private func duration(_ seconds: TimeInterval?) -> String {
    guard let seconds, seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else {
      return "Duration unknown"
    }
    let s = Int(seconds)
    return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
  }
  func debug() {
    if let alert = env.autoDebug.pendingAgentUnavailableAlert {
      row(3, "Agent action required · " + alert.scriptDisplayName,
          alert.info.reason + "\n" + alert.info.remediation)
      button(3, "Dismiss alert", "dismiss-alert/" + alert.id.uuidString) {
        guard self.env.autoDebug.pendingAgentUnavailableAlert?.id == alert.id else { return }
        self.env.dismissAgentUnavailableAlert()
      }
    }
    let failures = env.model.dashboard.recentFailures
    row(3, "Recent failed jobs", failures.isEmpty ? "No recent failures." : "")
    for failure in failures {
      let c = failure.cluster
      let j = failure.job
      row(
        3, "\(j.id) · \(j.name)",
        "\(c.name) · \(j.rawState ?? j.state.rawValue) · Exit \(j.exitCode)")
      if env.isClusterLive(c.id), !env.isManualDebugInspecting(clusterID: c.id, jobID: j.id) {
        button(3, "Debug job", "debug/\(c.id)/\(j.id)") {
          self.env.startManualAutoDebug(cluster: c, job: j)
        }
      }
    }
    for s in env.autoDebug.activeSessions + env.autoDebug.historySessions {
      var text = [s.clusterName, "Round \(s.currentRound) of \(s.maxRounds)"]
      let phase: String
      switch s.phase {
      case .awaitingUserChoice(let deadline, _):
        phase = "Choose agent"
        if let deadline { text.append("Automatic start: " + deadline.formatted()) }
      case .waitingForClusterLogin: phase = "Waiting for login"
      case .preflightChecking(let a): phase = "Checking \(a.displayName)"
      case .agentUnavailable(let info):
        phase = "Agent unavailable"
        text += [info.reason, info.remediation]
      case .debugging(let a, _, _, _, let progress):
        phase = "Debugging with \(a.displayName)"
        if let progress { text.append(progress) }
      case .awaitingBatchApproval(_, _, _, let summary):
        phase = "Awaiting resubmission approval"
        text.append(summary.summary)
      case .watchingResubmitted: phase = "Watching resubmitted jobs"
      case .completed: phase = "Completed"
      case .skipped(let reason):
        phase = "Skipped"
        text.append(reason)
      case .needsHumanAttention(let reason):
        phase = "Needs attention"
        text.append(reason)
      }
      row(3, s.key.scriptDisplayName + " · " + phase, text.joined(separator: "\n"))
      let prefix = "debug/\(s.id)/"
      button(3, "Logs and round history", prefix + "logs") {
        let logs =
          s.attachedTasks.map { "Job \($0.jobID)\n\($0.logTail)" }
          + s.rounds.map {
            "Round \($0.round)\n\($0.summary)\n\($0.verificationNotes)\n\($0.diffExcerpt ?? "")"
          }
        self.message("Debug logs", logs.isEmpty ? "No logs yet." : logs.joined(separator: "\n\n"))
      }
      guard !env.isAutoDebugSessionBusy(s.id) else { continue }
      let live = env.isClusterLive(s.key.clusterID)
      func add(_ title: String, _ key: String, _ run: @escaping Handler) {
        button(3, title, prefix + key) {
          guard self.env.autoDebug.sessions.first(where: { $0.id == s.id })?.phase == s.phase else {
            return
          }
          try await run()
        }
      }
      let cluster = env.model.clusters.first(where: { $0.config.id == s.key.clusterID })?.config
      func performConfirmed(_ action: AppEnvironment.ConfirmedDebugAction) async throws {
        guard let cluster,
          await self.env.performConfirmedDebugAction(action, session: s, cluster: cluster)
        else {
          throw DesktopError("The session or cluster changed. Review the current round before continuing.")
        }
      }
      let script = "Round \(s.currentRound) · \(s.key.canonicalScriptPath)"
      switch s.phase {
      case .awaitingUserChoice, .agentUnavailable:
        for agent in CodingAgentKind.allCases {
          add(
            agent.displayName + (agent == env.settings.defaultCodingAgent ? " (default)" : ""),
            agent.rawValue
          ) {
            self.env.chooseAutoDebugAgent(s.id, agent: agent)
          }
        }
        if case .agentUnavailable(let info) = s.phase, info.agent == .codex, info.isSandboxRestriction,
          !env.settings.allowUnsandboxedCodex
        {
          add("Allow unsandboxed Codex and retry", "unsandboxed") {
            self.confirm(
              "Allow unsandboxed Codex", "Allow Codex to run on the cluster without its sandbox?"
            ) {
              guard let current = self.env.autoDebug.sessions.first(where: { $0.id == s.id }),
                current.phase == s.phase, case .agentUnavailable(let restriction) = current.phase,
                restriction.agent == .codex, restriction.isSandboxRestriction,
                !self.env.isAutoDebugSessionBusy(s.id), !self.env.settings.allowUnsandboxedCodex
              else { throw DesktopError("This sandbox restriction has changed. Review the current debug session.") }
              self.env.enableUnsandboxedCodexAndRetry(s.id)
            }
          }
        }
        add("Skip", "skip") { self.env.skipAutoDebug(s.id) }
      case .waitingForClusterLogin:
        add("Log in", "login") { self.env.login([s.key.clusterID]) }
        add("Skip", "skip") { self.env.skipAutoDebug(s.id) }
      case .preflightChecking, .debugging:
        if live { add("Cancel debug", "cancel") { self.env.cancelAutoDebug(s.id) } }
      case .awaitingBatchApproval:
        if live {
          add("Approve resubmission", "approve") {
            self.confirm("Approve resubmission", "\(script)\nSubmit the repaired batch jobs?") {
              try await performConfirmed(.approveBatch)
            }
          }
        }
      case .needsHumanAttention, .completed, .skipped:
        add("Dismiss", "dismiss") { self.env.dismissAutoDebug(s.id) }
      case .watchingResubmitted: break
      }
      let backup: (round: Int, path: String)?
      switch s.phase {
      case .awaitingBatchApproval(_, let round, let dir, _):
        backup = (round, dir)
      case .watchingResubmitted, .needsHumanAttention, .completed:
        let saved = s.rounds.last(where: { $0.remoteRoundDir?.isEmpty == false })
        backup = saved.flatMap { summary in summary.remoteRoundDir.map { (summary.round, $0) } }
      default: backup = nil
      }
      if let backup, !backup.path.isEmpty, live {
        add("Revert fix", "revert") {
          self.confirm(
            "Revert fix",
            "Round \(backup.round) · \(s.key.canonicalScriptPath)\nRestore the saved script from \(backup.path)?"
          ) {
            try await performConfirmed(.revert)
          }
        }
      }
      let resend: Bool
      if case .failed = s.emailState {
        resend = true
      } else {
        switch s.phase {
        case .watchingResubmitted, .completed, .needsHumanAttention:
          resend = !s.rounds.isEmpty || s.emailState != .pending
        default: resend = false
        }
      }
      if env.settings.emailNotificationsEnabled, !env.settings.notificationEmail.isEmpty, resend {
        add("Resend summary", "email") { self.env.resendAutoDebugEmail(s.id) }
      }
    }
  }
}
