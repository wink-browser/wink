import Foundation

/// Answers in the address bar: a calculation ("15% of 84.50", "2^10",
/// "sqrt(2)") or a unit conversion ("10 km in mi", "72 °F to °C"), worked out
/// on this Mac as you type, so nothing goes anywhere. The row comes right
/// under the one that searches for what was typed (Return still searches);
/// choosing it copies the answer, as Firefox's address bar does. Numbers are
/// read and written the Mac's way (System Settings › General › Language &
/// Region): "2,5 * 4" where a comma is the decimal mark, though "2.5" is read
/// there too, as it can't be anything else.
enum Answers {
    struct Answer: Equatable {
        enum Kind: String { case calculation, conversion }
        let kind: Kind
        /// The answer as shown: the number written the Mac's way, with its unit for a conversion.
        let shown: String
        /// What choosing it copies: the number alone, without thousands separators, ready to paste.
        let copied: String
    }

    /// Development (DebugDriver): the locale numbers are read and written in, in place of the Mac's.
    @MainActor static var localeOverride: Locale?

    /// Longer text is never a sum: it's a search. (It keeps the parse shallow, too.)
    static let maxLength = 160

    @MainActor
    static func answer(for text: String) -> Answer? {
        answer(for: text, locale: localeOverride ?? .current)
    }

    static func answer(for raw: String, locale: Locale) -> Answer? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= maxLength else { return nil }
        // "=2+2", "2+2=", "10 km in mi?"
        if text.hasPrefix("=") { text.removeFirst() }
        if text.hasSuffix("=") || text.hasSuffix("?") { text.removeLast() }
        text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !isSomethingElse(text) else { return nil }
        if let found = conversion(text, locale: locale) { return found }
        guard let value = Calculator.evaluate(text, locale: locale, needsOperation: true) else { return nil }
        return Answer(kind: .calculation, shown: Numbers.write(value, digits: 10, locale: locale, grouped: true),
                      copied: Numbers.write(value, digits: 10, locale: locale, grouped: false))
    }

    /// A date, or a phone or book number: digits and dashes or slashes that are no sum anyone types.
    private static func isSomethingElse(_ text: String) -> Bool {
        ["^[0-9]{4}-[0-9]{1,2}-[0-9]{1,2}$",           // 2026-12-13
         "^[0-9]{1,2}[./-][0-9]{1,2}[./-][0-9]{2,4}$",  // 13/12/2026, 13.12.26
         "^[0-9]+(-[0-9]+){2,}$"]                         // 555-123-4567, 978-3-16-148410-0
            .contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    // MARK: Conversions

    /// The words between what is converted and what into: "10 km in mi", "72 °F to °C", "1 cup as ml".
    private static let joins: Set<String> = ["in", "to", "into", "as"]

    /// "<amount> <unit> in <unit>", the amount any sum ("1/2 cup to ml"), both units of one kind.
    static func conversion(_ text: String, locale: Locale) -> Answer? {
        let spaced = text.replacingOccurrences(of: "→", with: " to ").replacingOccurrences(of: "->", with: " to ")
            .replacingOccurrences(of: "=", with: " to ")
        let words = spaced.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= 3 else { return nil }
        for at in stride(from: words.count - 2, through: 1, by: -1) where joins.contains(words[at].lowercased()) {
            guard let to = UnitsTable.find(words[(at + 1)...].joined(separator: " ")),
                  let (amount, from) = amountAndUnit(words[..<at].joined(separator: " "), locale: locale),
                  UnitsTable.kind(of: from.unit) == UnitsTable.kind(of: to.unit) else { continue }
            let value = to.unit.converter.value(fromBaseUnitValue: from.unit.converter.baseUnitValue(fromValue: amount))
            guard value.isFinite else { return nil }
            let number = Numbers.write(value, digits: 6, locale: locale, grouped: true)
            let symbol = Numbers.write(value, digits: 6, locale: Locale(identifier: "en_US_POSIX"), grouped: false) == "1"
                ? to.one ?? to.symbol : to.symbol
            return Answer(kind: .conversion, shown: to.glued ? number + symbol : "\(number) \(symbol)",
                          copied: Numbers.write(value, digits: 6, locale: locale, grouped: false))
        }
        return nil
    }

    /// "10 km", "10km", "72°F", "1/2 cup": the amount and the unit after it.
    private static func amountAndUnit(_ text: String, locale: Locale) -> (Double, UnitsTable.Entry)? {
        // The longest unit that leaves a number before it.
        for start in text.indices.dropFirst() {
            guard let unit = UnitsTable.find(String(text[start...])) else { continue }
            let amount = text[..<start].trimmingCharacters(in: .whitespaces)
            if !amount.isEmpty, let value = Calculator.evaluate(amount, locale: locale, needsOperation: false) {
                return (value, unit)
            }
        }
        return nil
    }
}

