@preconcurrency import BigInt
import Foundation
import SwiftCardanoCore
import OrderedCollections
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@preconcurrency import SwiftNaCl
@preconcurrency import CryptoSwift
import SwiftBLST
import P256K
import libsecp256k1

/// Executes UPLC built-in functions.
public struct BuiltinRuntime: Sendable {
    /// Execute a built-in with fully-evaluated arguments.
    public static func apply(
        _ function: DefaultFunction,
        to args: [Value],
        costModel: CostModel,
        logs: inout [String]
    ) throws -> Value {
        if let protocolMajorVersion = costModel.protocolMajorVersion {
            try BuiltinLimits.check(args, of: function, protocolMajorVersion: protocolMajorVersion)
        }
        switch function {

        // MARK: — Integer arithmetic
        case .addInteger:
            let (a, b) = try twoIntegers(args)
            return .con(.integer(sum(a, b)))
        case .subtractInteger:
            let (a, b) = try twoIntegers(args)
            return .con(.integer(sum(a, -b)))
        case .multiplyInteger:
            let (a, b) = try twoIntegers(args)
            return .con(.integer(a * b))
        case .divideInteger:
            let (a, b) = try twoIntegers(args)
            guard b != 0 else { throw MachineError.evaluationFailure }
            return .con(.integer(floorDivision(a, b).quotient))
        case .quotientInteger:
            let (a, b) = try twoIntegers(args)
            guard b != 0 else { throw MachineError.evaluationFailure }
            return .con(.integer(a.quotientAndRemainder(dividingBy: b).quotient))
        case .remainderInteger:
            let (a, b) = try twoIntegers(args)
            guard b != 0 else { throw MachineError.evaluationFailure }
            return .con(.integer(a.quotientAndRemainder(dividingBy: b).remainder))
        case .modInteger:
            let (a, b) = try twoIntegers(args)
            guard b != 0 else { throw MachineError.evaluationFailure }
            return .con(.integer(floorDivision(a, b).remainder))
        case .equalsInteger:
            let (a, b) = try twoIntegers(args)
            return .con(.bool(a == b))
        case .lessThanInteger:
            let (a, b) = try twoIntegers(args)
            return .con(.bool(a < b))
        case .lessThanEqualsInteger:
            let (a, b) = try twoIntegers(args)
            return .con(.bool(a <= b))

        // MARK: — ByteString
        case .appendByteString:
            let (a, b) = try twoByteStrings(args)
            return .con(.byteString(a + b))
        case .consByteString:
            let n = try integer(args[0])
            let bs = try byteString(args[1])
            let first: UInt8
            switch costModel.version {
            case .v1, .v2:
                // The lowest byte of the number, negative ones included.
                first = UInt8(truncatingIfNeeded: n)
            case .v3, nil:
                guard n >= 0 && n <= 255 else { throw MachineError.evaluationFailure }
                first = UInt8(n)
            }
            var result = Data(capacity: bs.count + 1)
            result.append(first)
            result.append(bs)
            return .con(.byteString(result))
        case .sliceByteString:
            let from  = try safeInt(try integer(args[0]))
            let count = try safeInt(try integer(args[1]))
            let bs    = try byteString(args[2])
            let start  = max(0, min(from, bs.count))
            // Compare with what is left: `start + count` can overflow.
            let length = max(0, min(count, bs.count - start))
            // `Data` slices keep their parent's indices, so offsets count from
            // `startIndex`, and the result is copied to start from zero.
            let lower  = bs.startIndex + start
            return .con(.byteString(Data(bs[lower..<(lower + length)])))
        case .lengthOfByteString:
            let bs = try byteString(args[0])
            return .con(.integer(BigInt(bs.count)))
        case .indexByteString:
            let bs  = try byteString(args[0])
            let idx = try safeInt(try integer(args[1]))
            guard idx >= 0 && idx < bs.count else { throw MachineError.evaluationFailure }
            return .con(.integer(BigInt(bs[bs.startIndex + idx])))
        case .equalsByteString:
            let (a, b) = try twoByteStrings(args)
            return .con(.bool(a == b))
        case .lessThanByteString:
            let (a, b) = try twoByteStrings(args)
            return .con(.bool(precedes(a, b)))
        case .lessThanEqualsByteString:
            let (a, b) = try twoByteStrings(args)
            return .con(.bool(!precedes(b, a)))

        // MARK: — Crypto / hash
        case .sha2_256:
            let bs = try byteString(args[0])
            let digest = SHA256.hash(data: bs)
            return .con(.byteString(Data(digest)))
        case .sha3_256:
            let bs = try byteString(args[0])
            return .con(.byteString(try sha3_256(bs)))
        case .blake2b_256:
            let bs = try byteString(args[0])
            return .con(.byteString(try blake2b(bs, digestSize: 32)))
        case .blake2b_224:
            let bs = try byteString(args[0])
            return .con(.byteString(try blake2b(bs, digestSize: 28)))
        case .keccak_256:
            let bs = try byteString(args[0])
            return .con(.byteString(try keccak256(bs)))
        case .ripemd_160:
            let bs = try byteString(args[0])
            return .con(.byteString(try ripemd160(bs)))
        case .verifyEd25519Signature:
            let pubKey = try byteString(args[0])
            let msg    = try byteString(args[1])
            let sig    = try byteString(args[2])
            return .con(.bool(try verifyEd25519(pubKey: pubKey, msg: msg, sig: sig)))
        case .verifyEcdsaSecp256k1Signature:
            let pubKey  = try byteString(args[0])   // 33-byte compressed
            let msgHash = try byteString(args[1])   // 32-byte pre-hashed message
            let sig     = try byteString(args[2])   // 64-byte compact r||s
            return .con(.bool(try verifyEcdsaSecp256k1(pubKey: pubKey, msgHash: msgHash, sig: sig)))
        case .verifySchnorrSecp256k1Signature:
            let pubKey = try byteString(args[0])    // 32-byte x-only
            let msg    = try byteString(args[1])    // arbitrary-length message
            let sig    = try byteString(args[2])    // 64-byte BIP-340 signature
            return .con(.bool(try verifySchnorrSecp256k1(pubKey: pubKey, msg: msg, sig: sig)))

        // MARK: — String
        case .appendString:
            let (a, b) = try twoStrings(args)
            return .con(.string(a + b))
        case .equalsString:
            let (a, b) = try twoStrings(args)
            return .con(.bool(a.isIdenticalText(to: b)))
        case .encodeUtf8:
            let s = try string(args[0])
            return .con(.byteString(Data(s.utf8)))
        case .decodeUtf8:
            let bs = try byteString(args[0])
            guard let s = String(exactUTF8: bs) else {
                throw MachineError.typeError("decodeUtf8: invalid UTF-8")
            }
            return .con(.string(s))

        // MARK: — Control
        case .ifThenElse:
            let cond  = try bool(args[0])
            return cond ? args[1] : args[2]
        case .chooseUnit:
            _ = try unit(args[0])
            return args[1]
        case .trace:
            let msg = try string(args[0])
            logs.append(msg)
            return args[1]

        // MARK: — Pairs
        case .fstPair:
            if case .con(.pair(_, _, let a, _)) = args[0] { return .con(a) }
            throw MachineError.typeError("fstPair: not a pair")
        case .sndPair:
            if case .con(.pair(_, _, _, let b)) = args[0] { return .con(b) }
            throw MachineError.typeError("sndPair: not a pair")

        // MARK: — Lists
        case .chooseList:
            if case .con(.list(_, let items)) = args[0] {
                return items.isEmpty ? args[1] : args[2]
            }
            throw MachineError.typeError("chooseList: not a list")
        case .mkCons:
            let head = try constant(args[0])
            if case .con(.list(let t, let items)) = args[1] {
                guard head.hasType(t) else {
                    throw MachineError.typeError("mkCons: element type mismatch")
                }
                return .con(.list(t, items.adding(head)))
            }
            throw MachineError.typeError("mkCons: second arg not a list")
        case .headList:
            if case .con(.list(_, let items)) = args[0] {
                guard let first = items.first else { throw MachineError.evaluationFailure }
                return .con(first)
            }
            throw MachineError.typeError("headList: not a list")
        case .tailList:
            if case .con(.list(let t, let items)) = args[0] {
                guard !items.isEmpty else { throw MachineError.evaluationFailure }
                return .con(.list(t, items.removingFirst()))
            }
            throw MachineError.typeError("tailList: not a list")
        case .nullList:
            if case .con(.list(_, let items)) = args[0] {
                return .con(.bool(items.isEmpty))
            }
            throw MachineError.typeError("nullList: not a list")

        // MARK: — Data
        case .chooseData:
            let pd = try plutusData(args[0])
            switch pd {
            case .constructor: return args[1]
            case .map, .indefiniteMap: return args[2]
            case .array, .indefiniteArray: return args[3]
            case .bigInt:      return args[4]
            case .bytes:       return args[5]
            }
        case .constrData:
            let index  = try integer(args[0])
            // The ledger fails a script for a number outside 64 bits from
            // protocol version 11. Before that it held any integer, which
            // `Constr` has no room for, so those are refused here as well.
            guard let tag = UInt64(exactly: index) else {
                throw MachineError.typeError(
                    "constrData: constructor \(index) does not fit in 64 bits, which this evaluator needs")
            }
            let fields = try listOfData(args[1])
            return .con(.data(.constructor(Constr(tag: tag, fields: fields))))
        case .mapData:
            // Every pair, in order: Plutus maps may repeat a key.
            var map = MapPairs<PlutusData, PlutusData>()
            map.elements = try listOfPairs(args[0])
            return .con(.data(.map(map)))
        case .listData:
            let items = try listOfData(args[0])
            return .con(.data(.array(NestedList(items))))
        case .iData:
            let n = try integer(args[0])
            return .con(.data(.bigInt(BigInteger(bigInt: n))))
        case .bData:
            let bs = try byteString(args[0])
            return .con(.data(.bytes(try Bytes(from: bs))))
        case .unConstrData:
            let pd = try plutusData(args[0])
            guard case .constructor(let c) = pd else { throw MachineError.typeError("unConstrData") }
            let tag = UPLCConstant.integer(BigInt(c.tag ?? 0))
            let fields = UPLCConstant.list(.data, ConstantList(data: c.fields))
            return .con(.pair(.integer, .list(.data), tag, fields))
        case .unMapData:
            let pd = try plutusData(args[0])
            guard let m = pd.mapEntries else { throw MachineError.typeError("unMapData") }
            return .con(.list(.pair(.data, .data), ConstantList(pairs: m.elements)))
        case .unListData:
            let pd = try plutusData(args[0])
            guard let items = pd.listElements else { throw MachineError.typeError("unListData") }
            return .con(.list(.data, ConstantList(data: items)))
        case .unIData:
            let pd = try plutusData(args[0])
            guard case .bigInt(let n) = pd else { throw MachineError.typeError("unIData") }
            return .con(.integer(n.toBigInt()))
        case .unBData:
            let pd = try plutusData(args[0])
            guard case .bytes(let b) = pd else { throw MachineError.typeError("unBData") }
            return .con(.byteString(b.data))
        case .equalsData:
            // `PlutusData`'s own equality compares structure and content and
            // ignores how each part is represented, which is what the ledger
            // compares. It has to: a datum read off the chain and the same value
            // rebuilt by a script hold their bytes and their lists differently,
            // and comparing that detail made correct validators reject good
            // transactions.
            let a = try plutusData(args[0])
            let b = try plutusData(args[1])
            return .con(.bool(a == b))
        case .serialiseData:
            let pd = try serialisable(try plutusData(args[0]))
            let cborBytes = try pd.toCBORData()
            return .con(.byteString(Data(cborBytes)))
        case .mkPairData:
            let a = try plutusData(args[0])
            let b = try plutusData(args[1])
            return .con(.pair(.data, .data, .data(a), .data(b)))
        case .mkNilData:
            _ = try unit(args[0])
            return .con(.list(.data, []))
        case .mkNilPairData:
            _ = try unit(args[0])
            return .con(.list(.pair(.data, .data), []))

        // MARK: — Integer ↔ ByteString
        case .integerToByteString:
            let bigEndian = try bool(args[0])
            let width     = try safeInt(try integer(args[1]))
            guard width >= 0 else { throw MachineError.evaluationFailure }
            let n         = try integer(args[2])
            return .con(.byteString(try integerToByteString(n, width: width, bigEndian: bigEndian)))
        case .byteStringToInteger:
            let bigEndian = try bool(args[0])
            let bs        = try byteString(args[1])
            return .con(.integer(byteStringToInteger(bs, bigEndian: bigEndian)))

        // MARK: — Bitwise
        case .andByteString:
            let ext  = try bool(args[0])
            let (a, b) = try twoByteStrings([args[1], args[2]])
            return .con(.byteString(bitwise(a, b, extending: ext) { $0 & $1 }))
        case .orByteString:
            let ext  = try bool(args[0])
            let (a, b) = try twoByteStrings([args[1], args[2]])
            return .con(.byteString(bitwise(a, b, extending: ext) { $0 | $1 }))
        case .xorByteString:
            let ext  = try bool(args[0])
            let (a, b) = try twoByteStrings([args[1], args[2]])
            return .con(.byteString(bitwise(a, b, extending: ext) { $0 ^ $1 }))
        case .complementByteString:
            let bs = try byteString(args[0])
            return .con(.byteString(Data([UInt8](bs).map { ~$0 })))
        case .readBit:
            let bs  = try byteString(args[0])
            let idx = try safeInt(try integer(args[1]))
            guard idx >= 0 && idx < bs.count * 8 else { throw MachineError.evaluationFailure }
            // Plutus uses LSB-first bit ordering with little-endian byte order:
            // bit 0 = LSB of the LAST byte (byte at index N-1)
            let byteIdx = bs.count - 1 - (idx / 8)
            let byte = bs[bs.startIndex + byteIdx]
            let bit  = (byte >> (idx % 8)) & 1
            return .con(.bool(bit == 1))
        case .writeBits:
            var bs     = [UInt8](try byteString(args[0]))
            let indices = try listOfIndices(args[1])
            let value  = try bool(args[2])
            for idx in indices {
                guard idx >= 0 && idx < bs.count * 8 else { throw MachineError.evaluationFailure }
                // LSB-first bit ordering, little-endian byte order
                let byteIdx = bs.count - 1 - (idx / 8)
                let bitIdx  = idx % 8
                if value {
                    bs[byteIdx] |= (1 << bitIdx)
                } else {
                    bs[byteIdx] &= ~(1 << bitIdx)
                }
            }
            return .con(.byteString(Data(bs)))
        case .replicateByte:
            let count = try safeInt(try integer(args[0]))
            let byte  = try safeUInt8(try integer(args[1]))
            guard count >= 0 && count <= 8192 else { throw MachineError.evaluationFailure }
            return .con(.byteString(Data(repeating: byte, count: count)))
        case .shiftByteString:
            let bs       = try byteString(args[0])
            let shiftBig = try integer(args[1])
            // If shift magnitude exceeds bit length, result is all zeros
            let bitLen = BigInt(bs.count * 8)
            if bs.isEmpty {
                return .con(.byteString(bs))
            } else if shiftBig.magnitude >= bitLen.magnitude {
                return .con(.byteString(Data(count: bs.count)))
            }
            return .con(.byteString(shiftBytes(bs, by: Int(shiftBig))))
        case .rotateByteString:
            let bs     = try byteString(args[0])
            let rotBig = try integer(args[1])
            if bs.isEmpty {
                return .con(.byteString(bs))
            }
            return .con(.byteString(rotateBytes(bs, by: remainder(rotBig, bs.count * 8))))
        case .countSetBits:
            let bs = try byteString(args[0])
            return .con(.integer(BigInt([UInt8](bs).reduce(0) { $0 + $1.nonzeroBitCount })))
        case .findFirstSetBit:
            // Plutus: LSB-first, little-endian byte order
            // Scan from the LAST byte (byte 0 in Plutus = lowest significance)
            let bytes = [UInt8](try byteString(args[0]))
            guard let last = bytes.lastIndex(where: { $0 != 0 }) else { return .con(.integer(-1)) }
            return .con(.integer(BigInt((bytes.count - 1 - last) * 8 + bytes[last].trailingZeroBitCount)))

        // MARK: — BLS12-381 G1
        case .bls12_381_G1_add:
            let a = try g1Element(args[0])
            let b = try g1Element(args[1])
            return .con(.bls12_381G1Element(BLSG1Element((a + b))))
        case .bls12_381_G1_neg:
            let p = try g1Element(args[0])
            return .con(.bls12_381G1Element(BLSG1Element(p.negated())))
        case .bls12_381_G1_scalarMul:
            let scalar = try integer(args[0])
            let p      = try g1Element(args[1])
            return .con(.bls12_381G1Element(BLSG1Element(p.multiplied(by: scalar))))
        case .bls12_381_G1_equal:
            let a = try g1Element(args[0])
            let b = try g1Element(args[1])
            return .con(.bool(a == b))
        case .bls12_381_G1_compress:
            let p = try g1Element(args[0])
            return .con(.byteString(p.compress()))
        case .bls12_381_G1_uncompress:
            let bs = try byteString(args[0])
            let p  = try G1Point(compressed: bs)
            return .con(.bls12_381G1Element(BLSG1Element(p)))
        case .bls12_381_G1_hashToGroup:
            let msg = try byteString(args[0])
            let dst = try byteString(args[1])
            try checkDomainSeparationTag(dst)
            let p = G1Point.hash(to: msg, dst: dst)
            return .con(.bls12_381G1Element(BLSG1Element(p)))

        // MARK: — BLS12-381 G2
        case .bls12_381_G2_add:
            let a = try g2Element(args[0])
            let b = try g2Element(args[1])
            return .con(.bls12_381G2Element(BLSG2Element((a + b))))
        case .bls12_381_G2_neg:
            let p = try g2Element(args[0])
            return .con(.bls12_381G2Element(BLSG2Element(p.negated())))
        case .bls12_381_G2_scalarMul:
            let scalar = try integer(args[0])
            let p      = try g2Element(args[1])
            return .con(.bls12_381G2Element(BLSG2Element(p.multiplied(by: scalar))))
        case .bls12_381_G2_equal:
            let a = try g2Element(args[0])
            let b = try g2Element(args[1])
            return .con(.bool(a == b))
        case .bls12_381_G2_compress:
            let p = try g2Element(args[0])
            return .con(.byteString(p.compress()))
        case .bls12_381_G2_uncompress:
            let bs = try byteString(args[0])
            let p  = try G2Point(compressed: bs)
            return .con(.bls12_381G2Element(BLSG2Element(p)))
        case .bls12_381_G2_hashToGroup:
            let msg = try byteString(args[0])
            let dst = try byteString(args[1])
            try checkDomainSeparationTag(dst)
            let p = G2Point.hash(to: msg, dst: dst)
            return .con(.bls12_381G2Element(BLSG2Element(p)))

        // MARK: — BLS12-381 Pairing
        case .bls12_381_millerLoop:
            let g1 = try g1Element(args[0])
            let g2 = try g2Element(args[1])
            let result = Pairing.millerLoop(g1: g1, g2: g2)
            return .con(.bls12_381MlResult(fp12ToData(result)))
        case .bls12_381_mulMlResult:
            let a = try mlResult(args[0])
            let b = try mlResult(args[1])
            let product = a * b
            return .con(.bls12_381MlResult(fp12ToData(product)))
        case .bls12_381_finalVerify:
            let a = try mlResult(args[0])
            let b = try mlResult(args[1])
            return .con(.bool(Pairing.finalVerify(a, b)))

        // MARK: — Added with protocol version 11
        case .expModInteger:
            return .con(.integer(try power(
                of: try integer(args[0]), exponent: try integer(args[1]), modulus: try integer(args[2]))))
        case .dropList:
            let count = try integer(args[0])
            guard case .con(.list(let type, let items)) = args[1] else {
                throw MachineError.typeError("expected list")
            }
            // A negative count drops nothing, and one past the end everything.
            return .con(.list(type, items.removingFirst(Int(clamping: max(count, 0)))))
        case .lengthOfArray:
            return .con(.integer(BigInt(try array(args[0]).count)))
        case .listToArray:
            guard case .con(.list(let type, let items)) = args[0] else {
                throw MachineError.typeError("expected list")
            }
            return .con(.array(type, items.array))
        case .indexArray:
            let items = try array(args[0])
            let index = try safeInt(try integer(args[1]))
            guard items.indices.contains(index) else { throw MachineError.evaluationFailure }
            return .con(items[index])
        case .bls12_381_G1_multiScalarMul:
            let scalars = try scalars(args[0])
            guard case .con(.list(.bls12_381G1Element, let points)) = args[1] else {
                throw MachineError.typeError("expected list of BLS12-381 G1 elements")
            }
            // Whichever list is longer, the rest of it does not count.
            let sum = try zip(scalars, points).reduce(G1Point.infinity) { sum, term in
                sum + (try g1Element(.con(term.1))).multiplied(by: term.0)
            }
            return .con(.bls12_381G1Element(BLSG1Element(sum)))
        case .bls12_381_G2_multiScalarMul:
            let scalars = try scalars(args[0])
            guard case .con(.list(.bls12_381G2Element, let points)) = args[1] else {
                throw MachineError.typeError("expected list of BLS12-381 G2 elements")
            }
            let sum = try zip(scalars, points).reduce(G2Point.infinity) { sum, term in
                sum + (try g2Element(.con(term.1))).multiplied(by: term.0)
            }
            return .con(.bls12_381G2Element(BLSG2Element(sum)))
        case .insertCoin:
            let currency = try byteString(args[0])
            let token = try byteString(args[1])
            let quantity = try integer(args[2])
            let value = try ledgerValue(args[3])
            return .con(.value(try value.setting(token, in: currency, to: quantity)))
        case .lookupCoin:
            let currency = try byteString(args[0])
            let token = try byteString(args[1])
            return .con(.integer(try ledgerValue(args[2]).quantity(of: token, in: currency)))
        case .unionValue:
            return .con(.value(try ledgerValue(args[0]).adding(try ledgerValue(args[1]))))
        case .valueContains:
            guard let contains = try ledgerValue(args[0]).contains(try ledgerValue(args[1])) else {
                throw MachineError.evaluationFailure
            }
            return .con(.bool(contains))
        case .valueData:
            return .con(.data(try data(of: try ledgerValue(args[0]))))
        case .unValueData:
            return .con(.value(try value(of: try plutusData(args[0]))))
        case .scaleValue:
            let factor = try integer(args[0])
            return .con(.value(try ledgerValue(args[1]).scaled(by: factor)))
        }
    }
}

