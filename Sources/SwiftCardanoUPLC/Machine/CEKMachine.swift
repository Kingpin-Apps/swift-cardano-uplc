/// Internal machine state.
enum MachineState: Sendable {
    /// Computing a term in a given environment with the given continuation.
    case compute(Context, Environment, Term<NamedDeBruijn>)
    /// Returning a value to the continuation.
    case returning(Context, Value)
    /// Evaluation is complete.
    case done(Value)
}

/// CEK (Control, Environment, Continuation) evaluator for UPLC.
public struct CEKMachine: Sendable {
    private var budget: ExBudget
    private let initialBudget: ExBudget
    let costModel: CostModel
    /// Trace log entries emitted so far by `trace` builtins. They stay
    /// readable after ``run(_:)`` throws, so a failing script's traces are
    /// not lost.
    public private(set) var logs: [String]
    /// The builtin most recently charged, for an observer to report.
    var lastBuiltin: (DefaultFunction, ExBudget)?
    /// Number of unbudgeted steps to batch before spending budget.
    private let slippage: Int = 200
    /// The steps of each kind not yet charged, indexed by `StepKind`.
    private var unbudgetedSteps = [Int64](repeating: 0, count: StepKind.allCases.count)

    public init(budget: ExBudget = .restricted, costModel: CostModel) {
        self.budget = budget
        self.initialBudget = budget
        self.costModel = costModel
        self.logs = []
    }

    /// The budget left, counting machine steps not yet charged in a batch.
    /// Negative in either dimension once the budget has run out.
    public var remainingBudget: ExBudget {
        let pending = unbudgetedCost
        return ExBudget(cpu: budget.cpu -| pending.cpu, mem: budget.mem -| pending.mem)
    }

    /// The budget spent so far — by a finished run, or by a failed one up to
    /// the point it failed.
    public var consumedBudget: ExBudget {
        let remaining = remainingBudget
        return ExBudget(cpu: initialBudget.cpu -| remaining.cpu, mem: initialBudget.mem -| remaining.mem)
    }

    /// Evaluate a NamedDeBruijn program and return the result.
    ///
    /// When it throws, ``logs``, ``remainingBudget`` and ``consumedBudget``
    /// still describe the run up to the failure. It throws
    /// ``MachineError/resultTooLarge(limit:)`` for a script that succeeds with
    /// a result too large to write out as a term.
    public mutating func run(_ program: NamedDeBruijnProgram) throws -> EvalResult {
        var observer = NoCEKObserver()
        return try run(program, observer: &observer)
    }

    /// Evaluate a program, reporting every machine step to `observer`.
    ///
    /// The observer sees the machine as it runs: each term computed and value
    /// returned, each builtin with its cost, each trace message, and how the
    /// run ended. Observing does not change the outcome or the budget.
    public mutating func run<Observer: CEKObserver>(
        _ program: NamedDeBruijnProgram,
        observer: inout Observer
    ) throws -> EvalResult {
        let (value, term) = try runToValue(program, observer: &observer)
        return EvalResult(term: try term ?? discharge(value), remainingBudget: budget, logs: logs)
    }

    /// Runs a program to its value. The value is written out as a term only
    /// for an observer: that can take far longer than the script did.
    private mutating func runToValue<Observer: CEKObserver>(
        _ program: NamedDeBruijnProgram,
        observer: inout Observer
    ) throws -> (Value, Term<NamedDeBruijn>?) {
        logs = []
        var step = 0
        var reportedLogs = 0
        let observing = observer.isObserving
        func report(_ event: CEKEvent, _ machine: CEKMachine) {
            observer.observe(CEKStep(index: step, event: event, consumed: machine.consumedBudget))
        }

        do {
            try spendBudget(costModel.machineStepCosts.startup)
            var state = MachineState.compute(.noFrame, Environment(), program.term)

            while true {
                switch state {
                case .compute(let ctx, let env, let term):
                    if observing { report(.compute(term), self) }
                    state = try computeStep(ctx, env, term)
                case .returning(let ctx, let value):
                    if observing { report(.returning(value), self) }
                    state = try returnStep(ctx, value)
                case .done(let value):
                    try spendUnbudgetedSteps()
                    guard observing else { return (value, nil) }
                    let term = try discharge(value)
                    report(.finished(term), self)
                    return (value, term)
                }
                if observing {
                    if let (function, cost) = lastBuiltin {
                        lastBuiltin = nil
                        report(.builtin(function, cost: cost), self)
                    }
                    while reportedLogs < logs.count {
                        report(.log(logs[reportedLogs]), self)
                        reportedLogs += 1
                    }
                }
                step += 1
            }
        } catch {
            let error = error as? MachineError ?? .typeError("\(error)")
            if observing {
                // A builtin that failed may have traced first.
                while reportedLogs < logs.count {
                    report(.log(logs[reportedLogs]), self)
                    reportedLogs += 1
                }
                report(.failed(error), self)
            }
            throw error
        }
    }

