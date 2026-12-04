import AppKit
import SwiftUI

struct PaneView: View {
    let store: Store
    let pane: Pane
    var focus: FocusState<Side?>.Binding
    /// Visible columns, order and widths; changed by right-clicking the header. Saved across launches.
    @State private var columns: TableColumnCustomization<FileItem>
    private var columnsKey: String { "columns2-\(pane.side.rawValue)" }

    init(store: Store, pane: Pane, focus: FocusState<Side?>.Binding) {
        self.store = store
        self.pane = pane
        self.focus = focus
        let key = "columns2-\(pane.side.rawValue)"
        if let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode(TableColumnCustomization<FileItem>.self, from: data) {
            _columns = State(initialValue: saved)
        } else {
            _columns = State(initialValue: TableColumnCustomization())
        }
    }

    private var isActive: Bool { store.split && store.active == pane.side }

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(store: store, pane: pane, isActive: isActive)
            Divider()
            if store.tabs(pane.side).count > 1 {
                TabStrip(store: store, side: pane.side)
                Divider()
            }
            if pane.flat && pane.duplicates == nil {
                FlatBar(store: store, pane: pane)
                Divider()
            }
            if let dupes = pane.duplicates {
                DuplicatesView(store: store, pane: pane, session: dupes)
            } else if pane.isWeb {
                WebPaneView(controller: pane.web)
                    .overlay(alignment: .top) { WebPaneOverlay(controller: pane.web) }
                    .simultaneousGesture(TapGesture().onEnded { store.active = pane.side })
            } else {
            listing
                .overlay(alignment: .top) {
                    // Hairline progress on the pane receiving a copy/move.
                    if store.progressSides.contains(pane.side), let p = store.progress {
                        ThinProgressBar(value: p, height: 2, rounded: false)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .top) {
                    if store.regexSelectSide == pane.side {
                        RegexSelectBar(store: store, side: pane.side)
                            .padding(.top, 30)
                            .padding(.horizontal, 8)
                            .transition(.opacity)
                    }
                }
            }
            Divider()
            PaneFooter(store: store, pane: pane)
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        .background {
            if store.theme != .plain { ThemeBackground(theme: store.theme, surface: .pane(pane.side)) }
        }
        .clipped()
        .overlay(alignment: .top) {
            // Active pane marker.
            Rectangle()
                .fill(isActive ? Color.accentColor : .clear)
                .frame(height: 2)
        }
    }

    @ViewBuilder
    private var listing: some View {
        if pane.viewMode == .thumbnails { grid } else { table }
    }

    // MARK: Thumbnail grid

