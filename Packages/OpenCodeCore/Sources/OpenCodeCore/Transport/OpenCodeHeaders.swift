import Foundation

/// Bối cảnh một lượt gọi model.
public struct OpenCodeRequestContext: Sendable, Equatable {
    /// `ses_` + 26 ký tự — ổn định suốt đời conversation.
    public var sessionID: String
    /// Session cha (subagent). nil với session gốc.
    public var parentSessionID: String?
    /// `Project.ID` là string tự do (`packages/schema/src/project-id.ts`), upstream có
    /// sẵn giá trị `"global"`. App một workspace dùng luôn `"global"`.
    public var projectID: String
    /// ID duy nhất mỗi lượt (không phải header upstream — xem ghi chú bên dưới).
    public var requestID: String
    /// `SessionAffinity.get()`: parentID ?? forkSessionID ?? sessionID.
    public var affinity: String

    public init(sessionID: String,
                parentSessionID: String? = nil,
                projectID: String = "global",
                requestID: String = OpenCodeIdentifier.ascending(),
                affinity: String? = nil) {
        self.sessionID = sessionID
        self.parentSessionID = parentSessionID
        self.projectID = projectID
        self.requestID = requestID
        self.affinity = affinity ?? SessionAffinity.affinity(
            id: sessionID, parentID: parentSessionID, forkSessionID: nil)
    }
}

/// Dựng bộ header gửi provider, **khớp từng dòng** với
/// `anomalyco/opencode` → `packages/core/src/session/model-request.ts:522-536`:
///
/// ```ts
/// http: { headers: {
///   "x-opencode-session-id": session.id,
///   ...(session.parentID ? { "x-opencode-parent-session-id": session.parentID } : {}),
///   "x-session-affinity": affinity,
///   "X-Session-Id": affinity,
///   ...(session.parentID ? { "x-parent-session-id": session.parentID } : {}),
///   "User-Agent": App.useragent(app),
///   "x-opencode-project": session.projectID,
///   "x-opencode-session": affinity,
///   "x-opencode-client": app.name,
/// }}
/// ```
///
/// ⚠️ Khác với spec ban đầu: upstream **không** gửi `x-opencode-request`.
/// Header đó chỉ được thêm khi người dùng bật `sendRequestHeader` (mặc định tắt),
/// để không tự tạo ra một dấu hiệu mà OpenCode thật không có.
public enum OpenCodeHeaders {

    public static func build(profile: OpenCodeProviderProfile,
                             context: OpenCodeRequestContext,
                             sendRequestHeader: Bool = false) -> [String: String] {
        var headers: [String: String] = [:]

        headers["x-opencode-session-id"] = context.sessionID
        if let parent = context.parentSessionID {
            headers["x-opencode-parent-session-id"] = parent
        }
        if profile.quirks.sendAffinityHeaders {
            headers["x-session-affinity"] = context.affinity
            headers["X-Session-Id"] = context.affinity
        }
        if let parent = context.parentSessionID, profile.quirks.sendAffinityHeaders {
            headers["x-parent-session-id"] = parent
        }
        headers["User-Agent"] = profile.effectiveUserAgent
        if profile.quirks.sendProjectHeader {
            headers["x-opencode-project"] = context.projectID
        }
        if profile.quirks.sendAffinityHeaders {
            headers["x-opencode-session"] = context.affinity
        }
        headers["x-opencode-client"] = profile.identity.name

        if sendRequestHeader {
            headers["x-opencode-request"] = context.requestID
        }

        // extraHeaders của người dùng thắng mặc định — không bao giờ bị ghi đè âm thầm
        // (đây chính là bug upstream #24594 mà spec nhắc).
        let rendered = HeaderTemplate.render(profile.extraHeaders,
                                             sessionID: context.sessionID,
                                             requestID: context.requestID,
                                             projectID: context.projectID,
                                             affinity: context.affinity)
        for (key, value) in rendered {
            headers[key] = value
        }
        return headers
    }

    /// Thứ tự cố định để test so sánh được ổn định.
    public static func debugDescription(_ headers: [String: String]) -> String {
        headers.keys.sorted().map { "\($0): \(headers[$0]!)" }.joined(separator: "\n")
    }
}
