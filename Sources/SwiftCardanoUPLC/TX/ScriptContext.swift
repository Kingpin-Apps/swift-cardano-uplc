import BigInt
import Foundation
import OrderedCollections
import SwiftCardanoCore
import SwiftNaCl

/// Raised when a script context cannot be built.
public enum ScriptContextError: Error, Sendable, Equatable {
    /// The Plutus version's context structure is not implemented.
    case unsupportedVersion(String)
    /// The transaction uses a feature this builder cannot encode faithfully.
    ///
    /// Raised rather than silently emitting an empty or approximate field: a
    /// context that is subtly wrong makes a correct script look broken, which
    /// is far harder to diagnose than an explicit refusal.
    case unsupportedFeature(String)
}

/// Builds the `ScriptContext` PlutusData argument passed to each validator script.
/// Version-sensitive: V1 (Alonzo), V2 (Babbage/Vasil), V3 (Conway).
public struct ScriptContextBuilder: Sendable {
    /// The protocol version the transaction is validated under.
    ///
    /// One field depends on it: a stake registration's deposit was dropped from
    /// the script context by a bug in the Conway bootstrap (major version 9),
    /// and because transactions relying on that reached mainnet the ledger
    /// keeps the behaviour for that version forever. From version 10 on the
    /// deposit is visible.
    public let protocolMajorVersion: Int

    /// How to turn a slot into the POSIX time a script sees.
    ///
    /// Needed only for a transaction that has a validity interval — which is most
    /// of them. Without one, such a transaction is refused rather than handed the
    /// unbounded interval.
    public let slotTimeline: SlotTimeline?

    public init(protocolMajorVersion: Int = 10, slotTimeline: SlotTimeline? = nil) {
        self.protocolMajorVersion = protocolMajorVersion
        self.slotTimeline = slotTimeline
    }

    /// Build ScriptContext for a spending script.
    public func spendingContext(
        transaction: Transaction,
        spentInput: TransactionInput,
        resolvedInputs: [UTxO],
        version: PlutusVersion = .v2
    ) throws -> PlutusData {
        try context(transaction, resolvedInputs, .spend(spentInput), version)
    }

    /// Build ScriptContext for a minting script.
    public func mintingContext(
        transaction: Transaction,
        resolvedInputs: [UTxO],
        policyId: Data,
        version: PlutusVersion = .v2
    ) throws -> PlutusData {
        try context(transaction, resolvedInputs, .mint(policy: policyId), version)
    }

    /// Build ScriptContext for a reward-withdrawal script (V1/V2).
    public func rewardingContext(
        transaction: Transaction,
        resolvedInputs: [UTxO],
        stakeCredentialHash: Data,
        isScript: Bool = true,
        version: PlutusVersion = .v2
    ) throws -> PlutusData {
        try context(
            transaction, resolvedInputs,
            .reward(credential: stakeCredentialHash, isScript: isScript), version)
    }

    /// Build ScriptContext for a certificate script (V1/V2).
    public func certifyingContext(
        transaction: Transaction,
        resolvedInputs: [UTxO],
        certificateIndex: Int,
        version: PlutusVersion = .v2
    ) throws -> PlutusData {
        let certificates = transaction.transactionBody.certificates?.asList ?? []
        guard certificateIndex < certificates.count else {
            throw ScriptContextError.unsupportedFeature(
                "Certificate index \(certificateIndex) is out of range for the transaction's "
                + "\(certificates.count) certificate(s)."
            )
        }
        return try context(
            transaction, resolvedInputs,
            .certify(certificateIndex, certificates[certificateIndex]), version)
    }

    /// Builds the context of one script on its own.
    private func context(
        _ transaction: Transaction, _ resolvedInputs: [UTxO], _ purpose: ScriptPurpose,
        _ version: PlutusVersion, redeemer: PlutusData? = nil, datum: PlutusData? = nil
    ) throws -> PlutusData {
        guard version != .v3 || redeemer != nil else {
            throw ScriptContextError.unsupportedVersion(
                "A PlutusV3 script context holds the redeemer: use the methods for V3.")
        }
        let index = TransactionIndex(transaction: transaction, resolvedInputs: resolvedInputs)
        return try context(
            info: transactionInfo(index, version: version), purpose: purpose, version: version,
            redeemer: redeemer ?? .array([]), datum: datum)
    }

    /// The script context for `purpose` around `info`, the transaction info for
    /// the same Plutus version. Only V3 has the redeemer and datum in it.
    func context(
        info: PlutusData, purpose: ScriptPurpose, version: PlutusVersion,
        redeemer: PlutusData, datum: PlutusData?
    ) throws -> PlutusData {
        guard version == .v3 else {
            return constr(0, [info, try purposeDataV1V2(purpose)])
        }
        let scriptInfo: PlutusData
        if case .spend(let input) = purpose {
            scriptInfo = constr(1, [try outputReferenceV3(input), maybeData(datum)])
        } else {
            scriptInfo = try purposeDataV3(purpose, protocolMajorVersion: protocolMajorVersion)
        }
        return constr(0, [info, redeemer, scriptInfo])
    }

