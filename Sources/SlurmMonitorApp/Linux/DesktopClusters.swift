import CGTKDesktop
import Foundation
import SlurmMonitorCore

extension Desktop {
  var configs: [ClusterConfig] { env.model.clusters.map(\.config) }

  func clusters() {
    row(
      1, "Cluster configuration",
      "Add an Alliance cluster, import an SSH host, or enter a custom host.")
    button(1, "Custom host", "add") { self.edit(nil) }
    button(1, "Alliance presets", "presets") {
      let presets = AlliancePresets.all.filter { p in !self.configs.contains { $0.host == p.host } }
      self.selectHosts("Alliance presets", presets.map(\.name)) { names, user in
        AlliancePresets.clusters(username: user, selected: names)
      }
    }
    button(1, "Import SSH hosts", "import") {
      let text = try String(contentsOf: self.env.paths.userSSHConfig, encoding: .utf8)
      let hosts = SSHConfigImporter.parseHosts(text).filter { host in
        !self.configs.contains { $0.sshAlias == host.alias }
      }
      self.selectHosts("Import SSH hosts", hosts.map(\.alias)) { names, user in
        hosts.filter { names.contains($0.alias) }.map {
          SSHConfigImporter.cluster(from: $0, defaultUser: user)
        }
      }
    }
    button(1, "Manage SSH keys", "keys") {
      let dir = self.env.paths.sshDirectory
      let keys = KeyManager.existingKeys(sshDir: dir)
      let loaded = await KeyManager.agentHasKeys(runner: self.env.runner)
      let standard = dir.appendingPathComponent("id_ed25519")
      let occupied = [standard.path, standard.path + ".pub"].contains(where: FileManager.default.fileExists(atPath:))
      self.form(
        "SSH keys",
        "Files: " + keys.map(\.path).joined(separator: ", ")
          + "\nSSH agent has identities: \(loaded). Generate a new Ed25519 key at the path below, then register its public key with your cluster.",
        [
          Field("New key path", occupied ? dir.appendingPathComponent("id_ed25519_slurm_monitor").path : standard.path),
          Field("New passphrase", secret: true),
        ], submit: "Generate key"
      ) { input in
        let path = URL(fileURLWithPath: input[0])
        guard
          ![path.path, path.path + ".pub"].contains(where: FileManager.default.fileExists(atPath:))
        else {
          throw DesktopError("A key already exists at this path.")
        }
        let publicKey = try await KeyManager.generate(
          at: path, passphrase: input[1], runner: self.env.runner)
        self.selectedIdentity = path
        self.confirm("Copy public key", publicKey) { onGTK { sm_copy(publicKey) } }
      }
    }
    let keys = KeyManager.existingKeys(sshDir: env.paths.sshDirectory)
    if !keys.isEmpty {
      button(1, "Select SSH identity", "selectIdentity") {
        let selected = self.selectedIdentity?.path ?? keys[0].path
        let choices = Array(Set(keys.map(\.path) + [selected])).sorted()
        self.form("Select SSH identity", "Use this key for new clusters that require an identity.",
          [Field("Identity file", selected, choices: choices)]
        ) { input in
          self.selectedIdentity = URL(fileURLWithPath: input[0])
        }
      }
    }
    for view in env.model.clusters {
      let c = view.config
      let id = c.id.uuidString
      let status = env.effectiveStatus(for: view)
      let summary = status == .needsLogin && c.enabled
        ? ClusterError.needsLogin.localizedDescription
        : view.statusSummary(effectiveStatus: status, now: Date())
      let hint = status == .needsLogin ? nil : env.effectiveError(for: view)?.hint
      let detail = ["\(c.username)@\(c.host) · \(summary)", hint].compactMap { $0 }.joined(separator: "\n")
      row(1, c.name, detail)
      button(1, "Edit", "edit/" + id) { self.edit(c) }
      button(1, c.enabled ? "Disable" : "Enable", "toggle/" + id) {
        var list = self.configs
        guard let index = list.firstIndex(where: { $0.id == c.id }) else { return }
        list[index].enabled.toggle()
        try await self.env.saveClusters(list)
      }
      if c.enabled {
        button(1, "Log in", "login/" + id) { self.env.login([c.id]) }
        button(1, "Refresh", "refresh/" + id) { await self.env.model.refresh(c.id, .manual) }
      }
      button(1, "Copy SSH configuration", "snippet/" + id) {
        let path = await self.env.resolvedControlPathInfo(for: c).controlPath
        let snippet = self.env.sshReuseSnippet(for: c, controlPath: path)
        onGTK { sm_copy(snippet) }
      }
      button(1, "Remove", "remove/" + id) {
        self.confirm("Remove cluster", "Remove \(c.name) from Slurm Monitor?") {
          try await self.env.saveClusters(self.configs.filter { $0.id != c.id })
        }
      }
    }
  }

