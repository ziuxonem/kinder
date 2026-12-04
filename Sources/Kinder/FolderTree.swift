import AppKit
import SwiftUI

/// Optional folder tree (like XnView's Folders panel). Follows the active pane; clicking a folder
/// opens it there. Folders are listed lazily, only when expanded.
@MainActor @Observable
final class FolderTree {
    struct Node: Hashable {
        let url: URL
        let name: String
        let hidden: Bool
    }

    private(set) var expanded = Set<URL>()
    private(set) var children: [URL: [Node]] = [:]
    var highlighted: URL?
    private(set) var scrollRequest = 0
    /// One watcher per expanded folder: entries added, removed or renamed in it relist it.
    @ObservationIgnored private var watchers: [URL: DirectoryWatcher] = [:]

    func isExpanded(_ url: URL) -> Bool { expanded.contains(url) }

    func toggle(_ url: URL) {
        if expanded.contains(url) { collapse(url) } else { expand(url) }
    }

    /// Shows a folder's subfolders; lists it again if it wasn't being watched (it may have changed).
    func expand(_ url: URL) {
        expanded.insert(url)
        if children[url] == nil || watchers[url] == nil { load(url) }
    }

    /// Hidden folders aren't watched; their listings are refreshed on the next expand.
    private func collapse(_ url: URL) {
        expanded.remove(url)
        for u in Array(watchers.keys) where Self.isSame(u, orInside: url) { watchers[u] = nil }
    }

    /// Lists a folder again (after one of its subfolders was deleted).
    func refresh(_ dir: URL) {
        if expanded.contains(dir) || children[dir] != nil { load(dir) }
    }

    func reload() {
        let open = expanded
        children = [:]
        watchers = [:]
        for u in open { load(u) }
    }

    private static func isSame(_ u: URL, orInside dir: URL) -> Bool {
        u == dir || u.path.hasPrefix(dir.path == "/" ? "/" : dir.path + "/")
    }

    /// Forgets a folder that was deleted or moved away, with everything below it.
    private func prune(_ dir: URL) {
        expanded = expanded.filter { !Self.isSame($0, orInside: dir) }
        for u in Array(children.keys) where Self.isSame(u, orInside: dir) { children[u] = nil }
        for u in Array(watchers.keys) where Self.isSame(u, orInside: dir) { watchers[u] = nil }
    }

    private func load(_ dir: URL) {
        Task.detached(priority: .userInitiated) {
            // Everything that touches the disk happens here: a protected folder (Downloads…) can
            // wait on macOS's privacy prompt.
            let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isHiddenKey, .isSymbolicLinkKey]
            let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)
            let nodes = urls.map { urls in
                urls.compactMap { u -> Node? in
                    guard let v = try? u.resourceValues(forKeys: Set(keys)),
                          v.isDirectory == true, v.isPackage != true, v.isSymbolicLink != true else { return nil }
                    return Node(url: u.normalized, name: u.lastPathComponent, hidden: v.isHidden == true || u.lastPathComponent.hasPrefix("."))
                }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
            let gone = urls == nil && !FileManager.default.fileExists(atPath: dir.path)
            let fd = urls == nil ? -1 : DirectoryWatcher.openFolder(dir)
            await MainActor.run { [weak self] in
                guard let self else { if fd >= 0 { Darwin.close(fd) }; return }
                self.apply(dir, nodes: nodes, gone: gone, fd: fd)
            }
        }
    }

    private func apply(_ dir: URL, nodes: [Node]?, gone: Bool, fd: Int32) {
        var fd = fd
        defer { if fd >= 0 { Darwin.close(fd) } }
        if gone { prune(dir); return }
        let nodes = nodes ?? [] // unreadable: shown without subfolders
        // Subfolders that disappeared (deleted, or renamed: the new name is listed) lose their state.
        let now = Set(nodes.map(\.url))
        for old in children[dir] ?? [] where !now.contains(old.url) { prune(old.url) }
        if children[dir] != nodes { children[dir] = nodes }
        if expanded.contains(dir), watchers[dir] == nil, fd >= 0 {
            watchers[dir] = DirectoryWatcher(fd: fd) { [weak self] in self?.load(dir) }
            fd = -1 // owned by the watcher now
        }
    }

    /// Expands down to `url` from the root that contains it, highlights it and scrolls to it.
    func reveal(_ url: URL, roots: [URL]) {
        guard url.isFileURL else { highlighted = nil; return }
        let target = url.normalized
        let comps = target.pathComponents
        guard let root = roots.filter({ r in
            let rc = r.pathComponents
            return comps.count >= rc.count && Array(comps.prefix(rc.count)) == rc
        }).max(by: { $0.pathComponents.count < $1.pathComponents.count }) else { return }
        var u = root
        expand(u)
        for c in comps.dropFirst(root.pathComponents.count).dropLast() {
            u = u.appendingPathComponent(c).normalized
            expand(u)
        }
        highlighted = target
        scrollRequest += 1
    }
}

struct FolderTreeView: View {
    @Environment(\.headerInset) private var headerInset
    let store: Store

