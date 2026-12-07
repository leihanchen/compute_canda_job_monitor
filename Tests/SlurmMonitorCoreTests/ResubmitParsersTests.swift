import Foundation
import Testing
@testable import SlurmMonitorCore

// MARK: sbatch --test-only

@Test func testOnlyParserReadsTheStartTimestamp() {
    let output = "sbatch: Job 1234 to start at 2026-12-06T03:04:05 using 4 processors on nodes node1 in partition compute\n"

    #expect(SbatchTestOnlyParser.parse(output) == .start(SlurmTime.date("2026-12-06T03:04:05")!))
}

@Test func testOnlyParserReportsTheErrorLineWhenSubmissionIsRejected() {
    let output = "sbatch: error: Batch job submission failed: Invalid account or account/partition combination specified\n"

    #expect(
        SbatchTestOnlyParser.parse(output)
            == .rejected("sbatch: error: Batch job submission failed: Invalid account or account/partition combination specified")
    )
}

@Test func testOnlyParserRejectsEmptyOutput() {
    #expect(SbatchTestOnlyParser.parse("") == .rejected("empty sbatch --test-only output"))
}

@Test func testOnlyParserReportsTheFailureNotTheMemoryNoteThatPrecedesIt() {
    let output = """
    sbatch: error: NOTE: Your memory request of 1024M was likely submitted as 1G.
    allocation failure: Invalid account or account/partition combination specified
    """

    #expect(
        SbatchTestOnlyParser.parse(output)
            == .rejected("allocation failure: Invalid account or account/partition combination specified")
    )
}

@Test func testOnlyParserStillReadsTheStartTimeWhenAMemoryNoteComesFirst() {
    let output = """
    sbatch: NOTE: Your memory request of 1024M was likely submitted as 1G. Please note that Slurm interprets memory requests denominated in G as multiples of 1024M, not 1000M.
    sbatch: Job 914562 to start at 2026-12-06T03:04:05 using 1 processors on nodes n1 in partition p
    """

    #expect(SbatchTestOnlyParser.parse(output) == .start(SlurmTime.date("2026-12-06T03:04:05")!))
}

@Test func testOnlyParserSkipsNoiseBeforeTheStartLine() {
    let output = """
    sbatch: Warning: something harmless
    sbatch: Job 77 to start at 2026-12-06T03:04:05 using 1 processors on nodes n1 in partition p
    """

    #expect(SbatchTestOnlyParser.parse(output) == .start(SlurmTime.date("2026-12-06T03:04:05")!))
}

@Test func testOnlyParserSkipsAnANSIDashBannerAndKeepsTheRealRejection() throws {
    let output = try ResubmitFixture.text("sbatch-test-only-ansi-banner.txt")

    #expect(
        SbatchTestOnlyParser.parse(output)
            == .rejected("sbatch: error: Batch job submission failed: Invalid account or account/partition combination specified")
    )
}

// MARK: diskusage_report

private let syntheticDiskReport = """
                         Description                Space           # of files
                 /home (user tester)        15kB/50GB            4/500k
              /scratch (user tester)         0 B/20TB            3/1000k
       /project (group def-pi)       1.5TB/2TB           30k/1000k
"""

@Test func diskUsageParserReadsSpaceAndFileQuotas() throws {
    let rows = DiskUsageReportParser.parse(syntheticDiskReport)

    #expect(rows.map(\.mount) == ["/home", "/scratch", "/project"])
    let project = try #require(rows.last)
    #expect(project.scope == "group def-pi")
    let tebibyte = 1_099_511_627_776.0
    #expect(project.spaceUsedBytes == 1.5 * tebibyte)
    #expect(project.spaceQuotaBytes == 2 * tebibyte)
    #expect(project.filesUsed == 30_000)
    #expect(project.filesQuota == 1_000_000)
    #expect(project.freeFiles == 970_000)
}

@Test func diskUsageParserReadsTheRealLayoutWithBinaryUnitsAndTheQuotaWarningMarker() throws {
    let output = """
                                Description                Space         # of files
                        /home (user tester)      9350MiB/  25GiB          96K/ 250K
                     /scratch (user tester)       448GiB/ 500GiB         112K/ 500K
              /project (project aip-pi)   ->  486GiB/ 500GiB          57K/ 250K

    -> Usage near or over quota (warning threshold at 95% of the quota)
    """

    let rows = DiskUsageReportParser.parse(output)

    #expect(rows.map(\.mount) == ["/home", "/scratch", "/project"])
    #expect(rows.map(\.scope) == ["user tester", "user tester", "project aip-pi"])
    let project = try #require(rows.last)
    let gibibyte = 1_073_741_824.0
    #expect(project.spaceUsedBytes == 486 * gibibyte)
    #expect(project.spaceQuotaBytes == 500 * gibibyte)
    #expect(project.filesUsed == 57_000)
    #expect(project.filesQuota == 250_000)
    #expect(rows[0].spaceUsedBytes == 9_350 * 1_048_576.0)
    #expect(DiskUsageReportParser.row(for: "/project/aip-pi/lab/repo", in: rows) == project)
}

@Test func diskUsageParserIgnoresTheHeaderLine() {
    #expect(DiskUsageReportParser.parse("Description    Space    # of files").isEmpty)
}

@Test func diskUsageRowLookupPrefersTheScopeNamedInThePath() throws {
    let rows = DiskUsageReportParser.parse(syntheticDiskReport + "\n/project (group def-other)  1TB/2TB  1k/1000k")

    let row = try #require(DiskUsageReportParser.row(for: "/project/def-pi/lab/repo", in: rows))

    #expect(row.scope == "group def-pi")
}

@Test func diskUsageRowLookupReturnsNilWhenNoMountCoversThePath() {
    let rows = DiskUsageReportParser.parse(syntheticDiskReport)

    #expect(DiskUsageReportParser.row(for: "/data/elsewhere", in: rows) == nil)
}

// MARK: Real samples (Task 1 fixtures)

@Test func fixtureDiskUsageReportParsesIntoRows() throws {
    let rows = DiskUsageReportParser.parse(try ResubmitFixture.text("diskusage-report.txt"))

    #expect(rows.map(\.mount) == ["/home", "/scratch", "/project"])
    #expect(rows.allSatisfy { $0.spaceQuotaBytes > 0 && $0.filesQuota > 0 })
    #expect(rows.map(\.scope) == ["user tester", "user tester", "project aip-pi"])
    let project = try #require(rows.last)
    #expect(project.spaceUsedBytes == 486 * 1_073_741_824.0)
    #expect(project.filesQuota == 250_000)
}

@Test func fixtureSbatchTestOnlyAcceptedParsesToAStartTime() throws {
    let result = SbatchTestOnlyParser.parse(try ResubmitFixture.text("sbatch-test-only-ok.txt"))

    #expect(result == .start(SlurmTime.date("2026-12-06T03:21:17")!))
}

@Test func fixtureSbatchTestOnlyRejectedParsesToTheRealReason() throws {
    let result = SbatchTestOnlyParser.parse(try ResubmitFixture.text("sbatch-test-only-rejected.txt"))

    #expect(result == .rejected("allocation failure: Invalid account or account/partition combination specified"))
}
