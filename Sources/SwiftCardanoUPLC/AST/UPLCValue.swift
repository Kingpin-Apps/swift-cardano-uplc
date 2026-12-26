@preconcurrency import BigInt
import Foundation

/// Raised for entries that do not make a ``UPLCValue``.
public enum UPLCValueError: Error, Sendable, Equatable {
    /// A currency or token name is longer than ``UPLCValue/maximumKeyLength``.
    case keyTooLong
    /// Currencies, or the tokens of one, are repeated or out of order.
    case keysOutOfOrder
    /// A currency holds no tokens.
    case emptyCurrency
    /// A quantity is zero.
    case zeroQuantity
    /// A quantity does not fit in 128 bits with its sign.
    case quantityOutOfRange
}

/// Quantities of tokens by currency: the `value` type of Plutus Core, as in
/// CIP-153.
///
/// It is always in its one normal form. Currencies, and the tokens of each, are
/// in ascending order with none repeated and none empty; no quantity is zero;
/// names are at most 32 bytes, and quantities fit in 128 bits with their sign.
///
/// Values made from one another share their parts. A script pays for
/// `insertCoin` and `lookupCoin` by the depth of the maps alone, so neither may
/// take time in proportion to how many tokens there are.
public struct UPLCValue: Sendable {
    /// The longest name of a currency or token, in bytes.
    public static let maximumKeyLength = 32

    typealias Tokens = KeyMap<Quantity>
    private var currencies: KeyMap<Tokens>

    private init(_ currencies: KeyMap<Tokens>) { self.currencies = currencies }

    /// The value with nothing in it.
    public init() { currencies = KeyMap() }

    /// The value with these entries, which must already be in normal form.
    /// - Throws: ``UPLCValueError`` when they are not. Nothing is put right:
    ///   Plutus refuses such entries in a script, in text and in data alike.
    public init(
        _ entries: [(currency: Data, tokens: [(token: Data, quantity: BigInt)])]
    ) throws {
        currencies = try KeyMap(ascending: entries.map { currency, tokens in
            guard !tokens.isEmpty else { throw UPLCValueError.emptyCurrency }
            return (currency, try KeyMap(ascending: tokens.map { token, quantity in
                guard !quantity.isZero else { throw UPLCValueError.zeroQuantity }
                return (token, try Quantity(checking: quantity))
            }))
        })
    }

    /// The entries, in order.
    public var entries: [(currency: Data, tokens: [(token: Data, quantity: BigInt)])] {
        currencies.elements.map { currency, tokens in
            (currency.data, tokens.elements.map { ($0.data, $1.amount) })
        }
    }

    // MARK: — Sizes

    /// How many quantities there are.
    public var count: Int { currencies.entryCount }

    public var isEmpty: Bool { count == 0 }

    /// The depth of the map of currencies and of the largest map of tokens,
    /// taking each to be a balanced tree.
    var depth: Int {
        func depth(_ count: Int) -> Int { Int.bitWidth - count.leadingZeroBitCount }
        return depth(currencies.count) + depth(currencies.largestEntryCount)
    }

    private var hasNegative: Bool { currencies.negativeCount > 0 }

    // MARK: — Operations

    /// The quantity of a token, zero if there is none.
    public func quantity(of token: Data, in currency: Data) -> BigInt {
        guard let currency = Key(currency), let token = Key(token) else { return 0 }
        return currencies[currency]?[token]?.amount ?? 0
    }

    /// This value with the quantity of one token replaced. A quantity of zero
    /// takes the token out, and then a name that is too long is simply absent.
    func setting(_ token: Data, in currency: Data, to quantity: BigInt) throws -> UPLCValue {
        guard !quantity.isZero else {
            guard let currency = Key(currency), let token = Key(token),
                let tokens = currencies[currency], tokens[token] != nil else { return self }
            let rest = tokens.removing(token)
            return UPLCValue(
                rest.count == 0 ? currencies.removing(currency) : currencies.setting(currency, to: rest))
        }
        guard let currency = Key(currency), let token = Key(token) else {
            throw UPLCValueError.keyTooLong
        }
        let tokens = (currencies[currency] ?? KeyMap()).setting(token, to: try Quantity(checking: quantity))
        return UPLCValue(currencies.setting(currency, to: tokens))
    }