    private struct Row: Identifiable {
        let url: URL
        let name: String
        let depth: Int
        let icon: String?
        var id: URL { url }
    }

    /// Home, the startup disk and other mounted drives, each a root.
    static func roots(_ store: Store) -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser.normalized
        return [home, URL(fileURLWithPath: "/")] + store.volumes.filter { $0.path != "/" }.map(\.normalized)
    }

    var body: some View {
        let tree = store.tree
        let rows = flatten(tree)
        VStack(spacing: 0) {
            HStack {
                Text("Folders").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                IconButton(systemName: "arrow.clockwise", help: "Reload the tree") { tree.reload() }
                IconButton(systemName: "xmark", help: "Hide Folder Tree (⌥⌘F)") { store.showTree = false }
            }
            .padding(.leading, 10 + headerInset)
            .padding(.trailing, 4)
            .frame(height: 32)
            .background(WindowDragArea())
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            TreeRow(store: store, url: row.url, name: row.name, depth: row.depth, icon: row.icon,
                                    expanded: tree.isExpanded(row.url),
                                    empty: tree.children[row.url]?.isEmpty == true,
                                    selected: tree.highlighted == row.url, focused: store.treeFocused)
                                .id(row.url)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onChange(of: tree.scrollRequest) {
                    if let h = tree.highlighted { proxy.scrollTo(h, anchor: .center) }
                }
            }
        }
        .background(ThemeBackground(theme: store.theme, surface: .tree))
        .onAppear { tree.reveal(store.activePane.url, roots: Self.roots(store)) }
        .onChange(of: store.activePane.url) { tree.reveal(store.activePane.url, roots: Self.roots(store)) }
    }

    private func flatten(_ tree: FolderTree) -> [Row] {
        var out: [Row] = []
        func add(_ url: URL, _ depth: Int) {
            for node in tree.children[url] ?? [] where store.showHidden || !node.hidden {
                out.append(Row(url: node.url, name: node.name, depth: depth, icon: nil))
                if tree.isExpanded(node.url) { add(node.url, depth + 1) }
            }
        }
        for root in Self.roots(store) {
            let name = root.path == "/" ? (store.volumeNames[URL(fileURLWithPath: "/")] ?? "Macintosh HD")
                : root == FileManager.default.homeDirectoryForCurrentUser.normalized ? NSUserName()
                : (store.volumeNames[root] ?? store.volumeNames.first { $0.key.normalized == root }?.value ?? root.lastPathComponent)
            let icon = root.path == "/" ? "internaldrive" : root.path.hasPrefix("/Volumes/") ? "externaldrive" : "house"
            out.append(Row(url: root, name: name, depth: 0, icon: icon))
            if tree.isExpanded(root) { add(root, 1) }
        }
        return out
    }
}

private struct TreeRow: View {
    let store: Store
    let url: URL
    let name: String
    let depth: Int
    let icon: String?
    let expanded: Bool
    let empty: Bool
    let selected: Bool
    var focused = true
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(selected && focused ? Color.white : .secondary)
                .frame(width: 12, height: 18)
                .opacity(empty ? 0 : 1)
                .contentShape(Rectangle())
                .onTapGesture { store.tree.toggle(url) }
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .frame(width: 14)
                    .foregroundStyle(selected && focused ? Color.white : .secondary)
            } else {
                Image(nsImage: IconCache.icon(url, generic: true))
                    .resizable()
                    .frame(width: 14, height: 14)
            }
            Text(name)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.leading, 4 + CGFloat(depth) * 12)
        .padding(.trailing, 6)
        .frame(height: 20)
        .foregroundStyle(selected && focused ? Color.white : .primary)
        // Blue while the tree has keyboard focus (⌦ deletes this folder), grey otherwise.
        .background(RoundedRectangle(cornerRadius: 4).fill(
            selected ? (focused ? Color.accentColor : Color.primary.opacity(0.14)) : hovering ? Color.primary.opacity(0.08) : .clear))
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture {
            store.navigate(store.active, to: url)
            store.tree.highlighted = url
            store.treeFocused = true
        }
        .help(url.path)
        .modifier(FolderDrop(store: store, folder: url))
        // Folders (not the roots) can be dragged to another folder, a pane or Finder.
        .modifier(DragIf(enabled: depth > 0, url: url))
        .contextMenu {
            Button("Open in New Tab") { store.newTab(store.active, url: url) }
            Button("Open in Other Pane") { store.navigate(store.active.other, to: url) }
            Button("Open in Terminal") { store.openTerminal(store.active, folder: url) }
            Button("Add to Favorites") { store.addFavorite(url) }
            Button("Show in Finder") { store.showInFinder([url], select: false) }
            Divider()
            Button("Move to Trash (⌦)") { store.trashTreeFolder(url) }
                .disabled(!store.canTrashTreeFolder(url))
        }
    }
}

private struct DragIf: ViewModifier {
    let enabled: Bool
    let url: URL
    func body(content: Content) -> some View {
        if enabled { content.onDrag { NSItemProvider(object: url as NSURL) } } else { content }
    }
}
