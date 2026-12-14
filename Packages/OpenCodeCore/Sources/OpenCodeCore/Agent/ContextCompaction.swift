import Foundation

/// Ước lượng token + lập kế hoạch nén ngữ cảnh.
///
/// Không có tokenizer của từng provider trên máy, nên dùng heuristic
/// (≈4 ký tự/token cho text Latin, ≈1.6 cho tiếng Việt/CJK) và **luôn ưu tiên số
/// token provider báo về** khi có (`usage.inputTokens`).
public enum ContextCompaction {

    public struct Plan: Sendable, Equatable {
        public var messagesToSummarize: [OpenCodeMessage]
        public var messagesToKeep: [OpenCodeMessage]
        public var estimatedTokens: Int
        public var threshold: Int
        public var needsCompaction: Bool
    }

    /// Ước lượng thô.
    public static func estimateTokens(_ messages: [OpenCodeMessage]) -> Int {
        var total = 0
        for message in messages {
            for part in message.parts {
                switch part {
                case .text(let value), .reasoning(let value):
                    total += estimateText(value)
                case .toolCall(_, let name, let args):
                    total += estimateText(name) + estimateText(args) + 8
                case .toolResult(_, let content, _):
                    total += estimateText(content)
                case .imageBase64:
                    total += 1_100      // ~1.1k token/ảnh ở mức trung bình
                }
            }
            total += 4                  // overhead role/format
        }
        return total
    }

    public static func estimateText(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let scalars = text.unicodeScalars
        var wide = 0
        for scalar in scalars where scalar.value > 0x2E80 { wide += 1 }
        let ratio = Double(wide) / Double(max(1, scalars.count))
        let perToken = 4.0 - 2.4 * ratio      // 4 → 1.6 khi toàn chữ Hán/Nôm
        return max(1, Int(Double(scalars.count) / perToken))
    }

    /// Chọn điểm cắt: giữ nguyên các turn gần nhất, tóm tắt phần cũ.
    /// - Parameters:
    ///   - contextWindow: cửa sổ ngữ cảnh của model (nil → 128k).
    ///   - reserveForOutput: chừa chỗ cho output + system prompt.
    public static func plan(messages: [OpenCodeMessage],
                            contextWindow: Int?,
                            reserveForOutput: Int = 8_000,
                            keepRecentMessages: Int = 12,
                            triggerRatio: Double = 0.75) -> Plan {
        let window = contextWindow ?? 128_000
        let threshold = Int(Double(window) * triggerRatio) - reserveForOutput
        let estimated = estimateTokens(messages)

        guard estimated > threshold, messages.count > keepRecentMessages else {
            return Plan(messagesToSummarize: [], messagesToKeep: messages,
                        estimatedTokens: estimated, threshold: threshold, needsCompaction: false)
        }

        // Cắt theo ranh giới turn: không tách tool_call khỏi tool_result của nó.
        var cut = messages.count - keepRecentMessages
        while cut > 0 && messages[cut].role == .tool { cut -= 1 }
        // Nếu message ngay sau cut là assistant chứa tool_call thì lùi thêm cho trọn cặp.
        if cut > 0, messages[cut].role == .assistant, !messages[cut].toolCalls.isEmpty {
            cut = max(0, cut - 1)
        }

        return Plan(messagesToSummarize: Array(messages[0..<cut]),
                    messagesToKeep: Array(messages[cut...]),
                    estimatedTokens: estimated,
                    threshold: threshold,
                    needsCompaction: true)
    }

    /// Prompt để model tóm tắt phần cũ.
    /// Yêu cầu giữ lại: file đang sửa, quyết định kỹ thuật, lỗi chưa xử lý, skill đang dùng.
    public static func summaryPrompt(older: [OpenCodeMessage], pinnedContext: String) -> String {
        var transcript = ""
        for message in older {
            let role = message.role.rawValue
            for part in message.parts {
                switch part {
                case .text(let value):
                    transcript += "[\(role)] \(value)\n"
                case .toolCall(_, let name, let args):
                    transcript += "[\(role)/tool_call] \(name) \(args.prefix(400))\n"
                case .toolResult(_, let content, let isError):
                    transcript += "[tool_result\(isError ? "/error" : "")] \(content.prefix(600))\n"
                case .reasoning, .imageBase64:
                    continue
                }
            }
        }
        return """
        Summarise the conversation below so work can continue seamlessly. Be dense and specific.

        MUST keep:
        - Every file path that was created or modified, and what changed in it.
        - Commands that failed and why (so they are not retried blindly).
        - Decisions the user made and constraints they stated.
        - Unfinished tasks and the immediate next step.

        Do NOT keep: pleasantries, repeated tool output, full file contents.

        \(pinnedContext.isEmpty ? "" : "Pinned state (verbatim, do not paraphrase):\n\(pinnedContext)\n")

        Conversation:
        \(transcript.prefix(60_000))
        """
    }

    /// Ghép summary thành message để thay cho phần cũ.
    public static func summaryMessage(_ summary: String) -> OpenCodeMessage {
        OpenCodeMessage(role: .user, parts: [.text("""
        [Context compacted — earlier turns summarised]
        \(summary)
        """)])
    }
}
