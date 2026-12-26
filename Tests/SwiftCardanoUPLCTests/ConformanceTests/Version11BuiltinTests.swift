import BigInt
import Foundation
import SwiftCardanoCore
import Testing
@testable import SwiftCardanoUPLC

// The builtins that came with protocol version 11: modular powers, `dropList`,
// arrays, multi-scalar multiplication and values. The official vectors are those
// of Plutus 1.73.0.0.

/// The vectors of one builtin or type, by path without the extension.
private func vectors(_ category: String) throws -> [URL] {
    let root = try #require(Bundle.module.url(
        forResource: "Resources/conformance/v3/builtin/\(category)", withExtension: nil))
    let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
    return files.compactMap { $0 as? URL }.filter { $0.pathExtension == "uplc" }
        .map { $0.deletingPathExtension() }.sorted { $0.path < $1.path }
}

private let categories: [(name: String, count: Int)] = [
    ("semantics/expModInteger", 86), ("semantics/dropList", 16), ("semantics/lengthOfArray", 2),
    ("semantics/listToArray", 2), ("semantics/indexArray", 3),
    ("semantics/bls12_381_G1_multiScalarMul", 24), ("semantics/bls12_381_G2_multiScalarMul", 24),
    ("semantics/insertCoin", 15), ("semantics/lookupCoin", 2), ("semantics/unionValue", 9),
    ("semantics/valueContains", 12), ("semantics/valueData", 6), ("semantics/unValueData", 28),
    ("semantics/scaleValue", 7), ("parser/array", 5), ("parser/value", 20),
    // `case` on a constant came with the same version.
    ("../term/constant-case", 26),
]

private func parse(_ source: String) throws -> NamedDeBruijnProgram {
    var parser = UPLCParser()
    let converter = DeBruijnConverter()
    return try converter.convertToNamed(try converter.convert(try parser.parse(source)))
}

private func plain(_ program: NamedDeBruijnProgram) throws -> DeBruijnProgram {
    try DeBruijnConverter().convertFromNamed(program)
}

/// Plutus's prices at protocol version 11. The vectors were made after the
/// prices of some of these builtins had been measured again, so those differ
/// from the ones in `defaultV3.json`.
private func model() throws -> CostModel {
    let url = try #require(Bundle.module.url(
        forResource: "Resources/costmodel/defaultV3", withExtension: "json"))
    let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    var table = json.compactMapValues { Int64("\($0)") }
    table.merge([
        "equalsByteString-cpu-arguments-constant": 30_623,
        "equalsByteString-cpu-arguments-intercept": 28_755,
        "equalsByteString-cpu-arguments-slope": 75,
        "divideInteger-cpu-arguments-model-arguments-c11": 960,
        "modInteger-cpu-arguments-model-arguments-c11": 960,
        "quotientInteger-cpu-arguments-model-arguments-c11": 960,
        "remainderInteger-cpu-arguments-model-arguments-c11": 960,
        "insertCoin-cpu-arguments-intercept": 390_841, "insertCoin-cpu-arguments-slope": 30_257,
        "insertCoin-memory-arguments-intercept": 47, "insertCoin-memory-arguments-slope": 27,
        "scaleValue-cpu-arguments-slope": 383_231,
        "scaleValue-memory-arguments-intercept": 14, "scaleValue-memory-arguments-slope": 29,
        "unValueData-cpu-arguments-c1": 128_595,
        "unValueData-memory-arguments-intercept": 14, "unValueData-memory-arguments-slope": 18,
        "unionValue-cpu-arguments-c10": 228_052, "unionValue-cpu-arguments-c01": 228_052,
        "unionValue-cpu-arguments-c11": 3,
        "unionValue-memory-arguments-intercept": 26, "unionValue-memory-arguments-slope": 29,
    ]) { $1 }
    return try CostModel.fromParameters(table, version: .v3, protocolMajorVersion: 11)
}

@Suite("Builtins from protocol version 11")
struct Version11BuiltinTests {
    @Test("every official vector gives the expected result, or failure, and cost", arguments: categories)
    func official(_ category: (name: String, count: Int)) throws {
        let model = try model()
        let vectors = try vectors(category.name)
        #expect(vectors.count == category.count)
        for vector in vectors {
            let name = Comment(rawValue: vector.lastPathComponent)
            func text(_ suffix: String) throws -> String {
                try String(contentsOf: vector.appendingPathExtension(suffix), encoding: .utf8)
            }
            let expected = try text("uplc.expected")
            guard let program = try? parse(try text("uplc")) else {
                #expect(expected.contains("parse/decode error"), name)
                continue
            }
            var machine = CEKMachine(budget: .unlimited, costModel: model)
            let evaluation = machine.evaluate(program)
            switch evaluation.outcome {
            case .failure(.outOfExBudget) where try text("budget.expected").contains("\(Int64.max)"):
                // Dropping so many items costs more than there can be. The
                // reference counts on; what it returns is checked, without
                // prices, by the conformance suite.
                break
            case .failure:
                #expect(expected.contains("evaluation failure"), name)
            case .success(let term):
                guard let result = try? parse(expected) else {
                    Issue.record("succeeded, but should be \(expected)")
                    continue
                }
                #expect(PrettyPrinter().printCompact(term) == PrettyPrinter().printCompact(result.term), name)
                let budget = try text("budget.expected").split { !$0.isNumber }.compactMap { Int64($0) }
                #expect([evaluation.consumedBudget.cpu, evaluation.consumedBudget.mem] == budget, name)
            }
        }
    }

