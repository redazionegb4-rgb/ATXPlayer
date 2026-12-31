import SwiftUI
import Foundation



struct PlaybackProgress: Codable, Identifiable, Hashable {
    let id: String
    let ownerCode: String
    let kind: String
    let streamID: Int
    let title: String
    let subtitle: String?
    let imageURL: String?
    let fileExtension: String?
    var position: Double
    var duration: Double
    var updatedAt: Date

    var fraction: Double {
        guard duration > 0 else { return 0 }
        return min(max(position / duration, 0), 1)
    }
}




struct WatchHistoryItem: Codable, Identifiable, Hashable {
    let id: String
    let ownerCode: String
    let kind: String
    let streamID: Int
    let title: String
    let subtitle: String?
    let imageURL: String?
    let fileExtension: String?
    var watchedAt: Date
}

struct FavoriteItem: Codable, Identifiable, Hashable {
    let id: String
    let ownerCode: String
    let kind: String
    let streamID: Int
    let title: String
    let imageURL: String?
    let fileExtension: String?
    let addedAt: Date
}

struct PlaybackDescriptor: Hashable, Identifiable {
    var id: String { keyPart }
    let kind: ContentType
    let streamID: Int
    let title: String
    let subtitle: String?
    let imageURL: String?
    let fileExtension: String?

    var keyPart: String { "\(kind.rawValue):\(streamID)" }
}

private struct PlaylistCache: Codable {
    let liveCategories: [Category]
    let movieCategories: [Category]
    let seriesCategories: [Category]
    let allLive: [LiveStream]
    let allMovies: [VODStream]
    let allSeries: [SeriesItem]
    let lastRefresh: Date?
}

@MainActor
final class AppSession: ObservableObject {
    @Published var isAuthenticated = false
    @Published var isLoading = false
    @Published var isRefreshing = false
    @Published var errorMessage: String?
    @Published var baseURL = ""
    @Published var accessCode = ""
    @Published var username = ""
    @Published var password = ""
    @Published var deviceCode = DeviceIdentity.code()
    @Published var userInfo: UserInfo?
    @Published var liveCategories: [Category] = []
    @Published var movieCategories: [Category] = []
    @Published var seriesCategories: [Category] = []
    @Published var allLive: [LiveStream] = []
    @Published var allMovies: [VODStream] = []
    @Published var allSeries: [SeriesItem] = []
    @Published var lastRefresh: Date?
    @Published var appearance = UserDefaults.standard.string(forKey: "appearance") ?? "dark"
    @Published var autoLogin = UserDefaults.standard.object(forKey: "autoLogin") as? Bool ?? true
    @Published var refreshOnLaunch = UserDefaults.standard.object(forKey: "refreshOnLaunch") as? Bool ?? false
    @Published var autoplay = UserDefaults.standard.object(forKey: "autoplay") as? Bool ?? true
    @Published var interfaceAnimations = UserDefaults.standard.object(forKey: "interfaceAnimations") as? Bool ?? true
    @Published var parentalControl = UserDefaults.standard.bool(forKey: "parentalControl")
    @Published private(set) var playbackProgress: [PlaybackProgress] = []
    @Published private(set) var favorites: [FavoriteItem] = []
    @Published private(set) var watchHistory: [WatchHistoryItem] = []
    @Published var pendingAppMessage: ATXAppMessage?

    var colorScheme: ColorScheme? { appearance == "light" ? .light : appearance == "dark" ? .dark : nil }

    init() {
        let hasSession = UserDefaults.standard.bool(forKey: "hasSavedSession")
        loadPlaylistCache()
        loadPlaybackProgress()
        loadFavorites()
        loadWatchHistory()
        if hasSession,
           let savedUsername = KeychainStore.read("username"),
           let savedPassword = KeychainStore.read("password") {
            username = savedUsername
            password = savedPassword
            accessCode = savedUsername
            baseURL = UserDefaults.standard.string(forKey: "baseURL") ?? ""
            DownloadCenter.shared.switchAccount(to: savedUsername)
            isAuthenticated = true
            Task { await restoreSession() }
        }
    }

