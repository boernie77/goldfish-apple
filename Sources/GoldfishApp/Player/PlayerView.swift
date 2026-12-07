import SwiftUI
import AVKit
import GoldfishCore
import CoreMedia
#if os(macOS)
import AppKit
#endif

/// Scope for "another random video" when the player was opened via 🔀 Zufällig —
/// lets ⏭ keep pulling fresh random items instead of just moving through a fixed list.
struct RandomContext {
    let libraryId: Int64?
    /// Set instead of `libraryId` for the global, multi-library shuffle (User-Anfrage
    /// 2026-08-19: "auf alle, oder auf eine Auswahl") — nil means either "single library"
    /// (use `libraryId`) or "all libraries" (both nil).
    var libraryIds: [Int64]? = nil
    /// The `ShuffleScope` selection, when active — takes priority over `libraryId`/
    /// `libraryIds`/`folder` entirely (mirrors the Browser's `randomParams()` priority:
    /// `state.shuffleFolders` wins over the currently open library/folder, CLAUDE.md
    /// "Ordner-Scoping für Shuffle" — User-Anfrage 2026-08-19: "so wie im Browser auch").
    var folderSelections: [ShuffleFolderSelection]? = nil
    let folder: String?
    let search: String?
    /// "any" = Zufall über alle Video-Playlists (Playlist-Übersicht); sonst nil.
    var playlistId: String? = nil
}

/// Ein Untertitel-Cue aus einer WebVTT-Datei (absolute Filmzeit in Sekunden).
struct SubtitleCue: Equatable {
    let start: Double
    let end: Double
    let text: String
}

struct PlayerView: View {
    /// Optional sibling list the item was opened from (a folder's items, a season's
    /// episodes, a home row, …) — powers the ⏮/⏭ buttons. Empty/absent when opened
    /// standalone (no prev/next shown).
    let queue: [Item]
    let randomContext: RandomContext?
    /// Set when the caller already asked "von Anfang oder von letzter Stelle" (see
    /// `ItemDetailView`'s play-resume prompt) and the user chose to restart — skips the
    /// resume-position lookup in `setUp()` entirely instead of fetching it and ignoring it.
    let startFromBeginning: Bool
    /// Ton-/Untertitel-Vorwahl aus dem Detail-Dialog (Dropdowns dort).
    let preferredAudioIndex: Int?
    let preferredSubtitle: PreferredSubtitle?
    /// Qualitäts-Vorwahl aus dem Detail-Dialog — siehe `PlayerLaunchRequest.preferredProfile`.
    let preferredProfile: String?
    @State private var queueIndex: Int
    @State private var item: Item
    // History of visited items while in random mode — mirrors the web app's
    // shuffleHistory: ⏭ fetches a new random item and appends; ⏮ just walks back.
    @State private var randomHistory: [Item] = []
    @State private var randomHistoryIndex = 0
    @State private var isLoadingRandomNext = false

    @EnvironmentObject var client: GoldfishClient
    @EnvironmentObject var downloads: DownloadManager
    // Real change 2026-08-19: the player is now a genuine `WindowGroup(id: "player")` window
    // on macOS (not a `.sheet`), so closing it means closing that window explicitly —
    // `@Environment(\.dismiss)` targets sheet/fullScreenCover-style presentations, not a
    // top-level Window scene. `\.dismissWindow` would be the SwiftUI-native way to do this,
    // but it needs macOS 14 (this app targets 13) — `hostWindow?.close()` is the plain
    // `NSWindow` equivalent, available always. iOS keeps `fullScreenCover` + `dismiss()`.
    #if !os(macOS)
    @Environment(\.dismiss) private var dismiss
    #endif

    @State private var player: AVPlayer?
    #if os(macOS)
    /// VLC-Engine für heruntergeladene Originaldateien, die AVPlayer nicht abspielen kann (MKV, DTS …).
    @State private var vlc: VLCBackend?
    @State private var vlcTimer: Timer?
    @State private var vlcAudioTracks: [VLCBackend.Track] = []
    @State private var vlcSubTracks: [VLCBackend.Track] = []
    @State private var vlcAudioSel: Int32 = -1
    @State private var vlcSubSel: Int32 = -1
    #endif
    @State private var errorMessage: String?
    /// Siehe `reportStop()`-Kommentar — verhindert einen doppelten Stop-Report
    /// pro Wiedergabe-Session.
    @State private var playbackStopReported = false
    /// True sobald `reportPlaybackStart` für diese Session gefeuert hat (nur
    /// im Server-Streaming-Zweig, nie bei lokalen Offline-Downloads — siehe
    /// `teardown()`-Kommentar). Verhindert, dass `teardown()` einen Stop für
    /// eine Session meldet, für die serverseitig nie eine Session existierte.
    @State private var isServerPlayback = false
    @State private var resumeTimer: Timer?
    @State private var timeObserverToken: Any?
    @State private var didEndObserverToken: NSObjectProtocol?
    // tvOS-Fix 2026-09-03 (User-Report: "spielt nichts ab", Position hängt dauerhaft an der
    // Resume-Sekunde fest, `player.currentItem?.status` erreicht dabei nie `.failed` — der
    // simple Status-Check von vorhin griff also nicht): ein Stream, der aus Netzwerksicht
    // scheitert (z. B. App Transport Security blockt eine http://-Segment-URL, 4xx/5xx vom
    // Server, DNS-Fehler), lässt `AVPlayerItem.status` oft auf `.readyToPlay` stehen — das
    // Item "kennt" seine Metadaten (Dauer) schon aus dem HLS-Playlist-Header, hängt aber beim
    // eigentlichen Segment-Laden fest. Der zuverlässige Kanal dafür ist NICHT `.status`,
    // sondern `AVPlayerItemNewErrorLogEntry` (das native HTTP-Error-Log jedes Requests).
    @State private var errorLogObserverToken: NSObjectProtocol?

    @State private var isPlaying = false
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    // User-Anfrage 2026-08-19 (Folgerunde): "die gesehen werden nicht gesynct" trotz des
    // Teardown-Fixes — Verdacht: `.onDisappear` feuert nicht zuverlässig, wenn das
    // WindowGroup-Fenster über den nativen roten Schließen-Knopf statt den eigenen
    // "Schließen"-Button beendet wird (bekanntes Muster in dieser App, siehe die
    // AppDelegate-Fensterverwaltungs-Bugs). Fix: dieselbe 90%-Prüfung läuft jetzt auch im
    // periodischen 15s-Resume-Timer mit, nicht nur einmalig bei `teardown()` — deckt also
    // JEDE Art, den Player zu verlassen, ab, nicht nur den Klick auf den eigenen Button.
    // Flag verhindert wiederholte `setWatched`-Calls im selben Player-Life-Cycle.
    @State private var hasMarkedWatchedThisSession = false
    @State private var isScrubbing = false
    @State private var volume: Float = 1.0

    // HLS transcode sessions only produce output up to the current playback position —
    // seeking past that needs a brand-new session starting at the target offset (same
    // problem + fix as the web player's virtualOffset/session-restart, see CLAUDE.md
    // "Transcode-Seek"). `virtualOffset` is the absolute start-second of the *current*
    // AVPlayerItem; the player's own currentTime() is always relative to that.
    @State private var isTranscode = false
    @State private var transcodeURLTemplate: String?
    @State private var virtualOffset: Double = 0
    /// Zeitpunkt, zu dem der aktuelle `AVPlayer` erzeugt wurde — Grundlage für den
    /// Einmal-Stillretry unten (`handlePlaybackFailure`). Server-Report 2026-09-15
    /// (Nutzer "Martin", Fehler -12938/HTTP 404 innerhalb 1s nach Session-Start):
    /// Server-Logs zeigten `ffmpeg_laeuft=true, playlist=false, segmente=0` — die
    /// Transcode-Session existierte und arbeitete, nur das allererste Segment war
    /// bei AVPlayers erstem Zugriff noch nicht fertig. Serverseitig wartet
    /// `transcodeSegment` seit demselben Tag bis zu 4s auf das Segment (siehe
    /// Server-CLAUDE.md), aber ein Fehler, der TROTZDEM durchkommt (Timeout,
    /// doppelter setUp()-Aufruf, o.ä.), soll den Player nicht sofort mit einer
    /// Fehlermeldung aufgeben — ein einziger stiller Neuversuch (kompletter
    /// `setUp()`-Rerun, holt Resume-Position + Stream-URL frisch) behebt genau
    /// diese Klasse von Anlauf-Race, ohne einen echten, länger laufenden
    /// Wiedergabeabbruch (z. B. WLAN-Verlust nach Stunden) zu verschlucken —
    /// dafür sorgt die 5s-Zeitschranke in `handlePlaybackFailure`.
    @State private var playerStartedAt: Date?
    @State private var didRetryAfterEarlyFailure = false
    /// Stille Wiederaufnahmen nach „Playlist File unchanged“ (-12888), siehe
    /// `recoverStalledTranscode()`. Zeitstempel der letzten Versuche, damit ein
    /// wirklich dauerhaft hängender Server nicht endlos neu verbunden wird.
    @State private var stallRecoveryTimes: [Date] = []
    /// Guards against `setUp()` running more than once concurrently for the same
    /// item (User-Report 2026-09-13: Stream-Fehler -12938/-16847 "HTTP 404/500" —
    /// server logs showed the SAME item requested with TWO different `start=`
    /// values seconds apart, e.g. 0 then 631.8, over and over, each new request
    /// interrupting the other before either playlist could finish). `.task(id:
    /// item.id)` should only re-run `setUp()` when `item.id` actually changes, but
    /// this app's Mac window handling is complex enough (see `MainWindowRef`/
    /// fullscreen-transition history in CLAUDE.md) that a second, overlapping
    /// `setUp()` call for the same item — from whatever exact trigger — cannot be
    /// ruled out, and each call independently fetches the resume position and
    /// builds its own URL, so two overlapping calls can race with DIFFERENT
    /// `startAt` values. Rather than track down every possible trigger, this is a
    /// blanket guard mirroring the browser's `state.loadSeq` pattern (CLAUDE.md
    /// "Request-Sequencing"): each `setUp()` call captures the generation counter
    /// at entry and bails out (without creating an `AVPlayer` or reporting a play
    /// start) if a NEWER call has started by the time it's ready to act — only the
    /// most recent call ever wins.
    @State private var setupGeneration = 0
    /// Anlauf-Wächter hat schon einmal neu aufgebaut (siehe `armStartWatchdog`).
    @State private var didRetryStall = false

    // MARK: - „Nächste Folge automatisch starten" (User-Wunsch 2026-09-18)

    /// Die nächste Folge DERSELBEN Serie, sobald sie am Ende der aktuellen Folge
    /// ermittelt wurde — `nil` = kein Overlay (Option aus, Nicht-Serien-Item,
    /// letzte Folge der Serie oder Ermittlung fehlgeschlagen; alle drei Fälle
    /// bewusst ohne Fehlermeldung, siehe `presentNextEpisodePromptIfAvailable`).
    @State private var nextEpisodeItem: Item?
    /// Anzeigename der nächsten Folge — `nextTitle` aus
    /// `/api/items/{id}/next-episode`, also der TMDB-Folgentitel (User-Wunsch
    /// 2026-09-18: der Hinweis soll den TMDB-Namen nennen, nicht den der Datei).
    /// Leer, wenn der Server keinen liefert; `nextEpisodeLabel` fällt dann auf
    /// `Item.displayTitle` bzw. den Dateinamen zurück.
    @State private var nextEpisodeTitle = ""
    /// Die aktuelle Wiedergabe ist bis ans Ende durchgelaufen. Danach dürfen
    /// Stream-Fehler NICHT mehr als Abbruch gemeldet werden: AVPlayer holt am
    /// Ende einer EVENT-Playlist von sich aus die Playlist erneut nach, der
    /// Server verweigert in dem Moment für 3 s eine neue Sitzung (Wiedergabe
    /// wurde gerade beendet) — AVPlayer meldete das als „Stream-Fehler
    /// (-16847) … HTTP 500" (User-Report 2026-09-18, genau am Folgen-Ende,
    /// gleichzeitig mit dem „Nächste Folge"-Hinweis). Das Video ist zu diesem
    /// Zeitpunkt längst fertig, es gibt nichts zu retten und nichts zu melden.
    @State private var didFinishPlayback = false
    /// Automatisch gestartete nächste Folge: IMMER von Anfang an, auch wenn für
    /// sie noch ein Weiterschauen-Punkt gespeichert ist (User-Vorgabe
    /// 2026-09-18, gilt in allen Apps). Die gespeicherte Position bleibt
    /// unangetastet — sie wird für diesen Start nur ignoriert; ein manueller
    /// Wechsel (⏮/⏭/Zufall) setzt das Flag wieder zurück.
    @State private var startNextEpisodeFromBeginning = false
    @State private var nextEpisodeCountdown = 0
    @State private var nextEpisodeCountdownTask: Task<Void, Never>?
    /// Verhindert, dass zwei gleichzeitige Ermittlungen (z. B. ein doppeltes
    /// `ended`-Event) zwei Overlays samt zwei Server-Anfragen erzeugen.
    @State private var isResolvingNextEpisode = false
    /// Effektiv genutztes Qualitäts-/Transcode-Profil der AKTUELLEN Wiedergabe
    /// (aus `PlaybackResponse.profile`, nur im Transcode-Modus) — Grundlage für
    /// die Übernahme beim automatischen Folgenwechsel.
    @State private var playbackProfileUsed: String?
    /// Wird AUSSCHLIESSLICH beim automatischen Folgenwechsel gesetzt (siehe
    /// `playNextEpisodeNow`): die nächste Folge startet mit demselben Auflösungs-/
    /// Transcode-Profil wie die vorige Folge. Eine ausdrückliche Wahl im
    /// Detail-Dialog gewinnt weiterhin (`preferredProfile`) — die hat der Nutzer
    /// bewusst getroffen. Normale Wiedergaben (⏮/⏭, neues Item aus dem Detail-
    /// Dialog) bleiben unverändert, weil dieser Wert dann durchgehend `nil` ist.
    @State private var carriedOverProfile: String?

    /// Audio-track switcher (User-Anfrage 2026-08-27: "Tonspur wählen können", zuerst für den
    /// Mac-Download von Kill Bill geprüft — der Download hatte bis dahin nur die englische Spur,
    /// weil `LocalTranscodeService`s Konvertierung nur den ERSTEN Audiostream behielt, siehe den
    /// Fix dort). Nur relevant, wenn `AVPlayer` eine echte lokale/originale Datei abspielt
    /// (Download ODER Direct-Play) — bei einer Server-Transcode-Session (`isTranscode == true`)
    /// entscheidet der Server serverseitig über die Audiospur (Browser-Pendant: das Audio-
    /// Dropdown im Player-Dialog dort steuert genau diesen Query-Parameter), hier gibt es
    /// nichts lokal umzuschalten.
    @State private var audioSelectionGroup: AVMediaSelectionGroup?
    @State private var audioOptions: [AVMediaSelectionOption] = []
    @State private var selectedAudioOption: AVMediaSelectionOption?
    /// Eingebettete Untertitel der abgespielten Datei (Offline-Download / Direct Play):
    /// `AVMediaSelectionGroup(.legible)` – der Server legt Text-Untertitel seit 1.6.7 als
    /// `mov_text` in die Download-Datei.
    @State private var avSubtitleGroup: AVMediaSelectionGroup?
    @State private var avSubtitleOptions: [AVMediaSelectionOption] = []
    @State private var selectedAVSubtitle: AVMediaSelectionOption?

    /// Tonspur-Auswahl bei einer Server-Transcode-Session: hier gibt es KEINE
    /// lokale `AVMediaSelectionGroup` (der HLS-Stream enthält nur die eine vom
    /// Server gewählte Spur). Stattdessen listet der Server alle Quell-Audiospuren
    /// in `PlaybackResponse.streams`; ein Wechsel hängt `&audio=<index>` an die
    /// Transcode-URL und startet die ffmpeg-Session neu (Browser-Pendant: das
    /// Audio-Dropdown im Player-Dialog). `nil` = Server-Default (erste/als default
    /// markierte Spur).
    @State private var transcodeAudioTracks: [MediaStream] = []
    @State private var selectedTranscodeAudioIndex: Int?

    /// Untertitel-Overlay: geparste Cues aus der erzeugten WebVTT (📝 OCR /
    /// 🎤 KI). Der Server liefert absolute Filmzeit-Stempel; `currentTime` ist
    /// hier ebenfalls absolut (virtualOffset schon eingerechnet) → kein Shift.
    @State private var subtitleCues: [SubtitleCue] = []
    @State private var subtitlesOn = false
    /// Untertitelgröße als Faktor auf die Basisgröße (22 pt). Gilt für das Overlay
    /// (📝/🎤-Spuren) und per `textStyleRules` auch für eingebettete Spuren. tvOS startet
    /// größer (Sofa-Abstand), der Wert ist pro Gerät gespeichert.
    #if os(tvOS)
    @AppStorage("goldfish.subtitleScale") private var subtitleScale: Double = 2.0
    #else
    @AppStorage("goldfish.subtitleScale") private var subtitleScale: Double = 1.0
    #endif
    /// Alle einblendbaren Untertitel (📝 OCR / 🎤 KI) des laufenden Videos – Auswahl im Player-Menü.
    @State private var subtitleStreams: [MediaStream] = []
    @State private var selectedSubtitle: PreferredSubtitle?