    /// The `TxInfo` that every script of `version` in the transaction sees.
    func transactionInfo(_ index: TransactionIndex, version: PlutusVersion) throws -> PlutusData {
        switch version {
        case .v1, .v2:
            return try buildTxInfo(index, version: version, slotTimeline: slotTimeline)
        case .v3:
            return try buildTxInfoV3(
                index, protocolMajorVersion: protocolMajorVersion, slotTimeline: slotTimeline)
        }
    }

    // MARK: - PlutusV3

    /// Build the PlutusV3 `ScriptContext` for a spending script.
    ///
    /// `ScriptContext = Constr 0 [TxInfo, Redeemer, ScriptInfo]`, where the
    /// spending `ScriptInfo` carries the output reference *and* the datum —
    /// which is why a V3 script takes a single argument instead of three.
    public func spendingContextV3(
        transaction: Transaction,
        spentInput: TransactionInput,
        resolvedInputs: [UTxO],
        redeemer: PlutusData,
        datum: PlutusData?
    ) throws -> PlutusData {
        try context(
            transaction, resolvedInputs, .spend(spentInput), .v3, redeemer: redeemer, datum: datum)
    }

    /// Build the PlutusV3 `ScriptContext` for a reward-withdrawal script.
    ///
    /// V3's `ScriptInfo` names this purpose `Withdrawing` and keys it by the
    /// bare `Credential`, where V1/V2 wrap it in `StakingHash`.
    public func rewardingContextV3(
        transaction: Transaction,
        resolvedInputs: [UTxO],
        stakeCredentialHash: Data,
        isScript: Bool = true,
        redeemer: PlutusData
    ) throws -> PlutusData {
        try context(
            transaction, resolvedInputs,
            .reward(credential: stakeCredentialHash, isScript: isScript), .v3, redeemer: redeemer)
    }

    /// Build the PlutusV3 `ScriptContext` for a certificate script.
    ///
    /// `Publishing` is the only purpose besides `Proposing` that carries an
    /// index: two certificates in one transaction can be identical once the
    /// ledger has dropped their anchors, so the index is what tells the script
    /// which of them it is being asked about.
    public func certifyingContextV3(
        transaction: Transaction,
        resolvedInputs: [UTxO],
        certificateIndex: Int,
        redeemer: PlutusData
    ) throws -> PlutusData {
        let certificates = transaction.transactionBody.certificates?.asList ?? []
        guard certificateIndex < certificates.count else {
            throw ScriptContextError.unsupportedFeature(
                "Certificate index \(certificateIndex) is out of range for the transaction's "
                + "\(certificates.count) certificate(s)."
            )
        }
        return try context(
            transaction, resolvedInputs,
            .certify(certificateIndex, certificates[certificateIndex]), .v3, redeemer: redeemer)
    }

    /// Build the PlutusV3 `ScriptContext` for a voting script.
    public func votingContextV3(
        transaction: Transaction,
        resolvedInputs: [UTxO],
        voterIndex: Int,
        redeemer: PlutusData
    ) throws -> PlutusData {
        let voters = orderedVoters(transaction.transactionBody.votingProcedures)
        guard voterIndex < voters.count else {
            throw ScriptContextError.unsupportedFeature(
                "Voter index \(voterIndex) is out of range for the transaction's "
                + "\(voters.count) voter(s)."
            )
        }
        return try context(
            transaction, resolvedInputs, .vote(voters[voterIndex]), .v3, redeemer: redeemer)
    }

    /// Build the PlutusV3 `ScriptContext` for a proposing script — the
    /// guardrails script named by the constitution.
    public func proposingContextV3(
        transaction: Transaction,
        resolvedInputs: [UTxO],
        proposalIndex: Int,
        redeemer: PlutusData
    ) throws -> PlutusData {
        let proposals = transaction.transactionBody.proposalProcedures?.elementsOrdered ?? []
        guard proposalIndex < proposals.count else {
            throw ScriptContextError.unsupportedFeature(
                "Proposal index \(proposalIndex) is out of range for the transaction's "
                + "\(proposals.count) proposal(s)."
            )
        }
        return try context(
            transaction, resolvedInputs,
            .propose(proposalIndex, proposals[proposalIndex]), .v3, redeemer: redeemer)
    }

    /// Build the PlutusV3 `ScriptContext` for a minting script.
    public func mintingContextV3(
        transaction: Transaction,
        resolvedInputs: [UTxO],
        policyId: Data,
        redeemer: PlutusData
    ) throws -> PlutusData {
        try context(
            transaction, resolvedInputs, .mint(policy: policyId), .v3, redeemer: redeemer)
    }
}

// MARK: — Script purposes

