import BigInt

/// How large the arguments of builtins may be.
///
/// From protocol version 11 (van Rossem) the ledger fails a script that gives a
/// builtin a longer byte string or integer. Which arguments that holds for is
/// taken from `PlutusCore.Default.Builtins` in Plutus 1.73.0.0, where
/// `CByteString` and `CInteger` mark them. A few builtins have no limit there:
/// `equalsInteger`, `lengthOfByteString` and `verifyEcdsaSecp256k1Signature`
/// among them.
enum BuiltinLimits {
    /// In bytes.
    static let byteString = 65_536
    /// For `writeBits`, in bytes.
    static let writtenByteString = 4_096
    /// In bits, with the sign.
    static let integer = 262_144
    /// For a scalar that a BLS point is multiplied by, in bits with the sign.
    static let scalar = 4_096

    /// Throws ``MachineError/argumentTooLarge(_:)`` for an argument over its
    /// limit. Arguments of the wrong type are left for the builtin to report.
    static func check(
        _ arguments: [Value], of function: DefaultFunction, protocolMajorVersion: Int
    ) throws {
        guard protocolMajorVersion >= 11 else { return }
        // Plutus lifts the limit on integers again for version 12.
        let limitsIntegers = protocolMajorVersion == 11

        func bytes(_ indices: Int..., limit: Int = byteString) throws {
            for index in indices {
                if case .con(.byteString(let bytes)) = arguments[index], bytes.count > limit {
                    throw MachineError.argumentTooLarge(function)
                }
            }
        }
        func integers(_ indices: Int..., bits: Int = integer) throws {
            for index in indices {
                if case .con(.integer(let number)) = arguments[index], !fits(number, bits: bits) {
                    throw MachineError.argumentTooLarge(function)
                }
            }
        }

        switch function {
        case .addInteger, .subtractInteger, .multiplyInteger, .divideInteger, .quotientInteger,
            .remainderInteger, .modInteger, .lessThanInteger, .lessThanEqualsInteger:
            if limitsIntegers { try integers(0, 1) }
        case .consByteString:
            if limitsIntegers { try integers(0) }
            try bytes(1)
        case .appendByteString, .equalsByteString, .lessThanByteString, .lessThanEqualsByteString:
            try bytes(0, 1)
        case .sliceByteString:
            try bytes(2)
        case .indexByteString, .readBit, .complementByteString, .countSetBits, .findFirstSetBit,
            .decodeUtf8, .sha2_256, .sha3_256, .blake2b_256, .blake2b_224, .keccak_256, .ripemd_160,
            .bls12_381_G1_hashToGroup, .bls12_381_G2_hashToGroup:
            try bytes(0)
        case .verifyEd25519Signature, .verifySchnorrSecp256k1Signature, .byteStringToInteger:
            try bytes(1)
        case .andByteString, .orByteString, .xorByteString:
            try bytes(1, 2)
        case .writeBits:
            try bytes(0, limit: writtenByteString)
        case .shiftByteString, .rotateByteString:
            try integers(1, bits: Int64.bitWidth)
        case .bls12_381_G1_scalarMul, .bls12_381_G2_scalarMul:
            try integers(0, bits: scalar)
        default:
            break
        }
    }

    /// Whether `number` can be written in `bits` bits of two's complement.
    static func fits(_ number: BigInt, bits: Int) -> Bool {
        let magnitude = number.magnitude
        if magnitude.bitWidth < bits { return true }
        // The lowest number has one more bit in its magnitude than the highest.
        return number < 0 && magnitude.bitWidth == bits && magnitude.trailingZeroBitCount == bits - 1
    }
}
