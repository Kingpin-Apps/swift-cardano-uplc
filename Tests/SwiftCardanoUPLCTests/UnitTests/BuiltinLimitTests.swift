import BigInt
import Foundation
import SwiftBLST
import SwiftCardanoCore
import Testing
@testable import SwiftCardanoUPLC

private typealias Argument = SwiftCardanoUPLC.Value

/// From protocol version 11 the ledger fails a script that gives a builtin too
/// large an argument.
@Suite("Limits on the arguments of builtins")
struct BuiltinLimitTests {
    private static let small = Argument.con(.byteString(Data([1])))
    private static let one = Argument.con(.integer(1))
    private static let yes = Argument.con(.bool(true))

    private static func bytes(_ count: Int) -> Argument { .con(.byteString(Data(repeating: 0x61, count: count))) }

    /// Whether the builtin refuses its arguments as too large. Whatever else it
    /// answers does not matter here.
    private static func refuses(_ function: DefaultFunction, _ arguments: [Argument], protocol version: Int?) -> Bool {
        let model = CostModel(
            machineStepCosts: CostModel.placeholder().machineStepCosts, builtinCosts: [:],
            version: .v3, protocolMajorVersion: version)
        var logs: [String] = []
        do {
            _ = try BuiltinRuntime.apply(function, to: arguments, costModel: model, logs: &logs)
            return false
        } catch {
            return error as? MachineError == .argumentTooLarge(function)
        }
    }

    /// Each builtin with a limited byte string: the arguments, and which of
    /// them are limited.
    private static let byteStrings: [(DefaultFunction, [Argument], [Int])] = [
        (.appendByteString, [small, small], [0, 1]), (.consByteString, [one, small], [1]),
        (.sliceByteString, [one, one, small], [2]), (.indexByteString, [small, one], [0]),
        (.equalsByteString, [small, small], [0, 1]), (.lessThanByteString, [small, small], [0, 1]),
        (.lessThanEqualsByteString, [small, small], [0, 1]),
        (.sha2_256, [small], [0]), (.sha3_256, [small], [0]), (.blake2b_256, [small], [0]),
        (.blake2b_224, [small], [0]), (.keccak_256, [small], [0]), (.ripemd_160, [small], [0]),
        (.verifyEd25519Signature, [bytes(32), small, bytes(64)], [1]),
        (.verifySchnorrSecp256k1Signature, [bytes(32), small, bytes(64)], [1]),
        (.decodeUtf8, [small], [0]), (.byteStringToInteger, [yes, small], [1]),
        (.andByteString, [yes, small, small], [1, 2]), (.orByteString, [yes, small, small], [1, 2]),
        (.xorByteString, [yes, small, small], [1, 2]), (.complementByteString, [small], [0]),
        (.readBit, [small, one], [0]), (.countSetBits, [small], [0]), (.findFirstSetBit, [small], [0]),
        (.bls12_381_G1_hashToGroup, [small, small], [0]), (.bls12_381_G2_hashToGroup, [small, small], [0]),
    ]

    @Test func limitedByteStrings() {
        for (function, arguments, limited) in Self.byteStrings {
            for index in limited {
                func refuses(_ count: Int, _ version: Int?) -> Bool {
                    var arguments = arguments
                    arguments[index] = Self.bytes(count)
                    return Self.refuses(function, arguments, protocol: version)
                }
                #expect(!refuses(65_536, 11), "\(function) \(index)")
                #expect(refuses(65_537, 11), "\(function) \(index)")
                #expect(refuses(65_537, 12), "\(function) \(index)")
                #expect(!refuses(65_537, 10), "\(function) \(index)")
                #expect(!refuses(65_537, nil), "\(function) \(index)")
            }
        }
    }