    private var grid: some View {
        let rows = store.visible(pane.side).filter { pane.depth($0.url) == 0 }
        let size = CGFloat(store.thumbSize)
        let du = pane.duMode && pane.url.isFileURL
        return GeometryReader { geo in
            let cell = size + 16
            let cols = max(1, Int((geo.size.width - 16) / (cell + 8)))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(cell), spacing: 8), count: cols), spacing: 10) {
                        ForEach(rows) { item in
                            ThumbCell(item: item, size: size, selected: pane.selection.contains(item.url),
                                      detail: pane.flat ? (item.subfolder.isEmpty ? nil : item.subfolder)
                                          : du ? pane.duSize(item, apparent: store.duApparent).map(Format.bytes) : nil)
                                .id(item.url)
                                .onTapGesture(count: 2) {
                                    store.active = pane.side
                                    store.open(pane.side, ids: [item.url])
                                }
                                // Select on press (a tap only fires on release, which felt late).
                                .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { v in
                                    if v.translation == .zero { select(item, in: rows) }
                                })
                                .onDrag { NSItemProvider(object: item.url as NSURL) }
                                .modifier(FolderDrop(store: store, folder: item.isDir ? item.url : nil))
                                .contextMenu {
                                    contextMenu(pane.selection.contains(item.url) ? pane.selection : [item.url])
                                }
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity)
                }
                .background(
                    // Clicking empty space clears the selection.
                    (store.theme == .plain ? Color(nsColor: .textBackgroundColor) : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture { store.active = pane.side; pane.selection = [] }
                )
                .contextMenu { contextMenu([]) }
                .onAppear { pane.gridColumns = cols }
                .onChange(of: cols) { pane.gridColumns = cols }
                .onChange(of: pane.scrollRequest) {
                    if let first = rows.first(where: { pane.selection.contains($0.url) }) {
                        proxy.scrollTo(first.id, anchor: pane.scrollMinimal ? nil : .center)
                    }
                }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused(focus, equals: pane.side)
        .onDrop(of: [.fileURL, .item], delegate: PaneDrop(store: store, pane: pane, rows: []))
        .overlay {
            if let error = pane.error {
                Text(error).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(20)
            } else if pane.loaded && rows.isEmpty {
                Text(store.search.isEmpty ? "Empty folder" : "No matches").foregroundStyle(.secondary)
            }
        }
    }

    /// Click selects; ⌘-click toggles; ⇧-click extends from the last selected item.
    private func select(_ item: FileItem, in rows: [FileItem]) {
        store.active = pane.side
        store.treeFocused = false
        store.focusRequest += 1
        let mods = NSEvent.modifierFlags
        if mods.contains(.command) {
            if pane.selection.contains(item.url) { pane.selection.remove(item.url) } else { pane.selection.insert(item.url) }
        } else if mods.contains(.shift), let anchor = rows.lastIndex(where: { pane.selection.contains($0.url) }),
                  let i = rows.firstIndex(where: { $0.url == item.url }) {
            pane.selection.formUnion(rows[min(anchor, i)...max(anchor, i)].map(\.url))
        } else {
            pane.selection = [item.url]
        }
    }

    private var table: some View {
        @Bindable var pane = pane
        let rows = store.visible(pane.side)
        let duTotal = pane.duMode ? pane.duTotal(apparent: store.duApparent) : 0
        return ScrollViewReader { proxy in
            Table(of: FileItem.self, selection: $pane.selection, sortOrder: $pane.sortOrder, columnCustomization: $columns) {
                TableColumn("Name", value: \.name, comparator: .localizedStandard) { item in
                    NameCell(item: item, mark: store.diff(item, in: pane.side), depth: pane.depth(item.url),
                             expanded: pane.isExpanded(item.url),
                             loading: pane.isExpanded(item.url) && pane.children[item.url] == nil) {
                        store.active = pane.side
                        pane.toggleExpanded(item)
                    }
                }
                .width(min: 120, ideal: 240)
                .customizationID("name")
                // Name always stays visible and first.
                .disabledCustomizationBehavior([.visibility, .reorder])

                TableColumn("Size", value: \.sortSize) { item in
                    SizeCell(store: store, pane: pane, item: item, total: duTotal)
                }
                .width(min: 50, ideal: 80, max: 140)
                .customizationID("size")

                TableColumn("Modified", value: \.modified) { item in
                    Text(Format.date(item.modified))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .width(min: 80, ideal: 130, max: 200)
                .customizationID("modified")

                TableColumn("Folder", value: \.subfolder) { item in
                    Text(item.subfolder.isEmpty ? "–" : item.subfolder)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .help(item.url.deletingLastPathComponent().path)
                }
                .width(min: 80, ideal: 180)
                .customizationID("folder")
                .defaultVisibility(.hidden)

                TableColumn("Kind", value: \.kind) { item in
                    Text(item.kind).foregroundStyle(.secondary).lineLimit(1)
                }
                .width(min: 60, ideal: 110, max: 200)
                .customizationID("kind")
                .defaultVisibility(.hidden)
            } rows: {
                ForEach(rows) { item in
                    // Drops: see PaneDrop (on a folder row into it, elsewhere into the pane's folder).
                    TableRow(item)
                        .itemProvider { NSItemProvider(object: item.url as NSURL) }
                }
            }
            .focused(focus, equals: pane.side)
            .modifier(NoTopScrollEdgeEffect())
            // A theme shows through the list: no white background, no row stripes.
            .scrollContentBackground(store.theme == .plain ? .automatic : .hidden)
            .alternatingRowBackgrounds(store.theme == .plain ? .automatic : .disabled)
            .background(TableTuner(side: pane.side))
            .environment(\.defaultMinListRowHeight, 20)
            .onAppear { columns[visibility: "folder"] = pane.flat ? .visible : .hidden }
            .onChange(of: pane.flat) { columns[visibility: "folder"] = pane.flat ? .visible : .hidden }
            .onChange(of: columns) {
                if let data = try? JSONEncoder().encode(columns) {
                    UserDefaults.standard.set(data, forKey: columnsKey)
                }
            }
            .onChange(of: pane.scrollRequest) {
                if let first = rows.first(where: { pane.selection.contains($0.url) }) {
                    proxy.scrollTo(first.id, anchor: pane.scrollMinimal ? nil : .center)
                } else if let top = rows.first {
                    proxy.scrollTo(top.id, anchor: .top)
                }
            }
            .onDrop(of: [.fileURL, .item], delegate: PaneDrop(store: store, pane: pane, rows: rows))
            .contextMenu(forSelectionType: FileItem.ID.self) { ids in
                contextMenu(ids)
            } primaryAction: { ids in
                store.active = pane.side
                store.open(pane.side, ids: ids)
            }
            .overlay {
                if let error = pane.error {
                    VStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.secondary)
                        Text(error).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        // macOS protects some folders (the Trash, Mail, Safari…) unless the app has Full Disk Access.
                        if pane.url.isFileURL, error.localizedCaseInsensitiveContains("permission") {
                            Text("Kinder needs Full Disk Access to show this folder.")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Open Privacy Settings…") { Store.openFullDiskAccessSettings() }
                                .controlSize(.small)
                        }
                    }
                    .padding(20)
                } else if !pane.loaded && pane.isRemote {
                    ProgressView().controlSize(.small)
                } else if pane.loaded && rows.isEmpty {
                    Text(store.search.isEmpty ? "Empty folder" : "No matches").foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func contextMenu(_ ids: Set<URL>) -> some View {
        let side = pane.side
        let other = store.pane(side.other).url.lastPathComponent
        let items = pane.allItems.filter { ids.contains($0.url) }
        if ids.isEmpty {
            Button("New Folder") { store.newFolder(side) }
            Button("New Text File") { store.newFile(side, ext: "txt") }
            Button("New Markdown File") { store.newFile(side, ext: "md") }
            Button("Paste") { store.paste(into: side, move: false) }
            Divider()
            Button("Add This Folder to Favorites (⌃⌘T)") { store.addFavorite(pane.url) }
            if pane.url.isFileURL { Button("Share This Folder on Network…") { store.lan.add(pane.url); store.lan.showSheet = true } }
            if pane.url.isFileURL {
                Button("Find Duplicates in This Folder…") { store.findDuplicates([pane.url], side: side) }
                Button("Remove Empty Folders…") { store.removeEmptyFolders(in: pane.url, side: side) }
                let otherURL = store.pane(side.other).url
                if store.split, otherURL.isFileURL, otherURL != pane.url {
                    Button("Find Files Also in “\(other)”…") { store.findDuplicates([pane.url, otherURL], side: side) }
                }
            }
            if !pane.isRemote {
                Button("Show in Finder") { store.showInFinder([pane.url], select: false) }
            }
            if !pane.isWeb { Button("Open in Terminal (⌥⌘T)") { store.openTerminal(side, folder: pane.url) } }
            if store.isInTrash(pane.url) { Button("Empty Trash… (⇧⌘⌫)") { store.emptyTrash() } }
            Divider()
            Button("Select by Pattern… (⌘S)") { store.active = side; store.showRegexSelect() }
            if !pane.isRemote {
                Button(pane.duMode ? "Hide Disk Usage (⇧⌘U)" : "Show Disk Usage (⇧⌘U)") { store.toggleDiskUsage(side) }
            }
            Button("Copy Path") { pane.selection = []; store.copyPath(side) }
        } else {
            Button("Open") { store.open(side, ids: ids) }
            let files = items.filter { !$0.isDir }
            if let first = files.first, files.count == items.count {
                let type = store.contentType(first)
                let apps = store.apps(for: type)
                Menu("Open With") {
                    ForEach(apps.all.prefix(25), id: \.self) { app in
                        Button {
                            store.openSelection(side, ids: ids, with: app)
                        } label: {
                            Label { Text(Store.appName(app) + (app == apps.default ? " (default)" : "")) }
                                icon: { Image(nsImage: Store.appIcon(app)) }
                        }
                    }
                    if !apps.all.isEmpty { Divider() }
                    Button("Other…") { store.openSelection(side, ids: ids, with: nil) }
                }
                Menu("Always Open With") {
                    ForEach(apps.all.prefix(25), id: \.self) { app in
                        Button {
                            store.setDefaultApp(app, for: type, example: first.name)
                        } label: {
                            Label { Text(Store.appName(app) + (app == apps.default ? " ✓" : "")) }
                                icon: { Image(nsImage: Store.appIcon(app)) }
                        }
                        .disabled(app == apps.default)
                    }
                    if !apps.all.isEmpty { Divider() }
                    Button("Other…") { store.setDefaultApp(nil, for: type, example: first.name) }
                }
            }
            Button("Quick Look (Space)") { store.active = side; store.toggleQuickLook(side) }
            if !pane.isRemote, !items.isEmpty,
               items.allSatisfy({ !$0.isDir && $0.url.pathExtension.lowercased() == "pdf" }) {
                Menu("Extract from PDF") {
                    ForEach(PDFExtraction.allCases, id: \.self) { kind in
                        Button(kind.title) { store.extractFromPDFs(items.map(\.url), kind, side: side) }
                    }
                }
            }
            if items.count == 1, let item = items.first, item.isPackage {
                Button("Show Package Contents") { store.navigate(side, to: item.url) }
            }
            if items.count == 1, let item = items.first, item.isDir {
                Button("Open in New Tab (⌘T)") { store.newTab(side, url: item.url) }
                Button("Open in Other Pane") { store.navigate(side.other, to: item.url) }
                Button("Open in Terminal (⌥⌘T)") { store.openTerminal(side, folder: item.url) }
                Button("Add to Favorites (⌃⌘T)") { store.addFavorite(item.url) }
                if item.url.isFileURL { Button("Share on Network…") { store.lan.add(item.url); store.lan.showSheet = true } }
                if item.url.isFileURL { Button("Find Duplicates…") { store.findDuplicates([item.url], side: side) } }
                if item.url.isFileURL { Button("Remove Empty Folders…") { store.removeEmptyFolders(in: item.url, side: side) } }
            }
            Divider()
            Button("Copy to “\(other)” (F5)") { store.active = side; store.transfer(move: false) }
            Button("Move to “\(other)” (F6)") { store.active = side; store.transfer(move: true) }
            Divider()
            if ids.count > 1 {
                Button("Rename \(ids.count) Items… (F2)") { store.active = side; store.beginBatchRename(side) }
                    .disabled(pane.isRemote)
            } else {
                Button("Rename… (F2)") { store.beginRename(side) }
                Button("Batch Rename…") { store.active = side; store.beginBatchRename(side) }.disabled(pane.isRemote)
            }
            Button("New Folder with Selection (⌃⌘N)") { store.active = side; store.newFolderWithSelection(side) }
            if !pane.isRemote { Button("Copy (⌘C)") { store.copyToPasteboard(side) } }
            Button("Copy Path") { store.copyPath(side) }
            if !pane.isRemote { Button("Show in Finder") { store.revealInFinder(side) } }
            Divider()
            Button(pane.isRemote ? "Delete… (⌫)" : "Move to Trash (⌫)") { store.trashSelection(side) }
        }
    }
}

private struct NameCell: View {
    let item: FileItem
    let mark: DiffMark?
    var depth = 0
    var expanded = false
    var loading = false
    var onToggle: () -> Void = {}

    var body: some View {
        HStack(spacing: 5) {
            // Disclosure arrow (folders only); nested rows are indented one step per level.
            // A plain image with a tap handler: a Button per row makes window resizing much slower.
            Image(systemName: loading ? "ellipsis" : expanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 12, height: 16)
                .opacity(item.isDir ? 1 : 0)
                .contentShape(Rectangle())
                .onTapGesture { if item.isDir { onToggle() } }
                .padding(.leading, CGFloat(depth) * 16)
            Image(nsImage: IconCache.icon(item.url, isDir: item.isDir))
                .resizable()
                .frame(width: 16, height: 16)
                .opacity(item.isHidden ? 0.5 : 1)
            Text(item.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(item.isHidden ? .secondary : .primary)
                .help(item.name)
            if item.isSymlink {
                Image(systemName: "arrow.turn.up.right")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let mark {
                Circle().fill(mark.color).frame(width: 7, height: 7).help(mark.help)
            }
        }
    }
}

private struct PaneHeader: View {
    let store: Store
    let pane: Pane
    let isActive: Bool
    /// The header's width: narrow panes fold the less-used buttons into one menu, so the path
    /// keeps room to be read.
    @State private var width: CGFloat = 1000
    @Environment(\.headerInset) private var inset
    private var compact: Bool { width - inset < 600 }
    /// Very narrow: back and forward go too (⌘[ and ⌘] still work).
    private var tiny: Bool { width - inset < 400 }

    var body: some View {
        HStack(spacing: 2) {
            if pane.isWeb {
                WebHeaderButtons(controller: pane.web, fallbackBack: { store.goBack(pane.side) },
                                 canFallBack: !pane.back.isEmpty)
            } else {
                if !tiny {
                    IconButton(systemName: "chevron.left", help: "Back (⌘[)") { store.goBack(pane.side) }
                        .disabled(pane.back.isEmpty)
                    IconButton(systemName: "chevron.right", help: "Forward (⌘])") { store.goForward(pane.side) }
                        .disabled(pane.forward.isEmpty)
                }
                IconButton(systemName: "arrow.up", help: "Enclosing Folder (⌘↑)") { store.goUp(pane.side) }
            }
            if pane.isWeb || store.goToSide == pane.side {
                AddressBar(initial: pane.isWeb ? pane.url.absoluteString : Format.path(pane.url),
                           autoFocus: store.goToSide == pane.side,
                           onSubmit: { store.goTo($0, in: pane.side) },
                           onCancel: { store.goToSide = nil; store.focusRequest += 1 })
                    .padding(.leading, 4)
                    .frame(maxWidth: .infinity)
            } else {
                Breadcrumb(store: store, pane: pane, isActive: isActive)
                    .padding(.leading, 4)
                    .frame(minWidth: 80, maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
                    .onTapGesture(count: 2) { store.active = pane.side; store.showGoTo() }
            }
            if pane.loading && pane.isRemote {
                ProgressView().controlSize(.mini)
            }
            if pane.duMode && !pane.isRemote {
                DUBadge(store: store, pane: pane, compact: compact)
            }
            if !pane.isWeb && compact {
                moreMenu
            } else if !pane.isWeb {
                Menu {
                    Button("Text File (.txt)") { store.active = pane.side; store.newFile(pane.side, ext: "txt") }
                    Button("Markdown File (.md)") { store.active = pane.side; store.newFile(pane.side, ext: "md") }
                } label: {
                    Image(systemName: "doc.badge.plus").font(.system(size: 12))
                }
                .menuStyle(.borderlessButton)
        .focusable(false)
                .menuIndicator(.hidden)
                .fixedSize()
                .frame(width: 24, height: 22)
                .help("New Text File")
                IconButton(systemName: "folder.badge.plus", help: "New Folder (F7)") {
                    store.active = pane.side; store.newFolder(pane.side)
                }
                TerminalMenu(store: store, pane: pane)
                IconButton(systemName: pane.flat ? "rectangle.stack.fill" : "rectangle.stack",
                           help: pane.flat ? "Back to This Folder Only (⌘B)" : "Show All Files in Subfolders (⌘B)") {
                    store.toggleFlat(pane.side)
                }
                IconButton(systemName: pane.viewMode == .list ? "square.grid.2x2" : "list.bullet",
                           help: pane.viewMode == .list ? "Show as Thumbnails (⌘1)" : "Show as List (⌘2)") {
                    store.setViewMode(pane.viewMode == .list ? .thumbnails : .list, pane.side)
                }
            }
            if !tiny { IconButton(systemName: "plus", help: "New Tab (⌘T)") { store.newTab(pane.side) } }
            // Split / close the second pane, at the outer right edge.
            if !store.split {
                IconButton(systemName: "rectangle.split.2x1", help: "Split View (⌘\\)") { store.toggleSplit() }
            } else if pane.side == .right {
                IconButton(systemName: "xmark", help: "Close This Pane") { store.closeRightPane() }
            }
        }
        .padding(.horizontal, 6)
        .padding(.leading, inset)
        // Same height as the (invisible) title bar, so the table never sits under it:
        // macOS 26 blurs scrolling content that slides beneath the title bar.
        .frame(height: 32)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .clipped()
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
        .background(WindowDragArea())
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { store.active = pane.side; store.focusRequest += 1 })
    }
}

extension PaneHeader {
    /// Narrow panes: new file/folder, terminal, Files in Subfolders and the view switch in one menu.
    var moreMenu: some View {
        Menu {
            Button("New Text File") { store.active = pane.side; store.newFile(pane.side, ext: "txt") }
            Button("New Markdown File") { store.active = pane.side; store.newFile(pane.side, ext: "md") }
            Button("New Folder (F7)") { store.active = pane.side; store.newFolder(pane.side) }
            Divider()
            Button("Open in Terminal (⌥⌘T)") { store.active = pane.side; store.openTerminal(pane.side, folder: pane.url) }
            if !pane.isRemote && !store.commands.commands.isEmpty {
                Menu("Run Command") {
                    ForEach(store.commands.commands) { cmd in
                        Button(cmd.name) { store.active = pane.side; store.runCommand(cmd, side: pane.side) }
                    }
                }
            }
            Divider()
            Button(pane.flat ? "Back to This Folder Only (⌘B)" : "Show All Files in Subfolders (⌘B)") { store.toggleFlat(pane.side) }
            Button(pane.viewMode == .list ? "Show as Thumbnails (⌘1)" : "Show as List (⌘2)") {
                store.setViewMode(pane.viewMode == .list ? .thumbnails : .list, pane.side)
            }
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 12))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .focusable(false)
        .fixedSize()
        .frame(width: 24, height: 22)
        .help("New file or folder, Terminal, Files in Subfolders, view")
    }
}

/// A side's tabs, shown under the header once there are two or more (like Finder).
/// Click selects, × or middle-click closes, drag reorders.
private struct TabStrip: View {
    let store: Store
    let side: Side
    @State private var dragging: Int?

    var body: some View {
        let tabs = store.tabs(side)
        let selected = store.selectedTab(side)
        HStack(spacing: 0) {
            ForEach(Array(tabs.enumerated()), id: \.element.id) { i, p in
                TabButton(title: p.tabTitle, icon: p.duplicates != nil ? "square.on.square" : p.isWeb ? "globe" : p.isRemote ? "server.rack" : nil,
                          selected: i == selected, help: p.isWeb ? p.url.absoluteString : Format.path(p.url),
                          select: { store.selectTab(side, i) }, close: { store.closeTab(side, i) })
                    .contextMenu {
                        Button("New Tab (⌘T)") { store.selectTab(side, i); store.newTab(side) }
                        Button("Close Tab (⌘W)") { store.closeTab(side, i) }
                        Button("Close Other Tabs") { store.closeOtherTabs(side, keep: i) }
                        Divider()
                        Button("Open in Other Pane") { store.navigate(side.other, to: p.url) }
                    }
                    .onDrag {
                        dragging = i
                        return NSItemProvider(object: "kinder-tab" as NSString)
                    }
                    .onDrop(of: [.text], delegate: TabDrop(index: i, dragging: $dragging) { from, to in
                        store.moveTab(side, from: from, to: to)
                    })
                if i < tabs.count - 1 && i != selected && i + 1 != selected {
                    Divider().frame(height: 12)
                }
            }
        }
        .padding(.horizontal, 4)
        .frame(height: 24)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(0.04))
    }
}

/// Reorders while hovering over another tab during a tab drag.
private struct TabDrop: DropDelegate {
    let index: Int
    @Binding var dragging: Int?
    let move: (Int, Int) -> Void

    func dropEntered(info: DropInfo) {
        guard let from = dragging, from != index else { return }
        move(from, index > from ? index + 1 : index)
        dragging = index
    }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool { dragging = nil; return true }
}

private struct TabButton: View {
    let title: String
    let icon: String?
    let selected: Bool
    let help: String
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            // Close button on hover (left, like Safari/Finder), keeps the title centred.
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .frame(width: 14, height: 14)
                .background(Circle().fill(Color.primary.opacity(hovering ? 0.1 : 0)))
                .opacity(hovering ? 1 : 0)
                .contentShape(Rectangle())
                .onTapGesture(perform: close)
                .help("Close Tab (⌘W)")
            Spacer(minLength: 0)
            if let icon {
                Image(systemName: icon).font(.system(size: 9)).foregroundStyle(.secondary)
            }
            Text(title)
                .font(.system(size: 11, weight: selected ? .medium : .regular))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            Color.clear.frame(width: 14, height: 14)
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity)
        .frame(height: 20)
        .foregroundStyle(selected ? .primary : .secondary)
        .background(RoundedRectangle(cornerRadius: 5).fill(
            selected ? Color(nsColor: .controlBackgroundColor) : hovering ? Color.primary.opacity(0.06) : .clear))
        .shadow(color: selected ? .black.opacity(0.12) : .clear, radius: 0.5, y: 0.5)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: select)
        .help(help)
        .background(MiddleClick(action: close))
    }
}

