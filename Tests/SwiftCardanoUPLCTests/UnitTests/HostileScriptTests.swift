import BigInt
import Foundation
import SwiftCardanoCore
import Testing
@testable import SwiftCardanoUPLC

// Scripts written to break the evaluator rather than to be useful: each is one
// that used to stop the process, run without end, or be priced or answered
// wrongly. A failure here is often the whole test process going down.

// MARK: — Running

private final class Outcome<T>: @unchecked Sendable { var result: Result<T, any Error>? }

/// Runs `body` on a thread with the stack that Swift concurrency and dispatch
/// threads have, 512 KB, or `megabytes` of it.
private func onSmallStack<T: Sendable>(
    kilobytes: Int = 512, _ body: @escaping @Sendable () throws -> T
) throws -> T {
    let outcome = Outcome<T>()
    let finished = DispatchSemaphore(value: 0)
    let thread = Thread {
        outcome.result = Result { try body() }
        finished.signal()
    }
    thread.stackSize = kilobytes * 1024
    thread.start()
    finished.wait()
    return try outcome.result!.get()
}

private func model(_ version: PlutusVersion) throws -> CostModel {
    version == .v3
        ? try CostModelConformanceTests.defaultV3Model()
        : try CostModel.fromParameters(CostModelVariantTests.table(for: version), version: version)
}

private func program(_ source: String) throws -> NamedDeBruijnProgram {
    var parser = UPLCParser()
    let converter = DeBruijnConverter()
    return try converter.convertToNamed(converter.convert(parser.parse("(program 1.1.0 \(source))")))
}

/// `hex` as a script, applied to `arguments` units.
private func script(_ hex: String, arguments: Int) throws -> NamedDeBruijnProgram {
    let decoded = try FlatDecoder().decodeHex(hex)
    var term = decoded.term
    for _ in 0..<arguments { term = .apply(function: term, argument: .constant(.unit)) }
    return NamedDeBruijnProgram(version: decoded.version, term: term)
}

private func evaluate(_ program: NamedDeBruijnProgram, _ version: PlutusVersion = .v3) throws -> CEKEvaluation {
    var machine = CEKMachine(costModel: try model(version))
    return machine.evaluate(program)
}

private func error(_ evaluation: CEKEvaluation) -> MachineError? {
    if case .failure(let error) = evaluation.outcome { return error }
    return nil
}

private func isOutOfBudget(_ evaluation: CEKEvaluation) -> Bool {
    if case .outOfExBudget = error(evaluation) { return true }
    return false
}

/// Evaluates a V3 minting script the way a transaction would.
private func phaseTwo(_ program: NamedDeBruijnProgram) async throws -> RedeemerResult {
    let flat = try FlatEncoder().encode(DeBruijnConverter().convertFromNamed(program))
    let script = PlutusV3Script(data: try Primitive.bytes(flat).toCBORData())
    let policy = try plutusScriptHash(script: .plutusV3Script(script))
    let input = TransactionInput(
        transactionId: TransactionId(payload: Data(repeating: 1, count: TRANSACTION_HASH_SIZE)), index: 0)
    let address = try Address(
        paymentPart: .verificationKeyHash(
            VerificationKeyHash(payload: Data(repeating: 1, count: VERIFICATION_KEY_HASH_SIZE))),
        stakingPart: nil, network: .testnet)
    let transaction = Transaction(
        transactionBody: TransactionBody(
            inputs: .list([input]), outputs: [], fee: 0,
            mint: MultiAsset([policy: Asset([AssetName(from: "T"): 1])])),
        transactionWitnessSet: TransactionWitnessSet(
            redeemers: .list([Redeemer(tag: .mint, index: 0, data: .bigInt(.int(0)))]),
            plutusV3Script: .list([script])))
    let result = try await PhaseTwo(costModel: try model(.v3)).evaluate(
        transaction: transaction,
        resolvedInputs: [UTxO(input: input, output: TransactionOutput(
            address: address, amount: SwiftCardanoCore.Value(coin: 2_000_000)))])
    return try #require(result.redeemers.first)
}

