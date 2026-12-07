import Foundation

/// What the picker needs to know about the job being moved.
public struct PickRequest: Equatable, Sendable {
    /// The repository root on the source cluster, and where that cluster keeps the user's files.
    public var sourcePath: String
    public var sourceRoots: StorageRoots
    public var repoBytes: Int64
    public var repoFiles: Int
    public var test: TestOnlyRequest
    /// The user's project group pairings (`AppSettings.projectGroupPairings`).
    public var pairings: [ProjectGroupPairing]

    public init(
        sourcePath: String,
        sourceRoots: StorageRoots,
        repoBytes: Int64,
        repoFiles: Int,
        test: TestOnlyRequest,
        pairings: [ProjectGroupPairing] = []
    ) {
        self.sourcePath = sourcePath
        self.sourceRoots = sourceRoots
        self.repoBytes = repoBytes
        self.repoFiles = repoFiles
        self.test = test
        self.pairings = pairings
    }
}

public struct TargetSelection: Equatable, Sendable {
    public var cluster: ClusterConfig
    public var collectionID: String
    /// The repository root on the destination, and the mapping that produced it.
    public var destinationPath: String
    public var mapping: PathMapping
    /// Slurm's estimated wait: `--test-only` start minus the cluster's own clock.
    public var estimatedWait: TimeInterval
    public var freeBytes: Double
    /// The account the dry run charged on this cluster (`SlurmAccount.translate`), reused for the real submission.
    public var account: String?
}

/// Why no cluster qualified, one readable line per candidate.
public struct TargetPickError: Error, Equatable, Sendable {
    public var reasons: [String]

    public var summary: String {
        reasons.isEmpty ? "No other enabled, logged-in cluster has a Globus collection configured." : reasons.joined(separator: "; ")
    }
}

/// Chooses the destination cluster: earliest `sbatch --test-only` start among clusters that pass path and quota checks.
public struct TargetPicker: Sendable {
    public static let defaultMarginBytes: Double = 1_073_741_824
    public static let defaultMarginFiles = 1_000

    private let transports: @Sendable (ClusterConfig) -> [ClusterTransport]
    private let collections: GlobusCollections
    private let rootsCache: StorageRootsCache
    private let marginBytes: Double
    private let marginFiles: Int
    private let timeout: TimeInterval
    private let now: @Sendable () -> Date

    public init(
        transports: @escaping @Sendable (ClusterConfig) -> [ClusterTransport],
        collections: GlobusCollections,
        rootsCache: StorageRootsCache = StorageRootsCache(),
        marginBytes: Double = TargetPicker.defaultMarginBytes,
        marginFiles: Int = TargetPicker.defaultMarginFiles,
        timeout: TimeInterval = 90,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transports = transports
        self.collections = collections
        self.rootsCache = rootsCache
        self.marginBytes = marginBytes
        self.marginFiles = marginFiles
        self.timeout = timeout
        self.now = now
    }

    public func pick(
        request: PickRequest,
        source: ClusterConfig,
        clusters: [ClusterView]
    ) async -> Result<TargetSelection, TargetPickError> {
        var reasons: [String] = []
        var qualified: [TargetSelection] = []

        for view in clusters where view.config.enabled && view.config.id != source.id {
            let name = view.config.name
            guard view.status == .live else {
                reasons.append("\(name): not logged in")
                continue
            }
            guard let collectionID = collections.collectionID(forCluster: name) else {
                reasons.append("\(name): no Globus collection configured")
                continue
            }
            switch await evaluate(view.config, collectionID: collectionID, request: request, source: source) {
            case .success(let selection):
                qualified.append(selection)
            case .failure(let skip):
                reasons.append(skip.line)
            }
        }

        let ranked = qualified.sorted { lhs, rhs in
            if lhs.estimatedWait != rhs.estimatedWait { return lhs.estimatedWait < rhs.estimatedWait }
            if lhs.freeBytes != rhs.freeBytes { return lhs.freeBytes > rhs.freeBytes }
            return lhs.cluster.name < rhs.cluster.name
        }
        if let best = ranked.first {
            return .success(best)
        }
        return .failure(TargetPickError(reasons: reasons))
    }

