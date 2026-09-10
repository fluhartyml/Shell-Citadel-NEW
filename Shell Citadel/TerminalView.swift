//
//  TerminalView.swift
//  Shell Citadel
//
//  Roadmap step 1. Type a command, see the real answer, and `cd` sticks.
//
//  ⚠️ THE COMPOSER IS THE ONLY VIEW IN THIS APP THAT TAKES THE KEYBOARD (step 0.2).
//  There is no invisible key catcher here and there must never be one. The transcript
//  is a ScrollView of text — it is not focusable, it does not hold first responder, and
//  it cannot take the caret back off the field he is typing into. That single sentence
//  is the difference between this app and the one it replaced.
//

import SwiftUI
#if os(iOS)
import UIKit
#endif
import PhotosUI
#if os(iOS)
import VisionKit
#endif

struct TerminalView: View {
    /// What the tab bar shows for this terminal. See Tabs.swift.
    ///
    /// ⚠️ THE TERMINAL WRITES TO IT; NOTHING READS BACK. The connection, session and
    /// transcript stay here as @State, because that state is exactly what must survive a
    /// tab switch. Only the label and the light travel outwards.
    var tab: TerminalTab = TerminalTab()

    /// One store for the app — see ConnectionStore.shared for why tabs made this necessary.
    private var store = ConnectionStore.shared
    @State private var session = SSHSession()
    @State private var diagnostics = Diagnostics.shared
    @State private var spoken = SpokenOutput.shared
    @StateObject private var dictation = Dictation.shared

    @State private var connection = Connection()
    @State private var password = ""
    @State private var transcript: [TranscriptLine] = []

    /// Whether the editor currently open is showing a COPY, so the password field can
    /// say why it is empty. See `ConnectionEditor.isCopy`.
    @State private var editingIsCopy = false
    @State private var input = ""
    @State private var isConnected = false
    @State private var isBusy = false
    @State private var showingConnection = false
    @State private var showingEditor = false
    @State private var showingPassword = false
    @State private var showingAbout = false
    @State private var showingSettings = false
    @State private var light = LinkLight()
    @State private var replyTask: Task<Void, Never>?
    @State private var replyOffset = 0

    /// The live PTY, in Terminal mode only.
    ///
    /// ⚠️ IT IS NOT A VARIANT OF `replyTask`. That one polls a file and can be cancelled
    /// and restarted at will, because the file keeps its place. A PTY is a session: the
    /// far end has a shell with a working directory and a history, and cancelling this is
    /// hanging up, not pausing.
    @State private var rawTerminal: RawTerminal?
    @State private var rawTerminalTask: Task<Void, Never>?

    /// ⛔ REOPEN THE LAST CONNECTION ON LAUNCH — his ask, 2026-09-09 07:11:
    /// "what i want is a resume last connection so i don't have to manually find the
    /// connection and then connect".
    ///
    /// ⚠️ THIS IS THE OPPOSITE OF THE RULE DIRECTLY BELOW, AND HE OVERRULED IT KNOWINGLY.
    /// `tryResumeAfterReturn` refuses to reconnect on its own because he may be on
    /// cellular or in someone else's house. That reasoning still holds for a DROP. It
    /// does not hold for opening the app himself: tapping the icon IS the decision, and
    /// making him then hunt for the same card every morning is the friction he reported.
    ///
    /// ⚠️ PER-DEVICE, NOT SYNCED. Which host this phone last talked to is a fact about
    /// THIS device, the same line SyncedSettings draws for the mutes.
    /// ⛔ IN-FLIGHT DRAIN — his name for it, 2026-09-09, after asking for the technical
    /// term: "maybe 'inflight drain mode?'". Drain is the load-balancer word: let work
    /// already in flight finish, accept nothing new, then shut down.
    ///
    /// Two jobs, and he asked for them in that order:
    ///   1. FINISH THE SENTENCE. "let it keep talking after locking the phone and when it
    ///      stops talking, let it go to sleep." Everything already buffered is spoken,
    ///      and anything arriving before it drains is spoken too.
    ///   2. RIDE OUT AN ACCIDENTAL LOCK. "it doesnt disconnect the ssh if you accidentally
    ///      lock your screen it doesnt interupt." Coming back inside the window cancels
    ///      the stand-down entirely.
    @State private var drainTask: Task<Void, Never>?
    #if os(iOS)
    @State private var drainAssertion: UIBackgroundTaskIdentifier = .invalid
    #endif

    @AppStorage("lastConnectionID") private var lastConnectionID = ""
    @AppStorage("reopenLastConnection") private var reopenLastConnection = true

    /// One attempt per launch. Without this a failed auto-open would retry on every
    /// redraw, which is the battery drain `tryResumeAfterReturn` refuses to become.
    @State private var didTryReopen = false

    /// ⚠️ THE CONNECTION DOES NOT SURVIVE A LOCKED SCREEN. See `standDownForBackground()`.
    @Environment(\.scenePhase) private var scenePhase

    /// Set only when the app itself gave the connection up to go to the background, so a
    /// deliberate Disconnect is never undone by walking back into the room.
    @State private var resumeOnReturn = false

    // ⚠️ THE DEMO IS A REJECTION GUARD. See DemoMode.swift.
    @State private var isDemo = false
    @State private var demoTask: Task<Void, Never>?
    /// The real transcript, put back when the demonstration ends.
    @State private var transcriptBeforeDemo: [TranscriptLine] = []

    // The "+" beside the composer. Michael, 2026-08-25: "I want to add a plus next ti
    // the predictive text boxes to add a camera capture function" — "image or scan".
    /// A whole selection, not one photograph. → the picker below.
    @State private var pickedItems: [PhotosPickerItem] = []
    @State private var showingPhotoPicker = false
    @State private var showingCamera = false
    @State private var showingScanner = false

    @State private var settings = SyncedSettings.shared
    @Environment(\.colorScheme) private var scheme

    /// The face and size he chose, or the system monospaced face if he chose nothing.
    private var terminalFont: Font {
        settings.fontName.isEmpty
            ? .system(size: settings.fontSize, design: .monospaced)
            : .custom(settings.fontName, size: settings.fontSize)
    }

    /// ⚠️ HIS TEXT COLOUR FOR ORDINARY OUTPUT; THE SEMANTIC ONES STAY SEMANTIC.
    ///
    /// A failure has to stay orange and a status has to stay quiet even after he sets
    /// the text colour to something else, because those colours are carrying meaning
    /// rather than taste. Only `.output` and `.command` — the far end's own words, and
    /// his — take the colour he picked.
    /// ⚠️ TWO TEXT COLOURS, NOT ONE, AND THE DISTINCTION IS HIS.
    ///
    /// 2026-09-04: "for dark mode i wanted a dark green for my text and a lighter green
    /// for your text." What he typed and what came back are different things, and in a
    /// transcript that scrolls they need telling apart at a glance rather than by reading.
    ///
    /// Status and failure keep their own colours. Those are the app talking about itself
    /// — carrying meaning rather than taste — and a failure that took on his chosen green
    /// would stop looking like a failure.
    /// ⚠️ THE SYSTEM'S APPEARANCE, UNLESS HE IS PREVIEWING THE OTHER ONE. His ask
    /// 2026-09-05: picking a Light or Dark tab in Settings shows him those colours here
    /// straight away, and the next real system transition takes it back.
    /// → TerminalAppearance.swift
    private var effectiveScheme: ColorScheme {
        TerminalAppearance.shared.resolved(system: scheme)
    }

    /// The bottom of the transcript, for scrolling to. See `transcriptText`.
    private static let transcriptBottomID = "transcript-bottom"

    /// The most transcript lines held at once.
    ///
    /// ⛔ THIS EXISTS BECAUSE THE APP CLOSED ON HIM. Michael, 2026-09-07: "the text on
    /// thr iphone flooded the termina; screen and the app just closed."
    ///
    /// Build 89 made the transcript a single `Text` so a selection could cross lines —
    /// the right fix for the right problem — and gave up `LazyVStack` to do it. One
    /// `Text` is laid out WHOLE, so an unbounded transcript becomes an unbounded layout,
    /// and a flood took the app down within twenty minutes of it reaching his phone.
    ///
    /// ⚠️ THE COST WAS WRITTEN INTO THE COMMIT AND NOT HANDLED, WHICH IS THE ACTUAL
    /// FAULT. That commit says: "if it ever bites, the answer is to cap what is held, not
    /// to go back to islands." It bit. This is that cap, and the lesson is that naming a
    /// risk in a comment is not the same as containing it.
    ///
    /// 1200 lines is far past a readable scrollback and far short of what hurts to lay
    /// out. The oldest go first, which is the correct end to lose: the bottom is where
    /// the conversation is.
    private static let transcriptLimit = 1200

