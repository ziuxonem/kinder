import Foundation
import ImageIO
import SwiftUI

/// Batch Rename: the rules, turned into a preview (`plan`) and applied (`apply`).
/// Order of steps: find & replace → name template (with numbering and dates) → letter case → extension.
struct RenameRules: Codable, Equatable {
    enum LetterCase: String, Codable, CaseIterable { case keep = "Keep", lower = "lowercase", upper = "UPPERCASE", title = "Title Case" }
    enum Order: String, Codable, CaseIterable { case shown = "As Shown", name = "Name", modified = "Date Modified", taken = "Date Taken" }

    var find = ""
    var replace = ""
    var regex = false
    var matchCase = false
    /// Find & replace also looks at the extension.
    var includeExtension = false
    /// The new name without its extension; tokens: {name} {n} {n:3} {date} {date:FORMAT}
    /// {taken} {taken:FORMAT} {parent} {ext} {orig}.
    var template = "{name}"
    var start = 1
    var step = 1
    /// Number width; 0 = as wide as the largest number.
    var digits = 0
    var order = Order.shown
    var letterCase = LetterCase.keep
    /// Blank keeps each file's extension.
    var newExtension = ""
    var lowercaseExtension = false

    static let saved = "batchRenameRules"
    static func load() -> RenameRules {
        guard let d = UserDefaults.standard.data(forKey: saved), let r = try? JSONDecoder().decode(RenameRules.self, from: d) else { return RenameRules() }
        return r
    }
    func save() { if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: Self.saved) } }

    /// Ready-made rules for common jobs.
    static let presets: [(title: String, rules: RenameRules)] = [
        ("Number: name 001", RenameRules(template: "{name} {n}", digits: 3)),
        ("Photos by date taken: 2024-06-01 12.30.05", RenameRules(template: "{taken:yyyy-MM-dd HH.mm.ss}", order: .taken)),
        ("Date taken and number: 2024-06-01 001", RenameRules(template: "{taken:yyyy-MM-dd} {n}", digits: 3, order: .taken)),
        ("Folder name and number: Holidays 01", RenameRules(template: "{parent} {n}", digits: 2)),
        ("Spaces and underscores to dashes", RenameRules(find: "[\\s_]+", replace: "-", regex: true)),
        ("Remove text in brackets", RenameRules(find: "\\s*[\\(\\[][^\\)\\]]*[\\)\\]]", replace: "", regex: true)),
        ("Lowercase everything", RenameRules(letterCase: .lower, lowercaseExtension: true)),
        ("Start over", RenameRules()),
    ]
}

struct RenameItem: Sendable {
    let url: URL
    let isDir: Bool
    let modified: Date
    /// When the photo was taken (EXIF), read only if the rules need it.
    var taken: Date?
}

struct RenamePlan {
    struct Row: Identifiable {
        let url: URL
        let newName: String
        var problem: String?
        var id: URL { url }
        var changed: Bool { newName != url.lastPathComponent }
    }
    var rows: [Row] = []
    var regexError: String?
    var changedCount: Int { rows.filter { $0.changed && $0.problem == nil }.count }
    var problemCount: Int { rows.filter { $0.problem != nil }.count }
}

enum BatchRename {
    static func needsTakenDate(_ r: RenameRules) -> Bool { r.order == .taken || r.template.contains("{taken") }

