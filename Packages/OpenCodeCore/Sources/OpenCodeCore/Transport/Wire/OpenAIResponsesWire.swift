import Foundation

/// OpenAI Responses API (`POST /responses`, SSE).
public struct OpenAIResponsesWire: WireProtocolAdapter {
    public init() {}

    public var path: String { "/responses" }

    public func protocolHeaders() -> [String: String] {
        ["Content-Type": "application/json", "Accept": "text/event-stream"]
    }

    public func makeBody(_ request: WireRequest) throws -> Data {
        var body: [String: Any] = [
            "model": request.model,
            "stream": request.stream,
        ]
        if !request.quirks.stripStore { body["store"] = false }
        if !request.quirks.stripPromptCacheKey, let affinity = request.affinity {
            body["prompt_cache_key"] = affinity
        }
        body["max_output_tokens"] = request.maxTokens
        if let temperature = request.temperature { body["temperature"] = temperature }
        if let system = request.system, !system.isEmpty { body["instructions"] = system }

        var input: [[String: Any]] = []
        for message in request.messages {
            input.append(contentsOf: encode(message))
        }
        body["input"] = input

        if !request.tools.isEmpty {
            body["tools"] = request.tools.map { tool in
                [
                    "type": "function",
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": tool.schema.jsonObject,
                ] as [String: Any]
            }
            if !request.quirks.stripParallelToolCalls {
                body["parallel_tool_calls"] = true
            }
        }
        return try WireJSON.data(body)
    }

    private func encode(_ message: OpenCodeMessage) -> [[String: Any]] {
        switch message.role {
        case .system:
            return [["role": "system", "content": WireText.flatten(message)]]

        case .user:
            var content: [[String: Any]] = []
            let text = message.plainText
            if !text.isEmpty { content.append(["type": "input_text", "text": text]) }
            for part in message.parts {
                if case .imageBase64(let mime, let base64) = part {
                    content.append(["type": "input_image",
                                    "image_url": "data:\(mime);base64,\(base64)"])
                }
            }
            let payload: Any = content.isEmpty ? text : content
            return [["role": "user", "content": payload]]

        case .assistant:
            var items: [[String: Any]] = []
            let text = message.plainText
            if !text.isEmpty {
                items.append(["role": "assistant",
                              "content": [["type": "output_text", "text": text]]])
            }
            for call in message.toolCalls {
                items.append([
                    "type": "function_call",
                    "call_id": call.id,
                    "name": call.name,
                    "arguments": call.arguments,
                ])
            }
            return items

        case .tool:
            return message.parts.compactMap { part -> [String: Any]? in
                guard case .toolResult(let callID, let content, _) = part else { return nil }
                return ["type": "function_call_output", "call_id": callID, "output": content]
            }
        }
    }

    public func makeDecoder() -> any WireStreamDecoder { OpenAIResponsesDecoder() }
}

/// Giải event của Responses API. Tool call được ghép theo `item_id`
/// (delta chỉ mang `item_id` + `delta`, tên hàm đến từ `response.output_item.added`).
public final class OpenAIResponsesDecoder: WireStreamDecoder {
    private struct PendingCall {
        var callID: String
        var name: String
        var arguments: String
    }
    private var pending: [String: PendingCall] = [:]
    private var order: [String] = []
    private var finished = false

    public func decode(_ event: SSEParser.Event) -> [OpenCodeStreamEvent] {
        let payload = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty, payload != "[DONE]" else {
            return payload == "[DONE]" ? finish() : []
        }
        guard let object = WireJSON.object(payload) else { return [] }
        let type = (object["type"] as? String) ?? event.event ?? ""

        switch type {
        case "response.output_text.delta":
            if let delta = object["delta"] as? String, !delta.isEmpty { return [.textDelta(delta)] }

        case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
            if let delta = object["delta"] as? String, !delta.isEmpty { return [.reasoningDelta(delta)] }

        case "response.output_item.added":
            if let item = object["item"] as? [String: Any],
               (item["type"] as? String) == "function_call",
               let itemID = item["id"] as? String {
                let callID = (item["call_id"] as? String) ?? itemID
                let name = (item["name"] as? String) ?? ""
                pending[itemID] = PendingCall(callID: callID, name: name,
                                              arguments: (item["arguments"] as? String) ?? "")
                order.append(itemID)
            }

        case "response.function_call_arguments.delta":
            if let itemID = object["item_id"] as? String,
               let delta = object["delta"] as? String {
                pending[itemID, default: PendingCall(callID: itemID, name: "", arguments: "")]
                    .arguments += delta
            }

        case "response.function_call_arguments.done":
            if let itemID = object["item_id"] as? String,
               let arguments = object["arguments"] as? String {
                pending[itemID, default: PendingCall(callID: itemID, name: "", arguments: "")]
                    .arguments = arguments
            }

        case "response.completed", "response.done":
            var out: [OpenCodeStreamEvent] = []
            if let response = object["response"] as? [String: Any],
               let usage = response["usage"] as? [String: Any] {
                out.append(.usage(TokenUsage(
                    inputTokens: usage["input_tokens"] as? Int ?? 0,
                    outputTokens: usage["output_tokens"] as? Int ?? 0,
                    cachedInputTokens: (usage["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0,
                    reasoningTokens: (usage["output_tokens_details"] as? [String: Any])?["reasoning_tokens"] as? Int ?? 0
                )))
            }
            out.append(contentsOf: flushCalls())
            out.append(.done(finishReason: "stop"))
            finished = true
            return out

        case "response.failed", "error":
            let message = ((object["response"] as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
                ?? (object["message"] as? String)
                ?? "responses stream failed"
            finished = true
            return [.done(finishReason: "error: \(message)")]

        default:
            break
        }
        return []
    }

    private func flushCalls() -> [OpenCodeStreamEvent] {
        defer { pending.removeAll(); order.removeAll() }
        return order.compactMap { itemID in
            guard let call = pending[itemID], !call.name.isEmpty else { return nil }
            return .toolCall(OpenCodeToolCall(id: call.callID,
                                              name: call.name,
                                              argumentsJSON: call.arguments.isEmpty ? "{}" : call.arguments))
        }
    }

    public func finish() -> [OpenCodeStreamEvent] {
        guard !finished else { return [] }
        finished = true
        var out = flushCalls()
        out.append(.done(finishReason: nil))
        return out
    }
}