/// `(lam x0 ((lam x1 … body) step(x0))) start`: a value built from the one
/// before it `levels` times. `body` and `step` name the variable they use.
private func chain(
    _ levels: Int, from start: String, step: (String) -> String, body: (String) -> String
) -> String {
    var source = body("x\(levels)")
    for level in stride(from: levels, to: 0, by: -1) {
        source = "[ (lam x\(level) \(source)) \(step("x\(level - 1)")) ]"
    }
    return "[ (lam x0 \(source)) \(start) ]"
}

private func nested(_ open: String, _ count: Int, _ leaf: String) -> String {
    String(repeating: "(\(open) ", count: count) + leaf + String(repeating: ")", count: count)
}

private let unit = "(con unit ())"

// MARK: — Answers

@Suite("Hostile scripts: slicing and strings")
struct HostileSliceTests {
    /// A slice of a slice counts from the slice, not from the original bytes.
    @Test(arguments: [
        ("010000225333573466e3cccdc6240149002199b8c480212010488110a0a1a2a3a4a5a6a7a8a9aaabacadaeaf00488102a5a600149859", false),
        ("010000225333573466e3cccdc6240149002199b8c480212010488110a0a1a2a3a4a5a6a7a8a9aaabacadaeaf00488102a9aa00149859", true),
        ("010000225333573466e3cccdc6240049002199b8c480212010488110a0a1a2a3a4a5a6a7a8a9aaabacadaeaf00488102a5a600149859", true),
    ])
    func sliceOfSlice(hex: String, passes: Bool) throws {
        #expect(try evaluate(script(hex, arguments: 2), .v2).succeeded == passes)
    }

    @Test(arguments: [
        ("01010025333573466e3cccdc624004907f7fffffffffffffff80a44114000102030405060708090a0b0c0d0e0f10111213004881130102030405060708090a0b0c0d0e0f1011121300149859", 1, PlutusVersion.v3),
        ("010000225333573466e3cccdc624004907f7fffffffffffffff80a4514000102030405060708090a0b0c0d0e0f10111213004881130102030405060708090a0b0c0d0e0f1011121300149859", 2, .v2),
        ("010000223337189001241fdfffffffffffffffe0291114000102030405060708090a0b0c0d0e0f101112130001", 2, .v2),
    ])
    func countPastTheEnd(hex: String, arguments: Int, version: PlutusVersion) throws {
        #expect(try evaluate(script(hex, arguments: arguments), version).succeeded)
    }

    @Test func everySliceOfASlice() throws {
        let bytes = Data(0..<12)
        let bounds = [Int.min, -1, 0, 1, 3, 7, 8, 12, Int.max]
        func slice(_ from: Int, _ count: Int, _ data: Data) throws -> Data {
            var logs: [String] = []
            let value = try BuiltinRuntime.apply(
                .sliceByteString,
                to: [.con(.integer(BigInt(from))), .con(.integer(BigInt(count))), .con(.byteString(data))],
                costModel: .placeholder(), logs: &logs)
            guard case .con(.byteString(let result)) = value else { throw MachineError.typeError("bytes") }
            return result
        }
        func expected(_ from: Int, _ count: Int, _ data: [UInt8]) -> [UInt8] {
            Array(data.dropFirst(max(0, from)).prefix(max(0, count)))
        }
        for a in bounds { for b in bounds {
            let first = try slice(a, b, bytes)
            #expect(Array(first) == expected(a, b, Array(bytes)))
            for c in bounds { for d in bounds {
                #expect(Array(try slice(c, d, first)) == expected(c, d, Array(first)))
            } }
        } }
    }

    /// Text is priced per Unicode character, however it is displayed.
    @Test(arguments: ["\u{301}", "\r\n", "👨‍👩‍👧‍👦", "e\u{301}\u{302}", "é", ""])
    func stringSize(text: String) {
        #expect(ExMemory.size(constant: .string(text)) == Int64(text.unicodeScalars.count))
    }

