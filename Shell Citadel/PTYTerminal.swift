//
//  PTYTerminal.swift
//  Shell Citadel
//
//  A REAL terminal: a pseudo-terminal over SSH, an ANSI emulator, and a grid.
//
//  ─────────────────────────────────────────────────────────────────────────────
//  ⛔ WHY SHELL CITADEL WAS REBUILT AROUND THIS.
//
//  Michael, 2026-09-13: "can you take it and make shell citadel just like lighthouse
//  terminal?" and then, decisively: "tear down and rebuild shell citadel if needed
//  because i dont want any server side dependancies like the chat out.txt."
//
//  What it had: two modes, neither of them a terminal. DIRECT ran commands with
//  `executeCommandStream` and rendered a ScrollView of transcript lines — a
//  command/response log. ATTACH typed into a tmux session and then READ THE REPLIES
//  OUT OF A FILE on the far side (`replyPath`, default `~/session-output.txt`), which
//  something on the Mac had to keep writing. That file is the dependency he named.
//
//  A PTY removes the whole apparatus. The far side writes to a terminal, this side is
//  the terminal, and nothing on his Mac has to write, watch or forward anything.
//  ─────────────────────────────────────────────────────────────────────────────
//
//  Ported from Lighthouse, where it was built and debugged over 2026-09-13 rather than
//  written here from scratch — his own sequencing: "we got all the rough parts fixed
//  before moving to shell citadel." Four faults were found and fixed there, and this
//  file carries the fixes rather than the chance of meeting them again:
//
//    1. Send must write CR (\r), not LF — a raw-mode TUI never sees the LF.
//    2. A burst containing CR reads as PASTED text; Return goes as a separate keystroke.
//    3. An OSC terminated by ST wedged the parser forever (see TerminalEmulator).
//    4. The measured size was computed and never sent, so the far side drew 80x24 into
//       a smaller grid and every row past the end piled onto the last one.
//

import Foundation
import SwiftUI
import Citadel
import NIOCore
import NIOSSH

@MainActor
@Observable
final class PTYTerminal {

    enum State: Equatable {
        case idle
        case connecting
        case live
        case failed(String)

        var isLive: Bool { self == .live }
    }

    private(set) var state: State = .idle

    /// The screen itself. A grid with a cursor, fed by the parser.
    ///
    /// ⛔ NO TRANSCRIPT AND NO CAP. The previous build accumulated a String and trimmed
    /// it at 200 KB. A real terminal has neither: the far side owns the history and
    /// redraws on demand, so keeping a second copy here would fight the redraw instead
    /// of extending it — and tmux's own scrollback is the thing that already works.
    let emulator = TerminalEmulator()

    /// How many characters have actually arrived from the far side.
    ///
    /// Exists because "the screen is blank" has three different causes that look
    /// identical on a phone: not connected, connected but no bytes, or bytes arriving
    /// and not being drawn. A counter tells them apart in one glance and costs nothing.
    private(set) var charsReceived = 0

    /// Raw byte-writes attempted and actually written. Two numbers, because "the button
    /// did nothing" and "the write was refused" look identical from the outside and
    /// reasoning about them has already cost a build.
    private(set) var rawAttempts = 0
    private(set) var rawWrites = 0

    /// The last thing that went wrong, kept after the state moves on.
    private(set) var lastNote = ""

    /// The tail of the RAW stream, escapes and all.
    ///
    /// ⚠️ A FALLBACK, NOT A FEATURE, AND IT IS ALSO THE INSTRUMENT. Three builds have
    /// now shipped a black screen while the counter said tens of thousands of characters
    /// were arriving, and each fix was reasoned rather than measured. Keeping the last
    /// few thousand characters costs nothing and settles it from one screenshot: if the
    /// grid is empty the view shows THIS instead, so the screen is never blank again and
    /// whichever half is broken announces itself.
    private(set) var rawTail = ""

    private static let rawTailLimit = 4_000

    /// Copied from the profile at connect time so a send never reaches for a view's
    /// state. Changing the toggle takes effect on the next connection, which is the
    /// same rule Shell Citadel follows.
    private var stampMessages = false
    private var claimWindowSize = false

    /// The grid the phone wants, remembered so the attach command can pin tmux to it.
    /// Set before connecting; the attach happens inside the PTY closure and cannot go
    /// measure the screen for itself.
    private var wantCols = 0
    private var wantRows = 0

    /// Kept so a re-pin after a resize knows which session to talk to.
    private var tmuxSession = ""

