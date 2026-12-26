import BigInt
import Foundation
import OrderedCollections
import SwiftCardanoCore

/// Errors thrown during UPLC text parsing.
public enum UPLCParseError: Error, Sendable {
    case unexpectedEnd
    case unexpectedToken(String)
    case unknownBuiltin(String)
    case invalidVersion(String)
    case invalidConstant(String)
    case invalidInteger(String)
}

/// Parses textual UPLC format into a `NamedProgram`.
///
/// Supports all term forms:
/// ```
/// (program 1.0.0 <term>)
/// ```
public struct UPLCParser: Sendable {
    private var uniqueCounter: Int = 0

    public init() {}

    /// Parse textual UPLC source into a named program.
    public mutating func parse(_ source: String) throws -> NamedProgram {
        var tokens = Tokens(tokenize(source))
        return try parseProgram(&tokens)
    }

    // MARK: — Tokenizer

    /// Splits the source into words, brackets, commas and string literals.
    ///
    /// It goes by Unicode scalar. A `Character` can be several of them, so a
    /// quote followed by an accent, say, would not be seen to be a quote.
    private func tokenize(_ source: String) -> [String] {
        var tokens = [String]()
        var current = String.UnicodeScalarView()
        func endWord() {
            if !current.isEmpty { tokens.append(String(current)) }
            current = String.UnicodeScalarView()
        }
        var input = source.unicodeScalars.makeIterator()
        while let scalar = input.next() {
            switch scalar {
            case "\"":
                endWord()
                current.append(scalar)
                while let scalar = input.next() {
                    current.append(scalar)
                    if scalar == "\"" { break }
                    // Whatever follows a backslash, it does not end the string.
                    if scalar == "\\", let escaped = input.next() { current.append(escaped) }
                }
                endWord()
            case "-" where current.elementsEqual(CollectionOfOne("-")):
                // A comment, to the end of the line.
                current = String.UnicodeScalarView()
                while let scalar = input.next(), scalar != "\n" {}
            case ",", "(", ")", "[", "]":
                endWord()
                tokens.append(String(scalar))
            case _ where scalar.properties.isWhitespace:
                endWord()
            default:
                current.append(scalar)
            }
        }
        endWord()
        return tokens
    }

    // MARK: — Top-level parser

    private mutating func parseProgram(_ tokens: inout Tokens) throws -> NamedProgram {
        try consume("(", in: &tokens)
        try consumeKeyword("program", in: &tokens)
        let versionStr = try next(&tokens)
        let version = try parseVersion(versionStr)
        let term = try parseTerm(&tokens)
        try consume(")", in: &tokens)
        return NamedProgram(version: version, term: term)
    }

    private func parseVersion(_ s: String) throws -> (UInt, UInt, UInt) {
        let parts = s.split(separator: ".")
        guard parts.count == 3,
              let major = UInt(parts[0]),
              let minor = UInt(parts[1]),
              let patch = UInt(parts[2]) else {
            throw UPLCParseError.invalidVersion(s)
        }
        return (major, minor, patch)
    }

    // MARK: — Term parser

