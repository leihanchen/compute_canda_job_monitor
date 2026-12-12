import CGTKDesktop
import Foundation
import SlurmMonitorCore

struct DesktopJobGroup: Equatable {
  struct Job: Equatable {
    struct Action: Equatable {
      var title: String
      var key: String? = nil
    }

    enum MoveMenu: Equatable {
      case waiting(String)
      case destinations([Action])
    }

    var key: String
    var name: String
    var summary: String
    var state: JobState
    var progress: Double?
    var details: String
    var actions: [Action] = []
    var menu: MoveMenu?

    private var tone: String {
      switch state {
      case .running, .completed: return "success"
      case .completing: return "accent"
      case .pending, .timeout: return "warning"
      case .failed, .outOfMemory: return "error"
      case .cancelled, .other: return "dim-label"
      }
    }

    func render(in group: UnsafeMutableRawPointer) {
      let row = sm_jobs_row(group, key, name, summary, state.shortBadgeLabel, tone, progress ?? -1, details)
      for action in actions {
        if let key = action.key {
          sm_jobs_action(row, action.title, key)
        } else {
          sm_jobs_action(row, action.title, nil)
        }
      }
      switch menu {
      case .waiting(let hint):
        _ = sm_jobs_move_menu(row, hint)
      case .destinations(let choices):
        let popover = sm_jobs_move_menu(row, "")
        for choice in choices {
          if let key = choice.key {
            sm_jobs_destination(popover, choice.title, key)
          } else {
            sm_jobs_destination(popover, choice.title, nil)
          }
        }
      case nil:
        break
      }
    }
  }

  var title: String
  var description: String
  var jobs: [Job]

  func render() {
    guard let group = sm_jobs_group(title, description) else { return }
    for job in jobs { job.render(in: group) }
  }
}

extension Desktop {
  func jobs(now: Date = Date()) -> [DesktopJobGroup] {
    let clusters = env.model.clusters
    var pendingMoveIDs = Set<UUID>()
    let groups = SlurmDisplayFormatter.activeJobGroups(clusters).map { group in
      let view = group.cluster
      let jobs = group.jobs.map { job in
        jobRow(job, on: view, now: now, pendingMoveIDs: &pendingMoveIDs)
      }
      return DesktopJobGroup(
        title: view.config.name, description: group.headerSummary(now: now), jobs: jobs)
    }
    if groups.isEmpty {
      row(2, "No running or pending jobs", SlurmDisplayFormatter.emptyJobsHint(clusters))
    }
    endedJobs(clusters)
    moveHistory(pendingMoveIDs: pendingMoveIDs)
    return groups
  }

  private func jobRow(
    _ job: ActiveJob, on view: ClusterView, now: Date, pendingMoveIDs: inout Set<UUID>
  ) -> DesktopJobGroup.Job {
    let cluster = view.config
    let key = SlurmDisplayFormatter.jobKey(clusterID: cluster.id, jobID: job.id)
    let pending = job.state == .pending
    let timing = SlurmDisplayFormatter.runningTiming(for: job)
    let timeSummary = pending
      ? "\(SlurmDisplayFormatter.pendingReason(for: job)) · \(SlurmDisplayFormatter.estimatedStartText(job.estimatedStart, now: now))"
      : timing?.summary ?? SlurmDisplayFormatter.timeText(elapsed: job.elapsed, limit: job.timeLimit)
    let details = [
      "Partition  \(job.partition.isEmpty ? "—" : job.partition)",
      "Account  \(job.account.isEmpty ? "—" : job.account)",
      "Nodes  \(SlurmDisplayFormatter.nodesText(for: job))",
      "Submitted  \(SlurmDisplayFormatter.timestamp(job.submitTime))",
      timing.map { "Start time  \($0.startTime)" },
      "Work dir  \(job.workDir ?? "—")",
    ].compactMap { $0 }.joined(separator: "\n")
    var summary = [
      job.id,
      [timeSummary, SlurmDisplayFormatter.resources(for: job)].compactMap { $0 }.joined(separator: " · "),
    ]
    var result = DesktopJobGroup.Job(
      key: key, name: job.name, summary: "", state: job.state,
      progress: pending ? nil : SlurmDisplayFormatter.progressRatio(elapsed: job.elapsed, limit: job.timeLimit),
      details: details)
    if let link = env.resubmit.move(forClusterID: cluster.id, jobID: job.id) {
      let move = link.move
      summary.append(move.badgeText(side: link.side))
      if pending { pendingMoveIDs.insert(move.id) }
      if ResubmitEligibility.canCancelMove(step: move.step, jobState: job.state) {
        result.actions.append(jobAction("Cancel move", key: "cancelMove/\(key)") {
          self.confirmCancelMove(move.id)
        })
      } else if move.step == .failed {
        if env.canDismissFailedResubmitMove(move.id) {
          result.actions.append(jobAction("Dismiss", key: "dismissMove/\(key)") {
            self.env.dismissFailedResubmitMove(move.id)
          })
        } else {
          summary.append("Can't dismiss: the copy is still queued")
        }
      }
      if let warning = move.warning { summary.append(warning) }
    }
    if !job.state.isTerminal {
      if env.canCancelJob(job, on: view) {
        result.actions.append(cancelAction(job, on: cluster, key: key))
      } else {
        result.actions.append(.init(title: "Cancel job"))
        if let hint = env.cancelJobHint(on: view) { summary.append("Cancel job \(hint)") }
      }
    }
    if env.canOfferManualMove(job, on: view) {
      if let hint = env.manualMoveWaitHint(job, on: view) {
        result.menu = .waiting(hint)
        summary.append(hint)
      } else {
        let choices = env.manualMoveDestinations(from: cluster).map {
          moveDestination($0, job: job, source: cluster, key: key)
        }
        result.menu = .destinations(choices.isEmpty ? [.init(title: "No other clusters")] : choices)
      }
    }
    result.summary = summary.joined(separator: "\n")
    return result
  }