// MARK: — Argument extraction helpers

private func integer(_ v: Value) throws -> BigInt {
    guard case .con(.integer(let n)) = v else { throw MachineError.typeError("expected integer") }
    return n
}

private func byteString(_ v: Value) throws -> Data {
    guard case .con(.byteString(let d)) = v else { throw MachineError.typeError("expected bytestring") }
    return d
}

private func string(_ v: Value) throws -> String {
    guard case .con(.string(let s)) = v else { throw MachineError.typeError("expected string") }
    return s
}

private func bool(_ v: Value) throws -> Bool {
    guard case .con(.bool(let b)) = v else { throw MachineError.typeError("expected bool") }
    return b
}

private func unit(_ v: Value) throws -> Void {
    guard case .con(.unit) = v else { throw MachineError.typeError("expected unit") }
}

private func constant(_ v: Value) throws -> UPLCConstant {
    guard case .con(let c) = v else { throw MachineError.typeError("expected constant") }
    return c
}

private func plutusData(_ v: Value) throws -> PlutusData {
    guard case .con(.data(let pd)) = v else { throw MachineError.typeError("expected data") }
    return pd
}

/// `data` in the one form that the ledger's `serialiseData` writes: maps
/// definite, lists and constructor fields indefinite unless empty, and byte
/// strings in chunks of 64 bytes. Decoded data keeps the form it was read in,
/// and that of a value made by a script depends on the builtins it used.
///
/// Works through an explicit stack: a script can build data nested far deeper
/// than a thread's stack has room to recurse.
private func serialisable(_ data: PlutusData) throws -> PlutusData {
    enum Step {
        case visit(PlutusData)
        case constructor(Constr)
        case map(count: Int)
        case array(count: Int)
    }
    var steps: [Step] = [.visit(data)]
    var done: [PlutusData] = []

    func takeLast(_ count: Int) -> ArraySlice<PlutusData> {
        let items = done.suffix(count)
        done.removeLast(count)
        return items
    }

    while let step = steps.popLast() {
        switch step {
        case .visit(let node):
            switch node {
            case .constructor(let c):
                steps.append(.constructor(c))
                steps.append(contentsOf: c.fields.reversed().map { .visit($0) })
            case .map(let m), .indefiniteMap(let m):
                steps.append(.map(count: m.count))
                for (k, v) in m.reversed() {
                    steps.append(.visit(v))
                    steps.append(.visit(k))
                }
            case .array(let a):
                steps.append(.array(count: a.count))
                steps.append(contentsOf: a.reversed().map { .visit($0) })
            case .indefiniteArray(let a):
                let items = a.getAll()
                steps.append(.array(count: items.count))
                steps.append(contentsOf: items.reversed().map { .visit($0) })
            case .bigInt:
                done.append(node)
            case .bytes(let b):
                done.append(.bytes(try Bytes(from: b.data)))
            }
        case .constructor(let c):
            done.append(.constructor(Constr(
                tag: c.tag, fields: Array(takeLast(c.fields.count)), useIndefiniteList: true)))
        case .map(let count):
            var items = takeLast(count * 2).makeIterator()
            var pairs = MapPairs<PlutusData, PlutusData>()
            while let k = items.next(), let v = items.next() { pairs.append(key: k, value: v) }
            done.append(.map(pairs))
        case .array(let count):
            done.append(dataList(Array(takeLast(count))))
        }
    }
    return done[0]
}

