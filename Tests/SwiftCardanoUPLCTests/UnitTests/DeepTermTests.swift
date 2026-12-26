import Testing
import Foundation
import SwiftCardanoCore
@testable import SwiftCardanoUPLC

/// Terms nested far deeper than any call stack could recurse through. Each test
/// runs on a Swift-concurrency cooperative thread (a small stack, around 512 KB),
/// where a recursive printer overflowed on a real mainnet validator. The terms
/// are simply dropped at the end, which must not recurse either.
@Suite("Deep terms")
struct DeepTermTests {
    static let depth = 100_000

    @Test func compactPrintsDeepTerm() async throws {
        let matches = await Task.detached {
            let chain = DeepChain(depth: Self.depth)
            let term = chain.namedDeBruijnTerm()
            let printed = PrettyPrinter().printCompact(term)
            return printed == chain.expectedCompact
        }.value
        #expect(matches)
    }

    @Test func indentedPrintsDeepTerm() async throws {
        // Beyond 100 levels the indentation stays as it is, or the text would
        // grow with the square of the depth.
        let depth = 2_000
        let lines = await Task.detached {
            var term = Term<NamedDeBruijn>.var(NamedDeBruijn(text: "i", index: DeBruijn(1)))
            for _ in 0..<depth {
                term = .lambda(parameterName: NamedDeBruijn(text: "i", index: DeBruijn(0)), body: term)
            }
            let printed = PrettyPrinter().printNamedDeBruijn(term)
            return printed.split(separator: "\n", omittingEmptySubsequences: false)
        }.value
        #expect(lines.count == 2 * depth + 1)
        #expect(lines.first == "(lam i_0")
        #expect(lines[depth] == String(repeating: " ", count: 200) + "i_1")
        #expect(lines.last == ")")
    }

    @Test func flatAndDeBruijnRoundTripDeepTerm() async throws {
        let outcome = try await Task.detached {
            let chain = DeepChain(depth: Self.depth)
            let converter = DeBruijnConverter()
            let version: (UInt, UInt, UInt) = (1, 1, 0)

            let named = chain.namedTerm()
            let deBruijn = try converter.convert(NamedProgram(version: version, term: named)).term

            let bytes = try FlatEncoder().encode(DeBruijnProgram(version: version, term: deBruijn))

            let decoded = try FlatDecoder().decode(bytes).term
            let stripped = try converter.convertFromNamed(
                NamedDeBruijnProgram(version: version, term: decoded)
            ).term
            let decodedPrint = PrettyPrinter().printCompact(decoded)

            let reencoded = try FlatEncoder().encode(DeBruijnProgram(version: version, term: stripped))
            let renamed = try converter.convertToNamed(DeBruijnProgram(version: version, term: stripped)).term
            let renamedPrint = PrettyPrinter().printCompact(renamed)

            return (
                decoded: decodedPrint == chain.expectedCompact,
                reencoded: reencoded == bytes,
                renamed: renamedPrint == chain.expectedCompact
            )
        }.value
        #expect(outcome.decoded)
        #expect(outcome.reencoded)
        #expect(outcome.renamed)
    }

    @Test func parsesDeepProgram() async throws {
        let matches = try await Task.detached {
            let chain = DeepChain(depth: Self.depth)
            let converter = DeBruijnConverter()
            let version: (UInt, UInt, UInt) = (1, 1, 0)
            var parser = UPLCParser()

            let named = try parser.parse(chain.source).term
            let deBruijn = try converter.convert(NamedProgram(version: version, term: named)).term
            let renamed = try converter.convertToNamed(DeBruijnProgram(version: version, term: deBruijn)).term
            let printed = PrettyPrinter().printCompact(renamed)
            return printed == chain.expectedCompact
        }.value
        #expect(matches)
    }

    @Test func parsesDeepDataLiteral() async throws {
        let matches = try await Task.detached {
            var prefix = [String](), suffix = [String]()
            for level in 0..<Self.depth {
                prefix.append(level.isMultiple(of: 2) ? "List [" : "Constr 1 [")
                suffix.append(level.isMultiple(of: 2) ? ", B #ab]" : "]")
            }
            let literal = prefix.reversed().joined() + "I 7" + suffix.joined()

            var parser = UPLCParser()
            let term = try parser.parse("(program 1.1.0 (con data (\(literal))))").term
            guard case .constant(.data(let data)) = term else { return false }
            let printed = PrettyPrinter().printPlutusData(data)
            return printed == literal
        }.value
        #expect(matches)
    }

