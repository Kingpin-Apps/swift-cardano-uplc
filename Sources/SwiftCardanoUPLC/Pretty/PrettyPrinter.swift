import BigInt
import Foundation
import SwiftCardanoCore

/// Renders UPLC ASTs back to readable textual UPLC format.
///
/// A term or a constant can share its parts while its text repeats them, so a
/// tiny script can make a value whose text would not fit in memory. Text longer
/// than ``maximumLength`` therefore stops there and ends with
/// ``truncationMark``.
public struct PrettyPrinter: Sendable {
    /// What text that was cut short ends with.
    public static let truncationMark = "… (too long to show in full)"

    /// About how many bytes of text to write before stopping.
    public let maximumLength: Int
    private let indentWidth: Int
    /// How many levels deep terms are indented. Deeper ones stay at this
    /// level: a term can nest tens of thousands of levels deep.
    private static let maximumIndent = 100

    public init(indentWidth: Int = 2, maximumLength: Int = 10_000_000) {
        self.indentWidth = indentWidth
        self.maximumLength = maximumLength
    }

    // MARK: — Programs

    public func print(_ program: NamedProgram) -> String {
        let v = program.version
        return "(program \(v.0).\(v.1).\(v.2)\n\(printTerm(program.term, indent: 1)))"
    }

    public func print(_ program: NamedDeBruijnProgram) -> String {
        let v = program.version
        return "(program \(v.0).\(v.1).\(v.2)\n\(printNamedDeBruijn(program.term, indent: 1)))"
    }

    // MARK: — Compact single-line printer (for conformance test comparison)

    /// Print a NamedDeBruijn program on a single line (Plutus reference format).
    public func printCompactProgram(_ program: NamedDeBruijnProgram) -> String {
        let v = program.version
        return "(program \(v.0).\(v.1).\(v.2) \(printCompact(program.term)))"
    }

    /// Print a NamedDeBruijn term on a single line.
    public func printCompact(_ term: Term<NamedDeBruijn>) -> String {
        write([.term(term, indent: 0)], compact: true) { "\($0.text)_\($0.index.index)" }
    }

    // MARK: — Named terms

    public func printTerm(_ term: Term<Name>, indent: Int = 0) -> String {
        write([.term(term, indent: indent)]) { $0.text }
    }

    // MARK: — NamedDeBruijn terms

    public func printNamedDeBruijn(_ term: Term<NamedDeBruijn>, indent: Int = 0) -> String {
        write([.term(term, indent: indent)]) { "\($0.text)_\($0.index.index)" }
    }

    // MARK: — Constants

    public func printConstant(_ c: UPLCConstant) -> String {
        write([.constant(c, typed: true)]) { (name: Name) in name.text }
    }

    /// Print just the value portion of a constant (no type prefix) — used inside lists/pairs.
    public func printConstantValue(_ c: UPLCConstant) -> String {
        write([.constant(c, typed: false)]) { (name: Name) in name.text }
    }

    public func printPlutusData(_ pd: PlutusData) -> String {
        write([.data(pd)]) { (name: Name) in name.text }
    }

    // MARK: — Writing

