import AppKit
import CoreImage
import Network
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Settings and state (main actor)

/// Network Sharing: chosen folders can be browsed from a web browser on other devices in the
/// local network (phone, tablet, another computer). Access needs the key shown in the app (or the
/// QR code, which carries it). Uploads are optional.
@MainActor @Observable
final class LanSharing {
    private(set) var running = false
    private(set) var port: UInt16 = 0
    private(set) var addresses: [String] = []
    private(set) var error: String?
    private(set) var lastActivity: String?
    var showSheet = false

    private(set) var folders: [URL] = UserDefaults.standard.stringArray(forKey: "lanFolders")?.map { URL(fileURLWithPath: $0).normalized } ?? []
    var allowUploads = UserDefaults.standard.bool(forKey: "lanUploads") {
        didSet { UserDefaults.standard.set(allowUploads, forKey: "lanUploads"); pushConfig() }
    }
    /// The access key, read from the Keychain only when sharing needs it (turning it on, the
    /// sheet), so launching Kinder doesn't touch the Keychain.
    var key: String {
        _ = keyVersion
        if let k = storedKey { return k }
        let k: String
        if let saved = Keychain.password(account: Self.keyAccount), !saved.isEmpty { k = saved } else {
            k = Self.makeKey()
            Keychain.setPassword(k, account: Self.keyAccount)
        }
        storedKey = k
        return k
    }
    @ObservationIgnored private var storedKey: String?
    /// Bumped by newKey() so views showing the key update.
    private var keyVersion = 0

    @ObservationIgnored private var server: LanServer?
    private static let keyAccount = "lan-share-key"
    static let preferredPort: UInt16 = 8765

    /// 10 characters without look-alikes (0/O, 1/l/I): about 50 bits.
    private static func makeKey() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        var rng = SystemRandomNumberGenerator()
        return String((0..<10).map { _ in alphabet.randomElement(using: &rng)! })
    }

    func newKey() {
        let k = Self.makeKey()
        Keychain.setPassword(k, account: Self.keyAccount)
        storedKey = k
        keyVersion += 1
        pushConfig() // signs out every device
    }

    func add(_ url: URL) {
        let u = url.normalized
        guard u.isFileURL, !folders.contains(u) else { return }
        folders.append(u)
        saveFolders()
    }

    func remove(_ url: URL) {
        folders.removeAll { $0 == url }
        saveFolders()
    }

    private func saveFolders() {
        UserDefaults.standard.set(folders.map(\.path), forKey: "lanFolders")
        pushConfig()
    }

    /// "Photos", or "Photos 2" when two shared folders have the same name.
    var shareNames: [(name: String, url: URL)] {
        var used = Set<String>()
        return folders.map { url in
            let base = url.path == "/" ? "Macintosh HD" : url.lastPathComponent
            var name = base, n = 2
            while used.contains(name.lowercased()) { name = "\(base) \(n)"; n += 1 }
            used.insert(name.lowercased())
            return (name, url)
        }
    }

    private func pushConfig() {
        server?.config = .init(shares: shareNames, writable: allowUploads, key: key)
    }

    func toggle(defaultFolder: URL) { running ? stop() : start(defaultFolder: defaultFolder) }

    func start(defaultFolder: URL) {
        guard server == nil else { return }
        if folders.isEmpty, defaultFolder.isFileURL { add(defaultFolder) }
        error = nil
        let s = LanServer(config: .init(shares: shareNames, writable: allowUploads, key: key))
        s.onActivity = { [weak self] text in Task { @MainActor in self?.lastActivity = text } }
        server = s
        s.start(port: Self.preferredPort) { [weak self] port, err in
            Task { @MainActor in
                guard let self else { return }
                if let port {
                    self.port = port
                    self.running = true
                    self.addresses = LanServer.localAddresses()
                } else {
                    self.error = err ?? "Couldn't start sharing"
                    self.server?.stop()
                    self.server = nil
                    self.running = false
                }
            }
        }
    }

    func stop() {
        server?.stop()
        server = nil
        running = false
        lastActivity = nil
    }

    func refreshAddresses() { if running { addresses = LanServer.localAddresses() } }

    /// Address to type on another device.
    var address: String? {
        guard running, let ip = addresses.first else { return nil }
        return "http://\(ip):\(port)"
    }

    /// Opens signed in (for the QR code).
    var signInURL: String? { address.map { "\($0)/?k=\(key)" } }

    static func qrCode(_ text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let out = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: out)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}

// MARK: - HTTP server

