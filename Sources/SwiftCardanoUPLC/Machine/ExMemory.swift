@preconcurrency import BigInt
import Foundation
import SwiftCardanoCore

/// Argument "sizes" as the Plutus cost model measures them.
///
/// Mirrors `PlutusCore.Evaluation.Machine.ExMemoryUsage`. The reference
/// implementation builds a lazy tree of sizes (`CostRose`) so a builtin can be
/// costed without forcing its whole argument; every costing function sums that
/// tree before using it, so computing the total directly is equivalent.
enum ExMemory {

    /// Integers are measured in 64-bit words, with zero costing one word.
    static func size(integer value: BigInt) -> Int64 {
        if value.isZero { return 1 }
        // `integerLog2` is the index of the highest set bit.
        return Int64(value.magnitude.bitWidth - 1) / 64 + 1
    }

    /// Byte strings are measured in 8-byte words, with the empty string
    /// costing one word — note `(0 - 1) / 8 == 0` with truncating division, so
    /// the formula already yields 1 and must not be replaced by a rounding
    /// division that yields 0.
    static func size(byteString count: Int) -> Int64 {
        Int64((count - 1) / 8) + 1
    }

    /// `Data` costs four per node, plus the size of each leaf.
    /// - Parameter countingNodes: counts one per node and nothing for the leaves
    ///   instead.
    static func size(
        data: PlutusData, limit: Int64 = .max, countingNodes: Bool = false
    ) -> Int64 {
        var meter = DataMeter(data, countingNodes: countingNodes)
        while meter.atLeast <= limit, meter.advance() {}
        return meter.atLeast
    }

    /// Measures a `Data` value a node at a time, so that measuring can stop
    /// once the answer is known. A script builds data that shares its parts for
    /// next to nothing, and the size counts every use of a part: 60 levels of
    /// `listData [x, x]` measure over 2^60.
    struct DataMeter {
        private var stack: [PlutusData]
        /// The size of the nodes measured so far.
        private var total: Int64 = 0
        private let countingNodes: Bool

        /// What a node costs whatever is in it.
        private var node: Int64 { countingNodes ? 1 : 4 }

        /// What the whole must measure at the least: the nodes measured, and
        /// that of an empty node for each one still waiting. Exact once `isDone`.
        var atLeast: Int64 { total +| node *| Int64(stack.count) }

        init(_ data: PlutusData, countingNodes: Bool = false) {
            stack = [data]
            self.countingNodes = countingNodes
        }

        var isDone: Bool { stack.isEmpty }

        /// Measures the next node. Returns false when there are none left.
        mutating func advance() -> Bool {
            guard let data = stack.popLast() else { return false }
            total = total +| node
            switch data {
            case .constructor(let constr):
                stack.append(contentsOf: constr.fields)
            case .map(let entries), .indefiniteMap(let entries):
                for (key, value) in entries {
                    stack.append(key)
                    stack.append(value)
                }
            case .array(let items):
                stack.append(contentsOf: items)
            case .indefiniteArray(let items):
                stack.append(contentsOf: items.getAll())
            case .bigInt(let n):
                if !countingNodes { total = total +| size(integer: bigInt(n)) }
            case .bytes(let b):
                if !countingNodes { total = total +| size(byteString: b.data.count) }
            }
            return true
        }
    }

    /// The sizes of two `Data` values, right as far as the smaller one goes:
    /// both are walked together until one ends or passes `limit`.
    static func sizesUpToSmaller(
        _ x: PlutusData, _ y: PlutusData, limit: Int64
    ) -> (Int64, Int64) {
        var x = DataMeter(x), y = DataMeter(y)
        while !x.isDone, !y.isDone, min(x.atLeast, y.atLeast) <= limit {
            _ = x.advance()
            _ = y.advance()
        }
        // One has ended: the other matters only until it is the larger.
        while x.isDone, y.atLeast < x.atLeast, y.advance() {}
        while y.isDone, x.atLeast < y.atLeast, x.advance() {}
        return (x.atLeast, y.atLeast)
    }

