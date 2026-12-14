import Foundation

// MARK: - Message model

public enum OpenCodeRole: String, Codable, Sendable {
    case system, user, assistant, tool
}

public enum OpenCodeContentPart: Sendable, Equatable {
    case text(String)
    case imageBase64(mimeType: String, data: String)
    case reasoning(String)
    case toolCall(id: String, name: String, argumentsJSON: String)
    case toolResult(toolCallID: String, content: String, isError: Bool)
}

public struct OpenCodeMessage: Sendable, Equatable, Identifiable {
    public let id: String
    public var role: OpenCodeRole
    public var parts: [OpenCodeContentPart]

    public init(id: String = OpenCodeIdentifier.messageID(),
                role: OpenCodeRole,
                parts: [OpenCodeContentPart]) {
        self.id = id
        self.role = role
        self.parts = parts
    }

    public static func user(_ text: String) -> OpenCodeMessage {
        OpenCodeMessage(role: .user, parts: [.text(text)])
    }

    public static func system(_ text: String) -> OpenCodeMessage {
        OpenCodeMessage(role: .system, parts: [.text(text)])
    }

    public var plainText: String {
        parts.compactMap {
            if case .text(let value) = $0 { return value }
            return nil
        }.joined()
    }

    public var toolCalls: [(id: String, name: String, arguments: String)] {
        parts.compactMap {
            if case .toolCall(let id, let name, let args) = $0 { return (id, name, args) }
            return nil
        }
    }
}

// MARK: - Tools

/// JSON Schema tối giản — đủ để mô tả tool cho mọi provider.
public indirect enum JSONSchema: Sendable, Equatable {
    case string(description: String? = nil, enumValues: [String]? = nil)
    case integer(description: String? = nil)
    case number(description: String? = nil)
    case boolean(description: String? = nil)
    case array(items: JSONSchema, description: String? = nil)
    case object(properties: [(String, JSONSchema)], required: [String], description: String? = nil)

    public var jsonObject: [String: Any] {
        switch self {
        case .string(let description, let enumValues):
            var dict: [String: Any] = ["type": "string"]
            if let description { dict["description"] = description }
            if let enumValues { dict["enum"] = enumValues }
            return dict
        case .integer(let description):
            var dict: [String: Any] = ["type": "integer"]
            if let description { dict["description"] = description }
            return dict
        case .number(let description):
            var dict: [String: Any] = ["type": "number"]
            if let description { dict["description"] = description }
            return dict
        case .boolean(let description):
            var dict: [String: Any] = ["type": "boolean"]
            if let description { dict["description"] = description }
            return dict
        case .array(let items, let description):
            var dict: [String: Any] = ["type": "array", "items": items.jsonObject]
            if let description { dict["description"] = description }
            return dict
        case .object(let properties, let required, let description):
            var props: [String: Any] = [:]
            for (key, value) in properties { props[key] = value.jsonObject }
            var dict: [String: Any] = ["type": "object", "properties": props]
            if !required.isEmpty { dict["required"] = required }
            if let description { dict["description"] = description }
            return dict
        }
    }
}

public struct OpenCodeToolDefinition: Sendable, Equatable {
    public let name: String
    public let description: String
    public let schema: JSONSchema

    public init(name: String, description: String, schema: JSONSchema) {
        self.name = name
        self.description = description
        self.schema = schema
    }

    public var jsonSchemaObject: [String: Any] { schema.jsonObject }
}

// MARK: - Streaming events

public struct TokenUsage: Sendable, Equatable, Codable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var cachedInputTokens: Int
    public var reasoningTokens: Int

    public init(inputTokens: Int = 0, outputTokens: Int = 0,
                cachedInputTokens: Int = 0, reasoningTokens: Int = 0) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.reasoningTokens = reasoningTokens
    }

    public static func + (lhs: TokenUsage, rhs: TokenUsage) -> TokenUsage {
        TokenUsage(inputTokens: lhs.inputTokens + rhs.inputTokens,
                   outputTokens: lhs.outputTokens + rhs.outputTokens,
                   cachedInputTokens: lhs.cachedInputTokens + rhs.cachedInputTokens,
                   reasoningTokens: lhs.reasoningTokens + rhs.reasoningTokens)
    }
}

public enum OpenCodeStreamEvent: Sendable, Equatable {
    case textDelta(String)
    case reasoningDelta(String)
    /// Tool call hoàn chỉnh (sau khi ghép các delta).
    case toolCall(OpenCodeToolCall)
    case usage(TokenUsage)
    case done(finishReason: String?)
}

public struct OpenCodeToolCall: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let argumentsJSON: String

    public init(id: String, name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }

    public var arguments: [String: Any] {
        guard let data = argumentsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    public func string(_ key: String) -> String? { arguments[key] as? String }
    public func int(_ key: String) -> Int? { arguments[key] as? Int }
    public func bool(_ key: String) -> Bool? { arguments[key] as? Bool }
}

// MARK: - Model call result

public struct OpenCodeModelResponse: Sendable {
    public var text: String
    public var reasoning: String
    public var toolCalls: [OpenCodeToolCall]
    public var usage: TokenUsage
    public var finishReason: String?

    public init(text: String = "", reasoning: String = "",
                toolCalls: [OpenCodeToolCall] = [], usage: TokenUsage = .init(),
                finishReason: String? = nil) {
        self.text = text
        self.reasoning = reasoning
        self.toolCalls = toolCalls
        self.usage = usage
        self.finishReason = finishReason
    }
}
