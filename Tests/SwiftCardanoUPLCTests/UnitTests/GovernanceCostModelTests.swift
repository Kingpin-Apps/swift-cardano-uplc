import Foundation
import SwiftCardanoCore
import Testing

@testable import SwiftCardanoUPLC

/// A guardrails script must see the cost models of a parameter update exactly as
/// the transaction carries them: every language, and an empty list as an empty list.
@Suite("Governance cost models")
struct GovernanceCostModelTests {
    @Test(
        "A parameter update shows every language, in order, with its own values",
        arguments: [
            // {18: {2: [1, 2, 3], 3: [1]}}
            ("a112a20283010203038101", [2: [1, 2, 3], 3: [1]]),
            // {18: {2: []}}
            ("a112a10280", [2: []]),
            // {18: {3: [1]}}
            ("a112a1038101", [3: [1]]),
            // {18: {24: [-1], 3: [], 1: [7]}}
            ("a112a3181881200380018107", [1: [7], 3: [], 24: [-1]]),
        ] as [(String, [Int64: [Int64]])])
    func everyLanguage(hex: String, expected: [Int64: [Int64]]) throws {
        let bytes = try #require(Data(hexString: hex))
        let update = try ProtocolParamUpdate.fromCBOR(data: bytes)

        guard case .map(let parameters) = try changedParametersData(update) else {
            Issue.record("the changed parameters are not a map")
            return
        }
        #expect(parameters.count == 1)
        guard case .map(let models)? = parameters.first(where: { $0.key == .bigInt(.int(18)) })?.value else {
            Issue.record("key 18 is not a map")
            return
        }
        #expect(models.map(\.key) == expected.keys.sorted().map { .bigInt(.int($0)) })
        for (key, value) in models {
            guard case .bigInt(.int(let language)) = key else { continue }
            #expect(try items(value) == expected[language])
        }
    }

    private func items(_ data: PlutusData) throws -> [Int64] {
        let list: [PlutusData]
        switch data {
        case .array(let values): list = Array(values)
        case .indefiniteArray(let values): list = Array(values)
        default:
            Issue.record("a cost model is not a list: \(data)")
            return []
        }
        return try list.map {
            guard case .bigInt(.int(let value)) = $0 else {
                throw CardanoCoreError.valueError("not a small integer: \($0)")
            }
            return value
        }
    }
}
