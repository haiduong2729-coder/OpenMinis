import Foundation

/// Bộ parse SSE tăng dần (incremental), dùng cho cả 3 wire protocol.
///
/// Đặc tả SSE: mỗi event kết thúc bằng một dòng trống; nhiều dòng `data:` trong
/// cùng một event được nối bằng `\n`; dòng bắt đầu bằng `:` là comment (keep-alive);
/// `[DONE]` là sentinel của OpenAI.
public struct SSEParser: Sendable {

    public struct Event: Sendable, Equatable {
        public var event: String?
        public var data: String
        public var id: String?
    }

    private var buffer = ""
    private var currentDataLines: [String] = []
    private var currentEvent: String?
    private var currentID: String?

    public init() {}

    /// Nạp thêm byte, trả về các event đã hoàn chỉnh.
    public mutating func consume(_ chunk: String) -> [Event] {
        buffer.append(chunk)
        var events: [Event] = []

        while let range = buffer.rangeOfCharacter(from: .newlines) {
            let line = String(buffer[buffer.startIndex..<range.lowerBound])
            buffer.removeSubrange(buffer.startIndex..<range.upperBound)

            if line.isEmpty {
                if !currentDataLines.isEmpty {
                    events.append(Event(event: currentEvent,
                                        data: currentDataLines.joined(separator: "\n"),
                                        id: currentID))
                }
                currentDataLines.removeAll()
                currentEvent = nil
                currentID = nil
                continue
            }
            if line.hasPrefix(":") { continue }          // comment / keep-alive

            guard let colon = line.firstIndex(of: ":") else { continue }
            let field = String(line[line.startIndex..<colon])
            var value = String(line[line.index(after: colon)...])
            if value.hasPrefix(" ") { value.removeFirst() }

            switch field {
            case "data":  currentDataLines.append(value)
            case "event": currentEvent = value
            case "id":    currentID = value
            default:      break                           // retry, v.v. — bỏ qua
            }
        }
        return events
    }

    /// Kết thúc stream: đẩy nốt event còn treo (server không gửi dòng trống cuối).
    public mutating func finish() -> [Event] {
        var events: [Event] = []
        if !buffer.isEmpty {
            // Dòng cuối không có newline.
            if buffer.hasPrefix("data:") {
                var value = String(buffer.dropFirst(5))
                if value.hasPrefix(" ") { value.removeFirst() }
                currentDataLines.append(value)
            }
            buffer = ""
        }
        if !currentDataLines.isEmpty {
            events.append(Event(event: currentEvent,
                                data: currentDataLines.joined(separator: "\n"),
                                id: currentID))
            currentDataLines.removeAll()
        }
        return events
    }
}

/// Ghép các delta tool-call của OpenAI (index-based) thành tool call hoàn chỉnh.
struct ToolCallAccumulator {
    private struct Partial {
        var id: String = ""
        var name: String = ""
        var arguments: String = ""
    }
    private var partials: [Int: Partial] = [:]

    mutating func apply(index: Int, id: String?, name: String?, argumentsFragment: String?) {
        var partial = partials[index] ?? Partial()
        if let id, !id.isEmpty { partial.id = id }
        if let name, !name.isEmpty { partial.name = name }
        if let argumentsFragment { partial.arguments += argumentsFragment }
        partials[index] = partial
    }

    func build() -> [OpenCodeToolCall] {
        partials.sorted { $0.key < $1.key }.compactMap { _, partial in
            guard !partial.name.isEmpty else { return nil }
            let id = partial.id.isEmpty ? OpenCodeIdentifier.ascending() : partial.id
            let args = partial.arguments.isEmpty ? "{}" : partial.arguments
            return OpenCodeToolCall(id: id, name: partial.name, argumentsJSON: args)
        }
    }
}
