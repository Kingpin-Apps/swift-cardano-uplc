import Foundation

// Terms, values and continuations nest without a limit: a script of a few
// kilobytes holds one tens of thousands of levels deep, and a running one makes
// more. Swift frees a value by freeing what it holds, one call per level, so
// freeing such a value as a plain `indirect enum` overflows a thread's stack.
//
// Each level therefore holds the next through a `Nested` or a `NestedArray`,
// whose storage counts how deep freeing has gone on its thread. Past a few
// levels it no longer frees its children itself, but puts them in the
// thread's `Teardown`, which lets go of them one after another. A part that
// something else still holds just loses one reference, so freeing costs no more
// than building did, however much the parts are shared.

/// A type that holds more of itself through ``Nested`` and ``NestedArray``.
public protocol NestedNode {
    /// A node without children.
    static var leaf: Self { get }

    /// Whether ``appendChildren(to:)`` adds anything.
    func hasChildren() -> Bool

    /// Adds the storage of each child through which nodes can nest without a
    /// limit.
    ///
    /// A generic type should ask for a compiled copy of this and of
    /// ``hasChildren()`` for each type it is used with, as ``Term`` does: storage
    /// is freed on every machine step, and generic code looks its types up at
    /// run time each time.
    func appendChildren(to pending: inout [AnyObject])
}

/// Frees nested storage on one thread without letting the call stack grow with
/// the nesting.
final class Teardown {
    /// How many levels free their children by themselves, which is faster. A
    /// level can take 8 KB of stack in a debug build, and a thread may have only
    /// 512 KB in all.
    private static let maximumLevel = 8

    private var level = 0
    private var pending: [AnyObject] = []
    private var isRunning = false

    /// Frees the children of a node, called from its `deinit`.
    /// - Parameters:
    ///   - drop: Lets go of the children. It must call a method that is not
    ///     inlined, so that nothing holds them any more when it returns, and
    ///     take them out with `exchange`: an assignment frees the old value while
    ///     the property is still being accessed, and each access checks itself
    ///     against all that are open further out.
    ///   - children: Adds the children's storage.
    @inline(__always)
    static func free(dropping drop: () -> Void, adding children: (inout [AnyObject]) -> Void) {
        let teardown = current
        if teardown.level < maximumLevel {
            teardown.level += 1
            drop()
            teardown.level -= 1
        } else {
            children(&teardown.pending)
            // Dropping one child can free another part of the node, which comes
            // back here. It must not start the loop: that would let go of the
            // children while the node still holds some, and those would then be
            // freed from inside it.
            guard !teardown.isRunning else { return drop() }
            teardown.isRunning = true
            drop()
            teardown.run()
            teardown.isRunning = false
        }
    }

    /// Lets go of everything added, and of what that adds.
    private func run() {
        while !pending.isEmpty { _ = pending.removeLast() }
        // Do not keep the room that one huge value needed.
        if pending.capacity > 4_096 { pending = [] }
    }

    // MARK: One for each thread

    #if os(WASI)
    // WebAssembly runs on a single thread, and has no thread-specific storage.
    nonisolated(unsafe) private static let current = Teardown()
    #else
    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        #if canImport(Darwin)
        let status = pthread_key_create(&key) { Unmanaged<Teardown>.fromOpaque($0).release() }
        #else
        let status = pthread_key_create(&key) { $0.map { Unmanaged<Teardown>.fromOpaque($0).release() } }
        #endif
        precondition(status == 0, "no thread-specific storage left")
        return key
    }()

    private static var current: Teardown {
        let key = key
        if let existing = pthread_getspecific(key) {
            return Unmanaged<Teardown>.fromOpaque(existing).takeUnretainedValue()
        }
        let new = Teardown()
        pthread_setspecific(key, Unmanaged.passRetained(new).toOpaque())
        return new
    }
    #endif
}

/// One child of a tree node, freed in a loop however deep it nests.
public struct Nested<Element: NestedNode> {
    private final class Storage: @unchecked Sendable {
        var element: Element

        init(_ element: Element) { self.element = element }

        deinit {
            guard element.hasChildren() else { return }
            Teardown.free(dropping: { drop() }, adding: { element.appendChildren(to: &$0) })
        }

        @inline(never)
        private func drop() { _ = exchange(&element, with: .leaf) }
    }

    private var storage: Storage

    public init(_ value: Element) { storage = Storage(value) }

    /// The child.
    public var value: Element { storage.element }

    /// What holds the child, for ``NestedNode/appendChildren(to:)``.
    public var object: AnyObject { storage }

    /// Whether both are the same stored child, and so equal.
    func isIdentical(to other: Nested) -> Bool { storage === other.storage }
}

extension Nested: Sendable where Element: Sendable {}

extension Nested: CustomStringConvertible {
    public var description: String { "\(value)" }
}

/// The children of a tree node, freed in a loop however deep they nest.
///
/// It reads and writes like an array, and copies on write.
public struct NestedArray<Element: NestedNode> {
    private final class Storage: @unchecked Sendable {
        var elements: [Element]

        init(_ elements: [Element]) { self.elements = elements }

        deinit {
            guard elements.contains(where: { $0.hasChildren() }) else { return }
            Teardown.free(dropping: { drop() }) {
                for element in elements { element.appendChildren(to: &$0) }
            }
        }

        @inline(never)
        private func drop() { _ = exchange(&elements, with: []) }
    }

    private var storage: Storage

    public init() { storage = Storage([]) }

    public init<S: Sequence>(_ elements: S) where S.Element == Element {
        storage = Storage(Array(elements))
    }

    /// The elements as an array.
    public var array: [Element] { storage.elements }

    /// What holds the elements, for ``NestedNode/appendChildren(to:)``.
    public var object: AnyObject { storage }

    /// Whether both are the same stored elements, and so equal.
    func isIdentical(to other: NestedArray) -> Bool { storage === other.storage }
}

extension NestedArray: RandomAccessCollection, MutableCollection, RangeReplaceableCollection {
    public var startIndex: Int { 0 }
    public var endIndex: Int { storage.elements.count }

    public subscript(position: Int) -> Element {
        get { storage.elements[position] }
        set {
            makeUnique()
            storage.elements[position] = newValue
        }
    }

    public mutating func replaceSubrange<C: Collection>(_ subrange: Range<Int>, with newElements: C)
    where C.Element == Element {
        makeUnique()
        storage.elements.replaceSubrange(subrange, with: newElements)
    }

    private mutating func makeUnique() {
        if !isKnownUniquelyReferenced(&storage) { storage = Storage(storage.elements) }
    }
}

extension NestedArray: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: Element...) { self.init(elements) }
}

extension NestedArray: Sendable where Element: Sendable {}

extension NestedArray: CustomStringConvertible {
    public var description: String { array.description }
}