    /// Evaluate a program without throwing: the outcome, the traces and the
    /// budget spent, whether the script succeeded or failed.
    public mutating func evaluate(_ program: NamedDeBruijnProgram) -> CEKEvaluation {
        do {
            let result = try run(program)
            return CEKEvaluation(outcome: .success(result.term), logs: logs, consumedBudget: consumedBudget, remainingBudget: remainingBudget)
        } catch let error as MachineError {
            return CEKEvaluation(outcome: .failure(error), logs: logs, consumedBudget: consumedBudget, remainingBudget: remainingBudget)
        } catch {
            return CEKEvaluation(
                outcome: .failure(.typeError("\(error)")), logs: logs,
                consumedBudget: consumedBudget, remainingBudget: remainingBudget
            )
        }
    }

    /// Runs a program for its outcome alone: `nil` when it succeeds, otherwise
    /// why it failed. This is what decides whether a script passes, so the
    /// size of its result has no say in it.
    ///
    /// With `requiringUnit` a script that returns anything but unit fails too,
    /// as the ledger has it for Plutus V3.
    mutating func failure(
        running program: NamedDeBruijnProgram, requiringUnit: Bool = false
    ) -> MachineError? {
        var observer = NoCEKObserver()
        do {
            let (value, _) = try runToValue(program, observer: &observer)
            if requiringUnit {
                guard case .con(.unit) = value else { return .invalidReturnValue }
            }
            return nil
        } catch {
            return error as? MachineError ?? .typeError("\(error)")
        }
    }

    // MARK: — Compute step (term → value or new computation)

    mutating func computeStep(
        _ ctx: Context,
        _ env: Environment,
        _ term: Term<NamedDeBruijn>
    ) throws -> MachineState {
        switch term {
        case .var(let name):
            try stepAndMaybeSpend(.variable)
            let value = try env.lookup(name.index)
            return .returning(ctx, value)

        case .delay(let body):
            try stepAndMaybeSpend(.delay)
            return .returning(ctx, .delay(body.value, env))

        case .lambda(let param, let body):
            try stepAndMaybeSpend(.lambda)
            return .returning(ctx, .lambda(parameterName: param, body: body.value, env: env))

        case .apply(let f, let arg):
            try stepAndMaybeSpend(.apply)
            // Evaluate the function first, then the argument
            return .compute(.frameAwaitFunTerm(env, arg.value, Nested(ctx)), env, f.value)

        case .constant(let c):
            try stepAndMaybeSpend(.constant)
            return .returning(ctx, .con(c))

        case .force(let body):
            try stepAndMaybeSpend(.force)
            return .compute(.frameForce(Nested(ctx)), env, body.value)

        case .error:
            throw MachineError.evaluationFailure

        case .builtin(let fn):
            try stepAndMaybeSpend(.builtin)
            return .returning(ctx, .partiallyApplied(fn, [], forces: 0))

        case .constr(let tag, let fields):
            try checkConstructorsArePriced()
            try stepAndMaybeSpend(.constr)
            if fields.isEmpty {
                return .returning(ctx, .constr(tag: tag, fields: []))
            }
            let remaining = fields.array.dropFirst()
            return .compute(.frameConstr(env, tag, remaining, EvaluatedFields(), Nested(ctx)), env, fields[0])

        case .case(let arg, let branches):
            try checkConstructorsArePriced()
            try stepAndMaybeSpend(.kase)
            return .compute(.frameCases(env, branches.array, Nested(ctx)), env, arg.value)
        }
    }

    // MARK: — Return step (value → apply continuation)

