import BigInt
import Foundation
import OrderedCollections
import SwiftBLST
import SwiftCardanoCore
import Testing
@testable import SwiftCardanoUPLC

// Places where a script, a program or a transaction must be treated the way the
// ledger treats it.

private func program(_ source: String, version: String = "1.1.0") throws -> NamedDeBruijnProgram {
    var parser = UPLCParser()
    let converter = DeBruijnConverter()
    return try converter.convertToNamed(converter.convert(parser.parse("(program \(version) \(source))")))
}

private func model(_ version: PlutusVersion) throws -> CostModel {
    version == .v3
        ? try CostModelConformanceTests.defaultV3Model()
        : try CostModel.fromParameters(CostModelVariantTests.table(for: version), version: version)
}

private func run(_ source: String, _ version: PlutusVersion = .v3) throws -> Term<NamedDeBruijn> {
    var machine = CEKMachine(costModel: try model(version))
    return try machine.run(program(source)).term
}

private func fails(_ source: String, _ version: PlutusVersion = .v3) -> Bool {
    (try? run(source, version)) == nil
}

private func constant(_ source: String) throws -> UPLCConstant {
    guard case .constant(let constant) = try program("(con \(source))").term else {
        throw MachineError.evaluationFailure
    }
    return constant
}

private func hex(_ text: String) -> Data {
    let digits = Array(text)
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...($0 + 1)]), radix: 16)! })
}

// MARK: — Builtins

@Suite("Ledger rules: builtins")
struct LedgerBuiltinTests {
    @Test func consByteStringByVersion() throws {
        for (number, byte) in [("65", "41"), ("256", "00"), ("321", "41"), ("-1", "ff"), ("-256", "00")] {
            let source = "[ (builtin consByteString) (con integer \(number)) (con bytestring #02) ]"
            for version in [PlutusVersion.v1, .v2] {
                #expect(try run(source, version) == .constant(constant("bytestring #\(byte)02")))
            }
            #expect(fails(source) == (number != "65"))
        }
    }

    /// The element must have the list's type, all the way down.
    @Test(arguments: [
        ("(con (list integer) [1])", "(con (list (list integer)) [])", true),
        ("(con (list bool) [])", "(con (list (list integer)) [])", false),
        ("(con (pair integer bool) (1, True))", "(con (list (pair integer integer)) [])", false),
        ("(con integer 1)", "(con (list data) [])", false),
        ("(con bls12_381_G1_element 0x\(infinity(48)))", "(con (list bls12_381_G1_element) [])", true),
        ("(con bls12_381_G1_element 0x\(infinity(48)))", "(con (list bls12_381_G2_element) [])", false),
    ])
    func mkConsChecksTheWholeType(element: String, list: String, passes: Bool) {
        #expect(fails("[ (force (builtin mkCons)) \(element) \(list) ]") != passes)
    }

    @Test(arguments: [
        ("listData", "(con (list integer) [])"), ("mapData", "(con (list data) [])"),
        ("mapData", "(con (list (pair data integer)) [])"),
    ])
    func emptyListOfTheWrongType(builtin: String, list: String) {
        #expect(fails("[ (builtin \(builtin)) \(list) ]"))
        #expect(fails("[ (builtin constrData) (con integer 0) (con (list integer) []) ]"))
        #expect(fails("[ (builtin writeBits) (con bytestring #00) (con (list data) []) (con bool True) ]"))
    }

    /// However data was written, it is serialised in one form.
    @Test func serialiseDataIsCanonical() throws {
        let number = PlutusData.bigInt(.int(1))
        let cases: [(PlutusData, String)] = [
            (.array([]), "80"), (.indefiniteArray(IndefiniteList([])), "80"),
            (.array([number]), "9f01ff"), (.indefiniteArray(IndefiniteList([number])), "9f01ff"),
            (.constructor(Constr(tag: 0, fields: [], useIndefiniteList: true)), "d87980"),
            (.constructor(Constr(tag: 0, fields: [number], useIndefiniteList: false)), "d8799f01ff"),
            (.constructor(Constr(tag: 7, fields: [.array([number])], useIndefiniteList: false)), "d905009f9f01ffff"),
            (.constructor(Constr(tag: 200, fields: [number], useIndefiniteList: false)), "d8668218c89f01ff"),
            (.map(MapPairs([(number, .array([number]))])), "a1019f01ff"),
        ]
        for (data, expected) in cases {
            var machine = CEKMachine(costModel: .placeholder())
            let result = try machine.run(NamedDeBruijnProgram(
                version: (1, 0, 0),
                term: .apply(function: .builtin(.serialiseData), argument: .constant(.data(data)))))
            #expect(result.term == .constant(.byteString(hex(expected))), "\(data)")
        }
    }