// MARK: - The calculator

/// A small calculator: + − × ÷ ^, % (and "15% of 80"; "80 + 15%" adds 15% of
/// 80, as a calculator does), !, mod, parentheses, pi and e, and sqrt, cbrt,
/// sin…, ln, log, exp, abs, round, floor, ceil. A parser of its own, never
/// NSExpression (which can call methods). Angles are radians, as Spotlight and
/// Google count them; "30°" is thirty degrees.
enum Calculator {
    enum Token: Equatable { case number(Double), symbol(Character), word(String) }

    /// The value of `text`, if it is a sum; with `needsOperation`, one that does
    /// something ("42" or "pi" alone is a search).
    static func evaluate(_ text: String, locale: Locale, needsOperation: Bool) -> Double? {
        guard let tokens = tokens(of: text, locale: locale), !tokens.isEmpty else { return nil }
        var parser = Parser(tokens: tokens)
        guard let value = try? parser.whole(), value.isFinite, !needsOperation || parser.operations > 0 else { return nil }
        return value == 0 ? 0 : value  // never "-0"
    }

    static func tokens(of text: String, locale: Locale) -> [Token]? {
        let characters = Array(text)
        func isDigit(_ index: Int) -> Bool {
            index < characters.count && characters[index].isASCII && characters[index].isNumber
        }
        func isMark(_ index: Int) -> Bool { index < characters.count && (characters[index] == "." || characters[index] == ",") }
        var tokens: [Token] = []
        var i = 0
        while i < characters.count {
            let c = characters[i]
            if c.isWhitespace { i += 1; continue }
            if isDigit(i) || (isMark(i) && isDigit(i + 1)) {
                var j = i
                while isDigit(j) || isMark(j) { j += 1 }
                while j > i, isMark(j - 1) { j -= 1 }  // a mark at the end is no number's
                guard var value = Numbers.read(String(characters[i..<j]), locale: locale) else { return nil }
                // An exponent: 1.5e3, 2E-4 (2e alone is twice e).
                if j < characters.count, characters[j] == "e" || characters[j] == "E" {
                    var k = j + 1
                    var sign = 1.0
                    if k < characters.count, characters[k] == "+" || characters[k] == "-" {
                        sign = characters[k] == "-" ? -1 : 1
                        k += 1
                    }
                    let digits = k
                    while isDigit(k) { k += 1 }
                    if k > digits, let exponent = Double(String(characters[digits..<k])) {
                        value *= pow(10, sign * exponent)
                        j = k
                    }
                }
                tokens.append(.number(value))
                i = j
                continue
            }
            switch c {
            case "*" where i + 1 < characters.count && characters[i + 1] == "*":
                tokens.append(.symbol("^"))  // 2**10
                i += 2
                continue
            case "+", "-", "*", "/", "^", "%", "!", "(", ")", "°": tokens.append(.symbol(c))
            case "×", "·", "∙", "⋅": tokens.append(.symbol("*"))
            case "÷", "∕": tokens.append(.symbol("/"))
            case "−", "–": tokens.append(.symbol("-"))
            case "º": tokens.append(.symbol("°"))  // the ordinal sign, often typed for a degree
            case "π": tokens.append(.word("pi"))
            case "√": tokens.append(.word("sqrt"))
            default:
                guard c.isLetter else { return nil }
                var j = i
                while j < characters.count, characters[j].isLetter { j += 1 }
                var word = String(characters[i..<j]).lowercased()
                if word == "log", isDigit(j) {  // log2, log10
                    var k = j
                    while isDigit(k) { k += 1 }
                    let base = String(characters[j..<k])
                    if base == "2" || base == "10" {
                        word += base
                        j = k
                    }
                }
                tokens.append(.word(word))
                i = j
                continue
            }
            i += 1
        }
        return tokens
    }

    static func constant(_ word: String) -> Double? {
        switch word {
        case "pi": .pi
        case "e": M_E
        default: nil
        }
    }

