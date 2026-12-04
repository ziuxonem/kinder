import AppKit
import SwiftUI
import Quartz
import WebKit

struct ContentView: View {
    let store: Store
    @AppStorage("sidebarWidth") private var sidebarWidth = 170.0
    /// Share of the panes area given to the left pane in split view; kept when the window resizes.
    @AppStorage("paneRatio") private var paneRatio = 0.5
    @AppStorage("treeWidth") private var treeWidth = 220.0
    @AppStorage("previewWidth") private var previewWidth = 360.0
    @FocusState private var searchFocused: Bool
    @FocusState private var focusedPane: Side?

    var body: some View {
        @Bindable var store = store
        GeometryReader { geo in
            // The split is a proportion, so both panes scale with the window; neither goes below 220pt.
            let available = geo.size.width - (store.showSidebar ? sidebarWidth + 2 : 0) - (store.showTree ? treeWidth + 1 : 0)
                - (store.showPreview ? previewWidth + 1 : 0)
            let leftWidth = RatioDivider.leftWidth(ratio: paneRatio, available: available)
            HStack(spacing: 0) {
                if store.showSidebar {
                    Sidebar(store: store, searchFocused: $searchFocused, onSearchEscape: escapeSearch)
                        .frame(width: sidebarWidth)
                    DragDivider(width: $sidebarWidth, range: 130...300)
                }
                if store.showTree {
                    FolderTreeView(store: store)
                        .environment(\.headerInset, store.showSidebar ? 0 : SidebarToggle.inset)
                        .frame(width: treeWidth)
                    DragDivider(width: $treeWidth, range: 140...420)
                }
                if store.split {
                    PaneView(store: store, pane: store.left, focus: $focusedPane)
                        .id(ObjectIdentifier(store.left))
                        .environment(\.headerInset, store.showSidebar || store.showTree ? 0 : SidebarToggle.inset)
                        .frame(width: leftWidth)
                    RatioDivider(ratio: $paneRatio, available: available)
                    PaneView(store: store, pane: store.right, focus: $focusedPane)
                        .id(ObjectIdentifier(store.right))
                        .frame(minWidth: 0, maxWidth: .infinity)
                } else {
                    PaneView(store: store, pane: store.left, focus: $focusedPane)
                        .id(ObjectIdentifier(store.left))
                        .environment(\.headerInset, store.showSidebar || store.showTree ? 0 : SidebarToggle.inset)
                        .frame(minWidth: 0, maxWidth: .infinity)
                }
                if store.showPreview {
                    DragDivider(width: $previewWidth, range: 220...900, inverted: true)
                    PreviewPane(store: store)
                        .frame(width: previewWidth)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
        }
        .ignoresSafeArea()
        // Sidebar hidden: its button sits next to the traffic lights, over the first column's header.
        .overlay(alignment: .topLeading) {
            if !store.showSidebar { SidebarToggle(store: store).ignoresSafeArea() }
        }
        .background(WindowConfigurator())
        .onAppear { store.theme.applyAppearance() }
        .overlay(alignment: .bottomTrailing) { UndoBanner(store: store).padding(12) }
        .sheet(isPresented: $store.showSync) { SyncSheet(store: store) }
        .sheet(isPresented: Binding(get: { store.lan.showSheet }, set: { store.lan.showSheet = $0 })) { LanSheet(store: store) }
        .sheet(item: $store.editingServer) { host in ServerSheet(store: store, original: host) }
        .sheet(isPresented: Binding(get: { store.commands.showEditor }, set: { store.commands.showEditor = $0 })) { CommandsSheet(store: store) }
        .sheet(item: $store.batchRename) { r in BatchRenameSheet(store: store, side: r.side, urls: r.urls) }
        .sheet(isPresented: Binding(get: { store.renameTarget != nil }, set: { if !$0 { store.renameTarget = nil } })) {
            if let url = store.renameTarget { RenameSheet(store: store, url: url) }
        }
        .onChange(of: store.searchFocusRequest) {
            // ⌘F: the filter field is in the sidebar, so show it first.
            if !store.showSidebar { store.showSidebar = true }
            DispatchQueue.main.async { searchFocused = true }
        }
        .onChange(of: store.left.selection) { if store.active == .left { store.updateQuickLook(.left) } }
        .onChange(of: store.right.selection) { if store.active == .right { store.updateQuickLook(.right) } }
        .onChange(of: store.focusRequest) { focusedPane = store.active }
        .onChange(of: focusedPane) { if let side = focusedPane { store.active = side } }
        .onChange(of: store.focusRequest) { store.treeFocused = false }
        .onChange(of: store.renameTarget) { if store.renameTarget == nil { focusedPane = store.active } }
        .onAppear {
            installKeyMonitor()
            TitlebarHeaderFix.install()
            SelectOnPress.install()
            focusedPane = .left
            // The list isn't ready yet at this point, and with keyboard navigation on macOS then gives
            // the keyboard to the first button (the theme menu): hand it to the file list once it is.
            for delay in [0.3, 0.8] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { store.focusRequest += 1 }
            }
        }

    }

    private func escapeSearch() {
        store.search = ""
        focusedPane = store.active
    }

    /// The app-wide key handler is installed once and never removed: tying it to this view's
    /// lifetime lost it whenever SwiftUI hid and re-showed the window content, and then ⌫, ←/→,
    /// Space, Tab… silently stopped working.
    private static var keyMonitor: Any?

    /// Keys act on the active pane unless the user is typing in a text field or a sheet is open.
    /// (SwiftUI's focus proxy, not the NSTableView, is often the first responder, so checking
    /// for the table itself is unreliable.)
    private func installKeyMonitor() {
        guard Self.keyMonitor == nil, ProcessInfo.processInfo.environment["KINDER_NO_KEYMONITOR"] == nil else { return }
        Self.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [store] event in
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])