    @Test(arguments: ["G1", "G2"]) func hashToGroupTagLength(group: String) {
        func source(_ length: Int) -> String {
            "[ (builtin bls12_381_\(group)_hashToGroup) (con bytestring #) "
                + "(con bytestring #\(String(repeating: "61", count: length))) ]"
        }
        #expect(!fails(source(255)))
        #expect(fails(source(256)))
    }

    /// Text is its UTF-8 bytes: a byte order mark counts, and two ways of
    /// writing an accented letter differ.
    @Test func stringsAreTheirBytes() throws {
        #expect(try run("[ (builtin encodeUtf8) [ (builtin decodeUtf8) (con bytestring #efbbbf41) ] ]")
            == .constant(constant("bytestring #efbbbf41")))
        #expect(try run("""
            [ (builtin equalsString) [ (builtin decodeUtf8) (con bytestring #c3a9) ] \
            [ (builtin decodeUtf8) (con bytestring #65cc81) ] ]
            """) == .constant(.bool(false)))
        #expect(UPLCConstant.string("\u{e9}") != .string("e\u{301}"))
        #expect(fails("[ (builtin decodeUtf8) (con bytestring #ff) ]"))
        #expect(fails("[ (builtin decodeUtf8) (con bytestring #eda080) ]"))
        #expect(try run("[ (builtin decodeUtf8) (con bytestring #efbfbd) ]") == .constant(.string("\u{fffd}")))
    }

    /// The ledger fails a script for these from protocol version 11.
    @Test func constrDataBeyond64Bits() throws {
        func source(_ tag: String) -> String { "[ (builtin constrData) (con integer \(tag)) (con (list data) []) ]" }
        #expect(!fails(source("18446744073709551615")))
        for tag in ["18446744073709551616", "-1"] { #expect(fails(source(tag))) }
    }

    /// Keys and signatures that CryptoKit and libsodium judge differently.
    /// The ledger uses libsodium.
    @Test func ed25519RefusesSmallOrderPoints() throws {
        // The neutral point as key and as R, with S zero: the equation holds.
        let neutral = "01" + String(repeating: "00", count: 31)
        #expect(try run("""
            [ (builtin verifyEd25519Signature) (con bytestring #\(neutral)) (con bytestring #61) \
            (con bytestring #\(neutral)\(String(repeating: "00", count: 32))) ]
            """) == .constant(.bool(false)))
    }

    @Test func divisionRounds() throws {
        for (a, b) in [-7, -6, 0, 6, 7].flatMap({ a in [-3, 3].map { (a, $0) } }) {
            for (name, expected) in [
                ("divideInteger", Int((Double(a) / Double(b)).rounded(.down))),
                ("modInteger", a - b * Int((Double(a) / Double(b)).rounded(.down))),
                ("quotientInteger", a / b), ("remainderInteger", a % b),
            ] {
                #expect(try run("[ (builtin \(name)) (con integer \(a)) (con integer \(b)) ]")
                    == .constant(.integer(BigInt(expected))), "\(name) \(a) \(b)")
            }
        }
    }

    /// The fast versions agree with moving one bit at a time.
    @Test func shiftsAndRotations() throws {
        let samples: [[UInt8]] = [[], [0x81], [0x12, 0xff, 0x00, 0x9a, 0x01]]
        for bytes in samples {
            let bits = bytes.flatMap { byte in (0..<8).map { byte >> (7 - $0) & 1 } }
            func packed(_ bits: [UInt8]) -> Data {
                Data(stride(from: 0, to: bits.count, by: 8).map { start in
                    bits[start..<(start + 8)].reduce(0) { $0 << 1 | $1 }
                })
            }
            for amount in -45...45 {
                let shifted = bits.indices.map { bits.indices.contains($0 + amount) ? bits[$0 + amount] : 0 }
                let rotated = bits.indices.map { bits[(($0 + amount) % bits.count + bits.count) % bits.count] }
                let text = bytes.map { String(format: "%02x", $0) }.joined()
                for (name, expected) in [("shiftByteString", shifted), ("rotateByteString", rotated)] {
                    #expect(try run("[ (builtin \(name)) (con bytestring #\(text)) (con integer \(amount)) ]")
                        == .constant(.byteString(packed(expected))), "\(name) \(text) \(amount)")
                }
                // A whole number of turns more, far beyond 64 bits.
                let turns = BigInt(bits.count) * (BigInt(1) << 200)
                for amount in [turns + BigInt(amount), BigInt(amount) - turns] where !bits.isEmpty {
                    #expect(try run("[ (builtin rotateByteString) (con bytestring #\(text)) (con integer \(amount)) ]")
                        == .constant(.byteString(packed(rotated))))
                }
            }
        }
    }
}

private func infinity(_ count: Int) -> String { "c0" + String(repeating: "00", count: count - 1) }

// MARK: — Terms

@Suite("Ledger rules: programs")
struct LedgerProgramTests {
    /// Without a price in the chain's parameters, V1 and V2 scripts cannot use
    /// them. With one, that is what they cost.
    @Test(arguments: [PlutusVersion.v1, .v2]) func constructorsInOlderVersions(version: PlutusVersion) throws {
        let names = [
            "cekConstrCost-exBudgetCPU", "cekConstrCost-exBudgetMemory",
            "cekCaseCost-exBudgetCPU", "cekCaseCost-exBudgetMemory",
        ]
        var table = try CostModelVariantTests.table(for: version)
        for name in names { table[name] = nil }
        var machine = CEKMachine(costModel: try CostModel.fromParameters(table, version: version))
        for source in ["(constr 0)", "(case (constr 0) (con unit ()))"] {
            guard case .failure(.unavailable) = machine.evaluate(try program(source)).outcome else {
                Issue.record("\(source) ran")
                return
            }
        }

        for name in names { table[name] = 1_000 }
        func cost(_ price: Int64) throws -> Int64 {
            table["cekConstrCost-exBudgetCPU"] = price
            var machine = CEKMachine(costModel: try CostModel.fromParameters(table, version: version))
            return machine.evaluate(try program("(constr 0)")).consumedBudget.cpu
        }
        #expect(try cost(5_000) - cost(1_000) == 4_000)
    }

    private func available(
        _ source: String, _ version: PlutusVersion, _ protocolVersion: Int, core: String = "1.1.0"
    ) throws -> Bool {
        do {
            try checkAvailability(
                of: program(source, version: core), version: version, protocolMajorVersion: protocolVersion)
            return true
        } catch MachineError.unavailable {
            return false
        }
    }

    /// The first protocol version with each, for V1, V2 and V3.
    @Test(arguments: [
        ("addInteger", 5, 7, 9), ("mkNilPairData", 5, 7, 9), ("serialiseData", 11, 7, 9),
        ("verifyEcdsaSecp256k1Signature", 11, 8, 9), ("integerToByteString", 11, 10, 9),
        ("bls12_381_G1_add", 11, 11, 9), ("keccak_256", 11, 11, 9), ("ripemd_160", 11, 11, 10),
        ("andByteString", 11, 11, 10),
    ])
    func builtinIntroductions(name: String, v1: Int, v2: Int, v3: Int) throws {
        // Never run, and still not allowed.
        let source = "(delay (builtin \(name)))"
        for (version, introduced) in [(PlutusVersion.v1, v1), (.v2, v2), (.v3, v3)] {
            for protocolVersion in 5...12 {
                #expect(
                    try available(source, version, protocolVersion, core: "1.0.0") == (protocolVersion >= introduced),
                    "\(name) in \(version) under \(protocolVersion)")
            }
        }
    }

    @Test func languageVersions() throws {
        for version in [PlutusVersion.v1, .v2] {
            #expect(try !available("(error)", version, 10))
            #expect(try available("(error)", version, 11))
        }
        #expect(try available("(error)", .v3, 9))
        #expect(try !available("(error)", .v3, 9, core: "1.2.0"))
        #expect(try !available("(error)", .v3, 9, core: "2.0.0"))
        #expect(try !available("(delay (constr 0))", .v3, 9, core: "1.0.0"))
        #expect(try !available("(delay (case (error)))", .v3, 9, core: "1.0.0"))
    }

    @Test func unboundVariables() throws {
        func check(_ term: Term<NamedDeBruijn>, _ protocolVersion: Int) throws {
            try checkAvailability(
                of: NamedDeBruijnProgram(version: (1, 1, 0), term: term), version: .v3,
                protocolMajorVersion: protocolVersion)
        }
        func variable(_ index: UInt) -> Term<NamedDeBruijn> {
            .var(NamedDeBruijn(text: "x", index: DeBruijn(index)))
        }
        func lambda(_ body: Term<NamedDeBruijn>) -> Term<NamedDeBruijn> {
            .lambda(parameterName: NamedDeBruijn(text: "x", index: DeBruijn(0)), body: body)
        }
        try check(lambda(lambda(variable(2))), 10)
        for index in [UInt(0), 3, .max] {
            #expect(throws: MachineError.openTermEvaluated(DeBruijn(index))) {
                try check(lambda(lambda(.delay(variable(index)))), 10)
            }
        }
        // Inside constr and case only from protocol version 12.
        let terms: [Term<NamedDeBruijn>] = [
            .constr(tag: 0, fields: [variable(1)]),
            .case(argument: variable(1), branches: []),
            .case(argument: .error, branches: [.delay(variable(1))]),
        ]
        for term in terms {
            try check(term, 11)
            #expect(throws: MachineError.openTermEvaluated(DeBruijn(1))) { try check(term, 12) }
        }
    }
}

// MARK: — Flat

@Suite("Ledger rules: flat decoding")
struct LedgerFlatTests {
    private struct Bits {
        var bits: [Bool] = []
        mutating func add(_ value: UInt64, _ count: Int) {
            for shift in (0..<count).reversed() { bits.append(value >> UInt64(shift) & 1 == 1) }
        }
        /// The bits, then the filler and `trailing`.
        func bytes(trailing: [UInt8] = []) -> Data {
            var bits = bits
            repeat { bits.append(bits.count % 8 == 7) } while bits.count % 8 != 0
            return Data(stride(from: 0, to: bits.count, by: 8).map { start in
                bits[start..<(start + 8)].reduce(UInt8(0)) { $0 << 1 | ($1 ? 1 : 0) }
            } + trailing)
        }
    }

    /// `(program 1.1.0 (con <tags> <value>))`.
    private func constant(tags: [UInt64], _ value: (inout Bits) -> Void = { _ in }) -> Bits {
        var bits = Bits()
        for number in [1, 1, 0] { bits.add(UInt64(number), 8) }
        bits.add(4, 4)
        for tag in tags { bits.add(1, 1); bits.add(tag, 4) }
        bits.add(0, 1)
        value(&bits)
        return bits
    }

    private func error(_ bytes: Data) -> FlatDecodingError? {
        do { _ = try FlatDecoder().decode(bytes); return nil } catch { return error as? FlatDecodingError }
    }

    @Test func nothingFollowsTheProgram() {
        let unit = constant(tags: [3])
        #expect(error(unit.bytes()) == nil)
        #expect(error(unit.bytes(trailing: [0])) == .trailingBytes)
        #expect(error(unit.bytes(trailing: [1])) == .trailingBytes)
        // Without its `1` bit the filler has no end.
        #expect(error(Data(unit.bytes().dropLast()) + [unit.bytes().last! & 0xFE, 0]) == .missingEndMarker)
    }

    /// The tags spell one type, with every application marked.
    @Test func constantTypes() {
        let empty: (inout Bits) -> Void = { $0.add(0, 1) }
        #expect(error(constant(tags: [7, 5, 0], empty).bytes()) == nil)
        #expect(error(constant(tags: [7, 5, 7, 7, 6, 0, 8], empty).bytes()) == nil)
        let wrong: [[UInt64]] = [
            [5, 0], [7, 5, 0, 0], [3, 3], [7, 5, 7, 7, 0, 6, 8], [7, 7, 5, 0, 0], [7, 7, 6, 0], [7], [],
        ]
        for tags in wrong {
            #expect(throws: (any Error).self, "\(tags)") {
                try FlatDecoder().decode(constant(tags: tags, empty).bytes())
            }
        }
    }

    /// Plutus defines no way to read one, though an empty list of them is fine.
    @Test(arguments: [UInt64(9), 10, 11]) func blsConstants(tag: UInt64) throws {
        guard case .unsupportedConstant = error(constant(tags: [tag]) { $0.add(0, 64) }.bytes()) else {
            Issue.record("decoded")
            return
        }
        #expect(error(constant(tags: [7, 5, tag]) { $0.add(0, 1) }.bytes()) == nil)
    }

    @Test func blsConstantsAreNotEncoded() throws {
        let point = try BLSG1Element(compressed: hex(infinity(48)))
        for constant in [UPLCConstant.bls12_381G1Element(point), .bls12_381MlResult(Data(count: 576))] {
            #expect(throws: FlatDecodingError.self) {
                try FlatEncoder().encode(DeBruijnProgram(version: (1, 1, 0), term: .constant(constant)))
            }
        }
    }

    /// Units take no bits, so pairs of pairs of units come for free: here each
    /// bit is worth 31 values.
    @Test func constantsThatTakeNoRoom() {
        let small = constant(tags: [7, 5] + pairs(4)) { bits in
            for _ in 0..<20_000 { bits.add(1, 1) }
            bits.add(0, 1)
        }
        guard case .constantsTooLarge = error(small.bytes()) else {
            Issue.record("decoded")
            return
        }
        #expect(error(constant(tags: [7, 5, 3]) { bits in
            for _ in 0..<20_000 { bits.add(1, 1) }
            bits.add(0, 1)
        }.bytes()) == nil)
    }

    /// The tags of pairs of pairs of units.
    private func pairs(_ levels: Int) -> [UInt64] {
        levels == 0 ? [3] : [7, 7, 6] + pairs(levels - 1) + pairs(levels - 1)
    }

    @Test func naturalsBeyond64Bits() {
        func constr(_ groups: [UInt64]) -> Data {
            var bits = Bits()
            for number in [1, 1, 0] { bits.add(UInt64(number), 8) }
            bits.add(8, 4)
            for group in groups { bits.add(group, 8) }
            bits.add(0, 1)
            return bits.bytes()
        }
        let nine = [UInt64](repeating: 0xFF, count: 9)
        #expect(error(constr(nine + [1])) == nil)
        let tooLong: [[UInt64]] = [[2], [0x81, 0], [0x80, 1]]
        for last in tooLong {
            #expect(error(constr(nine + last)) == .integerOverflow)
        }
    }

    /// Whole numbers of every length around a machine word, both signs.
    @Test func integersRoundTrip() throws {
        for bits in Array(0...10) + Array(55...75) + Array(120...135) + [1_000] {
            for number in [BigInt(1) << bits, (BigInt(1) << bits) - 1, -(BigInt(1) << bits)] {
                let program = DeBruijnProgram(version: (1, 0, 0), term: .constant(.integer(number)))
                let encoded = try FlatEncoder().encode(program)
                #expect(try FlatDecoder().decode(encoded).term == .constant(.integer(number)))
                // In as few groups of seven bits as hold it.
                let zigzag = number < 0 ? -2 * number - 1 : 2 * number
                let groups = max(1, (zigzag.bitWidth - 1 + 6) / 7)
                #expect(encoded.count == (24 + 4 + 6 + groups * 8) / 8 + 1)
            }
        }
    }

    @Test func textKeepsItsBytes() throws {
        for text in ["\u{feff}A", "e\u{301}", "\u{e9}"] {
            let program = DeBruijnProgram(version: (1, 0, 0), term: .constant(.string(text)))
            #expect(try FlatDecoder().decode(FlatEncoder().encode(program)).term == .constant(.string(text)))
        }
    }

    @Test func envelopes() throws {
        #expect(try extractFlatBytes(from: hex("43010203")) == hex("010203"))
        #expect(try extractFlatBytes(from: hex("5803010203"), version: .v3) == hex("010203"))
        #expect(try extractFlatBytes(from: hex("590003010203"), version: .v3) == hex("010203"))
        // Bytes after it are ignored before V3 and refused from it on.
        #expect(try extractFlatBytes(from: hex("4301020304"), version: .v2) == hex("010203"))
        #expect(throws: MachineError.self) { try extractFlatBytes(from: hex("4301020304"), version: .v3) }
        for script in ["", "01", "010203", "830102", "430102", "5f4101ff", "58", "5bffffffffffffffff00"] {
            #expect(throws: MachineError.self, "\(script)") { try extractFlatBytes(from: hex(script)) }
        }
        // A slice does not start at index zero.
        #expect(try extractFlatBytes(from: hex("0043010203").dropFirst()) == hex("010203"))
    }
}

// MARK: — Text

@Suite("Ledger rules: textual programs")
struct LedgerTextTests {
    @Test(arguments: [
        "", "plain", "say \"hi\"", "back\\slash", "line\nbreak\ttab\r", "\u{0}1", "\u{7f}", "é e\u{301} 漢字 🎉",
        "\u{202e}right to left", "\u{feff}", "\"\u{301}", "\\\"", "a -- b", "( [ , ] )", "\u{1}\u{2}3",
    ])
    func stringsRoundTrip(text: String) throws {
        let term = Term<NamedDeBruijn>.constant(.string(text))
        let list = Term<NamedDeBruijn>.constant(.list(.string, [.string(text), .string("x")]))
        #expect(try program(PrettyPrinter().printCompact(term)).term == term)
        // What a list prints parses as what it holds, value by value.
        let printed = PrettyPrinter().printConstantValue(.list(.string, [.string(text)]))
        #expect(try constant("(list string) \(printed)") == .list(.string, [.string(text)]))
        #expect(PrettyPrinter().printCompact(list).unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x202e })
    }

    @Test(arguments: [
        (#""\65\&5""#, "A5"), (#""\x41\o101""#, "AA"), (#""\SOH\SO\&H\DEL""#, "\u{1}\u{e}H\u{7f}"), (#""\^A""#, "\u{1}"),
        (#""\a\b\f\v""#, "\u{7}\u{8}\u{c}\u{b}"),
    ])
    func escapes(literal: String, text: String) throws {
        #expect(try constant("string \(literal)") == .string(text))
    }

    @Test(arguments: [#""\q""#, #""\1114112""#, #""open"#, #""\"#, "bare", #""\xd800""#]) func badStrings(literal: String) {
        #expect(throws: (any Error).self) { try constant("string \(literal)") }
    }

    @Test func constructorNumbers() throws {
        for tag in [UInt64(0), 1, 6, 7, 121, 122, 127, 128, 1280, 1_401, .max] {
            let data = PlutusData.constructor(Constr(tag: tag, fields: [.bigInt(.int(1))]))
            #expect(PrettyPrinter().printPlutusData(data) == "Constr \(tag) [I 1]")
            #expect(try constant("data (Constr \(tag) [I 1])") == .data(data))
        }
    }

    /// Text that would not fit in memory stops, and says that it did.
    @Test(.timeLimit(.minutes(1))) func printingIsBounded() {
        var term = Term<NamedDeBruijn>.constant(.unit)
        var data = PlutusData.bigInt(.int(1))
        for _ in 0..<200 {
            term = .constr(tag: 0, fields: [term, term])
            data = .array([data, data])
        }
        let printer = PrettyPrinter(maximumLength: 10_000)
        for text in [printer.printCompact(term), printer.printNamedDeBruijn(term), printer.printPlutusData(data), printer.printConstant(.data(data))] {
            #expect(text.utf8.count < 20_000)
            #expect(text.hasSuffix(PrettyPrinter.truncationMark))
        }
    }

    @Test func everyBuiltinHasAName() throws {
        for function in DefaultFunction.allCases {
            let term = Term<NamedDeBruijn>.builtin(function)
            #expect(try program(PrettyPrinter().printCompact(term)).term == term)
        }
    }
}

// MARK: — Time

/// Work that costs a script the same must take about the same, whatever the
/// size of what it works on, and decoding must take time in line with its input.
@Suite("Ledger rules: time", .serialized)
struct LedgerTimeTests {
    /// How many times longer `work` takes at `size * 8` than at `size`: about 8
    /// when linear and 64 when quadratic. The best of several runs, as other
    /// tests run at the same time.
    private func growth(_ size: Int, _ work: (Int) throws -> Void) rethrows -> Double {
        func best(_ size: Int) throws -> Duration {
            let clock = ContinuousClock()
            return try (0..<5).map { _ in try clock.measure { try work(size) } }.min()!
        }
        return try best(size * 8) / best(size)
    }

    /// The end of a list is not a copy of the rest of it.
    @Test func takingListsApartAndBuildingThem() throws {
        func machine(_ list: UPLCConstant, _ steps: Int) throws {
            var term = Term<NamedDeBruijn>.constant(list)
            for step in 0..<steps {
                term = step % 2 == 0
                    ? .apply(function: .force(.builtin(.tailList)), argument: term)
                    : .apply(
                        function: .apply(function: .force(.builtin(.mkCons)), argument: .constant(.integer(1))),
                        argument: term)
            }
            // `nullList` keeps the result itself from being written out.
            var machine = CEKMachine(costModel: .placeholder())
            #expect(try machine.run(NamedDeBruijnProgram(
                version: (1, 1, 0), term: .apply(function: .force(.builtin(.nullList)), argument: term)
            )).term == .constant(.bool(false)))
        }
        let lists = Dictionary(uniqueKeysWithValues: [20_000, 160_000].map {
            ($0, UPLCConstant.list(.integer, [UPLCConstant](repeating: .integer(1), count: $0)))
        })
        #expect(try growth(20_000) { try machine(lists[$0]!, 400) } < 4)
    }

    /// `insertCoin` costs nearly the same whatever the size of the value.
    @Test func insertingIntoLargeValues() throws {
        func name(_ number: Int) -> Data { withUnsafeBytes(of: UInt32(number).bigEndian) { Data($0) } }
        let values = try Dictionary(uniqueKeysWithValues: [10_000, 80_000].map { size in
            (size, UPLCConstant.value(try UPLCValue((0..<size).map { (name($0), [(Data(), BigInt(1))]) })))
        })
        func insert(into size: Int) throws {
            var term = Term<NamedDeBruijn>.constant(values[size]!)
            for step in 0..<400 {
                term = [
                    .constant(.byteString(name(step * 7))), .constant(.byteString(Data([1]))),
                    .constant(.integer(1)), term,
                ].reduce(.builtin(.insertCoin)) { .apply(function: $0, argument: $1) }
            }
            // `lookupCoin` keeps the result itself from being written out.
            term = [.constant(.byteString(name(7))), .constant(.byteString(Data([1]))), term]
                .reduce(.builtin(.lookupCoin)) { .apply(function: $0, argument: $1) }
            var machine = CEKMachine(costModel: .placeholder())
            #expect(try machine.run(NamedDeBruijnProgram(version: (1, 1, 0), term: term)).term
                == .constant(.integer(1)))
        }
        #expect(try growth(10_000) { try insert(into: $0) } < 4)
    }

    @Test func decodingNestedTerms() throws {
        let programs = try Dictionary(uniqueKeysWithValues: [1_000, 8_000].map { size in
            var term = Term<DeBruijn>.constant(.unit)
            for _ in 0..<size { term = .constr(tag: 0, fields: [.error, term, .error]) }
            return (size, try FlatEncoder().encode(DeBruijnProgram(version: (1, 1, 0), term: term)))
        })
        #expect(try growth(1_000) { _ = try FlatDecoder().decode(programs[$0]!) } < 32)
    }

    @Test func longIntegers() throws {
        let programs = Dictionary(uniqueKeysWithValues: [40_000, 320_000].map {
            ($0, DeBruijnProgram(version: (1, 0, 0), term: .constant(.integer(BigInt(1) << $0 - 1))))
        })
        #expect(try growth(40_000) { _ = try FlatEncoder().encode(programs[$0]!) } < 32)
        let encoded = try programs.mapValues { try FlatEncoder().encode($0) }
        #expect(try growth(40_000) { _ = try FlatDecoder().decode(encoded[$0]!) } < 32)
    }
}