    private func restoreSession() async {
        do {
            guard !baseURL.isEmpty else { throw APIError.invalidURL }
            let login = try await APIClient.shared.login(baseURL: baseURL, username: username, password: password)
            guard login.userInfo?.auth == 1, (login.userInfo?.status ?? "").lowercased() == "active" else { throw APIError.invalidCredentials }
            userInfo = login.userInfo
            accessCode = deviceCode
            if refreshOnLaunch || (allLive.isEmpty && allMovies.isEmpty && allSeries.isEmpty) { await reloadPlaylist() }
        } catch {
            if let apiError = error as? APIError {
                switch apiError {
                case .invalidCredentials, .disabled(_), .activation(_):
                    isAuthenticated = false
                    errorMessage = apiError.localizedDescription
                    UserDefaults.standard.set(false, forKey: "hasSavedSession")
                default:
                    isAuthenticated = true
                    errorMessage = nil
                }
            } else { isAuthenticated = true; errorMessage = nil }
        }
    }

    func signIn() async {
        await reloadRemoteAccess()
    }

    /// Verifica che questo dispositivo sia ancora autorizzato dal pannello remoto.
    /// Se viene sospeso o rimosso, invalida immediatamente la sessione locale.
    func validateRemoteAuthorization() async {
        guard isAuthenticated else { return }
        do {
            let remote = try await APIClient.shared.remoteLine(deviceCode: deviceCode)
            guard remote.found, remote.active else {
                errorMessage = remote.message ?? "Dispositivo sospeso. Contatta il tuo fornitore."
                signOut()
                return
            }
            // Se l'admin cambia le credenziali della linea, forza un nuovo accesso.
            if remote.username != username || remote.password != password {
                errorMessage = "Configurazione aggiornata. Premi Ricarica per accedere nuovamente."
                signOut()
            }
        } catch {
            // Un errore di rete temporaneo non espelle il cliente: la sospensione deve
            // essere confermata dall'API remota.
        }
    }

    func checkAppMessages() async {
        guard isAuthenticated, pendingAppMessage == nil else { return }
        do {
            let messages = try await APIClient.shared.appMessages()
            let seen = Set(UserDefaults.standard.stringArray(forKey: "atxSeenMessageIDs") ?? [])
            if let next = messages.first(where: { !seen.contains($0.id) }) { pendingAppMessage = next }
        } catch { }
    }

    func dismissAppMessage(_ message: ATXAppMessage) {
        var seen = UserDefaults.standard.stringArray(forKey: "atxSeenMessageIDs") ?? []
        if !seen.contains(message.id) { seen.append(message.id) }
        if seen.count > 200 { seen = Array(seen.suffix(200)) }
        UserDefaults.standard.set(seen, forKey: "atxSeenMessageIDs")
        pendingAppMessage = nil
        Task { await checkAppMessages() }
    }