    @State private var controlsVisible = true
    @State private var hideControlsTask: Task<Void, Never>?
    // tvOS-Fix 2026-09-04 (User-Report: nach einem Ausblenden/Wieder-Einblenden-Zyklus der
    // Steuerleiste war GAR NICHTS mehr fokussiert und ließ sich auch nicht mehr fokussieren).
    // Ursache: reines `.disabled(!controlsVisible)`/`.focusable(!controlsVisible)`-Umschalten
    // ohne begleitendes explizites FocusState-Ziel — wird der gerade fokussierte View
    // deaktiviert/nicht-fokussierbar, versucht die tvOS-Fokus-Engine zwar automatisch
    // umzuspringen, tut das aber nicht zuverlässig über zwei gleichzeitig kippende
    // Geschwister-Zweige hinweg (Video-Fläche vs. Steuerleiste) — der Fokus blieb komplett
    // verwaist hängen. Fix: EIN gemeinsames FocusState hier in PlayerView, das bei jedem
    // Ein-/Ausblenden explizit gesetzt wird (siehe `resetAutoHide()`), statt sich auf
    // automatische Neuzuweisung zu verlassen. Unconditional deklariert (nicht nur tvOS),
    // damit die PlayerControlsBar-Instanziierung unten keine #if-Verzweigung in der
    // Argumentliste braucht (das hatte sich als Swift-Parser-Falle erwiesen).
    @FocusState private var tvFocusTarget: PlayerFocusTarget?
    #if os(tvOS)
    // User-Anfrage 2026-09-04: Statt einer eigenen fokussierbaren Zeitleiste (mehrere
    // gescheiterte Anläufe, siehe DECISIONS.md/Memory) soll Spulen über wiederholtes
    // Klicken der bestehenden ±15s-Buttons laufen: 1. Klick = 2-fache "Geschwindigkeit"
    // (30s-Sprung), 2. Klick = 4-fach (60s), 3. Klick = 8-fach (120s), 4. Klick wieder
    // normal (15s, Zähler resettet). Zähler resettet außerdem automatisch nach 3s
    // Inaktivität, damit ein Klick nach längerer Pause wieder bei "einfach" startet.
    @State private var seekBoostLevel: Int = 0
    @State private var lastSeekBoostAt: Date = .distantPast
    #endif
    /// User-Anfrage 2026-08-19: Favoriten- und Playlist-Symbol auch im Steuerfeld —
    /// mirrors `ItemDetailView`'s `isFavorite`/`showingAddToPlaylist`, updated in `setUp()`
    /// from the (possibly changed, via ⏮/⏭) current `item`.
    @State private var isFavorite = false
    @State private var showingAddToPlaylist = false
    /// Actual decoded frame size (e.g. "1080p"), read from `AVPlayerItem.presentationSize`
    /// — the real rendered resolution, not just the source file's metadata, so it reflects
    /// a transcode profile downscale too. Mirrors the Browser's Buffer-Overlay convention
    /// (CLAUDE.md: "Auflösung aus video.videoWidth/Height — tatsächliche Render-Auflösung").
    /// User-Anfrage 2026-08-19: sichtbar solange die Steuerleiste eingeblendet ist.
    @State private var currentResolutionLabel: String?
    // User-Wunsch 2026-09-08 (tvOS): "kann man nicht erkennen, ob Direct Play
    // oder transcodiert wird, in welche Auflösung/Bitrate" — Text fürs
    // Player-Overlay, aus der bereits vorhandenen `PlaybackResponse` gebaut
    // (siehe `setUp()`), rein informativ (erstmal keine Beeinflussung).
    @State private var playbackQualityLabel: String?
    // User-Anfrage 2026-08-19: "Trickbilder" (Hover-Vorschau in der Scrub-Leiste) — nutzt
    // dieselben Endpoints wie der Browser (`/api/trickplay/{id}/thumbs.vtt`+`sprite.jpg`),
    // siehe CLAUDE.md "Trickplay (Hover-Vorschau)". Leer bleiben (kein Fehler), wenn der
    // Server noch keine Daten hat (`item.trickplayStatus != "done"`) oder der Fetch fehlschlägt.
    @State private var trickplayCues: [TrickplayCue] = []
    @State private var trickplaySprite: CGImage?
    #if os(macOS)
    @State private var isFullScreen = false
    @State private var hostWindow: NSWindow?
    // User-Anfrage 2026-08-19: "Player immer genau in dem Format wie das Video öffnen,
    // so dass weder unten noch auf der Seite ein schwarzer Balken ist. Auch von der
    // Größe etwas größer wie zuletzt geöffnet." — einmal pro Fenster-Öffnung gesetzt,
    // sobald die echte Video-Auflösung (`presentationSize`) bekannt ist.
    @State private var hasSizedWindowToVideo = false
    // Bug gefixt 2026-09-07 (User-Report: "Videos starten nicht in Vollbild, erster Klick
    // auf Vollbild macht das Fenster erst kleiner, erst der zweite liefert echtes
    // Vollbild"): `isFullScreen` wird erst per `did[Enter|Exit]FullScreenNotification`
    // gesetzt — die feuert erst NACH Abschluss der Animation. `sizeWindowToVideo` lief
    // aber typischerweise GENAU dann (erster Tick des Zeit-Observers mit gültiger
    // `presentationSize`, kurz nach Playback-Start — also fast zeitgleich mit dem ersten
    // Klick auf Vollbild), und `window.setContentSize`/`.center()` mitten in einer
    // laufenden `toggleFullScreen`-Animation bricht diese sichtbar ab (Fenster landet nur
    // resized, nicht im echten Vollbild). Dieser Flag trackt den Übergang selbst (nicht nur
    // den fertigen Zustand) über `will[Enter|Exit]FullScreenNotification`.
    @State private var isFullScreenTransitioning = false
    #endif

    init(item: Item, queue: [Item] = [], queueIndex: Int? = nil, randomContext: RandomContext? = nil, startFromBeginning: Bool = false,
         preferredAudioIndex: Int? = nil, preferredSubtitle: PreferredSubtitle? = nil, preferredProfile: String? = nil) {
        _item = State(initialValue: item)
        self.queue = queue
        self.randomContext = randomContext
        self.startFromBeginning = startFromBeginning
        self.preferredAudioIndex = preferredAudioIndex
        self.preferredSubtitle = preferredSubtitle
        self.preferredProfile = preferredProfile
        _queueIndex = State(initialValue: queueIndex ?? queue.firstIndex(where: { $0.id == item.id }) ?? 0)
        _randomHistory = State(initialValue: randomContext != nil ? [item] : [])
    }