/// `ScriptPurpose` for V1 and V2: Minting, Spending, Rewarding, Certifying.
///
/// `Spending` wraps a `TxOutRef` whose transaction id is itself wrapped in
/// `Constr 0`, `Rewarding` a credential in `StakingHash`. `Certifying` carries
/// no index, because none of the certificates these versions can describe has
/// an anchor that would make two of them look alike.
private func purposeDataV1V2(_ purpose: ScriptPurpose) throws -> PlutusData {
    switch purpose {
    case .mint(let policy):
        return constr(0, [.bytes(try Bytes(from: policy))])
    case .spend(let input):
        return constr(1, [try outputReferenceV1V2(input)])
    case .reward(let credential, let isScript):
        return constr(2, [constr(0, [try credentialData(hash: credential, isScript: isScript)])])
    case .certify(_, let certificate):
        return constr(3, [try certificateDataV1V2(certificate)])
    case .vote, .propose:
        throw ScriptContextError.unsupportedFeature(
            "Voting and proposing are Conway purposes with no PlutusV1 or V2 representation; the "
            + "ledger rejects a transaction that uses one alongside a V1 or V2 script.")
    }
}

/// `ScriptPurpose` for V3.
///
/// It names withdrawals by the bare `Credential`. Certificates and proposals
/// carry their index: two certificates in one transaction can be identical once
/// the ledger has dropped their anchors, so the index tells them apart.
private func purposeDataV3(
    _ purpose: ScriptPurpose, protocolMajorVersion: Int
) throws -> PlutusData {
    switch purpose {
    case .mint(let policy):
        return constr(0, [.bytes(try Bytes(from: policy))])
    case .spend(let input):
        return constr(1, [try outputReferenceV3(input)])
    case .reward(let credential, let isScript):
        return constr(2, [try credentialData(hash: credential, isScript: isScript)])
    case .certify(let index, let certificate):
        return constr(3, [
            integerData(index),
            try certificateDataV3(certificate, protocolMajorVersion: protocolMajorVersion),
        ])
    case .vote(let voter):
        return constr(4, [try voterData(voter)])
    case .propose(let index, let proposal):
        return constr(5, [
            integerData(index),
            try proposalProcedureData(proposal, protocolMajorVersion: protocolMajorVersion),
        ])
    }
}

// MARK: — TxInfo construction

private func buildTxInfo(
    _ index: TransactionIndex,
    version: PlutusVersion,
    slotTimeline: SlotTimeline?
) throws -> PlutusData {
    let body = index.transaction.transactionBody
    try checkConwayFieldsUnused(body)

    // Inputs — resolved UTxOs in Plutus canonical order (sorted by txId bytes then index).
    // An input that cannot be resolved is an error: dropping it hands the
    // script a transaction that spends less than it really does.
    let inputs = dataList(
        try resolvedInputsData(index.inputs, in: index, version: version)
    )

    // Reference inputs. V1 has no field for them, but the ledger still refuses
    // the ones that V1 could not describe.
    let referenceInputs = try resolvedInputsData(
        TransactionIndex.sorted(body.referenceInputs?.asList ?? []), in: index, version: version)
    let refInputs = dataList(version == .v1 ? [] : referenceInputs)

    // Outputs — in declaration order
    let outputs = dataList(try body.outputs.map { try txOutData($0, version: version) })

    // Fee as a lovelace-only Value: Map { b"" => Map { b"" => fee } }
    let fee = valueDataFromCoin(body.fee)

    // Mint, which in V1 and V2 always carries a zero-lovelace entry.
    let mint = mintValueData(body.mint, version: version)

    // DCert — in the order the transaction lists them.
    let dcert = dataList(try (body.certificates?.asList ?? []).map { try certificateDataV1V2($0) })

    // Withdrawals, keyed by `StakingCredential` — a list of pairs in V1 and a map
    // in V2, in Plutus's credential order rather than the ledger's.
    let wdrl = try withdrawalsDataV1V2(index.withdrawals, version: version)

    let validRange = try validityRangeData(
        validityStart: body.validityStart, ttl: body.ttl, slotTimeline: slotTimeline
    )

    let signatories = try signatoriesData(body)

    // Datums from the witness set, ordered by hash — a list of pairs in V1.
    let datums = try buildDatumsMap(index, version: version)

    // Redeemers: `Map ScriptPurpose Redeemer`. V1 has no such field.
    let redeemers: PlutusData = version == .v1
        ? .map([:])
        : try redeemersMap(index) { try purposeDataV1V2($0) }

    // TxId
    let txId = PlutusData.constructor(Constr(tag: 0, fields: [
        .bytes(try Bytes(from: body.id.payload))
    ]))

    switch version {
    case .v1:
        return .constructor(Constr(tag: 0, fields: [
            inputs, outputs, fee, mint, dcert, wdrl, validRange, signatories, datums, txId
        ]))
    case .v2:
        return .constructor(Constr(tag: 0, fields: [
            inputs, refInputs, outputs, fee, mint, dcert, wdrl, validRange, signatories, redeemers, datums, txId
        ]))
    case .v3:
        // V3 does not share this structure at all — it is built by
        // `buildTxInfoV3`. Reaching here means a caller routed a V3 script
        // through the V1/V2 path.
        throw ScriptContextError.unsupportedVersion(
            "PlutusV3 transaction info is built by buildTxInfoV3, not the V1/V2 path."
        )
    }
}

// MARK: — PlutusV3 TxInfo

