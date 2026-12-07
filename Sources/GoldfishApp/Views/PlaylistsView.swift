import SwiftUI
import GoldfishCore

struct PlaylistsView: View {
    @EnvironmentObject var client: GoldfishClient
    @State private var playlists: [Playlist] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var showingCreate = false
    @State private var newName = ""
    // User-Anfrage 2026-08-19: "im Sammlungen und Playlist fehlt das Suchfeld" — rein
    // clientseitig, wie bei `CollectionsView` (keine Server-Suche für diesen Endpunkt, aber
    // auch keine nötig bei einer überschaubaren Playlist-Anzahl).
    @State private var search = ""
    // A–Z-Leiste wie in den Bibliotheken (filtert die Playlist-Namen).
    @State private var alphaFilter: String?
    // Zufällig aus irgendeiner Video-Playlist (wie 🎲 im Browser, `playlistId=any`).
    @State private var randomItem: Item?
    @State private var isLoadingRandom = false
    @State private var randomError: String?
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    private let columns = [GridItem(.adaptive(minimum: 170, maximum: 220), spacing: 16, alignment: .top)]

    private var filteredPlaylists: [Playlist] {
        var result = playlists
        if !search.isEmpty { result = result.filter { $0.name.localizedCaseInsensitiveContains(search) } }
        return result.filter { AlphabetSidebar.matches($0.name, alphaFilter) }
    }

    private var randomContext: RandomContext {
        RandomContext(libraryId: nil, folder: nil, search: nil, playlistId: "any")
    }

