import Foundation

struct MissingFixture: Error, CustomStringConvertible {
    let name: String

    var description: String {
        "Fixture \(name) is missing. Run Task 1 and copy it into Tests/SlurmMonitorCoreTests/Fixtures/."
    }
}

enum ResubmitFixture {
    /// Reads `Tests/SlurmMonitorCoreTests/Fixtures/<name>` next to this source file.
    static func text(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures", isDirectory: true)
            .appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            throw MissingFixture(name: name)
        }
        return text
    }
}
