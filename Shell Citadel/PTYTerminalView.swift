//
//  PTYTerminalView.swift
//  Shell Citadel
//
//  The terminal screen: a grid of cells, drawn from the emulator, with a composer.
//
//  ─────────────────────────────────────────────────────────────────────────────
//  ⛔ WHAT THIS REPLACES, AND WHY IT IS NOT A REFACTOR.
//
//  `TerminalView` renders a `ScrollView` of `TranscriptLine` — a log of commands and
//  their replies. That is a chat transcript wearing terminal colours: it cannot show a
//  full-screen program, a cursor, a spinner, or anything that redraws in place, because
//  there is no screen for those to redraw ON.
//
//  This draws a SCREEN. Rows by columns of cells, a cursor, and an ANSI parser moving
//  it. Michael, 2026-09-13: "i dont want you to fake it i want it to be a 100% terminal
//  connection."
//  ─────────────────────────────────────────────────────────────────────────────
//
//  ⚖️ AND IT IS DUMB, WHICH IS THE WHOLE REQUIREMENT: "i dont want server side
//  dependancies i want a 100% dumb ass terminal." Nothing here writes a file on his
//  machine, runs a command, or configures anything. It opens a shell and shows it.
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct PTYTerminalView: View {

    var tab: TerminalTab = TerminalTab()

    private var store = ConnectionStore.shared

    @State private var terminal = PTYTerminal()
    @State private var scrollback = TerminalScrollback()
    @State private var connection = Connection()
    @State private var draft = ""
    @State private var editing: Connection?

    /// ⛔ THE EDITOR EDITS A DRAFT, NOT THE STORE. This is why:
    ///
    /// The first version handed the editor a Binding whose setter called
    /// `store.save(updated)`. `save` normalises, normalising trims trailing whitespace,
    /// and the binding fired on EVERY KEYSTROKE — so the moment he pressed space at the
    /// end of a word it was removed before it could draw. Michael: "the space under
    /// attach to session does not allow spacebar."
    ///
    /// ⚠️ THE SANITISER WAS NEVER THE BUG, WHICH IS WHY FIXING IT DID NOT HELP. Trimming
    /// the ends of a finished value is right. Trimming the ends of a value that is still
    /// being typed makes a trailing space unreachable, and every field in the app that
    /// allows an interior space has the same trap.
    @State private var draftConnection = Connection()
    @State private var editingPassword = ""
    @State private var showingPicker = false

    @AppStorage("ptyFontSize") private var fontSize: Double = 16

    /// ⛔ THE LAST MACHINE HE USED, REMEMBERED ACROSS LAUNCHES. His ask, 2026-09-13: "on
    /// shell citadel in the connections can it stay persistent with the last connection
    /// used?"
    ///
    /// It defaulted to whichever connection happened to be first in the store, so every
    /// launch he had to re-pick — and with more than one machine saved, connecting without
    /// checking would reach the wrong one.
    ///
    /// ⚠️ THE ID, NOT THE INDEX. Positions move when a connection is added, renamed or
    /// deleted; the id survives all three. A remembered index would quietly point at a
    /// different machine.
    @AppStorage("lastConnectionID") private var lastConnectionID = ""

    @FocusState private var draftFocused: Bool

    @State private var lastScreenSize: CGSize = .zero
    @State private var cellSize: CGSize = .zero

    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// Coming back to the app is the moment to find out whether iOS kept the socket.
    @Environment(\.scenePhase) private var scenePhase

    /// The left strip handed back to the system's swipe-back, so the scroll gesture and
    /// the navigation gesture never contend for the same pixels.
    private static let leftEdgeReservedForNavigation: CGFloat = 44

    private var isLandscapePhone: Bool {
        #if os(iOS)
        verticalSizeClass == .compact
        #else
        false
        #endif
    }

    /// ⛔ READ IN THE BODY, NOT THROUGH A CLOSURE. Reading these here is what registers
    /// the observation; asking the controller through a stored closure does not, and the
    /// gesture then stays at whatever the first render decided — off.
    private var canScroll: Bool {
        terminal.state.isLive
            && terminal.emulator.mouseReporting
            && terminal.emulator.mouseSGR
    }

    private var font: Font {
        BundledFont.isAvailable
            ? .custom(BundledFont.familyName, size: fontSize)
            : .system(size: fontSize, design: .monospaced)
    }

    var body: some View {
        Group {
            if isLandscapePhone {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        screenView
                        keyRow
                        Divider()
                        composer
                    }
                    Divider()
                    verticalControlStrip
                }
            } else {
                VStack(spacing: 0) {
                    screenView
                    controlStrip
                    keyRow
                    Divider()
                    composer
                }
            }
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .onAppear {
            draftFocused = true
            if connection.host.isEmpty {
                if let saved = UUID(uuidString: lastConnectionID),
                   let remembered = store.connections.first(where: { $0.id == saved }) {
                    connection = remembered
                } else if let first = store.connections.first {
                    // Falls back rather than sitting empty — a deleted connection should
                    // leave him somewhere, not nowhere.
                    connection = first
                }
            }
            scrollback.sendRaw = { [weak terminal] bytes in terminal?.sendRaw(bytes) }
            scrollback.farSideInCopyMode = { [weak terminal] in
                terminal?.emulator.copyModeIndicatorVisible ?? false
            }
            scrollback.farSideWantsMouse = { [weak terminal] in
                guard let t = terminal else { return false }
                return t.state.isLive && t.emulator.mouseReporting && t.emulator.mouseSGR
            }
            scrollback.reportPoint = { [weak terminal] in
                guard let e = terminal?.emulator, e.cols > 0, e.rows > 0 else { return (1, 1) }
                return (max(1, e.cols / 2), max(1, e.rows / 2))
            }
        }
        .onChange(of: terminal.state) { _, newState in
            draftFocused = true
            if newState.isLive { pushSizeToFarSide() }
            if !newState.isLive { scrollback.forgetWithoutSending() }
            tab.title = connection.name.isEmpty ? "Terminal" : connection.name
            tab.isConnected = newState.isLive
        }
        .onChange(of: fontSize) { _, _ in remeasure() }
        .onChange(of: scenePhase) { _, phase in
            // ⚠️ ONLY ON RETURN, AND ONLY AFTER AN INVOLUNTARY DROP. The engine refuses if
            // he hung up himself, so this cannot reopen something he closed.
            guard phase == .active else { return }
            Task { await terminal.reconnectIfDropped() }
        }
        .sheet(isPresented: $showingPicker) {
            NavigationStack { connectionsSheet }
        }

    }

    // MARK: - Connections

    /// ⛔ THREE GESTURES, AND THEY ARE HIS SPEC, not iOS defaults chosen for me:
    /// *"after the sheet opens you can long press to edit or copy short press to select
    /// or swipe to delete."*
    ///
    /// ⚠️ SHORT PRESS SELECTS AND LEAVES. It does not connect. Choosing a machine and
    /// opening a session to it are different decisions, and merging them would mean a tap
    /// in a list reaches out over the network — which is exactly the kind of thing this
    /// app is being stripped of.
    private var connectionsSheet: some View {
        List {
            ForEach(store.connections) { c in
                Button {
                    connection = c
                    lastConnectionID = c.id.uuidString
                    showingPicker = false
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.name.isEmpty ? "Untitled" : c.name)
                            Text("\(c.username)@\(c.host):\(c.port)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if c.id == connection.id {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Long press. `contextMenu` IS the long press on iOS — binding a separate
                // gesture would fight the one the system already put there.
                .contextMenu {
                    Button("Edit") {
                        draftConnection = c
                        editingPassword = CredentialStore.password(for: c) ?? ""
                        editing = c
                    }
                    Button("Copy") {
                        var copy = c
                        copy.id = UUID()
                        copy.name = c.name.isEmpty ? "Copy" : "\(c.name) copy"
                        // ⚠️ THE PASSWORD IS NOT COPIED. Keychain entries are keyed per
                        // connection, and duplicating a secret silently is not something
                        // an app should do on a long press.
                        store.save(copy)
                        draftConnection = copy
                        editingPassword = ""
                        editing = copy
                    }
                }
            }
            // Swipe to delete.
            .onDelete { offsets in
                for index in offsets {
                    let doomed = store.connections[index]
                    _ = CredentialStore.delete(for: doomed)
                    store.remove(id: doomed.id)
                }
            }
        }
        .navigationTitle("Connections")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { showingPicker = false }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    var fresh = Connection()
                    fresh.name = "New connection"
                    store.save(fresh)
                    draftConnection = fresh
                    editingPassword = ""
                    editing = fresh
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(item: $editing, onDismiss: commitDraft) { _ in
            NavigationStack {
                ConnectionEditor(connection: $draftConnection, password: $editingPassword)
            }
        }
    }

    /// One save, when the editor closes. Normalising happens here and nowhere else, so a
    /// half-typed value is never tidied under his fingers.
    private func commitDraft() {
        store.save(draftConnection)
        if !editingPassword.isEmpty {
            _ = CredentialStore.save(password: editingPassword, for: draftConnection)
        }
        if draftConnection.id == connection.id {
            connection = draftConnection
        }
        editingPassword = ""
    }

    // MARK: - The screen

    private var screenView: some View {
        GeometryReader { geo in
            ZStack {
                Color(white: 0.06)

                if terminal.charsReceived == 0 {
                    Text(placeholder)
                        .font(font)
                        .foregroundStyle(.secondary)
                        .padding(10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else if terminal.emulator.nonBlankCells > 0 {
                    grid
                } else {
                    // Bytes arrived and the grid is empty. Showing the raw stream is ugly
                    // and it names which half is broken, which a black screen does not.
                    ScrollView {
                        Text(terminal.rawTail)
                            .font(font)
                            .foregroundStyle(Color.orange)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(6)
                    }
                    .defaultScrollAnchor(.bottom)
                }
            }
            #if os(iOS)
            .overlay(alignment: .trailing) {
                TwoFingerScrollCatcher(
                    lineHeight: cellSize.height > 0 ? cellSize.height : 16,
                    onScroll: { scrollback.scroll(lines: $0) },
                    onEnded: { }
                )
                .frame(width: max(geo.size.width - Self.leftEdgeReservedForNavigation, 1))
                .allowsHitTesting(canScroll)
            }
            .overlay(alignment: .top) {
                if scrollback.isActive {
                    HStack(spacing: 8) {
                        Image(systemName: "clock.arrow.circlepath")
                        Text("Scrollback")
                        Spacer()
                        Button("Live") { scrollback.end() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.thinMaterial)
                }
            }
            #endif
            .onChange(of: geo.size) { _, size in
                DispatchQueue.main.async { resize(for: size) }
            }
            .onAppear {
                let size = geo.size
                DispatchQueue.main.async { resize(for: size) }
            }
        }
    }

    /// ⛔ ONE GLYPH, ONE CELL, AT A COMPUTED x — never laid-out text.
    ///
    /// Rows drawn as `Text` lined up perfectly until a spinner (✽) or a box rule (─)
    /// appeared: neither exists in the mono face, iOS substitutes a font with a different
    /// advance width, and the row draws wider than its cells even though the CELL COUNT is
    /// right. It then shoves its neighbours out of position. A clipped cell cannot.
    private var grid: some View {
        Canvas(rendersAsynchronously: false) { context, _ in
            let cw = cellSize.width, ch = cellSize.height
            guard cw > 0, ch > 0 else { return }

            for (r, row) in terminal.emulator.grid.enumerated() {
                let y = CGFloat(r) * ch
                for (c, cell) in row.enumerated() {
                    let rect = CGRect(x: CGFloat(c) * cw, y: y, width: cw, height: ch)

                    let bg = cell.style.inverse ? cell.style.fg : cell.style.bg
                    if case .default = bg {
                        if cell.style.inverse {
                            context.fill(Path(rect), with: .color(.green))
                        }
                    } else {
                        context.fill(Path(rect), with: .color(resolve(bg, fallback: .green)))
                    }

                    if cell.ch == " " { continue }

                    let fgSource = cell.style.inverse ? cell.style.bg : cell.style.fg
                    var fg = resolve(fgSource, fallback: cell.style.inverse
                                     ? Color(white: 0.06) : Color.green)
                    if cell.style.faint { fg = fg.opacity(0.6) }

                    var text = Text(String(cell.ch)).font(font)
                    if cell.style.bold { text = text.bold() }
                    if cell.style.italic { text = text.italic() }
                    if cell.style.underline { text = text.underline() }

                    context.draw(text.foregroundColor(fg),
                                 at: CGPoint(x: rect.midX, y: rect.midY),
                                 anchor: .center)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }

    private func resolve(_ c: TerminalColor, fallback: Color) -> Color {
        switch c {
        case .default:            return fallback
        case .indexed(let i):     return TerminalPalette.color(i)
        case .rgb(let r, let g, let b):
            return Color(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255)
        }
    }

    // MARK: - Controls

    // REM  LIGHT OR DARK IS HIS USER'S CHOICE — his words, 2026-11-03, on the Mac in light mode: "i cant see them with my
    // REM  human eyes" · "they need to work light mode or dark mode we cant impose our light or dark mode preferences on the
    // REM  user". The strips were a fixed near-black (white 0.12) under glyphs drawn in the system text color: black on
    // REM  near-black in light mode, invisible. Now the strips and key caps use system-adaptive styles (.bar, primary at
    // REM  12%), so the glyphs read in either mode. The terminal screen itself stays dark — that is the terminal's content.

    /// ⚠️ THE CONTROL GLYPHS ARE BIG ON PURPOSE — 26pt portrait, 30pt landscape.
    /// He has said it twice, once per app: "those two glyps are too small but in the
    /// perfect spot!" and then here, "those glyphs lightning bolt and (...) are too
    /// small." They are the only controls on the screen and he taps them one-handed
    /// while holding the phone. Do not shrink them to fit a diagnostic.
    private var controlStrip: some View {
        HStack(spacing: 8) {
            Button(action: toggleConnection) {
                Label(statusLabel, systemImage: statusSymbol).labelStyle(.titleAndIcon)
            }
            .buttonStyle(.plain).font(.system(size: 26)).fixedSize().layoutPriority(1)
            .disabled(terminal.state == .connecting)

            Text(instruments)
                .font(.system(size: 10, design: .monospaced))
                .lineLimit(1).truncationMode(.tail)
                .foregroundStyle(.secondary).layoutPriority(-1)

            Spacer(minLength: 0)

            connectionsButton
            keyboardButton
            menuButton
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    /// ⛔ ORDER IS DELIBERATE: keyboard on top, Connect anchored at the BOTTOM past a
    /// Spacer. Landscape is short, and whatever gets squeezed off the edge must never be
    /// the one control the screen exists for.
    private var verticalControlStrip: some View {
        VStack(spacing: 10) {
            connectionsButton
            keyboardButton
            menuButton

            VStack(alignment: .leading, spacing: 2) {
                Text("\(terminal.emulator.cols)x\(terminal.emulator.rows)")
                Text(canScroll ? (scrollback.isActive ? "hist" : "scrl") : "off")
                Text("oob \(terminal.emulator.outOfRangeMoves)")
            }
            .font(.system(size: 8, design: .monospaced))
            .foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1)

            Spacer(minLength: 0)

            Button(action: toggleConnection) {
                Image(systemName: statusSymbol)
            }
            .buttonStyle(.plain).fixedSize().layoutPriority(1)
            .disabled(terminal.state == .connecting)
        }
        .font(.system(size: 30))
        .padding(.vertical, 12).padding(.horizontal, 6)
        .frame(width: 72).frame(maxHeight: .infinity, alignment: .top)
        .background(.bar)
    }

    /// ⛔ THE TELETYPE OPENS THE CONNECTIONS SHEET. One tap, no menu.
    ///
    /// His ruling, 2026-09-13, and he made it official in his own words — *"i am just
    /// making it official that i told you to put connection settings under a teletype
    /// glyph"* — then sharpened it: *"remove edit this connection and have the glyph oprn
    /// into the connections sheet."*
    ///
    /// ⚠️ IT IS A BUTTON, NOT A MENU. A menu holding one item is a tap that buys nothing,
    /// and this is the control he reaches for to change machines.
    ///
    /// ⚠️ AND THE GLYPH IS HIS OWN VOCABULARY, not an import from the old app. `teletype`
    /// is what a connection looks like on the connection cards, which was his
    /// embellishment: "you can embellish each card with teletype icons."
    private var connectionsButton: some View {
        Button { showingPicker = true } label: {
            Image(systemName: "teletype")
        }
        .buttonStyle(.plain).font(.system(size: 26)).fixedSize().layoutPriority(1)
    }

    private var keyboardButton: some View {
        Button { draftFocused.toggle() } label: {
            Image(systemName: draftFocused ? "keyboard.chevron.compact.down" : "keyboard")
        }
        .buttonStyle(.plain).font(.system(size: 26)).fixedSize().layoutPriority(1)
    }

    private var menuButton: some View {
        Menu {
            Button(terminal.state.isLive ? "Disconnect" : "Connect", action: toggleConnection)
            // The two keys a terminal is useless without and a phone keyboard cannot send.
            Button("Send Escape") { terminal.sendRaw("\u{1B}") }
            Button("Send Control-C") { terminal.sendRaw("\u{03}") }
            Divider()
            Button("Text Bigger") { fontSize = min(fontSize + 2, 24) }
            Button("Text Smaller") { fontSize = max(fontSize - 2, 12) }
            Divider()
            Button("Page Back") {
                scrollback.scroll(lines: max(terminal.emulator.rows - 1, 5))
            }
            .disabled(!canScroll)
            Button("Return to Live") { scrollback.end() }
                .disabled(!scrollback.isActive)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .buttonStyle(.plain).font(.system(size: 26)).fixedSize().layoutPriority(1)
    }

    /// ⌨️ THE KEYS A PHONE KEYBOARD DOES NOT HAVE.
    ///
    /// Michael, 2026-09-13, watching Claude Code offer a suggested command: *"this
    /// suggested command … is right arrow selected in the mac terminal, probably in sc on
    /// an ipas with magic keyboard but on the iphone there arn arrow keys."*
    ///
    /// ⛔ WITHOUT THESE THE TERMINAL CANNOT DRIVE A TUI AT ALL. Right arrow accepts a
    /// suggestion, up arrow walks history, the arrows move in copy-mode, and Escape is how
    /// you get out of anything. A terminal that can only send printable characters and
    /// Return is a text box.
    ///
    /// ⚠️ ONE THIN ROW, ALWAYS VISIBLE. Height is scarce — landscape with the keyboard up
    /// gave him six rows — but hiding these behind a menu costs two taps per keystroke,
    /// and these are pressed constantly rather than occasionally.
    private var keyRow: some View {
        HStack(spacing: 4) {
            keyCap("esc", "\u{1B}")
            keyCap("←", "\u{1B}[D")
            keyCap("↑", "\u{1B}[A")
            keyCap("↓", "\u{1B}[B")
            keyCap("→", "\u{1B}[C")
            keyCap("tab", "\t")
            keyCap("^C", "\u{03}")
            Button {
                terminal.acceptSuggestion()
                draftFocused = true
            } label: {
                Text("→⏎")
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .disabled(!terminal.state.isLive)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private func keyCap(_ label: String, _ bytes: String) -> some View {
        Button {
            terminal.sendRaw(bytes)
            // ⚠️ FOCUS IS NOT TAKEN. Tapping a key must not dismiss the keyboard or move
            // the caret out of the compose field, or every arrow press costs him a tap to
            // get back.
            draftFocused = true
        } label: {
            Text(label)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .disabled(!terminal.state.isLive)
    }

    // MARK: - The composer

    /// Single line, and Return does nothing — only Send sends. His ruling, 2026-09-13:
    /// "the return sennds the send should only send" and then "you can remove the return."
    private var composer: some View {
        HStack(spacing: 8) {
            TextField("Type here", text: $draft)
                .textFieldStyle(.plain)
                .font(font)
                .focused($draftFocused)
                #if os(iOS)
                .textInputAutocapitalization(.sentences)
                #endif
                .autocorrectionDisabled(false)
                // ⛔ THE BLUE KEY SENDS RIGHT-ARROW. His idea, 2026-09-13: "can the blue
                // checkmark key be addigned as a right arrow key?"
                //
                // It was doing nothing — Return was deliberately unbound so only Send
                // sends — and the single most common thing he needs is exactly one
                // keystroke: right arrow ACCEPTS the suggested command Claude Code offers.
                // A key that does nothing, given the job the thumb is already reaching for.
                //
                // ⚠️ IT DOES NOT SEND THE DRAFT, and that distinction is the point of the
                // earlier ruling: "the return sennds the send should only send." This sends
                // one arrow to the far side and leaves his text alone.
                // ⚠️ iOS OWNS THIS KEY'S GLYPH. He asked to "replace the check with the
                // right arrow key and the return key as a macro" — the ACTION is exactly
                // that since build 115, but a custom label cannot be drawn on the system
                // return key. `.go` is the closest word the system offers and it reads as
                // accept-and-run, where a checkmark read as "done typing".
                .submitLabel(.go)
                .onSubmit {
                    // Two keystrokes in one press: the arrow loads the suggestion, the
                    // Return runs it. Doing only the arrow left him still needing Enter,
                    // which was the whole complaint.
                    terminal.acceptSuggestion()
                    draftFocused = true
                }

            Button("Send", action: sendDraft)
                .buttonStyle(.borderedProminent)
                .disabled(!terminal.state.isLive)
        }
        .padding(8)
    }

    private func sendDraft() {
        let line = draft
        guard !line.isEmpty else { return }
        // Leaving history first: in copy-mode tmux eats characters as commands, and some
        // of them act. Gated on tmux's own indicator so a stale flag cannot inject a key.
        scrollback.endBeforeSending()
        terminal.send(line)
        draft = ""
        draftFocused = true
    }

    // MARK: - Status

    private var statusLabel: String {
        switch terminal.state {
        case .idle:       return "Connect"
        case .connecting: return "Connecting"
        case .live:       return "Live"
        // ⛔ "Disconnected", not "Failed" — his wording, 2026-09-13.
        //
        // The state is the same; the word is not. "Failed" reads as a verdict on the app
        // and tells him nothing to do. "Disconnected" says where he is, and the reason is
        // still printed on the screen underneath.
        case .failed:     return "Disconnected"
        }
    }

    private var statusSymbol: String {
        switch terminal.state {
        case .idle:       return "bolt.slash"
        case .connecting: return "bolt.badge.clock"
        case .live:       return "bolt.fill"
        case .failed:     return "bolt.trianglebadge.exclamationmark"
        }
    }

    /// ⛔ SILENT WHEN HEALTHY, LOUD WHEN NOT.
    ///
    /// It listed everything always — `in`, size, `ink`, `oob`, `scroll:`, `tx` — and the
    /// row truncates, so the numbers at the end were never on screen at all. Michael:
    /// "i dpnt see them in a display so do what you want."
    ///
    /// ⚠️ A DIAGNOSTIC NOBODY CAN READ IS WORSE THAN NONE: it costs the width that would
    /// have shown a control, and it gives false comfort that the instrument is there.
    /// `ink`, `oob` and `tx` each caught a real bug today and each is now boring — so they
    /// appear ONLY when they say something is wrong, and the row stays short otherwise.
    private var instruments: String {
        var parts = ["in \(terminal.charsReceived)",
                     "\(terminal.emulator.cols)x\(terminal.emulator.rows)"]

        // Bytes arrived but nothing was drawn — the signature of a wedged parser.
        if terminal.charsReceived > 0 && terminal.emulator.nonBlankCells == 0 {
            parts.append("ink 0 ⚠️")
        }
        // Cursor moves aimed outside the grid: the two sides disagree on the size.
        if terminal.emulator.outOfRangeMoves > 0 {
            parts.append("oob \(terminal.emulator.outOfRangeMoves) ⚠️")
        }
        // A key was tapped and the write was refused.
        if terminal.rawAttempts != terminal.rawWrites {
            parts.append("tx \(terminal.rawWrites)/\(terminal.rawAttempts) ⚠️")
        }
        if scrollback.isActive { parts.append("history") }
        if !terminal.lastNote.isEmpty { parts.append(terminal.lastNote) }
        return parts.joined(separator: "  ")
    }

    private var placeholder: String {
        switch terminal.state {
        case .idle:
            return connection.host.isEmpty
                ? "No connection chosen.\n\nUse the menu to pick one."
                : "Not connected.\n\nTap the lightning bolt to connect to \(connection.name.isEmpty ? connection.host : connection.name)."
        case .connecting: return "Connecting…"
        case .live:       return "Connected. Waiting for output…"
        case .failed(let why): return "Disconnected.\n\n\(why)"
        }
    }

    // MARK: - Actions

    private func toggleConnection() {
        if terminal.state.isLive {
            terminal.disconnect()
        } else {
            lastConnectionID = connection.id.uuidString
            Task { await terminal.connect(to: connection) }
        }
    }

    private func pushSizeToFarSide() {
        let e = terminal.emulator
        guard e.cols > 0, e.rows > 0 else { return }
        terminal.resizePTY(rows: e.rows, cols: e.cols)
        e.clearOutOfRange()
    }

    private func remeasure() {
        let size = lastScreenSize
        guard size.width > 0 else { return }
        DispatchQueue.main.async { resize(for: size) }
    }

    /// ⚠️ MEASURE THE FACE ACTUALLY DRAWN. Measuring with a different font than the one
    /// rendered gives a column count the screen cannot honour, and every row wraps.
    private func resize(for size: CGSize) {
        lastScreenSize = size
        #if canImport(UIKit)
        let probe = BundledFont.isAvailable
            ? (UIFont(name: BundledFont.familyName, size: fontSize)
               ?? UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular))
            : UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let cellW = ("0" as NSString).size(withAttributes: [.font: probe]).width
        let cellH = probe.lineHeight
        #else
        let probe = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let cellW = ("0" as NSString).size(withAttributes: [.font: probe]).width
        let cellH = probe.ascender - probe.descender + probe.leading
        #endif
        cellSize = CGSize(width: cellW, height: cellH)
        guard cellW > 0, cellH > 0 else { return }
        // Round down hard: a character's ADVANCE and its drawn width differ, and asking
        // for one column more than fits makes every row wrap, which destroys the grid
        // rather than clipping it.
        let cols = max(20, Int((size.width - 10) / cellW) - 1)
        let rows = max(6, Int(size.height / cellH))
        guard cols != terminal.emulator.cols || rows != terminal.emulator.rows else { return }
        terminal.emulator.resize(rows: rows, cols: cols)
        terminal.resizePTY(rows: rows, cols: cols)
        terminal.emulator.clearOutOfRange()
    }
}