    private func doubling(_ text: String, levels: Int, last: DefaultFunction) -> NamedDeBruijnProgram {
        let x = Term<NamedDeBruijn>.var(NamedDeBruijn(text: "i", index: DeBruijn(1)))
        let name = NamedDeBruijn(text: "i", index: DeBruijn(0))
        func call(_ function: DefaultFunction, _ arguments: Term<NamedDeBruijn>...) -> Term<NamedDeBruijn> {
            arguments.reduce(.builtin(function)) { .apply(function: $0, argument: $1) }
        }
        var term = last == .encodeUtf8 ? call(last, x) : call(last, x, x)
        for _ in 0..<levels {
            term = .apply(function: .lambda(parameterName: name, body: term), argument: call(.appendString, x, x))
        }
        term = .apply(function: .lambda(parameterName: name, body: term), argument: .constant(.string(text)))
        return NamedDeBruijnProgram(version: (1, 1, 0), term: term)
    }

    @Test(arguments: [DefaultFunction.appendString, .equalsString, .encodeUtf8])
    func combiningMarksCostTheSame(function: DefaultFunction) throws {
        let marks = try evaluate(doubling("\u{301}", levels: 10, last: function))
        let letters = try evaluate(doubling("\u{E9}", levels: 10, last: function))
        #expect(marks.succeeded && letters.succeeded)
        #expect(marks.consumedBudget == letters.consumedBudget)

        let manyMarks = try evaluate(doubling("\u{301}", levels: 60, last: function))
        let manyLetters = try evaluate(doubling("\u{E9}", levels: 60, last: function))
        #expect(isOutOfBudget(manyMarks))
        #expect(manyMarks.consumedBudget == manyLetters.consumedBudget)
    }
}

// MARK: — Prices

@Suite("Hostile scripts: costs")
struct HostileCostTests {
    /// Sizes that overflow a cost. A wrapped cost came out cheap, came out
    /// negative, or stopped the process.
    @Test(arguments: [
        // integerToByteString, width 2^80
        ("0101003337929412080808080808080808080801048001", 1, PlutusVersion.v3),
        // replicateByte, count 2^80
        ("0101002337a290404040404040404040404008240001", 1, .v3),
        // appendByteString given a pair, whose size is the largest there is
        ("010000223371497bda100102244101000001", 2, .v2),
        ("010000223371497bda100000244101000001", 2, .v2),
    ])
    func oversizedArguments(hex: String, arguments: Int, version: PlutusVersion) throws {
        let evaluation = try evaluate(script(hex, arguments: arguments), version)
        #expect(isOutOfBudget(evaluation), "\(evaluation.outcome)")
        #expect(evaluation.consumedBudget.cpu > ExBudget.restricted.cpu || evaluation.consumedBudget.mem > ExBudget.restricted.mem)
    }

    @Test(arguments: [63, 64, 80, 200])
    func replicateByteCounts(power: Int) throws {
        let count = BigInt(1) << power
        #expect(isOutOfBudget(try evaluate(program("[ (builtin replicateByte) (con integer \(count)) (con integer 0) ]"))))
    }

