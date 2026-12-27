//
//  Archive+Writing.swift
//  ZIPFoundation
//
//  Copyright © 2017-2025 Thomas Zoechling, https://www.peakstep.com and the ZIP Foundation project authors.
//  Released under the MIT License.
//
//  See https://github.com/weichsel/ZIPFoundation/blob/master/LICENSE for license information.
//

import Foundation

extension Archive {

    typealias EndOfCentralDirectoryStructure = (EndOfCentralDirectoryRecord, ZIP64EndOfCentralDirectory?)

    /// Write files, directories or symlinks to the receiver.
    ///
    /// - Parameters:
    ///   - path: The path that is used to identify an `Entry` within the `Archive` file.
    ///   - baseURL: The base URL of the resource to add.
    ///              The `baseURL` combined with `path` must form a fully qualified file URL.
    ///   - compressionMethod: Indicates the `CompressionMethod` that should be applied to `Entry`.
    ///                        By default, no compression will be applied.
    ///   - bufferSize: The maximum size of the write buffer and the compression buffer (if needed).
    ///   - progress: A progress object that can be used to track or cancel the add operation.
    /// - Throws: An error if the source file cannot be read or the receiver is not writable.
    public func addEntry(with path: String, relativeTo baseURL: URL,
                         compressionMethod: CompressionMethod = .none, compressionLevel: Int32? = nil,
                         bufferSize: Int = defaultWriteChunkSize, progress: Progress? = nil) throws {
        let fileURL = baseURL.appendingPathComponent(path)

        try self.addEntry(with: path, fileURL: fileURL, compressionMethod: compressionMethod,
                          compressionLevel: compressionLevel, bufferSize: bufferSize, progress: progress)
    }