    func reloadRemoteAccess() async {
        isLoading = true
        errorMessage = nil
        do {
            let remote = try await APIClient.shared.remoteLine(deviceCode: deviceCode)
            guard remote.active else { throw APIError.activation(remote.message ?? "Linea non attiva.") }
            // Il server/DNS non viene mai caricato dal pannello: resta centralizzato
            // nel config.json remoto già usato da ATX Player.
            let config = try await APIClient.shared.fetchConfig()
            guard config.enabled else { throw APIError.disabled(config.message) }
            let cleanBaseURL = config.dns.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !cleanBaseURL.isEmpty else { throw APIError.invalidURL }
            let login = try await APIClient.shared.login(baseURL: cleanBaseURL, username: remote.username, password: remote.password)
            guard login.userInfo?.auth == 1, (login.userInfo?.status ?? "").lowercased() == "active" else {
                throw APIError.activation("La linea associata non risulta valida o attiva.")
            }
            username = remote.username
            password = remote.password
            baseURL = cleanBaseURL
            accessCode = deviceCode
            UserDefaults.standard.set(baseURL, forKey: "baseURL")
            userInfo = login.userInfo
            DownloadCenter.shared.switchAccount(to: username)
            KeychainStore.save(username, for: "username")
            KeychainStore.save(password, for: "password")
            UserDefaults.standard.set(true, forKey: "hasSavedSession")
            UserDefaults.standard.set(true, forKey: "autoLogin")
            autoLogin = true
            isAuthenticated = true
            if allLive.isEmpty && allMovies.isEmpty && allSeries.isEmpty { await reloadPlaylist() }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    func reloadPlaylist() async {
        await refreshCatalog([.live, .movies, .series])
    }

    func reloadSection(_ type: ContentType) async {
        await refreshCatalog([type])
    }

    private func refreshCatalog(_ sections: [ContentType]) async {
        guard !baseURL.isEmpty, !isRefreshing else { return }
        let server = baseURL
        let user = username
        let secret = password
        isRefreshing = true
        errorMessage = nil
        defer { isRefreshing = false }

        var updated = false
        var unavailable: [String] = []
        for section in sections {
            let client = APIClient.shared
            async let categoriesRequest = try? client.categories(
                baseURL: server, username: user, password: secret, type: section
            )
            do {
                switch section {
                case .live:
                    let channels = try await client.liveStreams(baseURL: server, username: user, password: secret)
                    let categories = await categoriesRequest
                    guard server == baseURL, user == username, secret == password else { return }
                    allLive = channels
                    if let categories { liveCategories = categories }
                case .movies:
                    let movies = try await client.vodStreams(baseURL: server, username: user, password: secret)
                    let categories = await categoriesRequest
                    guard server == baseURL, user == username, secret == password else { return }
                    allMovies = movies
                    if let categories { movieCategories = categories }
                case .series:
                    let series = try await client.series(baseURL: server, username: user, password: secret)
                    let categories = await categoriesRequest
                    guard server == baseURL, user == username, secret == password else { return }
                    allSeries = series
                    if let categories { seriesCategories = categories }
                }
                updated = true
            } catch {
                guard !Task.isCancelled, server == baseURL, user == username, secret == password else { return }
                let name: String
                switch section {
                case .live: name = "Diretta"
                case .movies: name = "Film"
                case .series: name = "Serie TV"
                }
                unavailable.append(name)
            }
        }
        if updated {
            if unavailable.isEmpty { lastRefresh = Date() }
            savePlaylistCache()
        }
        if !unavailable.isEmpty {
            errorMessage = "Aggiornamento non riuscito per " + unavailable.joined(separator: " e ") + ". Riprova tra poco."
        }
    }

    func refreshSafely() async { await reloadPlaylist() }

    func signOut() {
        DownloadCenter.shared.switchAccount(to: nil)
        isAuthenticated = false
        userInfo = nil
        liveCategories = []; movieCategories = []; seriesCategories = []
        allLive = []; allMovies = []; allSeries = []
        baseURL = ""
        UserDefaults.standard.set(false, forKey: "hasSavedSession")
        UserDefaults.standard.removeObject(forKey: "baseURL")
        try? FileManager.default.removeItem(at: cacheURL)
        KeychainStore.delete("accessCode")
        KeychainStore.delete("username")
        KeychainStore.delete("password")
        accessCode = ""; username = ""; password = ""
    }

    private var cacheURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("atlantix-playlist-cache.json")
    }

    private func savePlaylistCache() {
        let cache = PlaylistCache(liveCategories: liveCategories, movieCategories: movieCategories, seriesCategories: seriesCategories, allLive: allLive, allMovies: allMovies, allSeries: allSeries, lastRefresh: lastRefresh)
        if let data = try? JSONEncoder().encode(cache) { try? data.write(to: cacheURL, options: .atomic) }
    }

    private func loadPlaylistCache() {
        guard let data = try? Data(contentsOf: cacheURL), let cache = try? JSONDecoder().decode(PlaylistCache.self, from: data) else { return }
        liveCategories = cache.liveCategories
        movieCategories = cache.movieCategories
        seriesCategories = cache.seriesCategories
        allLive = cache.allLive
        allMovies = cache.allMovies
        allSeries = cache.allSeries
        lastRefresh = cache.lastRefresh
    }

    var continueWatching: [PlaybackProgress] {
        playbackProgress
            .filter { $0.ownerCode == accessCode && $0.position >= 20 && $0.duration > 0 && $0.fraction < 0.94 }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func savedProgress(for descriptor: PlaybackDescriptor) -> PlaybackProgress? {
        let key = playbackKey(for: descriptor)
        return playbackProgress.first { $0.id == key }
    }

    func recordProgress(for descriptor: PlaybackDescriptor, position: Double, duration: Double) {
        guard descriptor.kind != .live, position.isFinite, duration.isFinite, duration > 0 else { return }
        let key = playbackKey(for: descriptor)
        if position < 15 || position / duration >= 0.94 || duration - position < 75 {
            playbackProgress.removeAll { $0.id == key }
        } else if let index = playbackProgress.firstIndex(where: { $0.id == key }) {
            playbackProgress[index].position = position
            playbackProgress[index].duration = duration
            playbackProgress[index].updatedAt = Date()
        } else {
            playbackProgress.append(PlaybackProgress(
                id: key,
                ownerCode: accessCode,
                kind: descriptor.kind.rawValue,
                streamID: descriptor.streamID,
                title: descriptor.title,
                subtitle: descriptor.subtitle,
                imageURL: descriptor.imageURL,
                fileExtension: descriptor.fileExtension,
                position: position,
                duration: duration,
                updatedAt: Date()
            ))
        }
        savePlaybackProgress()
    }

    func removeProgress(for descriptor: PlaybackDescriptor) {
        playbackProgress.removeAll { $0.id == playbackKey(for: descriptor) }
        savePlaybackProgress()
    }

    func descriptor(from progress: PlaybackProgress) -> PlaybackDescriptor? {
        guard let kind = ContentType(rawValue: progress.kind) else { return nil }
        return PlaybackDescriptor(kind: kind, streamID: progress.streamID, title: progress.title, subtitle: progress.subtitle, imageURL: progress.imageURL, fileExtension: progress.fileExtension)
    }

    var accountFavorites: [FavoriteItem] {
        favorites
            .filter { $0.ownerCode == accessCode }
            .sorted { $0.addedAt > $1.addedAt }
    }

    var recentLiveChannels: [LiveStream] {
        let ids = UserDefaults.standard.array(forKey: recentLiveKey) as? [Int] ?? []
        let byID = Dictionary(uniqueKeysWithValues: allLive.map { ($0.streamID, $0) })
        return ids.compactMap { byID[$0] }
    }

    func recordRecentLive(_ item: LiveStream) {
        var ids = UserDefaults.standard.array(forKey: recentLiveKey) as? [Int] ?? []
        ids.removeAll { $0 == item.streamID }
        ids.insert(item.streamID, at: 0)
        UserDefaults.standard.set(Array(ids.prefix(15)), forKey: recentLiveKey)
    }

    private var recentLiveKey: String {
        "atlantix-recent-live-\(accessCode)"
    }

    func isFavorite(kind: ContentType, streamID: Int) -> Bool {
        favorites.contains { $0.id == favoriteKey(kind: kind, streamID: streamID) }
    }

    func toggleFavorite(kind: ContentType, streamID: Int, title: String, imageURL: String?, fileExtension: String? = nil) {
        let key = favoriteKey(kind: kind, streamID: streamID)
        if favorites.contains(where: { $0.id == key }) {
            favorites.removeAll { $0.id == key }
        } else {
            favorites.append(FavoriteItem(
                id: key,
                ownerCode: accessCode,
                kind: kind.rawValue,
                streamID: streamID,
                title: title,
                imageURL: imageURL,
                fileExtension: fileExtension,
                addedAt: Date()
            ))
        }
        saveFavorites()
    }

    func removeFavorite(id: String) {
        favorites.removeAll { $0.id == id }
        saveFavorites()
    }

    func clearAccountFavorites() {
        favorites.removeAll { $0.ownerCode == accessCode }
        saveFavorites()
    }

    private func favoriteKey(kind: ContentType, streamID: Int) -> String {
        "\(accessCode):favorite:\(kind.rawValue):\(streamID)"
    }

    var accountWatchHistory: [WatchHistoryItem] {
        watchHistory
            .filter { $0.ownerCode == accessCode }
            .sorted { $0.watchedAt > $1.watchedAt }
    }

    func recordHistory(for descriptor: PlaybackDescriptor) {
        guard descriptor.kind != .live else { return }
        let key = historyKey(for: descriptor)
        watchHistory.removeAll { $0.id == key }
        watchHistory.append(WatchHistoryItem(
            id: key,
            ownerCode: accessCode,
            kind: descriptor.kind.rawValue,
            streamID: descriptor.streamID,
            title: descriptor.title,
            subtitle: descriptor.subtitle,
            imageURL: descriptor.imageURL,
            fileExtension: descriptor.fileExtension,
            watchedAt: Date()
        ))
        saveWatchHistory()
    }

    func removeHistory(id: String) {
        watchHistory.removeAll { $0.id == id }
        saveWatchHistory()
    }

    func clearAccountWatchHistory() {
        watchHistory.removeAll { $0.ownerCode == accessCode }
        saveWatchHistory()
    }

    private func historyKey(for descriptor: PlaybackDescriptor) -> String {
        "\(accessCode):history:\(descriptor.kind.rawValue):\(descriptor.streamID)"
    }

    private var watchHistoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("atlantix-watch-history.json")
    }

    private func loadWatchHistory() {
        guard let data = try? Data(contentsOf: watchHistoryURL),
              let values = try? JSONDecoder().decode([WatchHistoryItem].self, from: data) else { return }
        watchHistory = values
    }

    private func saveWatchHistory() {
        guard let data = try? JSONEncoder().encode(watchHistory) else { return }
        try? data.write(to: watchHistoryURL, options: .atomic)
    }


    private var favoritesURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("atlantix-favorites.json")
    }

