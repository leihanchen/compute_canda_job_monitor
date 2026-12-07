import Foundation

struct LinuxAutostart {
    static let appID = "org.slurmmonitor.SlurmMonitor"
    static let executable = "/usr/bin/SlurmMonitorLinux"

    let desktopFile: URL

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = AppPaths.userHome
    ) {
        let configDirectory = environment["XDG_CONFIG_HOME"].flatMap { path in
            path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
        } ?? home.appendingPathComponent(".config", isDirectory: true)
        desktopFile = configDirectory.appendingPathComponent("autostart", isDirectory: true)
            .appendingPathComponent("\(Self.appID).desktop")
    }

    var isEnabled: Bool {
        guard (try? hasRegularDesktopFile()) == true,
              let contents = try? String(contentsOf: desktopFile, encoding: .utf8) else { return false }
        return !contents.split(whereSeparator: \.isNewline)
            .contains { $0.trimmingCharacters(in: .whitespaces) == "Hidden=true" }
    }

    func setEnabled(_ enabled: Bool) throws {
        let exists = try hasRegularDesktopFile()
        if enabled {
            let entry = """
                [Desktop Entry]
                Type=Application
                Name=Slurm Monitor
                Exec=\(Self.executable) --background
                TryExec=\(Self.executable)
                Icon=\(Self.appID)
                Terminal=false

                """
            try FileManager.default.createDirectory(
                at: desktopFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try entry.write(to: desktopFile, atomically: true, encoding: .utf8)
        } else if exists {
            try FileManager.default.removeItem(at: desktopFile)
        }
    }

    private func hasRegularDesktopFile() throws -> Bool {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: desktopFile.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw CocoaError(.fileWriteInvalidFileName, userInfo: [NSURLErrorKey: desktopFile])
            }
            return true
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return false
        }
    }
}