    mutating func returnStep(_ ctx: Context, _ value: Value) throws -> MachineState {
        switch ctx {
        case .noFrame:
            return .done(value)

        case .frameAwaitFunTerm(let env, let argTerm, let outer):
            // `value` is the function result; now evaluate the argument,
            // storing the function value in the frame.
            return .compute(.frameAwaitFunValue(value, outer), env, argTerm)

        case .frameAwaitFunValue(let funValue, let outer):
            // `value` is the argument result; `funValue` is the function.
            return try applyEvaluate(outer.value, function: funValue, argument: value)

        case .frameAwaitArg(let funValue, let outer):
            // The argument is now evaluated; apply
            return try applyEvaluate(outer.value, function: funValue, argument: value)

        case .frameForce(let outer):
            return try forceEvaluate(outer.value, value: value)

        case .frameConstr(let env, let tag, let remaining, let evaluated, let outer):
            let fields = evaluated.adding(value)
            guard let next = remaining.first else {
                return .returning(outer.value, .constr(tag: tag, fields: NestedArray(fields.values)))
            }
            return .compute(.frameConstr(env, tag, remaining.dropFirst(), fields, outer), env, next)

        case .frameCases(let env, let branches, let outer):
            if case .con(let constant) = value {
                let (branch, fields) = try select(constant, from: branches)
                guard !fields.isEmpty else { return .compute(outer.value, env, branch) }
                return .compute(.frameCaseApplyFields(fields[...], outer), env, branch)
            }
            guard case .constr(let tag, let fields) = value else {
                throw MachineError.typeError("case: expected constr value")
            }
            // A tag is any 64-bit number, so it need not fit an `Int`.
            guard let branch = Int(exactly: tag), branch < branches.count else {
                throw MachineError.missingCaseBranch(tag)
            }
            // Plutus semantics: case (constr tag f1..fn) b0..bm => [b_tag f1 ... fn]
            // Evaluate the selected branch, then apply each field as an argument.
            if fields.isEmpty {
                return .compute(outer.value, env, branches[branch])
            }
            // Compute the branch first; frameCaseApplyFields will apply fields after
            return .compute(.frameCaseApplyFields(fields.array[...], outer), env, branches[branch])

        case .frameCaseApplyFields(var fields, let outer):
            // The branch has been evaluated to `value`; apply the next field.
            let nextField = fields.removeFirst()
            if fields.isEmpty {
                // Last field: apply and continue with the outer context
                return try applyEvaluate(outer.value, function: value, argument: nextField)
            } else {
                // More fields remain: apply this one and continue with remaining
                return try applyEvaluate(.frameCaseApplyFields(fields, outer), function: value, argument: nextField)
            }
        }
    }

    // MARK: — Apply / Force

    private mutating func applyEvaluate(_ ctx: Context, function: Value, argument: Value) throws -> MachineState {
        switch function {
        case .lambda(_, let body, let env):
            let newEnv = env.extend(with: argument)
            return .compute(ctx, newEnv, body)

        case .partiallyApplied(let fn, var args, let forces):
            // Plutus requires all forces to be applied before arguments
            guard forces >= fn.forceCount else {
                throw MachineError.nonFunctionalApplication("builtin \(fn) requires \(fn.forceCount) force(s) before arguments")
            }
            args.append(argument)
            if args.count == fn.arity {
                try spendBuiltinBudget(fn, arguments: args.array)
                let result = try BuiltinRuntime.apply(fn, to: args.array, costModel: costModel, logs: &logs)
                return .returning(ctx, result)
            } else {
                return .returning(ctx, .partiallyApplied(fn, args, forces: forces))
            }

        // Name the kind of value only: describing the value itself recurses
        // through it and writes out every use of a shared part.
        case .con:
            throw MachineError.nonFunctionalApplication("constant")
        case .delay:
            throw MachineError.nonFunctionalApplication("delay")
        case .constr(let tag, _):
            throw MachineError.nonFunctionalApplication("constr \(tag)")
        }
    }

    private mutating func forceEvaluate(_ ctx: Context, value: Value) throws -> MachineState {
        switch value {
        case .delay(let body, let env):
            return .compute(ctx, env, body)

        case .partiallyApplied(let fn, let args, var forces):
            guard forces < fn.forceCount else {
                throw MachineError.forcingNonDelay
            }
            forces += 1
            if forces == fn.forceCount && args.count == fn.arity {
                try spendBuiltinBudget(fn, arguments: args.array)
                let result = try BuiltinRuntime.apply(fn, to: args.array, costModel: costModel, logs: &logs)
                return .returning(ctx, result)
            }
            return .returning(ctx, .partiallyApplied(fn, args, forces: forces))

        default:
            throw MachineError.forcingNonDelay
        }
    }

    // MARK: — Budget tracking

    /// The kinds of machine step that are charged in batches.
    private enum StepKind: Int, CaseIterable {
        case constant, variable, lambda, apply, delay, force, builtin, constr, kase
    }

