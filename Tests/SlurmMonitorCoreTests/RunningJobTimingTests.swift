import Foundation
import Testing
@testable import SlurmMonitorCore

private func timingJob(
    state: JobState = .running, elapsed: String = "0:00", limit: String = "1:00:00",
    start: String = "2026-12-01T09:30:00"
) throws -> ActiveJob {
    let row = "123|run|\(state.rawValue)|gpu|test|\(elapsed)|\(limit)|1|4|16G|gpu:1|node1|2026-12-01T09:00:00|\(start)|/work"
    let output = "@@ACTIVE\n\(row)\n@@START\n123|2026-12-01T10:00:00\n@@ENDED\n@@DONE\n"
    return try #require(SlurmQuery.parse(output, clusterID: UUID(), fetchedAt: Date()).active.first)
}

@Test func runningJobTimingShowsStartAndFormattedDurations() throws {
    let job = try timingJob(elapsed: "1:05:00", limit: "2:00:00")
    let timing = try #require(SlurmDisplayFormatter.runningTiming(for: job))

    #expect(job.startTime == SlurmTime.date("2026-12-01T09:30:00"))
    #expect(timing.startTime == SlurmDisplayFormatter.timestamp(job.startTime))
    #expect(timing.summary == "Running time: 1h5m · Remaining time: 55m")
}

@Test(arguments: ["UNLIMITED", "NOT_SET", "N/A"])
func runningJobTimingHandlesUnknownLimitAndStart(limit: String) throws {
    let job = try timingJob(limit: limit, start: "N/A")
    let timing = try #require(SlurmDisplayFormatter.runningTiming(for: job))

    #expect(timing.startTime == "—")
    #expect(timing.summary == "Running time: 0s · Remaining time: —")
}

@Test(arguments: ["1:00:00", "1:01:00"])
func runningJobTimingClampsRemainingAtZero(elapsed: String) throws {
    let job = try timingJob(elapsed: elapsed)
    let timing = try #require(SlurmDisplayFormatter.runningTiming(for: job))

    #expect(timing.summary.hasSuffix("Remaining time: 0s"))
}

@Test func runningJobTimingDistinguishesZeroFromMissingElapsed() throws {
    let zero = try timingJob()
    let missing = try timingJob(elapsed: "N/A")

    #expect(SlurmDisplayFormatter.runningTiming(for: zero)?.summary == "Running time: 0s · Remaining time: 1h")
    #expect(SlurmDisplayFormatter.runningTiming(for: missing)?.summary == "Running time: — · Remaining time: —")
}

@Test func pendingJobKeepsEstimateSeparateFromActualStart() throws {
    let job = try timingJob(state: .pending)
    let estimate = try #require(job.estimatedStart)

    #expect(SlurmDisplayFormatter.runningTiming(for: job) == nil)
    #expect(SlurmDisplayFormatter.estimatedStartText(estimate, now: estimate.addingTimeInterval(-600)) == "~starts 10m")
}