    static func function(_ word: String, _ x: Double) -> Double? {
        // Sines of whole turns come out at 1e-16, not 0: shown as 0.
        func trig(_ value: Double) -> Double { abs(value) < 1e-12 ? 0 : value }
        switch word {
        case "sqrt": return x.squareRoot()
        case "cbrt": return cbrt(x)
        case "sin": return trig(sin(x))
        case "cos": return trig(cos(x))
        case "tan": return abs(tan(x)) > 1e15 ? .infinity : trig(tan(x))  // tan 90° is no number
        case "asin": return asin(x)
        case "acos": return acos(x)
        case "atan": return atan(x)
        case "sinh": return sinh(x)
        case "cosh": return cosh(x)
        case "tanh": return tanh(x)
        case "ln": return Foundation.log(x)
        case "log", "log10": return log10(x)
        case "log2": return log2(x)
        case "exp": return exp(x)
        case "abs": return abs(x)
        case "round": return x.rounded()
        case "floor": return x.rounded(.down)
        case "ceil": return x.rounded(.up)
        default: return nil
        }
    }

    struct Parser {
        struct Failure: Error {}
        /// A value, and for "b%" alone the b: "80 + 15%" adds 15% of 80.
        struct Operand { var value: Double; var percent: Double? = nil }

        let tokens: [Token]
        var index = 0
        /// Operations done: an answer needs one.
        var operations = 0

        init(tokens: [Token]) { self.tokens = tokens }

        mutating func whole() throws -> Double {
            let value = try expression()
            guard index == tokens.count else { throw Failure() }
            return value
        }

        private var next: Token? { index < tokens.count ? tokens[index] : nil }
        private func isSymbol(_ symbol: Character) -> Bool { next == .symbol(symbol) }
        private func isWord(_ word: String) -> Bool { next == .word(word) }

        /// Whether the next token starts a value written side by side with the last: "2(1+2)", "2pi" (never a
        /// number: "1 2" is no sum).
        private var startsValue: Bool {
            guard let next else { return false }
            switch next {
            case .number: return false
            case .symbol(let symbol): return symbol == "("
            case .word(let word): return Calculator.constant(word) != nil || Calculator.function(word, 1) != nil
            }
        }

        private mutating func expression() throws -> Double {
            var value = try term().value
            while isSymbol("+") || isSymbol("-") {
                let adding = isSymbol("+")
                index += 1
                operations += 1
                let right = try term()
                if let percent = right.percent {
                    value *= 1 + (adding ? percent : -percent) / 100
                } else {
                    value = adding ? value + right.value : value - right.value
                }
            }
            return value
        }

        private mutating func term() throws -> Operand {
            var left = try signed()
            while true {
                if isSymbol("*") || isSymbol("/") || isWord("mod") || isWord("x") {
                    let operation = tokens[index]
                    index += 1
                    operations += 1
                    let right = try signed().value
                    switch operation {
                    case .symbol("/"):
                        left = Operand(value: left.value / right)
                    case .word("mod"):
                        guard right != 0 else { throw Failure() }
                        left = Operand(value: left.value - right * (left.value / right).rounded(.down))
                    default:
                        left = Operand(value: left.value * right)
                    }
                } else if isWord("of"), left.percent != nil {  // 15% of 80
                    index += 1
                    operations += 1
                    let right = try signed().value
                    left = Operand(value: left.value * right)
                } else if startsValue {
                    let right = try power().value
                    left = Operand(value: left.value * right)
                } else {
                    return left
                }
            }
        }

        private mutating func signed() throws -> Operand {
            guard isSymbol("-") || isSymbol("+") else { return try power() }
            let negative = isSymbol("-")
            index += 1
            let operand = try signed()
            return negative ? Operand(value: -operand.value, percent: operand.percent.map { -$0 }) : operand
        }

        /// Right to left: 2^3^2 is 2^9, -2^2 is -4, 2^-1 a half.
        private mutating func power() throws -> Operand {
            let base = try postfix()
            guard isSymbol("^") else { return base }
            index += 1
            operations += 1
            let exponent = try signed().value
            return Operand(value: pow(base.value, exponent))
        }

