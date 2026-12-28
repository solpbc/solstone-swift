// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

import SwiftUI

/// Turning screen on or off goes through Apple's broadcast sheet, the only way iOS
/// starts or stops a broadcast. The primer that names Apple's button shows the first
/// time only; every later request opens Apple's sheet directly, in one tap.
private struct ScreencastStartFlow: ViewModifier {
    let request: Int
    @Environment(ScreencastManager.self) private var screencastManager
    @AppStorage(UserSettings.screencastPrimerSeenKey) private var primerSeen = false
    @State private var showingPrimer = false

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: self.$showingPrimer) {
                ScreencastPrimerSheet()
            }
            .onChange(of: self.request) { _, _ in
                if self.primerSeen {
                    if !ScreencastPickerView.open(onWillOpen: self.screencastManager.notePickerWillOpen) {
                        self.screencastManager.notePickerButtonMissing()
                    }
                } else {
                    self.showingPrimer = true
                }
            }
    }
}

extension View {
    /// Opens the screen flow each time `request` changes.
    func screencastStartFlow(request: Int) -> some View {
        self.modifier(ScreencastStartFlow(request: request))
    }
}