    private func playRandom() async {
        isLoadingRandom = true
        defer { isLoadingRandom = false }
        do {
            randomItem = try await client.randomItem(playlistId: "any")
        } catch {
            randomError = "Kein Video in deinen Playlists gefunden."
        }
    }

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
            } else if let errorMessage {
                ContentUnavailableMessage(text: errorMessage)
            } else if playlists.isEmpty {
                ContentUnavailableMessage(text: "Noch keine Playlists.")
            } else if filteredPlaylists.isEmpty {
                ContentUnavailableMessage(text: "Keine Playlists gefunden.")
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(filteredPlaylists) { playlist in
                            NavigationLink(value: playlist) {
                                PlaylistCard(playlist: playlist)
                            }
                            .buttonStyle(.plain)
                            .focusableCompat(false)
                        }
                    }
                    .padding()
                    #if os(tvOS)
                    .padding(.trailing, 60)
                    .focusSection()
                    #else
                    .padding(.trailing, 22)
                    #endif
                }
                .overlay(alignment: .trailing) {
                    AlphabetSidebar(selected: $alphaFilter)
                        .padding(.trailing, 4)
                        #if os(tvOS)
                        .offset(y: 40)
                        .focusSection()
                        #endif
                }
            }
        }
        .navigationTitle("Playlists")
        .navigationDestination(for: Playlist.self) { playlist in
            PlaylistDetailView(playlist: playlist, onDeleted: { Task { await load() } })
        }
        .navigationDestination(for: ItemNavTarget.self) { target in
            ItemDetailView(item: target.item, queue: target.queue)
        }
        #if os(iOS)
        .searchable(text: $search, prompt: "Suchen")
        #endif
        .toolbar {
            #if os(macOS)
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
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await playRandom() }
                } label: {
                    #if os(tvOS)
                    Image(systemName: "dice")
                    #else
                    Label("Zufällig abspielen", systemImage: "dice")
                    #endif
                }
                .disabled(playlists.isEmpty || isLoadingRandom)
                .help("Zufälliges Video aus irgendeiner Playlist")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    newName = ""
                    showingCreate = true
                } label: {
                    // tvOS-Fix 2026-09-03: Icon-only wie die übrigen Toolbar-Buttons —
                    // Label-Text wurde auf tvOS in Toolbars wiederholt abgeschnitten.
                    #if os(tvOS)
                    Image(systemName: "plus")
                    #else
                    Label("Neue Playlist", systemImage: "plus")
                    #endif
                }
            }
        }
        .alert("Neue Playlist", isPresented: $showingCreate) {
            TextField("Name", text: $newName)
            Button("Abbrechen", role: .cancel) {}
            Button("Erstellen") {
                Task { await create() }
            }
        }
        .alert("Zufall", isPresented: Binding(get: { randomError != nil }, set: { if !$0 { randomError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(randomError ?? "")
        }
        #if os(macOS)
        .onChange(of: randomItem) { newValue in
            guard let newValue else { return }
            PlayerLaunchCoordinator.shared.present(
                PlayerLaunchRequest(item: newValue, queue: [], queueIndex: nil, randomContext: randomContext, startFromBeginning: false),
                openWindow: openWindow)
            randomItem = nil
        }
        #else
        .fullScreenCoverCompat(isPresented: Binding(get: { randomItem != nil }, set: { if !$0 { randomItem = nil } })) {
            if let randomItem {
                PlayerView(item: randomItem, randomContext: randomContext)
            }
        }
        #endif
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        isLoading = true
        do {
            playlists = try await client.fetchPlaylists()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func create() async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = try? await client.createPlaylist(name: trimmed)
        await load()
    }
}

private struct PlaylistCard: View {
    let playlist: Playlist
    @EnvironmentObject var client: GoldfishClient

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                if let posterURL {
                    Color.clear
                        .overlay { AsyncImage(url: posterURL) { phase in
                            switch phase {
                            case .success(let image): image.resizable().scaledToFill()
                            default: LinearGradient(colors: [.blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing)
                            }
                        } }
                        .clipped()
                    LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
                } else {
                    LinearGradient(colors: [.blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note.list")
                        .font(.system(size: 46))
                        .foregroundStyle(.white.opacity(0.3))
                        .padding(16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
                Text("\(playlist.itemCount) Video\(playlist.itemCount == 1 ? "" : "s")")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.black.opacity(0.25), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(10)
            }
            .frame(height: 110)

            Text(playlist.name)
                .font(.headline)
                .lineLimit(1)
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.thinMaterial)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
    }

    private var posterURL: URL? {
        if let metadataId = playlist.posterMetadataId, metadataId > 0, let url = client.posterURL(metadataId: metadataId) {
            return url
        }
        if let itemId = playlist.posterItemId, itemId > 0, let url = client.thumbURL(itemId: itemId) {
            return url
        }
        return nil
    }
}

struct PlaylistDetailView: View {
    let playlist: Playlist
    var onDeleted: (() -> Void)? = nil

    @EnvironmentObject var client: GoldfishClient
    @Environment(\.dismiss) private var dismiss
    @State private var items: [Item] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var showingDeleteConfirm = false
    @State private var showingRename = false
    #if os(tvOS)
    @State private var showTVActionsMenu = false
    #endif
    @State private var renameText = ""
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    // iOS/tvOS-Nachtrag 2026-09-11 (User: "Alles was wir heute für macOS gebaut
    // haben, soll nun auch in die iOS APP. ALLES. Auch die Shuffelfunktionen in
    // den diversen Playlists"): iOS hat keine separate Player-`WindowGroup`
    // (siehe GoldfishApp.swift-Kommentar) — `PlayerView` wird hier stattdessen
    // direkt als `fullScreenCover` präsentiert, exakt wie das bestehende globale
    // Zufall-Feature in `LibrariesView`.
    #if os(iOS)
    @State private var iosShuffleQueue: [Item]?
    #endif

    private let cardWidth: CGFloat = 150
    // User-Wunsch 2026-09-11: immer 2 Kacheln pro Zeile auf iOS, siehe ItemGridView.swift.
    #if os(iOS)
    private var columns: [GridItem] { [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)] }
    #else
    private var columns: [GridItem] { [GridItem(.adaptive(minimum: cardWidth, maximum: cardWidth), spacing: 12, alignment: .top)] }
    #endif

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
            } else if let errorMessage {
                ContentUnavailableMessage(text: errorMessage)
            } else if items.isEmpty {
                ContentUnavailableMessage(text: "Diese Playlist ist leer.")
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(items) { item in
                            NavigationLink(value: ItemNavTarget(item: item, queue: items)) {
                                ItemCard(item: item)
                                    .frame(width: cardWidth)
                            }
                            .buttonStyle(.plain)
                            .focusableCompat(false)
                            .contextMenu {
                                Button("Aus Playlist entfernen", role: .destructive) {
                                    Task { try? await client.removeFromPlaylist(playlistId: playlist.id, itemId: item.id); await load() }
                                }
                            }
                        }
                    }
                    .padding()
                }
            }
        }
        .navigationTitle(playlist.name)
        .toolbar {
            // Shuffle-Wiedergabe der Playlist (User-Wunsch 2026-09-11: "In den
            // Playlists fehlt Shuffle auch. Im übrigen auch bei den Filmplaylists").
            // Mac öffnet ein eigenes Player-Fenster, iOS präsentiert PlayerView direkt
            // als fullScreenCover (kein WindowGroup-Konzept dort). tvOS bleibt aus
            // (kein bestätigter Bedarf, kein WindowGroup UND kein fullScreenCover-
            // Präsentationsweg für diesen Fall dort etabliert).
            #if os(macOS)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    shufflePlay()
                } label: {
                    Label("Shuffle", systemImage: "shuffle")
                }
                .disabled(items.isEmpty)
                .help("Playlist in zufälliger Reihenfolge abspielen")
            }
            #elseif os(iOS)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    iosShuffleQueue = items.shuffled()
                } label: {
                    Label("Shuffle", systemImage: "shuffle")
                }
                .disabled(items.isEmpty)
            }
            #endif
            ToolbarItem(placement: .primaryAction) {
                // tvOS-Fix 2026-09-03: gleiches `Menu`-in-Toolbar-Problem wie in `ItemGridView`/
                // `DownloadsView` — hier nur zwei einfache Aktionen, ein `.confirmationDialog`
                // reicht statt eines eigenen Sheets.
                #if os(tvOS)
                Button {
                    showTVActionsMenu = true
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                #else
                Menu {
                    Button {
                        renameText = playlist.name
                        showingRename = true
                    } label: {
                        Label("Umbenennen", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        showingDeleteConfirm = true
                    } label: {
                        Label("Playlist löschen", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                #endif
            }
        }
        #if os(tvOS)
        .confirmationDialog(playlist.name, isPresented: $showTVActionsMenu) {
            Button("Umbenennen") {
                renameText = playlist.name
                showingRename = true
            }
            Button("Playlist löschen", role: .destructive) {
                showingDeleteConfirm = true
            }
            Button("Abbrechen", role: .cancel) {}
        }
        #endif
        .alert("Playlist umbenennen", isPresented: $showingRename) {
            TextField("Name", text: $renameText)
            Button("Abbrechen", role: .cancel) {}
            Button("Speichern") {
                Task { try? await client.renamePlaylist(id: playlist.id, name: renameText) }
            }
        }
        .confirmationDialog("Playlist löschen?", isPresented: $showingDeleteConfirm, titleVisibility: .visible) {
            Button("Löschen", role: .destructive) {
                Task {
                    try? await client.deletePlaylist(id: playlist.id)
                    onDeleted?()
                    dismiss()
                }
            }
            Button("Abbrechen", role: .cancel) {}
        }
        #if os(iOS)
        .fullScreenCoverCompat(isPresented: Binding(get: { iosShuffleQueue != nil }, set: { if !$0 { iosShuffleQueue = nil } })) {
            if let queue = iosShuffleQueue, let first = queue.first {
                PlayerView(item: first, queue: queue, queueIndex: 0, startFromBeginning: true)
            }
        }
        #endif
        .task { await load() }
    }

    private func load() async {
        isLoading = true
        do {
            items = try await client.fetchPlaylistItems(id: playlist.id)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    #if os(macOS)
    /// Öffnet ein Player-Fenster direkt mit der gemischten Playlist als Queue —
    /// gleiches Muster wie das bestehende globale Zufall-Feature (`LibrariesView
    /// .openRandomPlayerWindow`), nur mit einer FESTEN (gemischten) Queue statt
    /// server-seitigem `randomItem`, `randomContext: nil` entsprechend.
    private func shufflePlay() {
        guard !items.isEmpty else { return }
        let shuffled = items.shuffled()
        PlayerLaunchCoordinator.shared.present(
            PlayerLaunchRequest(item: shuffled[0], queue: shuffled, queueIndex: 0, randomContext: nil, startFromBeginning: true),
            openWindow: openWindow
        )
    }
    #endif
}

/// "Zu Playlist hinzufügen" — opened from `ItemDetailView`. Lädt die eigenen Playlists,
/// zeigt eine Checkmark für die, die das Item schon enthalten (via `fetchPlaylistsForItem`),
/// Tap fügt hinzu/entfernt.
struct AddToPlaylistSheet: View {
    let item: Item
    /// "video" (Default) oder "music" — bestimmt, welche Playlist-Liste geladen/
    /// angeboten wird (server trennt beide strikt, siehe CLAUDE.md "Playlists (per
    /// User)"). Musik-Aufrufer (`MusicAlbumDetailView`) übergeben explizit "music".
    var kind: String = "video"
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var client: GoldfishClient

    @State private var playlists: [Playlist] = []
    @State private var memberOf: Set<Int64> = []
    @State private var isLoading = true
    @State private var newName = ""
    @State private var showingCreate = false
    @State private var toastMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView()
                } else if playlists.isEmpty {
                    ContentUnavailableMessage(text: "Noch keine Playlists — unten erstellen.")
                } else {
                    List(playlists) { playlist in
                        Button {
                            Task { await toggle(playlist) }
                        } label: {
                            HStack {
                                Text(playlist.name)
                                Spacer()
                                if memberOf.contains(playlist.id) {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Zu Playlist hinzufügen")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fertig") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        newName = ""
                        showingCreate = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .alert("Neue Playlist", isPresented: $showingCreate) {
                TextField("Name", text: $newName)
                Button("Abbrechen", role: .cancel) {}
                Button("Erstellen") { Task { await createAndAdd() } }
            }
        }
        .task { await load() }
        .frame(minWidth: 320, minHeight: 360)
    }

    private func load() async {
        isLoading = true
        async let allTask = client.fetchPlaylists(kind: kind)
        async let memberTask = client.fetchPlaylistsForItem(itemId: item.id)
        playlists = (try? await allTask) ?? []
        memberOf = Set((try? await memberTask)?.map(\.id) ?? [])
        isLoading = false
    }

    private func toggle(_ playlist: Playlist) async {
        if memberOf.contains(playlist.id) {
            try? await client.removeFromPlaylist(playlistId: playlist.id, itemId: item.id)
            memberOf.remove(playlist.id)
        } else {
            _ = try? await client.addToPlaylist(playlistId: playlist.id, itemId: item.id)
            memberOf.insert(playlist.id)
        }
    }

    private func createAndAdd() async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let created = try? await client.createPlaylist(name: trimmed, kind: kind) else { return }
        playlists.append(created)
        _ = try? await client.addToPlaylist(playlistId: created.id, itemId: item.id)
        memberOf.insert(created.id)
    }
}
