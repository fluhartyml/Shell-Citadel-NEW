//
//  RawTerminal.swift
//  Shell Citadel
//
//  ⚠️ WHY THIS EXISTS — his diagnosis, 2026-09-09 20:2x, and it was the right one:
//  *"you are jerry rigging tts and it is catching up with you."*
//
//  The reply channel was built to carry SENTENCES for speech. `startFollowingReplies()`
//  says so in its own comment: *"the reply channel is sentences and not a terminal stream
//  in the first place."* It polls a file (`out.txt`) that a hook on the Mac appends to,
//  from a byte offset. That was fine while the point was audio.
//
//  ⛔ THEN IT BECAME THE PRIMARY TEXT PATH, and the debt came due as LATENCY. A whole
//  evening of console work went through it and every answer landed after he had moved on:
//  *"that micht as well be lost."* A poll of a growing file is not a terminal.
//
//  **His instruction: *"we need to make it strictly a raw terminal right now"* ·
//  *"raw terminal no bells and whistles"* · *"i want it like a mac or unix terminal."***
//  And the order of work is his too: *"you get the terminal working then we add
//  flourishes"* · *"after we get that working we add meat to the bones."*
//
//  ⚠️ TTS IS NOT BEING REMOVED — it is being SEPARATED. *"it needs to have a different
//  workflow to use tts."* Speech stops being the shape of the channel and becomes one
//  thing that can read from it.
//
//  ## What this is
//
//  A real SSH PTY. Citadel already has it — `withPTY`, with `write` and `changeSize` —
//  so this is a channel that was always available and never used, not a rewrite.
//  Bytes out as they arrive, keystrokes in, no polling, no file in the middle.
//

import Foundation
import Citadel
import NIOCore
// ⚠️ `SSHChannelRequestEvent` LIVES IN NIOSSH, NOT NIOCore. Citadel re-exports enough to
// make `withPTY` visible without it, which is exactly the trap: the call site compiles
// in the editor and the type in its argument does not.
import NIOSSH