    @Test func costsSaturate() {
        let huge = Int64.max
        let quadratic = CostingFunction.TwoVariableQuadratic(minimum: 1, c00: 1, c10: 2, c01: 3, c20: 4, c11: 5, c02: 6)
        let functions: [CostingFunction] = [
            .linearInX(intercept: 1, slope: 2), .addedSizes(intercept: 1, slope: 1),
            .multipliedSizes(intercept: 1, slope: 1), .minSize(intercept: 1, slope: 2), .maxSize(intercept: 1, slope: 2),
            .linearInXAndY(intercept: 1, slopeX: 1, slopeY: 1), .linearInYAndZ(intercept: 1, slopeY: 1, slopeZ: 1),
            .linearInMaxYZ(intercept: 1, slope: 2), .quadraticInX(c0: 1, c1: 1, c2: 1),
            .quadraticInXAndY(quadratic), .quadraticInYAndZ(quadratic),
            .withInteractionInXAndY(c00: 1, c10: 1, c01: 1, c11: 1), .expModCost(c00: 1, c11: 1, c12: 1),
            .linearOnDiagonal(constant: 1, intercept: 1, slope: 2),
        ]
        for function in functions { #expect(function.cost([huge, huge, huge, huge]) == .max, "\(function)") }

        var budget = ExBudget(cpu: 5, mem: 5)
        #expect(throws: MachineError.outOfExBudget(ExBudget(cpu: 5 - .max, mem: 4))) { try budget.spend(cpu: .max, mem: 1) }
        #expect(throws: MachineError.self) { try budget.spend(cpu: .max, mem: .max) }
        #expect(budget.cpu == .min)
    }

    // MARK: Shared data

    private static let nilData = "(con (list data) [])"

    /// `levels` of `listData [x, x]`: tiny to build, over 2^levels to measure.
    private func sharedData(_ levels: Int, _ body: (String) -> String) throws -> NamedDeBruijnProgram {
        try program(chain(
            levels, from: "(con data (I 1))",
            step: { "[ (builtin listData) [ (force (builtin mkCons)) \($0) [ (force (builtin mkCons)) \($0) \(Self.nilData) ] ] ]" },
            body: body))
    }

    @Test(.timeLimit(.minutes(1))) func sharedDataThatNoCostReads() throws {
        #expect(try evaluate(sharedData(60) { "[ (builtin unListData) \($0) ]" }).succeeded)
    }

    @Test(.timeLimit(.minutes(1))) func sharedDataThatACostReads() throws {
        #expect(isOutOfBudget(try evaluate(sharedData(60) { "[ (builtin serialiseData) \($0) ]" })))
        #expect(isOutOfBudget(try evaluate(sharedData(60) { "[ (builtin equalsData) \($0) \($0) ]" })))
        // Only the smaller side is paid for.
        #expect(try evaluate(sharedData(60) { "[ (builtin equalsData) \($0) (con data (I 1)) ]" }).succeeded)
        #expect(try evaluate(sharedData(60) { "[ (builtin equalsData) (con data (I 1)) \($0) ]" }).succeeded)
    }

    /// Stopping early must never change a price that can be paid.
    @Test func measuringTogetherAgreesWithMeasuringApart() throws {
        var samples: [PlutusData] = [
            .bigInt(.int(0)), .bigInt(.bigUInt(BigUInt(1) << 300)), .bytes(try Bytes(from: Data(count: 100))),
            .array([]), .constructor(Constr(tag: 121, fields: [])),
        ]
        for index in 0..<12 {
            let a = samples[index], b = samples[(index * 7 + 3) % samples.count]
            var pairs = MapPairs<PlutusData, PlutusData>()
            pairs.append(key: a, value: b)
            samples.append([.array([a, b, a]), .constructor(Constr(tag: 122, fields: [b, a])), .map(pairs)][index % 3])
        }
        let costs = try model(.v3).builtinCosts
        let equals = try #require(costs[.equalsData])
        for x in samples { for y in samples {
            let sizes = [ExMemory.size(data: x), ExMemory.size(data: y)]
            let exact = equals.budget(sizes: sizes)
            func price(_ remaining: ExBudget) -> ExBudget {
                equals.budget(sizes: ExMemory.sizes(
                    for: .equalsData, arguments: [.con(.data(x)), .con(.data(y))], costing: equals, remaining: remaining))
            }
            #expect(price(.unlimited) == exact)
            #expect(price(exact) == exact)
            let short = price(ExBudget(cpu: exact.cpu - 1, mem: exact.mem))
            #expect(short.cpu == exact.cpu)
        } }
    }
}

// MARK: — Results and errors

@Suite("Hostile scripts: results and errors")
struct HostileResultTests {
    /// Values sharing their parts 60 levels deep: 2^60 nodes as a term.
    private static let sharedValues = [
        chain(60, from: unit, step: { "(constr 0 \($0) \($0))" }, body: { $0 }),
        chain(60, from: unit, step: { "(delay [ \($0) \($0) ])" }, body: { $0 }),
        chain(60, from: unit, step: { "(lam y [ \($0) \($0) ])" }, body: { $0 }),
    ]