    /// The sum of two values.
    func adding(_ other: UPLCValue) throws -> UPLCValue {
        if isEmpty { return other }
        if other.isEmpty { return self }
        return UPLCValue(try currencies.merging(other.currencies) { mine, theirs in
            let tokens = try mine.merging(theirs) { mine, theirs in
                let sum = mine.amount + theirs.amount
                return sum.isZero ? nil : try Quantity(checking: sum)
            }
            return tokens.count == 0 ? nil : tokens
        })
    }

    /// This value with every quantity multiplied by `factor`.
    func scaled(by factor: BigInt) throws -> UPLCValue {
        guard !factor.isZero else { return UPLCValue() }
        return UPLCValue(try currencies.mapping { tokens in
            try tokens.mapping { try Quantity(checking: $0.amount * factor) }
        })
    }

    /// Whether this value has at least as much of every token as `other`, or
    /// `nil` when either has a negative quantity: that is not defined.
    func contains(_ other: UPLCValue) -> Bool? {
        guard !hasNegative, !other.hasNegative else { return nil }
        // Every quantity is positive, so `other` can have none that is absent
        // here. The price does not depend on the sizes in this case, so
        // neither may the time.
        guard other.count <= count, other.currencies.count <= currencies.count else { return false }
        return other.currencies.allSatisfy { currency, required in
            guard let tokens = currencies[currency], required.count <= tokens.count else { return false }
            return required.allSatisfy { token, quantity in
                guard let held = tokens[token] else { return false }
                return held.amount >= quantity.amount
            }
        }
    }
}

extension UPLCValue: Equatable {
    public static func == (lhs: UPLCValue, rhs: UPLCValue) -> Bool {
        guard lhs.count == rhs.count, lhs.currencies.count == rhs.currencies.count else { return false }
        return zip(lhs.currencies.elements, rhs.currencies.elements).allSatisfy { mine, theirs in
            mine.key == theirs.key && mine.content.count == theirs.content.count
                && zip(mine.content.elements, theirs.content.elements).allSatisfy {
                    $0.key == $1.key && $0.content.amount == $1.content.amount
                }
        }
    }
}

// MARK: — As a list

extension UPLCValue {
    /// The type of the list that a value is written as.
    static let listType = UPLCType.list(.pair(.byteString, tokensType))
    private static let tokensType = UPLCType.list(.pair(.byteString, .integer))

    /// The value as the list of pairs that stands for it in text and in flat.
    var list: UPLCConstant {
        .list(.pair(.byteString, Self.tokensType), entries.map { currency, tokens in
            .pair(.byteString, Self.tokensType, .byteString(currency), .list(
                .pair(.byteString, .integer),
                tokens.map { .pair(.byteString, .integer, .byteString($0), .integer($1)) }))
        })
    }

    /// The value that a constant of ``listType`` stands for.
    init(list: UPLCConstant) throws {
        guard case .list(_, let currencies) = list else { preconditionFailure("not a list") }
        try self.init(currencies.map { entry in
            guard case .pair(_, _, .byteString(let currency), .list(_, let tokens)) = entry else {
                preconditionFailure("not a currency and its tokens")
            }
            return (currency, tokens.map { entry in
                guard case .pair(_, _, .byteString(let token), .integer(let quantity)) = entry else {
                    preconditionFailure("not a token and its quantity")
                }
                return (token, quantity)
            })
        })
    }
}

// MARK: — Keys and quantities

/// The name of a currency or token: up to 32 bytes, held so that comparing two
/// takes a few machine instructions.
struct Key: Sendable, Equatable {
    /// The bytes, the first highest, with zeros after the last.
    private var words: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    private var count: UInt8

    /// `nil` when there are too many bytes.
    init?(_ bytes: Data) {
        guard bytes.count <= UPLCValue.maximumKeyLength else { return nil }
        count = UInt8(bytes.count)
        withUnsafeMutableBytes(of: &words) { _ = bytes.copyBytes(to: $0) }
        words = (words.0.bigEndian, words.1.bigEndian, words.2.bigEndian, words.3.bigEndian)
    }