/// Build the PlutusV3 `TxInfo`: a 16-field record.
///
/// Field order (from the ledger's V3 script context):
///   inputs, reference_inputs, outputs, fee, mint, certificates, withdrawals,
///   validity_range, extra_signatories, redeemers, datums, id, votes,
///   proposal_procedures, current_treasury_amount, treasury_donation
///
/// Differences from V1/V2 that are easy to get wrong:
///   - `fee` is a bare Integer, not a Value
///   - `id` is a raw ByteString, not `Constr 0 [ByteString]`
///   - an `OutputReference`'s transaction id is likewise raw bytes
///   - `mint` never contains a lovelace entry
private func buildTxInfoV3(
    _ index: TransactionIndex,
    protocolMajorVersion: Int,
    slotTimeline: SlotTimeline?
) throws -> PlutusData {
    let body = index.transaction.transactionBody

    let inputs = dataList(
        try resolvedInputsData(index.inputs, in: index, version: .v3)
    )
    let referenceInputs = dataList(
        try resolvedInputsData(
            TransactionIndex.sorted(body.referenceInputs?.asList ?? []), in: index, version: .v3)
    )

    let outputs = dataList(try body.outputs.map { try txOutData($0, version: .v3) })

    // Lovelace is a bare integer in V3, not a Value.
    let fee = integerData(body.fee)

    let mint = mintValueData(body.mint, version: .v3)

    // Certificates keep the order the transaction lists them in — a
    // certificate redeemer's index counts through that same order.
    let certificates = dataList(
        try index.certificates.map {
            try certificateDataV3($0, protocolMajorVersion: protocolMajorVersion)
        }
    )
    let withdrawals = try withdrawalsDataV3(index.withdrawals)
    let validRange = try validityRangeData(
        validityStart: body.validityStart, ttl: body.ttl, slotTimeline: slotTimeline
    )

    let signatories = try signatoriesData(body)

    let redeemers = try redeemersMap(index) {
        try purposeDataV3($0, protocolMajorVersion: protocolMajorVersion)
    }
    let datums = try buildDatumsMap(index, version: .v3)

    // Raw bytes in V3, not Constr 0 [bytes].
    let txId = PlutusData.bytes(try Bytes(from: body.id.payload))

    let votes = try votesData(body.votingProcedures)
    let proposals = dataList(
        try index.proposals.map {
            try proposalProcedureData($0, protocolMajorVersion: protocolMajorVersion)
        }
    )
    let treasuryAmount = maybeData(body.currentTreasuryAmount.map { integerData($0) })
    // A donation of zero is the same as no donation, and the ledger shows it as
    // `None` rather than `Some 0`.
    let donated = body.treasuryDonation?.value ?? 0
    let treasuryDonation = maybeData(donated == 0 ? nil : integerData(donated))

    return .constructor(Constr(tag: 0, fields: [
        inputs, referenceInputs, outputs, fee, mint, certificates, withdrawals,
        validRange, signatories, redeemers, datums, txId, votes, proposals,
        treasuryAmount, treasuryDonation,
    ]))
}

/// Refuses a transaction that uses what only V3 scripts can be shown. The
/// ledger does not run V1 or V2 scripts in one.
private func checkConwayFieldsUnused(_ body: TransactionBody) throws {
    let used = [
        ("voting procedures", !(body.votingProcedures?.voters.isEmpty ?? true)),
        ("proposal procedures", !(body.proposalProcedures?.elementsOrdered.isEmpty ?? true)),
        ("a current treasury value", body.currentTreasuryAmount != nil),
        ("a treasury donation", (body.treasuryDonation?.value ?? 0) != 0),
    ].filter(\.1).map(\.0)
    guard used.isEmpty else {
        throw ScriptContextError.unsupportedFeature(
            "The transaction has \(used.joined(separator: " and ")), which PlutusV1 and V2 scripts "
            + "cannot be shown, so the ledger does not run them in it.")
    }
}

/// The required signers, which the ledger keeps as a set ordered by hash.
private func signatoriesData(_ body: TransactionBody) throws -> PlutusData {
    dataList(
        try Set((body.requiredSigners?.asList ?? []).map(\.payload))
            .sorted { $0.lexicographicallyPrecedes($1) }
            .map { .bytes(try Bytes(from: $0)) })
}

/// Transaction inputs as `TxInInfo` values, in the order given.
///
/// An input that is not in the resolved set is an error rather than an
/// omission: a script handed a shorter input list sees a different
/// transaction from the one being validated.
private func resolvedInputsData(
    _ inputs: [TransactionInput], in index: TransactionIndex, version: PlutusVersion
) throws -> [PlutusData] {
    try inputs.map { input in
        guard let utxo = index.resolve(input) else {
            throw ScriptContextError.unsupportedFeature(
                "Input \(input.transactionId.payload.hexString)#\(input.index) is not in the "
                + "resolved UTxO set, so the script context would be missing it."
            )
        }
        let reference = version == .v3 ? try outputReferenceV3(input) : try outputReferenceV1V2(input)
        return constr(0, [reference, try txOutData(utxo.output, version: version)])
    }
}

