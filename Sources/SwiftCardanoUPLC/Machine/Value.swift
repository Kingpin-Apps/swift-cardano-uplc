import BigInt
import Foundation
import SwiftCardanoCore

/// Runtime values produced during CEK evaluation.
public indirect enum Value: Sendable {
    /// A fully-evaluated constant.
    case con(UPLCConstant)
    /// A delayed (unevaluated) term together with its closure environment.
    case delay(Term<NamedDeBruijn>, Environment)
    /// A lambda closure.
    case lambda(parameterName: NamedDeBruijn, body: Term<NamedDeBruijn>, env: Environment)
    /// A partially-applied builtin accumulating arguments.
    case partiallyApplied(DefaultFunction, NestedArray<Value>, forces: Int)
    /// A fully-constructed data constructor value.
    case constr(tag: UInt64, fields: NestedArray<Value>)
}

// MARK: — Building from plain arrays

extension Value {
    public static func partiallyApplied(
        _ function: DefaultFunction, _ arguments: [Value], forces: Int
    ) -> Value {
        .partiallyApplied(function, NestedArray(arguments), forces: forces)
    }

    public static func constr(tag: UInt64, fields: [Value]) -> Value {
        .constr(tag: tag, fields: NestedArray(fields))
    }
}

extension Value: NestedNode {
    public static let leaf = Value.con(.unit)

    public func hasChildren() -> Bool {
        switch self {
        case .con: return false
        case .delay(_, let environment), .lambda(_, _, let environment): return !environment.isEmpty
        case .partiallyApplied, .constr: return true
        }
    }

    public func appendChildren(to pending: inout [AnyObject]) {
        switch self {
        case .con:
            break
        case .delay(_, let environment), .lambda(_, _, let environment):
            if let object = environment.object { pending.append(object) }
        case .partiallyApplied(_, let values, _), .constr(_, let values):
            pending.append(values.object)
        }
    }
}

extension Value {
    /// Compute the memory cost of a value (in ExMem units).
    /// Matches the Rust `to_ex_mem` implementation.
    public func exMem() -> Int64 {
        var total: Int64 = 0
        var pending = [self]
        while let value = pending.popLast() {
            switch value {
            case .con(let c):
                total = total +| c.exMem()
            case .delay, .lambda, .partiallyApplied:
                total = total +| 1
            case .constr(_, let fields):
                total = total +| 1
                pending.append(contentsOf: fields)
            }
        }
        return total
    }
}

extension UPLCConstant {
    /// Memory cost in ExMem units.
    func exMem() -> Int64 {
        switch self {
        case .integer(let n):
            if n == 0 { return 1 }
            let bits = n.magnitude.bitWidth
            return Int64((bits - 1) / 64 + 1)
        case .byteString(let d):
            if d.isEmpty { return 1 }
            return Int64((d.count - 1) / 8 + 1)
        case .string(let s):
            return Int64(s.unicodeScalars.count)
        case .unit:       return 1
        case .bool:       return 1
        case .list(_, let items):
            return items.reduce(Int64(0)) { $0 +| $1.exMem() }
        case .pair(_, _, let a, let b):
            return a.exMem() +| b.exMem()
        case .data(let pd):
            return pd.exMem()
        case .bls12_381G1Element:  return 48 / 8
        case .bls12_381G2Element:  return 96 / 8
        case .bls12_381MlResult:   return 576 / 8
        case .array(_, let items):
            return items.reduce(Int64(0)) { $0 +| $1.exMem() }
        case .value(let value):    return Int64(value.count)
        }
    }
}

extension PlutusData {
    /// Memory cost for PlutusData — 4 per node, size of leaves.
    func exMem() -> Int64 {
        var total: Int64 = 0
        var pending = [self]
        while let node = pending.popLast() {
            switch node {
            case .constructor(let c):
                total = total +| 4
                pending.append(contentsOf: c.fields)
            case .map(let m), .indefiniteMap(let m):
                total = total +| 4
                for (key, value) in m {
                    pending.append(key)
                    pending.append(value)
                }
            case .array(let a):
                total = total +| 4
                pending.append(contentsOf: a)
            case .indefiniteArray(let a):
                total = total +| 4
                pending.append(contentsOf: a.getAll())
            case .bigInt(let n):
                total = total +| n.exMem()
            case .bytes(let b):
                total = total +| (b.count == 0 ? 1 : Int64((b.count - 1) / 8 + 1))
            }
        }
        return total
    }
}

extension SwiftCardanoCore.BigInteger {
    func exMem() -> Int64 {
        switch self {
        case .int(let n):
            if n == 0 { return 1 }
            return Int64((abs(n).bitWidth - 1) / 64 + 1)
        case .bigUInt(let n):
            if n == 0 { return 1 }
            return Int64((n.bitWidth - 1) / 64 + 1)
        case .bigNInt(let n):
            if n == 0 { return 1 }
            return Int64((n.magnitude.bitWidth - 1) / 64 + 1)
        }
    }
}
