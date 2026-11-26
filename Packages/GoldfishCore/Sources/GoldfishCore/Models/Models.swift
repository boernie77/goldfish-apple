import Foundation

// MARK: - Auth

public struct AuthStatus: Decodable {
    public let setup: Bool
    public let loggedIn: Bool
    public let username: String?
    public let isAdmin: Bool
}

public struct LoginResponse: Decodable {
    public let username: String
    public let isAdmin: Bool
}

/// Fortschritt der server-seitigen Formatanpassung eines Downloads
/// (`GET /api/download/{id}/compat-status`). `state`: ready | preparing | error | idle.
public struct CompatPrep: Decodable {
    public let state: String
    public let percent: Int
    public let message: String?
}

// MARK: - Watch-Link (Gesehen-Sync zwischen zwei Usern, User-Anfrage 2026-08-19)

public struct OtherUser: Decodable, Identifiable, Hashable {
    public let id: Int64
    public let username: String
}

public struct WatchLink: Decodable, Identifiable, Hashable {
    public let partnerId: Int64
    public let partnerName: String
    /// "accepted" | "pending_outgoing" | "pending_incoming"
    public let status: String
    public var id: Int64 { partnerId }
}

// MARK: - Startseite/Reiterleiste (Pro-User-Overrides)

/// Eine Zeile aus `GET /api/home/preferences` bzw. `GET /api/nav/preferences` —
/// beide Endpoints liefern dieselbe Grundform (libraryId/name/kind/order), nur
/// das Sichtbarkeits-Feld heißt unterschiedlich (`onHome` vs. `onNav`), daher
/// zwei separate, sonst identische Structs statt eines gemeinsamen mit
/// optionalen Feldern — CLAUDE.md "Pro-User-Overrides, DREI unabhängige
/// Achsen": bewusst getrennte Datenmodelle, kein gemeinsames Schema.
public struct HomeLibraryPref: Codable, Identifiable, Hashable {
    public let libraryId: Int64
    public let name: String
    public let kind: String
    public var onHome: Bool
    public var order: Int
    public var id: Int64 { libraryId }
}

public struct HomePreferences: Decodable {
    public let libraries: [HomeLibraryPref]
    public let showContinue: Bool
    public let showNextUp: Bool
    /// Verweildauer der Streifen in Tagen (Server ab 1.4.49), gerechnet ab dem letzten
    /// Abspielen — 0 = unbegrenzt. Ältere Server liefern die Felder nicht → 0.
    public let continueMaxAgeDays: Int
    public let nextUpMaxAgeDays: Int

    private enum CodingKeys: String, CodingKey {
        case libraries, showContinue, showNextUp, continueMaxAgeDays, nextUpMaxAgeDays
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        libraries = try c.decode([HomeLibraryPref].self, forKey: .libraries)
        showContinue = try c.decode(Bool.self, forKey: .showContinue)
        showNextUp = try c.decode(Bool.self, forKey: .showNextUp)
        continueMaxAgeDays = try c.decodeIfPresent(Int.self, forKey: .continueMaxAgeDays) ?? 0
        nextUpMaxAgeDays = try c.decodeIfPresent(Int.self, forKey: .nextUpMaxAgeDays) ?? 0
    }
}

public struct NavLibraryPref: Codable, Identifiable, Hashable {
    public let libraryId: Int64
    public let name: String
    public let kind: String
    public var onNav: Bool
    public var order: Int
    public var id: Int64 { libraryId }
}

public struct NavPreferences: Decodable {
    public let libraries: [NavLibraryPref]
}

// MARK: - Library

public struct Library: Codable, Identifiable, Hashable {
    public let id: Int64
    public let name: String
    public let path: String
    public let kind: String
    public let onHome: Bool
    public let sortOrder: Int?
    public let channelLabelOnTop: Bool?
    /// Server 1.6.12+: Bibliothek liest zusätzlich Bilder ein („🖼 Bilder"). Optional, damit
    /// ältere Server (ohne Feld) weiter dekodieren.
    public let imagesEnabled: Bool?

    /// Bilder-Bibliothek: Ordner-Struktur zählt immer (nie flatten, Browser 1.6.20).
    public var isImagesLibrary: Bool { (imagesEnabled ?? false) && kind != "music" }
    public var isMovies: Bool { kind == "movies" }
    public var isTV: Bool { kind == "tv" }
    public var isPrivate: Bool { kind == "private" }
}

// MARK: - Metadata

public struct Metadata: Codable, Hashable {
    public let id: Int64
    public let tmdbType: String?
    public let tmdbId: Int64?
    public let parentId: Int64?
    public let title: String?
    public let originalTitle: String?
    public let year: Int?
    public let releaseDate: String?
    public let overview: String?
    public let rating: Double?
    public let genres: String?
    public let runtimeMin: Int?
    public let posterPath: String?
    public let backdropPath: String?
    public let season: Int?
    public let episode: Int?
    public let imdbId: String?
    public let ageRating: String?
    /// Poster-Pfad der zugehörigen SERIE (nur bei Folgen, Server ab 1.4.48, `omitempty`).
    /// Dient als Cache-Buster für `/api/poster/metadata/{parentId}` — die Startseiten-
    /// Streifen „Als nächstes"/„Zuletzt hinzugefügt" zeigen damit das Serienposter statt
    /// des Folgenbilds. Optional, damit ältere Server (Feld fehlt) nicht brechen.
    public let showPosterPath: String?

    /// `genres` is a JSON-encoded string array coming from the server, not a native array.
    public var genreList: [String] {
        guard let genres, let data = genres.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }
}

// MARK: - Item