    /// Parses one term with an explicit frame stack rather than recursion, so
    /// deeply nested programs cannot overflow the call stack. Tokens are
    /// consumed, names created, and errors thrown in exactly the order a
    /// recursive descent would.
    private mutating func parseTerm(_ tokens: inout Tokens) throws -> Term<Name> {
        var frames: [ParseFrame] = []
        // The fields and branches being collected, innermost last, kept out of
        // the frames so that adding one never copies the others.
        var children: [[Term<Name>]] = []
        while true {
            var term: Term<Name>
            parse: do {
                guard let tok = tokens.first else { throw UPLCParseError.unexpectedEnd }

                if tok == "error" {
                    tokens.removeFirst()
                    term = .error
                    break parse
                }

                // Application syntax: [f x ...] — left-associative currying
                if tok == "[" {
                    tokens.removeFirst() // consume "["
                    frames.append(.bracket(applied: nil))
                    continue
                }

                if tok != "(" {
                    // Bare identifier — treat as a variable reference
                    tokens.removeFirst()
                    term = .var(makeName(tok))
                    break parse
                }

                tokens.removeFirst() // consume "("
                guard let keyword = tokens.first else { throw UPLCParseError.unexpectedEnd }

                switch keyword {
                case "lam":
                    tokens.removeFirst()
                    let paramStr = try next(&tokens)
                    frames.append(.lambda(parameterName: makeName(paramStr)))
                    continue

                case "delay":
                    tokens.removeFirst()
                    frames.append(.delay)
                    continue

                case "force":
                    tokens.removeFirst()
                    frames.append(.force)
                    continue

                case "error":
                    tokens.removeFirst()
                    try consume(")", in: &tokens)
                    term = .error

                case "con":
                    tokens.removeFirst()
                    let (type_, val) = try parseConstant(&tokens)
                    _ = type_
                    try consume(")", in: &tokens)
                    term = .constant(val)

                case "builtin":
                    tokens.removeFirst()
                    let name = try next(&tokens)
                    guard let fn = builtinsByName[name] else {
                        throw UPLCParseError.unknownBuiltin(name)
                    }
                    try consume(")", in: &tokens)
                    term = .builtin(fn)

                case "constr":
                    tokens.removeFirst()
                    let tagStr = try next(&tokens)
                    guard let tag = UInt64(tagStr) else { throw UPLCParseError.unexpectedToken(tagStr) }
                    if tokens.first != ")" {
                        frames.append(.constr(tag: tag))
                        children.append([])
                        continue
                    }
                    try consume(")", in: &tokens)
                    term = .constr(tag: tag, fields: [])

                case "case":
                    tokens.removeFirst()
                    frames.append(.caseArgument)
                    continue

                default:
                    // Application: (function argument)
                    frames.append(.applyFunction)
                    continue
                }
            }

            // `term` is complete: fold it into its parents until one needs another child.
            reduce: while true {
                guard let frame = frames.popLast() else { return term }
                switch frame {
                case .bracket(let applied):
                    let result = applied.map { .apply(function: $0, argument: term) } ?? term
                    if tokens.first != "]" {
                        frames.append(.bracket(applied: result))
                        break reduce
                    }
                    try consume("]", in: &tokens)
                    term = result
                case .lambda(let param):
                    try consume(")", in: &tokens)
                    term = .lambda(parameterName: param, body: term)
                case .delay:
                    try consume(")", in: &tokens)
                    term = .delay(term)
                case .force:
                    try consume(")", in: &tokens)
                    term = .force(term)
                case .constr(let tag):
                    children[children.count - 1].append(term)
                    if tokens.first != ")" {
                        frames.append(.constr(tag: tag))
                        break reduce
                    }
                    try consume(")", in: &tokens)
                    term = .constr(tag: tag, fields: children.removeLast())
                case .caseArgument:
                    if tokens.first != ")" {
                        frames.append(.caseBranches(argument: term))
                        children.append([])
                        break reduce
                    }
                    try consume(")", in: &tokens)
                    term = .case(argument: term, branches: [])
                case .caseBranches(let argument):
                    children[children.count - 1].append(term)
                    if tokens.first != ")" {
                        frames.append(.caseBranches(argument: argument))
                        break reduce
                    }
                    try consume(")", in: &tokens)
                    term = .case(argument: argument, branches: children.removeLast())
                case .applyFunction:
                    frames.append(.applyArgument(function: term))
                    break reduce
                case .applyArgument(let function):
                    try consume(")", in: &tokens)
                    term = .apply(function: function, argument: term)
                }
            }
        }
    }

    // MARK: — Constant parser

    private mutating func parseConstant(_ tokens: inout Tokens) throws -> (UPLCType, UPLCConstant) {
        // Type can be a simple keyword or a parenthesized compound type
        let type = try parseType(&tokens)
        let val = try parseConstantValue(type: type, tokens: &tokens)
        return (type, val)
    }

    // MARK: — Type parser