/// A small HTTP/1.1 server on Network.framework: folder listings as HTML, file downloads (with
/// ranges, so videos seek), thumbnails, folders as ZIP, uploads and new folders.
final class LanServer: @unchecked Sendable {
    struct Config {
        var shares: [(name: String, url: URL)]
        var writable: Bool
        var key: String
    }

    private let lock = NSLock()
    private var _config: Config
    var config: Config {
        get { lock.withLock { _config } }
        set { lock.withLock { _config = newValue; sessions = [] } } // a new key or folder list signs everyone out
    }
    private var sessions = Set<String>()
    var onActivity: ((String) -> Void)?

    private let queue = DispatchQueue(label: "kinder.lan")
    private var listener: NWListener?
    private var failedLogins = 0
    /// Open connections, kept alive here until they close (only touched on `queue`).
    fileprivate var open: [ObjectIdentifier: Connection] = [:]

    init(config: Config) { _config = config }

    func start(port: UInt16, ready: @escaping (UInt16?, String?) -> Void) {
        queue.async { self.listen(port: port, attempt: 0, ready: ready) }
    }

    private func listen(port: UInt16, attempt: Int, ready: @escaping (UInt16?, String?) -> Void) {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params, on: NWEndpoint.Port(rawValue: port + UInt16(attempt)) ?? .any) else {
            if attempt < 10 { listen(port: port, attempt: attempt + 1, ready: ready) } else { ready(nil, "No free port") }
            return
        }
        l.service = NWListener.Service(name: "Kinder on \(Host.current().localizedName ?? "Mac")", type: "_http._tcp")
        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: ready(l.port?.rawValue, nil)
            case .failed(let err):
                l.cancel()
                if case .posix(let code) = err, code == .EADDRINUSE, attempt < 10 {
                    self.listen(port: port, attempt: attempt + 1, ready: ready)
                } else {
                    ready(nil, err.localizedDescription)
                }
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            let c = Connection(server: self, conn: conn, queue: self.queue)
            self.open[ObjectIdentifier(c)] = c
            c.start()
        }
        listener = l
        l.start(queue: queue)
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            for c in self.open.values { c.conn.cancel() }
            self.open = [:]
        }
    }

    // MARK: Auth

    fileprivate func isSignedIn(_ req: Request) -> Bool {
        guard let token = req.cookie("exs") else { return false }
        return lock.withLock { sessions.contains(token) }
    }

    fileprivate func checkKey(_ k: String) -> Bool {
        let key = config.key
        // Constant-time compare.
        let a = Array(k.utf8), b = Array(key.utf8)
        var diff = a.count ^ b.count
        for i in 0..<min(a.count, b.count) { diff |= Int(a[i] ^ b[i]) }
        return diff == 0
    }

    fileprivate func newSession() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        lock.withLock { _ = sessions.insert(token) }
        return token
    }

    /// Wrong keys wait longer each time (up to 5 s), so guessing is impractical.
    fileprivate func loginDelay(success: Bool) -> Double {
        lock.withLock {
            if success { failedLogins = 0; return 0 }
            failedLogins += 1
            return min(5, Double(failedLogins))
        }
    }

    fileprivate func activity(_ s: String) { onActivity?(s) }

    // MARK: Paths

    /// Maps "/Share/sub/file" to a file inside a shared folder; nil for anything outside them,
    /// hidden names, "..", or symlinks that lead out.
    fileprivate func resolve(_ segments: [String]) -> (share: String, root: URL, url: URL)? {
        guard let first = segments.first, let share = config.shares.first(where: { $0.name == first }) else { return nil }
        let rest = Array(segments.dropFirst())
        for s in rest where s.isEmpty || s == "." || s == ".." || s.hasPrefix(".") || s.contains("/") || s.contains("\0") { return nil }
        let url = rest.reduce(share.url) { $0.appendingPathComponent($1) }
        let root = share.url.resolvingSymlinksInPath().path
        let real = url.resolvingSymlinksInPath().path
        guard real == root || real.hasPrefix(root == "/" ? "/" : root + "/") else { return nil }
        return (share.name, share.url, url)
    }

    static func localAddresses() -> [String] {
        var out: [(String, String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(p.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let sa = p.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: p.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue } // Wi-Fi / Ethernet, not VPN tunnels
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.append((name, String(cString: host)))
            }
        }
        return out.sorted { $0.0 < $1.0 }.map(\.1)
    }
}

// MARK: - Request

private struct Request {
    let method: String
    let path: String        // percent-decoded, no query
    let query: [String: String]
    let headers: [String: String] // lowercased names
    let peer: String