public struct Item: Codable, Identifiable, Hashable {
    public let id: Int64
    public let libraryId: Int64
    public let path: String?
    public let relPath: String?
    public let title: String
    public let container: String?
    public let videoCodec: String?
    public let audioCodec: String?
    public let width: Int?
    public let height: Int?
    public let durationSec: Double?
    public let sizeBytes: Int64?
    public let bitrateKbps: Int?
    public let hasThumb: Bool?
    public let releasedAt: String?
    public let addedAt: String?
    public let metadataId: Int64?
    public let metadataConfirmed: Bool?
    public let episodeEnd: Int?
    public let metadata: Metadata?
    public let watched: Bool
    public let watchedAt: String?
    public let favorite: Bool
    public let favoritedAt: String?
    public let trickplayStatus: String?
    public let variantCount: Int?
    public let variantSplit: Bool?
    public let introStartSec: Double?
    public let introEndSec: Double?
    /// Video-/Audio-/Untertitel-Streams der Quelldatei. Nur von `GET
    /// /api/items/{id}` befüllt (Server: `GetItemFor` → `ItemStreams`), NICHT
    /// in der Grid-Liste — daher optional + Default nil.
    public var streams: [MediaStream]? = nil
    /// Musik-Felder (nur `kind=music`, aus eingebetteten Dateitags gelesen —
    /// siehe `internal/model.Item` im Server-Repo). Bisher im Client nie
    /// dekodiert, obwohl der Server sie seit "Musik-Bibliotheken (kind=music)"
    /// immer mitliefert — die App zeigte Musiktitel dadurch komplett ohne
    /// Künstler/Album/Cover an (Cover kommt separat über `musicAlbumId` +
    /// `GoldfishClient.albumCoverURL`).
    public let artist: String?
    public let album: String?
    public let genre: String?
    public let trackNo: Int?
    public let musicAlbumId: Int64?
    /// Erscheinungsjahr aus dem Musik-Tag — bewusst eigenes Feld, NICHT
    /// `releasedAt` (das ist bei jedem Item durch den Datei-mtime-Fallback
    /// immer gesetzt, siehe Server-Kommentar bei `model.Item.Year`).
    public let year: Int?
    /// `user_item_state.last_played_at`, seit „🎵 Alle Titel"-Feature server-
    /// seitig im JSON exponiert (siehe Server-CLAUDE.md „Musik-Bibliotheken"),
    /// im Client bis jetzt nie dekodiert. User-Wunsch 2026-09-11: "Zuletzt
    /// abgespielt"-Filter für die Musik-App — braucht dieses Feld pro Track.
    public let lastPlayedAt: String?
    /// `user_item_state.play_count` — User-Wunsch 2026-09-14: "wie oft
    /// abgespielt" als Musik-Listenspalte (Mac/Linux/Browser, NICHT iOS/tvOS).
    public let playCount: Int?

    public var displayTitle: String {
        metadata?.title ?? title
    }

    /// Ob dieses Item wahrscheinlich ein Hörbuch ist — Container `.m4b` ODER
    /// eine Namens-Erkennung ("Hörbuch"/"Hörbücher"/"Audiobook") in Titel/
    /// Album/Ordnerpfad/**Genre-Tag**, case- UND akzent-insensitiv (`.folding`
    /// bildet "ö" auf "o" ab, ein Muster trifft dadurch beide deutschen
    /// Formen). Spiegelt den serverseitigen Zufalls-Ausschluss
    /// (`ItemFilter.ExcludeAudiobooks`, siehe Server-CLAUDE.md „Shuffle-Play")
    /// für die Client-Shuffle-Pfade, die den Server-Endpoint NICHT aufrufen
    /// (Musik-Bibliotheks-Shuffle, Offline-Shuffle) — dort muss die App
    /// selbst filtern, User-Wunsch 2026-09-14: "Bitte Hörbücher, Hörbuch,
    /// Audiobook ausschließen". **Genre nachgezogen (2026-09-14, User-Report
    /// "der erste Titel bei Shuffle ist wieder ein Hörbuch"):** ein Hörbuch,
    /// dessen Datei weder `.m4b` ist noch "Hörbuch"/"Audiobook" im Titel/
    /// Album/Ordnerpfad trägt, hat oft trotzdem ein entsprechendes Genre-Tag
    /// ("Hörbuch"/"Audiobook") — bisher nicht mitgeprüft.
    public var isLikelyAudiobook: Bool {
        if (container ?? "").lowercased() == "m4b" { return true }
        let haystack = [title, album, relPath, genre].compactMap { $0 }.joined(separator: " ")
        guard !haystack.isEmpty else { return false }
        let folded = haystack.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        return folded.contains("horbuch") || folded.contains("audiobook")
    }

    public var resolutionLabel: String {
        guard let h = height, let w = width, h > 0 else { return "" }
        let effective = max(Double(h), Double(w) * 9.0 / 16.0)
        switch effective {
        case 2000...: return "4K"
        case 1000..<2000: return "1080p"
        case 700..<1000: return "720p"
        default: return "\(Int(effective))p"
        }
    }

