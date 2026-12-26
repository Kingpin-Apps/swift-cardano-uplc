import Foundation
import SwiftBLST

/// A point of the BLS12-381 group G1.
///
/// It holds the point itself. Reading one from its bytes checks that it is in
/// the group, which takes far longer than adding two points does, so it happens
/// once, here, rather than each time a builtin is given the point.
public struct BLSG1Element: Sendable, Equatable {
    /// Behind a reference: a point is so large that holding it in place would
    /// make every constant slower to pass around.
    private final class Storage: Sendable {
        let point: G1Point

        init(_ point: G1Point) { self.point = point }
    }

    private let storage: Storage
    var point: G1Point { storage.point }

    init(_ point: G1Point) { storage = Storage(point) }

    /// Reads a point from its 48 compressed bytes.
    /// - Throws: When they are not a point of the group.
    public init(compressed: Data) throws {
        self.init(try G1Point(compressed: compressed))
    }

    public static func == (lhs: BLSG1Element, rhs: BLSG1Element) -> Bool {
        lhs.storage === rhs.storage || lhs.point == rhs.point
    }

    /// The point in its 48-byte compressed form.
    public var compressed: Data { point.compress() }
}

/// A point of the BLS12-381 group G2, held like ``BLSG1Element``.
public struct BLSG2Element: Sendable, Equatable {
    /// Behind a reference: a point is so large that holding it in place would
    /// make every constant slower to pass around.
    private final class Storage: Sendable {
        let point: G2Point

        init(_ point: G2Point) { self.point = point }
    }

    private let storage: Storage
    var point: G2Point { storage.point }

    init(_ point: G2Point) { storage = Storage(point) }

    /// Reads a point from its 96 compressed bytes.
    /// - Throws: When they are not a point of the group.
    public init(compressed: Data) throws {
        self.init(try G2Point(compressed: compressed))
    }

    public static func == (lhs: BLSG2Element, rhs: BLSG2Element) -> Bool {
        lhs.storage === rhs.storage || lhs.point == rhs.point
    }

    /// The point in its 96-byte compressed form.
    public var compressed: Data { point.compress() }
}

extension BLSG1Element: CustomStringConvertible {
    public var description: String { "0x" + compressed.map { String(format: "%02x", $0) }.joined() }
}

extension BLSG2Element: CustomStringConvertible {
    public var description: String { "0x" + compressed.map { String(format: "%02x", $0) }.joined() }
}
