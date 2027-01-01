import Foundation

private func components(_ bytes: Data) -> [Data] {
    bytes.split(separator: 0x2f).map { Data($0) }
}

extension Archive {
    public static func memberComponents(_ path: String) throws -> [Data] {
        let bytes = Data(path.utf8)
        let parts = components(bytes).filter { $0 != Data([0x2e]) }
        guard !bytes.isEmpty, bytes.first != 0x2f, !bytes.contains(0), !bytes.contains(0x5c),
              parts.first?.contains(0x3a) != true, !parts.contains(Data([0x2e, 0x2e])) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return parts
    }

    public func extractAll(to directory: URL, bufferSize: Int = defaultReadChunkSize, skipCRC32: Bool = false,
                           useZlib: Bool = true, allowUncontainedSymlinks: Bool = false, progress: Progress? = nil,
                           policy: ArchiveImportPolicy? = nil, limits: ArchiveMetadataLimits = .init(),
                           availableCapacity: (() -> Int64?)? = nil, password: String? = nil,
                           checkpoint: (() throws -> Void)? = nil, didPreflight: (() -> Void)? = nil,
                           didExtract: (() -> Void)? = nil) throws {
        guard bufferSize > 0 else { throw ArchiveError.invalidBufferSize }
        var total: Int64 = 0
        var declaredBytes: UInt64 = 0
        let unit = ArchiveImportPolicy.allocationUnit(at: directory)
        let capacity = availableCapacity ?? { ArchiveImportPolicy.availableBytes(at: directory) }
        var budget: ArchiveImportPolicy.SpaceBudget?
        guard limits.entries >= 0, totalNumberOfEntriesInCentralDirectory <= UInt64(limits.entries) else {
            throw ArchiveAdmissionError.limit("entry count")
        }
        func name(_ entry: Entry) throws -> [Data] {
            try Self.memberComponents(pathEncoding.map { entry.path(using: $0) } ?? entry.path)
        }
        func visit(_ entries: [Entry]? = nil, _ body: (Entry) throws -> Void) throws {
            func checked(_ entry: Entry) throws {
                if password != nil { try entry.validatePasswordExtraction() }
                try body(entry)
            }
            if let entries { try entries.forEach(checked) }
            else { try forEachEntry(includingEncrypted: password != nil, checked) }
        }
        var entries: [Entry]? = []
        do {
            struct Edge: Hashable { let parent: Int; let component: Data }
            var prefixes = [Edge: Int](), explicit = Set<Int>(), nameBytes = 0, allocation: UInt64 = 0
            let metadataLimit: UInt64 = 8 << 20
            // Central records cover names, extras and comments; local headers retain separate copies.
            var retained = sizeOfCentralDirectory
            try visit { entry in
                try checkpoint?()
                let path = pathEncoding.map { entry.path(using: $0) } ?? entry.path
                let count = path.utf8.count
                guard count <= limits.pathBytes, limits.nameBytes >= nameBytes, count <= limits.nameBytes - nameBytes else {
                    throw ArchiveAdmissionError.limit("member name bytes")
                }
                nameBytes += count
                guard path.utf8.split(separator: 47).count <= limits.components else { throw ArchiveAdmissionError.limit("path depth") }
                let parts = try Self.memberComponents(path)
                guard !parts.isEmpty || entry.type == .directory else { throw ArchiveError.invalidEntryPath }
                try entry.validateExtraction()
                let (bytes, wraps) = declaredBytes.addingReportingOverflow(entry.uncompressedSize)
                guard !wraps, bytes <= UInt64(Int64.max) else { throw ArchiveError.invalidEntrySize }
                try policy?.checkExpanded(bytes)
                declaredBytes = bytes
                var parent = 0
                for component in parts {
                    let edge = Edge(parent: parent, component: component)
                    if let id = prefixes[edge] { parent = id } else {
                        guard prefixes.count < limits.nodes else { throw ArchiveAdmissionError.limit("filesystem nodes") }
                        parent = prefixes.count + 1
                        prefixes[edge] = parent
                    }
                }
                guard explicit.insert(parent).inserted else { throw CocoaError(.fileWriteFileExists) }
                let (sum, overflow) = total.addingReportingOverflow(totalUnitCountForReading(entry))
                guard !overflow else { throw ArchiveError.invalidEntrySize }
                total = sum
                let rounded = try ArchiveImportPolicy.allocatedBytes(entry.uncompressedSize, unit: unit)
                let (next, exceeds) = allocation.addingReportingOverflow(rounded)
                guard !exceeds else { throw ArchiveError.invalidEntrySize }
                allocation = next
                if entries != nil {
                    let local = entry.localFileHeader
                    retained += UInt64(MemoryLayout<Entry>.stride) + UInt64(local.fileNameLength) + UInt64(local.extraFieldLength)
                    if retained <= metadataLimit { entries?.append(entry) }
                    else { entries = nil }
                }
            }
            let required = try ArchiveImportPolicy.allocatedBytes(allocation, nodes: UInt64(prefixes.count), unit: unit)
            budget = try policy.map {
                try ArchiveImportPolicy.SpaceBudget(policy: $0, unit: unit, requiredBytes: required, availableCapacity: capacity)
            }
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let root = try ExtractionRoot(directory, limits: limits, checkNodeSpace: { try budget?.chargeNode() })
        let slice = ArchiveImportPolicy.SpaceBudget.sliceBytes / unit * unit
        let chunkSize = policy == nil ? bufferSize : Swift.min(bufferSize, Int(slice))
        progress?.totalUnitCount = total
        didPreflight?()
        var remainingBytes = declaredBytes
        try visit(entries) { entry in
            let child = progress.map { parent in
                let child = makeProgressForReading(entry)
                parent.addChild(child, withPendingUnitCount: child.totalUnitCount)
                return child
            }
            var remainingEntry = entry.uncompressedSize
            let checksum = try root.write(entry, parts: name(entry), archive: self, bufferSize: chunkSize,
                skipCRC32: skipCRC32, useZlib: useZlib, allowExternal: allowUncontainedSymlinks, progress: child, checkpoint: checkpoint,
                password: password) { count in
                    guard UInt64(count) <= remainingEntry, UInt64(count) <= remainingBytes else { throw ArchiveError.invalidEntrySize }
                    try budget?.chargeData(UInt64(count), at: entry.uncompressedSize - remainingEntry)
                    remainingEntry -= UInt64(count)
                    remainingBytes -= UInt64(count)
                }
            guard remainingEntry == 0 else { throw ArchiveError.invalidEntrySize }
            guard skipCRC32 || checksum == entry.checksum else { throw ArchiveError.invalidCRC32 }
            didExtract?()
        }
        guard remainingBytes == 0 else { throw ArchiveError.invalidEntrySize }
        try root.validateLinks(allowExternal: allowUncontainedSymlinks)
        try budget?.verifyReserve()
    }

    /// Links must still resolve when this directory alone moves to another parent.
    public static func validateRelocatableDirectory(_ directory: URL) throws {
        try ExtractionRoot(directory, relocatable: true).validateTree()
    }
}

final class ExtractionRoot {
    private final class Directory {
        private let fd: Int32
        init(_ fd: Int32) throws {
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            self.fd = fd
        }
        deinit { close(fd) }
        func withFileDescriptor<T>(_ body: (Int32) throws -> T) rethrows -> T {
            try withExtendedLifetime(self) { try body(fd) }
        }
    }
    private struct Identity: Hashable {
        let device: dev_t
        let inode: ino_t
        init(_ info: stat) { device = info.st_dev; inode = info.st_ino }
    }
    private struct Location {
        var names: [Data] = []
        var dirs: [Directory?]
        var directory: Directory? { dirs.last.flatMap { $0 } }
    }
    private let root: Directory
    fileprivate let physical: URL
    private var spellings: [[Data]]
    private var directoryClaims = Set<Identity>()
    private var createdDirectories = Set<Identity>()
    private static let cachedDepth = 8
    private var directoryCache = [Int: (identity: Identity, directory: Directory)]()
    private var links: [[Data]] = []