    public var durationLabel: String {
        let sec = Int((durationSec ?? 0).rounded())
        let h = sec / 3600
        let m = (sec % 3600) / 60
        let s = sec % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    public var ratingLabel: String? {
        guard let rating = metadata?.rating, rating > 0 else { return nil }
        return String(format: "★ %.1f", rating)
    }

    public var isEpisode: Bool { metadata?.tmdbType == "episode" }

    /// Show name for an episode item — mirrors the web client's `renderCard`: the show
    /// name isn't a metadata field, it's the first path segment of `relPath`.
    public var showName: String? {
        guard isEpisode, let relPath, !relPath.isEmpty else { return nil }
        let segments = relPath.split(separator: "/")
        return segments.count > 1 ? String(segments[0]) : nil
    }

    /// "S07E23" (or "S07E23-24" for a double-episode range) — nil when not an episode.
    public var episodeCode: String? {
        guard isEpisode, let season = metadata?.season, let episode = metadata?.episode else { return nil }
        let s = String(format: "%02d", season)
        let e = String(format: "%02d", episode)
        if let end = episodeEnd, end > episode {
            return "S\(s)E\(e)-\(String(format: "%02d", end))"
        }
        return "S\(s)E\(e)"
    }

    public var episodeName: String? {
        guard isEpisode else { return nil }
        return metadata?.title
    }

    /// True for "YouTube-style" items in a Privat-Library (CLAUDE.md "Privatvideos: kind=private
    /// → keine TMDB-Calls") — no automatic TMDB match, so `metadata` is either absent or a
    /// manually-entered `tmdb_type=custom` entry (CLAUDE.md "Edit-Metadata-Dialog"). `Item`
    /// doesn't carry its library's `kind` directly, so this infers it from the absence of a
    /// real TMDB match instead — a movie/tv/episode item always has `metadata?.tmdbType` set
    /// to one of those three values.
    public var isPrivateStyle: Bool {
        !isEpisode && (metadata == nil || metadata?.tmdbType == "custom" || metadata?.tmdbType == nil)
    }

    /// Top-level folder of `relPath` for a Privat-Library item — the "channel" in a YouTube-
    /// style library (User-Anfrage 2026-08-19: Downloads-Kacheln sollen Kanalname zeigen).
    public var channelName: String? {
        guard isPrivateStyle, let relPath, !relPath.isEmpty else { return nil }
        let segments = relPath.split(separator: "/")
        return segments.count > 1 ? String(segments[0]) : nil
    }

    /// Zwischenordner einer Serienfolge (Server-Browser ab 1.4.60, Tatort: Kommissar) — das
    /// 2. Segment von `relPath`, wenn der Pfad mindestens drei Segmente hat und dieses
    /// Segment KEIN Staffel-/Specials-/Extras-Ordner ist. Gleiche Regex wie `cards.js`.
    public var episodeGroup: String? {
        guard isEpisode else { return nil }
        return episodeGroupInfo(relPath: relPath)?.name
    }

    /// `<seg1>/<seg2>` — der Ordner, den ein Klick auf `episodeGroup` öffnet.
    public var episodeGroupFolder: String? {
        guard isEpisode else { return nil }
        return episodeGroupInfo(relPath: relPath)?.folder
    }

    /// Dateigröße für die Kachel („4.2 GB" / „850 MB"), nil ohne Größe.
    public var sizeLabel: String? {
        guard let sizeBytes, sizeBytes > 0 else { return nil }
        let bytes = Double(sizeBytes)
        if bytes >= 1_000_000_000 { return String(format: "%.1f GB", bytes / 1_000_000_000) }
        return String(format: "%.0f MB", bytes / 1_000_000)
    }

    /// `releasedAt`'s date portion, formatted for display — nil for Go's zero `time.Time`
    /// (serializes as "0001-01-01T00:00:00Z" when nothing was ever set) so an empty download
    /// tile doesn't show a bogus year-1 date.
    /// Copy with `watched` overridden — used by `DownloadManager.updateCachedWatched` to keep
    /// a download's cached `Item` snapshot (frozen at download time, see `DownloadRecord.
    /// itemData`'s doc comment) in sync with the real watched state after playback, instead of
    /// permanently showing whatever it looked like the moment the download finished (real bug
    /// hit 2026-08-19: "was auf dem Server als gesehen markiert ist, sehe ich nicht in der
    /// App" — the Downloads tab's tiles read this frozen snapshot, so a later `setWatched`
    /// call never showed up there without this).
    public func withWatched(_ watched: Bool) -> Item {
        Item(id: id, libraryId: libraryId, path: path, relPath: relPath, title: title,
             container: container, videoCodec: videoCodec, audioCodec: audioCodec, width: width,
             height: height, durationSec: durationSec, sizeBytes: sizeBytes, bitrateKbps: bitrateKbps,
             hasThumb: hasThumb, releasedAt: releasedAt, addedAt: addedAt, metadataId: metadataId,
             metadataConfirmed: metadataConfirmed, episodeEnd: episodeEnd, metadata: metadata,
             watched: watched, watchedAt: watchedAt, favorite: favorite, favoritedAt: favoritedAt,
             trickplayStatus: trickplayStatus, variantCount: variantCount, variantSplit: variantSplit,
             introStartSec: introStartSec, introEndSec: introEndSec,
             artist: artist, album: album, genre: genre, trackNo: trackNo,
             musicAlbumId: musicAlbumId, year: year, lastPlayedAt: lastPlayedAt, playCount: playCount)
    }

    public var releasedDateLabel: String? {
        guard let releasedAt, let date = ISO8601DateFormatter().date(from: releasedAt) else { return nil }
        let year = Calendar(identifier: .gregorian).component(.year, from: date)
        guard year > 1900 else { return nil }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.locale = Locale(identifier: "de_DE")
        return formatter.string(from: date)
    }
}

/// Zwischenordner-Regel für Serienfolgen (Tatort: Kommissar), gemeinsam für `Item` und
/// `EpisodeOut`: `relPath` mit ≥ 3 Segmenten, deren 2. Segment KEIN Staffel-/Specials-/
/// Extras-Ordner ist (gleiche Regex wie `cards.js`). Liefert Namen und `<seg1>/<seg2>`.
public func episodeGroupInfo(relPath: String?) -> (name: String, folder: String)? {
    guard let relPath, !relPath.isEmpty else { return nil }
    let segments = relPath.split(separator: "/", omittingEmptySubsequences: false)
    guard segments.count >= 3 else { return nil }
    let seg = String(segments[1]).trimmingCharacters(in: .whitespaces)
    guard !seg.isEmpty else { return nil }
    let pattern = #"^(staffel|season|serie|s)\s*\d+$|^specials?$|^extras?$"#
    if seg.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil { return nil }
    return (String(segments[1]), "\(segments[0])/\(segments[1])")
}

// MARK: - Ermittler-Katalog (Server ab 1.4.65)

/// Eine Folge aus dem Katalog des Servers (`GET /api/libraries/{id}/catalog`), hier nur die
/// FEHLENDEN (`missing`). `date` ist `YYYY-MM-DD` (Erstausstrahlung).
public struct CatalogEntry: Decodable, Hashable, Identifiable {
    public let nr: String
    public let title: String
    public let date: String
    public let sender: String?
    public let ermittler: [String]?

    public var id: String { "\(nr)|\(date)|\(title)" }