/// Middle-click closes a tab.
private struct MiddleClick: NSViewRepresentable {
    let action: () -> Void
    func makeNSView(context: Context) -> NSView { View(action: action) }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? View)?.action = action }
    final class View: NSView {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { action() } else { super.otherMouseUp(with: event) } }
    }
}

/// Clickable path: "~ › Documents › Project". Earlier parts shrink first so the current folder stays readable.
private struct Breadcrumb: View {
    let store: Store
    let pane: Pane
    let isActive: Bool

    private struct Crumb { let title: String; let icon: String?; let url: URL }

    /// The whole path if it fits; otherwise the middle folders fold into "…" (nearest the root
    /// first), like Finder's path bar; at the narrowest, "…" and the current folder, which
    /// truncates last.
    var body: some View {
        let crumbs = crumbs
        let n = crumbs.count
        ViewThatFits(in: .horizontal) {
            row(crumbs, shown: Array(0..<n), fixed: true)
            // Root, "…", then the last k folders.
            ForEach(Array(stride(from: n - 2, through: 1, by: -1)), id: \.self) { k in
                row(crumbs, shown: [0] + Array((n - k)..<n), fixed: true)
            }
            row(crumbs, shown: [n - 1], fixed: false)
        }
        .lineLimit(1)
    }