    func cookie(_ name: String) -> String? {
        for part in (headers["cookie"] ?? "").split(separator: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0] == name { return String(kv[1]) }
        }
        return nil
    }

    var segments: [String] { path.split(separator: "/", omittingEmptySubsequences: true).map(String.init) }
    var contentLength: Int { Int(headers["content-length"] ?? "") ?? 0 }

    static func parseQuery(_ s: Substring) -> [String: String] {
        var q: [String: String] = [:]
        for pair in s.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            let k = String(kv[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
            let v = kv.count > 1 ? (String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "") : ""
            q[k] = v
        }
        return q
    }
}

// MARK: - Connection

private final class Connection: @unchecked Sendable {
    let server: LanServer
    let conn: NWConnection
    let queue: DispatchQueue
    var buffer = Data()
    var peer = ""

    init(server: LanServer, conn: NWConnection, queue: DispatchQueue) {
        self.server = server
        self.conn = conn
        self.queue = queue
        if case .hostPort(let host, _) = conn.endpoint { peer = "\(host)".components(separatedBy: "%").first ?? "" }
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed: self.conn.cancel()
            case .cancelled: self.server.open[ObjectIdentifier(self)] = nil
            default: break
            }
        }
        conn.start(queue: queue)
        readRequest()
    }

    private func close() { conn.cancel() }

    // MARK: Reading

    private func readRequest() {
        if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
            let head = buffer[..<end.lowerBound]
            buffer.removeSubrange(..<end.upperBound)
            guard let req = parse(head) else { send(400, "Bad request", close: true); return }
            handle(req)
            return
        }
        guard buffer.count < 64 * 1024 else { send(431, "Headers too large", close: true); return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data { self.buffer.append(data) }
            if err != nil || (done && (data?.isEmpty ?? true)) { self.close(); return }
            self.readRequest()
        }
    }

    private func parse(_ head: Data) -> Request? {
        guard let text = String(data: head, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let target = parts[1]
        let pathPart = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard let path = String(pathPart[0]).removingPercentEncoding else { return nil }
        let query = pathPart.count > 1 ? Request.parseQuery(pathPart[1]) : [:]
        return Request(method: String(parts[0]), path: path, query: query, headers: headers, peer: peer)
    }

    /// Reads exactly `count` body bytes (small bodies only: the login form).
    private func readBody(_ count: Int, then: @escaping (Data) -> Void) {
        if buffer.count >= count {
            let body = buffer.prefix(count)
            buffer.removeFirst(count)
            then(Data(body))
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data { self.buffer.append(data) }
            if err != nil || done { self.close(); return }
            self.readBody(count, then: then)
        }
    }

    // MARK: Writing

    private func headerBlock(_ status: Int, _ headers: [(String, String)]) -> Data {
        var s = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status).capitalized)\r\n"
        var all = headers
        all.append(("X-Content-Type-Options", "nosniff"))
        all.append(("Referrer-Policy", "no-referrer"))
        for (k, v) in all { s += "\(k): \(v)\r\n" }
        return Data((s + "\r\n").utf8)
    }

    private func finish(close: Bool) {
        if close { conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in self?.close() }) }
        else { readRequest() }
    }

    func send(_ status: Int, _ body: Data, type: String, headers: [(String, String)] = [], close: Bool = false) {
        var h = headers
        h.append(("Content-Type", type))
        h.append(("Content-Length", "\(body.count)"))
        if close { h.append(("Connection", "close")) }
        conn.send(content: headerBlock(status, h) + body, completion: .contentProcessed { [weak self] err in
            if err != nil { self?.close() } else { self?.finish(close: close) }
        })
    }

    func send(_ status: Int, _ text: String, close: Bool = false) {
        send(status, Data(text.utf8), type: "text/plain; charset=utf-8", close: close)
    }

    func html(_ page: String, status: Int = 200, headers: [(String, String)] = []) {
        send(status, Data(page.utf8), type: "text/html; charset=utf-8",
             headers: headers + [("Cache-Control", "no-store"),
                                 ("Content-Security-Policy", "default-src 'self'; img-src 'self' data:; media-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; frame-ancestors 'none'")])
    }

    func redirect(_ location: String, headers: [(String, String)] = []) {
        send(303, Data(), type: "text/plain", headers: headers + [("Location", location)])
    }

    /// Streams a file in 256 KB pieces, honouring a single byte range ("bytes=a-b").
    private func sendFile(_ url: URL, download: Bool, headOnly: Bool, range: String?, deleteAfter: Bool = false) {
        guard let fh = try? FileHandle(forReadingFrom: url),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value else {
            send(404, "Not found"); return
        }
        var start: Int64 = 0, end = size - 1, status = 200
        if let range, range.hasPrefix("bytes="), !range.contains(",") {
            let r = range.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            if r.count == 2 {
                if r[0].isEmpty, let n = Int64(r[1]) { start = max(0, size - n) }
                else if let a = Int64(r[0]) { start = a; if let b = Int64(r[1]) { end = min(b, size - 1) } }
                if start > end || start >= size {
                    try? fh.close()
                    send(416, Data(), type: "text/plain", headers: [("Content-Range", "bytes */\(size)")]); return
                }
                status = 206
            }
        }
        let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let name = url.lastPathComponent
        let ascii = name.unicodeScalars.map { $0.isASCII && $0 != "\"" && $0 != "\\" && $0.value >= 32 ? String($0) : "_" }.joined()
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ascii
        var h: [(String, String)] = [
            ("Content-Type", type.hasPrefix("text/") ? type + "; charset=utf-8" : type),
            ("Content-Length", "\(end - start + 1)"),
            ("Accept-Ranges", "bytes"),
            ("Content-Disposition", "\(download ? "attachment" : "inline"); filename=\"\(ascii)\"; filename*=UTF-8''\(encoded)"),
            // A shared web page opens without scripts, in its own origin.
            ("Content-Security-Policy", "sandbox"),
        ]
        if status == 206 { h.append(("Content-Range", "bytes \(start)-\(end)/\(size)")) }
        let cleanup = { try? fh.close(); if deleteAfter { try? FileManager.default.removeItem(at: url) } }
        conn.send(content: headerBlock(status, h), completion: .contentProcessed { [weak self] err in
            guard let self else { cleanup(); return }
            if err != nil || headOnly { cleanup(); if err != nil { self.close() } else { self.finish(close: false) }; return }
            try? fh.seek(toOffset: UInt64(start))
            self.pump(fh, remaining: end - start + 1, cleanup: cleanup)
        })
    }

    private func pump(_ fh: FileHandle, remaining: Int64, cleanup: @escaping () -> Void) {
        guard remaining > 0 else { cleanup(); finish(close: false); return }
        let chunk = (try? fh.read(upToCount: Int(min(remaining, 256 * 1024)))) ?? Data()
        guard !chunk.isEmpty else { cleanup(); close(); return }
        conn.send(content: chunk, completion: .contentProcessed { [weak self] err in
            guard let self, err == nil else { cleanup(); self?.close(); return }
            self.pump(fh, remaining: remaining - Int64(chunk.count), cleanup: cleanup)
        })
    }

    // MARK: Routing

    private func handle(_ req: Request) {
        if req.path == "/login" {
            if req.method == "POST" {
                readBody(min(req.contentLength, 4096)) { [weak self] body in
                    guard let self else { return }
                    let form = Request.parseQuery(Substring(String(decoding: body, as: UTF8.self)))
                    self.signIn(form["key"] ?? "", next: form["next"] ?? "/", req: req)
                }
            } else {
                html(Pages.login(next: req.query["next"] ?? "/", wrong: false))
            }
            return
        }
        if req.path == "/favicon.ico" { send(404, "Not found"); return }
        // Link from the QR code: /?k=KEY signs in, then drops the key from the address.
        if let k = req.query["k"] { signIn(k, next: req.path, req: req); return }
        guard server.isSignedIn(req) else {
            if req.method == "GET" || req.method == "HEAD" {
                redirect("/login?next=" + (req.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?"))) ?? "/"))
            } else {
                send(401, "Sign in first", close: true)
            }
            return
        }
        if req.path == "/logout" {
            redirect("/login", headers: [("Set-Cookie", "exs=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict")]); return
        }
        let config = server.config
        let segs = req.segments
        if segs.isEmpty {
            if config.shares.count == 1 { redirect(Pages.href([config.shares[0].name]) + "/"); return }
            html(Pages.shares(config.shares.map(\.name)))
            return
        }
        guard let (_, _, url) = server.resolve(segs) else { send(404, "Not found"); return }
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)

        switch req.method {
        case "GET", "HEAD":
            guard exists else { send(404, "Not found"); return }
            if isDir.boolValue {
                if !req.path.hasSuffix("/") { redirect(Pages.href(segs) + "/"); return }
                if req.query["zip"] != nil { zip(url, req: req); return }
                listing(url, segs: segs, writable: config.writable)
            } else if let px = req.query["thumb"].flatMap(Int.init) {
                thumbnail(url, px: min(max(px, 64), 1024))
            } else {
                server.activity("\(req.peer) opened “\(url.lastPathComponent)”")
                sendFile(url, download: req.query["dl"] != nil, headOnly: req.method == "HEAD", range: req.headers["range"])
            }
        case "PUT":
            guard config.writable else { send(403, "Uploads are turned off", close: true); return }
            upload(to: url, segs: segs, req: req)
        case "POST":
            guard config.writable else { send(403, "Uploads are turned off", close: true); return }
            guard exists, isDir.boolValue, let name = req.query["mkdir"],
                  !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\0") else { send(400, "Bad folder name"); return }
            do {
                let dst = FileOps.uniqueURL(for: name, in: url)
                try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: false)
                server.activity("\(req.peer) created folder “\(dst.lastPathComponent)”")
                send(201, dst.lastPathComponent)
            } catch {
                send(500, error.localizedDescription)
            }
        default:
            send(405, "Method not allowed", close: true)
        }
    }

    private func signIn(_ key: String, next: String, req: Request) {
        let ok = server.checkKey(key)
        let delay = server.loginDelay(success: ok)
        queue.asyncAfter(deadline: .now() + delay) { [self] in
            if ok {
                let token = server.newSession()
                server.activity("\(req.peer) signed in")
                let safeNext = next.hasPrefix("/") && !next.hasPrefix("//") ? next : "/"
                let target = safeNext.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? "" }
                redirect("/" + target.joined(separator: "/") + (safeNext.hasSuffix("/") && safeNext != "/" ? "/" : ""),
                         headers: [("Set-Cookie", "exs=\(token); Path=/; Max-Age=2592000; HttpOnly; SameSite=Strict")])
            } else {
                html(Pages.login(next: next, wrong: true), status: 403)
            }
        }
    }

    private func listing(_ dir: URL, segs: [String], writable: Bool) {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey, .isHiddenKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            send(403, "Can't read this folder"); return
        }
        let entries: [Pages.Entry] = urls.compactMap { u in
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isHidden != true else { return nil }
            let isDir = v.isDirectory == true && v.isPackage != true
            if v.isDirectory == true && !isDir { return nil } // packages (.app, .photoslibrary) can't be downloaded as one file
            return Pages.Entry(name: u.lastPathComponent, isDir: isDir, size: Int64(v.fileSize ?? 0),
                               modified: v.contentModificationDate ?? .distantPast,
                               thumb: !isDir && Self.hasThumb(u))
        }
        .sorted { $0.isDir != $1.isDir ? $0.isDir : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        html(Pages.listing(segs: segs, entries: entries, writable: writable, multipleShares: server.config.shares.count > 1))
    }

    static func hasThumb(_ u: URL) -> Bool {
        guard let t = UTType(filenameExtension: u.pathExtension) else { return false }
        return t.conforms(to: .image) || t.conforms(to: .movie) || t.conforms(to: .pdf)
    }

    private func thumbnail(_ url: URL, px: Int) {
        Task.detached { [self] in
            let data = await Thumbnails.data(for: url, px: px)
            queue.async { [self] in
                guard let data else { send(404, "No thumbnail"); return }
                let png = data.starts(with: [0x89, 0x50, 0x4E, 0x47])
                send(200, data, type: png ? "image/png" : "image/jpeg", headers: [("Cache-Control", "private, max-age=86400")])
            }
        }
    }

    private func zip(_ dir: URL, req: Request) {
        server.activity("\(req.peer) is downloading “\(dir.lastPathComponent)” as ZIP")
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("kinder-zip-\(UUID().uuidString)")
        let out = tmp.appendingPathComponent((dir.path == "/" ? "Macintosh HD" : dir.lastPathComponent) + ".zip")
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-c", "-k", "--norsrc", "--noextattr", "--noacl", "--keepParent", dir.path, out.path]
            try? p.run()
            p.waitUntilExit()
            queue.async { [self] in
                guard p.terminationStatus == 0 else { try? FileManager.default.removeItem(at: tmp); send(500, "Couldn't make the ZIP"); return }
                sendFile(out, download: true, headOnly: req.method == "HEAD", range: nil, deleteAfter: true)
                queue.asyncAfter(deadline: .now() + 3600) { try? FileManager.default.removeItem(at: tmp) }
            }
        }
    }

    /// PUT /Share/dir/name: streams the body into a hidden temp file in `dir`, then gives it its
    /// name ("name 2" when it exists). The response carries the final name.
    private func upload(to url: URL, segs: [String], req: Request) {
        let dir = url.deletingLastPathComponent()
        var isDir: ObjCBool = false
        guard segs.count >= 2, FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue,
              server.resolve(Array(segs.dropLast())) != nil else { send(400, "No such folder", close: true); return }
        let total = req.contentLength
        let tmp = dir.appendingPathComponent(".kinder-upload-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: tmp.path, contents: nil),
              let fh = try? FileHandle(forWritingTo: tmp) else { send(403, "Can't write here", close: true); return }
        server.activity("\(req.peer) is uploading “\(url.lastPathComponent)”")
        var received = 0
        func fail() { try? fh.close(); try? FileManager.default.removeItem(at: tmp); close() }
        func done() {
            try? fh.close()
            let dst = FileOps.uniqueURL(for: url.lastPathComponent, in: dir)
            do {
                try FileManager.default.moveItem(at: tmp, to: dst)
                server.activity("\(req.peer) uploaded “\(dst.lastPathComponent)”")
                send(201, dst.lastPathComponent)
            } catch {
                try? FileManager.default.removeItem(at: tmp)
                send(500, error.localizedDescription, close: true)
            }
        }
        func write(_ d: Data) -> Bool {
            do { try fh.write(contentsOf: d); received += d.count; return true } catch { return false }
        }
        let first = buffer.prefix(total)
        buffer.removeFirst(first.count)
        guard write(Data(first)) else { fail(); return }
        func more() {
            if received >= total { done(); return }
            conn.receive(minimumIncompleteLength: 1, maximumLength: min(1 << 20, total - received)) { data, _, isDone, err in
                if let data, !data.isEmpty, !write(data) { fail(); return }
                if err != nil || (isDone && received < total) { fail(); return }
                more()
            }
        }
        more()
    }
}