    /// `TT.MM.JJJJ` wie im Browser.
    public var dateLabel: String? {
        let parts = date.split(separator: "-")
        guard parts.count == 3 else { return date.isEmpty ? nil : date }
        return "\(parts[2]).\(parts[1]).\(parts[0])"
    }
}

/// Ein Ermittler-Team aus der Übersicht (`?folder=<Serienordner>`). `folder` leer = das
/// Team hat keinen eigenen Unterordner in der Bibliothek.
public struct CatalogGroup: Decodable, Hashable, Identifiable {
    public let team: String
    public let folder: String?
    public let total: Int
    public let owned: Int

    public var id: String { team }
}

/// Antwort von `GET /api/libraries/{id}/catalog`. `available == false` → nichts anzeigen.
/// Übersicht liefert `groups`, Kommissar-/Team-Ansicht `teams/total/owned/missing`.
public struct CatalogResponse: Decodable {
    public let available: Bool
    public let teams: [String]?
    public let total: Int?
    public let owned: Int?
    public let missing: [CatalogEntry]?
    public let groups: [CatalogGroup]?
}

// MARK: - MusicAlbum

/// Eine (Artist,Album)-Gruppe innerhalb einer Musik-Bibliothek — Server-Pendant
/// `internal/model.MusicAlbum`. `music_albums` ist eine reine aggregierte
/// Tabelle (siehe Server-CLAUDE.md "Musik-Bibliotheken"), kein eigenes Item.
public struct MusicAlbum: Codable, Identifiable, Hashable {
    public let id: Int64
    public let libraryId: Int64
    public let artist: String
    public let album: String
    public let year: Int?
    public let genre: String?
    public let coverSource: String?
    public let trackCount: Int?
    public let favorite: Bool?
    /// Album-weite Aggregate über alle Tracks (SUM/MAX/MIN) — User-Wunsch
    /// 2026-09-14, gleiche Felder wie bei `Item`, hier für die Album-Liste.
    public let addedAt: String?
    public let lastPlayedAt: String?
    public let playCount: Int?

    public var displayTitle: String { album.isEmpty ? "(Unbekanntes Album)" : album }
}

/// `GET /api/albums/{id}` — Album + Tracks in einem Response, Server-Pendant
/// des Browser-`/api/albums/{id}`-Endpoints.
public struct AlbumDetail: Decodable {
    public let album: MusicAlbum
    public let tracks: [Item]
}

/// Client-side merge of items that share the same `metadataId` into one representative
/// tile — mirrors the web app's `groupVariants` (app.js) exactly: representative =
/// highest resolution, tie-broken by highest bitrate. Items with `variantSplit == true`
/// are deliberately excluded from grouping (CLAUDE.md "Varianten trennen") even though
/// they share a `metadataId` with siblings. The caller reads `item.variantCount` (already
/// computed server-side, see `attachVariantCounts`) for the "×N" badge — this function
/// only decides which single Item wins the slot, it doesn't itself count variants.
public func groupVariants(_ items: [Item]) -> [Item] {
    var order: [Int64] = []
    var reps: [Int64: Item] = [:]
    var out: [Item] = []
    for item in items {
        guard let metadataId = item.metadataId, metadataId > 0, item.variantSplit != true else {
            out.append(item)
            continue
        }
        if let existing = reps[metadataId] {
            let itHeight = item.height ?? 0, exHeight = existing.height ?? 0
            let itBitrate = item.bitrateKbps ?? 0, exBitrate = existing.bitrateKbps ?? 0
            if itHeight > exHeight || (itHeight == exHeight && itBitrate > exBitrate) {
                reps[metadataId] = item
            }
        } else {
            order.append(metadataId)
            reps[metadataId] = item
        }
    }
    for id in order {
        if let rep = reps[id] { out.append(rep) }
    }
    // Restore original relative ordering (movies expect chronological/title order, not
    // "ungrouped first, then all groups appended") by re-sorting `out` to match each
    // representative's first-seen position among all items.
    let firstSeenIndex: [Int64: Int] = {
        var map: [Int64: Int] = [:]
        for (idx, item) in items.enumerated() where map[item.id] == nil {
            map[item.id] = idx
        }
        return map
    }()
    return out.sorted { (firstSeenIndex[$0.id] ?? 0) < (firstSeenIndex[$1.id] ?? 0) }
}

// MARK: - Sorting & Filtering

public enum ItemSort: String, CaseIterable, Identifiable, Equatable {
    case title
    case released
    case added
    case duration
    case rating
    /// User-Anfrage 2026-08-20: "bei den Filtern für die lokalen Bibliotheken fehlt zuletzt
    /// Abgespielt" — Server unterstützt `sort=played` schon lange (CLAUDE.md "Flache
    /// library-weite Sort-Modi"), war nur nie im Mac/iOS-Client verdrahtet. rawValue "played"
    /// matcht direkt den Server-Query-Parameter, kein zusätzliches Mapping nötig.
    case played
    /// User-Anfrage 2026-08-25: "bei den normalen Bibliotheken fehlt die Auflösung im
    /// Doppelpfeilmenü" — der Server unterstützt `sort=resolution` bereits lange
    /// (`internal/store/sqlite.go`, `MAX(i.height, i.width*9/16)`, gleiche Formel wie der
    /// Auflösungs-Filter/-Bucket), das fehlte nur im Mac-Client. Anders als bei lokalen
    /// Bibliotheken ist HIER kein Rescan nötig — Server-Items haben Breite/Höhe schon seit
    /// ihrem ursprünglichen Scan in der DB.
    case resolution
    /// User-Anfrage 2026-09-05 ("Tatort"-Session): Server bekam einen neuen Sort-Key
    /// `filename`, der IMMER nach dem physischen Dateinamen sortiert (NATSORT), nie nach
    /// einem eventuellen TMDB-Titel wie `.title` — nützlich für Serien, deren Dateinamen
    /// Jahr+Episodennummer tragen, aber nicht durchgängig pro Folge TMDB-gematcht sind
    /// (siehe CLAUDE.md „Flache library-weite Sort-Modi" im Server-Repo). rawValue
    /// "filename" matcht direkt den Server-Query-Parameter.
    case filename

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .title: return "Titel"
        case .released: return "Veröffentlicht"
        case .added: return "Hinzugefügt"
        case .duration: return "Laufzeit"
        case .rating: return "Bewertung"
        case .played: return "Zuletzt abgespielt"
        case .resolution: return "Auflösung"
        case .filename: return "Dateiname"
        }
    }

    /// Matches the server's per-field default direction (grid.js `sortDefaultDir`).
    public var defaultAscending: Bool {
        self == .title || self == .filename
    }

    /// Flache, library-weite Sort-Modi (Ordner-/Staffel-Struktur wird ignoriert) —
    /// Pendant zum Browser (`grid.js FLAT_SORTS`) UND zu GoldfishAndroid
    /// (`LibraryViewModel.isFlatSortMode`, `SORT_PLAYED/SORT_ADDED/SORT_DURATION`).
    /// User-Report 2026-09-14 ("Zuletzt abgespielt soll immer von da ausgehen, wo
    /// man es auswählt, inkl. aller Unterordner. Also Flach!! ... Schaue doch bitte,
    /// wie es woanders läuft"): der Mac-Client hatte `.played`/`.duration`/`.added`
    /// zwar als Sortier-Optionen (seit 2026-08-20/25), aber nie diese Scope-Regel —
    /// `ItemGridView.load()` schickte am Bibliotheks-Root `folder="/"` (nur lose
    /// Root-Dateien, keine Rekursion in Unterordner/Serien), statt wie Android/
    /// Browser rekursiv ab dem aktuellen Ordner zu laden. Server-Doku (Server-
    /// CLAUDE.md "Flache library-weite Sort-Modi"): "Scope = nur nach unten flach
    /// — im Library-Root library-weit, in einem Unterordner NUR dessen Inhalt
    /// (rekursiv)".
    public var isFlatSortMode: Bool {
        self == .played || self == .added || self == .duration
    }
}

