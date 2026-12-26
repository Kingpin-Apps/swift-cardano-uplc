/// Variable bindings during CEK evaluation.
/// De Bruijn lookup: index 1 refers to the most recently pushed value.
///
/// Extending an environment adds one binding in front of the ones it already
/// has and shares those, so a chain of closures holds each binding once.
public struct Environment: Sendable {
    private final class Binding: @unchecked Sendable {
        var value: Value?
        var outer: Binding?

        init(_ value: Value, outer: Binding?) {
            self.value = value
            self.outer = outer
        }

        deinit {
            guard outer != nil || value?.hasChildren() == true else { return }
            Teardown.free(dropping: { drop() }) {
                if let outer { $0.append(outer) }
                value?.appendChildren(to: &$0)
            }
        }

        @inline(never)
        private func drop() {
            _ = outer.take()
            _ = value.take()
        }
    }

    private var innermost: Binding?

    public init() {}

    /// Whether nothing is bound.
    var isEmpty: Bool { innermost == nil }

    /// Return a new environment with `value` pushed onto the end.
    public func extend(with value: Value) -> Environment {
        var extended = Environment()
        extended.innermost = Binding(value, outer: innermost)
        return extended
    }

    /// The values bound, oldest first: the last is De Bruijn index 1.
    public var values: [Value] {
        var values: [Value] = []
        var binding = innermost
        while let current = binding {
            if let value = current.value { values.append(value) }
            binding = current.outer
        }
        values.reverse()
        return values
    }

    /// Look up the value at De Bruijn index `index` (1-based from the end).
    public func lookup(_ index: DeBruijn) throws -> Value {
        guard let value = value(at: index.index) else { throw MachineError.openTermEvaluated(index) }
        return value
    }

    /// The value at `index`, or `nil` when nothing is bound there.
    func value(at index: UInt) -> Value? {
        guard index > 0 else { return nil }
        var binding = innermost
        var remaining = index
        while remaining > 1, let current = binding {
            binding = current.outer
            remaining -= 1
        }
        return binding?.value
    }

    /// What holds the bindings, for ``NestedNode/appendChildren(to:)``.
    var object: AnyObject? { innermost }
}