            guard let window = event.window, !window.isSheet, window.attachedSheet == nil,
                  !(window.firstResponder is NSText) else { return event }
            // A pop-up (an alert such as "already exists", an Open panel…) keeps the keyboard:
            // Return, Escape, arrows and Tab are its own. Quick Look's panel is not one of them.
            if NSApp.modalWindow != nil { return event }
            // Quick Look with the keyboard (after Tab): its own keys; see QuickLook.previewPanel(_:handle:).
            if window is NSPanel { return event }
            // Typing in a web page (sign-in forms…): leave every key to the page.
            var responder = window.firstResponder as? NSView
            while let v = responder {
                if v is WKWebView { return event }
                responder = v.superview
            }
            let side = store.active
            // Duplicates tab: its own keys (groups, files, marks); folder commands are blocked.
            if !store.treeFocused, let dupes = store.pane(side).duplicates, dupes.handleKey(event.keyCode, mods) {
                return nil
            }
            // Folder tree focused: ⌦/⌫ trash its highlighted folder.
            if store.treeFocused, store.showTree, mods.isEmpty || mods == [.command], event.keyCode == 51 || event.keyCode == 117 {
                if let u = store.tree.highlighted { store.trashTreeFolder(u) } else { NSSound.beep() }
                return nil
            }
            // Thumbnail grid: arrows move through the grid (↑/↓ by a whole row).
            let p = store.pane(side)
            if p.viewMode == .thumbnails, !p.isWeb, mods.isEmpty, [123, 124, 125, 126].contains(event.keyCode) {
                let cols = max(1, p.gridColumns)
                let delta = event.keyCode == 123 ? -1 : event.keyCode == 124 ? 1 : event.keyCode == 125 ? cols : -cols
                store.moveSelection(side, by: delta)
                return nil
            }
            if p.viewMode == .thumbnails, !p.isWeb, mods == [.shift], [123, 124, 125, 126].contains(event.keyCode) {
                let cols = max(1, p.gridColumns)
                let delta = event.keyCode == 123 ? -1 : event.keyCode == 124 ? 1 : event.keyCode == 125 ? cols : -cols
                p.extendSelection(by: delta, in: store.visible(side).filter { p.depth($0.url) == 0 }.map(\.url))
                return nil
            }
            switch (mods, event.keyCode) {
            case ([.control], 48): // ⌃Tab
                store.cycleTab(side, by: 1); return nil
            case ([.control, .shift], 48): // ⌃⇧Tab
                store.cycleTab(side, by: -1); return nil
            case ([.command], 13) where store.tabs(side).count > 1: // ⌘W with several tabs
                store.closeTab(side); return nil
            case ([], 48) where QuickLook.isVisible: // Tab with a preview open: into it, like Finder
                QuickLook.shared.focusPanel(); return nil
            case ([], 48) where store.split, ([.shift], 48) where store.split: // tab
                store.active = store.active.other
                store.focusRequest += 1
                return nil
            case ([], 36), ([], 76), ([.command], 125): // return, enter, ⌘↓
                store.open(side); return nil
            case ([], 123): // ←: collapse, then go up
                store.leftArrow(side); return nil
            case ([.command], 126): // ⌘↑
                store.goUp(side); return nil
            case ([], 124): // →: expand
                store.rightArrow(side); return nil
            case ([], 51), ([], 117), ([.command], 51): // ⌫, ⌦, ⌘⌫
                store.trashSelection(side); return nil
            case ([], 96): // F5
                store.transfer(move: false); return nil
            case ([], 97): // F6
                store.transfer(move: true); return nil
            case ([], 120): // F2
                store.beginRename(side); return nil
            case ([], 98): // F7
                store.newFolder(side); return nil
            case ([.command], 8): // ⌘C
                store.copyToPasteboard(side); return nil
            case ([.command], 9): // ⌘V
                store.paste(into: side, move: false); return nil
            case ([.command, .option], 9): // ⌥⌘V moves, like Finder
                store.paste(into: side, move: true); return nil
            case ([.command, .shift], 51): // ⇧⌘⌫
                store.emptyTrash(); return nil
            case ([.command], 6): // ⌘Z
                store.undo(); return nil
            case ([], 49): // space
                store.toggleQuickLook(side); return nil
            case ([], 53) where QuickLook.isVisible: // esc
                QuickLook.shared.close(); return nil
            case ([], 53) where !store.search.isEmpty: // esc
                store.search = ""; return nil
            default:
                return event
            }
        }
    }
}

