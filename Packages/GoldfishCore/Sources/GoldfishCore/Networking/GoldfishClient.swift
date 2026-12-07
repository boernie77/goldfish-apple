import Foundation
import CryptoKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

public enum GoldfishError: Error, LocalizedError {
    case invalidURL
    case notConfigured
    case server(Int, String)
    case decoding(Error)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Ungültige Server-Adresse"
        case .notConfigured: return "Kein Server konfiguriert"
        case .server(let code, let msg): return msg.isEmpty ? "Server-Fehler \(code)" : msg
        case .decoding(let e): return "Antwort konnte nicht gelesen werden: \(e.localizedDescription)"
        }
    }
}

@MainActor
public final class GoldfishClient: ObservableObject {
    public static let shared = GoldfishClient()

    @Published public private(set) var baseURL: URL?
    @Published public private(set) var currentUsername: String?
    @Published public private(set) var isAdmin: Bool = false
    @Published public private(set) var isLoggedIn: Bool = false
    /// User-Anfrage 2026-08-19: "Kann ich offline den Benutzer wechseln?" — Konten, deren
    /// Session-Cookie einmal online erfolgreich gesetzt wurde, bleiben hier gelistet und
    /// lassen sich OHNE Netzwerk-Call zurückwechseln (`switchToRememberedAccount`).
    @Published public private(set) var rememberedAccounts: [RememberedAccount] = []

    private let session: URLSession
    private let decoder: JSONDecoder

    /// "Goldfish-Mac/209" / "Goldfish-iOS/189" / "Goldfish-TV/<build>" — siehe
    /// `X-Goldfish-Client`-Kommentar in `init()`. `CFBundleVersion` ist der
    /// vom jeweiligen `project.yml`-Target gepflegte Build-Zähler.
    private static let clientLabel: String = {
        #if os(macOS)
        let platform = "Mac"
        #elseif os(tvOS)
        let platform = "TV"
        #else
        let platform = "iOS"
        #endif
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
        return "Goldfish-\(platform)/\(build)"
    }()

    private init() {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = .shared
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        // Eigener Client-Header fürs Server-Aktivitätsprotokoll (User-Wunsch
        // 2026-09-11: "auf welchem Gerät etwas passiert ist") — der Default-
        // User-Agent von URLSession (CFNetwork/Darwin-Build) sieht auf Mac/
        // iOS/tvOS praktisch identisch aus, der Server kann daraus NICHT
        // verlässlich die Plattform ableiten (siehe `deviceLabel()` im
        // Server-Repo, Kommentar dort). `httpAdditionalHeaders` gilt für
        // JEDEN Request dieser Session automatisch — kein Anfassen der drei
        // einzelnen `perform*`-Helfer nötig.
        config.httpAdditionalHeaders = ["X-Goldfish-Client": Self.clientLabel]
        self.session = URLSession(configuration: config)
        self.decoder = JSONDecoder()

        if let saved = UserDefaults.standard.string(forKey: "goldfish.baseURL"), let url = URL(string: saved) {
            self.baseURL = url
        }
        self.currentUsername = UserDefaults.standard.string(forKey: "goldfish.username")
        self.isLoggedIn = self.currentUsername != nil
        self.rememberedAccounts = Self.loadRememberedAccountsList()
    }

    public func configure(serverURL: URL) {
        var url = serverURL
        if url.absoluteString.hasSuffix("/") {
            url = URL(string: String(url.absoluteString.dropLast()))!
        }
        self.baseURL = url
        UserDefaults.standard.set(url.absoluteString, forKey: "goldfish.baseURL")
    }

    // MARK: - URL building

    private func makeURL(_ path: String, query: [URLQueryItem] = []) throws -> URL {
        guard let base = baseURL else { throw GoldfishError.notConfigured }
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        comps.path = base.path + path
        if !query.isEmpty { comps.queryItems = query }
        guard let u = comps.url else { throw GoldfishError.invalidURL }
        return u
    }

    /// Public URL builder for asset endpoints (posters, streaming) consumed directly by SwiftUI/AVKit.
    public func assetURL(_ path: String) -> URL? {
        guard let base = baseURL else { return nil }
        return base.appendingPathComponent(path)
    }

