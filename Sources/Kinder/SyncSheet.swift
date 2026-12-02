import SwiftUI

/// Compares the two panes' folders recursively and copies/updates/deletes to make them match.
struct SyncSheet: View {
    let store: Store
    @Environment(\.dismiss) private var dismiss
    @AppStorage("syncDeleteExtras") private var deleteExtras = false
    @AppStorage("syncIncludeHidden") private var includeHidden = false
    @State private var direction: SyncDirection = .leftToRight
    @State private var plan: [SyncItem]?
    @State private var excluded = Set<SyncItem.ID>()
    @State private var selection = Set<SyncItem.ID>()
    @State private var scanTask: Task<Void, Never>?
    @State private var scanError: String?

    private var leftRoot: URL { store.left.url }
    private var rightRoot: URL { store.right.url }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sync Folders").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 3) {
                GridRow {
                    Text("Left").foregroundStyle(.secondary)
                    Text(Format.path(leftRoot)).lineLimit(1).truncationMode(.head).help(leftRoot.path)
                }
                GridRow {
                    Text("Right").foregroundStyle(.secondary)
                    Text(Format.path(rightRoot)).lineLimit(1).truncationMode(.head).help(rightRoot.path)
                }
            }
            .font(.system(size: 12))

            HStack(spacing: 12) {
                Picker("", selection: $direction) {
                    ForEach(SyncDirection.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Toggle(targetIsRemote ? "Delete extra files on server" : "Delete extra files in target", isOn: $deleteExtras)
                    .disabled(direction == .both)
                    .help(targetIsRemote ? "Permanently delete files that exist only in the server folder (sftp has no Trash)"
                                         : "Move files that exist only in the target folder to the Trash")
                Toggle("Hidden files", isOn: $includeHidden)
            }
            .controlSize(.small)
            .font(.system(size: 12))

            list
                .frame(minHeight: 260, maxHeight: .infinity)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color(nsColor: .separatorColor)))

            HStack {
                Text(summary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("Cancel") { scanTask?.cancel(); dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Sync") { run() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(actionable.isEmpty || store.busy != nil)
            }
        }
        .padding(16)
        .frame(width: 640, height: 480)
        .onAppear(perform: scan)
        .onChange(of: direction) { scan() }
        .onChange(of: deleteExtras) { scan() }
        .onChange(of: includeHidden) { scan() }
        .onDisappear { scanTask?.cancel() }
    }

    /// Extra files in a server folder are deleted for good, not moved to the Trash.
    private var targetIsRemote: Bool {
        switch direction {
        case .leftToRight: rightRoot.isRemote
        case .rightToLeft: leftRoot.isRemote
        case .both: false
        }
    }

    @ViewBuilder
    private var list: some View {
        if let scanError {
            VStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle").font(.title).foregroundStyle(.orange)
                Text(scanError).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Try Again") { scan() }.controlSize(.small)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let plan {
            if plan.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.circle").font(.title).foregroundStyle(.green)
                    Text("The folders are in sync.").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(plan, selection: $selection) {
                    TableColumn("") { item in
                        Toggle("", isOn: Binding(
                            get: { item.op != .conflict && !excluded.contains(item.id) },
                            set: { on in toggle(item, on) }
                        ))
                        .labelsHidden()
                        .disabled(item.op == .conflict)
                    }
                    .width(18)
                    TableColumn("Action") { item in
                        HStack(spacing: 4) {
                            Image(systemName: icon(item.op))
                                .foregroundStyle(color(item.op))
                                .frame(width: 14)
                            Text(item.label)
                        }
                    }
                    .width(min: 90, ideal: 100, max: 130)
                    TableColumn("Path") { item in
                        HStack(spacing: 4) {
                            Image(systemName: item.isDir ? "folder" : "doc")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            Text(item.rel).lineLimit(1).truncationMode(.middle).help(item.rel)
                            if item.overwritesNewer {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .help("The target's copy is newer and will be replaced")
                            }
                        }
                    }
                    TableColumn("Size") { item in
                        Text(item.op == .conflict ? "" : Format.bytes(item.size))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .width(min: 50, ideal: 70, max: 90)
                }
                .contextMenu(forSelectionType: SyncItem.ID.self) { ids in
                    Button("Include") { for id in ids { excluded.remove(id) } }
                    Button("Exclude") { excluded.formUnion(ids) }
                }
                .environment(\.defaultMinListRowHeight, 20)
                .font(.system(size: 12))
            }
        } else {
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Comparing…").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Checking/unchecking applies to every selected row when the clicked one is selected.
    private func toggle(_ item: SyncItem, _ on: Bool) {
        let ids = selection.contains(item.id) ? selection : [item.id]
        if on { excluded.subtract(ids) } else { excluded.formUnion(ids) }
    }

    private var actionable: [SyncItem] {
        (plan ?? []).filter { $0.op != .conflict && !excluded.contains($0.id) }
    }

    private var summary: String {
        guard let plan else { return "" }
        let a = actionable
        let copies = a.filter { $0.op == .copy }.count
        let updates = a.filter { $0.op == .update }.count
        let deletes = a.filter { $0.op == .delete }.count
        let conflicts = plan.filter { $0.op == .conflict }.count
        let bytes = a.filter { $0.op != .delete }.reduce(Int64(0)) { $0 + $1.size }
        var parts: [String] = []
        if copies > 0 { parts.append("\(copies) to copy") }
        if updates > 0 { parts.append("\(updates) to update") }
        if deletes > 0 { parts.append("\(deletes) to trash") }
        if conflicts > 0 { parts.append("\(Format.count(conflicts, "conflict")) skipped") }
        if bytes > 0 { parts.append(Format.bytes(bytes)) }
        return parts.joined(separator: " · ")
    }

    private func scan() {
        scanTask?.cancel()
        plan = nil
        scanError = nil
        excluded = []
        let l = leftRoot, r = rightRoot, dir = direction, del = deleteExtras && direction != .both, hidden = includeHidden
        scanTask = Task.detached(priority: .userInitiated) {
            do {
                let result = try SyncItem.plan(left: l, right: r, direction: dir, deleteExtras: del,
                                               includeHidden: hidden, isCancelled: { Task.isCancelled })
                if Task.isCancelled { return }
                await MainActor.run { plan = result }
            } catch {
                if Task.isCancelled { return }
                let message = error.localizedDescription
                await MainActor.run { scanError = message }
            }
        }
    }

    private func run() {
        store.runSync(actionable, left: leftRoot, right: rightRoot)
        dismiss()
    }

    private func icon(_ op: SyncItem.Op) -> String {
        switch op {
        case .copy: "plus.circle.fill"
        case .update: "arrow.triangle.2.circlepath.circle.fill"
        case .delete: "trash.circle.fill"
        case .conflict: "exclamationmark.circle.fill"
        }
    }

    private func color(_ op: SyncItem.Op) -> Color {
        switch op {
        case .copy: .green
        case .update: .blue
        case .delete: .red
        case .conflict: .orange
        }
    }
}