    var data: Data {
        let words = (words.0.bigEndian, words.1.bigEndian, words.2.bigEndian, words.3.bigEndian)
        return withUnsafeBytes(of: words) { Data($0.prefix(Int(count))) }
    }

    static func == (lhs: Key, rhs: Key) -> Bool { lhs.words == rhs.words && lhs.count == rhs.count }

    /// The order of the bytes: a name comes after every one it starts with.
    static func < (lhs: Key, rhs: Key) -> Bool {
        lhs.words == rhs.words ? lhs.count < rhs.count : lhs.words < rhs.words
    }
}

/// What a ``KeyMap`` holds under a key.
protocol KeyMapContent: Sendable {
    /// How many quantities there are in it.
    var entryCount: Int { get }
    /// How many of them are negative.
    var negativeCount: Int { get }
}

/// A quantity that fits in 128 bits with its sign.
struct Quantity: KeyMapContent, @unchecked Sendable {
    let amount: BigInt

    init(checking amount: BigInt) throws {
        guard BuiltinLimits.fits(amount, bits: 128) else { throw UPLCValueError.quantityOutOfRange }
        self.amount = amount
    }

    var entryCount: Int { 1 }
    var negativeCount: Int { amount < 0 ? 1 : 0 }
}

// MARK: — The map

/// A sorted map that never changes. One made from another shares all of its
/// nodes but the few on the way to the change.
///
/// It is an AVL tree: the two sides of a node differ in height by at most one,
/// so even the largest is only some tens of nodes deep and can be walked and
/// freed by recursion.
struct KeyMap<Content: KeyMapContent>: KeyMapContent {
    private final class Node: Sendable {
        let key: Key
        let content: Content
        let left: Node?
        let right: Node?
        let height: Int
        let count: Int
        let entryCount: Int
        let largestEntryCount: Int
        let negativeCount: Int

        init(_ key: Key, _ content: Content, _ left: Node?, _ right: Node?) {
            self.key = key
            self.content = content
            self.left = left
            self.right = right
            height = max(left?.height ?? 0, right?.height ?? 0) + 1
            count = (left?.count ?? 0) + (right?.count ?? 0) + 1
            let entries = content.entryCount
            entryCount = (left?.entryCount ?? 0) + (right?.entryCount ?? 0) + entries
            largestEntryCount = max(left?.largestEntryCount ?? 0, right?.largestEntryCount ?? 0, entries)
            negativeCount = (left?.negativeCount ?? 0) + (right?.negativeCount ?? 0) + content.negativeCount
        }

        /// A node with these sides, whose heights may differ by two.
        static func balanced(_ key: Key, _ content: Content, _ left: Node?, _ right: Node?) -> Node {
            func height(_ node: Node?) -> Int { node?.height ?? 0 }
            if let left, left.height > height(right) + 1 {
                if height(left.left) >= height(left.right) {
                    return Node(left.key, left.content, left.left, Node(key, content, left.right, right))
                }
                let middle = left.right!
                return Node(
                    middle.key, middle.content,
                    Node(left.key, left.content, left.left, middle.left),
                    Node(key, content, middle.right, right))
            }
            if let right, right.height > height(left) + 1 {
                if height(right.right) >= height(right.left) {
                    return Node(right.key, right.content, Node(key, content, left, right.left), right.right)
                }
                let middle = right.left!
                return Node(
                    middle.key, middle.content,
                    Node(key, content, left, middle.left),
                    Node(right.key, right.content, middle.right, right.right))
            }
            return Node(key, content, left, right)
        }

        static func setting(_ key: Key, to content: Content, in node: Node?) -> Node {
            guard let node else { return Node(key, content, nil, nil) }
            if key < node.key {
                return balanced(node.key, node.content, setting(key, to: content, in: node.left), node.right)
            }
            if node.key < key {
                return balanced(node.key, node.content, node.left, setting(key, to: content, in: node.right))
            }
            return Node(key, content, node.left, node.right)
        }

