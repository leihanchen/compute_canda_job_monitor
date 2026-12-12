import CGTKDesktop
import Foundation
import Glibc
import SlurmMonitorCore

@main
enum SlurmMonitorLinux {
  @MainActor
  static func main() async {
    let args = Array(CommandLine.arguments.dropFirst())
    if args == ["--session-smoke-test"] {
      do {
        try await sessionSmoke()
      } catch {
        print("Slurm Monitor session smoke failed: \(error.localizedDescription)")
        exit(EXIT_FAILURE)
      }
      return
    }
    guard args.isEmpty || args == ["--background"] || args == ["--smoke-test"] else {
      print("Usage: SlurmMonitorLinux [--background | --smoke-test | --session-smoke-test]")
      exit(2)
    }
    let smoke = args == ["--smoke-test"]
    var smokeHome: URL?
    if smoke {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("slurm-gtk-home-" + UUID().uuidString)
      do {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      } catch { print(error); exit(EXIT_FAILURE) }
      smokeHome = url
      if getenv("XAUTHORITY") == nil, let originalHome = getenv("HOME") {
        setenv("XAUTHORITY", String(cString: originalHome) + "/.Xauthority", 1)
      }
      for (key, suffix) in [("HOME", ""), ("XDG_CONFIG_HOME", "/config"), ("XDG_CACHE_HOME", "/cache"),
                            ("XDG_DATA_HOME", "/data"), ("XDG_STATE_HOME", "/state")] {
        setenv(key, url.path + suffix, 1)
      }
      setenv("GSETTINGS_BACKEND", "memory", 1)
    }
    let background = args == ["--background"]
    let rc: Int32 = await withCheckedContinuation { done in
      Thread.detachNewThread {
        let status = sm_run(background ? 1 : 0, smoke ? 1 : 0) { action, values, count in
          guard let action else { return }
          let key = String(cString: action)
          let input = (0..<Int(count)).map { String(cString: values![$0]!) }
          Task { @MainActor in await Desktop.receive(key, input) }
        }
        done.resume(returning: status)
      }
    }
    await Desktop.instance?.stop()
    if let smokeHome { try? FileManager.default.removeItem(at: smokeHome) }
    if smoke && rc == 0 {
      print(
        "GTK smoke passed: five pages, realized window, grouped jobs with persistent expansion, running job timing and disabled move destination, asynchronous model update, masked fake SSH prompt and skip"
      )
    }
    exit(rc)
  }

  @MainActor
  static func sessionSmoke() async throws {
    let id = "slurm-session-smoke-" + UUID().uuidString
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }

    let paths = AppPaths(
      root: root,
      userSSHConfig: root.appendingPathComponent("ssh/config"),
      socketTemplate: root.appendingPathComponent("cm-%C").path
    )
    guard let defaults = UserDefaults(suiteName: id) else { throw SessionSmokeError.isolation }
    defer { defaults.removePersistentDomain(forName: id) }
    let environment = AppEnvironment(paths: paths, userDefaults: defaults, autoStart: false)

    var activated = false
    environment.onActivateApp = { activated = true }
    environment.handleNotificationAction(.openApp)
    environment.bootstrap()
    await environment.waitForBootstrap()
    await environment.shutdown()

    guard activated, environment.loginQueue.isEmpty, environment.activeLoginState == nil,
      FileManager.default.fileExists(atPath: environment.paths.sshConfig.path)
    else {
      throw SessionSmokeError.expectations
    }
    print("Slurm Monitor session smoke passed")
  }

  private enum SessionSmokeError: LocalizedError {
    case isolation
    case expectations

    var errorDescription: String? {
      switch self {
      case .isolation: "Could not create isolated preferences."
      case .expectations: "Expected app activation, an empty login queue, and a generated SSH config."
      }
    }
  }
}
