import Foundation
import SwiftCardanoCore

// What a script may use depends on its Plutus version and on the protocol
// version. The ledger checks this when it reads the script, so something that
// is not available fails the script even where it would never have run.

/// The first protocol version at which scripts of `version` can use `function`.
private func introduction(of function: DefaultFunction, in version: PlutusVersion) -> Int {
    /// The sets in which builtins were added to the language.
    enum Batch { case original, serialise, secp256k1, bls, conversions, bitwise, version11 }
    let batch: Batch
    switch function {
    case .serialiseData:
        batch = .serialise
    case .verifyEcdsaSecp256k1Signature, .verifySchnorrSecp256k1Signature:
        batch = .secp256k1
    case .bls12_381_G1_add, .bls12_381_G1_neg, .bls12_381_G1_scalarMul, .bls12_381_G1_equal,
        .bls12_381_G1_compress, .bls12_381_G1_uncompress, .bls12_381_G1_hashToGroup,
        .bls12_381_G2_add, .bls12_381_G2_neg, .bls12_381_G2_scalarMul, .bls12_381_G2_equal,
        .bls12_381_G2_compress, .bls12_381_G2_uncompress, .bls12_381_G2_hashToGroup,
        .bls12_381_millerLoop, .bls12_381_mulMlResult, .bls12_381_finalVerify,
        .keccak_256, .blake2b_224:
        batch = .bls
    case .integerToByteString, .byteStringToInteger:
        batch = .conversions
    case .andByteString, .orByteString, .xorByteString, .complementByteString, .readBit,
        .writeBits, .replicateByte, .shiftByteString, .rotateByteString, .countSetBits,
        .findFirstSetBit, .ripemd_160:
        batch = .bitwise
    case .expModInteger, .dropList, .lengthOfArray, .listToArray, .indexArray,
        .bls12_381_G1_multiScalarMul, .bls12_381_G2_multiScalarMul, .insertCoin, .lookupCoin,
        .unionValue, .valueContains, .valueData, .unValueData, .scaleValue:
        batch = .version11
    default:
        batch = .original
    }
    switch (version, batch) {
    case (.v1, .original): return 5
    case (.v1, _): return 11
    case (.v2, .original), (.v2, .serialise): return 7
    case (.v2, .secp256k1): return 8
    case (.v2, .conversions): return 10
    case (.v2, .bls), (.v2, .bitwise), (.v2, .version11): return 11
    case (.v3, .bitwise): return 10
    case (.v3, .version11): return 11
    case (.v3, _): return 9
    }
}

/// Checks that the ledger can read a Plutus script under a protocol version.
///
/// The ledger makes this check of every script in a transaction's witness set
/// and outputs, whether or not the script runs, and refuses the transaction
/// when one fails: the script has to be flat bytes in one CBOR byte string,
/// and use only what its Plutus version has under the protocol version.
///
/// A native script always passes: it has no such encoding.
/// - Throws: What is wrong with the script.
public func checkWellFormed(_ script: ScriptType, protocolMajorVersion: Int) throws {
    let bytes: Data
    let version: PlutusVersion
    switch script {
    case .nativeScript: return
    case .plutusV1Script(let script): (bytes, version) = (script.data, .v1)
    case .plutusV2Script(let script): (bytes, version) = (script.data, .v2)
    case .plutusV3Script(let script): (bytes, version) = (script.data, .v3)
    }
    let program = try FlatDecoder().decode(extractFlatBytes(from: bytes, version: version))
    try checkAvailability(of: program, version: version, protocolMajorVersion: protocolMajorVersion)
}

/// Checks that the ledger lets a script of `version` be `program` under the
/// protocol version, and that `program` binds every variable it names.
/// - Throws: ``MachineError/unavailable(_:)`` or
///   ``MachineError/openTermEvaluated(_:)``.
func checkAvailability(
    of program: NamedDeBruijnProgram, version: PlutusVersion, protocolMajorVersion: Int
) throws {
    func require(_ introduced: Int, _ what: String) throws {
        guard protocolMajorVersion >= introduced else {
            throw MachineError.unavailable(
                "\(what) is available to Plutus \(version) scripts from protocol version "
                + "\(introduced), and this is version \(protocolMajorVersion).")
        }
    }
    try require(version == .v1 ? 5 : version == .v2 ? 7 : 9, "Plutus \(version)")

    let (major, minor, patch) = program.version
    let hasConstructors: Bool
    switch (major, minor, patch) {
    case (1, 0, 0):
        hasConstructors = false
    case (1, 1, 0):
        hasConstructors = true
        if version != .v3 { try require(11, "Plutus Core 1.1.0") }
    default:
        throw MachineError.unavailable("Plutus Core \(major).\(minor).\(patch) does not exist.")
    }

    // Before protocol version 12 the ledger does not look for unbound variables
    // inside `constr` and `case`: those fail only when they are evaluated.
    let checksConstructors = protocolMajorVersion >= 12
    var pending: [(term: Term<NamedDeBruijn>, depth: UInt, isChecked: Bool)] = [(program.term, 0, true)]
    while let (term, depth, isChecked) = pending.popLast() {
        switch term {
        case .var(let name):
            let index = name.index.index
            guard !isChecked || (index > 0 && index <= depth) else {
                throw MachineError.openTermEvaluated(name.index)
            }
        case .delay(let body), .force(let body):
            pending.append((body.value, depth, isChecked))
        case .lambda(_, let body):
            pending.append((body.value, depth + 1, isChecked))
        case .apply(let function, let argument):
            pending.append((argument.value, depth, isChecked))
            pending.append((function.value, depth, isChecked))
        case .builtin(let function):
            try require(introduction(of: function, in: version), "The builtin \(builtinName(function))")
        case .constr(_, let fields):
            try requireConstructors()
            for field in fields { pending.append((field, depth, isChecked && checksConstructors)) }
        case .case(let argument, let branches):
            try requireConstructors()
            pending.append((argument.value, depth, isChecked && checksConstructors))
            for branch in branches { pending.append((branch, depth, isChecked && checksConstructors)) }
        case .constant, .error:
            break
        }
    }

    func requireConstructors() throws {
        guard hasConstructors else {
            throw MachineError.unavailable("constr and case need a Plutus Core 1.1.0 program.")
        }
    }
}