public enum WatchedFilter: String, CaseIterable, Identifiable, Equatable {
    case all
    case yes
    case no

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: return "Alle"
        case .yes: return "Nur gesehen"
        case .no: return "Nur ungesehen"
        }
    }
}

public enum ResolutionBucket: String, CaseIterable, Identifiable, Equatable, Hashable {
    case uhd4k = "4k"
    case uhd2k = "2k"
    case fhd1080 = "1080p"
    case hd720 = "720p"
    case sd576 = "576p"
    case sd540 = "540p"
    case sd480 = "480p"
    case low = "360p"

    public var id: String { rawValue }
    public var label: String { rawValue.uppercased() }
}

// MARK: - Trailer

/// `GET /api/metadata/{id}/trailer` — Jellyfin-artige Trailer-Funktion (server-
/// seitig 2026-09-04 eingeführt, siehe CLAUDE.md "Trailer"). Der Server liefert
/// den `tmdb.Video`-Struct direkt (snake_case-Feldnamen wie `iso_639_1`) — wir
/// deklarieren hier bewusst nur die für die UI benötigten Felder, alle anderen
/// werden beim Decode einfach ignoriert (kein CodingKeys-Mapping nötig).
public struct TrailerInfo: Decodable, Sendable {
    public let key: String
    public let site: String
}

// MARK: - Cast

public struct CastMember: Decodable, Identifiable, Hashable {
    public let personId: Int64
    public let tmdbId: Int64
    public let name: String
    public let profilePath: String?
    public let character: String
    public let role: String
    public let order: Int

    public var id: Int64 { personId }
}

/// `GET /api/search/people?q=...` (Server v1.4.22) — companion to the now title-only
/// `/api/items` search (actor/cast matches were removed from that endpoint). Mirrors the
/// browser's `renderSearchPersonCard` (cards.js): id/tmdbId/name/profilePath, where
/// `profilePath` is a raw TMDB path fragment (e.g. "/abc123.jpg") built into a full URL
/// via the same `tmdbImageURL(_:size:)` helper the cast strip already uses.
public struct SearchPerson: Decodable, Identifiable, Hashable {
    public let id: Int64
    public let tmdbId: Int64
    public let name: String
    // ⚠ Server sendet `profilePath` mit `omitempty` (internal/model/types.go
    // Person.ProfilePath) — bei einer Person OHNE TMDB-Foto fehlt das Feld im
    // JSON komplett, es steht NICHT als "" oder null da. Ein Nicht-optionaler
    // String hätte in dem Fall den kompletten Array-Decode scheitern lassen
    // (der Aufrufer fängt das mit `try?` ab → leere Liste), sodass eine ganze
    // Suche 0 Schauspieler zeigte, sobald AUCH NUR EINER kein Foto hat — echter
    // Bug, User-Report 2026-09-20 (iOS/macOS: "Schauspieler kommen dort nicht
    // als Treffer", nachdem der Server-Fix schon lief und der Browser bereits
    // korrekt funktionierte).
    public let profilePath: String?
}

/// Bio-Daten + volle Filmografie einer Person (`GET /api/person/{tmdbId}`,
/// serverseitig aus TMDB `combined_credits` zusammengesetzt).
public struct PersonDetails: Decodable {
    public let tmdbId: Int64
    public let name: String
    public let biography: String?
    public let birthday: String?
    public let deathday: String?
    public let placeOfBirth: String?
    public let knownForDepartment: String?
    public let profilePath: String?
    public let filmography: [PersonCredit]
}

public struct PersonCredit: Decodable, Identifiable, Hashable {
    public let tmdbId: Int64
    public let mediaType: String   // "movie" | "tv"
    public let title: String
    public let year: Int?
    public let character: String?
    public let posterPath: String?
    public let popularity: Double?

    public var id: String { "\(mediaType):\(tmdbId)" }
}

// MARK: - Collections

