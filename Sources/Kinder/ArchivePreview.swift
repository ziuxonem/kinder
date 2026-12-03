import AppKit
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

// Archives in the Preview panel (zip, rar, 7z, tar, tar.gz, …): their contents as a folder tree,
// read with macOS's own bsdtar (libarchive). Items can be dragged out (they're extracted to a
// cache folder as the drag starts), double-clicked to open, or all extracted next to the archive.

enum Archive {
    static let extensions: Set<String> = ["zip", "rar", "7z", "tar", "tgz", "tbz", "tbz2", "txz", "cpio", "xar", "jar", "cbz", "cbr"]
    static let compressedTar = [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.lz", ".tar.z"]

    static func isArchive(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return extensions.contains(url.pathExtension.lowercased()) || compressedTar.contains { name.hasSuffix($0) }
    }

    /// The name without the archive extension ("photos.tar.gz" → "photos").
    static func baseName(_ url: URL) -> String {
        let name = url.lastPathComponent
        if let ext = compressedTar.first(where: { name.lowercased().hasSuffix($0) }) { return String(name.dropLast(ext.count)) }
        return url.deletingPathExtension().lastPathComponent
    }

    struct Entry: Sendable {
        /// As stored in the archive (needed to extract it), and cleaned for display ("./a/" → "a").
        let raw: String
        let path: String
        let isDir: Bool
        let size: Int64
        let date: String
    }

    /// Folder tree for the outline view.
    final class Node: Identifiable {
        let id: String // path
        let name: String
        var raw: String?
        var isDir: Bool
        var size: Int64
        var date: String
        var children: [Node]?

        init(path: String, name: String, isDir: Bool) {
            id = path; self.name = name; self.isDir = isDir; size = 0; date = ""
            children = isDir ? [] : nil
        }
    }

    struct Listing {
        var roots: [Node] = []
        var files = 0
        var folders = 0
        var total: Int64 = 0
        var truncated = false
    }

    static let maxEntries = 20_000

    private static func run(_ args: [String], timeout: Double = 60) -> (out: Data, err: String, ok: Bool) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return (Data(), "couldn't start tar", false) }
        let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        timer.cancel()
        let message = String(decoding: errData, as: UTF8.self).split(separator: "\n").first.map(String.init) ?? ""
        return (data, message.replacingOccurrences(of: "tar: ", with: ""), p.terminationStatus == 0)
    }

    /// `tar -tvf` lines: "-rw-r--r--  0 user group  1234 Dec  3 18:47 path".
    private static let line = try! NSRegularExpression(pattern: #"^(\S)\S*\s+\d+\s+\S+\s+\S+\s+(\d+)\s+(\w{3}\s+\d+\s+[\d:]+)\s(.*)$"#)

    static func list(_ url: URL) -> Result<Listing, Error> {
        let r = run(["-tvf", url.path])
        if !r.ok && r.out.isEmpty {
            return .failure(NSError(domain: "Kinder", code: 1, userInfo: [NSLocalizedDescriptionKey: r.err.isEmpty ? "Not an archive Kinder can read" : r.err]))
        }
        var entries: [Entry] = []
        for l in String(decoding: r.out, as: UTF8.self).split(separator: "\n") {
            let s = String(l)
            guard let m = line.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
                  let t = Range(m.range(at: 1), in: s), let sz = Range(m.range(at: 2), in: s),
                  let d = Range(m.range(at: 3), in: s), let n = Range(m.range(at: 4), in: s) else { continue }
            var raw = String(s[n])
            let type = s[t]
            if type == "l", let arrow = raw.range(of: " -> ") { raw = String(raw[..<arrow.lowerBound]) }
            if type == "h", let link = raw.range(of: " link to ") { raw = String(raw[..<link.lowerBound]) }
            var path = raw
            while path.hasPrefix("./") { path.removeFirst(2) }
            while path.hasSuffix("/") { path.removeLast() }
            if path.isEmpty || path == "." { continue }
            entries.append(Entry(raw: raw, path: path, isDir: type == "d", size: Int64(s[sz]) ?? 0, date: String(s[d])))
            if entries.count >= maxEntries { break }
        }
        var out = tree(entries)
        out.truncated = entries.count >= maxEntries
        return .success(out)
    }

    /// Builds folders from the paths (zip files often have no entries for their folders).
    static func tree(_ entries: [Entry]) -> Listing {
        var out = Listing()
        var nodes: [String: Node] = [:]
        var roots: [Node] = []
        func folder(_ path: String) -> Node {
            if let n = nodes[path] { return n }
            let name = (path as NSString).lastPathComponent
            let n = Node(path: path, name: name, isDir: true)
            nodes[path] = n
            out.folders += 1
            let parent = (path as NSString).deletingLastPathComponent
            if parent.isEmpty { roots.append(n) } else { folder(parent).children?.append(n) }
            return n
        }
        for e in entries {
            if e.isDir {
                let n = folder(e.path)
                n.raw = e.raw; n.date = e.date
                continue
            }
            guard nodes[e.path] == nil else { continue }
            let n = Node(path: e.path, name: (e.path as NSString).lastPathComponent, isDir: false)
            n.raw = e.raw; n.size = e.size; n.date = e.date
            nodes[e.path] = n
            out.files += 1
            out.total += e.size
            let parent = (e.path as NSString).deletingLastPathComponent
            if parent.isEmpty { roots.append(n) } else { folder(parent).children?.append(n) }
        }
        func finish(_ list: inout [Node]) -> Int64 {
            list.sort { $0.isDir != $1.isDir ? $0.isDir : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            var sum: Int64 = 0
            for n in list {
                if n.isDir { var c = n.children ?? []; n.size = finish(&c); n.children = c }
                sum += n.size
            }
            return sum
        }
        _ = finish(&roots)
        out.roots = roots
        return out
    }

    /// Where items of this archive are extracted for dragging and opening (per archive version).
    static func cacheFolder(for archive: URL) -> URL {
        let v = try? archive.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let key = "\(archive.path)|\(v?.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(v?.fileSize ?? 0)"
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kinder/Archives/\(hash)", isDirectory: true)
    }

    /// Extracts one item (a folder with everything in it) and returns where it is.
    static func extract(_ node: Node, from archive: URL) throws -> URL {
        let dir = cacheFolder(for: archive)
        let dest = dir.appendingPathComponent(node.id)
        if FileManager.default.fileExists(atPath: dest.path), !node.isDir { return dest }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A folder without its own entry (zip): its path matches everything below it.
        let pattern = node.raw.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 } ?? node.id
        let r = run(["-xf", archive.path, "-C", dir.path, "--", pattern], timeout: 600)
        // Stored as "./name": extracted there too.
        guard FileManager.default.fileExists(atPath: dest.path) else {
            throw NSError(domain: "Kinder", code: 2, userInfo: [NSLocalizedDescriptionKey: r.err.isEmpty ? "Couldn't extract “\(node.name)”" : r.err])
        }
        return dest
    }

    /// Everything, into a new folder next to the archive ("photos.zip" → "photos/").
    static func extractAll(_ archive: URL) throws -> URL {
        let folder = FileOps.uniqueURL(for: baseName(archive), in: archive.deletingLastPathComponent())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let r = run(["-xf", archive.path, "-C", folder.path], timeout: 3600)
        if !r.ok {
            let count = (try? FileManager.default.contentsOfDirectory(atPath: folder.path).count) ?? 0
            if count == 0 { try? FileManager.default.removeItem(at: folder) }
            throw NSError(domain: "Kinder", code: 3, userInfo: [NSLocalizedDescriptionKey: r.err.isEmpty ? "Extraction failed" : r.err])
        }
        return folder
    }
}