    private var hasPrev: Bool {
        randomContext != nil ? randomHistoryIndex > 0 : (!queue.isEmpty && queueIndex > 0)
    }
    private var hasNext: Bool {
        randomContext != nil || (!queue.isEmpty && queueIndex < queue.count - 1)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            #if os(macOS)
            WindowAccessor { window in
                if hostWindow !== window {
                    hostWindow = window
                    PlayerLaunchCoordinator.shared.playerWindow = window
                    // `.fullScreenPrimary` explizit setzen statt auf SwiftUIs impliziten Default
                    // zu vertrauen — für ein per `openWindow(id:)` aus einem Coordinator heraus
                    // geöffnetes Fenster wird das Collection-Behavior sonst teils nicht
                    // rechtzeitig gesetzt (bekanntes SwiftUI/AppKit-Timing-Problem, führte vorher
                    // dazu, dass ein `toggleFullScreen`-Aufruf direkt danach "verpuffte").
                    window.collectionBehavior.insert(.fullScreenPrimary)
                    observeFullScreenChanges(for: window)
                    observeWindowClose(for: window)
                    // Root Cause gefunden 2026-09-07 (per os.Logger-Diagnose): macOS stellt den
                    // Fenster-Zustand der `WindowGroup(id: "player")` teils session-übergreifend
                    // wieder her — ein frisch geöffnetes Fenster kann dadurch schon BEIM ERFASSEN
                    // hier real im Vollbild sein (`styleMask.contains(.fullScreen)`), OHNE dass
                    // je ein `will/didEnterFullScreen`-Übergang stattfand (der `isFullScreen`
                    // hätte setzen können). `isFullScreen` blieb dadurch fälschlich `false` —
                    // `sizeWindowToVideo` hielt das Fenster für windowed und rief
                    // `setContentSize`/`.center()` auf einem TATSÄCHLICH fullscreen Fenster auf,
                    // was es sichtbar aus dem Vollbild zwang (das gemeldete "wird erst kleiner").
                    // Fix: Zustand hier sofort aus der echten `styleMask` synchronisieren, statt
                    // ausschließlich auf künftige Übergangs-Notifications zu warten.
                    isFullScreen = window.styleMask.contains(.fullScreen)
                    // User-Anfrage 2026-09-07: Player soll IMMER direkt im Vollbild starten,
                    // nicht erst normal groß öffnen und dann (beim ersten `presentationSize`-Tick,
                    // siehe `sizeWindowToVideo`) sichtbar auf die Video-Zielgröße "springen". Löst
                    // beides gleichzeitig: kein sichtbarer Sprung mehr (sizeWindowToVideo no-opt
                    // dank des isFullScreen-Guards, sobald der Übergang hier lief) UND kein
                    // manueller Klick auf den Vollbild-Button mehr nötig. Kleine Verzögerung, da
                    // `toggleFullScreen` unmittelbar nach dem Erfassen des frisch geöffneten
                    // Fensters unzuverlässig war (derselbe Timing-Grund wie beim
                    // Collection-Behavior oben) — dem Fenster einen Moment geben, tatsächlich
                    // `isVisible`/key zu werden, bevor der Übergang angestoßen wird.
                    if !window.styleMask.contains(.fullScreen) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            if hostWindow === window, !window.styleMask.contains(.fullScreen) {
                                window.toggleFullScreen(nil)
                            }
                        }
                    }
                }
            }
            .frame(width: 0, height: 0)

            // tvOS-Fix 2026-09-03: Reihenfolge bewusst umgestellt — vorher gewann `player`
            // immer schon, sobald `AVPlayer(url:)` erfolgreich KONSTRUIERT wurde, selbst wenn
            // der zugehörige `AVPlayerItem` danach asynchron mit `.status == .failed`
            // scheiterte (siehe der neue Status-Check in `attachObservers`). Ein stiller
            // schwarzer Bildschirm statt einer Fehlermeldung war die Folge — `errorMessage`
            // muss Vorrang haben, damit ein Spätfehler den Player-Zweig sofort ablöst.
            if let errorMessage {
                VStack(spacing: 12) {
                    Text(errorMessage).foregroundStyle(.white)
                    Button("Schließen") { closePlayer() }
                }
            } else if let vlc {
                VLCVideoSurface(backend: vlc)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { toggleControlsVisibility() }
            } else if let player {
                NativePlayerView(player: player)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { toggleControlsVisibility() }
            } else {
                ProgressView().tint(.white)
            }
            #else
            // tvOS-Fix 2026-09-03: Reihenfolge bewusst umgestellt — vorher gewann `player`
            // immer schon, sobald `AVPlayer(url:)` erfolgreich KONSTRUIERT wurde, selbst wenn
            // der zugehörige `AVPlayerItem` danach asynchron mit `.status == .failed`
            // scheiterte (siehe der neue Status-Check in `attachObservers`). Ein stiller
            // schwarzer Bildschirm statt einer Fehlermeldung war die Folge — `errorMessage`
            // muss Vorrang haben, damit ein Spätfehler den Player-Zweig sofort ablöst.
            if let errorMessage {
                VStack(spacing: 12) {
                    Text(errorMessage).foregroundStyle(.white)
                    Button("Schließen") { closePlayer() }
                }
            } else if let player {
                ZStack {
                    NativePlayerView(player: player)
                        .ignoresSafeArea()
                    #if os(tvOS)
                    // tvOS-Fix 2026-09-04, zweiter Anlauf. Hintergrund: `isUserInteractionEnabled
                    // = false` auf der Video-Fläche (NativePlayerView.swift, gegen Fokus-Diebstahl
                    // durch AVPlayerViewController) blockiert dort JEDE Eingabe — der frühere
                    // `.onTapGesture` direkt auf der Video-Fläche feuerte deshalb nie. Der erste
                    // Ersatz (unsichtbarer Vollbild-`Button`) hatte zwei neue Fehler (User-Fotos):
                    // (a) sobald er Fokus bekam, malte tvOS seinen nativen weißen "Lift"-Effekt
                    //     über den GANZEN Bildschirm ("großes weißes Fenster", nicht wegzubekommen),
                    // (b) Pfeiltasten bewegten den Fokus auf diesen Button statt die Leiste zu holen.
                    // Jetzt: eine unsichtbare, fokussierbare Fläche OHNE Button-Semantik und mit
                    // `.focusEffectDisabled()` (kein Lift), die nur fokussierbar ist, solange die
                    // Leiste ausgeblendet ist — Select (Tap) UND jede Pfeiltaste holen die Leiste
                    // zurück. Sobald sie sichtbar ist, verliert diese Fläche die Fokussierbarkeit
                    // und die Fokus-Engine springt auf die echten Steuerelement-Buttons.
                    Color.clear
                        .contentShape(Rectangle())
                        .focusable(!controlsVisible)
                        .focusEffectDisabled()
                        .focused($tvFocusTarget, equals: .videoSurface)
                        .onTapGesture { resetAutoHide() }
                        .onMoveCommand { _ in resetAutoHide() }
                    #else
                    // iOS-Fix 2026-09-05 (User-Report: "Steuerelemente blenden sich beim
                    // Tippen auf den Bildschirm nicht wieder ein"): fehlte hier komplett —
                    // anders als im macOS-Zweig oben (`.onTapGesture` direkt auf
                    // `NativePlayerView`) gab es für iOS überhaupt keinen Tap-Handler, der
                    // `NativePlayerView`-Interaktion (`AVPlayerViewController`) war noch dazu
                    // interaktiv und schluckte den Tap (siehe NativePlayerView.swift-Fix).
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { toggleControlsVisibility() }
                    #endif
                }
            } else {
                ProgressView().tint(.white)
            }
            #endif

            // Untertitel-Overlay (WebVTT-Cues, siehe loadSubtitleCues). Rückt
            // hoch, wenn die Steuerleiste sichtbar ist, damit sie nicht überdeckt.
            if let cue = activeSubtitleText {
                VStack {
                    Spacer()
                    Text(cue)
                        .font(.system(size: 22 * subtitleScale, weight: .semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .shadow(color: .black.opacity(0.9), radius: 3, x: 0, y: 1)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                        .padding(.bottom, (controlsVisible ? 96 : 44) + (subtitleScale - 1) * 10)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            VStack {
                // User-Anfrage 2026-09-02: Titel/Auflösung lagen unten links direkt neben
                // dem Steuerfeld und kollidierten dort im Hochkantformat (schmale Breite)
                // damit — jetzt eigener Block oben links, komplett getrennt vom Steuerfeld.
                if player != nil {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            // tvOS-Fix 2026-09-08 (User-Feedback nach dem ersten Größen-Fix:
                            // Titel soll oben stehen, Auflösung darunter statt darüber) —
                            // Reihenfolge gegenüber vorher getauscht (Titel zuerst).
                            Text(item.displayTitle)
                                #if os(tvOS)
                                // tvOS-Fix 2026-09-04 (User-Report: Titel zu klein für die
                                // Fenstergröße): `.caption2` bleibt selbst mit tvOS' größeren
                                // Standard-Textstilen winzig auf einem 4K-Bildschirm — hier
                                // explizit größer.
                                // tvOS-Fix 2026-09-08 (User-Report: jetzt zu groß, Titel wird
                                // abgeschnitten): .title.bold() ≈ 76pt → 38pt (halbiert),
                                // zusammen mit der verbreiterten Frame unten passt der
                                // komplette Titel jetzt i. d. R. ohne Abschneiden. Größe vom
                                // User bestätigt (passt), nicht mehr angefasst.
                                .font(.system(size: 38, weight: .bold))
                                #else
                                .font(.caption2)
                                #endif
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if let currentResolutionLabel {
                                Text(currentResolutionLabel)
                                    #if os(tvOS)
                                    // tvOS-Fix 2026-09-08: erst auf 20pt halbiert, User wollte
                                    // sie dann doch etwas größer — 25pt.
                                    .font(.system(size: 25, weight: .bold))
                                    #else
                                    .font(.caption2.bold())
                                    #endif
                            }
                            #if os(tvOS)
                            // User-Wunsch 2026-09-08: "kann man nicht erkennen, ob Direct
                            // Play oder transcodiert wird, in welche Auflösung/Bitrate" —
                            // dritte Zeile mit Modus + Profil (Transcode) bzw. Quell-Codec
                            // + Original-Bitrate (Direct Play).
                            if let playbackQualityLabel {
                                Text(playbackQualityLabel)
                                    .font(.system(size: 20, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                            #endif
                        }
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.6), radius: 3)
                        #if os(tvOS)
                        // War 700pt bei .title-Schriftgröße; mit der kleineren Schrift (s.o.)
                        // passen jetzt spürbar längere Titel hinein, bevor lineLimit(1)
                        // abschneidet — auf 1100pt verbreitert (Bildschirm ist 1920pt breit,
                        // bleibt weit weg vom rechten Rand/den Steuerelementen).
                        .frame(maxWidth: 1100, alignment: .leading)
                        #else
                        .frame(maxWidth: 320, alignment: .leading)
                        #endif
                        Spacer()
                    }
                    #if os(tvOS)
                    // tvOS-Fixe 2026-09-08 (User-Feedback in mehreren Runden): Block 20pt
                    // weiter nach rechts (leading 20→40) und näher an den oberen Rand, aber
                    // nicht zu hoch — exakt ~50pt vom echten Bildschirmrand. Ohne
                    // `.ignoresSafeArea()` reserviert tvOS hier automatisch einen deutlich
                    // größeren Overscan-Sicherheitsabstand VOR dem Padding — der optische
                    // Gesamtabstand wäre damit spürbar mehr als die angegebenen 50pt.
                    .padding(.leading, 40)
                    .padding(.top, 50)
                    .ignoresSafeArea()
                    #else
                    .padding(.leading, 20)
                    .padding(.top, 28)
                    #endif
                } else {
                    Color.clear.frame(height: 1).padding(.top, 28)
                }
                Spacer()
                if player != nil || hasVLC {
                    PlayerControlsBar(
                            isPlaying: $isPlaying,
                            currentTime: $currentTime,
                            duration: duration,
                            isScrubbing: $isScrubbing,
                            volume: $volume,
                            trickplayCues: trickplayCues,
                            trickplaySprite: trickplaySprite,
                            hasPrev: hasPrev,
                            hasNext: hasNext,
                            onTogglePlay: { togglePlay(); resetAutoHide() },
                            onSkip: { delta in
                                seek(toAbsolute: currentTime + delta)
                                resetAutoHide()
                            },
                            onBoostSkip: { direction in
                                #if os(tvOS)
                                boostedSkip(direction)
                                #endif
                            },
                            onScrubEnd: { seek(toAbsolute: $0); resetAutoHide() },
                            onVolumeChange: { player?.volume = $0; setVLCVolume($0); resetAutoHide() },
                            onPrev: { Task { await jump(by: -1) } },
                            onNext: { Task { await jump(by: 1) } },
                            isFavorite: isFavorite,
                            onToggleFavorite: toggleFavorite,
                            onAddToPlaylist: { showingAddToPlaylist = true },
                            isFullScreen: fullScreenStateForControlsBar,
                            onToggleFullScreen: fullScreenToggleForControlsBar,
                            onClose: { teardown(); closePlayer() },
                            audioOptions: audioOptions,
                            selectedAudioOption: selectedAudioOption,
                            onSelectAudioOption: selectAudioOption,
                            transcodeAudioTracks: transcodeAudioTracks,
                            selectedTranscodeAudioIndex: selectedTranscodeAudioIndex,
                            onSelectTranscodeAudio: selectTranscodeAudio,
                            hasSubtitles: !subtitleCues.isEmpty,
                            subtitlesOn: subtitlesOn,
                            onToggleSubtitles: { subtitlesOn.toggle(); resetAutoHide() },
                            subtitleStreams: subtitleStreams,
                            selectedSubtitle: subtitlesOn ? selectedSubtitle : nil,
                            onSelectSubtitle: { selectSubtitle($0); resetAutoHide() },
                            avSubtitleOptions: avSubtitleOptions,
                            selectedAVSubtitle: selectedAVSubtitle,
                            onSelectAVSubtitle: { selectAVSubtitle($0); resetAutoHide() },
                            subtitleScale: subtitleScale,
                            onSelectSubtitleScale: { subtitleScale = $0; applySubtitleScale(); resetAutoHide() },
                            tvFocusTarget: $tvFocusTarget
                        )
                        .padding(.bottom, 24)
                        #if os(tvOS)
                        // User-Report 2026-09-08: "Steuerelemente blenden auch kurz aus,
                        // wenn man darin den Cursor bewegt. Die Zeit zum Ausblenden muss
                        // nach jeder Bewegung neu starten." — solange die Leiste sichtbar
                        // ist, resettet bisher NUR eine tatsächliche Aktion (Play/Pause,
                        // Skip, Lautstärke, …) den Auto-Hide-Timer, reines Fokus-Wandern
                        // zwischen den Buttons (Pfeiltasten ohne Klick) tat das nicht — der
                        // Timer lief also weiter und blendete die Leiste aus, während man
                        // noch aktiv navigierte. Gleiches `.onMoveCommand`-Muster wie beim
                        // unsichtbaren Video-Overlay oben (dort nur aktiv, wenn die Leiste
                        // ausgeblendet ist) — hier zusätzlich auf die sichtbare Leiste
                        // selbst, damit jede Richtungsbewegung den Timer neu startet.
                        .onMoveCommand { _ in resetAutoHide() }
                        #endif
                }
            }
            .opacity(controlsVisible ? 1 : 0)
            .animation(.easeInOut(duration: 0.25), value: controlsVisible)
            #if os(tvOS)
            // tvOS-Fix 2026-09-04: Opacity 0 nimmt die Buttons NICHT aus der Fokus-Engine —
            // eine unsichtbare Leiste könnte sonst weiterhin Fokus fangen und ein Select
            // würde blind z. B. 15s springen. Ausgeblendet = nicht fokussierbar; der
            // Fokus geht dann auf die Vollbild-Fläche (siehe `Color.clear.focusable(...)`).
            .disabled(!controlsVisible)
            #endif

            // „Nächste Folge automatisch starten" (User-Wunsch 2026-09-18):
            // bewusst als LETZTES Kind der ZStack — liegt damit über Video,
            // Untertiteln UND Steuerleiste. Am Serienfolgen-Ende ist die
            // Wiedergabe ohnehin beendet (ein Verdecken der Leiste stört also
            // nicht), und auf tvOS ist nur so garantiert, dass die beiden Knöpfe
            // nicht mit den Steuerfeld-Buttons um den Fokus konkurrieren.
            if let nextEpisodeItem {
                nextEpisodeBanner(for: nextEpisodeItem)
            }
            #if os(macOS)
            if vlc != nil, vlcAudioTracks.count > 1 || !vlcSubTracks.isEmpty {
                VStack {
                    HStack {
                        Spacer()
                        Menu {
                            if vlcAudioTracks.count > 1 {
                                Section("Tonspur") {
                                    ForEach(vlcAudioTracks) { t in
                                        Button { vlc?.currentAudioTrack = t.id; vlcAudioSel = t.id } label: {
                                            Text(t.name + (t.id == vlcAudioSel ? "  ✓" : ""))
                                        }
                                    }
                                }
                            }
                            if !vlcSubTracks.isEmpty {
                                Section("Untertitel") {
                                    Button { vlc?.currentSubtitleTrack = -1; vlcSubSel = -1 } label: {
                                        Text("Aus" + (vlcSubSel == -1 ? "  ✓" : ""))
                                    }
                                    ForEach(vlcSubTracks) { t in
                                        Button { vlc?.currentSubtitleTrack = t.id; vlcSubSel = t.id } label: {
                                            Text(t.name + (t.id == vlcSubSel ? "  ✓" : ""))
                                        }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "captions.bubble").padding(8)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .foregroundStyle(.white)
                        .padding(.trailing, 20)
                        .padding(.top, 28)
                    }
                    Spacer()
                }
                .opacity(controlsVisible ? 1 : 0)
            }
            #endif
        }
        #if os(tvOS)
        // tvOS-Fix 2026-09-04: physische Play/Pause-Taste der Fernbedienung. Vorher über
        // `MPRemoteCommandCenter` (Now-Playing-Kanal) — funktionierte nur für die erste
        // Pause, danach nicht mehr für Play: nach `pause()` gilt die App für tvOS nicht
        // mehr als aktiv abspielend und die Kommandos werden nicht mehr zugestellt.
        // `.onPlayPauseCommand` ist der fokus-basierte SwiftUI-Weg: feuert für die
        // fokussierte View ODER einen Vorfahren, also sowohl wenn die unsichtbare
        // Vollbild-Fläche als auch wenn ein Leisten-Button den Fokus hat. Genau EIN
        // Kanal — kein Doppel-Toggle mehr (pause+play = nichts) möglich.
        .onPlayPauseCommand {
            togglePlay()
            resetAutoHide()
        }
        #endif
        .task(id: item.id) { didRetryStall = false; await setUp() }
        .onDisappear {
            hideControlsTask?.cancel()
            #if os(macOS)
            NSCursor.setHiddenUntilMouseMoves(false)
            #endif
            teardown()
        }
        .sheet(isPresented: $showingAddToPlaylist) {
            AddToPlaylistSheet(item: item)
        }
        #if os(macOS)
        // User-Anfrage 2026-08-19: "Der Mauszeiger verschwindet nicht, wenn ich den Player
        // vergrößere" — bisher gab es GAR KEINE Cursor-Ausblendung, nur das eigene
        // Steuerfeld faded per Timer weg. `NSCursor` folgt jetzt `controlsVisible`. Bewegung
        // zählt zusätzlich als Aktivität (nicht nur Klicks) — sonst bliebe der Cursor
        // unsichtbar, obwohl man die Maus bewegt, weil `resetAutoHide()` bisher nur von
        // Button-Taps aus aufgerufen wurde.
        //
        // Real bug hit 2026-08-23 (User: "Mauszeiger verschwindet öfters auf der Seite" —
        // also außerhalb des Players!): `NSCursor.hide()`/`unhide()` ist ein app-weiter,
        // REFCOUNTED Stack, nicht auf dieses Fenster beschränkt. Falls `onDisappear` nicht
        // feuert (dasselbe bereits dokumentierte Zuverlässigkeitsproblem beim Schließen über
        // den nativen roten Knopf statt den eigenen "Schließen"-Button, siehe den
        // Gesehen-Sync-Fix oben bei `hasMarkedWatchedThisSession`) bleibt ein offener
        // `hide()`-Call für immer unbalanciert stehen — der Cursor bleibt dann versteckt,
        // auch auf der normalen Bibliotheksseite, weit nachdem der Player geschlossen wurde.
        // `setHiddenUntilMouseMoves(true)` hat kein Refcount-Problem: einmaliger, sich selbst
        // aufhebender Zustand, der bei JEDER Mausbewegung automatisch endet — kein `unhide()`
        // nötig, also nichts, das durch einen verpassten `onDisappear` leaken kann.
        .onContinuousHover { phase in
            if case .active = phase { resetAutoHide() }
        }
        .onChange(of: controlsVisible) { visible in
            if !visible { NSCursor.setHiddenUntilMouseMoves(true) }
        }
        #endif
    }

    private func toggleControlsVisibility() {
        controlsVisible.toggle()
        if controlsVisible { resetAutoHide() } else { hideControlsTask?.cancel() }
    }

    #if os(macOS)
    /// Real bug hit 2026-08-19, four times over: `.sheet`-based presentation fundamentally
    /// doesn't support real fullscreen no matter which window is targeted or how (frame-
    /// resize, `sheetParent`, cached/fresh main-window lookups all failed). Fix: the player
    /// is now a genuine `WindowGroup(id: "player")` window (see `PlayerLaunchCoordinator`),
    /// so `hostWindow` here is simply ITS OWN real, fullscreen-capable window — no more
    /// guessing which window is the "right" one.
    private func toggleFullScreen() {
        hostWindow?.toggleFullScreen(nil)
    }

    private func observeFullScreenChanges(for window: NSWindow) {
        NotificationCenter.default.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { _ in
            isFullScreenTransitioning = true
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { _ in
            isFullScreen = true
            isFullScreenTransitioning = false
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willExitFullScreenNotification, object: window, queue: .main) { _ in
            isFullScreenTransitioning = true
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { _ in
            isFullScreen = false
            isFullScreenTransitioning = false
        }
    }

    /// Clears the coordinator's tracked window reference no matter HOW the window closes —
    /// via `closePlayer()` (which already does this directly) OR via the user clicking the
    /// native red close button, which bypasses `closePlayer()` entirely. Without this, closing
    /// via the red button would leave `PlayerLaunchCoordinator.playerWindow` pointing at a
    /// dead window, so the NEXT play attempt would call `makeKeyAndOrderFront` on a closed
    /// window instead of opening a fresh one — silently doing nothing.
    private func observeWindowClose(for window: NSWindow) {
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            if PlayerLaunchCoordinator.shared.playerWindow === window {
                PlayerLaunchCoordinator.shared.playerWindow = nil
            }
            if PlayerLaunchCoordinator.shared.pendingPlayer != nil {
                PlayerLaunchCoordinator.shared.pendingPlayer = nil
            }
        }
    }

    private static let lastWindowWidthKey = "goldfish.player.lastWindowWidth"

    /// Setzt die Fenster-Inhaltsgröße exakt auf das Seitenverhältnis der echten Video-
    /// Auflösung — bei falschem Fensterformat legt AVPlayerView (Videogravity `resizeAspect`)
    /// sonst schwarze Balken oben/unten oder seitlich an. Breite basiert auf der zuletzt
    /// verwendeten Fensterbreite (persistiert), etwas hochskaliert ("etwas größer wie
    /// zuletzt geöffnet"), auf die neue Video-Breite umgerechnet und auf den sichtbaren
    /// Bildschirmbereich begrenzt.
    private func sizeWindowToVideo(_ videoSize: CGSize) {
        guard let window = hostWindow, isFullScreen == false, isFullScreenTransitioning == false else { return }
        let aspect = videoSize.width / videoSize.height
        guard aspect.isFinite, aspect > 0 else { return }

        let lastWidth = UserDefaults.standard.double(forKey: Self.lastWindowWidthKey)
        var width: CGFloat = lastWidth > 0 ? CGFloat(lastWidth) * 1.12 : 1100
        var height = width / aspect

        if let screenFrame = window.screen?.visibleFrame {
            let maxWidth = screenFrame.width * 0.92
            let maxHeight = screenFrame.height * 0.92
            if width > maxWidth { width = maxWidth; height = width / aspect }
            if height > maxHeight { height = maxHeight; width = height * aspect }
        }

        window.setContentSize(NSSize(width: width, height: height))
        window.center()
    }

    /// Merkt sich die aktuelle Fensterbreite für die nächste `sizeWindowToVideo`-Berechnung
    /// — läuft beim Schließen, sodass eine manuelle Größenänderung durch den User (Ziehen am
    /// Fensterrand) als neue Basis übernommen wird, nicht nur der automatisch gesetzte Wert.
    private func saveWindowSizeForNextTime() {
        guard let window = hostWindow, let contentSize = window.contentView?.frame.size, contentSize.width > 0 else { return }
        UserDefaults.standard.set(Double(contentSize.width), forKey: Self.lastWindowWidthKey)
    }
    #endif

    private func closePlayer() {
        reportStop(reason: "closed")
        #if os(macOS)
        // Real bug found 2026-08-19: this cleared the window (`hostWindow?.close()`) but
        // never reset `PlayerLaunchCoordinator.pendingPlayer` to nil — SwiftUI's
        // `WindowGroup(id: "player")` scene never learns the content should go away, since
        // that reset only happens the SwiftUI-native way via `dismissWindow(id:)` (macOS 14+,
        // unavailable at this app's macOS 13 deployment target). Closing the NSWindow directly
        // while SwiftUI still thinks it has live content to show for that scene leaves
        // SwiftUI's own window bookkeeping out of sync with AppKit's — the suspected cause of
        // the main window going fully untracked (empty "Fenster" menu) after closing/
        // minimizing the player, since AppKit's window-list an SwiftUI's scene graph can
        // diverge from there. Reset FIRST so the scene's body evaluates to nothing before the
        // window itself is torn down.
        saveWindowSizeForNextTime()
        PlayerLaunchCoordinator.shared.pendingPlayer = nil
        hostWindow?.close()
        #else
        dismiss()
        #endif
    }

    /// Plain (non-`#if`-gated) accessors for `PlayerControlsBar` — keeps the call site free
    /// of conditional-compilation syntax around individual arguments (that pattern doesn't
    /// parse cleanly inside a multi-argument initializer call).
    private var fullScreenStateForControlsBar: Bool {
        #if os(macOS)
        isFullScreen
        #else
        false
        #endif
    }
    private var fullScreenToggleForControlsBar: (() -> Void)? {
        #if os(macOS)
        { toggleFullScreen(); resetAutoHide() }
        #else
        nil
        #endif
    }

    /// Controls fade out after a few seconds of inactivity while playing (matches
    /// standard video-player conventions) — restarted on every scrub/skip/volume/tap.
    #if os(tvOS)
    // User-Anfrage 2026-09-04 (Korrektur nach erstem Anlauf, der stattdessen zu
    // Sprungpositionen sprang: "Spulen heißt für mich, dass das Video entsprechend
    // schnell läuft" — Vergleich mit Infuse): echtes beschleunigtes Abspielen über
    // `player.rate`, KEIN Sprung/Session-Neustart. Das läuft einfach schneller durch
    // den bereits laufenden Transcode-Stream statt ihn abzureißen — behebt nebenbei
    // auch das "Video startet dann leider nicht"-Problem der Sprung-Variante (jeder
    // Sprung weit voraus zwang einen kompletten `restartTranscodeSession`-Neustart).
    // `direction` ist +1 (vorwärts, "forward.fill"-Button) oder -1 (rückwärts,
    // "backward.fill"-Button). `isPlaying` aktualisiert sich automatisch über den
    // bestehenden `timeControlStatus`-Observer in `attachObservers`.
    private func boostedSkip(_ direction: Double) {
        guard let player else { return }
        let now = Date()
        if now.timeIntervalSince(lastSeekBoostAt) > 3 {
            seekBoostLevel = 0
        }
        lastSeekBoostAt = now
        let multiplier: Float
        switch seekBoostLevel {
        case 0: multiplier = 2
        case 1: multiplier = 4
        case 2: multiplier = 8
        default: multiplier = 1 // 4. Klick: zurück auf normale Geschwindigkeit
        }
        seekBoostLevel = (seekBoostLevel + 1) % 4

        if direction > 0 || multiplier == 1 {
            player.rate = multiplier
        } else if player.currentItem?.canPlayReverse == true {
            // Echtes Rückwärts-Decodieren nur, wenn die Quelle es unterstützt —
            // bei HLS/Transcode-Streams praktisch nie der Fall.
            player.rate = -multiplier
        } else {
            // Kein echtes Rückwärts-Abspielen über den Netzwerk-Stream möglich.
            // Fallback: Sprung zurück (bleibt meist innerhalb des bereits gepufferten
            // Bereichs, braucht daher normalerweise KEINEN Session-Neustart), danach
            // normal weiterspielen.
            seek(toAbsolute: max(0, currentTime - Double(multiplier) * 15))
            player.rate = 1
        }
        resetAutoHide()
    }
    #endif

    private func resetAutoHide() {
        #if os(tvOS)
        // Nur beim tatsächlichen Wieder-Einblenden explizit refokussieren (nicht bei
        // jedem Aufruf — resetAutoHide() läuft auch bei bereits sichtbarer Leiste,
        // z. B. nach jedem Skip/Lautstärke-Änderung, und würde sonst dem User
        // ständig den Fokus von einem anderen Button wegreißen).
        // User-Report 2026-09-04: Fokus blieb nach dem Wieder-Einblenden trotzdem hängen
        // ("kann nichts mehr auswählen") — Ursache vermutlich eine Race: der Play/Pause-
        // Button ist im selben Render-Durchlauf, in dem `controlsVisible` von false auf
        // true kippt, noch `.disabled(true)` (der äußere `.disabled(!controlsVisible)`-
        // Modifier hat den neuen Wert noch nicht verarbeitet) und daher noch kein gültiges
        // Fokus-Ziel — die Zuweisung verpufft. Fix: einen Runloop-Tick warten, bis der
        // Button durch die inzwischen aktualisierte `controlsVisible` wirklich wieder
        // fokussierbar ist.
        if !controlsVisible {
            Task { @MainActor in
                await Task.yield()
                tvFocusTarget = .playPause
            }
        }
        #endif
        controlsVisible = true
        hideControlsTask?.cancel()
        // User-Report 2026-09-04 (tvOS, aber plattformunabhängiger Bug): die Steuerelemente
        // verschwanden dauerhaft nicht mehr, auch ganz ohne jede Fernbedienungs-Eingabe. Ursache:
        // die alte Fassung prüfte NUR EINMALIG nach 3,5s, ob `isPlaying` gerade true ist — traf
        // dieser eine Check ausgerechnet auf eine kurze `timeControlStatus`-Schwankung (z. B.
        // kurzes Nachpuffern bei Transcode/HLS, siehe auch die "stall danger"-Warnung weiter
        // oben in dieser Datei), gab die Prüfung endgültig auf und NICHTS versuchte es je wieder
        // — die Steuerelemente blieben für den Rest der Wiedergabe sichtbar. Fix: statt einer
        // einmaligen Prüfung wiederholt alle 3,5s nachsehen, bis entweder wirklich ausgeblendet
        // werden kann oder der Task abgebrochen wird (neue Nutzer-Aktivität/Schließen).
        hideControlsTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                if Task.isCancelled { return }
                if isPlaying {
                    controlsVisible = false
                    #if os(tvOS)
                    tvFocusTarget = .videoSurface
                    #endif
                    return
                }
            }
        }
    }

    /// 🔴→✅ 2026-09-14: `teardown()` gab bis dahin NIE einen Stop-Report ab —
    /// nur `closePlayer()` (der explizite Schließen-Button) rief `reportStop`
    /// direkt auf. `teardown()` selbst läuft aber auch bei JEDEM `jump(by:)`/
    /// `jumpRandom(by:)` (⏭/⏮/Shuffle-Next), das zum NÄCHSTEN Item wechselt,
    /// OHNE den Player wirklich zu schließen — für das ALTE Item wurde dabei
    /// nie ein Stop gemeldet. Server-seitig blieb die zugehörige Transcode-
    /// Session dadurch bis zu 30 Min. mit voller Encoder-Last aktiv (siehe
    /// `StopAllForItem`/`stopSuppressWindow` im Server-Repo, `internal/
    /// playback/ffmpeg.go` — der server-seitige Fix half nur bei bereits
    /// GEMELDETEN Stops, hier fehlte der Report selbst komplett). Gefunden
    /// beim serverseitigen Untersuchen genau dieses Bug-Musters auf einer
    /// anderen Plattform (GoldfishLinux) — derselbe fehlende Stop-Report war
    /// hier strukturell (nicht nur eine seltene Race) bei JEDEM Next/Shuffle-
    /// Klick. Fix: `teardown()` meldet jetzt selbst den Stop, guarded durch
    /// `playbackStopReported` (kein Doppel-Report, falls `closePlayer()`
    /// bereits vorher gemeldet hat) UND `isServerPlayback` (lokale Offline-
    /// Downloads haben nie eine Server-Session, dafür darf kein Stop
    /// gemeldet werden).
    private func teardown() {
        // Ein noch laufender „Nächste Folge"-Countdown gehört zu DIESER
        // Wiedergabe-Session: schließt der Nutzer den Player, springt er manuell
        // weiter (⏮/⏭/Shuffle) oder scheitert die Wiedergabe, darf der Countdown
        // die nächste Folge nicht nachträglich starten. (Der reguläre
        // automatische Folgenwechsel ruft `teardown()` erst NACH
        // `nextEpisodeItem = nil`, siehe `playNextEpisodeNow` — dort ist das hier
        // also nur noch ein No-op.)
        cancelNextEpisodeCountdown()
        nextEpisodeItem = nil
        nextEpisodeTitle = ""
        if isServerPlayback {
            reportStop(reason: "closed")
        }
        resumeTimer?.invalidate()
        resumeTimer = nil
        if let token = timeObserverToken, let player { player.removeTimeObserver(token) }
        timeObserverToken = nil
        if let token = didEndObserverToken { NotificationCenter.default.removeObserver(token) }
        didEndObserverToken = nil
        if let token = errorLogObserverToken { NotificationCenter.default.removeObserver(token) }
        errorLogObserverToken = nil
        #if os(macOS)
        if let v = vlc {
            let seconds = v.currentSeconds
            vlcTimer?.invalidate()
            vlcTimer = nil
            v.stop()
            vlc = nil
            if seconds.isFinite, seconds > 0 {
                Task { await maybeMarkWatchedOrSaveResume(seconds: seconds) }
            }
        }
        #endif
        if let player {
            // Capture + pause synchronously — by the time an async Task actually runs,
            // `self.player` would already be nil below and saveResume() would no-op.
            let seconds = virtualOffset + player.currentTime().seconds
            player.pause()
            if seconds.isFinite, seconds > 0 {
                let capturedSeconds = seconds
                Task { await maybeMarkWatchedOrSaveResume(seconds: capturedSeconds) }
            }
        }
        player = nil
    }

    private func jump(by delta: Int) async {
        if let randomContext {
            await jumpRandom(by: delta, context: randomContext)
            return
        }
        let newIndex = queueIndex + delta
        guard queue.indices.contains(newIndex) else { return }
        // Manueller Wechsel (⏮/⏭) — Autoplay-Regel gilt hier nicht.
        startNextEpisodeFromBeginning = false
        // Manueller Wechsel (⏮/⏭): ein evtl. beim automatischen Folgenwechsel
        // übernommenes Profil gilt hier nicht mehr — gewollt ist weiterhin die
        // Vorwahl aus dem Detail-Dialog (`preferredProfile`).
        carriedOverProfile = nil
        teardown()
        queueIndex = newIndex
        item = queue[newIndex]
        // .task(id: item.id) picks up the new item and calls setUp() automatically.
    }

    private func jumpRandom(by delta: Int, context: RandomContext) async {
        guard !isLoadingRandomNext else { return }
        // Siehe `jump(by:)` — auch der Zufalls-/Shuffle-Wechsel ist ein manueller
        // Item-Wechsel, kein automatischer Folgenwechsel.
        carriedOverProfile = nil
        // Manueller Wechsel (kein Autoplay): hier gilt wieder der normale
        // Weiterschauen-Punkt der Ziel-Folge.
        startNextEpisodeFromBeginning = false
        if delta < 0 {
            let newIndex = randomHistoryIndex - 1
            guard randomHistory.indices.contains(newIndex) else { return }
            teardown()
            randomHistoryIndex = newIndex
            item = randomHistory[newIndex]
            return
        }
        // Already stepped back earlier and there's forward history — reuse it instead
        // of fetching a fresh random item, matching the web shuffle's history behavior.
        if randomHistoryIndex + 1 < randomHistory.count {
            teardown()
            randomHistoryIndex += 1
            item = randomHistory[randomHistoryIndex]
            return
        }
        isLoadingRandomNext = true
        defer { isLoadingRandomNext = false }
        guard let next = try? await client.randomItem(libraryId: context.libraryId, libraryIds: context.libraryIds, folderSelections: context.folderSelections, folder: context.folder, search: context.search, playlistId: context.playlistId) else { return }
        teardown()
        randomHistory.append(next)
        randomHistoryIndex = randomHistory.count - 1
        item = next
    }

    /// Populates `audioOptions`/`selectedAudioOption` from the asset's `.audible` media
    /// selection group, if it has more than one option — a single-track source (the common
    /// case) leaves the switcher hidden entirely (`PlayerControlsBar` only shows it when
    /// `audioOptions.count > 1`).
    private func loadAudioOptions(for player: AVPlayer) async {
        audioSelectionGroup = nil
        audioOptions = []
        selectedAudioOption = nil
        avSubtitleGroup = nil
        avSubtitleOptions = []
        selectedAVSubtitle = nil
        guard let asset = player.currentItem?.asset else { return }
        if let sg = try? await asset.loadMediaSelectionGroup(for: .legible) {
            let opts = AVMediaSelectionGroup.mediaSelectionOptions(from: sg.options, withoutMediaCharacteristics: [.containsOnlyForcedSubtitles])
            if !opts.isEmpty {
                avSubtitleGroup = sg
                avSubtitleOptions = opts
                selectedAVSubtitle = player.currentItem?.currentMediaSelection.selectedMediaOption(in: sg)
                applySubtitleScale()
            }
        }
        guard let group = try? await asset.loadMediaSelectionGroup(for: .audible) else { return }
        audioSelectionGroup = group
        audioOptions = group.options
        selectedAudioOption = player.currentItem?.currentMediaSelection.selectedMediaOption(in: group) ?? group.defaultOption
    }

    private func selectAVSubtitle(_ option: AVMediaSelectionOption?) {
        guard let group = avSubtitleGroup else { return }
        player?.currentItem?.select(option, in: group)
        selectedAVSubtitle = option
        applySubtitleScale()
    }

    /// Größe der eingebetteten (AVFoundation-)Untertitel: relative Schriftgröße in Prozent.
    private func applySubtitleScale() {
        guard let item = player?.currentItem else { return }
        let rule = AVTextStyleRule(textMarkupAttributes: [
            kCMTextMarkupAttribute_RelativeFontSize as String: subtitleScale * 100
        ])
        item.textStyleRules = rule.map { [$0] }
    }

    private func selectAudioOption(_ option: AVMediaSelectionOption) {
        guard let group = audioSelectionGroup else { return }
        player?.currentItem?.select(option, in: group)
        selectedAudioOption = option
    }

    /// Hängt `&audio=<index>` an eine Transcode-URL, wenn eine Nicht-Default-Spur
    /// gewählt ist. Der Server-Session-Key enthält den Audio-Index (`a%d`), ein
    /// Wechsel erzeugt also serverseitig eine eigene ffmpeg-Session.
    private func appendAudioParam(_ path: String) -> String {
        guard let idx = selectedTranscodeAudioIndex else { return path }
        let sep = path.contains("?") ? "&" : "?"
        return "\(path)\(sep)audio=\(idx)"
    }

    /// Transcode-Tonspur umschalten: Auswahl merken und die ffmpeg-Session an der
    /// aktuellen Position mit dem neuen `audio=`-Parameter neu starten. Browser-
    /// Pendant: `applySubtitleChoice`/Audio-`change`-Handler in `player.js`, die
    /// `applyPlayback` mit neuem Query erneut aufrufen.
    private func selectTranscodeAudio(_ index: Int) {
        guard isTranscode, index != selectedTranscodeAudioIndex else { return }
        selectedTranscodeAudioIndex = index
        restartTranscodeSession(atAbsolute: currentTime)
    }

    // MARK: - Untertitel-Overlay (WebVTT)

    /// Der aktuell aktive Untertitel-Text (Cue mit start ≤ currentTime ≤ end).
    private var activeSubtitleText: String? {
        guard subtitlesOn, !subtitleCues.isEmpty else { return nil }
        return subtitleCues.first(where: { currentTime >= $0.start && currentTime <= $0.end })?.text
    }

    /// Untertitel im laufenden Video wechseln (nil = aus).
    private func selectSubtitle(_ ps: PreferredSubtitle?) {
        selectedSubtitle = ps
        guard let ps else {
            subtitlesOn = false
            return
        }
        Task { await loadSubtitleCues(ps) }
    }

    /// Lädt die erzeugte WebVTT (📝 OCR / 🎤 KI), parst sie und aktiviert das Overlay.
    private func loadSubtitleCues(_ pref: PreferredSubtitle) async {
        let path = pref.vttPath(itemID: item.id)
        guard let vtt = try? await client.fetchText(serverPath: path) else {
            subtitleCues = []
            subtitlesOn = false
            return
        }
        let cues = Self.parseVTT(vtt)
        subtitleCues = cues
        subtitlesOn = !cues.isEmpty
    }

    static func parseVTT(_ raw: String) -> [SubtitleCue] {
        var text = raw
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var out: [SubtitleCue] = []
        for block in text.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let tIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[tIdx].components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = parseVTTTimestamp(parts[0]),
                  let end = parseVTTTimestamp(parts[1]) else { continue }
            let body = lines[(tIdx + 1)...]
                .joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                out.append(SubtitleCue(start: start, end: end, text: body))
            }
        }
        return out
    }

    static func parseVTTTimestamp(_ s: String) -> Double? {
        let token = s.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
        let comps = token.replacingOccurrences(of: ",", with: ".").split(separator: ":").map { Double($0) ?? 0 }
        switch comps.count {
        case 3: return comps[0] * 3600 + comps[1] * 60 + comps[2]
        case 2: return comps[0] * 60 + comps[1]
        default: return nil
        }
    }

    private func setUp() async {
        // Wiedergabe-Option des KONTOS spiegeln: sie kann seit dem letzten
        // Wiedergabe-Start in einer anderen App umgestellt worden sein. Fehler
        // (offline) werden geschluckt — dann gilt die lokale Kopie.
        await AutoPlayNextEpisodeSetting.refreshFromServer(using: client)
        // Verhindert, dass ein erneuter setUp()-Aufruf (Retry aus
        // `handlePlaybackFailure`, oder eine bislang nicht restlos
        // ausgeschlossene doppelte Ausführung, siehe `setupGeneration`-
        // Kommentar) einen bereits laufenden/fehlerhaften Player weiter im
        // Hintergrund senden lässt, während gleich ein zweiter erzeugt wird.
        player?.pause()
        setupGeneration += 1
        let myGeneration = setupGeneration
        errorMessage = nil
        didFinishPlayback = false
        // Protokoll-Ergänzung 2026-09-11 ("nicht nur Wiedergabe gestartet,
        // sondern auch beendet") — siehe reportStop()/reportError() unten;
        // genau EIN Stop-Report pro Session, egal ob über didPlayToEndTime
        // oder manuelles Schließen ausgelöst.
        playbackStopReported = false
        isServerPlayback = false
        isTranscode = false
        transcodeURLTemplate = nil
        virtualOffset = 0
        didRetryAfterEarlyFailure = false
        stallRecoveryTimes = []
        currentTime = 0
        duration = item.durationSec ?? 0
        currentResolutionLabel = nil
        playbackQualityLabel = nil
        playbackProfileUsed = nil
        isFavorite = item.favorite
        hasMarkedWatchedThisSession = false
        trickplayCues = []
        trickplaySprite = nil
        subtitleCues = []
        subtitlesOn = false
        subtitleStreams = []
        selectedSubtitle = nil
        // Bei jedem Item-Wechsel (⏮/⏭) zurück auf Server-Default; sonst würde die
        // Audiospur-Wahl vom vorigen Video auf ein Item mit ganz anderer
        // Stream-Reihenfolge übertragen.
        transcodeAudioTracks = []
        selectedTranscodeAudioIndex = nil
        if item.trickplayStatus == "done" {
            Task { await loadTrickplay() }
        }

        // Offline-first: if this item was downloaded, play the local file — works with no
        // network at all. Since 2026-08-27 the server itself already delivers a compatible
        // file for the download (`/api/download?compat=1`, see `internal/download` in the
        // server repo — mirrors what Jellyfin's official apps do: the SERVER decides/fixes
        // compatibility before the client ever sees the file, same way it already does for
        // Direct Play vs. transcode streaming). No client-side remux needed anymore for
        // downloads at all — `LocalTranscodeService` now only exists for local/external
        // libraries scanned directly off disk, which have no server to ask.
        if let localURL = downloads.localFileURL(itemId: item.id) {
            #if os(macOS)
            // Originaldateien (MKV, DTS …) kann AVPlayer nicht abspielen → VLC-Engine.
            if VLCBackend.isEnabled {
                let playable = (try? await AVURLAsset(url: localURL).load(.isPlayable)) ?? false
                if !playable || !VLCBackend.sidecarSubtitles(for: localURL).isEmpty {
                    let resume = (startFromBeginning || startNextEpisodeFromBeginning)
                        ? 0 : downloads.localResumeSeconds(itemId: item.id)
                    startVLC(localURL: localURL, resumeSec: resume)
                    Task { try? await client.touchPlayed(itemId: item.id) }
                    return
                }
            }
            #endif
            let p = AVPlayer(url: localURL)
            self.player = p
            attachObservers(to: p)
            await loadAudioOptions(for: p)
            // User-Anfrage 2026-08-19: "bei offline Dateien merkt er sich nicht, wo man
            // zuletzt war" — dieser Zweig hat nie eine Resume-Position gelesen. Rein lokaler
            // Speicher (siehe DownloadManager.localResumeSeconds), unabhängig vom Server.
            let resumeSec = (startFromBeginning || startNextEpisodeFromBeginning)
                ? 0 : downloads.localResumeSeconds(itemId: item.id)
            if resumeSec > 5 {
                await p.seek(to: CMTime(seconds: resumeSec, preferredTimescale: 600))
            }
            p.play()
            startResumeTimer(for: p)
            // Best-effort — offline abgespielte Downloads sollen, sobald wieder
            // Netz da ist, ebenfalls in "Zuletzt abgespielt" auftauchen; ohne
            // Netz schlägt das einfach lautlos fehl (siehe `touchPlayed`-Kommentar).
            Task { try? await client.touchPlayed(itemId: item.id) }
            return
        }

        do {
            let resumeSec = (startFromBeginning || startNextEpisodeFromBeginning)
                ? 0 : ((try? await client.getResume(itemId: item.id)) ?? 0)
            let playback = try await client.playback(itemId: item.id, profile: effectivePlaybackProfile)
            // A newer setUp() call may have started (and possibly already finished) while
            // the two awaits above were in flight — bail out before touching any shared
            // state or issuing a play-start report, see `setupGeneration` doc comment.
            guard myGeneration == setupGeneration else { return }
            // Bug-Fix 2026-09-11: NUR hier (der tatsächliche Play-Pfad), nie in
            // ItemDetailView.loadStreams — siehe reportPlaybackStart-Kommentar.
            Task { try? await client.reportPlaybackStart(itemId: item.id) }
            isServerPlayback = true
            // "Zuletzt abgespielt" (User-Report 2026-09-13: "geht immer noch
            // nicht") — dieser Aufruf fehlte hier komplett, siehe Kommentar
            // bei `touchPlayed` in GoldfishClient.
            Task { try? await client.touchPlayed(itemId: item.id) }
            isTranscode = playback.mode == "transcode"
            transcodeURLTemplate = isTranscode ? playback.url : nil
            playbackQualityLabel = Self.qualityLabel(for: playback)
            // Grundlage für die Auflösungs-Übernahme beim automatischen
            // Folgenwechsel (siehe `carriedOverProfile`): das Profil, mit dem
            // DIESE Folge tatsächlich läuft. Bei Direct Play gibt es keins
            // (nil = Automatisch/Original).
            playbackProfileUsed = isTranscode ? playback.profile : nil

            // Tonspur-Auswahl (nur Transcode): alle Quell-Audiospuren vom Server
            // übernehmen; Startwahl = Vorwahl aus dem Detail-Dialog, sonst die
            // als default markierte, sonst die erste.
            if isTranscode {
                transcodeAudioTracks = (playback.streams ?? []).filter { $0.type == "audio" }
                if let pref = preferredAudioIndex, transcodeAudioTracks.contains(where: { $0.index == pref }) {
                    selectedTranscodeAudioIndex = pref
                } else {
                    selectedTranscodeAudioIndex = transcodeAudioTracks.first(where: { $0.isDefault == true })?.index
                        ?? transcodeAudioTracks.first?.index
                }
            }
            // Alle einblendbaren Untertitel fürs Player-Menü (auch ohne Vorwahl).
            subtitleStreams = (playback.streams ?? []).filter { $0.type == "subtitle" && $0.isDisplayableGeneratedSub }
            selectedSubtitle = preferredSubtitle
            // Untertitel-Vorwahl aus dem Detail-Dialog laden (WebVTT-Overlay).
            if let ps = preferredSubtitle {
                await loadSubtitleCues(ps)
            }
            // Second checkpoint — `loadSubtitleCues` awaits too, another chance for a
            // newer setUp() call to have taken over in the meantime.
            guard myGeneration == setupGeneration else { return }

            let startAt = resumeSec > 5 ? resumeSec : 0
            // Real bug hit 2026-08-19 (User: "hatten wir schon im Browser") — same root
            // cause as DECISIONS.md "„Von Anfang" startet mitten im Film": the server caches
            // transcode sessions per (itemID, profile, audio, startSec, …). A `start=0`
            // session from an earlier playback of this item can still be alive (5 min idle
            // GC) with minutes of material already transcoded ahead — `StartOrGet` just
            // matches and reuses it, so the player gets handed a playlist that's already
            // far past position 0. Browser fix (player.js, `applyPlayback`): append `fresh=1`
            // whenever the resume position is 0, which makes the server force-stop any
            // existing session and start a clean one; `_t=<timestamp>` cache-busts so the
            // player doesn't reuse anything from its own memory for an identical URL either.
            let audioBase = isTranscode ? appendAudioParam(playback.url) : playback.url
            let requestURL = isTranscode ? transcodeURLWithParams(audioBase, start: startAt) : playback.url
            guard let streamURL = client.resolvedURL(forServerPath: requestURL) else {
                errorMessage = "Stream-URL konnte nicht ermittelt werden."
                reportPlaybackErrorToServer(errorMessage ?? "")
                return
            }
            virtualOffset = isTranscode ? startAt : 0

            // Diagnose 2026-09-03 (tvOS: "spielt nichts ab", stille FigStreamPlayer/CFHTTP/
            // HLS-FASB-Fehler in der Xcode-Konsole ohne jede AVPlayerItem-Fehlermeldung) —
            // zeigt die tatsächlich geladene URL (Schema/Host besonders wichtig: http vs.
            // https, LAN-IP vs. Domain), um den Netzwerk-Fehlschlag einzugrenzen.
            #if DEBUG
            print("[PlayerView] isTranscode=\(isTranscode) startAt=\(startAt) streamURL=\(streamURL.absoluteString)")
            #endif

            let p = AVPlayer(url: streamURL)
            self.player = p
            playerStartedAt = Date()
            attachObservers(to: p)
            // Nur bei Direct-Play sinnvoll — bei einer Transcode-Session entscheidet der
            // Server über die Audiospur (Browser-Pendant: das Audio-Dropdown dort), es gibt
            // hier serverseitig nur die eine ausgewählte Spur im Stream.
            if !isTranscode {
                await loadAudioOptions(for: p)
            }
            if !isTranscode, startAt > 0 {
                await p.seek(to: CMTime(seconds: startAt, preferredTimescale: 600))
            }
            p.play()
            startResumeTimer(for: p)
            armStartWatchdog(for: p, expectedStart: virtualOffset)
        } catch {
            errorMessage = error.localizedDescription
            reportPlaybackErrorToServer(error.localizedDescription)
        }
    }

    /// Anlauf-Wächter (Zufallswiedergabe-Hänger, 2026-11-05): Der Server liefert die Playlist,
    /// der Player fordert aber nie ein Segment an und bleibt bei „nicht abspielbar“ stehen.
    /// Rückt die Position nach 8 s nicht vor (und der Nutzer hat nicht pausiert), wird EINMAL
    /// komplett neu aufgebaut — dasselbe, was ein Sprung in der Zeitleiste bewirkt.
    private func armStartWatchdog(for p: AVPlayer, expectedStart: Double) {
        let startedAt = Date()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard player === p, errorMessage == nil, !didRetryStall, !isScrubbing else { return }
            let pos = p.currentTime().seconds
            let advanced = pos.isFinite && pos > 0.5
            let status = p.currentItem?.status.rawValue ?? -1
            if advanced { return }
            didRetryStall = true
            let msg = "Anlauf-Wächter: nach \(Int(Date().timeIntervalSince(startedAt))) s kein Fortschritt (pos=\(pos), item.status=\(status), timeControl=\(p.timeControlStatus.rawValue), start=\(expectedStart)) – Player wird neu aufgebaut"
            reportPlaybackErrorToServer(msg)
            await setUp()
        }
    }

    private func urlWithStart(_ path: String, start: Double) -> String {
        guard start > 0 else { return path }
        let separator = path.contains("?") ? "&" : "?"
        return "\(path)\(separator)start=\(start)"
    }

    /// Transcode-only: adds `start=`, a `_t=` cache-bust, and — only when starting at 0 —
    /// `fresh=1` so the server force-restarts any lingering session instead of handing back
    /// an already-advanced playlist. Mirrors `player.js`'s `applyPlayback` exactly (see
    /// DECISIONS.md "„Von Anfang" startet mitten im Film" for why every one of these three
    /// pieces is required together).
    private func transcodeURLWithParams(_ path: String, start: Double) -> String {
        var url = urlWithStart(path, start: start)
        let separator = url.contains("?") ? "&" : "?"
        url += "\(separator)_t=\(Int(Date().timeIntervalSince1970 * 1000))"
        if start == 0 {
            url += "&fresh=1"
        }
        return url
    }

    // MARK: - „Nächste Folge automatisch starten" (User-Wunsch 2026-09-18)

    /// Qualitäts-/Transcode-Profil für die aktuelle Wiedergabe: die Vorwahl aus dem
    /// Detail-Dialog, sonst das bei einer automatisch weitergestarteten Folge
    /// übernommene Profil der vorigen Folge (siehe `carriedOverProfile`).
    private var effectivePlaybackProfile: String? { StreamingSettings.serverProfile(preferredProfile ?? carriedOverProfile) }

    /// Wird aus dem `ended`-Beobachter aufgerufen (siehe `attachObservers`).
    /// Liefert `true`, wenn das Folgen-Ende durch das Hinweis-Overlay behandelt
    /// wurde — der Aufrufer bricht dann ab und startet insbesondere NICHT das
    /// nächste Zufallsvideo. `false` in allen anderen Fällen (Option aus,
    /// Nicht-Serien-Item, letzte oder nicht ermittelbare Folge) — bewusst ohne
    /// Fehlermeldung.
    private func presentNextEpisodePromptIfAvailable() async -> Bool {
        // Option AUS → exakt das heutige Verhalten: kein Overlay und vor allem
        // KEINE zusätzliche Server-Anfrage (die Ermittlung unten entfällt ganz).
        guard AutoPlayNextEpisodeSetting.isEnabled else { return false }
        guard item.isEpisode, nextEpisodeItem == nil, !isResolvingNextEpisode else { return false }
        isResolvingNextEpisode = true
        defer { isResolvingNextEpisode = false }
        guard let next = await nextEpisodeAfterCurrent() else { return false }
        nextEpisodeItem = next
        startNextEpisodeCountdown()
        return true
    }

    /// Nächste Folge DERSELBEN Serie — serverseitig bestimmt:
    /// `GET /api/items/{id}/next-episode` (seit Server v1.4.13).
    ///
    /// ⚠ Bewusst NICHT mehr selbst aus `fetchSeasons` hergeleitet (erste Fassung
    /// tat das und hatte einen echten Fehler): der Seasons-Endpoint expandiert
    /// Doppelfolgen in EINEN Slot je abgedeckter Folge, beide mit DERSELBEN
    /// `itemId`. „Der nächste Eintrag mit itemId" traf dadurch die zweite Hälfte
    /// der eigenen Datei — nach einer Doppelfolge hätte der Autoplay-Modus
    /// dieselbe Datei erneut gestartet. Der Server behandelt Doppelfolgen
    /// (`items.episode_end`) als Block, ordnet über `metadata.parent_id` (deckt
    /// auch über mehrere Ordner zusammengelegte Serien ab) und fasst
    /// Auflösungsvarianten zusammen; außerdem prüft er Bibliotheks-ACL und
    /// Altersfreigabe des angemeldeten Kontos. Genau EINE Stelle für diese Logik,
    /// identisch in allen Goldfish-Clients.
    private func nextEpisodeAfterCurrent() async -> Item? {
        // Nur Serien-Items: ein Film hat keine Folge, die auf ihn folgt. Für
        // Nicht-Episoden spart das den Server-Aufruf.
        guard item.isEpisode else { return nil }
        guard let response = try? await client.fetchNextEpisode(itemId: item.id) else { return nil }
        guard let next = response.next else { return nil }
        // TMDB-Folgentitel aus der Antwort merken: `Item.title` ist der
        // Dateiname, `displayTitle` (metadata.title) ist der Folgentitel. Der
        // Server löst das zentral auf (User-Wunsch 2026-09-18: der Hinweis soll
        // den TMDB-Namen nennen, nicht den der Datei).
        nextEpisodeTitle = response.nextTitle ?? ""
        return next
    }


    /// 10-Sekunden-Countdown des Hinweis-Overlays. Läuft er ab, startet die
    /// nächste Folge automatisch — genau derselbe Pfad wie „Jetzt abspielen".
    private func startNextEpisodeCountdown() {
        nextEpisodeCountdownTask?.cancel()
        nextEpisodeCountdown = 10
        #if os(tvOS)
        // Ohne explizites Fokus-Ziel bleibt der Fokus auf tvOS dort hängen, wo er
        // vor dem Overlay war (dieselbe Klasse von Problem wie in `resetAutoHide`)
        // — die beiden neuen Knöpfe wären per Fernbedienung dann nicht erreichbar.
        // Ein Runloop-Tick, weil die Knöpfe im selben Render-Durchlauf noch nicht
        // existieren (gleiche Race wie beim Wieder-Einblenden der Steuerleiste).
        Task { @MainActor in
            await Task.yield()
            tvFocusTarget = .nextEpisodePlay
        }
        #endif
        nextEpisodeCountdownTask = Task { @MainActor in
            while nextEpisodeCountdown > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                nextEpisodeCountdown -= 1
            }
            guard !Task.isCancelled else { return }
            playNextEpisodeNow()
        }
    }

    /// „Jetzt abspielen" UND abgelaufener Countdown: nächste Folge im SELBEN
    /// Player starten. `teardown()` + `item = next` ist derselbe Mechanismus wie
    /// ⏭ (`jump(by:)`) — `.task(id: item.id)` ruft danach automatisch `setUp()`
    /// für die neue Folge auf, mit demselben Auflösungs-/Transcode-Profil wie
    /// die vorige (`preferredProfile` bleibt als `let` erhalten,
    /// `carriedOverProfile` übernimmt das tatsächlich genutzte Profil).
    private func playNextEpisodeNow() {
        guard let next = nextEpisodeItem else { return }
        cancelNextEpisodeCountdown()
        nextEpisodeItem = nil
        carriedOverProfile = effectivePlaybackProfile
        // Nächste Folge IMMER von Anfang (User-Vorgabe 2026-09-18) — der
        // gespeicherte Weiterschauen-Punkt dieser Folge bleibt erhalten.
        startNextEpisodeFromBeginning = true
        // Stop-Report und „gesehen"-Markierung für die beendete Folge sind bereits
        // durchgelaufen (`playbackStopReported`/`hasMarkedWatchedThisSession` sind
        // gesetzt) — `teardown()` meldet also nichts doppelt und überschreibt
        // keine auf 0 zurückgesetzte Resume-Position mit dem Videoende.
        teardown()
        item = next
    }

    /// „Abbrechen": der Player bleibt am Ende stehen, es passiert nichts weiter.
    private func cancelNextEpisode() {
        cancelNextEpisodeCountdown()
        nextEpisodeItem = nil
        #if os(tvOS)
        tvFocusTarget = controlsVisible ? .playPause : .videoSurface
        #endif
    }

    private func cancelNextEpisodeCountdown() {
        nextEpisodeCountdownTask?.cancel()
        nextEpisodeCountdownTask = nil
        nextEpisodeCountdown = 0
    }

    /// Hinweis-Overlay am Serienfolgen-Ende: Countdown + „Jetzt abspielen" /
    /// „Abbrechen". Auf tvOS sind die beiden Knöpfe explizite
    /// `FocusState`-Ziele (siehe `startNextEpisodeCountdown`), damit sie per
    /// D-Pad erreichbar sind.
    @ViewBuilder
    private func nextEpisodeBanner(for next: Item) -> some View {
        VStack {
            Spacer()
            VStack(alignment: .leading, spacing: 14) {
                Text("Nächste Folge startet in \(nextEpisodeCountdown) s")
                    #if os(tvOS)
                    .font(.system(size: 32, weight: .semibold))
                    #else
                    .font(.headline)
                    #endif
                    .monospacedDigit()
                VStack(alignment: .leading, spacing: 4) {
                    if let show = item.showName {
                        Text(show)
                            #if os(tvOS)
                            .font(.system(size: 22))
                            #else
                            .font(.caption)
                            #endif
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    Text(nextEpisodeLabel(next))
                        #if os(tvOS)
                        .font(.system(size: 28, weight: .bold))
                        #else
                        .font(.subheadline.bold())
                        #endif
                        .lineLimit(2)
                }
                HStack(spacing: 16) {
                    Button {
                        playNextEpisodeNow()
                    } label: {
                        Text("Jetzt abspielen")
                    }
                    #if os(tvOS)
                    .focused($tvFocusTarget, equals: .nextEpisodePlay)
                    #else
                    .buttonStyle(.borderedProminent)
                    #endif
                    Button {
                        cancelNextEpisode()
                    } label: {
                        Text("Abbrechen")
                    }
                    #if os(tvOS)
                    .focused($tvFocusTarget, equals: .nextEpisodeCancel)
                    #endif
                }
            }
            .foregroundStyle(.white)
            .padding(24)
            .frame(maxWidth: 520, alignment: .leading)
            .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 16))
            .shadow(color: .black.opacity(0.6), radius: 12)
            .padding(.horizontal, 24)
            .padding(.bottom, 120)
        }
        .transition(.opacity)
    }

    /// Anzeigename der nächsten Folge: „S01E02 · Folgentitel (TMDB)".
    /// Titel-Kette: `nextTitle` des Servers → `Item.displayTitle`
    /// (metadata.title) → Dateiname. Der Serverwert steht zuerst, weil er die
    /// Auflösung schon getroffen hat; die beiden Fallbacks decken alte
    /// Server-Versionen und nicht angereicherte Folgen ab.
    private func nextEpisodeLabel(_ next: Item) -> String {
        let title = !nextEpisodeTitle.isEmpty
            ? nextEpisodeTitle
            : (!next.displayTitle.isEmpty ? next.displayTitle : next.title)
        if let code = next.episodeCode { return "\(code) · \(title)" }
        return title
    }

    private func attachObservers(to player: AVPlayer) {
        isPlaying = true
        player.volume = volume
        resetAutoHide()

        // [weak player]: the closure is stored ON `player` itself (addPeriodicTimeObserver
        // registers it internally) — capturing `player` strongly here creates a genuine
        // retain cycle that keeps the AVPlayer alive (and, worse, still audible if pause()
        // is ever skipped on some path) even after every other reference is dropped.
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak player] time in
            guard !isScrubbing, let player else { return }
            // tvOS-Fix 2026-09-03 (User-Report: "spielt nichts ab", stiller schwarzer
            // Bildschirm ohne jede Meldung): bisher wurde ein asynchron gescheiterter
            // `AVPlayerItem` (z. B. Netzwerk-/URL-Fehler NACH dem erfolgreichen
            // `AVPlayer(url:)`-Konstruktor-Aufruf) nirgendwo beobachtet — `errorMessage`
            // blieb nil, der `player`-Zweig (siehe body oben) zeigte einfach dauerhaft
            // Schwarz. Reuse des ohnehin laufenden 0,5s-Timers statt eines eigenen KVO-
            // Observers.
            if player.currentItem?.status == .failed, errorMessage == nil, !didFinishPlayback {
                // Dieselbe -12888-Wiederaufnahme wie im Error-Log-Pfad, falls AVPlayer
                // das Item direkt als gescheitert markiert.
                if (player.currentItem?.error as NSError?)?.code == -12888, recoverStalledTranscode() { return }
                handlePlaybackFailure(player.currentItem?.error?.localizedDescription ?? "Wiedergabe fehlgeschlagen.")
                return
            }
            currentTime = virtualOffset + time.seconds
            if duration <= 0, let itemDuration = player.currentItem?.duration.seconds, itemDuration.isFinite, itemDuration > 0 {
                duration = virtualOffset + itemDuration
            }
            isPlaying = player.timeControlStatus == .playing
            if let size = player.currentItem?.presentationSize, size.width > 0, size.height > 0 {
                currentResolutionLabel = Self.resolutionLabel(for: size)
                #if os(macOS)
                if !hasSizedWindowToVideo {
                    hasSizedWindowToVideo = true
                    sizeWindowToVideo(size)
                }
                #endif
            }
        }

        // Sicherheitsnetz analog player.js' `vjs.on("ended", …)` (CLAUDE.md "markWatchedNow:
        // gemeinsamer Pfad für 90-%-Threshold UND ended-Event"): der 90-%-Check in
        // `maybeMarkWatchedOrSaveResume` verlässt sich auf `item.durationSec` vom Server —
        // bei manchen yt-dlp-Privat-Lib-Downloads ist dieser ffprobe-Wert unzuverlässig
        // (falsch hoch geschätzt bei defekten/gemergten Containern), sodass 90 % der
        // GEMELDETEN Laufzeit real nie erreicht wird, obwohl das Video fertig durchgelaufen
        // ist (User-Bericht 2026-08-19: "Was der Frühling kostet" wurde nicht als gesehen
        // markiert). `didPlayToEndTimeNotification` ist unabhängig von der Dauer-Berechnung
        // und feuert garantiert beim echten Ende — markiert dann unconditional als gesehen.
        didEndObserverToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: player.currentItem,
            queue: .main
        ) { _ in
            // Ab hier ist die Wiedergabe inhaltlich vorbei: späte Stream-Fehler
            // (AVPlayer lädt die EVENT-Playlist nach, der Server hat die
            // Sitzung schon beendet) sind Folgen des Endes, keine Abbrüche.
            didFinishPlayback = true
            Task {
                reportStop(reason: "ended")
                await markWatchedNow()
                // User-Wunsch 2026-09-18 („Nächste Folge automatisch starten"):
                // endet eine Serienfolge und ist die Option aktiv, zunächst die
                // nächste Folge DERSELBEN Serie ermitteln und den Hinweis mit
                // 10-Sekunden-Countdown zeigen. Nur wenn das NICHT greift
                // (Option aus, Nicht-Serien-Item, letzte Folge der Serie oder
                // keine Folge ermittelbar), läuft das bisherige Verhalten
                // unverändert weiter.
                if await presentNextEpisodePromptIfAvailable() { return }
                // User-Wunsch 2026-08-28: im Zufallsmodus am Videoende automatisch
                // das nächste Zufallsvideo starten (wie der Browser-Shuffle,
                // player.js `vjs.on("ended", …)` → nächstes Item). jumpRandom(by:1)
                // ist derselbe Pfad wie ein Klick auf ⏭.
                if let ctx = randomContext {
                    await jumpRandom(by: 1, context: ctx)
                }
            }
        }

        errorLogObserverToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemNewErrorLogEntry,
            object: player.currentItem,
            queue: .main
        ) { [weak player] _ in
            // Nach dem Ende NICHTS mehr melden (siehe `didFinishPlayback`): die
            // Anfrage, die hier scheitert, ist das Nachladen der bereits
            // abgelaufenen Playlist — für den Nutzer ist die Folge fertig.
            guard !didFinishPlayback, nextEpisodeItem == nil else { return }
            guard errorMessage == nil,
                  let event = player?.currentItem?.errorLog()?.events.last else { return }
            let comment = event.errorComment ?? "unbekannter Netzwerkfehler"
            // 503 „Service Unavailable" ist die Antwort des Servers für einen
            // TEMPORÄREN Zustand (z. B. direkt nach einem gemeldeten
            // Wiedergabe-Ende wird 3 s lang keine neue Umwandlung desselben
            // Items gestartet). Am Rand unserer wachsenden EVENT-Playlist lädt
            // AVPlayer die Playlist von sich aus nach — trifft es dieses
            // Fenster, war die Folge ein modaler Abspielfehler („Stream-Fehler
            // (-16849) … HTTP 503", User-Report macOS 2026-09-18, zweimal).
            // AVPlayer versucht es danach von selbst erneut (im Server-Log
            // sichtbar: der nächste Abruf gelingt) — der Nutzer soll davon
            // nichts sehen. Echte Ausfälle bleiben sichtbar: 500 und alles
            // ohne diesen Hinweis werden weiter gemeldet.
            if comment.localizedCaseInsensitiveContains("503")
                || comment.localizedCaseInsensitiveContains("service unavailable") {
                return
            }
            // 502/504 kommen vom Reverse-Proxy, solange der Server-Container
            // neu startet (Deploy, ein paar Sekunden). Ebenfalls vorübergehend:
            // der Server legt die Sitzung danach an derselben Stelle neu an
            // (VOD-Playlist), AVPlayer versucht es von selbst erneut
            // (User-Report macOS 2026-09-26: „HTTP 502: Bad Gateway" genau
            // während eines Deploys).
            if comment.localizedCaseInsensitiveContains("502")
                || comment.localizedCaseInsensitiveContains("bad gateway")
                || comment.localizedCaseInsensitiveContains("504")
                || comment.localizedCaseInsensitiveContains("gateway timeout") {
                return
            }
            // tvOS-Fix 2026-09-04 (User-Report auf echtem Gerät: "Stream-Fehler (-16832)"
            // erschien zweimal, im jeweils NÄCHSTEN Versuch spielte das Video dann aber
            // trotzdem): dieser Observer wurde als generischer Auffang für stille 401-
            // Fehlschläge gebaut (siehe Kommentar oben), behandelt aber JEDEN neuen
            // Error-Log-Eintrag als fatal — inklusive harmloser, sich selbst erholender
            // HLS-Pufferwarnungen wie "restarting 2.002000s from end of live playlist;
            // target duration 2s - stall danger". Das ist AVFoundations normales
            // Verhalten am Rand unserer wachsenden `#EXT-X-PLAYLIST-TYPE:EVENT`-Playlist
            // (Client holt kurzzeitig den Server ein, bevor das nächste Segment fertig
            // transkodiert ist) — kein echter Abbruch, AVPlayer puffert einfach nach.
            // Fix: dieses bekannte, unschädliche Muster explizit ausfiltern statt jeden
            // Log-Eintrag als Totalausfall zu werten.
            if comment.localizedCaseInsensitiveContains("stall danger")
                || comment.localizedCaseInsensitiveContains("end of live playlist") {
                return
            }
            // -12888 „Playlist File unchanged for longer than 1.5 * target duration“
            // (User-Report tvOS 2026-09-25): ffmpeg stockte auf dem Server 8 s lang
            // (Log: seg02778 → seg02779), obwohl es rund 80 Minuten VOR der Wiedergabe
            // lag. AVPlayer toleriert bei unserer EVENT-Playlist mit 2-s-Segmenten nur
            // ~3 s ohne Änderung — egal wie viel Vorlauf da ist. Kein echter Ausfall:
            // still an derselben Stelle neu verbinden statt den Film abzubrechen.
            if event.errorStatusCode == -12888 || comment.localizedCaseInsensitiveContains("playlist file unchanged") {
                if recoverStalledTranscode() { return }
            }
            handlePlaybackFailure("Stream-Fehler (\(event.errorStatusCode)): \(comment)")
        }
    }

    /// Verbindet eine hängende Transcode-Wiedergabe still neu (siehe -12888 oben):
    /// dieselbe Server-Sitzung (gleiches `start=`, OHNE `fresh=1` → der Server
    /// liefert die bestehende, weit vorausgelaufene Sitzung aus, kein neues ffmpeg)
    /// in einem frischen AVPlayer öffnen und an die aktuelle Stelle springen.
    /// Höchstens 3 Versuche in 2 Minuten — hängt der Server wirklich, erscheint
    /// danach die normale Fehlermeldung. Liefert false, wenn nicht wiederaufgenommen
    /// wurde (dann greift die übliche Fehlerbehandlung).
    private func recoverStalledTranscode() -> Bool {
        guard isTranscode, let template = transcodeURLTemplate, let oldPlayer = player else { return false }
        let now = Date()
        stallRecoveryTimes = stallRecoveryTimes.filter { now.timeIntervalSince($0) < 120 }
        guard stallRecoveryTimes.count < 3 else { return false }
        stallRecoveryTimes.append(now)

        let relative = oldPlayer.currentTime().seconds
        guard relative.isFinite,
              let url = client.resolvedURL(forServerPath: urlWithStart(appendAudioParam(template), start: virtualOffset)) else { return false }
        let wasPlaying = oldPlayer.timeControlStatus != .paused

        if let token = timeObserverToken { oldPlayer.removeTimeObserver(token) }
        timeObserverToken = nil
        if let token = errorLogObserverToken { NotificationCenter.default.removeObserver(token) }
        errorLogObserverToken = nil
        if let token = didEndObserverToken { NotificationCenter.default.removeObserver(token) }
        didEndObserverToken = nil
        oldPlayer.pause()

        let p = AVPlayer(url: url)
        self.player = p
        attachObservers(to: p)
        p.seek(to: CMTime(seconds: max(0, relative), preferredTimescale: 600),
               toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            if wasPlaying { p.play() }
        }
        #if DEBUG
        print("[PlayerView] -12888: Transcode still neu verbunden bei \(virtualOffset + relative)s")
        #endif
        return true
    }

    /// Meldet das Ende einer Wiedergabe-Session ans Server-Protokoll (User-
    /// Wunsch 2026-09-11: "nicht nur Wiedergabe gestartet, sondern auch
    /// beendet") — Mac/iOS/tvOS-Gegenstück zu `player.js reportPlaybackStop`.
    /// Genau EIN Report pro Session (`playbackStopReported`-Flag, per
    /// `setUp()` zurückgesetzt), egal ob über `didPlayToEndTime` oder
    /// manuelles Schließen ausgelöst. Best-effort (`try?`) — offline/ohne
    /// Netz bleibt es einfach aus, kein Blocker fürs Schließen des Players.
    /// WICHTIG: Item-ID, Position und Dauer werden SYNCHRON erfasst, bevor der Task startet.
    /// Früher las der Task `item.id` erst beim Ausführen — nach ⏭/Zufall war `item` dann schon
    /// das NEUE Video, der Server sperrte dieses per `StopAllForItem` für 3 s (503) und der
    /// frisch gestartete Stream scheiterte → grauer „nicht abspielbar“-Bildschirm (2026-11-07).
    private func reportStop(reason: String) {
        guard !playbackStopReported else { return }
        playbackStopReported = true
        let id = item.id, pos = currentTime, dur = duration
        let client = self.client
        Task { try? await client.reportPlaybackStop(itemId: id, reason: reason, positionSec: pos, durationSec: dur) }
    }

    /// Meldet einen Wiedergabe-Fehler ans Server-Protokoll (User-Wunsch
    /// 2026-09-11: "wenn zum Beispiel ein Video abbricht"). Best-effort, wie
    /// `reportStop`.
    private func reportPlaybackErrorToServer(_ message: String) {
        Task { try? await client.reportPlaybackError(itemId: item.id, message: message) }
    }

    /// Zentraler Fehler-Eintrittspunkt für beide Beobachter in `attachObservers`
    /// (AVPlayerItem-Status `.failed` und `.AVPlayerItemNewErrorLogEntry`).
    /// Siehe `playerStartedAt`-Kommentar oben: ein Fehler innerhalb der ersten
    /// 5s nach Player-Erzeugung wird EINMAL still per komplettem `setUp()`-
    /// Rerun neu versucht (holt Resume-Position + Stream-URL frisch), statt
    /// sofort eine Fehlermeldung zu zeigen — deckt die Anlauf-Race ab, bei der
    /// der Server das allererste Segment/die Playlist noch nicht fertig hatte.
    /// Ein Fehler NACH diesem Zeitfenster (oder ein zweiter Fehler trotz
    /// Retry) zeigt wie bisher die Fehlermeldung — ein echter, länger
    /// laufender Abbruch (z. B. WLAN-Verlust nach Stunden, siehe Server-
    /// Report "Martin"/-1005) wird dadurch NICHT verschluckt.
    private func handlePlaybackFailure(_ message: String) {
        guard errorMessage == nil else { return }
        if !didRetryAfterEarlyFailure,
           let startedAt = playerStartedAt,
           Date().timeIntervalSince(startedAt) < 5 {
            didRetryAfterEarlyFailure = true
            Task { await setUp() }
            return
        }
        errorMessage = message
        reportPlaybackErrorToServer(message)
    }

    /// Unconditional "gesehen"-Markierung beim echten Wiedergabe-Ende — Ergänzung zu
    /// `maybeMarkWatchedOrSaveResume`'s 90-%-Heuristik, siehe deren Aufrufstelle oben.
    private func markWatchedNow() async {
        guard !hasMarkedWatchedThisSession else { return }
        hasMarkedWatchedThisSession = true
        downloads.updateCachedWatched(itemId: item.id, watched: true)
        if (try? await client.setWatched(itemId: item.id, watched: true)) != nil {
            downloads.clearPendingWatchedSync(itemId: item.id)
        } else {
            // Offline (oder sonst ein Netzwerkfehler) — Server erfährt es sonst NIE, siehe
            // `DownloadManager.queuePendingWatchedSync`-Kommentar. Wird automatisch nachgeholt,
            // sobald wieder eine Session bestätigt wird (`RootView.syncPendingWatched`).
            downloads.queuePendingWatchedSync(itemId: item.id)
        }
        try? await client.setResume(itemId: item.id, positionSec: 0)
    }

    /// Same bucket formula as `Item.resolutionLabel` (`max(height, width*9/16)`) — keeps
    /// Cinemascope sources (e.g. 1920×800) correctly bucketed as 1080p instead of 720p, and
    /// keeps the label consistent with the rest of the app instead of a second convention.
    private static func resolutionLabel(for size: CGSize) -> String {
        let effective = max(Double(size.height), Double(size.width) * 9.0 / 16.0)
        switch effective {
        case 2000...: return "4K"
        case 1000..<2000: return "1080p"
        case 700..<1000: return "720p"
        default: return "\(Int(effective))p"
        }
    }

    /// User-Wunsch 2026-09-08: "Direct Play oder transcodiert, in welche
    /// Auflösung/Bitrate" sichtbar machen. Bei Direct Play die Quelldatei-Infos
    /// (Codec + Original-Bitrate, beide schon Teil von `item`), bei Transcode
    /// das vom Server gewählte Profil-Label (enthält Ziel-Auflösung+Bitrate
    /// bereits fertig formatiert, z. B. "1080p · 5 Mbps (mittel)") — kein
    /// eigenes Bitrate-Formatting nötig, derselbe Text wie im Browser.
    private static func qualityLabel(for playback: PlaybackResponse) -> String {
        if playback.mode == "transcode" {
            let profileLabel = playback.profiles?.first(where: { $0.id == playback.profile })?.label
            return "Transcode · \(profileLabel ?? playback.profile ?? "?")"
        }
        var parts = ["Direct Play"]
        if let codec = playback.item.videoCodec, !codec.isEmpty {
            parts.append(codec.uppercased())
        }
        if let kbps = playback.item.bitrateKbps, kbps > 0 {
            parts.append(String(format: "%.1f Mbps", Double(kbps) / 1000.0))
        }
        return parts.joined(separator: " · ")
    }

    private var hasVLC: Bool {
        #if os(macOS)
        vlc != nil
        #else
        false
        #endif
    }

    private func setVLCVolume(_ v: Float) {
        #if os(macOS)
        vlc?.setVolume(v)
        #endif
    }

    #if os(macOS)
    /// Spielt die heruntergeladene Originaldatei über VLCKit (kein AVPlayer, keine Umwandlung).
    private func startVLC(localURL: URL, resumeSec: Double) {
        let backend = VLCBackend(url: localURL, startSeconds: resumeSec > 5 ? resumeSec : 0)
        backend.setVolume(volume)
        vlc = backend
        isPlaying = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            backend.play()
            for sub in VLCBackend.sidecarSubtitles(for: localURL) { backend.addSubtitleFile(sub) }
        }
        vlcTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            Task { @MainActor in
                guard let v = vlc, v === backend else { return }
                if v.hasFailed {
                    errorMessage = "Die Datei konnte auch mit der VLC-Engine nicht abgespielt werden."
                    teardown()
                    return
                }
                if v.hasEnded {
                    isPlaying = false
                    await maybeMarkWatchedOrSaveResume(seconds: max(duration, v.durationSeconds))
                    return
                }
                if !isScrubbing { currentTime = v.currentSeconds }
                let d = v.durationSeconds
                if d > 0 { duration = d }
                isPlaying = v.isPlaying
                let a = v.audioTracks, st = v.subtitleTracks
                if a.count != vlcAudioTracks.count || st.count != vlcSubTracks.count {
                    vlcAudioTracks = a
                    vlcSubTracks = st
                    vlcAudioSel = v.currentAudioTrack
                    vlcSubSel = v.currentSubtitleTrack
                }
            }
        }
        resumeTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            Task { @MainActor in
                guard let v = vlc, v.currentSeconds > 0 else { return }
                await maybeMarkWatchedOrSaveResume(seconds: v.currentSeconds)
            }
        }
        resetAutoHide()
    }
    #endif

    private func togglePlay() {
        #if os(macOS)
        if let vlc {
            if vlc.isPlaying { vlc.pause() } else { vlc.play() }
            return
        }
        #endif
        guard let player else { return }
        if player.timeControlStatus == .playing {
            player.pause()
        } else {
            player.play()
        }
    }

    /// `target` is an absolute position in the item's full runtime (matches what the
    /// scrubber/labels show). For direct play this is just a normal seek; for a
    /// transcode session it may require starting a fresh ffmpeg session at `target`
    /// if that's outside what the current session has produced so far.
    private func seek(toAbsolute target: Double) {
        #if os(macOS)
        if let vlc {
            let clamped = duration > 0 ? max(0, min(target, duration)) : max(0, target)
            vlc.seek(to: clamped)
            currentTime = clamped
            return
        }
        #endif
        guard let player else { return }
        let clamped = duration > 0 ? max(0, min(target, duration)) : max(0, target)

        guard isTranscode else {
            player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
            currentTime = clamped
            return
        }

        let relative = clamped - virtualOffset
        let seekable = player.currentItem?.seekableTimeRanges.last?.timeRangeValue
        let withinSeekable = seekable.map { relative >= CMTimeGetSeconds($0.start) && relative <= CMTimeGetSeconds($0.start) + CMTimeGetSeconds($0.duration) } ?? false

        if relative >= 0, withinSeekable {
            player.seek(to: CMTime(seconds: relative, preferredTimescale: 600))
            currentTime = clamped
        } else {
            restartTranscodeSession(atAbsolute: clamped)
        }
    }

    private func restartTranscodeSession(atAbsolute target: Double) {
        guard let template = transcodeURLTemplate,
              let url = client.resolvedURL(forServerPath: urlWithStart(appendAudioParam(template), start: target)) else { return }
        let wasPlaying = isPlaying

        // Explicitly silence + release the outgoing session — swapping `self.player` alone
        // does NOT stop the old AVPlayer, it just changes what the view *shows*; the old
        // instance keeps producing audio in the background otherwise (real bug hit 2026-08-17:
        // scrubbing past the buffered range played both the old and new session at once).
        if let token = timeObserverToken, let oldPlayer = player {
            oldPlayer.removeTimeObserver(token)
            oldPlayer.pause()
        }
        timeObserverToken = nil

        let p = AVPlayer(url: url)
        self.player = p
        virtualOffset = target
        currentTime = target
        attachObservers(to: p)
        if wasPlaying { p.play() }
    }

    private func startResumeTimer(for player: AVPlayer) {
        resumeTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            Task { await saveResume() }
        }
    }

    private func saveResume() async {
        guard let player else { return }
        let seconds = virtualOffset + player.currentTime().seconds
        guard seconds.isFinite, seconds > 0 else { return }
        await maybeMarkWatchedOrSaveResume(seconds: seconds)
    }

    /// CLAUDE.md "Auto-Markierung bei 90% Laufzeit" — real gap hit 2026-08-19 (User: "es wird
    /// nicht mit dem Server synchronisiert, welche Folgen ich schon geschaut habe"): this
    /// player never auto-marked items watched at all (online OR offline/downloaded), that
    /// logic only ever existed in `LocalPlayerView` (pure local libraries). Runs from BOTH the
    /// periodic 15s resume-timer AND `teardown()`, since relying on `teardown()`/`onDisappear`
    /// alone turned out not to be enough (see `hasMarkedWatchedThisSession`'s doc comment).
    /// Bugfix 2026-08-20 (User: "wird sie am Ende nicht als gesehen markiert"): `try?` allein
    /// ließ eine offline fehlgeschlagene Markierung für immer unsynced — jetzt in
    /// `DownloadManager.queuePendingWatchedSync` nachgehalten, siehe dessen Kommentar.
    private func maybeMarkWatchedOrSaveResume(seconds: Double) async {
        if duration > 0, seconds >= duration * 0.9 {
            guard !hasMarkedWatchedThisSession else { return }
            hasMarkedWatchedThisSession = true
            downloads.updateCachedWatched(itemId: item.id, watched: true)
            if (try? await client.setWatched(itemId: item.id, watched: true)) != nil {
                downloads.clearPendingWatchedSync(itemId: item.id)
            } else {
                downloads.queuePendingWatchedSync(itemId: item.id)
            }
            downloads.setLocalResume(itemId: item.id, seconds: 0)
        } else {
            try? await client.setResume(itemId: item.id, positionSec: seconds)
            // Läuft IMMER mit, nicht nur offline — reiner lokaler Speicher, kostet nichts
            // und dient als verlässlicher Fallback, falls der Server-Call fehlschlägt
            // (Netzwerk weg, siehe Kommentar oben) oder gar keine Verbindung besteht.
            downloads.setLocalResume(itemId: item.id, seconds: seconds)
        }
    }

    private func loadTrickplay() async {
        let cues = await client.fetchTrickplayCues(itemId: item.id)
        guard !cues.isEmpty else { return }
        trickplayCues = cues
        trickplaySprite = await client.fetchTrickplaySprite(itemId: item.id)
    }

    private func toggleFavorite() {
        let newValue = !isFavorite
        isFavorite = newValue
        Task { try? await client.setFavorite(itemId: item.id, favorite: newValue) }
    }
}

