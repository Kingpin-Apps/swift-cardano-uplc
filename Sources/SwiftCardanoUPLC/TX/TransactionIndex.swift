import Foundation
import SwiftCardanoCore

/// What a redeemer points at.
enum ScriptPurpose {
    case mint(policy: Data)
    case spend(TransactionInput)
    case reward(credential: Data, isScript: Bool)
    case certify(Int, Certificate)
    case vote(Voter)
    case propose(Int, ProposalProcedure)
}

/// The parts of a transaction that redeemers point into, each in the ledger's
/// order, with its scripts, datums and resolved inputs ready to look up.
///
/// Made once for a transaction: a transaction can hold many redeemers, and
/// sorting and hashing it for each would take time in proportion to the square
/// of its size.
struct TransactionIndex: Sendable {
    /// A redeemer's tag and index.
    struct Pointer: Hashable, Sendable {
        let tag: RedeemerTag
        let index: Int
    }

    let transaction: Transaction
    let inputs: [TransactionInput]
    let policies: [Data]
    let withdrawals: [WithdrawalCredential]
    let certificates: [Certificate]
    let voters: [Voter]
    let proposals: [ProposalProcedure]
    /// The redeemers, each pointer once, in the ledger's order.
    let redeemers: [(pointer: Pointer, data: PlutusData)]
    /// Whether a redeemer has no tag, so points at nothing.
    let hasUntaggedRedeemer: Bool

    private let outputs: [TransactionInput: UTxO]
    /// By hash. Held with its error, which is one for the scripts and datums it
    /// concerns and not for the whole transaction.
    private let plutusScripts: Result<[Data: (Data, PlutusVersion)], any Error>
    private let nativeScripts: Result<Set<Data>, any Error>
    /// The witness datums by hash, in the order the ledger keeps them.
    private let witnessDatums: Result<[(hash: Data, datum: PlutusData)], any Error>

    init(transaction: Transaction, resolvedInputs: [UTxO]) {
        let body = transaction.transactionBody
        self.transaction = transaction
        inputs = Self.sorted(body.inputs.asArray)
        policies = (body.mint.map { Array($0.data.keys) } ?? []).map(\.payload)
            .sorted { $0.lexicographicallyPrecedes($1) }
        withdrawals = orderedWithdrawalCredentials(body.withdrawals)
        certificates = body.certificates?.asList ?? []
        voters = orderedVoters(body.votingProcedures)
        proposals = body.proposalProcedures?.elementsOrdered ?? []

        // The ledger keeps redeemers in a map, where the last of several with
        // one pointer stays.
        var data: [Pointer: PlutusData] = [:]
        var hasUntagged = false
        for redeemer in PhaseTwo.redeemers(of: transaction) {
            guard let tag = redeemer.tag else { hasUntagged = true; continue }
            data[Pointer(tag: tag, index: redeemer.index)] = redeemer.data
        }
        hasUntaggedRedeemer = hasUntagged
        redeemers = data.map { ($0.key, $0.value) }.sorted {
            let (left, right) = (redeemerTagOrder($0.pointer.tag), redeemerTagOrder($1.pointer.tag))
            return left != right ? left < right : $0.pointer.index < $1.pointer.index
        }

        outputs = Dictionary(resolvedInputs.map { ($0.input, $0) }, uniquingKeysWith: { first, _ in first })
        plutusScripts = Result { try Self.plutusScripts(in: transaction, resolvedInputs) }
        nativeScripts = Result { try Self.nativeScripts(in: transaction, resolvedInputs) }
        witnessDatums = Result {
            // By the bytes each datum was written in: writing one again can
            // give others, and with them another hash.
            let witnesses = transaction.transactionWitnessSet
            var datums: [Data: PlutusData] = [:]
            for (hash, datum) in zip(try witnesses.plutusDataHashes() ?? [], witnesses.plutusData?.asList ?? []) {
                datums[hash.payload] = datum
            }
            return datums.map { ($0.key, $0.value) }
                .sorted { $0.hash.lexicographicallyPrecedes($1.hash) }
        }
    }