    @Test("the official flat files hold what the text does, and are what we write", arguments: categories)
    func officialFlat(_ category: (name: String, count: Int)) throws {
        for vector in try vectors(category.name) {
            let name = Comment(rawValue: vector.lastPathComponent)
            guard let flat = try? Data(contentsOf: vector.appendingPathExtension("flat")),
                let program = try? parse(
                    try String(contentsOf: vector.appendingPathExtension("uplc"), encoding: .utf8))
            else { continue }
            let decoded = try FlatDecoder().decode(flat)
            #expect(PrettyPrinter().printCompactProgram(decoded)
                == PrettyPrinter().printCompactProgram(program), name)
            #expect(try FlatEncoder().encode(plain(program)) == flat, name)
        }
    }
}

// MARK: — Beyond the vectors

private func constant(_ source: String) throws -> UPLCConstant {
    guard case .constant(let constant) = try parse("(program 1.1.0 (con \(source)))").term else {
        throw MachineError.evaluationFailure
    }
    return constant
}

private func run(_ function: DefaultFunction, _ arguments: [UPLCConstant]) throws -> UPLCConstant {
    var term = Term<NamedDeBruijn>.builtin(function)
    for _ in 0..<function.forceCount { term = .force(term) }
    for argument in arguments { term = .apply(function: term, argument: .constant(argument)) }
    var machine = CEKMachine(budget: .unlimited, costModel: try model())
    guard case .constant(let result) = try machine.run(
        NamedDeBruijnProgram(version: (1, 1, 0), term: term)).term else { throw MachineError.evaluationFailure }
    return result
}

@Suite("Arrays and values")
struct ArrayAndValueTests {
    static let builtins: [DefaultFunction] = [
        .expModInteger, .dropList, .lengthOfArray, .listToArray, .indexArray,
        .bls12_381_G1_multiScalarMul, .bls12_381_G2_multiScalarMul, .insertCoin, .lookupCoin,
        .unionValue, .valueContains, .valueData, .unValueData, .scaleValue,
    ]