// MARK: - Pages

private enum Pages {
    struct Entry {
        let name: String
        let isDir: Bool
        let size: Int64
        let modified: Date
        let thumb: Bool
    }

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private static let segmentAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#;&+="))
    static func href(_ segs: [String]) -> String {
        "/" + segs.map { $0.addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? "" }.joined(separator: "/")
    }

    private static let date: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    static let style = """
    :root{--bg:#fff;--fg:#1d1d1f;--mute:#6e6e73;--line:#e5e5ea;--hover:#f2f2f7;--accent:#0a84ff;--card:#fafafa}
    @media (prefers-color-scheme:dark){:root{--bg:#1c1c1e;--fg:#f2f2f7;--mute:#98989d;--line:#38383a;--hover:#2c2c2e;--card:#242426}}
    *{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.4 -apple-system,system-ui,sans-serif}
    header{position:sticky;top:0;background:var(--bg);border-bottom:1px solid var(--line);padding:10px 16px;display:flex;gap:8px;align-items:center;flex-wrap:wrap;z-index:2}
    .crumbs{flex:1;min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;font-weight:600}
    .crumbs a{color:var(--accent);text-decoration:none}.crumbs span{color:var(--mute);margin:0 4px}
    button,.btn{font:inherit;font-size:14px;border:1px solid var(--line);background:var(--card);color:var(--fg);border-radius:8px;padding:6px 10px;cursor:pointer;text-decoration:none;white-space:nowrap}
    button:hover,.btn:hover{background:var(--hover)}
    main{padding:8px 8px 40px}
    ul{list-style:none;margin:0;padding:0}
    li a{display:flex;align-items:center;gap:12px;padding:8px;border-radius:8px;color:inherit;text-decoration:none}
    li a:hover{background:var(--hover)}
    .ic{width:44px;height:44px;flex:none;border-radius:6px;display:flex;align-items:center;justify-content:center;font-size:26px;background:var(--card);overflow:hidden}
    .ic img{width:100%;height:100%;object-fit:cover}
    .nm{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .meta{color:var(--mute);font-size:12px;text-align:right;white-space:nowrap}
    .grid ul{display:grid;grid-template-columns:repeat(auto-fill,minmax(140px,1fr));gap:6px}
    .grid li a{flex-direction:column;gap:4px;text-align:center}.grid .ic{width:100%;height:auto;aspect-ratio:1;font-size:56px}
    .grid .nm{width:100%;font-size:13px}.grid .meta{display:none}
    .empty{color:var(--mute);padding:40px;text-align:center}
    #drop{display:none;position:fixed;inset:0;background:color-mix(in srgb,var(--accent) 15%,transparent);border:3px dashed var(--accent);z-index:5;align-items:center;justify-content:center;font-size:22px;font-weight:600}
    #status{position:fixed;left:50%;bottom:16px;transform:translateX(-50%);background:var(--card);border:1px solid var(--line);border-radius:10px;padding:8px 14px;display:none;box-shadow:0 4px 20px #0003;max-width:calc(100% - 32px)}
    progress{width:200px;vertical-align:middle;margin-left:8px}
    .login{max-width:340px;margin:15vh auto;padding:0 16px;text-align:center}
    .login input{font:inherit;width:100%;padding:10px 12px;border-radius:8px;border:1px solid var(--line);background:var(--card);color:var(--fg);margin:12px 0;text-align:center;letter-spacing:2px}
    .login button{width:100%;padding:10px;background:var(--accent);color:#fff;border:none}
    .err{color:#ff453a}
    """