    /// Transaction inputs in the ledger's order: by transaction id, then index.
    static func sorted(_ inputs: [TransactionInput]) -> [TransactionInput] {
        inputs.sorted {
            if $0.transactionId.payload != $1.transactionId.payload {
                return $0.transactionId.payload.lexicographicallyPrecedes($1.transactionId.payload)
            }
            return $0.index < $1.index
        }
    }

    func resolve(_ input: TransactionInput) -> UTxO? { outputs[input] }

    func datums() throws -> [(hash: Data, datum: PlutusData)] { try witnessDatums.get() }

    // MARK: — Purposes

    /// What the redeemer with this tag and index points at.
    /// - Throws: A message that starts with `caller`, when it points at nothing.
    func purpose(tag: RedeemerTag?, index: Int, caller: String) throws -> ScriptPurpose {
        func item<T>(_ items: [T], _ name: String) throws -> T {
            guard items.indices.contains(index) else {
                throw MachineError.typeError("\(caller): \(name) redeemer index \(index) out of range")
            }
            return items[index]
        }
        switch tag {
        case .spend:
            return .spend(try item(inputs, "spend"))
        case .mint:
            guard transaction.transactionBody.mint != nil else {
                throw MachineError.typeError("\(caller): mint redeemer but no mint field in tx body")
            }
            return .mint(policy: try item(policies, "mint"))
        case .reward:
            let withdrawal = try item(withdrawals, "reward")
            return .reward(credential: withdrawal.hash, isScript: withdrawal.isScript)
        case .cert:
            return .certify(index, try item(certificates, "certificate"))
        case .voting:
            return .vote(try item(voters, "vote"))
        case .proposing:
            return .propose(index, try item(proposals, "proposal"))
        case .none:
            throw MachineError.typeError("\(caller): redeemer has no purpose tag")
        }
    }

    // MARK: — Scripts

    /// The script a redeemer runs, with its hash.
    func script(for redeemer: Redeemer) throws -> (hash: Data, bytes: Data, version: PlutusVersion) {
        let purpose = try purpose(tag: redeemer.tag, index: redeemer.index, caller: "findScript")
        guard let hash = try scriptHash(of: purpose) else {
            switch purpose {
            case .spend:
                throw MachineError.typeError("findScript: spent input address is not a script address")
            case .propose:
                throw MachineError.typeError(
                    "findScript: proposal \(redeemer.index) names no guardrails script, so no "
                    + "script runs for it")
            default:
                throw MachineError.typeError(
                    "findScript: the redeemer points at something that needs a signature, or no "
                    + "witness, rather than a script")
            }
        }
        guard let (bytes, version) = try plutusScripts.get()[hash] else {
            throw MachineError.typeError("findScript: no script found matching hash \(hexadecimal(hash))")
        }
        return (hash, bytes, version)
    }

    /// The script that must allow `purpose`, or `nil` when none has to.
    private func scriptHash(of purpose: ScriptPurpose) throws -> Data? {
        switch purpose {
        case .spend(let input):
            guard let output = resolve(input) else {
                throw MachineError.typeError("findScript: could not resolve input for spend redeemer")
            }
            guard case .scriptHash(let hash) = output.output.address.paymentPart else { return nil }
            return hash.payload
        case .mint(let policy): return policy
        case .reward(let credential, let isScript): return isScript ? credential : nil
        case .certify(_, let certificate): return certificateScriptHash(certificate)
        case .vote(let voter): return voterScriptHash(voter)
        case .propose(_, let proposal): return proposalPolicyHash(proposal)
        }
    }