    @Test(.timeLimit(.minutes(1)), arguments: sharedValues)
    func sharedResultInPhaseTwo(source: String) async throws {
        // A V3 script must return unit, and finding out does not write the
        // result out.
        #expect(try await phaseTwo(program("(lam c \(source))")).error == .invalidReturnValue)
        #expect(try await phaseTwo(program("(lam c [ (lam x \(unit)) \(source) ])")).passed)
    }

    @Test(.timeLimit(.minutes(1)), arguments: sharedValues)
    func sharedResultIsNotWrittenOut(source: String) throws {
        let evaluation = try evaluate(program(source))
        #expect(error(evaluation) == .resultTooLarge(limit: CEKMachine.resultNodeLimit))
        #expect(evaluation.succeeded)

        var session = CEKSession(try program(source), costModel: try model(.v3))
        session.run { _ in false }
        guard case .failed(.resultTooLarge) = session.phase else {
            Issue.record("\(session.phase)")
            return
        }
    }

    @Test(.timeLimit(.minutes(1))) func applyingANonFunction() throws {
        let messages = try onSmallStack {
            try [unit, nested("delay", 900, "(error)"), chain(60, from: unit, step: { "(constr 7 \($0) \($0))" }, body: { $0 })]
                .map { error(try evaluate(program("[ \($0) \(unit) ]"))) }
        }
        #expect(messages == [
            .nonFunctionalApplication("constant"), .nonFunctionalApplication("delay"), .nonFunctionalApplication("constr 7"),
        ])
    }

    @Test(arguments: [
        ("0101002988080808080808080800152601", UInt64(1) << 63), ("010100298ffffffffffffffffff0152601", .max),
    ])
    func caseOnAHugeTag(hex: String, tag: UInt64) async throws {
        let decoded = try FlatDecoder().decodeHex(hex)
        #expect(try await phaseTwo(decoded).error == .missingCaseBranch(tag))
        var session = CEKSession(try script(hex, arguments: 1), costModel: try model(.v3))
        session.run { _ in false }
        guard case .failed(.missingCaseBranch(tag)) = session.phase else {
            Issue.record("\(session.phase)")
            return
        }
    }

    /// The rewritten read-back gives what substituting by hand does.
    @Test(arguments: [
        ("[ (lam x (lam y [ x y ])) (con integer 5) ]", "(lam y [ (con integer 5) y ])"),
        ("[ (lam x (delay (constr 1 x (force x)))) (lam z z) ]", "(delay (constr 1 (lam z z) (force (lam z z))))"),
        ("[ (lam x (lam y (case y x (lam w x)))) (con unit ()) ]", "(lam y (case y (con unit ()) (lam w (con unit ()))))"),
        ("[ (force (builtin mkCons)) (con integer 3) ]", "[ (force (builtin mkCons)) (con integer 3) ]"),
        ("[ (builtin sliceByteString) (con integer 1) (con integer 2) ]", "[ (builtin sliceByteString) (con integer 1) (con integer 2) ]"),
        ("(constr 2 (con integer 1) (constr 0) (delay (error)))", "(constr 2 (con integer 1) (constr 0) (delay (error)))"),
    ])
    func readBack(source: String, expected: String) throws {
        #expect(try evaluate(program(source)).outcome.get() == program(expected).term)
    }
}

// MARK: — Depth