    @Test func printsDeepPlutusData() async throws {
        let matches = await Task.detached {
            var data = PlutusData.bigInt(.int(7))
            var prefix = "", suffix = ""
            for level in 0..<Self.depth {
                if level.isMultiple(of: 2) {
                    data = .array([data, .bytes(.byteString(ByteString(bytes: Data([0xab]))))])
                    prefix = "List [" + prefix
                    suffix += ", B #ab]"
                } else {
                    data = .constructor(Constr(tag: 1, fields: [data]))
                    prefix = "Constr 1 [" + prefix
                    suffix += "]"
                }
            }
            let printed = PrettyPrinter().printPlutusData(data)
            return printed == prefix + "I 7" + suffix
        }.value
        #expect(matches)
    }
}

// MARK: — Building deep terms

/// A term nested `depth` levels deep, cycling through every compound term form
/// so each one is exercised in every child position the walks handle.
private struct DeepChain {
    let depth: Int

    /// The compact rendering, built independently of the printer: each level
    /// wraps the one inside it in a fixed prefix and suffix.
    var expectedCompact: String {
        wrap("i_1", in: Self.compactShapes)
    }

    /// The same term as UPLC source, with `x` for every variable. It writes
    /// one application in the `(f x)` form and the other in the `[f x]` form.
    var source: String {
        "(program 1.1.0 \(wrap("x", in: Self.sourceShapes)))"
    }

    private func wrap(_ leaf: String, in shapes: [(String, String)]) -> String {
        var prefix = [String](), suffix = [String]()
        for level in 0..<depth {
            let (open, close) = shapes[level % shapes.count]
            prefix.append(open)
            suffix.append(close)
        }
        return prefix.reversed().joined() + leaf + suffix.joined()
    }

    private static let compactShapes: [(String, String)] = [
        ("(lam i_0 ", ")"),
        ("(delay ", ")"),
        ("[ ", " (error) ]"),
        ("(force ", ")"),
        ("[ (builtin addInteger) ", " ]"),
        ("(constr 3 ", " (error))"),
        ("(case ", " (error) (con integer 1))"),
    ]

    private static let sourceShapes: [(String, String)] = [
        ("(lam x ", ")"),
        ("(delay ", ")"),
        ("(", " (error))"),
        ("(force ", ")"),
        ("[(builtin addInteger) ", "]"),
        ("(constr 3 ", " (error))"),
        ("(case ", " (error) (con integer 1))"),
    ]

    func namedTerm() -> Term<Name> {
        let x = Name(text: "x", unique: Unique(0))
        return build(leaf: .var(x), binder: x)
    }

    func namedDeBruijnTerm() -> Term<NamedDeBruijn> {
        build(
            leaf: .var(NamedDeBruijn(text: "i", index: DeBruijn(1))),
            binder: NamedDeBruijn(text: "i", index: DeBruijn(0))
        )
    }

    /// Level 0 is a lambda, so the leaf variable is always bound by it.
    private func build<T>(leaf: Term<T>, binder: T) -> Term<T> {
        var term = leaf
        for level in 0..<depth {
            switch level % Self.compactShapes.count {
            case 0: term = .lambda(parameterName: binder, body: term)
            case 1: term = .delay(term)
            case 2: term = .apply(function: term, argument: .error)
            case 3: term = .force(term)
            case 4: term = .apply(function: .builtin(.addInteger), argument: term)
            case 5: term = .constr(tag: 3, fields: [term, .error])
            default: term = .case(argument: term, branches: [.error, .constant(.integer(1))])
            }
        }
        return term
    }
}

/// Freeing must not recurse for any shape that can nest, on a thread with a
/// small stack. Debug and release builds keep copies for different lengths of
/// time, so run these in both.
@Suite("Freeing deep values")
struct FreeingTests {
    static let depth = 100_000
    static let shapes = 0..<10

