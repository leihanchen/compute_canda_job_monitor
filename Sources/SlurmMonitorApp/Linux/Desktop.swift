import CGTKDesktop
import Foundation
import OpenCombine
import SlurmMonitorCore

/// Smoke runs cannot launch any cluster, transfer or scheduler command.
private struct SmokeRunner: CommandRunner {
  func run(_ executable: String, _ args: [String], stdin: String?, timeout: TimeInterval) async
    -> CommandResult
  {
    let cluster = args.contains("smon-tamia") ? "tamia" : args.contains("smon-narval") ? "narval" : nil
    if let cluster {
      if args.contains("check") {
        return CommandResult(exitCode: 0, stdout: "", stderr: "", timedOut: false)
      }
      if stdin == SlurmQuery.remoteScript {
        let jobs = cluster == "tamia"
          ? "815_[1]|Queued training|PENDING|gpu|test|0:00|1:00:00|2|8|32G|gpu:2|(Priority)|2020-01-01T00:00:00|N/A|/fixture/work"
          : "901|Running training|RUNNING|gpu|test|0:30:00|1:00:00|1|4|16G|gpu:1|node1|2020-01-01T00:00:00|2020-01-01T01:00:00|/fixture/work"
        let output = "@@ACTIVE\n\(jobs)\n@@START\n@@COMMENT\n@@ENDED\n@@DONE\n"
        return CommandResult(exitCode: 0, stdout: output, stderr: "", timedOut: false)
      }
    }
    return CommandResult(exitCode: 1, stdout: "", stderr: "Isolated GTK fixture", timedOut: false)
  }
}

private final class GTKWork {
  let run: () -> Void
  init(_ run: @escaping () -> Void) { self.run = run }
}

func onGTK(_ run: @escaping () -> Void) {
  let pointer = Unmanaged.passRetained(GTKWork(run)).toOpaque()
  sm_idle(
    { context in
      Unmanaged<GTKWork>.fromOpaque(context!).takeRetainedValue().run()
    }, pointer)
}

struct DesktopRow: Equatable {
  struct Button: Equatable {
    var title: String
    var key: String
  }
  var title: String
  var detail: String
  var buttons: [Button] = []
}

struct Field {
  var label: String
  var value: String
  var choices: [String]
  var secret: Bool
  init(_ label: String, _ value: String = "", secret: Bool = false, choices: [String] = []) {
    self.label = label
    self.value = value
    self.secret = secret
    self.choices = choices
  }
}

@MainActor
final class Desktop {
  typealias Handler = @MainActor () async throws -> Void
  typealias FormHandler = @MainActor ([String]) async throws -> Void
  static var instance: Desktop?
  let env: AppEnvironment
  let fixture: URL?
  var smokeSkipped = false
  var feedback = ""
  var pages = Array(repeating: [DesktopRow](), count: 5)
  var handlers: [String: Handler] = [:]
  var formHandler: (id: String, action: FormHandler)?
  var selectedIdentity: URL?
  var loginKey: String?
  var answeredLoginKey: String?
  private var deferredForms: [() -> Void] = []
  private var presentedAlertID: UUID?
  private var previous = [[DesktopRow]]()
  private var previousJobGroups: [DesktopJobGroup] = []
  private var subscriptions = Set<AnyCancellable>()
  private var loginSubscription: AnyCancellable?
  private weak var observedLogin: LoginSessionController?
  private var scheduled = false
  private var stopped = false

