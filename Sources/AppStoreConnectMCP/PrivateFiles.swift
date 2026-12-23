import Darwin
import Foundation

/// Write private artifacts through checked directory descriptors.
enum PrivateFiles {
    static let unsafe = ServerError("unsafePath", "Use a contained, canonical private directory.")
    /// Return an open descriptor to an existing, canonical directory.
    static func openDirectory(_ path: String) throws -> Int32 {
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw unsafe }
        var before = stat()
        var after = stat()
        guard RepositoryFiles.canonical(path)?.utf8.elementsEqual(path.utf8) == true,
            fstat(descriptor, &before) == 0, lstat(path, &after) == 0, before.st_dev == after.st_dev,
            before.st_ino == after.st_ino
        else {
            close(descriptor)
            throw unsafe
        }
        return descriptor
    }
    /// Revalidate the parent and create an exclusive, synchronized file with no symlink traversal.
    static func write(_ data: Data, directory: String, name: String, replace: Bool = false) throws {
        guard RepositoryFiles.safe(name), !name.contains("/") else { throw unsafe }
        let parent = try openDirectory(directory)
        defer { close(parent) }
        let temporary = replace ? UUID().uuidString + ".tmp" : name
        let descriptor = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw unsafe }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var committed = false
        defer {
            try? handle.close()
            if !committed { unlinkat(parent, temporary, 0) }
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        if replace && renameat(parent, temporary, parent, name) != 0 { throw unsafe }
        committed = true
        guard fsync(parent) == 0 else { throw unsafe }
    }
    /// Create an isolated directory and refuse to reuse export destinations.
    static func directory(_ path: String, fresh: Bool = false) throws {
        let parent = try openDirectory((path as NSString).deletingLastPathComponent)
        defer { close(parent) }
        let name = (path as NSString).lastPathComponent
        guard RepositoryFiles.safe(name) else { throw unsafe }
        if mkdirat(parent, name, 0o700) != 0 {
            if fresh {
                throw ServerError("exportExists", "Export requires a new directory; existing data was not overwritten.")
            }
            guard errno == EEXIST else { throw unsafe }
        }
        let descriptor = try openDirectory(path)
        defer { close(descriptor) }
        guard fchmod(descriptor, 0o700) == 0 else { throw unsafe }
    }
    /// Resolve an absolute destination and check its existing parent against the configured roots.
    static func destination(_ path: String, roots: [String], canonical: Bool = false) throws -> String {
        let requested = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard path.hasPrefix("/"), !path.utf8.contains(0), RepositoryFiles.safe(name),
            let parent = RepositoryFiles.canonical(requested), !canonical || parent.utf8.elementsEqual(requested.utf8),
            roots.contains(where: { RepositoryFiles.contains($0, parent) })
        else { throw unsafe }
        return parent + "/" + name
    }
}