    /// Write files, directories or symlinks to the receiver.
    ///
    /// - Parameters:
    ///   - path: The path that is used to identify an `Entry` within the `Archive` file.
    ///   - fileURL: An absolute file URL referring to the resource to add.
    ///   - password: Enables traditional PKWARE encryption for regular files only.
    ///   - compressionMethod: Indicates the `CompressionMethod` that should be applied to `Entry`.
    ///                        By default, no compression will be applied.
    ///   - bufferSize: The maximum size of the write buffer and the compression buffer (if needed).
    ///   - progress: A progress object that can be used to track or cancel the add operation.
    /// - Throws: An error if the source file cannot be read or the receiver is not writable.
    public func addEntry(with path: String, fileURL: URL, compressionMethod: CompressionMethod = .none,
                         compressionLevel: Int32? = nil, bufferSize: Int = defaultWriteChunkSize,
                         progress: Progress? = nil, password: String? = nil) throws {
        let fileManager = FileManager()
        guard fileManager.itemExists(at: fileURL) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: fileURL.path])
        }
        let type = try FileManager.typeForItem(at: fileURL)
        // symlinks do not need to be readable
        guard type == .symlink || fileManager.isReadableFile(atPath: fileURL.path) else {
            throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: fileURL.path])
        }
        let modDate = try FileManager.fileModificationDateTimeForItem(at: fileURL)
        let uncompressedSize = type == .directory ? 0 : try FileManager.fileSizeForItem(at: fileURL)
        let permissions = try FileManager.permissionsForItem(at: fileURL)
        var provider: Provider
        switch type {
        case .file:
            let entryFileSystemRepresentation = fileManager.fileSystemRepresentation(withPath: fileURL.path)
            guard let entryFile: FILEPointer = fopen(entryFileSystemRepresentation, "rb") else {
                throw POSIXError(errno, path: url.path)
            }
            defer { fclose(entryFile) }
            provider = { position, _ in
                if position == 0, password != nil, fseeko(entryFile, 0, SEEK_SET) != 0 { throw ArchiveError.unreadableArchive }
                return try Data.readChunk(of: bufferSize, from: entryFile)
            }
            try self.addEntry(with: path, type: type, uncompressedSize: uncompressedSize,
                              modificationDate: modDate, permissions: permissions,
                              compressionMethod: compressionMethod, compressionLevel: compressionLevel, bufferSize: bufferSize,
                              progress: progress, password: password, provider: provider)
        case .directory:
            provider = { _, _ in return Data() }
            try self.addEntry(with: path.hasSuffix("/") ? path : path + "/",
                              type: type, uncompressedSize: uncompressedSize,
                              modificationDate: modDate, permissions: permissions,
                              compressionMethod: compressionMethod, bufferSize: bufferSize,
                              progress: progress, provider: provider)
        case .symlink:
            guard password == nil else { throw ArchiveError.invalidEntryPath }
            provider = { _, _ -> Data in
                let linkDestination = try fileManager.destinationOfSymbolicLink(atPath: fileURL.path)
                let linkFileSystemRepresentation = fileManager.fileSystemRepresentation(withPath: linkDestination)
                let linkLength = Int(strlen(linkFileSystemRepresentation))
                let linkBuffer = UnsafeBufferPointer(start: linkFileSystemRepresentation, count: linkLength)
                return Data(buffer: linkBuffer)
            }
            try self.addEntry(with: path, type: type, uncompressedSize: uncompressedSize,
                              modificationDate: modDate, permissions: permissions,
                              compressionMethod: compressionMethod, bufferSize: bufferSize,
                              progress: progress, provider: provider)
        }
    }

    /// Write files, directories or symlinks to the receiver.
    ///
    /// - Parameters:
    ///   - path: The path that is used to identify an `Entry` within the `Archive` file.
    ///   - type: Indicates the `Entry.EntryType` of the added content.
    ///   - uncompressedSize: The uncompressed size of the data that is going to be added with `provider`.
    ///   - modificationDate: A `Date` describing the file modification date of the `Entry`.
    ///                       Default is the current `Date`.
    ///   - permissions: POSIX file permissions for the `Entry`.
    ///                  Default is `0`o`644` for files and symlinks and `0`o`755` for directories.
    ///   - compressionMethod: Indicates the `CompressionMethod` that should be applied to `Entry`.
    ///                        By default, no compression will be applied.
    ///   - bufferSize: The maximum size of the write buffer and the compression buffer (if needed).
    ///   - progress: A progress object that can be used to track or cancel the add operation.
    ///   - password: Traditional PKWARE encryption requires a CRC pass before writing, so the
    ///               provider must support restarting at position zero.
    ///   - provider: A closure that accepts a position and a chunk size. Returns a `Data` chunk.
    /// - Throws: An error if the source data is invalid or the receiver is not writable.
    public func addEntry(with path: String, type: Entry.EntryType, uncompressedSize: Int64,
                         modificationDate: Date = Date(), permissions: UInt16? = nil,
                         compressionMethod: CompressionMethod = .none, compressionLevel: Int32? = nil, bufferSize: Int = defaultWriteChunkSize,
                         progress: Progress? = nil, password: String? = nil, provider: Provider) throws {
        guard self.accessMode != .read else { throw ArchiveError.unwritableArchive }
        // Directories and symlinks cannot be compressed
        guard bufferSize > 0 else { throw ArchiveError.invalidBufferSize }
        guard uncompressedSize >= 0, type != .directory || uncompressedSize == 0 else { throw ArchiveError.invalidEntrySize }
        guard password == nil || type == .file else { throw ArchiveError.invalidEntryPath }
        guard path.utf8.count <= Int(UInt16.max) else { throw ArchiveError.invalidEntryPath }
        let diskFD = isMemoryArchive ? nil : fileno(archiveFile)
        if let diskFD { try lockForWriting(diskFD) }
        defer { if let diskFD { flock(diskFD, LOCK_UN) } }
        let entryCount = try entryCountForAppend(diskFD: diskFD)
        let compressionMethod = type == .file ? compressionMethod : .none
        progress?.totalUnitCount = type == .directory ? defaultDirectoryUnitCount : uncompressedSize
        let fileHeaderStart = off_t(offsetToStartOfCentralDirectory)
        guard fseeko(archiveFile, 0, SEEK_END) == 0 else { throw ArchiveError.unreadableArchive }
        let originalEnd = ftello(archiveFile)
        guard originalEnd >= fileHeaderStart, fseeko(archiveFile, fileHeaderStart, SEEK_SET) == 0 else { throw ArchiveError.unreadableArchive }
        let tailSize = Int(originalEnd - fileHeaderStart)
        let originalTail = try Data.readChunk(of: tailSize, from: archiveFile)
        guard originalTail.count == tailSize, sizeOfCentralDirectory <= tailSize,
              fseeko(archiveFile, fileHeaderStart, SEEK_SET) == 0 else { throw ArchiveError.unreadableArchive }

        let modDateTime = modificationDate.fileModificationDateTime
        do {
            // Local File Header
            var localFileHeader = try self.writeLocalFileHeader(path: path, compressionMethod: compressionMethod,
                                                                size: (UInt64(uncompressedSize), 0), checksum: 0,
                                                                modificationDateTime: modDateTime, encrypted: password != nil)
            // File Data
            let (written, checksum) = try self.writeEntry(uncompressedSize: uncompressedSize, type: type,
                                                          compressionMethod: compressionMethod, compressionLevel: compressionLevel, bufferSize: bufferSize,
                                                          progress: progress, password: password) { position, size in
                let bytes = try provider(position, size)
                if progress?.isCancelled == true { throw ArchiveError.cancelledOperation }
                guard bytes.count == size else { throw ArchiveError.invalidEntrySize }
                return bytes
            }
            let startOfCD = ftello(self.archiveFile)
            guard startOfCD >= 0 else { throw ArchiveError.unwritableArchive }

            // Write the local file header a second time. Now with compressedSize (if applicable) and a valid checksum.
            guard fseeko(archiveFile, fileHeaderStart, SEEK_SET) == 0 else { throw ArchiveError.unwritableArchive }
            localFileHeader = try self.writeLocalFileHeader(path: path, compressionMethod: compressionMethod,
                                                            size: (UInt64(uncompressedSize), UInt64(written)),
                                                            checksum: checksum, modificationDateTime: modDateTime, encrypted: password != nil)
            guard localFileHeader.extraFieldLength == 0 || UInt64(uncompressedSize) >= maxUncompressedSize else {
                throw ArchiveError.invalidEntrySize
            }
            // Central Directory
            if progress?.isCancelled == true { throw ArchiveError.cancelledOperation }
            guard fseeko(archiveFile, startOfCD, SEEK_SET) == 0 else { throw ArchiveError.unwritableArchive }
            _ = try Data.write(chunk: originalTail.prefix(Int(sizeOfCentralDirectory)), to: archiveFile)
            let permissions = permissions ?? (type == .directory ? defaultDirectoryPermissions : defaultFilePermissions)
            let externalAttributes = FileManager.externalFileAttributesForEntry(of: type, permissions: permissions)
            _ = try self.writeCentralDirectoryStructure(localFileHeader: localFileHeader,
                                                                     relativeOffset: UInt64(fileHeaderStart),
                                                                     externalFileAttributes: externalAttributes)
            // End of Central Directory Record (including ZIP64 End of Central Directory Record/Locator)
            let startOfEOCD = Int64(ftello(self.archiveFile))
            guard startOfEOCD >= 0 else { throw ArchiveError.unwritableArchive }

            let eocd = try
                self.writeEndOfCentralDirectory(startOfCentralDirectory: UInt64(startOfCD),
                                                startOfEndOfCentralDirectory: UInt64(startOfEOCD), entryCount: entryCount)
            if progress?.isCancelled == true { throw ArchiveError.cancelledOperation }
            guard fflush(archiveFile) == 0 else { throw ArchiveError.unwritableArchive }
            try recordFlushedRevision(diskFD)
            (self.endOfCentralDirectoryRecord, self.zip64EndOfCentralDirectory) = eocd
        } catch {
            invalidateDirectoryValidation()
            clearerr(self.archiveFile)
            guard fseeko(archiveFile, fileHeaderStart, SEEK_SET) == 0 else { throw ArchiveError.unwritableArchive }
            _ = try Data.write(chunk: originalTail, to: archiveFile)
            guard fflush(archiveFile) == 0 else { throw ArchiveError.unwritableArchive }
            if let memoryFile { memoryFile.truncate(to: Int(originalEnd)) }
            else if ftruncate(fileno(archiveFile), originalEnd) != 0 { throw ArchiveError.unwritableArchive }
            try recordFlushedRevision(diskFD)
            throw error
        }
    }

    /// Remove a ZIP `Entry` from the receiver.
    ///
    /// - Parameters:
    ///   - entry: The `Entry` to remove.
    ///   - bufferSize: The maximum size for the read and write buffers used during removal.
    ///   - progress: A progress object that can be used to track or cancel the remove operation.
    /// - Throws: An error if the `Entry` is malformed or the receiver is not writable.
    public func remove(_ entry: Entry, bufferSize: Int = defaultReadChunkSize, progress: Progress? = nil) throws {
        guard self.accessMode != .read else { throw ArchiveError.unwritableArchive }
        guard bufferSize > 0 else { throw ArchiveError.invalidBufferSize }
        let snapshotRevision = isMemoryArchive ? nil : try BackingRevision(Self.descriptorStat(fileno(archiveFile)))
        guard snapshotRevision == backingRevision else { throw ArchiveError.unwritableArchive }
        var cursor = DirectoryCursor(self)
        var retained: [Entry] = []
        var matches = 0
        var total: Int64 = 0
        while let current = try cursor.next() {
            if progress?.isCancelled == true { throw ArchiveError.cancelledOperation }
            if current.archiveID == entry.archiveID && current == entry { matches += 1 }
            else {
                retained.append(current)
                let (sum, overflow) = total.addingReportingOverflow(Int64(current.localSize))
                guard !overflow else { throw ArchiveError.invalidLocalHeaderSize }
                total = sum
            }
        }
        guard matches == 1 else { throw ArchiveError.unwritableArchive }
        try requireRewritableDirectory(cursor)
        let (tempArchive, tempDir) = try self.makeTempArchive()
        defer { withExtendedLifetime(tempArchive) {} }
        defer { tempDir.map { try? FileManager().removeItem(at: $0) } }
        progress?.totalUnitCount = total
        let output = tempArchive.archiveFile
        func position() throws -> UInt64 {
            guard let value = UInt64(exactly: ftello(output)) else { throw ArchiveError.unwritableArchive }
            return value
        }
        var offsets: [UInt64: UInt64] = [:]
        // Copy in physical order so no retained record needs a wider offset field.
        for current in retained.sorted(by: { $0.localRange.lowerBound < $1.localRange.lowerBound }) {
            let range = current.localRange
            guard fseeko(archiveFile, off_t(range.lowerBound), SEEK_SET) == 0 else { throw ArchiveError.unreadableArchive }
            offsets[range.lowerBound] = try position()
            _ = try Data.consumePart(of: Int64(current.localSize), chunkSize: bufferSize, skipCRC32: true, provider: { _, count in
                try Data.readChunk(of: count, from: self.archiveFile)
            }, consumer: { bytes in
                if progress?.isCancelled == true { throw ArchiveError.cancelledOperation }
                _ = try Data.write(chunk: bytes, to: output)
                progress?.completedUnitCount += Int64(bytes.count)
            })
        }
        let start = try position()
        for current in retained {
            let record = try current.centralDirectoryStructure.data(relocatingTo: offsets[current.localRange.lowerBound]!)
            _ = try Data.write(chunk: record, to: output)
        }
        tempArchive.endOfCentralDirectoryRecord = endOfCentralDirectoryRecord
        let records = try tempArchive.writeEndOfCentralDirectory(startOfCentralDirectory: start,
                                  startOfEndOfCentralDirectory: position(), entryCount: UInt64(retained.count))
        guard fflush(output) == 0 else { throw ArchiveError.unwritableArchive }
        if progress?.isCancelled == true { throw ArchiveError.cancelledOperation }
        if isMemoryArchive {
            guard let data = tempArchive.data else { throw ArchiveError.unwritableArchive }
            let config = try Archive.makeBackingConfiguration(for: data, mode: .update)
            archiveFile = config.file
            memoryFile = config.memoryFile
        } else {
            let sourceFD = fileno(archiveFile)
            let replacement: FILEPointer
            let replacementRevision = try BackingRevision(Self.descriptorStat(fileno(output)))
            do {
                try lockForWriting(sourceFD)
                defer { flock(sourceFD, LOCK_UN) }
                if progress?.isCancelled == true { throw ArchiveError.cancelledOperation }
                let info = try checkedDestination(sourceFD)
                guard BackingRevision(info) == snapshotRevision else { throw ArchiveError.unwritableArchive }
                guard fchmod(fileno(output), info.st_mode & 0o777) == 0 else { throw ArchiveError.unwritableArchive }
                guard let file = fopen(tempArchive.url.path, "rb+") else { throw ArchiveError.unwritableArchive }
                guard rename(tempArchive.url.path, url.path) == 0 else {
                    let failure = POSIXError(errno, path: url.path)
                    fclose(file)
                    throw failure
                }
                replacement = file
            }
            archiveFile = replacement
            backingRevision = replacementRevision
        }
        (endOfCentralDirectoryRecord, zip64EndOfCentralDirectory) = records
        archiveID = UUID()
    }
}