        private mutating func postfix() throws -> Operand {
            var operand = try Operand(value: primary())
            while true {
                if isSymbol("!") {
                    index += 1
                    operations += 1
                    let n = operand.value
                    guard n >= 0, n <= 170, n == n.rounded() else { throw Failure() }  // (171! is past any double)
                    operand = Operand(value: n < 2 ? 1 : (2...Int(n)).reduce(1.0) { $0 * Double($1) })
                } else if isSymbol("%") {
                    index += 1
                    operand = Operand(value: operand.value / 100, percent: operand.value)
                } else if isSymbol("°") {
                    index += 1
                    operand = Operand(value: operand.value * .pi / 180)
                } else {
                    return operand
                }
            }
        }

        private mutating func primary() throws -> Double {
            guard let token = next else { throw Failure() }
            index += 1
            switch token {
            case .number(let value):
                return value
            case .symbol("("):
                let value = try expression()
                guard isSymbol(")") else { throw Failure() }
                index += 1
                return value
            case .word(let word):
                if let value = Calculator.constant(word) { return value }
                guard Calculator.function(word, 1) != nil else { throw Failure() }
                operations += 1
                // sqrt(16), sqrt 16, √16
                let argument = try isSymbol("(") ? primary() : signed().value
                guard let value = Calculator.function(word, argument), value.isFinite else { throw Failure() }
                return value
            default:
                throw Failure()
            }
        }
    }
}

// MARK: - Numbers

enum Numbers {
    /// A number as typed: digits with "." and "," and nothing else. Which mark
    /// is the decimal one and which groups thousands is worked out from the
    /// text and the Mac's way: "1,234.5" and "1.234,5" either way; "1.000" is a
    /// thousand where "." groups thousands, and "2.5" is two and a half everywhere.
    static func read(_ text: String, locale: Locale) -> Double? {
        let dots = text.filter { $0 == "." }.count
        let commas = text.filter { $0 == "," }.count
        var decimal: Character?
        var grouping: Character?
        if dots > 0, commas > 0 {
            guard let last = text.last(where: { $0 == "." || $0 == "," }), (last == "." ? dots : commas) == 1 else { return nil }
            decimal = last
            grouping = last == "." ? "," : "."
        } else if dots + commas > 1 {
            grouping = dots > 0 ? "." : ","
        } else if dots + commas == 1 {
            let mark: Character = dots > 0 ? "." : ","
            let after = text.split(separator: mark, omittingEmptySubsequences: false).last?.count ?? 0
            if String(mark) != (locale.decimalSeparator ?? "."), String(mark) == (locale.groupingSeparator ?? ","),
               after == 3, text.first != mark {
                grouping = mark
            } else {
                decimal = mark
            }
        }
        var whole = Substring(text)
        var fraction = Substring("")
        if let decimal, let at = text.lastIndex(of: decimal) {
            whole = text[..<at]
            fraction = text[text.index(after: at)...]
        }
        var digits = String(whole)
        if let grouping {
            let groups = whole.split(separator: grouping, omittingEmptySubsequences: false)
            guard let first = groups.first, (1...3).contains(first.count), groups.dropFirst().allSatisfy({ $0.count == 3 }) else {
                return nil
            }
            digits = groups.joined()
        }
        let isDigits = { (part: String) in part.allSatisfy { $0.isASCII && $0.isNumber } }
        guard isDigits(digits), isDigits(String(fraction)), !(digits.isEmpty && fraction.isEmpty) else { return nil }
        return Double("\(digits.isEmpty ? "0" : digits).\(fraction.isEmpty ? "0" : fraction)")
    }

    /// `value` written the Mac's way, to `digits` significant digits (a whole
    /// number in full up to a quadrillion; past that, or tiny, as 1.5E20).
    static func write(_ value: Double, digits: Int, locale: Locale, grouped: Bool) -> String {
        let value = value == 0 ? 0 : value
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.usesSignificantDigits = true
        let size = abs(value)
        if size != 0, size >= 1e15 || size < 1e-9 {
            formatter.numberStyle = .scientific
            formatter.maximumSignificantDigits = digits
        } else {
            formatter.numberStyle = .decimal
            formatter.usesGroupingSeparator = grouped
            formatter.maximumSignificantDigits = value == value.rounded() ? 17 : digits
        }
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }
}

// MARK: - Units

/// The units a conversion knows, by the names and symbols people type.
/// Lengths, weights, temperatures, volumes (US cups, pints and gallons, as
/// Google counts them; "imperial gallons" too), speeds, areas, times, file
/// sizes (a kB is 1000 bytes, a KiB 1024), energy, power, pressure, angles
/// and fuel use. Never money: rates need the network.
enum UnitsTable {
    struct Entry {
        let unit: Dimension
        /// How the answer writes it.
        let symbol: String
        /// The symbol for exactly one, when it differs ("1 cup").
        var one: String?
        /// Written against the number: 20°C, 90°.
        var glued = false
    }

