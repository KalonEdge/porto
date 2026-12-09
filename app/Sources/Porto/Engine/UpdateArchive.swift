import Compression
import CryptoKit
import Darwin
import Foundation

/// Reading a downloaded update: its SHA-256, and its unpacking.
///
/// The zip is not trusted until the app inside passes the signature check, and
/// that check needs it unpacked. So Porto unpacks it itself, entry by entry,
/// and decides where every byte goes: only inside one Porto.app in a new, empty
/// folder, never through a link, and never more than the limits allow. The
/// tree that results is walked once more before anything else looks at it.
enum UpdateArchive {
    struct Limits: Sendable {
        var entries = 20_000
        var bytes: Int64 = 512 << 20
        /// A link's target is a path, not a file.
        var linkLength = 1024
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Unpacking

    /// Unpacks `zip` into `root`, which must not exist yet. Everything in the
    /// zip has to sit inside `<root>/<app>`; a `__MACOSX` folder is ignored.
    /// Throws `UpdateError.unsafeArchive` for anything else, and the caller
    /// removes `root`.
    static func unpack(_ zip: URL, into root: URL, app: String = UpdateSource.appName, limits: Limits = Limits()) throws {
        do {
            let data = try Data(contentsOf: zip, options: .mappedIfSafe)
            let entries = try directory(of: data, limits: limits)
            guard mkdir(root.path, 0o700) == 0 else { throw Unsafe.because("the folder to unpack into is already there") }
            var links: [(path: String, target: String)] = []
            var found = false
            for entry in entries {
                guard let parts = components(of: entry.name) else { throw Unsafe.because("an entry with an unsafe name") }
                if parts[0] == "__MACOSX" { continue }
                guard parts[0] == app else { throw Unsafe.because("an entry outside \(app)") }
                found = true
                let path = root.path + "/" + parts.joined(separator: "/")
                switch entry.kind {
                case .folder:
                    try makeFolders(parts, under: root.path)
                case .link:
                    let target = String(decoding: try contents(of: entry, in: data, atMost: limits.linkLength), as: UTF8.self)
                    guard linkStaysInside(target: target, at: parts) else { throw Unsafe.because("a link that leaves \(app)") }
                    try makeFolders(Array(parts.dropLast()), under: root.path)
                    links.append((path, target))
                case .file:
                    try makeFolders(Array(parts.dropLast()), under: root.path)
                    // New, and never through a link: nothing in this tree is a link yet.
                    let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, entry.permissions)
                    guard fd >= 0 else { throw Unsafe.because("an entry that is there twice") }
                    defer { close(fd) }
                    try extract(entry, from: data) { chunk in
                        var done = 0
                        while done < chunk.count {
                            let wrote = write(fd, chunk.baseAddress! + done, chunk.count - done)
                            guard wrote > 0 else { throw Unsafe.because("the disk refused a write") }
                            done += wrote
                        }
                    }
                }
            }
            guard found else { throw Unsafe.because("no \(app) in it") }
            // Links last, so no file was ever written through one.
            for link in links {
                guard symlink(link.target, link.path) == 0 else { throw Unsafe.because("a link over something else") }
            }
            try checkTree(root, app: app, limits: limits)
        } catch {
            NSLog("Porto update: the archive was refused: %@", (error as? Unsafe)?.reason ?? "\(error)")
            throw UpdateError.unsafeArchive
        }
    }

    /// Walks an unpacked update without following anything: one real folder
    /// named `app`, made of plain files, folders and links that stay inside it,
    /// within the limits. Run on a fresh unpack and again on one kept from before.
    static func checkTree(_ root: URL, app: String = UpdateSource.appName, limits: Limits = Limits()) throws {
        do {
            let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
            guard names == [app] else { throw Unsafe.because("something beside \(app)") }
        } catch {
            throw UpdateError.unsafeArchive
        }
        try checkApp(root.appendingPathComponent(app, isDirectory: true), limits: limits)
    }

    /// The same walk for one app folder, wherever it is.
    static func checkApp(_ app: URL, limits: Limits = Limits()) throws {
        do {
            var count = 0
            var bytes: Int64 = 0
            try walk(app.path, parts: [app.lastPathComponent], count: &count, bytes: &bytes, limits: limits, isTop: true)
        } catch {
            throw UpdateError.unsafeArchive
        }
    }