    /// The branch that `case` takes for a constant, and what it is applied to.
    ///
    /// Possible from protocol version 11, for every Plutus version. `Data` can
    /// be taken apart like this only in programs of Plutus Core 1.2.0, which
    /// comes with version 12.
    private func select(
        _ constant: UPLCConstant, from branches: [Term<NamedDeBruijn>]
    ) throws -> (branch: Term<NamedDeBruijn>, fields: [Value]) {
        if let version = costModel.protocolMajorVersion, version < 11 {
            throw MachineError.unavailable(
                "case on a constant is available from protocol version 11, and this is version \(version).")
        }
        let index: UInt64
        var fields: [Value] = []
        // Most types have a fixed number of branches, and more of them fail.
        let allowed: ClosedRange<Int>
        switch constant {
        case .unit:
            (index, allowed) = (0, 1...1)
        case .bool(let isTrue):
            (index, allowed) = (isTrue ? 1 : 0, 1...2)
        case .integer(let number):
            guard let number = UInt64(exactly: number) else {
                throw MachineError.typeError("case: no branch for \(number.signum() < 0 ? "a negative" : "so large an") integer")
            }
            (index, allowed) = (number, 0...Int.max)
        case .list(let type, let items):
            // The branch for a list with items comes first.
            (index, allowed) = (items.isEmpty ? 1 : 0, 1...2)
            if let first = items.first {
                fields = [.con(first), .con(.list(type, items.removingFirst()))]
            }
        case .pair(_, _, let first, let second):
            (index, allowed) = (0, 1...1)
            fields = [.con(first), .con(second)]
        default:
            throw MachineError.typeError("case: not possible on a constant of this type")
        }
        guard allowed.contains(branches.count) else {
            throw MachineError.typeError("case: \(branches.count) branches are too few or too many for the constant")
        }
        guard index < branches.count else { throw MachineError.missingCaseBranch(index) }
        return (branches[Int(index)], fields)
    }

    private func checkConstructorsArePriced() throws {
        guard costModel.pricesConstructors else {
            throw MachineError.unavailable(
                "constr and case are not priced by this cost model, so the script's "
                + "Plutus version cannot use them.")
        }
    }

    private mutating func stepAndMaybeSpend(_ kind: StepKind) throws {
        unbudgetedSteps[kind.rawValue] += 1
        if unbudgetedSteps[kind.rawValue] >= slippage {
            try spendUnbudgetedSteps()
        }
    }

    /// What the steps not yet charged cost.
    private var unbudgetedCost: ExBudget {
        var total = ExBudget(cpu: 0, mem: 0)
        for kind in StepKind.allCases {
            let count = unbudgetedSteps[kind.rawValue]
            guard count > 0 else { continue }
            let cost = stepCost(kind)
            total.cpu = total.cpu +| cost.cpu *| count
            total.mem = total.mem +| cost.mem *| count
        }
        return total
    }

    mutating func spendUnbudgetedSteps() throws {
        // Clear the batch before charging it, so a charge that runs out of
        // budget part way leaves nothing counted twice by `remainingBudget`.
        let total = unbudgetedCost
        for index in unbudgetedSteps.indices { unbudgetedSteps[index] = 0 }
        try spendBudget(total)
    }

    /// Charge a builtin's cost, which depends on the sizes of its arguments.
    ///
    /// Any budget batched up from machine steps is settled first: a builtin
    /// must not be charged before the steps that led to it, or a script can
    /// overshoot the budget by up to one batch.
    private mutating func spendBuiltinBudget(
        _ function: DefaultFunction, arguments: [Value]
    ) throws {
        try spendUnbudgetedSteps()
        guard let cost = costModel.budget(for: function, arguments: arguments, remaining: budget) else {
            throw MachineError.typeError(
                "builtin \(function) is not priced by this cost model, so the script's "
                + "Plutus version cannot use it."
            )
        }
        lastBuiltin = (function, cost)
        try spendBudget(cost)
    }

    mutating func spendBudget(_ cost: ExBudget) throws {
        try budget.spend(cpu: cost.cpu, mem: cost.mem)
    }

    private func stepCost(_ kind: StepKind) -> ExBudget {
        let costs = costModel.machineStepCosts
        switch kind {
        case .constant: return costs.constant
        case .variable: return costs.variable
        case .lambda:   return costs.lambda
        case .apply:    return costs.apply
        case .delay:    return costs.delay
        case .force:    return costs.force
        case .builtin:  return costs.builtin
        case .constr:   return costs.constr
        case .kase:     return costs.kase
        }
    }

