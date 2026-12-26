import Foundation
import SwiftCardanoCore

/// The items of a list constant.
///
/// A script pays the same for `mkCons`, `tailList` and `unListData` whatever
/// the length of the list, so none of them may copy it. Adding an item in
/// front, dropping the first and reading the first all take the same time at
/// any length, and lists made from one another share their items.
///
/// Going through the items in order is fast. Reading item *n* takes time in
/// proportion to *n*; use ``array`` to read them in another order.
public struct ConstantList: Sendable {
    /// An item added in front of others.
    private final class Cell: @unchecked Sendable {
        let head: UPLCConstant
        var next: Cell?

        init(head: UPLCConstant, next: Cell?) {
            self.head = head
            self.next = next
        }

        /// A list can be far longer than a thread's stack is deep.
        deinit {
            guard next != nil else { return }
            Teardown.free(dropping: { drop() }) { if let next { $0.append(next) } }
        }

        @inline(never)
        private func drop() { _ = next.take() }
    }

    /// Items that were already in an array, in the form they were found in.
    private enum Base: @unchecked Sendable {
        case constants([UPLCConstant])
        case data([PlutusData])
        case pairs([(key: PlutusData, value: PlutusData)])

        var count: Int {
            switch self {
            case .constants(let items): return items.count
            case .data(let items): return items.count
            case .pairs(let items): return items.count
            }
        }

        subscript(index: Int) -> UPLCConstant {
            switch self {
            case .constants(let items): return items[index]
            case .data(let items): return .data(items[index])
            case .pairs(let items):
                return .pair(.data, .data, .data(items[index].key), .data(items[index].value))
            }
        }
    }

    /// The items added in front, then those of `base` from `offset` on.
    private var cells: Cell?
    private let base: Base
    private var offset = 0
    public private(set) var count: Int

    private init(base: Base) {
        self.base = base
        count = base.count
    }

    public init() { self.init(base: .constants([])) }

    public init<S: Sequence>(_ items: S) where S.Element == UPLCConstant {
        self.init(base: .constants(Array(items)))
    }

    init(data: [PlutusData]) { self.init(base: .data(data)) }

    init(pairs: [(key: PlutusData, value: PlutusData)]) { self.init(base: .pairs(pairs)) }

    /// This list with `item` in front.
    func adding(_ item: UPLCConstant) -> ConstantList {
        var list = self
        list.cells = Cell(head: item, next: cells)
        list.count += 1
        return list
    }

    /// This list without its first item, which it must have.
    func removingFirst() -> ConstantList {
        precondition(count > 0, "the list is empty")
        var list = self
        if let cells { list.cells = cells.next } else { list.offset += 1 }
        list.count -= 1
        return list
    }

    /// This list without its first `number` items, or as many as there are. The
    /// time it takes depends on the number dropped, not on what is left.
    func removingFirst(_ number: Int) -> ConstantList {
        var list = self
        var left = Swift.min(number, count)
        list.count -= left
        while left > 0, let cell = list.cells {
            list.cells = cell.next
            left -= 1
        }
        list.offset += left
        return list
    }

    /// The items as an array.
    public var array: [UPLCConstant] {
        if cells == nil, offset == 0, case .constants(let items) = base { return items }
        return Array(self)
    }

    /// The items as data, or `nil` if one is something else.
    var data: [PlutusData]? {
        if cells == nil, offset == 0, case .data(let items) = base { return items }
        var result: [PlutusData] = []
        result.reserveCapacity(count)
        for item in self {
            guard case .data(let data) = item else { return nil }
            result.append(data)
        }
        return result
    }

    /// The items as pairs of data, or `nil` if one is something else.
    var pairs: [(key: PlutusData, value: PlutusData)]? {
        if cells == nil, offset == 0, case .pairs(let items) = base { return items }
        var result: [(key: PlutusData, value: PlutusData)] = []
        result.reserveCapacity(count)
        for item in self {
            guard case .pair(_, _, .data(let key), .data(let value)) = item else { return nil }
            result.append((key, value))
        }
        return result
    }
}

extension ConstantList: Collection {
    public struct Iterator: IteratorProtocol {
        fileprivate var list: ConstantList

        public mutating func next() -> UPLCConstant? {
            guard let first = list.first else { return nil }
            list = list.removingFirst()
            return first
        }
    }

    public func makeIterator() -> Iterator { Iterator(list: self) }

    public var startIndex: Int { 0 }
    public var endIndex: Int { count }
    public func index(after index: Int) -> Int { index + 1 }

    public var first: UPLCConstant? {
        guard count > 0 else { return nil }
        return cells?.head ?? base[offset]
    }

    public subscript(position: Int) -> UPLCConstant {
        precondition(position >= 0 && position < count, "index out of range")
        var skipped = 0
        var cell = cells
        while let current = cell {
            if skipped == position { return current.head }
            skipped += 1
            cell = current.next
        }
        return base[offset + position - skipped]
    }
}

extension ConstantList: Equatable {
    public static func == (lhs: ConstantList, rhs: ConstantList) -> Bool {
        lhs.count == rhs.count && lhs.elementsEqual(rhs)
    }
}

extension ConstantList: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: UPLCConstant...) { self.init(elements) }
}

extension ConstantList: CustomStringConvertible {
    public var description: String { array.description }
}
