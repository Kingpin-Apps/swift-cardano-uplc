// String constants in textual UPLC are written as Haskell writes them: between
// double quotes, with a backslash before a quote, a backslash or a character
// that cannot be shown.

/// Names of the control characters, by number, as Haskell writes them.
private let controlNames = [
    "NUL", "SOH", "STX", "ETX", "EOT", "ENQ", "ACK", "BEL", "BS", "HT", "LF", "VT", "FF", "CR", "SO", "SI",
    "DLE", "DC1", "DC2", "DC3", "DC4", "NAK", "SYN", "ETB", "CAN", "EM", "SUB", "ESC", "FS", "GS", "RS", "US",
    "SP",
]

/// `text` as a string literal, quotes included.
///
/// Characters that would not show, or that change how the text around them
/// shows, are written as their number, so that what a reader sees is what the
/// script holds.
func stringLiteral(_ text: String) -> String {
    var result = "\"".unicodeScalars
    var afterNumber = false
    for scalar in text.unicodeScalars {
        // A digit would be read as part of the number before it.
        if afterNumber, ("0"..."9").contains(scalar) { result.append(contentsOf: "\\&".unicodeScalars) }
        afterNumber = false
        switch scalar {
        case "\"": result.append(contentsOf: "\\\"".unicodeScalars)
        case "\\": result.append(contentsOf: "\\\\".unicodeScalars)
        case "\n": result.append(contentsOf: "\\n".unicodeScalars)
        case "\r": result.append(contentsOf: "\\r".unicodeScalars)
        case "\t": result.append(contentsOf: "\\t".unicodeScalars)
        case " ": result.append(scalar)
        default:
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator,
                .unassigned, .privateUse, .surrogate:
                result.append(contentsOf: "\\\(scalar.value)".unicodeScalars)
                afterNumber = true
            default:
                result.append(scalar)
            }
        }
    }
    result.append("\"")
    return String(result)
}

/// The text a string literal stands for, or `nil` if it is not one.
func text(ofStringLiteral literal: String) -> String? {
    var input = literal.unicodeScalars[...]
    guard input.count >= 2, input.removeFirst() == "\"", input.removeLast() == "\"" else { return nil }
    var result = "".unicodeScalars

    func number(radix: UInt32) -> Unicode.Scalar? {
        var value: UInt32 = 0
        var digits = 0
        while let digit = input.first.flatMap({ Character($0).hexDigitValue }), digit < radix {
            value = value * radix + UInt32(digit)
            guard value <= 0x10FFFF else { return nil }
            input.removeFirst()
            digits += 1
        }
        return digits > 0 ? Unicode.Scalar(value) : nil
    }

    while let scalar = input.popFirst() {
        guard scalar == "\\" else {
            guard scalar != "\"" else { return nil }
            result.append(scalar)
            continue
        }
        guard let escape = input.first else { return nil }
        switch escape {
        case "\"", "\\", "'": input.removeFirst(); result.append(escape)
        case "n": input.removeFirst(); result.append("\n")
        case "r": input.removeFirst(); result.append("\r")
        case "t": input.removeFirst(); result.append("\t")
        case "a": input.removeFirst(); result.append("\u{7}")
        case "b": input.removeFirst(); result.append("\u{8}")
        case "f": input.removeFirst(); result.append("\u{C}")
        case "v": input.removeFirst(); result.append("\u{B}")
        case "&": input.removeFirst()
        case "0"..."9":
            guard let scalar = number(radix: 10) else { return nil }
            result.append(scalar)
        case "x", "X", "o", "O":
            input.removeFirst()
            guard let scalar = number(radix: escape == "x" || escape == "X" ? 16 : 8) else { return nil }
            result.append(scalar)
        case "^":
            input.removeFirst()
            guard let letter = input.popFirst(), (0x40...0x5F).contains(letter.value) else { return nil }
            result.append(Unicode.Scalar(UInt8(letter.value - 0x40)))
        default:
            // The longest name that fits: SOH before SO.
            let candidates = controlNames.enumerated().map { (UInt8($0.offset), $0.element) } + [(127, "DEL")]
            let match = candidates.filter { input.starts(with: $0.1.unicodeScalars) }
                .max { $0.1.count < $1.1.count }
            guard let (value, name) = match else { return nil }
            input.removeFirst(name.unicodeScalars.count)
            result.append(Unicode.Scalar(value))
        }
    }
    return String(result)
}