/// `withdrawals: Map StakingCredential Integer` for V1/V2.
///
/// V1/V2 wrap the credential in `StakingHash`; V3 keys the map by the bare
/// `Credential` instead.
/// `withdrawals` for V1 and V2, keyed by `StakingCredential`.
///
/// Two things differ from V3 and from each other. V1 holds these as a *list of
/// pairs* and V2 as a map — `txInfoWdrl` changed type between the two. And the
/// order is Plutus's rather than the ledger's: the ledger writes a script
/// credential before a key one, while Plutus's own `Credential` declares
/// `PubKeyCredential` first, so a V1 or V2 script sees them the other way round.
/// A reward redeemer's *index* still counts in the ledger's order, because that is
/// what the redeemer pointer is resolved against — so the two orders coexist in
/// one context.
private func withdrawalsDataV1V2(
    _ withdrawals: [WithdrawalCredential],
    version: PlutusVersion
) throws -> PlutusData {
    let entries = withdrawals.sorted { lhs, rhs in
        if lhs.isScript != rhs.isScript { return !lhs.isScript }
        return lhs.hash.lexicographicallyPrecedes(rhs.hash)
    }
    var pairs: [(key: PlutusData, value: PlutusData)] = []
    for entry in entries {
        let credential = try credentialData(hash: entry.hash, isScript: entry.isScript)
        pairs.append((constr(0, [credential]), integerData(entry.amount)))
    }
    if version == .v1 {
        return dataList(pairs.map { constr(0, [$0.key, $0.value]) })
    }
    var map = OrderedDictionary<PlutusData, PlutusData>()
    for pair in pairs { map[pair.key] = pair.value }
    return map.isEmpty ? .map([:]) : .map(MapPairs(map))
}

/// `redeemers: Map ScriptPurpose Redeemer`.
///
/// One pair for each redeemer, also when two purposes look the same to the
/// script. The order is the ledger's, which keys its redeemers by *its* purpose
/// type and not by Plutus's: spend, then mint, then certificate, then
/// withdrawal, then vote, then proposal, and within each by index.
private func redeemersMap(
    _ index: TransactionIndex, purposeData: (ScriptPurpose) throws -> PlutusData
) throws -> PlutusData {
    guard !index.hasUntaggedRedeemer else {
        throw ScriptContextError.unsupportedFeature(
            "A redeemer without a purpose tag cannot be placed in the script context.")
    }
    var map = MapPairs<PlutusData, PlutusData>()
    for (pointer, data) in index.redeemers {
        let purpose = try index.purpose(
            tag: pointer.tag, index: pointer.index, caller: "buildScriptContext")
        map.append(key: try purposeData(purpose), value: data)
    }
    return .map(map)
}

/// `TxOutRef` for V1 and V2, whose transaction id is wrapped in `Constr 0`.
private func outputReferenceV1V2(_ input: TransactionInput) throws -> PlutusData {
    constr(0, [
        constr(0, [.bytes(try Bytes(from: input.transactionId.payload))]),
        integerData(input.index),
    ])
}

/// `OutputReference { transaction_id: ByteString, output_index: Int }`.
/// The transaction id is raw bytes in V3 — V1/V2 wrap it in `Constr 0`.
private func outputReferenceV3(_ input: TransactionInput) throws -> PlutusData {
    .constructor(Constr(tag: 0, fields: [
        .bytes(try Bytes(from: input.transactionId.payload)),
        integerData(input.index),
    ]))
}

/// A `Data` list in the ledger's canonical form.
///
/// Plutus encodes a `Data` list — and a constructor's fields — as an
/// *indefinite-length* CBOR array when it is non-empty, and as a definite
/// empty array otherwise. Building lists the definite way produces a value
/// that serialises differently from the one the ledger would hand the script,
/// and that compares unequal to a list decoded from a datum.
func dataList(_ items: [PlutusData]) -> PlutusData {
    items.isEmpty ? .array([]) : .indefiniteArray(IndefiniteList(items))
}

/// A withdrawal's reward credential, in the ledger's order.
///
/// A reward address is a one-byte header followed by the credential; bit 4 of
/// the header is set when that credential is a script. The ledger orders
/// reward accounts by credential, and its `Credential` places script hashes
/// *before* key hashes — a redeemer's `reward` index counts through this same
/// order, so every consumer has to agree on it.
struct WithdrawalCredential: Sendable {
    let isScript: Bool
    let hash: Data
    let amount: Coin
}

func orderedWithdrawalCredentials(_ withdrawals: Withdrawals?) -> [WithdrawalCredential] {
    guard let withdrawals else { return [] }
    var entries: [WithdrawalCredential] = []
    for (rewardAccount, coin) in withdrawals.data {
        guard let header = rewardAccount.first else { continue }
        entries.append(WithdrawalCredential(
            isScript: (header & 0x10) != 0,
            hash: Data(rewardAccount.dropFirst()),
            amount: coin
        ))
    }
    return entries.sorted {
        if $0.isScript != $1.isScript { return $0.isScript }
        return $0.hash.lexicographicallyPrecedes($1.hash)
    }
}

/// A Plutus integer holding `value` exactly. A value that fits `Int64` is held
/// as `.int`, as before; a larger one (a `Coin` or ratio part above
/// `Int64.max`, which the ledger allows) as a bignum, rather than trapping.
func integerData<T: BinaryInteger>(_ value: T) -> PlutusData {
    if let small = Int64(exactly: value) { return .bigInt(.int(small)) }
    return .bigInt(BigInteger(bigInt: BigInt(value)))
}

