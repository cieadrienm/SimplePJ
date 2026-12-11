import Foundation

public final class SimplePJMCPServer {
    let transport: Transport
    let apiBase: String
    let version: String

    public init(transport: @escaping Transport, apiBase: String = "http://127.0.0.1:17930", version: String = "1.2.1") {
        self.transport = transport
        self.apiBase = apiBase
        self.version = version
    }

    public func run() {
        while let line = readLine(strippingNewline: true) {
            if let response = handle(line: line) { Self.write(response) }
        }
    }

    static func write(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    public func handle(line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let message = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] else {
            return encode(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "parse error"]])
        }
        guard let method = message["method"] as? String else { return nil }
        guard let id = message["id"] else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]

        var result: [String: Any]?
        var failure: (code: Int, message: String)?

        switch method {
        case "initialize":
            result = [
                "protocolVersion": params["protocolVersion"] as? String ?? "2024-11-05",
                "capabilities": ["tools": [:] as [String: Any]],
                "serverInfo": ["name": "simplepj", "version": version],
                "instructions": "Controls the SimplePJ macOS PJLink video projector controller (Class 1 & Class 2, shutters/blackout, power, inputs, freeze, #tag stage groups, network discovery, 4-projector stage simulator, OSC). Call simplepj_state or simplepj_projectors first; trigger shutters with simplepj_shutter; switch inputs with simplepj_input; inspect visually with simplepj_snapshot.",
            ]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": simplePJToolDefinitions]
        case "tools/call":
            let name = params["name"] as? String ?? ""
            guard simplePJToolDefinitions.contains(where: { $0["name"] as? String == name }) else {
                failure = (-32602, "unknown tool: \(name)")
                break
            }
            do {
                result = try callTool(name, params["arguments"] as? [String: Any] ?? [:])
            } catch {
                result = ["content": [["type": "text", "text": "\(error)"]], "isError": true]
            }
        default:
            failure = (-32601, "method not found: \(method)")
        }

        if let result { return encode(["jsonrpc": "2.0", "id": id, "result": result]) }
        let f = failure ?? (-32601, "method not found: \(method)")
        return encode(["jsonrpc": "2.0", "id": id, "error": ["code": f.code, "message": f.message]])
    }

    func encode(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func textResult(_ response: APIResponse) -> [String: Any] {
        ["content": [["type": "text", "text": String(decoding: response.data, as: UTF8.self)]], "isError": response.status >= 400]
    }

    func imageResult(_ response: APIResponse, caption: String) -> [String: Any] {
        guard response.status == 200, !response.contentType.lowercased().contains("json") else { return textResult(response) }
        let mime = response.contentType.lowercased().hasPrefix("image/") ? String(response.contentType.split(separator: ";")[0]) : "image/png"
        return [
            "content": [
                ["type": "image", "data": response.data.base64EncodedString(), "mimeType": mime],
                ["type": "text", "text": caption],
            ]
        ]
    }

    func json(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }

    func call(_ method: String, _ path: String, body: Any? = nil) throws -> APIResponse {
        try transport(method, "/v1" + path, try body.map(json))
    }

    func callTool(_ name: String, _ args: [String: Any]) throws -> [String: Any] {
        switch name {
        case "simplepj_state":
            return textResult(try call("GET", "/state"))
        case "simplepj_projectors":
            return textResult(try call("GET", "/projectors"))
        case "simplepj_help":
            return textResult(try call("GET", "/help"))
        case "simplepj_shutter":
            return textResult(try call("POST", "/shutter", body: args))
        case "simplepj_power":
            return textResult(try call("POST", "/power", body: args))
        case "simplepj_input":
            return textResult(try call("POST", "/input", body: args))
        case "simplepj_freeze":
            return textResult(try call("POST", "/freeze", body: args))
        case "simplepj_pattern":
            return textResult(try call("POST", "/pattern", body: args))
        case "simplepj_lens":
            return textResult(try call("POST", "/lens", body: args))
        case "simplepj_discover":
            return textResult(try call("POST", "/discover", body: args))
        case "simplepj_add_projector":
            return textResult(try call("POST", "/projectors", body: args))
        case "simplepj_command":
            return textResult(try call("POST", "/command", body: args))
        case "simplepj_snapshot":
            let view = (args["view"] as? String) ?? ""
            let encodedView = view.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? view
            let suffix = encodedView.isEmpty ? "" : "?view=\(encodedView)"
            let response = try call("GET", "/snapshot.png" + suffix)
            return imageResult(response, caption: "Snapshot of the SimplePJ window.")
        default:
            throw ProxyError.badArguments("unknown tool \(name)")
        }
    }
}