private func twoIntegers(_ args: [Value]) throws -> (BigInt, BigInt) {
    (try integer(args[0]), try integer(args[1]))
}

private func twoByteStrings(_ args: [Value]) throws -> (Data, Data) {
    (try byteString(args[0]), try byteString(args[1]))
}

private func twoStrings(_ args: [Value]) throws -> (String, String) {
    (try string(args[0]), try string(args[1]))
}

private func listOfData(_ v: Value) throws -> [PlutusData] {
    guard case .con(.list(.data, let items)) = v, let data = items.data else {
        throw MachineError.typeError("expected list of data")
    }
    return data
}

private func array(_ v: Value) throws -> [UPLCConstant] {
    guard case .con(.array(_, let items)) = v else { throw MachineError.typeError("expected array") }
    return items
}

private func ledgerValue(_ v: Value) throws -> UPLCValue {
    guard case .con(.value(let value)) = v else { throw MachineError.typeError("expected value") }
    return value
}

private func listOfPairs(_ v: Value) throws -> [(key: PlutusData, value: PlutusData)] {
    guard case .con(.list(.pair(.data, .data), let items)) = v, let pairs = items.pairs else {
        throw MachineError.typeError("expected list of data pairs")
    }
    return pairs
}

private func listOfIndices(_ v: Value) throws -> [Int] {
    guard case .con(.list(.integer, let items)) = v else {
        throw MachineError.typeError("expected list of integers")
    }
    // An index beyond Int's range is out of bounds: a failure, not a trap.
    return try items.map { try safeInt(try integer(.con($0))) }
}