    static func page(_ title: String, _ body: String) -> String {
        """
        <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(esc(title))</title><style>\(style)</style></head><body>\(body)</body></html>
        """
    }

    static func login(next: String, wrong: Bool) -> String {
        page("Kinder", """
        <form class="login" method="post" action="/login">
        <div style="font-size:44px">🗂️</div><h2>Kinder on \(esc(Host.current().localizedName ?? "Mac"))</h2>
        <p style="color:var(--mute)">Enter the access key shown in Kinder under Network Sharing.</p>
        \(wrong ? "<p class=err>That key isn't right.</p>" : "")
        <input name="key" autocomplete="off" autocapitalize="none" autocorrect="off" spellcheck="false" autofocus placeholder="access key">
        <input type="hidden" name="next" value="\(esc(next))">
        <button type="submit">Open</button></form>
        """)
    }

    static func shares(_ names: [String]) -> String {
        let items = names.map { "<li><a href=\"\(href([$0]))/\"><div class=ic>📁</div><div class=nm>\(esc($0))</div></a></li>" }.joined()
        return page("Kinder", """
        <header><div class=crumbs>Shared Folders</div><a class=btn href="/logout">Sign out</a></header>
        <main><ul>\(items)</ul></main>
        """)
    }

    static func icon(_ e: Entry) -> String {
        if e.isDir { return "📁" }
        guard let t = UTType(filenameExtension: (e.name as NSString).pathExtension) else { return "📄" }
        if t.conforms(to: .image) { return "🖼️" }
        if t.conforms(to: .movie) { return "🎬" }
        if t.conforms(to: .audio) { return "🎵" }
        if t.conforms(to: .pdf) { return "📕" }
        if t.conforms(to: .archive) { return "🗜️" }
        if t.conforms(to: .text) || t.conforms(to: .sourceCode) { return "📝" }
        return "📄"
    }