    /// The scripts the transaction must run but has no redeemer for. Inputs
    /// that were not resolved are left out: what locks them is not known.
    func missingRedeemers() throws -> [MissingRedeemer] {
        let present = Set(redeemers.map(\.pointer))
        let native = try nativeScripts.get()
        let counts: [(RedeemerTag, Int)] = [
            (.spend, inputs.count), (.mint, policies.count), (.cert, certificates.count),
            (.reward, withdrawals.count), (.voting, voters.count), (.proposing, proposals.count),
        ]
        var missing: [MissingRedeemer] = []
        for (tag, count) in counts {
            for index in 0..<count where !present.contains(Pointer(tag: tag, index: index)) {
                let purpose = try purpose(tag: tag, index: index, caller: "missingRedeemers")
                if case .spend(let input) = purpose, resolve(input) == nil { continue }
                guard let hash = try scriptHash(of: purpose), !native.contains(hash) else { continue }
                missing.append(MissingRedeemer(tag: tag, index: index, scriptHash: hash))
            }
        }
        return missing
    }

    private static func plutusScripts(
        in transaction: Transaction, _ resolvedInputs: [UTxO]
    ) throws -> [Data: (Data, PlutusVersion)] {
        let witnesses = transaction.transactionWitnessSet
        var scripts: [ScriptType] = []
        scripts += (witnesses.plutusV1Script?.asList ?? []).map { .plutusV1Script($0) }
        scripts += (witnesses.plutusV2Script?.asList ?? []).map { .plutusV2Script($0) }
        scripts += (witnesses.plutusV3Script?.asList ?? []).map { .plutusV3Script($0) }
        scripts += resolvedInputs.compactMap(\.output.script)

        var result: [Data: (Data, PlutusVersion)] = [:]
        for script in scripts {
            let contents: (Data, PlutusVersion)
            switch script {
            case .plutusV1Script(let script): contents = (script.data, .v1)
            case .plutusV2Script(let script): contents = (script.data, .v2)
            case .plutusV3Script(let script): contents = (script.data, .v3)
            case .nativeScript: continue
            }
            result[try plutusScriptHash(script: script).payload] = contents
        }
        return result
    }

    private static func nativeScripts(
        in transaction: Transaction, _ resolvedInputs: [UTxO]
    ) throws -> Set<Data> {
        var hashes: Set<Data> = []
        for script in transaction.transactionWitnessSet.nativeScripts?.asList ?? [] {
            hashes.insert(try script.scriptHash().payload)
        }
        for case .nativeScript(let script)? in resolvedInputs.map(\.output.script) {
            hashes.insert(try script.scriptHash().payload)
        }
        return hashes
    }

    // MARK: — Datums

    /// The datum of the output a redeemer spends, or `nil` when it has none.
    /// - Throws: When it names a datum by hash and the transaction lacks it.
    func datum(for redeemer: Redeemer) throws -> PlutusData? {
        guard case .spend(let input) = try purpose(
            tag: redeemer.tag, index: redeemer.index, caller: "findDatum") else { return nil }
        guard let output = resolve(input)?.output else {
            throw MachineError.typeError("findDatum: could not resolve spent input")
        }
        let hash: Data
        switch output.datumOption?.datum {
        case .data(let datum): return datum
        case .datumHash(let datumHash): hash = datumHash.payload
        case nil:
            guard let datumHash = output.datumHash else { return nil }
            hash = datumHash.payload
        }
        guard let datum = try datums().first(where: { $0.hash == hash })?.datum else {
            throw MachineError.typeError("findDatum: datum hash \(hexadecimal(hash)) not found in witness set")
        }
        return datum
    }
}

private func hexadecimal(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

/// A redeemer tag's place in the ledger's ordering, which is the number it
/// carries on the wire.
private func redeemerTagOrder(_ tag: RedeemerTag) -> Int {
    switch tag {
    case .spend: return 0
    case .mint: return 1
    case .cert: return 2
    case .reward: return 3
    case .voting: return 4
    case .proposing: return 5
    }
}