        static func removing(_ key: Key, from node: Node?) -> Node? {
            guard let node else { return nil }
            if key < node.key {
                return balanced(node.key, node.content, removing(key, from: node.left), node.right)
            }
            if node.key < key {
                return balanced(node.key, node.content, node.left, removing(key, from: node.right))
            }
            guard let left = node.left else { return node.right }
            guard var next = node.right else { return left }
            while let earlier = next.left { next = earlier }
            return balanced(next.key, next.content, left, removing(next.key, from: node.right))
        }
    }

    private var root: Node?

    init() {}

    /// The map of `elements`, which must be in ascending order.
    private init(sorted elements: [(key: Key, content: Content)]) {
        func build(_ range: Range<Int>) -> Node? {
            guard !range.isEmpty else { return nil }
            let middle = range.lowerBound + range.count / 2
            return Node(
                elements[middle].key, elements[middle].content,
                build(range.lowerBound..<middle), build(middle + 1..<range.upperBound))
        }
        root = build(0..<elements.count)
    }

    /// The map of `elements`, checking that their keys are short enough and
    /// strictly ascending.
    init(ascending elements: [(Data, Content)]) throws {
        var checked: [(key: Key, content: Content)] = []
        checked.reserveCapacity(elements.count)
        for (bytes, content) in elements {
            guard let key = Key(bytes) else { throw UPLCValueError.keyTooLong }
            if let last = checked.last, !(last.key < key) { throw UPLCValueError.keysOutOfOrder }
            checked.append((key, content))
        }
        self.init(sorted: checked)
    }

    var count: Int { root?.count ?? 0 }
    var entryCount: Int { root?.entryCount ?? 0 }
    var largestEntryCount: Int { root?.largestEntryCount ?? 0 }
    var negativeCount: Int { root?.negativeCount ?? 0 }

    subscript(key: Key) -> Content? {
        var node = root
        while let current = node {
            if key == current.key { return current.content }
            node = key < current.key ? current.left : current.right
        }
        return nil
    }

    func setting(_ key: Key, to content: Content) -> KeyMap {
        var map = self
        map.root = Node.setting(key, to: content, in: root)
        return map
    }

    func removing(_ key: Key) -> KeyMap {
        var map = self
        map.root = Node.removing(key, from: root)
        return map
    }

    /// Whether every element passes, in order and stopping at the first that
    /// does not.
    func allSatisfy(_ test: (Key, Content) -> Bool) -> Bool {
        func check(_ node: Node?) -> Bool {
            guard let node else { return true }
            return check(node.left) && test(node.key, node.content) && check(node.right)
        }
        return check(root)
    }

    /// The elements, in order.
    var elements: [(key: Key, content: Content)] {
        var elements: [(key: Key, content: Content)] = []
        elements.reserveCapacity(count)
        _ = allSatisfy { elements.append(($0, $1)); return true }
        return elements
    }

    /// The same keys with other contents.
    func mapping(_ transform: (Content) throws -> Content) rethrows -> KeyMap {
        func map(_ node: Node?) throws -> Node? {
            guard let node else { return nil }
            let left = try map(node.left)
            let content = try transform(node.content)
            return Node(node.key, content, left, try map(node.right))
        }
        var result = self
        result.root = try map(root)
        return result
    }

    /// The elements of both. `combine` makes one content of the two under a key
    /// that both have, or `nil` to leave the key out.
    func merging(
        _ other: KeyMap, _ combine: (Content, Content) throws -> Content?
    ) rethrows -> KeyMap {
        let mine = elements, theirs = other.elements
        var merged: [(key: Key, content: Content)] = []
        merged.reserveCapacity(mine.count + theirs.count)
        var i = 0, j = 0
        while i < mine.count, j < theirs.count {
            if mine[i].key < theirs[j].key {
                merged.append(mine[i])
                i += 1
            } else if theirs[j].key < mine[i].key {
                merged.append(theirs[j])
                j += 1
            } else {
                if let content = try combine(mine[i].content, theirs[j].content) {
                    merged.append((mine[i].key, content))
                }
                i += 1
                j += 1
            }
        }
        merged.append(contentsOf: mine[i...])
        merged.append(contentsOf: theirs[j...])
        return KeyMap(sorted: merged)
    }
}