    /// The ONE door every transcript line goes through, so the cap cannot be forgotten
    /// at one of the twenty-five places that append.
    ///
    /// ⚠️ A CAP APPLIED AT THE CALL SITES WOULD BE A CAP WITH TWENTY-FIVE CHANCES TO BE
    /// MISSED — and the next line added would be the twenty-sixth. Same reasoning as the
    /// `ConnectionStore.save` normalisation and the post-commit build stamp: put the rule
    /// in the machinery, not in whoever remembers it next.
    private func appendTranscript(_ line: TranscriptLine) {
        transcript.append(line)
        if transcript.count > Self.transcriptLimit {
            transcript.removeFirst(transcript.count - Self.transcriptLimit)
        }
    }

    /// The whole transcript as ONE `Text`, so a selection can run across lines.
    ///
    /// Each line keeps its own colour by concatenation — `Text` + `Text` preserves the
    /// styling of each run — and the newline between them is part of the same string, so
    /// a copy comes out shaped the way it looked on screen.
    private var transcriptText: Text {
        // ⚠️ INDEXED, NOT COMPARED. The first draft asked `built == Text("")` to decide
        // whether to prepend a newline — leaning on SwiftUI's `Text` equality to answer a
        // question about position. The index knows it outright and cannot be surprised.
        transcript.enumerated().reduce(Text("")) { built, pair in
            // ⚠️ THE APPEARANCE SETTINGS ARE APPLIED HERE, AND IF THEY WERE NOT, THAT
            // SCREEN WOULD BE A LIE. A settings panel whose controls change nothing is
            // exactly the false green this rebuild exists to stop making.
            let run = Text(pair.element.text).foregroundColor(colour(for: pair.element.kind))
            return pair.offset == 0 ? run : built + Text("\n") + run
        }
    }

    private func colour(for kind: TranscriptLine.Kind) -> Color {
        let dark = effectiveScheme == .dark
        let pair = HexColor.shades(dark ? settings.darkYou : settings.lightYou,
                                   on: dark ? settings.darkBackground : settings.lightBackground)
        switch kind {
        case .command: return pair.yours
        case .output:  return pair.theirs
        case .status, .failure: return kind.color
        }
    }

    // MARK: - The microphone's four states
    //
    // ⚠️ HIS SPEC, 2026-09-05, VERBATIM: *"red for human mute, blue for standby
    // listening, yellow for a claude mute, and a wiggly green for dictating."*
    //
    // The colours carry two separate facts that were previously collapsed into one:
    // WHETHER the microphone is open, and WHO closed it. Red used to mean both "you
    // muted it" and "the app muted itself to speak", which is why pressing mic and
    // watching it go red read as a fault.
    //
    // ⚠️ AND GREEN NOW MEANS SOMETHING IT DID NOT BEFORE. Blue is armed and hearing
    // silence; green is armed and hearing HIM. That difference is the one that answers
    // "is this thing actually picking me up" without him having to speak and wait.

    /// Above this, the microphone is hearing something rather than room noise.
    private static let speakingLevel: Double = 0.06

    /// True while the app is holding the microphone shut in order to talk.
    private var micHeldForSpeech: Bool {
        !dictation.isListening && VoiceCoordinator.shared.owner == .speaking
    }

    /// True when the open microphone is actually picking up sound.
    private var micHearingSpeech: Bool {
        dictation.isListening && Double(dictation.level) > Self.speakingLevel
    }

    private var micSymbol: String {
        dictation.isListening ? "mic.fill" : "mic.slash"
    }

    private var micLabel: String {
        if micHearingSpeech { return "Dictating" }
        if dictation.isListening { return "Listening" }
        return micHeldForSpeech ? "Paused while speaking" : "Microphone muted"
    }

    /// Green hearing him, blue armed and quiet, yellow held by the app, red muted by him.
    private var micTint: Color {
        if micHearingSpeech { return .green }
        if dictation.isListening { return .blue }
        return micHeldForSpeech ? .yellow : .red
    }

    /// The wiggle. It scales with the live audio level, so the icon moves while he talks
    /// and sits still while it does not — which is the whole point of a level meter that
    /// is one glyph wide.
    private var micScale: CGFloat {
        guard dictation.isListening else { return 1 }
        return 1 + min(CGFloat(dictation.level) * 2.2, 0.45)
    }

