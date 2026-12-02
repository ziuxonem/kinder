import Foundation
import Security
import UniformTypeIdentifiers

// MARK: - Saved servers

struct SFTPHost: Codable, Hashable, Identifiable {
    var id = UUID()
    var name: String
    var host: String
    var port: Int = 22
    var user: String
    /// Folder to open; empty means the user's home folder.
    var path: String = ""

    var title: String { name.isEmpty ? host : name }
    var account: String { SFTP.account(user: user, host: host, port: port) }

    func url(_ path: String) -> URL {
        var c = URLComponents()
        c.scheme = "sftp"
        c.user = user.isEmpty ? nil : user
        c.host = host
        c.port = port == 22 ? nil : port
        c.path = path.isEmpty ? "/" : path
        return c.url!
    }

    var rootURL: URL { url("/") }

    func matches(_ url: URL) -> Bool {
        url.isRemote && url.host == host && (url.port ?? 22) == port && (url.user ?? "") == user
    }
}

// MARK: - URL helpers

extension URL {
    var isRemote: Bool { scheme == "sftp" }
    var isWeb: Bool { scheme == "http" || scheme == "https" }

    /// Same location with another absolute path (works for file and sftp URLs).
    func withPath(_ path: String) -> URL {
        if isFileURL { return URL(fileURLWithPath: path) }
        var c = URLComponents(url: self, resolvingAgainstBaseURL: false)!
        c.path = path.isEmpty ? "/" : path
        return c.url!
    }

    /// Canonical form so equal folders compare equal (no trailing slash, no "." / "..").
    var normalized: URL {
        if isFileURL { return URL(fileURLWithPath: standardizedFileURL.path) }
        if isWeb { return self } // web addresses are used exactly as given
        var parts: [String] = []
        for c in path.split(separator: "/", omittingEmptySubsequences: true) {
            if c == "." { continue }
            if c == ".." { _ = parts.popLast(); continue }
            parts.append(String(c))
        }
        return withPath("/" + parts.joined(separator: "/"))
    }

    var parentFolder: URL { deletingLastPathComponent().normalized }

    /// "/" for both kinds.
    var isRootFolder: Bool { path == "/" || path.isEmpty }

    /// "user@host" (or just host) for sftp URLs.
    var remoteLabel: String {
        guard let host else { return "" }
        let base = user.map { "\($0)@\(host)" } ?? host
        return port.map { "\(base):\($0)" } ?? base
    }
}

// MARK: - SFTP client (wraps /usr/bin/sftp)

struct SFTPError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Every call runs one `sftp -b -` process. Connections are shared through an ssh
/// ControlMaster socket, so only the first call per host logs in. Passwords come from
/// the Keychain through SSH_ASKPASS, which points at this app's own binary (see Entry).
enum SFTP {
    static let askpassEnv = "KINDER_ASKPASS_ACCOUNT"

    static func account(user: String, host: String, port: Int) -> String { "\(user)@\(host):\(port)" }
    static func account(_ url: URL) -> String { account(user: url.user ?? "", host: url.host ?? "", port: url.port ?? 22) }

    /// Short path: unix socket paths are limited to ~104 bytes.
    private static let controlDir: String = {
        let dir = "/tmp/kinder-\(getuid())"
        Darwin.mkdir(dir, 0o700)
        return dir
    }()

    static func quote(_ path: String) -> String {
        "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Runs sftp commands against the server in `url`; returns stdout without the echoed commands.
    @discardableResult
    static func run(_ url: URL, _ commands: [String]) throws -> String {
        guard let host = url.host else { throw SFTPError(message: "No host in \(url)") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sftp")
        var args = ["-q", "-b", "-",
                    "-o", "ControlMaster=auto",
                    "-o", "ControlPath=\(controlDir)/%C",
                    "-o", "ControlPersist=600",
                    "-o", "StrictHostKeyChecking=accept-new",
                    "-o", "ConnectTimeout=15",
                    "-o", "NumberOfPasswordPrompts=1",
                    "-o", "ServerAliveInterval=30"]
        if let port = url.port { args += ["-P", String(port)] }
        // Developer hook: extra ssh options for tests (e.g. a throwaway key and known_hosts file).
        if let extra = ProcessInfo.processInfo.environment["KINDER_SSH_EXTRA"] {
            args += extra.split(separator: " ").map(String.init)
        }
        args.append(url.user.map { "\($0)@\(host)" } ?? host)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        if let exe = Bundle.main.executablePath {
            env["SSH_ASKPASS"] = exe
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["DISPLAY"] = env["DISPLAY"] ?? ":0"
            env[askpassEnv] = account(url)
        }
        p.environment = env
        let input = Pipe(), output = Pipe(), errors = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = errors
        try p.run()
        input.fileHandleForWriting.write(Data((commands.joined(separator: "\n") + "\n").utf8))
        try? input.fileHandleForWriting.close()
        // Drain stderr on another thread so a chatty server can't fill the pipe and stall us.
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errData = errors.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let outData = output.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        let out = String(decoding: outData, as: UTF8.self)
        if p.terminationStatus != 0 {
            let err = String(decoding: errData, as: UTF8.self)
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("Warning: Permanently added") }
            if err.contains(where: { $0.contains("Permission denied (") }) {
                throw SFTPError(message: "Login failed. Check the user name and password (Edit Server…), or your SSH key.")
            }
            if let line = err.first(where: { $0.contains("Could not resolve hostname") || $0.contains("Connection refused") || $0.contains("timed out") || $0.contains("Host key verification failed") }) {
                throw SFTPError(message: line)
            }
            throw SFTPError(message: err.last ?? "sftp failed (exit \(p.terminationStatus))")
        }
        return out.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix("sftp> ") }
            .joined(separator: "\n")
    }