    /// Whether this connection asked to be dropped into a tmux session. Read from the
    /// connection's own mode switch; Direct leaves the shell alone.
    private var attachOnConnect = false

    /// The connection this session was opened with, kept so a reconnect does not need the
    /// view to hand it back.
    private(set) var lastConnection: Connection?

    /// True when HE closed it. ⛔ THE DIFFERENCE MATTERS: a session he ended must never be
    /// reopened behind his back, and a session iOS killed should come back on its own.
    private(set) var closedDeliberately = false

    private var client: SSHClient?
    private var writer: TTYStdinWriter?
    private var pump: Task<Void, Never>?

    // MARK: - Connecting

    /// Open the PTY and attach to the tmux session.
    ///
    /// `authenticationMethod` is password-based because that is what `CredentialStore`
    /// already holds for this profile — key material on the phone is a separate
    /// decision and not one to make silently here.
    func connect(to connection: Connection) async {
        guard !connection.host.isEmpty, !connection.username.isEmpty else {
            state = .failed("The connection profile is incomplete — host and username are required.")
            return
        }
        guard let password = CredentialStore.password(for: connection) else {
            state = .failed("No password saved for \(connection.name). Add it in connection settings.")
            return
        }

        state = .connecting
        emulator.reset()
        charsReceived = 0
        rawTail = ""
        lastNote = ""

        let destination = connection
        // ⛔ READ THE TOGGLE. This was hardcoded to false during the port from Lighthouse
        // and nobody noticed until he turned the switch on and nothing changed:
        // "time stamp is toggled and its not timestamping {time} SC {Build}".
        //
        // ⚠️ A SETTING THAT DRIVES NOTHING IS WORSE THAN A MISSING ONE. The switch was
        // there, it moved, it persisted, and it did not reach the code — so the app looked
        // like it had ignored him rather than like it lacked the feature.
        stampMessages = destination.stampMessages
        claimWindowSize = false
        tmuxSession = destination.tmuxSession
        attachOnConnect = destination.mode == .tmux
        lastConnection = connection
        closedDeliberately = false

        do {
            let client = try await SSHClient.connect(
                host: destination.host,
                port: destination.port,
                authenticationMethod: .passwordBased(username: destination.username,
                                                     password: password),
                // Trust is delegated to HostKeyTrust, which is where the decision and
                // its record belong. Deciding it inline here would bury a security
                // choice in a view model.
                hostKeyValidator: .custom(HostKeyTrust(host: destination.host)),
                reconnect: .never
            )
            self.client = client

            // 80x24 is a starting point only; the far side is resized by tmux the
            // moment we attach, and `window-size latest` decides whose size wins.
            let request = SSHChannelRequestEvent.PseudoTerminalRequest(
                wantReply: true,
                term: "xterm-256color",
                terminalCharacterWidth: 80,
                terminalRowHeight: 24,
                terminalPixelWidth: 0,
                terminalPixelHeight: 0,
                terminalModes: .init([:])
            )

            pump = Task { [weak self] in
                await self?.runPTY(client: client,
                                   request: request,
                                   session: destination.tmuxSession)
            }
        } catch {
            state = .failed(Self.describe(error))
            lastNote = Self.describe(error)
        }
    }

    /// Hold the PTY open and pour everything it says into `screen`.
    ///
    /// The closure passed to `withPTY` must not return until the session is over —
    /// returning closes the channel — so the `for try await` loop IS the session.
    private func runPTY(client: SSHClient,
                        request: SSHChannelRequestEvent.PseudoTerminalRequest,
                        session: String) async {
        do {
            try await client.withPTY(request) { inbound, outbound in
                await MainActor.run {
                    self.writer = outbound
                    self.state = .live
                }

                // ⛔ ATTACH MODE TYPES ONE LINE. DIRECT MODE TYPES NOTHING.
                //
                // This was removed entirely at first, on the reading that anything the app
                // types is "smart". That was stricter than his rule and it broke the switch
                // his own UI offers: "its pointing to a direct and not attaching to a tmux".
                //
                // His rule, in his words: "if we have to modify the server then what we are
                // doing is making our terminal 'smart'." Typing `tmux attach` modifies
                // NOTHING — it writes no file, sets no option, leaves no state. It starts a
                // program, exactly as he would by typing it himself. What he ruled out was
                // the side file and `tmux set-option`, and both are still gone.
                //
                // ⚠️ AND IT IS PER-CONNECTION, NOT A DEFAULT. Direct sends not one byte, so
                // the dumb path is still there and is still what a new connection gets.
                if attachOnConnect, !session.isEmpty {
                    // Quoted because his session is literally `MB Claude` — a name with a
                    // space is two arguments otherwise, and `tmux attach -t MB` finds
                    // nothing.
                    try await outbound.write(ByteBuffer(string:
                        "tmux attach -t \(Self.shellQuoted(session))\r"))
                }

                for try await chunk in inbound {
                    let text: String
                    switch chunk {
                    case .stdout(let buffer): text = String(buffer: buffer)
                    case .stderr(let buffer): text = String(buffer: buffer)
                    }
                    await MainActor.run {
                        self.charsReceived += text.count
                        self.rawTail += text
                        if self.rawTail.count > Self.rawTailLimit {
                            self.rawTail = String(self.rawTail.suffix(Self.rawTailLimit))
                        }
                        self.emulator.feed(text)
                    }
                }
            }
            await MainActor.run {
                if self.state.isLive { self.state = .idle }
            }
        } catch {
            await MainActor.run { self.state = .failed(Self.describe(error)) }
        }
    }

