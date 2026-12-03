import AppKit
import ImageIO
import QuickLookThumbnailing
import SQLite3
import UniformTypeIdentifiers

/// Thumbnails stored in one SQLite file in ~/Library/Caches, keyed by path + modification date +
/// size + pixel size, so a changed file gets a new thumbnail and folders seen before open instantly.
final class ThumbDB: @unchecked Sendable {
    static let shared = ThumbDB()
    let url: URL
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "kinder.thumbdb")
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private init() {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Kinder", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("thumbnails.sqlite")
        open()
    }

    private func open() {
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else { db = nil; return }
        exec("PRAGMA journal_mode=WAL")
        exec("PRAGMA synchronous=NORMAL")
        exec("CREATE TABLE IF NOT EXISTS thumbs (key TEXT PRIMARY KEY, path TEXT NOT NULL, data BLOB NOT NULL)")
        exec("CREATE INDEX IF NOT EXISTS thumbs_path ON thumbs(path)")
    }

    private func exec(_ sql: String) { sqlite3_exec(db, sql, nil, nil, nil) }

    func get(_ key: String) -> Data? {
        queue.sync {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT data FROM thumbs WHERE key = ?", -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, key, -1, Self.transient)
            guard sqlite3_step(stmt) == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
        }
    }

    func put(_ key: String, path: String, data: Data) {
        queue.async { [self] in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO thumbs (key, path, data) VALUES (?, ?, ?)", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, key, -1, Self.transient)
            sqlite3_bind_text(stmt, 2, path, -1, Self.transient)
            data.withUnsafeBytes { _ = sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32(data.count), Self.transient) }
            sqlite3_step(stmt)
        }
    }

    /// Number of thumbnails and bytes on disk (database + write-ahead log).
    func stats() -> (count: Int, bytes: Int64) {
        queue.sync {
            var count = 0
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM thumbs", -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW {
                count = Int(sqlite3_column_int64(stmt, 0))
            }
            sqlite3_finalize(stmt)
            let bytes = [url.path, url.path + "-wal", url.path + "-shm"].reduce(Int64(0)) {
                $0 + ((try? FileManager.default.attributesOfItem(atPath: $1)[.size] as? Int64) ?? 0)
            }
            return (count, bytes)
        }
    }

    /// Drops thumbnails of files that no longer exist (or changed, leaving old versions behind).
    func removeMissing() -> Int {
        queue.sync {
            var rows: [(key: String, path: String)] = []
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT key, path FROM thumbs", -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    rows.append((String(cString: sqlite3_column_text(stmt, 0)), String(cString: sqlite3_column_text(stmt, 1))))
                }
            }
            sqlite3_finalize(stmt)
            var stale: [String] = []
            for r in rows {
                // The key embeds the modification date and size; an outdated entry no longer matches.
                guard let v = try? URL(fileURLWithPath: r.path).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                else { stale.append(r.key); continue }
                let prefix = Thumbnails.keyPrefix(path: r.path, modified: v.contentModificationDate ?? .distantPast, size: Int64(v.fileSize ?? 0))
                if !r.key.hasPrefix(prefix) { stale.append(r.key) }
            }
            exec("BEGIN")
            for k in stale {
                var del: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM thumbs WHERE key = ?", -1, &del, nil) == SQLITE_OK {
                    sqlite3_bind_text(del, 1, k, -1, Self.transient)
                    sqlite3_step(del)
                }
                sqlite3_finalize(del)
            }
            exec("COMMIT")
            exec("VACUUM")
            exec("PRAGMA wal_checkpoint(TRUNCATE)")
            return stale.count
        }
    }

    func clearAll() {
        queue.sync {
            exec("DELETE FROM thumbs")
            exec("VACUUM")
            exec("PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }
}

/// Limits how many thumbnails are generated at once (one per core).
actor ThumbGate {
    static let shared = ThumbGate()
    private var running = 0
    private let limit = max(2, ProcessInfo.processInfo.activeProcessorCount)
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        if running < limit { running += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func leave() {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().resume() }
    }
}

enum Thumbnails {
    /// Decoded thumbnails in memory (most recent ones).
    private static let memory: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 800
        c.totalCostLimit = 160 << 20 // decoded bytes: 800 big thumbnails would be gigabytes
        return c
    }()

    /// What a decoded image costs in memory (4 bytes per pixel).
    static func cost(_ img: NSImage) -> Int {
        let rep = img.representations.first
        let w = rep?.pixelsWide ?? Int(img.size.width), h = rep?.pixelsHigh ?? Int(img.size.height)
        return max(1, w * h * 4)
    }

    /// Pixel sizes we generate: a cell size reuses the nearest one up, so zooming stays cached.
    static func bucket(forPoints points: CGFloat, scale: CGFloat) -> Int {
        let need = Int(points * scale)
        return [128, 256, 512, 1024].first { $0 >= need } ?? 1024
    }

    static func keyPrefix(path: String, modified: Date, size: Int64) -> String {
        "\(path)|\(Int64(modified.timeIntervalSince1970))|\(size)|"
    }

    /// Kinds of files that get a picture of their content; everything else shows its icon.
    static func hasThumbnail(_ item: FileItem) -> Bool {
        guard item.url.isFileURL, !item.isDir else { return false }
        guard let type = UTType(filenameExtension: item.url.pathExtension) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .pdf)
    }

    /// Memory → database → generate (embedded preview / reduced-size decode, or Quick Look).
    static func image(for item: FileItem, px: Int) async -> NSImage? {
        let key = keyPrefix(path: item.url.path, modified: item.modified, size: item.size) + "\(px)"
        if let hit = memory.object(forKey: key as NSString) { return hit }
        if let data = await Task.detached(priority: .userInitiated, operation: { ThumbDB.shared.get(key) }).value,
           let img = NSImage(data: data) {
            memory.setObject(img, forKey: key as NSString, cost: cost(img))
            return img
        }
        await ThumbGate.shared.enter()
        if Task.isCancelled { await ThumbGate.shared.leave(); return nil } // scrolled away
        let cg = await generate(item.url, px: px)
        await ThumbGate.shared.leave()
        guard let cg else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        memory.setObject(img, forKey: key as NSString, cost: cost(img))
        let path = item.url.path
        Task.detached(priority: .utility) {
            if let data = encode(cg) { ThumbDB.shared.put(key, path: path, data: data) }
        }
        return img
    }

    /// JPEG/PNG bytes of a local file's thumbnail (for the network share), cached like the grid's.
    static func data(for url: URL, px: Int) async -> Data? {
        guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { return nil }
        let key = keyPrefix(path: url.path, modified: v.contentModificationDate ?? .distantPast, size: Int64(v.fileSize ?? 0)) + "\(px)"
        if let hit = ThumbDB.shared.get(key) { return hit }
        guard let cg = await generate(url, px: px), let data = encode(cg) else { return nil }
        ThumbDB.shared.put(key, path: url.path, data: data)
        return data
    }

    private static func generate(_ url: URL, px: Int) async -> CGImage? {
        let type = UTType(filenameExtension: url.pathExtension)
        if SVG.isSVG(url) { return await Task.detached(priority: .userInitiated) { SVG.render(url, px: px) }.value }
        if type?.conforms(to: .image) == true, let cg = await Task.detached(priority: .userInitiated, operation: { imageIO(url, px: px) }).value {
            return cg
        }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: px, height: px), scale: 1,
                                                   representationTypes: .thumbnail)
        if let cg = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage { return cg }
        // Videos Quick Look can't read (MKV, AVI, WMV…): a frame from ffmpeg, if installed.
        if type?.conforms(to: .movie) == true, VideoFrames.available {
            return await Task.detached(priority: .userInitiated) { VideoFrames.poster(url, px: px) }.value
        }
        return nil
    }

    /// ImageIO reads the preview embedded in the file when it's big enough, otherwise decodes at
    /// reduced size (JPEG/HEIC decode directly at 1/2, 1/4, 1/8): far cheaper than a full decode.
    static func imageIO(_ url: URL, px: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let base: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: px,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        var embedded = base
        embedded[kCGImageSourceCreateThumbnailFromImageIfAbsent] = true
        if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, embedded as CFDictionary),
           max(cg.width, cg.height) >= px * 3 / 4 {
            return cg
        }
        var full = base
        full[kCGImageSourceCreateThumbnailFromImageAlways] = true
        return CGImageSourceCreateThumbnailAtIndex(src, 0, full as CFDictionary)
    }

    private static func encode(_ cg: CGImage) -> Data? {
        let alpha = cg.alphaInfo
        let opaque = alpha == .none || alpha == .noneSkipFirst || alpha == .noneSkipLast
        let data = NSMutableData()
        let type = (opaque ? UTType.jpeg : UTType.png).identifier as CFString
        guard let dest = CGImageDestinationCreateWithData(data, type, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}

/// SVG files: ImageIO can't read them, but NSImage draws them (as vectors), so they're rendered
/// at the size needed, on white like a web browser shows them (dark line art would vanish on a
/// dark theme otherwise).
enum SVG {
    static func isSVG(_ url: URL) -> Bool { ["svg", "svgz"].contains(url.pathExtension.lowercased()) }

    /// The drawing's own size in points (from width/height or the viewBox).
    static func size(_ url: URL) -> CGSize? {
        guard let img = NSImage(contentsOf: url), img.size.width > 0, img.size.height > 0 else { return nil }
        return img.size
    }

    /// Rendered so its longest side is `px` pixels (0: 4× its own size, at most 4096).
    static func render(_ url: URL, px: Int) -> CGImage? {
        guard let img = NSImage(contentsOf: url), img.size.width > 0, img.size.height > 0 else { return nil }
        let longest = Double(max(img.size.width, img.size.height))
        let target = px > 0 ? Double(px) : min(4096, longest * 4)
        let s = target / longest
        let w = max(1, Int((Double(img.size.width) * s).rounded())), h = max(1, Int((Double(img.size.height) * s).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        img.draw(in: NSRect(x: 0, y: 0, width: w, height: h), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }
}
