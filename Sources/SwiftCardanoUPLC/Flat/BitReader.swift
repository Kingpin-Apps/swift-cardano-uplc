import Foundation

/// Errors thrown during flat decoding.
public enum FlatDecodingError: Error, Sendable, Equatable {
    case unexpectedEnd
    case invalidTag(UInt64)
    case invalidConstantType(UInt64)
    case invalidBuiltinTag(UInt64)
    case integerOverflow
    case invalidUTF8
    case trailingBytes
    case missingEndMarker
    /// A constant's type nests more than `limit` lists, arrays and pairs deep.
    case constantTypeTooDeep(limit: Int)
    /// The constants of a program hold more than `limit` values. Units take up
    /// no bits, so a small program can write billions of them.
    case constantsTooLarge(limit: Int)
    /// The filler before a byte string does not end on a byte boundary.
    case misalignedFiller
    /// A constant of a type that has no flat encoding, such as a BLS12-381
    /// point. Scripts make those from byte strings instead.
    case unsupportedConstant(String)
}

/// Reads individual bits from a flat-encoded byte buffer.
/// Bits are packed MSB-first within each byte.
public struct BitReader: Sendable {
    private let data: [UInt8]
    /// Index of the next byte to read from.
    private var byteIndex: Int = 0
    /// Number of bits already consumed from the current byte (0–7).
    private var bitIndex: Int = 0

    public init(data: Data) {
        self.data = Array(data)
    }

    /// Total number of bits consumed so far.
    public var bitsRead: Int { byteIndex * 8 + bitIndex }

    /// How many bits there are in all.
    var bitCount: Int { data.count * 8 }

    /// True when all data bits have been consumed (ignoring the end-marker byte).
    public var isAtEnd: Bool { byteIndex >= data.count }

    /// Read a single bit.
    public mutating func readBit() throws -> Bool {
        guard byteIndex < data.count else { throw FlatDecodingError.unexpectedEnd }
        let byte = data[byteIndex]
        let shift = 7 - bitIndex
        let bit = (byte >> shift) & 1 == 1
        bitIndex += 1
        if bitIndex == 8 {
            bitIndex = 0
            byteIndex += 1
        }
        return bit
    }

    /// Read `count` bits and return them as a UInt64 (MSB first).
    public mutating func readBits(count: Int) throws -> UInt64 {
        assert(count >= 0 && count <= 64)
        guard count <= bitCount - bitsRead else { throw FlatDecodingError.unexpectedEnd }
        var result: UInt64 = 0
        var left = count
        while left > 0 {
            // As many bits as the current byte still has, or as are left to read.
            let taken = min(left, 8 - bitIndex)
            let bits = (data[byteIndex] << UInt8(bitIndex)) >> UInt8(8 - taken)
            result = (result << UInt64(taken)) | UInt64(bits)
            left -= taken
            bitIndex += taken
            if bitIndex == 8 {
                bitIndex = 0
                byteIndex += 1
            }
        }
        return result
    }

    /// Read `count` raw bytes (each 8 bits).
    public mutating func readBytes(count: Int) throws -> [UInt8] {
        if bitIndex == 0 {
            guard count <= data.count - byteIndex else { throw FlatDecodingError.unexpectedEnd }
            defer { byteIndex += count }
            return Array(data[byteIndex..<(byteIndex + count)])
        }
        var result = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            result[i] = UInt8(try readBits(count: 8))
        }
        return result
    }

    /// Consume the flat filler that precedes byte-array data (bytestrings, strings, CBOR).
    /// Reads zero-padding bits until the first `1` bit is found (the filler terminator),
    /// leaving the reader byte-aligned.
    ///
    /// The filler is *always* present, including when the reader is already on
    /// a byte boundary — flat's `preAligned` emits a whole `0x01` byte in that
    /// case (seven zero bits and the terminating one). Returning early when
    /// already aligned desynchronises the bit stream by exactly one byte, and
    /// every term after it decodes as garbage. `consumeEndPadding` below
    /// handles the same case the same way.
    public mutating func consumeFiller() throws {
        while true {
            let bit = try readBit()
            if bit { break }
        }
        // The bytes that follow start on a byte boundary, or the filler was wrong.
        guard bitIndex == 0 else { throw FlatDecodingError.misalignedFiller }
    }

    /// Consumes the filler that ends a program, zeros up to a first `1` bit,
    /// and requires it to end the input as well.
    /// - Throws: ``FlatDecodingError/missingEndMarker`` without the `1` bit, or
    ///   ``FlatDecodingError/trailingBytes`` if anything follows it.
    public mutating func consumeEndPadding() throws {
        repeat {
            guard !isAtEnd else { throw FlatDecodingError.missingEndMarker }
        } while try !readBit()
        guard bitIndex == 0, isAtEnd else { throw FlatDecodingError.trailingBytes }
    }
}
