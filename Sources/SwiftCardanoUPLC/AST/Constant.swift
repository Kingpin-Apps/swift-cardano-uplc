@preconcurrency import BigInt
import Foundation
import SwiftCardanoCore

/// UPLC constant values.
/// Flat constant tags: Integer=0, ByteString=1, String=2, Unit=3, Bool=4,
/// ProtoList=5, ProtoPair=6, Data=8, G1=9, G2=10, MlResult=11, ProtoArray=12,
/// Value=13
public indirect enum UPLCConstant: @unchecked Sendable {
    case integer(BigInt)
    case byteString(Data)
    case string(String)
    case unit
    case bool(Bool)
    /// A typed list of constants (ProtoList in Rust).
    case list(UPLCType, ConstantList)
    /// A typed pair of constants (ProtoPair in Rust).
    case pair(UPLCType, UPLCType, UPLCConstant, UPLCConstant)
    /// Plutus on-chain data (PlutusData from SwiftCardanoCore).
    case data(PlutusData)
    /// A point of G1.
    case bls12_381G1Element(BLSG1Element)
    /// A point of G2.
    case bls12_381G2Element(BLSG2Element)
    /// Miller loop result (576 bytes).
    case bls12_381MlResult(Data)
    /// A typed array of constants (ProtoArray in Rust).
    case array(UPLCType, [UPLCConstant])
    /// Quantities of tokens by currency.
    case value(UPLCValue)
}

extension UPLCConstant {
    /// A typed list of the constants in an array.
    public static func list(_ type: UPLCType, _ items: [UPLCConstant]) -> UPLCConstant {
        .list(type, ConstantList(items))
    }

    /// Whether this is a constant of `type`, whatever a list, array or pair holds.
    func hasType(_ type: UPLCType) -> Bool {
        switch (self, type) {
        case (.integer, .integer), (.byteString, .byteString), (.string, .string), (.unit, .unit),
            (.bool, .bool), (.data, .data), (.bls12_381G1Element, .bls12_381G1Element),
            (.bls12_381G2Element, .bls12_381G2Element), (.bls12_381MlResult, .bls12_381MlResult),
            (.value, .value):
            return true
        case (.list(let item, _), .list(let expected)), (.array(let item, _), .array(let expected)):
            return item == expected
        case (.pair(let first, let second, _, _), .pair(let expectedFirst, let expectedSecond)):
            return first == expectedFirst && second == expectedSecond
        default:
            return false
        }
    }
}

extension String {
    /// The text that `bytes` is the UTF-8 of, exactly, or `nil` if they are not
    /// UTF-8. Foundation's own conversion drops a leading byte order mark.
    init?<Bytes: Collection>(exactUTF8 bytes: Bytes) where Bytes.Element == UInt8 {
        // Bytes that are not UTF-8 are replaced, so they do not come back.
        self.init(decoding: bytes, as: UTF8.self)
        guard utf8.elementsEqual(bytes) else { return nil }
    }

    /// Whether both have the same UTF-8 bytes. `==` also holds two ways of
    /// writing an accented letter to be equal, which Plutus does not.
    func isIdenticalText(to other: String) -> Bool {
        utf8.count == other.utf8.count && utf8.elementsEqual(other.utf8)
    }
}

extension UPLCConstant: Equatable {
    public static func == (lhs: UPLCConstant, rhs: UPLCConstant) -> Bool {
        switch (lhs, rhs) {
        case (.integer(let a), .integer(let b)): return a == b
        case (.byteString(let a), .byteString(let b)): return a == b
        case (.string(let a), .string(let b)): return a.isIdenticalText(to: b)
        case (.unit, .unit): return true
        case (.bool(let a), .bool(let b)): return a == b
        case (.list(let t1, let a), .list(let t2, let b)): return t1 == t2 && a == b
        case (.pair(let t1a, let t1b, let v1a, let v1b), .pair(let t2a, let t2b, let v2a, let v2b)):
            return t1a == t2a && t1b == t2b && v1a == v2a && v1b == v2b
        case (.data(let a), .data(let b)): return a == b
        case (.bls12_381G1Element(let a), .bls12_381G1Element(let b)): return a == b
        case (.bls12_381G2Element(let a), .bls12_381G2Element(let b)): return a == b
        case (.bls12_381MlResult(let a), .bls12_381MlResult(let b)): return a == b
        case (.array(let t1, let a), .array(let t2, let b)): return t1 == t2 && a == b
        case (.value(let a), .value(let b)): return a == b
        default: return false
        }
    }
}