    /// The composer's focus. The ONLY @FocusState in the app.
    @FocusState private var composerFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // ⚠️ THE STATUS ROW, DIRECTLY UNDER THE TOOLBAR — his placement: "the
                // connection status should be on the row below the sliders."
                //
                // It reads full width instead of competing for toolbar space, which is
                // what the waiting clock needs: the seconds change once a second and a
                // number that resizes its own container is a number that makes the row
                // twitch. Here it has room to count without moving anything.
                HStack {
                    LinkLightView(light: light)
                    Spacer()
                    // ⚠️ CONNECT LIVES HERE NOW, AND iOS FORCED THE ISSUE — CORRECTLY.
                    //
                    // With six items in the toolbar a phone collapses the overflow into
                    // a "..." menu, and the one it hid was About: "the about info is
                    // hidden behind a truncated dot dot dot." That is the same "..." he
                    // pointed at earlier without either of us knowing what it was.
                    //
                    // Moving Connect down is not a workaround for the crowding, it is
                    // where the button should always have been: this row reports the
                    // state of the link, and this button is the one control that changes
                    // it. The report and the switch belong together, and the toolbar is
                    // left holding only things that open something.
                    Button(isConnected ? "Disconnect" : "Connect") {
                        Task { await toggleConnection() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(isConnected ? .red : .accentColor)
                    .disabled(isBusy || connection.host.isEmpty || connection.username.isEmpty)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(.bar)
                Divider()

                // ⚠️ ALWAYS ON SCREEN WHILE THE DEMO RUNS, AND THERE IS NO WAY TO CLOSE
                // IT. A simulation somebody could mistake for a real connection is both
                // a rejection reason and a lie. It says "not connected" in plain words
                // rather than "demo", because that is the thing the reader must not be
                // wrong about.
                if isDemo {
                    HStack {
                        Text(DemoMode.banner)
                            .font(.footnote.weight(.semibold))
                        Spacer()
                        // ⚠️ THIS DOES NOT DISMISS THE NOTICE, IT ENDS THE STATE THE
                        // NOTICE REPORTS. Rule 1 says the banner is never dismissible,
                        // and it is not: there is no way to be in the simulation without
                        // this bar on screen. But a demonstration with no exit is a trap
                        // — the reviewer who wants to try their own machine next has to
                        // force-quit — so ending the simulation has to be one tap, and
                        // the bar goes away because the simulation did.
                        Button("End") { endDemo() }
                            .font(.footnote.weight(.semibold))
                            .buttonStyle(.borderless)
                            .foregroundStyle(.black)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.orange)
                    .foregroundStyle(.black)
                }
                // ⚠️ A FRESH TAB SHOWS THE CARDS, THE WAY A NEW BROWSER TAB SHOWS
                // FAVOURITES. Once this tab has connected even once it keeps its
                // transcript, because that is its history and replacing it with a
                // start page would throw away what he came back to read.
                if tab.isFresh && !isConnected && transcript.isEmpty {
                    ConnectionCards(
                        connections: store.connections,
                        currentID: isConnected ? connection.id : nil,
                        onPick: { picked in
                            // ⚠️ ONLY ASKS WHEN THERE IS SOMETHING TO LOSE. On a fresh
                            // tab there is no live session, so picking a card simply
                            // opens it — the prompt would be a question with one answer.
                            connection = picked
                            password = CredentialStore.password(for: picked) ?? ""
                            Task { await toggleConnection() }
                        },
                        // ⚠️ STRAIGHT TO THE EDITOR, NOT TO THE LIST. This button only
                        // exists when the list is empty, so sending him to it would be
                        // sending him somewhere with nothing on it.
                        onNew: {
                            connection = Connection()
                            password = ""
                            editingIsCopy = false
                            showingEditor = true
                        },
                        onEdit: { picked in
                            connection = picked
                            password = CredentialStore.password(for: picked) ?? ""
                            editingIsCopy = false
                            showingEditor = true
                        },
                        onDelete: { store.remove(id: $0.id) },
                        // ⚠️ THE COPY IS NOT SAVED UNTIL HE CONFIRMS THE EDITOR.
                        // Writing it to the store here would put a second identical card
                        // in the list the instant the menu is tapped — and if he backed
                        // out, it would stay there. The editor's own Save is the one door.
                        onCopy: { picked in
                            connection = picked.copied()
                            password = ""
                            editingIsCopy = true
                            showingEditor = true
                        })
                } else {
                    transcriptView
                }
                Divider()
                composer
            }
            .navigationTitle(connection.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            // ⚠️ THE ORDER IS HIS, STATED CONTROL BY CONTROL, 2026-09-04: "the phone
            // to the far left and the mic the speaker then the (i) far right", with the
            // connection status "on the row below".
            //
            // It reads as one sentence left to right: how you get there, whether it can
            // hear you, whether it can talk to you, how it is set up, what it is. The
            // status came OUT of this row because a state is not an action — it sat among
            // five buttons looking like a sixth, and it is the one thing here you never
            // press.
            .toolbar {
                // ⚠️ SLIDERS FIRST, THEN THE PHONE. His correction, 2026-09-04: "no
                // the slider then the phone to the far left." Settings is the outer
                // container and the connection sits inside it, so the wider thing leads.
                ToolbarItem(placement: .navigation) {
                    Button { showingSettings = true } label: {
                        Label("Settings", systemImage: "slider.horizontal.3")
                    }
                }
                ToolbarItem(placement: .navigation) {
                    Button { showingConnection = true } label: {
                        // ⚠️ HIS PICK: "phone connection fill for connections cards."
                        // A handset with signal arcs — a modem reaching out, which is
                        // what this sheet sets up. It also stops this button and Settings
                        // drawing the same sliders glyph, which he spotted the moment
                        // both were on screen.
                        Label("Connection", systemImage: "phone.connection.fill")
                    }
                }
                // ⚠️ THE MICROPHONE AND THE SPEAKER ARE A PAIR AND STAY ADJACENT.
                // "a mic is supposed to be next to the speaker." They are the two halves
                // of talking to it, and apart, "is it listening?" and "is it talking?"
                // were answered in different places.
                ToolbarItem(placement: .automatic) {
                    Button {
                        if dictation.isListening {
                            dictation.stop()
                            VoiceCoordinator.shared.didStopListening()
                        } else {
                            VoiceCoordinator.shared.willListen()
                            dictation.start()
                        }
                    } label: {
                        Label(micLabel, systemImage: micSymbol)
                            .scaleEffect(micScale)
                            .animation(.easeOut(duration: 0.12), value: micScale)
                    }
                    .tint(micTint)
                }
                ToolbarItem(placement: .automatic) {
                    // ⚠️ ONE TAP, ALWAYS REACHABLE. Whether the room is quiet changes
                    // minute to minute, and burying this in a settings sheet means it is
                    // still talking while he is deciding where to find the switch.
                    Button {
                        spoken.isEnabled.toggle()
                    } label: {
                        Label("Speak output",
                              systemImage: spoken.isEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    }
                    .tint(spoken.isEnabled ? .accentColor : .red)
                }
                ToolbarItem(placement: .automatic) {
                    Button { showingAbout = true } label: {
                        Label("About", systemImage: "info.circle")
                    }
                }
            }
            .sheet(isPresented: $showingConnection) {
                ConnectionSheet(
                    store: store,
                    isConnected: isConnected,
                    currentID: isConnected || !tab.isFresh ? connection.id : nil,
                    onPick: { picked in
                        connection = picked
                        password = CredentialStore.password(for: picked) ?? ""
                        Task { await toggleConnection() }
                    },
                    onEdit: { picked in
                        connection = picked
                        password = CredentialStore.password(for: picked) ?? ""
                        editingIsCopy = false
                        showingEditor = true
                    },
                    onNew: {
                        connection = Connection()
                        password = ""
                        editingIsCopy = false
                        showingEditor = true
                    },
                    onCopy: { picked in
                        connection = picked.copied()
                        password = ""
                        editingIsCopy = true
                        showingEditor = true
                    })
            }
            .sheet(isPresented: $showingPassword) {
                PasswordFirst(connection: connection) { chosen, typed in
                    connection = chosen
                    password = typed
                    Task { await toggleConnection() }
                }
            }
            .sheet(isPresented: $showingEditor) {
                NavigationStack {
                    ConnectionEditor(connection: $connection, password: $password, isCopy: editingIsCopy)
                        // Same reason as About: a Mac sheet sizes to its content and a
                        // Form has no natural size, so it collapses without this.
                        #if os(macOS)
                        .frame(minWidth: 480, idealWidth: 560, minHeight: 560, idealHeight: 680)
                        #endif
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") {
                                    store.save(connection)
                                    _ = CredentialStore.save(password: password, for: connection)
                                    showingEditor = false
                                }
                            }
                        }
                }
            }
            // ⚠️ DORMANCY. Leaving a tab stops the WORK, never the SESSION — the SSH
            // connection stays up, and only the file tailing and the heartbeat stop.
            // Coming back resumes from the byte offset the reply channel already keeps,
            // so the gap fills in order and nothing written while he was away is lost.
            // ⚠️ SOMEBODY HAS TO DELIVER WHAT DICTATION SAYS. `notice()` set a property
            // and called `onNotice`, and NOTHING in the app read either — so the sentence
            // explaining how hands-free works was being written and dropped on every
            // unmute. He noticed its absence: "the unmute of the mic doesnt do that
            // preamble thing."
            //
            // It goes to both places on purpose. Spoken, because his hands and eyes are
            // busy — that is the whole reason the microphone is on. Written, because
            // audio is gone the moment it is said and a transcript can be scrolled back.
            .onAppear {
                tryReopenLastConnection()
                dictation.onNotice = { sentence in
                    appendTranscript(.init(kind: .status, text: sentence))
                    SpokenOutput.shared.announce(sentence)
                }
            }
            .onChange(of: tab.isFrontmost) { _, front in
                if front {
                    if isConnected {
                        light.start(pinging: session)
                        // ⚠️ ATTACH IS A PTY NOW, NOT A FILE POLL. His correction,
                        // 2026-09-09 21:05, and it reframed the whole build:
                        // *"shell citadels whole purpose is to talk to cli claude so i
                        // can talk to you remotely. i dont really use terminal if i dont
                        // have to, tmux session is as basic as i go."*
                        //
                        // I had put the PTY behind a THIRD mode and left Attach on the
                        // hook — which handed him a bare shell in the one mode he does
                        // not want and left the delay in the one he lives in.
                        if connection.mode == .tmux || connection.mode == .terminal {
                            startRawTerminal()
                        }
                    } else {
                        // A tab that was not frontmost when he came back stayed down on
                        // purpose — reconnecting every tab at once would be a stampede.
                        // It gets its turn when he actually looks at it.
                        // ⛔ CAME BACK INSIDE THE WINDOW — the accidental lock. Cancel the
                    // pending stand-down and carry on as if nothing happened. That is the
                    // whole point of the grace period.
                    if drainTask != nil {
                        drainTask?.cancel()
                        drainTask = nil
                        endDrainAssertion()
                        Diagnostics.shared.record(.app, "in-flight drain cancelled · returned inside the window · \(tab.title)")
                        return
                    }
                    tryResumeAfterReturn()
                    }
                    Diagnostics.shared.record(.app, "tab awake \u{00B7} \(tab.title)")
                } else {
                    replyTask?.cancel()
                    replyTask = nil
                    light.stop()
                    Diagnostics.shared.record(.app, "tab dormant \u{00B7} \(tab.title)")
                }
            }
            // ⚠️ WHEN THE SCREEN LOCKS, LET THE CONNECTION GO ON PURPOSE.
            //
            // Michael, 2026-09-07: "it harns when i lock my screen relocate in my home
            // and unlock my iphone. i habe to swipe ip to exit relaunch and tap connect."
            //
            // Locking the screen backgrounds the app and iOS suspends it; moving through
            // the house hands him to a different access point. Either one kills the TCP
            // socket underneath the SSH session, and NOTHING here noticed — `isConnected`
            // stayed true, so the button offered "Disconnect" over a connection that no
            // longer existed, while the link light had already gone down. Two answers to
            // one question, and the one the button trusted was the wrong one.
            //
            // Worse than the wrong label: `SSHSession` is an actor, and its `run` reads a
            // response stream while holding actor isolation. Against a socket that is
            // gone the read never returns and never throws — so the actor is wedged, and
            // every later call queues behind it forever, `close()` included. That is why
            // force-quitting was the only way out.
            //
            // So the fix is to stand down BEFORE the suspend, while the socket is still
            // alive and the actor still answers. Tear it down here and the app comes back
            // honest: the button says Connect, and one tap works.
            //
            // ⛔ `.background` ONLY, never `.inactive`. Pulling down Control Center, the
            // app switcher and an incoming call banner are all `.inactive`, and dropping
            // his session for those would be a worse bug than this one.
            //
            // ⛔ AND IT DOES NOT RECONNECT BY ITSELF. Coming back on cellular, or in
            // someone else's house, reconnecting is his decision to make.
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .background:
                    guard isConnected else { return }
                    // ⛔ FINISH THE SENTENCE, THEN STAND DOWN. His instruction,
                    // 2026-09-09: "let it keep talking after locking the phone and when
                    // it stops talking, let it go to sleep."
                    //
                    // Locking the phone mid-reply used to cut the speech off in the
                    // middle of a word. The `audio` background mode lets the utterance
                    // run to its end; the stand-down then happens on the way out.
                    //
                    // ⚠️ THIS IS THE HONEST USE OF THAT BACKGROUND MODE, and the reason
                    // the previous attempt was abandoned. Build 95 held the audio session
                    // open through the SILENCE to keep the connection alive. It did not
                    // work — an active session does not keep an app alive, only playing
                    // audio does — and the socket died anyway with NIOSSHError 1. Making
                    // it work would mean playing silence for hours, which is exactly what
                    // Guideline 2.5.4 exists to refuse. Here the audio plays because
                    // there is something to say, and stops when there is not.
                    beginInFlightDrain()
                case .active:
                    // ⚠️ COMING BACK IS THE OTHER HALF, AND HE ASKED FOR IT BY NAME:
                    // "reconnect auto and get back to where you left off" (2026-09-07).
                    // He had just switched to a security camera and come back: "i MUST be
                    // able to switch apps."
                    //
                    // Resuming where he left off costs nothing extra — `replyOffset` has
                    // always been carried across, and `replyLines(startingAtByte:)` picks
                    // up from it, so the Mac's file fills the gap in order. What was
                    // missing was anything that asked it to.
                    tryResumeAfterReturn()
                default:
                    break
                }
            }
            .onChange(of: connection.title) { _, new in tab.title = new }
            .onChange(of: isConnected) { _, live in
                tab.isConnected = live
                if live {
                    tab.isFresh = false
                    // Remembered on SUCCESS only. A connection that failed is kept by the
                    // store for proofreading, but reopening into it every launch would
                    // hand him the same error before he had asked for anything.
                    lastConnectionID = connection.id.uuidString
                }
            }
            .sheet(isPresented: $showingSettings) { SettingsView() }
            .sheet(isPresented: $showingAbout) {
                AboutView(onStartDemo: startDemo)
            }
            // ⚠️ MANY AT ONCE, NOT ONE AT A TIME. His ask, 2026-09-05: "picture select
            // needs to let me pick multiple and not one at a time." Sending a set of
            // photographs meant reopening the picker for each one — and he takes them in
            // batches, so the old way charged him the whole gesture per picture.
            //
            // No `maxSelectionCount`, deliberately: a cap here is a number I would be
            // inventing, and the real limits are his patience and the far end's disk.
            .photosPicker(isPresented: $showingPhotoPicker, selection: $pickedItems, matching: .images)
            .onChange(of: pickedItems) { _, items in
                guard !items.isEmpty else { return }
                Task {
                    // Cleared first so a second selection while these are still sending
                    // is not treated as a change back to the same list.
                    let batch = items
                    pickedItems = []

                    // ⚠️ ONE AT A TIME OVER THE WIRE, IN THE ORDER HE PICKED THEM. The
                    // choosing is parallel; the sending is not. Each upload names its
                    // file back to him, and interleaved uploads would make that record
                    // unreadable — and out of order, which for a set of scanned pages is
                    // the difference between a document and a pile.
                    for (index, item) in batch.enumerated() {
                        let position = batch.count > 1 ? " (\(index + 1) of \(batch.count))" : ""

                        guard let data = try? await item.loadTransferable(type: Data.self) else {
                            appendTranscript(.init(kind: .failure,
                                                    text: "That picture could not be read\(position)."))
                            continue   // ⚠️ NOT `return` — one bad photo must not silently
                                       // cancel the rest of a batch he selected.
                        }
                        #if os(iOS)
                        guard let image = UIImage(data: data), let jpeg = PhotoSend.prepare(image) else {
                            appendTranscript(.init(kind: .failure,
                                                    text: "That picture could not be prepared\(position)."))
                            continue
                        }
                        await sendImage(jpeg)
                        #else
                        await sendImage(data)
                        #endif
                    }
                }
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $showingCamera) {
                CameraCapture(onCapture: { image in
                    showingCamera = false
                    guard let jpeg = PhotoSend.prepare(image) else { return }
                    Task { await sendImage(jpeg) }
                }, onCancel: { showingCamera = false })
                .ignoresSafeArea()
            }
            .fullScreenCover(isPresented: $showingScanner) {
                DocumentScanner(onScan: { pages in
                    showingScanner = false
                    Task {
                        // In order, one at a time. A two-sided form sent as one page is
                        // a form with half of it missing.
                        for page in pages {
                            guard let jpeg = PhotoSend.prepare(page) else { continue }
                            await sendImage(jpeg)
                        }
                    }
                }, onCancel: { showingScanner = false })
                .ignoresSafeArea()
            }
            #endif
        }
        .onAppear {
            restore()
            // One place decides who owns the audio path — register the microphone with
            // it so speech can silence the mic without either file importing the other.
            dictation.registerWithCoordinator()
            dictation.onUtterance = { text in
                input = text
                // ⚠️ MARKS THIS SEND AS SPOKEN. His idea, 2026-09-05: the tag should say
                // whether a message was dictated or typed — "HF or no other, assume always
                // typed unless the HF tag." It is not cosmetic: a dictated line carries
                // transcription errors and a typed one does not, so the far end needs to
                // know which kind of scrutiny to apply to the words it just received.
                Task { await send(wasDictated: true) }
            }
            dictation.onCancelled = {
                input = ""
                appendTranscript(.init(kind: .status, text: "Scratched."))
            }
        }
        // What he is saying, shown as it is recognised. Without this the pause is a
        // guessing game: he cannot tell whether it heard him until it has already sent.
        .safeAreaInset(edge: .bottom) {
            if dictation.isListening, !dictation.partial.isEmpty {
                Text(dictation.partial)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.bottom, 4)
            }
        }
    }

    // MARK: - Pieces

    /// The padding around the transcript text, named once so the measurement below and
    /// the layout above cannot drift apart.
    private static let transcriptInsets = (horizontal: 16.0, top: 8.0)

    /// Hands the usable text area to whoever is counting characters — Settings, today.
    private func reportViewport(_ size: CGSize) {
        TerminalGeometry.shared.report(
            CGSize(
                width: max(0, size.width - Self.transcriptInsets.horizontal * 2),
                height: max(0, size.height - Self.transcriptInsets.top)
            )
        )
    }

    private var transcriptView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // ⚠️ ONE `Text`, NOT ONE PER LINE — AND THAT IS THE WHOLE FIX.
                //
                // Michael, 2026-09-07: "fix the select across lines." He had tried to
                // send me what was on his screen and the phone would only let him
                // highlight a single line: "it was a line but it only let me highlight
                // 'Paused — the app went to the background...'".
                //
                // A selection cannot cross a view boundary. Every line was its own `Text`
                // with its own `.textSelection(.enabled)`, so every line was its own
                // island. Nothing was broken — the structure simply made a multi-line
                // copy impossible, which is exactly the copy he needs, because copying
                // the screen is how he hands me evidence.
                //
                // `Text` + `Text` keeps each run's own colour, so the kinds still read
                // apart — commands, output, status, failure — while the whole block is a
                // single selectable stretch.
                //
                // ⛔ NOT A `UITextView`. It would give a richer selection and it would
                // also be FOCUSABLE, and this file's first rule is that the transcript
                // "does not hold first responder, and it cannot take the caret back off
                // the field he is typing into. That single sentence is the difference
                // between this app and the one it replaced."
                //
                // ⚠️ THE COST, STATED RATHER THAN DISCOVERED LATER: this gives up
                // `LazyVStack`. One `Text` is laid out whole, so a very long session
                // costs more to render than a lazy list did. Acceptable at the size a
                // conversation reaches; if it ever bites, the answer is to cap what is
                // held, not to go back to islands.
                VStack(alignment: .leading, spacing: 6) {
                    transcriptText
                        .font(terminalFont)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    // The scroll target. With one Text there are no per-line ids left to
                    // aim at, so the bottom is an anchor of its own.
                    Color.clear.frame(height: 1).id(Self.transcriptBottomID)
                }
                .padding(.horizontal, Self.transcriptInsets.horizontal)
                .padding(.top, Self.transcriptInsets.top)
                // ⚠️ THE WRAP WIDTH IS THE SCREEN NOW, AND THAT IS THE WHOLE CHANGE.
                //
                // This used to be `columns × size × 0.6` — a stored column count times a
                // guess at how wide a monospaced character is. Michael's rule of
                // 2026-09-05 turns that around: the SIZE is what he sets, and the column
                // count is however many fit. So there is nothing left to constrain here;
                // the text uses the width it has, and Settings reports what that came to.
                //
                // Removing this frame is what makes the number in Settings true. Leaving
                // it would have meant a readout of a width the text was not using.
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // ⚠️ THE BACKGROUND FOLLOWS THE PREVIEW TOO. He asked for "just the terminal
            // text", and taking that literally would draw the Light text colour on the
            // Dark background — black on near-black, unreadable, and useless as a
            // preview of the thing he is editing. The pair is what an appearance is.
            .background(HexColor.color(effectiveScheme == .dark ? settings.darkBackground : settings.lightBackground))
            // ⚠️ THIS IS WHERE THE COLUMN AND LINE COUNTS COME FROM. Settings divides
            // this by the size of one character — so it must be the area text is really
            // drawn into, with the padding taken off, or the numbers would be generous
            // by two characters and one line.
            //
            // Measured rather than assumed, and re-measured on every layout: a window
            // drag, a rotation and the keyboard appearing all change it while the
            // Settings sheet may be open reading it.
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { reportViewport(proxy.size) }
                        .onChange(of: proxy.size) { _, new in reportViewport(new) }
                }
            )
            .onChange(of: transcript.count) { _, _ in
                withAnimation { proxy.scrollTo(Self.transcriptBottomID, anchor: .bottom) }
            }
        }
    }

    private var composer: some View {
        HStack(spacing: 8) {
            // ⚠️ A MENU, NOT A BUTTON THAT GUESSES. A page and a cable want different
            // capture paths — the document scanner hunts for edges a cable does not
            // have — and choosing wrong wastes a photograph he had to get into position
            // to take.
            Menu {
                Button {
                    showingPhotoPicker = true
                } label: {
                    // ⚠️ NAMES THE SOURCE, NOT THE CONTENT. It read "Photo or
                    // screenshot", and he caught what that implies: "screenshot implies
                    // that is a screenshot button." Every other item in this menu is an
                    // action the app performs — take a picture, scan a document — so a
                    // noun sitting among them gets read as one too.
                    //
                    // "Photos" is where it looks, and it is Apple's own user-facing word
                    // \u{2014} the API is PHPhotoLibrary, but Settings \u{203A} Privacy
                    // calls it Photos, and matching the system is worth more than a name
                    // I preferred. His call: "photos".
                    Label("Photos", systemImage: "photo.on.rectangle")
                }
                #if os(iOS)
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button {
                        showingCamera = true
                    } label: {
                        Label("Take a picture", systemImage: "camera")
                    }
                }
                if VNDocumentCameraViewController.isSupported {
                    Button {
                        showingScanner = true
                    } label: {
                        Label("Scan a document", systemImage: "doc.viewfinder")
                    }
                }
                #endif
            } label: {
                Image(systemName: "plus.circle.fill").font(.title2)
            }
            .disabled(!isConnected || isBusy)

            // ⚠️ THE MICROPHONE USED TO BE HERE AND IS NOW IN THE TOOLBAR, BESIDE THE
            // SPEAKER — his placement. It is not duplicated: two controls driving one
            // piece of state is the same mistake as the two identical sliders glyphs he
            // caught earlier, except this pair could disagree on screen while agreeing
            // underneath, which is worse.

            // ⚠️ THE EMPTY BOX IS THE INSTRUCTION. "Not connected" states a problem and
            // offers nothing; `ssh user@server.local` is the answer to it, sitting in the
            // place you would type the answer. He noticed it was gone before he noticed
            // the feature was — 2026-09-04: "in the typing bar where it says not
            // connected you used to have ssh user@servername.local."
            TextField("",
                      text: $input,
                      prompt: Text(isConnected ? "Type a command" : "ssh user@server.local")
                          // ⚠️ THE HINT MUST FIT, WHOLE. Truncated to
                          // "ssh user@server.loc..." it stops being an example and
                          // becomes a puzzle — the part it cuts is the part that says
                          // .local, which is the whole point of the suggestion.
                          .font(.system(.callout, design: .monospaced)))
                // ⚠️ THE COMPOSER TAKES HIS FONT TOO. It did not, which is most of why
                // "the font sizes dont change" — the size was applied to transcript lines
                // only, so on a screen with little output there was nothing to see change.
                .font(terminalFont)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                // ⚠️ NO `.autocorrectionDisabled()` HERE, AND ITS ABSENCE IS THE FEATURE.
                //
                // Michael, 2026-09-07: "now add spell check and suggestive text" — and
                // from 2026-09-06: "we need to get the predictive tect and spellchecking
                // back on shell citadel next", then immediately "well not autocorrect
                // because i turn that off in settings."
                //
                // That reads like three switches and in UIKit it is nearly one.
                // `.autocorrectionDisabled()` sets `autocorrectionType = .no`, which does
                // not merely stop corrections — it takes the QuickType predictions and the
                // spell-check underlines with it. One modifier was switching off all three
                // of the things he asked about, which is why they vanished together in the
                // rebuild from an empty project.
                //
                // ⭐ THE ANSWER IS TO SET NOTHING. Left at `.default`, the field DEFERS TO
                // THE DEVICE: Settings > General > Keyboard > Auto-Correction. He has that
                // off, so he gets no autocorrect — because HE turned it off, not because
                // this app decided for him — while spell check and predictions come back.
                //
                // ⚠️ AND IT IS THE AGNOSTIC CHOICE, NOT A SETTING TUNED TO HIS PHONE.
                // Anyone who wants autocorrect in a terminal composer gets it; anyone who
                // does not, does not. Hard-coding either answer would be this app
                // overruling the keyboard preference its user already stated once.
                //
                // ⛔ THE OTHER FIELDS KEEP THEIR `.autocorrectionDisabled()`. Hostnames,
                // account names and passwords are not prose, and a correction there is
                // silent corruption — the missing `l` in michaelfuharty cost him an
                // afternoon, and that was a typo nobody helped him make.
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .focused($composerFocused)
                // ⚠️ TYPABLE WHILE DISCONNECTED, AND THAT IS THE WHOLE POINT.
                //
                // This read `.disabled(!isConnected || isBusy)`, which made the ssh-line
                // feature unreachable by construction: the box invites you to type
                // `ssh user@server.local` and then refuses the keystrokes, because the
                // only way to reach it is from the state where it is switched off.
                //
                // Only busy disables it now. A disconnected composer is exactly when he
                // has something to say to it.
                .disabled(isBusy)
                .onSubmit { Task { await send() } }
                // Recording the focus change is the whole of step 0.3 in one line: the
                // question "who has the keyboard" now has an answer that is written
                // down rather than inferred from a blinking cursor.
                .onChange(of: composerFocused) { _, focused in
                    diagnostics.focusChanged(to: focused ? "composer" : "none")
                }

            Button {
                Task { await send() }
            } label: {
                Image(systemName: "arrow.up.circle.fill").font(.title2)
            }
            // Same reasoning as the field: the arrow has to work while disconnected,
            // or the ssh line has no way to be submitted.
            .disabled(isBusy || input.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(10)
    }

    // MARK: - Doing things

    /// The source tag. More than one app types into the same session, and without this
    /// Claude cannot tell which one he is speaking from.
    static var sourceTag: String {
        #if os(macOS)
        "SC-Mac"
        #else
        "SC"
        #endif
    }

    /// Follows the reply file so what Claude says arrives on its own, without being
    /// asked for. Cancelled and restarted with the connection, never left running.
    /// The size to open the PTY at, from the real laid-out viewport and his font.
    ///
    /// ⚠️ 80×24 IS THE FALLBACK AND IT IS A REAL ANSWER, NOT A PLACEHOLDER. If the view
    /// has not been measured yet the honest thing is the historic default rather than a
    /// number derived from `.zero`, which would tell the far end to wrap at nothing.
    private func ptySize() -> (cols: Int, rows: Int) {
        let viewport = TerminalGeometry.shared.viewport
        guard TerminalGeometry.shared.isMeasured else { return (80, 24) }
        let cols = TerminalMetrics.columns(across: viewport.width,
                                           fontName: settings.fontName,
                                           size: settings.fontSize)
        let rows = TerminalMetrics.lines(down: viewport.height,
                                         fontName: settings.fontName,
                                         size: settings.fontSize)
        return (max(20, cols), max(5, rows))
    }

    /// Opens the PTY and pours it into the transcript as it arrives.
    ///
    /// ⚠️ NO WAITING FOR LINES. `appendTranscript` is called with whatever the far end
    /// just said, including a prompt with no newline after it. That is the difference he
    /// was asking for: a poll that waits for `\n` cannot show you a prompt, which is why
    /// the old channel always felt a beat behind.
    private func startRawTerminal() {
        rawTerminalTask?.cancel()
        rawTerminalTask = Task {
            do {
                // Attach mode inside a real terminal is just the attach command. Direct
                // is a login shell, which is what a terminal is when you ask for nothing.
                let command: String? = connection.mode == .tmux
                    ? try await session.tmuxAttachCommand(session: connection.tmuxSession)
                    : nil

                let size = ptySize()
                let terminal = try await session.openRawTerminal(
                    command: command,
                    cols: size.cols,
                    rows: size.rows
                )
                rawTerminal = terminal

                for try await text in await terminal.output {
                    // ⚠️ STRIPPED, NOT INTERPRETED — and that boundary is deliberate for
                    // tonight. His order was terminal first, flourishes after. A
                    // full-screen program will still append where it means to overwrite.
                    let cleaned = ANSI.strip(text)
                    guard !cleaned.isEmpty else { continue }
                    appendTranscript(.init(kind: .output, text: cleaned))
                    light.didReceive()
                }
            } catch {
                if !Task.isCancelled {
                    appendTranscript(.init(kind: .failure, text: error.localizedDescription))
                }
            }
        }
    }

    /// Hangs up the PTY. Separate from cancelling the task so the far end is told.
    private func stopRawTerminal() {
        rawTerminalTask?.cancel()
        rawTerminalTask = nil
        let terminal = rawTerminal
        rawTerminal = nil
        Task { await terminal?.close() }
    }

    private func startFollowingReplies() {
        replyTask?.cancel()
        replyTask = Task {
            do {
                let stream = try await session.replyLines(path: connection.replyPath, startingAtByte: replyOffset)
                for try await chunk in stream {
                    appendTranscript(.init(kind: .output, text: chunk.text))
                    light.didReceive()
                    replyOffset = chunk.offsetAfter
                    // Speaking it is the point of the mode: he is not looking at the
                    // screen, which is why the reply channel is sentences and not a
                    // terminal stream in the first place.
                    spoken.speak(chunk.text, voice: connection.voiceIdentifier)
                }
            } catch {
                if !Task.isCancelled {
                    appendTranscript(.init(kind: .failure, text: error.localizedDescription))
                }
            }
        }
    }

    private func restore() {
        if let first = store.connections.first {
            connection = first
            password = CredentialStore.password(for: first) ?? ""
        }
    }

    /// Gives the connection up while it can still be given up cleanly.
    ///
    /// Called as the app goes to the background, which on a locked screen is the last
    /// moment anything here runs. `markDisconnected()` rather than `close()`: there is
    /// no far end worth talking to a moment from now, and a polite shutdown would be one
    /// more thing to hang on.
    /// Reconnects after the app comes back, but only if the app is what gave it up.
    ///
    /// ⛔ FOUR GUARDS, AND EVERY ONE OF THEM IS A CASE THAT WOULD BE WRONG TO RECONNECT IN:
    /// he tapped Disconnect himself · this tab is not the one he is looking at · a
    /// connection attempt is already running · there is no saved password, so the far end
    /// would refuse and he would get an error he did not ask for.
    ///
    /// ⛔ AND IT DOES NOT RETRY. One attempt; if it fails, the failure sentence stands and
    /// he decides. A reconnect loop against a Mac that is out of reach — on cellular, in
    /// someone else's house — would be a battery drain writing the same error over and over.
    /// Opens the connection he last used, once, when the app comes up cold.
    ///
    /// ⛔ THE SAME FOUR GUARDS AS `tryResumeAfterReturn`, PLUS TWO. It must be his
    /// frontmost tab, nothing already running, and a password on file — an auto-open that
    /// prompts for a password is worse than the card list it replaced. And it only fires
    /// on a FRESH tab: a tab with a transcript is one he already used, and re-opening
    /// underneath that would be a second connection he did not ask for.
    private func tryReopenLastConnection() {
        guard reopenLastConnection, !didTryReopen else { return }
        guard tab.isFresh, !isConnected, !isBusy, tab.isFrontmost else { return }
        guard let saved = UUID(uuidString: lastConnectionID),
              let picked = store.connections.first(where: { $0.id == saved }) else { return }
        let storedPassword = CredentialStore.password(for: picked) ?? ""
        guard !storedPassword.isEmpty else { return }
        didTryReopen = true
        connection = picked
        password = storedPassword
        Task { await toggleConnection(focusComposer: false) }
    }

    /// How long the connection is held after the screen goes dark, once speech has
    /// stopped. Long enough that locking the phone and unlocking it again is not a
    /// disconnection; short enough to stay inside the time iOS actually grants.
    ///
    /// ⚠️ THE ASSERTION IS WHAT BUYS THE TIME, not this number. Without
    /// `beginBackgroundTask` the app can be suspended almost at once and the timer would
    /// simply never fire — which would look like the grace period "not working" rather
    /// than never having been granted. That distinction is exactly what build 95 got
    /// wrong about the audio session.
    private static let drainGraceSeconds = 20

    /// Finishes what is being said, waits out the grace window, then stands down.
    private func beginInFlightDrain() {
        guard drainTask == nil else { return }
        #if os(iOS)
        drainAssertion = UIApplication.shared.beginBackgroundTask(withName: "in-flight drain") {
            // iOS is reclaiming the time. Stand down NOW rather than be killed holding a
            // socket — the wedged-actor failure standDownForBackground exists to prevent.
            drainTask?.cancel()
            drainTask = nil
            Task { await standDownForBackground() }
            endDrainAssertion()
        }
        #endif

        drainTask = Task {
            // 1. Let the speech finish. Polled rather than hooked, so cancelling on
            //    return is instant and cannot leave a callback armed.
            while SpokenOutput.shared.isSpeaking, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            // 2. The accidental-lock window.
            for _ in 0..<Self.drainGraceSeconds {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard !Task.isCancelled else { return }
            await standDownForBackground()
            drainTask = nil
            endDrainAssertion()
        }
    }

    private func endDrainAssertion() {
        #if os(iOS)
        guard drainAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(drainAssertion)
        drainAssertion = .invalid
        #endif
    }

    private func tryResumeAfterReturn() {
        guard resumeOnReturn, !isConnected, tab.isFrontmost, !isBusy, !password.isEmpty else { return }
        resumeOnReturn = false
        Task { await toggleConnection(focusComposer: false) }
    }

    private func standDownForBackground() async {
        replyTask?.cancel()
        replyTask = nil
        // ⚠️ THE PTY GOES TOO, AND UNLIKE THE POLL IT CANNOT BE RESUMED WHERE IT LEFT
        // OFF. A file has a byte offset; a shell has a session. Coming back opens a new
        // one, which is what happens on any machine when a terminal window is closed.
        stopRawTerminal()
        light.stop()
        light.markDown()
        await session.markDisconnected()
        isConnected = false
        resumeOnReturn = true
        appendTranscript(.init(kind: .status, text: "Paused \u{2014} the app went to the background. It will pick up where it left off when you come back."))
        Diagnostics.shared.record(.app, "stood down for background \u{00B7} \(tab.title)")
    }

    private func toggleConnection(focusComposer: Bool = true) async {
        if isConnected {
            // ⚠️ HIS OWN DISCONNECT MUST STICK. Without this, backgrounding the app after
            // tapping Disconnect and returning would reconnect him to a session he had
            // just closed on purpose.
            resumeOnReturn = false
            replyTask?.cancel()
            replyTask = nil
            stopRawTerminal()
            await session.close()
            isConnected = false
            light.markDown()
            appendTranscript(.init(kind: .status, text: "Disconnected."))
            return
        }

        isBusy = true
        defer { isBusy = false }
        // ⚠️ A REAL CONNECTION ENDS THE SIMULATION, ALWAYS. The two states must never
        // be able to overlap: a banner saying "not connected" above a live session
        // would be worse than either one alone.
        if isDemo { endDemo() }

        // ⚠️ SAVED BEFORE THE ATTEMPT, AND KEPT WHETHER IT WORKS OR NOT. His rule,
        // 2026-09-04: a manually entered connection "gets saved to the connection good
        // or unsucessful connect so the user can go to the connection cards and
        // proofread for typos."
        //
        // Saving only on success is backwards. A connection that FAILED is the one worth
        // keeping, because the failure is usually a typo and the typo is invisible until
        // you can look at it again. It cost him an afternoon today: the account read
        // michaelfuharty, missing the l, and the app answered "SSHClientError 4" — a
        // discarded connection would have meant retyping the same mistake from memory.
        // ⚠️ NORMALISE THE LIVE COPY TOO, NOT JUST THE SAVED ONE. The store cleans what
        // goes to disk; without this line the ATTEMPT still went out with whatever was
        // typed — so a space in the account would be stripped from the saved connection
        // and left in the one being used, and the failure would not match the record of
        // it. Same values in both places or the saved connection is not evidence.
        connection = connection.normalised()
        store.save(connection)

        appendTranscript(.init(kind: .status, text: "Connecting to \(connection.host)\u{2026}"))
        do {
            try await session.connect(to: connection, password: password)
            isConnected = true

            // Remember the address that actually worked, so a name that stops resolving
            // has somewhere to fall back to. This is the second half of the addressing
            // decision and it costs one line.
            if let used = await session.addressUsed, used != connection.host {
                connection.lastKnownAddress = used
                store.save(connection)
                appendTranscript(.init(kind: .status, text: "Reached it at \(used) \u{2014} the name did not resolve."))
            } else if let used = await session.addressUsed {
                connection.lastKnownAddress = used
                store.save(connection)
            }

            if await session.trustedOnFirstUse {
                appendTranscript(.init(kind: .status, text: "First time connecting to this machine \u{2014} its key has been recorded."))
            }
            // ⚠️ THE PASSWORD IS SAVED HERE, ON SUCCESS, AND IT WAS SAVED NOWHERE ELSE.
            //
            // `CredentialStore.save` was called in exactly one place — the editor's Done
            // button — so a connection made by typing an ssh line and a password never
            // stored it. It worked once and then failed forever: tapping that card again
            // read nil from the Keychain, sent an EMPTY password, and got back
            // "SSHClientError 4", which looks identical to a wrong password.
            //
            // He found it: "looks like it didnt save the password maybe?" — from nothing
            // but the shape of the failure.
            //
            // ⚠️ ON SUCCESS, NOT ON THE ATTEMPT. Saving a password that was just rejected
            // would make every later tap retry the wrong one silently, and he would have
            // no way to tell that from the account being wrong. A password is only worth
            // keeping once the far end has agreed with it.
            _ = CredentialStore.save(password: password, for: connection)
            appendTranscript(.init(kind: .status, text: "Connected."))
            // ⚠️ HAND THE CONNECTION'S VOICE TO THE SPEAKER. Without this line the
            // picker on the connection sheet was a dead control — it stored a choice
            // nothing ever read, which is the same false green as a settings screen that
            // changes nothing. The voice is the tab's identity when he is listening from
            // another room; a stored identity nobody uses is not an identity.
            // The fallback, for anything spoken outside a tab's own output.
            spoken.voiceIdentifier = connection.voiceIdentifier
            light.start(pinging: session)
            // ⛔ NOT ON AN AUTOMATIC RECONNECT. Throwing the keyboard up on its own, the
            // moment he comes back from a security camera, is the app taking the screen
            // off him for a decision he did not make.
            if focusComposer { composerFocused = true }
            // ⛔ THE ONE THAT MATTERED, AND I MISSED IT. The other two call sites are
            // a tab coming back to the front; THIS is the first connection, which is the
            // only one that runs when he taps Connect. Patching the two and not this gave
            // him "Connected." followed by "The terminal is not open." — a false green
            // with the contradiction printed directly underneath it.
            if connection.mode == .tmux || connection.mode == .terminal {
                startRawTerminal()
            }
        } catch {
            // ⚠️ A SENTENCE, NOT THE LIBRARY'S ERROR NAME. See Diagnosis.swift — "error 4"
            // stood for three different faults today and never said which.
            let reading = Diagnosis.read(error, connection: connection, hasPassword: !password.isEmpty)
            appendTranscript(.init(kind: .failure, text: reading.sentence))
            light.markDown()

            // ⚠️ ASK FOR THE PASSWORD RATHER THAN REPORTING ITS ABSENCE. A connection that
            // synced from another device arrives complete except for its password, because
            // the Keychain does not travel — so the first attempt on a new device ALWAYS
            // fails this way, and telling him about it and stopping would make the sync
            // look broken when it worked.
            if reading.isAuthFailure && password.isEmpty {
                showingPassword = true
            } else {
                appendTranscript(.init(kind: .status,
                                        text: "The connection was saved as typed \u{2014} open Connection settings to check it."))
            }
        }
    }

    /// Sends prepared image bytes to the Mac and says where they landed.
    ///
    /// ⚠️ SAYING THE PATH IS THE FEATURE, not politeness. Claude can then look at it
    /// without being told where, and he can see that it arrived rather than trusting a
    /// spinner that stopped.
    private func sendImage(_ data: Data) async {
        isBusy = true
        defer { isBusy = false }
        let name = PhotoSend.filename()
        appendTranscript(.init(kind: .status, text: "Sending \(name), \(data.count / 1024) KB"))
        do {
            let path = try await session.upload(data, named: name, toFolder: "Uploads")
            appendTranscript(.init(kind: .output, text: path))
        } catch {
            appendTranscript(.init(kind: .failure, text: error.localizedDescription))
            light.markDown()
        }
        composerFocused = true
    }

    /// Pull `ssh [user@]host [-p port]` — or a bare `user@host` — out of a typed line.
    ///
    /// ⚠️ IT DOES NOT SPLIT THE TARGET ON SPACES, AND THAT WAS A REAL BUG. The first
    /// version tokenised the whole line, so `ssh Michael Fluharty@Michael's MacBook
    /// Air.local` never reached the `@` at all — the first token was "Michael", which has
    /// no `@`, and the whole thing was rejected as not-a-connection.
    ///
    /// He found it by announcing the test before running it: "i m going to type incorrect
    /// formatted accounts and host strings." Dictation and a soft keyboard both produce
    /// exactly this — capitals, spaces and an apostrophe from a machine named after its
    /// owner. That is not a malformed input to be refused; it is the normal input to be
    /// understood and then cleaned.
    ///
    /// So everything after `ssh` and its flags is treated as ONE target, split at the
    /// LAST `@` — a host never contains one, and the account is whatever came before.
    /// `Connection.normalised()` then does the tidying, which is why this does not try
    /// to: parsing decides what the parts ARE, normalising decides what they may CONTAIN,
    /// and mixing those two jobs is how one of them gets forgotten.
    static func parseSSHLine(_ line: String) -> (user: String?, host: String, port: Int?)? {
        var text = line.trimmingCharacters(in: .whitespaces)

        // Drop a leading `ssh`, case-insensitively.
        if text.lowercased().hasPrefix("ssh ") {
            text = String(text.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        } else if text.lowercased() == "ssh" {
            return nil
        }

        // `-p 2222` anywhere, pulled out before the target is read.
        var port: Int?
        if let range = text.range(of: #"\s*-p\s+(\d+)"#, options: .regularExpression) {
            port = Int(text[range].filter(\.isNumber))
            text.removeSubrange(range)
            text = text.trimmingCharacters(in: .whitespaces)
        }

        // ⚠️ THE LAST @, NOT THE FIRST. A host cannot contain one; an account name that
        // somehow did would otherwise take the host with it.
        guard let at = text.lastIndex(of: "@") else { return nil }
        let user = String(text[text.startIndex..<at])
        let host = String(text[text.index(after: at)...])
        guard !user.isEmpty, !host.isEmpty else { return nil }
        return (user: user, host: host, port: port)
    }

    /// Play the script. Touches nothing but the transcript.
    ///
    /// ⚠️ IT KEEPS THE REAL TRANSCRIPT AND PUTS IT BACK. Somebody trying the demo out of
    /// curiosity mid-session should not lose what they were doing.
    private func startDemo() {
        demoTask?.cancel()
        transcriptBeforeDemo = transcript
        transcript = []
        isDemo = true
        demoTask = Task {
            for beat in DemoMode.script {
                try? await Task.sleep(for: .seconds(beat.delay))
                if Task.isCancelled { return }
                appendTranscript(.init(kind: beat.kind, text: beat.text))
            }
            // ⚠️ THE SCRIPT ENDING DOES NOT END THE DEMO. Wiping the transcript the
            // moment the last line lands would take the demonstration away from
            // somebody still reading it. The state ends when they say so, or when they
            // connect to something real.
        }
    }

    private func endDemo() {
        demoTask?.cancel()
        demoTask = nil
        isDemo = false
        transcript = transcriptBeforeDemo
        transcriptBeforeDemo = []
    }

    /// `wasDictated` is true only when the text arrived from dictation. Everything else —
    /// the return key, the send button, a pasted line — is typed, which is why the
    /// default is false and the tag says nothing at all in that case.
    private func send(wasDictated: Bool = false) async {
        let command = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        input = ""
        appendTranscript(.init(kind: .command, text: "$ \(command)"))

        // ⚠️ A TYPED ssh LINE IS A CONNECTION REQUEST, NOT A COMMAND. He typed
        // `ssh account@host` the way he would in any terminal, and the old app answered
        // with an empty Connections list — his report: "It didnt give me anywhere to put
        // the password." So the line is parsed here and the sheet opens already filled,
        // with the password the only thing left to type.
        if !isConnected, let parsed = Self.parseSSHLine(command) {
            connection.host = parsed.host
            connection.username = parsed.user ?? connection.username
            if let port = parsed.port { connection.port = port }
            // ⚠️ NORMALISE NOW, SO HE SEES WHAT WILL ACTUALLY BE USED. Cleaning it only
            // at connect time would show him the mess he typed on the password screen and
            // send something different to the server — and that screen exists to let him
            // catch a wrong character before he commits.
            connection = connection.normalised()
            // A typed ssh line is always a plain shell — nothing in it names a session.
            connection.mode = .shell
            appendTranscript(.init(kind: .status,
                                    text: "Ready to connect to \(parsed.host). The password is the only thing missing."))
            // ⚠️ THE PASSWORD SHEET, NOT THE CONNECTIONS LIST. This read
            // `showingConnection = true`, which was right until the phone button was
            // changed to open the list — after which a typed ssh line dropped him into a
            // list of OTHER connections. His report: "it did not operate as expected."
            // A regression I made and did not follow through.
            showingPassword = true
            return
        }

        // ⚠️ AND ANYTHING ELSE TYPED WHILE DISCONNECTED GETS AN ANSWER, NOT SILENCE.
        // Opening the composer up means ordinary commands can now be typed with nowhere
        // to send them, and a command that simply disappears is the failure this app was
        // rebuilt to stop making.
        if !isConnected && !isDemo {
            appendTranscript(.init(kind: .status,
                                    text: "Not connected, so that went nowhere. Type ssh user@server.local to connect, or open Connection settings."))
            return
        }

        // ⚠️ THE NETWORK GUARD. Rule 2 of DemoMode: nothing here may reach a socket.
        // It answers rather than staying silent, because silence during a demonstration
        // reads as a hung app \u{2014} which is the exact impression this mode exists to
        // disprove.
        if isDemo {
            appendTranscript(.init(kind: .status, text: DemoMode.reply(to: command)))
            return
        }
        // ⚠️ TERMINAL MODE DOES NOT WAIT, AND MUST NOT SET `isBusy`.
        //
        // The two modes below are request-and-answer: something is in flight and the UI
        // is right to say so. A PTY is not. Typing into it is just typing — the far end
        // may answer in a millisecond, in a minute, or never, and a spinner over a live
        // terminal would be permanently wrong.
        //
        // The newline is added HERE rather than in `RawTerminal.send`, because that
        // function is what every future key will go through and most keys are not lines.
        if connection.mode == .terminal || connection.mode == .tmux {
            guard let terminal = rawTerminal else {
                appendTranscript(.init(kind: .failure, text: "The terminal is not open."))
                return
            }
            do {
                try await terminal.send(command + "\n")
                light.didSend()
            } catch {
                appendTranscript(.init(kind: .failure, text: error.localizedDescription))
            }
            composerFocused = true
            return
        }

        isBusy = true
        defer { isBusy = false }
        // ⚠️ TWO DIFFERENT THINGS, NOT ONE WITH A FLAG. In Claude mode the message is
        // HANDED to a running session and the answer arrives later on its own channel;
        // there is no output to wait for here, and waiting would look like a hang.
        if connection.mode == .tmux {
            do {
                try await session.sendToSession(command, session: connection.tmuxSession, tag: Self.sourceTag, stamped: connection.stampMessages, spoken: wasDictated)
                // ⚠️ ONLY IN ATTACH MODE. In Direct mode the answer comes back on the
                // same call and the wait is already over by the time this line runs.
                light.didSend()
            } catch {
                appendTranscript(.init(kind: .failure, text: error.localizedDescription))
            }
            composerFocused = true
            return
        }

        do {
            let output = try await session.runTrackingDirectory(command)
            if !output.isEmpty {
                appendTranscript(.init(kind: .output, text: output))
                // Step 3: new output speaks itself the moment it lands, so the loop
                // closes without him having to ask for each half of it.
                spoken.speak(output, voice: connection.voiceIdentifier)
            }
        } catch {
            appendTranscript(.init(kind: .failure, text: error.localizedDescription))
            await session.markDisconnected()
            isConnected = false
        }
        composerFocused = true
    }
}

/// One line in the transcript.
struct TranscriptLine: Identifiable {
    enum Kind {
        case command, output, status, failure

        var color: Color {
            switch self {
            case .command: .accentColor
            case .output: .primary
            case .status: .secondary
            case .failure: .orange
            }
        }
    }

    let id = UUID()
    let kind: Kind
    let text: String
}

#Preview {
    TerminalView()
}
