import AppKit
import SwiftUI

// Terminal button menu: open a terminal, or run a saved shell command on the pane's folder or the
// selected files. Commands are templates with placeholders; they're kept in UserDefaults.

struct SavedCommand: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var template: String
    /// true: run in the terminal app (output and input visible). false: run quietly in the
    /// background; the panes refresh afterwards and errors are shown.
    var inTerminal = false

    static let placeholders: [(String, String)] = [
        ("{files}", "All selected items (full paths, quoted)"),
        ("{names}", "All selected items, relative to the pane's folder"),
        ("{file}", "Each selected item: runs once per item, in its folder"),
        ("{name}", "Its name (photo.jpg)"),
        ("{stem}", "Its name without extension (photo)"),
        ("{ext}", "Its extension (jpg)"),
        ("{dir}", "The pane's folder"),
    ]

    /// Runs once per selected item when it uses one of the per-item placeholders.
    var perItem: Bool { ["{file}", "{name}", "{stem}", "{ext}"].contains { template.contains($0) } }
    var needsSelection: Bool { perItem || template.contains("{files}") || template.contains("{names}") }

    static let examples: [SavedCommand] = [
        SavedCommand(name: "Sizes", template: "du -sh {files}", inTerminal: true),
        SavedCommand(name: "Zip", template: "zip -qr Archive.zip {names}"),
        SavedCommand(name: "Convert to JPEG", template: "sips -s format jpeg {file} --out {stem}.jpg"),
        SavedCommand(name: "Git Status", template: "git status", inTerminal: true),
    ]

    /// The shell script for these items, run from `dir`.
    func script(dir: URL, items: [URL]) -> String {
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let base = template.replacingOccurrences(of: "{dir}", with: q(dir.path))
            .replacingOccurrences(of: "{files}", with: items.map { q($0.path) }.joined(separator: " "))
            .replacingOccurrences(of: "{names}", with: items.map { u in
                for d in [dir.path, dir.resolvingSymlinksInPath().path] {
                    let root = d.hasSuffix("/") ? d : d + "/"
                    for path in [u.path, u.resolvingSymlinksInPath().path] where path.hasPrefix(root) {
                        return q(String(path.dropFirst(root.count)))
                    }
                }
                return q(u.path)
            }.joined(separator: " "))
        guard perItem else { return "cd \(q(dir.path)) || exit 1\n\(base)\n" }
        var lines = ["rc=0"]
        for u in items {
            let ext = u.pathExtension
            let stem = ext.isEmpty ? u.lastPathComponent : String(u.lastPathComponent.dropLast(ext.count + 1))
            let line = base.replacingOccurrences(of: "{file}", with: q(u.path))
                .replacingOccurrences(of: "{name}", with: q(u.lastPathComponent))
                .replacingOccurrences(of: "{stem}", with: q(stem))
                .replacingOccurrences(of: "{ext}", with: q(ext))
            lines.append("(cd \(q(u.deletingLastPathComponent().path)) && \(line)) || status=$?")
        }
        lines.append("exit $rc")
        return lines.joined(separator: "\n") + "\n"
    }
}

@MainActor @Observable
final class CommandLibrary {
    static let key = "savedCommands"
    var commands: [SavedCommand] {
        didSet { if let d = try? JSONEncoder().encode(commands) { UserDefaults.standard.set(d, forKey: Self.key) } }
    }
    /// The Edit Commands sheet.
    var showEditor = false
    var running = 0

    init() {
        if let d = UserDefaults.standard.data(forKey: Self.key),
           let c = try? JSONDecoder().decode([SavedCommand].self, from: d) { commands = c }
        else { commands = SavedCommand.examples }
    }
}

extension Store {
    /// Items a command runs on: the selection, or nothing (the folder only).
    func commandItems(_ side: Side) -> [URL] {
        let p = pane(side)
        return p.isRemote || p.isWeb ? [] : p.selectedItems.map(\.url)
    }

    func runCommand(_ cmd: SavedCommand, side: Side) {
        let p = pane(side)
        guard p.url.isFileURL, !p.isWeb else {
            NSSound.beep(); flash("Commands run on folders on this Mac, not on servers or web pages"); return
        }
        let items = commandItems(side)
        if cmd.needsSelection && items.isEmpty {
            NSSound.beep(); flash("Select the items to run “\(cmd.name)” on"); return
        }
        let script = cmd.script(dir: p.url, items: items)
        if cmd.inTerminal { runInTerminal(script, title: cmd.name) } else { runInBackground(script, name: cmd.name) }
    }

    /// A .command file that runs the script and keeps the window open, opened in Terminal (or iTerm).
    private func runInTerminal(_ script: String, title: String) {
        let body = """
            #!/bin/zsh -l
            rm -f "$0"
            printf '\\e]0;%s\\a' \(("'" + title.replacingOccurrences(of: "'", with: "") + "'"))
            \(script.replacingOccurrences(of: "exit $rc", with: ""))
            echo; echo "[\(title.replacingOccurrences(of: "\"", with: "")) finished]"
            exec "$SHELL" -l

            """
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("kinder-\(UUID().uuidString.prefix(8)).command")
        do {
            try body.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            // Terminal and iTerm run .command files; other terminals just open them as text.
            let id = Bundle(url: terminalApp)?.bundleIdentifier
            let app = id == "com.googlecode.iterm2" ? terminalApp
                : NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") ?? terminalApp
            NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } catch {
            NSSound.beep(); flash("Couldn't run the command: \(error.localizedDescription)")
        }
    }

