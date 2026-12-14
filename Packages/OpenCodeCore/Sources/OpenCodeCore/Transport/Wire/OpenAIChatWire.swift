import Foundation

/// OpenAI Chat Completions (`POST /chat/completions`, SSE).
///
/// Body bám theo `packages/ai/src/protocols/openai-chat.ts:820-836`
/// (`lowerOptions`): `store`, `prompt_cache_key`, `reasoning_effort`,
/// `parallel_tool_calls`… — ở đây chỉ dựng phần engine này thực sự dùng.
public struct OpenAIChatWire: WireProtocolAdapter {
    public init() {}

    public var path: String { "/chat/completions" }

    public func protocolHeaders() -> [String: String] {
        ["Content-Type": "application/json", "Accept": "text/event-stream"]
    }

    public func makeBody(_ request: WireRequest) throws -> Data {
        var body: [String: Any] = [
            "model": request.model,
            "stream": request.stream,
        ]
        if request.quirks.useMaxCompletionTokens {
            body["max_completion_tokens"] = request.maxTokens
        } else {
            body["max_tokens"] = request.maxTokens
        }
        if let temperature = request.temperature { body["temperature"] = temperature }

        // `store: false` — upstream chỉ gửi khi provider hỗ trợ; cờ stripStore để tắt.
        if !request.quirks.stripStore { body["store"] = false }

        // `prompt_cache_key` — strict endpoint (NVIDIA NIM…) trả 400 nếu có field lạ.
        if !request.quirks.stripPromptCacheKey, let affinity = request.affinity {
            body["prompt_cache_key"] = affinity
        }

        var messages: [[String: Any]] = []
        if let system = request.system, !system.isEmpty {
            messages.append(["role": "system", "content": system])
        }
        for message in request.messages {
            messages.append(contentsOf: encode(message))
        }
        body["messages"] = messages

        if !request.tools.isEmpty {
            body["tools"] = request.tools.map { tool in
                [
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": tool.schema.jsonObject,
                    ] as [String: Any],
                ]
            }
            if !request.quirks.stripParallelToolCalls {
                body["parallel_tool_calls"] = true
            }
        }

        if request.stream && !request.quirks.stripStreamUsage {
            body["stream_options"] = ["include_usage": true]
        }

        return try WireJSON.data(body)
    }

    /// Một `OpenCodeMessage` có thể sinh nhiều message OpenAI
    /// (assistant có tool_calls + nhiều message role "tool" cho kết quả).
    private func encode(_ message: OpenCodeMessage) -> [[String: Any]] {
        switch message.role {
        case .system:
            return [["role": "system", "content": WireText.flatten(message)]]

        case .user:
            let images = message.parts.compactMap { part -> [String: Any]? in
                if case .imageBase64(let mime, let base64) = part {
                    return ["type": "image_url",
                            "image_url": ["url": "data:\(mime);base64,\(base64)"]]
                }
                return nil
            }
            if images.isEmpty {
                return [["role": "user", "content": WireText.flatten(message)]]
            }
            var content: [[String: Any]] = []
            let text = message.plainText
            if !text.isEmpty { content.append(["type": "text", "text": text]) }
            content.append(contentsOf: images)
            return [["role": "user", "content": content]]

        case .assistant:
            var dict: [String: Any] = ["role": "assistant"]
            let text = message.plainText
            if !text.isEmpty { dict["content"] = text }

            let calls = message.toolCalls
            if !calls.isEmpty {
                dict["tool_calls"] = calls.map { call in
                    ["id": call.id, "type": "function",
                     "function": ["name": call.name, "arguments": call.arguments]]
                }
            }
            return [dict]

        case .tool:
            return message.parts.compactMap { part -> [String: Any]? in
                guard case .toolResult(let callID, let content, _) = part else { return nil }
                return ["role": "tool", "tool_call_id": callID, "content": content]
            }
        }
    }

    public func makeDecoder() -> any WireStreamDecoder { OpenAIChatDecoder() }
}

/// Giải `chat.completion.chunk`.
public final class OpenAIChatDecoder: WireStreamDecoder {
    private let accumulator = ToolCallAccumulatorHolder()
    private var finished = false
    private var pendingUsage: TokenUsage?

    final class ToolCallAccumulatorHolder {
        var value = ToolCallAccumulator()
    }

    public func decode(_ event: SSEParser.Event) -> [OpenCodeStreamEvent] {
        let payload = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty else { return [] }
        if payload == "[DONE]" {
            finished = true
            var out: [OpenCodeStreamEvent] = []
            if let usage = pendingUsage { out.append(.usage(usage)) }
            out.append(contentsOf: accumulator.value.build().map { .toolCall($0) })
            out.append(.done(finishReason: "stop"))
            return out
        }
        guard let object = WireJSON.object(payload) else { return [] }
        var events: [OpenCodeStreamEvent] = []

        if let usage = object["usage"] as? [String: Any] {
            let parsed = TokenUsage(
                inputTokens: usage["prompt_tokens"] as? Int ?? 0,
                outputTokens: usage["completion_tokens"] as? Int ?? 0,
                cachedInputTokens: (usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0,
                reasoningTokens: (usage["completion_tokens_details"] as? [String: Any])?["reasoning_tokens"] as? Int ?? 0
            )
            if parsed.inputTokens > 0 || parsed.outputTokens > 0 {
                pendingUsage = parsed
            }
        }

        guard let choices = object["choices"] as? [[String: Any]], let choice = choices.first else {
            return events
        }
        let delta = choice["delta"] as? [String: Any] ?? [:]

        if let content = delta["content"] as? String, !content.isEmpty {
            events.append(.textDelta(content))
        }
        if let reasoning = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String),
           !reasoning.isEmpty {
            events.append(.reasoningDelta(reasoning))
        }
        if let calls = delta["tool_calls"] as? [[String: Any]] {
            for call in calls {
                let index = call["index"] as? Int ?? 0
                let function = call["function"] as? [String: Any] ?? [:]
                accumulator.value.apply(index: index,
                                        id: call["id"] as? String,
                                        name: function["name"] as? String,
                                        argumentsFragment: function["arguments"] as? String)
            }
        }
        if let finish = choice["finish_reason"] as? String, !finish.isEmpty {
            var out = events
            if let usage = pendingUsage { out.append(.usage(usage)); pendingUsage = nil }
            out.append(contentsOf: accumulator.value.build().map { .toolCall($0) })
            out.append(.done(finishReason: finish))
            finished = true
            return out
        }
        return events
    }

    public func finish() -> [OpenCodeStreamEvent] {
        guard !finished else { return [] }
        var out: [OpenCodeStreamEvent] = []
        if let usage = pendingUsage { out.append(.usage(usage)) }
        out.append(contentsOf: accumulator.value.build().map { .toolCall($0) })
        out.append(.done(finishReason: nil))
        return out
    }
}