// MARK: — Modular powers

/// `base` to the power of `exponent`, modulo `modulus`, from zero up to the
/// modulus. Fails for a negative exponent when `base` has no inverse.
///
/// What fails, and in which order it is looked at, is as in
/// `PlutusCore.Crypto.ExpMod`: a modulus of one gives zero however large the
/// other numbers are.
private func power(of base: BigInt, exponent: BigInt, modulus: BigInt) throws -> BigInt {
    let bits = 8_191
    guard modulus > 0, modulus.magnitude.bitWidth <= bits else { throw MachineError.evaluationFailure }
    if modulus == 1 { return 0 }
    guard !(base.isZero && exponent < 0),
        BuiltinLimits.fits(base, bits: bits + 1), BuiltinLimits.fits(exponent, bits: bits + 1)
    else { throw MachineError.evaluationFailure }

    var base = base.modulus(modulus)
    if exponent < 0 {
        guard let inverse = base.inverse(modulus) else { throw MachineError.evaluationFailure }
        base = inverse
    }
    return BigInt(base.magnitude.power(exponent.magnitude, modulus: modulus.magnitude))
}

// MARK: — Values as data

/// The most quantities that `valueData` writes out.
private let largestValueAsData = 40_000

private func data(of value: UPLCValue) throws -> PlutusData {
    guard value.count <= largestValueAsData else { throw MachineError.evaluationFailure }
    func map(_ entries: [(key: PlutusData, value: PlutusData)]) -> PlutusData {
        var map = MapPairs<PlutusData, PlutusData>()
        map.elements = entries
        return .map(map)
    }
    return map(try value.entries.map { currency, tokens in
        (.bytes(try Bytes(from: currency)), map(try tokens.map { token, quantity in
            (.bytes(try Bytes(from: token)), .bigInt(BigInteger(bigInt: quantity)))
        }))
    })
}