// Unconditional (nicht nur tvOS) deklariert, damit `PlayerControlsBar`s
// `tvFocusTarget`-Parameter auf allen Plattformen existiert und die
// Instanziierung unten ohne #if-Verzweigung in der Argumentliste auskommt —
// tatsächlich GENUTZT wird das FocusState-Ziel nur unter `#if os(tvOS)`.
private enum PlayerFocusTarget: Hashable {
    case playPause
    /// Die unsichtbare, fokussierbare Fläche über dem Videobild, solange die
    /// Steuerleiste ausgeblendet ist (siehe `PlayerView.body`, Color.clear-Overlay,
    /// nur unter tvOS vorhanden).
    case videoSurface
    /// Die beiden Knöpfe des „Nächste Folge"-Hinweis-Overlays (User-Wunsch
    /// 2026-09-18) — auf tvOS explizit gesetzt, damit sie per D-Pad erreichbar
    /// sind, ohne mit der Steuerleiste um den Fokus zu konkurrieren.
    case nextEpisodePlay
    case nextEpisodeCancel
}

private struct PlayerControlsBar: View {
    @Binding var isPlaying: Bool
    @Binding var currentTime: Double
    let duration: Double
    @Binding var isScrubbing: Bool
    @Binding var volume: Float
    var trickplayCues: [TrickplayCue] = []
    var trickplaySprite: CGImage? = nil
    let hasPrev: Bool
    let hasNext: Bool
    let onTogglePlay: () -> Void
    let onSkip: (Double) -> Void
    /// tvOS-only: eigene Geschwindigkeits-Eskalations-Buttons (siehe `PlayerView.boostedSkip`).
    /// `direction` ist -1 (rückwärts) oder +1 (vorwärts). nil auf anderen Plattformen.
    var onBoostSkip: ((Double) -> Void)? = nil
    let onScrubEnd: (Double) -> Void
    let onVolumeChange: (Float) -> Void
    let onPrev: () -> Void
    let onNext: () -> Void
    /// User-Anfrage 2026-08-19: Favoriten- und Playlist-Symbol auch im Steuerfeld.
    var isFavorite: Bool = false
    var onToggleFavorite: (() -> Void)? = nil
    var onAddToPlaylist: (() -> Void)? = nil
    /// nil on iOS (no `NSWindow` fullscreen concept there) — User-Anfrage 2026-08-19: den
    /// Fullscreen-Button zusätzlich zur Top-Bar auch ins Steuerfeld selbst bauen.
    var isFullScreen: Bool = false
    var onToggleFullScreen: (() -> Void)? = nil
    /// User-Anfrage 2026-08-19: Schließen-Kreuz zusätzlich im Steuerfeld.
    var onClose: (() -> Void)? = nil
    /// User-Anfrage 2026-08-27: Tonspur wählbar machen (Download/Direct-Play — bei einer
    /// Server-Transcode-Session bleibt das leer, siehe `PlayerView.setUp()`). Button erscheint
    /// nur, wenn die Quelle wirklich mehr als eine Audiospur hat.
    var audioOptions: [AVMediaSelectionOption] = []
    var selectedAudioOption: AVMediaSelectionOption? = nil
    var onSelectAudioOption: ((AVMediaSelectionOption) -> Void)? = nil
    /// Tonspur-Auswahl bei Server-Transcode (parallel zu `audioOptions`, das nur
    /// für lokale/Direct-Play-Quellen greift). Menü erscheint bei >1 Spur.
    var transcodeAudioTracks: [MediaStream] = []
    var selectedTranscodeAudioIndex: Int? = nil
    var onSelectTranscodeAudio: ((Int) -> Void)? = nil
    /// Untertitel-Einblendung (WebVTT-Overlay). Button erscheint nur, wenn Cues
    /// geladen sind (Vorwahl aus dem Detail-Dialog, siehe `PlayerView.loadSubtitleCues`).
    var hasSubtitles: Bool = false
    var subtitlesOn: Bool = false
    var onToggleSubtitles: (() -> Void)? = nil
    /// Auswahl-Menü (macOS/iOS): alle verfügbaren Untertitel-Spuren + „Aus".
    var subtitleStreams: [MediaStream] = []
    var selectedSubtitle: PreferredSubtitle? = nil
    var onSelectSubtitle: ((PreferredSubtitle?) -> Void)? = nil
    /// Eingebettete Untertitel der Datei selbst (Offline-Download, Direct Play).
    var avSubtitleOptions: [AVMediaSelectionOption] = []
    var selectedAVSubtitle: AVMediaSelectionOption? = nil
    var onSelectAVSubtitle: ((AVMediaSelectionOption?) -> Void)? = nil
    var subtitleScale: Double = 1.0
    var onSelectSubtitleScale: ((Double) -> Void)? = nil