    /// What a unit measures (Foundation's own units are private subclasses, so not their class).
    static func kind(of unit: Dimension) -> Int? {
        let kinds: [Dimension.Type] = [UnitLength.self, UnitMass.self, UnitTemperature.self, UnitVolume.self, UnitSpeed.self,
                                       UnitArea.self, UnitDuration.self, UnitInformationStorage.self, UnitEnergy.self,
                                       UnitPower.self, UnitPressure.self, UnitAngle.self, UnitFuelEfficiency.self]
        return kinds.firstIndex { unit.isKind(of: $0) }
    }

    /// A unit by what was typed: case counts first ("Mb" is megabits, "MB" megabytes), then not.
    static func find(_ typed: String) -> Entry? {
        let text = typed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if let entry = exact[text] { return entry }
        var lower = text.lowercased()
        if lower.count > 1, lower.hasSuffix("."), !lower.hasSuffix("..") { lower.removeLast() }  // "in.", "ft."
        return named[lower]
    }

    // Ones Foundation lacks, or counts otherwise: its cup is 240 mL, not the US cup recipes mean, and its US
    // volumes, pounds, knots, horsepower and psi are rounded to six digits (8 fl oz came to 0.999999 cups).
    // These are the legal definitions.
    private static func volume(_ symbol: String, _ litres: Double) -> UnitVolume {
        UnitVolume(symbol: symbol, converter: UnitConverterLinear(coefficient: litres))
    }
    private static func mass(_ symbol: String, _ kilograms: Double) -> UnitMass {
        UnitMass(symbol: symbol, converter: UnitConverterLinear(coefficient: kilograms))
    }
    private static let fluidOunce = volume("fl oz", 0.0295735295625)
    private static let teaspoon = volume("tsp", 0.0295735295625 / 6)
    private static let tablespoon = volume("tbsp", 0.0295735295625 / 2)
    private static let cup = volume("cup", 0.0295735295625 * 8)
    private static let pint = volume("pt", 0.0295735295625 * 16)
    private static let quart = volume("qt", 0.0295735295625 * 32)
    private static let gallon = volume("gal", 0.0295735295625 * 128)
    private static let imperialPint = volume("imp pt", 0.56826125)
    private static let pound = mass("lb", 0.45359237)
    private static let ounce = mass("oz", 0.45359237 / 16)
    private static let stone = mass("st", 0.45359237 * 14)
    private static let knot = UnitSpeed(symbol: "kn", converter: UnitConverterLinear(coefficient: 1852.0 / 3600))  // m/s
    private static let horsepower = UnitPower(symbol: "hp", converter: UnitConverterLinear(coefficient: 745.69987158227022))
    private static let psi = UnitPressure(symbol: "psi", converter: UnitConverterLinear(coefficient: 6894.757293168361))
    private static let day = UnitDuration(symbol: "day", converter: UnitConverterLinear(coefficient: 86400))  // seconds
    private static let week = UnitDuration(symbol: "week", converter: UnitConverterLinear(coefficient: 604_800))
    private static let wattHour = UnitEnergy(symbol: "Wh", converter: UnitConverterLinear(coefficient: 3600))  // joules
    private static let atmosphere = UnitPressure(symbol: "atm", converter: UnitConverterLinear(coefficient: 101_325))  // pascals
    // Foundation's km/h is 0.277778 m/s and its mpg 235.215 L/100 km: a digit off in the sixth place.
    private static let kilometersPerHour = UnitSpeed(symbol: "km/h", converter: UnitConverterLinear(coefficient: 1 / 3.6))
    private static let milesPerGallon = UnitFuelEfficiency(symbol: "mpg", converter: Reciprocal(100 * 3.785411784 / 1.609344))
    // (Its US gallon in litres, over a mile in kilometres, a hundred times.)

    /// One over the other: miles per gallon against litres per 100 km.
    private final class Reciprocal: UnitConverter {
        let coefficient: Double
        init(_ coefficient: Double) {
            self.coefficient = coefficient
            super.init()
        }
        override func baseUnitValue(fromValue value: Double) -> Double { coefficient / value }
        override func value(fromBaseUnitValue baseUnitValue: Double) -> Double { coefficient / baseUnitValue }
    }