    private static func nest<T: Hashable & Sendable>(_ shape: Int, _ term: Term<T>, _ name: T) -> Term<T> {
        switch shape {
        case 0: return .delay(term)
        case 1: return .force(term)
        case 2: return .lambda(parameterName: name, body: term)
        case 3: return .apply(function: term, argument: .constant(.unit))
        case 4: return .apply(function: .delay(.error), argument: term)
        case 5: return .constr(tag: 0, fields: [.error, term, .delay(.error)])
        case 6: return .case(argument: term, branches: [.error])
        case 7: return .case(argument: .error, branches: [.error, term])
        // Shared, so freed only with the second.
        case 8: return .apply(function: term, argument: term)
        default: return .constr(tag: 0, fields: [term, .delay(term)])
        }
    }

    private static func build<T: Hashable & Sendable>(_ shape: Int, _ name: T) {
        var term = Term<T>.error
        for _ in 0..<depth { term = nest(shape, term, name) }
    }

    @Test(arguments: shapes) func terms(shape: Int) async {
        await Task.detached {
            Self.build(shape, NamedDeBruijn(text: "i", index: DeBruijn(0)))
            Self.build(shape, DeBruijn(0))
            Self.build(shape, Name(text: "i", unique: Unique(0)))
        }.value
    }

    @Test(arguments: 0..<5) func values(shape: Int) async {
        await Task.detached {
            var value = Value.con(.unit)
            for _ in 0..<Self.depth {
                switch shape {
                case 0: value = .delay(.error, Environment().extend(with: value))
                case 1:
                    value = .lambda(
                        parameterName: NamedDeBruijn(text: "i", index: DeBruijn(0)), body: .error,
                        env: Environment().extend(with: .con(.unit)).extend(with: value).extend(with: value))
                case 2: value = .partiallyApplied(.mkCons, [value], forces: 1)
                case 3: value = .constr(tag: 0, fields: [value, .con(.unit), value])
                default: value = .constr(tag: 0, fields: [.delay(.error, Environment().extend(with: value))])
                }
            }
        }.value
    }

    @Test func environmentsFramesAndLists() async {
        await Task.detached {
            var environment = Environment()
            var context = Context.noFrame
            var list = ConstantList()
            for _ in 0..<Self.depth {
                environment = environment.extend(with: .con(.unit))
                context = .frameAwaitArg(.delay(.error, environment), Nested(context))
                list = list.adding(.unit)
            }
        }.value
    }

    /// Each node holds something else that is freed with it, before or after
    /// the child it nests through.
    @Test(arguments: 0..<4) func nodesWithOtherParts(shape: Int) async {
        await Task.detached {
            func own() -> SwiftCardanoUPLC.Value {
                let inner = Environment().extend(with: .con(.unit)).extend(with: .constr(tag: 0, fields: [.con(.unit)]))
                return .delay(.delay(.delay(.error)), inner)
            }
            var context = Context.noFrame
            var value = own()
            for _ in 0..<Self.depth {
                switch shape {
                case 0: context = .frameAwaitArg(own(), Nested(context))
                case 1:
                    context = .frameAwaitFunTerm(
                        Environment().extend(with: own()).extend(with: own()), .delay(.error), Nested(context))
                case 2:
                    context = .frameConstr(
                        Environment().extend(with: own()), 0, [.delay(.error)], EvaluatedFields().adding(own()),
                        Nested(context))
                default:
                    value = .lambda(
                        parameterName: NamedDeBruijn(text: "i", index: DeBruijn(0)), body: .delay(.delay(.error)),
                        env: Environment().extend(with: own()).extend(with: value).extend(with: own()))
                }
            }
        }.value
    }

    /// Several threads letting go of the same parts at the same time.
    @Test func sharedBetweenThreads() async {
        for _ in 0..<20 {
            var term = Term<DeBruijn>.error
            for level in 0..<5_000 { term = Self.nest(level % 10, term, DeBruijn(0)) }
            let shared = term
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<8 { group.addTask { _ = Term<DeBruijn>.delay(shared) } }
            }
        }
    }
}