    private func runInBackground(_ script: String, name: String) {
        commands.running += 1
        flash("Running “\(name)”…")
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-l", "-c", script] // login shell: Homebrew tools are on PATH
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            p.standardInput = FileHandle.nullDevice
            var status: Int32 = -1
            var output = ""
            do {
                try p.run()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                status = p.terminationStatus
                output = String(decoding: data, as: UTF8.self)
            } catch {
                output = error.localizedDescription
            }
            DispatchQueue.main.async { [self] in
                commands.running -= 1
                reloadAll()
                let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
                if status == 0 {
                    let first = text.split(separator: "\n").last.map(String.init) ?? ""
                    flash(first.isEmpty || first.count > 80 ? "“\(name)” finished" : "“\(name)”: \(first)")
                } else {
                    NSSound.beep()
                    let alert = NSAlert()
                    alert.messageText = "“\(name)” failed (exit code \(status))"
                    alert.informativeText = String(text.suffix(2000)).isEmpty ? "No output." : String(text.suffix(2000))
                    alert.alertStyle = .warning
                    alert.runModal()
                }
            }
        }
    }
}

/// The terminal button in a pane's header: a menu with Open in Terminal and the saved commands.
struct TerminalMenu: View {
    let store: Store
    let pane: Pane
    @State private var hovering = false

    var body: some View {
        let count = pane.selection.count
        Menu {
            Button("Open in Terminal (⌥⌘T)") { store.active = pane.side; store.openTerminal(pane.side, folder: pane.url) }
            if !pane.isRemote {
                Section(count == 0 ? "Run in This Folder" : "Run on \(Format.count(count, "Selected Item"))") {
                    ForEach(store.commands.commands) { cmd in
                        Button {
                            store.active = pane.side; store.runCommand(cmd, side: pane.side)
                        } label: {
                            Text(cmd.name + (cmd.inTerminal ? "  ›_" : ""))
                        }
                        .disabled(cmd.needsSelection && count == 0)
                        .help(cmd.template)
                    }
                }
                Divider()
                Button("Edit Commands…") { store.commands.showEditor = true }
            }
        } label: {
            Image(systemName: store.commands.running > 0 ? "terminal.fill" : "terminal").font(.system(size: 12, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .focusable(false)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 24, height: 22)
        .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? Color.primary.opacity(0.1) : .clear))
        .onHover { hovering = $0 }
        .help("Open in Terminal or run a saved command on the selection")
    }
}

struct CommandsSheet: View {
    let store: Store
    @State private var list: [SavedCommand] = []
    @State private var selected: UUID?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Commands").font(.headline)
            Text("Run from the terminal button above each pane, on the selected items or the pane's folder.")
                .font(.callout).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 0) {
                    List(selection: $selected) {
                        ForEach(list) { c in
                            Text(c.name.isEmpty ? "Untitled" : c.name).tag(c.id)
                        }
                        .onMove { list.move(fromOffsets: $0, toOffset: $1) }
                    }
                    .listStyle(.plain)
                    HStack(spacing: 2) {
                        Button { add() } label: { Image(systemName: "plus") }
                        Button { remove() } label: { Image(systemName: "minus") }.disabled(selected == nil)
                        Spacer()
                    }
                    .buttonStyle(.borderless)
                    .padding(4)
                }
                .frame(width: 170)
                .border(Color.primary.opacity(0.15))
                if let i = list.firstIndex(where: { $0.id == selected }) {
                    editor($list[i])
                } else {
                    Text("Select a command, or add one with +.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            HStack {
                Button("Restore Examples") {
                    let names = Set(list.map(\.template))
                    list += SavedCommand.examples.filter { !names.contains($0.template) }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    store.commands.commands = list.filter { !$0.template.trimmingCharacters(in: .whitespaces).isEmpty }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 720, height: 440)
        .onAppear {
            list = store.commands.commands
            selected = list.first?.id
        }
    }

    private func editor(_ c: Binding<SavedCommand>) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 10) {
            GridRow {
                Text("Name").gridColumnAlignment(.trailing)
                TextField("Name", text: c.name)
            }
            GridRow {
                Text("Command")
                TextField("e.g. sips -s format jpeg {file} --out {stem}.jpg", text: c.template, axis: .vertical)
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(2...5)
            }
            GridRow {
                Text("Run")
                Picker("", selection: c.inTerminal) {
                    Text("Quietly, then refresh").tag(false)
                    Text("In Terminal").tag(true)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            GridRow(alignment: .top) {
                Text("Insert")
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(SavedCommand.placeholders, id: \.0) { p in
                        HStack(spacing: 6) {
                            Button(p.0) { c.wrappedValue.template += (c.wrappedValue.template.hasSuffix(" ") || c.wrappedValue.template.isEmpty ? "" : " ") + p.0 }
                                .font(.system(size: 11, design: .monospaced))
                                .buttonStyle(.link)
                            Text(p.1).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Text("Without placeholders the command runs once in the pane's folder.")
                        .font(.caption).foregroundStyle(.secondary).padding(.top, 2).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func add() {
        let c = SavedCommand(name: "New Command", template: "")
        list.append(c)
        selected = c.id
    }

    private func remove() {
        guard let i = list.firstIndex(where: { $0.id == selected }) else { return }
        list.remove(at: i)
        selected = list.indices.contains(i) ? list[i].id : list.last?.id
    }
}