  func selectHosts(
    _ title: String, _ names: [String], create: @escaping (Set<String>, String) -> [ClusterConfig]
  ) {
    guard !names.isEmpty else {
      message(title, "No additional hosts available.")
      return
    }
    form(
      title, "Select one or more hosts to add.",
      [Field("SSH username")] + names.map { Field($0, "no", choices: ["yes", "no"]) }
        + [Field("Add and log in", "no", choices: ["no", "yes"])],
      submit: "Add"
    ) { input in
      let selected = Set(
        zip(names, input.dropFirst()).compactMap { name, value in value == "yes" ? name : nil })
      guard !selected.isEmpty else { throw DesktopError("Select one or more listed hosts.") }
      let added = create(selected, input[0].trimmingCharacters(in: .whitespaces))
      try await self.add(added, login: try Self.yes(input[names.count + 1]))
    }
  }
  func edit(_ existing: ClusterConfig?) {
    form(
      existing == nil ? "Add cluster" : "Edit cluster", "",
      [
        Field("Name", existing?.name ?? ""), Field("Host", existing?.host ?? ""),
        Field("SSH username", existing?.username ?? ""),
        Field("SSH alias (optional)", existing?.sshAlias ?? ""),
        Field("Identity file (optional)", existing?.identityFile ?? ""),
        Field(
          "Requires a key", existing?.requiresKey == true ? "yes" : "no", choices: ["yes", "no"]),
      ] + (existing == nil ? [Field("Add and log in", "no", choices: ["no", "yes"])] : [])
    ) { input in
      let v = input.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      guard v.prefix(3).allSatisfy({ !$0.isEmpty }) else {
        throw DesktopError("Enter a name, host and SSH username.")
      }
      var c = existing ?? ClusterConfig(name: v[0], host: v[1], username: v[2])
      c.name = v[0]
      c.host = v[1]
      c.username = v[2]
      c.sshAlias = v[3].isEmpty ? nil : v[3]
      c.identityFile = v[4].isEmpty ? nil : v[4]
      c.requiresKey = try Self.yes(v[5])
      try Self.validate(c)
      guard !self.configs.contains(where: { $0.id != c.id && $0.generatedAlias == c.generatedAlias }) else {
        throw DesktopError("A cluster with this name already exists.")
      }
      if existing != nil {
        try await self.env.saveClusters(
          self.configs.map { $0.id == c.id ? c : $0 }, refreshTargetID: c.id)
      } else {
        try await self.add([c], login: try Self.yes(v[6]))
      }
    }
  }
  static func validate(_ c: ClusterConfig) throws {
    // Each connection value occupies one OpenSSH configuration directive.
    let words = [c.host, c.username, c.sshAlias].compactMap { $0 }
    guard
      words.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.contains(where: \.isWhitespace) }
      ),
      [c.name, c.identityFile ?? ""].allSatisfy({ !$0.contains(where: \.isNewline) })
    else {
      throw DesktopError("Enter a valid host, SSH username and alias.")
    }
  }
  func add(_ proposed: [ClusterConfig], login: Bool) async throws {
    let identity = selectedIdentity ?? KeyManager.existingKeys(sshDir: env.paths.sshDirectory).first
    let added = proposed.map { config in
      var c = config
      if c.requiresKey && c.identityFile == nil { c.identityFile = identity?.path }
      return c
    }
    try added.forEach(Self.validate)
    let existing = Set(configs.map(\.generatedAlias))
    guard existing.isDisjoint(with: added.map(\.generatedAlias)),
      Set(added.map(\.generatedAlias)).count == added.count
    else {
      throw DesktopError("A cluster with this name already exists.")
    }
    try await env.completeAddClusters(configs + added, loginIDs: login ? added.map(\.id) : [], isSheet: true)
    env.handleSheetDismissed()
  }

  func login() {
    let old = loginKey
    guard let active = env.activeLoginState else {
      loginKey = nil
      answeredLoginKey = nil
      observe(nil)
      if old != nil, formHandler?.id.hasPrefix("login/") == true {
        formHandler = nil
        onGTK { sm_close_form() }
      }
      return
    }
    switch active {
    case .preparing(let cluster, let position, let total, let status):
      observe(nil)
      row(1, "Logging in to \(cluster.name) (\(position)/\(total))", status)
      button(1, "Stop login", "login-stop") { self.env.cancelLogin() }
    case .session(let session):
      observe(session)
      let prefix = session.attemptID.uuidString
      row(
        1, "Login · \(session.cluster.name) (\(session.position)/\(session.total))",
        session.transcript)
      button(1, "Skip cluster", "skip/" + prefix) { session.skip() }
      button(1, "Stop login", "stop/" + prefix) { self.env.cancelLogin() }
      let generation = session.promptGeneration
      let key = prefix + "/\(generation)/" + String(describing: session.phase)
      if case .prompt = session.phase, let open = formHandler, !open.id.hasPrefix("login/") {
        row(1, "SSH is waiting for a response", "Close the open editor to continue login.")
        return
      }
      if key != old {
        loginKey = key
        answeredLoginKey = nil
        if formHandler?.id.hasPrefix("login/") == true {
          formHandler = nil
          onGTK { sm_close_form() }
        }
      }
      switch session.phase {
      case .prompt(let prompt):
        let title: String
        let fields: [Field]
        let submit: String
        switch prompt {
        case .hostKey(let fingerprint):
          title = "Trust host key \(fingerprint)?"
          fields = []
          submit = "Trust host key"
        case .password, .passphrase:
          title = prompt == .password ? "SSH password" : "SSH key passphrase"
          fields = [Field(title, secret: true)]
          submit = "Continue"
        case .mfa(let choices):
          title = "MFA · " + choices.map { "\($0.number). \($0.label)" }.joined(separator: ", ")
          fields = [Field("Choice or passcode", secret: true)]
          submit = "Continue"
        case .denied: return
        }
        guard formHandler == nil, answeredLoginKey != key else { return }
        form(
          title, "\(session.cluster.name)\n\(session.transcript)", fields, submit: submit,
          login: true
        ) { values in
          guard case .session(let current) = self.env.activeLoginState, current === session,
            current.promptGeneration == generation, current.phase == .prompt(prompt)
          else { return }
          switch prompt {
          case .hostKey: session.answerHostKeyTrust()
          case .password, .passphrase: session.answerSecret(values[0])
          case .mfa: session.answerMFA(values[0])
          case .denied: break
          }
        }
        if fixture != nil { onGTK { _ = sm_smoke_prompt(0) } }
      case .failed(let error, let detail):
        row(1, "Login failed", detail ?? error.localizedDescription)
        button(1, "Retry login", "retry/" + prefix) { self.env.login([session.cluster.id]) }
      case .connecting: row(1, "Connecting to \(session.cluster.name)")
      case .waiting(let text): row(1, "Waiting for approval", text)
      case .succeeded: row(1, "Logged in to \(session.cluster.name)")
      }
    }
  }
}
struct DesktopError: LocalizedError {
  let errorDescription: String?
  init(_ text: String) { errorDescription = text }
}