    /// Writes `items`, last first, each by its parts. The work left is kept in
    /// an array, so deeply nested programs cannot overflow the call stack
    /// (Swift-concurrency threads have small stacks).
    private func write<T>(
        _ items: [PrintItem<T>], compact: Bool = false, name: (T) -> String
    ) -> String {
        var out = ""
        var work = items
        /// Queues `term` after `prefix` and before `suffix`.
        func nest(_ prefix: String, _ children: [Term<T>], _ close: String, _ indent: Int) {
            let pad = compact ? "" : padding(indent)
            let separator = compact ? " " : "\n"
            out += pad + prefix + (children.isEmpty && compact ? "" : separator)
            work.append(.text((compact ? "" : "\n" + pad) + close))
            for (index, child) in children.reversed().enumerated() {
                if index > 0 { work.append(.text(separator)) }
                work.append(.term(child, indent: indent + 1))
            }
        }

        while let item = work.popLast() {
            guard out.utf8.count <= maximumLength else { return out + Self.truncationMark }
            switch item {
            case .text(let text):
                out += text
            case .constant(let constant, let typed):
                writeConstant(constant, typed: typed, to: &out, &work)
            case .data(let data):
                writeData(data, to: &out, &work)
            case .term(let term, let indent):
                let pad = compact ? "" : padding(indent)
                switch term {
                case .var(let v): out += pad + name(v)
                case .delay(let body): nest("(delay", [body.value], ")", indent)
                case .lambda(let param, let body): nest("(lam \(name(param))", [body.value], ")", indent)
                case .apply(let f, let arg): nest("[", [f.value, arg.value], compact ? " ]" : "]", indent)
                case .constant(let c):
                    out += "\(pad)(con "
                    work.append(.text(")"))
                    work.append(.constant(c, typed: true))
                case .force(let body): nest("(force", [body.value], ")", indent)
                case .error: out += compact ? "(error)" : "\(pad)(error)"
                case .builtin(let fn): out += "\(pad)(builtin \(builtinName(fn)))"
                case .constr(let tag, let fields): nest("(constr \(tag)", fields.array, ")", indent)
                case .case(let arg, let branches): nest("(case", [arg.value] + branches, ")", indent)
                }
            }
        }
        return out
    }

    private func padding(_ indent: Int) -> String {
        String(repeating: " ", count: min(indent, Self.maximumIndent) * indentWidth)
    }

    private func writeConstant<T>(
        _ constant: UPLCConstant, typed: Bool, to out: inout String, _ work: inout [PrintItem<T>]
    ) {
        func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
        func type(_ name: String) -> String { typed ? name + " " : "" }
        switch constant {
        case .integer(let n):    out += type("integer") + "\(n)"
        case .byteString(let d): out += type("bytestring") + "#" + hex(d)
        case .string(let s):     out += type("string") + stringLiteral(s)
        case .unit:              out += type("unit") + "()"
        case .bool(let b):       out += type("bool") + (b ? "True" : "False")
        case .list(let t, let items):
            out += type(typed ? "(list \(printType(t)))" : "") + "["
            work.append(.text("]"))
            // Only the whole constant has its type written out, not each part:
            // nothing could read `[integer 1, integer 2]` back.
            work.appendSeparated(items.array.map { .constant($0, typed: false) }, by: typed ? ", " : ",")
        case .array(let t, let items):
            out += type(typed ? "(array \(printType(t)))" : "") + "["
            work.append(.text("]"))
            work.appendSeparated(items.map { .constant($0, typed: false) }, by: typed ? ", " : ",")
        case .value(let value):
            out += type("value")
            work.append(.constant(value.list, typed: false))
        case .pair(let t1, let t2, let a, let b):
            out += type(typed ? "(pair \(printType(t1)) \(printType(t2)))" : "") + "("
            work.append(.text(")"))
            work.appendSeparated([.constant(a, typed: false), .constant(b, typed: false)], by: ", ")
        case .data(let data):
            out += type("data") + "("
            work.append(.text(")"))
            work.append(.data(data))
        case .bls12_381G1Element(let e): out += type("bls12_381_G1_element") + e.description
        case .bls12_381G2Element(let e): out += type("bls12_381_G2_element") + e.description
        case .bls12_381MlResult(let d):  out += type("bls12_381_mlresult") + "0x" + hex(d)
        }
    }