  private func jobAction(
    _ title: String, key: String, _ run: @escaping Handler
  ) -> DesktopJobGroup.Job.Action {
    handlers[key] = run
    return .init(title: title, key: key)
  }

  private func cancelAction(
    _ job: ActiveJob, on cluster: ClusterConfig, key: String
  ) -> DesktopJobGroup.Job.Action {
    jobAction("Cancel job", key: "cancel/\(key)") {
      self.confirm("Cancel job", "Cancel job \(job.id) on \(cluster.name)?") {
        guard let current = self.env.model.clusters.first(where: {
          $0.config.id == cluster.id && $0.config.enabled && $0.status == .live
        }),
          let active = current.snapshot?.active.first(where: { $0.id == job.id }),
          self.env.canCancelJob(active, on: current)
        else {
          throw DesktopError("This job is no longer active on a live cluster. Refresh and select it again.")
        }
        if let error = await self.env.cancelJob(active, on: current.config) { throw DesktopError(error) }
        self.feedback = "Cancelled \(active.id) on \(current.config.name)"
      }
    }
  }

  private func moveDestination(
    _ destination: MoveDestination, job: ActiveJob, source: ClusterConfig, key: String
  ) -> DesktopJobGroup.Job.Action {
    guard destination.unavailableReason == nil else {
      return .init(title: destination.displayLabel)
    }
    let cluster = destination.cluster
    return jobAction(destination.displayLabel, key: "move/\(key)/\(cluster.id.uuidString)") {
      self.confirm(
        "Move and submit",
        "Copy job \(job.id)'s repository to \(cluster.name) with Globus and submit a job there? The original stays queued. Whichever starts first wins and the other is cancelled."
      ) {
        if let error = await self.env.startManualResubmit(job: job, source: source, destination: cluster) {
          throw DesktopError(error)
        }
        self.feedback = "Started move for job \(job.id)"
      }
    }
  }

  private func endedJobs(_ clusters: [ClusterView]) {
    let views = clusters.filter { $0.config.enabled && $0.snapshot?.ended.isEmpty == false }
    guard !views.isEmpty else { return }
    row(2, "Recently ended jobs")
    for view in views {
      let cluster = view.config
      let freshness = view.status == .live ? "live" : "cached"
      for job in view.snapshot?.ended ?? [] {
        let badge = env.resubmit.move(forClusterID: cluster.id, jobID: job.id).map {
          " · " + $0.move.badgeText(side: $0.side)
        } ?? ""
        row(
          2, "\(job.id) · \(job.name)",
          "\(cluster.name) · \(freshness) · \(job.rawState ?? job.state.rawValue)\(badge) · \(duration(job.elapsed)) · Exit \(job.exitCode)"
        )
      }
    }
  }

  private func confirmCancelMove(_ id: UUID) {
    confirm("Cancel move", "Stop this move and clean up any queued copy?") {
      self.env.cancelResubmitMove(id)
    }
  }

  private func moveHistory(pendingMoveIDs: Set<UUID>) {
    guard !env.resubmit.moves.isEmpty else { return }
    row(2, "Resubmission history")
    if env.hasFinishedResubmitMoves {
      button(2, "Clear finished move history", "clearMoves") {
        self.env.clearFinishedResubmitMoves()
      }
    }
    for move in env.resubmit.moves {
      row(
        2, "Move \(move.originalJobID) · \(move.step.displayName)",
        [
          move.sourceClusterName + " → " + (move.destinationClusterName ?? "Selecting destination"),
          move.copyJobID.map { "Copy job " + $0 }, move.lastError, move.warning, move.emailStatus,
        ].compactMap { $0 }.joined(separator: "\n"))
      if ResubmitEligibility.canCancelMove(
        step: move.step, jobState: pendingMoveIDs.contains(move.id) ? .pending : nil
      ) {
        button(2, "Cancel move", "cancelMove/" + move.id.uuidString) {
          self.confirmCancelMove(move.id)
        }
      }
      if env.canDismissFailedResubmitMove(move.id) {
        button(2, "Dismiss failed move", "dismissMove/" + move.id.uuidString) {
          self.env.dismissFailedResubmitMove(move.id)
        }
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