    /// EXIF DateTimeOriginal (photos), else nil.
    static func takenDate(_ url: URL) -> Date? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let s = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f.date(from: s)
    }

    static func ordered(_ items: [RenameItem], _ order: RenameRules.Order) -> [RenameItem] {
        switch order {
        case .shown: items
        case .name: items.sorted { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
        case .modified: items.sorted { $0.modified < $1.modified }
        case .taken: items.sorted { ($0.taken ?? $0.modified) < ($1.taken ?? $1.modified) }
        }
    }

    private static let token = try! NSRegularExpression(pattern: #"\{(\w+)(?::([^}]*))?\}"#)

    static func plan(_ items: [RenameItem], _ r: RenameRules) -> RenamePlan {
        var plan = RenamePlan()
        var findRegex: NSRegularExpression?
        if !r.find.isEmpty, r.regex {
            do { findRegex = try NSRegularExpression(pattern: r.find, options: r.matchCase ? [] : [.caseInsensitive]) } catch {
                plan.regexError = "The pattern isn't a valid regular expression"
            }
        }
        let list = ordered(items, r.order)
        let maxNumber = r.start + max(0, list.count - 1) * r.step
        let autoWidth = r.digits > 0 ? r.digits : String(max(abs(maxNumber), abs(r.start))).count

        for (i, item) in list.enumerated() {
            let original = item.url.lastPathComponent
            let ns = original as NSString
            let ext0 = item.isDir ? "" : ns.pathExtension
            let base0 = item.isDir || ext0.isEmpty ? original : ns.deletingPathExtension

            // 1. Find & replace.
            var base = base0, ext = ext0
            if !r.find.isEmpty, plan.regexError == nil {
                func replaced(_ s: String) -> String {
                    if let re = findRegex {
                        return re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: r.replace)
                    }
                    return s.replacingOccurrences(of: r.find, with: r.replace, options: r.matchCase ? [] : [.caseInsensitive])
                }
                if r.includeExtension && !ext.isEmpty {
                    let whole = replaced(base + "." + ext) as NSString
                    ext = whole.pathExtension
                    base = ext.isEmpty ? whole as String : whole.deletingPathExtension
                } else {
                    base = replaced(base)
                }
            }

            // 2. Template.
            let n = r.start + i * r.step
            let template = r.template.isEmpty ? "{name}" : r.template
            var out = ""
            var last = template.startIndex
            for m in token.matches(in: template, range: NSRange(template.startIndex..., in: template)) {
                guard let whole = Range(m.range, in: template), let nameR = Range(m.range(at: 1), in: template) else { continue }
                out += template[last..<whole.lowerBound]
                let arg = Range(m.range(at: 2), in: template).map { String(template[$0]) }
                switch template[nameR].lowercased() {
                case "name": out += base
                case "orig": out += base0
                case "ext": out += ext
                case "parent": out += item.url.deletingLastPathComponent().lastPathComponent
                case "n":
                    let width = arg.flatMap(Int.init) ?? autoWidth
                    let s = String(abs(n))
                    out += (n < 0 ? "-" : "") + String(repeating: "0", count: max(0, width - s.count)) + s
                case "date": out += format(item.modified, arg ?? "yyyy-MM-dd")
                case "taken": out += format(item.taken ?? item.modified, arg ?? "yyyy-MM-dd")
                default: out += template[whole] // unknown: left as typed
                }
                last = whole.upperBound
            }
            out += template[last...]

            // 3. Letter case.
            switch r.letterCase {
            case .keep: break
            case .lower: out = out.lowercased()
            case .upper: out = out.uppercased()
            case .title: out = out.capitalized
            }

            // 4. Extension.
            if !item.isDir {
                let newExt = r.newExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
                if !newExt.isEmpty { ext = newExt }
                if r.lowercaseExtension { ext = ext.lowercased() }
            }
            var name = out.trimmingCharacters(in: .whitespacesAndNewlines)
            if !ext.isEmpty { name += "." + ext }
            plan.rows.append(.init(url: item.url, newName: name))
        }

        // Problems: invalid names, two items ending up with one name, or a name already taken.
        let sources = Set(items.map { $0.url.path.lowercased() })
        var seen: [String: Int] = [:]
        for row in plan.rows {
            seen[row.url.deletingLastPathComponent().appendingPathComponent(row.newName).path.lowercased(), default: 0] += 1
        }
        for i in plan.rows.indices {
            let row = plan.rows[i]
            let name = row.newName
            let dest = row.url.deletingLastPathComponent().appendingPathComponent(name)
            if name.isEmpty || name == "." || name == ".." || name.hasPrefix(".") && !row.url.lastPathComponent.hasPrefix(".") {
                plan.rows[i].problem = name.isEmpty ? "Empty name" : "Would hide the file (starts with “.”)"
            } else if name.contains("/") || name.contains(":") {
                plan.rows[i].problem = "Names can't contain “/” or “:”"
            } else if name.utf8.count > 255 {
                plan.rows[i].problem = "Name too long"
            } else if seen[dest.path.lowercased()] ?? 0 > 1 {
                plan.rows[i].problem = "Same name as another item"
            } else if row.changed, dest.path.lowercased() != row.url.path.lowercased(),
                      FileManager.default.fileExists(atPath: dest.path), !sources.contains(dest.path.lowercased()) {
                plan.rows[i].problem = "A file with this name exists"
            }
        }
        return plan
    }

    private static func format(_ d: Date, _ pattern: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = pattern
        return f.string(from: d).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
    }

    /// Renames in two steps (each item to a temporary name, then to its new name), so names can
    /// be swapped or shifted within the batch. Rolls back on failure. Returns the moves made.
    static func apply(_ rows: [RenamePlan.Row]) throws -> [(from: URL, to: URL)] {
        let fm = FileManager.default
        let todo = rows.filter { $0.changed && $0.problem == nil }
        var temps: [(row: RenamePlan.Row, temp: URL)] = []
        var done: [(from: URL, to: URL)] = []
        do {
            for row in todo {
                let temp = row.url.deletingLastPathComponent().appendingPathComponent(".kinder-rename-\(UUID().uuidString)")
                try fm.moveItem(at: row.url, to: temp)
                temps.append((row, temp))
            }
            for (row, temp) in temps {
                let dest = row.url.deletingLastPathComponent().appendingPathComponent(row.newName)
                try fm.moveItem(at: temp, to: dest)
                done.append((row.url, dest))
            }
        } catch {
            // Put everything back where it was.
            for (from, to) in done.reversed() { try? fm.moveItem(at: to, to: from) }
            for (row, temp) in temps where fm.fileExists(atPath: temp.path) { try? fm.moveItem(at: temp, to: row.url) }
            throw error
        }
        return done
    }

    /// Reverses `apply` (also in two steps).
    static func undo(_ moves: [(from: URL, to: URL)]) throws {
        let fm = FileManager.default
        var temps: [(URL, URL)] = []
        for (from, to) in moves {
            let temp = to.deletingLastPathComponent().appendingPathComponent(".kinder-rename-\(UUID().uuidString)")
            try fm.moveItem(at: to, to: temp)
            temps.append((temp, from))
        }
        for (temp, from) in temps { try fm.moveItem(at: temp, to: from) }
    }
}