    private func writeData<T>(_ data: PlutusData, to out: inout String, _ work: inout [PrintItem<T>]) {
        switch data {
        case .constructor(let c):
            // `tag` is the constructor's own index, not the CBOR tag it is
            // written under.
            out += "Constr \(c.tag ?? 0) ["
            work.append(.text("]"))
            work.appendSeparated(c.fields.map { .data($0) }, by: ", ")
        case .map(let m), .indefiniteMap(let m):
            out += "Map ["
            work.append(.text("]"))
            for (index, entry) in m.elements.reversed().enumerated() {
                if index > 0 { work.append(.text(", ")) }
                work.append(.text(")"))
                work.append(.data(entry.value))
                work.append(.text(", "))
                work.append(.data(entry.key))
                work.append(.text("("))
            }
        case .array, .indefiniteArray:
            out += "List ["
            work.append(.text("]"))
            work.appendSeparated((data.listElements ?? []).map { .data($0) }, by: ", ")
        case .bigInt(let n):
            out += "I \(n.toBigInt())"
        case .bytes(let b):
            out += "B #" + b.data.map { String(format: "%02x", $0) }.joined()
        }
    }

    public func printType(_ t: UPLCType) -> String {
        switch t {
        case .integer:            return "integer"
        case .byteString:         return "bytestring"
        case .string:             return "string"
        case .unit:               return "unit"
        case .bool:               return "bool"
        case .list(let inner):    return "(list \(printType(inner)))"
        case .pair(let a, let b): return "(pair \(printType(a)) \(printType(b)))"
        case .data:               return "data"
        case .bls12_381G1Element: return "bls12_381_G1_element"
        case .bls12_381G2Element: return "bls12_381_G2_element"
        case .bls12_381MlResult:  return "bls12_381_mlresult"
        case .array(let inner):   return "(array \(printType(inner)))"
        case .value:              return "value"
        }
    }
}

// MARK: — Work stack

/// Something still to print.
private enum PrintItem<T: Sendable & Hashable> {
    case text(String)
    case term(Term<T>, indent: Int)
    /// A constant, after its type when `typed`.
    case constant(UPLCConstant, typed: Bool)
    case data(PlutusData)
}

private extension Array {
    /// Pushes `items` so that they pop, and print, in order.
    mutating func appendSeparated<T>(_ items: [PrintItem<T>], by separator: String)
    where Element == PrintItem<T> {
        for (index, item) in items.reversed().enumerated() {
            if index > 0 { append(.text(separator)) }
            append(item)
        }
    }
}

// MARK: — Builtin name table

