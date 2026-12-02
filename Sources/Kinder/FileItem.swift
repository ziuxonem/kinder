import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum Side: String, Hashable, CaseIterable {
    case left, right
    var other: Side { self == .left ? .right : .left }
    var arrow: String { self == .left ? "→" : "←" }
}

struct FileItem: Identifiable, Hashable {
    let url: URL
    let name: String
    let isDir: Bool        // a folder you can browse into (not a package)
    let isPackage: Bool
    let isHidden: Bool
    let isSymlink: Bool
    let size: Int64        // -1 for folders
    let modified: Date
    let kind: String
    /// In the Files in Subfolders view: the folder it's in, relative to the pane's folder ("" = top).
    var subfolder = ""

    var id: URL { url }
    /// Sort keys for the table (folders always come first; see Pane.visible).
    var sortSize: Int64 { size }

    static let keys: [URLResourceKey] = [
        .isDirectoryKey, .isPackageKey, .isHiddenKey, .isSymbolicLinkKey,
        .fileSizeKey, .totalFileAllocatedSizeKey, .contentModificationDateKey, .localizedTypeDescriptionKey,
    ]

    init?(url: URL) {
        guard let v = try? url.resourceValues(forKeys: Set(Self.keys)) else { return nil }
        self.url = url
        name = url.lastPathComponent
        isSymlink = v.isSymbolicLink ?? false
        // A symlink to a folder (e.g. ~/Dropbox → ~/Library/CloudStorage/Dropbox) opens like the folder.
        var target = v
        if isSymlink, let t = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) { target = t }
        isPackage = target.isPackage ?? false
        isDir = (target.isDirectory ?? false) && !isPackage
        isHidden = (v.isHidden ?? false) || name.hasPrefix(".")
        if isDir {
            size = -1
        } else {
            size = Int64(v.fileSize ?? v.totalFileAllocatedSize ?? 0)
        }
        modified = v.contentModificationDate ?? .distantPast
        kind = v.localizedTypeDescription ?? (isDir ? "Folder" : "Document")
    }

    init(remote url: URL, name: String, isDir: Bool, isSymlink: Bool, size: Int64, modified: Date) {
        self.url = url
        self.name = name
        self.isDir = isDir
        isPackage = false
        isHidden = name.hasPrefix(".")
        self.isSymlink = isSymlink
        self.size = size
        self.modified = modified
        let ext = (name as NSString).pathExtension
        kind = isDir ? "Folder" : isSymlink ? "Alias" : (UTType(filenameExtension: ext)?.localizedDescription ?? "Document")
    }

    /// Reads a directory (local or sftp) off the main thread.
    static func list(_ dir: URL) throws -> [FileItem] {
        if dir.isRemote { return try SFTP.list(dir) }
        if TrashFolders.isHome(dir) { return try TrashFolders.list() } // with other drives' trash
        return try listFolder(dir)
    }

    static func listFolder(_ dir: URL) throws -> [FileItem] {
        // contentsOfDirectory doesn't follow a symlink at the end of the path ("couldn't be
        // opened" for ~/Dropbox → ~/Library/CloudStorage/Dropbox): list the target, and keep the
        // items under the path the user went to.
        let isLink = (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
        guard isLink else {
            return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [])
                .compactMap(FileItem.init(url:))
        }
        let urls = try FileManager.default.contentsOfDirectory(at: dir.linkTarget, includingPropertiesForKeys: keys, options: [])
        return urls.compactMap { FileItem(url: dir.appendingPathComponent($0.lastPathComponent)) }
    }
}

/// How an item compares to the same name in the other pane (Compare mode).
enum DiffMark {
    case onlyHere, newer, older, differs

    var color: Color {
        switch self {
        case .onlyHere: .blue
        case .newer: .green
        case .older: .orange
        case .differs: .purple
        }
    }

