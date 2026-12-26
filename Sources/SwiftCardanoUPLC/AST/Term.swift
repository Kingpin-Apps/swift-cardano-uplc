/// UPLC term — the core language grammar.
/// Flat term tags (4-bit): var=0, delay=1, lambda=2, apply=3,
/// constant=4, force=5, error=6, builtin=7, constr=8, case=9
///
/// A term holds its children as ``Nested`` and ``NestedArray``, which free any
/// depth of them without recursion: match a child and read its
/// ``Nested/value``. Terms are built from plain terms, as in
/// `.apply(function: f, argument: x)`.
public enum Term<T: Sendable & Hashable>: Sendable {
    /// Variable reference.
    case `var`(T)
    /// Delays evaluation of its body (used with `force`).
    case delay(Nested<Term<T>>)
    /// Lambda abstraction — binds one variable.
    case lambda(parameterName: T, body: Nested<Term<T>>)
    /// Function application.
    case apply(function: Nested<Term<T>>, argument: Nested<Term<T>>)
    /// A literal constant value.
    case constant(UPLCConstant)
    /// Forces evaluation of a delayed term.
    case force(Nested<Term<T>>)
    /// An explicit error / failure term.
    case error
    /// A reference to a built-in function.
    case builtin(DefaultFunction)
    /// A data constructor (Conway+). Tag is the constructor index.
    case constr(tag: UInt64, fields: NestedArray<Term<T>>)
    /// Pattern match on a constructor (Conway+).
    case `case`(argument: Nested<Term<T>>, branches: NestedArray<Term<T>>)
}

// MARK: — Building from plain terms

extension Term {
    public static func delay(_ body: Term<T>) -> Term<T> {
        .delay(Nested(body))
    }

    public static func lambda(parameterName: T, body: Term<T>) -> Term<T> {
        .lambda(parameterName: parameterName, body: Nested(body))
    }

    public static func apply(function: Term<T>, argument: Term<T>) -> Term<T> {
        .apply(function: Nested(function), argument: Nested(argument))
    }

    public static func force(_ body: Term<T>) -> Term<T> {
        .force(Nested(body))
    }

    public static func constr(tag: UInt64, fields: [Term<T>]) -> Term<T> {
        .constr(tag: tag, fields: NestedArray(fields))
    }

    public static func `case`(argument: Term<T>, branches: [Term<T>]) -> Term<T> {
        .case(argument: Nested(argument), branches: NestedArray(branches))
    }
}

extension Term: NestedNode {
    public static var leaf: Term<T> { .error }

    // Both have one compiled copy for each kind of program there is.

    @_specialize(where T == NamedDeBruijn)
    @_specialize(where T == DeBruijn)
    @_specialize(where T == Name)
    public func appendChildren(to pending: inout [AnyObject]) {
        switch self {
        case .delay(let body), .force(let body), .lambda(_, let body):
            pending.append(body.object)
        case .apply(let function, let argument):
            pending.append(function.object)
            pending.append(argument.object)
        case .constr(_, let fields):
            pending.append(fields.object)
        case .case(let argument, let branches):
            pending.append(argument.object)
            pending.append(branches.object)
        case .var, .constant, .error, .builtin:
            break
        }
    }

    @_specialize(where T == NamedDeBruijn)
    @_specialize(where T == DeBruijn)
    @_specialize(where T == Name)
    public func hasChildren() -> Bool {
        switch self {
        case .var, .constant, .error, .builtin: return false
        case .delay, .force, .lambda, .apply, .constr, .case: return true
        }
    }
}

extension Term: Equatable where T: Equatable {
    /// Compares with an explicit work stack, so that deep terms cannot overflow
    /// the call stack.
    public static func == (lhs: Term<T>, rhs: Term<T>) -> Bool {
        var pending = [(lhs, rhs)]
        func push(_ a: Nested<Term<T>>, _ b: Nested<Term<T>>) {
            if !a.isIdentical(to: b) { pending.append((a.value, b.value)) }
        }
        func push(_ a: NestedArray<Term<T>>, _ b: NestedArray<Term<T>>) -> Bool {
            guard a.count == b.count else { return false }
            if !a.isIdentical(to: b) { pending.append(contentsOf: zip(a, b)) }
            return true
        }
        while let pair = pending.popLast() {
            switch pair {
            case (.var(let a), .var(let b)):
                guard a == b else { return false }
            case (.delay(let a), .delay(let b)), (.force(let a), .force(let b)):
                push(a, b)
            case (.lambda(let n1, let b1), .lambda(let n2, let b2)):
                guard n1 == n2 else { return false }
                push(b1, b2)
            case (.apply(let f1, let a1), .apply(let f2, let a2)):
                push(a1, a2)
                push(f1, f2)
            case (.constant(let a), .constant(let b)):
                guard a == b else { return false }
            case (.error, .error):
                break
            case (.builtin(let a), .builtin(let b)):
                guard a == b else { return false }
            case (.constr(let t1, let f1), .constr(let t2, let f2)):
                guard t1 == t2, push(f1, f2) else { return false }
            case (.case(let a1, let b1), .case(let a2, let b2)):
                guard push(b1, b2) else { return false }
                push(a1, a2)
            default:
                return false
            }
        }
        return true
    }
}