    @Test func availableFromVersion11() throws {
        #expect(Self.builtins.map(\.rawValue) == Array(87...100))
        for function in Self.builtins {
            let program = NamedDeBruijnProgram(version: (1, 0, 0), term: .builtin(function))
            for version in [PlutusVersion.v1, .v2, .v3] {
                #expect(throws: MachineError.self) {
                    try checkAvailability(of: program, version: version, protocolMajorVersion: 10)
                }
                try checkAvailability(of: program, version: version, protocolMajorVersion: 11)
            }
        }
    }

    @Test func everyVersionPricesThem() throws {
        for version in [PlutusVersion.v1, .v2, .v3] {
            let costs = CostModel.builtinCosts(version: version, protocolMajorVersion: 11) { _ in 1 }
            for function in Self.builtins {
                #expect(costs[function] != nil)
                #expect(CostModel.builtinCosts(version: version, protocolMajorVersion: 10) { _ in 1 }[function] == nil)
            }
        }
    }

    @Test(arguments: [
        "(array integer) [1, 2, 3]", "(array (list (pair bool bytestring))) [[(True, #00)], []]",
        "(array (array unit)) [[(), ()], []]",
        "(list value) [[(#aa, [(#, 1)])], []]", "(pair integer value) (1, [(#aa, [(#, 1)])])",
        "(list integer) [1, 2]", "(pair integer (list data)) (1, [I 1, B #00])", "value []",
        "value [(#, [(#, 123), (#bb, 50000)]), (#ffff, [(#aa, -10)])]",
    ])
    func textAndFlatRoundTrips(_ source: String) throws {
        let constant = try constant(source)
        let program = NamedDeBruijnProgram(version: (1, 1, 0), term: .constant(constant))
        #expect(try parse(PrettyPrinter().printCompactProgram(program)).term == program.term)
        #expect(try parse(PrettyPrinter().print(program)).term == program.term)
        #expect(try FlatDecoder().decode(FlatEncoder().encode(plain(program))).term == program.term)
    }

    /// The flat form of a value is held to the same rules as its text.
    @Test func flatValuesMustBeNormal() throws {
        func edited(_ source: String, _ edit: (inout Data) -> Void) throws -> Data {
            var data = try FlatEncoder().encode(plain(
                NamedDeBruijnProgram(version: (1, 1, 0), term: .constant(try constant(source)))))
            edit(&data)
            return data
        }
        let source = "value [(#aa, [(#aa, 1)])]"
        #expect(throws: Never.self) { try FlatDecoder().decode(edited(source) { _ in }) }
        // The quantity is the one byte 02: twice one, for the sign.
        #expect(throws: UPLCValueError.zeroQuantity) {
            try FlatDecoder().decode(edited(source) { $0[$0.lastIndex(of: 2)!] = 0 })
        }
        #expect(throws: UPLCValueError.keysOutOfOrder) {
            try FlatDecoder().decode(edited("value [(#aa, [(#aa, 1), (#bb, 1)])]") { $0[$0.firstIndex(of: 0xbb)!] = 0xaa })
        }
    }

    /// The maps against plain dictionaries, through additions and removals in
    /// no order.
    @Test func valuesAgreeWithDictionaries() throws {
        var random = SystemRandomNumberGenerator()
        var value = UPLCValue()
        var expected: [Data: [Data: BigInt]] = [:]
        func name() -> Data { Data((0..<Int.random(in: 0...2, using: &random)).map { _ in UInt8.random(in: 0...6, using: &random) }) }
        for step in 0..<4_000 {
            let currency = name(), token = name()
            // More goes in than comes out at first, and then the reverse.
            let isRemoval = Int.random(in: 0..<10, using: &random) < (step < 2_000 ? 2 : 8)
            let quantity = isRemoval ? BigInt(0) : BigInt(Int.random(in: -5...5, using: &random))
            value = try value.setting(token, in: currency, to: quantity)
            expected[currency, default: [:]][token] = quantity.isZero ? nil : quantity
            if expected[currency]!.isEmpty { expected[currency] = nil }

            #expect(value.quantity(of: token, in: currency) == quantity)
            #expect(value.count == expected.values.reduce(0) { $0 + $1.count })
            guard step % 100 == 0 else { continue }
            #expect(value.entries.map(\.currency) == expected.keys.sorted { $0.lexicographicallyPrecedes($1) })
            for (currency, tokens) in value.entries {
                #expect(tokens.map(\.token) == expected[currency]!.keys.sorted { $0.lexicographicallyPrecedes($1) })
                #expect(tokens.allSatisfy { expected[currency]![$0.token] == $0.quantity })
            }
            // The rebuilt value is the same one, and so are its sizes.
            let rebuilt = try UPLCValue(value.entries)
            #expect(rebuilt == value)
            #expect(rebuilt.depth == value.depth)
            #expect(try value.adding(try value.scaled(by: -1)) == UPLCValue())
        }
    }

    @Test func sharedDataMeasuredByItsNodes() throws {
        // Each level is used twice, so there are over 2^60 nodes.
        var data = PlutusData.bytes(try Bytes(from: Data()))
        for _ in 0..<60 { data = .array([data, data]) }
        var machine = CEKMachine(budget: .restricted, costModel: try model())
        let evaluation = machine.evaluate(NamedDeBruijnProgram(
            version: (1, 1, 0), term: .apply(function: .builtin(.unValueData), argument: .constant(.data(data)))))
        guard case .failure(.outOfExBudget) = evaluation.outcome else {
            Issue.record("\(evaluation.outcome)")
            return
        }
    }

    @Test func dropListTakesItemsFromBothParts() throws {
        // Three items added in front of three that came as an array.
        let list = [3, 2, 1].reduce(ConstantList([4, 5, 6].map { .integer(BigInt($0)) })) {
            $0.adding(.integer(BigInt($1)))
        }
        for count in 0...7 {
            let rest = list.removingFirst(count)
            #expect(rest.array == Array(list.array.dropFirst(count)))
            #expect(rest.count == max(0, 6 - count))
        }
        let all = UPLCConstant.list(.integer, list)
        #expect(try run(.dropList, [.integer(-3), all]) == all)
        #expect(try run(.dropList, [.integer(2), all]) == .list(.integer, list.removingFirst(2)))
    }

    @Test func caseOnAConstantFromVersion11() throws {
        let program = try parse("(program 1.1.0 (case (con bool True) (con integer 0) (con integer 1)))")
        for (version, passes) in [(10, false), (11, true)] {
            var machine = CEKMachine(costModel: try model().running(.v3, protocolMajorVersion: version))
            #expect(((try? machine.run(program)) != nil) == passes)
        }
    }

    /// A modulus of one is looked at before how large the others are.
    @Test func orderOfTheChecksOfExpModInteger() throws {
        let large = UPLCConstant.integer(BigInt(1) << 9_000)
        #expect(try run(.expModInteger, [large, large, .integer(1)]) == .integer(0))
        #expect(throws: MachineError.self) { try run(.expModInteger, [large, .integer(1), .integer(5)]) }
        #expect(try run(.expModInteger, [.integer(-3), .integer(-1), .integer(7)]) == .integer(2))
    }
}
