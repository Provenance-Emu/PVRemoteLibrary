import Foundation
import Observation
import PVSystems

/// What a library screen reads to show local games, one source, or everything at once.
///
/// The app supplies its local games and its importer; the browser owns the
/// sources, their cached catalogues, matching and transfers. It draws nothing.
@MainActor
@Observable
public final class RemoteLibraryBrowser {
    @frozen public enum Scope: Hashable, Sendable {
        /// Local games and every source, each game once.
        case combined
        case local
        case source(LibrarySourceID)
    }

    @frozen public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case loaded
        /// The last refresh failed. Games already listed stay listed.
        case failed(String)
    }

    public struct SourceState: Sendable, Identifiable {
        public var info: LibrarySourceInfo
        public var games: [LibraryGame] = []
        public var phase: Phase = .idle
        /// True while the games shown come from the cache and no refresh has finished.
        public var isStale = false
        public var hasMore = false
        public var isReachable = true
        public var id: LibrarySourceID { info.id }
    }

    /// The app's side of the browser.
    public struct Hooks: Sendable {
        /// The library on this device, as it is now.
        public var localGames: @MainActor @Sendable () -> [LocalGameRef]
        /// Imports a fetched game. Returns the new local game's id when it is
        /// known at once, so the two are linked; nil when the import is queued.
        public var importGame: @MainActor @Sendable (FetchedGame, LibraryGame) async throws -> String?

        public init(
            localGames: @escaping @MainActor @Sendable () -> [LocalGameRef],
            importGame: @escaping @MainActor @Sendable (FetchedGame, LibraryGame) async throws -> String?
        ) {
            self.localGames = localGames
            self.importGame = importGame
        }
    }

    public private(set) var sources: [SourceState] = []
    public private(set) var rows: [CombinedGame] = []
    /// By `LibraryGame.id`.
    public private(set) var transfers: [String: TransferState] = [:]
    public var scope: Scope = .combined { didSet { if scope != oldValue { rebuild() } } }
    public var searchText = "" { didSet { if searchText != oldValue { rebuild() } } }
    /// Limits every catalogue request to the systems the app can play.
    public var playableSystems: Set<SystemIdentifier>?

    public var sections: [CombinedLibrary.Section] { CombinedLibrary.sections(rows) }

    @ObservationIgnored private var remote: [LibrarySourceID: any RemoteLibrarySource] = [:]
    @ObservationIgnored private var cursors: [LibrarySourceID: CatalogueCursor] = [:]
    @ObservationIgnored private var loads: [LibrarySourceID: UUID] = [:]
    @ObservationIgnored private var searchResults: [LibrarySourceID: [LibraryGame]] = [:]
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    public let downloadQueue = LibraryDownloadQueue()
    @ObservationIgnored private var transferRows: [String: Int] = [:]
    @ObservationIgnored private var links: [String: String]
    @ObservationIgnored private let hooks: Hooks
    @ObservationIgnored private let store: RemoteCatalogueStore
    @ObservationIgnored private let linkStore: SourceLinkStore
    @ObservationIgnored private let downloads: URL
    @ObservationIgnored private let now: @Sendable () -> Date

    /// - Parameters:
    ///   - cacheDirectory: holds catalogues and links; normally a folder under Caches.
    ///   - downloadDirectory: where sources put files before the app imports them.
    public init(
        cacheDirectory: URL, downloadDirectory: URL, hooks: Hooks, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.hooks = hooks
        self.now = now
        store = RemoteCatalogueStore(directory: cacheDirectory.appendingPathComponent("Catalogues", isDirectory: true))
        linkStore = SourceLinkStore(file: cacheDirectory.appendingPathComponent("links.json"))
        links = linkStore.load()
        downloads = downloadDirectory
        downloadQueue.onChange = { [weak self] id, state in self?.setTransfer(state, for: id) }
        rebuild()
    }

    // MARK: - Sources

    public func add(_ source: any RemoteLibrarySource) {
        let info = source.info
        remote[info.id] = source
        if let index = sources.firstIndex(where: { $0.id == info.id }) {
            sources[index].info = info
        } else {
            sources.append(SourceState(info: info))
        }
    }

    /// Forgets the source, its cached catalogue and its links.
    public func remove(_ id: LibrarySourceID) async {
        remote[id] = nil
        cursors[id] = nil
        loads[id] = nil
        searchResults[id] = nil
        sources.removeAll { $0.id == id }
        let prefix = id.rawValue + "|"
        for key in downloadQueue.states.keys.filter({ $0.hasPrefix(prefix) }) {
            downloadQueue.cancel(key)
        }
        links = links.filter { !$0.key.hasPrefix(prefix) }
        try? linkStore.save(links)
        await store.remove(id)
        if scope == .source(id) { scope = .combined }
        rebuild()
    }

    /// Shows the cached catalogue at once, then refreshes it when it is old or `force` is set.
    public func open(_ id: LibrarySourceID, force: Bool = false) async {
        guard let index = index(id) else { return }
        var fresh = false
        if sources[index].games.isEmpty, let cached = await store.load(id), let index = self.index(id) {
            sources[index].games = cached.games
            sources[index].isStale = true
            sources[index].hasMore = false
            // A cached partial catalogue has no saved continuation cursor.
            fresh = cached.isComplete && !cached.isStale(now: now())
            rebuild()
        } else if sources[index].phase == .loaded {
            fresh = !sources[index].isStale
        }
        if force || !fresh { await refresh(id) }
    }

    /// Reloads the first page. On failure the games already shown stay, marked unreachable.
    public func refresh(_ id: LibrarySourceID) async {
        guard let source = remote[id], let index = index(id) else { return }
        let previous = sources[index].phase
        let load = UUID()
        loads[id] = load
        sources[index].phase = .loading
        do {
            let page = try await source.page(CatalogueQuery(systems: playableSystems), after: nil)
            guard loads[id] == load, let index = self.index(id) else { return }
            try Task.checkCancellation()
            cursors[id] = page.next
            sources[index].games = page.games
            sources[index].hasMore = page.next != nil
            sources[index].phase = .loaded
            sources[index].isStale = false
            sources[index].isReachable = true
            await persist(id)
        } catch {
            guard loads[id] == load, let index = self.index(id) else { return }
            if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
                // A suspended scene says nothing about reachability. Keep visible
                // games and let the next open retry even if the old page was fresh.
                sources[index].phase = previous == .loading ? .idle : previous
                sources[index].isStale = true
                return
            }
            sources[index].phase = .failed(error.localizedDescription)
            sources[index].isReachable = false
        }
        rebuild()
    }

    /// The next page of a paged source.
    public func loadMore(_ id: LibrarySourceID) async {
        guard let source = remote[id], let cursor = cursors[id], let load = loads[id] else { return }
        do {
            let page = try await source.page(CatalogueQuery(systems: playableSystems), after: cursor)
            guard loads[id] == load, cursors[id] == cursor, let index = index(id) else { return }
            guard !Task.isCancelled else { return }
            // A cursor that does not move would loop forever.
            cursors[id] = page.next == cursor ? nil : page.next
            let known = Set(sources[index].games.map(\.id))
            sources[index].games += page.games.filter { !known.contains($0.id) }
            sources[index].hasMore = cursors[id] != nil
            await persist(id)
        } catch {
            guard loads[id] == load, cursors[id] == cursor, let index = index(id),
                  !Task.isCancelled, !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
            sources[index].phase = .failed(error.localizedDescription)
        }
        rebuild()
    }

    /// Call when the app's library changed, so rows pick up new and removed games.
    public func localLibraryChanged() { rebuild() }

    // MARK: - Search

    /// Asks sources that search on the server for `searchText`. What is cached is
    /// already filtered as the text changes; this adds games never browsed.
    public func searchSources() {
        searchTask?.cancel()
        let term = searchText.trimmingCharacters(in: .whitespaces)
        searchResults = [:]
        guard !term.isEmpty else { return rebuild() }
        let targets = remote.filter { $0.value.capabilities.contains(.serverSearch) && isInScope($0.key) }
        let query = CatalogueQuery(search: term, systems: playableSystems)
        searchTask = Task { [weak self] in
            for (id, source) in targets {
                guard let page = try? await source.page(query, after: nil), !Task.isCancelled else { continue }
                self?.searchResults[id] = page.games
                self?.rebuild()
            }
        }
    }

    // MARK: - Transfers

    /// Downloads the game from the first reachable source that lists it, then imports it.
    public func download(_ row: CombinedGame) {
        let reachable = Set(sources.filter(\.isReachable).map(\.id))
        guard let game = row.remotes.first(where: { reachable.contains($0.source) }),
              remote[game.source] != nil else { return }
        if case .failed = transfers[game.id] { downloadQueue.cancel(game.id) }
        downloadQueue.enqueue(id: game.id) { [weak self, downloads, hooks] job in
            // Queued work and direct queue retries must use the current connection.
            guard let source = self?.remote[game.source] else { throw CancellationError() }
            let fetched = try await source.fetch(game, into: downloads) { progress in
                Task { @MainActor in job.report(progress) }
            }
            try job.beginImport()
            let localID = try await hooks.importGame(fetched, game)
            guard let self, self.remote[game.source] != nil else { return }
            if let localID { self.link(game, toLocal: localID) }
            else { self.rebuild() }
        }
    }

    public func cancelDownload(_ row: CombinedGame) {
        for game in row.remotes { downloadQueue.cancel(game.id) }
    }

    /// Records that `localID` is the library's copy of `game`, for imports that finish later.
    public func link(_ game: LibraryGame, toLocal localID: String) {
        links[game.id] = localID
        try? linkStore.save(links)
        rebuild()
    }

    private func setTransfer(_ state: TransferState?, for id: String) {
        guard transfers[id] != state else { return }
        transfers[id] = state
        // A progress callback cannot change membership, matches or sort order.
        guard let index = transferRows[id] else { return }
        rows[index].transfer = rows[index].remotes.lazy.compactMap { self.transfers[$0.id] }.first
    }

    // MARK: - Rows

    private func index(_ id: LibrarySourceID) -> Int? {
        sources.firstIndex { $0.id == id }
    }

    private func isInScope(_ id: LibrarySourceID) -> Bool {
        switch scope {
        case .combined: return true
        case .local: return false
        case .source(let selected): return selected == id
        }
    }

    private func persist(_ id: LibrarySourceID) async {
        guard let state = sources.first(where: { $0.id == id }) else { return }
        // The cache only speeds up the next open; a failed write costs one refetch.
        try? await store.save(CachedCatalogue(source: id, games: state.games, fetched: now(), isComplete: !state.hasMore))
    }

    private func rebuild() {
        let local = hooks.localGames()
        let catalogues = sources.filter { isInScope($0.id) }.map { state -> SourceCatalogue in
            var games = state.games
            if let found = searchResults[state.id] {
                let known = Set(games.map(\.id))
                games += found.filter { !known.contains($0.id) }
            }
            return SourceCatalogue(source: state.id, games: games, isReachable: state.isReachable)
        }
        var merged = CombinedLibrary.merge(local: local, catalogues: catalogues, links: links, transfers: transfers)
        if case .source = scope {
            // One source's library: its games only, still marked with what is already on this device.
            merged.removeAll { $0.remotes.isEmpty }
        }
        rows = CombinedLibrary.filter(merged, search: searchText)
        transferRows.removeAll(keepingCapacity: true)
        for (index, row) in rows.enumerated() {
            for game in row.remotes { transferRows[game.id] = index }
        }
    }
}