/// A Plutus constructor, spelled out once so the encoders below read as the
/// shapes they are building rather than as `Constr` bookkeeping.
func constr(_ tag: UInt64, _ fields: [PlutusData]) -> PlutusData {
    .constructor(Constr(tag: tag, fields: fields))
}

/// `Credential` — `VerificationKey` is constructor 0, `Script` is 1.
func credentialData(hash: Data, isScript: Bool) throws -> PlutusData {
    constr(isScript ? 1 : 0, [.bytes(try Bytes(from: hash))])
}

func credentialData(_ credential: some SwiftCardanoCore.Credential) throws -> PlutusData {
    switch credential.credential {
        case .verificationKeyHash(let hash):
            return try credentialData(hash: hash.payload, isScript: false)
        case .scriptHash(let hash):
            return try credentialData(hash: hash.payload, isScript: true)
    }
}

/// `withdrawals: Pairs<Credential, Lovelace>` for V3.
private func withdrawalsDataV3(_ entries: [WithdrawalCredential]) throws -> PlutusData {
    guard !entries.isEmpty else { return .map([:]) }
    var map = OrderedDictionary<PlutusData, PlutusData>()
    for entry in entries {
        map[try credentialData(hash: entry.hash, isScript: entry.isScript)] =
            integerData(entry.amount)
    }
    return .map(MapPairs(map))
}

/// The transaction's voters, in the ledger's order. A vote redeemer's index
/// counts through this same order.
func orderedVoters(_ procedures: VotingProcedures?) -> [Voter] {
    guard let procedures else { return [] }
    return procedures.voters.sorted { lhs, rhs in
        let (lhsKey, rhsKey) = (voterSortKey(lhs), voterSortKey(rhs))
        if lhsKey.role != rhsKey.role { return lhsKey.role < rhsKey.role }
        if lhsKey.isKey != rhsKey.isKey { return !lhsKey.isKey }
        return lhsKey.hash.lexicographicallyPrecedes(rhsKey.hash)
    }
}

/// `Option<a>` — `Some` is constructor 0, `None` is constructor 1.
func maybeData(_ value: PlutusData?) -> PlutusData {
    guard let value else { return .constructor(Constr(tag: 1, fields: [])) }
    return .constructor(Constr(tag: 0, fields: [value]))
}

// MARK: — TxInInfo / TxOut helpers

/// Encode a `TransactionOutput` as TxOut PlutusData.
///
/// - V1: `Constr(0, [address, value, Maybe DatumHash])`
/// - V2/V3: `Constr(0, [address, value, OutputDatum, Maybe ScriptHash])`
private func txOutData(_ output: TransactionOutput, version: PlutusVersion) throws -> PlutusData {
    guard output.address.byronAddress == nil else {
        throw ScriptContextError.unsupportedFeature(
            "A Byron address has no Plutus representation, so the ledger runs no script in a "
            + "transaction with an input or output at one.")
    }
    if version == .v1, case .data = output.datumOption?.datum {
        throw ScriptContextError.unsupportedFeature(
            "PlutusV1 cannot be shown an inline datum, so the ledger runs no V1 script in a "
            + "transaction with one in its inputs or outputs.")
    }
    let addr  = try addressData(output.address)
    let value = valueData(output.amount)

    switch version {
    case .v1:
        let maybeDatumHash = outputMaybeDatumHashV1(output)
        return .constructor(Constr(tag: 0, fields: [addr, value, maybeDatumHash]))
    case .v2, .v3:
        let outputDatum    = outputDatumV2(output)
        let maybeRefScript = try outputMaybeRefScript(output)
        return .constructor(Constr(tag: 0, fields: [addr, value, outputDatum, maybeRefScript]))
    }
}

/// V1 datum field: `Maybe DatumHash` — `Nothing = Constr(1,[])`, `Just h = Constr(0,[h])`
private func outputMaybeDatumHashV1(_ output: TransactionOutput) -> PlutusData {
    if case .datumHash(let dh) = output.datumOption?.datum {
        return .constructor(Constr(tag: 0, fields: [.bytes(.byteString(ByteString(bytes: dh.payload)))]))
    }
    if let dh = output.datumHash {
        return .constructor(Constr(tag: 0, fields: [.bytes(.byteString(ByteString(bytes: dh.payload)))]))
    }
    return .constructor(Constr(tag: 1, fields: []))  // Nothing
}

/// V2 datum field: `NoOutputDatum(0)`, `OutputDatumHash(1,[h])`, `OutputDatum(2,[d])`
private func outputDatumV2(_ output: TransactionOutput) -> PlutusData {
    if let datumOption = output.datumOption {
        switch datumOption.datum {
        case .data(let pd):
            return .constructor(Constr(tag: 2, fields: [pd]))
        case .datumHash(let dh):
            return .constructor(Constr(tag: 1, fields: [.bytes(.byteString(ByteString(bytes: dh.payload)))]))
        }
    }
    if let dh = output.datumHash {
        return .constructor(Constr(tag: 1, fields: [.bytes(.byteString(ByteString(bytes: dh.payload)))]))
    }
    return .constructor(Constr(tag: 0, fields: []))  // NoOutputDatum
}