    @Test func limitedIntegers() {
        let highest = BigInt(1) << 262_143 - 1, lowest = -(BigInt(1) << 262_143)
        let functions: [DefaultFunction] = [
            .addInteger, .subtractInteger, .multiplyInteger, .divideInteger, .quotientInteger,
            .remainderInteger, .modInteger, .lessThanInteger, .lessThanEqualsInteger,
        ]
        let places = functions.flatMap { function in [0, 1].map { (function, [Self.one, Self.one], $0) } }
            + [(.consByteString, [Self.one, Self.small], 0)]
        for (function, arguments, index) in places {
            func refuses(_ number: BigInt, _ version: Int) -> Bool {
                var arguments = arguments
                arguments[index] = .con(.integer(number))
                return Self.refuses(function, arguments, protocol: version)
            }
            for number in [highest, lowest] { #expect(!refuses(number, 11), "\(function) \(index)") }
            for number in [highest + 1, lowest - 1] {
                #expect(refuses(number, 11), "\(function) \(index)")
                #expect(!refuses(number, 10), "\(function) \(index)")
                #expect(!refuses(number, 12), "\(function) \(index)")
            }
        }
    }

    @Test func writeBits() {
        let indices = Argument.con(.list(.integer, [.integer(0)]))
        for (count, version, refused) in [(4_096, 11, false), (4_097, 11, true), (4_097, 12, true), (4_097, 10, false)] {
            #expect(Self.refuses(.writeBits, [Self.bytes(count), indices, Self.yes], protocol: version) == refused)
        }
    }

    @Test(arguments: [DefaultFunction.shiftByteString, .rotateByteString]) func shifts(function: DefaultFunction) {
        for (number, fits) in [
            (BigInt(Int64.max), true), (BigInt(Int64.min), true),
            (BigInt(Int64.max) + 1, false), (BigInt(Int64.min) - 1, false),
        ] {
            let arguments = [Self.small, .con(.integer(number))]
            #expect(Self.refuses(function, arguments, protocol: 11) == !fits)
            #expect(!Self.refuses(function, arguments, protocol: 10))
        }
    }

    /// Only the scalars over the limit, which never reach the multiplication.
    @Test func scalars() throws {
        #expect(BuiltinLimits.fits(BigInt(1) << 4_095 - 1, bits: BuiltinLimits.scalar))
        #expect(BuiltinLimits.fits(-(BigInt(1) << 4_095), bits: BuiltinLimits.scalar))
        for number in [BigInt(1) << 4_095, -(BigInt(1) << 4_095) - 1] {
            for function in [DefaultFunction.bls12_381_G1_scalarMul, .bls12_381_G2_scalarMul] {
                #expect(Self.refuses(function, [.con(.integer(number)), Self.one], protocol: 11))
            }
        }
    }

    /// Plutus gives these no limit.
    @Test func unlimited() {
        let long = Self.bytes(70_000), huge = Argument.con(.integer(BigInt(1) << 300_000))
        #expect(!Self.refuses(.lengthOfByteString, [long], protocol: 11))
        #expect(!Self.refuses(.equalsInteger, [huge, huge], protocol: 11))
        #expect(!Self.refuses(.verifyEcdsaSecp256k1Signature, [Self.bytes(33), long, Self.bytes(64)], protocol: 11))
    }

    /// The version comes from the protocol parameters, for a script as a whole.
    @Test func wholeScript() throws {
        let bytes = String(repeating: "00", count: 65_537)
        var parser = UPLCParser()
        let converter = DeBruijnConverter()
        let program = try converter.convertToNamed(converter.convert(parser.parse(
            "(program 1.0.0 [ (builtin sha2_256) (con bytestring #\(bytes)) ])")))
        for (version, passes) in [(9, true), (10, true), (11, false)] {
            let model = try CostModel.fromParameters(
                CostModelVariantTests.table(for: .v2), version: .v2, protocolMajorVersion: version)
            var machine = CEKMachine(costModel: model)
            let outcome = machine.evaluate(program).outcome
            if passes {
                #expect(throws: Never.self) { try outcome.get() }
            } else {
                #expect(throws: MachineError.argumentTooLarge(.sha2_256)) { try outcome.get() }
            }
        }
    }

    @Test func modelsKeepTheProtocolVersion() {
        #expect(CostModel.placeholder().protocolMajorVersion == nil)
        #expect(CostModel.placeholder().running(.v2, protocolMajorVersion: 11).protocolMajorVersion == 11)
    }
}