    /// `PlutusData`'s integers are split across three representations.
    private static func bigInt(_ value: BigInteger) -> BigInt {
        switch value {
        case .int(let v):     return BigInt(v)
        case .bigUInt(let v): return BigInt(v)
        case .bigNInt(let v): return -v
        }
    }

    /// The size of a fully-evaluated constant.
    static func size(constant: UPLCConstant) -> Int64 {
        switch constant {
        case .integer(let n):        return size(integer: n)
        case .byteString(let b):     return size(byteString: b.count)
        // Characters as Plutus counts them. `count` would count what a reader
        // sees as one character, so any number of combining marks as one.
        case .string(let s):         return Int64(s.unicodeScalars.count)
        case .unit:                  return 1
        case .bool:                  return 1
        case .list(_, let items):    return Int64(items.count)
        // A pair's size is never consumed by any costing function; the
        // reference implementation uses `maxBound` so that a model which did
        // read it would be impossible to miss.
        case .pair:                  return Int64.max
        case .data(let d):           return size(data: d)
        // BLS elements are fixed width: 48, 96 and 576 bytes over 8.
        case .bls12_381G1Element:    return 18
        case .bls12_381G2Element:    return 36
        case .bls12_381MlResult:     return 72
        case .array(_, let items):   return Int64(items.count)
        case .value(let value):      return Int64(value.count)
        }
    }

    /// The size of a machine value.
    static func size(value: Value) -> Int64 {
        if case .con(let constant) = value { return size(constant: constant) }
        // Only constants ever reach a builtin's costing function.
        return 1
    }

    // MARK: - Non-default size measures

    /// Some builtins measure an argument differently from its type's default.
    /// Wrapping the argument is how the reference implementation does it, and
    /// the wrapper must match the one used in the costing benchmark.
    enum Measure: Sendable {
        /// The type's usual measure.
        case standard
        /// An integer counted as the number of 8-byte words it describes,
        /// used where the integer is a *length* (`integerToByteString`,
        /// `replicateByte`).
        case numBytesAsNumWords
        /// An integer counted by its absolute value, used where the cost
        /// depends on the value itself (`shiftByteString`, `rotateByteString`,
        /// `dropList`).
        case integerLiterally
        /// Text counted by the length of its UTF-8 form over four, rounded
        /// down, where the standard measure counts its characters.
        case textByByteLength
        /// A `value` counted by the depth of its maps, where the standard
        /// measure counts its quantities. Used where only one is looked up.
        case valueByDepth
        /// `Data` counted by its nodes alone, one each.
        case dataByNodes
    }

    static func size(value: Value, measure: Measure) -> Int64 {
        guard measure != .standard, case .con(let constant) = value else {
            return size(value: value)
        }
        switch (measure, constant) {
        case (.numBytesAsNumWords, .integer(let n)):
            // `((|n| - 1) div 8) + 1`, with *flooring* division. Zero gives
            // zero here, unlike the byte-string measure's truncating division
            // which gives one.
            return clamp(floorDiv(BigInt(n.magnitude) - 1, 8) + 1)
        case (.integerLiterally, .integer(let n)):
            return clamp(BigInt(n.magnitude))
        case (.textByByteLength, .string(let s)):
            return Int64(s.utf8.count / 4)
        case (.valueByDepth, .value(let value)):
            return Int64(value.depth)
        case (.dataByNodes, .data(let data)):
            return size(data: data, countingNodes: true)
        default:
            return size(constant: constant)
        }
    }

    /// Flooring division, matching Haskell's `div` (Swift's `/` truncates).
    private static func floorDiv(_ lhs: BigInt, _ rhs: BigInt) -> BigInt {
        var quotient = lhs / rhs
        if lhs % rhs != 0 && ((lhs < 0) != (rhs < 0)) { quotient -= 1 }
        return quotient
    }