// MARK: - Sidebar

private struct Sidebar: View {
    let store: Store
    var searchFocused: FocusState<Bool>.Binding
    let onSearchEscape: () -> Void

    var body: some View {
        @Bindable var store = store
        let dir = store.active.arrow
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 2) {
                Spacer()
                ThemeMenuButton(store: store)
                IconButton(systemName: "arrow.clockwise", help: "Reload (⌘R)") { store.reloadAll(rescanDU: true) }
                IconButton(systemName: store.showHidden ? "eye" : "eye.slash",
                           help: store.showHidden ? "Hide Hidden Files (⇧⌘.)" : "Show Hidden Files (⇧⌘.)") {
                    store.showHidden.toggle()
                }
                // Split view is in Actions and each pane's header (and ⌘\\); this row has room for four.
                IconButton(systemName: "sidebar.left", help: "Hide Sidebar (⌃⌘S)") { store.showSidebar = false }
            }
            .padding(.leading, 70) // traffic lights
            .padding(.trailing, 6)
            .frame(height: 32) // title bar height; the traffic lights are centred in it
            .background(WindowDragArea())

            SearchField(text: $store.search, focused: searchFocused, onEscape: onSearchEscape)
                .padding(.horizontal, 8)
                .padding(.bottom, 6)

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    SectionTitle("Actions", store: store)
                    if !store.isCollapsed("Actions") {
                    SidebarRow(icon: "rectangle.split.2x1", title: "Split View", detail: "⌘\\", on: store.split) {
                        store.toggleSplit()
                    }
                    .help("Show a second pane to copy, move, compare and sync between folders")
                    if store.split {
                    SidebarRow(icon: "doc.on.doc", title: "Copy \(dir)", detail: "F5") { store.transfer(move: false) }
                        .help("Copy the selection to the other pane (F5, ⇧⌘C)")
                    SidebarRow(icon: "arrow.right.doc.on.clipboard", title: "Move \(dir)", detail: "F6") { store.transfer(move: true) }
                        .help("Move the selection to the other pane (F6, ⇧⌘M)")
                    SidebarRow(icon: "arrow.triangle.2.circlepath", title: "Sync Folders…", detail: "⇧⌘S") { store.openSync() }
                        .help("Compare both folders and copy what's missing or changed")
                    SidebarRow(icon: "link", title: "Sync Browsing", detail: "⇧⌘B", on: store.syncBrowsing) {
                        store.syncBrowsing.toggle()
                    }
                    .help("When one pane enters or leaves a subfolder, the other pane follows")
                    SidebarRow(icon: "circle.lefthalf.filled", title: "Compare", detail: "⇧⌘D", on: store.compare) {
                        store.compare.toggle()
                    }
                    .help("Mark items that are missing or differ in the other pane")
                    }
                    SidebarRow(icon: "list.bullet.indent", title: "Folder Tree", detail: "⌥⌘F", on: store.showTree) {
                        store.showTree.toggle()
                    }
                    .help("Show a folder tree next to the panes")
                    SidebarRow(icon: "eye.square", title: "Preview", detail: "⇧⌘P", on: store.showPreview) {
                        store.showPreview.toggle()
                    }
                    .help("Show the selected file large on the right: photos, text, Markdown, PDF…")
                    SidebarRow(icon: "chart.bar.xaxis", title: "Disk Usage", detail: "⇧⌘U", on: store.activePane.duMode) {
                        store.toggleDiskUsage(store.active)
                    }
                    .help("Show folder sizes in the active pane, largest first (like nnn -Td)")
                    if store.split {
                        SidebarRow(icon: "equal.square", title: "Same Folder", detail: "⇧⌘=") { store.mirrorActive() }
                            .help("Show the active pane's folder in the other pane too")
                    }
                    }

