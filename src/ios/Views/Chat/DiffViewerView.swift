import SwiftUI
import UIKit
import OpenCodeCore

/// Xem diff: unified ↔ side-by-side. Toàn bộ tính cục bộ từ `DiffGenerator`.
struct DiffViewerView: View {
    let diff: DiffGenerator.FileDiff

    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode = .unified
    @State private var wrapLines = false

    enum Mode: String, CaseIterable { case unified = "Unified", split = "Side by side" }

    var body: some View {
        NavigationStack {
            Group {
                switch mode {
                case .unified: unifiedView
                case .split:   splitView
                }
            }
            .navigationTitle(diff.path.split(separator: "/").last.map(String.init) ?? diff.path)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                }
                ToolbarItem(placement: .principal) {
                    Picker("", selection: $mode) {
                        ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }
                ToolbarItem(placement: .confirmationAction) {
                    ShareLink(item: DiffGenerator.renderUnified(diff)) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Label("+\(diff.added)", systemImage: "plus").foregroundStyle(.green)
                    Label("−\(diff.removed)", systemImage: "minus").foregroundStyle(.red)
                    Spacer()
                    Toggle("Wrap", isOn: $wrapLines).toggleStyle(.button).font(.caption)
                }
                .font(.caption.monospacedDigit())
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(.bar)
            }
        }
    }

    // MARK: - Unified

    private var unifiedView: some View {
        ScrollView([.horizontal, .vertical]) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(diff.hunks.enumerated()), id: \.offset) { _, hunk in
                    Text("@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.tertiarySystemBackground))

                    ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, line in
                        Text(line.kind.rawValue + line.text)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(wrapLines ? nil : 1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(background(for: line.kind))
                    }
                }
            }
            .padding(.vertical, 6)
        }
    }

    private func background(for kind: DiffGenerator.Line.Kind) -> Color {
        switch kind {
        case .added:   return .green.opacity(0.15)
        case .removed: return .red.opacity(0.15)
        case .context: return .clear
        }
    }

    // MARK: - Side by side

    private var splitView: some View {
        let rows = DiffGenerator.sideBySide(diff)
        return ScrollView([.horizontal, .vertical]) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .top, spacing: 0) {
                        cell(row.left, number: row.leftNumber, tint: row.kind == .removed || row.kind == .changed ? .red : nil)
                            .frame(minWidth: 160, alignment: .leading)
                        Divider()
                        cell(row.right, number: row.rightNumber, tint: row.kind == .added || row.kind == .changed ? .green : nil)
                            .frame(minWidth: 160, alignment: .leading)
                    }
                    .font(.system(.caption2, design: .monospaced))
                }
            }
            .padding(.vertical, 6)
        }
    }

    private func cell(_ text: String?, number: Int?, tint: Color?) -> some View {
        HStack(alignment: .top, spacing: 4) {
            Text(number.map(String.init) ?? "")
                .foregroundStyle(.tertiary)
                .frame(width: 28, alignment: .trailing)
            Text(text ?? "")
                .textSelection(.enabled)
                .lineLimit(wrapLines ? nil : 1)
                .foregroundStyle(tint == nil ? .primary : .primary)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background((tint ?? .clear).opacity(tint == nil ? 0 : 0.14))
    }
}