/// One live pseudo-terminal on the far end.
///
/// ⚠️ THE LIFETIME PROBLEM, AND WHY THIS IS AN ACTOR RATHER THAN A FUNCTION.
/// `withPTY` hands you the streams inside a closure and closes the channel when that
/// closure returns. A terminal has to outlive any single call, so the closure is parked
/// on a long-running task and the writer is captured out of it. The task IS the session;
/// cancelling it is what closes the channel.
actor RawTerminal {

    /// Everything the far end has said, as it arrives.
    ///
    /// ⚠️ BYTES, NOT LINES. A terminal emits partial lines, redraws, and prompts with no
    /// newline at all. Waiting for `\n` before showing anything is what makes a prompt
    /// look like a hang.
    let output: AsyncThrowingStream<String, Error>

    /// The same output as raw bytes, for a real terminal grid.
    ///
    /// ⛔ BYTES ARE THE CORRECT FORM AND THE STRING ONE IS THE LOSSY CONVENIENCE.
    /// An escape sequence can be split across two reads; decoding each read as UTF-8
    /// text mangles the half-sequence, which is what put literal ANSI characters on his
    /// phone. A terminal emulator wants exactly what came off the wire.
    let bytes: AsyncStream<[UInt8]>

    private let continuation: AsyncThrowingStream<String, Error>.Continuation
    private let byteContinuation: AsyncStream<[UInt8]>.Continuation
    private var writer: TTYStdinWriter?
    private var task: Task<Void, Never>?
    private var pending: [[UInt8]] = []

    init() {
        var c: AsyncThrowingStream<String, Error>.Continuation!
        output = AsyncThrowingStream { c = $0 }
        continuation = c
        var b: AsyncStream<[UInt8]>.Continuation!
        bytes = AsyncStream { b = $0 }
        byteContinuation = b
    }

    /// Opens the PTY and keeps it open until `close()`.
    ///
    /// - Parameter command: what to run in it, or nil for a plain login shell.
    ///   Attaching to a tmux session is just a command like any other.
    func open(on client: SSHClient,
              command: String?,
              cols: Int,
              rows: Int,
              term: String = "xterm-256color") async {

        // ⚠️ THE SIZE IS NOT COSMETIC. A PTY opened at the default 80x24 makes the far
        // end wrap at 80 columns regardless of what the phone can show, and tmux will
        // redraw its whole pane to that width. His terminal metrics already know the
        // real number; this is where it has to arrive.
        let request = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: term,
            terminalCharacterWidth: cols,
            terminalRowHeight: rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: .init([:])
        )

        task = Task { [weak self] in
            do {
                try await client.withPTY(request) { inbound, outbound in
                    await self?.adopt(outbound)

                    // A command is optional: with none, the PTY is a login shell, which
                    // is what "like a mac or unix terminal" means.
                    if let command, !command.isEmpty {
                        try await outbound.write(ByteBuffer(string: command + "\n"))
                    }

                    for try await chunk in inbound {
                        switch chunk {
                        case .stdout(let buffer), .stderr(let buffer):
                            var reader = buffer
                            let raw = reader.readBytes(length: reader.readableBytes) ?? []
                            await self?.emit(bytes: raw)
                        }
                    }
                }
                await self?.finish(nil)
            } catch {
                await self?.finish(Task.isCancelled ? nil : error)
            }
        }
    }

    /// Types into the terminal. Raw — no newline is added, because a terminal does not
    /// add one for you and half the keys that matter are not characters.
    func send(_ text: String) async throws {
        try await send(bytes: Array(text.utf8))
    }

    /// The real one. Every key a terminal can send is bytes, and most of them are not
    /// characters — arrows, control keys, and the escape sequences a terminal emulator
    /// produces for them.
    func send(bytes raw: [UInt8]) async throws {
        guard let writer else {
            // ⚠️ A KEYSTROKE BEFORE THE PTY IS UP MUST NOT VANISH. The open is a round
            // trip; he can type into it before it lands.
            pending.append(raw)
            return
        }
        try await writer.write(ByteBuffer(bytes: raw))
    }

    /// Tells the far end the window changed. Without this, tmux keeps drawing to the
    /// size it was given at open time.
    func resize(cols: Int, rows: Int) async throws {
        try await writer?.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0)
    }

    func close() {
        task?.cancel()
        task = nil
        writer = nil
        byteContinuation.finish()
        continuation.finish()
    }

    // MARK: - Private

    private func adopt(_ outbound: TTYStdinWriter) async {
        writer = outbound
        let queued = pending
        pending = []
        for raw in queued {
            try? await outbound.write(ByteBuffer(bytes: raw))
        }
    }

    /// Yields both forms from one read: the bytes for the grid, and the decoded text for
    /// anything still reading sentences.
    ///
    /// ⚠️ THE TEXT COPY IS BEST-EFFORT AND MUST STAY THAT WAY. A read that splits a
    /// multi-byte character decodes to nothing here; the grid still gets it whole,
    /// because the grid gets the bytes.
    private func emit(bytes raw: [UInt8]) {
        guard !raw.isEmpty else { return }
        byteContinuation.yield(raw)
        if let text = String(bytes: raw, encoding: .utf8) {
            continuation.yield(text)
        }
    }

    private func finish(_ error: Error?) {
        byteContinuation.finish()
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
    }
}

// MARK: - Escape sequences

/// Strips ANSI control sequences so a line-based view can show PTY output.
///
/// ⚠️ THIS IS THE "NO BELLS AND WHISTLES" COMPROMISE AND IT SHOULD BE NAMED AS ONE.
/// A real terminal INTERPRETS these codes — moves the cursor, clears the line, paints
/// colour. Stripping them is not interpreting them: a full-screen program that redraws
/// in place will append instead of overwrite, so tmux's own status bar and Claude Code's
/// TUI will still look wrong.
///
/// **It is the right thing for tonight** — his order was terminal first, flourishes
/// after — and it is the honest boundary of what this build does. The fix later is a
/// real emulator, not a better regex.
enum ANSI {
    private static let pattern: NSRegularExpression? = {
        // CSI sequences, OSC strings, and the single-character escapes that turn up most.
        let csi = "\u{1B}\\[[0-9;?]*[ -/]*[@-~]"
        let osc = "\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)"
        let two = "\u{1B}[@-Z\\\\-_]"
        return try? NSRegularExpression(pattern: "\(csi)|\(osc)|\(two)")
    }()

    static func strip(_ text: String) -> String {
        guard let pattern else { return text }
        let range = NSRange(text.startIndex..., in: text)
        let cleaned = pattern.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        // Carriage returns without a newline are a redraw-in-place; treat them as a
        // line break so the text does not pile onto itself unreadably.
        return cleaned.replacingOccurrences(of: "\r\n", with: "\n")
                      .replacingOccurrences(of: "\r", with: "\n")
    }
}
