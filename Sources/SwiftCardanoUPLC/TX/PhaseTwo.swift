import Foundation
import SwiftCardanoCore

/// Result of evaluating all scripts in a transaction.
public struct PhaseTwoResult: Sendable {
    /// Per-redeemer evaluation outcomes.
    public let redeemers: [RedeemerResult]
    /// Scripts that the transaction must run but gives no redeemer for. The
    /// ledger refuses such a transaction.
    public let missingRedeemers: [MissingRedeemer]
    /// Inputs that were not among the resolved ones. Whether a script locks
    /// them is not known, so none of them is in ``missingRedeemers``.
    public let unresolvedInputs: [TransactionInput]
    /// Whether the transaction says that its scripts pass.
    public let isMarkedValid: Bool
    /// Whether the units its redeemers declare add up to more than a
    /// transaction may use. Known only when the declared units were enforced
    /// and the protocol parameters given.
    public let exceedsTransactionLimit: Bool

    /// True if all scripts passed and none that had to run was left out.
    ///
    /// This does not look at ``isMarkedValid``: see ``isValid``.
    public var success: Bool {
        missingRedeemers.isEmpty && !exceedsTransactionLimit && redeemers.allSatisfy(\.passed)
    }

    /// True if all scripts passed and the transaction says so. One that is
    /// marked invalid loses its collateral and does nothing else.
    public var isValid: Bool { isMarkedValid && success }
}

/// A script that a transaction must run but gives no redeemer for.
public struct MissingRedeemer: Sendable, Equatable {
    /// The tag and index the redeemer would have.
    public let tag: RedeemerTag
    public let index: Int
    public let scriptHash: Data
}

/// Outcome for a single redeemer's script evaluation.
public struct RedeemerResult: Sendable {
    public let index: Int
    public let passed: Bool
    public let remainingBudget: ExBudget
    /// The budget the script spent — up to the failure, when it failed.
    /// `nil` when the script never ran, because it could not be found or
    /// prepared.
    public let consumedBudget: ExBudget?
    /// Trace messages the script emitted, up to the failure when it failed.
    public let logs: [String]
    public let error: MachineError?
    /// Whether `remainingBudget` reflects a real cost model.
    ///
    /// False when evaluation used the placeholder cost model, in which case
    /// the budget is not meaningful and must not be reported as execution
    /// units or compared against the transaction's declared units.
    public let budgetMeasured: Bool
    /// The units the redeemer declares, which are what the ledger gives the
    /// script to spend.
    public let declaredUnits: ExecutionUnits?

    /// Whether the script ran to its own end, in success or failure, so that
    /// `consumedBudget` is all that it takes. False when it was stopped for
    /// want of budget, or never ran.
    public let isFullyMeasured: Bool

    /// Whether the script spent more than its redeemer declares, so would fail
    /// on chain. Always false when the budget was not measured.
    public var exceedsDeclaredUnits: Bool {
        guard budgetMeasured, let declaredUnits, let consumedBudget else { return false }
        return consumedBudget.cpu > declaredUnits.steps || consumedBudget.mem > declaredUnits.mem
    }

    public init(
        index: Int,
        passed: Bool,
        remainingBudget: ExBudget,
        logs: [String],
        error: MachineError?,
        budgetMeasured: Bool = false,
        consumedBudget: ExBudget? = nil,
        declaredUnits: ExecutionUnits? = nil,
        isFullyMeasured: Bool? = nil
    ) {
        self.index = index
        self.passed = passed
        self.remainingBudget = remainingBudget
        self.consumedBudget = consumedBudget
        self.logs = logs
        self.error = error
        self.budgetMeasured = budgetMeasured
        self.declaredUnits = declaredUnits
        let ranOut = if case .outOfExBudget = error { true } else { false }
        self.isFullyMeasured = isFullyMeasured
            ?? (budgetMeasured && consumedBudget != nil && !ranOut)
    }
}

