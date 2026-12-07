import Foundation
import Testing
@testable import SlurmMonitorCore

@Test func endedJobEligibilityExcludesNodeFailAndZeroExit() {
    let bugFail = EndedJob(id: "100_3", name: "t", state: .failed, exitCode: "1:0", rawState: "FAILED")
    let zeroExitFail = EndedJob(id: "100_4", name: "t", state: .failed, exitCode: "0:0 ", rawState: "FAILED")
    let nodeFail = EndedJob(id: "101", name: "t", state: .failed, exitCode: "1:0", rawState: "NODE_FAIL")
    let bootFail = EndedJob(id: "102", name: "t", state: .failed, exitCode: "0:0", rawState: "BOOT_FAIL")
    let timeout = EndedJob(id: "103", name: "t", state: .timeout, exitCode: "0:15", rawState: "TIMEOUT")
    let oom = EndedJob(id: "104", name: "t", state: .outOfMemory, exitCode: "0:9", rawState: "OUT_OF_MEMORY")
    let cancelled = EndedJob(id: "105", name: "t", state: .cancelled, exitCode: "0:15", rawState: "CANCELLED by 123")
    let hetArray = EndedJob(id: "106_2+0", name: "t", state: .failed, exitCode: "1:0", rawState: "FAILED")

    #expect(bugFail.isAutoDebugEligibleBugFailure == true)
    #expect(bugFail.isManualDebugEligible == true)
    #expect(bugFail.arrayMasterID == "100")
    #expect(bugFail.arrayTaskIndex == "3")
    #expect(bugFail.rawStatePrimaryToken == "FAILED")

    #expect(zeroExitFail.isAutoDebugEligibleBugFailure == false)
    #expect(zeroExitFail.isManualDebugEligible == true)

    #expect(nodeFail.isAutoDebugEligibleBugFailure == false)
    #expect(nodeFail.isManualDebugEligible == true)
    #expect(bootFail.isAutoDebugEligibleBugFailure == false)

    #expect(timeout.isAutoDebugEligibleBugFailure == false)
    #expect(timeout.isManualDebugEligible == true)
    #expect(oom.isAutoDebugEligibleBugFailure == false)
    #expect(oom.isManualDebugEligible == true)

    #expect(cancelled.rawStatePrimaryToken == "CANCELLED")
    #expect(cancelled.isAutoDebugEligibleBugFailure == false)
    #expect(cancelled.isManualDebugEligible == false)

    #expect(hetArray.arrayMasterID == nil)
    #expect(hetArray.arrayTaskIndex == nil)
}

@Test func legacyEndedJobAndSettingsDecodeWithDefaults() throws {
    let legacyJobJSON = #"{"id":"55+0","name":"het","state":"failed","exitCode":"2:0"}"#
    let job = try JSONDecoder().decode(EndedJob.self, from: Data(legacyJobJSON.utf8))
    #expect(job.rawState == nil)
    #expect(job.arrayMasterID == nil)
    #expect(job.isAutoDebugEligibleBugFailure == true)

    let legacySettingsJSON = #"{"refreshIntervalMinutes":10,"stayAwakeWhilePluggedIn":true,"launchAtLogin":false,"showInDock":true,"legacyMailAccount":"personal"}"#
    let settings = try JSONDecoder().decode(AppSettings.self, from: Data(legacySettingsJSON.utf8))
    #expect(settings.refreshIntervalMinutes == 10)
    #expect(settings.stayAwakeWhilePluggedIn == true)
    #expect(settings.launchAtLogin == false)
    #expect(settings.showInDock == true)
    #expect(settings.autoDebugEnabled == false)
    #expect(settings.defaultCodingAgent == .codex)
    #expect(settings.autoStartDelaySeconds == 0)
    #expect(settings.maxAutoDebugRounds == 2)
    #expect(settings.allowUnsandboxedCodex == false)
    #expect(settings.shareSessionPerScript == true)
    #expect(settings.emailNotificationsEnabled == false)
    #expect(settings.notificationEmail == "")
    #expect(settings.smtpHost == "")
    #expect(settings.smtpPort == 587)
    #expect(settings.smtpSecurity == .startTLS)
    #expect(settings.smtpUsername == "")
    #expect(settings.smtpFromAddress == "")

    let legacyWithEmailJSON = #"{"notificationEmail":"legacy@example.com","smtpHost":"smtp.example.com"}"#
    let legacyWithEmail = try JSONDecoder().decode(AppSettings.self, from: Data(legacyWithEmailJSON.utf8))
    #expect(legacyWithEmail.emailNotificationsEnabled == true)
    #expect(legacyWithEmail.notificationEmail == "legacy@example.com")
    #expect(legacyWithEmail.shareSessionPerScript == true)

    #expect(AppSettings().emailNotificationsEnabled == false)
    #expect(AppSettings().shareSessionPerScript == true)

    var custom = AppSettings(
        autoDebugEnabled: true,
        defaultCodingAgent: .grokBuild,
        autoStartDelaySeconds: 300,
        maxAutoDebugRounds: 3,
        allowUnsandboxedCodex: true,
        shareSessionPerScript: false,
        emailNotificationsEnabled: false,
        notificationEmail: "user@example.com",
        smtpHost: "smtp.gmail.com",
        smtpPort: 465,
        smtpSecurity: .sslTLS,
        smtpUsername: "sender@gmail.com",
        smtpFromAddress: "alerts@example.com"
    )
    let roundTrip = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(custom))
    #expect(roundTrip == custom)
    #expect(roundTrip.shareSessionPerScript == false)
    #expect(roundTrip.emailNotificationsEnabled == false)
    #expect(roundTrip.notificationEmail == "user@example.com")
    #expect(roundTrip.smtpHost == "smtp.gmail.com")
    #expect(roundTrip.smtpUsername == "sender@gmail.com")
    #expect(CodingAgentKind.codex.displayName == "Codex")
    #expect(CodingAgentKind.grokBuild.displayName == "Grok Build")
    custom.autoDebugEnabled = false
    #expect(roundTrip != custom)
}

