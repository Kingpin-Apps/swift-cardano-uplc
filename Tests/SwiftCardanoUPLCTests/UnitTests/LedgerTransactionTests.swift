import BigInt
import Foundation
import OrderedCollections
import SwiftCardanoCore
import Testing
@testable import SwiftCardanoUPLC

// What a transaction's scripts are shown, and when a transaction passes, must
// match the ledger.

private func program(_ source: String) throws -> NamedDeBruijnProgram {
    var parser = UPLCParser()
    let converter = DeBruijnConverter()
    return try converter.convertToNamed(converter.convert(parser.parse("(program 1.0.0 \(source))")))
}

private func flat(_ source: String) throws -> Data {
    try FlatEncoder().encode(DeBruijnConverter().convertFromNamed(program(source)))
}

private func enveloped(_ source: String) throws -> Data { try Primitive.bytes(flat(source)).toCBORData() }

private func makeScript(_ data: Data, _ version: PlutusVersion) -> ScriptType {
    switch version {
    case .v1: return .plutusV1Script(PlutusV1Script(data: data))
    case .v2: return .plutusV2Script(PlutusV2Script(data: data))
    case .v3: return .plutusV3Script(PlutusV3Script(data: data))
    }
}

private func reference(_ byte: UInt8) -> TransactionInput {
    TransactionInput(
        transactionId: TransactionId(payload: Data(repeating: byte, count: TRANSACTION_HASH_SIZE)), index: 0)
}

private func key(_ byte: UInt8) -> VerificationKeyHash {
    VerificationKeyHash(payload: Data(repeating: byte, count: VERIFICATION_KEY_HASH_SIZE))
}

private func hex(_ text: String) -> Data {
    let digits = Array(text)
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...($0 + 1)]), radix: 16)! })
}

/// The hash of bytes as they are, by the evaluator's own builtin, which the
/// conformance vectors cover.
private func blake2b256(_ hexadecimal: String) throws -> Data {
    var machine = CEKMachine(costModel: .placeholder())
    let term = try machine.run(program("[ (builtin blake2b_256) (con bytestring #\(hexadecimal)) ]")).term
    guard case .constant(.byteString(let hash)) = term else { throw MachineError.evaluationFailure }
    return hash
}

private extension PlutusData {
    var fields: [PlutusData] {
        guard case .constructor(let constr) = self else { return [] }
        return constr.fields
    }
    var items: [PlutusData] {
        switch self {
        case .array(let items): return Array(items)
        case .indefiniteArray(let items): return items.getAll()
        default: return []
        }
    }
    var pairs: MapPairs<PlutusData, PlutusData> {
        guard case .map(let map) = self else { return MapPairs([:]) }
        return map
    }
    var content: Data? {
        guard case .bytes(let bytes) = self else { return nil }
        return bytes.data
    }
}

/// A transaction that spends one output locked by a script.
private struct Spending {
    var version = PlutusVersion.v2
    /// The script's body, inside a lambda for each argument.
    var source = "(con unit ())"
    var arguments: Int?
    var data: Data?
    var datumOption: DatumOption? = DatumOption(datum: .data(.bigInt(.int(42))))
    var witnessDatums = ""
    var redeemers = [Redeemer(tag: .spend, index: 0, data: .bigInt(.int(7)), exUnits: ExecutionUnits(mem: 1, steps: 1))]
    var change: (inout TransactionBody, ScriptHash) throws -> Void = { _, _ in }
    var utxos: [UTxO] = []
    var valid = true

    private func script() throws -> ScriptType {
        let count = arguments ?? (version == .v3 ? 1 : 3)
        let term = (0..<count).reduce(source) { term, index in "(lam a\(index) \(term))" }
        return makeScript(try data ?? enveloped(term), version)
    }

    func make() throws -> (transaction: Transaction, utxos: [UTxO], hash: ScriptHash) {
        let script = try script()
        let hash = try scriptHash(script: script)
        let address = try Address(paymentPart: .scriptHash(hash), stakingPart: nil, network: .testnet)
        let owner = try Address(paymentPart: .verificationKeyHash(key(1)), stakingPart: nil, network: .testnet)
        let value = SwiftCardanoCore.Value(coin: 2_000_000)
        var body = TransactionBody(
            inputs: .list([reference(1)]), outputs: [TransactionOutput(address: owner, amount: value)], fee: 0)
        try change(&body, hash)
        var witnesses = witnessDatums.isEmpty
            ? TransactionWitnessSet()
            : try TransactionWitnessSet.fromCBOR(data: hex("a1049f\(witnessDatums)ff"))
        witnesses.redeemers = .list(redeemers)
        switch script {
        case .plutusV1Script(let script): witnesses.plutusV1Script = .list([script])
        case .plutusV2Script(let script): witnesses.plutusV2Script = .list([script])
        case .plutusV3Script(let script): witnesses.plutusV3Script = .list([script])
        case .nativeScript: break
        }
        let locked = UTxO(
            input: reference(1), output: TransactionOutput(address: address, amount: value, datumOption: datumOption))
        return (
            Transaction(transactionBody: body, transactionWitnessSet: witnesses, valid: valid), [locked] + utxos, hash
        )
    }