    private func loadFavorites() {
        guard let data = try? Data(contentsOf: favoritesURL),
              let values = try? JSONDecoder().decode([FavoriteItem].self, from: data) else { return }
        favorites = values
    }

    private func saveFavorites() {
        guard let data = try? JSONEncoder().encode(favorites) else { return }
        try? data.write(to: favoritesURL, options: .atomic)
    }

    private func playbackKey(for descriptor: PlaybackDescriptor) -> String {
        "\(accessCode):\(descriptor.keyPart)"
    }

    private var playbackProgressURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("atlantix-playback-progress.json")
    }

    private func loadPlaybackProgress() {
        guard let data = try? Data(contentsOf: playbackProgressURL),
              let values = try? JSONDecoder().decode([PlaybackProgress].self, from: data) else { return }
        playbackProgress = values
    }

    private func savePlaybackProgress() {
        guard let data = try? JSONEncoder().encode(playbackProgress) else { return }
        try? data.write(to: playbackProgressURL, options: .atomic)
    }

    func setAppearance(_ value: String) { appearance = value; UserDefaults.standard.set(value, forKey: "appearance") }
    func setAutoLogin(_ value: Bool) { autoLogin = value; UserDefaults.standard.set(value, forKey: "autoLogin") }
    func setRefreshOnLaunch(_ value: Bool) { refreshOnLaunch = value; UserDefaults.standard.set(value, forKey: "refreshOnLaunch") }
    func setAutoplay(_ value: Bool) { autoplay = value; UserDefaults.standard.set(value, forKey: "autoplay") }
    func setInterfaceAnimations(_ value: Bool) { interfaceAnimations = value; UserDefaults.standard.set(value, forKey: "interfaceAnimations") }
    func setParentalControl(_ value: Bool) { parentalControl = value; UserDefaults.standard.set(value, forKey: "parentalControl") }

    func streamURL(type: ContentType, id: Int, ext: String? = nil) -> URL? {
        let path: String
        switch type {
        case .live: path = "live/\(username)/\(password)/\(id).m3u8"
        case .movies, .series:
            guard id > 0 else { return nil }
            let segmentCharacters = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/%?#"))
            guard let user = username.addingPercentEncoding(withAllowedCharacters: segmentCharacters),
                  let secret = password.addingPercentEncoding(withAllowedCharacters: segmentCharacters)
            else { return nil }
            let format = ext?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))).lowercased()
            let safeFormat = format.flatMap { value in
                value.range(of: "^[a-z0-9]{1,10}$", options: .regularExpression) == nil ? nil : value
            } ?? "mp4"
            let directory = type == .movies ? "movie" : "series"
            path = "\(directory)/\(user)/\(secret)/\(id).\(safeFormat)"
        }
        return URL(string: "\(baseURL)/\(path)")
    }
}