    private enum Part: Hashable { case crumb(Int), more, arrow(Int) }

    /// The parts of one row: shown crumbs with arrows between them, and "…" wherever folders are left out.
    private func parts(_ count: Int, shown: [Int]) -> [Part] {
        var out: [Part] = []
        var prev: Int? = nil
        for i in shown {
            let gap = prev.map { i > $0 + 1 } ?? (i > 0)
            if gap {
                if prev != nil { out.append(.arrow(-i)) }
                out.append(.more)
                out.append(.arrow(i))
            } else if prev != nil {
                out.append(.arrow(i))
            }
            out.append(.crumb(i))
            prev = i
        }
        return out
    }

    private func row(_ crumbs: [Crumb], shown: [Int], fixed: Bool) -> some View {
        let hidden = (0..<crumbs.count).filter { !shown.contains($0) }
        return HStack(spacing: 1) {
            ForEach(parts(crumbs.count, shown: shown), id: \.self) { part in
                switch part {
                case .arrow: chevron
                case .more: more(crumbs, hidden)
                case .crumb(let i):
                    let c = crumbs[i]
                    CrumbButton(title: c.title, icon: c.icon, isLast: i == crumbs.count - 1, isActive: isActive) {
                        store.active = pane.side
                        if c.url != pane.url { store.navigate(pane.side, to: c.url) }
                    }
                    .fixedSize(horizontal: fixed, vertical: false)
                    .layoutPriority(i == crumbs.count - 1 ? 1 : 0)
                    .help(Format.path(c.url))
                }
            }
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(.secondary)
    }

    /// The folded folders, to jump to.
    private func more(_ crumbs: [Crumb], _ hidden: [Int]) -> some View {
        Menu {
            ForEach(hidden.reversed(), id: \.self) { i in
                Button(crumbs[i].title) {
                    store.active = pane.side
                    store.navigate(pane.side, to: crumbs[i].url)
                }
            }
        } label: {
            Text("…").font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .focusable(false)
        .fixedSize()
        .help(hidden.map { crumbs[$0].title }.joined(separator: " › "))
    }

    private var crumbs: [Crumb] {
        let url = pane.url
        var out: [Crumb] = []
        var comps = url.path.split(separator: "/").map(String.init)
        var base: URL
        if url.isRemote {
            base = url.withPath("/")
            out.append(Crumb(title: url.host ?? "server", icon: "server.rack", url: base))
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser.path.split(separator: "/").map(String.init)
            if comps.count >= home.count, Array(comps.prefix(home.count)) == home {
                base = FileManager.default.homeDirectoryForCurrentUser
                out.append(Crumb(title: "~", icon: "house", url: base.normalized))
                comps.removeFirst(home.count)
            } else {
                base = URL(fileURLWithPath: "/")
                out.append(Crumb(title: "/", icon: "internaldrive", url: base))
            }
        }
        for c in comps {
            base = base.appendingPathComponent(c)
            out.append(Crumb(title: c, icon: nil, url: base.normalized))
        }
        return out
    }
}

private struct CrumbButton: View {
    let title: String
    let icon: String?
    let isLast: Bool
    let isActive: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if let icon {
                    Image(systemName: icon).font(.system(size: 10))
                }
                if icon == nil || title != "~" && title != "/" {
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .font(.system(size: 12, weight: isLast && isActive ? .semibold : .regular))
            .foregroundStyle(isLast ? Color.primary : Color.secondary)
            .padding(.horizontal, 4)
            .frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 4).fill(hovering ? Color.primary.opacity(0.1) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct PaneFooter: View {
    let store: Store
    let pane: Pane

    var body: some View {
        let rows = store.visible(pane.side)
        let selected = pane.selectedItems
        if pane.isWeb {
            WebFooter(controller: pane.web)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .frame(height: 20)
        } else {
        HStack(spacing: 8) {
            if pane.duMode && !pane.isRemote && selected.isEmpty {
                let total = pane.duTotal(apparent: store.duApparent)
                Button {
                    store.duApparent.toggle()
                } label: {
                    Text("\(Format.bytes(total)) \(store.duApparent ? "apparent" : "on disk")")
                        .underline(false)
                }
                .buttonStyle(.plain)
                .help(store.duApparent ? "Showing file lengths. Click to show space used on disk."
                                       : "Showing space used on disk. Click to show file lengths (apparent size).")
                Text("· " + Format.count(rows.count, "item"))
                if pane.duScanning && !pane.duRefreshOnly {
                    let pct = pane.duCount > 0 ? pane.duDone * 100 / pane.duCount : 0
                    Text("· scanning \(pct)%…")
                }
            } else if pane.flat && pane.flatListing {
                Text("Listing… \(Format.count(pane.items.count, "file"))")
            } else if selected.isEmpty {
                Text(Format.count(rows.count, pane.flat ? "file" : "item") + (pane.flatTruncated ? " (stopped at \(FlatListing.limit.formatted()))" : ""))
            } else {
                let bytes = selected.reduce(Int64(0)) { $0 + (store.displaySize($1, in: pane.side) ?? 0) }
                Text("\(selected.count) of \(rows.count) selected" + (bytes > 0 ? ", \(Format.bytes(bytes))" : ""))
            }
            if store.compare {
                let counts = store.diffCounts(pane.side)
                ForEach([DiffMark.onlyHere, .newer, .older, .differs], id: \.self) { m in
                    if let n = counts[m], n > 0 {
                        HStack(spacing: 3) {
                            Circle().fill(m.color).frame(width: 6, height: 6)
                            Text("\(n)")
                        }
                        .help(m.help)
                    }
                }
            }
            Spacer(minLength: 4)
            if let free = pane.freeSpace {
                Text("\(Format.bytes(free)) free")
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 8)
        .frame(height: 20)
        }
    }
}

private struct NoTopScrollEdgeEffect: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectHidden(true, for: .top)
        } else {
            content
        }
    }
}

/// ⌘S: type a regular expression (matched against names, case-insensitive) and press Return.
private struct RegexSelectBar: View {
    let store: Store
    let side: Side
    @State private var pattern = ""
    @FocusState private var focused: Bool

    var body: some View {
        let hits = store.regexMatches(side, pattern: pattern)
        HStack(spacing: 6) {
            Image(systemName: "checklist")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            TextField("Select names matching regex, e.g. \\.jpe?g$", text: $pattern)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .focused($focused)
                .onSubmit { apply(add: NSEvent.modifierFlags.contains(.shift)) }
                .onExitCommand { store.closeRegexSelect() }
            Text(hits.map { "\($0.count)" } ?? "invalid")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(hits == nil ? Color.red : .secondary)
                .help("Matching items. Return selects them, ⇧Return adds them to the selection.")
            Menu {
                ForEach(SelectPreset.all) { preset in
                    Button {
                        pattern = preset.kind == .files && preset.pattern != ".*" ? preset.pattern : pattern
                        store.applyRegexSelect(side, pattern: preset.pattern, kind: preset.kind)
                    } label: {
                        Label(preset.title, systemImage: preset.icon)
                    }
                }
                Divider()
                Button("Invert Selection") { store.invertSelection(side) }
                Button("Select None") {
                    store.pane(side).selection = []
                    store.closeRegexSelect()
                }
            } label: {
                Image(systemName: "line.3.horizontal.decrease.circle")
            }
            .menuStyle(.borderlessButton)
        .focusable(false)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Quick selections")
            Button { store.closeRegexSelect() } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Close (Esc)")
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .frame(maxWidth: 440)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(hits == nil ? Color.red.opacity(0.6) : Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
        .onAppear {
            pattern = store.regexPattern
            DispatchQueue.main.async { focused = true }
        }
    }

    private func apply(add: Bool) {
        store.regexPattern = pattern
        store.applyRegexSelect(side, pattern: pattern, add: add)
    }
}

/// Size column: scanned folder sizes in disk usage mode, with a bar showing the share of the folder.
private struct SizeCell: View {
    let store: Store
    let pane: Pane
    let item: FileItem
    let total: Int64

    var body: some View {
        let du = pane.duMode && !pane.isRemote
        let size = du ? pane.duSize(item, apparent: store.duApparent) : (item.isDir ? nil : item.size)
        let fraction = du && total > 0 ? Double(size ?? 0) / Double(total) : 0
        Group {
            if du && size == nil {
                ProgressView().controlSize(.mini).scaleEffect(0.7)
            } else {
                Text(size.map(Format.bytes) ?? "--")
                    .monospacedDigit()
                    .foregroundStyle(du && fraction >= 0.1 ? .primary : .secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .background(alignment: .leading) {
            if du && fraction > 0 {
                // Scaled instead of measured: a GeometryReader per row is costly while resizing.
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor.opacity(0.22))
                    .scaleEffect(x: max(0.02, fraction), y: 1, anchor: .leading)
                    .padding(.vertical, 2)
            }
        }
        .help(du && total > 0 ? String(format: "%.1f%% of this folder", fraction * 100) : "")
    }
}

/// Header chip while a pane is in disk usage mode.
private struct DUBadge: View {
    let store: Store
    let pane: Pane
    var compact = false

    var body: some View {
        HStack(spacing: 4) {
            if pane.duScanning {
                ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 10, height: 10)
            } else {
                Image(systemName: "chart.bar.xaxis").font(.system(size: 9, weight: .semibold))
            }
            if !compact { Text("Disk Usage").font(.system(size: 10, weight: .semibold)) }
            Button { store.toggleDiskUsage(pane.side) } label: {
                Image(systemName: "xmark").font(.system(size: 7, weight: .bold))
            }
            .buttonStyle(.plain)
            .help("Leave Disk Usage mode (⇧⌘U)")
        }
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(Capsule().fill(Color.accentColor.opacity(0.14)))
        .fixedSize()
        .help("Sorted by size, largest first. ⌘R rescans.")
    }
}

/// One thumbnail: picture (or icon) and name. Generated when it scrolls into view; cancelled if it
/// scrolls out first.
/// Makes a folder (grid cell, tree row) a drop target, outlined while something hovers over it.
struct FolderDrop: ViewModifier {
    let store: Store
    let folder: URL?
    @State private var targeted = false

    func body(content: Content) -> some View {
        if let folder {
            content
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor, lineWidth: 2).opacity(targeted ? 1 : 0))
                .dropDestination(for: URL.self) { urls, _ in store.drop(urls, into: folder) } isTargeted: { targeted = $0 }
        } else {
            content
        }
    }
}

private struct ThumbCell: View {
    let item: FileItem
    let size: CGFloat
    let selected: Bool
    let detail: String?
    @State private var image: NSImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .shadow(color: .black.opacity(0.18), radius: 1.5, y: 0.5)
                } else {
                    Image(nsImage: IconCache.icon(item.url, isDir: item.isDir))
                        .resizable()
                        .scaledToFit()
                        .padding(size * 0.12)
                }
            }
            .frame(width: size, height: size)
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.primary.opacity(0.12) : .clear))
            Text(item.name)
                .font(.system(size: 11))
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .foregroundStyle(selected ? Color.white : item.isHidden ? .secondary : .primary)
                .background(RoundedRectangle(cornerRadius: 4).fill(selected ? Color.accentColor : .clear))
                .frame(width: size + 16)
            if let detail {
                Text(detail).font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .help(item.name)
        .task(id: "\(item.url.path)|\(Int(size))|\(item.modified.timeIntervalSince1970)") {
            guard Thumbnails.hasThumbnail(item) else { image = nil; return }
            let px = Thumbnails.bucket(forPoints: size, scale: scale)
            image = await Thumbnails.image(for: item, px: px)
        }
    }
}