/// The value that `data` stands for. It must be exactly what `valueData` would
/// have written: a value from a script context, which can have entries out of
/// order or zeros, fails instead of being put right.
private func value(of data: PlutusData) throws -> UPLCValue {
    func entries(_ data: PlutusData) throws -> [(key: PlutusData, value: PlutusData)] {
        guard let map = data.mapEntries else { throw MachineError.typeError("unValueData") }
        return map.elements
    }
    func bytes(_ data: PlutusData) throws -> Data {
        guard case .bytes(let bytes) = data else { throw MachineError.typeError("unValueData") }
        return bytes.data
    }
    return try UPLCValue(try entries(data).map { currency, tokens in
        (try bytes(currency), try entries(tokens).map { token, quantity in
            guard case .bigInt(let quantity) = quantity else { throw MachineError.typeError("unValueData") }
            return (try bytes(token), quantity.toBigInt())
        })
    })
}

// MARK: — BLS12-381 argument extraction helpers

/// The scalars of a multi-scalar multiplication. Every one must be in bounds,
/// even those past the last point.
private func scalars(_ v: Value) throws -> [BigInt] {
    guard case .con(.list(.integer, let items)) = v else {
        throw MachineError.typeError("expected list of integers")
    }
    return try items.map {
        let scalar = try integer(.con($0))
        guard BuiltinLimits.fits(scalar, bits: BuiltinLimits.scalar) else {
            throw MachineError.evaluationFailure
        }
        return scalar
    }
}

