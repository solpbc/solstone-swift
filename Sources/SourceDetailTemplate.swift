// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

struct SourceDetailVerdictLine: View {
    let state: SourceState

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: self.state.symbol)
            Text(self.state.label)
        }
        .font(.headline)
        .foregroundStyle(self.state == .needsAttention ? AnyShapeStyle(Color.attentionInk) : AnyShapeStyle(.primary))
    }
}

struct SourceDetailReasonLine: View {
    let message: String?

    var body: some View {
        if let message {
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct SourceFaultActionControl: View {
    let action: SourceFaultAction
    let title: String
    let hint: String
    let perform: () -> Void

    var body: some View {
        if self.action != .none {
            Button(self.title, action: self.perform)
                .buttonStyle(BrandProminentButtonStyle())
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityHint(self.hint)
        }
    }
}