@Test func sessionKeyHashesAndDisplaysScriptName() {
    let clusterID = UUID(uuidString: "8BB72B71-248F-486C-A714-E1CC671A1385")!
    let key = SessionKey(clusterID: clusterID, canonicalScriptPath: "/project/def-pi/my lab/train.slurm")
    #expect(key.scriptHash == "9a5227f37642a87cc6715ec87b63d947")
    #expect(key.persistenceKey == "8bb72b71-248f-486c-a714-e1cc671a1385:9a5227f37642a87cc6715ec87b63d947")
    #expect(key.scriptDisplayName == "train.slurm")
}

@Test func dashboardRecentFailuresFiltersAndCapsAtThirty() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let cluster = ClusterConfig(name: "rorqual", host: "rorqual.alliancecan.ca", username: "tester")
    let disabled = ClusterConfig(name: "disabled", host: "d.alliancecan.ca", username: "tester", enabled: false)

    var ended: [EndedJob] = [
        EndedJob(id: "ok", name: "ok", state: .completed, exitCode: "0:0", endTime: now, rawState: "COMPLETED"),
        EndedJob(id: "cancel", name: "cancel", state: .cancelled, exitCode: "0:15", endTime: now, rawState: "CANCELLED"),
        EndedJob(id: "oom", name: "oom", state: .outOfMemory, exitCode: "0:9", endTime: now.addingTimeInterval(-10), rawState: "OUT_OF_MEMORY"),
        EndedJob(id: "to", name: "to", state: .timeout, exitCode: "0:15", endTime: now.addingTimeInterval(-5), rawState: "TIMEOUT"),
    ]
    for i in 0..<35 {
        ended.append(
            EndedJob(
                id: "f_\(i)",
                name: "fail_\(i)",
                state: .failed,
                exitCode: "1:0",
                endTime: now.addingTimeInterval(TimeInterval(-20 - i)),
                rawState: "FAILED"
            )
        )
    }

    let disabledSnap = ClusterSnapshot(
        clusterID: disabled.id,
        fetchedAt: now,
        ended: [EndedJob(id: "dis", name: "dis", state: .failed, exitCode: "1:0", endTime: now, rawState: "FAILED")]
    )
    let liveSnap = ClusterSnapshot(clusterID: cluster.id, fetchedAt: now, ended: ended)
    let dashboard = Dashboard(clusters: [
        ClusterView(config: cluster, status: .live, snapshot: liveSnap),
        ClusterView(config: disabled, status: .live, snapshot: disabledSnap),
    ], now: now)

    #expect(dashboard.recentFailures.count == 30)
    #expect(dashboard.recentFailures[0].job.id == "to")
    #expect(dashboard.recentFailures[1].job.id == "oom")
    #expect(dashboard.recentFailures[2].job.id == "f_0")
    let failureIDs = Set(dashboard.recentFailures.map(\.job.id))
    #expect(failureIDs.isDisjoint(with: ["ok", "cancel", "dis"]))
}