    private struct Skip: Error { var line: String }

    private func evaluate(
        _ config: ClusterConfig,
        collectionID: String,
        request: PickRequest,
        source: ClusterConfig
    ) async -> Result<TargetSelection, Skip> {
        let name = config.name
        func skip(_ reason: String) -> Result<TargetSelection, Skip> {
            .failure(Skip(line: "\(name): \(reason)"))
        }

        guard case .success(let transport) = await ConnectionChain(transports(config)).firstUsable() else {
            return skip("not reachable")
        }

        let roots: StorageRoots
        do {
            guard let found = try await rootsCache.roots(for: config, transport: transport, timeout: timeout) else {
                return skip("storage probe output was incomplete")
            }
            roots = found
        } catch {
            return skip("probe failed (\(error))")
        }
        let mapping: PathMapping
        switch ResubmitPaths.mapping(
            for: request.sourcePath,
            from: request.sourceRoots,
            to: roots,
            pairings: request.pairings,
            sourceCluster: source.name,
            destinationCluster: name
        ) {
        case .success(let found):
            mapping = found
        case .failure(.missingOnDestination(let key)) where key.hasPrefix("project/"):
            let group = String(key.dropFirst("project/".count))
            return .failure(Skip(line: missingGroupLine(group, on: name, from: source.name, pairings: request.pairings)))
        case .failure(let error):
            return skip(error.message)
        }
        let destinationPath = mapping.rewrite(request.sourcePath)

        // The job's account, in this cluster's naming: paired group, plain or `_gpu`/`_cpu` as its associations say.
        var test = request.test
        test.account = test.account.map {
            SlurmAccount.translate(
                $0,
                from: source.name,
                to: name,
                pairings: request.pairings,
                destinationAccounts: roots.accounts,
                usesGPUs: (test.gpus ?? 0) > 0
            )
        }
        let script = ResubmitRemote.candidateProbeScript(destinationPath: destinationPath, request: test)
        let output: String
        do {
            output = try await transport.run(script, timeout: timeout)
        } catch {
            return skip("probe failed (\(error))")
        }
        guard let probe = ResubmitRemote.parseCandidateProbe(output) else {
            return skip("probe output was incomplete")
        }

        if probe.path == .blocked {
            return skip("cannot create \(destinationPath)")
        }
        guard let row = DiskUsageReportParser.row(for: destinationPath, in: probe.disk) else {
            return skip("no diskusage_report row covers \(destinationPath)")
        }
        if row.freeBytes < Double(request.repoBytes) + marginBytes {
            return skip("not enough free space")
        }
        if row.freeFiles < request.repoFiles + marginFiles {
            return skip("not enough free file count")
        }

        switch probe.testOnly {
        case .rejected(let message):
            return skip("sbatch --test-only rejected: \(message)")
        case .start(let start):
            let wait = start.timeIntervalSince(probe.clusterNow ?? now())
            return .success(
                TargetSelection(
                    cluster: config,
                    collectionID: collectionID,
                    destinationPath: destinationPath,
                    mapping: mapping,
                    estimatedWait: wait,
                    freeBytes: row.freeBytes,
                    account: test.account
                )
            )
        }
    }
    private func pairedGroup(_ group: String, from source: String, to destination: String, pairings: [ProjectGroupPairing]) -> String? {
        pairings.lazy.compactMap { $0.pairedGroup(for: group, from: source, to: destination) }.first
    }

    /// Tells the user what to do when a project group has no storage on the candidate.
    private func missingGroupLine(_ group: String, on destination: String, from source: String, pairings: [ProjectGroupPairing]) -> String {
        guard let paired = pairedGroup(group, from: source, to: destination, pairings: pairings) else {
            return "project group \(group) not found on \(destination) (add a pairing in Settings)"
        }
        return "project group \(group) not found on \(destination), and its paired group \(paired) is not there either (check the pairing in Settings)"
    }
}