    private func parseType(_ tokens: inout Tokens, depth: Int = 0) throws -> UPLCType {
        guard depth <= UPLCType.maximumDepth else {
            throw UPLCParseError.invalidConstant(
                "type nests more than \(UPLCType.maximumDepth) lists, arrays and pairs deep")
        }
        guard let tok = tokens.first else { throw UPLCParseError.unexpectedEnd }

        if tok == "(" {
            // Compound type: (list T), (array T) or (pair T1 T2)
            tokens.removeFirst()
            let keyword = try next(&tokens)
            switch keyword {
            case "list", "array":
                let elemType = try parseType(&tokens, depth: depth + 1)
                try consume(")", in: &tokens)
                return keyword == "list" ? .list(elemType) : .array(elemType)
            case "pair":
                let t1 = try parseType(&tokens, depth: depth + 1)
                let t2 = try parseType(&tokens, depth: depth + 1)
                try consume(")", in: &tokens)
                return .pair(t1, t2)
            default:
                throw UPLCParseError.invalidConstant(keyword)
            }
        }

        tokens.removeFirst()
        switch tok {
        case "integer":               return .integer
        case "bytestring":            return .byteString
        case "string":                return .string
        case "bool":                  return .bool
        case "unit":                  return .unit
        case "data":                  return .data
        case "bls12_381_G1_element":  return .bls12_381G1Element
        case "bls12_381_G2_element":  return .bls12_381G2Element
        case "bls12_381_mlresult":    return .bls12_381MlResult
        case "value":                 return .value
        default:
            throw UPLCParseError.invalidConstant(tok)
        }
    }

    // MARK: — Constant value parser (given a known type)

    private mutating func parseConstantValue(type: UPLCType, tokens: inout Tokens) throws -> UPLCConstant {
        switch type {
        case .integer:
            let valStr = try next(&tokens)
            guard let n = BigInt(valStr) else { throw UPLCParseError.invalidInteger(valStr) }
            return .integer(n)

        case .byteString:
            let hex = try next(&tokens)
            let cleaned = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
            return .byteString(Data(try hexToBytes(cleaned)))

        case .string:
            let literal = try next(&tokens)
            guard let text = text(ofStringLiteral: literal) else {
                throw UPLCParseError.invalidConstant("string: expected a quoted string, got \(literal)")
            }
            return .string(text)

        case .bool:
            let b = try next(&tokens)
            guard b == "True" || b == "False" || b == "true" || b == "false" else {
                throw UPLCParseError.invalidConstant("bool: expected True/False, got \(b)")
            }
            return .bool(b == "True" || b == "true")

        case .unit:
            // Consume optional "()" tokens: the tokenizer splits "()" into "(" ")" 
            if tokens.first == "(" {
                tokens.removeFirst()
                try consume(")", in: &tokens)
            }
            return .unit

        case .list(let elemType), .array(let elemType):
            // [v1, v2, ...] — commas are stripped by tokenizer since they're not delimiters;
            // the tokenizer keeps commas attached to tokens, so we filter them.
            try consume("[", in: &tokens)
            var items = [UPLCConstant]()
            while tokens.first != "]" {
                // Skip commas (may appear as standalone "," token or attached to a value)
                if tokens.first == "," { tokens.removeFirst(); continue }
                // Remove trailing comma from token if attached
                if var tok = tokens.first, tok.hasSuffix(",") {
                    tok.removeLast()
                    tokens.replaceFirst(with: tok)
                }
                items.append(try parseConstantValue(type: elemType, tokens: &tokens))
            }
            try consume("]", in: &tokens)
            if case .array = type { return .array(elemType, items) }
            return .list(elemType, items)

        case .value:
            // Plutus takes a value only in its normal form, so nothing is sorted
            // or added up here.
            let list = try parseConstantValue(type: UPLCValue.listType, tokens: &tokens)
            do {
                return .value(try UPLCValue(list: list))
            } catch {
                throw UPLCParseError.invalidConstant("value: \(error)")
            }

        case .pair(let t1, let t2):
            // (v1, v2)
            try consume("(", in: &tokens)
            let v1 = try parseConstantValue(type: t1, tokens: &tokens)
            // Skip comma
            if tokens.first == "," { tokens.removeFirst() }
            if var tok = tokens.first, tok.hasSuffix(",") {
                tok.removeLast()
                tokens.replaceFirst(with: tok)
            }
            let v2 = try parseConstantValue(type: t2, tokens: &tokens)
            try consume(")", in: &tokens)
            return .pair(t1, t2, v1, v2)

        case .data:
            return .data(try parsePlutusDataLiteral(&tokens))

        case .bls12_381G1Element:
            let literal = try next(&tokens)
            guard let element = try? BLSG1Element(compressed: pointBytes(literal)) else {
                throw UPLCParseError.invalidConstant("\(literal) is not a point of BLS12-381 G1")
            }
            return .bls12_381G1Element(element)

        case .bls12_381G2Element:
            let literal = try next(&tokens)
            guard let element = try? BLSG2Element(compressed: pointBytes(literal)) else {
                throw UPLCParseError.invalidConstant("\(literal) is not a point of BLS12-381 G2")
            }
            return .bls12_381G2Element(element)

        case .bls12_381MlResult:
            throw UPLCParseError.invalidConstant("a bls12_381_mlresult cannot be written as a constant")
        }
    }