struct ArchivePreview: View {
    let store: Store
    let url: URL
    @State private var listing: Archive.Listing?
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        VStack(spacing: 0) {
            if let error {
                Text(error).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let listing {
                List(listing.roots, children: \.children) { node in
                    ArchiveRow(node: node)
                        .contentShape(Rectangle())
                        .onDrag { provider(node) }
                        .onTapGesture(count: 2) { open(node) }
                        .contextMenu {
                            Button("Open") { open(node) }
                            Button("Extract to “\(url.deletingLastPathComponent().lastPathComponent)”") { extractHere(node) }
                        }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                Divider()
                HStack(spacing: 8) {
                    Text(summary(listing)).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    if busy { ProgressView().controlSize(.mini) }
                    Button("Extract All") { extractAll() }.controlSize(.small).disabled(busy)
                        .help("Extract everything into a new folder next to the archive")
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url) {
            listing = nil; error = nil
            let u = url
            switch await Task.detached(priority: .userInitiated, operation: { Archive.list(u) }).value {
            case .success(let l): listing = l
            case .failure(let e): error = e.localizedDescription
            }
        }
    }

    private func summary(_ l: Archive.Listing) -> String {
        var s = "\(Format.count(l.files, "file")), \(Format.count(l.folders, "folder")) · \(Format.bytes(l.total)) unpacked"
        if l.truncated { s += " · first \(Archive.maxEntries.formatted()) items" }
        return s + " · drag items out"
    }

    /// Dragging extracts the item first (a cached copy), so it can be dropped anywhere.
    private func provider(_ node: Archive.Node) -> NSItemProvider {
        do {
            let file = try Archive.extract(node, from: url)
            let p = NSItemProvider(object: file as NSURL)
            p.suggestedName = node.name
            return p
        } catch {
            NSSound.beep()
            store.flash(error.localizedDescription)
            return NSItemProvider()
        }
    }

    private func open(_ node: Archive.Node) {
        let u = url
        Task {
            let r = await Task.detached { Result { try Archive.extract(node, from: u) } }.value
            switch r {
            case .success(let f): NSWorkspace.shared.open(f)
            case .failure(let e): NSSound.beep(); store.flash(e.localizedDescription)
            }
        }
    }

    private func extractHere(_ node: Archive.Node) {
        let u = url
        Task {
            let r = await Task.detached { Result { () -> URL in
                let cached = try Archive.extract(node, from: u)
                let dest = FileOps.uniqueURL(for: node.name, in: u.deletingLastPathComponent())
                try FileManager.default.copyItem(at: cached, to: dest)
                return dest
            } }.value
            switch r {
            case .success(let d):
                store.pushUndo("Extracted “\(d.lastPathComponent)”") { try FileOps.trash(d) }
                store.reloadAll()
            case .failure(let e): NSSound.beep(); store.flash(e.localizedDescription)
            }
        }
    }

    private func extractAll() {
        busy = true
        let u = url
        Task {
            let r = await Task.detached { Result { try Archive.extractAll(u) } }.value
            busy = false
            switch r {
            case .success(let folder):
                store.pushUndo("Extracted “\(u.lastPathComponent)” to “\(folder.lastPathComponent)”") { try FileOps.trash(folder) }
                store.reloadAll()
            case .failure(let e): NSSound.beep(); store.flash("Couldn't extract: \(e.localizedDescription)")
            }
        }
    }
}

private struct ArchiveRow: View {
    let node: Archive.Node

    var body: some View {
        HStack(spacing: 6) {
            Image(nsImage: node.isDir ? NSWorkspace.shared.icon(for: .folder)
                                      : NSWorkspace.shared.icon(for: UTType(filenameExtension: (node.name as NSString).pathExtension) ?? .data))
                .resizable().frame(width: 16, height: 16)
            Text(node.name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 6)
            Text(Format.bytes(node.size)).foregroundStyle(.secondary).monospacedDigit()
        }
        .font(.system(size: 12))
        .help(node.date.isEmpty ? node.id : "\(node.id)\n\(node.date)")
    }
}
