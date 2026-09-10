//
//  DumbTerminal.swift
//  Shell Citadel
//
//  ⚠️ HIS CORRECTION, AND IT IS THE WHOLE FILE — 2026-09-09 21:3x:
//  *"what part of dont add anything, just make a dum terminal"* ·
//  *"no txt files a strict ASCii dum terminal"* · *"no tts no stt a dum terminal."*
//
//  I had treated a terminal emulator as a flourish to add later, and built a text list
//  that STRIPPED escape codes instead. He attached his phone to tmux and got what that
//  actually looks like: *"were printing on my iphone screeb like ansi characters trying
//  to display on a vt100"* — and then named it exactly right, *"or an incompatible
//  display for ansi graphics."*
//
//  ⛔ A DUMB TERMINAL IS NOT AN UPGRADE ON A TEXT VIEW. It is the SIMPLER thing:
//  a character grid with a cursor, which receives escape codes and ACTS on them rather
//  than printing them. Stripping is the complicated wrong answer. There is no amount of
//  regex that turns a scrolling list into a screen.
//
//  So this is the bones: SwiftTerm's grid, an SSH PTY behind it, nothing else.
//  No speech. No file. No transcript. **His order, kept: bones, then muscles and skin.**
//

import SwiftUI
import SwiftTerm

#if os(iOS)
import UIKit

/// The terminal itself — SwiftTerm's view, driven by the PTY.
///
/// ⚠️ `TerminalView` COMES FROM SwiftTerm AND IS A UIView, not SwiftUI. It is wrapped
/// rather than reimplemented because the grid, the cursor, the scrollback and the whole
/// VT100 state machine are the part that must not be hand-rolled — that is precisely
/// the mistake this file exists to undo.
struct DumbTerminalView: UIViewRepresentable {

    /// The live PTY. Keystrokes go in, bytes come out.
    let terminal: RawTerminal

    /// Tells the caller what size the grid settled on, so the PTY can be told.
    let onSize: (Int, Int) -> Void

    func makeUIView(context: Context) -> SwiftTerm.TerminalView {
        let view = SwiftTerm.TerminalView()
        view.terminalDelegate = context.coordinator
        context.coordinator.attach(view: view)
        return view
    }

    func updateUIView(_ view: SwiftTerm.TerminalView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(terminal: terminal, onSize: onSize)
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        private let terminal: RawTerminal
        private let onSize: (Int, Int) -> Void
        private var feedTask: Task<Void, Never>?

        init(terminal: RawTerminal, onSize: @escaping (Int, Int) -> Void) {
            self.terminal = terminal
            self.onSize = onSize
        }

        /// Starts pouring the PTY into the grid.
        ///
        /// ⚠️ BYTES, NOT STRINGS, AND THAT IS NOT A DETAIL. SwiftTerm's `feed` takes the
        /// raw bytes because escape sequences arrive split across reads — half a sequence
        /// decoded as text is the garbage he photographed.
        func attach(view: SwiftTerm.TerminalView) {
            feedTask?.cancel()
            feedTask = Task { @MainActor in
                for await bytes in await terminal.bytes {
                    view.feed(byteArray: bytes[...])
                }
            }
        }

        // MARK: - TerminalViewDelegate

        /// Every keystroke goes straight out. No line buffering, no Enter to submit —
        /// that is what makes it a terminal rather than a message box.
        nonisolated func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) {
            let out = Array(data)
            Task { try? await terminal.send(bytes: out) }
        }

        /// ⚠️ THE SIZE HAS TO REACH THE FAR END OR TMUX DRAWS TO THE WRONG WIDTH — which
        /// is the other half of what went wrong on his screen: two clients on one session
        /// and the smaller one wins.
        nonisolated func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
            let cols = newCols, rows = newRows
            Task { @MainActor in
                onSize(cols, rows)
                try? await terminal.resize(cols: cols, rows: rows)
            }
        }

        nonisolated func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {}
        nonisolated func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
        nonisolated func scrolled(source: SwiftTerm.TerminalView, position: Double) {}
        nonisolated func clipboardCopy(source: SwiftTerm.TerminalView, content: Data) {}
        nonisolated func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {}
        nonisolated func bell(source: SwiftTerm.TerminalView) {}
        nonisolated func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String: String]) {}
        nonisolated func iTermContent(source: SwiftTerm.TerminalView, content: ArraySlice<UInt8>) {}
    }
}
#endif