    // Root Cause 2026-09-04 (App-Review-Aufnahme: grauer "Wiedergabe nicht möglich"-Screen,
    // Simulator-Log zeigte den Stream-Request mit "received response, status 401"):
    // `AVPlayer(url:)` schickt das HttpOnly-`goldfish_session`-Cookie NICHT zuverlässig mit
    // seinem eigenen Resource-Loader-Request mit (AVFoundations Netzwerk-Stack teilt sich
    // `HTTPCookieStorage.shared` anders als eine normale `URLSession`-Anfrage) — betraf sowohl
    // tvOS als auch den iOS-Simulator, war vorher durch die kaputte IPv6-Route auf tvOS
    // verdeckt. Der Server unterstützt genau für diesen Fall (Chromecast/FireTV/AVPlayer)
    // bereits einen `?session=<token>`-Query-Param-Fallback (`internal/api/auth.go
    // resolveSessionToken`) — dieser Client hat ihn nie genutzt. Fix: an jede über diese
    // Funktion aufgelöste Stream-URL den Token aus dem Cookie zusätzlich als Query-Param
    // anhängen. Einziger Aufrufer dieser Funktion ist `PlayerView` (Stream-/Transcode-Restart-
    // URLs), Poster/Thumbnails laufen über andere Funktionen und normale `URLSession`-Requests,
    // die das Cookie bereits korrekt mitschicken.
    public func resolvedURL(forServerPath path: String) -> URL? {
        guard let base = baseURL else { return nil }
        let resolved: URL?
        if path.hasPrefix("http://") || path.hasPrefix("https://") {
            resolved = URL(string: path)
        } else {
            var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)!
            // path already contains its own query string (e.g. "/api/transcode/1/index.m3u8?profile=...")
            if let sepIdx = path.firstIndex(of: "?") {
                comps.path = base.path + String(path[path.startIndex..<sepIdx])
                comps.query = String(path[path.index(after: sepIdx)...])
            } else {
                comps.path = base.path + path
            }
            resolved = comps.url
        }
        guard let resolved else { return nil }
        guard let token = sessionToken else { return resolved }
        var comps = URLComponents(url: resolved, resolvingAgainstBaseURL: false)!
        var items = comps.queryItems ?? []
        items.append(URLQueryItem(name: "session", value: token))
        comps.queryItems = items
        return comps.url ?? resolved
    }

    private var sessionToken: String? {
        guard let base = baseURL else { return nil }
        return HTTPCookieStorage.shared.cookies(for: base)?.first(where: { $0.name == "goldfish_session" })?.value
    }

    // MARK: - Generic request helpers

    private func perform<T: Decodable>(_ path: String, method: String = "GET", query: [URLQueryItem] = [], jsonBody: Data? = nil, timeout: TimeInterval? = nil) async throws -> T {
        try await performWithResponse(path, method: method, query: query, jsonBody: jsonBody, timeout: timeout).0
    }

    /// Wie `perform(_:...)`, gibt aber zusätzlich die rohe `HTTPURLResponse` zurück — für
    /// Endpoints, die neben dem JSON-Body noch Informationen in Response-Headern liefern
    /// (z.B. `X-Fuzzy-Extra-Count` bei `/api/items`, siehe `fetchItems(searchMode:)`).
    private func performWithResponse<T: Decodable>(_ path: String, method: String = "GET", query: [URLQueryItem] = [], jsonBody: Data? = nil, timeout: TimeInterval? = nil) async throws -> (T, HTTPURLResponse) {
        var req = URLRequest(url: try makeURL(path, query: query))
        req.httpMethod = method
        if let timeout { req.timeoutInterval = timeout }
        if let jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = jsonBody
        }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw GoldfishError.server(0, "Keine Antwort vom Server")
        }
        guard (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw GoldfishError.server(http.statusCode, msg)
        }
        if data.isEmpty {
            // Endpoints like 204 No Content decode into Void-ish callers; avoid crashing here.
            if T.self == EmptyResponse.self {
                return (EmptyResponse() as! T, http)
            }
        }
        do {
            return (try decoder.decode(T.self, from: data), http)
        } catch {
            throw GoldfishError.decoding(error)
        }
    }

    /// Raw response bytes without decoding — for endpoints whose JSON shape varies by server
    /// state (see `fetchCollectionParts`'s parts-vs-plain-items fallback).
    private func performRaw(_ path: String, query: [URLQueryItem] = []) async throws -> Data {
        let req = URLRequest(url: try makeURL(path, query: query))
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw GoldfishError.server(0, "Keine Antwort vom Server")
        }
        guard (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw GoldfishError.server(http.statusCode, msg)
        }
        return data
    }

    /// Roher Text einer Server-Ressource (authentifiziert) — z.B. eine
    /// WebVTT-Untertitel-Datei für den Player-Overlay.
    public func fetchText(serverPath: String) async throws -> String {
        let data = try await performRaw(serverPath)
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func performVoid(_ path: String, method: String = "PUT", query: [URLQueryItem] = [], jsonBody: Data? = nil) async throws {
        var req = URLRequest(url: try makeURL(path, query: query))
        req.httpMethod = method
        if let jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = jsonBody
        }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw GoldfishError.server(0, "Keine Antwort vom Server")
        }
        guard (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw GoldfishError.server(http.statusCode, msg)
        }
    }

    // MARK: - Auth

    public func authStatus() async throws -> AuthStatus {
        try await perform("/api/auth/status")
    }

    /// Reconciles local login state with what the server actually knows (e.g. an expired cookie).
    public func applySessionStatus(_ status: AuthStatus) {
        if status.loggedIn {
            currentUsername = status.username
            isAdmin = status.isAdmin
            isLoggedIn = true
            if let username = status.username {
                UserDefaults.standard.set(username, forKey: "goldfish.username")
                // Kein rememberCurrentSession hier: dieser Pfad deckt auch OIDC-Logins ab, für
                // die es kein Goldfish-eigenes Passwort gibt, gegen das offline verifiziert
                // werden könnte — Offline-Kontowechsel bleibt bewusst auf Passwort-Logins
                // beschränkt (siehe login()).
            }
        } else {
            currentUsername = nil
            isAdmin = false
            isLoggedIn = false
            UserDefaults.standard.removeObject(forKey: "goldfish.username")
        }
    }

    public func login(username: String, password: String) async throws {
        let body = try JSONEncoder().encode(["username": username, "password": password])
        let resp: LoginResponse = try await perform("/api/auth/login", method: "POST", jsonBody: body)
        currentUsername = resp.username
        isAdmin = resp.isAdmin
        isLoggedIn = true
        UserDefaults.standard.set(resp.username, forKey: "goldfish.username")
        rememberCurrentSession(username: resp.username, isAdmin: resp.isAdmin, password: password)
    }

    /// True wenn `error` daran scheiterte, den Server überhaupt zu erreichen (kein Internet,
    /// DNS, Timeout, …) — im Unterschied zu einem Server-seitigen Ablehnen (401 falsches
    /// Passwort). `LoginView` nutzt das, um NUR bei echten Verbindungsproblemen den
    /// Offline-Fallback zu versuchen, nicht bei einem simplen Tippfehler im Passwort.
    public static func isConnectivityError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost,
             .cannotFindHost, .timedOut, .dnsLookupFailed, .internationalRoamingOff,
             .dataNotAllowed:
            return true
        default:
            return false
        }
    }

    /// True wenn der Server MIT einer Antwort abgelehnt hat, weil die Session
    /// ungültig ist (401 "nicht angemeldet" / "Session abgelaufen") — im
    /// Unterschied zu einem reinen Verbindungsproblem (`isConnectivityError`).
    /// Ein 401 beweist, dass der Server erreichbar ist — die App darf das NICHT
    /// als "offline" behandeln, sondern muss zurück auf den Login.
    public static func isAuthError(_ error: Error) -> Bool {
        if case GoldfishError.server(401, _) = error { return true }
        return false
    }

    /// Aufrufen, wenn ein normaler API-Request 401 liefert, obwohl der Server
    /// erreichbar ist: der lokal gemerkte Login ist tot. Lokalen Zustand +
    /// Cookies für diesen Host wegräumen, damit `RootView` den Login-Screen
    /// zeigt statt endlos weiter 401 zu kassieren. War der eigentliche Grund
    /// für "offline → online → Bibliotheken kommen nicht wieder, Fehler
    /// Session abgelaufen": nichts hat diesen Zustand je aufgelöst.
    public func markSessionInvalid() {
        currentUsername = nil
        isAdmin = false
        isLoggedIn = false
        UserDefaults.standard.removeObject(forKey: "goldfish.username")
        if let base = baseURL, let cookies = HTTPCookieStorage.shared.cookies(for: base) {
            cookies.forEach { HTTPCookieStorage.shared.deleteCookie($0) }
        }
    }

    // MARK: - Gemerkte Konten (Offline-Benutzerwechsel)

    public struct RememberedAccount: Codable, Identifiable, Equatable {
        public let username: String
        public let isAdmin: Bool
        public var id: String { username }
    }

    private static let rememberedAccountsKey = "goldfish.rememberedAccounts"

    private static func loadRememberedAccountsList() -> [RememberedAccount] {
        guard let data = UserDefaults.standard.data(forKey: rememberedAccountsKey),
              let list = try? JSONDecoder().decode([RememberedAccount].self, from: data) else { return [] }
        return list
    }

    private func saveRememberedAccountsList(_ list: [RememberedAccount]) {
        rememberedAccounts = list
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: Self.rememberedAccountsKey)
        }
    }

    /// Keychain-Einträge sind pro Server gescoped (Host im Key) — dieselbe Kombination aus
    /// Username kann auf zwei verschiedenen Goldfish-Servern völlig unterschiedliche Accounts
    /// meinen.
    private func keychainKey(for username: String) -> String {
        "\(baseURL?.host ?? "_")|\(username)"
    }

    /// Läuft nach jedem erfolgreichen PASSWORT-Login (nicht OIDC — da gibt es kein
    /// Goldfish-eigenes Passwort zu prüfen) — sichert die Session-Cookies UND einen lokalen
    /// Passwort-Verifier (gesalzener SHA256-Hash, NICHT das Klartext-Passwort), damit dieses
    /// Konto später per Passwort-Eingabe offline freigeschaltet werden kann. User-Anfrage
    /// 2026-08-19: "Mit Passwortabfrage wäre mir aber lieber" — ein reiner Klick-Wechsel ohne
    /// erneute Passworteingabe wäre auf dem gemeinsam genutzten Familien-Mac keine echte
    /// Zugriffskontrolle zwischen den Konten gewesen.
    private func rememberCurrentSession(username: String, isAdmin: Bool, password: String) {
        guard let base = baseURL, let cookies = HTTPCookieStorage.shared.cookies(for: base), !cookies.isEmpty else { return }
        guard let cookieData = try? NSKeyedArchiver.archivedData(withRootObject: cookies, requiringSecureCoding: true) else { return }
        KeychainHelper.set(cookieData, forKey: keychainKey(for: username))

        let salt = (KeychainHelper.get(forKey: verifierKey(for: username)).flatMap { try? JSONDecoder().decode(PasswordVerifier.self, from: $0) }?.salt)
            ?? UUID().uuidString
        let verifier = PasswordVerifier(salt: salt, hash: Self.hash(password: password, salt: salt), savedAt: Date())
        if let verifierData = try? JSONEncoder().encode(verifier) {
            KeychainHelper.set(verifierData, forKey: verifierKey(for: username))
        }

        var list = Self.loadRememberedAccountsList().filter { $0.username != username }
        list.append(RememberedAccount(username: username, isAdmin: isAdmin))
        saveRememberedAccountsList(list)
    }

    private struct PasswordVerifier: Codable {
        let salt: String
        let hash: String
        let savedAt: Date
    }

    private func verifierKey(for username: String) -> String { keychainKey(for: username) + "|pw" }

    private static func hash(password: String, salt: String) -> String {
        let digest = SHA256.hash(data: Data((salt + password).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Wie lange eine offline verifizierte Anmeldung gültig bleibt, bevor zwingend wieder ein
    /// echter Online-Login nötig ist — User-Anfrage: "zumindest immer für 14 Tage. Spätestens
    /// dann muss man wieder online gehen". Jeder erfolgreiche ONLINE-Login (siehe `login()`)
    /// setzt die 14 Tage neu, weil `rememberCurrentSession` `savedAt` dabei immer neu schreibt.
    private static let offlineGracePeriod: TimeInterval = 14 * 24 * 60 * 60

    public enum OfflineLoginResult {
        case success
        case wrongPassword
        case noRememberedSession
        case sessionExpired
    }

    /// User-Anfrage 2026-08-19: "Kann ich offline den Benutzer wechseln?" — prüft das
    /// eingegebene Passwort gegen den lokal gespeicherten Verifier (kein Netzwerk-Call) und
    /// stellt bei Erfolg die gemerkten Session-Cookies wieder her. `LoginView` ruft das NUR
    /// auf, wenn der normale Online-Login zuvor an einem echten Verbindungsproblem gescheitert
    /// ist (siehe `isConnectivityError`), nicht bei jedem beliebigen Fehler.
    public func loginOffline(username: String, password: String) -> OfflineLoginResult {
        guard let verifierData = KeychainHelper.get(forKey: verifierKey(for: username)),
              let verifier = try? JSONDecoder().decode(PasswordVerifier.self, from: verifierData) else {
            return .noRememberedSession
        }
        guard Self.hash(password: password, salt: verifier.salt) == verifier.hash else {
            return .wrongPassword
        }
        guard Date().timeIntervalSince(verifier.savedAt) <= Self.offlineGracePeriod else {
            return .sessionExpired
        }
        guard switchToRememberedAccount(username: username) else { return .noRememberedSession }
        return .success
    }

    private func switchToRememberedAccount(username: String) -> Bool {
        guard let base = baseURL,
              let data = KeychainHelper.get(forKey: keychainKey(for: username)),
              let cookies = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [NSArray.self, HTTPCookie.self], from: data) as? [HTTPCookie] else {
            return false
        }
        // Erst alle aktuell für diesen Host gesetzten Cookies entfernen — sonst könnte ein
        // Cookie des VORHERIGEN Kontos neben den neuen stehen bleiben.
        if let existing = HTTPCookieStorage.shared.cookies(for: base) {
            for c in existing { HTTPCookieStorage.shared.deleteCookie(c) }
        }
        for cookie in cookies { HTTPCookieStorage.shared.setCookie(cookie) }
        let remembered = rememberedAccounts.first { $0.username == username }
        currentUsername = username
        isAdmin = remembered?.isAdmin ?? false
        isLoggedIn = true
        UserDefaults.standard.set(username, forKey: "goldfish.username")
        return true
    }

    public func forgetRememberedAccount(username: String) {
        KeychainHelper.delete(forKey: keychainKey(for: username))
        KeychainHelper.delete(forKey: verifierKey(for: username))
        saveRememberedAccountsList(rememberedAccounts.filter { $0.username != username })
    }

    /// URL to open in a web view to start the Authentik SSO flow. The server handles the
    /// entire OAuth2/PKCE exchange itself and sets the session cookie on success.
    public var oidcLoginURL: URL? {
        assetURL("/api/auth/oidc/login")
    }

    public func logout() async {
        _ = try? await performVoid("/api/auth/logout", method: "POST")
        currentUsername = nil
        isAdmin = false
        isLoggedIn = false
        UserDefaults.standard.removeObject(forKey: "goldfish.username")
        if let base = baseURL, let cookies = HTTPCookieStorage.shared.cookies(for: base) {
            cookies.forEach { HTTPCookieStorage.shared.deleteCookie($0) }
        }
    }

    // MARK: - Libraries

    public func fetchLibraries() async throws -> [Library] {
        try await perform("/api/libraries")
    }

    /// Pollt den Fortschritt der server-seitigen Formatanpassung (`?compat=1`).
    /// Stößt sie serverseitig an, falls nötig und noch nicht laufend/gecacht —
    /// der Client muss also nur wiederholt aufrufen, bis `state == "ready"`.
    /// `profile` MUSS identisch zu dem sein, das `downloadFileURL` für denselben
    /// Download übergeben hat — sonst prüft dieser Call einen anderen
    /// Server-Cache-Pfad als der eigentliche Download gleich anfordert.
    public func compatDownloadStatus(itemId: Int64, profile: String? = nil) async throws -> CompatPrep {
        var query: [URLQueryItem] = []
        if let profile, profile != "orig" {
            query.append(URLQueryItem(name: "profile", value: profile))
        }
        return try await perform("/api/download/\(itemId)/compat-status", query: query)
    }

    public func fetchHome() async throws -> HomeResponse {
        try await perform("/api/home")
    }

    // MARK: - Items

    /// `searchMode: "fuzzy"` (Server seit FTS5-Umstellung, `?searchMode=fuzzy`) erweitert eine
    /// Suche um Präfix-Treffer (Wortanfang-Fragmente), die die neue FTS5-Volltextsuche sonst
    /// NICHT mehr findet (nur noch ganze Wörter, anders als das alte LIKE-basierte Verhalten,
    /// das auch Teilwort-Treffer wie "haus" → "Bauhaus" lieferte). Der Server liefert bei einer
    /// Suchanfrage zusätzlich den Response-Header `X-Fuzzy-Extra-Count` — die Anzahl weiterer,
    /// nur per Fuzzy-Modus auffindbarer Treffer über das bereits gelieferte Ergebnis hinaus.
    /// Rückgabe deshalb als Tupel statt reinem `[Item]`, damit `SearchTabView` einen "N weitere
    /// Treffer"-Button anzeigen kann, ohne den Fuzzy-Modus ungefragt sofort mit auszuliefern.
    @discardableResult
    public func fetchItems(
        libraryId: Int64? = nil,
        folder: String? = nil,
        search: String? = nil,
        genreSearch: String? = nil,
        sort: ItemSort? = nil,
        ascending: Bool? = nil,
        watched: WatchedFilter? = nil,
        favoritesOnly: Bool = false,
        buckets: [String] = [],
        personId: Int64? = nil,
        searchMode: String? = nil
    ) async throws -> (items: [Item], fuzzyExtraCount: Int) {
        var query: [URLQueryItem] = []
        if let libraryId { query.append(URLQueryItem(name: "libraryId", value: String(libraryId))) }
        if let folder { query.append(URLQueryItem(name: "folder", value: folder)) }
        if let search, !search.isEmpty { query.append(URLQueryItem(name: "search", value: search)) }
        // Server ab 1.5.12: Genre-Sektion der Suche (Wortanfang eines TMDB-Genres), getrennt
        // von der Titelsuche — wird in der App unter eigener Überschrift angezeigt.
        if let genreSearch, !genreSearch.isEmpty { query.append(URLQueryItem(name: "genreSearch", value: genreSearch)) }
        if let sort, sort != .title { query.append(URLQueryItem(name: "sort", value: sort.rawValue)) }
        if let ascending { query.append(URLQueryItem(name: "dir", value: ascending ? "asc" : "desc")) }
        if let watched, watched != .all { query.append(URLQueryItem(name: "watched", value: watched.rawValue)) }
        // Server: `favorite=yes` (internal/api/items.go, ItemFilter.Favorite) — User-Anfrage
        // 2026-08-19: "der Filter Favoriten fehlt", war bisher nirgends im Mac/iOS-Client
        // verdrahtet trotz vorhandener Server-Unterstützung.
        if favoritesOnly { query.append(URLQueryItem(name: "favorite", value: "yes")) }
        for bucket in buckets { query.append(URLQueryItem(name: "bucket", value: bucket)) }
        if let personId { query.append(URLQueryItem(name: "personId", value: String(personId))) }
        if let searchMode { query.append(URLQueryItem(name: "searchMode", value: searchMode)) }
        let (items, http): ([Item], HTTPURLResponse) = try await performWithResponse("/api/items", query: query)
        let fuzzyExtraCount = http.value(forHTTPHeaderField: "X-Fuzzy-Extra-Count").flatMap(Int.init) ?? 0
        return (items, fuzzyExtraCount)
    }

    /// `folderSelections` scopes shuffle to one or more libraries/subfolders at once
    /// (User-Anfrage 2026-08-19: "Zufällig Abspielen" auf eine Auswahl von Bibliotheken UND
    /// Unterordnern beschränkbar, analog zum Browser-🎯-Dialog). The server already supports
    /// repeated `folderSel=<libId>:<relPath>` query params (CLAUDE.md "Ordner-Scoping für
    /// Shuffle" / `ItemFilter.Folders`) — no server change needed. `libraryId`/`libraryIds`
    /// stay for the PER-LIBRARY shuffle inside `ItemGridView`, unrelated to the global scope.
    public func randomItem(libraryId: Int64? = nil, libraryIds: [Int64]? = nil, folderSelections: [ShuffleFolderSelection]? = nil, folder: String? = nil, search: String? = nil, playlistId: String? = nil) async throws -> Item {
        var query: [URLQueryItem] = []
        // "any" = zufällig aus irgendeiner Video-Playlist (Playlist-Übersicht, Server ab 1.5.x; ab 1.6.35 nur Video-Playlists).
        if let playlistId { query.append(URLQueryItem(name: "playlistId", value: playlistId)) }
        if let folderSelections, !folderSelections.isEmpty {
            for sel in folderSelections {
                query.append(URLQueryItem(name: "folderSel", value: "\(sel.libraryId):\(sel.folder)"))
            }
        } else if let libraryIds, !libraryIds.isEmpty {
            for id in libraryIds { query.append(URLQueryItem(name: "libraryId", value: String(id))) }
        } else if let libraryId {
            query.append(URLQueryItem(name: "libraryId", value: String(libraryId)))
        }
        if let folder { query.append(URLQueryItem(name: "folder", value: folder)) }
        if let search, !search.isEmpty { query.append(URLQueryItem(name: "search", value: search)) }
        return try await perform("/api/items/random", query: query)
    }

    public func fetchItem(id: Int64) async throws -> Item {
        try await perform("/api/items/\(id)")
    }

    /// „Teil X von Y"-Hinweis eines Films (Server ab 1.5.29). `nil` bei Filmen ohne
    /// Sammlung, älteren Servern (404) oder Fehlern — die Zeile bleibt dann einfach weg.
    public func fetchItemCollection(itemId: Int64) async -> ItemCollectionHint? {
        guard let hint: ItemCollectionHint = try? await perform("/api/items/\(itemId)/collection"),
              hint.available else { return nil }
        return hint
    }

    /// All sibling files sharing the same `metadataId` as `itemId` (including `itemId`
    /// itself) — powers the "Varianten"-Picker in `ItemDetailView`.
    public func fetchVariants(itemId: Int64) async throws -> [Item] {
        try await perform("/api/items/\(itemId)/variants")
    }

    // MARK: - Wiedergabe-Einstellungen (pro Konto)

    /// `GET /api/playback/preferences` (Server seit v1.4.13) →
    /// `{"autoplayNext": bool}`.
    ///
    /// Die Einstellung hängt am KONTO, nicht am Gerät: sie gilt damit auch in
    /// Browser, Android-, Fire-TV- und Linux-App. Lokal wird sie zusätzlich als
    /// Kopie abgelegt (`AutoPlayNextEpisodeSetting`), damit das Folgen-Ende im
    /// Player ohne Netz-Abruf entscheiden kann.
    public func fetchPlaybackPreferences() async throws -> PlaybackPreferences {
        try await perform("/api/playback/preferences")
    }

    /// `PUT /api/playback/preferences` — Teil-Update, derzeit nur
    /// `autoplayNext`. Serverseitig pro Konto gespeichert.
    public func setPlaybackPreferences(autoplayNext: Bool) async throws {
        let body = try JSONEncoder().encode(["autoplayNext": autoplayNext])
        try await performVoid("/api/playback/preferences", method: "PUT", jsonBody: body)
    }

    /// `GET /api/items/{id}/next-episode` (Server seit v1.4.13) — die nächste
    /// Folge DERSELBEN Serie, wie der SERVER sie bestimmt: Ordnung
    /// (Staffel, Folge) über `metadata.parent_id`, Doppelfolgen
    /// (`items.episode_end`) als Block, Auflösungsvarianten zusammengefasst,
    /// Bibliotheks-ACL und Altersfreigabe des angemeldeten Kontos bereits
    /// angewandt.
    ///
    /// `next == nil` ist ein NORMALFALL (letzte Folge der Serie bzw. kein
    /// Serien-Item) — der Server antwortet dann 200 mit `next: null`, nicht mit
    /// 404, damit kein Client das Serienende als Fehler behandeln muss.
    ///
    /// `nextTitle` ist der TMDB-Folgentitel als Anzeigename; `next.title` ist
    /// der Dateiname bzw. der daraus geparste Name.
    public func fetchNextEpisode(itemId: Int64) async throws -> NextEpisodeResponse {
        try await perform("/api/items/\(itemId)/next-episode")
    }

    public func fetchSeasons(libraryId: Int64, folder: String) async throws -> SeasonsResponse {
        try await perform("/api/libraries/\(libraryId)/seasons", query: [URLQueryItem(name: "folder", value: folder)])
    }

    public func fetchCast(metadataId: Int64) async throws -> [CastMember] {
        try await perform("/api/metadata/\(metadataId)/cast")
    }

    /// `GET /api/search/people?q=...` (Server v1.4.22) — the "aufgegliederte
    /// Trefferanzeige" split search: `/api/items?search=` now matches ONLY the title
    /// (cast/actor matches were removed there), this new endpoint is the companion that
    /// returns actor hits separately, exactly mirroring the browser's split search-result
    /// row (`cards.js appendSearchResultCards`/`renderSearchPersonCard`). `libraryId`/
    /// `folder` scope it identically to `/api/items`'s own search scope. The server
    /// returns `[]` for a query under 3 characters — guarded here too, to skip an
    /// avoidable round trip on every keystroke of a short term.
    public func searchPeople(query: String, libraryId: Int64? = nil, folder: String? = nil) async throws -> [SearchPerson] {
        guard query.trimmingCharacters(in: .whitespaces).count >= 3 else { return [] }
        var q: [URLQueryItem] = [URLQueryItem(name: "q", value: query)]
        if let libraryId { q.append(URLQueryItem(name: "libraryId", value: String(libraryId))) }
        if let folder { q.append(URLQueryItem(name: "folder", value: folder)) }
        return try await perform("/api/search/people", query: q)
    }

    /// Nur für Filme (`tmdb_type=movie`) — der Server antwortet mit 404, wenn kein
    /// öffentlicher YouTube-Trailer gefunden wurde (Normalfall bei den meisten
    /// Filmen), das ist hier ein regulärer `throw`, kein Sonderfall.
    public func fetchTrailer(metadataId: Int64) async throws -> TrailerInfo {
        try await perform("/api/metadata/\(metadataId)/trailer")
    }

    /// Server lädt den Trailer per yt-dlp herunter/muxt ihn (kein WebKit auf
    /// tvOS nötig, siehe CLAUDE.md "Trailer") und liefert eine RELATIVE URL
    /// zur fertigen Datei (`/api/trailer-file/{key}`) — gegen `baseURL`
    /// aufgelöst, damit sie direkt an `AVPlayer` gegeben werden kann. Kann
    /// fehlschlagen (502), wenn der Download gerade nicht klappt — Aufrufer
    /// sollte dann auf ein externes Öffnen zurückfallen, nicht hart scheitern.
    public func fetchTrailerStreamURL(metadataId: Int64) async throws -> URL {
        struct Response: Decodable { let url: String }
        let resp: Response = try await perform("/api/metadata/\(metadataId)/trailer-stream")
        guard let url = URL(string: resp.url, relativeTo: baseURL)?.absoluteURL else {
            throw URLError(.badURL)
        }
        return url
    }

    /// Bio-Daten + volle Filmografie einer Person (live von TMDB, serverseitig
    /// gecacht). Gegenstück zum Browser `GET /api/person/{tmdbId}`.
    public func fetchPersonDetails(tmdbId: Int64) async throws -> PersonDetails {
        try await perform("/api/person/\(tmdbId)")
    }

    // MARK: - Musik

    /// Album-Kachel-Übersicht einer Musik-Bibliothek — Client-Pendant zum
    /// Browser `views.js renderAlbumTiles`, holt `GET
    /// /api/libraries/{id}/albums` statt der generischen `/api/items`-Route.
    /// `genres`: mehrfacher `genre=`-Query-Param (Server: `ListMusicAlbumsFiltered`,
    /// OR-verknüpft), leer = kein Filter.
    public func fetchAlbums(libraryId: Int64, genres: [String] = []) async throws -> [MusicAlbum] {
        let query = genres.map { URLQueryItem(name: "genre", value: $0) }
        return try await perform("/api/libraries/\(libraryId)/albums", query: query)
    }

    /// `GET /api/libraries/{id}/genres` — Trefferliste für den Genre-Filter,
    /// bei `kind=music` aus `items.genre` (Tag-Wert) gespeist.
    public func fetchGenres(libraryId: Int64) async throws -> [String] {
        struct Response: Decodable { let genres: [String] }
        let resp: Response = try await perform("/api/libraries/\(libraryId)/genres")
        return resp.genres
    }

    public func fetchAlbum(id: Int64) async throws -> AlbumDetail {
        try await perform("/api/albums/\(id)")
    }

    public func setAlbumFavorite(albumId: Int64, favorite: Bool) async throws {
        let body = try JSONEncoder().encode(["favorite": favorite])
        try await performVoid("/api/albums/\(albumId)/favorite", method: "PUT", jsonBody: body)
    }

    /// `GET /api/poster/album/{id}` — liefert bei fehlendem Cover einen
    /// Redirect auf `/placeholder.svg` (Server: `getAlbumCover`), normale
    /// `URLSession`-Requests (inkl. `AsyncImage`/`PosterImage`) folgen dem
    /// automatisch.
    public func albumCoverURL(albumId: Int64) -> URL? {
        assetURL("/api/poster/album/\(albumId)")
    }

    /// Ermittler-Katalog eines Serien-Ordners (Server ab 1.4.65, bisher nur Tatort):
    /// `folder=<Serie>` → Team-Übersicht (`groups`), `folder=<Serie>/<Kommissar>` → fehlende
    /// Folgen dieses Ordners, `folder=<Serie>&team=<Team>` → fehlende Folgen genau dieses Teams.
    public func fetchCatalog(libraryId: Int64, folder: String, team: String? = nil) async throws -> CatalogResponse {
        var query = [URLQueryItem(name: "folder", value: folder)]
        if let team, !team.isEmpty { query.append(URLQueryItem(name: "team", value: team)) }
        return try await perform("/api/libraries/\(libraryId)/catalog", query: query)
    }

    public func fetchFolders(libraryId: Int64, parent: String? = nil, images: Bool = false) async throws -> [FolderTile] {
        var query: [URLQueryItem] = []
        if let parent, !parent.isEmpty { query.append(URLQueryItem(name: "parent", value: parent)) }
        // Bilder-Bibliotheken: reine Bild-Ordner + imageCount mitliefern (Server 1.6.12+).
        if images { query.append(URLQueryItem(name: "images", value: "1")) }
        return try await perform("/api/libraries/\(libraryId)/folders", query: query)
    }

    /// Bilder, die DIREKT in `folder` liegen (nil/"" = Wurzel).
    public func fetchLibraryImages(libraryId: Int64, folder: String?) async throws -> [LibraryImage] {
        try await perform("/api/libraries/\(libraryId)/images",
                          query: [URLQueryItem(name: "folder", value: folder ?? "")])
    }

    public func imageThumbURL(imageId: Int64) -> URL? { assetURL("/api/images/\(imageId)/thumb") }
    public func imageFileURL(imageId: Int64) -> URL? { assetURL("/api/images/\(imageId)/file") }

    // MARK: - Resume

    public func getResume(itemId: Int64) async throws -> Double {
        let resp: ResumePosition = try await perform("/api/items/\(itemId)/resume")
        return resp.positionSec
    }

    public func setResume(itemId: Int64, positionSec: Double) async throws {
        let body = try JSONEncoder().encode(ResumePosition(positionSec: positionSec))
        try await performVoid("/api/items/\(itemId)/resume", method: "PUT", jsonBody: body)
    }

    // MARK: - Watched / Favorite

    public func setWatched(itemId: Int64, watched: Bool) async throws {
        let body = try JSONEncoder().encode(["watched": watched])
        try await performVoid("/api/items/\(itemId)/watched", method: "PUT", jsonBody: body)
    }

    public func setFavorite(itemId: Int64, favorite: Bool) async throws {
        let body = try JSONEncoder().encode(["favorite": favorite])
        try await performVoid("/api/items/\(itemId)/favorite", method: "PUT", jsonBody: body)
    }

    // MARK: - Verwaltung (nur Administratoren; der Server prüft es selbst)

    /// Datei nach dem Namensschema aus der TMDB-Zuordnung umbenennen.
    public func adminRenameItem(itemId: Int64) async throws -> AdminRenameResult {
        try await perform("/api/items/\(itemId)/rename", method: "POST")
    }

    public func adminMovePreview(itemId: Int64, targetFolder: String, targetLibraryId: Int64) async throws -> AdminMovePreview {
        struct Body: Encodable { let ids: [Int64]; let targetFolder: String; let targetLibraryId: Int64 }
        let body = try JSONEncoder().encode(Body(ids: [itemId], targetFolder: targetFolder, targetLibraryId: targetLibraryId))
        return try await perform("/api/items/move-preview", method: "POST", jsonBody: body)
    }

    public func adminMoveItem(itemId: Int64, targetFolder: String, targetLibraryId: Int64, allowCrossDevice: Bool) async throws {
        struct Body: Encodable { let targetFolder: String; let targetLibraryId: Int64; let allowCrossDevice: Bool }
        let body = try JSONEncoder().encode(Body(targetFolder: targetFolder, targetLibraryId: targetLibraryId, allowCrossDevice: allowCrossDevice))
        try await performVoid("/api/items/\(itemId)/move", method: "POST", jsonBody: body)
    }

    public func adminSearchMetadata(query: String, kind: String) async throws -> [AdminSearchResult] {
        try await perform("/api/metadata/search", query: [URLQueryItem(name: "q", value: query), URLQueryItem(name: "type", value: kind)])
    }

    public func adminSetItemMetadata(itemId: Int64, tmdbType: String, tmdbId: Int64, season: Int, episode: Int) async throws {
        struct Body: Encodable { let tmdbType: String; let tmdbId: Int64; let season: Int?; let episode: Int? }
        let isEpisode = tmdbType == "episode"
        let body = try JSONEncoder().encode(Body(tmdbType: tmdbType, tmdbId: tmdbId, season: isEpisode ? season : nil, episode: isEpisode ? episode : nil))
        try await performVoid("/api/items/\(itemId)/metadata", method: "POST", jsonBody: body)
    }

    public func adminUnmatchItem(itemId: Int64) async throws {
        try await performVoid("/api/items/\(itemId)/unmatch", method: "POST")
    }

    public struct AdminMetadataFields: Encodable {
        public var title: String
        public var originalTitle: String
        public var year: Int
        public var releaseDate: String
        public var overview: String
        public var rating: Double
        public var runtimeMin: Int
        public var genres: String
        public var ageRating: String

        public init(title: String, originalTitle: String, year: Int, releaseDate: String, overview: String,
                    rating: Double, runtimeMin: Int, genres: String, ageRating: String) {
            self.title = title; self.originalTitle = originalTitle; self.year = year; self.releaseDate = releaseDate
            self.overview = overview; self.rating = rating; self.runtimeMin = runtimeMin; self.genres = genres
            self.ageRating = ageRating
        }
    }

    public func adminUpdateMetadata(metadataId: Int64, fields: AdminMetadataFields) async throws {
        let body = try JSONEncoder().encode(fields)
        try await performVoid("/api/metadata/\(metadataId)", method: "PUT", jsonBody: body)
    }

    /// Scan starten: eine Bibliothek, oder alle (`libraryId == nil`).
    public func adminStartScan(libraryId: Int64?) async throws {
        try await performVoid(libraryId.map { "/api/scan/\($0)" } ?? "/api/scan/all", method: "POST")
    }

    public func adminScanStatus() async throws -> AdminScanStatus {
        try await perform("/api/scan/status")
    }

    /// Alle Benutzernamen (nur Administratoren) — für den Protokoll-Filter.
    public func adminUserNames() async throws -> [String] {
        struct U: Decodable { let username: String? }
        let users: [U] = try await perform("/api/users")
        return users.compactMap(\.username).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public func adminCancelScan() async throws {
        try await performVoid("/api/scan/cancel", method: "POST")
    }

    public func adminActivityLog(category: String, beforeId: Int64, username: String = "", limit: Int = 100) async throws -> [AdminLogEntry] {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if !category.isEmpty { query.append(URLQueryItem(name: "category", value: category)) }
        if !username.isEmpty { query.append(URLQueryItem(name: "username", value: username)) }
        if beforeId > 0 { query.append(URLQueryItem(name: "beforeId", value: String(beforeId))) }
        let resp: AdminLogResponse = try await perform("/api/admin/activity-log", query: query)
        return resp.entries ?? []
    }

    // MARK: - Eigenes Passwort ändern

    /// Ändert das Passwort des aktuell angemeldeten Users. Der Server prüft
    /// `oldPassword` gegen den gespeicherten Hash (403 bei falschem Passwort)
    /// und verlangt `newPassword` >= 6 Zeichen (400 sonst) — beide Fehler
    /// kommen über `GoldfishError.server` mit dem Server-Text direkt
    /// verwendbar in der UI an (siehe `errorDescription`).
    public func changePassword(oldPassword: String, newPassword: String) async throws {
        let body = try JSONEncoder().encode(["oldPassword": oldPassword, "newPassword": newPassword])
        try await performVoid("/api/auth/password", method: "PUT", jsonBody: body)
    }

    // MARK: - Trickplay (Hover-Vorschau im Player)

    /// Lädt + parst das VTT-Manifest. Wirft nicht bei fehlenden Trickplay-Daten (404 vom
    /// Server, z.B. `trickplayStatus != "done"`) — liefert einfach ein leeres Array, damit
    /// der Player die Vorschau still weglässt statt einen Fehler zu zeigen.
    public func fetchTrickplayCues(itemId: Int64) async -> [TrickplayCue] {
        guard let data = try? await performRaw("/api/trickplay/\(itemId)/thumbs.vtt"),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return TrickplayVTTParser.parse(text)
    }

    /// Lädt das komplette Sprite-Sheet als `CGImage` (nicht als `URL`, damit der Aufrufer
    /// nicht selbst eine zweite, unauthentifizierte `URLSession` bräuchte — die Session-Cookie-
    /// Auth läuft hier über dieselbe `session`-Instanz wie jeder andere Request).
    public func fetchTrickplaySprite(itemId: Int64) async -> CGImage? {
        guard let data = try? await performRaw("/api/trickplay/\(itemId)/sprite.jpg") else { return nil }
        #if os(macOS)
        guard let nsImage = NSImage(data: data) else { return nil }
        var rect = CGRect(origin: .zero, size: nsImage.size)
        return nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        #else
        return UIImage(data: data)?.cgImage
        #endif
    }

    // MARK: - Watch-Link (Gesehen-Sync zwischen zwei Usern)

    public func fetchOtherUsers() async throws -> [OtherUser] {
        try await perform("/api/users/names")
    }

    public func fetchWatchLinks() async throws -> [WatchLink] {
        try await perform("/api/watch-links")
    }

    public func requestWatchLink(username: String) async throws {
        let body = try JSONEncoder().encode(["username": username])
        try await performVoid("/api/watch-links", method: "POST", jsonBody: body)
    }

    public func confirmWatchLink(partnerId: Int64) async throws {
        try await performVoid("/api/watch-links/\(partnerId)/confirm", method: "POST")
    }

    public func unlinkWatchLink(partnerId: Int64) async throws {
        try await performVoid("/api/watch-links/\(partnerId)", method: "DELETE")
    }

    // MARK: - Startseite/Reiterleiste anpassen (Pro-User-Overrides)
    //
    // Server-seitig längst vorhanden (CLAUDE.md "Startseite (Home-View)" →
    // "Pro-User-Overrides, DREI unabhängige Achsen"), im Browser als
    // "🏠 Startseite anpassen"-Dialog verfügbar — bis 2026-09-07 nie an die
    // Apple-App nachgezogen (siehe Memory project_todo_apple_home_customization).

    public func fetchHomePreferences() async throws -> HomePreferences {
        try await perform("/api/home/preferences")
    }

    public func setHomePreference(libraryId: Int64, onHome: Bool) async throws {
        let body = try JSONEncoder().encode(["onHome": onHome])
        try await performVoid("/api/home/preferences/\(libraryId)", method: "PUT", jsonBody: body)
    }

    public func setHomeOrder(ids: [Int64]) async throws {
        let body = try JSONEncoder().encode(["ids": ids])
        try await performVoid("/api/home/order", method: "PUT", jsonBody: body)
    }

    /// Beide Felder optional — nur mitgeschickte Felder werden serverseitig geändert
    /// (siehe `setMyHomeStrips` in internal/api/home.go, `*bool`-Zeiger im Body).
    public func setHomeStrips(showContinue: Bool? = nil, showNextUp: Bool? = nil) async throws {
        var body: [String: Bool] = [:]
        if let showContinue { body["showContinue"] = showContinue }
        if let showNextUp { body["showNextUp"] = showNextUp }
        let data = try JSONEncoder().encode(body)
        try await performVoid("/api/home/strips", method: "PUT", jsonBody: data)
    }

    /// Verweildauer der Startseiten-Streifen (Server ab 1.4.49): nur das geänderte Feld
    /// mitschicken — gleicher Endpoint wie `setHomeStrips`, serverseitig ebenfalls als
    /// Zeiger ausgewertet. Erlaubt sind nur 0 (unbegrenzt), 7, 14, 30, 60, 90, 180, 365.
    public func setHomeStripMaxAge(continueDays: Int? = nil, nextUpDays: Int? = nil) async throws {
        var body: [String: Int] = [:]
        if let continueDays { body["continueMaxAgeDays"] = continueDays }
        if let nextUpDays { body["nextUpMaxAgeDays"] = nextUpDays }
        let data = try JSONEncoder().encode(body)
        try await performVoid("/api/home/strips", method: "PUT", jsonBody: data)
    }

    /// „Aus Als nächstes entfernen" (Server ab 1.4.49): blendet die GANZE Serie der Folge
    /// für dieses Konto aus dem Streifen aus — reine Ansicht, kommt zurück, sobald man in
    /// der Serie weiterschaut. 204 bei Erfolg, 404 = keine Serienfolge.
    public func hideFromNextUp(itemId: Int64) async throws {
        try await performVoid("/api/home/nextup/\(itemId)/hide", method: "POST")
    }

    public func fetchNavPreferences() async throws -> NavPreferences {
        try await perform("/api/nav/preferences")
    }

    public func setNavPreference(libraryId: Int64, onNav: Bool) async throws {
        let body = try JSONEncoder().encode(["onNav": onNav])
        try await performVoid("/api/nav/preferences/\(libraryId)", method: "PUT", jsonBody: body)
    }

    public func setNavOrder(ids: [Int64]) async throws {
        let body = try JSONEncoder().encode(["ids": ids])
        try await performVoid("/api/nav/order", method: "PUT", jsonBody: body)
    }

    // MARK: - Playback

    /// `profile`: optionales Qualitäts-Cap (`PlaybackProfile.id`, z.B. "1080p") — greift laut
    /// Server nur im `mode: "auto"`-Fall (erzwingt Transcode, wenn die Quelle das Profil-Limit
    /// überschreitet); ohne Angabe entscheidet der Server mit dem Default `profile=orig`, was
    /// bei sehr hoher Quell-Bitrate/4K einen Transcode OHNE Downscale erzeugen kann — genau der
    /// User-Report 2026-09-08 ("4K-Film transcodiert in Originalqualität, stockt ständig").
    public func playback(itemId: Int64, mode: String = "auto", profile: String? = nil) async throws -> PlaybackResponse {
        var query = [URLQueryItem(name: "mode", value: mode)]
        if let profile {
            query.append(URLQueryItem(name: "profile", value: profile))
        }
        return try await perform("/api/playback/\(itemId)", query: query)
    }

    /// Meldet den tatsächlichen Wiedergabe-Start ans Server-Protokoll (Bug-Fix
    /// 2026-09-11: "Jetzt habe ich aber 2x Wiedergabe gestartet im Protokoll
    /// stehen!" — der Server loggte "play" früher automatisch bei JEDEM
    /// `GET /api/playback/{id}`, aber dieser Endpoint wird AUCH vom reinen
    /// Stream-Info-Prefetch für den Detail-Dialog aufgerufen
    /// (`ItemDetailView.loadStreams`), nicht nur vom tatsächlichen Play.
    /// Deshalb explizit NUR aus `PlayerView.setUp()`/`MusicPlayerEngine`
    /// aufrufen, NIE aus `loadStreams`. Best-effort, siehe `reportPlaybackStop`.
    public func reportPlaybackStart(itemId: Int64) async throws {
        try await performVoid("/api/playback/\(itemId)/start", method: "POST")
    }

    /// Setzt `last_played_at` für dieses Item (Server: `TouchLastPlayed`,
    /// treibt u. a. den "Zuletzt abgespielt"-Sortiermodus und die "Zuletzt
    /// gehört"-Musikspalte). User-Report 2026-09-13: "in der App geht zuletzt
    /// abgespielt immer noch nicht" — dieser Endpoint (`POST /items/{id}/
    /// played`) wurde von der Mac-App nie aufgerufen, ganz unabhängig von den
    /// gleichzeitig gefixten Playback-Session-Bugs. Der Browser ruft ihn bei
    /// JEDEM Player-Öffnen (siehe Server-CLAUDE.md "Gerät + Wiedergabe-Ende/
    /// -Fehler": "derselbe, längst universelle Mechanismus hinter 'Zuletzt
    /// abgespielt'") — bewusst getrennt von `reportPlaybackStart` oben (das
    /// ist reines Aktivitäts-Protokoll fürs Admin-Log, dieser hier ist die
    /// tatsächliche Sortier-/Anzeige-Datengrundlage). Best-effort wie die
    /// anderen `report*`-Aufrufe.
    public func touchPlayed(itemId: Int64) async throws {
        try await performVoid("/api/items/\(itemId)/played", method: "POST")
    }

    /// Gegenstück zu `playback(itemId:...)` fürs Server-Protokoll (User-Wunsch
    /// 2026-09-11: "nicht nur Wiedergabe gestartet, sondern auch beendet").
    /// `reason`: "ended" (natürlich zu Ende gelaufen) oder "closed" (Player
    /// manuell geschlossen/verlassen). Best-effort — ein Netzwerkfehler hier
    /// darf das Schließen des Players nie blockieren, deshalb `try?` beim
    /// Aufrufer statt einer throws-Signatur, die zum Awaiten verleiten würde.
    public func reportPlaybackStop(itemId: Int64, reason: String, positionSec: Double, durationSec: Double) async throws {
        struct Body: Encodable { let reason: String; let positionSec: Double; let durationSec: Double }
        let body = try JSONEncoder().encode(Body(reason: reason, positionSec: positionSec, durationSec: durationSec))
        try await performVoid("/api/playback/\(itemId)/stop", method: "POST", jsonBody: body)
        // Startseite ("Als nächstes"/"Fortsetzen") lädt daraufhin neu — sonst blieb die
        // eben beendete Folge stehen (User-Report 2026-10-23, Browser wie Apps).
        await MainActor.run { NotificationCenter.default.post(name: .goldfishPlaybackStopped, object: nil) }
    }

    /// Meldet einen Wiedergabe-Fehler ans Server-Protokoll (User-Wunsch
    /// 2026-09-11: "wenn zum Beispiel ein Video abbricht"). Best-effort, siehe
    /// `reportPlaybackStop`-Kommentar.
    public func reportPlaybackError(itemId: Int64, message: String) async throws {
        struct Body: Encodable { let message: String }
        let body = try JSONEncoder().encode(Body(message: message))
        try await performVoid("/api/playback/\(itemId)/error", method: "POST", jsonBody: body)
    }

    // MARK: - Collections

    public func fetchCollections() async throws -> [Collection] {
        try await perform("/api/collections")
    }

    /// `/api/collections/{id}/items` returns `[CollectionPart]` for collections whose parts
    /// have already been fetched from TMDB, but falls back to a plain `[Item]` for older
    /// collections that predate the parts feature (see `internal/api/collections.go`
    /// `collectionItems`) — try the normal shape first, then fall back rather than erroring.
    public func fetchCollectionParts(id: Int64) async throws -> [CollectionPart] {
        let data = try await performRaw("/api/collections/\(id)/items")
        if let parts = try? decoder.decode([CollectionPart].self, from: data) {
            return parts
        }
        let items = try decoder.decode([Item].self, from: data)
        return items.map {
            CollectionPart(tmdbMovieId: $0.metadata?.tmdbId ?? $0.id, title: $0.displayTitle, releaseDate: $0.releasedAt, posterPath: $0.metadata?.posterPath, owned: true, hidden: false, item: $0)
        }
    }

    public func hideCollectionPart(collectionId: Int64, tmdbMovieId: Int64) async throws {
        try await performVoid("/api/collections/\(collectionId)/parts/\(tmdbMovieId)/hide", method: "POST")
    }

    public func unhideCollectionPart(collectionId: Int64, tmdbMovieId: Int64) async throws {
        try await performVoid("/api/collections/\(collectionId)/parts/\(tmdbMovieId)/hide", method: "DELETE")
    }

    public func collectionPosterURL(id: Int64) -> URL? {
        assetURL("/api/poster/collection/\(id)")
    }

    // MARK: - Playlists

    /// `kind`: "video" (Default — bestehende Aufrufer sollen weiterhin NUR Video-
    /// Playlists sehen, siehe CLAUDE.md "Playlists (per User)" — strikt nach Video/
    /// Musik getrennt seit 2026-09-04 server-seitig, der Mac-Client hatte das nur nie
    /// nachvollzogen) oder "music" (Musik-Playlists, nur über die Musik-Bibliothek
    /// erreichbar, siehe `MusicPlaylistsView`).
    public func fetchPlaylists(kind: String = "video") async throws -> [Playlist] {
        try await perform("/api/playlists", query: [URLQueryItem(name: "kind", value: kind)])
    }

    public func createPlaylist(name: String, kind: String = "video") async throws -> Playlist {
        let body = try JSONEncoder().encode(["name": name, "kind": kind])
        return try await perform("/api/playlists", method: "POST", jsonBody: body)
    }

    public func renamePlaylist(id: Int64, name: String) async throws {
        let body = try JSONEncoder().encode(["name": name])
        try await performVoid("/api/playlists/\(id)", method: "PUT", jsonBody: body)
    }

    public func deletePlaylist(id: Int64) async throws {
        try await performVoid("/api/playlists/\(id)", method: "DELETE")
    }

    public func fetchPlaylistItems(id: Int64) async throws -> [Item] {
        try await perform("/api/playlists/\(id)/items")
    }

    public struct AddPlaylistItemResponse: Decodable { public let added: Bool }

    @discardableResult
    public func addToPlaylist(playlistId: Int64, itemId: Int64) async throws -> Bool {
        let body = try JSONEncoder().encode(["itemId": itemId])
        let resp: AddPlaylistItemResponse = try await perform("/api/playlists/\(playlistId)/items", method: "POST", jsonBody: body)
        return resp.added
    }

    public func removeFromPlaylist(playlistId: Int64, itemId: Int64) async throws {
        try await performVoid("/api/playlists/\(playlistId)/items/\(itemId)", method: "DELETE")
    }

    public func reorderPlaylist(id: Int64, itemIds: [Int64]) async throws {
        let body = try JSONEncoder().encode(["itemIds": itemIds])
        try await performVoid("/api/playlists/\(id)/items", method: "PUT", jsonBody: body)
    }

    public func fetchPlaylistsForItem(itemId: Int64) async throws -> [Playlist] {
        try await perform("/api/items/\(itemId)/playlists")
    }

    // MARK: - Assets

    /// `posterPath` (optional): der TMDB-Pfad-String aus `metadata.posterPath`. Der Server
    /// cached das Poster unter einem vom Pfad abgeleiteten Dateinamen (sha1(posterPath), siehe
    /// `internal/enrich/worker.go` `posterFilename`) — die URL selbst bleibt aber bei jedem
    /// Re-Match unter derselben `metadataId` gleich. Ohne Cache-Busting kann ein Client-seitiger
    /// URL-Cache (Browser ODER `AsyncImage`/`URLCache.shared` in der Mac/iOS-App — beide teilen
    /// sich denselben System-Cache) nach einer Neuzuordnung noch das ALTE Poster unter derselben
    /// URL zeigen (User-Bericht 2026-08-19: "American Fighter"-Kachel zeigte ein zugeschnittenes/
    /// falsch wirkendes Poster, reproduzierbar sowohl im Browser als auch in der nativen App —
    /// die Datei auf dem Server war nachweislich korrekt, also ein Client-Cache-Problem). Ein
    /// `?v=<posterPath>`-Query erzwingt bei jeder Änderung des TMDB-Posters eine komplett neue
    /// URL, der alte Cache-Eintrag wird nie wieder getroffen.
    public func posterURL(metadataId: Int64, posterPath: String? = nil) -> URL? {
        guard let base = assetURL("/api/poster/metadata/\(metadataId)") else { return nil }
        guard let posterPath, !posterPath.isEmpty else { return base }
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "v", value: posterPath)]
        return comps?.url ?? base
    }

    public func thumbURL(itemId: Int64) -> URL? {
        assetURL("/api/thumb/\(itemId)")
    }

    /// Hochformat-Vorschaubild (Server ab 1.4.54, `?format=portrait`): 400×600, mittiger
    /// 2:3-Ausschnitt aus dem Originalvideo, beim ersten Abruf erzeugt und danach gecacht.
    /// Für Audio oder bei Fehlern liefert der Server das normale Vorschaubild. Genutzt nur
    /// von den Startseiten-Kacheln für Items ohne Poster (private Videos).
    public func portraitThumbURL(itemId: Int64) -> URL? {
        guard let base = thumbURL(itemId: itemId) else { return nil }
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "format", value: "portrait")]
        return comps?.url ?? base
    }

    /// `?compat=1`: der Server entscheidet jetzt selbst (analog zu Jellyfins
    /// Geräteprofil-Direct-Play-Logik), ob die Datei schon abspielbar ist, und
    /// liefert sonst eine einmalig serverseitig erzeugte, kompatible Kopie
    /// (`internal/download` im Server-Repo) — ersetzt die frühere client-
    /// seitige Nachbearbeitung per lokalem ffmpeg (`LocalTranscodeService`,
    /// die jetzt nur noch für lokale/externe Bibliotheken ohne Server läuft).
    /// Nützt auch iOS, das nie ein eigenes ffmpeg zur Nachbearbeitung hatte.
    /// "Optimierte Downloads" (User-Wunsch 2026-09-11, Plex-Vorbild "Optimierte
    /// Versionen"): `profile` ist dieselbe Qualitäts-Vorwahl wie beim Streaming
    /// (`PlaybackProfile.id`, z. B. "720p") — der Server nutzt sie als echten
    /// Auflösungs-/Bitrate-Cap, NUR wenn das Item ihn tatsächlich überschreitet.
    /// `nil`/"orig" = weiterhin unverändert das Original laden (kein Cap-Default).
    public func downloadFileURL(itemId: Int64, profile: String? = nil, videoOriginalOK: Bool = false) -> URL? {
        guard let base = assetURL("/api/download/\(itemId)") else { return nil }
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)
        let wantsProfile = profile != nil && profile != "orig"
        var items: [URLQueryItem] = []
        #if os(macOS)
        // Mac mit VLC-Engine (Schalter „goldfish.mac.vlcFallback“, Standard an): Originaldatei
        // laden, keine Server-Formatanpassung – VLC spielt MKV/DTS/ASS direkt. Nur bei einer
        // gewählten Qualitätsstufe muss der Server weiterhin umwandeln.
        let vlcOn = UserDefaults.standard.object(forKey: "goldfish.mac.vlcFallback") as? Bool ?? true
        if !(vlcOn && videoOriginalOK) || wantsProfile { items.append(URLQueryItem(name: "compat", value: "1")) }
        #else
        items.append(URLQueryItem(name: "compat", value: "1"))
        #endif
        if wantsProfile, let profile {
            items.append(URLQueryItem(name: "profile", value: profile))
        }
        comps?.queryItems = items
        return comps?.url ?? base
    }
}

private struct EmptyResponse: Decodable {}

public extension Notification.Name {
    /// Wird nach erfolgreich gemeldetem Wiedergabe-Ende gepostet (siehe `reportPlaybackStop`).
    static let goldfishPlaybackStopped = Notification.Name("goldfishPlaybackStopped")
}