/// Evaluates all Plutus scripts in a transaction (Phase 2 validation).
///
/// Scripts run in parallel via Swift structured concurrency.
/// Each redeemer gets its own independent `CEKMachine` instance.
public struct PhaseTwo: @unchecked Sendable {
    private let costModels: [PlutusVersion: CostModel]
    /// The protocol version the transaction is validated under — see
    /// ``ScriptContextBuilder/protocolMajorVersion``.
    private let protocolMajorVersion: Int
    /// How to turn a slot into POSIX time — see
    /// ``ScriptContextBuilder/slotTimeline``. A transaction with a validity
    /// interval cannot be evaluated without one.
    private let slotTimeline: SlotTimeline?
    /// The most units all scripts of a transaction may use together, when known.
    private let transactionLimit: ProtocolParametersExecutionUnits?

    /// Primary initializer — caller supplies a cost model used for every
    /// language version.
    public init(
        costModel: CostModel,
        protocolMajorVersion: Int = 10,
        slotTimeline: SlotTimeline? = nil
    ) {
        self.costModels = Self.everyVersion(costModel, protocolMajorVersion: protocolMajorVersion)
        self.transactionLimit = nil
        self.protocolMajorVersion = protocolMajorVersion
        self.slotTimeline = slotTimeline
    }

    /// The same prices for scripts of every language version.
    private static func everyVersion(
        _ model: CostModel, protocolMajorVersion: Int
    ) -> [PlutusVersion: CostModel] {
        Dictionary(uniqueKeysWithValues: [PlutusVersion.v1, .v2, .v3].map {
            ($0, model.running($0, protocolMajorVersion: protocolMajorVersion))
        })
    }

    /// Derive cost models from protocol parameters.
    ///
    /// A cost model is per language version, and a transaction can execute
    /// scripts of more than one. Each script is costed with the model for its
    /// own version — costing a PlutusV3 script with the V2 model prices four
    /// builtins by the wrong formula and misreports every budget.
    ///
    /// - Parameter version: when given, only that version's model is built and
    ///   it is used for every script. Prefer omitting it.
    public init(
        protocolParameters: ProtocolParameters,
        version: PlutusVersion? = nil,
        slotTimeline: SlotTimeline? = nil
    ) throws {
        self.protocolMajorVersion = Int(protocolParameters.protocolVersion.major)
        self.slotTimeline = slotTimeline
        self.transactionLimit = protocolParameters.maxTxExecutionUnits
        if let version {
            let model = try CostModel.fromProtocolParams(protocolParameters, version: version)
            self.costModels = Self.everyVersion(model, protocolMajorVersion: protocolMajorVersion)
            return
        }
        var models: [PlutusVersion: CostModel] = [:]
        var lastError: Error?
        for candidate in [PlutusVersion.v1, .v2, .v3] {
            do {
                models[candidate] = try CostModel.fromProtocolParams(
                    protocolParameters, version: candidate
                )
            } catch {
                lastError = error
            }
        }
        guard !models.isEmpty else {
            throw lastError ?? CostModelError.missingCostModel(.v3)
        }
        self.costModels = models
    }

    /// Evaluate all Plutus scripts in a transaction.
    ///
    /// - Parameters:
    ///   - transaction: The transaction whose scripts to evaluate.
    ///   - resolvedInputs: All transaction inputs resolved to UTxOs (including reference inputs).
    ///   - enforcingDeclaredUnits: Whether each script may spend only what its
    ///     redeemer declares, as on chain. Leave it out to find out what to
    ///     declare: each script then has a whole transaction's budget, and
    ///     ``RedeemerResult/exceedsDeclaredUnits`` tells the ones that spent
    ///     more than they declare. With a placeholder cost model there is no
    ///     budget to enforce either way.
    /// - Returns: `PhaseTwoResult` with per-redeemer outcomes.
    public func evaluate(
        transaction: Transaction,
        resolvedInputs: [UTxO],
        enforcingDeclaredUnits: Bool = false
    ) async throws -> PhaseTwoResult {
        try await evaluate(
            transaction: transaction, resolvedInputs: resolvedInputs,
            budgets: enforcingDeclaredUnits ? .declared : .wholeTransactionEach)
    }