    var help: String {
        switch self {
        case .onlyHere: "Only in this pane"
        case .newer: "Newer than the other pane's copy"
        case .older: "Older than the other pane's copy"
        case .differs: "Same date, different size"
        }
    }

    static func compare(_ a: FileItem, _ b: FileItem?) -> DiffMark? {
        guard let b else { return .onlyHere }
        if a.isDir || b.isDir { return a.isDir == b.isDir ? nil : .differs }
        let dt = a.modified.timeIntervalSince(b.modified)
        // sftp listings only have minutes.
        let tolerance: TimeInterval = a.url.isRemote || b.url.isRemote ? 60 : 2
        if abs(dt) > tolerance { return dt > 0 ? .newer : .older }
        return a.size == b.size ? nil : .differs
    }
}

enum Format {
    static func bytes(_ n: Int64) -> String {
        n < 0 ? "--" : ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f
    }()

    static func date(_ d: Date) -> String {
        d == .distantPast ? "--" : dateFormatter.string(from: d)
    }

    static func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }

    /// "~/Documents" instead of "/Users/me/Documents"; "user@host:/path" for sftp.
    static func path(_ url: URL) -> String {
        if url.isWeb { return url.absoluteString }
        if url.isRemote { return "\(url.remoteLabel):\(url.path.isEmpty ? "/" : url.path)" }
        let p = url.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if p == home { return "~" }
        if p.hasPrefix(home + "/") { return "~" + p.dropFirst(home.count) }
        return p
    }
}

/// File icons, cached by path (NSWorkspace lookups are slow for big folders).
@MainActor
enum IconCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 3000
        return c
    }()

    /// Kinds of files that can have an icon of their own (apps, documents with a custom icon are
    /// rare and not worth one cache entry per file): everything else shares its type's icon.
    private static func ownIcon(_ url: URL, isDir: Bool) -> Bool {
        if isDir { return true }
        let ext = url.pathExtension.lowercased()
        return ext.isEmpty || ["app", "icns", "webloc", "alias", "fileloc", "inetloc"].contains(ext)
    }

    /// Icons of protected places come from the system's artwork: asking for the real icon reads
    /// inside the folder, and for Desktop/Documents/Downloads or a removable drive that makes macOS
    /// show its privacy prompt while the app waits (the window froze until it was answered).
    private static let coreTypes = "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/"
    private static func special(_ path: String) -> NSImage? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let names: [String: String] = [
            home: "HomeFolderIcon", home + "/Desktop": "DesktopFolderIcon", home + "/Documents": "DocumentsFolderIcon",
            home + "/Downloads": "DownloadsFolder", home + "/Pictures": "PicturesFolderIcon", home + "/Movies": "MovieFolderIcon",
            home + "/Music": "MusicFolderIcon", home + "/Public": "PublicFolderIcon", home + "/Library": "LibraryFolderIcon",
            "/Applications": "ApplicationsFolderIcon",
        ]
        if let name = names[path] { return NSImage(contentsOfFile: coreTypes + name + ".icns") }
        let comps = (path as NSString).pathComponents
        if comps.count == 3, comps[1] == "Volumes" { return NSWorkspace.shared.icon(for: .volume) } // a drive
        return nil
    }

    /// `generic`: a plain folder icon without looking at the folder (favorites, tree rows), so
    /// showing them never touches a protected folder.
    static func icon(_ url: URL, isDir: Bool = true, generic: Bool = false) -> NSImage {
        // Plain files share one icon per extension: a big folder made thousands of copies.
        let byType = url.isFileURL && !generic && !ownIcon(url, isDir: isDir)
        let key = (byType ? "ext|" + url.pathExtension.lowercased()
                          : (url.isRemote ? url.absoluteString : url.path) + (generic ? "|g" : "")) as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let img: NSImage
        if url.isFileURL, let s = special(url.path) {
            img = s
        } else if url.isFileURL && generic {
            img = NSWorkspace.shared.icon(for: .folder)
        } else if byType {
            img = NSWorkspace.shared.icon(for: UTType(filenameExtension: url.pathExtension) ?? .data)
        } else if url.isRemote {
            let type = isDir ? UTType.folder : (UTType(filenameExtension: url.pathExtension) ?? .data)
            img = NSWorkspace.shared.icon(for: type)
        } else {
            img = NSWorkspace.shared.icon(forFile: url.path)
        }
        img.size = NSSize(width: 16, height: 16)
        cache.setObject(img, forKey: key)
        return img
    }

    static func forget(_ url: URL) {
        cache.removeObject(forKey: (url.isRemote ? url.absoluteString : url.path) as NSString)
    }
}