/// Shown under the header while a tab lists all files in subfolders.
private struct FlatBar: View {
    let store: Store
    let pane: Pane

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "rectangle.stack.fill").foregroundStyle(Color.accentColor)
            Text("All files in subfolders").fontWeight(.medium)
            Text("· " + (pane.flatListing ? "listing… \(pane.items.count.formatted())" : Format.count(pane.items.count, "file")))
                .foregroundStyle(.secondary).monospacedDigit()
            if pane.flatTruncated {
                Text("· stopped at \(FlatListing.limit.formatted()): open a smaller folder to see everything")
                    .foregroundStyle(.orange)
            }
            Spacer(minLength: 4)
            Button { store.toggleFlat(pane.side) } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Back to This Folder Only (⌘B)")
        }
        .font(.system(size: 11))
        .lineLimit(1)
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(Color.accentColor.opacity(0.08))
    }
}

/// Drops on the list: onto a folder row moves/copies into that folder (the row lights up), onto
/// anything else into the pane's folder. The row comes from the AppKit table and is checked
/// against the current rows, so a list that changes during the drag can't point past its end.
struct PaneDrop: DropDelegate {
    let store: Store
    let pane: Pane
    let rows: [FileItem]

    private func folderRow(_ info: DropInfo) -> (index: Int, url: URL)? {
        guard let i = TableTuner.row(at: info.location, side: pane.side), rows.indices.contains(i), rows[i].isDir else { return nil }
        return (i, rows[i].url)
    }