    private static let subtitleScales: [(String, Double)] = [
        ("Klein", 0.75), ("Normal", 1.0), ("Groß", 1.5), ("Sehr groß", 2.0), ("Riesig", 3.0),
    ]

    /// Größen-Einträge – identisch in `Menu` (iOS/Mac) und `.confirmationDialog` (tvOS).
    @ViewBuilder private var subtitleSizeItems: some View {
        if let onSelectSubtitleScale {
            ForEach(Self.subtitleScales, id: \.1) { name, value in
                let on = abs(value - subtitleScale) < 0.01
                Button("Größe: \(name)\(on ? " ✓" : "")") { onSelectSubtitleScale(value) }
            }
        }
    }

    @State private var scrubValue: Double = 0
    @State private var volumeBeforeMute: Float = 1.0
    // User-Report 2026-09-08 (tvOS): "Sprachauswahl öffnet sich, aber ich kann sie
    // nicht verändern" — dasselbe bekannte `Menu`-Zuverlässigkeitsproblem wie in
    // `project_apple_tvos_port` (Memory) dokumentiert, hier bisher übersehen (der
    // Fix wurde seinerzeit nur für Toolbar-Menüs gemacht, nicht für dieses Icon
    // im Steuerfeld). `.confirmationDialog` ist das etablierte, zuverlässige
    // Ersatzmuster auf tvOS — zwei getrennte Flags, da Direct-Play- und
    // Transcode-Tonspur-Auswahl sich strukturell gegenseitig ausschließen
    // (siehe Kommentare an `audioOptions`/`transcodeAudioTracks` oben), aber
    // unabhängig als Zustand einfacher zu halten sind.
    #if os(tvOS)
    @State private var showingAudioOptionDialog = false
    @State private var showingTranscodeAudioDialog = false
    @State private var showingSubtitleDialog = false
    #endif
    // Geteiltes FocusState-Ziel, das `PlayerView` besitzt und hier nur durchreicht,
    // damit der Play/Pause-Button explizit zurückfokussiert werden kann (siehe
    // `PlayerView.resetAutoHide()`). Unconditional (nicht nur tvOS) deklariert,
    // damit die Instanziierungsstelle keine #if-Verzweigung in der Argumentliste
    // braucht — genutzt wird das FocusState-Ziel selbst nur unter `#if os(tvOS)`.
    var tvFocusTarget: FocusState<PlayerFocusTarget?>.Binding
    // User-Anfrage 2026-09-02: im iPhone-Hochkantformat war die Leiste (fixe
    // 40pt-Außenpolsterung + volle Lautstärke-Slider-Breite) zu breit fürs
    // schmale Fenster und lief über/quetschte Icons. `horizontalSizeClass`
    // ist auf iPhones in Hoch- UND Querformat `.compact`, auf iPad/Mac
    // `.regular` — kompakte Werte greifen also gezielt auf dem iPhone.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private var isCompact: Bool { horizontalSizeClass == .compact }