/// Hashing to a curve takes a tag of at most 255 bytes, and the ledger fails a
/// script that gives a longer one.
private func checkDomainSeparationTag(_ tag: Data) throws {
    guard tag.count <= 255 else {
        throw MachineError.typeError("hashToGroup: the domain separation tag is longer than 255 bytes")
    }
}

private func g1Element(_ v: Value) throws -> G1Point {
    guard case .con(.bls12_381G1Element(let element)) = v else {
        throw MachineError.typeError("expected BLS12-381 G1 element")
    }
    return element.point
}

private func g2Element(_ v: Value) throws -> G2Point {
    guard case .con(.bls12_381G2Element(let element)) = v else {
        throw MachineError.typeError("expected BLS12-381 G2 element")
    }
    return element.point
}

private func mlResult(_ v: Value) throws -> Fp12 {
    guard case .con(.bls12_381MlResult(let d)) = v else {
        throw MachineError.typeError("expected BLS12-381 Miller loop result")
    }
    return dataToFp12(d)
}

/// Serialize an Fp12 value to raw bytes.
/// Fp12 is a thin wrapper around blst_fp12 — we serialize by copying the struct's memory.
private func fp12ToData(_ fp12: Fp12) -> Data {
    var value = fp12
    return withUnsafeBytes(of: &value) { Data($0) }
}

/// Deserialize raw bytes back to an Fp12 value.
private func dataToFp12(_ data: Data) -> Fp12 {
    precondition(data.count == MemoryLayout<Fp12>.size,
                 "BLS12-381 ML result data has wrong size: \(data.count) vs \(MemoryLayout<Fp12>.size)")
    return data.withUnsafeBytes { ptr in
        ptr.load(as: Fp12.self)
    }
}

// MARK: — Safe Int conversion from BigInt

/// Safely convert a BigInt to Int, throwing on overflow instead of crashing.
private func safeInt(_ n: BigInt) throws -> Int {
    guard n >= BigInt(Int.min) && n <= BigInt(Int.max) else {
        throw MachineError.evaluationFailure
    }
    return Int(n)
}

/// Safely convert a BigInt to UInt8, throwing on overflow.
private func safeUInt8(_ n: BigInt) throws -> UInt8 {
    guard n >= 0 && n <= 255 else {
        throw MachineError.evaluationFailure
    }
    return UInt8(n)
}

// MARK: — Integer arithmetic helpers

