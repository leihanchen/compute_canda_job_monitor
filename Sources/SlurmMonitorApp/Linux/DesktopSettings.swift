import Foundation
import SlurmMonitorCore

extension Desktop {
  static func yes(_ value: String) throws -> Bool {
    switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "yes", "true", "on": return true
    case "no", "false", "off": return false
    default: throw DesktopError("Enter yes or no.")
    }
  }
  private func number(_ input: String, _ range: ClosedRange<Int>, _ name: String) throws -> Int {
    guard let n = Int(input), range.contains(n) else {
      throw DesktopError("\(name) must be between \(range.lowerBound) and \(range.upperBound).")
    }
    return n
  }
  func settings() {
    let s = env.settings
    func flag(_ b: Bool) -> String { b ? "yes" : "no" }
    row(
      4, "Desktop",
      "Refresh every \(s.refreshIntervalMinutes) minutes · Launch at login: \(flag(env.launchAtLoginEnabled)) · Stay awake on AC: \(flag(s.stayAwakeWhilePluggedIn))"
    )
    button(4, "Edit desktop settings", "desktopPrefs") {
      self.form(
        "Desktop settings", "Closing the window keeps monitoring in the background.",
        [
          Field("Refresh interval in minutes (1–30)", String(s.refreshIntervalMinutes)),
          Field("Launch at login", flag(self.env.launchAtLoginEnabled), choices: ["yes", "no"]),
          Field("Stay awake on AC power", flag(s.stayAwakeWhilePluggedIn), choices: ["yes", "no"]),
        ]
      ) { v in
        let interval = try self.number(v[0], 1...30, "Refresh interval")
        let launch = try Self.yes(v[1])
        let awake = try Self.yes(v[2])
        if launch != self.env.launchAtLoginEnabled { try self.env.setLaunchAtLogin(launch) }
        self.env.settings.refreshIntervalMinutes = interval
        self.env.settings.stayAwakeWhilePluggedIn = awake
      }
    }
    row(
      4, "Automation",
      "Automatic debug: \(flag(s.autoDebugEnabled)) · Automatic resubmission: \(flag(s.autoResubmitEnabled))"
    )
    button(4, "Edit automation", "automation") {
      self.form(
        "Automation",
        "Automatic debugging can edit remote scripts. Automatic resubmission can transfer repositories, submit jobs and cancel the job that remains queued.",
        [
          Field("Automatic debugging", flag(s.autoDebugEnabled), choices: ["yes", "no"]),
          Field(
            "Default agent", s.defaultCodingAgent.rawValue,
            choices: CodingAgentKind.allCases.map(\.rawValue)),
          Field("Start delay in seconds", String(s.autoStartDelaySeconds)),
          Field("Maximum debug rounds (1–3)", String(s.maxAutoDebugRounds)),
          Field("Share session per script", flag(s.shareSessionPerScript), choices: ["yes", "no"]),
          Field("Allow unsandboxed Codex", flag(s.allowUnsandboxedCodex), choices: ["yes", "no"]),
          Field("Automatic resubmission", flag(s.autoResubmitEnabled), choices: ["yes", "no"]),
          Field(
            "Wait before moving (hours)", String(s.autoResubmitWaitInterval.rawValue),
            choices: ResubmitWaitInterval.allCases.map { String($0.rawValue) }),
          Field(
            "Email resubmission failures", flag(s.emailResubmitFailuresEnabled),
            choices: ["yes", "no"]),
        ]
      ) { v in
        var next = self.env.settings
        guard let agent = CodingAgentKind(rawValue: v[1]), let hours = Int(v[7]),
          let wait = ResubmitWaitInterval(rawValue: hours),
          let delay = Int(v[2]), delay >= 0
        else {
          throw DesktopError(
            "Choose a listed agent and wait interval and a nonnegative start delay.")
        }
        next.autoDebugEnabled = try Self.yes(v[0])
        next.defaultCodingAgent = agent
        next.autoStartDelaySeconds = delay
        next.maxAutoDebugRounds = try self.number(v[3], 1...3, "Debug rounds")
        next.shareSessionPerScript = try Self.yes(v[4])
        next.allowUnsandboxedCodex = try Self.yes(v[5])
        next.autoResubmitEnabled = try Self.yes(v[6])
        next.autoResubmitWaitInterval = wait
        next.emailResubmitFailuresEnabled = try Self.yes(v[8])
        self.env.settings = next
      }
    }
    row(4, "Email", env.autoDebug.testEmailStatus ?? s.notificationEmail)
    button(4, "Configure SMTP", "smtp") {
      self.form(
        "SMTP settings", "",
        [
          Field("Email notifications", flag(s.emailNotificationsEnabled), choices: ["yes", "no"]),
          Field("Recipient", s.notificationEmail),
          Field("SMTP host", s.smtpHost), Field("Port", String(s.smtpPort)),
          Field("TLS", s.smtpSecurity.rawValue, choices: SMTPSecurity.allCases.map(\.rawValue)),
          Field("Username", s.smtpUsername), Field("From address", s.smtpFromAddress),
          Field("Password", self.env.loadSMTPPassword(), secret: true),
        ]
      ) { v in
        var next = self.env.settings
        next.emailNotificationsEnabled = try Self.yes(v[0])
        guard let security = SMTPSecurity(rawValue: v[4]) else {
          throw DesktopError("Choose startTLS or sslTLS.")
        }
        next.notificationEmail = v[1]
        next.smtpHost = v[2]
        next.smtpPort = try self.number(v[3], 1...65535, "SMTP port")
        next.smtpSecurity = security
        next.smtpUsername = v[5]
        next.smtpFromAddress = v[6]
        self.env.settings = next
        self.env.saveEmailSettings(password: v[7])
      }
    }
    button(4, "Send test email", "testEmail") { await self.env.sendAutoDebugTestEmail() }
    let status = env.resubmit.globusStatus.map { String(describing: $0) } ?? "Not checked"
    row(
      4, "Globus",
      status
        + "\nSign in with the Globus CLI, then grant collection consent in the browser if prompted."
    )
    button(4, "Check Globus CLI", "globusCheck") { await self.env.refreshGlobusStatus() }
    button(4, "Sign in to Globus", "globusLogin") { await self.env.signInToGlobus() }
    button(4, "Edit Globus collections", "collections") {
      let url = self.env.paths.globusCollections
      let stored =
        FileManager.default.fileExists(atPath: url.path)
        ? try JSONDecoder().decode([String: [String: String]].self, from: Data(contentsOf: url))[
          "collections"] ?? [:] : [:]
      let current = GlobusCollections(stored).byCluster
      let names = Set(current.keys).union(self.configs.map { $0.name.lowercased() }).sorted()
      guard !names.isEmpty else {
        self.message("Globus collections", "Add a cluster first.")
        return
      }
      self.form(
        "Globus collection IDs", "Enter each cluster’s collection UUID.",
        names.map { Field($0, current[$0] ?? "") }
      ) { v in
        var mapping: [String: String] = [:]
        for (name, uuid) in zip(names, v) where !uuid.isEmpty {
          guard UUID(uuidString: uuid) != nil else {
            throw DesktopError("Invalid collection UUID for \(name).")
          }
          mapping[name] = uuid
        }
        try JSONEncoder().encode(["collections": mapping]).write(to: url, options: .atomic)
      }
    }
    button(4, "Edit project group pairings", "pairings") {
      self.form(
        "Project group pairings",
        "Separate allocations with a semicolon. Example: nibi=def-example, tamia=aip-example",
        [Field("Allocations", s.projectGroupPairings.map(\.text).joined(separator: "; "))]
      ) { v in
        self.env.settings.projectGroupPairings = try v[0].split(separator: ";").map {
          guard let pair = ProjectGroupPairing(parsing: String($0)) else {
            throw DesktopError(
              "Enter at least two distinct cluster=group pairs for each allocation.")
          }
          return pair
        }
      }
    }
  }
}