    /// Saturate to `Int64`, as the reference implementation does — a size
    /// beyond this range cannot arise from a real script, and trapping on the
    /// conversion would take down the evaluator.
    private static func clamp(_ value: BigInt) -> Int64 {
        if value > BigInt(Int64.max) { return Int64.max }
        if value < BigInt(Int64.min) { return Int64.min }
        return Int64(value)
    }

    /// The per-argument size measures for builtins that do not use the default.
    ///
    /// The builtins on text measure it by its bytes from protocol version 11,
    /// and by its characters before that or when the version is not known.
    static func measures(for function: DefaultFunction, protocolMajorVersion: Int?) -> [Measure]? {
        switch function {
        case .integerToByteString:
            // (useBigEndian, requestedWidth, value)
            return [.standard, .numBytesAsNumWords, .standard]
        case .replicateByte:
            return [.numBytesAsNumWords, .standard]
        case .shiftByteString, .rotateByteString:
            return [.standard, .integerLiterally]
        case .dropList:
            return [.integerLiterally, .standard]
        case .insertCoin:
            return [.standard, .standard, .standard, .valueByDepth]
        case .lookupCoin:
            return [.standard, .standard, .valueByDepth]
        case .unValueData:
            return [.dataByNodes]
        case .appendString, .equalsString, .encodeUtf8:
            guard let protocolMajorVersion, protocolMajorVersion >= 11 else { return nil }
            return [.textByByteLength, .textByByteLength]
        default:
            return nil
        }
    }

    /// The sizes of a builtin's arguments, applying any non-default measures.
    ///
    /// Arguments the costing functions do not read are left at zero: sizing one
    /// is work the script does not pay for. `Data` is measured only until the
    /// cost is sure to exceed `remaining`.
    static func sizes(
        for function: DefaultFunction, arguments: [Value],
        costing: BuiltinCostingFunction, remaining: ExBudget, protocolMajorVersion: Int? = nil
    ) -> [Int64] {
        let read = costing.cpu.argumentsRead | costing.memory.argumentsRead
        var sizes = [Int64](repeating: 0, count: arguments.count)
        guard read != 0 else { return sizes }

        /// The least size that costs more than `remaining` when `place` puts
        /// it among the sizes, or the largest there is.
        func limit(_ place: (Int64) -> [Int64]) -> Int64 {
            func exceeds(_ size: Int64) -> Bool {
                let cost = costing.budget(sizes: place(size))
                return cost.cpu > remaining.cpu || cost.mem > remaining.mem
            }
            guard exceeds(.max) else { return .max }
            var low: Int64 = 0, high = Int64.max
            while low < high {
                let middle = low + (high - low) / 2
                if exceeds(middle) { high = middle } else { low = middle + 1 }
            }
            return low
        }

        if arguments.count == 2, costing.cpu.readsOnlyMinimum, costing.memory.readsOnlyMinimum,
            case .con(.data(let x)) = arguments[0], case .con(.data(let y)) = arguments[1] {
            let (first, second) = sizesUpToSmaller(x, y, limit: limit { [$0, $0] })
            return [first, second]
        }

        let measures = measures(for: function, protocolMajorVersion: protocolMajorVersion)
        for (index, argument) in arguments.enumerated() where index < 8 && read & (1 << index) != 0 {
            let measure = measures.flatMap { index < $0.count ? $0[index] : nil } ?? .standard
            if case .con(.data(let data)) = argument {
                let limit = limit { size in
                    var sizes = [Int64](repeating: 0, count: arguments.count)
                    sizes[index] = size
                    return sizes
                }
                sizes[index] = size(data: data, limit: limit, countingNodes: measure == .dataByNodes)
            } else {
                sizes[index] = size(value: argument, measure: measure)
            }
        }
        return sizes
    }
}
