//
//  ContentView.swift
//  Shell Citadel
//
//  The tab row, and every terminal underneath it.
//

import SwiftUI

struct ContentView: View {
    @State private var model = TabsModel()

    var body: some View {
        VStack(spacing: 0) {
            TabBar(model: model)
            Divider()

            // ⚠️ EVERY TAB IS BUILT AND THE ONES NOT IN FRONT ARE HIDDEN, NOT REMOVED.
            //
            // This is the whole reason tabs are not a `switch` on the selection. A
            // TerminalView owns its SSHSession as @State, and SwiftUI destroys @State
            // when a view leaves the tree — so rendering only the selected tab would
            // close the connection every time he switched, which is precisely what tabs
            // exist to prevent.
            //
            // ⚠️ `.hidden()` AND NOT `if selected` — the difference is the entire bug.
            // It costs a built view per tab, which is nothing next to a dropped session,
            // and `.opacity(0)` would be wrong too: an invisible view still takes touches.
            ZStack {
                ForEach(model.tabs) { tab in
                    // ⛔ THE SCREEN IS NOW A REAL TERMINAL, NOT A TRANSCRIPT.
                    //
                    // `TerminalView` renders a ScrollView of command/reply lines and, in
                    // Attach mode, read its replies out of a FILE on the far side
                    // (`replyPath`, default ~/session-output.txt) that something on the
                    // Mac had to keep writing. Michael, 2026-09-13: "tear down and
                    // rebuild shell citadel if needed because i dont want any server side
                    // dependancies like the chat out.txt" and "i want a 100% dumb ass
                    // terminal."
                    //
                    // `PTYTerminalView` opens a pseudo-terminal and draws a grid. Nothing
                    // is written, run or configured on his machine — it sends only what he
                    // types and the SSH window-change message every terminal sends.
                    //
                    // ⚠️ THE OLD VIEW IS LEFT ON DISK, not deleted. It is the record of
                    // how this app worked for months, and the transcript model may still
                    // be the right answer for the voice path if that ever comes back.
                    PTYTerminalView(tab: tab)
                        .hidden(model.selected != tab.id)
                }
            }
        }
        // ⚠️ ONE PLACE DECIDES WHO IS AWAKE. Setting isFrontmost from inside each
        // terminal would mean four views racing to agree on which of them is in front;
        // the model already knows, so it says so.
        .onChange(of: model.selected) { _, _ in updateFrontmost() }
        .onAppear { updateFrontmost() }
    }

    private func updateFrontmost() {
        for tab in model.tabs {
            tab.isFrontmost = (tab.id == model.selected)
        }
    }
}

private extension View {
    @ViewBuilder
    func hidden(_ yes: Bool) -> some View {
        if yes { self.hidden() } else { self }
    }
}

#Preview {
    ContentView()
}
