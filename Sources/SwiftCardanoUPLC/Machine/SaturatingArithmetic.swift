// Costs and budgets are `Int64`s that stop at the ends of their range instead
// of wrapping, as the reference implementation's `SatInt` does. A script picks
// the numbers it is priced on, so a wrapped cost could come out small or
// negative and pay the script back.

infix operator +| : AdditionPrecedence
infix operator -| : AdditionPrecedence
infix operator *| : MultiplicationPrecedence

extension Int64 {
    static func +| (lhs: Int64, rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? (rhs < 0 ? .min : .max) : sum
    }

    static func -| (lhs: Int64, rhs: Int64) -> Int64 {
        let (difference, overflow) = lhs.subtractingReportingOverflow(rhs)
        return overflow ? (rhs < 0 ? .max : .min) : difference
    }

    static func *| (lhs: Int64, rhs: Int64) -> Int64 {
        let (product, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        return overflow ? ((lhs < 0) == (rhs < 0) ? .max : .min) : product
    }
}