    // tvOS-Fix 2026-09-04 (User-Report auf echtem Apple TV, mit Foto belegt): die
    // Steuerelemente saßen so eng beieinander, dass sie sich sichtbar überlappten.
    // Ursache: alle Abstände hier unterscheiden bisher nur "iPhone (isCompact)" vs.
    // "iPad/Mac" — auf tvOS greift mangels Size-Class-Konzept immer der iPad/Mac-Wert,
    // obwohl tvOS' 10-Fuß-UI die Symbole selbst schon deutlich größer rendert
    // (SwiftUIs Standard-Textstile sind auf tvOS grundsätzlich größer skaliert). Gleiche
    // Lücke wie bei iPhone/iPad — hier extra großzügige tvOS-Werte statt die iPad-Werte
    // mitzubenutzen.
    private func spacing(compact: CGFloat, regular: CGFloat, tv: CGFloat) -> CGFloat {
        #if os(tvOS)
        return tv
        #else
        return isCompact ? compact : regular
        #endif
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Text(formatTime(isScrubbing ? scrubValue : currentTime))
                ScrubberWithPreview(
                    isScrubbing: $isScrubbing,
                    scrubValue: $scrubValue,
                    currentTime: currentTime,
                    duration: duration,
                    trickplayCues: trickplayCues,
                    trickplaySprite: trickplaySprite,
                    onScrubEnd: onScrubEnd
                )
                Text(formatTime(duration))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.white)

