import Foundation

struct LinuxAutostart {
    static let appID = "org.slurmmonitor.SlurmMonitor"
    static let executable = "/usr/bin/SlurmMonitorLinux"
    private static let ownershipMarker = "X-SlurmMonitor-Managed=true"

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
        guard let lines = try? managedEntry() else { return false }
        return !lines.contains("Hidden=true")
    }

    func setEnabled(_ enabled: Bool) throws {
        let exists = try managedEntry() != nil
        if enabled {
            let entry = """
                [Desktop Entry]
                Type=Application
                Name=Slurm Monitor
                Exec=\(Self.executable) --background
                TryExec=\(Self.executable)
                Icon=\(Self.appID)
                Terminal=false
                \(Self.ownershipMarker)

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

    private func managedEntry() throws -> [String]? {
        let conflict = CocoaError(.fileWriteInvalidFileName, userInfo: [NSURLErrorKey: desktopFile])
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: desktopFile.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw conflict }
            let entry = try String(contentsOf: desktopFile, encoding: .utf8)
            let lines = entry.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard lines.contains(Self.ownershipMarker) else { throw conflict }
            return lines
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        }
    }
}