    func evaluate(
        _ phaseTwo: PhaseTwo = PhaseTwo(costModel: .placeholder()), enforcing: Bool = false
    ) async throws -> PhaseTwoResult {
        let (transaction, utxos, _) = try make()
        return try await phaseTwo.evaluate(
            transaction: transaction, resolvedInputs: utxos, enforcingDeclaredUnits: enforcing)
    }

    /// The transaction info the script is shown.
    func info() throws -> [PlutusData] {
        let (transaction, utxos, _) = try make()
        let prepared = try PhaseTwo(costModel: .placeholder()).prepareScript(
            for: redeemers[0], transaction: transaction, resolvedInputs: utxos)
        return prepared.scriptContext.fields[0].fields
    }
}

@Suite("Ledger rules: script contexts")
struct LedgerContextTests {
    @Test func theFixturePasses() async throws {
        for version in [PlutusVersion.v2, .v3] {
            let result = try await Spending(version: version).evaluate()
            #expect(result.success, "\(result)")
            #expect(result.isValid)
            #expect(result.unresolvedInputs.isEmpty)
        }
    }

    @Test(arguments: [(PlutusVersion.v2, 8), (.v3, 8)]) func signatoriesAreASortedSet(
        version: PlutusVersion, field: Int
    ) throws {
        var spending = Spending(version: version)
        spending.change = { body, _ in body.requiredSigners = .list([key(9), key(3), key(9), key(5)]) }
        #expect(try spending.info()[field].items.map(\.content) == [key(3), key(5), key(9)].map(\.payload))
    }

    /// In V1, V2 and V3, by the bytes each datum was written in.
    @Test(arguments: [(PlutusVersion.v1, 8), (.v2, 10), (.v3, 10)]) func witnessDatums(
        version: PlutusVersion, field: Int
    ) throws {
        // Zero in two bytes, zero in one, and the first again.
        var spending = Spending(version: version)
        spending.witnessDatums = "1800" + "00" + "1800"
        let long = try blake2b256("1800")
        spending.datumOption = DatumOption(datum: .datumHash(DatumHash(payload: long)))
        let shown = try spending.info()[field]
        let hashes = version == .v1 ? shown.items.map { $0.fields[0].content } : shown.pairs.map { $0.key.content }
        let expected = [long, try blake2b256("00")].sorted { $0.lexicographicallyPrecedes($1) }
        #expect(hashes == expected)
    }

    @Test func aDatumThatIsNotThereIsAnError() async throws {
        var spending = Spending(version: .v3)
        spending.datumOption = DatumOption(datum: .datumHash(DatumHash(payload: Data(repeating: 1, count: 32))))
        let result = try await spending.evaluate()
        #expect(!result.success)
        #expect("\(String(describing: result.redeemers[0].error))".contains("not found in witness set"))

        // From V3 on, an output may have none at all.
        spending.datumOption = nil
        #expect(try await spending.evaluate().success)
        #expect(try await !Spending(datumOption: nil).evaluate().success)
    }

    /// The ledger runs no script in a transaction it cannot describe to it.
    @Test func whatOlderVersionsCannotBeShown() async throws {
        let inline = Spending(version: .v1)
        #expect(try await !inline.evaluate().success)

        for version in [PlutusVersion.v1, .v2, .v3] {
            var base = Spending(version: version)
            if version == .v1 {
                base.witnessDatums = "00"
                base.datumOption = DatumOption(datum: .datumHash(DatumHash(payload: try blake2b256("00"))))
            }
            #expect(try await base.evaluate().success)

            var donation = base
            donation.change = { body, _ in body.treasuryDonation = PositiveCoin(5) }
            #expect(try await donation.evaluate().success == (version == .v3))
            var treasury = base
            treasury.change = { body, _ in body.currentTreasuryAmount = 5 }
            #expect(try await treasury.evaluate().success == (version == .v3))
        }
    }

