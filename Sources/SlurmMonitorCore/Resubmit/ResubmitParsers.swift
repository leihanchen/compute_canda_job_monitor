import Foundation

/// Outcome of `sbatch --test-only` on a candidate cluster.
public enum TestOnlyResult: Equatable, Sendable {
    case start(Date)
    case rejected(String)
}

/// Parses `sbatch --test-only` output (stdout and stderr merged by the remote script).
public enum SbatchTestOnlyParser {
    private static let startPattern = #"to start at (\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})"#

    public static func parse(_ output: String) -> TestOnlyResult {
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { stripANSI(String($0)).trimmingCharacters(in: .whitespaces) }
            .filter { !isDecorative($0) }

        for line in lines {
            guard let range = line.range(of: startPattern, options: .regularExpression) else { continue }
            let matched = String(line[range])
            let stamp = String(matched.dropFirst("to start at ".count))
            if let date = SlurmTime.date(stamp) {
                return .start(date)
            }
        }

        // Slurm prints advisory `NOTE:` lines first (even prefixed with `sbatch: error:`); the reason is the line after.
        // Decorative banners (`sbatch: error:` plus a row of dashes, often in red ANSI) are already dropped.
        let diagnostics = lines.filter { !$0.contains("NOTE:") }
        let failureWords = ["error", "failure", "invalid"]
        if let errorLine = diagnostics.first(where: { line in failureWords.contains { line.lowercased().contains($0) } }) {
            return .rejected(errorLine)
        }
        return .rejected(diagnostics.last ?? lines.last ?? "empty sbatch --test-only output")
    }

    /// Drops CSI colour/style sequences such as the red `\\u{001B}[00;31m` prefix on some cluster banners.
    static func stripANSI(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{001B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
    }

    /// Blank lines, or `sbatch: error:` followed only by dashes/equals (the banner that hid nibi's real reason).
    static func isDecorative(_ line: String) -> Bool {
        if line.isEmpty { return true }
        let payload = line.replacingOccurrences(
            of: #"^sbatch:\s*(error|warning):\s*"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        ).trimmingCharacters(in: .whitespaces)
        if payload.isEmpty { return true }
        return payload.allSatisfy { $0 == "-" || $0 == "=" || $0 == "*" || $0.isWhitespace }
    }
}

/// One filesystem row from `diskusage_report`.
public struct DiskUsageRow: Equatable, Sendable {
    public var mount: String
    public var scope: String
    public var spaceUsedBytes: Double
    public var spaceQuotaBytes: Double
    public var filesUsed: Int
    public var filesQuota: Int

    public var freeBytes: Double { max(0, spaceQuotaBytes - spaceUsedBytes) }
    public var freeFiles: Int { max(0, filesQuota - filesUsed) }
}

/// Parses `diskusage_report` rows of the form `<mount> (<scope>) [->] <used>/ <quota> <files>/ <files-quota>`
/// (for example `/project (project aip-pi)   ->  486GiB/ 500GiB   57K/ 250K`; `->` marks a row near its quota).
public enum DiskUsageReportParser {
    private static let pairPattern = #"(\d+(?:\.\d+)?)\s*([kKMGTP]?i?B?)\s*/\s*(\d+(?:\.\d+)?)\s*([kKMGTP]?i?B?)"#

    public static func parse(_ output: String) -> [DiskUsageRow] {
        output.split(whereSeparator: \.isNewline).compactMap { parseLine(String($0)) }
    }

    /// Picks the row that covers `path`; prefers a row whose scope name is a component of `path`.
    public static func row(for path: String, in rows: [DiskUsageRow]) -> DiskUsageRow? {
        let covering = rows.filter { path == $0.mount || path.hasPrefix($0.mount + "/") }
        guard !covering.isEmpty else { return nil }
        let components = Set(path.split(separator: "/").map(String.init))
        if let named = covering.first(where: { row in
            guard let name = row.scope.split(separator: " ").last else { return false }
            return components.contains(String(name))
        }) {
            return named
        }
        return covering.max { $0.mount.count < $1.mount.count }
    }

    private static func parseLine(_ line: String) -> DiskUsageRow? {
        guard let mount = line.split(whereSeparator: \.isWhitespace).map(String.init).first(where: { $0.hasPrefix("/") }),
              let regex = try? NSRegularExpression(pattern: pairPattern)
        else {
            return nil
        }
        let matches = regex.matches(in: line, range: NSRange(line.startIndex..., in: line))
        guard matches.count >= 2, let spaceMatch = matches.first, let filesMatch = matches.last else {
            return nil
        }

        func field(_ match: NSTextCheckingResult, _ index: Int) -> String {
            Range(match.range(at: index), in: line).map { String(line[$0]) } ?? ""
        }
        guard let spaceUsed = quantity(field(spaceMatch, 1), field(spaceMatch, 2), base: 1_024),
              let spaceQuota = quantity(field(spaceMatch, 3), field(spaceMatch, 4), base: 1_024),
              let filesUsed = quantity(field(filesMatch, 1), field(filesMatch, 2), base: 1_000),
              let filesQuota = quantity(field(filesMatch, 3), field(filesMatch, 4), base: 1_000)
        else {
            return nil
        }

        var scope = ""
        if let open = line.firstIndex(of: "("), let close = line.firstIndex(of: ")"), open < close {
            scope = String(line[line.index(after: open)..<close])
        }

        return DiskUsageRow(
            mount: mount,
            scope: scope,
            spaceUsedBytes: spaceUsed,
            spaceQuotaBytes: spaceQuota,
            filesUsed: Int(filesUsed),
            filesQuota: Int(filesQuota)
        )
    }

    /// `unit` is `""`, `"B"`, or a prefix letter optionally followed by `iB` or `B` (for example `k`, `kB`, `GiB`).
    private static func quantity(_ digits: String, _ unit: String, base: Double) -> Double? {
        guard let value = Double(digits) else { return nil }
        let prefix = unit.first.map { String($0).uppercased() } ?? ""
        let exponent: Int
        switch prefix {
        case "", "B": exponent = 0
        case "K": exponent = 1
        case "M": exponent = 2
        case "G": exponent = 3
        case "T": exponent = 4
        case "P": exponent = 5
        default: return nil
        }
        return value * pow(base, Double(exponent))
    }
}