    static func listing(segs: [String], entries: [Entry], writable: Bool, multipleShares: Bool) -> String {
        var crumbs = multipleShares ? ["<a href=\"/\">Shared</a>"] : []
        for i in segs.indices {
            let name = esc(segs[i])
            crumbs.append(i == segs.count - 1 ? name : "<a href=\"\(href(Array(segs[...i])))/\">\(name)</a>")
        }
        let base = href(segs) + "/"
        let rows = entries.map { e -> String in
            let link = base + (e.name.addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? "")
            let thumb = e.thumb ? "<img loading=lazy src=\"\(link)?thumb=256\" alt=\"\" onerror=\"this.replaceWith('\(icon(e))')\">" : icon(e)
            let meta = e.isDir ? "" : "\(ByteCountFormatter.string(fromByteCount: e.size, countStyle: .file))<br>"
            return "<li><a href=\"\(link)\(e.isDir ? "/" : "")\"><div class=ic>\(thumb)</div><div class=nm>\(esc(e.name))</div><div class=meta>\(meta)\(esc(date.string(from: e.modified)))</div></a></li>"
        }.joined()
        let photos = entries.filter(\.thumb).count * 2 > max(entries.count, 1)
        let tools = writable ? """
        <button onclick="document.getElementById('f').click()">⬆︎ Upload</button>
        <button onclick="mk()">＋ Folder</button>
        <input id=f type=file multiple hidden onchange="up(this.files)">
        """ : ""
        let script = """
        <script>
        const st=document.getElementById('status'),drop=document.getElementById('drop');
        const grid=localStorage.getItem('grid');document.body.classList.toggle('grid',grid?grid==='1':\(photos));
        function toggleView(){const g=!document.body.classList.contains('grid');document.body.classList.toggle('grid',g);try{localStorage.setItem('grid',g?'1':'0')}catch(e){}}
        \(writable ? """
        function show(t,p){st.style.display='block';st.innerHTML=t+(p!=null?'<progress max=1 value='+p+'></progress>':'')}
        async function up(files){files=[...files];for(let i=0;i<files.length;i++){const f=files[i];
          await new Promise(r=>{const x=new XMLHttpRequest();x.open('PUT',location.pathname+encodeURIComponent(f.name));
          x.upload.onprogress=e=>show('Uploading '+(i+1)+' of '+files.length+': '+f.name.replace(/</g,'&lt;'),e.loaded/e.total);
          x.onloadend=()=>{if(x.status!==201)alert('Upload failed: '+f.name+' ('+(x.responseText||x.status)+')');r()};x.send(f)})}
          location.reload()}
        async function mk(){const n=prompt('New folder name');if(!n)return;
          const r=await fetch(location.pathname+'?mkdir='+encodeURIComponent(n),{method:'POST'});
          if(r.ok)location.reload();else alert(await r.text())}
        let depth=0;addEventListener('dragenter',e=>{if(e.dataTransfer.types.includes('Files')){depth++;drop.style.display='flex'}});
        addEventListener('dragleave',()=>{if(--depth<=0){depth=0;drop.style.display='none'}});
        addEventListener('dragover',e=>e.preventDefault());
        addEventListener('drop',e=>{e.preventDefault();depth=0;drop.style.display='none';if(e.dataTransfer.files.length)up(e.dataTransfer.files)});
        """ : "")
        </script>
        """
        return page(segs.last ?? "Kinder", """
        <header><div class=crumbs>\(crumbs.joined(separator: "<span>›</span>"))</div>
        \(tools)<button onclick="toggleView()" title="List / grid">▦</button>
        <a class=btn href="\(base)?zip=1" title="Download this folder as a ZIP">⬇︎ ZIP</a></header>
        <main>\(entries.isEmpty ? "<div class=empty>Empty folder</div>" : "<ul>\(rows)</ul>")</main>
        <div id=drop>Drop files to upload</div><div id=status></div>\(script)
        """)
    }
}

