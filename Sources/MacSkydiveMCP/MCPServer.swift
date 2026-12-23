import Foundation

enum MacSkydiveMetadata {
    static let name = "mac-skydive-mcp"
    static let version = "0.2.0"
    static let startedAtISO8601: String = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        return fmt.string(from: Date())
    }()
}

/// Stdio JSON-RPC 2.0 MCP Server (supports newline-delimited JSON per MCP stdio spec).
final class MCPServer {
    private let serverName = MacSkydiveMetadata.name
    private let serverVersion = MacSkydiveMetadata.version
    private let protocolVersion = "2024-11-05"
    private let router: ToolRouter
    private let writeLock = NSLock()

    init(router: ToolRouter) {
        self.router = router
    }

    func runLoop() {
        Logger.info("\(serverName) v\(serverVersion) started on stdio")
        let stdin = FileHandle.standardInput
        var buffer = Data()

        while true {
            let chunk = stdin.availableData
            if chunk.isEmpty {
                Logger.info("stdin closed, shutting down")
                break
            }
            buffer.append(chunk)

            while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<newlineIndex)
                buffer.removeSubrange(buffer.startIndex...newlineIndex)
                let trimmed = lineData.filter { $0 != 0x0D }
                if trimmed.isEmpty { continue }
                handleLine(trimmed)
            }
        }
    }

    private func handleLine(_ data: Data) {
        let decoder = JSONDecoder()
        guard let root = try? decoder.decode(JSONValue.self, from: data),
              case .object(let req) = root else {
            sendError(id: .null, code: -32700, message: "Parse error: invalid JSON")
            return
        }

        let id = req["id"]
        guard let method = req["method"]?.stringValue else {
            if let id {
                sendError(id: id, code: -32600, message: "Invalid Request: missing method")
            }
            return
        }

        let params = req["params"]?.objectValue ?? [:]

        // Notifications have no id and expect no response.
        if id == nil {
            if method == "notifications/initialized" || method == "notifications/cancelled" {
                Logger.info("Received notification: \(method)")
            }
            return
        }

        let requestID = id!

        switch method {
        case "initialize":
            let clientVersion = params["protocolVersion"]?.stringValue ?? protocolVersion
            let negotiatedVersion = clientVersion.isEmpty ? protocolVersion : clientVersion
            let result: JSONValue = .object([
                "protocolVersion": .string(negotiatedVersion),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)])
                ]),
                "serverInfo": .object([
                    "name": .string(serverName),
                    "version": .string(serverVersion)
                ])
            ])
            sendResult(id: requestID, result: result)

        case "ping":
            sendResult(id: requestID, result: .object([:]))

        case "tools/list":
            let tools = router.toolDefinitions().map { $0.toJSON() }
            sendResult(id: requestID, result: .object(["tools": .array(tools)]))

        case "tools/call":
            guard let name = params["name"]?.stringValue else {
                sendError(id: requestID, code: -32602, message: "Missing tool name")
                return
            }
            let args = params["arguments"]?.objectValue ?? [:]
            let result = router.callTool(name: name, arguments: args)
            sendResult(
                id: requestID,
                result: .object([
                    "content": .array(result.content),
                    "isError": .bool(result.isError)
                ])
            )

        default:
            sendError(id: requestID, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func sendResult(id: JSONValue, result: JSONValue) {
        let response: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result
        ])
        writeMessage(response)
    }

    private func sendError(id: JSONValue, code: Int64, message: String) {
        let response: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .int(code),
                "message": .string(message)
            ])
        ])
        writeMessage(response)
    }

    private func writeMessage(_ value: JSONValue) {
        let line = value.toCompactJSONString() + "\n"
        guard let data = line.data(using: .utf8) else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        FileHandle.standardOutput.write(data)
    }
}