/// `a + b`, starting from the longer of the two. Adding to the shorter one
/// makes it grow a word at a time, which takes far longer.
private func sum(_ a: BigInt, _ b: BigInt) -> BigInt {
    a.magnitude.bitWidth >= b.magnitude.bitWidth ? a + b : b + a
}

/// Haskell's `div` and `mod`: the quotient is rounded down, and the remainder
/// has the sign of the divisor.
private func floorDivision(_ a: BigInt, _ b: BigInt) -> (quotient: BigInt, remainder: BigInt) {
    let (quotient, remainder) = a.quotientAndRemainder(dividingBy: b)
    guard !remainder.isZero, (remainder < 0) != (b < 0) else { return (quotient, remainder) }
    return (quotient - 1, sum(remainder, b))
}

/// `value` modulo `modulus`, from zero up. One division of machine words for
/// each word of `value`, and no big numbers in between.
private func remainder(_ value: BigInt, _ modulus: Int) -> Int {
    let divisor = UInt(modulus)
    var remainder: UInt = 0
    for word in value.magnitude.words.reversed() {
        remainder = divisor.dividingFullWidth((remainder, word)).remainder
    }
    if value < 0, remainder != 0 { remainder = divisor - remainder }
    return Int(remainder)
}

// MARK: — Crypto helpers

private func blake2b(_ data: Data, digestSize: Int) throws -> Data {
    // Use the one-shot API which correctly sizes the output buffer,
    // avoiding a bug in SwiftNaCl's streaming blake2bFinal that
    // allocates a bytesMax-sized buffer and returns it un-truncated.
    let sodium = Sodium()
    return try sodium.cryptoGenericHash.blake2bSaltPersonal(
        data: data,
        digestSize: digestSize
    )
}

private func sha3_256(_ data: Data) throws -> Data {
    Data(CryptoSwift.SHA3(variant: .sha256).calculate(for: Array(data)))
}

private func keccak256(_ data: Data) throws -> Data {
    Data(CryptoSwift.SHA3(variant: .keccak256).calculate(for: Array(data)))
}

private func ripemd160(_ data: Data) throws -> Data {
    RIPEMD160.hash(data)
}

private func verifyEd25519(pubKey: Data, msg: Data, sig: Data) throws -> Bool {
    guard pubKey.count == 32 else { throw MachineError.evaluationFailure }
    guard sig.count == 64 else { throw MachineError.evaluationFailure }
    // The ledger verifies with libsodium, which refuses some keys and signatures
    // that CryptoKit accepts: points of small order, and points not written in
    // the one standard way.
    return (try? VerifyKey(key: pubKey).verify(smessage: msg, signature: sig)) != nil
}

// MARK: — SECP256k1 helpers

/// Verify an ECDSA signature over the SECP256k1 curve (CIP-0049).
/// Uses the libsecp256k1 C API directly to avoid Digest protocol ambiguity
/// and to pass the pre-hashed 32-byte message without double-hashing.
/// - Parameters:
///   - pubKey: 33-byte compressed public key (SEC1 format)
///   - msgHash: 32-byte pre-hashed message
///   - sig: 64-byte compact signature (r || s)
/// - Returns: true if the signature is valid
private func verifyEcdsaSecp256k1(pubKey: Data, msgHash: Data, sig: Data) throws -> Bool {
    guard pubKey.count == 33 else {
        throw MachineError.typeError("verifyEcdsaSecp256k1Signature: pubkey must be 33 bytes")
    }
    guard msgHash.count == 32 else {
        throw MachineError.typeError("verifyEcdsaSecp256k1Signature: message hash must be 32 bytes")
    }
    guard sig.count == 64 else {
        throw MachineError.typeError("verifyEcdsaSecp256k1Signature: signature must be 64 bytes")
    }

    guard let ctx = secp256k1_context_create(UInt32(SECP256K1_CONTEXT_VERIFY)) else {
        throw MachineError.typeError("verifyEcdsaSecp256k1Signature: failed to create secp256k1 context")
    }
    defer { secp256k1_context_destroy(ctx) }

    // Parse the 33-byte compressed public key
    var parsedPubKey = secp256k1_pubkey()
    guard secp256k1_ec_pubkey_parse(ctx, &parsedPubKey, Array(pubKey), pubKey.count) == 1 else {
        throw MachineError.typeError("verifyEcdsaSecp256k1Signature: invalid public key")
    }

    // Parse the 64-byte compact (r||s) signature
    var parsedSig = secp256k1_ecdsa_signature()
    guard secp256k1_ecdsa_signature_parse_compact(ctx, &parsedSig, Array(sig)) == 1 else {
        throw MachineError.typeError("verifyEcdsaSecp256k1Signature: invalid signature")
    }

    // Cardano (CIP-0049) requires signatures to use low-S form.
    // secp256k1_ecdsa_signature_normalize returns 1 if the signature had a
    // high-S component (and was normalised), 0 if it was already low-S.
    // Reject high-S signatures outright rather than accepting them after normalisation.
    var normalizedSig = secp256k1_ecdsa_signature()
    let wasHighS = secp256k1_ecdsa_signature_normalize(ctx, &normalizedSig, &parsedSig)
    guard wasHighS == 0 else {
        return false
    }

    // Verify: passes the raw 32-byte hash directly to secp256k1_ecdsa_verify
    return secp256k1_ecdsa_verify(ctx, &parsedSig, Array(msgHash), &parsedPubKey) == 1
}