    // MARK: — Value → Term discharge (for result)

    /// The most nodes a value is written out to as a term.
    static let resultNodeLimit = 1_000_000

    /// Writes `value` out as a term, with the variables its closures captured
    /// filled in.
    ///
    /// A value shares its parts, and the term repeats each one wherever it is
    /// used, so the term can be exponentially larger than the value.
    /// - Throws: ``MachineError/resultTooLarge(limit:)`` past `limit` nodes.
    func discharge(
        _ value: Value, limit: Int = CEKMachine.resultNodeLimit
    ) throws -> Term<NamedDeBruijn> {
        /// What is left to do. `term` and `value` add one finished term, and the
        /// others replace the finished children they need with their parent.
        enum Step {
            case value(Value)
            /// A term under `depth` lambdas of the closure that captured `env`.
            case term(Term<NamedDeBruijn>, Environment, depth: UInt)
            case delay
            case force
            case lambda(NamedDeBruijn)
            case apply
            case constr(tag: UInt64, count: Int)
            case kase(count: Int)
        }
        var steps: [Step] = [.value(value)]
        var done: [Term<NamedDeBruijn>] = []
        var nodes = 0

        func takeLast(_ count: Int) -> [Term<NamedDeBruijn>] {
            let terms = Array(done.suffix(count))
            done.removeLast(count)
            return terms
        }

        while let step = steps.popLast() {
            switch step {
            case .value(let value):
                nodes += 1
                switch value {
                case .con(let c):
                    done.append(.constant(c))
                case .delay(let body, let env):
                    steps.append(.delay)
                    steps.append(.term(body, env, depth: 0))
                case .lambda(let param, let body, let env):
                    steps.append(.lambda(param))
                    steps.append(.term(body, env, depth: 1))
                case .partiallyApplied(let fn, let args, let forces):
                    // The builtin in its forces, then its arguments in order.
                    done.append(.builtin(fn))
                    for arg in args.reversed() {
                        steps.append(.apply)
                        steps.append(.value(arg))
                    }
                    for _ in 0..<forces { steps.append(.force) }
                case .constr(let tag, let fields):
                    steps.append(.constr(tag: tag, count: fields.count))
                    for field in fields.reversed() { steps.append(.value(field)) }
                }

            case .term(let term, let env, let depth):
                nodes += 1
                switch term {
                case .var(let name):
                    // Past the closure's own lambdas, it is a captured variable.
                    if name.index.index > depth, let value = env.value(at: name.index.index - depth) {
                        steps.append(.value(value))
                    } else {
                        done.append(term)
                    }
                case .lambda(let param, let body):
                    steps.append(.lambda(param))
                    steps.append(.term(body.value, env, depth: depth + 1))
                case .apply(let f, let arg):
                    steps.append(.apply)
                    steps.append(.term(arg.value, env, depth: depth))
                    steps.append(.term(f.value, env, depth: depth))
                case .delay(let body):
                    steps.append(.delay)
                    steps.append(.term(body.value, env, depth: depth))
                case .force(let body):
                    steps.append(.force)
                    steps.append(.term(body.value, env, depth: depth))
                case .constant, .error, .builtin:
                    done.append(term)
                case .constr(let tag, let fields):
                    steps.append(.constr(tag: tag, count: fields.count))
                    for field in fields.reversed() { steps.append(.term(field, env, depth: depth)) }
                case .case(let arg, let branches):
                    steps.append(.kase(count: branches.count))
                    for branch in branches.reversed() { steps.append(.term(branch, env, depth: depth)) }
                    steps.append(.term(arg.value, env, depth: depth))
                }

            case .delay:
                done.append(.delay(done.removeLast()))
            case .force:
                done.append(.force(done.removeLast()))
            case .lambda(let param):
                done.append(.lambda(parameterName: param, body: done.removeLast()))
            case .apply:
                let argument = done.removeLast()
                done.append(.apply(function: done.removeLast(), argument: argument))
            case .constr(let tag, let count):
                done.append(.constr(tag: tag, fields: takeLast(count)))
            case .kase(let count):
                let branches = takeLast(count)
                done.append(.case(argument: done.removeLast(), branches: branches))
            }
            // Steps waiting are nodes too, so a wide value cannot outgrow it.
            if nodes + steps.count > 2 * limit || nodes > limit {
                throw MachineError.resultTooLarge(limit: limit)
            }
        }
        return done.removeLast()
    }
}