// MARK: - Sheet

struct BatchRenameSheet: View {
    let store: Store
    let side: Side
    let urls: [URL]
    @State private var rules = RenameRules.load()
    @State private var items: [RenameItem] = []
    @State private var plan = RenamePlan()
    @Environment(\.dismiss) private var dismiss

    private static let tokens: [(String, String)] = [
        ("{name}", "Name (after find & replace)"), ("{orig}", "Original name"), ("{n}", "Number"),
        ("{n:3}", "Number, 3 digits"), ("{date}", "Date modified"), ("{date:yyyy-MM-dd HH.mm}", "Date and time modified"),
        ("{taken}", "Date taken (photos)"), ("{taken:yyyy-MM-dd HH.mm.ss}", "Date and time taken"),
        ("{parent}", "Folder name"), ("{ext}", "Extension"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Rename \(Format.count(urls.count, "Item"))").font(.headline)
                Spacer()
                Menu("Presets") {
                    ForEach(RenameRules.presets, id: \.title) { p in Button(p.title) { rules = p.rules } }
                }
                .fixedSize()
            }
            rulesForm
            preview
            footer
        }
        .padding(16)
        .frame(width: 760, height: 640)
        .onAppear(perform: load)
        .onChange(of: rules) { recompute() }
    }

    private var rulesForm: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 8) {
            GridRow {
                Text("Find").gridColumnAlignment(.trailing)
                HStack {
                    TextField(rules.regex ? "Regular expression, e.g. IMG_(\\d+)" : "Text to find", text: $rules.find)
                    Text("Replace with")
                    TextField(rules.regex ? "e.g. Photo $1" : "Replacement", text: $rules.replace)
                }
            }
            GridRow {
                Color.clear.frame(width: 1, height: 1)
                HStack(spacing: 14) {
                    Toggle("Regular expression", isOn: $rules.regex)
                    Toggle("Match case", isOn: $rules.matchCase)
                    Toggle("Include extension", isOn: $rules.includeExtension)
                    if let e = plan.regexError { Text(e).foregroundStyle(.red).font(.callout) }
                }
                .toggleStyle(.checkbox)
            }
            GridRow {
                Text("New name")
                HStack {
                    TextField("{name}", text: $rules.template).font(.system(.body, design: .monospaced))
                    Menu("Insert") {
                        ForEach(Self.tokens, id: \.0) { t in Button("\(t.1)   \(t.0)") { rules.template += t.0 } }
                    }
                    .fixedSize()
                }
            }
            GridRow {
                Text("Numbers")
                HStack(spacing: 8) {
                    Text("start"); TextField("1", value: $rules.start, format: .number).frame(width: 60)
                    Text("step"); TextField("1", value: $rules.step, format: .number).frame(width: 50)
                    Picker("digits", selection: $rules.digits) {
                        Text("Auto").tag(0)
                        ForEach(1...6, id: \.self) { Text("\($0)").tag($0) }
                    }
                    .fixedSize()
                    Picker("in order of", selection: $rules.order) {
                        ForEach(RenameRules.Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .fixedSize()
                }
            }
            GridRow {
                Text("Case")
                HStack(spacing: 8) {
                    Picker("", selection: $rules.letterCase) {
                        ForEach(RenameRules.LetterCase.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                    Text("Extension")
                    TextField("keep", text: $rules.newExtension).frame(width: 70)
                    Toggle("lowercase extension", isOn: $rules.lowercaseExtension).toggleStyle(.checkbox)
                }
            }
        }
    }

    private var preview: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Now").frame(maxWidth: .infinity, alignment: .leading)
                Text("New name").frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 8).padding(.vertical, 4)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(plan.rows) { row in
                        HStack(alignment: .firstTextBaseline) {
                            Text(row.url.lastPathComponent)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.newName)
                                    .foregroundStyle(row.problem != nil ? Color.red : row.changed ? Color.primary : Color.secondary)
                                if let p = row.problem { Text(p).font(.system(size: 11)).foregroundStyle(.red) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .lineLimit(1).truncationMode(.middle)
                        .font(.system(size: 12))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        Divider().opacity(0.5)
                    }
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.12)))
    }

    private var footer: some View {
        HStack {
            let unchanged = plan.rows.count - plan.changedCount - plan.problemCount
            Text([plan.changedCount > 0 ? "\(plan.changedCount) will be renamed" : nil,
                  unchanged > 0 ? "\(unchanged) unchanged" : nil,
                  plan.problemCount > 0 ? "\(Format.count(plan.problemCount, "problem")) to fix first" : nil]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.callout)
                .foregroundStyle(plan.problemCount > 0 ? .red : .secondary)
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Rename") {
                rules.save()
                store.applyBatchRename(plan.rows, side: side)
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(plan.changedCount == 0 || plan.problemCount > 0 || plan.regexError != nil)
        }
    }

    private func load() {
        items = urls.compactMap { u in
            FileItem(url: u).map { RenameItem(url: u, isDir: $0.isDir, modified: $0.modified) }
        }
        recompute()
    }

    private func recompute() {
        if BatchRename.needsTakenDate(rules), items.contains(where: { $0.taken == nil && !$0.isDir }) {
            for i in items.indices where items[i].taken == nil && !items[i].isDir {
                items[i].taken = BatchRename.takenDate(items[i].url) ?? items[i].modified
            }
        }
        plan = BatchRename.plan(items, rules)
    }
}