/// Verify a Schnorr signature over the SECP256k1 curve (CIP-0049 / BIP-340).
/// - Parameters:
///   - pubKey: 32-byte x-only public key
///   - msg: arbitrary-length message
///   - sig: 64-byte BIP-340 signature
/// - Returns: true if the signature is valid
private func verifySchnorrSecp256k1(pubKey: Data, msg: Data, sig: Data) throws -> Bool {
    guard pubKey.count == 32 else {
        throw MachineError.typeError("verifySchnorrSecp256k1Signature: pubkey must be 32 bytes")
    }
    guard sig.count == 64 else {
        throw MachineError.typeError("verifySchnorrSecp256k1Signature: signature must be 64 bytes")
    }
    // Like Plutus, a key that is not a valid x-only point is an evaluation failure.
    let xonlyKey: P256K.Schnorr.XonlyKey
    do {
        xonlyKey = try P256K.Schnorr.XonlyKey(dataRepresentation: pubKey)
    } catch {
        throw MachineError.typeError("verifySchnorrSecp256k1Signature: invalid public key")
    }
    let signature: P256K.Schnorr.SchnorrSignature
    do {
        signature = try P256K.Schnorr.SchnorrSignature(dataRepresentation: sig)
    } catch {
        throw MachineError.typeError("verifySchnorrSecp256k1Signature: invalid signature")
    }
    return xonlyKey.isValid(signature, for: Array(msg))
}

// MARK: — IntegerToByteString

private let maxIntegerToByteStringLength = 8192

private func integerToByteString(_ n: BigInt, width: Int, bigEndian: Bool) throws -> Data {
    guard n >= 0 else { throw MachineError.typeError("integerToByteString: negative integer") }
    var bytes = n.magnitude.serialize()   // big-endian bytes from BigUInt
    // Remove leading zero byte that BigUInt.serialize() may add
    if bytes.first == 0 && bytes.count > 1 { bytes.removeFirst() }
    if width > 0 {
        guard bytes.count <= width else { throw MachineError.integerToByteStringTooLong }
        guard width <= maxIntegerToByteStringLength else { throw MachineError.integerToByteStringTooLong }
        bytes = Data(count: width - bytes.count) + bytes
    } else {
        guard bytes.count <= maxIntegerToByteStringLength else { throw MachineError.integerToByteStringTooLong }
    }
    if !bigEndian { bytes.reverse() }
    return Data(bytes)
}

private func byteStringToInteger(_ data: Data, bigEndian: Bool) -> BigInt {
    var bytes = Array(data)
    if !bigEndian { bytes.reverse() }
    return BigInt(BigUInt(Data(bytes)))
}

// MARK: — Bitwise helpers

/// Whether `a` comes before `b`, byte by byte.
private func precedes(_ a: Data, _ b: Data) -> Bool {
    a.withUnsafeBytes { a in
        b.withUnsafeBytes { b in
            let shared = min(a.count, b.count)
            if shared > 0 {
                let order = memcmp(a.baseAddress!, b.baseAddress!, shared)
                if order != 0 { return order < 0 }
            }
            return a.count < b.count
        }
    }
}

/// Combines two byte strings from their first byte on. The result is as long as
/// the longer one when `extending`, which keeps the rest of its bytes, and
/// otherwise as long as the shorter one.
///
/// `combine` must not depend on the order of its arguments.
@inline(__always)
private func bitwise(
    _ a: Data, _ b: Data, extending: Bool, _ combine: (UInt8, UInt8) -> UInt8
) -> Data {
    let (long, short) = a.count >= b.count ? (a, b) : (b, a)
    var result = [UInt8](extending ? long : long.prefix(short.count))
    short.withUnsafeBytes { short in
        result.withUnsafeMutableBufferPointer { result in
            for index in 0..<short.count { result[index] = combine(result[index], short[index]) }
        }
    }
    return Data(result)
}

/// `data` shifted by `shift` bits, towards the first byte when positive, with
/// zeros moved in. `shift` must be less than its length in bits either way.
private func shiftBytes(_ data: Data, by shift: Int) -> Data {
    let source = [UInt8](data)
    let count = source.count
    var result = [UInt8](repeating: 0, count: count)
    let (bytes, bits) = Int(shift.magnitude).quotientAndRemainder(dividingBy: 8)
    if shift >= 0 {
        for index in 0..<(count - bytes) {
            let next = index + bytes + 1 < count ? source[index + bytes + 1] : 0
            // Shifting a byte by 8 or more gives zero.
            result[index] = source[index + bytes] << bits | next >> (8 - bits)
        }
    } else {
        for index in bytes..<count {
            let previous = index > bytes ? source[index - bytes - 1] : 0
            result[index] = source[index - bytes] >> bits | previous << (8 - bits)
        }
    }
    return Data(result)
}

/// `data` rotated by `rotation` bits towards the first byte. `rotation` must be
/// from zero to less than its length in bits.
private func rotateBytes(_ data: Data, by rotation: Int) -> Data {
    let source = [UInt8](data)
    let count = source.count
    let (bytes, bits) = rotation.quotientAndRemainder(dividingBy: 8)
    var result = [UInt8](repeating: 0, count: count)
    var from = bytes
    for index in 0..<count {
        let next = from + 1 < count ? from + 1 : 0
        result[index] = source[from] << bits | source[next] >> (8 - bits)
        from = next
    }
    return Data(result)
}

// MARK: — BigInteger → BigInt bridge

extension SwiftCardanoCore.BigInteger {
    func toBigInt() -> BigInt {
        switch self {
        case .int(let n):    return BigInt(n)
        case .bigUInt(let n): return BigInt(n)
        case .bigNInt(let n): return n
        }
    }
}

extension SwiftCardanoCore.BigInteger {
    init(bigInt: BigInt) {
        if bigInt >= 0 {
            self = .bigUInt(bigInt.magnitude)
        } else {
            self = .bigNInt(bigInt)
        }
    }
}