public struct Collection: Decodable, Identifiable, Hashable {
    public let id: Int64
    public let tmdbId: Int64
    public let name: String
    public let posterPath: String?
    public let backdropPath: String?
    public let movieCount: Int
    public let partCount: Int?
    public let hiddenCount: Int?
    public let unreleasedCount: Int?
    public let fallbackMetaId: Int64?
    /// Ordner-Sammlung (Server ab 1.4.57): `kind == "folder"`, negative `id`, dazu
    /// `libraryId`/`folder`/`drilldown`. `movieCount` zählt dann Dateien. Solche Kacheln
    /// öffnen den Ordner in der Ordner-Ansicht statt der Film-Liste (`CollectionsView`).
    /// Alle optional — klassische TMDB-Sammlungen und ältere Server lassen die Felder weg.
    public let kind: String?
    public let libraryId: Int64?
    public let folder: String?
    public let drilldown: Bool?

    public var isFolderCollection: Bool { kind == "folder" }

    /// Mirrors the web app's `complete = movieCount >= partCount - hiddenCount` — unreleased
    /// parts don't count as "missing" (CLAUDE.md "Sammlungs-Komplett-Badge").
    public var isComplete: Bool {
        guard let partCount, partCount > 0 else { return false }
        return movieCount >= partCount - (hiddenCount ?? 0) - (unreleasedCount ?? 0)
    }
}

/// A single entry in a collection: either an owned movie (`item` populated) or a
/// placeholder for a part the library doesn't have (`item` nil).
public struct CollectionPart: Decodable, Identifiable {
    public let tmdbMovieId: Int64
    public let title: String
    public let releaseDate: String?
    public let posterPath: String?
    public let owned: Bool
    public let hidden: Bool
    public let item: Item?

    public var id: Int64 { tmdbMovieId }

    public init(tmdbMovieId: Int64, title: String, releaseDate: String?, posterPath: String?, owned: Bool, hidden: Bool, item: Item?) {
        self.tmdbMovieId = tmdbMovieId
        self.title = title
        self.releaseDate = releaseDate
        self.posterPath = posterPath
        self.owned = owned
        self.hidden = hidden
        self.item = item
    }
}

// MARK: - Playlists

public struct Playlist: Decodable, Identifiable, Hashable {
    public let id: Int64
    public let name: String
    public let itemCount: Int
    public let posterItemId: Int64?
    public let posterMetadataId: Int64?
    /// "video" | "music" — server trennt seit 2026-09-04 strikt (siehe
    /// CLAUDE.md "Playlists (per User)"), der Client hat das bisher nie
    /// dekodiert. Fehlt der Key (ältere Server-Antworten theoretisch), gilt
    /// "video" als Fallback.
    public let kind: String?
}

// MARK: - Folders

public struct FolderTile: Decodable, Identifiable, Hashable {
    public let name: String
    public let itemCount: Int
    public let thumbItemId: Int64
    public let metadataId: Int64?
    public let metadata: Metadata?
    public let drilldown: Bool
    /// MAX(added_at) aller Items in diesem Ordner (rekursiv). Server: `store.Folder.AddedAt`
    /// (`internal/store/sqlite.go`/`folder_nav.go`). Ermöglicht Sortierung von Ordner-/Show-
    /// Kacheln nach "Hinzugefügt" — der Browser sortiert Kacheln bisher immer nur alphabetisch.
    public let addedAt: String?
    /// Bilder-Bibliotheken (Server 1.6.12+, nur mit `?images=1`): Bilder in/unter diesem
    /// Ordner + Vorschaubild. Reine Bild-Ordner haben `itemCount` 0.
    public let imageCount: Int?
    public let thumbImageId: Int64?

    public var id: String { name }
    public var displayName: String { name.components(separatedBy: "/").last ?? name }

    /// Same formula as `Item.ratingLabel` — User-Report 2026-09-03 (Apple TV): Show-Kacheln
    /// in Serien-Bibliotheken zeigten weder Bewertung, Jahr noch Folgenanzahl, obwohl der
    /// Browser das schon immer tut (`grid.js renderFolderCard`: ★-Badge + "Jahr · N Episoden").
    public var ratingLabel: String? {
        guard let rating = metadata?.rating, rating > 0 else { return nil }
        return String(format: "★ %.1f", rating)
    }

    /// "2019 · 24 Episoden" (Jahr bekannt) oder nur "24 Episoden" — nil, wenn diese Kachel
    /// keine TMDB-Show-Metadata hat (generischer Ordner, z. B. in einer Privat-Bibliothek).
    public var episodeMetaLabel: String? {
        guard metadata != nil else { return nil }
        let episodes = "\(itemCount) Episode\(itemCount == 1 ? "" : "n")"
        if let year = metadata?.year, year > 0 {
            return "\(year) · \(episodes)"
        }
        return episodes
    }
}

// MARK: - Bilder (Bilder-Bibliotheken, Server 1.6.12+)

/// Bild einer Bilder-Bibliothek (`GET /api/libraries/{id}/images?folder=`).
public struct LibraryImage: Decodable, Identifiable, Hashable {
    public let id: Int64
    public let relPath: String
    public let title: String
    public let width: Int?
    public let height: Int?
    public let sizeBytes: Int64?
    public let addedAt: String?
}

// MARK: - Resume

public struct ResumePosition: Codable {
    public let positionSec: Double
}

// MARK: - Playback

public struct PlaybackResponse: Decodable {
    public let mode: String
    public let reason: String?
    public let item: Item
    public let url: String
    /// Alle Streams der Quelldatei (Video/Audio/Untertitel), wie der Server sie
    /// in `/api/playback/{id}` mitliefert — Browser-Pendant `info.streams`.
    /// Wird für die Tonspur-Auswahl bei Server-Transcode-Sessions gebraucht
    /// (dort entscheidet der Server per `&audio=<index>`-Query, es gibt keine
    /// lokale `AVMediaSelectionGroup` zum Umschalten).
    public let streams: [MediaStream]?
    /// User-Wunsch 2026-09-08 (tvOS): "kann man sich einblenden lassen, ob
    /// Direct Play oder Transcode läuft und in welcher Qualität" — der Server
    /// liefert das gewählte Profil (bei Transcode) + die komplette Profil-
    /// liste schon immer mit `/api/playback/{id}` mit (Browser nutzt dasselbe
    /// Feld für sein "Profil"-Label), war im Client bisher nur nie decodiert.
    public let profile: String?
    public let profiles: [PlaybackProfile]?
}