    /// Evaluates all Plutus scripts in a transaction as the ledger does, each
    /// with the units its redeemer declares, and measures what those need that
    /// declare too little.
    ///
    /// All the scripts together spend at most about twice what the protocol
    /// lets one transaction spend, whatever the transaction holds, so this is
    /// the one to use for a transaction from someone else:
    ///
    /// - When the units declared add up to more than a transaction may use,
    ///   ``PhaseTwoResult/exceedsTransactionLimit`` is true, as the ledger
    ///   refuses the transaction before it runs anything.
    /// - A script that runs out of the units it declares has not passed. It is
    ///   run again to find what it needs, as long as one transaction's budget,
    ///   shared by all such scripts, lasts. When it gets to its end,
    ///   ``RedeemerResult/isFullyMeasured`` is true and
    ///   ``RedeemerResult/consumedBudget`` is what to declare; when it then
    ///   fails, ``RedeemerResult/error`` says why.
    public func evaluateWithinLimits(
        transaction: Transaction,
        resolvedInputs: [UTxO]
    ) async throws -> PhaseTwoResult {
        try await evaluate(
            transaction: transaction, resolvedInputs: resolvedInputs, budgets: .declaredThenShared)
    }

    /// What the scripts of a transaction get to spend.
    private enum Budgets {
        case wholeTransactionEach, declared, declaredThenShared
    }

    private func evaluate(
        transaction: Transaction,
        resolvedInputs: [UTxO],
        budgets: Budgets
    ) async throws -> PhaseTwoResult {
        let redeemers = Self.redeemers(of: transaction)
        let index = TransactionIndex(transaction: transaction, resolvedInputs: resolvedInputs)
        var preparation = preparation(index)

        // Redeemers with the same pointer are one to the ledger, so run the
        // last of them and give the others its result.
        var last: [TransactionIndex.Pointer: Int] = [:]
        for (position, redeemer) in redeemers.enumerated() {
            if let tag = redeemer.tag { last[.init(tag: tag, index: redeemer.index)] = position }
        }
        func position(_ redeemer: Redeemer, _ position: Int) -> Int {
            redeemer.tag.flatMap { last[.init(tag: $0, index: redeemer.index)] } ?? position
        }

        // Scripts are prepared one after another, sharing what they have in
        // common, and then run at the same time.
        var results = [RedeemerResult?](repeating: nil, count: redeemers.count)
        var prepared: [(position: Int, script: PreparedScript)] = []
        for (current, redeemer) in redeemers.enumerated() where position(redeemer, current) == current {
            try Task.checkCancellation()
            do {
                if redeemer.tag == .spend, index.inputs.indices.contains(redeemer.index),
                    index.resolve(index.inputs[redeemer.index]) == nil {
                    throw MachineError.typeError(
                        "Unresolved spent input for spend redeemer[\(current)]: could not find UTxO "
                        + "for input \(index.inputs[redeemer.index].description)")
                }
                prepared.append((current, try preparation.prepare(redeemer)))
            } catch {
                results[current] = RedeemerResult(
                    index: current, passed: false, remainingBudget: .restricted, logs: [],
                    error: preparationError(error), declaredUnits: redeemer.exUnits)
            }
        }

        let limit = transactionLimit.map {
            ExBudget(cpu: Int64(clamping: $0.steps), mem: Int64(clamping: $0.memory))
        }
        let declared = last.values.compactMap { redeemers[$0].exUnits }
            .reduce(ExecutionUnits(mem: 0, steps: 0), +)
        func isOver(_ limit: ExBudget) -> Bool {
            declared.steps > limit.cpu || declared.mem > limit.mem
        }
        let exceedsLimit = budgets != .wholeTransactionEach && limit.map(isOver) ?? false

        // Declared units over the limit bound nothing, so then every script
        // runs on the shared budget alone.
        var stopped = prepared
        if budgets != .declaredThenShared || !isOver(limit ?? .restricted) {
            stopped = []
            try await withThrowingTaskGroup(of: RedeemerResult.self) { group in
                for (position, script) in prepared {
                    group.addTask {
                        try Task.checkCancellation()
                        return run(
                            script, index: position,
                            budget: budgets == .wholeTransactionEach ? .restricted : script.declaredBudget)
                    }
                }
                for try await result in group { results[result.index] = result }
            }
            if budgets == .declaredThenShared {
                stopped = prepared.filter {
                    if case .outOfExBudget? = results[$0.position]?.error { true } else { false }
                }
            }
        }

        // One after another, each on what the ones before it left.
        var shared = limit ?? .restricted
        for (position, script) in stopped {
            try Task.checkCancellation()
            let measured = run(script, index: position, budget: shared)
            if let spent = measured.consumedBudget {
                shared = ExBudget(cpu: max(0, shared.cpu -| spent.cpu), mem: max(0, shared.mem -| spent.mem))
            }
            results[position] = measured.judged(against: script.declaredBudget)
            await Task.yield()
        }

        return PhaseTwoResult(
            redeemers: redeemers.enumerated().compactMap { current, redeemer in
                results[position(redeemer, current)].map { $0.at(current, declaring: redeemer.exUnits) }
            },
            missingRedeemers: try index.missingRedeemers(),
            unresolvedInputs: index.inputs.filter { index.resolve($0) == nil },
            isMarkedValid: transaction.valid,
            exceedsTransactionLimit: exceedsLimit
        )
    }