            HStack(spacing: spacing(compact: 8, regular: 16, tv: 36)) {
                HStack(spacing: spacing(compact: 6, regular: 12, tv: 6)) {
                    if let onClose {
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                        }
                    }
                    HStack(spacing: 4) {
                        Button {
                            if volume > 0 {
                                volumeBeforeMute = volume
                                volume = 0
                            } else {
                                volume = volumeBeforeMute > 0 ? volumeBeforeMute : 1
                            }
                            onVolumeChange(volume)
                        } label: {
                            Image(systemName: volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                .font(.caption)
                        }
                        .controlButtonStyle()
                        // Auf dem iPhone hat das Steuerfeld im Hochkantformat zu wenig Platz
                        // für den Slider (iOS hat ohnehin Hardware-Lautstärketasten) — nur
                        // der Mute-Button bleibt, Regler nur auf breiteren Screens (iPad/Mac).
                        // `Slider` existiert außerdem gar nicht auf tvOS — dort regelt die
                        // Fernbedienung/der Fernseher die Lautstärke ohnehin systemseitig.
                        #if !os(tvOS)
                        if !isCompact {
                            Slider(value: Binding(get: { volume }, set: { volume = $0; onVolumeChange($0) }), in: 0...1)
                                .frame(width: 60)
                        }
                        #endif
                    }
                }
                .foregroundStyle(.white)

                Spacer(minLength: spacing(compact: 6, regular: 12, tv: 30))

                HStack(spacing: spacing(compact: 10, regular: 18, tv: 22)) {
                    Button { onPrev() } label: {
                        Image(systemName: "backward.end.fill")
                    }.disabled(!hasPrev).opacity(hasPrev ? 1 : 0.35)

                    #if os(tvOS)
                    // User-Anfrage 2026-09-04: EIGENE Buttons für die Geschwindigkeits-
                    // Eskalation (2x/4x/8x/normal bei wiederholtem Klick) — NICHT die
                    // ±15s-Buttons umfunktionieren, die springen immer exakt 15s.
                    if let onBoostSkip {
                        Button { onBoostSkip(-1) } label: {
                            Image(systemName: "backward.fill")
                        }
                    }
                    #endif

                    Button { onSkip(-15) } label: {
                        Image(systemName: "gobackward.15")
                    }
                    Button(action: onTogglePlay) {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.title2)
                    }
                    #if os(tvOS)
                    .focused(tvFocusTarget, equals: .playPause)
                    #endif
                    Button { onSkip(15) } label: {
                        Image(systemName: "goforward.15")
                    }

                    #if os(tvOS)
                    if let onBoostSkip {
                        Button { onBoostSkip(1) } label: {
                            Image(systemName: "forward.fill")
                        }
                    }
                    #endif

                    Button { onNext() } label: {
                        Image(systemName: "forward.end.fill")
                    }.disabled(!hasNext).opacity(hasNext ? 1 : 0.35)
                }
                .font(.title3)

