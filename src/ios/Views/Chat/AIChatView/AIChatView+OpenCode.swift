import SwiftUI
import OpenCodeCore

extension AIChatView {
    @ViewBuilder
    var openCodeApprovalOverlay: some View {
        if let request = openCodeApproval.pending {
            ApprovalCard(request: request) { approved in
                openCodeApproval.resolve(approved)
            }
            .padding(.bottom, 8)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
