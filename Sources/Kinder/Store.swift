import AppKit
import SwiftUI

// MARK: - Pane

@MainActor @Observable
final class Pane: Identifiable {
    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
    let side: Side
    private(set) var url: URL
    private(set) var items: [FileItem] = []
    private(set) var itemsByName: [String: FileItem] = [:]
    var selection = Set<URL>() {
        didSet { trackCursor(old: oldValue) }
    }
    /// The item the selection was last extended to (Shift+Arrow, ⇧-click): the preview shows it
    /// when several items are selected. `anchor` is where the range started.
    private(set) var cursor: URL?
    @ObservationIgnored private(set) var anchor: URL?
    /// Rows in display order (set by Store), to find the range's far end.
    @ObservationIgnored var order: (() -> [URL])?
    var sortOrder = [KeyPathComparator(\FileItem.name, comparator: .localizedStandard)]
    private(set) var error: String?
    private(set) var loaded = false
    private(set) var loading = false
    private(set) var back: [URL] = []
    private(set) var forward: [URL] = []
    /// Bumped to scroll the table to the selection after navigating.
    private(set) var scrollRequest = 0

    // Expanded folders (shown inline, indented, like Finder's list view).
    private(set) var expanded = Set<URL>()
    /// Listings of expanded folders; a folder is "loading" while expanded but missing here.
    private(set) var children: [URL: [FileItem]] = [:]
    @ObservationIgnored private var depths: [URL: Int] = [:]

    // Disk usage mode (nnn -Td): folder sizes, largest first.
    var duMode: Bool {
        didSet {
            UserDefaults.standard.set(duMode, forKey: "du-\(side.rawValue)")
            if duMode { startDU() } else { stopDU() }
        }
    }
    private(set) var duSizes: [URL: DUSize] = [:]
    private(set) var duScanning = false
    private(set) var duDone = 0
    private(set) var duCount = 0

    @ObservationIgnored private var watcher: DirectoryWatcher?
    /// Other drives' trash folders, while this pane shows the Trash.
    @ObservationIgnored private var extraWatchers: [DirectoryWatcher] = []
    @ObservationIgnored private var watcherURL: URL?
    @ObservationIgnored private var loadToken = 0
    @ObservationIgnored private var duTask: Task<Void, Never>?
    /// Rows whose size is outdated (something changed inside); re-measured while the old size stays shown.
    @ObservationIgnored private var duStale = Set<URL>()
    @ObservationIgnored private var duRefreshTimer: DispatchWorkItem?
    @ObservationIgnored private var lastDURefresh = Date.distantPast
    /// The running scan only refreshes known sizes (no "scanning %" in the footer).
    private(set) var duRefreshOnly = false

    init(side: Side, url: URL) {
        self.side = side
        self.url = url
        duMode = UserDefaults.standard.bool(forKey: "du-\(side.rawValue)")
        viewMode = ViewMode(rawValue: UserDefaults.standard.string(forKey: "view-\(side.rawValue)") ?? "") ?? .list
    }

    // MARK: View mode

    enum ViewMode: String { case list, thumbnails }

    /// List (table) or thumbnail grid. Only the file listing changes.
    var viewMode: ViewMode = .list {
        didSet {
            UserDefaults.standard.set(viewMode.rawValue, forKey: "view-\(side.rawValue)")
            if viewMode == .thumbnails { collapseAll() } // the grid shows one level
        }
    }
    /// Columns currently shown by the grid (for ↑/↓).
    @ObservationIgnored var gridColumns = 1

    func collapseAll() {
        expanded = []
        children = [:]
    }

    // MARK: Web page mode