    /// Symbols whose case means something.
    private static let exact: [String: Entry] = [
        "B": Entry(unit: UnitInformationStorage.bytes, symbol: "B"),
        "b": Entry(unit: UnitInformationStorage.bits, symbol: "bit"),
        "kB": Entry(unit: UnitInformationStorage.kilobytes, symbol: "kB"),
        "KB": Entry(unit: UnitInformationStorage.kilobytes, symbol: "kB"),
        "Kb": Entry(unit: UnitInformationStorage.kilobits, symbol: "kbit"),
        "MB": Entry(unit: UnitInformationStorage.megabytes, symbol: "MB"),
        "Mb": Entry(unit: UnitInformationStorage.megabits, symbol: "Mbit"),
        "GB": Entry(unit: UnitInformationStorage.gigabytes, symbol: "GB"),
        "Gb": Entry(unit: UnitInformationStorage.gigabits, symbol: "Gbit"),
        "TB": Entry(unit: UnitInformationStorage.terabytes, symbol: "TB"),
        "Tb": Entry(unit: UnitInformationStorage.terabits, symbol: "Tbit"),
        "Cal": Entry(unit: UnitEnergy.kilocalories, symbol: "kcal"),  // a food calorie
        "MW": Entry(unit: UnitPower.megawatts, symbol: "MW"),
        "mW": Entry(unit: UnitPower.milliwatts, symbol: "mW"),
        "K": Entry(unit: UnitTemperature.kelvin, symbol: "K"),
    ]