@Suite("Hostile scripts: depth")
struct HostileDepthTests {
    /// Continuations, closures and environments as deep as the budget allows.
    @Test(arguments: [
        "[ (lam s (force [ s s ])) (lam s (force [ s s ])) ]",
        "[ (lam s \(nested("force", 20, "[ s s ]"))) (lam s \(nested("force", 20, "[ s s ]"))) ]",
        "[ (lam s (lam v [ s s (delay v) ])) (lam s (lam v [ s s (delay v) ])) \(unit) ]",
        "[ (lam s (lam v [ s s (constr 0 v) ])) (lam s (lam v [ s s (constr 0 v) ])) \(unit) ]",
        "[ (lam s (lam v [ s s [ (builtin addInteger) v ] ])) (lam s (lam v [ s s [ (builtin addInteger) v ] ])) \(unit) ]",
        "[ (lam s (constr 0 [ s s ])) (lam s (constr 0 [ s s ])) ]",
        "[ (lam s (case [ s s ] s)) (lam s (case [ s s ] s)) ]",
    ])
    func runsOutOfBudgetNotStack(source: String) async throws {
        #expect(try onSmallStack { isOutOfBudget(try evaluate(program("[ (lam c \(source)) \(unit) ]"))) })
        guard case .outOfExBudget = try await phaseTwo(program("(lam c \(source))")).error else {
            Issue.record("Expected to run out of budget")
            return
        }
    }

    /// The same for a run being stepped, whose checkpoints hold on to states.
    @Test func steppingADeepRun() throws {
        let over = try onSmallStack {
            var session = CEKSession(
                try program("[ (lam s (force [ s s ])) (lam s (force [ s s ])) ]"), costModel: try model(.v3))
            session.run(limit: 30_000) { _ in false }
            session.stepBack()
            return session.depth > 4_000
        }
        #expect(over)
    }

    @Test(arguments: [5_000, 28_000, 400_000])
    func deepProgram(depth: Int) throws {
        let outcome = try onSmallStack {
            func delays(_ count: Int) -> Term<NamedDeBruijn> {
                (0..<count).reduce(.error) { body, _ in .delay(body) }
            }
            func run(_ term: Term<NamedDeBruijn>) throws -> CEKEvaluation {
                // Through flat, as a script arrives.
                let bytes = try FlatEncoder().encode(DeBruijnConverter().convertFromNamed(
                    NamedDeBruijnProgram(version: (1, 1, 0), term: term)))
                return try evaluate(FlatDecoder().decode(bytes))
            }
            let unused = try run(.apply(function: program("(lam x \(unit))").term, argument: delays(depth)))
            let returned = try run(delays(depth))
            let term = try returned.outcome.get()
            return (unused.succeeded, returned.succeeded, term == delays(depth), term == delays(depth + 1))
        }
        #expect(outcome == (true, true, true, false))
    }

    /// `twice (twice … (lam v (delay v)))`: 2^14 closures around a unit.
    @Test(arguments: [512, 8_192]) func closuresInClosures(kilobytes: Int) throws {
        let deep = chain(14, from: "(lam v (delay v))", step: { "[ (lam f (lam x [ f [ f x ] ])) \($0) ]" }, body: { "[ \($0) \(unit) ]" })
        let matches = try onSmallStack(kilobytes: kilobytes) {
            try evaluate(program(deep)).outcome.get() == program(nested("delay", 1 << 14, unit)).term
        }
        #expect(matches)
    }