    /// Files, or file promises: Mail attachments, photos from Photos, files from other apps that
    /// write them only once you drop (the app saves them into the folder).
    private static var hasPromises: Bool {
        NSPasteboard(name: .drag).canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil)
    }

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.fileURL]) || Self.hasPromises
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        TableTuner.highlight(row: folderRow(info)?.index, side: pane.side)
        return DropProposal(operation: NSEvent.modifierFlags.contains(.option) ? .copy : .move)
    }

    func dropExited(info: DropInfo) { TableTuner.highlight(row: nil, side: pane.side) }

    func performDrop(info: DropInfo) -> Bool {
        TableTuner.highlight(row: nil, side: pane.side)
        let target = folderRow(info)?.url ?? pane.url
        // File URLs straight from the drag (MailMate offers a cache file next to its promise; the
        // item provider route resolved to the empty promise instead).
        let pb = NSPasteboard(name: .drag)
        let direct = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !direct.isEmpty {
            dropFiles(direct, into: target, fromOtherApp: Self.isFromOtherApp(direct, pb))
            return true
        }
        let providers = info.itemProviders(for: [.fileURL])
        if providers.isEmpty, Self.hasPromises { return receivePromises(into: target) }
        guard !providers.isEmpty else { return false }
        let group = DispatchGroup()
        let lock = NSLock()
        nonisolated(unsafe) var urls: [URL] = []
        for p in providers {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { u, _ in
                if let u { lock.withLock { urls.append(u) } }
                group.leave()
            }
        }
        group.notify(queue: .main) { [store] in
            MainActor.assumeIsolated { _ = store.drop(urls, into: target) }
        }
        return true
    }

    /// Another app's attachment or export (a file in its cache or temporary folder, or offered
    /// with a promise): copied, so the app keeps its own copy, like Finder does.
    static func isFromOtherApp(_ urls: [URL], _ pb: NSPasteboard) -> Bool {
        if pb.types?.contains(NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData")) == true { return true }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let places = [home + "/Library/Caches/", home + "/Library/Containers/", home + "/Library/Group Containers/",
                      "/private/var/folders/", "/var/folders/", NSTemporaryDirectory()]
        return urls.contains { u in places.contains { u.path.hasPrefix($0) } }
    }

    private func dropFiles(_ urls: [URL], into target: URL, fromOtherApp: Bool) {
        let store = store
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if fromOtherApp { store.transfer(urls, to: target, move: false) } else { _ = store.drop(urls, into: target) }
            }
        }
    }

    /// Asks the other app to write its promised files into `target` (a folder on this Mac).
    private func receivePromises(into target: URL) -> Bool {
        guard target.isFileURL,
              let receivers = NSPasteboard(name: .drag).readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver],
              !receivers.isEmpty else {
            NSSound.beep(); store.flash("Attachments and other promised files can only be saved into a folder on this Mac")
            return false
        }
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        // Apps report each file as it's written; the drop is done half a second after the last one.
        let state = PromiseBatch(store: store, target: target)
        for r in receivers {
            r.receivePromisedFiles(atDestination: target, options: [:], operationQueue: queue) { url, error in
                DispatchQueue.main.async { MainActor.assumeIsolated { state.add(url, error) } }
            }
        }
        store.flash("Saving…")
        return true
    }
}

/// Files written for one drop of promised files; reports them (with Undo) once they stop coming.
@MainActor final class PromiseBatch {
    let store: Store
    let target: URL
    private var saved: [URL] = []
    private var failure: Error?
    private var finish: DispatchWorkItem?

    init(store: Store, target: URL) { self.store = store; self.target = target }

    func add(_ url: URL, _ error: Error?) {
        if let error { failure = error } else { saved.append(url) }
        finish?.cancel()
        let work = DispatchWorkItem { [self] in done() }
        finish = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func done() {
        if !saved.isEmpty {
            let files = saved
            let label = files.count == 1 ? "Saved “\(files[0].lastPathComponent)”" : "Saved \(files.count) items"
            store.pushUndo(label) { for u in files { try FileOps.trash(u) } }
            store.flash(label + " to “\(target.lastPathComponent)”")
        }
        if let failure { NSSound.beep(); store.flash("Couldn't save: \(failure.localizedDescription)") }
        store.reloadAll()
    }
}