    // MARK: - Typing

    /// Send what the user typed, followed by Return.
    ///
    /// ⛔ RETURN IS CARRIAGE RETURN, `\r` — NOT `\n`. This shipped as `\n` in build 84
    /// and nothing sent: "it doesnt send when i send." A line-mode shell accepts a
    /// newline, which is why the `tmux attach` line worked and hid the bug, but a
    /// full-screen program in RAW mode — Claude Code's own prompt, vim, less — reads
    /// the keyboard byte for byte and the Return key is 0x0D. A 0x0A arrives as a
    /// different key entirely and the prompt just sits there.
    ///
    /// Nothing is echoed locally. The far side echoes typed characters itself, and
    /// echoing here as well is how you get every letter twice — the same doubling that
    /// bit the voice channel on 2026-09-12 when two readers watched one file.
    func send(_ line: String) {
        guard let writer, state.isLive else { return }
        // The tag is this app's, not Lighthouse's — the port carried `LH` across. His
        // format, from his own logs: [07:11 SC 100].
        let body = stampMessages ? "[\(Self.clock()) SC \(BuildStamp.number)] \(line)" : line
        Task {
            // ⛔ THE RETURN IS A SEPARATE WRITE, AND THE PAUSE IS LOAD-BEARING.
            //
            // "And when I press send i had to press enter on my mac" — the text landed
            // in the prompt and just sat there. Sending `body + "\r"` in ONE write is a
            // single burst arriving in one read on the far side, and a full-screen TUI
            // reads that as PASTED TEXT: the carriage return becomes a character in the
            // pasted block rather than the Return key. That is the whole reason a paste
            // of several lines does not submit itself.
            //
            // Shell Citadel arrived at the same answer by a different road — it pastes
            // through a tmux buffer and then issues `send-keys Enter` as its own step.
            // Two deliveries, not one. Over a raw PTY the equivalent is two writes with
            // enough of a gap that they cannot coalesce.
            try? await writer.write(ByteBuffer(string: body))
            try? await Task.sleep(for: .milliseconds(60))
            try? await writer.write(ByteBuffer(string: "\r"))
        }
    }

