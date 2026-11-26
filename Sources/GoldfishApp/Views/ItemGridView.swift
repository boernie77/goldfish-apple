import SwiftUI
import GoldfishCore
#if os(macOS)
import AppKit
#endif

/// A navigable destination inside a library: either a subfolder tile grid, a flat
/// item grid, or (for TV shows) the season browser.
struct FolderDestination: Hashable {
    let library: Library
    let folder: String?
}

/// Erzwungene Ordner-Ansicht (Server-Browser ab 1.4.57/1.4.63): Ordner-Sammlungen und der
/// Klick auf die Kommissar-Zeile einer Folge öffnen den Ordner IMMER als Ordner-Ansicht —
/// nie Staffel-Ansicht, auch in Film-Bibliotheken mit Unterordner-Kacheln. Eigener Typ statt
/// `FolderDestination`, weil SwiftUI bei mehrfach registrierten Zielen desselben Typs nur das
/// der Wurzel nächste nutzt — das Bibliotheks-Root-Grid würde daraus sonst eine
/// `ShowSeasonsView` machen. Trägt `showsFolderTiles` im Wert, damit jeder Handler zustandslos
/// dasselbe baut.
struct ForcedFolderDestination: Hashable {
    let library: Library
    let folder: String
    let showsFolderTiles: Bool
}

/// Team ohne eigenen Ordner aus dem Ermittler-Katalog (Server ab 1.4.65) — nur Platzhalter
/// der fehlenden Folgen, siehe `CatalogTeamView`.
struct CatalogTeamDestination: Hashable {
    let library: Library
    let folder: String
    let team: String
}

struct ItemGridView: View {
    let library: Library
    var folder: String? = nil
    /// Root level and drilldown-enabled folders show subfolder tiles; everything else is flat.
    var showsFolderTiles: Bool = true
    /// Ordner-Sammlung bzw. Kommissar-Klick (siehe `ForcedFolderDestination`): Unterordner-
    /// Kacheln auch in Film-Bibliotheken, Unterordner bleiben in der erzwungenen Ansicht, und
    /// der Ermittler-Katalog (fehlende Folgen) wird eingeblendet.
    var forcedFolderView: Bool = false

    @EnvironmentObject var client: GoldfishClient
    @EnvironmentObject var shuffleScope: ShuffleScope
    #if os(tvOS)
    @EnvironmentObject var lastLibraryContext: LastLibraryContext
    #endif
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @State private var folders: [FolderTile] = []
    @State private var items: [Item] = []
    /// Bilder der aktuellen Ebene (Bilder-Bibliotheken, Server 1.6.12+).
    @State private var images: [LibraryImage] = []
    @State private var imageViewer: ImageViewerStart?
    @State private var search = ""
    @State private var errorMessage: String?
    @State private var isLoading = true
    // FTS5-Umstellung des Servers (Herbst 2026): eine normale Suche matcht jetzt nur noch
    // ganze Wörter (z.B. "haus" findet "Bauhaus" nicht mehr wie beim alten LIKE-Verhalten).
    // Der Server liefert bei jeder `/api/items`-Suchanfrage zusätzlich den Header
    // `X-Fuzzy-Extra-Count` — die Anzahl weiterer, nur mit `searchMode=fuzzy` (Präfix-
    // Matching) auffindbarer Treffer. Zeigt bei einem Treffer > 0 einen "N weitere Treffer"-
    // Button unter dem Grid, der bei Antippen genau diese zusätzlichen Treffer nachlädt.
    @State private var fuzzyExtraCount = 0
    @State private var isLoadingFuzzyExtra = false
    // "Aufgegliederte Trefferanzeige" (Server v1.4.22): `/api/items?search=` matches only
    // titles now (actor matches removed there) — the companion `/api/search/people`
    // (scoped exactly like the items search: same libraryId/folder) supplies the actor
    // row shown above the grid, mirroring the browser's `appendSearchResultCards`.
    @State private var searchPeople: [SearchPerson] = []
    /// Genre-Sektion der Suche (Server ab 1.5.12): Treffer, deren TMDB-Genre mit dem
    /// Suchbegriff beginnt, unter eigener Überschrift NACH den Titeltreffern.
    @State private var genreItems: [Item] = []
    /// Ermittler-Katalog (Server ab 1.4.65), nur in der erzwungenen Ordner-Ansicht geladen.
    @State private var catalog: CatalogResponse?
    #if os(tvOS)
    /// tvOS: „Alle Folgen: <Kommissar>" aus dem Kontextmenü einer Kachel — dort gibt es kein
    /// zweites Tap-Ziel auf der Kachel, deshalb programmatischer Push.
    @State private var tvGroupTarget: ForcedFolderDestination?
    #endif

    @State private var sort: ItemSort
    @State private var ascending: Bool
    @State private var watchedFilter: WatchedFilter = .all
    @State private var favoritesOnly = false
    @State private var selectedBuckets: Set<ResolutionBucket> = []
    // User-Anfrage 2026-08-25: "neben der Anzahl an Dateien auch immer die Gesamtgröße in
    // GB, deaktivierbar im Menü" + Nachfrage "wenn man in weitere Unterordner geht, auch
    // dort" — `items` ist bereits die aktuelle Ordner-Ebene (Breadcrumb-Navigation lädt bei
    // jedem Wechsel neu), die Summe folgt dem also automatisch auf jeder Tiefe, ohne
    // Extra-Logik. Gemeinsamer Schalter mit `LocalLibraryItemsView`
    // (`DisplaySettings.showTotalSizeKey`).
    @AppStorage(DisplaySettings.showTotalSizeKey) private var showTotalSize = true
    // User-Report 2026-09-08: "im Apple TV werden oben weniger Filme angezeigt als auf
    // dem Server" — Ursache war KEIN Datenverlust, sondern zwei unterschiedliche
    // Zählweisen für denselben Header: der Browser zeigt dort die rohe, ungruppierte
    // Server-Zahl (`GET /api/libraries/{id}/stats`, `views.js loadCount`), während dieser
    // Header seit jeher die Anzahl der bereits per `groupVariants` zusammengefassten
    // Kacheln zeigt (×N-Varianten-Filme → 1 Kachel). Nachfrage beim User (2026-09-08):
    // die Kachel-/Filmanzahl ist die für ihn relevante Zahl, NICHT die rohe Dateizahl —
    // bewusst so belassen (kein Fix nötig). Die rohe Dateizahl inkl. Varianten gehört in
    // die Statistik-Übersicht (aktuell nur im Browser vorhanden, kein Apple-Client-Pendant).
    @State private var randomItem: Item?
    @State private var isLoadingRandom = false
    @State private var randomError: String?
    /// User-Anfrage 2026-08-19: "in jeder Bibliothek auf der rechten Seite eine
    /// Buchstabenleiste zum navigieren" — filtert wie im Browser (CLAUDE.md
    /// "Alphabet-Sidebar rechts"), kein Scroll-Sprung.
    @State private var alphaFilter: String?
    // tvOS-Fix 2026-09-03 (User-Report: "die Filterbuttons zeigen nichts an. Funktionieren
    // nicht"): ein `Menu` als Toolbar-Popover scheint auf tvOS nicht zuverlässig ein
    // sichtbares Overlay zu öffnen (vermutlich ein Anker-/Positionierungsproblem des
    // `ToolbarItemGroup`-Bridging auf tvOS — mit Icon-only-Buttons ohne intrinsische Text-
    // breite besonders ausgeprägt). Fix: auf tvOS eigene, garantiert sichtbare Sheets
    // (Vollbild-Liste) statt eines angehefteten Menüs — dasselbe robuste Pattern wie jeder
    // andere Auswahl-Dialog in der App.
    #if os(tvOS)
    @State private var showTVSortSheet = false
    @State private var showTVFilterSheet = false
    @FocusState private var focusedCardID: AnyHashable?
    #endif

    /// Custom init only to set the sort defaults from `library.kind` — everything else keeps
    /// the compiler-synthesized memberwise behavior's parameter shape/defaults.
    /// User-Anfrage 2026-08-19: YouTube-Style Privat-Libraries sollen innerhalb der Kanäle
    /// immer "Veröffentlicht aufsteigend" (älteste zuerst) als Standard zeigen, nicht Titel —
    /// mirrors the Browser's `restoreSortForContext()` (CLAUDE.md "UI": "Default-Sort in
    /// privaten Libs ist 'Veröffentlicht' aufsteigend").
    init(library: Library, folder: String? = nil, showsFolderTiles: Bool = true, forcedFolderView: Bool = false) {
        self.library = library
        self.folder = folder
        self.showsFolderTiles = showsFolderTiles
        self.forcedFolderView = forcedFolderView
        // User-Anfrage 2026-08-19: "eine Bibliothek soll sich die letzte Sortierung merken" —
        // vorher immer der harte kind-abhängige Default, jede Navigation zurück in eine
        // Bibliothek/einen Ordner setzte die Sortierung zurück. Gleiche Konvention wie der
        // Browser (CLAUDE.md: `sort:lib:<libID>:<folder>` in localStorage).
        let key = Self.sortStorageKey(libraryId: library.id, folder: folder)
        if let savedRaw = UserDefaults.standard.string(forKey: key), let saved = ItemSort(rawValue: savedRaw) {
            _sort = State(initialValue: saved)
            _ascending = State(initialValue: UserDefaults.standard.object(forKey: key + ".asc") as? Bool ?? saved.defaultAscending)
        } else if forcedFolderView, !showsFolderTiles {
            // Kommissar-Ansicht (Browser ab 1.4.64): standardmäßig nach Erstausstrahlung,
            // älteste zuerst — dann sortieren sich auch die „Fehlt"-Platzhalter ein.
            _sort = State(initialValue: .released)
            _ascending = State(initialValue: true)
        } else {
            _sort = State(initialValue: library.isPrivate ? .released : .title)
            _ascending = State(initialValue: true)
        }
    }

    private static func sortStorageKey(libraryId: Int64, folder: String?) -> String {
        "goldfish.sort.\(libraryId).\(folder ?? "_")"
    }
    private var sortStorageKey: String { Self.sortStorageKey(libraryId: library.id, folder: folder) }

    private var isFilterActive: Bool {
        !search.isEmpty || watchedFilter != .all || favoritesOnly || !selectedBuckets.isEmpty
    }

    private var totalSizeLabel: String {
        let bytes = items.reduce(Int64(0)) { $0 + ($1.sizeBytes ?? 0) }
        return String(format: "%.1f GB", Double(bytes) / 1_000_000_000)
    }

    private var displayedFolders: [FolderTile] {
        folders.filter { AlphabetSidebar.matches($0.metadata?.title ?? $0.displayName, alphaFilter) }
    }
    private var displayedItems: [Item] {
        items.filter { AlphabetSidebar.matches($0.displayTitle, alphaFilter) }
    }
    private var displayedImages: [LibraryImage] {
        images.filter { AlphabetSidebar.matches($0.title, alphaFilter) }
    }