    @Test func byronAddressesAreRefused() async throws {
        let byron = try Address(
            from: .string("Ae2tdPwUPEZFRbyhz3cpfC2CumGzNkFBN2L42rcUc2yjQpEkxDbkPodpMAi"))
        for version in [PlutusVersion.v2, .v3] {
            var spending = Spending(version: version)
            spending.change = { body, _ in
                body.outputs.append(TransactionOutput(address: byron, amount: SwiftCardanoCore.Value(coin: 1_000_000)))
            }
            let result = try await spending.evaluate()
            #expect("\(String(describing: result.redeemers[0].error))".contains("Byron"))
        }
    }

    /// V2 shows a registration with and without a deposit alike, but there are
    /// still two redeemers.
    @Test func purposesThatLookTheSame() async throws {
        var spending = Spending()
        spending.source = "(con unit ())"
        spending.arguments = 2
        spending.change = { body, hash in
            let credential = StakeCredential(credential: .scriptHash(hash))
            body.inputs = .list([reference(2)])
            body.certificates = try .list([
                .unregister(Unregister(stakeCredential: credential, coin: 2_000_000)),
                .stakeDeregistration(StakeDeregistration(stakeCredential: credential)),
            ])
        }
        let owner = try Address(paymentPart: .verificationKeyHash(key(1)), stakingPart: nil, network: .testnet)
        spending.utxos = [UTxO(
            input: reference(2),
            output: TransactionOutput(address: owner, amount: SwiftCardanoCore.Value(coin: 5_000_000)))]
        spending.redeemers = [0, 1].map { Redeemer(tag: .cert, index: $0, data: .bigInt(.int(Int64($0)))) }
        let shown = try spending.info()[9].pairs
        #expect(shown.count == 2)
        #expect(shown.map { $0.value } == [.bigInt(.int(0)), .bigInt(.int(1))])
        #expect(Set(shown.map { $0.key }).count == 1)
        #expect(try await spending.evaluate().success)
    }

    /// A registration with a deposit needs its credential's script; the older
    /// kind needs none.
    @Test func registrationWithADeposit() async throws {
        var spending = Spending(version: .v3)
        spending.redeemers.append(Redeemer(tag: .cert, index: 0, data: .bigInt(.int(0))))
        spending.change = { body, hash in
            body.certificates = try .list([
                .register(Register(stakeCredential: StakeCredential(credential: .scriptHash(hash)), coin: 2_000_000))
            ])
        }
        #expect(try await spending.evaluate().success)
        spending.redeemers.removeLast()
        #expect(try await spending.evaluate().missingRedeemers.map(\.tag) == [.cert])

        spending.change = { body, hash in
            body.certificates = try .list([
                .stakeRegistration(StakeRegistration(stakeCredential: StakeCredential(credential: .scriptHash(hash))))
            ])
        }
        #expect(try await spending.evaluate().success)
    }

    /// Many redeemers of one script share its decoding and the transaction info.
    @Test func sharedWorkIsDoneOnce() throws {
        var spending = Spending()
        let count = 50
        let (_, locked, _) = try spending.make()
        let references = (1...count).map { reference(UInt8($0)) }
        spending.change = { body, _ in body.inputs = .list(references) }
        spending.utxos = references.dropFirst().map { UTxO(input: $0, output: locked[0].output) }
        spending.redeemers = (0..<count).map { Redeemer(tag: .spend, index: $0, data: .bigInt(.int(1))) }
        let (transaction, utxos, _) = try spending.make()
        var preparation = PhaseTwo(costModel: .placeholder()).preparation(
            TransactionIndex(transaction: transaction, resolvedInputs: utxos))
        var contexts: Set<PlutusData> = []
        for redeemer in spending.redeemers { contexts.insert(try preparation.prepare(redeemer).scriptContext) }
        #expect(contexts.count == count)
        #expect(preparation.work.programs == 1)
        #expect(preparation.work.transactionInfos == 1)
    }
}