func builtinName(_ fn: DefaultFunction) -> String {
    switch fn {
    case .addInteger:                     return "addInteger"
    case .subtractInteger:                return "subtractInteger"
    case .multiplyInteger:                return "multiplyInteger"
    case .divideInteger:                  return "divideInteger"
    case .quotientInteger:                return "quotientInteger"
    case .remainderInteger:               return "remainderInteger"
    case .modInteger:                     return "modInteger"
    case .equalsInteger:                  return "equalsInteger"
    case .lessThanInteger:                return "lessThanInteger"
    case .lessThanEqualsInteger:          return "lessThanEqualsInteger"
    case .appendByteString:               return "appendByteString"
    case .consByteString:                 return "consByteString"
    case .sliceByteString:                return "sliceByteString"
    case .lengthOfByteString:             return "lengthOfByteString"
    case .indexByteString:                return "indexByteString"
    case .equalsByteString:               return "equalsByteString"
    case .lessThanByteString:             return "lessThanByteString"
    case .lessThanEqualsByteString:       return "lessThanEqualsByteString"
    case .sha2_256:                       return "sha2_256"
    case .sha3_256:                       return "sha3_256"
    case .blake2b_256:                    return "blake2b_256"
    case .blake2b_224:                    return "blake2b_224"
    case .keccak_256:                     return "keccak_256"
    case .verifyEd25519Signature:         return "verifyEd25519Signature"
    case .verifyEcdsaSecp256k1Signature:  return "verifyEcdsaSecp256k1Signature"
    case .verifySchnorrSecp256k1Signature: return "verifySchnorrSecp256k1Signature"
    case .appendString:                   return "appendString"
    case .equalsString:                   return "equalsString"
    case .encodeUtf8:                     return "encodeUtf8"
    case .decodeUtf8:                     return "decodeUtf8"
    case .ifThenElse:                     return "ifThenElse"
    case .chooseUnit:                     return "chooseUnit"
    case .trace:                          return "trace"
    case .fstPair:                        return "fstPair"
    case .sndPair:                        return "sndPair"
    case .chooseList:                     return "chooseList"
    case .mkCons:                         return "mkCons"
    case .headList:                       return "headList"
    case .tailList:                       return "tailList"
    case .nullList:                       return "nullList"
    case .chooseData:                     return "chooseData"
    case .constrData:                     return "constrData"
    case .mapData:                        return "mapData"
    case .listData:                       return "listData"
    case .iData:                          return "iData"
    case .bData:                          return "bData"
    case .unConstrData:                   return "unConstrData"
    case .unMapData:                      return "unMapData"
    case .unListData:                     return "unListData"
    case .unIData:                        return "unIData"
    case .unBData:                        return "unBData"
    case .equalsData:                     return "equalsData"
    case .serialiseData:                  return "serialiseData"
    case .mkPairData:                     return "mkPairData"
    case .mkNilData:                      return "mkNilData"
    case .mkNilPairData:                  return "mkNilPairData"
    case .integerToByteString:            return "integerToByteString"
    case .byteStringToInteger:            return "byteStringToInteger"
    case .andByteString:                  return "andByteString"
    case .orByteString:                   return "orByteString"
    case .xorByteString:                  return "xorByteString"
    case .complementByteString:           return "complementByteString"
    case .readBit:                        return "readBit"
    case .writeBits:                      return "writeBits"
    case .replicateByte:                  return "replicateByte"
    case .shiftByteString:                return "shiftByteString"
    case .rotateByteString:               return "rotateByteString"
    case .countSetBits:                   return "countSetBits"
    case .findFirstSetBit:                return "findFirstSetBit"
    case .ripemd_160:                     return "ripemd_160"
    case .expModInteger:                  return "expModInteger"
    case .dropList:                       return "dropList"
    case .lengthOfArray:                  return "lengthOfArray"
    case .listToArray:                    return "listToArray"
    case .indexArray:                     return "indexArray"
    case .bls12_381_G1_multiScalarMul:    return "bls12_381_G1_multiScalarMul"
    case .bls12_381_G2_multiScalarMul:    return "bls12_381_G2_multiScalarMul"
    case .insertCoin:                     return "insertCoin"
    case .lookupCoin:                     return "lookupCoin"
    case .unionValue:                     return "unionValue"
    case .valueContains:                  return "valueContains"
    case .valueData:                      return "valueData"
    case .unValueData:                    return "unValueData"
    case .scaleValue:                     return "scaleValue"
    case .bls12_381_G1_add:               return "bls12_381_G1_add"
    case .bls12_381_G1_neg:               return "bls12_381_G1_neg"
    case .bls12_381_G1_scalarMul:         return "bls12_381_G1_scalarMul"
    case .bls12_381_G1_equal:             return "bls12_381_G1_equal"
    case .bls12_381_G1_compress:          return "bls12_381_G1_compress"
    case .bls12_381_G1_uncompress:        return "bls12_381_G1_uncompress"
    case .bls12_381_G1_hashToGroup:       return "bls12_381_G1_hashToGroup"
    case .bls12_381_G2_add:               return "bls12_381_G2_add"
    case .bls12_381_G2_neg:               return "bls12_381_G2_neg"
    case .bls12_381_G2_scalarMul:         return "bls12_381_G2_scalarMul"
    case .bls12_381_G2_equal:             return "bls12_381_G2_equal"
    case .bls12_381_G2_compress:          return "bls12_381_G2_compress"
    case .bls12_381_G2_uncompress:        return "bls12_381_G2_uncompress"
    case .bls12_381_G2_hashToGroup:       return "bls12_381_G2_hashToGroup"
    case .bls12_381_millerLoop:           return "bls12_381_millerLoop"
    case .bls12_381_mulMlResult:          return "bls12_381_mulMlResult"
    case .bls12_381_finalVerify:          return "bls12_381_finalVerify"
    }
}
