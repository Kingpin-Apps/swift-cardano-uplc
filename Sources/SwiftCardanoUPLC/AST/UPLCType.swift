/// UPLC type annotations used in typed constants.
/// Flat constant type tags (4-bit each, compound types prefixed with 7):
///   Integer=0, ByteString=1, String=2, Unit=3, Bool=4
///   List=[7,5,<elem>], Pair=[7,7,6,<t1>,<t2>]
///   Data=8, G1=9, G2=10, MlResult=11, Array=[7,12,<elem>], Value=13
public indirect enum UPLCType: Hashable, Sendable {
    case bool
    case integer
    case string
    case byteString
    case unit
    case list(UPLCType)
    case pair(UPLCType, UPLCType)
    case data
    case bls12_381G1Element
    case bls12_381G2Element
    case bls12_381MlResult
    /// Read by position in one step, where a list is read from the front.
    case array(UPLCType)
    /// Quantities of tokens by currency.
    case value
}

extension UPLCType {
    /// How many lists, arrays and pairs deep a constant's type may nest.
    ///
    /// Constants nest exactly as deep as their type, and builtins make no
    /// deeper ones, so this bounds every walk over a type or a constant. It
    /// refuses nothing that current ledgers accept: those allow a type 32 parts
    /// in all, however they nest.
    static let maximumDepth = 64
}
