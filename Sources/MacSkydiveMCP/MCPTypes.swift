import Foundation

/// Dynamic JSON value for clean MCP JSON-RPC 2.0 serialization without external dependencies.
enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let a = try? container.decode([JSONValue].self) {
            self = .array(a)
        } else if let o = try? container.decode([String: JSONValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .string(let s): try container.encode(s)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let i): return Int(i)
        case .double(let d): return Int(d)
        default: return nil
        }
    }

    var uint64Value: UInt64? {
        switch self {
        case .int(let i) where i >= 0: return UInt64(i)
        case .double(let d) where d >= 0: return UInt64(d)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    func toCompactJSONString() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}

struct MCPToolDefinition {
    let name: String
    let description: String
    let inputSchema: JSONValue

    func toJSON() -> JSONValue {
        .object([
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema
        ])
    }
}

struct MCPToolResult {
    let content: [JSONValue]
    let isError: Bool

    static func text(_ obj: JSONValue, isError: Bool = false) -> MCPToolResult {
        MCPToolResult(
            content: [.object(["type": .string("text"), "text": .string(obj.toCompactJSONString())])],
            isError: isError
        )
    }

    static func textWithImage(metadata: JSONValue, base64Image: String, mimeType: String, isError: Bool = false) -> MCPToolResult {
        MCPToolResult(
            content: [
                .object(["type": .string("text"), "text": .string(metadata.toCompactJSONString())]),
                .object(["type": .string("image"), "data": .string(base64Image), "mimeType": .string(mimeType)])
            ],
            isError: isError
        )
    }

    static func error(_ message: String, code: String? = nil, extra: [String: JSONValue] = [:]) -> MCPToolResult {
        var obj = extra
        obj["ok"] = .bool(false)
        obj["error"] = .string(message)
        if let code { obj["code"] = .string(code) }
        return .text(.object(obj), isError: true)
    }
}

enum Logger {
    private static let lock = NSLock()
    static func info(_ msg: String) {
        write("INFO", msg)
    }
    static func warn(_ msg: String) {
        write("WARN", msg)
    }
    static func error(_ msg: String) {
        write("ERROR", msg)
    }
    private static func write(_ level: String, _ msg: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = "[mac-skydive-mcp][\(level)] \(msg)\n"
        if let data = line.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}