/// V2 reference-script field: `Nothing = Constr(1,[])`, `Just h = Constr(0,[h])`
private func outputMaybeRefScript(_ output: TransactionOutput) throws -> PlutusData {
    if let script = output.script {
        let sh = try scriptHash(script: script)
        return .constructor(Constr(tag: 0, fields: [.bytes(.byteString(ByteString(bytes: sh.payload)))]))
    }
    return .constructor(Constr(tag: 1, fields: []))  // Nothing
}

// MARK: — Address encoding

/// Encode a Cardano address as Plutus `Address`:
/// `Constr(0, [PaymentCredential, Maybe StakingCredential])`
private func addressData(_ address: Address) throws -> PlutusData {
    let paymentCred: PlutusData
    switch address.paymentPart {
    case .verificationKeyHash(let vkh):
        paymentCred = .constructor(Constr(tag: 0, fields: [.bytes(.byteString(ByteString(bytes: vkh.payload)))]))
    case .scriptHash(let sh):
        paymentCred = .constructor(Constr(tag: 1, fields: [.bytes(.byteString(ByteString(bytes: sh.payload)))]))
    case nil:
        paymentCred = .constructor(Constr(tag: 0, fields: [.bytes(.byteString(ByteString(bytes: Data())))]))
    }

    let stakingCred: PlutusData
    switch address.stakingPart {
    case .verificationKeyHash(let vkh):
        let innerCred = PlutusData.constructor(Constr(tag: 0, fields: [.bytes(.byteString(ByteString(bytes: vkh.payload)))]))
        let sc = PlutusData.constructor(Constr(tag: 0, fields: [innerCred]))
        stakingCred = .constructor(Constr(tag: 0, fields: [sc]))
    case .scriptHash(let sh):
        let innerCred = PlutusData.constructor(Constr(tag: 1, fields: [.bytes(.byteString(ByteString(bytes: sh.payload)))]))
        let sc = PlutusData.constructor(Constr(tag: 0, fields: [innerCred]))
        stakingCred = .constructor(Constr(tag: 0, fields: [sc]))
    case .pointerAddress(let ptr):
        let sc = PlutusData.constructor(Constr(tag: 1, fields: [
            integerData(ptr.slot),
            integerData(ptr.txIndex),
            integerData(ptr.certIndex)
        ]))
        stakingCred = .constructor(Constr(tag: 0, fields: [sc]))
    case nil:
        stakingCred = .constructor(Constr(tag: 1, fields: []))  // Nothing
    }

    return .constructor(Constr(tag: 0, fields: [paymentCred, stakingCred]))
}

// MARK: — Value encoding

/// Encode a Cardano transaction value (coin + multi-asset) as a PlutusData Value `Map`:
/// `Map { currencySymbol => Map { tokenName => amount } }`
private func valueData(_ txValue: SwiftCardanoCore.Value) -> PlutusData {
    let adaKey = PlutusData.bytes(.byteString(ByteString(bytes: Data())))
    let tnKey  = PlutusData.bytes(.byteString(ByteString(bytes: Data())))
    var adaInner = OrderedDictionary<PlutusData, PlutusData>()
    adaInner[tnKey] = integerData(txValue.coin)
    var map = OrderedDictionary<PlutusData, PlutusData>()
    map[adaKey] = .map(MapPairs(adaInner))

    for (policyId, asset) in canonicalAssets(txValue.multiAsset) {
        let csKey = PlutusData.bytes(.byteString(ByteString(bytes: policyId.payload)))
        map[csKey] = .map(tokenMap(for: asset))
    }

    return .map(MapPairs(map))
}

/// A multi-asset's policies in canonical order.
///
/// `MultiAsset.data` is a Swift `Dictionary`, whose iteration order is
/// arbitrary and randomised per process. A Plutus `Value` is a map, and the
/// ledger builds it with its policies and asset names in ascending bytewise
/// order — a script folding over one, or comparing two, sees a different value
/// if the order differs.
private func canonicalAssets(_ multiAsset: MultiAsset) -> [(ScriptHash, SwiftCardanoCore.Asset)] {
    multiAsset.data
        .map { ($0.key, $0.value) }
        .sorted { $0.0.payload.lexicographicallyPrecedes($1.0.payload) }
}

/// One policy's token map, in canonical asset-name order.
private func tokenMap(for asset: SwiftCardanoCore.Asset) -> MapPairs<PlutusData, PlutusData> {
    var tokens = MapPairs<PlutusData, PlutusData>()
    let sorted = asset.data
        .map { ($0.key, $0.value) }
        .sorted { $0.0.payload.lexicographicallyPrecedes($1.0.payload) }
    for (assetName, amount) in sorted {
        tokens.append(
            key: .bytes(.byteString(ByteString(bytes: assetName.payload))),
            value: integerData(amount))
    }
    return tokens
}