    /// The bytes of a point, written in hex after `0x`.
    private func pointBytes(_ literal: String) throws -> Data {
        guard literal.hasPrefix("0x") else { throw UPLCParseError.invalidConstant(literal) }
        return Data(try hexToBytes(String(literal.dropFirst(2))))
    }

    // MARK: — PlutusData literal parser
    //
    // Formats: I n | B #hex | Constr tag [fields] | List [items] | Map [(k, v), ...]

    /// Parses one PlutusData literal with an explicit frame stack rather than
    /// recursion, consuming tokens and throwing errors in the same order a
    /// recursive descent would.
    private mutating func parsePlutusDataLiteral(_ tokens: inout Tokens) throws -> PlutusData {
        var frames: [DataFrame] = []
        // What is being collected, innermost last. A map's keys and values
        // alternate.
        var children: [[PlutusData]] = []
        while true {
            var data: PlutusData
            parse: do {
                guard let tok = tokens.first else { throw UPLCParseError.unexpectedEnd }

                // Handle optional parenthesized form: (I 42), (B #hex), etc.
                if tok == "(" {
                    tokens.removeFirst()
                    frames.append(.parenthesized)
                    continue
                }

                switch tok {
                case "I":
                    tokens.removeFirst()
                    let valStr = try next(&tokens)
                    guard let n = BigInt(valStr) else { throw UPLCParseError.invalidInteger(valStr) }
                    data = .bigInt(BigInteger(bigInt: n))

                case "B":
                    tokens.removeFirst()
                    let hex = try next(&tokens)
                    // B requires a # prefix for hex data
                    guard hex.hasPrefix("#") else {
                        throw UPLCParseError.invalidConstant("data B: expected #hex, got \(hex)")
                    }
                    let cleaned = String(hex.dropFirst())
                    data = .bytes(try Bytes(from: Data(try hexToBytes(cleaned))))

                case "Constr":
                    tokens.removeFirst()
                    let tagStr = try next(&tokens)
                    guard let tag = UInt64(tagStr) else { throw UPLCParseError.invalidInteger(tagStr) }
                    // Parse fields: [field1, field2, ...]
                    try consume("[", in: &tokens)
                    if try beginItem(&tokens) {
                        frames.append(.constr(tag: tag))
                        children.append([])
                        continue
                    }
                    data = .constructor(Constr(tag: tag, fields: []))

                case "List":
                    tokens.removeFirst()
                    try consume("[", in: &tokens)
                    if try beginItem(&tokens) {
                        frames.append(.list)
                        children.append([])
                        continue
                    }
                    data = .array([])

                case "Map":
                    tokens.removeFirst()
                    try consume("[", in: &tokens)
                    if try beginMapEntry(&tokens) {
                        frames.append(.mapKey)
                        children.append([])
                        continue
                    }
                    data = .map([:])

                default:
                    throw UPLCParseError.invalidConstant("data literal: \(tok)")
                }
            }

            // `data` is complete: fold it into its parents until one needs another child.
            reduce: while true {
                guard let frame = frames.popLast() else { return data }
                switch frame {
                case .parenthesized:
                    try consume(")", in: &tokens)
                case .constr(let tag):
                    children[children.count - 1].append(data)
                    if try beginItem(&tokens) {
                        frames.append(.constr(tag: tag))
                        break reduce
                    }
                    data = .constructor(Constr(tag: tag, fields: children.removeLast()))
                case .list:
                    children[children.count - 1].append(data)
                    if try beginItem(&tokens) {
                        frames.append(.list)
                        break reduce
                    }
                    data = .array(NestedList(children.removeLast()))
                case .mapKey:
                    if tokens.first == "," { tokens.removeFirst() }
                    children[children.count - 1].append(data)
                    frames.append(.mapValue)
                    break reduce
                case .mapValue:
                    try consume(")", in: &tokens)
                    children[children.count - 1].append(data)
                    if try beginMapEntry(&tokens) {
                        frames.append(.mapKey)
                        break reduce
                    }
                    // Every pair, in order: a Plutus map may repeat a key.
                    let items = children.removeLast()
                    var entries = MapPairs<PlutusData, PlutusData>()
                    entries.elements = stride(from: 0, to: items.count, by: 2)
                        .map { (items[$0], items[$0 + 1]) }
                    data = .map(entries)
                }
            }
        }
    }

