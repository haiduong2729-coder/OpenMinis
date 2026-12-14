import SwiftUI
import UIKit
import OpenCodeCore

// MARK: - Token stats

/// Thanh thống kê token mỗi lượt — gắn dưới bong bóng assistant trong ChatView.
struct OpenCodeTokenStatsBar: View {
    let usage: TokenUsage

    var body: some View {
        HStack(spacing: 10) {
            stat("in", usage.inputTokens)
            stat("out", usage.outputTokens)
            if usage.cachedInputTokens > 0 { stat("cached", usage.cachedInputTokens) }
            if usage.reasoningTokens > 0 { stat("think", usage.reasoningTokens) }
            Spacer()
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
    }

    private func stat(_ label: String, _ value: Int) -> some View {
        HStack(spacing: 3) {
            Text(label).foregroundStyle(.tertiary)
            Text(value.formatted(.number.notation(.compactName)))
        }
    }
}

// MARK: - Tool call card

/// Card tool-call gập/mở được. Thay cho việc dump JSON thô vào chat.
struct OpenCodeToolCallCard: View {
    let call: OpenCodeToolCall
    let result: ToolExecutionResult?
    let duration: TimeInterval?
    @State private var expanded = false

    private var icon: String {
        switch call.name {
        case "shell", "bash": return "terminal"
        case "read": return "doc.text"
        case "write": return "square.and.pencil"
        case "edit": return "pencil.line"
        case "glob", "grep": return "magnifyingglass"
        case "webfetch": return "globe"
        case "todowrite": return "checklist"
        case "skill": return "book"
        default:
            if call.name.hasPrefix("ictrl") { return "iphone.gen3" }
            return "wrench.and.screwdriver"
        }
    }

    private var title: String {
        if let command = call.string("command") { return command }
        if let path = call.string("path") { return path }
        if let url = call.string("url") { return url }
        if let pattern = call.string("pattern") { return pattern }
        if let method = call.string("method") { return method }
        return call.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: icon).frame(width: 16)
                    Text(call.name).font(.system(.footnote, design: .monospaced)).bold()
                    Text(title)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if let result {
                        Image(systemName: result.isError ? "xmark.circle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(result.isError ? .red : .green)
                    } else {
                        ProgressView().controlSize(.mini)
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)

            if expanded {
                if !call.arguments.isEmpty {
                    codeBlock("arguments", call.argumentsJSON)
                }
                if let result {
                    codeBlock(result.isError ? "error" : "result", result.content)
                    if let duration {
                        Text(String(format: "%.2fs", duration))
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .padding(10)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
    }

    private func codeBlock(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.tertiary)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(String(text.prefix(4000)))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 220)
        }
    }
}

// MARK: - Approval

/// Yêu cầu phê duyệt một tool call.
struct ApprovalRequest: Identifiable, Equatable {
    let id = UUID()
    let tool: String
    let subject: String
    let reason: String
}

/// Hiện thực `ApprovalGate` bằng card Approve/Deny trong chat.
/// Engine `await` cho tới khi người dùng bấm.
@MainActor
final class ApprovalCoordinator: ObservableObject, ApprovalGate {
    @Published var pending: ApprovalRequest?
    private var continuation: CheckedContinuation<Bool, Never>?

    func requestApproval(tool: String, arguments: [String: Any], reason: String) async -> Bool {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.pending = ApprovalRequest(tool: tool,
                                           subject: PermissionPolicy.subject(tool: tool, arguments: arguments),
                                           reason: reason)
        }
    }

    func resolve(_ approved: Bool) {
        pending = nil
        continuation?.resume(returning: approved)
        continuation = nil
    }
}

/// Card phê duyệt — gắn vào ChatView dạng overlay dưới cùng.
struct ApprovalCard: View {
    let request: ApprovalRequest
    let onDecision: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text("Cần phê duyệt").font(.subheadline).bold()
            }
            Text(request.tool).font(.system(.footnote, design: .monospaced)).bold()
            Text(request.subject)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(4)
                .foregroundStyle(.secondary)
            Text(request.reason).font(.caption2).foregroundStyle(.tertiary)
            HStack {
                Button("Từ chối", role: .destructive) { onDecision(false) }
                    .buttonStyle(.bordered)
                Spacer()
                Button("Cho phép") { onDecision(true) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal)
    }
}

// MARK: - Diff card

/// Card "đã sửa file" trong chat, mở ra DiffViewerView.
struct OpenCodeDiffCard: View {
    let diff: DiffGenerator.FileDiff
    @State private var showDetail = false

    var body: some View {
        Button { showDetail = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "doc.badge.arrow.up")
                Text(diff.path.split(separator: "/").last.map(String.init) ?? diff.path)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(1)
                Spacer()
                Text("+\(diff.added)").foregroundStyle(.green)
                Text("−\(diff.removed)").foregroundStyle(.red)
            }
            .font(.caption.monospacedDigit())
            .padding(10)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showDetail) {
            DiffViewerView(diff: diff)
        }
    }
}