                    HStack {
                        SectionTitle("Favorites", store: store)
                        Spacer()
                        Button { store.addFavorite(store.activePane.url) } label: {
                            Image(systemName: "plus").font(.system(size: 10, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                        .padding(.trailing, 6)
                        .help("Add the active pane's folder to Favorites (⌃⌘T)")
                    }
                    if !store.isCollapsed("Favorites") {
                    ForEach(store.favorites, id: \.self) { url in
                        LocationRow(store: store, url: url, title: store.favoriteTitle(url))
                            .contextMenu {
                                Button("Open in Other Pane") { store.navigate(store.active.other, to: url) }
                                Divider()
                                Button("Move Up") { store.moveFavorite(url, by: -1) }
                                    .disabled(store.favorites.first == url)
                                Button("Move Down") { store.moveFavorite(url, by: 1) }
                                    .disabled(store.favorites.last == url)
                                Divider()
                                Button("Remove from Favorites") { store.removeFavorite(url) }
                            }
                    }
                    }
                    HStack {
                        SectionTitle("Servers", store: store)
                        Spacer()
                        Button { store.addServer() } label: {
                            Image(systemName: "plus").font(.system(size: 10, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                        .padding(.trailing, 6)
                        .help("Add SFTP Server…")
                    }
                    if !store.isCollapsed("Servers") {
                    ForEach(store.servers) { host in
                        ServerRow(store: store, host: host)
                            .contextMenu {
                                Button("Connect in Other Pane") { store.connect(host, in: store.active.other) }
                                Button("Edit Server…") { store.editingServer = host }
                                Divider()
                                Button("Remove Server") { store.removeServer(host) }
                            }
                    }
                    if store.servers.isEmpty {
                        SidebarRow(icon: "plus.circle", title: "Add SFTP Server…") { store.addServer() }
                    }
                    }
                    SectionTitle("Sharing", store: store)
                    if !store.isCollapsed("Sharing") {
                    SidebarRow(icon: "wifi", title: store.lan.running ? "Sharing on Network" : "Network Sharing…",
                               detail: store.lan.running ? ":\(store.lan.port)" : "", on: store.lan.running) {
                        store.lan.showSheet = true
                    }
                    .help(store.lan.address.map { "Open \($0) on another device in your network" }
                          ?? "Let phones and other computers in your network browse chosen folders in a web browser")
                    }
                    SectionTitle("Locations", store: store)
                    if !store.isCollapsed("Locations") {
                    ForEach(store.volumes, id: \.self) { url in
                        LocationRow(store: store, url: url, title: volumeName(url), space: store.volumeSpace[url])
                            .contextMenu {
                                Button("Open in Other Pane") { store.navigate(store.active.other, to: url) }
                                Button("Open in Terminal") { store.openTerminal(store.active, folder: url) }
                            }
                    }
                    LocationRow(store: store, url: Store.trashURL.normalized, title: "Trash", symbol: "trash")
                        .contextMenu {
                            Button("Open in Other Pane") { store.navigate(store.active.other, to: Store.trashURL) }
                            Divider()
                            Button("Empty Trash… (⇧⌘⌫)") { store.emptyTrash() }
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 6)
            }
            .scrollIndicators(.never)

            StatusLine(store: store)
        }
        .background {
            ZStack {
                VisualEffect()
                ThemeBackground(theme: store.theme, surface: .sidebar)
            }
        }
    }

    private func volumeName(_ url: URL) -> String { store.volumeNames[url] ?? url.lastPathComponent }
}

/// A sidebar section's title; with a store, clicking it folds the section (the arrow shows on hover).
private struct SectionTitle: View {
    let title: String
    let store: Store?
    @State private var hovering = false
    init(_ title: String, store: Store? = nil) { self.title = title; self.store = store }

    var body: some View {
        let collapsed = store?.isCollapsed(title) ?? false
        HStack(spacing: 3) {
            Text(title)
            if store != nil && (hovering || collapsed) {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down").font(.system(size: 7, weight: .bold))
            }
        }
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 6)
        .padding(.top, 8)
        .padding(.bottom, 2)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { if let store { withAnimation(.easeOut(duration: 0.15)) { store.toggleSection(title) } } }
        .help(store == nil ? "" : collapsed ? "Show \(title)" : "Hide \(title)")
    }
}

/// Sidebar hidden: next to the traffic lights, the button that brings it back.
struct SidebarToggle: View {
    let store: Store
    /// Room the first column's header leaves for the traffic lights and this button.
    static let inset: CGFloat = 96

    var body: some View {
        IconButton(systemName: "sidebar.left", help: "Show Sidebar (⌃⌘S)") { store.showSidebar = true }
            .padding(.leading, 72)
            .frame(height: 32)
    }
}

/// Extra room at the start of a column's header (the sidebar is hidden and this column is first).
struct HeaderInsetKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }
extension EnvironmentValues {
    var headerInset: CGFloat {
        get { self[HeaderInsetKey.self] }
        set { self[HeaderInsetKey.self] = newValue }
    }
}

private struct SidebarRow: View {
    let icon: String
    let title: String
    var detail: String = ""
    var on: Bool? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11))
                .frame(width: 14)
                .foregroundStyle(on == true ? Color.accentColor : .secondary)
            Text(title)
                .font(.system(size: 12))
                .lineLimit(1)
            Spacer(minLength: 4)
            if let on {
                Image(systemName: on ? "checkmark" : "")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.accentColor)
            }
            Text(detail)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .frame(height: 22)
        .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? Color.primary.opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: action)
    }
}