    private static func walk(_ path: String, parts: [String], count: inout Int, bytes: inout Int64, limits: Limits, isTop: Bool) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw Unsafe.because("an entry that can't be read") }
        count += 1
        guard count <= limits.entries else { throw Unsafe.because("too many entries") }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            for name in try FileManager.default.contentsOfDirectory(atPath: path) {
                try walk(path + "/" + name, parts: parts + [name], count: &count, bytes: &bytes, limits: limits, isTop: false)
            }
        case S_IFREG:
            guard !isTop, info.st_mode & (S_ISUID | S_ISGID) == 0 else { throw Unsafe.because("a file with special rights") }
            bytes += Int64(info.st_size)
            guard bytes <= limits.bytes else { throw Unsafe.because("too large") }
        case S_IFLNK:
            var buffer = [CChar](repeating: 0, count: limits.linkLength + 1)
            let length = readlink(path, &buffer, limits.linkLength + 1)
            guard !isTop, length > 0, length <= limits.linkLength,
                  linkStaysInside(target: String(decoding: buffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self), at: parts)
            else { throw Unsafe.because("a link that leaves the app") }
        default:
            throw Unsafe.because("something that is not a file, folder or link")
        }
    }

    /// The parts of an entry's name, when every one of them is an ordinary
    /// name: no absolute path, no "..", no ".", no empty part, no backslash.
    static func components(of name: String) -> [String]? {
        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\"), !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
        var parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.last == "" { parts.removeLast() }
        guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        return parts
    }

    /// Whether a link at `parts` (the app's folder first) that points at
    /// `target` can only ever lead inside the app: relative, and never
    /// climbing above the app's folder at any step.
    static func linkStaysInside(target: String, at parts: [String]) -> Bool {
        guard !target.isEmpty, !target.hasPrefix("/"), !target.utf8.contains(0), parts.count >= 2 else { return false }
        var depth = parts.count - 1
        for step in target.split(separator: "/", omittingEmptySubsequences: true) where step != "." {
            depth += step == ".." ? -1 : 1
            if depth < 1 { return false }
        }
        return true
    }

    private static func makeFolders(_ parts: [String], under root: String) throws {
        var path = root
        for part in parts {
            path += "/" + part
            if mkdir(path, 0o755) == 0 { continue }
            var info = stat()
            guard errno == EEXIST, lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw Unsafe.because("a folder over something else") }
        }
    }

    // MARK: - The zip

    private struct Unsafe: Error {
        let reason: String
        static func because(_ reason: String) -> Unsafe { Unsafe(reason: reason) }
    }

    private struct Entry {
        enum Kind { case file, folder, link }
        let name: String
        let kind: Kind
        let permissions: mode_t
        let method: Int
        let packed: Int
        let size: Int
        let header: Int
    }

    private static func u16(_ data: Data, _ at: Int) throws -> Int {
        guard at >= 0, at + 2 <= data.count else { throw Unsafe.because("cut short") }
        return Int(data[data.startIndex + at]) | Int(data[data.startIndex + at + 1]) << 8
    }

    private static func u32(_ data: Data, _ at: Int) throws -> Int {
        try u16(data, at) | u16(data, at + 2) << 16
    }

    /// The zip's own list of what it holds, read from its end. Refuses what
    /// Porto's releases never are: encrypted, split, zip64, or packed with
    /// anything but deflate.
    private static func directory(of data: Data, limits: Limits) throws -> [Entry] {
        let fixed = 22
        guard data.count >= fixed else { throw Unsafe.because("not a zip") }
        var end = data.count - fixed
        let lowest = max(0, data.count - fixed - 0xFFFF)
        while true {
            if try u32(data, end) == 0x0605_4B50, try u16(data, end + 20) == data.count - end - fixed { break }
            guard end > lowest else { throw Unsafe.because("not a zip") }
            end -= 1
        }
        let count = try u16(data, end + 10)
        let length = try u32(data, end + 12)
        var at = try u32(data, end + 16)
        guard try u16(data, end + 4) == 0, try u16(data, end + 6) == 0, try u16(data, end + 8) == count,
              count != 0xFFFF, at != 0xFFFF_FFFF, at + length <= end else { throw Unsafe.because("a kind of zip Porto doesn't read") }
        guard count > 0, count <= limits.entries else { throw Unsafe.because("too many entries") }

        var entries: [Entry] = []
        var total: Int64 = 0
        for _ in 0..<count {
            guard try u32(data, at) == 0x0201_4B50 else { throw Unsafe.because("a broken list") }
            let flags = try u16(data, at + 8), method = try u16(data, at + 10)
            let packed = try u32(data, at + 20), size = try u32(data, at + 24)
            let nameLength = try u16(data, at + 28), extra = try u16(data, at + 30), comment = try u16(data, at + 32)
            let attributes = try u32(data, at + 38), header = try u32(data, at + 42)
            guard flags & 1 == 0, method == 0 || method == 8, packed != 0xFFFF_FFFF, size != 0xFFFF_FFFF, header != 0xFFFF_FFFF,
                  at + 46 + nameLength <= end else { throw Unsafe.because("an entry Porto doesn't read") }
            let raw = data.subdata(in: data.startIndex + at + 46..<data.startIndex + at + 46 + nameLength)
            guard let name = String(data: raw, encoding: .utf8) else { throw Unsafe.because("a name that isn't text") }

            // Unix made it: the file's type and rights are in the top half.
            let madeOnUnix = try u16(data, at + 4) >> 8 == 3
            let mode = madeOnUnix ? mode_t(truncatingIfNeeded: attributes >> 16) : 0
            let kind: Entry.Kind
            switch mode & S_IFMT {
            case S_IFLNK: kind = .link
            case S_IFDIR: kind = .folder
            case S_IFREG, 0: kind = name.hasSuffix("/") ? .folder : .file
            default: throw Unsafe.because("something that is not a file, folder or link")
            }
            if kind == .folder, size != 0 { throw Unsafe.because("a folder with contents") }
            // The owner can always read and write; nobody else can write; never setuid.
            let permissions: mode_t = mode & 0o777 == 0 ? 0o644 : (mode & 0o755) | 0o600
            total += Int64(size)
            guard total <= limits.bytes else { throw Unsafe.because("too large") }
            entries.append(Entry(name: name, kind: kind, permissions: permissions, method: method, packed: packed, size: size, header: header))
            at += 46 + nameLength + extra + comment
        }
        return entries
    }

    private static func contents(of entry: Entry, in data: Data, atMost limit: Int) throws -> Data {
        guard entry.size <= limit else { throw Unsafe.because("a link that is too long") }
        var out = Data()
        try extract(entry, from: data) { out.append(contentsOf: $0) }
        return out
    }

    /// Hands the entry's bytes to `sink`, exactly as many as the zip said it
    /// holds: one more or one fewer and the zip is lying.
    private static func extract(_ entry: Entry, from data: Data, to sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard try u32(data, entry.header) == 0x0403_4B50 else { throw Unsafe.because("a broken entry") }
        let start = try entry.header + 30 + u16(data, entry.header + 26) + u16(data, entry.header + 28)
        guard start + entry.packed <= data.count else { throw Unsafe.because("cut short") }
        try data.withUnsafeBytes { (all: UnsafeRawBufferPointer) in
            let packed = UnsafeRawBufferPointer(rebasing: all[start..<start + entry.packed])
            if entry.method == 0 {
                guard entry.packed == entry.size else { throw Unsafe.because("a size that doesn't add up") }
                if !packed.isEmpty { try sink(packed) }
                return
            }
            guard entry.packed > 0 else {
                guard entry.size == 0 else { throw Unsafe.because("a size that doesn't add up") }
                return
            }
            let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
            defer { stream.deallocate() }
            guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw Unsafe.because("the unpacker didn't start")
            }
            defer { compression_stream_destroy(stream) }
            let room = 64 << 10
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: room)
            defer { buffer.deallocate() }
            stream.pointee.src_ptr = packed.bindMemory(to: UInt8.self).baseAddress!
            stream.pointee.src_size = packed.count
            var produced = 0
            while true {
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = room
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let made = room - stream.pointee.dst_size
                produced += made
                guard status != COMPRESSION_STATUS_ERROR, produced <= entry.size else { throw Unsafe.because("more than it said") }
                if made > 0 { try sink(UnsafeRawBufferPointer(start: buffer, count: made)) }
                if status == COMPRESSION_STATUS_END { break }
                guard made > 0 else { throw Unsafe.because("cut short") }
            }
            guard produced == entry.size else { throw Unsafe.because("less than it said") }
        }
    }
}