@Suite("Ledger rules: when a transaction passes")
struct LedgerVerdictTests {
    private func parameters() throws -> ProtocolParameters {
        let url = try #require(Bundle.module.url(
            forResource: "Resources/mainnet/protocol-parameters", withExtension: "json"))
        return try JSONDecoder().decode(ProtocolParameters.self, from: Data(contentsOf: url))
    }

    @Test func aV3ScriptMustReturnUnit() async throws {
        for source in ["(con bool True)", "(con integer 1)", "(lam z z)", "(delay (con unit ()))"] {
            var spending = Spending(version: .v3)
            spending.source = source
            #expect(try await spending.evaluate().redeemers[0].error == .invalidReturnValue)
            spending.version = .v2
            #expect(try await spending.evaluate().success)
        }
    }

    @Test func missingRedeemers() async throws {
        var spending = Spending()
        spending.redeemers = []
        let hash = try spending.make().hash
        let result = try await spending.evaluate()
        #expect(result.missingRedeemers == [MissingRedeemer(tag: .spend, index: 0, scriptHash: hash.payload)])
        #expect(!result.success)

        spending = Spending()
        spending.change = { body, hash in
            body.mint = MultiAsset([hash: Asset([AssetName(from: "T"): 1])])
            body.inputs = .list([reference(1), reference(3)])
        }
        let more = try await spending.evaluate()
        #expect(more.missingRedeemers.map(\.tag) == [.mint])
        #expect(more.unresolvedInputs == [reference(3)])
    }

    @Test func validityFlag() async throws {
        var spending = Spending()
        spending.valid = false
        let result = try await spending.evaluate()
        #expect(result.success)
        #expect(!result.isMarkedValid)
        #expect(!result.isValid)
    }

    @Test func declaredUnits() async throws {
        let phaseTwo = try PhaseTwo(protocolParameters: parameters())
        var spending = Spending()
        let measured = try await spending.evaluate(phaseTwo).redeemers[0]
        let spent = try #require(measured.consumedBudget)
        #expect(measured.passed)
        #expect(measured.exceedsDeclaredUnits)

        func declaring(_ mem: Int64, _ steps: Int64) async throws -> PhaseTwoResult {
            spending.redeemers = [Redeemer(
                tag: .spend, index: 0, data: .bigInt(.int(7)),
                exUnits: ExecutionUnits(mem: mem, steps: steps))]
            return try await spending.evaluate(phaseTwo, enforcing: true)
        }
        #expect(try await declaring(spent.mem, spent.cpu).success)
        #expect(try await !declaring(spent.mem - 1, spent.cpu).success)
        #expect(try await !declaring(spent.mem, spent.cpu - 1).success)
        let huge = try await declaring(spent.mem, 1 << 50)
        #expect(huge.redeemers[0].passed)
        #expect(huge.exceedsTransactionLimit)
        #expect(!huge.success)
    }

    /// A script that declares too little fails, and is measured all the same.
    @Test func underDeclaredUnitsAreMeasured() async throws {
        let phaseTwo = try PhaseTwo(protocolParameters: parameters())
        var spending = Spending()
        let spent = try #require(try await spending.evaluate(phaseTwo).redeemers[0].consumedBudget)

        func bounded(_ mem: Int64, _ steps: Int64) async throws -> PhaseTwoResult {
            spending.redeemers = [Redeemer(
                tag: .spend, index: 0, data: .bigInt(.int(7)),
                exUnits: ExecutionUnits(mem: mem, steps: steps))]
            let (transaction, utxos, _) = try spending.make()
            return try await phaseTwo.evaluateWithinLimits(transaction: transaction, resolvedInputs: utxos)
        }
        let exact = try await bounded(spent.mem, spent.cpu)
        #expect(exact.success)
        #expect(exact.redeemers[0].isFullyMeasured)

        for (mem, steps) in [(0, 0), (spent.mem - 1, spent.cpu), (spent.mem, spent.cpu - 1)] {
            let short = try await bounded(mem, steps)
            #expect(!short.success && !short.exceedsTransactionLimit)
            #expect(short.redeemers[0].isFullyMeasured)
            #expect(short.redeemers[0].consumedBudget == spent)
            #expect(short.redeemers[0].exceedsDeclaredUnits)
            guard case .outOfExBudget? = short.redeemers[0].error else {
                Issue.record("\(short)")
                continue
            }
        }

        let huge = try await bounded(spent.mem, 1 << 50)
        #expect(huge.redeemers[0].passed && huge.exceedsTransactionLimit && !huge.success)

        // What it fails with when it can run to its end is what is reported.
        spending.source = "(error)"
        #expect(try await bounded(0, 0).redeemers[0].error == .evaluationFailure)
    }

    /// Whatever the redeemers declare, their scripts share one budget.
    @Test(arguments: [Int64(1), 14_000_000]) func loopingScriptsShareABudget(declared: Int64) async throws {
        let parameters = try parameters()
        let phaseTwo = try PhaseTwo(protocolParameters: parameters)
        var spending = Spending(version: .v3)
        spending.source = "[ (lam x [ x x ]) (lam x [ x x ]) ]"
        let count = 12
        spending.change = { body, hash in
            let credential = StakeCredential(credential: .scriptHash(hash))
            body.certificates = try .list((0..<count).map {
                try .register(Register(stakeCredential: credential, coin: UInt64($0)))
            })
        }
        spending.redeemers += (0..<count).map {
            Redeemer(
                tag: .cert, index: $0, data: .bigInt(.int(0)),
                exUnits: ExecutionUnits(mem: declared, steps: 10_000_000_000))
        }
        let (transaction, utxos, _) = try spending.make()
        let result = try await phaseTwo.evaluateWithinLimits(transaction: transaction, resolvedInputs: utxos)
        #expect(result.redeemers.count == count + 1)
        #expect(result.redeemers.allSatisfy { !$0.passed && !$0.isFullyMeasured })
        let spent = result.redeemers.compactMap(\.consumedBudget).reduce(Int64(0)) { $0 + max(0, $1.mem) }
        let limit = Int64(try #require(parameters.maxTxExecutionUnits).memory)
        // One transaction's budget, and the last batch of steps of each script.
        #expect(spent < limit + Int64(count) * 1_000_000)
    }

    @Test func wellFormedScripts() throws {
        let good = try enveloped("(lam c (con unit ()))")
        for version in [PlutusVersion.v1, .v2, .v3] {
            try checkWellFormed(makeScript(good, version), protocolMajorVersion: 10)
            #expect(throws: (any Error).self) {
                try checkWellFormed(makeScript(Data([0x43, 1, 2, 3]), version), protocolMajorVersion: 10)
            }
            #expect(throws: (any Error).self) {
                try checkWellFormed(makeScript(Data([1, 2, 3]), version), protocolMajorVersion: 10)
            }
        }
        // V3 came with protocol version 9.
        #expect(throws: MachineError.self) {
            try checkWellFormed(makeScript(good, .v3), protocolMajorVersion: 8)
        }
        try checkWellFormed(
            .nativeScript(.scriptPubkey(ScriptPubkey(keyHash: key(1)))), protocolMajorVersion: 10)
    }

    /// The last of several redeemers with one pointer counts, for all of them.
    @Test func repeatedPointers() async throws {
        var spending = Spending()
        // Fails unless its redeemer is 7.
        spending.source = "(force [ (force (builtin ifThenElse)) [ (builtin equalsInteger) (con integer 7) "
            + "[ (builtin unIData) a1 ] ] (delay (con unit ())) (delay (error)) ])"
        for (first, second, passes) in [(7, 8, false), (8, 7, true)] {
            spending.redeemers = [first, second].map {
                Redeemer(tag: .spend, index: 0, data: .bigInt(.int(Int64($0))))
            }
            let result = try await spending.evaluate()
            #expect(result.redeemers.map(\.passed) == [passes, passes])
            #expect(result.redeemers.map(\.index) == [0, 1])
        }
    }

    @Test(arguments: [PlutusVersion.v2, .v3]) func scriptsNeedTheirEnvelope(version: PlutusVersion) async throws {
        let count = version == .v3 ? 1 : 3
        let source = (0..<count).reduce("(con unit ())") { "(lam a\($1) \($0))" }
        #expect(try await Spending(version: version, data: enveloped(source)).evaluate().success)
        #expect(try await !Spending(version: version, data: flat(source)).evaluate().success)
        // Trailing bytes after it are ignored before V3.
        #expect(
            try await Spending(version: version, data: enveloped(source) + [0]).evaluate().success == (version != .v3))
    }

    /// Never run, and still refused.
    @Test func aFreeVariableAnywhere() async throws {
        for version in [PlutusVersion.v2, .v3] {
            let count = version == .v3 ? 1 : 3
            var term = Term<DeBruijn>.apply(
                function: .lambda(parameterName: DeBruijn(0), body: .constant(.unit)),
                argument: .delay(.var(DeBruijn(9))))
            for _ in 0..<count { term = .lambda(parameterName: DeBruijn(0), body: term) }
            let bytes = try FlatEncoder().encode(DeBruijnProgram(version: (1, 0, 0), term: term))
            let result = try await Spending(
                version: version, data: Primitive.bytes(bytes).toCBORData()).evaluate()
            #expect(result.redeemers[0].error == .openTermEvaluated(DeBruijn(9)))
        }
    }

    @Test(.timeLimit(.minutes(1))) func stopsWhenCancelled() async throws {
        var spending = Spending()
        // Runs forever on a placeholder model, which has no limit.
        spending.source = "[ (lam x [ x x ]) (lam x [ x x ]) ]"
        let (transaction, utxos, _) = try spending.make()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PhaseTwo(costModel: .placeholder()).evaluate(
                transaction: transaction, resolvedInputs: utxos)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
