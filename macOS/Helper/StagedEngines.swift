// Originally part of Passthrough macOS/Helper/Shell.swift (Apache-2.0).
// Modified for Topspot: use an isolated, checked root-only staging directory and exact helper identity.
import Foundation
import Security

/// Where the bundled engines live: next to the helper inside Passthrough.app.
enum BundledEngines {
    static var directory: URL {
        Bundle.main.executableURL?.deletingLastPathComponent() ?? URL(fileURLWithPath: "/nonexistent")
    }
    static var wireguardGo: URL { directory.appendingPathComponent("wireguard-go") }
    static var openvpn: URL { directory.appendingPathComponent("openvpn") }

    /// Runtime state the engines need (config files, status files). Root only.
    #if TOPSPOT_PASSTHROUGH_HELPER
    static let stateDirectory = "/private/var/run/topspot-routing"
    #else
    static let stateDirectory = "/var/run/passthrough"
    #endif

    #if TOPSPOT_PASSTHROUGH_HELPER
    static func privateStageMetadata(_ info: stat, directory: Bool) -> Bool {
        info.st_uid == 0 && info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG) &&
        info.st_mode & 0o7777 == 0o700 && (directory || info.st_nlink == 1)
    }
    private static func prepareOwnedDirectory(_ path: String) throws {
        guard mkdir(path, 0o700) == 0 || errno == EEXIST else { throw EngineFileError.notAFile(path) }
        var info = stat()
        guard lstat(path, &info) == 0, privateStageMetadata(info, directory: true)
        else { throw EngineFileError.notAFile(path) }
    }
    #endif
    static func prepareStateDirectory() throws {
        #if TOPSPOT_PASSTHROUGH_HELPER
        // The parent is system-owned. Never chmod or follow a planted link.
        try prepareOwnedDirectory(stateDirectory)
        #else
        try FileManager.default.createDirectory(atPath: stateDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stateDirectory)
        #endif
    }

    /// Where staged engines are executed from; root only.
    static var binDirectory: String { stateDirectory + "/bin" }

    /// The app bundle lives in a user-writable place and this helper runs as
    /// root, so an engine is never executed from the bundle. Its bytes are
    /// copied into a new file in the root-only state directory, the *copy* is
    /// verified (strictly, and by identifier as well as Team ID) and the copy
    /// is what gets executed, so nothing can be swapped between check and exec.
    ///
    /// Only the bytes are copied, through descriptors: the source is opened
    /// without following a final symlink and must be a regular file, and the
    /// copy is created exclusively (never through a link). A file manager copy
    /// would copy a symlink planted in the bundle as a symlink, and the chmod,
    /// the signature check and the exec would all have followed it to a file
    /// its planter can swap at any moment.
    static func stagedEngine(_ url: URL, identifier: String? = nil) throws -> URL {
        let name = url.lastPathComponent
        let source = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else {
            throw errno == ENOENT ? EngineFileError.missing(name) : EngineFileError.notAFile(name)
        }
        defer { close(source) }
        var info = stat()
        guard fstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw EngineFileError.notAFile(name) }

        try prepareStateDirectory()
        #if TOPSPOT_PASSTHROUGH_HELPER
        try prepareOwnedDirectory(binDirectory)
        #else
        try FileManager.default.createDirectory(atPath: binDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var dir = stat()
        guard lstat(binDirectory, &dir) == 0, dir.st_mode & S_IFMT == S_IFDIR, dir.st_uid == 0 else { throw EngineFileError.notAFile(binDirectory) }
        #endif
        let staged = binDirectory + "/" + name
        // Whatever is there (an old copy, or anything else) goes; a running
        // engine keeps its own inode.
        #if TOPSPOT_PASSTHROUGH_HELPER
        // Never recursively remove a non-file collision, symlink or other
        // unexpected object, even from our private directory.
        var old = stat()
        if lstat(staged, &old) == 0 {
            guard privateStageMetadata(old, directory: false), unlink(staged) == 0
            else { throw EngineFileError.notAFile(name) }
        } else if errno != ENOENT { throw EngineFileError.notAFile(name) }
        #else
        if unlink(staged) != 0, errno != ENOENT { try? FileManager.default.removeItem(atPath: staged) }
        #endif
        let copy = open(staged, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o700)
        guard copy >= 0 else { throw EngineFileError.copyFailed(name, errno) }
        do {
            defer { close(copy) }
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                let n = read(source, &buffer, buffer.count)
                if n < 0, errno == EINTR { continue }
                guard n >= 0 else { throw EngineFileError.copyFailed(name, errno) }
                if n == 0 { break }
                var written = 0
                while written < n {
                    let w = buffer[written..<n].withUnsafeBytes { write(copy, $0.baseAddress, $0.count) }
                    if w < 0, errno == EINTR { continue }
                    guard w > 0 else { throw EngineFileError.copyFailed(name, errno) }
                    written += w
                }
            }
            // The umask may have narrowed the mode; owner root whatever the directory's group.
            guard fchown(copy, 0, 0) == 0, fchmod(copy, 0o700) == 0, fsync(copy) == 0 else { throw EngineFileError.copyFailed(name, errno) }
        } catch {
            unlink(staged)
            throw error
        }
        let stagedURL = URL(fileURLWithPath: staged)
        try requireIntactCopy(stagedURL)
        try verifySignature(of: stagedURL, identifier: identifier ?? name)
        return stagedURL
    }

    /// The staged copy is still what `stagedEngine` made: a regular file (not
    /// a link), owned by root, mode 0700, with no other name. Checked before
    /// it is verified and again right before every exec, a cached copy
    /// included.
    static func isIntactCopy(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == 0
            && info.st_mode & 0o7777 == 0o700 && info.st_nlink == 1
            && (url.path as NSString).deletingLastPathComponent == binDirectory
    }

    static func requireIntactCopy(_ url: URL) throws {
        guard isIntactCopy(url) else { throw EngineFileError.notAFile(url.path) }
    }

    /// The environment an engine starts with: a fixed PATH and only `extra`,
    /// never the helper's own. The bundled openvpn links OpenSSL statically
    /// with OPENSSLDIR in Homebrew's prefix (user-writable): without these,
    /// a root openvpn would read an openssl.cnf, and load providers and
    /// engines, from there.
    static func environment(_ extra: [String: String] = [:]) -> [String: String] {
        let nowhere = "/var/empty/passthrough-none"   // /var/empty is root's and stays empty
        return [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "OPENSSL_CONF": "/dev/null",
            "OPENSSL_MODULES": nowhere,
            "OPENSSL_ENGINES": nowhere,
            "SSL_CERT_FILE": nowhere,
            "SSL_CERT_DIR": nowhere,
        ].merging(extra) { _, new in new }
    }

    /// `identifier`: the signing identifier the file must carry.
    static func verifySignature(of url: URL, identifier: String) throws {
        #if !TOPSPOT_PASSTHROUGH_HELPER
        guard let team = CodeSigning.ownTeamIdentifier() else { throw EngineFileError.unsigned(url.lastPathComponent) }
        #endif
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess, let staticCode else {
            throw EngineFileError.unsigned(url.lastPathComponent)
        }
        var requirement: SecRequirement?
        #if TOPSPOT_PASSTHROUGH_HELPER
        guard let exact = RouteIdentity.requirement(for: identifier) else { throw EngineFileError.unsigned(url.lastPathComponent) }
        let text = exact as CFString
        #else
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(identifier)\"" as CFString
        #endif
        guard SecRequirementCreateWithString(text, [], &requirement) == errSecSuccess, let requirement else {
            throw EngineFileError.unsigned(url.lastPathComponent)
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(staticCode, flags, requirement) == errSecSuccess else {
            throw EngineFileError.unsigned(url.lastPathComponent)
        }
    }

    enum EngineFileError: LocalizedError {
        case missing(String)
        case unsigned(String)
        case notAFile(String)
        case copyFailed(String, Int32)
        var errorDescription: String? {
            switch self {
            case .missing(let name): return "The \(name) engine is not bundled with this build. Run scripts/build-vpn-engines.sh and rebuild."
            case .unsigned(let name): return "The \(name) engine is not signed by this app's team; refusing to run it as root."
            case .notAFile(let name): return "\(name) is not a plain file (a link, or changed after it was copied); refusing to run it as root."
            case .copyFailed(let name, let e): return "Could not copy the \(name) engine: \(String(cString: strerror(e)))"
            }
        }
    }
}