    /// What it takes to prepare the scripts of a transaction.
    func preparation(_ index: TransactionIndex) -> ScriptPreparation {
        ScriptPreparation(
            index: index, costModels: costModels, protocolMajorVersion: protocolMajorVersion,
            slotTimeline: slotTimeline)
    }
}

private extension RedeemerResult {
    /// The result of a run on another budget, as it is for a script that may
    /// spend `declared`: one that takes more does not pass.
    func judged(against declared: ExBudget) -> RedeemerResult {
        guard budgetMeasured, let consumedBudget else { return self }
        let remaining = ExBudget(
            cpu: declared.cpu -| consumedBudget.cpu, mem: declared.mem -| consumedBudget.mem)
        let isOver = remaining.cpu < 0 || remaining.mem < 0
        return RedeemerResult(
            index: index, passed: passed && !isOver, remainingBudget: remaining, logs: logs,
            error: error ?? (isOver ? .outOfExBudget(remaining) : nil),
            budgetMeasured: budgetMeasured, consumedBudget: consumedBudget,
            declaredUnits: declaredUnits, isFullyMeasured: isFullyMeasured)
    }

    /// This result for the redeemer at `index`.
    func at(_ index: Int, declaring units: ExecutionUnits?) -> RedeemerResult {
        RedeemerResult(
            index: index, passed: passed, remainingBudget: remainingBudget, logs: logs, error: error,
            budgetMeasured: budgetMeasured, consumedBudget: consumedBudget, declaredUnits: units,
            isFullyMeasured: isFullyMeasured)
    }
}

// MARK: — Preparing a script

/// A redeemer's script, found, decoded and applied to its arguments, ready
/// for a ``CEKMachine`` — to run it with an observer, or to run it again
/// with a changed redeemer or datum.
public struct PreparedScript: Sendable {
    public let redeemer: Redeemer
    public let version: PlutusVersion
    /// The script as written, before its arguments are applied.
    public let program: NamedDeBruijnProgram
    /// The script context passed to it.
    public let scriptContext: PlutusData
    /// The script applied to its datum (spending scripts before V3), its
    /// redeemer and its context.
    public let applied: NamedDeBruijnProgram
    /// The cost model for the script's language version.
    public let costModel: CostModel

    /// Whether a run's budget is meaningful: false when the cost model is
    /// a placeholder, in which case the script runs unmetered.
    public var budgetMeasured: Bool { !costModel.isApproximate }

    /// What its redeemer declares, which is what the ledger lets it spend.
    var declaredBudget: ExBudget {
        ExBudget(cpu: redeemer.exUnits?.steps ?? 0, mem: redeemer.exUnits?.mem ?? 0)
    }

    /// A machine to run ``applied`` on: with the ledger's per-transaction
    /// limit when the cost model is real, unmetered when it is a placeholder.
    public func machine() -> CEKMachine {
        CEKMachine(budget: budgetMeasured ? .restricted : .unlimited, costModel: costModel)
    }
}

