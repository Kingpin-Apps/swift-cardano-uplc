/// Continuation frames in the CEK machine evaluation context.
/// The context forms a stack of "what to do next" after the current computation finishes.
public enum Context: Sendable {
    /// Waiting for an argument value; have the function value already.
    case frameAwaitArg(Value, Nested<Context>)
    /// Evaluating the function; have the unevaluated argument term.
    case frameAwaitFunTerm(Environment, Term<NamedDeBruijn>, Nested<Context>)
    /// Have the argument value; waiting for the function value.
    case frameAwaitFunValue(Value, Nested<Context>)
    /// Forcing a delayed term.
    case frameForce(Nested<Context>)
    /// Building a `constr` value: env, tag, remaining field terms, already-evaluated fields.
    case frameConstr(Environment, UInt64, ArraySlice<Term<NamedDeBruijn>>, EvaluatedFields, Nested<Context>)
    /// Waiting to pattern match after evaluating the scrutinee.
    case frameCases(Environment, [Term<NamedDeBruijn>], Nested<Context>)
    /// Applying constr fields to a case branch one by one.
    /// Contains remaining field values to apply and the outer context.
    case frameCaseApplyFields(ArraySlice<Value>, Nested<Context>)
    /// The empty context — evaluation is complete.
    case noFrame
}

/// The fields of a constructor evaluated so far. Adding one shares the others,
/// so building a constructor takes time in proportion to its fields.
public struct EvaluatedFields: Sendable {
    private var bindings = Environment()
    public private(set) var count = 0

    init() {}

    func adding(_ value: Value) -> EvaluatedFields {
        var fields = self
        fields.bindings = bindings.extend(with: value)
        fields.count += 1
        return fields
    }

    /// The fields, first to last.
    public var values: [Value] { bindings.values }
}

extension Context: NestedNode {
    public static var leaf: Context { .noFrame }

    public func hasChildren() -> Bool {
        if case .noFrame = self { return false }
        return true
    }

    public func appendChildren(to pending: inout [AnyObject]) {
        switch self {
        case .frameAwaitArg(_, let outer), .frameAwaitFunTerm(_, _, let outer),
            .frameAwaitFunValue(_, let outer), .frameForce(let outer),
            .frameConstr(_, _, _, _, let outer), .frameCases(_, _, let outer),
            .frameCaseApplyFields(_, let outer):
            pending.append(outer.object)
        case .noFrame:
            break
        }
    }
}