private struct LocationRow: View {
    let store: Store
    let url: URL
    let title: String
    var space: (free: Int64, total: Int64)? = nil
    /// SF Symbol instead of the file icon (e.g. the Trash, whose folder icon is a plain folder).
    var symbol: String? = nil
    @State private var hovering = false

    var body: some View {
        let current = store.activePane.url == url
        let low = space.map { $0.total > 0 && Double($0.free) / Double($0.total) < 0.1 } ?? false
        HStack(spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 11))
                        .frame(width: 14, height: 14)
                        .foregroundStyle(current ? Color.white : Color.secondary)
                } else if url.isWeb {
                    Image(systemName: "globe")
                        .font(.system(size: 11))
                        .frame(width: 14, height: 14)
                        .foregroundStyle(current ? Color.white : Color.accentColor)
                } else {
                    Image(nsImage: IconCache.icon(url, generic: true))
                        .resizable()
                        .frame(width: 14, height: 14)
                }
                if url.isRemote {
                    Image(systemName: "network")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(current ? Color.white : Color.accentColor)
                        .offset(x: 3, y: 2)
                }
            }
            Text(title)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if let space {
                Text(Format.bytes(space.free))
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(current ? Color.white.opacity(0.85) : low ? Color.orange : Color.secondary)
            }
        }
        .foregroundStyle(current ? Color.white : .primary)
        .padding(.horizontal, 6)
        .frame(height: 22)
        .background(RoundedRectangle(cornerRadius: 5).fill(
            current ? Color.accentColor : hovering ? Color.primary.opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture {
            store.navigate(store.active, to: url)
            store.focusRequest += 1
        }
        // Drop files here to move or copy them into this folder (the Trash: move them to the Trash).
        .modifier(LocationDrop(store: store, url: url, isTrash: symbol == "trash"))
        .help(space.map { s -> String in
            let used = s.total > 0 ? 100 - Int(Double(s.free) * 100 / Double(s.total)) : 0
            return "\(Format.path(url))\n\(Format.bytes(s.free)) free of \(Format.bytes(s.total)) (\(used)% used)"
        } ?? Format.path(url))
    }
}