    /// Everything else, lowercased.
    private static let named: [String: Entry] = {
        var table: [String: Entry] = [:]
        func add(_ unit: Dimension, _ symbol: String, one: String? = nil, glued: Bool = false, _ names: [String]) {
            for name in names { table[name] = Entry(unit: unit, symbol: symbol, one: one, glued: glued) }
        }
        // Length
        add(UnitLength.nanometers, "nm", ["nm", "nanometer", "nanometers", "nanometre", "nanometres"])
        add(UnitLength.micrometers, "µm", ["µm", "μm", "um", "micrometer", "micrometers", "micrometre", "micrometres",
                                            "micron", "microns"])
        add(UnitLength.millimeters, "mm", ["mm", "millimeter", "millimeters", "millimetre", "millimetres"])
        add(UnitLength.centimeters, "cm", ["cm", "centimeter", "centimeters", "centimetre", "centimetres"])
        add(UnitLength.decimeters, "dm", ["dm", "decimeter", "decimeters", "decimetre", "decimetres"])
        add(UnitLength.meters, "m", ["m", "meter", "meters", "metre", "metres"])
        add(UnitLength.kilometers, "km", ["km", "kilometer", "kilometers", "kilometre", "kilometres"])
        add(UnitLength.inches, "in", ["in", "inch", "inches", "\"", "″"])
        add(UnitLength.feet, "ft", ["ft", "foot", "feet", "'", "′"])
        add(UnitLength.yards, "yd", ["yd", "yds", "yard", "yards"])
        add(UnitLength.miles, "mi", ["mi", "mile", "miles"])
        add(UnitLength.nauticalMiles, "nmi", ["nmi", "nautical mile", "nautical miles"])
        add(UnitLength.astronomicalUnits, "au", ["au", "astronomical unit", "astronomical units"])
        add(UnitLength.lightyears, "ly", ["ly", "light year", "light years", "lightyear", "lightyears", "light-year",
                                          "light-years"])
        // Mass
        add(UnitMass.micrograms, "µg", ["µg", "μg", "ug", "microgram", "micrograms"])
        add(UnitMass.milligrams, "mg", ["mg", "milligram", "milligrams"])
        add(UnitMass.grams, "g", ["g", "gram", "grams", "gramme", "grammes"])
        add(UnitMass.kilograms, "kg", ["kg", "kgs", "kilo", "kilos", "kilogram", "kilograms", "kilogramme", "kilogrammes"])
        add(UnitMass.metricTons, "t", ["t", "tonne", "tonnes", "metric ton", "metric tons"])
        add(pound, "lb", ["lb", "lbs", "pound", "pounds"])
        add(ounce, "oz", ["oz", "ounce", "ounces"])
        add(stone, "st", ["st", "stone", "stones"])
        add(UnitMass.carats, "ct", ["ct", "carat", "carats"])
        // Temperature
        for (unit, letter, name) in [(UnitTemperature.celsius, "c", "celsius"), (UnitTemperature.fahrenheit, "f", "fahrenheit")] {
            add(unit, "°" + letter.uppercased(), glued: true,
                [letter, "°" + letter, "º" + letter, "° " + letter, name, "°" + name, "degree " + letter, "degrees " + letter,
                 "degree " + name, "degrees " + name, "deg " + letter])
        }
        add(UnitTemperature.celsius, "°C", glued: true, ["centigrade"])
        add(UnitTemperature.kelvin, "K", ["k", "kelvin", "kelvins"])
        // Volume
        add(UnitVolume.milliliters, "mL", ["ml", "milliliter", "milliliters", "millilitre", "millilitres"])
        add(UnitVolume.centiliters, "cL", ["cl", "centiliter", "centiliters", "centilitre", "centilitres"])
        add(UnitVolume.deciliters, "dL", ["dl", "deciliter", "deciliters", "decilitre", "decilitres"])
        add(UnitVolume.liters, "L", ["l", "liter", "liters", "litre", "litres"])
        add(UnitVolume.cubicMeters, "m³", ["m3", "m³", "cubic meter", "cubic meters", "cubic metre", "cubic metres"])
        add(UnitVolume.cubicCentimeters, "cm³", ["cm3", "cm³", "cc", "cubic centimeter", "cubic centimeters",
                                                  "cubic centimetre", "cubic centimetres"])
        add(teaspoon, "tsp", ["tsp", "teaspoon", "teaspoons"])
        add(tablespoon, "tbsp", ["tbsp", "tablespoon", "tablespoons"])
        add(fluidOunce, "fl oz", ["fl oz", "floz", "fl. oz", "fl. oz.", "fluid ounce", "fluid ounces"])
        add(cup, "cups", one: "cup", ["cup", "cups"])
        add(pint, "pt", ["pt", "pint", "pints"])
        add(quart, "qt", ["qt", "quart", "quarts"])
        add(gallon, "gal", ["gal", "gallon", "gallons", "us gallon", "us gallons"])
        add(UnitVolume.imperialGallons, "imp gal", ["imperial gallon", "imperial gallons", "uk gallon", "uk gallons"])
        add(imperialPint, "imp pt", ["imperial pint", "imperial pints", "uk pint", "uk pints"])
        // Speed
        add(UnitSpeed.metersPerSecond, "m/s", ["m/s", "meters per second", "metres per second"])
        add(kilometersPerHour, "km/h", ["km/h", "kmh", "kph", "kmph", "km per hour", "kilometers per hour",
                                                   "kilometres per hour"])
        add(UnitSpeed.milesPerHour, "mph", ["mph", "mi/h", "miles per hour"])
        add(knot, "kn", ["kn", "kt", "kts", "knot", "knots"])
        // Area
        add(UnitArea.squareMeters, "m²", ["m2", "m²", "sq m", "sqm", "square meter", "square meters", "square metre",
                                          "square metres"])
        add(UnitArea.squareKilometers, "km²", ["km2", "km²", "sq km", "square kilometer", "square kilometers",
                                                "square kilometre", "square kilometres"])
        add(UnitArea.squareCentimeters, "cm²", ["cm2", "cm²", "sq cm", "square centimeter", "square centimeters",
                                                 "square centimetre", "square centimetres"])
        add(UnitArea.squareFeet, "ft²", ["ft2", "ft²", "sq ft", "sqft", "square foot", "square feet"])
        add(UnitArea.squareInches, "in²", ["in2", "in²", "sq in", "square inch", "square inches"])
        add(UnitArea.squareYards, "yd²", ["yd2", "yd²", "sq yd", "square yard", "square yards"])
        add(UnitArea.squareMiles, "mi²", ["mi2", "mi²", "sq mi", "square mile", "square miles"])
        add(UnitArea.acres, "ac", ["ac", "acre", "acres"])
        add(UnitArea.hectares, "ha", ["ha", "hectare", "hectares"])
        // Time
        add(UnitDuration.nanoseconds, "ns", ["ns", "nanosecond", "nanoseconds"])
        add(UnitDuration.microseconds, "µs", ["µs", "μs", "us", "microsecond", "microseconds"])
        add(UnitDuration.milliseconds, "ms", ["ms", "millisecond", "milliseconds"])
        add(UnitDuration.seconds, "s", ["s", "sec", "secs", "second", "seconds"])
        add(UnitDuration.minutes, "min", ["min", "mins", "minute", "minutes"])
        add(UnitDuration.hours, "h", ["h", "hr", "hrs", "hour", "hours"])
        add(day, "days", one: "day", ["d", "day", "days"])
        add(week, "weeks", one: "week", ["wk", "wks", "week", "weeks"])
        // File sizes
        add(UnitInformationStorage.bytes, "B", ["byte", "bytes"])
        add(UnitInformationStorage.bits, "bit", ["bit", "bits"])
        add(UnitInformationStorage.kilobytes, "kB", ["kb", "kilobyte", "kilobytes"])
        add(UnitInformationStorage.megabytes, "MB", ["mb", "megabyte", "megabytes"])
        add(UnitInformationStorage.gigabytes, "GB", ["gb", "gigabyte", "gigabytes"])
        add(UnitInformationStorage.terabytes, "TB", ["tb", "terabyte", "terabytes"])
        add(UnitInformationStorage.petabytes, "PB", ["pb", "petabyte", "petabytes"])
        add(UnitInformationStorage.kibibytes, "KiB", ["kib", "kibibyte", "kibibytes"])
        add(UnitInformationStorage.mebibytes, "MiB", ["mib", "mebibyte", "mebibytes"])
        add(UnitInformationStorage.gibibytes, "GiB", ["gib", "gibibyte", "gibibytes"])
        add(UnitInformationStorage.tebibytes, "TiB", ["tib", "tebibyte", "tebibytes"])
        add(UnitInformationStorage.kilobits, "kbit", ["kbit", "kilobit", "kilobits"])
        add(UnitInformationStorage.megabits, "Mbit", ["mbit", "megabit", "megabits"])
        add(UnitInformationStorage.gigabits, "Gbit", ["gbit", "gigabit", "gigabits"])
        add(UnitInformationStorage.terabits, "Tbit", ["tbit", "terabit", "terabits"])
        // Energy and power
        add(UnitEnergy.joules, "J", ["j", "joule", "joules"])
        add(UnitEnergy.kilojoules, "kJ", ["kj", "kilojoule", "kilojoules"])
        add(UnitEnergy.calories, "cal", ["cal", "calorie", "calories"])
        add(UnitEnergy.kilocalories, "kcal", ["kcal", "kilocalorie", "kilocalories"])
        add(wattHour, "Wh", ["wh", "watt hour", "watt hours", "watt-hour", "watt-hours"])
        add(UnitEnergy.kilowattHours, "kWh", ["kwh", "kilowatt hour", "kilowatt hours", "kilowatt-hour", "kilowatt-hours"])
        add(UnitPower.watts, "W", ["w", "watt", "watts"])
        add(UnitPower.kilowatts, "kW", ["kw", "kilowatt", "kilowatts"])
        add(UnitPower.megawatts, "MW", ["megawatt", "megawatts"])
        add(horsepower, "hp", ["hp", "horsepower"])
        // Pressure
        add(UnitPressure.newtonsPerMetersSquared, "Pa", ["pa", "pascal", "pascals"])
        add(UnitPressure.hectopascals, "hPa", ["hpa", "hectopascal", "hectopascals"])
        add(UnitPressure.kilopascals, "kPa", ["kpa", "kilopascal", "kilopascals"])
        add(UnitPressure.bars, "bar", ["bar", "bars"])
        add(UnitPressure.millibars, "mbar", ["mbar", "millibar", "millibars"])
        add(psi, "psi", ["psi"])
        add(atmosphere, "atm", ["atm", "atmosphere", "atmospheres"])
        add(UnitPressure.millimetersOfMercury, "mmHg", ["mmhg"])
        add(UnitPressure.inchesOfMercury, "inHg", ["inhg"])
        // Angles
        add(UnitAngle.degrees, "°", glued: true, ["°", "º", "deg", "degree", "degrees"])
        add(UnitAngle.radians, "rad", ["rad", "radian", "radians"])
        add(UnitAngle.gradians, "gon", ["grad", "gon", "gradian", "gradians"])
        // Fuel use
        add(milesPerGallon, "mpg", ["mpg", "miles per gallon"])
        add(UnitFuelEfficiency.litersPer100Kilometers, "L/100 km", ["l/100km", "l/100 km", "liters per 100 km",
                                                                    "litres per 100 km"])
        return table
    }()
}