/// Calls `onChange` (debounced, on the main queue) when a directory's entries change.
final class DirectoryWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?

    /// Opening the folder can show macOS's privacy prompt, so callers open it off the main thread.
    static func openFolder(_ url: URL) -> Int32 { open(url.path, O_EVTONLY) }

    init?(fd: Int32, onChange: @escaping () -> Void) {
        guard fd >= 0 else { return nil }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in
            self?.pending?.cancel()
            let work = DispatchWorkItem(block: onChange)
            self?.pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
    }

    deinit {
        pending?.cancel()
        source?.cancel()
    }
}

/// Ready-made patterns for the ⌘S select bar.
struct SelectPreset: Identifiable {
    enum Kind: Equatable { case any, files, folders, largerThan(Int64), top(Int) }
    let title: String
    let icon: String
    let pattern: String
    var kind: Kind = .files
    var id: String { title }

    private static func ext(_ list: String) -> String { #"\.("# + list + #")$"# }

    static let all: [SelectPreset] = [
        .init(title: "Pictures", icon: "photo", pattern: ext("jpe?g|png|gif|heic|heif|tiff?|bmp|webp|avif|svg|psd|raw|dng|cr2|cr3|nef|arw|orf|rw2")),
        .init(title: "Videos", icon: "film", pattern: ext("mp4|m4v|mov|avi|mkv|webm|wmv|flv|mpe?g|3gp|ts|mts|m2ts")),
        .init(title: "Audio", icon: "music.note", pattern: ext("mp3|m4a|aac|wav|flac|aiff?|ogg|opus|wma|alac")),
        .init(title: "Documents", icon: "doc.text", pattern: ext("pdf|docx?|xlsx?|pptx?|pages|numbers|key|odt|ods|odp|rtf|txt|md|csv|epub")),
        .init(title: "Archives", icon: "archivebox", pattern: ext("zip|rar|7z|tar|gz|tgz|bz2|xz|zst|dmg|iso|pkg")),
        .init(title: "Code", icon: "chevron.left.forwardslash.chevron.right",
              pattern: ext("swift|py|js|ts|tsx|jsx|c|h|cc|cpp|hpp|m|mm|java|kt|go|rs|rb|php|sh|zsh|json|ya?ml|toml|xml|html?|css|sql|r|ipynb")),
        .init(title: "All Files", icon: "doc.on.doc", pattern: ".*"),
        .init(title: "All Folders", icon: "folder", pattern: ".*", kind: .folders),
        .init(title: "Larger than 100 MB", icon: "arrow.up.square", pattern: "", kind: .largerThan(100_000_000)),
        .init(title: "Larger than 1 GB", icon: "arrow.up.square.fill", pattern: "", kind: .largerThan(1_000_000_000)),
        .init(title: "Top 10 by Size", icon: "chart.bar", pattern: "", kind: .top(10)),
    ]
}

extension URL {
    /// For a symlink: the real path it points to (via realpath, so /tmp stays /private/tmp as
    /// FSEvents reports it). Anything else: unchanged.
    var linkTarget: URL {
        guard isFileURL, (try? resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true,
              let r = realpath(path, nil) else { return self }
        defer { free(r) }
        return URL(fileURLWithPath: String(cString: r))
    }
}