                Spacer(minLength: spacing(compact: 6, regular: 12, tv: 30))
                HStack(spacing: spacing(compact: 8, regular: 12, tv: 12)) {
                    if let onToggleFavorite {
                        Button(action: onToggleFavorite) {
                            Image(systemName: isFavorite ? "heart.fill" : "heart")
                                .foregroundStyle(isFavorite ? Color.red : Color.white)
                        }
                    }
                    if let onAddToPlaylist {
                        Button(action: onAddToPlaylist) {
                            Image(systemName: "text.badge.plus")
                        }
                    }
                    #if os(tvOS)
                    if audioOptions.count > 1, let onSelectAudioOption {
                        Button { showingAudioOptionDialog = true } label: {
                            Image(systemName: "waveform")
                        }
                        .confirmationDialog("Tonspur", isPresented: $showingAudioOptionDialog, titleVisibility: .visible) {
                            ForEach(audioOptions, id: \.self) { option in
                                Button(option == selectedAudioOption ? "✓ \(option.displayName)" : option.displayName) {
                                    onSelectAudioOption(option)
                                }
                            }
                        }
                    } else if transcodeAudioTracks.count > 1, let onSelectTranscodeAudio {
                        Button { showingTranscodeAudioDialog = true } label: {
                            Image(systemName: "waveform")
                        }
                        .confirmationDialog("Tonspur", isPresented: $showingTranscodeAudioDialog, titleVisibility: .visible) {
                            ForEach(transcodeAudioTracks, id: \.index) { track in
                                Button(track.index == selectedTranscodeAudioIndex ? "✓ \(Self.audioTrackLabel(track))" : Self.audioTrackLabel(track)) {
                                    onSelectTranscodeAudio(track.index)
                                }
                            }
                        }
                    }
                    #else
                    if audioOptions.count > 1, let onSelectAudioOption {
                        Menu {
                            ForEach(audioOptions, id: \.self) { option in
                                Button {
                                    onSelectAudioOption(option)
                                } label: {
                                    if option == selectedAudioOption {
                                        Label(option.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(option.displayName)
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "waveform")
                        }
                    } else if transcodeAudioTracks.count > 1, let onSelectTranscodeAudio {
                        Menu {
                            ForEach(transcodeAudioTracks, id: \.index) { track in
                                Button {
                                    onSelectTranscodeAudio(track.index)
                                } label: {
                                    if track.index == selectedTranscodeAudioIndex {
                                        Label(Self.audioTrackLabel(track), systemImage: "checkmark")
                                    } else {
                                        Text(Self.audioTrackLabel(track))
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "waveform")
                        }
                    }
                    #endif
                    #if os(tvOS)
                    // tvOS: `Menu` öffnet in der Leiste nichts – daher wie bei der Tonspur
                    // ein `.confirmationDialog` (erzeugte 📝/🎤-Spuren ODER eingebettete
                    // Text-Untertitel; reiner Ein/Aus-Knopf nur, wenn es keine Auswahl gibt).
                    if !subtitleStreams.isEmpty, let onSelectSubtitle {
                        Button { showingSubtitleDialog = true } label: {
                            Image(systemName: selectedSubtitle != nil ? "captions.bubble.fill" : "captions.bubble")
                                .foregroundStyle(selectedSubtitle != nil ? Color.yellow : Color.white)
                        }
                        .confirmationDialog("Untertitel", isPresented: $showingSubtitleDialog, titleVisibility: .visible) {
                            Button(selectedSubtitle == nil ? "✓ Aus" : "Aus") { onSelectSubtitle(nil) }
                            ForEach(subtitleStreams, id: \.index) { s in
                                if let ps = s.asPreferredSubtitle {
                                    Button(ps == selectedSubtitle ? "✓ \(s.detailLabel)" : s.detailLabel) { onSelectSubtitle(ps) }
                                }
                            }
                            subtitleSizeItems
                        }
                    } else if hasSubtitles, let onToggleSubtitles {
                        Button(action: onToggleSubtitles) {
                            Image(systemName: subtitlesOn ? "captions.bubble.fill" : "captions.bubble")
                                .foregroundStyle(subtitlesOn ? Color.yellow : Color.white)
                        }
                    } else if !avSubtitleOptions.isEmpty, let onSelectAVSubtitle {
                        Button { showingSubtitleDialog = true } label: {
                            Image(systemName: selectedAVSubtitle != nil ? "captions.bubble.fill" : "captions.bubble")
                                .foregroundStyle(selectedAVSubtitle != nil ? Color.yellow : Color.white)
                        }
                        .confirmationDialog("Untertitel", isPresented: $showingSubtitleDialog, titleVisibility: .visible) {
                            Button(selectedAVSubtitle == nil ? "✓ Aus" : "Aus") { onSelectAVSubtitle(nil) }
                            ForEach(avSubtitleOptions, id: \.self) { o in
                                Button(o == selectedAVSubtitle ? "✓ \(o.displayName)" : o.displayName) { onSelectAVSubtitle(o) }
                            }
                            subtitleSizeItems
                        }
                    }
                    #else
                    if !subtitleStreams.isEmpty, let onSelectSubtitle {
                        Menu {
                            Button { onSelectSubtitle(nil) } label: {
                                if selectedSubtitle == nil { Label("Aus", systemImage: "checkmark") } else { Text("Aus") }
                            }
                            ForEach(subtitleStreams, id: \.index) { s in
                                if let ps = s.asPreferredSubtitle {
                                    Button { onSelectSubtitle(ps) } label: {
                                        if ps == selectedSubtitle { Label(s.detailLabel, systemImage: "checkmark") } else { Text(s.detailLabel) }
                                    }
                                }
                            }
                            Divider()
                            subtitleSizeItems
                        } label: {
                            Image(systemName: selectedSubtitle != nil ? "captions.bubble.fill" : "captions.bubble")
                                .foregroundStyle(selectedSubtitle != nil ? Color.yellow : Color.white)
                        }
                    } else if hasSubtitles, let onToggleSubtitles {
                        Button(action: onToggleSubtitles) {
                            Image(systemName: subtitlesOn ? "captions.bubble.fill" : "captions.bubble")
                                .foregroundStyle(subtitlesOn ? Color.yellow : Color.white)
                        }
                    } else if !avSubtitleOptions.isEmpty, let onSelectAVSubtitle {
                        Menu {
                            Button { onSelectAVSubtitle(nil) } label: {
                                if selectedAVSubtitle == nil { Label("Aus", systemImage: "checkmark") } else { Text("Aus") }
                            }
                            ForEach(avSubtitleOptions, id: \.self) { o in
                                Button { onSelectAVSubtitle(o) } label: {
                                    if o == selectedAVSubtitle { Label(o.displayName, systemImage: "checkmark") } else { Text(o.displayName) }
                                }
                            }
                            Divider()
                            subtitleSizeItems
                        } label: {
                            Image(systemName: selectedAVSubtitle != nil ? "captions.bubble.fill" : "captions.bubble")
                                .foregroundStyle(selectedAVSubtitle != nil ? Color.yellow : Color.white)
                        }
                    }
                    #endif
                    // User-Anfrage 2026-09-14 ("sowas wie Airstream" — gemeint war
                    // AirPlay, im Browser-Player schon lange live): der native Player
                    // schaltet AVPlayerViewControllers eigene Steuerleiste bewusst
                    // komplett ab (siehe NativePlayerView.swift), das nimmt auch deren
                    // eingebauten AirPlay-Knopf mit weg. Derselbe `AirPlayButton`
                    // (AVRoutePickerView-Wrapper), den der Musik-Player schon nutzt
                    // (Music/AirPlayButton.swift), jetzt auch hier. tvOS ausgenommen
                    // wie dort — ein Apple TV ist selbst schon das AirPlay-Ziel, kann
                    // nicht an sich selbst senden.
                    #if os(macOS) || os(iOS)
                    AirPlayButton()
                        .frame(width: 20, height: 20)
                    #endif
                    if let onToggleFullScreen {
                        Button(action: onToggleFullScreen) {
                            Image(systemName: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        }
                    }
                }
                .frame(minWidth: 64, alignment: .trailing)
            }
            .foregroundStyle(.white)
            .controlButtonStyle()
        }
        .padding(.horizontal, isCompact ? 10 : 20)
        .padding(.vertical, 12)
        .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        .fixedSize(horizontal: false, vertical: true) // guard against any accidental vertical stretch from the parent
        // User-Anfrage 2026-08-19: "Steuerfenster des Players ein klein wenig größer machen".
        // User-Anfrage 2026-09-02: die feste 40pt-Außenpolsterung ließ auf dem iPhone im
        // Hochkantformat zu wenig Breite für die Leiste übrig ("zu groß, passt nicht") —
        // auf schmalen (compact) Screens deutlich reduziert.
        // tvOS-Fix 2026-09-04: die 560pt-Deckelung war für iPhone/iPad/Mac gedacht — mit den
        // größeren tvOS-Abständen oben (siehe `spacing(...)`) hätte sie den ganzen Effekt
        // sofort wieder zunichtegemacht (Inhalt zusammengequetscht statt nur breiter verteilt).
        // tvOS-Fix 2026-09-04 (User-Report: die neuen ⏪/⏩-Buttons überlappten rechts
        // die Favorit-/Playlist-Icons): 1050pt reichte für die ursprünglichen 5 Buttons,
        // die 2 zusätzlichen Speed-Buttons + ihre Abstände brauchen spürbar mehr Platz.
        .frame(maxWidth: spacing(compact: 560, regular: 560, tv: 1400))
        .padding(.horizontal, isCompact ? 8 : 40)
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// „DEU · Directors Cut · ac3 · 5.1" — gleiche Bestandteile wie das
    /// Audio-Dropdown im Browser (`player.js`).
    static func audioTrackLabel(_ s: MediaStream) -> String {
        var parts: [String] = []
        if let l = s.language, !l.isEmpty { parts.append(l.uppercased()) }
        if let t = s.title, !t.isEmpty { parts.append(t) }
        if let c = s.codec, !c.isEmpty { parts.append(c) }
        if let ch = s.channels, ch > 0 { parts.append(ch == 6 ? "5.1" : (ch == 8 ? "7.1" : "\(ch)ch")) }
        return parts.isEmpty ? "Spur \(s.index)" : parts.joined(separator: " · ")
    }
}

/// Scrub-Slider + Trickplay-Hover-Vorschau. Ein normaler SwiftUI-`Slider` allein verrät
/// keine Mauszeiger-Position — deshalb sitzt hier zusätzlich ein `.onContinuousHover`
/// (macOS) auf demselben `GeometryReader`, der die Slider-Breite kennt, um Fraktion→Zeit
/// umzurechnen. Auf iOS gibt es kein Hover; dort zeigt die Vorschau nur während des aktiven
/// Ziehens (`isScrubbing`) — mirrors, was die Plattform überhaupt hergibt.
private struct ScrubberWithPreview: View {
    @Binding var isScrubbing: Bool
    @Binding var scrubValue: Double
    let currentTime: Double
    let duration: Double
    let trickplayCues: [TrickplayCue]
    let trickplaySprite: CGImage?
    let onScrubEnd: (Double) -> Void

    #if os(macOS)
    @State private var hoverFraction: CGFloat?
    #endif

    private var previewTime: Double? {
        if isScrubbing { return scrubValue }
        #if os(macOS)
        if let hoverFraction { return Double(hoverFraction) * max(duration, 1) }
        #endif
        return nil
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                #if os(tvOS)
                // `Slider` existiert nicht auf tvOS. Frühere Anläufe machten die Zeitleiste
                // selbst fokussierbar (±10s per Pfeiltaste) — nach mehreren gescheiterten
                // Fixversuchen (kein sichtbarer Fokus, Fokus blieb nach hoch/runter hängen,
                // zu dicker nativer Rahmen) hat der User sich am 2026-09-04 explizit dagegen
                // entschieden: "Mir wäre lieber, wenn wir das über Pfeiltasten lösen" —
                // gemeint ist Navigation zu den bestehenden ±15s-Buttons + wiederholtes
                // Klicken dort für eine Geschwindigkeits-Eskalation (siehe `boostedSkip` in
                // `PlayerView`). Die Zeitleiste hier ist auf tvOS deshalb bewusst rein
                // visuell, nicht mehr interaktiv.
                ProgressView(value: isScrubbing ? scrubValue : currentTime, total: max(duration, 1))
                    .frame(width: geo.size.width)
                #else
                Slider(
                    value: Binding(
                        get: { isScrubbing ? scrubValue : currentTime },
                        set: { scrubValue = $0 }
                    ),
                    in: 0...max(duration, 1),
                    onEditingChanged: { editing in
                        if editing {
                            isScrubbing = true
                            scrubValue = currentTime
                        } else {
                            onScrubEnd(scrubValue)
                            isScrubbing = false
                        }
                    }
                )
                .frame(width: geo.size.width)
                #endif

                if let previewTime, !trickplayCues.isEmpty, let sprite = trickplaySprite,
                   let cue = TrickplayVTTParser.cue(for: previewTime, in: trickplayCues) {
                    let fraction = duration > 0 ? CGFloat(previewTime / duration) : 0
                    let previewWidth: CGFloat = 160
                    let centerX = fraction * geo.size.width
                    let clampedX = min(max(centerX - previewWidth / 2, 0), max(geo.size.width - previewWidth, 0))
                    TrickplaySpriteView(sprite: sprite, cue: cue, time: previewTime)
                        .offset(x: clampedX, y: -104)
                        .allowsHitTesting(false)
                }
            }
            #if os(macOS)
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    hoverFraction = min(max(location.x / geo.size.width, 0), 1)
                case .ended:
                    hoverFraction = nil
                }
            }
            #endif
        }
        .frame(height: 24)
    }
}

/// Ein einzelnes Sprite-Kachel-Crop aus dem Trickplay-Sheet, gerendert als kleine
/// Vorschau-Karte mit Zeitstempel — mirrors den Browser-Hover (CLAUDE.md "Trickplay
/// (Hover-Vorschau)": Sprite-Ausschnitt via Zeit-zu-Kachel-Zuordnung).
private struct TrickplaySpriteView: View {
    let sprite: CGImage
    let cue: TrickplayCue
    let time: Double

    var body: some View {
        VStack(spacing: 4) {
            Group {
                if let cropped = sprite.cropping(to: CGRect(x: cue.x, y: cue.y, width: cue.width, height: cue.height)) {
                    Image(decorative: cropped, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    Color.black
                }
            }
            .frame(width: 160, height: 90)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.5), lineWidth: 1))

            Text(previewFormatTime(time))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.black.opacity(0.75), in: Capsule())
        }
        .shadow(color: .black.opacity(0.5), radius: 6, y: 3)
    }

    private func previewFormatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}


// User-Wunsch 2026-10-21 (Apple TV): das graue Feld hinter dem fokussierten Steuerknopf
// war zu groß — der System-Fokus von `.plain` zeichnet auf tvOS eine große Platte. Eigener
// Stil mit knapper Polsterung; `focusEffectDisabled()` schaltet die Systemplatte ab. Auf
// iOS/macOS bleibt es bei `.plain`.
#if os(tvOS)
private struct TVControlButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TVControlButtonBody(configuration: configuration)
    }
}

private struct TVControlButtonBody: View {
    let configuration: ButtonStyle.Configuration
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            // Die Polsterung (je 10 pt links/rechts) wird in `spacing(...)` der Steuerleiste
            // abgezogen, damit die sichtbaren Abstände zwischen den Symbolen gleich bleiben.
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(isFocused ? 0.28 : 0)))
            .scaleEffect(isFocused ? 1.1 : 1)
            .animation(.easeOut(duration: 0.12), value: isFocused)
    }
}
#endif

private extension View {
    @ViewBuilder
    func controlButtonStyle() -> some View {
        #if os(tvOS)
        self.buttonStyle(TVControlButtonStyle()).focusEffectDisabled()
        #else
        self.buttonStyle(.plain)
        #endif
    }
}