    private let limits: ArchiveMetadataLimits
    private let relocatable: Bool
    private let checkNodeSpace: () throws -> Void
    private var createdNodes = 0, retainedLinkBytes = 0

    init(_ url: URL, limits: ArchiveMetadataLimits = .init(), relocatable: Bool = false,
         checkNodeSpace: @escaping () throws -> Void = {}) throws {
        self.limits = limits
        self.relocatable = relocatable
        self.checkNodeSpace = checkNodeSpace
        if relocatable {
            physical = url
            root = try Directory(open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW))
            spellings = []
            return
        }
        guard let p = realpath(url.path, nil) else { throw POSIXError(errno, path: url.path) }
        defer { free(p) }
        physical = URL(fileURLWithPath: String(cString: p), isDirectory: true)
        root = try Directory(open(p, O_RDONLY | O_DIRECTORY | O_NOFOLLOW))
        spellings = [components(Data(url.path.utf8)), components(Data(String(cString: p).utf8))]
        #if canImport(Darwin)
        if physical.path.hasPrefix("/private/") {
            let alias = String(physical.path.dropFirst("/private".count))
            var actual = stat(), candidate = stat()
            if root.withFileDescriptor({ fstat($0, &actual) }) == 0, stat(alias, &candidate) == 0, Identity(actual) == Identity(candidate) {
                spellings.append(components(Data(alias.utf8)))
            }
        }
        #endif
    }