@Test func debugSessionStoreRoundTripAndPrunesOldTerminalSessions() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = DebugSessionStore(fileURL: dir.appendingPathComponent("debug-sessions.json"))
    #expect(try store.load() == PersistedDebugState())

    let clusterID = UUID()
    let now = Date()
    let oldTerminal = DebugSession(
        key: SessionKey(clusterID: clusterID, canonicalScriptPath: "/project/old.sh"),
        clusterName: "rorqual",
        clusterUsername: "leihan",
        workDir: "/project",
        editRoot: "/project",
        phase: .skipped(reason: "User skipped"),
        createdAt: now.addingTimeInterval(-20 * 86_400),
        updatedAt: now.addingTimeInterval(-20 * 86_400)
    )
    let recentSkipped = DebugSession(
        key: SessionKey(clusterID: clusterID, canonicalScriptPath: "/project/recent-skip.sh"),
        clusterName: "rorqual",
        clusterUsername: "leihan",
        workDir: "/project",
        editRoot: "/project",
        phase: .skipped(reason: "User skipped"),
        createdAt: now.addingTimeInterval(-2 * 86_400),
        updatedAt: now.addingTimeInterval(-2 * 86_400)
    )
    let oldNeedsAttention = DebugSession(
        key: SessionKey(clusterID: clusterID, canonicalScriptPath: "/project/attn.sh"),
        clusterName: "rorqual",
        clusterUsername: "leihan",
        workDir: "/project",
        editRoot: "/project",
        phase: .needsHumanAttention(reason: "Max rounds reached"),
        createdAt: now.addingTimeInterval(-25 * 86_400),
        updatedAt: now.addingTimeInterval(-25 * 86_400)
    )
    let oldBatchApproval = DebugSession(
        key: SessionKey(clusterID: clusterID, canonicalScriptPath: "/project/batch.sh"),
        clusterName: "rorqual",
        clusterUsername: "leihan",
        workDir: "/project",
        editRoot: "/project",
        phase: .awaitingBatchApproval(
            agent: .codex,
            round: 1,
            remoteRoundDir: "/home/leihan/.slurm-monitor-agent/sessions/abc/round-1",
            summary: DebugRoundSummary(
                round: 1,
                agent: .codex,
                verdict: "fixed",
                rootCause: "bug",
                summary: "fixed"
            )
        ),
        createdAt: now.addingTimeInterval(-25 * 86_400),
        updatedAt: now.addingTimeInterval(-25 * 86_400)
    )
    let active = DebugSession(
        key: SessionKey(clusterID: clusterID, canonicalScriptPath: "/project/train.sh"),
        clusterName: "rorqual",
        clusterUsername: "leihan",
        workDir: "/project",
        editRoot: "/project",
        phase: .awaitingUserChoice(deadline: now.addingTimeInterval(180), isManual: false),
        createdAt: now,
        updatedAt: now
    )

    let manySeen = (1...1_050).map { "\($0)" }
    try store.save(
        PersistedDebugState(
            seenEndedJobIDs: [clusterID: manySeen],
            sessions: [oldTerminal, recentSkipped, oldNeedsAttention, oldBatchApproval, active]
        )
    )
    let loaded = try store.load()
    #expect(loaded.seenEndedJobIDs[clusterID]?.count == 1_000)
    #expect(loaded.seenEndedJobIDs[clusterID]?.first == "51")
    #expect(loaded.seenEndedJobIDs[clusterID]?.last == "1050")
    #expect(Set(loaded.sessions.map(\.id)) == Set([recentSkipped.id, oldNeedsAttention.id, oldBatchApproval.id, active.id]))
}

@Test func debugSessionStoreCapsTerminalSessionsAtThirtyNewest() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = DebugSessionStore(fileURL: dir.appendingPathComponent("debug-sessions.json"))
    let clusterID = UUID()
    let now = Date()

    let terminals = (0..<35).map { idx in
        DebugSession(
            key: SessionKey(clusterID: clusterID, canonicalScriptPath: "/project/s_\(idx).sh"),
            clusterName: "rorqual",
            clusterUsername: "leihan",
            workDir: "/project",
            editRoot: "/project",
            phase: .completed,
            createdAt: now.addingTimeInterval(TimeInterval(-idx * 60)),
            updatedAt: now.addingTimeInterval(TimeInterval(-idx * 60))
        )
    }

    try store.save(PersistedDebugState(sessions: terminals))
    let loaded = try store.load()
    #expect(loaded.sessions.count == 30)
    #expect(loaded.sessions.contains(where: { $0.key.canonicalScriptPath == "/project/s_0.sh" }))
    #expect(!loaded.sessions.contains(where: { $0.key.canonicalScriptPath == "/project/s_34.sh" }))
}

