import Foundation

struct ToolError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

struct Parameter {
    let name: String
    let schema: JSON
    var required = false

    static func text(_ name: String, _ about: String, required: Bool = false) -> Parameter {
        Parameter(name: name, schema: ["type": "string", "description": about], required: required)
    }
    static func number(_ name: String, _ about: String) -> Parameter {
        Parameter(name: name, schema: ["type": "integer", "minimum": 0, "description": about])
    }
    static func flag(_ name: String, _ about: String) -> Parameter {
        Parameter(name: name, schema: ["type": "boolean", "description": about])
    }
    static func list(_ name: String, of items: JSON, _ about: String, required: Bool = false) -> Parameter {
        Parameter(name: name, schema: ["type": "array", "items": items, "description": about], required: required)
    }
}

struct Tool {
    let name: String
    let title: String
    let about: String
    let readOnly: Bool
    let parameters: [Parameter]
    let run: (Arguments) async throws -> JSON

    var description: JSON {
        var schema: JSON = ["type": "object", "additionalProperties": false,
                            "properties": Dictionary(uniqueKeysWithValues: parameters.map { ($0.name, $0.schema) })]
        let required = parameters.filter(\.required).map(\.name)
        if !required.isEmpty { schema["required"] = required }
        return ["name": name, "title": title, "description": about, "inputSchema": schema,
                "annotations": ["readOnlyHint": readOnly, "destructiveHint": false, "idempotentHint": readOnly, "openWorldHint": false]]
    }
}

/// Checked access to a call's arguments. Mistakes are explained, not ignored.
struct Arguments {
    private let values: JSON

    init(_ values: JSON, allowed: [Parameter]) throws {
        let values = values.filter { !($0.value is NSNull) }
        let names = allowed.map(\.name)
        if let extra = values.keys.sorted().first(where: { !names.contains($0) }) {
            throw ToolError("Unknown argument “\(extra)”. This tool takes: \(names.joined(separator: ", ")).")
        }
        if let missing = allowed.first(where: { $0.required && values[$0.name] == nil }) {
            throw ToolError("Missing argument “\(missing.name)”.")
        }
        self.values = values
    }

    private func value<T>(_ name: String, _ kind: String, _ convert: (Any) -> T?) throws -> T? {
        guard let raw = values[name] else { return nil }
        guard let value = convert(raw) else { throw ToolError("“\(name)” must be \(kind).") }
        return value
    }
    private static func isBool(_ value: Any) -> Bool { CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() }
    static func integer(_ value: Any) -> Int? { isBool(value) ? nil : value as? Int }

    func text(_ name: String) throws -> String? { try value(name, "text") { $0 as? String } }
    func need(_ name: String) throws -> String {
        guard let text = try text(name), !text.isEmpty else { throw ToolError("“\(name)” can't be empty.") }
        return text
    }
    func flag(_ name: String) throws -> Bool { try value(name, "true or false") { Self.isBool($0) ? $0 as? Bool : nil } ?? false }
    func number(_ name: String, default fallback: Int, max: Int = .max) throws -> Int {
        let number = try value(name, "a whole number, 0 or more") { Self.integer($0).flatMap { $0 >= 0 ? $0 : nil } } ?? fallback
        return min(number, max)
    }
    func numbers(_ name: String) throws -> [Int] {
        try value(name, "a list of whole numbers") { raw in
            guard let list = raw as? [Any] else { return nil }
            let numbers = list.compactMap(Self.integer)
            return numbers.count == list.count ? numbers : nil
        } ?? []
    }
    func texts(_ name: String) throws -> [String] { try value(name, "a list of text") { $0 as? [String] } ?? [] }
    func objects(_ name: String) throws -> [JSON]? { try value(name, "a list of objects") { $0 as? [JSON] } }
}
