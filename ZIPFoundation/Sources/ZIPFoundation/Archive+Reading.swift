//
//  Archive+Reading.swift
//  ZIPFoundation
//
//  Copyright © 2017-2025 Thomas Zoechling, https://www.peakstep.com and the ZIP Foundation project authors.
//  Released under the MIT License.
//
//  See https://github.com/weichsel/ZIPFoundation/blob/master/LICENSE for license information.
//

import Foundation

extension Archive {
    /// Read a ZIP `Entry` from the receiver and write it to `url`.
    ///
    /// - Parameters:
    ///   - entry: The ZIP `Entry` to read.
    ///   - url: The destination file URL.
    ///   - bufferSize: The maximum size of the read buffer and the decompression buffer (if needed).
    ///   - useZlib: Opt into bounded system-zlib decoding for DEFLATE files.
    ///   - skipCRC32: Optional flag to skip calculation of the CRC32 checksum to improve performance.
    ///   - allowUncontainedSymlinks: Optional flag to allow symlinks that point to paths outside the destination.
    ///   - progress: A progress object that can be used to track or cancel the extract operation.
    /// - Returns: The checksum of the processed content or 0 if the `skipCRC32` flag was set to `true`.
    /// - Throws: An error if the destination file cannot be written or the entry contains malformed content.
    public func extract(_ entry: Entry, to url: URL, bufferSize: Int = defaultReadChunkSize,
                        skipCRC32: Bool = false, useZlib: Bool = false, allowUncontainedSymlinks: Bool = false,
                        progress: Progress? = nil, checkpoint: (() throws -> Void)? = nil) throws -> CRC32 {
        guard bufferSize > 0 else {
            throw ArchiveError.invalidBufferSize
        }
        let parts = try Archive.memberComponents(url.lastPathComponent)
        try validateOwner(of: entry)
        try FileManager.default.createParentDirectoryStructure(for: url)
        return try ExtractionRoot(url.deletingLastPathComponent()).write(entry, parts: parts, archive: self,
            bufferSize: bufferSize, skipCRC32: skipCRC32, useZlib: useZlib, allowExternal: allowUncontainedSymlinks,
            progress: progress, checkpoint: checkpoint)
    }

    /// Read a ZIP `Entry` from the receiver and forward its contents to a `Consumer` closure.
    ///
    /// - Parameters:
    ///   - entry: The ZIP `Entry` to read.
    ///   - bufferSize: The maximum size of the read buffer and the decompression buffer (if needed).
    ///   - useZlib: Opt into bounded system-zlib decoding for DEFLATE files.
    ///   - skipCRC32: Optional flag to skip calculation of the CRC32 checksum to improve performance.
    ///   - progress: A progress object that can be used to track or cancel the extract operation.
    ///   - consumer: A closure that consumes contents of `Entry` as `Data` chunks.
    /// - Returns: The checksum of the processed content or 0 if the `skipCRC32` flag was set to `true`..
    /// - Throws: An error if the destination file cannot be written or the entry contains malformed content.
    public func extract(_ entry: Entry, bufferSize: Int = defaultReadChunkSize, skipCRC32: Bool = false, useZlib: Bool = false,
                        progress: Progress? = nil, password: String? = nil, consumer: Consumer) throws -> CRC32 {
        guard bufferSize > 0 else {
            throw ArchiveError.invalidBufferSize
        }
        try entry.validateExtraction()
        try validateOwner(of: entry)
        var checksum = CRC32(0)
        guard entry.dataOffset <= UInt64(Int64.max) else { throw ArchiveError.invalidLocalHeaderDataOffset }
        guard entry.uncompressedSize <= UInt64(Int64.max), entry.compressedSize <= UInt64(Int64.max) else {
            throw ArchiveError.invalidEntrySize
        }
        if progress?.isCancelled == true { throw ArchiveError.cancelledOperation }
        guard fseeko(self.archiveFile, off_t(entry.dataOffset), SEEK_SET) == 0 else { throw CocoaError(.fileReadCorruptFile) }
        progress?.totalUnitCount = self.totalUnitCountForReading(entry)
        var crypto: ZipCrypto?
        if entry.isEncrypted {
            try entry.validatePasswordExtraction()
            guard let password else { throw ArchiveError.wrongPassword }
            var cipher = ZipCrypto(password: password)
            let header = try Data.readChunk(of: ZipCrypto.headerSize, from: archiveFile)
            let check = entry.centralDirectoryStructure.usesDataDescriptor
                ? UInt8(entry.localFileHeader.lastModFileTime >> 8) : UInt8(entry.checksum >> 24)
            guard header.count == ZipCrypto.headerSize, cipher.transform(header, decrypt: true).last == check else {
                throw ArchiveError.wrongPassword
            }
            crypto = cipher
        }
        let provider: Provider = { _, count in
            let bytes = try Data.readChunk(of: count, from: self.archiveFile)
            return crypto?.transform(bytes, decrypt: true) ?? bytes
        }
        switch entry.type {
        case .file:
            checksum = try readContent(entry: entry, bufferSize: bufferSize, skipCRC32: skipCRC32,
                                       useZlib: useZlib, provider: provider) { data in
                if progress?.isCancelled == true { throw ArchiveError.cancelledOperation }
                try consumer(data)
                progress?.completedUnitCount += Int64(data.count)
            }
        case .directory:
            if entry.isCompressed {
                checksum = try readContent(entry: entry, bufferSize: bufferSize, skipCRC32: skipCRC32,
                                           useZlib: useZlib, provider: provider, consumer: { _ in })
            }
            try consumer(Data())
            progress?.completedUnitCount = self.totalUnitCountForReading(entry)
        case .symlink:
            let size = entry.compressedSize
            let data = try Data.readChunk(of: Int(size), from: self.archiveFile)
            guard data.count == Int(size) else { throw Data.DataError.unreadableFile }
            checksum = data.crc32(checksum: 0)
            try consumer(data)
            progress?.completedUnitCount = self.totalUnitCountForReading(entry)
        }
        if entry.isEncrypted, checksum != entry.checksum { throw ArchiveError.wrongPassword }
        return checksum
    }

    private func validateOwner(of entry: Entry) throws {
        guard entry.archiveID == archiveID else { throw ArchiveError.unreadableArchive }
    }
}

extension Entry {
    public func validatePasswordExtraction() throws {
        let cd = centralDirectoryStructure
        guard (cd.externalFileAttributes >> 16) & 0o170000 != 0o120000,
              !cd.fileNameData.contains(0), cd.generalPurposeBitFlag & 0x2040 == 0 else {
            throw Archive.ArchiveError.invalidEntryPath
        }
        try validateExtraction()
    }

    func validateExtraction() throws {
        guard CompressionMethod(rawValue: localFileHeader.compressionMethod) != nil else { throw Archive.ArchiveError.invalidCompressionMethod }
        if type == .directory, uncompressedSize != 0 { throw Archive.ArchiveError.invalidEntrySize }
        if type == .symlink, isCompressed || compressedSize > UInt64(PATH_MAX) { throw Archive.ArchiveError.invalidEntrySize }
    }
}