extension PhaseTwo {
    /// The redeemers of `transaction`, in the order they were written.
    public static func redeemers(of transaction: Transaction) -> [Redeemer] {
        guard let redeemers = transaction.transactionWitnessSet.redeemers else { return [] }
        switch redeemers {
        case .list(let list):
            return list.compactMap { $0 as? Redeemer }
        case .map(let map):
            // The tag and index live in the RedeemerKey — dropping them
            // leaves findScript with nothing to look the script up by.
            return map.dictionary.map { key, value in
                Redeemer(tag: key.tag, index: key.index, data: value.data, exUnits: value.exUnits)
            }
        }
    }

    /// Finds, decodes and applies the script `redeemer` runs.
    public func prepareScript(
        for redeemer: Redeemer,
        transaction: Transaction,
        resolvedInputs: [UTxO]
    ) throws -> PreparedScript {
        var preparation = preparation(
            TransactionIndex(transaction: transaction, resolvedInputs: resolvedInputs))
        return try preparation.prepare(redeemer)
    }
}

/// Prepares the scripts of one transaction. A script that several redeemers
/// run is decoded once, and the part of the script context that all scripts of
/// a Plutus version share is built once.
struct ScriptPreparation {
    let index: TransactionIndex
    let costModels: [PlutusVersion: CostModel]
    let protocolMajorVersion: Int
    let slotTimeline: SlotTimeline?

    private var programs: [Data: Result<NamedDeBruijnProgram, any Error>] = [:]
    private var transactionInfos: [PlutusVersion: Result<PlutusData, any Error>] = [:]

    init(
        index: TransactionIndex, costModels: [PlutusVersion: CostModel],
        protocolMajorVersion: Int, slotTimeline: SlotTimeline?
    ) {
        self.index = index
        self.costModels = costModels
        self.protocolMajorVersion = protocolMajorVersion
        self.slotTimeline = slotTimeline
    }

    /// How many scripts were decoded and transaction infos built.
    var work: (programs: Int, transactionInfos: Int) { (programs.count, transactionInfos.count) }

    mutating func prepare(_ redeemer: Redeemer) throws -> PreparedScript {
        let (hash, bytes, version) = try index.script(for: redeemer)
        let protocolMajorVersion = protocolMajorVersion
        let decoded = programs[hash] ?? Result {
            let program = try FlatDecoder().decode(extractFlatBytes(from: bytes, version: version))
            try checkAvailability(
                of: program, version: version, protocolMajorVersion: protocolMajorVersion)
            return program
        }
        programs[hash] = decoded
        let program = try decoded.get()

        let builder = ScriptContextBuilder(
            protocolMajorVersion: protocolMajorVersion, slotTimeline: slotTimeline)
        let datum = try index.datum(for: redeemer)
        let info = transactionInfos[version] ?? Result {
            try builder.transactionInfo(index, version: version)
        }
        transactionInfos[version] = info
        let scriptContext = try builder.context(
            info: info.get(),
            purpose: index.purpose(
                tag: redeemer.tag, index: redeemer.index, caller: "buildScriptContext"),
            version: version, redeemer: redeemer.data, datum: datum)
        let applied = try apply(
            program, to: redeemer, datum: datum, scriptContext: scriptContext, version: version)

        // Cost the script with the model for its own language version.
        guard let costModel = costModels[version] else {
            throw MachineError.typeError(
                "no cost model available for \(version); the chain's protocol parameters "
                + "carry none for that Plutus version."
            )
        }
        return PreparedScript(
            redeemer: redeemer, version: version, program: program,
            scriptContext: scriptContext, applied: applied, costModel: costModel
        )
    }
}

/// `error` as the result of a script that could not be prepared.
private func preparationError(_ error: any Error) -> MachineError {
    // Anything thrown outside the machine — flat decoding, script lookup,
    // script-context construction — is not an `error` term being evaluated.
    // Reporting it as `.evaluationFailure` hides the real cause behind "the
    // script said no", which is the one thing it does not mean.
    error as? MachineError
        ?? .typeError("script could not be prepared for evaluation: \(error)")
}

// MARK: — Single-script evaluation