    static func home(_ url: URL) throws -> String {
        let out = try run(url, ["pwd"])
        for line in out.split(separator: "\n") where line.hasPrefix("Remote working directory: ") {
            return String(line.dropFirst("Remote working directory: ".count))
        }
        return "/"
    }

    // MARK: Listing

    private static let lineRegex = try! NSRegularExpression(
        pattern: #"^([-dlbcpsD])[-rwxsStT]{9}\S*\s+\S+\s+\S+\s+\S+\s+(\d+)\s+([A-Z][a-z]{2})\s+(\d{1,2})\s+(\d{1,2}:\d{2}|\d{4}) (.*)$"#)
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    static func list(_ dir: URL) throws -> [FileItem] {
        let out = try run(dir, ["cd \(quote(dir.path))", "ls -lan"])
        return parse(out, dir: dir)
    }

    static func parse(_ out: String, dir: URL) -> [FileItem] {
        let cal = Calendar.current
        let now = Date()
        let thisYear = cal.component(.year, from: now)
        var items: [FileItem] = []
        for raw in out.split(separator: "\n") {
            let line = String(raw)
            let ns = line as NSString
            guard let m = lineRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { continue }
            func g(_ i: Int) -> String { ns.substring(with: m.range(at: i)) }
            let name = g(6)
            if name == "." || name == ".." || name.isEmpty { continue }
            let type = g(1)
            var comps = DateComponents()
            comps.month = (months.firstIndex(of: g(3)) ?? 0) + 1
            comps.day = Int(g(4))
            let t = g(5)
            if t.contains(":") {
                let hm = t.split(separator: ":")
                comps.hour = Int(hm[0]); comps.minute = Int(hm[1])
                comps.year = thisYear
                // "ls" omits the year for the last ~6 months; a date in the future means last year.
                if let d = cal.date(from: comps), d > now.addingTimeInterval(86400) { comps.year = thisYear - 1 }
            } else {
                comps.year = Int(t)
            }
            let isDir = type == "d"
            let isLink = type == "l"
            let url = dir.appendingPathComponent(name, isDirectory: isDir)
            items.append(FileItem(remote: url.normalized, name: name, isDir: isDir, isSymlink: isLink,
                                  size: isDir ? -1 : Int64(g(2)) ?? 0, modified: cal.date(from: comps) ?? .distantPast))
        }
        return items
    }

    static func isDirectory(_ url: URL) -> Bool {
        (try? run(url, ["cd \(quote(url.path))"])) != nil
    }

    // MARK: Transfers and changes

    static func download(_ remote: URL, to local: URL) throws {
        try run(remote, ["get -pR \(quote(remote.path)) \(quote(local.path))"])
    }

    static func upload(_ local: URL, to remote: URL) throws {
        try run(remote, ["put -pR \(quote(local.path)) \(quote(remote.path))"])
    }

    static func mkdir(_ url: URL) throws { try run(url, ["mkdir \(quote(url.path))"]) }

    static func rename(_ from: URL, to: URL) throws {
        try run(from, ["rename \(quote(from.path)) \(quote(to.path))"])
    }

    /// Deletes permanently (sftp has no trash and no recursive rm, so walk the tree first).
    static func remove(_ url: URL, isDir: Bool) throws {
        var commands: [String] = []
        func walk(_ u: URL) throws {
            for child in try list(u) {
                if child.isDir { try walk(child.url) } else { commands.append("rm \(quote(child.url.path))") }
            }
            commands.append("rmdir \(quote(u.path))")
        }
        if isDir { try walk(url) } else { commands.append("rm \(quote(url.path))") }
        try run(url, commands)
    }

    /// Where remote files are downloaded to for opening.
    static func cacheFolder(for url: URL) -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("Kinder", isDirectory: true)
            .appendingPathComponent((url.host ?? "remote") + url.deletingLastPathComponent().path, isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }
}

// MARK: - Keychain

enum Keychain {
    // Kept from the app's earlier name (Explorer) so saved passwords stay readable.
    private static let service = "explorer.sftp"

    static func password(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func setPassword(_ password: String, account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard !password.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(password.utf8)
        add[kSecAttrLabel as String] = "Kinder SFTP (\(account))"
        SecItemAdd(add as CFDictionary, nil)
    }
}

// MARK: - Entry point

@main
enum Entry {
    static func main() {
        // ssh runs this binary as SSH_ASKPASS: print the saved password and exit.
        if let account = ProcessInfo.processInfo.environment[SFTP.askpassEnv] {
            let prompt = CommandLine.arguments.dropFirst().joined(separator: " ").lowercased()
            // Answer password prompts only, never host-key or passphrase questions.
            guard prompt.contains("password"), let pw = Keychain.password(account: account) else { exit(1) }
            print(pw)
            exit(0)
        }
        Migration.fromExplorer()
        KinderApp.main()
    }
}