/// Ein Transcode-Qualitätsprofil (`internal/playback.Profile`, keine JSON-Tags
/// serverseitig → Feldnamen kommen 1:1 groß geschrieben an).
public struct PlaybackProfile: Decodable {
    public let id: String
    public let label: String
    public let maxHeight: Int
    public let videoKbps: Int
    public let audioKbps: Int

    enum CodingKeys: String, CodingKey {
        case id = "ID", label = "Label", maxHeight = "MaxHeight", videoKbps = "VideoKbps", audioKbps = "AudioKbps"
    }
}

/// Ein einzelner Stream aus `PlaybackResponse.streams` (`internal/model` `ItemStream`).
public struct MediaStream: Codable, Hashable {
    public let index: Int
    public let type: String          // "video" | "audio" | "subtitle"
    public let codec: String?
    public let language: String?     // ISO 639-2, z.B. "eng", "ger"
    public let title: String?
    public let channels: Int?        // nur Audio
    public let isDefault: Bool?
    public let isForced: Bool?       // nur Untertitel

    /// ISO-639-2-Code → deutscher Sprachname (kleine Tabelle, sonst Code groß).
    public var languageLabel: String {
        let c = (language ?? "").lowercased()
        let m: [String: String] = [
            "deu": "Deutsch", "ger": "Deutsch", "eng": "Englisch", "fra": "Französisch",
            "fre": "Französisch", "spa": "Spanisch", "ita": "Italienisch", "jpn": "Japanisch",
            "rus": "Russisch", "nld": "Niederländisch", "dut": "Niederländisch", "por": "Portugiesisch",
            "pol": "Polnisch", "tur": "Türkisch", "ces": "Tschechisch", "cze": "Tschechisch",
            "hun": "Ungarisch", "kor": "Koreanisch", "zho": "Chinesisch", "chi": "Chinesisch",
            "ara": "Arabisch", "swe": "Schwedisch", "dan": "Dänisch", "fin": "Finnisch",
            "nor": "Norwegisch", "ell": "Griechisch", "gre": "Griechisch", "heb": "Hebräisch",
            "hin": "Hindi", "ukr": "Ukrainisch", "ron": "Rumänisch", "rum": "Rumänisch",
        ]
        return m[c] ?? (c.isEmpty ? "Sprache unbekannt" : c.uppercased())
    }

    /// „Stereo" / „5.1" / „7.1" / „3ch" — leer wenn `channels` fehlt.
    public var channelsLabel: String {
        guard let n = channels, n > 0 else { return "" }
        switch n {
        case 1: return "Mono"
        case 2: return "Stereo"
        case 6: return "5.1"
        case 7: return "6.1"
        case 8: return "7.1"
        default: return "\(n)ch"
        }
    }

    /// Kompakte Beschriftung wie im Browser-Detail-Dialog:
    /// „Deutsch · Directors Cut · AC3 · 5.1 · Standard".
    public var detailLabel: String {
        var parts = [languageLabel]
        if let t = title, !t.isEmpty { parts.append(t) }
        if let c = codec, !c.isEmpty, c != "webvtt-ocr", c != "webvtt-generated" { parts.append(c.uppercased()) }
        let ch = channelsLabel
        if !ch.isEmpty { parts.append(ch) }
        if isDefault == true { parts.append("Standard") }
        if isForced == true { parts.append("Forced") }
        return parts.joined(separator: " · ")
    }

    /// Bild-basierte Untertitel-Codecs (PGS/VOBSUB/DVB) – der Server kann sie nicht nach
    /// WebVTT wandeln (`bitmapSubCodecs` in internal/api/subtitles.go, HTTP 415).
    private static let bitmapSubCodecs: Set<String> = [
        "hdmv_pgs_subtitle", "pgssub", "pgs", "dvd_subtitle", "dvdsub", "dvb_subtitle", "dvbsub",
    ]

    /// Einblendbarer Text-Untertitel: von uns erzeugte (📝 OCR / 🎤 KI), eingebettete
    /// Textspuren (SRT/ASS/…) und Untertitel-Dateien neben dem Video (Sidecar). Der Server
    /// liefert alle als WebVTT (`/api/subtitle/{id}/{index}.vtt`, wie der Browser-Player).
    /// Bild-Untertitel (PGS/VOBSUB) sind nicht darstellbar.
    public var isDisplayableGeneratedSub: Bool {
        guard let c = codec?.lowercased() else { return true }
        return !Self.bitmapSubCodecs.contains(c)
    }

    /// Als `PreferredSubtitle` für die Player-Vorwahl. nil bei Bild-Untertiteln.
    public var asPreferredSubtitle: PreferredSubtitle? {
        guard isDisplayableGeneratedSub else { return nil }
        let kind: String
        switch codec {
        case "webvtt-ocr": kind = "ocr"
        case "webvtt-generated": kind = "generated"
        default: kind = "embedded"
        }
        return PreferredSubtitle(streamIndex: index, kind: kind, language: language ?? "de")
    }
}

/// Untertitel-Vorwahl aus dem Detail-Dialog, an den Player durchgereicht.
public struct PreferredSubtitle: Equatable, Hashable {
    public let streamIndex: Int
    public let kind: String   // "ocr" | "generated" | "embedded"
    public let language: String
    public init(streamIndex: Int, kind: String, language: String) {
        self.streamIndex = streamIndex
        self.kind = kind
        self.language = language
    }
    /// Server-Pfad zur WebVTT-Datei.
    public func vttPath(itemID: Int64) -> String {
        switch kind {
        case "ocr": return "/api/ocr-subtitle/\(itemID)/\(language).vtt"
        case "generated": return "/api/generated-subtitle/\(itemID)/\(language).vtt"
        default: return "/api/subtitle/\(itemID)/\(streamIndex).vtt"
        }
    }
}

// MARK: - Home