@Test func debugSessionDecodesLegacyJSONAndMigratesAgentSessionID() throws {
    let clusterID = UUID()
    let sessionID = UUID()
    let legacyJSON = """
    {
      "id": "\(sessionID.uuidString)",
      "key": {
        "clusterID": "\(clusterID.uuidString)",
        "canonicalScriptPath": "/project/train.slurm"
      },
      "clusterName": "rorqual",
      "clusterUsername": "tester",
      "workDir": "/scratch",
      "editRoot": "/project",
      "currentRound": 2,
      "maxRounds": 2,
      "phase": { "awaitingUserChoice": { "isManual": true } },
      "attachedTasks": [],
      "agentSessionID": "smon-grok-legacy",
      "resubmittedJobIDs": [],
      "scriptModified": false,
      "rounds": [
        {
          "round": 1,
          "agent": "grokBuild",
          "verdict": "fixed",
          "rootCause": "bug",
          "summary": "patched",
          "filesModified": ["train.py"],
          "verificationNotes": "ok",
          "completedAt": 0
        }
      ],
      "emailState": { "pending": {} },
      "suppressedArrayMasterIDs": [],
      "suppressedCount": 0,
      "createdAt": 0,
      "updatedAt": 0,
      "isArchived": false
    }
    """

    let decoded = try JSONDecoder().decode(DebugSession.self, from: Data(legacyJSON.utf8))
    #expect(decoded.launchedTaskIDs == [])
    #expect(decoded.resubmittedSourceJobIDs == [])
    #expect(decoded.agentSessionIDsByAgent == [.grokBuild: "smon-grok-legacy"])
    #expect(decoded.agentSessionID(for: .grokBuild) == "smon-grok-legacy")
    #expect(decoded.agentSessionID(for: .codex) == nil)

    var updated = decoded
    updated.agentSessionIDsByAgent[.codex] = "thread-codex-2"
    updated.launchedTaskIDs = ["100_0"]
    updated.resubmittedSourceJobIDs = ["100_0"]

    let encoded = try JSONEncoder().encode(updated)
    let encodedText = String(decoding: encoded, as: UTF8.self)
    #expect(encodedText.contains(#""agentSessionIDsByAgent":{"#))
    let roundTripped = try JSONDecoder().decode(DebugSession.self, from: encoded)
    #expect(roundTripped.agentSessionID(for: .grokBuild) == "smon-grok-legacy")
    #expect(roundTripped.agentSessionID(for: .codex) == "thread-codex-2")
    #expect(roundTripped.launchedTaskIDs == ["100_0"])
    #expect(roundTripped.resubmittedSourceJobIDs == ["100_0"])
}

@Test func debugSessionStorePreservesProtectedActiveSeenIDsOverCap() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = DebugSessionStore(fileURL: dir.appendingPathComponent("debug-sessions.json"))
    let clusterID = UUID()

    let historical = (1...1_050).map { "hist-\($0)" }
    let active = (1...1_200).map { "active-\($0)" }
    let merged = DebugSessionStore.mergeAndCapSeenIDs(
        existing: historical,
        activeSnapshotIDs: Set(active),
        additionalIDs: active
    )
    #expect(merged.count == 2_200)
    #expect(!merged.contains("hist-50"))
    #expect(merged.contains("hist-51"))
    #expect(merged.contains("active-1"))
    #expect(merged.contains("active-1200"))

    try store.save(
        PersistedDebugState(seenEndedJobIDs: [clusterID: active]),
        protectedEndedIDs: [clusterID: Set(active)]
    )
    let loaded = try store.load()
    #expect(loaded.seenEndedJobIDs[clusterID]?.count == 1_200)
    #expect(loaded.seenEndedJobIDs[clusterID]?.first == "active-1")
    #expect(loaded.seenEndedJobIDs[clusterID]?.last == "active-1200")
}

@Test func persistedDebugStatePreservesScriptAgentSessionsAcrossPruning() throws {
    let legacyJSON = #"{"seenEndedJobIDs":[],"sessions":[]}"#
    let decodedLegacy = try JSONDecoder().decode(PersistedDebugState.self, from: Data(legacyJSON.utf8))
    #expect(decodedLegacy.scriptAgentSessions.isEmpty)

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = DebugSessionStore(fileURL: dir.appendingPathComponent("debug-sessions.json"))

    let clusterID = UUID()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let key = SessionKey(clusterID: clusterID, canonicalScriptPath: "/project/train.slurm")
    let sharedMap: [String: [CodingAgentKind: String]] = [
        key.persistenceKey: [.codex: "thread-shared", .grokBuild: "smon-shared"]
    ]

    let expiredSessions = (0..<35).map { idx in
        DebugSession(
            key: SessionKey(clusterID: clusterID, canonicalScriptPath: "/project/old_\(idx).sh"),
            clusterName: "rorqual",
            clusterUsername: "tester",
            workDir: "/scratch",
            editRoot: "/project",
            phase: .completed,
            updatedAt: now.addingTimeInterval(-20 * 86_400)
        )
    }

    try store.save(
        PersistedDebugState(sessions: expiredSessions, scriptAgentSessions: sharedMap),
        now: now
    )
    let loaded = try store.load()
    #expect(loaded.sessions.isEmpty)
    #expect(loaded.scriptAgentSessions == sharedMap)
}