  init(smoke: Bool) throws {
    let notify: @Sendable (AutoDebugNotification) -> Void = { n in
      onGTK { sm_notify(n.title, n.body, n.sessionID?.uuidString ?? "", n.promptsToDebug ? 1 : 0) }
    }
    if smoke {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "slurm-gtk-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      fixture = url
      let paths = AppPaths(root: url, userSSHConfig: url.appendingPathComponent("ssh/config"))
      let script = url.appendingPathComponent("fake-login")
      try "#!/bin/sh\nstty -echo\nprintf 'Password: '\nread answer\nprintf '\nPassword: '\nread answer\n".write(
        to: script, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
      env = AppEnvironment(
        paths: paths, runner: SmokeRunner(),
        userDefaults: UserDefaults(suiteName: UUID().uuidString)!,
        loginExecutable: script.path, autoDebugNotifier: notify, autoStart: false)

    } else {
      fixture = nil
      env = AppEnvironment(autoDebugNotifier: notify, autoStart: false)
    }
    env.onActivateApp = { onGTK { sm_open() } }
    for publisher in [
      env.objectWillChange, env.model.objectWillChange,
      env.autoDebug.objectWillChange, env.resubmit.objectWillChange,
    ] {
      publisher.sink { [weak self] _ in Task { @MainActor in self?.schedule() } }.store(
        in: &subscriptions)
    }
  }

  static func receive(_ key: String, _ values: [String]) async {
    if key == "ready" {
      do {
        let desktop = try Desktop(smoke: CommandLine.arguments.contains("--smoke-test"))
        instance = desktop
        if desktop.fixture == nil { desktop.env.bootstrap() }
        desktop.render()
        if let fixture = desktop.fixture {
          try await desktop.exerciseJobsSmoke()
          let identity = fixture.appendingPathComponent("fixture-key")
          try Data().write(to: identity)
          desktop.selectedIdentity = identity
          let saved = ClusterConfig(name: "Save only", host: "save.invalid", username: "fixture", requiresKey: true)
          try await desktop.add([saved], login: false)
          guard desktop.env.activeLoginState == nil, desktop.env.loginQueue.isEmpty,
            desktop.configs.first(where: { $0.id == saved.id })?.identityFile == identity.path
          else { throw DesktopError("Save-only fixture started login or lost its identity.") }
          let custom = ClusterConfig(name: "Smoke fixture", host: "fixture.invalid", username: "fixture",
                                     identityFile: fixture.appendingPathComponent("override").path, requiresKey: true)
          try await desktop.add([custom], login: true)
          guard desktop.env.loginQueue == [custom.id],
            desktop.configs.first(where: { $0.id == custom.id })?.identityFile == custom.identityFile
          else { throw DesktopError("Opt-in login or explicit identity fixture failed.") }
        }
      } catch {
        print(error)
        onGTK { sm_quit() }
      }
      return
    }
    guard let self = instance, !self.stopped else { return }
    do {
      if key == "smoke-refresh", self.fixture != nil {
        self.message("Synthetic async result", "This result arrived while SSH was waiting.")
        self.feedback = "Synthetic state delivered"
        self.render()
        onGTK { _ = sm_smoke_prompt(1) }
      } else if key.hasPrefix("notify/") {
        let parts = key.split(separator: "/")
        guard parts.count == 3, let id = UUID(uuidString: String(parts[2])) else { return }
        if parts[1] == "skip" {
          self.env.handleNotificationAction(.skip(id))
        } else if let agent = CodingAgentKind(rawValue: String(parts[1])) {
          self.env.handleNotificationAction(.chooseAgent(id, agent))
        }
      } else if self.formHandler?.id == key, let form = self.formHandler {
        self.formHandler = nil
        if key.hasPrefix("login/") { self.answeredLoginKey = self.loginKey }
        try await form.action(values)
      } else if key.hasPrefix("skip-login/"),
        self.formHandler?.id == String(key.dropFirst("skip-login/".count)),
        case .session(let login) = self.env.activeLoginState
      {
        self.formHandler = nil
        self.answeredLoginKey = self.loginKey
        self.smokeSkipped = self.fixture != nil
        login.skip()
      } else if key.hasPrefix("closed/"), self.formHandler?.id == String(key.dropFirst(7)) {
        let closingLogin = self.formHandler?.id.hasPrefix("login/") == true
        self.formHandler = nil
        if closingLogin { self.env.cancelLogin() }
      } else {
        try await self.handlers[key]?()
      }
    } catch {
      self.feedback = error.localizedDescription
      self.message("Action failed", self.feedback)
    }
    self.schedule()
  }

  private func exerciseJobsSmoke() async throws {
    let tamia = ClusterConfig(name: "tamia", host: "tamia.invalid", username: "fixture")
    let narval = ClusterConfig(name: "narval", host: "narval.invalid", username: "fixture")
    try env.model.setClusters([tamia, narval])
    await env.model.refreshAll(.manual)
    render()
    let key = SlurmDisplayFormatter.jobKey(clusterID: tamia.id, jobID: "815_[1]")
    let runningKey = SlurmDisplayFormatter.jobKey(clusterID: narval.id, jobID: "901")
    onGTK { sm_smoke_jobs(key, runningKey, 0) }
    // Rebuild the page with the same job identity and different controls, then restore live.
    env.model.setLoggingIn(tamia.id, true)
    render()
    env.model.setLoggingIn(tamia.id, false)
    render()
    onGTK { sm_smoke_jobs(key, runningKey, 1) }
  }

  func observe(_ session: LoginSessionController?) {
    guard observedLogin !== session else { return }
    observedLogin = session
    loginSubscription = session?.objectWillChange.sink { [weak self] _ in
      Task { @MainActor in self?.schedule() }
    }
  }

  func stop() async {
    stopped = true
    deferredForms.removeAll()
    subscriptions.removeAll()
    loginSubscription = nil
    await env.shutdown()
    if let fixture { try? FileManager.default.removeItem(at: fixture) }
  }

  private func schedule() {
    guard !scheduled, !stopped else { return }
    scheduled = true
    Task { @MainActor in
      await Task.yield()
      self.scheduled = false
      if !self.stopped { self.render() }
    }
  }

  func row(_ page: Int, _ title: String, _ detail: String = "") {
    pages[page].append(DesktopRow(title: title, detail: detail))
  }
  func button(_ page: Int, _ title: String, _ key: String, _ run: @escaping Handler) {
    pages[page][pages[page].count - 1].buttons.append(.init(title: title, key: key))
    handlers[key] = run
  }

  func form(
    _ title: String, _ detail: String = "", _ fields: [Field] = [], submit: String = "Save",
    login: Bool = false, _ run: @escaping FormHandler
  ) {
    if !login && (formHandler != nil || env.activeLoginState != nil) {
      deferredForms.append { [weak self] in
        self?.form(title, detail, fields, submit: submit, run)
      }
      return
    }
    let id = (login ? "login/" : "form/") + UUID().uuidString
    formHandler = (id, run)
    onGTK {
      sm_form(title, detail, id, submit)
      for f in fields {
        sm_field(f.label, f.value, f.secret ? 1 : 0, f.choices.joined(separator: "\n"))
      }
      sm_present_form()
    }
  }
  func message(_ title: String, _ detail: String) {
    form(title, detail, submit: "") { _ in }
  }
  func confirm(_ title: String, _ detail: String, _ run: @escaping Handler) {
    form(title, detail, submit: title) { _ in try await run() }
  }

  func render() {
    pages = Array(repeating: [], count: 5)
    handlers.removeAll()
    let d = env.model.dashboard
    let counts = "\(d.runningCount) running · \(d.pendingCount) pending"
    let last =
      env.model.clusters.compactMap { $0.snapshot?.fetchedAt }.max()?.formatted()
      ?? "No snapshots yet"
    row(
      0, counts,
      "\(d.liveCount) of \(d.enabledCount) enabled clusters live · \(d.gpusInUse) GPUs\nLast update: \(last)"
        + (d.hasStale ? "\nIncludes cached data" : ""))
    if !env.isRefreshing {
      button(0, "Refresh all", "refresh") { await self.env.refreshAll(.manual) }
    }
    if !feedback.isEmpty { row(0, "Activity", feedback) }
    button(0, "Quit Slurm Monitor", "quit") { onGTK { sm_quit() } }
    clusters()
    let jobGroups = jobs()
    debug()
    settings()
    login()
    if formHandler == nil, env.activeLoginState == nil {
      if !deferredForms.isEmpty { deferredForms.removeFirst()() }
      else if let alert = env.autoDebug.pendingAgentUnavailableAlert, presentedAlertID != alert.id {
        presentedAlertID = alert.id
        onGTK { sm_show_debug() }
      }
    }
    for (index, rows) in pages.enumerated()
    where previous.indices.contains(index) == false || previous[index] != rows
      || (index == 2 && previousJobGroups != jobGroups) {
      onGTK {
        let p = Int32(index)
        if index == 2 {
          sm_jobs_begin()
          for group in jobGroups { group.render() }
        } else {
          sm_reset(p)
        }
        for row in rows {
          sm_row(p, row.title, row.detail)
          for b in row.buttons { sm_button(p, b.title, b.key) }
        }
      }
    }
    if smokeSkipped && env.activeLoginState == nil {
      smokeSkipped = false
      onGTK { sm_smoke_complete() }
    }
    previous = pages
    previousJobGroups = jobGroups
    onGTK { sm_status(counts + (d.hasStale ? " · cached" : ""), d.hasStale ? 1 : 0) }
  }
}
