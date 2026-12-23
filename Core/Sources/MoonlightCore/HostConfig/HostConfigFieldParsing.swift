import Foundation

/// Turns what the user typed into the JSON value a key's type wants, or into
/// a sentence saying what is wrong with it. Runs at Apply, not per keystroke:
/// edits stage freely and only a valid dirty set goes out.
public enum HostConfigParsedField: Sendable, Hashable {
    case value(HostConfigJSON)
    /// A sentence saying what is wrong and what the field takes instead.
    case invalid(String)
}

public enum HostConfigFieldParsing {
    /// Empty text asks for the default: the host treats JSON null and empty
    /// string as "remove the key", and removing is how a row resets.
    public static func parse(_ text: String,
                             for key: HostConfigKey) -> HostConfigParsedField {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .value(.null)
        }
        switch key.type {
        case .bool:
            switch trimmed.lowercased() {
            case "true", "on", "enabled": return .value(.bool(true))
            case "false", "off", "disabled": return .value(.bool(false))
            default: return .invalid("Use on or off.")
            }
        case .int:
            guard let value = Int(trimmed) else {
                return .invalid("\(trimmed) is not a whole number.")
            }
            guard key.inRange(Double(value)) else {
                return .invalid(rangeSentence(for: key, rejected: trimmed))
            }
            return .value(.int(value))
        case .double:
            guard let value = Double(trimmed) else {
                return .invalid("\(trimmed) is not a number.")
            }
            guard key.inRange(value) else {
                return .invalid(rangeSentence(for: key, rejected: trimmed))
            }
            return .value(.double(value))
        case .string, .path:
            return .value(.string(text))
        case .choice:
            guard key.values?.contains(trimmed) ?? true else {
                return .invalid("\(trimmed) is not one of: \(key.values?.joined(separator: ", ") ?? "").")
            }
            return .value(.string(trimmed))
        case .dynamicChoice:
            return .value(.string(trimmed))
        case .stringList:
            // The file stores a comma string; the wire wants the list.
            let entries = trimmed.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            return .value(.array(entries.map { .string($0) }))
        case .intMap:
            // A flat from,to list, as the keybindings default shows.
            let numbers = trimmed
                .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            var parsed: [HostConfigJSON] = []
            for entry in numbers where !entry.isEmpty {
                guard let value = Int(entry) else {
                    return .invalid("\(entry) is not a whole number. Write the list as numbers separated by commas, like 16,160,17,162.")
                }
                parsed.append(.int(value))
            }
            guard parsed.count.isMultiple(of: 2) else {
                return .invalid("The list pairs a from code with a to code, so it needs an even count; this one has \(parsed.count).")
            }
            return .value(.array(parsed))
        case .json:
            guard let data = text.data(using: .utf8),
                  let value = try? JSONDecoder().decode(HostConfigJSON.self, from: data) else {
                return .invalid("Not valid JSON.")
            }
            return .value(value)
        case .action:
            // No control types into an action row, so nothing should reach
            // here. Answering plainly beats guessing a value for a key the
            // host stores nothing for.
            return .invalid("This row is a button the host runs, not a value.")
        case .unknown:
            return .invalid("This setting's type is newer than this build of Serval, so it shows read-only.")
        }
    }

    private static func rangeSentence(for key: HostConfigKey, rejected: String) -> String {
        switch (key.lowerBound, key.upperBound) {
        case (let lower?, let upper?):
            return "\(rejected) is outside \(trim(lower)) to \(trim(upper))."
        case (let lower?, nil):
            return "\(rejected) is below \(trim(lower)), the smallest value the host takes."
        case (nil, let upper?):
            return "\(rejected) is above \(trim(upper)), the largest value the host takes."
        case (nil, nil):
            return "\(rejected) is out of range."
        }
    }

    private static func trim(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }
}