private struct LocationDrop: ViewModifier {
    let store: Store
    let url: URL
    let isTrash: Bool
    @State private var targeted = false

    func body(content: Content) -> some View {
        if isTrash {
            content
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor, lineWidth: 2).opacity(targeted ? 1 : 0))
                .dropDestination(for: URL.self) { urls, _ in store.trashDropped(urls) } isTargeted: { targeted = $0 }
        } else {
            content.modifier(FolderDrop(store: store, folder: url.isWeb ? nil : url))
        }
    }
}

private struct ServerRow: View {
    let store: Store
    let host: SFTPHost
    @State private var hovering = false

    var body: some View {
        let current = host.matches(store.activePane.url)
        HStack(spacing: 6) {
            Image(systemName: "server.rack")
                .font(.system(size: 11))
                .frame(width: 14)
                .foregroundStyle(current ? Color.white : .secondary)
            Text(host.title)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .foregroundStyle(current ? Color.white : .primary)
        .padding(.horizontal, 6)
        .frame(height: 22)
        .background(RoundedRectangle(cornerRadius: 5).fill(
            current ? Color.accentColor : hovering ? Color.primary.opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { store.connect(host, in: store.active) }
        .help("\(host.user)@\(host.host):\(host.port)\(host.path)\nClick to open in the active pane")
    }
}

/// Add or edit an SFTP server. The password goes to the login Keychain.
private struct ServerSheet: View {
    let store: Store
    let original: SFTPHost
    @Environment(\.dismiss) private var dismiss
    @State private var host: SFTPHost
    @State private var port = "22"
    @State private var password = ""

    init(store: Store, original: SFTPHost) {
        self.store = store
        self.original = original
        _host = State(initialValue: original)
        _port = State(initialValue: String(original.port))
    }

    private var isNew: Bool { !store.servers.contains { $0.id == original.id } }
    private var valid: Bool { !host.host.trimmingCharacters(in: .whitespaces).isEmpty && Int(port) != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "Add SFTP Server" : "Edit Server").font(.headline)
            Form {
                TextField("Name", text: $host.name, prompt: Text("optional"))
                TextField("Host", text: $host.host, prompt: Text("example.com or an ~/.ssh/config alias"))
                TextField("Port", text: $port)
                TextField("User", text: $host.user)
                SecureField("Password", text: $password, prompt: Text("leave empty to use your SSH key"))
                TextField("Folder", text: $host.path, prompt: Text("home folder"))
            }
            .formStyle(.columns)
            Text("The password is saved in your login Keychain. New host keys are accepted and remembered in ~/.ssh/known_hosts.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add and Connect" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!valid)
            }
        }
        .padding(18)
        .frame(width: 420)
        .onAppear {
            if !isNew { password = Keychain.password(account: original.account) ?? "" }
        }
    }