    /// HH:mm — the same shape Shell Citadel stamps, so the two apps' markers line up in
    /// the capture log rather than needing two formats parsed.
    private static func clock(at date: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    /// Send raw bytes with no newline — for keys that are not text (Escape, Ctrl-C).
    /// Accept the suggested command AND run it: right arrow, then Return.
    ///
    /// ⛔ IT IS A MACRO BECAUSE THE TUI NEEDS TWO KEYS AND HE HAS ONE THUMB. His words,
    /// 2026-09-13: "the suggestive command requires a macro key because for me to select
    /// the suggestive command i have to press two keys the right arrow to load the
    /// suggested command and then enter to execute the command."
    ///
    /// ⚠️ THE GAP IS THE SAME 60ms `send` USES, AND FOR THE SAME REASON. One write
    /// containing both reads to a raw-mode TUI as PASTED TEXT rather than two keystrokes,
    /// and the Return never registers as a submit.
    func acceptSuggestion() {
        rawAttempts += 1
        guard let writer, state.isLive else {
            lastNote = "accept refused: writer=\(self.writer == nil ? "nil" : "ok") state=\(state)"
            return
        }
        rawWrites += 1
        Task {
            try? await writer.write(ByteBuffer(string: "\u{1B}[C"))
            try? await Task.sleep(for: .milliseconds(60))
            try? await writer.write(ByteBuffer(string: "\r"))
        }
    }

    func sendRaw(_ bytes: String) {
        rawAttempts += 1
        guard let writer, state.isLive else {
            lastNote = "sendRaw refused: writer=\(self.writer == nil ? "nil" : "ok") state=\(state)"
            return
        }
        rawWrites += 1
        Task {
            try? await writer.write(ByteBuffer(string: bytes))
        }
    }

    // MARK: - Size

    /// Tell the far side how big this screen really is.
    ///
    /// The PTY is requested at 80x24 because a size has to be given before the view
    /// has been laid out. This corrects it once the phone knows its own geometry —
    /// without it tmux keeps drawing 80 columns and the right-hand third falls off the
    /// screen, which reads as a broken emulator rather than a wrong size.
    ///
    /// ⚠️ tmux sizes a window to the SMALLEST attached client, so this shrinks his Mac
    /// window too. That is a real consequence and it is his to rule on — "screen sixe
    /// does not matter yet" was about not changing options on his session, and this
    /// changes nothing but our own window size, which is what the protocol is for.
    func resizePTY(rows: Int, cols: Int) {
        wantRows = rows
        wantCols = cols
        guard let writer, state.isLive else { return }
        Task {
            // ⛔ THE ONLY THING SENT, AND IT IS NOT A COMMAND. `changeSize` is SSH's
            // `window-change` message: sshd applies it to the PTY with an ioctl and the
            // far side gets SIGWINCH. Nothing executes, nothing is configured, nothing
            // persists. Every terminal on earth does exactly this.
            //
            // The Lighthouse version optionally followed it with `tmux resize-window` to
            // pin a manual-sized window. That is a command on his machine and it is gone
            // for the same reason the auto-attach is.
            try? await writer.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0)
        }
    }

    // MARK: - Closing

    /// Detach and hang up.
    ///
    /// ⛔ NOTHING IS SENT ON DISCONNECT EITHER. The channel simply closes.
    ///
    /// The Lighthouse version wrote `Ctrl-b d` here so a tmux session would be detached
    /// rather than left with a dead client. That is thoughtful and it is still the app
    /// deciding to press a key on his machine. Under "100% dumb ass terminal" it goes.
    ///
    /// ⚠️ WHAT THIS COSTS, PLAINLY: closing without detaching leaves tmux holding a
    /// client that is gone. tmux reaps it, and a later attach works — but the window may
    /// stay sized to a phone that is no longer there until something resizes it. The
    /// cure is his to type: `tmux detach` before closing, or `tmux attach -d`.
    func disconnect() {
        closedDeliberately = true
        pump?.cancel()
        pump = nil
        writer = nil
        let client = self.client
        self.client = nil
        state = .idle
        Task { try? await client?.close() }
    }

    /// Reopen a session iOS killed while the app was in the background.
    ///
    /// ⛔ WHY THIS IS NOT "THE APP DECIDING TO CONNECT". Michael, 2026-09-13, walking from
    /// the MacBook to his bedroom with the phone locked: *"It didn't last being locked from
    /// the MacBook to my bedroom."* A backgrounded socket does not survive suspension — the
    /// far side never went anywhere, and tmux still holds the session. This restores a
    /// connection HE made; it does not make a new decision.
    ///
    /// ⚠️ AND IT REFUSES TO FIRE IF HE HUNG UP HIMSELF. `closedDeliberately` is the whole
    /// guard: a session he ended staying ended is the behaviour that makes the automatic
    /// case safe to have at all.
    func reconnectIfDropped() async {
        guard !closedDeliberately,
              !state.isLive,
              state != .connecting,
              let connection = lastConnection else { return }
        await connect(to: connection)
    }

    // MARK: - Plumbing

    /// Single-quote for the remote shell, so a session name containing a space survives
    /// as one argument. His is `MB Claude`.
    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Say what actually failed. A raw Citadel error names a channel, not a cause.
    private static func describe(_ error: Error) -> String {
        let raw = String(describing: error)
        if raw.contains("authentication") || raw.contains("Authentication") {
            return "Authentication failed — check the username and saved password."
        }
        if raw.contains("connect") || raw.contains("refused") || raw.contains("timed out") {
            return "Could not reach the Mac — check the host, the port, and that Remote Login is on."
        }
        return raw
    }
}
