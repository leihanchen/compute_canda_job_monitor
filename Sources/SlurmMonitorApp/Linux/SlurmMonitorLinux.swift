import Foundation
import Glibc

@main
enum SlurmMonitorLinux {
    @MainActor
    static func main() async {
        guard CommandLine.arguments.dropFirst().elementsEqual(["--session-smoke-test"]) else {
            print("Usage: SlurmMonitorLinux --session-smoke-test")
            exit(EXIT_FAILURE)
        }

        let environment = AppEnvironment(autoStart: false)
        guard environment.model.clusters.isEmpty else {
            print("The session smoke test requires an empty cluster configuration.")
            exit(EXIT_FAILURE)
        }

        var activated = false
        environment.onActivateApp = { activated = true }
        environment.handleNotificationAction(.openApp)
        environment.bootstrap()
        await environment.waitForBootstrap()
        await environment.shutdown()

        guard activated, environment.loginQueue.isEmpty, environment.activeLoginState == nil,
              FileManager.default.fileExists(atPath: environment.paths.sshConfig.path) else {
            print("Slurm Monitor session smoke failed")
            exit(EXIT_FAILURE)
        }
        print("Slurm Monitor session smoke passed")
    }
}