public struct HomeSection: Decodable, Identifiable {
    public let library: Library
    public let continueItems: [Item]
    public let nextUp: [Item]
    public let recent: [Item]

    public var id: Int64 { library.id }

    enum CodingKeys: String, CodingKey {
        case library
        case continueItems = "continue"
        case nextUp
        case recent
    }
}

public struct HomeResponse: Decodable {
    public let sections: [HomeSection]
}

// MARK: - TV Seasons

public struct ShowCastMember: Decodable, Identifiable, Hashable {
    public let tmdbId: Int64
    public let name: String
    public let character: String?
    public let profilePath: String?

    public var id: Int64 { tmdbId }
}

public struct ShowOut: Decodable {
    public let title: String?
    public let overview: String?
    public let firstAirDate: String?
    public let status: String?
    public let rating: Double?
    public let posterPath: String?
    public let backdropPath: String?
    public let numberOfSeasons: Int?
    public let numberOfEpisodes: Int?
    public let cast: [ShowCastMember]?
}

public struct EpisodeOut: Decodable, Identifiable, Hashable {
    public let season: Int
    public let episode: Int
    public let title: String?
    public let overview: String?
    public let stillPath: String?
    public let owned: Bool
    public let watched: Bool
    public let itemId: Int64?
    // User-Anfrage 2026-08-19: "bei den Serienfolgen fehlen die Informationen in der
    // Kachel, wie gesehen, Auflösung [...] und auch die Dauer der Folge".
    public let width: Int?
    public let height: Int?
    public let durationSec: Double?
    /// Pfad der ersten Datei (Server ab 1.4.69, nur bei vorhandenen Folgen) — Quelle der
    /// Kommissar-Zeile in der Staffel-Ansicht. Ältere Server lassen das Feld weg.
    public let relPath: String?

    public var id: String { "\(season)-\(episode)" }

    /// Zwischenordner (Tatort: Kommissar), siehe `episodeGroupInfo(relPath:)`.
    public var episodeGroup: String? { episodeGroupInfo(relPath: relPath)?.name }
    public var episodeGroupFolder: String? { episodeGroupInfo(relPath: relPath)?.folder }

    /// Gleiche Bucket-Formel wie `Item.resolutionLabel`.
    public var resolutionLabel: String {
        guard let h = height, let w = width, h > 0 else { return "" }
        let effective = max(Double(h), Double(w) * 9.0 / 16.0)
        switch effective {
        case 2000...: return "4K"
        case 1000..<2000: return "1080p"
        case 700..<1000: return "720p"
        default: return "\(Int(effective))p"
        }
    }

    /// Gleiche Formatierung wie `Item.durationLabel`.
    public var durationLabel: String {
        let sec = Int((durationSec ?? 0).rounded())
        let h = sec / 3600
        let m = (sec % 3600) / 60
        let s = sec % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

public struct SeasonOut: Decodable, Identifiable, Hashable {
    public let seasonNumber: Int
    public let name: String?
    public let posterPath: String?
    public let episodes: [EpisodeOut]
    public let ownedCount: Int
    public let watchedCount: Int
    public let total: Int

    public var id: Int { seasonNumber }
}

/// `GET /api/playback/preferences` — Wiedergabe-Einstellungen des Kontos.
/// `nil` = Server hat das Feld nicht mitgeschickt (dann gilt der lokale Wert).
public struct PlaybackPreferences: Codable {
    public var autoplayNext: Bool?
}


/// `GET /api/items/{id}/next-episode` — nächste Folge derselben Serie.
/// Beide Felder kommen auch bei der letzten Folge (dann `next == nil`,
/// `nextTitle == ""`), siehe `GoldfishClient.fetchNextEpisode`.
public struct NextEpisodeResponse: Decodable {
    public let next: Item?
    /// TMDB-Folgentitel (Anzeigename). `next.title` wäre der Dateiname.
    public let nextTitle: String?
}


public struct SeasonsResponse: Decodable {
    public let showTmdbId: Int64
    public let show: ShowOut?
    public let seasons: [SeasonOut]
}


/// „Teil X von Y"-Hinweis auf der Film-Infoseite (Server ab 1.5.29,
/// `GET /api/items/{id}/collection`). `available == false`, wenn der Film zu keiner
/// Sammlung gehört; ausgeblendete und noch nicht erschienene Teile sind schon
/// herausgefiltert.
public struct ItemCollectionHint: Decodable {
    public struct Part: Decodable, Identifiable {
        public let tmdbMovieId: Int64
        public let title: String
        public let year: String?
        public let owned: Bool
        public let itemId: Int64?
        public let current: Bool
        public var id: Int64 { tmdbMovieId }
    }
    public let available: Bool
    public let collectionId: Int64?
    public let name: String?
    public let position: Int?
    public let total: Int?
    public let missing: Int?
    public let parts: [Part]?

    /// Nummern (1-basiert) der fehlenden Teile.
    public var missingNumbers: [Int] {
        (parts ?? []).enumerated().filter { !$0.element.owned }.map { $0.offset + 1 }
    }
}


// MARK: - Verwaltung (nur Administratoren)

public struct AdminRenameResult: Decodable {
    public let newBase: String?
}

public struct AdminMovePreview: Decodable {
    public let anyCrossDevice: Bool
}

public struct AdminSearchResult: Decodable, Identifiable, Hashable {
    public let tmdbType: String?
    public let id: Int64
    public let title: String?
    public let year: Int?
    public let overview: String?
}

public struct AdminScanStatus: Decodable {
    public let running: Bool
    public let batchActive: Bool?
    public let current: String?
    public let done: Int?
    public let total: Int?
    public let new: Int?
    public let removed: Int?
    public let lastError: String?

    public var isActive: Bool { running || (batchActive ?? false) }
}

public struct AdminLogEntry: Decodable, Identifiable, Hashable {
    public let id: Int64
    public let at: String?
    public let username: String?
    public let category: String?
    public let action: String?
    public let detail: String?
    public let device: String?
}

struct AdminLogResponse: Decodable {
    let entries: [AdminLogEntry]?
}