    private func relative(_ bytes: Data) throws -> [Data] {
        guard !bytes.isEmpty, !bytes.contains(0) else { throw Archive.ArchiveError.invalidEntryPath }
        // A terminal slash requires a directory, just like a terminal "/.".
        let parts = components(bytes) + (bytes.last == 0x2f ? [Data([0x2e])] : [])
        guard bytes.first == 0x2f else { return parts }
        guard !relocatable else { throw Archive.ArchiveError.uncontainedSymlink }
        guard let prefix = spellings.first(where: { parts.starts(with: $0) }) else { throw Archive.ArchiveError.uncontainedSymlink }
        return Array(parts.dropFirst(prefix.count))
    }

    private func chargeNode() throws {
        guard createdNodes < limits.nodes else { throw ArchiveAdmissionError.limit("filesystem nodes") }
        try checkNodeSpace()
        createdNodes += 1
    }

    func validateTree() throws {
        func visit(_ location: Location) throws {
            try location.directory!.withFileDescriptor { fd in
                let copy = dup(fd)
                guard copy >= 0 else { throw POSIXError(errno, path: physical.path) }
                guard let stream = fdopendir(copy) else {
                    let error = POSIXError(errno, path: physical.path)
                    close(copy)
                    throw error
                }
                defer { closedir(stream) }
                while true {
                    errno = 0
                    guard let entry = readdir(stream) else {
                        if errno != 0 { throw POSIXError(errno, path: physical.path) }
                        return
                    }
                    let bytes = withUnsafeBytes(of: &entry.pointee.d_name) { Data($0.prefix { $0 != 0 }) }
                    if bytes == Data([0x2e]) || bytes == Data([0x2e, 0x2e]) { continue }
                    guard let name = String(data: bytes, encoding: .utf8) else { throw Archive.ArchiveError.invalidEntryPath }
                    var info = stat()
                    guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw POSIXError(errno, path: name) }
                    switch info.st_mode & S_IFMT {
                    case S_IFDIR:
                        guard location.names.count < limits.components else { throw ArchiveAdmissionError.limit("path depth") }
                        let child = try Directory(openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW))
                        try visit(Location(names: location.names + [bytes], dirs: location.dirs + [child]))
                    case S_IFLNK:
                        guard try !walk([bytes], directories: false, from: location).names.isEmpty else {
                            throw Archive.ArchiveError.invalidEntryPath
                        }
                    default: continue
                    }
                }
            }
        }
        try visit(Location(dirs: [root]))
    }

    private func walk(_ parts: [Data], directories: Bool, create: Bool = false,
                      proposed: (name: [Data], text: Data)? = nil, from start: Location? = nil) throws -> Location {
        var location = start ?? Location(dirs: [root])
        var pending = Array(parts.reversed()), links = 0
        while let part = pending.popLast() {
            if part == Data([0x2e]) { continue }
            if part == Data([0x2e, 0x2e]) {
                guard !location.names.isEmpty else { throw Archive.ArchiveError.uncontainedSymlink }
                if directories && location.directory == nil { throw Archive.ArchiveError.invalidEntryPath }
                location.names.removeLast()
                location.dirs.removeLast()
                continue
            }
            guard let name = String(data: part, encoding: .utf8) else { throw Archive.ArchiveError.invalidEntryPath }
            var text: Data?
            var dir: Directory?
            if let proposed, location.names + [part] == proposed.name {
                text = proposed.text
            } else if let directory = location.directory {
                var info = stat()
                if directory.withFileDescriptor({ fstatat($0, name, &info, AT_SYMLINK_NOFOLLOW) }) != 0 {
                    guard errno == ENOENT else { throw POSIXError(errno, path: name) }
                    if create {
                        try chargeNode()
                        guard directory.withFileDescriptor({ mkdirat($0, name, 0o755) }) == 0 else { throw POSIXError(errno, path: name) }
                        dir = try Directory(directory.withFileDescriptor { openat($0, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) })
                        guard dir!.withFileDescriptor({ fstat($0, &info) }) == 0 else { throw POSIXError(errno, path: name) }
                        createdDirectories.insert(Identity(info))
                        if location.names.count < Self.cachedDepth {
                            directoryCache[location.names.count] = (Identity(info), dir!)
                        }
                    }
                } else if info.st_mode & S_IFMT == S_IFLNK {
                    var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
                    let count = directory.withFileDescriptor { fd in
                        bytes.withUnsafeMutableBytes { readlinkat(fd, name, $0.baseAddress!, $0.count) }
                    }
                    guard count > 0, count < bytes.count else { throw Archive.ArchiveError.invalidEntryPath }
                    text = Data(bytes.prefix(count))
                } else if info.st_mode & S_IFMT == S_IFDIR {
                    let depth = location.names.count
                    if let cached = directoryCache[depth], cached.identity == Identity(info) {
                        dir = cached.directory
                    } else {
                        dir = try Directory(directory.withFileDescriptor { openat($0, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) })
                        if !relocatable, depth < Self.cachedDepth {
                            var opened = stat()
                            guard dir!.withFileDescriptor({ fstat($0, &opened) }) == 0 else { throw POSIXError(errno, path: name) }
                            guard Identity(opened) == Identity(info) else { throw Archive.ArchiveError.invalidEntryPath }
                            directoryCache[depth] = (Identity(opened), dir!)
                        }
                    }
                } else if directories || !pending.isEmpty { throw POSIXError(ENOTDIR, path: name) }
            }
            if let text {
                links += 1
                guard links <= Int(MAXSYMLINKS) else { throw Archive.ArchiveError.invalidEntryPath }
                if text.first == 0x2f { location = Location(dirs: [root]) }
                pending.append(contentsOf: try relative(text).reversed())
            } else {
                guard location.names.count < limits.components,
                      location.names.reduce(part.count, { $0 + $1.count + 1 }) <= limits.pathBytes else { throw ArchiveAdmissionError.limit("resolved path") }
                location.names.append(part)
                location.dirs.append(dir)
            }
        }
        return location
    }

    private func url(_ parts: [Data]) -> URL {
        parts.reduce(physical) { $0.appendingPathComponent(String(decoding: $1, as: UTF8.self), isDirectory: false) }
    }

    func targetURL(_ text: Data) throws -> URL { try url(walk(relative(text), directories: false).names) }

    private func validateLink(_ name: [Data], text: Data? = nil, allowExternal: Bool) throws {
        do { _ = try walk(name, directories: false, proposed: text.map { (name, $0) }) }
        catch Archive.ArchiveError.uncontainedSymlink where allowExternal {}
    }

    func validateLinks(allowExternal: Bool) throws {
        for name in links { try validateLink(name, allowExternal: allowExternal) }
    }

    func write(_ entry: Entry, parts: [Data], archive: Archive, bufferSize: Int, skipCRC32: Bool,
               useZlib: Bool, allowExternal: Bool, progress: Progress?, checkpoint: (() throws -> Void)?,
               password: String? = nil, account: ((Int) throws -> Void)? = nil) throws -> CRC32 {
        try checkpoint?()
        if progress?.isCancelled == true { throw Archive.ArchiveError.cancelledOperation }
        guard let last = parts.last else {
            guard entry.type == .directory else { throw Archive.ArchiveError.invalidEntryPath }
            return try archive.extract(entry, bufferSize: bufferSize, skipCRC32: skipCRC32, useZlib: useZlib,
                                       progress: progress, password: password, consumer: { _ in try checkpoint?() })
        }
        let leaf = String(decoding: last, as: UTF8.self), parents = Array(parts.dropLast())
        func parent(_ create: Bool = false) throws -> Location {
            var location = try walk(parents, directories: true)
            if create && location.directory == nil {
                location.dirs.removeAll()
                location = try walk(parents, directories: true, create: true)
            }
            guard location.directory != nil else { throw Archive.ArchiveError.invalidEntryPath }
            guard location.names.count < limits.components,
                  location.names.reduce(last.count, { $0 + $1.count + 1 }) <= limits.pathBytes else { throw ArchiveAdmissionError.limit("resolved path") }
            return location
        }
        var identity: Identity?
        func identify(_ location: Location) throws -> Identity {
            var info = stat()
            guard location.directory!.withFileDescriptor({ fstatat($0, leaf, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else { throw POSIXError(errno, path: leaf) }
            return Identity(info)
        }
        var stream: FILEPointer?
        defer { if let stream { fclose(stream) } }
        if entry.type == .file {
            let location = try parent(true)
            try chargeNode()
            let fd = location.directory!.withFileDescriptor { openat($0, leaf, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600) }
            guard fd >= 0 else { throw POSIXError(errno, path: leaf) }
            guard let file = fdopen(fd, "wb") else { let error = POSIXError(errno, path: leaf); close(fd); throw error }
            stream = file
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw POSIXError(errno, path: leaf) }
            identity = Identity(info)
        }
        let crc = try archive.extract(entry, bufferSize: bufferSize, skipCRC32: skipCRC32, useZlib: useZlib, progress: progress, password: password) { bytes in
            try checkpoint?()
            try account?(bytes.count)
            switch entry.type {
            case .file:
                _ = try Data.write(chunk: bytes, to: stream!)
            case .directory:
                let location = try parent(true)
                let directory = location.directory!
                var existing = stat()
                if directory.withFileDescriptor({ fstatat($0, leaf, &existing, AT_SYMLINK_NOFOLLOW) }) != 0 {
                    guard errno == ENOENT else { throw POSIXError(errno, path: leaf) }
                    try self.chargeNode()
                }
                let created = directory.withFileDescriptor { mkdirat($0, leaf, 0o755) } == 0
                if !created && errno != EEXIST { throw POSIXError(errno, path: leaf) }
                var info = stat()
                guard directory.withFileDescriptor({ fstatat($0, leaf, &info, AT_SYMLINK_NOFOLLOW) }) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                    throw CocoaError(.fileWriteFileExists)
                }
                if created { self.createdDirectories.insert(Identity(info)) }
                guard self.createdDirectories.contains(Identity(info)),
                      self.directoryClaims.insert(Identity(info)).inserted else { throw CocoaError(.fileWriteFileExists) }
                identity = Identity(info)
            case .symlink:
                let location = try parent(true)
                let directory = location.directory!
                guard !bytes.isEmpty, !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else {
                    throw Archive.ArchiveError.invalidEntryPath
                }
                let name = location.names + [last]
                let bytesUsed = name.reduce(-1) { $0 + $1.count + 1 }
                guard name.count <= self.limits.components, bytesUsed <= self.limits.pathBytes,
                      bytesUsed <= self.limits.nameBytes - self.retainedLinkBytes else { throw ArchiveAdmissionError.limit("resolved link names") }
                self.retainedLinkBytes += bytesUsed
                try self.validateLink(name, text: bytes, allowExternal: allowExternal)
                try self.chargeNode()
                guard directory.withFileDescriptor({ symlinkat(text, $0, leaf) }) == 0 else { throw POSIXError(errno, path: leaf) }
                // A case- or normalization-insensitive volume may alias the proposed spelling.
                do { try self.validateLink(name, allowExternal: allowExternal) } catch {
                    _ = directory.withFileDescriptor { unlinkat($0, leaf, 0) }
                    throw error
                }
                identity = try identify(location)
                self.links.append(name)
            }
        }
        if let file = stream {
            stream = nil
            guard fclose(file) == 0 else { throw POSIXError(errno, path: leaf) }
        }
        let location = try parent()
        guard try identify(location) == identity else { throw Archive.ArchiveError.invalidEntryPath }
        try location.directory!.withFileDescriptor { try FileManager.default.transferAttributes(from: entry, parent: $0, leaf: leaf) }
        return crc
    }
}