// MARK: - Private

extension Archive {

    func requireRewritableDirectory(_ cursor: DirectoryCursor) throws {
        guard !cursor.signed, zip64EndOfCentralDirectory?.record.hasExtensibleData != true else { throw ArchiveError.unwritableArchive }
    }

    private func lockForWriting(_ fd: Int32) throws {
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw POSIXError(errno, path: url.path) }
        }
    }

    private func makeTempArchive() throws -> (Archive, URL?) {
        var archive: Archive
        var url: URL?
        if self.isMemoryArchive {
            #if swift(>=5.0)
            archive = try Archive(data: Data(), accessMode: .create,
                                  pathEncoding: self.pathEncoding)
            #else
            fatalError("Memory archives are unsupported.")
            #endif
        } else {
            var template = self.url.deletingLastPathComponent().appendingPathComponent(".zip-rewrite.XXXXXX").path.utf8CString
            let directory = try template.withUnsafeMutableBufferPointer { chars -> URL in
                guard let name = mkdtemp(chars.baseAddress!) else { throw POSIXError(errno, path: self.url.path) }
                return URL(fileURLWithPath: String(cString: name), isDirectory: true)
            }
            do { archive = try Archive(url: directory.appendingPathComponent("archive"), accessMode: .create) }
            catch { try FileManager.default.removeItem(at: directory); throw error }
            url = directory
        }
        return (archive, url)
    }
}