private func run(
    _ script: PreparedScript, index: Int, budget: ExBudget
) -> RedeemerResult {
    // An approximate cost model cannot decide budget exhaustion — it
    // reports correct scripts as out of budget. The machine runs unmetered
    // then, and `budgetMeasured` says so.
    var machine = CEKMachine(
        budget: script.budgetMeasured ? budget : .unlimited, costModel: script.costModel)
    let error = machine.failure(running: script.applied, requiringUnit: script.version == .v3)
    return RedeemerResult(index: index, passed: error == nil,
                          remainingBudget: machine.remainingBudget,
                          logs: machine.logs, error: error,
                          budgetMeasured: script.budgetMeasured,
                          consumedBudget: machine.consumedBudget,
                          declaredUnits: script.redeemer.exUnits)
}

// MARK: — Script lookup

/// Locate the Plutus script for a given redeemer by traversing the transaction
/// witness set and reference scripts on resolved UTxOs.
/// - Returns: A tuple of the raw script `Data` (CBOR-wrapped flat bytes) and the `PlutusVersion`.
public func findScript(
    for redeemer: Redeemer,
    in transaction: Transaction,
    resolvedInputs: [UTxO]
) throws -> (Data, PlutusVersion) {
    let script = try TransactionIndex(transaction: transaction, resolvedInputs: resolvedInputs)
        .script(for: redeemer)
    return (script.bytes, script.version)
}

/// The script hash a certificate is witnessed by, or `nil` when it needs a
/// signature instead.
///
/// Only the credential the certificate acts on can be a script; a pool
/// certificate is always key-witnessed. The old registration without a deposit
/// needs no witness at all, while the one that names its deposit does.
func certificateScriptHash(_ certificate: Certificate) -> Data? {
    func scriptHash(of credential: some SwiftCardanoCore.Credential) -> Data? {
        guard case .scriptHash(let hash) = credential.credential else { return nil }
        return hash.payload
    }
    switch certificate {
        case .register(let cert): return scriptHash(of: cert.stakeCredential)
        case .stakeDeregistration(let cert): return scriptHash(of: cert.stakeCredential)
        case .unregister(let cert): return scriptHash(of: cert.stakeCredential)
        case .stakeDelegation(let cert): return scriptHash(of: cert.stakeCredential)
        case .voteDelegate(let cert): return scriptHash(of: cert.stakeCredential)
        case .stakeVoteDelegate(let cert): return scriptHash(of: cert.stakeCredential)
        case .stakeRegisterDelegate(let cert): return scriptHash(of: cert.stakeCredential)
        case .voteRegisterDelegate(let cert): return scriptHash(of: cert.stakeCredential)
        case .stakeVoteRegisterDelegate(let cert): return scriptHash(of: cert.stakeCredential)
        case .registerDRep(let cert): return scriptHash(of: cert.drepCredential)
        case .unRegisterDRep(let cert): return scriptHash(of: cert.drepCredential)
        case .updateDRep(let cert): return scriptHash(of: cert.drepCredential)
        case .authCommitteeHot(let cert): return scriptHash(of: cert.committeeColdCredential)
        case .resignCommitteeCold(let cert): return scriptHash(of: cert.committeeColdCredential)
        case .stakeRegistration, .poolRegistration, .poolRetirement,
             .genesisKeyDelegation, .moveInstantaneousRewards:
            return nil
    }
}

/// The script hash a voter votes with, or `nil` when the voter signs instead.
func voterScriptHash(_ voter: Voter) -> Data? {
    switch voter.credential {
        case .constitutionalCommitteeHotScriptHash(let hash): return hash.payload
        case .drepScriptHash(let hash): return hash.payload
        case .constitutionalCommitteeHotKeyhash, .drepKeyhash, .stakePoolKeyhash: return nil
    }
}

/// The guardrails script a proposal is checked against, when it names one.
func proposalPolicyHash(_ proposal: ProposalProcedure) -> Data? {
    switch proposal.govAction {
        case .parameterChangeAction(let action): return action.policyHash?.payload
        case .treasuryWithdrawalsAction(let action): return action.policyHash?.payload
        case .hardForkInitiationAction, .noConfidence, .updateCommittee,
             .newConstitution, .infoAction:
            return nil
    }
}