    /// Skip separating commas in a `[...]` data list. Returns true when another
    /// item follows; otherwise consumes the closing `]` and returns false.
    private func beginItem(_ tokens: inout Tokens) throws -> Bool {
        while tokens.first == "," { tokens.removeFirst() }
        if tokens.first != "]" { return true }
        try consume("]", in: &tokens)
        return false
    }

    /// Like ``beginItem(_:)`` for a `Map [...]`, also consuming the `(` that
    /// opens the next `(key, value)` entry.
    private func beginMapEntry(_ tokens: inout Tokens) throws -> Bool {
        guard try beginItem(&tokens) else { return false }
        try consume("(", in: &tokens)
        return true
    }

    // MARK: — Helpers

    private mutating func makeName(_ text: String) -> Name {
        defer { uniqueCounter += 1 }
        return Name(text: text, unique: Unique(uniqueCounter))
    }

    private func next(_ tokens: inout Tokens) throws -> String {
        guard !tokens.isEmpty else { throw UPLCParseError.unexpectedEnd }
        return tokens.removeFirst()
    }

    private func consume(_ expected: String, in tokens: inout Tokens) throws {
        guard tokens.first == expected else {
            throw UPLCParseError.unexpectedToken(tokens.first ?? "<end>")
        }
        tokens.removeFirst()
    }

    private func consumeKeyword(_ kw: String, in tokens: inout Tokens) throws {
        guard tokens.first == kw else {
            throw UPLCParseError.unexpectedToken(tokens.first ?? "<end>")
        }
        tokens.removeFirst()
    }

    private func hexToBytes(_ hex: String) throws -> [UInt8] {
        guard hex.count % 2 == 0 else { throw UPLCParseError.invalidConstant(hex) }
        var bytes = [UInt8]()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else {
                throw UPLCParseError.invalidConstant(hex)
            }
            bytes.append(byte)
            idx = next
        }
        return bytes
    }
}

// MARK: — Token stream

/// The token list with a read position, so consuming a token is O(1) instead
/// of shifting the whole array as `Array.removeFirst()` does.
private struct Tokens {
    private var storage: [String]
    private var position = 0

    init(_ tokens: [String]) { storage = tokens }

    var first: String? { position < storage.count ? storage[position] : nil }
    var isEmpty: Bool { position >= storage.count }

    @discardableResult
    mutating func removeFirst() -> String {
        precondition(position < storage.count, "no tokens left")
        defer { position += 1 }
        return storage[position]
    }

    /// Replace the next token in place.
    mutating func replaceFirst(with token: String) {
        storage[position] = token
    }
}

// MARK: — Parse frames

/// A term whose remaining children are still being parsed.
private enum ParseFrame {
    /// `[f x ...]`; `applied` is nil until the first term is parsed.
    case bracket(applied: Term<Name>?)
    case lambda(parameterName: Name)
    case delay
    case force
    /// Its fields so far are the last entry of the parser's `children`.
    case constr(tag: UInt64)
    case caseArgument
    /// Its branches so far are the last entry of the parser's `children`.
    case caseBranches(argument: Term<Name>)
    /// `(f x)`
    case applyFunction
    case applyArgument(function: Term<Name>)
}

/// A PlutusData literal whose remaining children are still being parsed.
private enum DataFrame {
    case parenthesized
    case constr(tag: UInt64)
    case list
    case mapKey
    case mapValue
}

// MARK: — Builtin name → DefaultFunction

private let builtinsByName = Dictionary(
    uniqueKeysWithValues: DefaultFunction.allCases.map { (builtinName($0), $0) })
