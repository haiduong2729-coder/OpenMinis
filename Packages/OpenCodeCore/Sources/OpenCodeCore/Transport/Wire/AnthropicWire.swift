import Foundation

/// Anthropic Messages API (`POST /v1/messages`, SSE).
///
/// Header `anthropic-version: 2023-06-01` đối chiếu
/// `packages/ai/src/protocols/anthropic-messages.ts:1575` (`VERSION_HEADER`).
/// Prompt caching bật bằng `cache_control: {"type":"ephemeral"}` trên system block
/// cuối và tool cuối — đúng cách upstream đánh dấu cache.
public struct AnthropicWire: WireProtocolAdapter {
    public init() {}

    public var path: String { "/v1/messages" }

    public func protocolHeaders() -> [String: String] {
        [
            "Content-Type": "application/json",
            "Accept": "text/event-stream",
            "anthropic-version": "2023-06-01",
        ]
    }

    public func makeBody(_ request: WireRequest) throws -> Data {
        var body: [String: Any] = [
            "model": request.model,
            "max_tokens": request.maxTokens,
            "stream": request.stream,
        ]
        if let temperature = request.temperature { body["temperature"] = temperature }

        if let system = request.system, !system.isEmpty {
            body["system"] = [[
                "type": "text",
                "text": system,
                "cache_control": ["type": "ephemeral"],
            ] as [String: Any]]
        }

        var messages: [[String: Any]] = []
        for message in request.messages where message.role != .system {
            guard let encoded = encode(message) else { continue }
            // Anthropic bắt buộc xen kẽ user/assistant; gộp 2 message cùng role liền nhau.
            if var last = messages.last, (last["role"] as? String) == (encoded["role"] as? String) {
                var lastContent = last["content"] as? [[String: Any]] ?? []
                lastContent.append(contentsOf: encoded["content"] as? [[String: Any]] ?? [])
                last["content"] = lastContent
                messages[messages.count - 1] = last
            } else {
                messages.append(encoded)
            }
        }
        body["messages"] = messages

        if !request.tools.isEmpty {
            var tools: [[String: Any]] = request.tools.map { tool in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "input_schema": tool.schema.jsonObject,
                ] as [String: Any]
            }
            // Cache breakpoint ở tool cuối: giữ prefix tool ổn định giữa các turn.
            tools[tools.count - 1]["cache_control"] = ["type": "ephemeral"]
            body["tools"] = tools
        }
        return try WireJSON.data(body)
    }

    private func encode(_ message: OpenCodeMessage) -> [String: Any]? {
        var content: [[String: Any]] = []
        for part in message.parts {
            switch part {
            case .text(let value):
                content.append(["type": "text", "text": value])
            case .reasoning(let value):
                // Thinking block chỉ gửi lại khi có signature; an toàn nhất là bỏ.
                _ = value
            case .imageBase64(let mime, let base64):
                content.append([
                    "type": "image",
                    "source": ["type": "base64", "media_type": mime, "data": base64],
                ])
            case .toolCall(let id, let name, let argumentsJSON):
                let input = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) ?? [:]
                content.append(["type": "tool_use", "id": id, "name": name, "input": input])
            case .toolResult(let callID, let text, let isError):
                content.append([
                    "type": "tool_result",
                    "tool_use_id": callID,
                    "content": text,
                    "is_error": isError,
                ])
            }
        }
        guard !content.isEmpty else { return nil }
        return ["role": message.role == .assistant ? "assistant" : "user", "content": content]
    }

    public func makeDecoder() -> any WireStreamDecoder { AnthropicDecoder() }
}

/// Giải event của Messages API.
public final class AnthropicDecoder: WireStreamDecoder {
    private struct Block {
        var type: String
        var toolID: String?
        var toolName: String?
        var json: String = ""
    }
    private var blocks: [Int: Block] = [:]
    private var usage = TokenUsage()
    private var finished = false

    public func decode(_ event: SSEParser.Event) -> [OpenCodeStreamEvent] {
        let payload = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty else { return [] }
        if payload == "[DONE]" { return finish() }
        guard let object = WireJSON.object(payload) else { return [] }
        let type = (object["type"] as? String) ?? event.event ?? ""

        switch type {
        case "message_start":
            if let message = object["message"] as? [String: Any],
               let raw = message["usage"] as? [String: Any] {
                usage.inputTokens = raw["input_tokens"] as? Int ?? 0
                usage.cachedInputTokens =
                    (raw["cache_read_input_tokens"] as? Int ?? 0)
                    + (raw["cache_creation_input_tokens"] as? Int ?? 0)
            }
            return []

        case "content_block_start":
            let index = object["index"] as? Int ?? 0
            guard let block = object["content_block"] as? [String: Any] else { return [] }
            let blockType = (block["type"] as? String) ?? "text"
            blocks[index] = Block(type: blockType,
                                  toolID: block["id"] as? String,
                                  toolName: block["name"] as? String)
            return []

        case "content_block_delta":
            let index = object["index"] as? Int ?? 0
            guard let delta = object["delta"] as? [String: Any] else { return [] }
            let deltaType = (delta["type"] as? String) ?? ""
            switch deltaType {
            case "text_delta":
                if let text = delta["text"] as? String, !text.isEmpty { return [.textDelta(text)] }
            case "thinking_delta":
                if let text = delta["thinking"] as? String, !text.isEmpty { return [.reasoningDelta(text)] }
            case "input_json_delta":
                if let partial = delta["partial_json"] as? String {
                    blocks[index]?.json += partial
                }
            default:
                break
            }
            return []

        case "content_block_stop":
            let index = object["index"] as? Int ?? 0
            guard let block = blocks[index], block.type == "tool_use" else { return [] }
            let arguments = block.json.isEmpty ? "{}" : block.json
            let call = OpenCodeToolCall(id: block.toolID ?? OpenCodeIdentifier.ascending(),
                                        name: block.toolName ?? "",
                                        argumentsJSON: arguments)
            blocks[index] = nil
            return call.name.isEmpty ? [] : [.toolCall(call)]

        case "message_delta":
            if let raw = object["usage"] as? [String: Any] {
                usage.outputTokens = raw["output_tokens"] as? Int ?? usage.outputTokens
            }
            return []

        case "message_stop":
            finished = true
            return [.usage(usage), .done(finishReason: "stop")]

        case "error":
            let message = (object["error"] as? [String: Any])?["message"] as? String ?? "anthropic error"
            finished = true
            return [.done(finishReason: "error: \(message)")]

        default:
            return []
        }
    }

    public func finish() -> [OpenCodeStreamEvent] {
        guard !finished else { return [] }
        finished = true
        var out: [OpenCodeStreamEvent] = []
        if usage.inputTokens > 0 || usage.outputTokens > 0 { out.append(.usage(usage)) }
        out.append(.done(finishReason: nil))
        return out
    }
}
