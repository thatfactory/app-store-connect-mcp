import CryptoKit
import Darwin
import Foundation

/// A per-request inventory with shared byte and directory budgets.
final class RepositoryFiles {
    let root: String
    private(set) var hashes: Payload = [:]
    private var bytes = 0
    private var count = 0
    private var remaining = 2000
    /// Resolve the selected directory before checking its membership.
    init(_ path: String, _ roots: [String]) throws {
        guard path.hasPrefix("/") else { throw ServerError("unsafeRoot", "AppStore root must be absolute.") }
        guard let actual = Self.canonical(path) else {
            throw ServerError("unsafeRoot", "AppStore root does not exist.")
        }
        guard Self.directory(actual), roots.contains(where: { Self.contains($0, actual) }) else {
            throw ServerError("unsafeRoot", "AppStore root is outside approved directories.")
        }
        root = actual
    }
    /// Match path component boundaries by bytes, even on a case-sensitive filesystem.
    static func contains(_ parent: String, _ path: String) -> Bool {
        path.utf8.elementsEqual(parent.utf8) || path.utf8.starts(with: (parent == "/" ? "/" : parent + "/").utf8)
    }
    /// Reject absolute, traversal, empty or platform-ambiguous components.
    static func safe(_ path: String) -> Bool {
        !path.isEmpty && !path.contains("\\") && !path.contains(":") && !path.utf8.contains(0)
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !["", ".", ".."].contains(String($0))
            }
    }
    /// Resolve all links, requiring a currently existing object.
    static func canonical(_ path: String) -> String? {
        guard !path.utf8.contains(0), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingCString: resolved)
    }
    /// Check the final component without following a replacement symlink.
    static func directory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }
    /// Validate a resolved file descriptor and detect modification while reading.
    func read(_ path: String, required: Bool = false, limit: Int = 1_048_576) throws -> Data? {
        try Task.checkCancellation()
        let unsafe = ServerError("unsafePath", "Use a contained regular file.")
        guard Self.safe(path) else { throw unsafe }
        let requested = root + "/" + path
        guard let actual = Self.canonical(requested) else {
            if errno == ENOENT && !required { return nil }
            throw ServerError("missingFile", "Required local file is unavailable.")
        }
        guard Self.contains(root, actual) else { throw unsafe }
        let descriptor = open(actual, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw unsafe }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        var current = stat()
        var after = stat()
        guard fstat(descriptor, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG,
            let checked = Self.canonical(requested), Self.contains(root, checked), lstat(checked, &current) == 0,
            before.st_dev == current.st_dev, before.st_ino == current.st_ino
        else { throw unsafe }
        count += 1
        guard before.st_size >= 0, before.st_size <= limit, count <= 2000, bytes + Int(before.st_size) <= 67_108_864
        else { throw ServerError("inputLimit", "Repository input exceeds local file/byte limits.") }
        bytes += Int(before.st_size)
        let data = try handle.read(upToCount: Int(before.st_size) + 1) ?? Data()
        guard data.count == before.st_size, fstat(descriptor, &after) == 0, before.st_size == after.st_size,
            before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
            before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec
        else { throw ServerError("inputChanged", "File changed during inspection.") }
        hashes[path] = Payload(data.sha256)
        return data
    }
    /// Bound enumeration across all selections in this validation.
    func directories(_ path: String) throws -> [String] {
        let unsafe = ServerError("unsafePath", "Directory escapes the approved root.")
        guard Self.safe(path) else { throw unsafe }
        guard let actual = Self.canonical(root + "/" + path) else {
            if errno == ENOENT { return [] }
            throw unsafe
        }
        guard Self.contains(root, actual), let directory = opendir(actual) else { throw unsafe }
        defer { closedir(directory) }
        var names: [String] = []
        while let pointer = readdir(directory) {
            try Task.checkCancellation()
            var entry = pointer.pointee
            let name = withUnsafeBytes(of: &entry.d_name) {
                String(decoding: $0.prefix(Int(entry.d_namlen)), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            remaining -= 1
            guard remaining >= 0 else { throw ServerError("inputLimit", "Directory entry limit exceeded.") }
            if entry.d_type == DT_DIR || entry.d_type == DT_LNK { names.append(name) }
        }
        return names.sorted()
    }
}

extension Data {
    var sha256: String { Data(SHA256.hash(data: self)).hex }
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
