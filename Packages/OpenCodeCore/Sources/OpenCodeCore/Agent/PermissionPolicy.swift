import Foundation

/// Chính sách quyền kiểu OpenCode: mỗi tool có rule `allow` / `ask` / `deny`,
/// pattern dạng glob trên tham số chính của tool (command với shell, path với file tool…).
///
/// Thứ tự đánh giá: rule khớp **cụ thể nhất** thắng; không khớp rule nào → `default`.
public struct PermissionPolicy: Sendable, Codable, Equatable {

    public enum Action: String, Sendable, Codable {
        case allow, ask, deny
    }

    public struct Rule: Sendable, Codable, Equatable, Identifiable {
        public var id: UUID = UUID()
        public var tool: String          // "shell", "write", "ictrl_tap"… hoặc "*"
        public var pattern: String       // glob, "*" = mọi thứ
        public var action: Action
        public var note: String?

        public init(id: UUID = UUID(), tool: String, pattern: String,
                    action: Action, note: String? = nil) {
            self.id = id
            self.tool = tool
            self.pattern = pattern
            self.action = action
            self.note = note
        }
    }

    public var rules: [Rule]
    public var defaultAction: Action

    public init(rules: [Rule] = PermissionPolicy.defaultRules, defaultAction: Action = .ask) {
        self.rules = rules
        self.defaultAction = defaultAction
    }

    /// Mặc định: đọc thì cho, ghi/xoá ngoài workspace và mọi action iCTRL đều hỏi.
    /// Đây là phần "sensitive actions default to interactive Approve/Deny cards".
    public static let defaultRules: [Rule] = [
        Rule(tool: "read",     pattern: "*", action: .allow),
        Rule(tool: "glob",     pattern: "*", action: .allow),
        Rule(tool: "grep",     pattern: "*", action: .allow),
        Rule(tool: "todowrite", pattern: "*", action: .allow),
        Rule(tool: "skill",    pattern: "*", action: .allow),
        Rule(tool: "webfetch", pattern: "*", action: .allow),

        // Ghi trong workspace: cho. Ghi ra ngoài workspace: hỏi.
        Rule(tool: "write", pattern: "/var/minis/workspace/*", action: .allow),
        Rule(tool: "write", pattern: "*", action: .ask),
        Rule(tool: "edit",  pattern: "/var/minis/workspace/*", action: .allow),
        Rule(tool: "edit",  pattern: "*", action: .ask),

        // Lệnh phá hoại: luôn hỏi, kể cả trong workspace.
        Rule(tool: "shell", pattern: "*rm -rf*", action: .ask, note: "xoá đệ quy"),
        Rule(tool: "shell", pattern: "*mkfs*",   action: .ask),
        Rule(tool: "shell", pattern: "*dd if=*", action: .ask),
        Rule(tool: "shell", pattern: "*curl*|*wget*", action: .ask, note: "gọi mạng ra ngoài"),
        Rule(tool: "shell", pattern: "*", action: .allow),

        // iCTRL: mọi action điều khiển thiết bị đều phải Approve.
        Rule(tool: "ictrl_*", pattern: "*", action: .ask),
    ]

    public struct Decision: Sendable, Equatable {
        public var action: Action
        public var matchedRule: Rule?
        public var reason: String
    }

    /// Tham số dùng để khớp pattern: shell → command, file tool → path, còn lại → JSON.
    public static func subject(tool: String, arguments: [String: Any]) -> String {
        if let command = arguments["command"] as? String { return command }
        if let path = arguments["path"] as? String { return path }
        if let url = arguments["url"] as? String { return url }
        return "\(arguments)"
    }

    public func decide(tool: String, arguments: [String: Any]) -> Decision {
        let subject = Self.subject(tool: tool, arguments: arguments)
        let matching = rules.filter { rule in
            (rule.tool == "*" || rule.tool == tool || matchesWildcard(rule.tool, tool))
                && matchesWildcard(rule.pattern, subject)
        }
        // Rule khớp tool cụ thể > wildcard; pattern dài (cụ thể) > pattern ngắn.
        let best = matching.sorted { lhs, rhs in
            let lhsSpecificTool = lhs.tool != "*"
            let rhsSpecificTool = rhs.tool != "*"
            if lhsSpecificTool != rhsSpecificTool { return lhsSpecificTool }
            return lhs.pattern.count > rhs.pattern.count
        }.first

        if let best {
            return Decision(action: best.action, matchedRule: best, reason: best.note ?? "rule \(best.tool):\(best.pattern)")
        }
        return Decision(action: defaultAction, matchedRule: nil, reason: "mặc định")
    }

    /// Glob nhẹ: `*` khớp mọi chuỗi (kể cả rỗng), `?` khớp 1 ký tự.
    /// Hỗ trợ `a|b` (như rule shell ở trên) → coi như "khớp một trong các nhánh".
    static func matchesWildcard(_ pattern: String, _ text: String) -> Bool {
        if pattern.contains("|") && !pattern.contains("[") {
            // Chỉ tách nhánh khi pattern thực sự là dạng lựa chọn đơn giản.
            let branches = pattern.split(separator: "|").map(String.init)
            if branches.count > 1, branches.allSatisfy({ !$0.isEmpty }) {
                return branches.contains { matchesSingle($0, text) }
            }
        }
        return matchesSingle(pattern, text)
    }

    private static func matchesSingle(_ pattern: String, _ text: String) -> Bool {
        var p = Array(pattern)
        var t = Array(text)
        var pi = 0, ti = 0, star = -1, match = 0
        while ti < t.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == t[ti]) {
                pi += 1; ti += 1
            } else if pi < p.count && p[pi] == "*" {
                star = pi; match = ti; pi += 1
            } else if star != -1 {
                pi = star + 1; match += 1; ti = match
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}