/// Encode a lovelace-only Value (for fee): `Map { b"" => Map { b"" => coin } }`
private func valueDataFromCoin(_ coin: Coin) -> PlutusData {
    let adaKey = PlutusData.bytes(.byteString(ByteString(bytes: Data())))
    let tnKey  = PlutusData.bytes(.byteString(ByteString(bytes: Data())))
    var adaInner = OrderedDictionary<PlutusData, PlutusData>()
    adaInner[tnKey] = integerData(coin)
    var map = OrderedDictionary<PlutusData, PlutusData>()
    map[adaKey] = .map(MapPairs(adaInner))
    return .map(MapPairs(map))
}

/// Encode a `MultiAsset` (the mint field) as a Plutus Value map — no ADA entry.
/// `mint`, which is a `Value` in V1 and V2 but a `MintValue` in V3.
///
/// The difference is one entry. V1 and V2 build it as `zero lovelace <> the
/// minted assets`, so it always carries `{"": {"": 0}}` — even when nothing is
/// minted at all. V3 dropped that, and never has an ada entry. The ledger keeps
/// the quirk deliberately: removing it would change what scripts that already
/// pass are handed.
private func mintValueData(_ multiAsset: MultiAsset?, version: PlutusVersion) -> PlutusData {
    var map = OrderedDictionary<PlutusData, PlutusData>()
    if version != .v3 {
        map[.bytes(.byteString(ByteString(bytes: Data())))] = .map(
            MapPairs([
                (PlutusData.bytes(.byteString(ByteString(bytes: Data()))), PlutusData.bigInt(.int(0)))
            ])
        )
    }
    for (policyId, asset) in canonicalAssets(multiAsset ?? MultiAsset([:])) {
        map[.bytes(.byteString(ByteString(bytes: policyId.payload)))] = .map(tokenMap(for: asset))
    }
    return map.isEmpty ? .map([:]) : .map(MapPairs(map))
}

// MARK: — Datums map

/// `datums` — the witness set's data, keyed by datum hash.
///
/// The ledger keeps these in a map ordered by hash, so they reach a script in that
/// order, each once, and not as the witness set happens to list them. V1 holds them
/// as a list of pairs, as it does withdrawals; V2 and V3 hold a map.
private func buildDatumsMap(_ index: TransactionIndex, version: PlutusVersion) throws -> PlutusData {
    let pairs = try index.datums().map { (key: PlutusData.bytes(.byteString(ByteString(bytes: $0.hash))), value: $0.datum) }
    if version == .v1 {
        return dataList(pairs.map { constr(0, [$0.key, $0.value]) })
    }
    var map = MapPairs<PlutusData, PlutusData>()
    map.elements = pairs
    return .map(map)
}

// MARK: — ValidRange

/// `Interval POSIXTime` — the transaction's validity interval as a script sees it,
/// in POSIX milliseconds.
///
/// A transaction's bounds are slots: `validityStart` is `invalid_before`, which
/// includes that slot, and `ttl` is `invalid_hereafter`, which excludes it. The
/// interval a script gets keeps that asymmetry — a **closed** lower bound and a
/// **strict** upper one — so a script comparing `ttl` against a deadline sees the
/// first instant the transaction is no longer valid, not the last one it is.
///
/// A transaction with no bounds gets the unbounded interval, which is the one
/// thing that can be built without knowing when a slot happens.
private func validityRangeData(
    validityStart: SlotNumber?,
    ttl: SlotNumber?,
    slotTimeline: SlotTimeline?
) throws -> PlutusData {
    let negativeInfinity = constr(0, [])
    let positiveInfinity = constr(2, [])
    /// `Bool` — `False` is constructor 0 and `True` is 1.
    func closure(_ isClosed: Bool) -> PlutusData { constr(isClosed ? 1 : 0, []) }
    func bound(_ extended: PlutusData, closed: Bool) -> PlutusData {
        constr(0, [extended, closure(closed)])
    }
    func finite(_ slot: SlotNumber, _ timeline: SlotTimeline) throws -> PlutusData {
        guard let milliseconds = timeline.milliseconds(forSlot: slot) else {
            throw ScriptContextError.unsupportedFeature(
                "Slot \(slot) is outside the range of POSIX times the SlotTimeline can express.")
        }
        return constr(1, [.bigInt(.int(milliseconds))])
    }

    guard validityStart != nil || ttl != nil else {
        return constr(0, [
            bound(negativeInfinity, closed: true),
            bound(positiveInfinity, closed: true),
        ])
    }
    guard let slotTimeline else {
        // Substituting the unbounded interval would quietly defeat every deadline
        // check in the script, which is far worse than refusing.
        throw ScriptContextError.unsupportedFeature(
            "This transaction has a validity interval, so building its script context needs a "
            + "SlotTimeline to turn slots into POSIX time. Pass one to ScriptContextBuilder or "
            + "PhaseTwo — SlotTimeline.mainnet and its siblings cover the public networks, and "
            + "SlotTimeline(systemStart:eraHistory:) reads whatever a node reports."
        )
    }
    return constr(0, [
        try validityStart.map { bound(try finite($0, slotTimeline), closed: true) }
            ?? bound(negativeInfinity, closed: true),
        try ttl.map { bound(try finite($0, slotTimeline), closed: false) }
            ?? bound(positiveInfinity, closed: true),
    ])
}

// MARK: — Data extension helper

private extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