// MARK: — CBOR unwrapping

/// Extract the flat-encoded script bytes from a CBOR-wrapped script envelope.
/// `PlutusV*Script.data` is a single CBOR bytestring wrapping the flat bytes.
///
/// - Parameter version: The script's Plutus version. The ledger refuses bytes
///   after the envelope from V3 on, and ignores them before. Without a version
///   they are ignored.
/// - Throws: When the data does not start with a CBOR byte string of a definite
///   length, which is the only form the ledger reads.
public func extractFlatBytes(from scriptData: Data, version: PlutusVersion? = nil) throws -> Data {
    let bytes = scriptData[...]
    guard let first = bytes.first, first >> 5 == 2 else {
        throw MachineError.typeError("the script is not wrapped in a CBOR byte string")
    }
    var contents = bytes.dropFirst()
    let additional = first & 0x1F
    var length = UInt64(additional)
    if additional >= 24 {
        guard additional <= 27 else {
            throw MachineError.typeError("the script's CBOR byte string has no definite length")
        }
        let width = 1 << Int(additional - 24)
        guard contents.count >= width else {
            throw MachineError.typeError("the script's CBOR byte string is cut short")
        }
        length = contents.prefix(width).reduce(0) { $0 << 8 | UInt64($1) }
        contents = contents.dropFirst(width)
    }
    guard length <= UInt64(contents.count) else {
        throw MachineError.typeError("the script's CBOR byte string is cut short")
    }
    guard version != .v3 || length == UInt64(contents.count) else {
        throw MachineError.typeError("the script has bytes after its CBOR byte string")
    }
    return Data(contents.prefix(Int(length)))
}

// MARK: — Script context construction

/// Builds the script context `redeemer`'s script is passed, for its language
/// version.
public func buildScriptContext(
    for redeemer: Redeemer,
    transaction: Transaction,
    resolvedInputs: [UTxO],
    version: PlutusVersion,
    protocolMajorVersion: Int,
    slotTimeline: SlotTimeline?
) throws -> PlutusData {
    let index = TransactionIndex(transaction: transaction, resolvedInputs: resolvedInputs)
    let builder = ScriptContextBuilder(
        protocolMajorVersion: protocolMajorVersion, slotTimeline: slotTimeline
    )
    return try builder.context(
        info: builder.transactionInfo(index, version: version),
        purpose: index.purpose(
            tag: redeemer.tag, index: redeemer.index, caller: "buildScriptContext"),
        version: version, redeemer: redeemer.data, datum: index.datum(for: redeemer))
}

// MARK: — Argument application

/// Applies a script to its arguments: for V3 the script context alone; for
/// V1 and V2 the datum (spending scripts only), the redeemer and the context.
public func applyArguments(
    program: NamedDeBruijnProgram,
    redeemer: Redeemer,
    scriptContext: PlutusData,
    transaction: Transaction,
    resolvedInputs: [UTxO],
    version: PlutusVersion
) throws -> NamedDeBruijnProgram {
    let index = TransactionIndex(transaction: transaction, resolvedInputs: resolvedInputs)
    return try apply(
        program, to: redeemer,
        datum: version == .v3 ? nil : index.datum(for: redeemer),
        scriptContext: scriptContext, version: version)
}

private func apply(
    _ program: NamedDeBruijnProgram, to redeemer: Redeemer, datum: PlutusData?,
    scriptContext: PlutusData, version: PlutusVersion
) throws -> NamedDeBruijnProgram {
    var arguments: [PlutusData] = []
    // A V3 script takes exactly one argument: the ScriptContext. Both the
    // redeemer and (for spending scripts) the datum live inside it. Passing
    // them separately, as V1/V2 require, over-applies the script.
    if version != .v3 {
        if redeemer.tag == .spend {
            guard let datum else {
                throw MachineError.typeError("findDatum: no datum attached to spent UTxO")
            }
            arguments.append(datum)
        }
        arguments.append(redeemer.data)
    }
    arguments.append(scriptContext)
    return NamedDeBruijnProgram(
        version: program.version,
        term: arguments.reduce(program.term) { .apply(function: $0, argument: .constant(.data($1))) })
}
