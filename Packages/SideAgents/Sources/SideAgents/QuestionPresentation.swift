import Foundation

/// An agent asking the user something (ACP `elicitation/create`, form mode): Claude Code's
/// AskUserQuestion, which claude-agent-acp sends as a form, or an MCP server's form. Its
/// fields, and once settled, how it was settled.
///
/// Claude Code's form, for each question `n`: `question_n`, a pick (`oneOf`) or several picks
/// (an array of `anyOf`), titled with the question's short header; then `question_n_custom`, a
/// free-text "Other" box. Nothing is required: skipping is an answer too.
public struct QuestionPresentation: Equatable {
    public struct Option: Equatable {
        /// What's sent back when it's picked.
        public let value: String
        public let title: String
        public let detail: String?
        public init(value: String, title: String, detail: String? = nil) {
            self.value = value
            self.title = title
            self.detail = detail
        }
    }

    public enum Kind: Equatable {
        case pick([Option])
        case picks([Option])
        case text
    }

    public struct Field: Equatable {
        public let key: String
        public let title: String?
        /// The question itself, when the form holds more than one (one question is the message).
        public let prompt: String?
        public let kind: Kind
        public let required: Bool
        public init(key: String, title: String?, prompt: String?, kind: Kind, required: Bool = false) {
            self.key = key
            self.title = title
            self.prompt = prompt
            self.kind = kind
            self.required = required
        }
    }

    public enum Outcome: Equatable {
        /// What was answered, as one line ("Postgres", "Auth: OAuth · Store: Redis").
        case answered(String)
        case skipped
        /// The agent took the question back (it moved on, or its turn ended).
        case withdrawn
        /// Stopped before it was answered.
        case cancelled
    }

    public let message: String
    public let fields: [Field]
    public var outcome: Outcome?

    public init(message: String, fields: [Field], outcome: Outcome? = nil) {
        self.message = message
        self.fields = fields
        self.outcome = outcome
    }

    /// The form a requested schema describes, or nil for one Side can't show (a number, a
    /// yes/no, a nested object).
    public init?(message: String, schema: [String: Any]) {
        guard let properties = schema["properties"] as? [String: [String: Any]], !properties.isEmpty else { return nil }
        let required = Set(schema["required"] as? [String] ?? [])
        // A JSON object has no order once parsed: by key, numbers as numbers, which is the
        // order Claude Code writes them in (question_2 before question_10, each before its _custom).
        let keys = properties.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var fields: [Field] = []
        for key in keys {
            guard let property = properties[key], let kind = Self.kind(property) else { return nil }
            fields.append(Field(key: key, title: property["title"] as? String, prompt: property["description"] as? String,
                                kind: kind, required: required.contains(key)))
        }
        self.init(message: message, fields: fields)
    }

    private static func kind(_ property: [String: Any]) -> Kind? {
        switch property["type"] as? String {
        case "string":
            let options = Self.options(property)
            return options.isEmpty ? .text : .pick(options)
        case "array":
            let options = (property["items"] as? [String: Any]).map(Self.options) ?? []
            return options.isEmpty ? nil : .picks(options)
        default:
            return nil
        }
    }

    /// `oneOf` / `anyOf` of `{const, title, description}`, or a plain `enum` of strings.
    private static func options(_ schema: [String: Any]) -> [Option] {
        if let titled = (schema["oneOf"] ?? schema["anyOf"]) as? [[String: Any]] {
            return titled.compactMap { option in
                guard let value = option["const"] as? String else { return nil }
                return Option(value: value, title: option["title"] as? String ?? value, detail: option["description"] as? String)
            }
        }
        return (schema["enum"] as? [String] ?? []).map { Option(value: $0, title: $0) }
    }

    /// The text box that goes with a pick: Claude Code's "Other" for question `n` is `n_custom`.
    public func companion(of field: Field) -> Field? {
        fields.first { $0.key == field.key + "_custom" && $0.kind == .text }
    }

    /// Whether a field is another's companion, shown with it rather than on its own.
    public func isCompanion(_ field: Field) -> Bool {
        field.key.hasSuffix("_custom") && fields.contains { $0.key + "_custom" == field.key && $0.kind != .text }
    }

    /// The answers as kept: one question's answer alone ("Postgres"); several, a line each of
    /// the question and its answer, a tab between (`answeredPairs` reads them back). The question
    /// itself, not its short title: "Database" says less than "Which database should it use?".
    public func summary(of content: [String: Any]) -> String {
        let shown = fields.filter { !isCompanion($0) }
        let parts = shown.compactMap { field -> String? in
            var values: [String] = []
            switch content[field.key] {
            case let text as String where !text.trimmingCharacters(in: .whitespaces).isEmpty: values.append(text)
            case let picks as [String]: values += picks
            default: break
            }
            if let other = companion(of: field), let text = content[other.key] as? String, !text.trimmingCharacters(in: .whitespaces).isEmpty {
                values.append(text.trimmingCharacters(in: .whitespaces))
            }
            guard !values.isEmpty else { return nil }
            let answer = values.joined(separator: ", ")
            let asked = (field.prompt ?? field.title ?? field.key).replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
            return shown.count > 1 ? "\(asked)\t\(answer)" : answer
        }
        return parts.isEmpty ? "No answer" : parts.joined(separator: "\n")
    }

    /// A kept answer of several questions, as (question, answer) pairs; nil for one question's.
    public static func answeredPairs(_ summary: String) -> [(question: String, answer: String)]? {
        guard summary.contains("\t") else { return nil }
        return summary.split(separator: "\n").map { line in
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            return (parts[0], parts.count > 1 ? parts[1] : "")
        }
    }

    /// The card's settled line: the answer ("Postgres"), "Skipped", …
    public var outcomeText: String? {
        switch outcome {
        case .answered(let summary): return summary
        case .skipped: return "Skipped"
        case .withdrawn: return "Withdrawn"
        case .cancelled: return "Cancelled"
        case nil: return nil
        }
    }
}