    @Test func truncatedDeepProgram() throws {
        #expect(throws: (any Error).self) {
            try onSmallStack {
                let whole = try program("[ \(nested("delay", 28_000, "(error)")) (con integer 1) ]")
                let bytes = try FlatEncoder().encode(DeBruijnConverter().convertFromNamed(whole))
                _ = try FlatDecoder().decode(bytes.dropLast(2))
            }
        }
    }

    // MARK: Constants

    /// `(con <type> <value>)` in flat, from its type tags and its value's bits.
    private static func constant(_ tags: [UInt64], value: [Bool]) -> Data {
        var writer = BitWriter()
        for part: UInt64 in [1, 1, 0] { writer.writeBits(part, count: 8) }
        writer.writeBits(4, count: 4)
        for tag in tags {
            writer.writeBit(true)
            writer.writeBits(tag, count: 4)
        }
        writer.writeBit(false)
        for bit in value { writer.writeBit(bit) }
        return writer.finalize()
    }

    private static func lists(_ count: Int) -> [UInt64] { (0..<count).flatMap { _ in [7, 5] as [UInt64] } }
    private static func pairs(_ count: Int) -> [UInt64] { (0..<count).flatMap { _ in [7, 7, 6] as [UInt64] } }

    @Test(arguments: [
        constant(lists(6_000) + [4], value: [false]),
        constant(lists(6_000) + [4], value: Array(repeating: true, count: 6_000)),
        constant(lists(6_000) + [15], value: []),
        constant(pairs(4_000) + Array(repeating: 4, count: 4_001), value: []),
        constant(pairs(4_000), value: []),
        constant([7, 7, 6, 4] + lists(6_000) + [4], value: []),
    ])
    func deepConstantType(bytes: Data) throws {
        let failure = try onSmallStack {
            do { _ = try FlatDecoder().decode(bytes); return "decoded" } catch { return "\(error)" }
        }
        #expect(failure == "constantTypeTooDeep(limit: 64)")
    }

    @Test func deepConstantTypeInText() throws {
        #expect(throws: UPLCParseError.self) {
            try onSmallStack { _ = try program("(con \(nested("list", 6_000, "integer")) [])") }
        }
    }

    /// Everything that walks a constant copes with the deepest one accepted.
    @Test func deepestConstantAccepted() throws {
        let levels = UPLCType.maximumDepth
        let printed = try onSmallStack {
            let source = "(con \(nested("list", levels, "bool")) \(String(repeating: "[", count: levels))True\(String(repeating: "]", count: levels)))"
            let term = try evaluate(program(source)).outcome.get()
            let whole = NamedDeBruijnProgram(version: (1, 1, 0), term: term)
            let bytes = try FlatEncoder().encode(DeBruijnConverter().convertFromNamed(whole))
            let decoded = try FlatDecoder().decode(bytes)
            guard decoded.term == term, case .constant(let constant) = decoded.term else { return 0 }
            return PrettyPrinter().printCompact(decoded.term).count + PrettyPrinter().printConstantValue(constant).count
                + Int(constant.exMem())
        }
        #expect(printed > levels * 10)
    }

    // MARK: Data

    @Test(arguments: 0..<5) func serialiseDeepData(form: Int) throws {
        let same = try onSmallStack {
            var data = PlutusData.bigInt(.int(1))
            for _ in 0..<10_000 {
                var pairs = MapPairs<PlutusData, PlutusData>()
                switch form {
                case 0: data = .array([data])
                case 1: data = .indefiniteArray(IndefiniteList([data]))
                case 2: data = .constructor(Constr(tag: 121, fields: [data]))
                case 3:
                    pairs.append(key: .bigInt(.int(0)), value: data)
                    data = .map(pairs)
                default:
                    pairs.append(key: data, value: .bigInt(.int(0)))
                    data = .map(pairs)
                }
            }
            let term = Term<NamedDeBruijn>.apply(function: .builtin(.serialiseData), argument: .constant(.data(data)))
            var machine = CEKMachine(costModel: .placeholder())
            let result = try machine.run(NamedDeBruijnProgram(version: (1, 1, 0), term: term)).term
            _ = UPLCConstant.data(data).exMem()
            // Lists come out indefinite, whichever way they were written.
            let written = form == 0 ? asIndefinite(data) : data
            return result == .constant(.byteString(try written.toCBORData()))
        }
        #expect(same)
    }

    /// Lists of one list, with every level but the innermost value indefinite.
    private func asIndefinite(_ data: PlutusData) -> PlutusData {
        var depth = 0
        var inner = data
        while case .array(let items) = inner { inner = items[0]; depth += 1 }
        for _ in 0..<depth { inner = .indefiniteArray(IndefiniteList([inner])) }
        return inner
    }
}
