#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import Foundation
import SlurmMonitorCore

/// Outcome of a single cluster's interactive login attempt within `AppEnvironment.login(_:)`.
enum LoginAttemptOutcome: Sendable {
    case succeeded
    case skipped(ClusterError?)
    case stopped(ClusterError?)
}

/// Active presentation state for the sequential `LoginSheet` queue.
@MainActor
enum ActiveLoginState {
    case preparing(cluster: ClusterConfig, position: Int, total: Int, status: String)
    case session(LoginSessionController)
}

/// Main-actor state controller wrapping `LoginSession` for one cluster without retaining secrets.
@MainActor
final class LoginSessionController: ObservableObject {
    enum Phase: Equatable {
        case connecting
        case prompt(LoginPrompt)
        case waiting(String)
        case succeeded
        case failed(ClusterError, detail: String?)
    }

    private(set) var promptGeneration = 0
    let attemptID = UUID()
    let cluster: ClusterConfig
    let position: Int
    let total: Int

    @Published private(set) var phase: Phase = .connecting
    @Published private(set) var transcript = ""

    private let configPath: String
    private let executable: String
    private var session: LoginSession?
    private var eventTask: Task<Void, Never>?
    private var continuation: CheckedContinuation<LoginAttemptOutcome, Never>?
    private var transcriptBuffer = ""
    private var terminalError: ClusterError?
    private var finalOutcome: LoginAttemptOutcome?
    private var isCancelled = false
    private var isFinished = false

    var recordedError: ClusterError? {
        terminalError
    }

    private static let maxTranscriptCharacters = 8_192
    private static let maxTranscriptLines = 120

    init(
        cluster: ClusterConfig,
        configPath: String,
        position: Int,
        total: Int,
        executable: String = "/usr/bin/ssh"
    ) {
        self.cluster = cluster
        self.configPath = configPath
        self.position = position
        self.total = total
        self.executable = executable
    }

    /// Starts the underlying `LoginSession` and suspends until the attempt succeeds, is skipped, or is stopped.
    func run() async -> LoginAttemptOutcome {
        if let finalOutcome {
            return finalOutcome
        }
        if isCancelled {
            return .stopped(terminalError)
        }

        startSession()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if let finalOutcome {
                    cont.resume(returning: finalOutcome)
                } else if isCancelled {
                    cont.resume(returning: .stopped(terminalError))
                } else {
                    self.continuation = cont
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.stop()
            }
        }
    }

    /// Trusts the presented SSH host key fingerprint by answering `"yes"`.
    func answerHostKeyTrust() {
        sendAnswer("yes", waitingMessage: "Verifying host key…")
    }

    /// Sends a password or passphrase directly to `LoginSession` without storing it.
    func answerSecret(_ secret: String) {
        sendAnswer(secret, waitingMessage: "Authenticating…")
    }

    /// Sends an MFA option number or passcode directly to `LoginSession` without storing it.
    func answerMFA(_ response: String) {
        sendAnswer(response, waitingMessage: "Waiting for Duo approval…")
    }

    /// Cancels the active SSH login attempt and advances to the next queued cluster.
    func skip() {
        cancelSession()
        resolve(.skipped(terminalError))
    }

    /// Cancels the active SSH login attempt and halts the remaining queue.
    func stop() {
        cancelSession()
        resolve(.stopped(terminalError))
    }

    private func startSession() {
        let newSession = LoginSession(
            alias: cluster.generatedAlias,
            configPath: configPath,
            executable: executable
        )
        self.session = newSession

        do {
            try newSession.start()
        } catch {
            terminalError = .needsLogin
            phase = .failed(.needsLogin, detail: error.localizedDescription)
            return
        }

        eventTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await event in newSession.events {
                if Task.isCancelled || self.isCancelled {
                    break
                }
                self.handleEvent(event)
            }
            if !self.isCancelled && !self.isFinished {
                let fallback = self.terminalError ?? .needsLogin
                self.terminalError = fallback
                if case .failed = self.phase {
                    return
                }
                self.phase = .failed(fallback, detail: nil)
            }
        }
    }

    private func handleEvent(_ event: LoginEvent) {
        switch event {
        case .transcript(let chunk):
            appendTranscript(chunk)

        case .prompt(let prompt):
            if case .denied(let err) = prompt {
                terminalError = err
                phase = .failed(err, detail: nil)
            } else {
                promptGeneration += 1
                phase = .prompt(prompt)
            }

        case .succeeded:
            isFinished = true
            phase = .succeeded
            resolve(.succeeded)

        case .failed(let err):
            isFinished = true
            terminalError = err
            phase = .failed(err, detail: nil)
        }
    }

    private func sendAnswer(_ response: String, waitingMessage: String) {
        guard let session, !isCancelled, !isFinished else { return }
        phase = .waiting(waitingMessage)
        session.answer(response)
    }

    #if os(Linux)
    func waitForCancellation() async {
        guard isCancelled else { return }
        await session?.cancelAndWait()
        session = nil
    }
    #endif

    private func cancelSession() {
        isCancelled = true
        session?.cancel()
        #if os(macOS)
        session = nil
        #endif
        eventTask?.cancel()
        eventTask = nil
    }

    private func resolve(_ outcome: LoginAttemptOutcome) {
        finalOutcome = outcome
        guard let cont = continuation else { return }
        continuation = nil
        cont.resume(returning: outcome)
    }

    private func appendTranscript(_ chunk: String) {
        transcriptBuffer.append(chunk)
        if transcriptBuffer.count > Self.maxTranscriptCharacters {
            transcriptBuffer = String(transcriptBuffer.suffix(Self.maxTranscriptCharacters))
        }
        let lines = transcriptBuffer.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count > Self.maxTranscriptLines {
            transcriptBuffer = lines.suffix(Self.maxTranscriptLines).joined(separator: "\n")
        }
        transcript = transcriptBuffer
    }
}
