import Foundation

/// Yêu cầu đã chuẩn hoá, đưa cho từng wire adapter hạ xuống JSON riêng.
public struct WireRequest: Sendable {
    public var model: String
    public var system: String?
    public var messages: [OpenCodeMessage]
    public var tools: [OpenCodeToolDefinition]
    public var maxTokens: Int
    public var temperature: Double?
    public var stream: Bool
    public var quirks: ProviderQuirks
    /// Dùng cho `prompt_cache_key` / affinity body field nếu provider nhận.
    public var affinity: String?

    public init(model: String, system: String? = nil, messages: [OpenCodeMessage],
                tools: [OpenCodeToolDefinition] = [], maxTokens: Int = 8192,
                temperature: Double? = nil, stream: Bool = true,
                quirks: ProviderQuirks = .default, affinity: String? = nil) {
        self.model = model
        self.system = system
        self.messages = messages
        self.tools = tools
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.stream = stream
        self.quirks = quirks
        self.affinity = affinity
    }
}

/// Một wire protocol: biết đường dẫn, biết dựng body, biết giải event.
public protocol WireProtocolAdapter: Sendable {
    /// Đường dẫn tương đối nối vào `baseURL` (baseURL đã có thể chứa `/v1`).
    var path: String { get }
    func makeBody(_ request: WireRequest) throws -> Data
    func makeDecoder() -> any WireStreamDecoder
    /// Header riêng của protocol (ngoài bộ header OpenCode).
    func protocolHeaders() -> [String: String]
}

/// Giải event SSE thành sự kiện chuẩn.
public protocol WireStreamDecoder: AnyObject {
    func decode(_ event: SSEParser.Event) -> [OpenCodeStreamEvent]
    func finish() -> [OpenCodeStreamEvent]
}

// MARK: - Shared helpers

enum WireJSON {
    static func data(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [])
    }

    static func object(_ data: String) -> [String: Any]? {
        guard let raw = data.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
    }

    /// Ghép baseURL + path mà không tạo `//`.
    static func join(baseURL: String, path: String) -> String {
        var base = baseURL
        while base.hasSuffix("/") { base.removeLast() }
        let suffix = path.hasPrefix("/") ? path : "/" + path
        return base + suffix
    }
}

/// Chuyển `OpenCodeMessage` sang dạng text thuần khi provider không nhận block.
enum WireText {
    static func flatten(_ message: OpenCodeMessage) -> String {
        message.parts.compactMap { part -> String? in
            switch part {
            case .text(let value): return value
            case .reasoning(let value): return value
            case .toolResult(_, let content, _): return content
            case .toolCall(_, let name, let args): return "[tool \(name)] \(args)"
            case .imageBase64: return "[image]"
            }
        }.joined(separator: "\n")
    }
}