// MARK: - Sheet

struct LanSheet: View {
    let store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var showKey = false

    var body: some View {
        let lan = store.lan
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Network Sharing").font(.headline)
                Spacer()
                Toggle("", isOn: Binding(get: { lan.running }, set: { _ in lan.toggle(defaultFolder: store.activePane.url) }))
                    .toggleStyle(.switch).labelsHidden()
            }
            Text("Phones, tablets and other computers on the same network can browse these folders in a web browser and download files.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            if let error = lan.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.callout)
            }

            if lan.running, let address = lan.address, let signIn = lan.signInURL {
                HStack(alignment: .top, spacing: 14) {
                    if let qr = LanSharing.qrCode(signIn) {
                        Image(nsImage: qr).interpolation(.none).resizable().frame(width: 132, height: 132)
                            .padding(6).background(Color.white).clipShape(RoundedRectangle(cornerRadius: 6))
                            .help("Scan with a phone's camera: it opens already signed in")
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Scan the code, or open this address on the other device:").font(.callout)
                        HStack {
                            Text(address).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            Button { copy(address) } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.borderless).help("Copy")
                        }
                        if lan.addresses.count > 1 {
                            Text("Also: " + lan.addresses.dropFirst().map { "\($0):\(lan.port)" }.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Text("Access key:").font(.callout).padding(.top, 4)
                        HStack {
                            Text(showKey ? lan.key : String(repeating: "•", count: lan.key.count))
                                .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            Button { showKey.toggle() } label: { Image(systemName: showKey ? "eye.slash" : "eye") }
                                .buttonStyle(.borderless).help(showKey ? "Hide" : "Show")
                            Button { copy(lan.key) } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.borderless).help("Copy")
                            Button("New Key") { lan.newKey() }.controlSize(.small)
                                .help("Make a new key; devices that are signed in have to sign in again")
                        }
                        if let act = lan.lastActivity {
                            Text(act).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).padding(.top, 4)
                        }
                    }
                }
            } else if lan.running {
                Label("No Wi-Fi or Ethernet connection found.", systemImage: "wifi.slash").foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Shared folders").font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("Add “\(store.activePane.url.lastPathComponent)”") { lan.add(store.activePane.url) }
                        .controlSize(.small)
                        .disabled(!store.activePane.url.isFileURL || lan.folders.contains(store.activePane.url.normalized))
                        .help("Share the active pane's folder")
                }
                VStack(spacing: 0) {
                    if lan.folders.isEmpty {
                        Text("None yet: add the active pane's folder, or right-click a folder → Share on Network.")
                            .font(.callout).foregroundStyle(.secondary).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(lan.shareNames, id: \.url) { share in
                        HStack(spacing: 8) {
                            Image(nsImage: IconCache.icon(share.url, generic: true)).resizable().frame(width: 16, height: 16)
                            Text(share.name).lineLimit(1)
                            Text(Format.path(share.url.parentFolder)).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).help(share.url.path)
                            Spacer()
                            Button { lan.remove(share.url) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless).help("Stop sharing this folder")
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
            }

            Toggle("Allow uploads and new folders", isOn: Binding(get: { lan.allowUploads }, set: { lan.allowUploads = $0 }))
            Text("Anyone on this network with the key can see the shared folders (hidden files excluded). The connection isn't encrypted, so share only on networks you trust.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { lan.refreshAddresses() }
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}