    /// „🖼 N Ordner mit Bildern · M Bilder" der sichtbaren Ebene (Browser
    /// `showImageLevelSummary`) — nil außerhalb von Bilder-Bibliotheken oder wenn leer.
    private var imageSummaryLabel: String? {
        guard library.isImagesLibrary else { return nil }
        let folderCount = folders.filter { ($0.imageCount ?? 0) > 0 }.count
        var parts: [String] = []
        if folderCount > 0 { parts.append("\(folderCount) Ordner mit Bildern") }
        if !images.isEmpty { parts.append("\(images.count) \(images.count == 1 ? "Bild" : "Bilder")") }
        return parts.isEmpty ? nil : "🖼 " + parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var imageSection: some View {
        if !displayedImages.isEmpty {
            HStack(spacing: 16) {
                Text("🖼 Bilder · \(displayedImages.count)")
                    .font(.headline)
                Button {
                    imageViewer = ImageViewerStart(index: 0, slideshow: true)
                } label: {
                    Label("Diashow", systemImage: "play.fill")
                }
                #if os(tvOS)
                .buttonStyle(.bordered)
                #endif
            }
            #if os(tvOS)
            .focusSection()
            #endif
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(Array(displayedImages.enumerated()), id: \.element.id) { i, image in
                    Button {
                        imageViewer = ImageViewerStart(index: i, slideshow: false)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            PosterImage(url: client.imageThumbURL(imageId: image.id), aspect: 16.0 / 9.0,
                                        placeholderSystemImage: "photo")
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            Text(image.title)
                                .font(.caption)
                                .lineLimit(1)
                                .foregroundStyle(.primary)
                        }
                        .frame(width: cardWidth)
                    }
                    .buttonStyle(.plain)
                }
            }
            #if os(tvOS)
            .focusSection()
            #endif
        }
    }

    // MARK: Ermittler-Katalog

    /// Kommissar-Ebene (`<Serie>/<Kommissar>`) innerhalb der erzwungenen Ordner-Ansicht.
    private var isCatalogTeamLevel: Bool { forcedFolderView && (folder?.contains("/") ?? false) }

    private var catalogCountLabel: String? {
        guard isCatalogTeamLevel, let catalog, catalog.available,
              let total = catalog.total, total > 0 else { return nil }
        return "\(catalog.owned ?? 0)/\(total) Folgen vorhanden"
    }

    /// Fehlende Folgen — nur ohne aktive Suche/Filter, sonst wären die Platzhalter irreführend.
    private var catalogMissing: [CatalogEntry] {
        guard isCatalogTeamLevel, let catalog, catalog.available,
              !isFilterActive, alphaFilter == nil else { return [] }
        return (catalog.missing ?? []).sorted { $0.date < $1.date }
    }

    /// Serien-Wurzel einer Ordner-Sammlung: Teams ohne eigenen Unterordner.
    private var catalogLooseGroups: [CatalogGroup] {
        guard forcedFolderView, !isCatalogTeamLevel, let catalog, catalog.available,
              !isFilterActive else { return [] }
        return (catalog.groups ?? []).filter { ($0.folder ?? "").isEmpty }
    }

    /// Items plus „Fehlt"-Platzhalter. Bei Sortierung Erstausstrahlung aufsteigend
    /// chronologisch einsortiert (vor die erste vorhandene Folge mit späterem Datum), sonst
    /// hinten angehängt — wie `applyCatalogGaps` im Browser.
    private var displayedEntries: [GridEntry] {
        var entries = displayedItems.map(GridEntry.item)
        let missing = catalogMissing
        guard !missing.isEmpty else { return entries }
        let chrono = sort == .released && ascending
        for entry in missing {
            let index = chrono ? entries.firstIndex { candidate in
                guard case .item(let item) = candidate,
                      let date = item.metadata?.releaseDate.map({ String($0.prefix(10)) }),
                      !date.isEmpty else { return false }
                return date > entry.date
            } : nil
            if let index {
                entries.insert(.missing(entry), at: index)
            } else {
                entries.append(.missing(entry))
            }
        }
        return entries
    }

    /// Kommissar-Link einer Kachel — nur wenn er woanders hinführt als die offene Ansicht.
    private func groupFolder(for item: Item) -> String? {
        guard let groupFolder = item.episodeGroupFolder, groupFolder != folder else { return nil }
        return groupFolder
    }

    // Fixed (min == max) column width instead of a fully adaptive grid: adaptive grids
    // on macOS can miscompute their initial width right after a NavigationStack push,
    // which visually collapses the grid into one smeared column. A fixed cell size sidesteps that.
    // tvOS-Fix 2026-09-03: größere Kacheln (10-Fuß-UI) + größerer Abstand, damit die
    // fokussierte Kachel beim Hochskalieren (siehe ItemCard/FolderCard `posterSection`,
    // scaleEffect 1.08) nicht die Nachbarkachel berührt.
    #if os(tvOS)
    private let cardWidth: CGFloat = 240
    private var columns: [GridItem] { [GridItem(.adaptive(minimum: cardWidth, maximum: cardWidth), spacing: 48, alignment: .top)] }
    #elseif os(iOS)
    // User-Wunsch 2026-09-11: "dass ich in den Bibliotheken immer 2 Kacheln
    // nebeneinander habe. Nicht einzeln." — ein rein breitenbasiertes
    // `.adaptive`-Grid liefert auf schmalen iPhones (v. a. bei Poster-Kacheln
    // mit größeren Titeln/Untertiteln, die Zeilenumbrüche erzwingen) teils nur
    // eine Spalte. Feste 2-Spalten-Aufteilung (`.flexible()` ×2) garantiert
    // immer genau 2 Kacheln pro Zeile, unabhängig von Gerätebreite — auf dem
    // iPad bleibt weiterhin genug Platz, aber der User hat hier explizit "2",
    // nicht "so viele wie passen", gewünscht.
    private let cardWidth: CGFloat = 150
    private var columns: [GridItem] { [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)] }
    #else
    private let cardWidth: CGFloat = 150
    private var columns: [GridItem] { [GridItem(.adaptive(minimum: cardWidth, maximum: cardWidth), spacing: 12, alignment: .top)] }
    #endif

    #if os(tvOS)
    // User-Report 2026-09-08: die Such-/Zufall-/Sortier-/Filter-Buttons saßen bisher im
    // nativen `.toolbar` (siehe unten in `body`) — das bleibt beim Scrollen auf tvOS
    // grundsätzlich fix stehen, während der Titel daneben (Teil des ScrollView-Inhalts)
    // normal mitscrollte. Der Mismatch ließ die Buttons zunehmend auf den hochscrollenden
    // Kacheln "liegen". Jetzt eigene Zeile NEBEN dem Titel, damit alles gemeinsam
    // wegscrollt. Icon-only wie zuvor im Toolbar (Text wurde dort von
    // `ToolbarItemGroup`s Kompression abgeschnitten, siehe historischer Kommentar bei
    // `playRandom()`-Button weiter unten in `body`).
    @ViewBuilder
    private var tvActionRow: some View {
        HStack(spacing: 20) {
            // 🔴→✅ tvOS-Bug (User-Report 2026-09-08, Versuch aufgegeben 2026-09-09):
            // Hoch zur Tab-Leiste navigieren und das schon aktive "Bibliotheken" nochmal
            // drücken sollte zur Bibliotheksübersicht zurückspringen — tvOS' TabView feuert
            // den Reselect-Event aber nachweislich nie (bestätigte Plattformgrenze). Ein
            // eigener Ersatz-Button hier (📚 "Übersicht") hat den Fokus/die Navigation auf
            // tvOS nicht zuverlässig genug getroffen ("funktioniert nicht") — User-Entscheid:
            // wieder entfernt, die normale Zurück-Taste des Remotes reicht aus.
            // User-Wunsch 2026-09-08: eigener Such-Button hier entfernt — der neue,
            // library-gescopte "Suche"-Tab (siehe `SearchTabView`) ist von überall aus
            // erreichbar und macht ihn überflüssig.
            Button {
                Task { await playRandom() }
            } label: {
                if isLoadingRandom {
                    ProgressView()
                } else {
                    Image(systemName: "shuffle")
                }
            }
            .disabled(isLoadingRandom)
            Button {
                showTVSortSheet = true
            } label: {
                Image(systemName: "arrow.up.arrow.down")
            }
            Button {
                showTVFilterSheet = true
            } label: {
                Image(systemName: hasActiveFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            }
        }
        .buttonStyle(.bordered)
    }
    #endif

    /// Ausgelagert aus `body` — der große kombinierte ViewBuilder-Ausdruck brachte den
    /// Type-Checker sonst zum Timeout ("unable to type-check ... in reasonable time"),
    /// nachdem `displayedFolders`/`displayedItems` dazukamen.
    @ViewBuilder
    private var itemGrid: some View {
        #if os(tvOS)
        LazyVGrid(columns: columns, spacing: 48) {
            ForEach(displayedFolders) { tile in
                // Der NavigationLink steckt jetzt INNERHALB von FolderCard/ItemCard
                // (nur ums Poster) — siehe Kommentar dort. Kein äußerer Link mehr nötig.
                FolderCard(tile: tile, library: library, forcedFolderView: forcedFolderView)
                    .frame(width: cardWidth)
                    .focused($focusedCardID, equals: AnyHashable(tile.id))
            }
            ForEach(displayedEntries) { entry in
                switch entry {
                case .item(let item):
                    ItemCard(item: item, width: cardWidth, queue: items, libraryKind: library.kind,
                             onOpenEpisodeGroup: groupFolder(for: item).map { groupFolder in
                                 { tvGroupTarget = ForcedFolderDestination(library: library, folder: groupFolder, showsFolderTiles: false) }
                             })
                        .frame(width: cardWidth)
                        .focused($focusedCardID, equals: AnyHashable(item.id))
                case .missing(let missing):
                    CatalogMissingCard(entry: missing, width: cardWidth)
                        .frame(width: cardWidth)
                }
            }
        }
        // User-Anfrage 2026-09-05: "von der Buchstabenleiste von jedem Buchstaben nach
        // links in das Grid springen können" — AlphabetSidebar sitzt als .overlay(trailing)
        // ÜBER dieser ScrollView, nicht als HStack-Nachbar; ohne explizite focusSection()
        // behandelte die tvOS-Fokus-Engine Grid und Sidebar teils als eine einzige Region
        // und verweigerte die Links-Navigation von einem Buchstaben zurück ins Grid
        // (bekannter tvOS-Effekt bei überlagerten statt nebeneinander liegenden
        // Fokus-Containern). .focusSection() markiert das Grid explizit als eigene
        // Fokus-Region — Standard-Apple-Empfehlung für genau diesen Fall.
        .focusSection()
        #else
        LazyVGrid(columns: columns, spacing: 16) {
            ForEach(displayedFolders) { tile in
                folderTileLink(tile)
            }
            ForEach(displayedEntries) { entry in
                switch entry {
                case .item(let item):
                    if groupFolder(for: item) != nil {
                        // Kommissar-Zeile als zweites Tap-Ziel: die Karte baut ihren Link
                        // selbst (nur ums Poster), ein äußerer Link würde den inneren schlucken.
                        ItemCard(item: item, queue: items, libraryKind: library.kind, episodeGroupLibrary: library)
                            .frame(width: cardWidth)
                    } else {
                        NavigationLink(value: ItemNavTarget(item: item, queue: items)) {
                            ItemCard(item: item, libraryKind: library.kind)
                                .frame(width: cardWidth)
                        }
                        .cardButtonStyleCompat()
                        .focusableCompat(false)
                    }
                case .missing(let missing):
                    CatalogMissingCard(entry: missing, width: cardWidth)
                        .frame(width: cardWidth)
                }
            }
        }
        #endif
    }

    #if !os(tvOS)
    @ViewBuilder
    private func folderTileLink(_ tile: FolderTile) -> some View {
        if forcedFolderView {
            NavigationLink(value: ForcedFolderDestination(library: library, folder: tile.name, showsFolderTiles: tile.drilldown)) {
                FolderCard(tile: tile)
                    .frame(width: cardWidth)
            }
            .cardButtonStyleCompat()
            .focusableCompat(false)
        } else {
            NavigationLink(value: FolderDestination(library: library, folder: tile.name)) {
                FolderCard(tile: tile)
                    .frame(width: cardWidth)
            }
            .cardButtonStyleCompat()
            .focusableCompat(false)
        }
    }
    #endif

    /// Abschnitt „Ermittler ohne eigenen Ordner" unter den Ordner-Kacheln der Serien-Wurzel
    /// einer Ordner-Sammlung.
    @ViewBuilder
    private var catalogLooseGroupsSection: some View {
        let groups = catalogLooseGroups
        if !groups.isEmpty, let folder {
            VStack(alignment: .leading, spacing: 12) {
                Text("🕵 Ermittler ohne eigenen Ordner (\(groups.count))")
                    .font(.title3.bold())
                    .padding(.horizontal)
                LazyVGrid(columns: columns, spacing: gridSpacing) {
                    ForEach(groups) { group in
                        CatalogTeamCard(group: group, library: library, folder: folder, width: cardWidth)
                            .frame(width: cardWidth)
                    }
                }
                .padding(.horizontal)
                .padding(.trailing, 60)
                #if os(tvOS)
                .focusSection()
                #endif
            }
        }
    }

    #if os(tvOS)
    private let gridSpacing: CGFloat = 48
    #else
    private let gridSpacing: CGFloat = 16
    #endif

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
            } else if let errorMessage {
                ContentUnavailableMessage(text: errorMessage)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        // `.navigationTitle` alone doesn't render as visible on-screen text on
                        // macOS (it only sets the window titlebar) — show an explicit heading too.
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(folder?.components(separatedBy: "/").last ?? library.name)
                                .font(.title2.bold())
                            Text(showTotalSize && !items.isEmpty ? "(\(folders.count + items.count) · \(totalSizeLabel))" : "(\(folders.count + items.count))")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            if let catalogCountLabel {
                                Text("· \(catalogCountLabel)")
                                    .font(.title3)
                                    .foregroundStyle(.secondary)
                            }
                            if let imageSummaryLabel {
                                Text("· \(imageSummaryLabel)")
                                    .font(.title3)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            #if os(tvOS)
                            Spacer()
                            tvActionRow
                            #endif
                        }
                        .padding(.horizontal)
                        #if os(tvOS)
                        // User-Report 2026-09-08: die neue Buttonreihe kollidierte mit der
                        // rechts überlagerten AlphabetSidebar — gleicher Trailing-Wert wie
                        // `itemGrid` (unten), der dafür schon existiert.
                        .padding(.trailing, 60)
                        .focusSection()
                        #endif

                        // User-Anfrage 2026-08-19: "bei Such- oder Filterergebnissen will ich
                        // immer die Anzahl der Treffer sehen" — vorher nur bei Textsuche
                        // sichtbar, jetzt auch bei jedem aktiven Filter (Gesehen/Favorit/
                        // Auflösung) ohne Suchtext, analog zum Browser (`filterActive` in
                        // grid.js).
                        if isFilterActive {
                            Text("\(items.count) Treffer")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal)
                        }

                        SearchPersonRowView(people: searchPeople)
                            .padding(.horizontal)

                        itemGrid
                            .padding(.horizontal)
                            .padding(.trailing, 60)
                            // tvOS-Fix 2026-09-03: siehe LibrariesView-Kommentar — extra
                            // Abstand, damit der Fokusrahmen der ersten Kachelreihe nicht
                            // oben von der ScrollView abgeschnitten wird.
                            #if os(tvOS)
                            .padding(.top, 24)
                            #endif

                        // Bilder-Bibliotheken: Bilder dieser Ebene + Diashow-Knopf.
                        imageSection
                            .padding(.horizontal)
                            .padding(.trailing, 60)

                        if !search.isEmpty {
                            SearchGenreSectionView(items: genreItems, libraryKind: library.kind)
                                .padding(.horizontal)
                        }

                        catalogLooseGroupsSection

                        // FTS5-Umstellung des Servers: eine normale Suche matcht nur noch
                        // ganze Wörter. Dieser Button erscheint nur, wenn der Server per
                        // `X-Fuzzy-Extra-Count`-Header gemeldet hat, dass ein erweiterter
                        // Präfix-Suchlauf (`searchMode=fuzzy`) noch zusätzliche Treffer
                        // findet — bewusst ein normaler Button (kein `Menu`, das öffnet auf
                        // tvOS zuverlässig nichts, siehe CLAUDE.md).
                        if !search.isEmpty, fuzzyExtraCount > 0 {
                            Button {
                                Task { await loadFuzzyExtra() }
                            } label: {
                                if isLoadingFuzzyExtra {
                                    ProgressView()
                                } else {
                                    Text("🔍 \(fuzzyExtraCount) weitere Treffer")
                                }
                            }
                            .disabled(isLoadingFuzzyExtra)
                            .padding(.horizontal)
                            #if os(tvOS)
                            .buttonStyle(.bordered)
                            .focusSection()
                            #endif
                        }
                    }
                    .padding(.vertical)
                }
                .overlay(alignment: .trailing) {
                    if !folders.isEmpty || !items.isEmpty {
                        AlphabetSidebar(selected: $alphaFilter)
                            .padding(.trailing, 4)
                            // tvOS-Fix 2026-09-03 (User: "Buchstabenleiste etwas nach unten"):
                            // vertikal zentriert saß die Leiste zu nah an der Toolbar-Zeile.
                            // tvOS-Fix 2026-09-05 (User: "von der Buchstabenleiste von jedem
                            // Buchstaben nach links ins Grid springen können"): eigene
                            // focusSection() (siehe itemGrid-Kommentar) macht die Sidebar zur
                            // eigenen Fokus-Region — ohne das blieb ⬅ von einem Buchstaben aus
                            // öfter wirkungslos, statt Fokus ins Grid zu übergeben.
                            #if os(tvOS)
                            .offset(y: 40)
                            .focusSection()
                            #endif
                    }
                }
            }
        }
        .onChange(of: folder) { _ in alphaFilter = nil }
        #if os(tvOS)
        // User-Report 2026-09-08: das native (blasse, zentrierte, fixe) `.navigationTitle`
        // in der System-Leiste duplizierte den bereits links im ScrollView-Inhalt
        // stehenden Bibliotheksnamen und wollte separat entfernt werden — leerer String
        // statt kompletter Auslassung, damit tvOS die Zeile trotzdem korrekt reserviert
        // (siehe Kommentar bei HomeView.swift .navigationTitle("") für dasselbe Muster).
        .navigationTitle("")
        #else
        .navigationTitle(folder?.components(separatedBy: "/").last ?? library.name)
        #endif
        .navigationDestination(for: Item.self) { item in
            ItemDetailView(item: item)
        }
        .navigationDestination(for: ItemNavTarget.self) { target in
            ItemDetailView(item: target.item, queue: target.queue)
        }
        .navigationDestination(for: FolderDestination.self) { dest in
            destinationView(for: dest)
        }
        .navigationDestination(for: ForcedFolderDestination.self) { dest in
            ItemGridView(library: dest.library, folder: dest.folder, showsFolderTiles: dest.showsFolderTiles, forcedFolderView: true)
        }
        .navigationDestination(for: CatalogTeamDestination.self) { dest in
            CatalogTeamView(library: dest.library, folder: dest.folder, team: dest.team)
        }
        #if os(tvOS)
        .navigationDestination(isPresented: Binding(get: { tvGroupTarget != nil }, set: { if !$0 { tvGroupTarget = nil } })) {
            if let target = tvGroupTarget {
                ItemGridView(library: target.library, folder: target.folder, showsFolderTiles: false, forcedFolderView: true)
            }
        }
        #endif
        // Bug (User-Report 2026-09-20): Schauspieler-Kacheln in der Bibliotheks-
        // suche (SearchPersonRowView oben) ließen sich antippen, ohne dass etwas
        // passierte — `PersonRef` war hier nie als Navigationsziel registriert
        // (ItemDetailView/SearchTabView haben es, ItemGridView selbst nicht).
        // SwiftUI ignoriert einen `NavigationLink(value:)` lautlos, wenn kein
        // `.navigationDestination` für seinen Werttyp im aktiven Stack hängt.
        .navigationDestination(for: PersonRef.self) { ref in
            PersonItemsView(personTmdbId: ref.tmdbId, personName: ref.name)
        }
        #if os(iOS)
        .searchable(text: $search, prompt: "Suchen")
        #endif
        .toolbar {
            #if os(macOS)
            // Not `.searchable` here: its macOS search field is an NSTokenTextView-backed
            // control that seems to be exactly what triggers AppKit's password-autofill
            // heuristic scan (`_showPasswordAutoFillIfNecessaryForView`) — that scan walks
            // the whole window's key-view loop and hung the app for 50+ seconds on a large
            // grid (real bug hit 2026-08-18, `.focusable(false)` on the grid's own controls
            // alone didn't fix it). A plain TextField sidesteps whatever specifically about
            // the search-field implementation triggers that scan.
            ToolbarItem(placement: .principal) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Suchen", text: $search)
                        .textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button {
                            search = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .focusableCompat(false)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                .frame(width: 220)
            }
            #endif
            // User-Report 2026-09-08: "Bibliotheksname und Buttons bleiben fix und liegen
            // dann auf den Kacheln" — ein natives tvOS-`.toolbar` bleibt beim Scrollen
            // grundsätzlich oben stehen (System-Verhalten, nicht abschaltbar), während der
            // Titel darunter (im ScrollView-Inhalt) normal mitscrollt — dieser Mismatch
            // erzeugte genau das gemeldete Überlappen. Fix: auf tvOS wandern Suche/Zufall/
            // Sortieren/Filter komplett aus dem Toolbar RAUS in eine eigene Zeile NEBEN dem
            // Titel (siehe `tvActionRow` weiter unten im `body`) — dort scrollen sie wie der
            // Titel ganz normal mit dem restlichen Inhalt weg. Auf iOS/macOS unverändert im
            // Toolbar (dort passt das native Pinning zum Rest der Plattform-Konventionen).
            #if !os(tvOS)
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await playRandom() }
                } label: {
                    if isLoadingRandom {
                        ProgressView()
                    } else {
                        Label("Zufällig", systemImage: "shuffle")
                    }
                }
                .disabled(isLoadingRandom)

                Menu {
                    // Real bug hit 2026-08-19: a `Picker` nested inside a `Menu` renders as
                    // a native AppKit SUBMENU (its own panel, its own disclosure chevron) —
                    // that chevron consistently pointed right even when the submenu itself
                    // opened to the left near the window's trailing edge, an AppKit rendering
                    // quirk outside SwiftUI's control. Flattening into plain `Button`s in the
                    // SAME top-level menu (no submenu at all) sidesteps the whole issue.
                    ForEach(ItemSort.allCases) { option in
                        Button {
                            sort = option
                        } label: {
                            Label(option.label, systemImage: sort == option ? "checkmark" : "")
                        }
                    }
                    Divider()
                    Button {
                        ascending.toggle()
                    } label: {
                        Label(ascending ? "Aufsteigend" : "Absteigend", systemImage: ascending ? "arrow.up" : "arrow.down")
                    }
                } label: {
                    Label("Sortieren", systemImage: "arrow.up.arrow.down")
                }

                Menu {
                    ForEach(WatchedFilter.allCases) { option in
                        Button {
                            watchedFilter = option
                        } label: {
                            Label(option.label, systemImage: watchedFilter == option ? "checkmark" : "")
                        }
                    }
                    Divider()
                    // User-Anfrage 2026-08-19: "der Filter Favoriten fehlt" — der Server
                    // unterstützt `favorite=yes` schon lange (CLAUDE.md "Filter-UI"), war nur
                    // nirgends im Mac/iOS-Client verdrahtet.
                    Button {
                        favoritesOnly.toggle()
                    } label: {
                        Label("Nur Favoriten", systemImage: favoritesOnly ? "heart.fill" : "heart")
                    }
                    Divider()
                    // User-Anfrage 2026-09-03: "man erkennt nicht, welche Auflösung gewählt
                    // ist" — der echte Grund war NICHT das Menü-Schließverhalten (siehe
                    // .modernMenuStaysOpen() unten), sondern dass hier vorher IMMER ein
                    // "checkmark"-Symbol im Label steckte und nur per .opacity() aus-/
                    // eingeblendet wurde (User-Anfrage 2026-09-02, s. Git-Historie). SwiftUI
                    // bridged Menu-Inhalte auf natives UIMenu, und dabei wird das Icon als
                    // statisches Bild übernommen — die Opacity wird dabei ignoriert. Ergebnis:
                    // JEDE Auflösung zeigte immer einen Haken, unabhängig vom echten Zustand.
                    // Fix: echtes Icon-Paar (checkmark/circle) statt Opacity-Trick — reserviert
                    // genauso zuverlässig die Icon-Spalte (immer ein echtes Icon vorhanden),
                    // spiegelt aber den tatsächlichen Auswahlzustand korrekt wider.
                    ForEach(ResolutionBucket.allCases) { bucket in
                        Button {
                            if selectedBuckets.contains(bucket) {
                                selectedBuckets.remove(bucket)
                            } else {
                                selectedBuckets.insert(bucket)
                            }
                        } label: {
                            Label(bucket.label, systemImage: selectedBuckets.contains(bucket) ? "checkmark.circle.fill" : "circle")
                        }
                    }
                    Divider()
                    Button {
                        showTotalSize.toggle()
                    } label: {
                        Label("Gesamtgröße anzeigen", systemImage: showTotalSize ? "checkmark" : "")
                    }
                } label: {
                    Label("Filter", systemImage: hasActiveFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                // User-Anfrage 2026-09-03: "man erkennt nicht, welche Auflösung gewählt ist" —
                // war kein Anzeige-Bug (der Haken war schon korrekt gesetzt), sondern ein
                // Interaktionsproblem: ein SwiftUI-`Menu` schließt sich standardmäßig nach JEDEM
                // Tap auf einen Button darin. Bei den Auflösungs-Kästchen (Mehrfachauswahl) hieß
                // das: ein Tap togglete den Haken korrekt, aber das Menü klappte sofort zu, bevor
                // man das gesehen hat — beim nächsten Öffnen sah es dann so aus, als hätte sich
                // nichts geändert (bzw. man musste raten, was gerade an/aus war). `.disabled`
                // hält das Menü über mehrere Taps offen, exakt wie eine Checkbox-Liste.
                .modernMenuStaysOpen()
            }
            #endif
        }
        #if os(tvOS)
        .sheet(isPresented: $showTVSortSheet) {
            TVSortSheet(sort: $sort, ascending: $ascending)
        }
        .sheet(isPresented: $showTVFilterSheet) {
            TVFilterSheet(watchedFilter: $watchedFilter, favoritesOnly: $favoritesOnly, selectedBuckets: $selectedBuckets, showTotalSize: $showTotalSize)
        }
        #endif
        .task { await load() }
        #if os(tvOS)
        // User-Wunsch 2026-09-08: die Suche (eigener Tab, siehe `SearchTabView`) soll sich
        // auf die Bibliothek beziehen, aus der sie geöffnet wurde — jede `ItemGridView`-
        // Instanz (Root UND Unterordner tragen dieselbe `library`) meldet sich hier als
        // "zuletzt besuchte Bibliothek" an.
        .onAppear { lastLibraryContext.update(libraryId: library.id, libraryName: library.name) }
        #endif
        .onChange(of: search) { _ in
            fuzzyExtraCount = 0
            Task {
                await load()
                #if os(tvOS)
                await Task.yield()
                if let first = displayedFolders.first {
                    focusedCardID = AnyHashable(first.id)
                } else if let first = displayedItems.first {
                    focusedCardID = AnyHashable(first.id)
                }
                #endif
            }
        }
        .onChange(of: sort) { newValue in
            ascending = newValue.defaultAscending
            UserDefaults.standard.set(newValue.rawValue, forKey: sortStorageKey)
            Task { await load() }
        }
        .onChange(of: ascending) { newValue in
            UserDefaults.standard.set(newValue, forKey: sortStorageKey + ".asc")
            Task { await load() }
        }
        .onChange(of: watchedFilter) { _ in Task { await load() } }
        .onChange(of: favoritesOnly) { _ in Task { await load() } }
        .onChange(of: selectedBuckets) { _ in Task { await load() } }
        .alert("Kein Video gefunden", isPresented: Binding(get: { randomError != nil }, set: { if !$0 { randomError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(randomError ?? "")
        }
        .fullScreenCoverCompat(isPresented: Binding(get: { imageViewer != nil }, set: { if !$0 { imageViewer = nil } })) {
            if let imageViewer {
                ImageViewerView(images: displayedImages, start: imageViewer)
            }
        }
        #if os(macOS)
        .onChange(of: randomItem) { newValue in
            guard let newValue else { return }
            openRandomPlayerWindow(for: newValue)
        }
        #else
        .fullScreenCoverCompat(isPresented: Binding(get: { randomItem != nil }, set: { if !$0 { randomItem = nil } })) {
            if let randomItem {
                PlayerView(item: randomItem, randomContext: RandomContext(libraryId: library.id, folderSelections: shuffleScope.isScoped ? shuffleScope.selections : nil, folder: folder, search: search.isEmpty ? nil : search))
            }
        }
        #endif
    }

    private var hasActiveFilters: Bool {
        watchedFilter != .all || favoritesOnly || !selectedBuckets.isEmpty
    }

    private func playRandom() async {
        isLoadingRandom = true
        defer { isLoadingRandom = false }
        do {
            // Eine aktive globale Auswahl hat Vorrang vor der gerade offenen Bibliothek/Ordner
            // — exakt wie im Browser (`randomParams()`-Priorität: `state.shuffleFolders` vor
            // `state.currentLibrary`, CLAUDE.md "Ordner-Scoping für Shuffle"; User-Anfrage
            // 2026-08-19: "so wie im Browser auch! … Auswahl schränkt das weiter ein").
            if shuffleScope.isScoped {
                randomItem = try await client.randomItem(folderSelections: shuffleScope.selections, search: search.isEmpty ? nil : search)
            } else {
                randomItem = try await client.randomItem(libraryId: library.id, folder: folder, search: search.isEmpty ? nil : search)
            }
        } catch {
            randomError = "In diesem Bereich wurde kein Video gefunden."
        }
    }

    #if os(macOS)
    // Extracted out of the `.onChange` closure — real bug hit 2026-08-19: the nested
    // ternary + struct-literal-inside-struct-literal expression made the Swift type-checker
    // time out ("unable to type-check this expression in reasonable time") when inlined
    // directly in the view's modifier chain. A plain function body type-checks statement by
    // statement instead of as one giant expression.
    private func openRandomPlayerWindow(for item: Item) {
        let context = RandomContext(libraryId: library.id, folderSelections: shuffleScope.isScoped ? shuffleScope.selections : nil, folder: folder, search: search.isEmpty ? nil : search)
        PlayerLaunchCoordinator.shared.present(PlayerLaunchRequest(item: item, queue: [], queueIndex: nil, randomContext: context, startFromBeginning: false), openWindow: openWindow)
        randomItem = nil
    }
    #endif

    @ViewBuilder
    private func destinationView(for dest: FolderDestination) -> some View {
        // Top-level folder in a TV library = a show — hand off to the season browser
        // instead of a flat/drilldown item grid (mirrors the web app's default behavior).
        if forcedFolderView, let name = dest.folder {
            // Sollte nicht vorkommen (erzwungene Ansicht pusht `ForcedFolderDestination`),
            // aber falls doch: nie Staffel-Ansicht.
            ItemGridView(library: dest.library, folder: name,
                         showsFolderTiles: folders.first(where: { $0.name == name })?.drilldown ?? false,
                         forcedFolderView: true)
        } else if dest.library.isTV, folder == nil, let name = dest.folder {
            ShowSeasonsView(library: dest.library, folder: name)
        } else if let tile = folders.first(where: { $0.name == dest.folder }), tile.drilldown {
            ItemGridView(library: dest.library, folder: dest.folder, showsFolderTiles: true)
        } else {
            ItemGridView(library: dest.library, folder: dest.folder, showsFolderTiles: false)
        }
    }

    // Movies libraries never show folder tiles at all in the web app — every movie
    // lives in its own folder, so browsing is always flat (`flatView` in grid.js is
    // forced true for `kind==="movies"`). TV/private libraries do use folder tiles.
    private var effectivelyShowsFolderTiles: Bool {
        showsFolderTiles && (!library.isMovies || forcedFolderView || library.isImagesLibrary)
    }

    private func load() async {
        isLoading = items.isEmpty && folders.isEmpty
        defer { isLoading = false }
        do {
            // User-Anfrage 2026-08-19: "wenn ich in den Serien suche, dann soll er nur
            // Serien zeigen, keine Folgen" — die normale Suche (unten) läuft über
            // /api/items?search= und liefert flache EPISODEN-Treffer, weil sie gegen
            // Episode-Titel/relPath matcht. Nur im TV-Library-ROOT (nicht innerhalb
            // einer schon geöffneten Serie) macht eine Serien-Namens-Suche Sinn — dort
            // werden stattdessen alle Show-Ordner geladen und client-seitig nach Namen
            // gefiltert, keine Episoden-Treffer mehr gemischt.
            if library.kind == "tv", folder == nil, !search.isEmpty {
                let allFolders = try await client.fetchFolders(libraryId: library.id, parent: nil)
                let q = search.trimmingCharacters(in: .whitespaces)
                folders = allFolders.filter {
                    ($0.metadata?.title ?? $0.displayName).localizedCaseInsensitiveContains(q)
                }
                items = []
                errorMessage = nil
                // Dieser Zweig sucht client-seitig über Show-Ordnernamen, nicht über
                // `/api/items` — kein Fuzzy-Header verfügbar, Button ausblenden.
                fuzzyExtraCount = 0
                searchPeople = (try? await client.searchPeople(query: q, libraryId: library.id, folder: folder)) ?? []
                genreItems = q.count >= 3
                    ? ((try? await client.fetchItems(libraryId: library.id, genreSearch: q, sort: .title, ascending: true))?.items ?? [])
                    : []
                return
            }
            // Server semantics (internal/store/sqlite.go ListItems): folder="" means
            // "no filter at all" (every item in the library, any depth!), folder="/"
            // means "only items with no subfolder", folder="<path>" means "under path,
            // recursively". Root of a non-flat library MUST send "/", not omit the
            // param, or every nested item leaks into the root view alongside the tiles.
            // User-Anfrage 2026-08-19: "der Favoritenfilter soll alle Favoriten aus dieser
            // Ebene und den Ebenen darunter anzeigen, so wie im Browser auch" — CLAUDE.md
            // "Filter-UI": Favoriten-Filter ist eine flache, rekursive Ansicht (wie
            // Duplikate/Verdächtige Zuordnungen), NICHT auf die aktuelle Ordner-Ebene
            // beschränkt (der bisherige `folder ?? "/"`-Fallback für TV/Privat-Libs zeigt
            // nur die Root-Ebene selbst, keine Unterordner — Favoriten in Unterordnern
            // blieben dadurch unsichtbar). Gleiche Behandlung wie eine aktive Suche.
            // Flache Sort-Modi (Zuletzt abgespielt/Hinzugefügt/Laufzeit) gehören in
            // dieselbe Kategorie wie Suche/Favoriten — siehe `ItemSort.isFlatSortMode`.
            // Bilder-Bibliotheken flatten nie (Browser 1.6.20): Flat-Sorts sortieren dort die
            // sichtbare Ebene statt die Ordner-Struktur zu übergehen.
            let isFlat = sort.isFlatSortMode && !library.isImagesLibrary
            let effectiveFolder = effectiveFolder(isFlat: isFlat)
            async let itemsTask = client.fetchItems(
                libraryId: library.id,
                folder: effectiveFolder,
                search: search.isEmpty ? nil : search,
                sort: sort,
                ascending: ascending,
                watched: watchedFilter,
                favoritesOnly: favoritesOnly,
                buckets: selectedBuckets.map(\.rawValue)
            )
            let imagesLevel = library.isImagesLibrary && search.isEmpty && !favoritesOnly
            async let foldersTask: [FolderTile] = (effectivelyShowsFolderTiles || imagesLevel) && search.isEmpty && !favoritesOnly && !isFlat
                ? client.fetchFolders(libraryId: library.id, parent: folder, images: library.isImagesLibrary)
                : []
            // Bilder direkt in diesem Ordner — best effort, ein älterer Server liefert 404.
            async let imagesTask: [LibraryImage] = imagesLevel
                ? ((try? await client.fetchLibraryImages(libraryId: library.id, folder: folder)) ?? [])
                : []
            // Fired in parallel with the items search — the actor row above the grid
            // must not delay/be delayed by the item results (mirrors the browser, which
            // also issues both requests concurrently).
            async let peopleTask: [SearchPerson] = search.isEmpty
                ? []
                : ((try? await client.searchPeople(query: search, libraryId: library.id, folder: effectiveFolder)) ?? [])
            async let genreTask: [Item] = search.trimmingCharacters(in: .whitespaces).count >= 3
                ? ((try? await client.fetchItems(libraryId: library.id, folder: effectiveFolder, genreSearch: search, sort: .title, ascending: true))?.items ?? [])
                : []
            let itemsResult = try await itemsTask
            var fetchedItems = itemsResult.items
            // 🔴 Bug (user report 2026-09-06, screenshots: opening a show tile showed
            // ALL folders AND all episodes at once; going into a folder showed that
            // same folder plus the episode again): the server has no "direct children
            // of an arbitrary subpath" query mode (internal/store/sqlite.go ListItems:
            // folder="" = everything, folder="/" = only true root files, folder="<path>"
            // = everything recursively under path) — so whenever `folder` is a non-root
            // subpath, `effectiveFolder = folder` above pulls back EVERY item recursively
            // nested underneath, not just the ones directly in this folder. That's fine
            // when we're showing a flat file list (showsFolderTiles=false, mirrors the
            // web app's default "no drilldown" behavior — see grid.js), but when folder
            // TILES are also shown (a show root or a drilldown-enabled folder), those
            // recursively-fetched items duplicate what the folder tiles already
            // represent. The web app never has this problem because its non-flat views
            // either request folder="/" (true library root) or skip folder tiles
            // entirely. Fix: when we're about to show folder tiles for a non-root
            // subpath, filter items down to true direct children (no further "/" in
            // relPath past the current folder prefix) — same end result as if the
            // server understood "direct children of X".
            if effectivelyShowsFolderTiles, !isFlat, let folder, !folder.isEmpty {
                let prefix = folder + "/"
                fetchedItems = fetchedItems.filter { item in
                    guard let relPath = item.relPath, relPath.hasPrefix(prefix) else { return false }
                    let remainder = relPath.dropFirst(prefix.count)
                    return !remainder.contains("/")
                }
            }
            // Same-metadataId duplicates (multiple file variants of one movie/episode)
            // collapse into a single tile with a "×N" badge — matches the web app's
            // `groupVariants`, was missing entirely here (real bug hit 2026-08-19: user
            // saw duplicate movies as two separate tiles).
            items = groupVariants(fetchedItems)
            var fetchedFolders = try await foldersTask
            // Ordner OHNE Drilldown in einer Bilder-Bibliothek: Videos bleiben rekursiv flach,
            // aber Unterordner mit Bildern bleiben als Kachel erreichbar (Browser 1.6.21).
            if library.isImagesLibrary, !effectivelyShowsFolderTiles {
                fetchedFolders = fetchedFolders.filter { ($0.imageCount ?? 0) > 0 }
            }
            folders = sortFolderTiles(fetchedFolders)
            images = sortImages(await imagesTask)
            searchPeople = await peopleTask
            let titleIds = Set(itemsResult.items.map(\.id))
            genreItems = groupVariants(await genreTask.filter { !titleIds.contains($0.id) })
            // Ermittler-Katalog: best effort, ein Fehler/älterer Server blendet nur die
            // Platzhalter aus.
            if forcedFolderView, let folder, !folder.isEmpty {
                catalog = try? await client.fetchCatalog(libraryId: library.id, folder: folder)
            }
            errorMessage = nil
            // Button "N weitere Treffer" macht nur bei einer aktiven Textsuche Sinn — bei
            // reinem Ordner-Browsing/Filtern ignorieren wir den Header (wäre ohnehin 0, der
            // Server berechnet ihn nur sinnvoll relativ zu einem `search`-Begriff).
            fuzzyExtraCount = search.isEmpty ? 0 : itemsResult.fuzzyExtraCount
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Lädt die zusätzlichen, nur per `searchMode=fuzzy` (Präfix-Matching) auffindbaren
    /// Treffer nach — angestoßen durch den "N weitere Treffer"-Button, der nach einer
    /// normalen (strikten) Suche erscheint, wenn der Server per `X-Fuzzy-Extra-Count`-Header
    /// signalisiert hat, dass es mehr gibt. Dedupliziert per Item-ID gegen die bereits
    /// angezeigten Treffer und hängt nur wirklich NEUE Treffer an — der Fuzzy-Fetch liefert
    /// serverseitig die volle (strikte + zusätzliche) Ergebnismenge, nicht nur das Delta.
    /// Gemeinsame Ordner-Scope-Regel für `load()` und `loadFuzzyExtra()` — beide
    /// müssen exakt dieselbe Ableitung nutzen, sonst könnte der Fuzzy-Nachtrag
    /// Treffer aus einem anderen Scope als die ursprüngliche Suche liefern.
    /// (Vorher zwei wortgleiche Kopien, aus dem QM-Review FTS5-Fuzzy-Suche
    /// 2026-09-19 zusammengezogen.)
    private func effectiveFolder(isFlat: Bool) -> String? {
        if !search.isEmpty || favoritesOnly || isFlat {
            // Root spans the whole library, recursively; a subfolder stays scoped to
            // that folder (also recursive) — matches grid.js's search-vs-flatView branch.
            return folder
        } else if library.isMovies, !forcedFolderView {
            return nil
        } else {
            return folder ?? "/"
        }
    }

    private func loadFuzzyExtra() async {
        guard !search.isEmpty, !isLoadingFuzzyExtra else { return }
        isLoadingFuzzyExtra = true
        defer { isLoadingFuzzyExtra = false }
        do {
            let isFlat = sort.isFlatSortMode
            let effectiveFolder = effectiveFolder(isFlat: isFlat)
            let fuzzyResult = try await client.fetchItems(
                libraryId: library.id,
                folder: effectiveFolder,
                search: search,
                sort: sort,
                ascending: ascending,
                watched: watchedFilter,
                favoritesOnly: favoritesOnly,
                buckets: selectedBuckets.map(\.rawValue),
                searchMode: "fuzzy"
            )
            var fetchedItems = fuzzyResult.items
            if effectivelyShowsFolderTiles, !isFlat, let folder, !folder.isEmpty {
                let prefix = folder + "/"
                fetchedItems = fetchedItems.filter { item in
                    guard let relPath = item.relPath, relPath.hasPrefix(prefix) else { return false }
                    let remainder = relPath.dropFirst(prefix.count)
                    return !remainder.contains("/")
                }
            }
            let grouped = groupVariants(fetchedItems)
            let existingIds = Set(items.map(\.id))
            let newItems = grouped.filter { !existingIds.contains($0.id) }
            items.append(contentsOf: newItems)
            fuzzyExtraCount = 0
        } catch {
            // Best-effort — der Button bleibt bei einem Fehler einfach sichtbar, ein
            // erneuter Tap versucht es wieder. Kein eigener Fehlerdialog nötig für diesen
            // rein additiven "mehr laden"-Pfad.
        }
    }

    // User-Report 2026-09-03 (Apple TV): "Filter Veröffentlicht und Hinzugefügt zeigen keine
    // Veränderung" — kein tvOS-Bug, sondern eine bestehende Lücke der ganzen App (Mac/iOS
    // gleichermaßen betroffen, gleiche Datei): `sort`/`ascending` wirkten bisher nur auf
    // `items`, nie auf `folders`. Der Server liefert Ordner-/Show-Kacheln immer NATSORT-
    // alphabetisch zurück (`internal/store/sqlite.go topLevelFolders`, kein `sort=`-Query
    // auf `/api/libraries/{id}/folders`) — identisch zum Browser (`grid.js` sortiert Kacheln
    // ausschließlich über `folderCollator`, ignoriert den Sort-Dropdown komplett). Für
    // Laufzeit/Auflösung/Zuletzt-abgespielt gibt es ohnehin keine sinnvolle Kachel-Entsprechung
    // (bleibt bei der Server-Reihenfolge). Für Titel/Veröffentlicht/Hinzugefügt/Bewertung sind
    // die nötigen Werte bereits vorhanden (`FolderTile.metadata`/`.addedAt`, letzteres neu als
    // `MAX(added_at)` pro Ordner vom Server) — hier sortieren wir client-seitig nach.
    // Folgefund (User-Report "Sortierung nach Name umgekehrt getestet, Pfeil ändert sich,
    // Sortierung blieb gleich"): `.title` gehörte ursprünglich zur "keine Entsprechung"-
    // Gruppe, in der Annahme, Namen blieben ohnehin immer alphabetisch — falsch, `ascending`
    // soll auch hier umkehren, der Server liefert aber IMMER aufsteigend (NATSORT). Jetzt
    // ebenfalls client-seitig sortiert.
    /// Bilder der Ebene: „Hinzugefügt" nach `addedAt`, sonst
    /// Server-Reihenfolge (Name) — wie `sortImagesLevel` im Browser.
    private func sortImages(_ list: [LibraryImage]) -> [LibraryImage] {
        func key(_ v: String?) -> String { (v ?? "").replacingOccurrences(of: "T", with: " ") }
        switch sort {
        case .added:
            return list.sorted { ascending ? key($0.addedAt) < key($1.addedAt) : key($0.addedAt) > key($1.addedAt) }
        default:
            return list
        }
    }

    private func sortFolderTiles(_ tiles: [FolderTile]) -> [FolderTile] {
        func precedes<T: Comparable>(_ a: T?, _ b: T?, ascending: Bool) -> Bool {
            switch (a, b) {
            case let (a?, b?): return ascending ? a < b : a > b
            case (nil, nil): return false
            case (nil, _): return false // fehlender Wert landet ans Ende, unabhängig von ascending
            case (_, nil): return true
            }
        }
        switch sort {
        case .title:
            return tiles.sorted {
                let result = ($0.metadata?.title ?? $0.displayName).localizedStandardCompare($1.metadata?.title ?? $1.displayName)
                return ascending ? result == .orderedAscending : result == .orderedDescending
            }
        case .released:
            return tiles.sorted { precedes($0.metadata?.releaseDate, $1.metadata?.releaseDate, ascending: ascending) }
        case .added:
            return tiles.sorted { precedes($0.addedAt, $1.addedAt, ascending: ascending) }
        case .rating:
            return tiles.sorted { precedes($0.metadata?.rating, $1.metadata?.rating, ascending: ascending) }
        case .duration, .resolution, .played:
            return tiles
        case .filename:
            // Ein Ordner-/Show-Tile hat keinen eigenen "Dateinamen" — die Sortierung
            // wirkt hier sinnvoll nur auf die flache Item-Liste (bereits server-seitig
            // via sort=filename), Kacheln bleiben in Server-Reihenfolge (NATSORT-Name).
            return tiles
        }
    }
}

/// Eintrag im Item-Raster: vorhandenes Item oder „Fehlt"-Platzhalter aus dem Katalog.
private enum GridEntry: Identifiable {
    case item(Item)
    case missing(CatalogEntry)

    var id: String {
        switch self {
        case .item(let item): return "i\(item.id)"
        case .missing(let entry): return "m\(entry.id)"
        }
    }
}

struct FolderCard: View {
    let tile: FolderTile
    @EnvironmentObject var client: GoldfishClient
    #if os(tvOS)
    // Gleiches Muster wie `ItemCard` — siehe dortiger Kommentar zum nativen
    // tvOS-Fokushintergrund, der sich sonst über Poster UND Titeltext erstreckt.
    @Environment(\.isFocused) private var isFocused
    let library: Library
    /// Erzwungene Ordner-Ansicht: Link auf `ForcedFolderDestination` statt `FolderDestination`.
    var forcedFolderView: Bool = false
    #endif

    var body: some View {
        #if os(tvOS)
        // Fünfter Anlauf 2026-09-04 (User-Foto-Beleg: der native Fokus-Rahmen überlappt
        // sichtbar den Titeltext darunter, macht ihn kaum lesbar) — NICHT wieder versuchen,
        // den Rahmen selbst wegzubekommen (vier Ansätze bereits gescheitert: .buttonStyle(.card),
        // .focusEffectDisabled(), Struktur-Split Poster/Titel, .buttonBorderShape — alle drei
        // letzteren stecken unten noch drin, halfen aber nicht vollständig). Stattdessen
        // Workaround am eigentlichen Symptom: großzügiger Abstand zwischen Poster und
        // Titeltext, damit der überschießende Rahmen selbst wenn er weiterhin übergreift,
        // den Text nicht mehr erreicht.
        VStack(alignment: .leading, spacing: 24) {
            Group {
                if forcedFolderView {
                    NavigationLink(value: ForcedFolderDestination(library: library, folder: tile.name, showsFolderTiles: tile.drilldown)) {
                        posterSection
                    }
                } else {
                    NavigationLink(value: FolderDestination(library: library, folder: tile.name)) {
                        posterSection
                    }
                }
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .buttonBorderShape(.roundedRectangle(radius: 8))

            titleSection
        }
        .contentShape(Rectangle())
        #else
        VStack(alignment: .leading, spacing: 6) {
            posterSection
            titleSection
        }
        .contentShape(Rectangle())
        #endif
    }

    @ViewBuilder
    private var posterSection: some View {
            PosterImage(url: posterURL, placeholderSystemImage: "folder")
                .clipShape(RoundedRectangle(cornerRadius: 8))
                // User-Report 2026-09-03: Show-Kacheln zeigten weder Bewertung noch Jahr/
                // Folgenanzahl — nur den nackten itemCount unten rechts. Rating-Badge jetzt
                // oben rechts, gleiches Capsule-Styling wie `ItemCard.posterSection` (dort
                // .yellow für den Stern), damit beide Kachel-Arten optisch zusammenpassen.
                .overlay(alignment: .topTrailing) {
                    if let ratingLabel = tile.ratingLabel {
                        Text(ratingLabel)
                            .font(.caption2.bold())
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.black.opacity(0.6), in: Capsule())
                            .foregroundStyle(.yellow)
                            .padding(6)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    Text(countLabel)
                        .font(.caption2.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.black.opacity(0.6), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(6)
                }
                #if os(tvOS)
                .scaleEffect(isFocused ? 1.08 : 1.0)
                .shadow(color: .black.opacity(isFocused ? 0.5 : 0), radius: 12, y: 6)
                .animation(.easeOut(duration: 0.2), value: isFocused)
                #endif
    }

    @ViewBuilder
    private var titleSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(tile.metadata?.title ?? tile.displayName)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
                .foregroundStyle(.primary)
            // Jahr · Folgenanzahl — nur bei echten Show-Ordnern (mit TMDB-Metadata), siehe
            // `FolderTile.episodeMetaLabel`. Generische Ordner (z. B. in Privat-Libs) bleiben
            // unverändert ohne zweite Zeile.
            if let meta = tile.episodeMetaLabel {
                Text(meta)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Anzahl unten rechts; in Bilder-Bibliotheken „N · M Bilder" bzw. nur „M Bilder".
    private var countLabel: String {
        let images = tile.imageCount ?? 0
        guard images > 0 else { return "\(tile.itemCount)" }
        let imageText = images == 1 ? "1 Bild" : "\(images) Bilder"
        return tile.itemCount > 0 ? "\(tile.itemCount) · \(imageText)" : imageText
    }

    private var posterURL: URL? {
        if let metadataId = tile.metadataId, let url = client.posterURL(metadataId: metadataId) {
            return url
        }
        if tile.thumbItemId > 0, let url = client.thumbURL(itemId: tile.thumbItemId) {
            return url
        }
        if let imageId = tile.thumbImageId, imageId > 0, let url = client.imageThumbURL(imageId: imageId) {
            return url
        }
        return nil
    }
}

struct ItemCard: View {
    let item: Item
    /// Real bug hit 2026-08-19: hatte das früher hart auf 150 einprogrammiert — brach
    /// HomeView's Reihen, die 130 nutzen (Poster überlappte die Nachbarkachel, weil
    /// PosterImage.fixedWidth die äußere `.frame(width: 130)`-Vorgabe ignorierte). JEDER
    /// Aufrufer muss seine tatsächliche Kartenbreite hier mitgeben, nicht nur außen per
    /// `.frame(width:)` — beide müssen übereinstimmen.
    var width: CGFloat = 150
    /// Home-Kontext (User-Wunsch 2026-09-13, macOS): Klick auf den Serien-/Kanalnamen
    /// (nicht das ganze Poster) soll zur Serien-/Kanalübersicht springen statt zum
    /// einzelnen Item — nur `HomeView` setzt das, jeder andere Aufrufer lässt den
    /// Titeltext unverändert unklickbar (`nil`).
    var homeFolderLibrary: Library? = nil
    @EnvironmentObject var client: GoldfishClient
    @EnvironmentObject var downloads: DownloadManager
    /// Kein `@State` mehr (User-Report 2026-09-23: „Kachel wird nach dem Ansehen nicht grün"):
    /// der Gesehen-Status wird bei jedem Re-Render aus `DownloadManager.watchedOverrides`
    /// gelesen. Eine Wiedergabe im Player trägt dort ein, die Kachel färbt sich sofort — statt
    /// erst beim nächsten Neuladen der Liste (Ordner verlassen und wieder betreten).
    private var watched: Bool { downloads.effectiveWatched(item) }
    @State private var favorite: Bool
    #if os(macOS)
    /// Hover-Feedback für den klickbaren Serien-/Kanalnamen auf der
    /// Startseite (User-Report 2026-09-14: "wäre es schön, dass wenn man mit
    /// der Maus drüber hovert, man ein optisches Feedback bekommt, dass es
    /// klickbar ist") — siehe `folderLinkableText`.
    @State private var isHoveringFolderLink = false
    #endif
    #if os(tvOS)
    // tvOS-Fix 2026-09-03, zweiter (korrekter) Anlauf: weder `.buttonStyle(.plain)`
    // (kein Fokus-Feedback) noch `.buttonStyle(.card)` (verzerrt/beschneidet das
    // Poster durch eigenes Layout-Padding) passen für unser zusammengesetztes
    // Poster+Titeltext-Layout. Der Fokus-Effekt wird stattdessen hier selbst,
    // NUR auf dem Poster, über `@Environment(\.isFocused)` gebaut (skaliert +
    // Schatten) — der Titeltext darunter bleibt unverändert an fester Position,
    // dadurch keine variierende Box mehr je nach Zeilenzahl.
    @Environment(\.isFocused) private var isFocused
    // tvOS-Fix 2026-09-03, DRITTER Anlauf (User: "das weiße Fenster ist immer noch
    // da", nachdem `.buttonStyle(.card)` UND `.focusEffectDisabled()` beide nicht
    // reichten): der native tvOS-Fokushintergrund gehört zum `NavigationLink`
    // selbst und umfasst IMMER dessen kompletten Label-Inhalt — solange Poster UND
    // Titeltext gemeinsam das Label bilden, bleibt die Fläche zwangsläufig so groß
    // wie beide zusammen (und variiert mit der Zeilenzahl des Titels). Einzig
    // wirksamer Ausweg: der `NavigationLink` umschließt auf tvOS NUR noch das
    // Poster, der Titeltext steht strukturell AUSSERHALB (separates, nicht
    // fokussierbares Label direkt darunter) — dafür braucht `ItemCard` hier die
    // Navigations-Queue selbst, um den Link intern zu bauen statt sich vom
    // Aufrufer umschließen zu lassen (siehe `body` unten).
    #endif
    // Nicht mehr tvOS-exklusiv (User-Wunsch 2026-09-13): der Home-Kontext auf
    // macOS braucht dasselbe "Link nur ums Poster"-Muster aus demselben Grund —
    // ein verschachtelter NavigationLink (Serien-/Kanalname) INNERHALB eines
    // äußeren NavigationLink (ganze Karte) liefert in SwiftUI/AppKit keine zwei
    // unabhängigen Tap-Ziele, nur der äußere reagiert. Auf iOS/tvOS ohne
    // `homeFolderLibrary` bleibt das Verhalten unverändert (leeres Array, Wert
    // wird dort ignoriert bzw. wie gehabt genutzt).
    var queue: [Item] = []
    /// Alle drei Startseiten-Streifen („Fortsetzen", „Als nächstes", „Zuletzt hinzugefügt",
    /// Server ab 1.4.48): bei Folgen das Serienposter statt des Folgenbilds zeigen (siehe
    /// `posterURL`). Jeder andere Aufrufer lässt das bewusst aus.
    var preferShowPoster: Bool = false
    /// Nur Startseite (User-Wunsch 2026-09-29): einheitliche Kacheln — jedes Bild füllt die
    /// 2:3-Fläche (aspect fill). Items ohne Poster (private Videos) laden dafür das
    /// Hochformat-Vorschaubild `/api/thumb/{id}?format=portrait` (Server ab 1.4.54, siehe
    /// `posterURL`); Musik-Cover werden mittig beschnitten. Der Textblock darunter hat eine
    /// feste Zeilenzahl, damit alle Kacheln eines Streifens gleich hoch sind. Die frühere
    /// Variante (kleines Bild vor unscharfer Kopie) hat der User abgelehnt.
    /// Bibliotheks-Raster, Suche, Playlists usw. bleiben unverändert (`false`).
    var uniformPosterFrame: Bool = false
    /// Nur mit `uniformPosterFrame`: Anzahl reservierter Unterzeilen unter dem (immer
    /// zweizeilig reservierten) Titel. `HomeRow` setzt 2, sobald der Streifen ein
    /// Privat-/YouTube-Item enthält (Kanalname + Datum), sonst 1.
    var uniformSubtitleLines: Int = 1
    /// Nur im Streifen „Als nächstes" gesetzt: Kontextmenü-Eintrag „Aus „Als nächstes"
    /// entfernen" (iOS/macOS Langdruck/Rechtsklick, tvOS Langdruck auf die fokussierte
    /// Kachel). `nil` = kein Kontextmenü.
    var onHideNextUp: (() -> Void)? = nil
    /// Bibliotheksart für die Dateigrößen-Schalter (Einstellungen → Darstellung). `nil` =
    /// aus dem Item abgeleitet (Folge → Serie, Privat-Stil → Privat, sonst Film).
    var libraryKind: String? = nil
    /// iOS/macOS: Kommissar-Zeile (`Item.episodeGroup`) als eigener Link auf
    /// `<Serie>/<Kommissar>` — nur `ItemGridView` setzt das. Dann baut die Karte den Link
    /// zum Item selbst (nur ums Poster), der Aufrufer darf sie NICHT außen umschließen.
    var episodeGroupLibrary: Library? = nil
    /// tvOS: Kontextmenü-Eintrag „Alle Folgen: <Kommissar>" (Langdruck auf die Kachel).
    var onOpenEpisodeGroup: (() -> Void)? = nil
    @AppStorage(DisplaySettings.showSizeMoviesKey) private var showSizeMovies = true
    @AppStorage(DisplaySettings.showSizeTvKey) private var showSizeTv = true
    @AppStorage(DisplaySettings.showSizePrivateKey) private var showSizePrivate = true

    init(item: Item, width: CGFloat = 150, queue: [Item] = [], homeFolderLibrary: Library? = nil,
         preferShowPoster: Bool = false, uniformPosterFrame: Bool = false, uniformSubtitleLines: Int = 1,
         onHideNextUp: (() -> Void)? = nil, libraryKind: String? = nil, episodeGroupLibrary: Library? = nil,
         onOpenEpisodeGroup: (() -> Void)? = nil) {
        self.item = item
        self.width = width
        self.queue = queue
        self.homeFolderLibrary = homeFolderLibrary
        self.preferShowPoster = preferShowPoster
        self.uniformPosterFrame = uniformPosterFrame
        self.uniformSubtitleLines = uniformSubtitleLines
        self.onHideNextUp = onHideNextUp
        self.libraryKind = libraryKind
        self.episodeGroupLibrary = episodeGroupLibrary
        self.onOpenEpisodeGroup = onOpenEpisodeGroup
        _favorite = State(initialValue: item.favorite)
    }

    /// Kommissar-Zeile ist auf iOS/macOS klickbar → Link nur ums Poster (siehe oben).
    private var linksEpisodeGroup: Bool {
        episodeGroupLibrary != nil && item.episodeGroupFolder != nil
    }

    /// Dateigröße auf der Kachel je Bibliotheksart ein-/ausblendbar (Browser ab 1.4.62).
    private var sizeLabelIfShown: String? {
        let kind = libraryKind ?? (item.isEpisode ? "tv" : item.isPrivateStyle ? "private" : "movies")
        let enabled: Bool
        switch kind {
        case "movies": enabled = showSizeMovies
        case "tv": enabled = showSizeTv
        case "private": enabled = showSizePrivate
        default: enabled = true
        }
        return enabled ? item.sizeLabel : nil
    }

    var body: some View {
        #if os(tvOS)
        // Fünfter Anlauf — siehe ausführlicher Kommentar bei `FolderCard`: großzügiger
        // Abstand statt eines weiteren Versuchs, den nativen Fokus-Rahmen selbst zu entfernen.
        VStack(alignment: .leading, spacing: 24) {
            NavigationLink(value: ItemNavTarget(item: item, queue: queue)) {
                posterSection
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .buttonBorderShape(.roundedRectangle(radius: 8))
            // tvOS: `.contextMenu` direkt am fokussierbaren Link — Langdruck auf der
            // fokussierten Kachel öffnet es (kein `Menu` in Toolbars, siehe AGENTS.md).
            .modifier(CardContextMenu(onHideNextUp: onHideNextUp,
                                      episodeGroup: item.episodeGroup,
                                      onOpenEpisodeGroup: onOpenEpisodeGroup))

            titleSection
        }
        .contentShape(Rectangle())
        #elseif os(macOS)
        VStack(alignment: .leading, spacing: 4) {
            if homeFolderLibrary != nil || linksEpisodeGroup {
                // Home-Kontext (siehe `homeFolderLibrary`-Kommentar oben): Link nur ums
                // Poster, damit der Serien-/Kanalname weiter unten in `titleSection`
                // (`folderLinkableText`) ein unabhängiges zweites Tap-Ziel bleiben kann.
                NavigationLink(value: ItemNavTarget(item: item, queue: queue)) {
                    posterSection
                }
                .buttonStyle(.plain)
            } else {
                // Jeder andere Aufrufer (Bibliotheks-Browsing, Suche, Playlists, …):
                // unverändert wie bisher — der Aufrufer selbst umschließt die ganze
                // Karte extern mit einem NavigationLink.
                posterSection
            }
            titleSection
        }
        .contentShape(Rectangle())
        .modifier(CardContextMenu(onHideNextUp: onHideNextUp))
        #else
        VStack(alignment: .leading, spacing: 4) {
            if linksEpisodeGroup {
                // Kommissar-Zeile als zweites Tap-Ziel → Link nur ums Poster.
                NavigationLink(value: ItemNavTarget(item: item, queue: queue)) {
                    posterSection
                }
                .buttonStyle(.plain)
            } else {
                posterSection
            }
            titleSection
        }
        .contentShape(Rectangle())
        .modifier(CardContextMenu(onHideNextUp: onHideNextUp))
        #endif
    }

    @ViewBuilder
    private var posterSection: some View {
            // fixedWidth: siehe PosterImage.fixedWidth-Kommentar für den Bug, den das umgeht.
            PosterImage(url: posterURL, fixedWidth: width)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .topLeading) {
                    VStack(spacing: 3) {
                        PosterToggleBadge(isOn: watched, onSymbol: "checkmark.circle.fill", offSymbol: "checkmark.circle", tint: .green) {
                            toggleWatched()
                        }
                        PosterToggleBadge(isOn: favorite, onSymbol: "heart.fill", offSymbol: "heart", tint: .red) {
                            toggleFavorite()
                        }
                    }
                    .padding(6)
                }
                .overlay(alignment: .topTrailing) {
                    // Rating above, variant-count badge below it — same stacking order as
                    // the web app's card overlay table (CLAUDE.md "Kachel-Overlay-Positionen"):
                    // never side-by-side, top:6 vs top:34, so they don't collide.
                    VStack(alignment: .trailing, spacing: 4) {
                        if let ratingLabel = item.ratingLabel {
                            Text(ratingLabel)
                                .font(.caption2.bold())
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(.black.opacity(0.6), in: Capsule())
                                .foregroundStyle(.yellow)
                        }
                        if let variantCount = item.variantCount, variantCount > 1 {
                            Text("×\(variantCount)")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(.black.opacity(0.6), in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(6)
                }
                .overlay(alignment: .bottomLeading) {
                    if !item.resolutionLabel.isEmpty {
                        Text(item.resolutionLabel)
                            .font(.caption2.bold())
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.black.opacity(0.6), in: Capsule())
                            .foregroundStyle(.white)
                            .padding(6)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    Text(item.durationLabel)
                        .font(.caption2.bold())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.black.opacity(0.6), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(6)
                }
                #if os(tvOS)
                .scaleEffect(isFocused ? 1.08 : 1.0)
                .shadow(color: .black.opacity(isFocused ? 0.5 : 0), radius: 12, y: 6)
                .animation(.easeOut(duration: 0.2), value: isFocused)
                #endif
    }

    // Episodes: show name on top, "S07E23 · Episodentitel" below.
    // Movies/everything else: title on top, year below (when known).
    @ViewBuilder
    private var titleSection: some View {
        if uniformPosterFrame {
            uniformTitleSection
        } else {
            freeTitleSection
        }
    }

    /// Startseiten-Variante (siehe `uniformPosterFrame`): gleicher Inhalt wie
    /// `freeTitleSection`, aber mit fester Zeilenzahl — Titel immer zwei Zeilen reserviert
    /// (`reservesSpace`), darunter genau `uniformSubtitleLines` einzeilige Unterzeilen,
    /// fehlende werden mit einer leeren Zeile aufgefüllt. So endet jede Kachel eines
    /// Streifens auf derselben Höhe, egal ob Film, Folge oder YouTube-Video.
    private var uniformTitleSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            folderLinkableText(item.isEpisode ? (item.showName ?? item.displayTitle) : item.displayTitle,
                               folderName: item.isEpisode ? item.showName : nil)
                .font(.subheadline.weight(.medium))
                .lineLimit(2, reservesSpace: true)
                .foregroundStyle(.primary)
            Group {
                uniformFirstSubtitle
                if uniformSubtitleLines >= 2 {
                    if !item.isEpisode, item.isPrivateStyle, let releasedDateLabel = item.releasedDateLabel {
                        Text(releasedDateLabel)
                    } else {
                        Text(" ")
                    }
                }
            }
            .font(.caption)
            .lineLimit(1)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var uniformFirstSubtitle: some View {
        let episodeName = item.episodeName.flatMap { $0.isEmpty ? nil : $0 }
        if item.isEpisode, item.episodeCode != nil || episodeName != nil {
            HStack(spacing: 4) {
                if let code = item.episodeCode {
                    Text(code).fontWeight(.semibold)
                }
                if let episodeName {
                    Text(episodeName)
                }
            }
        } else if !item.isEpisode, item.isPrivateStyle, let channelName = item.channelName {
            folderLinkableText(channelName, folderName: channelName)
        } else if !item.isEpisode, !item.isPrivateStyle, let year = item.metadata?.year {
            Text(String(year))
        } else {
            // Platzhalter: hält die Zeile frei, damit die Kachelhöhe gleich bleibt.
            Text(" ")
        }
    }

    @ViewBuilder
    private var freeTitleSection: some View {
            if item.isEpisode {
                folderLinkableText(item.showName ?? item.displayTitle, folderName: item.showName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                    .foregroundStyle(.primary)
                HStack(spacing: 4) {
                    if let code = item.episodeCode {
                        Text(code).fontWeight(.semibold)
                    }
                    if let name = item.episodeName, !name.isEmpty {
                        Text(name)
                    }
                }
                .font(.caption)
                .lineLimit(1)
                .foregroundStyle(.secondary)
                episodeGroupLine
                if let size = sizeLabelIfShown {
                    Text(size)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(item.displayTitle)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                    .foregroundStyle(.primary)
                if item.isPrivateStyle {
                    // YouTube-/Urlaubsvideo-Style Privat-Library (User-Anfrage 2026-08-19):
                    // Kanalname (Top-Ordner) + Erscheinungsdatum statt Jahr — anders als der
                    // Browser (CLAUDE.md: Top-Ordner NICHT auf der Kachel), bewusste
                    // App-spezifische Abweichung auf expliziten Nutzerwunsch.
                    if let channelName = item.channelName {
                        folderLinkableText(channelName, folderName: channelName)
                            .font(.caption)
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                    if let line = joinedMeta(item.releasedDateLabel, sizeLabelIfShown) {
                        Text(line)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else if let line = joinedMeta(item.metadata?.year.map { String($0) }, sizeLabelIfShown) {
                    Text(line)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
    }

    private func joinedMeta(_ parts: String?...) -> String? {
        let present = parts.compactMap { $0 }.filter { !$0.isEmpty }
        return present.isEmpty ? nil : present.joined(separator: " · ")
    }

    /// Zwischenordner einer Serienfolge (Tatort: Kommissar, Browser ab 1.4.60) als eigene
    /// Zeile. iOS/macOS mit `episodeGroupLibrary`: Link auf alle Folgen dieses Ordners
    /// (Browser ab 1.4.63); tvOS: Kontextmenü (siehe `CardContextMenu`).
    @ViewBuilder
    private var episodeGroupLine: some View {
        if let group = item.episodeGroup {
            #if os(tvOS)
            Text(group)
                .font(.caption)
                .lineLimit(1)
                .foregroundStyle(.secondary)
            #else
            if let library = episodeGroupLibrary, let groupFolder = item.episodeGroupFolder {
                NavigationLink(value: ForcedFolderDestination(library: library, folder: groupFolder, showsFolderTiles: false)) {
                    Label(group, systemImage: "person.2")
                        .labelStyle(.titleAndIcon)
                        .font(.caption)
                        .lineLimit(1)
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help("Alle Folgen: \(group)")
            } else {
                Text(group)
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            }
            #endif
        }
    }

    /// Serien-/Kanalname klickbar → Serien-/Kanalübersicht (User-Wunsch 2026-09-13,
    /// nur macOS/Linux-Client — hier der macOS-Teil). Nur aktiv, wenn `homeFolderLibrary`
    /// gesetzt ist (nur `HomeView` setzt das) — jeder andere Aufrufer (Bibliotheks-
    /// Browsing, Suche, Playlists) bekommt weiterhin reinen, unklickbaren Text, damit
    /// dort kein zweiter, potenziell verwirrender Navigationspfad neben dem normalen
    /// Ordner-Browsing entsteht.
    @ViewBuilder
    private func folderLinkableText(_ text: String, folderName: String?) -> some View {
        #if os(macOS)
        if let library = homeFolderLibrary, let folderName {
            NavigationLink(value: FolderDestination(library: library, folder: folderName)) {
                Text(text)
                    .underline(isHoveringFolderLink)
                    .foregroundStyle(isHoveringFolderLink ? Color.accentColor : Color.primary)
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isHoveringFolderLink = hovering
                if hovering {
                    NSCursor.pointingHand.push()
                } else {
                    NSCursor.pop()
                }
            }
        } else {
            Text(text)
        }
        #else
        Text(text)
        #endif
    }

    private func toggleWatched() {
        let newValue = !watched
        // Über `downloads` statt über einen lokalen `@State`: trägt den Wert in die
        // sitzungsweite Überlagerung ein (siehe `ItemCard.watched`), damit ALLE Ansichten
        // derselben Sitzung denselben Stand zeigen — deckt auch den Fall ab, dass dasselbe
        // Item gleichzeitig in Home-Streifen, Suche und Ordnerliste sichtbar ist.
        downloads.updateCachedWatched(itemId: item.id, watched: newValue)
        Task { try? await client.setWatched(itemId: item.id, watched: newValue) }
    }

    private func toggleFavorite() {
        let newValue = !favorite
        favorite = newValue
        Task { try? await client.setFavorite(itemId: item.id, favorite: newValue) }
    }

    private var posterURL: URL? {
        // Offline-Poster (User-Anfrage 2026-08-19): für heruntergeladene Items bevorzugt das
        // beim Download-Start gecachte Poster von Platte, statt live vom Server zu laden —
        // sonst zeigt die Kachel ohne Netz nur den Platzhalter.
        // Serienposter statt Folgenbild (Server ab 1.4.48, nur Startseiten-Streifen „Als
        // nächstes"/„Zuletzt hinzugefügt"): nur wenn der Server `parentId` UND
        // `showPosterPath` liefert — ältere Server lassen das Feld weg, dann bisheriges
        // Verhalten. Vor dem Offline-Cache, weil dort das Folgenbild liegt.
        if preferShowPoster, item.isEpisode,
           let parentId = item.metadata?.parentId, parentId > 0,
           let showPoster = item.metadata?.showPosterPath, !showPoster.isEmpty,
           let url = client.posterURL(metadataId: parentId, posterPath: showPoster) {
            return url
        }
        // Startseite (Server ab 1.4.54): Items ohne Poster bekommen das Hochformat-
        // Vorschaubild, das die 2:3-Kachel ohne Beschnitt eines 16:9-Bildes füllt. Vor dem
        // Offline-Cache, weil dort das 16:9-Vorschaubild liegt. Audio liefert der Server als
        // normales Cover zurück (wird dann mittig beschnitten).
        if uniformPosterFrame, (item.metadataId ?? 0) <= 0, let url = client.portraitThumbURL(itemId: item.id) {
            return url
        }
        if let cached = downloads.cachedPosterURL(itemId: item.id) { return cached }
        if let metadataId = item.metadataId, let url = client.posterURL(metadataId: metadataId, posterPath: item.metadata?.posterPath) {
            return url
        }
        return client.thumbURL(itemId: item.id)
    }
}

/// Kontextmenü einer Kachel — „Aus „Als nächstes" entfernen" und (tvOS) „Alle Folgen:
/// <Kommissar>". Nur angehängt, wenn mindestens ein Eintrag existiert (sonst bekäme jede
/// Kachel ein leeres Kontextmenü bzw. auf iOS eine Lift-Vorschau ohne Einträge).
private struct CardContextMenu: ViewModifier {
    let onHideNextUp: (() -> Void)?
    var episodeGroup: String? = nil
    var onOpenEpisodeGroup: (() -> Void)? = nil

    func body(content: Content) -> some View {
        let groupAction: (() -> Void)? = episodeGroup == nil ? nil : onOpenEpisodeGroup
        if onHideNextUp != nil || groupAction != nil {
            content.contextMenu {
                if let groupAction, let episodeGroup {
                    Button {
                        groupAction()
                    } label: {
                        Label("Alle Folgen: \(episodeGroup)", systemImage: "person.2")
                    }
                }
                if let onHideNextUp {
                    Button(role: .destructive) {
                        onHideNextUp()
                    } label: {
                        Label("Aus „Als nächstes“ entfernen", systemImage: "xmark")
                    }
                }
            }
        } else {
            content
        }
    }
}

#if os(tvOS)
/// tvOS-Fix 2026-09-03: Ersatz für das Sortieren-`Menu` (siehe Kommentar an der
/// Aufrufstelle) — eine echte Vollbild-Liste statt eines Toolbar-Popovers, das auf tvOS
/// unzuverlässig nichts sichtbares öffnete. Tap auf eine Zeile schließt das Sheet direkt
/// (Einfachauswahl, kein "offen halten" nötig wie beim Filter-Sheet).
// Nicht `private` — wird auch von `PersonItemsView` für ihr eigenes Sortieren-Menü
// wiederverwendet (gleiches tvOS-Menu-in-Toolbar-Problem, siehe dortiger Kommentar).
struct TVSortSheet: View {
    @Binding var sort: ItemSort
    @Binding var ascending: Bool
    @Environment(\.dismiss) private var dismiss

    // tvOS-Fix 2026-09-03 (User-Report: "weiße Schrift hinter weißem Balken"): `.navigationTitle`
    // + `.toolbar` überlappten sich in diesem Sheet sichtbar statt sich ordentlich
    // anzuordnen — ein eigener, manuell gebauter Header umgeht das System-Nav-Bar-Layout
    // komplett, statt gegen dessen tvOS-Sheet-Eigenheiten anzukämpfen.
    // tvOS-Fix 2026-09-03 (Folge-Bug, User-Report "gleicher Fehler" nach dem Sheet-Umbau):
    // `.sheet` präsentiert auf tvOS NICHT automatisch vollbildschirm wie auf iOS, sondern als
    // zentriertes "Form-Sheet", das sich an die intrinsische Größe seines Inhalts anpasst.
    // Ohne explizites `.frame` schrumpfte der VStack auf die Breite/Höhe des Header-Texts —
    // die `List` darunter bekam 0pt Höhe zugewiesen und war unsichtbar (nur der schwebende
    // "Sortieren"-Pill war zu sehen). Fix: fester `.frame` auf dem VStack, groß genug für
    // Header + alle Listenzeilen auf einem 10-Fuß-Screen.
    var body: some View {
        VStack(spacing: 0) {
            Text("Sortieren")
                .font(.title2.bold())
                .padding()
            List {
                // User-Anfrage 2026-09-03: der separate "Richtung"-Eintrag ganz unten (eigene
                // Section, eine Interaktion "extra") wirkte losgelöst von der eigentlichen
                // Sortierauswahl. Fix: erneutes Antippen der BEREITS gewählten Option togglet
                // jetzt die Richtung direkt — kein zweiter Menüpunkt mehr nötig, ein Pfeil
                // (↑/↓) statt Haken zeigt bei der aktiven Zeile zusätzlich die Richtung an.
                Section("Sortieren nach") {
                    ForEach(ItemSort.allCases) { option in
                        Button {
                            if sort == option {
                                ascending.toggle()
                            } else {
                                sort = option
                                ascending = option.defaultAscending
                            }
                            dismiss()
                        } label: {
                            HStack {
                                Text(option.label)
                                Spacer()
                                if sort == option {
                                    Image(systemName: ascending ? "arrow.up" : "arrow.down")
                                }
                            }
                        }
                    }
                }
            }
        }
        .frame(width: 900, height: 700)
    }
}

/// tvOS-Fix 2026-09-03: Ersatz für das Filter-`Menu`. Anders als beim Sortieren-Sheet
/// bleibt dieses Sheet nach jedem Tap offen (Mehrfachauswahl bei den Auflösungs-Buckets),
/// der User schließt es selbst über den "Fertig"-Button oder die Menü-Taste der Fernbedienung.
private struct TVFilterSheet: View {
    @Binding var watchedFilter: WatchedFilter
    @Binding var favoritesOnly: Bool
    @Binding var selectedBuckets: Set<ResolutionBucket>
    @Binding var showTotalSize: Bool
    @Environment(\.dismiss) private var dismiss

    // tvOS-Fix 2026-09-03: siehe Kommentar bei `TVSortSheet` — manueller Header statt
    // `.navigationTitle`+`.toolbar`, die sich hier sichtbar überlappt hatten ("Filter"-Titel
    // hinter dem "Fertig"-Button, beides weiß auf weiß kaum lesbar).
    // tvOS-Fix 2026-09-03 (Folge-Bug): siehe Kommentar bei `TVSortSheet` — explizites `.frame`
    // nötig, sonst schrumpft das Sheet auf die Header-Textgröße und die Liste ist unsichtbar.
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Filter")
                    .font(.title2.bold())
                Spacer()
                Button("Fertig") { dismiss() }
            }
            .padding()
            List {
                Section("Gesehen") {
                    ForEach(WatchedFilter.allCases) { option in
                        Button {
                            watchedFilter = option
                        } label: {
                            HStack {
                                Text(option.label)
                                Spacer()
                                if watchedFilter == option {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Section {
                    Button {
                        favoritesOnly.toggle()
                    } label: {
                        HStack {
                            Label("Nur Favoriten", systemImage: favoritesOnly ? "heart.fill" : "heart")
                            Spacer()
                            if favoritesOnly {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                Section("Auflösung") {
                    ForEach(ResolutionBucket.allCases) { bucket in
                        Button {
                            if selectedBuckets.contains(bucket) {
                                selectedBuckets.remove(bucket)
                            } else {
                                selectedBuckets.insert(bucket)
                            }
                        } label: {
                            HStack {
                                Text(bucket.label)
                                Spacer()
                                if selectedBuckets.contains(bucket) {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Section {
                    Button {
                        showTotalSize.toggle()
                    } label: {
                        HStack {
                            Text("Gesamtgröße anzeigen")
                            Spacer()
                            if showTotalSize {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        }
        .frame(width: 900, height: 900)
    }
}

/// tvOS-Fix 2026-09-04: Ersatz für `.searchable(text:)`, das auf iOS/macOS funktioniert,
/// auf tvOS aber nirgends ein sichtbares Sucheingabefeld erzeugt (User-Report: "Was
/// übrigens auch noch fehlt, ist ein Suchfeld"). Gleiches Sheet-Muster wie Sortieren/
/// Filter — ein `TextField` reicht hier, tvOS öffnet dafür automatisch seine native
/// Tastatur, sobald es fokussiert wird (identisches Verhalten wie im Login-Formular).
// Nicht `private` — wird auch von `HomeView` für die library-übergreifende
// Startseiten-Suche wiederverwendet (User-Anfrage 2026-09-04).
struct TVSearchSheet: View {
    @Binding var search: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 24) {
            HStack {
                Text("Suchen")
                    .font(.title2.bold())
                Spacer()
                Button("Fertig") { dismiss() }
            }
            TextField("Titel, Schauspieler oder Genre…", text: $search)
                // tvOS-Fix 2026-09-04 (User-Report: Schrift beim ersten Öffnen winzig,
                // erst beim erneuten Öffnen des Sheets korrekt groß): bekannte tvOS-
                // `.sheet`-Eigenheit — die erste Präsentation übernimmt die Umgebungs-
                // Schriftgröße offenbar nicht sauber, ein späteres Neu-Layout (z. B. beim
                // zweiten Öffnen) schon. Explizite feste Größe statt automatischer
                // Auflösung umgeht das komplett, unabhängig vom Presentation-Zeitpunkt.
                .font(.system(size: 40))
                .tvLoginFieldStyle()
            if !search.isEmpty {
                Button {
                    search = ""
                } label: {
                    Label("Suche löschen", systemImage: "xmark.circle")
                }
            }
            Spacer()
        }
        .padding(40)
        .frame(width: 900, height: 500)
    }
}
#endif

// Hält ein `Menu` über mehrere Taps offen statt sich nach jedem Button-Tap zu schließen —
// nötig für Mehrfachauswahl-Menüs (Auflösungs-Filter). `.menuActionDismissBehavior` kam erst
// mit iOS 16.4/macOS 13.3 dazu, App-Deployment-Target ist iOS 16.0 — daher #available-Gate
// statt direktem Aufruf.
private extension View {
    @ViewBuilder
    func modernMenuStaysOpen() -> some View {
        // `.disabled` existiert als MenuActionDismissBehavior-Fall NUR auf iOS/iPadOS
        // (macOS-Menüs schließen sich systemweit immer nach einem Klick, dort nicht
        // übersteuerbar) — deshalb zusätzlich zum Availability-Check ein Plattform-Gate.
        #if os(iOS)
        if #available(iOS 16.4, *) {
            self.menuActionDismissBehavior(.disabled)
        } else {
            self
        }
        #else
        self
        #endif
    }
}