    private func save() {
        var h = host
        h.host = h.host.trimmingCharacters(in: .whitespaces)
        h.user = h.user.trimmingCharacters(in: .whitespaces)
        h.name = h.name.trimmingCharacters(in: .whitespaces)
        h.port = Int(port) ?? 22
        var path = h.path.trimmingCharacters(in: .whitespaces)
        if !path.isEmpty && !path.hasPrefix("/") { path = "/" + path }
        h.path = path
        let connect = isNew
        dismiss()
        store.saveServer(h, password: password, connectTo: connect ? store.active : nil)
    }
}

private struct SearchField: View {
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    let onEscape: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            TextField("Filter", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused(focused)
                .onExitCommand(perform: onEscape)
                .onSubmit(onEscape)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 22)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.07)))
        .help("Filter both panes by name (⌘F, Esc clears)")
    }
}

private struct StatusLine: View {
    let store: Store

    var body: some View {
        HStack(spacing: 6) {
            if let busy = store.busy {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if store.progress == nil { ProgressView().controlSize(.mini) }
                        Text(busy).help(busy)
                        Spacer(minLength: 0)
                        if let p = store.progress {
                            Text("\(Int(p * 100))%").monospacedDigit()
                        }
                        Button { store.cancelOperation() } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain)
                        .help("Stop")
                    }
                    if let p = store.progress {
                        ThinProgressBar(value: p, height: 3, rounded: true)
                        if let detail = store.progressDetail {
                            Text(detail).font(.system(size: 10)).monospacedDigit().foregroundStyle(.tertiary)
                        }
                    }
                }
            } else if let notice = store.notice {
                Text(notice).help(notice)
            } else {
                let l = store.left.url.lastPathComponent, r = store.right.url.lastPathComponent
                Text(store.active == .left ? "\(l) → \(r)" : "\(r) → \(l)")
                    .help("Copy and move go from the active pane to the other one. Tab switches panes.")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

// MARK: - Undo banner

private struct UndoBanner: View {
    let store: Store

    var body: some View {
        if let text = store.banner {
            HStack(spacing: 8) {
                Text(text)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if store.bannerUndoable {
                    Button("Undo") { store.undo() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 12, weight: .semibold))
                        .help("Undo (⌘Z)")
                }
                Button { store.dismissBanner() } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .frame(maxWidth: 460)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1)))
            .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

// MARK: - Rename

private struct RenameSheet: View {
    let store: Store
    let url: URL
    @State private var name = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rename “\(url.lastPathComponent)”")
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            RenameField(text: $name)
                .frame(height: 22)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rename") { commit() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 360)
        .onAppear { name = url.lastPathComponent }
    }

    private func commit() {
        store.rename(url, to: name)
        dismiss()
    }
}

/// Text field that selects the name without its extension when it appears, like Finder.
private struct RenameField: NSViewRepresentable {
    @Binding var text: String

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: RenameField
        init(_ parent: RenameField) { self.parent = parent }
        func controlTextDidChange(_ obj: Notification) {
            if let f = obj.object as? NSTextField { parent.text = f.stringValue }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let f = NSTextField(string: text)
        f.delegate = context.coordinator
        f.font = .systemFont(ofSize: 13)
        f.lineBreakMode = .byTruncatingMiddle
        DispatchQueue.main.async {
            f.stringValue = text
            f.window?.makeFirstResponder(f)
            let ns = text as NSString
            let ext = ns.pathExtension
            let length = ext.isEmpty || ns.hasPrefix(".") && ns.length == ext.count + 1 ? ns.length : ns.length - ext.count - 1
            f.currentEditor()?.selectedRange = NSRange(location: 0, length: length)
        }
        return f
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.currentEditor() == nil, nsView.stringValue != text { nsView.stringValue = text }
    }
}