    var isWeb: Bool { url.isWeb }
    /// Set by the store: where downloads go, and what to do when one starts/finishes.
    @ObservationIgnored var downloadFolder: () -> URL = { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads") }
    @ObservationIgnored var onDownload: (String, URL?) -> Void = { _, _ in }
    @ObservationIgnored private var webController: WebController?

    /// Created on first use (a web view is heavy) and kept, so going back to the page is instant.
    var web: WebController {
        if let w = webController { return w }
        let w = WebController()
        w.onURLChange = { [weak self] u in self?.pageMoved(to: u) }
        w.downloadFolder = { [weak self] in self?.downloadFolder() ?? FileManager.default.homeDirectoryForCurrentUser }
        w.onDownload = { [weak self] msg, saved in self?.onDownload(msg, saved) }
        webController = w
        return w
    }

    /// The page followed a link: the pane shows that address (no reload, no extra history entry).
    private func pageMoved(to u: URL) {
        guard isWeb, u.isWeb, u != url else { return }
        url = u
        onLocationChange()
    }
    /// Set by the store: saves the open tabs when a web page moves on its own.
    @ObservationIgnored var onLocationChange: () -> Void = {}

    /// Find Duplicates results shown in this tab instead of the folder listing (nil: a normal tab).
    var duplicates: DuplicateSession?

    // MARK: Files in Subfolders (⌘B)

    /// Lists every file below the folder in one flat list (see FlatView.swift).
    var flat = false {
        didSet {
            guard flat != oldValue else { return }
            if flat { collapseAll() } else { flatWatcher = nil }
            items = []; itemsByName = [:]; loaded = false
            reload(scroll: true)
        }
    }
    /// The flat list is still being filled.
    private(set) var flatListing = false
    /// The flat list stopped at FlatListing.limit.
    private(set) var flatTruncated = false
    @ObservationIgnored private var flatWatcher: TreeWatcher?
    /// The folder the flat list was made for.
    @ObservationIgnored private var flatRoot: URL?
    @ObservationIgnored private var flatDirs = Set<String>()
    @ObservationIgnored private var flatPending = Set<String>()
    @ObservationIgnored private var flatRescan = false
    @ObservationIgnored private var flatTimer: DispatchWorkItem?
    /// Set by the store: whether hidden files are listed.
    @ObservationIgnored var showHiddenNow: () -> Bool = { false }

    /// Closing the tab: stop background work.
    func close() {
        flatWatcher = nil
        duplicates?.cancel()
        stopDU()
        watcher = nil
        extraWatchers = []
        webController?.webView.stopLoading()
    }

    /// Short name for a tab.
    var tabTitle: String {
        if duplicates != nil { return "Duplicates" }
        if isWeb { return url.host ?? url.absoluteString }
        if url.isRootFolder { return isRemote ? (url.host ?? "/") : (FileManager.default.displayName(atPath: "/")) }
        if url.isFileURL, url.path == FileManager.default.homeDirectoryForCurrentUser.path { return NSUserName() }
        return url.lastPathComponent
    }

    var isRemote: Bool { url.isRemote }

    /// Sorting thousands of names on every redraw (each step of a window resize) is costly,
    /// so the last result is reused while nothing it depends on has changed.
    private struct VisibleKey: Equatable {
        let items: [FileItem], du: [URL: DUSize], showHidden: Bool, search: String
        let apparent: Bool, duMode: Bool, sort: [KeyPathComparator<FileItem>]
        let expanded: Set<URL>, children: [URL: [FileItem]]
    }
    @ObservationIgnored private var visibleCache: (key: VisibleKey, rows: [FileItem])?

    func visible(showHidden: Bool, search: String, apparent: Bool = false) -> [FileItem] {
        let key = VisibleKey(items: items, du: duSizes, showHidden: showHidden, search: search,
                             apparent: apparent, duMode: duMode, sort: sortOrder,
                             expanded: expanded, children: children)
        if let c = visibleCache, c.key == key { return c.rows }
        let rows = computeVisible(showHidden: showHidden, search: search, apparent: apparent)
        visibleCache = (key, rows)
        return rows
    }

    /// Rows in display order: each expanded folder is followed by its (sorted) contents.
    private func computeVisible(showHidden: Bool, search: String, apparent: Bool) -> [FileItem] {
        var rows: [FileItem] = []
        var depth: [URL: Int] = [:]
        func add(_ level: [FileItem], _ d: Int) {
            for item in sortLevel(level, showHidden: showHidden, search: search, apparent: apparent) {
                rows.append(item)
                depth[item.url] = d
                if item.isDir, expanded.contains(item.url), let kids = children[item.url] { add(kids, d + 1) }
            }
        }
        add(items, 0)
        depths = depth
        return rows
    }

    /// 0 for the folder's own items, 1 inside an expanded folder, …
    func depth(_ url: URL) -> Int { depths[url] ?? 0 }

    private func sortLevel(_ level: [FileItem], showHidden: Bool, search: String, apparent: Bool) -> [FileItem] {
        var list = showHidden ? level : level.filter { !$0.isHidden }
        let q = search.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { list = list.filter { $0.name.localizedCaseInsensitiveContains(q) } }
        if duMode && !isRemote && !flat {
            // Largest first, folders and files mixed (like nnn); unscanned folders last.
            return list.sorted {
                let a = duSize($0, apparent: apparent) ?? -1, b = duSize($1, apparent: apparent) ?? -1
                return a != b ? a > b : $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
        // Ties (folders' sizes, equal dates or kinds) by name: Swift's sort isn't stable, so equal
        // rows changed places on every re-sort (expanding a folder made it jump and come back).
        let order = sortOrder
        list.sort { a, b in
            for c in order {
                switch c.compare(a, b) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame: continue
                }
            }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        // Folders first, whatever the sort column.
        return list.filter(\.isDir) + list.filter { !$0.isDir }
    }

    private func trackCursor(old: Set<URL>) {
        if selection.count <= 1 { cursor = selection.first; anchor = selection.first; return }
        let added = selection.subtracting(old)
        if added.count == 1 { cursor = added.first; return }
        if added.isEmpty, let c = cursor, selection.contains(c) { return }
        // A range was added, or the cursor's item was deselected (the range shrank): the cursor is
        // the selected row farthest from the anchor, on the side the cursor was on.
        let rows = order?() ?? []
        let pos = Dictionary(rows.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let candidates = added.isEmpty ? selection : added
        let ref = anchor.flatMap { pos[$0] } ?? cursor.flatMap { pos[$0] } ?? 0
        let side = cursor.flatMap { pos[$0] }.map { $0 >= ref ? 1 : -1 } ?? 1
        cursor = candidates.compactMap { u in pos[u].map { (u, $0) } }
            .filter { added.isEmpty ? ($0.1 - ref) * side >= 0 : true }
            .max { abs($0.1 - ref) < abs($1.1 - ref) }?.0 ?? cursor
    }

    /// Shift+Arrow in the thumbnail grid: moves the cursor and selects anchor…cursor.
    func extendSelection(by delta: Int, in rows: [URL]) {
        guard !rows.isEmpty else { return }
        let a = anchor.flatMap { rows.firstIndex(of: $0) } ?? 0
        let c = cursor.flatMap { rows.firstIndex(of: $0) } ?? a
        let n = min(max(c + delta, 0), rows.count - 1)
        let keepAnchor = rows[a]
        selection = Set(rows[min(a, n)...max(a, n)])
        anchor = keepAnchor
        cursor = rows[n]
        requestScroll()
    }

    var selectedItems: [FileItem] { allItems.filter { selection.contains($0.url) } }

    /// The folder's items plus the contents of expanded folders.
    var allItems: [FileItem] {
        guard !expanded.isEmpty else { return items }
        var out = items
        for dir in expanded { out += children[dir] ?? [] }
        return out
    }

    func item(_ url: URL) -> FileItem? { allItems.first { $0.url == url } }

    // MARK: Files in Subfolders listing

    /// Lists the whole tree in the background. The first time, files show as they come; `quiet`
    /// (⌘R, Hidden files) keeps the current list on screen and swaps in the new one when done.
    private func reloadFlat(scroll: Bool, quiet: Bool) {
        loadToken += 1
        let token = loadToken
        let root = url.resolvingSymlinksInPath()
        let showHidden = showHiddenNow()
        watcher = nil; extraWatchers = []; watcherURL = nil
        flatRoot = url
        if !quiet {
            flatWatcher = nil
            loading = true
            flatListing = true
            flatTruncated = false
            items = []
            itemsByName = [:]
            error = nil
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            let r = FlatListing.scan(root, root: root, showHidden: showHidden, batch: { chunk in
                guard !quiet else { return }
                Task { @MainActor [weak self] in
                    guard let self, token == self.loadToken else { return }
                    self.items += chunk
                    if !self.loaded { self.loaded = true } // usable while it fills
                }
            })
            await MainActor.run { [weak self] in
                guard let self, token == self.loadToken else { return }
                self.items = r.files
                self.itemsByName = Dictionary(r.files.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
                self.flatDirs = r.dirs
                self.flatTruncated = r.truncated
                self.flatListing = false
                self.loaded = true
                self.loading = false
                let present = Set(r.files.map(\.url))
                self.selection.formIntersection(present)
                if scroll { self.scrollMinimal = false; self.scrollRequest += 1 }
                self.flatWatcher = TreeWatcher(root) { [weak self] dirs, rescan in self?.flatChanged(dirs, rescan: rescan) }
            }
        }
    }

    /// Removes items from the flat list right away (files just trashed); the watcher confirms later.
    /// Drops items from the list at once (they were trashed or moved); the next reload confirms it.
    func forget(_ urls: Set<URL>) {
        guard !urls.isEmpty else { return }
        let gone = Set(urls.map(\.path))
        items.removeAll { gone.contains($0.url.path) }
        itemsByName = Dictionary(items.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// FSEvents: collects changed folders for a moment, then updates only those.
    private func flatChanged(_ dirs: [String], rescan: Bool) {
        guard flat, !flatListing else { return }
        flatPending.formUnion(dirs)
        flatRescan = flatRescan || rescan || flatPending.count > 200
        flatTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.applyFlatChanges() }
        flatTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func applyFlatChanges() {
        let dirs = Array(flatPending), rescan = flatRescan
        flatPending = []; flatRescan = false
        if rescan { reloadFlat(scroll: false, quiet: true); return }
        let token = loadToken
        let known = flatDirs, root = url.resolvingSymlinksInPath(), showHidden = showHiddenNow()
        Task.detached(priority: .userInitiated) { [weak self] in
            let u = FlatListing.update(changed: dirs, knownDirs: known, root: root, showHidden: showHidden)
            await MainActor.run { [weak self] in
                guard let self, token == self.loadToken, self.flat else { return }
                func under(_ path: String, _ tree: String) -> Bool { path == tree || path.hasPrefix(tree + "/") }
                var list = self.items.filter { f in
                    let parent = f.url.deletingLastPathComponent().path
                    return !u.removeParents.contains(parent) && !u.removeTrees.contains { under(parent, $0) }
                }
                let have = Set(list.map(\.url))
                list += u.add.filter { !have.contains($0.url) }
                self.flatDirs = self.flatDirs.filter { d in !u.removeTrees.contains { under(d, $0) } }.union(u.dirsAdded)
                for f in list where self.itemsByName[f.name]?.modified != f.modified { IconCache.forget(f.url) }
                self.items = list
                self.itemsByName = Dictionary(list.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
                self.selection.formIntersection(Set(list.map(\.url)))
            }
        }
    }

    // MARK: Expand / collapse

    func isExpanded(_ url: URL) -> Bool { expanded.contains(url) }

    func expand(_ folder: FileItem) {
        guard folder.isDir, !expanded.contains(folder.url) else { return }
        expanded.insert(folder.url)
        loadChildren(folder.url)
    }

    /// Collapsing also collapses everything inside, and moves a hidden selection up to the folder.
    func collapse(_ url: URL) {
        let prefix = url.path.hasSuffix("/") ? url.path : url.path + "/"
        let inside: (URL) -> Bool = { $0.path.hasPrefix(prefix) && $0.scheme == url.scheme && $0.host == url.host }
        expanded = expanded.filter { $0 != url && !inside($0) }
        children = children.filter { $0.key != url && !inside($0.key) }
        if selection.contains(where: inside) {
            selection = selection.filter { !inside($0) }.union([url])
        }
    }

    func toggleExpanded(_ folder: FileItem) {
        if expanded.contains(folder.url) { collapse(folder.url) } else { expand(folder) }
    }

    private func loadChildren(_ dir: URL) {
        Task.detached(priority: .userInitiated) {
            let list = (try? FileItem.list(dir)) ?? []
            await MainActor.run { [weak self] in
                guard let self, self.expanded.contains(dir) else { return }
                if self.children[dir] != list { self.children[dir] = list }
            }
        }
    }

    /// Scanned size; plain files fall back to their listed size. nil = folder not scanned yet.
    func duSize(_ item: FileItem, apparent: Bool) -> Int64? {
        if let s = duSizes[item.url] { return s.value(apparent: apparent) }
        // Folders inside expanded folders: sizes from the scan of their parent.
        if item.isDir, item.url.isFileURL, let s = DUCache.shared.get(item.url.path) { return s.value(apparent: apparent) }
        return item.isDir ? nil : max(item.size, 0)
    }

    /// Total of everything in the folder (hidden items included, like du).
    func duTotal(apparent: Bool) -> Int64 {
        items.reduce(Int64(0)) { $0 + (duSize($1, apparent: apparent) ?? 0) }
    }

    /// Scans children that don't have a size yet (all of them with `rescan`).
    func startDU(rescan: Bool = false) {
        guard duMode, !flat, url.isFileURL, loaded, error == nil else { return }
        DUWatcher.shared.watch(url.path)
        if rescan {
            DUCache.shared.invalidateTree(url.path)
            duSizes = [:]
            duStale = []
        }
        let todo = items.filter { duSizes[$0.url] == nil || duStale.contains($0.url) }
            .sorted { !$0.isDir && $1.isDir } // files first: instant
        duRefreshOnly = !todo.contains { duSizes[$0.url] == nil }
        duTask?.cancel()
        duCount = items.count
        duDone = items.count - todo.count
        guard !todo.isEmpty else { duScanning = false; return }
        duScanning = true
        let dir = url
        duTask = Task.detached(priority: .utility) {
            let walker = DiskUsageWalker(root: dir, isCancelled: { Task.isCancelled })
            var batch: [(URL, DUSize)] = []
            var lastFlush = Date()
            for item in todo {
                if Task.isCancelled { return }
                let size = walker.size(of: item.url)
                // A cancelled walk returns what it had counted so far: never show that.
                if Task.isCancelled { return }
                batch.append((item.url, size))
                // Folders report as they finish; files are batched.
                if item.isDir || Date().timeIntervalSince(lastFlush) > 0.2 {
                    let done = batch
                    batch = []
                    lastFlush = Date()
                    await MainActor.run { [weak self] in self?.applyDU(done, dir: dir) }
                }
            }
            let rest = batch
            await MainActor.run { [weak self] in
                guard let self, self.url == dir else { return }
                self.applyDU(rest, dir: dir)
                self.duScanning = false
                self.duRefreshOnly = false
                if !Task.isCancelled {
                    let total = self.items.reduce(DUSize()) { $0 + (self.duSizes[$1.url] ?? DUSize()) }
                    DUCache.shared.set(dir.path, total)
                    // Changes reported while scanning: measured again after a pause.
                    if self.items.contains(where: { self.duStale.contains($0.url) }) { self.scheduleDURefresh() }
                }
            }
        }
    }

    private func applyDU(_ results: [(URL, DUSize)], dir: URL) {
        guard url == dir else { return }
        for (u, s) in results {
            if duSizes[u] != s { duSizes[u] = s }
            duStale.remove(u)
        }
        duDone = min(duCount, duDone + results.count)
    }

    /// Something changed inside these rows (reported by the file system watcher).
    func markDUStale(_ urls: Set<URL>) {
        guard duMode, !urls.isEmpty else { return }
        duStale.formUnion(urls)
        scheduleDURefresh()
    }

    /// Test hook: behave as the active app (a copy started from a terminal isn't).
    private static let assumeActive = ProcessInfo.processInfo.environment["KINDER_ASSUME_ACTIVE"] != nil

    /// Re-measures changed rows at most every 5 seconds, and only while Kinder is the active app:
    /// a busy folder like ~/Library changes every second and kept a core busy re-measuring.
    private func scheduleDURefresh() {
        guard duRefreshTimer == nil else { return }
        let wait = max(0.5, 5 - Date().timeIntervalSince(lastDURefresh))
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.duRefreshTimer = nil
            guard self.duMode, !self.duStale.isEmpty else { return }
            if self.duScanning || !(NSApp.isActive || Self.assumeActive) { self.scheduleDURefresh(); return } // try again later
            self.lastDURefresh = Date()
            self.startDU()
        }
        duRefreshTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    private func stopDU() {
        duTask?.cancel()
        duTask = nil
        duScanning = false
    }

    /// Shows `newURL`. `select` picks a row afterwards (e.g. the folder we came up from).
    func go(_ newURL: URL, select: URL? = nil, history: Bool = true) {
        let newURL = newURL.normalized
        if history, newURL != url {
            back.append(url)
            forward.removeAll()
        }
        let changed = newURL != url
        // Going somewhere else leaves the Duplicates results (the tab becomes a folder again).
        if changed, let d = duplicates { d.cancel(); duplicates = nil }
        url = newURL
        if changed {
            items = []
            itemsByName = [:]
            loaded = false
            error = nil
            stopDU()
            duSizes = [:]
            expanded = []
            children = [:]
        }
        selection = select.map { [$0.normalized] } ?? (changed ? [] : selection)
        if changed { watcher = nil; extraWatchers = []; watcherURL = nil; flatWatcher = nil }
        reload(scroll: true)
    }

    /// True when the last scroll request came from stepping through rows (scroll as little as possible).
    private(set) var scrollMinimal = false

    func requestScroll() {
        scrollMinimal = true
        scrollRequest += 1
    }

    func goBack() -> URL? {
        guard let prev = back.popLast() else { return nil }
        forward.append(url)
        return prev
    }

    func goForward() -> URL? {
        guard let next = forward.popLast() else { return nil }
        back.append(url)
        return next
    }

    /// `rescanDU` (⌘R) recomputes every folder size in disk usage mode.
    func reload(scroll: Bool = false, rescanDU: Bool = false) {
        if isWeb {
            items = []
            itemsByName = [:]
            error = nil
            loaded = true
            if web.webView.url == url { if !scroll { web.webView.reload() } } else { web.load(url) }
            return
        }
        if flat && url.isFileURL {
            // Already showing this tree: the tree watcher keeps it current, so a reload after an
            // action (trash, copy, rename…) changes nothing visible. ⌘R (rescanDU) reads the tree
            // again quietly, keeping the list on screen until the new one is ready.
            if flatRoot == url, loaded, !flatListing {
                if rescanDU { reloadFlat(scroll: false, quiet: true) }
                if scroll { scrollMinimal = false; scrollRequest += 1 }
                return
            }
            reloadFlat(scroll: scroll, quiet: false)
            return
        }
        // Something here may have changed, so totals of this folder and its parents are stale.
        if url.isFileURL { DUCache.shared.invalidateUp(url.path) }
        loadToken += 1
        let token = loadToken
        let dir = url
        loading = true
        let needWatcher = dir.isFileURL && watcherURL != dir
        Task.detached(priority: .userInitiated) {
            let result = Result { try FileItem.list(dir) }
            // Opened here, not on the main thread: it can wait on a privacy prompt.
            let fd = needWatcher ? DirectoryWatcher.openFolder(dir) : -1
            // The Trash also shows other drives' trash folders: watch those too.
            let extraFDs = needWatcher && TrashFolders.isHome(dir) ? TrashFolders.others().map(DirectoryWatcher.openFolder) : []
            let free = dir.isFileURL
                ? (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
                : nil
            await MainActor.run { [weak self] in
                guard let self, token == self.loadToken, self.url == dir else {
                    for f in [fd] + extraFDs where f >= 0 { Darwin.close(f) }
                    return
                }
                if fd >= 0 {
                    self.watcher = DirectoryWatcher(fd: fd) { [weak self] in self?.reload() }
                    self.watcherURL = dir
                    self.extraWatchers = extraFDs.compactMap { DirectoryWatcher(fd: $0) { [weak self] in self?.reload() } }
                }
                if self.freeSpace != free { self.freeSpace = free }
                switch result {
                case .success(let list):
                    for item in list where self.itemsByName[item.name]?.modified != item.modified { IconCache.forget(item.url) }
                    self.items = list
                    self.itemsByName = Dictionary(list.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
                    self.error = nil
                    self.selection.formIntersection(list.map(\.url) + self.expanded.flatMap { self.children[$0] ?? [] }.map(\.url))
                    // Expanded folders that disappeared are dropped; the rest are listed again.
                    let dirs = Set(list.filter(\.isDir).map(\.url))
                    for e in self.expanded where !dirs.contains(e) && !self.expanded.contains(e.parentFolder) { self.collapse(e) }
                    for e in self.expanded { self.loadChildren(e) }
                    let present = Set(list.map(\.url))
                    self.duSizes = self.duSizes.filter { present.contains($0.key) }
                case .failure(let err):
                    self.items = []
                    self.itemsByName = [:]
                    let code = (err as NSError).code
                    if dir.isFileURL, code == NSFileReadNoPermissionError || code == NSFileReadUnknownError {
                        // Protected places (cloud folders, other apps' data, removable drives) need permission.
                        self.error = err.localizedDescription + "\n\nmacOS hasn't given Kinder access here. Allow it in System Settings › Privacy & Security › Files & Folders (or Full Disk Access), then press ⌘R."
                    } else {
                        self.error = err.localizedDescription
                    }
                }
                self.loaded = true
                self.loading = false
                if scroll {
                    self.scrollMinimal = false
                    self.scrollRequest += 1
                }
                self.startDU(rescan: rescanDU)
            }
        }
    }

    /// Free space on the folder's volume. Looked up in the background on each load:
    /// the "important usage" figure takes ~9 ms, far too slow for every redraw.
    private(set) var freeSpace: Int64?
}

// MARK: - Store

struct UndoEntry {
    let label: String
    let undo: () throws -> Void
}

@MainActor @Observable
final class Store {
    /// Open tabs per side; `left` / `right` are each side's selected tab.
    private(set) var tabs: [Side: [Pane]] = [.left: [], .right: []]
    private(set) var tabIndex: [Side: Int] = [.left: 0, .right: 0]
    var left: Pane { pane(.left) }
    var right: Pane { pane(.right) }
    var active: Side = .left
    var search = ""
    var showHidden = UserDefaults.standard.bool(forKey: "showHidden") {
        didSet {
            UserDefaults.standard.set(showHidden, forKey: "showHidden")
            for p in allPanes where p.flat && p.loaded { p.reload(rescanDU: true) } // hidden files are left out while listing
        }
    }

    /// ⌘B: every file below the folder in one list, or back to the normal view.
    func toggleFlat(_ side: Side) {
        let p = pane(side)
        guard !p.isWeb, p.duplicates == nil else { NSSound.beep(); return }
        guard p.url.isFileURL else { NSSound.beep(); flash("Files in Subfolders works on this Mac's folders, not on servers yet"); return }
        p.flat.toggle()
        save(side)
    }
    /// Window background theme (View → Theme).
    var theme = Theme(rawValue: UserDefaults.standard.string(forKey: "theme") ?? "") ?? .plain {
        didSet {
            UserDefaults.standard.set(theme.rawValue, forKey: "theme")
            theme.applyAppearance()
        }
    }
    var syncBrowsing = UserDefaults.standard.bool(forKey: "syncBrowsing") {
        didSet { UserDefaults.standard.set(syncBrowsing, forKey: "syncBrowsing") }
    }
    /// Two panes side by side; off by default (one pane fills the window).
    var split = UserDefaults.standard.bool(forKey: "split") {
        didSet { UserDefaults.standard.set(split, forKey: "split") }
    }
    var compare = UserDefaults.standard.bool(forKey: "compare") {
        didSet { UserDefaults.standard.set(compare, forKey: "compare") }
    }
    /// Disk usage mode shows file lengths instead of space used on disk (nnn's `a` vs `d`).
    var duApparent = UserDefaults.standard.bool(forKey: "duApparent") {
        didSet { UserDefaults.standard.set(duApparent, forKey: "duApparent") }
    }
    var favorites: [URL] = Store.loadFavorites() {
        didSet { UserDefaults.standard.set(favorites.map { $0.isFileURL ? $0.path : $0.absoluteString }, forKey: "favorites") }
    }
    var servers: [SFTPHost] = Store.loadServers() {
        didSet {
            if let data = try? JSONEncoder().encode(servers) { UserDefaults.standard.set(data, forKey: "servers") }
        }
    }
    var volumes: [URL] = []
    private(set) var volumeNames: [URL: String] = [:]
    /// Free and total bytes per mounted drive, refreshed in the background.
    private(set) var volumeSpace: [URL: (free: Int64, total: Int64)] = [:]
    @ObservationIgnored private var spaceTask: Task<Void, Never>?
    var searchFocusRequest = 0
    /// Optional folder tree panel (off by default).
    let tree = FolderTree()
    /// The sidebar (⌃⌘S), and its sections folded by clicking their titles.
    var showSidebar = UserDefaults.standard.object(forKey: "showSidebar") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showSidebar, forKey: "showSidebar") }
    }
    var collapsedSections = Set(UserDefaults.standard.stringArray(forKey: "collapsedSections") ?? []) {
        didSet { UserDefaults.standard.set(Array(collapsedSections), forKey: "collapsedSections") }
    }
    func isCollapsed(_ section: String) -> Bool { collapsedSections.contains(section) }
    func toggleSection(_ section: String) {
        if collapsedSections.contains(section) { collapsedSections.remove(section) } else { collapsedSections.insert(section) }
    }

    var showTree = UserDefaults.standard.bool(forKey: "showTree") {
        didSet { UserDefaults.standard.set(showTree, forKey: "showTree") }
    }
    /// The folder tree has keyboard focus (its folder is what ⌦ deletes); a click in a pane ends it.
    var treeFocused = false
    /// Preview panel on the right; off unless toggled (⇧⌘P).
    var showPreview = UserDefaults.standard.bool(forKey: "showPreview") {
        didSet { UserDefaults.standard.set(showPreview, forKey: "showPreview") }
    }
    /// Thumbnail cell size in points (⌘+ / ⌘−).
    var thumbSize = UserDefaults.standard.object(forKey: "thumbSize") as? Double ?? 128 {
        didSet { UserDefaults.standard.set(thumbSize, forKey: "thumbSize") }
    }

    /// Bumped when system-level choices change (default browser, terminal app) so menus refresh.
    var defaultBrowserVersion = 0
    /// The running store, for files and folders other apps ask us to open.
    @MainActor static weak var current: Store?
    @MainActor static var pendingOpen: [URL] = []
    /// Asks ContentView to move keyboard focus to a pane's table.
    var focusRequest = 0
    var showSync = false
    let lan = LanSharing()
    /// Server being added (new id) or edited in the server sheet.
    var editingServer: SFTPHost?
    var renameTarget: URL?
    /// Batch Rename sheet: the items, in the order shown.
    var batchRename: BatchRenameRequest?
    /// Saved shell commands (the terminal button's menu).
    let commands = CommandLibrary()
    var notice: String?
    @ObservationIgnored private var shownPermissionHelp = false
    var busy: String?
    /// 0...1 while a copy/move/sync runs (nil = no measurable progress), with "1.2 of 4.5 GB · 1 min left".
    var progress: Double?
    var progressDetail: String?
    /// Panes showing a destination folder of the running operation; they draw a thin progress line.
    var progressSides = Set<Side>()
    var banner: String?
    private(set) var undoStack: [UndoEntry] = []

    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var bannerTask: Task<Void, Never>?
    @ObservationIgnored private var opTask: Task<Void, Never>?

    init() {
        let d = UserDefaults.standard
        let home = FileManager.default.homeDirectoryForCurrentUser
        func saved(_ key: String, _ fallback: URL) -> URL {
            guard let s = d.string(forKey: key) else { return fallback }
            if s.hasPrefix("sftp://") || s.hasPrefix("http://") || s.hasPrefix("https://"), let u = URL(string: s) { return u }
            let u = s.hasPrefix("file://") ? URL(string: s) : URL(fileURLWithPath: s)
            // Not checked here: looking inside Downloads/Documents… may wait on a privacy prompt.
            // A folder that's gone shows its error in the pane.
            guard let u else { return fallback }
            return u
        }
        for side in Side.allCases {
            let key = side == .left ? "leftPath" : "rightPath"
            let current = saved(key, side == .left ? home : home.appendingPathComponent("Downloads"))
            let list = (d.stringArray(forKey: "tabs-\(side.rawValue)") ?? []).compactMap { s -> URL? in
                s.hasPrefix("/") ? URL(fileURLWithPath: s) : URL(string: s)
            }
            if list.isEmpty {
                tabs[side] = [makePane(side, current)]
                tabIndex[side] = 0
            } else {
                tabs[side] = list.map { makePane(side, $0) }
                // Tabs that showed Files in Subfolders open that way again.
                let flats = d.array(forKey: "tabsFlat-\(side.rawValue)") as? [Bool] ?? []
                for (p, f) in zip(tabs[side]!, flats) where f && p.url.isFileURL { p.flat = true }
                tabIndex[side] = min(max(0, d.integer(forKey: "tabIndex-\(side.rawValue)")), list.count - 1)
            }
            // Only the tab on show is listed now; the others load when selected.
            pane(side).go(pane(side).url, history: false)
        }
        Store.current = self
        DUWatcher.shared.onChange = { [weak self] paths in self?.diskChanged(paths) }
        if !Store.pendingOpen.isEmpty {
            let urls = Store.pendingOpen
            Store.pendingOpen = []
            DispatchQueue.main.async { [weak self] in self?.reveal(urls) }
        }
        refreshVolumes()
        startVolumeSpaceTimer()
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshVolumes() }
            }
        }
    }

    func pane(_ side: Side) -> Pane {
        let list = tabs[side] ?? []
        return list[min(tabIndex[side] ?? 0, list.count - 1)]
    }
    func tabs(_ side: Side) -> [Pane] { tabs[side] ?? [] }
    func selectedTab(_ side: Side) -> Int { tabIndex[side] ?? 0 }
    /// Every open tab on both sides.
    var allPanes: [Pane] { tabs(.left) + tabs(.right) }

    private func makePane(_ side: Side, _ url: URL) -> Pane {
        let p = Pane(side: side, url: url)
        p.order = { [weak self] in self?.visible(side).map(\.url) ?? [] }
        p.showHiddenNow = { [weak self] in self?.showHidden ?? false }
        // Web pages download into the other pane's folder when it shows a local one.
        p.downloadFolder = { [weak self] in
            guard let self else { return FileManager.default.homeDirectoryForCurrentUser }
            let other = self.pane(side.other)
            return self.split && other.url.isFileURL ? other.url
                : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        }
        p.onDownload = { [weak self] message, saved in
            guard let self else { return }
            self.flash(message)
            if let saved {
                for q in self.allPanes where q.loaded && q.url == saved.deletingLastPathComponent().normalized {
                    q.go(q.url, select: saved, history: false)
                }
            }
        }
        p.onLocationChange = { [weak self] in self?.save(side) }
        return p
    }

    // MARK: Tabs

    /// Opens a tab after the current one (on `url`, or the same folder) and shows it.
    func newTab(_ side: Side, url: URL? = nil) {
        if side == .right && !split { split = true }
        let p = makePane(side, url ?? pane(side).url)
        let at = selectedTab(side) + 1
        tabs[side, default: []].insert(p, at: at)
        tabIndex[side] = at
        p.go(p.url, history: false)
        active = side
        save(side)
        focusRequest += 1
    }

    func selectTab(_ side: Side, _ index: Int) {
        guard tabs(side).indices.contains(index) else { return }
        tabIndex[side] = index
        let p = pane(side)
        if !p.loaded && !p.loading { p.go(p.url, history: false) }
        active = side
        save(side)
        focusRequest += 1
    }

    /// Next (+1) or previous (−1) tab, wrapping around.
    func cycleTab(_ side: Side, by delta: Int) {
        let n = tabs(side).count
        guard n > 1 else { NSSound.beep(); return }
        selectTab(side, ((selectedTab(side) + delta) % n + n) % n)
    }

    /// The last tab of a side can't be closed (close the pane with ⌘\\ instead).
    func closeTab(_ side: Side, _ index: Int? = nil) {
        let i = index ?? selectedTab(side)
        guard tabs(side).count > 1, tabs(side).indices.contains(i) else { NSSound.beep(); return }
        let p = tabs[side]![i]
        tabs[side]!.remove(at: i)
        p.close()
        let sel = selectedTab(side)
        if i < sel || sel >= tabs(side).count { tabIndex[side] = max(0, sel - 1) }
        selectTab(side, selectedTab(side))
    }

    func closeOtherTabs(_ side: Side, keep index: Int) {
        guard tabs(side).indices.contains(index) else { return }
        let keep = tabs[side]![index]
        for p in tabs(side) where p !== keep { p.close() }
        tabs[side] = [keep]
        selectTab(side, 0)
    }

    /// Drag-to-reorder within a side's tab strip.
    func moveTab(_ side: Side, from: Int, to: Int) {
        guard from != to, tabs(side).indices.contains(from), (0...tabs(side).count).contains(to) else { return }
        let current = pane(side)
        let p = tabs[side]!.remove(at: from)
        tabs[side]!.insert(p, at: to > from ? to - 1 : to)
        tabIndex[side] = tabs(side).firstIndex { $0 === current } ?? 0
        save(side)
    }
    var activePane: Pane { pane(active) }
    var otherPane: Pane { pane(active.other) }

    func visible(_ side: Side) -> [FileItem] {
        pane(side).visible(showHidden: showHidden, search: search, apparent: duApparent)
    }

    // MARK: Disk usage

    func toggleDiskUsage(_ side: Side) {
        let p = pane(side)
        if !p.url.isFileURL && !p.duMode { NSSound.beep(); flash("Disk Usage works on local folders only for now"); return }
        p.duMode.toggle()
        active = side
    }

    /// Size of an item for display/sorting: the scanned size in disk usage mode, else the listed size.
    func displaySize(_ item: FileItem, in side: Side) -> Int64? {
        let p = pane(side)
        if p.duMode && !p.isRemote { return p.duSize(item, apparent: duApparent) }
        return item.isDir ? nil : item.size
    }

    /// Total size of local items if every folder's size is known (from a scan), else nil.
    func knownSize(_ urls: [URL]) -> Int64? {
        var total: Int64 = 0
        for u in urls {
            let item = Side.allCases.lazy.compactMap { self.pane($0).item(u) }.first
            if let s = Side.allCases.lazy.compactMap({ self.pane($0).duSizes[u] }).first {
                total += s.disk
            } else if let item, !item.isDir {
                total += max(item.size, 0)
            } else if let cached = DUCache.shared.get(u.path) {
                total += cached.disk
            } else {
                return nil
            }
        }
        return total
    }

    func diff(_ item: FileItem, in side: Side) -> DiffMark? {
        guard compare, split, !pane(side.other).isWeb else { return nil }
        let other = pane(side.other)
        guard other.loaded, other.error == nil else { return nil }
        if !showHidden, item.isHidden { return nil }
        guard pane(side).depth(item.url) == 0 else { return nil } // Compare looks at the top level only
        return DiffMark.compare(item, other.itemsByName[item.name])
    }

    func diffCounts(_ side: Side) -> [DiffMark: Int] {
        var out: [DiffMark: Int] = [:]
        for item in pane(side).items { if let m = diff(item, in: side) { out[m, default: 0] += 1 } }
        return out
    }

    func server(for url: URL) -> SFTPHost? { servers.first { $0.matches(url) } }

    // MARK: Navigation

    /// Navigates a pane; with sync browsing on, the other pane follows the same relative move.
    func navigate(_ side: Side, to url: URL, select: URL? = nil, history: Bool = true) {
        let p = pane(side)
        let old = p.url

        if side == .right && !split { split = true } // "Open in Other Pane" shows the second pane
        p.go(url, select: select, history: history)
        save(side)
        if syncBrowsing && split { follow(side.other, from: old, to: p.url) }
    }

    private func save(_ side: Side) {
        func string(_ u: URL) -> String { u.isFileURL ? u.path : u.absoluteString }
        let d = UserDefaults.standard
        d.set(string(pane(side).url), forKey: side == .left ? "leftPath" : "rightPath")
        d.set(tabs(side).map { string($0.url) }, forKey: "tabs-\(side.rawValue)")
        d.set(tabs(side).map(\.flat), forKey: "tabsFlat-\(side.rawValue)")
        d.set(selectedTab(side), forKey: "tabIndex-\(side.rawValue)")
    }

    private func follow(_ side: Side, from old: URL, to new: URL) {
        // Only moves within the same location (both local, or the same server) are mirrored.
        guard old.isRemote == new.isRemote, old.host == new.host else { return }
        let o = old.normalized.pathComponents
        let n = new.normalized.pathComponents
        let p = pane(side)
        var target = p.url
        var select: URL?
        if n.count > o.count, Array(n.prefix(o.count)) == o {
            for c in n[o.count...] { target = target.appendingPathComponent(c) }
        } else if o.count > n.count, Array(o.prefix(n.count)) == n {
            for _ in 0..<(o.count - n.count) {
                guard !target.isRootFolder else { return }
                select = target
                target = target.parentFolder
            }
        } else {
            return // unrelated jump (favorite, history…): leave the other pane alone
        }
        if target.isRemote || FileOps.isDirectory(target) {
            p.go(target, select: select)
            save(side)
        } else {
            flash("Sync browsing: no “\(target.lastPathComponent)” in the other pane")
        }
    }

    func goUp(_ side: Side) {
        let p = pane(side)
        guard !p.isWeb, !p.url.isRootFolder else { NSSound.beep(); return }
        navigate(side, to: p.url.parentFolder, select: p.url)
    }

    func goBack(_ side: Side) {
        let p = pane(side)
        if p.isWeb, p.web.canGoBack { p.web.webView.goBack(); return }
        guard let u = p.goBack() else { NSSound.beep(); return }
        navigate(side, to: u, history: false)
    }

    func goForward(_ side: Side) {
        let p = pane(side)
        if p.isWeb, p.web.canGoForward { p.web.webView.goForward(); return }
        guard let u = p.goForward() else { NSSound.beep(); return }
        navigate(side, to: u, history: false)
    }

    /// Return / double-click: enter a folder, open files in their default app.
    func open(_ side: Side, ids: Set<URL>? = nil) {
        let p = pane(side)
        let items = p.allItems.filter { (ids ?? p.selection).contains($0.url) }
        guard !items.isEmpty else { NSSound.beep(); return }
        if items.count == 1, let only = items.first, only.isDir {
            navigate(side, to: only.url)
            return
        }
        // A Finder alias to a folder: go there instead of handing it to Finder.
        if items.count == 1, let only = items.first, only.url.isFileURL,
           (try? only.url.resourceValues(forKeys: [.isAliasFileKey]))?.isAliasFile == true,
           let target = try? URL(resolvingAliasFileAt: only.url), FileOps.isDirectory(target) {
            navigate(side, to: target)
            return
        }
        if p.isRemote {
            openRemote(side, items.filter { !$0.isDir })
            return
        }
        for item in items where !item.isDir { NSWorkspace.shared.open(item.url) }
    }

    /// Downloads remote files to a temporary folder and opens them (symlinks to folders are entered).
    /// Downloads remote files to a temporary folder and opens them (symlinks to folders are entered).
    private func openRemote(_ side: Side, _ items: [FileItem], with app: URL? = nil) {
        guard !items.isEmpty else { return }
        Task { [self] in
            guard let local = await downloadForViewing(items, enterFolders: side) else { return }
            open(local, with: app)
        }
    }

    /// Local copies of remote files (cached in a temp folder); nil if it navigated or failed.
    func downloadForViewing(_ items: [FileItem], enterFolders side: Side? = nil) async -> [URL]? {
        busy = "Downloading \(items.count == 1 ? items[0].name : Format.count(items.count, "file"))…"
        defer { busy = nil }
        var local: [URL] = []
        for item in items {
            let result = await Task.detached { () -> Result<URL?, Error> in
                if item.isSymlink, SFTP.isDirectory(item.url) { return .success(nil) }
                let dst = SFTP.cacheFolder(for: item.url).appendingPathComponent(item.name)
                try? FileManager.default.removeItem(at: dst)
                return Result { try SFTP.download(item.url, to: dst); return dst }
            }.value
            switch result {
            case .success(nil):
                if let side { busy = nil; navigate(side, to: item.url); return nil }
            case .success(let u?): local.append(u)
            case .failure(let e):
                NSSound.beep(); flash("Couldn't download \(item.name): \(e.localizedDescription)"); return nil
            }
        }
        return local
    }

    /// Opens local files, in a given app or each in its default app.
    func open(_ urls: [URL], with app: URL?) {
        guard let app else { urls.forEach { NSWorkspace.shared.open($0) }; return }
        NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error {
                Task { @MainActor in NSSound.beep(); self.flash("Couldn't open: \(error.localizedDescription)") }
            }
        }
    }

    /// →: expand the selected folder; on an expanded folder, step into its first item.
    func rightArrow(_ side: Side) {
        let p = pane(side)
        guard p.selection.count == 1, let url = p.selection.first, let item = p.item(url), item.isDir else {
            NSSound.beep(); return
        }
        if !p.isExpanded(url) { p.expand(item); return }
        let rows = visible(side)
        if let i = rows.firstIndex(where: { $0.url == url }), i + 1 < rows.count, p.depth(rows[i + 1].url) > p.depth(url) {
            p.selection = [rows[i + 1].url]
            p.requestScroll()
        }
    }

    /// ←: collapse an expanded folder; otherwise go to the enclosing folder (the parent row
    /// when inside an expanded folder, else up one level).
    func leftArrow(_ side: Side) {
        let p = pane(side)
        guard p.selection.count == 1, let url = p.selection.first else { goUp(side); return }
        if p.isExpanded(url) { p.collapse(url); return }
        if p.depth(url) > 0 {
            p.selection = [url.parentFolder]
            p.requestScroll()
            return
        }
        goUp(side)
    }

    /// Enter the selected folder (or package contents).
    func enter(_ side: Side, includePackages: Bool = false) {
        let p = pane(side)
        guard p.selection.count == 1, let item = p.selectedItems.first,
              item.isDir || (includePackages && item.isPackage) || (p.isRemote && item.isSymlink)
        else { NSSound.beep(); return }
        navigate(side, to: item.url)
    }

    func refreshVolumes() {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsBrowsableKey],
                                                           options: [.skipHiddenVolumes]) ?? []
        volumes = urls.filter { (try? $0.resourceValues(forKeys: [.volumeIsBrowsableKey]).volumeIsBrowsable) != false }
        volumeNames = Dictionary(uniqueKeysWithValues: volumes.map {
            ($0, (try? $0.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName) ?? $0.lastPathComponent)
        })
        refreshVolumeSpace()
    }

    /// The "important usage" free-space figure (what Finder shows, purgeable space included)
    /// takes ~9 ms per drive, so it's read off the main thread.
    func refreshVolumeSpace() {
        let vols = volumes
        spaceTask?.cancel()
        spaceTask = Task.detached(priority: .utility) { [weak self] in
            var out: [URL: (free: Int64, total: Int64)] = [:]
            for v in vols {
                let r = try? URL(fileURLWithPath: v.path).resourceValues(forKeys: [
                    .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey])
                guard let total = r?.volumeTotalCapacity else { continue }
                let free = r?.volumeAvailableCapacityForImportantUsage ?? Int64(r?.volumeAvailableCapacity ?? 0)
                out[v] = (free, Int64(total))
            }
            if Task.isCancelled { return }
            let result = out
            await MainActor.run { [weak self] in self?.volumeSpace = result }
        }
    }

    /// Keeps the drives' free space current while the app runs.
    func startVolumeSpaceTimer() {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                self?.refreshVolumeSpace()
            }
        }
    }

    private static func loadFavorites() -> [URL] {
        if let paths = UserDefaults.standard.stringArray(forKey: "favorites") {
            return paths.compactMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : URL(string: $0) }
        }
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        return [home] + ["Desktop", "Documents", "Downloads"].map { home.appendingPathComponent($0) }
            + [URL(fileURLWithPath: "/Applications")]
    }

    /// Adds a local or server folder to the sidebar.
    func addFavorite(_ url: URL) {
        let url = url.normalized
        guard !favorites.contains(url) else { flash("Already in Favorites"); return }
        favorites.append(url)
        flash("Added “\(favoriteTitle(url))” to Favorites")
    }

    func favoriteTitle(_ url: URL) -> String {
        if url.isWeb { return (url.host ?? url.absoluteString).replacingOccurrences(of: "www.", with: "") }
        if url.isRootFolder { return url.isRemote ? (url.host ?? "/") : "/" }
        if url.isFileURL, url.path == FileManager.default.homeDirectoryForCurrentUser.normalized.path { return NSUserName() }
        return url.lastPathComponent
    }

    /// ⌃⌘T: the selected folder, or the active pane's folder when no single folder is selected.
    func addSelectionToFavorites(_ side: Side) {
        let p = pane(side)
        let folders = p.selectedItems.filter(\.isDir)
        if folders.isEmpty { addFavorite(p.url) } else { folders.forEach { addFavorite($0.url) } }
    }

    func moveFavorite(_ url: URL, by offset: Int) {
        guard let i = favorites.firstIndex(of: url) else { return }
        let j = i + offset
        guard favorites.indices.contains(j) else { return }
        favorites.swapAt(i, j)
    }

    // MARK: Regex select

    /// Pane showing the ⌘S select-by-pattern bar.
    var regexSelectSide: Side?
    var regexPattern = UserDefaults.standard.string(forKey: "regexPattern") ?? "" {
        didSet { UserDefaults.standard.set(regexPattern, forKey: "regexPattern") }
    }

    func showRegexSelect() { regexSelectSide = active }

    func closeRegexSelect() {
        regexSelectSide = nil
        focusRequest += 1
    }

    /// Visible rows whose name matches (case-insensitive); nil when the pattern is invalid.
    func regexMatches(_ side: Side, pattern: String, kind: SelectPreset.Kind = .any) -> [FileItem]? {
        guard let re = try? NSRegularExpression(pattern: pattern.isEmpty ? ".*" : pattern, options: [.caseInsensitive]) else { return nil }
        let rows = visible(side)
        func size(_ i: FileItem) -> Int64 { displaySize(i, in: side) ?? 0 }
        switch kind {
        case .largerThan(let n): return rows.filter { size($0) > n }
        case .top(let n): return Array(rows.filter { size($0) > 0 }.sorted { size($0) > size($1) }.prefix(n))
        default: break
        }
        return rows.filter { item in
            switch kind {
            case .files where item.isDir, .folders where !item.isDir: return false
            default:
                let ns = item.name as NSString
                return re.firstMatch(in: item.name, range: NSRange(location: 0, length: ns.length)) != nil
            }
        }
    }

    /// Selects the matches; `add` keeps the current selection.
    func applyRegexSelect(_ side: Side, pattern: String, kind: SelectPreset.Kind = .any, add: Bool = false) {
        guard let hits = regexMatches(side, pattern: pattern, kind: kind) else { NSSound.beep(); return }
        let p = pane(side)
        p.selection = Set(hits.map(\.url)).union(add ? p.selection : [])
        if hits.isEmpty { NSSound.beep() }
        flash("Selected \(Format.count(p.selection.count, "item"))")
        regexSelectSide = nil
        active = side
        focusRequest += 1
    }

    func invertSelection(_ side: Side) {
        let p = pane(side)
        p.selection = Set(visible(side).map(\.url)).subtracting(p.selection)
        regexSelectSide = nil
        focusRequest += 1
    }

    func removeFavorite(_ url: URL) { favorites.removeAll { $0 == url } }

    func reloadAll(rescanDU: Bool = false) {
        left.reload(rescanDU: rescanDU)
        right.reload(rescanDU: rescanDU)
        refreshVolumes()
    }

    // MARK: Servers

    private static func loadServers() -> [SFTPHost] {
        guard let data = UserDefaults.standard.data(forKey: "servers"),
              let list = try? JSONDecoder().decode([SFTPHost].self, from: data) else { return [] }
        return list
    }

    func addServer() { editingServer = SFTPHost(name: "", host: "", user: NSUserName()) }

    /// Saves a server; an empty password removes the stored one (key-based login).
    func saveServer(_ host: SFTPHost, password: String, connectTo side: Side?) {
        if let old = servers.first(where: { $0.id == host.id }), old.account != host.account {
            Keychain.setPassword("", account: old.account)
        }
        Keychain.setPassword(password, account: host.account)
        if let i = servers.firstIndex(where: { $0.id == host.id }) { servers[i] = host } else { servers.append(host) }
        if let side { connect(host, in: side) }
    }

    func removeServer(_ host: SFTPHost) {
        Keychain.setPassword("", account: host.account)
        servers.removeAll { $0.id == host.id }
    }

    /// Opens the server's start folder (or the login's home folder) in a pane.
    func connect(_ host: SFTPHost, in side: Side) {
        active = side
        if !host.path.isEmpty {
            navigate(side, to: host.url(host.path))
            focusRequest += 1
            return
        }
        busy = "Connecting to \(host.title)…"
        Task { [self] in
            let result = await Task.detached { Result { try SFTP.home(host.rootURL) } }.value
            busy = nil
            switch result {
            case .success(let home):
                navigate(side, to: host.url(home))
                focusRequest += 1
            case .failure(let e):
                NSSound.beep()
                flash("\(host.title): \(e.localizedDescription)")
            }
        }
    }

    // MARK: Messages

    func flash(_ message: String) {
        notice = message
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    func pushUndo(_ label: String, _ undo: (() throws -> Void)?) {
        if let undo {
            undoStack.append(UndoEntry(label: label, undo: undo))
            if undoStack.count > 50 { undoStack.removeFirst() }
        }
        banner = label
        bannerTask?.cancel()
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { self?.banner = nil }
        }
    }

    /// Whether the banner's action can be undone (remote changes can't).
    var bannerUndoable: Bool { banner != nil && banner == undoStack.last?.label }

    func dismissBanner() {
        bannerTask?.cancel()
        banner = nil
    }

    var undoLabel: String? { undoStack.last?.label }

    func undo() {
        guard let entry = undoStack.popLast() else { NSSound.beep(); return }
        dismissBanner()
        do {
            try entry.undo()
            flash("Undid: \(entry.label)")
        } catch {
            NSSound.beep()
            flash("Couldn't undo: \(error.localizedDescription)")
        }
        reloadAll()
    }

    // MARK: Trash, rename, new folder

    func trashSelection(_ side: Side) {
        let p = pane(side)
        let list = visible(side)
        let doomed = list.filter { p.selection.contains($0.url) }
        guard !doomed.isEmpty else { NSSound.beep(); return }
        if p.isRemote { deleteRemote(side, doomed); return }
        if isInTrash(p.url) { deleteFromTrash(side, doomed); return }
        // Select the row after the last deleted one, so ⌫ can be pressed repeatedly.
        p.selection = nextSelection(after: p.selection, in: list)
        let freed = knownSize(doomed.map(\.url))
        p.forget(Set(doomed.map(\.url))) // gone from the list now; the Trash may take a while (cloud folders)
        trashInBackground(doomed.map(\.url)) { [self] moved, failure in
            if !moved.isEmpty {
                var label = moved.count == 1 ? "Moved “\(moved[0].0.lastPathComponent)” to Trash"
                                             : "Moved \(moved.count) items to Trash"
                if let freed, freed > 0, moved.count == doomed.count { label += ", \(Format.bytes(freed)) freed" }
                pushUndo(label) {
                    for (original, trashed) in moved.reversed() {
                        try FileManager.default.moveItem(at: trashed, to: original)
                    }
                }
            }
            if let failure { NSSound.beep(); flash("Couldn't move to Trash: \(failure.localizedDescription)") }
            reloadAll()
        }
    }

    /// macOS refused a change for privacy reasons (Documents or Desktop synced with iCloud Drive,
    /// other protected folders): say where to allow it, once per launch.
    private func explainNoPermission(_ error: Error) {
        guard !shownPermissionHelp else { return }
        shownPermissionHelp = true
        let alert = NSAlert()
        alert.messageText = "macOS doesn't let Kinder change files here"
        alert.informativeText = error.localizedDescription + "\n\nThis happens in protected folders such as Documents and Desktop, especially when iCloud Drive syncs them. Allow Kinder in System Settings › Privacy & Security › Full Disk Access (or Files & Folders), then quit and reopen Kinder."
        alert.addButton(withTitle: "Open Privacy Settings")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Moves items to the Trash off the main thread. In cloud folders (Dropbox, iCloud Drive,
    /// OneDrive…) macOS waits for the sync app to accept each change, which froze the window.
    func trashInBackground(_ urls: [URL], stopAtError: Bool = true,
                           done: @escaping @MainActor (_ moved: [(URL, URL)], _ failure: Error?) -> Void) {
        let slow = DispatchWorkItem { [weak self] in
            self?.flash("Moving to Trash… waiting for the sync app (Dropbox, iCloud…)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: slow)
        DispatchQueue.global(qos: .userInitiated).async {
            var moved: [(URL, URL)] = []
            var failure: Error?
            for u in urls {
                do { moved.append((u, try FileOps.trash(u))) } catch {
                    failure = error
                    FileOps.logFailure("Move to Trash", u, error)
                    if stopAtError { break }
                }
            }
            DispatchQueue.main.async {
                slow.cancel()
                MainActor.assumeIsolated {
                    if self.notice?.hasPrefix("Moving to Trash…") == true { self.notice = nil }
                    done(moved, failure)
                    if let failure, (failure as NSError).code == NSFileWriteNoPermissionError { self.explainNoPermission(failure) }
                }
            }
        }
    }

    private func nextSelection(after selected: Set<URL>, in list: [FileItem]) -> Set<URL> {
        let lastIndex = list.lastIndex { selected.contains($0.url) } ?? 0
        let next = list[(lastIndex + 1)...].first { !selected.contains($0.url) }
            ?? list[..<lastIndex].last { !selected.contains($0.url) }
        return next.map { [$0.url] } ?? []
    }

    /// Servers have no Trash, so ask first and delete permanently.
    private func deleteRemote(_ side: Side, _ doomed: [FileItem]) {
        let alert = NSAlert()
        alert.messageText = doomed.count == 1 ? "Delete “\(doomed[0].name)” from the server?" : "Delete \(doomed.count) items from the server?"
        alert.informativeText = "Files on the server are deleted immediately. This can't be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let p = pane(side)
        p.selection = nextSelection(after: p.selection, in: visible(side))
        runRemote("Deleting", doomed.count) {
            for item in doomed { try SFTP.remove(item.url, isDir: item.isDir) }
        } done: { [self] error in
            if error == nil { pushUndo(doomed.count == 1 ? "Deleted “\(doomed[0].name)”" : "Deleted \(doomed.count) items", nil) }
        }
    }

    /// Runs blocking sftp work off the main thread with a status-line message, then reloads both panes.
    func runRemote(_ verb: String, _ count: Int, _ work: @escaping @Sendable () throws -> Void,
                           done: @escaping (Error?) -> Void = { _ in }) {
        busy = "\(verb) \(Format.count(count, "item"))…"
        Task { [self] in
            let result = await Task.detached { Result { try work() } }.value
            busy = nil
            var err: Error?
            if case .failure(let e) = result { err = e; NSSound.beep(); flash("\(verb) failed: \(e.localizedDescription)") }
            done(err)
            reloadAll()
        }
    }

    func newFolder(_ side: Side) {
        let p = pane(side)
        if p.isRemote {
            var name = "untitled folder"
            var n = 2
            while p.itemsByName[name] != nil { name = "untitled folder \(n)"; n += 1 }
            let url = p.url.appendingPathComponent(name)
            runRemote("Creating folder", 1) { try SFTP.mkdir(url) } done: { [self] err in
                if err == nil { p.selection = [url.normalized]; renameTarget = url.normalized }
            }
            return
        }
        let url = FileOps.uniqueURL(for: "untitled folder", in: p.url)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            pushUndo("Created “\(url.lastPathComponent)”") { try FileOps.trash(url) }
            p.go(p.url, select: url, history: false)
            renameTarget = url.normalized
        } catch {
            NSSound.beep()
            flash("Couldn't create folder: \(error.localizedDescription)")
        }
    }

    /// Creates an empty "untitled.<ext>" (txt, md) and starts renaming it.
    func newFile(_ side: Side, ext: String) {
        let p = pane(side)
        guard !p.isWeb else { NSSound.beep(); return }
        if p.isRemote {
            var name = "untitled.\(ext)"
            var n = 2
            while p.itemsByName[name] != nil { name = "untitled \(n).\(ext)"; n += 1 }
            let url = p.url.appendingPathComponent(name)
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent(name)
            runRemote("Creating file", 1) {
                try FileManager.default.createDirectory(at: tmp.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: tmp.path, contents: Data())
                defer { try? FileManager.default.removeItem(at: tmp.deletingLastPathComponent()) }
                try SFTP.upload(tmp, to: url)
            } done: { [self] err in
                if err == nil { p.selection = [url.normalized]; renameTarget = url.normalized }
            }
            return
        }
        let url = FileOps.uniqueURL(for: "untitled.\(ext)", in: p.url)
        guard FileManager.default.createFile(atPath: url.path, contents: Data()) else {
            NSSound.beep(); flash("Couldn't create a file in “\(p.url.lastPathComponent)”"); return
        }
        pushUndo("Created “\(url.lastPathComponent)”") { try FileOps.trash(url) }
        p.go(p.url, select: url, history: false)
        renameTarget = url.normalized
    }

    /// F2: one item is renamed in place; several open Batch Rename.
    func beginRename(_ side: Side) {
        let p = pane(side)
        if p.selection.count > 1 { beginBatchRename(side); return }
        guard p.selection.count == 1, let url = p.selection.first else { NSSound.beep(); return }
        renameTarget = url
    }

    func beginBatchRename(_ side: Side) {
        let p = pane(side)
        guard !p.selection.isEmpty, !p.isWeb else { NSSound.beep(); return }
        guard !p.isRemote else { NSSound.beep(); flash("Batch Rename works on this Mac's folders, not on servers yet"); return }
        let shown = visible(side).map(\.url).filter { p.selection.contains($0) }
        let rest = p.selection.subtracting(shown).sorted { $0.path < $1.path }
        batchRename = BatchRenameRequest(side: side, urls: shown + rest)
    }

    func applyBatchRename(_ rows: [RenamePlan.Row], side: Side) {
        do {
            let moves = try BatchRename.apply(rows)
            guard !moves.isEmpty else { return }
            pushUndo("Renamed \(Format.count(moves.count, "item"))") { try BatchRename.undo(moves) }
            let p = pane(side)
            p.go(p.url, select: moves.first?.to, history: false)
            p.selection = Set(moves.map { $0.to.normalized })
            flash("Renamed \(Format.count(moves.count, "item"))")
        } catch {
            NSSound.beep()
            flash("Nothing was renamed: \(error.localizedDescription)")
        }
    }

    func rename(_ url: URL, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != url.lastPathComponent else { return }
        guard !name.contains("/") else { NSSound.beep(); flash("Names can't contain “/”"); return }
        let dest = url.parentFolder.appendingPathComponent(name)
        if url.isRemote {
            if Side.allCases.contains(where: { pane($0).url == url.parentFolder && pane($0).itemsByName[name] != nil }) {
                NSSound.beep(); flash("“\(name)” already exists"); return
            }
            runRemote("Renaming", 1) { try SFTP.rename(url, to: dest) } done: { [self] err in
                if err == nil {
                    for side in Side.allCases where pane(side).url == url.parentFolder { pane(side).selection = [dest.normalized] }
                }
            }
            return
        }
        // Allow case-only renames on case-insensitive volumes.
        if FileOps.exists(dest), dest.path.lowercased() != url.path.lowercased() {
            NSSound.beep(); flash("“\(name)” already exists"); return
        }
        do {
            try FileManager.default.moveItem(at: url, to: dest)
            pushUndo("Renamed to “\(name)”") { try FileManager.default.moveItem(at: dest, to: url) }
            for side in Side.allCases where pane(side).url == dest.parentFolder {
                pane(side).go(pane(side).url, select: dest, history: false)
            }
        } catch {
            NSSound.beep()
            flash("Couldn't rename: \(error.localizedDescription)")
        }
    }

    // MARK: Copy / move

    /// F5 / F6: copy or move the active pane's selection into the other pane's folder.
    func transfer(move: Bool) {
        guard requireSplit("pick the destination folder in the new pane, then press \(move ? "F6" : "F5") again") else { return }
        let items = activePane.selectedItems
        guard !items.isEmpty else { NSSound.beep(); flash("Select something to \(move ? "move" : "copy") first"); return }
        // From Files in Subfolders: keep the folder structure, or put everything in one folder?
        var subfolders: [URL: String] = [:]
        if activePane.flat, items.contains(where: { !$0.subfolder.isEmpty }), !otherPane.url.isRemote {
            let alert = NSAlert()
            alert.messageText = "\(move ? "Move" : "Copy") \(Format.count(items.count, "file")) from subfolders"
            alert.informativeText = "Keep the subfolders they're in (for example “2024/Summer/a.jpg”), or put them all directly into “\(otherPane.url.lastPathComponent)”?"
            alert.addButton(withTitle: "Keep Subfolders")
            alert.addButton(withTitle: "Into One Folder")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn: for i in items where !i.subfolder.isEmpty { subfolders[i.url.normalized] = i.subfolder }
            case .alertSecondButtonReturn: break
            default: return
            }
        }
        transfer(items.map(\.url), to: otherPane.url, move: move,
                 dirs: Set(items.filter(\.isDir).map(\.url)), subfolders: subfolders)
    }

    func copyToPasteboard(_ side: Side) {
        let urls = pane(side).selectedItems.map(\.url)
        guard !urls.isEmpty else { NSSound.beep(); return }
        guard !pane(side).isRemote else { NSSound.beep(); flash("Use F5 / F6 or drag to copy server files"); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(urls as [NSURL])
        flash("Copied \(urls.count == 1 ? "“\(urls[0].lastPathComponent)”" : Format.count(urls.count, "item"))")
    }

    func paste(into side: Side, move: Bool) {
        let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { NSSound.beep(); return }
        transfer(urls, to: pane(side).url, move: move)
    }

    /// Drag and drop into a folder, like Finder: on the same disk it moves, to another disk or a
    /// server it copies. Hold ⌥ to copy, ⌘ to move.
    @discardableResult
    func drop(_ urls: [URL], into dir: URL) -> Bool {
        let dir = dir.normalized
        let urls = urls.map(\.normalized)
        // Let go over the item being dragged, or over the folder it's already in: nothing to do.
        guard !urls.isEmpty, !urls.contains(dir), !urls.allSatisfy({ $0.parentFolder == dir }) else { return false }
        let mods = NSEvent.modifierFlags
        let move: Bool
        if mods.contains(.option) { move = false }
        else if mods.contains(.command) { move = true }
        else {
            move = dir.isFileURL && urls.allSatisfy { $0.isFileURL } &&
                urls.allSatisfy { Self.volume($0).map { v in Self.volume(dir) == v } ?? false }
        }
        transfer(urls, to: dir, move: move)
        return true
    }

    private enum Conflict { case replace, skip, keepBoth }

    /// Copies or moves `urls` (local or sftp) into the folder `dir` (local or sftp).
    /// `dirs` says which remote sources are folders (needed to delete them after a move).
    /// `subfolders`: put these sources into that path below `dir` instead (created as needed).
    func transfer(_ urls: [URL], to dir: URL, move: Bool, dirs: Set<URL> = [], subfolders: [URL: String] = [:]) {
        guard busy == nil else { NSSound.beep(); flash("Wait for the current operation to finish"); return }
        guard !dir.isWeb else { NSSound.beep(); flash("The other pane shows a web page: pick a folder there first"); return }
        let dir = dir.normalized
        let urls = urls.map(\.normalized)
        for u in urls where u.isRemote == dir.isRemote && u.host == dir.host {
            if dir.path == u.path || dir.path.hasPrefix(u.path + "/") {
                NSSound.beep(); flash("Can't \(move ? "move" : "copy") “\(u.lastPathComponent)” into itself"); return
            }
        }
        // Where each item goes (its kept subfolder, or the folder itself).
        let target: (URL) -> URL = { u in subfolders[u].map { dir.appendingPathComponent($0, isDirectory: true) } ?? dir }
        // Items already in the destination folder: moving is a no-op, copying makes "name 2".
        let sameFolder = Set(urls.filter { $0.parentFolder == target($0) })
        let candidates = move ? urls.filter { !sameFolder.contains($0) } : urls
        guard !candidates.isEmpty else { NSSound.beep(); return }
        if urls.contains(where: \.isRemote) || dir.isRemote {
            remoteTransfer(candidates, to: dir, move: move, sameFolder: sameFolder, dirs: dirs)
            return
        }
        let conflicts = candidates.filter { !sameFolder.contains($0) && FileOps.exists(target($0).appendingPathComponent($0.lastPathComponent)) }
        var resolution = Conflict.keepBoth
        if !conflicts.isEmpty {
            guard let r = askConflict(conflicts.map(\.lastPathComponent), dir: dir) else { return }
            resolution = r
        }
        let verb = move ? "Moving" : "Copying"
        let total = candidates.count
        let bytes = knownSize(candidates)
        let sameVolume = move && candidates.allSatisfy { Self.volume($0) == Self.volume(dir) }
        if let bytes, !sameVolume, let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage,
           bytes > free {
            let alert = NSAlert()
            alert.messageText = "Not enough space in “\(dir.lastPathComponent)”."
            alert.informativeText = "\(move ? "Moving" : "Copying") needs \(Format.bytes(bytes)), but only \(Format.bytes(free)) is available."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "\(move ? "Move" : "Copy") Anyway")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        let sizeNote = bytes.map { " (\(Format.bytes($0)))" } ?? ""
        busy = "\(verb) \(Format.count(total, "item"))\(sizeNote)…"
        beginProgress(destinations: [dir])
        let destVolume = Self.volume(dir)
        opTask = Task.detached(priority: .userInitiated) { [self] in
            let fm = FileManager.default
            var done: [(from: URL, to: URL)] = []
            var replaced = 0
            var failure: String?
            // Moves within a volume are renames: instant, so they don't count toward the byte total.
            let renames = Set(candidates.filter { move && Self.volume($0) == destVolume })
            let sizes = candidates.map { renames.contains($0) ? 0 : ProgressCopy.totalBytes([$0], isCancelled: { Task.isCancelled }) }
            let totalBytes = sizes.reduce(0, +)
            let started = Date()
            let throttle = Throttle()
            var base: Int64 = 0
            for (i, src) in candidates.enumerated() {
                if Task.isCancelled { break }
                let soFar = base
                await MainActor.run {
                    self.busy = "\(verb) \(i + 1) of \(total): \(src.lastPathComponent)"
                    self.reportProgress(bytes: soFar, of: totalBytes, since: started)
                }
                let into = target(src)
                var dst = into.appendingPathComponent(src.lastPathComponent)
                do {
                    if into != dir { try fm.createDirectory(at: into, withIntermediateDirectories: true) }
                    if sameFolder.contains(src) {
                        dst = FileOps.uniqueURL(for: src.lastPathComponent, in: into)
                    } else if FileOps.exists(dst) {
                        switch resolution {
                        case .skip: continue
                        case .keepBoth: dst = FileOps.uniqueURL(for: src.lastPathComponent, in: into)
                        case .replace: try FileOps.trash(dst); replaced += 1
                        }
                    }
                    if renames.contains(src) {
                        try fm.moveItem(at: src, to: dst)
                    } else {
                        let itemBase = base
                        try ProgressCopy.copy(src, to: dst) { bytes in
                            if throttle.ready() {
                                Task { @MainActor in self.reportProgress(bytes: itemBase + bytes, of: totalBytes, since: started) }
                            }
                            return !Task.isCancelled
                        }
                        if move { try fm.removeItem(at: src) }
                    }
                    base += sizes[i]
                    done.append((src, dst))
                } catch is CancellationError {
                    break
                } catch {
                    failure = "\(src.lastPathComponent): \(error.localizedDescription)"
                    break
                }
            }
            let finished = done, replacedCount = replaced, err = failure
            await MainActor.run {
                self.busy = nil
                self.endProgress()
                self.opTask = nil
                self.finishTransfer(finished, move: move, dir: dir, replaced: replacedCount, failure: err)
            }
        }
    }

    private func finishTransfer(_ done: [(from: URL, to: URL)], move: Bool, dir: URL, replaced: Int, failure: String?) {
        if !done.isEmpty {
            let what = done.count == 1 ? "“\(done[0].to.lastPathComponent)”" : Format.count(done.count, "item")
            var label = "\(move ? "Moved" : "Copied") \(what) to “\(dir.lastPathComponent)”"
            if replaced > 0 { label += " (replaced items are in the Trash)" }
            pushUndo(label) {
                let fm = FileManager.default
                for item in done.reversed() {
                    if move { try fm.moveItem(at: item.to, to: item.from) } else { try FileOps.trash(item.to) }
                }
            }
        }
        if let failure { NSSound.beep(); flash("Failed: \(failure)") }
        selectInPanes(done.map(\.to), dir: dir)
    }

    private func selectInPanes(_ urls: [URL], dir: URL) {
        for side in Side.allCases {
            let p = pane(side)
            if p.url == dir {
                p.selection = Set(urls.map(\.normalized))
                p.go(p.url, select: nil, history: false)
            } else {
                p.reload()
            }
        }
    }

    /// Transfers that involve a server: upload, download, or server-to-server (through a temp folder).
    private func remoteTransfer(_ sources: [URL], to dir: URL, move: Bool, sameFolder: Set<URL>, dirs: Set<URL>) {
        let verb = move ? "Moving" : "Copying"
        let total = sources.count
        busy = "\(verb) \(Format.count(total, "item"))…"
        beginProgress(destinations: [dir])
        opTask = Task { [self] in
            defer { endProgress() }
            // Names already in the destination.
            let existing: Set<String>
            if dir.isRemote {
                let listed = await Task.detached { Result { try SFTP.list(dir) } }.value
                guard case .success(let list) = listed else {
                    if case .failure(let e) = listed { NSSound.beep(); flash("Failed: \(e.localizedDescription)") }
                    busy = nil; opTask = nil; return
                }
                existing = Set(list.map(\.name))
            } else {
                existing = Set((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            }
            let conflicts = sources.filter { !sameFolder.contains($0) && existing.contains($0.lastPathComponent) }
            var resolution = Conflict.keepBoth
            if !conflicts.isEmpty {
                guard let r = askConflict(conflicts.map(\.lastPathComponent), dir: dir) else { busy = nil; opTask = nil; return }
                resolution = r
            }
            var taken = existing
            var done: [URL] = []
            var failure: String?
            for (i, src) in sources.enumerated() {
                if Task.isCancelled { break }
                busy = "\(verb) \(i + 1) of \(total): \(src.lastPathComponent)"
                progress = Double(i) / Double(total) // servers: per item
                var name = src.lastPathComponent
                var replace = false
                if sameFolder.contains(src) || taken.contains(name) {
                    if !sameFolder.contains(src) && resolution == .skip { continue }
                    if !sameFolder.contains(src) && resolution == .replace { replace = true } else {
                        name = Self.uniqueName(name, taken: taken)
                    }
                }
                taken.insert(name)
                let dst = dir.appendingPathComponent(name)
                let srcIsDir = dirs.contains(src) || (src.isFileURL && FileOps.isDirectory(src))
                let dstWasDir = replace && dir.isRemote ? (await Task.detached { SFTP.isDirectory(dst) }.value) : false
                let result = await Task.detached { () -> Result<Void, Error> in
                    Result {
                        if replace {
                            if dst.isRemote { try SFTP.remove(dst, isDir: dstWasDir) } else { try FileOps.trash(dst) }
                        }
                        try Self.copyOne(src, to: dst, move: move, srcIsDir: srcIsDir)
                    }
                }.value
                switch result {
                case .success: done.append(dst)
                case .failure(let e): failure = "\(src.lastPathComponent): \(e.localizedDescription)"
                }
                if failure != nil { break }
            }
            busy = nil
            opTask = nil
            if !done.isEmpty {
                let what = done.count == 1 ? "“\(done[0].lastPathComponent)”" : Format.count(done.count, "item")
                pushUndo("\(move ? "Moved" : "Copied") \(what) to “\(dir.lastPathComponent.isEmpty ? Format.path(dir) : dir.lastPathComponent)”", nil)
            }
            if let failure { NSSound.beep(); flash("Failed: \(failure)") }
            selectInPanes(done, dir: dir)
        }
    }

    private static func uniqueName(_ name: String, taken: Set<String>) -> String {
        let ns = name as NSString
        let ext = ns.pathExtension
        let base = ext.isEmpty ? name : ns.deletingPathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            if !taken.contains(candidate) { return candidate }
            n += 1
        }
    }

    /// One item, any combination of local/remote. Blocking.
    nonisolated private static func copyOne(_ src: URL, to dst: URL, move: Bool, srcIsDir: Bool) throws {
        let fm = FileManager.default
        switch (src.isRemote, dst.isRemote) {
        case (false, false):
            if move { try fm.moveItem(at: src, to: dst) } else { try fm.copyItem(at: src, to: dst) }
        case (false, true):
            try SFTP.upload(src, to: dst)
            if move { try FileOps.trash(src) }
        case (true, false):
            try SFTP.download(src, to: dst)
            if move { try SFTP.remove(src, isDir: srcIsDir) }
        case (true, true):
            if move, src.host == dst.host, src.port == dst.port, src.user == dst.user {
                try SFTP.rename(src, to: dst)
                return
            }
            let tmp = fm.temporaryDirectory.appendingPathComponent("Kinder-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tmp) }
            let local = tmp.appendingPathComponent(src.lastPathComponent)
            try SFTP.download(src, to: local)
            try SFTP.upload(local, to: dst)
            if move { try SFTP.remove(src, isDir: srcIsDir) }
        }
    }

    nonisolated private static func volume(_ url: URL) -> NSObject? {
        (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
    }

    private func askConflict(_ names: [String], dir: URL) -> Conflict? {
        let alert = NSAlert()
        let folder = dir.lastPathComponent.isEmpty ? Format.path(dir) : dir.lastPathComponent
        alert.messageText = names.count == 1
            ? "“\(names[0])” already exists in “\(folder)”."
            : "\(names.count) items already exist in “\(folder)”."
        alert.informativeText = dir.isRemote ? "Replaced items on the server are deleted." : "Replaced items are moved to the Trash."
        alert.addButton(withTitle: "Keep Both")
        alert.addButton(withTitle: "Replace")
        alert.addButton(withTitle: "Skip")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .keepBoth
        case .alertSecondButtonReturn: return .replace
        case .alertThirdButtonReturn: return .skip
        default: return nil
        }
    }

    func cancelOperation() { opTask?.cancel() }

    // MARK: Progress

    private func beginProgress(destinations: [URL]) {
        progress = 0
        progressDetail = nil
        let dirs = Set(destinations.map(\.normalized))
        progressSides = Set(Side.allCases.filter { dirs.contains(pane($0).url) })
    }

    private func endProgress() {
        progress = nil
        progressDetail = nil
        progressSides = []
    }

    /// Byte progress with an estimate of the time left (once it's meaningful).
    fileprivate func reportProgress(bytes: Int64, of total: Int64, since start: Date) {
        guard busy != nil, total > 0 else { return }
        let f = min(1, Double(bytes) / Double(total))
        progress = f
        var detail = "\(Format.bytes(bytes)) of \(Format.bytes(total))"
        let elapsed = Date().timeIntervalSince(start)
        if elapsed > 2, f > 0.02, f < 1 {
            let left = elapsed * (1 - f) / f
            detail += left < 60 ? " · \(max(1, Int(left))) s left" : " · \(Int(left / 60) + 1) min left"
        }
        progressDetail = detail
    }

    // MARK: Sync folders

    /// File system changes under measured folders: re-measure the affected rows of panes in Disk Usage mode.
    func diskChanged(_ paths: [String]) {
        for p in allPanes where p.duMode && p.url.isFileURL && p.loaded {
            let base = p.url.path
            let prefix = base == "/" ? "/" : base + "/"
            var stale = Set<URL>()
            for path in paths {
                if path == base {
                    // Files directly here may have changed size.
                    stale.formUnion(p.items.filter { !$0.isDir }.map(\.url))
                } else if path.hasPrefix(prefix), let first = path.dropFirst(prefix.count).split(separator: "/").first,
                          let row = p.itemsByName[String(first)] {
                    stale.insert(row.url)
                }
            }
            p.markDUStale(stale)
        }
    }

    // MARK: Go to (⌘L)

    /// Pane showing the editable "Go to" field (web panes always show their address).
    var goToSide: Side?

    func showGoTo() { goToSide = active }

    /// Accepts a web address, sftp://…, an absolute path, ~/…, a bare host ("example.com"),
    /// or a name relative to the pane's folder.
    func goTo(_ raw: String, in side: Side) {
        goToSide = nil
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { focusRequest += 1; return }
        let p = pane(side)
        var target: URL?
        let lower = s.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("sftp://") {
            target = URL(string: s)
        } else if s.hasPrefix("~") || s.hasPrefix("/") {
            target = URL(fileURLWithPath: (s as NSString).expandingTildeInPath)
        } else if p.url.isFileURL, FileOps.exists(p.url.appendingPathComponent(s)) {
            target = p.url.appendingPathComponent(s)
        } else if p.isRemote {
            target = p.url.appendingPathComponent(s)
        } else if !s.contains(" "), s.contains(".") || s.hasPrefix("localhost") {
            target = URL(string: "https://" + s)
        }
        guard let target else { NSSound.beep(); flash("Can't go to “\(s)”"); return }
        // A file: show its folder with the file selected.
        if target.isFileURL, FileOps.exists(target), !FileOps.isDirectory(target) {
            navigate(side, to: target.parentFolder, select: target)
        } else {
            navigate(side, to: target)
        }
        active = side
        focusRequest += 1
    }

    /// Opens a split view and closes it. Closing keeps the folder you were working in.
    func toggleSplit() {
        if split {
            if active == .right {
                let keep = right.url
                let saved = syncBrowsing
                syncBrowsing = false
                navigate(.left, to: keep)
                syncBrowsing = saved
            }
            active = .left
            split = false
        } else {
            split = true
            active = .right
        }
        focusRequest += 1
    }

    /// The × on the right pane: closes that pane; the left one stays as it is.
    /// (⌘\ with the right pane active keeps the right pane's folder instead.)
    func closeRightPane() {
        guard split else { return }
        active = .left
        split = false
        focusRequest += 1
    }

    /// Two-pane actions open the split first (returns false so the caller stops there).
    func requireSplit(_ hint: String) -> Bool {
        if split { return true }
        toggleSplit()
        flash("Split view opened: \(hint)")
        return false
    }

    func openSync() {
        guard requireSplit("show the second folder on the right, then choose Sync Folders again") else { return }
        guard !left.url.isWeb, !right.url.isWeb else {
            NSSound.beep(); flash("Sync Folders works between folders (local or sftp), not web pages"); return
        }
        showSync = true
    }

    func runSync(_ items: [SyncItem], left leftRoot: URL, right rightRoot: URL) {
        guard busy == nil else { NSSound.beep(); return }
        // Deletes first (deepest paths first), then copies/updates in path order.
        let ordered = items.filter { $0.op == .delete }.sorted { $0.rel.count > $1.rel.count }
            + items.filter { $0.op == .copy || $0.op == .update }
        let total = ordered.count
        guard total > 0 else { return }
        busy = "Syncing…"
        beginProgress(destinations: [leftRoot, rightRoot])
        opTask = Task.detached(priority: .userInitiated) { [self] in
            var ok = 0
            var failures: [String] = []
            for (i, item) in ordered.enumerated() {
                if Task.isCancelled { break }
                await MainActor.run {
                    self.busy = "Syncing \(i + 1) of \(total): \(item.rel)"
                    self.progress = Double(i) / Double(total)
                }
                do { try item.run(left: leftRoot, right: rightRoot); ok += 1 } catch {
                    failures.append("\(item.rel): \(error.localizedDescription)")
                }
            }
            let okCount = ok, fails = failures
            await MainActor.run {
                self.busy = nil
                self.endProgress()
                self.opTask = nil
                if fails.isEmpty {
                    self.flash("Synced \(Format.count(okCount, "item"))")
                } else {
                    NSSound.beep()
                    self.flash("Synced \(okCount), \(fails.count) failed — \(fails[0])")
                }
                self.reloadAll()
            }
        }
    }

    // MARK: Misc

    func revealInFinder(_ side: Side) {
        let p = pane(side)
        guard !p.isRemote else { NSSound.beep(); return }
        let urls = p.selectedItems.map(\.url)
        showInFinder(urls.isEmpty ? [p.url] : urls, select: !urls.isEmpty)
    }

    func copyPath(_ side: Side) {
        let p = pane(side)
        let urls = p.selection.isEmpty ? [p.url] : p.selectedItems.map(\.url)
        let paths = urls.map { $0.isRemote ? Format.path($0) : $0.path }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
        flash("Copied path")
    }

    /// Both panes show the same folder as the active one.
    func mirrorActive() {
        if !split { split = true }
        navigate(active.other, to: activePane.url)
    }

    func swapPanes() {
        let l = left.url, r = right.url
        let saved = syncBrowsing
        syncBrowsing = false
        navigate(.left, to: r)
        navigate(.right, to: l)
        syncBrowsing = saved
    }
}

/// Lets a fast callback through at most every 0.1 s.
final class Throttle: @unchecked Sendable {
    private var last = Date.distantPast
    private let lock = NSLock()

    func ready() -> Bool {
        lock.withLock {
            let now = Date()
            guard now.timeIntervalSince(last) >= 0.1 else { return false }
            last = now
            return true
        }
    }
}

// MARK: - Thumbnails, folder tree

extension Store {
    func setViewMode(_ mode: Pane.ViewMode, _ side: Side) {
        let p = pane(side)
        guard !p.isWeb else { NSSound.beep(); return }
        p.viewMode = mode
        active = side
        p.requestScroll()
        focusRequest += 1
    }

    func zoomThumbnails(_ delta: Double) {
        thumbSize = min(320, max(64, thumbSize + delta))
    }

    /// Thumbnail Cache…: shows the size and offers to clean or clear it.
    func manageThumbnailCache() {
        let stats = ThumbDB.shared.stats()
        let alert = NSAlert()
        alert.messageText = "Thumbnail Cache"
        alert.informativeText = """
            \(Format.count(stats.count, "thumbnail")), \(Format.bytes(stats.bytes)) on disk.

            Clean Up removes thumbnails of files that were deleted or changed. Clear All removes \
            everything; thumbnails are made again when folders are viewed.
            """
        alert.addButton(withTitle: "Clean Up")
        alert.addButton(withTitle: "Clear All")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            busy = "Cleaning the thumbnail cache…"
            Task { [self] in
                let removed = await Task.detached { ThumbDB.shared.removeMissing() }.value
                busy = nil
                let after = ThumbDB.shared.stats()
                flash("Removed \(Format.count(removed, "old thumbnail")); cache is now \(Format.bytes(after.bytes))")
            }
        case .alertSecondButtonReturn:
            ThumbDB.shared.clearAll()
            flash("Thumbnail cache cleared")
        default:
            break
        }
    }
}

// MARK: - Deleting from the folder tree

extension Store {
    /// Home, disks and top-level folders (/Users, /System, /Applications…) can't be trashed from the tree.
    func canTrashTreeFolder(_ url: URL) -> Bool {
        let u = url.normalized
        if FolderTreeView.roots(self).contains(u) { return false }
        if u.pathComponents.count <= 2 { return false } // "/" and "/Users", "/Volumes"…
        if FileManager.default.homeDirectoryForCurrentUser.normalized.path.hasPrefix(u.path + "/") { return false }
        return true // the move itself reports a folder that can't be deleted
    }

    /// Moves a folder from the tree to the Trash (⌘Z puts it back). Panes inside it move up first.
    /// Files dropped on the Trash in the sidebar: moved to the Trash, with Undo.
    func trashDropped(_ urls: [URL]) -> Bool {
        let local = urls.map(\.normalized).filter { $0.isFileURL && !isInTrash($0) }
        guard !local.isEmpty else { NSSound.beep(); return false }
        for p in allPanes { p.forget(Set(local)) }
        trashInBackground(local) { [self] moved, failure in
            if !moved.isEmpty {
                pushUndo(moved.count == 1 ? "Moved “\(moved[0].0.lastPathComponent)” to Trash" : "Moved \(moved.count) items to Trash") {
                    for (original, trashed) in moved.reversed() { try FileManager.default.moveItem(at: trashed, to: original) }
                }
                for (u, _) in moved { tree.refresh(u.parentFolder) }
            }
            if let failure { NSSound.beep(); flash("Couldn't move to Trash: \(failure.localizedDescription)") }
            reloadAll()
        }
        return true
    }

    func trashTreeFolder(_ url: URL) {
        let u = url.normalized
        guard canTrashTreeFolder(u) else { NSSound.beep(); flash("“\(u.lastPathComponent)” can't be moved to the Trash"); return }
        let parent = u.parentFolder
        for side in Side.allCases {
            let p = pane(side).url
            if p.isFileURL, p == u || p.path.hasPrefix(u.path + "/") {
                let saved = syncBrowsing
                syncBrowsing = false
                navigate(side, to: parent, select: nil)
                syncBrowsing = saved
            }
        }
        for p in allPanes { p.forget([u]) }
        trashInBackground([u]) { [self] moved, failure in
            if let (_, trashed) = moved.first {
                pushUndo("Moved “\(u.lastPathComponent)” to Trash") {
                    try FileManager.default.moveItem(at: trashed, to: u)
                    Store.current?.tree.refresh(parent)
                }
                tree.highlighted = parent
            }
            if let failure { NSSound.beep(); flash("Couldn't move to Trash: \(failure.localizedDescription)") }
            tree.refresh(parent)
            reloadAll()
        }
    }
}

struct BatchRenameRequest: Identifiable {
    let id = UUID()
    let side: Side
    let urls: [URL]
}
